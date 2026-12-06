package io.arrufat.trapezist.reader

import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.content.Intent
import androidx.compose.foundation.background
import androidx.compose.foundation.gestures.detectDragGestures
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxScope
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.RowScope
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.selection.LocalTextSelectionColors
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.drawscope.DrawScope
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.layout.layout
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.IntOffset
import androidx.compose.ui.unit.dp
import io.arrufat.trapezist.R
import io.arrufat.trapezist.core.Selection
import kotlin.math.roundToInt

/** How big a selection handle looks, inside a finger's target */
private val HandleSize = 22.dp
private val HandleTarget = 48.dp

/** A point on a page, in its points, and how many points a pixel on screen is */
internal class PagePoint(val page: Int, val x: Float, val y: Float, val pointsPerPixel: Float)

/** The point of a page under [at], a point in the pages' box; null between pages */
internal fun pagePointAt(rows: Rows, list: LazyListState, zoom: ZoomState, at: Offset): PagePoint? {
    val info = list.layoutInfo
    val item = info.visibleItemsInfo.firstOrNull {
        val top = it.offset - info.viewportStartOffset
        at.y >= top && at.y < top + it.size
    } ?: return null
    val page = rows.pageAt(item.index, at.x, zoom) ?: return null
    val perPixel = 1f / rows.scale(page, zoom)
    val top = item.offset - info.viewportStartOffset
    return PagePoint(page, (at.x - rows.left(page, zoom)) * perPixel, (at.y - top) * perPixel, perPixel)
}

/** Where a page is in the pages' box: its corner, and how many pixels a point is */
internal class Placement(val left: Float, val top: Float, val scale: Float) {
    fun x(points: Float) = left + points * scale
    fun y(points: Float) = top + points * scale
    fun toPoints(at: Offset) = Offset((at.x - left) / scale, (at.y - top) / scale)
}

/** Where [page] is laid out; null when it's off screen */
internal fun placementOf(rows: Rows, list: LazyListState, zoom: ZoomState, page: Int): Placement? {
    val info = list.layoutInfo
    val item = info.visibleItemsInfo.firstOrNull { it.index == rows.rowOf(page) } ?: return null
    return Placement(rows.left(page, zoom).toFloat(), (item.offset - info.viewportStartOffset).toFloat(), rows.scale(page, zoom))
}

/** The selected lines on a page drawn [scale] pixels a point */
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
 * A handle at each end of [selection], to drag that end to another point, given in its
 * page's points to [onDrag]; and above it, unless a handle is held, what can be done with
 * the text
 */
@Composable
internal fun BoxScope.SelectionOverlay(
    selection: Selection,
    placement: Placement,
    clearTop: Dp,
    dragging: Boolean,
    onDrag: (end: Boolean, to: Offset) -> Unit,
    onDragging: (Boolean) -> Unit,
    onHighlight: (() -> Unit)?,
    onCopy: () -> Unit,
    onShare: () -> Unit,
    onSelectPage: () -> Unit,
    onSearch: () -> Unit,
) {
    val r = selection.rects
    if (r.isEmpty()) return
    val last = r.size - 4
    // The ends: where the handles hang, and the middle of the line each one moves
    val start = Offset(placement.x(r[0]), placement.y(r[3]))
    val end = Offset(placement.x(r[last + 2]), placement.y(r[last + 3]))
    val startLine = Offset(placement.x(r[0]), placement.y((r[1] + r[3]) / 2))
    val endLine = Offset(placement.x(r[last + 2]), placement.y((r[last + 1] + r[last + 3]) / 2))
    Handle(start, end = false, line = startLine, placement, onDrag, onDragging)
    Handle(end, end = true, line = endLine, placement, onDrag, onDragging)
    if (!dragging) {
        FloatingBar(placement, r, clearTop, below = HandleSize, padding = PaddingValues(horizontal = 4.dp)) {
            if (onHighlight != null) Action(R.string.highlight, onHighlight)
            Action(R.string.copy, onCopy)
            Action(R.string.share, onShare)
            Action(R.string.select_page, onSelectPage)
            Action(R.string.search, onSearch)
        }
    }
}

/** A bar of actions floating over a page beside [rects], as [floatBeside] places it */
@Composable
internal fun FloatingBar(
    placement: Placement,
    rects: FloatArray,
    clearTop: Dp,
    below: Dp = 0.dp,
    padding: PaddingValues = PaddingValues(4.dp),
    content: @Composable RowScope.() -> Unit,
) {
    Surface(
        shape = RoundedCornerShape(16.dp),
        color = MaterialTheme.colorScheme.surfaceContainerHighest,
        shadowElevation = 6.dp,
        modifier = Modifier.floatBeside(placement, rects, clearTop, below),
    ) {
        Row(Modifier.padding(padding), verticalAlignment = Alignment.CenterVertically, content = content)
    }
}

/**
 * Places what it modifies by lines on a page, [rects] as `x0, y0, x1, y1` in its points:
 * above them if there's room under [clearTop], else [below] under them; centered across,
 * within the screen's margins
 */
@Composable
internal fun Modifier.floatBeside(placement: Placement, rects: FloatArray, clearTop: Dp, below: Dp = 0.dp): Modifier {
    val density = LocalDensity.current
    val gap = with(density) { 8.dp.toPx() }
    val above = placement.y(rects.indices.step(4).minOf { rects[it + 1] }) - gap
    val under = placement.y(rects.indices.step(4).maxOf { rects[it + 3] }) + gap + with(density) { below.toPx() }
    val middle = (placement.x(rects.indices.step(4).minOf { rects[it] }) + placement.x(rects.indices.step(4).maxOf { rects[it + 2] })) / 2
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

@Composable
private fun Action(label: Int, onClick: () -> Unit) {
    TextButton(onClick = onClick, contentPadding = PaddingValues(horizontal = 10.dp)) {
        Text(stringResource(label), style = MaterialTheme.typography.labelLarge)
    }
}

/**
 * A teardrop hanging from [at], pointing up at the text: up and right for the start, up
 * and left for the end. Dragged, it moves its end of the selection, keeping the finger as
 * far from [line] as it began.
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
            .offset(corner)
            .size(HandleTarget)
            .pointerInput(end) {
                var finger = Offset.Zero
                var fromLine = Offset.Zero
                detectDragGestures(
                    onDragStart = { down ->
                        onDragging(true)
                        // Where the finger is in the pages' box, and how far from the line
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
    ) {
        val shape = if (end) {
            RoundedCornerShape(topStartPercent = 0, topEndPercent = 50, bottomEndPercent = 50, bottomStartPercent = 50)
        } else {
            RoundedCornerShape(topStartPercent = 50, topEndPercent = 0, bottomEndPercent = 50, bottomStartPercent = 50)
        }
        Box(
            Modifier
                .padding(start = with(density) { ((target - size) / 2).toDp() })
                .size(HandleSize)
                .clip(shape)
                .background(color),
        )
    }
}

private fun Modifier.offset(at: Offset) = layout { measurable, constraints ->
    val placeable = measurable.measure(constraints.copy(minWidth = 0, minHeight = 0))
    layout(placeable.width, placeable.height) { placeable.place(IntOffset(at.x.roundToInt(), at.y.roundToInt())) }
}

internal fun copyText(context: Context, label: String, text: String) {
    // Android 13 and later confirm on their own
    context.getSystemService(ClipboardManager::class.java).setPrimaryClip(ClipData.newPlainText(label, text))
}

internal fun shareText(context: Context, text: String) {
    val send = Intent(Intent.ACTION_SEND).setType("text/plain").putExtra(Intent.EXTRA_TEXT, text)
    context.startActivity(Intent.createChooser(send, null))
}
