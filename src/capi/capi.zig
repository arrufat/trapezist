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
    book_font: i32 = 0,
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
    const p = path orelse return .invalid_argument;
    return open(.{ .path = std.mem.span(p) }, options, out_doc, err_buf, err_len);
}

/// Takes `data`, from malloc, in every case
export fn tpz_open_memory(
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
    const pw: ?[:0]const u8 = if (o.password) |s| std.mem.span(s) else null;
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

/// A date's metadata, such as "info:CreationDate", in seconds since 1970; false if absent
/// or not a PDF date
export fn tpz_metadata_date(doc: *Document, key: [*:0]const u8, seconds: *i64) bool {
    seconds.* = doc.date(key) orelse return false;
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
    const pix = doc.renderPageTransient(ctx, i, @intCast(width), @intCast(height), dark) orelse return .render_failed;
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

export fn tpz_can_save_incrementally(doc: *Document) bool {
    return doc.canSaveIncrementally();
}

/// Incremental saves append to the original file; `path` must then be the opened file
export fn tpz_save(doc: *Document, path: ?[*:0]const u8, incremental: bool) Status {
    const p = path orelse return .invalid_argument;
    doc.save(std.mem.span(p), incremental) catch return .save_failed;
    return .ok;
}

/// `out` is for `tpz_free`
export fn tpz_save_memory(doc: *Document, incremental: bool, out: *?[*]u8, len: *usize) Status {
    out.* = null;
    len.* = 0;
    const bytes = doc.saveToMemory(incremental) catch return .save_failed;
    out.* = bytes.ptr;
    len.* = bytes.len;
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
export fn tpz_outline(doc: *Document, out: *?[*]OutlineItem, count: *i32) Status {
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

export fn tpz_add_bookmark(doc: *Document, title: [*:0]const u8, page: i32, y: f32, index: *i32) Status {
    index.* = -1;
    if (!doc.isPdf()) return .not_pdf;
    const p = pageIndex(doc, page) orelse return .out_of_range;
    const new = bookmarks.insert(allocator, doc.getOutline(), .{ .title = std.mem.span(title), .page = p, .y_pt = y, .depth = 0 }) catch return .out_of_memory;
    defer allocator.free(new);
    doc.setOutline(new) catch return .edit_failed;
    index.* = @intCast(bookmarks.inserted(new));
    return .ok;
}

export fn tpz_can_edit_bookmark(doc: *Document, index: i32, edit: i32) bool {
    if (!doc.isPdf() or index < 0) return false;
    // Any title will do to ask
    const e = bookmarkEdit(edit, "") orelse return false;
    return bookmarks.can(doc.getOutline(), @intCast(index), e);
}

export fn tpz_edit_bookmark(doc: *Document, index: i32, edit: i32, title: ?[*:0]const u8, at: *i32) Status {
    at.* = -1;
    if (!doc.isPdf()) return .not_pdf;
    if (index < 0) return .invalid_argument;
    const e = bookmarkEdit(edit, title) orelse return .invalid_argument;
    const items = doc.getOutline();
    const i: usize = @intCast(index);
    const new = (bookmarks.apply(allocator, items, i, e) catch return .out_of_memory) orelse return .invalid_argument;
    defer allocator.free(new);
    const after = bookmarks.indexAfter(items, i, e, new.len);
    doc.setOutline(new) catch return .edit_failed;
    at.* = @intCast(after);
    return .ok;
}

/// Each page's label, as "iv" or "A-3", NULL for a page without one; `out` is one block for
/// `tpz_free`, NULL when the document labels no pages
export fn tpz_page_labels(doc: *Document, out: *?[*]?[*:0]const u8, count: *i32) Status {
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
export fn tpz_page_links(doc: *Document, page: i32, out: *?[*]Link, count: *i32) Status {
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

/// Where `query` occurs on `page`, in reading order, in the page's points as displayed.
/// `out` is one block for `tpz_free`, NULL when there are none; an empty query finds
/// nothing, and a regexp that doesn't compile is an invalid argument.
/// TPZ_SEARCH_* flags as options; null if any is unknown
fn searchOptions(flags: u32) ?Document.SearchOptions {
    const f: SearchFlags = @bitCast(flags);
    if (f._ != 0) return null;
    return .{
        .case_sensitive = f.case_sensitive,
        .whole_words = f.whole_words,
        .ignore_accents = f.ignore_accents,
        .regex = f.regex,
    };
}

/// How many times `query` occurs on each of `pages`, `n` of them, into `counts`, in one
/// call rather than one a page; a page that can't be searched counts 0
export fn tpz_count_matches(doc: *Document, query: ?[*:0]const u8, flags: u32, pages: ?[*]const i32, n: i32, counts: ?[*]i32) Status {
    if (n < 0) return .invalid_argument;
    if (n == 0) return .ok;
    const list = (pages orelse return .invalid_argument)[0..@intCast(n)];
    const out = (counts orelse return .invalid_argument)[0..@intCast(n)];
    @memset(out, 0);
    for (list) |page| _ = pageIndex(doc, page) orelse return .out_of_range;
    const q = std.mem.span(query orelse return .invalid_argument);
    const options = searchOptions(flags) orelse return .invalid_argument;
    if (q.len == 0) return .ok;
    const needle = options.needle(allocator, q) catch return .out_of_memory;
    defer allocator.free(needle);
    if (options.usesRegex() and !doc.searchNeedleValid(needle, options)) return .invalid_argument;

    var found: std.ArrayList(Document.SearchMatch) = .empty;
    defer found.deinit(allocator);
    for (list, out) |page, *count| {
        defer {
            for (found.items) |m| m.deinit(allocator);
            found.clearRetainingCapacity();
        }
        doc.searchPage(allocator, @intCast(page), needle, options, &found) catch |e| switch (e) {
            error.OutOfMemory => return .out_of_memory,
            else => continue,
        };
        count.* = @intCast(found.items.len);
    }
    return .ok;
}

export fn tpz_search_page(doc: *Document, page: i32, query: ?[*:0]const u8, flags: u32, out: *?[*]SearchMatch, count: *i32) Status {
    out.* = null;
    count.* = 0;
    const i = pageIndex(doc, page) orelse return .out_of_range;
    const q = std.mem.span(query orelse return .invalid_argument);
    const options = searchOptions(flags) orelse return .invalid_argument;
    if (q.len == 0) return .ok;
    const needle = options.needle(allocator, q) catch return .out_of_memory;
    defer allocator.free(needle);
    if (options.usesRegex() and !doc.searchNeedleValid(needle, options)) return .invalid_argument;

    var found: std.ArrayList(Document.SearchMatch) = .empty;
    defer {
        for (found.items) |m| m.deinit(allocator);
        found.deinit(allocator);
    }
    doc.searchPage(allocator, i, needle, options, &found) catch |e| switch (e) {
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
export fn tpz_text_at(doc: *Document, page: i32, x: f32, y: f32) bool {
    const i = pageIndex(doc, page) orelse return false;
    return doc.textAt(i, x, y);
}

/// Mirrors `tpz_select_mode`
const SelectMode = enum(c_int) { chars = 0, words = 1, lines = 2 };

/// Widens the selection from (ax, ay) to (bx, by), in place, to whole words or lines
export fn tpz_snap_selection(doc: *Document, page: i32, ax: *f32, ay: *f32, bx: *f32, by: *f32, mode: c_int) Status {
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
export fn tpz_selection_rects(doc: *Document, page: i32, ax: f32, ay: f32, bx: f32, by: f32, out: *?[*]Rect, count: *i32) Status {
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

/// The text from (ax, ay) to (bx, by) in reading order, as UTF-8 for `tpz_free`; NULL when
/// there is none
export fn tpz_selection_text(doc: *Document, page: i32, ax: f32, ay: f32, bx: f32, by: f32, out: *?[*:0]u8) Status {
    out.* = null;
    const i = pageIndex(doc, page) orelse return .out_of_range;
    const text = (doc.copySelection(allocator, i, ax, ay, bx, by, .flow) catch return .out_of_memory) orelse return .ok;
    defer allocator.free(text);
    const block = Block(u8).alloc(text.len + 1, 0) orelse return .out_of_memory;
    @memcpy(block.items[0..text.len], text);
    block.items[text.len] = 0;
    out.* = block.items[0..text.len :0].ptr;
    return .ok;
}

/// The first few words from `y` points down `page`, as UTF-8 for `tpz_free`, to find the
/// place again with `tpz_find_near` once a book is laid out anew; NULL if too few
export fn tpz_words_from(doc: *Document, page: i32, y: f32, out: *?[*:0]u8) Status {
    out.* = null;
    const i = pageIndex(doc, page) orelse return .out_of_range;
    const words = doc.wordsFrom(allocator, i, y) orelse return .ok;
    defer allocator.free(words);
    const block = Block(u8).alloc(words.len + 1, 0) orelse return .out_of_memory;
    @memcpy(block.items[0..words.len], words);
    block.items[words.len] = 0;
    out.* = block.items[0..words.len :0].ptr;
    return .ok;
}

/// Where `words`, from `tpz_words_from`, are on the page nearest `near`: `page` -1 if
/// nowhere near, else the page and the points down it
export fn tpz_find_near(doc: *Document, words: ?[*:0]const u8, near: i32, page: *i32, y: *f32) Status {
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
export fn tpz_page_annots(doc: *Document, page: i32, out: *?[*]Annot, count: *i32) Status {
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
                // Not yet chosen from on Android
                .choice, .other => 4,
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

export fn tpz_set_annot_author(name: ?[*:0]const u8) void {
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

/// The page an edit may change: a PDF's, in range
fn editPage(doc: *Document, page: i32) union(enum) { index: usize, status: Status } {
    if (!doc.isPdf()) return .{ .status = .not_pdf };
    return if (pageIndex(doc, page)) |i| .{ .index = i } else .{ .status = .out_of_range };
}

export fn tpz_add_text_markup(doc: *Document, page: i32, kind: i32, rects: ?[*]const Rect, count: i32, rgb: *const [3]f32, id: *i32) Status {
    id.* = 0;
    const i = switch (editPage(doc, page)) {
        .index => |i| i,
        .status => |st| return st,
    };
    const k = markup(kind) orelse return .invalid_argument;
    const many = rectList(rects, count) orelse return .invalid_argument;
    id.* = doc.addTextMarkup(i, k, many, rgb.*) catch return .edit_failed;
    return .ok;
}

export fn tpz_remark(doc: *Document, page: i32, id: *i32, kind: i32, rgb: *const [3]f32) Status {
    const i = switch (editPage(doc, page)) {
        .index => |i| i,
        .status => |st| return st,
    };
    const k = markup(kind) orelse return .invalid_argument;
    id.* = doc.remark(i, id.*, k, rgb.*, false) catch return .edit_failed;
    return .ok;
}

export fn tpz_delete_annot(doc: *Document, page: i32, id: i32) Status {
    const i = switch (editPage(doc, page)) {
        .index => |i| i,
        .status => |st| return st,
    };
    doc.deleteAnnot(i, id, false) catch return .edit_failed;
    return .ok;
}

/// `points` as x, y pairs, `stroke_counts[i]` of them in stroke i
export fn tpz_add_ink(doc: *Document, page: i32, stroke_counts: ?[*]const i32, strokes: i32, points: ?[*]const f32, point_count: i32, width: f32, rgb: *const [3]f32, opacity: f32, id: *i32) Status {
    id.* = 0;
    const i = switch (editPage(doc, page)) {
        .index => |i| i,
        .status => |st| return st,
    };
    if (strokes <= 0 or point_count <= 0) return .invalid_argument;
    const counts = (stroke_counts orelse return .invalid_argument)[0..@intCast(strokes)];
    var total: i64 = 0;
    for (counts) |n| {
        if (n <= 0) return .invalid_argument;
        total += n;
    }
    if (total != point_count) return .invalid_argument;
    const xy: [*]const Point = @ptrCast(points orelse return .invalid_argument);
    id.* = doc.addInk(i, @ptrCast(counts), xy[0..@intCast(point_count)], width, rgb.*, opacity) catch return .edit_failed;
    return .ok;
}

export fn tpz_set_annot_style(doc: *Document, page: i32, id: i32, rgb: ?*const [3]f32, border_width: f32) Status {
    const i = switch (editPage(doc, page)) {
        .index => |i| i,
        .status => |st| return st,
    };
    if (rgb == null and !(border_width > 0)) return .invalid_argument;
    doc.setAnnotStyle(i, id, if (rgb) |c| c.* else null, if (border_width > 0) border_width else null, false) catch return .edit_failed;
    return .ok;
}

/// Its icon's top-left corner at (x, y), kept on the page; `text` UTF-8
export fn tpz_add_note(doc: *Document, page: i32, x: f32, y: f32, rgb: *const [3]f32, text: [*:0]const u8, id: *i32) Status {
    id.* = 0;
    const i = switch (editPage(doc, page)) {
        .index => |i| i,
        .status => |st| return st,
    };
    id.* = doc.addNote(i, x, y, rgb.*, std.mem.span(text)) catch return .edit_failed;
    return .ok;
}

export fn tpz_set_annot_contents(doc: *Document, page: i32, id: i32, text: [*:0]const u8) Status {
    const i = switch (editPage(doc, page)) {
        .index => |i| i,
        .status => |st| return st,
    };
    doc.setAnnotContents(i, id, std.mem.span(text), false) catch return .edit_failed;
    return .ok;
}

export fn tpz_add_reply(doc: *Document, page: i32, parent: i32, text: [*:0]const u8, id: *i32) Status {
    id.* = 0;
    const i = switch (editPage(doc, page)) {
        .index => |i| i,
        .status => |st| return st,
    };
    id.* = doc.addReply(i, parent, std.mem.span(text), false) catch return .edit_failed;
    return .ok;
}

/// The font's PDF name; null if `font` is none of TPZ_FONT_*
fn freeTextFont(font: i32) ?[:0]const u8 {
    const f = std.enums.fromInt(Document.FreeTextFont, font) orelse return null;
    return f.pdfName();
}

fn validFontSize(size: f32) bool {
    return size >= 1 and size <= 300;
}

export fn tpz_add_free_text(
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
    const i = switch (editPage(doc, page)) {
        .index => |i| i,
        .status => |st| return st,
    };
    const t = std.mem.span(text);
    const box = doc.fitFreeTextOnPage(i, t, x, y, name, font_size);
    id.* = doc.addFreeText(i, box, t, name, font_size, rgb.*) catch return .edit_failed;
    return .ok;
}

export fn tpz_update_free_text(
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
    const i = switch (editPage(doc, page)) {
        .index => |i| i,
        .status => |st| return st,
    };
    doc.refitFreeText(i, id, std.mem.span(text), name, font_size, rgb.*) catch return .edit_failed;
    return .ok;
}

/// A picture of a signature, from the image file at `path`, fitted in the box at (x, y)
/// `max_w` by `max_h`: as wide or as high as it is
export fn tpz_add_signature(doc: *Document, page: i32, path: [*:0]const u8, x: f32, y: f32, max_w: f32, max_h: f32, id: *i32) Status {
    id.* = 0;
    const i = switch (editPage(doc, page)) {
        .index => |i| i,
        .status => |st| return st,
    };
    if (!(max_w > 0 and max_h > 0)) return .invalid_argument;
    id.* = doc.addSignature(i, std.mem.span(path), x, y, max_w, max_h) catch return .edit_failed;
    return .ok;
}

/// As `tpz_add_signature`, from the image file's `len` bytes at `data`, which stay the caller's
export fn tpz_add_signature_memory(doc: *Document, page: i32, data: [*]const u8, len: usize, x: f32, y: f32, max_w: f32, max_h: f32, id: *i32) Status {
    id.* = 0;
    const i = switch (editPage(doc, page)) {
        .index => |i| i,
        .status => |st| return st,
    };
    if (!(max_w > 0 and max_h > 0) or len == 0) return .invalid_argument;
    id.* = doc.addSignatureData(i, data[0..len], x, y, max_w, max_h) catch return .edit_failed;
    return .ok;
}

export fn tpz_add_image_stamp_memory(doc: *Document, page: i32, data: [*]const u8, len: usize, x: f32, y: f32, max_w: f32, max_h: f32, id: *i32) Status {
    id.* = 0;
    const i = switch (editPage(doc, page)) {
        .index => |i| i,
        .status => |st| return st,
    };
    if (!(max_w > 0 and max_h > 0) or len == 0) return .invalid_argument;
    id.* = doc.addImageStampData(i, data[0..len], x, y, max_w, max_h) catch return .edit_failed;
    return .ok;
}

export fn tpz_add_shape(doc: *Document, page: i32, shape: i32, ax: f32, ay: f32, bx: f32, by: f32, rgb: *const [3]f32, width: f32, id: *i32) Status {
    id.* = 0;
    const i = switch (editPage(doc, page)) {
        .index => |i| i,
        .status => |st| return st,
    };
    const kind = std.enums.fromInt(Document.Shape, shape) orelse return .invalid_argument;
    if (kind == .polygon) return .invalid_argument;
    if (!(width > 0)) return .invalid_argument;
    id.* = doc.addShape(i, kind, .{ .x = ax, .y = ay }, .{ .x = bx, .y = by }, rgb.*, width) catch return .edit_failed;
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

export fn tpz_add_redaction(doc: *Document, page: i32, rects: ?[*]const Rect, count: i32, rgb: ?*const [3]f32, text: ?[*:0]const u8, id: *i32) Status {
    id.* = 0;
    const i = switch (editPage(doc, page)) {
        .index => |i| i,
        .status => |st| return st,
    };
    const many = rectList(rects, count) orelse return .invalid_argument;
    id.* = doc.addRedaction(i, many, redaction(rgb, text)) catch return .edit_failed;
    return .ok;
}

export fn tpz_redact(doc: *Document, page: i32, rects: ?[*]const Rect, count: i32, rgb: ?*const [3]f32, text: ?[*:0]const u8) Status {
    const i = switch (editPage(doc, page)) {
        .index => |i| i,
        .status => |st| return st,
    };
    const many = rectList(rects, count) orelse return .invalid_argument;
    doc.redact(i, many, redaction(rgb, text)) catch return .edit_failed;
    return .ok;
}

export fn tpz_has_redactions(doc: *Document) bool {
    return doc.isPdf() and doc.hasRedactions();
}

export fn tpz_apply_redactions(doc: *Document, pages: *i32) Status {
    pages.* = 0;
    if (!doc.isPdf()) return .not_pdf;
    pages.* = @intCast(doc.applyRedactions() catch return .edit_failed);
    return .ok;
}

/// Moves, scales or turns an annotation by the matrix `m` (a, b, c, d, e, f), in page
/// points; a drawing's lines get `border_scale` times as wide
export fn tpz_transform_annot(doc: *Document, page: i32, id: i32, m: *const [6]f32, border_scale: f32) Status {
    const i = switch (editPage(doc, page)) {
        .index => |i| i,
        .status => |st| return st,
    };
    if (!(border_scale > 0)) return .invalid_argument;
    const matrix: mupdf.Matrix = .{ .a = m[0], .b = m[1], .c = m[2], .d = m[3], .e = m[4], .f = m[5] };
    doc.transformAnnot(i, id, matrix, border_scale, false) catch return .edit_failed;
    return .ok;
}

/// Checks or unchecks a checkbox, or chooses a radio button: one in its group, maybe on
/// other pages
export fn tpz_toggle_widget(doc: *Document, page: i32, id: i32) Status {
    const i = switch (editPage(doc, page)) {
        .index => |i| i,
        .status => |st| return st,
    };
    doc.toggleWidget(i, id) catch return .edit_failed;
    return .ok;
}

export fn tpz_set_text_widget_value(doc: *Document, page: i32, id: i32, text: [*:0]const u8) Status {
    const i = switch (editPage(doc, page)) {
        .index => |i| i,
        .status => |st| return st,
    };
    doc.setTextWidgetValue(i, id, std.mem.span(text)) catch return .edit_failed;
    return .ok;
}

/// `count` distinct pages of a PDF, in range, as given; caller frees
fn pageList(doc: *Document, pages: ?[*]const i32, count: i32) union(enum) { list: []usize, status: Status } {
    if (!doc.isPdf()) return .{ .status = .not_pdf };
    if (count <= 0) return .{ .status = .invalid_argument };
    const given = (pages orelse return .{ .status = .invalid_argument })[0..@intCast(count)];
    var seen = std.DynamicBitSetUnmanaged.initEmpty(allocator, doc.pageCount()) catch return .{ .status = .out_of_memory };
    defer seen.deinit(allocator);
    const list = allocator.alloc(usize, given.len) catch return .{ .status = .out_of_memory };
    for (given, list) |page, *to| {
        const i = pageIndex(doc, page) orelse {
            allocator.free(list);
            return .{ .status = .out_of_range };
        };
        if (seen.isSet(i)) {
            allocator.free(list);
            return .{ .status = .invalid_argument };
        }
        seen.set(i);
        to.* = i;
    }
    return .{ .list = list };
}

/// One undo step, as every page edit; at least one page must stay
export fn tpz_delete_pages(doc: *Document, pages: ?[*]const i32, count: i32) Status {
    const list = switch (pageList(doc, pages, count)) {
        .list => |l| l,
        .status => |st| return st,
    };
    defer allocator.free(list);
    if (list.len == doc.pageCount()) return .invalid_argument;
    doc.deletePages(list) catch return .edit_failed;
    return .ok;
}

/// The pages, in the order given, go before page `before` as it was numbered; the page
/// count puts them last
export fn tpz_move_pages(doc: *Document, pages: ?[*]const i32, count: i32, before: i32) Status {
    const list = switch (pageList(doc, pages, count)) {
        .list => |l| l,
        .status => |st| return st,
    };
    defer allocator.free(list);
    if (before < 0 or before > doc.pageCount()) return .out_of_range;
    doc.movePages(list, @intCast(before)) catch return .edit_failed;
    return .ok;
}

/// `degrees` clockwise, a multiple of 90
export fn tpz_rotate_pages(doc: *Document, pages: ?[*]const i32, count: i32, degrees: i32) Status {
    const list = switch (pageList(doc, pages, count)) {
        .list => |l| l,
        .status => |st| return st,
    };
    defer allocator.free(list);
    if (@mod(degrees, 90) != 0) return .invalid_argument;
    doc.rotatePages(list, degrees) catch return .edit_failed;
    return .ok;
}

export fn tpz_crop_pages(doc: *Document, pages: ?[*]const i32, count: i32, margin: f32, to_content: bool, same_size: bool) Status {
    const list = switch (pageList(doc, pages, count)) {
        .list => |l| l,
        .status => |st| return st,
    };
    defer allocator.free(list);
    if (!(margin >= 0)) return .invalid_argument;
    doc.cropPages(list, .{ .margin = margin, .same_size = same_size, .full = !to_content }) catch return .edit_failed;
    return .ok;
}

export fn tpz_cropped_pages(doc: *Document, out: *?[*]bool) Status {
    out.* = null;
    if (!doc.isPdf()) return .not_pdf;
    const cropped = doc.croppedPages(allocator) catch return .read_failed;
    out.* = cropped.ptr;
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

export fn tpz_layers(doc: *Document, out: *?[*]Layer, count: *i32) Status {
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

export fn tpz_toggle_layer(doc: *Document, index: i32) Status {
    if (!doc.isPdf()) return .not_pdf;
    if (index < 0) return .out_of_range;
    doc.toggleLayer(@intCast(index)) catch return .edit_failed;
    return .ok;
}

export fn tpz_set_metadata(doc: *Document, key: [*:0]const u8, value: [*:0]const u8) Status {
    if (!doc.isPdf()) return .not_pdf;
    if (!std.mem.startsWith(u8, std.mem.span(key), "info:")) return .invalid_argument;
    doc.setMetadata(key, std.mem.span(value)) catch return .edit_failed;
    return .ok;
}

/// Every page of the PDF at `path` before page `at`, which may be the page count
export fn tpz_insert_file(doc: *Document, at: i32, path: [*:0]const u8, inserted: *i32) Status {
    inserted.* = 0;
    if (!doc.isPdf()) return .not_pdf;
    if (at < 0 or at > doc.pageCount()) return .out_of_range;
    const n = doc.insertFiles(@intCast(at), &.{path}) catch return .edit_failed;
    inserted.* = @intCast(n);
    return .ok;
}

/// As `tpz_insert_file`, from a PDF file's `len` bytes at `data`, which stay the caller's
export fn tpz_insert_memory(doc: *Document, at: i32, data: [*]const u8, len: usize, inserted: *i32) Status {
    inserted.* = 0;
    if (!doc.isPdf()) return .not_pdf;
    if (at < 0 or at > doc.pageCount()) return .out_of_range;
    if (len == 0) return .invalid_argument;
    const n = doc.insertData(@intCast(at), data[0..len]) catch return .edit_failed;
    inserted.* = @intCast(n);
    return .ok;
}

/// The pages, in the order given, as a new PDF in `out`, `len` bytes, for `tpz_free`
export fn tpz_extract_pages_memory(doc: *Document, pages: ?[*]const i32, count: i32, out: *?[*]u8, len: *usize) Status {
    out.* = null;
    len.* = 0;
    const list = switch (pageList(doc, pages, count)) {
        .list => |l| l,
        .status => |st| return st,
    };
    defer allocator.free(list);
    const bytes = doc.extractPagesToMemory(list) catch return .save_failed;
    out.* = bytes.ptr;
    len.* = bytes.len;
    return .ok;
}

/// The pages, in the order given, written to a new PDF at `path`; the document is unchanged
export fn tpz_extract_pages(doc: *Document, pages: ?[*]const i32, count: i32, path: [*:0]const u8) Status {
    const list = switch (pageList(doc, pages, count)) {
        .list => |l| l,
        .status => |st| return st,
    };
    defer allocator.free(list);
    doc.extractPages(list, std.mem.span(path)) catch return .save_failed;
    return .ok;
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

fn rewriteOptions(o: RewriteOptions) ?Document.RewriteOptions {
    var opts: Document.RewriteOptions = .{
        .bake_annots = o.flatten_annots,
        .bake_widgets = o.flatten_fields,
        .redraw_fields = o.redraw_fields,
    };
    switch (o.compress) {
        0 => {},
        1 => opts.compress = Document.CompressLevel.lossless.options(),
        2 => opts.compress = Document.CompressLevel.balanced.options(),
        3 => opts.compress = Document.CompressLevel.smallest.options(),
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

/// MuPDF's message, or what failed, in `err`
fn rewriteFailed(ctx: *mupdf.Ctx, e: anyerror, err: []u8) Status {
    const msg: []const u8 = switch (e) {
        error.PasswordTooLong => "The password is too long",
        error.RewriteFailed => mupdf.caughtMessage(ctx),
        error.OutOfMemory => return .out_of_memory,
        else => @errorName(e),
    };
    if (err.len > 0) Document.copyZ(err, msg);
    return .save_failed;
}

export fn tpz_rewrite(src: [*:0]const u8, password: ?[*:0]const u8, dst: [*:0]const u8, options: ?*const RewriteOptions, err: ?[*]u8, err_len: usize) Status {
    const buf = errBuf(err, err_len);
    const opts = rewriteOptions(if (options) |o| o.* else .{}) orelse return .invalid_argument;
    const ctx = Document.newContext() orelse return .out_of_memory;
    defer ctx.deinit();
    const pw: ?[:0]const u8 = if (password) |p| std.mem.span(p) else null;
    Document.rewriteFile(io(), ctx, std.mem.span(src), std.mem.span(dst), pw, opts) catch |e| return rewriteFailed(ctx, e, buf);
    return .ok;
}

export fn tpz_rewrite_memory(
    data: ?[*]const u8,
    len: usize,
    password: ?[*:0]const u8,
    options: ?*const RewriteOptions,
    out: *?[*]u8,
    out_len: *usize,
    err: ?[*]u8,
    err_len: usize,
) Status {
    out.* = null;
    out_len.* = 0;
    const buf = errBuf(err, err_len);
    const d = data orelse return .invalid_argument;
    const opts = rewriteOptions(if (options) |o| o.* else .{}) orelse return .invalid_argument;
    const ctx = Document.newContext() orelse return .out_of_memory;
    defer ctx.deinit();
    const pw: ?[:0]const u8 = if (password) |p| std.mem.span(p) else null;
    const bytes = Document.rewriteMemory(ctx, d[0..len], pw, opts) catch |e| return rewriteFailed(ctx, e, buf);
    out.* = bytes.ptr;
    out_len.* = bytes.len;
    return .ok;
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

export fn tpz_can_undo(doc: *Document) bool {
    return doc.canUndo();
}

export fn tpz_can_redo(doc: *Document) bool {
    return doc.canRedo();
}

export fn tpz_undo(doc: *Document, out: *Changed) Status {
    out.* = .{ .kind = 1, .page = -1 };
    if (!doc.canUndo()) return .invalid_argument;
    out.* = changed(doc.undo() catch return .edit_failed);
    return .ok;
}

export fn tpz_redo(doc: *Document, out: *Changed) Status {
    out.* = .{ .kind = 1, .page = -1 };
    if (!doc.canRedo()) return .invalid_argument;
    out.* = changed(doc.redo() catch return .edit_failed);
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

test "C API opens from memory and saves to memory, appending the changes" {
    const tests = @import("core").testing;
    const path = tests.tmpPath("trapezist_capi_memory.pdf");
    try tests.writeBlankPdf(io(), path, 2);
    defer std.Io.Dir.deleteFileAbsolute(io(), path) catch {};
    const file = try std.Io.Dir.cwd().readFileAlloc(io(), path, std.testing.allocator, .unlimited);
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
    try tests.writeBlankPdf(io(), plain, 1);
    defer std.Io.Dir.deleteFileAbsolute(io(), plain) catch {};
    defer std.Io.Dir.deleteFileAbsolute(io(), locked) catch {};
    const ctx = Document.newContext() orelse return error.NoContext;
    defer ctx.deinit();
    try Document.rewriteFile(io(), ctx, plain, locked, null, .{ .encryption = .{ .protect = .{ .user_password = "s\u{e9}same" } } });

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
    defer std.Io.Dir.deleteFileAbsolute(io(), path) catch {};
    try tests.writePdf(io(), path, &.{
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
    defer std.Io.Dir.deleteFileAbsolute(io(), blank) catch {};
    try tests.writeBlankPdf(io(), blank, 1);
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
    defer std.Io.Dir.deleteFileAbsolute(io(), path) catch {};
    try tests.writePdf(io(), path, &.{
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
    defer std.Io.Dir.deleteFileAbsolute(io(), path) catch {};
    // WinAnsi 0xE9 is "é"; the second line starts 20 points below the first
    const text = "BT /F1 14 Tf 72 700 Td (alpha beta caf\xe9) Tj 0 -20 Td (beta gamma) Tj ET";
    try tests.writePdf(io(), path, &.{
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
    defer std.Io.Dir.deleteFileAbsolute(io(), path) catch {};
    // Two lines, the first 92 points down to its baseline, the second 20 below
    const text = "BT /F1 14 Tf 72 700 Td (alpha beta gamma) Tj 0 -20 Td (delta) Tj ET";
    try tests.writePdf(io(), path, &.{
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
    defer std.Io.Dir.deleteFileAbsolute(io(), path) catch {};
    const first = "BT /F1 14 Tf 72 700 Td (one two three four five six seven) Tj ET";
    const second = "BT /F1 14 Tf 72 700 Td (alpha beta) Tj 0 -300 Td (gamma delta epsilon zeta eta theta iota) Tj ET";
    try tests.writePdf(io(), path, &.{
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
    defer std.Io.Dir.deleteFileAbsolute(io(), path) catch {};
    try tests.writePdf(io(), path, &.{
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
    try tests.writeBlankPdf(io(), pdf_path, 1);
    defer std.Io.Dir.deleteFileAbsolute(io(), pdf_path) catch {};
    // 200 x 100 pixels of black
    var ppm: std.ArrayList(u8) = .empty;
    defer ppm.deinit(std.testing.allocator);
    try ppm.appendSlice(std.testing.allocator, "P6\n200 100\n255\n");
    try ppm.appendNTimes(std.testing.allocator, 0, 200 * 100 * 3);
    try std.Io.Dir.cwd().writeFile(io(), .{ .sub_path = img_path, .data = ppm.items });
    defer std.Io.Dir.deleteFileAbsolute(io(), img_path) catch {};

    var doc: ?*Document = null;
    try std.testing.expectEqual(Status.ok, tpz_open(pdf_path.ptr, null, &doc, null, 0));
    const d = doc.?;
    defer tpz_close(d);
    var id: i32 = -1;
    try std.testing.expectEqual(Status.invalid_argument, tpz_add_signature(d, 0, img_path.ptr, 100, 100, 0, 100, &id));
    try std.testing.expectEqual(@as(i32, 0), id);
    try std.testing.expectEqual(Status.out_of_range, tpz_add_signature(d, 1, img_path.ptr, 100, 100, 200, 200, &id));
    try std.testing.expectEqual(Status.edit_failed, tpz_add_signature(d, 0, "/nonexistent/tpz.png", 100, 100, 200, 200, &id));
    try std.testing.expectEqual(Status.ok, tpz_add_signature(d, 0, img_path.ptr, 100, 100, 200, 200, &id));
    try std.testing.expect(id > 0);
    // The same picture from memory, at the foot of the page
    var from_memory: i32 = -1;
    try std.testing.expectEqual(Status.invalid_argument, tpz_add_signature_memory(d, 0, ppm.items.ptr, 0, 100, 400, 200, 200, &from_memory));
    try std.testing.expectEqual(Status.edit_failed, tpz_add_signature_memory(d, 0, "not an image", 12, 100, 400, 200, 200, &from_memory));
    try std.testing.expectEqual(Status.ok, tpz_add_signature_memory(d, 0, ppm.items.ptr, ppm.items.len, 100, 400, 200, 200, &from_memory));
    try std.testing.expect(from_memory > 0 and from_memory != id);
    try std.testing.expectEqual(Status.ok, tpz_delete_annot(d, 0, from_memory));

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
    try tests.writeBlankPdf(io(), src_path, 2);
    defer std.Io.Dir.deleteFileAbsolute(io(), src_path) catch {};
    defer std.Io.Dir.deleteFileAbsolute(io(), dst_path) catch {};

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
    try tests.writePdf(io(), src_path, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R 4 0 R 5 0 R] /Count 3 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 100 500] >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 200 500] >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 300 500] >>",
    });
    defer std.Io.Dir.deleteFileAbsolute(io(), src_path) catch {};
    try tests.writeBlankPdf(io(), more_path, 2);
    defer std.Io.Dir.deleteFileAbsolute(io(), more_path) catch {};
    defer std.Io.Dir.deleteFileAbsolute(io(), out_path) catch {};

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
    const more = try std.Io.Dir.cwd().readFileAlloc(io(), more_path, std.testing.allocator, .unlimited);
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
    try tests.writePdf(io(), path, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R 4 0 R] /Count 2 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 100 500] >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 200 500] >>",
    });
    defer std.Io.Dir.deleteFileAbsolute(io(), path) catch {};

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
    try tests.writeBlankPdf(io(), src, 2);
    defer std.Io.Dir.deleteFileAbsolute(io(), src) catch {};
    defer std.Io.Dir.deleteFileAbsolute(io(), locked) catch {};
    defer std.Io.Dir.deleteFileAbsolute(io(), open_again) catch {};
    var err: [256]u8 = undefined;

    try std.testing.expectEqual(Status.invalid_argument, tpz_rewrite(src.ptr, null, locked.ptr, &.{ .compress = 9 }, &err, err.len));
    const protect: RewriteOptions = .{ .password = 2, .user_password = "open", .owner_password = "own", .deny_copy = true };
    try std.testing.expectEqual(Status.ok, tpz_rewrite(src.ptr, null, locked.ptr, &protect, &err, err.len));
    var doc: ?*Document = null;
    try std.testing.expectEqual(Status.needs_password, tpz_open(locked.ptr, null, &doc, null, 0));
    try std.testing.expectEqual(Status.ok, tpz_open(locked.ptr, "open", &doc, null, 0));
    tpz_close(doc);

    // Changing it takes the owner's password; the user's only reads
    try std.testing.expectEqual(Status.save_failed, tpz_rewrite(locked.ptr, "open", open_again.ptr, &.{ .password = 1 }, &err, err.len));
    try std.testing.expect(std.mem.sliceTo(&err, 0).len > 0);
    try std.testing.expectEqual(Status.ok, tpz_rewrite(locked.ptr, "own", open_again.ptr, &.{ .password = 1 }, &err, err.len));
    try std.testing.expectEqual(Status.ok, tpz_open(open_again.ptr, null, &doc, null, 0));
    try std.testing.expectEqual(@as(i32, 2), tpz_page_count(doc.?));
    tpz_close(doc);

    // From and to memory, opened from what came back
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io(), src, std.testing.allocator, .unlimited);
    defer std.testing.allocator.free(bytes);
    var out: ?[*]u8 = null;
    var out_len: usize = 0;
    try std.testing.expectEqual(Status.ok, tpz_rewrite_memory(bytes.ptr, bytes.len, null, &.{ .compress = 3, .flatten_annots = true }, &out, &out_len, &err, err.len));
    try std.testing.expect(out_len > 0);
    try std.testing.expectEqual(Status.ok, tpz_open_memory(out, out_len, "application/pdf", null, &doc, null, 0));
    defer tpz_close(doc);
    try std.testing.expectEqual(@as(i32, 2), tpz_page_count(doc.?));
}

test "C API draws shapes, stamps a picture, and marks, applies and redacts at once" {
    const tests = @import("core").testing;
    const path = tests.tmpPath("trapezist_capi_shapes.pdf");
    try tests.writeBlankPdf(io(), path, 2);
    defer std.Io.Dir.deleteFileAbsolute(io(), path) catch {};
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
    try tests.writeBlankPdf(io(), path, 2);
    defer std.Io.Dir.deleteFileAbsolute(io(), path) catch {};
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
