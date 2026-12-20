package io.arrufat.trapezist.reader

import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.platform.Typeface
import org.jetbrains.skia.FontMgr

internal actual fun fontFamilyFromFile(path: String): FontFamily? =
    FontMgr.default.makeFromFile(path)?.let { FontFamily(Typeface(it)) }
