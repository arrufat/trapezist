//! Bookmark editing from the page and outline menus; each change is one undo step
const Bookmarks = @This();

const std = @import("std");
const c = @import("c");

const Document = @import("core").Document;
const Window = @import("../Window.zig");
const bookmarks = @import("core").bookmarks;
const dialogs = @import("../dialogs.zig");
const menus = @import("../menus.zig");
const ui = @import("../ui.zig");
const i18n = @import("../i18n.zig");
const tr = i18n.tr;
const cast = ui.cast;

/// Bookmark the outline's menu was opened on, or a key targets
context: usize = 0,
/// Position of a bookmark awaiting its name
adding: ?struct { page: usize, y_pt: f32 } = null,

fn window(self: *Bookmarks) *Window {
    return @alignCast(@fieldParentPtr("bookmarks", self));
}

/// The outline, only when editable (PDFs)
fn outline(self: *Bookmarks) ?[]const Document.OutlineItem {
    const doc = self.window().doc orelse return null;
    if (!doc.isPdf()) return null;
    return doc.getOutline();
}

/// Ask the name of a bookmark at `y_pt` on `page`
pub fn add(self: *Bookmarks, page: usize, y_pt: f32) void {
    const w = self.window();
    if (self.outline() == null) return;
    self.adding = .{ .page = page, .y_pt = y_pt };
    var page_buf: [24]u8 = undefined;
    var name_buf: [128]u8 = undefined;
    // Translators: a new bookmark's name, with the page's number or printed label
    const name = i18n.print(&name_buf, tr("Page %s"), .{ui.pageLabel(w.doc, page, &page_buf).ptr});
    dialogs.promptText(cast(*c.GtkWidget, w.window), tr("Add Bookmark"), tr("_Add"), name.ptr, Bookmarks, self, onAddNamed);
}

/// Ask the name of a bookmark at the line atop the view, or the current page's top if
/// that line is on the previous page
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
    dialogs.promptText(cast(*c.GtkWidget, w.window), tr("Rename Bookmark"), tr("_Rename"), items[index].title.ptr, Bookmarks, self, onRenamed);
}

fn onRenamed(self: *Bookmarks, title: [:0]const u8) void {
    self.edit(self.context, .{ .rename = title });
}

/// Apply `e` to bookmark `index`, keeping it selected
pub fn edit(self: *Bookmarks, index: usize, e: bookmarks.Edit) void {
    const items = self.outline() orelse return;
    const w = self.window();
    const new = (bookmarks.apply(w.allocator, items, index, e) catch return) orelse return;
    defer w.allocator.free(new);
    const at = switch (e) {
        // Where the previous one starts
        .move_up => prevStart(items, index),
        // Past the next one, children and all
        .move_down => blk: {
            const next = bookmarks.subtreeEnd(items, index);
            break :blk index + bookmarks.subtreeEnd(items, next) - next;
        },
        .remove => @min(index, new.len -| 1),
        .indent, .outdent, .rename => index,
    };
    self.write(new, at);
}

/// Start of the item before `index` at its depth or shallower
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
    doc.setOutline(items) catch return w.showDocError(tr("Couldn't edit the bookmarks"));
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

/// The menu for bookmark `index`, right-clicked at (x, y) in `list`
pub fn showMenu(self: *Bookmarks, index: usize, list: *c.GtkWidget, x: f64, y: f64) void {
    const w = self.window();
    const items = self.outline() orelse return;
    self.context = index;
    menus.showBookmarkContextMenu(w.window, list, w.sidebar.root, x, y, .{
        .up = bookmarks.can(items, index, .move_up),
        .down = bookmarks.can(items, index, .move_down),
        .indent = bookmarks.can(items, index, .indent),
        .outdent = bookmarks.can(items, index, .outdent),
    });
}
