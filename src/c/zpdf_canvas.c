#include "zpdf_canvas.h"

#include <adwaita.h>
#include <gtk/gtk.h>
#include <math.h>
#include <stdlib.h>

struct _ZpdfCanvas {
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

    ZpdfCanvasCallbacks cb;
    void *userdata;
};

#define ZPDF_TYPE_CANVAS (zpdf_canvas_get_type())
G_DECLARE_FINAL_TYPE(ZpdfCanvas, zpdf_canvas, ZPDF, CANVAS, GtkWidget)

enum {
    PROP_0,
    PROP_HADJUSTMENT,
    PROP_VADJUSTMENT,
    PROP_HSCROLL_POLICY,
    PROP_VSCROLL_POLICY,
};

static void zpdf_canvas_scrollable_init(GtkScrollableInterface *iface) {
    (void)iface;
}

G_DEFINE_TYPE_WITH_CODE(
    ZpdfCanvas,
    zpdf_canvas,
    GTK_TYPE_WIDGET,
    G_IMPLEMENT_INTERFACE(GTK_TYPE_SCROLLABLE, zpdf_canvas_scrollable_init)
)

static void update_adjustments(ZpdfCanvas *self) {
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
    ZpdfCanvas *self = ZPDF_CANVAS(user_data);
    double sx = self->hadjustment ? gtk_adjustment_get_value(self->hadjustment) : 0.0;
    double sy = self->vadjustment ? gtk_adjustment_get_value(self->vadjustment) : 0.0;
    if (self->cb.on_scroll) {
        self->cb.on_scroll(self->userdata, sx, sy);
    }
    gtk_widget_queue_draw(GTK_WIDGET(self));
}

static void set_adjustment(ZpdfCanvas *self, GtkAdjustment **slot, gulong *handler, GtkAdjustment *adj) {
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
    ZpdfCanvas *self = ZPDF_CANVAS(user_data);
    double scale = gdk_surface_get_scale(GDK_SURFACE(obj));
    if (scale <= 0.0) scale = 1.0;
    if (self->cb.on_scale_changed) {
        self->cb.on_scale_changed(self->userdata, scale);
    }
    gtk_widget_queue_draw(GTK_WIDGET(self));
}

static void zpdf_canvas_realize(GtkWidget *widget) {
    GTK_WIDGET_CLASS(zpdf_canvas_parent_class)->realize(widget);

    ZpdfCanvas *self = ZPDF_CANVAS(widget);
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

static void zpdf_canvas_unrealize(GtkWidget *widget) {
    ZpdfCanvas *self = ZPDF_CANVAS(widget);
    if (self->watched_surface) {
        if (self->scale_handler) {
            g_signal_handler_disconnect(self->watched_surface, self->scale_handler);
            self->scale_handler = 0;
        }
        g_object_unref(self->watched_surface);
        self->watched_surface = NULL;
    }
    GTK_WIDGET_CLASS(zpdf_canvas_parent_class)->unrealize(widget);
}

static void zpdf_canvas_size_allocate(GtkWidget *widget, int width, int height, int baseline) {
    (void)baseline;
    ZpdfCanvas *self = ZPDF_CANVAS(widget);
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

static void zpdf_canvas_snapshot(GtkWidget *widget, GtkSnapshot *snapshot) {
    ZpdfCanvas *self = ZPDF_CANVAS(widget);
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

static void zpdf_canvas_get_property(GObject *object, guint prop_id, GValue *value, GParamSpec *pspec) {
    ZpdfCanvas *self = ZPDF_CANVAS(object);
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

static void zpdf_canvas_set_property(GObject *object, guint prop_id, const GValue *value, GParamSpec *pspec) {
    ZpdfCanvas *self = ZPDF_CANVAS(object);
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

static void zpdf_canvas_dispose(GObject *object) {
    ZpdfCanvas *self = ZPDF_CANVAS(object);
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
    G_OBJECT_CLASS(zpdf_canvas_parent_class)->dispose(object);
}

static void zpdf_canvas_class_init(ZpdfCanvasClass *klass) {
    GObjectClass *obj_class = G_OBJECT_CLASS(klass);
    GtkWidgetClass *widget_class = GTK_WIDGET_CLASS(klass);

    obj_class->get_property = zpdf_canvas_get_property;
    obj_class->set_property = zpdf_canvas_set_property;
    obj_class->dispose = zpdf_canvas_dispose;

    widget_class->realize = zpdf_canvas_realize;
    widget_class->unrealize = zpdf_canvas_unrealize;
    widget_class->size_allocate = zpdf_canvas_size_allocate;
    widget_class->snapshot = zpdf_canvas_snapshot;

    g_object_class_override_property(obj_class, PROP_HADJUSTMENT, "hadjustment");
    g_object_class_override_property(obj_class, PROP_VADJUSTMENT, "vadjustment");
    g_object_class_override_property(obj_class, PROP_HSCROLL_POLICY, "hscroll-policy");
    g_object_class_override_property(obj_class, PROP_VSCROLL_POLICY, "vscroll-policy");
}

static void zpdf_canvas_init(ZpdfCanvas *self) {
    self->hscroll_policy = GTK_SCROLL_NATURAL;
    self->vscroll_policy = GTK_SCROLL_NATURAL;
    gtk_widget_set_overflow(GTK_WIDGET(self), GTK_OVERFLOW_HIDDEN);
    gtk_widget_set_focusable(GTK_WIDGET(self), TRUE);
    gtk_widget_set_hexpand(GTK_WIDGET(self), TRUE);
    gtk_widget_set_vexpand(GTK_WIDGET(self), TRUE);
}

/* ---- Public C API for Zig ---- */

void *zpdf_canvas_new(const ZpdfCanvasCallbacks *callbacks, void *userdata) {
    ZpdfCanvas *self = g_object_new(ZPDF_TYPE_CANVAS, NULL);
    if (callbacks) {
        self->cb = *callbacks;
    }
    self->userdata = userdata;
    return self;
}

void zpdf_canvas_set_virtual_size(void *canvas_widget, double width, double height) {
    ZpdfCanvas *self = ZPDF_CANVAS(canvas_widget);
    self->virtual_width = width;
    self->virtual_height = height;
    update_adjustments(self);
}

void zpdf_canvas_get_scroll(void *canvas_widget, double *out_x, double *out_y) {
    ZpdfCanvas *self = ZPDF_CANVAS(canvas_widget);
    if (out_x) *out_x = self->hadjustment ? gtk_adjustment_get_value(self->hadjustment) : 0.0;
    if (out_y) *out_y = self->vadjustment ? gtk_adjustment_get_value(self->vadjustment) : 0.0;
}

void zpdf_canvas_set_scroll(void *canvas_widget, double x, double y) {
    ZpdfCanvas *self = ZPDF_CANVAS(canvas_widget);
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

void zpdf_canvas_scroll_by(void *canvas_widget, double dx, double dy) {
    double sx = 0.0, sy = 0.0;
    zpdf_canvas_get_scroll(canvas_widget, &sx, &sy);
    zpdf_canvas_set_scroll(canvas_widget, sx + dx, sy + dy);
}

void zpdf_canvas_get_viewport(void *canvas_widget, int *out_w, int *out_h) {
    GtkWidget *w = GTK_WIDGET(canvas_widget);
    if (out_w) *out_w = gtk_widget_get_width(w);
    if (out_h) *out_h = gtk_widget_get_height(w);
}

double zpdf_canvas_get_surface_scale(void *canvas_widget) {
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

void zpdf_canvas_queue_draw(void *canvas_widget) {
    gtk_widget_queue_draw(GTK_WIDGET(canvas_widget));
}

void *zpdf_texture_from_rgba(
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

void zpdf_texture_unref(void *texture) {
    if (texture) {
        g_object_unref(texture);
    }
}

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
) {
    GtkSnapshot *snap = GTK_SNAPSHOT(gtk_snapshot);
    GdkRGBA color = { r, g, b, a };
    graphene_rect_t bounds = GRAPHENE_RECT_INIT(x, y, w, h);
    gtk_snapshot_append_color(snap, &color, &bounds);
}

void zpdf_snapshot_draw_page_shadow(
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

void zpdf_snapshot_draw_texture(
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

void zpdf_canvas_set_pointer_cursor(void *canvas_widget, int is_pointer) {
    GtkWidget *w = GTK_WIDGET(canvas_widget);
    if (is_pointer) {
        gtk_widget_set_cursor_from_name(w, "pointer");
    } else {
        gtk_widget_set_cursor(w, NULL);
    }
}

void zpdf_launch_uri(void *gtk_window, const char *uri) {
    if (!uri) return;
    GtkUriLauncher *launcher = gtk_uri_launcher_new(uri);
    gtk_uri_launcher_launch(launcher, gtk_window ? GTK_WINDOW(gtk_window) : NULL, NULL, NULL, NULL);
    g_object_unref(launcher);
}

void zpdf_clipboard_set_text(void *widget, const char *utf8) {
    if (!widget || !utf8) return;
    GdkClipboard *clipboard = gtk_widget_get_clipboard(GTK_WIDGET(widget));
    if (clipboard) {
        gdk_clipboard_set_text(clipboard, utf8);
    }
}

typedef struct ZpdfFileMonitor {
    GFileMonitor *monitor;
    gulong handler_id;
    guint timeout_id;
    void (*on_changed)(void *);
    void *userdata;
} ZpdfFileMonitor;

static gboolean file_monitor_debounce_cb(gpointer data) {
    ZpdfFileMonitor *fm = (ZpdfFileMonitor *)data;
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
    ZpdfFileMonitor *fm = (ZpdfFileMonitor *)data;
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

void *zpdf_file_monitor_new(const char *path, void (*on_changed)(void *userdata), void *userdata) {
    if (!path) return NULL;
    GFile *file = g_file_new_for_path(path);
    GError *err = NULL;
    GFileMonitor *mon = g_file_monitor_file(file, G_FILE_MONITOR_NONE, NULL, &err);
    g_object_unref(file);
    if (!mon) {
        if (err) g_error_free(err);
        return NULL;
    }

    ZpdfFileMonitor *fm = (ZpdfFileMonitor *)calloc(1, sizeof(ZpdfFileMonitor));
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

void zpdf_file_monitor_free(void *monitor) {
    if (!monitor) return;
    ZpdfFileMonitor *fm = (ZpdfFileMonitor *)monitor;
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

void zpdf_prompt_password(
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
    ZpdfPrintRenderFn render_fn;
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

void zpdf_print_document(
    void *parent_window,
    int page_count,
    ZpdfPrintRenderFn render_fn,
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

void *zpdf_primary_menu_button_new(
    void *adw_window,
    void (*on_action)(void *userdata, const char *action_name),
    void *userdata
) {
    static const char *const action_names[] = {
        "open",
        "print",
        "search",
        "copy",
        "clear-selection",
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

void zpdf_show_about_dialog(void *parent_widget) {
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

void zpdf_show_context_menu(
    void *canvas_widget,
    double x,
    double y,
    int has_selection,
    int has_external_link
) {
    if (!canvas_widget) return;

    GMenu *root = g_menu_new();

    if (has_selection) {
        GMenu *sel_sec = g_menu_new();
        g_menu_append(sel_sec, "_Copy", "win.copy");
        g_menu_append(sel_sec, "Clear Selection", "win.clear-selection");
        g_menu_append_section(root, NULL, G_MENU_MODEL(sel_sec));
        g_object_unref(sel_sec);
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

void zpdf_idle_add_once(void (*fn)(void *userdata), void *userdata) {
    IdleOnceData *d = (IdleOnceData *)malloc(sizeof(IdleOnceData));
    if (!d) return;
    d->fn = fn;
    d->userdata = userdata;
    g_idle_add(idle_once_trampoline, d);
}
