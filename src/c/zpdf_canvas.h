#ifndef ZPDF_CANVAS_H
#define ZPDF_CANVAS_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct _ZpdfCanvas ZpdfCanvas;

typedef struct ZpdfCanvasCallbacks {
    void (*on_snapshot)(void *userdata, void *gtk_snapshot, int width, int height);
    void (*on_resize)(void *userdata, int width, int height);
    void (*on_scroll)(void *userdata, double scroll_x, double scroll_y);
    void (*on_scale_changed)(void *userdata, double surface_scale);
} ZpdfCanvasCallbacks;

/* Returns a GtkWidget* (specifically ZpdfCanvas*) */
void *zpdf_canvas_new(const ZpdfCanvasCallbacks *callbacks, void *userdata);

void zpdf_canvas_set_virtual_size(void *canvas_widget, double width, double height);
void zpdf_canvas_get_scroll(void *canvas_widget, double *out_x, double *out_y);
void zpdf_canvas_set_scroll(void *canvas_widget, double x, double y);
void zpdf_canvas_scroll_by(void *canvas_widget, double dx, double dy);
void zpdf_canvas_get_viewport(void *canvas_widget, int *out_w, int *out_h);
double zpdf_canvas_get_surface_scale(void *canvas_widget);
void zpdf_canvas_queue_draw(void *canvas_widget);

/* Texture & Snapshot helpers (GPU-accelerated via GSK) */
void *zpdf_texture_from_rgba(
    uint8_t *samples,
    size_t len,
    int width,
    int height,
    int stride,
    void (*destroy_fn)(void *)
);
void zpdf_texture_unref(void *texture);

void zpdf_snapshot_draw_rect(
    void *gtk_snapshot,
    float x,
    float y,
    float w,
    float h,
    float r,
    float g,
    float b,
    float a
);

void zpdf_snapshot_draw_page_shadow(
    void *gtk_snapshot,
    float x,
    float y,
    float w,
    float h
);

void zpdf_snapshot_draw_texture(
    void *gtk_snapshot,
    void *gdk_texture,
    float x,
    float y,
    float w,
    float h,
    int trilinear_scale
);

void zpdf_snapshot_draw_border(
    void *gtk_snapshot,
    float x,
    float y,
    float w,
    float h,
    float thickness,
    float r,
    float g,
    float b,
    float a
);

void zpdf_canvas_set_pointer_cursor(void *canvas_widget, int is_pointer);
void zpdf_launch_uri(void *gtk_window, const char *uri);
void zpdf_clipboard_set_text(void *widget, const char *utf8);

/* Debounced file-change monitor (for LaTeX/Typst auto-reload) */
void *zpdf_file_monitor_new(const char *path, void (*on_changed)(void *userdata), void *userdata);
void zpdf_file_monitor_free(void *monitor);

/* AdwAlertDialog password prompt for encrypted PDFs */
void zpdf_prompt_password(
    void *parent_widget,
    const char *body,
    void (*on_submit)(void *userdata, const char *password),
    void *userdata
);

/* Native GTK4 printing via GtkPrintOperation */
typedef int (*ZpdfPrintRenderFn)(
    void *userdata,
    int page_index,
    float dpi,
    uint8_t **out_rgba,
    int *out_width,
    int *out_height,
    int *out_stride
);

void zpdf_print_document(
    void *parent_window,
    int page_count,
    ZpdfPrintRenderFn render_fn,
    void (*free_rgba_fn)(void *),
    void *userdata
);

/* GNOME primary menu button (open-menu-symbolic) & AdwAboutDialog */
void *zpdf_primary_menu_button_new(
    void *adw_window,
    void (*on_action)(void *userdata, const char *action_name),
    void *userdata
);
void zpdf_show_about_dialog(void *parent_widget);

/* Right-click context menu anchored at (x, y) on canvas */
void zpdf_show_context_menu(
    void *canvas_widget,
    double x,
    double y,
    int has_selection,
    int has_external_link
);

/* One-shot GLib main-loop wakeup */
void zpdf_idle_add_once(void (*fn)(void *userdata), void *userdata);

#ifdef __cplusplus
}
#endif

#endif /* ZPDF_CANVAS_H */
