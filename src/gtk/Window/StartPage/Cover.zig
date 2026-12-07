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
        .cover = roundedCopy(cover, width) orelse cast(*c.GdkTexture, c.g_object_ref(cover)),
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

/// Bilinear: trilinear filtering smears under the turn
fn picture(snapshot: draw.Snapshot, texture: *c.GdkTexture, r: c.graphene_rect_t) void {
    draw.texture(snapshot, texture, r.origin.x, r.origin.y, r.size.width, r.size.height, false);
}

/// The page, flat, clipped to rounded corners
fn roundedPicture(snapshot: draw.Snapshot, texture: *c.GdkTexture, r: c.graphene_rect_t) void {
    const outline = draw.roundedRectShape(r.origin.x, r.origin.y, r.size.width, r.size.height, radius);
    c.gtk_snapshot_push_rounded_clip(snapshot, &outline);
    defer c.gtk_snapshot_pop(snapshot);
    picture(snapshot, texture, r);
}

/// `texture` with its corners rounded as the cover shows `width` wide, in its own pixels:
/// GSK draws a clip under a 3D turn piecemeal, gaps opening between the pieces as only
/// part of the window redraws
fn roundedCopy(texture: *c.GdkTexture, width: c_int) ?*c.GdkTexture {
    const tw: usize = @intCast(c.gdk_texture_get_width(texture));
    const th: usize = @intCast(c.gdk_texture_get_height(texture));
    if (width <= 0 or tw == 0 or th == 0) return null;
    const stride = tw * 4;
    const len = stride * th;
    const buf: [*]u8 = @ptrCast(c.g_malloc(len) orelse return null);
    const downloader = c.gdk_texture_downloader_new(texture).?;
    defer c.gdk_texture_downloader_free(downloader);
    c.gdk_texture_downloader_set_format(downloader, c.GDK_MEMORY_R8G8B8A8_PREMULTIPLIED);
    c.gdk_texture_downloader_download_into(downloader, buf, stride);
    const r: f32 = radius * @as(f32, @floatFromInt(tw)) / @as(f32, @floatFromInt(width));
    const span: usize = @min(@as(usize, @intFromFloat(@ceil(r))), @min(tw, th) / 2);
    const fw: f32 = @floatFromInt(tw);
    const fh: f32 = @floatFromInt(th);
    for (0..th) |y| {
        if (y >= span and y < th - span) continue;
        for (0..tw) |x| {
            if (x >= span and x < tw - span) continue;
            // Distance past the corner's circle, from the pixel's centre
            const px = @as(f32, @floatFromInt(x)) + 0.5;
            const py = @as(f32, @floatFromInt(y)) + 0.5;
            const cx = std.math.clamp(px, r, fw - r);
            const cy = std.math.clamp(py, r, fh - r);
            const past = std.math.hypot(px - cx, py - cy) - r;
            const coverage = std.math.clamp(0.5 - past, 0.0, 1.0);
            if (coverage >= 1.0) continue;
            for (buf[y * stride + x * 4 ..][0..4]) |*channel| {
                channel.* = @intFromFloat(@round(@as(f32, @floatFromInt(channel.*)) * coverage));
            }
        }
    }
    return draw.textureFromRgba(buf, len, @intCast(tw), @intCast(th), @intCast(stride), true, &c.g_free);
}

fn onSnapshot(userdata: ?*anyopaque, snapshot: draw.Snapshot, width: c_int, height: c_int) void {
    const self: *Cover = cast(*Cover, userdata orelse return);
    const w: f32 = @floatFromInt(width);
    const h: f32 = @floatFromInt(height);
    const whole: c.graphene_rect_t = .{ .origin = .{ .x = 0, .y = 0 }, .size = .{ .width = w, .height = h } };
    const page = self.page orelse return picture(snapshot, self.cover, whole);
    if (self.angle <= 0.0) return picture(snapshot, self.cover, whole);
    roundedPicture(snapshot, page, fit(page, w, h));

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
    // Darker as it turns from the light; around the rounded corners, as a clip here would
    // draw it piecemeal too
    const shade: draw.Color = .{ 0, 0, 0, 0.3 * @sin(std.math.degreesToRadians(angle)) };
    draw.rect(snapshot, 0, radius, w, h - 2 * radius, shade);
    draw.rect(snapshot, radius, 0, w - 2 * radius, radius, shade);
    draw.rect(snapshot, radius, h - radius, w - 2 * radius, radius, shade);
}

fn ignoreResize(_: ?*anyopaque, _: c_int, _: c_int) void {}
fn ignoreScroll(_: ?*anyopaque, _: f64, _: f64) void {}
fn ignoreScale(_: ?*anyopaque, _: f64) void {}
