package io.arrufat.trapezist.core

import android.graphics.Bitmap

/**
 * libtrapezist's JNI glue, src/capi/jni.c in the repository. Handles are native pointers.
 * Only [Document] and [Renderer] call it, each on the thread the C API wants.
 */
internal object Native {
    init {
        System.loadLibrary("trapezist")
    }

    /** @throws PasswordException if it needs one */
    @JvmStatic external fun open(path: String): Long

    @JvmStatic external fun close(doc: Long)

    @JvmStatic external fun pageCount(doc: Long): Int

    /** Each page's width and height in points, as displayed: `[w0, h0, w1, h1, ...]` */
    @JvmStatic external fun pageSizes(doc: Long): FloatArray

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
