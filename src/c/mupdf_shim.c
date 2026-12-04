/* localtime_r and tm_gmtoff, hidden by -std=c11 */
#define _DEFAULT_SOURCE

#include "mupdf_shim.h"

#include <mupdf/fitz.h>
#include <mupdf/pdf.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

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

static void noop_log_cb(void *user, const char *message) {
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
    fz_set_warning_callback(ctx->fz, noop_log_cb, NULL);
    fz_set_error_callback(ctx->fz, noop_log_cb, NULL);

    fz_try(ctx->fz) {
        fz_register_document_handlers(ctx->fz);
    } fz_catch(ctx->fz) {
        tpz_context_free(ctx);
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
    fz_set_warning_callback(clone->fz, noop_log_cb, NULL);
    fz_set_error_callback(clone->fz, noop_log_cb, NULL);
    return clone;
}

const char *tpz_mupdf_version(void) {
    return FZ_VERSION;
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

int tpz_doc_title(TpzContext *ctx, TpzDoc *doc, char *buf, size_t size) {
    return tpz_doc_metadata(ctx, doc, FZ_META_INFO_TITLE, buf, size);
}

int tpz_doc_metadata(TpzContext *ctx, TpzDoc *doc, const char *key, char *buf, size_t size) {
    if (!ctx || !ctx->fz || !doc || !doc->doc || !key || !buf || size == 0) return 0;
    int found = 0;
    pthread_mutex_lock(&doc->doc_mutex);
    fz_try(ctx->fz) {
        int n = fz_lookup_metadata(ctx->fz, doc->doc, key, buf, size);
        found = n > 1;
    } fz_catch(ctx->fz) {
        found = 0;
    }
    pthread_mutex_unlock(&doc->doc_mutex);
    if (!found) buf[0] = 0;
    return found;
}

int tpz_doc_set_metadata(TpzContext *ctx, TpzDoc *doc, const char *key, const char *value) {
    if (!ctx || !ctx->fz || !doc || !doc->doc || !key || !value) return -1;
    int status = 0;
    pthread_mutex_lock(&doc->doc_mutex);
    fz_try(ctx->fz) {
        fz_set_metadata(ctx->fz, doc->doc, key, value);
    } fz_catch(ctx->fz) {
        status = -1;
    }
    pthread_mutex_unlock(&doc->doc_mutex);
    return status;
}

int tpz_now_pdf_date(char *buf, size_t size) {
    if (!buf || size == 0) return -1;
    time_t now = time(NULL);
    struct tm tm;
    if (!localtime_r(&now, &tm)) return -1;
    long off = tm.tm_gmtoff / 60;
    char sign = off < 0 ? '-' : '+';
    if (off < 0) off = -off;
    int n = snprintf(buf, size, "D:%04d%02d%02d%02d%02d%02d%c%02ld'%02ld'", tm.tm_year + 1900, tm.tm_mon + 1,
                     tm.tm_mday, tm.tm_hour, tm.tm_min, tm.tm_sec, sign, off / 60, off % 60);
    return n > 0 && (size_t)n < size ? 0 : -1;
}

int tpz_doc_page_label(TpzContext *ctx, TpzDoc *doc, int page, char *buf, size_t size) {
    if (!ctx || !ctx->fz || !doc || !doc->doc || !buf || size == 0) return 0;
    if (page < 0 || page >= doc->page_count) return 0;
    pdf_document *pdf = pdf_specifics(ctx->fz, doc->doc);
    if (!pdf) return 0;
    int found = 0;
    pthread_mutex_lock(&doc->doc_mutex);
    fz_try(ctx->fz) {
        /* Without /PageLabels MuPDF would number pages itself: report no labels instead */
        if (pdf_dict_getp(ctx->fz, pdf_trailer(ctx->fz, pdf), "Root/PageLabels")) {
            pdf_page_label(ctx->fz, pdf, page, buf, size);
            found = buf[0] != 0;
        }
    } fz_catch(ctx->fz) {
        found = 0;
    }
    pthread_mutex_unlock(&doc->doc_mutex);
    if (!found) buf[0] = 0;
    return found;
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

    /* For PDFs, read each page's crop box and /Rotate straight from the page object
     * (what pdf_bound_page computes) instead of loading the page with its annotations
     * and links: opening a large PDF no longer costs one full page load per page. */
    pdf_document *pdf = pdf_specifics(ctx->fz, doc->doc);

    int status = 0;
    for (int i = 0; i < limit; i++) {
        fz_page *page = NULL;
        fz_var(page);
        fz_try(ctx->fz) {
            fz_rect r;
            if (pdf) {
                fz_rect box;
                fz_matrix ctm;
                pdf_page_obj_transform(ctx->fz, pdf_lookup_page_obj(ctx->fz, pdf, i), &box, &ctm);
                r = fz_transform_rect(box, ctm);
            } else {
                page = fz_load_page(ctx->fz, doc->doc, i);
                r = fz_bound_page(ctx->fz, page);
            }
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

/* Record a PDF page like fz_run_page does (contents, annotations, form widgets), leaving
 * out the annotation whose object number is `hidden_obj_num` */
static fz_display_list *new_display_list_without_annot(fz_context *fz, fz_document *doc, int page_num, int hidden_obj_num) {
    fz_page *page = fz_load_page(fz, doc, page_num);
    fz_display_list *dl = NULL;
    fz_device *dev = NULL;
    fz_var(dl);
    fz_var(dev);
    fz_try(fz) {
        dl = fz_new_display_list(fz, fz_bound_page(fz, page));
        dev = fz_new_list_device(fz, dl);
        fz_run_page_contents(fz, page, dev, fz_identity, NULL);
        pdf_page *ppage = pdf_page_from_fz_page(fz, page);
        for (pdf_annot *a = ppage ? pdf_first_annot(fz, ppage) : NULL; a; a = pdf_next_annot(fz, a)) {
            if (pdf_to_num(fz, pdf_annot_obj(fz, a)) != hidden_obj_num) {
                pdf_run_annot(fz, a, dev, fz_identity, NULL);
            }
        }
        if (ppage) pdf_run_page_widgets(fz, ppage, dev, fz_identity, NULL);
        fz_close_device(fz, dev);
    } fz_always(fz) {
        fz_drop_device(fz, dev);
        fz_drop_page(fz, page);
    } fz_catch(fz) {
        fz_drop_display_list(fz, dl);
        fz_rethrow(fz);
    }
    return dl;
}

TpzDisplayList *tpz_doc_new_display_list(
    TpzContext *ctx,
    TpzDoc *doc,
    int page_num,
    int hidden_obj_num,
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
        if (hidden_obj_num > 0) {
            dl = new_display_list_without_annot(ctx->fz, doc->doc, page_num, hidden_obj_num);
        } else {
            dl = fz_new_display_list_from_page_number(ctx->fz, doc->doc, page_num);
        }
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

/* Hue-preserving luminance inversion onto soft dark charcoal paper (#1e1e22) with warm
 * off-white ink (#e8e8e4); p holds 8-bit R, G, B */
static inline void dark_recolor_pixel(uint8_t *p) {
    const int bg_r = 30, bg_g = 30, bg_b = 34;
    const int span_r = 232 - bg_r;
    const int span_g = 232 - bg_g;
    const int span_b = 228 - bg_b;

    int r = p[0];
    int g = p[1];
    int b = p[2];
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

static void apply_dark_recolor(uint8_t *rgba, int width, int height, int stride) {
    for (int y = 0; y < height; y++) {
        uint8_t *row = rgba + (size_t)y * (size_t)stride;
        for (int x = 0; x < width; x++) dark_recolor_pixel(row + (size_t)x * 4);
    }
}

void tpz_dark_recolor_rgb(const float in[3], float out[3]) {
    uint8_t p[3];
    for (int i = 0; i < 3; i++) {
        float v = in[i] < 0.0f ? 0.0f : (in[i] > 1.0f ? 1.0f : in[i]);
        p[i] = (uint8_t)(v * 255.0f + 0.5f);
    }
    dark_recolor_pixel(p);
    for (int i = 0; i < 3; i++) out[i] = (float)p[i] / 255.0f;
}

static int render_display_list_impl(
    TpzContext *ctx,
    TpzDisplayList *dl,
    float scale,
    int rotation_deg,
    int recolor_dark,
    int bgra,
    const fz_irect *clip_req,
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
        fz_rect scissor = fz_infinite_rect;

        if (clip_req) {
            fz_irect req = fz_make_irect(
                bbox.x0 + clip_req->x0,
                bbox.y0 + clip_req->y0,
                bbox.x0 + clip_req->x1,
                bbox.y0 + clip_req->y1
            );
            bbox = fz_intersect_irect(bbox, req);
            if (fz_is_empty_irect(bbox)) {
                fz_throw(ctx->fz, FZ_ERROR_GENERIC, "tile outside page bounds");
            }
            scissor = fz_rect_from_irect(bbox);
        } else {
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
                if (bbox.x1 - bbox.x0 < 1) bbox.x1 = bbox.x0 + 1;
                if (bbox.y1 - bbox.y0 < 1) bbox.y1 = bbox.y0 + 1;
            }
        }

        int pix_w = bbox.x1 - bbox.x0;
        int pix_h = bbox.y1 - bbox.y0;
        int stride = pix_w * 4;
        size_t total_bytes = (size_t)stride * (size_t)pix_h;

        /* Allocate RGBA8888 buffer directly so MuPDF rasterizes in-place with zero memcpy */
        buf = (uint8_t *)malloc(total_bytes);
        if (!buf) {
            fz_throw(ctx->fz, FZ_ERROR_SYSTEM, "failed to allocate pixmap buffer");
        }

        fz_colorspace *cs = bgra ? fz_device_bgr(ctx->fz) : fz_device_rgb(ctx->fz);
        pix = fz_new_pixmap_with_bbox_and_data(ctx->fz, cs, bbox, NULL, 1, buf);
        fz_clear_pixmap_with_value(ctx->fz, pix, 255);

        dev = fz_new_draw_device(ctx->fz, fz_identity, pix);
        fz_run_display_list(ctx->fz, dl, dev, ctm, scissor, NULL);
        fz_close_device(ctx->fz, dev);
        fz_drop_device(ctx->fz, dev);
        dev = NULL;

        if (recolor_dark && !bgra) {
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

int tpz_render_display_list(
    TpzContext *ctx,
    TpzDisplayList *dl,
    float scale,
    int rotation_deg,
    int recolor_dark,
    const TpzIRect *clip,
    TpzPixmap *out_pix,
    char *err_buf,
    size_t err_len
) {
    if (!clip) {
        return render_display_list_impl(ctx, dl, scale, rotation_deg, recolor_dark, 0, NULL, out_pix, err_buf, err_len);
    }
    if (clip->w <= 0 || clip->h <= 0) {
        write_err(err_buf, err_len, "invalid tile dimensions");
        return -1;
    }
    fz_irect clip_req = fz_make_irect(clip->x, clip->y, clip->x + clip->w, clip->y + clip->h);
    return render_display_list_impl(ctx, dl, scale, rotation_deg, recolor_dark, 0, &clip_req, out_pix, err_buf, err_len);
}

int tpz_doc_render_page_bgra(
    TpzContext *ctx,
    TpzDoc *doc,
    int page_num,
    float scale,
    int rotation_deg,
    TpzPixmap *out_pix,
    char *err_buf,
    size_t err_len
) {
    TpzDisplayList *dl = tpz_doc_new_display_list(ctx, doc, page_num, 0, err_buf, err_len);
    if (!dl) return -1;
    int status = render_display_list_impl(ctx, dl, scale, rotation_deg, 0, 1, NULL, out_pix, err_buf, err_len);
    fz_drop_display_list(ctx->fz, dl);
    return status;
}

static pdf_annot *find_annot_by_obj_num(fz_context *fz, pdf_page *page, int obj_num);

int tpz_doc_render_annot(
    TpzContext *ctx,
    TpzDoc *doc,
    int page_num,
    int obj_num,
    float scale,
    int rotation_deg,
    int recolor_dark,
    TpzPixmap *out_pix,
    char *err_buf,
    size_t err_len
) {
    if (!ctx || !ctx->fz || !doc || !doc->doc || !out_pix || scale <= 0.0f || obj_num <= 0) {
        write_err(err_buf, err_len, "invalid render arguments");
        return -1;
    }
    if (page_num < 0 || page_num >= doc->page_count) {
        write_err(err_buf, err_len, "page index out of range");
        return -1;
    }
    memset(out_pix, 0, sizeof(*out_pix));

    pdf_page *page = NULL;
    fz_pixmap *pix = NULL;
    fz_device *dev = NULL;
    uint8_t *buf = NULL;
    int status = 0;

    pthread_mutex_lock(&doc->doc_mutex);
    pdf_document *pdf = pdf_specifics(ctx->fz, doc->doc);
    fz_var(page);
    fz_var(pix);
    fz_var(dev);
    fz_var(buf);
    fz_try(ctx->fz) {
        if (!pdf) fz_throw(ctx->fz, FZ_ERROR_GENERIC, "not a PDF document");
        page = pdf_load_page(ctx->fz, pdf, page_num);
        pdf_annot *annot = find_annot_by_obj_num(ctx->fz, page, obj_num);
        if (!annot) fz_throw(ctx->fz, FZ_ERROR_GENERIC, "annotation not found");

        fz_matrix ctm = fz_pre_rotate(fz_scale(scale, scale), (float)rotation_deg);
        fz_irect bbox = fz_round_rect(fz_transform_rect(pdf_bound_annot(ctx->fz, annot), ctm));
        int w = bbox.x1 - bbox.x0;
        int h = bbox.y1 - bbox.y0;
        if (w < 1 || h < 1 || w > 8192 || h > 8192) fz_throw(ctx->fz, FZ_ERROR_GENERIC, "annotation too small or large to render");
        int stride = w * 4;
        size_t total = (size_t)stride * (size_t)h;
        buf = (uint8_t *)malloc(total);
        if (!buf) fz_throw(ctx->fz, FZ_ERROR_SYSTEM, "failed to allocate pixmap buffer");

        /* Premultiplied RGBA over transparency */
        pix = fz_new_pixmap_with_bbox_and_data(ctx->fz, fz_device_rgb(ctx->fz), bbox, NULL, 1, buf);
        fz_clear_pixmap(ctx->fz, pix);
        dev = fz_new_draw_device(ctx->fz, fz_identity, pix);
        pdf_run_annot(ctx->fz, annot, dev, ctm, NULL);
        fz_close_device(ctx->fz, dev);

        if (recolor_dark) {
            for (int y = 0; y < h; y++) {
                uint8_t *p = buf + (size_t)y * (size_t)stride;
                for (int x = 0; x < w; x++, p += 4) {
                    int a = p[3];
                    if (a == 0) continue;
                    for (int k = 0; k < 3; k++) p[k] = (uint8_t)((p[k] * 255 + a / 2) / a);
                    dark_recolor_pixel(p);
                    for (int k = 0; k < 3; k++) p[k] = (uint8_t)((p[k] * a + 127) / 255);
                }
            }
        }

        out_pix->samples = buf;
        out_pix->len = total;
        out_pix->width = w;
        out_pix->height = h;
        out_pix->stride = stride;
        buf = NULL;
    } fz_always(ctx->fz) {
        if (dev) fz_drop_device(ctx->fz, dev);
        if (pix) fz_drop_pixmap(ctx->fz, pix);
        if (page) pdf_drop_page(ctx->fz, page);
        if (buf) free(buf);
    } fz_catch(ctx->fz) {
        write_err(err_buf, err_len, fz_caught_message(ctx->fz));
        status = -1;
    }
    pthread_mutex_unlock(&doc->doc_mutex);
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

/* ---- Full-Text Search & Selection Helpers ---- */

static int quads_to_rect_list(const fz_quad *quads, int count, TpzRectList *out) {
    if (count <= 0) return 0;
    TpzRect *rects = (TpzRect *)malloc((size_t)count * sizeof(TpzRect));
    if (!rects) return -1;
    for (int i = 0; i < count; i++) {
        fz_rect r = fz_rect_from_quad(quads[i]);
        rects[i].x0 = r.x0;
        rects[i].y0 = r.y0;
        rects[i].x1 = r.x1;
        rects[i].y1 = r.y1;
    }
    out->items = rects;
    out->count = (size_t)count;
    return 0;
}

/* The text of the line holding `area`, into `hit`: the line whose characters have their
 * centres inside `area`, which also bound the match within the text. Walks into
 * structure blocks. Returns 1 once found. */
static int find_hit_context(fz_stext_block *block, fz_rect area, TpzSearchHit *hit) {
    for (; block; block = block->next) {
        if (block->type == FZ_STEXT_BLOCK_STRUCT) {
            if (block->u.s.down && find_hit_context(block->u.s.down->first_block, area, hit)) return 1;
            continue;
        }
        if (block->type != FZ_STEXT_BLOCK_TEXT) continue;
        if (!fz_is_valid_rect(fz_intersect_rect(block->bbox, area))) continue;
        for (fz_stext_line *line = block->u.t.first_line; line; line = line->next) {
            if (!fz_is_valid_rect(fz_intersect_rect(line->bbox, area))) continue;
            size_t cap = 64, len = 0;
            char *text = (char *)malloc(cap);
            if (!text) return 0;
            int start = -1, end = -1;
            for (fz_stext_char *ch = line->first_char; ch; ch = ch->next) {
                char utf8[8];
                int n = fz_runetochar(utf8, ch->c);
                if (len + (size_t)n + 1 > cap) {
                    cap *= 2;
                    char *grown = (char *)realloc(text, cap);
                    if (!grown) { free(text); return 0; }
                    text = grown;
                }
                fz_point mid = { (ch->quad.ul.x + ch->quad.lr.x) * 0.5f, (ch->quad.ul.y + ch->quad.lr.y) * 0.5f };
                if (fz_is_point_inside_rect(mid, area)) {
                    if (start < 0) start = (int)len;
                    end = (int)(len + (size_t)n);
                }
                memcpy(text + len, utf8, (size_t)n);
                len += (size_t)n;
            }
            text[len] = 0;
            if (start < 0) { free(text); continue; }
            hit->context = text;
            hit->match_start = start;
            hit->match_len = end - start;
            return 1;
        }
    }
    return 0;
}

_Static_assert(TPZ_SEARCH_IGNORE_CASE == FZ_SEARCH_IGNORE_CASE, "search flags");
_Static_assert(TPZ_SEARCH_IGNORE_DIACRITICS == FZ_SEARCH_IGNORE_DIACRITICS, "search flags");
_Static_assert(TPZ_SEARCH_REGEXP == FZ_SEARCH_REGEXP, "search flags");

int tpz_search_needle_valid(TpzContext *ctx, const char *needle, int options) {
    if (!ctx || !ctx->fz || !needle) return 0;
    fz_search *search = NULL;
    int ok = 1;
    fz_var(search);
    fz_try(ctx->fz) {
        search = fz_new_search(ctx->fz, needle, (fz_search_options)options);
    } fz_always(ctx->fz) {
        fz_drop_search(ctx->fz, search);
    } fz_catch(ctx->fz) {
        ok = 0;
    }
    return ok;
}

int tpz_doc_search_page_hits(
    TpzContext *ctx,
    TpzDoc *doc,
    int page_num,
    const char *needle,
    int options,
    TpzSearchHitList *out
) {
    if (!ctx || !ctx->fz || !doc || !doc->doc || !needle || !needle[0] || !out) return -1;
    memset(out, 0, sizeof(*out));
    if (page_num < 0 || page_num >= doc->page_count) return 0;

    fz_quad quads[512];
    fz_stext_page *stext = NULL;
    TpzSearchHit *hits = NULL;
    int hit_count = 0;
    int status = 0;

    pthread_mutex_lock(&doc->doc_mutex);
    fz_var(stext);
    fz_var(hits);
    fz_try(ctx->fz) {
        stext = fz_new_stext_page_from_page_number(ctx->fz, doc->doc, page_num, NULL);
        hit_count = fz_match_stext_page(ctx->fz, stext, needle, NULL, quads, 512, (fz_search_options)options);
        if (hit_count > 0) {
            hits = (TpzSearchHit *)calloc((size_t)hit_count, sizeof(TpzSearchHit));
            if (!hits) fz_throw(ctx->fz, FZ_ERROR_SYSTEM, "out of memory");
            for (int i = 0; i < hit_count; i++) {
                fz_rect r = fz_rect_from_quad(quads[i]);
                hits[i].rect = (TpzRect){ r.x0, r.y0, r.x1, r.y1 };
                /* A little slack, so characters drawn at the box's edge count */
                find_hit_context(stext->first_block, fz_expand_rect(r, 0.5f), &hits[i]);
            }
        }
    } fz_always(ctx->fz) {
        if (stext) fz_drop_stext_page(ctx->fz, stext);
    } fz_catch(ctx->fz) {
        status = -1;
    }
    pthread_mutex_unlock(&doc->doc_mutex);

    if (status != 0) {
        if (hits) {
            for (int i = 0; i < hit_count; i++) free(hits[i].context);
            free(hits);
        }
        return -1;
    }
    out->items = hits;
    out->count = hits ? (size_t)hit_count : 0;
    return 0;
}

void tpz_search_hits_free(TpzSearchHitList *list) {
    if (!list) return;
    for (size_t i = 0; i < list->count; i++) free(list->items[i].context);
    free(list->items);
    list->items = NULL;
    list->count = 0;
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

static int line_at(fz_stext_block *block, fz_point p) {
    for (; block; block = block->next) {
        if (block->type == FZ_STEXT_BLOCK_STRUCT) {
            if (block->u.s.down && line_at(block->u.s.down->first_block, p)) return 1;
            continue;
        }
        if (block->type != FZ_STEXT_BLOCK_TEXT || !fz_is_point_inside_rect(p, block->bbox)) continue;
        for (fz_stext_line *line = block->u.t.first_line; line; line = line->next) {
            if (fz_is_point_inside_rect(p, line->bbox)) return 1;
        }
    }
    return 0;
}

/* The topmost image block holding p (images later in the list are drawn over earlier ones) */
static fz_stext_block *image_at(fz_stext_block *block, fz_point p) {
    fz_stext_block *found = NULL;
    for (; block; block = block->next) {
        if (block->type == FZ_STEXT_BLOCK_STRUCT) {
            fz_stext_block *inner = block->u.s.down ? image_at(block->u.s.down->first_block, p) : NULL;
            if (inner) found = inner;
            continue;
        }
        if (block->type == FZ_STEXT_BLOCK_IMAGE && fz_is_point_inside_rect(p, block->bbox)) found = block;
    }
    return found;
}

/* Caller must hold doc->doc_mutex and drop the page with fz_drop_stext_page */
static fz_stext_page *new_stext_with_images_locked(TpzContext *ctx, TpzDoc *doc, int page_num) {
    fz_stext_options opts;
    memset(&opts, 0, sizeof(opts));
    opts.flags = FZ_STEXT_PRESERVE_IMAGES;
    return fz_new_stext_page_from_page_number(ctx->fz, doc->doc, page_num, &opts);
}

static void collect_image_rects(fz_stext_block *block, TpzRectList *out, size_t *cap) {
    for (; block; block = block->next) {
        if (block->type == FZ_STEXT_BLOCK_STRUCT) {
            if (block->u.s.down) collect_image_rects(block->u.s.down->first_block, out, cap);
            continue;
        }
        if (block->type != FZ_STEXT_BLOCK_IMAGE) continue;
        if (out->count == *cap) {
            size_t grown_cap = *cap ? *cap * 2 : 8;
            TpzRect *grown = (TpzRect *)realloc(out->items, grown_cap * sizeof(TpzRect));
            if (!grown) return;
            out->items = grown;
            *cap = grown_cap;
        }
        fz_rect r = block->bbox;
        out->items[out->count++] = (TpzRect){ r.x0, r.y0, r.x1, r.y1 };
    }
}

int tpz_doc_page_image_rects(TpzContext *ctx, TpzDoc *doc, int page_num, TpzRectList *out) {
    if (!ctx || !ctx->fz || !doc || !doc->doc || !out) return -1;
    memset(out, 0, sizeof(*out));
    if (page_num < 0 || page_num >= doc->page_count) return -1;
    int status = 0;
    size_t cap = 0;
    fz_stext_page *stext = NULL;
    pthread_mutex_lock(&doc->doc_mutex);
    fz_var(stext);
    fz_try(ctx->fz) {
        stext = new_stext_with_images_locked(ctx, doc, page_num);
        collect_image_rects(stext->first_block, out, &cap);
    } fz_always(ctx->fz) {
        fz_drop_stext_page(ctx->fz, stext);
    } fz_catch(ctx->fz) {
        status = -1;
    }
    pthread_mutex_unlock(&doc->doc_mutex);
    if (status != 0) tpz_rects_free(out);
    return status;
}

int tpz_doc_extract_image(TpzContext *ctx, TpzDoc *doc, int page_num, float x, float y, unsigned char **bytes, size_t *len, int *format) {
    if (!ctx || !ctx->fz || !doc || !doc->doc || !bytes || !len || !format) return -1;
    *bytes = NULL;
    *len = 0;
    *format = TPZ_IMAGE_PNG;
    if (page_num < 0 || page_num >= doc->page_count) return -1;
    int status = -1;
    fz_stext_page *stext = NULL;
    fz_pixmap *pix = NULL;
    fz_pixmap *rgb = NULL;
    fz_buffer *buf = NULL;
    pthread_mutex_lock(&doc->doc_mutex);
    fz_var(stext);
    fz_var(pix);
    fz_var(rgb);
    fz_var(buf);
    fz_try(ctx->fz) {
        stext = new_stext_with_images_locked(ctx, doc, page_num);
        fz_stext_block *block = image_at(stext->first_block, fz_make_point(x, y));
        if (!block) fz_throw(ctx->fz, FZ_ERROR_GENERIC, "no image there");
        fz_image *image = block->u.i.image;
        fz_compressed_buffer *cbuf = fz_compressed_image_buffer(ctx->fz, image);
        fz_buffer *src;
        if (cbuf && cbuf->buffer && cbuf->params.type == FZ_IMAGE_JPEG) {
            /* A JPEG as embedded, byte for byte: no re-encoding */
            src = cbuf->buffer;
            *format = TPZ_IMAGE_JPEG;
        } else {
            /* The image's own pixels, at its full resolution */
            pix = fz_get_pixmap_from_image(ctx->fz, image, NULL, NULL, NULL, NULL);
            fz_pixmap *out = pix;
            /* PNG holds gray or RGB: convert CMYK, Lab, indexed… */
            fz_colorspace *cs = fz_pixmap_colorspace(ctx->fz, pix);
            if (cs && !fz_colorspace_is_gray(ctx->fz, cs) && !fz_colorspace_is_rgb(ctx->fz, cs)) {
                rgb = fz_convert_pixmap(ctx->fz, pix, fz_device_rgb(ctx->fz), NULL, NULL, fz_default_color_params, 1);
                out = rgb;
            }
            buf = fz_new_buffer_from_pixmap_as_png(ctx->fz, out, fz_default_color_params);
            src = buf;
        }
        unsigned char *data = NULL;
        size_t n = fz_buffer_storage(ctx->fz, src, &data);
        *bytes = (unsigned char *)malloc(n);
        if (!*bytes) fz_throw(ctx->fz, FZ_ERROR_SYSTEM, "out of memory");
        memcpy(*bytes, data, n);
        *len = n;
        status = 0;
    } fz_always(ctx->fz) {
        fz_drop_buffer(ctx->fz, buf);
        fz_drop_pixmap(ctx->fz, rgb);
        fz_drop_pixmap(ctx->fz, pix);
        fz_drop_stext_page(ctx->fz, stext);
    } fz_catch(ctx->fz) {
        status = -1;
    }
    pthread_mutex_unlock(&doc->doc_mutex);
    return status;
}

/* ---- Fonts ---- */

typedef struct NumSet {
    int *nums;
    size_t len, cap;
} NumSet;

/* Whether `num` is new to the set, adding it; direct objects (num 0) always are */
static int numset_add(fz_context *fz, NumSet *set, int num) {
    if (num <= 0) return 1;
    for (size_t i = 0; i < set->len; i++)
        if (set->nums[i] == num) return 0;
    if (set->len == set->cap) {
        size_t cap = set->cap ? set->cap * 2 : 64;
        int *nums = realloc(set->nums, cap * sizeof(*nums));
        if (!nums) fz_throw(fz, FZ_ERROR_SYSTEM, "out of memory");
        set->nums = nums;
        set->cap = cap;
    }
    set->nums[set->len++] = num;
    return 1;
}

typedef struct FontScan {
    TpzFontList list;
    size_t cap;
    NumSet fonts, forms;
} FontScan;

/* The name of an encoding, without the "Encoding" of "WinAnsiEncoding" */
static void encoding_name(const char *name, char *buf, size_t size) {
    size_t n = strlen(name);
    if (n > 8 && strcmp(name + n - 8, "Encoding") == 0) n -= 8;
    snprintf(buf, size, "%.*s", (int)n, name);
}

static int is_standard_font(const char *name) {
    static const char *const base14[] = {
        "Courier", "Courier-Bold", "Courier-Oblique", "Courier-BoldOblique",
        "Helvetica", "Helvetica-Bold", "Helvetica-Oblique", "Helvetica-BoldOblique",
        "Times-Roman", "Times-Bold", "Times-Italic", "Times-BoldItalic",
        "Symbol", "ZapfDingbats",
    };
    for (size_t i = 0; i < sizeof(base14) / sizeof(base14[0]); i++)
        if (strcmp(name, base14[i]) == 0) return 1;
    return 0;
}

static void font_info(fz_context *fz, pdf_obj *font, TpzFontInfo *fi) {
    memset(fi, 0, sizeof(*fi));
    pdf_obj *subtype = pdf_dict_get(fz, font, PDF_NAME(Subtype));
    int cid = pdf_name_eq(fz, subtype, PDF_NAME(Type0));
    int type3 = pdf_name_eq(fz, subtype, PDF_NAME(Type3));
    pdf_obj *described = font;
    if (cid) {
        pdf_obj *descendant = pdf_array_get(fz, pdf_dict_get(fz, font, PDF_NAME(DescendantFonts)), 0);
        if (descendant) described = descendant;
    }
    pdf_obj *desc = pdf_dict_get(fz, described, PDF_NAME(FontDescriptor));
    pdf_obj *file3 = pdf_dict_get(fz, desc, PDF_NAME(FontFile3));
    int otf = pdf_name_eq(fz, pdf_dict_get(fz, file3, PDF_NAME(Subtype)), PDF_NAME(OpenType));
    fi->embedded = type3 || file3 || pdf_dict_get(fz, desc, PDF_NAME(FontFile)) ||
                   pdf_dict_get(fz, desc, PDF_NAME(FontFile2));

    const char *type;
    if (cid) {
        int truetype = pdf_name_eq(fz, pdf_dict_get(fz, described, PDF_NAME(Subtype)), PDF_NAME(CIDFontType2));
        type = otf ? "OpenType (CID)" : truetype ? "TrueType (CID)" : file3 ? "Type 1C (CID)" : "Type 1 (CID)";
    } else if (type3) {
        type = "Type 3";
    } else if (pdf_name_eq(fz, subtype, PDF_NAME(TrueType))) {
        type = otf ? "OpenType" : "TrueType";
    } else {
        type = otf ? "OpenType" : file3 ? "Type 1C" : "Type 1";
    }
    snprintf(fi->type, sizeof(fi->type), "%s", type);

    const char *name = pdf_to_name(fz, pdf_dict_get(fz, font, PDF_NAME(BaseFont)));
    if (!*name) name = pdf_to_name(fz, pdf_dict_get(fz, font, PDF_NAME(Name)));
    int prefix = 1;
    for (int i = 0; i < 6; i++)
        if (name[i] < 'A' || name[i] > 'Z') prefix = 0;
    if (prefix && name[6] == '+') {
        fi->subset = 1;
        name += 7;
    }
    snprintf(fi->name, sizeof(fi->name), "%s", *name ? name : "Unnamed");
    fi->standard = !fi->embedded && is_standard_font(name);

    pdf_obj *enc = pdf_dict_get(fz, font, PDF_NAME(Encoding));
    if (pdf_is_name(fz, enc)) {
        encoding_name(pdf_to_name(fz, enc), fi->encoding, sizeof(fi->encoding));
    } else if (pdf_is_stream(fz, enc)) {
        /* An embedded CMap */
        const char *cmap = pdf_to_name(fz, pdf_dict_gets(fz, enc, "CMapName"));
        snprintf(fi->encoding, sizeof(fi->encoding), "%s", *cmap ? cmap : "Custom");
    } else if (pdf_is_dict(fz, enc)) {
        pdf_obj *base = pdf_dict_get(fz, enc, PDF_NAME(BaseEncoding));
        if (pdf_dict_get(fz, enc, PDF_NAME(Differences)) || !pdf_is_name(fz, base))
            snprintf(fi->encoding, sizeof(fi->encoding), "Custom");
        else
            encoding_name(pdf_to_name(fz, base), fi->encoding, sizeof(fi->encoding));
    } else {
        snprintf(fi->encoding, sizeof(fi->encoding), "Built-in");
    }
}

static void scan_add_font(fz_context *fz, FontScan *scan, pdf_obj *font) {
    if (!pdf_is_dict(fz, font) || !numset_add(fz, &scan->fonts, pdf_to_num(fz, font))) return;
    TpzFontInfo fi;
    font_info(fz, font, &fi);
    /* Fonts alike in all but their object, as subsets of one font often are, show once */
    for (size_t i = 0; i < scan->list.count; i++)
        if (memcmp(&scan->list.items[i], &fi, sizeof(fi)) == 0) return;
    if (scan->list.count == scan->cap) {
        size_t cap = scan->cap ? scan->cap * 2 : 16;
        TpzFontInfo *items = realloc(scan->list.items, cap * sizeof(*items));
        if (!items) fz_throw(fz, FZ_ERROR_SYSTEM, "out of memory");
        scan->list.items = items;
        scan->cap = cap;
    }
    scan->list.items[scan->list.count++] = fi;
}

static void scan_resources(fz_context *fz, FontScan *scan, pdf_obj *res, int depth);

/* A form XObject or appearance stream, once */
static void scan_form(fz_context *fz, FontScan *scan, pdf_obj *form, int depth) {
    if (!pdf_is_stream(fz, form) || !numset_add(fz, &scan->forms, pdf_to_num(fz, form))) return;
    scan_resources(fz, scan, pdf_dict_get(fz, form, PDF_NAME(Resources)), depth + 1);
}

static void scan_resources(fz_context *fz, FontScan *scan, pdf_obj *res, int depth) {
    if (!pdf_is_dict(fz, res) || depth > 32) return;
    pdf_obj *fonts = pdf_dict_get(fz, res, PDF_NAME(Font));
    for (int i = 0, n = pdf_dict_len(fz, fonts); i < n; i++)
        scan_add_font(fz, scan, pdf_dict_get_val(fz, fonts, i));
    pdf_obj *xobjects = pdf_dict_get(fz, res, PDF_NAME(XObject));
    for (int i = 0, n = pdf_dict_len(fz, xobjects); i < n; i++) {
        pdf_obj *x = pdf_dict_get_val(fz, xobjects, i);
        if (pdf_name_eq(fz, pdf_dict_get(fz, x, PDF_NAME(Subtype)), PDF_NAME(Form))) scan_form(fz, scan, x, depth);
    }
}

int tpz_doc_list_fonts(TpzContext *ctx, TpzDoc *doc, TpzFontList *out) {
    if (!ctx || !ctx->fz || !doc || !doc->doc || !out) return -1;
    memset(out, 0, sizeof(*out));
    pdf_document *pdf = pdf_specifics(ctx->fz, doc->doc);
    if (!pdf) return 0;
    fz_context *fz = ctx->fz;
    FontScan scan;
    memset(&scan, 0, sizeof(scan));
    int status = 0;
    pthread_mutex_lock(&doc->doc_mutex);
    fz_try(fz) {
        for (int p = 0, n = pdf_count_pages(fz, pdf); p < n; p++) {
            pdf_obj *page = pdf_lookup_page_obj(fz, pdf, p);
            scan_resources(fz, &scan, pdf_dict_get_inheritable(fz, page, PDF_NAME(Resources)), 0);
            pdf_obj *annots = pdf_dict_get(fz, page, PDF_NAME(Annots));
            for (int a = 0, na = pdf_array_len(fz, annots); a < na; a++) {
                pdf_obj *normal = pdf_dict_getp(fz, pdf_array_get(fz, annots, a), "AP/N");
                if (pdf_is_stream(fz, normal)) {
                    scan_form(fz, &scan, normal, 0);
                } else {
                    /* One appearance per state, as a checkbox's on and off */
                    for (int s = 0, ns = pdf_dict_len(fz, normal); s < ns; s++)
                        scan_form(fz, &scan, pdf_dict_get_val(fz, normal, s), 0);
                }
            }
        }
    } fz_always(fz) {
        pthread_mutex_unlock(&doc->doc_mutex);
        free(scan.fonts.nums);
        free(scan.forms.nums);
    } fz_catch(fz) {
        free(scan.list.items);
        scan.list.items = NULL;
        scan.list.count = 0;
        status = -1;
    }
    *out = scan.list;
    return status;
}

void tpz_fonts_free(TpzFontList *list) {
    if (!list) return;
    free(list->items);
    list->items = NULL;
    list->count = 0;
}

int tpz_doc_is_linearized(TpzContext *ctx, TpzDoc *doc) {
    if (!ctx || !ctx->fz || !doc || !doc->doc) return 0;
    pdf_document *pdf = pdf_specifics(ctx->fz, doc->doc);
    if (!pdf) return 0;
    int linearized = 0;
    pthread_mutex_lock(&doc->doc_mutex);
    fz_try(ctx->fz) linearized = pdf_doc_was_linearized(ctx->fz, pdf);
    fz_catch(ctx->fz) linearized = 0;
    pthread_mutex_unlock(&doc->doc_mutex);
    return linearized;
}

static int action_is_js(fz_context *fz, pdf_obj *action) {
    return pdf_name_eq(fz, pdf_dict_get(fz, action, PDF_NAME(S)), PDF_NAME(JavaScript));
}

/* An action, or any of an additional-actions dictionary's, runs JavaScript */
static int actions_have_js(fz_context *fz, pdf_obj *obj) {
    if (action_is_js(fz, pdf_dict_get(fz, obj, PDF_NAME(A)))) return 1;
    pdf_obj *aa = pdf_dict_get(fz, obj, PDF_NAME(AA));
    for (int i = 0, n = pdf_dict_len(fz, aa); i < n; i++)
        if (action_is_js(fz, pdf_dict_get_val(fz, aa, i))) return 1;
    return 0;
}

static int field_has_js(fz_context *fz, pdf_obj *field, int depth) {
    if (depth > 32) return 0;
    if (actions_have_js(fz, field)) return 1;
    pdf_obj *kids = pdf_dict_get(fz, field, PDF_NAME(Kids));
    for (int i = 0, n = pdf_array_len(fz, kids); i < n; i++)
        if (field_has_js(fz, pdf_array_get(fz, kids, i), depth + 1)) return 1;
    return 0;
}

int tpz_doc_has_javascript(TpzContext *ctx, TpzDoc *doc) {
    if (!ctx || !ctx->fz || !doc || !doc->doc) return 0;
    pdf_document *pdf = pdf_specifics(ctx->fz, doc->doc);
    if (!pdf) return 0;
    fz_context *fz = ctx->fz;
    int found = 0;
    pthread_mutex_lock(&doc->doc_mutex);
    fz_try(fz) {
        pdf_obj *root = pdf_dict_get(fz, pdf_trailer(fz, pdf), PDF_NAME(Root));
        found = pdf_dict_getp(fz, root, "Names/JavaScript") != NULL ||
                action_is_js(fz, pdf_dict_gets(fz, root, "OpenAction")) || actions_have_js(fz, root);
        pdf_obj *fields = pdf_dict_getp(fz, root, "AcroForm/Fields");
        for (int i = 0, n = pdf_array_len(fz, fields); !found && i < n; i++)
            found = field_has_js(fz, pdf_array_get(fz, fields, i), 0);
        for (int p = 0, n = pdf_count_pages(fz, pdf); !found && p < n; p++) {
            pdf_obj *page = pdf_lookup_page_obj(fz, pdf, p);
            found = actions_have_js(fz, page);
            pdf_obj *annots = pdf_dict_get(fz, page, PDF_NAME(Annots));
            for (int a = 0, na = pdf_array_len(fz, annots); !found && a < na; a++)
                found = actions_have_js(fz, pdf_array_get(fz, annots, a));
        }
    } fz_catch(fz) {
        found = 0;
    }
    pthread_mutex_unlock(&doc->doc_mutex);
    return found;
}

void tpz_bytes_free(unsigned char *bytes) {
    free(bytes);
}

int tpz_doc_text_at(TpzContext *ctx, TpzDoc *doc, int page_num, float x, float y) {
    if (!ctx || !ctx->fz || !doc || !doc->doc) return 0;
    if (page_num < 0 || page_num >= doc->page_count) return 0;
    int found = 0;
    pthread_mutex_lock(&doc->doc_mutex);
    fz_stext_page *stext = ensure_stext_page_locked(ctx, doc, page_num);
    if (stext) found = line_at(stext->first_block, fz_make_point(x, y));
    pthread_mutex_unlock(&doc->doc_mutex);
    return found;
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

    fz_quad quads[1024];
    int count = 0;
    int status = 0;

    pthread_mutex_lock(&doc->doc_mutex);
    fz_stext_page *stext = ensure_stext_page_locked(ctx, doc, page_num);
    if (stext) {
        fz_try(ctx->fz) {
            count = fz_highlight_selection(ctx->fz, stext, fz_make_point(ax, ay), fz_make_point(bx, by), quads, 1024);
        } fz_catch(ctx->fz) {
            status = -1;
        }
    }
    pthread_mutex_unlock(&doc->doc_mutex);

    if (status != 0) return -1;
    return quads_to_rect_list(quads, count, out);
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

static void copy_pdf_color(int ncomp, const float src[4], float dst[3]) {
    if (ncomp == 3) {
        dst[0] = src[0];
        dst[1] = src[1];
        dst[2] = src[2];
    } else if (ncomp == 1) {
        dst[0] = src[0];
        dst[1] = src[0];
        dst[2] = src[0];
    }
}

typedef int (*PdfBoolQueryFn)(fz_context *fz, pdf_document *pdf);

static int pdf_query_bool(TpzContext *ctx, TpzDoc *doc, int require_journal, PdfBoolQueryFn fn) {
    if (!ctx || !ctx->fz || !doc || !doc->doc) return 0;
    int res = 0;
    pthread_mutex_lock(&doc->doc_mutex);
    pdf_document *pdf = pdf_specifics(ctx->fz, doc->doc);
    if (pdf && (!require_journal || pdf->journal)) {
        fz_try(ctx->fz) {
            res = fn(ctx->fz, pdf) ? 1 : 0;
        } fz_catch(ctx->fz) {
            res = 0;
        }
    }
    pthread_mutex_unlock(&doc->doc_mutex);
    return res;
}

int tpz_doc_is_pdf(TpzContext *ctx, TpzDoc *doc) {
    if (!ctx || !ctx->fz || !doc || !doc->doc) return 0;
    pthread_mutex_lock(&doc->doc_mutex);
    int is_pdf = pdf_specifics(ctx->fz, doc->doc) != NULL ? 1 : 0;
    pthread_mutex_unlock(&doc->doc_mutex);
    return is_pdf;
}

int tpz_doc_has_unsaved_changes(TpzContext *ctx, TpzDoc *doc) {
    return pdf_query_bool(ctx, doc, 0, pdf_has_unsaved_changes);
}

int tpz_doc_can_save_incrementally(TpzContext *ctx, TpzDoc *doc) {
    return pdf_query_bool(ctx, doc, 0, pdf_can_be_saved_incrementally);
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
                copy_pdf_color(ncomp, col, dst->color);

                if (raw_type == PDF_ANNOT_FREE_TEXT && pdf_annot_has_default_appearance(ctx->fz, a)) {
                    const char *font = NULL;
                    float fsize = 12.0f;
                    int dn = 0;
                    float dcol[4] = { 0, 0, 0, 0 };
                    pdf_annot_default_appearance(ctx->fz, a, &font, &fsize, &dn, dcol);
                    if (font && font[0]) {
                        snprintf(dst->font_name, sizeof(dst->font_name), "%s", font);
                    }
                    if (fsize > 1.0f) dst->font_size = fsize;
                    copy_pdf_color(dn, dcol, dst->color);
                }
                if (raw_type == PDF_ANNOT_INK) dst->border_width = pdf_annot_border_width(ctx->fz, a);

                if (raw_type == PDF_ANNOT_WIDGET) {
                    dst->widget_type = map_widget_type(pdf_widget_type(ctx->fz, a));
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

typedef void (*PdfPageOpFn)(fz_context *fz, pdf_document *pdf, pdf_page *page, pdf_annot *target, void *ud);

static int run_pdf_page_op(
    TpzContext *ctx,
    TpzDoc *doc,
    int page_num,
    const char *op_name,
    int merge,
    int target_obj_num,
    PdfPageOpFn fn,
    void *ud,
    char *err_buf,
    size_t err_len
) {
    if (!ctx || !ctx->fz || !doc || !doc->doc) {
        write_err(err_buf, err_len, "invalid document arguments");
        return -1;
    }
    if (page_num < 0 || page_num >= doc->page_count) {
        write_err(err_buf, err_len, "page index out of range");
        return -1;
    }

    pdf_page *page = NULL;
    int op_started = 0;
    int status = 0;

    pthread_mutex_lock(&doc->doc_mutex);
    pdf_document *pdf = pdf_specifics(ctx->fz, doc->doc);
    if (!pdf) {
        pthread_mutex_unlock(&doc->doc_mutex);
        write_err(err_buf, err_len, "annotations are only supported on PDF documents");
        return -1;
    }

    fz_var(page);
    fz_var(op_started);
    fz_try(ctx->fz) {
        ensure_journal_locked(ctx->fz, pdf);
        if (merge && pdf_can_undo(ctx->fz, pdf)) {
            pdf_begin_implicit_operation(ctx->fz, pdf);
        } else {
            pdf_begin_operation(ctx->fz, pdf, op_name);
        }
        op_started = 1;
        page = pdf_load_page(ctx->fz, pdf, page_num);
        pdf_annot *target = NULL;
        if (target_obj_num > 0) {
            target = find_annot_by_obj_num(ctx->fz, page, target_obj_num);
            if (!target) {
                fz_throw(ctx->fz, FZ_ERROR_GENERIC, "annotation not found");
            }
        }
        fn(ctx->fz, pdf, page, target, ud);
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

typedef struct HighlightOp {
    const fz_quad *quads;
    int count;
    const float *rgb;
    float opacity;
    int out_obj_num;
} HighlightOp;

static void op_add_highlight(fz_context *fz, pdf_document *pdf, pdf_page *page, pdf_annot *target, void *ud) {
    (void)pdf;
    (void)target;
    HighlightOp *op = (HighlightOp *)ud;
    pdf_annot *annot = NULL;
    fz_var(annot);
    fz_try(fz) {
        annot = pdf_create_annot(fz, page, PDF_ANNOT_HIGHLIGHT);
        pdf_set_annot_quad_points(fz, annot, op->count, op->quads);
        pdf_set_annot_color(fz, annot, 3, op->rgb);
        pdf_set_annot_opacity(fz, annot, op->opacity > 0.0f ? op->opacity : 0.45f);
        pdf_update_annot(fz, annot);
        pdf_obj *obj = pdf_annot_obj(fz, annot);
        if (obj) op->out_obj_num = pdf_to_num(fz, obj);
    } fz_always(fz) {
        if (annot) pdf_drop_annot(fz, annot);
    } fz_catch(fz) {
        fz_rethrow(fz);
    }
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
    if (!rects || count == 0 || !rgb) {
        write_err(err_buf, err_len, "invalid highlight arguments");
        return -1;
    }

    fz_quad *quads = (fz_quad *)malloc(count * sizeof(fz_quad));
    if (!quads) {
        write_err(err_buf, err_len, "out of memory");
        return -1;
    }
    for (size_t i = 0; i < count; i++) {
        quads[i] = fz_quad_from_rect(fz_make_rect(rects[i].x0, rects[i].y0, rects[i].x1, rects[i].y1));
    }

    HighlightOp op = { quads, (int)count, rgb, opacity, 0 };
    int status = run_pdf_page_op(ctx, doc, page_num, "Add Highlight", 0, 0, op_add_highlight, &op, err_buf, err_len);
    free(quads);
    if (status == 0 && out_obj_num) *out_obj_num = op.out_obj_num;
    return status;
}

typedef struct FreeTextOp {
    TpzRect rect;
    const char *text;
    const char *font_name;
    float font_size;
    const float *rgb;
    int out_obj_num;
} FreeTextOp;

static void op_add_freetext(fz_context *fz, pdf_document *pdf, pdf_page *page, pdf_annot *target, void *ud) {
    (void)pdf;
    (void)target;
    FreeTextOp *op = (FreeTextOp *)ud;
    pdf_annot *annot = NULL;
    fz_var(annot);
    fz_try(fz) {
        annot = pdf_create_annot(fz, page, PDF_ANNOT_FREE_TEXT);
        pdf_set_annot_intent(fz, annot, PDF_ANNOT_IT_FREETEXT_TYPEWRITER);
        pdf_set_annot_rect(fz, annot, fz_make_rect(op->rect.x0, op->rect.y0, op->rect.x1, op->rect.y1));
        pdf_set_annot_border_width(fz, annot, 0.0f);
        float transparent_bg[1] = { 0.0f };
        pdf_set_annot_color(fz, annot, 0, transparent_bg);
        pdf_set_annot_default_appearance(fz, annot, op->font_name, op->font_size > 1.0f ? op->font_size : 12.0f, 3, op->rgb);
        pdf_set_annot_contents(fz, annot, op->text);
        pdf_update_annot(fz, annot);
        pdf_obj *obj = pdf_annot_obj(fz, annot);
        if (obj) op->out_obj_num = pdf_to_num(fz, obj);
    } fz_always(fz) {
        if (annot) pdf_drop_annot(fz, annot);
    } fz_catch(fz) {
        fz_rethrow(fz);
    }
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
    if (!text || !rgb) {
        write_err(err_buf, err_len, "invalid freetext arguments");
        return -1;
    }
    FreeTextOp op = { rect, text, (font_name && font_name[0]) ? font_name : "Helv", font_size, rgb, 0 };
    int status = run_pdf_page_op(ctx, doc, page_num, "Add Text", 0, 0, op_add_freetext, &op, err_buf, err_len);
    if (status == 0 && out_obj_num) *out_obj_num = op.out_obj_num;
    return status;
}

static void op_update_freetext(fz_context *fz, pdf_document *pdf, pdf_page *page, pdf_annot *annot, void *ud) {
    (void)pdf;
    (void)page;
    FreeTextOp *op = (FreeTextOp *)ud;
    pdf_set_annot_rect(fz, annot, fz_make_rect(op->rect.x0, op->rect.y0, op->rect.x1, op->rect.y1));
    pdf_set_annot_default_appearance(fz, annot, op->font_name, op->font_size > 1.0f ? op->font_size : 12.0f, 3, op->rgb);
    pdf_set_annot_contents(fz, annot, op->text);
    pdf_update_annot(fz, annot);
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
    int merge,
    char *err_buf,
    size_t err_len
) {
    if (!text || !rgb || obj_num <= 0) {
        write_err(err_buf, err_len, "invalid freetext update arguments");
        return -1;
    }
    FreeTextOp op = { rect, text, (font_name && font_name[0]) ? font_name : "Helv", font_size, rgb, 0 };
    return run_pdf_page_op(ctx, doc, page_num, "Edit Text", merge, obj_num, op_update_freetext, &op, err_buf, err_len);
}

typedef struct InkOp {
    const int *stroke_counts;
    int stroke_num;
    const fz_point *pts;
    float stroke_width;
    const float *rgb;
    float opacity;
    int out_obj_num;
} InkOp;

static void op_add_ink(fz_context *fz, pdf_document *pdf, pdf_page *page, pdf_annot *target, void *ud) {
    (void)pdf;
    (void)target;
    InkOp *op = (InkOp *)ud;
    pdf_annot *annot = NULL;
    fz_var(annot);
    fz_try(fz) {
        annot = pdf_create_annot(fz, page, PDF_ANNOT_INK);
        pdf_set_annot_ink_list(fz, annot, op->stroke_num, op->stroke_counts, op->pts);
        pdf_set_annot_border_width(fz, annot, op->stroke_width > 0.2f ? op->stroke_width : 2.0f);
        pdf_set_annot_color(fz, annot, 3, op->rgb);
        pdf_set_annot_opacity(fz, annot, op->opacity > 0.0f ? op->opacity : 1.0f);
        pdf_update_annot(fz, annot);
        pdf_obj *obj = pdf_annot_obj(fz, annot);
        if (obj) op->out_obj_num = pdf_to_num(fz, obj);
    } fz_always(fz) {
        if (annot) pdf_drop_annot(fz, annot);
    } fz_catch(fz) {
        fz_rethrow(fz);
    }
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
    if (!stroke_counts || stroke_num <= 0 || !points || !rgb) {
        write_err(err_buf, err_len, "invalid ink arguments");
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

    _Static_assert(sizeof(TpzPoint) == sizeof(fz_point), "TpzPoint must match fz_point layout");
    InkOp op = { stroke_counts, stroke_num, (const fz_point *)points, stroke_width, rgb, opacity, 0 };
    int status = run_pdf_page_op(ctx, doc, page_num, "Add Drawing", 0, 0, op_add_ink, &op, err_buf, err_len);
    if (status == 0 && out_obj_num) *out_obj_num = op.out_obj_num;
    return status;
}

/* Ink strokes are transformed point by point, and their width multiplied by border_scale;
 * any other annotation gets the bounds of its transformed rectangle. */
typedef struct TransformOp {
    fz_matrix m;
    float border_scale;
} TransformOp;

static void op_transform_annot(fz_context *fz, pdf_document *pdf, pdf_page *page, pdf_annot *annot, void *ud) {
    (void)pdf;
    (void)page;
    TransformOp *op = (TransformOp *)ud;
    if (pdf_annot_type(fz, annot) == PDF_ANNOT_INK) {
        int nstrokes = pdf_annot_ink_list_count(fz, annot);
        if (nstrokes > 0) {
            int *counts = NULL;
            fz_point *pts = NULL;
            fz_var(counts);
            fz_var(pts);
            fz_try(fz) {
                counts = (int *)malloc((size_t)nstrokes * sizeof(int));
                if (!counts) fz_throw(fz, FZ_ERROR_SYSTEM, "out of memory");
                size_t total = 0;
                for (int i = 0; i < nstrokes; i++) {
                    counts[i] = pdf_annot_ink_list_stroke_count(fz, annot, i);
                    if (counts[i] > 0) total += (size_t)counts[i];
                }
                if (total > 0) {
                    pts = (fz_point *)malloc(total * sizeof(fz_point));
                    if (!pts) fz_throw(fz, FZ_ERROR_SYSTEM, "out of memory");
                    size_t idx = 0;
                    for (int i = 0; i < nstrokes; i++) {
                        for (int k = 0; k < counts[i]; k++) {
                            fz_point p = pdf_annot_ink_list_stroke_vertex(fz, annot, i, k);
                            pts[idx++] = fz_transform_point(p, op->m);
                        }
                    }
                    pdf_set_annot_ink_list(fz, annot, nstrokes, counts, pts);
                }
                if (op->border_scale != 1.0f) {
                    pdf_set_annot_border_width(fz, annot, pdf_annot_border_width(fz, annot) * op->border_scale);
                }
            } fz_always(fz) {
                free(pts);
                free(counts);
            } fz_catch(fz) {
                fz_rethrow(fz);
            }
        }
    } else {
        pdf_set_annot_rect(fz, annot, fz_transform_rect(pdf_annot_rect(fz, annot), op->m));
    }
    pdf_update_annot(fz, annot);
}

int tpz_doc_move_annot(
    TpzContext *ctx,
    TpzDoc *doc,
    int page_num,
    int obj_num,
    float dx_pt,
    float dy_pt,
    int merge,
    char *err_buf,
    size_t err_len
) {
    if (obj_num <= 0) {
        write_err(err_buf, err_len, "invalid move arguments");
        return -1;
    }
    TransformOp op = { fz_translate(dx_pt, dy_pt), 1.0f };
    return run_pdf_page_op(ctx, doc, page_num, "Move Annotation", merge, obj_num, op_transform_annot, &op, err_buf, err_len);
}

int tpz_doc_transform_annot(
    TpzContext *ctx,
    TpzDoc *doc,
    int page_num,
    int obj_num,
    const float matrix[6],
    float border_scale,
    char *err_buf,
    size_t err_len
) {
    if (obj_num <= 0 || !matrix || !(border_scale > 0.0f)) {
        write_err(err_buf, err_len, "invalid transform arguments");
        return -1;
    }
    TransformOp op = { fz_make_matrix(matrix[0], matrix[1], matrix[2], matrix[3], matrix[4], matrix[5]), border_scale };
    return run_pdf_page_op(ctx, doc, page_num, "Transform Annotation", 0, obj_num, op_transform_annot, &op, err_buf, err_len);
}

typedef struct StyleOp {
    const float *rgb;
    float border_width;
} StyleOp;

static void op_set_annot_style(fz_context *fz, pdf_document *pdf, pdf_page *page, pdf_annot *annot, void *ud) {
    (void)pdf;
    (void)page;
    StyleOp *op = (StyleOp *)ud;
    if (op->rgb) pdf_set_annot_color(fz, annot, 3, op->rgb);
    if (op->border_width > 0.0f && pdf_annot_type(fz, annot) == PDF_ANNOT_INK) {
        pdf_set_annot_border_width(fz, annot, op->border_width);
    }
    pdf_update_annot(fz, annot);
}

int tpz_doc_set_annot_style(
    TpzContext *ctx,
    TpzDoc *doc,
    int page_num,
    int obj_num,
    const float *rgb,
    float border_width,
    int merge,
    char *err_buf,
    size_t err_len
) {
    if (obj_num <= 0) {
        write_err(err_buf, err_len, "invalid style arguments");
        return -1;
    }
    StyleOp op = { rgb, border_width };
    return run_pdf_page_op(ctx, doc, page_num, "Restyle Annotation", merge, obj_num, op_set_annot_style, &op, err_buf, err_len);
}

static void op_delete_annot(fz_context *fz, pdf_document *pdf, pdf_page *page, pdf_annot *annot, void *ud) {
    (void)pdf;
    (void)ud;
    pdf_delete_annot(fz, page, annot);
    pdf_update_page(fz, page);
}

int tpz_doc_delete_annot(TpzContext *ctx, TpzDoc *doc, int page_num, int obj_num, char *err_buf, size_t err_len) {
    if (obj_num <= 0) {
        write_err(err_buf, err_len, "invalid delete arguments");
        return -1;
    }
    return run_pdf_page_op(ctx, doc, page_num, "Delete Annotation", 0, obj_num, op_delete_annot, NULL, err_buf, err_len);
}

static void op_toggle_widget(fz_context *fz, pdf_document *pdf, pdf_page *page, pdf_annot *widget, void *ud) {
    (void)pdf;
    (void)ud;
    pdf_toggle_widget(fz, widget);
    pdf_update_page(fz, page);
}

int tpz_doc_toggle_widget(TpzContext *ctx, TpzDoc *doc, int page_num, int obj_num, char *err_buf, size_t err_len) {
    if (obj_num <= 0) {
        write_err(err_buf, err_len, "invalid widget arguments");
        return -1;
    }
    return run_pdf_page_op(ctx, doc, page_num, "Toggle Field", 0, obj_num, op_toggle_widget, NULL, err_buf, err_len);
}

static void op_set_text_widget(fz_context *fz, pdf_document *pdf, pdf_page *page, pdf_annot *widget, void *ud) {
    pdf_set_annot_field_value(fz, pdf, widget, (const char *)ud, 1);
    pdf_update_page(fz, page);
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
    if (!text || obj_num <= 0) {
        write_err(err_buf, err_len, "invalid text widget arguments");
        return -1;
    }
    return run_pdf_page_op(ctx, doc, page_num, "Edit Field", 0, obj_num, op_set_text_widget, (void *)text, err_buf, err_len);
}

int tpz_doc_can_undo(TpzContext *ctx, TpzDoc *doc) {
    return pdf_query_bool(ctx, doc, 1, pdf_can_undo);
}

int tpz_doc_can_redo(TpzContext *ctx, TpzDoc *doc) {
    return pdf_query_bool(ctx, doc, 1, pdf_can_redo);
}

void tpz_doc_undo_state(TpzContext *ctx, TpzDoc *doc, int *out_current, int *out_steps) {
    int current = 0;
    int steps = 0;
    if (ctx && ctx->fz && doc && doc->doc) {
        pthread_mutex_lock(&doc->doc_mutex);
        pdf_document *pdf = pdf_specifics(ctx->fz, doc->doc);
        if (pdf && pdf->journal) {
            fz_try(ctx->fz) current = pdf_undoredo_state(ctx->fz, pdf, &steps);
            fz_catch(ctx->fz) current = steps = 0;
        }
        pthread_mutex_unlock(&doc->doc_mutex);
    }
    if (out_current) *out_current = current;
    if (out_steps) *out_steps = steps;
}

static int pdf_journal_step(TpzContext *ctx, TpzDoc *doc, int is_redo, char *err_buf, size_t err_len) {
    if (!ctx || !ctx->fz || !doc || !doc->doc) {
        write_err(err_buf, err_len, "invalid journal arguments");
        return -1;
    }
    int status = 0;
    pthread_mutex_lock(&doc->doc_mutex);
    pdf_document *pdf = pdf_specifics(ctx->fz, doc->doc);
    if (!pdf || !pdf->journal) {
        pthread_mutex_unlock(&doc->doc_mutex);
        return -1;
    }
    fz_try(ctx->fz) {
        if (is_redo) {
            if (!pdf_can_redo(ctx->fz, pdf)) status = -1;
            else pdf_redo(ctx->fz, pdf);
        } else {
            if (!pdf_can_undo(ctx->fz, pdf)) status = -1;
            else pdf_undo(ctx->fz, pdf);
        }
    } fz_catch(ctx->fz) {
        write_err(err_buf, err_len, fz_caught_message(ctx->fz));
        status = -1;
    }
    pthread_mutex_unlock(&doc->doc_mutex);
    return status;
}

int tpz_doc_undo(TpzContext *ctx, TpzDoc *doc, char *err_buf, size_t err_len) {
    return pdf_journal_step(ctx, doc, 0, err_buf, err_len);
}

int tpz_doc_redo(TpzContext *ctx, TpzDoc *doc, char *err_buf, size_t err_len) {
    return pdf_journal_step(ctx, doc, 1, err_buf, err_len);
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
