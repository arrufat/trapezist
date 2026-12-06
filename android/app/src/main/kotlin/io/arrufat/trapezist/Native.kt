package io.arrufat.trapezist

import android.graphics.Bitmap

/** libtrapezist's JNI glue, src/main/c/trapezist_jni.c. Handles are native pointers. */
internal object Native {
    init {
        System.loadLibrary("trapezist")
    }

    @JvmStatic external fun open(path: String): Long

    @JvmStatic external fun close(doc: Long)

    @JvmStatic external fun pageCount(doc: Long): Int

    /** Width and height in points, or null past the last page */
    @JvmStatic external fun pageSize(doc: Long, page: Int): FloatArray?

    @JvmStatic external fun newRenderContext(doc: Long): Long

    @JvmStatic external fun freeRenderContext(ctx: Long)

    /**
     * At [scale] pixels per point, only the tile `clipX, clipY, clipW, clipH` in those pixels if
     * `clipW` is positive; `ctx` must be used on one thread only
     */
    @JvmStatic external fun renderPage(
        doc: Long,
        ctx: Long,
        page: Int,
        scale: Float,
        dark: Boolean,
        clipX: Int,
        clipY: Int,
        clipW: Int,
        clipH: Int,
    ): Bitmap
}
