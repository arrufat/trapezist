//! C API over Document, for frontends other than GTK (Android through JNI, iOS through
//! Swift). Declared in c/trapezist.h; built by `zig build lib` without GTK.
//!
//! Threading: see trapezist.h. In short, a document has one thread that makes every call
//! but rendering, and each rendering thread has a render context of its own.

const std = @import("std");
const mupdf = @import("core").mupdf;
const Document = @import("core").Document;

const allocator = std.heap.c_allocator;

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

/// Mirrors `tpz_status` in trapezist.h
pub const Status = enum(c_int) {
    ok = 0,
    needs_password = 1,
    open_failed = 2,
    out_of_memory = 3,
    out_of_range = 4,
    render_failed = 5,
    save_failed = 6,
    invalid_argument = 7,
    edit_failed = 8,
    read_failed = 9,
    not_pdf = 10,
};

/// Mirrors `tpz_pixmap`: RGBA8888, not premultiplied, opaque
pub const Pixmap = extern struct {
    samples: ?[*]u8,
    len: usize,
    width: i32,
    height: i32,
    stride: i32,
};

/// Mirrors `tpz_clip`: a tile in device pixels from the page's top-left corner
pub const Clip = extern struct { x: i32, y: i32, w: i32, h: i32 };

const RenderContext = mupdf.Ctx;

const version_z = @import("build_options").version ++ "";

export fn tpz_version() [*:0]const u8 {
    return version_z;
}

/// Mirrors `tpz_open_options`
pub const OpenOptions = extern struct {
    password: ?[*:0]const u8 = null,
    em: f32 = 0,
    publisher_styles: bool = true,
    css: ?[*:0]const u8 = null,
    max_store: usize = 0,
};

export fn tpz_open(
    path: ?[*:0]const u8,
    password: ?[*:0]const u8,
    out_doc: ?*?*Document,
    err_buf: ?[*]u8,
    err_len: usize,
) Status {
    const options: OpenOptions = .{ .password = password };
    return tpz_open_with_options(path, &options, out_doc, err_buf, err_len);
}

export fn tpz_open_with_options(
    path: ?[*:0]const u8,
    options: ?*const OpenOptions,
    out_doc: ?*?*Document,
    err_buf: ?[*]u8,
    err_len: usize,
) Status {
    const out = out_doc orelse return .invalid_argument;
    out.* = null;
    const p = path orelse return .invalid_argument;
    const o: OpenOptions = if (options) |opts| opts.* else .{};
    var scratch: [1]u8 = undefined;
    const buf: []u8 = if (err_buf) |b| b[0..err_len] else scratch[0..0];
    if (buf.len > 0) buf[0] = 0;
    const pw: ?[:0]const u8 = if (o.password) |s| std.mem.span(s) else null;
    const book: Document.BookLayout = .{ .em = o.em, .document_css = o.publisher_styles, .css = o.css };
    const store = if (o.max_store == 0) Document.default_store else o.max_store;
    out.* = Document.openWithLayout(allocator, io(), std.mem.span(p), pw, book, store, buf) catch |err| return switch (err) {
        error.NeedsPassword => .needs_password,
        error.OutOfMemory => .out_of_memory,
        error.ContextInitFailed, error.OpenFailed, error.PageSizeFailed => .open_failed,
    };
    return .ok;
}

/// Frees what a call returned in one block: lists, and strings
export fn tpz_free(p: ?*anyopaque) void {
    std.c.free(p);
}

/// Free the document's render contexts first, after their last render
export fn tpz_close(doc: ?*Document) void {
    if (doc) |d| d.deinit();
}

/// MuPDF's message for the last failed call on `doc`; empty when there is none
export fn tpz_last_error(doc: *const Document) [*:0]const u8 {
    return @ptrCast(doc.lastError().ptr);
}

export fn tpz_page_count(doc: *const Document) i32 {
    return @intCast(doc.pageCount());
}

export fn tpz_is_pdf(doc: *const Document) bool {
    return doc.isPdf();
}

/// EPUB, FB2 and the like, laid out by MuPDF rather than with fixed pages
export fn tpz_is_reflowable(doc: *const Document) bool {
    return doc.isReflowable();
}

/// `key` as MuPDF's: "format", "encryption", "info:Title", "info:Author"... Writes the
/// value to `buf`, NUL-terminated and cut to fit; false, with `buf` empty, if absent.
export fn tpz_metadata(doc: *Document, key: ?[*:0]const u8, buf: ?[*]u8, len: usize) bool {
    const out = (buf orelse return false)[0..len];
    if (out.len == 0) return false;
    out[0] = 0;
    const k = key orelse return false;
    const value = doc.metadata(k, out[0 .. out.len - 1]) orelse return false;
    // metadata() may return a slice of its own buffer, trimmed, or of `out`
    std.mem.copyForwards(u8, out[0..value.len], value);
    out[value.len] = 0;
    return true;
}

export fn tpz_has_unsaved_changes(doc: *Document) bool {
    return doc.hasUnsavedChanges();
}

/// In points, as displayed (page rotation applied)
export fn tpz_page_size(doc: *const Document, page: i32, width: *f32, height: *f32) Status {
    const i = pageIndex(doc, page) orelse return .out_of_range;
    const size = doc.page_sizes[i];
    width.* = size.width;
    height.* = size.height;
    return .ok;
}

/// For one thread's rendering; free it with `tpz_render_context_free` before the document
export fn tpz_render_context_new(doc: *Document) ?*RenderContext {
    return mupdf.Ctx.clone(doc.root_ctx);
}

export fn tpz_render_context_free(ctx: ?*RenderContext) void {
    if (ctx) |c| c.deinit();
}

/// The page at `scale` pixels per point, turned `rotation` degrees clockwise; with `clip`,
/// only that tile. Free `out` with `tpz_pixmap_free`.
export fn tpz_render_page(
    doc: *Document,
    ctx: *RenderContext,
    page: i32,
    scale: f32,
    rotation: i32,
    dark: bool,
    clip: ?*const Clip,
    out: *Pixmap,
) Status {
    out.* = .{ .samples = null, .len = 0, .width = 0, .height = 0, .stride = 0 };
    const i = pageIndex(doc, page) orelse return .out_of_range;
    if (!(scale > 0) or @mod(rotation, 90) != 0) return .invalid_argument;
    const tile: ?Document.Clip = if (clip) |c| .{ .x = c.x, .y = c.y, .w = c.w, .h = c.h } else null;
    const pix = doc.renderPage(ctx, i, scale, rotation, dark, tile) orelse return .render_failed;
    out.* = .{ .samples = pix.samples, .len = pix.len, .width = pix.width, .height = pix.height, .stride = pix.stride };
    return .ok;
}

/// The page fitted into `width` by `height` pixels, for thumbnails and covers: unlike
/// `tpz_render_page`, a page not drawn already isn't kept for drawing again. Free `out` with
/// `tpz_pixmap_free`.
export fn tpz_render_thumbnail(
    doc: *Document,
    ctx: *RenderContext,
    page: i32,
    width: i32,
    height: i32,
    dark: bool,
    out: *Pixmap,
) Status {
    out.* = .{ .samples = null, .len = 0, .width = 0, .height = 0, .stride = 0 };
    const i = pageIndex(doc, page) orelse return .out_of_range;
    if (width <= 0 or height <= 0) return .invalid_argument;
    const size = doc.page_sizes[i];
    const scale = @min(@as(f32, @floatFromInt(width)) / size.width, @as(f32, @floatFromInt(height)) / size.height);
    const pix = doc.renderPageTransient(ctx, i, scale, dark) orelse return .render_failed;
    out.* = .{ .samples = pix.samples, .len = pix.len, .width = pix.width, .height = pix.height, .stride = pix.stride };
    return .ok;
}

/// MuPDF's message for the last failed render on `ctx`'s thread; may be empty
export fn tpz_render_error(ctx: *RenderContext) [*:0]const u8 {
    return mupdf.caughtMessage(ctx).ptr;
}

export fn tpz_pixmap_free(pix: ?*Pixmap) void {
    const p = pix orelse return;
    if (p.samples) |s| std.c.free(s);
    p.* = .{ .samples = null, .len = 0, .width = 0, .height = 0, .stride = 0 };
}

/// Incremental saves append to the original file; `path` must then be the opened file
export fn tpz_save(doc: *Document, path: ?[*:0]const u8, incremental: bool) Status {
    const p = path orelse return .invalid_argument;
    doc.save(std.mem.span(p), incremental) catch return .save_failed;
    return .ok;
}

fn pageIndex(doc: *const Document, page: i32) ?usize {
    if (page < 0 or page >= doc.pageCount()) return null;
    return @intCast(page);
}

test "C API opens, measures, renders and saves a PDF" {
    const tests = @import("core").testing;
    const src_path = tests.tmpPath("trapezist_capi_test_src.pdf");
    const dst_path = tests.tmpPath("trapezist_capi_test_dst.pdf");
    try tests.writeBlankPdf(io(), src_path, 2);
    defer std.Io.Dir.deleteFileAbsolute(io(), src_path) catch {};
    defer std.Io.Dir.deleteFileAbsolute(io(), dst_path) catch {};

    var err_buf: [256]u8 = undefined;
    var doc: ?*Document = null;
    try std.testing.expectEqual(Status.ok, tpz_open(src_path.ptr, null, &doc, &err_buf, err_buf.len));
    defer tpz_close(doc);
    const d = doc.?;

    try std.testing.expectEqual(@as(i32, 2), tpz_page_count(d));
    try std.testing.expect(tpz_is_pdf(d));

    var w: f32 = 0;
    var h: f32 = 0;
    try std.testing.expectEqual(Status.ok, tpz_page_size(d, 1, &w, &h));
    try std.testing.expectEqual(@as(f32, 612), w);
    try std.testing.expectEqual(@as(f32, 792), h);
    try std.testing.expectEqual(Status.out_of_range, tpz_page_size(d, 2, &w, &h));

    const ctx = tpz_render_context_new(d) orelse return error.NoContext;
    defer tpz_render_context_free(ctx);

    // A thumbnail fits the box and leaves the display list cache alone
    var thumb: Pixmap = undefined;
    try std.testing.expectEqual(Status.ok, tpz_render_thumbnail(d, ctx, 0, 100, 100, false, &thumb));
    defer tpz_pixmap_free(&thumb);
    try std.testing.expectEqual(@as(i32, 100), thumb.height);
    try std.testing.expect(thumb.width >= 77 and thumb.width <= 78);
    try std.testing.expectEqual(@as(usize, 0), d.dl_cache.items.len);
    var none: Pixmap = undefined;
    try std.testing.expectEqual(Status.out_of_range, tpz_render_thumbnail(d, ctx, 2, 100, 100, false, &none));
    try std.testing.expectEqual(Status.invalid_argument, tpz_render_thumbnail(d, ctx, 0, 0, 100, false, &none));
    try std.testing.expectEqual(@as(?[*]u8, null), none.samples);

    var pix: Pixmap = undefined;
    try std.testing.expectEqual(Status.ok, tpz_render_page(d, ctx, 0, 0.5, 90, false, null, &pix));
    defer tpz_pixmap_free(&pix);
    try std.testing.expectEqual(@as(i32, 396), pix.width);
    try std.testing.expectEqual(@as(i32, 306), pix.height);
    try std.testing.expectEqual(pix.width * 4, pix.stride);
    // A blank page renders white
    try std.testing.expectEqualSlices(u8, &.{ 255, 255, 255, 255 }, pix.samples.?[0..4]);

    var tile: Pixmap = undefined;
    const clip: Clip = .{ .x = 10, .y = 20, .w = 64, .h = 32 };
    try std.testing.expectEqual(Status.ok, tpz_render_page(d, ctx, 1, 1, 0, false, &clip, &tile));
    defer tpz_pixmap_free(&tile);
    try std.testing.expectEqual(@as(i32, 64), tile.width);
    try std.testing.expectEqual(@as(i32, 32), tile.height);

    try std.testing.expectEqual(Status.invalid_argument, tpz_render_page(d, ctx, 0, 0, 0, false, null, &tile));

    try std.testing.expectEqual(Status.ok, tpz_save(d, dst_path.ptr, false));

    var reopened: ?*Document = null;
    try std.testing.expectEqual(Status.ok, tpz_open(dst_path.ptr, null, &reopened, null, 0));
    defer tpz_close(reopened);
    try std.testing.expectEqual(@as(i32, 2), tpz_page_count(reopened.?));

    var title: [64]u8 = undefined;
    try std.testing.expect(tpz_metadata(d, "format", &title, title.len));
    try std.testing.expect(std.mem.startsWith(u8, std.mem.span(@as([*:0]u8, @ptrCast(&title))), "PDF"));
    try std.testing.expect(!tpz_metadata(d, "info:Title", &title, title.len));
    try std.testing.expectEqual(@as(u8, 0), title[0]);
    try std.testing.expect(!tpz_is_reflowable(d));

    var missing: ?*Document = null;
    try std.testing.expectEqual(Status.open_failed, tpz_open("/nonexistent/tpz_capi.pdf", null, &missing, &err_buf, err_buf.len));
    try std.testing.expect(missing == null);
}

test "C API opens a protected PDF only with its password" {
    const tests = @import("core").testing;
    const plain = tests.tmpPath("trapezist_capi_plain.pdf");
    const locked = tests.tmpPath("trapezist_capi_locked.pdf");
    try tests.writeBlankPdf(io(), plain, 1);
    defer std.Io.Dir.deleteFileAbsolute(io(), plain) catch {};
    defer std.Io.Dir.deleteFileAbsolute(io(), locked) catch {};
    const ctx = Document.newContext() orelse return error.NoContext;
    defer ctx.deinit();
    try Document.rewriteFile(ctx, plain, locked, null, .{ .encryption = .{ .protect = .{ .user_password = "s\u{e9}same" } } });

    var doc: ?*Document = null;
    try std.testing.expectEqual(Status.needs_password, tpz_open(locked.ptr, null, &doc, null, 0));
    try std.testing.expect(doc == null);
    try std.testing.expectEqual(Status.needs_password, tpz_open(locked.ptr, "wrong", &doc, null, 0));
    const options: OpenOptions = .{ .password = "s\u{e9}same", .max_store = 16 * 1024 * 1024 };
    try std.testing.expectEqual(Status.ok, tpz_open_with_options(locked.ptr, &options, &doc, null, 0));
    defer tpz_close(doc);
    try std.testing.expectEqual(@as(i32, 1), tpz_page_count(doc.?));
}
