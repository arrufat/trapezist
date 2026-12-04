#ifndef TPZ_MUPDF_SHIM_H
#define TPZ_MUPDF_SHIM_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct TpzContext TpzContext;
typedef struct TpzDoc TpzDoc;
typedef struct fz_display_list TpzDisplayList;
/* A page's structured text (fz_stext_page), with its images */
typedef struct TpzStext TpzStext;

/* Receives each item a listing call finds. The item, and any string it points to, live
 * only for the call; nonzero stops the listing, which then fails. */
typedef int (*TpzEmit)(void *user, const void *item);

typedef struct TpzPixmap {
    uint8_t *samples;   /* Heap-allocated RGBA8888 buffer (owned by caller; free with tpz_samples_free) */
    size_t len;         /* Total byte length = stride * height */
    int width;
    int height;
    int stride;
} TpzPixmap;

/* Root & worker context lifecycle */
TpzContext *tpz_context_new(size_t max_store_bytes);
TpzContext *tpz_context_clone(TpzContext *root);
void tpz_context_free(TpzContext *ctx);
/* The MuPDF version built against, e.g. "1.28.7"; the library refuses a context for any other */
const char *tpz_mupdf_version(void);

/* Document lifecycle & metadata. Reflowable documents (EPUB, MOBI, FB2…) are laid out
 * on A5 pages with text `em` points high, 0 for MuPDF's default, and styled by
 * `user_css` over their own, when not NULL. */
TpzDoc *tpz_doc_open(
    TpzContext *ctx,
    const char *path,
    const char *password,
    float em,
    const char *user_css,
    int *out_needs_password,
    char *err_buf,
    size_t err_len
);
void tpz_doc_close(TpzContext *ctx, TpzDoc *doc);
int tpz_doc_is_reflowable(TpzContext *ctx, TpzDoc *doc);
int tpz_doc_page_count(const TpzDoc *doc);
/* MuPDF metadata `key` ("format", "encryption", "info:Author"…) into `buf`; 1 if found */
int tpz_doc_metadata(TpzContext *ctx, TpzDoc *doc, const char *key, char *buf, size_t size);
/* Set MuPDF metadata `key` ("info:Author"…) to `value`; 0 on success */
int tpz_doc_set_metadata(TpzContext *ctx, TpzDoc *doc, const char *key, const char *value);
/* Set the modification date to now */
void tpz_doc_touch_mod_date(TpzContext *ctx, TpzDoc *doc);
/* Every page's label (e.g. "iv"), each in `stride` bytes of `labels`; 1 if the PDF has
 * page labels, else 0 */
int tpz_doc_page_labels(TpzContext *ctx, TpzDoc *doc, char *labels, size_t stride);
int tpz_doc_load_page_sizes(
    TpzContext *ctx,
    TpzDoc *doc,
    float *out_widths_pt,
    float *out_heights_pt,
    int count,
    char *err_buf,
    size_t err_len
);

/* Display list (thread-safe once created; document access is mutex-guarded) */
TpzDisplayList *tpz_doc_new_display_list(
    TpzContext *ctx,
    TpzDoc *doc,
    int page_num,
    char *err_buf,
    size_t err_len
);
/* Leave annotation `obj_num` on `page_num` out of rendering, while it is edited in place;
 * 0 shows the one hidden again */
void tpz_doc_hide_annot(TpzContext *ctx, TpzDoc *doc, int page_num, int obj_num);
TpzDisplayList *tpz_display_list_keep(TpzContext *ctx, TpzDisplayList *dl);
void tpz_display_list_drop(TpzContext *ctx, TpzDisplayList *dl);

/* Physical-pixel sub-rectangle of a rendered page */
typedef struct TpzIRect {
    int x, y, w, h;
} TpzIRect;

/* Thread-safe rasterization from a display list using a worker's cloned TpzContext.
 * `clip` selects a physical-pixel tile; NULL renders the full page. */
int tpz_render_display_list(
    TpzContext *ctx,
    TpzDisplayList *dl,
    float scale,
    int rotation_deg,
    const TpzIRect *clip,
    TpzPixmap *out_pix,
    char *err_buf,
    size_t err_len
);

/* Render a page to opaque BGRA bytes (Cairo RGB24/ARGB32 on little-endian) from a
 * fresh, uncached display list; for one-off output such as printing. */
int tpz_doc_render_page_bgra(
    TpzContext *ctx,
    TpzDoc *doc,
    int page_num,
    float scale,
    int rotation_deg,
    TpzPixmap *out_pix,
    char *err_buf,
    size_t err_len
);

/* Free a pixmap's samples buffer (also suitable as GDestroyNotify) */
void tpz_samples_free(void *samples);

/* Document Table of Contents (flattened outline tree) */
typedef struct TpzOutlineItem {
    const char *title;
    int page;       /* 0-based page index, or -1 if unresolved */
    float y_pt;     /* Vertical offset in PDF points (0 if unspecified) */
    int depth;      /* Nesting depth (0 = top level) */
} TpzOutlineItem;

/* Emits each TpzOutlineItem, depth first; 0 on success */
int tpz_doc_load_outline(TpzContext *ctx, TpzDoc *doc, TpzEmit emit, void *user);

/* Rectangles in PDF points */
typedef struct TpzRect {
    float x0;
    float y0;
    float x1;
    float y1;
} TpzRect;

/* A link on a page: to a URI, or within the document */
typedef struct TpzLink {
    TpzRect rect;
    int target_page;    /* 0-based page index if internal, -1 otherwise */
    float target_y_pt;
    const char *uri;    /* Non-NULL for external links */
} TpzLink;

/* Emits each TpzLink of page `page_num`; 0 on success */
int tpz_doc_load_page_links(TpzContext *ctx, TpzDoc *doc, int page_num, TpzEmit emit, void *user);

/* A search match with the text of its line, for listing results */
typedef struct TpzSearchHit {
    TpzRect rect;
    const char *context; /* UTF-8 text of the line holding the match, or NULL */
    int match_start;     /* Byte range of the match within `context` */
    int match_len;
} TpzSearchHit;

/* fz_search_options flags, mirrored for callers that don't include MuPDF */
enum {
    TPZ_SEARCH_IGNORE_CASE = 1,
    TPZ_SEARCH_IGNORE_DIACRITICS = 2,
    TPZ_SEARCH_REGEXP = 4,
};

/* Emits each TpzSearchHit of `needle` under `options` (TPZ_SEARCH_* flags); 0 on success */
int tpz_stext_search(TpzContext *ctx, TpzStext *st, const char *needle, int options, TpzEmit emit, void *user);
/* 1 if `needle` compiles under `options` (a regexp may not), else 0 */
int tpz_search_needle_valid(TpzContext *ctx, const char *needle, int options);

/* Structured text, recorded from a display list; it needs no document lock. Points are
 * in PDF points. */
TpzStext *tpz_stext_new(TpzContext *ctx, TpzDisplayList *dl);
void tpz_stext_drop(TpzContext *ctx, TpzStext *st);
/* 1 if (x, y) lies on a line of text, or on an image */
int tpz_stext_text_at(TpzStext *st, float x, float y);
int tpz_stext_image_at(TpzStext *st, float x, float y);
/* Emits each TpzRect highlighting the selection from a to b; 0 on success */
int tpz_stext_highlight(TpzContext *ctx, TpzStext *st, float ax, float ay, float bx, float by, TpzEmit emit, void *user);
/* As FZ_SELECT_* */
enum { TPZ_SELECT_CHARS = 0, TPZ_SELECT_WORDS = 1, TPZ_SELECT_LINES = 2 };
/* Widen the selection from `a` to `b` (x, y), in place, to whole words or lines
 * (TPZ_SELECT_*); 0 on success */
int tpz_stext_snap(TpzContext *ctx, TpzStext *st, float a[2], float b[2], int mode);
/* Emits the selection's UTF-8 text, as one const char; 0 on success */
int tpz_stext_copy(TpzContext *ctx, TpzStext *st, float ax, float ay, float bx, float by, TpzEmit emit, void *user);
/* Typefaces a line of text is closest to, as the standard fonts MuPDF draws FreeText in */
enum { TPZ_FAMILY_SANS = 0, TPZ_FAMILY_SERIF = 1, TPZ_FAMILY_MONO = 2 };
/* A line of text on the page, as its first character styles it */
typedef struct TpzTextLine {
    TpzRect bbox;
    float origin_x;      /* Where the first character sits on the baseline */
    float origin_y;
    float size;          /* Font size, in points */
    float color[3];      /* RGB 0..1 */
    int family;          /* TPZ_FAMILY_* */
    const char *text;    /* UTF-8 */
} TpzTextLine;
/* Emits the horizontal line of text at (x, y) as a TpzTextLine, if there is one; 0 on
 * success, found or not */
int tpz_stext_line_at(TpzContext *ctx, TpzStext *st, float x, float y, TpzEmit emit, void *user);

enum { TPZ_IMAGE_PNG = 0, TPZ_IMAGE_JPEG = 1 };
typedef struct TpzBytes {
    const unsigned char *data;
    size_t len;
    int format;         /* TPZ_IMAGE_* */
} TpzBytes;
/* Emits the topmost image at (x, y) as TpzBytes: an embedded JPEG as is, anything else
 * as a PNG at full resolution; 0 on success */
int tpz_stext_extract_image(TpzContext *ctx, TpzStext *st, float x, float y, TpzEmit emit, void *user);

/* ---- PDF Annotations, AcroForm Widgets & Saving ---- */

typedef enum TpzAnnotType {
    TPZ_ANNOT_OTHER = 0,
    TPZ_ANNOT_HIGHLIGHT = 1,
    TPZ_ANNOT_FREE_TEXT = 2,
    TPZ_ANNOT_INK = 3,
    TPZ_ANNOT_WIDGET = 4,
    TPZ_ANNOT_REDACT = 5,
    /* Text markup besides Highlight, made only: listed as TPZ_ANNOT_OTHER */
    TPZ_ANNOT_UNDERLINE = 6,
    TPZ_ANNOT_STRIKE_OUT = 7,
    TPZ_ANNOT_SQUIGGLY = 8,
    TPZ_ANNOT_STAMP = 9,
    /* A sticky note: PDF's Text annotation */
    TPZ_ANNOT_NOTE = 10,
    /* Where text is to be inserted */
    TPZ_ANNOT_CARET = 11,
    /* Shapes: lines (arrows among them), rectangles and ellipses */
    TPZ_ANNOT_LINE = 12,
    TPZ_ANNOT_SQUARE = 13,
    TPZ_ANNOT_CIRCLE = 14,
    TPZ_ANNOT_POLYGON = 15,
    TPZ_ANNOT_POLYLINE = 16,
} TpzAnnotType;

typedef enum TpzShape {
    TPZ_SHAPE_ARROW = 0,
    TPZ_SHAPE_RECTANGLE = 1,
    TPZ_SHAPE_ELLIPSE = 2,
    TPZ_SHAPE_POLYGON = 3,
} TpzShape;

typedef enum TpzWidgetType {
    TPZ_WIDGET_NONE = 0,
    TPZ_WIDGET_TEXT = 1,
    TPZ_WIDGET_CHECKBOX = 2,
    TPZ_WIDGET_RADIOBUTTON = 3,
    TPZ_WIDGET_OTHER = 4,
} TpzWidgetType;

typedef struct TpzPoint {
    float x;
    float y;
} TpzPoint;

typedef struct TpzAnnotInfo {
    int obj_num;               /* Stable PDF indirect object number */
    TpzAnnotType type;
    TpzWidgetType widget_type;
    int is_readonly;
    TpzRect rect;             /* Bounding rectangle in MuPDF doc-space points */
    float color[3];            /* RGB 0..1 */
    float font_size;           /* For FreeText */
    char font_name[16];        /* PDF Base-14 font name for FreeText (e.g. "Helv", "TiRo", "Cour") */
    float border_width;        /* Stroke width for Ink, in points */
    const char *contents;      /* UTF-8 contents / field value (NULL if empty) */
    const char *author;        /* UTF-8 author (NULL if none) */
    const char *subtype;       /* PDF subtype name: "Highlight", "StrikeOut", "Stamp"… */
    int has_color;             /* Whether `color` is the annotation's own */
    const char *marked_text;   /* For text markup, the page text it marks (NULL if none) */
    int64_t modified;          /* When last changed, in seconds since 1970; 0 if unknown */
    int in_reply_to;           /* The annotation it answers (its object number); 0 if none */
} TpzAnnotInfo;

int tpz_doc_is_pdf(TpzContext *ctx, TpzDoc *doc);
int tpz_doc_has_unsaved_changes(TpzContext *ctx, TpzDoc *doc);
int tpz_doc_can_save_incrementally(TpzContext *ctx, TpzDoc *doc);

/* Sign the annotations made from now on with `author`; NULL or "" for no one */
void tpz_set_annot_author(const char *author);

/* Emits each TpzAnnotInfo of page `page_num`, links and popups left out; 0 on success */
int tpz_doc_list_page_annots(TpzContext *ctx, TpzDoc *doc, int page_num, TpzEmit emit, void *user);

/* One font the document uses, as Papers lists them */
typedef struct TpzFontInfo {
    char name[128];     /* Without a subset's "ABCDEF+" prefix */
    char type[24];      /* "TrueType", "Type 1C (CID)"… */
    char encoding[64];  /* "WinAnsi", "Identity-H", "Custom", "Built-in"… */
    int embedded;
    int subset;
    int standard;       /* One of the 14 fonts every reader has, not embedded */
} TpzFontInfo;

/* Emits each TpzFontInfo of every page, their form XObjects and annotation appearances,
 * in the order first met, each font object once; 0 on success */
int tpz_doc_list_fonts(TpzContext *ctx, TpzDoc *doc, TpzEmit emit, void *user);

/* Whether the PDF is linearized, for fast viewing over the web */
int tpz_doc_is_linearized(TpzContext *ctx, TpzDoc *doc);
/* Whether the PDF holds JavaScript: document scripts, an open action, or field and
 * annotation actions */
int tpz_doc_has_javascript(TpzContext *ctx, TpzDoc *doc);

/* Add text markup (Highlight, Underline, StrikeOut or Squiggly) coloured `rgb` at
 * `opacity`, or a Redact mark (`rgb` NULL), over `rects` of page `page_num` */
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
);

/* Add a Stamp annotation showing the image in file `path` on page `page_num`, its
 * top-left corner at (x, y) as far as it fits on the page, at the image's own size
 * scaled down to fit `max_w` x `max_h` points. Its contents name the file. */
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
);

/* Show the image in file `path` in Stamp annotation `obj_num` of page `page_num`, in
 * place of its own: as wide as before, from the same top-left corner, as tall as the
 * new image's proportions make it. Its contents name the file. */
/* Put a note (a Text annotation, shown as an icon) on `page_num` in `rgb`, its icon's
 * top-left corner at (x, y) as far as it fits, holding `text`; *out_obj_num is its object
 * number; 0 on success */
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
);

/* Set the text of annotation `obj_num`, as one undo step, or with `merge` as part of the
 * last one; 0 on success */
int tpz_doc_set_annot_contents(TpzContext *ctx, TpzDoc *doc, int page_num, int obj_num, const char *text, int merge, char *err_buf, size_t err_len);

/* Answer annotation `parent_obj` of `page_num` with `text`: a note of its own, linked to
 * it, which isn't drawn. With `merge` part of the last undo step; *out_obj_num is the
 * reply's object number; 0 on success */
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
);

/* Draw `shape` on `page_num` in `rgb`, `width` pt wide: an arrow from `a` to `b`, or a
 * rectangle or ellipse filling the box between them; *out_obj_num is its object number;
 * 0 on success */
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
);

/* Draw a closed polygon through the `n` `points` on `page_num` in `rgb`, `width` pt wide;
 * *out_obj_num is its object number; 0 on success */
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
);

/* Mark where text is to be inserted on `page_num` with a caret filling `rect`, in `rgb`;
 * *out_obj_num is its object number; 0 on success */
int tpz_doc_add_caret(
    TpzContext *ctx,
    TpzDoc *doc,
    int page_num,
    TpzRect rect,
    const float rgb[3],
    int *out_obj_num,
    char *err_buf,
    size_t err_len
);

int tpz_doc_set_stamp_image(
    TpzContext *ctx,
    TpzDoc *doc,
    int page_num,
    int obj_num,
    const char *path,
    char *err_buf,
    size_t err_len
);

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
);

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
);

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
);

/* Replace page text: remove the text overlapping `remove`, and nothing else under it,
 * then, unless `text` is empty, write `text` in a FreeText annotation at `rect`, as
 * tpz_doc_add_freetext does. One undo step. */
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
);

/* Redact `rects` on `page_num` at once, as one undo step: remove what lies under them
 * and paint them black, as applying a Redact annotation over them would. The document
 * can then no longer be saved incrementally. */
int tpz_doc_redact(TpzContext *ctx, TpzDoc *doc, int page_num, const TpzRect *rects, size_t count, char *err_buf, size_t err_len);

/* Apply every Redact annotation, as one undo step: remove the text, images and vector
 * graphics under each, and paint it black. `out_pages` gets the number of pages changed.
 * The document can then no longer be saved incrementally. */
int tpz_doc_apply_redactions(TpzContext *ctx, TpzDoc *doc, int *out_pages, char *err_buf, size_t err_len);

/* Transform an annotation by `matrix` (a b c d e f, as fz_matrix) in page space: an Ink
 * annotation's strokes point by point, with their width multiplied by border_scale, or
 * else the bounds of its rectangle. One undo step, or with `merge` part of the last. */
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
);

/* Move annotation `obj_num` from page `src_page` to page `dst_page`, transformed there by
 * `matrix` (as tpz_doc_transform_annot does), as one undo step. `out_obj_num` gets the
 * annotation on its new page. */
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
);

/* Emits annotation `obj_num` as TpzBytes: a one-page PDF holding a copy of it, for the
 * clipboard; 0 on success */
int tpz_doc_copy_annot(TpzContext *ctx, TpzDoc *doc, int page_num, int obj_num, TpzEmit emit_bytes, void *user);

/* Paste the annotation `data` holds, as tpz_doc_copy_annot made it, on page `page_num`:
 * its top-left corner at `at` (x, y), or where it was if NULL, and moved onto the page
 * if need be. One undo step. */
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
);

/* Render annotation `obj_num` alone, as the page render would draw it at `scale` and
 * `rotation_deg`, into premultiplied RGBA over transparency. The pixmap covers the
 * annotation's bounds; free its samples with tpz_samples_free. */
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
);

/* Recolour a Highlight or Ink annotation (rgb NULL keeps it) and set an Ink annotation's
 * stroke width (border_width <= 0 keeps it). */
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
);

/* Give text markup `obj_num` the type and colour of new markup made with
 * tpz_doc_add_markup: recoloured, or replaced over the same text. One undo step, or
 * with `merge` part of the last. `out_obj_num` gets the markup now there. */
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
);

int tpz_doc_delete_annot(
    TpzContext *ctx,
    TpzDoc *doc,
    int page_num,
    int obj_num,
    int merge,
    char *err_buf,
    size_t err_len
);

int tpz_doc_toggle_widget(
    TpzContext *ctx,
    TpzDoc *doc,
    int page_num,
    int obj_num,
    char *err_buf,
    size_t err_len
);

int tpz_doc_set_text_widget_value(
    TpzContext *ctx,
    TpzDoc *doc,
    int page_num,
    int obj_num,
    const char *text,
    char *err_buf,
    size_t err_len
);

/* Position in the undo history (0 = as opened) and the number of steps in it */
void tpz_doc_undo_state(TpzContext *ctx, TpzDoc *doc, int *out_current, int *out_steps);
int tpz_doc_undo(TpzContext *ctx, TpzDoc *doc, char *err_buf, size_t err_len);
int tpz_doc_redo(TpzContext *ctx, TpzDoc *doc, char *err_buf, size_t err_len);

/* ---- Pages (PDF only). Each change below but extracting is one undo step. ---- */

/* Count the pages again, after a change to them or an undo or redo; returns the count */
int tpz_doc_recount_pages(TpzContext *ctx, TpzDoc *doc);
/* Make the document's pages those at `order` (indices into the current ones), in that
 * order: leaving a page out deletes it */
int tpz_doc_rearrange_pages(TpzContext *ctx, TpzDoc *doc, const int *order, int count, char *err_buf, size_t err_len);
/* Turn each of `pages` by `degrees`, a multiple of 90, clockwise */
int tpz_doc_rotate_pages(TpzContext *ctx, TpzDoc *doc, const int *pages, int count, int degrees, char *err_buf, size_t err_len);
/* Insert a blank page of width_pt x height_pt before page `at` (the page count: at the end) */
int tpz_doc_insert_blank_page(TpzContext *ctx, TpzDoc *doc, int at, float width_pt, float height_pt, char *err_buf, size_t err_len);
/* Insert every page of the PDFs at `paths`, in that order, before page `at` */
int tpz_doc_insert_files(TpzContext *ctx, TpzDoc *doc, int at, const char *const *paths, int count, char *err_buf, size_t err_len);
/* Write a new PDF at `dest_path` holding copies of `pages`, in that order */
int tpz_doc_extract_pages(TpzContext *ctx, TpzDoc *doc, const int *pages, int count, const char *dest_path, char *err_buf, size_t err_len);

int tpz_doc_save(
    TpzContext *ctx,
    TpzDoc *doc,
    const char *dest_path,
    int incremental,
    char *err_buf,
    size_t err_len
);

#ifdef __cplusplus
}
#endif

#endif /* TPZ_MUPDF_SHIM_H */
