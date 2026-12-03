#include "mupdf_shim.h"

#include <mupdf/fitz.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef struct ZpdfLocks {
    pthread_mutex_t mutexes[FZ_LOCK_MAX];
    fz_locks_context fz_locks;
} ZpdfLocks;

struct ZpdfContext {
    fz_context *fz;
    ZpdfLocks *locks; /* Non-NULL and owned only on the root context */
};

struct ZpdfDoc {
    fz_document *doc;
    pthread_mutex_t doc_mutex;
    int page_count;
};

static void lock_mutex(void *user, int lock) {
    ZpdfLocks *locks = (ZpdfLocks *)user;
    pthread_mutex_lock(&locks->mutexes[lock]);
}

static void unlock_mutex(void *user, int lock) {
    ZpdfLocks *locks = (ZpdfLocks *)user;
    pthread_mutex_unlock(&locks->mutexes[lock]);
}

static void noop_warning_cb(void *user, const char *message) {
    (void)user;
    (void)message;
}

static void noop_error_cb(void *user, const char *message) {
    (void)user;
    (void)message;
}

static void write_err(char *err_buf, size_t err_len, const char *msg) {
    if (!err_buf || err_len == 0) return;
    if (!msg) msg = "unknown mupdf error";
    snprintf(err_buf, err_len, "%s", msg);
}

ZpdfContext *zpdf_context_new(size_t max_store_bytes) {
    ZpdfContext *ctx = (ZpdfContext *)calloc(1, sizeof(ZpdfContext));
    if (!ctx) return NULL;

    ZpdfLocks *locks = (ZpdfLocks *)calloc(1, sizeof(ZpdfLocks));
    if (!locks) {
        free(ctx);
        return NULL;
    }

    for (int i = 0; i < FZ_LOCK_MAX; i++) {
        pthread_mutex_init(&locks->mutexes[i], NULL);
    }
    locks->fz_locks.user = locks;
    locks->fz_locks.lock = lock_mutex;
    locks->fz_locks.unlock = unlock_mutex;

    size_t store = max_store_bytes > 0 ? max_store_bytes : (size_t)FZ_STORE_DEFAULT;
    ctx->fz = fz_new_context(NULL, &locks->fz_locks, store);
    if (!ctx->fz) {
        for (int i = 0; i < FZ_LOCK_MAX; i++) {
            pthread_mutex_destroy(&locks->mutexes[i]);
        }
        free(locks);
        free(ctx);
        return NULL;
    }

    ctx->locks = locks;
    fz_set_warning_callback(ctx->fz, noop_warning_cb, NULL);
    fz_set_error_callback(ctx->fz, noop_error_cb, NULL);

    fz_try(ctx->fz) {
        fz_register_document_handlers(ctx->fz);
    } fz_catch(ctx->fz) {
        fz_drop_context(ctx->fz);
        for (int i = 0; i < FZ_LOCK_MAX; i++) {
            pthread_mutex_destroy(&locks->mutexes[i]);
        }
        free(locks);
        free(ctx);
        return NULL;
    }

    return ctx;
}

ZpdfContext *zpdf_context_clone(ZpdfContext *root) {
    if (!root || !root->fz) return NULL;
    ZpdfContext *clone = (ZpdfContext *)calloc(1, sizeof(ZpdfContext));
    if (!clone) return NULL;

    clone->fz = fz_clone_context(root->fz);
    if (!clone->fz) {
        free(clone);
        return NULL;
    }
    clone->locks = NULL; /* Borrowed from root */
    fz_set_warning_callback(clone->fz, noop_warning_cb, NULL);
    fz_set_error_callback(clone->fz, noop_error_cb, NULL);
    return clone;
}

void zpdf_context_free(ZpdfContext *ctx) {
    if (!ctx) return;
    if (ctx->fz) {
        fz_drop_context(ctx->fz);
    }
    if (ctx->locks) {
        for (int i = 0; i < FZ_LOCK_MAX; i++) {
            pthread_mutex_destroy(&ctx->locks->mutexes[i]);
        }
        free(ctx->locks);
    }
    free(ctx);
}

ZpdfDoc *zpdf_doc_open(ZpdfContext *ctx, const char *path, char *err_buf, size_t err_len) {
    if (!ctx || !ctx->fz || !path) {
        write_err(err_buf, err_len, "invalid arguments to zpdf_doc_open");
        return NULL;
    }

    fz_document *fz_doc = NULL;
    int page_count = 0;
    int needs_pw = 0;

    fz_var(fz_doc);
    fz_try(ctx->fz) {
        fz_doc = fz_open_document(ctx->fz, path);
        needs_pw = fz_needs_password(ctx->fz, fz_doc);
        if (!needs_pw) {
            page_count = fz_count_pages(ctx->fz, fz_doc);
        }
    } fz_catch(ctx->fz) {
        write_err(err_buf, err_len, fz_caught_message(ctx->fz));
        if (fz_doc) {
            fz_drop_document(ctx->fz, fz_doc);
        }
        return NULL;
    }

    if (needs_pw) {
        fz_drop_document(ctx->fz, fz_doc);
        write_err(err_buf, err_len, "Document is password-protected");
        return NULL;
    }

    ZpdfDoc *doc = (ZpdfDoc *)calloc(1, sizeof(ZpdfDoc));
    if (!doc) {
        fz_drop_document(ctx->fz, fz_doc);
        write_err(err_buf, err_len, "out of memory");
        return NULL;
    }

    doc->doc = fz_doc;
    doc->page_count = page_count;
    pthread_mutex_init(&doc->doc_mutex, NULL);
    return doc;
}

void zpdf_doc_close(ZpdfContext *ctx, ZpdfDoc *doc) {
    if (!doc) return;
    if (ctx && ctx->fz && doc->doc) {
        fz_drop_document(ctx->fz, doc->doc);
    }
    pthread_mutex_destroy(&doc->doc_mutex);
    free(doc);
}

int zpdf_doc_page_count(const ZpdfDoc *doc) {
    return doc ? doc->page_count : 0;
}

int zpdf_doc_load_page_sizes(
    ZpdfContext *ctx,
    ZpdfDoc *doc,
    float *out_widths_pt,
    float *out_heights_pt,
    int count,
    char *err_buf,
    size_t err_len
) {
    if (!ctx || !ctx->fz || !doc || !doc->doc || !out_widths_pt || !out_heights_pt) {
        write_err(err_buf, err_len, "invalid arguments");
        return -1;
    }

    int limit = count < doc->page_count ? count : doc->page_count;
    pthread_mutex_lock(&doc->doc_mutex);

    int status = 0;
    for (int i = 0; i < limit; i++) {
        fz_page *page = NULL;
        fz_var(page);
        fz_try(ctx->fz) {
            page = fz_load_page(ctx->fz, doc->doc, i);
            fz_rect r = fz_bound_page(ctx->fz, page);
            float w = r.x1 - r.x0;
            float h = r.y1 - r.y0;
            out_widths_pt[i] = w > 1.0f ? w : 612.0f;
            out_heights_pt[i] = h > 1.0f ? h : 792.0f;
        } fz_always(ctx->fz) {
            if (page) fz_drop_page(ctx->fz, page);
        } fz_catch(ctx->fz) {
            write_err(err_buf, err_len, fz_caught_message(ctx->fz));
            status = -1;
        }
        if (status != 0) break;
    }

    pthread_mutex_unlock(&doc->doc_mutex);
    return status;
}

ZpdfDisplayList *zpdf_doc_new_display_list(
    ZpdfContext *ctx,
    ZpdfDoc *doc,
    int page_num,
    char *err_buf,
    size_t err_len
) {
    if (!ctx || !ctx->fz || !doc || !doc->doc) {
        write_err(err_buf, err_len, "invalid arguments");
        return NULL;
    }
    if (page_num < 0 || page_num >= doc->page_count) {
        write_err(err_buf, err_len, "page index out of range");
        return NULL;
    }

    fz_display_list *dl = NULL;
    pthread_mutex_lock(&doc->doc_mutex);

    fz_var(dl);
    fz_try(ctx->fz) {
        dl = fz_new_display_list_from_page_number(ctx->fz, doc->doc, page_num);
    } fz_catch(ctx->fz) {
        write_err(err_buf, err_len, fz_caught_message(ctx->fz));
        dl = NULL;
    }

    pthread_mutex_unlock(&doc->doc_mutex);
    return dl;
}

ZpdfDisplayList *zpdf_display_list_keep(ZpdfContext *ctx, ZpdfDisplayList *dl) {
    if (!ctx || !ctx->fz || !dl) return NULL;
    return fz_keep_display_list(ctx->fz, dl);
}

void zpdf_display_list_drop(ZpdfContext *ctx, ZpdfDisplayList *dl) {
    if (!ctx || !ctx->fz || !dl) return;
    fz_drop_display_list(ctx->fz, dl);
}

int zpdf_render_display_list(
    ZpdfContext *ctx,
    ZpdfDisplayList *dl,
    float scale,
    int rotation_deg,
    ZpdfPixmap *out_pix,
    char *err_buf,
    size_t err_len
) {
    if (!ctx || !ctx->fz || !dl || !out_pix || scale <= 0.0f) {
        write_err(err_buf, err_len, "invalid render arguments");
        return -1;
    }

    memset(out_pix, 0, sizeof(*out_pix));

    fz_pixmap *pix = NULL;
    fz_device *dev = NULL;
    uint8_t *buf = NULL;
    int status = 0;

    fz_var(pix);
    fz_var(dev);
    fz_var(buf);

    fz_try(ctx->fz) {
        fz_matrix ctm = fz_pre_rotate(fz_scale(scale, scale), (float)rotation_deg);
        fz_rect bounds = fz_transform_rect(fz_bound_display_list(ctx->fz, dl), ctm);
        fz_irect bbox = fz_round_rect(bounds);

        int w = bbox.x1 - bbox.x0;
        int h = bbox.y1 - bbox.y0;
        if (w < 1) { bbox.x1 = bbox.x0 + 1; w = 1; }
        if (h < 1) { bbox.y1 = bbox.y0 + 1; h = 1; }

        /* Guard against absurd texture dimensions (>16384px) */
        const int max_dim = 16384;
        if (w > max_dim || h > max_dim) {
            float clamp_factor = (float)max_dim / (float)(w > h ? w : h);
            ctm = fz_post_scale(ctm, clamp_factor, clamp_factor);
            bounds = fz_transform_rect(fz_bound_display_list(ctx->fz, dl), ctm);
            bbox = fz_round_rect(bounds);
            w = bbox.x1 - bbox.x0;
            h = bbox.y1 - bbox.y0;
            if (w < 1) { bbox.x1 = bbox.x0 + 1; w = 1; }
            if (h < 1) { bbox.y1 = bbox.y0 + 1; h = 1; }
        }

        /* alpha = 1 produces 4 bytes per pixel (RGBA8888), matching GDK_MEMORY_R8G8B8A8 */
        pix = fz_new_pixmap_with_bbox(ctx->fz, fz_device_rgb(ctx->fz), bbox, NULL, 1);
        fz_clear_pixmap_with_value(ctx->fz, pix, 255);

        dev = fz_new_draw_device(ctx->fz, fz_identity, pix);
        fz_run_display_list(ctx->fz, dl, dev, ctm, fz_infinite_rect, NULL);
        fz_close_device(ctx->fz, dev);
        fz_drop_device(ctx->fz, dev);
        dev = NULL;

        int pix_w = fz_pixmap_width(ctx->fz, pix);
        int pix_h = fz_pixmap_height(ctx->fz, pix);
        int stride = fz_pixmap_stride(ctx->fz, pix);
        size_t total_bytes = (size_t)stride * (size_t)pix_h;

        buf = (uint8_t *)malloc(total_bytes);
        if (!buf) {
            fz_throw(ctx->fz, FZ_ERROR_SYSTEM, "failed to allocate pixmap buffer");
        }
        memcpy(buf, fz_pixmap_samples(ctx->fz, pix), total_bytes);

        out_pix->samples = buf;
        out_pix->len = total_bytes;
        out_pix->width = pix_w;
        out_pix->height = pix_h;
        out_pix->stride = stride;
        buf = NULL; /* Ownership transferred to out_pix */
    } fz_always(ctx->fz) {
        if (dev) fz_drop_device(ctx->fz, dev);
        if (pix) fz_drop_pixmap(ctx->fz, pix);
        if (buf) free(buf);
    } fz_catch(ctx->fz) {
        write_err(err_buf, err_len, fz_caught_message(ctx->fz));
        status = -1;
    }

    return status;
}

void zpdf_samples_free(void *samples) {
    free(samples);
}
