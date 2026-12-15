//! Removing a document's latest signature: the file goes back to the version saved
//! before it was signed, byte for byte, so the signatures before it hold as they did.
//! Only the latest can go: the ones after an earlier one cover it.

const std = @import("std");
const c = @import("c");
const Document = @import("core").Document;
const Window = @import("../Window.zig");
const dialogs = @import("../dialogs.zig");
const status = @import("status.zig");
const ui = @import("../ui.zig");
const i18n = @import("../i18n.zig");
const tr = i18n.tr;

/// Ask to remove the signature whose widget is `widget`, the window's context signature,
/// or say why it can't be
pub fn ask(w: *Window, widget: i32) void {
    const doc = w.doc orelse return;
    const sigs = doc.listSignatures(w.allocator) catch {
        doc.clearError();
        return;
    };
    defer Document.freeSignatures(w.allocator, sigs);
    const sig = find(sigs, widget) orelse return;
    const parent = ui.cast(*c.GtkWidget, w.window);
    if (!sig.removable) {
        const any = for (sigs) |s| {
            if (s.removable) break true;
        } else false;
        return dialogs.showMessage(parent, tr("Can't Remove Signature"), if (any)
            tr("Only the latest signature can be removed. The signatures made after this one cover it, and removing it would break them.")
        else
            tr("The document was first saved with this signature, so there's no version without it to go back to."));
    }
    var buf: [512]u8 = undefined;
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(w.allocator);
    // Translators: who made the signature
    body.appendSlice(w.allocator, std.mem.span(i18n.print(&buf, tr("The document goes back to how it was before %s signed it."), .{status.signer(sig)}).ptr)) catch return;
    if (sig.changed orelse false) appendSentence(w.allocator, &body, tr("What was added to it after the signature goes too."));
    if (doc.hasUnsavedChanges()) appendSentence(w.allocator, &body, tr("Unsaved changes are lost."));
    appendSentence(w.allocator, &body, tr("This can't be undone."));
    body.append(w.allocator, 0) catch return;
    dialogs.confirmDestructive(parent, tr("Remove Signature?"), @ptrCast(body.items.ptr), tr("_Remove"), Window, w, remove);
}

fn appendSentence(allocator: std.mem.Allocator, body: *std.ArrayList(u8), sentence: [*:0]const u8) void {
    body.append(allocator, ' ') catch return;
    body.appendSlice(allocator, std.mem.span(sentence)) catch {};
}

fn find(sigs: []const Document.Signature, widget: i32) ?Document.Signature {
    for (sigs) |s| if (s.widget == widget) return s;
    return null;
}

/// The file written without it, then opened again
fn remove(w: *Window) void {
    const path = w.session.path orelse return;
    // Writing its own file, it mustn't reload as if changed elsewhere
    w.session.watch(null);
    Document.removeLatestSignatureFile(w.allocator, w.io, path, path, w.session.password) catch |err| {
        w.session.watch(path);
        return w.showDocError(switch (err) {
            error.NotRemovable, error.NoVersionBefore => tr("The version before the signature can't be found in the file"),
            error.NeedsPassword, error.OpenFailed, error.NotPdf => tr("The file can't be read"),
            else => tr("Couldn't save the document"),
        });
    };
    w.session.reload();
    w.showToast(tr("Signature removed"));
}
