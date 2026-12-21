package io.arrufat.trapezist

import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.lifecycle.SavedStateHandle
import androidx.lifecycle.ViewModel
import androidx.lifecycle.viewModelScope
import io.arrufat.trapezist.core.Copy
import io.arrufat.trapezist.core.Document
import io.arrufat.trapezist.core.PasswordException
import io.arrufat.trapezist.core.Renderer
import io.arrufat.trapezist.core.SearchOptions
import io.arrufat.trapezist.data.Position
import io.arrufat.trapezist.data.Recent
import io.arrufat.trapezist.data.Recents
import io.arrufat.trapezist.data.Recovery
import io.arrufat.trapezist.data.Settings
import io.arrufat.trapezist.home.FullText
import io.arrufat.trapezist.home.HomeSearch
import io.arrufat.trapezist.reader.Edits
import io.arrufat.trapezist.reader.Thumbnails
import io.arrufat.trapezist.reader.Tool
import io.arrufat.trapezist.resources.Res
import io.arrufat.trapezist.resources.cant_open
import io.arrufat.trapezist.resources.cant_share
import io.arrufat.trapezist.resources.no_access
import io.arrufat.trapezist.resources.saved
import kotlin.concurrent.Volatile
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.async
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.dropWhile
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.io.IOException
import org.jetbrains.compose.resources.StringResource
import org.jetbrains.compose.resources.getString

/**
 * Active document session pairing a [Document] with its source [place], initial reading [start],
 * source [stamp], and dedicated page and thumbnail renderers.
 */
class Opened private constructor(
    val document: Document,
    place: Place,
    val start: Position,
    internal var stamp: Stamp,
    val renderer: Renderer,
    val thumbs: Renderer,
    annotating: Tool? = null,
) : AutoCloseable {
    /** Annotation tool carried across a structural page-change reload; consumed once by the reader. */
    internal var annotating: Tool? = annotating

    var place by mutableStateOf(place)
        internal set

    val thumbnails = Thumbnails(thumbs)

    val edits = Edits(document, thumbnails)

    override fun close() = document.close()

    /**
     * Wraps the same underlying [document], renderers, and edit history in a fresh [Opened]
     * identity after structural page changes so page-indexed UI state resets cleanly.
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

/** Top-level document loading and viewing state. */
sealed interface Viewing {
    data object Nothing : Viewing

    data object Opening : Viewing

    class Open(val opened: Opened) : Viewing

    class NeedsPassword(
        internal val place: Place,
        internal val copy: Copy,
        internal val stamp: Stamp,
        internal val recovered: Boolean,
        val wrong: Boolean = false,
        val checking: Boolean = false,
    ) : Viewing {
        val name: String get() = copy.name
    }

    class Failed(val message: StringResource, val detail: String? = null) : Viewing
}

/** Reason a save paused to ask the user how to proceed. */
sealed interface SaveProblem {
    /** Source cannot be written in place. */
    data object ReadOnly : SaveProblem

    /** Source file changed externally since it was opened. */
    data object Changed : SaveProblem

    class Failed(val detail: String?) : SaveProblem
}

/**
 * ViewModel managing document lifecycle, persistence (settings, recents, checkpoints),
 * saving, and document-level tools via [tools].
 */
class ViewerModel(val platform: Platform, private val saved: SavedStateHandle) : ViewModel() {
    var viewing: Viewing by mutableStateOf(Viewing.Nothing)
        private set

    private val documents = platform.documents
    private val recents = Recents(platform)
    private val settingsStore = platform.settings
    private val recoveryStore = platform.recovery

    // Outlives viewModelScope so document closing and store writes complete after onCleared.
    private val background = CoroutineScope(SupervisorJob() + platform.io)

    val recentItems: Flow<List<Recent>> = recents.items

    private var job: Job? = null

    @Volatile
    private var recoveryJob: Job? = null
    private var settingsLoaded = false

    var settings by mutableStateOf(Settings())
        private set

    var saveProblem by mutableStateOf<SaveProblem?>(null)
        private set

    /** Active page index when the Organize Pages view is open; `null` otherwise. */
    var organizing by mutableStateOf<Int?>(null)
        private set
    private var changesBeforeOrganizing = 0

    /** Deferred action waiting for the user to save or discard unsaved edits. */
    var leaving by mutableStateOf<(() -> Unit)?>(null)
        private set

    private var afterSave: (() -> Unit)? = null
    private var position = Position()

    /** Place currently being opened, used to anchor shared-element transitions. */
    var opening by mutableStateOf<Place?>(null)
        private set

    /** Full-text search engine across recent documents on Home. */
    val fullText = FullText(documents, background) { options() }

    /** Search UI state for Home. */
    val homeSearch = HomeSearch()

    /** Pending in-document search requested when opening a full-text match from Home. */
    var searchOnOpen by mutableStateOf<SearchOnOpen?>(null)
        private set

    private var openAt: Position? = null

    /** Executor for document-level tools (rewrite, export, merge, split, compare, signing, form data). */
    val tools = DocumentToolRunner(
        platform = platform,
        scope = viewModelScope,
        currentOpened = { (viewing as? Viewing.Open)?.opened },
        isOpening = { viewing == Viewing.Opening },
        saveThen = { retry -> save(then = retry) },
        openCopy = { to, written -> open(to, copy = written) },
    )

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
        // Delay native author sync until non-empty so Web doesn't spin up its worker on startup.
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

    /** Opens [place] at [page] and starts an in-document search for [query]. */
    fun openFound(place: Place, query: String, options: SearchOptions, page: Int) {
        open(place, at = Position(page), search = SearchOnOpen(query, options))
    }

    fun searchStarted() {
        searchOnOpen = null
    }

    /**
     * Opens [place]. When [quiet] is `true` (e.g. process restoration), a revoked grant returns
     * to [Viewing.Nothing] instead of showing an error. When [copy] is provided, opens it directly.
     */
    fun open(place: Place, quiet: Boolean = false, at: Position? = null, search: SearchOnOpen? = null, copy: Copy? = null) {
        fullText.release()
        openAt = at
        searchOnOpen = search
        opening = place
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

    fun organize(page: Int) {
        val opened = (viewing as? Viewing.Open)?.opened ?: return
        if (!opened.document.isPdf) return
        changesBeforeOrganizing = opened.edits.changes
        organizing = page
    }

    fun doneOrganizing(page: Int) {
        val opened = (viewing as? Viewing.Open)?.opened
        organizing = null
        if (opened != null && opened.edits.changes != changesBeforeOrganizing) pagesChanged(opened, Position(page))
    }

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

    /** Executes [then] immediately, or prompts via [leaving] if the open document has unsaved edits. */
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

    /** Shares the open document, saving pending edits first when needed. */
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
            } catch (_: IOException) {
                platform.notify(getString(Res.string.cant_share))
            }
        }
    }

    /** Clears [saveProblem] while the user picks a copy destination, preserving any pending post-save action. */
    fun beginCopy() {
        saveProblem = null
    }

    /**
     * Saves edits to the current source or to [to] (which becomes the active source).
     * Sets [saveProblem] if the source is read-only or modified externally (unless [overwrite]).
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
                val reload = withContext(NonCancellable) {
                    opened.document.saveToCopy().also { documents.write(opened.document.copy, target) }
                }
                if (reload) viewing = Viewing.Opening
                val reloaded = if (reload) withContext(NonCancellable) { opened.document.reload(options()) } else null
                if (to != null) {
                    withContext(platform.io) { recents.keepGrant(to) }
                    recents.moved(to, position)
                }
                val stamp = documents.stamp(target)
                if (reloaded != null) {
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
                if (viewing == Viewing.Opening) viewing = Viewing.Failed(Res.string.cant_open, e.message) else saveProblem = SaveProblem.Failed(e.message)
            } finally {
                opened.edits.saving = false
            }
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

    /** Checkpoints unsaved PDF edits into the working copy for crash/process-death recovery. */
    fun checkpoint() {
        val opened = (viewing as? Viewing.Open)?.opened ?: return
        if (!opened.edits.unsaved || opened.edits.saving || !opened.document.isPdf) return
        val previous = recoveryJob
        recoveryJob = background.launch {
            previous?.join()
            try {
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
            }
        }
    }

    private fun forgetRecovery() {
        recoveryJob?.cancel()
        recoveryJob = background.launch { recoveryStore.update { null } }
    }

    private suspend fun recovered(place: Place): Pair<Copy, Stamp>? = withContext(platform.io) {
        recoveryJob?.join()
        val entry = recoveryStore.data.first() ?: return@withContext null
        if (entry.uri != place.key) return@withContext null
        val copy = documents.copyOf(entry.path, entry.name) ?: return@withContext null
        copy to Stamp(entry.size, entry.modified)
    }

    /** Updates reflowable book layout settings and reloads the open book near [at]. */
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

    fun submitPassword(password: String) {
        val pending = viewing as? Viewing.NeedsPassword ?: return
        if (pending.checking) return
        viewing = Viewing.NeedsPassword(pending.place, pending.copy, pending.stamp, pending.recovered, checking = true)
        start(null) { attempt(pending.place, pending.copy, password, pending.stamp, pending.recovered) }
    }

    fun cancelPassword() {
        if (viewing is Viewing.NeedsPassword) closeDocument()
    }

    private fun start(meanwhile: Viewing?, load: suspend () -> Viewing) {
        job?.cancel()
        organizing = null
        if (meanwhile != null) {
            close()
            viewing = meanwhile
        }
        job = viewModelScope.launch {
            // NonCancellable ensures opened documents/copies are always cleanly closed if cancelled mid-load.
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
            saved.remove<String>(PLACE)
            Viewing.Nothing
        } else {
            recents.remove(place)
            Viewing.Failed(Res.string.no_access)
        }
    } catch (e: IOException) {
        Viewing.Failed(Res.string.cant_open, e.message)
    }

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
        tools.reset()
        viewing = Viewing.Nothing
        discard(was)
    }

    private fun discard(viewing: Viewing) {
        when (viewing) {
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
        const val CoverWidth = 360
        const val CoverHeight = 480
    }
}

/** Search query and options launched automatically upon opening a document from Home full-text search. */
class SearchOnOpen(val query: String, val options: SearchOptions)
