/* Trapezist's document core, without GTK: src/capi/capi.zig. Build with `zig build lib`.
 *
 * Threading. Each document has one document thread, which makes every call on it one at a
 * time, except:
 *   - tpz_version and tpz_is_pdf, safe from any thread;
 *   - rendering (tpz_render_page, tpz_render_thumbnail, tpz_render_error), from any thread with a render context
 *     of its own, made with tpz_render_context_new, alongside the document thread. A render
 *     that started before an edit may draw the page as it was: render it again. Page edits
 *     (tpz_delete_pages and the rest) renumber pages, so a render meanwhile may draw another
 *     page than meant, or fail with TPZ_OUT_OF_RANGE.
 * tpz_page_count and tpz_page_size change only with page edits, or their undo or redo; read
 * them on the document thread.
 * tpz_close runs on the document thread once every render has returned and every render
 * context is freed.
 *
 * Lists and strings that calls return come in one block each: free it with tpz_free. */

#ifndef TRAPEZIST_H
#define TRAPEZIST_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct tpz_document tpz_document;
typedef struct tpz_render_context tpz_render_context;

typedef enum {
    TPZ_OK = 0,
    TPZ_NEEDS_PASSWORD = 1,
    TPZ_OPEN_FAILED = 2,
    TPZ_OUT_OF_MEMORY = 3,
    TPZ_OUT_OF_RANGE = 4,
    TPZ_RENDER_FAILED = 5,
    TPZ_SAVE_FAILED = 6,
    TPZ_INVALID_ARGUMENT = 7,
    TPZ_EDIT_FAILED = 8,
    TPZ_READ_FAILED = 9,
    TPZ_NOT_PDF = 10,
} tpz_status;

/* RGBA8888, opaque; free with tpz_pixmap_free */
typedef struct {
    uint8_t *samples;
    size_t len;
    int32_t width;
    int32_t height;
    int32_t stride;
} tpz_pixmap;

/* A tile in device pixels from the page's top-left corner */
typedef struct {
    int32_t x, y, w, h;
} tpz_clip;

const char *tpz_version(void);
void tpz_free(void *p);

/* password may be NULL. err_buf, if not NULL, receives MuPDF's message on failure.
 * On Android, copy a content URI to a file first: reopening /proc/self/fd/N needs read
 * access to the file behind it, which apps lack for the media provider's files. */
tpz_status tpz_open(const char *path, const char *password, tpz_document **out_doc,
                    char *err_buf, size_t err_len);

/* Books' typefaces */
enum {
    TPZ_BOOK_FONT_ORIGINAL = 0, /* the book's own */
    TPZ_BOOK_FONT_SERIF = 1,
    TPZ_BOOK_FONT_SANS = 2,
    TPZ_BOOK_FONT_MONOSPACE = 3,
};

/* How to open; zero-initialize, then set what's needed */
typedef struct {
    const char *password;  /* NULL for none */
    float em;              /* reflowable documents' text size in points; 0: MuPDF's default */
    bool publisher_styles; /* reflowable documents' own stylesheets */
    int32_t book_font;     /* their typeface, over their own, as TPZ_BOOK_FONT_* */
    size_t max_store;      /* bytes MuPDF may cache; 0: 256 MB */
} tpz_open_options;

/* TPZ_NEEDS_PASSWORD when the password is missing or wrong */
tpz_status tpz_open_with_options(const char *path, const tpz_open_options *options,
                                 tpz_document **out_doc, char *err_buf, size_t err_len);
/* From memory, for when there is no file, as in a browser. data comes from malloc and is
 * the document's in every case, failure included: it frees it once closed. magic names
 * the format, as a file name or MIME type: "doc.pdf", "application/epub+zip". options
 * may be NULL. */
tpz_status tpz_open_memory(uint8_t *data, size_t len, const char *magic,
                           const tpz_open_options *options, tpz_document **out_doc,
                           char *err_buf, size_t err_len);
void tpz_close(tpz_document *doc);

/* MuPDF's message for the last failed call on doc; empty when there is none */
const char *tpz_last_error(const tpz_document *doc);

int32_t tpz_page_count(const tpz_document *doc);
bool tpz_is_pdf(const tpz_document *doc);
bool tpz_has_unsaved_changes(tpz_document *doc);
/* EPUB, FB2 and the like, laid out by MuPDF rather than with fixed pages */
bool tpz_is_reflowable(const tpz_document *doc);
/* key as MuPDF's: "format", "encryption", "info:Title", "info:Author"... Writes the value to
 * buf, NUL-terminated and cut to fit; false, with buf empty, if absent */
bool tpz_metadata(tpz_document *doc, const char *key, char *buf, size_t len);
/* A date's metadata, such as "info:CreationDate", in seconds since 1970; false if absent or not
 * a PDF date */
bool tpz_metadata_date(tpz_document *doc, const char *key, int64_t *seconds);
/* A PDF's "info:Title", "info:Author", "info:Subject", "info:Keywords", "info:Creator",
 * "info:Producer", or a date such as "info:CreationDate" as a PDF date, "D:20261209120000Z";
 * empty removes it. Not an undo step; saving writes it. */
tpz_status tpz_set_metadata(tpz_document *doc, const char *key, const char *value);

/* ---- Layers ----
 * A PDF's optional content as its layer list shows it, to show or hide; only rendering
 * changes, not the file. */
enum {
    TPZ_LAYER_LABEL = 0,    /* a heading, not a layer */
    TPZ_LAYER_CHECKBOX = 1,
    TPZ_LAYER_RADIO = 2,    /* one of a group, showing one at a time */
};

typedef struct {
    const char *text;
    int32_t depth;
    int32_t kind; /* TPZ_LAYER_* */
    bool shown;
    bool locked;  /* can't be changed */
} tpz_layer;

/* *out is one block for tpz_free, NULL when there are none */
tpz_status tpz_layers(tpz_document *doc, tpz_layer **out, int32_t *count);
/* As tapping its check box; every page draws anew */
tpz_status tpz_toggle_layer(tpz_document *doc, int32_t index);

/* In points, as displayed (page rotation applied) */
tpz_status tpz_page_size(const tpz_document *doc, int32_t page, float *width, float *height);

tpz_render_context *tpz_render_context_new(tpz_document *doc);
void tpz_render_context_free(tpz_render_context *ctx);

/* scale is pixels per point; rotation is clockwise, a multiple of 90; clip may be NULL
 * for the whole page */
tpz_status tpz_render_page(tpz_document *doc, tpz_render_context *ctx, int32_t page,
                           float scale, int32_t rotation, bool dark, const tpz_clip *clip,
                           tpz_pixmap *out);
/* The page fitted into width by height pixels, for thumbnails and covers; unlike
 * tpz_render_page, a page not drawn already isn't kept for drawing again */
tpz_status tpz_render_thumbnail(tpz_document *doc, tpz_render_context *ctx, int32_t page,
                                int32_t width, int32_t height, bool dark, tpz_pixmap *out);
void tpz_pixmap_free(tpz_pixmap *pix);
/* MuPDF's message for the last failed render on ctx's thread; may be empty */
const char *tpz_render_error(tpz_render_context *ctx);

/* ---- Navigation ---- */

typedef struct {
    const char *title; /* UTF-8 */
    int32_t page;      /* -1 for an item that goes nowhere */
    float y;           /* points from the page's top, as displayed */
    int32_t depth;
} tpz_outline_item;

/* The table of contents, depth first: an item's children follow it, one deeper. *out is
 * one block for tpz_free, NULL when there are none. */
tpz_status tpz_outline(tpz_document *doc, tpz_outline_item **out, int32_t *count);
/* Bookmarks: the outline of a PDF edited, each change one undo step, whose undo or redo
 * comes back as TPZ_CHANGED_OUTLINE. Items are numbered as tpz_outline lists them. */
enum {
    TPZ_BOOKMARK_MOVE_UP = 0,   /* before its previous sibling, children and all */
    TPZ_BOOKMARK_MOVE_DOWN = 1,
    TPZ_BOOKMARK_INDENT = 2,    /* the previous sibling's last child */
    TPZ_BOOKMARK_OUTDENT = 3,   /* after its parent, adopting its following siblings */
    TPZ_BOOKMARK_REMOVE = 4,    /* its children too */
    TPZ_BOOKMARK_RENAME = 5,
};
/* A bookmark to y points down page, in reading order beside the item before it; *index is
 * where it went */
tpz_status tpz_add_bookmark(tpz_document *doc, const char *title, int32_t page, float y, int32_t *index);
/* Whether the edit (TPZ_BOOKMARK_*) can be made to item index, as moving the first up can't */
bool tpz_can_edit_bookmark(tpz_document *doc, int32_t index, int32_t edit);
/* Edits item index; title only for TPZ_BOOKMARK_RENAME. *index is where it went, or where
 * the next one is when removed. TPZ_INVALID_ARGUMENT if the edit can't be made. */
tpz_status tpz_edit_bookmark(tpz_document *doc, int32_t index, int32_t edit, const char *title, int32_t *at);
/* Each page's label, as "iv" or "A-3", NULL for a page without one; *out is one block for
 * tpz_free, NULL when the document labels no pages */
tpz_status tpz_page_labels(tpz_document *doc, const char ***out, int32_t *count);

typedef struct {
    float x0, y0, x1, y1; /* in the page's points as displayed */
    int32_t page;         /* where it goes; -1 for a URI */
    float y;              /* points down that page */
    const char *uri;      /* UTF-8; NULL for a link within the document */
} tpz_link;

/* The links on page. *out is one block for tpz_free, NULL when there are none. */
tpz_status tpz_page_links(tpz_document *doc, int32_t page, tpz_link **out, int32_t *count);

/* ---- Search ---- */

typedef struct {
    float x0, y0, x1, y1;
} tpz_rect;

enum {
    TPZ_SEARCH_CASE_SENSITIVE = 1 << 0,
    TPZ_SEARCH_WHOLE_WORDS = 1 << 1,
    TPZ_SEARCH_IGNORE_ACCENTS = 1 << 2, /* "cafe" finds "café" */
    TPZ_SEARCH_REGEX = 1 << 3,
};

typedef struct {
    const tpz_rect *rects; /* one per line the match spans, in points as displayed */
    int32_t rect_count;
    const char *context;   /* UTF-8: the lines it spans, joined; NULL if unreadable */
    int32_t match_start;   /* the match, in bytes within context */
    int32_t match_len;
} tpz_search_match;

/* Where query (UTF-8) occurs on page, in reading order, with TPZ_SEARCH_* flags. *out is
 * one block for tpz_free, NULL when there are none. An empty query finds nothing; a
 * regular expression that doesn't compile is TPZ_INVALID_ARGUMENT. */
tpz_status tpz_search_page(tpz_document *doc, int32_t page, const char *query, uint32_t flags,
                           tpz_search_match **out, int32_t *count);
/* How many times query occurs on each of the n pages listed, into counts, in one call rather
 * than one a page; a page that can't be searched counts 0 */
tpz_status tpz_count_matches(tpz_document *doc, const char *query, uint32_t flags, const int32_t *pages, int32_t n,
                             int32_t *counts);

/* ---- Selection ---- */

/* Whether (x, y), in page's points as displayed, is on a line of text */
bool tpz_text_at(tpz_document *doc, int32_t page, float x, float y);

typedef enum {
    TPZ_SELECT_CHARS = 0,
    TPZ_SELECT_WORDS = 1,
    TPZ_SELECT_LINES = 2,
} tpz_select_mode;

/* Widens the selection from (ax, ay) to (bx, by), in place, to whole words or lines */
tpz_status tpz_snap_selection(tpz_document *doc, int32_t page, float *ax, float *ay, float *bx, float *by,
                              tpz_select_mode mode);
/* The text from (ax, ay) to (bx, by) in reading order, a rectangle per line of it. *out is
 * one block for tpz_free, NULL when it holds no text. */
tpz_status tpz_selection_rects(tpz_document *doc, int32_t page, float ax, float ay, float bx, float by,
                               tpz_rect **out, int32_t *count);
/* That text, as UTF-8 for tpz_free; NULL when there is none */
tpz_status tpz_selection_text(tpz_document *doc, int32_t page, float ax, float ay, float bx, float by,
                              char **out);

/* ---- Books ---- */

/* The first few words from y points down page, as UTF-8 for tpz_free, to find the place
 * again with tpz_find_near once a book is laid out anew; NULL if there are too few */
tpz_status tpz_words_from(tpz_document *doc, int32_t page, float y, char **out);
/* Where words are on the page nearest near: *page is -1 if nowhere near, else the page,
 * and *y the points down it */
tpz_status tpz_find_near(tpz_document *doc, const char *words, int32_t near, int32_t *page, float *y);

/* ---- Annotations ---- */

/* MuPDF's annotation subtypes, as tpz_annot.type gives them; those the apps know */
enum {
    TPZ_ANNOT_TEXT = 0, /* a note */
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
    TPZ_ANNOT_POPUP = 16,
    TPZ_ANNOT_FILE_ATTACHMENT = 17,
    TPZ_ANNOT_WIDGET = 21,
};

/* A widget's kind of form field */
enum {
    TPZ_WIDGET_NONE = 0,
    TPZ_WIDGET_TEXT = 1,
    TPZ_WIDGET_CHECKBOX = 2,
    TPZ_WIDGET_RADIO = 3,
    TPZ_WIDGET_OTHER = 4,
};

/* Free text's fonts, as tpz_annot.font gives them and tpz_add_free_text takes them */
enum {
    TPZ_FONT_SANS = 0,
    TPZ_FONT_SERIF = 1,
    TPZ_FONT_MONO = 2,
};

/* Text markup, as tpz_add_text_markup and tpz_remark take it */
enum {
    TPZ_MARKUP_HIGHLIGHT = 0,
    TPZ_MARKUP_STRIKE_OUT = 1,
    TPZ_MARKUP_UNDERLINE = 2,
    TPZ_MARKUP_SQUIGGLY = 3,
};

typedef struct {
    int32_t id;   /* its object number: which annotation the calls below take */
    int32_t type; /* TPZ_ANNOT_* */
    int32_t widget; /* TPZ_WIDGET_* */
    bool readonly;
    bool has_color; /* else color is a default */
    tpz_rect rect;  /* in points as displayed */
    float color[3]; /* RGB, 0 to 1 */
    float border_width; /* ink's and shapes' stroke, in points */
    float font_size;
    const char *contents; /* NULL for none */
    const char *author;   /* NULL for none */
    int64_t modified;     /* Unix seconds; 0 if unknown */
    int32_t in_reply_to;  /* the id a reply answers; 0 if it's not one */
    int32_t font;         /* free text's TPZ_FONT_* */
} tpz_annot;

/* The annotations on page, in the order they're drawn; one block, NULL when there are none */
tpz_status tpz_page_annots(tpz_document *doc, int32_t page, tpz_annot **out, int32_t *count);

/* The author new annotations get, for every document; NULL or empty for none */
void tpz_set_annot_author(const char *name);

/* Every edit below changes only the page it's given. A non-PDF gives TPZ_NOT_PDF. */

/* One annotation over the rects, one per line, as tpz_selection_rects gives them; *id is
 * the new annotation */
tpz_status tpz_add_text_markup(tpz_document *doc, int32_t page, int32_t kind, const tpz_rect *rects,
                               int32_t count, const float rgb[3], int32_t *id);
/* Makes markup another kind or color; *id may change */
tpz_status tpz_remark(tpz_document *doc, int32_t page, int32_t *id, int32_t kind, const float rgb[3]);
tpz_status tpz_delete_annot(tpz_document *doc, int32_t page, int32_t id);
/* A drawing of strokes: points holds x, y pairs, stroke_counts[i] of them in stroke i, and
 * point_count in all. A width under 0.2 becomes 2 points; an opacity of 0, opaque. */
tpz_status tpz_add_ink(tpz_document *doc, int32_t page, const int32_t *stroke_counts, int32_t strokes,
                       const float *points, int32_t point_count, float width, const float rgb[3],
                       float opacity, int32_t *id);
/* A new color, rgb NULL to keep it, and stroke width, 0 to keep it: ink's and shapes' */
tpz_status tpz_set_annot_style(tpz_document *doc, int32_t page, int32_t id, const float rgb[3],
                               float border_width);
/* A note with its icon's top-left corner at (x, y), kept on the page */
tpz_status tpz_add_note(tpz_document *doc, int32_t page, float x, float y, const float rgb[3],
                        const char *text, int32_t *id);
/* A note's text, or any annotation's comment */
tpz_status tpz_set_annot_contents(tpz_document *doc, int32_t page, int32_t id, const char *text);
/* A reply to annotation parent, answering its comment as other readers thread them: a
 * hidden note at its corner */
tpz_status tpz_add_reply(tpz_document *doc, int32_t page, int32_t parent, const char *text, int32_t *id);

/* Text written on the page, its box's top-left corner at (x, y), sized to the text in font
 * (TPZ_FONT_*) at font_size points, 1 to 300, and kept on the page; lines end at "\n" */
tpz_status tpz_add_free_text(tpz_document *doc, int32_t page, float x, float y, const char *text,
                             int32_t font, float font_size, const float rgb[3], int32_t *id);
/* Free text's text and style, its box sized to them anew from the same corner */
tpz_status tpz_update_free_text(tpz_document *doc, int32_t page, int32_t id, const char *text,
                                int32_t font, float font_size, const float rgb[3]);

/* A picture of a signature from the image file at path, fitted in the box at (x, y), max_w by
 * max_h, keeping its proportions */
tpz_status tpz_add_signature(tpz_document *doc, int32_t page, const char *path, float x, float y,
                             float max_w, float max_h, int32_t *id);
/* The same from an image file's len bytes at data, PNG or JPEG, which stay the caller's */
tpz_status tpz_add_signature_memory(tpz_document *doc, int32_t page, const uint8_t *data, size_t len,
                                    float x, float y, float max_w, float max_h, int32_t *id);
/* A picture from an image file's len bytes at data, PNG or JPEG, which stay the caller's, fitted
 * in the box at (x, y), max_w by max_h, keeping its proportions */
tpz_status tpz_add_image_stamp_memory(tpz_document *doc, int32_t page, const uint8_t *data, size_t len,
                                      float x, float y, float max_w, float max_h, int32_t *id);

/* Shapes, drawn with lines width points wide */
enum {
    TPZ_SHAPE_ARROW = 0,     /* from (ax, ay) to (bx, by) */
    TPZ_SHAPE_RECTANGLE = 1, /* in the box with those corners */
    TPZ_SHAPE_ELLIPSE = 2,   /* in that box */
};
tpz_status tpz_add_shape(tpz_document *doc, int32_t page, int32_t shape, float ax, float ay, float bx, float by,
                         const float rgb[3], float width, int32_t *id);

/* Redaction. A mark shows what will go, and only goes when applied; tpz_redact removes at
 * once. Text, images and drawing under the rects go, as tpz_selection_rects gives them or
 * any boxes. rgb covers the area, NULL for black; text is drawn on it, such as "REDACTED",
 * NULL or empty for none. */
tpz_status tpz_add_redaction(tpz_document *doc, int32_t page, const tpz_rect *rects, int32_t count, const float rgb[3],
                             const char *text, int32_t *id);
tpz_status tpz_redact(tpz_document *doc, int32_t page, const tpz_rect *rects, int32_t count, const float rgb[3],
                      const char *text);
bool tpz_has_redactions(tpz_document *doc);
/* Every mark, on every page, as one undo step; *pages is how many changed. Saving then
 * writes the whole file, so nothing removed stays in it. */
tpz_status tpz_apply_redactions(tpz_document *doc, int32_t *pages);

/* Moves, scales or turns an annotation by the matrix m = {a, b, c, d, e, f}, which takes a
 * point (x, y) to (a x + c y + e, b x + d y + f) in page points; a drawing's lines get
 * border_scale times as wide */
tpz_status tpz_transform_annot(tpz_document *doc, int32_t page, int32_t id, const float m[6],
                               float border_scale);

/* Form fields, whose tpz_annot.contents is their value. Checks or unchecks a checkbox, or
 * chooses a radio button, which unchooses the others in its group: on any page. */
tpz_status tpz_toggle_widget(tpz_document *doc, int32_t page, int32_t id);
tpz_status tpz_set_text_widget_value(tpz_document *doc, int32_t page, int32_t id, const char *text);

/* ---- Tools ----
 * A new PDF from a PDF file, as the desktop's tools write them: mended, compressed,
 * flattened, protected or unprotected. The open document isn't involved: save it first for
 * its changes to count. Any thread; each call makes its own context. */

/* How much to compress, each level smaller than the one before */
enum {
    TPZ_COMPRESS_NONE = 0,     /* only what any rewrite does: unused objects dropped */
    TPZ_COMPRESS_LOSSLESS = 1, /* pages look the same */
    TPZ_COMPRESS_BALANCED = 2, /* images at 150 dpi */
    TPZ_COMPRESS_SMALLEST = 3, /* images at 100 dpi, in lower quality */
};

/* What becomes of the password */
enum {
    TPZ_PASSWORD_KEEP = 0,
    TPZ_PASSWORD_REMOVE = 1,
    TPZ_PASSWORD_SET = 2, /* AES-256, with user_password, owner_password and the deny_ flags */
};

/* All zero keeps the PDF as it is, rewritten, which mends what MuPDF can */
typedef struct {
    int32_t compress;    /* TPZ_COMPRESS_* */
    bool flatten_annots; /* annotations become page content, no longer editable */
    bool flatten_fields; /* form fields too */
    bool redraw_fields;  /* form fields' looks made anew from their values */
    int32_t password;    /* TPZ_PASSWORD_*; changing it needs the owner's password to open */
    const char *user_password;  /* needed to open; NULL or empty for none */
    const char *owner_password; /* lifts restrictions; NULL or empty: the user password */
    bool deny_print;     /* advisory, as readers that cooperate keep it */
    bool deny_copy;
    bool deny_edit;      /* annotating, filling forms and changing pages */
} tpz_rewrite_options;

/* From the PDF at src, opened with password (NULL for none), to dst, which may be src:
 * written beside it, then moved over it. On failure, MuPDF's message in err. */
tpz_status tpz_rewrite(const char *src, const char *password, const char *dst, const tpz_rewrite_options *opts,
                       char *err, size_t err_len);
/* The same from a PDF file's len bytes at data, which stay the caller's, to *out, *out_len
 * bytes for tpz_free */
tpz_status tpz_rewrite_memory(const uint8_t *data, size_t len, const char *password, const tpz_rewrite_options *opts,
                              uint8_t **out, size_t *out_len, char *err, size_t err_len);

/* ---- Pages ----
 * PDFs only. Each edit is one undo step, whose undo or redo comes back as TPZ_CHANGED_PAGES.
 * Lists of pages hold each page once, at most. */

/* At least one page must stay */
tpz_status tpz_delete_pages(tpz_document *doc, const int32_t *pages, int32_t count);
/* The pages, in the order given, go before page `before` as numbered now; the page count
 * puts them last */
tpz_status tpz_move_pages(tpz_document *doc, const int32_t *pages, int32_t count, int32_t before);
/* degrees clockwise, a multiple of 90 */
tpz_status tpz_rotate_pages(tpz_document *doc, const int32_t *pages, int32_t count, int32_t degrees);
/* Crops pages to their content, margin points around it, blank pages left alone; with
 * same_size, one box for them all. Without to_content, margin points in from the pages'
 * edges, and 0 shows the full pages again. */
tpz_status tpz_crop_pages(tpz_document *doc, const int32_t *pages, int32_t count, float margin, bool to_content,
                          bool same_size);
/* For each of the page_count pages, whether it's cropped; *out for tpz_free */
tpz_status tpz_cropped_pages(tpz_document *doc, bool **out);
/* Every page of the PDF at path before page `at`, which may be the page count; *inserted is
 * how many */
tpz_status tpz_insert_file(tpz_document *doc, int32_t at, const char *path, int32_t *inserted);
/* The pages, in the order given, written to a new PDF at path; the document stays as it is */
tpz_status tpz_extract_pages(tpz_document *doc, const int32_t *pages, int32_t count, const char *path);
/* The same from and to memory, for when there are no files: a PDF file's len bytes at data,
 * which stay the caller's; the new PDF in *out, *len bytes, for tpz_free */
tpz_status tpz_insert_memory(tpz_document *doc, int32_t at, const uint8_t *data, size_t len,
                             int32_t *inserted);
tpz_status tpz_extract_pages_memory(tpz_document *doc, const int32_t *pages, int32_t count,
                                    uint8_t **out, size_t *len);

/* What an undo or a redo changed */
typedef enum {
    TPZ_CHANGED_PAGE = 0, /* the page in tpz_changed.page */
    TPZ_CHANGED_ANY = 1,  /* any page */
    TPZ_CHANGED_PAGES = 2, /* the pages themselves: their count, order or sizes */
    TPZ_CHANGED_OUTLINE = 3,
} tpz_changed_kind;

typedef struct {
    int32_t kind; /* tpz_changed_kind */
    int32_t page; /* -1 unless kind is TPZ_CHANGED_PAGE */
} tpz_changed;

bool tpz_can_undo(tpz_document *doc);
bool tpz_can_redo(tpz_document *doc);
/* TPZ_INVALID_ARGUMENT when there's nothing to undo or redo */
tpz_status tpz_undo(tpz_document *doc, tpz_changed *out);
tpz_status tpz_redo(tpz_document *doc, tpz_changed *out);

/* ---- Saving ---- */

/* Whether tpz_save may append the changes to the file opened, rather than write it anew */
bool tpz_can_save_incrementally(tpz_document *doc);
/* An incremental save must go to the file that was opened. A full save to it would write
 * over what the document reads: save elsewhere, then replace the file and open it again. */
tpz_status tpz_save(tpz_document *doc, const char *path, bool incremental);
/* The document as a PDF file in *out, *len bytes; free it with tpz_free. incremental
 * needs a document from tpz_open_memory, and gives the bytes it was opened from followed
 * by the changes. Open the result to save again. */
tpz_status tpz_save_memory(tpz_document *doc, bool incremental, uint8_t **out, size_t *len);

#ifdef __cplusplus
}
#endif

#endif
