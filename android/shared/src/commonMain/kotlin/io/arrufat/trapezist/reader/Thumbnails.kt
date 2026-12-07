package io.arrufat.trapezist.reader

import androidx.compose.ui.graphics.ImageBitmap
import io.arrufat.trapezist.Lru
import io.arrufat.trapezist.core.Renderer

/** Pages drawn small for the Pages tab, kept up to [budget] bytes while the document is open */
class Thumbnails(private val renderer: Renderer, budget: Int = 24 * 1024 * 1024) {
    private data class Key(val page: Int, val dark: Boolean)

    private val cache = Lru<Key, ImageBitmap>(budget) { it.width * it.height * 4 }

    fun cached(page: Int, dark: Boolean): ImageBitmap? = cache[Key(page, dark)]

    /** [page]'s, or every page's when null, as an edit changed them */
    fun forget(page: Int?) {
        if (page == null) {
            cache.clear()
        } else {
            cache.remove(Key(page, false))
            cache.remove(Key(page, true))
        }
    }

    suspend fun get(page: Int, dark: Boolean): ImageBitmap =
        cached(page, dark) ?: renderer.thumbnail(page, Width, Height, dark).also { cache.put(Key(page, dark), it) }

    companion object {
        /** Three columns of a phone's grid, at its density */
        const val Width = 300
        const val Height = 400
    }
}
