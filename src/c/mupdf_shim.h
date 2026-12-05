/* The C between Zig and MuPDF. A MuPDF error longjmps to the innermost fz_try, which
 * must never lie past a Zig frame, so Zig makes each MuPDF call that may throw through a
 * wrapper here, under fz_try of its own: see TPZ_CALLS below. All the rest, what is called
 * when, loops, cleanup and results, is Zig's. */

#ifndef TPZ_MUPDF_SHIM_H
#define TPZ_MUPDF_SHIM_H

#include <stddef.h>
#include <stdint.h>

#include <mupdf/fitz.h>
#include <mupdf/pdf.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct TpzDoc TpzDoc;

/* A MuPDF context, with the locks it shares with its clones if it is the root one */
typedef struct TpzContext {
    fz_context *fz;
    struct TpzLocks *locks;
} TpzContext;

/* Receives each item a listing call finds. The item, and any string it points to, live
 * only for the call; nonzero stops the listing, which then fails. */
typedef int (*TpzEmit)(void *user, const void *item);

/* A call that fails leaves why for fz_caught_message on its context */

/* Root & worker context lifecycle */
TpzContext *tpz_context_new(size_t max_store_bytes);
TpzContext *tpz_context_clone(TpzContext *root);
void tpz_context_free(TpzContext *ctx);

typedef struct TpzDocInfo {
    int page_count;
    int is_pdf;
    /* Laid out by MuPDF (EPUB, MOBI, FB2…) */
    int is_reflowable;
    int needs_password;
} TpzDocInfo;

/* Open the document at `path`. Reflowable documents are laid out on A5 pages with text
 * `em` points high, 0 for MuPDF's default, styled by their own stylesheets when
 * `document_css`, and by `user_css` over them, when not NULL. */
TpzDoc *tpz_doc_open(
    TpzContext *ctx,
    const char *path,
    const char *password,
    float em,
    int document_css,
    const char *user_css,
    TpzDocInfo *out_info
);
void tpz_doc_close(TpzContext *ctx, TpzDoc *doc);
/* MuPDF metadata `key` ("format", "encryption", "info:Author"…) into `buf`; 1 if found */
int tpz_doc_metadata(TpzContext *ctx, TpzDoc *doc, const char *key, char *buf, size_t size);
/* Set MuPDF metadata `key` ("info:Author"…) to `value`; 0 on success */
int tpz_doc_set_metadata(TpzContext *ctx, TpzDoc *doc, const char *key, const char *value);
/* Emits every page's label (e.g. "iv"), as a const char, if the PDF has page labels;
 * 0 on success */
int tpz_doc_page_labels(TpzContext *ctx, TpzDoc *doc, TpzEmit emit, void *user);

typedef struct TpzSize {
    float width, height;
} TpzSize;
/* The bounds of the first `count` pages, as MuPDF reads them */
int tpz_doc_load_page_sizes(TpzContext *ctx, TpzDoc *doc, TpzSize *out, int count);

/* tpz_render flags */
enum {
    TPZ_RENDER_BGR = 1,         /* BGRA, Cairo's byte order on little-endian; else RGBA */
    TPZ_RENDER_TRANSPARENT = 2, /* Premultiplied over transparency; else over white */
};

/* Colours, as 0xRRGGBB, that fz_tint_pixmap maps black and white to */
typedef struct TpzTint {
    int black, white;
} TpzTint;

/* Draw `dl` through `ctm` into `samples`, the pixels of `area`, 4 bytes each and rows
 * 4 bytes per pixel of its width apart. With `dark`, an opaque render then has its luminance
 * inverted and is tinted by it. Thread-safe with a context of the thread's own. */
int tpz_render(TpzContext *ctx, fz_display_list *dl, const fz_matrix *ctm, fz_irect area, int flags, const TpzTint *dark, unsigned char *samples);

/* An entry of a PDF's layer list, as its optional content configuration shows it */
typedef struct TpzLayer {
    const char *text;
    int depth;      /* 0 = top level */
    int kind;       /* PDF_LAYER_UI_* */
    int shown;      /* Its layer is drawn */
    int locked;     /* It can't be turned on or off */
} TpzLayer;

/* Emits each TpzLayer of a PDF, none for other documents; 0 on success */
int tpz_doc_layers(TpzContext *ctx, TpzDoc *doc, TpzEmit emit, void *user);
/* Show layer entry `index` or hide it, as a click on it does (picking a radio hides the
 * others in its group). Only how the pages are drawn changes, not the PDF. */
int tpz_doc_toggle_layer(TpzContext *ctx, TpzDoc *doc, int index);


/* A link on a page: to a URI, or within the document */
typedef struct TpzLink {
    fz_rect rect;
    int target_page;    /* 0-based page index if internal, -1 otherwise */
    float target_y_pt;
    const char *uri;    /* Non-NULL for external links */
} TpzLink;

/* Emits each TpzLink of page `page_num`; 0 on success */
int tpz_doc_load_page_links(TpzContext *ctx, TpzDoc *doc, int page_num, TpzEmit emit, void *user);


/* A match: a rectangle per line it spans, and its first and last characters
 * (fz_stext_line, fz_stext_char), which live as long as the structured text */
typedef struct TpzSearchHit {
    const fz_rect *rects;
    int rect_count;
    const void *begin_line, *begin_ch, *end_line, *end_ch;
} TpzSearchHit;
/* Emits a TpzSearchHit for each match of `needle` under `options` (fz_search_options);
 * 0 on success */
int tpz_stext_search(TpzContext *ctx, fz_stext_page *st, const char *needle, int options, TpzEmit emit, void *user);
/* 1 if `needle` compiles under `options` (a regexp may not), else 0 */
int tpz_search_needle_valid(TpzContext *ctx, const char *needle, int options);

/* Structured text, recorded from a display list; it needs no document lock */
fz_stext_page *tpz_stext_new(TpzContext *ctx, fz_display_list *dl);
/* The UTF-8 text read from a to b, or of each line's characters in `area`; the caller
 * fz_frees it. NULL on error. */
char *tpz_stext_copy(TpzContext *ctx, fz_stext_page *st, fz_point a, fz_point b);
char *tpz_stext_copy_area(TpzContext *ctx, fz_stext_page *st, fz_rect area);
/* `image` as a PNG at its full resolution; NULL on error */
fz_buffer *tpz_image_png(TpzContext *ctx, fz_image *image);

/* ---- PDF Annotations, AcroForm Widgets & Saving ---- */



int tpz_doc_has_unsaved_changes(TpzContext *ctx, TpzDoc *doc);
int tpz_doc_can_save_incrementally(TpzContext *ctx, TpzDoc *doc);

/* What a font object says of itself */
typedef struct TpzFontFacts {
    const char *name;          /* Its BaseFont, else its Name, with any subset prefix */
    const char *subtype;       /* "Type1", "TrueType", "Type0", "Type3"… */
    const char *cid_subtype;   /* A Type0 font's descendant's: "CIDFontType0" or "CIDFontType2" */
    int font_file;             /* The FontFile its descriptor embeds: 1, 2 or 3; 0 for none */
    int open_type;             /* Its FontFile3 is OpenType */
    const char *encoding;      /* Its encoding's name, or its CMap's; "" if custom, NULL if built in */
    int cmap;                  /* `encoding` names an embedded CMap */
} TpzFontFacts;

/* Emits the TpzFontFacts of each font of every page, their form XObjects and annotation
 * appearances, in the order first met, each font object once; 0 on success */
int tpz_doc_list_fonts(TpzContext *ctx, TpzDoc *doc, TpzEmit emit, void *user);

/* Whether the PDF is linearized, for fast viewing over the web */
int tpz_doc_is_linearized(TpzContext *ctx, TpzDoc *doc);
/* Whether the PDF holds JavaScript: document scripts, an open action, or field and
 * annotation actions */
int tpz_doc_has_javascript(TpzContext *ctx, TpzDoc *doc);

/* ---- Undo steps ----
 * A change of a PDF is made between tpz_doc_begin_step and tpz_doc_end_step, or
 * tpz_doc_abandon_step when a call in it failed, with the document locked from before
 * the one to after the other: the changes between are made through the MuPDF calls
 * below, on its PDF. */

void tpz_doc_lock(TpzDoc *doc);
void tpz_doc_unlock(TpzDoc *doc);
/* The document's PDF, or NULL if it is not one */
pdf_document *tpz_doc_pdf(TpzContext *ctx, TpzDoc *doc);
/* The document itself, for the MuPDF calls below while it is locked */
fz_document *tpz_doc_fz(TpzDoc *doc);
/* Begin an undo step named `name`, or with `merge` go on with the last one; 0 on success */
int tpz_doc_begin_step(TpzContext *ctx, TpzDoc *doc, const char *name, int merge);
/* End the step begun, keeping its changes; 0 on success */
int tpz_doc_end_step(TpzContext *ctx, TpzDoc *doc);
/* End the step begun, undoing what it changed */
void tpz_doc_abandon_step(TpzContext *ctx, TpzDoc *doc);

/* Position in the undo history (0 = as opened) and the number of steps in it */
void tpz_doc_undo_state(TpzContext *ctx, TpzDoc *doc, int *out_current, int *out_steps);
/* Undo the last step, or with `redo` redo the next */
int tpz_doc_undo(TpzContext *ctx, TpzDoc *doc, int redo);

/* ---- Pages (PDF only) ---- */

/* Count the pages again, after a change to them or an undo or redo; -1 on error */
int tpz_doc_recount_pages(TpzContext *ctx, TpzDoc *doc);
/* Write a new PDF at `dest_path` holding copies of `pages`, in that order */
int tpz_doc_extract_pages(TpzContext *ctx, TpzDoc *doc, const int *pages, int count, const char *dest_path);

int tpz_doc_save(TpzContext *ctx, TpzDoc *doc, const char *dest_path, int incremental);

/* What tpz_rewrite_file changes in the PDF before writing it */
typedef struct TpzRewrite {
    const pdf_image_rewriter_options *images; /* Images rewritten so; NULL to keep them */
    int subset_fonts;
    int grayscale;      /* Every color turned gray, as `mutool recolor -c gray` */
    int bake_annots;    /* Annotations drawn into the pages' content, as `mutool bake` */
    int bake_widgets;   /* Form fields drawn into the pages' content */
    int redraw_widgets; /* Form fields' appearances drawn anew from their values */
} TpzRewrite;

/* Write a copy of the PDF at `src_path`, changed by `rw`, to `dest_path` with `write`;
 * `password` unlocks an encrypted one, and must be the owner's to change its encryption.
 * It works on its own copy: writing renumbers and merges the objects of the document
 * written, so an open one would be changed. */
int tpz_rewrite_file(TpzContext *ctx, const char *src_path, const char *password, const char *dest_path, const TpzRewrite *rw, const pdf_write_options *write);
/* 1 if the PDF at `path` is broken, as MuPDF finds it reading it, and was repaired to be
 * read: a rewrite then writes it whole; 0 if not; -1 on error */
int tpz_file_needs_repair(TpzContext *ctx, const char *path, const char *password);
/* 1 if the PDF at `path`, opened with `password`, withholds nothing from its reader: it
 * has no restrictions, or `password` is the owner's; 0 if it does; -1 on error. Only an
 * unrestricted PDF can have its password changed or removed. */
int tpz_file_unrestricted(TpzContext *ctx, const char *path, const char *password);

/* ---- Export ---- */

/* Pages written one at a time, with MuPDF's document writers, to another format */
typedef struct TpzExport TpzExport;

/* Start writing to `path` as `format` ("png", "text", "docx", "odt", "pdf"…) with the
 * writer's `options`. PNG images are a file for each page, a %d in `path` taking the
 * page's number, from 1, and `options` "resolution=N" */
TpzExport *tpz_export_begin(TpzContext *ctx, const char *path, const char *format, const char *options);
/* Write page `page` of `doc`, as it is shown, annotations and all */
int tpz_export_page(TpzContext *ctx, TpzDoc *doc, TpzExport *ex, int page);
/* Finish writing and free `ex`, which is freed even when finishing fails */
int tpz_export_end(TpzContext *ctx, TpzExport *ex);
/* Stop writing and free `ex`, leaving what was written as it is */
void tpz_export_abandon(TpzContext *ctx, TpzExport *ex);

/* ---- Text measurement ---- */

/* The width, in ems, of `len` bytes of UTF-8 `text` on one line, as MuPDF lays it out in
 * a FreeText's appearance in the standard font it names `font_name` ("Helv", "TiRo"…) */
float tpz_free_text_width(TpzContext *ctx, const char *font_name, const char *text, size_t len);

/* ---- MuPDF calls that may throw, made from Zig ----
 * tpz_<call>(fz, args..., [&result]) makes MuPDF's <call>(fz, args...) under fz_try:
 * 0 on success, with its result if it gives one; -1 if it threw, why left for
 * fz_caught_message. Zig makes them as mupdf.call(fz, .<call>, .{args...}), which gives
 * the result or error.MuPdf.
 *
 * To call another MuPDF function from Zig, add a line for it: DO for one giving nothing,
 * GET for one giving a result, its type first, the parameters as MuPDF declares them.
 * Write no logic in C, not even a sequence of calls: a C function wrapping more than one
 * call hides what Zig could check and clean up itself, with defer and errdefer. What
 * never throws (a struct's fields, pdf_to_num, pdf_annot_obj, the fz_*_rect and matrix
 * math…) Zig calls directly; anything that reads an object may resolve an indirect one,
 * and throw, so when unsure, wrap it. */

#define TPZ_ARGS(...) __VA_ARGS__
#define TPZ_CALLS(DO, GET) \
    DO(pdf_set_annot_rect, (fz_context *fz, pdf_annot *annot, fz_rect rect), (fz, annot, rect)) \
    DO(pdf_set_annot_author, (fz_context *fz, pdf_annot *annot, const char *author), (fz, annot, author)) \
    DO(pdf_set_annot_creation_date, (fz_context *fz, pdf_annot *annot, int64_t time), (fz, annot, time)) \
    DO(pdf_set_annot_modification_date, (fz_context *fz, pdf_annot *annot, int64_t time), (fz, annot, time)) \
    DO(pdf_set_annot_stamp_image, (fz_context *fz, pdf_annot *annot, fz_image *image), (fz, annot, image)) \
    DO(pdf_set_annot_contents, (fz_context *fz, pdf_annot *annot, const char *text), (fz, annot, text)) \
    DO(pdf_set_annot_quad_points, (fz_context *fz, pdf_annot *annot, int n, const fz_quad *quads), (fz, annot, n, quads)) \
    DO(pdf_set_annot_line, (fz_context *fz, pdf_annot *annot, fz_point a, fz_point b), (fz, annot, a, b)) \
    DO(pdf_set_annot_line_ending_styles, (fz_context *fz, pdf_annot *annot, enum pdf_line_ending start, enum pdf_line_ending end), (fz, annot, start, end)) \
    DO(pdf_set_annot_ink_list, (fz_context *fz, pdf_annot *annot, int n, const int *counts, const fz_point *points), (fz, annot, n, counts, points)) \
    DO(pdf_set_annot_vertices, (fz_context *fz, pdf_annot *annot, int n, const fz_point *points), (fz, annot, n, points)) \
    DO(pdf_set_annot_intent, (fz_context *fz, pdf_annot *annot, enum pdf_intent intent), (fz, annot, intent)) \
    DO(pdf_set_annot_border_width, (fz_context *fz, pdf_annot *annot, float width), (fz, annot, width)) \
    DO(pdf_set_annot_color, (fz_context *fz, pdf_annot *annot, int n, const float *color), (fz, annot, n, color)) \
    DO(pdf_set_annot_default_appearance, (fz_context *fz, pdf_annot *annot, const char *font, float size, int n, const float *color), (fz, annot, font, size, n, color)) \
    DO(pdf_set_annot_opacity, (fz_context *fz, pdf_annot *annot, float opacity), (fz, annot, opacity)) \
    DO(pdf_set_annot_icon_name, (fz_context *fz, pdf_annot *annot, const char *name), (fz, annot, name)) \
    DO(pdf_set_annot_appearance, (fz_context *fz, pdf_annot *annot, const char *appearance, const char *state, fz_matrix ctm, fz_rect bbox, pdf_obj *res, fz_buffer *contents), (fz, annot, appearance, state, ctm, bbox, res, contents)) \
    DO(pdf_set_annot_field_value, (fz_context *fz, pdf_document *doc, pdf_annot *annot, const char *text, int ignore_triggers), (fz, doc, annot, text, ignore_triggers)) \
    DO(pdf_annot_line, (fz_context *fz, pdf_annot *annot, fz_point *a, fz_point *b), (fz, annot, a, b)) \
    DO(pdf_update_annot, (fz_context *fz, pdf_annot *annot), (fz, annot)) \
    DO(pdf_toggle_widget, (fz_context *fz, pdf_annot *annot), (fz, annot)) \
    DO(pdf_apply_redaction, (fz_context *fz, pdf_annot *annot, pdf_redact_options *opts), (fz, annot, opts)) \
    DO(pdf_delete_annot, (fz_context *fz, pdf_page *page, pdf_annot *annot), (fz, page, annot)) \
    DO(pdf_update_page, (fz_context *fz, pdf_page *page), (fz, page)) \
    DO(pdf_page_transform, (fz_context *fz, pdf_page *page, fz_rect *box, fz_matrix *ctm), (fz, page, box, ctm)) \
    DO(pdf_page_obj_transform, (fz_context *fz, pdf_obj *page, fz_rect *box, fz_matrix *ctm), (fz, page, box, ctm)) \
    DO(pdf_dict_put, (fz_context *fz, pdf_obj *obj, pdf_obj *key, pdf_obj *val), (fz, obj, key, val)) \
    DO(pdf_dict_put_drop, (fz_context *fz, pdf_obj *obj, pdf_obj *key, pdf_obj *val), (fz, obj, key, val)) \
    DO(pdf_dict_del, (fz_context *fz, pdf_obj *obj, pdf_obj *key), (fz, obj, key)) \
    DO(pdf_dict_put_int, (fz_context *fz, pdf_obj *obj, pdf_obj *key, int64_t x), (fz, obj, key, x)) \
    DO(pdf_dict_put_real, (fz_context *fz, pdf_obj *obj, pdf_obj *key, double x), (fz, obj, key, x)) \
    DO(pdf_dict_put_rect, (fz_context *fz, pdf_obj *obj, pdf_obj *key, fz_rect x), (fz, obj, key, x)) \
    DO(pdf_dict_put_text_string, (fz_context *fz, pdf_obj *obj, pdf_obj *key, const char *x), (fz, obj, key, x)) \
    DO(pdf_array_push, (fz_context *fz, pdf_obj *array, pdf_obj *obj), (fz, array, obj)) \
    DO(pdf_array_push_real, (fz_context *fz, pdf_obj *array, double x), (fz, array, x)) \
    DO(pdf_rearrange_pages, (fz_context *fz, pdf_document *doc, int count, const int *pages, pdf_clean_options_structure structure), (fz, doc, count, pages, structure)) \
    DO(pdf_insert_page, (fz_context *fz, pdf_document *doc, int at, pdf_obj *page), (fz, doc, at, page)) \
    DO(pdf_graft_mapped_page, (fz_context *fz, pdf_graft_map *map, int to, pdf_document *src, int from), (fz, map, to, src, from)) \
    DO(pdf_write_document, (fz_context *fz, pdf_document *doc, fz_output *out, const pdf_write_options *opts), (fz, doc, out, opts)) \
    DO(fz_close_output, (fz_context *fz, fz_output *out), (fz, out)) \
    DO(fz_clear_pixmap_with_value, (fz_context *fz, fz_pixmap *pix, int value), (fz, pix, value)) \
    DO(fz_run_display_list, (fz_context *fz, fz_display_list *list, fz_device *dev, fz_matrix ctm, fz_rect scissor, fz_cookie *cookie), (fz, list, dev, ctm, scissor, cookie)) \
    DO(fz_close_device, (fz_context *fz, fz_device *dev), (fz, dev)) \
    DO(pdf_annot_color, (fz_context *fz, pdf_annot *annot, int *n, float *color), (fz, annot, n, color)) \
    DO(pdf_annot_default_appearance, (fz_context *fz, pdf_annot *annot, const char **font, float *size, int *n, float *color), (fz, annot, font, size, n, color)) \
    DO(fz_convert_color, (fz_context *fz, fz_colorspace *ss, const float *sv, fz_colorspace *ds, float *dv, fz_colorspace *is, fz_color_params params), (fz, ss, sv, ds, dv, is, params)) \
    DO(pdf_run_annot, (fz_context *fz, pdf_annot *annot, fz_device *dev, fz_matrix ctm, fz_cookie *cookie), (fz, annot, dev, ctm, cookie)) \
    DO(pdf_run_page_contents, (fz_context *fz, pdf_page *page, fz_device *dev, fz_matrix ctm, fz_cookie *cookie), (fz, page, dev, ctm, cookie)) \
    DO(fz_run_page, (fz_context *fz, fz_page *page, fz_device *dev, fz_matrix ctm, fz_cookie *cookie), (fz, page, dev, ctm, cookie)) \
    GET(pdf_obj *, pdf_resolve_indirect, (fz_context *fz, pdf_obj *ref), (fz, ref)) \
    GET(int, pdf_array_len, (fz_context *fz, pdf_obj *array), (fz, array)) \
    GET(pdf_obj *, pdf_array_get, (fz_context *fz, pdf_obj *array, int i), (fz, array, i)) \
    GET(const char *, pdf_to_name, (fz_context *fz, pdf_obj *obj), (fz, obj)) \
    GET(pdf_obj *, pdf_dict_getp, (fz_context *fz, pdf_obj *obj, const char *path), (fz, obj, path)) \
    GET(int, pdf_annot_has_author, (fz_context *fz, pdf_annot *annot), (fz, annot)) \
    GET(const char *, pdf_annot_author, (fz_context *fz, pdf_annot *annot), (fz, annot)) \
    GET(int64_t, pdf_annot_modification_date, (fz_context *fz, pdf_annot *annot), (fz, annot)) \
    GET(int64_t, pdf_annot_creation_date, (fz_context *fz, pdf_annot *annot), (fz, annot)) \
    GET(int, pdf_annot_has_default_appearance, (fz_context *fz, pdf_annot *annot), (fz, annot)) \
    GET(const char *, pdf_annot_contents, (fz_context *fz, pdf_annot *annot), (fz, annot)) \
    GET(enum pdf_widget_type, pdf_widget_type, (fz_context *fz, pdf_annot *widget), (fz, widget)) \
    GET(int, pdf_widget_is_readonly, (fz_context *fz, pdf_annot *widget), (fz, widget)) \
    GET(const char *, pdf_annot_field_value, (fz_context *fz, pdf_annot *widget), (fz, widget)) \
    GET(fz_display_list *, pdf_new_display_list_from_annot, (fz_context *fz, pdf_annot *annot), (fz, annot)) \
    GET(fz_page *, fz_load_page, (fz_context *fz, fz_document *doc, int number), (fz, doc, number)) \
    GET(fz_rect, fz_bound_page, (fz_context *fz, fz_page *page), (fz, page)) \
    GET(fz_display_list *, fz_new_display_list, (fz_context *fz, fz_rect mediabox), (fz, mediabox)) \
    GET(fz_device *, fz_new_list_device, (fz_context *fz, fz_display_list *list), (fz, list)) \
    GET(fz_stext_page *, fz_new_stext_page, (fz_context *fz, fz_rect mediabox), (fz, mediabox)) \
    GET(fz_device *, fz_new_stext_device, (fz_context *fz, fz_stext_page *page, const fz_stext_options *options), (fz, page, options)) \
    GET(fz_stext_page *, fz_new_stext_page_from_page, (fz_context *fz, fz_page *page, const fz_stext_options *options), (fz, page, options)) \
    GET(char *, fz_copy_rectangle, (fz_context *fz, fz_stext_page *page, fz_rect area, int crlf), (fz, page, area, crlf)) \
    GET(fz_outline_iterator *, fz_new_outline_iterator, (fz_context *fz, fz_document *doc), (fz, doc)) \
    GET(fz_outline_item *, fz_outline_iterator_item, (fz_context *fz, fz_outline_iterator *iter), (fz, iter)) \
    GET(int, fz_outline_iterator_next, (fz_context *fz, fz_outline_iterator *iter), (fz, iter)) \
    GET(int, fz_outline_iterator_down, (fz_context *fz, fz_outline_iterator *iter), (fz, iter)) \
    GET(int, fz_outline_iterator_up, (fz_context *fz, fz_outline_iterator *iter), (fz, iter)) \
    GET(fz_location, fz_resolve_link, (fz_context *fz, fz_document *doc, const char *uri, float *x, float *y), (fz, doc, uri, x, y)) \
    GET(int, fz_page_number_from_location, (fz_context *fz, fz_document *doc, fz_location loc), (fz, doc, loc)) \
    GET(pdf_annot *, pdf_create_annot, (fz_context *fz, pdf_page *page, enum pdf_annot_type type), (fz, page, type)) \
    GET(pdf_annot *, pdf_create_annot_raw, (fz_context *fz, pdf_page *page, enum pdf_annot_type type), (fz, page, type)) \
    GET(enum pdf_annot_type, pdf_annot_type, (fz_context *fz, pdf_annot *annot), (fz, annot)) \
    GET(fz_rect, pdf_annot_rect, (fz_context *fz, pdf_annot *annot), (fz, annot)) \
    GET(fz_rect, pdf_bound_annot, (fz_context *fz, pdf_annot *annot), (fz, annot)) \
    GET(float, pdf_annot_border_width, (fz_context *fz, pdf_annot *annot), (fz, annot)) \
    GET(int, pdf_annot_ink_list_count, (fz_context *fz, pdf_annot *annot), (fz, annot)) \
    GET(int, pdf_annot_ink_list_stroke_count, (fz_context *fz, pdf_annot *annot, int i), (fz, annot, i)) \
    GET(fz_point, pdf_annot_ink_list_stroke_vertex, (fz_context *fz, pdf_annot *annot, int i, int k), (fz, annot, i, k)) \
    GET(int, pdf_annot_has_vertices, (fz_context *fz, pdf_annot *annot), (fz, annot)) \
    GET(int, pdf_annot_vertex_count, (fz_context *fz, pdf_annot *annot), (fz, annot)) \
    GET(fz_point, pdf_annot_vertex, (fz_context *fz, pdf_annot *annot, int i), (fz, annot, i)) \
    GET(int, pdf_annot_has_quad_points, (fz_context *fz, pdf_annot *annot), (fz, annot)) \
    GET(int, pdf_annot_quad_point_count, (fz_context *fz, pdf_annot *annot), (fz, annot)) \
    GET(fz_quad, pdf_annot_quad_point, (fz_context *fz, pdf_annot *annot, int i), (fz, annot, i)) \
    GET(pdf_obj *, pdf_annot_stamp_image_obj, (fz_context *fz, pdf_annot *annot), (fz, annot)) \
    GET(pdf_page *, pdf_load_page, (fz_context *fz, pdf_document *doc, int number), (fz, doc, number)) \
    GET(fz_rect, pdf_bound_page, (fz_context *fz, pdf_page *page, fz_box_type box), (fz, page, box)) \
    GET(int, pdf_count_pages, (fz_context *fz, pdf_document *doc), (fz, doc)) \
    GET(int, pdf_redact_page, (fz_context *fz, pdf_document *doc, pdf_page *page, pdf_redact_options *opts), (fz, doc, page, opts)) \
    GET(pdf_obj *, pdf_lookup_page_obj, (fz_context *fz, pdf_document *doc, int number), (fz, doc, number)) \
    GET(pdf_obj *, pdf_add_page, (fz_context *fz, pdf_document *doc, fz_rect mediabox, int rotate, pdf_obj *resources, fz_buffer *contents), (fz, doc, mediabox, rotate, resources, contents)) \
    GET(pdf_obj *, pdf_trailer, (fz_context *fz, pdf_document *doc), (fz, doc)) \
    GET(pdf_obj *, pdf_new_dict, (fz_context *fz, pdf_document *doc, int capacity), (fz, doc, capacity)) \
    GET(pdf_obj *, pdf_add_new_dict, (fz_context *fz, pdf_document *doc, int capacity), (fz, doc, capacity)) \
    GET(pdf_obj *, pdf_new_array, (fz_context *fz, pdf_document *doc, int capacity), (fz, doc, capacity)) \
    GET(pdf_obj *, pdf_new_indirect, (fz_context *fz, pdf_document *doc, int64_t num, int gen), (fz, doc, num, gen)) \
    GET(pdf_obj *, pdf_deep_copy_obj, (fz_context *fz, pdf_obj *obj), (fz, obj)) \
    GET(int, pdf_is_dict, (fz_context *fz, pdf_obj *obj), (fz, obj)) \
    GET(int, pdf_objcmp, (fz_context *fz, pdf_obj *a, pdf_obj *b), (fz, a, b)) \
    GET(int, pdf_name_eq, (fz_context *fz, pdf_obj *a, pdf_obj *b), (fz, a, b)) \
    GET(int, pdf_to_int, (fz_context *fz, pdf_obj *obj), (fz, obj)) \
    GET(int, pdf_dict_len, (fz_context *fz, pdf_obj *obj), (fz, obj)) \
    GET(pdf_obj *, pdf_dict_get_key, (fz_context *fz, pdf_obj *obj, int i), (fz, obj, i)) \
    GET(pdf_obj *, pdf_dict_get_val, (fz_context *fz, pdf_obj *obj, int i), (fz, obj, i)) \
    GET(pdf_obj *, pdf_dict_get, (fz_context *fz, pdf_obj *obj, pdf_obj *key), (fz, obj, key)) \
    GET(pdf_obj *, pdf_dict_get_inheritable, (fz_context *fz, pdf_obj *obj, pdf_obj *key), (fz, obj, key)) \
    GET(pdf_obj *, pdf_dict_put_dict, (fz_context *fz, pdf_obj *obj, pdf_obj *key, int capacity), (fz, obj, key, capacity)) \
    GET(const char *, pdf_dict_get_name, (fz_context *fz, pdf_obj *obj, pdf_obj *key), (fz, obj, key)) \
    GET(float, pdf_dict_get_real, (fz_context *fz, pdf_obj *obj, pdf_obj *key), (fz, obj, key)) \
    GET(fz_rect, pdf_dict_get_rect, (fz_context *fz, pdf_obj *obj, pdf_obj *key), (fz, obj, key)) \
    GET(fz_rect, pdf_dict_get_inheritable_rect, (fz_context *fz, pdf_obj *obj, pdf_obj *key), (fz, obj, key)) \
    GET(pdf_document *, pdf_create_document, (fz_context *fz), (fz)) \
    GET(pdf_document *, pdf_open_document, (fz_context *fz, const char *path), (fz, path)) \
    GET(pdf_document *, pdf_open_document_with_stream, (fz_context *fz, fz_stream *stream), (fz, stream)) \
    GET(int, pdf_needs_password, (fz_context *fz, pdf_document *doc), (fz, doc)) \
    GET(pdf_graft_map *, pdf_new_graft_map, (fz_context *fz, pdf_document *doc), (fz, doc)) \
    GET(pdf_obj *, pdf_graft_mapped_object, (fz_context *fz, pdf_graft_map *map, pdf_obj *obj), (fz, map, obj)) \
    GET(fz_image *, fz_new_image_from_file, (fz_context *fz, const char *path), (fz, path)) \
    GET(fz_stream *, fz_open_memory, (fz_context *fz, const unsigned char *data, size_t len), (fz, data, len)) \
    GET(fz_buffer *, fz_new_buffer, (fz_context *fz, size_t capacity), (fz, capacity)) \
    GET(fz_buffer *, fz_new_buffer_from_copied_data, (fz_context *fz, const unsigned char *data, size_t len), (fz, data, len)) \
    GET(fz_output *, fz_new_output_with_buffer, (fz_context *fz, fz_buffer *buf), (fz, buf)) \
    GET(fz_pixmap *, fz_new_pixmap_with_bbox, (fz_context *fz, fz_colorspace *cs, fz_irect bbox, fz_separations *seps, int alpha), (fz, cs, bbox, seps, alpha)) \
    GET(fz_device *, fz_new_draw_device, (fz_context *fz, fz_matrix ctm, fz_pixmap *pix), (fz, ctm, pix))

#define TPZ_DECLARE_DO(f, params, args) int tpz_##f params;
#define TPZ_DECLARE_GET(T, f, params, args) int tpz_##f(TPZ_ARGS params, T *out);
TPZ_CALLS(TPZ_DECLARE_DO, TPZ_DECLARE_GET)

/* Fail with `msg`, which fz_caught_message then gives, as for an error MuPDF threw; -1 */
int tpz_fail(fz_context *fz, const char *msg);
/* The size of `image`, in points at its resolution */
fz_point tpz_image_size(fz_image *image);

#ifdef __cplusplus
}
#endif

#endif /* TPZ_MUPDF_SHIM_H */
