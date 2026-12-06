/* Trapezist's document core, without GTK: src/capi/capi.zig. Build with `zig build lib`.
 *
 * Threading. Each document has one document thread, which makes every call on it one at a
 * time, except:
 *   - tpz_version, tpz_page_count, tpz_page_size and tpz_is_pdf, safe from any thread, as
 *     a document's pages never change in count or size;
 *   - rendering (tpz_render_page, tpz_render_thumbnail, tpz_render_error), from any thread with a render context
 *     of its own, made with tpz_render_context_new, alongside the document thread. A render
 *     that started before an edit may draw the page as it was: render it again.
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

/* How to open; zero-initialize, then set what's needed */
typedef struct {
    const char *password;  /* NULL for none */
    float em;              /* reflowable documents' text size in points; 0: MuPDF's default */
    bool publisher_styles; /* reflowable documents' own stylesheets */
    const char *css;       /* applied over them; NULL for none */
    size_t max_store;      /* bytes MuPDF may cache; 0: 256 MB */
} tpz_open_options;

/* TPZ_NEEDS_PASSWORD when the password is missing or wrong */
tpz_status tpz_open_with_options(const char *path, const tpz_open_options *options,
                                 tpz_document **out_doc, char *err_buf, size_t err_len);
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

/* An incremental save must go to the file that was opened */
tpz_status tpz_save(tpz_document *doc, const char *path, bool incremental);

#ifdef __cplusplus
}
#endif

#endif
