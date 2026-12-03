const std = @import("std");
const Allocator = std.mem.Allocator;
const layout = @import("layout.zig");
const PointPt = layout.PointPt;
const RectPt = layout.RectPt;

/// Minimum distance (pt) between consecutive recorded points of a stroke
const MIN_POINT_DIST_PT: f32 = 1.2;

/// An uncommitted freehand drawing: strokes drawn close together on one page are
/// grouped and later committed as a single Ink annotation.
pub const InkSession = struct {
    page: ?usize = null,
    /// Point count of each finished stroke; their points are laid out in order in `points`
    strokes: std.ArrayList(c_int) = .empty,
    points: std.ArrayList(PointPt) = .empty,
    /// Index in `points` where the stroke being drawn starts
    active_start: usize = 0,
    dragging: bool = false,
    /// Bounds of all points, in unrotated page points
    bbox: RectPt = .{ .x0 = 0, .y0 = 0, .x1 = 0, .y1 = 0 },

    pub fn deinit(self: *InkSession, allocator: Allocator) void {
        self.strokes.deinit(allocator);
        self.points.deinit(allocator);
    }

    pub fn clear(self: *InkSession) void {
        self.page = null;
        self.strokes.clearRetainingCapacity();
        self.points.clearRetainingCapacity();
        self.active_start = 0;
        self.dragging = false;
    }

    pub fn hasPoints(self: *const InkSession) bool {
        return self.points.items.len > 0;
    }

    pub fn hasStrokes(self: *const InkSession) bool {
        return self.strokes.items.len > 0;
    }

    /// Whether a stroke starting at `pt` on `page` belongs to this session: same page
    /// and within `proximity` points of what is already drawn.
    pub fn isNear(self: *const InkSession, page: usize, pt: PointPt, proximity: f32) bool {
        const p = self.page orelse return false;
        return p == page and self.bbox.contains(pt.x, pt.y, proximity);
    }

    /// Start a new stroke at `pt`, opening the session on `page` if it is empty.
    pub fn beginStroke(self: *InkSession, allocator: Allocator, page: usize, pt: PointPt) !void {
        if (self.page == null) {
            self.page = page;
            self.bbox = .{ .x0 = pt.x, .y0 = pt.y, .x1 = pt.x, .y1 = pt.y };
        }
        self.active_start = self.points.items.len;
        try self.appendPoint(allocator, pt);
        self.dragging = true;
    }

    /// Extend the active stroke; points closer than MIN_POINT_DIST_PT to the last one are
    /// skipped. Returns whether the point was added.
    pub fn addPoint(self: *InkSession, allocator: Allocator, pt: PointPt) !bool {
        if (!self.dragging) return false;
        if (self.points.items.len > self.active_start) {
            const last = self.points.items[self.points.items.len - 1];
            const dx = pt.x - last.x;
            const dy = pt.y - last.y;
            if (dx * dx + dy * dy < MIN_POINT_DIST_PT * MIN_POINT_DIST_PT) return false;
        }
        try self.appendPoint(allocator, pt);
        return true;
    }

    pub fn endStroke(self: *InkSession, allocator: Allocator) void {
        if (!self.dragging) return;
        self.dragging = false;
        const len = self.points.items.len - self.active_start;
        if (len > 0) self.strokes.append(allocator, @intCast(len)) catch {};
    }

    /// Remove the last finished stroke; the session is cleared once none remain.
    pub fn popStroke(self: *InkSession) void {
        const count: usize = @intCast(self.strokes.pop() orelse return);
        self.points.shrinkRetainingCapacity(self.points.items.len -| count);
        if (!self.hasStrokes()) return self.clear();
        self.active_start = self.points.items.len;
        self.bbox = boundsOf(self.points.items);
    }

    /// Finished strokes followed by the one being drawn, as point slices.
    pub fn strokeIterator(self: *const InkSession) StrokeIterator {
        return .{ .session = self };
    }

    pub const StrokeIterator = struct {
        session: *const InkSession,
        index: usize = 0,
        offset: usize = 0,

        pub fn next(it: *StrokeIterator) ?[]const PointPt {
            const s = it.session;
            const pts = s.points.items;
            if (it.index < s.strokes.items.len) {
                const n: usize = @intCast(s.strokes.items[it.index]);
                it.index += 1;
                const start = it.offset;
                it.offset = @min(pts.len, start + n);
                return pts[start..it.offset];
            }
            if (it.index == s.strokes.items.len and s.dragging and s.active_start < pts.len) {
                it.index += 1;
                return pts[s.active_start..];
            }
            return null;
        }
    };

    fn appendPoint(self: *InkSession, allocator: Allocator, pt: PointPt) !void {
        try self.points.append(allocator, pt);
        self.bbox.x0 = @min(self.bbox.x0, pt.x);
        self.bbox.y0 = @min(self.bbox.y0, pt.y);
        self.bbox.x1 = @max(self.bbox.x1, pt.x);
        self.bbox.y1 = @max(self.bbox.y1, pt.y);
    }

    fn boundsOf(pts: []const PointPt) RectPt {
        var r: RectPt = .{ .x0 = pts[0].x, .y0 = pts[0].y, .x1 = pts[0].x, .y1 = pts[0].y };
        for (pts[1..]) |p| {
            r.x0 = @min(r.x0, p.x);
            r.y0 = @min(r.y0, p.y);
            r.x1 = @max(r.x1, p.x);
            r.y1 = @max(r.y1, p.y);
        }
        return r;
    }
};

test "InkSession groups strokes, iterates them, and pops back to empty" {
    const alloc = std.testing.allocator;
    var ink: InkSession = .{};
    defer ink.deinit(alloc);

    try std.testing.expect(!ink.isNear(0, .{ .x = 10, .y = 10 }, 80));

    try ink.beginStroke(alloc, 2, .{ .x = 10, .y = 10 });
    try std.testing.expect(try ink.addPoint(alloc, .{ .x = 20, .y = 10 }));
    try std.testing.expect(!try ink.addPoint(alloc, .{ .x = 20.5, .y = 10 })); // too close
    ink.endStroke(alloc);

    try std.testing.expect(ink.isNear(2, .{ .x = 90, .y = 10 }, 80));
    try std.testing.expect(!ink.isNear(2, .{ .x = 200, .y = 10 }, 80));
    try std.testing.expect(!ink.isNear(3, .{ .x = 15, .y = 10 }, 80));

    try ink.beginStroke(alloc, 2, .{ .x = 100, .y = 50 });
    _ = try ink.addPoint(alloc, .{ .x = 110, .y = 60 });

    // One finished stroke, then the active one
    var it = ink.strokeIterator();
    try std.testing.expectEqual(@as(usize, 2), it.next().?.len);
    try std.testing.expectEqual(@as(usize, 2), it.next().?.len);
    try std.testing.expectEqual(@as(?[]const PointPt, null), it.next());

    ink.endStroke(alloc);
    try std.testing.expectEqual(@as(f32, 110), ink.bbox.x1);

    // Undoing the second stroke shrinks the bounds back to the first
    ink.popStroke();
    try std.testing.expectEqual(@as(usize, 2), ink.points.items.len);
    try std.testing.expectEqual(@as(f32, 20), ink.bbox.x1);
    ink.popStroke();
    try std.testing.expect(!ink.hasPoints());
    try std.testing.expectEqual(@as(?usize, null), ink.page);
}
