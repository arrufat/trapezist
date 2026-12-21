//! Standalone and batch document tools: OCR, signing, rewrite, merge, split, export, and comparison C API exports.

const std = @import("std");
const core = @import("core");
const common = @import("common.zig");
const Document = common.Document;
const mupdf = common.mupdf;
const Status = common.Status;
const Source = common.Source;
const Dest = common.Dest;
const Task = common.Task;
const BlockBuilder = common.BlockBuilder;
const allocator = common.allocator;
const ocr = core.ocr;
const signing = core.signing;

pub fn ocrAvailable() bool {
    if (comptime !ocr.built_in or @import("builtin").os.tag == .wasi) return false;
    return ocr.engineAvailable() and ocr.dataDir(common.io()) != null;
}

pub export fn tpz_ocr_languages(out: *?[*][*:0]const u8, count: *i32) Status {
    out.* = null;
    count.* = 0;
    if (!ocrAvailable()) return .ok;
    const dir = ocr.dataDir(common.io()) orelse return .ok;
    const langs = ocr.languages(allocator, common.io(), dir) catch return .out_of_memory;
    defer {
        for (langs) |l| allocator.free(l);
        allocator.free(langs);
    }
    if (langs.len == 0) return .ok;
    var builder: BlockBuilder([*:0]const u8) = .{};
    for (langs) |l| builder.addStr(l);
    var block = builder.build(langs.len) orelse return .out_of_memory;
    for (langs, block.items) |l, *dst| dst.* = block.string(l);
    out.* = block.items.ptr;
    count.* = @intCast(langs.len);
    return .ok;
}

pub export fn tpz_has_recognized_text(doc: *Document) bool {
    return doc.hasAnyTextLayer() catch false;
}

pub export fn tpz_task_new() ?*Task {
    const task = allocator.create(Task) catch return null;
    task.* = .{};
    return task;
}

pub export fn tpz_task_free(task: ?*Task) void {
    allocator.destroy(task orelse return);
}

pub export fn tpz_task_stop(task: *Task) void {
    task.stop.store(true, .monotonic);
}

pub export fn tpz_task_progress(task: *const Task, done: *i32, total: *i32) void {
    done.* = @intCast(task.done.load(.acquire));
    total.* = @intCast(task.total.load(.acquire));
}

pub export fn tpz_recognize_pages(doc: *Document, pages: ?[*]const i32, count: i32, language: ?[*:0]const u8, skip_text: bool, task: ?*Task, recognized: *i32) Status {
    recognized.* = 0;
    if (!doc.isPdf()) return .not_pdf;
    if (!ocrAvailable()) return .edit_failed;
    const data_dir = ocr.dataDir(common.io()) orelse return .edit_failed;
    const list = common.allOrGivenPages(doc, pages, count) catch |e| return common.status(e);
    defer allocator.free(list);
    if (list.len == 0) return .ok;
    const lang: [:0]const u8 = if (language) |l| (if (l[0] != 0) std.mem.span(l) else "eng") else "eng";
    var own: Task = .{};
    const t = task orelse &own;
    t.done.store(0, .release);
    t.total.store(list.len, .release);

    const read = allocator.alloc(?ocr.Page, list.len) catch return .out_of_memory;
    @memset(read, null);
    defer {
        for (read) |*r| if (r.*) |*p| p.deinit();
        allocator.free(read);
    }
    const opts: ocr.Options = .{ .language = lang, .data_dir = data_dir, .cancel = &t.stop };
    doc.recognizePages(allocator, doc.root_ctx, list, read, opts, skip_text, &t.done) catch |e| {
        return if (e == error.Canceled) .ok else common.editFailed(e);
    };
    const layers = Document.recognizedLayers(allocator, list, read, null) catch return .out_of_memory;
    defer allocator.free(layers);
    if (layers.len > 0) {
        doc.addTextLayers(layers) catch |e| return common.editFailed(e);
    }
    recognized.* = @intCast(layers.len);
    return .ok;
}

pub export fn tpz_remove_recognized_text(doc: *Document, pages: ?[*]const i32, count: i32, removed: *i32) Status {
    removed.* = 0;
    if (!doc.isPdf()) return .not_pdf;
    const list = common.allOrGivenPages(doc, pages, count) catch |e| return common.status(e);
    defer allocator.free(list);
    if (list.len == 0) return .ok;
    const n = doc.removeTextLayers(list) catch |e| return common.editFailed(e);
    removed.* = @intCast(n);
    return .ok;
}

pub export fn tpz_sign_document(
    src: ?[*:0]const u8,
    password: ?[*:0]const u8,
    cert_bytes: ?[*]const u8,
    cert_len: usize,
    cert_password: ?[*:0]const u8,
    reason: ?[*:0]const u8,
    location: ?[*:0]const u8,
    dst: ?[*:0]const u8,
    err: ?[*]u8,
    err_len: usize,
) Status {
    const buf = common.errBuf(err, err_len);
    if (comptime !signing.available) {
        common.setErr(buf, "Signing is not available in this build");
        return .edit_failed;
    }
    const s = std.mem.span(src orelse return .invalid_argument);
    const d = std.mem.span(dst orelse return .invalid_argument);
    const cb = (cert_bytes orelse return .invalid_argument)[0..cert_len];
    if (cert_len == 0) return .invalid_argument;
    const cpw: [:0]const u8 = if (cert_password) |p| std.mem.span(p) else "";
    const cert = signing.Certificate.open(cb, cpw) catch |e| {
        const msg: []const u8 = switch (e) {
            error.WrongPassword => "Incorrect certificate password",
            error.NotPkcs12 => "Not a PKCS#12 certificate file",
            error.NoKey => "Certificate file has no private key",
            error.NoCertificate => "Certificate file has no certificate",
            error.OutOfMemory => return .out_of_memory,
            else => "Could not open certificate file",
        };
        common.setErr(buf, msg);
        return .edit_failed;
    };
    defer cert.deinit();
    const signer = cert.signer(.{}) catch |e| {
        if (e == error.OutOfMemory) return .out_of_memory;
        common.setErr(buf, "Could not prepare signer");
        return .edit_failed;
    };
    defer signing.releaseSigner(signer);
    const pw = common.optSpan(password);
    const opts: Document.SignOptions = .{
        .reason = if (reason) |r| (if (r[0] != 0) std.mem.span(r) else null) else null,
        .location = if (location) |l| (if (l[0] != 0) std.mem.span(l) else null) else null,
    };
    _ = Document.signFile(allocator, common.io(), s, d, pw, cert, signer, opts) catch |e| {
        const msg: []const u8 = switch (e) {
            error.NeedsPassword => {
                common.setErr(buf, "Document requires a password");
                return .needs_password;
            },
            error.OutOfMemory => return .out_of_memory,
            error.WouldBreakSignatures => "Saving would break existing signatures",
            else => "Could not sign the PDF",
        };
        common.setErr(buf, msg);
        return .save_failed;
    };
    return .ok;
}

fn removeSigErr(e: Document.RemoveSignatureError, buf: []u8) Status {
    const msg: []const u8 = switch (e) {
        error.NotRemovable => "The latest signature cannot be removed",
        error.NoVersionBefore => "Could not locate the version before the signature",
        error.NeedsPassword => {
            common.setErr(buf, "Document requires a password");
            return .needs_password;
        },
        error.OutOfMemory => return .out_of_memory,
        error.NotPdf => return .not_pdf,
        else => "Could not remove signature",
    };
    common.setErr(buf, msg);
    return .save_failed;
}

pub export fn tpz_remove_latest_signature(src: ?*const Source, dst: ?*Dest, err: ?[*]u8, err_len: usize) Status {
    const buf = common.errBuf(err, err_len);
    const s = Source.files(src) orelse return .invalid_argument;
    const d = dst orelse return .invalid_argument;
    var bytes: []u8 = &.{};
    Document.removeLatestSignature(allocator, common.io(), s, d.begin(&bytes)) catch |e| return removeSigErr(e, buf);
    d.finish(bytes);
    return .ok;
}

pub export fn tpz_is_unrestricted(src: ?*const Source, out: *bool) Status {
    out.* = false;
    const s = Source.files(src) orelse return .invalid_argument;
    const ctx = Document.Files.newContext(common.io()) orelse return .out_of_memory;
    defer ctx.deinit();
    out.* = Document.Files.isUnrestricted(ctx, s) catch return .open_failed;
    return .ok;
}

pub const RewriteOptions = extern struct {
    compress: i32 = 0,
    flatten_annots: bool = false,
    flatten_fields: bool = false,
    redraw_fields: bool = false,
    password: i32 = 0,
    user_password: ?[*:0]const u8 = null,
    owner_password: ?[*:0]const u8 = null,
    deny_print: bool = false,
    deny_copy: bool = false,
    deny_edit: bool = false,
};

pub const RewriteExOptions = extern struct {
    base: RewriteOptions = .{},
    bates_start: i64 = 1,
    mark_text: ?[*:0]const u8 = null,
    garbage: i32 = 3,
    image_dpi: i32 = 0,
    jpeg_quality: i32 = 0,
    mark_size: f32 = 72,
    mark_rgb: [3]f32 = .{ 0.5, 0.5, 0.5 },
    mark_opacity: f32 = 0.3,
    mark_placement: i32 = 0,
    mark_margin: f32 = 36,
    mark_at_x: f32 = 0.5,
    mark_at_y: f32 = 0.5,
    bates_digits: i32 = 6,
    n_up_per_sheet: i32 = 2,
    n_up_sheet_w: f32 = 0,
    n_up_sheet_h: f32 = 0,
    n_up_margin: f32 = 0,
    cut_cols: i32 = 0,
    cut_rows: i32 = 0,
    cut_overlap: f32 = 0,
    poster_sheet_w: f32 = 595.28,
    poster_sheet_h: f32 = 841.89,
    poster_scale: f32 = 2,
    poster_fit_axis: i32 = 0,
    poster_fit_count: i32 = 0,
    poster_margin: f32 = 28.35,
    poster_overlap: f32 = 28.35,
    has_custom_compress: bool = false,
    object_streams: bool = true,
    max_effort: bool = false,
    clean_content: bool = false,
    sanitize: bool = false,
    subset_fonts: bool = false,
    grayscale: bool = false,
    has_mark: bool = false,
    is_bates: bool = false,
    has_n_up: bool = false,
    n_up_borders: bool = false,
    has_cut: bool = false,
    cut_rtl: bool = false,
    has_poster: bool = false,
    poster_marks: bool = true,
};

fn rewriteOptions(o: RewriteOptions) ?Document.Files.RewriteOptions {
    var opts: Document.Files.RewriteOptions = .{
        .bake_annots = o.flatten_annots,
        .bake_widgets = o.flatten_fields,
        .redraw_fields = o.redraw_fields,
    };
    if (o.compress < 0) return null;
    if (o.compress != 0) {
        const level = std.enums.fromInt(Document.Files.CompressLevel, o.compress - 1) orelse return null;
        opts.compress = level.options();
    }
    opts.encryption = switch (o.password) {
        0 => .keep,
        1 => .remove,
        2 => .{ .protect = .{
            .user_password = if (o.user_password) |p| std.mem.span(p) else "",
            .owner_password = if (o.owner_password) |p| std.mem.span(p) else "",
            .allow = .{ .print = !o.deny_print, .copy = !o.deny_copy, .edit = !o.deny_edit },
        } },
        else => return null,
    };
    return opts;
}

fn rewriteExOptions(o: RewriteExOptions) ?Document.Files.RewriteOptions {
    var opts = rewriteOptions(o.base) orelse return null;
    if (o.has_custom_compress) {
        if (o.garbage < 0 or o.garbage > 4) return null;
        if (o.image_dpi < 0 or o.jpeg_quality < 0 or o.jpeg_quality > 100) return null;
        opts.compress = .{
            .garbage = @intCast(o.garbage),
            .object_streams = o.object_streams,
            .max_effort = o.max_effort,
            .clean_content = o.clean_content,
            .sanitize = o.sanitize,
            .subset_fonts = o.subset_fonts,
            .image_dpi = if (o.image_dpi > 0) @intCast(@min(o.image_dpi, 65535)) else null,
            .jpeg_quality = if (o.jpeg_quality > 0) @intCast(o.jpeg_quality) else null,
            .grayscale = o.grayscale,
        };
    }
    if (o.has_mark) {
        const placement = std.enums.fromInt(Document.Placement, o.mark_placement) orelse return null;
        if (!(o.mark_size > 0) or !(o.mark_opacity > 0 and o.mark_opacity <= 1.0)) return null;
        var marks: Document.Files.Marks = .{
            .mark = .{
                .size = o.mark_size,
                .rgb = o.mark_rgb,
                .opacity = o.mark_opacity,
                .place = placement,
                .margin = @max(0, o.mark_margin),
                .at = .{ o.mark_at_x, o.mark_at_y },
            },
            .bates = if (o.is_bates) .{
                .start = if (o.bates_start >= 0) @intCast(o.bates_start) else 0,
                .digits = @intCast(std.math.clamp(o.bates_digits, 1, 12)),
            } else null,
        };
        marks.setText(if (o.mark_text) |t| std.mem.span(t) else "");
        opts.marks = marks;
    }
    if (o.has_cut) {
        if (o.cut_cols < 0 or o.cut_rows < 0 or o.cut_overlap < 0) return null;
        const grid: ?[2]u8 = if (o.cut_cols > 0 and o.cut_rows > 0)
            .{ @intCast(@min(o.cut_cols, 16)), @intCast(@min(o.cut_rows, 16)) }
        else
            null;
        opts.cut = .{ .grid = grid, .overlap = o.cut_overlap, .rtl = o.cut_rtl };
    }
    if (o.has_n_up and o.has_poster) return null;
    if (o.has_n_up) {
        const n = o.n_up_per_sheet;
        if (n != 2 and n != 4 and n != 6 and n != 9 and n != 16) return null;
        if (o.n_up_margin < 0) return null;
        const sheet: ?[2]f32 = if (o.n_up_sheet_w > 0 and o.n_up_sheet_h > 0) .{ o.n_up_sheet_w, o.n_up_sheet_h } else null;
        opts.impose = .{ .n_up = .{ .per_sheet = @intCast(n), .sheet = sheet, .margin = o.n_up_margin, .borders = o.n_up_borders } };
    } else if (o.has_poster) {
        if (!(o.poster_sheet_w > 0 and o.poster_sheet_h > 0)) return null;
        const fit: ?Document.Files.Poster.Fit = switch (o.poster_fit_axis) {
            0 => null,
            1 => .{ .across = @intCast(std.math.clamp(o.poster_fit_count, 1, 20)) },
            2 => .{ .down = @intCast(std.math.clamp(o.poster_fit_count, 1, 20)) },
            else => return null,
        };
        if (fit == null and !(o.poster_scale > 0)) return null;
        opts.impose = .{ .poster = .{
            .sheet = .{ o.poster_sheet_w, o.poster_sheet_h },
            .scale = if (o.poster_scale > 0) o.poster_scale else 2,
            .fit = fit,
            .margin = @max(0, o.poster_margin),
            .overlap = @max(0, o.poster_overlap),
            .marks = o.poster_marks,
        } };
    }
    return opts;
}

fn rewriteFailed(ctx: *mupdf.Ctx, e: anyerror, err: []u8) Status {
    const msg: []const u8 = switch (e) {
        error.PasswordTooLong => "The password is too long",
        error.RewriteFailed => return common.caughtFailed(ctx, err, .save_failed),
        error.OutOfMemory => return .out_of_memory,
        else => @errorName(e),
    };
    common.setErr(err, msg);
    return .save_failed;
}

pub export fn tpz_rewrite_ex(src: ?*const Source, dst: ?*Dest, options: ?*const RewriteExOptions, err: ?[*]u8, err_len: usize) Status {
    const buf = common.errBuf(err, err_len);
    const s = Source.files(src) orelse return .invalid_argument;
    const d = dst orelse return .invalid_argument;
    const opts = rewriteExOptions(if (options) |o| o.* else .{}) orelse return .invalid_argument;
    const ctx = Document.Files.newContext(common.io()) orelse return .out_of_memory;
    defer ctx.deinit();
    var bytes: []u8 = &.{};
    Document.Files.rewrite(common.io(), ctx, s, d.begin(&bytes), opts) catch |e| return rewriteFailed(ctx, e, buf);
    d.finish(bytes);
    return .ok;
}

pub export fn tpz_merge(sources: ?[*]const Source, count: i32, dst: ?*Dest, err: ?[*]u8, err_len: usize) Status {
    const buf = common.errBuf(err, err_len);
    if (count <= 0) return .invalid_argument;
    const n: usize = @intCast(count);
    const given = (sources orelse return .invalid_argument)[0..n];
    const d = dst orelse return .invalid_argument;
    const list = allocator.alloc(Document.Files.Source, n) catch return .out_of_memory;
    defer allocator.free(list);
    for (given, list) |*src, *s| s.* = Source.files(src) orelse return .invalid_argument;
    const ctx = Document.Files.newContext(common.io()) orelse return .out_of_memory;
    defer ctx.deinit();
    var bytes: []u8 = &.{};
    Document.Files.merge(common.io(), ctx, list, d.begin(&bytes)) catch return common.caughtFailed(ctx, buf, .save_failed);
    d.finish(bytes);
    return .ok;
}

pub const Split = struct {
    ctx: *mupdf.Ctx,
    splitter: Document.Files.Splitter,
};

pub export fn tpz_split_open(src: ?*const Source, out: *?*Split, err: ?[*]u8, err_len: usize) Status {
    out.* = null;
    const buf = common.errBuf(err, err_len);
    const from = Source.files(src) orelse return .invalid_argument;
    const s = allocator.create(Split) catch return .out_of_memory;
    const ctx = Document.Files.newContext(common.io()) orelse {
        allocator.destroy(s);
        return .out_of_memory;
    };
    const splitter = Document.Files.Splitter.open(ctx, from) catch {
        const st = common.caughtFailed(ctx, buf, .open_failed);
        ctx.deinit();
        allocator.destroy(s);
        return st;
    };
    s.* = .{ .ctx = ctx, .splitter = splitter };
    out.* = s;
    return .ok;
}

pub export fn tpz_split_page_count(split: ?*const Split) i32 {
    const s = split orelse return 0;
    return @intCast(s.splitter.page_count);
}

pub export fn tpz_split_part(split: ?*Split, pages: ?[*]const i32, count: i32, dst: ?*Dest, err: ?[*]u8, err_len: usize) Status {
    const buf = common.errBuf(err, err_len);
    const s = split orelse return .invalid_argument;
    const d = dst orelse return .invalid_argument;
    const idx = common.pageIndices(pages, count) catch |e| return common.status(e);
    defer allocator.free(idx);
    var bytes: []u8 = &.{};
    s.splitter.write(allocator, common.io(), idx, d.begin(&bytes)) catch |e| return switch (e) {
        error.InvalidPage => .out_of_range,
        error.OutOfMemory => .out_of_memory,
        else => common.caughtFailed(s.ctx, buf, .save_failed),
    };
    d.finish(bytes);
    return .ok;
}

pub export fn tpz_split_close(split: ?*Split) void {
    const s = split orelse return;
    s.splitter.deinit();
    s.ctx.deinit();
    allocator.destroy(s);
}

pub export fn tpz_export(doc: *Document, format: i32, pages: ?[*]const i32, count: i32, dpi: i32, name: ?[*:0]const u8, dst: ?*Dest) Status {
    const fmt = std.enums.fromInt(Document.Files.Format, format) orelse return .invalid_argument;
    const d = dst orelse return .invalid_argument;
    const list = common.allOrGivenPages(doc, pages, count) catch |e| return common.status(e);
    defer allocator.free(list);
    if (list.len == 0) return .invalid_argument;
    var bytes: []u8 = &.{};
    const to = d.begin(&bytes);
    const stem = if (name) |n| std.mem.span(n) else switch (to) {
        .path => |p| std.Io.Dir.path.stem(p),
        .bytes => "page",
    };
    const clamped_dpi: u16 = if (dpi > 0) @intCast(std.math.clamp(dpi, 36, 1200)) else 150;
    doc.exportTo(list, to, .{ .format = fmt, .dpi = clamped_dpi }, stem) catch |e| return common.failed(e, .save_failed);
    d.finish(bytes);
    return .ok;
}

pub const CompareChange = extern struct {
    kind: i32,
    old_page: i32,
    new_page: i32,
    label: [*:0]const u8,
    y: f32,
};

pub const CompareResult = extern struct {
    inserted: i32,
    deleted: i32,
    replaced: i32,
    pages_added: i32,
    pages_removed: i32,
    changes: ?[*]const CompareChange,
    change_count: i32,
};

fn compareErr(e: Document.Files.CompareError, ctx: *mupdf.Ctx, buf: []u8) Status {
    const msg: []const u8 = switch (e) {
        error.NoText => "One of the PDFs has no text to compare",
        error.TooDifferent => "The PDFs are too different to compare",
        error.Canceled => "Comparison was canceled",
        error.OutOfMemory => return .out_of_memory,
        error.OpenFailed => blk: {
            const m = mupdf.caughtMessage(ctx);
            break :blk if (m.len > 0) m else "Could not open PDF for comparison";
        },
        else => blk: {
            const m = mupdf.caughtMessage(ctx);
            break :blk if (m.len > 0) m else "Comparison failed";
        },
    };
    common.setErr(buf, msg);
    return if (e == error.OpenFailed) .open_failed else .read_failed;
}

fn packComparison(comparison: *const Document.Files.Comparison, out: *?*CompareResult) Status {
    const n = comparison.count();
    const labels = allocator.alloc([:0]u8, n) catch return .out_of_memory;
    var made: usize = 0;
    defer {
        for (labels[0..made]) |l| allocator.free(l);
        allocator.free(labels);
    }
    var builder: BlockBuilder(CompareResult) = .{};
    builder.addArray(CompareChange, n);
    for (0..n) |i| {
        labels[i] = comparison.label(allocator, .{}, i) catch return .out_of_memory;
        made += 1;
        builder.addStr(labels[i]);
    }
    var block = builder.build(1) orelse return .out_of_memory;
    const change_slice: []CompareChange = if (n > 0) block.take(CompareChange, n) else &.{};
    for (0..n) |i| {
        const old_spot = comparison.spot(.old, i);
        const new_spot = comparison.spot(.new, i);
        change_slice[i] = .{
            .kind = @backingInt(comparison.kind(i)),
            .old_page = if (old_spot) |s| @intCast(s.page) else -1,
            .new_page = if (new_spot) |s| @intCast(s.page) else -1,
            .label = block.string(labels[i]),
            .y = if (new_spot) |s| s.y else if (old_spot) |s| s.y else 0,
        };
    }
    const sum = comparison.summary();
    block.items[0] = .{
        .inserted = @intCast(sum.inserted),
        .deleted = @intCast(sum.deleted),
        .replaced = @intCast(sum.replaced),
        .pages_added = @intCast(sum.pages_added),
        .pages_removed = @intCast(sum.pages_removed),
        .changes = if (change_slice.len > 0) change_slice.ptr else null,
        .change_count = @intCast(n),
    };
    out.* = &block.items[0];
    return .ok;
}

const Held = struct {
    data: [:0]u8,
    is_path: bool,
    password: ?[:0]u8,

    fn init(src: Document.Files.Source) std.mem.Allocator.Error!Held {
        const is_path = src.from == .path;
        const d = try allocator.dupeSentinel(u8, switch (src.from) {
            .path => |p| p,
            .bytes => |b| b,
        }, 0);
        errdefer allocator.free(d);
        return .{ .data = d, .is_path = is_path, .password = if (src.password) |p| try allocator.dupeSentinel(u8, p, 0) else null };
    }

    fn source(self: Held) Document.Files.Source {
        return .{ .from = if (self.is_path) .{ .path = self.data } else .{ .bytes = self.data }, .password = self.password };
    }

    fn deinit(self: Held) void {
        allocator.free(self.data);
        if (self.password) |p| {
            std.crypto.secureZero(u8, p);
            allocator.free(p);
        }
    }
};

pub const Comparison = struct {
    analysis: Document.Files.Comparison,
    sides: [2]Held,

    fn sources(self: *const Comparison) [2]Document.Files.Source {
        return .{ self.sides[0].source(), self.sides[1].source() };
    }
};

pub export fn tpz_compare_analyze(old: ?*const Source, new: ?*const Source, out: *?*Comparison, err: ?[*]u8, err_len: usize) Status {
    out.* = null;
    const buf = common.errBuf(err, err_len);
    const o = Source.files(old) orelse return .invalid_argument;
    const n = Source.files(new) orelse return .invalid_argument;
    const self = allocator.create(Comparison) catch return .out_of_memory;
    self.sides[0] = Held.init(o) catch {
        allocator.destroy(self);
        return .out_of_memory;
    };
    self.sides[1] = Held.init(n) catch {
        self.sides[0].deinit();
        allocator.destroy(self);
        return .out_of_memory;
    };
    const ctx = Document.Files.newContext(common.io()) orelse {
        for (self.sides) |s| s.deinit();
        allocator.destroy(self);
        return .out_of_memory;
    };
    defer ctx.deinit();
    const sides = self.sources();
    self.analysis = Document.Files.analyze(allocator, common.io(), ctx, sides[0], sides[1], null) catch |e| {
        for (self.sides) |s| s.deinit();
        allocator.destroy(self);
        return compareErr(e, ctx, buf);
    };
    out.* = self;
    return .ok;
}

pub export fn tpz_comparison_result(cmp: ?*const Comparison, out: *?*CompareResult) Status {
    out.* = null;
    const c = cmp orelse return .invalid_argument;
    return packComparison(&c.analysis, out);
}

pub export fn tpz_comparison_write_report(
    cmp: ?*const Comparison,
    old_name: ?[*:0]const u8,
    new_name: ?[*:0]const u8,
    dst: ?*Dest,
    err: ?[*]u8,
    err_len: usize,
) Status {
    const buf = common.errBuf(err, err_len);
    const c = cmp orelse return .invalid_argument;
    const d = dst orelse return .invalid_argument;
    if (c.analysis.summary().identical()) {
        common.setErr(buf, "The documents have identical text");
        return .invalid_argument;
    }
    const sides = c.sources();
    const names: [2][]const u8 = .{
        if (old_name) |n| std.mem.span(n) else sides[0].name() orelse "old.pdf",
        if (new_name) |n| std.mem.span(n) else sides[1].name() orelse "new.pdf",
    };
    const ctx = Document.Files.newContext(common.io()) orelse return .out_of_memory;
    defer ctx.deinit();
    var bytes: []u8 = &.{};
    c.analysis.writeReport(common.io(), ctx, sides, names, d.begin(&bytes), .{}, null) catch |e| return compareErr(e, ctx, buf);
    d.finish(bytes);
    return .ok;
}

pub export fn tpz_comparison_free(cmp: ?*Comparison) void {
    const c = cmp orelse return;
    c.analysis.deinit();
    for (c.sides) |s| s.deinit();
    allocator.destroy(c);
}
