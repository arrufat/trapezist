package io.arrufat.trapezist.core

import androidx.compose.ui.graphics.ImageBitmap

/** Rendered page returned by JNI (`android.graphics.Bitmap` on Android, RGBA8888 buffer on Desktop JVM). */
internal expect class NativeBitmap

internal expect fun NativeBitmap.toImageBitmap(): ImageBitmap

/** Encoded image bytes passed directly across JNI. */
class BytePicture(val bytes: ByteArray) : Picture
