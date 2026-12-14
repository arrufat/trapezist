//! Signing the window's document with a certificate, the card and the network kept off
//! the main thread: a thread asks the issuers, the main thread saves the copy beside its
//! place with a placeholder, a thread has the card sign it and the server timestamp it,
//! then moves it into place. The window is insensitive meanwhile, its banner able to stop
//! a reader or a server that hangs; stopped, or the document closed, the threads finish
//! on their own, and a stopped one leaves no file.
const Signing = @This();

const std = @import("std");
const Io = std.Io;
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
/// The copy saved and signed, moved to `dest` once done
work: [:0]u8,
/// Owned; null for no timestamp
url: ?[:0]u8,
own_file: bool,
thread: ?std.Thread = null,
signer: SignError!signing.Prepared = error.SignFailed,
result: Document.SignResult = .{ .obj = 0, .timestamp_failed = false, .revocation_failed = false },
/// The document holds the placeholder signature: it reloads if this goes no further
saved: bool = false,
/// Why signing the saved copy failed, if it did
failure: ?SignError = null,
/// Stopping and finishing race: only one of them happens
stage: std.atomic.Value(Stage) = .init(.working),
/// Set by Stop: what the threads wait on from the network is canceled
stop: signing.Stop,

const Stage = enum(u8) { working, stopped, committing };

const SignError = Document.SignError;

/// Sign `job` into `dest`; the job is now ours
pub fn start(job: *SignWithCertificate.Job, dest: [:0]const u8) void {
    const w = job.window;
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
    // Its own, as a stopped one may still be writing
    const work = try std.fmt.allocPrintSentinel(gpa, "{s}.{x}.tpz.tmp", .{ dest, c.g_random_int() }, 0);
    errdefer gpa.free(work);
    const url = if (settings.timestampServer()) |u| try gpa.dupeSentinel(u8, u, 0) else null;
    errdefer if (url) |u| gpa.free(u);
    self.* = .{
        .window = w,
        .job = job,
        .io = w.io,
        .stop = .init(w.io),
        .dest = dest_copy,
        .work = work,
        .url = url,
        .own_file = if (w.session.path) |p| std.mem.eql(u8, p, dest) else false,
    };
    try self.spawn(prepare);
    w.signing = self;
    c.gtk_widget_set_sensitive(ui.cast(*c.GtkWidget, w.split_view), 0);
    w.progress.show(self, tr("Signing"), &onStop);
}

fn spawn(self: *Signing, comptime f: fn (*Signing) void) !void {
    if (self.thread) |t| t.join();
    self.thread = try std.Thread.spawn(.{}, f, .{self});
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
    if (self.own_file) w.session.watch(null);
    self.result = doc.signPrepared(self.job.page, self.job.target, self.job.chosen.cert, signer, self.job.options(&text_buf), self.work) catch |err| {
        Io.Dir.deleteFileAbsolute(self.io, self.work) catch {};
        // It holds a signature that was never made, which saving would make
        if (err == error.SaveFailed) self.saved = true;
        self.restore(w);
        return self.fail(err);
    };
    self.saved = true;
    self.spawn(complete) catch {
        Io.Dir.deleteFileAbsolute(self.io, self.work) catch {};
        self.restore(w);
        return self.fail(error.SignFailed);
    };
}

/// On a thread: the saved copy signed, timestamped, and moved into place unless stopped
fn complete(self: *Signing) void {
    const signer = self.signer catch unreachable;
    if (self.stop.run(Document.completeSignatureFile, .{ gpa, .{ .io = self.io }, self.work, self.result.slot, signer, self.url })) |unstamped| {
        self.result.timestamp_failed = unstamped;
    } else |err| self.failure = err;
    const moved = self.failure == null and self.stage.cmpxchgStrong(.working, .committing, .acq_rel, .acquire) == null and
        if (Io.Dir.renameAbsolute(self.work, self.dest, self.io)) true else |_| blk: {
            self.failure = error.SaveFailed;
            break :blk false;
        };
    if (!moved) Io.Dir.deleteFileAbsolute(self.io, self.work) catch {};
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
    if (self.stage.cmpxchgStrong(.working, .stopped, .acq_rel, .acquire) != null) return;
    self.stop.set();
    const w = self.window orelse return;
    self.release(true);
    self.restore(w);
    w.showToast(tr("Signing stopped"));
}

/// The document as before signing: without the placeholder, watched again
fn restore(self: *Signing, w: *Window) void {
    if (self.saved) w.session.reload() else if (self.own_file) w.session.watch(w.session.path);
}

fn fail(self: *Signing, err: SignError) void {
    const w = self.window.?;
    self.release(true);
    w.showDocError(switch (err) {
        error.WouldBreakSignatures => tr("This document can only be saved whole, which would break its signatures"),
        error.SaveFailed => tr("Couldn't save the signed copy"),
        error.Revoked => tr("The certificate was revoked by its issuer, so it can't sign"),
        error.SignFailed, error.NotPdf, error.OutOfMemory => tr("Couldn't sign the document"),
    });
    self.destroy();
}

/// The signed copy opened, in its signed state, and what went without said
fn finish(self: *Signing) void {
    const w = self.window.?;
    self.release(true);
    defer self.destroy();
    if (w.doc == null or w.doc != self.job.doc) return;
    w.session.openCopy(self.dest);
    const r = self.result;
    if (!r.timestamp_failed and !r.revocation_failed) return w.showToast(tr("Document signed"));
    if (r.timestamp_failed) w.showToast(status.unstamped());
    if (r.revocation_failed) w.showToast(status.unrevoked());
}

/// The document is closing, with its window unless `update_ui`: the threads finish alone
pub fn detach(self: *Signing, update_ui: bool) void {
    self.release(update_ui);
}

fn release(self: *Signing, update_ui: bool) void {
    const w = self.window orelse return;
    self.window = null;
    w.signing = null;
    if (!update_ui) return;
    c.gtk_widget_set_sensitive(ui.cast(*c.GtkWidget, w.split_view), 1);
    w.progress.hide(self);
}

fn destroy(self: *Signing) void {
    // Its thread has queued this, its last step
    if (self.thread) |t| t.join();
    if (self.signer) |s| signing.releaseSigner(s) else |_| {}
    self.job.deinit();
    if (self.url) |u| gpa.free(u);
    gpa.free(self.dest);
    gpa.free(self.work);
    gpa.destroy(self);
}
