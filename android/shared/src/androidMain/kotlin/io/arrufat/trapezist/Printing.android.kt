package io.arrufat.trapezist

import android.content.Context
import android.graphics.Color
import android.graphics.Paint
import android.graphics.Rect
import android.os.Bundle
import android.os.CancellationSignal
import android.os.ParcelFileDescriptor
import android.print.PageRange
import android.print.PrintAttributes
import android.print.PrintDocumentAdapter
import android.print.PrintDocumentInfo
import android.print.PrintManager
import android.print.pdf.PrintedPdfDocument
import androidx.activity.compose.LocalActivity
import androidx.compose.runtime.Composable
import androidx.compose.runtime.remember
import androidx.compose.ui.graphics.asAndroidBitmap
import io.arrufat.trapezist.core.Document
import io.arrufat.trapezist.core.FileCopy
import java.io.FileOutputStream
import kotlin.math.roundToInt
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

/** Points to the inch, as PDF and print attributes' mils count them */
private const val PointsPerInch = 72f

/** Fine enough for text on paper, coarse enough to hold one page in memory at a time */
private const val PrintDpi = 200f

@Composable
actual fun rememberPrint(): ((Document) -> Unit)? {
    val activity = LocalActivity.current ?: return null
    return remember(activity) {
        { document ->
            val manager = activity.getSystemService(Context.PRINT_SERVICE) as PrintManager
            manager.print(document.name, PagesAdapter(activity, document), PrintAttributes.Builder().build())
        }
    }
}

/**
 * The document's pages: a PDF's as they are, any other format's as drawn on screen, each fitted to
 * the paper, books as laid out now
 */
private class PagesAdapter(private val context: Context, private val document: Document) : PrintDocumentAdapter() {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main)
    private var attributes: PrintAttributes? = null
    private var writing: Job? = null

    override fun onLayout(
        old: PrintAttributes?,
        new: PrintAttributes,
        cancel: CancellationSignal,
        callback: LayoutResultCallback,
        extras: Bundle?,
    ) {
        if (cancel.isCanceled) {
            callback.onLayoutCancelled()
            return
        }
        attributes = new
        val info = PrintDocumentInfo.Builder(document.name)
            .setContentType(PrintDocumentInfo.CONTENT_TYPE_DOCUMENT)
            .setPageCount(document.pageCount)
            .build()
        callback.onLayoutFinished(info, new != old)
    }

    override fun onWrite(
        ranges: Array<out PageRange>,
        destination: ParcelFileDescriptor,
        cancel: CancellationSignal,
        callback: WriteResultCallback,
    ) {
        val attributes = attributes ?: return callback.onWriteFailed(null)
        val wanted = (0 until document.pageCount).filter { page -> ranges.any { it == PageRange.ALL_PAGES || page in it.start..it.end } }
        writing = scope.launch {
            if (document.isPdf) return@launch writePdf(wanted, destination, ranges, callback)
            val pdf = PrintedPdfDocument(context, attributes)
            try {
                withContext(Dispatchers.IO) {
                    document.renderer("print").use { renderer ->
                        for (page in wanted) {
                            ensureActive()
                            val sheet = pdf.startPage(page)
                            val area = sheet.info.contentRect
                            val size = document.pageSizes[page]
                            // Fitted whole and centered, drawn at the print's resolution
                            val fit = minOf(area.width() / size.width, area.height() / size.height)
                            val bitmap = renderer.render(page, PrintDpi / PointsPerInch, dark = false).asAndroidBitmap()
                            val width = (size.width * fit).roundToInt()
                            val height = (size.height * fit).roundToInt()
                            val left = area.left + (area.width() - width) / 2
                            val top = area.top + (area.height() - height) / 2
                            sheet.canvas.drawColor(Color.WHITE)
                            sheet.canvas.drawBitmap(bitmap, null, Rect(left, top, left + width, top + height), Paint(Paint.FILTER_BITMAP_FLAG))
                            pdf.finishPage(sheet)
                            // A page's worth of pixels at print resolution, not left to the collector
                            bitmap.recycle()
                        }
                    }
                    FileOutputStream(destination.fileDescriptor).use { pdf.writeTo(it) }
                }
                callback.onWriteFinished(writtenRanges(wanted, ranges))
            } catch (e: kotlinx.coroutines.CancellationException) {
                callback.onWriteCancelled()
            } catch (e: Exception) {
                callback.onWriteFailed(e.message)
            } finally {
                pdf.close()
            }
        }
        cancel.setOnCancelListener { writing?.cancel() }
    }

    /**
     * A PDF's pages as they are, annotations and changes not yet saved included: the printer gets
     * its text and drawings rather than pictures of them
     */
    private suspend fun writePdf(wanted: List<Int>, destination: ParcelFileDescriptor, ranges: Array<out PageRange>, callback: WriteResultCallback) {
        try {
            document.extractPages(wanted.toIntArray()).use { pages ->
                withContext(Dispatchers.IO) {
                    (pages as FileCopy).file.inputStream().use { from ->
                        FileOutputStream(destination.fileDescriptor).use { from.copyTo(it) }
                    }
                }
            }
            callback.onWriteFinished(writtenRanges(wanted, ranges))
        } catch (e: kotlinx.coroutines.CancellationException) {
            callback.onWriteCancelled()
        } catch (e: Exception) {
            callback.onWriteFailed(e.message)
        }
    }

    private fun writtenRanges(wanted: List<Int>, ranges: Array<out PageRange>): Array<PageRange> =
        arrayOf(PageRange.ALL_PAGES).takeIf { wanted.size == document.pageCount } ?: ranges.toList().toTypedArray()

    override fun onFinish() {
        scope.cancel()
    }
}
