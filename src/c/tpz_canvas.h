#ifndef TPZ_CANVAS_H
#define TPZ_CANVAS_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct _TpzCanvas TpzCanvas;

typedef struct TpzCanvasCallbacks {
    void (*on_snapshot)(void *userdata, void *gtk_snapshot, int width, int height);
    void (*on_resize)(void *userdata, int width, int height);
    void (*on_scroll)(void *userdata, double scroll_x, double scroll_y);
    void (*on_scale_changed)(void *userdata, double surface_scale);
} TpzCanvasCallbacks;

/* Returns a GtkWidget* (specifically TpzCanvas*) */
void *tpz_canvas_new(const TpzCanvasCallbacks *callbacks, void *userdata);

void tpz_canvas_set_virtual_size(void *canvas_widget, double width, double height);
void tpz_canvas_get_scroll(void *canvas_widget, double *out_x, double *out_y);
void tpz_canvas_set_scroll(void *canvas_widget, double x, double y);
void tpz_canvas_scroll_by(void *canvas_widget, double dx, double dy);
void tpz_canvas_get_viewport(void *canvas_widget, int *out_w, int *out_h);
double tpz_canvas_get_surface_scale(void *canvas_widget);
void tpz_canvas_queue_draw(void *canvas_widget);

/* Host `child` (a GtkWidget, or NULL to remove the current one) over the pages. The canvas
 * calls `place` whenever it is allocated, scrolled or redrawn; `place` must give the child
 * its allocation with gtk_widget_size_allocate. */
typedef void (*TpzOverlayPlaceFn)(void *userdata, void *child);
void tpz_canvas_set_overlay(void *canvas_widget, void *child, TpzOverlayPlaceFn place, void *userdata);

/* Native GTK4 printing via GtkPrintOperation. The render callback returns opaque
 * BGRA pixels (Cairo RGB24 layout) with stride == cairo_format_stride_for_width. */
typedef int (*TpzPrintRenderFn)(
    void *userdata,
    int page_index,
    float dpi,
    uint8_t **out_bgra,
    int *out_width,
    int *out_height,
    int *out_stride
);

void tpz_print_document(
    void *parent_window,
    int page_count,
    TpzPrintRenderFn render_fn,
    void (*free_pixels_fn)(void *),
    void *userdata
);

#ifdef __cplusplus
}
#endif

#endif /* TPZ_CANVAS_H */
