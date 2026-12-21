@file:OptIn(ExperimentalWasmJsInterop::class)

package io.arrufat.trapezist.web

import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.asComposeImageBitmap
import kotlin.js.Promise
import kotlinx.coroutines.await
import org.jetbrains.skia.Bitmap
import org.jetbrains.skia.ColorAlphaType
import org.jetbrains.skia.ColorType
import org.jetbrains.skia.ImageInfo

/** Skiko Emscripten module promise (`HEAPU8` exposes Skia linear memory for zero-intermediate pixel copies). */
@JsModule("./skiko.mjs")
private external val awaitSkiko: Promise<JsAny>

private var skiko: JsAny? = null

internal suspend fun loadSkiko() {
    if (skiko == null) skiko = awaitSkiko.await()
}

/** Copies opaque RGBA8888 [pixels] (`Uint8Array`, `width * 4` stride) directly into Skia linear memory. */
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
