//! Tool pipeline runner: source password unlocking, destination selection, `async.Task(Job)`
//! execution, progress updates, cancellation, and completion toasts.
const Runner = @This();

const std = @import("std");
const c = @import("c");

const Document = @import("core").Document;
const Job = @import("Job.zig");
const Tools = @import("../Tools.zig");
const Window = @import("../../Window.zig");
const dialogs = @import("../../dialogs.zig");
const tools = @import("../../tools.zig");
const signature_status = @import("../../signatures/status.zig");
const async = @import("../../async.zig");
const ui = @import("../../ui.zig");
const i18n = @import("../../i18n.zig");
const tr = i18n.tr;
const cast = ui.cast;

const JobTask = async.Task(Job);
const gpa = std.heap.c_allocator;

unlocking: usize = 0,
after_unlock: *const fn (*Tools) void = noop,
task: ?*JobTask = null,

fn noop(_: *Tools) void {}

fn owner(self: *Runner) *Tools {
    return @alignCast(@fieldParentPtr("runner", self));
}

pub fn running(self: *const Runner) bool {
    return self.task != null;
}

/// Cancel and wait for any active tool job before teardown.
pub fn deinit(self: *Runner) void {
    if (self.task) |t| {
        self.task = null;
        _ = t.state().stop.set();
        t.cancelAndWait();
        self.owner().window().progress.hide(self);
    }
}

/// Prompt for passwords of all locked sources in sequence, then invoke `then`.
pub fn unlockSources(self: *Runner, then: *const fn (*Tools) void) void {
    self.after_unlock = then;
    self.unlockFrom(0);
}

fn unlockFrom(self: *Runner, index: usize) void {
    const t = self.owner();
    for (t.sources.items[index..], t.passwords.items[index..], index..) |path, pw, i| {
        if (pw.len > 0 or !needsPassword(t.window().io, path)) continue;
        self.unlocking = i;
        var buf: [256]u8 = undefined;
        const body = i18n.print(&buf, tr("Enter the password to open %s."), .{ui.basename(path).ptr});
        return dialogs.promptPassword(t.parent(), body.ptr, Runner, self, onSourcePassword);
    }
    self.after_unlock(t);
}

fn needsPassword(io: std.Io, path: [:0]const u8) bool {
    const ctx = Document.Files.newContext(io) orelse return false;
    defer Document.freeContext(ctx);
    const info = Document.Files.inspect(ctx, path) orelse return false;
    return info.needs_password;
}

fn onSourcePassword(self: *Runner, pw: [:0]const u8) void {
    const t = self.owner();
    const index = self.unlocking;
    const ctx = Document.Files.newContext(t.window().io) orelse return t.forget();
    defer Document.freeContext(ctx);
    _ = Document.Files.pageCount(ctx, .{ .from = .{ .path = t.sources.items[index] }, .password = pw }) catch {
        t.forget();
        return t.window().showToast(tr("Incorrect password"));
    };
    t.passwords.items[index].set(pw);
    self.unlockFrom(index + 1);
}

/// Ask for an output folder (when `many`) or file save path (defaulting to `name`).
pub fn askDest(self: *Runner, title: [*:0]const u8, many: bool, name: [:0]const u8) void {
    const t = self.owner();
    if (many) return dialogs.showFolderDialog(t.parentWindow(), tr("Choose Output Folder"), Runner, self, onDest);
    const files: dialogs.Files = switch (t.pending) {
        .export_files => |ex| tools.convert.files(ex.opts.format),
        else => .pdf,
    };
    dialogs.showSaveDialog(t.parentWindow(), dialogs.fileDialog(title, files), name.ptr, Runner, self, onDest);
}

/// Ask for a PDF destination derived from the last source's stem and `suffix`.
pub fn askPdfDest(self: *Runner, title: [*:0]const u8, suffix: []const u8, many: bool) void {
    const t = self.owner();
    var name_buf: [256]u8 = undefined;
    const last = t.sources.items[t.sources.items.len - 1];
    const name = std.fmt.bufPrintSentinel(&name_buf, "{s}-{s}.pdf", .{ Tools.stem(last), suffix }, 0) catch "document.pdf";
    self.askDest(title, many, name);
}

fn onDest(self: *Runner, dest: [:0]const u8) void {
    const t = self.owner();
    if (t.pending.readsDocument() and !t.saveFirst()) return t.forget();
    self.start(t.pending, dest);
}

fn start(self: *Runner, task: Job.Task, dest: [:0]const u8) void {
    const t = self.owner();
    self.startJob(task, dest) catch |err| {
        std.log.err("couldn't start the tool: {s}", .{@errorName(err)});
        t.forget();
        t.window().showToast(tr("Couldn't run the tool"));
    };
}

fn startJob(self: *Runner, task: Job.Task, dest: [:0]const u8) !void {
    const t = self.owner();
    const w = t.window();
    const a = w.allocator;
    const ctx = Document.Files.newContext(w.io) orelse return error.OutOfMemory;
    errdefer Document.freeContext(ctx);
    const dest_copy = try a.dupeSentinel(u8, dest, 0);
    errdefer a.free(dest_copy);
    const sources = try t.sources.toOwnedSlice(a);
    errdefer t.sources = .fromOwnedSlice(sources);
    const passwords = try t.passwords.toOwnedSlice(a);
    errdefer t.passwords = .fromOwnedSlice(passwords);
    if (t.owner.len > 0) passwords[0] = t.owner;

    const n = sources.len;
    const n_c: c_int = @intCast(n);
    var title_buf: [128]u8 = undefined;
    const title: [*:0]const u8 = switch (task) {
        .rewrite => |rw| if (n == 1)
            tr(rw.kind.texts().progress)
        else
            i18n.print(&title_buf, rw.kind.texts().progress_many.tr(n), .{n_c}),
        .merge => tr("Merging PDFs…"),
        .split => tr("Splitting PDF…"),
        .compare => tr("Comparing PDFs…"),
        .recognize => if (n == 1)
            tr("Recognizing text…")
        else
            i18n.print(&title_buf, i18n.trn("Recognizing text in %d PDF…", "Recognizing text in %d PDFs…", n), .{n_c}),
        .remove_recognized => if (n == 1)
            tr("Removing recognized text…")
        else
            i18n.print(&title_buf, i18n.trn("Removing recognized text from %d PDF…", "Removing recognized text from %d PDFs…", n), .{n_c}),
        .sign => if (n == 1)
            tr("Signing…")
        else
            i18n.print(&title_buf, i18n.trn("Signing %d PDF…", "Signing %d PDFs…", n), .{n_c}),
        .export_files => if (n == 1)
            tr("Exporting…")
        else
            i18n.print(&title_buf, i18n.trn("Exporting %d document…", "Exporting %d documents…", n), .{n_c}),
    };

    const recognizing_many = task == .recognize and n > 1;
    const job: Job = .{
        .owner = t,
        .allocator = a,
        .io = w.io,
        .stop = .init(w.io),
        .ctx = ctx,
        .task = task,
        .sources = sources,
        .dest = dest_copy,
        .passwords = passwords,
        .before = if (n == 1) ui.fileSize(w.io, sources[0]) else null,
    };
    self.task = try JobTask.start(gpa, w.io, job, .{
        .work = Job.run,
        .on_done = onJobDone,
        .on_progress = if (recognizing_many) onJobProgress else null,
        .progress_ms = 300,
        .deinit = Job.deinit,
    });
    t.pending = .merge;
    w.syncToolActions();
    w.progress.show(self, title, if (task.cancelable()) &onStopJob else null);
    if (t.from_doc) w.tab.session.watch(null);
}

fn onStopJob(data: *anyopaque) void {
    const self = cast(*Runner, data);
    const task = self.task orelse return;
    const t = self.owner();
    const w = t.window();
    const job = task.state();
    const msg: [*:0]const u8 = switch (job.task) {
        .recognize => tr("Stopped recognizing text"),
        .compare => tr("Stopped comparing"),
        .sign => tr("Signing stopped"),
        else => unreachable,
    };
    _ = job.stop.set();
    self.task = null;
    task.cancel();
    w.progress.hide(self);
    if (t.from_doc) w.tab.session.watch(w.tab.session.path);
    t.forget();
    w.syncToolActions();
    w.showToast(msg);
}

fn onJobProgress(job: *Job) void {
    const n = job.sources.len;
    const done = job.done.load(.acquire);
    if (job.last_done == done) return;
    job.last_done = done;
    var buf: [128]u8 = undefined;
    const msg = i18n.print(&buf, tr("Recognizing text in PDF %d of %d…"), .{ @as(c_int, @intCast(@min(done + 1, n))), @as(c_int, @intCast(n)) });
    job.owner.window().progress.update(&job.owner.runner, msg.ptr, .{ .done = done, .total = n });
}

fn onJobDone(job: *Job) void {
    const t = job.owner;
    const self = &t.runner;
    const w = t.window();
    self.task = null;
    w.progress.hide(self);
    defer {
        t.forget();
        w.syncToolActions();
    }

    const session = &w.tab.session;
    if (t.from_doc) session.watch(session.path);
    const same = t.from_doc and if (session.path) |p| std.mem.eql(u8, p, job.sources[0]) else false;

    if (job.succeeded == 0 and job.skipped == 0) {
        if (job.reason()) |r| std.log.warn("task failed: {s}", .{r});
        if (job.task == .compare) {
            if (job.compare_err) |err| if (Tools.compareErrorMessage(err)) |msg| return w.showToast(msg);
        } else if (job.task == .sign) {
            if (job.sign_err) |err| switch (err) {
                error.Revoked, error.WouldBreakSignatures => |se| return w.showToast(signature_status.signErrorMessage(se).ptr),
                else => {},
            };
        }
        return w.showToast(tr("Couldn't write the file"));
    }

    var buf: [512]u8 = undefined;
    const name = ui.basename(job.dest).ptr;
    const n = job.sources.len;
    const n_c: c_int = @intCast(n);
    const ok_c: c_int = @intCast(job.succeeded);
    switch (job.task) {
        .rewrite => |rw| {
            if (n > 1) return toastWritten(w, job, if (job.failed > 0)
                i18n.print(&buf, rw.kind.texts().done_some.tr(n), .{ ok_c, n_c })
            else
                i18n.print(&buf, rw.kind.texts().done_all.tr(job.succeeded), .{ ok_c, name }), .folder);
            if (same) switch (rw.kind) {
                .protect => {
                    var new = t.secrets.user;
                    defer new.clear();
                    session.openUnlocked(job.dest, new.nonEmpty());
                },
                .unprotect => session.openUnlocked(job.dest, null),
                else => session.openCopy(job.dest),
            };
            const opened: ?Window.Written = if (same) null else .document;
            if (rw.kind == .compress) return toastWritten(w, job, compressedSizes(&buf, job.before, ui.fileSize(w.io, job.dest)), opened);
            toastWritten(w, job, tr(rw.kind.texts().done), opened);
        },
        .merge => toastWritten(w, job, i18n.print(&buf, i18n.trn("Merged %d PDF into %s", "Merged %d PDFs into %s", job.succeeded), .{ ok_c, name }), .document),
        .split => |sp| if (sp.opts.mode == .range)
            toastWritten(w, job, i18n.print(&buf, tr("Saved %s"), .{name}), .document)
        else
            toastWritten(w, job, i18n.print(&buf, i18n.trn("Created %d PDF in %s", "Created %d PDFs in %s", job.succeeded), .{ ok_c, name }), .folder),
        .compare => {
            if (w.comparing.active()) return w.showToast(i18n.print(&buf, tr("Saved %s"), .{name}));
            if (job.compare_summary.identical()) {
                const names = .{ ui.basename(job.sources[0]).ptr, ui.basename(job.sources[1]).ptr };
                // Translators: the old file's name, then the new one's
                const body = i18n.print(&buf, tr("The text of “%s” and “%s” is the same. No report was saved."), names);
                return dialogs.showMessage(t.parent(), tr("No Differences"), body.ptr);
            }
            const new_win = if (w.doc != null) w.tabs.newWindow() else null;
            const target = new_win orelse w;
            target.tab.session.open(job.dest);
            if (new_win) |nw| nw.reveal();
            const total = job.compare_summary.totalChanges();
            if (total == 0) {
                target.showToast(tr("No differences in the text"));
            } else {
                target.showToast(i18n.print(&buf, i18n.trn("Found %d change", "Found %d changes", total), .{@as(c_int, @intCast(total))}));
            }
        },
        .recognize => toastWritten(w, job, if (job.failed > 0)
            i18n.print(&buf, i18n.trn("Recognized text in %d of %d PDF", "Recognized text in %d of %d PDFs", n), .{ ok_c, n_c })
        else if (n == 1)
            i18n.print(&buf, tr("Saved %s"), .{name})
        else
            i18n.print(&buf, i18n.trn("Recognized text in %d PDF in %s", "Recognized text in %d PDFs in %s", job.succeeded), .{ ok_c, name }), copies(n)),
        .remove_recognized => toastWritten(w, job, if (job.failed > 0)
            i18n.print(&buf, i18n.trn("Removed recognized text from %d of %d PDF", "Removed recognized text from %d of %d PDFs", n), .{ ok_c, n_c })
        else if (n == 1)
            i18n.print(&buf, tr("Saved %s"), .{name})
        else
            i18n.print(&buf, i18n.trn("Removed recognized text from %d PDF in %s", "Removed recognized text from %d PDFs in %s", job.succeeded), .{ ok_c, name }), copies(n)),
        .sign => {
            if (job.unstamped > 0) w.showToast(signature_status.unstamped());
            if (job.unrevoked > 0) w.showToast(signature_status.unrevoked());
            if (job.skipped > 0) {
                const skipped_c: c_int = @intCast(job.skipped);
                w.showToast(i18n.print(&buf, i18n.trn("Skipped %d PDF signed with this certificate already", "Skipped %d PDFs signed with this certificate already", job.skipped), .{skipped_c}));
            }
            if (job.failed > 0) return w.showToast(i18n.print(&buf, i18n.trn("Signed %d of %d PDF", "Signed %d of %d PDFs", n), .{ ok_c, n_c }));
            if (n > 1) return if (job.succeeded > 0) toastWritten(w, job, i18n.print(&buf, i18n.trn("Signed %d PDF in %s", "Signed %d PDFs in %s", job.succeeded), .{ ok_c, name }), .folder);
            if (!same) return toastWritten(w, job, i18n.print(&buf, tr("Signed %s"), .{name}), .document);
            session.openCopy(job.dest);
            w.showToast(tr("Document signed"));
        },
        .export_files => |ex| if (n == 1 and !ex.opts.format.perPage())
            toastWritten(w, job, i18n.print(&buf, tr("Exported %s"), .{name}), .file)
        else
            toastWritten(w, job, if (job.failed > 0)
                i18n.print(&buf, i18n.trn("Exported %d of %d document", "Exported %d of %d documents", n), .{ ok_c, n_c })
            else if (n == 1)
                i18n.print(&buf, tr("Exported images to %s"), .{name})
            else
                i18n.print(&buf, i18n.trn("Exported %d document to %s", "Exported %d documents to %s", job.succeeded), .{ ok_c, name }), .folder),
    }
}

fn toastWritten(w: *Window, job: *const Job, msg: [*:0]const u8, what: ?Window.Written) void {
    const kind = what orelse return w.showToast(msg);
    if (job.succeeded == 0) return w.showToast(msg);
    w.showWrittenToast(msg, job.dest, kind);
}

fn copies(n: usize) Window.Written {
    return if (n > 1) .folder else .document;
}

fn compressedSizes(buf: []u8, before: ?u64, after_size: ?u64) [*:0]const u8 {
    const after = after_size orelse return tr("Compressed PDF");
    const after_text = c.g_format_size(after);
    defer c.g_free(after_text);
    const b = before orelse 0;
    if (after < b) {
        const before_text = c.g_format_size(b);
        defer c.g_free(before_text);
        const pct: c_int = @intCast(100 - after * 100 / b);
        // Translators: the sizes before and after, then how much smaller in percent
        return i18n.print(buf, tr("Compressed from %s to %s, %d%% smaller"), .{ before_text, after_text, pct }).ptr;
    } else if (b > 0)
        return tr("Couldn't make it smaller")
    else
        return i18n.print(buf, tr("Compressed to %s"), .{after_text}).ptr;
}
