package io.arrufat.trapezist.core

import androidx.annotation.Keep
import java.io.IOException

/** The document needs a password, or the one given was wrong. Thrown from JNI. */
@Keep
class PasswordException(message: String) : IOException(message)
