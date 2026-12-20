package io.arrufat.trapezist.reader

import androidx.compose.foundation.Canvas
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.BoxScope
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.ButtonGroupDefaults
import androidx.compose.material3.ExperimentalMaterial3ExpressiveApi
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.ToggleButton
import io.arrufat.trapezist.Tooltip
import androidx.compose.runtime.Composable
import androidx.compose.runtime.Stable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateListOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.saveable.rememberSaveable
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
        Shape.Polygon -> Res.drawable.ic_polygon
    }

val Shape.label: StringResource
    get() = when (this) {
        Shape.Arrow -> Res.string.arrow
        Shape.Rectangle -> Res.string.rectangle
        Shape.Ellipse -> Res.string.ellipse
        Shape.Polygon -> Res.string.polygon
    }

/** Smaller than this in points, a drag drew nothing: a slip, or a tap */
private const val MinDraft = 4f

/** What kind of box is being dragged out on a page */
internal enum class DraftKind { Shape, Redact, SelectArea, FormField }

/**
 * A shape, redaction mark, area selection, or form field box being dragged out on [page] from
 * [from], in page points, not yet committed to the document
 */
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
            kotlin.math.abs(to.x - from.x) >= MinDraft && kotlin.math.abs(to.y - from.y) >= MinDraft
        }

    /** x0, y0, x1, y1 of the box it spans */
    val box: FloatArray
        get() = floatArrayOf(minOf(from.x, to.x), minOf(from.y, to.y), maxOf(from.x, to.x), maxOf(from.y, to.y))
}

/** The desktop's red for what will be redacted */
private val RedactBorderColor = Color(0.88f, 0.11f, 0.14f)
private val SelectAreaAccent = Color(0xFF3685E3)
private val FieldDraftAccent = Color(0xFF1A5FB4)

/** [draft] as the document will draw it, [scale] pixels a point */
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
            // A head as MuPDF draws an open arrow: two strokes back from the tip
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

/** Corners of a polygon being placed tap by tap on [page], in page points */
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

    /** True when [point] is close enough to the first corner to close the polygon */
    fun closesAt(point: Offset, pointsPerPixel: Float): Boolean {
        if (corners.size < 3) return false
        val first = corners.first()
        val threshold = 18f * pointsPerPixel
        return (point - first).getDistance() <= threshold
    }
}

/** Live dashed preview of a polygon being placed corner by corner over its page */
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
                Tooltip(choice.label) {
                    ToggleButton(
                        checked = choice == shape,
                        onCheckedChange = { onShape(choice) },
                        shapes = connectedChoiceShapes(index, Shape.entries.lastIndex),
                        contentPadding = PaddingValues(horizontal = 12.dp),
                    ) {
                        Icon(painterResource(choice.icon), contentDescription = stringResource(choice.label))
                    }
                }
            }
        }
        InkChoices(width, color, onWidth, onColor)
    }
}

/** Asks before something that can't be undone: [confirm] in the error color, or cancel */
@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
internal fun ConfirmDestructiveDialog(
    title: StringResource,
    body: StringResource,
    confirm: StringResource,
    onConfirm: () -> Unit,
    onDismiss: () -> Unit,
    icon: DrawableResource? = null,
) {
    AlertDialog(
        onDismissRequest = onDismiss,
        icon = icon?.let { { Icon(painterResource(it), contentDescription = null) } },
        title = { Text(stringResource(title)) },
        text = { Text(stringResource(body)) },
        confirmButton = {
            Button(
                onClick = onConfirm,
                shapes = ButtonDefaults.shapes(),
                colors = ButtonDefaults.buttonColors(
                    containerColor = MaterialTheme.colorScheme.error,
                    contentColor = MaterialTheme.colorScheme.onError,
                ),
            ) { Text(stringResource(confirm)) }
        },
        dismissButton = { TextButton(onClick = onDismiss, shapes = ButtonDefaults.shapes()) { Text(stringResource(Res.string.cancel)) } },
    )
}

/** As the desktop asks: everything under the marks goes */
@Composable
internal fun ApplyRedactionsDialog(onApply: () -> Unit, onDismiss: () -> Unit) = ConfirmDestructiveDialog(
    title = Res.string.apply_redactions_title,
    body = Res.string.apply_redactions_body,
    confirm = Res.string.apply,
    onConfirm = onApply,
    onDismiss = onDismiss,
    icon = Res.drawable.ic_redact,
)

/** Dialog to edit the text printed over redacted areas */
@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
internal fun RedactOverlayTextDialog(
    initialText: String,
    onSave: (String) -> Unit,
    onDismiss: () -> Unit,
) {
    var value by rememberSaveable(initialText) { mutableStateOf(initialText) }
    AlertDialog(
        onDismissRequest = onDismiss,
        icon = { Icon(painterResource(Res.drawable.ic_redact), contentDescription = null) },
        title = { Text(stringResource(Res.string.overlay_text)) },
        text = {
            OutlinedTextField(
                value = value,
                onValueChange = { if (it.length <= 120) value = it },
                placeholder = { Text(stringResource(Res.string.overlay_text_hint)) },
                singleLine = true,
                modifier = Modifier.fillMaxWidth(),
            )
        },
        confirmButton = {
            Button(onClick = { onSave(value) }, shapes = ButtonDefaults.shapes()) {
                Text(stringResource(Res.string.apply))
            }
        },
        dismissButton = {
            TextButton(onClick = onDismiss, shapes = ButtonDefaults.shapes()) {
                Text(stringResource(Res.string.cancel))
            }
        },
    )
}
