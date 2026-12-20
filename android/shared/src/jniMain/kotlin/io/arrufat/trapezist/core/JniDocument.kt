package io.arrufat.trapezist.core

import java.io.File
import java.io.IOException
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExecutorCoroutineDispatcher
import kotlinx.coroutines.asCoroutineDispatcher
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
        val file = File.createTempFile("rewritten", ".pdf", copy.file.parentFile)
        val pw = password ?: this@JniDocument.password
        try {
            if (!rewrite.isExtended) {
                Native.rewrite(
                    copy.file.path, pw, file.path,
                    rewrite.compression.ordinal, rewrite.flags, rewrite.password.ordinal, rewrite.userPassword, rewrite.ownerPassword,
                )
            } else {
                val cc = rewrite.customCompress
                val mk = rewrite.marks
                val nup = rewrite.nUp
                val cut = rewrite.cut
                val pst = rewrite.poster
                val markRgb = mk?.let { channels(it.color) } ?: floatArrayOf(0.5f, 0.5f, 0.5f)
                val intParams = intArrayOf(
                    cc?.garbage ?: 3,
                    cc?.imageDpi ?: 0,
                    cc?.jpegQuality ?: 0,
                    mk?.placement?.ordinal ?: 0,
                    mk?.batesDigits ?: 6,
                    nup?.perSheet ?: 2,
                    cut?.cols ?: 0,
                    cut?.rows ?: 0,
                    pst?.fitAxis ?: 0,
                    pst?.fitCount ?: 0,
                )
                val floatParams = floatArrayOf(
                    mk?.size ?: 72f,
                    markRgb[0], markRgb[1], markRgb[2],
                    mk?.opacity ?: 0.3f,
                    mk?.margin ?: 36f,
                    mk?.atX ?: 0.5f,
                    mk?.atY ?: 0.5f,
                    nup?.sheetWidth ?: 0f,
                    nup?.sheetHeight ?: 0f,
                    nup?.margin ?: 0f,
                    cut?.overlap ?: 0f,
                    pst?.sheetWidth ?: 595.28f,
                    pst?.sheetHeight ?: 841.89f,
                    pst?.scale ?: 2f,
                    pst?.margin ?: 28.35f,
                    pst?.overlap ?: 28.35f,
                )
                var boolFlags = 0
                if (cc != null) boolFlags = boolFlags or (1 shl 0)
                if (cc?.objectStreams ?: true) boolFlags = boolFlags or (1 shl 1)
                if (cc?.maxEffort == true) boolFlags = boolFlags or (1 shl 2)
                if (cc?.cleanContent == true) boolFlags = boolFlags or (1 shl 3)
                if (cc?.sanitize == true) boolFlags = boolFlags or (1 shl 4)
                if (cc?.subsetFonts == true) boolFlags = boolFlags or (1 shl 5)
                if (cc?.grayscale == true) boolFlags = boolFlags or (1 shl 6)
                if (mk != null) boolFlags = boolFlags or (1 shl 7)
                if (mk?.batesStart != null) boolFlags = boolFlags or (1 shl 8)
                if (nup != null) boolFlags = boolFlags or (1 shl 9)
                if (nup?.borders == true) boolFlags = boolFlags or (1 shl 10)
                if (cut != null) boolFlags = boolFlags or (1 shl 11)
                if (cut?.rtl == true) boolFlags = boolFlags or (1 shl 12)
                if (pst != null) boolFlags = boolFlags or (1 shl 13)
                if (pst?.marks ?: true) boolFlags = boolFlags or (1 shl 14)
                Native.rewriteEx(
                    copy.file.path, pw, file.path,
                    rewrite.compression.ordinal, rewrite.flags, rewrite.password.ordinal, rewrite.userPassword, rewrite.ownerPassword,
                    intParams, floatParams, boolFlags, mk?.batesStart ?: 1L, mk?.text,
                )
            }
        } catch (e: Exception) {
            file.delete()
            throw e
        }
        FileCopy(file, "rewritten")
    }

    override suspend fun extractPages(pages: IntArray): Copy = onThread {
        val file = File.createTempFile("pages", ".pdf", copy.file.parentFile)
        try {
            Native.extractPages(handle, pages, file.path)
        } catch (e: Exception) {
            file.delete()
            throw e
        }
        FileCopy(file, "pages")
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
    override suspend fun addSignature(page: Int, signature: Signature, x: Float, y: Float, width: Float, height: Float) =
        onThread { Native.addSignature(handle, page, signature.key, x, y, width, height) }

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
        font: Int,
        size: Float,
        rgb: FloatArray?,
        recognized: Boolean,
    ) = onThread { Native.replaceText(handle, page, remove, text, originX, originY, font, size, rgb, recognized) }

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

    override suspend fun signatures(): List<SignatureInfo> = onThread { Native.signatures(handle).asList() }

    override suspend fun hasRecognizedText(): Boolean = onThread { Native.hasRecognizedText(handle) }

    override suspend fun recognizePages(pages: IntArray, language: String, skipText: Boolean): Int =
        onThread { Native.recognizePages(handle, pages.takeIf { it.isNotEmpty() }, language, skipText) }

    override suspend fun removeRecognizedText(pages: IntArray): Int =
        onThread { Native.removeRecognizedText(handle, pages.takeIf { it.isNotEmpty() }) }

    override suspend fun needsRepair(): Boolean = onThread { Native.needsRepair(handle) }

    override suspend fun isUnrestricted(password: String?): Boolean = withContext(Dispatchers.IO) {
        Native.isUnrestricted(copy.file.path, password ?: this@JniDocument.password)
    }

    override suspend fun export(format: ExportFormat, pages: IntArray?, dpi: Int): Copy = onThread {
        val chosen = pages?.takeIf { it.isNotEmpty() } ?: IntArray(pageCount) { it }
        if (format.perPage) {
            if (chosen.size == 1) {
                val bytes = Native.exportMemory(handle, format.ordinal, chosen, dpi)
                val file = File.createTempFile("export", ".${format.extension}", copy.file.parentFile)
                try {
                    file.writeBytes(bytes)
                } catch (e: Exception) {
                    file.delete()
                    throw e
                }
                FileCopy(file, name)
            } else {
                val digits = maxOf(1, pageCount.toString().length)
                val entries = chosen.map { p ->
                    val label = (p + 1).toString().padStart(digits, '0')
                    "$name-$label.${format.extension}" to Native.exportMemory(handle, format.ordinal, intArrayOf(p), dpi)
                }
                val zipBytes = Zip.write(entries)
                val file = File.createTempFile("export", ".zip", copy.file.parentFile)
                try {
                    file.writeBytes(zipBytes)
                } catch (e: Exception) {
                    file.delete()
                    throw e
                }
                FileCopy(file, name)
            }
        } else {
            val file = File.createTempFile("export", ".${format.extension}", copy.file.parentFile)
            try {
                Native.exportFile(handle, format.ordinal, pages?.takeIf { it.isNotEmpty() }, dpi, file.path)
            } catch (e: Exception) {
                file.delete()
                throw e
            }
            FileCopy(file, name)
        }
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

/** Shared file-backed Documents operations for Android and Desktop JVM */
internal object JniDocuments {
    val appVersion: String by lazy { Native.version() }
    val ocrAvailable: Boolean by lazy { Native.ocrAvailable() }
    val signingAvailable: Boolean by lazy { Native.signingAvailable() }
    val recolorAvailable: Boolean by lazy { Native.recolorAvailable() }

    suspend fun ocrLanguages(): List<String> = withContext(Dispatchers.IO) {
        Native.ocrLanguages().asList()
    }

    suspend fun mergePdfs(copiesDir: File, copies: List<Copy>, passwords: List<String?>): Copy = withContext(Dispatchers.IO) {
        copiesDir.mkdirs()
        val paths = copies.map { (it as FileCopy).file.path }.toTypedArray()
        val pws = Array(copies.size) { passwords.getOrNull(it) }
        val out = File.createTempFile("merged", ".pdf", copiesDir)
        try {
            Native.merge(paths, pws, out.path)
        } catch (e: Exception) {
            out.delete()
            throw e
        }
        FileCopy(out, "merged")
    }

    suspend fun splitPdf(copiesDir: File, copy: Copy, password: String?, mode: SplitMode): List<Pair<String, Copy>> = withContext(Dispatchers.IO) {
        copiesDir.mkdirs()
        val src = (copy as FileCopy).file.path
        val stem = copy.name.ifBlank { "document" }
        val results = mutableListOf<Pair<String, Copy>>()
        try {
            when (mode) {
                is SplitMode.Range -> {
                    val out = File.createTempFile("split", ".pdf", copiesDir)
                    Native.splitPages(src, password, mode.pages, out.path)
                    results += "$stem-extracted.pdf" to FileCopy(out, "$stem-extracted")
                }
                is SplitMode.EveryN, SplitMode.EachPage -> {
                    val total = Native.filePageCount(src, password)
                    val step = if (mode is SplitMode.EveryN) maxOf(1, mode.count) else 1
                    val label = if (mode is SplitMode.EveryN) "part" else "page"
                    val parts = (total + step - 1) / step
                    val digits = maxOf(1, parts.toString().length)
                    for (part in 0 until parts) {
                        val start = part * step
                        val end = minOf(start + step, total)
                        val pages = IntArray(end - start) { start + it }
                        val num = (part + 1).toString().padStart(digits, '0')
                        val name = "$stem-$label-$num"
                        val out = File.createTempFile("split", ".pdf", copiesDir)
                        Native.splitPages(src, password, pages, out.path)
                        results += "$name.pdf" to FileCopy(out, name)
                    }
                }
            }
        } catch (e: Exception) {
            results.forEach { it.second.close() }
            throw e
        }
        results
    }

    suspend fun compareAnalyze(oldCopy: Copy, oldPassword: String?, newCopy: Copy, newPassword: String?): CompareResult =
        withContext(Dispatchers.IO) {
            Native.compareAnalyze((oldCopy as FileCopy).file.path, oldPassword, (newCopy as FileCopy).file.path, newPassword)
        }

    suspend fun compareReport(copiesDir: File, oldCopy: Copy, oldPassword: String?, newCopy: Copy, newPassword: String?): Copy =
        withContext(Dispatchers.IO) {
            copiesDir.mkdirs()
            val out = File.createTempFile("compare", ".pdf", copiesDir)
            try {
                Native.compareReport((oldCopy as FileCopy).file.path, oldPassword, (newCopy as FileCopy).file.path, newPassword, out.path)
            } catch (e: Exception) {
                out.delete()
                throw e
            }
            FileCopy(out, "comparison")
        }

    suspend fun signPdf(
        copiesDir: File,
        copy: Copy,
        password: String?,
        certBytes: ByteArray,
        certPassword: String,
        reason: String?,
        location: String?,
    ): Copy = withContext(Dispatchers.IO) {
        copiesDir.mkdirs()
        val out = File.createTempFile("signed", ".pdf", copiesDir)
        try {
            Native.signDocument((copy as FileCopy).file.path, password, certBytes, certPassword, reason, location, out.path)
        } catch (e: Exception) {
            out.delete()
            throw e
        }
        FileCopy(out, "${copy.name}-signed")
    }

    suspend fun removeLatestSignature(copiesDir: File, copy: Copy, password: String?): Copy = withContext(Dispatchers.IO) {
        copiesDir.mkdirs()
        val out = File.createTempFile("unsigned", ".pdf", copiesDir)
        try {
            Native.removeLatestSignature((copy as FileCopy).file.path, password, out.path)
        } catch (e: Exception) {
            out.delete()
            throw e
        }
        FileCopy(out, copy.name)
    }
}
