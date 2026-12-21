package io.arrufat.trapezist.reader

import androidx.compose.foundation.Canvas
import androidx.compose.foundation.layout.BoxScope
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.material3.MaterialTheme
import androidx.compose.runtime.Composable
import androidx.compose.runtime.Stable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateListOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.PathEffect
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.drawscope.DrawScope
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.unit.dp
import io.arrufat.trapezist.core.FieldKind
import io.arrufat.trapezist.core.Shape
import io.arrufat.trapezist.resources.*
import kotlin.math.PI
import kotlin.math.abs
import kotlin.math.atan2
import kotlin.math.cos
import kotlin.math.hypot
import kotlin.math.sin
import org.jetbrains.compose.resources.DrawableResource
import org.jetbrains.compose.resources.StringResource

val Shape.icon: DrawableResource
    get() = when (this) {
        Shape.Arrow -> Res.drawable.ic_arrow_outward
        Shape.Rectangle -> Res.drawable.ic_rectangle
        Shape.Ellipse -> Res.drawable.ic_circle
        Shape.Polygon -> Res.drawable.ic_polygon
    }

val Shape.label: StringResource
    get() = when (this) {
        Shape.Arrow -> Res.string.arrow
        Shape.Rectangle -> Res.string.rectangle
        Shape.Ellipse -> Res.string.ellipse
        Shape.Polygon -> Res.string.polygon
    }

/** Minimum drag extent in PDF points required to commit a [Draft]. */
private const val MinDraft = 4f

internal enum class DraftKind { Shape, Redact, SelectArea, FormField }

/** Live box or shape drag in progress on [page] in PDF points. */
@Stable
internal class Draft(
    val page: Int,
    val kind: DraftKind,
    val shape: Shape? = null,
    val fieldKind: FieldKind? = null,
    val color: Int = 0xFF000000.toInt(),
    val width: Float = 2f,
    val from: Offset,
) {
    var to by mutableStateOf(from)

    val big: Boolean
        get() = if (kind == DraftKind.Shape && shape == Shape.Arrow) {
            (to - from).getDistance() >= MinDraft
        } else {
            abs(to.x - from.x) >= MinDraft && abs(to.y - from.y) >= MinDraft
        }

    /** Normalized `[x0, y0, x1, y1]` bounds in page points. */
    val box: FloatArray
        get() = floatArrayOf(minOf(from.x, to.x), minOf(from.y, to.y), maxOf(from.x, to.x), maxOf(from.y, to.y))
}

private val RedactBorderColor = Color(0.88f, 0.11f, 0.14f)
private val SelectAreaAccent = Color(0xFF3685E3)
private val FieldDraftAccent = Color(0xFF1A5FB4)

/** Draws [draft] at [scale] pixels per point. */
internal fun DrawScope.drawDraft(draft: Draft, scale: Float, dark: Boolean) {
    val (x0, y0, x1, y1) = draft.box
    val topLeft = Offset(x0 * scale, y0 * scale)
    val size = Size((x1 - x0) * scale, (y1 - y0) * scale)
    when (draft.kind) {
        DraftKind.Redact -> {
            val fill = Color(if (dark) darkColor(draft.color) else draft.color)
            drawRect(fill.copy(alpha = 0.30f), topLeft, size)
            drawRect(RedactBorderColor, topLeft, size, style = Stroke(maxOf(1f, 1.5f * scale)))
            return
        }
        DraftKind.SelectArea -> {
            val dash = PathEffect.dashPathEffect(floatArrayOf(8f * scale.coerceAtLeast(1f), 4f * scale.coerceAtLeast(1f)))
            drawRect(SelectAreaAccent.copy(alpha = 0.14f), topLeft, size)
            drawRect(SelectAreaAccent, topLeft, size, style = Stroke(maxOf(1.5f, 1.5f * scale), pathEffect = dash))
            return
        }
        DraftKind.FormField -> {
            val dash = PathEffect.dashPathEffect(floatArrayOf(6f * scale.coerceAtLeast(1f), 4f * scale.coerceAtLeast(1f)))
            drawRect(FieldDraftAccent.copy(alpha = 0.12f), topLeft, size)
            drawRect(FieldDraftAccent, topLeft, size, style = Stroke(maxOf(1.5f, 1.5f * scale), pathEffect = dash))
            return
        }
        DraftKind.Shape -> {}
    }
    val shape = draft.shape ?: return
    val color = Color(if (dark) darkColor(draft.color) else draft.color)
    val width = maxOf(1f, draft.width * scale)
    val stroke = Stroke(width, cap = StrokeCap.Round)
    when (shape) {
        Shape.Rectangle -> drawRect(color, topLeft, size, style = stroke)
        Shape.Ellipse -> drawOval(color, topLeft, size, style = stroke)
        Shape.Arrow -> {
            val a = draft.from * scale
            val b = draft.to * scale
            drawLine(color, a, b, width, StrokeCap.Round)
            val angle = atan2(b.y - a.y, b.x - a.x)
            val head = minOf(maxOf(width * 4.5f, 8f * scale), hypot(b.x - a.x, b.y - a.y) / 2)
            for (side in listOf(-1, 1)) {
                val turn = angle + side * (PI.toFloat() * 5 / 6)
                drawLine(color, b, Offset(b.x + head * cos(turn), b.y + head * sin(turn)), width, StrokeCap.Round)
            }
        }
        Shape.Polygon -> {}
    }
}

/** Tap-to-place polygon corners in progress on [page], in page points. */
@Stable
internal class PolygonDraft(val page: Int, var color: Int, var width: Float) {
    val corners = mutableStateListOf<Offset>()

    fun pointsArray(): FloatArray {
        val out = FloatArray(corners.size * 2)
        corners.forEachIndexed { index, pt ->
            out[index * 2] = pt.x
            out[index * 2 + 1] = pt.y
        }
        return out
    }

    /** Returns `true` when [point] is within close-polygon snap distance of the first corner. */
    fun closesAt(point: Offset, pointsPerPixel: Float): Boolean {
        if (corners.size < 3) return false
        return (point - corners.first()).getDistance() <= 18f * pointsPerPixel
    }
}

/** Live preview overlay for an in-progress [PolygonDraft]. */
@Composable
internal fun BoxScope.PolygonOverlay(draft: PolygonDraft, placement: Placement, dark: Boolean) {
    val corners = draft.corners.toList()
    if (corners.isEmpty()) return
    val color = Color(if (dark) darkColor(draft.color) else draft.color)
    val primary = MaterialTheme.colorScheme.primary
    Canvas(Modifier.fillMaxSize()) {
        val strokeWidth = maxOf(1.5f, draft.width * placement.scale)
        val screenPts = corners.map { placement.at(it.x, it.y) }
        for (i in 0 until screenPts.lastIndex) {
            drawLine(color, screenPts[i], screenPts[i + 1], strokeWidth, StrokeCap.Round)
        }
        if (screenPts.size >= 3) {
            val dash = PathEffect.dashPathEffect(floatArrayOf(10f, 8f))
            drawLine(color.copy(alpha = 0.7f), screenPts.last(), screenPts.first(), strokeWidth, StrokeCap.Round, pathEffect = dash)
        }
        val radius = maxOf(5.dp.toPx(), strokeWidth * 1.4f)
        screenPts.forEachIndexed { index, pt ->
            val dotColor = if (index == 0 && screenPts.size >= 3) primary else color
            drawCircle(Color.White, radius + 1.5.dp.toPx(), pt)
            drawCircle(dotColor, radius, pt)
        }
    }
}
