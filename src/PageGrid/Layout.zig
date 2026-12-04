//! Where Organize Pages puts each page: thumbnails in a grid of square cells, as many
//! columns as fit, each page fit into its cell with its label under it. Sizes are in
//! CSS px, the content's origin at its top left.

const std = @import("std");
const Allocator = std.mem.Allocator;
const layout = @import("../layout.zig");
const PageSizePt = layout.PageSizePt;
const PageRect = layout.PageRect;
const PageRange = layout.PageRange;
const Layout = @This();

/// Around the grid
pub const PADDING: f64 = 24.0;
/// Between cells, either way
pub const GAP: f64 = 24.0;
/// Under each cell, for the page label
pub const LABEL_HEIGHT: f64 = 24.0;

pub const MIN_CELL: f64 = 96.0;
pub const MAX_CELL: f64 = 480.0;
pub const DEFAULT_CELL: f64 = 180.0;

/// Where a dragged page would go: before page `index` (the page count: at the end),
/// marked by a vertical bar at `x` from `y` down `height`
pub const Insertion = struct {
    index: usize,
    x: f64,
    y: f64,
    height: f64,
};

allocator: Allocator,
sizes: []PageSizePt = &.{},
/// Each page's thumbnail
rects: []PageRect = &.{},
/// A cell's side, which a page's longer side is shown at
cell: f64 = DEFAULT_CELL,
viewport_width: f64 = 800.0,
columns: usize = 1,
/// The left edge of the first column, the grid centred
left: f64 = PADDING,
total_width: f64 = 0.0,
total_height: f64 = 0.0,

pub fn init(allocator: Allocator) Layout {
    return .{ .allocator = allocator };
}

pub fn deinit(self: *Layout) void {
    self.clear();
}

pub fn clear(self: *Layout) void {
    self.allocator.free(self.sizes);
    self.allocator.free(self.rects);
    self.sizes = &.{};
    self.rects = &.{};
    self.total_width = 0.0;
    self.total_height = 0.0;
}

pub fn pageCount(self: *const Layout) usize {
    return self.rects.len;
}

pub fn setPages(self: *Layout, sizes: []const PageSizePt) Allocator.Error!void {
    const new_sizes = try self.allocator.dupe(PageSizePt, sizes);
    errdefer self.allocator.free(new_sizes);
    const new_rects = try self.allocator.alloc(PageRect, sizes.len);
    self.clear();
    self.sizes = new_sizes;
    self.rects = new_rects;
    self.recompute();
}

pub fn setViewportWidth(self: *Layout, width: f64) void {
    self.viewport_width = width;
    self.recompute();
}

pub fn setCell(self: *Layout, cell: f64) void {
    self.cell = std.math.clamp(cell, MIN_CELL, MAX_CELL);
    self.recompute();
}

fn rowHeight(self: *const Layout) f64 {
    return self.cell + LABEL_HEIGHT;
}

/// From the top of one row to the next
fn rowPitch(self: *const Layout) f64 {
    return self.rowHeight() + GAP;
}

pub fn recompute(self: *Layout) void {
    const room = self.viewport_width - 2.0 * PADDING + GAP;
    const fit: usize = @intFromFloat(@max(1.0, @floor(room / (self.cell + GAP))));
    self.columns = @max(1, @min(fit, self.rects.len));
    const grid_w = @as(f64, @floatFromInt(self.columns)) * (self.cell + GAP) - GAP;
    self.left = @max(PADDING, (self.viewport_width - grid_w) / 2.0);
    self.total_width = @max(self.viewport_width, grid_w + 2.0 * PADDING);
    const rows = (self.rects.len + self.columns - 1) / self.columns;
    self.total_height = if (rows == 0) 0.0 else 2.0 * PADDING + @as(f64, @floatFromInt(rows)) * self.rowPitch() - GAP;

    for (self.rects, self.sizes, 0..) |*r, s, i| {
        const cell = self.cellRect(i);
        const scale = self.pageScale(i);
        const w = @as(f64, s.width) * scale;
        const h = @as(f64, s.height) * scale;
        // Centred across, sat on the label below
        r.* = .{ .x = cell.x + (self.cell - w) / 2.0, .y = cell.y + self.cell - h, .width = w, .height = h };
    }
}

/// Page `i`'s cell, without its label
pub fn cellRect(self: *const Layout, i: usize) PageRect {
    const row: f64 = @floatFromInt(i / self.columns);
    const col: f64 = @floatFromInt(i % self.columns);
    return .{
        .x = self.left + col * (self.cell + GAP),
        .y = PADDING + row * self.rowPitch(),
        .width = self.cell,
        .height = self.cell,
    };
}

/// CSS px per point for page `i`'s thumbnail
pub fn pageScale(self: *const Layout, i: usize) f64 {
    const s = self.sizes[i];
    return self.cell / @max(1.0, @max(@as(f64, s.width), @as(f64, s.height)));
}

/// The pages whose cells show between `scroll_y` and `scroll_y + height`, and
/// `prefetch_rows` rows either side
pub fn visibleRange(self: *const Layout, scroll_y: f64, height: f64, prefetch_rows: usize) PageRange {
    const n = self.rects.len;
    if (n == 0) return .{ .start = 0, .end = 0 };
    const first = self.rowAt(scroll_y) -| prefetch_rows;
    const last = self.rowAt(scroll_y + height) + prefetch_rows;
    return .{ .start = @min(n, first * self.columns), .end = @min(n, (last + 1) * self.columns) };
}

fn rowAt(self: *const Layout, y: f64) usize {
    return @intFromFloat(@max(0.0, @floor((y - PADDING) / self.rowPitch())));
}

/// The page whose cell or label is at (x, y)
pub fn hitTest(self: *const Layout, x: f64, y: f64) ?usize {
    if (self.rects.len == 0 or x < self.left or y < PADDING) return null;
    const col: usize = @intFromFloat(@floor((x - self.left) / (self.cell + GAP)));
    const row = self.rowAt(y);
    if (col >= self.columns) return null;
    const i = row * self.columns + col;
    if (i >= self.rects.len) return null;
    const cell = self.cellRect(i);
    if (x > cell.x + cell.width or y > cell.y + self.rowHeight()) return null;
    return i;
}

/// The pages whose thumbnails a rectangle between (x0, y0) and (x1, y1), corners either
/// way round, touches, in order, into `out`; returns how many
pub fn pagesTouching(self: *const Layout, x0: f64, y0: f64, x1: f64, y1: f64, out: []usize) usize {
    const left = @min(x0, x1);
    const right = @max(x0, x1);
    const top = @min(y0, y1);
    const bottom = @max(y0, y1);
    const range = self.visibleRange(top, bottom - top, 0);
    var n: usize = 0;
    for (range.start..range.end) |i| {
        const r = self.rects[i];
        if (r.x > right or r.x + r.width < left or r.y > bottom or r.y + r.height < top) continue;
        if (n == out.len) break;
        out[n] = i;
        n += 1;
    }
    return n;
}

/// Where pages dropped at (x, y) would go: between the two cells nearest across, in
/// the row there
pub fn insertionAt(self: *const Layout, x: f64, y: f64) Insertion {
    const n = self.rects.len;
    if (n == 0) return .{ .index = 0, .x = PADDING, .y = PADDING, .height = self.rowHeight() };
    const rows = (n + self.columns - 1) / self.columns;
    const row = @min(self.rowAt(y), rows - 1);
    const in_row = @min(self.columns, n - row * self.columns);
    const slot_f = @round((x - self.left + GAP / 2.0) / (self.cell + GAP));
    const slot: usize = @intFromFloat(std.math.clamp(slot_f, 0.0, @as(f64, @floatFromInt(in_row))));
    const top = PADDING + @as(f64, @floatFromInt(row)) * self.rowPitch();
    return .{
        .index = row * self.columns + slot,
        .x = self.left + @as(f64, @floatFromInt(slot)) * (self.cell + GAP) - GAP / 2.0,
        .y = top,
        .height = self.rowHeight(),
    };
}

/// Scroll position that brings page `i`'s row into a view `height` tall from
/// `scroll_y`, moving as little as it can
pub fn scrollToShow(self: *const Layout, i: usize, scroll_y: f64, height: f64) f64 {
    const cell = self.cellRect(i);
    const top = cell.y - GAP / 2.0;
    const bottom = cell.y + self.rowHeight() + GAP / 2.0;
    if (top < scroll_y) return top;
    if (bottom > scroll_y + height) return bottom - height;
    return scroll_y;
}

const letter: PageSizePt = .{ .width = 612, .height = 792 };
const landscape: PageSizePt = .{ .width = 792, .height = 612 };

fn testGrid(pages: []const PageSizePt, viewport_width: f64) !Layout {
    var g = Layout.init(std.testing.allocator);
    errdefer g.deinit();
    g.setCell(100.0);
    g.setViewportWidth(viewport_width);
    try g.setPages(pages);
    return g;
}

test "as many columns fit as the width allows, centred, and the grid is as tall as its rows" {
    // 2 padding + 3 cells + 2 gaps = 48 + 300 + 48
    var g = try testGrid(&.{ letter, letter, letter, letter, letter }, 396.0);
    defer g.deinit();
    try std.testing.expectEqual(@as(usize, 3), g.columns);
    try std.testing.expectEqual(PADDING, g.left);
    try std.testing.expectEqual(2.0 * PADDING + 2.0 * (100.0 + LABEL_HEIGHT) + GAP, g.total_height);

    g.setViewportWidth(500.0);
    try std.testing.expectEqual(@as(usize, 3), g.columns);
    try std.testing.expectEqual(PADDING + 52.0, g.left);

    // Never fewer than one column, nor more than there are pages
    g.setViewportWidth(50.0);
    try std.testing.expectEqual(@as(usize, 1), g.columns);
    g.setViewportWidth(5000.0);
    try std.testing.expectEqual(@as(usize, 5), g.columns);
}

test "a page fits its cell by its longer side, centred across and sat on the label" {
    var g = try testGrid(&.{ letter, landscape }, 396.0);
    defer g.deinit();
    const tall = g.rects[0];
    try std.testing.expectApproxEqAbs(@as(f64, 100.0), tall.height, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 100.0 * 612.0 / 792.0), tall.width, 1e-9);
    try std.testing.expectApproxEqAbs(g.left + (100.0 - tall.width) / 2.0, tall.x, 1e-9);
    const wide = g.rects[1];
    try std.testing.expectApproxEqAbs(@as(f64, 100.0), wide.width, 1e-9);
    try std.testing.expectApproxEqAbs(PADDING + 100.0, wide.y + wide.height, 1e-9);
}

test "hit testing finds the cell or label under a point, and nothing in the gaps" {
    var g = try testGrid(&.{ letter, letter, letter, letter }, 396.0);
    defer g.deinit();
    try std.testing.expectEqual(@as(?usize, 0), g.hitTest(PADDING + 1.0, PADDING + 1.0));
    // The label belongs to its page
    try std.testing.expectEqual(@as(?usize, 1), g.hitTest(PADDING + 130.0, PADDING + 110.0));
    try std.testing.expectEqual(@as(?usize, 3), g.hitTest(PADDING + 10.0, PADDING + 150.0));
    try std.testing.expectEqual(@as(?usize, null), g.hitTest(PADDING + 110.0, PADDING + 10.0));
    try std.testing.expectEqual(@as(?usize, null), g.hitTest(PADDING + 130.0, PADDING + 150.0));
    try std.testing.expectEqual(@as(?usize, null), g.hitTest(10.0, 10.0));
}

test "visible pages are whole rows, with prefetch rows either side" {
    const pages: [12]PageSizePt = @splat(letter);
    var g = try testGrid(&pages, 396.0);
    defer g.deinit();
    const pitch = 100.0 + LABEL_HEIGHT + GAP;
    const vis = g.visibleRange(PADDING + pitch + 10.0, 50.0, 0);
    try std.testing.expectEqual(@as(usize, 3), vis.start);
    try std.testing.expectEqual(@as(usize, 6), vis.end);
    const more = g.visibleRange(PADDING + pitch + 10.0, 50.0, 1);
    try std.testing.expectEqual(@as(usize, 0), more.start);
    try std.testing.expectEqual(@as(usize, 9), more.end);
}

test "a drop goes between the nearest cells of its row, and after the last page at most" {
    var g = try testGrid(&.{ letter, letter, letter, letter }, 396.0);
    defer g.deinit();
    const y = PADDING + 50.0;
    try std.testing.expectEqual(@as(usize, 0), g.insertionAt(PADDING + 20.0, y).index);
    try std.testing.expectEqual(@as(usize, 1), g.insertionAt(PADDING + 80.0, y).index);
    const end_of_row = g.insertionAt(PADDING + 330.0, y);
    try std.testing.expectEqual(@as(usize, 3), end_of_row.index);
    try std.testing.expectApproxEqAbs(PADDING + 3.0 * 124.0 - GAP / 2.0, end_of_row.x, 1e-9);
    // The last row holds one page: past it is the end
    const second = PADDING + 100.0 + LABEL_HEIGHT + GAP + 50.0;
    try std.testing.expectEqual(@as(usize, 4), g.insertionAt(PADDING + 300.0, second).index);
    try std.testing.expectEqual(@as(usize, 4), g.insertionAt(PADDING + 300.0, 10000.0).index);
}

test "scrolling to show a page moves only as far as needed" {
    const pages: [12]PageSizePt = @splat(letter);
    var g = try testGrid(&pages, 396.0);
    defer g.deinit();
    try std.testing.expectEqual(@as(f64, 0.0), g.scrollToShow(0, 0.0, 300.0));
    const shown = g.scrollToShow(9, 0.0, 300.0);
    const cell = g.cellRect(9);
    try std.testing.expectApproxEqAbs(cell.y + 100.0 + LABEL_HEIGHT + GAP / 2.0 - 300.0, shown, 1e-9);
    try std.testing.expectApproxEqAbs(g.cellRect(0).y - GAP / 2.0, g.scrollToShow(0, 200.0, 300.0), 1e-9);
}

test "a band selects the pages whose thumbnails it touches, drawn either way" {
    const pages: [6]PageSizePt = @splat(letter);
    var g = try testGrid(&pages, 396.0);
    defer g.deinit();
    var out: [6]usize = undefined;
    // From the gap above the first row to the middle of the second, across two columns
    const r0 = g.rects[0];
    const r4 = g.rects[4];
    const n = g.pagesTouching(r0.x + 5.0, PADDING / 2.0, r4.x + 5.0, r4.y + 5.0, &out);
    try std.testing.expectEqualSlices(usize, &.{ 0, 1, 3, 4 }, out[0..n]);
    // The same band drawn from the other corner
    const m = g.pagesTouching(r4.x + 5.0, r4.y + 5.0, r0.x + 5.0, PADDING / 2.0, &out);
    try std.testing.expectEqualSlices(usize, &.{ 0, 1, 3, 4 }, out[0..m]);
    // A band in the gaps alone touches nothing
    try std.testing.expectEqual(@as(usize, 0), g.pagesTouching(r0.x + r0.width + 2.0, 0.0, r0.x + r0.width + GAP - 2.0, 400.0, &out));
}
