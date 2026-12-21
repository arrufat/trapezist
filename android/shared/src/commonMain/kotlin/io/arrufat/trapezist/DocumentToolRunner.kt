package io.arrufat.trapezist

import androidx.compose.runtime.Stable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import io.arrufat.trapezist.core.Changed
import io.arrufat.trapezist.core.Comparison
import io.arrufat.trapezist.core.Copy
import io.arrufat.trapezist.core.FormDataFormat
import io.arrufat.trapezist.core.PasswordException
import io.arrufat.trapezist.reader.ToolProgress
import io.arrufat.trapezist.reader.ToolRun
import io.arrufat.trapezist.reader.tools.CompareRequest
import io.arrufat.trapezist.reader.tools.CompareSide
import io.arrufat.trapezist.reader.tools.Compared
import io.arrufat.trapezist.reader.tools.ExportRequest
import io.arrufat.trapezist.reader.tools.MergeRequest
import io.arrufat.trapezist.reader.tools.MergeSource
import io.arrufat.trapezist.reader.tools.SignRequest
import io.arrufat.trapezist.reader.tools.SplitRequest
import io.arrufat.trapezist.resources.Res
import io.arrufat.trapezist.resources.cant_edit
import io.arrufat.trapezist.resources.form_data_imported
import io.arrufat.trapezist.resources.form_data_none_imported
import io.arrufat.trapezist.resources.split_saved_count
import io.arrufat.trapezist.resources.tool_failed
import io.arrufat.trapezist.resources.tool_wrote
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.io.IOException
import org.jetbrains.compose.resources.getPluralString
import org.jetbrains.compose.resources.getString

/** Next output file of a multi-part PDF split awaiting a save destination from the UI. */
data class PendingSplitPart(val index: Int, val name: String)

/**
 * Runs document-level tools (rewrite, export, merge, split, compare, signing, form data I/O)
 * against the active document, coordinating pre-tool saves, multi-part split outputs, and
 * comparison resources.
 */
@Stable
class DocumentToolRunner(
    private val platform: Platform,
    private val scope: CoroutineScope,
    private val currentOpened: () -> Opened?,
    private val isOpening: () -> Boolean,
    private val saveThen: (() -> Unit) -> Unit,
    private val openCopy: (Place, Copy) -> Unit,
) {
    private val documents = platform.documents

    /** Current status of the active or most recent tool invocation; `null` when idle or dismissed. */
    var progress by mutableStateOf<ToolProgress?>(null)
        private set

    /** Latest PDF comparison state while the Compare tool is open. */
    var compared by mutableStateOf<Compared?>(null)
        private set

    /** Whether a comparison analysis or its pre-comparison save is currently in flight. */
    val comparing: Boolean
        get() = when (compared) {
            is Compared.Analyzing -> true
            is Compared.Saving -> isOpening() || currentOpened()?.edits?.saving == true
            else -> false
        }

    /** Multi-part split output waiting for the UI to open a save destination picker. */
    var pendingSplitPart by mutableStateOf<PendingSplitPart?>(null)
        private set

    private var splitParts: List<Pair<String, Copy>> = emptyList()
    private var splitSavedCount = 0
    private var generation = 0

    private fun startTool(
        retry: () -> Unit,
        discarding: Place?,
        saveFirst: (Opened) -> Boolean = { it.edits.unsaved },
        notifyFailure: Boolean = false,
        work: suspend (Opened, Int) -> Unit,
    ) {
        val opened = currentOpened() ?: return
        if (opened.edits.saving || progress == ToolProgress.Running) return
        if (saveFirst(opened)) {
            saveThen(retry)
            return
        }
        val gen = generation
        progress = ToolProgress.Running
        scope.launch {
            try {
                work(opened, gen)
            } catch (e: IOException) {
                toolFailed(gen, discarding, e, notifyFailure)
            } catch (e: IllegalArgumentException) {
                toolFailed(gen, discarding, e, notifyFailure)
            }
        }
    }

    private suspend fun toolFailed(gen: Int, discarding: Place?, e: Exception, notify: Boolean = false) {
        if (discarding != null) withContext(NonCancellable) { documents.discard(discarding) }
        if (gen != generation) return
        if (notify) {
            progress = null
            platform.notify(e.message ?: getString(Res.string.tool_failed))
        } else {
            progress = ToolProgress.Failed(e.message)
        }
    }

    private fun runCopyTool(
        to: Place,
        name: String,
        retry: () -> Unit,
        saveFirst: (Opened) -> Boolean = { it.edits.unsaved },
        notifyFailure: Boolean = false,
        make: suspend (Opened) -> Copy,
    ): Unit = startTool(retry, discarding = to, saveFirst = saveFirst, notifyFailure = notifyFailure) { opened, gen ->
        var written: Copy? = null
        try {
            withContext(NonCancellable) {
                written = make(opened)
            }
            currentCoroutineContext().ensureActive()
            if (gen != generation) return@startTool
            progress = null
            val claimed = written!!
            written = null
            deliver(claimed, to, name)
        } finally {
            written?.close()
        }
    }

    private suspend fun writeOwned(copy: Copy, to: Place): Copy = try {
        documents.writeAsCopy(copy, to)
    } catch (e: Exception) {
        copy.close()
        throw e
    }

    private suspend fun deliver(written: Copy, to: Place, name: String) {
        if (platform.savesByDownload) {
            written.close()
            platform.notify(getString(Res.string.tool_wrote, name))
        } else {
            openCopy(to, written)
        }
    }

    private suspend fun <T> fetching(block: suspend (fetch: suspend (Place) -> Copy) -> T): T {
        val fetched = mutableListOf<Copy>()
        try {
            return block { place -> documents.fetch(place).also { fetched += it } }
        } finally {
            fetched.forEach { it.close() }
        }
    }

    /** Rewrites the open PDF according to [run], writes to [to], and opens or notifies. */
    fun runRewrite(run: ToolRun, to: Place, name: String): Unit =
        runCopyTool(to, name, retry = { runRewrite(run, to, name) }) { opened ->
            writeOwned(opened.document.rewrite(run.rewrite, run.password), to)
        }

    /** Exports the open document in the requested format to [to]. */
    fun runExport(request: ExportRequest, to: Place, name: String): Unit = startTool(
        retry = { runExport(request, to, name) },
        discarding = to,
        saveFirst = { it.document.isPdf && it.edits.unsaved },
    ) { opened, gen ->
        withContext(NonCancellable) {
            val copy = opened.document.export(request.format, request.pages, request.dpi)
            try {
                documents.write(copy, to)
            } finally {
                copy.close()
            }
        }
        currentCoroutineContext().ensureActive()
        if (gen != generation) return@startTool
        progress = null
        platform.notify(getString(Res.string.tool_wrote, name))
    }

    /** Merges the ordered sources in [request] into [to] and opens or notifies. */
    fun runMerge(request: MergeRequest, to: Place, name: String): Unit = runCopyTool(
        to,
        name,
        retry = { runMerge(request, to, name) },
        saveFirst = { request.usesOpenDocument && it.edits.unsaved },
    ) { opened ->
        fetching { fetch ->
            val copies = request.sources.map { source ->
                when (source) {
                    is MergeSource.OpenDocument -> opened.document.copy
                    is MergeSource.External -> fetch(source.place)
                }
            }
            val passwords = request.sources.map { source ->
                when (source) {
                    is MergeSource.OpenDocument -> opened.document.openPassword
                    is MergeSource.External -> null
                }
            }
            writeOwned(documents.mergePdfs(copies, passwords), to)
        }
    }

    /** Extracts a single range split output to [to] and opens or notifies. */
    fun runSplitSingle(request: SplitRequest, to: Place, name: String): Unit =
        runCopyTool(to, name, retry = { runSplitSingle(request, to, name) }) { opened ->
            val parts = documents.splitPdf(opened.document.copy, opened.document.openPassword, request.mode)
            val first = parts.firstOrNull()?.second ?: throw IOException("No pages to split")
            parts.drop(1).forEach { it.second.close() }
            writeOwned(first, to)
        }

    /** Splits the open PDF into multiple parts and queues them for sequential destination picking. */
    fun runSplitMulti(request: SplitRequest): Unit =
        startTool(retry = { runSplitMulti(request) }, discarding = null) { opened, gen ->
            var parts: List<Pair<String, Copy>>? = null
            try {
                withContext(NonCancellable) {
                    parts = documents.splitPdf(opened.document.copy, opened.document.openPassword, request.mode)
                }
                currentCoroutineContext().ensureActive()
                if (gen != generation) return@startTool
                val claimed = parts.orEmpty()
                parts = null
                if (claimed.isEmpty()) {
                    progress = ToolProgress.Failed(null)
                } else {
                    releaseSplitParts()
                    splitParts = claimed
                    splitSavedCount = 0
                    pendingSplitPart = PendingSplitPart(0, claimed.first().first)
                }
            } finally {
                parts?.forEach { it.second.close() }
            }
        }

    /** Consumes and returns the suggested file name of [pendingSplitPart] when launching the save picker. */
    fun consumePendingSplitPart(): String? {
        val next = pendingSplitPart ?: return null
        pendingSplitPart = null
        return next.name
    }

    /** Writes the current queued split part to [target], or cancels the remaining parts if `null`. */
    fun onSplitDestination(target: Place?) {
        val parts = splitParts
        if (parts.isEmpty()) return
        val gen = generation
        if (target == null) {
            finishMultiSplit(gen, failed = false)
            return
        }
        val (_, copy) = parts.first()
        splitParts = parts.drop(1)
        scope.launch {
            try {
                withContext(NonCancellable) {
                    try {
                        documents.write(copy, target)
                    } finally {
                        copy.close()
                    }
                }
                currentCoroutineContext().ensureActive()
                if (gen != generation) return@launch
                splitSavedCount++
                val remaining = splitParts
                if (remaining.isEmpty()) {
                    finishMultiSplit(gen, failed = false)
                } else {
                    pendingSplitPart = PendingSplitPart(splitSavedCount, remaining.first().first)
                }
            } catch (e: IOException) {
                toolFailed(gen, target, e)
                finishMultiSplit(gen, failed = true)
            } catch (e: IllegalArgumentException) {
                toolFailed(gen, target, e)
                finishMultiSplit(gen, failed = true)
            }
        }
    }

    private fun finishMultiSplit(gen: Int, failed: Boolean) {
        if (gen != generation) return
        releaseSplitParts()
        val saved = splitSavedCount
        splitSavedCount = 0
        if (!failed) progress = null
        if (saved > 0) {
            scope.launch {
                platform.notify(getPluralString(Res.plurals.split_saved_count, saved, saved))
            }
        }
    }

    private fun releaseSplitParts() {
        pendingSplitPart = null
        splitParts.forEach { it.second.close() }
        splitParts = emptyList()
    }

    private fun showCompared(shown: Compared?) {
        (compared as? Compared.Shown)?.comparison?.close()
        compared = shown
    }

    /** Releases the active comparison result, if any. */
    fun forgetCompared() = showCompared(null)

    /** Compares the two PDFs in [request], saving unsaved edits first when the open document is a side. */
    fun compare(request: CompareRequest) {
        val opened = currentOpened() ?: return
        if (opened.edits.saving || comparing || progress == ToolProgress.Running) return
        if (request.usesOpenDocument && opened.edits.unsaved) {
            val saving = Compared.Saving(request)
            showCompared(saving)
            saveThen { if (compared === saving) compare(request) }
            return
        }
        val gen = generation
        val analyzing = Compared.Analyzing(request)
        showCompared(analyzing)
        scope.launch {
            val outcome = try {
                Compared.Shown(request, analyzeCompare(opened, request))
            } catch (e: IOException) {
                Compared.Failed(request, e.message, needsPassword = e is PasswordException)
            } catch (e: IllegalArgumentException) {
                Compared.Failed(request, e.message, needsPassword = false)
            }
            if (gen == generation && compared === analyzing) compared = outcome else (outcome as? Compared.Shown)?.comparison?.close()
        }
    }

    private suspend fun analyzeCompare(opened: Opened, request: CompareRequest): Comparison {
        var made: Comparison? = null
        try {
            withContext(NonCancellable) {
                val fetched = mutableListOf<Copy>()
                suspend fun copyOf(side: CompareSide) = when (side) {
                    is CompareSide.OpenDocument -> opened.document.copy
                    is CompareSide.External -> documents.fetch(side.place).also { fetched += it }
                }
                fun passwordOf(side: CompareSide, given: String?) = when (side) {
                    is CompareSide.OpenDocument -> opened.document.openPassword
                    is CompareSide.External -> given
                }
                try {
                    val oldCopy = copyOf(request.old)
                    val newCopy = copyOf(request.new)
                    made = documents.compare(
                        oldCopy,
                        passwordOf(request.old, request.oldPassword),
                        newCopy,
                        passwordOf(request.new, request.newPassword),
                        owned = fetched,
                    )
                } catch (e: Exception) {
                    fetched.forEach { it.close() }
                    throw e
                }
            }
            currentCoroutineContext().ensureActive()
            return made!!.also { made = null }
        } finally {
            made?.close()
        }
    }

    /** Writes a PDF diff report for [comparison] to [to] and opens or notifies. */
    fun runCompareReport(comparison: Comparison, to: Place, name: String): Unit = runCopyTool(
        to,
        name,
        retry = { runCompareReport(comparison, to, name) },
        saveFirst = { false },
    ) {
        writeOwned(comparison.report(), to)
    }

    /** Signs the open PDF with a PKCS#12 certificate into [to] and opens or notifies. */
    fun runSignPdf(request: SignRequest, to: Place, name: String): Unit =
        runCopyTool(to, name, retry = { runSignPdf(request, to, name) }) { opened ->
            val signed = documents.signPdf(
                opened.document.copy,
                opened.document.openPassword,
                request.certBytes,
                request.certPassword,
                request.reason,
                request.location,
            )
            writeOwned(signed, to)
        }

    /** Removes the latest removable digital signature into [to] and opens or notifies. */
    fun removeLatestSignature(to: Place, name: String): Unit = runCopyTool(
        to = to,
        name = name,
        retry = { removeLatestSignature(to, name) },
        notifyFailure = true,
    ) { opened ->
        writeOwned(documents.removeLatestSignature(opened.document.copy, opened.document.openPassword), to)
    }

    /** Exports AcroForm values in [format] and delivers `(name, mimeType, bytes)` to [onReady]. */
    fun exportFormData(format: FormDataFormat, onReady: (name: String, mimeType: String, bytes: ByteArray) -> Unit) {
        val opened = currentOpened() ?: return
        if (!opened.document.isPdf) return
        val gen = generation
        scope.launch {
            try {
                val bytes = opened.document.exportFormData(format)
                if (gen != generation) return@launch
                val ext = if (format == FormDataFormat.Fdf) "fdf" else "xfdf"
                val mime = if (format == FormDataFormat.Fdf) "application/vnd.fdf" else "application/vnd.adobe.xfdf"
                onReady("${opened.document.name}.$ext", mime, bytes)
            } catch (e: IOException) {
                if (gen == generation) platform.notify(e.message ?: getString(Res.string.cant_edit))
            } catch (e: IllegalArgumentException) {
                if (gen == generation) platform.notify(e.message ?: getString(Res.string.cant_edit))
            }
        }
    }

    /** Imports FDF or XFDF form data [bytes] into the open PDF. */
    fun importFormData(bytes: ByteArray) {
        val opened = currentOpened() ?: return
        if (!opened.document.isPdf) return
        val gen = generation
        scope.launch {
            try {
                val count = opened.document.importFormData(bytes)
                if (gen != generation) return@launch
                if (count > 0) {
                    opened.edits.apply(Changed(null))
                    platform.notify(getPluralString(Res.plurals.form_data_imported, count, count))
                } else {
                    platform.notify(getString(Res.string.form_data_none_imported))
                }
            } catch (e: IOException) {
                if (gen == generation) platform.notify(e.message ?: getString(Res.string.cant_edit))
            } catch (e: IllegalArgumentException) {
                if (gen == generation) platform.notify(e.message ?: getString(Res.string.cant_edit))
            }
        }
    }

    /** Dismisses completed/failed tool status and releases any active comparison. */
    fun dismiss() {
        if (progress != ToolProgress.Running) progress = null
        forgetCompared()
    }

    /** Releases all transient tool state (queued split copies, comparison, status) when closing a document. */
    fun reset() {
        generation++
        releaseSplitParts()
        splitSavedCount = 0
        progress = null
        forgetCompared()
    }
}
