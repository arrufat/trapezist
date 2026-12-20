package io.arrufat.trapezist

import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.lifecycle.SavedStateHandle
import androidx.lifecycle.ViewModel
import androidx.lifecycle.viewModelScope
import io.arrufat.trapezist.core.Changed
import io.arrufat.trapezist.core.CompareResult
import io.arrufat.trapezist.core.Copy
import io.arrufat.trapezist.core.Document
import io.arrufat.trapezist.core.FormDataFormat
import io.arrufat.trapezist.core.PasswordException
import io.arrufat.trapezist.core.Renderer
import io.arrufat.trapezist.core.SearchOptions
import io.arrufat.trapezist.home.FullText
import io.arrufat.trapezist.home.HomeSearch
import io.arrufat.trapezist.reader.tools.CompareRequest
import io.arrufat.trapezist.reader.tools.CompareSide
import io.arrufat.trapezist.reader.tools.ExportRequest
import io.arrufat.trapezist.reader.tools.MergeRequest
import io.arrufat.trapezist.reader.tools.MergeSource
import io.arrufat.trapezist.reader.tools.SignRequest
import io.arrufat.trapezist.reader.tools.SplitRequest
import org.jetbrains.compose.resources.getPluralString
import io.arrufat.trapezist.data.Position
import io.arrufat.trapezist.data.Recent
import io.arrufat.trapezist.data.Recents
import io.arrufat.trapezist.data.Recovery
import io.arrufat.trapezist.data.Settings
import io.arrufat.trapezist.reader.Edits
import io.arrufat.trapezist.reader.Thumbnails
import io.arrufat.trapezist.resources.*
import io.arrufat.trapezist.reader.Tool
import io.arrufat.trapezist.reader.ToolProgress
import io.arrufat.trapezist.reader.ToolRun
import kotlin.concurrent.Volatile
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.async
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.dropWhile
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.io.IOException
import org.jetbrains.compose.resources.StringResource
import org.jetbrains.compose.resources.getString

/**
 * An open document, where it came from and where reading stopped, with its renderers; closing the
 * document closes them. [stamp] is how the source was when last read or written.
 */
class Opened private constructor(
    val document: Document,
    place: Place,
    val start: Position,
    internal var stamp: Stamp,
    val renderer: Renderer,
    /** Apart, so thumbnails never wait behind the page being read */
    val thumbs: Renderer,
    annotating: Tool? = null,
) : AutoCloseable {
    /**
     * The tool to go on annotating with, when the reader was annotating as the pages changed;
     * the first reader of this takes it, as one coming back from organizing mustn't
     */
    internal var annotating: Tool? = annotating

    var place by mutableStateOf(place)
        internal set

    val thumbnails = Thumbnails(thumbs)

    val edits = Edits(document, thumbnails)

    override fun close() = document.close()

    /**
     * The same document, renderers and edits, whose pages changed: a new one, so nothing drawn
     * or read by page number before carries over. This one isn't closed, as they're shared.
     */
    fun reshaped(at: Position, annotating: Tool? = null): Opened {
        val count = document.pageCount
        val start = if (at.page < count) at else Position((count - 1).coerceAtLeast(0))
        return Opened(document, place, start, stamp, renderer, thumbs, annotating).also { it.edits.carryOn(edits) }
    }

    companion object {
        suspend fun create(document: Document, place: Place, start: Position, stamp: Stamp): Opened = coroutineScope {
            val pages = async { document.renderer("pages") }
            val thumbs = async { document.renderer("thumbs") }
            Opened(document, place, start, stamp, pages.await(), thumbs.await())
        }
    }
}

sealed interface Viewing {
    data object Nothing : Viewing

    data object Opening : Viewing

    class Open(val opened: Opened) : Viewing

    /** [wrong] after a failed attempt, [checking] while one is tried */
    class NeedsPassword(
        internal val place: Place,
        internal val copy: Copy,
        internal val stamp: Stamp,
        /** The copy holds changes a checkpoint kept */
        internal val recovered: Boolean,
        val wrong: Boolean = false,
        val checking: Boolean = false,
    ) : Viewing {
        val name: String get() = copy.name
    }

    class Failed(val message: StringResource, val detail: String? = null) : Viewing
}

/** Why a save stopped short, for the reader to ask what next */
sealed interface SaveProblem {
    /** The original can't be written, as a mail attachment: a copy can. */
    data object ReadOnly : SaveProblem

    /** The original changed since it was opened, elsewhere. */
    data object Changed : SaveProblem

    class Failed(val detail: String?) : SaveProblem
}

/**
 * The document on screen, kept across configuration changes, and the recent ones. Its place is
 * saved, so a new process opens it again if its read grant survived.
 */
class ViewerModel(val platform: Platform, private val saved: SavedStateHandle) : ViewModel() {
    var viewing: Viewing by mutableStateOf(Viewing.Nothing)
        private set

    private val documents = platform.documents
    private val recents = Recents(platform)
    private val settingsStore = platform.settings
    private val recoveryStore = platform.recovery

    /** Outlives the model, which is cleared before its document is closed */
    private val background = CoroutineScope(SupervisorJob() + platform.io)

    val recentItems: Flow<List<Recent>> = recents.items

    private var job: Job? = null
    /** Checkpoints and clears of the recovery entry, in order; joined off the main thread */
    @Volatile
    private var recoveryJob: Job? = null
    private var settingsLoaded = false

    var settings by mutableStateOf(Settings())
        private set

    var saveProblem by mutableStateOf<SaveProblem?>(null)
        private set

    /**
     * The page being read when organizing pages began, while they're organized; and how many
     * changes were made then, to tell whether organizing changed anything
     */
    var organizing by mutableStateOf<Int?>(null)
        private set
    private var changesBeforeOrganizing = 0

    /** What to do once the changes are saved or discarded, while asking which */
    var leaving by mutableStateOf<(() -> Unit)?>(null)
        private set

    /** What follows a save that stopped short to ask something */
    private var afterSave: (() -> Unit)? = null
    private var position = Position()

    init {
        viewModelScope.launch {
            settingsStore.data.collect {
                settings = it
                settingsLoaded = true
            }
        }
        background.launch {
            documents.sweepCopies(recoveryStore.data.first()?.path)
        }
        // Annotations added say who added them; told only once there's someone to tell, so a
        // browser doesn't start its worker for nothing
        background.launch {
            settingsStore.data.map { it.author.trim() }.distinctUntilChanged().dropWhile { it.isEmpty() }.collect {
                documents.setAnnotAuthor(it.ifEmpty { null })
            }
        }
        saved.get<String>(PLACE)?.let { open(Place(it), quiet = true) }
    }

    fun updateSettings(transform: (Settings) -> Settings) {
        settings = transform(settings)
        background.launch { settingsStore.update(transform) }
    }

    /**
     * [quiet] for a place the user didn't just choose (restored after process death, or a task's old
     * intent): a lost read grant then shows nothing rather than an error.
     */
    /** The document last asked for, so its card can grow into it while it opens */
    var opening by mutableStateOf<Place?>(null)
        private set

    /** Home's search of the recent documents' text */
    val fullText = FullText(documents, background) { options() }
    val homeSearch = HomeSearch()

    /** What to look for in the document opening, found in it from Home; null once the reader has it */
    var searchOnOpen by mutableStateOf<SearchOnOpen?>(null)
        private set

    /** Where the next document opens instead of where reading stopped */
    private var openAt: Position? = null

    /** Opens [place] searching for [query], at [page], where Home found it first */
    fun openFound(place: Place, query: String, options: SearchOptions, page: Int) {
        open(place, at = Position(page), search = SearchOnOpen(query, options))
    }

    fun searchStarted() {
        searchOnOpen = null
    }

    /** Opens [place], from [copy] if it's already been copied, as a tool's result is */
    fun open(place: Place, quiet: Boolean = false, at: Position? = null, search: SearchOnOpen? = null, copy: Copy? = null) {
        fullText.release()
        openAt = at
        searchOnOpen = search
        opening = place
        // Any previous document was already saved or discarded
        if (viewing is Viewing.Open) forgetRecovery()
        saved[PLACE] = place.key
        start(Viewing.Opening) { load(place, quiet, copy) }
    }

    fun closeDocument() {
        forgetRecovery()
        job?.cancel()
        close()
        saved.remove<String>(PLACE)
    }

    /** Organizes the pages of the PDF open, from [page] */
    fun organize(page: Int) {
        val opened = (viewing as? Viewing.Open)?.opened ?: return
        if (!opened.document.isPdf) return
        changesBeforeOrganizing = opened.edits.changes
        organizing = page
    }

    /** Back to reading, at [page] if the pages changed */
    fun doneOrganizing(page: Int) {
        val opened = (viewing as? Viewing.Open)?.opened
        organizing = null
        if (opened != null && opened.edits.changes != changesBeforeOrganizing) pagesChanged(opened, Position(page))
    }

    /**
     * Reads [opened] anew, at [at], as its pages changed: their count, order or sizes. Everything
     * the reader keeps by page number goes with the old one.
     */
    fun pagesChanged(opened: Opened, at: Position, annotating: Tool? = null) {
        if ((viewing as? Viewing.Open)?.opened !== opened) return
        val again = opened.reshaped(at, annotating)
        position = again.start
        viewing = Viewing.Open(again)
        viewModelScope.launch {
            recents.moved(again.place, again.start)
            remember(again)
        }
    }

    fun dismissFailure() {
        if (viewing is Viewing.Failed) viewing = Viewing.Nothing
    }

    fun forget(recent: Recent) {
        background.launch { recents.remove(recent.place) }
    }

    fun moved(opened: Opened, position: Position) {
        this.position = position
        background.launch { recents.moved(opened.place, position) }
    }

    /** Does [then] now, or first asks through [leaving] if there are changes to save */
    fun leave(then: () -> Unit) {
        val opened = (viewing as? Viewing.Open)?.opened
        if (opened != null && opened.edits.unsaved) leaving = then else then()
    }

    fun saveAndLeave() {
        val then = leaving ?: return
        leaving = null
        save(then = then)
    }

    fun discardAndLeave() {
        val then = leaving ?: return
        leaving = null
        forgetRecovery()
        then()
    }

    fun stay() {
        leaving = null
    }

    fun dismissSaveProblem() {
        saveProblem = null
        afterSave = null
    }

    /** What became of the last tool run on the document; null once seen */
    var toolProgress by mutableStateOf<ToolProgress?>(null)
        private set

    /**
     * Writes a copy of the document at [to] as [run] says, saving its changes first, then opens
     * the copy; where a copy is a download, only says so
     */
    fun runTool(run: ToolRun, to: Place, name: String) {
        val opened = (viewing as? Viewing.Open)?.opened ?: return
        if (opened.edits.saving || toolProgress == ToolProgress.Running) return
        if (opened.edits.unsaved) {
            save(then = { runTool(run, to, name) })
            return
        }
        toolProgress = ToolProgress.Running
        viewModelScope.launch {
            try {
                val written = withContext(NonCancellable) {
                    val copy = opened.document.rewrite(run.rewrite, run.password)
                    try {
                        documents.writeAsCopy(copy, to)
                    } catch (e: Exception) {
                        copy.close()
                        throw e
                    }
                }
                toolProgress = null
                if (platform.savesByDownload) {
                    written.close()
                    platform.notify(getString(Res.string.tool_wrote, name))
                } else {
                    open(to, copy = written)
                }
            } catch (e: IOException) {
                withContext(NonCancellable) { documents.discard(to) }
                toolProgress = ToolProgress.Failed(e.message)
            } catch (e: IllegalArgumentException) {
                withContext(NonCancellable) { documents.discard(to) }
                toolProgress = ToolProgress.Failed(e.message)
            }
        }
    }

    fun dismissTool() {
        if (toolProgress != ToolProgress.Running) toolProgress = null
    }

    /** Exports the open document (PDF or non-PDF) to [to] in the chosen format */
    fun runExport(request: ExportRequest, to: Place, name: String) {
        val opened = (viewing as? Viewing.Open)?.opened ?: return
        if (opened.edits.saving || toolProgress == ToolProgress.Running) return
        if (opened.document.isPdf && opened.edits.unsaved) {
            save(then = { runExport(request, to, name) })
            return
        }
        toolProgress = ToolProgress.Running
        viewModelScope.launch {
            try {
                withContext(NonCancellable) {
                    val copy = opened.document.export(request.format, request.pages, request.dpi)
                    try {
                        documents.write(copy, to)
                    } finally {
                        copy.close()
                    }
                }
                toolProgress = null
                platform.notify(getString(Res.string.tool_wrote, name))
            } catch (e: IOException) {
                withContext(NonCancellable) { documents.discard(to) }
                toolProgress = ToolProgress.Failed(e.message)
            } catch (e: IllegalArgumentException) {
                withContext(NonCancellable) { documents.discard(to) }
                toolProgress = ToolProgress.Failed(e.message)
            }
        }
    }

    /** Merges the ordered PDFs in [request] into [to] and opens the merged copy */
    fun runMerge(request: MergeRequest, to: Place, name: String) {
        val opened = (viewing as? Viewing.Open)?.opened ?: return
        if (opened.edits.saving || toolProgress == ToolProgress.Running) return
        if (request.usesOpenDocument && opened.edits.unsaved) {
            save(then = { runMerge(request, to, name) })
            return
        }
        toolProgress = ToolProgress.Running
        viewModelScope.launch {
            try {
                val written = withContext(NonCancellable) {
                    val fetched = mutableListOf<Copy>()
                    try {
                        val copies = request.sources.map { source ->
                            when (source) {
                                is MergeSource.OpenDocument -> opened.document.copy
                                is MergeSource.External -> documents.fetch(source.place).also { fetched += it }
                            }
                        }
                        val passwords = request.sources.map { source ->
                            when (source) {
                                is MergeSource.OpenDocument -> opened.document.openPassword
                                is MergeSource.External -> null
                            }
                        }
                        val merged = documents.mergePdfs(copies, passwords)
                        try {
                            documents.writeAsCopy(merged, to)
                        } catch (e: Exception) {
                            merged.close()
                            throw e
                        }
                    } finally {
                        fetched.forEach { it.close() }
                    }
                }
                toolProgress = null
                if (platform.savesByDownload) {
                    written.close()
                    platform.notify(getString(Res.string.tool_wrote, name))
                } else {
                    open(to, copy = written)
                }
            } catch (e: IOException) {
                withContext(NonCancellable) { documents.discard(to) }
                toolProgress = ToolProgress.Failed(e.message)
            } catch (e: IllegalArgumentException) {
                withContext(NonCancellable) { documents.discard(to) }
                toolProgress = ToolProgress.Failed(e.message)
            }
        }
    }

    /** Splits a single page-range PDF to [to] and opens it */
    fun runSplitSingle(request: SplitRequest, to: Place, name: String) {
        val opened = (viewing as? Viewing.Open)?.opened ?: return
        if (opened.edits.saving || toolProgress == ToolProgress.Running) return
        if (opened.edits.unsaved) {
            save(then = { runSplitSingle(request, to, name) })
            return
        }
        toolProgress = ToolProgress.Running
        viewModelScope.launch {
            try {
                val written = withContext(NonCancellable) {
                    val parts = documents.splitPdf(opened.document.copy, opened.document.openPassword, request.mode)
                    val first = parts.firstOrNull()?.second ?: throw IOException("No pages to split")
                    parts.drop(1).forEach { it.second.close() }
                    try {
                        documents.writeAsCopy(first, to)
                    } catch (e: Exception) {
                        first.close()
                        throw e
                    }
                }
                toolProgress = null
                if (platform.savesByDownload) {
                    written.close()
                    platform.notify(getString(Res.string.tool_wrote, name))
                } else {
                    open(to, copy = written)
                }
            } catch (e: IOException) {
                withContext(NonCancellable) { documents.discard(to) }
                toolProgress = ToolProgress.Failed(e.message)
            } catch (e: IllegalArgumentException) {
                withContext(NonCancellable) { documents.discard(to) }
                toolProgress = ToolProgress.Failed(e.message)
            }
        }
    }

    /** Produces multi-file split outputs and passes them to [onReady] for sequential saving */
    fun prepareMultiSplit(request: SplitRequest, onReady: (List<Pair<String, Copy>>) -> Unit) {
        val opened = (viewing as? Viewing.Open)?.opened ?: return
        if (opened.edits.saving || toolProgress == ToolProgress.Running) return
        if (opened.edits.unsaved) {
            save(then = { prepareMultiSplit(request, onReady) })
            return
        }
        toolProgress = ToolProgress.Running
        viewModelScope.launch {
            try {
                val parts = withContext(NonCancellable) {
                    documents.splitPdf(opened.document.copy, opened.document.openPassword, request.mode)
                }
                if (parts.isEmpty()) {
                    toolProgress = ToolProgress.Failed(null)
                } else {
                    onReady(parts)
                }
            } catch (e: IOException) {
                toolProgress = ToolProgress.Failed(e.message)
            } catch (e: IllegalArgumentException) {
                toolProgress = ToolProgress.Failed(e.message)
            }
        }
    }

    /** Writes one part of a multi-file split to [to], closing its temporary [copy] */
    fun writeSplitPart(copy: Copy, to: Place, onDone: (Boolean) -> Unit) {
        viewModelScope.launch {
            try {
                withContext(NonCancellable) {
                    try {
                        documents.write(copy, to)
                    } finally {
                        copy.close()
                    }
                }
                onDone(true)
            } catch (e: IOException) {
                withContext(NonCancellable) { documents.discard(to) }
                toolProgress = ToolProgress.Failed(e.message)
                onDone(false)
            } catch (e: IllegalArgumentException) {
                withContext(NonCancellable) { documents.discard(to) }
                toolProgress = ToolProgress.Failed(e.message)
                onDone(false)
            }
        }
    }

    /** Completes or cancels a multi-file split, releasing any unsaved [remaining] copies */
    fun finishMultiSplit(savedCount: Int, remaining: List<Pair<String, Copy>>, failed: Boolean = false) {
        remaining.forEach { it.second.close() }
        if (!failed) toolProgress = null
        if (savedCount > 0) {
            viewModelScope.launch {
                platform.notify(getPluralString(Res.plurals.split_saved_count, savedCount, savedCount))
            }
        }
    }

    /** Analyzes textual differences between the two PDFs in [request] */
    suspend fun analyzeCompare(request: CompareRequest): CompareResult {
        val opened = (viewing as? Viewing.Open)?.opened ?: throw IOException("No document open")
        return withContext(NonCancellable) {
            val fetched = mutableListOf<Copy>()
            try {
                val oldCopy = when (val side = request.old) {
                    is CompareSide.OpenDocument -> opened.document.copy
                    is CompareSide.External -> documents.fetch(side.place).also { fetched += it }
                }
                val newCopy = when (val side = request.new) {
                    is CompareSide.OpenDocument -> opened.document.copy
                    is CompareSide.External -> documents.fetch(side.place).also { fetched += it }
                }
                val oldPassword = when (request.old) {
                    is CompareSide.OpenDocument -> opened.document.openPassword
                    is CompareSide.External -> request.oldPassword
                }
                val newPassword = when (request.new) {
                    is CompareSide.OpenDocument -> opened.document.openPassword
                    is CompareSide.External -> request.newPassword
                }
                documents.compareAnalyze(oldCopy, oldPassword, newCopy, newPassword)
            } finally {
                fetched.forEach { it.close() }
            }
        }
    }

    /** Generates a side-by-side comparison report PDF at [to] and opens it */
    fun runCompareReport(request: CompareRequest, to: Place, name: String) {
        val opened = (viewing as? Viewing.Open)?.opened ?: return
        if (opened.edits.saving || toolProgress == ToolProgress.Running) return
        if (request.usesOpenDocument && opened.edits.unsaved) {
            save(then = { runCompareReport(request, to, name) })
            return
        }
        toolProgress = ToolProgress.Running
        viewModelScope.launch {
            try {
                val written = withContext(NonCancellable) {
                    val fetched = mutableListOf<Copy>()
                    try {
                        val oldCopy = when (val side = request.old) {
                            is CompareSide.OpenDocument -> opened.document.copy
                            is CompareSide.External -> documents.fetch(side.place).also { fetched += it }
                        }
                        val newCopy = when (val side = request.new) {
                            is CompareSide.OpenDocument -> opened.document.copy
                            is CompareSide.External -> documents.fetch(side.place).also { fetched += it }
                        }
                        val oldPassword = when (request.old) {
                            is CompareSide.OpenDocument -> opened.document.openPassword
                            is CompareSide.External -> request.oldPassword
                        }
                        val newPassword = when (request.new) {
                            is CompareSide.OpenDocument -> opened.document.openPassword
                            is CompareSide.External -> request.newPassword
                        }
                        val report = documents.compareReport(oldCopy, oldPassword, newCopy, newPassword)
                        try {
                            documents.writeAsCopy(report, to)
                        } catch (e: Exception) {
                            report.close()
                            throw e
                        }
                    } finally {
                        fetched.forEach { it.close() }
                    }
                }
                toolProgress = null
                if (platform.savesByDownload) {
                    written.close()
                    platform.notify(getString(Res.string.tool_wrote, name))
                } else {
                    open(to, copy = written)
                }
            } catch (e: IOException) {
                withContext(NonCancellable) { documents.discard(to) }
                toolProgress = ToolProgress.Failed(e.message)
            } catch (e: IllegalArgumentException) {
                withContext(NonCancellable) { documents.discard(to) }
                toolProgress = ToolProgress.Failed(e.message)
            }
        }
    }

    /** Signs the open PDF with a PKCS#12 certificate into [to] and opens the signed copy */
    fun runSignPdf(request: SignRequest, to: Place, name: String) {
        val opened = (viewing as? Viewing.Open)?.opened ?: return
        if (opened.edits.saving || toolProgress == ToolProgress.Running) return
        if (opened.edits.unsaved) {
            save(then = { runSignPdf(request, to, name) })
            return
        }
        toolProgress = ToolProgress.Running
        viewModelScope.launch {
            try {
                val written = withContext(NonCancellable) {
                    val signed = documents.signPdf(
                        opened.document.copy,
                        opened.document.openPassword,
                        request.certBytes,
                        request.certPassword,
                        request.reason,
                        request.location,
                    )
                    try {
                        documents.writeAsCopy(signed, to)
                    } catch (e: Exception) {
                        signed.close()
                        throw e
                    }
                }
                toolProgress = null
                if (platform.savesByDownload) {
                    written.close()
                    platform.notify(getString(Res.string.tool_wrote, name))
                } else {
                    open(to, copy = written)
                }
            } catch (e: IOException) {
                withContext(NonCancellable) { documents.discard(to) }
                toolProgress = ToolProgress.Failed(e.message)
            } catch (e: IllegalArgumentException) {
                withContext(NonCancellable) { documents.discard(to) }
                toolProgress = ToolProgress.Failed(e.message)
            }
        }
    }

    private var removingSignature = false

    /** Removes the latest removable certificate signature into [to] and opens the resulting copy */
    fun removeLatestSignature(to: Place, name: String) {
        val opened = (viewing as? Viewing.Open)?.opened ?: return
        if (opened.edits.saving || removingSignature) return
        if (opened.edits.unsaved) {
            save(then = { removeLatestSignature(to, name) })
            return
        }
        removingSignature = true
        viewModelScope.launch {
            try {
                val written = withContext(NonCancellable) {
                    val unsigned = documents.removeLatestSignature(opened.document.copy, opened.document.openPassword)
                    try {
                        documents.writeAsCopy(unsigned, to)
                    } catch (e: Exception) {
                        unsigned.close()
                        throw e
                    }
                }
                if (platform.savesByDownload) {
                    written.close()
                    platform.notify(getString(Res.string.tool_wrote, name))
                } else {
                    open(to, copy = written)
                }
            } catch (e: IOException) {
                withContext(NonCancellable) { documents.discard(to) }
                platform.notify(e.message ?: getString(Res.string.tool_failed))
            } catch (e: IllegalArgumentException) {
                withContext(NonCancellable) { documents.discard(to) }
                platform.notify(e.message ?: getString(Res.string.tool_failed))
            } finally {
                removingSignature = false
            }
        }
    }

    /** Exports form field values as FDF or XFDF bytes and passes them to [onReady] to save */
    fun exportFormData(format: FormDataFormat, onReady: (name: String, mimeType: String, bytes: ByteArray) -> Unit) {
        val opened = (viewing as? Viewing.Open)?.opened ?: return
        if (!opened.document.isPdf) return
        viewModelScope.launch {
            try {
                val bytes = opened.document.exportFormData(format)
                val ext = if (format == FormDataFormat.Fdf) "fdf" else "xfdf"
                val mime = if (format == FormDataFormat.Fdf) "application/vnd.fdf" else "application/vnd.adobe.xfdf"
                onReady("${opened.document.name}.$ext", mime, bytes)
            } catch (e: IOException) {
                platform.notify(e.message ?: getString(Res.string.cant_edit))
            } catch (e: IllegalArgumentException) {
                platform.notify(e.message ?: getString(Res.string.cant_edit))
            }
        }
    }

    /** Imports form field values from FDF or XFDF bytes into the open PDF */
    fun importFormData(bytes: ByteArray) {
        val opened = (viewing as? Viewing.Open)?.opened ?: return
        if (!opened.document.isPdf) return
        viewModelScope.launch {
            try {
                val count = opened.document.importFormData(bytes)
                if (count > 0) {
                    opened.edits.apply(Changed(null))
                    platform.notify(getPluralString(Res.plurals.form_data_imported, count, count))
                } else {
                    platform.notify(getString(Res.string.form_data_none_imported))
                }
            } catch (e: IOException) {
                platform.notify(e.message ?: getString(Res.string.cant_edit))
            } catch (e: IllegalArgumentException) {
                platform.notify(e.message ?: getString(Res.string.cant_edit))
            }
        }
    }

    /** Sends the document on as it's saved, saving its changes first */
    fun share() {
        val opened = (viewing as? Viewing.Open)?.opened ?: return
        if (opened.edits.saving) return
        if (opened.edits.unsaved) {
            save(then = ::share)
            return
        }
        viewModelScope.launch {
            try {
                platform.shareDocument(opened.document.copy)
            } catch (e: IOException) {
                platform.notify(getString(Res.string.cant_share))
            }
        }
    }

    /** While a place for a copy is chosen; what was to follow the save still does */
    fun beginCopy() {
        saveProblem = null
    }

    /**
     * Writes the changes to the source, or to [to], which becomes the source. Stops short with
     * [saveProblem] if the source can't be written, or changed meanwhile unless [overwrite]; [then]
     * follows success.
     */
    fun save(overwrite: Boolean = false, to: Place? = null, then: (() -> Unit)? = afterSave) {
        val opened = (viewing as? Viewing.Open)?.opened ?: return
        if (opened.edits.saving || !opened.document.isPdf) return
        saveProblem = null
        afterSave = null
        opened.edits.saving = true
        viewModelScope.launch {
            var saved = false
            try {
                val target = to ?: opened.place
                if (to == null) {
                    val problem = checkWritable(target, opened.stamp, overwrite)
                    if (problem != null) {
                        saveProblem = problem
                        afterSave = then
                        return@launch
                    }
                }
                // Once begun, finished: the copy and the original must agree
                val reload = withContext(NonCancellable) {
                    opened.document.saveToCopy().also { documents.write(opened.document.copy, target) }
                }
                // Nothing may draw from the document while it's opened again
                if (reload) viewing = Viewing.Opening
                val reloaded = if (reload) withContext(NonCancellable) { opened.document.reload(options()) } else null
                if (to != null) {
                    withContext(platform.io) { recents.keepGrant(to) }
                    recents.moved(to, position)
                }
                val stamp = documents.stamp(target)
                if (reloaded != null) {
                    // Written anew, so read anew; the old one is closed
                    val again = Opened.create(reloaded, target, position, stamp)
                    viewing = Viewing.Open(again)
                    remember(again, saved = true)
                } else {
                    opened.place = target
                    opened.stamp = stamp
                    opened.edits.unsaved = false
                    remember(opened, saved = true)
                }
                recoveryJob?.cancel()
                recoveryStore.update { null }
                platform.notify(getString(Res.string.saved))
                saved = true
            } catch (e: Exception) {
                if (e !is IOException) throw e
                // Saved, but not opened again
                if (viewing == Viewing.Opening) viewing = Viewing.Failed(Res.string.cant_open, e.message) else saveProblem = SaveProblem.Failed(e.message)
            } finally {
                opened.edits.saving = false
            }
            // Once no longer saving, so it may save or write again
            if (saved) then?.invoke()
        }
    }

    private suspend fun checkWritable(target: Place, openedStamp: Stamp, overwrite: Boolean): SaveProblem? = coroutineScope {
        val writable = async { documents.canWrite(target) }
        val currentStamp = if (!overwrite) async { documents.stamp(target) } else null
        if (!writable.await()) return@coroutineScope SaveProblem.ReadOnly
        if (currentStamp != null && currentStamp.await() != openedStamp) return@coroutineScope SaveProblem.Changed
        null
    }

    /**
     * Keeps unsaved changes in the document's copy as the app goes out of sight, for a process
     * Android stops meanwhile to open again with them
     */
    fun checkpoint() {
        val opened = (viewing as? Viewing.Open)?.opened ?: return
        if (!opened.edits.unsaved || opened.edits.saving || !opened.document.isPdf) return
        val previous = recoveryJob
        recoveryJob = background.launch {
            previous?.join()
            try {
                // Saved meanwhile: nothing to keep
                if (!opened.document.checkpoint() || !opened.edits.unsaved) return@launch
                val recovery = Recovery(
                        uri = opened.place.key,
                        path = opened.document.copy.key,
                        name = opened.document.name,
                        size = opened.stamp.size,
                        modified = opened.stamp.modified,
                    )
                recoveryStore.update { recovery }
            } catch (e: CancellationException) {
                throw e
            } catch (_: Exception) {
                // Closed meanwhile, or not written: as if never kept
            }
        }
    }

    private fun forgetRecovery() {
        recoveryJob?.cancel()
        recoveryJob = background.launch { recoveryStore.update { null } }
    }

    /** [place]'s copy as a checkpoint kept it, and how the original was then; null if none */
    private suspend fun recovered(place: Place): Pair<Copy, Stamp>? = withContext(platform.io) {
        recoveryJob?.join()
        val entry = recoveryStore.data.first() ?: return@withContext null
        if (entry.uri != place.key) return@withContext null
        val copy = documents.copyOf(entry.path, entry.name) ?: return@withContext null
        copy to Stamp(entry.size, entry.modified)
    }

    /**
     * Changes how books are laid out, their text size, typeface or styles, and lays the open one out
     * again, keeping the words at [at] in view
     */
    fun changeBookLayout(transform: (Settings) -> Settings, at: Position) {
        val was = settings
        updateSettings(transform)
        if (was.bookLayout == settings.bookLayout) return
        val opened = (viewing as? Viewing.Open)?.opened ?: return
        if (!opened.document.isReflowable) return
        viewing = Viewing.Opening
        start(null) {
            try {
                val again = opened.document.reopen(options(), at)
                recents.moved(opened.place, again.start)
                Viewing.Open(Opened.create(again.document, opened.place, again.start, opened.stamp))
            } catch (e: IOException) {
                Viewing.Failed(Res.string.cant_open, e.message)
            }
        }
    }

    /** Tries [password]; never kept */
    fun submitPassword(password: String) {
        val pending = viewing as? Viewing.NeedsPassword ?: return
        if (pending.checking) return
        viewing = Viewing.NeedsPassword(pending.place, pending.copy, pending.stamp, pending.recovered, checking = true)
        start(null) { attempt(pending.place, pending.copy, password, pending.stamp, pending.recovered) }
    }

    fun cancelPassword() {
        if (viewing is Viewing.NeedsPassword) closeDocument()
    }

    /** Shows [meanwhile], unless null, then what [load] gives */
    private fun start(meanwhile: Viewing?, load: suspend () -> Viewing) {
        job?.cancel()
        organizing = null
        if (meanwhile != null) {
            close()
            viewing = meanwhile
        }
        job = viewModelScope.launch {
            // Not cancellable midway, so a document or its copy is never dropped unclosed
            val result = withContext(NonCancellable) { load() }
            if (!isActive) {
                discard(result)
                return@launch
            }
            viewing = result
            if (result is Viewing.Open) remember(result.opened)
        }
    }

    private suspend fun load(place: Place, quiet: Boolean, written: Copy? = null): Viewing = try {
        val kept = withContext(platform.io) {
            recents.keepGrant(place)
            if (written == null) recovered(place) else null
        }
        if (written != null) {
            val stamp = try {
                documents.stamp(place)
            } catch (e: Exception) {
                written.close()
                throw e
            }
            attempt(place, written, null, stamp, recovered = false)
        } else if (kept != null) {
            attempt(place, kept.first, null, kept.second, recovered = true)
        } else {
            var copied: Copy? = null
            val (stamp, copy) = try {
                coroutineScope {
                    val stampDeferred = async { documents.stamp(place) }
                    val copyDeferred = async { documents.fetch(place).also { copied = it } }
                    stampDeferred.await() to copyDeferred.await()
                }
            } catch (e: Exception) {
                copied?.close()
                throw e
            }
            attempt(place, copy, null, stamp, recovered = false)
        }
    } catch (_: NoAccessException) {
        if (quiet) {
            // An old intent's grant, gone with its process; a new one may follow with the same
            // document, whose place is kept
            saved.remove<String>(PLACE)
            Viewing.Nothing
        } else {
            // A recent document whose grant is gone can't be opened again
            recents.remove(place)
            Viewing.Failed(Res.string.no_access)
        }
    } catch (e: IOException) {
        Viewing.Failed(Res.string.cant_open, e.message)
    }

    /** Opens [copy], which is closed unless it opens or waits for a password */
    private suspend fun attempt(place: Place, copy: Copy, password: String?, stamp: Stamp, recovered: Boolean): Viewing = try {
        val (start, document) = coroutineScope {
            val at = openAt
            openAt = null
            val recentDeferred = async { at ?: recents.find(place)?.position ?: Position() }
            val docDeferred = async { documents.open(copy, password, options()) }
            recentDeferred.await() to docDeferred.await()
        }
        position = start
        val opened = Opened.create(document, place, start, stamp)
        if (recovered) opened.edits.unsaved = true
        Viewing.Open(opened)
    } catch (_: PasswordException) {
        Viewing.NeedsPassword(place, copy, stamp, recovered, wrong = password != null)
    } catch (e: IOException) {
        copy.close()
        Viewing.Failed(Res.string.cant_open, e.message)
    }

    /** Puts it first among the recent documents, with a cover the first time, or [saved] anew */
    private suspend fun remember(opened: Opened, saved: Boolean = false) {
        val document = opened.document
        recents.opened(opened.place, document.name, document.pageCount)
        if ((!saved && recents.hasCover(opened.place)) || document.pageCount == 0) return
        try {
            val cover = opened.thumbs.thumbnail(0, CoverWidth, CoverHeight)
            recents.saveCover(opened.place, cover)
        } catch (e: CancellationException) {
            throw e
        } catch (_: Exception) {
            // Closed meanwhile, or the page didn't draw: no cover then
        }
    }

    private suspend fun options(): Document.Options {
        if (!settingsLoaded) {
            settings = settingsStore.data.first()
            settingsLoaded = true
        }
        return Document.Options(
            em = settings.textSize,
            publisherStyles = settings.publisherStyles,
            bookFont = settings.bookFont.ordinal,
            maxStore = documents.maxStore,
        )
    }

    private fun close() {
        val was = viewing
        organizing = null
        viewing = Viewing.Nothing
        discard(was)
    }

    private fun discard(viewing: Viewing) {
        when (viewing) {
            // Off the main thread: closing waits for the renders in progress
            is Viewing.Open -> background.launch { viewing.opened.close() }
            is Viewing.NeedsPassword -> background.launch { viewing.copy.close() }
            else -> {}
        }
    }

    override fun onCleared() {
        fullText.clear()
        job?.cancel()
        close()
    }

    private companion object {
        const val PLACE = "place"
        /** In pixels: two columns of a phone's grid, at its density */
        const val CoverWidth = 360
        const val CoverHeight = 480
    }
}

/** A search to start as a document opens: the text Home found in it */
class SearchOnOpen(val query: String, val options: SearchOptions)
