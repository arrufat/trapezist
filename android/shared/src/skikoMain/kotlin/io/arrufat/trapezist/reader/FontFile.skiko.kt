package io.arrufat.trapezist.reader

import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.platform.Font
import org.jetbrains.skia.Data
import org.jetbrains.skia.FontMgr
import org.jetbrains.skia.impl.use

internal actual fun fontFamilyFromPrograms(faces: List<FontProgram>): FontFamily? =
    faces.filter(::readable)
        .distinctBy { it.weight to it.style }
        .map { Font(it.identity, it.bytes, it.weight, it.style) }
        .takeIf { it.isNotEmpty() }
        ?.let { FontFamily(it) }

/** Whether Skia reads [face]'s program, the typeface it reads closed: Compose reads it again to draw */
private fun readable(face: FontProgram): Boolean =
    Data.makeFromBytes(face.bytes).use { data -> FontMgr.default.makeFromData(data)?.use { true } ?: false }
