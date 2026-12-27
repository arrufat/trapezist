package io.arrufat.trapezist.reader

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
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material3.ButtonGroupDefaults
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.ExperimentalMaterial3ExpressiveApi
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.IconButtonDefaults
import androidx.compose.material3.LocalContentColor
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.material3.ToggleButton
import androidx.compose.material3.TooltipAnchorPosition
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.PathEffect
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import io.arrufat.trapezist.Tooltip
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
import io.arrufat.trapezist.resources.*
import kotlin.math.abs
import kotlin.math.roundToInt
import kotlin.math.sqrt
import org.jetbrains.compose.resources.DrawableResource
import org.jetbrains.compose.resources.StringResource
import org.jetbrains.compose.resources.painterResource
import org.jetbrains.compose.resources.pluralStringResource
import org.jetbrains.compose.resources.stringResource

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

/** Selected annotation snapshot for inspection, restyling, clipboard, comment, or deletion. */
internal data class Picked(
    val page: Int,
    val id: Int,
    val annotType: Int,
    val kind: Markup?,
    val color: Int,
    val width: Float,
    val rects: FloatArray,
    val comment: String = "",
    val styled: Boolean = true,
    val shape: Boolean = false,
    val font: TextFont = TextFont.Sans,
    val fontSize: Float = 12f,
    val overlayText: String = "",
    val overlayRepeat: Boolean = false,
    val readonly: Boolean = false,
) {
    override fun equals(other: Any?): Boolean {
        if (this === other) return true
        if (other !is Picked) return false
        return page == other.page &&
            id == other.id &&
            annotType == other.annotType &&
            kind == other.kind &&
            color == other.color &&
            width == other.width &&
            rects.contentEquals(other.rects) &&
            comment == other.comment &&
            styled == other.styled &&
            shape == other.shape &&
            font == other.font &&
            fontSize == other.fontSize &&
            overlayText == other.overlayText &&
            overlayRepeat == other.overlayRepeat &&
            readonly == other.readonly
    }

    override fun hashCode(): Int {
        var result = page
        result = 31 * result + id
        result = 31 * result + annotType
        result = 31 * result + (kind?.hashCode() ?: 0)
        result = 31 * result + color
        result = 31 * result + width.hashCode()
        result = 31 * result + rects.contentHashCode()
        result = 31 * result + comment.hashCode()
        result = 31 * result + styled.hashCode()
        result = 31 * result + shape.hashCode()
        result = 31 * result + font.hashCode()
        result = 31 * result + fontSize.hashCode()
        result = 31 * result + overlayText.hashCode()
        result = 31 * result + overlayRepeat.hashCode()
        result = 31 * result + readonly.hashCode()
        return result
    }
}

/** Returns the topmost annotation hit at [point], or `null` if none. */
internal fun annotAt(annots: List<Annot>, point: PagePoint, density: Float, includeWidgets: Boolean = false): Listed? {
    val slop = 8 * density * point.pointsPerPixel
    val annot = annots.lastOrNull {
        when {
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

/** Tests whether `([x], [y])` lies within [slop] of a shape's outline so interior text stays selectable. */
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
            abs(sqrt(dx * dx + dy * dy) - 1f) * minOf(rx, ry) <= slop
        }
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

@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun MarkupKindButtons(
    kind: Markup,
    onKind: (Markup) -> Unit,
    tooltipPosition: TooltipAnchorPosition = TooltipAnchorPosition.Above,
) {
    ToggleGroup(Markup.entries.map { Toggle(it.label, it.icon, it == kind) { onKind(it) } }, tooltipPosition)
}

@OptIn(ExperimentalMaterial3Api::class, ExperimentalMaterial3ExpressiveApi::class)
@Composable
internal fun StrokeWidthButtons(
    width: Float,
    onWidth: (Float) -> Unit,
    tooltipPosition: TooltipAnchorPosition = TooltipAnchorPosition.Above,
) {
    Row(horizontalArrangement = Arrangement.spacedBy(ButtonGroupDefaults.ConnectedSpaceBetween)) {
        PenWidths.forEachIndexed { index, choice ->
            val label = pluralStringResource(Res.plurals.width_points, choice.roundToInt(), choice.roundToInt())
            Tooltip(label, tooltipPosition) {
                ToggleButton(
                    checked = abs(choice - width) < 0.25f,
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

@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun ShapeKindButtons(
    shape: Shape,
    onShape: (Shape) -> Unit,
    tooltipPosition: TooltipAnchorPosition = TooltipAnchorPosition.Above,
) {
    ToggleGroup(Shape.entries.map { Toggle(it.label, it.icon, it == shape) { onShape(it) } }, tooltipPosition)
}

/** Connected font-family buttons for Sans, Serif, and Mono; none checked when [font] is `null`. */
@Composable
internal fun FontFamilyButtons(font: TextFont?, onFont: (TextFont) -> Unit) {
    ConnectedToggleRow(
        items = TextFont.entries,
        chosen = font,
        onChoice = onFont,
        fillWidth = false,
        contentPadding = PaddingValues(horizontal = 10.dp),
        hapticTick = false,
    ) { choice ->
        Text(stringResource(choice.label), style = MaterialTheme.typography.labelLarge, maxLines = 1)
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun FieldKindButtons(
    kind: FieldKind,
    onKind: (FieldKind) -> Unit,
    tooltipPosition: TooltipAnchorPosition = TooltipAnchorPosition.Above,
) {
    ToggleGroup(FieldKind.entries.map { Toggle(it.label, it.icon, it == kind) { onKind(it) } }, tooltipPosition)
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun MarkupChoices(kind: Markup, color: Int, onKind: (Markup) -> Unit, onColor: (Int) -> Unit, modifier: Modifier = Modifier) {
    Column(modifier, verticalArrangement = Arrangement.spacedBy(8.dp), horizontalAlignment = Alignment.CenterHorizontally) {
        MarkupKindButtons(kind, onKind)
        ColorChoices(AnnotColors, color, onColor)
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun InkChoices(width: Float, color: Int, onWidth: (Float) -> Unit, onColor: (Int) -> Unit, modifier: Modifier = Modifier) {
    Column(modifier, verticalArrangement = Arrangement.spacedBy(8.dp), horizontalAlignment = Alignment.CenterHorizontally) {
        StrokeWidthButtons(width, onWidth)
        ColorChoices(PenColors, color, onColor)
    }
}

/** Single icon toggle entry in a [ToggleGroup]. */
internal class Toggle(val label: StringResource, val icon: DrawableResource, val checked: Boolean, val onClick: () -> Unit)

/** Connected group of icon toggle buttons with tooltips anchored above. */
@Composable
internal fun ToggleGroup(toggles: List<Toggle>) = ToggleGroupAbove(toggles)

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun ToggleGroupAbove(toggles: List<Toggle>) = ToggleGroup(toggles, TooltipAnchorPosition.Above)

/** Connected group of icon toggle buttons with tooltips anchored at [tooltipPosition]. */
@OptIn(ExperimentalMaterial3Api::class, ExperimentalMaterial3ExpressiveApi::class)
@Composable
internal fun ToggleGroup(toggles: List<Toggle>, tooltipPosition: TooltipAnchorPosition) {
    Row(horizontalArrangement = Arrangement.spacedBy(ButtonGroupDefaults.ConnectedSpaceBetween)) {
        toggles.forEachIndexed { index, toggle ->
            Tooltip(toggle.label, tooltipPosition) {
                ToggleButton(
                    checked = toggle.checked,
                    onCheckedChange = { toggle.onClick() },
                    shapes = connectedChoiceShapes(index, toggles.lastIndex),
                    contentPadding = PaddingValues(horizontal = 10.dp),
                ) {
                    Icon(painterResource(toggle.icon), contentDescription = stringResource(toggle.label))
                }
            }
        }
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
        for (choice in colors) Swatch(choice, choice == color, 40.dp) { onColor(choice) }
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
            .padding(8.dp)
            .clip(CircleShape)
            .background(Color(color))
            .border(1.dp, MaterialTheme.colorScheme.outlineVariant, CircleShape),
    )
}

@OptIn(ExperimentalMaterial3Api::class, ExperimentalMaterial3ExpressiveApi::class)
@Composable
internal fun AnnotCommentButton(tooltipPosition: TooltipAnchorPosition, onClick: () -> Unit) {
    Tooltip(Res.string.comment, tooltipPosition) {
        IconButton(onClick = onClick, shapes = IconButtonDefaults.shapes()) {
            Icon(painterResource(Res.drawable.ic_add_comment), contentDescription = stringResource(Res.string.comment))
        }
    }
}

@OptIn(ExperimentalMaterial3Api::class, ExperimentalMaterial3ExpressiveApi::class)
@Composable
internal fun AnnotCopyButton(tooltipPosition: TooltipAnchorPosition, onClick: () -> Unit) {
    Tooltip(Res.string.copy, tooltipPosition) {
        IconButton(onClick = onClick, shapes = IconButtonDefaults.shapes()) {
            Icon(painterResource(Res.drawable.ic_content_copy), contentDescription = stringResource(Res.string.copy))
        }
    }
}

@OptIn(ExperimentalMaterial3Api::class, ExperimentalMaterial3ExpressiveApi::class)
@Composable
internal fun AnnotCutButton(tooltipPosition: TooltipAnchorPosition, onClick: () -> Unit) {
    Tooltip(Res.string.cut, tooltipPosition) {
        IconButton(onClick = onClick, shapes = IconButtonDefaults.shapes()) {
            Icon(painterResource(Res.drawable.ic_content_cut), contentDescription = stringResource(Res.string.cut))
        }
    }
}

@OptIn(ExperimentalMaterial3Api::class, ExperimentalMaterial3ExpressiveApi::class)
@Composable
internal fun AnnotDeleteButton(tooltipPosition: TooltipAnchorPosition, onClick: () -> Unit) {
    Tooltip(Res.string.delete, tooltipPosition) {
        IconButton(
            onClick = onClick,
            shapes = IconButtonDefaults.shapes(),
            colors = IconButtonDefaults.iconButtonColors(contentColor = MaterialTheme.colorScheme.error),
        ) {
            Icon(painterResource(Res.drawable.ic_delete), contentDescription = stringResource(Res.string.delete))
        }
    }
}

/** Single-row action strip for a selected annotation inside [AnnotateOptionsBar]. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun SelectedActionsRow(
    includeComment: Boolean,
    readonly: Boolean,
    tooltipPosition: TooltipAnchorPosition = TooltipAnchorPosition.Above,
    onComment: () -> Unit,
    onCopy: () -> Unit,
    onCut: () -> Unit,
    onDelete: () -> Unit,
) {
    Row(verticalAlignment = Alignment.CenterVertically) {
        if (includeComment) AnnotCommentButton(tooltipPosition, onComment)
        AnnotCopyButton(tooltipPosition, onCopy)
        if (!readonly) {
            AnnotCutButton(tooltipPosition, onCut)
            AnnotDeleteButton(tooltipPosition, onDelete)
        }
    }
}

/** Dashed selection outline drawn around [picked] while in annotation mode. */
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

/** Floating quick-action bar shown over [picked] in reading mode. */
@OptIn(ExperimentalMaterial3Api::class)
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
        val showChoices = picked.kind != null || (picked.styled && picked.annotType != Annot.REDACT && picked.annotType != Annot.FREE_TEXT)
        Column(horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(4.dp)) {
            if (picked.kind != null) {
                MarkupChoices(picked.kind, picked.color, onKind, onColor)
            } else if (showChoices) {
                InkChoices(picked.width, picked.color, onWidth, onColor)
            }
            if (showChoices) {
                HorizontalDivider(Modifier.width(180.dp), color = MaterialTheme.colorScheme.outlineVariant)
            }
            SelectedActionsRow(
                includeComment = true,
                readonly = picked.readonly,
                tooltipPosition = TooltipAnchorPosition.Above,
                onComment = onComment,
                onCopy = onCopy,
                onCut = onCut,
                onDelete = onDelete,
            )
        }
    }
}
