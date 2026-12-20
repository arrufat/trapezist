package io.arrufat.trapezist.reader

import androidx.compose.ui.text.font.FontListFontFamily
import java.io.File
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNull

class FontFileTest {
    // The core's own font program, from android/shared where the tests run
    private val program = File("../../src/core/Document/glyphless.ttf").readBytes()

    @Test
    fun keepsTheFacesSkiaReads() {
        val family = fontFamilyFromPrograms(
            listOf(
                FontProgram(ByteArray(64) { it.toByte() }, bold = false, italic = false),
                FontProgram(program, bold = false, italic = false),
                FontProgram(program, bold = true, italic = false),
            ),
        )
        assertEquals(2, (family as FontListFontFamily).fonts.size)
    }

    @Test
    fun noFamilyWhenNoFaceReads() {
        assertNull(fontFamilyFromPrograms(listOf(FontProgram(ByteArray(64), bold = false, italic = false))))
    }
}
