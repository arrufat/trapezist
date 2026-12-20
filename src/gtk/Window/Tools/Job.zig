//! A tool writing new files from files on disk, on its own thread and MuPDF context
const Job = @This();

const std = @import("std");
const c = @import("c");

const signing = @import("core").signing;
const Document = @import("core").Document;
const mupdf = @import("core").mupdf;
const Tools = @import("../Tools.zig");
const tools = @import("../../tools.zig");
const recognize = @import("../../recognize.zig");
const SignWithCertificate = @import("../../signatures/SignWithCertificate.zig");

pub const Task = union(enum) {
    /// Each source to a copy: `dest` for one, else into the folder `dest`
    rewrite: struct { kind: Tools.Kind, opts: Document.Files.RewriteOptions },
    /// All sources, in order, to `dest`
    merge,
    /// The one source's pages to `dest`, or in parts into the folder `dest`
    split: struct { opts: tools.split.Options, page_count: usize },
    /// The old and new versions compared in a report at `dest`
    compare: Document.Files.CompareLabels,
    /// Each source in another format, likewise; images always into the folder
    export_files: struct { opts: tools.convert.Options, page_count: usize },
    /// Each source with its text read and laid over it, likewise
    recognize: recognize.Options,
    /// Each source without the text Recognize Text laid over it, likewise
    remove_recognized,
    /// Each source signed with a certificate, shown on no page, likewise; owned
    sign: SignWithCertificate.Chosen,

    /// Free what the task owns
    pub fn deinit(task: Task) void {
        switch (task) {
            .sign => |batch| batch.deinit(),
            else => {},
        }
    }

    /// Reads the open document's file, so its unsaved changes are saved first
    pub fn readsDocument(task: Task) bool {
        return task == .rewrite or task == .compare or task == .sign;
    }

    /// Has a Stop button while running
    pub fn cancelable(task: Task) bool {
        return task == .recognize or task == .compare or task == .sign;
    }
};

owner: *Tools,
allocator: std.mem.Allocator,
io: std.Io,
future: std.Io.Future(void) = undefined,
ctx: *mupdf.Ctx,
task: Task,
/// Owned
sources: [][:0]u8,
dest: [:0]u8,
/// Owned: open each of `sources`, empty for none
passwords: []tools.password.Secret,
/// The one source's size, before it may be written over
before: ?u64 = null,
/// Set on the thread: sources, or parts of one, done, not, and left as they are
succeeded: usize = 0,
failed: usize = 0,
skipped: usize = 0,
/// Signed without the timestamp asked for
unstamped: usize = 0,
/// Signed without an issuer's word on the certificate
unrevoked: usize = 0,
compare_summary: Document.Files.CompareSummary = .{},
compare_err: ?Document.Files.CompareError = null,
/// Sign with Certificate: the first error with a message of its own
sign_err: ?(Document.SignError || Document.OpenError) = null,
message: [256]u8 = @splat(0),
/// Recognize Text: sources done
done: std.atomic.Value(usize) = .init(0),
/// Set to stop, from the main thread
cancel: std.atomic.Value(bool) = .init(false),
/// Set with `cancel`: what the thread waits on from the network is canceled
stop: signing.Stop,
/// The idle that finishes the job, set once the thread queued it
idle: std.atomic.Value(c_uint) = .init(0),

/// On the thread, then `Tools.onJobDone` on the main loop
pub fn run(job: *Job) void {
    switch (job.task) {
        .rewrite => |rw| job.runRewrite(rw.kind, rw.opts),
        .merge => job.runMerge(),
        .split => |sp| job.runSplit(sp.opts, sp.page_count),
        .compare => |labels| job.runCompare(labels),
        .export_files => |ex| job.runExport(ex.opts, ex.page_count),
        .recognize => |opts| job.runRecognize(opts),
        .remove_recognized => job.runRemoveRecognized(),
        .sign => |*batch| job.runSign(batch),
    }
    job.idle.store(c.g_idle_add_once(&Tools.onJobDone, job), .release);
}

/// MuPDF's reason, for the log
pub fn reason(job: *const Job) ?[]const u8 {
    const msg = std.mem.sliceTo(&job.message, 0);
    return if (msg.len > 0) msg else null;
}

fn setError(job: *Job) void {
    const msg = mupdf.caughtMessage(job.ctx);
    const n = @min(msg.len, job.message.len - 1);
    @memcpy(job.message[0..n], msg[0..n]);
}

fn tally(job: *Job, out: Document.Files.Outcome) void {
    job.succeeded += out.succeeded;
    job.failed += out.failed;
    if (out.failed > 0) job.setError();
}

fn password(job: *const Job, index: usize) ?[:0]const u8 {
    return job.passwords[index].nonEmpty();
}

/// Source `index` with its password
fn source(job: *const Job, index: usize) Document.Files.Source {
    return .{ .from = .{ .path = job.sources[index] }, .password = job.password(index) };
}

/// The sources with their passwords; caller frees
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

pub fn canceled(job: *const Job) bool {
    return job.cancel.load(.monotonic);
}

/// Where a copy of `src` goes: `dest` for one source, else in the folder `dest` named with
/// `suffix`
fn copyDest(job: *const Job, buf: []u8, src: [:0]const u8, suffix: []const u8) ?[:0]const u8 {
    return Document.Files.destFor(buf, job.sources.len == 1, job.dest, "{s}-{s}.pdf", .{ std.Io.Dir.path.stem(src), suffix });
}

/// For each source, `write(ctx, src, dest, password)` a copy named with `suffix`,
/// counting those done, failed, and skipped (`error.Skipped`), as `what` (for the log)
/// says
fn eachCopy(job: *Job, suffix: []const u8, what: []const u8, ctx: anytype, comptime write: anytype) void {
    for (job.sources, 0..) |src, i| {
        if (job.canceled()) return;
        var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const path = job.copyDest(&buf, src, suffix) orelse {
            job.failed += 1;
            continue;
        };
        write(ctx, job, src, path, job.password(i)) catch |err| {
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

fn runRecognize(job: *Job, opts: recognize.Options) void {
    job.eachCopy(Tools.ocr_suffix, "recognize the text of", opts, struct {
        fn write(o: recognize.Options, j: *Job, src: [:0]const u8, dest: [:0]const u8, pw: ?[:0]const u8) !void {
            // Pages read are many and large: not the window's allocator, on this thread
            _ = try Document.recognizeFile(std.heap.c_allocator, j.io, src, dest, pw, .{
                .ocr = .{ .language = o.language, .data_dir = recognize.dataDirFor(o.language) orelse return error.MissingLanguage, .cancel = &j.cancel },
                .skip_text = o.skip_text,
            });
        }
    }.write);
}

fn runRemoveRecognized(job: *Job) void {
    job.eachCopy(Tools.no_ocr_suffix, "remove the recognized text of", {}, struct {
        fn write(_: void, j: *Job, src: [:0]const u8, dest: [:0]const u8, pw: ?[:0]const u8) !void {
            _ = try Document.removeTextLayersFile(std.heap.c_allocator, j.io, src, dest, pw);
        }
    }.write);
}

fn runSign(job: *Job, batch: *const SignWithCertificate.Chosen) void {
    // The issuers asked once, for all
    const signer = job.stop.run(Document.prepareSigner, .{ job.io, batch.cert }) catch |err| {
        std.log.warn("couldn't sign: {s}", .{@errorName(err)});
        job.sign_err = err;
        job.failed = job.sources.len;
        return;
    };
    defer signing.releaseSigner(signer);
    const Batch = struct { chosen: *const SignWithCertificate.Chosen, signer: signing.Prepared };
    job.eachCopy(Tools.signed_suffix, "sign", Batch{ .chosen = batch, .signer = signer }, struct {
        fn write(b: Batch, j: *Job, src: [:0]const u8, dest: [:0]const u8, pw: ?[:0]const u8) !void {
            var opts = b.chosen.options();
            // Stopped, the copy being signed isn't written either
            opts.stop = &j.stop;
            // A batch signs each once; a single one again, as the dialog said
            opts.once = j.sources.len > 1;
            // A server that failed once isn't asked again for each of the rest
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

fn runCompare(job: *Job, labels: Document.Files.CompareLabels) void {
    const summary = Document.Files.compare(
        job.io,
        job.ctx,
        job.source(0),
        job.source(1),
        .{ .path = job.dest },
        labels,
        &job.cancel,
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
