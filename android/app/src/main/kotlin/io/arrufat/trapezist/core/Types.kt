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

/** The document needs a password, or the one given was wrong. Thrown from JNI. */
@Keep
class PasswordException(message: String) : IOException(message)
