#include "mupdf_shim.h"

#include <mupdf/fitz.h>
#include <mupdf/pdf.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef struct TpzLocks {
    pthread_mutex_t mutexes[FZ_LOCK_MAX];
    fz_locks_context fz_locks;
} TpzLocks;

struct TpzContext {
    fz_context *fz;
    TpzLocks *locks; /* Non-NULL and owned only on the root context */
};

struct TpzDoc {
    fz_document *doc;
    pthread_mutex_t doc_mutex;
    int page_count;
    int cached_stext_page_num;
    fz_stext_page *cached_stext;
};

static void lock_mutex(void *user, int lock) {
    TpzLocks *locks = (TpzLocks *)user;
    pthread_mutex_lock(&locks->mutexes[lock]);
}

static void unlock_mutex(void *user, int lock) {
    TpzLocks *locks = (TpzLocks *)user;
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

TpzContext *tpz_context_new(size_t max_store_bytes) {
    TpzContext *ctx = (TpzContext *)calloc(1, sizeof(TpzContext));
    if (!ctx) return NULL;

    TpzLocks *locks = (TpzLocks *)calloc(1, sizeof(TpzLocks));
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

TpzContext *tpz_context_clone(TpzContext *root) {
    if (!root || !root->fz) return NULL;
    TpzContext *clone = (TpzContext *)calloc(1, sizeof(TpzContext));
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

void tpz_context_free(TpzContext *ctx) {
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

TpzDoc *tpz_doc_open(
    TpzContext *ctx,
    const char *path,
    const char *password,
    int *out_needs_password,
    char *err_buf,
    size_t err_len
) {
    if (out_needs_password) *out_needs_password = 0;
    if (!ctx || !ctx->fz || !path) {
        write_err(err_buf, err_len, "invalid arguments to tpz_doc_open");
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

    TpzDoc *doc = (TpzDoc *)calloc(1, sizeof(TpzDoc));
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

void tpz_doc_close(TpzContext *ctx, TpzDoc *doc) {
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

int tpz_doc_page_count(const TpzDoc *doc) {
    return doc ? doc->page_count : 0;
}

int tpz_doc_load_page_sizes(
    TpzContext *ctx,
    TpzDoc *doc,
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

TpzDisplayList *tpz_doc_new_display_list(
    TpzContext *ctx,
    TpzDoc *doc,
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

TpzDisplayList *tpz_display_list_keep(TpzContext *ctx, TpzDisplayList *dl) {
    if (!ctx || !ctx->fz || !dl) return NULL;
    return fz_keep_display_list(ctx->fz, dl);
}

void tpz_display_list_drop(TpzContext *ctx, TpzDisplayList *dl) {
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

int tpz_render_display_list(
    TpzContext *ctx,
    TpzDisplayList *dl,
    float scale,
    int rotation_deg,
    int recolor_dark,
    TpzPixmap *out_pix,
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

int tpz_render_display_list_tile(
    TpzContext *ctx,
    TpzDisplayList *dl,
    float scale,
    int rotation_deg,
    int recolor_dark,
    int clip_x,
    int clip_y,
    int clip_w,
    int clip_h,
    TpzPixmap *out_pix,
    char *err_buf,
    size_t err_len
) {
    if (!ctx || !ctx->fz || !dl || !out_pix || scale <= 0.0f || clip_w <= 0 || clip_h <= 0) {
        write_err(err_buf, err_len, "invalid tile render arguments");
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
        fz_irect full_bbox = fz_round_rect(bounds);

        fz_irect req = fz_make_irect(
            full_bbox.x0 + clip_x,
            full_bbox.y0 + clip_y,
            full_bbox.x0 + clip_x + clip_w,
            full_bbox.y0 + clip_y + clip_h
        );
        fz_irect tile_bbox = fz_intersect_irect(full_bbox, req);
        if (fz_is_empty_irect(tile_bbox)) {
            fz_throw(ctx->fz, FZ_ERROR_GENERIC, "tile outside page bounds");
        }

        pix = fz_new_pixmap_with_bbox(ctx->fz, fz_device_rgb(ctx->fz), tile_bbox, NULL, 1);
        fz_clear_pixmap_with_value(ctx->fz, pix, 255);

        fz_rect scissor = fz_transform_rect(fz_rect_from_irect(tile_bbox), fz_invert_matrix(ctm));
        dev = fz_new_draw_device(ctx->fz, fz_identity, pix);
        fz_run_display_list(ctx->fz, dl, dev, ctm, scissor, NULL);
        fz_close_device(ctx->fz, dev);
        fz_drop_device(ctx->fz, dev);
        dev = NULL;

        int pix_w = fz_pixmap_width(ctx->fz, pix);
        int pix_h = fz_pixmap_height(ctx->fz, pix);
        int stride = fz_pixmap_stride(ctx->fz, pix);
        size_t total_bytes = (size_t)stride * (size_t)pix_h;

        buf = (uint8_t *)malloc(total_bytes);
        if (!buf) {
            fz_throw(ctx->fz, FZ_ERROR_SYSTEM, "failed to allocate tile pixmap buffer");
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
        buf = NULL;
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

void tpz_samples_free(void *samples) {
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
    TpzOutlineItem *items;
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
        TpzOutlineItem *next = (TpzOutlineItem *)realloc(b->items, new_cap * sizeof(TpzOutlineItem));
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

int tpz_doc_load_outline(TpzContext *ctx, TpzDoc *doc, TpzOutlineList *out) {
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

void tpz_outline_free(TpzOutlineList *list) {
    if (!list) return;
    for (size_t i = 0; i < list->count; i++) {
        free(list->items[i].title);
    }
    free(list->items);
    list->items = NULL;
    list->count = 0;
}

/* ---- Interactive Page Links ---- */

int tpz_doc_load_page_links(TpzContext *ctx, TpzDoc *doc, int page_num, TpzLinkList *out) {
    if (!ctx || !ctx->fz || !doc || !doc->doc || !out) return -1;
    memset(out, 0, sizeof(*out));
    if (page_num < 0 || page_num >= doc->page_count) return 0;

    fz_page *page = NULL;
    fz_link *links = NULL;
    TpzLink *arr = NULL;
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
            arr = (TpzLink *)calloc(n, sizeof(TpzLink));
            if (arr) {
                for (fz_link *l = links; l != NULL; l = l->next) {
                    if (!l->uri) continue;
                    TpzLink *dst = &arr[count];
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

void tpz_links_free(TpzLinkList *list) {
    if (!list) return;
    for (size_t i = 0; i < list->count; i++) {
        free(list->items[i].uri);
    }
    free(list->items);
    list->items = NULL;
    list->count = 0;
}

/* ---- Full-Text Search ---- */

int tpz_doc_search_page(
    TpzContext *ctx,
    TpzDoc *doc,
    int page_num,
    const char *needle,
    TpzRectList *out
) {
    if (!ctx || !ctx->fz || !doc || !doc->doc || !needle || !needle[0] || !out) return -1;
    memset(out, 0, sizeof(*out));
    if (page_num < 0 || page_num >= doc->page_count) return 0;

    fz_stext_page *stext = NULL;
    TpzRect *rects = NULL;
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
        rects = (TpzRect *)malloc((size_t)hit_count * sizeof(TpzRect));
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

void tpz_rects_free(TpzRectList *list) {
    if (!list) return;
    free(list->items);
    list->items = NULL;
    list->count = 0;
}

/* ---- Text Selection & Extraction ---- */

/* Caller must hold doc->doc_mutex */
static fz_stext_page *ensure_stext_page_locked(TpzContext *ctx, TpzDoc *doc, int page_num) {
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

int tpz_doc_highlight_selection(
    TpzContext *ctx,
    TpzDoc *doc,
    int page_num,
    float ax,
    float ay,
    float bx,
    float by,
    TpzRectList *out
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
        TpzRect *rects = (TpzRect *)malloc((size_t)count * sizeof(TpzRect));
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

char *tpz_doc_copy_selection(
    TpzContext *ctx,
    TpzDoc *doc,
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

void tpz_string_free(char *str) {
    free(str);
}

/* ---- PDF Annotations, AcroForm Widgets & Saving ---- */

static void ensure_journal_locked(fz_context *fz, pdf_document *pdf) {
    if (pdf && !pdf->journal) {
        pdf_enable_journal(fz, pdf);
    }
}

static pdf_annot *find_annot_by_obj_num(fz_context *fz, pdf_page *page, int obj_num) {
    for (pdf_annot *a = pdf_first_annot(fz, page); a != NULL; a = pdf_next_annot(fz, a)) {
        pdf_obj *obj = pdf_annot_obj(fz, a);
        if (obj && pdf_to_num(fz, obj) == obj_num) {
            return a;
        }
    }
    return NULL;
}

static TpzAnnotType map_annot_type(enum pdf_annot_type t) {
    switch (t) {
        case PDF_ANNOT_HIGHLIGHT: return TPZ_ANNOT_HIGHLIGHT;
        case PDF_ANNOT_FREE_TEXT: return TPZ_ANNOT_FREE_TEXT;
        case PDF_ANNOT_INK: return TPZ_ANNOT_INK;
        case PDF_ANNOT_WIDGET: return TPZ_ANNOT_WIDGET;
        default: return TPZ_ANNOT_OTHER;
    }
}

static TpzWidgetType map_widget_type(enum pdf_widget_type t) {
    switch (t) {
        case PDF_WIDGET_TYPE_TEXT: return TPZ_WIDGET_TEXT;
        case PDF_WIDGET_TYPE_CHECKBOX: return TPZ_WIDGET_CHECKBOX;
        case PDF_WIDGET_TYPE_RADIOBUTTON: return TPZ_WIDGET_RADIOBUTTON;
        default: return TPZ_WIDGET_OTHER;
    }
}

int tpz_doc_is_pdf(TpzContext *ctx, TpzDoc *doc) {
    if (!ctx || !ctx->fz || !doc || !doc->doc) return 0;
    pthread_mutex_lock(&doc->doc_mutex);
    int is_pdf = pdf_specifics(ctx->fz, doc->doc) != NULL ? 1 : 0;
    pthread_mutex_unlock(&doc->doc_mutex);
    return is_pdf;
}

int tpz_doc_has_unsaved_changes(TpzContext *ctx, TpzDoc *doc) {
    if (!ctx || !ctx->fz || !doc || !doc->doc) return 0;
    int dirty = 0;
    pthread_mutex_lock(&doc->doc_mutex);
    pdf_document *pdf = pdf_specifics(ctx->fz, doc->doc);
    if (pdf) {
        fz_try(ctx->fz) {
            dirty = pdf_has_unsaved_changes(ctx->fz, pdf) ? 1 : 0;
        } fz_catch(ctx->fz) {
            dirty = 0;
        }
    }
    pthread_mutex_unlock(&doc->doc_mutex);
    return dirty;
}

int tpz_doc_can_save_incrementally(TpzContext *ctx, TpzDoc *doc) {
    if (!ctx || !ctx->fz || !doc || !doc->doc) return 0;
    int can_inc = 0;
    pthread_mutex_lock(&doc->doc_mutex);
    pdf_document *pdf = pdf_specifics(ctx->fz, doc->doc);
    if (pdf) {
        fz_try(ctx->fz) {
            can_inc = pdf_can_be_saved_incrementally(ctx->fz, pdf) ? 1 : 0;
        } fz_catch(ctx->fz) {
            can_inc = 0;
        }
    }
    pthread_mutex_unlock(&doc->doc_mutex);
    return can_inc;
}

int tpz_doc_list_page_annots(TpzContext *ctx, TpzDoc *doc, int page_num, TpzAnnotList *out) {
    if (!ctx || !ctx->fz || !doc || !doc->doc || !out) return -1;
    memset(out, 0, sizeof(*out));
    if (page_num < 0 || page_num >= doc->page_count) return 0;

    pdf_page *page = NULL;
    TpzAnnotInfo *arr = NULL;
    size_t count = 0;
    size_t cap = 0;
    int status = 0;

    pthread_mutex_lock(&doc->doc_mutex);
    pdf_document *pdf = pdf_specifics(ctx->fz, doc->doc);
    if (pdf) {
        fz_var(page);
        fz_var(arr);
        fz_try(ctx->fz) {
            page = pdf_load_page(ctx->fz, pdf, page_num);
            for (pdf_annot *a = pdf_first_annot(ctx->fz, page); a != NULL; a = pdf_next_annot(ctx->fz, a)) {
                enum pdf_annot_type raw_type = pdf_annot_type(ctx->fz, a);
                if (raw_type == PDF_ANNOT_LINK || raw_type == PDF_ANNOT_POPUP) continue;
                pdf_obj *obj = pdf_annot_obj(ctx->fz, a);
                if (!obj) continue;
                int obj_num = pdf_to_num(ctx->fz, obj);
                if (obj_num <= 0) continue;

                if (count == cap) {
                    size_t next_cap = cap == 0 ? 16 : cap * 2;
                    TpzAnnotInfo *next = (TpzAnnotInfo *)realloc(arr, next_cap * sizeof(TpzAnnotInfo));
                    if (!next) fz_throw(ctx->fz, FZ_ERROR_SYSTEM, "out of memory");
                    arr = next;
                    cap = next_cap;
                }

                TpzAnnotInfo *dst = &arr[count];
                memset(dst, 0, sizeof(*dst));
                dst->obj_num = obj_num;
                dst->type = map_annot_type(raw_type);
                dst->widget_type = TPZ_WIDGET_NONE;
                dst->is_readonly = 0;
                dst->opacity = pdf_annot_opacity(ctx->fz, a);
                dst->border_width = pdf_annot_has_border(ctx->fz, a) ? pdf_annot_border_width(ctx->fz, a) : 0.0f;
                dst->font_size = 12.0f;
                snprintf(dst->font_name, sizeof(dst->font_name), "Helv");

                fz_rect r = pdf_bound_annot(ctx->fz, a);
                dst->rect.x0 = r.x0;
                dst->rect.y0 = r.y0;
                dst->rect.x1 = r.x1;
                dst->rect.y1 = r.y1;

                int ncomp = 0;
                float col[4] = { 0, 0, 0, 0 };
                pdf_annot_color(ctx->fz, a, &ncomp, col);
                if (ncomp == 3) {
                    dst->color[0] = col[0];
                    dst->color[1] = col[1];
                    dst->color[2] = col[2];
                } else if (ncomp == 1) {
                    dst->color[0] = col[0];
                    dst->color[1] = col[0];
                    dst->color[2] = col[0];
                }

                if (raw_type == PDF_ANNOT_FREE_TEXT) {
                    if (pdf_annot_has_default_appearance(ctx->fz, a)) {
                        const char *font = NULL;
                        float fsize = 12.0f;
                        int dn = 0;
                        float dcol[4] = { 0, 0, 0, 0 };
                        pdf_annot_default_appearance(ctx->fz, a, &font, &fsize, &dn, dcol);
                        if (font && font[0]) {
                            snprintf(dst->font_name, sizeof(dst->font_name), "%s", font);
                        }
                        if (fsize > 1.0f) dst->font_size = fsize;
                        if (dn == 3) {
                            dst->color[0] = dcol[0];
                            dst->color[1] = dcol[1];
                            dst->color[2] = dcol[2];
                        } else if (dn == 1) {
                            dst->color[0] = dcol[0];
                            dst->color[1] = dcol[0];
                            dst->color[2] = dcol[0];
                        }
                    }
                    const char *txt = pdf_annot_contents(ctx->fz, a);
                    if (txt && txt[0]) dst->contents = dup_cstr(txt);
                } else if (raw_type == PDF_ANNOT_WIDGET) {
                    enum pdf_widget_type wt = pdf_widget_type(ctx->fz, a);
                    dst->widget_type = map_widget_type(wt);
                    dst->is_readonly = pdf_widget_is_readonly(ctx->fz, a) ? 1 : 0;
                    const char *val = pdf_annot_field_value(ctx->fz, a);
                    if (val && val[0]) dst->contents = dup_cstr(val);
                } else {
                    const char *txt = pdf_annot_contents(ctx->fz, a);
                    if (txt && txt[0]) dst->contents = dup_cstr(txt);
                }

                count++;
            }
        } fz_always(ctx->fz) {
            if (page) pdf_drop_page(ctx->fz, page);
        } fz_catch(ctx->fz) {
            status = -1;
        }
    }
    pthread_mutex_unlock(&doc->doc_mutex);

    if (status != 0) {
        if (arr) {
            for (size_t i = 0; i < count; i++) free(arr[i].contents);
            free(arr);
        }
        return -1;
    }

    out->items = arr;
    out->count = count;
    return 0;
}

void tpz_annots_free(TpzAnnotList *list) {
    if (!list) return;
    for (size_t i = 0; i < list->count; i++) {
        free(list->items[i].contents);
    }
    free(list->items);
    list->items = NULL;
    list->count = 0;
}

int tpz_doc_add_highlight(
    TpzContext *ctx,
    TpzDoc *doc,
    int page_num,
    const TpzRect *rects,
    size_t count,
    const float rgb[3],
    float opacity,
    int *out_obj_num,
    char *err_buf,
    size_t err_len
) {
    if (out_obj_num) *out_obj_num = 0;
    if (!ctx || !ctx->fz || !doc || !doc->doc || !rects || count == 0 || !rgb) {
        write_err(err_buf, err_len, "invalid highlight arguments");
        return -1;
    }
    if (page_num < 0 || page_num >= doc->page_count) {
        write_err(err_buf, err_len, "page index out of range");
        return -1;
    }

    fz_quad *quads = (fz_quad *)malloc(count * sizeof(fz_quad));
    if (!quads) {
        write_err(err_buf, err_len, "out of memory");
        return -1;
    }
    for (size_t i = 0; i < count; i++) {
        fz_rect r = fz_make_rect(rects[i].x0, rects[i].y0, rects[i].x1, rects[i].y1);
        quads[i] = fz_quad_from_rect(r);
    }

    pdf_page *page = NULL;
    pdf_annot *annot = NULL;
    int obj_num = 0;
    int status = 0;

    pthread_mutex_lock(&doc->doc_mutex);
    pdf_document *pdf = pdf_specifics(ctx->fz, doc->doc);
    if (!pdf) {
        pthread_mutex_unlock(&doc->doc_mutex);
        free(quads);
        write_err(err_buf, err_len, "annotations are only supported on PDF documents");
        return -1;
    }

    fz_var(page);
    fz_var(annot);
    int op_started = 0;
    fz_try(ctx->fz) {
        ensure_journal_locked(ctx->fz, pdf);
        pdf_begin_operation(ctx->fz, pdf, "Add Highlight");
        op_started = 1;
        page = pdf_load_page(ctx->fz, pdf, page_num);
        annot = pdf_create_annot(ctx->fz, page, PDF_ANNOT_HIGHLIGHT);
        pdf_set_annot_quad_points(ctx->fz, annot, (int)count, quads);
        pdf_set_annot_color(ctx->fz, annot, 3, rgb);
        pdf_set_annot_opacity(ctx->fz, annot, opacity > 0.0f ? opacity : 0.45f);
        pdf_update_annot(ctx->fz, annot);
        pdf_obj *obj = pdf_annot_obj(ctx->fz, annot);
        if (obj) obj_num = pdf_to_num(ctx->fz, obj);
        pdf_end_operation(ctx->fz, pdf);
        op_started = 0;
    } fz_always(ctx->fz) {
        if (annot) pdf_drop_annot(ctx->fz, annot);
        if (page) pdf_drop_page(ctx->fz, page);
    } fz_catch(ctx->fz) {
        if (op_started) pdf_abandon_operation(ctx->fz, pdf);
        write_err(err_buf, err_len, fz_caught_message(ctx->fz));
        status = -1;
    }
    pthread_mutex_unlock(&doc->doc_mutex);
    free(quads);

    if (status == 0 && out_obj_num) *out_obj_num = obj_num;
    return status;
}

int tpz_doc_add_freetext(
    TpzContext *ctx,
    TpzDoc *doc,
    int page_num,
    TpzRect rect,
    const char *text,
    const char *font_name,
    float font_size,
    const float rgb[3],
    int *out_obj_num,
    char *err_buf,
    size_t err_len
) {
    if (out_obj_num) *out_obj_num = 0;
    if (!ctx || !ctx->fz || !doc || !doc->doc || !text || !rgb) {
        write_err(err_buf, err_len, "invalid freetext arguments");
        return -1;
    }
    if (page_num < 0 || page_num >= doc->page_count) {
        write_err(err_buf, err_len, "page index out of range");
        return -1;
    }

    const char *use_font = (font_name && font_name[0]) ? font_name : "Helv";

    pdf_page *page = NULL;
    pdf_annot *annot = NULL;
    int obj_num = 0;
    int status = 0;

    pthread_mutex_lock(&doc->doc_mutex);
    pdf_document *pdf = pdf_specifics(ctx->fz, doc->doc);
    if (!pdf) {
        pthread_mutex_unlock(&doc->doc_mutex);
        write_err(err_buf, err_len, "annotations are only supported on PDF documents");
        return -1;
    }

    fz_var(page);
    fz_var(annot);
    int op_started = 0;
    fz_try(ctx->fz) {
        ensure_journal_locked(ctx->fz, pdf);
        pdf_begin_operation(ctx->fz, pdf, "Add Text");
        op_started = 1;
        page = pdf_load_page(ctx->fz, pdf, page_num);
        annot = pdf_create_annot(ctx->fz, page, PDF_ANNOT_FREE_TEXT);
        pdf_set_annot_intent(ctx->fz, annot, PDF_ANNOT_IT_FREETEXT_TYPEWRITER);
        pdf_set_annot_rect(ctx->fz, annot, fz_make_rect(rect.x0, rect.y0, rect.x1, rect.y1));
        pdf_set_annot_border_width(ctx->fz, annot, 0.0f);
        float transparent_bg[1] = { 0.0f };
        pdf_set_annot_color(ctx->fz, annot, 0, transparent_bg);
        pdf_set_annot_default_appearance(ctx->fz, annot, use_font, font_size > 1.0f ? font_size : 12.0f, 3, rgb);
        pdf_set_annot_contents(ctx->fz, annot, text);
        pdf_update_annot(ctx->fz, annot);
        pdf_obj *obj = pdf_annot_obj(ctx->fz, annot);
        if (obj) obj_num = pdf_to_num(ctx->fz, obj);
        pdf_end_operation(ctx->fz, pdf);
        op_started = 0;
    } fz_always(ctx->fz) {
        if (annot) pdf_drop_annot(ctx->fz, annot);
        if (page) pdf_drop_page(ctx->fz, page);
    } fz_catch(ctx->fz) {
        if (op_started) pdf_abandon_operation(ctx->fz, pdf);
        write_err(err_buf, err_len, fz_caught_message(ctx->fz));
        status = -1;
    }
    pthread_mutex_unlock(&doc->doc_mutex);

    if (status == 0 && out_obj_num) *out_obj_num = obj_num;
    return status;
}

int tpz_doc_update_freetext(
    TpzContext *ctx,
    TpzDoc *doc,
    int page_num,
    int obj_num,
    TpzRect rect,
    const char *text,
    const char *font_name,
    float font_size,
    const float rgb[3],
    char *err_buf,
    size_t err_len
) {
    if (!ctx || !ctx->fz || !doc || !doc->doc || !text || !rgb || obj_num <= 0) {
        write_err(err_buf, err_len, "invalid freetext update arguments");
        return -1;
    }
    if (page_num < 0 || page_num >= doc->page_count) {
        write_err(err_buf, err_len, "page index out of range");
        return -1;
    }

    const char *use_font = (font_name && font_name[0]) ? font_name : "Helv";

    pdf_page *page = NULL;
    int status = 0;

    pthread_mutex_lock(&doc->doc_mutex);
    pdf_document *pdf = pdf_specifics(ctx->fz, doc->doc);
    if (!pdf) {
        pthread_mutex_unlock(&doc->doc_mutex);
        write_err(err_buf, err_len, "annotations are only supported on PDF documents");
        return -1;
    }

    fz_var(page);
    int op_started = 0;
    fz_try(ctx->fz) {
        ensure_journal_locked(ctx->fz, pdf);
        pdf_begin_operation(ctx->fz, pdf, "Edit Text");
        op_started = 1;
        page = pdf_load_page(ctx->fz, pdf, page_num);
        pdf_annot *annot = find_annot_by_obj_num(ctx->fz, page, obj_num);
        if (!annot) {
            fz_throw(ctx->fz, FZ_ERROR_GENERIC, "annotation not found");
        }
        pdf_set_annot_rect(ctx->fz, annot, fz_make_rect(rect.x0, rect.y0, rect.x1, rect.y1));
        pdf_set_annot_default_appearance(ctx->fz, annot, use_font, font_size > 1.0f ? font_size : 12.0f, 3, rgb);
        pdf_set_annot_contents(ctx->fz, annot, text);
        pdf_update_annot(ctx->fz, annot);
        pdf_end_operation(ctx->fz, pdf);
        op_started = 0;
    } fz_always(ctx->fz) {
        if (page) pdf_drop_page(ctx->fz, page);
    } fz_catch(ctx->fz) {
        if (op_started) pdf_abandon_operation(ctx->fz, pdf);
        write_err(err_buf, err_len, fz_caught_message(ctx->fz));
        status = -1;
    }
    pthread_mutex_unlock(&doc->doc_mutex);
    return status;
}

int tpz_doc_add_ink(
    TpzContext *ctx,
    TpzDoc *doc,
    int page_num,
    const int *stroke_counts,
    int stroke_num,
    const TpzPoint *points,
    float stroke_width,
    const float rgb[3],
    float opacity,
    int *out_obj_num,
    char *err_buf,
    size_t err_len
) {
    if (out_obj_num) *out_obj_num = 0;
    if (!ctx || !ctx->fz || !doc || !doc->doc || !stroke_counts || stroke_num <= 0 || !points || !rgb) {
        write_err(err_buf, err_len, "invalid ink arguments");
        return -1;
    }
    if (page_num < 0 || page_num >= doc->page_count) {
        write_err(err_buf, err_len, "page index out of range");
        return -1;
    }

    size_t total_pts = 0;
    for (int i = 0; i < stroke_num; i++) {
        if (stroke_counts[i] > 0) total_pts += (size_t)stroke_counts[i];
    }
    if (total_pts == 0) {
        write_err(err_buf, err_len, "ink stroke has no points");
        return -1;
    }

    fz_point *fz_pts = (fz_point *)malloc(total_pts * sizeof(fz_point));
    if (!fz_pts) {
        write_err(err_buf, err_len, "out of memory");
        return -1;
    }
    for (size_t i = 0; i < total_pts; i++) {
        fz_pts[i] = fz_make_point(points[i].x, points[i].y);
    }

    pdf_page *page = NULL;
    pdf_annot *annot = NULL;
    int obj_num = 0;
    int status = 0;

    pthread_mutex_lock(&doc->doc_mutex);
    pdf_document *pdf = pdf_specifics(ctx->fz, doc->doc);
    if (!pdf) {
        pthread_mutex_unlock(&doc->doc_mutex);
        free(fz_pts);
        write_err(err_buf, err_len, "annotations are only supported on PDF documents");
        return -1;
    }

    fz_var(page);
    fz_var(annot);
    int op_started = 0;
    fz_try(ctx->fz) {
        ensure_journal_locked(ctx->fz, pdf);
        pdf_begin_operation(ctx->fz, pdf, "Add Drawing");
        op_started = 1;
        page = pdf_load_page(ctx->fz, pdf, page_num);
        annot = pdf_create_annot(ctx->fz, page, PDF_ANNOT_INK);
        pdf_set_annot_ink_list(ctx->fz, annot, stroke_num, stroke_counts, fz_pts);
        pdf_set_annot_border_width(ctx->fz, annot, stroke_width > 0.2f ? stroke_width : 2.0f);
        pdf_set_annot_color(ctx->fz, annot, 3, rgb);
        pdf_set_annot_opacity(ctx->fz, annot, opacity > 0.0f ? opacity : 1.0f);
        pdf_update_annot(ctx->fz, annot);
        pdf_obj *obj = pdf_annot_obj(ctx->fz, annot);
        if (obj) obj_num = pdf_to_num(ctx->fz, obj);
        pdf_end_operation(ctx->fz, pdf);
        op_started = 0;
    } fz_always(ctx->fz) {
        if (annot) pdf_drop_annot(ctx->fz, annot);
        if (page) pdf_drop_page(ctx->fz, page);
    } fz_catch(ctx->fz) {
        if (op_started) pdf_abandon_operation(ctx->fz, pdf);
        write_err(err_buf, err_len, fz_caught_message(ctx->fz));
        status = -1;
    }
    pthread_mutex_unlock(&doc->doc_mutex);
    free(fz_pts);

    if (status == 0 && out_obj_num) *out_obj_num = obj_num;
    return status;
}

int tpz_doc_move_annot(
    TpzContext *ctx,
    TpzDoc *doc,
    int page_num,
    int obj_num,
    float dx_pt,
    float dy_pt,
    char *err_buf,
    size_t err_len
) {
    if (!ctx || !ctx->fz || !doc || !doc->doc || obj_num <= 0) {
        write_err(err_buf, err_len, "invalid move arguments");
        return -1;
    }
    if (page_num < 0 || page_num >= doc->page_count) {
        write_err(err_buf, err_len, "page index out of range");
        return -1;
    }

    pdf_page *page = NULL;
    int *counts = NULL;
    fz_point *pts = NULL;
    int status = 0;

    pthread_mutex_lock(&doc->doc_mutex);
    pdf_document *pdf = pdf_specifics(ctx->fz, doc->doc);
    if (!pdf) {
        pthread_mutex_unlock(&doc->doc_mutex);
        write_err(err_buf, err_len, "annotations are only supported on PDF documents");
        return -1;
    }

    fz_var(page);
    fz_var(counts);
    fz_var(pts);
    int op_started = 0;
    fz_try(ctx->fz) {
        ensure_journal_locked(ctx->fz, pdf);
        pdf_begin_operation(ctx->fz, pdf, "Move Annotation");
        op_started = 1;
        page = pdf_load_page(ctx->fz, pdf, page_num);
        pdf_annot *annot = find_annot_by_obj_num(ctx->fz, page, obj_num);
        if (!annot) {
            fz_throw(ctx->fz, FZ_ERROR_GENERIC, "annotation not found");
        }
        enum pdf_annot_type t = pdf_annot_type(ctx->fz, annot);
        if (t == PDF_ANNOT_INK) {
            int nstrokes = pdf_annot_ink_list_count(ctx->fz, annot);
            if (nstrokes > 0) {
                counts = (int *)malloc((size_t)nstrokes * sizeof(int));
                size_t total = 0;
                for (int i = 0; i < nstrokes; i++) {
                    counts[i] = pdf_annot_ink_list_stroke_count(ctx->fz, annot, i);
                    if (counts[i] > 0) total += (size_t)counts[i];
                }
                if (total > 0) {
                    pts = (fz_point *)malloc(total * sizeof(fz_point));
                    size_t idx = 0;
                    for (int i = 0; i < nstrokes; i++) {
                        for (int k = 0; k < counts[i]; k++) {
                            fz_point p = pdf_annot_ink_list_stroke_vertex(ctx->fz, annot, i, k);
                            pts[idx++] = fz_make_point(p.x + dx_pt, p.y + dy_pt);
                        }
                    }
                    pdf_set_annot_ink_list(ctx->fz, annot, nstrokes, counts, pts);
                }
            }
        } else {
            fz_rect r = pdf_annot_rect(ctx->fz, annot);
            r.x0 += dx_pt;
            r.y0 += dy_pt;
            r.x1 += dx_pt;
            r.y1 += dy_pt;
            pdf_set_annot_rect(ctx->fz, annot, r);
        }
        pdf_update_annot(ctx->fz, annot);
        pdf_end_operation(ctx->fz, pdf);
        op_started = 0;
    } fz_always(ctx->fz) {
        free(pts);
        free(counts);
        if (page) pdf_drop_page(ctx->fz, page);
    } fz_catch(ctx->fz) {
        if (op_started) pdf_abandon_operation(ctx->fz, pdf);
        write_err(err_buf, err_len, fz_caught_message(ctx->fz));
        status = -1;
    }
    pthread_mutex_unlock(&doc->doc_mutex);
    return status;
}

int tpz_doc_delete_annot(
    TpzContext *ctx,
    TpzDoc *doc,
    int page_num,
    int obj_num,
    char *err_buf,
    size_t err_len
) {
    if (!ctx || !ctx->fz || !doc || !doc->doc || obj_num <= 0) {
        write_err(err_buf, err_len, "invalid delete arguments");
        return -1;
    }
    if (page_num < 0 || page_num >= doc->page_count) {
        write_err(err_buf, err_len, "page index out of range");
        return -1;
    }

    pdf_page *page = NULL;
    int status = 0;

    pthread_mutex_lock(&doc->doc_mutex);
    pdf_document *pdf = pdf_specifics(ctx->fz, doc->doc);
    if (!pdf) {
        pthread_mutex_unlock(&doc->doc_mutex);
        write_err(err_buf, err_len, "annotations are only supported on PDF documents");
        return -1;
    }

    fz_var(page);
    int op_started = 0;
    fz_try(ctx->fz) {
        ensure_journal_locked(ctx->fz, pdf);
        pdf_begin_operation(ctx->fz, pdf, "Delete Annotation");
        op_started = 1;
        page = pdf_load_page(ctx->fz, pdf, page_num);
        pdf_annot *annot = find_annot_by_obj_num(ctx->fz, page, obj_num);
        if (!annot) {
            fz_throw(ctx->fz, FZ_ERROR_GENERIC, "annotation not found");
        }
        pdf_delete_annot(ctx->fz, page, annot);
        pdf_update_page(ctx->fz, page);
        pdf_end_operation(ctx->fz, pdf);
        op_started = 0;
    } fz_always(ctx->fz) {
        if (page) pdf_drop_page(ctx->fz, page);
    } fz_catch(ctx->fz) {
        if (op_started) pdf_abandon_operation(ctx->fz, pdf);
        write_err(err_buf, err_len, fz_caught_message(ctx->fz));
        status = -1;
    }
    pthread_mutex_unlock(&doc->doc_mutex);
    return status;
}

int tpz_doc_toggle_widget(
    TpzContext *ctx,
    TpzDoc *doc,
    int page_num,
    int obj_num,
    char *err_buf,
    size_t err_len
) {
    if (!ctx || !ctx->fz || !doc || !doc->doc || obj_num <= 0) {
        write_err(err_buf, err_len, "invalid widget arguments");
        return -1;
    }
    if (page_num < 0 || page_num >= doc->page_count) {
        write_err(err_buf, err_len, "page index out of range");
        return -1;
    }

    pdf_page *page = NULL;
    int status = 0;

    pthread_mutex_lock(&doc->doc_mutex);
    pdf_document *pdf = pdf_specifics(ctx->fz, doc->doc);
    if (!pdf) {
        pthread_mutex_unlock(&doc->doc_mutex);
        write_err(err_buf, err_len, "not a PDF document");
        return -1;
    }

    fz_var(page);
    int op_started = 0;
    fz_try(ctx->fz) {
        ensure_journal_locked(ctx->fz, pdf);
        pdf_begin_operation(ctx->fz, pdf, "Toggle Field");
        op_started = 1;
        page = pdf_load_page(ctx->fz, pdf, page_num);
        pdf_annot *widget = find_annot_by_obj_num(ctx->fz, page, obj_num);
        if (!widget) {
            fz_throw(ctx->fz, FZ_ERROR_GENERIC, "form widget not found");
        }
        pdf_toggle_widget(ctx->fz, widget);
        pdf_update_page(ctx->fz, page);
        pdf_end_operation(ctx->fz, pdf);
        op_started = 0;
    } fz_always(ctx->fz) {
        if (page) pdf_drop_page(ctx->fz, page);
    } fz_catch(ctx->fz) {
        if (op_started) pdf_abandon_operation(ctx->fz, pdf);
        write_err(err_buf, err_len, fz_caught_message(ctx->fz));
        status = -1;
    }
    pthread_mutex_unlock(&doc->doc_mutex);
    return status;
}

int tpz_doc_set_text_widget_value(
    TpzContext *ctx,
    TpzDoc *doc,
    int page_num,
    int obj_num,
    const char *text,
    char *err_buf,
    size_t err_len
) {
    if (!ctx || !ctx->fz || !doc || !doc->doc || !text || obj_num <= 0) {
        write_err(err_buf, err_len, "invalid text widget arguments");
        return -1;
    }
    if (page_num < 0 || page_num >= doc->page_count) {
        write_err(err_buf, err_len, "page index out of range");
        return -1;
    }

    pdf_page *page = NULL;
    int status = 0;

    pthread_mutex_lock(&doc->doc_mutex);
    pdf_document *pdf = pdf_specifics(ctx->fz, doc->doc);
    if (!pdf) {
        pthread_mutex_unlock(&doc->doc_mutex);
        write_err(err_buf, err_len, "not a PDF document");
        return -1;
    }

    fz_var(page);
    int op_started = 0;
    fz_try(ctx->fz) {
        ensure_journal_locked(ctx->fz, pdf);
        pdf_begin_operation(ctx->fz, pdf, "Edit Field");
        op_started = 1;
        page = pdf_load_page(ctx->fz, pdf, page_num);
        pdf_annot *widget = find_annot_by_obj_num(ctx->fz, page, obj_num);
        if (!widget) {
            fz_throw(ctx->fz, FZ_ERROR_GENERIC, "form widget not found");
        }
        pdf_set_annot_field_value(ctx->fz, pdf, widget, text, 1);
        pdf_update_page(ctx->fz, page);
        pdf_end_operation(ctx->fz, pdf);
        op_started = 0;
    } fz_always(ctx->fz) {
        if (page) pdf_drop_page(ctx->fz, page);
    } fz_catch(ctx->fz) {
        if (op_started) pdf_abandon_operation(ctx->fz, pdf);
        write_err(err_buf, err_len, fz_caught_message(ctx->fz));
        status = -1;
    }
    pthread_mutex_unlock(&doc->doc_mutex);
    return status;
}

int tpz_doc_can_undo(TpzContext *ctx, TpzDoc *doc) {
    if (!ctx || !ctx->fz || !doc || !doc->doc) return 0;
    int can = 0;
    pthread_mutex_lock(&doc->doc_mutex);
    pdf_document *pdf = pdf_specifics(ctx->fz, doc->doc);
    if (pdf && pdf->journal) {
        fz_try(ctx->fz) {
            can = pdf_can_undo(ctx->fz, pdf) ? 1 : 0;
        } fz_catch(ctx->fz) {
            can = 0;
        }
    }
    pthread_mutex_unlock(&doc->doc_mutex);
    return can;
}

int tpz_doc_can_redo(TpzContext *ctx, TpzDoc *doc) {
    if (!ctx || !ctx->fz || !doc || !doc->doc) return 0;
    int can = 0;
    pthread_mutex_lock(&doc->doc_mutex);
    pdf_document *pdf = pdf_specifics(ctx->fz, doc->doc);
    if (pdf && pdf->journal) {
        fz_try(ctx->fz) {
            can = pdf_can_redo(ctx->fz, pdf) ? 1 : 0;
        } fz_catch(ctx->fz) {
            can = 0;
        }
    }
    pthread_mutex_unlock(&doc->doc_mutex);
    return can;
}

int tpz_doc_undo(TpzContext *ctx, TpzDoc *doc, char *err_buf, size_t err_len) {
    if (!ctx || !ctx->fz || !doc || !doc->doc) {
        write_err(err_buf, err_len, "invalid undo arguments");
        return -1;
    }
    int status = 0;
    pthread_mutex_lock(&doc->doc_mutex);
    pdf_document *pdf = pdf_specifics(ctx->fz, doc->doc);
    if (!pdf || !pdf->journal || !pdf_can_undo(ctx->fz, pdf)) {
        pthread_mutex_unlock(&doc->doc_mutex);
        return -1;
    }
    fz_try(ctx->fz) {
        pdf_undo(ctx->fz, pdf);
    } fz_catch(ctx->fz) {
        write_err(err_buf, err_len, fz_caught_message(ctx->fz));
        status = -1;
    }
    pthread_mutex_unlock(&doc->doc_mutex);
    return status;
}

int tpz_doc_redo(TpzContext *ctx, TpzDoc *doc, char *err_buf, size_t err_len) {
    if (!ctx || !ctx->fz || !doc || !doc->doc) {
        write_err(err_buf, err_len, "invalid redo arguments");
        return -1;
    }
    int status = 0;
    pthread_mutex_lock(&doc->doc_mutex);
    pdf_document *pdf = pdf_specifics(ctx->fz, doc->doc);
    if (!pdf || !pdf->journal || !pdf_can_redo(ctx->fz, pdf)) {
        pthread_mutex_unlock(&doc->doc_mutex);
        return -1;
    }
    fz_try(ctx->fz) {
        pdf_redo(ctx->fz, pdf);
    } fz_catch(ctx->fz) {
        write_err(err_buf, err_len, fz_caught_message(ctx->fz));
        status = -1;
    }
    pthread_mutex_unlock(&doc->doc_mutex);
    return status;
}

int tpz_doc_save(
    TpzContext *ctx,
    TpzDoc *doc,
    const char *dest_path,
    int incremental,
    char *err_buf,
    size_t err_len
) {
    if (!ctx || !ctx->fz || !doc || !doc->doc || !dest_path) {
        write_err(err_buf, err_len, "invalid save arguments");
        return -1;
    }

    int status = 0;
    pthread_mutex_lock(&doc->doc_mutex);
    pdf_document *pdf = pdf_specifics(ctx->fz, doc->doc);
    if (!pdf) {
        pthread_mutex_unlock(&doc->doc_mutex);
        write_err(err_buf, err_len, "saving is only supported for PDF documents");
        return -1;
    }

    pdf_write_options opts = pdf_default_write_options;
    if (incremental) {
        opts.do_incremental = 1;
    } else {
        opts.do_incremental = 0;
        opts.do_compress = 1;
        opts.do_garbage = 1;
    }

    fz_try(ctx->fz) {
        pdf_save_document(ctx->fz, pdf, dest_path, &opts);
    } fz_catch(ctx->fz) {
        write_err(err_buf, err_len, fz_caught_message(ctx->fz));
        status = -1;
    }
    pthread_mutex_unlock(&doc->doc_mutex);
    return status;
}

int tpz_create_blank_pdf(
    const char *path,
    int page_count,
    float width_pt,
    float height_pt,
    char *err_buf,
    size_t err_len
) {
    if (!path || page_count <= 0 || width_pt <= 0.0f || height_pt <= 0.0f) {
        write_err(err_buf, err_len, "invalid blank pdf arguments");
        return -1;
    }

    fz_context *fz = fz_new_context(NULL, NULL, FZ_STORE_DEFAULT);
    if (!fz) {
        write_err(err_buf, err_len, "failed to create mupdf context");
        return -1;
    }

    pdf_document *pdf = NULL;
    int status = 0;
    fz_var(pdf);
    fz_try(fz) {
        pdf = pdf_create_document(fz);
        fz_rect mediabox = fz_make_rect(0.0f, 0.0f, width_pt, height_pt);
        for (int i = 0; i < page_count; i++) {
            pdf_obj *res = pdf_new_dict(fz, pdf, 1);
            fz_buffer *contents = fz_new_buffer(fz, 16);
            pdf_obj *page_obj = pdf_add_page(fz, pdf, mediabox, 0, res, contents);
            pdf_insert_page(fz, pdf, -1, page_obj);
            pdf_drop_obj(fz, page_obj);
            fz_drop_buffer(fz, contents);
            pdf_drop_obj(fz, res);
        }
        pdf_write_options opts = pdf_default_write_options;
        pdf_save_document(fz, pdf, path, &opts);
    } fz_always(fz) {
        if (pdf) pdf_drop_document(fz, pdf);
    } fz_catch(fz) {
        write_err(err_buf, err_len, fz_caught_message(fz));
        status = -1;
    }
    fz_drop_context(fz);
    return status;
}
