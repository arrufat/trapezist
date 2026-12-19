package io.arrufat.trapezist.core

import android.graphics.Bitmap
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.asImageBitmap

internal actual typealias NativeBitmap = Bitmap

internal actual fun NativeBitmap.toImageBitmap(): ImageBitmap = asImageBitmap()
