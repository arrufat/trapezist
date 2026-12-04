//! Text selected by dragging across a page, in page points.
const TextSelection = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;

const Document = @import("../Document.zig");
const SelectionRect = Document.SelectionRect;
const PointPt = @import("../geometry.zig").PointPt;

page: ?usize = null,
/// Where the drag began
anchor: PointPt = .{ .x = 0.0, .y = 0.0 },
/// The ends of the selected text, snapped to words or lines with `snap`
from: PointPt = .{ .x = 0.0, .y = 0.0 },
to: PointPt = .{ .x = 0.0, .y = 0.0 },
/// The selected text's highlight rectangles, owned
rects: []SelectionRect = &.{},
/// The pointer has moved far enough to select
dragging: bool = false,
/// What a click selects once released, or a drag from it extends by: words after a
/// double click, lines after a triple
snap: Document.SnapMode = .chars,
/// The text read from one end to the other, or that in the box they are corners of, as an
/// Alt+drag selects
shape: Document.SelectionShape = .flow,

pub fn isEmpty(self: TextSelection) bool {
    return self.rects.len == 0;
}

/// Whether page `page` shows the selection
pub fn isOn(self: TextSelection, page: usize) bool {
    return self.page == page and !self.isEmpty();
}

pub fn clear(self: *TextSelection, allocator: Allocator) void {
    allocator.free(self.rects);
    self.* = .{};
}

/// A drag begins at `pt` on `page`, selecting text of `shape`
pub fn begin(self: *TextSelection, page: usize, pt: PointPt, shape: Document.SelectionShape) void {
    self.page = page;
    self.shape = shape;
    self.anchor = pt;
    self.from = pt;
    self.to = pt;
}

/// The drag has reached `pt`: select the text in between, by whole words or lines after
/// a double or triple click
pub fn extend(self: *TextSelection, allocator: Allocator, doc: *Document, pt: PointPt) void {
    const page = self.page orelse return;
    self.dragging = true;
    self.select(allocator, doc, page, self.anchor, pt, self.snap);
}

/// Select the word or line (`mode`) around `pt` on `page`
pub fn selectAround(self: *TextSelection, allocator: Allocator, doc: *Document, page: usize, pt: PointPt, mode: Document.SnapMode) void {
    self.page = page;
    self.anchor = pt;
    self.shape = .flow;
    self.select(allocator, doc, page, pt, pt, mode);
}

fn select(self: *TextSelection, allocator: Allocator, doc: *Document, page: usize, a: PointPt, b: PointPt, mode: Document.SnapMode) void {
    var from = a;
    var to = b;
    if (mode != .chars and self.shape == .flow) doc.snapSelection(page, &from, &to, mode);
    const rects = doc.highlightSelection(allocator, page, from.x, from.y, to.x, to.y, self.shape) catch return;
    allocator.free(self.rects);
    self.rects = rects;
    self.from = from;
    self.to = to;
}

/// The selected text, owned by the caller; null when nothing is selected
pub fn text(self: TextSelection, allocator: Allocator, doc: *Document) ?[:0]u8 {
    const page = self.page orelse return null;
    if (self.isEmpty()) return null;
    return doc.copySelection(allocator, page, self.from.x, self.from.y, self.to.x, self.to.y, self.shape) catch null;
}
