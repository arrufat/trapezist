package io.arrufat.trapezist

import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.material3.ColorScheme
import androidx.compose.material3.darkColorScheme
import androidx.compose.material3.lightColorScheme
import androidx.compose.runtime.Composable
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.ui.window.DialogProperties
import io.arrufat.trapezist.core.BytePicture
import io.arrufat.trapezist.core.Document
import io.arrufat.trapezist.core.Picture
import java.awt.FileDialog
import java.awt.Frame
import java.io.File
import kotlin.math.roundToInt
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import org.jetbrains.skia.EncodedImageFormat
import org.jetbrains.skia.Image
import org.jetbrains.skia.Paint
import org.jetbrains.skia.Rect
import org.jetbrains.skia.SamplingMode
import org.jetbrains.skia.Surface

@Composable
actual fun platformColorScheme(dark: Boolean): ColorScheme = if (dark) darkColorScheme() else lightColorScheme()

private val DocumentExtensions = setOf("pdf", "epub", "cbz", "fb2", "mobi", "xps", "oxps")

private val ImageExtensions = setOf("png", "jpg", "jpeg", "webp", "gif", "bmp")

/** Pictures this many pixels across at most: a page shows no more */
private const val MaxPicture = 2400

@Composable
actual fun rememberOpenDocument(onPick: (Place) -> Unit): () -> Unit {
    val scope = rememberCoroutineScope()
    val current = rememberUpdatedState(onPick)
    return remember {
        {
            scope.launch {
                val picked = pickFile("Open document", FileDialog.LOAD, extensions = DocumentExtensions)
                if (picked != null) current.value(Place(picked.absolutePath))
            }
        }
    }
}

@Composable
actual fun rememberSaveCopy(onPick: (Place?) -> Unit): (name: String) -> Unit {
    val scope = rememberCoroutineScope()
    val current = rememberUpdatedState(onPick)
    return remember {
        { name ->
            scope.launch {
                val picked = pickFile("Save copy", FileDialog.SAVE, suggestedName = name)
                current.value(picked?.let { Place(it.absolutePath) })
            }
        }
    }
}

@Composable
actual fun rememberPickImage(onPick: (Picture?) -> Unit): () -> Unit {
    val scope = rememberCoroutineScope()
    val current = rememberUpdatedState(onPick)
    return remember {
        {
            scope.launch {
                val picked = pickFile("Choose image", FileDialog.LOAD, extensions = ImageExtensions) ?: return@launch
                val picture = withContext(Dispatchers.IO) { pictureBytes(picked)?.let(::BytePicture) }
                current.value(picture)
            }
        }
    }
}

private suspend fun pickFile(
    title: String,
    mode: Int,
    suggestedName: String? = null,
    extensions: Set<String>? = null,
): File? = withContext(Dispatchers.Main) {
    val dialog = FileDialog(null as Frame?, title, mode)
    if (suggestedName != null) dialog.file = suggestedName
    if (extensions != null) {
        dialog.setFilenameFilter { _, name -> name.substringAfterLast('.', "").lowercase() in extensions }
    }
    dialog.isVisible = true
    val dir = dialog.directory
    val file = dialog.file
    if (dir != null && file != null) File(dir, file) else null
}

/**
 * The picture in [file] as PNG if it has transparency, else JPEG, scaled down to [MaxPicture]
 * pixels on the long side; null if it can't be read.
 */
private fun pictureBytes(file: File): ByteArray? = runCatching {
    val source = Image.makeFromEncoded(file.readBytes())
    try {
        val longest = maxOf(source.width, source.height)
        val hasAlpha = !source.imageInfo.isOpaque
        val format = if (hasAlpha) EncodedImageFormat.PNG else EncodedImageFormat.JPEG
        val quality = if (hasAlpha) 100 else 90
        if (longest <= MaxPicture) {
            source.encodeToData(format, quality)?.bytes
        } else {
            val scale = MaxPicture.toFloat() / longest
            val w = (source.width * scale).roundToInt().coerceAtLeast(1)
            val h = (source.height * scale).roundToInt().coerceAtLeast(1)
            Surface.makeRasterN32Premul(w, h).use { surface ->
                Paint().use { paint ->
                    surface.canvas.drawImageRect(
                        source,
                        Rect.makeWH(source.width.toFloat(), source.height.toFloat()),
                        Rect.makeWH(w.toFloat(), h.toFloat()),
                        SamplingMode.MITCHELL,
                        paint,
                        true,
                    )
                }
                surface.makeImageSnapshot().use { resized ->
                    resized.encodeToData(format, quality)?.bytes
                }
            }
        }
    } finally {
        source.close()
    }
}.getOrNull()

@Composable
actual fun ImmersiveBars(hidden: Boolean) {}

actual val WindowInsets.Companion.statusBarsAlways: WindowInsets
    @Composable get() = WindowInsets(0, 0, 0, 0)

actual val WindowInsets.Companion.navigationBarsAlways: WindowInsets
    @Composable get() = WindowInsets(0, 0, 0, 0)

@Composable
actual fun rememberPrint(): ((Document) -> Unit)? = null

actual val canKeepScreenOn: Boolean = false

@Composable
actual fun KeepScreenOn() {}

actual fun fullScreenDialog(): DialogProperties = DialogProperties(usePlatformDefaultWidth = false)
