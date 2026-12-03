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

/* Texture & Snapshot helpers (GPU-accelerated via GSK) */
void *tpz_texture_from_rgba(
    uint8_t *samples,
    size_t len,
    int width,
    int height,
    int stride,
    void (*destroy_fn)(void *)
);
/* Same, for premultiplied RGBA with transparency */
void *tpz_texture_from_premul_rgba(
    uint8_t *samples,
    size_t len,
    int width,
    int height,
    int stride,
    void (*destroy_fn)(void *)
);
void tpz_texture_unref(void *texture);

/* Draw what follows turned clockwise by `degrees` about (cx, cy), until tpz_snapshot_pop */
void tpz_snapshot_push_rotation(void *gtk_snapshot, float cx, float cy, float degrees);
void tpz_snapshot_pop(void *gtk_snapshot);

void tpz_snapshot_draw_rect(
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

void tpz_snapshot_draw_page_shadow(
    void *gtk_snapshot,
    float x,
    float y,
    float w,
    float h
);

void tpz_snapshot_draw_texture(
    void *gtk_snapshot,
    void *gdk_texture,
    float x,
    float y,
    float w,
    float h,
    int trilinear_scale
);

void tpz_snapshot_draw_border(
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

void tpz_snapshot_draw_polyline(
    void *gtk_snapshot,
    const float *xy_points,
    size_t point_count,
    float line_width,
    float r,
    float g,
    float b,
    float a
);

void tpz_canvas_set_cursor(void *canvas_widget, const char *cursor_name);
void tpz_launch_uri(void *gtk_window, const char *uri);
void tpz_clipboard_set_text(void *widget, const char *utf8);

/* Debounced file-change monitor (for LaTeX/Typst auto-reload) */
void *tpz_file_monitor_new(const char *path, void (*on_changed)(void *userdata), void *userdata);
void tpz_file_monitor_free(void *monitor);

/* AdwAlertDialog password prompt for encrypted PDFs */
void tpz_prompt_password(
    void *parent_widget,
    const char *body,
    void (*on_submit)(void *userdata, const char *password),
    void *userdata
);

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

/* GNOME primary menu button (open-menu-symbolic) & AdwAboutDialog */
void *tpz_primary_menu_button_new(
    void *adw_window,
    void (*on_action)(void *userdata, const char *action_name),
    void *userdata
);
void tpz_show_about_dialog(void *parent_widget);

/* Right-click context menu anchored at (x, y) on canvas */
void tpz_show_context_menu(
    void *canvas_widget,
    double x,
    double y,
    int has_selection,
    int has_external_link,
    int has_annot,
    int annot_is_freetext
);

/* Right-click context menu for an annotation row in the sidebar */
void tpz_show_annot_list_context_menu(
    void *list_widget,
    void *anchor_parent,
    double x,
    double y,
    int is_freetext
);

/* Collapsible GTK4/Libadwaita Annotation Toolbar */
typedef struct TpzAnnotBar TpzAnnotBar;

typedef struct TpzAnnotBarCallbacks {
    void (*on_tool_changed)(void *userdata, int tool);
    void (*on_color_changed)(void *userdata, float r, float g, float b);
    /* family: 0 Sans, 1 Serif, 2 Mono */
    void (*on_font_changed)(void *userdata, int family, float size_pt);
    void (*on_stroke_width_changed)(void *userdata, float width_pt);
    void (*on_undo_clicked)(void *userdata);
    void (*on_redo_clicked)(void *userdata);
    void (*on_save_clicked)(void *userdata);
} TpzAnnotBarCallbacks;

TpzAnnotBar *tpz_annot_bar_new(const TpzAnnotBarCallbacks *callbacks, void *userdata);
void *tpz_annot_bar_widget(TpzAnnotBar *bar);
void tpz_annot_bar_set_revealed(TpzAnnotBar *bar, int revealed);
int tpz_annot_bar_get_revealed(TpzAnnotBar *bar);
void tpz_annot_bar_set_tool(TpzAnnotBar *bar, int tool);
void tpz_annot_bar_set_color(TpzAnnotBar *bar, float r, float g, float b);
/* Show the options for `kind` (numbered like the tools: 0 none, 1 highlight, 2 text,
 * 3 ink) without changing the tool, e.g. for a selected annotation. Setters below do not
 * report back through the callbacks. */
void tpz_annot_bar_show_options(TpzAnnotBar *bar, int kind);
void tpz_annot_bar_set_font(TpzAnnotBar *bar, int family, float size_pt);
void tpz_annot_bar_set_stroke_width(TpzAnnotBar *bar, float width_pt);
void tpz_annot_bar_set_dirty(TpzAnnotBar *bar, int dirty);
void tpz_annot_bar_set_undo_redo(TpzAnnotBar *bar, int can_undo, int can_redo);
void tpz_annot_bar_free(TpzAnnotBar *bar);

/* AcroForm text field editor popover */
void tpz_show_text_annot_popover(
    void *canvas_widget,
    double x,
    double y,
    const char *title,
    const char *initial_text,
    void (*on_apply)(void *userdata, const char *text),
    void *userdata
);

/* Native Save As file dialog */
/* A file dialog titled `title` that filters for PDF documents. Caller owns the reference. */
void *tpz_pdf_file_dialog_new(const char *title);

void tpz_show_save_dialog(
    void *parent_window,
    const char *initial_name,
    void (*on_chosen)(void *userdata, const char *path),
    void *userdata
);

/* AdwAlertDialog for unsaved changes (choice: 0 = cancel, 1 = discard, 2 = save) */
void tpz_prompt_unsaved_changes(
    void *parent_widget,
    void (*on_choice)(void *userdata, int choice),
    void *userdata
);

/* Adaptive Nautilus-style sidebar: docked when wide, overlay when narrow (<760sp) */
void tpz_setup_adaptive_sidebar(void *adw_window, void *overlay_split_view);

#ifdef __cplusplus
}
#endif

#endif /* TPZ_CANVAS_H */
