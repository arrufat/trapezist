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

/** The document needs a password, or the one given was wrong. Thrown from JNI. */
@Keep
class PasswordException(message: String) : IOException(message)
