package io.arrufat.trapezist.reader

import androidx.compose.foundation.gestures.Orientation
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.foundation.lazy.grid.LazyGridState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.saveable.listSaver
import androidx.compose.runtime.snapshotFlow
import io.arrufat.trapezist.data.Position
import kotlin.math.roundToInt
import kotlinx.coroutines.FlowPreview
import kotlinx.coroutines.flow.debounce
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.filterNotNull
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.onEach

/**
 * Scrolls [list] to [anchor] at first and whenever [rows] change; then follows reading with
 * [onAnchor], and reports it with [onMoved] as it settles and when leaving
 */
@OptIn(FlowPreview::class)
@Composable
internal fun Remembering(list: LazyListState, rows: Rows, anchor: () -> Position, onAnchor: (Position) -> Unit, onMoved: (Position) -> Unit) {
    val report by rememberUpdatedState(onMoved)
    val currentRows by rememberUpdatedState(rows)
    LaunchedEffect(rows) {
        // Read here, not in composition, so tracking it doesn't recompose the reader every frame
        val anchor = anchor()
        val row = rows.rowOf(anchor.page)
        if (list.firstVisibleItemIndex != row) list.scrollToItem(row)
        if (anchor.offset > 0f && list.layoutInfo.orientation == Orientation.Vertical) {
            val item = snapshotFlow { list.layoutInfo.visibleItemsInfo.firstOrNull { it.index == row } }.filterNotNull().first()
            list.scrollToItem(row, (item.size * anchor.offset).roundToInt())
        }
        snapshotFlow { positionOf(list, rows) }.filterNotNull().distinctUntilChanged().onEach(onAnchor).debounce(500).collect { report(it) }
    }
    DisposableEffect(list) {
        onDispose { positionOf(list, currentRows)?.let(report) }
    }
}

internal val PositionSaver = listSaver<Position, Float>(
    save = { listOf(it.page.toFloat(), it.offset) },
    restore = { Position(it[0].toInt(), it[1]) },
)

/**
 * The first page of the row at the top of [list] and how far down it the top is; null before layout
 */
internal fun positionOf(list: LazyListState, rows: Rows): Position? {
    val first = list.layoutInfo.visibleItemsInfo.firstOrNull { it.index == list.firstVisibleItemIndex } ?: return null
    if (first.size <= 0) return null
    // Paged, a row is wholly in view or being swiped away
    if (list.layoutInfo.orientation == Orientation.Horizontal) return Position(rows.first(centerRow(list)))
    return Position(rows.first(first.index), (list.firstVisibleItemScrollOffset.toFloat() / first.size).coerceIn(0f, 1f))
}

/** The first page of the row under the middle of the viewport */
internal fun centerPage(list: LazyListState, rows: Rows): Int = rows.first(centerRow(list))

/** The row under the middle of the viewport */
internal fun centerRow(list: LazyListState): Int {
    val info = list.layoutInfo
    val middle = (info.viewportStartOffset + info.viewportEndOffset) / 2
    return info.visibleItemsInfo.firstOrNull { it.offset <= middle && it.offset + it.size > middle }?.index
        ?: list.firstVisibleItemIndex
}

internal fun List<String?>?.pageLabel(page: Int): String = this?.getOrNull(page) ?: (page + 1).toString()

internal suspend fun LazyListState.scrollToUpperThird(index: Int) {
    val height = snapshotFlow { layoutInfo.viewportSize.height }.first { it > 0 }
    scrollToItem(index, -height / 3)
}

internal suspend fun LazyGridState.scrollToUpperThird(index: Int) {
    val height = snapshotFlow { layoutInfo.viewportSize.height }.first { it > 0 }
    scrollToItem(index, -height / 3)
}

/** Paged, shows [row]'s screen, from its top */
internal suspend fun turnTo(list: LazyListState, zoom: ZoomState, row: Int) {
    if (centerRow(list) == row && list.firstVisibleItemScrollOffset == 0) return
    zoom.toTop()
    list.scrollToItem(row)
}

/**
 * Paged, pans [page]'s row, when zoomed, so [x0] to [x1] and [y], in points, are a third of the way
 * down the screen
 */
internal fun panTo(zoom: ZoomState, rows: Rows, page: Int, x0: Float, x1: Float, y: Float) {
    val scale = rows.scale(page, zoom)
    val left = rows.left(page, zoom)
    // As the page shows, turned
    val shown = rows.turn(page, x0, y, x1, y)
    val a = shown.left * scale + left
    val b = shown.right * scale + left
    if (a < 0 || b > zoom.viewport) zoom.panBy(zoom.viewport / 2f - (a + b) / 2f)
    val row = rows.rowOf(page)
    val height = rows.height(row, zoom.fitWidth)
    if (zoom.canPanDown(height)) {
        val at = rows.top(row, zoom) + shown.top * scale
        zoom.panDownBy(zoom.areaTop + zoom.area / 3f - at, height)
    }
}
