/* For recursive mutexes, outside strict C11 */
#define _XOPEN_SOURCE 700

#include <mupdf/fitz.h>
#include <mupdf/pdf.h>

#include "mupdf_shim.h"

#include <math.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

typedef struct TpzLocks {
    pthread_mutex_t mutexes[FZ_LOCK_MAX];
    fz_locks_context fz_locks;
} TpzLocks;

struct TpzDoc {
    fz_document *doc;
    pthread_mutex_t doc_mutex;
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

int tpz_fail(fz_context *fz, const char *msg) {
    fz_try(fz) fz_throw(fz, FZ_ERROR_ARGUMENT, "%s", msg);
    fz_catch(fz) {}
    return -1;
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

/* ---- Running MuPDF calls ---- */

typedef void (*DocFn)(fz_context *fz, TpzDoc *doc, void *args);

/* Run `fn` under the document's lock (none when `doc` is NULL), turning a MuPDF error
 * into -1, its message left for fz_caught_message; 0 on success */
static int run(TpzContext *ctx, TpzDoc *doc, DocFn fn, void *args) {
    int status = 0;
    if (doc) pthread_mutex_lock(&doc->doc_mutex);
    fz_try(ctx->fz) {
        fn(ctx->fz, doc, args);
    } fz_catch(ctx->fz) {
        status = -1;
    }
    if (doc) pthread_mutex_unlock(&doc->doc_mutex);
    return status;
}

pdf_document *tpz_doc_pdf(TpzContext *ctx, TpzDoc *doc) {
    return pdf_specifics(ctx->fz, doc->doc);
}

fz_document *tpz_doc_fz(TpzDoc *doc) {
    return doc->doc;
}

typedef struct Emitter {
    TpzEmit fn;
    void *user;
} Emitter;

static void emit(fz_context *fz, const Emitter *e, const void *item) {
    if (e->fn(e->user, item)) fz_throw(fz, FZ_ERROR_SYSTEM, "out of memory");
}

/* ---- Document ---- */

TpzDoc *tpz_doc_open(
    TpzContext *ctx,
    const char *path,
    const char *password,
    float em,
    int document_css,
    const char *user_css,
    TpzDocInfo *out_info
) {
    *out_info = (TpzDocInfo){ 0 };
    fz_document *fz_doc = NULL;

    fz_var(fz_doc);
    fz_try(ctx->fz) {
        /* Read when the document is laid out; the context is this document's alone */
        fz_set_use_document_css(ctx->fz, document_css);
        if (user_css) fz_set_user_css(ctx->fz, user_css);
        fz_doc = fz_open_document(ctx->fz, path);
        if (fz_needs_password(ctx->fz, fz_doc) && !(password && fz_authenticate_password(ctx->fz, fz_doc, password))) {
            out_info->needs_password = 1;
            fz_throw(ctx->fz, FZ_ERROR_ARGUMENT, password ? "Incorrect password" : "Document is password-protected");
        }
        if (em > 0 && fz_is_document_reflowable(ctx->fz, fz_doc))
            fz_layout_document(ctx->fz, fz_doc, FZ_DEFAULT_LAYOUT_W, FZ_DEFAULT_LAYOUT_H, em);
        out_info->page_count = fz_count_pages(ctx->fz, fz_doc);
        out_info->is_pdf = pdf_specifics(ctx->fz, fz_doc) != NULL;
        out_info->is_reflowable = fz_is_document_reflowable(ctx->fz, fz_doc);
    } fz_catch(ctx->fz) {
        fz_drop_document(ctx->fz, fz_doc);
        return NULL;
    }

    TpzDoc *doc = (TpzDoc *)calloc(1, sizeof(TpzDoc));
    if (!doc) {
        fz_drop_document(ctx->fz, fz_doc);
        tpz_fail(ctx->fz, "out of memory");
        return NULL;
    }
    doc->doc = fz_doc;
    /* Recursive, as calls in an undo step take it again */
    pthread_mutexattr_t attr;
    pthread_mutexattr_init(&attr);
    pthread_mutexattr_settype(&attr, PTHREAD_MUTEX_RECURSIVE);
    pthread_mutex_init(&doc->doc_mutex, &attr);
    pthread_mutexattr_destroy(&attr);
    return doc;
}

void tpz_doc_close(TpzContext *ctx, TpzDoc *doc) {
    fz_drop_document(ctx->fz, doc->doc);
    pthread_mutex_destroy(&doc->doc_mutex);
    free(doc);
}

typedef struct RenderArgs {
    fz_display_list *dl;
    fz_matrix ctm;
    fz_irect area;
    int flags;
    const TpzTint *dark;
    unsigned char *samples;
} RenderArgs;

static void do_render(fz_context *fz, TpzDoc *doc, void *args) {
    (void)doc;
    const RenderArgs *a = args;
    fz_colorspace *cs = a->flags & TPZ_RENDER_BGR ? fz_device_bgr(fz) : fz_device_rgb(fz);
    fz_pixmap *pix = fz_new_pixmap_with_bbox_and_data(fz, cs, a->area, NULL, 1, a->samples);
    fz_device *dev = NULL;
    fz_var(dev);
    fz_try(fz) {
        if (a->flags & TPZ_RENDER_TRANSPARENT)
            fz_clear_pixmap(fz, pix);
        else
            fz_clear_pixmap_with_value(fz, pix, 255);
        dev = fz_new_draw_device(fz, fz_identity, pix);
        fz_run_display_list(fz, a->dl, dev, a->ctm, fz_rect_from_irect(a->area), NULL);
        fz_close_device(fz, dev);
        if (a->dark) {
            fz_invert_pixmap_luminance(fz, pix);
            fz_tint_pixmap(fz, pix, a->dark->black, a->dark->white);
        }
    } fz_always(fz) {
        fz_drop_device(fz, dev);
        fz_drop_pixmap(fz, pix);
    } fz_catch(fz) {
        fz_rethrow(fz);
    }
}

int tpz_render(TpzContext *ctx, fz_display_list *dl, const fz_matrix *ctm, fz_irect area, int flags, const TpzTint *dark, unsigned char *samples) {
    RenderArgs a = { dl, *ctm, area, flags, dark, samples };
    return run(ctx, NULL, do_render, &a);
}

/* ---- Structured text: search, selection, images ---- */


typedef struct SearchArgs {
    fz_stext_page *st;
    const char *needle;
    int options;
    Emitter out;
} SearchArgs;

static void do_needle_valid(fz_context *fz, TpzDoc *doc, void *args) {
    (void)doc;
    const SearchArgs *a = args;
    fz_drop_search(fz, fz_new_search(fz, a->needle, (fz_search_options)a->options));
}

int tpz_search_needle_valid(TpzContext *ctx, const char *needle, int options) {
    SearchArgs a = { NULL, needle, options, { NULL, NULL } };
    return run(ctx, NULL, do_needle_valid, &a) == 0;
}

static void do_search(fz_context *fz, TpzDoc *doc, void *args) {
    (void)doc;
    const SearchArgs *a = args;
    fz_search *search = fz_new_search(fz, a->needle, (fz_search_options)a->options);
    fz_rect *rects = NULL;
    int rect_max = 0;
    fz_var(rects);
    fz_var(rect_max);
    fz_try(fz) {
        fz_feed_search(fz, search, fz_keep_stext_page(fz, a->st), 0);
        for (;;) {
            fz_search_result res = fz_search_forwards(fz, search);
            if (res.reason == FZ_SEARCH_MORE_INPUT) {
                fz_feed_search(fz, search, NULL, res.u.seq_needed);
                continue;
            }
            if (res.reason != FZ_SEARCH_MATCH) break;
            const fz_search_match *m = res.u.match;
            if (m->num_quads == 0) continue;
            if (m->num_quads > rect_max) {
                rects = fz_realloc_array(fz, rects, m->num_quads, fz_rect);
                rect_max = m->num_quads;
            }
            for (int i = 0; i < m->num_quads; i++) rects[i] = fz_rect_from_quad(m->quads[i].quad);
            TpzSearchHit hit = { rects, m->num_quads, m->begin.line, m->begin.ch, m->end.line, m->end.ch };
            emit(fz, &a->out, &hit);
        }
    } fz_always(fz) {
        fz_free(fz, rects);
        fz_drop_search(fz, search);
    } fz_catch(fz) {
        fz_rethrow(fz);
    }
}

int tpz_stext_search(TpzContext *ctx, fz_stext_page *st, const char *needle, int options, TpzEmit emit_rect, void *user) {
    if (!needle[0]) return -1;
    SearchArgs a = { st, needle, options, { emit_rect, user } };
    return run(ctx, NULL, do_search, &a);
}

fz_stext_page *tpz_stext_new(TpzContext *ctx, fz_display_list *dl) {
    fz_stext_options opts = { .flags = FZ_STEXT_PRESERVE_IMAGES };
    fz_stext_page *stext = NULL;
    fz_try(ctx->fz) stext = fz_new_stext_page_from_display_list(ctx->fz, dl, &opts);
    fz_catch(ctx->fz) stext = NULL;
    return stext;
}

fz_buffer *tpz_image_png(TpzContext *ctx, fz_image *image) {
    fz_buffer *png = NULL;
    fz_try(ctx->fz) png = fz_new_buffer_from_image_as_png(ctx->fz, image, fz_default_color_params);
    fz_catch(ctx->fz) png = NULL;
    return png;
}

char *tpz_stext_copy(TpzContext *ctx, fz_stext_page *st, fz_point a, fz_point b) {
    char *text = NULL;
    fz_try(ctx->fz) text = fz_copy_selection(ctx->fz, st, a, b, 0);
    fz_catch(ctx->fz) text = NULL;
    return text;
}

char *tpz_stext_copy_area(TpzContext *ctx, fz_stext_page *st, fz_rect area) {
    char *text = NULL;
    fz_try(ctx->fz) text = fz_copy_rectangle(ctx->fz, st, area, 0);
    fz_catch(ctx->fz) text = NULL;
    return text;
}


/* ---- Undo steps ---- */

void tpz_doc_lock(TpzDoc *doc) {
    pthread_mutex_lock(&doc->doc_mutex);
}

void tpz_doc_unlock(TpzDoc *doc) {
    pthread_mutex_unlock(&doc->doc_mutex);
}

/* The image's own size, in points at its resolution */
fz_point tpz_image_size(fz_image *image) {
    int xres = 96, yres = 96;
    fz_image_resolution(image, &xres, &yres);
    return fz_make_point(image->w * 72.0f / (xres > 0 ? xres : 96), image->h * 72.0f / (yres > 0 ? yres : 96));
}


/* ---- Text measurement ---- */

typedef struct WidthArgs {
    const char *font_name;
    const char *text;
    size_t len;
    float width;
} WidthArgs;

static void do_free_text_width(fz_context *fz, TpzDoc *doc, void *args) {
    WidthArgs *a = args;
    /* As pdf-appearance.c names them for FreeText; any other name is drawn in Helvetica */
    static const char *const fonts[][2] = {
        { "Cour", "Courier" }, { "TiRo", "Times-Roman" }, { "Symb", "Symbol" }, { "ZaDb", "ZapfDingbats" },
    };
    const char *name = "Helvetica";
    for (size_t i = 0; i < nelem(fonts); i++)
        if (strcmp(a->font_name, fonts[i][0]) == 0) name = fonts[i][1];
    fz_font *font = fz_new_base14_font(fz, name);
    fz_try(fz) {
        for (size_t i = 0; i < a->len;) {
            int u;
            i += fz_chartorunen(&u, a->text + i, a->len - i);
            int gid = fz_encode_character(fz, font, u);
            /* What the font lacks, CJK above all, MuPDF sets in other fonts an em wide */
            a->width += gid ? fz_advance_glyph(fz, font, gid, 0) : 1;
        }
    } fz_always(fz) {
        fz_drop_font(fz, font);
    } fz_catch(fz) {
        fz_rethrow(fz);
    }
}

float tpz_free_text_width(TpzContext *ctx, const char *font_name, const char *text, size_t len) {
    WidthArgs a = { font_name, text, len, 0 };
    return run(ctx, NULL, do_free_text_width, &a) == 0 ? a.width : 0;
}

/* ---- MuPDF calls that may throw, made from Zig ---- */

#define TPZ_DEFINE_DO(f, params, args) \
    int tpz_##f params { \
        fz_try(fz) f args; \
        fz_catch(fz) return -1; \
        return 0; \
    }
#define TPZ_DEFINE_GET(T, f, params, args) \
    int tpz_##f(TPZ_ARGS params, T *out) { \
        fz_try(fz) *out = f args; \
        fz_catch(fz) return -1; \
        return 0; \
    }
TPZ_CALLS(TPZ_DEFINE_DO, TPZ_DEFINE_GET)
