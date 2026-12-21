package io.arrufat.trapezist.reader

import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.graphics.drawscope.DrawScope
import androidx.compose.ui.graphics.drawscope.rotate
import androidx.compose.ui.graphics.drawscope.translate
import io.arrufat.trapezist.core.Size

/** Normalizes [degrees] to `[0, 360)`. */
internal fun quarterTurns(degrees: Int): Int = degrees.mod(360)

/** Returns page dimensions rotated clockwise by [degrees]. */
internal fun Size.turned(degrees: Int): Size = if (quarterTurns(degrees) % 180 != 0) Size(height, width) else this

/** Maps unturned page point `([x], [y])` to rotated page coordinates for [degrees]. */
internal fun turnPoint(x: Float, y: Float, page: Size, degrees: Int): Offset = when (quarterTurns(degrees)) {
    90 -> Offset(page.height - y, x)
    180 -> Offset(page.width - x, page.height - y)
    270 -> Offset(y, page.width - x)
    else -> Offset(x, y)
}

/** Inverse of [turnPoint]: maps rotated coordinates `([u], [v])` back to unturned page points. */
internal fun unturnPoint(u: Float, v: Float, page: Size, degrees: Int): Offset = when (quarterTurns(degrees)) {
    90 -> Offset(v, page.height - u)
    180 -> Offset(page.width - u, page.height - v)
    270 -> Offset(page.width - v, u)
    else -> Offset(u, v)
}

/** Maps unturned rectangle `([x0], [y0], [x1], [y1])` into rotated page coordinates. */
internal fun turnRect(x0: Float, y0: Float, x1: Float, y1: Float, page: Size, degrees: Int): Rect {
    val a = turnPoint(x0, y0, page, degrees)
    val b = turnPoint(x1, y1, page, degrees)
    return Rect(minOf(a.x, b.x), minOf(a.y, b.y), maxOf(a.x, b.x), maxOf(a.y, b.y))
}

/** Applies the clockwise [degrees] canvas transform for a [page] drawn at [scale] pixels per point. */
internal inline fun DrawScope.turned(degrees: Int, page: Size, scale: Float, block: DrawScope.() -> Unit) {
    when (quarterTurns(degrees)) {
        90 -> translate(page.height * scale, 0f) { rotate(90f, Offset.Zero, block) }
        180 -> translate(page.width * scale, page.height * scale) { rotate(180f, Offset.Zero, block) }
        270 -> translate(0f, page.width * scale) { rotate(270f, Offset.Zero, block) }
        else -> block()
    }
}
