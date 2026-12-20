package io.arrufat.trapezist.reader

import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontStyle
import androidx.compose.ui.text.font.FontWeight

/** The font in the file at [path] to show text in, null where it can't be read (and on the web) */
internal expect fun fontFamilyFromFile(path: String): FontFamily?

/** A face's TrueType or OpenType program, as a document embeds it or the core rebuilds it from Type 1 or CFF */
internal class FontProgram(val bytes: ByteArray, val bold: Boolean, val italic: Boolean) {
    val weight get() = if (bold) FontWeight.Bold else FontWeight.Normal
    val style get() = if (italic) FontStyle.Italic else FontStyle.Normal

    /** The same for the same program, whatever document it comes from */
    val identity get() = "tpz-document-font-${bytes.size}-${bytes.contentHashCode()}"
}

/** A family of [faces] to show text in, those that can't be read left out; null if none can */
internal expect fun fontFamilyFromPrograms(faces: List<FontProgram>): FontFamily?
