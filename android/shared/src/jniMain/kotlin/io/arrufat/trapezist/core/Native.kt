package io.arrufat.trapezist.core

/**
 * libtrapezist's JNI glue, src/capi/jni.zig in the repository. Handles are native pointers.
 * Only [Document] and [Renderer] call it, each on the thread the C API wants.
 */
internal object Native {
    init {
        System.getProperty("tpz.jni")?.takeIf { it.isNotBlank() }?.let(System::load) ?: System.loadLibrary("trapezist")
    }

    /** @throws PasswordException if [password] is needed, or wrong */
    @JvmStatic external fun open(path: String, password: String?, em: Float, publisherStyles: Boolean, bookFont: Int, maxStore: Long): Long

    @JvmStatic external fun close(doc: Long)

    @JvmStatic external fun pageCount(doc: Long): Int

    @JvmStatic external fun isReflowable(doc: Long): Boolean

    /** MuPDF's metadata for [key], such as `info:Title`; null if absent */
    @JvmStatic external fun metadata(doc: Long, key: String): String?

    /** A date's metadata in seconds since 1970; [Long.MIN_VALUE] if absent or not a PDF date */
    @JvmStatic external fun metadataDate(doc: Long, key: String): Long

    /** Depth first */
    @JvmStatic external fun outline(doc: Long): Array<OutlineItem>

    @JvmStatic external fun cropPages(doc: Long, pages: IntArray, margin: Float, toContent: Boolean, sameSize: Boolean)

    @JvmStatic external fun croppedPages(doc: Long): BooleanArray

    /** How many times [query] occurs on each of [pages] */
    @JvmStatic external fun countMatches(doc: Long, query: String, flags: Int, pages: IntArray): IntArray

    @JvmStatic external fun layers(doc: Long): Array<Layer>

    @JvmStatic external fun toggleLayer(doc: Long, index: Int)

    @JvmStatic external fun setMetadata(doc: Long, key: String, value: String)

    @JvmStatic external fun addImage(doc: Long, page: Int, image: ByteArray, x: Float, y: Float, maxW: Float, maxH: Float): Int

    @JvmStatic external fun addShape(doc: Long, page: Int, shape: Int, ax: Float, ay: Float, bx: Float, by: Float, rgb: FloatArray, width: Float): Int

    @JvmStatic external fun hasRedactions(doc: Long): Boolean

    @JvmStatic external fun applyRedactions(doc: Long): Int

    /** Where it went in [outline] */
    @JvmStatic external fun addBookmark(doc: Long, title: String, page: Int, y: Float): Int

    /** [edit] as [io.arrufat.trapezist.core.BookmarkEdit]'s ordinal */
    @JvmStatic external fun canEditBookmark(doc: Long, index: Int, edit: Int): Boolean

    /** Where it went in [outline]; [title] only to rename */
    @JvmStatic external fun editBookmark(doc: Long, index: Int, edit: Int, title: String?): Int

    /** Each page's label, null for one without; null if the document labels no pages */
    @JvmStatic external fun pageLabels(doc: Long): Array<String?>?

    @JvmStatic external fun pageLinks(doc: Long, page: Int): Array<Link>

    /** Where [query] occurs on [page], with [SearchOptions.flags]; a bad regexp throws IllegalArgumentException */
    @JvmStatic external fun searchPage(doc: Long, page: Int, query: String, flags: Int): Array<SearchMatch>

    /** Whether the point, in [page]'s points, is on a line of text */
    @JvmStatic external fun textAt(doc: Long, page: Int, x: Float, y: Float): Boolean

    /** Widens [points], `[ax, ay, bx, by]`, in place to whole characters, words or lines: 0, 1 or 2 */
    @JvmStatic external fun snapSelection(doc: Long, page: Int, points: FloatArray, mode: Int)

    /** A rectangle per line of the text between the points, as `x0, y0, x1, y1` */
    @JvmStatic external fun selectionRects(doc: Long, page: Int, ax: Float, ay: Float, bx: Float, by: Float): FloatArray

    /** The text between the points; null if none */
    @JvmStatic external fun selectionText(doc: Long, page: Int, ax: Float, ay: Float, bx: Float, by: Float): String?

    /** The first few words from [y] points down [page], to find the place again after a relayout; null if too few */
    @JvmStatic external fun wordsFrom(doc: Long, page: Int, y: Float): String?

    /** `[page, y]` where [words] are on the page nearest [near]; null if nowhere near */
    @JvmStatic external fun findNear(doc: Long, words: String, near: Int): FloatArray?

    @JvmStatic external fun isPdf(doc: Long): Boolean

    /** In drawing order */
    @JvmStatic external fun pageAnnots(doc: Long, page: Int): Array<Annot>

    /** The author new annotations get; null for none */
    @JvmStatic external fun setAnnotAuthor(name: String?)

    /** One annotation of [kind], a [Markup] ordinal, over [rects] as `x0, y0, x1, y1`; returns its id */
    @JvmStatic external fun addTextMarkup(doc: Long, page: Int, kind: Int, rects: FloatArray, rgb: FloatArray): Int

    /** Makes markup another kind or color; returns its id, which may change */
    @JvmStatic external fun remark(doc: Long, page: Int, id: Int, kind: Int, rgb: FloatArray): Int

    @JvmStatic external fun deleteAnnot(doc: Long, page: Int, id: Int)

    /** [points] as x, y pairs, [strokes] of them in each stroke; the new annotation's id */
    @JvmStatic external fun addInk(doc: Long, page: Int, strokes: IntArray, points: FloatArray, width: Float, rgb: FloatArray, opacity: Float): Int

    /** [rgb] null keeps the color, [width] 0 the stroke */
    @JvmStatic external fun setAnnotStyle(doc: Long, page: Int, id: Int, rgb: FloatArray?, width: Float)

    @JvmStatic external fun addNote(doc: Long, page: Int, x: Float, y: Float, rgb: FloatArray, text: String): Int

    @JvmStatic external fun setAnnotContents(doc: Long, page: Int, id: Int, text: String)

    @JvmStatic external fun addReply(doc: Long, page: Int, parent: Int, text: String): Int

    /** [font] as [io.arrufat.trapezist.core.TextFont]'s ordinal, [size] in points */
    @JvmStatic external fun addFreeText(doc: Long, page: Int, x: Float, y: Float, text: String, font: Int, size: Float, rgb: FloatArray): Int

    @JvmStatic external fun updateFreeText(doc: Long, page: Int, id: Int, text: String, font: Int, size: Float, rgb: FloatArray)

    @JvmStatic external fun toggleWidget(doc: Long, page: Int, id: Int)

    @JvmStatic external fun setTextWidgetValue(doc: Long, page: Int, id: Int, text: String)

    /** [ink]: null for the picture's own colours */
    @JvmStatic external fun addSignature(doc: Long, page: Int, path: String, x: Float, y: Float, maxW: Float, maxH: Float, ink: FloatArray?): Int

    @JvmStatic external fun transformAnnot(doc: Long, page: Int, id: Int, matrix: FloatArray, borderScale: Float)

    @JvmStatic external fun canUndo(doc: Long): Boolean

    @JvmStatic external fun canRedo(doc: Long): Boolean

    /** `[kind, page]` of what changed, kind as `TPZ_CHANGED_*` */
    @JvmStatic external fun undo(doc: Long): IntArray

    @JvmStatic external fun redo(doc: Long): IntArray

    /** PDFs only, each one undo step; a page at most once in [pages]. At least one must stay. */
    @JvmStatic external fun deletePages(doc: Long, pages: IntArray)

    /** [pages], in that order, before page [before] as numbered now; the page count puts them last */
    @JvmStatic external fun movePages(doc: Long, pages: IntArray, before: Int)

    /** [degrees] clockwise, a multiple of 90 */
    @JvmStatic external fun rotatePages(doc: Long, pages: IntArray, degrees: Int)

    /** Every page of the PDF at [path] before page [at]; how many */
    @JvmStatic external fun insertFile(doc: Long, at: Int, path: String): Int

    /** [pages], in that order, as a new PDF at [path]; the document stays as it is */
    @JvmStatic external fun extractPages(doc: Long, pages: IntArray, path: String)


    @JvmStatic external fun canSaveIncrementally(doc: Long): Boolean

    /** An incremental save must go to the file that was opened */
    @JvmStatic external fun save(doc: Long, path: String, incremental: Boolean)

    /** Each page's width and height in points, as displayed: `[w0, h0, w1, h1, ...]` */
    @JvmStatic external fun pageSizes(doc: Long): FloatArray

    @JvmStatic external fun newRenderContext(doc: Long): Long

    @JvmStatic external fun freeRenderContext(ctx: Long)

    /**
     * At [scale] pixels per point, only the tile `clipX, clipY, clipW, clipH` in those pixels if
     * `clipW` is positive; `ctx` must be used on one thread only
     */
    @JvmStatic external fun renderPage(
        doc: Long,
        ctx: Long,
        page: Int,
        scale: Float,
        /** Clockwise, a multiple of 90 */
        rotation: Int,
        dark: Boolean,
        clipX: Int,
        clipY: Int,
        clipW: Int,
        clipH: Int,
    ): NativeBitmap

    /** The page fitted into [width] by [height] pixels, not kept for drawing again */
    @JvmStatic external fun renderThumbnail(doc: Long, ctx: Long, page: Int, width: Int, height: Int, dark: Boolean): NativeBitmap

    // ---- Capabilities & Extended APIs ----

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

    @JvmStatic external fun setChoiceValue(doc: Long, page: Int, id: Int, value: String)

    @JvmStatic external fun hasFormFields(doc: Long): Boolean

    @JvmStatic external fun exportFormData(doc: Long, format: Int, pdfName: String): ByteArray

    @JvmStatic external fun importFormData(doc: Long, data: ByteArray): Int

    @JvmStatic external fun textBlockAt(doc: Long, page: Int, x: Float, y: Float): TextBlock?

    /** Each installed family's name, then its regular face's file */
    @JvmStatic external fun fontFamilies(): Array<String>

    @JvmStatic external fun documentFamilies(doc: Long): Array<DocumentFamily>

    @JvmStatic external fun documentFontFile(doc: Long, id: Int): ByteArray?

    /** [run, bytes]: the first of the runs that would add an installed font whole, and about how much; null if none */
    @JvmStatic external fun retypeWholeFont(doc: Long, text: String, runInts: IntArray, runFloats: FloatArray, runNames: Array<String?>): LongArray?

    @JvmStatic external fun replaceText(
        doc: Long,
        page: Int,
        remove: FloatArray,
        text: String,
        originX: Float,
        originY: Float,
        /** Left, right and pitch, null for one line */
        wrap: FloatArray?,
        alignment: Int,
        /** As wrap's, -1 to keep */
        newAlignment: Int,
        /** In ems, 0 to keep */
        spacing: Float,
        /** Style runs, as StyleRun.flatten gives them */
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

    /** None checked, so quick */
    @JvmStatic external fun listSignatures(doc: Long): Array<SignatureInfo>

    /** The file's signatures, each checked; takes no document, so any thread will do */
    @JvmStatic external fun checkSignatures(path: String, password: String?): Array<SignatureInfo>

    @JvmStatic external fun hasRecognizedText(doc: Long): Boolean

    @JvmStatic external fun newTask(): Long

    @JvmStatic external fun freeTask(task: Long)

    /** Any thread, while the document's works on [task] */
    @JvmStatic external fun stopTask(task: Long)

    /** Pages done; any thread, while the document's works on [task] */
    @JvmStatic external fun taskDone(task: Long): Int

    /** Stopped through [task], it adds nothing and returns 0 */
    @JvmStatic external fun recognizePages(doc: Long, pages: IntArray?, language: String, skipText: Boolean, task: Long): Int

    @JvmStatic external fun removeRecognizedText(doc: Long, pages: IntArray?): Int

    @JvmStatic external fun needsRepair(doc: Long): Boolean

    @JvmStatic external fun isUnrestricted(path: String, password: String?): Boolean

    /** A new PDF at [dst] from the one at [src], as [io.arrufat.trapezist.core.Rewrite] says; flags as [Rewrite.flags] */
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

    /** A PDF opened once for [splitPart], kept until [splitClose] */
    @JvmStatic external fun splitOpen(src: String, password: String?): Long

    @JvmStatic external fun splitPageCount(split: Long): Int

    @JvmStatic external fun splitPart(split: Long, pages: IntArray, dst: String)

    @JvmStatic external fun splitClose(split: Long)

    /** Several pages of a per-page format are a zip of images named after [name] */
    @JvmStatic external fun exportFile(doc: Long, format: Int, pages: IntArray?, dpi: Int, name: String, dst: String)

    /** A comparison for [freeComparison], kept to write a report from */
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
