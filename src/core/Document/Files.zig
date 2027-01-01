//! Work on PDF files, on disk or in memory, without a document open: rewriting, merging,
//! splitting and converting. Each call may run on any thread, with a context of its own from
//! `newContext`; read failures with `mupdf.caughtMessage`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const mc = @import("mupdf_c");
const mupdf = @import("../mupdf.zig");
const Write = @import("Write.zig");
const Compare = @import("Compare.zig");

/// A file written beside `dest`, then moved over it, so that a failure leaves `dest` as it
/// was, and the file written may be the one read. Named its own, so a write stopped but
/// still going doesn't meet the next one.
pub const Beside = struct {
    buf: [Io.Dir.max_path_bytes]u8 = undefined,
    len: usize = 0,

    pub fn init(io: Io, dest: []const u8) error{NameTooLong}!Beside {
        var b: Beside = .{};
        var tag: [4]u8 = undefined;
        io.random(&tag);
        b.len = (std.fmt.bufPrintSentinel(&b.buf, "{s}.{x}.tpz.tmp", .{ dest, &tag }, 0) catch return error.NameTooLong).len;
        return b;
    }

    pub fn path(b: *const Beside) [:0]const u8 {
        return b.buf[0..b.len :0];
    }

    pub fn commit(b: *const Beside, io: Io, dest: [:0]const u8) !void {
        try Io.Dir.renameAbsolute(b.path(), dest, io);
    }

    pub fn abandon(b: *const Beside, io: Io) void {
        Io.Dir.deleteFileAbsolute(io, b.path()) catch {};
    }
};

/// A PDF to read, a file or its bytes, which stay the caller's, and the password that opens
/// it if it's protected
pub const Source = struct {
    from: From,
    password: ?[:0]const u8 = null,

    pub const From = union(enum) {
        path: [:0]const u8,
        bytes: []const u8,
    };

    /// The file's name, as a report titles it; null for bytes
    pub fn name(s: Source) ?[]const u8 {
        return switch (s.from) {
            .path => |p| Io.Dir.path.basename(p),
            .bytes => null,
        };
    }
};

/// Where to write a PDF: a file, or bytes from malloc for the caller
pub const Dest = Write.Dest;

/// `dest` to write to: bytes as they are, a file beside its path, for `commit` to move over
/// it, so that a failure leaves it as it was, and it may be the file read
pub const Out = struct {
    dest: Dest,
    beside: Beside = .{},

    pub fn init(io: Io, dest: Dest) error{NameTooLong}!Out {
        return .{ .dest = dest, .beside = switch (dest) {
            .path => |p| try .init(io, p),
            .bytes => .{},
        } };
    }

    /// Where to write; points into `o`
    pub fn to(o: *const Out) Dest {
        return switch (o.dest) {
            .path => .{ .path = o.beside.path() },
            .bytes => o.dest,
        };
    }

    pub fn commit(o: *const Out, io: Io) !void {
        switch (o.dest) {
            .path => |p| try o.beside.commit(io, p),
            .bytes => {},
        }
    }

    pub fn abandon(o: *const Out, io: Io) void {
        switch (o.dest) {
            .path => o.beside.abandon(io),
            .bytes => {},
        }
    }
};

/// A password for MuPDF
pub fn cPassword(password_z: ?[:0]const u8) ?[*:0]const u8 {
    return if (password_z) |p| p.ptr else null;
}

/// Compress tool options, as `mutool clean`
pub const CompressOptions = struct {
    /// 0 to 4, cumulative: drop unused objects, renumber, merge duplicate objects, merge
    /// duplicate streams
    garbage: u3 = 3,
    object_streams: bool = true,
    max_effort: bool = false,
    clean_content: bool = false,
    sanitize: bool = false,
    subset_fonts: bool = false,
    /// Downsample images above 1.5 times this DPI to it
    image_dpi: ?u16 = null,
    /// Recompress colour and gray images as JPEG at this quality when smaller
    jpeg_quality: ?u8 = null,
    /// Convert all colours to gray
    grayscale: bool = false,
};

/// Levels of compression, each smaller than the one before
pub const CompressLevel = enum {
    /// Pages look the same
    lossless,
    /// Images at 150 dpi
    balanced,
    /// Images at 100 dpi, in lower quality
    smallest,

    pub fn options(level: CompressLevel) CompressOptions {
        return switch (level) {
            .lossless => .{},
            .balanced => .{ .clean_content = true, .image_dpi = 150, .jpeg_quality = 75 },
            .smallest => .{ .garbage = 4, .max_effort = true, .clean_content = true, .sanitize = true, .image_dpi = 100, .jpeg_quality = 50 },
        };
    }
};

/// Defaults only drop unused objects and compress streams
pub const RewriteOptions = struct {
    compress: CompressOptions = .{ .garbage = 1, .object_streams = false },
    /// Bake into page content, as `mutool bake`; they can no longer be edited
    bake_annots: bool = false,
    bake_widgets: bool = false,
    /// Regenerate field appearances, for viewers that show stale ones blank
    redraw_fields: bool = false,
    encryption: Encryption = .keep,
    /// Draw a watermark or Bates numbers into every page
    marks: ?Marks = null,
    /// Set to the source's page count, as for Bates numbers to go on in the next file
    page_count: ?*usize = null,
    /// Cut each page into pieces, each a page of its own
    cut: ?Cut = null,
    /// Write the pages onto new sheets, several to one or one over several, after the rest
    impose: ?Imposition = null,
};

pub const Marks = Write.Marks;
pub const NUp = Write.NUp;
pub const Imposition = Write.Imposition;
pub const NUpLayout = Write.Layout;
pub const Cut = Write.Cut;
pub const Poster = Write.Poster;
pub const CompareMode = Compare.Mode;
pub const CompareSummary = Compare.Summary;
pub const CompareLabels = Compare.Labels;
pub const CompareError = Compare.Error;
pub const Comparison = Compare.Comparison;
pub const CompareVersion = Compare.Version;
pub const CompareMark = Compare.Mark;
pub const Raster = Compare.Raster;

/// Two PDFs compared in `mode`, to review; on any thread, with its own `ctx`
pub const analyze = Compare.analyze;

/// Two PDFs compared in `mode`, in a report at `dest`
pub const compare = Compare.compare;

/// Premultiplied RGBA overlays of the pixels that differ in a pair of rendered pages
pub const diffRgba = Compare.diffRgba;

/// Scale (px/pt) used to compare a pair of pages in visual mode
pub const visualCompareScale = Compare.visualScale;

pub const Encryption = union(enum) {
    keep,
    remove,
    protect: Protection,
};

/// AES-256 encryption settings
pub const Protection = struct {
    /// Required to open; empty for none
    user_password: []const u8 = "",
    /// Lifts restrictions; empty means the user password
    owner_password: []const u8 = "",
    allow: Permissions = .{},
};

/// Advisory: enforced only by cooperating readers
pub const Permissions = struct {
    print: bool = true,
    copy: bool = true,
    /// Annotate, fill forms and change pages
    edit: bool = true,
};

/// MuPDF's password limit, in bytes
pub const MAX_PASSWORD = 127;

/// Standalone context for document-independent work on another thread, such as
/// `rewrite`; free with `freeContext`
pub fn newContext(io: Io) ?*mupdf.Ctx {
    return mupdf.Ctx.init(io, 0);
}

/// As `rewrite`, on any thread; read failures with `mupdf.caughtMessage`. A file is
/// written beside `dest`, then moved over it, which may be the source
pub fn rewrite(io: Io, ctx: *mupdf.Ctx, src: Source, dest: Dest, opts: RewriteOptions) !void {
    var out: Out = try .init(io, dest);
    errdefer out.abandon(io);
    try rewriteWith(ctx, src, out.to(), opts);
    out.commit(io) catch return error.RewriteFailed;
}

fn rewriteWith(ctx: *mupdf.Ctx, src: Source, dest: Dest, opts: RewriteOptions) !void {
    const co = opts.compress;
    var w = mc.pdf_default_write_options;
    defer std.crypto.secureZero(u8, std.mem.asBytes(&w));
    w.do_compress = 1;
    w.do_compress_images = 1;
    w.do_compress_fonts = 1;
    w.do_garbage = @min(co.garbage, 4);
    w.do_use_objstms = @intFromBool(co.object_streams);
    w.compression_effort = if (co.max_effort) 100 else 0;
    w.do_clean = @intFromBool(co.clean_content);
    w.do_sanitize = @intFromBool(co.sanitize);
    switch (opts.encryption) {
        .keep => w.do_encrypt = mc.PDF_ENCRYPT_KEEP,
        .remove => w.do_encrypt = mc.PDF_ENCRYPT_NONE,
        .protect => |p| {
            if (p.user_password.len > MAX_PASSWORD or p.owner_password.len > MAX_PASSWORD) return error.PasswordTooLong;
            w.do_encrypt = mc.PDF_ENCRYPT_AES_256;
            var perms: c_int = ~@as(c_int, 0);
            if (!p.allow.print) perms &= ~@as(c_int, mc.PDF_PERM_PRINT | mc.PDF_PERM_PRINT_HQ);
            if (!p.allow.copy) perms &= ~@as(c_int, mc.PDF_PERM_COPY);
            if (!p.allow.edit) perms &= ~@as(c_int, mc.PDF_PERM_MODIFY | mc.PDF_PERM_ANNOTATE | mc.PDF_PERM_FORM | mc.PDF_PERM_ASSEMBLE);
            w.permissions = perms;
            const owner = if (p.owner_password.len > 0) p.owner_password else p.user_password;
            @memcpy(w.upwd_utf8[0..p.user_password.len], p.user_password);
            w.upwd_utf8[p.user_password.len] = 0;
            @memcpy(w.opwd_utf8[0..owner.len], owner);
            w.opwd_utf8[owner.len] = 0;
        },
    }

    var quality_buf: [4]u8 = undefined;
    var images: mc.pdf_image_rewriter_options = std.mem.zeroes(mc.pdf_image_rewriter_options);
    images.recompress_when = mc.FZ_RECOMPRESS_WHEN_SMALLER;
    if (co.image_dpi) |dpi| {
        const to: c_int = dpi;
        inline for (.{ "color_lossless", "color_lossy", "gray_lossless", "gray_lossy", "bitonal" }) |kind| {
            @field(images, kind ++ "_image_subsample_method") = mc.FZ_SUBSAMPLE_BICUBIC;
            @field(images, kind ++ "_image_subsample_threshold") = to + @divTrunc(to, 2);
            @field(images, kind ++ "_image_subsample_to") = to;
        }
    }
    if (co.jpeg_quality) |q| {
        const quality = std.fmt.bufPrintSentinel(&quality_buf, "{d}", .{@min(q, 100)}, 0) catch unreachable;
        inline for (.{ "color_lossless", "color_lossy", "gray_lossless", "gray_lossy" }) |kind| {
            @field(images, kind ++ "_image_recompress_method") = mc.FZ_RECOMPRESS_JPEG;
            @field(images, kind ++ "_image_recompress_quality") = quality.ptr;
        }
    }
    const rw: Write.Rewrite = .{
        .images = if (co.image_dpi != null or co.jpeg_quality != null) &images else null,
        .subset_fonts = co.subset_fonts,
        .grayscale = co.grayscale,
        .bake_annots = opts.bake_annots,
        .bake_widgets = opts.bake_widgets,
        .redraw_widgets = opts.redraw_fields,
        .marks = opts.marks,
        .page_count = opts.page_count,
        .cut = opts.cut,
        .impose = opts.impose,
    };
    Write.rewrite(mupdf.context(ctx), src, dest, rw, &w) catch return error.RewriteFailed;
}

/// Merge all pages of `sources`, in order, into a new PDF at `dest`, a file written beside
/// it, then moved over it; on any thread
pub fn merge(io: Io, ctx: *mupdf.Ctx, sources: []const Source, dest: Dest) !void {
    var out: Out = try .init(io, dest);
    errdefer out.abandon(io);
    Write.merge(mupdf.context(ctx), sources, out.to()) catch return error.MergeFailed;
    out.commit(io) catch return error.MergeFailed;
}

/// A PDF opened once, to write any number of parts of it, each some of its pages, without
/// parsing it again for each. Calls on one come from one thread at a time
pub const Splitter = struct {
    ctx: *mupdf.Ctx,
    pdf: *mc.pdf_document,
    page_count: usize,

    /// Bytes in `src` stay the caller's until `deinit`
    pub fn open(ctx: *mupdf.Ctx, src: Source) !Splitter {
        const fz = mupdf.context(ctx);
        const pdf = Write.openUnlocked(fz, src) catch return error.OpenFailed;
        errdefer mc.pdf_drop_document(fz, pdf);
        const count = mupdf.call(fz, .pdf_count_pages, .{pdf}) catch return error.OpenFailed;
        return .{ .ctx = ctx, .pdf = pdf, .page_count = @intCast(count) };
    }

    pub fn deinit(s: *const Splitter) void {
        mc.pdf_drop_document(mupdf.context(s.ctx), s.pdf);
    }

    /// 0-based `pages` into a new PDF at `dest`, a file written beside it, then moved over it
    pub fn write(s: *const Splitter, allocator: Allocator, io: Io, pages: []const usize, dest: Dest) !void {
        const idx = try s.indices(allocator, pages);
        defer allocator.free(idx);
        var out: Out = try .init(io, dest);
        errdefer out.abandon(io);
        Write.extractPages(mupdf.context(s.ctx), s.pdf, idx, out.to()) catch return error.ExtractFailed;
        out.commit(io) catch return error.ExtractFailed;
    }

    fn indices(s: *const Splitter, allocator: Allocator, pages: []const usize) ![]c_int {
        if (pages.len == 0) return error.InvalidPage;
        const idx = try allocator.alloc(c_int, pages.len);
        errdefer allocator.free(idx);
        for (pages, idx) |p, *i| {
            if (p >= s.page_count) return error.InvalidPage;
            i.* = @intCast(p);
        }
        return idx;
    }
};

/// Page count of `src`; on any thread
pub fn pageCount(ctx: *mupdf.Ctx, src: Source) !usize {
    return Write.pageCount(mupdf.context(ctx), src) catch return error.OpenFailed;
}

/// No restrictions on `src`, or the owner password given; required for `rewrite` to change
/// the password. On any thread
pub fn isUnrestricted(ctx: *mupdf.Ctx, src: Source) !bool {
    return Write.isUnrestricted(mupdf.context(ctx), src) catch return error.OpenFailed;
}

/// What `convert` writes, as `mutool convert`
pub const Format = enum {
    pdf,
    png,
    svg,
    cbz,
    text,
    html,
    docx,
    odt,

    /// Pages are images, drawn at a resolution
    pub fn drawn(f: Format) bool {
        return f == .png or f == .cbz;
    }

    /// One file per page, in a folder
    pub fn perPage(f: Format) bool {
        return f == .png or f == .svg;
    }

    pub fn extension(f: Format) []const u8 {
        return switch (f) {
            .text => "txt",
            else => @tagName(f),
        };
    }

    /// Images in `folder`, named after `stem` and the page number, zero-padded to sort
    /// among `page_count`: a printf format MuPDF fills in
    pub fn pagePath(f: Format, buf: []u8, folder: []const u8, stem: []const u8, page_count: usize) ![:0]u8 {
        return std.fmt.bufPrintSentinel(buf, "{s}/{s}-%0{d}d.{s}", .{ folder, stem, pageDigits(page_count), f.extension() }, 0);
    }

    /// Image of the 0-based `page`, named as `pagePath` names it
    pub fn pageName(f: Format, buf: []u8, stem: []const u8, page_count: usize, page: usize) ![:0]u8 {
        return std.fmt.bufPrintSentinel(buf, "{s}-{d:0>[3]}.{s}", .{ stem, page + 1, f.extension(), pageDigits(page_count) }, 0);
    }

    fn pageDigits(page_count: usize) usize {
        return std.math.log10_int(@max(page_count, 1)) + 1;
    }
};

pub const Conversion = struct {
    format: Format,
    /// For drawn pages
    dpi: u16 = 150,

    /// MuPDF's writer
    pub fn writer(to: Conversion) [*:0]const u8 {
        return @tagName(to.format);
    }

    /// MuPDF's writer options: the resolution of drawn pages, or PDF compression
    pub fn options(to: Conversion, buf: []u8) [:0]const u8 {
        if (to.format.drawn()) return std.fmt.bufPrintSentinel(buf, "resolution={d}", .{to.dpi}, 0) catch "";
        return if (to.format == .pdf) "compress" else "";
    }
};

/// Convert `pages` (null = all pages) of `src_path_z` to `dest_path_z`. A destination naming
/// pages with `%d` is a file per page, each written in place; any other is written beside
/// it, then moved over it
pub fn convert(
    allocator: Allocator,
    io: Io,
    ctx: *mupdf.Ctx,
    src_path_z: [:0]const u8,
    pages: ?[]const usize,
    dest_path_z: [:0]const u8,
    to: Conversion,
) !void {
    if (to.format.perPage() and std.mem.findScalar(u8, dest_path_z, '%') != null) return convertTo(allocator, ctx, src_path_z, pages, dest_path_z, to);
    var beside: Beside = try .init(io, dest_path_z);
    errdefer beside.abandon(io);
    try convertTo(allocator, ctx, src_path_z, pages, beside.path(), to);
    beside.commit(io, dest_path_z) catch return error.ExportFailed;
}

fn convertTo(
    allocator: Allocator,
    ctx: *mupdf.Ctx,
    src_path_z: [:0]const u8,
    pages: ?[]const usize,
    dest_path_z: [:0]const u8,
    to: Conversion,
) !void {
    const fz = mupdf.context(ctx);
    const doc = (mupdf.call(fz, .open_document_sharing_delete, .{src_path_z.ptr}) catch return error.ExportFailed) orelse return error.ExportFailed;
    defer mc.fz_drop_document(fz, doc);
    if ((mupdf.call(fz, .fz_needs_password, .{doc}) catch 0) != 0) {
        return mupdf.fail(fz, "Document requires a password") catch return error.ExportFailed;
    }
    if ((mupdf.call(fz, .fz_is_document_reflowable, .{doc}) catch 0) != 0) {
        mupdf.call(fz, .fz_layout_document, .{ doc, @as(f32, 595), @as(f32, 842), @as(f32, 12) }) catch return error.ExportFailed;
    }
    const count: usize = @intCast(mupdf.call(fz, .fz_count_pages, .{doc}) catch return error.ExportFailed);
    if (count == 0) return error.ExportFailed;

    // PDF -> PDF copies pages whole, preserving links, forms and annotations
    if (to.format == .pdf) if (mc.pdf_specifics(fz, doc)) |pdf| {
        const idx = try allocator.alloc(c_int, if (pages) |p| p.len else count);
        defer allocator.free(idx);
        if (pages) |p| {
            for (p, idx) |pg, *dst| dst.* = @intCast(@min(pg, count - 1));
        } else {
            for (idx, 0..) |*dst, i| dst.* = @intCast(i);
        }
        Write.extractPages(fz, pdf, idx, .{ .path = dest_path_z }) catch return error.ExportFailed;
        return;
    };

    var options_buf: [32]u8 = undefined;
    const ex = Write.Export.begin(allocator, fz, dest_path_z, to.writer(), to.options(&options_buf)) catch return error.ExportFailed;
    errdefer ex.abandon(allocator, fz);
    if (pages) |p| {
        for (p) |pg| {
            if (pg < count) ex.page(fz, doc, pg) catch return error.ExportFailed;
        }
    } else {
        for (0..count) |pg| {
            ex.page(fz, doc, pg) catch return error.ExportFailed;
        }
    }
    ex.end(allocator, fz) catch return error.ExportFailed;
}

/// What a file is, read without laying out its pages
pub const Properties = struct {
    is_pdf: bool = false,
    needs_password: bool = false,
    /// PDFs only, once unlocked
    page_count: ?usize = null,
};

pub fn inspect(ctx: *mupdf.Ctx, path_z: [:0]const u8) ?Properties {
    const fz = ctx.fz;
    const doc = mupdf.call(fz, .open_document_sharing_delete, .{path_z.ptr}) catch return null orelse return null;
    defer mc.fz_drop_document(fz, doc);
    const pdf = mc.pdf_specifics(fz, doc);
    var out: Properties = .{
        .is_pdf = pdf != null,
        .needs_password = (mupdf.call(fz, .fz_needs_password, .{doc}) catch 0) != 0,
    };
    if (pdf != null and !out.needs_password) {
        if (mupdf.call(fz, .pdf_count_pages, .{pdf}) catch null) |n| out.page_count = @intCast(@max(n, 0));
    }
    return out;
}

/// Outcome counts for batch file operations.
pub const Outcome = struct {
    succeeded: usize = 0,
    failed: usize = 0,

    fn count(out: *Outcome, written: anyerror!void) void {
        if (written) |_| out.succeeded += 1 else |_| out.failed += 1;
    }
};

/// `dest` for a single source, else `name` from `fmt` in the folder `dest`
pub fn destFor(buf: []u8, single: bool, dest: [:0]const u8, comptime fmt: []const u8, args: anytype) ?[:0]const u8 {
    if (single) return dest;
    return std.fmt.bufPrintSentinel(buf, "{s}/" ++ fmt, .{dest} ++ args, 0) catch null;
}

/// Rewrite each of `sources`, files: to `dest` for one, else into the folder `dest`, named after
/// each with `suffix`. Bates numbers go on from one file to the next
pub fn rewriteAll(io: Io, ctx: *mupdf.Ctx, sources: []const Source, dest: [:0]const u8, suffix: []const u8, given: RewriteOptions) Outcome {
    var opts = given;
    var out: Outcome = .{};
    for (sources) |src| {
        var buf: [Io.Dir.max_path_bytes]u8 = undefined;
        const path = destFor(&buf, sources.len == 1, dest, "{s}-{s}.pdf", .{ Io.Dir.path.stem(src.from.path), suffix }) orelse {
            out.failed += 1;
            continue;
        };
        var count: usize = 0;
        opts.page_count = &count;
        const written = rewrite(io, ctx, src, .{ .path = path }, opts);
        if (written) |_| {
            if (opts.marks) |*m| if (m.bates) |*b| {
                b.start += count;
            };
        } else |_| {}
        out.count(written);
    }
    return out;
}

/// How `split` divides a file
pub const Split = union(enum) {
    /// These 0-based pages, into one file
    pages: []const usize,
    /// Into parts of this many pages each
    every: usize,
    each_page,
};

/// `src` split as `how`, opened once: into `dest`, or for parts into the folder `dest`,
/// named after `src` and numbered to sort
pub fn split(allocator: Allocator, io: Io, ctx: *mupdf.Ctx, src: [:0]const u8, password_z: ?[:0]const u8, how: Split, dest: [:0]const u8) Outcome {
    var out: Outcome = .{};
    const splitter = Splitter.open(ctx, .{ .from = .{ .path = src }, .password = password_z }) catch {
        out.failed += 1;
        return out;
    };
    defer splitter.deinit();
    const page_count = splitter.page_count;
    const step: usize, const label = switch (how) {
        .pages => |pages| {
            out.count(splitter.write(allocator, io, pages, .{ .path = dest }));
            return out;
        },
        .every => |n| .{ @max(n, 1), "part" },
        .each_page => .{ 1, "page" },
    };
    const parts = (page_count + step - 1) / step;
    const digits = std.math.log10_int(@max(parts, 1)) + 1;
    const stem = Io.Dir.path.stem(src);
    for (0..parts) |part| {
        const start = part * step;
        const pages = allocator.alloc(usize, @min(start + step, page_count) - start) catch {
            out.failed += 1;
            continue;
        };
        defer allocator.free(pages);
        for (pages, start..) |*p, i| p.* = i;
        var buf: [Io.Dir.max_path_bytes]u8 = undefined;
        const path = std.fmt.bufPrintSentinel(&buf, "{s}/{s}-{s}-{d:0>[4]}.pdf", .{ dest, stem, label, part + 1, digits }, 0) catch {
            out.failed += 1;
            continue;
        };
        out.count(splitter.write(allocator, io, pages, .{ .path = path }));
    }
    return out;
}

/// Convert each of `sources`, `pages` of a single one, to `dest`, or into the folder `dest`
/// for several, or for a file per page, numbered among `page_count`
pub fn convertAll(allocator: Allocator, io: Io, ctx: *mupdf.Ctx, sources: []const [:0]const u8, pages: ?[]const usize, page_count: usize, dest: [:0]const u8, to: Conversion) Outcome {
    var out: Outcome = .{};
    for (sources) |src| {
        const stem = Io.Dir.path.stem(src);
        var buf: [Io.Dir.max_path_bytes]u8 = undefined;
        const path = (if (to.format.perPage())
            to.format.pagePath(&buf, dest, stem, page_count) catch null
        else
            destFor(&buf, sources.len == 1, dest, "{s}.{s}", .{ stem, to.format.extension() })) orelse {
            out.failed += 1;
            continue;
        };
        out.count(convert(allocator, io, ctx, src, if (sources.len == 1) pages else null, path, to));
    }
    return out;
}
