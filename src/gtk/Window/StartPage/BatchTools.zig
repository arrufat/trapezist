//! Runs PDF tools (merge, split, compress, flatten, protect, repair) on files on disk
//! from the start page, singly or in batch, on a background thread.
const BatchTools = @This();

const std = @import("std");
const c = @import("c");

const Document = @import("core").Document;
const mupdf = @import("core").mupdf;
const page_ranges = @import("core").page_ranges;
const Window = @import("../../Window.zig");
const StartPage = @import("../StartPage.zig");
const Tools = @import("../Tools.zig");
const dialogs = @import("../../dialogs.zig");
const tools = @import("../../tools.zig");
const ui = @import("../../ui.zig");
const cast = ui.cast;

pub const RewriteKind = Tools.Kind;

fn progressVerb(k: RewriteKind) []const u8 {
    return switch (k) {
        .compress => "Compressing",
        .flatten => "Flattening",
        .protect => "Protecting",
        .unprotect => "Removing password from",
        .repair => "Repairing",
    };
}

fn doneVerb(k: RewriteKind) []const u8 {
    return switch (k) {
        .compress => "Compressed",
        .flatten => "Flattened",
        .protect => "Protected",
        .unprotect => "Unlocked",
        .repair => "Repaired",
    };
}

fn openTitle(k: RewriteKind) [*:0]const u8 {
    return switch (k) {
        .compress => "Choose PDFs to Compress",
        .flatten => "Choose PDFs to Flatten",
        .protect => "Choose PDFs to Protect",
        .unprotect => "Choose PDFs to Unlock",
        .repair => "Choose PDFs to Repair",
    };
}

rewrite_kind: RewriteKind = .compress,
rewrite_opts: Document.RewriteOptions = .{},
secrets: tools.password.Options = .{},
unlock_password: tools.password.Secret = .{},
split_opts: tools.split.Options = .{},
split_page_count: usize = 0,
export_opts: tools.convert.Options = .{},
export_page_count: usize = 1,
/// Owned source paths queued for the current operation
sources: std.ArrayList([:0]u8) = .empty,
job: ?*Job = null,

fn startPage(self: *BatchTools) *StartPage {
    return @alignCast(@fieldParentPtr("batch", self));
}

fn window(self: *BatchTools) *Window {
    return self.startPage().window();
}

fn parentWidget(self: *BatchTools) *c.GtkWidget {
    return cast(*c.GtkWidget, self.window().window);
}

fn parentWindow(self: *BatchTools) *c.GtkWindow {
    return cast(*c.GtkWindow, self.window().window);
}

pub fn deinit(self: *BatchTools) void {
    if (self.job) |job| {
        job.thread.join();
        const idle = job.idle.load(.acquire);
        if (idle != 0) _ = c.g_source_remove(idle);
        self.endJob(job);
    }
    self.clearPending();
}

fn clearPending(self: *BatchTools) void {
    const a = self.window().allocator;
    for (self.sources.items) |p| a.free(p);
    self.sources.deinit(a);
    self.sources = .empty;
    self.secrets.clear();
    self.unlock_password.clear();
    self.rewrite_opts = .{};
}

fn ready(self: *BatchTools) bool {
    if (self.job != null) {
        self.window().showToast("Wait for the current task to finish");
        return false;
    }
    return true;
}

fn setSources(self: *BatchTools, paths: []const [:0]const u8) bool {
    const a = self.window().allocator;
    for (self.sources.items) |p| a.free(p);
    self.sources.clearRetainingCapacity();
    for (paths) |p| {
        const dup = a.dupeSentinel(u8, p, 0) catch return false;
        self.sources.append(a, dup) catch {
            a.free(dup);
            return false;
        };
    }
    return self.sources.items.len > 0;
}

// ---- Merge ----

pub fn merge(self: *BatchTools, initial_paths: []const [:0]const u8) void {
    if (!self.ready()) return;
    self.clearPending();
    tools.merge.show(self.window().allocator, self.parentWidget(), initial_paths, BatchTools, self, onMergeChosen);
}

fn onMergeChosen(self: *BatchTools, opts: tools.merge.Options) void {
    if (opts.paths.len < 2) return self.clearPending();
    if (!self.setSources(opts.paths)) return self.clearPending();
    dialogs.showSaveDialog(self.parentWindow(), dialogs.fileDialog("Save Merged PDF", .pdf), "merged.pdf", BatchTools, self, onMergeDest);
}

fn onMergeDest(self: *BatchTools, dest: [:0]const u8) void {
    if (dest.len == 0 or self.sources.items.len < 2) return self.clearPending();
    self.startJob(.{ .merge = {} }, dest) catch {
        self.clearPending();
        self.window().showToast("Couldn't start merge");
    };
}

// ---- Split ----

/// `password` opens `path`, as the open document's does
pub fn split(self: *BatchTools, path: ?[:0]const u8, password: ?[:0]const u8) void {
    if (!self.ready()) return;
    self.clearPending();
    if (password) |pw| self.unlock_password.set(pw);
    if (path) |p| {
        self.openSplitDialog(p);
    } else {
        dialogs.showOpenDialog(self.parentWindow(), dialogs.fileDialog("Choose PDF to Split", .pdf), BatchTools, self, openSplitDialog);
    }
}

fn openSplitDialog(self: *BatchTools, path: [:0]const u8) void {
    const ctx = Document.newContext() orelse return self.window().showToast("Couldn't open the PDF");
    defer Document.freeContext(ctx);
    const pw: ?[:0]const u8 = if (self.unlock_password.len > 0) self.unlock_password.slice() else null;
    const count = Document.pageCountOfFile(ctx, path, pw) catch {
        self.clearPending();
        return self.window().showToast("Couldn't read the PDF (it may be password-protected)");
    };
    if (count == 0) {
        self.clearPending();
        return self.window().showToast("The PDF has no pages");
    }
    if (!self.setSources(&.{path})) return self.clearPending();
    self.split_page_count = count;
    const base = ui.basename(path);
    tools.split.show(self.window().allocator, self.parentWidget(), base.ptr, count, BatchTools, self, onSplitChosen);
}

fn onSplitChosen(self: *BatchTools, opts: tools.split.Options) void {
    if (self.sources.items.len == 0) return self.clearPending();
    self.split_opts = opts;
    if (opts.mode == .range) {
        var name_buf: [256]u8 = undefined;
        const stem = std.Io.Dir.path.stem(self.sources.items[0]);
        const name = std.fmt.bufPrintSentinel(&name_buf, "{s}-pages.pdf", .{stem}, 0) catch "pages.pdf";
        dialogs.showSaveDialog(self.parentWindow(), dialogs.fileDialog("Save Extracted Pages", .pdf), name.ptr, BatchTools, self, onSplitDest);
    } else {
        dialogs.showFolderDialog(self.parentWindow(), "Choose Output Folder", BatchTools, self, onSplitDest);
    }
}

fn onSplitDest(self: *BatchTools, dest: [:0]const u8) void {
    if (dest.len == 0 or self.sources.items.len == 0) return self.clearPending();
    self.startJob(.{ .split = .{ .opts = self.split_opts, .page_count = self.split_page_count } }, dest) catch {
        self.clearPending();
        self.window().showToast("Couldn't start split");
    };
}

// ---- Rewrite tools (Compress, Flatten, Protect, Repair) ----

pub fn rewrite(self: *BatchTools, kind: RewriteKind, paths: []const [:0]const u8) void {
    if (!self.ready()) return;
    self.clearPending();
    self.rewrite_kind = kind;
    if (paths.len > 0) {
        if (!self.setSources(paths)) return self.clearPending();
        self.showRewriteDialog();
    } else {
        dialogs.showOpenMultipleDialog(self.parentWindow(), dialogs.fileDialog(openTitle(kind), .pdf), BatchTools, self, onRewriteFilesChosen);
    }
}

fn onRewriteFilesChosen(self: *BatchTools, paths: []const [:0]const u8) void {
    if (paths.len == 0) return self.clearPending();
    if (!self.setSources(paths)) return self.clearPending();
    self.showRewriteDialog();
}

fn showRewriteDialog(self: *BatchTools) void {
    const a = self.window().allocator;
    const p = self.parentWidget();
    switch (self.rewrite_kind) {
        .compress => tools.compress.show(a, p, false, BatchTools, self, onCompressChosen),
        .flatten => tools.flatten.show(a, p, false, BatchTools, self, onFlattenChosen),
        .protect => tools.password.show(a, p, false, BatchTools, self, onProtectChosen),
        .unprotect => self.promptUnlockIfNeeded(),
        .repair => tools.repair.show(a, p, false, false, BatchTools, self, onRepairChosen),
    }
}

fn promptUnlockIfNeeded(self: *BatchTools) void {
    if (self.sources.items.len == 1) {
        const path = self.sources.items[0];
        if (Document.newContext()) |ctx| {
            defer Document.freeContext(ctx);
            if (Document.inspectFile(ctx, path)) |info| {
                if (info.needs_password) {
                    return dialogs.promptPassword(self.parentWidget(), "Enter the password to remove protection", BatchTools, self, onUnlockPassword);
                }
            }
        }
    }
    self.chooseRewriteDest(.{ .encryption = .remove });
}

fn onUnlockPassword(self: *BatchTools, pw: [:0]const u8) void {
    self.unlock_password.set(pw);
    self.chooseRewriteDest(.{ .encryption = .remove });
}

fn onCompressChosen(self: *BatchTools, opts: tools.compress.Options) void {
    self.chooseRewriteDest(.{ .compress = opts });
}

fn onFlattenChosen(self: *BatchTools, opts: tools.flatten.Options) void {
    self.chooseRewriteDest(.{ .bake_annots = opts.annotations, .bake_widgets = opts.form_fields });
}

fn onProtectChosen(self: *BatchTools, opts: tools.password.Options) void {
    self.secrets = opts;
    self.chooseRewriteDest(.{ .encryption = .{ .protect = .{
        .user_password = self.secrets.user.slice(),
        .owner_password = self.secrets.owner.slice(),
        .allow = self.secrets.allow,
    } } });
}

fn onRepairChosen(self: *BatchTools, opts: tools.repair.Options) void {
    self.chooseRewriteDest(.{ .redraw_fields = opts.redraw_fields });
}

fn chooseRewriteDest(self: *BatchTools, opts: Document.RewriteOptions) void {
    if (self.sources.items.len == 0) return self.clearPending();
    self.rewrite_opts = opts;
    if (self.sources.items.len == 1) {
        var name_buf: [256]u8 = undefined;
        const stem = std.Io.Dir.path.stem(self.sources.items[0]);
        const name = std.fmt.bufPrintSentinel(&name_buf, "{s}-{s}.pdf", .{ stem, self.rewrite_kind.suffix() }, 0) catch "document.pdf";
        dialogs.showSaveDialog(self.parentWindow(), dialogs.fileDialog(self.rewrite_kind.title(), .pdf), name.ptr, BatchTools, self, onRewriteDest);
    } else {
        dialogs.showFolderDialog(self.parentWindow(), "Choose Output Folder", BatchTools, self, onRewriteDest);
    }
}

fn onRewriteDest(self: *BatchTools, dest: [:0]const u8) void {
    if (dest.len == 0 or self.sources.items.len == 0) return self.clearPending();
    self.startJob(.{ .rewrite = .{ .kind = self.rewrite_kind, .opts = self.rewrite_opts } }, dest) catch {
        self.clearPending();
        self.window().showToast("Couldn't start PDF task");
    };
}

// ---- Export ----

pub fn exportDocs(self: *BatchTools, paths: []const [:0]const u8) void {
    if (!self.ready()) return;
    self.clearPending();
    if (paths.len > 0) {
        if (!self.setSources(paths)) return self.clearPending();
        self.showExportDialog();
    } else {
        dialogs.showOpenMultipleDialog(self.parentWindow(), dialogs.fileDialog("Choose Documents to Export", .documents), BatchTools, self, onExportFilesChosen);
    }
}

fn onExportFilesChosen(self: *BatchTools, paths: []const [:0]const u8) void {
    if (paths.len == 0) return self.clearPending();
    if (!self.setSources(paths)) return self.clearPending();
    self.showExportDialog();
}

fn showExportDialog(self: *BatchTools) void {
    var own: ?tools.convert.Format = null;
    self.export_page_count = 1;
    if (self.sources.items.len == 1) {
        const path = self.sources.items[0];
        if (Document.newContext()) |ctx| {
            defer Document.freeContext(ctx);
            if (Document.inspectFile(ctx, path)) |info| {
                if (info.is_pdf) own = .pdf;
                if (info.page_count) |pc| if (pc > 0) {
                    self.export_page_count = pc;
                };
            }
        }
    }
    tools.convert.show(self.window().allocator, self.parentWidget(), own, self.export_page_count, null, BatchTools, self, onExportChosen);
}

fn onExportChosen(self: *BatchTools, opts: tools.convert.Options) void {
    if (self.sources.items.len == 0) return self.clearPending();
    self.export_opts = opts;
    if (opts.format == .png or self.sources.items.len > 1) {
        dialogs.showFolderDialog(self.parentWindow(), "Choose Output Folder", BatchTools, self, onExportDest);
    } else {
        var name_buf: [256]u8 = undefined;
        const stem = std.Io.Dir.path.stem(self.sources.items[0]);
        const name = std.fmt.bufPrintSentinel(&name_buf, "{s}.{s}", .{ stem, opts.format.extension() }, 0) catch "document";
        dialogs.showSaveDialog(self.parentWindow(), dialogs.fileDialog("Export", opts.format.files()), name.ptr, BatchTools, self, onExportDest);
    }
}

fn onExportDest(self: *BatchTools, dest: [:0]const u8) void {
    if (dest.len == 0 or self.sources.items.len == 0) return self.clearPending();
    self.startJob(.{ .export_doc = .{ .opts = self.export_opts, .page_count = self.export_page_count } }, dest) catch {
        self.clearPending();
        self.window().showToast("Couldn't start export");
    };
}

// ---- Background Job ----

const Task = union(enum) {
    merge: void,
    split: struct { opts: tools.split.Options, page_count: usize },
    rewrite: struct { kind: RewriteKind, opts: Document.RewriteOptions },
    export_doc: struct { opts: tools.convert.Options, page_count: usize },
};

const Job = struct {
    batch: *BatchTools,
    allocator: std.mem.Allocator,
    io: std.Io,
    thread: std.Thread = undefined,
    ctx: *mupdf.Ctx,
    task: Task,
    sources: [][:0]u8,
    dest: [:0]u8,
    password: tools.password.Secret = .{},
    /// The one source's size, before it may be written over
    before: ?u64 = null,
    toast: *c.AdwToast,
    succeeded: usize = 0,
    failed: usize = 0,
    created: usize = 0,
    message: [256]u8 = @splat(0),
    idle: std.atomic.Value(c_uint) = .init(0),

    fn run(job: *Job) void {
        switch (job.task) {
            .merge => job.runMerge(),
            .split => |sp| job.runSplit(sp.opts, sp.page_count),
            .rewrite => |rw| job.runRewrite(rw.kind, rw.opts),
            .export_doc => |ex| job.runExport(ex.opts, ex.page_count),
        }
        job.idle.store(c.g_idle_add_once(&onJobDone, job), .release);
    }

    fn setError(job: *Job) void {
        const msg = mupdf.caughtMessage(job.ctx);
        const n = @min(msg.len, job.message.len - 1);
        @memcpy(job.message[0..n], msg[0..n]);
    }

    /// `dest` with a suffix, for writing before moving it into place; owned
    fn tmpFor(job: *Job, dest: [:0]const u8) ?[:0]u8 {
        return std.mem.concatWithSentinel(job.allocator, u8, &.{ dest, ".tpz.tmp" }, 0) catch null;
    }

    /// Moves `tmp` to `dest` once `written`, or removes it
    fn commit(job: *Job, tmp: [:0]const u8, dest: [:0]const u8, written: anyerror!void) bool {
        written catch {
            job.setError();
            std.Io.Dir.deleteFileAbsolute(job.io, tmp) catch {};
            return false;
        };
        std.Io.Dir.renameAbsolute(tmp, dest, job.io) catch {
            std.Io.Dir.deleteFileAbsolute(job.io, tmp) catch {};
            return false;
        };
        return true;
    }

    /// Counts one output file
    fn tally(job: *Job, ok: bool) void {
        if (ok) {
            job.succeeded += 1;
            job.created += 1;
        } else job.failed += 1;
    }

    fn runMerge(job: *Job) void {
        const ptrs = job.allocator.alloc([*:0]const u8, job.sources.len) catch {
            job.failed = 1;
            return;
        };
        defer job.allocator.free(ptrs);
        for (job.sources, ptrs) |s, *p| p.* = s.ptr;

        const tmp = job.tmpFor(job.dest) orelse {
            job.failed = 1;
            return;
        };
        defer job.allocator.free(tmp);
        if (!job.commit(tmp, job.dest, Document.mergeFiles(job.ctx, ptrs, tmp))) {
            job.failed = 1;
            return;
        }
        job.succeeded = job.sources.len;
        job.created = 1;
    }

    fn runSplit(job: *Job, opts: tools.split.Options, page_count: usize) void {
        const src = job.sources[0];
        const pw: ?[:0]const u8 = if (job.password.len > 0) job.password.slice() else null;
        switch (opts.mode) {
            .range => {
                const pages = (page_ranges.parse(job.allocator, opts.rangeText(), page_count) catch null) orelse {
                    job.failed = 1;
                    return;
                };
                defer job.allocator.free(pages);
                const tmp = job.tmpFor(job.dest) orelse return job.tally(false);
                defer job.allocator.free(tmp);
                job.tally(job.commit(tmp, job.dest, Document.extractPagesFromFile(job.allocator, job.ctx, src, pw, pages, tmp)));
            },
            .every_n, .each_page => {
                const step: usize = if (opts.mode == .each_page) 1 else @max(opts.every_n, 1);
                const stem = std.Io.Dir.path.stem(src);
                const total_parts = (page_count + step - 1) / step;
                const digits = std.math.log10_int(@max(total_parts, 1)) + 1;
                const label = if (opts.mode == .each_page) "page" else "part";
                var part: usize = 0;
                var start: usize = 0;
                while (start < page_count) : ({
                    start += step;
                    part += 1;
                }) {
                    const end = @min(start + step, page_count);
                    const pages = job.allocator.alloc(usize, end - start) catch {
                        job.failed += 1;
                        continue;
                    };
                    defer job.allocator.free(pages);
                    for (pages, 0..) |*p, i| p.* = start + i;

                    var out_buf: [std.fs.max_path_bytes]u8 = undefined;
                    const out_path = std.fmt.bufPrintSentinel(&out_buf, "{s}/{s}-{s}-{d:0>[4]}.pdf", .{ job.dest, stem, label, part + 1, digits }, 0) catch {
                        job.failed += 1;
                        continue;
                    };
                    Document.extractPagesFromFile(job.allocator, job.ctx, src, pw, pages, out_path) catch {
                        job.failed += 1;
                        job.setError();
                        continue;
                    };
                    job.tally(true);
                }
            },
        }
    }

    /// One file to `dest`, or several into the folder `dest`
    fn runRewrite(job: *Job, kind: RewriteKind, opts: Document.RewriteOptions) void {
        const pw: ?[:0]const u8 = if (job.password.len > 0) job.password.slice() else null;
        for (job.sources) |src| {
            var out_buf: [std.fs.max_path_bytes]u8 = undefined;
            const out_path = if (job.sources.len == 1) job.dest else std.fmt.bufPrintSentinel(&out_buf, "{s}/{s}-{s}.pdf", .{ job.dest, std.Io.Dir.path.stem(src), kind.suffix() }, 0) catch {
                job.failed += 1;
                continue;
            };
            const tmp = job.tmpFor(out_path) orelse {
                job.failed += 1;
                continue;
            };
            defer job.allocator.free(tmp);
            job.tally(job.commit(tmp, out_path, Document.rewriteFile(job.ctx, src, tmp, pw, opts)));
        }
    }

    /// One file to `dest`, or images or several files into the folder `dest`
    fn runExport(job: *Job, opts: tools.convert.Options, page_count: usize) void {
        var opt_buf: [32]u8 = undefined;
        const w_opts = opts.writerOptions(&opt_buf);

        const single = job.sources.len == 1;
        const pages: ?[]usize = if (single and opts.pages.which != .all)
            opts.pages.pages(job.allocator, 0, page_count)
        else
            null;
        defer if (pages) |p| job.allocator.free(p);

        for (job.sources) |src| {
            const stem = std.Io.Dir.path.stem(src);
            var out_buf: [std.fs.max_path_bytes]u8 = undefined;
            // Images are named after the file and page number, zero-padded to sort
            if (opts.format == .png) {
                const digits = std.math.log10_int(@max(page_count, 1)) + 1;
                const pattern = std.fmt.bufPrintSentinel(&out_buf, "{s}/{s}-%0{d}d.png", .{ job.dest, stem, digits }, 0) catch {
                    job.failed += 1;
                    continue;
                };
                Document.exportFile(job.allocator, job.ctx, src, pages, pattern, opts.format.writer(), w_opts.ptr) catch {
                    job.failed += 1;
                    job.setError();
                    continue;
                };
                job.tally(true);
                continue;
            }
            const out_path = if (single) job.dest else std.fmt.bufPrintSentinel(&out_buf, "{s}/{s}.{s}", .{ job.dest, stem, opts.format.extension() }, 0) catch {
                job.failed += 1;
                continue;
            };
            const tmp = job.tmpFor(out_path) orelse {
                job.failed += 1;
                continue;
            };
            defer job.allocator.free(tmp);
            job.tally(job.commit(tmp, out_path, Document.exportFile(job.allocator, job.ctx, src, pages, tmp, opts.format.writer(), w_opts.ptr)));
        }
    }
};

fn startJob(self: *BatchTools, task: Task, dest: [:0]const u8) !void {
    const w = self.window();
    const a = w.allocator;
    const ctx = Document.newContext() orelse return error.OutOfMemory;
    errdefer Document.freeContext(ctx);
    const job = try a.create(Job);
    errdefer a.destroy(job);
    const dest_copy = try a.dupeSentinel(u8, dest, 0);
    errdefer a.free(dest_copy);
    const sources_copy = try a.alloc([:0]u8, self.sources.items.len);
    errdefer a.free(sources_copy);
    var duped: usize = 0;
    errdefer for (sources_copy[0..duped]) |s| a.free(s);
    for (self.sources.items, sources_copy) |s, *dst| {
        dst.* = try a.dupeSentinel(u8, s, 0);
        duped += 1;
    }

    var toast_buf: [96]u8 = undefined;
    const toast_text: [:0]const u8 = switch (task) {
        .merge => "Merging PDFs…",
        .split => "Splitting PDF…",
        .rewrite => |rw| if (sources_copy.len == 1)
            std.fmt.bufPrintSentinel(&toast_buf, "{s} PDF…", .{progressVerb(rw.kind)}, 0) catch "Working…"
        else
            std.fmt.bufPrintSentinel(&toast_buf, "{s} {d} PDFs…", .{ progressVerb(rw.kind), sources_copy.len }, 0) catch "Working…",
        .export_doc => if (sources_copy.len == 1)
            "Exporting…"
        else
            std.fmt.bufPrintSentinel(&toast_buf, "Exporting {d} documents…", .{sources_copy.len}, 0) catch "Exporting…",
    };

    const toast = c.adw_toast_new(toast_text.ptr).?;
    c.adw_toast_set_timeout(toast, 0);
    _ = c.g_object_ref(toast);

    job.* = .{
        .batch = self,
        .allocator = a,
        .io = w.io,
        .ctx = ctx,
        .task = task,
        .sources = sources_copy,
        .dest = dest_copy,
        .password = self.unlock_password,
        .before = if (sources_copy.len == 1) ui.fileSize(sources_copy[0]) else null,
        .toast = toast,
    };
    job.thread = try std.Thread.spawn(.{}, Job.run, .{job});
    self.job = job;
    c.adw_toast_overlay_add_toast(w.toast_overlay, toast);
}

fn endJob(self: *BatchTools, job: *Job) void {
    const a = job.allocator;
    self.job = null;
    self.clearPending();
    c.adw_toast_dismiss(job.toast);
    c.g_object_unref(job.toast);
    Document.freeContext(job.ctx);
    job.password.clear();
    for (job.sources) |s| a.free(s);
    a.free(job.sources);
    a.free(job.dest);
    a.destroy(job);
}

fn onJobDone(data: ?*anyopaque) callconv(.c) void {
    const job = cast(*Job, data.?);
    const self = job.batch;
    const w = self.window();
    job.thread.join();

    var msg_buf: [256]u8 = undefined;
    const msg: []const u8 = blk: {
        if (job.succeeded == 0) {
            const err_msg = std.mem.sliceTo(&job.message, 0);
            break :blk if (err_msg.len > 0) err_msg else "Operation failed";
        }
        switch (job.task) {
            .merge => break :blk std.fmt.bufPrint(&msg_buf, "Merged {d} PDFs into {s}", .{ job.succeeded, std.Io.Dir.path.basename(job.dest) }) catch "Merged PDFs",
            .split => |sp| {
                if (sp.opts.mode == .range) {
                    break :blk std.fmt.bufPrint(&msg_buf, "Saved {s}", .{std.Io.Dir.path.basename(job.dest)}) catch "Split PDF";
                }
                break :blk std.fmt.bufPrint(&msg_buf, "Created {d} PDFs in {s}", .{ job.created, std.Io.Dir.path.basename(job.dest) }) catch "Split PDF";
            },
            .rewrite => |rw| {
                if (job.sources.len == 1 and rw.kind == .compress) {
                    const before = job.before;
                    const after = ui.fileSize(job.dest);
                    self.endJob(job);
                    return Tools.showSizes(w, before, after);
                }
                if (job.sources.len == 1) {
                    break :blk std.fmt.bufPrint(&msg_buf, "{s} {s}", .{ doneVerb(rw.kind), std.Io.Dir.path.basename(job.dest) }) catch "Done";
                }
                if (job.failed > 0) {
                    break :blk std.fmt.bufPrint(&msg_buf, "{s} {d} of {d} PDFs", .{ doneVerb(rw.kind), job.succeeded, job.sources.len }) catch "Done";
                }
                break :blk std.fmt.bufPrint(&msg_buf, "{s} {d} PDFs in {s}", .{ doneVerb(rw.kind), job.succeeded, std.Io.Dir.path.basename(job.dest) }) catch "Done";
            },
            .export_doc => |ex| {
                if (job.sources.len == 1 and ex.opts.format != .png) {
                    break :blk std.fmt.bufPrint(&msg_buf, "Exported {s}", .{std.Io.Dir.path.basename(job.dest)}) catch "Exported";
                }
                if (job.failed > 0) {
                    break :blk std.fmt.bufPrint(&msg_buf, "Exported {d} of {d} documents", .{ job.succeeded, job.sources.len }) catch "Exported";
                }
                if (job.sources.len == 1) {
                    break :blk std.fmt.bufPrint(&msg_buf, "Exported images to {s}", .{std.Io.Dir.path.basename(job.dest)}) catch "Exported";
                }
                break :blk std.fmt.bufPrint(&msg_buf, "Exported {d} documents to {s}", .{ job.succeeded, std.Io.Dir.path.basename(job.dest) }) catch "Exported";
            },
        }
    };

    self.endJob(job);
    w.showToast(msg);
}
