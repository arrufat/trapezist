//! Saving, copying and rewriting PDFs, and exporting pages to other formats.
//! Throwing MuPDF calls go through the shim and fail with error.MuPdf.

const std = @import("std");
const Allocator = std.mem.Allocator;
const mc = @import("mupdf_c");
const mupdf = @import("../mupdf.zig");
const Edit = @import("Edit.zig");
const Files = @import("Files.zig");

const Context = mc.fz_context;
const Pdf = mc.pdf_document;
pub const Error = mupdf.Error || Allocator.Error;

/// Compressed, unused objects dropped
fn wholeFile() mc.pdf_write_options {
    var opts = mc.pdf_default_write_options;
    opts.do_compress = 1;
    opts.do_garbage = 1;
    return opts;
}

/// Save `pdf` at `path`, with only its changes appended when `incremental`
pub fn save(fz: *Context, pdf: *Pdf, path: [*:0]const u8, incremental: bool) mupdf.Error!void {
    var opts = if (incremental) mc.pdf_default_write_options else wholeFile();
    opts.do_incremental = @intFromBool(incremental);
    try mupdf.call(fz, .pdf_save_document, .{ pdf, path, &opts });
    // MuPDF keeps the length the file had when opened, and the next incremental save cuts
    // the file back to it, losing this one's changes. Measured again as opening does, it
    // stays the same after a save to another file.
    if (incremental) if (pdf.file) |file| {
        try mupdf.call(fz, .fz_seek, .{ file, @as(i64, 0), @as(c_int, mc.SEEK_END) });
        pdf.file_size = try mupdf.call(fz, .fz_tell, .{file});
    };
}

/// `pdf` as PDF bytes in `out`, for `std.c.free`: the whole file rewritten, or with
/// `original`, the bytes `pdf` was opened from followed by its changes
pub fn saveToMemory(fz: *Context, pdf: *Pdf, original: ?*mc.fz_buffer, out: *[]u8) mupdf.Error!void {
    try writeToMemory(fz, pdf, original, out);
}

/// `pdf` as bytes from malloc: whole, or after `original` as its changes
fn writeToMemory(fz: *Context, pdf: *Pdf, original: ?*mc.fz_buffer, out: *[]u8) mupdf.Error!void {
    var opts = if (original != null) mc.pdf_default_write_options else wholeFile();
    // As pdf_save_document appends to the file: the changes' offsets count from the
    // original's start
    if (original != null) opts.do_incremental = 1;
    try writeWith(fz, pdf, original, &opts, out);
}

/// Write a new PDF at `path` holding copies of `pages` of `pdf`, in that order
pub fn extractPages(fz: *Context, pdf: *Pdf, pages: []const c_int, path: [*:0]const u8) mupdf.Error!void {
    const dst = try pagesOf(fz, pdf, pages);
    defer mc.pdf_drop_document(fz, dst);
    const opts = wholeFile();
    try mupdf.call(fz, .pdf_save_document, .{ dst, path, &opts });
}

/// As `extractPages`, to bytes from malloc
pub fn extractPagesToMemory(fz: *Context, pdf: *Pdf, pages: []const c_int, out: *[]u8) mupdf.Error!void {
    const dst = try pagesOf(fz, pdf, pages);
    defer mc.pdf_drop_document(fz, dst);
    try writeToMemory(fz, dst, null, out);
}

/// A new PDF holding copies of `pages` of `pdf`, in that order
fn pagesOf(fz: *Context, pdf: *Pdf, pages: []const c_int) mupdf.Error!*Pdf {
    const dst = try mupdf.call(fz, .pdf_create_document, .{}) orelse return mupdf.fail(fz, "Out of memory");
    errdefer mc.pdf_drop_document(fz, dst);
    const map = try mupdf.call(fz, .pdf_new_graft_map, .{dst});
    defer mc.pdf_drop_graft_map(fz, map);
    for (pages) |p| try mupdf.call(fz, .pdf_graft_mapped_page, .{ map, @as(c_int, -1), pdf, p });
    return dst;
}

/// Write a new PDF at `dest` holding copies of `pages` of the PDF at `src`
pub fn extractPagesFromFile(fz: *Context, src: [*:0]const u8, password: ?[*:0]const u8, pages: []const c_int, dest: [*:0]const u8) mupdf.Error!void {
    const doc = try openUnlocked(fz, src, password);
    defer mc.pdf_drop_document(fz, doc);
    try extractPages(fz, doc, pages, dest);
}

/// As `extractPagesFromFile`, from and to bytes in memory (out for `std.c.free`)
pub fn extractPagesFromMemory(fz: *Context, src: []const u8, password: ?[*:0]const u8, pages: []const c_int, out: *[]u8) mupdf.Error!void {
    const doc = try openSourceUnlocked(fz, .{ .bytes = src }, password);
    defer mc.pdf_drop_document(fz, doc);
    try extractPagesToMemory(fz, doc, pages, out);
}

/// Merge all pages of `sources`, in order, into a new PDF at `dest`, opening any protected
/// ones with `password`
pub fn mergeFiles(fz: *Context, sources: []const Files.Source, dest: [*:0]const u8) mupdf.Error!void {
    const dst = try mupdf.call(fz, .pdf_create_document, .{}) orelse return mupdf.fail(fz, "Out of memory");
    defer mc.pdf_drop_document(fz, dst);
    for (sources) |source| {
        const src = try openUnlocked(fz, source.path.ptr, Files.cPassword(source.password));
        defer mc.pdf_drop_document(fz, src);
        const map = try mupdf.call(fz, .pdf_new_graft_map, .{dst});
        defer mc.pdf_drop_graft_map(fz, map);
        const count = try mupdf.call(fz, .pdf_count_pages, .{src});
        for (0..@intCast(count)) |p| {
            try mupdf.call(fz, .pdf_graft_mapped_page, .{ map, @as(c_int, -1), src, @as(c_int, @intCast(p)) });
        }
    }
    const opts = wholeFile();
    try mupdf.call(fz, .pdf_save_document, .{ dst, dest, &opts });
}

/// As `mergeFiles`, from memory buffers to bytes from malloc
pub fn mergeMemory(fz: *Context, sources: []const Files.MemorySource, out: *[]u8) mupdf.Error!void {
    const dst = try mupdf.call(fz, .pdf_create_document, .{}) orelse return mupdf.fail(fz, "Out of memory");
    defer mc.pdf_drop_document(fz, dst);
    for (sources) |source| {
        const src = try openSourceUnlocked(fz, .{ .bytes = source.bytes }, Files.cPassword(source.password));
        defer mc.pdf_drop_document(fz, src);
        const map = try mupdf.call(fz, .pdf_new_graft_map, .{dst});
        defer mc.pdf_drop_graft_map(fz, map);
        const count = try mupdf.call(fz, .pdf_count_pages, .{src});
        for (0..@intCast(count)) |p| {
            try mupdf.call(fz, .pdf_graft_mapped_page, .{ map, @as(c_int, -1), src, @as(c_int, @intCast(p)) });
        }
    }
    try writeToMemory(fz, dst, null, out);
}

/// Page count of the PDF at `src`
pub fn pageCountOfFile(fz: *Context, src: [*:0]const u8, password: ?[*:0]const u8) mupdf.Error!usize {
    const doc = try openUnlocked(fz, src, password);
    defer mc.pdf_drop_document(fz, doc);
    return @intCast(try mupdf.call(fz, .pdf_count_pages, .{doc}));
}

/// Page count of the PDF in `src` bytes
pub fn pageCountOfMemory(fz: *Context, src: []const u8, password: ?[*:0]const u8) mupdf.Error!usize {
    const doc = try openSourceUnlocked(fz, .{ .bytes = src }, password);
    defer mc.pdf_drop_document(fz, doc);
    return @intCast(try mupdf.call(fz, .pdf_count_pages, .{doc}));
}

/// A PDF to read: a file, or a file's bytes, which stay the caller's
pub const Source = union(enum) {
    path: [*:0]const u8,
    bytes: []const u8,
};

/// Where to write a PDF: a file, or bytes from malloc for the caller
pub const Dest = union(enum) {
    path: [*:0]const u8,
    bytes: *[]u8,
};

/// Caller drops the result
pub fn openUnlocked(fz: *Context, path: [*:0]const u8, password: ?[*:0]const u8) mupdf.Error!*Pdf {
    return openSourceUnlocked(fz, .{ .path = path }, password);
}

/// Caller drops the result
pub fn openSourceUnlocked(fz: *Context, src: Source, password: ?[*:0]const u8) mupdf.Error!*Pdf {
    const doc = switch (src) {
        .path => |path| try mupdf.call(fz, .pdf_open_document, .{path}),
        .bytes => |bytes| doc: {
            const stream = try mupdf.call(fz, .fz_open_memory, .{ bytes.ptr, bytes.len }) orelse return mupdf.fail(fz, "Out of memory");
            defer mc.fz_drop_stream(fz, stream);
            break :doc try mupdf.call(fz, .pdf_open_document_with_stream, .{stream});
        },
    } orelse return mupdf.fail(fz, "Couldn't open the document");
    errdefer mc.pdf_drop_document(fz, doc);
    // pdf_needs_password authenticates with an empty password, so the given one goes
    // last to keep owner rights
    const needs = try mupdf.call(fz, .pdf_needs_password, .{doc}) != 0;
    var ok = !needs;
    if (password) |p| if (p[0] != 0) {
        ok = try mupdf.call(fz, .pdf_authenticate_password, .{ doc, p }) != 0;
        // Wrong owner password on a PDF that opens without one
        if (!ok and !needs) ok = try mupdf.call(fz, .pdf_authenticate_password, .{ doc, "" }) != 0;
    };
    if (!ok) return mupdf.fail(fz, "Couldn't unlock the document");
    return doc;
}

/// No restrictions, or owner password given; required to change the password
fn unrestricted(fz: *Context, doc: *Pdf) bool {
    const all = [_]c_int{
        mc.FZ_PERMISSION_PRINT,    mc.FZ_PERMISSION_PRINT_HQ, mc.FZ_PERMISSION_COPY,     mc.FZ_PERMISSION_EDIT,
        mc.FZ_PERMISSION_ANNOTATE, mc.FZ_PERMISSION_FORM,     mc.FZ_PERMISSION_ASSEMBLE,
    };
    for (all) |p| if (mc.pdf_has_permission(fz, doc, @intCast(p)) == 0) return false;
    return true;
}

/// Whether the PDF at `path` has full access with `password`
pub fn isUnrestricted(fz: *Context, path: [*:0]const u8, password: ?[*:0]const u8) mupdf.Error!bool {
    return isUnrestrictedSource(fz, .{ .path = path }, password);
}

/// Whether the PDF in `src` has full access with `password`
pub fn isUnrestrictedSource(fz: *Context, src: Source, password: ?[*:0]const u8) mupdf.Error!bool {
    const doc = try openSourceUnlocked(fz, src, password);
    defer mc.pdf_drop_document(fz, doc);
    return unrestricted(fz, doc);
}

/// Whether MuPDF had to repair the PDF at `path`. Repair can happen lazily on a missing
/// object, so every page is loaded.
pub fn needsRepair(fz: *Context, path: [*:0]const u8, password: ?[*:0]const u8) mupdf.Error!bool {
    return needsRepairSource(fz, .{ .path = path }, password);
}

/// Whether MuPDF had to repair the PDF in `src`
pub fn needsRepairSource(fz: *Context, src: Source, password: ?[*:0]const u8) mupdf.Error!bool {
    const doc = try openSourceUnlocked(fz, src, password);
    defer mc.pdf_drop_document(fz, doc);
    return needsRepairDoc(fz, doc);
}

/// Whether MuPDF had to repair an already-open PDF
pub fn needsRepairDoc(fz: *Context, doc: *Pdf) mupdf.Error!bool {
    const pages = try mupdf.call(fz, .pdf_count_pages, .{doc});
    for (0..@intCast(pages)) |i| _ = try mupdf.call(fz, .pdf_lookup_page_obj, .{ doc, @as(c_int, @intCast(i)) });
    return mc.pdf_was_repaired(fz, doc) != 0;
}

/// What `rewrite` changes in a PDF before writing it
pub const Rewrite = struct {
    /// Null keeps images as they are
    images: ?*mc.pdf_image_rewriter_options = null,
    subset_fonts: bool = false,
    /// As `mutool recolor -c gray`
    grayscale: bool = false,
    /// Bake annotations into page content, as `mutool bake`
    bake_annots: bool = false,
    /// Bake form fields into page content
    bake_widgets: bool = false,
    /// Regenerate form field appearances from their values
    redraw_widgets: bool = false,
    /// Draw one into every page
    marks: ?Marks = null,
    /// Set to the source's page count
    page_count: ?*usize = null,
    /// Cut each page into pieces, each a page of its own
    cut: ?Cut = null,
    /// Write the pages onto new sheets instead, after the rest
    impose: ?Imposition = null,
};

/// The pages laid out on new sheets
pub const Imposition = union(enum) {
    /// Several to a sheet
    n_up: NUp,
    /// Each larger, over several sheets
    poster: Poster,
};

/// Each page cut into pieces, each a page of its own, as `mutool poster`: for scanned
/// spreads, or a large page read piece by piece
pub const Cut = struct {
    /// Columns and rows; null cuts each page in half across its longer side
    grid: ?[2]u8 = null,
    /// Shared by neighboring pieces, in points
    overlap: f32 = 0,
    /// Columns from the right, as for books read right to left
    rtl: bool = false,

    /// Columns and rows for a page shown `w` by `h`
    pub fn gridFor(opts: Cut, w: f32, h: f32) [2]usize {
        const g = opts.grid orelse return if (w > h) .{ 2, 1 } else .{ 1, 2 };
        return .{ @max(1, g[0]), @max(1, g[1]) };
    }

    /// Piece `col`, `row` of a page shown `w` by `h`, from its top left, y down: x0, y0,
    /// x1, y1. Pieces are all the same size, neighbors sharing the overlap.
    pub fn piece(opts: Cut, w: f32, h: f32, col: usize, row: usize) [4]f32 {
        const g = opts.gridFor(w, h);
        const x = span(w, g[0], opts.overlap, col);
        const y = span(h, g[1], opts.overlap, row);
        return .{ x[0], y[0], x[1], y[1] };
    }

    /// How many pieces a page shown `w` by `h` is cut into
    pub fn count(opts: Cut, w: f32, h: f32) usize {
        const g = opts.gridFor(w, h);
        return g[0] * g[1];
    }

    /// Piece `k` in reading order, rows from the top and columns from the left, or from
    /// the right for `rtl`, as `piece` has it
    pub fn pieceAt(opts: Cut, w: f32, h: f32, k: usize) [4]f32 {
        const cols = opts.gridFor(w, h)[0];
        const col = k % cols;
        return opts.piece(w, h, if (opts.rtl) cols - 1 - col else col, k / cols);
    }

    /// Part `i` of `n` along `len`, neighbors sharing `overlap`
    fn span(len: f32, n: usize, overlap: f32, i: usize) [2]f32 {
        if (n <= 1) return .{ 0, len };
        const ov = std.math.clamp(overlap, 0, len / 2);
        const fln: f32 = @floatFromInt(n);
        const size = (len + (fln - 1) * ov) / fln;
        const start = @as(f32, @floatFromInt(i)) * (size - ov);
        return .{ start, if (i + 1 == n) len else start + size };
    }
};

/// Each page printed larger over several sheets, to trim and glue together
pub const Poster = struct {
    /// Width and height in points, portrait; turned when that takes fewer sheets
    sheet: [2]f32 = .{ 595.28, 841.89 },
    /// The poster's size over the page's
    scale: f32 = 2,
    /// Instead of `scale`, as large as fills this many sheets across or down
    fit: ?Fit = null,
    /// Left blank around each sheet, where printers can't print and the marks go
    margin: f32 = 28.35,
    /// Printed on both of two neighboring sheets, to glue one over the other
    overlap: f32 = 28.35,
    /// Cut marks, and each sheet's place on the poster as a letter for its row and a
    /// number for its column
    marks: bool = true,

    pub const Fit = union(enum) { across: u8, down: u8 };

    pub const Sheets = struct {
        /// Sheet size, turned if it is
        width: f32,
        height: f32,
        cols: usize,
        rows: usize,
        /// The poster's size over the page's
        scale: f32,
        /// The poster's size
        poster_w: f32,
        poster_h: f32,
        /// Left blank around each sheet
        margin: f32,
        /// What each sheet holds of it, inside the margins
        area_w: f32,
        area_h: f32,
        overlap: f32,

        pub fn sheets(l: Sheets) usize {
            return l.cols * l.rows;
        }

        /// The part of the poster on sheet `col`, `row`, from its top left, y down: x0,
        /// y0, x1, y1
        pub fn part(l: Sheets, col: usize, row: usize) [4]f32 {
            const x0 = @as(f32, @floatFromInt(col)) * (l.area_w - l.overlap);
            const y0 = @as(f32, @floatFromInt(row)) * (l.area_h - l.overlap);
            return .{ x0, y0, @min(l.poster_w, x0 + l.area_w), @min(l.poster_h, y0 + l.area_h) };
        }
    };

    /// Sheets for a page shown `w` by `h`: the way round taking fewer, upright if even
    pub fn layout(opts: Poster, w: f32, h: f32) Sheets {
        var best: ?Sheets = null;
        for ([_][2]f32{ opts.sheet, .{ opts.sheet[1], opts.sheet[0] } }) |wh| {
            const l = opts.layoutOn(wh[0], wh[1], w, h);
            if (best == null or l.sheets() < best.?.sheets()) best = l;
        }
        return best.?;
    }

    fn layoutOn(opts: Poster, sw: f32, sh: f32, w: f32, h: f32) Sheets {
        const margin = std.math.clamp(opts.margin, 0, @min(sw, sh) / 4);
        const aw = sw - 2 * margin;
        const ah = sh - 2 * margin;
        const ov = std.math.clamp(opts.overlap, 0, @min(aw, ah) / 2);
        // n sheets hold n areas, less the overlaps between them
        const scale = if (opts.fit) |fit| switch (fit) {
            .across => |n| (@as(f32, @floatFromInt(@max(n, 1))) * (aw - ov) + ov) / w,
            .down => |n| (@as(f32, @floatFromInt(@max(n, 1))) * (ah - ov) + ov) / h,
        } else @max(opts.scale, 0.01);
        const pw = w * scale;
        const ph = h * scale;
        return .{
            .width = sw,
            .scale = scale,
            .height = sh,
            .cols = count(pw, aw, ov),
            .rows = count(ph, ah, ov),
            .poster_w = pw,
            .poster_h = ph,
            .margin = margin,
            .area_w = aw,
            .area_h = ah,
            .overlap = ov,
        };
    }

    /// Sheets of `area` each, sharing `overlap`, covering `len`
    fn count(len: f32, area: f32, overlap: f32) usize {
        if (len <= area + 0.01) return 1;
        return 1 + @as(usize, @intFromFloat(@ceil((len - area) / (area - overlap) - 0.001)));
    }

    /// Sheet `col`, `row`'s label, "A1" for the top left, into `buf`
    pub fn label(buf: []u8, col: usize, row: usize) [:0]const u8 {
        var letters: [8]u8 = undefined;
        var n = row + 1;
        var i: usize = letters.len;
        while (n > 0 and i > 0) {
            n -= 1;
            i -= 1;
            letters[i] = 'A' + @as(u8, @intCast(n % 26));
            n /= 26;
        }
        return std.fmt.bufPrintSentinel(buf, "{s}{d}", .{ letters[i..], col + 1 }, 0) catch "";
    }
};

/// Several pages to a sheet, in rows from the top left, each scaled to fit its cell
pub const NUp = struct {
    /// 2, 4, 6, 9 or 16; the grid and the sheet's orientation are those fitting the
    /// first page largest
    per_sheet: u8 = 2,
    /// Sheet width and height in points, either way round; null takes the first page's
    sheet: ?[2]f32 = null,
    /// Around and between the pages, in points
    margin: f32 = 0,
    /// A thin line around each page
    borders: bool = false,
};

/// A watermark, or Bates numbers, for every page
pub const Marks = struct {
    mark: Edit.TextMark,
    /// The watermark, or the numbers' prefix
    text_buf: [128]u8 = undefined,
    text_len: u8 = 0,
    /// Bates numbers from `start`, zero-padded to `digits`; null for a watermark
    bates: ?struct { start: u64, digits: u8 } = null,

    /// Cut to the buffer, at a character's start
    pub fn setText(self: *Marks, value: []const u8) void {
        var n = @min(value.len, self.text_buf.len);
        while (n < value.len and n > 0 and value[n] & 0xC0 == 0x80) n -= 1;
        @memcpy(self.text_buf[0..n], value[0..n]);
        self.text_len = @intCast(n);
    }

    pub fn text(self: *const Marks) []const u8 {
        return self.text_buf[0..self.text_len];
    }
};

/// Draw `marks` into every page of `doc`
fn markAll(fz: *Context, doc: *Pdf, marks: *const Marks, count: usize) Error!void {
    const allocator = std.heap.c_allocator;
    const pages = try allocator.alloc(usize, count);
    defer allocator.free(pages);
    const texts = try allocator.alloc([:0]const u8, count);
    var made: usize = 0;
    defer {
        for (texts[0..made]) |t| allocator.free(t);
        allocator.free(texts);
    }
    for (pages, texts, 0..) |*p, *t, i| {
        p.* = i;
        t.* = if (marks.bates) |b|
            try @import("../Document.zig").batesNumber(allocator, marks.text(), b.start + i, b.digits)
        else
            try allocator.dupeSentinel(u8, marks.text(), 0);
        made += 1;
    }
    const edit: Edit = .{ .fz = fz, .pdf = doc, .allocator = allocator, .now = 0, .author = "" };
    try edit.markPages(pages, texts, marks.mark);
}

/// Write a copy of `src` changed by `rw` to `dest`. Changing encryption requires the
/// owner password. Works on its own copy, never an open document, since it rewrites
/// objects in place.
pub fn rewrite(fz: *Context, src: Source, password: ?[*:0]const u8, dest: Dest, rw: Rewrite, write: *const mc.pdf_write_options) mupdf.Error!void {
    const doc = try openSourceUnlocked(fz, src, password);
    defer mc.pdf_drop_document(fz, doc);
    if (write.do_encrypt != mc.PDF_ENCRYPT_KEEP and !unrestricted(fz, doc))
        return mupdf.fail(fz, "Changing the password needs the permissions password");

    if (rw.redraw_widgets) try redrawWidgets(fz, doc);
    if (rw.bake_annots or rw.bake_widgets) try mupdf.call(fz, .pdf_bake_document, .{ doc, @as(c_int, @intFromBool(rw.bake_annots)), @as(c_int, @intFromBool(rw.bake_widgets)) });
    const count: usize = @intCast(try mupdf.call(fz, .pdf_count_pages, .{doc}));
    if (rw.page_count) |out| out.* = count;
    if (rw.marks) |*m| markAll(fz, doc, m, count) catch |e| return switch (e) {
        error.OutOfMemory => mupdf.fail(fz, "Out of memory"),
        else => |err| err,
    };
    if (rw.grayscale) {
        if (comptime !mupdf.can_recolor) return mupdf.fail(fz, "This build of MuPDF can't convert colors to gray");
        const gray: mc.pdf_recolor_options = .{ .num_comp = 1 };
        const pages = try mupdf.call(fz, .pdf_count_pages, .{doc});
        for (0..@intCast(pages)) |i| try mupdf.call(fz, .pdf_recolor_page, .{ doc, @as(c_int, @intCast(i)), &gray });
        try mupdf.call(fz, .pdf_remove_output_intents, .{doc});
    }
    if (rw.images) |images| try mupdf.call(fz, .pdf_rewrite_images, .{ doc, images });
    if (rw.subset_fonts) try mupdf.call(fz, .pdf_subset_fonts, .{ doc, @as(c_int, 0), null });
    if (rw.cut) |cut| try cutPages(fz, doc, cut);
    const out_doc = if (rw.impose) |impose| switch (impose) {
        .n_up => |n| try nUp(fz, doc, n),
        .poster => |p| try poster(fz, doc, p),
    } else doc;
    defer if (out_doc != doc) mc.pdf_drop_document(fz, out_doc);
    switch (dest) {
        .path => |path| try mupdf.call(fz, .pdf_save_document, .{ out_doc, path, write }),
        .bytes => |out| try writeWith(fz, out_doc, null, write, out),
    }
}

/// Cut each page of `doc` into pieces by `opts`, each a page of its own. The first piece
/// keeps the page's object, so links, bookmarks and form fields lead to it; each
/// annotation goes with the piece holding its middle. Pieces share the page's content,
/// clipped by their boxes.
fn cutPages(fz: *Context, doc: *Pdf, opts: Cut) mupdf.Error!void {
    const count: usize = @intCast(try mupdf.call(fz, .pdf_count_pages, .{doc}));
    if (count == 0) return;
    const trailer = try mupdf.call(fz, .pdf_trailer, .{doc}) orelse return mupdf.fail(fz, "Missing PDF trailer");
    const root = try mupdf.get(fz, trailer, "Root") orelse return mupdf.fail(fz, "Missing PDF catalog");
    const pages = try mupdf.get(fz, root, "Pages") orelse return mupdf.fail(fz, "Missing PDF pages");
    const kids = try mupdf.call(fz, .pdf_new_array, .{ doc, @as(c_int, @intCast(count * 2)) }) orelse return mupdf.fail(fz, "Out of memory");
    defer mc.pdf_drop_obj(fz, kids);

    const allocator = std.heap.c_allocator;
    var boxes: std.ArrayList(mc.fz_rect) = .empty;
    defer boxes.deinit(allocator);
    var owners: std.ArrayList(usize) = .empty;
    defer owners.deinit(allocator);
    for (0..count) |p| {
        const page_obj = try mupdf.call(fz, .pdf_lookup_page_obj, .{ doc, @as(c_int, @intCast(p)) }) orelse return mupdf.fail(fz, "No such page");
        try mupdf.call(fz, .pdf_flatten_inheritable_page_items, .{page_obj});
        // Pieces are cut from the page as shown, in points, then turned back into its own space
        var box: mc.fz_rect = undefined;
        var ctm: mc.fz_matrix = undefined;
        try mupdf.call(fz, .pdf_page_obj_transform, .{ page_obj, &box, &ctm });
        const shown = mc.fz_transform_rect(box, ctm);
        const w = shown.x1 - shown.x0;
        const h = shown.y1 - shown.y0;
        const to_page = mc.fz_concat(mc.fz_translate(shown.x0, shown.y0), mc.fz_invert_matrix(ctm));

        boxes.clearRetainingCapacity();
        for (0..opts.count(w, h)) |k| {
            const t = opts.pieceAt(w, h, k);
            const r = mc.fz_transform_rect(.{ .x0 = t[0], .y0 = t[1], .x1 = t[2], .y1 = t[3] }, to_page);
            boxes.append(allocator, r) catch return mupdf.fail(fz, "Out of memory");
        }

        // Each annotation goes on one piece, worked out once
        const annots = mc.pdf_keep_obj(fz, try mupdf.get(fz, page_obj, "Annots"));
        defer mc.pdf_drop_obj(fz, annots);
        const n_annots = try mupdf.arrayLen(fz, annots);
        owners.clearRetainingCapacity();
        for (0..n_annots) |i| {
            const annot = try mupdf.arrayGet(fz, annots, i);
            const owner = if (annot) |a| try pieceOf(fz, a, boxes.items) else boxes.items.len;
            owners.append(allocator, owner) catch return mupdf.fail(fz, "Out of memory");
        }
        for (boxes.items, 0..) |mb, k| {
            const piece = if (k == 0) mc.pdf_keep_obj(fz, page_obj) orelse return mupdf.fail(fz, "No such page") else blk: {
                const copy = try mupdf.call(fz, .pdf_copy_dict, .{page_obj}) orelse return mupdf.fail(fz, "Out of memory");
                defer mc.pdf_drop_obj(fz, copy);
                break :blk try mupdf.call(fz, .pdf_add_object, .{ doc, copy }) orelse return mupdf.fail(fz, "Out of memory");
            };
            defer mc.pdf_drop_obj(fz, piece);
            try mupdf.call(fz, .pdf_dict_put_rect, .{ piece, mupdf.pdfName("MediaBox"), mb });
            inline for (.{ "CropBox", "BleedBox", "TrimBox", "ArtBox" }) |name| {
                if (try mupdf.get(fz, piece, name) != null) {
                    const clipped = mc.fz_intersect_rect(try mupdf.call(fz, .pdf_dict_get_rect, .{ piece, mupdf.pdfName(name) }), mb);
                    if (mc.fz_is_empty_rect(clipped) != 0)
                        try mupdf.call(fz, .pdf_dict_del, .{ piece, mupdf.pdfName(name) })
                    else
                        try mupdf.call(fz, .pdf_dict_put_rect, .{ piece, mupdf.pdfName(name), clipped });
                }
            }
            try mupdf.call(fz, .pdf_dict_del, .{ piece, mupdf.pdfName("Thumb") });
            if (k > 0) {
                try mupdf.call(fz, .pdf_dict_put, .{ piece, mupdf.pdfName("Parent"), pages });
                // The structure tree has the page's content once, under the first piece
                try mupdf.call(fz, .pdf_dict_del, .{ piece, mupdf.pdfName("StructParents") });
            }
            try mupdf.call(fz, .pdf_dict_del, .{ piece, mupdf.pdfName("Annots") });
            if (std.mem.findScalar(usize, owners.items, k) != null) {
                const mine = try mupdf.call(fz, .pdf_dict_put_array, .{ piece, mupdf.pdfName("Annots"), @as(c_int, @intCast(n_annots)) }) orelse return mupdf.fail(fz, "Out of memory");
                for (owners.items, 0..) |owner, i| {
                    if (owner != k) continue;
                    const annot = try mupdf.arrayGet(fz, annots, i);
                    try mupdf.call(fz, .pdf_array_push, .{ mine, annot });
                    if (k > 0) try mupdf.call(fz, .pdf_dict_put, .{ annot, mupdf.pdfName("P"), piece });
                }
            }
            try mupdf.call(fz, .pdf_array_push, .{ kids, piece });
        }
    }

    try mupdf.call(fz, .pdf_dict_put_int, .{ pages, mupdf.pdfName("Count"), @as(i64, @intCast(try mupdf.arrayLen(fz, kids))) });
    try mupdf.call(fz, .pdf_dict_put, .{ pages, mupdf.pdfName("Kids"), kids });
    // Labels go by page index, which the pieces shift
    try mupdf.call(fz, .pdf_dict_dels, .{ root, "PageLabels" });
}

/// Which of `pieces` holds the middle of `annot`, or of the one a popup belongs to; else
/// the nearest
fn pieceOf(fz: *Context, annot: *mc.pdf_obj, pieces: []const mc.fz_rect) mupdf.Error!usize {
    const owner = if (try mupdf.isName(fz, try mupdf.get(fz, annot, "Subtype"), "Popup"))
        try mupdf.get(fz, annot, "Parent") orelse annot
    else
        annot;
    const r = try mupdf.call(fz, .pdf_dict_get_rect, .{ owner, mupdf.pdfName("Rect") });
    const x = (r.x0 + r.x1) / 2;
    const y = (r.y0 + r.y1) / 2;
    var best: usize = 0;
    var best_d: f32 = std.math.inf(f32);
    for (pieces, 0..) |p, i| {
        const dx = @max(p.x0 - x, 0, x - p.x1);
        const dy = @max(p.y0 - y, 0, y - p.y1);
        const d = dx * dx + dy * dy;
        if (d == 0) return i;
        if (d < best_d) {
            best = i;
            best_d = d;
        }
    }
    return best;
}

/// A new PDF with each page of `doc` printed larger over several sheets by `opts`,
/// annotations and form fields drawn in; caller drops it. Bakes `doc`'s.
fn poster(fz: *Context, doc: *Pdf, opts: Poster) mupdf.Error!*Pdf {
    const sd = try SheetDoc.begin(fz, doc);
    defer mc.pdf_drop_graft_map(fz, sd.map);
    errdefer mc.pdf_drop_document(fz, sd.dst);
    const dst = sd.dst;

    const helv = try mupdf.call(fz, .pdf_new_dict, .{ dst, @as(c_int, 3) }) orelse return mupdf.fail(fz, "Out of memory");
    defer mc.pdf_drop_obj(fz, helv);
    try mupdf.call(fz, .pdf_dict_put, .{ helv, mupdf.pdfName("Type"), mupdf.pdfName("Font") });
    try mupdf.call(fz, .pdf_dict_put, .{ helv, mupdf.pdfName("Subtype"), mupdf.pdfName("Type1") });
    try mupdf.call(fz, .pdf_dict_put_name, .{ helv, mupdf.pdfName("BaseFont"), "Helvetica" });
    const font_obj = try mupdf.call(fz, .pdf_add_object, .{ dst, helv }) orelse return mupdf.fail(fz, "Out of memory");
    defer mc.pdf_drop_obj(fz, font_obj);
    // To measure the labels
    const font = try mupdf.call(fz, .fz_new_base14_font, .{"Helvetica"}) orelse return mupdf.fail(fz, "No font");
    defer mc.fz_drop_font(fz, font);

    for (0..sd.count) |i| {
        // One form, and resources holding it, for all its sheets
        const pf = try pageForm(fz, doc, i, dst, sd.map);
        defer mc.pdf_drop_obj(fz, pf.form);
        const res_dict = try mupdf.call(fz, .pdf_new_dict, .{ dst, @as(c_int, 2) }) orelse return mupdf.fail(fz, "Out of memory");
        defer mc.pdf_drop_obj(fz, res_dict);
        try mupdf.call(fz, .pdf_dict_puts, .{ try mupdf.call(fz, .pdf_dict_put_dict, .{ res_dict, mupdf.pdfName("XObject"), @as(c_int, 1) }), "P", pf.form });
        if (opts.marks) try mupdf.call(fz, .pdf_dict_puts, .{ try mupdf.call(fz, .pdf_dict_put_dict, .{ res_dict, mupdf.pdfName("Font"), @as(c_int, 1) }), "F", font_obj });
        const res = try mupdf.call(fz, .pdf_add_object, .{ dst, res_dict }) orelse return mupdf.fail(fz, "Out of memory");
        defer mc.pdf_drop_obj(fz, res);

        const shown = pf.shown;
        const l = opts.layout(shown.x1 - shown.x0, shown.y1 - shown.y0);
        const m = l.margin;
        const s = l.scale;
        for (0..l.rows) |row| for (0..l.cols) |col| {
            const part = l.part(col, row);
            const pw = part[2] - part[0];
            const ph = part[3] - part[1];
            const contents = try mupdf.call(fz, .fz_new_buffer, .{@as(usize, 512)}) orelse return mupdf.fail(fz, "Out of memory");
            defer mc.fz_drop_buffer(fz, contents);

            // From the page as shown, y down, to the sheet, y up, its part inside the margins
            const to_sheet: mc.fz_matrix = .{ .a = s, .b = 0, .c = 0, .d = -s, .e = m - part[0] - s * shown.x0, .f = l.height - m + part[1] + s * shown.y0 };
            const t = mc.fz_concat(pf.ctm, to_sheet);
            try appendf(fz, contents, "q {d:.3} {d:.3} {d:.3} {d:.3} re W n {d:.5} {d:.5} {d:.5} {d:.5} {d:.4} {d:.4} cm /P Do Q\n", .{ m, l.height - m - ph, pw, ph, t.a, t.b, t.c, t.d, t.e, t.f });
            if (opts.marks) try posterMarks(fz, contents, font, l, pw, ph, col, row, i, sd.count);
            try sd.add(fz, l.width, l.height, res, contents);
        };
    }
    return dst;
}

/// Cut marks at the corners of the printed part, `pw` by `ph` inside the margins, ticks
/// where the next sheet's edge goes over the overlap, and the sheet's label, all in the
/// margins; `font` measures the label
fn posterMarks(fz: *Context, out: *mc.fz_buffer, font: *mc.fz_font, l: Poster.Sheets, pw: f32, ph: f32, col: usize, row: usize, page: usize, pages: usize) mupdf.Error!void {
    const gap: f32 = 3;
    const len = @min(l.margin - gap, 14);
    if (len < 3) return;
    // y up
    const left = l.margin;
    const right = l.margin + pw;
    const top = l.height - l.margin;
    const bottom = top - ph;
    try appendf(fz, out, "q 0.3 w 0 G\n", .{});
    for ([_]f32{ left, right }) |x| for ([_]f32{ top, bottom }) |y| {
        const sx: f32 = if (x == left) -1 else 1;
        const sy: f32 = if (y == top) 1 else -1;
        try appendf(fz, out, "{d:.3} {d:.3} m {d:.3} {d:.3} l {d:.3} {d:.3} m {d:.3} {d:.3} l\n", .{ x + sx * gap, y, x + sx * (gap + len), y, x, y + sy * gap, x, y + sy * (gap + len) });
    };
    // Dashed, apart from the cut marks
    try appendf(fz, out, "S [2 2] 0 d\n", .{});
    if (col + 1 < l.cols and l.overlap > 0) {
        const x = right - l.overlap;
        try appendf(fz, out, "{d:.3} {d:.3} m {d:.3} {d:.3} l {d:.3} {d:.3} m {d:.3} {d:.3} l\n", .{ x, top + gap, x, top + gap + len, x, bottom - gap, x, bottom - gap - len });
    }
    if (row + 1 < l.rows and l.overlap > 0) {
        const y = bottom + l.overlap;
        try appendf(fz, out, "{d:.3} {d:.3} m {d:.3} {d:.3} l {d:.3} {d:.3} m {d:.3} {d:.3} l\n", .{ left - gap, y, left - gap - len, y, right + gap, y, right + gap + len, y });
    }
    try appendf(fz, out, "S Q\n", .{});

    const size = @min(l.margin * 0.45, 9);
    if (size < 4) return;
    const baseline = (l.margin - size * 0.72) / 2;
    var buf: [24]u8 = undefined;
    try appendf(fz, out, "BT /F {d:.2} Tf 0 g {d:.3} {d:.3} Td ({s}) Tj ET\n", .{ size, left, baseline, Poster.label(&buf, col, row) });
    if (pages > 1) {
        var nbuf: [32]u8 = undefined;
        const n = std.fmt.bufPrintSentinel(&nbuf, "{d}/{d}", .{ page + 1, pages }, 0) catch return;
        const width = try mupdf.textWidth(fz, font, n.ptr, size);
        try appendf(fz, out, "BT /F {d:.2} Tf 0 g {d:.3} {d:.3} Td ({s}) Tj ET\n", .{ size, right - width, baseline, n });
    }
}

/// A new PDF for sheets drawn from the pages of `doc`, baked first, and a map grafting
/// their resources into it; the caller drops both
const SheetDoc = struct {
    dst: *Pdf,
    map: *mc.pdf_graft_map,
    /// Pages of `doc`
    count: usize,

    fn begin(fz: *Context, doc: *Pdf) mupdf.Error!SheetDoc {
        const count: usize = @intCast(try mupdf.call(fz, .pdf_count_pages, .{doc}));
        if (count == 0) return mupdf.fail(fz, "The PDF has no pages");
        try mupdf.call(fz, .pdf_bake_document, .{ doc, @as(c_int, 1), @as(c_int, 1) });
        const dst = try mupdf.call(fz, .pdf_create_document, .{}) orelse return mupdf.fail(fz, "Out of memory");
        errdefer mc.pdf_drop_document(fz, dst);
        const map = try mupdf.call(fz, .pdf_new_graft_map, .{dst}) orelse return mupdf.fail(fz, "Out of memory");
        return .{ .dst = dst, .map = map, .count = count };
    }

    /// A `w` by `h` sheet at the end, drawn by `contents` with `res`
    fn add(self: SheetDoc, fz: *Context, w: f32, h: f32, res: *mc.pdf_obj, contents: *mc.fz_buffer) mupdf.Error!void {
        return addPage(fz, self.dst, w, h, res, contents);
    }
};

/// A `w` by `h` sheet at the end of `dst`, drawn by `contents` with `res`
fn addPage(fz: *Context, dst: *Pdf, w: f32, h: f32, res: *mc.pdf_obj, contents: *mc.fz_buffer) mupdf.Error!void {
    const page = try mupdf.call(fz, .pdf_add_page, .{ dst, mc.fz_rect{ .x0 = 0, .y0 = 0, .x1 = w, .y1 = h }, @as(c_int, 0), res, contents });
    defer mc.pdf_drop_obj(fz, page);
    try mupdf.call(fz, .pdf_insert_page, .{ dst, @as(c_int, -1), page });
}

/// A sheet of `dst` laid out by `layout`, added at the end by `finish`; `deinit` after
pub const Sheet = struct {
    dst: *Pdf,
    layout: Layout,
    contents: *mc.fz_buffer,
    xobjects: *mc.pdf_obj,

    pub fn begin(fz: *Context, dst: *Pdf, layout: Layout) mupdf.Error!Sheet {
        const contents = try mupdf.call(fz, .fz_new_buffer, .{@as(usize, 256)}) orelse return mupdf.fail(fz, "Out of memory");
        errdefer mc.fz_drop_buffer(fz, contents);
        const cells: c_int = @as(c_int, layout.cols) * layout.rows;
        const xobjects = try mupdf.call(fz, .pdf_new_dict, .{ dst, cells }) orelse return mupdf.fail(fz, "Out of memory");
        return .{ .dst = dst, .layout = layout, .contents = contents, .xobjects = xobjects };
    }

    pub fn deinit(self: Sheet, fz: *Context) void {
        mc.pdf_drop_obj(fz, self.xobjects);
        mc.fz_drop_buffer(fz, self.contents);
    }

    /// Page `i` of `doc`, its resources grafted by `map`, into cell `slot`
    pub fn place(self: Sheet, fz: *Context, doc: *Pdf, i: usize, map: *mc.pdf_graft_map, slot: usize, borders: bool) mupdf.Error!Placement {
        return placePage(fz, doc, i, self.dst, map, self.layout, slot, self.contents, self.xobjects, borders);
    }

    /// A dashed outline where cell `slot` has no page
    pub fn markEmpty(self: Sheet, fz: *Context, slot: usize) mupdf.Error!void {
        const l = self.layout;
        const cl = l.cell();
        const at = l.place(slot, cl[0], cl[1]);
        try appendf(fz, self.contents, "q 0.5 w 0.75 G [4 4] 0 d {d:.3} {d:.3} {d:.3} {d:.3} re S Q\n", .{ at[0], l.height - at[1] - at[3], at[2], at[3] });
    }

    pub fn finish(self: Sheet, fz: *Context) mupdf.Error!void {
        const res = try mupdf.call(fz, .pdf_new_dict, .{ self.dst, @as(c_int, 1) }) orelse return mupdf.fail(fz, "Out of memory");
        defer mc.pdf_drop_obj(fz, res);
        try mupdf.call(fz, .pdf_dict_puts, .{ res, "XObject", self.xobjects });
        try addPage(fz, self.dst, self.layout.width, self.layout.height, res, self.contents);
    }
};

fn appendf(fz: *Context, out: *mc.fz_buffer, comptime fmt: []const u8, args: anytype) mupdf.Error!void {
    var buf: [512]u8 = undefined;
    const line = std.fmt.bufPrint(&buf, fmt, args) catch return mupdf.fail(fz, "Line too long");
    try mupdf.call(fz, .fz_append_data, .{ out, @as(?*const anyopaque, line.ptr), line.len });
}

/// Grids holding `n` pages, as columns and rows
fn grids(n: u8) []const [2]u8 {
    return switch (n) {
        2 => &.{ .{ 1, 2 }, .{ 2, 1 } },
        4 => &.{.{ 2, 2 }},
        6 => &.{ .{ 2, 3 }, .{ 3, 2 } },
        9 => &.{.{ 3, 3 }},
        16 => &.{.{ 4, 4 }},
        else => &.{.{ 1, 1 }},
    };
}

/// Where `nUp` puts the pages: a sheet's size and its grid
pub const Layout = struct {
    width: f32,
    height: f32,
    cols: u8,
    rows: u8,
    margin: f32,

    /// The one fitting a `page_w` by `page_h` page largest
    pub fn fit(opts: NUp, page_w: f32, page_h: f32) Layout {
        const sheet = opts.sheet orelse .{ page_w, page_h };
        var best: Layout = undefined;
        var best_scale: f32 = -1;
        for (grids(opts.per_sheet)) |g| for ([_][2]f32{ sheet, .{ sheet[1], sheet[0] } }) |wh| {
            const l: Layout = .{ .width = wh[0], .height = wh[1], .cols = g[0], .rows = g[1], .margin = opts.margin };
            const size = l.cell();
            const scale = @min(size[0] / page_w, size[1] / page_h);
            if (scale > best_scale + 0.0001) {
                best = l;
                best_scale = scale;
            }
        };
        return best;
    }

    /// A cell's width and height
    pub fn cell(l: Layout) [2]f32 {
        const cols: f32 = @floatFromInt(l.cols);
        const rows: f32 = @floatFromInt(l.rows);
        return .{
            @max(1, (l.width - l.margin * (cols + 1)) / cols),
            @max(1, (l.height - l.margin * (rows + 1)) / rows),
        };
    }

    /// Where a `w` by `h` page goes in cell `i`, scaled to fit and centered, from the
    /// sheet's top left: x, y, width, height
    pub fn place(l: Layout, i: usize, w: f32, h: f32) [4]f32 {
        const cl = l.cell();
        const col: f32 = @floatFromInt(i % l.cols);
        const row: f32 = @floatFromInt(i / l.cols);
        const s = @min(cl[0] / w, cl[1] / h);
        return .{
            l.margin + col * (cl[0] + l.margin) + (cl[0] - w * s) / 2,
            l.margin + row * (cl[1] + l.margin) + (cl[1] - h * s) / 2,
            w * s,
            h * s,
        };
    }
};

/// A new PDF with the pages of `doc` laid out by `opts`, annotations and form fields drawn
/// in; caller drops it. Bakes `doc`'s.
fn nUp(fz: *Context, doc: *Pdf, opts: NUp) mupdf.Error!*Pdf {
    const sd = try SheetDoc.begin(fz, doc);
    defer mc.pdf_drop_graft_map(fz, sd.map);
    errdefer mc.pdf_drop_document(fz, sd.dst);
    const dst = sd.dst;
    const count = sd.count;

    const first = try shownSize(fz, doc, 0);
    const layout = Layout.fit(opts, first[0], first[1]);
    const n: usize = @as(usize, layout.cols) * layout.rows;
    var at: usize = 0;
    while (at < count) : (at += n) {
        const sheet = try Sheet.begin(fz, dst, layout);
        defer sheet.deinit(fz);
        for (at..@min(at + n, count)) |i| _ = try sheet.place(fz, doc, i, sd.map, i - at, opts.borders);
        try sheet.finish(fz);
    }
    return dst;
}

/// Page `i`'s width and height as shown, turned
pub fn shownSize(fz: *Context, doc: *Pdf, i: usize) mupdf.Error![2]f32 {
    // As pdf_bound_page, without loading the page
    const page = try mupdf.call(fz, .pdf_lookup_page_obj, .{ doc, @as(c_int, @intCast(i)) });
    var box: mc.fz_rect = undefined;
    var ctm: mc.fz_matrix = undefined;
    try mupdf.call(fz, .pdf_page_obj_transform, .{ page, &box, &ctm });
    const r = mc.fz_transform_rect(box, ctm);
    return .{ r.x1 - r.x0, r.y1 - r.y0 };
}

/// Where a page shows on its sheet, to map from the page as shown onto the sheet, y down
pub const Placement = struct {
    x: f32,
    y: f32,
    scale: f32,
    shown: mc.fz_rect,

    pub fn mapRect(self: Placement, r: mc.fz_rect) mc.fz_rect {
        return .{
            .x0 = self.x + self.scale * (r.x0 - self.shown.x0),
            .y0 = self.y + self.scale * (r.y0 - self.shown.y0),
            .x1 = self.x + self.scale * (r.x1 - self.shown.x0),
            .y1 = self.y + self.scale * (r.y1 - self.shown.y0),
        };
    }
};

/// Page `i` of `doc` as a form in `dst`, its content streams one after another; how
/// the page is shown, turned, and where; caller drops the form
fn pageForm(fz: *Context, doc: *Pdf, i: usize, dst: *Pdf, map: *mc.pdf_graft_map) mupdf.Error!struct { form: *mc.pdf_obj, ctm: mc.fz_matrix, shown: mc.fz_rect } {
    const page = try mupdf.call(fz, .pdf_load_page, .{ doc, @as(c_int, @intCast(i)) });
    defer mc.pdf_drop_page(fz, page);
    var box: mc.fz_rect = undefined;
    var ctm: mc.fz_matrix = undefined;
    try mupdf.call(fz, .pdf_page_transform, .{ page, &box, &ctm });

    const stm = try mupdf.call(fz, .pdf_open_contents_stream, .{ doc, try mupdf.get(fz, page.*.obj, "Contents") });
    defer mc.fz_drop_stream(fz, stm);
    const body = try mupdf.call(fz, .fz_read_all, .{ stm, @as(usize, 1024) });
    defer mc.fz_drop_buffer(fz, body);
    const page_res = try mupdf.call(fz, .pdf_dict_get_inheritable, .{ page.*.obj, mupdf.pdfName("Resources") });
    const res = if (page_res != null) try mupdf.call(fz, .pdf_graft_mapped_object, .{ map, page_res }) else null;
    defer mc.pdf_drop_obj(fz, res);
    const form = try mupdf.call(fz, .pdf_new_xobject, .{ dst, box, mc.fz_identity, res, body }) orelse return mupdf.fail(fz, "Out of memory");
    return .{ .form = form, .ctm = ctm, .shown = mc.fz_transform_rect(box, ctm) };
}

/// Draw page `i` of `doc` into cell `slot` of a sheet of `dst`, adding it as a form to
/// `xobjects` and drawing it from `contents`
fn placePage(
    fz: *Context,
    doc: *Pdf,
    i: usize,
    dst: *Pdf,
    map: *mc.pdf_graft_map,
    layout: Layout,
    slot: usize,
    contents: *mc.fz_buffer,
    xobjects: *mc.pdf_obj,
    borders: bool,
) mupdf.Error!Placement {
    const pf = try pageForm(fz, doc, i, dst, map);
    defer mc.pdf_drop_obj(fz, pf.form);
    const shown = pf.shown;
    var name_buf: [16]u8 = undefined;
    const name = std.fmt.bufPrintSentinel(&name_buf, "P{d}", .{slot}, 0) catch unreachable;
    try mupdf.call(fz, .pdf_dict_puts, .{ xobjects, name.ptr, pf.form });

    // From the page as shown, y down, to its place on the sheet, y up
    const w = shown.x1 - shown.x0;
    const h = shown.y1 - shown.y0;
    const at = layout.place(slot, w, h);
    const s = at[2] / w;
    const to_sheet: mc.fz_matrix = .{ .a = s, .b = 0, .c = 0, .d = -s, .e = at[0] - s * shown.x0, .f = layout.height - at[1] + s * shown.y0 };
    const m = mc.fz_concat(pf.ctm, to_sheet);
    try appendf(fz, contents, "q {d:.4} {d:.4} {d:.4} {d:.4} {d:.4} {d:.4} cm /{s} Do Q\n", .{ m.a, m.b, m.c, m.d, m.e, m.f, name });
    if (borders) try appendf(fz, contents, "q 0.5 w 0 G {d:.3} {d:.3} {d:.3} {d:.3} re S Q\n", .{ at[0], layout.height - at[1] - at[3], at[2], at[3] });
    return .{ .x = at[0], .y = at[1], .scale = s, .shown = shown };
}

/// `pdf` written with `opts` to bytes from malloc, after `prefix` if given
fn writeWith(fz: *Context, pdf: *Pdf, prefix: ?*mc.fz_buffer, opts: *const mc.pdf_write_options, out: *[]u8) mupdf.Error!void {
    const buf = try mupdf.call(fz, .fz_new_buffer, .{@as(usize, 64 * 1024)}) orelse return mupdf.fail(fz, "Out of memory");
    defer mc.fz_drop_buffer(fz, buf);
    const output = try mupdf.call(fz, .fz_new_output_with_buffer, .{buf}) orelse return mupdf.fail(fz, "Out of memory");
    defer mc.fz_drop_output(fz, output);
    if (prefix) |p| try mupdf.call(fz, .fz_write_buffer, .{ output, p });
    try mupdf.call(fz, .pdf_write_document, .{ pdf, output, opts });
    try mupdf.call(fz, .fz_close_output, .{output});
    out.* = extractBuffer(fz, buf);
}

/// Extract `buf`'s malloc-backed storage; returns empty slice without leaking if empty
fn extractBuffer(fz: *Context, buf: *mc.fz_buffer) []u8 {
    var data: [*c]u8 = null;
    const len = mc.fz_buffer_extract(fz, buf, &data);
    if (len == 0) {
        if (data) |d| mc.fz_free(fz, d);
        return &.{};
    }
    return if (data) |d| d[0..len] else &.{};
}

/// Some programs set a field's value without updating its appearance, which then shows
/// blank in viewers that only draw appearances
fn redrawWidgets(fz: *Context, doc: *Pdf) mupdf.Error!void {
    const pages = try mupdf.call(fz, .pdf_count_pages, .{doc});
    for (0..@intCast(pages)) |i| {
        const page = try mupdf.call(fz, .pdf_load_page, .{ doc, @as(c_int, @intCast(i)) }) orelse continue;
        defer mc.pdf_drop_page(fz, page);
        var w = mc.pdf_first_widget(fz, page);
        while (w) |widget| : (w = mc.pdf_next_widget(fz, widget)) {
            mc.pdf_annot_request_resynthesis(fz, widget);
            try mupdf.call(fz, .pdf_update_annot, .{widget});
        }
    }
}

/// Page-by-page export. PNG is written by hand to name files by page number, since
/// MuPDF's writer numbers them by count.
pub const Export = struct {
    writer: ?*mc.fz_document_writer = null,
    /// %d is replaced by the 1-based page number
    png_path: ?[:0]u8 = null,
    png_dpi: f32 = 72,

    /// `format` is "png", "text", "docx", "odt", "pdf"…; for PNG, `options` is
    /// "resolution=N". Free with `end` or `abandon`.
    pub fn begin(allocator: Allocator, fz: *Context, path: [:0]const u8, format: [*:0]const u8, options: [*:0]const u8) Error!*Export {
        const ex = try allocator.create(Export);
        errdefer allocator.destroy(ex);
        ex.* = .{};
        if (std.mem.eql(u8, std.mem.span(format), "png")) {
            const opts = std.mem.span(options);
            if (std.mem.find(u8, opts, "resolution=")) |at| {
                const rest = opts[at + "resolution=".len ..];
                const stop = std.mem.findScalar(u8, rest, ',') orelse rest.len;
                ex.png_dpi = std.fmt.parseFloat(f32, rest[0..stop]) catch 72;
                if (!(ex.png_dpi > 0)) ex.png_dpi = 72;
            }
            ex.png_path = try allocator.dupeSentinel(u8, path, 0);
        } else {
            ex.writer = try mupdf.call(fz, .fz_new_document_writer, .{ path.ptr, format, options });
        }
        return ex;
    }

    /// Includes annotations
    pub fn page(ex: *Export, fz: *Context, doc: *mc.fz_document, index: usize) mupdf.Error!void {
        const p = try mupdf.call(fz, .fz_load_page, .{ doc, @as(c_int, @intCast(index)) }) orelse return mupdf.fail(fz, "No such page");
        defer mc.fz_drop_page(fz, p);
        if (ex.png_path) |fmt| {
            var path: [4096]u8 = undefined;
            try mupdf.call(fz, .fz_format_output_path, .{ &path, path.len, fmt.ptr, @as(c_int, @intCast(index + 1)) });
            const s = ex.png_dpi / 72;
            const pix = try mupdf.call(fz, .fz_new_pixmap_from_page, .{ p, mc.fz_scale(s, s), mc.fz_device_rgb(fz), @as(c_int, 0) });
            defer mc.fz_drop_pixmap(fz, pix);
            const dpi: c_int = @intFromFloat(ex.png_dpi);
            mc.fz_set_pixmap_resolution(fz, pix, dpi, dpi);
            return mupdf.call(fz, .fz_save_pixmap_as_png, .{ pix, &path });
        }
        const writer = ex.writer.?;
        const dev = try mupdf.call(fz, .fz_begin_page, .{ writer, try mupdf.call(fz, .fz_bound_page, .{p}) });
        try mupdf.call(fz, .fz_run_page, .{ p, dev, mc.fz_identity, null });
        try mupdf.call(fz, .fz_end_page, .{writer});
    }

    /// Frees `ex` even on failure
    pub fn end(ex: *Export, allocator: Allocator, fz: *Context) mupdf.Error!void {
        defer ex.abandon(allocator, fz);
        if (ex.writer) |w| try mupdf.call(fz, .fz_close_document_writer, .{w});
    }

    /// Frees `ex`, leaving partial output in place
    pub fn abandon(ex: *Export, allocator: Allocator, fz: *Context) void {
        if (ex.writer) |w| mc.fz_drop_document_writer(fz, w);
        if (ex.png_path) |p| allocator.free(p);
        allocator.destroy(ex);
    }
};

/// Export `pages` of `doc` to bytes from malloc (`out` for `std.c.free`). Per-page formats
/// (PNG, SVG) over several pages are a zip, as `exportImages`
pub fn exportDocToMemory(fz: *Context, doc: *mc.fz_document, pages: []const usize, to: Files.Conversion, stem: []const u8, out: *[]u8) mupdf.Error!void {
    if (pages.len == 0) return mupdf.fail(fz, "No pages to export");
    if (to.format == .pdf) if (mc.pdf_specifics(fz, doc)) |pdf| {
        const idx = std.heap.c_allocator.alloc(c_int, pages.len) catch return mupdf.fail(fz, "Out of memory");
        defer std.heap.c_allocator.free(idx);
        for (pages, idx) |p, *dst| dst.* = @intCast(p);
        return extractPagesToMemory(fz, pdf, idx, out);
    };
    if (to.format.perPage()) return exportImages(fz, doc, pages, to, stem, .{ .bytes = out });

    const buf = try mupdf.call(fz, .fz_new_buffer, .{@as(usize, 64 * 1024)}) orelse return mupdf.fail(fz, "Out of memory");
    defer mc.fz_drop_buffer(fz, buf);
    const output = try mupdf.call(fz, .fz_new_output_with_buffer, .{buf}) orelse return mupdf.fail(fz, "Out of memory");
    // Ownership of `output` transfers to the writer immediately upon calling *_with_output
    var options_buf: [32]u8 = undefined;
    const writer = try mupdf.call(fz, .fz_new_document_writer_with_output, .{ output, to.writer(), to.options(&options_buf).ptr });
    defer mc.fz_drop_document_writer(fz, writer);

    for (pages) |index| {
        const p = try mupdf.call(fz, .fz_load_page, .{ doc, @as(c_int, @intCast(index)) }) orelse return mupdf.fail(fz, "No such page");
        defer mc.fz_drop_page(fz, p);
        const dev = try mupdf.call(fz, .fz_begin_page, .{ writer, try mupdf.call(fz, .fz_bound_page, .{p}) });
        try mupdf.call(fz, .fz_run_page, .{ p, dev, mc.fz_identity, null });
        try mupdf.call(fz, .fz_end_page, .{writer});
    }
    try mupdf.call(fz, .fz_close_document_writer, .{writer});
    out.* = extractBuffer(fz, buf);
}

/// Per-page formats (PNG, SVG) to `dest`: one page as its image, several as a zip of an
/// image per page, named after `stem` as `Files.Format.pageName` names them, each page
/// drawn and written before the next
pub fn exportImages(fz: *Context, doc: *mc.fz_document, pages: []const usize, to: Files.Conversion, stem: []const u8, dest: Dest) mupdf.Error!void {
    if (pages.len == 0) return mupdf.fail(fz, "No pages to export");
    const buf: ?*mc.fz_buffer = switch (dest) {
        .path => null,
        .bytes => try mupdf.call(fz, .fz_new_buffer, .{@as(usize, 64 * 1024)}) orelse return mupdf.fail(fz, "Out of memory"),
    };
    defer if (buf) |b| mc.fz_drop_buffer(fz, b);
    const output = switch (dest) {
        .path => |path| try mupdf.call(fz, .fz_new_output_with_path, .{ path, @as(c_int, 0) }),
        .bytes => try mupdf.call(fz, .fz_new_output_with_buffer, .{buf.?}),
    } orelse return mupdf.fail(fz, "Out of memory");

    if (pages.len == 1) {
        defer mc.fz_drop_output(fz, output);
        const image = try pageImage(fz, doc, pages[0], to);
        defer mc.fz_drop_buffer(fz, image);
        try mupdf.call(fz, .fz_write_buffer, .{ output, image });
        try mupdf.call(fz, .fz_close_output, .{output});
    } else {
        // Takes `output`, even on failure
        const zip = try mupdf.call(fz, .fz_new_zip_writer_with_output, .{output});
        defer mc.fz_drop_zip_writer(fz, zip);
        const page_count: usize = @intCast(try mupdf.call(fz, .fz_count_pages, .{doc}));
        for (pages) |index| {
            const image = try pageImage(fz, doc, index, to);
            defer mc.fz_drop_buffer(fz, image);
            var name_buf: [1024]u8 = undefined;
            const name = to.format.pageName(&name_buf, stem, page_count, index) catch return mupdf.fail(fz, "Name too long");
            // MuPDF (1.28) stores every entry as it is: SVG asks for deflate for when it can
            try mupdf.call(fz, .fz_write_zip_entry, .{ zip, name.ptr, image, @as(c_int, @intFromBool(to.format == .svg)) });
        }
        try mupdf.call(fz, .fz_close_zip_writer, .{zip});
    }
    if (buf) |b| dest.bytes.* = extractBuffer(fz, b);
}

/// Page `index` as a PNG drawn at `to.dpi`, or as an SVG, in a buffer to drop
fn pageImage(fz: *Context, doc: *mc.fz_document, index: usize, to: Files.Conversion) mupdf.Error!*mc.fz_buffer {
    const p = try mupdf.call(fz, .fz_load_page, .{ doc, @as(c_int, @intCast(index)) }) orelse return mupdf.fail(fz, "No such page");
    defer mc.fz_drop_page(fz, p);
    if (to.format == .png) {
        const dpi_f: f32 = if (to.dpi > 0) @floatFromInt(to.dpi) else 150;
        const s = dpi_f / 72.0;
        const pix = try mupdf.call(fz, .fz_new_pixmap_from_page, .{ p, mc.fz_scale(s, s), mc.fz_device_rgb(fz), @as(c_int, 0) }) orelse return mupdf.fail(fz, "Out of memory");
        defer mc.fz_drop_pixmap(fz, pix);
        const dpi_i: c_int = @intFromFloat(dpi_f);
        mc.fz_set_pixmap_resolution(fz, pix, dpi_i, dpi_i);
        return try mupdf.call(fz, .fz_new_buffer_from_pixmap_as_png, .{ pix, mc.fz_default_color_params }) orelse mupdf.fail(fz, "Out of memory");
    }
    const buf = try mupdf.call(fz, .fz_new_buffer, .{@as(usize, 64 * 1024)}) orelse return mupdf.fail(fz, "Out of memory");
    errdefer mc.fz_drop_buffer(fz, buf);
    const output = try mupdf.call(fz, .fz_new_output_with_buffer, .{buf}) orelse return mupdf.fail(fz, "Out of memory");
    // Takes `output`, even on failure
    const writer = try mupdf.call(fz, .fz_new_svg_writer_with_output, .{ output, "" });
    defer mc.fz_drop_document_writer(fz, writer);
    const dev = try mupdf.call(fz, .fz_begin_page, .{ writer, try mupdf.call(fz, .fz_bound_page, .{p}) });
    try mupdf.call(fz, .fz_run_page, .{ p, dev, mc.fz_identity, null });
    try mupdf.call(fz, .fz_end_page, .{writer});
    try mupdf.call(fz, .fz_close_document_writer, .{writer});
    return buf;
}
