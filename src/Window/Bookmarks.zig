//! Editing the bookmarks: added from the page's menu or the outline's, then renamed,
//! moved, indented and deleted from the outline's, each change one undo step.
const Bookmarks = @This();

const std = @import("std");
const c = @import("c");

const Document = @import("../Document.zig");
const Sidebar = @import("../Sidebar.zig");
const Window = @import("../Window.zig");
const bookmarks = @import("../bookmarks.zig");
const dialogs = @import("../dialogs.zig");
const menus = @import("../menus.zig");
const ui = @import("../ui.zig");
const cast = ui.cast;

/// The bookmark the outline's menu was opened on, or that a key asked to change
context: usize = 0,
/// Where a bookmark goes, waiting on its name
adding: ?struct { page: usize, y_pt: f32 } = null,

fn window(self: *Bookmarks) *Window {
    return @alignCast(@fieldParentPtr("bookmarks", self));
}

/// Listen to the sidebar's outline
pub fn connect(self: *Bookmarks) void {
    const sidebar = self.window().sidebar;
    sidebar.on_outline_context = &onContext;
    sidebar.on_outline_key = &onKey;
}

/// The document's outline, when it is a PDF's, which can be edited
fn outline(self: *Bookmarks) ?[]const Document.OutlineItem {
    const doc = self.window().doc orelse return null;
    if (!doc.isPdf()) return null;
    return doc.getOutline();
}

/// Ask a bookmark's name, for one going to `page` at `y_pt`
pub fn add(self: *Bookmarks, page: usize, y_pt: f32) void {
    const w = self.window();
    if (self.outline() == null) return;
    self.adding = .{ .page = page, .y_pt = y_pt };
    var page_buf: [24]u8 = undefined;
    var name_buf: [48]u8 = undefined;
    const name = std.fmt.bufPrintSentinel(&name_buf, "Page {s}", .{ui.pageLabel(w.doc, page, &page_buf)}, 0) catch "Bookmark";
    dialogs.promptText(cast(*c.GtkWidget, w.window), "Add Bookmark", "_Add", name.ptr, Bookmarks, self, onAddNamed);
}

/// Ask a bookmark's name, for one going to the top of the view: the line there on the
/// page read, or that page's top when the line is on the one before
pub fn addAtView(self: *Bookmarks) void {
    const w = self.window();
    const page = w.currentPage();
    const hit = w.hitTestViewport(w.layout.viewport_width / 2.0, 1.0);
    const y_pt: f32 = if (hit) |h| (if (h.page_index == page) @floatCast(h.y_pt) else 0) else 0;
    self.add(page, @max(0, y_pt));
}

fn onAddNamed(self: *Bookmarks, title: [:0]const u8) void {
    const at = self.adding orelse return;
    self.adding = null;
    const items = self.outline() orelse return;
    const w = self.window();
    const new = bookmarks.insert(w.allocator, items, .{ .title = title, .page = at.page, .y_pt = at.y_pt, .depth = 0 }) catch return;
    defer w.allocator.free(new);
    const index = for (new, 0..) |it, i| {
        if (it.obj == 0) break i;
    } else 0;
    self.write(new, index);
}

/// Ask a new name for bookmark `index`
pub fn rename(self: *Bookmarks, index: usize) void {
    const items = self.outline() orelse return;
    if (index >= items.len) return;
    self.context = index;
    const w = self.window();
    dialogs.promptText(cast(*c.GtkWidget, w.window), "Rename Bookmark", "_Rename", items[index].title.ptr, Bookmarks, self, onRenamed);
}

fn onRenamed(self: *Bookmarks, title: [:0]const u8) void {
    self.edit(self.context, .{ .rename = title });
}

/// Make `e` to bookmark `index`, keeping it selected where it went
pub fn edit(self: *Bookmarks, index: usize, e: bookmarks.Edit) void {
    const items = self.outline() orelse return;
    const w = self.window();
    const new = (bookmarks.apply(w.allocator, items, index, e) catch return) orelse return;
    defer w.allocator.free(new);
    const at = switch (e) {
        // Where the one before it began
        .move_up => prevStart(items, index),
        // Past the one after it, children and all
        .move_down => blk: {
            const next = bookmarks.subtreeEnd(items, index);
            break :blk index + bookmarks.subtreeEnd(items, next) - next;
        },
        .remove => @min(index, new.len -| 1),
        .indent, .outdent, .rename => index,
    };
    self.write(new, at);
}

/// Where the item before `index` at its depth, or above it, starts
fn prevStart(items: []const Document.OutlineItem, index: usize) usize {
    var j = index;
    while (j > 0) {
        j -= 1;
        if (items[j].depth <= items[index].depth) return j;
    }
    return index;
}

fn write(self: *Bookmarks, items: []const Document.OutlineItem, select: usize) void {
    const w = self.window();
    const doc = w.doc orelse return;
    doc.setOutline(items) catch return w.showDocError("Failed to edit the bookmarks");
    if (items.len > 0) w.sidebar.selectOutline(select);
}

/// Run `action` on the bookmark the outline's menu was opened on
pub fn run(self: *Bookmarks, action: @import("../keymap.zig").Action) void {
    switch (action) {
        .rename_bookmark => self.rename(self.context),
        .move_bookmark_up => self.edit(self.context, .move_up),
        .move_bookmark_down => self.edit(self.context, .move_down),
        .indent_bookmark => self.edit(self.context, .indent),
        .outdent_bookmark => self.edit(self.context, .outdent),
        .delete_bookmark => self.edit(self.context, .remove),
        else => {},
    }
}

fn onContext(userdata: ?*anyopaque, index: usize, list: *c.GtkWidget, anchor: *c.GtkWidget, x: f64, y: f64) void {
    const w = cast(*Window, userdata orelse return);
    const self = &w.bookmarks;
    const items = self.outline() orelse return;
    self.context = index;
    menus.showBookmarkContextMenu(w.window, list, anchor, x, y, .{
        .up = bookmarks.can(items, index, .move_up),
        .down = bookmarks.can(items, index, .move_down),
        .indent = bookmarks.can(items, index, .indent),
        .outdent = bookmarks.can(items, index, .outdent),
    });
}

fn onKey(userdata: ?*anyopaque, index: usize, key: Sidebar.OutlineKey) void {
    const w = cast(*Window, userdata orelse return);
    switch (key) {
        .rename => w.bookmarks.rename(index),
        .delete => w.bookmarks.edit(index, .remove),
    }
}
