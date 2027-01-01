//! Points, rectangles and sizes on pages and in the view

const std = @import("std");

/// CSS px per PDF point
pub const PT_TO_CSS_PX: f64 = 96.0 / 72.0;
pub const PT_PER_MM: f32 = 72.0 / 25.4;

pub const PageSizePt = struct {
    width: f32,
    height: f32,
};

/// Size of a page of `size` turned clockwise by `rotation_deg`, one of 0, 90, 180 and 270
pub fn rotatedSize(size: PageSizePt, rotation_deg: i32) PageSizePt {
    return if (rotation_deg == 90 or rotation_deg == 270) .{ .width = size.height, .height = size.width } else size;
}

/// Unrotated page point at (vx, vy) of a page of `size` turned by `rotation_deg`
pub fn viewToPagePt(size: PageSizePt, rotation_deg: i32, vx: f32, vy: f32) PointPt {
    return switch (rotation_deg) {
        90 => .{ .x = vy, .y = size.height - vx },
        180 => .{ .x = size.width - vx, .y = size.height - vy },
        270 => .{ .x = size.width - vy, .y = vx },
        else => .{ .x = vx, .y = vy },
    };
}

pub const PageRect = struct {
    x: f64,
    y: f64,
    width: f64,
    height: f64,
};

pub const PageRange = struct {
    start: usize, // inclusive
    end: usize, // exclusive
};

/// Vertical span of the document, in CSS px
pub const Band = struct {
    top: f64,
    bottom: f64,
};

pub const ScrollPos = struct {
    x: f64,
    y: f64,
};

pub const PointPt = extern struct {
    x: f32,
    y: f32,
};

/// Unrotated PDF page points; two opposite corners
pub const RectPt = extern struct {
    x0: f32,
    y0: f32,
    x1: f32,
    y1: f32,

    pub fn contains(self: RectPt, x_pt: f32, y_pt: f32, pad: f32) bool {
        return x_pt >= self.x0 - pad and x_pt <= self.x1 + pad and y_pt >= self.y0 - pad and y_pt <= self.y1 + pad;
    }

    pub fn spanning(a: PointPt, b: PointPt) RectPt {
        return .{ .x0 = @min(a.x, b.x), .y0 = @min(a.y, b.y), .x1 = @max(a.x, b.x), .y1 = @max(a.y, b.y) };
    }

    pub fn include(self: RectPt, p: PointPt) RectPt {
        return .{ .x0 = @min(self.x0, p.x), .y0 = @min(self.y0, p.y), .x1 = @max(self.x1, p.x), .y1 = @max(self.y1, p.y) };
    }

    pub fn offset(self: RectPt, dx: f32, dy: f32) RectPt {
        return .{ .x0 = self.x0 + dx, .y0 = self.y0 + dy, .x1 = self.x1 + dx, .y1 = self.y1 + dy };
    }

    pub fn area(self: RectPt) f32 {
        return @max(0.0, self.x1 - self.x0) * @max(0.0, self.y1 - self.y0);
    }

    pub fn intersect(self: RectPt, other: RectPt) RectPt {
        return .{
            .x0 = @max(self.x0, other.x0),
            .y0 = @max(self.y0, other.y0),
            .x1 = @min(self.x1, other.x1),
            .y1 = @min(self.y1, other.y1),
        };
    }

    /// Shifted left or up to fit in the page, never past its left or top edge
    pub fn shiftedOnto(self: RectPt, size: PageSizePt) RectPt {
        const dx = @max(@min(0.0, size.width - self.x1), @min(0.0, -self.x0));
        const dy = @max(@min(0.0, size.height - self.y1), @min(0.0, -self.y0));
        return self.offset(dx, dy);
    }
};

test "RectPt.shiftedOnto moves a rectangle back onto the page" {
    const page: PageSizePt = .{ .width = 100.0, .height = 200.0 };
    const inside: RectPt = .{ .x0 = 10.0, .y0 = 10.0, .x1 = 50.0, .y1 = 50.0 };
    try std.testing.expectEqual(inside, inside.shiftedOnto(page));
    const out = (RectPt{ .x0 = 80.0, .y0 = 190.0, .x1 = 120.0, .y1 = 230.0 }).shiftedOnto(page);
    try std.testing.expectEqual(RectPt{ .x0 = 60.0, .y0 = 160.0, .x1 = 100.0, .y1 = 200.0 }, out);
    // Wider than the page: overflows on the right
    const wide = (RectPt{ .x0 = 30.0, .y0 = 0.0, .x1 = 180.0, .y1 = 10.0 }).shiftedOnto(page);
    try std.testing.expectEqual(RectPt{ .x0 = 0.0, .y0 = 0.0, .x1 = 150.0, .y1 = 10.0 }, wide);
}

/// Rotated page points relative to the page's top-left
pub const ViewRect = struct {
    x: f32,
    y: f32,
    w: f32,
    h: f32,
};

/// Result of snapping along one axis: offset to apply, matched line coordinate, and guide
/// extent on the perpendicular axis (all in unrotated page points)
pub const SnapAxis = struct { delta: f32, line: f32, from: f32, to: f32 };

pub const Snap = struct { x: ?SnapAxis = null, y: ?SnapAxis = null };

/// Which edges/centres of the moving rectangle participate in snapping
pub const SnapEdges = struct {
    left: bool = false,
    center_x: bool = false,
    right: bool = false,
    top: bool = false,
    center_y: bool = false,
    bottom: bool = false,

    pub const all: SnapEdges = .{
        .left = true,
        .center_x = true,
        .right = true,
        .top = true,
        .center_y = true,
        .bottom = true,
    };
};

/// Offsets that bring `moving`'s edges or centre onto those of `targets` or `page`, within
/// `tolerance` pt
pub fn snapRect(moving: RectPt, targets: []const RectPt, page: PageSizePt, tolerance: f32, edges: SnapEdges) Snap {
    if (tolerance < 0.0) return .{};

    const best_x = bestAxisSnap(
        axisLines(moving, .x),
        .{ edges.left, edges.center_x, edges.right },
        targets,
        page.width,
        tolerance,
        .x,
    );
    const best_y = bestAxisSnap(
        axisLines(moving, .y),
        .{ edges.top, edges.center_y, edges.bottom },
        targets,
        page.height,
        tolerance,
        .y,
    );

    const dx = if (best_x) |b| b.delta else 0.0;
    const dy = if (best_y) |b| b.delta else 0.0;
    const snapped: RectPt = .{
        .x0 = moving.x0 + if (edges.left) dx else 0.0,
        .y0 = moving.y0 + if (edges.top) dy else 0.0,
        .x1 = moving.x1 + if (edges.right) dx else 0.0,
        .y1 = moving.y1 + if (edges.bottom) dy else 0.0,
    };

    return .{
        .x = if (best_x) |b| finishGuide(b, snapped, targets, page, .x) else null,
        .y = if (best_y) |b| finishGuide(b, snapped, targets, page, .y) else null,
    };
}

const Axis = enum { x, y };
const BestSnap = struct { delta: f32, line: f32 };
const SNAP_LINE_EPS: f32 = 1e-3;

fn axisLines(r: RectPt, comptime axis: Axis) [3]f32 {
    return switch (axis) {
        .x => .{ r.x0, (r.x0 + r.x1) * 0.5, r.x1 },
        .y => .{ r.y0, (r.y0 + r.y1) * 0.5, r.y1 },
    };
}

fn bestAxisSnap(
    moving_lines: [3]f32,
    enabled: [3]bool,
    targets: []const RectPt,
    page_extent: f32,
    tolerance: f32,
    comptime axis: Axis,
) ?BestSnap {
    var best: ?BestSnap = null;
    var best_dist: f32 = tolerance;

    const page_lines = [3]f32{ 0.0, page_extent * 0.5, page_extent };
    for (moving_lines, enabled) |m, on| {
        if (!on) continue;
        for (page_lines) |tl| {
            const d = tl - m;
            const dist = @abs(d);
            if (dist <= best_dist and (best == null or dist < best_dist)) {
                best_dist = dist;
                best = .{ .delta = d, .line = tl };
            }
        }
        for (targets) |t| {
            for (axisLines(t, axis)) |tl| {
                const d = tl - m;
                const dist = @abs(d);
                if (dist <= best_dist and (best == null or dist < best_dist)) {
                    best_dist = dist;
                    best = .{ .delta = d, .line = tl };
                }
            }
        }
    }
    return best;
}

fn finishGuide(best: BestSnap, snapped: RectPt, targets: []const RectPt, page: PageSizePt, comptime axis: Axis) SnapAxis {
    const page_extent = if (axis == .x) page.width else page.height;
    const other_extent = if (axis == .x) page.height else page.width;
    const page_lines = [3]f32{ 0.0, page_extent * 0.5, page_extent };
    for (page_lines) |pl| {
        if (@abs(best.line - pl) <= SNAP_LINE_EPS) {
            return .{ .delta = best.delta, .line = best.line, .from = 0.0, .to = other_extent };
        }
    }
    var from = if (axis == .x) snapped.y0 else snapped.x0;
    var to = if (axis == .x) snapped.y1 else snapped.x1;
    for (targets) |t| {
        for (axisLines(t, axis)) |tl| {
            if (@abs(best.line - tl) <= SNAP_LINE_EPS) {
                const t_from = if (axis == .x) t.y0 else t.x0;
                const t_to = if (axis == .x) t.y1 else t.x1;
                from = @min(from, t_from);
                to = @max(to, t_to);
                break;
            }
        }
    }
    return .{ .delta = best.delta, .line = best.line, .from = from, .to = to };
}

test "snapRect snaps to an edge and widens shared guides" {
    const page: PageSizePt = .{ .width = 200.0, .height = 300.0 };
    const targets = [_]RectPt{
        .{ .x0 = 20.0, .y0 = 40.0, .x1 = 60.0, .y1 = 80.0 },
        .{ .x0 = 20.0, .y0 = 200.0, .x1 = 50.0, .y1 = 230.0 },
    };
    const s = snapRect(.{ .x0 = 22.5, .y0 = 120.0, .x1 = 42.5, .y1 = 140.0 }, &targets, page, 4.0, .all);
    try std.testing.expect(s.x != null);
    try std.testing.expect(s.y == null);
    try std.testing.expectApproxEqAbs(@as(f32, -2.5), s.x.?.delta, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 20.0), s.x.?.line, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 40.0), s.x.?.from, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 230.0), s.x.?.to, 1e-4);
}

test "snapRect snaps to a centre" {
    const page: PageSizePt = .{ .width = 200.0, .height = 300.0 };
    const targets = [_]RectPt{.{ .x0 = 20.0, .y0 = 40.0, .x1 = 60.0, .y1 = 80.0 }};
    // Target centre y = 60; moving centre y = 61
    const s = snapRect(.{ .x0 = 120.0, .y0 = 51.0, .x1 = 150.0, .y1 = 71.0 }, &targets, page, 4.0, .all);
    try std.testing.expect(s.x == null);
    try std.testing.expect(s.y != null);
    try std.testing.expectApproxEqAbs(@as(f32, -1.0), s.y.?.delta, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 60.0), s.y.?.line, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 20.0), s.y.?.from, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 150.0), s.y.?.to, 1e-4);
}

test "snapRect ignores targets beyond tolerance" {
    const page: PageSizePt = .{ .width = 200.0, .height = 300.0 };
    const targets = [_]RectPt{.{ .x0 = 20.0, .y0 = 40.0, .x1 = 60.0, .y1 = 80.0 }};
    const s = snapRect(.{ .x0 = 120.0, .y0 = 110.0, .x1 = 140.0, .y1 = 130.0 }, &targets, page, 4.0, .all);
    try std.testing.expect(s.x == null);
    try std.testing.expect(s.y == null);
}

test "snapRect picks the nearest target" {
    const page: PageSizePt = .{ .width = 200.0, .height = 300.0 };
    const targets = [_]RectPt{
        .{ .x0 = 10.0, .y0 = 10.0, .x1 = 50.0, .y1 = 30.0 },
        .{ .x0 = 10.0, .y0 = 10.0, .x1 = 55.0, .y1 = 30.0 },
    };
    // Left edge 53.5 snaps to 55, not 50
    const s = snapRect(.{ .x0 = 53.5, .y0 = 100.0, .x1 = 73.5, .y1 = 120.0 }, &targets, page, 5.0, .all);
    try std.testing.expect(s.x != null);
    try std.testing.expectApproxEqAbs(@as(f32, 1.5), s.x.?.delta, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 55.0), s.x.?.line, 1e-4);
}

test "snapRect snaps to the page centre spanning the full page" {
    const page: PageSizePt = .{ .width = 200.0, .height = 300.0 };
    const s = snapRect(.{ .x0 = 88.0, .y0 = 141.5, .x1 = 108.0, .y1 = 161.5 }, &.{}, page, 4.0, .all);
    try std.testing.expect(s.x != null);
    try std.testing.expect(s.y != null);
    try std.testing.expectApproxEqAbs(@as(f32, 2.0), s.x.?.delta, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 100.0), s.x.?.line, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), s.x.?.from, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 300.0), s.x.?.to, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, -1.5), s.y.?.delta, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 150.0), s.y.?.line, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), s.y.?.from, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 200.0), s.y.?.to, 1e-4);
}

test "snapRect snaps only enabled edges when resizing" {
    const page: PageSizePt = .{ .width = 200.0, .height = 300.0 };
    const targets = [_]RectPt{.{ .x0 = 20.0, .y0 = 40.0, .x1 = 60.0, .y1 = 80.0 }};
    const s = snapRect(.{ .x0 = 21.0, .y0 = 41.0, .x1 = 58.0, .y1 = 120.0 }, &targets, page, 4.0, .{ .right = true });
    try std.testing.expect(s.x != null);
    try std.testing.expect(s.y == null);
    try std.testing.expectApproxEqAbs(@as(f32, 2.0), s.x.?.delta, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 60.0), s.x.?.line, 1e-4);
}
