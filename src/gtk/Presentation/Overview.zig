//! Zoom-out Slide Overview Grid (Tab): responsive grid layout, keyboard & pointer navigation,
//! smooth zoom-out / zoom-in animation via AdwTimedAnimation, and background thumbnail queueing.
const Overview = @This();

const std = @import("std");
const c = @import("c");
const ui = @import("../ui.zig");
const draw = @import("../draw.zig");
const Canvas = @import("../Canvas.zig");
const cast = ui.cast;
const connect = ui.connect;

const Presentation = @import("../Presentation.zig");
const Labels = @import("../PageGrid.zig").Labels;
const SlideBox = @import("Transitions.zig").SlideBox;

const ANIM_MS: c_uint = 240;
const PAD: f32 = 28.0;
const GAP: f32 = 18.0;
const LABEL_H: f32 = 22.0;
const MIN_CARD_W: f32 = 180.0;
const MIN_CARD_H: f32 = 110.0;
const MAX_COLS: usize = 7;

pub const State = enum { closed, opening, open, closing };

pub const GridLayout = struct {
    cols: usize,
    rows: usize,
    card_w: f32,
    card_h: f32,
    slide_h: f32,
    origin_x: f32,
    origin_y: f32,
    max_scroll: f32,

    /// Cell bounding box (including label area) in scrolled viewport coordinates.
    pub fn cellRect(self: GridLayout, idx: usize, scroll_y: f32) SlideBox {
        const col = idx % self.cols;
        const row = idx / self.cols;
        return .{
            .x = self.origin_x + @as(f32, @floatFromInt(col)) * (self.card_w + GAP),
            .y = self.origin_y + @as(f32, @floatFromInt(row)) * (self.card_h + GAP) - scroll_y,
            .w = self.card_w,
            .h = self.card_h,
        };
    }

    /// Slide image area inside cell `idx` (above the slide number label).
    pub fn slideRect(self: GridLayout, idx: usize, scroll_y: f32) SlideBox {
        const cell = self.cellRect(idx, scroll_y);
        return .{ .x = cell.x, .y = cell.y, .w = cell.w, .h = self.slide_h };
    }

    /// Hit-test viewport point `(x, y)` against cells `0..count`.
    pub fn hitTest(self: GridLayout, x: f32, y: f32, scroll_y: f32, count: usize) ?usize {
        if (count == 0 or self.cols == 0) return null;
        const rel_x = x - self.origin_x;
        const rel_y = y + scroll_y - self.origin_y;
        if (rel_x < 0 or rel_y < 0) return null;
        const step_x = self.card_w + GAP;
        const step_y = self.card_h + GAP;
        const col: usize = @intFromFloat(@floor(rel_x / step_x));
        const row: usize = @intFromFloat(@floor(rel_y / step_y));
        if (col >= self.cols or row >= self.rows) return null;
        // Ensure point is inside card rather than gap
        if (rel_x - @as(f32, @floatFromInt(col)) * step_x > self.card_w) return null;
        if (rel_y - @as(f32, @floatFromInt(row)) * step_y > self.card_h) return null;
        const idx = row * self.cols + col;
        return if (idx < count) idx else null;
    }

    /// Inclusive-exclusive range of slides visible inside `[0, vp_h]` plus 1 row margin.
    pub fn visibleRange(self: GridLayout, scroll_y: f32, vp_h: f32, count: usize) struct { start: usize, end: usize } {
        if (count == 0 or self.cols == 0) return .{ .start = 0, .end = 0 };
        const step_y = self.card_h + GAP;
        const first_row_f = @floor((scroll_y - self.origin_y) / step_y);
        const first_row: usize = if (first_row_f > 1.0) @intFromFloat(first_row_f - 1.0) else 0;
        const last_row_f = @ceil((scroll_y + vp_h - self.origin_y) / step_y);
        const last_row: usize = if (last_row_f > 0.0) @min(self.rows, @as(usize, @intFromFloat(last_row_f)) + 1) else 1;
        return .{
            .start = @min(count, first_row * self.cols),
            .end = @min(count, last_row * self.cols),
        };
    }
};

/// Compute the largest clean grid layout for `count` slides with representative `aspect = w / h`.
pub fn computeLayout(vp_w: f32, vp_h: f32, count: usize, aspect: f32) GridLayout {
    const safe_aspect = std.math.clamp(aspect, 0.4, 3.0);
    const n = @max(count, 1);
    const avail_w = @max(120.0, vp_w - 2.0 * PAD);
    const avail_h = @max(120.0, vp_h - 2.0 * PAD);

    const raw_cols: f32 = @floor((avail_w + GAP) / (MIN_CARD_W + GAP));
    const max_cols_fit: usize = @intFromFloat(std.math.clamp(raw_cols, 1.0, @as(f32, @floatFromInt(MAX_COLS))));
    const max_cols: usize = @min(max_cols_fit, n);

    // The most columns, scrolling, unless some number of them fits without
    var best_cols: usize = max_cols;
    var best_w: f32 = 0.0;

    for (1..max_cols + 1) |cols| {
        const rows = (n + cols - 1) / cols;
        const max_w = (avail_w - GAP * @as(f32, @floatFromInt(cols - 1))) / @as(f32, @floatFromInt(cols));
        const max_card_h = (avail_h - GAP * @as(f32, @floatFromInt(rows - 1))) / @as(f32, @floatFromInt(rows));
        const max_slide_h = max_card_h - LABEL_H;
        if (max_slide_h < MIN_CARD_H - LABEL_H) continue;

        const slide_w = @min(max_w, max_slide_h * safe_aspect);
        if (slide_w > best_w) {
            best_w = slide_w;
            best_cols = cols;
        }
    }

    const cols = best_cols;
    const rows = (n + cols - 1) / cols;
    const col_w = (avail_w - GAP * @as(f32, @floatFromInt(cols - 1))) / @as(f32, @floatFromInt(cols));

    const card_w = if (best_w > 0.0) best_w else col_w;
    const slide_h = card_w / safe_aspect;
    const card_h = slide_h + LABEL_H;
    const grid_w = @as(f32, @floatFromInt(cols)) * card_w + @as(f32, @floatFromInt(cols - 1)) * GAP;
    const grid_h = @as(f32, @floatFromInt(rows)) * card_h + @as(f32, @floatFromInt(rows - 1)) * GAP;
    const total_h = grid_h + 2.0 * PAD;
    const max_scroll = @max(0.0, total_h - vp_h);
    const origin_x = @max(PAD, (vp_w - grid_w) * 0.5);
    const origin_y = if (max_scroll <= 0.5) @max(PAD, (vp_h - grid_h) * 0.5) else PAD;

    return .{
        .cols = cols,
        .rows = rows,
        .card_w = card_w,
        .card_h = card_h,
        .slide_h = slide_h,
        .origin_x = origin_x,
        .origin_y = origin_y,
        .max_scroll = max_scroll,
    };
}

state: State = .closed,
/// 0 = full-screen hero slide, 1 = full grid overview.
progress: f64 = 0.0,
animation: ?*c.AdwAnimation = null,
/// Currently active overlay canvas (either Audience's or Console's).
host: ?*c.GtkWidget = null,
/// Slide currently highlighted by keyboard or pointer.
focused: usize = 0,
hovered: ?usize = null,
/// Slide being animated between fullscreen `hero_box` and its grid cell.
hero_slide: usize = 0,
hero_box: SlideBox = .{ .x = 0, .y = 0, .w = 0, .h = 0 },
scroll_y: f32 = 0.0,
/// Surface scale of the active host canvas.
surface_scale: f64 = 1.0,
/// Slide numbers, laid out for `host`
labels: ?Labels = null,
/// Last pointer position so a stationary mouse never steals keyboard focus while scrolling.
last_mouse_x: f64 = 0,
last_mouse_y: f64 = 0,
has_mouse_pos: bool = false,

pub fn isOpen(self: *const Overview) bool {
    return self.state != .closed;
}

/// Immediately tear down any active overview animation and hide its host canvas.
pub fn stop(self: *Overview) void {
    self.cancelAnim();
    if (self.labels) |*l| l.deinit();
    self.labels = null;
    if (self.host) |h| {
        c.gtk_widget_set_visible(h, 0);
        c.gtk_widget_set_can_target(h, 0);
    }
    self.host = null;
    self.hovered = null;
    self.has_mouse_pos = false;
    self.state = .closed;
    self.progress = 0.0;
}

/// Create an overlay canvas wired to `Overview` callbacks for either `Audience` or `Console`.
pub fn createCanvas(p: *Presentation) *c.GtkWidget {
    const canvas = Canvas.create(.{
        .on_snapshot = onSnapshot,
        .on_resize = onResize,
        .on_scale_changed = onScaleChanged,
    }, p);
    c.gtk_widget_set_visible(canvas, 0);
    c.gtk_widget_set_can_target(canvas, 0);

    const motion = c.gtk_event_controller_motion_new().?;
    connect(motion, "motion", &onMotion, p);
    connect(motion, "leave", &onLeave, p);
    c.gtk_widget_add_controller(canvas, motion);

    _ = ui.onClick(canvas, c.GDK_BUTTON_PRIMARY, &onClick, p);

    const scroll = c.gtk_event_controller_scroll_new(c.GTK_EVENT_CONTROLLER_SCROLL_VERTICAL).?;
    connect(scroll, "scroll", &onScroll, p);
    c.gtk_widget_add_controller(canvas, scroll);
    return canvas;
}

/// Open the overview on `host_canvas`, smoothly zooming out from `hero_box`.
pub fn open(self: *Overview, p: *Presentation, host_canvas: *c.GtkWidget, hero_box: SlideBox) void {
    if (self.host != null and self.host != host_canvas) self.stop();
    self.cancelAnim();

    self.host = host_canvas;
    if (self.labels == null) self.labels = .init(p.allocator, host_canvas);
    self.hero_slide = p.current_slide;
    self.focused = p.current_slide;
    self.hovered = null;
    self.has_mouse_pos = false;
    self.hero_box = hero_box;
    self.surface_scale = Canvas.getSurfaceScale(host_canvas);

    c.gtk_widget_set_visible(host_canvas, 1);
    c.gtk_widget_set_can_target(host_canvas, 1);
    ui.setCursor(host_canvas, null);

    self.ensureVisible(p, self.focused);
    self.state = .opening;
    self.playAnim(host_canvas, self.progress, 1.0);
    self.queueVisibleThumbs(p);
}

/// Close the overview, zooming back into `target_slide` (committing it if `commit == true`).
pub fn close(self: *Overview, p: *Presentation, target_slide: usize, commit: bool, target_hero_box: SlideBox) void {
    const host = self.host orelse {
        self.stop();
        return;
    };
    self.cancelAnim();
    self.hero_slide = target_slide;
    self.focused = target_slide;
    self.hero_box = target_hero_box;
    if (commit) p.goTo(target_slide, false);
    self.ensureVisible(p, target_slide);
    self.state = .closing;
    self.playAnim(host, self.progress, 0.0);
}

pub fn handleKey(self: *Overview, p: *Presentation, keyval: c.guint) bool {
    if (!self.isOpen()) return false;
    const g = self.layoutFor(p);
    switch (keyval) {
        c.GDK_KEY_Tab, c.GDK_KEY_ISO_Left_Tab, c.GDK_KEY_Escape, c.GDK_KEY_q => p.closeOverview(p.current_slide, false),
        c.GDK_KEY_Return, c.GDK_KEY_KP_Enter, c.GDK_KEY_space => p.closeOverview(self.focused, true),
        c.GDK_KEY_Left, c.GDK_KEY_h => self.setFocused(p, self.focused -| 1),
        c.GDK_KEY_Right, c.GDK_KEY_l => self.setFocused(p, self.focused + 1),
        c.GDK_KEY_Up, c.GDK_KEY_k => self.setFocused(p, self.focused -| g.cols),
        c.GDK_KEY_Down, c.GDK_KEY_j => self.setFocused(p, self.focused + g.cols),
        c.GDK_KEY_Home, c.GDK_KEY_g => self.setFocused(p, 0),
        c.GDK_KEY_End, c.GDK_KEY_G => self.setFocused(p, p.page_count - 1),
        c.GDK_KEY_Page_Up, c.GDK_KEY_u => self.setFocused(p, self.focused -| g.cols * 2),
        c.GDK_KEY_Page_Down, c.GDK_KEY_d => self.setFocused(p, self.focused + g.cols * 2),
        else => return false,
    }
    return true;
}

/// Past the last slide means the last
fn setFocused(self: *Overview, p: *Presentation, idx: usize) void {
    self.focused = @min(idx, p.page_count - 1);
    self.hovered = null;
    self.ensureVisible(p, self.focused);
    self.queueVisibleThumbs(p);
    self.queueDraw();
}

pub fn queueDraw(self: *Overview) void {
    if (self.host) |h| Canvas.queueDraw(h);
}

pub fn queueVisibleThumbs(self: *Overview, p: *Presentation) void {
    if (!self.isOpen()) return;
    const host = self.host orelse return;
    const vp = Canvas.getViewport(host);
    if (vp.w <= 1 or vp.h <= 1) return;

    const g = self.layoutFor(p);
    const vis = g.visibleRange(self.scroll_y, @floatFromInt(vp.h), p.page_count);
    var q = p.renderer.queue(.thumb, &p.cache, self.focused, 10);
    defer q.end();
    for (vis.start..vis.end) |idx| {
        const eff = p.effectiveScale(idx, g.card_w, g.slide_h, self.surface_scale);
        q.page(idx, p.cacheKey(idx, eff), eff, null);
    }
}

fn aspectOf(p: *const Presentation) f32 {
    const sz = p.pageSizeRotated(p.current_slide);
    return sz.w / @max(1.0, sz.h);
}

fn layoutFor(self: *const Overview, p: *const Presentation) GridLayout {
    const host = self.host orelse return computeLayout(1280, 720, p.page_count, aspectOf(p));
    const vp = Canvas.getViewport(host);
    const w: f32 = @floatFromInt(@max(vp.w, 120));
    const h: f32 = @floatFromInt(@max(vp.h, 120));
    return computeLayout(w, h, p.page_count, aspectOf(p));
}

fn ensureVisible(self: *Overview, p: *const Presentation, idx: usize) void {
    const host = self.host orelse return;
    const vp = Canvas.getViewport(host);
    if (vp.h <= 1) return;
    const vp_h: f32 = @floatFromInt(vp.h);
    const g = self.layoutFor(p);
    self.scroll_y = std.math.clamp(self.scroll_y, 0.0, g.max_scroll);
    if (g.max_scroll <= 0.5) {
        self.scroll_y = 0.0;
        return;
    }
    const cell = g.cellRect(idx, 0.0);
    if (cell.y - PAD < self.scroll_y) {
        self.scroll_y = @max(0.0, cell.y - PAD);
    } else if (cell.y + cell.h + PAD > self.scroll_y + vp_h) {
        self.scroll_y = std.math.clamp(cell.y + cell.h + PAD - vp_h, 0.0, g.max_scroll);
    }
}

fn cancelAnim(self: *Overview) void {
    ui.stopAnimation(&self.animation, self);
}

fn playAnim(self: *Overview, widget: *c.GtkWidget, from: f64, to: f64) void {
    ui.playAnimation(&self.animation, widget, from, to, ANIM_MS, c.ADW_EASE_OUT_CUBIC, &onAnimValue, &onAnimDone, self);
}

fn onAnimValue(value: f64, userdata: ?*anyopaque) callconv(.c) void {
    const self = cast(*Overview, userdata orelse return);
    self.progress = std.math.clamp(value, 0.0, 1.0);
    self.queueDraw();
}

fn onAnimDone(_: *c.AdwAnimation, userdata: ?*anyopaque) callconv(.c) void {
    const self = cast(*Overview, userdata orelse return);
    self.cancelAnim();
    switch (self.state) {
        .opening => {
            self.state = .open;
            self.progress = 1.0;
            self.queueDraw();
        },
        .closing => {
            self.stop();
        },
        else => {},
    }
}

fn onResize(userdata: ?*anyopaque, _: c_int, _: c_int) void {
    const p = cast(*Presentation, userdata orelse return);
    if (p.closing or !p.overview.isOpen()) return;
    p.overview.ensureVisible(p, p.overview.focused);
    p.overview.queueVisibleThumbs(p);
    p.overview.queueDraw();
}

fn onScaleChanged(userdata: ?*anyopaque, scale: f64) void {
    const p = cast(*Presentation, userdata orelse return);
    if (p.closing) return;
    if (@abs(p.overview.surface_scale - scale) < 1e-4) return;
    p.overview.surface_scale = scale;
    if (p.overview.isOpen()) p.overview.queueVisibleThumbs(p);
}

fn onMotion(_: *c.GtkEventControllerMotion, x: f64, y: f64, userdata: ?*anyopaque) callconv(.c) void {
    const p = cast(*Presentation, userdata orelse return);
    if (p.closing or !p.overview.isOpen()) return;
    const ov = &p.overview;
    if (!ov.has_mouse_pos) {
        ov.last_mouse_x = x;
        ov.last_mouse_y = y;
        ov.has_mouse_pos = true;
        return;
    }
    if (@abs(x - ov.last_mouse_x) < 0.5 and @abs(y - ov.last_mouse_y) < 0.5) return;
    ov.last_mouse_x = x;
    ov.last_mouse_y = y;

    const g = ov.layoutFor(p);
    const hit = g.hitTest(@floatCast(x), @floatCast(y), ov.scroll_y, p.page_count);
    if (hit != ov.hovered) {
        ov.hovered = hit;
        if (hit) |h| ov.focused = h;
        if (ov.host) |host| ui.setCursor(host, if (hit != null) "pointer" else null);
        ov.queueDraw();
    }
}

fn onLeave(_: *c.GtkEventControllerMotion, userdata: ?*anyopaque) callconv(.c) void {
    const p = cast(*Presentation, userdata orelse return);
    if (p.closing or !p.overview.isOpen()) return;
    p.overview.has_mouse_pos = false;
    if (p.overview.hovered != null) {
        p.overview.hovered = null;
        if (p.overview.host) |host| ui.setCursor(host, null);
        p.overview.queueDraw();
    }
}

fn onClick(_: *c.GtkGestureClick, _: c_int, x: f64, y: f64, userdata: ?*anyopaque) callconv(.c) void {
    const p = cast(*Presentation, userdata orelse return);
    if (p.closing or !p.overview.isOpen()) return;
    const g = p.overview.layoutFor(p);
    if (g.hitTest(@floatCast(x), @floatCast(y), p.overview.scroll_y, p.page_count)) |idx| {
        p.closeOverview(idx, true);
    } else {
        // Clicking empty backdrop cancels overview
        p.closeOverview(p.current_slide, false);
    }
}

fn onScroll(_: *c.GtkEventControllerScroll, _: f64, dy: f64, userdata: ?*anyopaque) callconv(.c) c.gboolean {
    const p = cast(*Presentation, userdata orelse return 0);
    if (p.closing or !p.overview.isOpen()) return 0;
    const g = p.overview.layoutFor(p);
    if (g.max_scroll <= 0.5) return 1;
    const step_px: f32 = @floatCast(dy * 56.0);
    const next = std.math.clamp(p.overview.scroll_y + step_px, 0.0, g.max_scroll);
    if (@abs(next - p.overview.scroll_y) > 0.1) {
        p.overview.scroll_y = next;
        p.overview.queueVisibleThumbs(p);
        p.overview.queueDraw();
    }
    return 1;
}

fn onSnapshot(userdata: ?*anyopaque, snap: draw.Snapshot, width: c_int, height: c_int) void {
    const p = cast(*Presentation, userdata orelse return);
    const self = &p.overview;
    if (p.closing or !self.isOpen()) return;

    const w: f32 = @floatFromInt(width);
    const h: f32 = @floatFromInt(height);
    const t: f32 = @floatCast(std.math.clamp(self.progress, 0.0, 1.0));
    const g = computeLayout(w, h, p.page_count, aspectOf(p));
    self.scroll_y = std.math.clamp(self.scroll_y, 0.0, g.max_scroll);

    // Dimmed dark backdrop fading in/out smoothly
    draw.rect(snap, 0, 0, w, h, .{ 0.07, 0.07, 0.09, 0.94 * t });

    const vis = g.visibleRange(self.scroll_y, h, p.page_count);

    // Draw all non-hero tiles with gentle scale-and-fade entrance
    if (t > 0.01) {
        const grid_scale: f32 = 0.94 + 0.06 * t;
        c.gtk_snapshot_save(snap);
        c.gtk_snapshot_translate(snap, &.{ .x = w * 0.5, .y = h * 0.5 });
        c.gtk_snapshot_scale(snap, grid_scale, grid_scale);
        c.gtk_snapshot_translate(snap, &.{ .x = -w * 0.5, .y = -h * 0.5 });
        c.gtk_snapshot_push_opacity(snap, t);

        for (vis.start..vis.end) |idx| {
            if (idx == self.hero_slide and t < 0.999) continue;
            const box = drawTile(snap, p, self, g, idx, g.slideRect(idx, self.scroll_y));
            drawTileChrome(snap, p, self, idx, box, 1.0);
        }

        c.gtk_snapshot_pop(snap);
        c.gtk_snapshot_restore(snap);
    }

    // Draw the hero slide interpolating seamlessly between fullscreen `hero_box` and its grid tile
    if (t < 0.999 and self.hero_slide < p.page_count) {
        const dst = g.slideRect(self.hero_slide, self.scroll_y);
        const src = self.hero_box;
        const box = drawTile(snap, p, self, g, self.hero_slide, .{
            .x = src.x + (dst.x - src.x) * t,
            .y = src.y + (dst.y - src.y) * t,
            .w = src.w + (dst.w - src.w) * t,
            .h = src.h + (dst.h - src.h) * t,
        });
        if (t > 0.25) drawTileChrome(snap, p, self, self.hero_slide, box, t);
    }
}

/// Draw the grid's rendering of slide `idx` fitted in `slot`, returning where it went.
fn drawTile(snap: draw.Snapshot, p: *Presentation, self: *const Overview, g: GridLayout, idx: usize, slot: SlideBox) SlideBox {
    return p.drawSlide(snap, idx, slot, p.effectiveScale(idx, g.card_w, g.slide_h, self.surface_scale), true);
}

fn drawTileChrome(
    snap: draw.Snapshot,
    p: *const Presentation,
    self: *Overview,
    idx: usize,
    box: SlideBox,
    alpha: f32,
) void {
    const is_focused = idx == self.focused;
    const is_current = idx == p.current_slide;
    const is_hovered = self.hovered == idx;

    if (is_focused) {
        draw.border(snap, box.x - 3, box.y - 3, box.w + 6, box.h + 6, 3.0, draw.withAlpha(ui.accentColor(), alpha));
    } else if (is_current) {
        draw.border(snap, box.x - 2, box.y - 2, box.w + 4, box.h + 4, 2.0, .{ 1.0, 1.0, 1.0, 0.75 * alpha });
    } else if (is_hovered) {
        draw.border(snap, box.x - 2, box.y - 2, box.w + 4, box.h + 4, 2.0, .{ 1.0, 1.0, 1.0, 0.45 * alpha });
    }

    // Slide number caption below the tile
    const labels = if (self.labels) |*l| l else return;
    const label = labels.get(null, idx) orelse return;
    const text_alpha: f32 = (if (is_focused or is_current) @as(f32, 0.96) else @as(f32, 0.65)) * alpha;
    draw.layout(snap, label.layout, box.x + (box.w - label.w) * 0.5, box.y + box.h + 4.0, .{ 1.0, 1.0, 1.0, text_alpha });
}

test "computeLayout fits small decks without scrolling and scrolls large decks cleanly" {
    // 12 widescreen slides on 1920x1080 should fit completely with zero scroll
    const g12 = computeLayout(1920, 1080, 12, 16.0 / 9.0);
    try std.testing.expectEqual(@as(f32, 0.0), g12.max_scroll);
    try std.testing.expect(g12.cols >= 3 and g12.cols <= 4);
    try std.testing.expect(g12.card_w > 350.0);

    // Hit-test lands accurately on slide 5 (row 1, col 1 in 4x3)
    const c5 = g12.cellRect(5, 0.0);
    try std.testing.expectEqual(@as(?usize, 5), g12.hitTest(c5.x + c5.w * 0.5, c5.y + c5.h * 0.5, 0.0, 12));
    // Margin outside grid returns null
    try std.testing.expectEqual(@as(?usize, null), g12.hitTest(2.0, 2.0, 0.0, 12));

    // 120 slides on 1280x720 overflows cleanly into vertical scrolling
    const g120 = computeLayout(1280, 720, 120, 16.0 / 9.0);
    try std.testing.expect(g120.max_scroll > 0.0);
    try std.testing.expect(g120.cols >= 4);
    const vis = g120.visibleRange(0.0, 720.0, 120);
    try std.testing.expectEqual(@as(usize, 0), vis.start);
    try std.testing.expect(vis.end > 0 and vis.end < 120);
}
