package io.arrufat.trapezist

import android.content.Context
import android.graphics.Bitmap
import android.graphics.Rect
import android.net.Uri
import android.provider.OpenableColumns
import android.util.SizeF
import kotlinx.coroutines.asCoroutineDispatcher
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withContext
import java.io.File
import java.io.IOException
import java.util.concurrent.Executors

/** An open document; safe to use from any thread. Close its [Renderer]s first. */
class Document private constructor(
    private val handle: Long,
    private val copy: File,
    /** The name its provider gives it, for display */
    val name: String,
) : AutoCloseable {
    val pageCount: Int = Native.pageCount(handle)

    /** In points, as displayed */
    fun pageSize(page: Int): SizeF {
        val size = Native.pageSize(handle, page) ?: throw IndexOutOfBoundsException("No page $page")
        return SizeF(size[0], size[1])
    }

    override fun close() {
        Native.close(handle)
        copy.delete()
    }

    /** Draws pages on a thread of its own, which MuPDF's render contexts need */
    inner class Renderer : AutoCloseable {
        private val executor = Executors.newSingleThreadExecutor()
        private val dispatcher = executor.asCoroutineDispatcher()
        private val ctx: Long = executor.submit<Long> { Native.newRenderContext(handle) }.get()

        /** The page at [scale] pixels per point, or only [tile] of it, in those pixels */
        suspend fun render(page: Int, scale: Float, dark: Boolean, tile: Rect? = null): Bitmap = withContext(dispatcher) {
            if (tile == null) {
                Native.renderPage(handle, ctx, page, scale, dark, 0, 0, 0, 0)
            } else {
                Native.renderPage(handle, ctx, page, scale, dark, tile.left, tile.top, tile.width(), tile.height())
            }
        }

        override fun close() {
            runBlocking(dispatcher) { Native.freeRenderContext(ctx) }
            dispatcher.close()
        }
    }

    companion object {
        /**
         * Opens a copy in the cache. MuPDF opens paths, and reopening the URI's file
         * descriptor as /proc/self/fd/N needs read access to the file behind it, which apps
         * lack. The copy keeps the name's extension, by which MuPDF tells formats, and
         * nothing else: JNI's strings mangle characters outside the BMP, such as emoji.
         */
        @Throws(IOException::class)
        fun open(context: Context, uri: Uri): Document {
            val resolver = context.contentResolver
            val name = resolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use { cursor ->
                if (cursor.moveToFirst()) cursor.getString(0) else null
            }?.substringAfterLast('/')?.takeIf { it.isNotBlank() } ?: uri.lastPathSegment.orEmpty()
            val extension = name.substringAfterLast('.', "pdf").lowercase().filter { it in 'a'..'z' || it in '0'..'9' }.ifEmpty { "pdf" }
            val dir = File(context.cacheDir, "open").apply { mkdirs() }
            val copy = File.createTempFile("doc", ".$extension", dir)
            try {
                val input = resolver.openInputStream(uri) ?: throw IOException("Can't read $uri")
                input.use { from -> copy.outputStream().use { to -> from.copyTo(to) } }
                return Document(Native.open(copy.path), copy, name.substringBeforeLast('.').ifBlank { name })
            } catch (e: Exception) {
                copy.delete()
                throw e
            }
        }
    }
}
