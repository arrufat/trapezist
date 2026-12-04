//! Text selected by dragging across a page, in page points.
const TextSelection = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;

const Document = @import("Document.zig");
const SelectionRect = Document.SelectionRect;
const PointPt = @import("layout.zig").PointPt;

page: ?usize = null,
/// Where the drag began, and where it is now
from: PointPt = .{ .x = 0.0, .y = 0.0 },
to: PointPt = .{ .x = 0.0, .y = 0.0 },
/// The selected text's highlight rectangles, owned
rects: []SelectionRect = &.{},
/// The pointer has moved far enough to select
dragging: bool = false,
/// What a click selects once released: words on a double click, lines on a triple
snap: Document.SnapMode = .chars,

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

/// A drag begins at `pt` on `page`
pub fn begin(self: *TextSelection, page: usize, pt: PointPt) void {
    self.page = page;
    self.from = pt;
    self.to = pt;
}

/// The drag has reached `pt`: select the text in between
pub fn extend(self: *TextSelection, allocator: Allocator, doc: *Document, pt: PointPt) void {
    const page = self.page orelse return;
    self.dragging = true;
    self.to = pt;
    const rects = doc.highlightSelection(allocator, page, self.from.x, self.from.y, pt.x, pt.y) catch return;
    allocator.free(self.rects);
    self.rects = rects;
}

/// Select the word or line (`mode`) around `pt` on `page`
pub fn selectAround(self: *TextSelection, allocator: Allocator, doc: *Document, page: usize, pt: PointPt, mode: Document.SnapMode) void {
    var from = pt;
    var to = pt;
    doc.snapSelection(page, &from, &to, mode);
    const rects = doc.highlightSelection(allocator, page, from.x, from.y, to.x, to.y) catch return;
    allocator.free(self.rects);
    self.* = .{ .page = page, .from = from, .to = to, .rects = rects };
}

/// The selected text, owned by the caller; null when nothing is selected
pub fn text(self: TextSelection, allocator: Allocator, doc: *Document) ?[:0]u8 {
    const page = self.page orelse return null;
    if (self.isEmpty()) return null;
    return doc.copySelection(allocator, page, self.from.x, self.from.y, self.to.x, self.to.y) catch null;
}
