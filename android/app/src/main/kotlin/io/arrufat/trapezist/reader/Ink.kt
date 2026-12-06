package io.arrufat.trapezist.reader

import androidx.compose.runtime.Stable
import androidx.compose.runtime.mutableStateListOf
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Path
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.StrokeJoin
import androidx.compose.ui.graphics.drawscope.DrawScope
import androidx.compose.ui.graphics.drawscope.Stroke

/** Black, red, blue, green, orange and purple */
internal val PenColors = listOf(0xFF241F31, 0xFFE01C24, 0xFF3685E3, 0xFF33D17A, 0xFFF57800, 0xFFBF61D9).map { it.toInt() }

/** In points; the desktop app's default is the second */
internal val PenWidths = listOf(1f, 2f, 4f, 8f)

/** Strokes being drawn: those the pen lifted from, then the one it's drawing */
@Stable
internal open class Strokes {
    val strokes = mutableStateListOf<List<Offset>>()
    val stroke = mutableStateListOf<Offset>()

    val isEmpty get() = strokes.isEmpty() && stroke.isEmpty()

    fun lift() {
        // A dot is a stroke too: one point draws as nothing
        if (stroke.size == 1) stroke += stroke[0] + Offset(0.01f, 0.01f)
        if (stroke.isNotEmpty()) strokes += stroke.toList()
        stroke.clear()
    }

    fun clear() {
        strokes.clear()
        stroke.clear()
    }

    /** How many points each stroke has */
    fun counts() = IntArray(strokes.size) { strokes[it].size }

    /** Every stroke's points as x, y pairs, one after the other */
    fun points(): FloatArray {
        val out = FloatArray(strokes.sumOf { it.size } * 2)
        var i = 0
        for (stroke in strokes) {
            for (point in stroke) {
                out[i++] = point.x
                out[i++] = point.y
            }
        }
        return out
    }
}

/**
 * Strokes drawn on [page] and not yet added to the document, in its points: they become
 * one drawing when the pen rests
 */
@Stable
internal class Sketch(val page: Int, val color: Int, val width: Float) : Strokes()

/** [sketch] on its page drawn [scale] pixels a point, recolored as dark pages are if [dark] */
internal fun DrawScope.drawSketch(sketch: Sketch, scale: Float, dark: Boolean) {
    val color = Color(if (dark) darkColor(sketch.color) else sketch.color)
    drawStrokes(sketch, scale, color, maxOf(1f, sketch.width * scale))
}

/** [strokes] drawn [scale] pixels a point, [width] pixels wide and round */
internal fun DrawScope.drawStrokes(strokes: Strokes, scale: Float, color: Color, width: Float) {
    val style = Stroke(width, cap = StrokeCap.Round, join = StrokeJoin.Round)
    for (stroke in strokes.strokes) drawPath(pathOf(stroke, scale), color, style = style)
    if (strokes.stroke.isNotEmpty()) drawPath(pathOf(strokes.stroke, scale), color, style = style)
}

internal fun pathOf(points: List<Offset>, scale: Float) = Path().apply {
    moveTo(points[0].x * scale, points[0].y * scale)
    for (i in 1 until points.size) lineTo(points[i].x * scale, points[i].y * scale)
}

/** White paper and black ink as dark pages show them */
internal val DarkPaper = Color(darkColor(android.graphics.Color.WHITE))
internal val DarkInk = Color(darkColor(android.graphics.Color.BLACK))

/**
 * [color] as dark pages show it: its luminance inverted onto charcoal paper and
 * off-white ink, as src/core/dark.zig recolors pages
 */
internal fun darkColor(color: Int): Int {
    val r = android.graphics.Color.red(color)
    val g = android.graphics.Color.green(color)
    val b = android.graphics.Color.blue(color)
    val luma2 = (39336 * r + 76884 * g + 14900 * b + 32768) shr 16
    fun channel(v: Int, black: Int, white: Int): Int {
        val inverted = (v + 259 - luma2).coerceIn(0, 255)
        var x = inverted * (white - black) + 128
        x += x shr 8
        return black + (x shr 8)
    }
    return android.graphics.Color.rgb(channel(r, 0x1b, 0xe8), channel(g, 0x1b, 0xe8), channel(b, 0x1f, 0xe4))
}
