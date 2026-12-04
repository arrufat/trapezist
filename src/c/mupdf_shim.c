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
    /* The annotation hidden while edited in place, and its page: holding the page keeps it
     * loaded, so MuPDF's later loads return it, with the annotation's flag */
    int hidden_obj_num;
    pdf_page *hidden_page;
    /* An EPUB's title, read from its package file: MuPDF's own drops non-ASCII letters */
    char *epub_title;
};

static pdf_annot *find_annot_by_obj_num(fz_context *fz, pdf_page *page, int obj_num);

/* Caller must hold doc->doc_mutex. Looks the annotation up again, as undo may have
 * replaced the page's annotation objects. */
static void unhide_annot_locked(fz_context *fz, TpzDoc *doc) {
    if (!doc->hidden_page) return;
    fz_try(fz) {
        pdf_annot *annot = find_annot_by_obj_num(fz, doc->hidden_page, doc->hidden_obj_num);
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

/* ---- Running MuPDF calls ---- */

typedef void (*DocFn)(fz_context *fz, TpzDoc *doc, void *args);

/* Run `fn` under the document's lock (none when `doc` is NULL), turning a MuPDF error
 * into -1, with its message in `err_buf`; 0 on success */
static int run(TpzContext *ctx, TpzDoc *doc, DocFn fn, void *args, char *err_buf, size_t err_len) {
    int status = 0;
    if (doc) pthread_mutex_lock(&doc->doc_mutex);
    fz_try(ctx->fz) {
        fn(ctx->fz, doc, args);
    } fz_catch(ctx->fz) {
        write_err(err_buf, err_len, fz_caught_message(ctx->fz));
        status = -1;
    }
    if (doc) pthread_mutex_unlock(&doc->doc_mutex);
    return status;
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

/* The <dc:title> of an EPUB's package file, found through META-INF/container.xml; NULL
 * for other documents, or when anything is missing */
static char *read_epub_title(fz_context *fz, fz_document *fz_doc, const char *path) {
    char format[32];
    if (fz_lookup_metadata(fz, fz_doc, FZ_META_FORMAT, format, sizeof format) <= 1) return NULL;
    if (strncmp(format, "EPUB", 4) != 0) return NULL;

    char *title = NULL;
    fz_archive *arch = NULL;
    fz_buffer *buf = NULL;
    fz_xml *container = NULL;
    fz_xml *opf = NULL;
    fz_var(title);
    fz_var(arch);
    fz_var(buf);
    fz_var(container);
    fz_var(opf);
    fz_try(fz) {
        arch = fz_open_archive(fz, path);
        buf = fz_read_archive_entry(fz, arch, "META-INF/container.xml");
        container = fz_parse_xml(fz, buf, 0);
        fz_drop_buffer(fz, buf);
        buf = NULL;
        const char *opf_path = fz_xml_att(fz_xml_find_dfs(container, "rootfile", NULL, NULL), "full-path");
        if (opf_path) {
            buf = fz_read_archive_entry(fz, arch, opf_path);
            opf = fz_parse_xml(fz, buf, 0);
            fz_xml *node = fz_xml_find_dfs(opf, "dc:title", NULL, NULL);
            if (!node) node = fz_xml_find_dfs(opf, "title", NULL, NULL);
            const char *text = node ? fz_xml_text(fz_xml_down(node)) : NULL;
            if (text && text[0]) title = fz_strdup(fz, text);
        }
    } fz_always(fz) {
        fz_drop_xml(fz, opf);
        fz_drop_xml(fz, container);
        fz_drop_buffer(fz, buf);
        fz_drop_archive(fz, arch);
    } fz_catch(fz) {
        fz_ignore_error(fz);
    }
    return title;
}

TpzDoc *tpz_doc_open(
    TpzContext *ctx,
    const char *path,
    const char *password,
    float em,
    const char *user_css,
    int *out_needs_password,
    char *err_buf,
    size_t err_len
) {
    *out_needs_password = 0;
    fz_document *fz_doc = NULL;
    int page_count = 0;

    fz_var(fz_doc);
    fz_try(ctx->fz) {
        /* Read when the document is laid out; the context is this document's alone */
        if (user_css) fz_set_user_css(ctx->fz, user_css);
        fz_doc = fz_open_document(ctx->fz, path);
        if (fz_needs_password(ctx->fz, fz_doc) && !(password && fz_authenticate_password(ctx->fz, fz_doc, password))) {
            *out_needs_password = 1;
            fz_throw(ctx->fz, FZ_ERROR_ARGUMENT, password ? "Incorrect password" : "Document is password-protected");
        }
        if (em > 0 && fz_is_document_reflowable(ctx->fz, fz_doc))
            fz_layout_document(ctx->fz, fz_doc, FZ_DEFAULT_LAYOUT_W, FZ_DEFAULT_LAYOUT_H, em);
        page_count = fz_count_pages(ctx->fz, fz_doc);
    } fz_catch(ctx->fz) {
        write_err(err_buf, err_len, fz_caught_message(ctx->fz));
        fz_drop_document(ctx->fz, fz_doc);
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
    doc->epub_title = read_epub_title(ctx->fz, fz_doc, path);
    pthread_mutex_init(&doc->doc_mutex, NULL);
    return doc;
}

void tpz_doc_close(TpzContext *ctx, TpzDoc *doc) {
    unhide_annot_locked(ctx->fz, doc);
    fz_drop_document(ctx->fz, doc->doc);
    pthread_mutex_destroy(&doc->doc_mutex);
    fz_free(ctx->fz, doc->epub_title);
    free(doc);
}

int tpz_doc_page_count(const TpzDoc *doc) {
    return doc->page_count;
}

int tpz_doc_is_reflowable(TpzContext *ctx, TpzDoc *doc) {
    return fz_is_document_reflowable(ctx->fz, doc->doc);
}

int tpz_doc_is_pdf(TpzContext *ctx, TpzDoc *doc) {
    return pdf_specifics(ctx->fz, doc->doc) != NULL;
}

typedef struct MetadataArgs {
    const char *key;
    char *buf;
    size_t size;
    int found;
} MetadataArgs;

static void do_metadata(fz_context *fz, TpzDoc *doc, void *args) {
    MetadataArgs *a = args;
    if (doc->epub_title && strcmp(a->key, FZ_META_INFO_TITLE) == 0) {
        fz_strlcpy(a->buf, doc->epub_title, a->size);
        a->found = 1;
        return;
    }
    a->found = fz_lookup_metadata(fz, doc->doc, a->key, a->buf, a->size) > 1;
}

int tpz_doc_metadata(TpzContext *ctx, TpzDoc *doc, const char *key, char *buf, size_t size) {
    MetadataArgs a = { key, buf, size, 0 };
    if (size == 0) return 0;
    if (run(ctx, doc, do_metadata, &a, NULL, 0) != 0 || !a.found) {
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
    return run(ctx, doc, do_set_metadata, kv, NULL, 0);
}

static void do_touch_mod_date(fz_context *fz, TpzDoc *doc, void *args) {
    (void)args;
    char date[32];
    pdf_format_date(fz, time(NULL), date, sizeof(date));
    fz_set_metadata(fz, doc->doc, FZ_META_INFO_MODIFICATIONDATE, date);
}

void tpz_doc_touch_mod_date(TpzContext *ctx, TpzDoc *doc) {
    run(ctx, doc, do_touch_mod_date, NULL, NULL, 0);
}

typedef struct LabelsArgs {
    char *labels;
    size_t stride;
    int found;
} LabelsArgs;

static void do_page_labels(fz_context *fz, TpzDoc *doc, void *args) {
    LabelsArgs *a = args;
    pdf_document *pdf = need_pdf(fz, doc);
    /* Without /PageLabels MuPDF would number pages itself: report no labels instead */
    if (!pdf_dict_getp(fz, pdf_trailer(fz, pdf), "Root/PageLabels")) return;
    for (int i = 0; i < doc->page_count; i++)
        pdf_page_label(fz, pdf, i, a->labels + (size_t)i * a->stride, a->stride);
    a->found = 1;
}

int tpz_doc_page_labels(TpzContext *ctx, TpzDoc *doc, char *labels, size_t stride) {
    LabelsArgs a = { labels, stride, 0 };
    return stride > 0 && run(ctx, doc, do_page_labels, &a, NULL, 0) == 0 && a.found;
}

typedef struct SizesArgs {
    float *widths;
    float *heights;
    int count;
} SizesArgs;

static void do_page_sizes(fz_context *fz, TpzDoc *doc, void *args) {
    SizesArgs *a = args;
    pdf_document *pdf = pdf_specifics(fz, doc->doc);
    int limit = a->count < doc->page_count ? a->count : doc->page_count;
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
        float w = r.x1 - r.x0;
        float h = r.y1 - r.y0;
        a->widths[i] = w > 1.0f ? w : 612.0f;
        a->heights[i] = h > 1.0f ? h : 792.0f;
    }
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
    SizesArgs a = { out_widths_pt, out_heights_pt, count };
    return run(ctx, doc, do_page_sizes, &a, err_buf, err_len);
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

typedef struct RunAnnotArgs {
    fz_device *dev;
} RunAnnotArgs;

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
    pdf_run_annot(fz, annot, ((RunAnnotArgs *)ud)->dev, fz_identity, NULL);
}

static void do_new_display_list(fz_context *fz, TpzDoc *doc, void *args) {
    PageArgs *a = args;
    pdf_document *pdf = pdf_specifics(fz, doc->doc);
    if (!pdf) {
        a->result = fz_new_display_list_from_page_number(fz, doc->doc, a->page);
        return;
    }
    pdf_page *page = pdf_load_page(fz, pdf, a->page);
    fz_display_list *list = NULL;
    fz_device *dev = NULL;
    fz_var(list);
    fz_var(dev);
    fz_try(fz) {
        list = fz_new_display_list(fz, fz_bound_page(fz, (fz_page *)page));
        dev = fz_new_list_device(fz, list);
        pdf_run_page_contents(fz, page, dev, fz_identity, NULL);
        RunAnnotArgs r = { dev };
        each_annot_in_order(fz, page, run_annot_visit, &r);
        fz_close_device(fz, dev);
        a->result = list;
        list = NULL;
    } fz_always(fz) {
        fz_drop_device(fz, dev);
        fz_drop_display_list(fz, list);
        pdf_drop_page(fz, page);
    } fz_catch(fz) {
        fz_rethrow(fz);
    }
}

TpzDisplayList *tpz_doc_new_display_list(TpzContext *ctx, TpzDoc *doc, int page_num, char *err_buf, size_t err_len) {
    PageArgs a = { .page = page_num };
    run(ctx, doc, do_new_display_list, &a, err_buf, err_len);
    return a.result;
}

static void do_hide_annot(fz_context *fz, TpzDoc *doc, void *args) {
    PageArgs *a = args;
    unhide_annot_locked(fz, doc);
    pdf_document *pdf = pdf_specifics(fz, doc->doc);
    if (!pdf || a->obj_num <= 0) return;
    pdf_page *page = pdf_load_page(fz, pdf, a->page);
    fz_try(fz) {
        pdf_annot *annot = find_annot_by_obj_num(fz, page, a->obj_num);
        if (annot) {
            pdf_set_annot_hidden_for_editing(fz, annot, 1);
            doc->hidden_obj_num = a->obj_num;
            doc->hidden_page = pdf_keep_page(fz, page);
        }
    } fz_always(fz) {
        pdf_drop_page(fz, page);
    } fz_catch(fz) {
        fz_rethrow(fz);
    }
}

void tpz_doc_hide_annot(TpzContext *ctx, TpzDoc *doc, int page_num, int obj_num) {
    PageArgs a = { .page = page_num, .obj_num = obj_num };
    run(ctx, doc, do_hide_annot, &a, NULL, 0);
}

TpzDisplayList *tpz_display_list_keep(TpzContext *ctx, TpzDisplayList *dl) {
    return fz_keep_display_list(ctx->fz, dl);
}

void tpz_display_list_drop(TpzContext *ctx, TpzDisplayList *dl) {
    fz_drop_display_list(ctx->fz, dl);
}
static int render_display_list_impl(
    TpzContext *ctx,
    TpzDisplayList *dl,
    float scale,
    int rotation_deg,
    int bgra,
    const fz_irect *clip_req,
    TpzPixmap *out_pix,
    char *err_buf,
    size_t err_len
) {
    if (scale <= 0.0f) {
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

        /* MuPDF draws straight into the buffer handed to GTK */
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
    const TpzIRect *clip,
    TpzPixmap *out_pix,
    char *err_buf,
    size_t err_len
) {
    if (!clip) {
        return render_display_list_impl(ctx, dl, scale, rotation_deg, 0, NULL, out_pix, err_buf, err_len);
    }
    if (clip->w <= 0 || clip->h <= 0) {
        write_err(err_buf, err_len, "invalid tile dimensions");
        return -1;
    }
    fz_irect clip_req = fz_make_irect(clip->x, clip->y, clip->x + clip->w, clip->y + clip->h);
    return render_display_list_impl(ctx, dl, scale, rotation_deg, 0, &clip_req, out_pix, err_buf, err_len);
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
    TpzDisplayList *dl = tpz_doc_new_display_list(ctx, doc, page_num, err_buf, err_len);
    if (!dl) return -1;
    int status = render_display_list_impl(ctx, dl, scale, rotation_deg, 1, NULL, out_pix, err_buf, err_len);
    fz_drop_display_list(ctx->fz, dl);
    return status;
}

typedef struct RenderAnnotArgs {
    int page;
    int obj_num;
    float scale;
    int rotation_deg;
    TpzPixmap *out;
} RenderAnnotArgs;

static void do_render_annot(fz_context *fz, TpzDoc *doc, void *args) {
    RenderAnnotArgs *a = args;
    pdf_page *page = pdf_load_page(fz, need_pdf(fz, doc), a->page);
    fz_pixmap *pix = NULL;
    fz_device *dev = NULL;
    uint8_t *buf = NULL;
    fz_var(pix);
    fz_var(dev);
    fz_var(buf);
    fz_try(fz) {
        pdf_annot *annot = find_annot_by_obj_num(fz, page, a->obj_num);
        if (!annot) fz_throw(fz, FZ_ERROR_ARGUMENT, "annotation not found");

        fz_matrix ctm = fz_pre_rotate(fz_scale(a->scale, a->scale), (float)a->rotation_deg);
        fz_irect bbox = fz_round_rect(fz_transform_rect(pdf_bound_annot(fz, annot), ctm));
        int w = bbox.x1 - bbox.x0;
        int h = bbox.y1 - bbox.y0;
        if (w < 1 || h < 1 || w > 8192 || h > 8192) fz_throw(fz, FZ_ERROR_ARGUMENT, "annotation too small or large to render");
        int stride = w * 4;
        size_t total = (size_t)stride * (size_t)h;
        buf = (uint8_t *)malloc(total);
        if (!buf) fz_throw(fz, FZ_ERROR_SYSTEM, "failed to allocate pixmap buffer");

        /* Premultiplied RGBA over transparency */
        pix = fz_new_pixmap_with_bbox_and_data(fz, fz_device_rgb(fz), bbox, NULL, 1, buf);
        fz_clear_pixmap(fz, pix);
        dev = fz_new_draw_device(fz, fz_identity, pix);
        pdf_run_annot(fz, annot, dev, ctm, NULL);
        fz_close_device(fz, dev);

        *a->out = (TpzPixmap){ buf, total, w, h, stride };
        buf = NULL;
    } fz_always(fz) {
        fz_drop_device(fz, dev);
        fz_drop_pixmap(fz, pix);
        pdf_drop_page(fz, page);
        free(buf);
    } fz_catch(fz) {
        fz_rethrow(fz);
    }
}

int tpz_doc_render_annot(
    TpzContext *ctx,
    TpzDoc *doc,
    int page_num,
    int obj_num,
    float scale,
    int rotation_deg,
    TpzPixmap *out_pix,
    char *err_buf,
    size_t err_len
) {
    memset(out_pix, 0, sizeof(*out_pix));
    if (scale <= 0.0f || obj_num <= 0) {
        write_err(err_buf, err_len, "invalid render arguments");
        return -1;
    }
    RenderAnnotArgs a = { page_num, obj_num, scale, rotation_deg, out_pix };
    return run(ctx, doc, do_render_annot, &a, err_buf, err_len);
}

void tpz_samples_free(void *samples) {
    free(samples);
}

/* ---- Outline, links ---- */

static void emit_outline(fz_context *fz, fz_document *doc, fz_outline *node, int depth, const Emitter *out) {
    for (fz_outline *it = node; it != NULL; it = it->next) {
        TpzOutlineItem item = { it->title ? it->title : "", -1, 0.0f, depth };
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

static void do_outline(fz_context *fz, TpzDoc *doc, void *args) {
    fz_outline *outline = fz_load_outline(fz, doc->doc);
    fz_try(fz) emit_outline(fz, doc->doc, outline, 0, args);
    fz_always(fz) fz_drop_outline(fz, outline);
    fz_catch(fz) fz_rethrow(fz);
}

int tpz_doc_load_outline(TpzContext *ctx, TpzDoc *doc, TpzEmit emit_item, void *user) {
    Emitter out = { emit_item, user };
    return run(ctx, doc, do_outline, &out, NULL, 0);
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
            TpzLink item = { { l->rect.x0, l->rect.y0, l->rect.x1, l->rect.y1 }, -1, 0.0f, NULL };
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
    return run(ctx, doc, do_page_links, &a, NULL, 0);
}

/* ---- Structured text: search, selection, images ---- */

_Static_assert(TPZ_SEARCH_IGNORE_CASE == FZ_SEARCH_IGNORE_CASE, "search flags");
_Static_assert(TPZ_SEARCH_IGNORE_DIACRITICS == FZ_SEARCH_IGNORE_DIACRITICS, "search flags");
_Static_assert(TPZ_SEARCH_REGEXP == FZ_SEARCH_REGEXP, "search flags");

typedef struct SearchArgs {
    TpzStext *st;
    const char *needle;
    int options;
    Emitter out;
} SearchArgs;

typedef struct SelectionArgs {
    TpzStext *st;
    fz_point a, b;
    Emitter out;
} SelectionArgs;

static int char_inside(const fz_stext_char *ch, fz_rect area) {
    fz_point mid = { (ch->quad.ul.x + ch->quad.lr.x) * 0.5f, (ch->quad.ul.y + ch->quad.lr.y) * 0.5f };
    return fz_is_point_inside_rect(mid, area);
}

/* The line holding `area`: the first with a character centred inside it. Walks into
 * structure blocks. */
static fz_stext_line *line_holding(fz_stext_block *block, fz_rect area) {
    for (; block; block = block->next) {
        if (block->type == FZ_STEXT_BLOCK_STRUCT) {
            fz_stext_line *inner = block->u.s.down ? line_holding(block->u.s.down->first_block, area) : NULL;
            if (inner) return inner;
            continue;
        }
        if (block->type != FZ_STEXT_BLOCK_TEXT || !fz_is_valid_rect(fz_intersect_rect(block->bbox, area))) continue;
        for (fz_stext_line *line = block->u.t.first_line; line; line = line->next) {
            if (!fz_is_valid_rect(fz_intersect_rect(line->bbox, area))) continue;
            for (fz_stext_char *ch = line->first_char; ch; ch = ch->next)
                if (char_inside(ch, area)) return line;
        }
    }
    return NULL;
}

/* A match, with the text of its line, where the characters inside `area` bound it */
static void emit_hit(fz_context *fz, fz_stext_page *stext, fz_rect r, const Emitter *out) {
    TpzSearchHit hit = { { r.x0, r.y0, r.x1, r.y1 }, NULL, 0, 0 };
    /* A little slack, so characters drawn at the box's edge count */
    fz_rect area = fz_expand_rect(r, 0.5f);
    fz_stext_line *line = line_holding(stext->first_block, area);
    if (!line) {
        emit(fz, out, &hit);
        return;
    }
    fz_buffer *text = fz_new_buffer(fz, 64);
    fz_try(fz) {
        int start = -1, end = -1;
        for (fz_stext_char *ch = line->first_char; ch; ch = ch->next) {
            int inside = char_inside(ch, area);
            if (inside && start < 0) start = (int)text->len;
            fz_append_rune(fz, text, ch->c);
            if (inside) end = (int)text->len;
        }
        hit.context = fz_string_from_buffer(fz, text);
        hit.match_start = start;
        hit.match_len = end - start;
        emit(fz, out, &hit);
    } fz_always(fz) {
        fz_drop_buffer(fz, text);
    } fz_catch(fz) {
        fz_rethrow(fz);
    }
}

static void do_needle_valid(fz_context *fz, TpzDoc *doc, void *args) {
    (void)doc;
    const SearchArgs *a = args;
    fz_drop_search(fz, fz_new_search(fz, a->needle, (fz_search_options)a->options));
}

int tpz_search_needle_valid(TpzContext *ctx, const char *needle, int options) {
    SearchArgs a = { NULL, needle, options, { NULL, NULL } };
    return run(ctx, NULL, do_needle_valid, &a, NULL, 0) == 0;
}

static void do_search(fz_context *fz, TpzDoc *doc, void *args) {
    (void)doc;
    const SearchArgs *a = args;
    fz_stext_page *stext = (fz_stext_page *)a->st;
    fz_quad quads[512];
    int n = fz_match_stext_page(fz, stext, a->needle, NULL, quads, 512, (fz_search_options)a->options);
    for (int i = 0; i < n; i++) emit_hit(fz, stext, fz_rect_from_quad(quads[i]), &a->out);
}

int tpz_stext_search(TpzContext *ctx, TpzStext *st, const char *needle, int options, TpzEmit emit_hit_fn, void *user) {
    if (!needle[0]) return -1;
    SearchArgs a = { st, needle, options, { emit_hit_fn, user } };
    return run(ctx, NULL, do_search, &a, NULL, 0);
}

TpzStext *tpz_stext_new(TpzContext *ctx, TpzDisplayList *dl) {
    fz_stext_options opts = { .flags = FZ_STEXT_PRESERVE_IMAGES };
    fz_stext_page *stext = NULL;
    fz_try(ctx->fz) stext = fz_new_stext_page_from_display_list(ctx->fz, dl, &opts);
    fz_catch(ctx->fz) stext = NULL;
    return (TpzStext *)stext;
}

void tpz_stext_drop(TpzContext *ctx, TpzStext *st) {
    fz_drop_stext_page(ctx->fz, (fz_stext_page *)st);
}

static fz_stext_line *line_at_point(fz_stext_block *block, fz_point p) {
    for (; block; block = block->next) {
        if (block->type == FZ_STEXT_BLOCK_STRUCT) {
            fz_stext_line *inner = block->u.s.down ? line_at_point(block->u.s.down->first_block, p) : NULL;
            if (inner) return inner;
            continue;
        }
        if (block->type != FZ_STEXT_BLOCK_TEXT || !fz_is_point_inside_rect(p, block->bbox)) continue;
        for (fz_stext_line *line = block->u.t.first_line; line; line = line->next)
            if (fz_is_point_inside_rect(p, line->bbox)) return line;
    }
    return NULL;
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

typedef struct LineAtArgs {
    TpzStext *st;
    fz_point p;
    Emitter out;
} LineAtArgs;

static void do_line_at(fz_context *fz, TpzDoc *doc, void *args) {
    (void)doc;
    const LineAtArgs *a = args;
    fz_stext_line *line = line_at_point(((fz_stext_page *)a->st)->first_block, a->p);
    /* Only text running left to right along the page can be retyped in place */
    if (!line || !line->first_char || line->wmode != 0 || line->dir.x < 0.99f) return;
    const fz_stext_char *first = line->first_char;
    TpzTextLine out = {
        .bbox = { line->bbox.x0, line->bbox.y0, line->bbox.x1, line->bbox.y1 },
        .origin_x = first->origin.x,
        .origin_y = first->origin.y,
        .size = first->size,
        .color = {
            ((first->argb >> 16) & 0xff) / 255.0f,
            ((first->argb >> 8) & 0xff) / 255.0f,
            (first->argb & 0xff) / 255.0f,
        },
        .family = !first->font                        ? TPZ_FAMILY_SANS
                  : fz_font_is_monospaced(fz, first->font) ? TPZ_FAMILY_MONO
                  : fz_font_is_serif(fz, first->font)      ? TPZ_FAMILY_SERIF
                                                           : TPZ_FAMILY_SANS,
    };
    fz_buffer *text = fz_new_buffer(fz, 64);
    fz_try(fz) {
        for (fz_stext_char *ch = line->first_char; ch; ch = ch->next) fz_append_rune(fz, text, ch->c);
        out.text = fz_string_from_buffer(fz, text);
        emit(fz, &a->out, &out);
    } fz_always(fz) {
        fz_drop_buffer(fz, text);
    } fz_catch(fz) {
        fz_rethrow(fz);
    }
}

int tpz_stext_line_at(TpzContext *ctx, TpzStext *st, float x, float y, TpzEmit emit_line, void *user) {
    LineAtArgs a = { st, fz_make_point(x, y), { emit_line, user } };
    return run(ctx, NULL, do_line_at, &a, NULL, 0);
}

int tpz_stext_text_at(TpzStext *st, float x, float y) {
    return line_at_point(((fz_stext_page *)st)->first_block, fz_make_point(x, y)) != NULL;
}

int tpz_stext_image_at(TpzStext *st, float x, float y) {
    return image_at(((fz_stext_page *)st)->first_block, fz_make_point(x, y)) != NULL;
}

static void do_extract_image(fz_context *fz, TpzDoc *doc, void *args) {
    (void)doc;
    const SelectionArgs *a = args;
    fz_stext_block *block = image_at(((fz_stext_page *)a->st)->first_block, a->a);
    if (!block) fz_throw(fz, FZ_ERROR_ARGUMENT, "no image there");
    fz_image *image = block->u.i.image;
    fz_compressed_buffer *cbuf = fz_compressed_image_buffer(fz, image);
    TpzBytes bytes = { NULL, 0, TPZ_IMAGE_PNG };
    if (cbuf && cbuf->buffer && cbuf->params.type == FZ_IMAGE_JPEG) {
        /* A JPEG as embedded, byte for byte: no re-encoding */
        unsigned char *data;
        bytes.len = fz_buffer_storage(fz, cbuf->buffer, &data);
        bytes.data = data;
        bytes.format = TPZ_IMAGE_JPEG;
        emit(fz, &a->out, &bytes);
        return;
    }
    /* The image's own pixels, at its full resolution */
    fz_buffer *png = fz_new_buffer_from_image_as_png(fz, image, fz_default_color_params);
    fz_try(fz) {
        unsigned char *data;
        bytes.len = fz_buffer_storage(fz, png, &data);
        bytes.data = data;
        emit(fz, &a->out, &bytes);
    } fz_always(fz) {
        fz_drop_buffer(fz, png);
    } fz_catch(fz) {
        fz_rethrow(fz);
    }
}

int tpz_stext_extract_image(TpzContext *ctx, TpzStext *st, float x, float y, TpzEmit emit_bytes, void *user) {
    SelectionArgs a = { st, { x, y }, { 0, 0 }, { emit_bytes, user } };
    return run(ctx, NULL, do_extract_image, &a, NULL, 0);
}

static void do_highlight(fz_context *fz, TpzDoc *doc, void *args) {
    (void)doc;
    const SelectionArgs *a = args;
    fz_quad quads[1024];
    int n = fz_highlight_selection(fz, (fz_stext_page *)a->st, a->a, a->b, quads, 1024);
    for (int i = 0; i < n; i++) {
        fz_rect r = fz_rect_from_quad(quads[i]);
        TpzRect rect = { r.x0, r.y0, r.x1, r.y1 };
        emit(fz, &a->out, &rect);
    }
}

int tpz_stext_highlight(TpzContext *ctx, TpzStext *st, float ax, float ay, float bx, float by, TpzEmit emit_rect, void *user) {
    SelectionArgs a = { st, { ax, ay }, { bx, by }, { emit_rect, user } };
    return run(ctx, NULL, do_highlight, &a, NULL, 0);
}

typedef struct SnapArgs {
    TpzStext *st;
    fz_point a, b;
    int mode;
} SnapArgs;

static void do_snap(fz_context *fz, TpzDoc *doc, void *args) {
    (void)doc;
    SnapArgs *s = args;
    fz_snap_selection(fz, (fz_stext_page *)s->st, &s->a, &s->b, s->mode);
}

int tpz_stext_snap(TpzContext *ctx, TpzStext *st, float a[2], float b[2], int mode) {
    SnapArgs s = { st, { a[0], a[1] }, { b[0], b[1] }, mode };
    int status = run(ctx, NULL, do_snap, &s, NULL, 0);
    a[0] = s.a.x, a[1] = s.a.y, b[0] = s.b.x, b[1] = s.b.y;
    return status;
}

static void do_copy(fz_context *fz, TpzDoc *doc, void *args) {
    (void)doc;
    const SelectionArgs *a = args;
    char *text = fz_copy_selection(fz, (fz_stext_page *)a->st, a->a, a->b, 0);
    fz_try(fz) emit(fz, &a->out, text);
    fz_always(fz) fz_free(fz, text);
    fz_catch(fz) fz_rethrow(fz);
}

int tpz_stext_copy(TpzContext *ctx, TpzStext *st, float ax, float ay, float bx, float by, TpzEmit emit_text, void *user) {
    SelectionArgs a = { st, { ax, ay }, { bx, by }, { emit_text, user } };
    return run(ctx, NULL, do_copy, &a, NULL, 0);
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

/* The name of an encoding, without the "Encoding" of "WinAnsiEncoding" */
static void encoding_name(const char *name, char *buf, size_t size) {
    size_t n = strlen(name);
    if (n > 8 && strcmp(name + n - 8, "Encoding") == 0) n -= 8;
    snprintf(buf, size, "%.*s", (int)n, name);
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
    int len;
    fi->standard = !fi->embedded && fz_lookup_base14_font(fz, name, &len) != NULL;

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
    if (!pdf_is_dict(fz, font) || !first_visit(fz, scan->fonts, font)) return;
    TpzFontInfo fi;
    font_info(fz, font, &fi);
    emit(fz, &scan->out, &fi);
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
    return run(ctx, doc, do_list_fonts, &scan, NULL, 0);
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
static TpzAnnotType map_annot_type(enum pdf_annot_type t) {
    switch (t) {
        case PDF_ANNOT_HIGHLIGHT: return TPZ_ANNOT_HIGHLIGHT;
        case PDF_ANNOT_FREE_TEXT: return TPZ_ANNOT_FREE_TEXT;
        case PDF_ANNOT_INK: return TPZ_ANNOT_INK;
        case PDF_ANNOT_WIDGET: return TPZ_ANNOT_WIDGET;
        case PDF_ANNOT_REDACT: return TPZ_ANNOT_REDACT;
        case PDF_ANNOT_STAMP: return TPZ_ANNOT_STAMP;
        case PDF_ANNOT_TEXT: return TPZ_ANNOT_NOTE;
        case PDF_ANNOT_CARET: return TPZ_ANNOT_CARET;
        case PDF_ANNOT_LINE: return TPZ_ANNOT_LINE;
        case PDF_ANNOT_SQUARE: return TPZ_ANNOT_SQUARE;
        case PDF_ANNOT_CIRCLE: return TPZ_ANNOT_CIRCLE;
        case PDF_ANNOT_POLYGON: return TPZ_ANNOT_POLYGON;
        case PDF_ANNOT_POLY_LINE: return TPZ_ANNOT_POLYLINE;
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
    return run(ctx, doc, do_has_javascript, &found, NULL, 0) == 0 && found;
}

/* ---- PDF Annotations, AcroForm Widgets & Saving ---- */

/* Who new annotations are written by; empty for no one. Set from the GTK main thread. */
static char annot_author[256];

void tpz_set_annot_author(const char *author) {
    snprintf(annot_author, sizeof(annot_author), "%s", author ? author : "");
}

/* Date `annot` as changed now, and as made now if `made`; MuPDF dates neither */
static void date_annot(fz_context *fz, pdf_annot *annot, int made) {
    int64_t now = (int64_t)time(NULL);
    fz_try(fz) {
        if (made) pdf_set_annot_creation_date(fz, annot, now);
        pdf_set_annot_modification_date(fz, annot, now);
    } fz_catch(fz) {
        /* Not every kind holds dates */
    }
}

/* A new annotation of `type` on `page`, signed with the author's name and dated */
static pdf_annot *create_annot(fz_context *fz, pdf_page *page, enum pdf_annot_type type) {
    pdf_annot *annot = pdf_create_annot(fz, page, type);
    if (annot_author[0]) {
        fz_try(fz) {
            pdf_set_annot_author(fz, annot, annot_author);
        } fz_catch(fz) {
            pdf_drop_annot(fz, annot);
            fz_rethrow(fz);
        }
    }
    date_annot(fz, annot, 1);
    return annot;
}

/* MuPDF keeps a page's form widgets apart from its other annotations */
static pdf_annot *find_annot_by_obj_num(fz_context *fz, pdf_page *page, int obj_num) {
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
    return run(ctx, doc, do_query, &a, NULL, 0) == 0 && a.result;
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
    info->type = map_annot_type(type);
    info->widget_type = TPZ_WIDGET_NONE;
    info->font_size = 12.0f;
    snprintf(info->font_name, sizeof(info->font_name), "Helv");
    fz_rect r = pdf_bound_annot(fz, a);
    info->rect = (TpzRect){ r.x0, r.y0, r.x1, r.y1 };

    int ncomp = 0;
    float col[4] = { 0, 0, 0, 0 };
    pdf_annot_color(fz, a, &ncomp, col);
    copy_pdf_color(ncomp, col, info->color);
    info->has_color = ncomp > 0;
    info->subtype = pdf_string_from_annot_type(fz, type);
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
        float size = 12.0f;
        pdf_annot_default_appearance(fz, a, &font, &size, &ncomp, col);
        if (font && font[0]) snprintf(info->font_name, sizeof(info->font_name), "%s", font);
        if (size > 1.0f) info->font_size = size;
        copy_pdf_color(ncomp, col, info->color);
    }
    if (is_stroked(type)) info->border_width = pdf_annot_border_width(fz, a);

    const char *text;
    if (type == PDF_ANNOT_WIDGET) {
        info->widget_type = map_widget_type(pdf_widget_type(fz, a));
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

/* The page text under text markup `a`, its lines joined by spaces, or NULL; the
 * caller frees it */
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
            for (char *p = line; *p; p++) if (*p == '\n' || *p == '\r' || *p == '\t') *p = ' ';
            if (line[0]) {
                if (fz_buffer_storage(fz, buf, NULL) > 0) fz_append_byte(fz, buf, ' ');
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

typedef struct ListAnnotArgs {
    PageArgs *a;
    /* The page's text, read once for all its markup */
    fz_stext_page **stext;
} ListAnnotArgs;

static void list_annot_visit(fz_context *fz, pdf_annot *annot, int is_widget, void *ud) {
    ListAnnotArgs *l = ud;
    if (pdf_to_num(fz, pdf_annot_obj(fz, annot)) <= 0) return;
    enum pdf_annot_type type = is_widget ? PDF_ANNOT_WIDGET : pdf_annot_type(fz, annot);
    if (type == PDF_ANNOT_LINK || type == PDF_ANNOT_POPUP) return;
    TpzAnnotInfo info;
    annot_info(fz, annot, type, &info);
    char *marked = NULL;
    fz_var(marked);
    fz_try(fz) {
        if (marks_text(type)) {
            if (!*l->stext) *l->stext = fz_new_stext_page_from_page(fz, (fz_page *)pdf_annot_page(fz, annot), NULL);
            marked = marked_text(fz, *l->stext, annot);
            info.marked_text = marked;
        }
        emit(fz, &l->a->out, &info);
    } fz_always(fz) {
        fz_free(fz, marked);
    } fz_catch(fz) {
        fz_rethrow(fz);
    }
}

static void do_page_annots(fz_context *fz, TpzDoc *doc, void *args) {
    PageArgs *a = args;
    pdf_document *pdf = pdf_specifics(fz, doc->doc);
    if (!pdf) return;
    pdf_page *page = pdf_load_page(fz, pdf, a->page);
    fz_stext_page *stext = NULL;
    fz_var(stext);
    fz_try(fz) {
        ListAnnotArgs l = { a, &stext };
        each_annot_in_order(fz, page, list_annot_visit, &l);
    } fz_always(fz) {
        fz_drop_stext_page(fz, stext);
        pdf_drop_page(fz, page);
    } fz_catch(fz) {
        fz_rethrow(fz);
    }
}

int tpz_doc_list_page_annots(TpzContext *ctx, TpzDoc *doc, int page_num, TpzEmit emit_annot, void *user) {
    PageArgs a = { .page = page_num, .out = { emit_annot, user } };
    return run(ctx, doc, do_page_annots, &a, NULL, 0);
}

typedef void (*PdfPageOpFn)(fz_context *fz, pdf_document *pdf, pdf_page *page, pdf_annot *target, void *ud);

typedef struct PageOp {
    int page;
    const char *name;
    int merge;
    int target_obj_num;
    PdfPageOpFn fn;
    void *ud;
} PageOp;

typedef void (*PdfOpFn)(fz_context *fz, pdf_document *pdf, void *ud);

/* Run `fn` as one undo step, or with `merge` as part of the last one */
static void pdf_op(fz_context *fz, TpzDoc *doc, const char *name, int merge, PdfOpFn fn, void *ud) {
    pdf_document *pdf = need_pdf(fz, doc);
    if (!pdf->journal) pdf_enable_journal(fz, pdf);
    if (merge && pdf_can_undo(fz, pdf)) {
        pdf_begin_implicit_operation(fz, pdf);
    } else {
        pdf_begin_operation(fz, pdf, name);
    }
    fz_try(fz) {
        fn(fz, pdf, ud);
    } fz_catch(fz) {
        pdf_abandon_operation(fz, pdf);
        fz_rethrow(fz);
    }
    pdf_end_operation(fz, pdf);
}

static void page_op(fz_context *fz, pdf_document *pdf, void *ud) {
    PageOp *op = ud;
    pdf_page *page = pdf_load_page(fz, pdf, op->page);
    fz_try(fz) {
        pdf_annot *target = NULL;
        if (op->target_obj_num > 0) {
            target = find_annot_by_obj_num(fz, page, op->target_obj_num);
            if (!target) fz_throw(fz, FZ_ERROR_ARGUMENT, "annotation not found");
        }
        op->fn(fz, pdf, page, target, op->ud);
    } fz_always(fz) {
        pdf_drop_page(fz, page);
    } fz_catch(fz) {
        fz_rethrow(fz);
    }
}

static void do_page_op(fz_context *fz, TpzDoc *doc, void *args) {
    PageOp *op = args;
    pdf_op(fz, doc, op->name, op->merge, page_op, op);
}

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
    PageOp op = { page_num, op_name, merge, target_obj_num, fn, ud };
    return run(ctx, doc, do_page_op, &op, err_buf, err_len);
}
static fz_rect rect_from_c(TpzRect r) {
    return fz_make_rect(r.x0, r.y0, r.x1, r.y1);
}

typedef struct MarkupOp {
    enum pdf_annot_type type;
    const TpzRect *rects;
    int count;
    const float *rgb;
    float opacity;
    int out_obj_num;
} MarkupOp;

static void op_add_markup(fz_context *fz, pdf_document *pdf, pdf_page *page, pdf_annot *target, void *ud) {
    (void)pdf;
    (void)target;
    MarkupOp *op = ud;
    fz_quad *quads = fz_malloc_array(fz, op->count, fz_quad);
    pdf_annot *annot = NULL;
    fz_var(annot);
    fz_try(fz) {
        for (int i = 0; i < op->count; i++) quads[i] = fz_quad_from_rect(rect_from_c(op->rects[i]));
        annot = create_annot(fz, page, op->type);
        pdf_set_annot_quad_points(fz, annot, op->count, quads);
        if (op->rgb) {
            pdf_set_annot_color(fz, annot, 3, op->rgb);
            pdf_set_annot_opacity(fz, annot, op->opacity > 0.0f ? op->opacity : 0.45f);
        }
        pdf_update_annot(fz, annot);
        op->out_obj_num = pdf_to_num(fz, pdf_annot_obj(fz, annot));
    } fz_always(fz) {
        pdf_drop_annot(fz, annot);
        fz_free(fz, quads);
    } fz_catch(fz) {
        fz_rethrow(fz);
    }
}

int tpz_doc_add_markup(
    TpzContext *ctx,
    TpzDoc *doc,
    int page_num,
    TpzAnnotType type,
    const TpzRect *rects,
    size_t count,
    const float rgb[3],
    float opacity,
    int *out_obj_num,
    char *err_buf,
    size_t err_len
) {
    if (out_obj_num) *out_obj_num = 0;
    enum pdf_annot_type pdf_type;
    const char *name;
    switch (type) {
        case TPZ_ANNOT_HIGHLIGHT: pdf_type = PDF_ANNOT_HIGHLIGHT; name = "Add Highlight"; break;
        case TPZ_ANNOT_UNDERLINE: pdf_type = PDF_ANNOT_UNDERLINE; name = "Add Underline"; break;
        case TPZ_ANNOT_STRIKE_OUT: pdf_type = PDF_ANNOT_STRIKE_OUT; name = "Add Strikeout"; break;
        case TPZ_ANNOT_SQUIGGLY: pdf_type = PDF_ANNOT_SQUIGGLY; name = "Add Squiggly Underline"; break;
        case TPZ_ANNOT_REDACT: pdf_type = PDF_ANNOT_REDACT; name = "Mark for Redaction"; break;
        default: pdf_type = PDF_ANNOT_UNKNOWN; name = NULL; break;
    }
    if (!rects || count == 0 || !name) {
        write_err(err_buf, err_len, "invalid markup arguments");
        return -1;
    }
    MarkupOp op = { pdf_type, rects, (int)count, rgb, opacity, 0 };
    int status = run_pdf_page_op(ctx, doc, page_num, name, 0, 0, op_add_markup, &op, err_buf, err_len);
    if (status == 0 && out_obj_num) *out_obj_num = op.out_obj_num;
    return status;
}

/* Any text touching a mark goes, and so do the image pixels and vector graphics it covers */
static pdf_redact_options redact_options(void) {
    pdf_redact_options opts = {
        .black_boxes = 1,
        .image_method = PDF_REDACT_IMAGE_PIXELS,
        .line_art = PDF_REDACT_LINE_ART_REMOVE_IF_COVERED,
        .text = PDF_REDACT_TEXT_REMOVE,
    };
    return opts;
}

static void op_redact_now(fz_context *fz, pdf_document *pdf, pdf_page *page, pdf_annot *target, void *ud) {
    MarkupOp *op = ud;
    op_add_markup(fz, pdf, page, target, op);
    pdf_annot *annot = find_annot_by_obj_num(fz, page, op->out_obj_num);
    if (!annot) fz_throw(fz, FZ_ERROR_ARGUMENT, "redaction mark not found");
    pdf_redact_options opts = redact_options();
    pdf_apply_redaction(fz, annot, &opts);
}

int tpz_doc_redact(TpzContext *ctx, TpzDoc *doc, int page_num, const TpzRect *rects, size_t count, char *err_buf, size_t err_len) {
    if (!rects || count == 0) {
        write_err(err_buf, err_len, "nothing to redact");
        return -1;
    }
    MarkupOp op = { PDF_ANNOT_REDACT, rects, (int)count, NULL, 0.0f, 0 };
    return run_pdf_page_op(ctx, doc, page_num, "Redact", 0, 0, op_redact_now, &op, err_buf, err_len);
}

static void op_apply_redactions(fz_context *fz, pdf_document *pdf, void *ud) {
    int *pages = ud;
    pdf_redact_options opts = redact_options();
    pdf_page *page = NULL;
    fz_var(page);
    fz_try(fz) {
        for (int i = 0, n = pdf_count_pages(fz, pdf); i < n; i++) {
            page = pdf_load_page(fz, pdf, i);
            if (pdf_redact_page(fz, pdf, page, &opts)) (*pages)++;
            pdf_drop_page(fz, page);
            page = NULL;
        }
    } fz_always(fz) {
        pdf_drop_page(fz, page);
    } fz_catch(fz) {
        fz_rethrow(fz);
    }
}

static void do_apply_redactions(fz_context *fz, TpzDoc *doc, void *args) {
    pdf_op(fz, doc, "Apply Redactions", 0, op_apply_redactions, args);
}

int tpz_doc_apply_redactions(TpzContext *ctx, TpzDoc *doc, int *out_pages, char *err_buf, size_t err_len) {
    int pages = 0;
    int status = run(ctx, doc, do_apply_redactions, &pages, err_buf, err_len);
    if (out_pages) *out_pages = status == 0 ? pages : 0;
    return status;
}

typedef struct StampOp {
    const char *path;
    float x, y, max_w, max_h;
    int out_obj_num;
} StampOp;

static void op_add_image_stamp(fz_context *fz, pdf_document *pdf, pdf_page *page, pdf_annot *target, void *ud) {
    (void)pdf;
    (void)target;
    StampOp *op = ud;
    fz_image *image = fz_new_image_from_file(fz, op->path);
    pdf_annot *annot = NULL;
    fz_var(annot);
    fz_try(fz) {
        /* The image's own size, in points at its resolution */
        int xres = 96, yres = 96;
        fz_image_resolution(image, &xres, &yres);
        float w = image->w * 72.0f / (xres > 0 ? xres : 96);
        float h = image->h * 72.0f / (yres > 0 ? yres : 96);
        float s = 1.0f;
        if (w * s > op->max_w) s = op->max_w / w;
        if (h * s > op->max_h) s = op->max_h / h;
        w *= s;
        h *= s;
        /* On the page, as near the point as it fits */
        fz_rect bounds = fz_bound_page(fz, (fz_page *)page);
        float x = fz_max(bounds.x0, fz_min(op->x, bounds.x1 - w));
        float y = fz_max(bounds.y0, fz_min(op->y, bounds.y1 - h));

        annot = create_annot(fz, page, PDF_ANNOT_STAMP);
        pdf_set_annot_rect(fz, annot, fz_make_rect(x, y, x + w, y + h));
        pdf_set_annot_stamp_image(fz, annot, image);
        const char *name = strrchr(op->path, '/');
        pdf_set_annot_contents(fz, annot, name ? name + 1 : op->path);
        pdf_update_annot(fz, annot);
        op->out_obj_num = pdf_to_num(fz, pdf_annot_obj(fz, annot));
    } fz_always(fz) {
        pdf_drop_annot(fz, annot);
        fz_drop_image(fz, image);
    } fz_catch(fz) {
        fz_rethrow(fz);
    }
}

int tpz_doc_add_image_stamp(
    TpzContext *ctx,
    TpzDoc *doc,
    int page_num,
    const char *path,
    float x,
    float y,
    float max_w,
    float max_h,
    int *out_obj_num,
    char *err_buf,
    size_t err_len
) {
    if (out_obj_num) *out_obj_num = 0;
    if (!path || max_w <= 0 || max_h <= 0) {
        write_err(err_buf, err_len, "invalid image arguments");
        return -1;
    }
    StampOp op = { path, x, y, max_w, max_h, 0 };
    int status = run_pdf_page_op(ctx, doc, page_num, "Add Image", 0, 0, op_add_image_stamp, &op, err_buf, err_len);
    if (status == 0 && out_obj_num) *out_obj_num = op.out_obj_num;
    return status;
}

static void op_set_stamp_image(fz_context *fz, pdf_document *pdf, pdf_page *page, pdf_annot *annot, void *ud) {
    (void)pdf;
    (void)page;
    const char *path = ud;
    if (pdf_annot_type(fz, annot) != PDF_ANNOT_STAMP) fz_throw(fz, FZ_ERROR_ARGUMENT, "not a stamp");
    fz_image *image = fz_new_image_from_file(fz, path);
    fz_try(fz) {
        int xres = 96, yres = 96;
        fz_image_resolution(image, &xres, &yres);
        float iw = image->w * 72.0f / (xres > 0 ? xres : 96);
        float ih = image->h * 72.0f / (yres > 0 ? yres : 96);
        fz_rect r = pdf_annot_rect(fz, annot);
        float w = r.x1 - r.x0;
        if (iw > 0 && ih > 0) pdf_set_annot_rect(fz, annot, fz_make_rect(r.x0, r.y0, r.x1, r.y0 + w * ih / iw));
        pdf_set_annot_stamp_image(fz, annot, image);
        const char *name = strrchr(path, '/');
        pdf_set_annot_contents(fz, annot, name ? name + 1 : path);
        pdf_update_annot(fz, annot);
    } fz_always(fz) {
        fz_drop_image(fz, image);
    } fz_catch(fz) {
        fz_rethrow(fz);
    }
}

int tpz_doc_set_stamp_image(TpzContext *ctx, TpzDoc *doc, int page_num, int obj_num, const char *path, char *err_buf, size_t err_len) {
    if (obj_num <= 0 || !path) {
        write_err(err_buf, err_len, "invalid image arguments");
        return -1;
    }
    return run_pdf_page_op(ctx, doc, page_num, "Change Image", 0, obj_num, op_set_stamp_image, (void *)path, err_buf, err_len);
}

/* A note's icon, as wide as tall (pt), the size MuPDF draws it at */
#define NOTE_ICON_PT 20.0f

typedef struct NoteOp {
    float x, y;
    const float *rgb;
    const char *text;
    int out_obj_num;
} NoteOp;

static void op_add_note(fz_context *fz, pdf_document *pdf, pdf_page *page, pdf_annot *target, void *ud) {
    (void)pdf;
    (void)target;
    NoteOp *op = ud;
    pdf_annot *annot = NULL;
    fz_var(annot);
    fz_try(fz) {
        fz_rect bounds = fz_bound_page(fz, (fz_page *)page);
        float x = fz_max(bounds.x0, fz_min(op->x, bounds.x1 - NOTE_ICON_PT));
        float y = fz_max(bounds.y0, fz_min(op->y, bounds.y1 - NOTE_ICON_PT));
        annot = create_annot(fz, page, PDF_ANNOT_TEXT);
        pdf_set_annot_icon_name(fz, annot, "Note");
        pdf_set_annot_rect(fz, annot, fz_make_rect(x, y, x + NOTE_ICON_PT, y + NOTE_ICON_PT));
        pdf_set_annot_color(fz, annot, 3, op->rgb);
        pdf_set_annot_contents(fz, annot, op->text);
        pdf_update_annot(fz, annot);
        op->out_obj_num = pdf_to_num(fz, pdf_annot_obj(fz, annot));
    } fz_always(fz) {
        pdf_drop_annot(fz, annot);
    } fz_catch(fz) {
        fz_rethrow(fz);
    }
}

int tpz_doc_add_note(
    TpzContext *ctx,
    TpzDoc *doc,
    int page_num,
    float x,
    float y,
    const float rgb[3],
    const char *text,
    int *out_obj_num,
    char *err_buf,
    size_t err_len
) {
    if (out_obj_num) *out_obj_num = 0;
    if (!rgb || !text) {
        write_err(err_buf, err_len, "invalid note arguments");
        return -1;
    }
    NoteOp op = { x, y, rgb, text, 0 };
    int status = run_pdf_page_op(ctx, doc, page_num, "Add Note", 0, 0, op_add_note, &op, err_buf, err_len);
    if (status == 0 && out_obj_num) *out_obj_num = op.out_obj_num;
    return status;
}

static void op_set_contents(fz_context *fz, pdf_document *pdf, pdf_page *page, pdf_annot *annot, void *ud) {
    (void)pdf;
    (void)page;
    pdf_set_annot_contents(fz, annot, ud);
    date_annot(fz, annot, 0);
    pdf_update_annot(fz, annot);
}

int tpz_doc_set_annot_contents(TpzContext *ctx, TpzDoc *doc, int page_num, int obj_num, const char *text, int merge, char *err_buf, size_t err_len) {
    if (obj_num <= 0 || !text) {
        write_err(err_buf, err_len, "invalid annotation text arguments");
        return -1;
    }
    return run_pdf_page_op(ctx, doc, page_num, "Edit Note", merge, obj_num, op_set_contents, (void *)text, err_buf, err_len);
}

typedef struct ReplyOp {
    const char *text;
    int out_obj_num;
} ReplyOp;

static void op_add_reply(fz_context *fz, pdf_document *pdf, pdf_page *page, pdf_annot *parent, void *ud) {
    (void)pdf;
    ReplyOp *op = ud;
    pdf_annot *annot = NULL;
    fz_var(annot);
    fz_try(fz) {
        /* Where what it answers starts, as Acrobat puts replies */
        fz_rect r = pdf_bound_annot(fz, parent);
        annot = create_annot(fz, page, PDF_ANNOT_TEXT);
        pdf_set_annot_icon_name(fz, annot, "Comment");
        pdf_set_annot_rect(fz, annot, fz_make_rect(r.x0, r.y0, r.x0 + NOTE_ICON_PT, r.y0 + NOTE_ICON_PT));
        pdf_dict_put(fz, pdf_annot_obj(fz, annot), PDF_NAME(IRT), pdf_annot_obj(fz, parent));
        pdf_set_annot_contents(fz, annot, op->text);
        pdf_update_annot(fz, annot);
        op->out_obj_num = pdf_to_num(fz, pdf_annot_obj(fz, annot));
    } fz_always(fz) {
        pdf_drop_annot(fz, annot);
    } fz_catch(fz) {
        fz_rethrow(fz);
    }
}

int tpz_doc_add_reply(
    TpzContext *ctx,
    TpzDoc *doc,
    int page_num,
    int parent_obj,
    const char *text,
    int merge,
    int *out_obj_num,
    char *err_buf,
    size_t err_len
) {
    if (out_obj_num) *out_obj_num = 0;
    if (parent_obj <= 0 || !text) {
        write_err(err_buf, err_len, "invalid reply arguments");
        return -1;
    }
    ReplyOp op = { text, 0 };
    int status = run_pdf_page_op(ctx, doc, page_num, "Reply", merge, parent_obj, op_add_reply, &op, err_buf, err_len);
    if (status == 0 && out_obj_num) *out_obj_num = op.out_obj_num;
    return status;
}

typedef struct ShapeOp {
    TpzShape shape;
    fz_point a, b;
    const float *rgb;
    float width;
    int out_obj_num;
} ShapeOp;

static void op_add_shape(fz_context *fz, pdf_document *pdf, pdf_page *page, pdf_annot *target, void *ud) {
    (void)pdf;
    (void)target;
    ShapeOp *op = ud;
    pdf_annot *annot = NULL;
    fz_var(annot);
    fz_try(fz) {
        if (op->shape == TPZ_SHAPE_ARROW) {
            annot = create_annot(fz, page, PDF_ANNOT_LINE);
            pdf_set_annot_line(fz, annot, op->a, op->b);
            pdf_set_annot_line_ending_styles(fz, annot, PDF_ANNOT_LE_NONE, PDF_ANNOT_LE_OPEN_ARROW);
        } else {
            annot = create_annot(fz, page, op->shape == TPZ_SHAPE_ELLIPSE ? PDF_ANNOT_CIRCLE : PDF_ANNOT_SQUARE);
            pdf_set_annot_rect(fz, annot, fz_make_rect(
                fz_min(op->a.x, op->b.x), fz_min(op->a.y, op->b.y),
                fz_max(op->a.x, op->b.x), fz_max(op->a.y, op->b.y)));
        }
        pdf_set_annot_border_width(fz, annot, op->width);
        pdf_set_annot_color(fz, annot, 3, op->rgb);
        pdf_update_annot(fz, annot);
        op->out_obj_num = pdf_to_num(fz, pdf_annot_obj(fz, annot));
    } fz_always(fz) {
        pdf_drop_annot(fz, annot);
    } fz_catch(fz) {
        fz_rethrow(fz);
    }
}

int tpz_doc_add_shape(
    TpzContext *ctx,
    TpzDoc *doc,
    int page_num,
    TpzShape shape,
    TpzPoint a,
    TpzPoint b,
    const float rgb[3],
    float width,
    int *out_obj_num,
    char *err_buf,
    size_t err_len
) {
    if (out_obj_num) *out_obj_num = 0;
    if (!rgb || width <= 0) {
        write_err(err_buf, err_len, "invalid shape arguments");
        return -1;
    }
    ShapeOp op = { shape, fz_make_point(a.x, a.y), fz_make_point(b.x, b.y), rgb, width, 0 };
    int status = run_pdf_page_op(ctx, doc, page_num, "Add Shape", 0, 0, op_add_shape, &op, err_buf, err_len);
    if (status == 0 && out_obj_num) *out_obj_num = op.out_obj_num;
    return status;
}

typedef struct PolygonOp {
    const fz_point *points;
    int n;
    const float *rgb;
    float width;
    int out_obj_num;
} PolygonOp;

static void op_add_polygon(fz_context *fz, pdf_document *pdf, pdf_page *page, pdf_annot *target, void *ud) {
    (void)pdf;
    (void)target;
    PolygonOp *op = ud;
    pdf_annot *annot = NULL;
    fz_var(annot);
    fz_try(fz) {
        annot = create_annot(fz, page, PDF_ANNOT_POLYGON);
        pdf_set_annot_vertices(fz, annot, op->n, op->points);
        pdf_set_annot_border_width(fz, annot, op->width);
        pdf_set_annot_color(fz, annot, 3, op->rgb);
        pdf_update_annot(fz, annot);
        op->out_obj_num = pdf_to_num(fz, pdf_annot_obj(fz, annot));
    } fz_always(fz) {
        pdf_drop_annot(fz, annot);
    } fz_catch(fz) {
        fz_rethrow(fz);
    }
}

int tpz_doc_add_polygon(
    TpzContext *ctx,
    TpzDoc *doc,
    int page_num,
    const TpzPoint *points,
    int n,
    const float rgb[3],
    float width,
    int *out_obj_num,
    char *err_buf,
    size_t err_len
) {
    if (out_obj_num) *out_obj_num = 0;
    if (!points || n < 3 || !rgb || width <= 0) {
        write_err(err_buf, err_len, "invalid polygon arguments");
        return -1;
    }
    PolygonOp op = { (const fz_point *)points, n, rgb, width, 0 };
    int status = run_pdf_page_op(ctx, doc, page_num, "Add Shape", 0, 0, op_add_polygon, &op, err_buf, err_len);
    if (status == 0 && out_obj_num) *out_obj_num = op.out_obj_num;
    return status;
}

typedef struct CaretOp {
    TpzRect rect;
    const float *rgb;
    int out_obj_num;
} CaretOp;

static void op_add_caret(fz_context *fz, pdf_document *pdf, pdf_page *page, pdf_annot *target, void *ud) {
    (void)pdf;
    (void)target;
    CaretOp *op = ud;
    pdf_annot *annot = NULL;
    fz_var(annot);
    fz_try(fz) {
        annot = create_annot(fz, page, PDF_ANNOT_CARET);
        pdf_set_annot_rect(fz, annot, rect_from_c(op->rect));
        pdf_set_annot_color(fz, annot, 3, op->rgb);
        pdf_update_annot(fz, annot);
        op->out_obj_num = pdf_to_num(fz, pdf_annot_obj(fz, annot));
    } fz_always(fz) {
        pdf_drop_annot(fz, annot);
    } fz_catch(fz) {
        fz_rethrow(fz);
    }
}

int tpz_doc_add_caret(
    TpzContext *ctx,
    TpzDoc *doc,
    int page_num,
    TpzRect rect,
    const float rgb[3],
    int *out_obj_num,
    char *err_buf,
    size_t err_len
) {
    if (out_obj_num) *out_obj_num = 0;
    if (!rgb) {
        write_err(err_buf, err_len, "invalid caret arguments");
        return -1;
    }
    CaretOp op = { rect, rgb, 0 };
    int status = run_pdf_page_op(ctx, doc, page_num, "Mark Insertion", 0, 0, op_add_caret, &op, err_buf, err_len);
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
        annot = create_annot(fz, page, PDF_ANNOT_FREE_TEXT);
        pdf_set_annot_intent(fz, annot, PDF_ANNOT_IT_FREETEXT_TYPEWRITER);
        pdf_set_annot_rect(fz, annot, rect_from_c(op->rect));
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

typedef struct ReplaceTextOp {
    TpzRect remove;
    FreeTextOp text;
} ReplaceTextOp;

static void op_replace_text(fz_context *fz, pdf_document *pdf, pdf_page *page, pdf_annot *target, void *ud) {
    ReplaceTextOp *op = (ReplaceTextOp *)ud;
    /* Only the text goes: what is drawn under it, such as a background, stays */
    pdf_redact_options opts = {
        .black_boxes = 0,
        .image_method = PDF_REDACT_IMAGE_NONE,
        .line_art = PDF_REDACT_LINE_ART_NONE,
        .text = PDF_REDACT_TEXT_REMOVE,
    };
    pdf_annot *mark = pdf_create_annot(fz, page, PDF_ANNOT_REDACT);
    fz_try(fz) {
        pdf_set_annot_rect(fz, mark, rect_from_c(op->remove));
        pdf_apply_redaction(fz, mark, &opts);
    } fz_always(fz) {
        pdf_drop_annot(fz, mark);
    } fz_catch(fz) {
        fz_rethrow(fz);
    }
    if (op->text.text && op->text.text[0]) op_add_freetext(fz, pdf, page, target, &op->text);
}

int tpz_doc_replace_text(
    TpzContext *ctx,
    TpzDoc *doc,
    int page_num,
    TpzRect remove,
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
    if (!text || !font_name || !rgb) {
        write_err(err_buf, err_len, "invalid replace text arguments");
        return -1;
    }
    ReplaceTextOp op = { remove, { rect, text, font_name, font_size, rgb, 0 } };
    int status = run_pdf_page_op(ctx, doc, page_num, "Edit Text", 0, 0, op_replace_text, &op, err_buf, err_len);
    if (status == 0 && out_obj_num) *out_obj_num = op.text.out_obj_num;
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
    pdf_set_annot_rect(fz, annot, rect_from_c(op->rect));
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
        annot = create_annot(fz, page, PDF_ANNOT_INK);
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
 * any other annotation gets the bounds of its transformed rectangle, and its quad points
 * (a highlight's, a redaction mark's) are transformed too. */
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
    } else if (pdf_annot_type(fz, annot) == PDF_ANNOT_SQUARE && (op->m.b != 0 || op->m.c != 0)) {
        /* Turned, a rectangle's box would no longer be upright: it becomes the polygon
         * of its corners, where its line runs, keeping what it is (its replies...) */
        fz_rect r = pdf_annot_rect(fz, annot);
        float inset = pdf_annot_border_width(fz, annot) / 2.0f;
        fz_point v[4] = {
            { r.x0 + inset, r.y0 + inset }, { r.x1 - inset, r.y0 + inset },
            { r.x1 - inset, r.y1 - inset }, { r.x0 + inset, r.y1 - inset },
        };
        for (int i = 0; i < 4; i++) v[i] = fz_transform_point(v[i], op->m);
        pdf_obj *obj = pdf_annot_obj(fz, annot);
        pdf_dict_put(fz, obj, PDF_NAME(Subtype), PDF_NAME(Polygon));
        pdf_dict_del(fz, obj, PDF_NAME(RD));
        pdf_set_annot_vertices(fz, annot, 4, v);
    } else if (pdf_annot_has_vertices(fz, annot) && pdf_annot_vertex_count(fz, annot) > 0) {
        int n = pdf_annot_vertex_count(fz, annot);
        fz_point *v = fz_malloc_array(fz, n, fz_point);
        fz_try(fz) {
            for (int i = 0; i < n; i++) v[i] = fz_transform_point(pdf_annot_vertex(fz, annot, i), op->m);
            pdf_set_annot_vertices(fz, annot, n, v);
        } fz_always(fz) {
            fz_free(fz, v);
        } fz_catch(fz) {
            fz_rethrow(fz);
        }
    } else if (pdf_annot_type(fz, annot) == PDF_ANNOT_LINE) {
        fz_point a, b;
        pdf_annot_line(fz, annot, &a, &b);
        pdf_set_annot_line(fz, annot, fz_transform_point(a, op->m), fz_transform_point(b, op->m));
    } else if (pdf_annot_has_quad_points(fz, annot) && pdf_annot_quad_point_count(fz, annot) > 0) {
        int n = pdf_annot_quad_point_count(fz, annot);
        fz_quad *quads = fz_malloc_array(fz, n, fz_quad);
        fz_try(fz) {
            for (int i = 0; i < n; i++) quads[i] = fz_transform_quad(pdf_annot_quad_point(fz, annot, i), op->m);
            pdf_set_annot_quad_points(fz, annot, n, quads);
        } fz_always(fz) {
            fz_free(fz, quads);
        } fz_catch(fz) {
            fz_rethrow(fz);
        }
    } else {
        pdf_set_annot_rect(fz, annot, fz_transform_rect(pdf_annot_rect(fz, annot), op->m));
    }
    enum pdf_annot_type type = pdf_annot_type(fz, annot);
    if (op->border_scale != 1.0f && type != PDF_ANNOT_INK && is_stroked(type)) {
        pdf_set_annot_border_width(fz, annot, pdf_annot_border_width(fz, annot) * op->border_scale);
    }
    pdf_update_annot(fz, annot);
}

/* ---- Moving annotations between pages, and copying them through the clipboard ---- */

/* Entries a copy of an annotation leaves behind: those tying it to its page, its popup,
 * the annotation it replies to and its name, and the type, which it is made with */
static int copy_skips(fz_context *fz, pdf_obj *key) {
    return pdf_name_eq(fz, key, PDF_NAME(P)) || pdf_name_eq(fz, key, PDF_NAME(Popup)) ||
           pdf_name_eq(fz, key, PDF_NAME(IRT)) || pdf_name_eq(fz, key, PDF_NAME(NM)) ||
           pdf_name_eq(fz, key, PDF_NAME(Parent)) || pdf_name_eq(fz, key, PDF_NAME(Type)) ||
           pdf_name_eq(fz, key, PDF_NAME(Subtype));
}

/* A copy of annotation `src` on `page`. With `map`, from another document, grafting what
 * it refers to, such as its appearance; else from the same one, sharing it. */
static pdf_annot *copy_annot(fz_context *fz, pdf_obj *src, pdf_page *page, pdf_graft_map *map) {
    enum pdf_annot_type type = pdf_annot_type_from_string(fz, pdf_dict_get_name(fz, src, PDF_NAME(Subtype)));
    pdf_annot *annot = pdf_create_annot_raw(fz, page, type);
    fz_try(fz) {
        pdf_obj *dst = pdf_annot_obj(fz, annot);
        for (int i = 0, n = pdf_dict_len(fz, src); i < n; i++) {
            pdf_obj *key = pdf_dict_get_key(fz, src, i);
            if (copy_skips(fz, key)) continue;
            pdf_obj *val = pdf_dict_get_val(fz, src, i);
            pdf_dict_put_drop(fz, dst, key, map ? pdf_graft_mapped_object(fz, map, val) : pdf_deep_copy_obj(fz, val));
        }
    } fz_catch(fz) {
        pdf_drop_annot(fz, annot);
        fz_rethrow(fz);
    }
    return annot;
}

typedef struct MoveAnnotArgs {
    int src_page;
    int obj_num;
    int dst_page;
    fz_matrix m;
    int out_obj_num;
} MoveAnnotArgs;

static void op_move_annot(fz_context *fz, pdf_document *pdf, void *ud) {
    MoveAnnotArgs *a = ud;
    pdf_page *src = NULL, *dst = NULL;
    pdf_annot *copy = NULL;
    fz_var(src);
    fz_var(dst);
    fz_var(copy);
    fz_try(fz) {
        src = pdf_load_page(fz, pdf, a->src_page);
        pdf_annot *annot = find_annot_by_obj_num(fz, src, a->obj_num);
        if (!annot) fz_throw(fz, FZ_ERROR_ARGUMENT, "annotation not found");
        dst = pdf_load_page(fz, pdf, a->dst_page);
        copy = copy_annot(fz, pdf_annot_obj(fz, annot), dst, NULL);
        TransformOp t = { a->m, 1.0f };
        op_transform_annot(fz, pdf, dst, copy, &t);
        a->out_obj_num = pdf_to_num(fz, pdf_annot_obj(fz, copy));
        pdf_delete_annot(fz, src, annot);
        pdf_update_page(fz, src);
        pdf_update_page(fz, dst);
    } fz_always(fz) {
        pdf_drop_annot(fz, copy);
        pdf_drop_page(fz, dst);
        pdf_drop_page(fz, src);
    } fz_catch(fz) {
        fz_rethrow(fz);
    }
}

static void do_move_annot(fz_context *fz, TpzDoc *doc, void *args) {
    pdf_op(fz, doc, "Move Annotation", 0, op_move_annot, args);
}

int tpz_doc_move_annot(
    TpzContext *ctx,
    TpzDoc *doc,
    int src_page,
    int obj_num,
    int dst_page,
    const float matrix[6],
    int *out_obj_num,
    char *err_buf,
    size_t err_len
) {
    MoveAnnotArgs a = {
        src_page, obj_num, dst_page,
        fz_make_matrix(matrix[0], matrix[1], matrix[2], matrix[3], matrix[4], matrix[5]), 0,
    };
    int status = run(ctx, doc, do_move_annot, &a, err_buf, err_len);
    if (out_obj_num) *out_obj_num = status == 0 ? a.out_obj_num : 0;
    return status;
}

typedef struct CopyAnnotArgs {
    int page;
    int obj_num;
    Emitter out;
} CopyAnnotArgs;

static void do_copy_annot(fz_context *fz, TpzDoc *doc, void *args) {
    const CopyAnnotArgs *a = args;
    pdf_document *pdf = need_pdf(fz, doc);
    pdf_page *page = NULL, *clip_page = NULL;
    pdf_document *clip = NULL;
    pdf_graft_map *map = NULL;
    pdf_obj *page_obj = NULL;
    pdf_annot *copy = NULL;
    fz_buffer *buf = NULL;
    fz_output *out = NULL;
    fz_var(page);
    fz_var(clip_page);
    fz_var(clip);
    fz_var(map);
    fz_var(page_obj);
    fz_var(copy);
    fz_var(buf);
    fz_var(out);
    fz_try(fz) {
        page = pdf_load_page(fz, pdf, a->page);
        pdf_annot *annot = find_annot_by_obj_num(fz, page, a->obj_num);
        if (!annot) fz_throw(fz, FZ_ERROR_ARGUMENT, "annotation not found");
        /* A one-page PDF holding a copy of the annotation, on a page like its own */
        clip = pdf_create_document(fz);
        page_obj = pdf_add_page(fz, clip, pdf_bound_page(fz, page, FZ_MEDIA_BOX), 0, NULL, NULL);
        pdf_insert_page(fz, clip, -1, page_obj);
        clip_page = pdf_load_page(fz, clip, 0);
        map = pdf_new_graft_map(fz, clip);
        copy = copy_annot(fz, pdf_annot_obj(fz, annot), clip_page, map);
        buf = fz_new_buffer(fz, 4096);
        out = fz_new_output_with_buffer(fz, buf);
        pdf_write_options opts = pdf_default_write_options;
        opts.do_compress = 1;
        pdf_write_document(fz, clip, out, &opts);
        fz_close_output(fz, out);
        TpzBytes bytes = { buf->data, buf->len, 0 };
        emit(fz, &a->out, &bytes);
    } fz_always(fz) {
        fz_drop_output(fz, out);
        fz_drop_buffer(fz, buf);
        pdf_drop_annot(fz, copy);
        pdf_drop_graft_map(fz, map);
        pdf_drop_page(fz, clip_page);
        pdf_drop_obj(fz, page_obj);
        pdf_drop_document(fz, clip);
        pdf_drop_page(fz, page);
    } fz_catch(fz) {
        fz_rethrow(fz);
    }
}

int tpz_doc_copy_annot(TpzContext *ctx, TpzDoc *doc, int page_num, int obj_num, TpzEmit emit_bytes, void *user) {
    CopyAnnotArgs a = { page_num, obj_num, { emit_bytes, user } };
    return run(ctx, doc, do_copy_annot, &a, NULL, 0);
}

typedef struct PasteOp {
    const unsigned char *data;
    size_t len;
    const float *at;
    int out_obj_num;
} PasteOp;

static void op_paste_annot(fz_context *fz, pdf_document *pdf, pdf_page *page, pdf_annot *target, void *ud) {
    (void)target;
    PasteOp *op = ud;
    fz_stream *stm = NULL;
    pdf_document *clip = NULL;
    pdf_page *clip_page = NULL;
    pdf_graft_map *map = NULL;
    pdf_annot *copy = NULL;
    fz_var(stm);
    fz_var(clip);
    fz_var(clip_page);
    fz_var(map);
    fz_var(copy);
    fz_try(fz) {
        stm = fz_open_memory(fz, op->data, op->len);
        clip = pdf_open_document_with_stream(fz, stm);
        clip_page = pdf_load_page(fz, clip, 0);
        pdf_annot *annot = pdf_first_annot(fz, clip_page);
        if (!annot) fz_throw(fz, FZ_ERROR_FORMAT, "no annotation to paste");
        map = pdf_new_graft_map(fz, pdf);
        copy = copy_annot(fz, pdf_annot_obj(fz, annot), page, map);
        /* Its top-left corner at the point given, else where it was, and on the page */
        fz_rect r = pdf_bound_annot(fz, copy);
        fz_rect bounds = pdf_bound_page(fz, page, FZ_CROP_BOX);
        float dx = op->at ? op->at[0] - r.x0 : 0.0f;
        float dy = op->at ? op->at[1] - r.y0 : 0.0f;
        if (r.x1 + dx > bounds.x1) dx = bounds.x1 - r.x1;
        if (r.y1 + dy > bounds.y1) dy = bounds.y1 - r.y1;
        if (r.x0 + dx < bounds.x0) dx = bounds.x0 - r.x0;
        if (r.y0 + dy < bounds.y0) dy = bounds.y0 - r.y0;
        TransformOp t = { fz_translate(dx, dy), 1.0f };
        op_transform_annot(fz, pdf, page, copy, &t);
        op->out_obj_num = pdf_to_num(fz, pdf_annot_obj(fz, copy));
        pdf_update_page(fz, page);
    } fz_always(fz) {
        pdf_drop_annot(fz, copy);
        pdf_drop_graft_map(fz, map);
        pdf_drop_page(fz, clip_page);
        pdf_drop_document(fz, clip);
        fz_drop_stream(fz, stm);
    } fz_catch(fz) {
        fz_rethrow(fz);
    }
}

int tpz_doc_paste_annot(
    TpzContext *ctx,
    TpzDoc *doc,
    int page_num,
    const unsigned char *data,
    size_t len,
    const float *at,
    int *out_obj_num,
    char *err_buf,
    size_t err_len
) {
    if (out_obj_num) *out_obj_num = 0;
    if (!data || len == 0) {
        write_err(err_buf, err_len, "nothing to paste");
        return -1;
    }
    PasteOp op = { data, len, at, 0 };
    int status = run_pdf_page_op(ctx, doc, page_num, "Paste Annotation", 0, 0, op_paste_annot, &op, err_buf, err_len);
    if (status == 0 && out_obj_num) *out_obj_num = op.out_obj_num;
    return status;
}

int tpz_doc_transform_annot(
    TpzContext *ctx,
    TpzDoc *doc,
    int page_num,
    int obj_num,
    const float matrix[6],
    float border_scale,
    int merge,
    char *err_buf,
    size_t err_len
) {
    if (obj_num <= 0 || !(border_scale > 0.0f)) {
        write_err(err_buf, err_len, "invalid transform arguments");
        return -1;
    }
    TransformOp op = { fz_make_matrix(matrix[0], matrix[1], matrix[2], matrix[3], matrix[4], matrix[5]), border_scale };
    return run_pdf_page_op(ctx, doc, page_num, "Transform Annotation", merge, obj_num, op_transform_annot, &op, err_buf, err_len);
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
    if (op->border_width > 0.0f && is_stroked(pdf_annot_type(fz, annot))) {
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

typedef struct RemarkOp {
    enum pdf_annot_type type;
    const float *rgb;
    float opacity;
    int out_obj_num;
} RemarkOp;

/* Recolour text markup `target`, or put markup of another type over the same text in
 * its place */
static void op_remark(fz_context *fz, pdf_document *pdf, pdf_page *page, pdf_annot *target, void *ud) {
    (void)pdf;
    RemarkOp *op = ud;
    if (pdf_annot_type(fz, target) == op->type) {
        pdf_set_annot_color(fz, target, 3, op->rgb);
        pdf_set_annot_opacity(fz, target, op->opacity);
        pdf_update_annot(fz, target);
        op->out_obj_num = pdf_to_num(fz, pdf_annot_obj(fz, target));
        return;
    }
    int n = pdf_annot_quad_point_count(fz, target);
    if (n <= 0) fz_throw(fz, FZ_ERROR_ARGUMENT, "not text markup");
    fz_quad *quads = fz_malloc_array(fz, n, fz_quad);
    pdf_annot *annot = NULL;
    fz_var(annot);
    fz_try(fz) {
        for (int i = 0; i < n; i++) quads[i] = pdf_annot_quad_point(fz, target, i);
        annot = create_annot(fz, page, op->type);
        pdf_set_annot_quad_points(fz, annot, n, quads);
        pdf_set_annot_color(fz, annot, 3, op->rgb);
        pdf_set_annot_opacity(fz, annot, op->opacity);
        pdf_update_annot(fz, annot);
        op->out_obj_num = pdf_to_num(fz, pdf_annot_obj(fz, annot));
        pdf_delete_annot(fz, page, target);
        pdf_update_page(fz, page);
    } fz_always(fz) {
        pdf_drop_annot(fz, annot);
        fz_free(fz, quads);
    } fz_catch(fz) {
        fz_rethrow(fz);
    }
}

int tpz_doc_remark(
    TpzContext *ctx,
    TpzDoc *doc,
    int page_num,
    int obj_num,
    TpzAnnotType type,
    const float rgb[3],
    float opacity,
    int merge,
    int *out_obj_num,
    char *err_buf,
    size_t err_len
) {
    if (out_obj_num) *out_obj_num = 0;
    enum pdf_annot_type pdf_type;
    switch (type) {
        case TPZ_ANNOT_HIGHLIGHT: pdf_type = PDF_ANNOT_HIGHLIGHT; break;
        case TPZ_ANNOT_UNDERLINE: pdf_type = PDF_ANNOT_UNDERLINE; break;
        case TPZ_ANNOT_STRIKE_OUT: pdf_type = PDF_ANNOT_STRIKE_OUT; break;
        case TPZ_ANNOT_SQUIGGLY: pdf_type = PDF_ANNOT_SQUIGGLY; break;
        default:
            write_err(err_buf, err_len, "not a text markup type");
            return -1;
    }
    if (obj_num <= 0 || !rgb) {
        write_err(err_buf, err_len, "invalid markup arguments");
        return -1;
    }
    RemarkOp op = { pdf_type, rgb, opacity, 0 };
    int status = run_pdf_page_op(ctx, doc, page_num, "Change Markup", merge, obj_num, op_remark, &op, err_buf, err_len);
    if (status == 0 && out_obj_num) *out_obj_num = op.out_obj_num;
    return status;
}

/* Whether `num` is among the first `n` of `nums` */
static int has_num(const int *nums, int n, int num) {
    for (int i = 0; i < n; i++) if (nums[i] == num) return 1;
    return 0;
}

static void op_delete_annot(fz_context *fz, pdf_document *pdf, pdf_page *page, pdf_annot *annot, void *ud) {
    (void)pdf;
    (void)ud;
    /* Its replies go with it, and theirs */
    enum { MAX_GONE = 512 };
    int gone[MAX_GONE];
    int n = 0;
    gone[n++] = pdf_to_num(fz, pdf_annot_obj(fz, annot));
    pdf_delete_annot(fz, page, annot);
    int found = 1;
    while (found && n < MAX_GONE) {
        found = 0;
        for (pdf_annot *a = pdf_first_annot(fz, page); a != NULL; a = pdf_next_annot(fz, a)) {
            if (!has_num(gone, n, reply_parent(fz, a))) continue;
            gone[n++] = pdf_to_num(fz, pdf_annot_obj(fz, a));
            pdf_delete_annot(fz, page, a);
            found = 1;
            break;
        }
    }
    pdf_update_page(fz, page);
}

int tpz_doc_delete_annot(TpzContext *ctx, TpzDoc *doc, int page_num, int obj_num, int merge, char *err_buf, size_t err_len) {
    if (obj_num <= 0) {
        write_err(err_buf, err_len, "invalid delete arguments");
        return -1;
    }
    return run_pdf_page_op(ctx, doc, page_num, "Delete Annotation", merge, obj_num, op_delete_annot, NULL, err_buf, err_len);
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

/* ---- Pages ---- */

static void do_recount_pages(fz_context *fz, TpzDoc *doc, void *args) {
    (void)args;
    doc->page_count = fz_count_pages(fz, doc->doc);
}

int tpz_doc_recount_pages(TpzContext *ctx, TpzDoc *doc) {
    run(ctx, doc, do_recount_pages, NULL, NULL, 0);
    return doc->page_count;
}

typedef struct PageTreeOp {
    const char *name;
    PdfOpFn fn;
    void *ud;
} PageTreeOp;

/* The annotation edited in place is shown again first, as its page may go */
static void do_page_tree_op(fz_context *fz, TpzDoc *doc, void *args) {
    const PageTreeOp *op = args;
    unhide_annot_locked(fz, doc);
    pdf_op(fz, doc, op->name, 0, op->fn, op->ud);
}

static int run_page_tree_op(TpzContext *ctx, TpzDoc *doc, const char *name, PdfOpFn fn, void *ud, char *err_buf, size_t err_len) {
    PageTreeOp op = { name, fn, ud };
    return run(ctx, doc, do_page_tree_op, &op, err_buf, err_len);
}

typedef struct PagesArgs {
    const int *pages;
    int count;
    int degrees;
    const char *path;
} PagesArgs;

static void op_rearrange_pages(fz_context *fz, pdf_document *pdf, void *ud) {
    const PagesArgs *a = ud;
    pdf_rearrange_pages(fz, pdf, a->count, a->pages, PDF_CLEAN_STRUCTURE_KEEP);
}

int tpz_doc_rearrange_pages(TpzContext *ctx, TpzDoc *doc, const int *order, int count, char *err_buf, size_t err_len) {
    PagesArgs a = { order, count, 0, NULL };
    return run_page_tree_op(ctx, doc, "Rearrange Pages", op_rearrange_pages, &a, err_buf, err_len);
}

static void op_rotate_pages(fz_context *fz, pdf_document *pdf, void *ud) {
    const PagesArgs *a = ud;
    for (int i = 0; i < a->count; i++) {
        pdf_obj *page = pdf_lookup_page_obj(fz, pdf, a->pages[i]);
        /* Set on the page itself, as one it inherits may be shared by others */
        int rotate = pdf_to_int(fz, pdf_dict_get_inheritable(fz, page, PDF_NAME(Rotate)));
        pdf_dict_put_int(fz, page, PDF_NAME(Rotate), (((rotate + a->degrees) % 360) + 360) % 360);
    }
}

int tpz_doc_rotate_pages(TpzContext *ctx, TpzDoc *doc, const int *pages, int count, int degrees, char *err_buf, size_t err_len) {
    PagesArgs a = { pages, count, degrees, NULL };
    return run_page_tree_op(ctx, doc, "Rotate Pages", op_rotate_pages, &a, err_buf, err_len);
}

typedef struct InsertArgs {
    int at;
    float width;
    float height;
    const char *const *paths;
    int count;
} InsertArgs;

static void op_insert_blank_page(fz_context *fz, pdf_document *pdf, void *ud) {
    const InsertArgs *a = ud;
    pdf_obj *page = pdf_add_page(fz, pdf, fz_make_rect(0, 0, a->width, a->height), 0, NULL, NULL);
    fz_try(fz) {
        pdf_insert_page(fz, pdf, a->at, page);
    } fz_always(fz) {
        pdf_drop_obj(fz, page);
    } fz_catch(fz) {
        fz_rethrow(fz);
    }
}

int tpz_doc_insert_blank_page(TpzContext *ctx, TpzDoc *doc, int at, float width_pt, float height_pt, char *err_buf, size_t err_len) {
    InsertArgs a = { at, width_pt, height_pt, NULL, 0 };
    return run_page_tree_op(ctx, doc, "Insert Page", op_insert_blank_page, &a, err_buf, err_len);
}

/* Insert the pages of the PDF at `path` before page `at`; returns how many */
static int insert_file(fz_context *fz, pdf_document *pdf, int at, const char *path) {
    pdf_document *src = NULL;
    pdf_graft_map *map = NULL;
    int n = 0;
    fz_var(src);
    fz_var(map);
    fz_try(fz) {
        src = pdf_open_document(fz, path);
        if (pdf_needs_password(fz, src)) fz_throw(fz, FZ_ERROR_ARGUMENT, "the document is password-protected");
        n = pdf_count_pages(fz, src);
        map = pdf_new_graft_map(fz, pdf);
        for (int i = 0; i < n; i++) pdf_graft_mapped_page(fz, map, at + i, src, i);
    } fz_always(fz) {
        pdf_drop_graft_map(fz, map);
        pdf_drop_document(fz, src);
    } fz_catch(fz) {
        fz_rethrow(fz);
    }
    return n;
}

static void op_insert_files(fz_context *fz, pdf_document *pdf, void *ud) {
    const InsertArgs *a = ud;
    int at = a->at;
    for (int i = 0; i < a->count; i++) at += insert_file(fz, pdf, at, a->paths[i]);
}

int tpz_doc_insert_files(TpzContext *ctx, TpzDoc *doc, int at, const char *const *paths, int count, char *err_buf, size_t err_len) {
    InsertArgs a = { at, 0, 0, paths, count };
    return run_page_tree_op(ctx, doc, "Insert Pages", op_insert_files, &a, err_buf, err_len);
}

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

int tpz_doc_extract_pages(TpzContext *ctx, TpzDoc *doc, const int *pages, int count, const char *dest_path, char *err_buf, size_t err_len) {
    PagesArgs a = { pages, count, 0, dest_path };
    return run(ctx, doc, do_extract_pages, &a, err_buf, err_len);
}

static void do_undo_state(fz_context *fz, TpzDoc *doc, void *args) {
    int *state = args;
    pdf_document *pdf = pdf_specifics(fz, doc->doc);
    if (pdf && pdf->journal) state[0] = pdf_undoredo_state(fz, pdf, &state[1]);
}

void tpz_doc_undo_state(TpzContext *ctx, TpzDoc *doc, int *out_current, int *out_steps) {
    int state[2] = { 0, 0 };
    if (run(ctx, doc, do_undo_state, state, NULL, 0) != 0) state[0] = state[1] = 0;
    *out_current = state[0];
    *out_steps = state[1];
}

static void do_undo(fz_context *fz, TpzDoc *doc, void *args) {
    (void)args;
    pdf_document *pdf = need_pdf(fz, doc);
    if (!pdf->journal || !pdf_can_undo(fz, pdf)) fz_throw(fz, FZ_ERROR_ARGUMENT, "nothing to undo");
    pdf_undo(fz, pdf);
}

static void do_redo(fz_context *fz, TpzDoc *doc, void *args) {
    (void)args;
    pdf_document *pdf = need_pdf(fz, doc);
    if (!pdf->journal || !pdf_can_redo(fz, pdf)) fz_throw(fz, FZ_ERROR_ARGUMENT, "nothing to redo");
    pdf_redo(fz, pdf);
}

int tpz_doc_undo(TpzContext *ctx, TpzDoc *doc, char *err_buf, size_t err_len) {
    return run(ctx, doc, do_undo, NULL, err_buf, err_len);
}

int tpz_doc_redo(TpzContext *ctx, TpzDoc *doc, char *err_buf, size_t err_len) {
    return run(ctx, doc, do_redo, NULL, err_buf, err_len);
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

int tpz_doc_save(TpzContext *ctx, TpzDoc *doc, const char *dest_path, int incremental, char *err_buf, size_t err_len) {
    SaveArgs a = { dest_path, incremental };
    return run(ctx, doc, do_save, &a, err_buf, err_len);
}
