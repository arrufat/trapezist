#include "tpz_canvas.h"

#include <adwaita.h>
#include <gtk/gtk.h>
#include <math.h>
#include <stdlib.h>

struct _TpzCanvas {
    GtkWidget parent_instance;

    GtkAdjustment *hadjustment;
    GtkAdjustment *vadjustment;
    GtkScrollablePolicy hscroll_policy;
    GtkScrollablePolicy vscroll_policy;

    gulong hadj_handler;
    gulong vadj_handler;
    gulong scale_handler;
    GdkSurface *watched_surface;

    double virtual_width;
    double virtual_height;

    TpzCanvasCallbacks cb;
    void *userdata;
};

#define TPZ_TYPE_CANVAS (tpz_canvas_get_type())
G_DECLARE_FINAL_TYPE(TpzCanvas, tpz_canvas, TPZ, CANVAS, GtkWidget)

enum {
    PROP_0,
    PROP_HADJUSTMENT,
    PROP_VADJUSTMENT,
    PROP_HSCROLL_POLICY,
    PROP_VSCROLL_POLICY,
};

static void tpz_canvas_scrollable_init(GtkScrollableInterface *iface) {
    (void)iface;
}

G_DEFINE_TYPE_WITH_CODE(
    TpzCanvas,
    tpz_canvas,
    GTK_TYPE_WIDGET,
    G_IMPLEMENT_INTERFACE(GTK_TYPE_SCROLLABLE, tpz_canvas_scrollable_init)
)

static void update_adjustments(TpzCanvas *self) {
    int w = gtk_widget_get_width(GTK_WIDGET(self));
    int h = gtk_widget_get_height(GTK_WIDGET(self));
    if (w < 1) w = 1;
    if (h < 1) h = 1;

    if (self->hadjustment) {
        double upper = fmax(self->virtual_width, (double)w);
        double val = gtk_adjustment_get_value(self->hadjustment);
        double max_val = fmax(0.0, upper - (double)w);
        if (val > max_val) val = max_val;
        gtk_adjustment_configure(
            self->hadjustment,
            val,
            0.0,
            upper,
            40.0,
            (double)w * 0.9,
            (double)w
        );
    }

    if (self->vadjustment) {
        double upper = fmax(self->virtual_height, (double)h);
        double val = gtk_adjustment_get_value(self->vadjustment);
        double max_val = fmax(0.0, upper - (double)h);
        if (val > max_val) val = max_val;
        gtk_adjustment_configure(
            self->vadjustment,
            val,
            0.0,
            upper,
            60.0,
            (double)h * 0.9,
            (double)h
        );
    }
}

static void on_adjustment_value_changed(GtkAdjustment *adj, gpointer user_data) {
    (void)adj;
    TpzCanvas *self = TPZ_CANVAS(user_data);
    double sx = self->hadjustment ? gtk_adjustment_get_value(self->hadjustment) : 0.0;
    double sy = self->vadjustment ? gtk_adjustment_get_value(self->vadjustment) : 0.0;
    if (self->cb.on_scroll) {
        self->cb.on_scroll(self->userdata, sx, sy);
    }
    gtk_widget_queue_draw(GTK_WIDGET(self));
}

static void set_adjustment(TpzCanvas *self, GtkAdjustment **slot, gulong *handler, GtkAdjustment *adj) {
    if (*slot == adj) return;
    if (*slot) {
        if (*handler) {
            g_signal_handler_disconnect(*slot, *handler);
            *handler = 0;
        }
        g_object_unref(*slot);
        *slot = NULL;
    }
    if (adj) {
        *slot = g_object_ref_sink(adj);
        *handler = g_signal_connect(
            *slot,
            "value-changed",
            G_CALLBACK(on_adjustment_value_changed),
            self
        );
    }
    update_adjustments(self);
}

static void on_surface_scale_notify(GObject *obj, GParamSpec *pspec, gpointer user_data) {
    (void)pspec;
    TpzCanvas *self = TPZ_CANVAS(user_data);
    double scale = gdk_surface_get_scale(GDK_SURFACE(obj));
    if (scale <= 0.0) scale = 1.0;
    if (self->cb.on_scale_changed) {
        self->cb.on_scale_changed(self->userdata, scale);
    }
    gtk_widget_queue_draw(GTK_WIDGET(self));
}

static void tpz_canvas_realize(GtkWidget *widget) {
    GTK_WIDGET_CLASS(tpz_canvas_parent_class)->realize(widget);

    TpzCanvas *self = TPZ_CANVAS(widget);
    GtkNative *native = gtk_widget_get_native(widget);
    if (native) {
        GdkSurface *surface = gtk_native_get_surface(native);
        if (surface) {
            self->watched_surface = g_object_ref(surface);
            self->scale_handler = g_signal_connect(
                surface,
                "notify::scale",
                G_CALLBACK(on_surface_scale_notify),
                self
            );
            double scale = gdk_surface_get_scale(surface);
            if (scale > 0.0 && self->cb.on_scale_changed) {
                self->cb.on_scale_changed(self->userdata, scale);
            }
        }
    }
}

static void tpz_canvas_unrealize(GtkWidget *widget) {
    TpzCanvas *self = TPZ_CANVAS(widget);
    if (self->watched_surface) {
        if (self->scale_handler) {
            g_signal_handler_disconnect(self->watched_surface, self->scale_handler);
            self->scale_handler = 0;
        }
        g_object_unref(self->watched_surface);
        self->watched_surface = NULL;
    }
    GTK_WIDGET_CLASS(tpz_canvas_parent_class)->unrealize(widget);
}

static void tpz_canvas_size_allocate(GtkWidget *widget, int width, int height, int baseline) {
    (void)baseline;
    TpzCanvas *self = TPZ_CANVAS(widget);
    if (self->cb.on_resize) {
        self->cb.on_resize(self->userdata, width, height);
    }
    update_adjustments(self);

    for (GtkWidget *child = gtk_widget_get_first_child(widget);
         child != NULL;
         child = gtk_widget_get_next_sibling(child)) {
        if (GTK_IS_POPOVER(child)) {
            gtk_popover_present(GTK_POPOVER(child));
        }
    }
}

static void tpz_canvas_snapshot(GtkWidget *widget, GtkSnapshot *snapshot) {
    TpzCanvas *self = TPZ_CANVAS(widget);
    int w = gtk_widget_get_width(widget);
    int h = gtk_widget_get_height(widget);
    if (w <= 0 || h <= 0) return;

    graphene_rect_t clip = GRAPHENE_RECT_INIT(0.0f, 0.0f, (float)w, (float)h);
    gtk_snapshot_push_clip(snapshot, &clip);
    if (self->cb.on_snapshot) {
        self->cb.on_snapshot(self->userdata, snapshot, w, h);
    }
    gtk_snapshot_pop(snapshot);
}

static void tpz_canvas_get_property(GObject *object, guint prop_id, GValue *value, GParamSpec *pspec) {
    TpzCanvas *self = TPZ_CANVAS(object);
    switch (prop_id) {
        case PROP_HADJUSTMENT:
            g_value_set_object(value, self->hadjustment);
            break;
        case PROP_VADJUSTMENT:
            g_value_set_object(value, self->vadjustment);
            break;
        case PROP_HSCROLL_POLICY:
            g_value_set_enum(value, self->hscroll_policy);
            break;
        case PROP_VSCROLL_POLICY:
            g_value_set_enum(value, self->vscroll_policy);
            break;
        default:
            G_OBJECT_WARN_INVALID_PROPERTY_ID(object, prop_id, pspec);
            break;
    }
}

static void tpz_canvas_set_property(GObject *object, guint prop_id, const GValue *value, GParamSpec *pspec) {
    TpzCanvas *self = TPZ_CANVAS(object);
    switch (prop_id) {
        case PROP_HADJUSTMENT:
            set_adjustment(self, &self->hadjustment, &self->hadj_handler, g_value_get_object(value));
            break;
        case PROP_VADJUSTMENT:
            set_adjustment(self, &self->vadjustment, &self->vadj_handler, g_value_get_object(value));
            break;
        case PROP_HSCROLL_POLICY:
            self->hscroll_policy = g_value_get_enum(value);
            gtk_widget_queue_resize(GTK_WIDGET(self));
            break;
        case PROP_VSCROLL_POLICY:
            self->vscroll_policy = g_value_get_enum(value);
            gtk_widget_queue_resize(GTK_WIDGET(self));
            break;
        default:
            G_OBJECT_WARN_INVALID_PROPERTY_ID(object, prop_id, pspec);
            break;
    }
}

static void tpz_canvas_dispose(GObject *object) {
    TpzCanvas *self = TPZ_CANVAS(object);
    GtkWidget *child = gtk_widget_get_first_child(GTK_WIDGET(self));
    while (child) {
        GtkWidget *next = gtk_widget_get_next_sibling(child);
        gtk_widget_unparent(child);
        child = next;
    }
    set_adjustment(self, &self->hadjustment, &self->hadj_handler, NULL);
    set_adjustment(self, &self->vadjustment, &self->vadj_handler, NULL);
    if (self->watched_surface) {
        if (self->scale_handler) {
            g_signal_handler_disconnect(self->watched_surface, self->scale_handler);
            self->scale_handler = 0;
        }
        g_object_unref(self->watched_surface);
        self->watched_surface = NULL;
    }
    G_OBJECT_CLASS(tpz_canvas_parent_class)->dispose(object);
}

static void tpz_canvas_class_init(TpzCanvasClass *klass) {
    GObjectClass *obj_class = G_OBJECT_CLASS(klass);
    GtkWidgetClass *widget_class = GTK_WIDGET_CLASS(klass);

    obj_class->get_property = tpz_canvas_get_property;
    obj_class->set_property = tpz_canvas_set_property;
    obj_class->dispose = tpz_canvas_dispose;

    widget_class->realize = tpz_canvas_realize;
    widget_class->unrealize = tpz_canvas_unrealize;
    widget_class->size_allocate = tpz_canvas_size_allocate;
    widget_class->snapshot = tpz_canvas_snapshot;

    g_object_class_override_property(obj_class, PROP_HADJUSTMENT, "hadjustment");
    g_object_class_override_property(obj_class, PROP_VADJUSTMENT, "vadjustment");
    g_object_class_override_property(obj_class, PROP_HSCROLL_POLICY, "hscroll-policy");
    g_object_class_override_property(obj_class, PROP_VSCROLL_POLICY, "vscroll-policy");
}

static void tpz_canvas_init(TpzCanvas *self) {
    self->hscroll_policy = GTK_SCROLL_NATURAL;
    self->vscroll_policy = GTK_SCROLL_NATURAL;
    gtk_widget_set_overflow(GTK_WIDGET(self), GTK_OVERFLOW_HIDDEN);
    gtk_widget_set_focusable(GTK_WIDGET(self), TRUE);
    gtk_widget_set_hexpand(GTK_WIDGET(self), TRUE);
    gtk_widget_set_vexpand(GTK_WIDGET(self), TRUE);
}

/* ---- Public C API for Zig ---- */

void *tpz_canvas_new(const TpzCanvasCallbacks *callbacks, void *userdata) {
    TpzCanvas *self = g_object_new(TPZ_TYPE_CANVAS, NULL);
    if (callbacks) {
        self->cb = *callbacks;
    }
    self->userdata = userdata;
    return self;
}

void tpz_canvas_set_virtual_size(void *canvas_widget, double width, double height) {
    TpzCanvas *self = TPZ_CANVAS(canvas_widget);
    self->virtual_width = width;
    self->virtual_height = height;
    update_adjustments(self);
}

void tpz_canvas_get_scroll(void *canvas_widget, double *out_x, double *out_y) {
    TpzCanvas *self = TPZ_CANVAS(canvas_widget);
    if (out_x) *out_x = self->hadjustment ? gtk_adjustment_get_value(self->hadjustment) : 0.0;
    if (out_y) *out_y = self->vadjustment ? gtk_adjustment_get_value(self->vadjustment) : 0.0;
}

void tpz_canvas_set_scroll(void *canvas_widget, double x, double y) {
    TpzCanvas *self = TPZ_CANVAS(canvas_widget);
    if (self->hadjustment) {
        double max_x = fmax(0.0, gtk_adjustment_get_upper(self->hadjustment) - gtk_adjustment_get_page_size(self->hadjustment));
        if (x < 0.0) x = 0.0;
        if (x > max_x) x = max_x;
        gtk_adjustment_set_value(self->hadjustment, x);
    }
    if (self->vadjustment) {
        double max_y = fmax(0.0, gtk_adjustment_get_upper(self->vadjustment) - gtk_adjustment_get_page_size(self->vadjustment));
        if (y < 0.0) y = 0.0;
        if (y > max_y) y = max_y;
        gtk_adjustment_set_value(self->vadjustment, y);
    }
}

void tpz_canvas_scroll_by(void *canvas_widget, double dx, double dy) {
    double sx = 0.0, sy = 0.0;
    tpz_canvas_get_scroll(canvas_widget, &sx, &sy);
    tpz_canvas_set_scroll(canvas_widget, sx + dx, sy + dy);
}

void tpz_canvas_get_viewport(void *canvas_widget, int *out_w, int *out_h) {
    GtkWidget *w = GTK_WIDGET(canvas_widget);
    if (out_w) *out_w = gtk_widget_get_width(w);
    if (out_h) *out_h = gtk_widget_get_height(w);
}

double tpz_canvas_get_surface_scale(void *canvas_widget) {
    GtkWidget *w = GTK_WIDGET(canvas_widget);
    GtkNative *native = gtk_widget_get_native(w);
    if (native) {
        GdkSurface *surface = gtk_native_get_surface(native);
        if (surface) {
            double s = gdk_surface_get_scale(surface);
            if (s > 0.0) return s;
        }
    }
    int sf = gtk_widget_get_scale_factor(w);
    return sf > 0 ? (double)sf : 1.0;
}

void tpz_canvas_queue_draw(void *canvas_widget) {
    gtk_widget_queue_draw(GTK_WIDGET(canvas_widget));
}

void *tpz_texture_from_rgba(
    uint8_t *samples,
    size_t len,
    int width,
    int height,
    int stride,
    void (*destroy_fn)(void *)
) {
    GBytes *bytes = g_bytes_new_with_free_func(samples, len, destroy_fn, samples);
    GdkTexture *tex = gdk_memory_texture_new(
        width,
        height,
        GDK_MEMORY_R8G8B8A8,
        bytes,
        (gsize)stride
    );
    g_bytes_unref(bytes);
    return tex;
}

void tpz_texture_unref(void *texture) {
    if (texture) {
        g_object_unref(texture);
    }
}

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
) {
    GtkSnapshot *snap = GTK_SNAPSHOT(gtk_snapshot);
    GdkRGBA color = { r, g, b, a };
    graphene_rect_t bounds = GRAPHENE_RECT_INIT(x, y, w, h);
    gtk_snapshot_append_color(snap, &color, &bounds);
}

void tpz_snapshot_draw_page_shadow(
    void *gtk_snapshot,
    float x,
    float y,
    float w,
    float h
) {
    GtkSnapshot *snap = GTK_SNAPSHOT(gtk_snapshot);
    GskRoundedRect outline;
    graphene_rect_t rect = GRAPHENE_RECT_INIT(x, y, w, h);
    gsk_rounded_rect_init_from_rect(&outline, &rect, 0.0f);
    GdkRGBA shadow_color = { 0.0f, 0.0f, 0.0f, 0.28f };
    gtk_snapshot_append_outset_shadow(snap, &outline, &shadow_color, 0.0f, 2.0f, 1.0f, 6.0f);
}

void tpz_snapshot_draw_texture(
    void *gtk_snapshot,
    void *gdk_texture,
    float x,
    float y,
    float w,
    float h,
    int trilinear_scale
) {
    GtkSnapshot *snap = GTK_SNAPSHOT(gtk_snapshot);
    GdkTexture *tex = GDK_TEXTURE(gdk_texture);
    graphene_rect_t bounds = GRAPHENE_RECT_INIT(x, y, w, h);
    if (trilinear_scale) {
        gtk_snapshot_append_scaled_texture(snap, tex, GSK_SCALING_FILTER_TRILINEAR, &bounds);
    } else {
        gtk_snapshot_append_texture(snap, tex, &bounds);
    }
}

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
) {
    GtkSnapshot *snap = GTK_SNAPSHOT(gtk_snapshot);
    GskRoundedRect outline;
    graphene_rect_t rect = GRAPHENE_RECT_INIT(x, y, w, h);
    gsk_rounded_rect_init_from_rect(&outline, &rect, 3.0f);
    float widths[4] = { thickness, thickness, thickness, thickness };
    GdkRGBA color = { r, g, b, a };
    GdkRGBA colors[4] = { color, color, color, color };
    gtk_snapshot_append_border(snap, &outline, widths, colors);
}

void tpz_snapshot_draw_polyline(
    void *gtk_snapshot,
    const float *xy_points,
    size_t point_count,
    float line_width,
    float r,
    float g,
    float b,
    float a
) {
    if (!gtk_snapshot || !xy_points || point_count == 0) return;
    GtkSnapshot *snap = GTK_SNAPSHOT(gtk_snapshot);
    GskPathBuilder *builder = gsk_path_builder_new();
    gsk_path_builder_move_to(builder, xy_points[0], xy_points[1]);
    if (point_count == 1) {
        gsk_path_builder_line_to(builder, xy_points[0] + 0.5f, xy_points[1] + 0.5f);
    } else {
        for (size_t i = 1; i < point_count; i++) {
            gsk_path_builder_line_to(builder, xy_points[i * 2], xy_points[i * 2 + 1]);
        }
    }
    GskPath *path = gsk_path_builder_free_to_path(builder);
    GskStroke *stroke = gsk_stroke_new(line_width > 0.5f ? line_width : 1.0f);
    gsk_stroke_set_line_cap(stroke, GSK_LINE_CAP_ROUND);
    gsk_stroke_set_line_join(stroke, GSK_LINE_JOIN_ROUND);
    GdkRGBA color = { r, g, b, a };
    gtk_snapshot_append_stroke(snap, path, stroke, &color);
    gsk_stroke_free(stroke);
    gsk_path_unref(path);
}

void tpz_canvas_set_pointer_cursor(void *canvas_widget, int is_pointer) {
    tpz_canvas_set_cursor(canvas_widget, is_pointer ? "pointer" : NULL);
}

void tpz_canvas_set_cursor(void *canvas_widget, const char *cursor_name) {
    GtkWidget *w = GTK_WIDGET(canvas_widget);
    if (cursor_name && cursor_name[0]) {
        gtk_widget_set_cursor_from_name(w, cursor_name);
    } else {
        gtk_widget_set_cursor(w, NULL);
    }
}

void tpz_launch_uri(void *gtk_window, const char *uri) {
    if (!uri) return;
    GtkUriLauncher *launcher = gtk_uri_launcher_new(uri);
    gtk_uri_launcher_launch(launcher, gtk_window ? GTK_WINDOW(gtk_window) : NULL, NULL, NULL, NULL);
    g_object_unref(launcher);
}

void tpz_clipboard_set_text(void *widget, const char *utf8) {
    if (!widget || !utf8) return;
    GdkClipboard *clipboard = gtk_widget_get_clipboard(GTK_WIDGET(widget));
    if (clipboard) {
        gdk_clipboard_set_text(clipboard, utf8);
    }
}

typedef struct TpzFileMonitor {
    GFileMonitor *monitor;
    gulong handler_id;
    guint timeout_id;
    void (*on_changed)(void *);
    void *userdata;
} TpzFileMonitor;

static gboolean file_monitor_debounce_cb(gpointer data) {
    TpzFileMonitor *fm = (TpzFileMonitor *)data;
    fm->timeout_id = 0;
    if (fm->on_changed) {
        fm->on_changed(fm->userdata);
    }
    return G_SOURCE_REMOVE;
}

static void file_monitor_event_cb(
    GFileMonitor *monitor,
    GFile *file,
    GFile *other_file,
    GFileMonitorEvent event_type,
    gpointer data
) {
    (void)monitor;
    (void)file;
    (void)other_file;
    TpzFileMonitor *fm = (TpzFileMonitor *)data;
    if (event_type != G_FILE_MONITOR_EVENT_CHANGES_DONE_HINT &&
        event_type != G_FILE_MONITOR_EVENT_CREATED &&
        event_type != G_FILE_MONITOR_EVENT_MOVED_IN) {
        return;
    }
    if (fm->timeout_id != 0) {
        g_source_remove(fm->timeout_id);
        fm->timeout_id = 0;
    }
    fm->timeout_id = g_timeout_add(180, file_monitor_debounce_cb, fm);
}

void *tpz_file_monitor_new(const char *path, void (*on_changed)(void *userdata), void *userdata) {
    if (!path) return NULL;
    GFile *file = g_file_new_for_path(path);
    GError *err = NULL;
    GFileMonitor *mon = g_file_monitor_file(file, G_FILE_MONITOR_NONE, NULL, &err);
    g_object_unref(file);
    if (!mon) {
        if (err) g_error_free(err);
        return NULL;
    }

    TpzFileMonitor *fm = (TpzFileMonitor *)calloc(1, sizeof(TpzFileMonitor));
    if (!fm) {
        g_file_monitor_cancel(mon);
        g_object_unref(mon);
        return NULL;
    }
    fm->monitor = mon;
    fm->on_changed = on_changed;
    fm->userdata = userdata;
    fm->handler_id = g_signal_connect(mon, "changed", G_CALLBACK(file_monitor_event_cb), fm);
    return fm;
}

void tpz_file_monitor_free(void *monitor) {
    if (!monitor) return;
    TpzFileMonitor *fm = (TpzFileMonitor *)monitor;
    if (fm->timeout_id != 0) {
        g_source_remove(fm->timeout_id);
        fm->timeout_id = 0;
    }
    if (fm->monitor) {
        if (fm->handler_id) {
            g_signal_handler_disconnect(fm->monitor, fm->handler_id);
            fm->handler_id = 0;
        }
        g_file_monitor_cancel(fm->monitor);
        g_object_unref(fm->monitor);
        fm->monitor = NULL;
    }
    free(fm);
}

typedef struct PasswordPromptData {
    GtkWidget *entry;
    void (*on_submit)(void *, const char *);
    void *userdata;
} PasswordPromptData;

static void password_dialog_response(AdwAlertDialog *dialog, const char *response, gpointer user_data) {
    (void)dialog;
    PasswordPromptData *d = (PasswordPromptData *)user_data;
    if (g_strcmp0(response, "unlock") == 0 && d->on_submit) {
        const char *pw = gtk_editable_get_text(GTK_EDITABLE(d->entry));
        d->on_submit(d->userdata, pw ? pw : "");
    }
    free(d);
}

static void password_entry_activate(GtkEntry *entry, gpointer user_data) {
    (void)entry;
    AdwAlertDialog *dialog = ADW_ALERT_DIALOG(user_data);
    g_signal_emit_by_name(dialog, "response", "unlock");
    adw_dialog_force_close(ADW_DIALOG(dialog));
}

void tpz_prompt_password(
    void *parent_widget,
    const char *body,
    void (*on_submit)(void *userdata, const char *password),
    void *userdata
) {
    AdwDialog *dialog = adw_alert_dialog_new("Password Required", body ? body : "Enter password to unlock this PDF.");
    AdwAlertDialog *alert = ADW_ALERT_DIALOG(dialog);

    adw_alert_dialog_add_response(alert, "cancel", "Cancel");
    adw_alert_dialog_add_response(alert, "unlock", "Unlock");
    adw_alert_dialog_set_response_appearance(alert, "unlock", ADW_RESPONSE_SUGGESTED);
    adw_alert_dialog_set_default_response(alert, "unlock");
    adw_alert_dialog_set_close_response(alert, "cancel");

    GtkWidget *entry = gtk_password_entry_new();
    gtk_password_entry_set_show_peek_icon(GTK_PASSWORD_ENTRY(entry), TRUE);
    adw_alert_dialog_set_extra_child(alert, entry);

    PasswordPromptData *d = (PasswordPromptData *)calloc(1, sizeof(PasswordPromptData));
    if (!d) return;
    d->entry = entry;
    d->on_submit = on_submit;
    d->userdata = userdata;

    g_signal_connect(alert, "response", G_CALLBACK(password_dialog_response), d);
    g_signal_connect(entry, "activate", G_CALLBACK(password_entry_activate), alert);

    adw_dialog_present(dialog, GTK_WIDGET(parent_widget));
    gtk_widget_grab_focus(entry);
}

/* ---- Native GTK4 Printing ---- */

typedef struct PrintContext {
    TpzPrintRenderFn render_fn;
    void (*free_rgba_fn)(void *);
    void *userdata;
} PrintContext;

static void on_print_draw_page(
    GtkPrintOperation *op,
    GtkPrintContext *context,
    int page_nr,
    gpointer user_data
) {
    (void)op;
    PrintContext *pc = (PrintContext *)user_data;
    if (!pc || !pc->render_fn) return;

    const float print_dpi = 300.0f;
    uint8_t *rgba = NULL;
    int w = 0, h = 0, stride = 0;
    if (pc->render_fn(pc->userdata, page_nr, print_dpi, &rgba, &w, &h, &stride) != 0 || !rgba || w <= 0 || h <= 0) {
        return;
    }

    int cairo_stride = cairo_format_stride_for_width(CAIRO_FORMAT_RGB24, w);
    uint8_t *bgra = (uint8_t *)malloc((size_t)cairo_stride * (size_t)h);
    if (bgra) {
        for (int y = 0; y < h; y++) {
            const uint8_t *src = rgba + (size_t)y * (size_t)stride;
            uint32_t *dst = (uint32_t *)(bgra + (size_t)y * (size_t)cairo_stride);
            for (int x = 0; x < w; x++) {
                uint32_t r = src[x * 4 + 0];
                uint32_t g = src[x * 4 + 1];
                uint32_t b = src[x * 4 + 2];
                dst[x] = (0xFFu << 24) | (r << 16) | (g << 8) | b;
            }
        }

        cairo_surface_t *surface = cairo_image_surface_create_for_data(
            bgra, CAIRO_FORMAT_RGB24, w, h, cairo_stride
        );
        cairo_t *cr = gtk_print_context_get_cairo_context(context);
        double ctx_w = gtk_print_context_get_width(context);
        double ctx_h = gtk_print_context_get_height(context);

        double sx = ctx_w / (double)w;
        double sy = ctx_h / (double)h;
        double s = fmin(sx, sy);
        double ox = (ctx_w - (double)w * s) * 0.5;
        double oy = (ctx_h - (double)h * s) * 0.5;

        cairo_save(cr);
        cairo_translate(cr, ox, oy);
        cairo_scale(cr, s, s);
        cairo_set_source_surface(cr, surface, 0.0, 0.0);
        cairo_paint(cr);
        cairo_restore(cr);

        cairo_surface_destroy(surface);
        free(bgra);
    }

    if (pc->free_rgba_fn) {
        pc->free_rgba_fn(rgba);
    }
}

void tpz_print_document(
    void *parent_window,
    int page_count,
    TpzPrintRenderFn render_fn,
    void (*free_rgba_fn)(void *),
    void *userdata
) {
    if (page_count <= 0 || !render_fn) return;

    GtkPrintOperation *op = gtk_print_operation_new();
    gtk_print_operation_set_n_pages(op, page_count);
    gtk_print_operation_set_use_full_page(op, TRUE);
    gtk_print_operation_set_unit(op, GTK_UNIT_POINTS);
    gtk_print_operation_set_embed_page_setup(op, TRUE);

    PrintContext pc = {
        .render_fn = render_fn,
        .free_rgba_fn = free_rgba_fn,
        .userdata = userdata,
    };

    g_signal_connect(op, "draw-page", G_CALLBACK(on_print_draw_page), &pc);

    GError *err = NULL;
    gtk_print_operation_run(
        op,
        GTK_PRINT_OPERATION_ACTION_PRINT_DIALOG,
        parent_window ? GTK_WINDOW(parent_window) : NULL,
        &err
    );
    if (err) {
        g_error_free(err);
    }
    g_object_unref(op);
}

/* ---- GNOME Primary Menu & AdwAboutDialog ---- */

typedef struct MenuActionCtx {
    void (*on_action)(void *, const char *);
    void *userdata;
} MenuActionCtx;

static void on_win_action_activate(GSimpleAction *action, GVariant *param, gpointer user_data) {
    (void)param;
    MenuActionCtx *ctx = (MenuActionCtx *)user_data;
    if (ctx && ctx->on_action) {
        ctx->on_action(ctx->userdata, g_action_get_name(G_ACTION(action)));
    }
}

static void on_menu_ctx_destroy(gpointer data, GClosure *closure) {
    (void)closure;
    free(data);
}

void *tpz_primary_menu_button_new(
    void *adw_window,
    void (*on_action)(void *userdata, const char *action_name),
    void *userdata
) {
    static const char *const action_names[] = {
        "open",
        "save",
        "save-as",
        "print",
        "search",
        "toggle-annotate",
        "copy",
        "highlight-selection",
        "clear-selection",
        "edit-annot",
        "delete-annot",
        "open-context-link",
        "copy-context-link",
        "zoom-in",
        "zoom-out",
        "fit-width",
        "fit-page",
        "zoom-reset",
        "dual-page",
        "dark-mode",
        "rotate-cw",
        "rotate-ccw",
        "fullscreen",
        "toggle-chrome",
        "about",
    };

    GActionMap *map = G_ACTION_MAP(adw_window);
    for (size_t i = 0; i < sizeof(action_names) / sizeof(action_names[0]); i++) {
        GSimpleAction *act = g_simple_action_new(action_names[i], NULL);
        MenuActionCtx *ctx = (MenuActionCtx *)malloc(sizeof(MenuActionCtx));
        if (ctx) {
            ctx->on_action = on_action;
            ctx->userdata = userdata;
            g_signal_connect_data(
                act,
                "activate",
                G_CALLBACK(on_win_action_activate),
                ctx,
                on_menu_ctx_destroy,
                0
            );
        }
        g_action_map_add_action(map, G_ACTION(act));
        g_object_unref(act);
    }

    GMenu *root = g_menu_new();

    GMenu *doc_sec = g_menu_new();
    g_menu_append(doc_sec, "_Open…", "win.open");
    g_menu_append(doc_sec, "_Save", "win.save");
    g_menu_append(doc_sec, "Save _As…", "win.save-as");
    g_menu_append(doc_sec, "_Print…", "win.print");
    g_menu_append_section(root, NULL, G_MENU_MODEL(doc_sec));
    g_object_unref(doc_sec);

    GMenu *view_sec = g_menu_new();
    g_menu_append(view_sec, "_Dual-Page View", "win.dual-page");
    g_menu_append(view_sec, "Dark _Reading Mode", "win.dark-mode");
    g_menu_append(view_sec, "Rotate _Clockwise", "win.rotate-cw");
    g_menu_append(view_sec, "Rotate Counter-Clockwise", "win.rotate-ccw");
    g_menu_append(view_sec, "_Fullscreen", "win.fullscreen");
    g_menu_append(view_sec, "Toggle _Headerbar", "win.toggle-chrome");
    g_menu_append_section(root, NULL, G_MENU_MODEL(view_sec));
    g_object_unref(view_sec);

    GMenu *app_sec = g_menu_new();
    g_menu_append(app_sec, "_About Trapezist", "win.about");
    g_menu_append_section(root, NULL, G_MENU_MODEL(app_sec));
    g_object_unref(app_sec);

    GtkWidget *btn = gtk_menu_button_new();
    gtk_menu_button_set_icon_name(GTK_MENU_BUTTON(btn), "open-menu-symbolic");
    gtk_menu_button_set_primary(GTK_MENU_BUTTON(btn), TRUE);
    gtk_menu_button_set_menu_model(GTK_MENU_BUTTON(btn), G_MENU_MODEL(root));
    gtk_widget_set_tooltip_text(btn, "Main Menu (F10)");
    g_object_unref(root);

    return btn;
}

void tpz_show_about_dialog(void *parent_widget) {
    AdwDialog *dialog = adw_about_dialog_new();
    AdwAboutDialog *about = ADW_ABOUT_DIALOG(dialog);

    adw_about_dialog_set_application_name(about, "Trapezist");
    adw_about_dialog_set_application_icon(about, "io.arrufat.trapezist");
    adw_about_dialog_set_version(about, "0.1.0");
    adw_about_dialog_set_comments(
        about,
        "A fast, accurate, Wayland-native PDF viewer built in Zig with GTK4, Libadwaita, and MuPDF."
    );
    adw_about_dialog_set_license_type(about, GTK_LICENSE_AGPL_3_0);
    adw_about_dialog_set_copyright(about, "© 2026 Trapezist contributors");

    adw_dialog_present(dialog, GTK_WIDGET(parent_widget));
}

static gboolean unparent_popover_idle(gpointer data) {
    GtkWidget *popover = GTK_WIDGET(data);
    if (gtk_widget_get_parent(popover) != NULL) {
        gtk_widget_unparent(popover);
    }
    g_object_unref(popover);
    return G_SOURCE_REMOVE;
}

static void on_context_popover_closed(GtkPopover *popover, gpointer user_data) {
    (void)user_data;
    /* Defer unparenting so GTK4 can finish walking the parent chain to activate win.* actions */
    g_idle_add(unparent_popover_idle, g_object_ref(popover));
}

void tpz_show_context_menu(
    void *canvas_widget,
    double x,
    double y,
    int has_selection,
    int has_external_link,
    int has_annot,
    int annot_is_freetext
) {
    if (!canvas_widget) return;

    GMenu *root = g_menu_new();

    if (has_selection) {
        GMenu *sel_sec = g_menu_new();
        g_menu_append(sel_sec, "_Copy", "win.copy");
        g_menu_append(sel_sec, "_Highlight Selection", "win.highlight-selection");
        g_menu_append(sel_sec, "Clear Selection", "win.clear-selection");
        g_menu_append_section(root, NULL, G_MENU_MODEL(sel_sec));
        g_object_unref(sel_sec);
    }

    if (has_annot) {
        GMenu *annot_sec = g_menu_new();
        if (annot_is_freetext) {
            g_menu_append(annot_sec, "_Edit Text…", "win.edit-annot");
        }
        g_menu_append(annot_sec, "_Delete Annotation", "win.delete-annot");
        g_menu_append_section(root, NULL, G_MENU_MODEL(annot_sec));
        g_object_unref(annot_sec);
    }

    if (has_external_link) {
        GMenu *link_sec = g_menu_new();
        g_menu_append(link_sec, "Open _Link", "win.open-context-link");
        g_menu_append(link_sec, "Copy Link _Address", "win.copy-context-link");
        g_menu_append_section(root, NULL, G_MENU_MODEL(link_sec));
        g_object_unref(link_sec);
    }

    GMenu *zoom_sec = g_menu_new();
    g_menu_append(zoom_sec, "Zoom _In", "win.zoom-in");
    g_menu_append(zoom_sec, "Zoom _Out", "win.zoom-out");
    g_menu_append(zoom_sec, "Fit _Width", "win.fit-width");
    g_menu_append(zoom_sec, "Fit _Page", "win.fit-page");
    g_menu_append(zoom_sec, "Actual Size (100%)", "win.zoom-reset");
    g_menu_append_section(root, NULL, G_MENU_MODEL(zoom_sec));
    g_object_unref(zoom_sec);

    GMenu *view_sec = g_menu_new();
    g_menu_append(view_sec, "Rotate _Clockwise", "win.rotate-cw");
    g_menu_append(view_sec, "Rotate Counter-Clockwise", "win.rotate-ccw");
    g_menu_append(view_sec, "_Dual-Page View", "win.dual-page");
    g_menu_append(view_sec, "Dark _Reading Mode", "win.dark-mode");
    g_menu_append_section(root, NULL, G_MENU_MODEL(view_sec));
    g_object_unref(view_sec);

    GMenu *doc_sec = g_menu_new();
    g_menu_append(doc_sec, "_Find…", "win.search");
    g_menu_append(doc_sec, "_Print…", "win.print");
    g_menu_append_section(root, NULL, G_MENU_MODEL(doc_sec));
    g_object_unref(doc_sec);

    GtkWidget *popover = gtk_popover_menu_new_from_model(G_MENU_MODEL(root));
    g_object_unref(root);

    gtk_widget_set_parent(popover, GTK_WIDGET(canvas_widget));
    gtk_popover_set_has_arrow(GTK_POPOVER(popover), FALSE);
    gtk_popover_set_position(GTK_POPOVER(popover), GTK_POS_BOTTOM);
    gtk_widget_set_halign(popover, GTK_ALIGN_START);

    GdkRectangle rect = { (int)x, (int)y, 1, 1 };
    gtk_popover_set_pointing_to(GTK_POPOVER(popover), &rect);
    g_signal_connect(popover, "closed", G_CALLBACK(on_context_popover_closed), NULL);
    gtk_popover_popup(GTK_POPOVER(popover));
}

void tpz_show_annot_list_context_menu(
    void *list_widget,
    void *anchor_parent,
    double x,
    double y,
    int is_freetext
) {
    if (!list_widget || !anchor_parent) return;

    GMenu *root = g_menu_new();
    if (is_freetext) {
        g_menu_append(root, "_Edit Text…", "win.edit-annot");
    }
    g_menu_append(root, "_Delete Annotation", "win.delete-annot");

    GtkWidget *popover = gtk_popover_menu_new_from_model(G_MENU_MODEL(root));
    g_object_unref(root);

    graphene_point_t src_pt = GRAPHENE_POINT_INIT((float)x, (float)y);
    graphene_point_t dst_pt = GRAPHENE_POINT_INIT((float)x, (float)y);
    gtk_widget_compute_point(GTK_WIDGET(list_widget), GTK_WIDGET(anchor_parent), &src_pt, &dst_pt);

    gtk_widget_set_parent(popover, GTK_WIDGET(anchor_parent));
    gtk_popover_set_has_arrow(GTK_POPOVER(popover), FALSE);
    gtk_popover_set_position(GTK_POPOVER(popover), GTK_POS_BOTTOM);
    gtk_widget_set_halign(popover, GTK_ALIGN_START);

    GdkRectangle rect = { (int)dst_pt.x, (int)dst_pt.y, 1, 1 };
    gtk_popover_set_pointing_to(GTK_POPOVER(popover), &rect);
    g_signal_connect(popover, "closed", G_CALLBACK(on_context_popover_closed), NULL);
    gtk_popover_popup(GTK_POPOVER(popover));
}

typedef struct IdleOnceData {
    void (*fn)(void *);
    void *userdata;
} IdleOnceData;

static gboolean idle_once_trampoline(gpointer data) {
    IdleOnceData *d = (IdleOnceData *)data;
    void (*fn)(void *) = d->fn;
    void *ud = d->userdata;
    free(d);
    if (fn) fn(ud);
    return G_SOURCE_REMOVE;
}

void tpz_idle_add_once(void (*fn)(void *userdata), void *userdata) {
    IdleOnceData *d = (IdleOnceData *)malloc(sizeof(IdleOnceData));
    if (!d) return;
    d->fn = fn;
    d->userdata = userdata;
    g_idle_add(idle_once_trampoline, d);
}

/* ---- Collapsible GTK4/Libadwaita Annotation Toolbar ---- */

struct TpzAnnotBar {
    GtkWidget *revealer;
    AdwToggleGroup *toggle_group;
    GtkWidget *color_btn;
    GtkWidget *font_btn;
    GtkWidget *width_box;
    GtkWidget *width_spin;
    GtkWidget *undo_btn;
    GtkWidget *redo_btn;
    GtkWidget *save_btn;
    int updating;
    TpzAnnotBarCallbacks cb;
    void *userdata;
};

static void annot_bar_update_option_visibility(TpzAnnotBar *bar, int tool) {
    gtk_widget_set_visible(bar->color_btn, tool != 0);
    gtk_widget_set_visible(bar->font_btn, tool == 2);
    gtk_widget_set_visible(bar->width_box, tool == 3);
}

static void on_annot_tool_notify(GObject *obj, GParamSpec *pspec, gpointer user_data) {
    (void)pspec;
    TpzAnnotBar *bar = (TpzAnnotBar *)user_data;
    if (!bar || bar->updating) return;
    guint active = adw_toggle_group_get_active(ADW_TOGGLE_GROUP(obj));
    int tool = (active <= 3) ? (int)active : 0;
    annot_bar_update_option_visibility(bar, tool);
    if (bar->cb.on_tool_changed) {
        bar->cb.on_tool_changed(bar->userdata, tool);
    }
}

static void on_annot_color_notify(GObject *obj, GParamSpec *pspec, gpointer user_data) {
    (void)pspec;
    TpzAnnotBar *bar = (TpzAnnotBar *)user_data;
    if (!bar || bar->updating) return;
    const GdkRGBA *rgba = gtk_color_dialog_button_get_rgba(GTK_COLOR_DIALOG_BUTTON(obj));
    if (rgba && bar->cb.on_color_changed) {
        bar->cb.on_color_changed(bar->userdata, rgba->red, rgba->green, rgba->blue);
    }
}

static const char *map_pango_font_to_pdf_base14(const PangoFontDescription *desc) {
    if (!desc) return "Helv";
    const char *fam = pango_font_description_get_family(desc);
    int bold = pango_font_description_get_weight(desc) >= PANGO_WEIGHT_SEMIBOLD;
    int italic = pango_font_description_get_style(desc) != PANGO_STYLE_NORMAL;

    int is_mono = 0;
    int is_serif = 0;
    if (fam) {
        char *low = g_ascii_strdown(fam, -1);
        if (low) {
            if (strstr(low, "mono") || strstr(low, "courier") || strstr(low, "consola") ||
                strstr(low, "code") || strstr(low, "hack") || strstr(low, "menlo") ||
                strstr(low, "inconsolata") || strstr(low, "iosevka")) {
                is_mono = 1;
            } else if ((strstr(low, "serif") && !strstr(low, "sans")) ||
                       strstr(low, "times") || strstr(low, "georgia") ||
                       strstr(low, "garamond") || strstr(low, "palatino") ||
                       strstr(low, "charter") || strstr(low, "cambria") ||
                       strstr(low, "baskerville") || strstr(low, "bookman")) {
                is_serif = 1;
            }
            g_free(low);
        }
    }

    if (is_mono) {
        if (bold && italic) return "CoBI";
        if (bold) return "CoBo";
        if (italic) return "CoOb";
        return "Cour";
    }
    if (is_serif) {
        if (bold && italic) return "TiBI";
        if (bold) return "TiBo";
        if (italic) return "TiIt";
        return "TiRo";
    }
    if (bold && italic) return "HeBI";
    if (bold) return "HeBo";
    if (italic) return "HeOb";
    return "Helv";
}

static void on_annot_font_notify(GObject *obj, GParamSpec *pspec, gpointer user_data) {
    (void)pspec;
    TpzAnnotBar *bar = (TpzAnnotBar *)user_data;
    if (!bar || bar->updating) return;
    PangoFontDescription *desc = gtk_font_dialog_button_get_font_desc(GTK_FONT_DIALOG_BUTTON(obj));
    if (!desc) return;
    const char *pdf_font = map_pango_font_to_pdf_base14(desc);
    double size_pt = (double)pango_font_description_get_size(desc) / (double)PANGO_SCALE;
    if (size_pt < 6.0) size_pt = 12.0;
    if (size_pt > 72.0) size_pt = 72.0;
    if (bar->cb.on_font_changed) {
        bar->cb.on_font_changed(bar->userdata, pdf_font, (float)size_pt);
    }
}

static void on_annot_stroke_width_changed(GtkSpinButton *spin, gpointer user_data) {
    TpzAnnotBar *bar = (TpzAnnotBar *)user_data;
    if (!bar || bar->updating) return;
    if (bar->cb.on_stroke_width_changed) {
        bar->cb.on_stroke_width_changed(bar->userdata, (float)gtk_spin_button_get_value(spin));
    }
}

static void on_annot_undo_clicked(GtkButton *btn, gpointer user_data) {
    (void)btn;
    TpzAnnotBar *bar = (TpzAnnotBar *)user_data;
    if (bar && bar->cb.on_undo_clicked) {
        bar->cb.on_undo_clicked(bar->userdata);
    }
}

static void on_annot_redo_clicked(GtkButton *btn, gpointer user_data) {
    (void)btn;
    TpzAnnotBar *bar = (TpzAnnotBar *)user_data;
    if (bar && bar->cb.on_redo_clicked) {
        bar->cb.on_redo_clicked(bar->userdata);
    }
}

static void on_annot_save_clicked(GtkButton *btn, gpointer user_data) {
    (void)btn;
    TpzAnnotBar *bar = (TpzAnnotBar *)user_data;
    if (bar && bar->cb.on_save_clicked) {
        bar->cb.on_save_clicked(bar->userdata);
    }
}

TpzAnnotBar *tpz_annot_bar_new(const TpzAnnotBarCallbacks *callbacks, void *userdata) {
    TpzAnnotBar *bar = (TpzAnnotBar *)calloc(1, sizeof(TpzAnnotBar));
    if (!bar) return NULL;
    if (callbacks) bar->cb = *callbacks;
    bar->userdata = userdata;

    GtkWidget *revealer = gtk_revealer_new();
    gtk_revealer_set_transition_type(GTK_REVEALER(revealer), GTK_REVEALER_TRANSITION_TYPE_SLIDE_DOWN);
    gtk_revealer_set_reveal_child(GTK_REVEALER(revealer), FALSE);

    GtkWidget *box = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 8);
    gtk_widget_add_css_class(box, "toolbar");
    gtk_widget_set_halign(box, GTK_ALIGN_CENTER);
    gtk_widget_set_margin_top(box, 2);
    gtk_widget_set_margin_bottom(box, 4);

    AdwToggleGroup *group = ADW_TOGGLE_GROUP(adw_toggle_group_new());
    const char *icons[4] = {
        "edit-select-symbolic",
        "format-text-underline-symbolic",
        "insert-text-symbolic",
        "document-edit-symbolic"
    };
    const char *names[4] = { "select", "highlight", "text", "draw" };
    const char *tips[4] = {
        "Select — select text, click links, or edit annotations",
        "Highlight — drag over text to highlight",
        "Text — click anywhere to add text",
        "Draw — freehand draw or sign (nearby strokes auto-group)"
    };
    for (int i = 0; i < 4; i++) {
        AdwToggle *t = adw_toggle_new();
        adw_toggle_set_icon_name(t, icons[i]);
        adw_toggle_set_name(t, names[i]);
        adw_toggle_set_tooltip(t, tips[i]);
        adw_toggle_group_add(group, t);
    }
    adw_toggle_group_set_active(group, 0);
    gtk_box_append(GTK_BOX(box), GTK_WIDGET(group));

    GtkColorDialog *cdlg = gtk_color_dialog_new();
    gtk_color_dialog_set_with_alpha(cdlg, FALSE);
    GtkWidget *color_btn = gtk_color_dialog_button_new(cdlg);
    gtk_widget_set_tooltip_text(color_btn, "Annotation Color");
    GdkRGBA init_col = { 1.0f, 0.92f, 0.25f, 1.0f };
    gtk_color_dialog_button_set_rgba(GTK_COLOR_DIALOG_BUTTON(color_btn), &init_col);
    gtk_box_append(GTK_BOX(box), color_btn);

    GtkFontDialog *fdlg = gtk_font_dialog_new();
    GtkWidget *font_btn = gtk_font_dialog_button_new(fdlg);
    PangoFontDescription *init_desc = pango_font_description_from_string("Sans 12");
    gtk_font_dialog_button_set_font_desc(GTK_FONT_DIALOG_BUTTON(font_btn), init_desc);
    pango_font_description_free(init_desc);
    gtk_widget_set_tooltip_text(font_btn, "Text Font & Size");
    gtk_box_append(GTK_BOX(box), font_btn);

    GtkWidget *width_box = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 4);
    GtkWidget *width_spin = gtk_spin_button_new_with_range(0.5, 12.0, 0.5);
    gtk_spin_button_set_value(GTK_SPIN_BUTTON(width_spin), 2.0);
    gtk_spin_button_set_digits(GTK_SPIN_BUTTON(width_spin), 1);
    gtk_widget_set_tooltip_text(width_spin, "Stroke Width (pt)");
    gtk_box_append(GTK_BOX(width_box), width_spin);
    gtk_box_append(GTK_BOX(box), width_box);

    GtkWidget *sep = gtk_separator_new(GTK_ORIENTATION_VERTICAL);
    gtk_box_append(GTK_BOX(box), sep);

    GtkWidget *undo_box = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 0);
    gtk_widget_add_css_class(undo_box, "linked");
    GtkWidget *undo_btn = gtk_button_new_from_icon_name("edit-undo-symbolic");
    gtk_widget_set_tooltip_text(undo_btn, "Undo (Ctrl+Z)");
    gtk_widget_set_sensitive(undo_btn, FALSE);
    GtkWidget *redo_btn = gtk_button_new_from_icon_name("edit-redo-symbolic");
    gtk_widget_set_tooltip_text(redo_btn, "Redo (Ctrl+Shift+Z)");
    gtk_widget_set_sensitive(redo_btn, FALSE);
    gtk_box_append(GTK_BOX(undo_box), undo_btn);
    gtk_box_append(GTK_BOX(undo_box), redo_btn);
    gtk_box_append(GTK_BOX(box), undo_box);

    GtkWidget *save_btn = gtk_button_new_from_icon_name("document-save-symbolic");
    gtk_widget_set_tooltip_text(save_btn, "Save PDF (Ctrl+S)");
    gtk_widget_set_sensitive(save_btn, FALSE);
    gtk_box_append(GTK_BOX(box), save_btn);

    gtk_revealer_set_child(GTK_REVEALER(revealer), box);

    bar->revealer = revealer;
    bar->toggle_group = group;
    bar->color_btn = color_btn;
    bar->font_btn = font_btn;
    bar->width_box = width_box;
    bar->width_spin = width_spin;
    bar->undo_btn = undo_btn;
    bar->redo_btn = redo_btn;
    bar->save_btn = save_btn;

    annot_bar_update_option_visibility(bar, 0);

    g_signal_connect(group, "notify::active", G_CALLBACK(on_annot_tool_notify), bar);
    g_signal_connect(color_btn, "notify::rgba", G_CALLBACK(on_annot_color_notify), bar);
    g_signal_connect(font_btn, "notify::font-desc", G_CALLBACK(on_annot_font_notify), bar);
    g_signal_connect(width_spin, "value-changed", G_CALLBACK(on_annot_stroke_width_changed), bar);
    g_signal_connect(undo_btn, "clicked", G_CALLBACK(on_annot_undo_clicked), bar);
    g_signal_connect(redo_btn, "clicked", G_CALLBACK(on_annot_redo_clicked), bar);
    g_signal_connect(save_btn, "clicked", G_CALLBACK(on_annot_save_clicked), bar);

    return bar;
}

void *tpz_annot_bar_widget(TpzAnnotBar *bar) {
    return bar ? bar->revealer : NULL;
}

void tpz_annot_bar_set_revealed(TpzAnnotBar *bar, int revealed) {
    if (!bar || !bar->revealer) return;
    gtk_revealer_set_reveal_child(GTK_REVEALER(bar->revealer), revealed ? TRUE : FALSE);
}

int tpz_annot_bar_get_revealed(TpzAnnotBar *bar) {
    if (!bar || !bar->revealer) return 0;
    return gtk_revealer_get_reveal_child(GTK_REVEALER(bar->revealer)) ? 1 : 0;
}

void tpz_annot_bar_set_tool(TpzAnnotBar *bar, int tool) {
    if (!bar || !bar->toggle_group) return;
    if (tool < 0 || tool > 3) tool = 0;
    bar->updating = 1;
    adw_toggle_group_set_active(bar->toggle_group, (guint)tool);
    annot_bar_update_option_visibility(bar, tool);
    bar->updating = 0;
}

void tpz_annot_bar_set_color(TpzAnnotBar *bar, float r, float g, float b) {
    if (!bar || !bar->color_btn) return;
    bar->updating = 1;
    GdkRGBA rgba = { r, g, b, 1.0f };
    gtk_color_dialog_button_set_rgba(GTK_COLOR_DIALOG_BUTTON(bar->color_btn), &rgba);
    bar->updating = 0;
}

void tpz_annot_bar_set_dirty(TpzAnnotBar *bar, int dirty) {
    if (!bar || !bar->save_btn) return;
    gtk_widget_set_sensitive(bar->save_btn, dirty ? TRUE : FALSE);
    if (dirty) {
        gtk_widget_add_css_class(bar->save_btn, "suggested-action");
    } else {
        gtk_widget_remove_css_class(bar->save_btn, "suggested-action");
    }
}

void tpz_annot_bar_set_undo_redo(TpzAnnotBar *bar, int can_undo, int can_redo) {
    if (!bar) return;
    if (bar->undo_btn) gtk_widget_set_sensitive(bar->undo_btn, can_undo ? TRUE : FALSE);
    if (bar->redo_btn) gtk_widget_set_sensitive(bar->redo_btn, can_redo ? TRUE : FALSE);
}

void tpz_annot_bar_free(TpzAnnotBar *bar) {
    free(bar);
}

/* ---- Inline FreeText / AcroForm Text Editor Popover ---- */

typedef struct TextAnnotPopoverData {
    GtkWidget *popover;
    GtkTextBuffer *buffer;
    void (*on_apply)(void *, const char *);
    void (*on_delete)(void *);
    void *userdata;
    int handled;
} TextAnnotPopoverData;

static void text_annot_apply(TextAnnotPopoverData *d) {
    if (!d || d->handled) return;
    d->handled = 1;
    GtkTextIter start, end;
    gtk_text_buffer_get_bounds(d->buffer, &start, &end);
    char *text = gtk_text_buffer_get_text(d->buffer, &start, &end, FALSE);
    if (d->on_apply) {
        d->on_apply(d->userdata, text ? text : "");
    }
    g_free(text);
    gtk_popover_popdown(GTK_POPOVER(d->popover));
}

static void on_text_annot_apply_clicked(GtkButton *btn, gpointer user_data) {
    (void)btn;
    text_annot_apply((TextAnnotPopoverData *)user_data);
}

static void on_text_annot_cancel_clicked(GtkButton *btn, gpointer user_data) {
    (void)btn;
    TextAnnotPopoverData *d = (TextAnnotPopoverData *)user_data;
    if (d) {
        d->handled = 1;
        gtk_popover_popdown(GTK_POPOVER(d->popover));
    }
}

static void on_text_annot_delete_clicked(GtkButton *btn, gpointer user_data) {
    (void)btn;
    TextAnnotPopoverData *d = (TextAnnotPopoverData *)user_data;
    if (!d || d->handled) return;
    d->handled = 1;
    if (d->on_delete) {
        d->on_delete(d->userdata);
    }
    gtk_popover_popdown(GTK_POPOVER(d->popover));
}

static gboolean on_text_annot_key_pressed(
    GtkEventControllerKey *ctrl,
    guint keyval,
    guint keycode,
    GdkModifierType state,
    gpointer user_data
) {
    (void)ctrl;
    (void)keycode;
    TextAnnotPopoverData *d = (TextAnnotPopoverData *)user_data;
    if (keyval == GDK_KEY_Escape) {
        d->handled = 1;
        gtk_popover_popdown(GTK_POPOVER(d->popover));
        return TRUE;
    }
    if ((keyval == GDK_KEY_Return || keyval == GDK_KEY_KP_Enter) && (state & GDK_CONTROL_MASK)) {
        text_annot_apply(d);
        return TRUE;
    }
    return FALSE;
}

static void on_text_annot_popover_closed(GtkPopover *popover, gpointer user_data) {
    TextAnnotPopoverData *d = (TextAnnotPopoverData *)user_data;
    free(d);
    g_idle_add(unparent_popover_idle, g_object_ref(popover));
}

void tpz_show_text_annot_popover(
    void *canvas_widget,
    double x,
    double y,
    const char *title,
    const char *initial_text,
    int allow_delete,
    void (*on_apply)(void *userdata, const char *text),
    void (*on_delete)(void *userdata),
    void *userdata
) {
    if (!canvas_widget) return;

    TextAnnotPopoverData *d = (TextAnnotPopoverData *)calloc(1, sizeof(TextAnnotPopoverData));
    if (!d) return;
    d->on_apply = on_apply;
    d->on_delete = on_delete;
    d->userdata = userdata;

    GtkWidget *popover = gtk_popover_new();
    gtk_widget_set_parent(popover, GTK_WIDGET(canvas_widget));
    gtk_popover_set_position(GTK_POPOVER(popover), GTK_POS_BOTTOM);
    GdkRectangle rect = { (int)x, (int)y, 1, 1 };
    gtk_popover_set_pointing_to(GTK_POPOVER(popover), &rect);
    d->popover = popover;

    GtkWidget *vbox = gtk_box_new(GTK_ORIENTATION_VERTICAL, 8);
    gtk_widget_set_margin_top(vbox, 8);
    gtk_widget_set_margin_bottom(vbox, 8);
    gtk_widget_set_margin_start(vbox, 8);
    gtk_widget_set_margin_end(vbox, 8);

    if (title && title[0]) {
        GtkWidget *hdr = gtk_label_new(title);
        gtk_widget_add_css_class(hdr, "heading");
        gtk_widget_set_halign(hdr, GTK_ALIGN_START);
        gtk_box_append(GTK_BOX(vbox), hdr);
    }

    GtkWidget *scrolled = gtk_scrolled_window_new();
    gtk_scrolled_window_set_has_frame(GTK_SCROLLED_WINDOW(scrolled), TRUE);
    gtk_scrolled_window_set_policy(GTK_SCROLLED_WINDOW(scrolled), GTK_POLICY_AUTOMATIC, GTK_POLICY_AUTOMATIC);
    gtk_widget_set_size_request(scrolled, 260, 84);

    GtkWidget *tv = gtk_text_view_new();
    gtk_text_view_set_wrap_mode(GTK_TEXT_VIEW(tv), GTK_WRAP_WORD_CHAR);
    gtk_text_view_set_left_margin(GTK_TEXT_VIEW(tv), 6);
    gtk_text_view_set_right_margin(GTK_TEXT_VIEW(tv), 6);
    gtk_text_view_set_top_margin(GTK_TEXT_VIEW(tv), 4);
    gtk_text_view_set_bottom_margin(GTK_TEXT_VIEW(tv), 4);
    GtkTextBuffer *buf = gtk_text_view_get_buffer(GTK_TEXT_VIEW(tv));
    d->buffer = buf;
    if (initial_text && initial_text[0]) {
        gtk_text_buffer_set_text(buf, initial_text, -1);
    }
    gtk_scrolled_window_set_child(GTK_SCROLLED_WINDOW(scrolled), tv);
    gtk_box_append(GTK_BOX(vbox), scrolled);

    GtkEventController *key_ctrl = gtk_event_controller_key_new();
    g_signal_connect(key_ctrl, "key-pressed", G_CALLBACK(on_text_annot_key_pressed), d);
    gtk_widget_add_controller(tv, key_ctrl);

    GtkWidget *btn_row = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 6);
    if (allow_delete && on_delete) {
        GtkWidget *del_btn = gtk_button_new_with_label("Delete");
        gtk_widget_add_css_class(del_btn, "destructive-action");
        g_signal_connect(del_btn, "clicked", G_CALLBACK(on_text_annot_delete_clicked), d);
        gtk_box_append(GTK_BOX(btn_row), del_btn);
    }

    GtkWidget *spacer = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 0);
    gtk_widget_set_hexpand(spacer, TRUE);
    gtk_box_append(GTK_BOX(btn_row), spacer);

    GtkWidget *cancel_btn = gtk_button_new_with_label("Cancel");
    g_signal_connect(cancel_btn, "clicked", G_CALLBACK(on_text_annot_cancel_clicked), d);
    gtk_box_append(GTK_BOX(btn_row), cancel_btn);

    GtkWidget *apply_btn = gtk_button_new_with_label("Apply");
    gtk_widget_add_css_class(apply_btn, "suggested-action");
    gtk_widget_set_tooltip_text(apply_btn, "Apply (Ctrl+Enter)");
    g_signal_connect(apply_btn, "clicked", G_CALLBACK(on_text_annot_apply_clicked), d);
    gtk_box_append(GTK_BOX(btn_row), apply_btn);

    gtk_box_append(GTK_BOX(vbox), btn_row);
    gtk_popover_set_child(GTK_POPOVER(popover), vbox);

    g_signal_connect(popover, "closed", G_CALLBACK(on_text_annot_popover_closed), d);
    gtk_popover_popup(GTK_POPOVER(popover));
    gtk_widget_grab_focus(tv);
}

/* ---- Native Save As Dialog ---- */

typedef struct SaveDialogData {
    void (*on_chosen)(void *, const char *);
    void *userdata;
} SaveDialogData;

static void on_save_dialog_finish(GObject *source, GAsyncResult *res, gpointer user_data) {
    SaveDialogData *d = (SaveDialogData *)user_data;
    GError *err = NULL;
    GFile *file = gtk_file_dialog_save_finish(GTK_FILE_DIALOG(source), res, &err);
    if (err) {
        g_error_free(err);
    } else if (file) {
        char *path = g_file_get_path(file);
        if (path && d->on_chosen) {
            d->on_chosen(d->userdata, path);
        }
        g_free(path);
        g_object_unref(file);
    }
    free(d);
}

void tpz_show_save_dialog(
    void *parent_window,
    const char *initial_name,
    void (*on_chosen)(void *userdata, const char *path),
    void *userdata
) {
    SaveDialogData *d = (SaveDialogData *)calloc(1, sizeof(SaveDialogData));
    if (!d) return;
    d->on_chosen = on_chosen;
    d->userdata = userdata;

    GtkFileDialog *dialog = gtk_file_dialog_new();
    gtk_file_dialog_set_title(dialog, "Save PDF As");
    if (initial_name && initial_name[0]) {
        gtk_file_dialog_set_initial_name(dialog, initial_name);
    }

    GtkFileFilter *filter = gtk_file_filter_new();
    gtk_file_filter_set_name(filter, "PDF Documents");
    gtk_file_filter_add_mime_type(filter, "application/pdf");
    gtk_file_filter_add_suffix(filter, "pdf");

    GListStore *filters = g_list_store_new(GTK_TYPE_FILE_FILTER);
    g_list_store_append(filters, filter);
    g_object_unref(filter);
    gtk_file_dialog_set_filters(dialog, G_LIST_MODEL(filters));
    g_object_unref(filters);

    gtk_file_dialog_save(
        dialog,
        parent_window ? GTK_WINDOW(parent_window) : NULL,
        NULL,
        on_save_dialog_finish,
        d
    );
    g_object_unref(dialog);
}

/* ---- Unsaved Changes Confirmation Dialog ---- */

typedef struct UnsavedPromptData {
    void (*on_choice)(void *, int);
    void *userdata;
} UnsavedPromptData;

static void on_unsaved_dialog_response(AdwAlertDialog *dialog, const char *response, gpointer user_data) {
    (void)dialog;
    UnsavedPromptData *d = (UnsavedPromptData *)user_data;
    int choice = 0; /* cancel */
    if (g_strcmp0(response, "discard") == 0) choice = 1;
    else if (g_strcmp0(response, "save") == 0) choice = 2;
    if (d->on_choice) {
        d->on_choice(d->userdata, choice);
    }
    free(d);
}

void tpz_prompt_unsaved_changes(
    void *parent_widget,
    void (*on_choice)(void *userdata, int choice),
    void *userdata
) {
    UnsavedPromptData *d = (UnsavedPromptData *)calloc(1, sizeof(UnsavedPromptData));
    if (!d) return;
    d->on_choice = on_choice;
    d->userdata = userdata;

    AdwDialog *dialog = adw_alert_dialog_new(
        "Save Changes?",
        "This PDF has unsaved annotations or form edits. Changes that are not saved will be permanently lost."
    );
    AdwAlertDialog *alert = ADW_ALERT_DIALOG(dialog);
    adw_alert_dialog_add_response(alert, "discard", "Discard");
    adw_alert_dialog_add_response(alert, "cancel", "Cancel");
    adw_alert_dialog_add_response(alert, "save", "Save");
    adw_alert_dialog_set_response_appearance(alert, "discard", ADW_RESPONSE_DESTRUCTIVE);
    adw_alert_dialog_set_response_appearance(alert, "save", ADW_RESPONSE_SUGGESTED);
    adw_alert_dialog_set_default_response(alert, "save");
    adw_alert_dialog_set_close_response(alert, "cancel");

    g_signal_connect(alert, "response", G_CALLBACK(on_unsaved_dialog_response), d);
    adw_dialog_present(dialog, GTK_WIDGET(parent_widget));
}

void tpz_setup_adaptive_sidebar(void *adw_window, void *overlay_split_view) {
    if (!adw_window || !overlay_split_view) return;
    AdwOverlaySplitView *sv = ADW_OVERLAY_SPLIT_VIEW(overlay_split_view);

    adw_overlay_split_view_set_collapsed(sv, FALSE);
    adw_overlay_split_view_set_min_sidebar_width(sv, 260.0);
    adw_overlay_split_view_set_max_sidebar_width(sv, 340.0);
    adw_overlay_split_view_set_sidebar_width_fraction(sv, 0.25);

    AdwBreakpointCondition *cond = adw_breakpoint_condition_new_length(
        ADW_BREAKPOINT_CONDITION_MAX_WIDTH,
        760.0,
        ADW_LENGTH_UNIT_SP
    );
    AdwBreakpoint *bp = adw_breakpoint_new(cond);
    GValue collapsed_true = G_VALUE_INIT;
    g_value_init(&collapsed_true, G_TYPE_BOOLEAN);
    g_value_set_boolean(&collapsed_true, TRUE);
    adw_breakpoint_add_setter(bp, G_OBJECT(sv), "collapsed", &collapsed_true);
    g_value_unset(&collapsed_true);

    adw_application_window_add_breakpoint(ADW_APPLICATION_WINDOW(adw_window), bp);
}
