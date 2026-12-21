//! Removing the latest PDF signature by restoring the pre-signature file bytes.

const std = @import("std");
const c = @import("c");
const Document = @import("core").Document;
const Window = @import("../Window.zig");
const async = @import("../async.zig");
const dialogs = @import("../dialogs.zig");
const status = @import("status.zig");
const ui = @import("../ui.zig");
const i18n = @import("../i18n.zig");
const tr = i18n.tr;
const Secret = @import("../tools.zig").password.Secret;

const gpa = std.heap.c_allocator;

/// Prompt to remove signature `widget` from `w`'s document, or explain why it cannot be removed.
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

fn remove(w: *Window) void {
    if (w.removing != null) return;
    const path = w.tab.session.path orelse return;
    const self = gpa.create(Removal) catch return;
    const path_copy = gpa.dupeSentinel(u8, path, 0) catch {
        gpa.destroy(self);
        return;
    };
    var pw: Secret = .{};
    defer pw.clear();
    if (w.tab.session.password) |p| pw.set(p);
    self.* = .{ .window = w };
    // Suspend file monitor while rewriting the open file so it does not trigger an external-change reload.
    w.tab.session.watch(null);
    self.task = Removal.Task.start(gpa, w.io, .{
        .owner = self,
        .io = w.io,
        .path = path_copy,
        .password = pw,
    }, .{
        .work = &Removal.run,
        .on_done = &Removal.done,
        .deinit = &Removal.deinitWork,
    }) catch {
        gpa.free(path_copy);
        gpa.destroy(self);
        w.tab.session.watch(path);
        return w.showDocError(tr("Couldn't save the document"));
    };
    w.removing = self;
    c.gtk_widget_set_sensitive(ui.cast(*c.GtkWidget, w.split_view), 0);
    w.progress.show(self, tr("Removing Signature"), null);
}

/// In-flight background removal of the latest signature from a window's file.
pub const Removal = struct {
    const Work = struct {
        owner: *Removal,
        io: std.Io,
        path: [:0]u8,
        password: Secret = .{},
        result: Document.RemoveSignatureError!void = {},
    };
    const Task = async.Task(Work);

    /// Null after detachment or completion.
    window: ?*Window,
    task: ?*Task = null,

    fn run(work: *Work, _: *const std.atomic.Value(bool)) void {
        work.result = Document.removeLatestSignature(
            gpa,
            work.io,
            .{ .from = .{ .path = work.path }, .password = work.password.nonEmpty() },
            .{ .path = work.path },
        );
    }

    fn done(work: *Work) void {
        const self = work.owner;
        self.task = null;
        const w = self.window orelse return;
        self.release(true);
        const same = if (w.tab.session.path) |p| std.mem.eql(u8, p, work.path) else false;
        work.result catch |err| {
            if (same) w.tab.session.watch(work.path);
            return w.showDocError(switch (err) {
                error.NotRemovable, error.NoVersionBefore => tr("The version before the signature can't be found in the file"),
                error.NeedsPassword, error.OpenFailed, error.NotPdf => tr("The file can't be read"),
                else => tr("Couldn't save the document"),
            });
        };
        if (same) w.tab.session.reload();
        w.showToast(tr("Signature removed"));
    }

    fn deinitWork(allocator: std.mem.Allocator, work: *Work) void {
        work.password.clear();
        allocator.free(work.path);
        allocator.destroy(work.owner);
    }

    /// Detach from the window and cancel pending main-thread delivery.
    pub fn release(self: *Removal, update_ui: bool) void {
        const w = self.window orelse return;
        self.window = null;
        w.removing = null;
        if (update_ui) {
            c.gtk_widget_set_sensitive(ui.cast(*c.GtkWidget, w.split_view), 1);
            w.progress.hide(self);
        }
        if (self.task) |t| {
            self.task = null;
            t.cancel();
        }
    }
};
