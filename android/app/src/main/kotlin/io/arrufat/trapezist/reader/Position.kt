package io.arrufat.trapezist.reader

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
        if (anchor.offset > 0f) {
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
    return Position(rows.first(first.index), (list.firstVisibleItemScrollOffset.toFloat() / first.size).coerceIn(0f, 1f))
}

/** The first page of the row under the middle of the viewport */
internal fun centerPage(list: LazyListState, rows: Rows): Int {
    val info = list.layoutInfo
    val middle = (info.viewportStartOffset + info.viewportEndOffset) / 2
    val row = info.visibleItemsInfo.firstOrNull { it.offset <= middle && it.offset + it.size > middle }?.index
        ?: list.firstVisibleItemIndex
    return rows.first(row)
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
