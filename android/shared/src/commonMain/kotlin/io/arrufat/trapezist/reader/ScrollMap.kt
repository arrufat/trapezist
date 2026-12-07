package io.arrufat.trapezist.reader

import androidx.compose.foundation.lazy.LazyListState

/**
 * Where each row sits in the column of pages, in pixels: they are all laid out alike, as
 * wide as [rowWidth] and [spacing] apart, so their heights are known before they're laid out.
 * Maps the scroll position to a fraction of the whole and back.
 */
internal class ScrollMap(rows: Rows, rowWidth: Int, private val spacing: Int) {
    private val count = rows.rowCount

    /** Where each row starts, and past the last, where the last ends */
    private val starts = LongArray(count + 1).also { starts ->
        for (i in 0 until count) starts[i + 1] = starts[i] + rows.height(i, rowWidth) + spacing
    }

    private fun range(list: LazyListState): Long {
        val info = list.layoutInfo
        val content = starts[count] - spacing + info.beforeContentPadding + info.afterContentPadding
        return (content - info.viewportSize.height).coerceAtLeast(1)
    }

    /** How far down [list] is, 0 to 1 */
    fun fraction(list: LazyListState): Float {
        if (count == 0) return 0f
        val index = list.firstVisibleItemIndex.coerceIn(0, count - 1)
        val scrolled = starts[index] + list.firstVisibleItemScrollOffset
        return (scrolled.toFloat() / range(list)).coerceIn(0f, 1f)
    }

    /** The row and offset into it that put [list] at [fraction] of the way down */
    fun at(list: LazyListState, fraction: Float): Pair<Int, Int> {
        if (count == 0) return 0 to 0
        val target = (fraction.coerceIn(0f, 1f) * range(list)).toLong()
        var index = lastAtMost(starts, target)
        index = index.coerceIn(0, count - 1)
        return index to (target - starts[index]).toInt()
    }
}

/** The last index of [sorted] whose value is at most [target]; -1 if none */
private fun lastAtMost(sorted: LongArray, target: Long): Int {
    var low = 0
    var high = sorted.size - 1
    while (low <= high) {
        val mid = (low + high) ushr 1
        if (sorted[mid] <= target) low = mid + 1 else high = mid - 1
    }
    return high
}
