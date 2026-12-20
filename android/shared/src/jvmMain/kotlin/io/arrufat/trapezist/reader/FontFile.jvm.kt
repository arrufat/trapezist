package io.arrufat.trapezist.reader

import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.platform.Font
import androidx.compose.ui.text.platform.Typeface
import org.jetbrains.skia.Data
import org.jetbrains.skia.FontMgr

internal actual fun fontFamilyFromFile(path: String): FontFamily? =
    FontMgr.default.makeFromFile(path)?.let { FontFamily(Typeface(it)) }

internal actual fun fontFamilyFromPrograms(faces: List<FontProgram>): FontFamily? =
    faces.filter { FontMgr.default.makeFromData(Data.makeFromBytes(it.bytes)) != null }
        .distinctBy { it.weight to it.style }
        .map { Font(it.identity, it.bytes, it.weight, it.style) }
        .takeIf { it.isNotEmpty() }
        ?.let { FontFamily(it) }
