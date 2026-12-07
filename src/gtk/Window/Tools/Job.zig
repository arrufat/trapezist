//! A tool writing new files from files on disk, on its own thread with its own MuPDF
//! context, as the document may close meanwhile. Each file is written beside where it goes,
//! then moved there, so a failure leaves nothing half-written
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
toast: *c.AdwToast,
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

/// MuPDF's reason, for the toast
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

fn runRewrite(job: *Job, kind: Tools.Kind, opts: Document.RewriteOptions) void {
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
        job.tally(job.commit(tmp, out_path, Document.rewriteFile(job.ctx, src, tmp, job.pw(), opts)));
    }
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
    switch (opts.mode) {
        .range => {
            const pages = (page_ranges.parse(job.allocator, opts.rangeText(), page_count) catch null) orelse {
                job.failed = 1;
                return;
            };
            defer job.allocator.free(pages);
            const tmp = job.tmpFor(job.dest) orelse return job.tally(false);
            defer job.allocator.free(tmp);
            job.tally(job.commit(tmp, job.dest, Document.extractPagesFromFile(job.allocator, job.ctx, src, job.pw(), pages, tmp)));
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
                Document.extractPagesFromFile(job.allocator, job.ctx, src, job.pw(), pages, out_path) catch {
                    job.failed += 1;
                    job.setError();
                    continue;
                };
                job.tally(true);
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
