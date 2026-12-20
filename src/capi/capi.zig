//! C API over Document, for frontends other than GTK (Android through JNI, iOS through
//! Swift). Declared in c/trapezist.h; built by `zig build lib` without GTK.
//!
//! Threading: see trapezist.h. In short, a document has one thread that makes every call
//! but rendering, and each rendering thread has a render context of its own.

const std = @import("std");
const core = @import("core");
const mupdf = core.mupdf;
const ocr = core.ocr;
const signing = core.signing;
pub const Document = core.Document;

const allocator = std.heap.c_allocator;

comptime {
    if (@import("build_options").has_jni) _ = @import("jni.zig");
}

/// C callers manage their own threads; `global_single_threaded` supports thread-safe
/// `Io.Mutex`, `Io.Condition`, file I/O, clocks, and `random` without installing process-wide
/// signal handlers or spawning a hidden thread pool inside a host runtime (Android/iOS/WASI).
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

pub const RenderContext = mupdf.Ctx;

const version_z = @import("build_options").version ++ "";

pub export fn tpz_version() [*:0]const u8 {
    return version_z;
}

pub export fn tpz_ocr_available() bool {
    if (comptime !ocr.built_in or @import("builtin").os.tag == .wasi) return false;
    return ocr.engineAvailable() and ocr.dataDir(io()) != null;
}

pub export fn tpz_signing_available() bool {
    return signing.available;
}

pub export fn tpz_recolor_available() bool {
    return mupdf.can_recolor;
}

/// Mirrors `tpz_open_options`
pub const OpenOptions = extern struct {
    password: ?[*:0]const u8 = null,
    em: f32 = 0,
    publisher_styles: bool = true,
    book_font: i32 = 0,
    max_store: usize = 0,
};

pub export fn tpz_open(
    path: ?[*:0]const u8,
    password: ?[*:0]const u8,
    out_doc: ?*?*Document,
    err_buf: ?[*]u8,
    err_len: usize,
) Status {
    const options: OpenOptions = .{ .password = password };
    return tpz_open_with_options(path, &options, out_doc, err_buf, err_len);
}

pub export fn tpz_open_with_options(
    path: ?[*:0]const u8,
    options: ?*const OpenOptions,
    out_doc: ?*?*Document,
    err_buf: ?[*]u8,
    err_len: usize,
) Status {
    const p = path orelse return .invalid_argument;
    return open(.{ .path = std.mem.span(p) }, options, out_doc, err_buf, err_len);
}

/// Takes `data`, from malloc, in every case
pub export fn tpz_open_memory(
    data: ?[*]u8,
    len: usize,
    magic: ?[*:0]const u8,
    options: ?*const OpenOptions,
    out_doc: ?*?*Document,
    err_buf: ?[*]u8,
    err_len: usize,
) Status {
    const d = data orelse return .invalid_argument;
    const m = magic orelse {
        std.c.free(d);
        return .invalid_argument;
    };
    return open(.{ .memory = .{ .data = d, .len = len, .magic = std.mem.span(m) } }, options, out_doc, err_buf, err_len);
}

fn open(
    source: Document.Source,
    options: ?*const OpenOptions,
    out_doc: ?*?*Document,
    err_buf: ?[*]u8,
    err_len: usize,
) Status {
    const out = out_doc orelse {
        if (source == .memory) std.c.free(source.memory.data);
        return .invalid_argument;
    };
    out.* = null;
    const o: OpenOptions = if (options) |opts| opts.* else .{};
    const buf = errBuf(err_buf, err_len);
    const pw = optSpan(o.password);
    const font = std.enums.fromInt(Document.BookFont, o.book_font) orelse {
        if (source == .memory) std.c.free(source.memory.data);
        return .invalid_argument;
    };
    const book: Document.BookLayout = .{ .em = o.em, .document_css = o.publisher_styles, .font = font };
    const store = if (o.max_store == 0) Document.default_store else o.max_store;
    out.* = Document.openSource(allocator, io(), source, pw, book, store, buf) catch |err| return switch (err) {
        error.NeedsPassword => .needs_password,
        error.OutOfMemory => .out_of_memory,
        error.ContextInitFailed, error.OpenFailed, error.PageSizeFailed => .open_failed,
    };
    return .ok;
}

/// Frees what a call returned in one block: lists, and strings
pub export fn tpz_free(p: ?*anyopaque) void {
    std.c.free(p);
}

/// Free the document's render contexts first, after their last render
pub export fn tpz_close(doc: ?*Document) void {
    if (doc) |d| d.deinit();
}

/// MuPDF's message for the last failed call on `doc`; empty when there is none
pub export fn tpz_last_error(doc: *const Document) [*:0]const u8 {
    return @ptrCast(doc.lastError().ptr);
}

pub export fn tpz_page_count(doc: *const Document) i32 {
    return @intCast(doc.pageCount());
}

pub export fn tpz_is_pdf(doc: *const Document) bool {
    return doc.isPdf();
}

/// EPUB, FB2 and the like, laid out by MuPDF rather than with fixed pages
pub export fn tpz_is_reflowable(doc: *const Document) bool {
    return doc.isReflowable();
}

/// `key` as MuPDF's: "format", "encryption", "info:Title", "info:Author"... Writes the
/// value to `buf`, NUL-terminated and cut to fit; false, with `buf` empty, if absent.
pub export fn tpz_metadata(doc: *Document, key: ?[*:0]const u8, buf: ?[*]u8, len: usize) bool {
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

/// A date's metadata, such as "info:CreationDate", in seconds since 1970; false if absent
/// or not a PDF date
pub export fn tpz_metadata_date(doc: *Document, key: [*:0]const u8, seconds: *i64) bool {
    seconds.* = doc.date(key) orelse return false;
    return true;
}

pub export fn tpz_has_unsaved_changes(doc: *Document) bool {
    return doc.hasUnsavedChanges();
}

/// In points, as displayed (page rotation applied)
pub export fn tpz_page_size(doc: *const Document, page: i32, width: *f32, height: *f32) Status {
    const i = pageIndex(doc, page) orelse return .out_of_range;
    const size = doc.page_sizes[i];
    width.* = size.width;
    height.* = size.height;
    return .ok;
}

/// For one thread's rendering; free it with `tpz_render_context_free` before the document
pub export fn tpz_render_context_new(doc: *Document) ?*RenderContext {
    return mupdf.Ctx.clone(doc.root_ctx);
}

pub export fn tpz_render_context_free(ctx: ?*RenderContext) void {
    if (ctx) |c| c.deinit();
}

/// The page at `scale` pixels per point, turned `rotation` degrees clockwise; with `clip`,
/// only that tile. Free `out` with `tpz_pixmap_free`.
pub export fn tpz_render_page(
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
    const pix = doc.renderPage(ctx, i, scale, rotation, dark, tile, true) orelse return .render_failed;
    out.* = .{ .samples = pix.samples, .len = pix.len, .width = pix.width, .height = pix.height, .stride = pix.stride };
    return .ok;
}

/// The page fitted into `width` by `height` pixels, for thumbnails and covers: unlike
/// `tpz_render_page`, a page not drawn already isn't kept for drawing again. Free `out` with
/// `tpz_pixmap_free`.
pub export fn tpz_render_thumbnail(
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
    const pix = doc.renderPageTransient(ctx, i, @intCast(width), @intCast(height), dark) orelse return .render_failed;
    out.* = .{ .samples = pix.samples, .len = pix.len, .width = pix.width, .height = pix.height, .stride = pix.stride };
    return .ok;
}

/// MuPDF's message for the last failed render on `ctx`'s thread; may be empty
pub export fn tpz_render_error(ctx: *RenderContext) [*:0]const u8 {
    return mupdf.caughtMessage(ctx).ptr;
}

pub export fn tpz_pixmap_free(pix: ?*Pixmap) void {
    const p = pix orelse return;
    if (p.samples) |s| std.c.free(s);
    p.* = .{ .samples = null, .len = 0, .width = 0, .height = 0, .stride = 0 };
}

pub export fn tpz_can_save_incrementally(doc: *Document) bool {
    return doc.canSaveIncrementally();
}

/// Incremental saves append to the original file; `path` must then be the opened file
pub export fn tpz_save(doc: *Document, path: ?[*:0]const u8, incremental: bool) Status {
    const p = path orelse return .invalid_argument;
    doc.save(std.mem.span(p), incremental) catch |e| return failed(e, .save_failed);
    return .ok;
}

/// `out` is for `tpz_free`
pub export fn tpz_save_memory(doc: *Document, incremental: bool, out: *?[*]u8, len: *usize) Status {
    out.* = null;
    len.* = 0;
    const bytes = doc.saveToMemory(incremental) catch |e| return failed(e, .save_failed);
    setBytesOut(bytes, out, len);
    return .ok;
}

/// Mirrors `tpz_outline_item`
pub const OutlineItem = extern struct {
    title: [*:0]const u8,
    /// -1 for an item that goes nowhere
    page: i32,
    /// Points from the page's top, as displayed
    y: f32,
    depth: i32,
};

/// The table of contents, depth first: an item's children follow it, one deeper. `out` is
/// one block for `tpz_free`, NULL when there are none.
pub export fn tpz_outline(doc: *Document, out: *?[*]OutlineItem, count: *i32) Status {
    out.* = null;
    count.* = 0;
    const items = doc.getOutline();
    if (items.len == 0) return .ok;
    var strings: usize = 0;
    for (items) |item| strings += item.title.len + 1;
    var block = Block(OutlineItem).alloc(items.len, strings) orelse return .out_of_memory;
    for (items, block.items) |item, *dst| dst.* = .{
        .title = block.string(item.title),
        .page = if (item.page) |p| @intCast(p) else -1,
        .y = item.y_pt,
        .depth = @intCast(item.depth),
    };
    out.* = block.items.ptr;
    count.* = @intCast(items.len);
    return .ok;
}

const bookmarks = @import("core").bookmarks;

fn bookmarkEdit(edit: i32, title: ?[*:0]const u8) ?bookmarks.Edit {
    return switch (edit) {
        0 => .move_up,
        1 => .move_down,
        2 => .indent,
        3 => .outdent,
        4 => .remove,
        5 => .{ .rename = std.mem.span(title orelse return null) },
        else => null,
    };
}

pub export fn tpz_add_bookmark(doc: *Document, title: [*:0]const u8, page: i32, y: f32, index: *i32) Status {
    index.* = -1;
    const p = pageIndex(doc, page) orelse return .out_of_range;
    index.* = @intCast(doc.addBookmark(std.mem.span(title), p, y) catch |e| return editFailed(e));
    return .ok;
}

pub export fn tpz_can_edit_bookmark(doc: *Document, index: i32, edit: i32) bool {
    if (!doc.isPdf() or index < 0) return false;
    // Any title will do to ask
    const e = bookmarkEdit(edit, "") orelse return false;
    return bookmarks.can(doc.getOutline(), @intCast(index), e);
}

pub export fn tpz_edit_bookmark(doc: *Document, index: i32, edit: i32, title: ?[*:0]const u8, at: *i32) Status {
    at.* = -1;
    if (index < 0) return .invalid_argument;
    const e = bookmarkEdit(edit, title) orelse return .invalid_argument;
    const after = (doc.editBookmark(@intCast(index), e) catch |err| return editFailed(err)) orelse return .invalid_argument;
    at.* = @intCast(after);
    return .ok;
}

/// Each page's label, as "iv" or "A-3", NULL for a page without one; `out` is one block for
/// `tpz_free`, NULL when the document labels no pages
pub export fn tpz_page_labels(doc: *Document, out: *?[*]?[*:0]const u8, count: *i32) Status {
    out.* = null;
    count.* = 0;
    if (!doc.hasPageLabels()) return .ok;
    const n = doc.pageCount();
    var strings: usize = 0;
    for (0..n) |i| if (doc.pageLabel(i)) |l| {
        strings += l.len + 1;
    };
    var block = Block(?[*:0]const u8).alloc(n, strings) orelse return .out_of_memory;
    for (block.items, 0..) |*dst, i| dst.* = if (doc.pageLabel(i)) |l| block.string(l) else null;
    out.* = block.items.ptr;
    count.* = @intCast(n);
    return .ok;
}

/// Mirrors `tpz_link`
pub const Link = extern struct {
    x0: f32,
    y0: f32,
    x1: f32,
    y1: f32,
    /// The page it goes to, -1 for a URI
    page: i32,
    /// Points down that page
    y: f32,
    /// Null for a link within the document
    uri: ?[*:0]const u8,
};

/// The links on `page`, in its points as displayed. `out` is one block for `tpz_free`, NULL
/// when there are none.
pub export fn tpz_page_links(doc: *Document, page: i32, out: *?[*]Link, count: *i32) Status {
    out.* = null;
    count.* = 0;
    const i = pageIndex(doc, page) orelse return .out_of_range;
    const links = doc.getPageLinks(i);
    if (links.len == 0) return .ok;
    var strings: usize = 0;
    for (links) |l| switch (l.target) {
        .external => |uri| strings += uri.len + 1,
        .internal => {},
    };
    var block = Block(Link).alloc(links.len, strings) orelse return .out_of_memory;
    for (links, block.items) |l, *dst| {
        dst.* = .{ .x0 = l.rect.x0, .y0 = l.rect.y0, .x1 = l.rect.x1, .y1 = l.rect.y1, .page = -1, .y = 0, .uri = null };
        switch (l.target) {
            .internal => |t| {
                dst.page = @intCast(t.page);
                dst.y = t.y_pt;
            },
            .external => |uri| dst.uri = block.string(uri),
        }
    }
    out.* = block.items.ptr;
    count.* = @intCast(links.len);
    return .ok;
}

/// Mirrors `tpz_rect`
pub const Rect = extern struct { x0: f32, y0: f32, x1: f32, y1: f32 };

/// Mirrors the `TPZ_SEARCH_*` flags
const SearchFlags = packed struct(u32) {
    case_sensitive: bool = false,
    whole_words: bool = false,
    ignore_accents: bool = false,
    regex: bool = false,
    _: u28 = 0,
};

/// Mirrors `tpz_search_match`
pub const SearchMatch = extern struct {
    /// One per line the match spans
    rects: [*]const Rect,
    rect_count: i32,
    /// The lines it spans, joined; null if they couldn't be read
    context: ?[*:0]const u8,
    /// The match, in bytes within `context`
    match_start: i32,
    match_len: i32,
};

/// What `query` and TPZ_SEARCH_* `flags` search for; free `needle`
const Search = struct { needle: [:0]u8, options: Document.SearchOptions };

/// Null for an empty query, which finds nothing; unknown flags and a regexp that doesn't
/// compile are invalid arguments
fn searchNeedle(doc: *Document, query: ?[*:0]const u8, flags: u32) StatusError!?Search {
    const q = std.mem.span(query orelse return error.InvalidArgument);
    const f: SearchFlags = @bitCast(flags);
    if (f._ != 0) return error.InvalidArgument;
    const options: Document.SearchOptions = .{
        .case_sensitive = f.case_sensitive,
        .whole_words = f.whole_words,
        .ignore_accents = f.ignore_accents,
        .regex = f.regex,
    };
    if (q.len == 0) return null;
    const needle = try options.needle(allocator, q);
    if (options.usesRegex() and !doc.searchNeedleValid(needle, options)) {
        allocator.free(needle);
        return error.InvalidArgument;
    }
    return .{ .needle = needle, .options = options };
}

/// How many times `query` occurs on each of `pages`, `n` of them, into `counts`, in one
/// call rather than one a page; a page that can't be searched counts 0
pub export fn tpz_count_matches(doc: *Document, query: ?[*:0]const u8, flags: u32, pages: ?[*]const i32, n: i32, counts: ?[*]i32) Status {
    if (n < 0) return .invalid_argument;
    if (n == 0) return .ok;
    const list = (pages orelse return .invalid_argument)[0..@intCast(n)];
    const out = (counts orelse return .invalid_argument)[0..@intCast(n)];
    @memset(out, 0);
    for (list) |page| _ = pageIndex(doc, page) orelse return .out_of_range;
    const search = (searchNeedle(doc, query, flags) catch |e| return status(e)) orelse return .ok;
    defer allocator.free(search.needle);

    var found: std.ArrayList(Document.SearchMatch) = .empty;
    defer found.deinit(allocator);
    for (list, out) |page, *count| {
        defer {
            for (found.items) |m| m.deinit(allocator);
            found.clearRetainingCapacity();
        }
        doc.searchPage(allocator, @intCast(page), search.needle, search.options, &found) catch |e| switch (e) {
            error.OutOfMemory => return .out_of_memory,
            else => continue,
        };
        count.* = @intCast(found.items.len);
    }
    return .ok;
}

/// Where `query` occurs on `page`, in reading order, in the page's points as displayed.
/// `out` is one block for `tpz_free`, NULL when there are none; an empty query finds
/// nothing, and a regexp that doesn't compile is an invalid argument.
pub export fn tpz_search_page(doc: *Document, page: i32, query: ?[*:0]const u8, flags: u32, out: *?[*]SearchMatch, count: *i32) Status {
    out.* = null;
    count.* = 0;
    const i = pageIndex(doc, page) orelse return .out_of_range;
    const search = (searchNeedle(doc, query, flags) catch |e| return status(e)) orelse return .ok;
    defer allocator.free(search.needle);

    var found: std.ArrayList(Document.SearchMatch) = .empty;
    defer {
        for (found.items) |m| m.deinit(allocator);
        found.deinit(allocator);
    }
    doc.searchPage(allocator, i, search.needle, search.options, &found) catch |e| switch (e) {
        error.OutOfMemory => return .out_of_memory,
        else => return .read_failed,
    };
    if (found.items.len == 0) return .ok;

    var rects: usize = 0;
    var strings: usize = 0;
    for (found.items) |m| {
        rects += 1 + m.more.len;
        if (m.context) |cx| strings += cx.len + 1;
    }
    var block = Block(SearchMatch).alloc(found.items.len, rects * @sizeOf(Rect) + strings) orelse return .out_of_memory;
    // Rects first, while what's left of the block is still aligned for them
    const all = block.take(Rect, rects);
    var next: usize = 0;
    for (found.items, block.items) |m, *dst| {
        const mine = all[next .. next + 1 + m.more.len];
        next += mine.len;
        mine[0] = rect(m.rect);
        for (m.more, mine[1..]) |r, *d| d.* = rect(r);
        dst.* = .{
            .rects = mine.ptr,
            .rect_count = @intCast(mine.len),
            .context = if (m.context) |cx| block.string(cx) else null,
            .match_start = @intCast(m.match_start),
            .match_len = @intCast(m.match_len),
        };
    }
    out.* = block.items.ptr;
    count.* = @intCast(found.items.len);
    return .ok;
}

/// Whether (x, y), in `page`'s points, is on a line of text
pub export fn tpz_text_at(doc: *Document, page: i32, x: f32, y: f32) bool {
    const i = pageIndex(doc, page) orelse return false;
    return doc.textAt(i, x, y);
}

/// Mirrors `tpz_select_mode`
const SelectMode = enum(c_int) { chars = 0, words = 1, lines = 2 };

/// Widens the selection from (ax, ay) to (bx, by), in place, to whole words or lines
pub export fn tpz_snap_selection(doc: *Document, page: i32, ax: *f32, ay: *f32, bx: *f32, by: *f32, mode: c_int) Status {
    const i = pageIndex(doc, page) orelse return .out_of_range;
    const m = std.enums.fromInt(SelectMode, mode) orelse return .invalid_argument;
    var a: Point = .{ .x = ax.*, .y = ay.* };
    var b: Point = .{ .x = bx.*, .y = by.* };
    doc.snapSelection(i, &a, &b, switch (m) {
        .chars => .chars,
        .words => .words,
        .lines => .lines,
    });
    ax.* = a.x;
    ay.* = a.y;
    bx.* = b.x;
    by.* = b.y;
    return .ok;
}

const Point = @import("core").geometry.PointPt;

/// The text from (ax, ay) to (bx, by) in reading order, a rectangle per line of it. `out`
/// is one block for `tpz_free`, NULL when it holds no text.
pub export fn tpz_selection_rects(doc: *Document, page: i32, ax: f32, ay: f32, bx: f32, by: f32, out: *?[*]Rect, count: *i32) Status {
    out.* = null;
    count.* = 0;
    const i = pageIndex(doc, page) orelse return .out_of_range;
    const rects = doc.highlightSelection(allocator, i, ax, ay, bx, by, .flow) catch return .out_of_memory;
    defer allocator.free(rects);
    if (rects.len == 0) return .ok;
    const block = Block(Rect).alloc(rects.len, 0) orelse return .out_of_memory;
    for (rects, block.items) |r, *dst| dst.* = rect(r);
    out.* = block.items.ptr;
    count.* = @intCast(rects.len);
    return .ok;
}

fn dupeCString(s: []const u8) ?[*:0]u8 {
    const block = Block(u8).alloc(s.len + 1, 0) orelse return null;
    @memcpy(block.items[0..s.len], s);
    block.items[s.len] = 0;
    return block.items[0..s.len :0].ptr;
}

/// The text from (ax, ay) to (bx, by) in reading order, as UTF-8 for `tpz_free`; NULL when
/// there is none
pub export fn tpz_selection_text(doc: *Document, page: i32, ax: f32, ay: f32, bx: f32, by: f32, out: *?[*:0]u8) Status {
    out.* = null;
    const i = pageIndex(doc, page) orelse return .out_of_range;
    const text = (doc.copySelection(allocator, i, ax, ay, bx, by, .flow) catch return .out_of_memory) orelse return .ok;
    defer allocator.free(text);
    out.* = dupeCString(text) orelse return .out_of_memory;
    return .ok;
}

/// The first few words from `y` points down `page`, as UTF-8 for `tpz_free`, to find the
/// place again with `tpz_find_near` once a book is laid out anew; NULL if too few
pub export fn tpz_words_from(doc: *Document, page: i32, y: f32, out: *?[*:0]u8) Status {
    out.* = null;
    const i = pageIndex(doc, page) orelse return .out_of_range;
    const words = doc.wordsFrom(allocator, i, y) orelse return .ok;
    defer allocator.free(words);
    out.* = dupeCString(words) orelse return .out_of_memory;
    return .ok;
}

/// Where `words`, from `tpz_words_from`, are on the page nearest `near`: `page` -1 if
/// nowhere near, else the page and the points down it
pub export fn tpz_find_near(doc: *Document, words: ?[*:0]const u8, near: i32, page: *i32, y: *f32) Status {
    page.* = -1;
    y.* = 0;
    const w = std.mem.span(words orelse return .invalid_argument);
    const n = pageIndex(doc, near) orelse return .out_of_range;
    const found = doc.findNear(allocator, w, n) orelse return .ok;
    page.* = @intCast(found.page_index);
    y.* = found.rect.y0;
    return .ok;
}

/// Mirrors `tpz_annot`
pub const Annot = extern struct {
    id: i32,
    type: i32,
    widget: i32,
    readonly: bool,
    has_color: bool,
    rect: Rect,
    color: [3]f32,
    border_width: f32,
    font_size: f32,
    contents: ?[*:0]const u8,
    author: ?[*:0]const u8,
    modified: i64,
    in_reply_to: i32,
    font: i32,
};

/// The annotations on `page`, in drawing order: one block for `tpz_free`, NULL when there
/// are none
pub export fn tpz_page_annots(doc: *Document, page: i32, out: *?[*]Annot, count: *i32) Status {
    out.* = null;
    count.* = 0;
    const i = pageIndex(doc, page) orelse return .out_of_range;
    const annots = doc.getPageAnnots(i);
    if (annots.len == 0) return .ok;
    var bytes: usize = 0;
    for (annots) |a| {
        if (a.contents) |s| bytes += s.len + 1;
        if (a.author) |s| bytes += s.len + 1;
    }
    var block = Block(Annot).alloc(annots.len, bytes) orelse return .out_of_memory;
    for (annots, block.items) |a, *item| {
        item.* = .{
            .id = a.obj_num,
            .type = @backingInt(a.annot_type),
            .widget = switch (a.widget_type) {
                .none => 0,
                .text => 1,
                .checkbox => 2,
                .radiobutton => 3,
                .other => 4,
                .choice => 5,
                .signature => 6,
                .signed => 7,
            },
            .readonly = a.is_readonly,
            .has_color = a.has_color,
            .rect = rect(a.rect),
            .color = a.color,
            .border_width = a.border_width,
            .font_size = a.font_size,
            .contents = if (a.contents) |s| block.string(s) else null,
            .author = if (a.author) |s| block.string(s) else null,
            .modified = a.modified,
            .in_reply_to = a.in_reply_to,
            .font = @backingInt(Document.FreeTextFont.of(std.mem.sliceTo(&a.font_name, 0))),
        };
    }
    out.* = block.items.ptr;
    count.* = @intCast(annots.len);
    return .ok;
}

// trapezist.h's TPZ_ANNOT_* are MuPDF's numbers, which a new MuPDF may move
comptime {
    const T = Document.AnnotType;
    for ([_]struct { T, c_int }{
        .{ .note, 0 },      .{ .free_text, 2 }, .{ .line, 3 },        .{ .square, 4 },
        .{ .circle, 5 },    .{ .polygon, 6 },   .{ .polyline, 7 },    .{ .highlight, 8 },
        .{ .underline, 9 }, .{ .squiggly, 10 }, .{ .strike_out, 11 }, .{ .redact, 12 },
        .{ .stamp, 13 },    .{ .caret, 14 },    .{ .ink, 15 },        .{ .file_attachment, 17 },
        .{ .widget, 21 },
    }) |pair| if (@backingInt(pair[0]) != pair[1]) @compileError("TPZ_ANNOT_" ++ @tagName(pair[0]) ++ " moved in MuPDF");
}

pub export fn tpz_set_annot_author(name: ?[*:0]const u8) void {
    Document.setAnnotAuthor(if (name) |n| std.mem.span(n) else "");
}

fn markup(kind: i32) ?Document.Markup {
    return switch (kind) {
        0 => .highlight,
        1 => .strike_out,
        2 => .underline,
        3 => .squiggly,
        else => null,
    };
}

pub export fn tpz_add_text_markup(doc: *Document, page: i32, kind: i32, rects: ?[*]const Rect, count: i32, rgb: *const [3]f32, id: *i32) Status {
    id.* = 0;
    const i = pageIndex(doc, page) orelse return .out_of_range;
    const k = markup(kind) orelse return .invalid_argument;
    const many = rectList(rects, count) orelse return .invalid_argument;
    id.* = doc.addTextMarkup(i, k, many, rgb.*) catch |e| return editFailed(e);
    return .ok;
}

pub export fn tpz_remark(doc: *Document, page: i32, id: *i32, kind: i32, rgb: *const [3]f32) Status {
    const i = pageIndex(doc, page) orelse return .out_of_range;
    const k = markup(kind) orelse return .invalid_argument;
    id.* = doc.remark(i, id.*, k, rgb.*, false) catch |e| return editFailed(e);
    return .ok;
}

pub export fn tpz_delete_annot(doc: *Document, page: i32, id: i32) Status {
    const i = pageIndex(doc, page) orelse return .out_of_range;
    doc.deleteAnnot(i, id, false) catch |e| return editFailed(e);
    return .ok;
}

/// `points` as x, y pairs, `stroke_counts[i]` of them in stroke i
pub export fn tpz_add_ink(doc: *Document, page: i32, stroke_counts: ?[*]const i32, strokes: i32, points: ?[*]const f32, point_count: i32, width: f32, rgb: *const [3]f32, opacity: f32, id: *i32) Status {
    id.* = 0;
    const i = pageIndex(doc, page) orelse return .out_of_range;
    if (strokes <= 0 or point_count <= 0) return .invalid_argument;
    const counts = (stroke_counts orelse return .invalid_argument)[0..@intCast(strokes)];
    var total: i64 = 0;
    for (counts) |n| {
        if (n <= 0) return .invalid_argument;
        total += n;
    }
    if (total != point_count) return .invalid_argument;
    const xy: [*]const Point = @ptrCast(points orelse return .invalid_argument);
    id.* = doc.addInk(i, @ptrCast(counts), xy[0..@intCast(point_count)], width, rgb.*, opacity) catch |e| return editFailed(e);
    return .ok;
}

pub export fn tpz_set_annot_style(doc: *Document, page: i32, id: i32, rgb: ?*const [3]f32, border_width: f32) Status {
    const i = pageIndex(doc, page) orelse return .out_of_range;
    if (rgb == null and !(border_width > 0)) return .invalid_argument;
    doc.setAnnotStyle(i, id, if (rgb) |c| c.* else null, if (border_width > 0) border_width else null, false) catch |e| return editFailed(e);
    return .ok;
}

/// Its icon's top-left corner at (x, y), kept on the page; `text` UTF-8
pub export fn tpz_add_note(doc: *Document, page: i32, x: f32, y: f32, rgb: *const [3]f32, text: [*:0]const u8, id: *i32) Status {
    id.* = 0;
    const i = pageIndex(doc, page) orelse return .out_of_range;
    id.* = doc.addNote(i, x, y, rgb.*, std.mem.span(text)) catch |e| return editFailed(e);
    return .ok;
}

pub export fn tpz_set_annot_contents(doc: *Document, page: i32, id: i32, text: [*:0]const u8) Status {
    const i = pageIndex(doc, page) orelse return .out_of_range;
    doc.setAnnotContents(i, id, std.mem.span(text), false) catch |e| return editFailed(e);
    return .ok;
}

pub export fn tpz_add_reply(doc: *Document, page: i32, parent: i32, text: [*:0]const u8, id: *i32) Status {
    id.* = 0;
    const i = pageIndex(doc, page) orelse return .out_of_range;
    id.* = doc.addReply(i, parent, std.mem.span(text), false) catch |e| return editFailed(e);
    return .ok;
}

/// The font's PDF name; null if `font` is none of TPZ_FONT_*
fn freeTextFont(font: i32) ?Document.FreeTextFont {
    return std.enums.fromInt(Document.FreeTextFont, font);
}

fn validFontSize(size: f32) bool {
    return size >= 1 and size <= 300;
}

pub export fn tpz_add_free_text(
    doc: *Document,
    page: i32,
    x: f32,
    y: f32,
    text: [*:0]const u8,
    font: i32,
    font_size: f32,
    rgb: *const [3]f32,
    id: *i32,
) Status {
    id.* = 0;
    const name = freeTextFont(font) orelse return .invalid_argument;
    if (!validFontSize(font_size)) return .invalid_argument;
    const i = pageIndex(doc, page) orelse return .out_of_range;
    const t = std.mem.span(text);
    const box = doc.fitFreeTextOnPage(i, t, x, y, name, font_size);
    id.* = doc.addFreeText(i, box, t, name, font_size, rgb.*) catch |e| return editFailed(e);
    return .ok;
}

pub export fn tpz_update_free_text(
    doc: *Document,
    page: i32,
    id: i32,
    text: [*:0]const u8,
    font: i32,
    font_size: f32,
    rgb: *const [3]f32,
) Status {
    const name = freeTextFont(font) orelse return .invalid_argument;
    if (!validFontSize(font_size)) return .invalid_argument;
    const i = pageIndex(doc, page) orelse return .out_of_range;
    doc.refitFreeText(i, id, std.mem.span(text), name, font_size, rgb.*) catch |e| return editFailed(e);
    return .ok;
}

/// `rgb`, 0 to 1, as 8-bit channels; null for none
fn inkOf(rgb: ?*const [3]f32) ?[3]u8 {
    const c = rgb orelse return null;
    var out: [3]u8 = undefined;
    for (&out, c) |*to, v| to.* = @intFromFloat(@round(std.math.clamp(v, 0, 1) * 255));
    return out;
}

/// A picture of a signature, from the image file at `path`, fitted in the box at (x, y)
/// `max_w` by `max_h`: as wide or as high as it is; in `ink` if not null
pub export fn tpz_add_signature(doc: *Document, page: i32, path: [*:0]const u8, x: f32, y: f32, max_w: f32, max_h: f32, ink: ?*const [3]f32, id: *i32) Status {
    id.* = 0;
    const i = pageIndex(doc, page) orelse return .out_of_range;
    if (!(max_w > 0 and max_h > 0)) return .invalid_argument;
    id.* = doc.addSignature(i, std.mem.span(path), x, y, max_w, max_h, inkOf(ink)) catch |e| return editFailed(e);
    return .ok;
}

/// As `tpz_add_signature`, from the image file's `len` bytes at `data`, which stay the caller's
pub export fn tpz_add_signature_memory(doc: *Document, page: i32, data: [*]const u8, len: usize, x: f32, y: f32, max_w: f32, max_h: f32, ink: ?*const [3]f32, id: *i32) Status {
    id.* = 0;
    const i = pageIndex(doc, page) orelse return .out_of_range;
    if (!(max_w > 0 and max_h > 0) or len == 0) return .invalid_argument;
    id.* = doc.addSignatureData(i, data[0..len], x, y, max_w, max_h, inkOf(ink)) catch |e| return editFailed(e);
    return .ok;
}

pub export fn tpz_add_image_stamp_memory(doc: *Document, page: i32, data: [*]const u8, len: usize, x: f32, y: f32, max_w: f32, max_h: f32, id: *i32) Status {
    id.* = 0;
    const i = pageIndex(doc, page) orelse return .out_of_range;
    if (!(max_w > 0 and max_h > 0) or len == 0) return .invalid_argument;
    id.* = doc.addImageStampData(i, data[0..len], x, y, max_w, max_h) catch |e| return editFailed(e);
    return .ok;
}

pub export fn tpz_add_shape(doc: *Document, page: i32, shape: i32, ax: f32, ay: f32, bx: f32, by: f32, rgb: *const [3]f32, width: f32, id: *i32) Status {
    id.* = 0;
    const i = pageIndex(doc, page) orelse return .out_of_range;
    const kind = std.enums.fromInt(Document.Shape, shape) orelse return .invalid_argument;
    if (kind == .polygon) return .invalid_argument;
    if (!(width > 0)) return .invalid_argument;
    id.* = doc.addShape(i, kind, .{ .x = ax, .y = ay }, .{ .x = bx, .y = by }, rgb.*, width) catch |e| return editFailed(e);
    return .ok;
}

fn rectList(rects: ?[*]const Rect, count: i32) ?[]const Document.SelectionRect {
    const r = rects orelse return null;
    if (count <= 0) return null;
    return @ptrCast(r[0..@intCast(count)]);
}

/// `rgb` null for black, `text` null or empty for none
fn redaction(rgb: ?*const [3]f32, text: ?[*:0]const u8) Document.Redaction {
    return .{ .fill = if (rgb) |c| c.* else null, .text = if (text) |t| std.mem.span(t) else "" };
}

pub export fn tpz_add_redaction(doc: *Document, page: i32, rects: ?[*]const Rect, count: i32, rgb: ?*const [3]f32, text: ?[*:0]const u8, id: *i32) Status {
    id.* = 0;
    const i = pageIndex(doc, page) orelse return .out_of_range;
    const many = rectList(rects, count) orelse return .invalid_argument;
    id.* = doc.addRedaction(i, many, redaction(rgb, text)) catch |e| return editFailed(e);
    return .ok;
}

pub export fn tpz_redact(doc: *Document, page: i32, rects: ?[*]const Rect, count: i32, rgb: ?*const [3]f32, text: ?[*:0]const u8) Status {
    const i = pageIndex(doc, page) orelse return .out_of_range;
    const many = rectList(rects, count) orelse return .invalid_argument;
    doc.redact(i, many, redaction(rgb, text)) catch |e| return editFailed(e);
    return .ok;
}

pub export fn tpz_has_redactions(doc: *Document) bool {
    return doc.isPdf() and doc.hasRedactions();
}

pub export fn tpz_apply_redactions(doc: *Document, pages: *i32) Status {
    pages.* = 0;
    pages.* = @intCast(doc.applyRedactions() catch |e| return editFailed(e));
    return .ok;
}

/// Moves, scales or turns an annotation by the matrix `m` (a, b, c, d, e, f), in page
/// points; a drawing's lines get `border_scale` times as wide
pub export fn tpz_transform_annot(doc: *Document, page: i32, id: i32, m: *const [6]f32, border_scale: f32) Status {
    const i = pageIndex(doc, page) orelse return .out_of_range;
    if (!(border_scale > 0)) return .invalid_argument;
    const matrix: mupdf.Matrix = .{ .a = m[0], .b = m[1], .c = m[2], .d = m[3], .e = m[4], .f = m[5] };
    doc.transformAnnot(i, id, matrix, border_scale, false) catch |e| return editFailed(e);
    return .ok;
}

/// Checks or unchecks a checkbox, or chooses a radio button: one in its group, maybe on
/// other pages
pub export fn tpz_toggle_widget(doc: *Document, page: i32, id: i32) Status {
    const i = pageIndex(doc, page) orelse return .out_of_range;
    doc.toggleWidget(i, id) catch |e| return editFailed(e);
    return .ok;
}

pub export fn tpz_set_text_widget_value(doc: *Document, page: i32, id: i32, text: [*:0]const u8) Status {
    const i = pageIndex(doc, page) orelse return .out_of_range;
    doc.setTextWidgetValue(i, id, std.mem.span(text)) catch |e| return editFailed(e);
    return .ok;
}

/// `count` distinct pages, in range, as given; caller frees
fn pageList(doc: *Document, pages: ?[*]const i32, count: i32) StatusError![]usize {
    if (count <= 0) return error.InvalidArgument;
    const given = (pages orelse return error.InvalidArgument)[0..@intCast(count)];
    var seen = try std.DynamicBitSetUnmanaged.initEmpty(allocator, doc.pageCount());
    defer seen.deinit(allocator);
    const list = try allocator.alloc(usize, given.len);
    errdefer allocator.free(list);
    for (given, list) |page, *to| {
        const i = pageIndex(doc, page) orelse return error.OutOfRange;
        if (seen.isSet(i)) return error.InvalidArgument;
        seen.set(i);
        to.* = i;
    }
    return list;
}

/// `count` page indices, as given, of a file not open; caller frees
fn pageIndices(pages: ?[*]const i32, count: i32) StatusError![]usize {
    if (count <= 0) return error.InvalidArgument;
    const given = (pages orelse return error.InvalidArgument)[0..@intCast(count)];
    const list = try allocator.alloc(usize, given.len);
    errdefer allocator.free(list);
    for (given, list) |p, *to| {
        if (p < 0) return error.OutOfRange;
        to.* = @intCast(p);
    }
    return list;
}

/// One undo step, as every page edit; at least one page must stay
pub export fn tpz_delete_pages(doc: *Document, pages: ?[*]const i32, count: i32) Status {
    const list = pageList(doc, pages, count) catch |e| return status(e);
    defer allocator.free(list);
    if (list.len == doc.pageCount()) return .invalid_argument;
    doc.deletePages(list) catch |e| return editFailed(e);
    return .ok;
}

/// The pages, in the order given, go before page `before` as it was numbered; the page
/// count puts them last
pub export fn tpz_move_pages(doc: *Document, pages: ?[*]const i32, count: i32, before: i32) Status {
    const list = pageList(doc, pages, count) catch |e| return status(e);
    defer allocator.free(list);
    if (before < 0 or before > doc.pageCount()) return .out_of_range;
    doc.movePages(list, @intCast(before)) catch |e| return editFailed(e);
    return .ok;
}

/// `degrees` clockwise, a multiple of 90
pub export fn tpz_rotate_pages(doc: *Document, pages: ?[*]const i32, count: i32, degrees: i32) Status {
    const list = pageList(doc, pages, count) catch |e| return status(e);
    defer allocator.free(list);
    if (@mod(degrees, 90) != 0) return .invalid_argument;
    doc.rotatePages(list, degrees) catch |e| return editFailed(e);
    return .ok;
}

pub export fn tpz_crop_pages(doc: *Document, pages: ?[*]const i32, count: i32, margin: f32, to_content: bool, same_size: bool) Status {
    const list = pageList(doc, pages, count) catch |e| return status(e);
    defer allocator.free(list);
    if (!(margin >= 0)) return .invalid_argument;
    doc.cropPages(list, .{ .margin = margin, .same_size = same_size, .full = !to_content }) catch |e| return editFailed(e);
    return .ok;
}

pub export fn tpz_cropped_pages(doc: *Document, out: *?[*]bool) Status {
    out.* = null;
    const cropped = doc.croppedPages(allocator) catch |e| return failed(e, .read_failed);
    out.* = if (cropped.len > 0) cropped.ptr else null;
    return .ok;
}

/// Mirrors `tpz_layer`
pub const Layer = extern struct {
    text: [*:0]const u8,
    depth: i32,
    kind: i32,
    shown: bool,
    locked: bool,
};

pub export fn tpz_layers(doc: *Document, out: *?[*]Layer, count: *i32) Status {
    out.* = null;
    count.* = 0;
    if (!doc.isPdf()) return .ok;
    const items = doc.layers(allocator) catch |e| return if (e == error.OutOfMemory) .out_of_memory else .read_failed;
    defer Document.freeLayers(allocator, items);
    if (items.len == 0) return .ok;
    var strings: usize = 0;
    for (items) |item| strings += item.text.len + 1;
    var block = Block(Layer).alloc(items.len, strings) orelse return .out_of_memory;
    for (items, block.items) |item, *dst| dst.* = .{
        .text = block.string(item.text),
        .depth = @intCast(item.depth),
        .kind = switch (item.kind) {
            .label => 0,
            .checkbox => 1,
            .radio => 2,
        },
        .shown = item.shown,
        .locked = item.locked,
    };
    out.* = block.items.ptr;
    count.* = @intCast(items.len);
    return .ok;
}

pub export fn tpz_toggle_layer(doc: *Document, index: i32) Status {
    if (index < 0) return .out_of_range;
    doc.toggleLayer(@intCast(index)) catch |e| return editFailed(e);
    return .ok;
}

pub export fn tpz_set_metadata(doc: *Document, key: [*:0]const u8, value: [*:0]const u8) Status {
    if (!doc.isPdf()) return .not_pdf;
    if (!std.mem.startsWith(u8, std.mem.span(key), "info:")) return .invalid_argument;
    doc.setMetadata(key, std.mem.span(value)) catch |e| return editFailed(e);
    return .ok;
}

pub export fn tpz_set_metadata_date(doc: *Document, key: [*:0]const u8, clear: bool, seconds: i64) Status {
    if (!doc.isPdf()) return .not_pdf;
    if (!std.mem.startsWith(u8, std.mem.span(key), "info:")) return .invalid_argument;
    if (clear) {
        doc.setMetadata(key, "") catch |e| return editFailed(e);
    } else {
        doc.setDate(key, seconds) catch |e| return editFailed(e);
    }
    return .ok;
}

/// Every page of the PDF at `path` before page `at`, which may be the page count
pub export fn tpz_insert_file(doc: *Document, at: i32, path: [*:0]const u8, inserted: *i32) Status {
    inserted.* = 0;
    if (at < 0 or at > doc.pageCount()) return .out_of_range;
    const n = doc.insertFiles(@intCast(at), &.{path}) catch |e| return editFailed(e);
    inserted.* = @intCast(n);
    return .ok;
}

/// As `tpz_insert_file`, from a PDF file's `len` bytes at `data`, which stay the caller's
pub export fn tpz_insert_memory(doc: *Document, at: i32, data: [*]const u8, len: usize, inserted: *i32) Status {
    inserted.* = 0;
    if (at < 0 or at > doc.pageCount()) return .out_of_range;
    if (len == 0) return .invalid_argument;
    const n = doc.insertData(@intCast(at), data[0..len]) catch |e| return editFailed(e);
    inserted.* = @intCast(n);
    return .ok;
}

/// The pages, in the order given, as a new PDF in `out`, `len` bytes, for `tpz_free`
pub export fn tpz_extract_pages_memory(doc: *Document, pages: ?[*]const i32, count: i32, out: *?[*]u8, len: *usize) Status {
    out.* = null;
    len.* = 0;
    const list = pageList(doc, pages, count) catch |e| return status(e);
    defer allocator.free(list);
    const bytes = doc.extractPagesToMemory(list) catch |e| return failed(e, .save_failed);
    setBytesOut(bytes, out, len);
    return .ok;
}

/// The pages, in the order given, written to a new PDF at `path`; the document is unchanged
pub export fn tpz_extract_pages(doc: *Document, pages: ?[*]const i32, count: i32, path: [*:0]const u8) Status {
    const list = pageList(doc, pages, count) catch |e| return status(e);
    defer allocator.free(list);
    doc.extractPages(list, std.mem.span(path)) catch |e| return failed(e, .save_failed);
    return .ok;
}

/// Mirrors `tpz_source`
pub const Source = extern struct {
    path: ?[*:0]const u8 = null,
    data: ?[*]const u8 = null,
    len: usize = 0,
    password: ?[*:0]const u8 = null,

    /// As the core reads it; null if it names neither a file nor bytes
    fn files(src: ?*const Source) ?Document.Files.Source {
        const s = src orelse return null;
        const from: Document.Files.Source.From = if (s.path) |p|
            .{ .path = std.mem.span(p) }
        else if (s.data) |d|
            (if (s.len > 0) .{ .bytes = d[0..s.len] } else return null)
        else
            return null;
        return .{ .from = from, .password = optSpan(s.password) };
    }
};

/// Mirrors `tpz_dest`
pub const Dest = extern struct {
    data: ?[*]u8 = null,
    len: usize = 0,
    path: ?[*:0]const u8 = null,

    /// Where the core writes: `dst`'s path, else `bytes`, for `finish`
    fn begin(dst: *Dest, bytes: *[]u8) Document.Files.Dest {
        dst.data = null;
        dst.len = 0;
        return if (dst.path) |p| .{ .path = std.mem.span(p) } else .{ .bytes = bytes };
    }

    /// `bytes` written, given to the caller when there's no path
    fn finish(dst: *Dest, bytes: []u8) void {
        if (dst.path == null) setBytesOut(bytes, &dst.data, &dst.len);
    }
};

comptime {
    if (@sizeOf(usize) == 4) {
        std.debug.assert(@offsetOf(Source, "data") == 4);
        std.debug.assert(@offsetOf(Source, "len") == 8);
        std.debug.assert(@offsetOf(Source, "password") == 12);
        std.debug.assert(@sizeOf(Source) == 16);
        // The bytes where web/core.js reads a call's out pointer and length
        std.debug.assert(@offsetOf(Dest, "len") == 4);
        std.debug.assert(@offsetOf(Dest, "path") == 8);
        std.debug.assert(@sizeOf(Dest) == 12);
    }
}

/// Mirrors `tpz_rewrite_options`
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

fn rewriteOptions(o: RewriteOptions) ?Document.Files.RewriteOptions {
    var opts: Document.Files.RewriteOptions = .{
        .bake_annots = o.flatten_annots,
        .bake_widgets = o.flatten_fields,
        .redraw_fields = o.redraw_fields,
    };
    switch (o.compress) {
        0 => {},
        1 => opts.compress = Document.Files.CompressLevel.lossless.options(),
        2 => opts.compress = Document.Files.CompressLevel.balanced.options(),
        3 => opts.compress = Document.Files.CompressLevel.smallest.options(),
        else => return null,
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

/// The caller's buffer for an error message, emptied
fn errBuf(err: ?[*]u8, err_len: usize) []u8 {
    const b = (err orelse return &.{})[0..err_len];
    if (b.len > 0) b[0] = 0;
    return b;
}

/// `msg` in the caller's error buffer, if it gave one
fn setErr(err: []u8, msg: []const u8) void {
    if (err.len > 0) Document.copyZ(err, msg);
}

/// MuPDF's last caught message in `err`, and `st`
fn caughtFailed(ctx: *mupdf.Ctx, err: []u8, st: Status) Status {
    setErr(err, mupdf.caughtMessage(ctx));
    return st;
}

/// The string a C caller passed, or null
fn optSpan(s: ?[*:0]const u8) ?[:0]const u8 {
    return if (s) |p| std.mem.span(p) else null;
}

/// MuPDF's message, or what failed, in `err`
fn rewriteFailed(ctx: *mupdf.Ctx, e: anyerror, err: []u8) Status {
    const msg: []const u8 = switch (e) {
        error.PasswordTooLong => "The password is too long",
        error.RewriteFailed => return caughtFailed(ctx, err, .save_failed),
        error.OutOfMemory => return .out_of_memory,
        else => @errorName(e),
    };
    setErr(err, msg);
    return .save_failed;
}

/// As `tpz_rewrite_ex` with only the base options
pub export fn tpz_rewrite(src: ?*const Source, dst: ?*Dest, options: ?*const RewriteOptions, err: ?[*]u8, err_len: usize) Status {
    return tpz_rewrite_ex(src, dst, &.{ .base = if (options) |o| o.* else .{} }, err, err_len);
}

/// Mirrors `tpz_changed`
pub const Changed = extern struct { kind: i32, page: i32 };

fn changed(c: Document.Changed) Changed {
    return switch (c) {
        .page => |p| .{ .kind = 0, .page = @intCast(p) },
        .any => .{ .kind = 1, .page = -1 },
        .pages => .{ .kind = 2, .page = -1 },
        .outline => .{ .kind = 3, .page = -1 },
        // Pages, as Android rereads their labels with them
        .labels => .{ .kind = 2, .page = -1 },
        // Nothing drawn changes
        .attachments => .{ .kind = 1, .page = -1 },
    };
}

pub export fn tpz_can_undo(doc: *Document) bool {
    return doc.canUndo();
}

pub export fn tpz_can_redo(doc: *Document) bool {
    return doc.canRedo();
}

pub export fn tpz_undo(doc: *Document, out: *Changed) Status {
    out.* = .{ .kind = 1, .page = -1 };
    if (!doc.canUndo()) return .invalid_argument;
    out.* = changed(doc.undo() catch |e| return editFailed(e));
    return .ok;
}

pub export fn tpz_redo(doc: *Document, out: *Changed) Status {
    out.* = .{ .kind = 1, .page = -1 };
    if (!doc.canRedo()) return .invalid_argument;
    out.* = changed(doc.redo() catch |e| return editFailed(e));
    return .ok;
}

fn rect(r: Document.SelectionRect) Rect {
    return .{ .x0 = r.x0, .y0 = r.y0, .x1 = r.x1, .y1 = r.y1 };
}

/// One malloc block for `tpz_free`: an array of `T`, then what its items point to: arrays
/// taken first, then strings
fn Block(comptime T: type) type {
    return struct {
        items: []T,
        rest: []u8,

        fn alloc(n: usize, string_bytes: usize) ?@This() {
            comptime std.debug.assert(@alignOf(T) <= @alignOf(std.c.max_align_t));
            const head = n * @sizeOf(T);
            const raw: [*]u8 = @ptrCast(std.c.malloc(head + string_bytes) orelse return null);
            return .{ .items = @as([*]T, @ptrCast(@alignCast(raw)))[0..n], .rest = raw[head .. head + string_bytes] };
        }

        /// Room for `n` of `U` from what's left; before any string, so it stays aligned
        fn take(self: *@This(), comptime U: type, n: usize) []U {
            comptime std.debug.assert(@sizeOf(T) % @alignOf(U) == 0);
            std.debug.assert(std.mem.isAligned(@intFromPtr(self.rest.ptr), @alignOf(U)));
            const bytes = self.rest[0 .. n * @sizeOf(U)];
            self.rest = self.rest[bytes.len..];
            return @as([*]U, @ptrCast(@alignCast(bytes.ptr)))[0..n];
        }

        /// Copies `s` in, NUL-terminated
        fn string(self: *@This(), s: []const u8) [*:0]const u8 {
            const dst = self.rest[0 .. s.len + 1];
            @memcpy(dst[0..s.len], s);
            dst[s.len] = 0;
            self.rest = self.rest[s.len + 1 ..];
            return dst[0..s.len :0];
        }
    };
}

/// What helpers fail with, for exports to return as a Status
const StatusError = error{ OutOfRange, InvalidArgument, OutOfMemory };

fn status(e: StatusError) Status {
    return switch (e) {
        error.OutOfRange => .out_of_range,
        error.InvalidArgument => .invalid_argument,
        error.OutOfMemory => .out_of_memory,
    };
}

/// `otherwise`, unless the document isn't a PDF or memory ran out
fn failed(e: anyerror, otherwise: Status) Status {
    return switch (e) {
        error.NotPdf => .not_pdf,
        error.OutOfMemory => .out_of_memory,
        else => otherwise,
    };
}

fn editFailed(e: anyerror) Status {
    return failed(e, .edit_failed);
}

fn pageIndex(doc: *const Document, page: i32) ?usize {
    if (page < 0 or page >= doc.pageCount()) return null;
    return @intCast(page);
}

// ---- Extended Annotations, Forms, Editing, Inspection & Tools ----

/// Hands a malloc-backed byte slice to C callers, ensuring empty slices produce NULL so
/// calling `tpz_free(*out)` never frees a Zig empty-slice sentinel pointer.
fn setBytesOut(bytes: []u8, out: *?[*]u8, len: *usize) void {
    if (bytes.len == 0) {
        allocator.free(bytes);
        out.* = null;
        len.* = 0;
    } else {
        out.* = bytes.ptr;
        len.* = bytes.len;
    }
}

pub export fn tpz_add_polygon(doc: *Document, page: i32, points: ?[*]const f32, point_count: i32, rgb: *const [3]f32, width: f32, id: *i32) Status {
    id.* = 0;
    const i = pageIndex(doc, page) orelse return .out_of_range;
    if (point_count < 3 or !(width > 0)) return .invalid_argument;
    const xy: [*]const Point = @ptrCast(points orelse return .invalid_argument);
    id.* = doc.addPolygon(i, xy[0..@intCast(point_count)], rgb.*, width) catch |e| return editFailed(e);
    return .ok;
}

pub export fn tpz_add_caret(doc: *Document, page: i32, x0: f32, y0: f32, x1: f32, y1: f32, rgb: *const [3]f32, text: ?[*:0]const u8, id: *i32) Status {
    id.* = 0;
    const i = pageIndex(doc, page) orelse return .out_of_range;
    const r: Document.SelectionRect = .{ .x0 = @min(x0, x1), .y0 = @min(y0, y1), .x1 = @max(x0, x1), .y1 = @max(y0, y1) };
    const t = optSpan(text);
    id.* = doc.addCaretWithText(i, r, rgb.*, t) catch |e| return editFailed(e);
    return .ok;
}

pub export fn tpz_set_stamp_image_memory(doc: *Document, page: i32, id: i32, data: ?[*]const u8, len: usize) Status {
    const i = pageIndex(doc, page) orelse return .out_of_range;
    const d = data orelse return .invalid_argument;
    if (len == 0) return .invalid_argument;
    doc.setStampImageData(i, id, d[0..len]) catch |e| return editFailed(e);
    return .ok;
}

pub export fn tpz_add_redaction_ex(doc: *Document, page: i32, rects: ?[*]const Rect, count: i32, rgb: ?*const [3]f32, text: ?[*:0]const u8, repeat: bool, id: *i32) Status {
    id.* = 0;
    const i = pageIndex(doc, page) orelse return .out_of_range;
    const many = rectList(rects, count) orelse return .invalid_argument;
    var opts = redaction(rgb, text);
    opts.repeat = repeat;
    id.* = doc.addRedaction(i, many, opts) catch |e| return editFailed(e);
    return .ok;
}

pub export fn tpz_set_overlay_text(doc: *Document, page: i32, id: i32, text: ?[*:0]const u8) Status {
    const i = pageIndex(doc, page) orelse return .out_of_range;
    const t: [:0]const u8 = if (text) |s| std.mem.span(s) else "";
    doc.setOverlayText(i, id, t, false) catch |e| return editFailed(e);
    return .ok;
}

pub export fn tpz_overlay_text(doc: *Document, page: i32, id: i32, out: *?[*:0]u8) Status {
    out.* = null;
    const i = pageIndex(doc, page) orelse return .out_of_range;
    var buf: [1024]u8 = undefined;
    const text = doc.overlayText(i, id, &buf) orelse return .ok;
    out.* = dupeCString(text) orelse return .out_of_memory;
    return .ok;
}

pub export fn tpz_set_overlay_repeat(doc: *Document, page: i32, id: i32, repeat: bool) Status {
    const i = pageIndex(doc, page) orelse return .out_of_range;
    doc.setOverlayRepeat(i, id, repeat, false) catch |e| return editFailed(e);
    return .ok;
}

pub export fn tpz_overlay_repeats(doc: *Document, page: i32, id: i32) bool {
    const i = pageIndex(doc, page) orelse return false;
    return doc.overlayRepeats(i, id);
}

pub export fn tpz_copy_annot(doc: *Document, page: i32, id: i32, out: *?[*]u8, len: *usize) Status {
    out.* = null;
    len.* = 0;
    const i = pageIndex(doc, page) orelse return .out_of_range;
    const clip = doc.copyAnnot(allocator, i, id) catch |e| return failed(e, .read_failed);
    setBytesOut(clip, out, len);
    return .ok;
}

pub export fn tpz_paste_annot(doc: *Document, page: i32, data: ?[*]const u8, len: usize, has_pos: bool, x: f32, y: f32, id: *i32) Status {
    id.* = 0;
    const i = pageIndex(doc, page) orelse return .out_of_range;
    const d = data orelse return .invalid_argument;
    if (len == 0) return .invalid_argument;
    const at: ?Point = if (has_pos) .{ .x = x, .y = y } else null;
    id.* = doc.pasteAnnot(i, d[0..len], at) catch |e| return editFailed(e);
    return .ok;
}

pub export fn tpz_add_links(doc: *Document, page: i32, rects: ?[*]const Rect, count: i32, uri: ?[*:0]const u8) Status {
    const i = pageIndex(doc, page) orelse return .out_of_range;
    const many = rectList(rects, count) orelse return .invalid_argument;
    const u = std.mem.span(uri orelse return .invalid_argument);
    if (u.len == 0) return .invalid_argument;
    const copy = allocator.dupeSentinel(u8, u, 0) catch return .out_of_memory;
    defer allocator.free(copy);
    doc.addLinks(i, many, .{ .external = copy }) catch |e| return editFailed(e);
    return .ok;
}

pub const ChoiceOption = extern struct {
    label: [*:0]const u8,
    export_value: [*:0]const u8,
};

pub const FieldProps = extern struct {
    name: [*:0]const u8,
    tooltip: [*:0]const u8,
    value: [*:0]const u8,
    options: ?[*]const ChoiceOption,
    option_count: i32,
    read_only: bool,
    required: bool,
    multiline: bool,
};

pub export fn tpz_add_field(doc: *Document, page: i32, kind: i32, x0: f32, y0: f32, x1: f32, y1: f32, join: i32, id: *i32) Status {
    id.* = 0;
    const i = pageIndex(doc, page) orelse return .out_of_range;
    const k = std.enums.fromInt(Document.FieldKind, kind) orelse return .invalid_argument;
    const r: Document.SelectionRect = .{ .x0 = @min(x0, x1), .y0 = @min(y0, y1), .x1 = @max(x0, x1), .y1 = @max(y0, y1) };
    if (!(r.x1 > r.x0 and r.y1 > r.y0)) return .invalid_argument;
    id.* = doc.addField(i, k, r, if (join > 0) join else null) catch |e| return editFailed(e);
    return .ok;
}

pub export fn tpz_field_props(doc: *Document, page: i32, id: i32, out: *?*FieldProps) Status {
    out.* = null;
    const i = pageIndex(doc, page) orelse return .out_of_range;
    const p = doc.fieldProps(allocator, i, id) catch |e| return failed(e, .read_failed);
    defer Document.freeFieldProps(allocator, p);
    const opts: []Document.ChoiceOption = doc.choiceOptions(allocator, i, id) catch &.{};
    defer if (opts.len > 0) Document.freeChoiceOptions(allocator, opts);

    var strings: usize = p.name.len + 1 + p.tooltip.len + 1 + p.value.len + 1;
    for (opts) |o| strings += o.label.len + 1 + o.value.len + 1;
    var block = Block(FieldProps).alloc(1, opts.len * @sizeOf(ChoiceOption) + strings) orelse return .out_of_memory;
    const opt_slice: []ChoiceOption = if (opts.len > 0) block.take(ChoiceOption, opts.len) else &.{};
    for (opts, opt_slice) |o, *dst| dst.* = .{
        .label = block.string(o.label),
        .export_value = block.string(o.value),
    };
    block.items[0] = .{
        .name = block.string(p.name),
        .tooltip = block.string(p.tooltip),
        .value = block.string(p.value),
        .options = if (opt_slice.len > 0) opt_slice.ptr else null,
        .option_count = @intCast(opts.len),
        .read_only = p.read_only,
        .required = p.required,
        .multiline = p.multiline,
    };
    out.* = &block.items[0];
    return .ok;
}

pub export fn tpz_set_field_props(doc: *Document, page: i32, id: i32, props: ?*const FieldProps, has_options: bool) Status {
    const i = pageIndex(doc, page) orelse return .out_of_range;
    const p = props orelse return .invalid_argument;
    const fp: Document.FieldProps = .{
        .name = std.mem.span(p.name),
        .tooltip = std.mem.span(p.tooltip),
        .value = std.mem.span(p.value),
        .read_only = p.read_only,
        .required = p.required,
        .multiline = p.multiline,
    };
    var opt_list: ?[]Document.ChoiceOption = null;
    defer if (opt_list) |ol| allocator.free(ol);
    if (has_options) {
        if (p.option_count < 0) return .invalid_argument;
        const n: usize = @intCast(p.option_count);
        const list = allocator.alloc(Document.ChoiceOption, n) catch return .out_of_memory;
        if (n > 0) {
            const src = (p.options orelse {
                allocator.free(list);
                return .invalid_argument;
            })[0..n];
            for (src, list) |s, *d| d.* = .{
                .label = std.mem.span(s.label),
                .value = std.mem.span(s.export_value),
            };
        }
        opt_list = list;
    }
    doc.setFieldProps(i, id, fp, opt_list) catch |e| return editFailed(e);
    return .ok;
}

pub export fn tpz_set_choice_value(doc: *Document, page: i32, id: i32, value: ?[*:0]const u8) Status {
    const i = pageIndex(doc, page) orelse return .out_of_range;
    const v = std.mem.span(value orelse return .invalid_argument);
    doc.setTextWidgetValue(i, id, v) catch |e| return editFailed(e);
    return .ok;
}

pub export fn tpz_has_form_fields(doc: *Document) bool {
    return doc.isPdf() and doc.hasFormFields();
}

pub export fn tpz_export_form_data(doc: *Document, format: i32, pdf_name: ?[*:0]const u8, out: *?[*]u8, len: *usize) Status {
    out.* = null;
    len.* = 0;
    if (!doc.isPdf()) return .not_pdf;
    const fmt: Document.FormData.Format = switch (format) {
        0 => .fdf,
        1 => .xfdf,
        else => return .invalid_argument,
    };
    const name: []const u8 = if (pdf_name) |n| std.mem.span(n) else "document.pdf";
    const bytes = doc.exportFormData(allocator, fmt, name) catch |e| return failed(e, .read_failed);
    setBytesOut(bytes, out, len);
    return .ok;
}

pub export fn tpz_import_form_data(doc: *Document, data: ?[*]const u8, len: usize, filled: *i32) Status {
    filled.* = 0;
    if (!doc.isPdf()) return .not_pdf;
    const d = data orelse return .invalid_argument;
    if (len == 0) return .invalid_argument;
    const res = doc.importFormData(d[0..len]) catch |e| return editFailed(e);
    filled.* = @intCast(res.filled);
    return .ok;
}

/// How a paragraph's lines wrap, as `Document.Wrap`
pub const Wrap = extern struct {
    left: f32,
    right: f32,
    pitch: f32,
    /// 0 left, 1 center, 2 right, 3 justify
    alignment: i32,

    fn of(w: Document.Wrap) Wrap {
        return .{ .left = w.left, .right = w.right, .pitch = w.pitch, .alignment = @backingInt(w.alignment) };
    }

    fn toCore(self: Wrap) ?Document.Wrap {
        const n = std.math.cast(u2, self.alignment) orelse return null;
        if (!(self.pitch > 0) or !(self.right > self.left)) return null;
        return .{ .left = self.left, .right = self.right, .pitch = self.pitch, .alignment = @fromBackingInt(@intCast(n)) };
    }
};

/// How a run of a text block's characters looks, as `tpz_text_block_at` gives it; or how
/// it is to, as `tpz_replace_text` takes it, -1 or false keeping what each has
pub const StyleRun = extern struct {
    /// Its first character, and how many, counted in characters
    start: i32,
    len: i32,
    /// TPZ_FONT_*, its font's closest; -1 to keep each character's
    family: i32,
    /// Its font's family's name, as people know it; to set it in a family of the line's
    /// fonts or installed by name, instead of `family`, else null
    family_name: ?[*:0]const u8,
    /// Points; 0 to keep
    size: f32,
    rgb: [3]f32,
    highlight: [3]f32,
    /// 1 or 0; -1 to keep
    bold: i8,
    italic: i8,
    underline: i8,
    strikethrough: i8,
    /// Whether to set `rgb`
    has_rgb: bool,
    /// 1 to set `highlight`, 0 for none, -1 to keep
    has_highlight: i8,
    /// Its font's id among `tpz_document_families`', 0 if none; to set it in that font's
    /// family of the document's own fonts, instead of `family` and `family_name`, else 0
    document_font: i32,

    fn of(run: Document.LineFont, len: usize, family_name: [*:0]const u8) StyleRun {
        return .{
            .start = @intCast(run.start),
            .len = @intCast(len),
            .family = @backingInt(run.family),
            .family_name = family_name,
            .size = run.size,
            .rgb = run.color,
            .highlight = run.highlight orelse .{ 0, 0, 0 },
            .bold = @intFromBool(run.bold),
            .italic = @intFromBool(run.italic),
            .underline = @intFromBool(run.underline),
            .strikethrough = @intFromBool(run.strikethrough),
            .has_rgb = true,
            .has_highlight = @intFromBool(run.highlight != null),
            .document_font = run.id,
        };
    }

    fn change(self: StyleRun) error{InvalidArgument}!Document.CharStyle {
        const flag = struct {
            fn f(v: i8) error{InvalidArgument}!?bool {
                return switch (v) {
                    -1 => null,
                    0 => false,
                    1 => true,
                    else => error.InvalidArgument,
                };
            }
        }.f;
        if (self.size != 0 and !validFontSize(self.size)) return error.InvalidArgument;
        return .{
            .family = if (self.document_font > 0)
                .{ .document = self.document_font }
            else if (self.family_name) |n|
                .{ .named = std.mem.span(n) }
            else if (self.family < 0)
                null
            else
                .{ .standard = freeTextFont(self.family) orelse return error.InvalidArgument },
            .size = if (self.size > 0) self.size else null,
            .color = if (self.has_rgb) self.rgb else null,
            .bold = try flag(self.bold),
            .italic = try flag(self.italic),
            .underline = try flag(self.underline),
            .strikethrough = try flag(self.strikethrough),
            .highlight = switch (self.has_highlight) {
                -1 => null,
                0 => @as(?[3]f32, null),
                1 => @as(?[3]f32, self.highlight),
                else => return error.InvalidArgument,
            },
        };
    }
};

pub const TextBlock = extern struct {
    x0: f32,
    y0: f32,
    x1: f32,
    y1: f32,
    origin_x: f32,
    origin_y: f32,
    text: [*:0]const u8,
    font_size: f32,
    recognized: bool,
    /// Whether `wrap` holds how a paragraph of more than one line wraps
    wrapped: bool,
    /// What to erase when retyping: only these lines, not their neighbours
    band: Rect,
    wrap: Wrap,
    /// Its first character's font family, as free text's fonts: retyped in its own fonts
    /// unless another is chosen
    family: i32,
    /// Its first character's colour
    rgb: [3]f32,
    bold: bool,
    italic: bool,
    /// Its runs of characters each in one font, size, colour and decoration
    runs: [*]const StyleRun,
    n_runs: i32,
    /// From one baseline to the next, in ems of its first character: a paragraph's
    /// pitch, 1.2 for a line
    spacing: f32,
};

// As web/core.js reads it
comptime {
    if (@sizeOf(usize) == 4) {
        std.debug.assert(@offsetOf(TextBlock, "font_size") == 28);
        std.debug.assert(@offsetOf(TextBlock, "wrapped") == 33);
        std.debug.assert(@offsetOf(TextBlock, "band") == 36);
        std.debug.assert(@offsetOf(TextBlock, "wrap") == 52);
        std.debug.assert(@offsetOf(TextBlock, "family") == 68);
        std.debug.assert(@offsetOf(TextBlock, "rgb") == 72);
        std.debug.assert(@offsetOf(TextBlock, "bold") == 84);
        std.debug.assert(@offsetOf(TextBlock, "italic") == 85);
        std.debug.assert(@offsetOf(TextBlock, "runs") == 88);
        std.debug.assert(@offsetOf(TextBlock, "n_runs") == 92);
        std.debug.assert(@offsetOf(TextBlock, "spacing") == 96);
        std.debug.assert(@offsetOf(StyleRun, "family_name") == 12);
        std.debug.assert(@offsetOf(StyleRun, "size") == 16);
        std.debug.assert(@offsetOf(StyleRun, "rgb") == 20);
        std.debug.assert(@offsetOf(StyleRun, "highlight") == 32);
        std.debug.assert(@offsetOf(StyleRun, "bold") == 44);
        std.debug.assert(@offsetOf(StyleRun, "has_rgb") == 48);
        std.debug.assert(@offsetOf(StyleRun, "has_highlight") == 49);
        std.debug.assert(@offsetOf(StyleRun, "document_font") == 52);
        std.debug.assert(@sizeOf(StyleRun) == 56);
        std.debug.assert(@offsetOf(DocumentFont, "family") == 12);
        std.debug.assert(@offsetOf(DocumentFont, "bold") == 16);
        std.debug.assert(@sizeOf(DocumentFont) == 20);
        std.debug.assert(@offsetOf(DocumentFamily, "faces") == 8);
        std.debug.assert(@sizeOf(DocumentFamily) == 16);
        std.debug.assert(@sizeOf(FontFamily) == 8);
        std.debug.assert(@sizeOf(Wrap) == 16);
    }
}

pub export fn tpz_text_block_at(doc: *Document, page: i32, x: f32, y: f32, out: *?*TextBlock) Status {
    out.* = null;
    const i = pageIndex(doc, page) orelse return .out_of_range;
    const line = doc.paragraphAt(allocator, i, x, y) orelse return .ok;
    defer line.deinit(allocator);
    const fonts = doc.lineFonts(allocator, i, line) orelse &.{};
    defer Document.LineFont.deinitAll(fonts, allocator);
    var names_len: usize = 0;
    for (fonts) |f| names_len += f.family_name.len + 1;
    var block = Block(TextBlock).alloc(1, fonts.len * @sizeOf(StyleRun) + names_len + line.text.len + 1) orelse return .out_of_memory;
    const runs = block.take(StyleRun, fonts.len);
    const n_chars = std.unicode.utf8CountCodepoints(line.text) catch line.text.len;
    for (fonts, runs, 0..) |f, *r, k| {
        const end = if (k + 1 < fonts.len) fonts[k + 1].start else n_chars;
        r.* = .of(f, end -| f.start, block.string(f.family_name));
    }
    const band = line.band();
    block.items[0] = .{
        .x0 = line.rect.x0,
        .y0 = line.rect.y0,
        .x1 = line.rect.x1,
        .y1 = line.rect.y1,
        .origin_x = line.origin.x,
        .origin_y = line.origin.y,
        .text = block.string(line.text),
        .font_size = line.size,
        .recognized = line.recognized,
        .wrapped = line.wrap != null,
        .band = .{ .x0 = band.x0, .y0 = band.y0, .x1 = band.x1, .y1 = band.y1 },
        .wrap = if (line.wrap) |w| .of(w) else std.mem.zeroes(Wrap),
        .family = @backingInt(line.family),
        .rgb = line.color,
        .bold = line.bold,
        .italic = line.italic,
        .runs = runs.ptr,
        .n_runs = @intCast(runs.len),
        .spacing = line.spacing(),
    };
    out.* = &block.items[0];
    return .ok;
}

pub export fn tpz_replace_text(
    doc: *Document,
    page: i32,
    remove: ?*const Rect,
    text: ?[*:0]const u8,
    origin_x: f32,
    origin_y: f32,
    wrap: ?*const Wrap,
    alignment: i32,
    spacing: f32,
    runs: ?[*]const StyleRun,
    n_runs: i32,
    recognized: bool,
    overflows: ?*bool,
) Status {
    const i = pageIndex(doc, page) orelse return .out_of_range;
    const rem = remove orelse return .invalid_argument;
    const t = std.mem.span(text orelse return .invalid_argument);
    if (spacing < 0 or spacing > 10) return .invalid_argument;
    const paragraph: ?Document.Wrap = if (wrap) |w| (w.toCore() orelse return .invalid_argument) else null;
    const aligned: ?Document.Wrap.Alignment = if (alignment < 0) null else std.enums.fromInt(Document.Wrap.Alignment, alignment) orelse return .invalid_argument;
    const styles = charStyles(t, runs, n_runs) catch |e| return failed(e, .invalid_argument);
    defer if (styles) |st| allocator.free(st);

    const fit = doc.replaceText(i, .{ .x0 = rem.x0, .y0 = rem.y0, .x1 = rem.x1, .y1 = rem.y1 }, .{
        .text = t,
        .origin = .{ .x = origin_x, .y = origin_y },
        .styles = styles,
        .alignment = aligned,
        .spacing = if (spacing > 0) spacing else null,
        .wrap = paragraph,
        .recognized = recognized,
    }) catch |e| return editFailed(e);
    if (overflows) |o| o.* = fit == .overflows;
    return .ok;
}

/// A style for each character of `text`, from `runs`; null for none
fn charStyles(text: []const u8, runs: ?[*]const StyleRun, n_runs: i32) error{ InvalidArgument, OutOfMemory }!?[]Document.CharStyle {
    if (runs == null or n_runs <= 0) return null;
    const n_chars = std.unicode.utf8CountCodepoints(text) catch return error.InvalidArgument;
    const st = try allocator.alloc(Document.CharStyle, n_chars);
    errdefer allocator.free(st);
    @memset(st, .{});
    for (runs.?[0..@intCast(n_runs)]) |run| {
        if (run.start < 0 or run.len < 0 or @as(usize, @intCast(run.start)) + @as(usize, @intCast(run.len)) > n_chars) return error.InvalidArgument;
        @memset(st[@intCast(run.start)..][0..@intCast(run.len)], try run.change());
    }
    return st;
}

/// Before `tpz_replace_text` with `text` and `runs`: *run the first run set in an
/// installed font that it would add to the document whole, as MuPDF can't reduce it to the
/// letters used, -1 if none, and *bytes about how much that adds
pub export fn tpz_retype_whole_font(
    doc: *Document,
    text: ?[*:0]const u8,
    runs: ?[*]const StyleRun,
    n_runs: i32,
    run: *i32,
    bytes: *i64,
) Status {
    run.* = -1;
    bytes.* = 0;
    const t = std.mem.span(text orelse return .invalid_argument);
    const styles = charStyles(t, runs, n_runs) catch |e| return failed(e, .invalid_argument);
    defer if (styles) |st| allocator.free(st);
    const whole = (doc.retypeWholeFont(.{ .text = t, .origin = .{ .x = 0, .y = 0 }, .styles = styles }) catch |e| return failed(e, .invalid_argument)) orelse return .ok;
    for (runs.?[0..@intCast(n_runs)], 0..) |r, i| {
        const name = r.family_name orelse continue;
        if (r.document_font > 0 or std.mem.span(name).ptr != whole.family.ptr) continue;
        run.* = @intCast(i);
        bytes.* = @intCast(whole.bytes);
        return .ok;
    }
    return .ok;
}

/// The installed font families, by name: *out one block for tpz_free, n_out how many
pub const FontFamily = extern struct {
    name: [*:0]const u8,
    /// Its regular face's file, to show text in
    path: [*:0]const u8,
};

pub export fn tpz_font_families(out: *?[*]FontFamily, n_out: *i32) Status {
    out.* = null;
    n_out.* = 0;
    const families = core.installed_fonts.families(io());
    if (families.len == 0) return .ok;
    var names_len: usize = 0;
    for (families) |f| names_len += f.name.len + 1 + f.face(false, false).face.path.len + 1;
    var block = Block(FontFamily).alloc(families.len, names_len) orelse return .out_of_memory;
    for (families, block.items) |f, *o| o.* = .{
        .name = block.string(f.name),
        .path = block.string(f.face(false, false).face.path),
    };
    out.* = block.items.ptr;
    n_out.* = @intCast(families.len);
    return .ok;
}

/// A font the document's pages draw text in, as `tpz_document_families` lists them
pub const DocumentFont = extern struct {
    /// Its PDF font object's number, for `StyleRun.document_font`
    id: i32,
    /// Its PostScript name, without a subset's prefix
    name: [*:0]const u8,
    /// Its family, as people know it: "Times" for Times-Roman and its clones, say
    family_name: [*:0]const u8,
    /// TPZ_FONT_*, its closest
    family: i32,
    bold: bool,
    italic: bool,
    /// Whether `tpz_document_font_file` may have its program: it embeds one
    has_file: bool,
};

/// A family of the document's fonts, as `tpz_document_families` lists them
pub const DocumentFamily = extern struct {
    /// As people know it
    name: [*:0]const u8,
    /// TPZ_FONT_*, its closest
    family: i32,
    /// Its fonts, a regular face first if it has one, which text set in the family takes
    faces: [*]const DocumentFont,
    n_faces: i32,
};

pub export fn tpz_document_families(doc: *Document, out: *?[*]DocumentFamily, n_out: *i32) Status {
    out.* = null;
    n_out.* = 0;
    const families = doc.documentFamilies(allocator, false) catch |e| return failed(e, .invalid_argument);
    defer families.deinit(allocator);
    if (families.list.len == 0) return .ok;
    var names_len: usize = 0;
    for (families.fonts) |f| names_len += f.name.len + 1 + f.family_name.len + 1;
    var block = Block(DocumentFamily).alloc(families.list.len, families.fonts.len * @sizeOf(DocumentFont) + names_len) orelse return .out_of_memory;
    const faces = block.take(DocumentFont, families.fonts.len);
    for (families.fonts, faces) |f, *o| o.* = .{
        .id = f.id,
        .name = block.string(f.name),
        .family_name = block.string(f.family_name),
        .family = @backingInt(f.family),
        .bold = f.bold,
        .italic = f.italic,
        .has_file = f.has_file,
    };
    var at: usize = 0;
    for (families.list, block.items) |f, *o| {
        o.* = .{ .name = faces[at].family_name, .family = @backingInt(f.family), .faces = faces[at..].ptr, .n_faces = @intCast(f.faces.len) };
        at += f.faces.len;
    }
    out.* = block.items.ptr;
    n_out.* = @intCast(families.list.len);
    return .ok;
}

/// The program of the document's font `id`, TrueType or OpenType, as
/// `Document.documentFontFile` gives it: *out for tpz_free, NULL if it embeds none
pub export fn tpz_document_font_file(doc: *Document, id: i32, out: *?[*]u8, len: *usize) Status {
    out.* = null;
    len.* = 0;
    const bytes = doc.documentFontFile(allocator, id) orelse return .ok;
    setBytesOut(bytes, out, len);
    return .ok;
}

pub export fn tpz_table_at(doc: *Document, page: i32, x: f32, y: f32, csv: bool, out: *?[*:0]u8) Status {
    out.* = null;
    const i = pageIndex(doc, page) orelse return .out_of_range;
    const tables = doc.tablesOn(allocator, i) catch return .out_of_memory;
    defer Document.Table.freeAll(allocator, tables);
    for (tables) |t| {
        if (t.tight or !t.contains(x, y)) continue;
        const formatted = (if (csv) t.csv(allocator) else t.tsv(allocator)) catch return .out_of_memory;
        defer allocator.free(formatted);
        out.* = dupeCString(formatted) orelse return .out_of_memory;
        return .ok;
    }
    return .ok;
}

pub export fn tpz_image_at(doc: *Document, page: i32, x: f32, y: f32) bool {
    const i = pageIndex(doc, page) orelse return false;
    return doc.imageAt(i, x, y);
}

pub export fn tpz_extract_image(doc: *Document, page: i32, x: f32, y: f32, out: *?[*]u8, len: *usize, is_jpeg: *bool) Status {
    out.* = null;
    len.* = 0;
    is_jpeg.* = false;
    const i = pageIndex(doc, page) orelse return .out_of_range;
    const img = doc.extractImage(allocator, i, x, y) catch |e| switch (e) {
        error.NoImage => return .ok,
        error.OutOfMemory => return .out_of_memory,
    };
    is_jpeg.* = img.format == .jpeg;
    setBytesOut(img.bytes, out, len);
    return .ok;
}

pub export fn tpz_render_area_png(doc: *Document, page: i32, x0: f32, y0: f32, x1: f32, y1: f32, scale: f32, out: *?[*]u8, len: *usize) Status {
    out.* = null;
    len.* = 0;
    const i = pageIndex(doc, page) orelse return .out_of_range;
    if (!(scale > 0)) return .invalid_argument;
    const area: Document.SelectionRect = .{ .x0 = @min(x0, x1), .y0 = @min(y0, y1), .x1 = @max(x0, x1), .y1 = @max(y0, y1) };
    if (!(area.x1 > area.x0 and area.y1 > area.y0)) return .invalid_argument;
    const png = doc.renderAreaPng(i, area, scale) catch |e| return failed(e, .render_failed);
    setBytesOut(png, out, len);
    return .ok;
}

pub const PageNumbering = extern struct {
    first_page: i32,
    style: i32,
    prefix: [*:0]const u8,
    start: i32,
};

fn numberStyleFromInt(style: i32) ?Document.NumberStyle {
    return switch (style) {
        0 => .decimal,
        1 => .roman_upper,
        2 => .roman_lower,
        3 => .letters_upper,
        4 => .letters_lower,
        5 => .none,
        else => null,
    };
}

fn numberStyleToInt(style: Document.NumberStyle) i32 {
    return switch (style) {
        .decimal => 0,
        .roman_upper => 1,
        .roman_lower => 2,
        .letters_upper => 3,
        .letters_lower => 4,
        .none => 5,
    };
}

pub export fn tpz_page_numbering(doc: *Document, page: i32, out: *?*PageNumbering) Status {
    out.* = null;
    const i = pageIndex(doc, page) orelse return .out_of_range;
    const n = doc.pageNumbering(allocator, i) orelse return .ok;
    defer n.deinit(allocator);
    var block = Block(PageNumbering).alloc(1, n.prefix.len + 1) orelse return .out_of_memory;
    block.items[0] = .{
        .first_page = @intCast(n.first_page),
        .style = numberStyleToInt(n.style),
        .prefix = block.string(n.prefix),
        .start = @intCast(n.start),
    };
    out.* = &block.items[0];
    return .ok;
}

pub export fn tpz_set_page_numbering(doc: *Document, page: i32, style: i32, prefix: ?[*:0]const u8, start: i32) Status {
    const i = pageIndex(doc, page) orelse return .out_of_range;
    const s = numberStyleFromInt(style) orelse return .invalid_argument;
    if (start < 1) return .invalid_argument;
    const p: [:0]const u8 = if (prefix) |t| std.mem.span(t) else "";
    doc.setPageNumbering(i, s, p, @intCast(start)) catch |e| return editFailed(e);
    return .ok;
}

pub export fn tpz_remove_page_numbering(doc: *Document, page: i32) Status {
    const i = pageIndex(doc, page) orelse return .out_of_range;
    doc.removePageNumbering(i) catch |e| return editFailed(e);
    return .ok;
}

pub export fn tpz_insert_blank_page(doc: *Document, at: i32, width: f32, height: f32) Status {
    if (at < 0 or at > doc.pageCount()) return .out_of_range;
    if (!(width > 0 and height > 0)) return .invalid_argument;
    doc.insertBlankPage(@intCast(at), .{ .width = width, .height = height }) catch |e| return editFailed(e);
    return .ok;
}

pub const FontInfo = extern struct {
    name: [*:0]const u8,
    type: [*:0]const u8,
    embedded: bool,
    subset: bool,
};

pub export fn tpz_fonts(doc: *Document, out: *?[*]FontInfo, count: *i32) Status {
    out.* = null;
    count.* = 0;
    if (!doc.isPdf()) return .ok;
    const list = doc.fonts(allocator) catch |e| return failed(e, .read_failed);
    defer allocator.free(list);
    if (list.len == 0) return .ok;
    var strings: usize = 0;
    for (list) |f| strings += std.mem.sliceTo(&f.name, 0).len + 1 + std.mem.sliceTo(&f.type, 0).len + 1;
    var block = Block(FontInfo).alloc(list.len, strings) orelse return .out_of_memory;
    for (list, block.items) |f, *dst| dst.* = .{
        .name = block.string(std.mem.sliceTo(&f.name, 0)),
        .type = block.string(std.mem.sliceTo(&f.type, 0)),
        .embedded = f.embedded != 0,
        .subset = f.subset != 0,
    };
    out.* = block.items.ptr;
    count.* = @intCast(list.len);
    return .ok;
}

pub const Attachment = extern struct {
    size: i64,
    name: [*:0]const u8,
    description: [*:0]const u8,
    page: i32,
    index_or_obj_num: i32,
};

pub export fn tpz_attachments(doc: *Document, out: *?[*]Attachment, count: *i32) Status {
    out.* = null;
    count.* = 0;
    if (!doc.isPdf()) return .ok;
    const list = doc.attachments(allocator) catch |e| return failed(e, .read_failed);
    defer Document.freeAttachments(allocator, list);
    if (list.len == 0) return .ok;
    var strings: usize = 0;
    for (list) |a| strings += a.name.len + 1 + 1;
    var block = Block(Attachment).alloc(list.len, strings) orelse return .out_of_memory;
    for (list, block.items) |a, *dst| {
        const page: i32, const idx_or_obj: i32 = switch (a.place) {
            .document => |idx| .{ -1, @intCast(idx) },
            .annot => |ref| .{ @intCast(ref.page_index), ref.obj_num },
        };
        dst.* = .{
            .size = if (a.size) |sz| @intCast(sz) else -1,
            .name = block.string(a.name),
            .description = block.string(""),
            .page = page,
            .index_or_obj_num = idx_or_obj,
        };
    }
    out.* = block.items.ptr;
    count.* = @intCast(list.len);
    return .ok;
}

fn attachmentPlace(doc: *const Document, page: i32, index_or_obj_num: i32) ?Document.Attachment.Place {
    if (page == -1) {
        if (index_or_obj_num < 0) return null;
        return .{ .document = @intCast(index_or_obj_num) };
    }
    const p = pageIndex(doc, page) orelse return null;
    if (index_or_obj_num <= 0) return null;
    return .{ .annot = .{ .page_index = p, .obj_num = index_or_obj_num } };
}

pub export fn tpz_attachment_data(doc: *Document, page: i32, index_or_obj_num: i32, out: *?[*]u8, len: *usize) Status {
    out.* = null;
    len.* = 0;
    const place = attachmentPlace(doc, page, index_or_obj_num) orelse return .invalid_argument;
    const data = doc.attachmentData(allocator, place) catch |e| return failed(e, .read_failed);
    setBytesOut(data, out, len);
    return .ok;
}

pub export fn tpz_add_attachment(doc: *Document, name: ?[*:0]const u8, data: ?[*]const u8, len: usize) Status {
    const n = std.mem.span(name orelse return .invalid_argument);
    if (n.len == 0) return .invalid_argument;
    const slice: []const u8 = if (len == 0) &.{} else (data orelse return .invalid_argument)[0..len];
    doc.addAttachment(n, null, slice) catch |e| return editFailed(e);
    return .ok;
}

pub export fn tpz_add_attachment_icon(doc: *Document, page: i32, x: f32, y: f32, name: ?[*:0]const u8, data: ?[*]const u8, len: usize, id: *i32) Status {
    id.* = 0;
    const i = pageIndex(doc, page) orelse return .out_of_range;
    const n = std.mem.span(name orelse return .invalid_argument);
    if (n.len == 0) return .invalid_argument;
    const slice: []const u8 = if (len == 0) &.{} else (data orelse return .invalid_argument)[0..len];
    id.* = doc.addAttachmentIcon(i, x, y, n, null, slice) catch |e| return editFailed(e);
    return .ok;
}

pub export fn tpz_remove_attachment(doc: *Document, page: i32, index_or_obj_num: i32) Status {
    const place = attachmentPlace(doc, page, index_or_obj_num) orelse return .invalid_argument;
    doc.removeAttachment(place) catch |e| return editFailed(e);
    return .ok;
}

pub const Signature = extern struct {
    date: i64,
    /// When its timestamp says it was made; 0 if none
    timestamp_time: i64,
    /// When its certificate was revoked; 0 if not known to be
    revoked_at: i64,
    signer: [*:0]const u8,
    /// Who issued the signer's certificate
    issuer: [*:0]const u8,
    reason: [*:0]const u8,
    location: [*:0]const u8,
    timestamp_server: [*:0]const u8,
    page: i32,
    obj_num: i32,
    verdict: SignatureVerdict,
    severity: SignatureSeverity,
    timestamp: SignatureTimestamp,
    revocation: SignatureRevocation,
    changed: SignatureChange,
    removable: bool,
};

// As web/core.js reads it
comptime {
    if (@sizeOf(usize) == 4) {
        std.debug.assert(@offsetOf(Signature, "signer") == 24);
        std.debug.assert(@offsetOf(Signature, "page") == 44);
        std.debug.assert(@offsetOf(Signature, "removable") == 72);
        std.debug.assert(@sizeOf(Signature) == 80);
    }
}

/// As `Document.Signature.Verdict`, in TPZ_SIG_* order
pub const SignatureVerdict = enum(i32) { unchecked, broken, revoked, trusted, untrusted, self_signed, expired, not_yet_valid, invalid };
/// As `Document.Signature.Severity`, in TPZ_SIG_SEVERITY_* order
pub const SignatureSeverity = enum(i32) { none, good, warning, bad };
/// In TPZ_SIG_TIMESTAMP_* order
pub const SignatureTimestamp = enum(i32) { none, holds, untrusted };
/// As `Document.Signature.RevocationNote`, else none, in TPZ_SIG_REVOCATION_* order
pub const SignatureRevocation = enum(i32) { none, revoked_after, stored, good, unknown, unchecked };
/// As `Document.Signature.changeNote`, in TPZ_SIG_CHANGE_* order
pub const SignatureChange = enum(i32) { none, unchanged, changed };

/// The value of `E` named as `v`
fn sameTag(comptime E: type, v: anytype) E {
    return switch (v) {
        inline else => |t| @field(E, @tagName(t)),
    };
}

/// Each signature checked offline, which reads all the file it covers
pub export fn tpz_signatures(doc: *Document, out: *?[*]Signature, count: *i32) Status {
    out.* = null;
    count.* = 0;
    if (!doc.isPdf()) return .ok;
    const list = doc.signatures(allocator) catch |e| return failed(e, .read_failed);
    defer Document.freeSignatures(allocator, list);
    return signatureBlock(list, out, count);
}

/// As `tpz_signatures`, none checked, so quick
pub export fn tpz_list_signatures(doc: *Document, out: *?[*]Signature, count: *i32) Status {
    out.* = null;
    count.* = 0;
    if (!doc.isPdf()) return .ok;
    const list = doc.listSignatures(allocator) catch |e| return failed(e, .read_failed);
    defer Document.freeSignatures(allocator, list);
    return signatureBlock(list, out, count);
}

/// The signatures of the file at `path`, opened apart from any document, each checked
/// offline: safe on any thread, beside the document's own
pub export fn tpz_check_signatures(path: ?[*:0]const u8, password: ?[*:0]const u8, out: *?[*]Signature, count: *i32) Status {
    out.* = null;
    count.* = 0;
    const p = std.mem.span(path orelse return .invalid_argument);
    const pw: ?[:0]const u8 = if (password) |w| std.mem.span(w) else null;
    const list = Document.offlineCheckedSignaturesOf(allocator, io(), p, pw) catch |e| return failed(e, .read_failed);
    defer Document.freeSignatures(allocator, list);
    return signatureBlock(list, out, count);
}

fn signatureBlock(list: []const Document.Signature, out: *?[*]Signature, count: *i32) Status {
    if (list.len == 0) return .ok;
    var strings: usize = 0;
    for (list) |s| {
        for (signatureStrings(s)) |t| strings += t.len + 1;
    }
    var block = Block(Signature).alloc(list.len, strings) orelse return .out_of_memory;
    for (list, block.items) |s, *dst| {
        const strs = signatureStrings(s);
        const ch = s.check;
        const stamp = if (ch) |c| c.timestamp else null;
        dst.* = .{
            .date = s.date orelse 0,
            .timestamp_time = if (stamp) |t| t.time else 0,
            .revoked_at = if (ch) |c| c.revocation.revoked_at orelse 0 else 0,
            .signer = block.string(strs[0]),
            .issuer = block.string(strs[1]),
            .reason = block.string(strs[2]),
            .location = block.string(strs[3]),
            .timestamp_server = block.string(strs[4]),
            .page = if (s.page) |p| @intCast(p) else -1,
            .obj_num = s.widget orelse 0,
            .verdict = sameTag(SignatureVerdict, s.verdict()),
            .severity = sameTag(SignatureSeverity, s.severity()),
            .timestamp = if (stamp) |t| (if (t.holds) .holds else .untrusted) else .none,
            .revocation = if (s.revocationNote()) |n| sameTag(SignatureRevocation, n) else .none,
            .changed = if (s.changeNote()) |c| (if (c) .changed else .unchanged) else .none,
            .removable = s.removable,
        };
    }
    out.* = block.items.ptr;
    count.* = @intCast(list.len);
    return .ok;
}

/// Signer, issuer, reason, location and timestamp server, each empty if none
fn signatureStrings(s: Document.Signature) [5][]const u8 {
    const ch = s.check;
    return .{
        s.signerName() orelse "",
        if (ch) |c| if (c.signer) |i| i.issuer else "" else "",
        s.reason orelse "",
        s.location orelse "",
        if (ch) |c| if (c.timestamp) |t| t.server else "" else "",
    };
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
    const buf = errBuf(err, err_len);
    if (comptime !signing.available) {
        setErr(buf, "Signing is not available in this build");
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
        setErr(buf, msg);
        return .edit_failed;
    };
    defer cert.deinit();
    const signer = cert.signer(.{}) catch |e| {
        if (e == error.OutOfMemory) return .out_of_memory;
        setErr(buf, "Could not prepare signer");
        return .edit_failed;
    };
    defer signing.releaseSigner(signer);
    const pw = optSpan(password);
    const opts: Document.SignOptions = .{
        .reason = if (reason) |r| (if (r[0] != 0) std.mem.span(r) else null) else null,
        .location = if (location) |l| (if (l[0] != 0) std.mem.span(l) else null) else null,
    };
    _ = Document.signFile(allocator, io(), s, d, pw, cert, signer, opts) catch |e| {
        const msg: []const u8 = switch (e) {
            error.NeedsPassword => {
                setErr(buf, "Document requires a password");
                return .needs_password;
            },
            error.OutOfMemory => return .out_of_memory,
            error.WouldBreakSignatures => "Saving would break existing signatures",
            else => "Could not sign the PDF",
        };
        setErr(buf, msg);
        return .save_failed;
    };
    return .ok;
}

fn removeSigErr(e: Document.RemoveSignatureError, buf: []u8) Status {
    const msg: []const u8 = switch (e) {
        error.NotRemovable => "The latest signature cannot be removed",
        error.NoVersionBefore => "Could not locate the version before the signature",
        error.NeedsPassword => {
            setErr(buf, "Document requires a password");
            return .needs_password;
        },
        error.OutOfMemory => return .out_of_memory,
        error.NotPdf => return .not_pdf,
        else => "Could not remove signature",
    };
    setErr(buf, msg);
    return .save_failed;
}

pub export fn tpz_remove_latest_signature(src: ?*const Source, dst: ?*Dest, err: ?[*]u8, err_len: usize) Status {
    const buf = errBuf(err, err_len);
    const s = Source.files(src) orelse return .invalid_argument;
    const d = dst orelse return .invalid_argument;
    var bytes: []u8 = &.{};
    Document.removeLatestSignature(allocator, io(), s, d.begin(&bytes)) catch |e| return removeSigErr(e, buf);
    d.finish(bytes);
    return .ok;
}

pub export fn tpz_ocr_languages(out: *?[*][*:0]const u8, count: *i32) Status {
    out.* = null;
    count.* = 0;
    if (!tpz_ocr_available()) return .ok;
    const dir = ocr.dataDir(io()) orelse return .ok;
    const langs = ocr.languages(allocator, io(), dir) catch return .out_of_memory;
    defer {
        for (langs) |l| allocator.free(l);
        allocator.free(langs);
    }
    if (langs.len == 0) return .ok;
    var strings: usize = 0;
    for (langs) |l| strings += l.len + 1;
    var block = Block([*:0]const u8).alloc(langs.len, strings) orelse return .out_of_memory;
    for (langs, block.items) |l, *dst| dst.* = block.string(l);
    out.* = block.items.ptr;
    count.* = @intCast(langs.len);
    return .ok;
}

pub export fn tpz_has_recognized_text(doc: *Document) bool {
    return doc.hasAnyTextLayer() catch false;
}

fn allOrGivenPages(doc: *Document, pages: ?[*]const i32, count: i32) StatusError![]usize {
    if (pages == null and count == 0) {
        const list = try allocator.alloc(usize, doc.pageCount());
        for (list, 0..) |*p, idx| p.* = idx;
        return list;
    }
    return pageList(doc, pages, count);
}

/// Mirrors `tpz_task`: how far a long call has got, and a flag to stop it, both safe from
/// any thread
pub const Task = struct {
    stop: std.atomic.Value(bool) = .init(false),
    done: std.atomic.Value(usize) = .init(0),
    total: std.atomic.Value(usize) = .init(0),
};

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
    if (!tpz_ocr_available()) return .edit_failed;
    const data_dir = ocr.dataDir(io()) orelse return .edit_failed;
    const list = allOrGivenPages(doc, pages, count) catch |e| return status(e);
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
        return if (e == error.Canceled) .ok else editFailed(e);
    };
    const layers = Document.recognizedLayers(allocator, list, read, null) catch return .out_of_memory;
    defer allocator.free(layers);
    if (layers.len > 0) {
        doc.addTextLayers(layers) catch |e| return editFailed(e);
    }
    recognized.* = @intCast(layers.len);
    return .ok;
}

pub export fn tpz_remove_recognized_text(doc: *Document, pages: ?[*]const i32, count: i32, removed: *i32) Status {
    removed.* = 0;
    if (!doc.isPdf()) return .not_pdf;
    const list = allOrGivenPages(doc, pages, count) catch |e| return status(e);
    defer allocator.free(list);
    if (list.len == 0) return .ok;
    const n = doc.removeTextLayers(list) catch |e| return editFailed(e);
    removed.* = @intCast(n);
    return .ok;
}

pub export fn tpz_needs_repair(doc: *Document) bool {
    return doc.needsRepairOpen();
}

pub export fn tpz_is_unrestricted(src: ?*const Source, out: *bool) Status {
    out.* = false;
    const s = Source.files(src) orelse return .invalid_argument;
    const ctx = Document.Files.newContext(io()) orelse return .out_of_memory;
    defer ctx.deinit();
    out.* = Document.Files.isUnrestricted(ctx, s) catch return .open_failed;
    return .ok;
}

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

comptime {
    if (@sizeOf(usize) == 4) {
        std.debug.assert(@offsetOf(RewriteExOptions, "bates_start") == 24);
        std.debug.assert(@offsetOf(RewriteExOptions, "mark_text") == 32);
        std.debug.assert(@offsetOf(RewriteExOptions, "has_custom_compress") == 144);
        std.debug.assert(@offsetOf(RewriteExOptions, "poster_marks") == 158);
        std.debug.assert(@sizeOf(RewriteExOptions) == 160);
    }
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

pub export fn tpz_rewrite_ex(src: ?*const Source, dst: ?*Dest, options: ?*const RewriteExOptions, err: ?[*]u8, err_len: usize) Status {
    const buf = errBuf(err, err_len);
    const s = Source.files(src) orelse return .invalid_argument;
    const d = dst orelse return .invalid_argument;
    const opts = rewriteExOptions(if (options) |o| o.* else .{}) orelse return .invalid_argument;
    const ctx = Document.Files.newContext(io()) orelse return .out_of_memory;
    defer ctx.deinit();
    var bytes: []u8 = &.{};
    Document.Files.rewrite(io(), ctx, s, d.begin(&bytes), opts) catch |e| return rewriteFailed(ctx, e, buf);
    d.finish(bytes);
    return .ok;
}

pub export fn tpz_merge(sources: ?[*]const Source, count: i32, dst: ?*Dest, err: ?[*]u8, err_len: usize) Status {
    const buf = errBuf(err, err_len);
    if (count <= 0) return .invalid_argument;
    const n: usize = @intCast(count);
    const given = (sources orelse return .invalid_argument)[0..n];
    const d = dst orelse return .invalid_argument;
    const list = allocator.alloc(Document.Files.Source, n) catch return .out_of_memory;
    defer allocator.free(list);
    for (given, list) |*src, *s| s.* = Source.files(src) orelse return .invalid_argument;
    const ctx = Document.Files.newContext(io()) orelse return .out_of_memory;
    defer ctx.deinit();
    var bytes: []u8 = &.{};
    Document.Files.merge(io(), ctx, list, d.begin(&bytes)) catch return caughtFailed(ctx, buf, .save_failed);
    d.finish(bytes);
    return .ok;
}

/// A PDF opened once to split into parts. Mirrors the opaque `tpz_split`.
pub const Split = struct {
    ctx: *mupdf.Ctx,
    splitter: Document.Files.Splitter,
};

pub export fn tpz_split_open(src: ?*const Source, out: *?*Split, err: ?[*]u8, err_len: usize) Status {
    out.* = null;
    const buf = errBuf(err, err_len);
    const from = Source.files(src) orelse return .invalid_argument;
    const s = allocator.create(Split) catch return .out_of_memory;
    const ctx = Document.Files.newContext(io()) orelse {
        allocator.destroy(s);
        return .out_of_memory;
    };
    const splitter = Document.Files.Splitter.open(ctx, from) catch {
        const st = caughtFailed(ctx, buf, .open_failed);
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
    const buf = errBuf(err, err_len);
    const s = split orelse return .invalid_argument;
    const d = dst orelse return .invalid_argument;
    const idx = pageIndices(pages, count) catch |e| return status(e);
    defer allocator.free(idx);
    var bytes: []u8 = &.{};
    s.splitter.write(allocator, io(), idx, d.begin(&bytes)) catch |e| return splitFailed(s, e, buf);
    d.finish(bytes);
    return .ok;
}

fn splitFailed(s: *const Split, e: anyerror, buf: []u8) Status {
    return switch (e) {
        error.InvalidPage => .out_of_range,
        error.OutOfMemory => .out_of_memory,
        else => caughtFailed(s.ctx, buf, .save_failed),
    };
}

pub export fn tpz_split_close(split: ?*Split) void {
    const s = split orelse return;
    s.splitter.deinit();
    s.ctx.deinit();
    allocator.destroy(s);
}

pub export fn tpz_file_page_count(src: ?*const Source, count: *i32, err: ?[*]u8, err_len: usize) Status {
    count.* = 0;
    const buf = errBuf(err, err_len);
    const s = Source.files(src) orelse return .invalid_argument;
    const ctx = Document.Files.newContext(io()) orelse return .out_of_memory;
    defer ctx.deinit();
    const n = Document.Files.pageCount(ctx, s) catch return caughtFailed(ctx, buf, .open_failed);
    count.* = @intCast(n);
    return .ok;
}

fn exportFormat(format: i32) ?Document.Files.Format {
    return switch (format) {
        0 => .pdf,
        1 => .png,
        2 => .svg,
        3 => .cbz,
        4 => .text,
        5 => .html,
        6 => .docx,
        7 => .odt,
        else => null,
    };
}

/// `name` is the stem of the images' names when several pages of a per-page format go in a
/// zip; null takes `dst`'s path's, or "page"
pub export fn tpz_export(doc: *Document, format: i32, pages: ?[*]const i32, count: i32, dpi: i32, name: ?[*:0]const u8, dst: ?*Dest) Status {
    const fmt = exportFormat(format) orelse return .invalid_argument;
    const d = dst orelse return .invalid_argument;
    const list = allOrGivenPages(doc, pages, count) catch |e| return status(e);
    defer allocator.free(list);
    if (list.len == 0) return .invalid_argument;
    var bytes: []u8 = &.{};
    const to = d.begin(&bytes);
    const stem = if (name) |n| std.mem.span(n) else switch (to) {
        .path => |p| std.Io.Dir.path.stem(p),
        .bytes => "page",
    };
    doc.exportTo(list, to, .{ .format = fmt, .dpi = exportDpi(dpi) }, stem) catch |e| return failed(e, .save_failed);
    d.finish(bytes);
    return .ok;
}

fn exportDpi(dpi: i32) u16 {
    return if (dpi > 0) @intCast(std.math.clamp(dpi, 36, 1200)) else 150;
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
    setErr(buf, msg);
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
    var strings: usize = 0;
    for (0..n) |i| {
        labels[i] = comparison.label(allocator, .{}, i) catch return .out_of_memory;
        made += 1;
        strings += labels[i].len + 1;
    }
    var block = Block(CompareResult).alloc(1, n * @sizeOf(CompareChange) + strings) orelse return .out_of_memory;
    const change_slice: []CompareChange = if (n > 0) block.take(CompareChange, n) else &.{};
    for (0..n) |i| {
        const old_spot = comparison.spot(.old, i);
        const new_spot = comparison.spot(.new, i);
        change_slice[i] = .{
            .kind = switch (comparison.kind(i)) {
                .insert => 0,
                .delete => 1,
                .replace => 2,
            },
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

/// A copy of one version that a comparison keeps to write its report from: its path, or its
/// bytes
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

/// Two PDFs compared, kept to write a report of without comparing them again. Mirrors the
/// opaque `tpz_comparison`.
pub const Comparison = struct {
    analysis: Document.Files.Comparison,
    sides: [2]Held,

    fn sources(self: *const Comparison) [2]Document.Files.Source {
        return .{ self.sides[0].source(), self.sides[1].source() };
    }
};

pub export fn tpz_compare_analyze(old: ?*const Source, new: ?*const Source, out: *?*Comparison, err: ?[*]u8, err_len: usize) Status {
    out.* = null;
    const buf = errBuf(err, err_len);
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
    const ctx = Document.Files.newContext(io()) orelse {
        for (self.sides) |s| s.deinit();
        allocator.destroy(self);
        return .out_of_memory;
    };
    defer ctx.deinit();
    const sides = self.sources();
    self.analysis = Document.Files.analyze(allocator, io(), ctx, sides[0], sides[1], null) catch |e| {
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

/// No report of identical texts
fn identicalErr(buf: []u8) Status {
    setErr(buf, "The documents have identical text");
    return .invalid_argument;
}

/// Titled with `old_name` and `new_name`, or by default the files' names, else "old.pdf"
/// and "new.pdf"
pub export fn tpz_comparison_write_report(
    cmp: ?*const Comparison,
    old_name: ?[*:0]const u8,
    new_name: ?[*:0]const u8,
    dst: ?*Dest,
    err: ?[*]u8,
    err_len: usize,
) Status {
    const buf = errBuf(err, err_len);
    const c = cmp orelse return .invalid_argument;
    const d = dst orelse return .invalid_argument;
    if (c.analysis.summary().identical()) return identicalErr(buf);
    const sides = c.sources();
    const names: [2][]const u8 = .{
        if (old_name) |n| std.mem.span(n) else sides[0].name() orelse "old.pdf",
        if (new_name) |n| std.mem.span(n) else sides[1].name() orelse "new.pdf",
    };
    const ctx = Document.Files.newContext(io()) orelse return .out_of_memory;
    defer ctx.deinit();
    var bytes: []u8 = &.{};
    c.analysis.writeReport(io(), ctx, sides, names, d.begin(&bytes), .{}, null) catch |e| return compareErr(e, ctx, buf);
    d.finish(bytes);
    return .ok;
}

pub export fn tpz_comparison_free(cmp: ?*Comparison) void {
    const c = cmp orelse return;
    c.analysis.deinit();
    for (c.sides) |s| s.deinit();
    allocator.destroy(c);
}

/// The file at `path` as a source
fn fileSource(path: [*:0]const u8, password: ?[*:0]const u8) Source {
    return .{ .path = path, .password = password };
}

/// `bytes` as a source
fn bytesSource(bytes: []const u8) Source {
    return .{ .data = bytes.ptr, .len = bytes.len };
}

test "C API exports several pages of PNG and SVG as a zip of an image per page" {
    const tests = @import("core").testing;
    const tio = std.testing.io;
    const alloc = std.testing.allocator;
    const src_path = tests.tmpPath("trapezist_capi_zip_src.pdf");
    const zip_path = tests.tmpPath("trapezist_capi_zip.zip");
    const one_path = tests.tmpPath("trapezist_capi_zip_one.png");
    try tests.writeBlankPdf(tio, src_path, 12);
    defer std.Io.Dir.deleteFileAbsolute(tio, src_path) catch {};
    defer std.Io.Dir.deleteFileAbsolute(tio, zip_path) catch {};
    defer std.Io.Dir.deleteFileAbsolute(tio, one_path) catch {};

    var doc: ?*Document = null;
    try std.testing.expectEqual(Status.ok, tpz_open(src_path.ptr, null, &doc, null, 0));
    defer tpz_close(doc);
    const d = doc.?;

    const pages = [_]i32{ 0, 10 };
    const formats = [_]struct { i32, []const u8, []const u8 }{
        .{ 1, "png", "\x89PNG\r\n\x1a\n" },
        .{ 2, "svg", "<svg" },
    };
    for (formats) |f| {
        const format, const ext, const magic = f;
        var to_zip: Dest = .{ .path = zip_path.ptr };
        try std.testing.expectEqual(Status.ok, tpz_export(d, format, &pages, pages.len, 72, "doc", &to_zip));
        const entries = try tests.readZip(alloc, zip_path);
        defer tests.freeZip(alloc, entries);
        try std.testing.expectEqual(@as(usize, 2), entries.len);
        for (entries, [_][]const u8{ "01", "11" }) |e, number| {
            var name_buf: [32]u8 = undefined;
            try std.testing.expectEqualStrings(try std.fmt.bufPrint(&name_buf, "doc-{s}.{s}", .{ number, ext }), e[0]);
            try std.testing.expect(std.mem.find(u8, e[1], magic) != null);
        }

        // The same archive in memory
        var mem: Dest = .{};
        try std.testing.expectEqual(Status.ok, tpz_export(d, format, &pages, pages.len, 72, "doc", &mem));
        defer tpz_free(mem.data);
        const file = try std.Io.Dir.cwd().readFileAlloc(tio, zip_path, alloc, .limited(16 << 20));
        defer alloc.free(file);
        try std.testing.expectEqualSlices(u8, file, mem.data.?[0..mem.len]);
    }

    // One page is its image alone
    const p0 = [_]i32{3};
    var to_one: Dest = .{ .path = one_path.ptr };
    try std.testing.expectEqual(Status.ok, tpz_export(d, 1, &p0, 1, 72, null, &to_one));
    const png = try std.Io.Dir.cwd().readFileAlloc(tio, one_path, alloc, .limited(16 << 20));
    defer alloc.free(png);
    try std.testing.expectEqualSlices(u8, "\x89PNG\r\n\x1a\n", png[0..8]);
}

test "C API opens, measures, renders and saves a PDF" {
    const tests = @import("core").testing;
    const src_path = tests.tmpPath("trapezist_capi_test_src.pdf");
    const dst_path = tests.tmpPath("trapezist_capi_test_dst.pdf");
    try tests.writeBlankPdf(std.testing.io, src_path, 2);
    defer std.Io.Dir.deleteFileAbsolute(std.testing.io, src_path) catch {};
    defer std.Io.Dir.deleteFileAbsolute(std.testing.io, dst_path) catch {};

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
    try std.testing.expectEqual(@as(usize, 0), d.display_lists.entries.items.len);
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

test "C API opens from memory and saves to memory, appending the changes" {
    const tests = @import("core").testing;
    const path = tests.tmpPath("trapezist_capi_memory.pdf");
    try tests.writeBlankPdf(std.testing.io, path, 2);
    defer std.Io.Dir.deleteFileAbsolute(std.testing.io, path) catch {};
    const file = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, std.testing.allocator, .unlimited);
    defer std.testing.allocator.free(file);

    // The document takes a malloc copy, as the web passes it
    const data: [*]u8 = @ptrCast(std.c.malloc(file.len) orelse return error.OutOfMemory);
    @memcpy(data[0..file.len], file);
    var doc: ?*Document = null;
    var err_buf: [256]u8 = undefined;
    try std.testing.expectEqual(Status.ok, tpz_open_memory(data, file.len, "doc.pdf", null, &doc, &err_buf, err_buf.len));
    defer tpz_close(doc);
    const d = doc.?;
    try std.testing.expectEqual(@as(i32, 2), tpz_page_count(d));

    var id: i32 = 0;
    const yellow = [3]f32{ 1, 1, 0 };
    try std.testing.expectEqual(Status.ok, tpz_add_note(d, 1, 100, 100, &yellow, "From memory", &id));
    try std.testing.expect(tpz_can_save_incrementally(d));

    // Incremental: the file as it was, then the changes. First, as a save leaves nothing
    // more to append
    var appended: ?[*]u8 = null;
    var appended_len: usize = 0;
    try std.testing.expectEqual(Status.ok, tpz_save_memory(d, true, &appended, &appended_len));
    defer tpz_free(appended);
    try std.testing.expect(appended_len > file.len);
    try std.testing.expectEqualSlices(u8, file, appended.?[0..file.len]);
    var whole: ?[*]u8 = null;
    var whole_len: usize = 0;
    try std.testing.expectEqual(Status.ok, tpz_save_memory(d, false, &whole, &whole_len));
    defer tpz_free(whole);

    // Both open again with the note
    for ([_][]const u8{ whole.?[0..whole_len], appended.?[0..appended_len] }) |bytes| {
        const copy: [*]u8 = @ptrCast(std.c.malloc(bytes.len) orelse return error.OutOfMemory);
        @memcpy(copy[0..bytes.len], bytes);
        var again: ?*Document = null;
        try std.testing.expectEqual(Status.ok, tpz_open_memory(copy, bytes.len, "application/pdf", null, &again, null, 0));
        defer tpz_close(again);
        var annots: ?[*]Annot = null;
        var count: i32 = 0;
        try std.testing.expectEqual(Status.ok, tpz_page_annots(again.?, 1, &annots, &count));
        defer tpz_free(annots);
        try std.testing.expectEqual(@as(i32, 1), count);
    }

    // Taken and freed on failure too
    const junk: [*]u8 = @ptrCast(std.c.malloc(7) orelse return error.OutOfMemory);
    @memcpy(junk[0..7], "garbage");
    var bad: ?*Document = null;
    try std.testing.expectEqual(Status.open_failed, tpz_open_memory(junk, 7, "doc.pdf", null, &bad, &err_buf, err_buf.len));
    try std.testing.expect(bad == null);

    // A document from a file has no bytes to append to
    var from_file: ?*Document = null;
    try std.testing.expectEqual(Status.ok, tpz_open(path.ptr, null, &from_file, null, 0));
    defer tpz_close(from_file);
    var none: ?[*]u8 = null;
    var none_len: usize = 0;
    try std.testing.expectEqual(Status.save_failed, tpz_save_memory(from_file.?, true, &none, &none_len));
    try std.testing.expect(none == null);
}

test "C API opens a protected PDF only with its password" {
    const tests = @import("core").testing;
    const plain = tests.tmpPath("trapezist_capi_plain.pdf");
    const locked = tests.tmpPath("trapezist_capi_locked.pdf");
    try tests.writeBlankPdf(std.testing.io, plain, 1);
    defer std.Io.Dir.deleteFileAbsolute(std.testing.io, plain) catch {};
    defer std.Io.Dir.deleteFileAbsolute(std.testing.io, locked) catch {};
    const ctx = Document.Files.newContext(std.testing.io) orelse return error.NoContext;
    defer ctx.deinit();
    try Document.Files.rewrite(std.testing.io, ctx, .{ .from = .{ .path = plain } }, .{ .path = locked }, .{ .encryption = .{ .protect = .{ .user_password = "s\u{e9}same" } } });

    var doc: ?*Document = null;
    try std.testing.expectEqual(Status.needs_password, tpz_open(locked.ptr, null, &doc, null, 0));
    try std.testing.expect(doc == null);
    try std.testing.expectEqual(Status.needs_password, tpz_open(locked.ptr, "wrong", &doc, null, 0));
    const options: OpenOptions = .{ .password = "s\u{e9}same", .max_store = 16 * 1024 * 1024 };
    try std.testing.expectEqual(Status.ok, tpz_open_with_options(locked.ptr, &options, &doc, null, 0));
    defer tpz_close(doc);
    try std.testing.expectEqual(@as(i32, 1), tpz_page_count(doc.?));
}

test "C API reads the outline and page labels into one block each" {
    const tests = @import("core").testing;
    const path = tests.tmpPath("trapezist_capi_outline.pdf");
    defer std.Io.Dir.deleteFileAbsolute(std.testing.io, path) catch {};
    try tests.writePdf(std.testing.io, path, &.{
        "<< /Type /Catalog /Pages 2 0 R /Outlines 6 0 R /PageLabels << /Nums [0 << /S /r >> 2 << /S /D >>] >> >>",
        "<< /Type /Pages /Kids [ 3 0 R 4 0 R 5 0 R ] /Count 3 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] >>",
        "<< /Type /Outlines /First 7 0 R /Last 9 0 R /Count 3 >>",
        "<< /Title (Front) /Parent 6 0 R /Next 9 0 R /First 8 0 R /Last 8 0 R /Count 1 /Dest [ 3 0 R /XYZ null 792 null ] >>",
        // Outside the BMP: two UTF-16 units, four UTF-8 bytes
        "<< /Title <FEFF0050D83DDE00> /Parent 7 0 R /Dest [ 4 0 R /XYZ null 692 null ] >>",
        "<< /Title (Body) /Parent 6 0 R /Prev 7 0 R /Dest [ 5 0 R /XYZ null 792 null ] >>",
    });

    var err_buf: [256]u8 = undefined;
    var doc: ?*Document = null;
    try std.testing.expectEqual(Status.ok, tpz_open(path.ptr, null, &doc, &err_buf, err_buf.len));
    defer tpz_close(doc);
    const d = doc.?;

    var outline: ?[*]OutlineItem = undefined;
    var n: i32 = undefined;
    try std.testing.expectEqual(Status.ok, tpz_outline(d, &outline, &n));
    defer tpz_free(outline);
    try std.testing.expectEqual(3, n);
    const items = outline.?[0..3];
    try std.testing.expectEqualStrings("Front", std.mem.span(items[0].title));
    try std.testing.expectEqualStrings("P\u{1F600}", std.mem.span(items[1].title));
    try std.testing.expectEqual(1, items[1].depth);
    try std.testing.expectEqual(1, items[1].page);
    try std.testing.expectApproxEqAbs(@as(f32, 100), items[1].y, 0.5);
    try std.testing.expectEqualStrings("Body", std.mem.span(items[2].title));
    try std.testing.expectEqual(2, items[2].page);

    var labels: ?[*]?[*:0]const u8 = undefined;
    try std.testing.expectEqual(Status.ok, tpz_page_labels(d, &labels, &n));
    defer tpz_free(@ptrCast(labels));
    try std.testing.expectEqual(3, n);
    try std.testing.expectEqualStrings("i", std.mem.span(labels.?[0].?));
    try std.testing.expectEqualStrings("ii", std.mem.span(labels.?[1].?));
    try std.testing.expectEqualStrings("1", std.mem.span(labels.?[2].?));

    // Bookmarks: one added where its page comes, renamed, moved, then undone
    var at: i32 = undefined;
    try std.testing.expectEqual(Status.out_of_range, tpz_add_bookmark(d, "Nowhere", 7, 0, &at));
    try std.testing.expectEqual(Status.ok, tpz_add_bookmark(d, "Late", 1, 400, &at));
    // After the child on that page, beside it
    try std.testing.expectEqual(@as(i32, 2), at);
    try std.testing.expect(!tpz_can_edit_bookmark(d, 0, 0));
    try std.testing.expect(tpz_can_edit_bookmark(d, 2, 0));
    try std.testing.expectEqual(Status.invalid_argument, tpz_edit_bookmark(d, 0, 0, null, &at));
    try std.testing.expectEqual(Status.invalid_argument, tpz_edit_bookmark(d, 2, 5, null, &at));
    try std.testing.expectEqual(Status.ok, tpz_edit_bookmark(d, 2, 5, "Later", &at));
    try std.testing.expectEqual(Status.ok, tpz_edit_bookmark(d, 2, 0, null, &at));
    try std.testing.expectEqual(@as(i32, 1), at);
    {
        var edited: ?[*]OutlineItem = undefined;
        try std.testing.expectEqual(Status.ok, tpz_outline(d, &edited, &n));
        defer tpz_free(edited);
        try std.testing.expectEqual(4, n);
        try std.testing.expectEqualStrings("Later", std.mem.span(edited.?[1].title));
        try std.testing.expectEqual(1, edited.?[1].depth);
        try std.testing.expectEqual(1, edited.?[1].page);
    }
    var what: Changed = undefined;
    try std.testing.expectEqual(Status.ok, tpz_undo(d, &what));
    try std.testing.expectEqual(@as(i32, 3), what.kind);

    // A document without either
    const blank = tests.tmpPath("trapezist_capi_no_outline.pdf");
    defer std.Io.Dir.deleteFileAbsolute(std.testing.io, blank) catch {};
    try tests.writeBlankPdf(std.testing.io, blank, 1);
    var plain: ?*Document = null;
    try std.testing.expectEqual(Status.ok, tpz_open(blank.ptr, null, &plain, &err_buf, err_buf.len));
    defer tpz_close(plain);
    try std.testing.expectEqual(Status.ok, tpz_outline(plain.?, &outline, &n));
    try std.testing.expectEqual(null, outline);
    try std.testing.expectEqual(0, n);
    try std.testing.expectEqual(Status.ok, tpz_page_labels(plain.?, &labels, &n));
    try std.testing.expectEqual(null, labels);
}

test "C API lists a page's links, within the document and out of it" {
    const tests = @import("core").testing;
    const path = tests.tmpPath("trapezist_capi_links.pdf");
    defer std.Io.Dir.deleteFileAbsolute(std.testing.io, path) catch {};
    try tests.writePdf(std.testing.io, path, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [ 3 0 R 4 0 R ] /Count 2 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Annots [ 5 0 R 6 0 R ] >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] >>",
        // To the second page, 200 points down
        "<< /Type /Annot /Subtype /Link /Rect [ 72 692 272 712 ] /Border [0 0 0] /Dest [ 4 0 R /XYZ null 592 null ] >>",
        "<< /Type /Annot /Subtype /Link /Rect [ 72 100 272 120 ] /Border [0 0 0] /A << /S /URI /URI (https://example.org/a) >> >>",
    });

    var err_buf: [256]u8 = undefined;
    var doc: ?*Document = null;
    try std.testing.expectEqual(Status.ok, tpz_open(path.ptr, null, &doc, &err_buf, err_buf.len));
    defer tpz_close(doc);
    const d = doc.?;

    var links: ?[*]Link = undefined;
    var n: i32 = undefined;
    try std.testing.expectEqual(Status.ok, tpz_page_links(d, 0, &links, &n));
    defer tpz_free(links);
    try std.testing.expectEqual(2, n);
    var internal: ?Link = null;
    var external: ?Link = null;
    for (links.?[0..2]) |l| {
        if (l.uri == null) internal = l else external = l;
    }
    // Displayed points run down from the top: the PDF's y 692 to 712 becomes 80 to 100
    try std.testing.expectApproxEqAbs(@as(f32, 80), internal.?.y0, 0.5);
    try std.testing.expectApproxEqAbs(@as(f32, 100), internal.?.y1, 0.5);
    try std.testing.expectEqual(1, internal.?.page);
    try std.testing.expectApproxEqAbs(@as(f32, 200), internal.?.y, 0.5);
    try std.testing.expectEqual(-1, external.?.page);
    try std.testing.expectEqualStrings("https://example.org/a", std.mem.span(external.?.uri.?));

    var none: ?[*]Link = undefined;
    try std.testing.expectEqual(Status.ok, tpz_page_links(d, 1, &none, &n));
    try std.testing.expectEqual(null, none);
    try std.testing.expectEqual(Status.out_of_range, tpz_page_links(d, 2, &none, &n));
}

test "C API searches a page, across lines, with flags" {
    const tests = @import("core").testing;
    const path = tests.tmpPath("trapezist_capi_search.pdf");
    defer std.Io.Dir.deleteFileAbsolute(std.testing.io, path) catch {};
    // WinAnsi 0xE9 is "é"; the second line starts 20 points below the first
    const text = "BT /F1 14 Tf 72 700 Td (alpha beta caf\xe9) Tj 0 -20 Td (beta gamma) Tj ET";
    try tests.writePdf(std.testing.io, path, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [ 3 0 R 5 0 R ] /Count 2 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Resources << /Font << /F1 6 0 R >> >> /Contents 4 0 R >>",
        std.fmt.comptimePrint("<< /Length {d} >> stream\n{s}\nendstream", .{ text.len, text }),
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] >>",
        "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>",
    });

    var err_buf: [256]u8 = undefined;
    var doc: ?*Document = null;
    try std.testing.expectEqual(Status.ok, tpz_open(path.ptr, null, &doc, &err_buf, err_buf.len));
    defer tpz_close(doc);
    const d = doc.?;

    var found: ?[*]SearchMatch = undefined;
    var n: i32 = undefined;
    try std.testing.expectEqual(Status.ok, tpz_search_page(d, 0, "BETA", 0, &found, &n));
    try std.testing.expectEqual(2, n);
    const first = found.?[0];
    try std.testing.expectEqual(1, first.rect_count);
    // 700 up from the bottom of 792 is 92 down; the glyphs sit above the baseline
    try std.testing.expect(first.rects[0].y0 < 92 and first.rects[0].y1 > 85);
    try std.testing.expect(found.?[1].rects[0].y0 > first.rects[0].y0 + 10);
    tpz_free(found);

    // Across the line break: a rect per line, and the lines joined for the context
    try std.testing.expectEqual(Status.ok, tpz_search_page(d, 0, "caf\xc3\xa9 beta", 0, &found, &n));
    try std.testing.expectEqual(1, n);
    const across = found.?[0];
    try std.testing.expectEqual(2, across.rect_count);
    const context = std.mem.span(across.context.?);
    const start: usize = @intCast(across.match_start);
    try std.testing.expectEqualStrings("caf\xc3\xa9 beta", context[start..][0..@intCast(across.match_len)]);
    tpz_free(found);

    const case_sensitive = 1;
    const whole_words = 2;
    const ignore_accents = 4;
    const regex = 8;
    try std.testing.expectEqual(Status.ok, tpz_search_page(d, 0, "BETA", case_sensitive, &found, &n));
    try std.testing.expectEqual(null, found);
    try std.testing.expectEqual(Status.ok, tpz_search_page(d, 0, "alp", whole_words, &found, &n));
    try std.testing.expectEqual(0, n);
    try std.testing.expectEqual(Status.ok, tpz_search_page(d, 0, "cafe", ignore_accents, &found, &n));
    try std.testing.expectEqual(1, n);
    tpz_free(found);
    try std.testing.expectEqual(Status.ok, tpz_search_page(d, 0, "g.m+a", regex, &found, &n));
    try std.testing.expectEqual(1, n);
    tpz_free(found);

    var none: ?[*]SearchMatch = undefined;
    try std.testing.expectEqual(Status.invalid_argument, tpz_search_page(d, 0, "al(", regex, &none, &n));
    try std.testing.expectEqual(null, none);
    try std.testing.expectEqual(Status.invalid_argument, tpz_search_page(d, 0, "a", 1 << 9, &none, &n));
    try std.testing.expectEqual(Status.ok, tpz_search_page(d, 0, "", 0, &none, &n));
    try std.testing.expectEqual(null, none);
    try std.testing.expectEqual(Status.ok, tpz_search_page(d, 1, "alpha", 0, &none, &n));
    try std.testing.expectEqual(0, n);

    const both = [_]i32{ 1, 0 };
    var counts: [2]i32 = undefined;
    try std.testing.expectEqual(Status.ok, tpz_count_matches(d, "beta", 0, &both, 2, &counts));
    try std.testing.expectEqualSlices(i32, &.{ 0, 2 }, &counts);
    const beyond = [_]i32{2};
    try std.testing.expectEqual(Status.out_of_range, tpz_count_matches(d, "beta", 0, &beyond, 1, &counts));
    try std.testing.expectEqual(Status.invalid_argument, tpz_count_matches(d, "al(", regex, &both, 2, &counts));
    try std.testing.expectEqual(Status.out_of_range, tpz_search_page(d, 2, "alpha", 0, &none, &n));
}

test "C API selects a word, then the page, and copies the text" {
    const tests = @import("core").testing;
    const path = tests.tmpPath("trapezist_capi_select.pdf");
    defer std.Io.Dir.deleteFileAbsolute(std.testing.io, path) catch {};
    // Two lines, the first 92 points down to its baseline, the second 20 below
    const text = "BT /F1 14 Tf 72 700 Td (alpha beta gamma) Tj 0 -20 Td (delta) Tj ET";
    try tests.writePdf(std.testing.io, path, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [ 3 0 R ] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Resources << /Font << /F1 5 0 R >> >> /Contents 4 0 R >>",
        std.fmt.comptimePrint("<< /Length {d} >> stream\n{s}\nendstream", .{ text.len, text }),
        "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>",
    });

    var err_buf: [256]u8 = undefined;
    var doc: ?*Document = null;
    try std.testing.expectEqual(Status.ok, tpz_open(path.ptr, null, &doc, &err_buf, err_buf.len));
    defer tpz_close(doc);
    const d = doc.?;

    // Helvetica's "alpha " is about 40 points wide at 14: x 120 falls in "beta"
    try std.testing.expect(tpz_text_at(d, 0, 120, 88));
    try std.testing.expect(!tpz_text_at(d, 0, 120, 400));
    try std.testing.expect(!tpz_text_at(d, 1, 120, 88));

    var ax: f32 = 120;
    var ay: f32 = 88;
    var bx: f32 = 120;
    var by: f32 = 88;
    try std.testing.expectEqual(Status.ok, tpz_snap_selection(d, 0, &ax, &ay, &bx, &by, 1));
    try std.testing.expect(ax < 120 and bx > 120);

    var text_out: ?[*:0]u8 = undefined;
    try std.testing.expectEqual(Status.ok, tpz_selection_text(d, 0, ax, ay, bx, by, &text_out));
    try std.testing.expectEqualStrings("beta", std.mem.span(text_out.?));
    tpz_free(text_out);

    var rects: ?[*]Rect = undefined;
    var n: i32 = undefined;
    try std.testing.expectEqual(Status.ok, tpz_selection_rects(d, 0, ax, ay, bx, by, &rects, &n));
    try std.testing.expectEqual(1, n);
    try std.testing.expectApproxEqAbs(ax, rects.?[0].x0, 0.5);
    tpz_free(rects);

    // The whole page: a rect per line, the lines' text
    try std.testing.expectEqual(Status.ok, tpz_selection_rects(d, 0, 0, 0, 612, 792, &rects, &n));
    try std.testing.expectEqual(2, n);
    try std.testing.expect(rects.?[1].y0 > rects.?[0].y1 - 1);
    tpz_free(rects);
    try std.testing.expectEqual(Status.ok, tpz_selection_text(d, 0, 0, 0, 612, 792, &text_out));
    try std.testing.expectEqualStrings("alpha beta gamma\ndelta", std.mem.trimEnd(u8, std.mem.span(text_out.?), "\n"));
    tpz_free(text_out);

    // Nothing there
    try std.testing.expectEqual(Status.ok, tpz_selection_rects(d, 0, 0, 300, 612, 400, &rects, &n));
    try std.testing.expectEqual(null, rects);
    try std.testing.expectEqual(Status.ok, tpz_selection_text(d, 0, 0, 300, 612, 400, &text_out));
    try std.testing.expectEqual(null, text_out);
    try std.testing.expectEqual(Status.invalid_argument, tpz_snap_selection(d, 0, &ax, &ay, &bx, &by, 3));
    try std.testing.expectEqual(Status.out_of_range, tpz_selection_rects(d, 1, 0, 0, 1, 1, &rects, &n));
}

test "C API finds a place again by its words" {
    const tests = @import("core").testing;
    const path = tests.tmpPath("trapezist_capi_place.pdf");
    defer std.Io.Dir.deleteFileAbsolute(std.testing.io, path) catch {};
    const first = "BT /F1 14 Tf 72 700 Td (one two three four five six seven) Tj ET";
    const second = "BT /F1 14 Tf 72 700 Td (alpha beta) Tj 0 -300 Td (gamma delta epsilon zeta eta theta iota) Tj ET";
    try tests.writePdf(std.testing.io, path, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [ 3 0 R 5 0 R ] /Count 2 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Resources << /Font << /F1 7 0 R >> >> /Contents 4 0 R >>",
        std.fmt.comptimePrint("<< /Length {d} >> stream\n{s}\nendstream", .{ first.len, first }),
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Resources << /Font << /F1 7 0 R >> >> /Contents 6 0 R >>",
        std.fmt.comptimePrint("<< /Length {d} >> stream\n{s}\nendstream", .{ second.len, second }),
        "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>",
    });

    var err_buf: [256]u8 = undefined;
    var doc: ?*Document = null;
    try std.testing.expectEqual(Status.ok, tpz_open(path.ptr, null, &doc, &err_buf, err_buf.len));
    defer tpz_close(doc);
    const d = doc.?;

    // From halfway down the second page: its second line, 392 points down
    var words: ?[*:0]u8 = undefined;
    try std.testing.expectEqual(Status.ok, tpz_words_from(d, 1, 300, &words));
    defer tpz_free(words);
    try std.testing.expectEqualStrings("gamma delta epsilon zeta eta theta", std.mem.span(words.?));

    var page: i32 = undefined;
    var y: f32 = undefined;
    try std.testing.expectEqual(Status.ok, tpz_find_near(d, words, 0, &page, &y));
    try std.testing.expectEqual(1, page);
    try std.testing.expect(y > 370 and y < 395);

    try std.testing.expectEqual(Status.ok, tpz_find_near(d, "nothing like this here", 0, &page, &y));
    try std.testing.expectEqual(-1, page);
    // Too few words to be sure of a place
    var none: ?[*:0]u8 = undefined;
    try std.testing.expectEqual(Status.ok, tpz_words_from(d, 1, 0, &none));
    try std.testing.expect(none != null);
    tpz_free(none);
    try std.testing.expectEqual(Status.ok, tpz_words_from(d, 1, 600, &none));
    try std.testing.expectEqual(null, none);
    try std.testing.expectEqual(Status.out_of_range, tpz_find_near(d, "x", 2, &page, &y));
}

test "C API fills a form's text field and checks its checkbox" {
    const tests = @import("core").testing;
    const path = tests.tmpPath("trapezist_capi_form.pdf");
    defer std.Io.Dir.deleteFileAbsolute(std.testing.io, path) catch {};
    try tests.writePdf(std.testing.io, path, &.{
        "<< /Type /Catalog /Pages 2 0 R /AcroForm << /Fields [4 0 R 5 0 R] /DA (/Helv 0 Tf 0 g) >> >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Annots [4 0 R 5 0 R] >>",
        "<< /Type /Annot /Subtype /Widget /FT /Tx /T (Name) /Rect [72 700 300 720] /P 3 0 R /F 4 /DA (/Helv 0 Tf 0 g) >>",
        "<< /Type /Annot /Subtype /Widget /FT /Btn /T (Agree) /Rect [72 650 90 668] /P 3 0 R /F 4 /V /Off /AS /Off /AP << /N << /Yes 6 0 R /Off 6 0 R >> >> >>",
        "<< /Type /XObject /Subtype /Form /BBox [0 0 18 18] /Length 0 >> stream\n\nendstream",
    });

    var doc: ?*Document = null;
    try std.testing.expectEqual(Status.ok, tpz_open(path.ptr, null, &doc, null, 0));
    const d = doc.?;
    defer tpz_close(d);
    var annots: ?[*]Annot = null;
    var count: i32 = 0;
    try std.testing.expectEqual(Status.ok, tpz_page_annots(d, 0, &annots, &count));
    var text: i32 = 0;
    var check: i32 = 0;
    for (annots.?[0..@intCast(count)]) |a| switch (a.widget) {
        1 => text = a.id,
        2 => check = a.id,
        else => {},
    };
    tpz_free(annots);
    try std.testing.expect(text > 0 and check > 0);

    try std.testing.expectEqual(Status.ok, tpz_set_text_widget_value(d, 0, text, "Ada ✓"));
    try std.testing.expectEqual(Status.ok, tpz_toggle_widget(d, 0, check));
    try std.testing.expectEqual(Status.out_of_range, tpz_toggle_widget(d, 1, check));
    try std.testing.expectEqual(Status.ok, tpz_page_annots(d, 0, &annots, &count));
    defer tpz_free(annots);
    for (annots.?[0..@intCast(count)]) |a| {
        const value = std.mem.span(a.contents.?);
        try std.testing.expectEqualStrings(if (a.id == text) "Ada ✓" else "Yes", value);
    }
}

test "C API adds a signature, then moves and scales it" {
    const tests = @import("core").testing;
    const pdf_path = tests.tmpPath("trapezist_capi_signature.pdf");
    const img_path = tests.tmpPath("trapezist_capi_signature.ppm");
    try tests.writeBlankPdf(std.testing.io, pdf_path, 1);
    defer std.Io.Dir.deleteFileAbsolute(std.testing.io, pdf_path) catch {};
    // 200 x 100 pixels of black
    var ppm: std.ArrayList(u8) = .empty;
    defer ppm.deinit(std.testing.allocator);
    try ppm.appendSlice(std.testing.allocator, "P6\n200 100\n255\n");
    try ppm.appendNTimes(std.testing.allocator, 0, 200 * 100 * 3);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = img_path, .data = ppm.items });
    defer std.Io.Dir.deleteFileAbsolute(std.testing.io, img_path) catch {};

    var doc: ?*Document = null;
    try std.testing.expectEqual(Status.ok, tpz_open(pdf_path.ptr, null, &doc, null, 0));
    const d = doc.?;
    defer tpz_close(d);
    var id: i32 = -1;
    try std.testing.expectEqual(Status.invalid_argument, tpz_add_signature(d, 0, img_path.ptr, 100, 100, 0, 100, null, &id));
    try std.testing.expectEqual(@as(i32, 0), id);
    try std.testing.expectEqual(Status.out_of_range, tpz_add_signature(d, 1, img_path.ptr, 100, 100, 200, 200, null, &id));
    try std.testing.expectEqual(Status.edit_failed, tpz_add_signature(d, 0, "/nonexistent/tpz.png", 100, 100, 200, 200, null, &id));
    try std.testing.expectEqual(Status.ok, tpz_add_signature(d, 0, img_path.ptr, 100, 100, 200, 200, null, &id));
    try std.testing.expect(id > 0);
    // The same picture from memory, at the foot of the page
    var from_memory: i32 = -1;
    try std.testing.expectEqual(Status.invalid_argument, tpz_add_signature_memory(d, 0, ppm.items.ptr, 0, 100, 400, 200, 200, null, &from_memory));
    try std.testing.expectEqual(Status.edit_failed, tpz_add_signature_memory(d, 0, "not an image", 12, 100, 400, 200, 200, null, &from_memory));
    try std.testing.expectEqual(Status.ok, tpz_add_signature_memory(d, 0, ppm.items.ptr, ppm.items.len, 100, 400, 200, 200, null, &from_memory));
    try std.testing.expect(from_memory > 0 and from_memory != id);
    try std.testing.expectEqual(Status.ok, tpz_delete_annot(d, 0, from_memory));
    var inked: i32 = -1;
    try std.testing.expectEqual(Status.ok, tpz_add_signature_memory(d, 0, ppm.items.ptr, ppm.items.len, 100, 400, 200, 200, &.{ 0, 0, 1 }, &inked));
    try std.testing.expectEqual(Status.ok, tpz_delete_annot(d, 0, inked));

    // Twice as big about its corner, then 10 right
    const m = [6]f32{ 2, 0, 0, 2, -100 + 10, -100 };
    try std.testing.expectEqual(Status.invalid_argument, tpz_transform_annot(d, 0, id, &m, 0));
    try std.testing.expectEqual(Status.ok, tpz_transform_annot(d, 0, id, &m, 1));
    var annots: ?[*]Annot = null;
    var count: i32 = 0;
    try std.testing.expectEqual(Status.ok, tpz_page_annots(d, 0, &annots, &count));
    defer tpz_free(annots);
    try std.testing.expectEqual(@as(i32, 1), count);
    const r = annots.?[0].rect;
    try std.testing.expectApproxEqAbs(@as(f32, 110), r.x0, 0.5);
    try std.testing.expectApproxEqAbs(@as(f32, 100), r.y0, 0.5);
    try std.testing.expectApproxEqAbs(@as(f32, 400), r.x1 - r.x0, 0.5);
    try std.testing.expectApproxEqAbs(@as(f32, 200), r.y1 - r.y0, 0.5);
}

test "C API marks text up, changes it, undoes, redoes, deletes and saves it" {
    const tests = @import("core").testing;
    const src_path = tests.tmpPath("trapezist_capi_annots_src.pdf");
    const dst_path = tests.tmpPath("trapezist_capi_annots_dst.pdf");
    try tests.writeBlankPdf(std.testing.io, src_path, 2);
    defer std.Io.Dir.deleteFileAbsolute(std.testing.io, src_path) catch {};
    defer std.Io.Dir.deleteFileAbsolute(std.testing.io, dst_path) catch {};

    var doc: ?*Document = null;
    try std.testing.expectEqual(Status.ok, tpz_open(src_path.ptr, null, &doc, null, 0));
    const d = doc.?;
    defer tpz_close(d);
    tpz_set_annot_author("Tester");
    defer tpz_set_annot_author(null);

    var annots: ?[*]Annot = null;
    var count: i32 = -1;
    try std.testing.expectEqual(Status.ok, tpz_page_annots(d, 1, &annots, &count));
    try std.testing.expectEqual(@as(i32, 0), count);
    try std.testing.expect(annots == null);
    try std.testing.expectEqual(Status.out_of_range, tpz_page_annots(d, 2, &annots, &count));
    try std.testing.expect(!tpz_can_undo(d));
    var what: Changed = undefined;
    try std.testing.expectEqual(Status.invalid_argument, tpz_undo(d, &what));

    const lines = [_]Rect{ .{ .x0 = 72, .y0 = 100, .x1 = 300, .y1 = 114 }, .{ .x0 = 72, .y0 = 116, .x1 = 200, .y1 = 130 } };
    const yellow = [3]f32{ 1, 0.9, 0 };
    var id: i32 = 0;
    try std.testing.expectEqual(Status.invalid_argument, tpz_add_text_markup(d, 1, 9, &lines, 2, &yellow, &id));
    try std.testing.expectEqual(Status.ok, tpz_add_text_markup(d, 1, 0, &lines, 2, &yellow, &id));
    try std.testing.expect(id > 0);
    try std.testing.expect(tpz_has_unsaved_changes(d));

    try std.testing.expectEqual(Status.ok, tpz_page_annots(d, 1, &annots, &count));
    try std.testing.expectEqual(@as(i32, 1), count);
    {
        const a = annots.?[0];
        defer tpz_free(annots);
        try std.testing.expectEqual(id, a.id);
        try std.testing.expectEqual(@as(i32, 8), a.type);
        try std.testing.expect(a.has_color);
        try std.testing.expectApproxEqAbs(@as(f32, 0.9), a.color[1], 0.01);
        try std.testing.expect(a.rect.x0 <= 72 and a.rect.y0 <= 100 and a.rect.x1 >= 300 and a.rect.y1 >= 130);
        try std.testing.expectEqualStrings("Tester", std.mem.span(a.author.?));
    }

    // Underlined instead, then undone, back to the highlight, and redone
    var changed_id = id;
    try std.testing.expectEqual(Status.ok, tpz_remark(d, 1, &changed_id, 2, &yellow));
    try std.testing.expectEqual(Status.ok, tpz_page_annots(d, 1, &annots, &count));
    try std.testing.expectEqual(@as(i32, 9), annots.?[0].type);
    tpz_free(annots);
    try std.testing.expectEqual(Status.ok, tpz_undo(d, &what));
    try std.testing.expectEqual(Changed{ .kind = 0, .page = 1 }, what);
    try std.testing.expectEqual(Status.ok, tpz_page_annots(d, 1, &annots, &count));
    try std.testing.expectEqual(@as(i32, 8), annots.?[0].type);
    tpz_free(annots);
    try std.testing.expect(tpz_can_redo(d));
    try std.testing.expectEqual(Status.ok, tpz_redo(d, &what));
    try std.testing.expectEqual(Changed{ .kind = 0, .page = 1 }, what);
    try std.testing.expect(!tpz_can_redo(d));

    // Ink: two strokes, then thicker and red
    const counts = [_]i32{ 2, 3 };
    const xy = [_]f32{ 100, 300, 200, 320, 100, 400, 150, 380, 200, 420 };
    const red = [3]f32{ 1, 0, 0 };
    var ink: i32 = 0;
    try std.testing.expectEqual(Status.invalid_argument, tpz_add_ink(d, 1, &counts, 2, &xy, 4, 3, &red, 1, &ink));
    try std.testing.expectEqual(Status.ok, tpz_add_ink(d, 1, &counts, 2, &xy, 5, 3, &yellow, 1, &ink));
    try std.testing.expect(ink > 0);
    try std.testing.expectEqual(Status.invalid_argument, tpz_set_annot_style(d, 1, ink, null, 0));
    try std.testing.expectEqual(Status.ok, tpz_set_annot_style(d, 1, ink, &red, 6));
    try std.testing.expectEqual(Status.ok, tpz_page_annots(d, 1, &annots, &count));
    try std.testing.expectEqual(@as(i32, 2), count);
    {
        defer tpz_free(annots);
        const a = annots.?[1];
        try std.testing.expectEqual(ink, a.id);
        try std.testing.expectEqual(@as(i32, 15), a.type);
        try std.testing.expectApproxEqAbs(@as(f32, 6), a.border_width, 0.01);
        try std.testing.expectApproxEqAbs(@as(f32, 0), a.color[1], 0.01);
        try std.testing.expect(a.rect.x0 <= 100 and a.rect.y0 <= 300 and a.rect.x1 >= 200 and a.rect.y1 >= 420);
    }
    try std.testing.expectEqual(Status.ok, tpz_delete_annot(d, 1, ink));

    // A note, then its text changed
    var note: i32 = 0;
    try std.testing.expectEqual(Status.ok, tpz_add_note(d, 1, 50, 60, &yellow, "Café ☕", &note));
    try std.testing.expectEqual(Status.ok, tpz_set_annot_contents(d, 1, note, "Tea"));
    try std.testing.expectEqual(Status.ok, tpz_page_annots(d, 1, &annots, &count));
    {
        defer tpz_free(annots);
        const a = annots.?[@intCast(count - 1)];
        try std.testing.expectEqual(note, a.id);
        try std.testing.expectEqual(@as(i32, 0), a.type);
        try std.testing.expectEqualStrings("Tea", std.mem.span(a.contents.?));
        try std.testing.expect(a.rect.x0 >= 50 and a.rect.y0 >= 60);
    }
    try std.testing.expectEqual(Status.ok, tpz_undo(d, &what));
    try std.testing.expectEqual(Status.ok, tpz_page_annots(d, 1, &annots, &count));
    try std.testing.expectEqualStrings("Café ☕", std.mem.span(annots.?[@intCast(count - 1)].contents.?));
    tpz_free(annots);
    try std.testing.expectEqual(Status.ok, tpz_delete_annot(d, 1, note));

    // A reply to the markup, threaded under it
    var reply: i32 = 0;
    try std.testing.expectEqual(Status.edit_failed, tpz_add_reply(d, 1, 99999, "Nobody", &reply));
    try std.testing.expectEqual(Status.ok, tpz_add_reply(d, 1, changed_id, "Agreed", &reply));
    try std.testing.expectEqual(Status.ok, tpz_page_annots(d, 1, &annots, &count));
    {
        defer tpz_free(annots);
        const a = annots.?[@intCast(count - 1)];
        try std.testing.expectEqual(reply, a.id);
        try std.testing.expectEqual(changed_id, a.in_reply_to);
        try std.testing.expectEqualStrings("Agreed", std.mem.span(a.contents.?));
    }
    try std.testing.expectEqual(Status.ok, tpz_delete_annot(d, 1, reply));

    // Free text sized to its lines, then restyled: wider in a bigger size, from the same corner
    var text: i32 = 0;
    try std.testing.expectEqual(Status.invalid_argument, tpz_add_free_text(d, 1, 40, 50, "Hi", 3, 12, &red, &text));
    try std.testing.expectEqual(Status.invalid_argument, tpz_add_free_text(d, 1, 40, 50, "Hi", 0, 0, &red, &text));
    try std.testing.expectEqual(Status.ok, tpz_add_free_text(d, 1, 40, 50, "Two\nlines", 1, 12, &red, &text));
    var first: Rect = undefined;
    try std.testing.expectEqual(Status.ok, tpz_page_annots(d, 1, &annots, &count));
    {
        defer tpz_free(annots);
        const a = annots.?[@intCast(count - 1)];
        try std.testing.expectEqual(text, a.id);
        try std.testing.expectEqual(@as(i32, 2), a.type);
        try std.testing.expectEqual(@as(i32, 1), a.font);
        try std.testing.expectApproxEqAbs(@as(f32, 12), a.font_size, 0.01);
        // Its text's color
        try std.testing.expect(a.has_color);
        try std.testing.expectApproxEqAbs(@as(f32, 1), a.color[0], 0.01);
        try std.testing.expectApproxEqAbs(@as(f32, 0), a.color[1], 0.01);
        try std.testing.expectApproxEqAbs(@as(f32, 40), a.rect.x0, 0.01);
        // Two lines of 1.2 em
        try std.testing.expect(a.rect.y1 - a.rect.y0 >= 2 * 12 * 1.2);
        first = a.rect;
    }
    try std.testing.expectEqual(Status.ok, tpz_update_free_text(d, 1, text, "Two\nlines", 2, 24, &red));
    try std.testing.expectEqual(Status.ok, tpz_page_annots(d, 1, &annots, &count));
    {
        defer tpz_free(annots);
        const a = annots.?[@intCast(count - 1)];
        try std.testing.expectEqual(@as(i32, 2), a.font);
        try std.testing.expectApproxEqAbs(first.x0, a.rect.x0, 0.01);
        try std.testing.expectApproxEqAbs(first.y0, a.rect.y0, 0.01);
        try std.testing.expect(a.rect.x1 - a.rect.x0 > first.x1 - first.x0);
    }
    try std.testing.expectEqual(Status.ok, tpz_delete_annot(d, 1, text));

    // Deleted and undone, so one is saved
    try std.testing.expectEqual(Status.ok, tpz_delete_annot(d, 1, changed_id));
    try std.testing.expectEqual(Status.ok, tpz_page_annots(d, 1, &annots, &count));
    try std.testing.expectEqual(@as(i32, 0), count);
    try std.testing.expectEqual(Status.ok, tpz_undo(d, &what));

    _ = tpz_can_save_incrementally(d);
    try std.testing.expectEqual(Status.ok, tpz_save(d, dst_path.ptr, false));
    var saved: ?*Document = null;
    try std.testing.expectEqual(Status.ok, tpz_open(dst_path.ptr, null, &saved, null, 0));
    defer tpz_close(saved);
    try std.testing.expectEqual(Status.ok, tpz_page_annots(saved.?, 1, &annots, &count));
    defer tpz_free(annots);
    try std.testing.expectEqual(@as(i32, 1), count);
    try std.testing.expectEqual(@as(i32, 9), annots.?[0].type);
}

test "C API deletes, moves, rotates, inserts and extracts pages, each undone in one step" {
    const tests = @import("core").testing;
    const src_path = tests.tmpPath("trapezist_capi_pages_src.pdf");
    const more_path = tests.tmpPath("trapezist_capi_pages_more.pdf");
    const out_path = tests.tmpPath("trapezist_capi_pages_out.pdf");
    // Told apart by their widths: 100, 200, 300
    try tests.writePdf(std.testing.io, src_path, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R 4 0 R 5 0 R] /Count 3 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 100 500] >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 200 500] >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 300 500] >>",
    });
    defer std.Io.Dir.deleteFileAbsolute(std.testing.io, src_path) catch {};
    try tests.writeBlankPdf(std.testing.io, more_path, 2);
    defer std.Io.Dir.deleteFileAbsolute(std.testing.io, more_path) catch {};
    defer std.Io.Dir.deleteFileAbsolute(std.testing.io, out_path) catch {};

    var doc: ?*Document = null;
    try std.testing.expectEqual(Status.ok, tpz_open(src_path.ptr, null, &doc, null, 0));
    const d = doc.?;
    defer tpz_close(d);

    const widths = struct {
        fn of(dd: *Document, buf: []f32) []f32 {
            const n: usize = @intCast(tpz_page_count(dd));
            for (buf[0..n], 0..) |*w, i| {
                var h: f32 = 0;
                _ = tpz_page_size(dd, @intCast(i), w, &h);
            }
            return buf[0..n];
        }
    }.of;
    var buf: [8]f32 = undefined;
    var what: Changed = undefined;

    // Refused: no pages, the same page twice, out of range, all of them, a quarter turn off
    try std.testing.expectEqual(Status.invalid_argument, tpz_delete_pages(d, null, 0));
    try std.testing.expectEqual(Status.invalid_argument, tpz_delete_pages(d, &[_]i32{ 1, 1 }, 2));
    try std.testing.expectEqual(Status.out_of_range, tpz_delete_pages(d, &[_]i32{3}, 1));
    try std.testing.expectEqual(Status.invalid_argument, tpz_delete_pages(d, &[_]i32{ 0, 1, 2 }, 3));
    try std.testing.expectEqual(Status.invalid_argument, tpz_rotate_pages(d, &[_]i32{0}, 1, 45));
    try std.testing.expectEqual(Status.out_of_range, tpz_move_pages(d, &[_]i32{0}, 1, 4));
    try std.testing.expect(!tpz_can_undo(d));

    try std.testing.expectEqual(Status.ok, tpz_delete_pages(d, &[_]i32{1}, 1));
    try std.testing.expectEqualSlices(f32, &.{ 100, 300 }, widths(d, &buf));
    try std.testing.expectEqual(Status.ok, tpz_undo(d, &what));
    try std.testing.expectEqual(@as(i32, 2), what.kind);
    try std.testing.expectEqualSlices(f32, &.{ 100, 200, 300 }, widths(d, &buf));

    // The last two, in the order given, go first
    try std.testing.expectEqual(Status.ok, tpz_move_pages(d, &[_]i32{ 2, 1 }, 2, 0));
    try std.testing.expectEqualSlices(f32, &.{ 300, 200, 100 }, widths(d, &buf));
    try std.testing.expectEqual(Status.ok, tpz_undo(d, &what));
    // The first goes last
    try std.testing.expectEqual(Status.ok, tpz_move_pages(d, &[_]i32{0}, 1, 3));
    try std.testing.expectEqualSlices(f32, &.{ 200, 300, 100 }, widths(d, &buf));
    try std.testing.expectEqual(Status.ok, tpz_undo(d, &what));

    // Turned a quarter, its width is its height
    try std.testing.expectEqual(Status.ok, tpz_rotate_pages(d, &[_]i32{0}, 1, -90));
    try std.testing.expectEqualSlices(f32, &.{ 500, 200, 300 }, widths(d, &buf));
    try std.testing.expectEqual(Status.ok, tpz_undo(d, &what));

    var inserted: i32 = -1;
    try std.testing.expectEqual(Status.out_of_range, tpz_insert_file(d, 4, more_path.ptr, &inserted));
    try std.testing.expectEqual(Status.ok, tpz_insert_file(d, 1, more_path.ptr, &inserted));
    try std.testing.expectEqual(@as(i32, 2), inserted);
    try std.testing.expectEqualSlices(f32, &.{ 100, 612, 612, 200, 300 }, widths(d, &buf));
    try std.testing.expectEqual(Status.ok, tpz_undo(d, &what));
    try std.testing.expectEqualSlices(f32, &.{ 100, 200, 300 }, widths(d, &buf));
    try std.testing.expectEqual(Status.edit_failed, tpz_insert_file(d, 0, "/nonexistent.pdf", &inserted));

    // Extracting leaves the document as it was
    try std.testing.expectEqual(Status.ok, tpz_extract_pages(d, &[_]i32{ 2, 0 }, 2, out_path.ptr));
    try std.testing.expectEqualSlices(f32, &.{ 100, 200, 300 }, widths(d, &buf));
    var out: ?*Document = null;
    try std.testing.expectEqual(Status.ok, tpz_open(out_path.ptr, null, &out, null, 0));
    defer tpz_close(out);
    try std.testing.expectEqualSlices(f32, &.{ 300, 100 }, widths(out.?, &buf));

    // The same from and to memory
    const more = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, more_path, std.testing.allocator, .unlimited);
    defer std.testing.allocator.free(more);
    try std.testing.expectEqual(Status.invalid_argument, tpz_insert_memory(d, 0, more.ptr, 0, &inserted));
    try std.testing.expectEqual(Status.edit_failed, tpz_insert_memory(d, 0, "not a PDF", 9, &inserted));
    try std.testing.expectEqual(Status.ok, tpz_insert_memory(d, 3, more.ptr, more.len, &inserted));
    try std.testing.expectEqual(@as(i32, 2), inserted);
    try std.testing.expectEqualSlices(f32, &.{ 100, 200, 300, 612, 612 }, widths(d, &buf));
    try std.testing.expectEqual(Status.ok, tpz_undo(d, &what));
    var bytes: ?[*]u8 = null;
    var len: usize = 0;
    try std.testing.expectEqual(Status.out_of_range, tpz_extract_pages_memory(d, &[_]i32{3}, 1, &bytes, &len));
    try std.testing.expectEqual(Status.ok, tpz_extract_pages_memory(d, &[_]i32{ 1, 2 }, 2, &bytes, &len));
    try std.testing.expectEqualSlices(f32, &.{ 100, 200, 300 }, widths(d, &buf));
    var extracted: ?*Document = null;
    // Takes the bytes, failing or not
    try std.testing.expectEqual(Status.ok, tpz_open_memory(bytes, len, "pages.pdf", null, &extracted, null, 0));
    defer tpz_close(extracted);
    try std.testing.expectEqualSlices(f32, &.{ 200, 300 }, widths(extracted.?, &buf));
}

test "C API saves incrementally twice without losing the first save" {
    const tests = @import("core").testing;
    const path = tests.tmpPath("trapezist_capi_twice.pdf");
    try tests.writePdf(std.testing.io, path, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R 4 0 R] /Count 2 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 100 500] >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 200 500] >>",
    });
    defer std.Io.Dir.deleteFileAbsolute(std.testing.io, path) catch {};

    var doc: ?*Document = null;
    try std.testing.expectEqual(Status.ok, tpz_open(path.ptr, null, &doc, null, 0));
    try std.testing.expectEqual(Status.ok, tpz_rotate_pages(doc.?, &[_]i32{0}, 1, 90));
    try std.testing.expectEqual(Status.ok, tpz_save(doc.?, path.ptr, true));
    try std.testing.expectEqual(Status.ok, tpz_rotate_pages(doc.?, &[_]i32{1}, 1, 90));
    try std.testing.expectEqual(Status.ok, tpz_save(doc.?, path.ptr, true));
    tpz_close(doc.?);

    var again: ?*Document = null;
    try std.testing.expectEqual(Status.ok, tpz_open(path.ptr, null, &again, null, 0));
    defer tpz_close(again.?);
    // Both turned: their widths are their heights
    for (0..2) |i| {
        var w: f32 = 0;
        var h: f32 = 0;
        try std.testing.expectEqual(Status.ok, tpz_page_size(again.?, @intCast(i), &w, &h));
        try std.testing.expectEqual(@as(f32, 500), w);
    }
}

test "C API rewrites a PDF: protected, unprotected, and compressed in memory" {
    const tests = @import("core").testing;
    const src = tests.tmpPath("trapezist_capi_rewrite_src.pdf");
    const locked = tests.tmpPath("trapezist_capi_rewrite_locked.pdf");
    const open_again = tests.tmpPath("trapezist_capi_rewrite_open.pdf");
    try tests.writeBlankPdf(std.testing.io, src, 2);
    defer std.Io.Dir.deleteFileAbsolute(std.testing.io, src) catch {};
    defer std.Io.Dir.deleteFileAbsolute(std.testing.io, locked) catch {};
    defer std.Io.Dir.deleteFileAbsolute(std.testing.io, open_again) catch {};
    var err: [256]u8 = undefined;

    var to_locked: Dest = .{ .path = locked.ptr };
    try std.testing.expectEqual(Status.invalid_argument, tpz_rewrite(&fileSource(src.ptr, null), &to_locked, &.{ .compress = 9 }, &err, err.len));
    try std.testing.expectEqual(Status.invalid_argument, tpz_rewrite(&.{}, &to_locked, null, &err, err.len));
    const protect: RewriteOptions = .{ .password = 2, .user_password = "open", .owner_password = "own", .deny_copy = true };
    try std.testing.expectEqual(Status.ok, tpz_rewrite(&fileSource(src.ptr, null), &to_locked, &protect, &err, err.len));
    var doc: ?*Document = null;
    try std.testing.expectEqual(Status.needs_password, tpz_open(locked.ptr, null, &doc, null, 0));
    try std.testing.expectEqual(Status.ok, tpz_open(locked.ptr, "open", &doc, null, 0));
    tpz_close(doc);

    // Changing it takes the owner's password; the user's only reads
    var to_open: Dest = .{ .path = open_again.ptr };
    try std.testing.expectEqual(Status.save_failed, tpz_rewrite(&fileSource(locked.ptr, "open"), &to_open, &.{ .password = 1 }, &err, err.len));
    try std.testing.expect(std.mem.sliceTo(&err, 0).len > 0);
    try std.testing.expectEqual(Status.ok, tpz_rewrite(&fileSource(locked.ptr, "own"), &to_open, &.{ .password = 1 }, &err, err.len));
    try std.testing.expectEqual(Status.ok, tpz_open(open_again.ptr, null, &doc, null, 0));
    try std.testing.expectEqual(@as(i32, 2), tpz_page_count(doc.?));
    tpz_close(doc);

    // From and to memory, opened from what came back
    const bytes = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, src, std.testing.allocator, .unlimited);
    defer std.testing.allocator.free(bytes);
    var out: Dest = .{};
    try std.testing.expectEqual(Status.ok, tpz_rewrite(&bytesSource(bytes), &out, &.{ .compress = 3, .flatten_annots = true }, &err, err.len));
    try std.testing.expect(out.len > 0);
    try std.testing.expectEqual(Status.ok, tpz_open_memory(out.data, out.len, "application/pdf", null, &doc, null, 0));
    defer tpz_close(doc);
    try std.testing.expectEqual(@as(i32, 2), tpz_page_count(doc.?));
}

test "C API draws shapes, stamps a picture, and marks, applies and redacts at once" {
    const tests = @import("core").testing;
    const path = tests.tmpPath("trapezist_capi_shapes.pdf");
    try tests.writeBlankPdf(std.testing.io, path, 2);
    defer std.Io.Dir.deleteFileAbsolute(std.testing.io, path) catch {};
    var doc: ?*Document = null;
    try std.testing.expectEqual(Status.ok, tpz_open(path.ptr, null, &doc, null, 0));
    defer tpz_close(doc);
    const d = doc.?;
    const red: [3]f32 = .{ 1, 0, 0 };
    var id: i32 = 0;

    try std.testing.expectEqual(Status.ok, tpz_add_shape(d, 0, 0, 10, 10, 100, 100, &red, 2, &id));
    try std.testing.expect(id > 0);
    try std.testing.expectEqual(Status.ok, tpz_add_shape(d, 0, 2, 120, 120, 200, 180, &red, 3, &id));
    try std.testing.expectEqual(Status.invalid_argument, tpz_add_shape(d, 0, 7, 0, 0, 1, 1, &red, 2, &id));
    try std.testing.expectEqual(Status.invalid_argument, tpz_add_shape(d, 0, 1, 0, 0, 1, 1, &red, 0, &id));
    var list: ?[*]Annot = null;
    var n: i32 = 0;
    try std.testing.expectEqual(Status.ok, tpz_page_annots(d, 0, &list, &n));
    defer tpz_free(list);
    try std.testing.expectEqual(@as(i32, 2), n);
    try std.testing.expectEqual(@as(i32, 3), list.?[0].type);
    try std.testing.expectEqual(@as(i32, 5), list.?[1].type);

    // A 1×1 PNG
    const png = [_]u8{
        0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52,
        0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4,
        0x89, 0x00, 0x00, 0x00, 0x0D, 0x49, 0x44, 0x41, 0x54, 0x78, 0x9C, 0x63, 0xF8, 0xCF, 0xC0, 0xF0,
        0x1F, 0x00, 0x05, 0x00, 0x01, 0xFF, 0x89, 0x99, 0x3D, 0x1D, 0x00, 0x00, 0x00, 0x00, 0x49, 0x45,
        0x4E, 0x44, 0xAE, 0x42, 0x60, 0x82,
    };
    try std.testing.expectEqual(Status.ok, tpz_add_image_stamp_memory(d, 1, &png, png.len, 20, 20, 100, 100, &id));
    try std.testing.expect(id > 0);

    const box: Rect = .{ .x0 = 10, .y0 = 10, .x1 = 60, .y1 = 40 };
    try std.testing.expect(!tpz_has_redactions(d));
    try std.testing.expectEqual(Status.invalid_argument, tpz_add_redaction(d, 1, &[_]Rect{box}, 0, null, null, &id));
    try std.testing.expectEqual(Status.ok, tpz_add_redaction(d, 1, &[_]Rect{box}, 1, null, null, &id));
    try std.testing.expect(tpz_has_redactions(d));
    var pages: i32 = 0;
    try std.testing.expectEqual(Status.ok, tpz_apply_redactions(d, &pages));
    try std.testing.expectEqual(@as(i32, 1), pages);
    try std.testing.expect(!tpz_has_redactions(d));
    try std.testing.expectEqual(Status.ok, tpz_redact(d, 0, &[_]Rect{box}, 1, null, null));
    try std.testing.expectEqual(Status.ok, tpz_add_redaction(d, 1, &[_]Rect{box}, 1, &red, "REDACTED", &id));
    try std.testing.expectEqual(Status.ok, tpz_redact(d, 0, &[_]Rect{box}, 1, &red, ""));
}

test "C API crops pages in from the edges and back, writes metadata, and lists no layers" {
    const tests = @import("core").testing;
    const path = tests.tmpPath("trapezist_capi_crop.pdf");
    try tests.writeBlankPdf(std.testing.io, path, 2);
    defer std.Io.Dir.deleteFileAbsolute(std.testing.io, path) catch {};
    var doc: ?*Document = null;
    try std.testing.expectEqual(Status.ok, tpz_open(path.ptr, null, &doc, null, 0));
    defer tpz_close(doc);
    const d = doc.?;

    var w: f32 = 0;
    var h: f32 = 0;
    try std.testing.expectEqual(Status.ok, tpz_page_size(d, 1, &w, &h));
    const page = [_]i32{1};
    try std.testing.expectEqual(Status.invalid_argument, tpz_crop_pages(d, &page, 1, -1, false, false));
    try std.testing.expectEqual(Status.ok, tpz_crop_pages(d, &page, 1, 10, false, false));
    var cw: f32 = 0;
    var ch: f32 = 0;
    try std.testing.expectEqual(Status.ok, tpz_page_size(d, 1, &cw, &ch));
    try std.testing.expectApproxEqAbs(w - 20, cw, 0.01);
    try std.testing.expectApproxEqAbs(h - 20, ch, 0.01);
    var cropped: ?[*]bool = null;
    try std.testing.expectEqual(Status.ok, tpz_cropped_pages(d, &cropped));
    try std.testing.expect(!cropped.?[0] and cropped.?[1]);
    tpz_free(cropped);
    try std.testing.expectEqual(Status.ok, tpz_crop_pages(d, &page, 1, 0, false, false));
    try std.testing.expectEqual(Status.ok, tpz_page_size(d, 1, &cw, &ch));
    try std.testing.expectApproxEqAbs(w, cw, 0.01);

    try std.testing.expectEqual(Status.invalid_argument, tpz_set_metadata(d, "format", "x"));
    try std.testing.expectEqual(Status.ok, tpz_set_metadata(d, "info:Title", "Crops"));
    var buf: [64]u8 = undefined;
    try std.testing.expect(tpz_metadata(d, "info:Title", &buf, buf.len));
    try std.testing.expectEqualStrings("Crops", std.mem.sliceTo(&buf, 0));
    var seconds: i64 = 0;
    try std.testing.expect(!tpz_metadata_date(d, "info:ModDate", &seconds));
    try std.testing.expectEqual(Status.ok, tpz_set_metadata(d, "info:ModDate", "D:20240102030405+01'00'"));
    try std.testing.expect(tpz_metadata_date(d, "info:ModDate", &seconds));
    try std.testing.expectEqual(@as(i64, 1704164645 - 3600), seconds);

    var layers: ?[*]Layer = null;
    var n: i32 = -1;
    try std.testing.expectEqual(Status.ok, tpz_layers(d, &layers, &n));
    try std.testing.expectEqual(@as(i32, 0), n);
}

test "C API capabilities, metadata dates, blank page, numbering, polygon, caret, overlay, copy/paste, links" {
    const tests = @import("core").testing;
    const path = tests.tmpPath("trapezist_capi_m1_annots.pdf");
    try tests.writeBlankPdf(std.testing.io, path, 2);
    defer std.Io.Dir.deleteFileAbsolute(std.testing.io, path) catch {};

    try std.testing.expect(std.mem.span(tpz_version()).len > 0);
    _ = tpz_ocr_available();
    _ = tpz_signing_available();
    _ = tpz_recolor_available();
    var langs: ?[*][*:0]const u8 = null;
    var lang_count: i32 = -1;
    try std.testing.expectEqual(Status.ok, tpz_ocr_languages(&langs, &lang_count));
    tpz_free(@ptrCast(langs));

    var doc: ?*Document = null;
    try std.testing.expectEqual(Status.ok, tpz_open(path.ptr, null, &doc, null, 0));
    defer tpz_close(doc);
    const d = doc.?;

    try std.testing.expect(!tpz_needs_repair(d));
    var unres: bool = false;
    try std.testing.expectEqual(Status.ok, tpz_is_unrestricted(&fileSource(path.ptr, null), &unres));
    try std.testing.expect(unres);

    // Metadata date set and clear
    try std.testing.expectEqual(Status.ok, tpz_set_metadata_date(d, "info:CreationDate", false, 1704164645));
    var secs: i64 = 0;
    try std.testing.expect(tpz_metadata_date(d, "info:CreationDate", &secs));
    try std.testing.expectEqual(@as(i64, 1704164645), secs);
    try std.testing.expectEqual(Status.ok, tpz_set_metadata_date(d, "info:CreationDate", true, 0));
    try std.testing.expect(!tpz_metadata_date(d, "info:CreationDate", &secs));

    // Insert blank page
    try std.testing.expectEqual(Status.ok, tpz_insert_blank_page(d, 1, 595, 842));
    try std.testing.expectEqual(@as(i32, 3), tpz_page_count(d));

    // Page numbering + remove range
    try std.testing.expectEqual(Status.ok, tpz_set_page_numbering(d, 0, 2, "P-", 1)); // roman_lower
    try std.testing.expectEqual(Status.ok, tpz_set_page_numbering(d, 1, 0, "", 1)); // decimal from page 1
    var num: ?*PageNumbering = null;
    try std.testing.expectEqual(Status.ok, tpz_page_numbering(d, 1, &num));
    try std.testing.expect(num != null);
    try std.testing.expectEqual(@as(i32, 1), num.?.first_page);
    try std.testing.expectEqual(@as(i32, 0), num.?.style);
    tpz_free(num);
    try std.testing.expectEqual(Status.ok, tpz_remove_page_numbering(d, 1));
    try std.testing.expectEqual(Status.ok, tpz_page_numbering(d, 1, &num));
    try std.testing.expect(num != null);
    try std.testing.expectEqual(@as(i32, 0), num.?.first_page);
    try std.testing.expectEqual(@as(i32, 2), num.?.style);
    try std.testing.expectEqualStrings("P-", std.mem.span(num.?.prefix));
    tpz_free(num);

    // Polygon & Caret
    const blue = [3]f32{ 0, 0, 1 };
    const pts = [_]f32{ 10, 10, 100, 10, 55, 90 };
    var poly_id: i32 = 0;
    try std.testing.expectEqual(Status.ok, tpz_add_polygon(d, 0, &pts, 3, &blue, 2.0, &poly_id));
    try std.testing.expect(poly_id > 0);
    var caret_id: i32 = 0;
    try std.testing.expectEqual(Status.ok, tpz_add_caret(d, 0, 50, 50, 62, 62, &blue, "insert here", &caret_id));
    try std.testing.expect(caret_id > 0);

    // Stamp & replace stamp image
    const png = [_]u8{
        0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52,
        0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4,
        0x89, 0x00, 0x00, 0x00, 0x0D, 0x49, 0x44, 0x41, 0x54, 0x78, 0x9C, 0x63, 0xF8, 0xCF, 0xC0, 0xF0,
        0x1F, 0x00, 0x05, 0x00, 0x01, 0xFF, 0x89, 0x99, 0x3D, 0x1D, 0x00, 0x00, 0x00, 0x00, 0x49, 0x45,
        0x4E, 0x44, 0xAE, 0x42, 0x60, 0x82,
    };
    var stamp_id: i32 = 0;
    try std.testing.expectEqual(Status.ok, tpz_add_image_stamp_memory(d, 0, &png, png.len, 20, 200, 60, 60, &stamp_id));
    try std.testing.expectEqual(Status.ok, tpz_set_stamp_image_memory(d, 0, stamp_id, &png, png.len));

    // Redaction ex + overlay text & repeat
    const rbox = [_]Rect{.{ .x0 = 10, .y0 = 100, .x1 = 120, .y1 = 140 }};
    var red_id: i32 = 0;
    try std.testing.expectEqual(Status.ok, tpz_add_redaction_ex(d, 0, &rbox, 1, null, "SECRET", true, &red_id));
    try std.testing.expect(tpz_overlay_repeats(d, 0, red_id));
    var ov: ?[*:0]u8 = null;
    try std.testing.expectEqual(Status.ok, tpz_overlay_text(d, 0, red_id, &ov));
    try std.testing.expectEqualStrings("SECRET", std.mem.span(ov.?));
    tpz_free(ov);
    try std.testing.expectEqual(Status.ok, tpz_set_overlay_text(d, 0, red_id, "TOP"));
    try std.testing.expectEqual(Status.ok, tpz_set_overlay_repeat(d, 0, red_id, false));
    try std.testing.expect(!tpz_overlay_repeats(d, 0, red_id));

    // Copy & paste annotation
    var clip: ?[*]u8 = null;
    var clip_len: usize = 0;
    try std.testing.expectEqual(Status.ok, tpz_copy_annot(d, 0, caret_id, &clip, &clip_len));
    defer tpz_free(clip);
    try std.testing.expect(clip_len > 0);
    var pasted_id: i32 = 0;
    try std.testing.expectEqual(Status.ok, tpz_paste_annot(d, 1, clip, clip_len, true, 100, 100, &pasted_id));
    try std.testing.expect(pasted_id > 0);

    // Add link
    try std.testing.expectEqual(Status.ok, tpz_add_links(d, 0, &rbox, 1, "https://trapezist.app"));
    var links: ?[*]Link = null;
    var link_n: i32 = 0;
    try std.testing.expectEqual(Status.ok, tpz_page_links(d, 0, &links, &link_n));
    defer tpz_free(links);
    try std.testing.expectEqual(@as(i32, 1), link_n);
    try std.testing.expectEqualStrings("https://trapezist.app", std.mem.span(links.?[0].uri.?));

    // Render area PNG
    var area_png: ?[*]u8 = null;
    var area_len: usize = 0;
    try std.testing.expectEqual(Status.ok, tpz_render_area_png(d, 0, 0, 0, 100, 100, 1.0, &area_png, &area_len));
    defer tpz_free(area_png);
    try std.testing.expect(area_len > 8);
    try std.testing.expectEqualSlices(u8, "\x89PNG\r\n\x1a\n", area_png.?[0..8]);

    // Exporting plain text of a blank page produces empty output with a NULL pointer (safe for tpz_free)
    const blank_p = [_]i32{2};
    var empty_txt: Dest = .{ .len = 99 };
    try std.testing.expectEqual(Status.ok, tpz_export(d, 4, &blank_p, 1, 72, null, &empty_txt));
    try std.testing.expectEqual(@as(usize, 0), empty_txt.len);
    try std.testing.expect(empty_txt.data == null);
    tpz_free(empty_txt.data);
}

test "C API form fields, choice options, form data FDF/XFDF, fonts, attachments, signatures, OCR removal" {
    const tests = @import("core").testing;
    const path = tests.tmpPath("trapezist_capi_m1_forms.pdf");
    try tests.writeBlankPdf(std.testing.io, path, 1);
    defer std.Io.Dir.deleteFileAbsolute(std.testing.io, path) catch {};

    var doc: ?*Document = null;
    try std.testing.expectEqual(Status.ok, tpz_open(path.ptr, null, &doc, null, 0));
    defer tpz_close(doc);
    const d = doc.?;

    try std.testing.expect(!tpz_has_form_fields(d));
    var text_id: i32 = 0;
    var drop_id: i32 = 0;
    var sig_id: i32 = 0;
    try std.testing.expectEqual(Status.ok, tpz_add_field(d, 0, 0, 50, 50, 200, 75, 0, &text_id));
    try std.testing.expectEqual(Status.ok, tpz_add_field(d, 0, 3, 50, 100, 200, 125, 0, &drop_id));
    try std.testing.expectEqual(Status.ok, tpz_add_field(d, 0, 4, 50, 150, 200, 200, 0, &sig_id));
    try std.testing.expect(tpz_has_form_fields(d));

    // Verify widget type enum mapping (5 = CHOICE, 6 = SIGNATURE)
    var annots: ?[*]Annot = null;
    var annot_n: i32 = 0;
    try std.testing.expectEqual(Status.ok, tpz_page_annots(d, 0, &annots, &annot_n));
    defer tpz_free(annots);
    var saw_choice = false;
    var saw_sig = false;
    for (annots.?[0..@intCast(annot_n)]) |a| {
        if (a.id == drop_id) saw_choice = (a.widget == 5);
        if (a.id == sig_id) saw_sig = (a.widget == 6);
    }
    try std.testing.expect(saw_choice);
    try std.testing.expect(saw_sig);

    // Edit field props + choice options
    const opts = [_]ChoiceOption{
        .{ .label = "One", .export_value = "1" },
        .{ .label = "Two", .export_value = "2" },
    };
    const new_props: FieldProps = .{
        .name = "Pick",
        .tooltip = "Choose one",
        .value = "",
        .options = &opts,
        .option_count = 2,
        .read_only = false,
        .required = true,
        .multiline = false,
    };
    try std.testing.expectEqual(Status.ok, tpz_set_field_props(d, 0, drop_id, &new_props, true));
    var read_props: ?*FieldProps = null;
    try std.testing.expectEqual(Status.ok, tpz_field_props(d, 0, drop_id, &read_props));
    defer tpz_free(read_props);
    try std.testing.expectEqualStrings("Pick", std.mem.span(read_props.?.name));
    try std.testing.expect(read_props.?.required);
    try std.testing.expectEqual(@as(i32, 2), read_props.?.option_count);
    try std.testing.expectEqual(Status.ok, tpz_set_choice_value(d, 0, drop_id, "2"));
    try std.testing.expectEqual(Status.ok, tpz_set_text_widget_value(d, 0, text_id, "Alice"));

    // Form data FDF & XFDF export and import
    var xfdf: ?[*]u8 = null;
    var xfdf_len: usize = 0;
    try std.testing.expectEqual(Status.ok, tpz_export_form_data(d, 1, "test.pdf", &xfdf, &xfdf_len));
    defer tpz_free(xfdf);
    try std.testing.expect(std.mem.find(u8, xfdf.?[0..xfdf_len], "Alice") != null);

    var fdf: ?[*]u8 = null;
    var fdf_len: usize = 0;
    try std.testing.expectEqual(Status.ok, tpz_export_form_data(d, 0, "test.pdf", &fdf, &fdf_len));
    defer tpz_free(fdf);
    try std.testing.expect(std.mem.startsWith(u8, fdf.?[0..fdf_len], "%FDF-"));

    try std.testing.expectEqual(Status.ok, tpz_set_text_widget_value(d, 0, text_id, "Bob"));
    var filled: i32 = 0;
    try std.testing.expectEqual(Status.ok, tpz_import_form_data(d, xfdf, xfdf_len, &filled));
    try std.testing.expect(filled >= 1);

    // Attachments (document-level & page-level icon)
    const payload = "hello attachment";
    try std.testing.expectEqual(Status.ok, tpz_add_attachment(d, "readme.txt", payload.ptr, payload.len));
    var icon_id: i32 = 0;
    try std.testing.expectEqual(Status.ok, tpz_add_attachment_icon(d, 0, 300, 300, "pin.txt", payload.ptr, payload.len, &icon_id));
    try std.testing.expect(icon_id > 0);
    var atts: ?[*]Attachment = null;
    var att_n: i32 = 0;
    try std.testing.expectEqual(Status.ok, tpz_attachments(d, &atts, &att_n));
    defer tpz_free(atts);
    try std.testing.expectEqual(@as(i32, 2), att_n);
    var att_bytes: ?[*]u8 = null;
    var att_len: usize = 0;
    try std.testing.expectEqual(Status.ok, tpz_attachment_data(d, -1, 0, &att_bytes, &att_len));
    defer tpz_free(att_bytes);
    try std.testing.expectEqualStrings(payload, att_bytes.?[0..att_len]);
    try std.testing.expectEqual(Status.ok, tpz_remove_attachment(d, -1, 0));

    // Fonts & signatures & OCR text removal
    var fonts: ?[*]FontInfo = null;
    var font_n: i32 = 0;
    try std.testing.expectEqual(Status.ok, tpz_fonts(d, &fonts, &font_n));
    tpz_free(fonts);
    var sigs: ?[*]Signature = null;
    var sig_n: i32 = -1;
    try std.testing.expectEqual(Status.ok, tpz_signatures(d, &sigs, &sig_n));
    try std.testing.expectEqual(@as(i32, 0), sig_n);
    tpz_free(sigs);
    try std.testing.expect(!tpz_has_recognized_text(d));
    var removed: i32 = -1;
    try std.testing.expectEqual(Status.ok, tpz_remove_recognized_text(d, null, 0, &removed));
    try std.testing.expectEqual(@as(i32, 0), removed);
}

test "C API recognizes text with progress, and a stopped task adds nothing" {
    if (!tpz_ocr_available()) return error.SkipZigTest;
    const tests = @import("core").testing;
    const path = tests.tmpPath("trapezist_capi_ocr_task.pdf");
    try tests.writeBlankPdf(std.testing.io, path, 2);
    defer std.Io.Dir.deleteFileAbsolute(std.testing.io, path) catch {};
    var doc: ?*Document = null;
    try std.testing.expectEqual(Status.ok, tpz_open(path.ptr, null, &doc, null, 0));
    defer tpz_close(doc);
    const d = doc.?;

    const task = tpz_task_new().?;
    defer tpz_task_free(task);
    var done: i32 = -1;
    var total: i32 = -1;
    tpz_task_progress(task, &done, &total);
    try std.testing.expectEqual(@as(i32, 0), done);
    try std.testing.expectEqual(@as(i32, 0), total);

    // Blank pages: both read, nothing found
    var recognized: i32 = -1;
    try std.testing.expectEqual(Status.ok, tpz_recognize_pages(d, null, 0, "eng", false, task, &recognized));
    try std.testing.expectEqual(@as(i32, 0), recognized);
    tpz_task_progress(task, &done, &total);
    try std.testing.expectEqual(@as(i32, 2), done);
    try std.testing.expectEqual(@as(i32, 2), total);

    tpz_task_stop(task);
    try std.testing.expectEqual(Status.ok, tpz_recognize_pages(d, null, 0, "eng", false, task, &recognized));
    try std.testing.expectEqual(@as(i32, 0), recognized);
    tpz_task_progress(task, &done, &total);
    try std.testing.expectEqual(@as(i32, 0), done);
    try std.testing.expectEqual(@as(i32, 2), total);
    try std.testing.expect(!tpz_has_recognized_text(d));
}

test "C API lists signatures unchecked at once, then checks them from the file" {
    if (comptime !signing.available) return error.SkipZigTest;
    const tests = @import("core").testing;
    const io_ = std.testing.io;
    const path = tests.tmpPath("trapezist_capi_sig_list.pdf");
    const signed = tests.tmpPath("trapezist_capi_sig_list_signed.pdf");
    defer for ([_][:0]const u8{ path, signed }) |p| std.Io.Dir.deleteFileAbsolute(io_, p) catch {};
    try tests.writeBlankPdf(io_, path, 1);
    const leaf = try signing.TestPki.issue("Test Signer", null, "critical,digitalSignature,nonRepudiation", false);
    defer leaf.deinit();
    const p12 = try signing.TestPki.p12(leaf, &.{}, "secret", 0, true);
    defer std.testing.allocator.free(p12);
    var err: [256]u8 = @splat(0);
    try std.testing.expectEqual(Status.ok, tpz_sign_document(path.ptr, null, p12.ptr, p12.len, "secret", "Approval", "", signed.ptr, &err, err.len));

    var doc: ?*Document = null;
    try std.testing.expectEqual(Status.ok, tpz_open(signed.ptr, null, &doc, null, 0));
    defer tpz_close(doc);
    var listed: ?[*]Signature = null;
    var listed_n: i32 = 0;
    try std.testing.expectEqual(Status.ok, tpz_list_signatures(doc.?, &listed, &listed_n));
    defer tpz_free(listed);
    try std.testing.expectEqual(@as(i32, 1), listed_n);
    try std.testing.expectEqual(SignatureVerdict.unchecked, listed.?[0].verdict);
    try std.testing.expectEqual(SignatureSeverity.none, listed.?[0].severity);
    try std.testing.expectEqual(SignatureChange.unchanged, listed.?[0].changed);
    try std.testing.expectEqualStrings("Test Signer", std.mem.span(listed.?[0].signer));
    try std.testing.expectEqualStrings("Approval", std.mem.span(listed.?[0].reason));
    try std.testing.expect(listed.?[0].removable);

    var checked: ?[*]Signature = null;
    var checked_n: i32 = 0;
    try std.testing.expectEqual(Status.ok, tpz_check_signatures(signed.ptr, null, &checked, &checked_n));
    defer tpz_free(checked);
    try std.testing.expectEqual(listed_n, checked_n);
    // Intact, by a certificate that issued itself
    try std.testing.expectEqual(SignatureVerdict.self_signed, checked.?[0].verdict);
    try std.testing.expectEqual(SignatureSeverity.warning, checked.?[0].severity);
    try std.testing.expect(std.mem.span(checked.?[0].issuer).len > 0);
    try std.testing.expectEqual(SignatureTimestamp.none, checked.?[0].timestamp);
    try std.testing.expectEqual(SignatureRevocation.none, checked.?[0].revocation);
    try std.testing.expectEqual(SignatureChange.unchanged, checked.?[0].changed);
    try std.testing.expectEqual(listed.?[0].obj_num, checked.?[0].obj_num);
    try std.testing.expectEqual(listed.?[0].removable, checked.?[0].removable);

    try std.testing.expectEqual(Status.invalid_argument, tpz_check_signatures(null, null, &checked, &checked_n));
}

test "C API lists the document's fonts by family, and sets words in one" {
    const tests = @import("core").testing;
    const path = tests.tmpPath("trapezist_capi_document_fonts.pdf");
    defer std.Io.Dir.deleteFileAbsolute(std.testing.io, path) catch {};
    const content = "BT /F1 12 Tf 72 700 Td (Hello) Tj ET BT /F2 12 Tf 72 600 Td (Times) Tj ET";
    try tests.writePdf(std.testing.io, path, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Contents 4 0 R /Resources << /Font << /F1 5 0 R /F2 6 0 R >> >> >>",
        std.fmt.comptimePrint("<< /Length {d} >> stream\n{s}\nendstream", .{ content.len, content }),
        "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>",
        "<< /Type /Font /Subtype /Type1 /BaseFont /ABCDEF+NimbusRomNo9L-Regu /Encoding /WinAnsiEncoding >>",
    });
    var doc: ?*Document = null;
    try std.testing.expectEqual(Status.ok, tpz_open(path.ptr, null, &doc, null, 0));
    defer tpz_close(doc);
    const d = doc.?;

    var families: ?[*]DocumentFamily = null;
    var n: i32 = 0;
    try std.testing.expectEqual(Status.ok, tpz_document_families(d, &families, &n));
    defer tpz_free(families);
    try std.testing.expectEqual(@as(i32, 2), n);
    const helvetica = families.?[0];
    try std.testing.expectEqualStrings("Helvetica", std.mem.span(helvetica.name));
    try std.testing.expectEqual(@as(i32, 1), helvetica.n_faces);
    try std.testing.expectEqual(@as(i32, 5), helvetica.faces[0].id);
    const times = families.?[1];
    try std.testing.expectEqualStrings("Times", std.mem.span(times.name));
    try std.testing.expectEqual(@as(i32, @backingInt(Document.FreeTextFont.serif)), times.family);
    try std.testing.expectEqual(@as(i32, 6), times.faces[0].id);
    // Without the subset's prefix, by the standard font it clones
    try std.testing.expectEqualStrings("NimbusRomNo9L-Regu", std.mem.span(times.faces[0].name));
    // Not embedded: no program to show
    var file: ?[*]u8 = null;
    var len: usize = 0;
    try std.testing.expectEqual(Status.ok, tpz_document_font_file(d, 6, &file, &len));
    try std.testing.expect(file == null and len == 0);

    var tb: ?*TextBlock = null;
    try std.testing.expectEqual(Status.ok, tpz_text_block_at(d, 0, 80, 88, &tb));
    defer tpz_free(tb);
    const b = tb.?;
    try std.testing.expectEqual(@as(i32, 5), b.runs[0].document_font);
    try std.testing.expectEqualStrings("Helvetica", std.mem.span(b.runs[0].family_name.?));

    // "Hello" in the document's Times
    const run: StyleRun = .{ .start = 0, .len = 5, .family = -1, .family_name = null, .size = 0, .rgb = .{ 0, 0, 0 }, .highlight = .{ 0, 0, 0 }, .bold = -1, .italic = -1, .underline = -1, .strikethrough = -1, .has_rgb = false, .has_highlight = -1, .document_font = 6 };
    try std.testing.expectEqual(Status.ok, tpz_replace_text(d, 0, &b.band, "Hello", b.origin_x, b.origin_y, null, -1, 0, @ptrCast(&run), 1, b.recognized, null));
    var again: ?*TextBlock = null;
    try std.testing.expectEqual(Status.ok, tpz_text_block_at(d, 0, 80, 88, &again));
    defer tpz_free(again);
    try std.testing.expectEqual(@as(i32, 6), again.?.runs[0].document_font);
    try std.testing.expectEqualStrings("Times", std.mem.span(again.?.runs[0].family_name.?));
}

test "C API text block reports its family and colour, kept when retyped" {
    const tests = @import("core").testing;
    const path = tests.tmpPath("trapezist_capi_text_family.pdf");
    defer std.Io.Dir.deleteFileAbsolute(std.testing.io, path) catch {};
    // A dark red line in Times
    const content = "BT 0.6 0 0 rg /F1 12 Tf 72 700 Td (Set in Times Roman) Tj ET";
    try tests.writePdf(std.testing.io, path, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Contents 4 0 R /Resources << /Font << /F1 5 0 R >> >> >>",
        std.fmt.comptimePrint("<< /Length {d} >> stream\n{s}\nendstream", .{ content.len, content }),
        "<< /Type /Font /Subtype /Type1 /BaseFont /Times-Roman /Encoding /WinAnsiEncoding >>",
    });
    var doc: ?*Document = null;
    try std.testing.expectEqual(Status.ok, tpz_open(path.ptr, null, &doc, null, 0));
    defer tpz_close(doc);
    const d = doc.?;

    var tb: ?*TextBlock = null;
    try std.testing.expectEqual(Status.ok, tpz_text_block_at(d, 0, 100, 88, &tb));
    defer tpz_free(tb);
    const b = tb.?;
    try std.testing.expectEqual(@as(i32, @backingInt(Document.FreeTextFont.serif)), b.family);
    try std.testing.expect(!b.bold and !b.italic);
    try std.testing.expectApproxEqAbs(@as(f32, 0.6), b.rgb[0], 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 0), b.rgb[1], 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 0), b.rgb[2], 0.01);

    try std.testing.expectEqual(@as(i32, 1), b.n_runs);
    try std.testing.expectEqual(@as(i32, @intCast(std.mem.span(b.text).len)), b.runs[0].len);
    try std.testing.expectEqual(@as(i8, 0), b.runs[0].bold);

    // No font, size or colour given: still Times, still red; "Times" bold
    var bold_run: StyleRun = .{ .start = 9, .len = 5, .family = -1, .family_name = null, .size = 0, .rgb = .{ 0, 0, 0 }, .highlight = .{ 0, 0, 0 }, .bold = 1, .italic = -1, .underline = -1, .strikethrough = -1, .has_rgb = false, .has_highlight = -1, .document_font = 0 };
    try std.testing.expectEqual(Status.ok, tpz_replace_text(d, 0, &b.band, "Still in Times Roman", b.origin_x, b.origin_y, null, -1, 0, @ptrCast(&bold_run), 1, b.recognized, null));
    var kept: ?*TextBlock = null;
    try std.testing.expectEqual(Status.ok, tpz_text_block_at(d, 0, 100, 88, &kept));
    defer tpz_free(kept);
    try std.testing.expectEqualStrings("Still in Times Roman", std.mem.span(kept.?.text));
    try std.testing.expectEqual(@as(i32, 3), kept.?.n_runs);
    try std.testing.expectEqual(@as(i32, 9), kept.?.runs[1].start);
    try std.testing.expectEqual(@as(i8, 1), kept.?.runs[1].bold);
    // A run past the text is refused
    bold_run.len = 50;
    try std.testing.expectEqual(Status.invalid_argument, tpz_replace_text(d, 0, &kept.?.band, "Short", kept.?.origin_x, kept.?.origin_y, null, -1, 0, @ptrCast(&bold_run), 1, false, null));
    try std.testing.expectEqual(b.family, kept.?.family);
    try std.testing.expectApproxEqAbs(b.rgb[0], kept.?.rgb[0], 0.01);

    // A family chosen for all of it replaces it
    const sans_run: StyleRun = .{ .start = 0, .len = 16, .family = @backingInt(Document.FreeTextFont.sans), .family_name = null, .size = 0, .rgb = .{ 0, 0, 0 }, .highlight = .{ 0, 0, 0 }, .bold = -1, .italic = -1, .underline = -1, .strikethrough = -1, .has_rgb = false, .has_highlight = -1, .document_font = 0 };
    try std.testing.expectEqual(Status.ok, tpz_replace_text(d, 0, &kept.?.band, "Now in Helvetica", kept.?.origin_x, kept.?.origin_y, null, -1, 0, @ptrCast(&sans_run), 1, false, null));
    var sans: ?*TextBlock = null;
    try std.testing.expectEqual(Status.ok, tpz_text_block_at(d, 0, 100, 88, &sans));
    defer tpz_free(sans);
    try std.testing.expectEqual(@as(i32, @backingInt(Document.FreeTextFont.sans)), sans.?.family);
}

test "C API tells no run would add a font whole for fonts it subsets or hasn't" {
    const tests = @import("core").testing;
    const path = tests.tmpPath("trapezist_capi_whole_font.pdf");
    defer std.Io.Dir.deleteFileAbsolute(std.testing.io, path) catch {};
    try tests.writeBlankPdf(std.testing.io, path, 1);
    var doc: ?*Document = null;
    try std.testing.expectEqual(Status.ok, tpz_open(path.ptr, null, &doc, null, 0));
    defer tpz_close(doc);
    const d = doc.?;

    var look = std.mem.zeroes(StyleRun);
    look.len = 5;
    look.family = -1;
    look.family_name = "No Such Family";
    look.bold = -1;
    look.italic = -1;
    look.underline = -1;
    look.strikethrough = -1;
    look.has_highlight = -1;
    var run: i32 = 0;
    var bytes: i64 = 1;
    try std.testing.expectEqual(Status.ok, tpz_retype_whole_font(d, "Hello", @ptrCast(&look), 1, &run, &bytes));
    try std.testing.expectEqual(@as(i32, -1), run);
    try std.testing.expectEqual(@as(i64, 0), bytes);
    try std.testing.expectEqual(Status.ok, tpz_retype_whole_font(d, "Hello", null, 0, &run, &bytes));
    try std.testing.expectEqual(@as(i32, -1), run);
    look.len = 6;
    try std.testing.expectEqual(Status.invalid_argument, tpz_retype_whole_font(d, "Hello", @ptrCast(&look), 1, &run, &bytes));
}

test "C API retypes a paragraph wrapping as it did" {
    const tests = @import("core").testing;
    const path = tests.tmpPath("trapezist_capi_paragraph.pdf");
    defer std.Io.Dir.deleteFileAbsolute(std.testing.io, path) catch {};
    // A ragged 10 pt paragraph on baselines 12 pt apart, and a line at 152 under it
    const content = "BT /F1 10 Tf 12 TL 72 700 Td (The quick brown fox jumps over) Tj T* (the lazy dog, and then it runs) Tj T* (away into the woodland.) Tj ET " ++
        "BT /F1 10 Tf 72 640 Td (Under it.) Tj ET";
    try tests.writePdf(std.testing.io, path, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Contents 4 0 R /Resources << /Font << /F1 5 0 R >> >> >>",
        std.fmt.comptimePrint("<< /Length {d} >> stream\n{s}\nendstream", .{ content.len, content }),
        "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>",
    });
    var doc: ?*Document = null;
    try std.testing.expectEqual(Status.ok, tpz_open(path.ptr, null, &doc, null, 0));
    defer tpz_close(doc);
    const d = doc.?;

    // Baselines at y = 92, 104 and 116; tapped on the second
    var tb: ?*TextBlock = null;
    try std.testing.expectEqual(Status.ok, tpz_text_block_at(d, 0, 80, 102, &tb));
    defer tpz_free(tb);
    const b = tb.?;
    try std.testing.expect(b.wrapped);
    try std.testing.expectApproxEqAbs(@as(f32, 12), b.wrap.pitch, 0.1);
    try std.testing.expectEqual(@as(i32, 0), b.wrap.alignment);
    // Only these lines' band is erased, not the block's whole box
    try std.testing.expect(b.band.y0 > b.y0 and b.band.y1 < b.y1);

    // Longer, it takes another line, each within the paragraph's width
    const longer = "The quick brown fox jumps over the lazy dog, and then it runs far, far away, over the hills and through the fields, into the deep and dark woodland.";
    var overflows = true;
    try std.testing.expectEqual(Status.ok, tpz_replace_text(d, 0, &b.band, longer, b.origin_x, b.origin_y, &b.wrap, -1, 0, null, 0, b.recognized, &overflows));
    try std.testing.expect(!overflows);
    var again: ?*TextBlock = null;
    try std.testing.expectEqual(Status.ok, tpz_text_block_at(d, 0, 80, 92, &again));
    defer tpz_free(again);
    const a = again.?;
    try std.testing.expectEqualStrings(longer, std.mem.span(a.text));
    try std.testing.expect(a.wrapped);
    try std.testing.expect(a.y1 > b.y1 + 6);
    try std.testing.expect(a.x1 <= b.wrap.right + 0.5);
    // The line under it pushed down as far as the paragraph grew
    const push = a.y1 - b.y1;
    var under: ?*TextBlock = null;
    try std.testing.expectEqual(Status.ok, tpz_text_block_at(d, 0, 80, 150 + push, &under));
    defer tpz_free(under);
    try std.testing.expectEqualStrings("Under it.", std.mem.span((under orelse return error.TestUnexpectedResult).text));
    try std.testing.expectApproxEqAbs(152 + push, under.?.origin_y, 0.5);

    // An alignment that isn't one is refused
    var bad = b.wrap;
    bad.alignment = 7;
    try std.testing.expectEqual(Status.invalid_argument, tpz_replace_text(d, 0, &b.band, "x", b.origin_x, b.origin_y, &bad, -1, 0, null, 0, false, null));
}

test "C API rewrite_ex, merge, split, export, compare, text edit" {
    const tests = @import("core").testing;
    const p1 = tests.tmpPath("trapezist_capi_m1_v1.pdf");
    const p2 = tests.tmpPath("trapezist_capi_m1_v2.pdf");
    const merged_path = tests.tmpPath("trapezist_capi_m1_merged.pdf");
    const split_path = tests.tmpPath("trapezist_capi_m1_split.pdf");
    const report_path = tests.tmpPath("trapezist_capi_m1_report.pdf");
    const rw_path = tests.tmpPath("trapezist_capi_m1_rw.pdf");
    const txt_path = tests.tmpPath("trapezist_capi_m1_export.txt");
    defer for ([_][:0]const u8{ p1, p2, merged_path, split_path, report_path, rw_path, txt_path }) |p| {
        std.Io.Dir.deleteFileAbsolute(std.testing.io, p) catch {};
    };

    const t1 = "BT /F1 14 Tf 72 700 Td (Hello original world) Tj ET";
    const t2 = "BT /F1 14 Tf 72 700 Td (Hello revised world) Tj ET";
    inline for (.{ .{ p1, t1 }, .{ p2, t2 } }) |pair| {
        try tests.writePdf(std.testing.io, pair[0], &.{
            "<< /Type /Catalog /Pages 2 0 R >>",
            "<< /Type /Pages /Kids [ 3 0 R 4 0 R ] /Count 2 >>",
            "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Resources << /Font << /F1 6 0 R >> >> /Contents 5 0 R >>",
            "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Resources << /Font << /F1 6 0 R >> >> /Contents 5 0 R >>",
            std.fmt.comptimePrint("<< /Length {d} >> stream\n{s}\nendstream", .{ pair[1].len, pair[1] }),
            "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
        });
    }

    const b1 = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, p1, std.testing.allocator, .unlimited);
    defer std.testing.allocator.free(b1);
    const b2 = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, p2, std.testing.allocator, .unlimited);
    defer std.testing.allocator.free(b2);

    // Merge (file + memory)
    var err: [256]u8 = undefined;
    const files = [_]Source{ fileSource(p1.ptr, null), fileSource(p2.ptr, null) };
    var to_merged: Dest = .{ .path = merged_path.ptr };
    try std.testing.expectEqual(Status.ok, tpz_merge(&files, 2, &to_merged, &err, err.len));
    var pc: i32 = 0;
    try std.testing.expectEqual(Status.ok, tpz_file_page_count(&fileSource(merged_path.ptr, null), &pc, &err, err.len));
    try std.testing.expectEqual(@as(i32, 4), pc);

    // A file and bytes together, into memory
    const mixed = [_]Source{ fileSource(p1.ptr, null), bytesSource(b2) };
    var merged_mem: Dest = .{};
    try std.testing.expectEqual(Status.ok, tpz_merge(&mixed, 2, &merged_mem, &err, err.len));
    defer tpz_free(merged_mem.data);
    const merged = merged_mem.data.?[0..merged_mem.len];
    try std.testing.expectEqual(Status.ok, tpz_file_page_count(&bytesSource(merged), &pc, &err, err.len));
    try std.testing.expectEqual(@as(i32, 4), pc);
    const no_source = [_]Source{ fileSource(p1.ptr, null), .{} };
    try std.testing.expectEqual(Status.invalid_argument, tpz_merge(&no_source, 2, &merged_mem, &err, err.len));

    // Split (file + memory): opened once, any number of parts
    const split_idx = [_]i32{ 0, 2 };
    var split: ?*Split = null;
    try std.testing.expectEqual(Status.ok, tpz_split_open(&fileSource(merged_path.ptr, null), &split, &err, err.len));
    try std.testing.expectEqual(@as(i32, 4), tpz_split_page_count(split));
    var to_split: Dest = .{ .path = split_path.ptr };
    try std.testing.expectEqual(Status.ok, tpz_split_part(split, &split_idx, 2, &to_split, &err, err.len));
    try std.testing.expectEqual(Status.ok, tpz_file_page_count(&fileSource(split_path.ptr, null), &pc, &err, err.len));
    try std.testing.expectEqual(@as(i32, 2), pc);
    const past = [_]i32{4};
    try std.testing.expectEqual(Status.out_of_range, tpz_split_part(split, &past, 1, &to_split, &err, err.len));
    tpz_split_close(split);

    try std.testing.expectEqual(Status.ok, tpz_split_open(&bytesSource(merged), &split, &err, err.len));
    defer tpz_split_close(split);
    for ([_][]const i32{ &split_idx, &.{3} }) |part| {
        var split_mem: Dest = .{};
        try std.testing.expectEqual(Status.ok, tpz_split_part(split, part.ptr, @intCast(part.len), &split_mem, &err, err.len));
        defer tpz_free(split_mem.data);
        try std.testing.expectEqual(Status.ok, tpz_file_page_count(&bytesSource(split_mem.data.?[0..split_mem.len]), &pc, &err, err.len));
        try std.testing.expectEqual(@as(i32, @intCast(part.len)), pc);
    }
    var none: ?*Split = null;
    try std.testing.expectEqual(Status.open_failed, tpz_split_open(&bytesSource("junk"), &none, &err, err.len));
    try std.testing.expect(none == null);

    // RewriteEx: N-up (2-up turns 2 pages into 1), Cut (half turns 2 pages into 4), Poster, Watermark, Bates, Custom compress
    var nup_out: Dest = .{};
    const nup_opts: RewriteExOptions = .{ .has_n_up = true, .n_up_per_sheet = 2, .n_up_borders = true };
    try std.testing.expectEqual(Status.ok, tpz_rewrite_ex(&bytesSource(b1), &nup_out, &nup_opts, &err, err.len));
    defer tpz_free(nup_out.data);
    try std.testing.expectEqual(Status.ok, tpz_file_page_count(&bytesSource(nup_out.data.?[0..nup_out.len]), &pc, &err, err.len));
    try std.testing.expectEqual(@as(i32, 1), pc);

    const cut_opts: RewriteExOptions = .{ .has_cut = true, .cut_cols = 2, .cut_rows = 2 };
    var to_rw: Dest = .{ .path = rw_path.ptr };
    try std.testing.expectEqual(Status.ok, tpz_rewrite_ex(&fileSource(p1.ptr, null), &to_rw, &cut_opts, &err, err.len));
    try std.testing.expectEqual(Status.ok, tpz_file_page_count(&fileSource(rw_path.ptr, null), &pc, &err, err.len));
    try std.testing.expectEqual(@as(i32, 8), pc);

    var poster_out: Dest = .{};
    const poster_opts: RewriteExOptions = .{ .has_poster = true, .poster_scale = 2.0, .poster_marks = true };
    try std.testing.expectEqual(Status.ok, tpz_rewrite_ex(&bytesSource(b1), &poster_out, &poster_opts, &err, err.len));
    defer tpz_free(poster_out.data);
    try std.testing.expectEqual(Status.ok, tpz_file_page_count(&bytesSource(poster_out.data.?[0..poster_out.len]), &pc, &err, err.len));
    try std.testing.expect(pc >= 4);

    var mark_out: Dest = .{};
    const bates_opts: RewriteExOptions = .{
        .has_mark = true,
        .mark_text = "EX-",
        .is_bates = true,
        .bates_start = 1,
        .bates_digits = 4,
        .mark_placement = 7,
        .mark_size = 12,
        .mark_opacity = 0.8,
        .has_custom_compress = true,
        .garbage = 3,
    };
    try std.testing.expectEqual(Status.ok, tpz_rewrite_ex(&bytesSource(b1), &mark_out, &bates_opts, &err, err.len));
    defer tpz_free(mark_out.data);
    try std.testing.expect(mark_out.len > 0);

    // Compare analyze & report (file + memory), the report from the analysis
    var cmp: ?*Comparison = null;
    try std.testing.expectEqual(Status.ok, tpz_compare_analyze(&fileSource(p1.ptr, null), &fileSource(p2.ptr, null), &cmp, &err, err.len));
    defer tpz_comparison_free(cmp);
    var cmp_res: ?*CompareResult = null;
    try std.testing.expectEqual(Status.ok, tpz_comparison_result(cmp, &cmp_res));
    defer tpz_free(cmp_res);
    try std.testing.expect(cmp_res.?.replaced >= 1);
    try std.testing.expect(cmp_res.?.change_count >= 1);
    var to_report: Dest = .{ .path = report_path.ptr };
    try std.testing.expectEqual(Status.ok, tpz_comparison_write_report(cmp, null, null, &to_report, &err, err.len));
    try std.testing.expectEqual(Status.invalid_argument, tpz_comparison_write_report(cmp, null, null, null, &err, err.len));
    // Titled with the files' names
    {
        var report: ?*Document = null;
        try std.testing.expectEqual(Status.ok, tpz_open(report_path.ptr, null, &report, null, 0));
        defer tpz_close(report);
        var title: [256]u8 = undefined;
        try std.testing.expect(tpz_metadata(report.?, "info:Title", &title, title.len));
        const t = std.mem.sliceTo(&title, 0);
        try std.testing.expect(std.mem.find(u8, t, "trapezist_capi_m1_v1.pdf") != null);
        try std.testing.expect(std.mem.find(u8, t, "trapezist_capi_m1_v2.pdf") != null);
    }

    var cmp_mem: ?*Comparison = null;
    try std.testing.expectEqual(Status.ok, tpz_compare_analyze(&bytesSource(b1), &bytesSource(b2), &cmp_mem, &err, err.len));
    defer tpz_comparison_free(cmp_mem);
    var cmp_mem_res: ?*CompareResult = null;
    try std.testing.expectEqual(Status.ok, tpz_comparison_result(cmp_mem, &cmp_mem_res));
    defer tpz_free(cmp_mem_res);
    try std.testing.expectEqual(cmp_res.?.replaced, cmp_mem_res.?.replaced);

    var rep_mem: Dest = .{};
    try std.testing.expectEqual(Status.ok, tpz_comparison_write_report(cmp_mem, "v1.pdf", "v2.pdf", &rep_mem, &err, err.len));
    defer tpz_free(rep_mem.data);
    try std.testing.expect(rep_mem.len > 0);
    // Written again from the same analysis
    var rep_again: Dest = .{};
    try std.testing.expectEqual(Status.ok, tpz_comparison_write_report(cmp_mem, "v1.pdf", "v2.pdf", &rep_again, &err, err.len));
    defer tpz_free(rep_again.data);
    try std.testing.expect(rep_again.len > 0);

    // Open doc: Export (text, html, png, svg) + Text block edit
    var doc: ?*Document = null;
    try std.testing.expectEqual(Status.ok, tpz_open(p1.ptr, null, &doc, null, 0));
    defer tpz_close(doc);
    const d = doc.?;

    var to_txt: Dest = .{ .path = txt_path.ptr };
    try std.testing.expectEqual(Status.ok, tpz_export(d, 4, null, 0, 150, null, &to_txt));
    var exp_txt: Dest = .{};
    try std.testing.expectEqual(Status.ok, tpz_export(d, 4, null, 0, 150, null, &exp_txt));
    defer tpz_free(exp_txt.data);
    try std.testing.expect(std.mem.find(u8, exp_txt.data.?[0..exp_txt.len], "original") != null);

    const p0 = [_]i32{0};
    var exp_png: Dest = .{};
    try std.testing.expectEqual(Status.ok, tpz_export(d, 1, &p0, 1, 72, null, &exp_png));
    defer tpz_free(exp_png.data);
    try std.testing.expectEqualSlices(u8, "\x89PNG\r\n\x1a\n", exp_png.data.?[0..8]);

    var exp_svg: Dest = .{};
    try std.testing.expectEqual(Status.ok, tpz_export(d, 2, &p0, 1, 72, null, &exp_svg));
    defer tpz_free(exp_svg.data);
    try std.testing.expect(std.mem.find(u8, exp_svg.data.?[0..exp_svg.len], "<svg") != null);

    // Text block at & replace text
    var tb: ?*TextBlock = null;
    try std.testing.expectEqual(Status.ok, tpz_text_block_at(d, 0, 90, 88, &tb));
    try std.testing.expect(tb != null);
    try std.testing.expect(std.mem.find(u8, std.mem.span(tb.?.text), "original") != null);
    try std.testing.expect(!tb.?.wrapped);
    try std.testing.expectEqual(Status.ok, tpz_replace_text(d, 0, &tb.?.band, "Hello edited world", tb.?.origin_x, tb.?.origin_y, null, -1, 0, null, 0, tb.?.recognized, null));
    tpz_free(tb);

    var matches: ?[*]SearchMatch = null;
    var match_n: i32 = 0;
    try std.testing.expectEqual(Status.ok, tpz_search_page(d, 0, "edited", 0, &matches, &match_n));
    defer tpz_free(matches);
    try std.testing.expectEqual(@as(i32, 1), match_n);
}
