package io.arrufat.trapezist.core

import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.unit.IntRect
import io.arrufat.trapezist.data.Position
import kotlin.concurrent.Volatile
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.withContext
import kotlinx.io.IOException

/**
 * An open document, over libtrapezist: through JNI on Android, through the worker on the web.
 * What both share is here; each platform makes the calls, in the order they're asked, on
 * whatever thread its C API wants.
 */
abstract class Document : AutoCloseable {
    /** The copy it was opened from, which saves go to */
    abstract val copy: Copy

    /** Password used to open this document, if any */
    internal open val openPassword: String? = null

    val name: String get() = copy.name

    /** As of the last page edit, or its undo or redo */
    val pageCount: Int get() = pageSizes.size

    /** EPUB, FB2 and the like, laid out to a text size rather than in fixed pages */
    abstract val isReflowable: Boolean

    /** Only PDFs take annotations and are saved */
    abstract val isPdf: Boolean

    /** In points, as displayed; changed only with [pageCount] */
    @Volatile
    var pageSizes: List<Size> = emptyList()
        protected set

    /** A renderer of its own, closed with the document, so thumbnails needn't wait behind pages */
    abstract suspend fun renderer(name: String): Renderer

    private var outlineRead: List<OutlineItem>? = null
    private var labelsRead: List<String?>? = null
    private var labelsDone = false
    private val linksRead = HashMap<Int, List<Link>>()

    /** Depth first; read once */
    suspend fun outline(): List<OutlineItem> = outlineRead ?: readOutline().also { outlineRead = it }

    /** Each page's label, as "iv", null for a page without; null if none are labelled. Read once. */
    suspend fun pageLabels(): List<String?>? {
        if (!labelsDone) {
            labelsRead = readPageLabels()
            labelsDone = true
        }
        return labelsRead
    }

    /** Read once */
    suspend fun links(page: Int): List<Link> = linksRead[page] ?: readLinks(page).also { linksRead[page] = it }

    /** After the pages changed: what's kept by page number is read anew */
    private suspend fun pagesChanged() {
        pageSizes = readPageSizes()
        outlineRead = null
        labelsRead = null
        labelsDone = false
        linksRead.clear()
    }

    /** A page edit, after which [pageSizes] and the rest are read anew, even if it failed */
    private suspend fun <T> pageEdit(block: suspend () -> T): T = try {
        block()
    } finally {
        withContext(NonCancellable) { pagesChanged() }
    }

    /** One undo step; a page at most once, and at least one page must stay */
    suspend fun deletePages(pages: IntArray): Changed = pageEdit {
        removePages(pages)
        Changed(null, pages = true)
    }

    /** [pages], in that order, before page [before] as numbered now, which may be [pageCount] */
    suspend fun movePages(pages: IntArray, before: Int): Changed = pageEdit {
        reorderPages(pages, before)
        Changed(null, pages = true)
    }

    /** [degrees] clockwise, a multiple of 90 */
    suspend fun rotatePages(pages: IntArray, degrees: Int): Changed = pageEdit {
        turnPages(pages, degrees)
        Changed(null, pages = true)
    }

    /**
     * Crops [pages] to their content, [margin] points around it, blank pages left alone, with
     * [sameSize] one box for all; without [toContent], [margin] points in from the edges, 0 showing
     * the full pages again
     */
    suspend fun cropPages(pages: IntArray, margin: Float, toContent: Boolean, sameSize: Boolean): Changed = pageEdit {
        crop(pages, margin, toContent, sameSize)
        Changed(null, pages = true)
    }

    /** For each page, whether it's cropped */
    abstract suspend fun croppedPages(): BooleanArray

    /** A PDF's layers as its layer list shows them; empty for none */
    abstract suspend fun layers(): List<Layer>

    /** As tapping its check box: every page draws anew, the file unchanged */
    abstract suspend fun toggleLayer(index: Int)

    /** A PDF's "info:Title" and the like; empty removes it. Not undone; saving writes it. */
    abstract suspend fun setMetadata(key: String, value: String)

    /** Sets a PDF date metadata entry from Unix seconds, or clears it when [epochSeconds] is null */
    abstract suspend fun setMetadataDate(key: String, epochSeconds: Long?)

    /** Inserts a blank page of [width] by [height] points before page [at]; one undo step */
    suspend fun insertBlankPage(at: Int, width: Float, height: Float): Changed = pageEdit {
        addBlankPage(at, width, height)
        Changed(null, pages = true)
    }

    /** The page label range [page] falls in; null if none */
    abstract suspend fun pageNumbering(page: Int): PageNumbering?

    /** Numbers pages from [page] onward as [prefix] + counter in [style] starting at [start] */
    suspend fun setPageNumbering(page: Int, style: NumberStyle, prefix: String, start: Int) {
        try {
            applyPageNumbering(page, style.ordinal, prefix, start)
        } finally {
            labelsRead = null
            labelsDone = false
        }
    }

    /** Removes the page label range starting at [page] */
    suspend fun removePageNumbering(page: Int) {
        try {
            clearPageNumbering(page)
        } finally {
            labelsRead = null
            labelsDone = false
        }
    }

    /** Every page of the PDF in [copy], which stays open, before page [at]; how many went in */
    @Throws(IOException::class)
    suspend fun insertPages(at: Int, copy: Copy): Int = pageEdit { insertCopy(at, copy) }

    /** [pages], in that order, as a new PDF, for the caller to write somewhere and close */
    @Throws(IOException::class)
    abstract suspend fun extractPages(pages: IntArray): Copy

    /** In reading order; a bad regular expression throws IllegalArgumentException */
    abstract suspend fun search(page: Int, query: String, options: SearchOptions): List<SearchMatch>

    /** The word at ([x], [y]) in page points; null if it's not on text */
    suspend fun selectWord(page: Int, x: Float, y: Float): Selection? {
        if (!textAt(page, x, y)) return null
        val points = snapSelection(page, floatArrayOf(x, y, x, y), SNAP_WORD)
        return select(page, points[0], points[1], points[2], points[3])
    }

    suspend fun select(page: Int, ax: Float, ay: Float, bx: Float, by: Float): Selection =
        Selection(page, ax, ay, bx, by, selectionRects(page, ax, ay, bx, by))

    suspend fun selectPage(page: Int): Selection = select(page, 0f, 0f, pageSizes[page].width, pageSizes[page].height)

    suspend fun text(selection: Selection): String? = with(selection) { selectionText(page, ax, ay, bx, by) }

    /**
     * Closes this and opens its copy again with [options], as a book laid out anew at another
     * text size, finding the words at [at] in it; where they are is its [Reopened.start]
     */
    @Throws(IOException::class)
    suspend fun reopen(options: Options, at: Position): Reopened {
        val words = wordsFrom(at.page, at.offset * pageSizes[at.page].height)
        val count = pageCount
        val document = reload(options)
        // Pages move in proportion, roughly
        val guess = if (document.pageCount == 0) 0 else minOf(document.pageCount - 1, at.page * document.pageCount / maxOf(count, 1))
        val found = words?.let { document.findNear(it, guess) }
        val start = if (found != null) {
            val page = found[0].toInt()
            Position(page, found[1] / document.pageSizes[page].height)
        } else {
            Position(guess)
        }
        return Reopened(document, start)
    }

    class Reopened(val document: Document, val start: Position)

    /** In drawing order; read anew each time, as edits change them */
    abstract suspend fun annots(page: Int): List<Annot>

    /** One annotation over a selection's [rects]; its id */
    suspend fun addMarkup(page: Int, kind: Markup, rects: FloatArray, color: Int): Int =
        addTextMarkup(page, kind.ordinal, rects, channels(color))

    /** Another kind or color for markup; its id, which may change */
    suspend fun remark(page: Int, id: Int, kind: Markup, color: Int): Int = remark(page, id, kind.ordinal, channels(color))

    abstract suspend fun deleteAnnot(page: Int, id: Int)

    /** [points] as x, y pairs in page points, [strokes] of them in each stroke; its id */
    suspend fun addInk(page: Int, strokes: IntArray, points: FloatArray, width: Float, color: Int): Int =
        addInk(page, strokes, points, width, channels(color), alphaOf(color))

    /** Its icon's corner at ([x], [y]) in page points; its id */
    suspend fun addNote(page: Int, x: Float, y: Float, color: Int, text: String): Int = addNote(page, x, y, channels(color), text)

    /** A note's text, or another annotation's comment */
    abstract suspend fun setContents(page: Int, id: Int, text: String)

    /** A reply to annotation [parent], threaded under it as other readers show it; its id */
    abstract suspend fun addReply(page: Int, parent: Int, text: String): Int

    /** Text on the page, its box's top-left corner at ([x], [y]) and sized to it; its id */
    suspend fun addFreeText(page: Int, x: Float, y: Float, text: String, font: TextFont, size: Float, color: Int): Int =
        addFreeText(page, x, y, text, font.ordinal, size, channels(color))

    /** Free text [id]'s text and style, its box sized anew from the same corner */
    suspend fun updateFreeText(page: Int, id: Int, text: String, font: TextFont, size: Float, color: Int) =
        updateFreeText(page, id, text, font.ordinal, size, channels(color))

    /**
     * Checks or unchecks a checkbox, or chooses a radio button, unchoosing others in its group on
     * any page
     */
    abstract suspend fun toggle(page: Int, id: Int)

    abstract suspend fun fill(page: Int, id: Int, text: String)

    /**
     * [signature]'s picture, fitted in the box at ([x], [y]), [width] by [height] points; every
     * pixel in [ink], 0xRRGGBB, keeping its transparency, or in its own colours if null
     */
    suspend fun addSignature(page: Int, signature: Signature, x: Float, y: Float, width: Float, height: Float, ink: Int? = null): Int =
        addSignature(page, signature, x, y, width, height, ink?.let(::channels))

    /** [image] fitted in the box at ([x], [y]); its id */
    abstract suspend fun addImage(page: Int, image: Picture, x: Float, y: Float, maxWidth: Float, maxHeight: Float): Int

    /** An arrow from a to b, or a rectangle or ellipse in their box, lines [width] points wide; its id */
    suspend fun addShape(page: Int, shape: Shape, ax: Float, ay: Float, bx: Float, by: Float, color: Int, width: Float): Int =
        addShape(page, shape.ordinal, ax, ay, bx, by, channels(color), width)

    /** Closed polygon of (x, y) corner pairs ([points].size >= 6); its id */
    suspend fun addPolygon(page: Int, points: FloatArray, color: Int, width: Float): Int =
        addPolygon(page, points, channels(color), width)

    /** Insertion mark (Caret) in [x0, y0, x1, y1] with optional remark [text]; its id */
    suspend fun addCaret(page: Int, x0: Float, y0: Float, x1: Float, y1: Float, color: Int, text: String): Int =
        addCaret(page, x0, y0, x1, y1, channels(color), text)

    /** Replaces the picture of stamp annotation [id], keeping its width */
    abstract suspend fun setStampImage(page: Int, id: Int, image: Picture)

    /**
     * Marks [rects], x0, y0, x1, y1 each, for redaction once applied; its id. [fill] covers
     * the area, null for black; [text] is drawn on it, empty for none; [repeat] tiles [text]
     */
    suspend fun addRedaction(page: Int, rects: FloatArray, fill: Int? = null, text: String = "", repeat: Boolean = false): Int =
        addRedaction(page, rects, fill?.let(::channels), text, repeat)

    abstract suspend fun setOverlayText(page: Int, id: Int, text: String)

    abstract suspend fun overlayText(page: Int, id: Int): String?

    abstract suspend fun setOverlayRepeat(page: Int, id: Int, repeat: Boolean)

    abstract suspend fun overlayRepeats(page: Int, id: Int): Boolean

    abstract suspend fun copyAnnot(page: Int, id: Int): ByteArray

    abstract suspend fun pasteAnnot(page: Int, data: ByteArray, x: Float?, y: Float?): Int

    /** Adds external URI links over each rectangle on [page] */
    suspend fun addLinks(page: Int, rects: FloatArray, uri: String) {
        try {
            insertLinks(page, rects, uri)
        } finally {
            linksRead.remove(page)
        }
    }

    /** Adds a new form field of [kind] in [x0, y0, x1, y1]; [join] joins an existing radio group */
    suspend fun addField(page: Int, kind: FieldKind, x0: Float, y0: Float, x1: Float, y1: Float, join: Int = 0): Int =
        addField(page, kind.ordinal, x0, y0, x1, y1, join)

    abstract suspend fun fieldProps(page: Int, id: Int): FieldProps

    abstract suspend fun setFieldProps(page: Int, id: Int, props: FieldProps)

    abstract suspend fun setChoiceValue(page: Int, id: Int, value: String)

    abstract suspend fun textBlockAt(page: Int, x: Float, y: Float): TextBlock?

    /**
     * Retype [block], as [textBlockAt] found it, as [text]: a paragraph wraps as it did, and
     * text under it moves down as far as it grows. Returns whether it no longer fits the page.
     */
    suspend fun replaceText(
        page: Int,
        block: TextBlock,
        text: String,
        styles: List<StyleRun>? = null,
        alignment: TextWrap.Alignment? = null,
        spacing: Float? = null,
    ): Boolean = replaceText(
        page, block.band.toFloatArray(), text, block.originX, block.originY, block.wrap, block.recognized,
        alignment?.ordinal ?: -1, spacing ?: 0f, styles.orEmpty(),
    )

    /**
     * Before [replaceText] with [text] and [styles]: the first run set in an installed font
     * it would add to the document whole, as MuPDF can't reduce some fonts (CID-keyed CFF
     * ones, as Noto CJK) to the letters used, to ask first; null if none would, as on the web
     */
    open suspend fun retypeWholeFont(text: String, styles: List<StyleRun>?): WholeFont? = null

    /** The installed font families, sorted by name; none on the web */
    open suspend fun fontFamilies(): List<InstalledFont> = emptyList()

    /** The families of the fonts the document's pages draw text in, in the order they first do; none if not a PDF */
    open suspend fun documentFamilies(): List<DocumentFamily> = emptyList()

    /** The program of document font [id], TrueType or OpenType (Type 1 and CFF rebuilt as it), to show text in */
    open suspend fun documentFontFile(id: Int): ByteArray? = null

    abstract suspend fun tableAt(page: Int, x: Float, y: Float, csv: Boolean): String?

    abstract suspend fun imageAt(page: Int, x: Float, y: Float): Boolean

    abstract suspend fun extractImage(page: Int, x: Float, y: Float): ExtractedImage?

    abstract suspend fun renderAreaPng(page: Int, x0: Float, y0: Float, x1: Float, y1: Float, scale: Float): ByteArray

    abstract suspend fun hasFormFields(): Boolean

    abstract suspend fun exportFormData(format: FormDataFormat): ByteArray

    abstract suspend fun importFormData(bytes: ByteArray): Int

    abstract suspend fun fonts(): List<FontInfo>

    abstract suspend fun attachments(): List<AttachmentInfo>

    abstract suspend fun attachmentData(attachment: AttachmentInfo): ByteArray

    abstract suspend fun addAttachment(name: String, data: ByteArray)

    abstract suspend fun addAttachmentIcon(page: Int, x: Float, y: Float, name: String, data: ByteArray): Int

    abstract suspend fun removeAttachment(attachment: AttachmentInfo)

    /** The certificate signatures as they say, none checked yet: quick, to show at once */
    abstract suspend fun signatures(): List<SignatureInfo>

    /**
     * [signatures], each checked; reading all the file each covers takes a while, so it
     * doesn't hold up the document's other calls
     */
    abstract suspend fun checkedSignatures(): List<SignatureInfo>

    abstract suspend fun hasRecognizedText(): Boolean

    /**
     * Recognizes the text on [pages] (all if empty) and lays it over them as one undo step;
     * [onProgress] hears how many pages are done now and then. Cancelled, it stops as soon as
     * it can and adds nothing. How many pages it found text on
     */
    abstract suspend fun recognizePages(
        pages: IntArray,
        language: String,
        skipText: Boolean,
        onProgress: (done: Int) -> Unit = {},
    ): Int

    abstract suspend fun removeRecognizedText(pages: IntArray): Int

    abstract suspend fun needsRepair(): Boolean

    abstract suspend fun isUnrestricted(password: String? = null): Boolean

    /**
     * Exports [pages] (or all pages when null) to [format]. Multi-page PNG/SVG exports are
     * a single `.zip` of an image per page, written by the core.
     */
    @Throws(IOException::class)
    abstract suspend fun export(format: ExportFormat, pages: IntArray?, dpi: Int): Copy

    abstract suspend fun hasRedactions(): Boolean

    /** Every redaction mark, as one undo step; how many pages changed */
    abstract suspend fun applyRedactions(): Int

    /**
     * Moves and scales an annotation so the box [from] goes to [to], as x0, y0, x1, y1 in points
     */
    suspend fun reframe(page: Int, id: Int, from: FloatArray, to: FloatArray) {
        val sx = (to[2] - to[0]) / (from[2] - from[0])
        val sy = (to[3] - to[1]) / (from[3] - from[1])
        val matrix = floatArrayOf(sx, 0f, 0f, sy, to[0] - from[0] * sx, to[1] - from[1] * sy)
        transformAnnot(page, id, matrix, (sx + sy) / 2)
    }

    /** [color] null keeps it, [width] 0 keeps it */
    suspend fun restyle(page: Int, id: Int, color: Int?, width: Float = 0f) = setAnnotStyle(page, id, color?.let(::channels), width)

    /** Whether there's an edit to undo, and one to redo */
    abstract suspend fun undoable(): Pair<Boolean, Boolean>

    suspend fun undo(): Changed = changed(undoEdit())

    suspend fun redo(): Changed = changed(redoEdit())

    private suspend fun changed(kindAndPage: IntArray): Changed {
        val pages = kindAndPage[0] == CHANGED_PAGES
        if (pages) withContext(NonCancellable) { pagesChanged() }
        val outline = kindAndPage[0] == CHANGED_OUTLINE
        if (outline) outlineRead = null
        return Changed(kindAndPage[1].takeIf { kindAndPage[0] == CHANGED_PAGE }, pages, outline)
    }

    /**
     * Writes the changes to its copy: appended to it when MuPDF can, else the whole file anew,
     * which the document can't read on from: [reload] it then, as this returns true
     */
    @Throws(IOException::class)
    abstract suspend fun saveToCopy(): Boolean

    /**
     * Writes the changes to the copy, where opening it again finds them, without writing the
     * original; false if the copy can't take them as they are, saved incrementally
     */
    abstract suspend fun checkpoint(): Boolean

    /** Closes this and opens its copy again, as saved */
    @Throws(IOException::class)
    abstract suspend fun reload(options: Options): Document

    // The C API's calls, made as each platform makes them

    /** Width and height of each page, in points */
    protected abstract suspend fun readPageSizes(): List<Size>

    protected abstract suspend fun removePages(pages: IntArray)

    protected abstract suspend fun reorderPages(pages: IntArray, before: Int)

    protected abstract suspend fun turnPages(pages: IntArray, degrees: Int)

    protected abstract suspend fun crop(pages: IntArray, margin: Float, toContent: Boolean, sameSize: Boolean)

    /** How many went in */
    protected abstract suspend fun insertCopy(at: Int, copy: Copy): Int

    /** A bookmark to [y] points down [page], where its page comes in the outline; its index there */
    suspend fun addBookmark(title: String, page: Int, y: Float): Int = try {
        insertBookmark(title, page, y)
    } finally {
        outlineRead = null
    }

    /** The edits outline item [index] can take, as moving the first up can't */
    abstract suspend fun bookmarkEdits(index: Int): Set<BookmarkEdit>

    /** Edits outline item [index]; [title] only to rename. Where it went, or the next one if removed */
    suspend fun editBookmark(index: Int, edit: BookmarkEdit, title: String? = null): Int = try {
        changeBookmark(index, edit, title)
    } finally {
        outlineRead = null
    }

    protected abstract suspend fun insertBookmark(title: String, page: Int, y: Float): Int

    protected abstract suspend fun changeBookmark(index: Int, edit: BookmarkEdit, title: String?): Int

    /**
     * A new PDF from this one as last saved, as [rewrite] says, opened with [password], else
     * the one it was opened with; changing its password needs the owner's
     */
    @Throws(IOException::class)
    abstract suspend fun rewrite(rewrite: Rewrite, password: String? = null): Copy

    /** How many times [query] occurs on each of [pages], in one call */
    @Throws(IOException::class)
    abstract suspend fun countMatches(pages: IntArray, query: String, options: SearchOptions): IntArray

    /** MuPDF's metadata for [key], as `format` or `info:Title`; null if absent */
    abstract suspend fun metadata(key: String): String?

    /** A date's metadata, as `info:CreationDate`, in seconds since 1970; null if absent or unreadable */
    abstract suspend fun metadataDate(key: String): Long?

    protected abstract suspend fun readOutline(): List<OutlineItem>

    protected abstract suspend fun readPageLabels(): List<String?>?

    protected abstract suspend fun readLinks(page: Int): List<Link>

    /** Whether the point, in [page]'s points, is on a line of text */
    protected abstract suspend fun textAt(page: Int, x: Float, y: Float): Boolean

    /** [points], `[ax, ay, bx, by]`, widened to whole characters, words or lines: 0, 1 or 2 */
    protected abstract suspend fun snapSelection(page: Int, points: FloatArray, mode: Int): FloatArray

    /** A rectangle per line of the text between the points, as `x0, y0, x1, y1` */
    protected abstract suspend fun selectionRects(page: Int, ax: Float, ay: Float, bx: Float, by: Float): FloatArray

    protected abstract suspend fun selectionText(page: Int, ax: Float, ay: Float, bx: Float, by: Float): String?

    /** The first few words from [y] points down [page], to find the place again after a relayout */
    protected abstract suspend fun wordsFrom(page: Int, y: Float): String?

    /** `[page, y]` where [words] are on the page nearest [near]; null if nowhere near */
    protected abstract suspend fun findNear(words: String, near: Int): FloatArray?

    protected abstract suspend fun addTextMarkup(page: Int, kind: Int, rects: FloatArray, rgb: FloatArray): Int

    protected abstract suspend fun remark(page: Int, id: Int, kind: Int, rgb: FloatArray): Int

    protected abstract suspend fun addInk(page: Int, strokes: IntArray, points: FloatArray, width: Float, rgb: FloatArray, opacity: Float): Int

    protected abstract suspend fun addNote(page: Int, x: Float, y: Float, rgb: FloatArray, text: String): Int

    protected abstract suspend fun addFreeText(page: Int, x: Float, y: Float, text: String, font: Int, size: Float, rgb: FloatArray): Int

    protected abstract suspend fun updateFreeText(page: Int, id: Int, text: String, font: Int, size: Float, rgb: FloatArray)

    protected abstract suspend fun addShape(page: Int, shape: Int, ax: Float, ay: Float, bx: Float, by: Float, rgb: FloatArray, width: Float): Int

    protected abstract suspend fun addPolygon(page: Int, points: FloatArray, rgb: FloatArray, width: Float): Int

    protected abstract suspend fun addCaret(page: Int, x0: Float, y0: Float, x1: Float, y1: Float, rgb: FloatArray, text: String): Int

    protected abstract suspend fun transformAnnot(page: Int, id: Int, matrix: FloatArray, borderScale: Float)

    protected abstract suspend fun setAnnotStyle(page: Int, id: Int, rgb: FloatArray?, width: Float)

    protected abstract suspend fun addRedaction(page: Int, rects: FloatArray, rgb: FloatArray?, text: String, repeat: Boolean): Int

    protected abstract suspend fun addSignature(page: Int, signature: Signature, x: Float, y: Float, width: Float, height: Float, ink: FloatArray?): Int

    protected abstract suspend fun insertLinks(page: Int, rects: FloatArray, uri: String)

    protected abstract suspend fun addField(page: Int, kind: Int, x0: Float, y0: Float, x1: Float, y1: Float, join: Int): Int

    protected abstract suspend fun replaceText(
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
    ): Boolean

    protected abstract suspend fun addBlankPage(at: Int, width: Float, height: Float)

    protected abstract suspend fun applyPageNumbering(page: Int, style: Int, prefix: String, start: Int)

    protected abstract suspend fun clearPageNumbering(page: Int)

    /** `[kind, page]` of what changed, kind as `TPZ_CHANGED_*` */
    protected abstract suspend fun undoEdit(): IntArray

    protected abstract suspend fun redoEdit(): IntArray

    /**
     * How to open. [em] is a reflowable document's text size in points, 0 for MuPDF's; [css] a
     * stylesheet over its own; [maxStore] the bytes MuPDF may cache, 0 for its default.
     */
    /** [bookFont] in the C API's TPZ_BOOK_FONT_* order */
    data class Options(val em: Float = 0f, val publisherStyles: Boolean = true, val bookFont: Int = 0, val maxStore: Long = 0)

    private companion object {
        const val SNAP_WORD = 1
        const val CHANGED_PAGE = 0
        const val CHANGED_PAGES = 2
        const val CHANGED_OUTLINE = 3
    }
}

/** Draws a document's pages, beside its other calls where the platform can */
interface Renderer : AutoCloseable {
    /** At [scale] pixels per point, or only [tile] of it, in those pixels */
    suspend fun render(page: Int, scale: Float, dark: Boolean, tile: IntRect? = null, rotation: Int = 0): ImageBitmap

    /** Fitted into [width] by [height] pixels */
    suspend fun thumbnail(page: Int, width: Int, height: Int, dark: Boolean = false): ImageBitmap
}

/**
 * A document's bytes where the core opens them, named for the reader: a file in the app's
 * files on Android, memory on the web. Kept between attempts at a password; dropped when
 * closed, unless a checkpoint [kept] it.
 */
abstract class Copy(val name: String) : AutoCloseable {
    /** Names it to [Documents.copyOf], for a checkpoint to find it again */
    abstract val key: String

    /** Holds a checkpoint, which outlives the document */
    @Volatile
    var kept = false
}

/**
 * Two PDFs compared, kept to write a report of without comparing them again; closed once the
 * comparison is no longer shown
 */
abstract class Comparison(val result: CompareResult) : AutoCloseable {
    /** A report PDF marking what changed, as a new copy */
    @Throws(IOException::class)
    abstract suspend fun report(): Copy
}

/** A picture of a signature, kept to sign with again; [key] names it to the platform */
class Signature(val key: String)
