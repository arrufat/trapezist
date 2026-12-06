package io.arrufat.trapezist.core

import androidx.annotation.Keep
import java.io.IOException

/**
 * An entry in the table of contents, which lists them depth first: an entry's children
 * follow it, one deeper. [page] is -1 for one that goes nowhere; [y] is in points from the
 * page's top. Made by JNI.
 */
@Keep
class OutlineItem(val title: String, val page: Int, val y: Float, val depth: Int)

/**
 * A link on a page, its rectangle in the page's points as displayed: to [page], [y] points
 * down it, or to [uri] when [page] is -1. Made by JNI.
 */
@Keep
class Link(val x0: Float, val y0: Float, val x1: Float, val y1: Float, val page: Int, val y: Float, val uri: String?) {
    /** With [slop] points to spare all round, for fingers */
    fun contains(x: Float, y: Float, slop: Float = 0f): Boolean = x in x0 - slop..x1 + slop && y in y0 - slop..y1 + slop
}

/**
 * Where a search matched on [page]: a rectangle per line it spans, as `x0, y0, x1, y1` in the
 * page's points as displayed, and the lines' text as [context], the match being [length]
 * characters from [start]. Made by JNI.
 */
@Keep
class SearchMatch(val page: Int, val rects: FloatArray, val context: String?, val start: Int, val length: Int) {
    /** The top of its first line, in points */
    val top: Float get() = rects[1]

    /** The bottom of its last line, in points */
    val bottom: Float get() = rects[rects.size - 1]
}

/**
 * Text selected on [page], in reading order from (ax, ay) to (bx, by) in its points, with a
 * rectangle per line of it in [rects] as `x0, y0, x1, y1`
 */
class Selection(val page: Int, val ax: Float, val ay: Float, val bx: Float, val by: Float, val rects: FloatArray) {
    val isEmpty: Boolean get() = rects.isEmpty()
}

/** How a search matches; accents are ignored by default, being a chore to type on a phone */
data class SearchOptions(val matchCase: Boolean = false, val wholeWords: Boolean = false, val ignoreAccents: Boolean = true) {
    /** As `TPZ_SEARCH_*` */
    val flags: Int get() = (if (matchCase) 1 else 0) or (if (wholeWords) 2 else 0) or (if (ignoreAccents) 4 else 0)
}

/** The document needs a password, or the one given was wrong. Thrown from JNI. */
@Keep
class PasswordException(message: String) : IOException(message)
