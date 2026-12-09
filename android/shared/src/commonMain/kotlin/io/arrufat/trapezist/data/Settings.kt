package io.arrufat.trapezist.data

import io.arrufat.trapezist.core.TextFont
import io.arrufat.trapezist.core.Markup
import io.arrufat.trapezist.core.Shape
import kotlinx.serialization.Serializable

/** Books' text size in points, as the desktop app's; MuPDF's own suits its A5 pages */
const val DefaultTextSize = 11f

val TextSizes = 6f..48f

enum class Spreads {
    /** Two side by side on a tablet in landscape, when most pages are portrait. */
    Auto,
    Single,
    Pairs,
}

/** How the pages follow each other */
enum class Flow {
    /** One under the other, scrolled */
    Continuous,

    /** One screen at a time, swiped */
    Paged,
}

/** What a page fits at its smallest */
/** How the recent documents are ordered */
enum class HomeSort { Recent, Name }

enum class Fit {
    /** The width, up to a comfortable reading width; whole pages when most are landscape */
    Width,
    Page,
}

/** Books' typeface, over their own, in the C API's TPZ_BOOK_FONT_* order; the core has their CSS */
enum class BookFont { Original, Serif, Sans, Mono }

val MarkupColors = listOf(0xFFF5D42E, 0xFFF57800, 0xFFE01C24, 0xFFBF61D9, 0xFF3685E3, 0xFF33D17A).map { it.toInt() }
val PenColors = listOf(0xFF241F31, 0xFFE01C24, 0xFF3685E3, 0xFF33D17A, 0xFFF57800, 0xFFBF61D9).map { it.toInt() }

/** Stroke widths in points. */
val PenWidths = listOf(1f, 2f, 4f, 8f)

@Serializable
data class Settings(
    val textSize: Float = DefaultTextSize,
    val bookFont: BookFont = BookFont.Original,
    /** Books' own stylesheets */
    val publisherStyles: Boolean = true,
    val spreads: Spreads = Spreads.Auto,
    /** In spreads, the first page alone, as a book's cover */
    val coverAlone: Boolean = true,
    /** In spreads, the first page of each on the right; paged, swiping right goes on */
    val rightToLeft: Boolean = false,
    val pdfFlow: Flow = Flow.Continuous,
    /** Null for the device's default: paged on phones, continuous on tablets */
    val bookFlow: Flow? = null,
    val fit: Fit = Fit.Width,
    /** Dark pages; null follows the system's theme */
    val dark: Boolean? = null,
    /** Put on the annotations added, for other readers to show; blank for none */
    val author: String = "",
    /** The screen stays on while reading, where the platform lets it */
    val keepScreenOn: Boolean = false,
    val homeSort: HomeSort = HomeSort.Recent,
    val markKind: Markup = Markup.Highlight,
    val markColor: Int = MarkupColors[0],
    val penWidth: Float = PenWidths[1],
    val penColor: Int = PenColors[0],
    /** Text written on pages, as last written */
    val freeTextFont: TextFont = TextFont.Sans,
    val freeTextSize: Float = 12f,
    val freeTextColor: Int = PenColors[0],
    /** Shapes drawn, as last drawn */
    val shapeKind: Shape = Shape.Arrow,
    val shapeWidth: Float = PenWidths[1],
    val shapeColor: Int = PenColors[1],
) {
    /** What lays books out: their pages are laid out again when it changes */
    val bookLayout: Triple<Float, BookFont, Boolean> get() = Triple(textSize, bookFont, publisherStyles)
}
