//! The page growing out of its card on the start page into its place in the view as the
//! document opens, and shrinking back into it as the document closes
const PageZoom = @This();

const c = @import("c");

const Window = @import("../Window.zig");
const Canvas = @import("../Canvas.zig");
const draw = @import("../draw.zig");
const ui = @import("../ui.zig");
const dark = @import("core").dark;
const cast = ui.cast;

const zoom_ms = 300;
const grid_zoom_ms = 380;

/// Over the start page and the view, showing only while zooming
widget: *c.GtkWidget,
texture: ?*c.GdkTexture = null,
/// Where the zoom starts, in `widget`'s coordinates
from: c.graphene_rect_t = undefined,
/// 0 at `from`, 1 at the target; eased
progress: f64 = 0.0,
direction: enum { opening, closing, to_grid, from_grid } = .opening,
/// Closing: the document, to find its card
path: ?[:0]u8 = null,
/// Grid zoom: the page index moving between the view and Organize Pages
grid_page: usize = 0,
/// Opening, arrived before the view drew the page: stays until it does, or this times out
hold_timeout: c.guint = 0,
animation: ?*c.AdwAnimation = null,

fn window(self: *PageZoom) *Window {
    return @alignCast(@fieldParentPtr("page_zoom", self));
}

/// Connect once the zoom has its place in the window
pub fn create(owner: *Window) PageZoom {
    const cb: Canvas.Callbacks = .{
        .on_snapshot = onSnapshot,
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

/// Grow `texture`, a page of the document about to open, from `from` on its card
pub fn open(self: *PageZoom, texture: *c.GdkTexture, from: c.graphene_rect_t) void {
    self.stop();
    self.texture = if (self.window().dark_mode) darkCopy(texture) else null;
    if (self.texture == null) self.texture = cast(*c.GdkTexture, c.g_object_ref(texture));
    self.from = from;
    self.direction = .opening;
    self.play();
}

/// Shrink `texture`, the page at `from` of the document at `path` about to close, into its
/// card on the start page, which then closes on its cover; takes `texture`
pub fn close(self: *PageZoom, texture: *c.GdkTexture, from: c.graphene_rect_t, path: []const u8) void {
    self.stop();
    self.path = self.window().allocator.dupeSentinel(u8, path, 0) catch {
        c.g_object_unref(texture);
        return;
    };
    self.texture = texture;
    self.from = from;
    self.direction = .closing;
    self.play();
}

/// Shrink `texture` of `page` from `from` in the view into its thumbnail in Organize Pages; takes `texture`
pub fn toGrid(self: *PageZoom, texture: *c.GdkTexture, from: c.graphene_rect_t, page: usize) void {
    self.stop();
    self.texture = texture;
    self.from = from;
    self.grid_page = page;
    self.direction = .to_grid;
    self.play();
}

/// Grow `texture` of `page` from `from` in Organize Pages back into the view; takes `texture`
pub fn fromGrid(self: *PageZoom, texture: *c.GdkTexture, from: c.graphene_rect_t, page: usize) void {
    self.stop();
    if (self.window().dark_mode) {
        if (darkCopy(texture)) |copy| {
            c.g_object_unref(texture);
            self.texture = copy;
        } else {
            self.texture = texture;
        }
    } else {
        self.texture = texture;
    }
    self.from = from;
    self.grid_page = page;
    self.direction = .from_grid;
    self.play();
}

/// After `stop`, which let go of any animation before
fn play(self: *PageZoom) void {
    self.progress = 0.0;
    c.gtk_widget_set_visible(self.widget, 1);
    const animation_target = c.adw_callback_animation_target_new(&onValue, self, null);
    const is_grid = self.direction == .to_grid or self.direction == .from_grid;
    const animation = c.adw_timed_animation_new(self.widget, 0.0, 1.0, if (is_grid) grid_zoom_ms else zoom_ms, animation_target);
    c.adw_timed_animation_set_easing(cast(*c.AdwTimedAnimation, animation), if (is_grid) c.ADW_EASE_IN_OUT_CUBIC else c.ADW_EASE_OUT_CUBIC);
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
    if ((self.direction == .opening or self.direction == .from_grid) and !self.pageDrawn()) {
        self.hold_timeout = c.g_timeout_add(1500, &onHoldTimeout, self);
        return;
    }
    if (self.direction == .closing) {
        if (self.path) |p| self.window().start_page.closeCover(p);
    }
    self.stop();
}

/// Where the zoom goes, in `widget`'s coordinates, as the view or the start page may still
/// be laying itself out; and whether onto the page, drawn as the view does, or the cover
fn target(self: *PageZoom) ?struct { rect: c.graphene_rect_t, page: bool } {
    switch (self.direction) {
        .opening, .from_grid => return .{ .rect = self.pageInView() orelse return null, .page = true },
        .closing => {
            const shown = self.window().start_page.shownOn(self.path orelse return null, self.widget) orelse return null;
            return .{ .rect = shown.rect, .page = shown.page };
        },
        .to_grid => {
            const pg = self.window().page_grid orelse return null;
            const rect = pg.pageRectIn(self.grid_page, self.widget) orelse return null;
            return .{ .rect = rect, .page = false };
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
    const aim = self.target();
    const to = if (aim) |g| g.rect else self.from;
    const t: f32 = @floatCast(self.progress);
    const a = self.from;
    const x = a.origin.x + (to.origin.x - a.origin.x) * t;
    const y = a.origin.y + (to.origin.y - a.origin.y) * t;
    const width = a.size.width + (to.size.width - a.size.width) * t;
    const height = a.size.height + (to.size.height - a.size.height) * t;
    // Closing onto a picture drawn light, or onto the cover, fades into it once nearly there
    const fade_from: f32 = if (self.direction == .to_grid) 0.75 else 0.6;
    const onto_page = if (aim) |g| g.page else false;
    const fades = (self.direction == .closing or self.direction == .to_grid) and (w.dark_mode or !onto_page);
    const opacity: f64 = if (fades and t > fade_from) (1.0 - t) / (1.0 - fade_from) else 1.0;
    c.gtk_snapshot_push_opacity(snapshot, opacity);
    defer c.gtk_snapshot_pop(snapshot);
    draw.paper(snapshot, x, y, width, height, draw.paperColor(w.dark_mode));
    draw.texture(snapshot, texture, x, y, width, height, false);
}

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
