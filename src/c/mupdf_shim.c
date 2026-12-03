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
    int cached_stext_page_num;
    fz_stext_page *cached_stext;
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

ZpdfDoc *zpdf_doc_open(
    ZpdfContext *ctx,
    const char *path,
    const char *password,
    int *out_needs_password,
    char *err_buf,
    size_t err_len
) {
    if (out_needs_password) *out_needs_password = 0;
    if (!ctx || !ctx->fz || !path) {
        write_err(err_buf, err_len, "invalid arguments to zpdf_doc_open");
        return NULL;
    }

    fz_document *fz_doc = NULL;
    int page_count = 0;
    int needs_pw = 0;
    int auth_ok = 1;

    fz_var(fz_doc);
    fz_try(ctx->fz) {
        fz_doc = fz_open_document(ctx->fz, path);
        needs_pw = fz_needs_password(ctx->fz, fz_doc);
        if (needs_pw) {
            if (password && fz_authenticate_password(ctx->fz, fz_doc, password)) {
                auth_ok = 1;
                page_count = fz_count_pages(ctx->fz, fz_doc);
            } else {
                auth_ok = 0;
            }
        } else {
            page_count = fz_count_pages(ctx->fz, fz_doc);
        }
    } fz_catch(ctx->fz) {
        write_err(err_buf, err_len, fz_caught_message(ctx->fz));
        if (fz_doc) {
            fz_drop_document(ctx->fz, fz_doc);
        }
        return NULL;
    }

    if (needs_pw && !auth_ok) {
        fz_drop_document(ctx->fz, fz_doc);
        if (out_needs_password) *out_needs_password = 1;
        write_err(err_buf, err_len, password ? "Incorrect password" : "Document is password-protected");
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
    doc->cached_stext_page_num = -1;
    doc->cached_stext = NULL;
    pthread_mutex_init(&doc->doc_mutex, NULL);
    return doc;
}

void zpdf_doc_close(ZpdfContext *ctx, ZpdfDoc *doc) {
    if (!doc) return;
    if (ctx && ctx->fz) {
        if (doc->cached_stext) {
            fz_drop_stext_page(ctx->fz, doc->cached_stext);
            doc->cached_stext = NULL;
        }
        if (doc->doc) {
            fz_drop_document(ctx->fz, doc->doc);
        }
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

static void apply_dark_recolor(uint8_t *rgba, int width, int height, int stride) {
    /* Soft dark charcoal paper (#1e1e22) and warm off-white ink (#e8e8e4) */
    const int bg_r = 30, bg_g = 30, bg_b = 34;
    const int span_r = 232 - bg_r;
    const int span_g = 232 - bg_g;
    const int span_b = 228 - bg_b;

    for (int y = 0; y < height; y++) {
        uint8_t *row = rgba + (size_t)y * (size_t)stride;
        for (int x = 0; x < width; x++) {
            uint8_t *p = row + (size_t)x * 4;
            int r = p[0];
            int g = p[1];
            int b = p[2];
            /* Hue-preserving luminance inversion */
            int lum = (77 * r + 150 * g + 29 * b) >> 8;
            int delta = (255 - lum) - lum;
            int nr = r + delta;
            int ng = g + delta;
            int nb = b + delta;
            if (nr < 0) nr = 0; else if (nr > 255) nr = 255;
            if (ng < 0) ng = 0; else if (ng > 255) ng = 255;
            if (nb < 0) nb = 0; else if (nb > 255) nb = 255;

            p[0] = (uint8_t)(bg_r + ((nr * span_r) >> 8));
            p[1] = (uint8_t)(bg_g + ((ng * span_g) >> 8));
            p[2] = (uint8_t)(bg_b + ((nb * span_b) >> 8));
        }
    }
}

int zpdf_render_display_list(
    ZpdfContext *ctx,
    ZpdfDisplayList *dl,
    float scale,
    int rotation_deg,
    int recolor_dark,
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
        if (recolor_dark) {
            apply_dark_recolor(buf, pix_w, pix_h, stride);
        }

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

/* ---- Outline (TOC) ---- */

static char *dup_cstr(const char *s) {
    if (!s) return NULL;
    size_t len = strlen(s);
    char *copy = (char *)malloc(len + 1);
    if (!copy) return NULL;
    memcpy(copy, s, len + 1);
    return copy;
}

typedef struct OutlineBuilder {
    ZpdfOutlineItem *items;
    size_t count;
    size_t cap;
} OutlineBuilder;

static void outline_builder_push(
    OutlineBuilder *b,
    const char *title,
    int page,
    float y_pt,
    int depth
) {
    if (b->count == b->cap) {
        size_t new_cap = b->cap == 0 ? 32 : b->cap * 2;
        ZpdfOutlineItem *next = (ZpdfOutlineItem *)realloc(b->items, new_cap * sizeof(ZpdfOutlineItem));
        if (!next) return;
        b->items = next;
        b->cap = new_cap;
    }
    b->items[b->count].title = dup_cstr(title ? title : "");
    b->items[b->count].page = page;
    b->items[b->count].y_pt = y_pt;
    b->items[b->count].depth = depth;
    b->count++;
}

static void flatten_outline(
    fz_context *fz,
    fz_document *doc,
    fz_outline *node,
    int depth,
    OutlineBuilder *b
) {
    for (fz_outline *it = node; it != NULL; it = it->next) {
        int page = -1;
        float yp = 0.0f;
        if (it->page.page >= 0) {
            page = fz_page_number_from_location(fz, doc, it->page);
            yp = it->y;
        } else if (it->uri && !fz_is_external_link(fz, it->uri)) {
            float xp = 0.0f;
            fz_location loc = fz_resolve_link(fz, doc, it->uri, &xp, &yp);
            if (loc.page >= 0) {
                page = fz_page_number_from_location(fz, doc, loc);
            }
        }
        if (yp < 0.0f) yp = 0.0f;
        outline_builder_push(b, it->title, page, yp, depth);
        if (it->down) {
            flatten_outline(fz, doc, it->down, depth + 1, b);
        }
    }
}

int zpdf_doc_load_outline(ZpdfContext *ctx, ZpdfDoc *doc, ZpdfOutlineList *out) {
    if (!ctx || !ctx->fz || !doc || !doc->doc || !out) return -1;
    memset(out, 0, sizeof(*out));

    fz_outline *outline = NULL;
    OutlineBuilder builder = { NULL, 0, 0 };
    int status = 0;

    pthread_mutex_lock(&doc->doc_mutex);
    fz_var(outline);
    fz_try(ctx->fz) {
        outline = fz_load_outline(ctx->fz, doc->doc);
        if (outline) {
            flatten_outline(ctx->fz, doc->doc, outline, 0, &builder);
        }
    } fz_always(ctx->fz) {
        if (outline) fz_drop_outline(ctx->fz, outline);
    } fz_catch(ctx->fz) {
        status = -1;
    }
    pthread_mutex_unlock(&doc->doc_mutex);

    if (status != 0) {
        for (size_t i = 0; i < builder.count; i++) free(builder.items[i].title);
        free(builder.items);
        return -1;
    }

    out->items = builder.items;
    out->count = builder.count;
    return 0;
}

void zpdf_outline_free(ZpdfOutlineList *list) {
    if (!list) return;
    for (size_t i = 0; i < list->count; i++) {
        free(list->items[i].title);
    }
    free(list->items);
    list->items = NULL;
    list->count = 0;
}

/* ---- Interactive Page Links ---- */

int zpdf_doc_load_page_links(ZpdfContext *ctx, ZpdfDoc *doc, int page_num, ZpdfLinkList *out) {
    if (!ctx || !ctx->fz || !doc || !doc->doc || !out) return -1;
    memset(out, 0, sizeof(*out));
    if (page_num < 0 || page_num >= doc->page_count) return 0;

    fz_page *page = NULL;
    fz_link *links = NULL;
    ZpdfLink *arr = NULL;
    size_t count = 0;
    int status = 0;

    pthread_mutex_lock(&doc->doc_mutex);
    fz_var(page);
    fz_var(links);
    fz_var(arr);
    fz_try(ctx->fz) {
        page = fz_load_page(ctx->fz, doc->doc, page_num);
        links = fz_load_links(ctx->fz, page);

        size_t n = 0;
        for (fz_link *l = links; l != NULL; l = l->next) n++;

        if (n > 0) {
            arr = (ZpdfLink *)calloc(n, sizeof(ZpdfLink));
            if (arr) {
                for (fz_link *l = links; l != NULL; l = l->next) {
                    if (!l->uri) continue;
                    ZpdfLink *dst = &arr[count];
                    dst->x0 = l->rect.x0;
                    dst->y0 = l->rect.y0;
                    dst->x1 = l->rect.x1;
                    dst->y1 = l->rect.y1;
                    if (fz_is_external_link(ctx->fz, l->uri)) {
                        dst->is_external = 1;
                        dst->target_page = -1;
                        dst->target_y_pt = 0.0f;
                        dst->uri = dup_cstr(l->uri);
                    } else {
                        float xp = 0.0f, yp = 0.0f;
                        fz_location loc = fz_resolve_link(ctx->fz, doc->doc, l->uri, &xp, &yp);
                        dst->is_external = 0;
                        dst->target_page = loc.page >= 0 ? fz_page_number_from_location(ctx->fz, doc->doc, loc) : -1;
                        dst->target_y_pt = yp > 0.0f ? yp : 0.0f;
                        dst->uri = NULL;
                    }
                    count++;
                }
            }
        }
    } fz_always(ctx->fz) {
        if (links) fz_drop_link(ctx->fz, links);
        if (page) fz_drop_page(ctx->fz, page);
    } fz_catch(ctx->fz) {
        status = -1;
    }
    pthread_mutex_unlock(&doc->doc_mutex);

    if (status != 0) {
        if (arr) {
            for (size_t i = 0; i < count; i++) free(arr[i].uri);
            free(arr);
        }
        return -1;
    }

    out->items = arr;
    out->count = count;
    return 0;
}

void zpdf_links_free(ZpdfLinkList *list) {
    if (!list) return;
    for (size_t i = 0; i < list->count; i++) {
        free(list->items[i].uri);
    }
    free(list->items);
    list->items = NULL;
    list->count = 0;
}

/* ---- Full-Text Search ---- */

int zpdf_doc_search_page(
    ZpdfContext *ctx,
    ZpdfDoc *doc,
    int page_num,
    const char *needle,
    ZpdfRectList *out
) {
    if (!ctx || !ctx->fz || !doc || !doc->doc || !needle || !needle[0] || !out) return -1;
    memset(out, 0, sizeof(*out));
    if (page_num < 0 || page_num >= doc->page_count) return 0;

    fz_stext_page *stext = NULL;
    ZpdfRect *rects = NULL;
    int hit_count = 0;
    int status = 0;

    const int max_hits = 512;
    fz_quad *quads = (fz_quad *)malloc((size_t)max_hits * sizeof(fz_quad));
    if (!quads) return -1;

    pthread_mutex_lock(&doc->doc_mutex);
    fz_var(stext);
    fz_try(ctx->fz) {
        stext = fz_new_stext_page_from_page_number(ctx->fz, doc->doc, page_num, NULL);
        hit_count = fz_search_stext_page(ctx->fz, stext, needle, NULL, quads, max_hits);
    } fz_always(ctx->fz) {
        if (stext) fz_drop_stext_page(ctx->fz, stext);
    } fz_catch(ctx->fz) {
        status = -1;
    }
    pthread_mutex_unlock(&doc->doc_mutex);

    if (status == 0 && hit_count > 0) {
        rects = (ZpdfRect *)malloc((size_t)hit_count * sizeof(ZpdfRect));
        if (!rects) {
            free(quads);
            return -1;
        }
        for (int i = 0; i < hit_count; i++) {
            fz_rect r = fz_rect_from_quad(quads[i]);
            rects[i].x0 = r.x0;
            rects[i].y0 = r.y0;
            rects[i].x1 = r.x1;
            rects[i].y1 = r.y1;
        }
        out->items = rects;
        out->count = (size_t)hit_count;
    }

    free(quads);
    return status;
}

void zpdf_rects_free(ZpdfRectList *list) {
    if (!list) return;
    free(list->items);
    list->items = NULL;
    list->count = 0;
}

/* ---- Text Selection & Extraction ---- */

/* Caller must hold doc->doc_mutex */
static fz_stext_page *ensure_stext_page_locked(ZpdfContext *ctx, ZpdfDoc *doc, int page_num) {
    if (doc->cached_stext && doc->cached_stext_page_num == page_num) {
        return doc->cached_stext;
    }
    if (doc->cached_stext) {
        fz_drop_stext_page(ctx->fz, doc->cached_stext);
        doc->cached_stext = NULL;
        doc->cached_stext_page_num = -1;
    }
    fz_stext_page *stext = NULL;
    fz_var(stext);
    fz_try(ctx->fz) {
        stext = fz_new_stext_page_from_page_number(ctx->fz, doc->doc, page_num, NULL);
    } fz_catch(ctx->fz) {
        stext = NULL;
    }
    if (stext) {
        doc->cached_stext = stext;
        doc->cached_stext_page_num = page_num;
    }
    return stext;
}

int zpdf_doc_highlight_selection(
    ZpdfContext *ctx,
    ZpdfDoc *doc,
    int page_num,
    float ax,
    float ay,
    float bx,
    float by,
    ZpdfRectList *out
) {
    if (!ctx || !ctx->fz || !doc || !doc->doc || !out) return -1;
    memset(out, 0, sizeof(*out));
    if (page_num < 0 || page_num >= doc->page_count) return 0;

    const int max_quads = 1024;
    fz_quad *quads = (fz_quad *)malloc((size_t)max_quads * sizeof(fz_quad));
    if (!quads) return -1;

    int count = 0;
    int status = 0;

    pthread_mutex_lock(&doc->doc_mutex);
    fz_stext_page *stext = ensure_stext_page_locked(ctx, doc, page_num);
    if (stext) {
        fz_try(ctx->fz) {
            fz_point a = fz_make_point(ax, ay);
            fz_point b = fz_make_point(bx, by);
            count = fz_highlight_selection(ctx->fz, stext, a, b, quads, max_quads);
        } fz_catch(ctx->fz) {
            status = -1;
        }
    }
    pthread_mutex_unlock(&doc->doc_mutex);

    if (status == 0 && count > 0) {
        ZpdfRect *rects = (ZpdfRect *)malloc((size_t)count * sizeof(ZpdfRect));
        if (!rects) {
            free(quads);
            return -1;
        }
        for (int i = 0; i < count; i++) {
            fz_rect r = fz_rect_from_quad(quads[i]);
            rects[i].x0 = r.x0;
            rects[i].y0 = r.y0;
            rects[i].x1 = r.x1;
            rects[i].y1 = r.y1;
        }
        out->items = rects;
        out->count = (size_t)count;
    }

    free(quads);
    return status;
}

char *zpdf_doc_copy_selection(
    ZpdfContext *ctx,
    ZpdfDoc *doc,
    int page_num,
    float ax,
    float ay,
    float bx,
    float by
) {
    if (!ctx || !ctx->fz || !doc || !doc->doc) return NULL;
    if (page_num < 0 || page_num >= doc->page_count) return NULL;

    char *result = NULL;
    pthread_mutex_lock(&doc->doc_mutex);
    fz_stext_page *stext = ensure_stext_page_locked(ctx, doc, page_num);
    if (stext) {
        char *fz_str = NULL;
        fz_var(fz_str);
        fz_try(ctx->fz) {
            fz_point a = fz_make_point(ax, ay);
            fz_point b = fz_make_point(bx, by);
            fz_str = fz_copy_selection(ctx->fz, stext, a, b, 0);
            if (fz_str) {
                result = dup_cstr(fz_str);
            }
        } fz_always(ctx->fz) {
            if (fz_str) fz_free(ctx->fz, fz_str);
        } fz_catch(ctx->fz) {
            free(result);
            result = NULL;
        }
    }
    pthread_mutex_unlock(&doc->doc_mutex);
    return result;
}

void zpdf_string_free(char *str) {
    free(str);
}
