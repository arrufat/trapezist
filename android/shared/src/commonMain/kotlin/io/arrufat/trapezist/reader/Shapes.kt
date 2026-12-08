package io.arrufat.trapezist.reader

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.ButtonGroupDefaults
import androidx.compose.material3.ExperimentalMaterial3ExpressiveApi
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.ToggleButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.Stable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.drawscope.DrawScope
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.unit.dp
import io.arrufat.trapezist.core.Shape
import io.arrufat.trapezist.resources.*
import kotlin.math.PI
import kotlin.math.atan2
import kotlin.math.cos
import kotlin.math.hypot
import kotlin.math.sin
import org.jetbrains.compose.resources.DrawableResource
import org.jetbrains.compose.resources.StringResource
import org.jetbrains.compose.resources.painterResource
import org.jetbrains.compose.resources.stringResource

val Shape.icon: DrawableResource
    get() = when (this) {
        Shape.Arrow -> Res.drawable.ic_arrow_outward
        Shape.Rectangle -> Res.drawable.ic_rectangle
        Shape.Ellipse -> Res.drawable.ic_circle
    }

val Shape.label: StringResource
    get() = when (this) {
        Shape.Arrow -> Res.string.arrow
        Shape.Rectangle -> Res.string.rectangle
        Shape.Ellipse -> Res.string.ellipse
    }

/** Smaller than this in points, a drag drew nothing: a slip, or a tap */
private const val MinDraft = 4f

/**
 * A shape, or a box to redact when [shape] is null, being dragged out on [page] from [from], in
 * its points, not yet in the document
 */
@Stable
internal class Draft(val page: Int, val shape: Shape?, val color: Int, val width: Float, val from: Offset) {
    var to by mutableStateOf(from)

    val big: Boolean
        get() = if (shape == Shape.Arrow) (to - from).getDistance() >= MinDraft
        else kotlin.math.abs(to.x - from.x) >= MinDraft && kotlin.math.abs(to.y - from.y) >= MinDraft

    /** x0, y0, x1, y1 of the box it spans */
    val box: FloatArray
        get() = floatArrayOf(minOf(from.x, to.x), minOf(from.y, to.y), maxOf(from.x, to.x), maxOf(from.y, to.y))
}

/** The desktop's red for what will be redacted */
private val RedactColor = Color(0.88f, 0.11f, 0.14f)

/** [draft] as the document will draw it, [scale] pixels a point */
internal fun DrawScope.drawDraft(draft: Draft, scale: Float, dark: Boolean) {
    val (x0, y0, x1, y1) = draft.box
    val topLeft = Offset(x0 * scale, y0 * scale)
    val size = Size((x1 - x0) * scale, (y1 - y0) * scale)
    val shape = draft.shape
    if (shape == null) {
        drawRect(Color.Black.copy(alpha = 0.25f), topLeft, size)
        drawRect(RedactColor, topLeft, size, style = Stroke(maxOf(1f, 1.5f * scale)))
        return
    }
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
            // A head as MuPDF draws an open arrow: two strokes back from the tip
            val angle = atan2(b.y - a.y, b.x - a.x)
            val head = minOf(maxOf(width * 4.5f, 8f * scale), hypot(b.x - a.x, b.y - a.y) / 2)
            for (side in listOf(-1, 1)) {
                val turn = angle + side * (PI.toFloat() * 5 / 6)
                drawLine(color, b, Offset(b.x + head * cos(turn), b.y + head * sin(turn)), width, StrokeCap.Round)
            }
        }
    }
}

/** The shape to draw, its lines' width and its color */
@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
internal fun ShapeChoices(
    shape: Shape,
    width: Float,
    color: Int,
    onShape: (Shape) -> Unit,
    onWidth: (Float) -> Unit,
    onColor: (Int) -> Unit,
    modifier: Modifier = Modifier,
) {
    Column(modifier, verticalArrangement = Arrangement.spacedBy(8.dp)) {
        Row(horizontalArrangement = Arrangement.spacedBy(ButtonGroupDefaults.ConnectedSpaceBetween)) {
            Shape.entries.forEachIndexed { index, choice ->
                ToggleButton(
                    checked = choice == shape,
                    onCheckedChange = { onShape(choice) },
                    shapes = connectedChoiceShapes(index, Shape.entries.lastIndex),
                    contentPadding = PaddingValues(horizontal = 16.dp),
                ) {
                    Icon(painterResource(choice.icon), contentDescription = stringResource(choice.label))
                }
            }
        }
        InkChoices(width, color, onWidth, onColor)
    }
}

/** As the desktop asks: everything under the marks goes */
@Composable
internal fun ApplyRedactionsDialog(onApply: () -> Unit, onDismiss: () -> Unit) {
    AlertDialog(
        onDismissRequest = onDismiss,
        icon = { Icon(painterResource(Res.drawable.ic_redact), contentDescription = null) },
        title = { Text(stringResource(Res.string.apply_redactions_title)) },
        text = { Text(stringResource(Res.string.apply_redactions_body)) },
        confirmButton = { TextButton(onClick = onApply) { Text(stringResource(Res.string.apply)) } },
        dismissButton = { TextButton(onClick = onDismiss) { Text(stringResource(Res.string.cancel)) } },
    )
}
