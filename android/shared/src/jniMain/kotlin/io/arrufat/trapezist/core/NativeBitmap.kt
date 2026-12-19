package io.arrufat.trapezist.core

import androidx.compose.ui.graphics.ImageBitmap

/** A rendered page as JNI returns it: an Android Bitmap on Android, raw RGBA bytes on desktop JVM */
internal expect class NativeBitmap

internal expect fun NativeBitmap.toImageBitmap(): ImageBitmap
