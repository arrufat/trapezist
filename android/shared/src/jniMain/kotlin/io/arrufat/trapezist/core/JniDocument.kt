package io.arrufat.trapezist.core

import io.arrufat.trapezist.Documents
import java.io.File
import java.io.IOException
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean
import kotlin.coroutines.cancellation.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExecutorCoroutineDispatcher
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.asCoroutineDispatcher
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withContext

/**
 * A document open through JNI. The C API wants one thread for every call but rendering, so
 * each document has a thread of its own, behind [onThread]; [JniRenderer]s draw beside it.
 */
internal class JniDocument private constructor(
    internal val handle: Long,
    private val thread: ExecutorCoroutineDispatcher,
    override val copy: FileCopy,
    /** Kept to open the copy again once it's saved anew */
    private val password: String?,
) : Document() {
    override val isReflowable: Boolean = Native.isReflowable(handle)

    override val isPdf: Boolean = Native.isPdf(handle)

    override val openPassword: String? get() = password

    init {
        pageSizes = sizesNow()
    }

    private fun sizesNow(): List<Size> = Native.pageSizes(handle).let { flat -> List(flat.size / 2) { Size(flat[2 * it], flat[2 * it + 1]) } }

    override suspend fun readPageSizes() = onThread { sizesNow() }

    override suspend fun removePages(pages: IntArray) = onThread { Native.deletePages(handle, pages) }

    override suspend fun reorderPages(pages: IntArray, before: Int) = onThread { Native.movePages(handle, pages, before) }

    override suspend fun turnPages(pages: IntArray, degrees: Int) = onThread { Native.rotatePages(handle, pages, degrees) }

    override suspend fun crop(pages: IntArray, margin: Float, toContent: Boolean, sameSize: Boolean) =
        onThread { Native.cropPages(handle, pages, margin, toContent, sameSize) }

    override suspend fun countMatches(pages: IntArray, query: String, options: SearchOptions): IntArray =
        onThread { Native.countMatches(handle, query, options.flags, pages) }

    override suspend fun croppedPages(): BooleanArray = onThread { Native.croppedPages(handle) }

    override suspend fun layers(): List<Layer> = onThread { Native.layers(handle).asList() }

    override suspend fun toggleLayer(index: Int) = onThread { Native.toggleLayer(handle, index) }

    override suspend fun setMetadata(key: String, value: String) = onThread { Native.setMetadata(handle, key, value) }

    override suspend fun setMetadataDate(key: String, epochSeconds: Long?) =
        onThread { Native.setMetadataDate(handle, key, epochSeconds == null, epochSeconds ?: 0L) }

    override suspend fun addBlankPage(at: Int, width: Float, height: Float) =
        onThread { Native.insertBlankPage(handle, at, width, height) }

    override suspend fun pageNumbering(page: Int): PageNumbering? = onThread { Native.pageNumbering(handle, page) }

    override suspend fun applyPageNumbering(page: Int, style: Int, prefix: String, start: Int) =
        onThread { Native.setPageNumbering(handle, page, style, prefix, start) }

    override suspend fun clearPageNumbering(page: Int) = onThread { Native.removePageNumbering(handle, page) }

    override suspend fun insertCopy(at: Int, copy: Copy) = onThread { Native.insertFile(handle, at, (copy as FileCopy).file.path) }

    /** On its own thread, beside the document's */
    override suspend fun rewrite(rewrite: Rewrite, password: String?): Copy = withContext(Dispatchers.IO) {
        val pw = password ?: this@JniDocument.password
        // Each option set's values count only with its bit set below
        val cc = rewrite.customCompress
        val mk = rewrite.marks
        val nup = rewrite.nUp
        val cut = rewrite.cut
        val pst = rewrite.poster
        val markRgb = mk?.let { channels(it.color) } ?: FloatArray(3)
        val intParams = intArrayOf(
            cc?.garbage ?: 0,
            cc?.imageDpi ?: 0,
            cc?.jpegQuality ?: 0,
            mk?.placement?.ordinal ?: 0,
            mk?.batesDigits ?: 0,
            nup?.perSheet ?: 0,
            cut?.cols ?: 0,
            cut?.rows ?: 0,
            pst?.fitAxis ?: 0,
            pst?.fitCount ?: 0,
        )
        val floatParams = floatArrayOf(
            mk?.size ?: 0f,
            markRgb[0], markRgb[1], markRgb[2],
            mk?.opacity ?: 0f,
            mk?.margin ?: 0f,
            mk?.atX ?: 0f,
            mk?.atY ?: 0f,
            nup?.sheetWidth ?: 0f,
            nup?.sheetHeight ?: 0f,
            nup?.margin ?: 0f,
            cut?.overlap ?: 0f,
            pst?.sheetWidth ?: 0f,
            pst?.sheetHeight ?: 0f,
            pst?.scale ?: 0f,
            pst?.margin ?: 0f,
            pst?.overlap ?: 0f,
        )
        val boolFlags = listOf(
            cc != null, cc?.objectStreams == true, cc?.maxEffort == true, cc?.cleanContent == true,
            cc?.sanitize == true, cc?.subsetFonts == true, cc?.grayscale == true,
            mk != null, mk?.batesStart != null,
            nup != null, nup?.borders == true,
            cut != null, cut?.rtl == true,
            pst != null, pst?.marks == true,
        ).foldIndexed(0) { i, all, on -> if (on) all or (1 shl i) else all }
        tempCopy(copy.file.parentFile, "rewritten", ".pdf", "rewritten") {
            Native.rewriteEx(
                copy.file.path, pw, it.path,
                rewrite.compression.ordinal, rewrite.flags, rewrite.password.ordinal, rewrite.userPassword, rewrite.ownerPassword,
                intParams, floatParams, boolFlags, mk?.batesStart ?: 0L, mk?.text,
            )
        }
    }

    override suspend fun extractPages(pages: IntArray): Copy = onThread {
        tempCopy(copy.file.parentFile, "pages", ".pdf", "pages") { Native.extractPages(handle, pages, it.path) }
    }

    private val renderers = mutableListOf<JniRenderer>()
    private val released = AtomicBoolean(false)

    override suspend fun renderer(name: String): Renderer {
        val created = JniRenderer.create(this, name)
        synchronized(renderers) { renderers += created }
        return created
    }

    /** Runs [block] on the document's thread, where every call but rendering belongs */
    private suspend fun <T> onThread(block: () -> T): T = withContext(thread) { block() }

    override suspend fun metadata(key: String) = onThread { Native.metadata(handle, key) }

    override suspend fun metadataDate(key: String) = onThread { Native.metadataDate(handle, key).takeIf { it != Long.MIN_VALUE } }

    override suspend fun readOutline() = onThread { Native.outline(handle).asList() }

    override suspend fun insertBookmark(title: String, page: Int, y: Float) = onThread { Native.addBookmark(handle, title, page, y) }

    override suspend fun bookmarkEdits(index: Int): Set<BookmarkEdit> = onThread {
        BookmarkEdit.entries.filterTo(mutableSetOf()) { Native.canEditBookmark(handle, index, it.ordinal) }
    }

    override suspend fun changeBookmark(index: Int, edit: BookmarkEdit, title: String?) =
        onThread { Native.editBookmark(handle, index, edit.ordinal, title) }

    override suspend fun readPageLabels() = onThread { Native.pageLabels(handle)?.asList() }

    override suspend fun readLinks(page: Int) = onThread { Native.pageLinks(handle, page).asList() }

    override suspend fun search(page: Int, query: String, options: SearchOptions) = onThread { Native.searchPage(handle, page, query, options.flags).asList() }

    override suspend fun textAt(page: Int, x: Float, y: Float) = onThread { Native.textAt(handle, page, x, y) }

    override suspend fun snapSelection(page: Int, points: FloatArray, mode: Int) = onThread {
        points.copyOf().also { Native.snapSelection(handle, page, it, mode) }
    }

    override suspend fun selectionRects(page: Int, ax: Float, ay: Float, bx: Float, by: Float) = onThread { Native.selectionRects(handle, page, ax, ay, bx, by) }

    override suspend fun selectionText(page: Int, ax: Float, ay: Float, bx: Float, by: Float) = onThread { Native.selectionText(handle, page, ax, ay, bx, by) }

    override suspend fun wordsFrom(page: Int, y: Float) = onThread { Native.wordsFrom(handle, page, y) }

    override suspend fun findNear(words: String, near: Int) = onThread { Native.findNear(handle, words, near) }

    override suspend fun annots(page: Int) = onThread { Native.pageAnnots(handle, page).asList() }

    override suspend fun addTextMarkup(page: Int, kind: Int, rects: FloatArray, rgb: FloatArray) = onThread { Native.addTextMarkup(handle, page, kind, rects, rgb) }

    override suspend fun remark(page: Int, id: Int, kind: Int, rgb: FloatArray) = onThread { Native.remark(handle, page, id, kind, rgb) }

    override suspend fun deleteAnnot(page: Int, id: Int) = onThread { Native.deleteAnnot(handle, page, id) }

    override suspend fun addInk(page: Int, strokes: IntArray, points: FloatArray, width: Float, rgb: FloatArray, opacity: Float) =
        onThread { Native.addInk(handle, page, strokes, points, width, rgb, opacity) }

    override suspend fun addNote(page: Int, x: Float, y: Float, rgb: FloatArray, text: String) = onThread { Native.addNote(handle, page, x, y, rgb, text) }

    override suspend fun setContents(page: Int, id: Int, text: String) = onThread { Native.setAnnotContents(handle, page, id, text) }

    override suspend fun addReply(page: Int, parent: Int, text: String) = onThread { Native.addReply(handle, page, parent, text) }

    override suspend fun addFreeText(page: Int, x: Float, y: Float, text: String, font: Int, size: Float, rgb: FloatArray) =
        onThread { Native.addFreeText(handle, page, x, y, text, font, size, rgb) }

    override suspend fun updateFreeText(page: Int, id: Int, text: String, font: Int, size: Float, rgb: FloatArray) =
        onThread { Native.updateFreeText(handle, page, id, text, font, size, rgb) }

    override suspend fun toggle(page: Int, id: Int) = onThread { Native.toggleWidget(handle, page, id) }

    override suspend fun fill(page: Int, id: Int, text: String) = onThread { Native.setTextWidgetValue(handle, page, id, text) }

    /** [signature]'s key is its picture's path */
    override suspend fun addSignature(page: Int, signature: Signature, x: Float, y: Float, width: Float, height: Float, ink: FloatArray?) =
        onThread { Native.addSignature(handle, page, signature.key, x, y, width, height, ink) }

    override suspend fun addImage(page: Int, image: Picture, x: Float, y: Float, maxWidth: Float, maxHeight: Float) =
        onThread { Native.addImage(handle, page, (image as BytePicture).bytes, x, y, maxWidth, maxHeight) }

    override suspend fun addShape(page: Int, shape: Int, ax: Float, ay: Float, bx: Float, by: Float, rgb: FloatArray, width: Float) =
        onThread { Native.addShape(handle, page, shape, ax, ay, bx, by, rgb, width) }

    override suspend fun addPolygon(page: Int, points: FloatArray, rgb: FloatArray, width: Float) =
        onThread { Native.addPolygon(handle, page, points, rgb, width) }

    override suspend fun addCaret(page: Int, x0: Float, y0: Float, x1: Float, y1: Float, rgb: FloatArray, text: String) =
        onThread { Native.addCaret(handle, page, x0, y0, x1, y1, rgb, text) }

    override suspend fun setStampImage(page: Int, id: Int, image: Picture) =
        onThread { Native.setStampImage(handle, page, id, (image as BytePicture).bytes) }

    override suspend fun addRedaction(page: Int, rects: FloatArray, rgb: FloatArray?, text: String, repeat: Boolean) =
        onThread { Native.addRedactionEx(handle, page, rects, rgb, text, repeat) }

    override suspend fun setOverlayText(page: Int, id: Int, text: String) =
        onThread { Native.setOverlayText(handle, page, id, text) }

    override suspend fun overlayText(page: Int, id: Int): String? =
        onThread { Native.overlayText(handle, page, id) }

    override suspend fun setOverlayRepeat(page: Int, id: Int, repeat: Boolean) =
        onThread { Native.setOverlayRepeat(handle, page, id, repeat) }

    override suspend fun overlayRepeats(page: Int, id: Int): Boolean =
        onThread { Native.overlayRepeats(handle, page, id) }

    override suspend fun copyAnnot(page: Int, id: Int): ByteArray =
        onThread { Native.copyAnnot(handle, page, id) }

    override suspend fun pasteAnnot(page: Int, data: ByteArray, x: Float?, y: Float?): Int =
        onThread { Native.pasteAnnot(handle, page, data, x != null && y != null, x ?: 0f, y ?: 0f) }

    override suspend fun insertLinks(page: Int, rects: FloatArray, uri: String) =
        onThread { Native.addLinks(handle, page, rects, uri) }

    override suspend fun addField(page: Int, kind: Int, x0: Float, y0: Float, x1: Float, y1: Float, join: Int): Int =
        onThread { Native.addField(handle, page, kind, x0, y0, x1, y1, join) }

    override suspend fun fieldProps(page: Int, id: Int): FieldProps =
        onThread { Native.fieldProps(handle, page, id) }

    override suspend fun setFieldProps(page: Int, id: Int, props: FieldProps) = onThread {
        val labels = props.options.takeIf { it.isNotEmpty() }?.map { it.label }?.toTypedArray()
        val values = props.options.takeIf { it.isNotEmpty() }?.map { it.exportValue }?.toTypedArray()
        Native.setFieldProps(
            handle, page, id, props.name, props.tooltip, props.value,
            props.readOnly, props.required, props.multiline, labels, values,
        )
    }

    override suspend fun setChoiceValue(page: Int, id: Int, value: String) =
        onThread { Native.setChoiceValue(handle, page, id, value) }

    override suspend fun textBlockAt(page: Int, x: Float, y: Float): TextBlock? =
        onThread { Native.textBlockAt(handle, page, x, y) }

    override suspend fun replaceText(
        page: Int,
        remove: FloatArray,
        text: String,
        originX: Float,
        originY: Float,
        wrap: TextWrap?,
        recognized: Boolean,
        alignment: Int,
        spacing: Float,
        styles: List<StyleRun>,
    ): Boolean = onThread {
        val edges = wrap?.let { floatArrayOf(it.left, it.right, it.pitch) }
        val (ints, floats, names) = StyleRun.flatten(styles)
        Native.replaceText(
            handle, page, remove, text, originX, originY, edges, wrap?.alignment?.ordinal ?: 0,
            alignment, spacing, ints, floats, names, recognized,
        )
    }

    override suspend fun retypeWholeFont(text: String, styles: List<StyleRun>?): WholeFont? {
        if (styles.isNullOrEmpty()) return null
        return onThread {
            val (ints, floats, names) = StyleRun.flatten(styles)
            Native.retypeWholeFont(handle, text, ints, floats, names)?.let { (run, bytes) ->
                styles[run.toInt()].familyName?.let { WholeFont(it, bytes) }
            }
        }
    }

    override suspend fun fontFamilies(): List<InstalledFont> = onThread {
        Native.fontFamilies().toList().chunked(2) { (name, path) -> InstalledFont(name, path) }
    }

    override suspend fun documentFamilies(): List<DocumentFamily> = onThread { Native.documentFamilies(handle).asList() }

    override suspend fun documentFontFile(id: Int): ByteArray? = onThread { Native.documentFontFile(handle, id) }

    override suspend fun tableAt(page: Int, x: Float, y: Float, csv: Boolean): String? =
        onThread { Native.tableAt(handle, page, x, y, csv) }

    override suspend fun imageAt(page: Int, x: Float, y: Float): Boolean =
        onThread { Native.imageAt(handle, page, x, y) }

    override suspend fun extractImage(page: Int, x: Float, y: Float): ExtractedImage? =
        onThread { Native.extractImage(handle, page, x, y) }

    override suspend fun renderAreaPng(page: Int, x0: Float, y0: Float, x1: Float, y1: Float, scale: Float): ByteArray =
        onThread { Native.renderAreaPng(handle, page, x0, y0, x1, y1, scale) }

    override suspend fun hasFormFields(): Boolean = onThread { Native.hasFormFields(handle) }

    override suspend fun exportFormData(format: FormDataFormat): ByteArray =
        onThread { Native.exportFormData(handle, format.ordinal, "$name.pdf") }

    override suspend fun importFormData(bytes: ByteArray): Int =
        onThread { Native.importFormData(handle, bytes) }

    override suspend fun fonts(): List<FontInfo> = onThread { Native.fonts(handle).asList() }

    override suspend fun attachments(): List<AttachmentInfo> = onThread { Native.attachments(handle).asList() }

    override suspend fun attachmentData(attachment: AttachmentInfo): ByteArray =
        onThread { Native.attachmentData(handle, attachment.page, attachment.indexOrObjNum) }

    override suspend fun addAttachment(name: String, data: ByteArray) =
        onThread { Native.addAttachment(handle, name, data) }

    override suspend fun addAttachmentIcon(page: Int, x: Float, y: Float, name: String, data: ByteArray): Int =
        onThread { Native.addAttachmentIcon(handle, page, x, y, name, data) }

    override suspend fun removeAttachment(attachment: AttachmentInfo) =
        onThread { Native.removeAttachment(handle, attachment.page, attachment.indexOrObjNum) }

    override suspend fun signatures(): List<SignatureInfo> = onThread { Native.listSignatures(handle).asList() }

    /** From the copy, opened apart on a thread of its own, so the document's goes on */
    override suspend fun checkedSignatures(): List<SignatureInfo> =
        withContext(Dispatchers.IO) { Native.checkSignatures(copy.file.path, password).asList() }

    override suspend fun hasRecognizedText(): Boolean = onThread { Native.hasRecognizedText(handle) }

    override suspend fun recognizePages(pages: IntArray, language: String, skipText: Boolean, onProgress: (done: Int) -> Unit): Int {
        val task = Native.newTask()
        val caller = currentCoroutineContext()
        var added = 0
        try {
            coroutineScope {
                // Reports progress until the pages are read, and stops reading if the caller is cancelled
                val watch = launch {
                    try {
                        while (true) {
                            onProgress(Native.taskDone(task))
                            delay(150)
                        }
                    } catch (e: CancellationException) {
                        if (!caller.isActive) Native.stopTask(task)
                        throw e
                    }
                }
                // Not cancellable: the task stops it, and it has to end before the task is freed
                added = withContext(NonCancellable) {
                    onThread { Native.recognizePages(handle, pages.takeIf { it.isNotEmpty() }, language, skipText, task) }
                }
                watch.cancel()
            }
        } catch (e: CancellationException) {
            // Done just as it was cancelled: the text is laid over the pages
            if (added > 0) return added
            throw e
        } finally {
            Native.freeTask(task)
        }
        return added
    }

    override suspend fun removeRecognizedText(pages: IntArray): Int =
        onThread { Native.removeRecognizedText(handle, pages.takeIf { it.isNotEmpty() }) }

    override suspend fun needsRepair(): Boolean = onThread { Native.needsRepair(handle) }

    override suspend fun isUnrestricted(password: String?): Boolean = withContext(Dispatchers.IO) {
        Native.isUnrestricted(copy.file.path, password ?: this@JniDocument.password)
    }

    override suspend fun export(format: ExportFormat, pages: IntArray?, dpi: Int): Copy = onThread {
        val chosen = pages?.takeIf { it.isNotEmpty() }
        val suffix = if (format.zipped(chosen?.size ?: pageCount)) ".zip" else ".${format.extension}"
        tempCopy(copy.file.parentFile, "export", suffix, name) { Native.exportFile(handle, format.ordinal, chosen, dpi, name, it.path) }
    }

    override suspend fun hasRedactions() = onThread { Native.hasRedactions(handle) }

    override suspend fun applyRedactions() = onThread { Native.applyRedactions(handle) }

    override suspend fun transformAnnot(page: Int, id: Int, matrix: FloatArray, borderScale: Float) = onThread { Native.transformAnnot(handle, page, id, matrix, borderScale) }

    override suspend fun setAnnotStyle(page: Int, id: Int, rgb: FloatArray?, width: Float) = onThread { Native.setAnnotStyle(handle, page, id, rgb, width) }

    override suspend fun undoable() = onThread { Native.canUndo(handle) to Native.canRedo(handle) }

    override suspend fun undoEdit() = onThread { Native.undo(handle) }

    override suspend fun redoEdit() = onThread { Native.redo(handle) }

    override suspend fun saveToCopy(): Boolean = onThread {
        if (Native.canSaveIncrementally(handle)) {
            Native.save(handle, copy.file.path, true)
            false
        } else {
            // Written whole beside it, then moved over it
            Native.save(handle, copy.file.path, false)
            true
        }
    }

    override suspend fun checkpoint(): Boolean = onThread {
        Native.canSaveIncrementally(handle).also {
            if (it) {
                Native.save(handle, copy.file.path, true)
                copy.kept = true
            }
        }
    }

    override suspend fun reload(options: Options): Document {
        withContext(Dispatchers.IO) { release() }
        return try {
            open(copy, password, options)
        } catch (e: Exception) {
            copy.close()
            throw e
        }
    }

    override fun close() {
        release()
        copy.close()
    }

    private fun release() {
        if (!released.compareAndSet(false, true)) return
        synchronized(renderers) {
            renderers.forEach { it.close() }
            renderers.clear()
        }
        runBlocking(thread) { Native.close(handle) }
        thread.close()
    }

    companion object {
        /**
         * Opens [copy], which the document then owns; on failure it stays the caller's.
         * @throws PasswordException if [password] is needed, or wrong
         */
        @Throws(IOException::class)
        suspend fun open(copy: FileCopy, password: String?, options: Options): Document {
            val thread = Executors.newSingleThreadExecutor { Thread(it, "tpz-doc") }.asCoroutineDispatcher()
            return try {
                withContext(thread) {
                    val handle = Native.open(copy.file.path, password, options.em, options.publisherStyles, options.bookFont, options.maxStore)
                    JniDocument(handle, thread, copy, password)
                }
            } catch (e: Exception) {
                thread.close()
                throw e
            }
        }
    }
}

/**
 * A document copied into the app's files: MuPDF opens paths, and reopening a content URI's
 * file descriptor as /proc/self/fd/N needs read access to the file behind it, which apps lack
 */
internal class FileCopy(val file: File, name: String) : Copy(name) {
    override val key: String get() = file.path

    override fun close() {
        if (!kept) file.delete()
    }
}

/**
 * A comparison in the core, which reads its PDFs again by path for a report: [owned] stay
 * until it's closed. Freed once closed and no report is being written.
 */
private class JniComparison(
    private val handle: Long,
    result: CompareResult,
    private val owned: List<Copy>,
    private val copies: File,
) : Comparison(result) {
    private var writing = 0
    private var closed = false

    override suspend fun report(): Copy = withContext(Dispatchers.IO) {
        synchronized(this@JniComparison) {
            if (closed) throw IOException("The comparison was closed")
            writing++
        }
        try {
            copies.mkdirs()
            tempCopy(copies, "compare", ".pdf", "comparison") { Native.comparisonWriteReport(handle, it.path) }
        } finally {
            synchronized(this@JniComparison) {
                writing--
                if (closed && writing == 0) free()
            }
        }
    }

    override fun close() {
        synchronized(this) {
            if (closed) return
            closed = true
            if (writing == 0) free()
        }
    }

    private fun free() {
        Native.freeComparison(handle)
        owned.forEach { it.close() }
    }
}

/** A new file in [dir], named from [prefix] and [suffix], that [write] fills; deleted if that fails */
internal inline fun tempCopy(dir: File?, prefix: String, suffix: String, name: String, write: (File) -> Unit): FileCopy {
    val file = File.createTempFile(prefix, suffix, dir)
    try {
        write(file)
    } catch (e: Exception) {
        file.delete()
        throw e
    }
    return FileCopy(file, name)
}

/** Android's and the desktop's documents: copies in [copies], which the core opens by path */
internal abstract class JniDocuments(protected val copies: File) : Documents {
    override suspend fun setAnnotAuthor(name: String?) = Native.setAnnotAuthor(name)

    override suspend fun open(copy: Copy, password: String?, options: Document.Options): Document =
        JniDocument.open(copy as FileCopy, password, options)

    override suspend fun copyOf(key: String, name: String): Copy? = withContext(Dispatchers.IO) {
        val file = File(key)
        FileCopy(file, name).takeIf { file.parentFile == copies && file.isFile }?.apply { kept = true }
    }

    override val appVersion: String get() = Probes.appVersion
    override val ocrAvailable: Boolean get() = Probes.ocrAvailable
    override val signingAvailable: Boolean get() = Probes.signingAvailable
    override val recolorAvailable: Boolean get() = Probes.recolorAvailable

    override suspend fun ocrLanguages(): List<String> = withContext(Dispatchers.IO) {
        Native.ocrLanguages().asList()
    }

    override suspend fun mergePdfs(copies: List<Copy>, passwords: List<String?>): Copy = withContext(Dispatchers.IO) {
        this@JniDocuments.copies.mkdirs()
        val paths = copies.map { (it as FileCopy).file.path }.toTypedArray()
        val pws = Array(copies.size) { passwords.getOrNull(it) }
        tempCopy(this@JniDocuments.copies, "merged", ".pdf", "merged") { Native.merge(paths, pws, it.path) }
    }

    override suspend fun splitPdf(copy: Copy, password: String?, mode: SplitMode): List<Pair<String, Copy>> = withContext(Dispatchers.IO) {
        copies.mkdirs()
        // Opened and parsed once for all the parts
        val split = Native.splitOpen((copy as FileCopy).file.path, password)
        val results = mutableListOf<Pair<String, Copy>>()
        try {
            for (part in mode.parts(copy.name) { Native.splitPageCount(split) }) {
                results += "${part.name}.pdf" to tempCopy(copies, "split", ".pdf", part.name) { Native.splitPart(split, part.pages, it.path) }
            }
        } catch (e: Exception) {
            results.forEach { it.second.close() }
            throw e
        } finally {
            Native.splitClose(split)
        }
        results
    }

    override suspend fun compare(oldCopy: Copy, oldPassword: String?, newCopy: Copy, newPassword: String?, owned: List<Copy>): Comparison =
        withContext(Dispatchers.IO) {
            val handle = Native.compareAnalyze((oldCopy as FileCopy).file.path, oldPassword, (newCopy as FileCopy).file.path, newPassword)
            val result = try {
                Native.comparisonResult(handle)
            } catch (e: Exception) {
                Native.freeComparison(handle)
                throw e
            }
            JniComparison(handle, result, owned, copies)
        }

    override suspend fun signPdf(
        copy: Copy,
        password: String?,
        certBytes: ByteArray,
        certPassword: String,
        reason: String?,
        location: String?,
    ): Copy = withContext(Dispatchers.IO) {
        copies.mkdirs()
        tempCopy(copies, "signed", ".pdf", "${copy.name}-signed") {
            Native.signDocument((copy as FileCopy).file.path, password, certBytes, certPassword, reason, location, it.path)
        }
    }

    override suspend fun removeLatestSignature(copy: Copy, password: String?): Copy = withContext(Dispatchers.IO) {
        copies.mkdirs()
        tempCopy(copies, "unsigned", ".pdf", copy.name) { Native.removeLatestSignature((copy as FileCopy).file.path, password, it.path) }
    }

    /** What the core can do, asked once */
    private object Probes {
        val appVersion: String by lazy { Native.version() }
        val ocrAvailable: Boolean by lazy { Native.ocrAvailable() }
        val signingAvailable: Boolean by lazy { Native.signingAvailable() }
        val recolorAvailable: Boolean by lazy { Native.recolorAvailable() }
    }
}
