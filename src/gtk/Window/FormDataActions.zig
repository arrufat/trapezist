//! Export a form's data to FDF or XFDF, or fill the form in from one
const std = @import("std");
const c = @import("c");

const Document = @import("core").Document;
const Window = @import("../Window.zig");
const dialogs = @import("../dialogs.zig");
const ui = @import("../ui.zig");
const i18n = @import("../i18n.zig");
const tr = i18n.tr;
const cast = ui.cast;

/// Ask where to save the form's data, named after the document; FDF, or XFDF when the
/// name ends so
pub fn exportData(w: *Window) void {
    // With the text being typed in a field
    w.annotator.finishPending();
    var name_buf: [320]u8 = undefined;
    const stem = std.Io.Dir.path.stem(w.tab.session.path orelse "form.pdf");
    const name = std.fmt.bufPrintSentinel(&name_buf, "{s}.fdf", .{stem}, 0) catch "form.fdf";
    dialogs.showSaveDialog(cast(*c.GtkWindow, w.window), dialogs.fileDialog(tr("Export Form Data"), .form_data), name.ptr, Window, w, onExportChosen);
}

fn onExportChosen(w: *Window, dest: [:0]const u8) void {
    const doc = w.doc orelse return;
    const ext = std.Io.Dir.path.extension(dest);
    const format: Document.FormData.Format = if (std.ascii.eqlIgnoreCase(ext, ".xfdf")) .xfdf else .fdf;
    const pdf_name = std.Io.Dir.path.basename(w.tab.session.path orelse "");
    const bytes = doc.exportFormData(w.allocator, format, pdf_name) catch return w.showDocError(tr("Couldn't export the form data"));
    defer w.allocator.free(bytes);
    w.showToast(if (ui.writeFile(dest.ptr, bytes)) tr("Form data exported") else tr("Couldn't export the form data"));
}

pub fn importData(w: *Window) void {
    // Or the field being typed in would keep its text over the imported one
    w.annotator.finishPending();
    dialogs.showOpenDialog(cast(*c.GtkWindow, w.window), dialogs.fileDialog(tr("Import Form Data"), .form_data), Window, w, onImportChosen);
}

fn onImportChosen(w: *Window, path: [:0]const u8) void {
    const doc = w.doc orelse return;
    var contents: [*c]u8 = null;
    var len: usize = 0;
    var err: ?*c.GError = null;
    if (c.g_file_get_contents(path.ptr, &contents, &len, &err) == 0) {
        if (err) |e| {
            std.log.warn("Couldn't read {s}: {s}", .{ path, e.message });
            c.g_error_free(e);
        }
        return w.showToast(tr("Couldn't read the file"));
    }
    defer c.g_free(contents);
    const got = doc.importFormData(contents[0..len]) catch return w.showDocError(tr("Couldn't import the form data"));
    if (got.filled == 0) return w.showToast(tr("No values in the file match this form's fields"));
    var buf: [160]u8 = undefined;
    const n: c_int = @intCast(got.filled);
    const msg = if (got.skipped == 0)
        i18n.print(&buf, i18n.trn("Filled %d field", "Filled %d fields", got.filled), .{n})
    else
        i18n.print(&buf, i18n.trn("Filled %d field; some values match no field in this form", "Filled %d fields; some values match no field in this form", got.filled), .{n});
    w.showToast(msg.ptr);
}
