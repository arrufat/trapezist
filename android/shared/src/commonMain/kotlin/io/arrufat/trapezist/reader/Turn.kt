package io.arrufat.trapezist.reader

import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.graphics.drawscope.DrawScope
import androidx.compose.ui.graphics.drawscope.rotate
import androidx.compose.ui.graphics.drawscope.translate
import io.arrufat.trapezist.core.Size

/** [degrees] as one of 0, 90, 180 and 270 */
internal fun quarterTurns(degrees: Int): Int = ((degrees % 360) + 360) % 360

/** As the page shows turned clockwise by [degrees] */
internal fun Size.turned(degrees: Int): Size = if (quarterTurns(degrees) % 180 != 0) Size(height, width) else this

/** Where the point ([x], [y]) of a [page] shows once turned by [degrees], in the turned page's points */
internal fun turnPoint(x: Float, y: Float, page: Size, degrees: Int): Offset = when (quarterTurns(degrees)) {
    90 -> Offset(page.height - y, x)
    180 -> Offset(page.width - x, page.height - y)
    270 -> Offset(y, page.width - x)
    else -> Offset(x, y)
}

/** The point of the [page] that shows at ([u], [v]) once turned by [degrees]; [turnPoint] undone */
internal fun unturnPoint(u: Float, v: Float, page: Size, degrees: Int): Offset = when (quarterTurns(degrees)) {
    90 -> Offset(v, page.height - u)
    180 -> Offset(page.width - u, page.height - v)
    270 -> Offset(page.width - v, u)
    else -> Offset(u, v)
}

/** Where the rectangle ([x0], [y0]) to ([x1], [y1]) of a page shows once turned, in its points */
internal fun turnRect(x0: Float, y0: Float, x1: Float, y1: Float, page: Size, degrees: Int): Rect {
    val a = turnPoint(x0, y0, page, degrees)
    val b = turnPoint(x1, y1, page, degrees)
    return Rect(minOf(a.x, b.x), minOf(a.y, b.y), maxOf(a.x, b.x), maxOf(a.y, b.y))
}

/**
 * Draws what [block] draws in a [page]'s points times [scale] as the page shows turned by
 * [degrees], so overlays turn with it
 */
internal inline fun DrawScope.turned(degrees: Int, page: Size, scale: Float, block: DrawScope.() -> Unit) {
    when (quarterTurns(degrees)) {
        90 -> translate(page.height * scale, 0f) { rotate(90f, Offset.Zero, block) }
        180 -> translate(page.width * scale, page.height * scale) { rotate(180f, Offset.Zero, block) }
        270 -> translate(0f, page.width * scale) { rotate(270f, Offset.Zero, block) }
        else -> block()
    }
}
