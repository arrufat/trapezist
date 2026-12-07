@file:OptIn(ExperimentalWasmJsInterop::class)

package io.arrufat.trapezist.web

import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.asComposeImageBitmap
import kotlinx.coroutines.await
import org.jetbrains.skia.Bitmap
import org.jetbrains.skia.ColorAlphaType
import org.jetbrains.skia.ColorType
import org.jetbrains.skia.ImageInfo

// Pixels from the worker into Skia without passing through Kotlin: one copy, from the
// worker's buffer into the bitmap's memory inside Skia's wasm module. Through a Kotlin
// ByteArray, a page took some 65 ms of the main thread; this way, under 2.

private var skiko: JsAny? = null

internal suspend fun loadSkiko() {
    if (skiko == null) skiko = awaitSkiko.await()
}

/** [pixels], a JS Uint8Array of opaque RGBA, [width] * 4 bytes a row, as a Compose image */
internal fun imageOf(width: Int, height: Int, pixels: JsAny): ImageBitmap {
    val bitmap = Bitmap()
    check(bitmap.allocPixels(ImageInfo(width, height, ColorType.RGBA_8888, ColorAlphaType.OPAQUE))) { "No memory for the page" }
    copyInto(checkNotNull(skiko) { "Skia isn't loaded" }, pixels, checkNotNull(bitmap.peekPixels()).addr)
    bitmap.notifyPixelsChanged()
    bitmap.setImmutable()
    return bitmap.asComposeImageBitmap()
}

private fun copyInto(skiko: JsAny, pixels: JsAny, address: Int) {
    js("skiko.HEAPU8.set(pixels, address)")
}
