package io.arrufat.trapezist.reader

import org.jetbrains.compose.resources.DrawableResource
import io.arrufat.trapezist.resources.*
import org.jetbrains.compose.resources.StringResource
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxScope
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material3.ButtonGroupDefaults
import androidx.compose.material3.ExperimentalMaterial3ExpressiveApi
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.IconButtonDefaults
import androidx.compose.material3.LocalContentColor
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.material3.ToggleButton
import io.arrufat.trapezist.TooltipPosition
import io.arrufat.trapezist.Tooltip
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.PathEffect
import androidx.compose.ui.graphics.drawscope.Stroke
import org.jetbrains.compose.resources.painterResource
import org.jetbrains.compose.resources.pluralStringResource
import org.jetbrains.compose.resources.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import io.arrufat.trapezist.core.Annot
import io.arrufat.trapezist.core.Document
import io.arrufat.trapezist.core.FieldKind
import io.arrufat.trapezist.core.Markup
import io.arrufat.trapezist.core.Shape
import io.arrufat.trapezist.core.TextFont
import io.arrufat.trapezist.core.rectContains
import io.arrufat.trapezist.data.AnnotColors
import io.arrufat.trapezist.data.MarkupColors
import io.arrufat.trapezist.data.PenColors
import io.arrufat.trapezist.data.PenWidths
import kotlin.math.roundToInt

internal val Markup.icon: DrawableResource
    get() = when (this) {
        Markup.Highlight -> Res.drawable.ic_ink_highlighter
        Markup.StrikeOut -> Res.drawable.ic_format_strikethrough
        Markup.Underline -> Res.drawable.ic_format_underlined
        Markup.Squiggly -> Res.drawable.ic_format_underlined_squiggle
    }

internal val Markup.label: StringResource
    get() = when (this) {
        Markup.Highlight -> Res.string.highlight
        Markup.StrikeOut -> Res.string.strike_out
        Markup.Underline -> Res.string.underline
        Markup.Squiggly -> Res.string.squiggly
    }

/**
 * An annotation selected to inspect, restyle, copy/cut, comment on, or delete.
 */
internal class Picked(
    val page: Int,
    val id: Int,
    val annotType: Int,
    val kind: Markup?,
    val color: Int,
    val width: Float,
    val rects: FloatArray,
    val comment: String = "",
    /** Its color and width can change */
    val styled: Boolean = true,
    /** A shape, whose style new shapes then take, not the pen's */
    val shape: Boolean = false,
    val font: TextFont = TextFont.Sans,
    val fontSize: Float = 12f,
    val overlayText: String = "",
    val overlayRepeat: Boolean = false,
    val readonly: Boolean = false,
)

/** The annotation under [point], topmost first; null if none */
internal fun annotAt(annots: List<Annot>, point: PagePoint, density: Float, includeWidgets: Boolean = false): Listed? {
    // Some of a finger's width around thin strokes and small icons
    val slop = 8 * density * point.pointsPerPixel
    val annot = annots.lastOrNull {
        when {
            // Hidden, shown in what they answer
            it.inReplyTo != 0 -> false
            it.type == Annot.WIDGET -> includeWidgets && it.contains(point.x, point.y, slop)
            it.markup != null || it.type == Annot.STAMP -> it.contains(point.x, point.y)
            it.type == Annot.INK || it.type == Annot.NOTE || it.type == Annot.CARET || it.type == Annot.FILE_ATTACHMENT ->
                it.contains(point.x, point.y, slop)
            it.type == Annot.FREE_TEXT -> it.contains(point.x, point.y, slop)
            it.type == Annot.REDACT -> it.contains(point.x, point.y)
            it.type in Shapes -> it.outlineNear(point.x, point.y, slop + it.borderWidth)
            else -> false
        }
    } ?: return null
    return Listed(point.page, annot)
}

internal suspend fun annotAt(
    document: Document,
    rows: Rows,
    list: LazyListState,
    zoom: ZoomState,
    at: Offset,
    density: Float,
    includeWidgets: Boolean = false,
): Listed? {
    if (!document.isPdf) return null
    val point = pagePointAt(rows, list, zoom, at) ?: return null
    return annotAt(document.annots(point.page), point, density, includeWidgets)
}

internal fun Annot.picked(page: Int, overlayText: String = "", overlayRepeat: Boolean = false): Picked {
    val fallback = when {
        type == Annot.REDACT -> AnnotColors[0]
        type == Annot.INK || type in Shapes || type == Annot.FREE_TEXT -> PenColors[0]
        else -> MarkupColors[0]
    }
    return Picked(
        page = page,
        id = id,
        annotType = type,
        kind = markup,
        color = color ?: fallback,
        width = borderWidth.takeIf { it > 0f } ?: PenWidths[1],
        rects = rect,
        comment = contents.orEmpty(),
        styled = type != Annot.STAMP && type != Annot.WIDGET && type != Annot.FILE_ATTACHMENT,
        shape = type in Shapes,
        font = textFont,
        fontSize = fontSize.takeIf { it > 0f } ?: 12f,
        overlayText = overlayText,
        overlayRepeat = overlayRepeat,
        readonly = readonly,
    )
}

internal val Shapes = setOf(Annot.LINE, Annot.SQUARE, Annot.CIRCLE, Annot.POLYGON, Annot.POLYLINE)

/**
 * Whether ([x], [y]) is within [slop] of a shape's outline, not anywhere in its box: text inside a
 * rectangle stays to select. An arrow's ends aren't known, so either diagonal of its box counts.
 */
private fun Annot.outlineNear(x: Float, y: Float, slop: Float): Boolean {
    if (!contains(x, y, slop)) return false
    return when (type) {
        Annot.LINE -> nearSegment(x, y, x0, y0, x1, y1, slop) || nearSegment(x, y, x0, y1, x1, y0, slop)
        Annot.CIRCLE -> {
            val rx = (x1 - x0) / 2
            val ry = (y1 - y0) / 2
            if (rx <= 0f || ry <= 0f) return true
            val dx = (x - (x0 + rx)) / rx
            val dy = (y - (y0 + ry)) / ry
            // Distance from the ellipse, roughly, in points
            kotlin.math.abs(kotlin.math.sqrt(dx * dx + dy * dy) - 1f) * minOf(rx, ry) <= slop
        }
        // Rectangles, and polygons' boxes
        else -> !rectContains(x0 + slop, y0 + slop, x1 - slop, y1 - slop, x, y, 0f)
    }
}

private fun nearSegment(x: Float, y: Float, ax: Float, ay: Float, bx: Float, by: Float, slop: Float): Boolean {
    val dx = bx - ax
    val dy = by - ay
    val length = dx * dx + dy * dy
    val t = if (length > 0f) (((x - ax) * dx + (y - ay) * dy) / length).coerceIn(0f, 1f) else 0f
    val px = ax + t * dx - x
    val py = ay + t * dy - y
    return px * px + py * py <= slop * slop
}

@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
internal fun MarkupKindButtons(
    kind: Markup,
    onKind: (Markup) -> Unit,
    tooltipPosition: TooltipPosition = TooltipPosition.Above,
) {
    Row(horizontalArrangement = Arrangement.spacedBy(ButtonGroupDefaults.ConnectedSpaceBetween)) {
        Markup.entries.forEachIndexed { index, choice ->
            Tooltip(choice.label, tooltipPosition) {
                ToggleButton(
                    checked = choice == kind,
                    onCheckedChange = { onKind(choice) },
                    shapes = connectedChoiceShapes(index, Markup.entries.lastIndex),
                    contentPadding = PaddingValues(horizontal = 10.dp),
                ) {
                    Icon(painterResource(choice.icon), contentDescription = stringResource(choice.label))
                }
            }
        }
    }
}

@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
internal fun StrokeWidthButtons(
    width: Float,
    onWidth: (Float) -> Unit,
    tooltipPosition: TooltipPosition = TooltipPosition.Above,
) {
    Row(horizontalArrangement = Arrangement.spacedBy(ButtonGroupDefaults.ConnectedSpaceBetween)) {
        PenWidths.forEachIndexed { index, choice ->
            val label = pluralStringResource(Res.plurals.width_points, choice.roundToInt(), choice.roundToInt())
            Tooltip(label, tooltipPosition) {
                ToggleButton(
                    checked = kotlin.math.abs(choice - width) < 0.25f,
                    onCheckedChange = { onWidth(choice) },
                    shapes = connectedChoiceShapes(index, PenWidths.lastIndex),
                    contentPadding = PaddingValues(horizontal = 10.dp),
                    modifier = Modifier.semantics { contentDescription = label },
                ) {
                    Box(
                        Modifier
                            .size((3 + choice * 2).dp)
                            .clip(CircleShape)
                            .background(LocalContentColor.current),
                    )
                }
            }
        }
    }
}

@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
internal fun ShapeKindButtons(
    shape: Shape,
    onShape: (Shape) -> Unit,
    tooltipPosition: TooltipPosition = TooltipPosition.Above,
) {
    Row(horizontalArrangement = Arrangement.spacedBy(ButtonGroupDefaults.ConnectedSpaceBetween)) {
        Shape.entries.forEachIndexed { index, choice ->
            Tooltip(choice.label, tooltipPosition) {
                ToggleButton(
                    checked = choice == shape,
                    onCheckedChange = { onShape(choice) },
                    shapes = connectedChoiceShapes(index, Shape.entries.lastIndex),
                    contentPadding = PaddingValues(horizontal = 10.dp),
                ) {
                    Icon(painterResource(choice.icon), contentDescription = stringResource(choice.label))
                }
            }
        }
    }
}

/** Sans, Serif and Mono, [font] checked: none when null */
@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
internal fun FontFamilyButtons(font: TextFont?, onFont: (TextFont) -> Unit) {
    Row(horizontalArrangement = Arrangement.spacedBy(ButtonGroupDefaults.ConnectedSpaceBetween)) {
        TextFont.entries.forEachIndexed { index, choice ->
            ToggleButton(
                checked = choice == font,
                onCheckedChange = { onFont(choice) },
                shapes = connectedChoiceShapes(index, TextFont.entries.lastIndex),
                contentPadding = PaddingValues(horizontal = 10.dp),
            ) {
                Text(stringResource(choice.label), style = MaterialTheme.typography.labelLarge, maxLines = 1)
            }
        }
    }
}

@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
internal fun FieldKindButtons(
    kind: FieldKind,
    onKind: (FieldKind) -> Unit,
    tooltipPosition: TooltipPosition = TooltipPosition.Above,
) {
    Row(horizontalArrangement = Arrangement.spacedBy(ButtonGroupDefaults.ConnectedSpaceBetween)) {
        FieldKind.entries.forEachIndexed { index, choice ->
            Tooltip(choice.label, tooltipPosition) {
                ToggleButton(
                    checked = choice == kind,
                    onCheckedChange = { onKind(choice) },
                    shapes = connectedChoiceShapes(index, FieldKind.entries.lastIndex),
                    contentPadding = PaddingValues(horizontal = 10.dp),
                ) {
                    Icon(painterResource(choice.icon), contentDescription = stringResource(choice.label))
                }
            }
        }
    }
}

@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
internal fun MarkupChoices(kind: Markup, color: Int, onKind: (Markup) -> Unit, onColor: (Int) -> Unit, modifier: Modifier = Modifier) {
    Column(modifier, verticalArrangement = Arrangement.spacedBy(8.dp)) {
        MarkupKindButtons(kind, onKind)
        ColorChoices(AnnotColors, color, onColor)
    }
}

@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
internal fun InkChoices(width: Float, color: Int, onWidth: (Float) -> Unit, onColor: (Int) -> Unit, modifier: Modifier = Modifier) {
    Column(modifier, verticalArrangement = Arrangement.spacedBy(8.dp)) {
        StrokeWidthButtons(width, onWidth)
        ColorChoices(PenColors, color, onColor)
    }
}

@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
internal fun connectedChoiceShapes(index: Int, lastIndex: Int) = when (index) {
    0 -> ButtonGroupDefaults.connectedLeadingButtonShapes()
    lastIndex -> ButtonGroupDefaults.connectedTrailingButtonShapes()
    else -> ButtonGroupDefaults.connectedMiddleButtonShapes()
}

@Composable
internal fun ColorChoices(colors: List<Int>, color: Int, onColor: (Int) -> Unit) {
    Row(horizontalArrangement = Arrangement.spacedBy(2.dp), verticalAlignment = Alignment.CenterVertically, modifier = Modifier.padding(horizontal = 2.dp)) {
        for (choice in colors) Swatch(choice, choice == color, 36.dp) { onColor(choice) }
    }
}

@Composable
private fun Swatch(color: Int, chosen: Boolean, size: Dp, onClick: () -> Unit) {
    val ring = MaterialTheme.colorScheme.onSurface
    Box(
        Modifier
            .size(size)
            .clip(CircleShape)
            .then(if (chosen) Modifier.border(2.dp, ring, CircleShape) else Modifier)
            .selectable(selected = chosen, role = Role.RadioButton, onClick = onClick)
            .padding(6.dp)
            .clip(CircleShape)
            .background(Color(color))
            // Black stays visible on dark menus
            .border(1.dp, MaterialTheme.colorScheme.outlineVariant, CircleShape),
    )
}

/** Subtle dashed outline around the currently selected annotation while annotating */
@Composable
internal fun BoxScope.SelectedAnnotOutline(picked: Picked, placement: Placement) {
    if (picked.rects.size < 4) return
    val primary = MaterialTheme.colorScheme.primary
    val r = placement.rect(picked.rects[0], picked.rects[1], picked.rects[2], picked.rects[3])
    Canvas(Modifier.fillMaxSize()) {
        val pad = 3.dp.toPx()
        val dash = PathEffect.dashPathEffect(floatArrayOf(10f, 6f))
        drawRect(
            color = primary,
            topLeft = Offset(r.left - pad, r.top - pad),
            size = Size(r.width + pad * 2, r.height + pad * 2),
            style = Stroke(2.dp.toPx(), pathEffect = dash),
        )
    }
}

/** Over [picked] in reading mode: what it can become, comment, copy, cut, and delete */
@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
internal fun BoxScope.MarkupPicker(
    picked: Picked,
    placement: Placement,
    clearTop: Dp,
    onKind: (Markup) -> Unit,
    onWidth: (Float) -> Unit,
    onColor: (Int) -> Unit,
    onComment: () -> Unit,
    onCopy: () -> Unit,
    onCut: () -> Unit,
    onDelete: () -> Unit,
) {
    FloatingBar(placement, picked.rects, clearTop, padding = PaddingValues(8.dp)) {
        if (picked.kind != null) {
            MarkupChoices(picked.kind, picked.color, onKind, onColor)
        } else if (picked.styled && picked.annotType != Annot.REDACT && picked.annotType != Annot.FREE_TEXT) {
            InkChoices(picked.width, picked.color, onWidth, onColor)
        }
        Column(Modifier.padding(start = 4.dp), horizontalAlignment = Alignment.CenterHorizontally) {
            Row {
                Tooltip(Res.string.comment) {
                    IconButton(onClick = onComment, shapes = IconButtonDefaults.shapes()) {
                        Icon(painterResource(Res.drawable.ic_add_comment), contentDescription = stringResource(Res.string.comment))
                    }
                }
                Tooltip(Res.string.copy) {
                    IconButton(onClick = onCopy, shapes = IconButtonDefaults.shapes()) {
                        Icon(painterResource(Res.drawable.ic_content_copy), contentDescription = stringResource(Res.string.copy))
                    }
                }
            }
            Row {
                if (!picked.readonly) {
                    Tooltip(Res.string.cut) {
                        IconButton(onClick = onCut, shapes = IconButtonDefaults.shapes()) {
                            Icon(painterResource(Res.drawable.ic_content_cut), contentDescription = stringResource(Res.string.cut))
                        }
                    }
                    Tooltip(Res.string.delete) {
                        IconButton(
                            onClick = onDelete,
                            shapes = IconButtonDefaults.shapes(),
                            colors = IconButtonDefaults.iconButtonColors(contentColor = MaterialTheme.colorScheme.error),
                        ) {
                            Icon(painterResource(Res.drawable.ic_delete), contentDescription = stringResource(Res.string.delete))
                        }
                    }
                }
            }
        }
    }
}
