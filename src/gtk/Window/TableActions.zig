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

/// Found at the last right-click, owned
context: ?Document.Table = null,
/// Its page
page: usize = 0,

fn window(self: *TableActions) *Window {
    return @fieldParentPtr("tables", self);
}

pub fn clear(self: *TableActions) void {
    if (self.context) |t| t.deinit(self.window().allocator);
    self.context = null;
}

/// The table at `at` on `page`: in `box`, the Alt+drag box there, if it holds `at`, else a
/// ruled one around it
pub fn find(self: *TableActions, doc: *Document, page: usize, at: PointPt, box: ?Document.SelectionRect) void {
    self.clear();
    const a = self.window().allocator;
    if (box) |b| if (at.x >= b.x0 and at.x <= b.x1 and at.y >= b.y0 and at.y <= b.y1) {
        self.context = doc.tableIn(a, page, b) catch null;
        self.page = page;
        if (self.context != null) return;
    };
    const tables = doc.tablesOn(a, page) catch return;
    defer a.free(tables);
    for (tables) |t| {
        if (self.context == null and t.contains(at.x, at.y)) {
            self.context = t;
            self.page = page;
        } else t.deinit(a);
    }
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
