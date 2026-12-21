package io.arrufat.trapezist.reader

import androidx.compose.animation.core.Spring
import androidx.compose.animation.core.animate
import androidx.compose.animation.core.spring
import androidx.compose.foundation.gestures.animateScrollBy
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.runtime.MutableState
import androidx.compose.runtime.Stable
import androidx.compose.runtime.State
import androidx.compose.runtime.derivedStateOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.setValue
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.hapticfeedback.HapticFeedback
import androidx.compose.ui.hapticfeedback.HapticFeedbackType
import io.arrufat.trapezist.core.Document
import io.arrufat.trapezist.core.OutlineItem
import io.arrufat.trapezist.core.SearchMatch
import io.arrufat.trapezist.core.Size
import io.arrufat.trapezist.data.Position
import kotlin.math.roundToInt
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.launch

/** Step distance for line/horizontal keyboard scrolling, in dp. */
private const val LineStep = 64f

/** First index in `0..size` where [predicate] is false, assuming [predicate] is monotonic `true..false`. */
internal inline fun upperBound(size: Int, predicate: (Int) -> Boolean): Int {
    var lo = 0
    var hi = size
    while (lo < hi) {
        val mid = (lo + hi) ushr 1
        if (predicate(mid)) lo = mid + 1 else hi = mid
    }
    return lo
}

/** Reactive layout and viewport metrics provided to [ReaderNavigation]. */
@Stable
internal class ViewportMetrics(
    val rows: Rows,
    val fitsPage: Boolean,
    val paged: Boolean,
    val rightToLeft: Boolean,
    val density: Float,
    val clearTop: Int,
    val clearBottom: Int,
    val haptics: HapticFeedback,
)

/**
 * Owns page scrolling, paged turning, zoom animations, jump history, current page, and active
 * chapter tracking for an open [Document].
 */
@Stable
internal class ReaderNavigation(
    private val document: Document,
    private val scope: CoroutineScope,
    val list: LazyListState,
    val zoom: ZoomState,
    val history: History,
    val forwardHistory: History,
    anchorState: MutableState<Position>,
    private val metricsState: State<ViewportMetrics>,
    private val outlineState: State<List<OutlineItem>?>,
) {
    init {
        zoom.pagedSource = { metricsState.value.paged }
    }

    /** Saved reading position preserved across row layout changes. */
    var anchor by anchorState

    val metrics: ViewportMetrics get() = metricsState.value
    val rows: Rows get() = metrics.rows
    val fitsPage: Boolean get() = metrics.fitsPage
    val paged: Boolean get() = metrics.paged
    val rightToLeft: Boolean get() = metrics.rightToLeft
    val density: Float get() = metrics.density
    val clearTop: Int get() = metrics.clearTop
    val clearBottom: Int get() = metrics.clearBottom
    val haptics: HapticFeedback get() = metrics.haptics

    val currentPage: State<Int> = derivedStateOf { centerPage(list, rows) }

    private val sortedOutline by derivedStateOf { outlineState.value?.sortedWith(compareBy({ it.page }, { it.y })) }

    /** Last outline heading reached at or above the active reading line. */
    val chapter: State<String?> = derivedStateOf {
        val marks = sortedOutline
        if (marks.isNullOrEmpty()) return@derivedStateOf null
        val page: Int
        val y: Float
        if (paged) {
            page = rows.pages(centerRow(list).coerceIn(0, maxOf(rows.rowCount - 1, 0))).last
            y = Float.MAX_VALUE
        } else {
            val info = list.layoutInfo
            val line = info.viewportSize.height / 3f
            val item = info.visibleItemsInfo.firstOrNull {
                val start = info.startOf(it)
                line >= start && line < start + it.size
            }
            page = item?.let { rows.pages(it.index).last } ?: currentPage.value
            y = placementOf(rows, list, zoom, page)?.toPoints(Offset(0f, line))?.y ?: 0f
        }
        val next = upperBound(marks.size) {
            val m = marks[it]
            m.page < page || (m.page == page && m.y <= y)
        }
        marks.getOrNull(next - 1)?.title?.takeIf { it.isNotBlank() }
    }

    val canGoForward: Boolean get() = forwardHistory.isNotEmpty()

    /** Records the current position on [history], clears [forwardHistory], and jumps to ([target], [y]). */
    val jump: Jump = { target, y ->
        positionOf(list, rows)?.let {
            history += it
            if (history.size > HistoryDepth) history.removeAt(0)
        }
        forwardHistory.clear()
        scope.launch {
            if (paged) {
                turnTo(list, zoom, rows.rowOf(target))
                val size = document.pageSizes[target]
                panTo(zoom, rows, target, 0f, size.width, y)
            } else {
                list.scrollToItem(rows.rowOf(target), (rows.turn(target, 0f, y).y * rows.scale(target, zoom)).roundToInt())
            }
        }
    }

    fun back() {
        val to = history.removeLastOrNull() ?: return
        positionOf(list, rows)?.let {
            forwardHistory += it
            if (forwardHistory.size > HistoryDepth) forwardHistory.removeAt(0)
        }
        scrollToPosition(to)
    }

    fun forward() {
        val to = forwardHistory.removeLastOrNull() ?: return
        positionOf(list, rows)?.let {
            history += it
            if (history.size > HistoryDepth) history.removeAt(0)
        }
        scrollToPosition(to)
    }

    fun clearHistory() {
        history.clear()
        forwardHistory.clear()
    }

    private fun scrollToPosition(to: Position) {
        scope.launch {
            val row = rows.rowOf(to.page)
            if (paged) {
                turnTo(list, zoom, row)
            } else {
                list.scrollToItem(row, (to.offset * rows.height(row, zoom.pageWidth)).roundToInt())
            }
        }
    }

    fun showMatch(match: SearchMatch) {
        scope.launch { reveal(list, zoom, rows, match, clearTop, clearBottom) }
    }

    /** Turns the page when [at] lies in the outer thirds of a paged viewport; returns `true` if handled. */
    fun turnAt(at: Offset): Boolean {
        if (!paged) return false
        val width = list.layoutInfo.viewportSize.width
        val forward = when {
            at.x < width / 3f -> rightToLeft
            at.x > width * 2 / 3f -> !rightToLeft
            else -> return false
        }
        turn(if (forward) 1 else -1)
        return true
    }

    private var zooming: Job? = null

    /** Animates zoom by [factor] anchored at [at], defaulting to the unobstructed viewport center. */
    fun zoomStep(factor: Float, at: Offset? = null) {
        val size = list.layoutInfo.viewportSize
        val center = at ?: Offset(size.width / 2f, (clearTop + size.height - clearBottom) / 2f)
        zooming?.cancel()
        zooming = scope.launch {
            try {
                var done = 1f
                animate(1f, factor, animationSpec = spring(dampingRatio = 0.9f, stiffness = Spring.StiffnessMediumLow)) { value, _ ->
                    zoom.zoomBy(value / done, center, center, list, rows)
                    done = value
                }
            } finally {
                zoom.settle()
            }
        }
    }

    /** Advances by [by] rows in paged mode with boundary rejection haptics. */
    fun turn(by: Int) {
        val from = centerRow(list)
        val row = (from + by).coerceIn(0, rows.rowCount - 1)
        if (row == from) {
            haptics.performHapticFeedback(HapticFeedbackType.Reject)
            return
        }
        scope.launch {
            zoom.toTop()
            list.animateScrollToItem(row)
        }
    }

    /** Scrolls vertically by [screens] viewport heights, or turns one page when paged. */
    fun screen(screens: Float) {
        if (paged) {
            turn(if (screens > 0) 1 else -1)
            return
        }
        val height = list.layoutInfo.viewportSize.height - clearTop - clearBottom
        scope.launch { list.animateScrollBy(screens * height * 0.9f) }
    }

    /** Scrolls vertically by [by] line steps, or turns one page when paged. */
    fun line(by: Float) {
        if (paged) {
            turn(if (by > 0) 1 else -1)
            return
        }
        scope.launch { list.animateScrollBy(by * LineStep * density) }
    }

    /** Pans horizontally by [by] line steps, or turns one page when paged and unzoomed. */
    fun across(by: Float) {
        if (paged && !zoom.canPan) {
            turn(if ((by > 0) != rightToLeft) 1 else -1)
            return
        }
        zoom.panBy(-by * LineStep * density)
    }

    fun toRow(row: Int) {
        scope.launch { turnTo(list, zoom, row.coerceAtLeast(0)) }
    }

    /** Page coordinates under the viewport center, or `null` if between pages. */
    fun viewportCenter(): PagePoint? {
        val viewport = list.layoutInfo.viewportSize
        return pagePointAt(rows, list, zoom, Offset(viewport.width / 2f, viewport.height / 2f))
    }

    /**
     * Returns `(page, pageSize, [x, y, width, height])` for a box computed by [sized] centered in
     * the viewport and clamped within the page bounds.
     */
    fun boxInView(sized: (Size) -> Size): Triple<Int, Size, FloatArray> {
        val center = viewportCenter()
        val on = center?.page ?: currentPage.value
        val size = document.pageSizes[on]
        val box = sized(size)
        val x = ((center?.x ?: (size.width / 2)) - box.width / 2).coerceIn(0f, size.width - box.width)
        val y = ((center?.y ?: (size.height / 2)) - box.height / 2).coerceIn(0f, size.height - box.height)
        return Triple(on, size, floatArrayOf(x, y, box.width, box.height))
    }
}
