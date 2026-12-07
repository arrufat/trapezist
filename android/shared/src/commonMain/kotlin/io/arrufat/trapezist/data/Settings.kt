package io.arrufat.trapezist.data

import io.arrufat.trapezist.core.Markup
import kotlinx.serialization.Serializable

/** MuPDF's own text size for books, in points */
const val DefaultTextSize = 12f

val TextSizes = 8f..32f

enum class Spreads {
    /** Two in landscape on a wide screen when most pages are portrait. */
    Auto,
    Single,
    Pairs,

    /** First page alone as a cover, then pairs. */
    Cover,
}

val MarkupColors = listOf(0xFFF5D42E, 0xFFF57800, 0xFFE01C24, 0xFFBF61D9, 0xFF3685E3, 0xFF33D17A).map { it.toInt() }
val PenColors = listOf(0xFF241F31, 0xFFE01C24, 0xFF3685E3, 0xFF33D17A, 0xFFF57800, 0xFFBF61D9).map { it.toInt() }

/** Stroke widths in points. */
val PenWidths = listOf(1f, 2f, 4f, 8f)

@Serializable
data class Settings(
    val textSize: Float = DefaultTextSize,
    val spreads: Spreads = Spreads.Auto,
    val markKind: Markup = Markup.Highlight,
    val markColor: Int = MarkupColors[0],
    val penWidth: Float = PenWidths[1],
    val penColor: Int = PenColors[0],
)
