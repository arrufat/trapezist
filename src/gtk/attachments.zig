//! Save a file the document carries, attached to it or to one of its pages, and read
//! one to attach
const std = @import("std");
const c = @import("c");
const Document = @import("core").Document;
const ui = @import("ui.zig");
const i18n = @import("i18n.zig");
const tr = i18n.tr;

const gpa = std.heap.c_allocator;

/// The bytes read, until written or the dialog is cancelled
const Pending = struct {
    bytes: []u8,
    toasts: *c.AdwToastOverlay,
};

/// Ask where to save attachment `place`, offering `name`; toasts in `toasts` say how it went
pub fn save(parent: *c.GtkWindow, toasts: *c.AdwToastOverlay, doc: *Document, place: Document.Attachment.Place, name: [:0]const u8) void {
    const bytes = doc.attachmentData(gpa, place) catch {
        toast(toasts, tr("Couldn't read the attachment"));
        const reason = doc.lastError();
        if (reason.len > 0) std.log.warn("Couldn't read the attachment: {s}", .{reason});
        doc.clearError();
        return;
    };
    const pending = gpa.create(Pending) catch {
        gpa.free(bytes);
        return;
    };
    // Kept, as the window it shows in may close before the dialog does
    pending.* = .{ .bytes = bytes, .toasts = ui.cast(*c.AdwToastOverlay, c.g_object_ref(toasts)) };
    const dialog = c.gtk_file_dialog_new().?;
    defer c.g_object_unref(dialog);
    c.gtk_file_dialog_set_title(dialog, tr("Save Attachment"));
    c.gtk_file_dialog_set_initial_name(dialog, name.ptr);
    c.gtk_file_dialog_save(dialog, parent, null, &onChosen, pending);
}

fn onChosen(source: ?*c.GObject, res: ?*c.GAsyncResult, data: ?*anyopaque) callconv(.c) void {
    const pending = ui.cast(*Pending, data.?);
    defer {
        gpa.free(pending.bytes);
        c.g_object_unref(pending.toasts);
        gpa.destroy(pending);
    }
    const file = c.gtk_file_dialog_save_finish(ui.cast(*c.GtkFileDialog, source.?), res, null) orelse return;
    defer c.g_object_unref(file);
    var err: ?*c.GError = null;
    if (c.g_file_replace_contents(file, pending.bytes.ptr, pending.bytes.len, null, 0, c.G_FILE_CREATE_REPLACE_DESTINATION, null, null, &err) == 0) {
        if (err) |e| {
            std.log.warn("Couldn't save the attachment: {s}", .{e.message});
            c.g_error_free(e);
        }
        return toast(pending.toasts, tr("Couldn't save the attachment"));
    }
    toast(pending.toasts, tr("Attachment saved"));
}

/// A file read to attach; free with `deinit`
pub const Picked = struct {
    name: [:0]const u8,
    mime: ?[*:0]const u8,
    data: []const u8,

    /// Null, logged, if it can't be read
    pub fn load(path: [:0]const u8) ?Picked {
        var contents: [*c]u8 = null;
        var len: usize = 0;
        var err: ?*c.GError = null;
        if (c.g_file_get_contents(path.ptr, &contents, &len, &err) == 0) {
            if (err) |e| {
                std.log.warn("Couldn't read {s}: {s}", .{ path, e.message });
                c.g_error_free(e);
            }
            return null;
        }
        const ctype = c.g_content_type_guess(path.ptr, contents, len, null);
        defer c.g_free(ctype);
        const base: [*:0]u8 = c.g_path_get_basename(path.ptr);
        return .{
            .name = std.mem.span(base),
            .mime = if (ctype != null) c.g_content_type_get_mime_type(ctype) else null,
            .data = contents[0..len],
        };
    }

    pub fn deinit(p: Picked) void {
        c.g_free(@constCast(p.name.ptr));
        if (p.mime) |m| c.g_free(@constCast(m));
        c.g_free(@constCast(p.data.ptr));
    }
};

/// The open dialog for a file to attach; consumed by `dialogs.showOpenDialog`
pub fn chooser() *c.GtkFileDialog {
    const dialog = c.gtk_file_dialog_new().?;
    c.gtk_file_dialog_set_title(dialog, tr("Attach File"));
    c.gtk_file_dialog_set_accept_label(dialog, tr("_Attach"));
    return dialog;
}

fn toast(toasts: *c.AdwToastOverlay, msg: [*:0]const u8) void {
    c.adw_toast_overlay_add_toast(toasts, c.adw_toast_new(msg));
}
