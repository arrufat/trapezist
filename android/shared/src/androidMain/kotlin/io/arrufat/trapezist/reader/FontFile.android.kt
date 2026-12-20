package io.arrufat.trapezist.reader

import android.graphics.fonts.Font
import android.graphics.fonts.FontStyle
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.Typeface
import java.nio.ByteBuffer
import android.graphics.Typeface as AndroidTypeface
import android.graphics.fonts.FontFamily as AndroidFontFamily

internal actual fun fontFamilyFromFile(path: String): FontFamily? = try {
    FontFamily(Typeface(AndroidTypeface.createFromFile(path)))
} catch (_: RuntimeException) {
    null
}

internal actual fun fontFamilyFromPrograms(faces: List<FontProgram>): FontFamily? {
    val fonts = faces.distinctBy { it.bold to it.italic }.mapNotNull { p ->
        try {
            val buffer = ByteBuffer.allocateDirect(p.bytes.size).put(p.bytes)
            buffer.flip()
            Font.Builder(buffer)
                .setWeight(if (p.bold) FontStyle.FONT_WEIGHT_BOLD else FontStyle.FONT_WEIGHT_NORMAL)
                .setSlant(if (p.italic) FontStyle.FONT_SLANT_ITALIC else FontStyle.FONT_SLANT_UPRIGHT)
                .build()
        } catch (_: Exception) {
            null
        }
    }
    if (fonts.isEmpty()) return null
    return try {
        val family = AndroidFontFamily.Builder(fonts.first())
        for (font in fonts.drop(1)) family.addFont(font)
        FontFamily(Typeface(AndroidTypeface.CustomFallbackBuilder(family.build()).build()))
    } catch (_: Exception) {
        null
    }
}
