package io.arrufat.trapezist.reader

import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.platform.Font
import org.jetbrains.skia.Data
import org.jetbrains.skia.FontMgr

/** The web has no installed fonts to read */
internal actual fun fontFamilyFromFile(path: String): FontFamily? = null

internal actual fun fontFamilyFromPrograms(faces: List<FontProgram>): FontFamily? =
    faces.filter { FontMgr.default.makeFromData(Data.makeFromBytes(it.bytes)) != null }
        .distinctBy { it.weight to it.style }
        .map { Font(it.identity, it.bytes, it.weight, it.style) }
        .takeIf { it.isNotEmpty() }
        ?.let { FontFamily(it) }
