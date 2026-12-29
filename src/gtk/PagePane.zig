//! Read-only page pane (used for side-by-side comparison) and shared page-view rendering helpers.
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
const PREFETCH_PAGES: usize = 2;

allocator: std.mem.Allocator,
doc: *Document,
renderer: *Renderer,
cache: ui.TextureCache,
layout: Layout,
canvas: *c.GtkWidget,
/// Canvas inside its scrolled window.
root: *c.GtkWidget,
surface_scale: f64 = 1.0,
dark: bool = false,
relayouting: bool = false,
completed: std.ArrayList(Renderer.CompletedRender) = .empty,
hooks: Hooks,

pub const Hooks = struct {
    userdata: ?*anyopaque,
    /// Overlay hook called after drawing `page` with its top-left at `(x, y)`.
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
    const scrolled = ui.scrolledFor(canvas, .{ .hpolicy = c.GTK_POLICY_AUTOMATIC });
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

/// Page and unrotated y coordinate (points) at `fraction` down the viewport.
pub fn spotAt(self: *const PagePane, fraction: f64) Layout.Spot {
    return self.layout.spotAtY(Canvas.getScroll(self.canvas).y + fraction * self.layout.viewport_height);
}

/// Scroll so `y_pt` of `page` sits at `fraction` down the viewport.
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

/// Set manual `zoom` while preserving the top line's document spot.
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
    const top = self.layout.spotAtY(Canvas.getScroll(self.canvas).y);
    self.layout.setViewport(vw, vh);
    self.relayout(0, self.layout.yOfSpot(top.page, top.y_pt));
}

fn onScroll(userdata: ?*anyopaque, _: f64, _: f64) void {
    const self = cast(*PagePane, userdata orelse return);
    if (self.relayouting) return;
    // Canvas queues a draw right after `on_scroll`; only refresh the render queue here.
    queueVisible(self.renderer, &self.cache, &self.layout, self.surface_scale, Canvas.getScroll(self.canvas), self.dark);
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
    const res = drainCompleted(self.renderer, &self.completed, &self.cache, null, {}, null);
    if (res.dropped_stale) self.render();
    if (res.view) self.queueDraw();
}

pub const DrainResult = struct {
    dropped_stale: bool = false,
    view: bool = false,
    thumbs: bool = false,
};

/// Drain completed renders from `renderer` into `view_cache` / `thumb_cache`, calling `on_view` per view page.
pub fn drainCompleted(
    renderer: *Renderer,
    scratch: *std.ArrayList(Renderer.CompletedRender),
    view_cache: ?*ui.TextureCache,
    thumb_cache: ?*ui.TextureCache,
    ctx: anytype,
    comptime on_view: ?fn (@TypeOf(ctx), usize) void,
) DrainResult {
    scratch.clearRetainingCapacity();
    var res: DrainResult = .{ .dropped_stale = renderer.drainCompleted(scratch) };
    for (scratch.items) |item| {
        const tex = draw.textureFromRgba(
            item.pixmap.samples,
            item.pixmap.len,
            item.pixmap.width,
            item.pixmap.height,
            item.pixmap.stride,
            true,
            &Document.freeSamples,
        ) orelse continue;
        switch (item.key.target) {
            .thumb, .grid => {
                if (thumb_cache) |tc| tc.put(item.key.cache_key, tex, item.pixmap.len) catch draw.unref(tex) else draw.unref(tex);
                res.thumbs = true;
            },
            .view => {
                if (view_cache) |vc| vc.put(item.key.cache_key, tex, item.pixmap.len) catch draw.unref(tex) else draw.unref(tex);
                if (on_view) |f| f(ctx, item.key.cache_key.page_index);
                res.view = true;
            },
        }
    }
    return res;
}

/// Cache key for `page` with `layout`'s rotation and `dark` mode.
pub fn viewKey(layout: *const Layout, page: usize, scale_key: u32, dark: bool) CacheKey {
    return .{
        .page_index = page,
        .scale_key = scale_key,
        .rotation_deg = @intCast(layout.rotation_deg),
        .dark = dark,
    };
}

/// Draw `key.page_index` (whole or tiled at deep zoom) and return its viewport top-left.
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
    var tex_buf: [64]?draw.Texture = undefined;
    var count: usize = 0;
    var missing = false;
    var it = tiles;
    while (it.next()) |t| : (count += 1) {
        const tile_key = key.tile(t.x, t.y);
        if (count < tex_buf.len) {
            const found = cache.get(tile_key);
            tex_buf[count] = found;
            if (found == null) missing = true;
        } else if (!cache.contains(tile_key)) {
            missing = true;
        }
    }
    if (missing) {
        if (cache.getBestFallback(key)) |fb| draw.texture(snapshot, fb.handle, rx, ry, rw, rh, true);
    }
    const ds: f32 = @floatCast(surface_scale);
    it = tiles;
    var i: usize = 0;
    while (it.next()) |t| : (i += 1) {
        const tile_tex = (if (i < tex_buf.len) tex_buf[i] else cache.get(key.tile(t.x, t.y))) orelse continue;
        // Snap tile edges to device pixels to prevent antialiased seams between adjacent tiles.
        const dx0 = snapToPixel(rx + @as(f32, @floatCast(t.dest_x0)), ds);
        const dy0 = snapToPixel(ry + @as(f32, @floatCast(t.dest_y0)), ds);
        const dx1 = snapToPixel(rx + @as(f32, @floatCast(t.dest_x1)), ds);
        const dy1 = snapToPixel(ry + @as(f32, @floatCast(t.dest_y1)), ds);
        draw.texture(snapshot, tile_tex, dx0, dy0, dx1 - dx0, dy1 - dy0, false);
    }
    return .{ .x = rx, .y = ry };
}

/// True when every tile in `tiles` is present in `cache`.
pub fn tilesDrawn(cache: *const ui.TextureCache, key: CacheKey, tiles: Layout.TileIterator) bool {
    var it = tiles;
    while (it.next()) |t| {
        if (!cache.contains(key.tile(t.x, t.y))) return false;
    }
    return true;
}

/// Enqueue visible pages (plus prefetch margin), split into visible tiles when zoomed in.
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

fn snapToPixel(v: f32, scale: f32) f32 {
    return @round(v * scale) / scale;
}
