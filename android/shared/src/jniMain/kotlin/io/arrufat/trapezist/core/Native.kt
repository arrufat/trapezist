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

    @JvmStatic external fun addRedaction(doc: Long, page: Int, rects: FloatArray, rgb: FloatArray?, text: String): Int

    @JvmStatic external fun hasRedactions(doc: Long): Boolean

    @JvmStatic external fun applyRedactions(doc: Long): Int

    /** A new PDF at [dst] from the one at [src], as [io.arrufat.trapezist.core.Rewrite] says; flags as [Rewrite.flags] */
    @JvmStatic external fun rewrite(src: String, password: String?, dst: String, compress: Int, flags: Int, mode: Int, user: String?, owner: String?)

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

    @JvmStatic external fun addSignature(doc: Long, page: Int, path: String, x: Float, y: Float, maxW: Float, maxH: Float): Int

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
}
