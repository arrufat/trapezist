//! A card's cover on the start page, lying over the page where reading stopped: it swings
//! open toward the viewer on its left edge, as a book's, to show that page
const Cover = @This();

const std = @import("std");
const c = @import("c");

const Canvas = @import("../../Canvas.zig");
const draw = @import("../../draw.zig");
const ui = @import("../../ui.zig");
const cast = ui.cast;

/// As far as it opens: further, its inside would turn to the viewer
pub const open_angle = 80.0;
/// From shut to open
const swing_ms = 400;
/// Seen from this many cover widths away
const distance = 4.0;
const radius = 6.0;

allocator: std.mem.Allocator,
widget: *c.GtkWidget,
cover: *c.GdkTexture,
page: ?*c.GdkTexture,
/// Degrees, from 0 when shut to `open_angle`
angle: f64 = 0.0,
animation: ?*c.AdwAnimation = null,

/// Drawn `width` by `height`; takes a reference to the textures, `page` from where reading
/// stopped, if anywhere past the cover
pub fn create(allocator: std.mem.Allocator, cover: *c.GdkTexture, page: ?*c.GdkTexture, width: c_int, height: c_int) ?*Cover {
    const self = allocator.create(Cover) catch return null;
    const cb: Canvas.Callbacks = .{
        .on_snapshot = onSnapshot,
        .on_resize = ignoreResize,
        .on_scroll = ignoreScroll,
        .on_scale_changed = ignoreScale,
    };
    const widget = Canvas.create(cb, self);
    // The cover swinging out of its box toward the viewer grows past it
    c.gtk_widget_set_overflow(widget, c.GTK_OVERFLOW_VISIBLE);
    c.gtk_widget_set_focusable(widget, 0);
    c.gtk_widget_set_can_target(widget, 0);
    c.gtk_widget_set_hexpand(widget, 0);
    c.gtk_widget_set_vexpand(widget, 0);
    c.gtk_widget_set_size_request(widget, width, height);
    c.gtk_widget_add_css_class(widget, "tpz-cover");
    self.* = .{
        .allocator = allocator,
        .widget = widget,
        .cover = cast(*c.GdkTexture, c.g_object_ref(cover)),
        .page = if (page) |p| cast(*c.GdkTexture, c.g_object_ref(p)) else null,
    };
    ui.connect(widget, "destroy", &onDestroy, self);
    return self;
}

fn onDestroy(_: *c.GtkWidget, userdata: ?*anyopaque) callconv(.c) void {
    const self: *Cover = cast(*Cover, userdata orelse return);
    self.stopSwing();
    c.g_object_unref(self.cover);
    if (self.page) |p| c.g_object_unref(p);
    self.allocator.destroy(self);
}

/// Open at once, for the page closing into it
pub fn setOpen(self: *Cover) void {
    if (self.page == null) return;
    self.stopSwing();
    self.angle = open_angle;
    c.gtk_widget_queue_draw(self.widget);
}

/// Swing open or shut, from wherever it is
pub fn swing(self: *Cover, open: bool, easing: c.AdwEasing) void {
    if (self.page == null) return;
    const to: f64 = if (open) open_angle else 0.0;
    // There or on its way, as the pointer moves over it
    if (self.animation) |a| {
        if (c.adw_animation_get_state(a) == c.ADW_ANIMATION_PLAYING) {
            if (c.adw_timed_animation_get_value_to(cast(*c.AdwTimedAnimation, a)) == to) return;
        } else if (self.angle == to) return;
    } else if (self.angle == to) return;
    self.stopSwing();
    const span = @abs(to - self.angle);
    if (span < 0.5) {
        self.angle = to;
        c.gtk_widget_queue_draw(self.widget);
        return;
    }
    const duration: c.guint = @intFromFloat(@max(swing_ms * span / open_angle, 1.0));
    const animation_target = c.adw_callback_animation_target_new(&onValue, self, null);
    const animation = c.adw_timed_animation_new(self.widget, self.angle, to, duration, animation_target);
    c.adw_timed_animation_set_easing(cast(*c.AdwTimedAnimation, animation), easing);
    self.animation = animation;
    c.adw_animation_play(animation);
}

fn stopSwing(self: *Cover) void {
    const a = self.animation orelse return;
    self.animation = null;
    // Its target calls back into this, resetting to where it started: stays where it is
    const angle = self.angle;
    c.adw_animation_reset(a);
    c.g_object_unref(a);
    self.angle = angle;
}

fn onValue(value: f64, userdata: ?*anyopaque) callconv(.c) void {
    const self: *Cover = cast(*Cover, userdata orelse return);
    self.angle = value;
    c.gtk_widget_queue_draw(self.widget);
}

pub const Shown = struct { texture: *c.GdkTexture, rect: c.graphene_rect_t };

/// What shows of the cover, mostly: the page once it is half open, else the cover; and
/// where, in `relative_to`'s coordinates
pub fn shown(self: *Cover, relative_to: *c.GtkWidget) ?Shown {
    var box: c.graphene_rect_t = undefined;
    if (c.gtk_widget_compute_bounds(self.widget, relative_to, &box) == 0) return null;
    if (self.page) |page| if (self.angle >= open_angle / 2) {
        const r = fit(page, box.size.width, box.size.height);
        return .{
            .texture = page,
            .rect = .{ .origin = .{ .x = box.origin.x + r.origin.x, .y = box.origin.y + r.origin.y }, .size = r.size },
        };
    };
    return .{ .texture = self.cover, .rect = box };
}

/// Where `texture` shows in a box `w` by `h`: as large as fits, standing on its bottom edge
fn fit(texture: *c.GdkTexture, w: f32, h: f32) c.graphene_rect_t {
    const tw: f32 = @floatFromInt(c.gdk_texture_get_width(texture));
    const th: f32 = @floatFromInt(c.gdk_texture_get_height(texture));
    const scale = @min(w / tw, h / th);
    const fw = tw * scale;
    const fh = th * scale;
    return .{ .origin = .{ .x = (w - fw) / 2, .y = h - fh }, .size = .{ .width = fw, .height = fh } };
}

fn picture(snapshot: draw.Snapshot, texture: *c.GdkTexture, r: c.graphene_rect_t) void {
    const outline = draw.roundedRectShape(r.origin.x, r.origin.y, r.size.width, r.size.height, radius);
    c.gtk_snapshot_push_rounded_clip(snapshot, &outline);
    defer c.gtk_snapshot_pop(snapshot);
    draw.texture(snapshot, texture, r.origin.x, r.origin.y, r.size.width, r.size.height, true);
}

fn onSnapshot(userdata: ?*anyopaque, snapshot: draw.Snapshot, width: c_int, height: c_int) void {
    const self: *Cover = cast(*Cover, userdata orelse return);
    const w: f32 = @floatFromInt(width);
    const h: f32 = @floatFromInt(height);
    const whole: c.graphene_rect_t = .{ .origin = .{ .x = 0, .y = 0 }, .size = .{ .width = w, .height = h } };
    const page = self.page orelse return picture(snapshot, self.cover, whole);
    if (self.angle <= 0.0) return picture(snapshot, self.cover, whole);
    picture(snapshot, page, fit(page, w, h));

    const angle: f32 = @floatCast(self.angle);
    var buf: [48]u8 = undefined;
    // Toward the viewer; degrees without a unit, as GSK's parser takes no CSS units
    const rotation = std.fmt.bufPrintSentinel(&buf, "rotateY({d:.2})", .{-angle}, 0) catch return;
    var transform: ?*c.GskTransform = null;
    if (c.gsk_transform_parse(rotation.ptr, &transform) == 0) return;
    defer c.gsk_transform_unref(transform);

    c.gtk_snapshot_save(snapshot);
    defer c.gtk_snapshot_restore(snapshot);
    // Seen from in front of the card's middle, turning on its left edge
    c.gtk_snapshot_translate(snapshot, &.{ .x = w / 2, .y = h / 2 });
    c.gtk_snapshot_perspective(snapshot, distance * w);
    c.gtk_snapshot_translate(snapshot, &.{ .x = -w / 2, .y = -h / 2 });
    c.gtk_snapshot_transform(snapshot, transform);
    picture(snapshot, self.cover, whole);
    // Darker as it turns from the light
    const turned = @sin(std.math.degreesToRadians(angle));
    draw.roundedRect(snapshot, 0, 0, w, h, radius, .{ 0, 0, 0, 0.3 * turned });
}

fn ignoreResize(_: ?*anyopaque, _: c_int, _: c_int) void {}
fn ignoreScroll(_: ?*anyopaque, _: f64, _: f64) void {}
fn ignoreScale(_: ?*anyopaque, _: f64) void {}
