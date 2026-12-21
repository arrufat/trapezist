//! Save document/page attachments to disk and read local files to attach.

const std = @import("std");
const c = @import("c");
const Document = @import("core").Document;
const dialogs = @import("dialogs.zig");
const ui = @import("ui.zig");
const i18n = @import("i18n.zig");
const tr = i18n.tr;

const gpa = std.heap.c_allocator;

const Pending = struct {
    io: std.Io,
    bytes: []u8,
    toasts: *c.AdwToastOverlay,
};

/// Prompt where to save attachment `place` (defaulting to `name`); reports outcome in `toasts`.
pub fn save(parent: *c.GtkWindow, toasts: *c.AdwToastOverlay, doc: *Document, place: Document.Attachment.Place, name: [:0]const u8) void {
    const bytes = doc.attachmentData(gpa, place) catch {
        ui.toast(toasts, tr("Couldn't read the attachment"));
        const reason = doc.lastError();
        if (reason.len > 0) std.log.warn("Couldn't read the attachment: {s}", .{reason});
        doc.clearError();
        return;
    };
    const pending = gpa.create(Pending) catch {
        gpa.free(bytes);
        return;
    };
    // Ref `toasts` because the window may close before the save dialog finishes.
    pending.* = .{ .io = doc.io, .bytes = bytes, .toasts = ui.cast(*c.AdwToastOverlay, c.g_object_ref(toasts)) };
    const dialog = c.gtk_file_dialog_new().?;
    c.gtk_file_dialog_set_title(dialog, tr("Save Attachment"));
    dialogs.showSaveDialog(parent, dialog, name.ptr, Pending, pending, onChosen);
}

fn onChosen(pending: *Pending, path: ?[:0]const u8) void {
    defer {
        gpa.free(pending.bytes);
        c.g_object_unref(pending.toasts);
        gpa.destroy(pending);
    }
    const dest = path orelse return;
    if (!ui.writeFile(pending.io, dest, pending.bytes)) {
        return ui.toast(pending.toasts, tr("Couldn't save the attachment"));
    }
    ui.toast(pending.toasts, tr("Attachment saved"));
}

/// File loaded for attachment; `name` borrows from the `path` passed to `load`.
pub const Picked = struct {
    allocator: std.mem.Allocator,
    name: [:0]const u8,
    mime: ?[*:0]const u8,
    data: []const u8,

    /// Read `path` into memory and guess its MIME type; returns null on failure.
    pub fn load(allocator: std.mem.Allocator, io: std.Io, path: [:0]const u8) ?Picked {
        const contents = ui.readFile(allocator, io, path, .unlimited) orelse return null;
        const ctype = c.g_content_type_guess(path.ptr, contents.ptr, contents.len, null);
        defer c.g_free(ctype);
        return .{
            .allocator = allocator,
            .name = ui.basename(path),
            .mime = if (ctype != null) c.g_content_type_get_mime_type(ctype) else null,
            .data = contents,
        };
    }

    pub fn deinit(p: Picked) void {
        if (p.mime) |m| c.g_free(@constCast(m));
        p.allocator.free(p.data);
    }
};

/// File open dialog configured for attaching a file; consumed by `dialogs.showOpenDialog`.
pub fn chooser() *c.GtkFileDialog {
    const dialog = c.gtk_file_dialog_new().?;
    c.gtk_file_dialog_set_title(dialog, tr("Attach File"));
    c.gtk_file_dialog_set_accept_label(dialog, tr("_Attach"));
    return dialog;
}
