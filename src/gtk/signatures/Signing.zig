//! Signing the window's document with a certificate, the card and the network off the
//! main thread: ask the issuers, save a copy with a placeholder, sign and timestamp it,
//! move it into place. Stopped, the threads finish on their own and leave no file.
const Signing = @This();

const std = @import("std");
const c = @import("c");
const core = @import("core");
const Document = core.Document;
const signing = core.signing;
const Window = @import("../Window.zig");
const SignWithCertificate = @import("SignWithCertificate.zig");
const settings = @import("../settings.zig");
const status = @import("status.zig");
const ui = @import("../ui.zig");
const i18n = @import("../i18n.zig");
const tr = i18n.tr;

const gpa = std.heap.c_allocator;

/// Null once the document closed
window: ?*Window,
job: *SignWithCertificate.Job,
io: std.Io,
dest: [:0]u8,
/// Owned; null for no timestamp
url: ?[:0]u8,
own_file: bool,
future: ?std.Io.Future(void) = null,
signer: SignError!signing.Prepared = error.SignFailed,
/// Saved with its placeholder beside `dest`, signed, then moved there
pending: ?Document.PendingSignature = null,
/// The document holds the placeholder signature: it reloads if this goes no further
saved: bool = false,
/// Why signing the saved copy failed, if it did
failure: ?SignError = null,
/// Set by Stop: network waits are canceled and the copy isn't moved into place
stop: signing.Stop,

const SignError = Document.SignError;

/// Sign `job` into `dest`; the job is now ours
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
    try self.spawn(prepare);
    w.signing = self;
    c.gtk_widget_set_sensitive(ui.cast(*c.GtkWidget, w.split_view), 0);
    w.progress.show(self, tr("Signing"), &onStop);
}

fn spawn(self: *Signing, comptime f: fn (*Signing) void) !void {
    if (self.future) |*prev| prev.await(self.io);
    self.future = try self.io.concurrent(f, .{self});
}

/// On a thread: the issuers asked
fn prepare(self: *Signing) void {
    self.signer = self.stop.run(Document.prepareSigner, .{ self.io, self.job.chosen.cert });
    _ = c.g_idle_add_once(&prepared, self);
}

fn prepared(data: ?*anyopaque) callconv(.c) void {
    const self: *Signing = @ptrCast(@alignCast(data.?));
    const w = self.window orelse return self.destroy();
    const signer = self.signer catch |err| return self.fail(err);
    const doc = w.doc orelse return self.finish();
    if (doc != self.job.doc) return self.finish();
    var text_buf: [1024]u8 = undefined;
    // Writing its own file, it mustn't reload as if changed elsewhere
    if (self.own_file) w.tab.session.watch(null);
    self.pending = Document.PendingSignature.save(doc, self.job.page, self.job.target, self.job.chosen.cert, signer, self.job.options(&text_buf), self.dest) catch |err| {
        // It holds a signature that was never made, which saving would make
        if (err == error.SaveFailed) self.saved = true;
        self.restore(w);
        return self.fail(err);
    };
    self.saved = true;
    self.spawn(complete) catch {
        self.pending.?.abandon(self.io);
        self.restore(w);
        return self.fail(error.SignFailed);
    };
}

/// On a thread: the saved copy signed, timestamped, and moved into place unless stopped
fn complete(self: *Signing) void {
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
    _ = c.g_idle_add_once(&completed, self);
}

fn completed(data: ?*anyopaque) callconv(.c) void {
    const self: *Signing = @ptrCast(@alignCast(data.?));
    const w = self.window orelse return self.destroy();
    if (self.failure) |err| {
        self.restore(w);
        return self.fail(err);
    }
    self.finish();
}

/// The banner's Stop: the window back at once, the thread left to finish alone
fn onStop(owner: *anyopaque) void {
    const self: *Signing = @ptrCast(@alignCast(owner));
    // Already moving the copy into place: done in a moment
    if (!self.stop.set()) return;
    const w = self.window orelse return;
    self.release(true);
    self.restore(w);
    w.showToast(tr("Signing stopped"));
}

/// The document as before signing: without the placeholder, watched again
fn restore(self: *Signing, w: *Window) void {
    if (w.doc != self.job.doc) return;
    if (self.saved) w.tab.session.reload() else if (self.own_file) w.tab.session.watch(w.tab.session.path);
}

fn fail(self: *Signing, err: SignError) void {
    const w = self.window.?;
    self.release(true);
    w.showDocError(switch (err) {
        error.WouldBreakSignatures => tr("This document can only be saved whole, which would break its signatures"),
        error.SaveFailed => tr("Couldn't save the signed copy"),
        error.Revoked => tr("The certificate was revoked by its issuer, so it can't sign"),
        // Not asked to sign once
        error.SignedAlready, error.SignFailed, error.NotPdf, error.OutOfMemory => tr("Couldn't sign the document"),
    });
    self.destroy();
}

/// The signed copy opened, in its signed state, and what went without said
fn finish(self: *Signing) void {
    const w = self.window.?;
    self.release(true);
    defer self.destroy();
    if (w.doc == null or w.doc != self.job.doc) return;
    w.tab.session.openCopy(self.dest);
    const r = self.pending.?.result;
    if (!r.timestamp_failed and !r.revocation_failed) return w.showToast(tr("Document signed"));
    if (r.timestamp_failed) w.showToast(status.unstamped());
    if (r.revocation_failed) w.showToast(status.unrevoked());
}

/// Done with the window, which is closing unless `update_ui`; the threads finish alone
pub fn release(self: *Signing, update_ui: bool) void {
    const w = self.window orelse return;
    self.window = null;
    w.signing = null;
    if (!update_ui) {
        if (self.pending == null) _ = self.stop.set();
        return;
    }
    c.gtk_widget_set_sensitive(ui.cast(*c.GtkWidget, w.split_view), 1);
    w.progress.hide(self);
}

fn destroy(self: *Signing) void {
    // Its task has queued this, its last step
    if (self.future) |*f| f.await(self.io);
    if (self.signer) |s| signing.releaseSigner(s) else |_| {}
    self.job.deinit();
    if (self.url) |u| gpa.free(u);
    gpa.free(self.dest);
    gpa.destroy(self);
}
