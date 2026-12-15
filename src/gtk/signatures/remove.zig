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
const Secret = @import("../tools.zig").password.Secret;

const gpa = std.heap.c_allocator;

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

/// The file written without it off the main thread, as it's read whole and opened a few
/// times, then opened again
fn remove(w: *Window) void {
    if (w.removing != null) return;
    const path = w.tab.session.path orelse return;
    const self = gpa.create(Removal) catch return;
    self.* = .{ .window = w, .io = w.io, .path = gpa.dupeSentinel(u8, path, 0) catch return gpa.destroy(self) };
    if (w.tab.session.password) |p| self.password.set(p);
    // Writing its own file, it mustn't reload as if changed elsewhere
    w.tab.session.watch(null);
    const thread = std.Thread.spawn(.{}, Removal.run, .{self}) catch {
        w.tab.session.watch(path);
        self.destroy();
        return w.showDocError(tr("Couldn't save the document"));
    };
    thread.detach();
    w.removing = self;
    c.gtk_widget_set_sensitive(ui.cast(*c.GtkWidget, w.split_view), 0);
    w.progress.show(self, tr("Removing Signature"), null);
}

/// The latest signature being removed from the window's file
pub const Removal = struct {
    /// Null once the document closed
    window: ?*Window,
    io: std.Io,
    path: [:0]u8,
    password: Secret = .{},
    result: Document.RemoveSignatureError!void = {},

    /// On its thread
    fn run(self: *Removal) void {
        self.result = Document.removeLatestSignatureFile(gpa, self.io, self.path, self.path, self.password.nonEmpty());
        _ = c.g_idle_add_once(&done, self);
    }

    fn done(data: ?*anyopaque) callconv(.c) void {
        const self: *Removal = @ptrCast(@alignCast(data.?));
        defer self.destroy();
        const w = self.window orelse return;
        self.release(true);
        self.result catch |err| {
            w.tab.session.watch(self.path);
            return w.showDocError(switch (err) {
                error.NotRemovable, error.NoVersionBefore => tr("The version before the signature can't be found in the file"),
                error.NeedsPassword, error.OpenFailed, error.NotPdf => tr("The file can't be read"),
                else => tr("Couldn't save the document"),
            });
        };
        w.tab.session.reload();
        w.showToast(tr("Signature removed"));
    }

    /// Let go of the window: done, or the document closed
    pub fn release(self: *Removal, update_ui: bool) void {
        const w = self.window orelse return;
        self.window = null;
        w.removing = null;
        if (!update_ui) return;
        c.gtk_widget_set_sensitive(ui.cast(*c.GtkWidget, w.split_view), 1);
        w.progress.hide(self);
    }

    fn destroy(self: *Removal) void {
        self.password.clear();
        gpa.free(self.path);
        gpa.destroy(self);
    }
};
