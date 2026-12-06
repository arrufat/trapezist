package io.arrufat.trapezist.reader

import android.graphics.Bitmap
import android.util.LruCache
import io.arrufat.trapezist.core.Renderer

/**
 * Pages drawn small, for the Pages tab, kept while the document is open up to [budget] bytes;
 * drawn by their own renderer, so they never wait behind the page being read
 */
class Thumbnails(private val renderer: Renderer, budget: Int = 24 * 1024 * 1024) {
    private data class Key(val page: Int, val dark: Boolean)

    private val cache = object : LruCache<Key, Bitmap>(budget) {
        override fun sizeOf(key: Key, value: Bitmap) = value.allocationByteCount
    }

    fun cached(page: Int, dark: Boolean): Bitmap? = cache.get(Key(page, dark))

    /** Drops [page]'s, or every page's when null, as an edit changed them */
    fun forget(page: Int?) {
        if (page == null) {
            cache.evictAll()
        } else {
            cache.remove(Key(page, false))
            cache.remove(Key(page, true))
        }
    }

    /** Fitted into [Width] by [Height] pixels */
    suspend fun get(page: Int, dark: Boolean): Bitmap =
        cached(page, dark) ?: renderer.thumbnail(page, Width, Height, dark).also { cache.put(Key(page, dark), it) }

    companion object {
        /** Three columns of a phone's grid, at its density */
        const val Width = 300
        const val Height = 400
    }
}
