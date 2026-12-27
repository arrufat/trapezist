package io.arrufat.trapezist.reader

import org.jetbrains.compose.resources.DrawableResource
import org.jetbrains.compose.resources.StringResource
import io.arrufat.trapezist.resources.*
import androidx.compose.foundation.background
import androidx.compose.foundation.gestures.detectDragGestures
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxScope
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.RowScope
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.lazy.LazyListItemInfo
import androidx.compose.foundation.lazy.LazyListLayoutInfo
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.selection.LocalTextSelectionColors
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.DropdownMenuGroup
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.DropdownMenuPopup
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.ExperimentalMaterial3ExpressiveApi
import androidx.compose.material3.FloatingToolbarDefaults
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.IconButtonDefaults
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.MenuDefaults
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import io.arrufat.trapezist.Tooltip
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Shape
import androidx.compose.ui.graphics.drawscope.DrawScope
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.layout.layout
import androidx.compose.ui.platform.LocalDensity
import org.jetbrains.compose.resources.painterResource
import org.jetbrains.compose.resources.stringResource
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.IntOffset
import androidx.compose.ui.unit.dp
import io.arrufat.trapezist.core.Selection
import kotlin.math.roundToInt

/** How big a handle looks, inside a finger's target */
private val HandleSize = 22.dp
private val HandleTarget = 48.dp

/** A point on a page in its points, and how many points a screen pixel is */
internal class PagePoint(val page: Int, val x: Float, val y: Float, val pointsPerPixel: Float)

/** The page point under [at], in the pages' box; null between pages */
internal fun pagePointAt(rows: Rows, list: LazyListState, zoom: ZoomState, at: Offset): PagePoint? {
    val info = list.layoutInfo
    val along = if (zoom.paged) at.x else at.y
    val item = info.visibleItemsInfo.firstOrNull {
        val start = info.startOf(it)
        along >= start && along < start + it.size
    } ?: return null
    val page = rows.pageAt(item.index, if (zoom.paged) at.x - info.startOf(item) else at.x, zoom) ?: return null
    val placement = placementOf(rows, list, zoom, page) ?: return null
    val pt = placement.toPoints(at)
    return PagePoint(page, pt.x, pt.y, 1f / placement.scale)
}

/**
 * Where a page is in the pages' box: its corner and pixels per point as it shows, turned by
 * [rotation] from its unturned [page] size
 */
internal class Placement(val left: Float, val top: Float, val scale: Float, val page: io.arrufat.trapezist.core.Size, val rotation: Int = 0) {
    /** Where the page's point ([x], [y]) is in the box */
    fun at(x: Float, y: Float): Offset {
        val shown = turnPoint(x, y, page, rotation)
        return Offset(left + shown.x * scale, top + shown.y * scale)
    }

    /** Where the page's rectangle ([x0], [y0]) to ([x1], [y1]) is in the box */
    fun rect(x0: Float, y0: Float, x1: Float, y1: Float): Rect {
        val shown = turnRect(x0, y0, x1, y1, page, rotation)
        return Rect(left + shown.left * scale, top + shown.top * scale, left + shown.right * scale, top + shown.bottom * scale)
    }

    fun toPoints(at: Offset) = unturnPoint((at.x - left) / scale, (at.y - top) / scale, page, rotation)

    /** A move by [by] in the box, in the page's points */
    fun toPointsBy(by: Offset): Offset = toPoints(Offset(left, top) + by) - toPoints(Offset(left, top))
}

/** Null when [page] is off screen */
internal fun placementOf(rows: Rows, list: LazyListState, zoom: ZoomState, page: Int): Placement? {
    val info = list.layoutInfo
    val item = info.visibleItemsInfo.firstOrNull { it.index == rows.rowOf(page) } ?: return null
    val start = info.startOf(item).toFloat()
    return if (zoom.paged) {
        Placement(start + rows.left(page, zoom), rows.top(item.index, zoom).toFloat(), rows.scale(page, zoom), rows.pageSize(page), rows.rotation)
    } else {
        Placement(rows.left(page, zoom).toFloat(), start, rows.scale(page, zoom), rows.pageSize(page), rows.rotation)
    }
}

/**
 * Where [item] starts in the pages' box, along the list: from the right edge when the list runs
 * right to left
 */
internal fun LazyListLayoutInfo.startOf(item: LazyListItemInfo): Int {
    val start = item.offset - viewportStartOffset
    return if (reverseLayout) viewportSize.width - start - item.size else start
}

internal fun DrawScope.drawSelection(rects: FloatArray, scale: Float, color: Color) {
    for (i in rects.indices step 4) {
        drawRect(
            color,
            Offset(rects[i] * scale, rects[i + 1] * scale),
            Size((rects[i + 2] - rects[i]) * scale, (rects[i + 3] - rects[i + 1]) * scale),
        )
    }
}

/**
 * A handle at each end of [selection] to drag it, and above, unless a handle is held, an M3
 * Expressive floating toolbar with what can be done with the text
 */
@OptIn(ExperimentalMaterial3Api::class, ExperimentalMaterial3ExpressiveApi::class)
@Composable
internal fun BoxScope.SelectionOverlay(
    selection: Selection,
    placement: Placement,
    clearTop: Dp,
    dragging: Boolean,
    onDrag: (end: Boolean, to: Offset) -> Unit,
    onDragging: (Boolean) -> Unit,
    onHighlight: (() -> Unit)?,
    onRedact: (() -> Unit)? = null,
    onAddLink: (() -> Unit)? = null,
    onCopyTable: (() -> Unit)? = null,
    onSaveTableCsv: (() -> Unit)? = null,
    onCopy: () -> Unit,
    onShare: () -> Unit,
    onSelectPage: () -> Unit,
    onSearch: () -> Unit,
) {
    val r = selection.rects
    if (r.isEmpty()) return
    val last = r.size - 4
    // Where the handles hang, and the middle of the line each one moves
    val start = placement.at(r[0], r[3])
    val end = placement.at(r[last + 2], r[last + 3])
    val startLine = placement.at(r[0], (r[1] + r[3]) / 2)
    val endLine = placement.at(r[last + 2], (r[last + 1] + r[last + 3]) / 2)
    Handle(start, end = false, line = startLine, placement, onDrag, onDragging)
    Handle(end, end = true, line = endLine, placement, onDrag, onDragging)
    if (!dragging) {
        var menu by remember { mutableStateOf(false) }
        val overflow = buildList {
            if (onHighlight != null) add(Triple(Res.string.search, Res.drawable.ic_search, onSearch))
            add(Triple(Res.string.select_page, Res.drawable.ic_select_all, onSelectPage))
            onAddLink?.let { add(Triple(Res.string.add_link, Res.drawable.ic_add_link, it)) }
            onRedact?.let { add(Triple(Res.string.redact_selection, Res.drawable.ic_redact, it)) }
            onCopyTable?.let { add(Triple(Res.string.copy_table, Res.drawable.ic_table, it)) }
            onSaveTableCsv?.let { add(Triple(Res.string.save_csv, Res.drawable.ic_download, it)) }
        }
        FloatingBar(
            placement,
            r,
            clearTop,
            below = HandleSize,
            shape = FloatingToolbarDefaults.ContainerShape,
            padding = PaddingValues(horizontal = 6.dp, vertical = 2.dp),
        ) {
            FloatingAction(Res.string.copy, Res.drawable.ic_content_copy, onCopy)
            if (onHighlight != null) {
                FloatingAction(Res.string.highlight, Res.drawable.ic_ink_highlighter, onHighlight)
            } else {
                FloatingAction(Res.string.search, Res.drawable.ic_search, onSearch)
            }
            FloatingAction(Res.string.share, Res.drawable.ic_share, onShare)
            Box {
                Tooltip(Res.string.more_options, enabled = !menu) {
                    IconButton(onClick = { menu = true }, shapes = IconButtonDefaults.shapes()) {
                        Icon(painterResource(Res.drawable.ic_more_vert), contentDescription = stringResource(Res.string.more_options))
                    }
                }
                DropdownMenuPopup(expanded = menu, onDismissRequest = { menu = false }) {
                    DropdownMenuGroup(shapes = MenuDefaults.groupShape(0, 1)) {
                        overflow.forEachIndexed { index, (label, icon, action) ->
                            DropdownMenuItem(
                                onClick = {
                                    menu = false
                                    action()
                                },
                                text = { Text(stringResource(label)) },
                                leadingIcon = { Icon(painterResource(icon), contentDescription = null) },
                                shape = MenuDefaults.itemShape(index, overflow.size).shape,
                            )
                        }
                    }
                }
            }
        }
    }
}

@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
internal fun FloatingBar(
    placement: Placement,
    rects: FloatArray,
    clearTop: Dp,
    below: Dp = 0.dp,
    shape: Shape = FloatingToolbarDefaults.ContainerShape,
    padding: PaddingValues = PaddingValues(4.dp),
    rowModifier: Modifier = Modifier,
    content: @Composable RowScope.() -> Unit,
) {
    val colors = FloatingToolbarDefaults.standardFloatingToolbarColors()
    Surface(
        shape = shape,
        color = colors.toolbarContainerColor,
        contentColor = colors.toolbarContentColor,
        shadowElevation = FloatingToolbarDefaults.ContainerExpandedElevation,
        modifier = Modifier.floatBeside(placement, rects, clearTop, below),
    ) {
        Row(rowModifier.padding(padding), verticalAlignment = Alignment.CenterVertically, content = content)
    }
}

/**
 * Above [rects] if there's room under [clearTop], else [below] under them; centered across, within
 * the screen
 */
@Composable
internal fun Modifier.floatBeside(placement: Placement, rects: FloatArray, clearTop: Dp, below: Dp = 0.dp): Modifier {
    val density = LocalDensity.current
    val gap = with(density) { 8.dp.toPx() }
    var minX = Float.POSITIVE_INFINITY
    var minY = Float.POSITIVE_INFINITY
    var maxX = Float.NEGATIVE_INFINITY
    var maxY = Float.NEGATIVE_INFINITY
    for (i in rects.indices step 4) {
        if (rects[i] < minX) minX = rects[i]
        if (rects[i + 1] < minY) minY = rects[i + 1]
        if (rects[i + 2] > maxX) maxX = rects[i + 2]
        if (rects[i + 3] > maxY) maxY = rects[i + 3]
    }
    val box = placement.rect(minX, minY, maxX, maxY)
    val above = box.top - gap
    val under = box.bottom + gap + with(density) { below.toPx() }
    val middle = box.center.x
    val minTop = with(density) { clearTop.toPx() }
    return layout { measurable, constraints ->
        val placeable = measurable.measure(constraints.copy(minWidth = 0, minHeight = 0))
        layout(placeable.width, placeable.height) {
            val top = if (above - placeable.height >= minTop) above - placeable.height else under
            val left = (middle - placeable.width / 2f).coerceIn(gap, maxOf(gap, constraints.maxWidth - placeable.width - gap))
            placeable.place(left.roundToInt(), top.roundToInt())
        }
    }
}

@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
internal fun FloatingAction(label: StringResource, icon: DrawableResource? = null, onClick: () -> Unit) {
    TextButton(onClick = onClick, shapes = ButtonDefaults.shapes(), contentPadding = PaddingValues(horizontal = 10.dp)) {
        if (icon != null) {
            Icon(painterResource(icon), contentDescription = null, modifier = Modifier.size(18.dp))
            Spacer(Modifier.size(6.dp))
        }
        Text(stringResource(label), style = MaterialTheme.typography.labelLarge, maxLines = 1)
    }
}

/**
 * A teardrop hanging from [at], pointing up at the text. Dragged, it moves its end, keeping the
 * finger as far from [line] as it began.
 */
@Composable
private fun Handle(
    at: Offset,
    end: Boolean,
    line: Offset,
    placement: Placement,
    onDrag: (end: Boolean, to: Offset) -> Unit,
    onDragging: (Boolean) -> Unit,
) {
    val color = LocalTextSelectionColors.current.handleColor
    val latestLine by rememberUpdatedState(line)
    val latestPlacement by rememberUpdatedState(placement)
    val density = LocalDensity.current
    val target = with(density) { HandleTarget.toPx() }
    val size = with(density) { HandleSize.toPx() }
    // The target's corner, so the teardrop's point is at [at]
    val corner = if (end) Offset(at.x - (target - size) / 2, at.y) else Offset(at.x - (target + size) / 2, at.y)
    Box(
        Modifier
            .offset { IntOffset(corner.x.roundToInt(), corner.y.roundToInt()) }
            .size(HandleTarget)
            .pointerInput(end) {
                var finger = Offset.Zero
                var fromLine = Offset.Zero
                detectDragGestures(
                    onDragStart = { down ->
                        onDragging(true)
                        finger = Offset(corner.x + down.x, corner.y + down.y)
                        fromLine = latestLine - finger
                    },
                    onDragEnd = { onDragging(false) },
                    onDragCancel = { onDragging(false) },
                    onDrag = { change, amount ->
                        change.consume()
                        finger += amount
                        onDrag(end, latestPlacement.toPoints(finger + fromLine))
                    },
                )
            },
        contentAlignment = Alignment.TopCenter,
    ) {
        val shape = if (end) {
            RoundedCornerShape(topStartPercent = 0, topEndPercent = 50, bottomEndPercent = 50, bottomStartPercent = 50)
        } else {
            RoundedCornerShape(topStartPercent = 50, topEndPercent = 0, bottomEndPercent = 50, bottomStartPercent = 50)
        }
        Box(
            Modifier
                .size(HandleSize)
                .clip(shape)
                .background(color),
        )
    }
}
