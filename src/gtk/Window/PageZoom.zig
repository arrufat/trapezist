//! The page growing out of its card on the start page into its place in the view as the
//! document opens, and shrinking back into it as the document closes, the card then
//! closing on its cover as a book does
const PageZoom = @This();

const std = @import("std");
const c = @import("c");

const Window = @import("../Window.zig");
const Canvas = @import("../Canvas.zig");
const draw = @import("../draw.zig");
const ui = @import("../ui.zig");
const dark = @import("core").dark;
const cast = ui.cast;

const zoom_ms = 300;
const turn_ms = 450;
/// Inside of the cover, seen as it turns
const inside_cover: draw.Color = .{ 0.93, 0.93, 0.91, 1.0 };

/// Over the start page and the view, showing only while zooming
widget: *c.GtkWidget,
texture: ?*c.GdkTexture = null,
/// Where the zoom starts, in `widget`'s coordinates
from: c.graphene_rect_t = undefined,
/// 0 at `from`, 1 at the target; eased
progress: f64 = 0.0,
direction: enum { opening, closing, turning } = .opening,
/// Closing: the document, to find its card
path: ?[:0]u8 = null,
/// Closing onto the page where reading stopped, which the card then turns to its cover
turning: bool = false,
/// Opening, arrived before the view drew the page: stays until it does, or this times out
hold_timeout: c.guint = 0,
/// Closing, the page in: the turn to the cover starts, out of the zoom's own signal
turn_idle: c.guint = 0,
animation: ?*c.AdwAnimation = null,

fn window(self: *PageZoom) *Window {
    return @alignCast(@fieldParentPtr("page_zoom", self));
}

/// Connect once the zoom has its place in the window
pub fn create(owner: *Window) PageZoom {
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
pub fn deinit(self: *PageZoom) void {
    self.release();
}

/// Grow `picture`, showing a page of the document about to open, from where it is
pub fn open(self: *PageZoom, picture: *c.GtkWidget) void {
    self.stop();
    const paintable = c.gtk_picture_get_paintable(cast(*c.GtkPicture, picture)) orelse return;
    if (c.g_type_check_instance_is_a(cast(*c.GTypeInstance, paintable), c.gdk_texture_get_type()) == 0) return;
    var from: c.graphene_rect_t = undefined;
    if (c.gtk_widget_compute_bounds(picture, self.widget, &from) == 0) return;

    const light = cast(*c.GdkTexture, paintable);
    self.texture = if (self.window().dark_mode) darkCopy(light) else null;
    if (self.texture == null) self.texture = cast(*c.GdkTexture, c.g_object_ref(light));
    self.from = from;
    self.direction = .opening;
    self.play(zoom_ms, c.ADW_EASE_OUT_CUBIC);
}

/// Shrink `texture`, the page at `from` of the document at `path` about to close, into its
/// card on the start page; takes `texture`. `turning`: the card shows that page, to turn
/// to its cover once the page is in
pub fn close(self: *PageZoom, texture: *c.GdkTexture, from: c.graphene_rect_t, path: []const u8, turning: bool) void {
    self.stop();
    self.path = self.window().allocator.dupeSentinel(u8, path, 0) catch {
        c.g_object_unref(texture);
        return;
    };
    self.texture = texture;
    self.from = from;
    self.turning = turning;
    self.direction = .closing;
    self.play(zoom_ms, c.ADW_EASE_OUT_CUBIC);
}

/// Close the card of `path` from the page where reading stopped onto its cover
pub fn turn(self: *PageZoom, path: []const u8) void {
    self.stop();
    self.path = self.window().allocator.dupeSentinel(u8, path, 0) catch return;
    self.startTurn();
}

/// The cover swings over the page on the card's left edge, as a book's spine
fn startTurn(self: *PageZoom) void {
    const w = self.window();
    const path = self.path orelse return self.stop();
    const cover = w.start_page.coverOf(path, self.widget) orelse {
        w.start_page.showCover(path);
        return self.stop();
    };
    if (self.texture) |t| c.g_object_unref(t);
    self.texture = cast(*c.GdkTexture, c.g_object_ref(cover.texture));
    self.from = cover.rect;
    self.direction = .turning;
    self.play(turn_ms, c.ADW_EASE_IN_OUT_CUBIC);
}

fn onTurnIdle(userdata: ?*anyopaque) callconv(.c) c.gboolean {
    const self: *PageZoom = cast(*PageZoom, userdata orelse return c.G_SOURCE_REMOVE);
    self.turn_idle = 0;
    self.startTurn();
    return c.G_SOURCE_REMOVE;
}

fn play(self: *PageZoom, duration_ms: c.guint, easing: c.AdwEasing) void {
    if (self.animation) |a| {
        self.animation = null;
        _ = c.g_signal_handlers_disconnect_matched(a, c.G_SIGNAL_MATCH_DATA, 0, 0, null, null, self);
        c.g_object_unref(a);
    }
    self.progress = 0.0;
    c.gtk_widget_set_visible(self.widget, 1);
    const animation_target = c.adw_callback_animation_target_new(&onValue, self, null);
    const animation = c.adw_timed_animation_new(self.widget, 0.0, 1.0, duration_ms, animation_target);
    c.adw_timed_animation_set_easing(cast(*c.AdwTimedAnimation, animation), easing);
    ui.connect(animation, "done", &onDone, self);
    self.animation = animation;
    c.adw_animation_play(animation);
}

/// Back to showing nothing
pub fn stop(self: *PageZoom) void {
    self.release();
    c.gtk_widget_set_visible(self.widget, 0);
}

/// The view drew pages: the page held there may be one
pub fn viewRendered(self: *PageZoom) void {
    if (self.hold_timeout != 0 and self.pageDrawn()) self.stop();
}

fn pageDrawn(self: *PageZoom) bool {
    const w = self.window();
    if (w.doc == null) return true;
    const pos = w.readingPosition() orelse return true;
    return w.pageDrawn(pos.page);
}

fn onHoldTimeout(userdata: ?*anyopaque) callconv(.c) c.gboolean {
    const self: *PageZoom = cast(*PageZoom, userdata orelse return c.G_SOURCE_REMOVE);
    self.hold_timeout = 0;
    self.stop();
    return c.G_SOURCE_REMOVE;
}

fn release(self: *PageZoom) void {
    if (self.hold_timeout != 0) _ = c.g_source_remove(self.hold_timeout);
    self.hold_timeout = 0;
    if (self.turn_idle != 0) _ = c.g_source_remove(self.turn_idle);
    self.turn_idle = 0;
    if (self.animation) |a| {
        self.animation = null;
        _ = c.g_signal_handlers_disconnect_matched(a, c.G_SIGNAL_MATCH_DATA, 0, 0, null, null, self);
        c.adw_animation_reset(a);
        c.g_object_unref(a);
    }
    if (self.texture) |t| c.g_object_unref(t);
    self.texture = null;
    if (self.path) |p| self.window().allocator.free(p);
    self.path = null;
}

fn onValue(value: f64, userdata: ?*anyopaque) callconv(.c) void {
    const self: *PageZoom = cast(*PageZoom, userdata orelse return);
    self.progress = value;
    c.gtk_widget_queue_draw(self.widget);
}

fn onDone(_: *c.AdwAnimation, userdata: ?*anyopaque) callconv(.c) void {
    const self: *PageZoom = cast(*PageZoom, userdata orelse return);
    // Hiding before the view draws the page would flash it blank
    if (self.direction == .opening and !self.pageDrawn()) {
        self.hold_timeout = c.g_timeout_add(1500, &onHoldTimeout, self);
        return;
    }
    switch (self.direction) {
        .closing => if (self.turning and self.turn_idle == 0) {
            // Keeps the page drawn there until the turn takes over
            self.turn_idle = c.g_idle_add(&onTurnIdle, self);
            return;
        },
        .turning => if (self.path) |p| self.window().start_page.showCover(p),
        .opening => {},
    }
    self.stop();
}

/// Where the zoom goes, in `widget`'s coordinates, as the view or the start page may still
/// be laying itself out
fn target(self: *PageZoom) ?c.graphene_rect_t {
    switch (self.direction) {
        .opening => return self.pageInView(),
        .turning => return self.from,
        .closing => {
            const picture = self.window().start_page.pictureOf(self.path orelse return null) orelse return null;
            var bounds: c.graphene_rect_t = undefined;
            if (c.gtk_widget_compute_bounds(picture, self.widget, &bounds) == 0) return null;
            return bounds;
        },
    }
}

/// Where the page at the top of the view is now, in `widget`'s coordinates
pub fn pageInView(self: *PageZoom) ?c.graphene_rect_t {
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
    const self = &w.page_zoom;
    const texture = self.texture orelse return;
    if (self.direction == .turning) return turnSnapshot(self, snapshot, texture);
    const to = self.target() orelse self.from;
    const t: f32 = @floatCast(self.progress);
    const a = self.from;
    const x = a.origin.x + (to.origin.x - a.origin.x) * t;
    const y = a.origin.y + (to.origin.y - a.origin.y) * t;
    const width = a.size.width + (to.size.width - a.size.width) * t;
    const height = a.size.height + (to.size.height - a.size.height) * t;
    // Closing onto a picture drawn light, or onto the cover, fade into it once nearly there
    const fade_from = 0.6;
    const fades = self.direction == .closing and (w.dark_mode or !self.turning);
    const opacity: f64 = if (fades and t > fade_from) (1.0 - t) / (1.0 - fade_from) else 1.0;
    c.gtk_snapshot_push_opacity(snapshot, opacity);
    defer c.gtk_snapshot_pop(snapshot);
    draw.paper(snapshot, x, y, width, height, if (w.dark_mode) dark_paper else draw.white);
    const bounds: c.graphene_rect_t = .{ .origin = .{ .x = x, .y = y }, .size = .{ .width = width, .height = height } };
    c.gtk_snapshot_append_texture(snapshot, texture, &bounds);
}

/// The cover lying open left of the card's left edge, turning over onto the page:
/// its inside shows until it stands upright, then its front
fn turnSnapshot(self: *PageZoom, snapshot: draw.Snapshot, texture: *c.GdkTexture) void {
    const r = self.from;
    const angle: f32 = 180.0 * (1.0 - @as(f32, @floatCast(self.progress)));
    var buf: [48]u8 = undefined;
    const rotation = std.fmt.bufPrintSentinel(&buf, "rotateY({d:.2}deg)", .{angle}, 0) catch return;
    var transform: ?*c.GskTransform = null;
    if (c.gsk_transform_parse(rotation.ptr, &transform) == 0) return;
    defer c.gsk_transform_unref(transform);

    c.gtk_snapshot_save(snapshot);
    defer c.gtk_snapshot_restore(snapshot);
    // Seen from in front of the card's middle
    const middle: c.graphene_point_t = .{ .x = r.origin.x + r.size.width / 2, .y = r.origin.y + r.size.height / 2 };
    c.gtk_snapshot_translate(snapshot, &middle);
    c.gtk_snapshot_perspective(snapshot, 4 * r.size.width);
    const spine: c.graphene_point_t = .{ .x = -r.size.width / 2, .y = -r.size.height / 2 };
    c.gtk_snapshot_translate(snapshot, &spine);
    c.gtk_snapshot_transform(snapshot, transform);

    const w = r.size.width;
    const h = r.size.height;
    if (angle > 90.0) {
        draw.rect(snapshot, 0, 0, w, h, inside_cover);
    } else {
        const bounds: c.graphene_rect_t = .{ .origin = .{ .x = 0, .y = 0 }, .size = .{ .width = w, .height = h } };
        c.gtk_snapshot_append_texture(snapshot, texture, &bounds);
    }
    // Darker as it stands edge on
    const edge_on = @sin(std.math.degreesToRadians(angle));
    draw.rect(snapshot, 0, 0, w, h, .{ 0, 0, 0, 0.35 * edge_on });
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
