package io.arrufat.trapezist.core

import android.graphics.Bitmap
import android.graphics.Rect
import kotlinx.coroutines.asCoroutineDispatcher
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withContext
import java.util.concurrent.Executors

/**
 * Draws [document]'s pages on a thread of its own, with a render context of its own, beside
 * the document thread. Close it before the document.
 */
class Renderer internal constructor(private val document: Document, name: String) : AutoCloseable {
    private val executor = Executors.newSingleThreadExecutor { Thread(it, "tpz-$name") }
    private val dispatcher = executor.asCoroutineDispatcher()
    private val ctx: Long = executor.submit<Long> { Native.newRenderContext(document.handle) }.get()

    /** The page at [scale] pixels per point, or only [tile] of it, in those pixels */
    suspend fun render(page: Int, scale: Float, dark: Boolean, tile: Rect? = null): Bitmap = withContext(dispatcher) {
        if (tile == null) {
            Native.renderPage(document.handle, ctx, page, scale, dark, 0, 0, 0, 0)
        } else {
            Native.renderPage(document.handle, ctx, page, scale, dark, tile.left, tile.top, tile.width(), tile.height())
        }
    }

    /** The page fitted into [width] by [height] pixels, for thumbnails and covers */
    suspend fun thumbnail(page: Int, width: Int, height: Int, dark: Boolean = false): Bitmap = withContext(dispatcher) {
        Native.renderThumbnail(document.handle, ctx, page, width, height, dark)
    }

    /** Waits for the render in progress, if any */
    override fun close() {
        runBlocking(dispatcher) { Native.freeRenderContext(ctx) }
        dispatcher.close()
    }
}
