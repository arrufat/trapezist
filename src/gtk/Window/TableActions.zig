//! Copy or save a table on a page: a ruled one under the pointer, or any one in an
//! Alt+drag box
const TableActions = @This();

const std = @import("std");
const c = @import("c");

const Document = @import("core").Document;
const PointPt = @import("core").geometry.PointPt;
const Window = @import("../Window.zig");
const dialogs = @import("../dialogs.zig");
const ui = @import("../ui.zig");
const i18n = @import("../i18n.zig");
const tr = i18n.tr;
const cast = ui.cast;

/// Found at the last right-click: `boxed`, or one of `ruled`
context: ?*const Document.Table = null,
/// Its page
page: usize = 0,
/// Found in an Alt+drag box, owned
boxed: ?Document.Table = null,
/// The ruled tables on one page, owned, kept for right-clicks there until the content changes
ruled: []Document.Table = &.{},
ruled_on: ?struct { page: usize, changes: u64 } = null,

fn window(self: *TableActions) *Window {
    return @fieldParentPtr("tables", self);
}

/// Forget the table found
pub fn clear(self: *TableActions) void {
    if (self.boxed) |t| t.deinit(self.window().allocator);
    self.boxed = null;
    self.context = null;
}

/// Also forget the tables found on a page, as the document or its pages changed
pub fn forget(self: *TableActions) void {
    self.clear();
    Document.Table.freeAll(self.window().allocator, self.ruled);
    self.ruled = &.{};
    self.ruled_on = null;
}

fn ruledOn(self: *TableActions, doc: *Document, page: usize) []const Document.Table {
    if (self.ruled_on) |on| if (on.page == page and on.changes == doc.content_changes) return self.ruled;
    self.forget();
    self.ruled = doc.tablesOn(self.window().allocator, page) catch return &.{};
    self.ruled_on = .{ .page = page, .changes = doc.content_changes };
    return self.ruled;
}

/// The table at `at` on `page`: in `box`, the Alt+drag box there, if it holds `at`, else a
/// ruled one around it
pub fn find(self: *TableActions, doc: *Document, page: usize, at: PointPt, box: ?Document.SelectionRect) void {
    self.clear();
    self.page = page;
    if (box) |b| if (b.contains(at.x, at.y, 0)) {
        self.boxed = doc.tableIn(self.window().allocator, page, b) catch null;
        if (self.boxed) |*t| {
            self.context = t;
            return;
        }
    };
    for (self.ruledOn(doc, page)) |*t| if (t.contains(at.x, at.y)) {
        self.context = t;
        return;
    };
}

/// As tab-separated text and as HTML, which spreadsheets and word processors paste as a
/// table
pub fn copyContext(self: *TableActions) void {
    const w = self.window();
    const table = self.context orelse return;
    const a = w.allocator;
    const text = table.tsv(a) catch return w.showToast(tr("Couldn't copy the table"));
    defer a.free(text);
    const html = table.html(a) catch return w.showToast(tr("Couldn't copy the table"));
    defer a.free(html);
    var providers: [2]*c.GdkContentProvider = undefined;
    for ([_][:0]const u8{ html, text }, [_][*:0]const u8{ "text/html", "text/plain;charset=utf-8" }, &providers) |data, mime, *p| {
        const bytes = c.g_bytes_new(data.ptr, data.len);
        defer c.g_bytes_unref(bytes);
        p.* = c.gdk_content_provider_new_for_bytes(mime, bytes).?;
    }
    const content = c.gdk_content_provider_new_union(@ptrCast(&providers), providers.len);
    defer c.g_object_unref(content);
    _ = c.gdk_clipboard_set_content(c.gtk_widget_get_clipboard(w.canvas), content);
    w.showToast(tr("Table copied"));
}

/// Ask where to save it as CSV, named after the document and page
pub fn saveContext(self: *TableActions) void {
    const w = self.window();
    if (self.context == null) return;
    var name_buf: [320]u8 = undefined;
    const stem = std.Io.Dir.path.stem(w.session.path orelse "document.pdf");
    const name = std.fmt.bufPrintSentinel(&name_buf, "{s}-page-{d}-table.csv", .{ stem, self.page + 1 }, 0) catch "table.csv";
    dialogs.showSaveDialog(cast(*c.GtkWindow, w.window), dialogs.fileDialog(tr("Save Table as CSV"), .csv), name.ptr, TableActions, self, onSaveChosen);
}

fn onSaveChosen(self: *TableActions, dest: [:0]const u8) void {
    const w = self.window();
    if (dest.len == 0) return;
    const table = self.context orelse return;
    const csv = table.csv(w.allocator) catch return w.showToast(tr("Couldn't save the table"));
    defer w.allocator.free(csv);
    var err: ?*c.GError = null;
    if (c.g_file_set_contents(dest.ptr, csv.ptr, @intCast(csv.len), &err) == 0) {
        if (err) |e| c.g_error_free(e);
        return w.showToast(tr("Couldn't save the table"));
    }
    w.showToast(tr("Table saved"));
}
