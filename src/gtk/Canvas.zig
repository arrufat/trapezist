//! TpzCanvas: an owner-drawn widget scrolling a virtual area via GtkScrollable
//! adjustments; can host one child over the pages

const std = @import("std");
const c = @import("c");
const ui = @import("ui.zig");
const draw = @import("draw.zig");
const ScrollPos = @import("core").geometry.ScrollPos;
const Band = @import("core").geometry.Band;
const Canvas = @This();

/// State kept in the GObject instance
hadjustment: ?*c.GtkAdjustment = null,
vadjustment: ?*c.GtkAdjustment = null,
hscroll_policy: c.GtkScrollablePolicy = c.GTK_SCROLL_NATURAL,
vscroll_policy: c.GtkScrollablePolicy = c.GTK_SCROLL_NATURAL,
/// Watched for scale changes while realized
surface: ?*c.GdkSurface = null,
virtual_width: f64 = 0,
virtual_height: f64 = 0,
/// When set, vertical scrolling stays within this span of the virtual area
band: ?Band = null,
batching_scroll: bool = false,
scroll_dirty: bool = false,
cb: ?Callbacks = null,
userdata: ?*anyopaque = null,
/// Child drawn over the pages, positioned by `place`
overlay: ?*c.GtkWidget = null,
place: ?PlaceFn = null,
overlay_userdata: ?*anyopaque = null,

pub const Callbacks = struct {
    on_snapshot: *const fn (?*anyopaque, draw.Snapshot, width: c_int, height: c_int) void,
    on_resize: *const fn (?*anyopaque, width: c_int, height: c_int) void = ignoreResize,
    on_scroll: *const fn (?*anyopaque, x: f64, y: f64) void = ignoreScroll,
    on_scale_changed: *const fn (?*anyopaque, scale: f64) void = ignoreScale,

    fn ignoreResize(_: ?*anyopaque, _: c_int, _: c_int) void {}
    fn ignoreScroll(_: ?*anyopaque, _: f64, _: f64) void {}
    fn ignoreScale(_: ?*anyopaque, _: f64) void {}
};

/// Gives the overlay child its allocation with gtk_widget_size_allocate.
pub const PlaceFn = *const fn (?*anyopaque, *c.GtkWidget) void;

const Instance = extern struct {
    parent: c.GtkWidget,
    state: [@sizeOf(Canvas)]u8 align(@alignOf(Canvas)),

    fn get(self: *Instance) *Canvas {
        return @ptrCast(&self.state);
    }
};

const Prop = enum(c.guint) { hadjustment = 1, vadjustment, hscroll_policy, vscroll_policy };

var canvas_type: c.GType = 0;
var parent_class: *c.GtkWidgetClass = undefined;

fn getType() c.GType {
    if (canvas_type == 0) {
        canvas_type = c.g_type_register_static_simple(
            c.gtk_widget_get_type(),
            "TpzCanvas",
            @sizeOf(c.GtkWidgetClass),
            @ptrCast(&classInit),
            @sizeOf(Instance),
            @ptrCast(&instanceInit),
            c.G_TYPE_FLAG_FINAL,
        );
        const scrollable: c.GInterfaceInfo = .{ .interface_init = null, .interface_finalize = null, .interface_data = null };
        c.g_type_add_interface_static(canvas_type, c.gtk_scrollable_get_type(), &scrollable);
    }
    return canvas_type;
}

fn instanceOf(widget: anytype) *Instance {
    return ui.cast(*Instance, widget);
}

fn stateOf(widget: anytype) *Canvas {
    return instanceOf(widget).get();
}

fn classInit(klass: *c.GtkWidgetClass, _: ?*anyopaque) callconv(.c) void {
    parent_class = ui.cast(*c.GtkWidgetClass, c.g_type_class_peek_parent(klass));
    const obj_class = ui.cast(*c.GObjectClass, klass);
    obj_class.get_property = @ptrCast(&getProperty);
    obj_class.set_property = @ptrCast(&setProperty);
    obj_class.dispose = @ptrCast(&dispose);
    klass.realize = @ptrCast(&realize);
    klass.unrealize = @ptrCast(&unrealize);
    klass.size_allocate = @ptrCast(&sizeAllocate);
    klass.snapshot = @ptrCast(&snapshot);
    c.g_object_class_override_property(obj_class, @backingInt(Prop.hadjustment), "hadjustment");
    c.g_object_class_override_property(obj_class, @backingInt(Prop.vadjustment), "vadjustment");
    c.g_object_class_override_property(obj_class, @backingInt(Prop.hscroll_policy), "hscroll-policy");
    c.g_object_class_override_property(obj_class, @backingInt(Prop.vscroll_policy), "vscroll-policy");
}

fn instanceInit(self: *Instance, _: ?*anyopaque) callconv(.c) void {
    self.get().* = .{};
    const w = &self.parent;
    c.gtk_widget_set_overflow(w, c.GTK_OVERFLOW_HIDDEN);
    c.gtk_widget_set_focusable(w, 1);
    c.gtk_widget_set_hexpand(w, 1);
    c.gtk_widget_set_vexpand(w, 1);
}

fn getProperty(object: *c.GObject, prop_id: c.guint, value: *c.GValue, pspec: *c.GParamSpec) callconv(.c) void {
    const s = stateOf(object);
    switch (std.enums.fromInt(Prop, prop_id) orelse return warnInvalidProperty(object, prop_id, pspec)) {
        .hadjustment => c.g_value_set_object(value, s.hadjustment),
        .vadjustment => c.g_value_set_object(value, s.vadjustment),
        .hscroll_policy => c.g_value_set_enum(value, @intCast(s.hscroll_policy)),
        .vscroll_policy => c.g_value_set_enum(value, @intCast(s.vscroll_policy)),
    }
}

fn setProperty(object: *c.GObject, prop_id: c.guint, value: *const c.GValue, pspec: *c.GParamSpec) callconv(.c) void {
    const self = instanceOf(object);
    const s = self.get();
    switch (std.enums.fromInt(Prop, prop_id) orelse return warnInvalidProperty(object, prop_id, pspec)) {
        .hadjustment => setAdjustment(self, &s.hadjustment, @ptrCast(@alignCast(c.g_value_get_object(value)))),
        .vadjustment => setAdjustment(self, &s.vadjustment, @ptrCast(@alignCast(c.g_value_get_object(value)))),
        .hscroll_policy => {
            s.hscroll_policy = @intCast(c.g_value_get_enum(value));
            c.gtk_widget_queue_resize(&self.parent);
        },
        .vscroll_policy => {
            s.vscroll_policy = @intCast(c.g_value_get_enum(value));
            c.gtk_widget_queue_resize(&self.parent);
        },
    }
}

fn warnInvalidProperty(object: *c.GObject, prop_id: c.guint, pspec: *c.GParamSpec) void {
    std.log.warn("{s}: invalid property id {d} for \"{s}\"", .{
        c.g_type_name_from_instance(@ptrCast(object)),
        prop_id,
        c.g_param_spec_get_name(pspec),
    });
}

fn dispose(object: *c.GObject) callconv(.c) void {
    const self = instanceOf(object);
    const s = self.get();
    s.overlay = null;
    var child = c.gtk_widget_get_first_child(&self.parent);
    while (child) |ch| {
        child = c.gtk_widget_get_next_sibling(ch);
        c.gtk_widget_unparent(ch);
    }
    setAdjustment(self, &s.hadjustment, null);
    setAdjustment(self, &s.vadjustment, null);
    unwatchSurface(self);
    ui.cast(*c.GObjectClass, parent_class).dispose.?(object);
}

fn setAdjustment(self: *Instance, slot: *?*c.GtkAdjustment, adj: ?*c.GtkAdjustment) void {
    if (slot.* == adj) return;
    if (slot.*) |old| {
        _ = c.g_signal_handlers_disconnect_matched(old, c.G_SIGNAL_MATCH_DATA, 0, 0, null, null, self);
        c.g_object_unref(old);
    }
    slot.* = adj;
    if (adj) |a| {
        _ = c.g_object_ref_sink(a);
        ui.connect(a, "value-changed", &onAdjustmentValueChanged, self);
    }
    updateAdjustments(self);
}

fn configureAdjustment(adj: ?*c.GtkAdjustment, lower: f64, upper: f64, viewport: f64, step: f64) void {
    const a = adj orelse return;
    const new_upper = @max(upper, lower + viewport);
    const new_page_inc = viewport * 0.9;
    const cur_val = c.gtk_adjustment_get_value(a);
    const new_val = std.math.clamp(cur_val, lower, new_upper - viewport);
    if (new_val == cur_val and
        c.gtk_adjustment_get_lower(a) == lower and
        c.gtk_adjustment_get_upper(a) == new_upper and
        c.gtk_adjustment_get_step_increment(a) == step and
        c.gtk_adjustment_get_page_increment(a) == new_page_inc and
        c.gtk_adjustment_get_page_size(a) == viewport)
        return;
    // This clamps the value to [lower, upper - page_size]
    c.gtk_adjustment_configure(a, cur_val, lower, new_upper, step, new_page_inc, viewport);
}

fn updateAdjustments(self: *Instance) void {
    const s = self.get();
    const w = @max(c.gtk_widget_get_width(&self.parent), 1);
    const h = @max(c.gtk_widget_get_height(&self.parent), 1);
    configureAdjustment(s.hadjustment, 0.0, s.virtual_width, @floatFromInt(w), 40.0);
    const band: Band = s.band orelse .{ .top = 0.0, .bottom = s.virtual_height };
    configureAdjustment(s.vadjustment, band.top, band.bottom, @floatFromInt(h), 60.0);
}

fn adjustmentValue(adj: ?*c.GtkAdjustment) f64 {
    return if (adj) |a| c.gtk_adjustment_get_value(a) else 0.0;
}

fn notifyScroll(self: *Instance) void {
    const s = self.get();
    if (s.cb) |cb| cb.on_scroll(s.userdata, adjustmentValue(s.hadjustment), adjustmentValue(s.vadjustment));
    if (s.overlay != null) c.gtk_widget_queue_allocate(&self.parent);
    c.gtk_widget_queue_draw(&self.parent);
}

fn onAdjustmentValueChanged(_: *c.GtkAdjustment, data: ?*anyopaque) callconv(.c) void {
    const self = ui.cast(*Instance, data.?);
    const s = self.get();
    if (s.batching_scroll) {
        s.scroll_dirty = true;
        return;
    }
    notifyScroll(self);
}

fn onSurfaceScaleNotify(surface: *c.GdkSurface, _: ?*c.GParamSpec, data: ?*anyopaque) callconv(.c) void {
    const self = ui.cast(*Instance, data.?);
    const s = self.get();
    const scale = c.gdk_surface_get_scale(surface);
    if (s.cb) |cb| cb.on_scale_changed(s.userdata, if (scale > 0.0) scale else 1.0);
    c.gtk_widget_queue_draw(&self.parent);
}

/// The surface is shared with other canvases; drops only this one's handler
fn unwatchSurface(self: *Instance) void {
    const s = self.get();
    const surface = s.surface orelse return;
    _ = c.g_signal_handlers_disconnect_matched(surface, c.G_SIGNAL_MATCH_DATA, 0, 0, null, null, self);
    c.g_object_unref(surface);
    s.surface = null;
}

fn realize(widget: *c.GtkWidget) callconv(.c) void {
    parent_class.realize.?(widget);
    const s = stateOf(widget);
    const native = c.gtk_widget_get_native(widget) orelse return;
    const surface = c.gtk_native_get_surface(native) orelse return;
    s.surface = ui.cast(*c.GdkSurface, c.g_object_ref(surface));
    ui.connect(surface, "notify::scale", &onSurfaceScaleNotify, widget);
    const scale = c.gdk_surface_get_scale(surface);
    if (scale > 0.0) if (s.cb) |cb| cb.on_scale_changed(s.userdata, scale);
}

fn unrealize(widget: *c.GtkWidget) callconv(.c) void {
    unwatchSurface(instanceOf(widget));
    parent_class.unrealize.?(widget);
}

fn sizeAllocate(widget: *c.GtkWidget, width: c_int, height: c_int, _: c_int) callconv(.c) void {
    const self = instanceOf(widget);
    const s = self.get();
    if (s.cb) |cb| cb.on_resize(s.userdata, width, height);
    updateAdjustments(self);
    if (s.overlay) |o| if (s.place) |place| place(s.overlay_userdata, o);

    var child = c.gtk_widget_get_first_child(widget);
    while (child) |ch| : (child = c.gtk_widget_get_next_sibling(ch)) {
        if (ui.isA(ch, c.gtk_popover_get_type())) {
            c.gtk_popover_present(ui.cast(*c.GtkPopover, ch));
        }
    }
}

fn snapshot(widget: *c.GtkWidget, snap: *c.GtkSnapshot) callconv(.c) void {
    const s = stateOf(widget);
    const w = c.gtk_widget_get_width(widget);
    const h = c.gtk_widget_get_height(widget);
    if (w <= 0 or h <= 0) return;
    // Unless set to draw past its edges
    const clips = c.gtk_widget_get_overflow(widget) == c.GTK_OVERFLOW_HIDDEN;
    const clip: c.graphene_rect_t = .{ .origin = .{ .x = 0, .y = 0 }, .size = .{ .width = @floatFromInt(w), .height = @floatFromInt(h) } };
    if (clips) c.gtk_snapshot_push_clip(snap, &clip);
    defer if (clips) c.gtk_snapshot_pop(snap);
    if (s.cb) |cb| cb.on_snapshot(s.userdata, snap, w, h);
    if (s.overlay) |o| c.gtk_widget_snapshot_child(widget, o, snap);
}

pub fn create(cb: Callbacks, userdata: ?*anyopaque) *c.GtkWidget {
    const widget = ui.cast(*c.GtkWidget, c.g_object_new(getType(), null));
    const s = stateOf(widget);
    s.cb = cb;
    s.userdata = userdata;
    return widget;
}

/// Size of the area to scroll through, in widget pixels
pub fn setVirtualSize(canvas: *c.GtkWidget, width: f64, height: f64) void {
    const s = stateOf(canvas);
    if (s.virtual_width == width and s.virtual_height == height) return;
    s.virtual_width = width;
    s.virtual_height = height;
    updateAdjustments(instanceOf(canvas));
}

/// Keep vertical scrolling within `band`, or the whole virtual area with null
pub fn setBand(canvas: *c.GtkWidget, band: ?Band) void {
    const s = stateOf(canvas);
    const same = if (s.band) |old|
        if (band) |new| old.top == new.top and old.bottom == new.bottom else false
    else
        band == null;
    if (same) return;
    s.band = band;
    updateAdjustments(instanceOf(canvas));
}

pub fn getBand(canvas: *c.GtkWidget) Band {
    const s = stateOf(canvas);
    return s.band orelse .{ .top = 0.0, .bottom = s.virtual_height };
}

pub fn getScroll(canvas: *c.GtkWidget) ScrollPos {
    const s = stateOf(canvas);
    return .{ .x = adjustmentValue(s.hadjustment), .y = adjustmentValue(s.vadjustment) };
}

/// Scroll to (x, y), clamped to the virtual area.
pub fn setScroll(canvas: *c.GtkWidget, x: f64, y: f64) void {
    const self = instanceOf(canvas);
    const s = self.get();
    if (s.batching_scroll) {
        if (s.hadjustment) |a| c.gtk_adjustment_set_value(a, x);
        if (s.vadjustment) |a| c.gtk_adjustment_set_value(a, y);
        return;
    }
    s.batching_scroll = true;
    s.scroll_dirty = false;
    if (s.hadjustment) |a| c.gtk_adjustment_set_value(a, x);
    if (s.vadjustment) |a| c.gtk_adjustment_set_value(a, y);
    const dirty = s.scroll_dirty;
    s.batching_scroll = false;
    s.scroll_dirty = false;
    if (dirty) notifyScroll(self);
}

pub fn scrollBy(canvas: *c.GtkWidget, dx: f64, dy: f64) void {
    const pos = getScroll(canvas);
    setScroll(canvas, pos.x + dx, pos.y + dy);
}

pub fn getViewport(canvas: *c.GtkWidget) struct { w: c_int, h: c_int } {
    return .{ .w = c.gtk_widget_get_width(canvas), .h = c.gtk_widget_get_height(canvas) };
}

/// Display scale, possibly fractional
pub fn getSurfaceScale(canvas: *c.GtkWidget) f64 {
    if (c.gtk_widget_get_native(canvas)) |native| {
        if (c.gtk_native_get_surface(native)) |surface| {
            const scale = c.gdk_surface_get_scale(surface);
            if (scale > 0.0) return scale;
        }
    }
    return @floatFromInt(@max(c.gtk_widget_get_scale_factor(canvas), 1));
}

pub fn queueDraw(canvas: *c.GtkWidget) void {
    // Zoom and layout changes move the overlay
    if (stateOf(canvas).overlay != null) c.gtk_widget_queue_allocate(canvas);
    c.gtk_widget_queue_draw(canvas);
}

/// Host `child` over the pages, or remove it with null; `place` runs on every
/// allocation, scroll and redraw
pub fn setOverlay(canvas: *c.GtkWidget, child: ?*c.GtkWidget, place: ?PlaceFn, userdata: ?*anyopaque) void {
    const s = stateOf(canvas);
    if (s.overlay == child) return;
    if (s.overlay) |o| c.gtk_widget_unparent(o);
    s.overlay = child;
    s.place = place;
    s.overlay_userdata = userdata;
    if (child) |ch| c.gtk_widget_set_parent(ch, canvas);
    c.gtk_widget_queue_allocate(canvas);
}
