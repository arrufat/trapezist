package io.arrufat.trapezist

import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.material3.ColorScheme
import androidx.compose.material3.darkColorScheme
import androidx.compose.material3.lightColorScheme
import androidx.compose.runtime.Composable
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.window.DialogProperties
import io.arrufat.trapezist.core.BytePicture
import io.arrufat.trapezist.core.Document
import io.arrufat.trapezist.core.Picture
import io.arrufat.trapezist.core.Renderer
import java.awt.Color
import java.awt.FileDialog
import java.awt.Frame
import java.awt.Graphics
import java.awt.Graphics2D
import java.awt.RenderingHints
import java.awt.geom.AffineTransform
import java.awt.image.BufferedImage
import java.awt.image.DataBufferInt
import java.awt.print.PageFormat
import java.awt.print.Printable
import java.awt.print.PrinterAbortException
import java.awt.print.PrinterJob
import java.io.File
import kotlin.math.roundToInt
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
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

/** Points per inch, matching PDF and Java2D print coordinates */
private const val PointsPerInch = 72.0

/** Print raster resolution: sharp text on paper while holding one page in memory at a time */
private const val PrintDpi = 200.0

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
actual fun rememberOpenDocuments(onPick: (List<Place>) -> Unit): () -> Unit {
    val scope = rememberCoroutineScope()
    val current = rememberUpdatedState(onPick)
    return remember {
        {
            scope.launch {
                val picked = pickFiles("Open documents", extensions = DocumentExtensions)
                if (picked.isNotEmpty()) current.value(picked.map { Place(it.absolutePath) })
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
actual fun rememberSaveCopyAs(onPick: (Place?) -> Unit): (name: String, mimeType: String) -> Unit {
    val scope = rememberCoroutineScope()
    val current = rememberUpdatedState(onPick)
    return remember {
        { name, _ ->
            scope.launch {
                val picked = pickFile("Save file", FileDialog.SAVE, suggestedName = name)
                current.value(picked?.let { Place(it.absolutePath) })
            }
        }
    }
}

@Composable
actual fun rememberSaveBytes(onResult: (Boolean) -> Unit): (name: String, mimeType: String, bytes: ByteArray) -> Unit {
    val scope = rememberCoroutineScope()
    val currentResult = rememberUpdatedState(onResult)
    return remember {
        { name, _, bytes ->
            scope.launch {
                val picked = pickFile("Save file", FileDialog.SAVE, suggestedName = name)
                if (picked == null) {
                    currentResult.value(false)
                    return@launch
                }
                val ok = withContext(Dispatchers.IO) { runCatching { writeAtomically(picked, bytes) }.isSuccess }
                currentResult.value(ok)
            }
        }
    }
}

@Composable
actual fun rememberPickFile(mimeTypes: List<String>, onPick: (PickedFile?) -> Unit): () -> Unit {
    val scope = rememberCoroutineScope()
    val current = rememberUpdatedState(onPick)
    val extensions = remember(mimeTypes) { extensionsForMimeTypes(mimeTypes) }
    return remember(extensions) {
        {
            scope.launch {
                val picked = pickFile("Choose file", FileDialog.LOAD, extensions = extensions)
                if (picked == null) {
                    current.value(null)
                    return@launch
                }
                val result = withContext(Dispatchers.IO) {
                    runCatching { PickedFile(picked.name, picked.readBytes()) }.getOrNull()
                }
                current.value(result)
            }
        }
    }
}

@Composable
actual fun rememberPickFiles(mimeTypes: List<String>, onPick: (List<PickedFile>) -> Unit): () -> Unit {
    val scope = rememberCoroutineScope()
    val current = rememberUpdatedState(onPick)
    val extensions = remember(mimeTypes) { extensionsForMimeTypes(mimeTypes) }
    return remember(extensions) {
        {
            scope.launch {
                val picked = pickFiles("Choose files", extensions = extensions)
                if (picked.isEmpty()) return@launch
                val files = withContext(Dispatchers.IO) {
                    picked.mapNotNull { f -> runCatching { PickedFile(f.name, f.readBytes()) }.getOrNull() }
                }
                current.value(files)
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

private fun extensionsForMimeTypes(mimeTypes: List<String>): Set<String>? {
    if (mimeTypes.isEmpty()) return null
    val exts = LinkedHashSet<String>()
    for (entry in mimeTypes) {
        val t = entry.trim().lowercase()
        when (t) {
            "*/*", "*", "application/octet-stream" -> return null
            "application/pdf" -> exts += "pdf"
            "application/epub+zip" -> exts += "epub"
            "application/oxps", "application/vnd.ms-xpsdocument" -> exts += listOf("xps", "oxps")
            "application/vnd.comicbook+zip", "application/x-cbz" -> exts += "cbz"
            "application/x-pkcs12", "application/pkcs12" -> exts += listOf("p12", "pfx")
            "application/vnd.fdf" -> exts += "fdf"
            "application/vnd.adobe.xfdf", "application/xml", "text/xml" -> exts += listOf("xfdf", "xml")
            "image/*" -> exts += ImageExtensions
            "image/png" -> exts += "png"
            "image/jpeg" -> exts += listOf("jpg", "jpeg")
            "image/webp" -> exts += "webp"
            "image/svg+xml" -> exts += "svg"
            "text/plain" -> exts += "txt"
            "text/csv" -> exts += "csv"
            "text/html" -> exts += listOf("html", "htm")
            "application/zip" -> exts += "zip"
            else -> if (t.startsWith('.')) exts += t.removePrefix(".") else return null
        }
    }
    return exts.takeIf { it.isNotEmpty() }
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

private suspend fun pickFiles(
    title: String,
    extensions: Set<String>? = null,
): List<File> = withContext(Dispatchers.Main) {
    val dialog = FileDialog(null as Frame?, title, FileDialog.LOAD)
    dialog.isMultipleMode = true
    if (extensions != null) {
        dialog.setFilenameFilter { _, name -> name.substringAfterLast('.', "").lowercase() in extensions }
    }
    dialog.isVisible = true
    dialog.files?.filter(File::isFile).orEmpty()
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
actual fun rememberPrint(): ((Document) -> Unit)? {
    val scope = rememberCoroutineScope()
    val platform = LocalPlatform.current
    return remember(platform) {
        { document ->
            scope.launch(Dispatchers.IO) {
                try {
                    val job = PrinterJob.getPrinterJob()
                    job.jobName = document.name
                    if (job.printDialog()) {
                        document.renderer("print").use { renderer ->
                            val printable = DocumentPrintable(document, renderer)
                            try {
                                job.setPrintable(printable)
                                job.print()
                            } finally {
                                printable.clear()
                            }
                        }
                    }
                } catch (_: PrinterAbortException) {
                    // User cancelled print job
                } catch (e: Exception) {
                    platform.notify(e.message?.takeIf { it.isNotBlank() } ?: "Printing failed")
                }
            }
        }
    }
}

private class DocumentPrintable(
    private val document: Document,
    private val renderer: Renderer,
) : Printable {
    private var cachedPage = -1
    private var cachedImage: BufferedImage? = null

    fun clear() {
        cachedPage = -1
        cachedImage = null
    }

    override fun print(graphics: Graphics, pageFormat: PageFormat, pageIndex: Int): Int {
        if (pageIndex !in 0 until document.pageCount) return Printable.NO_SUCH_PAGE
        val image = if (cachedPage == pageIndex && cachedImage != null) {
            cachedImage!!
        } else {
            val rendered = runBlocking {
                renderer.render(pageIndex, (PrintDpi / PointsPerInch).toFloat(), dark = false)
            }
            rendered.toBufferedImage().also {
                cachedPage = pageIndex
                cachedImage = it
            }
        }
        val g2 = graphics as Graphics2D
        g2.setRenderingHint(RenderingHints.KEY_INTERPOLATION, RenderingHints.VALUE_INTERPOLATION_BICUBIC)
        g2.setRenderingHint(RenderingHints.KEY_RENDERING, RenderingHints.VALUE_RENDER_QUALITY)

        val areaX = pageFormat.imageableX
        val areaY = pageFormat.imageableY
        val areaW = pageFormat.imageableWidth
        val areaH = pageFormat.imageableHeight
        val size = document.pageSizes[pageIndex]
        val fit = minOf(areaW / size.width.toDouble(), areaH / size.height.toDouble())
        val drawW = size.width * fit
        val drawH = size.height * fit
        val left = areaX + (areaW - drawW) / 2.0
        val top = areaY + (areaH - drawH) / 2.0

        g2.color = Color.WHITE
        g2.fillRect(areaX.roundToInt(), areaY.roundToInt(), areaW.roundToInt(), areaH.roundToInt())

        val transform = AffineTransform.getTranslateInstance(left, top)
        transform.scale(drawW / image.width.toDouble(), drawH / image.height.toDouble())
        g2.drawImage(image, transform, null)
        return Printable.PAGE_EXISTS
    }
}

/**
 * Compose reads pixels as non-premultiplied 0xAARRGGBB ints, the layout of TYPE_INT_ARGB,
 * so they go straight into the image's own buffer, without a copy pixel by pixel.
 */
internal fun ImageBitmap.toBufferedImage(): BufferedImage =
    BufferedImage(width, height, BufferedImage.TYPE_INT_ARGB).also {
        readPixels((it.raster.dataBuffer as DataBufferInt).data)
    }

actual val canKeepScreenOn: Boolean = false

@Composable
actual fun KeepScreenOn() {}

actual fun fullScreenDialog(): DialogProperties = DialogProperties(usePlatformDefaultWidth = false)
