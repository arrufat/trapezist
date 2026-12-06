/* JNI glue for io.arrufat.trapezist.Native, over trapezist.h. Built into libtrapezist.so by
 * `zig build lib` for Android targets. Handles cross as jlong. */

#include <jni.h>
#include <stdint.h>
#include <string.h>

#include <android/bitmap.h>

#include "trapezist.h"

#define DOC(h) ((tpz_document *)(intptr_t)(h))
#define CTX(h) ((tpz_render_context *)(intptr_t)(h))

static void throw_io(JNIEnv *env, const char *msg) {
    jclass cls = (*env)->FindClass(env, "java/io/IOException");
    if (cls) (*env)->ThrowNew(env, cls, msg);
}

/* An ARGB_8888 Bitmap, whose bytes are RGBA in memory like a tpz_pixmap's */
static jobject new_bitmap(JNIEnv *env, int32_t width, int32_t height) {
    jclass config_cls = (*env)->FindClass(env, "android/graphics/Bitmap$Config");
    if (!config_cls) return NULL;
    jfieldID argb = (*env)->GetStaticFieldID(env, config_cls, "ARGB_8888", "Landroid/graphics/Bitmap$Config;");
    if (!argb) return NULL;
    jobject config = (*env)->GetStaticObjectField(env, config_cls, argb);
    jclass bitmap_cls = (*env)->FindClass(env, "android/graphics/Bitmap");
    if (!bitmap_cls) return NULL;
    jmethodID create = (*env)->GetStaticMethodID(env, bitmap_cls, "createBitmap",
                                                 "(IILandroid/graphics/Bitmap$Config;)Landroid/graphics/Bitmap;");
    if (!create) return NULL;
    return (*env)->CallStaticObjectMethod(env, bitmap_cls, create, width, height, config);
}

JNIEXPORT jlong JNICALL Java_io_arrufat_trapezist_Native_open(JNIEnv *env, jclass cls, jstring path) {
    const char *p = (*env)->GetStringUTFChars(env, path, NULL);
    if (!p) return 0;
    char err[256] = "";
    tpz_document *doc = NULL;
    tpz_status st = tpz_open(p, NULL, &doc, err, sizeof err);
    (*env)->ReleaseStringUTFChars(env, path, p);
    if (st == TPZ_OK) return (jlong)(intptr_t)doc;
    if (st == TPZ_NEEDS_PASSWORD) throw_io(env, "This document needs a password");
    else throw_io(env, err[0] ? err : "Can't open this document");
    return 0;
}

JNIEXPORT void JNICALL Java_io_arrufat_trapezist_Native_close(JNIEnv *env, jclass cls, jlong doc) {
    tpz_close(DOC(doc));
}

JNIEXPORT jint JNICALL Java_io_arrufat_trapezist_Native_pageCount(JNIEnv *env, jclass cls, jlong doc) {
    return tpz_page_count(DOC(doc));
}

/* Width and height in points, or null past the last page */
JNIEXPORT jfloatArray JNICALL Java_io_arrufat_trapezist_Native_pageSize(JNIEnv *env, jclass cls, jlong doc, jint page) {
    float size[2];
    if (tpz_page_size(DOC(doc), page, &size[0], &size[1]) != TPZ_OK) return NULL;
    jfloatArray out = (*env)->NewFloatArray(env, 2);
    if (out) (*env)->SetFloatArrayRegion(env, out, 0, 2, size);
    return out;
}

JNIEXPORT jlong JNICALL Java_io_arrufat_trapezist_Native_newRenderContext(JNIEnv *env, jclass cls, jlong doc) {
    tpz_render_context *ctx = tpz_render_context_new(DOC(doc));
    if (!ctx) throw_io(env, "Can't make a render context");
    return (jlong)(intptr_t)ctx;
}

JNIEXPORT void JNICALL Java_io_arrufat_trapezist_Native_freeRenderContext(JNIEnv *env, jclass cls, jlong ctx) {
    tpz_render_context_free(CTX(ctx));
}

JNIEXPORT jobject JNICALL Java_io_arrufat_trapezist_Native_renderPage(JNIEnv *env, jclass cls, jlong doc, jlong ctx,
                                                                      jint page, jfloat scale, jboolean dark,
                                                                      jint clip_x, jint clip_y, jint clip_w, jint clip_h) {
    // A width of 0 draws the whole page
    tpz_clip clip = {clip_x, clip_y, clip_w, clip_h};
    tpz_pixmap pix;
    if (tpz_render_page(DOC(doc), CTX(ctx), page, scale, 0, dark, clip_w > 0 ? &clip : NULL, &pix) != TPZ_OK) {
        const char *msg = tpz_last_error(DOC(doc));
        throw_io(env, msg[0] ? msg : "Can't draw this page");
        return NULL;
    }
    jobject bitmap = new_bitmap(env, pix.width, pix.height);
    AndroidBitmapInfo info;
    void *pixels;
    if (bitmap && AndroidBitmap_getInfo(env, bitmap, &info) == ANDROID_BITMAP_RESULT_SUCCESS &&
        AndroidBitmap_lockPixels(env, bitmap, &pixels) == ANDROID_BITMAP_RESULT_SUCCESS) {
        for (int32_t y = 0; y < pix.height; y++) {
            memcpy((uint8_t *)pixels + (size_t)y * info.stride, pix.samples + (size_t)y * pix.stride, (size_t)pix.width * 4);
        }
        AndroidBitmap_unlockPixels(env, bitmap);
    } else if (bitmap) {
        bitmap = NULL;
        throw_io(env, "Can't fill the page's bitmap");
    }
    tpz_pixmap_free(&pix);
    return bitmap;
}
