package io.arrufat.trapezist.reader

import io.arrufat.trapezist.core.Size
import kotlin.math.roundToInt

/** Space between the two pages of a spread, from the row's width */
private const val Gap = 0.012f

/**
 * Pages in rows, one each, or two in [dual] rows with the first alone if [coverAlone]. Each row is
 * a list item. In dual rows every page is scaled alike, so a lone page keeps its column, as the
 * desktop app lays them out.
 */
internal class Rows(private val sizes: List<Size>, dual: Boolean, coverAlone: Boolean) {
    private val count = sizes.size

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
                    start[a] = (1f - share[a] - Gap - share[b]) / 2
                    start[b] = start[a] + share[a] + Gap
                } else if (a == 0 && coverAlone) {
                    // A cover is a right-hand page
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

    /** Its tallest page's height in a row [rowWidth] wide */
    fun height(row: Int, rowWidth: Int): Int = pages(row).maxOf { (widthIn(it, rowWidth) * sizes[it].height / sizes[it].width).toInt() }

    /** The page under [x], from the pages' left edge; null beside them */
    fun pageAt(row: Int, x: Float, zoom: ZoomState): Int? = pages(row).firstOrNull {
        val left = left(it, zoom)
        x >= left && x < left + width(it, zoom)
    }

    companion object {
        fun mostlyPortrait(sizes: List<Size>): Boolean = sizes.count { it.height > it.width } * 2 > sizes.size
    }
}
