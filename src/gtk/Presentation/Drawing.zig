//! Ephemeral per-slide freehand drawing synced in normalized slide coordinates.
//! Left-drag draws; right-click/drag erases hit strokes (or the last stroke); never modifies the PDF.
const Drawing = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const draw = @import("../draw.zig");
const SlideBox = @import("Transitions.zig").SlideBox;

pub const Color = enum(u8) {
    red,
    blue,
    green,
    amber,

    /// The swatches in style.css, .tpz-pen-*, show the same colors
    pub fn rgba(self: Color) draw.Color {
        return switch (self) {
            .red => .{ 0.90, 0.12, 0.16, 0.92 },
            .blue => .{ 0.14, 0.45, 0.94, 0.92 },
            .green => .{ 0.12, 0.68, 0.32, 0.92 },
            .amber => .{ 0.95, 0.62, 0.08, 0.92 },
        };
    }
};

pub const Stroke = struct {
    color: Color,
    /// Interleaved normalized coordinates: x0, y0, x1, y1, ...
    points: std.ArrayList(f32) = .empty,

    pub fn deinit(self: *Stroke, allocator: Allocator) void {
        self.points.deinit(allocator);
    }
};

const SlideStrokes = std.ArrayList(Stroke);

/// Minimum normalized distance between consecutive stroke points.
const MIN_STEP_SQ: f32 = 0.002 * 0.002;
/// Normalized hit-erase radius (relative to slide diagonal ≈ 1.0).
const ERASE_RADIUS: f32 = 0.018;

allocator: Allocator,
color: Color = .red,
slides: std.AutoHashMapUnmanaged(usize, SlideStrokes) = .empty,
active_slide: ?usize = null,
/// Scratch buffer for pixel coordinates during `render`.
render_buf: std.ArrayList(f32) = .empty,

pub fn init(allocator: Allocator) Drawing {
    return .{ .allocator = allocator };
}

pub fn deinit(self: *Drawing) void {
    var it = self.slides.valueIterator();
    while (it.next()) |list| {
        freeStrokes(self.allocator, list);
    }
    self.slides.deinit(self.allocator);
    self.render_buf.deinit(self.allocator);
}

fn freeStrokes(allocator: Allocator, list: *SlideStrokes) void {
    for (list.items) |*s| s.deinit(allocator);
    list.deinit(allocator);
}

/// Move strokes with their pages, old page `i` now being `map[i]`, and drop those of deleted ones
pub fn remapPages(self: *Drawing, map: []const ?usize) void {
    var moved: std.AutoHashMapUnmanaged(usize, SlideStrokes) = .empty;
    moved.ensureTotalCapacity(self.allocator, self.slides.count()) catch return;
    var it = self.slides.iterator();
    while (it.next()) |entry| {
        const slide = entry.key_ptr.*;
        if (if (slide < map.len) map[slide] else null) |to| {
            moved.putAssumeCapacity(to, entry.value_ptr.*);
        } else {
            freeStrokes(self.allocator, entry.value_ptr);
        }
    }
    self.slides.deinit(self.allocator);
    self.slides = moved;
}

pub fn hasStrokes(self: *const Drawing, slide: usize) bool {
    const list = self.slides.getPtr(slide) orelse return false;
    return list.items.len > 0;
}

pub fn beginStroke(self: *Drawing, slide: usize, nx: f32, ny: f32) void {
    const cx = std.math.clamp(nx, 0.0, 1.0);
    const cy = std.math.clamp(ny, 0.0, 1.0);
    const gop = self.slides.getOrPut(self.allocator, slide) catch return;
    if (!gop.found_existing) gop.value_ptr.* = .empty;

    var stroke: Stroke = .{ .color = self.color };
    stroke.points.appendSlice(self.allocator, &.{ cx, cy }) catch return;
    gop.value_ptr.append(self.allocator, stroke) catch {
        stroke.deinit(self.allocator);
        return;
    };
    self.active_slide = slide;
}

pub fn appendPoint(self: *Drawing, nx: f32, ny: f32) bool {
    const slide = self.active_slide orelse return false;
    const list = self.slides.getPtr(slide) orelse return false;
    if (list.items.len == 0) return false;
    const stroke = &list.items[list.items.len - 1];
    const cx = std.math.clamp(nx, 0.0, 1.0);
    const cy = std.math.clamp(ny, 0.0, 1.0);
    const len = stroke.points.items.len;
    if (len >= 2) {
        const dx = cx - stroke.points.items[len - 2];
        const dy = cy - stroke.points.items[len - 1];
        if (dx * dx + dy * dy < MIN_STEP_SQ) return false;
    }
    stroke.points.appendSlice(self.allocator, &.{ cx, cy }) catch return false;
    return true;
}

pub fn endStroke(self: *Drawing) void {
    self.active_slide = null;
}

pub fn isDrawing(self: *const Drawing) bool {
    return self.active_slide != null;
}

pub fn undo(self: *Drawing, slide: usize) bool {
    if (self.active_slide == slide) self.active_slide = null;
    const list = self.slides.getPtr(slide) orelse return false;
    var removed = list.pop() orelse return false;
    removed.deinit(self.allocator);
    return true;
}

pub fn clearSlide(self: *Drawing, slide: usize) bool {
    if (self.active_slide == slide) self.active_slide = null;
    const list = self.slides.getPtr(slide) orelse return false;
    if (list.items.len == 0) return false;
    for (list.items) |*s| s.deinit(self.allocator);
    list.clearRetainingCapacity();
    return true;
}

/// Remove every stroke on `slide` passing within `ERASE_RADIUS` of `(nx, ny)`.
/// Returns true if at least one stroke was erased.
pub fn hitErase(self: *Drawing, slide: usize, nx: f32, ny: f32) bool {
    const list = self.slides.getPtr(slide) orelse return false;
    const r_sq = ERASE_RADIUS * ERASE_RADIUS;
    var erased = false;
    var i: usize = 0;
    while (i < list.items.len) {
        if (strokeHitsPoint(list.items[i].points.items, nx, ny, r_sq)) {
            var s = list.orderedRemove(i);
            s.deinit(self.allocator);
            erased = true;
            if (self.active_slide == slide) self.active_slide = null;
        } else {
            i += 1;
        }
    }
    return erased;
}

fn strokeHitsPoint(pts: []const f32, px: f32, py: f32, r_sq: f32) bool {
    if (pts.len < 2) return false;
    if (pts.len < 4) {
        const dx = px - pts[0];
        const dy = py - pts[1];
        return dx * dx + dy * dy <= r_sq;
    }
    var i: usize = 0;
    while (i + 3 < pts.len) : (i += 2) {
        if (pointSegmentDistSq(px, py, pts[i], pts[i + 1], pts[i + 2], pts[i + 3]) <= r_sq) return true;
    }
    return false;
}

fn pointSegmentDistSq(px: f32, py: f32, ax: f32, ay: f32, bx: f32, by: f32) f32 {
    const abx = bx - ax;
    const aby = by - ay;
    const len_sq = abx * abx + aby * aby;
    const t = if (len_sq > 1e-10)
        std.math.clamp(((px - ax) * abx + (py - ay) * aby) / len_sq, 0.0, 1.0)
    else
        0.0;
    const dx = px - (ax + t * abx);
    const dy = py - (ay + t * aby);
    return dx * dx + dy * dy;
}

/// Draw all strokes on `slide` mapped into `box`.
pub fn render(self: *Drawing, snap: draw.Snapshot, slide: usize, box: SlideBox) void {
    const list = self.slides.getPtr(slide) orelse return;
    if (list.items.len == 0 or box.w <= 0 or box.h <= 0) return;
    const line_w = std.math.clamp(box.h * 0.0045, 2.0, 6.0);

    for (list.items) |stroke| {
        const pts = stroke.points.items;
        if (pts.len < 2) continue;
        self.render_buf.clearRetainingCapacity();
        self.render_buf.ensureTotalCapacity(self.allocator, pts.len) catch continue;
        var i: usize = 0;
        while (i + 1 < pts.len) : (i += 2) {
            self.render_buf.appendAssumeCapacity(box.x + pts[i] * box.w);
            self.render_buf.appendAssumeCapacity(box.y + pts[i + 1] * box.h);
        }
        draw.polyline(snap, self.render_buf.items, line_w, stroke.color.rgba());
    }
}

test "per-slide stroke lifecycle, decimation, hit-erase, undo and clear" {
    var d = Drawing.init(std.testing.allocator);
    defer d.deinit();

    // Stroke 0 on slide 2: horizontal line from (0.1, 0.5) to (0.9, 0.5)
    d.beginStroke(2, 0.1, 0.5);
    try std.testing.expect(!d.appendPoint(0.1005, 0.5)); // decimated
    try std.testing.expect(d.appendPoint(0.5, 0.5));
    try std.testing.expect(d.appendPoint(0.9, 0.5));
    d.endStroke();

    // Stroke 1 on slide 2: dot at (0.2, 0.2)
    d.color = .blue;
    d.beginStroke(2, 0.2, 0.2);
    d.endStroke();

    // Stroke on slide 5 stays isolated
    d.beginStroke(5, 0.5, 0.5);
    d.endStroke();

    try std.testing.expectEqual(@as(usize, 2), d.slides.get(2).?.items.len);
    try std.testing.expectEqual(@as(usize, 1), d.slides.get(5).?.items.len);

    // Hit-erase middle of horizontal line removes only stroke 0
    try std.testing.expect(d.hitErase(2, 0.5, 0.505));
    try std.testing.expectEqual(@as(usize, 1), d.slides.get(2).?.items.len);
    try std.testing.expect(!d.hitErase(2, 0.8, 0.8));

    // Undo removes remaining stroke on slide 2
    try std.testing.expect(d.undo(2));
    try std.testing.expect(!d.hasStrokes(2));
    try std.testing.expect(!d.undo(2));

    // Slide 5 still intact until cleared
    try std.testing.expect(d.clearSlide(5));
    try std.testing.expect(!d.hasStrokes(5));
}

test "remapPages keeps strokes with their pages and drops those of deleted ones" {
    var d = Drawing.init(std.testing.allocator);
    defer d.deinit();
    for (0..3) |slide| d.beginStroke(slide, 0.1 * @as(f32, @floatFromInt(slide)), 0.5);
    d.endStroke();

    d.remapPages(&.{ 1, null, 0 });
    try std.testing.expectEqual(@as(f32, 0.0), d.slides.get(1).?.items[0].points.items[0]);
    try std.testing.expectEqual(@as(f32, 0.2), d.slides.get(0).?.items[0].points.items[0]);
    try std.testing.expect(!d.hasStrokes(2));
}
