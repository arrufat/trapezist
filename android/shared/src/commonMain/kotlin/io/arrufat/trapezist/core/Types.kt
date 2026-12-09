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
data class SearchOptions(val matchCase: Boolean = false, val wholeWords: Boolean = false, val ignoreAccents: Boolean = true) {
    /** As `TPZ_SEARCH_*` */
    val flags: Int get() = (if (matchCase) 1 else 0) or (if (wholeWords) 2 else 0) or (if (ignoreAccents) 4 else 0)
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
        const val INK = 15
        const val POPUP = 16
        const val WIDGET = 21

        const val WIDGET_TEXT = 1
        const val WIDGET_CHECKBOX = 2
        const val WIDGET_RADIO = 3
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

/** Shapes to draw, in the C API's order */
enum class Shape { Arrow, Rectangle, Ellipse }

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
) {
    /** As the JNI call takes them */
    val flags: Int get() = listOf(flattenAnnots, flattenFields, redrawFields, denyPrint, denyCopy, denyEdit)
        .foldIndexed(0) { i, all, on -> if (on) all or (1 shl i) else all }
}

/** Bookmark edits, in the C API's order */
enum class BookmarkEdit { MoveUp, MoveDown, Indent, Outdent, Remove, Rename }

/** Free text's fonts, in the C API's order */
enum class TextFont { Sans, Serif, Mono }
