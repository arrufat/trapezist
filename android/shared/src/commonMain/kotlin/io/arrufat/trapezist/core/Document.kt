package io.arrufat.trapezist.core

import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.unit.IntRect
import io.arrufat.trapezist.data.Position
import kotlin.concurrent.Volatile
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.withContext
import kotlinx.io.IOException

/**
 * Open document backed by `libtrapezist` (JNI on Android/Desktop, Web Worker on WasmJS).
 * Subclasses serialize native calls on the thread or worker required by their backend.
 */
abstract class Document : AutoCloseable {
    /** Backing working copy opened by the core and targeted by saves. */
    abstract val copy: Copy

    internal open val openPassword: String? = null

    val name: String get() = copy.name

    /** Current page count; updated after page edits, undo, and redo. */
    val pageCount: Int get() = pageSizes.size

    /** `true` for reflowable book formats (EPUB, FB2, etc.) laid out dynamically. */
    abstract val isReflowable: Boolean

    /** `true` for PDF documents (the only format supporting annotations and saving). */
    abstract val isPdf: Boolean

    /** Page dimensions in points; updated alongside [pageCount]. */
    @Volatile
    var pageSizes: List<Size> = emptyList()
        protected set

    /** Creates an independent [Renderer] closed automatically when this document closes. */
    abstract suspend fun renderer(name: String): Renderer

    private var outlineRead: List<OutlineItem>? = null
    private var labelsRead: List<String?>? = null
    private var labelsDone = false
    private val linksRead = HashMap<Int, List<Link>>()

    /** Depth-first table of contents; cached until outline or page edits invalidate it. */
    suspend fun outline(): List<OutlineItem> = outlineRead ?: readOutline().also { outlineRead = it }

    /** Per-page labels (with `null` for unlabelled pages), or `null` if the document has none. Cached. */
    suspend fun pageLabels(): List<String?>? {
        if (!labelsDone) {
            labelsRead = readPageLabels()
            labelsDone = true
        }
        return labelsRead
    }

    /** Links on [page]; cached per page until modified. */
    suspend fun links(page: Int): List<Link> = linksRead[page] ?: readLinks(page).also { linksRead[page] = it }

    private suspend fun pagesChanged() {
        pageSizes = readPageSizes()
        outlineRead = null
        labelsRead = null
        labelsDone = false
        linksRead.clear()
    }

    private suspend fun <T> pageEdit(block: suspend () -> T): T = try {
        block()
    } finally {
        withContext(NonCancellable) { pagesChanged() }
    }

    /** Deletes unique 0-based [pages] as one undo step; at least one page must remain. */
    suspend fun deletePages(pages: IntArray): Changed = pageEdit {
        removePages(pages)
        Changed(null, pages = true)
    }

    /** Moves [pages] (preserving order) before 0-based index [before] (`0..pageCount`). */
    suspend fun movePages(pages: IntArray, before: Int): Changed = pageEdit {
        reorderPages(pages, before)
        Changed(null, pages = true)
    }

    /** Rotates [pages] clockwise by [degrees] (multiple of 90). */
    suspend fun rotatePages(pages: IntArray, degrees: Int): Changed = pageEdit {
        turnPages(pages, degrees)
        Changed(null, pages = true)
    }

    /**
     * Crops [pages] by [margin] points. When [toContent] is `true`, fits content bounds (unified
     * across pages if [sameSize]); otherwise insets from page edges (`margin = 0f` restores full box).
     */
    suspend fun cropPages(pages: IntArray, margin: Float, toContent: Boolean, sameSize: Boolean): Changed = pageEdit {
        crop(pages, margin, toContent, sameSize)
        Changed(null, pages = true)
    }

    /** Per-page boolean array indicating whether each page is cropped. */
    abstract suspend fun croppedPages(): BooleanArray

    /** PDF optional-content layers; empty if none. */
    abstract suspend fun layers(): List<Layer>

    /** Toggles visibility of layer at [index] without modifying the underlying file. */
    abstract suspend fun toggleLayer(index: Int)

    /** Sets PDF metadata [key] (e.g. `info:Title`); empty [value] clears it. Not undoable. */
    abstract suspend fun setMetadata(key: String, value: String)

    /** Sets PDF date metadata [key] from Unix [epochSeconds], or clears it when `null`. */
    abstract suspend fun setMetadataDate(key: String, epochSeconds: Long?)

    /** Inserts a blank page of [width] x [height] points before [at] as one undo step. */
    suspend fun insertBlankPage(at: Int, width: Float, height: Float): Changed = pageEdit {
        addBlankPage(at, width, height)
        Changed(null, pages = true)
    }

    /** Page label range containing [page], or `null` if unlabelled. */
    abstract suspend fun pageNumbering(page: Int): PageNumbering?

    /** Starts a page label range at [page] with [style], [prefix], and initial counter [start]. */
    suspend fun setPageNumbering(page: Int, style: NumberStyle, prefix: String, start: Int) {
        try {
            applyPageNumbering(page, style.ordinal, prefix, start)
        } finally {
            labelsRead = null
            labelsDone = false
        }
    }

    /** Removes the page label range starting at [page]. */
    suspend fun removePageNumbering(page: Int) {
        try {
            clearPageNumbering(page)
        } finally {
            labelsRead = null
            labelsDone = false
        }
    }

    /** Inserts all pages from PDF [copy] before [at]; returns the inserted page count. */
    @Throws(IOException::class)
    suspend fun insertPages(at: Int, copy: Copy): Int = pageEdit { insertCopy(at, copy) }

    /** Extracts [pages] in order into a new PDF [Copy] owned by the caller. */
    @Throws(IOException::class)
    abstract suspend fun extractPages(pages: IntArray): Copy

    /** Searches [page] for [query] in reading order. Throws [IllegalArgumentException] on invalid regex. */
    abstract suspend fun search(page: Int, query: String, options: SearchOptions): List<SearchMatch>

    /** Selects the word at `([x], [y])` in page points, or returns `null` if not over text. */
    suspend fun selectWord(page: Int, x: Float, y: Float): Selection? {
        if (!textAt(page, x, y)) return null
        val points = snapSelection(page, floatArrayOf(x, y, x, y), SNAP_WORD)
        return select(page, points[0], points[1], points[2], points[3])
    }

    /** Creates a [Selection] between `(ax, ay)` and `(bx, by)` in page points. */
    suspend fun select(page: Int, ax: Float, ay: Float, bx: Float, by: Float): Selection =
        Selection(page, ax, ay, bx, by, selectionRects(page, ax, ay, bx, by))

    /** Selects all text on [page]. */
    suspend fun selectPage(page: Int): Selection = select(page, 0f, 0f, pageSizes[page].width, pageSizes[page].height)

    /** Extracts the plain text covered by [selection], or `null` if empty. */
    suspend fun text(selection: Selection): String? = with(selection) { selectionText(page, ax, ay, bx, by) }

    /**
     * Closes this document and reopens its copy with [options], relocating reading position [at]
     * by matching nearby words in the reflowed layout.
     */
    @Throws(IOException::class)
    suspend fun reopen(options: Options, at: Position): Reopened {
        val words = wordsFrom(at.page, at.offset * pageSizes[at.page].height)
        val count = pageCount
        val document = reload(options)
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

    /** Result of [reopen]: the newly opened [document] and relocated [start] position. */
    class Reopened(val document: Document, val start: Position)

    /** Annotations on [page] in drawing order. */
    abstract suspend fun annots(page: Int): List<Annot>

    /** Adds text markup of [kind] over flattened [rects] with ARGB [color]; returns annotation id. */
    suspend fun addMarkup(page: Int, kind: Markup, rects: FloatArray, color: Int): Int =
        addTextMarkup(page, kind.ordinal, rects, channels(color))

    /** Changes markup [id] to [kind] and ARGB [color]; returns the (possibly new) annotation id. */
    suspend fun remark(page: Int, id: Int, kind: Markup, color: Int): Int = remark(page, id, kind.ordinal, channels(color))

    /** Deletes annotation [id] on [page]. */
    abstract suspend fun deleteAnnot(page: Int, id: Int)

    /** Adds ink strokes ([strokes] point counts, flattened `[x, y]` [points], [width] pt, ARGB [color]); returns id. */
    suspend fun addInk(page: Int, strokes: IntArray, points: FloatArray, width: Float, color: Int): Int =
        addInk(page, strokes, points, width, channels(color), alphaOf(color))

    /** Adds a sticky note at `([x], [y])` in page points with ARGB [color] and [text]; returns id. */
    suspend fun addNote(page: Int, x: Float, y: Float, color: Int, text: String): Int = addNote(page, x, y, channels(color), text)

    /** Sets the comment or body [text] of annotation [id]. */
    abstract suspend fun setContents(page: Int, id: Int, text: String)

    /** Adds a threaded reply to annotation [parent]; returns the reply annotation id. */
    abstract suspend fun addReply(page: Int, parent: Int, text: String): Int

    /** Adds free text at `([x], [y])` in page points; returns annotation id. */
    suspend fun addFreeText(page: Int, x: Float, y: Float, text: String, font: TextFont, size: Float, color: Int): Int =
        addFreeText(page, x, y, text, font.ordinal, size, channels(color))

    /** Updates free text annotation [id]'s text and style, resizing its box from its top-left corner. */
    suspend fun updateFreeText(page: Int, id: Int, text: String, font: TextFont, size: Float, color: Int) =
        updateFreeText(page, id, text, font.ordinal, size, channels(color))

    /** Toggles a checkbox or selects a radio button widget (deselecting peers in its group). */
    abstract suspend fun toggle(page: Int, id: Int)

    /** Sets the value of a text or choice form widget. */
    abstract suspend fun fill(page: Int, id: Int, text: String)

    /** Places [signature] fitted within `([x], [y], [width], [height])` points, optionally tinted to RGB [ink]; returns id. */
    suspend fun addSignature(page: Int, signature: Signature, x: Float, y: Float, width: Float, height: Float, ink: Int? = null): Int =
        addSignature(page, signature, x, y, width, height, ink?.let(::channels))

    /** Places [image] fitted within `([maxWidth], [maxHeight])` at `([x], [y])` in page points; returns id. */
    abstract suspend fun addImage(page: Int, image: Picture, x: Float, y: Float, maxWidth: Float, maxHeight: Float): Int

    /** Adds a geometric [shape] between `(ax, ay)` and `(bx, by)` with ARGB [color] and stroke [width] pt; returns id. */
    suspend fun addShape(page: Int, shape: Shape, ax: Float, ay: Float, bx: Float, by: Float, color: Int, width: Float): Int =
        addShape(page, shape.ordinal, ax, ay, bx, by, channels(color), width)

    /** Adds a closed polygon from flattened `(x, y)` [points] (`size >= 6`); returns id. */
    suspend fun addPolygon(page: Int, points: FloatArray, color: Int, width: Float): Int =
        addPolygon(page, points, channels(color), width)

    /** Adds a caret annotation in `[x0, y0, x1, y1]` with optional remark [text]; returns id. */
    suspend fun addCaret(page: Int, x0: Float, y0: Float, x1: Float, y1: Float, color: Int, text: String): Int =
        addCaret(page, x0, y0, x1, y1, channels(color), text)

    /** Replaces the image of stamp annotation [id], preserving its width. */
    abstract suspend fun setStampImage(page: Int, id: Int, image: Picture)

    /** Marks flattened `[x0, y0, x1, y1]` [rects] for redaction (`fill = null` defaults to black); returns id. */
    suspend fun addRedaction(page: Int, rects: FloatArray, fill: Int? = null, text: String = "", repeat: Boolean = false): Int =
        addRedaction(page, rects, fill?.let(::channels), text, repeat)

    /** Sets the overlay text drawn on redaction annotation [id]. */
    abstract suspend fun setOverlayText(page: Int, id: Int, text: String)

    /** Returns the overlay text of redaction annotation [id], or `null`. */
    abstract suspend fun overlayText(page: Int, id: Int): String?

    /** Sets whether redaction annotation [id] tiles its overlay text. */
    abstract suspend fun setOverlayRepeat(page: Int, id: Int, repeat: Boolean)

    /** Returns whether redaction annotation [id] tiles its overlay text. */
    abstract suspend fun overlayRepeats(page: Int, id: Int): Boolean

    /** Serializes annotation [id] on [page] for clipboard pasting. */
    abstract suspend fun copyAnnot(page: Int, id: Int): ByteArray

    /** Pastes serialized annotation [data] onto [page], optionally positioned at `(x, y)` in points; returns id. */
    abstract suspend fun pasteAnnot(page: Int, data: ByteArray, x: Float?, y: Float?): Int

    /** Adds external URI links over each flattened rectangle in [rects] on [page]. */
    suspend fun addLinks(page: Int, rects: FloatArray, uri: String) {
        try {
            insertLinks(page, rects, uri)
        } finally {
            linksRead.remove(page)
        }
    }

    /** Adds a form field of [kind] in `[x0, y0, x1, y1]` (`join` attaches to an existing radio group id); returns id. */
    suspend fun addField(page: Int, kind: FieldKind, x0: Float, y0: Float, x1: Float, y1: Float, join: Int = 0): Int =
        addField(page, kind.ordinal, x0, y0, x1, y1, join)

    /** Reads editable properties of form field [id] on [page]. */
    abstract suspend fun fieldProps(page: Int, id: Int): FieldProps

    /** Writes editable [props] to form field [id] on [page]. */
    abstract suspend fun setFieldProps(page: Int, id: Int, props: FieldProps)

    /** Sets the selected value of a choice form field. */
    suspend fun setChoiceValue(page: Int, id: Int, value: String) = fill(page, id, value)

    /** Returns the editable text block at `([x], [y])` in page points, or `null`. */
    abstract suspend fun textBlockAt(page: Int, x: Float, y: Float): TextBlock?

    /**
     * Replaces [block] with [text] and optional [styles], [alignment], and line [spacing] (in ems).
     * Returns `true` if the reflowed text overflows the page.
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
     * Returns the first installed font run that would be embedded unsubsetted (e.g. CID-keyed CFF),
     * or `null` if all fonts can be subsetted or on platforms without system fonts.
     */
    open suspend fun retypeWholeFont(text: String, styles: List<StyleRun>?): WholeFont? = null

    /** Installed system font families sorted by name; empty on Web. */
    open suspend fun fontFamilies(): List<InstalledFont> = emptyList()

    /** Document font families in order of first use; empty for non-PDFs. */
    open suspend fun documentFamilies(): List<DocumentFamily> = emptyList()

    /** TrueType/OpenType font bytes for document font [id] (Type 1/CFF converted to OpenType), or `null`. */
    open suspend fun documentFontFile(id: Int): ByteArray? = null

    /** Extracts the table at `([x], [y])` as CSV (if [csv]) or TSV, or `null` if none. */
    abstract suspend fun tableAt(page: Int, x: Float, y: Float, csv: Boolean): String?

    /** Returns `true` if an embedded image covers `([x], [y])` in page points. */
    abstract suspend fun imageAt(page: Int, x: Float, y: Float): Boolean

    /** Extracts the embedded image at `([x], [y])` in page points, or `null`. */
    abstract suspend fun extractImage(page: Int, x: Float, y: Float): ExtractedImage?

    /** Renders `[x0, y0, x1, y1]` (in page points) at [scale] px/pt as PNG bytes. */
    abstract suspend fun renderAreaPng(page: Int, x0: Float, y0: Float, x1: Float, y1: Float, scale: Float): ByteArray

    /** Returns `true` if the PDF contains AcroForm fields. */
    abstract suspend fun hasFormFields(): Boolean

    /** Exports AcroForm field values in [format]. */
    abstract suspend fun exportFormData(format: FormDataFormat): ByteArray

    /** Imports FDF/XFDF form data [bytes]; returns the number of updated fields. */
    abstract suspend fun importFormData(bytes: ByteArray): Int

    /** Fonts referenced by the PDF. */
    abstract suspend fun fonts(): List<FontInfo>

    /** Document- and page-level file attachments. */
    abstract suspend fun attachments(): List<AttachmentInfo>

    /** Raw file bytes for [attachment]. */
    abstract suspend fun attachmentData(attachment: AttachmentInfo): ByteArray

    /** Adds a document-level file attachment named [name]. */
    abstract suspend fun addAttachment(name: String, data: ByteArray)

    /** Adds a file attachment annotation at `([x], [y])` in page points; returns annotation id. */
    abstract suspend fun addAttachmentIcon(page: Int, x: Float, y: Float, name: String, data: ByteArray): Int

    /** Removes [attachment] from the document or its page. */
    abstract suspend fun removeAttachment(attachment: AttachmentInfo)

    /** Digital signatures without cryptographic verification (fast). */
    abstract suspend fun signatures(): List<SignatureInfo>

    /** Digital signatures with cryptographic verification, run off the document thread where supported. */
    abstract suspend fun checkedSignatures(): List<SignatureInfo>

    /** Returns `true` if any page contains a recognized OCR text layer. */
    abstract suspend fun hasRecognizedText(): Boolean

    /**
     * Runs OCR on 0-based [pages] (all pages if empty) as one undo step, reporting completed page
     * counts to [onProgress]. Cancelling aborts without modifying the document. Returns pages recognized.
     */
    abstract suspend fun recognizePages(
        pages: IntArray,
        language: String,
        skipText: Boolean,
        onProgress: (done: Int) -> Unit = {},
    ): Int

    /** Removes OCR text layers from [pages] (all pages if empty); returns modified page count. */
    abstract suspend fun removeRecognizedText(pages: IntArray): Int

    /** Returns `true` if MuPDF repaired structural issues when opening the PDF. */
    abstract suspend fun needsRepair(): Boolean

    /** Returns `true` if [password] (or the open password) grants owner/unrestricted permissions. */
    abstract suspend fun isUnrestricted(password: String? = null): Boolean

    /**
     * Exports 0-based [pages] (or all pages if `null`) to [format] at [dpi]. Multi-page per-page
     * formats produce a `.zip` archive. Caller owns and closes the returned [Copy].
     */
    @Throws(IOException::class)
    abstract suspend fun export(format: ExportFormat, pages: IntArray?, dpi: Int): Copy

    /** Returns `true` if any unapplied redaction annotations exist. */
    abstract suspend fun hasRedactions(): Boolean

    /** Applies all redaction annotations as one undo step; returns affected page count. */
    abstract suspend fun applyRedactions(): Int

    /** Moves and scales annotation [id] so bounding box [from] maps to [to] (`[x0, y0, x1, y1]` pt). */
    suspend fun reframe(page: Int, id: Int, from: FloatArray, to: FloatArray) {
        val sx = (to[2] - to[0]) / (from[2] - from[0])
        val sy = (to[3] - to[1]) / (from[3] - from[1])
        val matrix = floatArrayOf(sx, 0f, 0f, sy, to[0] - from[0] * sx, to[1] - from[1] * sy)
        transformAnnot(page, id, matrix, (sx + sy) / 2)
    }

    /** Updates annotation [id]'s ARGB [color] (`null` preserves) and stroke [width] (`0f` preserves). */
    suspend fun restyle(page: Int, id: Int, color: Int?, width: Float = 0f) = setAnnotStyle(page, id, color?.let(::channels), width)

    /** Pair of `(canUndo, canRedo)`. */
    abstract suspend fun undoable(): Pair<Boolean, Boolean>

    /** Undoes the latest edit and returns its [Changed] scope. */
    suspend fun undo(): Changed = changed(undoEdit())

    /** Redoes the latest undone edit and returns its [Changed] scope. */
    suspend fun redo(): Changed = changed(redoEdit())

    private suspend fun changed(kindAndPage: IntArray): Changed {
        val pages = kindAndPage[0] == CHANGED_PAGES
        if (pages) withContext(NonCancellable) { pagesChanged() }
        val outline = kindAndPage[0] == CHANGED_OUTLINE
        if (outline) outlineRead = null
        return Changed(kindAndPage[1].takeIf { kindAndPage[0] == CHANGED_PAGE }, pages, outline)
    }

    /**
     * Persists edits to [copy] (incrementally when possible, else full rewrite).
     * Returns `true` if a full rewrite occurred and the caller must [reload] the document.
     */
    @Throws(IOException::class)
    abstract suspend fun saveToCopy(): Boolean

    /**
     * Incrementally saves edits into [copy] for crash recovery without writing the source.
     * Returns `false` if incremental saving is unsupported.
     */
    abstract suspend fun checkpoint(): Boolean

    /** Closes this instance and reopens [copy] with [options]. */
    @Throws(IOException::class)
    abstract suspend fun reload(options: Options): Document

    protected abstract suspend fun readPageSizes(): List<Size>

    protected abstract suspend fun removePages(pages: IntArray)

    protected abstract suspend fun reorderPages(pages: IntArray, before: Int)

    protected abstract suspend fun turnPages(pages: IntArray, degrees: Int)

    protected abstract suspend fun crop(pages: IntArray, margin: Float, toContent: Boolean, sameSize: Boolean)

    protected abstract suspend fun insertCopy(at: Int, copy: Copy): Int

    /** Adds an outline bookmark at `([page], [y])` in page points; returns its new outline index. */
    suspend fun addBookmark(title: String, page: Int, y: Float): Int = try {
        insertBookmark(title, page, y)
    } finally {
        outlineRead = null
    }

    /** Allowed [BookmarkEdit] operations for outline item [index]. */
    abstract suspend fun bookmarkEdits(index: Int): Set<BookmarkEdit>

    /** Applies [edit] to outline item [index] ([title] used only for [BookmarkEdit.Rename]); returns resulting index. */
    suspend fun editBookmark(index: Int, edit: BookmarkEdit, title: String? = null): Int = try {
        changeBookmark(index, edit, title)
    } finally {
        outlineRead = null
    }

    protected abstract suspend fun insertBookmark(title: String, page: Int, y: Float): Int

    protected abstract suspend fun changeBookmark(index: Int, edit: BookmarkEdit, title: String?): Int

    /** Rewrites the last saved state of this PDF with [rewrite] options into a new caller-owned [Copy]. */
    @Throws(IOException::class)
    abstract suspend fun rewrite(rewrite: Rewrite, password: String? = null): Copy

    /** Counts occurrences of [query] on each page in [pages]. */
    @Throws(IOException::class)
    abstract suspend fun countMatches(pages: IntArray, query: String, options: SearchOptions): IntArray

    /** MuPDF metadata value for [key] (e.g. `format`, `info:Title`), or `null` if absent. */
    abstract suspend fun metadata(key: String): String?

    /** PDF date metadata for [key] in Unix seconds, or `null` if absent or unparseable. */
    abstract suspend fun metadataDate(key: String): Long?

    protected abstract suspend fun readOutline(): List<OutlineItem>

    protected abstract suspend fun readPageLabels(): List<String?>?

    protected abstract suspend fun readLinks(page: Int): List<Link>

    protected abstract suspend fun textAt(page: Int, x: Float, y: Float): Boolean

    /** Widens `[ax, ay, bx, by]` to character (`0`), word (`1`), or line (`2`) boundaries. */
    protected abstract suspend fun snapSelection(page: Int, points: FloatArray, mode: Int): FloatArray

    protected abstract suspend fun selectionRects(page: Int, ax: Float, ay: Float, bx: Float, by: Float): FloatArray

    protected abstract suspend fun selectionText(page: Int, ax: Float, ay: Float, bx: Float, by: Float): String?

    protected abstract suspend fun wordsFrom(page: Int, y: Float): String?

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

    /** Returns `[kind, page]` with `kind` as `TPZ_CHANGED_*`. */
    protected abstract suspend fun undoEdit(): IntArray

    /** Returns `[kind, page]` with `kind` as `TPZ_CHANGED_*`. */
    protected abstract suspend fun redoEdit(): IntArray

    /**
     * Document open options: [em] text size in points (`0` for MuPDF default), [publisherStyles],
     * [bookFont] in `TPZ_BOOK_FONT_*` order, and [maxStore] MuPDF cache limit in bytes (`0` for default).
     */
    data class Options(val em: Float = 0f, val publisherStyles: Boolean = true, val bookFont: Int = 0, val maxStore: Long = 0)

    private companion object {
        const val SNAP_WORD = 1
        const val CHANGED_PAGE = 0
        const val CHANGED_PAGES = 2
        const val CHANGED_OUTLINE = 3
    }
}

/** Page renderer bound to a [Document]. */
interface Renderer : AutoCloseable {
    /** Renders [page] at [scale] px/pt, optionally clipped to [tile] in scaled pixels and rotated clockwise by [rotation] degrees. */
    suspend fun render(page: Int, scale: Float, dark: Boolean, tile: IntRect? = null, rotation: Int = 0): ImageBitmap

    /** Renders [page] fitted within [width] x [height] pixels. */
    suspend fun thumbnail(page: Int, width: Int, height: Int, dark: Boolean = false): ImageBitmap
}

/**
 * Working copy of a document opened by the core (local file on JNI, byte buffer on Web).
 * Closed on release unless [kept] is set by a checkpoint.
 */
abstract class Copy(val name: String) : AutoCloseable {
    /** Stable key passed to [io.arrufat.trapezist.Documents.copyOf] for checkpoint recovery. */
    abstract val key: String

    /** Prevents deletion on [close] when retained for crash recovery. */
    @Volatile
    var kept = false
}

/** Active comparison between two PDFs; retains resources to generate [report] until closed. */
abstract class Comparison(val result: CompareResult) : AutoCloseable {
    /** Generates a PDF diff report as a new caller-owned [Copy]. */
    @Throws(IOException::class)
    abstract suspend fun report(): Copy
}

/** Saved signature image identified by platform-specific [key]. */
class Signature(val key: String)
