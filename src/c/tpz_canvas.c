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

    /* Child widget drawn over the pages (e.g. an inline text editor), placed by `place_overlay` */
    GtkWidget *overlay;
    TpzOverlayPlaceFn place_overlay;
    void *overlay_userdata;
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

static void configure_adjustment(GtkAdjustment *adj, double virtual_size, double viewport_size, double step) {
    if (!adj) return;
    /* gtk_adjustment_configure clamps the value to [lower, upper - page_size] */
    double upper = fmax(virtual_size, viewport_size);
    gtk_adjustment_configure(adj, gtk_adjustment_get_value(adj), 0.0, upper, step, viewport_size * 0.9, viewport_size);
}

/* gtk_adjustment_set_value clamps to [lower, upper - page_size] itself */
static void set_clamped_adjustment(GtkAdjustment *adj, double val) {
    if (adj) gtk_adjustment_set_value(adj, val);
}

static void disconnect_watched_surface(TpzCanvas *self) {
    if (!self->watched_surface) return;
    if (self->scale_handler) {
        g_signal_handler_disconnect(self->watched_surface, self->scale_handler);
        self->scale_handler = 0;
    }
    g_object_unref(self->watched_surface);
    self->watched_surface = NULL;
}

static void update_adjustments(TpzCanvas *self) {
    int w = gtk_widget_get_width(GTK_WIDGET(self));
    int h = gtk_widget_get_height(GTK_WIDGET(self));
    if (w < 1) w = 1;
    if (h < 1) h = 1;
    configure_adjustment(self->hadjustment, self->virtual_width, (double)w, 40.0);
    configure_adjustment(self->vadjustment, self->virtual_height, (double)h, 60.0);
}

static void on_adjustment_value_changed(GtkAdjustment *adj, gpointer user_data) {
    (void)adj;
    TpzCanvas *self = TPZ_CANVAS(user_data);
    double sx = self->hadjustment ? gtk_adjustment_get_value(self->hadjustment) : 0.0;
    double sy = self->vadjustment ? gtk_adjustment_get_value(self->vadjustment) : 0.0;
    if (self->cb.on_scroll) {
        self->cb.on_scroll(self->userdata, sx, sy);
    }
    if (self->overlay) gtk_widget_queue_allocate(GTK_WIDGET(self));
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
    disconnect_watched_surface(TPZ_CANVAS(widget));
    GTK_WIDGET_CLASS(tpz_canvas_parent_class)->unrealize(widget);
}

static void tpz_canvas_size_allocate(GtkWidget *widget, int width, int height, int baseline) {
    (void)baseline;
    TpzCanvas *self = TPZ_CANVAS(widget);
    if (self->cb.on_resize) {
        self->cb.on_resize(self->userdata, width, height);
    }
    update_adjustments(self);
    if (self->overlay && self->place_overlay) {
        self->place_overlay(self->overlay_userdata, self->overlay);
    }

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
    if (self->overlay) gtk_widget_snapshot_child(widget, self->overlay, snapshot);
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
    self->overlay = NULL;
    GtkWidget *child = gtk_widget_get_first_child(GTK_WIDGET(self));
    while (child) {
        GtkWidget *next = gtk_widget_get_next_sibling(child);
        gtk_widget_unparent(child);
        child = next;
    }
    set_adjustment(self, &self->hadjustment, &self->hadj_handler, NULL);
    set_adjustment(self, &self->vadjustment, &self->vadj_handler, NULL);
    disconnect_watched_surface(self);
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
    set_clamped_adjustment(self->hadjustment, x);
    set_clamped_adjustment(self->vadjustment, y);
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
    TpzCanvas *self = TPZ_CANVAS(canvas_widget);
    /* Zoom and layout changes move the overlay */
    if (self->overlay) gtk_widget_queue_allocate(GTK_WIDGET(self));
    gtk_widget_queue_draw(GTK_WIDGET(self));
}

void tpz_canvas_set_overlay(void *canvas_widget, void *child, TpzOverlayPlaceFn place, void *userdata) {
    TpzCanvas *self = TPZ_CANVAS(canvas_widget);
    if (self->overlay == child) return;
    if (self->overlay) gtk_widget_unparent(self->overlay);
    self->overlay = child ? GTK_WIDGET(child) : NULL;
    self->place_overlay = place;
    self->overlay_userdata = userdata;
    if (self->overlay) gtk_widget_set_parent(self->overlay, GTK_WIDGET(self));
    gtk_widget_queue_allocate(GTK_WIDGET(self));
}

/* ---- Native GTK4 Printing ---- */

#if defined(__BYTE_ORDER__) && __BYTE_ORDER__ != __ORDER_LITTLE_ENDIAN__
#error "Printing wraps BGRA pixels as Cairo RGB24, which assumes a little-endian host"
#endif

typedef struct PrintContext {
    TpzPrintRenderFn render_fn;
    void (*free_pixels_fn)(void *);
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
    uint8_t *bgra = NULL;
    int w = 0, h = 0, stride = 0;
    if (pc->render_fn(pc->userdata, page_nr, print_dpi, &bgra, &w, &h, &stride) != 0 || !bgra || w <= 0 || h <= 0) {
        return;
    }

    /* BGRA bytes are Cairo's native RGB24 layout on little-endian: wrap them as-is */
    if (stride == cairo_format_stride_for_width(CAIRO_FORMAT_RGB24, w)) {
        cairo_surface_t *surface = cairo_image_surface_create_for_data(
            bgra, CAIRO_FORMAT_RGB24, w, h, stride
        );
        cairo_t *cr = gtk_print_context_get_cairo_context(context);
        double ctx_w = gtk_print_context_get_width(context);
        double ctx_h = gtk_print_context_get_height(context);

        double s = fmin(ctx_w / (double)w, ctx_h / (double)h);
        double ox = (ctx_w - (double)w * s) * 0.5;
        double oy = (ctx_h - (double)h * s) * 0.5;

        cairo_save(cr);
        cairo_translate(cr, ox, oy);
        cairo_scale(cr, s, s);
        cairo_set_source_surface(cr, surface, 0.0, 0.0);
        cairo_paint(cr);
        cairo_restore(cr);

        cairo_surface_destroy(surface);
    }

    if (pc->free_pixels_fn) {
        pc->free_pixels_fn(bgra);
    }
}

void tpz_print_document(
    void *parent_window,
    int page_count,
    TpzPrintRenderFn render_fn,
    void (*free_pixels_fn)(void *),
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
        .free_pixels_fn = free_pixels_fn,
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
