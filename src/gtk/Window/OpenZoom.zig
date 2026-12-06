//! The page growing out of its card on the start page into its place in the view, as the
//! document opens
const OpenZoom = @This();

const std = @import("std");
const c = @import("c");

const Window = @import("../Window.zig");
const Canvas = @import("../Canvas.zig");
const draw = @import("../draw.zig");
const ui = @import("../ui.zig");
const dark = @import("core").dark;
const cast = ui.cast;

const duration_ms = 300;

/// Over the start page and the view, showing only while zooming
widget: *c.GtkWidget,
texture: ?*c.GdkTexture = null,
/// The card's picture, in `widget`'s coordinates
from: c.graphene_rect_t = undefined,
/// 0 at the card, 1 at the page; eased
progress: f64 = 0.0,
animation: ?*c.AdwAnimation = null,

fn window(self: *OpenZoom) *Window {
    return @alignCast(@fieldParentPtr("open_zoom", self));
}

/// Connect once the zoom has its place in the window
pub fn create(owner: *Window) OpenZoom {
    const cb: Canvas.Callbacks = .{
        .on_snapshot = onSnapshot,
        .on_resize = ignoreResize,
        .on_scroll = ignoreScroll,
        .on_scale_changed = ignoreScale,
    };
    const widget = Canvas.create(cb, owner);
    c.gtk_widget_set_can_target(widget, 0);
    c.gtk_widget_set_can_focus(widget, 0);
    c.gtk_widget_set_visible(widget, 0);
    return .{ .widget = widget };
}

/// As the window goes, its widgets gone already
pub fn deinit(self: *OpenZoom) void {
    self.release();
}

/// Grow `picture`, showing a page of the document about to open, from where it is
pub fn start(self: *OpenZoom, picture: *c.GtkWidget) void {
    self.stop();
    const paintable = c.gtk_picture_get_paintable(cast(*c.GtkPicture, picture)) orelse return;
    if (c.g_type_check_instance_is_a(cast(*c.GTypeInstance, paintable), c.gdk_texture_get_type()) == 0) return;
    var from: c.graphene_rect_t = undefined;
    if (c.gtk_widget_compute_bounds(picture, self.widget, &from) == 0) return;

    const light = cast(*c.GdkTexture, paintable);
    self.texture = if (self.window().dark_mode) darkCopy(light) else null;
    if (self.texture == null) self.texture = cast(*c.GdkTexture, c.g_object_ref(light));
    self.from = from;
    self.progress = 0.0;
    c.gtk_widget_set_visible(self.widget, 1);
    const animation_target = c.adw_callback_animation_target_new(&onValue, self, null);
    const animation = c.adw_timed_animation_new(self.widget, 0.0, 1.0, duration_ms, animation_target);
    c.adw_timed_animation_set_easing(cast(*c.AdwTimedAnimation, animation), c.ADW_EASE_OUT_CUBIC);
    ui.connect(animation, "done", &onDone, self);
    self.animation = animation;
    c.adw_animation_play(animation);
}

/// Back to showing nothing
pub fn stop(self: *OpenZoom) void {
    self.release();
    c.gtk_widget_set_visible(self.widget, 0);
}

fn release(self: *OpenZoom) void {
    if (self.animation) |a| {
        self.animation = null;
        _ = c.g_signal_handlers_disconnect_matched(a, c.G_SIGNAL_MATCH_DATA, 0, 0, null, null, self);
        c.adw_animation_reset(a);
        c.g_object_unref(a);
    }
    if (self.texture) |t| c.g_object_unref(t);
    self.texture = null;
}

fn onValue(value: f64, userdata: ?*anyopaque) callconv(.c) void {
    const self: *OpenZoom = cast(*OpenZoom, userdata orelse return);
    self.progress = value;
    c.gtk_widget_queue_draw(self.widget);
}

fn onDone(_: *c.AdwAnimation, userdata: ?*anyopaque) callconv(.c) void {
    cast(*OpenZoom, userdata orelse return).stop();
}

/// Where the page at the top of the view is now, in `widget`'s coordinates; the view may
/// still be laying itself out
fn target(self: *OpenZoom) ?c.graphene_rect_t {
    const w = self.window();
    if (w.doc == null) return null;
    const pos = w.readingPosition() orelse return null;
    const zero: c.graphene_point_t = .{ .x = 0, .y = 0 };
    var origin: c.graphene_point_t = undefined;
    if (c.gtk_widget_compute_point(w.canvas, self.widget, &zero, &origin) == 0) return null;
    if (c.gtk_widget_get_width(w.canvas) <= 1) return null;
    const r = w.layout.page_rects[pos.page];
    const scroll = w.scrollPos();
    return .{
        .origin = .{ .x = origin.x + @as(f32, @floatCast(r.x - scroll.x)), .y = origin.y + @as(f32, @floatCast(r.y - scroll.y)) },
        .size = .{ .width = @floatCast(r.width), .height = @floatCast(r.height) },
    };
}

fn onSnapshot(userdata: ?*anyopaque, snapshot: draw.Snapshot, _: c_int, _: c_int) void {
    const w: *Window = cast(*Window, userdata orelse return);
    const self = &w.open_zoom;
    const texture = self.texture orelse return;
    const to = self.target() orelse self.from;
    const t: f32 = @floatCast(self.progress);
    const a = self.from;
    const x = a.origin.x + (to.origin.x - a.origin.x) * t;
    const y = a.origin.y + (to.origin.y - a.origin.y) * t;
    const width = a.size.width + (to.size.width - a.size.width) * t;
    const height = a.size.height + (to.size.height - a.size.height) * t;
    draw.paper(snapshot, x, y, width, height, if (w.dark_mode) dark_paper else draw.white);
    const bounds: c.graphene_rect_t = .{ .origin = .{ .x = x, .y = y }, .size = .{ .width = width, .height = height } };
    c.gtk_snapshot_append_texture(snapshot, texture, &bounds);
}

/// As `dark.pixel` turns white
const dark_paper: draw.Color = .{ 30.0 / 255.0, 30.0 / 255.0, 34.0 / 255.0, 1.0 };

/// Pictures are drawn light: in dark mode, a copy recoloured as the view does its pages
fn darkCopy(texture: *c.GdkTexture) ?*c.GdkTexture {
    const width: usize = @intCast(c.gdk_texture_get_width(texture));
    const height: usize = @intCast(c.gdk_texture_get_height(texture));
    const stride = width * 4;
    const len = stride * height;
    const buf: [*]u8 = @ptrCast(c.g_malloc(len) orelse return null);
    const downloader = c.gdk_texture_downloader_new(texture).?;
    defer c.gdk_texture_downloader_free(downloader);
    c.gdk_texture_downloader_set_format(downloader, c.GDK_MEMORY_R8G8B8A8);
    c.gdk_texture_downloader_download_into(downloader, buf, stride);
    var i: usize = 0;
    while (i < len) : (i += 4) dark.pixel(buf[i..][0..3]);
    return draw.textureFromRgba(buf, len, @intCast(width), @intCast(height), @intCast(stride), false, &c.g_free);
}

fn ignoreResize(_: ?*anyopaque, _: c_int, _: c_int) void {}
fn ignoreScroll(_: ?*anyopaque, _: f64, _: f64) void {}
fn ignoreScale(_: ?*anyopaque, _: f64) void {}
