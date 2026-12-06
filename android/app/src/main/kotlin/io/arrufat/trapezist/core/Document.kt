package io.arrufat.trapezist.core

import android.content.Context
import android.net.Uri
import android.provider.OpenableColumns
import android.util.SizeF
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExecutorCoroutineDispatcher
import kotlinx.coroutines.asCoroutineDispatcher
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withContext
import java.io.File
import java.io.IOException
import java.util.concurrent.Executors

/**
 * An open document. The C API wants one thread for every call but rendering, so each document
 * has a thread of its own, behind [onThread]; [Renderer]s draw beside it.
 */
class Document private constructor(
    internal val handle: Long,
    private val thread: ExecutorCoroutineDispatcher,
    private val copy: File,
    /** The name its provider gives it, for display */
    val name: String,
) : AutoCloseable {
    val pageCount: Int = Native.pageCount(handle)

    /** In points, as displayed; pages never change size */
    val pageSizes: List<SizeF> = Native.pageSizes(handle).let { flat -> List(pageCount) { SizeF(flat[2 * it], flat[2 * it + 1]) } }

    private val renderers = mutableListOf<Renderer>()

    /** A renderer on a thread of its own, closed with the document */
    fun renderer(name: String): Renderer = synchronized(renderers) { Renderer(this, name).also { renderers += it } }

    /** Runs [block] on the document's thread, where every call but rendering belongs */
    internal suspend fun <T> onThread(block: () -> T): T = withContext(thread) { block() }

    /** Its renderers first, then the document on its own thread */
    override fun close() {
        synchronized(renderers) {
            renderers.forEach { it.close() }
            renderers.clear()
        }
        runBlocking(thread) { Native.close(handle) }
        thread.close()
        copy.delete()
    }

    companion object {
        /**
         * Opens a copy in the cache. MuPDF opens paths, and reopening the URI's file
         * descriptor as /proc/self/fd/N needs read access to the file behind it, which apps
         * lack. The copy keeps the name's extension, by which MuPDF tells formats.
         */
        @Throws(IOException::class)
        suspend fun open(context: Context, uri: Uri): Document {
            val resolver = context.contentResolver
            val (name, copy) = withContext(Dispatchers.IO) {
                val name = resolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use { cursor ->
                    if (cursor.moveToFirst()) cursor.getString(0) else null
                }?.substringAfterLast('/')?.takeIf { it.isNotBlank() } ?: uri.lastPathSegment.orEmpty()
                val extension = name.substringAfterLast('.', "pdf").lowercase().filter { it in 'a'..'z' || it in '0'..'9' }.ifEmpty { "pdf" }
                val dir = File(context.cacheDir, "open").apply { mkdirs() }
                val copy = File.createTempFile("doc", ".$extension", dir)
                try {
                    val input = resolver.openInputStream(uri) ?: throw IOException("Can't read $uri")
                    input.use { from -> copy.outputStream().use { to -> from.copyTo(to) } }
                } catch (e: Exception) {
                    copy.delete()
                    throw e
                }
                name to copy
            }
            val thread = Executors.newSingleThreadExecutor { Thread(it, "tpz-doc") }.asCoroutineDispatcher()
            try {
                val handle = withContext(thread) { Native.open(copy.path) }
                return Document(handle, thread, copy, name.substringBeforeLast('.').ifBlank { name })
            } catch (e: Exception) {
                thread.close()
                copy.delete()
                throw e
            }
        }
    }
}
