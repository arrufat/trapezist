package io.arrufat.trapezist.core

import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.unit.IntRect
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean
import kotlinx.coroutines.ExecutorCoroutineDispatcher
import kotlinx.coroutines.asCoroutineDispatcher
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withContext

/**
 * Draws [document]'s pages on a thread and render context of its own, beside the document thread.
 * Closed with the document.
 */
internal class JniRenderer private constructor(
    private val document: JniDocument,
    private val dispatcher: ExecutorCoroutineDispatcher,
    private val ctx: Long,
) : Renderer {
    private val closed = AtomicBoolean(false)

    override suspend fun render(page: Int, scale: Float, dark: Boolean, tile: IntRect?, rotation: Int): ImageBitmap = withContext(dispatcher) {
        if (tile == null) {
            Native.renderPage(document.handle, ctx, page, scale, rotation, dark, 0, 0, 0, 0)
        } else {
            Native.renderPage(document.handle, ctx, page, scale, rotation, dark, tile.left, tile.top, tile.width, tile.height)
        }.asImageBitmap()
    }

    override suspend fun thumbnail(page: Int, width: Int, height: Int, dark: Boolean): ImageBitmap = withContext(dispatcher) {
        Native.renderThumbnail(document.handle, ctx, page, width, height, dark).asImageBitmap()
    }

    /** Waits for the render in progress, if any */
    override fun close() {
        if (!closed.compareAndSet(false, true)) return
        runBlocking(dispatcher) { Native.freeRenderContext(ctx) }
        dispatcher.close()
    }

    companion object {
        suspend fun create(document: JniDocument, name: String): JniRenderer {
            val dispatcher = Executors.newSingleThreadExecutor { Thread(it, "tpz-$name") }.asCoroutineDispatcher()
            return try {
                val ctx = withContext(dispatcher) { Native.newRenderContext(document.handle) }
                JniRenderer(document, dispatcher, ctx)
            } catch (e: Exception) {
                dispatcher.close()
                throw e
            }
        }
    }
}
