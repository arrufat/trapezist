/* JNI glue for io.arrufat.trapezist.core.Native, over trapezist.h. Built into
 * libtrapezist.so by `zig build lib` for Android targets. Handles cross as jlong.
 *
 * Strings cross as real UTF-16 (NewString, GetStringChars): JNI's "UTF" calls use modified
 * UTF-8, which mangles characters outside the BMP, such as emoji. */

#include <jni.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#include <android/bitmap.h>

#include "trapezist.h"

#define DOC(h) ((tpz_document *)(intptr_t)(h))
#define CTX(h) ((tpz_render_context *)(intptr_t)(h))

/* Looked up once in JNI_OnLoad, so a missing class fails at load rather than mid-read */
static struct {
    jclass io_exception;
    jclass password_exception;
    jclass index_exception;
    jclass argument_exception;
    jclass out_of_memory;
    jclass bitmap;
    jmethodID bitmap_create;
    jclass string;
    jclass outline_item;
    jmethodID outline_item_new;
    jclass link;
    jmethodID link_new;
    jclass search_match;
    jmethodID search_match_new;
    jclass annot;
    jmethodID annot_new;
    jclass layer;
    jmethodID layer_new;
    jobject argb_8888;
} J;

static jclass global_class(JNIEnv *env, const char *name) {
    jclass local = (*env)->FindClass(env, name);
    if (!local) return NULL;
    jclass global = (*env)->NewGlobalRef(env, local);
    (*env)->DeleteLocalRef(env, local);
    return global;
}

JNIEXPORT jint JNI_OnLoad(JavaVM *vm, void *reserved) {
    JNIEnv *env;
    if ((*vm)->GetEnv(vm, (void **)&env, JNI_VERSION_1_6) != JNI_OK) return JNI_ERR;
    if (!(J.io_exception = global_class(env, "java/io/IOException")) ||
        !(J.password_exception = global_class(env, "io/arrufat/trapezist/core/PasswordException")) ||
        !(J.index_exception = global_class(env, "java/lang/IndexOutOfBoundsException")) ||
        !(J.argument_exception = global_class(env, "java/lang/IllegalArgumentException")) ||
        !(J.out_of_memory = global_class(env, "java/lang/OutOfMemoryError")) ||
        !(J.bitmap = global_class(env, "android/graphics/Bitmap")) ||
        !(J.string = global_class(env, "java/lang/String")) ||
        !(J.outline_item = global_class(env, "io/arrufat/trapezist/core/OutlineItem")) ||
        !(J.link = global_class(env, "io/arrufat/trapezist/core/Link")) ||
        !(J.search_match = global_class(env, "io/arrufat/trapezist/core/SearchMatch")) ||
        !(J.annot = global_class(env, "io/arrufat/trapezist/core/Annot")) ||
        !(J.layer = global_class(env, "io/arrufat/trapezist/core/Layer")))
        return JNI_ERR;
    J.link_new = (*env)->GetMethodID(env, J.link, "<init>", "(FFFFIFLjava/lang/String;)V");
    if (!J.link_new) return JNI_ERR;
    J.search_match_new = (*env)->GetMethodID(env, J.search_match, "<init>", "(I[FLjava/lang/String;II)V");
    if (!J.search_match_new) return JNI_ERR;
    J.outline_item_new = (*env)->GetMethodID(env, J.outline_item, "<init>", "(Ljava/lang/String;IFI)V");
    if (!J.outline_item_new) return JNI_ERR;
    J.annot_new = (*env)->GetMethodID(env, J.annot, "<init>",
                                      "(IIIZZFFFFFFFFFLjava/lang/String;Ljava/lang/String;JII)V");
    if (!J.annot_new) return JNI_ERR;
    J.layer_new = (*env)->GetMethodID(env, J.layer, "<init>", "(Ljava/lang/String;IIZZ)V");
    if (!J.layer_new) return JNI_ERR;
    J.bitmap_create = (*env)->GetStaticMethodID(env, J.bitmap, "createBitmap",
                                                "(IILandroid/graphics/Bitmap$Config;)Landroid/graphics/Bitmap;");
    jclass config = (*env)->FindClass(env, "android/graphics/Bitmap$Config");
    if (!J.bitmap_create || !config) return JNI_ERR;
    jfieldID argb = (*env)->GetStaticFieldID(env, config, "ARGB_8888", "Landroid/graphics/Bitmap$Config;");
    if (!argb) return JNI_ERR;
    J.argb_8888 = (*env)->NewGlobalRef(env, (*env)->GetStaticObjectField(env, config, argb));
    return JNI_VERSION_1_6;
}

/* ---- Strings ---- */

/* The code point that UTF-8 starts at *p, moving *p past it; invalid bytes become U+FFFD.
 * One decoder for strings and offsets, so search matches land where they are. */
static uint32_t next_cp(const unsigned char **p, const unsigned char *end) {
    const unsigned char *s = *p;
    uint32_t c = *s++;
    int extra = c >= 0xF0 ? 3 : c >= 0xE0 ? 2 : c >= 0xC0 ? 1 : 0;
    if (c >= 0x80 && extra == 0) c = 0xFFFD;
    else if (extra) {
        c &= 0x3F >> extra;
        for (int i = 0; i < extra; i++) {
            if (s >= end || (*s & 0xC0) != 0x80) { c = 0xFFFD; break; }
            c = (c << 6) | (*s++ & 0x3F);
        }
    }
    *p = s;
    return c > 0x10FFFF ? 0xFFFD : c;
}

/* A Java string from UTF-8, decoded to UTF-16 by hand */
static jstring utf8_to_jstring(JNIEnv *env, const char *s, size_t len) {
    /* Never more units than bytes: only 4-byte sequences take two */
    jchar stack[256];
    jchar *out = len <= 256 ? stack : malloc(len * sizeof(jchar));
    if (!out) return NULL;
    size_t n = 0;
    const unsigned char *p = (const unsigned char *)s, *end = p + len;
    while (p < end) {
        uint32_t c = next_cp(&p, end);
        if (c >= 0x10000) {
            c -= 0x10000;
            out[n++] = (jchar)(0xD800 + (c >> 10));
            out[n++] = (jchar)(0xDC00 + (c & 0x3FF));
        } else {
            out[n++] = (jchar)c;
        }
    }
    jstring str = (*env)->NewString(env, out, (jsize)n);
    if (out != stack) free(out);
    return str;
}

/* How many UTF-16 units len bytes of UTF-8 make in utf8_to_jstring */
static jint utf16_length(const char *s, size_t len) {
    jint n = 0;
    const unsigned char *p = (const unsigned char *)s, *end = p + len;
    while (p < end) n += next_cp(&p, end) >= 0x10000 ? 2 : 1;
    return n;
}

static jstring cstr_to_jstring(JNIEnv *env, const char *s) {
    return s ? utf8_to_jstring(env, s, strlen(s)) : NULL;
}

/* UTF-8 for a Java string, NUL-terminated; free it. NULL for a null string, or on OOM
 * with OutOfMemoryError thrown. */
static char *jstring_to_utf8(JNIEnv *env, jstring str) {
    if (!str) return NULL;
    jsize len = (*env)->GetStringLength(env, str);
    const jchar *chars = (*env)->GetStringChars(env, str, NULL);
    if (!chars) return NULL;
    char *out = malloc((size_t)len * 3 + 1);
    if (!out) {
        (*env)->ReleaseStringChars(env, str, chars);
        (*env)->ThrowNew(env, J.out_of_memory, "No memory for a string");
        return NULL;
    }
    size_t n = 0;
    for (jsize i = 0; i < len; i++) {
        uint32_t c = chars[i];
        if (c >= 0xD800 && c < 0xDC00 && i + 1 < len && chars[i + 1] >= 0xDC00 && chars[i + 1] < 0xE000) {
            c = 0x10000 + ((c - 0xD800) << 10) + (chars[++i] - 0xDC00);
        } else if (c >= 0xD800 && c < 0xE000) {
            c = 0xFFFD;
        }
        if (c < 0x80) out[n++] = (char)c;
        else if (c < 0x800) {
            out[n++] = (char)(0xC0 | (c >> 6));
            out[n++] = (char)(0x80 | (c & 0x3F));
        } else if (c < 0x10000) {
            out[n++] = (char)(0xE0 | (c >> 12));
            out[n++] = (char)(0x80 | ((c >> 6) & 0x3F));
            out[n++] = (char)(0x80 | (c & 0x3F));
        } else {
            out[n++] = (char)(0xF0 | (c >> 18));
            out[n++] = (char)(0x80 | ((c >> 12) & 0x3F));
            out[n++] = (char)(0x80 | ((c >> 6) & 0x3F));
            out[n++] = (char)(0x80 | (c & 0x3F));
        }
    }
    out[n] = 0;
    (*env)->ReleaseStringChars(env, str, chars);
    return out;
}

/* ---- Errors ---- */

static void throw_message(JNIEnv *env, jclass cls, const char *msg) {
    jstring text = cstr_to_jstring(env, msg);
    jmethodID init = (*env)->GetMethodID(env, cls, "<init>", "(Ljava/lang/String;)V");
    jthrowable error = init && text ? (*env)->NewObject(env, cls, init, text) : NULL;
    if (error) (*env)->Throw(env, error);
    else (*env)->ThrowNew(env, cls, "");
}

/* The exception for a failed status; `detail` is MuPDF's message, if any */
static void throw_status(JNIEnv *env, tpz_status st, const char *detail, const char *fallback) {
    const char *msg = detail && detail[0] ? detail : fallback;
    switch (st) {
    case TPZ_NEEDS_PASSWORD: throw_message(env, J.password_exception, msg); break;
    case TPZ_OUT_OF_RANGE: throw_message(env, J.index_exception, msg); break;
    case TPZ_INVALID_ARGUMENT: throw_message(env, J.argument_exception, msg); break;
    case TPZ_OUT_OF_MEMORY: (*env)->ThrowNew(env, J.out_of_memory, msg); break;
    default: throw_message(env, J.io_exception, msg); break;
    }
}

/* Exactly n floats from `array` into `out`; false, with an exception thrown, if it isn't that */
static bool read_floats(JNIEnv *env, jfloatArray array, jsize n, float *out, const char *what) {
    if (!array || (*env)->GetArrayLength(env, array) != n) {
        throw_message(env, J.argument_exception, what);
        return false;
    }
    (*env)->GetFloatArrayRegion(env, array, 0, n, out);
    return true;
}

static bool read_rgb(JNIEnv *env, jfloatArray rgb, float out[3]) {
    return read_floats(env, rgb, 3, out, "A color is three floats");
}

/* The exception for a failed edit, undo or save, with the message the core kept for it */
static void throw_doc(JNIEnv *env, tpz_status st, jlong doc, const char *fallback) {
    throw_status(env, st, tpz_last_error(DOC(doc)), fallback);
}

/* ---- Documents ---- */

/* A secret's copy, wiped before it's freed */
static void free_secret(char *s) {
    if (!s) return;
    volatile char *p = s;
    while (*p) *p++ = 0;
    free(s);
}

/* password may be null; em 0 keeps MuPDF's text size; book_font as TPZ_BOOK_FONT_*; max_store 0 its
 * default cache */
JNIEXPORT jlong JNICALL Java_io_arrufat_trapezist_core_Native_open(JNIEnv *env, jclass cls, jstring path, jstring password,
                                                                   jfloat em, jboolean publisher_styles, jint book_font,
                                                                   jlong max_store) {
    char *p = jstring_to_utf8(env, path);
    char *pw = jstring_to_utf8(env, password);
    tpz_document *doc = NULL;
    char err[256] = "";
    tpz_status st = TPZ_OK;
    if (p && (!password || pw)) {
        tpz_open_options options = {
            .password = pw,
            .em = em,
            .publisher_styles = publisher_styles,
            .book_font = book_font,
            .max_store = max_store > 0 ? (size_t)max_store : 0,
        };
        st = tpz_open_with_options(p, &options, &doc, err, sizeof err);
    }
    bool converted = p && (!password || pw);
    free(p);
    free_secret(pw);
    if (!converted) return 0;
    if (st == TPZ_OK) return (jlong)(intptr_t)doc;
    throw_status(env, st, err, "Can't open this document");
    return 0;
}

JNIEXPORT void JNICALL Java_io_arrufat_trapezist_core_Native_close(JNIEnv *env, jclass cls, jlong doc) {
    tpz_close(DOC(doc));
}

JNIEXPORT jint JNICALL Java_io_arrufat_trapezist_core_Native_pageCount(JNIEnv *env, jclass cls, jlong doc) {
    return tpz_page_count(DOC(doc));
}

JNIEXPORT jboolean JNICALL Java_io_arrufat_trapezist_core_Native_isReflowable(JNIEnv *env, jclass cls, jlong doc) {
    return tpz_is_reflowable(DOC(doc));
}

/* MuPDF's metadata for key, such as "info:Title"; null if absent */
JNIEXPORT jstring JNICALL Java_io_arrufat_trapezist_core_Native_metadata(JNIEnv *env, jclass cls, jlong doc, jstring key) {
    char *k = jstring_to_utf8(env, key);
    if (!k) return NULL;
    char value[1024];
    bool found = tpz_metadata(DOC(doc), k, value, sizeof value);
    free(k);
    return found ? cstr_to_jstring(env, value) : NULL;
}

/* A date's metadata in seconds since 1970; Long.MIN_VALUE if absent or not a PDF date */
JNIEXPORT jlong JNICALL Java_io_arrufat_trapezist_core_Native_metadataDate(JNIEnv *env, jclass cls, jlong doc, jstring key) {
    char *k = jstring_to_utf8(env, key);
    if (!k) return INT64_MIN;
    int64_t seconds;
    bool found = tpz_metadata_date(DOC(doc), k, &seconds);
    free(k);
    return found ? seconds : INT64_MIN;
}

/* Each page's width and height in points, as [w0, h0, w1, h1, ...] */
JNIEXPORT jfloatArray JNICALL Java_io_arrufat_trapezist_core_Native_pageSizes(JNIEnv *env, jclass cls, jlong doc) {
    int32_t count = tpz_page_count(DOC(doc));
    jfloatArray out = (*env)->NewFloatArray(env, count * 2);
    if (!out) return NULL;
    float *sizes = (*env)->GetFloatArrayElements(env, out, NULL);
    if (!sizes) return NULL;
    for (int32_t i = 0; i < count; i++) tpz_page_size(DOC(doc), i, &sizes[2 * i], &sizes[2 * i + 1]);
    (*env)->ReleaseFloatArrayElements(env, out, sizes, 0);
    return out;
}

/* ---- Rendering ---- */

JNIEXPORT jlong JNICALL Java_io_arrufat_trapezist_core_Native_newRenderContext(JNIEnv *env, jclass cls, jlong doc) {
    tpz_render_context *ctx = tpz_render_context_new(DOC(doc));
    if (!ctx) throw_status(env, TPZ_OUT_OF_MEMORY, NULL, "Can't make a render context");
    return (jlong)(intptr_t)ctx;
}

JNIEXPORT void JNICALL Java_io_arrufat_trapezist_core_Native_freeRenderContext(JNIEnv *env, jclass cls, jlong ctx) {
    tpz_render_context_free(CTX(ctx));
}

/* An ARGB_8888 Bitmap holding `pix`, whose bytes are RGBA in memory as a Bitmap's are */
static jobject pixmap_to_bitmap(JNIEnv *env, const tpz_pixmap *pix) {
    jobject bitmap = (*env)->CallStaticObjectMethod(env, J.bitmap, J.bitmap_create, pix->width, pix->height, J.argb_8888);
    if (!bitmap) return NULL;
    AndroidBitmapInfo info;
    void *pixels;
    if (AndroidBitmap_getInfo(env, bitmap, &info) != ANDROID_BITMAP_RESULT_SUCCESS ||
        AndroidBitmap_lockPixels(env, bitmap, &pixels) != ANDROID_BITMAP_RESULT_SUCCESS) {
        throw_status(env, TPZ_RENDER_FAILED, NULL, "Can't fill the page's bitmap");
        return NULL;
    }
    for (int32_t y = 0; y < pix->height; y++) {
        memcpy((uint8_t *)pixels + (size_t)y * info.stride, pix->samples + (size_t)y * pix->stride, (size_t)pix->width * 4);
    }
    AndroidBitmap_unlockPixels(env, bitmap);
    return bitmap;
}

/* A render's bitmap, freeing `pix`; null with an exception thrown if it failed */
static jobject rendered(JNIEnv *env, jlong ctx, tpz_status st, tpz_pixmap *pix) {
    if (st != TPZ_OK) {
        // The render context's own message: the document's belongs to its thread
        throw_status(env, st, st == TPZ_RENDER_FAILED ? tpz_render_error(CTX(ctx)) : NULL, "Can't draw this page");
        return NULL;
    }
    jobject bitmap = pixmap_to_bitmap(env, pix);
    tpz_pixmap_free(pix);
    return bitmap;
}

/* The page, or with a positive clip_w only that tile, at `scale` pixels per point */
JNIEXPORT jobject JNICALL Java_io_arrufat_trapezist_core_Native_renderPage(JNIEnv *env, jclass cls, jlong doc, jlong ctx,
                                                                           jint page, jfloat scale, jint rotation,
                                                                           jboolean dark, jint clip_x, jint clip_y, jint clip_w, jint clip_h) {
    tpz_clip clip = {clip_x, clip_y, clip_w, clip_h};
    tpz_pixmap pix;
    tpz_status st = tpz_render_page(DOC(doc), CTX(ctx), page, scale, rotation, dark, clip_w > 0 ? &clip : NULL, &pix);
    return rendered(env, ctx, st, &pix);
}

JNIEXPORT jobject JNICALL Java_io_arrufat_trapezist_core_Native_renderThumbnail(JNIEnv *env, jclass cls, jlong doc, jlong ctx,
                                                                                jint page, jint width, jint height,
                                                                                jboolean dark) {
    tpz_pixmap pix;
    tpz_status st = tpz_render_thumbnail(DOC(doc), CTX(ctx), page, width, height, dark, &pix);
    return rendered(env, ctx, st, &pix);
}

JNIEXPORT jobjectArray JNICALL Java_io_arrufat_trapezist_core_Native_outline(JNIEnv *env, jclass cls, jlong doc) {
    tpz_outline_item *items;
    int32_t n;
    tpz_status st = tpz_outline(DOC(doc), &items, &n);
    if (st != TPZ_OK) {
        throw_status(env, st, NULL, "Can't read the contents");
        return NULL;
    }
    jobjectArray array = (*env)->NewObjectArray(env, n, J.outline_item, NULL);
    for (int32_t i = 0; array && i < n; i++) {
        jstring title = cstr_to_jstring(env, items[i].title);
        if (!title) { array = NULL; break; }
        jobject item = (*env)->NewObject(env, J.outline_item, J.outline_item_new, title, items[i].page, items[i].y,
                                         items[i].depth);
        (*env)->DeleteLocalRef(env, title);
        if (!item) { array = NULL; break; }
        (*env)->SetObjectArrayElement(env, array, i, item);
        (*env)->DeleteLocalRef(env, item);
    }
    tpz_free(items);
    return array;
}

/* Returns where the bookmark went in the outline */
JNIEXPORT jint JNICALL Java_io_arrufat_trapezist_core_Native_addBookmark(JNIEnv *env, jclass cls, jlong doc, jstring title,
                                                                         jint page, jfloat y) {
    char *t = jstring_to_utf8(env, title);
    if (!t) return -1;
    int32_t index;
    tpz_status st = tpz_add_bookmark(DOC(doc), t, page, y, &index);
    free(t);
    if (st != TPZ_OK) throw_doc(env, st, doc, "Can't add the bookmark");
    return index;
}

JNIEXPORT jboolean JNICALL Java_io_arrufat_trapezist_core_Native_canEditBookmark(JNIEnv *env, jclass cls, jlong doc,
                                                                                 jint index, jint edit) {
    return tpz_can_edit_bookmark(DOC(doc), index, edit);
}

/* Returns where the bookmark went; title only renames */
JNIEXPORT jint JNICALL Java_io_arrufat_trapezist_core_Native_editBookmark(JNIEnv *env, jclass cls, jlong doc, jint index,
                                                                          jint edit, jstring title) {
    char *t = NULL;
    if (title && !(t = jstring_to_utf8(env, title))) return -1;
    int32_t at;
    tpz_status st = tpz_edit_bookmark(DOC(doc), index, edit, t, &at);
    free(t);
    if (st != TPZ_OK) throw_doc(env, st, doc, "Can't change the bookmark");
    return at;
}

/* Null when the document labels no pages */
JNIEXPORT jobjectArray JNICALL Java_io_arrufat_trapezist_core_Native_pageLabels(JNIEnv *env, jclass cls, jlong doc) {
    const char **labels;
    int32_t n;
    tpz_status st = tpz_page_labels(DOC(doc), &labels, &n);
    if (st != TPZ_OK) {
        throw_status(env, st, NULL, "Can't read the page labels");
        return NULL;
    }
    if (!labels) return NULL;
    jobjectArray array = (*env)->NewObjectArray(env, n, J.string, NULL);
    for (int32_t i = 0; array && i < n; i++) {
        if (!labels[i]) continue;
        jstring label = cstr_to_jstring(env, labels[i]);
        if (!label) { array = NULL; break; }
        (*env)->SetObjectArrayElement(env, array, i, label);
        (*env)->DeleteLocalRef(env, label);
    }
    tpz_free((void *)labels);
    return array;
}

JNIEXPORT jobjectArray JNICALL Java_io_arrufat_trapezist_core_Native_pageLinks(JNIEnv *env, jclass cls, jlong doc,
                                                                               jint page) {
    tpz_link *links;
    int32_t n;
    tpz_status st = tpz_page_links(DOC(doc), page, &links, &n);
    if (st != TPZ_OK) {
        throw_status(env, st, NULL, "Can't read the page's links");
        return NULL;
    }
    jobjectArray array = (*env)->NewObjectArray(env, n, J.link, NULL);
    for (int32_t i = 0; array && i < n; i++) {
        tpz_link *l = &links[i];
        jstring uri = NULL;
        if (l->uri && !(uri = cstr_to_jstring(env, l->uri))) { array = NULL; break; }
        jobject link = (*env)->NewObject(env, J.link, J.link_new, l->x0, l->y0, l->x1, l->y1, l->page, l->y, uri);
        if (uri) (*env)->DeleteLocalRef(env, uri);
        if (!link) { array = NULL; break; }
        (*env)->SetObjectArrayElement(env, array, i, link);
        (*env)->DeleteLocalRef(env, link);
    }
    tpz_free(links);
    return array;
}

JNIEXPORT jobjectArray JNICALL Java_io_arrufat_trapezist_core_Native_searchPage(JNIEnv *env, jclass cls, jlong doc,
                                                                                jint page, jstring query, jint flags) {
    char *q = jstring_to_utf8(env, query);
    if (!q) return NULL;
    tpz_search_match *found;
    int32_t n;
    tpz_status st = tpz_search_page(DOC(doc), page, q, (uint32_t)flags, &found, &n);
    free(q);
    if (st != TPZ_OK) {
        throw_status(env, st, NULL, "Can't search the page");
        return NULL;
    }
    jobjectArray array = (*env)->NewObjectArray(env, n, J.search_match, NULL);
    for (int32_t i = 0; array && i < n; i++) {
        tpz_search_match *m = &found[i];
        jfloatArray rects = (*env)->NewFloatArray(env, m->rect_count * 4);
        if (!rects) { array = NULL; break; }
        (*env)->SetFloatArrayRegion(env, rects, 0, m->rect_count * 4, (const jfloat *)m->rects);
        jstring context = NULL;
        jint start = 0, length = 0;
        if (m->context) {
            if (!(context = cstr_to_jstring(env, m->context))) { array = NULL; break; }
            /* Bytes become UTF-16 indices, as Kotlin counts them */
            start = utf16_length(m->context, (size_t)m->match_start);
            length = utf16_length(m->context + m->match_start, (size_t)m->match_len);
        }
        jobject match = (*env)->NewObject(env, J.search_match, J.search_match_new, page, rects, context, start, length);
        (*env)->DeleteLocalRef(env, rects);
        if (context) (*env)->DeleteLocalRef(env, context);
        if (!match) { array = NULL; break; }
        (*env)->SetObjectArrayElement(env, array, i, match);
        (*env)->DeleteLocalRef(env, match);
    }
    tpz_free(found);
    return array;
}

JNIEXPORT jboolean JNICALL Java_io_arrufat_trapezist_core_Native_textAt(JNIEnv *env, jclass cls, jlong doc, jint page,
                                                                        jfloat x, jfloat y) {
    return tpz_text_at(DOC(doc), page, x, y);
}

/* points is [ax, ay, bx, by], widened in place */
JNIEXPORT void JNICALL Java_io_arrufat_trapezist_core_Native_snapSelection(JNIEnv *env, jclass cls, jlong doc,
                                                                           jint page, jfloatArray points, jint mode) {
    jfloat p[4];
    if (!read_floats(env, points, 4, p, "Four coordinates, please")) return;
    tpz_status st = tpz_snap_selection(DOC(doc), page, &p[0], &p[1], &p[2], &p[3], (tpz_select_mode)mode);
    if (st != TPZ_OK) {
        throw_status(env, st, NULL, "Can't select there");
        return;
    }
    (*env)->SetFloatArrayRegion(env, points, 0, 4, p);
}

JNIEXPORT jfloatArray JNICALL Java_io_arrufat_trapezist_core_Native_selectionRects(JNIEnv *env, jclass cls, jlong doc,
                                                                                   jint page, jfloat ax, jfloat ay,
                                                                                   jfloat bx, jfloat by) {
    tpz_rect *rects;
    int32_t n;
    tpz_status st = tpz_selection_rects(DOC(doc), page, ax, ay, bx, by, &rects, &n);
    if (st != TPZ_OK) {
        throw_status(env, st, NULL, "Can't select there");
        return NULL;
    }
    jfloatArray array = (*env)->NewFloatArray(env, n * 4);
    if (array && n > 0) (*env)->SetFloatArrayRegion(env, array, 0, n * 4, (const jfloat *)rects);
    tpz_free(rects);
    return array;
}

JNIEXPORT jstring JNICALL Java_io_arrufat_trapezist_core_Native_selectionText(JNIEnv *env, jclass cls, jlong doc,
                                                                              jint page, jfloat ax, jfloat ay,
                                                                              jfloat bx, jfloat by) {
    char *text;
    tpz_status st = tpz_selection_text(DOC(doc), page, ax, ay, bx, by, &text);
    if (st != TPZ_OK) {
        throw_status(env, st, NULL, "Can't copy the text");
        return NULL;
    }
    jstring str = cstr_to_jstring(env, text);
    tpz_free(text);
    return str;
}

JNIEXPORT jstring JNICALL Java_io_arrufat_trapezist_core_Native_wordsFrom(JNIEnv *env, jclass cls, jlong doc, jint page,
                                                                          jfloat y) {
    char *words;
    tpz_status st = tpz_words_from(DOC(doc), page, y, &words);
    if (st != TPZ_OK) {
        throw_status(env, st, NULL, "Can't read the page");
        return NULL;
    }
    jstring str = cstr_to_jstring(env, words);
    tpz_free(words);
    return str;
}

/* [page, y] where the words are near page near, or null if nowhere near */
JNIEXPORT jfloatArray JNICALL Java_io_arrufat_trapezist_core_Native_findNear(JNIEnv *env, jclass cls, jlong doc,
                                                                             jstring words, jint near) {
    char *w = jstring_to_utf8(env, words);
    if (!w) return NULL;
    int32_t page;
    float y;
    tpz_status st = tpz_find_near(DOC(doc), w, near, &page, &y);
    free(w);
    if (st != TPZ_OK) {
        throw_status(env, st, NULL, "Can't search the document");
        return NULL;
    }
    if (page < 0) return NULL;
    jfloatArray found = (*env)->NewFloatArray(env, 2);
    if (found) {
        jfloat both[2] = {(jfloat)page, y};
        (*env)->SetFloatArrayRegion(env, found, 0, 2, both);
    }
    return found;
}

/* ---- Annotations ---- */

JNIEXPORT jobjectArray JNICALL Java_io_arrufat_trapezist_core_Native_pageAnnots(JNIEnv *env, jclass cls, jlong doc,
                                                                                jint page) {
    tpz_annot *annots;
    int32_t n;
    tpz_status st = tpz_page_annots(DOC(doc), page, &annots, &n);
    if (st != TPZ_OK) {
        throw_status(env, st, NULL, "Can't read the page's annotations");
        return NULL;
    }
    jobjectArray array = (*env)->NewObjectArray(env, n, J.annot, NULL);
    for (int32_t i = 0; array && i < n; i++) {
        tpz_annot *a = &annots[i];
        jstring contents = NULL, author = NULL;
        if ((a->contents && !(contents = cstr_to_jstring(env, a->contents))) ||
            (a->author && !(author = cstr_to_jstring(env, a->author)))) {
            array = NULL;
            break;
        }
        jobject annot = (*env)->NewObject(env, J.annot, J.annot_new, a->id, a->type, a->widget, (jboolean)a->readonly,
                                          (jboolean)a->has_color, a->rect.x0, a->rect.y0, a->rect.x1, a->rect.y1,
                                          a->color[0], a->color[1], a->color[2], a->border_width, a->font_size,
                                          contents, author, (jlong)a->modified, a->in_reply_to, a->font);
        if (contents) (*env)->DeleteLocalRef(env, contents);
        if (author) (*env)->DeleteLocalRef(env, author);
        if (!annot) { array = NULL; break; }
        (*env)->SetObjectArrayElement(env, array, i, annot);
        (*env)->DeleteLocalRef(env, annot);
    }
    tpz_free(annots);
    return array;
}

JNIEXPORT void JNICALL Java_io_arrufat_trapezist_core_Native_setAnnotAuthor(JNIEnv *env, jclass cls, jstring name) {
    char *n = jstring_to_utf8(env, name);
    if (name && !n) return;
    tpz_set_annot_author(n);
    free(n);
}

/* rects as x0, y0, x1, y1 each; returns the new annotation's id */
JNIEXPORT jint JNICALL Java_io_arrufat_trapezist_core_Native_addTextMarkup(JNIEnv *env, jclass cls, jlong doc, jint page,
                                                                           jint kind, jfloatArray rects, jfloatArray rgb) {
    float color[3];
    if (!read_rgb(env, rgb, color)) return 0;
    jsize len = rects ? (*env)->GetArrayLength(env, rects) : 0;
    jfloat *points = len ? (*env)->GetFloatArrayElements(env, rects, NULL) : NULL;
    if (len && !points) return 0;
    int32_t id;
    tpz_status st = tpz_add_text_markup(DOC(doc), page, kind, (const tpz_rect *)points, len / 4, color, &id);
    if (points) (*env)->ReleaseFloatArrayElements(env, rects, points, JNI_ABORT);
    if (st != TPZ_OK) throw_doc(env, st, doc, "Can't mark the text up");
    return id;
}

/* Returns the annotation's id, which may change */
JNIEXPORT jint JNICALL Java_io_arrufat_trapezist_core_Native_remark(JNIEnv *env, jclass cls, jlong doc, jint page,
                                                                    jint id, jint kind, jfloatArray rgb) {
    float color[3];
    if (!read_rgb(env, rgb, color)) return 0;
    int32_t changed = id;
    tpz_status st = tpz_remark(DOC(doc), page, &changed, kind, color);
    if (st != TPZ_OK) throw_doc(env, st, doc, "Can't change the markup");
    return changed;
}

JNIEXPORT void JNICALL Java_io_arrufat_trapezist_core_Native_deleteAnnot(JNIEnv *env, jclass cls, jlong doc, jint page,
                                                                         jint id) {
    tpz_status st = tpz_delete_annot(DOC(doc), page, id);
    if (st != TPZ_OK) throw_doc(env, st, doc, "Can't delete the annotation");
}

/* points as x, y pairs, strokes[i] of them in stroke i; returns the new annotation's id */
JNIEXPORT jint JNICALL Java_io_arrufat_trapezist_core_Native_addInk(JNIEnv *env, jclass cls, jlong doc, jint page,
                                                                    jintArray strokes, jfloatArray points, jfloat width,
                                                                    jfloatArray rgb, jfloat opacity) {
    float color[3];
    if (!read_rgb(env, rgb, color)) return 0;
    jsize n = (*env)->GetArrayLength(env, strokes);
    jsize len = (*env)->GetArrayLength(env, points);
    jint *counts = (*env)->GetIntArrayElements(env, strokes, NULL);
    if (!counts) return 0;
    jfloat *xy = (*env)->GetFloatArrayElements(env, points, NULL);
    if (!xy) {
        (*env)->ReleaseIntArrayElements(env, strokes, counts, JNI_ABORT);
        return 0;
    }
    int32_t id;
    tpz_status st = tpz_add_ink(DOC(doc), page, (const int32_t *)counts, n, xy, len / 2, width, color, opacity, &id);
    (*env)->ReleaseFloatArrayElements(env, points, xy, JNI_ABORT);
    (*env)->ReleaseIntArrayElements(env, strokes, counts, JNI_ABORT);
    if (st != TPZ_OK) throw_doc(env, st, doc, "Can't add the drawing");
    return id;
}

/* rgb null keeps the color, width 0 the stroke */
JNIEXPORT void JNICALL Java_io_arrufat_trapezist_core_Native_setAnnotStyle(JNIEnv *env, jclass cls, jlong doc, jint page,
                                                                           jint id, jfloatArray rgb, jfloat width) {
    float color[3];
    if (rgb && !read_rgb(env, rgb, color)) return;
    tpz_status st = tpz_set_annot_style(DOC(doc), page, id, rgb ? color : NULL, width);
    if (st != TPZ_OK) throw_doc(env, st, doc, "Can't change the annotation");
}

/* Returns the new note's id */
JNIEXPORT jint JNICALL Java_io_arrufat_trapezist_core_Native_addNote(JNIEnv *env, jclass cls, jlong doc, jint page, jfloat x,
                                                                     jfloat y, jfloatArray rgb, jstring text) {
    float color[3];
    if (!read_rgb(env, rgb, color)) return 0;
    char *t = jstring_to_utf8(env, text);
    if (!t) return 0;
    int32_t id;
    tpz_status st = tpz_add_note(DOC(doc), page, x, y, color, t, &id);
    free(t);
    if (st != TPZ_OK) throw_doc(env, st, doc, "Can't add the note");
    return id;
}

JNIEXPORT void JNICALL Java_io_arrufat_trapezist_core_Native_setAnnotContents(JNIEnv *env, jclass cls, jlong doc, jint page,
                                                                              jint id, jstring text) {
    char *t = jstring_to_utf8(env, text);
    if (!t) return;
    tpz_status st = tpz_set_annot_contents(DOC(doc), page, id, t);
    free(t);
    if (st != TPZ_OK) throw_doc(env, st, doc, "Can't change the note");
}

/* Returns the reply's id */
JNIEXPORT jint JNICALL Java_io_arrufat_trapezist_core_Native_addReply(JNIEnv *env, jclass cls, jlong doc, jint page,
                                                                      jint parent, jstring text) {
    char *t = jstring_to_utf8(env, text);
    if (!t) return 0;
    int32_t id;
    tpz_status st = tpz_add_reply(DOC(doc), page, parent, t, &id);
    free(t);
    if (st != TPZ_OK) throw_doc(env, st, doc, "Can't add the reply");
    return id;
}

/* Returns the new free text's id */
JNIEXPORT jint JNICALL Java_io_arrufat_trapezist_core_Native_addFreeText(JNIEnv *env, jclass cls, jlong doc, jint page,
                                                                         jfloat x, jfloat y, jstring text, jint font,
                                                                         jfloat size, jfloatArray rgb) {
    float color[3];
    if (!read_rgb(env, rgb, color)) return 0;
    char *t = jstring_to_utf8(env, text);
    if (!t) return 0;
    int32_t id;
    tpz_status st = tpz_add_free_text(DOC(doc), page, x, y, t, font, size, color, &id);
    free(t);
    if (st != TPZ_OK) throw_doc(env, st, doc, "Can't add the text");
    return id;
}

JNIEXPORT void JNICALL Java_io_arrufat_trapezist_core_Native_updateFreeText(JNIEnv *env, jclass cls, jlong doc, jint page,
                                                                            jint id, jstring text, jint font, jfloat size,
                                                                            jfloatArray rgb) {
    float color[3];
    if (!read_rgb(env, rgb, color)) return;
    char *t = jstring_to_utf8(env, text);
    if (!t) return;
    tpz_status st = tpz_update_free_text(DOC(doc), page, id, t, font, size, color);
    free(t);
    if (st != TPZ_OK) throw_doc(env, st, doc, "Can't change the text");
}

JNIEXPORT void JNICALL Java_io_arrufat_trapezist_core_Native_toggleWidget(JNIEnv *env, jclass cls, jlong doc, jint page,
                                                                          jint id) {
    tpz_status st = tpz_toggle_widget(DOC(doc), page, id);
    if (st != TPZ_OK) throw_doc(env, st, doc, "Can't change the field");
}

JNIEXPORT void JNICALL Java_io_arrufat_trapezist_core_Native_setTextWidgetValue(JNIEnv *env, jclass cls, jlong doc,
                                                                                jint page, jint id, jstring text) {
    char *t = jstring_to_utf8(env, text);
    if (!t) return;
    tpz_status st = tpz_set_text_widget_value(DOC(doc), page, id, t);
    free(t);
    if (st != TPZ_OK) throw_doc(env, st, doc, "Can't fill the field in");
}

JNIEXPORT jint JNICALL Java_io_arrufat_trapezist_core_Native_addSignature(JNIEnv *env, jclass cls, jlong doc, jint page,
                                                                          jstring path, jfloat x, jfloat y, jfloat max_w,
                                                                          jfloat max_h) {
    char *p = jstring_to_utf8(env, path);
    if (!p) return 0;
    int32_t id;
    tpz_status st = tpz_add_signature(DOC(doc), page, p, x, y, max_w, max_h, &id);
    free(p);
    if (st != TPZ_OK) throw_doc(env, st, doc, "Can't add the signature");
    return id;
}

JNIEXPORT void JNICALL Java_io_arrufat_trapezist_core_Native_transformAnnot(JNIEnv *env, jclass cls, jlong doc, jint page,
                                                                           jint id, jfloatArray matrix,
                                                                           jfloat border_scale) {
    float m[6];
    if (!read_floats(env, matrix, 6, m, "A matrix has six numbers")) return;
    tpz_status st = tpz_transform_annot(DOC(doc), page, id, m, border_scale);
    if (st != TPZ_OK) throw_doc(env, st, doc, "Can't move the annotation");
}

JNIEXPORT jint JNICALL Java_io_arrufat_trapezist_core_Native_addImage(JNIEnv *env, jclass cls, jlong doc, jint page,
                                                                      jbyteArray image, jfloat x, jfloat y, jfloat max_w,
                                                                      jfloat max_h) {
    jsize len = image ? (*env)->GetArrayLength(env, image) : 0;
    jbyte *bytes = len ? (*env)->GetByteArrayElements(env, image, NULL) : NULL;
    if (len && !bytes) return 0;
    int32_t id = 0;
    tpz_status st = bytes ? tpz_add_image_stamp_memory(DOC(doc), page, (const uint8_t *)bytes, (size_t)len, x, y, max_w, max_h, &id)
                          : TPZ_INVALID_ARGUMENT;
    if (bytes) (*env)->ReleaseByteArrayElements(env, image, bytes, JNI_ABORT);
    if (st != TPZ_OK) throw_doc(env, st, doc, "Can't add the picture");
    return id;
}

JNIEXPORT jint JNICALL Java_io_arrufat_trapezist_core_Native_addShape(JNIEnv *env, jclass cls, jlong doc, jint page,
                                                                      jint shape, jfloat ax, jfloat ay, jfloat bx, jfloat by,
                                                                      jfloatArray rgb, jfloat width) {
    float color[3];
    if (!read_rgb(env, rgb, color)) return 0;
    int32_t id;
    tpz_status st = tpz_add_shape(DOC(doc), page, shape, ax, ay, bx, by, color, width, &id);
    if (st != TPZ_OK) throw_doc(env, st, doc, "Can't draw the shape");
    return id;
}

/* rects: x0, y0, x1, y1 each; rgb null for black */
JNIEXPORT jint JNICALL Java_io_arrufat_trapezist_core_Native_addRedaction(JNIEnv *env, jclass cls, jlong doc, jint page,
                                                                          jfloatArray rects, jfloatArray rgb,
                                                                          jstring text) {
    float color[3];
    if (rgb && !read_rgb(env, rgb, color)) return 0;
    char *t = jstring_to_utf8(env, text);
    if (!t) return 0;
    jsize len = rects ? (*env)->GetArrayLength(env, rects) : 0;
    jfloat *r = len ? (*env)->GetFloatArrayElements(env, rects, NULL) : NULL;
    if (len && !r) {
        free(t);
        return 0;
    }
    int32_t id = 0;
    tpz_status st = tpz_add_redaction(DOC(doc), page, (const tpz_rect *)r, len / 4, rgb ? color : NULL, t, &id);
    if (r) (*env)->ReleaseFloatArrayElements(env, rects, r, JNI_ABORT);
    free(t);
    if (st != TPZ_OK) throw_doc(env, st, doc, "Can't mark for redaction");
    return id;
}

JNIEXPORT jboolean JNICALL Java_io_arrufat_trapezist_core_Native_hasRedactions(JNIEnv *env, jclass cls, jlong doc) {
    return tpz_has_redactions(DOC(doc));
}

JNIEXPORT jint JNICALL Java_io_arrufat_trapezist_core_Native_applyRedactions(JNIEnv *env, jclass cls, jlong doc) {
    int32_t pages = 0;
    tpz_status st = tpz_apply_redactions(DOC(doc), &pages);
    if (st != TPZ_OK) throw_doc(env, st, doc, "Can't apply the redactions");
    return pages;
}

/* ---- Pages ---- */

typedef tpz_status (*pages_edit)(tpz_document *doc, const int32_t *pages, int32_t count, int32_t arg);

static tpz_status delete_pages(tpz_document *doc, const int32_t *pages, int32_t count, int32_t unused) {
    (void)unused;
    return tpz_delete_pages(doc, pages, count);
}

/* `edit` over the pages in `pages`; false, with an exception thrown, if it failed */
static bool edit_pages(JNIEnv *env, jlong doc, jintArray pages, pages_edit edit, int32_t arg, const char *fallback) {
    jsize n = pages ? (*env)->GetArrayLength(env, pages) : 0;
    jint *list = pages ? (*env)->GetIntArrayElements(env, pages, NULL) : NULL;
    if (pages && !list) return false;
    tpz_status st = edit(DOC(doc), (const int32_t *)list, n, arg);
    if (list) (*env)->ReleaseIntArrayElements(env, pages, list, JNI_ABORT);
    if (st != TPZ_OK) throw_doc(env, st, doc, fallback);
    return st == TPZ_OK;
}

JNIEXPORT void JNICALL Java_io_arrufat_trapezist_core_Native_deletePages(JNIEnv *env, jclass cls, jlong doc,
                                                                         jintArray pages) {
    edit_pages(env, doc, pages, delete_pages, 0, "Can't delete the pages");
}

JNIEXPORT void JNICALL Java_io_arrufat_trapezist_core_Native_movePages(JNIEnv *env, jclass cls, jlong doc,
                                                                       jintArray pages, jint before) {
    edit_pages(env, doc, pages, tpz_move_pages, before, "Can't move the pages");
}

JNIEXPORT void JNICALL Java_io_arrufat_trapezist_core_Native_rotatePages(JNIEnv *env, jclass cls, jlong doc,
                                                                         jintArray pages, jint degrees) {
    edit_pages(env, doc, pages, tpz_rotate_pages, degrees, "Can't turn the pages");
}

JNIEXPORT void JNICALL Java_io_arrufat_trapezist_core_Native_cropPages(JNIEnv *env, jclass cls, jlong doc,
                                                                       jintArray pages, jfloat margin, jboolean to_content,
                                                                       jboolean same_size) {
    jsize n = pages ? (*env)->GetArrayLength(env, pages) : 0;
    jint *list = pages ? (*env)->GetIntArrayElements(env, pages, NULL) : NULL;
    if (pages && !list) return;
    tpz_status st = tpz_crop_pages(DOC(doc), (const int32_t *)list, n, margin, to_content, same_size);
    if (list) (*env)->ReleaseIntArrayElements(env, pages, list, JNI_ABORT);
    if (st != TPZ_OK) throw_doc(env, st, doc, "Can't crop the pages");
}

/* How many times query occurs on each of pages, as many counts */
JNIEXPORT jintArray JNICALL Java_io_arrufat_trapezist_core_Native_countMatches(JNIEnv *env, jclass cls, jlong doc,
                                                                            jstring query, jint flags, jintArray pages) {
    char *q = jstring_to_utf8(env, query);
    if (!q) return NULL;
    jsize n = (*env)->GetArrayLength(env, pages);
    jint *list = (*env)->GetIntArrayElements(env, pages, NULL);
    jint *counts = n > 0 ? malloc(n * sizeof *counts) : NULL;
    jintArray out = NULL;
    if (list && (n == 0 || counts)) {
        tpz_status st = tpz_count_matches(DOC(doc), q, (uint32_t)flags, (const int32_t *)list, n, (int32_t *)counts);
        if (st != TPZ_OK) {
            throw_doc(env, st, doc, "Can't search the pages");
        } else if ((out = (*env)->NewIntArray(env, n)) && n > 0) {
            (*env)->SetIntArrayRegion(env, out, 0, n, counts);
        }
    }
    if (list) (*env)->ReleaseIntArrayElements(env, pages, list, JNI_ABORT);
    free(counts);
    free(q);
    return out;
}

JNIEXPORT jbooleanArray JNICALL Java_io_arrufat_trapezist_core_Native_croppedPages(JNIEnv *env, jclass cls, jlong doc) {
    bool *cropped;
    tpz_status st = tpz_cropped_pages(DOC(doc), &cropped);
    if (st != TPZ_OK) {
        throw_doc(env, st, doc, "Can't read the crops");
        return NULL;
    }
    jsize n = tpz_page_count(DOC(doc));
    jbooleanArray array = (*env)->NewBooleanArray(env, n);
    jboolean *flags = n > 0 ? malloc(n * sizeof *flags) : NULL;
    if (array && flags) {
        for (jsize i = 0; i < n; i++) flags[i] = cropped[i];
        (*env)->SetBooleanArrayRegion(env, array, 0, n, flags);
    }
    free(flags);
    tpz_free(cropped);
    return array;
}

JNIEXPORT jobjectArray JNICALL Java_io_arrufat_trapezist_core_Native_layers(JNIEnv *env, jclass cls, jlong doc) {
    tpz_layer *items;
    int32_t n;
    tpz_status st = tpz_layers(DOC(doc), &items, &n);
    if (st != TPZ_OK) {
        throw_doc(env, st, doc, "Can't read the layers");
        return NULL;
    }
    jobjectArray layers = (*env)->NewObjectArray(env, n, J.layer, NULL);
    for (int32_t i = 0; layers && i < n; i++) {
        jstring text = cstr_to_jstring(env, items[i].text);
        jobject layer = text ? (*env)->NewObject(env, J.layer, J.layer_new, text, items[i].depth, items[i].kind,
                                                 (jboolean)items[i].shown, (jboolean)items[i].locked)
                             : NULL;
        if (text) (*env)->DeleteLocalRef(env, text);
        if (!layer) { layers = NULL; break; }
        (*env)->SetObjectArrayElement(env, layers, i, layer);
        (*env)->DeleteLocalRef(env, layer);
    }
    tpz_free(items);
    return layers;
}

JNIEXPORT void JNICALL Java_io_arrufat_trapezist_core_Native_toggleLayer(JNIEnv *env, jclass cls, jlong doc, jint index) {
    tpz_status st = tpz_toggle_layer(DOC(doc), index);
    if (st != TPZ_OK) throw_doc(env, st, doc, "Can't show or hide the layer");
}

JNIEXPORT void JNICALL Java_io_arrufat_trapezist_core_Native_setMetadata(JNIEnv *env, jclass cls, jlong doc, jstring key,
                                                                         jstring value) {
    char *k = jstring_to_utf8(env, key);
    char *v = jstring_to_utf8(env, value);
    if (k && v) {
        tpz_status st = tpz_set_metadata(DOC(doc), k, v);
        if (st != TPZ_OK) throw_doc(env, st, doc, "Can't change the properties");
    }
    free(k);
    free(v);
}

/* Returns how many pages went in */
JNIEXPORT jint JNICALL Java_io_arrufat_trapezist_core_Native_insertFile(JNIEnv *env, jclass cls, jlong doc, jint at,
                                                                        jstring path) {
    char *p = jstring_to_utf8(env, path);
    if (!p) return 0;
    int32_t inserted;
    tpz_status st = tpz_insert_file(DOC(doc), at, p, &inserted);
    free(p);
    if (st != TPZ_OK) throw_doc(env, st, doc, "Can't insert the pages");
    return inserted;
}

JNIEXPORT void JNICALL Java_io_arrufat_trapezist_core_Native_extractPages(JNIEnv *env, jclass cls, jlong doc,
                                                                          jintArray pages, jstring path) {
    char *p = jstring_to_utf8(env, path);
    if (!p) return;
    jsize n = pages ? (*env)->GetArrayLength(env, pages) : 0;
    jint *list = pages ? (*env)->GetIntArrayElements(env, pages, NULL) : NULL;
    if (pages && !list) {
        free(p);
        return;
    }
    tpz_status st = tpz_extract_pages(DOC(doc), (const int32_t *)list, n, p);
    if (list) (*env)->ReleaseIntArrayElements(env, pages, list, JNI_ABORT);
    free(p);
    if (st != TPZ_OK) throw_doc(env, st, doc, "Can't write the pages");
}

/* flags: 1 flatten annotations, 2 flatten fields, 4 redraw fields, 8 deny printing,
 * 16 deny copying, 32 deny editing. Throws with MuPDF's message on failure. */
JNIEXPORT void JNICALL Java_io_arrufat_trapezist_core_Native_rewrite(JNIEnv *env, jclass cls, jstring src, jstring password,
                                                                     jstring dst, jint compress, jint flags, jint mode,
                                                                     jstring user, jstring owner) {
    char *s = jstring_to_utf8(env, src);
    char *d = jstring_to_utf8(env, dst);
    char *pw = jstring_to_utf8(env, password);
    char *u = jstring_to_utf8(env, user);
    char *o = jstring_to_utf8(env, owner);
    if (s && d && !(*env)->ExceptionCheck(env)) {
        tpz_rewrite_options opts = {
            .compress = compress,
            .flatten_annots = flags & 1,
            .flatten_fields = flags & 2,
            .redraw_fields = flags & 4,
            .password = mode,
            .user_password = u,
            .owner_password = o,
            .deny_print = flags & 8,
            .deny_copy = flags & 16,
            .deny_edit = flags & 32,
        };
        char err[256];
        tpz_status st = tpz_rewrite(s, pw, d, &opts, err, sizeof err);
        if (st != TPZ_OK) throw_status(env, st, err, "Can't write the PDF");
    }
    free(s);
    free(d);
    free_secret(pw);
    free_secret(u);
    free_secret(o);
}

JNIEXPORT jboolean JNICALL Java_io_arrufat_trapezist_core_Native_canUndo(JNIEnv *env, jclass cls, jlong doc) {
    return tpz_can_undo(DOC(doc));
}

JNIEXPORT jboolean JNICALL Java_io_arrufat_trapezist_core_Native_canRedo(JNIEnv *env, jclass cls, jlong doc) {
    return tpz_can_redo(DOC(doc));
}

/* [kind, page] of what changed */
static jintArray changed_array(JNIEnv *env, tpz_changed c) {
    jintArray array = (*env)->NewIntArray(env, 2);
    if (array) {
        jint both[2] = {c.kind, c.page};
        (*env)->SetIntArrayRegion(env, array, 0, 2, both);
    }
    return array;
}

JNIEXPORT jintArray JNICALL Java_io_arrufat_trapezist_core_Native_undo(JNIEnv *env, jclass cls, jlong doc) {
    tpz_changed c;
    tpz_status st = tpz_undo(DOC(doc), &c);
    if (st != TPZ_OK) {
        throw_doc(env, st, doc, "Can't undo");
        return NULL;
    }
    return changed_array(env, c);
}

JNIEXPORT jintArray JNICALL Java_io_arrufat_trapezist_core_Native_redo(JNIEnv *env, jclass cls, jlong doc) {
    tpz_changed c;
    tpz_status st = tpz_redo(DOC(doc), &c);
    if (st != TPZ_OK) {
        throw_doc(env, st, doc, "Can't redo");
        return NULL;
    }
    return changed_array(env, c);
}

/* ---- Saving ---- */

JNIEXPORT jboolean JNICALL Java_io_arrufat_trapezist_core_Native_canSaveIncrementally(JNIEnv *env, jclass cls,
                                                                                      jlong doc) {
    return tpz_can_save_incrementally(DOC(doc));
}

JNIEXPORT void JNICALL Java_io_arrufat_trapezist_core_Native_save(JNIEnv *env, jclass cls, jlong doc, jstring path,
                                                                  jboolean incremental) {
    char *p = jstring_to_utf8(env, path);
    if (!p) return;
    tpz_status st = tpz_save(DOC(doc), p, incremental);
    free(p);
    if (st != TPZ_OK) throw_doc(env, st, doc, "Can't save the PDF");
}

JNIEXPORT jboolean JNICALL Java_io_arrufat_trapezist_core_Native_isPdf(JNIEnv *env, jclass cls, jlong doc) {
    return tpz_is_pdf(DOC(doc));
}
