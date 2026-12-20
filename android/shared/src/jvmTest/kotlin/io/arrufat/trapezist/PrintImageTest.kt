package io.arrufat.trapezist

import androidx.compose.ui.graphics.asComposeImageBitmap
import kotlin.test.Test
import kotlin.test.assertEquals
import org.jetbrains.skia.Bitmap
import org.jetbrains.skia.ColorAlphaType
import org.jetbrains.skia.ColorType
import org.jetbrains.skia.ImageInfo

class PrintImageTest {
    @Test
    fun keepsColorsAndAlpha() {
        // RGBA bytes, not premultiplied, as the core hands out pages.
        val rgba = byteArrayOf(
            0xFF.toByte(), 0x00, 0x00, 0xFF.toByte(), // opaque red
            0x00, 0x80.toByte(), 0x40, 0xFF.toByte(), // opaque green-ish
            0x10, 0x20, 0x30, 0xFF.toByte(),
            0x00, 0x00, 0xFF.toByte(), 0x80.toByte(), // half transparent blue
        )
        val bitmap = Bitmap()
        check(bitmap.installPixels(ImageInfo(2, 2, ColorType.RGBA_8888, ColorAlphaType.UNPREMUL), rgba, 2 * 4))
        val image = bitmap.asComposeImageBitmap().toBufferedImage()

        assertEquals(2, image.width)
        assertEquals(2, image.height)
        assertEquals(0xFFFF0000.toInt(), image.getRGB(0, 0))
        assertEquals(0xFF008040.toInt(), image.getRGB(1, 0))
        assertEquals(0xFF102030.toInt(), image.getRGB(0, 1))
        assertEquals(0x800000FF.toInt(), image.getRGB(1, 1))
    }
}
