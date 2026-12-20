package io.arrufat.trapezist.core

import io.arrufat.trapezist.Keep
import kotlinx.io.IOException

/** A page's width and height in points */
data class Size(val width: Float, val height: Float)

/** Opaque ARGB from channels 0 to 1, rounded as Android's Color.rgb does */
fun rgb(red: Float, green: Float, blue: Float): Int =
    (0xFF shl 24) or (channel(red) shl 16) or (channel(green) shl 8) or channel(blue)

private fun channel(value: Float): Int = (value * 255f + 0.5f).toInt().coerceIn(0, 255)

/** [color]'s red, green and blue, 0 to 1 */
fun channels(color: Int): FloatArray =
    floatArrayOf((color shr 16 and 0xFF) / 255f, (color shr 8 and 0xFF) / 255f, (color and 0xFF) / 255f)

/** [color]'s alpha, 0 to 1 */
fun alphaOf(color: Int): Float = (color ushr 24) / 255f

/** With [slop] points to spare all round, for fingers */
internal fun rectContains(x0: Float, y0: Float, x1: Float, y1: Float, x: Float, y: Float, slop: Float): Boolean =
    x in x0 - slop..x1 + slop && y in y0 - slop..y1 + slop

/**
 * An entry in the table of contents, which lists them depth first: an entry's children
 * follow it, one deeper. [page] is -1 for one that goes nowhere; [y] is in points from the
 * page's top. Made by JNI.
 */
@Keep
class OutlineItem(val title: String, val page: Int, val y: Float, val depth: Int)

/**
 * A link on a page, its rectangle in the page's points as displayed: to [page], [y] points
 * down it, or to [uri] when [page] is -1. Made by JNI.
 */
@Keep
class Link(val x0: Float, val y0: Float, val x1: Float, val y1: Float, val page: Int, val y: Float, val uri: String?) {
    fun contains(x: Float, y: Float, slop: Float = 0f): Boolean = rectContains(x0, y0, x1, y1, x, y, slop)
}

/**
 * Where a search matched on [page]: a rectangle per line it spans, as `x0, y0, x1, y1` in the
 * page's points as displayed, and the lines' text as [context], the match being [length]
 * characters from [start]. Made by JNI.
 */
@Keep
class SearchMatch(val page: Int, val rects: FloatArray, val context: String?, val start: Int, val length: Int) {
    /** The top of its first line, in points */
    val top: Float get() = rects[1]

    /** The bottom of its last line, in points */
    val bottom: Float get() = rects[rects.size - 1]
}

/**
 * Text selected on [page], in reading order from (ax, ay) to (bx, by) in its points, with a
 * rectangle per line of it in [rects] as `x0, y0, x1, y1`
 */
class Selection(val page: Int, val ax: Float, val ay: Float, val bx: Float, val by: Float, val rects: FloatArray) {
    val isEmpty: Boolean get() = rects.isEmpty()
}

/** How a search matches; accents are ignored by default, being a chore to type on a phone */
data class SearchOptions(
    val matchCase: Boolean = false,
    val wholeWords: Boolean = false,
    val ignoreAccents: Boolean = true,
    val regex: Boolean = false,
) {
    /** As `TPZ_SEARCH_*` */
    val flags: Int
        get() = (if (matchCase) 1 else 0) or
            (if (wholeWords) 2 else 0) or
            (if (ignoreAccents) 4 else 0) or
            (if (regex) 8 else 0)
}

/** The document needs a password, or the one given was wrong. Thrown from JNI, or the worker. */
@Keep
class PasswordException(message: String) : IOException(message)

/**
 * An annotation on a page, its rectangle in the page's points as displayed; [id] names it to
 * the calls that change it. [type] is MuPDF's subtype, as the constants below; [widget] a
 * form field's kind. Made by JNI.
 */
@Keep
class Annot(
    val id: Int,
    val type: Int,
    val widget: Int,
    val readonly: Boolean,
    val hasColor: Boolean,
    val x0: Float,
    val y0: Float,
    val x1: Float,
    val y1: Float,
    val red: Float,
    val green: Float,
    val blue: Float,
    val borderWidth: Float,
    val fontSize: Float,
    val contents: String?,
    val author: String?,
    /** Unix seconds; 0 if unknown */
    val modified: Long,
    /** The id of the annotation a reply answers; 0 if it's not one */
    val inReplyTo: Int,
    /** Free text's, as [TextFont]'s ordinal */
    val font: Int = 0,
) {
    val textFont: TextFont get() = TextFont.entries.getOrElse(font) { TextFont.Sans }

    fun contains(x: Float, y: Float, slop: Float = 0f): Boolean = rectContains(x0, y0, x1, y1, x, y, slop)

    val markup: Markup? get() = Markup.entries.firstOrNull { it.type == type }

    /** Opaque; null if it has none */
    val color: Int? get() = if (hasColor) rgb(red, green, blue) else null

    val rect: FloatArray get() = floatArrayOf(x0, y0, x1, y1)

    companion object {
        const val NOTE = 0
        const val LINK = 1
        const val FREE_TEXT = 2
        const val LINE = 3
        const val SQUARE = 4
        const val CIRCLE = 5
        const val POLYGON = 6
        const val POLYLINE = 7
        const val HIGHLIGHT = 8
        const val UNDERLINE = 9
        const val SQUIGGLY = 10
        const val STRIKE_OUT = 11
        const val REDACT = 12
        const val STAMP = 13
        const val CARET = 14
        const val INK = 15
        const val POPUP = 16
        const val FILE_ATTACHMENT = 17
        const val WIDGET = 21

        const val WIDGET_TEXT = 1
        const val WIDGET_CHECKBOX = 2
        const val WIDGET_RADIO = 3
        const val WIDGET_OTHER = 4
        const val WIDGET_CHOICE = 5
        const val WIDGET_SIGNATURE = 6
        const val WIDGET_SIGNED = 7
    }
}

/** Text markup, in `TPZ_MARKUP_*` order, with the annotation subtype each makes */
enum class Markup(val type: Int) {
    Highlight(Annot.HIGHLIGHT),
    StrikeOut(Annot.STRIKE_OUT),
    Underline(Annot.UNDERLINE),
    Squiggly(Annot.SQUIGGLY),
}

/**
 * What an edit, an undo or a redo changed: [page], or any page when it's null; with [pages], the
 * pages themselves, their count, order or sizes, which everything read by page number must follow;
 * with [outline], only the outline; with [metadata], only the document's properties; with
 * [layers], which layers show, nothing to save
 */
class Changed(
    val page: Int?,
    val pages: Boolean = false,
    val outline: Boolean = false,
    val metadata: Boolean = false,
    val layers: Boolean = false,
)

/** What a layer list entry is, in the C API's order */
enum class LayerKind { Label, Checkbox, Radio }

/** An entry in a PDF's layer list, [depth] deep */
class Layer(val text: String, val depth: Int, val kind: LayerKind, val shown: Boolean, val locked: Boolean) {
    /** As the C API gives it, [kind] in its order */
    constructor(text: String, depth: Int, kind: Int, shown: Boolean, locked: Boolean) :
        this(text, depth, LayerKind.entries[kind], shown, locked)
}

/**
 * A PNG or JPEG file's bytes as the platform holds them: a ByteArray on Android, a JS Uint8Array on
 * the web, passed on to the core without copying them across
 */
interface Picture

/** Shapes to draw, in the C API's order; [Polygon] uses [Document.addPolygon] */
enum class Shape { Arrow, Rectangle, Ellipse, Polygon }

/** How much a rewrite compresses, in the C API's order, each smaller than the one before */
enum class Compression { None, Lossless, Balanced, Smallest }

/** What a rewrite does to the password, in the C API's order */
enum class PasswordChange { Keep, Remove, Set }

/** A PDF written anew, as the desktop's tools write them; all defaults mend what MuPDF can */
class Rewrite(
    val compression: Compression = Compression.None,
    val flattenAnnots: Boolean = false,
    val flattenFields: Boolean = false,
    val redrawFields: Boolean = false,
    val password: PasswordChange = PasswordChange.Keep,
    val userPassword: String? = null,
    val ownerPassword: String? = null,
    val denyPrint: Boolean = false,
    val denyCopy: Boolean = false,
    val denyEdit: Boolean = false,
    val customCompress: CustomCompress? = null,
    val marks: TextMark? = null,
    val nUp: NUpOptions? = null,
    val cut: CutOptions? = null,
    val poster: PosterOptions? = null,
) {
    /** As the JNI call takes them */
    val flags: Int get() = listOf(flattenAnnots, flattenFields, redrawFields, denyPrint, denyCopy, denyEdit)
        .foldIndexed(0) { i, all, on -> if (on) all or (1 shl i) else all }
}

/** Bookmark edits, in the C API's order */
enum class BookmarkEdit { MoveUp, MoveDown, Indent, Outdent, Remove, Rename }

/** Free text's fonts, in the C API's order */
enum class TextFont { Sans, Serif, Mono }

/** Form field kinds that can be created, in Document.FieldKind order */
enum class FieldKind { Text, Checkbox, Radio, Dropdown, Signature }

/** An entry of a drop-down or list-box form field */
@Keep
data class ChoiceOption(val label: String, val exportValue: String)

/** Editable properties of a PDF form field */
@Keep
data class FieldProps(
    val name: String,
    val tooltip: String,
    val readOnly: Boolean,
    val required: Boolean,
    val multiline: Boolean,
    val value: String,
    val options: List<ChoiceOption> = emptyList(),
) {
    constructor(
        name: String,
        tooltip: String,
        readOnly: Boolean,
        required: Boolean,
        multiline: Boolean,
        value: String,
        options: Array<ChoiceOption>,
    ) : this(name, tooltip, readOnly, required, multiline, value, options.asList())
}

/** Page label numbering styles, in TPZ_NUMBER_* order */
enum class NumberStyle { Decimal, RomanUpper, RomanLower, LettersUpper, LettersLower, None }

/** A PDF page label range starting at [firstPage] */
@Keep
data class PageNumbering(val firstPage: Int, val style: NumberStyle, val prefix: String, val start: Int) {
    constructor(firstPage: Int, style: Int, prefix: String, start: Int) :
        this(firstPage, NumberStyle.entries.getOrElse(style) { NumberStyle.None }, prefix, start)
}

/** Watermark / Bates mark placement, in Edit.Placement / TPZ_PLACEMENT_* order */
enum class MarkPlacement { Diagonal, Center, TopLeft, TopCenter, TopRight, BottomLeft, BottomCenter, BottomRight, Custom }

/** Watermark or Bates numbering options for [Rewrite] */
data class TextMark(
    val text: String,
    val size: Float = 72f,
    val color: Int = 0xFF808080.toInt(),
    val opacity: Float = 0.3f,
    val placement: MarkPlacement = MarkPlacement.Diagonal,
    val margin: Float = 36f,
    val atX: Float = 0.5f,
    val atY: Float = 0.5f,
    val batesStart: Long? = null,
    val batesDigits: Int = 6,
)

/** Pages per sheet (N-up) options for [Rewrite] */
data class NUpOptions(
    val perSheet: Int = 2,
    val sheetWidth: Float = 0f,
    val sheetHeight: Float = 0f,
    val margin: Float = 0f,
    val borders: Boolean = false,
)

/** Cut pages options for [Rewrite]; [cols] == 0 cuts in half across the longer side */
data class CutOptions(
    val cols: Int = 0,
    val rows: Int = 0,
    val overlap: Float = 0f,
    val rtl: Boolean = false,
)

/** Poster tiling options for [Rewrite]; [fitAxis] 0 = scale, 1 = across, 2 = down */
data class PosterOptions(
    val sheetWidth: Float = 595.28f,
    val sheetHeight: Float = 841.89f,
    val scale: Float = 2f,
    val fitAxis: Int = 0,
    val fitCount: Int = 0,
    val margin: Float = 28.35f,
    val overlap: Float = 28.35f,
    val marks: Boolean = true,
)

/** Custom compression options for [Rewrite] */
data class CustomCompress(
    val garbage: Int = 3,
    val objectStreams: Boolean = true,
    val maxEffort: Boolean = false,
    val cleanContent: Boolean = false,
    val sanitize: Boolean = false,
    val subsetFonts: Boolean = false,
    val imageDpi: Int = 0,
    val jpegQuality: Int = 0,
    val grayscale: Boolean = false,
)

/** Document export formats, in Files.Format / TPZ_EXPORT_* order */
enum class ExportFormat(val extension: String, val mimeType: String, val drawn: Boolean, val perPage: Boolean) {
    Pdf("pdf", "application/pdf", false, false),
    Png("png", "image/png", true, true),
    Svg("svg", "image/svg+xml", false, true),
    Cbz("cbz", "application/vnd.comicbook+zip", true, false),
    Text("txt", "text/plain", false, false),
    Html("html", "text/html", false, false),
    Docx("docx", "application/vnd.openxmlformats-officedocument.wordprocessingml.document", false, false),
    Odt("odt", "application/vnd.oasis.opendocument.text", false, false),
}

/** Whether [pages] pages export as a zip of an image per page, as the core writes them */
fun ExportFormat.zipped(pages: Int) = perPage && pages > 1

/** How to split a PDF into output files */
sealed interface SplitMode {
    class Range(val pages: IntArray) : SplitMode
    data class EveryN(val count: Int) : SplitMode
    data object EachPage : SplitMode
}

/** One file of a split: its name, without the extension, and its pages */
class SplitPart(val name: String, val pages: IntArray)

/**
 * The files splitting the document [name] makes: one for [SplitMode.Range], else numbered
 * parts or pages of the [total] pages it reads, padded to the widest
 */
inline fun SplitMode.parts(name: String, total: () -> Int): List<SplitPart> {
    val stem = name.ifBlank { "document" }
    if (this is SplitMode.Range) return listOf(SplitPart("$stem-extracted", pages))
    val pageCount = total()
    val step = if (this is SplitMode.EveryN) maxOf(1, count) else 1
    val label = if (this is SplitMode.EveryN) "part" else "page"
    val parts = (pageCount + step - 1) / step
    val digits = maxOf(1, parts.toString().length)
    return List(parts) { part ->
        val start = part * step
        val end = minOf(start + step, pageCount)
        SplitPart("$stem-$label-${(part + 1).toString().padStart(digits, '0')}", IntArray(end - start) { start + it })
    }
}

/** Summary of textual differences between two PDF versions */
@Keep
data class CompareSummary(
    val inserted: Int,
    val deleted: Int,
    val replaced: Int,
    val pagesAdded: Int,
    val pagesRemoved: Int,
) {
    val totalChanges: Int get() = inserted + deleted + replaced
    val identical: Boolean get() = totalChanges == 0 && pagesAdded == 0 && pagesRemoved == 0
}

/** One textual difference found by comparing two PDFs */
@Keep
data class CompareChange(
    /** 0 = insert, 1 = delete, 2 = replace */
    val kind: Int,
    val oldPage: Int,
    val newPage: Int,
    val label: String,
    val y: Float,
) {
    companion object {
        const val KIND_INSERT = 0
        const val KIND_DELETE = 1
        const val KIND_REPLACE = 2
    }
}

/** Complete comparison analysis of two PDFs */
@Keep
data class CompareResult(val summary: CompareSummary, val changes: List<CompareChange>) {
    constructor(
        inserted: Int,
        deleted: Int,
        replaced: Int,
        pagesAdded: Int,
        pagesRemoved: Int,
        changes: Array<CompareChange>,
    ) : this(CompareSummary(inserted, deleted, replaced, pagesAdded, pagesRemoved), changes.asList())
}

/** How a paragraph's lines wrap: lines after the first start at [left], all end by [right], baselines [pitch] apart */
data class TextWrap(val left: Float, val right: Float, val pitch: Float, val alignment: Alignment) {
    enum class Alignment { Left, Center, Right, Justify }
}

/** An installed font retyped text would add to the document whole, about [bytes] long */
data class WholeFont(val family: String, val bytes: Long)

/**
 * How a run of characters of edited text looks: as a [TextBlock] reports it, each field set,
 * [family] its font's closest, [familyName] its font's family as people know it and
 * [documentFont] its font's id among [Document.documentFamilies], if it is one; or how it is to,
 * as [Document.replaceText] takes it, null keeping each character's, but [highlight]: null
 * for none. [familyName], when sent, names a family of the line's fonts or an installed one;
 * [documentFont], instead, the family of that document font, set in the document's own fonts.
 */
data class StyleRun(
    val start: Int,
    val length: Int,
    val family: TextFont? = null,
    val familyName: String? = null,
    val size: Float? = null,
    /** ARGB */
    val color: Int? = null,
    val bold: Boolean? = null,
    val italic: Boolean? = null,
    val underline: Boolean? = null,
    val strikethrough: Boolean? = null,
    /** ARGB background, null for none */
    val highlight: Int? = null,
    val documentFont: Int? = null,
) {
    companion object {
        /** Ints and floats a run takes, flattened as the C API's bridges pass them */
        const val INTS = 10
        const val FLOATS = 7

        /** Runs from [ints], [floats] and [names], flattened by the C API's bridges */
        fun unflatten(ints: IntArray, floats: FloatArray, names: Array<String?>): List<StyleRun> =
            names.indices.map { k ->
                val i = k * INTS
                val f = k * FLOATS
                StyleRun(
                    start = ints[i],
                    length = ints[i + 1],
                    family = TextFont.entries.getOrNull(ints[i + 2]),
                    familyName = names[k],
                    size = floats[f],
                    color = rgb(floats[f + 1], floats[f + 2], floats[f + 3]),
                    bold = ints[i + 3] == 1,
                    italic = ints[i + 4] == 1,
                    underline = ints[i + 5] == 1,
                    strikethrough = ints[i + 6] == 1,
                    highlight = if (ints[i + 8] == 1) rgb(floats[f + 4], floats[f + 5], floats[f + 6]) else null,
                    documentFont = ints[i + 9].takeIf { it > 0 },
                )
            }

        /** [runs] flattened, as [unflatten] takes them */
        fun flatten(runs: List<StyleRun>): Triple<IntArray, FloatArray, Array<String?>> {
            val ints = IntArray(runs.size * INTS)
            val floats = FloatArray(runs.size * FLOATS)
            fun flag(b: Boolean?) = when (b) { null -> -1; true -> 1; false -> 0 }
            runs.forEachIndexed { k, r ->
                val i = k * INTS
                val f = k * FLOATS
                ints[i] = r.start
                ints[i + 1] = r.length
                ints[i + 2] = r.family?.ordinal ?: -1
                ints[i + 3] = flag(r.bold)
                ints[i + 4] = flag(r.italic)
                ints[i + 5] = flag(r.underline)
                ints[i + 6] = flag(r.strikethrough)
                ints[i + 7] = if (r.color != null) 1 else 0
                ints[i + 8] = if (r.highlight != null) 1 else 0
                ints[i + 9] = r.documentFont ?: 0
                floats[f] = r.size ?: 0f
                r.color?.let { channels(it).copyInto(floats, f + 1) }
                r.highlight?.let { channels(it).copyInto(floats, f + 4) }
            }
            return Triple(ints, floats, Array(runs.size) { runs[it].familyName })
        }
    }
}

/** An installed font family, and its regular face's file, to show text in */
data class InstalledFont(val name: String, val path: String)

/**
 * A font the document's pages draw text in, one of its PDF font objects: [id] to set text in
 * its family, [familyName] as people know it ("Times" for Times-Roman and its clones, say),
 * [family] its closest standard one; [hasFile] whether [Document.documentFontFile] may have
 * its program, TrueType or OpenType, to show text in
 */
@Keep
data class DocumentFont(
    val id: Int,
    val name: String,
    val familyName: String,
    val family: TextFont?,
    val bold: Boolean,
    val italic: Boolean,
    val hasFile: Boolean,
) {
    constructor(id: Int, name: String, familyName: String, family: Int, bold: Boolean, italic: Boolean, hasFile: Boolean) :
        this(id, name, familyName, TextFont.entries.getOrNull(family), bold, italic, hasFile)
}

/**
 * A family of the document's fonts, by name whatever its case: [name] as people know it,
 * [family] its closest standard one, [faces] its fonts, a regular one first if it has one
 */
@Keep
data class DocumentFamily(val name: String, val family: TextFont?, val faces: List<DocumentFont>) {
    constructor(name: String, family: Int, faces: Array<DocumentFont>) :
        this(name, TextFont.entries.getOrNull(family), faces.asList())

    /** The font text set in the family takes */
    val id: Int get() = faces.first().id
}

/** What a paragraph of edited text is, as its text starts */
enum class ListKind { None, Bulleted, Numbered }

/** An editable line or paragraph of text on a PDF page */
@Keep
data class TextBlock(
    val x0: Float,
    val y0: Float,
    val x1: Float,
    val y1: Float,
    val originX: Float,
    val originY: Float,
    val text: String,
    val fontSize: Float,
    val recognized: Boolean,
    /** What to erase when retyping it: only its lines, not their neighbours (x0, y0, x1, y1) */
    val band: List<Float>,
    /** How a paragraph of more than one line wraps, retyped the same way; null for one line */
    val wrap: TextWrap?,
    /** Its first character's family: retyped in its own fonts unless another is chosen */
    val family: TextFont,
    /** Its first character's colour, as ARGB */
    val color: Int,
    /** Bold or italic, kept in another family too */
    val bold: Boolean,
    val italic: Boolean,
    /** Its runs of characters in one font, size, colour and decoration, covering [text] */
    val styles: List<StyleRun> = emptyList(),
    /** From one baseline to the next, in ems: a paragraph's pitch over its size, 1.2 for a line */
    val spacing: Float = 1.2f,
) {
    /** As the C API gives it */
    constructor(
        x0: Float,
        y0: Float,
        x1: Float,
        y1: Float,
        originX: Float,
        originY: Float,
        text: String,
        fontSize: Float,
        recognized: Boolean,
        bandX0: Float,
        bandY0: Float,
        bandX1: Float,
        bandY1: Float,
        wrapped: Boolean,
        wrapLeft: Float,
        wrapRight: Float,
        wrapPitch: Float,
        wrapAlignment: Int,
        family: Int,
        red: Float,
        green: Float,
        blue: Float,
        bold: Boolean,
        italic: Boolean,
        runInts: IntArray,
        runFloats: FloatArray,
        runNames: Array<String?>,
        spacing: Float,
    ) : this(
        x0, y0, x1, y1, originX, originY, text, fontSize, recognized,
        listOf(bandX0, bandY0, bandX1, bandY1),
        if (wrapped) TextWrap(wrapLeft, wrapRight, wrapPitch, TextWrap.Alignment.entries[wrapAlignment]) else null,
        TextFont.entries[family],
        rgb(red, green, blue),
        bold,
        italic,
        StyleRun.unflatten(runInts, runFloats, runNames),
        spacing,
    )
}

/** A font used in a PDF document */
@Keep
data class FontInfo(
    val name: String,
    val type: String,
    val embedded: Boolean,
    val subset: Boolean,
)

/**
 * A file attached to the document ([page] == -1, [indexOrObjNum] is 0-based index) or to a page
 * ([page] >= 0, [indexOrObjNum] is annotation object number)
 */
@Keep
data class AttachmentInfo(
    val name: String,
    val description: String,
    val size: Long,
    val page: Int,
    val indexOrObjNum: Int,
)

/** An embedded image extracted from a PDF page */
@Keep
class ExtractedImage(val bytes: ByteArray, val isJpeg: Boolean)

/**
 * A certificate signature in a PDF document, as tpz_signature: [verdict], [severity],
 * [timestamp], [revocation] and [changed] are its TPZ_SIG_* numbers, below; times are Unix
 * seconds, 0 if none.
 */
@Keep
data class SignatureInfo(
    val signer: String,
    val issuer: String,
    val date: Long,
    val reason: String,
    val location: String,
    val page: Int,
    val objNum: Int,
    val verdict: Int,
    val severity: Int,
    val timestamp: Int,
    val timestampTime: Long,
    val timestampServer: String,
    val revocation: Int,
    val revokedAt: Long,
    val changed: Int,
    val removable: Boolean,
) {
    companion object {
        const val UNCHECKED = 0
        const val BROKEN = 1
        const val REVOKED = 2
        const val TRUSTED = 3
        const val UNTRUSTED = 4
        const val SELF_SIGNED = 5
        const val EXPIRED = 6
        const val NOT_YET_VALID = 7
        const val INVALID_CHAIN = 8

        const val SEVERITY_NONE = 0
        const val SEVERITY_GOOD = 1
        const val SEVERITY_WARNING = 2
        const val SEVERITY_BAD = 3

        const val TIMESTAMP_NONE = 0
        const val TIMESTAMP_HOLDS = 1
        const val TIMESTAMP_UNTRUSTED = 2

        const val REVOCATION_NONE = 0
        const val REVOCATION_REVOKED_AFTER = 1
        const val REVOCATION_STORED = 2
        const val REVOCATION_GOOD = 3
        const val REVOCATION_UNKNOWN = 4
        const val REVOCATION_UNCHECKED = 5

        const val CHANGE_NONE = 0
        const val CHANGE_UNCHANGED = 1
        const val CHANGE_CHANGED = 2
    }
}

/** Form data exchange formats, in TPZ_FORM_DATA_* order */
enum class FormDataFormat { Fdf, Xfdf }
