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

/* Document lifecycle & metadata */
TpzDoc *tpz_doc_open(
    TpzContext *ctx,
    const char *path,
    const char *password,
    int *out_needs_password,
    char *err_buf,
    size_t err_len
);
void tpz_doc_close(TpzContext *ctx, TpzDoc *doc);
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
    char *title;
    int page;       /* 0-based page index, or -1 if unresolved */
    float y_pt;     /* Vertical offset in PDF points (0 if unspecified) */
    int depth;      /* Nesting depth (0 = top level) */
} TpzOutlineItem;

typedef struct TpzOutlineList {
    TpzOutlineItem *items;
    size_t count;
} TpzOutlineList;

int tpz_doc_load_outline(TpzContext *ctx, TpzDoc *doc, TpzOutlineList *out);
void tpz_outline_free(TpzOutlineList *list);

/* Page interactive links (internal and external) */
typedef struct TpzLink {
    float x0;
    float y0;
    float x1;
    float y1;
    int is_external;
    int target_page; /* 0-based page index if internal, -1 otherwise */
    float target_y_pt;
    char *uri;       /* Non-NULL for external links */
} TpzLink;

typedef struct TpzLinkList {
    TpzLink *items;
    size_t count;
} TpzLinkList;

int tpz_doc_load_page_links(TpzContext *ctx, TpzDoc *doc, int page_num, TpzLinkList *out);
void tpz_links_free(TpzLinkList *list);

/* Full-text search & highlight rectangles (PDF points) */
typedef struct TpzRect {
    float x0;
    float y0;
    float x1;
    float y1;
} TpzRect;

typedef struct TpzRectList {
    TpzRect *items;
    size_t count;
} TpzRectList;

void tpz_rects_free(TpzRectList *list);

/* A search match with the text of its line, for listing results */
typedef struct TpzSearchHit {
    TpzRect rect;
    char *context;      /* UTF-8 text of the line holding the match (malloc'd), or NULL */
    int match_start;    /* Byte range of the match within `context` */
    int match_len;
} TpzSearchHit;

typedef struct TpzSearchHitList {
    TpzSearchHit *items;
    size_t count;
} TpzSearchHitList;

/* fz_search_options flags, mirrored for callers that don't include MuPDF */
enum {
    TPZ_SEARCH_IGNORE_CASE = 1,
    TPZ_SEARCH_IGNORE_DIACRITICS = 2,
    TPZ_SEARCH_REGEXP = 4,
};

/* The matches of `needle` under `options` (TPZ_SEARCH_* flags); 0 on success */
int tpz_stext_search(TpzContext *ctx, TpzStext *st, const char *needle, int options, TpzSearchHitList *out);
/* 1 if `needle` compiles under `options` (a regexp may not), else 0 */
int tpz_search_needle_valid(TpzContext *ctx, const char *needle, int options);
void tpz_search_hits_free(TpzSearchHitList *list);

/* Structured text, recorded from a display list; it needs no document lock. Points are
 * in PDF points. */
TpzStext *tpz_stext_new(TpzContext *ctx, TpzDisplayList *dl);
void tpz_stext_drop(TpzContext *ctx, TpzStext *st);
/* 1 if (x, y) lies on a line of text, or on an image */
int tpz_stext_text_at(TpzStext *st, float x, float y);
int tpz_stext_image_at(TpzStext *st, float x, float y);
int tpz_stext_highlight(TpzContext *ctx, TpzStext *st, float ax, float ay, float bx, float by, TpzRectList *out);
char *tpz_stext_copy(TpzContext *ctx, TpzStext *st, float ax, float ay, float bx, float by);
enum { TPZ_IMAGE_PNG = 0, TPZ_IMAGE_JPEG = 1 };
/* The topmost image at (x, y) into *bytes (free with tpz_bytes_free): an embedded JPEG
   as is, anything else as a PNG at full resolution. *format says which. 0 on success */
int tpz_stext_extract_image(TpzContext *ctx, TpzStext *st, float x, float y, unsigned char **bytes, size_t *len, int *format);
void tpz_bytes_free(unsigned char *bytes);
void tpz_string_free(char *str);

/* ---- PDF Annotations, AcroForm Widgets & Saving ---- */

typedef enum TpzAnnotType {
    TPZ_ANNOT_OTHER = 0,
    TPZ_ANNOT_HIGHLIGHT = 1,
    TPZ_ANNOT_FREE_TEXT = 2,
    TPZ_ANNOT_INK = 3,
    TPZ_ANNOT_WIDGET = 4,
} TpzAnnotType;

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
    char *contents;            /* Heap-allocated UTF-8 contents / field value (NULL if empty) */
} TpzAnnotInfo;

typedef struct TpzAnnotList {
    TpzAnnotInfo *items;
    size_t count;
} TpzAnnotList;

int tpz_doc_is_pdf(TpzContext *ctx, TpzDoc *doc);
int tpz_doc_has_unsaved_changes(TpzContext *ctx, TpzDoc *doc);
int tpz_doc_can_save_incrementally(TpzContext *ctx, TpzDoc *doc);

int tpz_doc_list_page_annots(TpzContext *ctx, TpzDoc *doc, int page_num, TpzAnnotList *out);
void tpz_annots_free(TpzAnnotList *list);

/* One font the document uses, as Papers lists them */
typedef struct TpzFontInfo {
    char name[128];     /* Without a subset's "ABCDEF+" prefix */
    char type[24];      /* "TrueType", "Type 1C (CID)"… */
    char encoding[64];  /* "WinAnsi", "Identity-H", "Custom", "Built-in"… */
    int embedded;
    int subset;
    int standard;       /* One of the 14 fonts every reader has, not embedded */
} TpzFontInfo;

typedef struct TpzFontList {
    TpzFontInfo *items;
    size_t count;
} TpzFontList;

/* The fonts of every page, their form XObjects and annotation appearances, in the order
 * first met, without duplicates (free with tpz_fonts_free); 0 on success */
int tpz_doc_list_fonts(TpzContext *ctx, TpzDoc *doc, TpzFontList *out);
void tpz_fonts_free(TpzFontList *list);

/* Whether the PDF is linearized, for fast viewing over the web */
int tpz_doc_is_linearized(TpzContext *ctx, TpzDoc *doc);
/* Whether the PDF holds JavaScript: document scripts, an open action, or field and
 * annotation actions */
int tpz_doc_has_javascript(TpzContext *ctx, TpzDoc *doc);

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

int tpz_doc_delete_annot(
    TpzContext *ctx,
    TpzDoc *doc,
    int page_num,
    int obj_num,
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
