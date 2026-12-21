package io.arrufat.trapezist.core

/**
 * JNI bindings to `src/capi/jni.zig`. Native handles are raw pointers; document methods must be
 * invoked on the document's single thread, and render methods on the render context's thread.
 */
internal object Native {
    init {
        System.getProperty("tpz.jni")?.takeIf { it.isNotBlank() }?.let(System::load) ?: System.loadLibrary("trapezist")
    }

    /** @throws PasswordException if a password is required or incorrect */
    @JvmStatic external fun open(path: String, password: String?, em: Float, publisherStyles: Boolean, bookFont: Int, maxStore: Long): Long

    @JvmStatic external fun close(doc: Long)

    @JvmStatic external fun isReflowable(doc: Long): Boolean

    @JvmStatic external fun metadata(doc: Long, key: String): String?

    /** Returns Unix seconds, or [Long.MIN_VALUE] if absent or unparseable. */
    @JvmStatic external fun metadataDate(doc: Long, key: String): Long

    @JvmStatic external fun outline(doc: Long): Array<OutlineItem>

    @JvmStatic external fun cropPages(doc: Long, pages: IntArray, margin: Float, toContent: Boolean, sameSize: Boolean)

    @JvmStatic external fun croppedPages(doc: Long): BooleanArray

    @JvmStatic external fun countMatches(doc: Long, query: String, flags: Int, pages: IntArray): IntArray

    @JvmStatic external fun layers(doc: Long): Array<Layer>

    @JvmStatic external fun toggleLayer(doc: Long, index: Int)

    @JvmStatic external fun setMetadata(doc: Long, key: String, value: String)

    @JvmStatic external fun addImage(doc: Long, page: Int, image: ByteArray, x: Float, y: Float, maxW: Float, maxH: Float): Int

    @JvmStatic external fun addShape(doc: Long, page: Int, shape: Int, ax: Float, ay: Float, bx: Float, by: Float, rgb: FloatArray, width: Float): Int

    @JvmStatic external fun hasRedactions(doc: Long): Boolean

    @JvmStatic external fun applyRedactions(doc: Long): Int

    @JvmStatic external fun addBookmark(doc: Long, title: String, page: Int, y: Float): Int

    @JvmStatic external fun canEditBookmark(doc: Long, index: Int, edit: Int): Boolean

    @JvmStatic external fun editBookmark(doc: Long, index: Int, edit: Int, title: String?): Int

    @JvmStatic external fun pageLabels(doc: Long): Array<String?>?

    @JvmStatic external fun pageLinks(doc: Long, page: Int): Array<Link>

    @JvmStatic external fun searchPage(doc: Long, page: Int, query: String, flags: Int): Array<SearchMatch>

    @JvmStatic external fun textAt(doc: Long, page: Int, x: Float, y: Float): Boolean

    /** Widens `[ax, ay, bx, by]` in place to character (`0`), word (`1`), or line (`2`) bounds. */
    @JvmStatic external fun snapSelection(doc: Long, page: Int, points: FloatArray, mode: Int)

    @JvmStatic external fun selectionRects(doc: Long, page: Int, ax: Float, ay: Float, bx: Float, by: Float): FloatArray

    @JvmStatic external fun selectionText(doc: Long, page: Int, ax: Float, ay: Float, bx: Float, by: Float): String?

    @JvmStatic external fun wordsFrom(doc: Long, page: Int, y: Float): String?

    @JvmStatic external fun findNear(doc: Long, words: String, near: Int): FloatArray?

    @JvmStatic external fun isPdf(doc: Long): Boolean

    @JvmStatic external fun pageAnnots(doc: Long, page: Int): Array<Annot>

    @JvmStatic external fun setAnnotAuthor(name: String?)

    @JvmStatic external fun addTextMarkup(doc: Long, page: Int, kind: Int, rects: FloatArray, rgb: FloatArray): Int

    @JvmStatic external fun remark(doc: Long, page: Int, id: Int, kind: Int, rgb: FloatArray): Int

    @JvmStatic external fun deleteAnnot(doc: Long, page: Int, id: Int)

    @JvmStatic external fun addInk(doc: Long, page: Int, strokes: IntArray, points: FloatArray, width: Float, rgb: FloatArray, opacity: Float): Int

    @JvmStatic external fun setAnnotStyle(doc: Long, page: Int, id: Int, rgb: FloatArray?, width: Float)

    @JvmStatic external fun addNote(doc: Long, page: Int, x: Float, y: Float, rgb: FloatArray, text: String): Int

    @JvmStatic external fun setAnnotContents(doc: Long, page: Int, id: Int, text: String)

    @JvmStatic external fun addReply(doc: Long, page: Int, parent: Int, text: String): Int

    @JvmStatic external fun addFreeText(doc: Long, page: Int, x: Float, y: Float, text: String, font: Int, size: Float, rgb: FloatArray): Int

    @JvmStatic external fun updateFreeText(doc: Long, page: Int, id: Int, text: String, font: Int, size: Float, rgb: FloatArray)

    @JvmStatic external fun toggleWidget(doc: Long, page: Int, id: Int)

    @JvmStatic external fun setTextWidgetValue(doc: Long, page: Int, id: Int, text: String)

    @JvmStatic external fun addSignature(doc: Long, page: Int, path: String, x: Float, y: Float, maxW: Float, maxH: Float, ink: FloatArray?): Int

    @JvmStatic external fun transformAnnot(doc: Long, page: Int, id: Int, matrix: FloatArray, borderScale: Float)

    @JvmStatic external fun canUndo(doc: Long): Boolean

    @JvmStatic external fun canRedo(doc: Long): Boolean

    @JvmStatic external fun undo(doc: Long): IntArray

    @JvmStatic external fun redo(doc: Long): IntArray

    @JvmStatic external fun deletePages(doc: Long, pages: IntArray)

    @JvmStatic external fun movePages(doc: Long, pages: IntArray, before: Int)

    @JvmStatic external fun rotatePages(doc: Long, pages: IntArray, degrees: Int)

    @JvmStatic external fun insertFile(doc: Long, at: Int, path: String): Int

    @JvmStatic external fun extractPages(doc: Long, pages: IntArray, path: String)

    @JvmStatic external fun canSaveIncrementally(doc: Long): Boolean

    /** Incremental saves must target the opened file path. */
    @JvmStatic external fun save(doc: Long, path: String, incremental: Boolean)

    /** Flattened `[w0, h0, w1, h1, ...]` in page points. */
    @JvmStatic external fun pageSizes(doc: Long): FloatArray

    @JvmStatic external fun newRenderContext(doc: Long): Long

    @JvmStatic external fun freeRenderContext(ctx: Long)

    /** Renders [page] at [scale] px/pt; clips to `(clipX, clipY, clipW, clipH)` when `clipW > 0`. Single-threaded per `ctx`. */
    @JvmStatic external fun renderPage(
        doc: Long,
        ctx: Long,
        page: Int,
        scale: Float,
        rotation: Int,
        dark: Boolean,
        clipX: Int,
        clipY: Int,
        clipW: Int,
        clipH: Int,
    ): NativeBitmap

    @JvmStatic external fun renderThumbnail(doc: Long, ctx: Long, page: Int, width: Int, height: Int, dark: Boolean): NativeBitmap

    @JvmStatic external fun version(): String

    @JvmStatic external fun ocrAvailable(): Boolean

    @JvmStatic external fun signingAvailable(): Boolean

    @JvmStatic external fun recolorAvailable(): Boolean

    @JvmStatic external fun ocrLanguages(): Array<String>

    @JvmStatic external fun setMetadataDate(doc: Long, key: String, clear: Boolean, seconds: Long)

    @JvmStatic external fun addPolygon(doc: Long, page: Int, points: FloatArray, rgb: FloatArray, width: Float): Int

    @JvmStatic external fun addCaret(doc: Long, page: Int, x0: Float, y0: Float, x1: Float, y1: Float, rgb: FloatArray, text: String): Int

    @JvmStatic external fun setStampImage(doc: Long, page: Int, id: Int, image: ByteArray)

    @JvmStatic external fun addRedactionEx(doc: Long, page: Int, rects: FloatArray, rgb: FloatArray?, text: String, repeat: Boolean): Int

    @JvmStatic external fun setOverlayText(doc: Long, page: Int, id: Int, text: String)

    @JvmStatic external fun overlayText(doc: Long, page: Int, id: Int): String?

    @JvmStatic external fun setOverlayRepeat(doc: Long, page: Int, id: Int, repeat: Boolean)

    @JvmStatic external fun overlayRepeats(doc: Long, page: Int, id: Int): Boolean

    @JvmStatic external fun copyAnnot(doc: Long, page: Int, id: Int): ByteArray

    @JvmStatic external fun pasteAnnot(doc: Long, page: Int, data: ByteArray, hasPos: Boolean, x: Float, y: Float): Int

    @JvmStatic external fun addLinks(doc: Long, page: Int, rects: FloatArray, uri: String)

    @JvmStatic external fun addField(doc: Long, page: Int, kind: Int, x0: Float, y0: Float, x1: Float, y1: Float, join: Int): Int

    @JvmStatic external fun fieldProps(doc: Long, page: Int, id: Int): FieldProps

    @JvmStatic external fun setFieldProps(
        doc: Long,
        page: Int,
        id: Int,
        name: String,
        tooltip: String,
        value: String,
        readOnly: Boolean,
        required: Boolean,
        multiline: Boolean,
        optionLabels: Array<String>?,
        optionValues: Array<String>?,
    )

    @JvmStatic external fun hasFormFields(doc: Long): Boolean

    @JvmStatic external fun exportFormData(doc: Long, format: Int, pdfName: String): ByteArray

    @JvmStatic external fun importFormData(doc: Long, data: ByteArray): Int

    @JvmStatic external fun textBlockAt(doc: Long, page: Int, x: Float, y: Float): TextBlock?

    /** Alternates `[familyName, filePath, ...]`. */
    @JvmStatic external fun fontFamilies(): Array<String>

    @JvmStatic external fun documentFamilies(doc: Long): Array<DocumentFamily>

    @JvmStatic external fun documentFontFile(doc: Long, id: Int): ByteArray?

    /** Returns `[runIndex, approxBytes]` for the first unsubsettable installed font run, or `null`. */
    @JvmStatic external fun retypeWholeFont(doc: Long, text: String, runInts: IntArray, runFloats: FloatArray, runNames: Array<String?>): LongArray?

    @JvmStatic external fun replaceText(
        doc: Long,
        page: Int,
        remove: FloatArray,
        text: String,
        originX: Float,
        originY: Float,
        wrap: FloatArray?,
        alignment: Int,
        newAlignment: Int,
        spacing: Float,
        runInts: IntArray,
        runFloats: FloatArray,
        runNames: Array<String?>,
        recognized: Boolean,
    ): Boolean

    @JvmStatic external fun tableAt(doc: Long, page: Int, x: Float, y: Float, csv: Boolean): String?

    @JvmStatic external fun imageAt(doc: Long, page: Int, x: Float, y: Float): Boolean

    @JvmStatic external fun extractImage(doc: Long, page: Int, x: Float, y: Float): ExtractedImage?

    @JvmStatic external fun renderAreaPng(doc: Long, page: Int, x0: Float, y0: Float, x1: Float, y1: Float, scale: Float): ByteArray

    @JvmStatic external fun pageNumbering(doc: Long, page: Int): PageNumbering?

    @JvmStatic external fun setPageNumbering(doc: Long, page: Int, style: Int, prefix: String, start: Int)

    @JvmStatic external fun removePageNumbering(doc: Long, page: Int)

    @JvmStatic external fun insertBlankPage(doc: Long, at: Int, width: Float, height: Float)

    @JvmStatic external fun fonts(doc: Long): Array<FontInfo>

    @JvmStatic external fun attachments(doc: Long): Array<AttachmentInfo>

    @JvmStatic external fun attachmentData(doc: Long, page: Int, indexOrObjNum: Int): ByteArray

    @JvmStatic external fun addAttachment(doc: Long, name: String, data: ByteArray)

    @JvmStatic external fun addAttachmentIcon(doc: Long, page: Int, x: Float, y: Float, name: String, data: ByteArray): Int

    @JvmStatic external fun removeAttachment(doc: Long, page: Int, indexOrObjNum: Int)

    @JvmStatic external fun listSignatures(doc: Long): Array<SignatureInfo>

    /** Verifies signatures directly from [path]; safe to call from any thread. */
    @JvmStatic external fun checkSignatures(path: String, password: String?): Array<SignatureInfo>

    @JvmStatic external fun hasRecognizedText(doc: Long): Boolean

    @JvmStatic external fun newTask(): Long

    @JvmStatic external fun freeTask(task: Long)

    /** Thread-safe cancellation signal for an active [task]. */
    @JvmStatic external fun stopTask(task: Long)

    /** Thread-safe completed-page count for an active [task]. */
    @JvmStatic external fun taskDone(task: Long): Int

    @JvmStatic external fun recognizePages(doc: Long, pages: IntArray?, language: String, skipText: Boolean, task: Long): Int

    @JvmStatic external fun removeRecognizedText(doc: Long, pages: IntArray?): Int

    @JvmStatic external fun needsRepair(doc: Long): Boolean

    @JvmStatic external fun isUnrestricted(path: String, password: String?): Boolean

    @JvmStatic external fun rewriteEx(
        src: String,
        password: String?,
        dst: String,
        compress: Int,
        flags: Int,
        mode: Int,
        user: String?,
        owner: String?,
        intParams: IntArray,
        floatParams: FloatArray,
        boolFlags: Int,
        batesStart: Long,
        markText: String?,
    )

    @JvmStatic external fun merge(paths: Array<String>, passwords: Array<String?>, dst: String)

    @JvmStatic external fun splitOpen(src: String, password: String?): Long

    @JvmStatic external fun splitPageCount(split: Long): Int

    @JvmStatic external fun splitPart(split: Long, pages: IntArray, dst: String)

    @JvmStatic external fun splitClose(split: Long)

    @JvmStatic external fun exportFile(doc: Long, format: Int, pages: IntArray?, dpi: Int, name: String, dst: String)

    @JvmStatic external fun compareAnalyze(oldPath: String, oldPassword: String?, newPath: String, newPassword: String?): Long

    @JvmStatic external fun comparisonResult(cmp: Long): CompareResult

    @JvmStatic external fun comparisonWriteReport(cmp: Long, dst: String)

    @JvmStatic external fun freeComparison(cmp: Long)

    @JvmStatic external fun signDocument(
        src: String,
        password: String?,
        certBytes: ByteArray,
        certPassword: String,
        reason: String?,
        location: String?,
        dst: String,
    )

    @JvmStatic external fun removeLatestSignature(src: String, password: String?, dst: String)
}
