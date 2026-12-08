package io.arrufat.trapezist.reader

import io.arrufat.trapezist.core.Size
import kotlin.math.roundToInt

/** Space between the two pages of a spread, from the row's width */
private const val Gap = 0.012f

/**
 * Pages in rows, one each, or two in [dual] rows with the first alone if [coverAlone]; the first
 * of two on the right if [rightToLeft]. Each row is a list item. In dual rows every page is scaled
 * alike, so a lone page keeps its column, as the desktop app lays them out.
 */
internal class Rows(
    /** As the pages are, unturned */
    private val pageSizes: List<Size>,
    dual: Boolean,
    coverAlone: Boolean,
    rightToLeft: Boolean = false,
    /** Every page turned clockwise by as much, a multiple of 90 */
    val rotation: Int = 0,
) {
    /** As the pages show, turned */
    private val sizes = if (rotation % 180 == 0) pageSizes else pageSizes.map { it.turned(rotation) }
    private val count = sizes.size

    /** As [page] is, unturned */
    fun pageSize(page: Int): Size = pageSizes[page]

    /** Where ([x], [y]) on [page] shows, in its turned points */
    fun turn(page: Int, x: Float, y: Float) = turnPoint(x, y, pageSizes[page], rotation)

    /** Where a rectangle on [page] shows, in its turned points */
    fun turn(page: Int, x0: Float, y0: Float, x1: Float, y1: Float) = turnRect(x0, y0, x1, y1, pageSizes[page], rotation)

    /** The first page of each row, and past the last, the page count */
    private val firsts: IntArray

    private val rowOfPage = IntArray(count)

    /** Each page's width and left edge, from the row's width */
    private val share = FloatArray(count) { 1f }
    private val start = FloatArray(count)

    val isDual = dual && count >= 2

    init {
        val list = ArrayList<Int>()
        var page = 0
        while (page < count) {
            list += page
            page += if (!isDual || (coverAlone && page == 0)) 1 else 2
        }
        list += count
        firsts = list.toIntArray()
        for (row in 0 until rowCount) for (p in pages(row)) rowOfPage[p] = row
        if (isDual) {
            val widest = sizes.maxOf { it.width }
            val column = (1f - Gap) / 2
            for (p in 0 until count) share[p] = column * sizes[p].width / widest
            for (row in 0 until rowCount) {
                val pages = pages(row)
                val a = pages.first
                if (pages.last > a) {
                    val b = a + 1
                    val (left, right) = if (rightToLeft) b to a else a to b
                    start[left] = (1f - share[left] - Gap - share[right]) / 2
                    start[right] = start[left] + share[left] + Gap
                } else if ((a == 0 && coverAlone) != rightToLeft) {
                    // A cover is a right-hand page, a lone last one a left-hand one; the other way
                    // around right to left
                    start[a] = 0.5f + Gap / 2
                } else {
                    start[a] = 0.5f - Gap / 2 - share[a]
                }
            }
        }
    }

    val rowCount: Int get() = firsts.size - 1

    fun rowOf(page: Int): Int = if (count == 0) 0 else rowOfPage[page.coerceIn(0, count - 1)]

    fun first(row: Int): Int = firsts[row.coerceIn(0, maxOf(rowCount - 1, 0))]

    fun pages(row: Int): IntRange = firsts[row] until firsts[row + 1]

    /** In pixels, in a row [rowWidth] wide */
    fun widthIn(page: Int, rowWidth: Int): Int = (rowWidth * share[page]).roundToInt()

    fun width(page: Int, zoom: ZoomState): Int = (widthIn(page, zoom.fitWidth) * zoom.zoom).roundToInt()

    /** From the pages' left edge */
    fun left(page: Int, zoom: ZoomState): Int = zoom.pageLeft + offset(page, zoom)

    /** From its row's left edge */
    fun offset(page: Int, zoom: ZoomState): Int = (zoom.pageWidth * start[page]).roundToInt()

    /** Pixels per point of [page], as drawn now */
    fun scale(page: Int, zoom: ZoomState): Float = width(page, zoom) / sizes[page].width

    /** The tallest row's height for its width */
    val tallest: Float = if (count == 0) 1f else (0 until rowCount).maxOf { height(it, Unit) / Unit.toFloat() }

    /** From the top of its item: 0 scrolled, else wherever the screen it has shows it */
    fun top(row: Int, zoom: ZoomState): Int = if (zoom.paged) zoom.topOf(height(row, zoom.fitWidth)) else 0

    /** Its tallest page's height in a row [rowWidth] wide */
    fun height(row: Int, rowWidth: Int): Int = pages(row).maxOf { (widthIn(it, rowWidth) * sizes[it].height / sizes[it].width).toInt() }

    /** The page under [x], from the pages' left edge; null beside them */
    fun pageAt(row: Int, x: Float, zoom: ZoomState): Int? = pages(row).firstOrNull {
        val left = left(it, zoom)
        x >= left && x < left + width(it, zoom)
    }

    companion object {
        /** A row width to measure shapes at */
        private const val Unit = 10_000

        fun mostlyPortrait(sizes: List<Size>): Boolean = sizes.count { it.height > it.width } * 2 > sizes.size
    }
}
