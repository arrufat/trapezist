package io.arrufat.trapezist.reader

import androidx.compose.ui.text.font.FontFamily

/** The font in the file at [path] to show text in, null where it can't be read (and on the web) */
internal expect fun fontFamilyFromFile(path: String): FontFamily?
