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
// worker's buffer into the bitmap's memory inside Skia's wasm module

private var skiko: JsAny? = null

suspend fun loadSkiko() {
    if (skiko == null) skiko = awaitSkiko.await()
}

/** The page as a Compose image, and how long the copy into Skia took */
fun Rendered.toImageBitmap(): Pair<ImageBitmap, Double> {
    val bitmap = Bitmap()
    check(bitmap.allocPixels(ImageInfo(width, height, ColorType.RGBA_8888, ColorAlphaType.OPAQUE))) { "No memory for the page" }
    val address = checkNotNull(bitmap.peekPixels()).addr
    val t = now()
    copyInto(checkNotNull(skiko), pixels, address)
    val copyMs = now() - t
    bitmap.notifyPixelsChanged()
    bitmap.setImmutable()
    return bitmap.asComposeImageBitmap() to copyMs
}

private fun copyInto(skiko: JsAny, pixels: JsAny, address: Int) {
    js("skiko.HEAPU8.set(pixels, address)")
}
