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
ZpdfDoc *zpdf_doc_open(ZpdfContext *ctx, const char *path, char *err_buf, size_t err_len);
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
    ZpdfPixmap *out_pix,
    char *err_buf,
    size_t err_len
);

/* Free a pixmap's samples buffer (also suitable as GDestroyNotify) */
void zpdf_samples_free(void *samples);

#ifdef __cplusplus
}
#endif

#endif /* ZPDF_MUPDF_SHIM_H */
