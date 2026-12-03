#ifndef ZPDF_MUPDF_SHIM_H
#define ZPDF_MUPDF_SHIM_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct ZpdfContext ZpdfContext;
typedef struct ZpdfDoc ZpdfDoc;
typedef struct fz_display_list ZpdfDisplayList;

typedef struct ZpdfPixmap {
    uint8_t *samples;   /* Heap-allocated RGBA8888 buffer (owned by caller; free with zpdf_samples_free) */
    size_t len;         /* Total byte length = stride * height */
    int width;
    int height;
    int stride;
} ZpdfPixmap;

/* Root & worker context lifecycle */
ZpdfContext *zpdf_context_new(size_t max_store_bytes);
ZpdfContext *zpdf_context_clone(ZpdfContext *root);
void zpdf_context_free(ZpdfContext *ctx);

/* Document lifecycle & metadata */
ZpdfDoc *zpdf_doc_open(
    ZpdfContext *ctx,
    const char *path,
    const char *password,
    int *out_needs_password,
    char *err_buf,
    size_t err_len
);
void zpdf_doc_close(ZpdfContext *ctx, ZpdfDoc *doc);
int zpdf_doc_page_count(const ZpdfDoc *doc);
int zpdf_doc_load_page_sizes(
    ZpdfContext *ctx,
    ZpdfDoc *doc,
    float *out_widths_pt,
    float *out_heights_pt,
    int count,
    char *err_buf,
    size_t err_len
);

/* Display list (thread-safe once created; document access is mutex-guarded) */
ZpdfDisplayList *zpdf_doc_new_display_list(
    ZpdfContext *ctx,
    ZpdfDoc *doc,
    int page_num,
    char *err_buf,
    size_t err_len
);
ZpdfDisplayList *zpdf_display_list_keep(ZpdfContext *ctx, ZpdfDisplayList *dl);
void zpdf_display_list_drop(ZpdfContext *ctx, ZpdfDisplayList *dl);

/* Thread-safe rasterization from a display list using a worker's cloned ZpdfContext */
int zpdf_render_display_list(
    ZpdfContext *ctx,
    ZpdfDisplayList *dl,
    float scale,
    int rotation_deg,
    int recolor_dark,
    ZpdfPixmap *out_pix,
    char *err_buf,
    size_t err_len
);

/* Free a pixmap's samples buffer (also suitable as GDestroyNotify) */
void zpdf_samples_free(void *samples);

/* Document Table of Contents (flattened outline tree) */
typedef struct ZpdfOutlineItem {
    char *title;
    int page;       /* 0-based page index, or -1 if unresolved */
    float y_pt;     /* Vertical offset in PDF points (0 if unspecified) */
    int depth;      /* Nesting depth (0 = top level) */
} ZpdfOutlineItem;

typedef struct ZpdfOutlineList {
    ZpdfOutlineItem *items;
    size_t count;
} ZpdfOutlineList;

int zpdf_doc_load_outline(ZpdfContext *ctx, ZpdfDoc *doc, ZpdfOutlineList *out);
void zpdf_outline_free(ZpdfOutlineList *list);

/* Page interactive links (internal and external) */
typedef struct ZpdfLink {
    float x0;
    float y0;
    float x1;
    float y1;
    int is_external;
    int target_page; /* 0-based page index if internal, -1 otherwise */
    float target_y_pt;
    char *uri;       /* Non-NULL for external links */
} ZpdfLink;

typedef struct ZpdfLinkList {
    ZpdfLink *items;
    size_t count;
} ZpdfLinkList;

int zpdf_doc_load_page_links(ZpdfContext *ctx, ZpdfDoc *doc, int page_num, ZpdfLinkList *out);
void zpdf_links_free(ZpdfLinkList *list);

/* Full-text search & highlight rectangles (PDF points) */
typedef struct ZpdfRect {
    float x0;
    float y0;
    float x1;
    float y1;
} ZpdfRect;

typedef struct ZpdfRectList {
    ZpdfRect *items;
    size_t count;
} ZpdfRectList;

int zpdf_doc_search_page(
    ZpdfContext *ctx,
    ZpdfDoc *doc,
    int page_num,
    const char *needle,
    ZpdfRectList *out
);
void zpdf_rects_free(ZpdfRectList *list);

/* Text selection & extraction (PDF points; caches stext page for fast dragging) */
int zpdf_doc_highlight_selection(
    ZpdfContext *ctx,
    ZpdfDoc *doc,
    int page_num,
    float ax,
    float ay,
    float bx,
    float by,
    ZpdfRectList *out
);
char *zpdf_doc_copy_selection(
    ZpdfContext *ctx,
    ZpdfDoc *doc,
    int page_num,
    float ax,
    float ay,
    float bx,
    float by
);
void zpdf_string_free(char *str);

#ifdef __cplusplus
}
#endif

#endif /* ZPDF_MUPDF_SHIM_H */
