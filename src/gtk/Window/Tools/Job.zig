//! A tool writing new files from files on disk, on its own thread with its own MuPDF
//! context, as the document may close meanwhile
const Job = @This();

const std = @import("std");
const c = @import("c");

const Document = @import("core").Document;
const mupdf = @import("core").mupdf;
const page_ranges = @import("core").page_ranges;
const Tools = @import("../Tools.zig");
const tools = @import("../../tools.zig");

pub const Task = union(enum) {
    /// Each source to a copy: `dest` for one, else into the folder `dest`
    rewrite: struct { kind: Tools.Kind, opts: Document.RewriteOptions },
    /// All sources, in order, to `dest`
    merge,
    /// The one source's pages to `dest`, or in parts into the folder `dest`
    split: struct { opts: tools.split.Options, page_count: usize },
    /// Each source in another format: `dest` for one, else into the folder `dest`; images
    /// always into the folder
    export_files: struct { opts: tools.convert.Options, page_count: usize },
};

owner: *Tools,
allocator: std.mem.Allocator,
io: std.Io,
thread: std.Thread = undefined,
ctx: *mupdf.Ctx,
task: Task,
/// Owned
sources: [][:0]u8,
dest: [:0]u8,
/// Opens the sources
password: tools.password.Secret = .{},
/// The one source's size, before it may be written over
before: ?u64 = null,
/// Set on the thread: sources done and not, and files written
succeeded: usize = 0,
failed: usize = 0,
created: usize = 0,
message: [256]u8 = @splat(0),
/// The idle that finishes the job, set once the thread queued it
idle: std.atomic.Value(c_uint) = .init(0),

/// On the thread, then `Tools.onJobDone` on the main loop
pub fn run(job: *Job) void {
    switch (job.task) {
        .rewrite => |rw| job.runRewrite(rw.kind, rw.opts),
        .merge => job.runMerge(),
        .split => |sp| job.runSplit(sp.opts, sp.page_count),
        .export_files => |ex| job.runExport(ex.opts, ex.page_count),
    }
    job.idle.store(c.g_idle_add_once(&Tools.onJobDone, job), .release);
}

/// MuPDF's reason, for the log
pub fn reason(job: *const Job) ?[]const u8 {
    const msg = std.mem.sliceTo(&job.message, 0);
    return if (msg.len > 0) msg else null;
}

fn pw(job: *const Job) ?[:0]const u8 {
    return if (job.password.len > 0) job.password.slice() else null;
}

fn setError(job: *Job) void {
    const msg = mupdf.caughtMessage(job.ctx);
    const n = @min(msg.len, job.message.len - 1);
    @memcpy(job.message[0..n], msg[0..n]);
}

/// Counts one source, or part of it, written; `setError` on failure
fn wrote(job: *Job, written: anyerror!void) void {
    written catch {
        job.failed += 1;
        job.setError();
        return;
    };
    job.succeeded += 1;
    job.created += 1;
}

fn runRewrite(job: *Job, kind: Tools.Kind, given: Document.RewriteOptions) void {
    var opts = given;
    for (job.sources) |src| {
        var out_buf: [std.fs.max_path_bytes]u8 = undefined;
        const out_path = if (job.sources.len == 1) job.dest else std.fmt.bufPrintSentinel(&out_buf, "{s}/{s}-{s}.pdf", .{ job.dest, std.Io.Dir.path.stem(src), kind.suffix() }, 0) catch {
            job.failed += 1;
            continue;
        };
        var count: usize = 0;
        opts.page_count = &count;
        const written = Document.rewriteFile(job.io, job.ctx, src, out_path, job.pw(), opts);
        // The next file's Bates numbers follow on from this one's
        if (written) |_| {
            if (opts.marks) |*m| if (m.bates) |*b| {
                b.start += count;
            };
        } else |_| {}
        job.wrote(written);
    }
}

fn runMerge(job: *Job) void {
    const ptrs = job.allocator.alloc([*:0]const u8, job.sources.len) catch {
        job.failed = 1;
        return;
    };
    defer job.allocator.free(ptrs);
    for (job.sources, ptrs) |s, *p| p.* = s.ptr;

    Document.mergeFiles(job.io, job.ctx, ptrs, job.pw(), job.dest) catch {
        job.failed = 1;
        job.setError();
        return;
    };
    job.succeeded = job.sources.len;
    job.created = 1;
}

fn runSplit(job: *Job, opts: tools.split.Options, page_count: usize) void {
    const src = job.sources[0];
    switch (opts.mode) {
        .range => {
            const pages = (page_ranges.parse(job.allocator, opts.rangeText(), page_count) catch null) orelse {
                job.failed = 1;
                return;
            };
            defer job.allocator.free(pages);
            job.wrote(Document.extractPagesFromFile(job.allocator, job.io, job.ctx, src, job.pw(), pages, job.dest));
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
                job.wrote(Document.extractPagesFromFile(job.allocator, job.io, job.ctx, src, job.pw(), pages, out_path));
            }
        },
    }
}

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
        const out_path = (if (opts.format.perPage())
            std.fmt.bufPrintSentinel(&out_buf, "{s}/{s}-%0{d}d.{s}", .{ job.dest, stem, std.math.log10_int(@max(page_count, 1)) + 1, opts.format.extension() }, 0)
        else if (single)
            job.dest
        else
            std.fmt.bufPrintSentinel(&out_buf, "{s}/{s}.{s}", .{ job.dest, stem, opts.format.extension() }, 0)) catch {
            job.failed += 1;
            continue;
        };
        job.wrote(Document.exportFile(job.allocator, job.io, job.ctx, src, pages, out_path, opts.format.writer(), w_opts.ptr));
    }
}
