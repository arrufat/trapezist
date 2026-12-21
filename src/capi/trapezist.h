/* Trapezist C API (built without GTK via `zig build lib`).
 *
 * Threading:
 *   - Each tpz_document belongs to one document thread (one call at a time).
 *   - tpz_version, tpz_is_pdf, tpz_task_stop, tpz_task_progress, and standalone file tools
 *     are safe from any thread.
 *   - Rendering (tpz_render_page, tpz_render_thumbnail, tpz_render_error) may run on any
 *     thread with its own tpz_render_context. Page edits renumber pages; concurrent renders
 *     may draw a stale page or return TPZ_OUT_OF_RANGE.
 *   - Free all render contexts before calling tpz_close.
 *
 * Memory:
 *   - Output lists, structs, strings, and byte buffers are returned in one allocation each;
 *     free them with tpz_free (NULL is safe). Pixmaps are freed with tpz_pixmap_free. */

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
typedef struct tpz_task tpz_task;
typedef struct tpz_split tpz_split;
typedef struct tpz_comparison tpz_comparison;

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

typedef struct {
    float x0, y0, x1, y1;
} tpz_rect;

/* Tile in device pixels from the page's top-left corner */
typedef struct {
    int32_t x, y, w, h;
} tpz_clip;

/* RGBA8888, not premultiplied, opaque; free with tpz_pixmap_free */
typedef struct {
    uint8_t *samples;
    size_t len;
    int32_t width;
    int32_t height;
    int32_t stride;
} tpz_pixmap;

/* Input PDF: file at path, or len bytes at data (caller-owned) when path is NULL */
typedef struct {
    const char *path;
    const uint8_t *data;
    size_t len;
    const char *password;
} tpz_source;

/* Output target: atomic write to path, or malloc buffer in data/len (for tpz_free) when path is NULL */
typedef struct {
    uint8_t *data;
    size_t len;
    const char *path;
} tpz_dest;

/* ---- Capabilities & Memory ---- */

const char *tpz_version(void);
bool tpz_ocr_available(void);
bool tpz_signing_available(void);
bool tpz_recolor_available(void);
void tpz_free(void *p);

/* ---- Document Lifecycle, Metadata, Undo & Saving ---- */

enum {
    TPZ_BOOK_FONT_ORIGINAL = 0,
    TPZ_BOOK_FONT_SERIF = 1,
    TPZ_BOOK_FONT_SANS = 2,
    TPZ_BOOK_FONT_MONOSPACE = 3,
};

/* Pass NULL to tpz_open_* for defaults: em=0 (MuPDF default), publisher_styles=true,
 * book_font=TPZ_BOOK_FONT_ORIGINAL, max_store=0 (256 MB). When passing a struct, set
 * publisher_styles explicitly. */
typedef struct {
    const char *password;
    float em;
    bool publisher_styles;
    int32_t book_font;
    size_t max_store;
} tpz_open_options;

/* On Android, copy content URIs to a file first: /proc/self/fd/N cannot be reopened. */
tpz_status tpz_open_with_options(const char *path, const tpz_open_options *options,
                                 tpz_document **out_doc, char *err_buf, size_t err_len);
/* Takes ownership of malloc-allocated data on both success and failure. magic is a filename
 * or MIME type (e.g. "doc.pdf", "application/epub+zip"). */
tpz_status tpz_open_memory(uint8_t *data, size_t len, const char *magic,
                           const tpz_open_options *options, tpz_document **out_doc,
                           char *err_buf, size_t err_len);
void tpz_close(tpz_document *doc);

const char *tpz_last_error(const tpz_document *doc);
int32_t tpz_page_count(const tpz_document *doc);
bool tpz_is_pdf(const tpz_document *doc);
bool tpz_is_reflowable(const tpz_document *doc);
bool tpz_needs_repair(tpz_document *doc);
/* Displayed page size in points (rotation applied) */
tpz_status tpz_page_size(const tpz_document *doc, int32_t page, float *width, float *height);

/* key: MuPDF metadata key ("format", "encryption", "info:Title", ...). Returns false if absent. */
bool tpz_metadata(tpz_document *doc, const char *key, char *buf, size_t len);
/* Date metadata as Unix seconds; returns false if absent or not a PDF date. */
bool tpz_metadata_date(tpz_document *doc, const char *key, int64_t *seconds);
/* key must start with "info:". Empty value removes the entry. Not an undo step. */
tpz_status tpz_set_metadata(tpz_document *doc, const char *key, const char *value);
tpz_status tpz_set_metadata_date(tpz_document *doc, const char *key, bool clear, int64_t seconds);

typedef enum {
    TPZ_CHANGED_PAGE = 0,
    TPZ_CHANGED_ANY = 1,
    TPZ_CHANGED_PAGES = 2,
    TPZ_CHANGED_OUTLINE = 3,
} tpz_changed_kind;

typedef struct {
    int32_t kind; /* tpz_changed_kind */
    int32_t page; /* -1 unless kind == TPZ_CHANGED_PAGE */
} tpz_changed;

bool tpz_can_undo(tpz_document *doc);
bool tpz_can_redo(tpz_document *doc);
tpz_status tpz_undo(tpz_document *doc, tpz_changed *out);
tpz_status tpz_redo(tpz_document *doc, tpz_changed *out);

bool tpz_can_save_incrementally(tpz_document *doc);
/* Incremental saves must target the opened file; full saves must target a different path. */
tpz_status tpz_save(tpz_document *doc, const char *path, bool incremental);
/* incremental requires a document opened via tpz_open_memory. */
tpz_status tpz_save_memory(tpz_document *doc, bool incremental, uint8_t **out, size_t *len);

/* ---- Rendering ---- */

tpz_render_context *tpz_render_context_new(tpz_document *doc);
void tpz_render_context_free(tpz_render_context *ctx);
/* scale: pixels per point; rotation: clockwise multiple of 90; clip: NULL for full page */
tpz_status tpz_render_page(tpz_document *doc, tpz_render_context *ctx, int32_t page,
                           float scale, int32_t rotation, bool dark, const tpz_clip *clip,
                           tpz_pixmap *out);
/* Fits page into width x height pixels without caching a display list */
tpz_status tpz_render_thumbnail(tpz_document *doc, tpz_render_context *ctx, int32_t page,
                                int32_t width, int32_t height, bool dark, tpz_pixmap *out);
void tpz_pixmap_free(tpz_pixmap *pix);
const char *tpz_render_error(tpz_render_context *ctx);
tpz_status tpz_render_area_png(tpz_document *doc, int32_t page, float x0, float y0,
                               float x1, float y1, float scale, uint8_t **out, size_t *len);

/* ---- Navigation, Search, Selection & Inspection ---- */

typedef struct {
    const char *title;
    int32_t page; /* -1 if none */
    float y;      /* points from displayed page top */
    int32_t depth;
} tpz_outline_item;

enum {
    TPZ_BOOKMARK_MOVE_UP = 0,
    TPZ_BOOKMARK_MOVE_DOWN = 1,
    TPZ_BOOKMARK_INDENT = 2,
    TPZ_BOOKMARK_OUTDENT = 3,
    TPZ_BOOKMARK_REMOVE = 4,
    TPZ_BOOKMARK_RENAME = 5,
};

tpz_status tpz_outline(tpz_document *doc, tpz_outline_item **out, int32_t *count);
tpz_status tpz_add_bookmark(tpz_document *doc, const char *title, int32_t page, float y, int32_t *index);
bool tpz_can_edit_bookmark(tpz_document *doc, int32_t index, int32_t edit);
tpz_status tpz_edit_bookmark(tpz_document *doc, int32_t index, int32_t edit, const char *title, int32_t *at);
tpz_status tpz_page_labels(tpz_document *doc, const char ***out, int32_t *count);

typedef struct {
    float x0, y0, x1, y1;
    int32_t page;    /* -1 for URI */
    float y;
    const char *uri; /* NULL for internal link */
} tpz_link;

tpz_status tpz_page_links(tpz_document *doc, int32_t page, tpz_link **out, int32_t *count);

enum {
    TPZ_SEARCH_CASE_SENSITIVE = 1 << 0,
    TPZ_SEARCH_WHOLE_WORDS = 1 << 1,
    TPZ_SEARCH_IGNORE_ACCENTS = 1 << 2,
    TPZ_SEARCH_REGEX = 1 << 3,
};

typedef struct {
    const tpz_rect *rects;
    int32_t rect_count;
    const char *context; /* NULL if unreadable */
    int32_t match_start; /* byte offset in context */
    int32_t match_len;   /* byte length in context */
} tpz_search_match;

tpz_status tpz_search_page(tpz_document *doc, int32_t page, const char *query, uint32_t flags,
                           tpz_search_match **out, int32_t *count);
tpz_status tpz_count_matches(tpz_document *doc, const char *query, uint32_t flags,
                             const int32_t *pages, int32_t n, int32_t *counts);

typedef enum {
    TPZ_SELECT_CHARS = 0,
    TPZ_SELECT_WORDS = 1,
    TPZ_SELECT_LINES = 2,
} tpz_select_mode;

bool tpz_text_at(tpz_document *doc, int32_t page, float x, float y);
tpz_status tpz_snap_selection(tpz_document *doc, int32_t page, float *ax, float *ay, float *bx, float *by,
                              tpz_select_mode mode);
tpz_status tpz_selection_rects(tpz_document *doc, int32_t page, float ax, float ay, float bx, float by,
                               tpz_rect **out, int32_t *count);
tpz_status tpz_selection_text(tpz_document *doc, int32_t page, float ax, float ay, float bx, float by,
                              char **out);
tpz_status tpz_words_from(tpz_document *doc, int32_t page, float y, char **out);
tpz_status tpz_find_near(tpz_document *doc, const char *words, int32_t near, int32_t *page, float *y);

enum {
    TPZ_LAYER_LABEL = 0,
    TPZ_LAYER_CHECKBOX = 1,
    TPZ_LAYER_RADIO = 2,
};

typedef struct {
    const char *text;
    int32_t depth;
    int32_t kind; /* TPZ_LAYER_* */
    bool shown;
    bool locked;
} tpz_layer;

tpz_status tpz_layers(tpz_document *doc, tpz_layer **out, int32_t *count);
tpz_status tpz_toggle_layer(tpz_document *doc, int32_t index);

tpz_status tpz_table_at(tpz_document *doc, int32_t page, float x, float y, bool csv, char **out);
bool tpz_image_at(tpz_document *doc, int32_t page, float x, float y);
tpz_status tpz_extract_image(tpz_document *doc, int32_t page, float x, float y,
                             uint8_t **out, size_t *len, bool *is_jpeg);

typedef struct {
    const char *name;
    const char *type;
    bool embedded;
    bool subset;
} tpz_font_info;

tpz_status tpz_fonts(tpz_document *doc, tpz_font_info **out, int32_t *count);

/* Document-level (page == -1) and page-level attachments */
typedef struct {
    int64_t size; /* -1 if unknown */
    const char *name;
    int32_t page;
    int32_t index_or_obj_num;
} tpz_attachment;

tpz_status tpz_attachments(tpz_document *doc, tpz_attachment **out, int32_t *count);
tpz_status tpz_attachment_data(tpz_document *doc, int32_t page, int32_t index_or_obj_num,
                               uint8_t **out, size_t *len);
tpz_status tpz_add_attachment(tpz_document *doc, const char *name, const uint8_t *data, size_t len);
tpz_status tpz_add_attachment_icon(tpz_document *doc, int32_t page, float x, float y,
                                   const char *name, const uint8_t *data, size_t len, int32_t *id);
tpz_status tpz_remove_attachment(tpz_document *doc, int32_t page, int32_t index_or_obj_num);

enum {
    TPZ_SIG_UNCHECKED = 0,
    TPZ_SIG_BROKEN = 1,
    TPZ_SIG_REVOKED = 2,
    TPZ_SIG_TRUSTED = 3,
    TPZ_SIG_UNTRUSTED = 4,
    TPZ_SIG_SELF_SIGNED = 5,
    TPZ_SIG_EXPIRED = 6,
    TPZ_SIG_NOT_YET_VALID = 7,
    TPZ_SIG_INVALID_CHAIN = 8,
};

enum {
    TPZ_SIG_SEVERITY_NONE = 0,
    TPZ_SIG_SEVERITY_GOOD = 1,
    TPZ_SIG_SEVERITY_WARNING = 2,
    TPZ_SIG_SEVERITY_BAD = 3,
};

enum {
    TPZ_SIG_TIMESTAMP_NONE = 0,
    TPZ_SIG_TIMESTAMP_HOLDS = 1,
    TPZ_SIG_TIMESTAMP_UNTRUSTED = 2,
};

enum {
    TPZ_SIG_REVOCATION_NONE = 0,
    TPZ_SIG_REVOCATION_REVOKED_AFTER = 1,
    TPZ_SIG_REVOCATION_STORED = 2,
    TPZ_SIG_REVOCATION_GOOD = 3,
    TPZ_SIG_REVOCATION_UNKNOWN = 4,
    TPZ_SIG_REVOCATION_UNCHECKED = 5,
};

enum {
    TPZ_SIG_CHANGE_NONE = 0,
    TPZ_SIG_CHANGE_UNCHANGED = 1,
    TPZ_SIG_CHANGE_CHANGED = 2,
};

typedef struct {
    int64_t date;
    int64_t timestamp_time;
    int64_t revoked_at;
    const char *signer;
    const char *issuer;
    const char *reason;
    const char *location;
    const char *timestamp_server;
    int32_t page; /* -1 if invisible */
    int32_t obj_num;
    int32_t verdict;    /* TPZ_SIG_* */
    int32_t severity;   /* TPZ_SIG_SEVERITY_* */
    int32_t timestamp;  /* TPZ_SIG_TIMESTAMP_* */
    int32_t revocation; /* TPZ_SIG_REVOCATION_* */
    int32_t changed;    /* TPZ_SIG_CHANGE_* */
    bool removable;
} tpz_signature;

tpz_status tpz_signatures(tpz_document *doc, tpz_signature **out, int32_t *count);
tpz_status tpz_list_signatures(tpz_document *doc, tpz_signature **out, int32_t *count);
tpz_status tpz_check_signatures(const char *path, const char *password, tpz_signature **out,
                                int32_t *count);

/* ---- Annotations & Redaction ---- */

/* Values match MuPDF's pdf_annot_type */
enum {
    TPZ_ANNOT_TEXT = 0,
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

enum {
    TPZ_WIDGET_NONE = 0,
    TPZ_WIDGET_TEXT = 1,
    TPZ_WIDGET_CHECKBOX = 2,
    TPZ_WIDGET_RADIO = 3,
    TPZ_WIDGET_OTHER = 4,
    TPZ_WIDGET_CHOICE = 5,
    TPZ_WIDGET_SIGNATURE = 6,
    TPZ_WIDGET_SIGNED = 7,
};

enum {
    TPZ_FONT_SANS = 0,
    TPZ_FONT_SERIF = 1,
    TPZ_FONT_MONO = 2,
};

enum {
    TPZ_MARKUP_HIGHLIGHT = 0,
    TPZ_MARKUP_STRIKE_OUT = 1,
    TPZ_MARKUP_UNDERLINE = 2,
    TPZ_MARKUP_SQUIGGLY = 3,
};

enum {
    TPZ_SHAPE_ARROW = 0,
    TPZ_SHAPE_RECTANGLE = 1,
    TPZ_SHAPE_ELLIPSE = 2,
};

typedef struct {
    int32_t id;
    int32_t type;   /* TPZ_ANNOT_* */
    int32_t widget; /* TPZ_WIDGET_* */
    bool readonly;
    bool has_color;
    tpz_rect rect;
    float color[3];
    float border_width;
    float font_size;
    const char *contents; /* NULL if none */
    const char *author;   /* NULL if none */
    int64_t modified;     /* Unix seconds; 0 if unknown */
    int32_t in_reply_to;  /* parent id; 0 if not a reply */
    int32_t font;         /* TPZ_FONT_* */
} tpz_annot;

tpz_status tpz_page_annots(tpz_document *doc, int32_t page, tpz_annot **out, int32_t *count);
void tpz_set_annot_author(const char *name);
tpz_status tpz_add_text_markup(tpz_document *doc, int32_t page, int32_t kind, const tpz_rect *rects,
                               int32_t count, const float rgb[3], int32_t *id);
tpz_status tpz_remark(tpz_document *doc, int32_t page, int32_t *id, int32_t kind, const float rgb[3]);
tpz_status tpz_delete_annot(tpz_document *doc, int32_t page, int32_t id);
tpz_status tpz_add_ink(tpz_document *doc, int32_t page, const int32_t *stroke_counts, int32_t strokes,
                       const float *points, int32_t point_count, float width, const float rgb[3],
                       float opacity, int32_t *id);
tpz_status tpz_set_annot_style(tpz_document *doc, int32_t page, int32_t id, const float rgb[3],
                               float border_width);
tpz_status tpz_add_note(tpz_document *doc, int32_t page, float x, float y, const float rgb[3],
                        const char *text, int32_t *id);
tpz_status tpz_set_annot_contents(tpz_document *doc, int32_t page, int32_t id, const char *text);
tpz_status tpz_add_reply(tpz_document *doc, int32_t page, int32_t parent, const char *text, int32_t *id);
tpz_status tpz_add_free_text(tpz_document *doc, int32_t page, float x, float y, const char *text,
                             int32_t font, float font_size, const float rgb[3], int32_t *id);
tpz_status tpz_update_free_text(tpz_document *doc, int32_t page, int32_t id, const char *text,
                                int32_t font, float font_size, const float rgb[3]);
tpz_status tpz_add_signature(tpz_document *doc, int32_t page, const char *path, float x, float y,
                             float max_w, float max_h, const float *ink, int32_t *id);
tpz_status tpz_add_signature_memory(tpz_document *doc, int32_t page, const uint8_t *data, size_t len,
                                    float x, float y, float max_w, float max_h, const float *ink,
                                    int32_t *id);
tpz_status tpz_add_image_stamp_memory(tpz_document *doc, int32_t page, const uint8_t *data, size_t len,
                                      float x, float y, float max_w, float max_h, int32_t *id);
tpz_status tpz_set_stamp_image_memory(tpz_document *doc, int32_t page, int32_t id,
                                      const uint8_t *data, size_t len);
tpz_status tpz_add_shape(tpz_document *doc, int32_t page, int32_t shape, float ax, float ay, float bx, float by,
                         const float rgb[3], float width, int32_t *id);
tpz_status tpz_add_polygon(tpz_document *doc, int32_t page, const float *points, int32_t point_count,
                           const float rgb[3], float width, int32_t *id);
tpz_status tpz_add_caret(tpz_document *doc, int32_t page, float x0, float y0, float x1, float y1,
                         const float rgb[3], const char *text, int32_t *id);
tpz_status tpz_add_redaction_ex(tpz_document *doc, int32_t page, const tpz_rect *rects, int32_t count,
                                const float rgb[3], const char *text, bool repeat, int32_t *id);
tpz_status tpz_set_overlay_text(tpz_document *doc, int32_t page, int32_t id, const char *text);
tpz_status tpz_overlay_text(tpz_document *doc, int32_t page, int32_t id, char **out);
tpz_status tpz_set_overlay_repeat(tpz_document *doc, int32_t page, int32_t id, bool repeat);
bool tpz_overlay_repeats(tpz_document *doc, int32_t page, int32_t id);
bool tpz_has_redactions(tpz_document *doc);
tpz_status tpz_apply_redactions(tpz_document *doc, int32_t *pages);
/* Affine matrix m = {a, b, c, d, e, f} in page points */
tpz_status tpz_transform_annot(tpz_document *doc, int32_t page, int32_t id, const float m[6],
                               float border_scale);
tpz_status tpz_copy_annot(tpz_document *doc, int32_t page, int32_t id, uint8_t **out, size_t *len);
tpz_status tpz_paste_annot(tpz_document *doc, int32_t page, const uint8_t *data, size_t len,
                           bool has_pos, float x, float y, int32_t *id);
tpz_status tpz_add_links(tpz_document *doc, int32_t page, const tpz_rect *rects, int32_t count,
                         const char *uri);

/* ---- Form Fields & Form Data ---- */

enum {
    TPZ_FIELD_TEXT = 0,
    TPZ_FIELD_CHECKBOX = 1,
    TPZ_FIELD_RADIO = 2,
    TPZ_FIELD_DROPDOWN = 3,
    TPZ_FIELD_SIGNATURE = 4,
};

enum {
    TPZ_FORM_DATA_FDF = 0,
    TPZ_FORM_DATA_XFDF = 1,
};

typedef struct {
    const char *label;
    const char *export_value;
} tpz_choice_option;

typedef struct {
    const char *name;
    const char *tooltip;
    const char *value;
    const tpz_choice_option *options;
    int32_t option_count;
    bool read_only;
    bool required;
    bool multiline;
} tpz_field_props;

tpz_status tpz_toggle_widget(tpz_document *doc, int32_t page, int32_t id);
tpz_status tpz_set_text_widget_value(tpz_document *doc, int32_t page, int32_t id, const char *text);
/* join > 0 adds a radio button to the group of radio button join */
tpz_status tpz_add_field(tpz_document *doc, int32_t page, int32_t kind, float x0, float y0,
                         float x1, float y1, int32_t join, int32_t *id);
tpz_status tpz_field_props(tpz_document *doc, int32_t page, int32_t id, tpz_field_props **out);
tpz_status tpz_set_field_props(tpz_document *doc, int32_t page, int32_t id,
                               const tpz_field_props *props, bool has_options);
bool tpz_has_form_fields(tpz_document *doc);
tpz_status tpz_export_form_data(tpz_document *doc, int32_t format, const char *pdf_name,
                                uint8_t **out, size_t *len);
tpz_status tpz_import_form_data(tpz_document *doc, const uint8_t *data, size_t len, int32_t *filled);

/* ---- Inline Text Editing & Fonts ---- */

typedef struct {
    float left, right, pitch;
    int32_t alignment; /* 0 left, 1 center, 2 right, 3 justify */
} tpz_wrap;

/* In tpz_replace_text: -1 or false keeps each character's existing value; has_highlight 0 clears. */
typedef struct {
    int32_t start, len; /* code point offsets */
    int32_t family;     /* TPZ_FONT_*; -1 to keep */
    const char *family_name;
    float size;         /* points; 0 to keep */
    float rgb[3];
    float highlight[3];
    int8_t bold, italic, underline, strikethrough;
    bool has_rgb;
    int8_t has_highlight;
    int32_t document_font; /* PDF font object id; 0 if none */
} tpz_style_run;

typedef struct {
    float x0, y0, x1, y1;
    float origin_x, origin_y;
    const char *text;
    float font_size;
    bool recognized;
    bool wrapped;
    tpz_rect band;
    tpz_wrap wrap;
    int32_t family;
    float rgb[3];
    bool bold, italic;
    const tpz_style_run *runs;
    int32_t n_runs;
    float spacing; /* baseline pitch in ems */
} tpz_text_block;

typedef struct {
    const char *name;
    const char *path;
} tpz_font_family;

typedef struct {
    int32_t id;
    const char *name;
    const char *family_name;
    int32_t family; /* TPZ_FONT_* */
    bool bold, italic;
    bool has_file;
} tpz_document_font;

typedef struct {
    const char *name;
    int32_t family; /* TPZ_FONT_* */
    const tpz_document_font *faces;
    int32_t n_faces;
} tpz_document_family;

tpz_status tpz_text_block_at(tpz_document *doc, int32_t page, float x, float y, tpz_text_block **out);
tpz_status tpz_replace_text(tpz_document *doc, int32_t page, const tpz_rect *remove,
                            const char *text, float origin_x, float origin_y,
                            const tpz_wrap *wrap, int32_t alignment, float spacing,
                            const tpz_style_run *runs, int32_t n_runs, bool recognized,
                            bool *overflows);
/* Reports first run that would embed an installed font whole (-1 if none) and estimated byte cost. */
tpz_status tpz_retype_whole_font(tpz_document *doc, const char *text, const tpz_style_run *runs,
                                 int32_t n_runs, int32_t *run, int64_t *bytes);
tpz_status tpz_font_families(tpz_font_family **out, int32_t *n_out);
tpz_status tpz_document_families(tpz_document *doc, tpz_document_family **out, int32_t *n_out);
tpz_status tpz_document_font_file(tpz_document *doc, int32_t id, uint8_t **out, size_t *len);

/* ---- Pages & Page Numbering ---- */

enum {
    TPZ_NUMBER_DECIMAL = 0,
    TPZ_NUMBER_ROMAN_UPPER = 1,
    TPZ_NUMBER_ROMAN_LOWER = 2,
    TPZ_NUMBER_LETTERS_UPPER = 3,
    TPZ_NUMBER_LETTERS_LOWER = 4,
    TPZ_NUMBER_NONE = 5,
};

typedef struct {
    int32_t first_page;
    int32_t style;
    const char *prefix;
    int32_t start;
} tpz_page_numbering;

tpz_status tpz_delete_pages(tpz_document *doc, const int32_t *pages, int32_t count);
tpz_status tpz_move_pages(tpz_document *doc, const int32_t *pages, int32_t count, int32_t before);
tpz_status tpz_rotate_pages(tpz_document *doc, const int32_t *pages, int32_t count, int32_t degrees);
tpz_status tpz_crop_pages(tpz_document *doc, const int32_t *pages, int32_t count, float margin,
                          bool to_content, bool same_size);
tpz_status tpz_cropped_pages(tpz_document *doc, bool **out);
tpz_status tpz_insert_file(tpz_document *doc, int32_t at, const char *path, int32_t *inserted);
tpz_status tpz_insert_memory(tpz_document *doc, int32_t at, const uint8_t *data, size_t len,
                             int32_t *inserted);
tpz_status tpz_extract_pages(tpz_document *doc, const int32_t *pages, int32_t count, const char *path);
tpz_status tpz_extract_pages_memory(tpz_document *doc, const int32_t *pages, int32_t count,
                                    uint8_t **out, size_t *len);
tpz_status tpz_insert_blank_page(tpz_document *doc, int32_t at, float width, float height);
tpz_status tpz_page_numbering(tpz_document *doc, int32_t page, tpz_page_numbering **out);
tpz_status tpz_set_page_numbering(tpz_document *doc, int32_t page, int32_t style,
                                  const char *prefix, int32_t start);
tpz_status tpz_remove_page_numbering(tpz_document *doc, int32_t page);

/* ---- Tools: OCR, Signing, Rewrite, Merge, Split, Export, Compare ---- */

tpz_status tpz_ocr_languages(const char ***out, int32_t *count);
bool tpz_has_recognized_text(tpz_document *doc);
tpz_task *tpz_task_new(void);
void tpz_task_free(tpz_task *task);
void tpz_task_stop(tpz_task *task);
void tpz_task_progress(const tpz_task *task, int32_t *done, int32_t *total);
/* pages == NULL && count == 0 processes all pages */
tpz_status tpz_recognize_pages(tpz_document *doc, const int32_t *pages, int32_t count,
                               const char *language, bool skip_text, tpz_task *task,
                               int32_t *recognized);
tpz_status tpz_remove_recognized_text(tpz_document *doc, const int32_t *pages, int32_t count,
                                      int32_t *removed);

tpz_status tpz_sign_document(const char *src, const char *password, const uint8_t *cert_bytes,
                             size_t cert_len, const char *cert_password, const char *reason,
                             const char *location, const char *dst, char *err, size_t err_len);
tpz_status tpz_remove_latest_signature(const tpz_source *src, tpz_dest *dst, char *err, size_t err_len);
tpz_status tpz_is_unrestricted(const tpz_source *src, bool *out);

enum {
    TPZ_COMPRESS_NONE = 0,
    TPZ_COMPRESS_LOSSLESS = 1,
    TPZ_COMPRESS_BALANCED = 2,
    TPZ_COMPRESS_SMALLEST = 3,
};

enum {
    TPZ_PASSWORD_KEEP = 0,
    TPZ_PASSWORD_REMOVE = 1,
    TPZ_PASSWORD_SET = 2,
};

enum {
    TPZ_PLACEMENT_DIAGONAL = 0,
    TPZ_PLACEMENT_CENTER = 1,
    TPZ_PLACEMENT_TOP_LEFT = 2,
    TPZ_PLACEMENT_TOP_CENTER = 3,
    TPZ_PLACEMENT_TOP_RIGHT = 4,
    TPZ_PLACEMENT_BOTTOM_LEFT = 5,
    TPZ_PLACEMENT_BOTTOM_CENTER = 6,
    TPZ_PLACEMENT_BOTTOM_RIGHT = 7,
    TPZ_PLACEMENT_CUSTOM = 8,
};

typedef struct {
    int32_t compress; /* TPZ_COMPRESS_* */
    bool flatten_annots;
    bool flatten_fields;
    bool redraw_fields;
    int32_t password; /* TPZ_PASSWORD_* */
    const char *user_password;
    const char *owner_password;
    bool deny_print;
    bool deny_copy;
    bool deny_edit;
} tpz_rewrite_options;

typedef struct {
    tpz_rewrite_options base;
    int64_t bates_start;
    const char *mark_text;
    int32_t garbage;
    int32_t image_dpi;
    int32_t jpeg_quality;
    float mark_size;
    float mark_rgb[3];
    float mark_opacity;
    int32_t mark_placement; /* TPZ_PLACEMENT_* */
    float mark_margin;
    float mark_at_x;
    float mark_at_y;
    int32_t bates_digits;
    int32_t n_up_per_sheet;
    float n_up_sheet_w;
    float n_up_sheet_h;
    float n_up_margin;
    int32_t cut_cols;
    int32_t cut_rows;
    float cut_overlap;
    float poster_sheet_w;
    float poster_sheet_h;
    float poster_scale;
    int32_t poster_fit_axis; /* 0 scale, 1 across, 2 down */
    int32_t poster_fit_count;
    float poster_margin;
    float poster_overlap;
    bool has_custom_compress;
    bool object_streams;
    bool max_effort;
    bool clean_content;
    bool sanitize;
    bool subset_fonts;
    bool grayscale;
    bool has_mark;
    bool is_bates;
    bool has_n_up;
    bool n_up_borders;
    bool has_cut;
    bool cut_rtl;
    bool has_poster;
    bool poster_marks;
} tpz_rewrite_ex_options;

tpz_status tpz_rewrite_ex(const tpz_source *src, tpz_dest *dst, const tpz_rewrite_ex_options *opts,
                          char *err, size_t err_len);
tpz_status tpz_merge(const tpz_source *sources, int32_t count, tpz_dest *dst, char *err, size_t err_len);

/* src's file or bytes must outlive the split handle */
tpz_status tpz_split_open(const tpz_source *src, tpz_split **out, char *err, size_t err_len);
int32_t tpz_split_page_count(const tpz_split *split);
tpz_status tpz_split_part(tpz_split *split, const int32_t *pages, int32_t count, tpz_dest *dst,
                          char *err, size_t err_len);
void tpz_split_close(tpz_split *split);

enum {
    TPZ_EXPORT_PDF = 0,
    TPZ_EXPORT_PNG = 1,
    TPZ_EXPORT_SVG = 2,
    TPZ_EXPORT_CBZ = 3,
    TPZ_EXPORT_TEXT = 4,
    TPZ_EXPORT_HTML = 5,
    TPZ_EXPORT_DOCX = 6,
    TPZ_EXPORT_ODT = 7,
};

tpz_status tpz_export(tpz_document *doc, int32_t format, const int32_t *pages, int32_t count,
                      int32_t dpi, const char *name, tpz_dest *dst);

enum {
    TPZ_COMPARE_INSERT = 0,
    TPZ_COMPARE_DELETE = 1,
    TPZ_COMPARE_REPLACE = 2,
};

typedef struct {
    int32_t kind; /* TPZ_COMPARE_* */
    int32_t old_page;
    int32_t new_page;
    const char *label;
    float y;
} tpz_compare_change;

typedef struct {
    int32_t inserted;
    int32_t deleted;
    int32_t replaced;
    int32_t pages_added;
    int32_t pages_removed;
    const tpz_compare_change *changes;
    int32_t change_count;
} tpz_compare_result;

tpz_status tpz_compare_analyze(const tpz_source *old_src, const tpz_source *new_src, tpz_comparison **out,
                               char *err, size_t err_len);
tpz_status tpz_comparison_result(const tpz_comparison *cmp, tpz_compare_result **out);
tpz_status tpz_comparison_write_report(const tpz_comparison *cmp, const char *old_name, const char *new_name,
                                       tpz_dest *dst, char *err, size_t err_len);
void tpz_comparison_free(tpz_comparison *cmp);

#ifdef __cplusplus
}
#endif

#endif
