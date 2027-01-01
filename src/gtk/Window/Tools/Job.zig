//! Background file-tool worker executing on its own MuPDF context via `async.Task`.
const Job = @This();

const std = @import("std");

const signing = @import("core").signing;
const Document = @import("core").Document;
const mupdf = @import("core").mupdf;
const tr = @import("../../i18n.zig").tr;
const Tools = @import("../Tools.zig");
const tools = @import("../../tools.zig");
const recognize = @import("../../recognize.zig");
const SignWithCertificate = @import("../../signatures/SignWithCertificate.zig");

pub const Task = union(enum) {
    rewrite: struct { kind: Tools.Kind, opts: Document.Files.RewriteOptions },
    merge,
    split: struct { opts: tools.split.Options, page_count: usize },
    compare: struct { labels: Document.Files.CompareLabels, mode: Document.Files.CompareMode },
    export_files: struct { opts: tools.convert.Options, page_count: usize },
    recognize: recognize.Options,
    remove_recognized,
    sign: SignWithCertificate.Chosen,

    pub fn deinit(task: Task) void {
        switch (task) {
            .sign => |batch| batch.deinit(),
            else => {},
        }
    }

    pub fn readsDocument(task: Task) bool {
        return task == .rewrite or task == .compare or task == .sign;
    }

    /// What to say once stopped; null if the task can't be canceled.
    pub fn stoppedMessage(task: Task) ?[*:0]const u8 {
        return switch (task) {
            .recognize => tr("Stopped recognizing text"),
            .compare => tr("Stopped comparing"),
            .sign => tr("Signing stopped"),
            else => null,
        };
    }
};

owner: *Tools,
allocator: std.mem.Allocator,
io: std.Io,
ctx: *mupdf.Ctx,
task: Task,
sources: [][:0]u8,
dest: [:0]u8,
passwords: []tools.password.Secret,
before: ?u64 = null,
succeeded: usize = 0,
failed: usize = 0,
skipped: usize = 0,
unstamped: usize = 0,
unrevoked: usize = 0,
compare_summary: Document.Files.CompareSummary = .{},
compare_err: ?Document.Files.CompareError = null,
sign_err: ?(Document.SignError || Document.OpenError) = null,
message: [256]u8 = @splat(0),
done: std.atomic.Value(usize) = .init(0),
last_done: ?usize = null,
stop: signing.Stop,

/// Worker entrypoint for `async.Task(Job)`.
pub fn run(job: *Job, cancel: *const std.atomic.Value(bool)) void {
    switch (job.task) {
        .rewrite => |rw| job.runRewrite(rw.kind, rw.opts),
        .merge => job.runMerge(),
        .split => |sp| job.runSplit(sp.opts, sp.page_count),
        .compare => |cmp| job.runCompare(cmp.labels, cmp.mode, cancel),
        .export_files => |ex| job.runExport(ex.opts, ex.page_count),
        .recognize => |opts| job.runRecognize(opts, cancel),
        .remove_recognized => job.runRemoveRecognized(cancel),
        .sign => |*batch| job.runSign(batch, cancel),
    }
}

/// Thread-safe cleanup for `async.Task(Job)`.
pub fn deinit(_: std.mem.Allocator, job: *Job) void {
    const a = job.allocator;
    Document.freeContext(job.ctx);
    job.task.deinit();
    for (job.passwords) |*s| s.clear();
    a.free(job.passwords);
    for (job.sources) |s| a.free(s);
    a.free(job.sources);
    a.free(job.dest);
}

/// MuPDF error message captured during the job, if any.
pub fn reason(job: *const Job) ?[]const u8 {
    const msg = std.mem.sliceTo(&job.message, 0);
    return if (msg.len > 0) msg else null;
}

fn setError(job: *Job) void {
    _ = Document.copyZ(&job.message, mupdf.caughtMessage(job.ctx));
}

fn tally(job: *Job, out: Document.Files.Outcome) void {
    job.succeeded += out.succeeded;
    job.failed += out.failed;
    if (out.failed > 0) job.setError();
}

fn password(job: *const Job, index: usize) ?[:0]const u8 {
    return job.passwords[index].nonEmpty();
}

fn source(job: *const Job, index: usize) Document.Files.Source {
    return .{ .from = .{ .path = job.sources[index] }, .password = job.password(index) };
}

fn withPasswords(job: *const Job) ?[]Document.Files.Source {
    const list = job.allocator.alloc(Document.Files.Source, job.sources.len) catch return null;
    for (list, 0..) |*s, i| s.* = job.source(i);
    return list;
}

fn runRewrite(job: *Job, kind: Tools.Kind, opts: Document.Files.RewriteOptions) void {
    const sources = job.withPasswords() orelse {
        job.failed = job.sources.len;
        return;
    };
    defer job.allocator.free(sources);
    job.tally(Document.Files.rewriteAll(job.io, job.ctx, sources, job.dest, kind.suffix(), opts));
}

fn copyDest(job: *const Job, buf: []u8, src: [:0]const u8, suffix: []const u8) ?[:0]const u8 {
    return Document.Files.destFor(buf, job.sources.len == 1, job.dest, "{s}-{s}.pdf", .{ std.Io.Dir.path.stem(src), suffix });
}

fn eachCopy(
    job: *Job,
    cancel: *const std.atomic.Value(bool),
    suffix: []const u8,
    what: []const u8,
    ctx: anytype,
    comptime write: anytype,
) void {
    for (job.sources, 0..) |src, i| {
        if (cancel.load(.acquire)) return;
        var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const path = job.copyDest(&buf, src, suffix) orelse {
            job.failed += 1;
            continue;
        };
        write(ctx, job, cancel, src, path, job.password(i)) catch |err| {
            if (err == error.Canceled) return;
            if (err == error.Skipped) {
                job.skipped += 1;
                job.done.store(i + 1, .release);
                continue;
            }
            std.log.warn("couldn't {s} {s}: {s}", .{ what, src, @errorName(err) });
            job.failed += 1;
            continue;
        };
        job.succeeded += 1;
        job.done.store(i + 1, .release);
    }
}

fn runRecognize(job: *Job, opts: recognize.Options, cancel: *const std.atomic.Value(bool)) void {
    job.eachCopy(cancel, Tools.ocr_suffix, "recognize the text of", opts, struct {
        fn write(o: recognize.Options, j: *Job, stop_flag: *const std.atomic.Value(bool), src: [:0]const u8, dest: [:0]const u8, pw: ?[:0]const u8) !void {
            _ = try Document.recognizeFile(std.heap.c_allocator, j.io, src, dest, pw, .{
                .ocr = .{ .language = o.language, .data_dir = recognize.dataDirFor(o.language) orelse return error.MissingLanguage, .cancel = stop_flag },
                .skip_text = o.skip_text,
            });
        }
    }.write);
}

fn runRemoveRecognized(job: *Job, cancel: *const std.atomic.Value(bool)) void {
    job.eachCopy(cancel, Tools.no_ocr_suffix, "remove the recognized text of", {}, struct {
        fn write(_: void, j: *Job, _: *const std.atomic.Value(bool), src: [:0]const u8, dest: [:0]const u8, pw: ?[:0]const u8) !void {
            _ = try Document.removeTextLayersFile(std.heap.c_allocator, j.io, src, dest, pw);
        }
    }.write);
}

fn runSign(job: *Job, batch: *const SignWithCertificate.Chosen, cancel: *const std.atomic.Value(bool)) void {
    const signer = job.stop.run(Document.prepareSigner, .{ job.io, batch.cert }) catch |err| {
        std.log.warn("couldn't sign: {s}", .{@errorName(err)});
        job.sign_err = err;
        job.failed = job.sources.len;
        return;
    };
    defer signing.releaseSigner(signer);
    const Batch = struct { chosen: *const SignWithCertificate.Chosen, signer: signing.Prepared };
    job.eachCopy(cancel, Tools.signed_suffix, "sign", Batch{ .chosen = batch, .signer = signer }, struct {
        fn write(b: Batch, j: *Job, _: *const std.atomic.Value(bool), src: [:0]const u8, dest: [:0]const u8, pw: ?[:0]const u8) !void {
            var opts = b.chosen.options();
            opts.stop = &j.stop;
            opts.once = j.sources.len > 1;
            if (j.unstamped > 0) opts.timestamp_url = null;
            const signed = j.stop.run(Document.signFile, .{ std.heap.c_allocator, j.io, src, dest, pw, b.chosen.cert, b.signer, opts }) catch |err| {
                if (err == error.SignedAlready) return error.Skipped;
                if (j.sign_err == null) j.sign_err = err;
                return err;
            };
            if (signed.timestamp_failed) j.unstamped += 1;
            if (signed.revocation_failed) j.unrevoked += 1;
        }
    }.write);
}

fn runMerge(job: *Job) void {
    const sources = job.withPasswords() orelse {
        job.failed = 1;
        return;
    };
    defer job.allocator.free(sources);
    Document.Files.merge(job.io, job.ctx, sources, .{ .path = job.dest }) catch {
        job.failed = 1;
        job.setError();
        return;
    };
    job.succeeded = job.sources.len;
}

fn runSplit(job: *Job, opts: tools.split.Options, page_count: usize) void {
    const range = if (opts.mode == .range) opts.range.pages(job.allocator, 0, page_count) orelse {
        job.failed = 1;
        return;
    } else null;
    defer if (range) |r| job.allocator.free(r);
    const how: Document.Files.Split = switch (opts.mode) {
        .range => .{ .pages = range.? },
        .every_n => .{ .every = opts.every_n },
        .each_page => .each_page,
    };
    job.tally(Document.Files.split(job.allocator, job.io, job.ctx, job.sources[0], job.password(0), how, job.dest));
}

fn runCompare(job: *Job, labels: Document.Files.CompareLabels, mode: Document.Files.CompareMode, cancel: *const std.atomic.Value(bool)) void {
    const summary = Document.Files.compare(
        job.io,
        job.ctx,
        job.source(0),
        job.source(1),
        mode,
        .{ .path = job.dest },
        labels,
        cancel,
    ) catch |err| {
        job.compare_err = err;
        job.failed = 1;
        job.setError();
        return;
    };
    job.compare_summary = summary;
    job.succeeded = 1;
}

fn runExport(job: *Job, opts: tools.convert.Options, page_count: usize) void {
    const pages: ?[]usize = if (job.sources.len == 1 and opts.pages.which != .all)
        opts.pages.pages(job.allocator, 0, page_count)
    else
        null;
    defer if (pages) |p| job.allocator.free(p);
    job.tally(Document.Files.convertAll(job.allocator, job.io, job.ctx, job.sources, pages, page_count, job.dest, opts.conversion()));
}
