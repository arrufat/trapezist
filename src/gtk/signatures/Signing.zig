//! Background certificate signing pipeline: issuer preparation, placeholder save, signing/timestamping, and commit.
const Signing = @This();

const std = @import("std");
const c = @import("c");
const core = @import("core");
const Document = core.Document;
const signing = core.signing;
const Window = @import("../Window.zig");
const async = @import("../async.zig");
const SignWithCertificate = @import("SignWithCertificate.zig");
const settings = @import("../settings.zig");
const status = @import("status.zig");
const ui = @import("../ui.zig");
const i18n = @import("../i18n.zig");
const tr = i18n.tr;

const gpa = std.heap.c_allocator;

const Phase = struct {
    signing: *Signing,
    /// True once phase 1 hands `signing` ownership to phase 2.
    handoff: bool = false,
};
const PhaseTask = async.Task(Phase);

/// Null after detachment or document close.
window: ?*Window,
job: *SignWithCertificate.Job,
io: std.Io,
dest: [:0]u8,
/// Owned timestamp server URL, or null for no timestamp.
url: ?[:0]u8,
own_file: bool,
task: ?*PhaseTask = null,
signer: SignError!signing.Prepared = error.SignFailed,
pending: ?Document.PendingSignature = null,
/// True once the document holds a placeholder signature (requires reload on abort/failure).
saved: bool = false,
failure: ?SignError = null,
/// Signals cancellation of network waits and blocks final commit.
stop: signing.Stop,

const SignError = Document.SignError;

/// Start signing `job` into `dest`. Takes ownership of `job`.
pub fn start(job: *SignWithCertificate.Job, dest: [:0]const u8) void {
    const w = job.window;
    if (w.signing != null) {
        job.deinit();
        return;
    }
    begin(job, dest) catch {
        job.deinit();
        w.showToast(tr("Couldn't sign the document"));
    };
}

fn begin(job: *SignWithCertificate.Job, dest: [:0]const u8) !void {
    const w = job.window;
    const self = try gpa.create(Signing);
    errdefer gpa.destroy(self);
    const dest_copy = try gpa.dupeSentinel(u8, dest, 0);
    errdefer gpa.free(dest_copy);
    const url = if (settings.timestampServer()) |u| try gpa.dupeSentinel(u8, u, 0) else null;
    errdefer if (url) |u| gpa.free(u);
    self.* = .{
        .window = w,
        .job = job,
        .io = w.io,
        .stop = .init(w.io),
        .dest = dest_copy,
        .url = url,
        .own_file = if (w.tab.session.path) |p| std.mem.eql(u8, p, dest) else false,
    };
    self.task = try PhaseTask.start(gpa, self.io, .{ .signing = self }, .{
        .work = &prepareWork,
        .on_done = &onPrepared,
        .deinit = &deinitPhase,
    });
    w.signing = self;
    c.gtk_widget_set_sensitive(ui.cast(*c.GtkWidget, w.split_view), 0);
    w.progress.show(self, tr("Signing"), &onStop);
}

fn prepareWork(p: *Phase, _: *const std.atomic.Value(bool)) void {
    const self = p.signing;
    self.signer = self.stop.run(Document.prepareSigner, .{ self.io, self.job.chosen.cert });
}

fn onPrepared(p: *Phase) void {
    const self = p.signing;
    self.task = null;
    const w = self.window orelse return;
    const signer = self.signer catch |err| return self.fail(err);
    const doc = w.doc orelse return self.finish();
    if (doc != self.job.doc) return self.finish();
    var text_buf: [1024]u8 = undefined;
    // Suspend file monitor while writing the open file so it does not trigger an external-change reload.
    if (self.own_file) w.tab.session.watch(null);
    self.pending = Document.PendingSignature.save(doc, self.job.page, self.job.target, self.job.chosen.cert, signer, self.job.options(&text_buf), self.dest) catch |err| {
        // `SaveFailed` leaves an unsigned placeholder in `doc`; reload restores the prior state.
        if (err == error.SaveFailed) self.saved = true;
        self.restore(w);
        return self.fail(err);
    };
    self.saved = true;
    self.task = PhaseTask.start(gpa, self.io, .{ .signing = self }, .{
        .work = &completeWork,
        .on_done = &onCompleted,
        .deinit = &deinitPhase,
    }) catch {
        self.pending.?.abandon(self.io);
        self.restore(w);
        return self.fail(error.SignFailed);
    };
    p.handoff = true;
}

fn completeWork(p: *Phase, _: *const std.atomic.Value(bool)) void {
    const self = p.signing;
    const signer = self.signer catch unreachable;
    const pending = &self.pending.?;
    if (self.stop.run(Document.PendingSignature.complete, .{ pending, gpa, .{ .io = self.io }, signer, self.url })) {
        pending.commit(self.io, self.dest, &self.stop) catch |err| {
            self.failure = err;
        };
    } else |err| {
        self.failure = err;
        pending.abandon(self.io);
    }
}

fn onCompleted(p: *Phase) void {
    const self = p.signing;
    self.task = null;
    const w = self.window orelse return;
    if (self.failure) |err| {
        self.restore(w);
        return self.fail(err);
    }
    self.finish();
}

fn deinitPhase(_: std.mem.Allocator, p: *Phase) void {
    if (!p.handoff) p.signing.destroy();
}

fn onStop(owner: *anyopaque) void {
    const self: *Signing = @ptrCast(@alignCast(owner));
    // Returns false once commit has started and cannot be aborted.
    if (!self.stop.set()) return;
    const w = self.window orelse return;
    const task = self.detach(true);
    self.restore(w);
    if (task) |t| t.cancel();
    w.showToast(tr("Signing stopped"));
}

fn restore(self: *Signing, w: *Window) void {
    if (w.doc != self.job.doc) return;
    if (self.saved) w.tab.session.reload() else if (self.own_file) w.tab.session.watch(w.tab.session.path);
}

fn fail(self: *Signing, err: SignError) void {
    const w = self.window.?;
    self.release(true);
    w.showDocError(status.signErrorMessage(err).ptr);
}

fn finish(self: *Signing) void {
    const w = self.window.?;
    self.release(true);
    if (w.doc == null or w.doc != self.job.doc) return;
    w.tab.session.openCopy(self.dest);
    const r = self.pending.?.result;
    if (!r.timestamp_failed and !r.revocation_failed) return w.showToast(tr("Document signed"));
    if (r.timestamp_failed) w.showToast(status.unstamped());
    if (r.revocation_failed) w.showToast(status.unrevoked());
}

fn detach(self: *Signing, update_ui: bool) ?*PhaseTask {
    const w = self.window orelse return null;
    self.window = null;
    w.signing = null;
    if (update_ui) {
        c.gtk_widget_set_sensitive(ui.cast(*c.GtkWidget, w.split_view), 1);
        w.progress.hide(self);
    } else if (self.pending == null) {
        _ = self.stop.set();
    }
    const t = self.task;
    self.task = null;
    return t;
}

/// Detach from the window; cancels preparation if closing before commit (`update_ui == false`).
pub fn release(self: *Signing, update_ui: bool) void {
    if (self.detach(update_ui)) |t| t.cancel();
}

fn destroy(self: *Signing) void {
    if (self.signer) |s| signing.releaseSigner(s) else |_| {}
    self.job.deinit();
    if (self.url) |u| gpa.free(u);
    gpa.free(self.dest);
    gpa.destroy(self);
}
