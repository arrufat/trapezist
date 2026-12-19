package io.arrufat.trapezist.core

import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.asComposeImageBitmap
import org.jetbrains.skia.Bitmap
import org.jetbrains.skia.ColorAlphaType
import org.jetbrains.skia.ColorType
import org.jetbrains.skia.ImageInfo

/** Opaque RGBA8888 pixels returned by JNI on desktop JVM; constructed from jni.zig */
internal actual class NativeBitmap(val width: Int, val height: Int, val pixels: ByteArray)

internal actual fun NativeBitmap.toImageBitmap(): ImageBitmap {
    val info = ImageInfo(width, height, ColorType.RGBA_8888, ColorAlphaType.OPAQUE)
    val bitmap = Bitmap()
    check(bitmap.installPixels(info, pixels, width * 4)) { "No memory for the page" }
    bitmap.setImmutable()
    return bitmap.asComposeImageBitmap()
}
