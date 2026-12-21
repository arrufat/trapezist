package io.arrufat.trapezist.core

import io.arrufat.trapezist.Keep
import kotlinx.io.IOException

/** Page dimensions in PDF points. */
data class Size(val width: Float, val height: Float)

/** Packs normalized RGB channels (`0f..1f`) into an opaque `0xAARRGGBB` int. */
fun rgb(red: Float, green: Float, blue: Float): Int =
    (0xFF shl 24) or (channel(red) shl 16) or (channel(green) shl 8) or channel(blue)

private fun channel(value: Float): Int = (value * 255f + 0.5f).toInt().coerceIn(0, 255)

/** Unpacks RGB channels of an ARGB [color] into `[r, g, b]` in `0f..1f`. */
fun channels(color: Int): FloatArray =
    floatArrayOf((color shr 16 and 0xFF) / 255f, (color shr 8 and 0xFF) / 255f, (color and 0xFF) / 255f)

/** Alpha channel of an ARGB [color] in `0f..1f`. */
fun alphaOf(color: Int): Float = (color ushr 24) / 255f

internal fun rectContains(x0: Float, y0: Float, x1: Float, y1: Float, x: Float, y: Float, slop: Float): Boolean =
    x in x0 - slop..x1 + slop && y in y0 - slop..y1 + slop

/**
 * Depth-first outline entry. [page] is `-1` for entries without a destination; [y] is in page
 * points from the top. Constructed via JNI.
 */
@Keep
class OutlineItem(val title: String, val page: Int, val y: Float, val depth: Int)

/**
 * Page link in page points (origin top-left): internal destination ([page] >= 0, [y]) or external
 * [uri] when [page] is `-1`. Constructed via JNI.
 */
@Keep
class Link(val x0: Float, val y0: Float, val x1: Float, val y1: Float, val page: Int, val y: Float, val uri: String?) {
    fun contains(x: Float, y: Float, slop: Float = 0f): Boolean = rectContains(x0, y0, x1, y1, x, y, slop)
}

/**
 * Search match on [page]. [rects] holds flattened `x0, y0, x1, y1` line quads in page points;
 * [context] contains surrounding text with the match at `[start, start + length)`. Constructed via JNI.
 */
@Keep
class SearchMatch(val page: Int, val rects: FloatArray, val context: String?, val start: Int, val length: Int) {
    /** Top edge of the first line, in page points. */
    val top: Float get() = rects[1]

    /** Bottom edge of the last line, in page points. */
    val bottom: Float get() = rects[rects.size - 1]
}

/** Text selection on [page] from `(ax, ay)` to `(bx, by)` in page points with flattened line [rects]. */
class Selection(val page: Int, val ax: Float, val ay: Float, val bx: Float, val by: Float, val rects: FloatArray) {
    val isEmpty: Boolean get() = rects.isEmpty()
}

/** Search matching options. */
data class SearchOptions(
    val matchCase: Boolean = false,
    val wholeWords: Boolean = false,
    val ignoreAccents: Boolean = true,
    val regex: Boolean = false,
) {
    /** Bitmask matching `TPZ_SEARCH_*`. */
    val flags: Int
        get() = (if (matchCase) 1 else 0) or
            (if (wholeWords) 2 else 0) or
            (if (ignoreAccents) 4 else 0) or
            (if (regex) 8 else 0)
}

/** Thrown by JNI or the Web worker when opening requires a password or the given password is wrong. */
@Keep
class PasswordException(message: String) : IOException(message)

/**
 * Page annotation in page points (origin top-left). [type] is a MuPDF subtype constant; [widget]
 * identifies the form field kind. Constructed via JNI.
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
    /** Last modification time in Unix seconds, or `0` if unknown. */
    val modified: Long,
    /** Parent annotation id for replies, or `0`. */
    val inReplyTo: Int,
    /** Free-text font as [TextFont] ordinal. */
    val font: Int = 0,
) {
    val textFont: TextFont get() = TextFont.entries.getOrElse(font) { TextFont.Sans }

    fun contains(x: Float, y: Float, slop: Float = 0f): Boolean = rectContains(x0, y0, x1, y1, x, y, slop)

    val markup: Markup? get() = Markup.entries.firstOrNull { it.type == type }

    /** Opaque ARGB color, or `null` if unset. */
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
        const val WIDGET_CHOICE = 5
        const val WIDGET_SIGNED = 7
    }
}

/** Text markup kinds in `TPZ_MARKUP_*` order and their corresponding [Annot] subtypes. */
enum class Markup(val type: Int) {
    Highlight(Annot.HIGHLIGHT),
    StrikeOut(Annot.STRIKE_OUT),
    Underline(Annot.UNDERLINE),
    Squiggly(Annot.SQUIGGLY),
}

/**
 * Scope of a document edit, undo, or redo: single [page] (`null` for any page), structural [pages]
 * changes, [outline], [metadata], or transient [layers] visibility.
 */
class Changed(
    val page: Int?,
    val pages: Boolean = false,
    val outline: Boolean = false,
    val metadata: Boolean = false,
    val layers: Boolean = false,
)

/** Layer entry kinds in C API order. */
enum class LayerKind { Label, Checkbox, Radio }

/** PDF optional-content layer entry at nesting [depth]. Constructed via JNI. */
@Keep
class Layer(val text: String, val depth: Int, val kind: LayerKind, val shown: Boolean, val locked: Boolean) {
    /** JNI constructor taking [kind] as its C API ordinal. */
    constructor(text: String, depth: Int, kind: Int, shown: Boolean, locked: Boolean) :
        this(text, depth, LayerKind.entries[kind], shown, locked)
}

/** Platform-owned encoded PNG or JPEG image bytes (`ByteArray` on JNI, `Uint8Array` on Web). */
interface Picture

/** Shape kinds in C API order; [Polygon] uses [Document.addPolygon]. */
enum class Shape { Arrow, Rectangle, Ellipse, Polygon }

/** PDF rewrite compression presets in C API order. */
enum class Compression { None, Lossless, Balanced, Smallest }

/** PDF rewrite password actions in C API order. */
enum class PasswordChange { Keep, Remove, Set }

/** Options for rewriting a PDF into a new copy. */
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
    /** Boolean option bitmask for JNI `rewriteEx`. */
    val flags: Int
        get() = (if (flattenAnnots) 1 shl 0 else 0) or
            (if (flattenFields) 1 shl 1 else 0) or
            (if (redrawFields) 1 shl 2 else 0) or
            (if (denyPrint) 1 shl 3 else 0) or
            (if (denyCopy) 1 shl 4 else 0) or
            (if (denyEdit) 1 shl 5 else 0)
}

/** Outline editing operations in C API order. */
enum class BookmarkEdit { MoveUp, MoveDown, Indent, Outdent, Remove, Rename }

/** Standard free-text font families in C API order. */
enum class TextFont { Sans, Serif, Mono }

/** Creatable AcroForm field kinds in `Document.FieldKind` order. */
enum class FieldKind { Text, Checkbox, Radio, Dropdown, Signature }

/** Entry of a choice (dropdown or list-box) form field. Constructed via JNI. */
@Keep
data class ChoiceOption(val label: String, val exportValue: String)

/** Editable properties of a PDF form field. Constructed via JNI. */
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
    /** JNI constructor taking [options] as an array. */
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

/** Page label numbering styles in `TPZ_NUMBER_*` order. */
enum class NumberStyle { Decimal, RomanUpper, RomanLower, LettersUpper, LettersLower, None }

/** PDF page label range starting at [firstPage]. Constructed via JNI. */
@Keep
data class PageNumbering(val firstPage: Int, val style: NumberStyle, val prefix: String, val start: Int) {
    /** JNI constructor taking [style] as a `TPZ_NUMBER_*` ordinal. */
    constructor(firstPage: Int, style: Int, prefix: String, start: Int) :
        this(firstPage, NumberStyle.entries.getOrElse(style) { NumberStyle.None }, prefix, start)
}

/** Watermark or Bates mark placement in `TPZ_PLACEMENT_*` order. */
enum class MarkPlacement { Diagonal, Center, TopLeft, TopCenter, TopRight, BottomLeft, BottomCenter, BottomRight }

/** Watermark or Bates numbering options for [Rewrite]. */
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

/** Pages-per-sheet (N-up) layout options for [Rewrite]. */
data class NUpOptions(
    val perSheet: Int = 2,
    val sheetWidth: Float = 0f,
    val sheetHeight: Float = 0f,
    val margin: Float = 0f,
    val borders: Boolean = false,
)

/** Page splitting options for [Rewrite]; `cols == 0` bisects along the longer edge. */
data class CutOptions(
    val cols: Int = 0,
    val rows: Int = 0,
    val overlap: Float = 0f,
    val rtl: Boolean = false,
)

/** Poster tiling options for [Rewrite]; [fitAxis]: `0` = scale, `1` = fit across, `2` = fit down. */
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

/** Custom PDF compression parameters for [Rewrite]. */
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

/** Export formats in `TPZ_EXPORT_*` order. */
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

/** Returns `true` when exporting [pages] pages in this format produces a `.zip` archive. */
fun ExportFormat.zipped(pages: Int) = perPage && pages > 1

/** PDF split strategy. */
sealed interface SplitMode {
    class Range(val pages: IntArray) : SplitMode
    data class EveryN(val count: Int) : SplitMode
    data object EachPage : SplitMode
}

/** Output part produced by splitting a PDF: stem [name] (without extension) and 0-based [pages]. */
class SplitPart(val name: String, val pages: IntArray)

/** Computes the [SplitPart]s for splitting document [name]; invokes [total] only when needed. */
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

/** Aggregate change counts from comparing two PDFs. Constructed via JNI. */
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

/** Single text difference between two PDFs. Constructed via JNI. */
@Keep
data class CompareChange(
    /** `0` = insert, `1` = delete, `2` = replace. */
    val kind: Int,
    val oldPage: Int,
    val newPage: Int,
    val label: String,
    val y: Float,
) {
    companion object {
        const val KIND_INSERT = 0
        const val KIND_DELETE = 1
    }
}

/** Comparison result with aggregate [summary] and per-change [changes]. Constructed via JNI. */
@Keep
data class CompareResult(val summary: CompareSummary, val changes: List<CompareChange>) {
    /** JNI constructor. */
    constructor(
        inserted: Int,
        deleted: Int,
        replaced: Int,
        pagesAdded: Int,
        pagesRemoved: Int,
        changes: Array<CompareChange>,
    ) : this(CompareSummary(inserted, deleted, replaced, pagesAdded, pagesRemoved), changes.asList())
}

/** Paragraph wrapping geometry in page points: continuation margin [left], [right] edge, and baseline [pitch]. */
data class TextWrap(val left: Float, val right: Float, val pitch: Float, val alignment: Alignment) {
    enum class Alignment { Left, Center, Right, Justify }
}

/** Installed font that would be embedded unsubsetted (approximate size in [bytes]). */
data class WholeFont(val family: String, val bytes: Long)

/**
 * Character style run in `[start, start + length)`. When passed to [Document.replaceText], `null`
 * fields preserve existing formatting except [highlight] (`null` clears highlight). [familyName]
 * targets a line or installed font; [documentFont] targets a [DocumentFamily] font id.
 */
data class StyleRun(
    val start: Int,
    val length: Int,
    val family: TextFont? = null,
    val familyName: String? = null,
    val size: Float? = null,
    /** ARGB foreground color. */
    val color: Int? = null,
    val bold: Boolean? = null,
    val italic: Boolean? = null,
    val underline: Boolean? = null,
    val strikethrough: Boolean? = null,
    /** ARGB background color, or `null` for none. */
    val highlight: Int? = null,
    val documentFont: Int? = null,
) {
    companion object {
        /** Number of ints per flattened run in the JNI bridge layout. */
        const val INTS = 10

        /** Number of floats per flattened run in the JNI bridge layout. */
        const val FLOATS = 7

        /** Decodes runs flattened by the JNI bridge. */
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

        /** Encodes [runs] into parallel arrays for JNI. */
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

/** Installed system font family [name] and regular-face file [path]. */
data class InstalledFont(val name: String, val path: String)

/**
 * Embedded PDF font object referenced by [id]. [hasFile] indicates whether
 * [Document.documentFontFile] can return a TrueType/OpenType font program. Constructed via JNI.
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
    /** JNI constructor taking [family] as a [TextFont] ordinal or `-1`. */
    constructor(id: Int, name: String, familyName: String, family: Int, bold: Boolean, italic: Boolean, hasFile: Boolean) :
        this(id, name, familyName, TextFont.entries.getOrNull(family), bold, italic, hasFile)
}

/** Group of [DocumentFont] faces sharing a family [name], regular face first when present. Constructed via JNI. */
@Keep
data class DocumentFamily(val name: String, val family: TextFont?, val faces: List<DocumentFont>) {
    /** JNI constructor taking [family] ordinal and [faces] array. */
    constructor(name: String, family: Int, faces: Array<DocumentFont>) :
        this(name, TextFont.entries.getOrNull(family), faces.asList())

    /** Representative font id for this family. */
    val id: Int get() = faces.first().id
}

/** Paragraph list marker kind. */
enum class ListKind { None, Bulleted, Numbered }

/** Editable line or paragraph on a PDF page. Constructed via JNI. */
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
    /** Erase box `[x0, y0, x1, y1]` in page points. */
    val band: List<Float>,
    /** Paragraph wrapping parameters, or `null` for a single line. */
    val wrap: TextWrap?,
    val family: TextFont,
    /** First character ARGB color. */
    val color: Int,
    val bold: Boolean,
    val italic: Boolean,
    val styles: List<StyleRun> = emptyList(),
    /** Baseline-to-baseline spacing in ems (`1.2f` for a single line). */
    val spacing: Float = 1.2f,
) {
    /** JNI constructor. */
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

/** Font metadata entry for a PDF document. Constructed via JNI. */
@Keep
data class FontInfo(
    val name: String,
    val type: String,
    val embedded: Boolean,
    val subset: Boolean,
)

/**
 * File attached to the document ([page] == `-1`, [indexOrObjNum] is 0-based index) or to a page
 * ([page] >= 0, [indexOrObjNum] is annotation object number). Constructed via JNI `(Ljava/lang/String;JII)V`.
 */
@Keep
data class AttachmentInfo(
    val name: String,
    val size: Long,
    val page: Int,
    val indexOrObjNum: Int,
) {
    /** Temporary bridge for pre-M7 callers; removed in M7. */
    val description: String get() = ""

    /** Temporary bridge for pre-M7 callers; removed in M7. */
    constructor(name: String, description: String, size: Long, page: Int, indexOrObjNum: Int) :
        this(name, size, page, indexOrObjNum)
}

/** Embedded image extracted from a PDF page. Constructed via JNI. */
@Keep
class ExtractedImage(val bytes: ByteArray, val isJpeg: Boolean)

/**
 * PDF digital signature entry matching `tpz_signature`. [verdict], [severity], [timestamp],
 * [revocation], and [changed] use the `TPZ_SIG_*` constants below; timestamps are Unix seconds
 * (`0` if absent). Constructed via JNI.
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

/** Form data exchange formats in `TPZ_FORM_DATA_*` order. */
enum class FormDataFormat { Fdf, Xfdf }
