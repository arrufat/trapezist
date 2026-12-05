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

static pdf_document *need_pdf(fz_context *fz, TpzDoc *doc) {
    pdf_document *pdf = pdf_specifics(fz, doc->doc);
    if (!pdf) fz_throw(fz, FZ_ERROR_ARGUMENT, "not a PDF document");
    return pdf;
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

typedef struct MetadataArgs {
    const char *key;
    char *buf;
    size_t size;
    int found;
} MetadataArgs;

static void do_metadata(fz_context *fz, TpzDoc *doc, void *args) {
    MetadataArgs *a = args;
    a->found = fz_lookup_metadata(fz, doc->doc, a->key, a->buf, a->size) > 1;
}

int tpz_doc_metadata(TpzContext *ctx, TpzDoc *doc, const char *key, char *buf, size_t size) {
    MetadataArgs a = { key, buf, size, 0 };
    if (size == 0) return 0;
    if (run(ctx, doc, do_metadata, &a) != 0 || !a.found) {
        buf[0] = 0;
        return 0;
    }
    return 1;
}

static void do_set_metadata(fz_context *fz, TpzDoc *doc, void *args) {
    const char **kv = args;
    fz_set_metadata(fz, doc->doc, kv[0], kv[1]);
}

int tpz_doc_set_metadata(TpzContext *ctx, TpzDoc *doc, const char *key, const char *value) {
    const char *kv[2] = { key, value };
    return run(ctx, doc, do_set_metadata, kv);
}

static void do_page_labels(fz_context *fz, TpzDoc *doc, void *args) {
    pdf_document *pdf = need_pdf(fz, doc);
    /* Without /PageLabels MuPDF would number pages itself: emit none instead */
    if (!pdf_dict_getp(fz, pdf_trailer(fz, pdf), "Root/PageLabels")) return;
    char label[64];
    int n = pdf_count_pages(fz, pdf);
    for (int i = 0; i < n; i++) {
        pdf_page_label(fz, pdf, i, label, sizeof label);
        emit(fz, args, label);
    }
}

int tpz_doc_page_labels(TpzContext *ctx, TpzDoc *doc, TpzEmit emit_label, void *user) {
    Emitter out = { emit_label, user };
    return run(ctx, doc, do_page_labels, &out);
}

typedef struct SizesArgs {
    TpzSize *out;
    int count;
} SizesArgs;

static void do_page_sizes(fz_context *fz, TpzDoc *doc, void *args) {
    SizesArgs *a = args;
    pdf_document *pdf = pdf_specifics(fz, doc->doc);
    int n = fz_count_pages(fz, doc->doc);
    int limit = a->count < n ? a->count : n;
    for (int i = 0; i < limit; i++) {
        fz_rect r;
        if (pdf) {
            /* A PDF page's bounds from its object (as pdf_bound_page), without loading it */
            fz_rect box;
            fz_matrix ctm;
            pdf_page_obj_transform(fz, pdf_lookup_page_obj(fz, pdf, i), &box, &ctm);
            r = fz_transform_rect(box, ctm);
        } else {
            fz_page *page = fz_load_page(fz, doc->doc, i);
            fz_try(fz) r = fz_bound_page(fz, page);
            fz_always(fz) fz_drop_page(fz, page);
            fz_catch(fz) fz_rethrow(fz);
        }
        a->out[i] = (TpzSize){ r.x1 - r.x0, r.y1 - r.y0 };
    }
}

int tpz_doc_load_page_sizes(TpzContext *ctx, TpzDoc *doc, TpzSize *out, int count) {
    SizesArgs a = { out, count };
    return run(ctx, doc, do_page_sizes, &a);
}

typedef struct PageArgs {
    int page;
    Emitter out;
} PageArgs;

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

/* ---- Layers, links ---- */

static void do_layers(fz_context *fz, TpzDoc *doc, void *args) {
    const Emitter *out = args;
    pdf_document *pdf = pdf_specifics(fz, doc->doc);
    if (!pdf) return;
    int n = pdf_count_layer_config_ui(fz, pdf);
    for (int i = 0; i < n; i++) {
        pdf_layer_config_ui info = { 0 };
        pdf_layer_config_ui_info(fz, pdf, i, &info);
        TpzLayer item = {
            .text = info.text ? info.text : "",
            .depth = info.depth,
            .kind = (int)info.type,
            .shown = info.selected,
            .locked = info.locked,
        };
        emit(fz, out, &item);
    }
}

int tpz_doc_layers(TpzContext *ctx, TpzDoc *doc, TpzEmit emit_item, void *user) {
    Emitter out = { emit_item, user };
    return run(ctx, doc, do_layers, &out);
}

static void do_toggle_layer(fz_context *fz, TpzDoc *doc, void *args) {
    pdf_toggle_layer_config_ui(fz, need_pdf(fz, doc), *(int *)args);
}

int tpz_doc_toggle_layer(TpzContext *ctx, TpzDoc *doc, int index) {
    return run(ctx, doc, do_toggle_layer, &index);
}

static void do_page_links(fz_context *fz, TpzDoc *doc, void *args) {
    PageArgs *a = args;
    fz_page *page = fz_load_page(fz, doc->doc, a->page);
    fz_link *links = NULL;
    fz_var(links);
    fz_try(fz) {
        links = fz_load_links(fz, page);
        for (fz_link *l = links; l != NULL; l = l->next) {
            if (!l->uri) continue;
            TpzLink item = { l->rect, -1, 0.0f, NULL };
            if (fz_is_external_link(fz, l->uri)) {
                item.uri = l->uri;
            } else {
                float xp = 0.0f, yp = 0.0f;
                fz_location loc = fz_resolve_link(fz, doc->doc, l->uri, &xp, &yp);
                if (loc.page < 0) continue;
                item.target_page = fz_page_number_from_location(fz, doc->doc, loc);
                item.target_y_pt = yp > 0.0f ? yp : 0.0f;
            }
            emit(fz, &a->out, &item);
        }
    } fz_always(fz) {
        fz_drop_link(fz, links);
        fz_drop_page(fz, page);
    } fz_catch(fz) {
        fz_rethrow(fz);
    }
}

int tpz_doc_load_page_links(TpzContext *ctx, TpzDoc *doc, int page_num, TpzEmit emit_item, void *user) {
    PageArgs a = { .page = page_num, .out = { emit_item, user } };
    return run(ctx, doc, do_page_links, &a);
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

/* ---- Fonts ---- */

typedef struct FontScan {
    Emitter out;
    pdf_mark_bits *fonts, *forms;
} FontScan;

/* Whether `obj` is met for the first time; direct objects always are */
static int first_visit(fz_context *fz, pdf_mark_bits *seen, pdf_obj *obj) {
    return !pdf_is_indirect(fz, obj) || !pdf_mark_bits_set(fz, seen, obj);
}

static void font_facts(fz_context *fz, pdf_obj *font, TpzFontFacts *ff) {
    *ff = (TpzFontFacts){ 0 };
    ff->subtype = pdf_to_name(fz, pdf_dict_get(fz, font, PDF_NAME(Subtype)));
    pdf_obj *described = font;
    if (pdf_name_eq(fz, pdf_dict_get(fz, font, PDF_NAME(Subtype)), PDF_NAME(Type0))) {
        pdf_obj *descendant = pdf_array_get(fz, pdf_dict_get(fz, font, PDF_NAME(DescendantFonts)), 0);
        if (descendant) described = descendant;
        ff->cid_subtype = pdf_to_name(fz, pdf_dict_get(fz, described, PDF_NAME(Subtype)));
    }
    pdf_obj *desc = pdf_dict_get(fz, described, PDF_NAME(FontDescriptor));
    pdf_obj *file3 = pdf_dict_get(fz, desc, PDF_NAME(FontFile3));
    ff->font_file = file3 ? 3 : pdf_dict_get(fz, desc, PDF_NAME(FontFile2)) ? 2 : pdf_dict_get(fz, desc, PDF_NAME(FontFile)) ? 1 : 0;
    ff->open_type = pdf_name_eq(fz, pdf_dict_get(fz, file3, PDF_NAME(Subtype)), PDF_NAME(OpenType));

    ff->name = pdf_to_name(fz, pdf_dict_get(fz, font, PDF_NAME(BaseFont)));
    if (!*ff->name) ff->name = pdf_to_name(fz, pdf_dict_get(fz, font, PDF_NAME(Name)));

    pdf_obj *enc = pdf_dict_get(fz, font, PDF_NAME(Encoding));
    if (pdf_is_name(fz, enc)) {
        ff->encoding = pdf_to_name(fz, enc);
    } else if (pdf_is_stream(fz, enc)) {
        ff->encoding = pdf_to_name(fz, pdf_dict_gets(fz, enc, "CMapName"));
        ff->cmap = 1;
    } else if (pdf_is_dict(fz, enc)) {
        pdf_obj *base = pdf_dict_get(fz, enc, PDF_NAME(BaseEncoding));
        int custom = pdf_dict_get(fz, enc, PDF_NAME(Differences)) || !pdf_is_name(fz, base);
        ff->encoding = custom ? "" : pdf_to_name(fz, base);
    }
}

static void scan_add_font(fz_context *fz, FontScan *scan, pdf_obj *font) {
    if (!pdf_is_dict(fz, font) || !first_visit(fz, scan->fonts, font)) return;
    TpzFontFacts ff;
    font_facts(fz, font, &ff);
    emit(fz, &scan->out, &ff);
}

static void scan_resources(fz_context *fz, FontScan *scan, pdf_obj *res, int depth);

/* A form XObject or appearance stream, once */
static void scan_form(fz_context *fz, FontScan *scan, pdf_obj *form, int depth) {
    if (!pdf_is_stream(fz, form) || !first_visit(fz, scan->forms, form)) return;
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

static void do_list_fonts(fz_context *fz, TpzDoc *doc, void *args) {
    FontScan *scan = args;
    pdf_document *pdf = pdf_specifics(fz, doc->doc);
    if (!pdf) return;
    fz_try(fz) {
        scan->fonts = pdf_new_mark_bits(fz, pdf);
        scan->forms = pdf_new_mark_bits(fz, pdf);
        for (int p = 0, n = pdf_count_pages(fz, pdf); p < n; p++) {
            pdf_obj *page = pdf_lookup_page_obj(fz, pdf, p);
            scan_resources(fz, scan, pdf_dict_get_inheritable(fz, page, PDF_NAME(Resources)), 0);
            pdf_obj *annots = pdf_dict_get(fz, page, PDF_NAME(Annots));
            for (int a = 0, na = pdf_array_len(fz, annots); a < na; a++) {
                pdf_obj *normal = pdf_dict_getp(fz, pdf_array_get(fz, annots, a), "AP/N");
                if (pdf_is_stream(fz, normal)) {
                    scan_form(fz, scan, normal, 0);
                } else {
                    /* One appearance per state, as a checkbox's on and off */
                    for (int s = 0, ns = pdf_dict_len(fz, normal); s < ns; s++)
                        scan_form(fz, scan, pdf_dict_get_val(fz, normal, s), 0);
                }
            }
        }
    } fz_always(fz) {
        pdf_drop_mark_bits(fz, scan->fonts);
        pdf_drop_mark_bits(fz, scan->forms);
    } fz_catch(fz) {
        fz_rethrow(fz);
    }
}

int tpz_doc_list_fonts(TpzContext *ctx, TpzDoc *doc, TpzEmit emit_font, void *user) {
    FontScan scan = { { emit_font, user }, NULL, NULL };
    return run(ctx, doc, do_list_fonts, &scan);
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
static void do_has_javascript(fz_context *fz, TpzDoc *doc, void *args) {
    int *found = args;
    pdf_document *pdf = pdf_specifics(fz, doc->doc);
    if (!pdf) return;
    pdf_obj *root = pdf_dict_get(fz, pdf_trailer(fz, pdf), PDF_NAME(Root));
    *found = pdf_dict_getp(fz, root, "Names/JavaScript") != NULL ||
             action_is_js(fz, pdf_dict_gets(fz, root, "OpenAction")) || actions_have_js(fz, root);
    pdf_obj *fields = pdf_dict_getp(fz, root, "AcroForm/Fields");
    for (int i = 0, n = pdf_array_len(fz, fields); !*found && i < n; i++)
        *found = field_has_js(fz, pdf_array_get(fz, fields, i), 0);
    for (int p = 0, n = pdf_count_pages(fz, pdf); !*found && p < n; p++) {
        pdf_obj *page = pdf_lookup_page_obj(fz, pdf, p);
        *found = actions_have_js(fz, page);
        pdf_obj *annots = pdf_dict_get(fz, page, PDF_NAME(Annots));
        for (int a = 0, na = pdf_array_len(fz, annots); !*found && a < na; a++)
            *found = actions_have_js(fz, pdf_array_get(fz, annots, a));
    }
}

int tpz_doc_has_javascript(TpzContext *ctx, TpzDoc *doc) {
    int found = 0;
    return run(ctx, doc, do_has_javascript, &found) == 0 && found;
}

/* ---- PDF Annotations, AcroForm Widgets & Saving ---- */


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
