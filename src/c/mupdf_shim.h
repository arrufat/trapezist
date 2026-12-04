#ifndef TPZ_MUPDF_SHIM_H
#define TPZ_MUPDF_SHIM_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct TpzDoc TpzDoc;
typedef struct fz_display_list TpzDisplayList;
/* A page's structured text (fz_stext_page, which has no struct tag), with its images */
typedef struct TpzStext TpzStext;
typedef struct fz_image TpzImage;

/* A MuPDF context, with the locks it shares with its clones if it is the root one */
typedef struct TpzContext {
    struct fz_context *fz;
    struct TpzLocks *locks;
} TpzContext;

/* Geometry in PDF points: MuPDF's own types where it is included, the same layout else */
#ifdef FZ_VERSION
typedef fz_rect TpzRect;
typedef fz_point TpzPoint;
typedef fz_matrix TpzMatrix;
#else
typedef struct TpzRect {
    float x0, y0, x1, y1;
} TpzRect;
typedef struct TpzPoint {
    float x, y;
} TpzPoint;
/* (x, y) -> (a x + c y + e, b x + d y + f) */
typedef struct TpzMatrix {
    float a, b, c, d, e, f;
} TpzMatrix;
#endif

/* Receives each item a listing call finds. The item, and any string it points to, live
 * only for the call; nonzero stops the listing, which then fails. */
typedef int (*TpzEmit)(void *user, const void *item);

/* Root & worker context lifecycle */
TpzContext *tpz_context_new(size_t max_store_bytes);
TpzContext *tpz_context_clone(TpzContext *root);
void tpz_context_free(TpzContext *ctx);
/* The MuPDF version built against, e.g. "1.28.7"; the library refuses a context for any other */
const char *tpz_mupdf_version(void);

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
    TpzDocInfo *out_info,
    char *err_buf,
    size_t err_len
);
void tpz_doc_close(TpzContext *ctx, TpzDoc *doc);
/* MuPDF metadata `key` ("format", "encryption", "info:Author"…) into `buf`; 1 if found */
int tpz_doc_metadata(TpzContext *ctx, TpzDoc *doc, const char *key, char *buf, size_t size);
/* Set MuPDF metadata `key` ("info:Author"…) to `value`; 0 on success */
int tpz_doc_set_metadata(TpzContext *ctx, TpzDoc *doc, const char *key, const char *value);
/* A PDF date ("D:20250520123456+02'00'"…) as seconds since 1970; 0 or less if it isn't one */
int64_t tpz_parse_date(TpzContext *ctx, const char *text);
/* `time`, seconds since 1970, as a PDF date in UTC into `buf`; NULL if it doesn't fit */
const char *tpz_format_date(TpzContext *ctx, int64_t time, char *buf, size_t size);
/* Emits every page's label (e.g. "iv"), as a const char, if the PDF has page labels;
 * 0 on success */
int tpz_doc_page_labels(TpzContext *ctx, TpzDoc *doc, TpzEmit emit, void *user);

typedef struct TpzSize {
    float width, height;
} TpzSize;
/* The bounds of the first `count` pages, as MuPDF reads them */
int tpz_doc_load_page_sizes(TpzContext *ctx, TpzDoc *doc, TpzSize *out, int count, char *err_buf, size_t err_len);

/* Display list (thread-safe once created; document access is mutex-guarded) */
TpzDisplayList *tpz_doc_new_display_list(TpzContext *ctx, TpzDoc *doc, int page_num, char *err_buf, size_t err_len);
/* Leave annotation `obj_num` on `page_num` out of rendering, while it is edited in place;
 * 0 shows the one hidden again */
void tpz_doc_hide_annot(TpzContext *ctx, TpzDoc *doc, int page_num, int obj_num);

/* The display list of annotation `obj_num` on `page_num` alone, as the page draws it;
 * NULL on error */
TpzDisplayList *tpz_doc_annot_display_list(TpzContext *ctx, TpzDoc *doc, int page_num, int obj_num);

/* Pixels in device space: from (x, y), w wide and h high */
typedef struct TpzIRect {
    int x, y, w, h;
} TpzIRect;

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
 * `area.w * 4` bytes apart. With `dark`, an opaque render then has its luminance
 * inverted and is tinted by it. Thread-safe with a context of the thread's own. */
int tpz_render(TpzContext *ctx, TpzDisplayList *dl, const TpzMatrix *ctm, TpzIRect area, int flags, const TpzTint *dark, unsigned char *samples, char *err_buf, size_t err_len);

/* Document Table of Contents (flattened outline tree) */
typedef struct TpzOutlineItem {
    const char *title;
    int page;       /* 0-based page index, or -1 if unresolved */
    float y_pt;
    int depth;      /* 0 = top level */
    int obj_num;    /* A PDF's outline item, or 0 */
    int open;       /* Its children shown */
} TpzOutlineItem;

/* Emits each TpzOutlineItem, depth first; 0 on success */
int tpz_doc_load_outline(TpzContext *ctx, TpzDoc *doc, TpzEmit emit, void *user);

/* An entry of a PDF's layer list, as its optional content configuration shows it */
typedef struct TpzLayer {
    const char *text;
    int depth;      /* 0 = top level */
    int kind;       /* TPZ_LAYER_LABEL, TPZ_LAYER_CHECKBOX or TPZ_LAYER_RADIO */
    int shown;      /* Its layer is drawn */
    int locked;     /* It can't be turned on or off */
} TpzLayer;

enum { TPZ_LAYER_LABEL = 0, TPZ_LAYER_CHECKBOX = 1, TPZ_LAYER_RADIO = 2 };

/* Emits each TpzLayer of a PDF, none for other documents; 0 on success */
int tpz_doc_layers(TpzContext *ctx, TpzDoc *doc, TpzEmit emit, void *user);
/* Show layer entry `index` or hide it, as a click on it does (picking a radio hides the
 * others in its group). Only how the pages are drawn changes, not the PDF. */
int tpz_doc_toggle_layer(TpzContext *ctx, TpzDoc *doc, int index);

/* Make a PDF's outline `items`, depth first, as one undo step. An item with an `obj_num`
 * from the outline keeps what else it holds (its action, color, style); one without is
 * new, going to `page` at `y_pt`. None leaves the PDF without an outline. */
int tpz_doc_set_outline(TpzContext *ctx, TpzDoc *doc, const TpzOutlineItem *items, int count, char *err_buf, size_t err_len);

/* A link on a page: to a URI, or within the document */
typedef struct TpzLink {
    TpzRect rect;
    int target_page;    /* 0-based page index if internal, -1 otherwise */
    float target_y_pt;
    const char *uri;    /* Non-NULL for external links */
} TpzLink;

/* Emits each TpzLink of page `page_num`; 0 on success */
int tpz_doc_load_page_links(TpzContext *ctx, TpzDoc *doc, int page_num, TpzEmit emit, void *user);

/* fz_search_options flags */
enum {
    TPZ_SEARCH_IGNORE_CASE = 1,
    TPZ_SEARCH_IGNORE_DIACRITICS = 2,
    TPZ_SEARCH_REGEXP = 4,
};

/* Emits the TpzRect of each match of `needle` under `options` (TPZ_SEARCH_* flags), one
 * per line it spans; 0 on success */
int tpz_stext_search(TpzContext *ctx, TpzStext *st, const char *needle, int options, TpzEmit emit, void *user);
/* 1 if `needle` compiles under `options` (a regexp may not), else 0 */
int tpz_search_needle_valid(TpzContext *ctx, const char *needle, int options);

/* Structured text, recorded from a display list; it needs no document lock */
TpzStext *tpz_stext_new(TpzContext *ctx, TpzDisplayList *dl);
/* Emits each TpzRect highlighting the selection from a to b; 0 on success */
int tpz_stext_highlight(TpzContext *ctx, TpzStext *st, float ax, float ay, float bx, float by, TpzEmit emit, void *user);
/* FZ_SELECT_* */
enum { TPZ_SELECT_CHARS = 0, TPZ_SELECT_WORDS = 1, TPZ_SELECT_LINES = 2 };
/* Widen the selection from `a` to `b`, in place, to whole words or lines (TPZ_SELECT_*);
 * 0 on success */
int tpz_stext_snap(TpzContext *ctx, TpzStext *st, TpzPoint *a, TpzPoint *b, int mode);
/* Emits the selection's UTF-8 text, as one const char; 0 on success */
int tpz_stext_copy(TpzContext *ctx, TpzStext *st, float ax, float ay, float bx, float by, TpzEmit emit, void *user);
/* As tpz_stext_highlight and tpz_stext_copy, for the characters in the box with corners
 * a and b, whatever the reading order: a column, or part of a table. Each line's
 * characters in it make one TpzRect, and one line of the text. */
int tpz_stext_highlight_block(TpzContext *ctx, TpzStext *st, float ax, float ay, float bx, float by, TpzEmit emit, void *user);
int tpz_stext_copy_block(TpzContext *ctx, TpzStext *st, float ax, float ay, float bx, float by, TpzEmit emit, void *user);
typedef struct TpzBytes {
    const unsigned char *data;
    size_t len;
} TpzBytes;
/* Emits `image` as TpzBytes: a PNG at its full resolution; 0 on success */
int tpz_image_png(TpzContext *ctx, TpzImage *image, TpzEmit emit, void *user);

/* ---- PDF Annotations, AcroForm Widgets & Saving ---- */

/* PDF_ANNOT_* */
enum {
    TPZ_ANNOT_NONE = -1,
    TPZ_ANNOT_NOTE = 0,
    TPZ_ANNOT_FREE_TEXT = 2,
    TPZ_ANNOT_LINE = 3,
    TPZ_ANNOT_SQUARE = 4,
    TPZ_ANNOT_CIRCLE = 5,
    TPZ_ANNOT_POLYGON = 6,
    TPZ_ANNOT_POLYLINE = 7,
    TPZ_ANNOT_HIGHLIGHT = 8,
    TPZ_ANNOT_UNDERLINE = 9,
    TPZ_ANNOT_SQUIGGLY = 10,
    TPZ_ANNOT_STRIKE_OUT = 11,
    TPZ_ANNOT_REDACT = 12,
    TPZ_ANNOT_STAMP = 13,
    TPZ_ANNOT_CARET = 14,
    TPZ_ANNOT_INK = 15,
    TPZ_ANNOT_FILE_ATTACHMENT = 17,
    TPZ_ANNOT_WIDGET = 21,
};

/* PDF_WIDGET_TYPE_* */
enum { TPZ_WIDGET_CHECKBOX = 2, TPZ_WIDGET_RADIOBUTTON = 5, TPZ_WIDGET_TEXT = 7 };

typedef struct TpzAnnotInfo {
    int obj_num;
    int type;                  /* TPZ_ANNOT_* */
    int widget_type;           /* TPZ_WIDGET_*, for a widget */
    int is_readonly;
    TpzRect rect;
    float color[3];            /* RGB 0..1 */
    float font_size;           /* A FreeText's, 0 if it doesn't say */
    char font_name[16];        /* A FreeText's base-14 font ("Helv", "TiRo"…), empty if none */
    float border_width;        /* Of a stroked annotation */
    const char *contents;      /* Contents, or a widget's value; NULL if empty */
    const char *author;        /* NULL if none */
    int has_color;             /* Whether `color` is the annotation's own */
    int64_t modified;          /* Seconds since 1970; 0 if unknown */
    int in_reply_to;           /* The object number of the annotation it answers; 0 if none */
} TpzAnnotInfo;

int tpz_doc_has_unsaved_changes(TpzContext *ctx, TpzDoc *doc);
int tpz_doc_can_save_incrementally(TpzContext *ctx, TpzDoc *doc);

/* Sign the annotations made from now on with `author`; "" for no one */
void tpz_set_annot_author(const char *author);

/* Emits each TpzAnnotInfo of page `page_num`, links and popups left out; 0 on success */
int tpz_doc_list_page_annots(TpzContext *ctx, TpzDoc *doc, int page_num, TpzEmit emit, void *user);

typedef struct TpzMarkedText {
    int obj_num;
    const char *text;          /* The page's own text under it, its lines apart */
} TpzMarkedText;
/* Emits a TpzMarkedText for each text markup of page `page_num` that marks any text;
 * 0 on success */
int tpz_doc_marked_texts(TpzContext *ctx, TpzDoc *doc, int page_num, TpzEmit emit, void *user);

/* Whether any page has an area marked for redaction */
int tpz_doc_has_redactions(TpzContext *ctx, TpzDoc *doc);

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
/* Whether `name` is one of the 14 standard fonts */
int tpz_is_base14_font(TpzContext *ctx, const char *name);

/* Whether the PDF is linearized, for fast viewing over the web */
int tpz_doc_is_linearized(TpzContext *ctx, TpzDoc *doc);
/* Whether the PDF holds JavaScript: document scripts, an open action, or field and
 * annotation actions */
int tpz_doc_has_javascript(TpzContext *ctx, TpzDoc *doc);

/* An annotation to make, or what to change of one. Each part is set when given: not
 * NULL, nonzero or, for `rect`, not empty. */
typedef struct TpzAnnotSpec {
    int type;                   /* TPZ_ANNOT_*; TPZ_ANNOT_NONE makes none */
    const char *step;           /* The undo step's name */
    int merge;                  /* Join the last undo step */
    const TpzRect *erase;       /* Page text removed first, and nothing else under it */
    int redact_now;             /* Apply a Redact annotation once made */
    TpzRect rect;               /* A Stamp's image fits it, top-left first */
    const TpzRect *quads;       /* Text markup, and Redact annotations */
    int quad_count;
    const TpzPoint *points;     /* A Line's ends (an arrow), a Polygon's corners, Ink's strokes */
    int point_count;
    const int *strokes;         /* Points in each Ink stroke */
    int stroke_count;
    const float *rgb;           /* A FreeText's text colour */
    float opacity;
    float border_width;
    const char *contents;       /* Or a text field's value */
    const char *icon;           /* A note's */
    int in_reply_to;
    const char *font_name;      /* A FreeText's, at font_size */
    float font_size;
    const char *image_path;     /* A Stamp's; its contents name the file */
} TpzAnnotSpec;

/* Make an annotation on `page_num`, as one undo step; returns its object number, 0 if
 * none was made, -1 on error */
int tpz_doc_add_annot(TpzContext *ctx, TpzDoc *doc, int page_num, const TpzAnnotSpec *spec, char *err_buf, size_t err_len);

/* Which parts of a TpzAnnotSpec tpz_doc_edit_annot sets */
enum {
    TPZ_EDIT_RECT = 1 << 0,
    TPZ_EDIT_FONT = 1 << 1,     /* A FreeText's font, size and colour */
    TPZ_EDIT_CONTENTS = 1 << 2,
    TPZ_EDIT_DATE = 1 << 3,     /* Dated as changed now */
    TPZ_EDIT_COLOR = 1 << 4,
    TPZ_EDIT_BORDER = 1 << 5,   /* Of a stroked annotation */
    TPZ_EDIT_IMAGE = 1 << 6,    /* A Stamp's, as wide as before and as tall as it makes it */
    TPZ_EDIT_TOGGLE = 1 << 7,   /* A checkbox or radio button */
    TPZ_EDIT_VALUE = 1 << 8,    /* A text field's, from `contents` */
};

/* Change the `fields` (TPZ_EDIT_*) of annotation `obj_num` on `page_num` to `spec`'s, as
 * its step says; 0 on success */
int tpz_doc_edit_annot(TpzContext *ctx, TpzDoc *doc, int page_num, int obj_num, int fields, const TpzAnnotSpec *spec, char *err_buf, size_t err_len);

/* Apply every Redact annotation, as one undo step: remove the text, images and vector
 * graphics under each, and paint it black. `out_pages` gets the number of pages changed.
 * The document can then no longer be saved incrementally. */
int tpz_doc_apply_redactions(TpzContext *ctx, TpzDoc *doc, int *out_pages, char *err_buf, size_t err_len);

/* Transform an annotation by `m` in page space: an Ink annotation's strokes point by
 * point, with their width multiplied by border_scale, or else the bounds of its rectangle.
 * One undo step, or with `merge` part of the last. */
int tpz_doc_transform_annot(
    TpzContext *ctx,
    TpzDoc *doc,
    int page_num,
    int obj_num,
    const TpzMatrix *m,
    float border_scale,
    int merge,
    char *err_buf,
    size_t err_len
);

/* Move annotation `obj_num` from page `src_page` to page `dst_page`, transformed there by
 * `m`, as one undo step; returns its object number there, or -1 */
int tpz_doc_move_annot(TpzContext *ctx, TpzDoc *doc, int src_page, int obj_num, int dst_page, const TpzMatrix *m, char *err_buf, size_t err_len);

/* Emits annotation `obj_num` as TpzBytes: a one-page PDF holding a copy of it, for the
 * clipboard; 0 on success */
int tpz_doc_copy_annot(TpzContext *ctx, TpzDoc *doc, int page_num, int obj_num, TpzEmit emit_bytes, void *user);

/* Paste the annotation `data` holds, as tpz_doc_copy_annot made it, on page `page_num`:
 * its top-left corner at `at`, or where it was if NULL, and moved onto the page if need
 * be. One undo step; returns its object number, or -1. */
int tpz_doc_paste_annot(TpzContext *ctx, TpzDoc *doc, int page_num, const unsigned char *data, size_t len, const TpzPoint *at, char *err_buf, size_t err_len);

/* Give text markup `obj_num` `type` (text markup's) in `rgb` at `opacity`: recoloured, or
 * replaced over the same text. One undo step, or with `merge` part of the last. Returns
 * the markup now there, or -1. */
int tpz_doc_remark(
    TpzContext *ctx,
    TpzDoc *doc,
    int page_num,
    int obj_num,
    int type,
    const float rgb[3],
    float opacity,
    int merge,
    char *err_buf,
    size_t err_len
);

/* Delete annotations `obj_nums` of `page_num`, the first of which must be there, as one
 * undo step, or with `merge` part of the last */
int tpz_doc_delete_annots(TpzContext *ctx, TpzDoc *doc, int page_num, const int *obj_nums, int count, int merge, char *err_buf, size_t err_len);

/* Position in the undo history (0 = as opened) and the number of steps in it */
void tpz_doc_undo_state(TpzContext *ctx, TpzDoc *doc, int *out_current, int *out_steps);
/* Undo the last step, or with `redo` redo the next */
int tpz_doc_undo(TpzContext *ctx, TpzDoc *doc, int redo, char *err_buf, size_t err_len);

/* ---- Pages (PDF only). Each change below but extracting is one undo step. ---- */

/* Count the pages again, after a change to them or an undo or redo; returns the count */
int tpz_doc_recount_pages(TpzContext *ctx, TpzDoc *doc);
/* Make the document's pages those at `order` (indices into the current ones), in that
 * order: leaving a page out deletes it */
int tpz_doc_rearrange_pages(TpzContext *ctx, TpzDoc *doc, const int *order, int count, char *err_buf, size_t err_len);
/* Turn each of `pages` by `degrees`, a multiple of 90, clockwise */
int tpz_doc_rotate_pages(TpzContext *ctx, TpzDoc *doc, const int *pages, int count, int degrees, char *err_buf, size_t err_len);
/* Crop `pages` to what is drawn on them, `margin` points around it, as one undo step:
 * each to its own, or with `same_size` all to one box holding all of it. A blank page is
 * left as it is. With `full`, the crop is taken away instead. */
int tpz_doc_crop_pages(TpzContext *ctx, TpzDoc *doc, const int *pages, int count, float margin, int same_size, int full, char *err_buf, size_t err_len);
/* Insert a blank page of width_pt x height_pt before page `at` (the page count: at the end) */
int tpz_doc_insert_blank_page(TpzContext *ctx, TpzDoc *doc, int at, float width_pt, float height_pt, char *err_buf, size_t err_len);
/* Insert every page of the PDFs at `paths`, in that order, before page `at` */
int tpz_doc_insert_files(TpzContext *ctx, TpzDoc *doc, int at, const char *const *paths, int count, char *err_buf, size_t err_len);
/* Write a new PDF at `dest_path` holding copies of `pages`, in that order */
int tpz_doc_extract_pages(TpzContext *ctx, TpzDoc *doc, const int *pages, int count, const char *dest_path, char *err_buf, size_t err_len);

int tpz_doc_save(TpzContext *ctx, TpzDoc *doc, const char *dest_path, int incremental, char *err_buf, size_t err_len);

/* How tpz_rewrite_file rewrites a PDF, as `mutool clean` and `mutool bake` do. Zeroed,
 * it is a plain rewrite: streams compressed, nothing else changed. */
typedef struct TpzRewriteOptions {
    int garbage; /* 0 to 4, as the g's of -g to -gggg */
    int object_streams; /* -Z */
    int max_effort; /* -e 100 */
    int clean_content; /* -c */
    int sanitize; /* -s */
    int subset_fonts; /* -S */
    int image_dpi; /* Images above 1.5x this many dpi brought down to it; 0 to keep */
    int jpeg_quality; /* Color and gray images recompressed as JPEG at 1 to 100 when smaller; 0 to keep */
    int grayscale; /* Every color turned gray, as `mutool recolor -c gray` */
    int bake_annots; /* Annotations drawn into the pages' content, as `mutool bake` */
    int bake_widgets; /* Form fields drawn into the pages' content */
    int redraw_widgets; /* Form fields' appearances drawn anew from their values */
    int encrypt; /* TPZ_ENCRYPT_* */
    /* With TPZ_ENCRYPT_AES_256: what readers may do, as PDF_PERM_* bits, unless opened
     * with the owner password; the password to open it, empty for none; and the owner's,
     * empty for the user's */
    int permissions;
    char user_password[128];
    char owner_password[128];
} TpzRewriteOptions;

enum { TPZ_ENCRYPT_KEEP, TPZ_ENCRYPT_NONE, TPZ_ENCRYPT_AES_256 };
/* The PDF_PERM_* bits that TpzRewriteOptions.permissions can take away */
enum {
    TPZ_PERM_PRINT = (1 << 2) | (1 << 11),
    TPZ_PERM_EDIT = (1 << 3) | (1 << 5) | (1 << 8) | (1 << 10),
    TPZ_PERM_COPY = 1 << 4,
};

/* Write a rewritten copy of the PDF at `src_path` to `dest_path`; `password` unlocks an
 * encrypted one. It works on its own copy: writing renumbers and merges the objects of
 * the document written, so an open one would be changed. */
int tpz_rewrite_file(TpzContext *ctx, const char *src_path, const char *password, const char *dest_path, const TpzRewriteOptions *opts, char *err_buf, size_t err_len);
/* 1 if the PDF at `path` is broken, as MuPDF finds it reading it, and was repaired to be
 * read: a rewrite then writes it whole; 0 if not; -1 on error */
int tpz_file_needs_repair(TpzContext *ctx, const char *path, const char *password, char *err_buf, size_t err_len);
/* 1 if the PDF at `path`, opened with `password`, withholds nothing from its reader: it
 * has no restrictions, or `password` is the owner's; 0 if it does; -1 on error. Only an
 * unrestricted PDF can have its password changed or removed. */
int tpz_file_unrestricted(TpzContext *ctx, const char *path, const char *password, char *err_buf, size_t err_len);

/* ---- Export ---- */

/* Pages written one at a time, with MuPDF's document writers, to another format */
typedef struct TpzExport TpzExport;

/* Start writing to `path` as `format` ("png", "text", "docx", "odt", "pdf"…) with the
 * writer's `options`. PNG images are a file for each page, a %d in `path` taking the
 * page's number, from 1, and `options` "resolution=N" */
TpzExport *tpz_export_begin(TpzContext *ctx, const char *path, const char *format, const char *options, char *err_buf, size_t err_len);
/* Write page `page` of `doc`, as it is shown, annotations and all */
int tpz_export_page(TpzContext *ctx, TpzDoc *doc, TpzExport *ex, int page, char *err_buf, size_t err_len);
/* Finish writing and free `ex`, which is freed even when finishing fails */
int tpz_export_end(TpzContext *ctx, TpzExport *ex, char *err_buf, size_t err_len);
/* Stop writing and free `ex`, leaving what was written as it is */
void tpz_export_abandon(TpzContext *ctx, TpzExport *ex);

/* ---- Text measurement ---- */

/* The width, in ems, of `len` bytes of UTF-8 `text` on one line, as MuPDF lays it out in
 * a FreeText's appearance in the standard font it names `font_name` ("Helv", "TiRo"…) */
float tpz_free_text_width(TpzContext *ctx, const char *font_name, const char *text, size_t len);

#ifdef __cplusplus
}
#endif

#endif /* TPZ_MUPDF_SHIM_H */
