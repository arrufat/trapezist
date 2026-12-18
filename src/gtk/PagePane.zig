//! A read-only page view of a document beside the window's, with its own layout,
//! renders and scrolling, and a hook to draw over its pages. Its drawing and render
//! queueing are the window's too
const PagePane = @This();

const std = @import("std");
const c = @import("c");

const Document = @import("core").Document;
const Layout = @import("core").Layout;
const geometry = @import("core").geometry;
const CacheKey = @import("core").cache.CacheKey;
const Renderer = @import("Renderer.zig");
const Canvas = @import("Canvas.zig");
const draw = @import("draw.zig");
const ui = @import("ui.zig");
const cast = ui.cast;

const CACHE_BYTES: usize = 48 * 1024 * 1024;
/// Pages rendered beyond those on screen, each way
const PREFETCH_PAGES: usize = 2;

allocator: std.mem.Allocator,
/// Borrowed
doc: *Document,
renderer: *Renderer,
cache: ui.TextureCache,
layout: Layout,
canvas: *c.GtkWidget,
/// The canvas in its scrolled window, to place in the window
root: *c.GtkWidget,
surface_scale: f64 = 1.0,
dark: bool = false,
relayouting: bool = false,
completed: std.ArrayList(Renderer.CompletedRender) = .empty,
hooks: Hooks,

pub const Hooks = struct {
    userdata: ?*anyopaque,
    /// Over page `page`, drawn with its top-left at (x, y)
    draw_page: *const fn (?*anyopaque, draw.Snapshot, page: usize, x: f32, y: f32) void,
    scrolled: *const fn (?*anyopaque) void,
};

pub fn create(allocator: std.mem.Allocator, io: std.Io, doc: *Document, dark: bool, hooks: Hooks) !*PagePane {
    const self = try allocator.create(PagePane);
    errdefer allocator.destroy(self);
    const cb: Canvas.Callbacks = .{
        .on_snapshot = onSnapshot,
        .on_resize = onResize,
        .on_scroll = onScroll,
        .on_scale_changed = onScaleChanged,
    };
    const canvas = Canvas.create(cb, self);
    const scrolled: *c.GtkScrolledWindow = cast(*c.GtkScrolledWindow, c.gtk_scrolled_window_new());
    c.gtk_scrolled_window_set_policy(scrolled, c.GTK_POLICY_AUTOMATIC, c.GTK_POLICY_AUTOMATIC);
    c.gtk_scrolled_window_set_child(scrolled, canvas);
    self.* = .{
        .allocator = allocator,
        .doc = doc,
        .renderer = undefined,
        .cache = ui.TextureCache.init(allocator, CACHE_BYTES),
        .layout = Layout.init(allocator),
        .canvas = canvas,
        .root = cast(*c.GtkWidget, scrolled),
        .dark = dark,
        .hooks = hooks,
    };
    errdefer {
        self.cache.deinit();
        self.layout.deinit();
    }
    // Held until destroy, whoever else holds the widget
    _ = c.g_object_ref_sink(self.root);
    errdefer c.g_object_unref(self.root);
    try self.layout.setPages(doc.page_sizes);
    self.renderer = try Renderer.init(allocator, io, doc, 2, &onRenderedIdle, self);
    return self;
}

pub fn destroy(self: *PagePane) void {
    self.renderer.deinit();
    if (c.gtk_widget_get_parent(self.root)) |_| c.gtk_widget_unparent(self.root);
    c.g_object_unref(self.root);
    self.cache.deinit();
    self.layout.deinit();
    // Their samples went to textures
    self.completed.deinit(self.allocator);
    self.allocator.destroy(self);
}

pub fn queueDraw(self: *PagePane) void {
    Canvas.queueDraw(self.canvas);
}

pub fn setDark(self: *PagePane, dark: bool) void {
    if (self.dark == dark) return;
    self.dark = dark;
    self.renderer.dropQueued();
    self.render();
}

/// The page and unrotated page y at `fraction` down the view
pub fn spotAt(self: *const PagePane, fraction: f64) Layout.Spot {
    return self.layout.spotAtY(Canvas.getScroll(self.canvas).y + fraction * self.layout.viewport_height);
}

/// Scroll so page y `y_pt` of `page` is `fraction` down the view
pub fn scrollToSpot(self: *PagePane, page: usize, y_pt: f32, fraction: f64) void {
    const y = self.layout.yOfSpot(page, y_pt) - fraction * self.layout.viewport_height;
    Canvas.setScroll(self.canvas, Canvas.getScroll(self.canvas).x, @max(0, y));
}

fn render(self: *PagePane) void {
    queueVisible(self.renderer, &self.cache, &self.layout, self.surface_scale, Canvas.getScroll(self.canvas), self.dark);
    self.queueDraw();
}

fn relayout(self: *PagePane, x: f64, y: f64) void {
    self.renderer.dropQueued();
    {
        self.relayouting = true;
        defer self.relayouting = false;
        Canvas.setVirtualSize(self.canvas, self.layout.total_width, self.layout.total_height);
        Canvas.setScroll(self.canvas, x, y);
    }
    self.render();
}

/// Show the pages at `zoom`, keeping the line at the top in place
pub fn setZoom(self: *PagePane, zoom: f64) void {
    if (self.layout.zoom_mode == .manual and @abs(self.layout.zoom - zoom) < 1e-4) return;
    const top = self.layout.spotAtY(Canvas.getScroll(self.canvas).y);
    self.layout.setManualZoom(zoom);
    self.relayout(0, self.layout.yOfSpot(top.page, top.y_pt));
}

fn onResize(userdata: ?*anyopaque, width: c_int, height: c_int) void {
    const self = cast(*PagePane, userdata orelse return);
    if (width < 1 or height < 1) return;
    const vw: f64 = @floatFromInt(width);
    const vh: f64 = @floatFromInt(height);
    if (vw == self.layout.viewport_width and vh == self.layout.viewport_height) return;
    // Keep the line at the top in place as the fitted zoom changes
    const top = self.layout.spotAtY(Canvas.getScroll(self.canvas).y);
    self.layout.setViewport(vw, vh);
    self.relayout(0, self.layout.yOfSpot(top.page, top.y_pt));
}

fn onScroll(userdata: ?*anyopaque, _: f64, _: f64) void {
    const self = cast(*PagePane, userdata orelse return);
    if (self.relayouting) return;
    self.render();
    self.hooks.scrolled(self.hooks.userdata);
}

fn onScaleChanged(userdata: ?*anyopaque, scale: f64) void {
    const self = cast(*PagePane, userdata orelse return);
    if (@abs(self.surface_scale - scale) < 1e-4) return;
    self.surface_scale = scale;
    self.renderer.dropQueued();
    self.render();
}

fn onSnapshot(userdata: ?*anyopaque, snapshot: draw.Snapshot, width: c_int, height: c_int) void {
    const self = cast(*PagePane, userdata orelse return);
    draw.rect(snapshot, 0, 0, @floatFromInt(width), @floatFromInt(height), .{ 0.16, 0.16, 0.18, 1.0 });
    if (self.layout.pageCount() == 0) return;
    const scroll = Canvas.getScroll(self.canvas);
    const s_key = self.layout.scaleKey(self.surface_scale);
    const vis = self.layout.visibleRange(scroll.y, @floatFromInt(height), 0);
    for (vis.start..vis.end) |p| {
        const at = drawPage(snapshot, &self.cache, &self.layout, viewKey(&self.layout, p, s_key, self.dark), self.surface_scale, scroll, self.dark);
        self.hooks.draw_page(self.hooks.userdata, snapshot, p, at.x, at.y);
    }
}

fn onRenderedIdle(userdata: ?*anyopaque) callconv(.c) void {
    const self = cast(*PagePane, userdata orelse return);
    self.completed.clearRetainingCapacity();
    if (self.renderer.drainCompleted(&self.completed)) self.render();
    for (self.completed.items) |item| {
        const t = draw.textureFromRgba(item.pixmap.samples, item.pixmap.len, item.pixmap.width, item.pixmap.height, item.pixmap.stride, false, &Document.freeSamples) orelse continue;
        self.cache.put(item.key.cache_key, t, item.pixmap.len) catch draw.unref(t);
    }
    if (self.completed.items.len > 0) self.queueDraw();
}

// ---- Shared with the window's page view ----

/// Cache key for page `page` as shown: its rotation and dark mode
pub fn viewKey(layout: *const Layout, page: usize, scale_key: u32, dark: bool) CacheKey {
    return .{
        .page_index = page,
        .scale_key = scale_key,
        .rotation_deg = @intCast(layout.rotation_deg),
        .dark = dark,
    };
}

/// Page `key.page_index` on its paper, from `cache`, by tiles at deep zoom; where its
/// top-left went
pub fn drawPage(snapshot: draw.Snapshot, cache: *ui.TextureCache, layout: *const Layout, key: CacheKey, surface_scale: f64, scroll: geometry.ScrollPos, dark: bool) struct { x: f32, y: f32 } {
    const p = key.page_index;
    const rect = layout.page_rects[p];
    const rx: f32 = @floatCast(rect.x - scroll.x);
    const ry: f32 = @floatCast(rect.y - scroll.y);
    const rw: f32 = @floatCast(rect.width);
    const rh: f32 = @floatCast(rect.height);
    draw.paper(snapshot, rx, ry, rw, rh, draw.paperColor(dark));

    const size = layout.pagePixelSize(p, surface_scale);
    if (!size.needsTiles()) {
        ui.drawCached(snapshot, cache, key, rx, ry, rw, rh, false);
        return .{ .x = rx, .y = ry };
    }
    const tiles = layout.visibleTiles(p, size, scroll.x, scroll.y);
    // A whole-page fallback underneath only while some visible tile is still streaming in
    if (!tilesDrawn(cache, key, tiles)) {
        if (cache.getBestFallback(key)) |fb| draw.texture(snapshot, fb.handle, rx, ry, rw, rh, true);
    }
    const ds: f32 = @floatCast(surface_scale);
    var it = tiles;
    while (it.next()) |t| {
        const tile_tex = cache.get(key.tile(t.x, t.y)) orelse continue;
        // Snapped to device pixels: antialiased edges of neighbouring tiles let the paper through
        const dx0 = snapToPixel(rx + @as(f32, @floatCast(t.dest_x0)), ds);
        const dy0 = snapToPixel(ry + @as(f32, @floatCast(t.dest_y0)), ds);
        const dx1 = snapToPixel(rx + @as(f32, @floatCast(t.dest_x1)), ds);
        const dy1 = snapToPixel(ry + @as(f32, @floatCast(t.dest_y1)), ds);
        draw.texture(snapshot, tile_tex, dx0, dy0, dx1 - dx0, dy1 - dy0, false);
    }
    return .{ .x = rx, .y = ry };
}

/// Whether every one of `tiles` of the page of `key` is in `cache`
pub fn tilesDrawn(cache: *ui.TextureCache, key: CacheKey, tiles: Layout.TileIterator) bool {
    var it = tiles;
    while (it.next()) |t| {
        if (cache.get(key.tile(t.x, t.y)) == null) return false;
    }
    return true;
}

/// Queue the pages on screen and a few around them, the visible tiles of those zoomed in
pub fn queueVisible(renderer: *Renderer, cache: *const ui.TextureCache, layout: *const Layout, surface_scale: f64, scroll: geometry.ScrollPos, dark: bool) void {
    if (layout.pageCount() == 0) return;
    const eff_scale = layout.effectiveRenderScale(surface_scale);
    const s_key = layout.scaleKey(surface_scale);
    const range = layout.visibleRange(scroll.y, layout.viewport_height, PREFETCH_PAGES);
    const q = renderer.queue(.view, cache, layout.currentPage(scroll.y, layout.viewport_height), 0);
    defer q.end();
    for (range.start..range.end) |p| {
        const size = layout.pagePixelSize(p, surface_scale);
        const key = viewKey(layout, p, s_key, dark);
        if (!size.needsTiles()) {
            q.page(p, key, eff_scale, null);
            continue;
        }
        var tiles = layout.visibleTiles(p, size, scroll.x, scroll.y);
        while (tiles.next()) |t| q.page(p, key.tile(t.x, t.y), eff_scale, .{ .x = t.clip_x, .y = t.clip_y, .w = t.clip_w, .h = t.clip_h });
    }
}

/// `v` (CSS px) moved to the nearest device-pixel boundary at `scale`
fn snapToPixel(v: f32, scale: f32) f32 {
    return @round(v * scale) / scale;
}
