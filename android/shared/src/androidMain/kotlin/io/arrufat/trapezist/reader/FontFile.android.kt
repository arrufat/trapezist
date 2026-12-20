package io.arrufat.trapezist.reader

import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.Typeface

internal actual fun fontFamilyFromFile(path: String): FontFamily? = try {
    FontFamily(Typeface(android.graphics.Typeface.createFromFile(path)))
} catch (_: RuntimeException) {
    null
}
