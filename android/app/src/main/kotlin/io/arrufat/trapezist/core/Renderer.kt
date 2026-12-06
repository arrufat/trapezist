package io.arrufat.trapezist.core

import android.graphics.Bitmap
import android.graphics.Rect
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean
import kotlinx.coroutines.ExecutorCoroutineDispatcher
import kotlinx.coroutines.asCoroutineDispatcher
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withContext

/**
 * Draws [document]'s pages on a dedicated thread and MuPDF render context. Close before [document].
 */
class Renderer private constructor(
    private val document: Document,
    private val dispatcher: ExecutorCoroutineDispatcher,
    private val ctx: Long,
) : AutoCloseable {
    private val closed = AtomicBoolean(false)

    suspend fun render(page: Int, scale: Float, dark: Boolean, tile: Rect? = null): Bitmap = withContext(dispatcher) {
        if (tile == null) {
            Native.renderPage(document.handle, ctx, page, scale, dark, 0, 0, 0, 0)
        } else {
            Native.renderPage(document.handle, ctx, page, scale, dark, tile.left, tile.top, tile.width(), tile.height())
        }
    }

    suspend fun thumbnail(page: Int, width: Int, height: Int, dark: Boolean = false): Bitmap = withContext(dispatcher) {
        Native.renderThumbnail(document.handle, ctx, page, width, height, dark)
    }

    /** Waits for any in-flight render before freeing the native context. */
    override fun close() {
        if (!closed.compareAndSet(false, true)) return
        runBlocking(dispatcher) { Native.freeRenderContext(ctx) }
        dispatcher.close()
    }

    internal companion object {
        suspend fun create(document: Document, name: String): Renderer {
            val dispatcher = Executors.newSingleThreadExecutor { Thread(it, "tpz-$name") }.asCoroutineDispatcher()
            return try {
                val ctx = withContext(dispatcher) { Native.newRenderContext(document.handle) }
                Renderer(document, dispatcher, ctx)
            } catch (e: Exception) {
                dispatcher.close()
                throw e
            }
        }
    }
}
