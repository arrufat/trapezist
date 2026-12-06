package io.arrufat.trapezist.reader

import android.util.SizeF
import androidx.compose.foundation.lazy.LazyListState

/**
 * Where each page sits in the column of pages, in pixels: they are all laid out alike, as
 * wide as [pageWidth] and [spacing] apart, so their heights are known before they're laid out.
 * Maps the scroll position to a fraction of the whole and back.
 */
internal class ScrollMap(sizes: List<SizeF>, pageWidth: Int, private val spacing: Int) {
    /** Where each page starts, and past the last, where the last ends */
    private val starts = LongArray(sizes.size + 1).also { starts ->
        for ((i, size) in sizes.withIndex()) {
            starts[i + 1] = starts[i] + (pageWidth * size.height / size.width).toLong() + spacing
        }
    }

    private val count = sizes.size

    /** How far [list] can scroll, given its viewport and padding */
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

    /** The page and offset into it that put [list] at [fraction] of the way down */
    fun at(list: LazyListState, fraction: Float): Pair<Int, Int> {
        if (count == 0) return 0 to 0
        val target = (fraction.coerceIn(0f, 1f) * range(list)).toLong()
        var index = starts.binarySearch(target).let { if (it >= 0) it else -it - 2 }
        index = index.coerceIn(0, count - 1)
        return index to (target - starts[index]).toInt()
    }
}
