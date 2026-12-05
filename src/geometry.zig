//! Points, rectangles and sizes on pages and in the view, shared by what lays them out
//! and draws them.

const std = @import("std");

/// Standard CSS reference DPI divided by PDF point DPI (96 / 72).
pub const PT_TO_CSS_PX: f64 = 96.0 / 72.0;
pub const PT_PER_MM: f32 = 72.0 / 25.4;

pub const PageSizePt = struct {
    width: f32,
    height: f32,
};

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

/// A vertical span of the document, in CSS px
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

/// Rectangle in unrotated PDF page points (two opposite corners).
pub const RectPt = extern struct {
    x0: f32,
    y0: f32,
    x1: f32,
    y1: f32,

    pub fn contains(self: RectPt, x_pt: f32, y_pt: f32, pad: f32) bool {
        return x_pt >= self.x0 - pad and x_pt <= self.x1 + pad and y_pt >= self.y0 - pad and y_pt <= self.y1 + pad;
    }

    /// The rectangle with corners `a` and `b`
    pub fn spanning(a: PointPt, b: PointPt) RectPt {
        return .{ .x0 = @min(a.x, b.x), .y0 = @min(a.y, b.y), .x1 = @max(a.x, b.x), .y1 = @max(a.y, b.y) };
    }

    /// Grown to take in `p`
    pub fn include(self: RectPt, p: PointPt) RectPt {
        return .{ .x0 = @min(self.x0, p.x), .y0 = @min(self.y0, p.y), .x1 = @max(self.x1, p.x), .y1 = @max(self.y1, p.y) };
    }

    pub fn offset(self: RectPt, dx: f32, dy: f32) RectPt {
        return .{ .x0 = self.x0 + dx, .y0 = self.y0 + dy, .x1 = self.x1 + dx, .y1 = self.y1 + dy };
    }

    /// Moved left or up as far as it takes to end inside a page of `size`, but not past its
    /// left or top edge: what is wider or taller than the page still overflows on the right
    /// or bottom.
    pub fn shiftedOnto(self: RectPt, size: PageSizePt) RectPt {
        const dx = @max(@min(0.0, size.width - self.x1), @min(0.0, -self.x0));
        const dy = @max(@min(0.0, size.height - self.y1), @min(0.0, -self.y0));
        return self.offset(dx, dy);
    }
};

test "RectPt.shiftedOnto moves a rectangle back onto the page" {
    const page: PageSizePt = .{ .width = 100.0, .height = 200.0 };
    // Already inside: unchanged
    const inside: RectPt = .{ .x0 = 10.0, .y0 = 10.0, .x1 = 50.0, .y1 = 50.0 };
    try std.testing.expectEqual(inside, inside.shiftedOnto(page));
    // Past the right and bottom edges: moved back in
    const out = (RectPt{ .x0 = 80.0, .y0 = 190.0, .x1 = 120.0, .y1 = 230.0 }).shiftedOnto(page);
    try std.testing.expectEqual(RectPt{ .x0 = 60.0, .y0 = 160.0, .x1 = 100.0, .y1 = 200.0 }, out);
    // Wider than the page: stops at the left edge and overflows on the right
    const wide = (RectPt{ .x0 = 30.0, .y0 = 0.0, .x1 = 180.0, .y1 = 10.0 }).shiftedOnto(page);
    try std.testing.expectEqual(RectPt{ .x0 = 0.0, .y0 = 0.0, .x1 = 150.0, .y1 = 10.0 }, wide);
}

/// Axis-aligned rectangle in view space: rotated page points relative to the page's top-left.
pub const ViewRect = struct {
    x: f32,
    y: f32,
    w: f32,
    h: f32,
};
