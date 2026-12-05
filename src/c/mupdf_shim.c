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
    /* The annotation hidden while edited in place, and its page: holding the page keeps it
     * loaded, so MuPDF's later loads return it, with the annotation's flag */
    int hidden_obj_num;
    pdf_page *hidden_page;
};


/* Caller must hold doc->doc_mutex. Looks the annotation up again, as undo may have
 * replaced the page's annotation objects. */
static void unhide_annot_locked(fz_context *fz, TpzDoc *doc) {
    if (!doc->hidden_page) return;
    fz_try(fz) {
        pdf_annot *annot = tpz_find_annot(fz, doc->hidden_page, doc->hidden_obj_num);
        if (annot) pdf_set_annot_hidden_for_editing(fz, annot, 0);
    } fz_catch(fz) {
    }
    pdf_drop_page(fz, doc->hidden_page);
    doc->hidden_page = NULL;
    doc->hidden_obj_num = 0;
}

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
    unhide_annot_locked(ctx->fz, doc);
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
    int obj_num;
    Emitter out;
    void *result;
} PageArgs;

typedef void (*AnnotVisit)(fz_context *fz, pdf_annot *annot, int is_widget, void *ud);

/* Visit the page's annotations and form widgets together, bottom to top: in the
 * order of its /Annots array, as Acrobat draws them. MuPDF keeps widgets in a list
 * of their own, and draws them all above the other annotations. */
static void each_annot_in_order(fz_context *fz, pdf_page *page, AnnotVisit visit, void *ud) {
    pdf_obj *arr = pdf_dict_get(fz, page->obj, PDF_NAME(Annots));
    int n = pdf_array_len(fz, arr);
    for (int i = 0; i < n; i++) {
        pdf_obj *obj = pdf_resolve_indirect(fz, pdf_array_get(fz, arr, i));
        if (!obj) continue;
        pdf_annot *found = NULL;
        int is_widget = 0;
        for (pdf_annot *a = pdf_first_annot(fz, page); a && !found; a = pdf_next_annot(fz, a)) {
            if (pdf_resolve_indirect(fz, pdf_annot_obj(fz, a)) == obj) found = a;
        }
        for (pdf_annot *w = pdf_first_widget(fz, page); w && !found; w = pdf_next_widget(fz, w)) {
            if (pdf_resolve_indirect(fz, pdf_annot_obj(fz, w)) == obj) {
                found = w;
                is_widget = 1;
            }
        }
        if (found) visit(fz, found, is_widget, ud);
    }
}

/* The object number of the annotation `annot` answers; 0 if none */
static int reply_parent(fz_context *fz, pdf_annot *annot) {
    return pdf_to_num(fz, pdf_dict_get(fz, pdf_annot_obj(fz, annot), PDF_NAME(IRT)));
}

/* A reply is a note shown with what it answers, as Acrobat shows it, not an icon of its own */
static int is_reply_note(fz_context *fz, pdf_annot *annot) {
    return pdf_annot_type(fz, annot) == PDF_ANNOT_TEXT && reply_parent(fz, annot) > 0;
}

static void run_annot_visit(fz_context *fz, pdf_annot *annot, int is_widget, void *ud) {
    if (!is_widget && is_reply_note(fz, annot)) return;
    pdf_run_annot(fz, annot, ud, fz_identity, NULL);
}

/* What a page draws, into a device made for its bounds, which is closed after: a PDF's
 * annotations among its form fields as they are listed */
typedef fz_device *(*NewDevice)(fz_context *fz, fz_rect bounds, void **result);

static void *run_page(fz_context *fz, TpzDoc *doc, int page_num, NewDevice new_device) {
    fz_page *page = fz_load_page(fz, doc->doc, page_num);
    pdf_page *pdf_page = pdf_page_from_fz_page(fz, page);
    void *result = NULL;
    fz_device *dev = NULL;
    fz_var(dev);
    fz_try(fz) {
        dev = new_device(fz, fz_bound_page(fz, page), &result);
        if (pdf_page) {
            pdf_run_page_contents(fz, pdf_page, dev, fz_identity, NULL);
            each_annot_in_order(fz, pdf_page, run_annot_visit, dev);
        } else {
            fz_run_page(fz, page, dev, fz_identity, NULL);
        }
        fz_close_device(fz, dev);
    } fz_always(fz) {
        fz_drop_device(fz, dev);
        fz_drop_page(fz, page);
    } fz_catch(fz) {
        fz_rethrow(fz);
    }
    return result;
}

static fz_device *new_list_device(fz_context *fz, fz_rect bounds, void **result) {
    fz_display_list *list = fz_new_display_list(fz, bounds);
    fz_device *dev = NULL;
    fz_try(fz) dev = fz_new_list_device(fz, list);
    fz_catch(fz) {
        fz_drop_display_list(fz, list);
        fz_rethrow(fz);
    }
    *result = list;
    return dev;
}

static fz_device *new_text_device(fz_context *fz, fz_rect bounds, void **result) {
    fz_stext_page *text = fz_new_stext_page(fz, bounds);
    fz_device *dev = NULL;
    fz_try(fz) dev = fz_new_stext_device(fz, text, NULL);
    fz_catch(fz) {
        fz_drop_stext_page(fz, text);
        fz_rethrow(fz);
    }
    *result = text;
    return dev;
}

static void do_new_display_list(fz_context *fz, TpzDoc *doc, void *args) {
    PageArgs *a = args;
    a->result = run_page(fz, doc, a->page, new_list_device);
}

static void do_new_text(fz_context *fz, TpzDoc *doc, void *args) {
    PageArgs *a = args;
    a->result = run_page(fz, doc, a->page, new_text_device);
}

fz_display_list *tpz_doc_new_display_list(TpzContext *ctx, TpzDoc *doc, int page_num) {
    PageArgs a = { .page = page_num };
    run(ctx, doc, do_new_display_list, &a);
    return a.result;
}

fz_stext_page *tpz_doc_new_text(TpzContext *ctx, TpzDoc *doc, int page_num) {
    PageArgs a = { .page = page_num };
    run(ctx, doc, do_new_text, &a);
    return a.result;
}

typedef void (*PdfPageOpFn)(fz_context *fz, pdf_document *pdf, pdf_page *page, pdf_annot *target, void *ud);

/* Run `fn` on page `page_num`, with its annotation `obj_num` if > 0, which must exist */
static void with_page(fz_context *fz, pdf_document *pdf, int page_num, int obj_num, PdfPageOpFn fn, void *ud) {
    pdf_page *page = pdf_load_page(fz, pdf, page_num);
    fz_try(fz) {
        pdf_annot *target = NULL;
        if (obj_num > 0) {
            target = tpz_find_annot(fz, page, obj_num);
            if (!target) fz_throw(fz, FZ_ERROR_ARGUMENT, "annotation not found");
        }
        fn(fz, pdf, page, target, ud);
    } fz_always(fz) {
        pdf_drop_page(fz, page);
    } fz_catch(fz) {
        fz_rethrow(fz);
    }
}

static void hide_annot(fz_context *fz, pdf_document *pdf, pdf_page *page, pdf_annot *annot, void *ud) {
    TpzDoc *doc = ud;
    pdf_set_annot_hidden_for_editing(fz, annot, 1);
    doc->hidden_obj_num = pdf_to_num(fz, pdf_annot_obj(fz, annot));
    doc->hidden_page = pdf_keep_page(fz, page);
}

static void do_hide_annot(fz_context *fz, TpzDoc *doc, void *args) {
    PageArgs *a = args;
    unhide_annot_locked(fz, doc);
    pdf_document *pdf = pdf_specifics(fz, doc->doc);
    if (pdf && a->obj_num > 0) with_page(fz, pdf, a->page, a->obj_num, hide_annot, doc);
}

void tpz_doc_hide_annot(TpzContext *ctx, TpzDoc *doc, int page_num, int obj_num) {
    PageArgs a = { .page = page_num, .obj_num = obj_num };
    run(ctx, doc, do_hide_annot, &a);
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

static void annot_display_list(fz_context *fz, pdf_document *pdf, pdf_page *page, pdf_annot *annot, void *ud) {
    *(fz_display_list **)ud = pdf_new_display_list_from_annot(fz, annot);
}

static void do_annot_display_list(fz_context *fz, TpzDoc *doc, void *args) {
    PageArgs *a = args;
    with_page(fz, need_pdf(fz, doc), a->page, a->obj_num, annot_display_list, &a->result);
}

fz_display_list *tpz_doc_annot_display_list(TpzContext *ctx, TpzDoc *doc, int page_num, int obj_num) {
    PageArgs a = { .page = page_num, .obj_num = obj_num };
    run(ctx, doc, do_annot_display_list, &a);
    return a.result;
}

/* ---- Outline, links ---- */

static void emit_outline(fz_context *fz, fz_document *doc, fz_outline *node, int depth, const Emitter *out) {
    for (fz_outline *it = node; it != NULL; it = it->next) {
        TpzOutlineItem item = { it->title ? it->title : "", -1, 0.0f, depth, 0, it->is_open };
        if (it->page.page >= 0) {
            item.page = fz_page_number_from_location(fz, doc, it->page);
            item.y_pt = it->y;
        } else if (it->uri && !fz_is_external_link(fz, it->uri)) {
            float xp = 0.0f;
            fz_location loc = fz_resolve_link(fz, doc, it->uri, &xp, &item.y_pt);
            if (loc.page >= 0) item.page = fz_page_number_from_location(fz, doc, loc);
        }
        if (item.y_pt < 0.0f) item.y_pt = 0.0f;
        emit(fz, out, &item);
        if (it->down) emit_outline(fz, doc, it->down, depth + 1, out);
    }
}

/* Deeper items are left out, rather than recursing without end */
#define MAX_OUTLINE_DEPTH 64

/* The page `dest` goes to, and in `y` how far down it, or -1 */
static int dest_page(fz_context *fz, pdf_document *pdf, pdf_obj *dest, float *y) {
    *y = 0.0f;
    if (pdf_is_name(fz, dest) || pdf_is_string(fz, dest)) dest = pdf_lookup_dest(fz, pdf, dest);
    if (pdf_is_dict(fz, dest)) dest = pdf_dict_get(fz, dest, PDF_NAME(D));
    if (!pdf_is_array(fz, dest)) return -1;
    pdf_obj *target = pdf_array_get(fz, dest, 0);
    int page = pdf_is_int(fz, target) ? pdf_to_int(fz, target) : pdf_lookup_page_number(fz, pdf, target);
    if (page < 0 || page >= pdf_count_pages(fz, pdf)) return -1;

    pdf_obj *kind = pdf_array_get(fz, dest, 1);
    pdf_obj *top = NULL;
    if (pdf_name_eq(fz, kind, PDF_NAME(XYZ))) top = pdf_array_get(fz, dest, 3);
    else if (pdf_name_eq(fz, kind, PDF_NAME(FitH)) || pdf_name_eq(fz, kind, PDF_NAME(FitBH))) top = pdf_array_get(fz, dest, 2);
    else if (pdf_name_eq(fz, kind, PDF_NAME(FitR))) top = pdf_array_get(fz, dest, 5);
    if (pdf_is_number(fz, top)) {
        fz_rect box;
        fz_matrix ctm;
        pdf_page_obj_transform(fz, pdf_lookup_page_obj(fz, pdf, page), &box, &ctm);
        *y = fz_transform_point_xy(0, pdf_to_real(fz, top), ctm).y;
    }
    return page;
}

/* The page an outline item goes to, by its destination or GoTo action, or -1 */
static int item_page(fz_context *fz, pdf_document *pdf, pdf_obj *node, float *y) {
    *y = 0.0f;
    pdf_obj *dest = pdf_dict_get(fz, node, PDF_NAME(Dest));
    if (!dest) {
        pdf_obj *action = pdf_dict_get(fz, node, PDF_NAME(A));
        if (!pdf_name_eq(fz, pdf_dict_get(fz, action, PDF_NAME(S)), PDF_NAME(GoTo))) return -1;
        dest = pdf_dict_get(fz, action, PDF_NAME(D));
    }
    return dest_page(fz, pdf, dest, y);
}

/* A PDF's outline from its own objects, so each item is known by its object to edit it */
static void emit_pdf_outline(fz_context *fz, pdf_document *pdf, pdf_obj *first, int depth, pdf_mark_list *seen, const Emitter *out) {
    for (pdf_obj *node = first; pdf_is_dict(fz, node); node = pdf_dict_get(fz, node, PDF_NAME(Next))) {
        if (pdf_mark_list_push(fz, seen, node)) break;
        TpzOutlineItem item = { pdf_dict_get_text_string(fz, node, PDF_NAME(Title)), -1, 0.0f, depth, pdf_to_num(fz, node), 0 };
        fz_var(item);
        fz_try(fz) item.page = item_page(fz, pdf, node, &item.y_pt);
        fz_catch(fz) {
            fz_rethrow_if(fz, FZ_ERROR_SYSTEM);
            item.page = -1;
        }
        if (item.y_pt < 0.0f) item.y_pt = 0.0f;
        item.open = pdf_dict_get_int(fz, node, PDF_NAME(Count)) > 0;
        emit(fz, out, &item);
        if (depth + 1 < MAX_OUTLINE_DEPTH) emit_pdf_outline(fz, pdf, pdf_dict_get(fz, node, PDF_NAME(First)), depth + 1, seen, out);
    }
}

static void do_outline(fz_context *fz, TpzDoc *doc, void *args) {
    pdf_document *pdf = pdf_specifics(fz, doc->doc);
    if (pdf) {
        pdf_obj *outlines = pdf_dict_getp(fz, pdf_trailer(fz, pdf), "Root/Outlines");
        pdf_mark_list seen;
        pdf_mark_list_init(fz, &seen);
        fz_try(fz) emit_pdf_outline(fz, pdf, pdf_dict_get(fz, outlines, PDF_NAME(First)), 0, &seen, args);
        fz_always(fz) pdf_mark_list_free(fz, &seen);
        fz_catch(fz) fz_rethrow(fz);
        return;
    }
    fz_outline *outline = fz_load_outline(fz, doc->doc);
    fz_try(fz) emit_outline(fz, doc->doc, outline, 0, args);
    fz_always(fz) fz_drop_outline(fz, outline);
    fz_catch(fz) fz_rethrow(fz);
}

int tpz_doc_load_outline(TpzContext *ctx, TpzDoc *doc, TpzEmit emit_item, void *user) {
    Emitter out = { emit_item, user };
    return run(ctx, doc, do_outline, &out);
}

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
/* An annotation's colour, of 1 to 4 components, as RGB */
static void rgb_color(fz_context *fz, int ncomp, const float src[4], float dst[3]) {
    if (ncomp == 3) {
        memcpy(dst, src, 3 * sizeof(float));
    } else if (ncomp == 1 || ncomp == 4) {
        fz_colorspace *cs = ncomp == 1 ? fz_device_gray(fz) : fz_device_cmyk(fz);
        fz_convert_color(fz, cs, src, fz_device_rgb(fz), dst, NULL, fz_default_color_params);
    }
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


/* MuPDF keeps a page's form widgets apart from its other annotations */
pdf_annot *tpz_find_annot(fz_context *fz, pdf_page *page, int obj_num) {
    for (pdf_annot *a = pdf_first_annot(fz, page); a != NULL; a = pdf_next_annot(fz, a)) {
        if (pdf_to_num(fz, pdf_annot_obj(fz, a)) == obj_num) return a;
    }
    for (pdf_annot *w = pdf_first_widget(fz, page); w != NULL; w = pdf_next_widget(fz, w)) {
        if (pdf_to_num(fz, pdf_annot_obj(fz, w)) == obj_num) return w;
    }
    return NULL;
}

typedef struct QueryArgs {
    int (*fn)(fz_context *fz, pdf_document *pdf);
    int result;
} QueryArgs;

static void do_query(fz_context *fz, TpzDoc *doc, void *args) {
    QueryArgs *a = args;
    pdf_document *pdf = pdf_specifics(fz, doc->doc);
    a->result = pdf && a->fn(fz, pdf);
}

static int query(TpzContext *ctx, TpzDoc *doc, int (*fn)(fz_context *fz, pdf_document *pdf)) {
    QueryArgs a = { fn, 0 };
    return run(ctx, doc, do_query, &a) == 0 && a.result;
}

int tpz_doc_has_unsaved_changes(TpzContext *ctx, TpzDoc *doc) {
    return query(ctx, doc, pdf_has_unsaved_changes);
}

int tpz_doc_can_save_incrementally(TpzContext *ctx, TpzDoc *doc) {
    return query(ctx, doc, pdf_can_be_saved_incrementally);
}

int tpz_doc_is_linearized(TpzContext *ctx, TpzDoc *doc) {
    return query(ctx, doc, pdf_doc_was_linearized);
}

/* Whether annotations of `type` are drawn with a line of a width of their own */
static int is_stroked(enum pdf_annot_type type) {
    return type == PDF_ANNOT_INK || type == PDF_ANNOT_LINE || type == PDF_ANNOT_SQUARE || type == PDF_ANNOT_CIRCLE ||
           type == PDF_ANNOT_POLYGON || type == PDF_ANNOT_POLY_LINE;
}

static void annot_info(fz_context *fz, pdf_annot *a, enum pdf_annot_type type, TpzAnnotInfo *info) {
    memset(info, 0, sizeof(*info));
    info->obj_num = pdf_to_num(fz, pdf_annot_obj(fz, a));
    info->type = type;
    info->rect = pdf_bound_annot(fz, a);

    int ncomp = 0;
    float col[4] = { 0, 0, 0, 0 };
    pdf_annot_color(fz, a, &ncomp, col);
    rgb_color(fz, ncomp, col, info->color);
    info->has_color = ncomp > 0;
    if (type != PDF_ANNOT_WIDGET && pdf_annot_has_author(fz, a)) {
        const char *author = pdf_annot_author(fz, a);
        info->author = author && author[0] ? author : NULL;
    }
    if (type != PDF_ANNOT_WIDGET) {
        info->in_reply_to = reply_parent(fz, a);
        fz_try(fz) {
            info->modified = pdf_annot_modification_date(fz, a);
            if (info->modified <= 0) info->modified = pdf_annot_creation_date(fz, a);
        } fz_catch(fz) {
            info->modified = 0;
        }
        if (info->modified < 0) info->modified = 0;
    }

    if (type == PDF_ANNOT_FREE_TEXT && pdf_annot_has_default_appearance(fz, a)) {
        const char *font = NULL;
        pdf_annot_default_appearance(fz, a, &font, &info->font_size, &ncomp, col);
        if (font) snprintf(info->font_name, sizeof(info->font_name), "%s", font);
        rgb_color(fz, ncomp, col, info->color);
    }
    if (is_stroked(type)) info->border_width = pdf_annot_border_width(fz, a);

    const char *text;
    if (type == PDF_ANNOT_WIDGET) {
        info->widget_type = pdf_widget_type(fz, a);
        info->is_readonly = pdf_widget_is_readonly(fz, a) != 0;
        text = pdf_annot_field_value(fz, a);
    } else {
        text = pdf_annot_contents(fz, a);
    }
    info->contents = text && text[0] ? text : NULL;
}

/* Whether annotations of `type` mark a run of the page's text */
static int marks_text(enum pdf_annot_type type) {
    return type == PDF_ANNOT_HIGHLIGHT || type == PDF_ANNOT_UNDERLINE ||
        type == PDF_ANNOT_STRIKE_OUT || type == PDF_ANNOT_SQUIGGLY;
}

/* The page text under text markup `a`, its lines apart, or NULL; the caller frees it */
static char *marked_text(fz_context *fz, fz_stext_page *stext, pdf_annot *a) {
    int n = pdf_annot_quad_point_count(fz, a);
    if (n <= 0) return NULL;
    fz_buffer *buf = fz_new_buffer(fz, 64);
    char *line = NULL;
    char *out = NULL;
    fz_var(line);
    fz_try(fz) {
        for (int i = 0; i < n; i++) {
            fz_quad q = pdf_annot_quad_point(fz, a, i);
            line = fz_copy_rectangle(fz, stext, fz_rect_from_quad(q), 0);
            if (line[0]) {
                if (fz_buffer_storage(fz, buf, NULL) > 0) fz_append_byte(fz, buf, '\n');
                fz_append_string(fz, buf, line);
            }
            fz_free(fz, line);
            line = NULL;
        }
        if (fz_buffer_storage(fz, buf, NULL) > 0) {
            fz_terminate_buffer(fz, buf);
            unsigned char *data;
            fz_buffer_storage(fz, buf, &data);
            out = fz_strdup(fz, (const char *)data);
        }
    } fz_always(fz) {
        fz_free(fz, line);
        fz_drop_buffer(fz, buf);
    } fz_catch(fz) {
        fz_rethrow(fz);
    }
    return out;
}

static void list_annot_visit(fz_context *fz, pdf_annot *annot, int is_widget, void *ud) {
    PageArgs *a = ud;
    if (pdf_to_num(fz, pdf_annot_obj(fz, annot)) <= 0) return;
    enum pdf_annot_type type = is_widget ? PDF_ANNOT_WIDGET : pdf_annot_type(fz, annot);
    if (type == PDF_ANNOT_LINK || type == PDF_ANNOT_POPUP) return;
    TpzAnnotInfo info;
    annot_info(fz, annot, type, &info);
    emit(fz, &a->out, &info);
}

static void do_page_annots(fz_context *fz, TpzDoc *doc, void *args) {
    PageArgs *a = args;
    pdf_document *pdf = pdf_specifics(fz, doc->doc);
    if (!pdf) return;
    pdf_page *page = pdf_load_page(fz, pdf, a->page);
    fz_try(fz) each_annot_in_order(fz, page, list_annot_visit, a);
    fz_always(fz) pdf_drop_page(fz, page);
    fz_catch(fz) fz_rethrow(fz);
}

int tpz_doc_list_page_annots(TpzContext *ctx, TpzDoc *doc, int page_num, TpzEmit emit_annot, void *user) {
    PageArgs a = { .page = page_num, .out = { emit_annot, user } };
    return run(ctx, doc, do_page_annots, &a);
}

static void do_marked_texts(fz_context *fz, TpzDoc *doc, void *args) {
    PageArgs *a = args;
    pdf_document *pdf = pdf_specifics(fz, doc->doc);
    if (!pdf) return;
    pdf_page *page = pdf_load_page(fz, pdf, a->page);
    fz_stext_page *stext = NULL;
    char *text = NULL;
    fz_var(stext);
    fz_var(text);
    fz_try(fz) {
        for (pdf_annot *annot = pdf_first_annot(fz, page); annot; annot = pdf_next_annot(fz, annot)) {
            if (!marks_text(pdf_annot_type(fz, annot))) continue;
            if (!stext) stext = fz_new_stext_page_from_page(fz, (fz_page *)page, NULL);
            text = marked_text(fz, stext, annot);
            TpzMarkedText item = { pdf_to_num(fz, pdf_annot_obj(fz, annot)), text };
            if (text) emit(fz, &a->out, &item);
            fz_free(fz, text);
            text = NULL;
        }
    } fz_always(fz) {
        fz_free(fz, text);
        fz_drop_stext_page(fz, stext);
        pdf_drop_page(fz, page);
    } fz_catch(fz) {
        fz_rethrow(fz);
    }
}

int tpz_doc_marked_texts(TpzContext *ctx, TpzDoc *doc, int page_num, TpzEmit emit_text, void *user) {
    PageArgs a = { .page = page_num, .out = { emit_text, user } };
    return run(ctx, doc, do_marked_texts, &a);
}

static void do_has_redactions(fz_context *fz, TpzDoc *doc, void *args) {
    int *found = args;
    pdf_document *pdf = pdf_specifics(fz, doc->doc);
    if (!pdf) return;
    for (int p = 0, n = pdf_count_pages(fz, pdf); !*found && p < n; p++) {
        pdf_obj *annots = pdf_dict_get(fz, pdf_lookup_page_obj(fz, pdf, p), PDF_NAME(Annots));
        for (int i = 0, na = pdf_array_len(fz, annots); !*found && i < na; i++)
            *found = pdf_name_eq(fz, pdf_dict_get(fz, pdf_array_get(fz, annots, i), PDF_NAME(Subtype)), PDF_NAME(Redact));
    }
}

int tpz_doc_has_redactions(TpzContext *ctx, TpzDoc *doc) {
    int found = 0;
    return run(ctx, doc, do_has_redactions, &found) == 0 && found;
}

/* ---- Undo steps ---- */

void tpz_doc_lock(TpzDoc *doc) {
    pthread_mutex_lock(&doc->doc_mutex);
}

void tpz_doc_unlock(TpzDoc *doc) {
    pthread_mutex_unlock(&doc->doc_mutex);
}

typedef struct StepArgs {
    const char *name;
    int merge;
} StepArgs;

static void do_begin_step(fz_context *fz, TpzDoc *doc, void *args) {
    const StepArgs *a = args;
    pdf_document *pdf = need_pdf(fz, doc);
    if (!pdf->journal) pdf_enable_journal(fz, pdf);
    if (a->merge && pdf_can_undo(fz, pdf))
        pdf_begin_implicit_operation(fz, pdf);
    else
        pdf_begin_operation(fz, pdf, a->name);
}

int tpz_doc_begin_step(TpzContext *ctx, TpzDoc *doc, const char *name, int merge) {
    StepArgs a = { name, merge };
    return run(ctx, doc, do_begin_step, &a);
}

static void do_end_step(fz_context *fz, TpzDoc *doc, void *args) {
    (void)args;
    pdf_end_operation(fz, need_pdf(fz, doc));
}

int tpz_doc_end_step(TpzContext *ctx, TpzDoc *doc) {
    return run(ctx, doc, do_end_step, NULL);
}

static void do_abandon_step(fz_context *fz, TpzDoc *doc, void *args) {
    (void)args;
    pdf_abandon_operation(fz, need_pdf(fz, doc));
}

void tpz_doc_abandon_step(TpzContext *ctx, TpzDoc *doc) {
    run(ctx, doc, do_abandon_step, NULL);
}

/* The image's own size, in points at its resolution */
fz_point tpz_image_size(fz_image *image) {
    int xres = 96, yres = 96;
    fz_image_resolution(image, &xres, &yres);
    return fz_make_point(image->w * 72.0f / (xres > 0 ? xres : 96), image->h * 72.0f / (yres > 0 ? yres : 96));
}

/* ---- Pages ---- */

static void do_recount_pages(fz_context *fz, TpzDoc *doc, void *args) {
    *(int *)args = fz_count_pages(fz, doc->doc);
}

int tpz_doc_recount_pages(TpzContext *ctx, TpzDoc *doc) {
    int n = -1;
    run(ctx, doc, do_recount_pages, &n);
    return n;
}

typedef struct PagesArgs {
    const int *pages;
    int count;
    const char *path;
} PagesArgs;

/* As saving a whole new file: compressed, unused objects dropped */
static pdf_write_options full_write_options(void) {
    pdf_write_options opts = pdf_default_write_options;
    opts.do_compress = 1;
    opts.do_garbage = 1;
    return opts;
}

static void do_extract_pages(fz_context *fz, TpzDoc *doc, void *args) {
    const PagesArgs *a = args;
    pdf_document *pdf = need_pdf(fz, doc);
    pdf_document *dst = NULL;
    pdf_graft_map *map = NULL;
    fz_var(dst);
    fz_var(map);
    fz_try(fz) {
        dst = pdf_create_document(fz);
        map = pdf_new_graft_map(fz, dst);
        for (int i = 0; i < a->count; i++) pdf_graft_mapped_page(fz, map, -1, pdf, a->pages[i]);
        pdf_write_options opts = full_write_options();
        pdf_save_document(fz, dst, a->path, &opts);
    } fz_always(fz) {
        pdf_drop_graft_map(fz, map);
        pdf_drop_document(fz, dst);
    } fz_catch(fz) {
        fz_rethrow(fz);
    }
}

int tpz_doc_extract_pages(TpzContext *ctx, TpzDoc *doc, const int *pages, int count, const char *dest_path) {
    PagesArgs a = { pages, count, dest_path };
    return run(ctx, doc, do_extract_pages, &a);
}

static void do_undo_state(fz_context *fz, TpzDoc *doc, void *args) {
    int *state = args;
    pdf_document *pdf = pdf_specifics(fz, doc->doc);
    if (pdf && pdf->journal) state[0] = pdf_undoredo_state(fz, pdf, &state[1]);
}

void tpz_doc_undo_state(TpzContext *ctx, TpzDoc *doc, int *out_current, int *out_steps) {
    int state[2] = { 0, 0 };
    if (run(ctx, doc, do_undo_state, state) != 0) state[0] = state[1] = 0;
    *out_current = state[0];
    *out_steps = state[1];
}

static void do_undo(fz_context *fz, TpzDoc *doc, void *args) {
    int redo = *(int *)args;
    pdf_document *pdf = need_pdf(fz, doc);
    if (!pdf->journal || !(redo ? pdf_can_redo(fz, pdf) : pdf_can_undo(fz, pdf)))
        fz_throw(fz, FZ_ERROR_ARGUMENT, redo ? "nothing to redo" : "nothing to undo");
    if (redo)
        pdf_redo(fz, pdf);
    else
        pdf_undo(fz, pdf);
}

int tpz_doc_undo(TpzContext *ctx, TpzDoc *doc, int redo) {
    return run(ctx, doc, do_undo, &redo);
}

typedef struct SaveArgs {
    const char *path;
    int incremental;
} SaveArgs;

static void do_save(fz_context *fz, TpzDoc *doc, void *args) {
    const SaveArgs *a = args;
    pdf_write_options opts = a->incremental ? pdf_default_write_options : full_write_options();
    opts.do_incremental = a->incremental;
    pdf_save_document(fz, need_pdf(fz, doc), a->path, &opts);
}

int tpz_doc_save(TpzContext *ctx, TpzDoc *doc, const char *dest_path, int incremental) {
    SaveArgs a = { dest_path, incremental };
    return run(ctx, doc, do_save, &a);
}

typedef struct RewriteArgs {
    const char *src_path;
    const char *password;
    const char *dest_path;
    const TpzRewrite *rw;
    const pdf_write_options *write;
} RewriteArgs;

static pdf_document *open_unlocked(fz_context *fz, const char *path, const char *password) {
    pdf_document *doc = pdf_open_document(fz, path);
    fz_try(fz) {
        /* Asking authenticates with an empty password, so the one given comes last, for
         * the owner's to be in force */
        int needs = pdf_needs_password(fz, doc);
        int ok = !needs;
        if (password && password[0]) {
            ok = pdf_authenticate_password(fz, doc, password) != 0;
            /* A wrong owner password for a PDF that opens without one */
            if (!ok && !needs) ok = pdf_authenticate_password(fz, doc, "") != 0;
        }
        if (!ok) fz_throw(fz, FZ_ERROR_ARGUMENT, "cannot unlock the document");
    } fz_catch(fz) {
        pdf_drop_document(fz, doc);
        fz_rethrow(fz);
    }
    return doc;
}

/* Whether nothing is withheld from the reader: no restrictions, or the owner's password
 * given. Only then may its password be changed or taken away. */
static int unrestricted(fz_context *fz, pdf_document *doc) {
    static const fz_permission all[] = {
        FZ_PERMISSION_PRINT, FZ_PERMISSION_PRINT_HQ, FZ_PERMISSION_COPY, FZ_PERMISSION_EDIT,
        FZ_PERMISSION_ANNOTATE, FZ_PERMISSION_FORM, FZ_PERMISSION_ASSEMBLE,
    };
    for (size_t i = 0; i < sizeof all / sizeof all[0]; i++)
        if (!pdf_has_permission(fz, doc, all[i])) return 0;
    return 1;
}

typedef struct FileArgs {
    const char *path;
    const char *password;
    int result;
} FileArgs;

static void do_file_unrestricted(fz_context *fz, TpzDoc *unused, void *args) {
    (void)unused;
    FileArgs *a = args;
    pdf_document *doc = open_unlocked(fz, a->path, a->password);
    a->result = unrestricted(fz, doc);
    pdf_drop_document(fz, doc);
}

int tpz_file_unrestricted(TpzContext *ctx, const char *path, const char *password) {
    FileArgs a = { path, password, 0 };
    if (run(ctx, NULL, do_file_unrestricted, &a) != 0) return -1;
    return a.result;
}

/* Some programs fill in a form field's value and leave its appearance as it was, which
 * viewers that only draw appearances show blank */
static void redraw_widgets(fz_context *fz, pdf_document *doc) {
    int n = pdf_count_pages(fz, doc);
    for (int i = 0; i < n; i++) {
        pdf_page *page = pdf_load_page(fz, doc, i);
        fz_try(fz) {
            for (pdf_annot *w = pdf_first_widget(fz, page); w; w = pdf_next_widget(fz, w)) {
                pdf_annot_request_resynthesis(fz, w);
                pdf_update_annot(fz, w);
            }
        } fz_always(fz) {
            fz_drop_page(fz, (fz_page *)page);
        } fz_catch(fz) {
            fz_rethrow(fz);
        }
    }
}

/* MuPDF repairs a broken file as it reads it: on opening, or on reaching an object it
 * can't find, so every page is looked up */
static void do_file_needs_repair(fz_context *fz, TpzDoc *unused, void *args) {
    (void)unused;
    FileArgs *a = args;
    pdf_document *doc = open_unlocked(fz, a->path, a->password);
    fz_try(fz) {
        int n = pdf_count_pages(fz, doc);
        for (int i = 0; i < n; i++) pdf_lookup_page_obj(fz, doc, i);
        a->result = pdf_was_repaired(fz, doc);
    } fz_always(fz) {
        pdf_drop_document(fz, doc);
    } fz_catch(fz) {
        fz_rethrow(fz);
    }
}

int tpz_file_needs_repair(TpzContext *ctx, const char *path, const char *password) {
    FileArgs a = { path, password, 0 };
    if (run(ctx, NULL, do_file_needs_repair, &a) != 0) return -1;
    return a.result;
}

/* Images and fonts are rewritten in place, and any write renumbers and merges objects,
 * so this works on its own copy of the file, never on an open document */
static void do_rewrite(fz_context *fz, TpzDoc *unused, void *args) {
    (void)unused;
    const RewriteArgs *a = args;
    const TpzRewrite *rw = a->rw;
    pdf_document *copy = NULL;
    fz_var(copy);
    fz_try(fz) {
        copy = open_unlocked(fz, a->src_path, a->password);
        if (a->write->do_encrypt != PDF_ENCRYPT_KEEP && !unrestricted(fz, copy))
            fz_throw(fz, FZ_ERROR_ARGUMENT, "The owner password is needed to change the password");

        if (rw->redraw_widgets) redraw_widgets(fz, copy);
        if (rw->bake_annots || rw->bake_widgets) pdf_bake_document(fz, copy, rw->bake_annots, rw->bake_widgets);
        if (rw->grayscale) {
            pdf_recolor_options gray = { 1 };
            int n = pdf_count_pages(fz, copy);
            for (int i = 0; i < n; i++) pdf_recolor_page(fz, copy, i, &gray);
            pdf_remove_output_intents(fz, copy);
        }
        if (rw->images) pdf_rewrite_images(fz, copy, (pdf_image_rewriter_options *)rw->images);
        if (rw->subset_fonts) pdf_subset_fonts(fz, copy, 0, NULL);
        pdf_save_document(fz, copy, a->dest_path, a->write);
    } fz_always(fz) {
        pdf_drop_document(fz, copy);
    } fz_catch(fz) {
        fz_rethrow(fz);
    }
}

int tpz_rewrite_file(TpzContext *ctx, const char *src_path, const char *password, const char *dest_path, const TpzRewrite *rw, const pdf_write_options *write) {
    RewriteArgs a = { src_path, password, dest_path, rw, write };
    return run(ctx, NULL, do_rewrite, &a);
}

/* ---- Export ---- */

/* A document writer, or for PNG images, named after their pages: MuPDF's writer
 * numbers them by count */
struct TpzExport {
    fz_document_writer *writer;
    char *png_path;
    float png_dpi;
};

typedef struct ExportBeginArgs {
    const char *path;
    const char *format;
    const char *options;
    TpzExport *ex;
} ExportBeginArgs;

static void do_export_begin(fz_context *fz, TpzDoc *unused, void *args) {
    (void)unused;
    ExportBeginArgs *a = args;
    if (!strcmp(a->format, "png")) {
        a->ex = fz_malloc_struct(fz, TpzExport);
        fz_try(fz) {
            a->ex->png_path = fz_strdup(fz, a->path);
            const char *res = strstr(a->options, "resolution=");
            a->ex->png_dpi = res ? (float)atof(res + strlen("resolution=")) : 72;
            if (a->ex->png_dpi <= 0) a->ex->png_dpi = 72;
        } fz_catch(fz) {
            fz_free(fz, a->ex);
            a->ex = NULL;
            fz_rethrow(fz);
        }
        return;
    }
    fz_document_writer *writer = fz_new_document_writer(fz, a->path, a->format, a->options);
    fz_try(fz) {
        a->ex = fz_malloc_struct(fz, TpzExport);
        a->ex->writer = writer;
    } fz_catch(fz) {
        fz_drop_document_writer(fz, writer);
        fz_rethrow(fz);
    }
}

TpzExport *tpz_export_begin(TpzContext *ctx, const char *path, const char *format, const char *options) {
    ExportBeginArgs a = { path, format, options, NULL };
    if (run(ctx, NULL, do_export_begin, &a) != 0) return NULL;
    return a.ex;
}

typedef struct ExportPageArgs {
    TpzExport *ex;
    int page;
} ExportPageArgs;

static void do_export_page(fz_context *fz, TpzDoc *doc, void *args) {
    ExportPageArgs *a = args;
    fz_page *page = fz_load_page(fz, doc->doc, a->page);
    fz_pixmap *pix = NULL;
    fz_var(pix);
    fz_try(fz) {
        if (a->ex->png_path) {
            char path[4096];
            fz_format_output_path(fz, path, sizeof path, a->ex->png_path, a->page + 1);
            float scale = a->ex->png_dpi / 72;
            pix = fz_new_pixmap_from_page(fz, page, fz_scale(scale, scale), fz_device_rgb(fz), 0);
            fz_set_pixmap_resolution(fz, pix, (int)a->ex->png_dpi, (int)a->ex->png_dpi);
            fz_save_pixmap_as_png(fz, pix, path);
            break;
        }
        fz_device *dev = fz_begin_page(fz, a->ex->writer, fz_bound_page(fz, page));
        fz_run_page(fz, page, dev, fz_identity, NULL);
        fz_end_page(fz, a->ex->writer);
    } fz_always(fz) {
        fz_drop_pixmap(fz, pix);
        fz_drop_page(fz, page);
    } fz_catch(fz) {
        fz_rethrow(fz);
    }
}

int tpz_export_page(TpzContext *ctx, TpzDoc *doc, TpzExport *ex, int page) {
    ExportPageArgs a = { ex, page };
    return run(ctx, doc, do_export_page, &a);
}

static void do_export_end(fz_context *fz, TpzDoc *unused, void *args) {
    (void)unused;
    TpzExport *ex = args;
    fz_try(fz) {
        if (ex->writer) fz_close_document_writer(fz, ex->writer);
    } fz_always(fz) {
        fz_drop_document_writer(fz, ex->writer);
        fz_free(fz, ex->png_path);
        fz_free(fz, ex);
    } fz_catch(fz) {
        fz_rethrow(fz);
    }
}

int tpz_export_end(TpzContext *ctx, TpzExport *ex) {
    return run(ctx, NULL, do_export_end, ex);
}

void tpz_export_abandon(TpzContext *ctx, TpzExport *ex) {
    fz_drop_document_writer(ctx->fz, ex->writer);
    fz_free(ctx->fz, ex->png_path);
    fz_free(ctx->fz, ex);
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
