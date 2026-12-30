//! Sidebar Pages tab: virtualized page thumbnails, active-page following, and page context menu.
const Thumbnails = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const c = @import("c");

const Document = @import("core").Document;
const Layout = @import("core").Layout;
const CacheKey = @import("core").cache.CacheKey;
const Sidebar = @import("../Sidebar.zig");
const PageGrid = @import("../PageGrid.zig");
const Canvas = @import("../Canvas.zig");
const draw = @import("../draw.zig");
const ui = @import("../ui.zig");
const i18n = @import("../i18n.zig");
const tr = i18n.tr;
const cast = ui.cast;

const PREFETCH: usize = 4;
const PRIORITY_BASE: u32 = 1000;
const LABEL_GAP: f64 = 6.0;
const GAP: f64 = 42.0;
const HIGHLIGHT_PAD: f32 = 8.0;
const FOLLOW_PAUSE_US: i64 = 3 * std.time.us_per_s;

canvas: *c.GtkWidget,
labels: PageGrid.Labels,
layout: Layout,
thumbs: *ui.TextureCache,
surface_scale: f64 = 1.0,
active_page: usize = 0,
following: bool = false,
scrolled_at: ?i64 = null,

fn sidebar(self: *Thumbnails) *Sidebar {
    return @fieldParentPtr("thumbnails", self);
}

pub fn create(allocator: Allocator, parent_stack: *c.AdwViewStack, thumbs: *ui.TextureCache, owner: *Sidebar) Thumbnails {
    const cb: Canvas.Callbacks = .{
        .on_snapshot = onSnapshot,
        .on_resize = onResize,
        .on_scroll = onScroll,
        .on_scale_changed = onScaleChanged,
    };
    const canvas = Canvas.create(cb, owner);
    ui.setAccessibleLabel(canvas, tr("Thumbnails"));
    const scrolled = ui.scrolledFor(canvas, .{});
    c.gtk_scrolled_window_set_kinetic_scrolling(scrolled, 1);
    _ = c.adw_view_stack_add_titled_with_icon(parent_stack, cast(*c.GtkWidget, scrolled), @tagName(Sidebar.Tab.pages), tr("Pages"), "view-grid-symbolic");

    var layout = Layout.init(allocator);
    layout.setViewport(240.0, 600.0);
    layout.setZoomMode(.fit_width);
    layout.page_gap = GAP;
    layout.pair_gap = 2.0 * HIGHLIGHT_PAD + 8.0;
    layout.fit_width_padding = 36.0;

    return .{
        .canvas = canvas,
        .labels = .init(allocator, canvas),
        .layout = layout,
        .thumbs = thumbs,
    };
}

pub fn connectSignals(self: *Thumbnails) void {
    _ = ui.onClick(self.canvas, 1, &onClick, self);
    ui.onContextMenu(self.canvas, Thumbnails, self, .{ .show = menuAt });
    ui.onKey(self.canvas, false, &onKey, self);
}

pub fn deinit(self: *Thumbnails) void {
    self.labels.deinit();
    self.layout.deinit();
}

pub fn clear(self: *Thumbnails, update_ui: bool) void {
    self.layout.clear();
    self.labels.clear();
    if (update_ui) {
        Canvas.setVirtualSize(self.canvas, 0.0, 0.0);
        Canvas.queueDraw(self.canvas);
    }
}

pub fn load(self: *Thumbnails, doc: *Document, surface_scale: f64) void {
    self.surface_scale = surface_scale;
    self.layout.setPages(doc.page_sizes) catch {};
    const vp = Canvas.getViewport(self.canvas);
    if (vp.w > 40 and vp.h > 40) {
        self.layout.setViewport(@floatFromInt(vp.w), @floatFromInt(vp.h));
    }
    Canvas.setVirtualSize(self.canvas, self.layout.total_width, self.layout.total_height);
    Canvas.setScroll(self.canvas, 0.0, 0.0);
}

pub fn pagesChanged(self: *Thumbnails, doc: *Document) void {
    self.layout.setPages(doc.page_sizes) catch {};
    self.labels.clear();
    Canvas.setVirtualSize(self.canvas, self.layout.total_width, self.layout.total_height);
    if (self.sidebar().tabShown(.pages)) Canvas.queueDraw(self.canvas);
}

pub fn setPageLayout(self: *Thumbnails, dual: bool, odd_left: bool, rtl: bool) void {
    self.layout.dual = dual;
    self.layout.odd_left = odd_left;
    self.layout.rtl = rtl;
    if (self.layout.pageCount() == 0) return;
    self.layout.recompute();
    Canvas.setVirtualSize(self.canvas, self.layout.total_width, self.layout.total_height);
    self.refreshIfVisible();
}

pub fn refreshIfVisible(self: *Thumbnails) void {
    if (!self.sidebar().tabShown(.pages)) return;
    self.scheduleVisible();
    Canvas.queueDraw(self.canvas);
}

pub fn setActivePage(self: *Thumbnails, page_index: usize) void {
    if (self.active_page == page_index) return;
    self.active_page = page_index;
    if (self.sidebar().tabShown(.pages)) {
        self.followPage();
        Canvas.queueDraw(self.canvas);
    }
}

pub fn followPage(self: *Thumbnails) void {
    const sb = self.sidebar();
    if (!sb.tabShown(.pages)) return;
    if (self.scrolled_at) |t| if (std.Io.Clock.awake.now(sb.io).toMicroseconds() - t < FOLLOW_PAUSE_US) return;
    const rects = self.layout.page_rects;
    if (self.active_page >= rects.len) return;
    const r = rects[self.active_page];
    const pad: f64 = HIGHLIGHT_PAD;
    const top = r.y - pad;
    const bottom = r.y + r.height + GAP - pad;
    const pos = Canvas.getScroll(self.canvas);
    const h: f64 = @floatFromInt(Canvas.getViewport(self.canvas).h);
    if (h <= 0) return;
    const y = if (top < pos.y) top else if (bottom > pos.y + h) bottom - h else return;
    self.following = true;
    defer self.following = false;
    Canvas.setScroll(self.canvas, pos.x, @max(0, y));
}

pub fn rendered(self: *Thumbnails) void {
    if (self.sidebar().tabShown(.pages)) Canvas.queueDraw(self.canvas);
}

pub fn scheduleVisible(self: *Thumbnails) void {
    const sb = self.sidebar();
    if (!sb.tabShown(.pages)) return;
    const r = sb.renderer orelse return;
    if (self.layout.pageCount() == 0) return;

    const sy = Canvas.getScroll(self.canvas).y;
    const eff_scale = self.layout.effectiveRenderScale(self.surface_scale);
    const s_key = self.layout.scaleKey(self.surface_scale);
    const range = self.layout.visibleRange(sy, self.layout.viewport_height, PREFETCH);
    const center = self.layout.currentPage(sy, self.layout.viewport_height);

    const q = r.queue(.thumb, self.thumbs, center, PRIORITY_BASE);
    defer q.end();
    for (range.start..range.end) |p| q.page(p, .{ .page_index = p, .scale_key = s_key }, eff_scale, null);
}

fn onSnapshot(userdata: ?*anyopaque, snapshot: draw.Snapshot, _: c_int, height: c_int) void {
    const sb: *Sidebar = cast(*Sidebar, userdata orelse return);
    const self = &sb.thumbnails;
    if (self.layout.pageCount() == 0) return;

    const scroll = Canvas.getScroll(self.canvas);
    const sx = scroll.x;
    const sy = scroll.y;
    const s_key = self.layout.scaleKey(self.surface_scale);
    // Extend one row above so labels and highlight cards reaching into view draw cleanly.
    const vis = self.layout.visibleRange(@max(0.0, sy - GAP), @as(f64, @floatFromInt(height)) + GAP, 0);
    var fg: c.GdkRGBA = undefined;
    c.gtk_widget_get_color(self.canvas, &fg);

    var p = vis.start;
    while (p < vis.end) : (p += 1) {
        const rect = self.layout.page_rects[p];
        const rx: f32 = @floatCast(rect.x - sx);
        const ry: f32 = @floatCast(rect.y - sy);
        const rw: f32 = @floatCast(rect.width);
        const rh: f32 = @floatCast(rect.height);

        const label = self.labels.get(sb.doc, p);
        const label_y = ry + rh + @as(f32, @floatCast(LABEL_GAP));
        if (p == self.active_page) {
            const pad = HIGHLIGHT_PAD;
            const label_h = if (label) |l| l.h else 0.0;
            const card_h = label_y + label_h + pad * 0.5 - (ry - pad);
            draw.roundedRect(snapshot, rx - pad, ry - pad, rw + 2.0 * pad, card_h, 10.0, .{ fg.red, fg.green, fg.blue, 0.1 });
        }

        draw.paper(snapshot, rx, ry, rw, rh, draw.white);
        const key: CacheKey = .{ .page_index = p, .scale_key = s_key };
        ui.drawCached(snapshot, self.thumbs, key, rx, ry, rw, rh, false);
        if (label) |l| draw.layout(snapshot, l.layout, rx + (rw - l.w) * 0.5, label_y, .{ fg.red, fg.green, fg.blue, 0.7 });
    }
}

fn onResize(userdata: ?*anyopaque, width: c_int, height: c_int) void {
    const sb: *Sidebar = cast(*Sidebar, userdata orelse return);
    const self = &sb.thumbnails;
    if (width < 40 or height < 40) return;
    self.layout.setViewport(@floatFromInt(width), @floatFromInt(height));
    Canvas.setVirtualSize(self.canvas, self.layout.total_width, self.layout.total_height);
    self.followPage();
    self.scheduleVisible();
}

fn onScroll(userdata: ?*anyopaque, _: f64, _: f64) void {
    const sb: *Sidebar = cast(*Sidebar, userdata orelse return);
    const self = &sb.thumbnails;
    if (!self.following) self.scrolled_at = std.Io.Clock.awake.now(sb.io).toMicroseconds();
    self.scheduleVisible();
}

fn onScaleChanged(userdata: ?*anyopaque, scale: f64) void {
    const sb: *Sidebar = cast(*Sidebar, userdata orelse return);
    const self = &sb.thumbnails;
    if (@abs(self.surface_scale - scale) < 1e-4) return;
    self.surface_scale = scale;
    self.scheduleVisible();
}

fn onClick(_: *c.GtkGestureClick, _: c_int, x: f64, y: f64, userdata: ?*anyopaque) callconv(.c) void {
    const self: *Thumbnails = cast(*Thumbnails, userdata orelse return);
    const page = self.at(x, y) orelse return;
    self.sidebar().emit(.{ .jump = .{ .page = page, .y_pt = 0.0 } });
}

fn onKey(_: *c.GtkEventControllerKey, keyval: c.guint, _: c.guint, state: c.GdkModifierType, userdata: ?*anyopaque) callconv(.c) c.gboolean {
    const self: *Thumbnails = cast(*Thumbnails, userdata orelse return 0);
    if ((state & (c.GDK_CONTROL_MASK | c.GDK_ALT_MASK | c.GDK_SUPER_MASK)) != 0) return 0;
    const n = self.layout.pageCount();
    if (n == 0) return 0;
    const target: usize = switch (keyval) {
        c.GDK_KEY_Return, c.GDK_KEY_KP_Enter, c.GDK_KEY_space => {
            self.sidebar().emit(.{ .jump = .{ .page = @min(self.active_page, n - 1), .y_pt = 0.0 } });
            return 1;
        },
        c.GDK_KEY_j, c.GDK_KEY_Down => self.layout.rowEnd(self.layout.rowStart(@min(self.active_page, n - 1))),
        c.GDK_KEY_k, c.GDK_KEY_Up => blk: {
            const start = self.layout.rowStart(@min(self.active_page, n - 1));
            break :blk if (start > 0) self.layout.rowStart(start - 1) else 0;
        },
        c.GDK_KEY_h, c.GDK_KEY_Left => self.active_page -| 1,
        c.GDK_KEY_l, c.GDK_KEY_Right => @min(n - 1, self.active_page + 1),
        c.GDK_KEY_g, c.GDK_KEY_Home => 0,
        c.GDK_KEY_G, c.GDK_KEY_End => n - 1,
        c.GDK_KEY_d, c.GDK_KEY_Page_Down => @min(n - 1, self.active_page + 5),
        c.GDK_KEY_u, c.GDK_KEY_Page_Up => self.active_page -| 5,
        else => return 0,
    };
    const clamped = @min(target, n - 1);
    self.scrolled_at = null;
    self.active_page = clamped;
    self.followPage();
    Canvas.queueDraw(self.canvas);
    return 1;
}

fn menuAt(self: *Thumbnails, x: f64, y: f64) void {
    const page = self.at(x, y) orelse return;
    self.sidebar().emit(.{ .page_menu = .{ .page = page, .widget = self.canvas, .x = x, .y = y } });
}

fn at(self: *const Thumbnails, x: f64, y: f64) ?usize {
    if (self.layout.pageCount() == 0) return null;
    const scroll = Canvas.getScroll(self.canvas);
    const hit = self.layout.hitTest(x + scroll.x, y + scroll.y) orelse
        self.layout.hitTest(x + scroll.x, y + scroll.y - GAP * 0.75) orelse return null;
    return hit.page_index;
}
