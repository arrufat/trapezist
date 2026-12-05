//! Thread-safe PDF document handle wrapping libmupdf via mupdf_shim.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const mc = @import("mupdf_c");
const mupdf = @import("mupdf");
const geometry = @import("geometry.zig");
const dark = @import("dark.zig");
const Document = @This();

const MAX_CACHED_DISPLAY_LISTS: usize = 32;

const StextEntry = struct { page_index: usize, stext: *mc.fz_stext_page, last_used: u64 };

fn errBufPtr(err_buf: []u8) [*c]u8 {
    return if (err_buf.len > 0) @ptrCast(err_buf.ptr) else null;
}

pub const RenderedPixmap = struct {
    samples: [*]u8,
    len: usize,
    width: i32,
    height: i32,
    stride: i32,

    pub fn deinit(self: RenderedPixmap) void {
        std.c.free(self.samples);
    }

    /// `dl` drawn through `ctm` onto the device pixels of `bbox` (TPZ_RENDER_* `flags`)
    fn draw(ctx: *mc.TpzContext, dl: *mc.fz_display_list, ctm: mupdf.Matrix, bbox: mupdf.IRect, flags: c_int, recolor_dark: bool) ?RenderedPixmap {
        const area: mc.TpzIRect = .{ .x = bbox.x0, .y = bbox.y0, .w = bbox.x1 - bbox.x0, .h = bbox.y1 - bbox.y0 };
        const stride = area.w * 4;
        const len = @as(usize, @intCast(stride)) * @as(usize, @intCast(area.h));
        const samples: [*]u8 = @ptrCast(std.c.malloc(len) orelse return null);
        if (mc.tpz_render(ctx, dl, &ctm, area, flags, if (recolor_dark) &dark_tint else null, samples, null, 0) != 0) {
            std.c.free(samples);
            return null;
        }
        return .{ .samples = samples, .len = len, .width = area.w, .height = area.h, .stride = stride };
    }
};

const dark_tint: mc.TpzTint = .{ .black = dark.tint.black, .white = dark.tint.white };

/// The transform drawing a page at `scale`, turned `rotation_deg` clockwise
fn pageTransform(scale: f32, rotation_deg: i32) mupdf.Matrix {
    return mupdf.preRotate(mupdf.scale(scale, scale), @floatFromInt(rotation_deg));
}

/// Pages are drawn at most this many pixels across, which a texture can hold
const MAX_PAGE_PIXELS = 16384;

/// Where page display list `dl` lands drawn at `scale`, turned `rotation_deg`: through
/// `ctm`, onto the device pixels `bbox`, or with `clip` those of one tile of it
fn placePage(ctx: *mc.TpzContext, dl: *mc.fz_display_list, scale: f32, rotation_deg: i32, clip: ?Clip) ?struct { ctm: mupdf.Matrix, bbox: mupdf.IRect } {
    if (scale <= 0) return null;
    const bounds = mupdf.boundDisplayList(ctx, dl);
    var ctm = pageTransform(scale, rotation_deg);
    var bbox = mupdf.roundRect(mupdf.transformRect(bounds, ctm));
    if (clip) |t| {
        if (t.w <= 0 or t.h <= 0) return null;
        bbox = mupdf.intersectIRect(bbox, .{ .x0 = bbox.x0 + t.x, .y0 = bbox.y0 + t.y, .x1 = bbox.x0 + t.x + t.w, .y1 = bbox.y0 + t.y + t.h });
        if (mupdf.isEmptyIRect(bbox) != 0) return null;
        return .{ .ctm = ctm, .bbox = bbox };
    }
    const longest = @max(bbox.x1 - bbox.x0, bbox.y1 - bbox.y0);
    if (longest > MAX_PAGE_PIXELS) {
        const fit = @as(f32, MAX_PAGE_PIXELS) / @as(f32, @floatFromInt(longest));
        ctm = mupdf.postScale(ctm, fit, fit);
        bbox = mupdf.roundRect(mupdf.transformRect(bounds, ctm));
    }
    bbox.x1 = @max(bbox.x1, bbox.x0 + 1);
    bbox.y1 = @max(bbox.y1, bbox.y0 + 1);
    return .{ .ctm = ctm, .bbox = bbox };
}

pub fn mupdfVersion() []const u8 {
    return mupdf.version;
}

/// Frees `RenderedPixmap.samples` once handed over, as to a GdkTexture
pub fn freeSamples(samples: ?*anyopaque) callconv(.c) void {
    std.c.free(samples);
}

pub const OutlineItem = struct {
    title: [:0]const u8,
    page: ?usize,
    y_pt: f32,
    depth: u32,
    /// A PDF's item, by its object, to edit it; 0 for a new one
    obj: i32 = 0,
    /// Its children shown, in other apps' outlines
    open: bool = false,
};

pub const LinkTarget = union(enum) {
    internal: struct {
        page: usize,
        y_pt: f32,
    },
    external: [:0]u8,
};

pub const SelectionRect = geometry.RectPt;

pub const Matrix = mupdf.Matrix;

test "Matrix rotates and scales about a point" {
    const r = mupdf.transformPoint(.{ .x = 20.0, .y = 10.0 }, mupdf.rotateAbout(90.0, 10.0, 10.0));
    try std.testing.expectApproxEqAbs(@as(f32, 10.0), r.x, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 20.0), r.y, 1e-4);
    const s = mupdf.transformPoint(.{ .x = 20.0, .y = 20.0 }, mupdf.scaleAbout(2.0, 3.0, 10.0, 10.0));
    try std.testing.expectApproxEqAbs(@as(f32, 30.0), s.x, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 40.0), s.y, 1e-4);
}

// The shim's geometry is MuPDF's, which these share
comptime {
    for ([_][2]type{ .{ SelectionRect, mc.fz_rect }, .{ geometry.PointPt, mc.fz_point }, .{ geometry.PageSizePt, mc.TpzSize } }) |pair| {
        const Z, const C = pair;
        if (@sizeOf(Z) != @sizeOf(C)) @compileError(@typeName(Z) ++ " layout mismatch");
        for (@typeInfo(C).@"struct".field_names) |name| {
            if (@offsetOf(Z, name) != @offsetOf(C, name)) @compileError(@typeName(Z) ++ " layout mismatch");
        }
    }
}

/// For Gather: a C item laid out as T
fn sameLayout(comptime C: type, comptime T: type) fn (Allocator, *const C) Allocator.Error!?T {
    return struct {
        fn convert(_: Allocator, raw: *const C) Allocator.Error!?T {
            return as(T, raw.*);
        }
    }.convert;
}

/// `value` as T, laid out alike
fn as(comptime T: type, value: anytype) T {
    return @as(*const T, @ptrCast(&value)).*;
}

pub const PageLink = struct {
    rect: SelectionRect,
    target: LinkTarget,
};

/// One font the document uses, as Papers lists them
pub const FontInfo = struct {
    /// Without a subset's "ABCDEF+" prefix
    name: [128]u8 = @splat(0),
    /// "TrueType", "Type 1C (CID)"…
    type: [24]u8 = @splat(0),
    /// "WinAnsi", "Identity-H", "Custom", "Built-in"…
    encoding: [64]u8 = @splat(0),
    embedded: c_int = 0,
    subset: c_int = 0,
    /// One of the 14 fonts every reader has, not embedded
    standard: c_int = 0,

    fn fromFacts(ctx: *mc.TpzContext, ff: *const mc.TpzFontFacts) FontInfo {
        const subtype = spanOrEmpty(ff.subtype);
        const file3 = ff.font_file == 3;
        const otf = ff.open_type != 0;
        var fi: FontInfo = .{};
        fi.embedded = @intFromBool(std.mem.eql(u8, subtype, "Type3") or ff.font_file != 0);
        const kind = if (std.mem.eql(u8, subtype, "Type0"))
            if (otf) "OpenType (CID)" else if (std.mem.eql(u8, spanOrEmpty(ff.cid_subtype), "CIDFontType2")) "TrueType (CID)" else if (file3) "Type 1C (CID)" else "Type 1 (CID)"
        else if (std.mem.eql(u8, subtype, "Type3"))
            "Type 3"
        else if (std.mem.eql(u8, subtype, "TrueType"))
            if (otf) "OpenType" else "TrueType"
        else if (otf) "OpenType" else if (file3) "Type 1C" else "Type 1";
        copyZ(&fi.type, kind);

        var name = spanOrEmpty(ff.name);
        const prefixed = name.len > 6 and name[6] == '+' and for (name[0..6]) |ch| {
            if (ch < 'A' or ch > 'Z') break false;
        } else true;
        if (prefixed) {
            fi.subset = 1;
            name = name[7..];
        }
        copyZ(&fi.name, if (name.len > 0) name else "Unnamed");
        fi.standard = @intFromBool(fi.embedded == 0 and mupdf.isBase14Font(ctx, ff.name + @as(usize, if (prefixed) 7 else 0)));

        const encoding: []const u8 = if (ff.encoding == null)
            "Built-in"
        else if (ff.encoding[0] == 0)
            "Custom"
        else if (ff.cmap != 0)
            std.mem.span(ff.encoding)
        else
            trimEncoding(std.mem.span(ff.encoding));
        copyZ(&fi.encoding, encoding);
        return fi;
    }

    /// The name of an encoding, without the "Encoding" of "WinAnsiEncoding"
    fn trimEncoding(name: []const u8) []const u8 {
        return if (name.len > 8 and std.mem.endsWith(u8, name, "Encoding")) name[0 .. name.len - 8] else name;
    }
};

fn spanOrEmpty(s: [*c]const u8) []const u8 {
    return if (s == null) "" else std.mem.span(s);
}

/// Copy `s` into `buf`, as much as fits before a NUL
fn copyZ(buf: []u8, s: []const u8) void {
    const n = @min(s.len, buf.len - 1);
    @memcpy(buf[0..n], s[0..n]);
    buf[n] = 0;
}

/// Collects what a shim listing call emits into `list`, each C item turned into a T by
/// `convert` (null leaves it out). Strings in an item die with the call, so are copied.
fn Gather(comptime C: type, comptime T: type, comptime convert: fn (Allocator, *const C) Allocator.Error!?T) type {
    return struct {
        allocator: Allocator,
        list: *std.ArrayList(T),

        fn emit(user: ?*anyopaque, item: ?*const anyopaque) callconv(.c) c_int {
            const self: *@This() = @ptrCast(@alignCast(user));
            self.list.ensureUnusedCapacity(self.allocator, 1) catch return 1;
            const converted = convert(self.allocator, @ptrCast(@alignCast(item))) catch return 1;
            if (converted) |t| self.list.appendAssumeCapacity(t);
            return 0;
        }
    };
}

/// As Gather, for a shim call that emits at most one item, as its last step
fn GatherOne(comptime C: type, comptime T: type, comptime convert: fn (Allocator, *const C) Allocator.Error!?T) type {
    return struct {
        allocator: Allocator,
        item: ?T = null,

        fn emit(user: ?*anyopaque, item: ?*const anyopaque) callconv(.c) c_int {
            const self: *@This() = @ptrCast(@alignCast(user));
            self.item = convert(self.allocator, @ptrCast(@alignCast(item))) catch return 1;
            return 0;
        }
    };
}

fn dupeString(allocator: Allocator, s: [*c]const u8) Allocator.Error!?[:0]u8 {
    if (s == null) return null;
    return try allocator.dupeSentinel(u8, std.mem.span(s), 0);
}

/// The name of a standard paper size `w` × `h` points, either way round
pub fn paperName(w: f32, h: f32) ?[]const u8 {
    const sizes = [_]struct { []const u8, f32, f32 }{
        .{ "A3", 842, 1191 },      .{ "A4", 595, 842 },     .{ "A5", 420, 595 },
        .{ "B5", 499, 709 },       .{ "Letter", 612, 792 }, .{ "Legal", 612, 1008 },
        .{ "Tabloid", 792, 1224 },
    };
    const short = @min(w, h);
    const long = @max(w, h);
    for (sizes) |p| {
        if (@abs(short - p[1]) <= 2 and @abs(long - p[2]) <= 2) return p[0];
    }
    return null;
}

pub const ExtractedImage = struct {
    bytes: []u8,
    format: enum {
        png,
        jpeg,

        pub fn extension(self: @This()) []const u8 {
            return switch (self) {
                .png => "png",
                .jpeg => "jpg",
            };
        }
    },
};

pub const SearchOptions = struct {
    case_sensitive: bool = false,
    /// Match the query only between word boundaries (a regexp MuPDF searches with)
    whole_words: bool = false,
    /// "cafe" finds "café"
    ignore_accents: bool = false,
    /// The query is a regular expression
    regex: bool = false,

    pub fn usesRegex(self: SearchOptions) bool {
        return self.regex or self.whole_words;
    }

    fn flags(self: SearchOptions) c_int {
        var f: c_int = 0;
        if (!self.case_sensitive) f |= mc.FZ_SEARCH_IGNORE_CASE;
        if (self.ignore_accents) f |= mc.FZ_SEARCH_IGNORE_DIACRITICS;
        if (self.usesRegex()) f |= mc.FZ_SEARCH_REGEXP;
        return f;
    }

    /// The needle MuPDF searches for `query`: the query itself, or a regexp built from it
    pub fn needle(self: SearchOptions, allocator: Allocator, query: []const u8) ![:0]u8 {
        if (!self.whole_words) return allocator.dupeSentinel(u8, query, 0);
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        try out.appendSlice(allocator, "\\b(?:");
        for (query) |ch| {
            if (!self.regex and std.mem.indexOfScalar(u8, "\\^$.|?*+()[]{}", ch) != null) {
                try out.append(allocator, '\\');
            }
            try out.append(allocator, ch);
        }
        try out.appendSlice(allocator, ")\\b");
        return out.toOwnedSliceSentinel(allocator, 0);
    }
};

pub const SearchMatch = struct {
    page_index: usize,
    /// Around the match on its first line
    rect: SelectionRect,
    /// Around it on each further line it spans
    more: []const SelectionRect = &.{},
    /// The text of the match's first line
    context: ?[:0]u8 = null,
    /// Byte range of the match within `context`
    match_start: usize = 0,
    match_len: usize = 0,

    /// Free what the match owns: `more` and `context`
    pub fn deinit(self: SearchMatch, allocator: Allocator) void {
        allocator.free(self.more);
        if (self.context) |cx| allocator.free(cx);
    }
};

/// An annotation's PDF subtype, numbered as MuPDF's `enum pdf_annot_type`
pub const AnnotType = enum(c_int) {
    unknown = mc.PDF_ANNOT_UNKNOWN,
    /// A sticky note: an icon holding text (PDF's Text)
    note = mc.PDF_ANNOT_TEXT,
    free_text = mc.PDF_ANNOT_FREE_TEXT,
    line = mc.PDF_ANNOT_LINE,
    square = mc.PDF_ANNOT_SQUARE,
    circle = mc.PDF_ANNOT_CIRCLE,
    polygon = mc.PDF_ANNOT_POLYGON,
    polyline = mc.PDF_ANNOT_POLY_LINE,
    highlight = mc.PDF_ANNOT_HIGHLIGHT,
    underline = mc.PDF_ANNOT_UNDERLINE,
    squiggly = mc.PDF_ANNOT_SQUIGGLY,
    strike_out = mc.PDF_ANNOT_STRIKE_OUT,
    /// An area marked for redaction, not yet applied
    redact = mc.PDF_ANNOT_REDACT,
    /// A picture, or a rubber stamp
    stamp = mc.PDF_ANNOT_STAMP,
    /// A caret marking where text is to be inserted, which its text says
    caret = mc.PDF_ANNOT_CARET,
    ink = mc.PDF_ANNOT_INK,
    file_attachment = mc.PDF_ANNOT_FILE_ATTACHMENT,
    widget = mc.PDF_ANNOT_WIDGET,
    _,

    /// The types edited alike
    pub const Kind = enum { other, markup, free_text, ink, widget, redact, stamp, note, caret, shape };

    pub fn kind(self: AnnotType) Kind {
        return switch (self) {
            .highlight, .underline, .squiggly, .strike_out => .markup,
            .line, .square, .circle, .polygon, .polyline => .shape,
            .free_text => .free_text,
            .ink => .ink,
            .widget => .widget,
            .redact => .redact,
            .stamp => .stamp,
            .note => .note,
            .caret => .caret,
            else => .other,
        };
    }

    /// What dragging an annotation or its handles does, each allowing those before it
    pub const Drag = enum { none, move, resize, stretch, turn };

    /// Whether annotations of this type can be dragged as `drag` says. Notes and carets
    /// keep their size; text resizes with its font; ellipses stretch but keep an upright
    /// box; drawings, lines, polygons and pictures turn, and rectangles turn into polygons.
    pub fn can(self: AnnotType, drag: Drag) bool {
        const most: Drag = switch (self) {
            .note, .caret => .move,
            .free_text => .resize,
            .circle => .stretch,
            .stamp, .ink, .line, .square, .polygon, .polyline => .turn,
            else => .none,
        };
        return @backingInt(drag) <= @backingInt(most);
    }
};

/// The shapes drawn, in the order of the toolbar's
pub const Shape = enum(u8) {
    arrow,
    rectangle,
    ellipse,
    /// Placed corner by corner, with `addPolygon`
    polygon,
};

pub const WidgetType = enum {
    none,
    text,
    checkbox,
    radiobutton,
    other,
};

pub const PageAnnot = struct {
    obj_num: i32,
    annot_type: AnnotType,
    widget_type: WidgetType,
    is_readonly: bool,
    rect: SelectionRect,
    color: [3]f32,
    font_size: f32,
    font_name: [16]u8 = @splat(0),
    /// Stroke width of an Ink annotation or a shape, in points
    border_width: f32 = 0.0,
    contents: ?[:0]u8,
    /// Who wrote it, if it says
    author: ?[:0]u8 = null,
    /// When it was last changed, in seconds since 1970; 0 if it doesn't say
    modified: i64 = 0,
    /// The annotation it answers, if it is a reply
    in_reply_to: i32 = 0,
    /// Whether `color` is the annotation's own
    has_color: bool = false,
};

/// Physical-pixel tile clip rectangle for `Document.renderPage`.
pub const Clip = mc.TpzIRect;

pub fn freePageAnnots(allocator: Allocator, annots: []PageAnnot) void {
    for (annots) |a| {
        if (a.contents) |s| allocator.free(s);
        if (a.author) |s| allocator.free(s);
    }
    if (annots.len > 0) allocator.free(annots);
}

const DisplayListEntry = struct {
    page_index: usize,
    dl: *mc.fz_display_list,
    last_used: u64,
};

allocator: Allocator,
io: Io,
root_ctx: *mc.TpzContext,
doc: *mc.TpzDoc,
page_sizes: []geometry.PageSizePt,
outline: ?[]OutlineItem = null,
/// Each page's label, looked up once on first use (main thread); null when the PDF has
/// none. Drawing them shouldn't wait on the document lock the render workers hold.
page_labels: ?[]?[:0]u8 = null,
page_labels_loaded: bool = false,
/// Structured text of the pages last hovered or selected (main thread only)
stext_cache: [4]?StextEntry = @splat(null),
stext_tick: u64 = 0,
page_links: []?[]PageLink,
/// Per-page annotation cache (GTK main thread only); dropped by invalidatePage/invalidateAllPages.
page_annots: []?[]PageAnnot,
is_pdf: bool,
/// Laid out by MuPDF (EPUB, MOBI, FB2…), so its pages follow the text size
is_reflowable: bool,

dl_mutex: Io.Mutex = .init,
dl_cache: std.ArrayList(DisplayListEntry) = .empty,
dl_tick: u64 = 0,
/// Pages whose display list a worker is currently building (guarded by dl_mutex)
dl_building: std.ArrayList(usize) = .empty,
/// Signalled when a build finishes, waking workers waiting on the same page
dl_built: Io.Condition = .init,
/// Bumped by every invalidation, so a build that started before one is not cached
dl_epoch: u64 = 0,
/// Annotation left out of rendering while it is edited in place
hidden_annot: ?AnnotRef = null,
/// What each undo step changed
steps: std.ArrayList(Step) = .empty,
/// Where each page went in the last change to the pages (its undo or redo included):
/// page `i` before it is page `page_map[i]` after, or null if it went. Null when not
/// known.
page_map: ?[]?usize = null,
/// As `page_map`, but null too for the pages turned, whose renders no longer fit them
render_map: ?[]?usize = null,
/// The undo position after the last edit, undo or redo
undo_pos: c_int = 0,
/// The modification date was set by hand since the last save: saving keeps it
mod_date_set: bool = false,
/// An EPUB's title, read by epubTitle as MuPDF's drops its non-ASCII letters
epub_title: ?[]u8 = null,
/// Why the last edit, undo, save or change to the pages failed, as MuPDF told. Written
/// on the main thread only: the render workers' calls record no errors.
last_error: [256]u8 = @splat(0),
/// Told of every change made through this handle, once it is made
on_change: ?ChangeListener = null,

pub const AnnotRef = struct {
    page_index: usize,
    obj_num: i32,

    pub fn eql(a: AnnotRef, b: AnnotRef) bool {
        return a.page_index == b.page_index and a.obj_num == b.obj_num;
    }
};

pub const OpenError = error{
    ContextInitFailed,
    NeedsPassword,
    OpenFailed,
    PageSizeFailed,
    OutOfMemory,
};

/// Open `path_z`; reflowable documents get MuPDF's default layout
pub fn open(
    allocator: Allocator,
    io: Io,
    path_z: [:0]const u8,
    password_z: ?[:0]const u8,
    err_buf: []u8,
) OpenError!*Document {
    return openWithLayout(allocator, io, path_z, password_z, .{}, err_buf);
}

/// How reflowable documents (EPUB, MOBI, FB2…) are laid out
pub const BookLayout = struct {
    /// Text size, in points; 0 keeps MuPDF's default
    em: f32 = 0,
    /// Styled by the book's own stylesheets: off, by MuPDF's alone
    document_css: bool = true,
    /// A stylesheet over the book's own
    css: ?[*:0]const u8 = null,
};

/// What is kept for each page: its size, and its links and annotations once read
const PageTables = struct {
    sizes: []geometry.PageSizePt,
    links: []?[]PageLink,
    annots: []?[]PageAnnot,

    /// Tables for `count_i` pages, sized from the document. With `err_buf` null, sizes
    /// that can't be read are `fallback_page_size` rather than an error.
    fn load(allocator: Allocator, root_ctx: *mc.TpzContext, c_doc: *mc.TpzDoc, count_i: c_int, err_buf: ?[]u8) error{ OutOfMemory, PageSizeFailed }!PageTables {
        const count: usize = if (count_i > 0) @intCast(count_i) else 0;
        const sizes = try allocator.alloc(geometry.PageSizePt, count);
        errdefer allocator.free(sizes);
        @memset(sizes, fallback_page_size);
        if (count > 0) {
            const eb: []u8 = err_buf orelse &.{};
            if (mc.tpz_doc_load_page_sizes(root_ctx, c_doc, @ptrCast(sizes.ptr), count_i, errBufPtr(eb), eb.len) != 0) {
                if (err_buf != null) return error.PageSizeFailed;
                @memset(sizes, fallback_page_size);
            }
        }
        for (sizes) |*sz| {
            if (!(sz.width > 1)) sz.width = fallback_page_size.width;
            if (!(sz.height > 1)) sz.height = fallback_page_size.height;
        }

        const links = try allocator.alloc(?[]PageLink, count);
        errdefer allocator.free(links);
        const annots = try allocator.alloc(?[]PageAnnot, count);
        @memset(links, null);
        @memset(annots, null);
        return .{ .sizes = sizes, .links = links, .annots = annots };
    }

    fn free(self: PageTables, allocator: Allocator) void {
        allocator.free(self.sizes);
        allocator.free(self.links);
        allocator.free(self.annots);
    }
};

/// Open `path_z`, laying it out as `book` says when it is reflowable
pub fn openWithLayout(
    allocator: Allocator,
    io: Io,
    path_z: [:0]const u8,
    password_z: ?[:0]const u8,
    book: BookLayout,
    err_buf: []u8,
) OpenError!*Document {
    const root_ctx = mc.tpz_context_new(256 * 1024 * 1024) orelse return error.ContextInitFailed;
    errdefer mc.tpz_context_free(root_ctx);

    var info: mc.TpzDocInfo = .{};
    const c_doc = mc.tpz_doc_open(
        root_ctx,
        path_z.ptr,
        if (password_z) |pw| pw.ptr else null,
        book.em,
        @intFromBool(book.document_css),
        book.css,
        &info,
        errBufPtr(err_buf),
        err_buf.len,
    ) orelse {
        if (info.needs_password != 0) return error.NeedsPassword;
        return error.OpenFailed;
    };
    errdefer mc.tpz_doc_close(root_ctx, c_doc);

    const tables = try PageTables.load(allocator, root_ctx, c_doc, info.page_count, err_buf);
    errdefer tables.free(allocator);

    const self = try allocator.create(Document);
    self.* = .{
        .allocator = allocator,
        .io = io,
        .root_ctx = root_ctx,
        .doc = c_doc,
        .page_sizes = tables.sizes,
        .page_links = tables.links,
        .page_annots = tables.annots,
        .is_pdf = info.is_pdf != 0,
        .is_reflowable = info.is_reflowable != 0,
    };
    var format_buf: [16]u8 = undefined;
    const format = self.metadata("format", &format_buf) orelse "";
    if (std.mem.startsWith(u8, format, "EPUB")) self.epub_title = epubTitle(allocator, io, path_z);
    return self;
}

/// Why the last edit, undo, save or change to the pages failed; empty when MuPDF didn't say
pub fn lastError(self: *const Document) []const u8 {
    return std.mem.sliceTo(&self.last_error, 0);
}

/// Forget the last error once it has been shown, so a later failure that never reached
/// MuPDF can't repeat it
pub fn clearError(self: *Document) void {
    self.last_error[0] = 0;
}

/// `last_error`, cleared, for a shim call to fill
fn errBuf(self: *Document) [*c]u8 {
    self.clearError();
    return &self.last_error;
}

/// What a change touched, as told to `on_change`
pub const Change = union(enum) {
    /// The content (drawing, annotations) of these pages
    pages: []const usize,
    /// The content of any page
    all_pages,
    /// The pages themselves: their number, order, sizes or rotation; `page_map` and
    /// `render_map` tell where each went
    layout,
    metadata,
    /// The bookmarks: `getOutline` reads them again
    outline,
};

pub const ChangeListener = struct {
    context: *anyopaque,
    func: *const fn (context: *anyopaque, change: Change) void,
};

fn notify(self: *Document, change: Change) void {
    if (self.on_change) |l| l.func(l.context, change);
}

pub fn deinit(self: *Document) void {
    self.dropStext(null);
    self.dropSteps(0);
    self.steps.deinit(self.allocator);
    self.setPageMap(null, &.{});
    self.dropLabelsAndOutline();
    for (self.page_links) |maybe_links| {
        if (maybe_links) |links| freeLinks(self.allocator, links);
    }
    self.allocator.free(self.page_links);
    for (self.page_annots) |cached| {
        if (cached) |annots| freePageAnnots(self.allocator, annots);
    }
    self.allocator.free(self.page_annots);
    for (self.dl_cache.items) |entry| {
        mupdf.dropDisplayList(self.root_ctx, entry.dl);
    }
    self.dl_cache.deinit(self.allocator);
    self.dl_building.deinit(self.allocator);
    self.allocator.free(self.page_sizes);
    if (self.epub_title) |t| self.allocator.free(t);
    mc.tpz_doc_close(self.root_ctx, self.doc);
    mc.tpz_context_free(self.root_ctx);
    self.allocator.destroy(self);
}

/// The document's own title from its metadata, trimmed, or null if it has none
pub fn title(self: *Document, buf: []u8) ?[]const u8 {
    return self.metadata("info:Title", buf);
}

/// Set metadata `key` ("info:Author"…) to `value`, a change to save like any other
pub fn setMetadata(self: *Document, key: [*:0]const u8, value: [:0]const u8) !void {
    if (mc.tpz_doc_set_metadata(self.root_ctx, self.doc, key, value.ptr) != 0) return error.MetadataFailed;
    if (std.mem.eql(u8, std.mem.span(key), "info:ModDate")) self.mod_date_set = true;
    self.notify(.metadata);
}

/// Metadata `key` holding a PDF date ("info:CreationDate"…), as seconds since 1970, or
/// null if it has none
pub fn date(self: *Document, key: [*:0]const u8) ?i64 {
    var buf: [64]u8 = undefined;
    const text = self.metadata(key, &buf) orelse return null;
    // metadata() trims, but the text is still within buf, NUL-terminated after it
    return mupdf.parseDate(self.root_ctx, @ptrCast(text.ptr));
}

/// Set metadata `key` to the PDF date `seconds` since 1970, as setMetadata does
pub fn setDate(self: *Document, key: [*:0]const u8, seconds: i64) !void {
    var buf: [32]u8 = undefined;
    const text = mupdf.formatDate(self.root_ctx, seconds, &buf) orelse return error.MetadataFailed;
    try self.setMetadata(key, text);
}

/// MuPDF metadata `key` ("format", "encryption", "info:Author"…), trimmed, or null
pub fn metadata(self: *Document, key: [*:0]const u8, buf: []u8) ?[]const u8 {
    const text = if (self.epub_title != null and std.mem.eql(u8, std.mem.span(key), "info:Title")) text: {
        const n = @min(self.epub_title.?.len, buf.len);
        @memcpy(buf[0..n], self.epub_title.?[0..n]);
        break :text buf[0..n];
    } else text: {
        if (mc.tpz_doc_metadata(self.root_ctx, self.doc, key, buf.ptr, buf.len) == 0) return null;
        break :text std.mem.sliceTo(buf, 0);
    };
    const t = std.mem.trim(u8, text, " \t\r\n");
    return if (t.len > 0) t else null;
}

/// The <dc:title> of the EPUB at `path`, from the package file META-INF/container.xml
/// names; null when anything is missing
fn epubTitle(allocator: Allocator, io: Io, path: []const u8) ?[]u8 {
    const file = Io.Dir.cwd().openFile(io, path, .{}) catch return null;
    defer file.close(io);
    var read_buf: [4096]u8 = undefined;
    var reader = file.reader(io, &read_buf);
    const container = zipEntry(allocator, &reader, "META-INF/container.xml") orelse return null;
    defer allocator.free(container);
    const opf_path = xmlAttr(container, "rootfile", "full-path") orelse return null;
    const opf = zipEntry(allocator, &reader, opf_path) orelse return null;
    defer allocator.free(opf);
    const text = xmlText(opf, "dc:title") orelse xmlText(opf, "title") orelse return null;
    return xmlUnescape(allocator, text);
}

/// The contents of the zip entry `name`, if there is one and it is small
fn zipEntry(allocator: Allocator, reader: *Io.File.Reader, name: []const u8) ?[]u8 {
    var it = std.zip.Iterator.init(reader) catch return null;
    var name_buf: [256]u8 = undefined;
    while (it.next() catch return null) |entry| {
        const entry_name = entry.getFilename(reader, &name_buf, .{}) catch continue;
        if (!std.mem.eql(u8, entry_name, name)) continue;
        if (entry.uncompressed_size > 1 << 22) return null;
        const out = allocator.alloc(u8, @intCast(entry.uncompressed_size)) catch return null;
        var w: Io.Writer = .fixed(out);
        entry.extractTo(reader, &w) catch {
            allocator.free(out);
            return null;
        };
        return out;
    }
    return null;
}

/// What follows the name of the first element `tag` in `xml`
fn xmlFind(xml: []const u8, tag: []const u8) ?[]const u8 {
    var i: usize = 0;
    while (std.mem.indexOfScalarPos(u8, xml, i, '<')) |at| : (i = at + 1) {
        const rest = xml[at + 1 ..];
        if (!std.mem.startsWith(u8, rest, tag) or rest.len == tag.len) continue;
        // Not a longer name that starts alike
        switch (rest[tag.len]) {
            ' ', '\t', '\r', '\n', '/', '>' => return rest[tag.len..],
            else => {},
        }
    }
    return null;
}

/// The value of attribute `attr` of the first element `tag` in `xml`, as written
fn xmlAttr(xml: []const u8, tag: []const u8, attr: []const u8) ?[]const u8 {
    const rest = xmlFind(xml, tag) orelse return null;
    const head = rest[0 .. std.mem.indexOfScalar(u8, rest, '>') orelse return null];
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, head, i, attr)) |at| : (i = at + 1) {
        if (at == 0 or !std.ascii.isWhitespace(head[at - 1])) continue;
        const after = std.mem.trimStart(u8, head[at + attr.len ..], " \t\r\n");
        if (after.len == 0 or after[0] != '=') continue;
        const value = std.mem.trimStart(u8, after[1..], " \t\r\n");
        if (value.len == 0 or (value[0] != '"' and value[0] != '\'')) return null;
        const end = std.mem.indexOfScalarPos(u8, value, 1, value[0]) orelse return null;
        return value[1..end];
    }
    return null;
}

/// The text of the first element `tag` in `xml`, as written
fn xmlText(xml: []const u8, tag: []const u8) ?[]const u8 {
    const rest = xmlFind(xml, tag) orelse return null;
    const open_end = std.mem.indexOfScalar(u8, rest, '>') orelse return null;
    if (open_end > 0 and rest[open_end - 1] == '/') return null;
    const body = rest[open_end + 1 ..];
    return body[0 .. std.mem.indexOfScalar(u8, body, '<') orelse return null];
}

/// `text` with its character and entity references replaced
fn xmlUnescape(allocator: Allocator, text: []const u8) ?[]u8 {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    var i: usize = 0;
    while (std.mem.indexOfScalarPos(u8, text, i, '&')) |amp| {
        const end = std.mem.indexOfScalarPos(u8, text, amp, ';') orelse break;
        const ref = text[amp + 1 .. end];
        const entities = [_]struct { []const u8, []const u8 }{ .{ "amp", "&" }, .{ "lt", "<" }, .{ "gt", ">" }, .{ "quot", "\"" }, .{ "apos", "'" } };
        var buf: [4]u8 = undefined;
        const char: []const u8 = for (entities) |e| {
            if (std.mem.eql(u8, ref, e[0])) break e[1];
        } else if (ref.len > 1 and ref[0] == '#') char: {
            const hex = ref[1] == 'x' or ref[1] == 'X';
            const cp = std.fmt.parseInt(u21, ref[if (hex) 2 else 1..], if (hex) 16 else 10) catch break :char text[amp .. end + 1];
            break :char buf[0 .. std.unicode.utf8Encode(cp, &buf) catch break :char text[amp .. end + 1]];
        } else text[amp .. end + 1];
        out.appendSlice(allocator, text[i..amp]) catch return null;
        out.appendSlice(allocator, char) catch return null;
        i = end + 1;
    }
    out.appendSlice(allocator, text[i..]) catch return null;
    return out.toOwnedSlice(allocator) catch null;
}

fn loadPageLabels(self: *Document) void {
    if (self.page_labels_loaded) return;
    self.page_labels_loaded = true;
    var list: std.ArrayList(?[:0]u8) = .empty;
    var gather: Gather(u8, ?[:0]u8, pageLabelItem) = .{ .allocator = self.allocator, .list = &list };
    const rc = mc.tpz_doc_page_labels(self.root_ctx, self.doc, @TypeOf(gather).emit, &gather);
    const labels = list.toOwnedSlice(self.allocator) catch {
        for (list.items) |l| if (l) |s| self.allocator.free(s);
        list.deinit(self.allocator);
        return;
    };
    if (rc == 0 and labels.len == self.pageCount()) {
        // Only labels that differ from the page number are kept
        var any = false;
        for (labels, 1..) |*l, num| {
            var num_buf: [24]u8 = undefined;
            if (std.mem.eql(u8, l.*.?, std.fmt.bufPrint(&num_buf, "{d}", .{num}) catch "")) {
                self.allocator.free(l.*.?);
                l.* = null;
            } else any = true;
        }
        if (any) {
            self.page_labels = labels;
            return;
        }
    }
    for (labels) |l| if (l) |s| self.allocator.free(s);
    self.allocator.free(labels);
}

fn pageLabelItem(allocator: Allocator, label: *const u8) Allocator.Error!??[:0]u8 {
    return try allocator.dupeSentinel(u8, std.mem.span(@as([*:0]const u8, @ptrCast(label))), 0);
}

/// Page `index`'s label, such as "iv" or "A-3", or null when the PDF has no labels or
/// the label is just the page number
pub fn pageLabel(self: *Document, index: usize) ?[:0]const u8 {
    self.loadPageLabels();
    const labels = self.page_labels orelse return null;
    return if (index < labels.len) labels[index] else null;
}

/// Whether some page has a label other than its number
pub fn hasPageLabels(self: *Document) bool {
    self.loadPageLabels();
    return self.page_labels != null;
}

/// The first page labelled `label`, or null if none is. Pages whose label is their
/// number match it too.
pub fn findPageLabel(self: *Document, label: []const u8) ?usize {
    self.loadPageLabels();
    const labels = self.page_labels orelse return null;
    var num_buf: [24]u8 = undefined;
    for (labels, 0..) |l, i| {
        const name = l orelse (std.fmt.bufPrint(&num_buf, "{d}", .{i + 1}) catch continue);
        if (std.mem.eql(u8, name, label)) return i;
    }
    return null;
}

fn outlineItem(allocator: Allocator, raw: *const mc.TpzOutlineItem) Allocator.Error!?OutlineItem {
    return .{
        .title = (try dupeString(allocator, raw.title)).?,
        .page = if (raw.page >= 0) @intCast(raw.page) else null,
        .y_pt = raw.y_pt,
        .depth = @intCast(@max(raw.depth, 0)),
        .obj = raw.obj_num,
        .open = raw.open != 0,
    };
}

fn freeOutline(allocator: Allocator, items: []const OutlineItem) void {
    for (items) |it| allocator.free(it.title);
    allocator.free(items);
}

/// Load and cache the document's Table of Contents (main thread).
pub fn getOutline(self: *Document) []const OutlineItem {
    if (self.outline) |cached| return cached;
    var items: std.ArrayList(OutlineItem) = .empty;
    var gather: Gather(mc.TpzOutlineItem, OutlineItem, outlineItem) = .{ .allocator = self.allocator, .list = &items };
    const rc = mc.tpz_doc_load_outline(self.root_ctx, self.doc, @TypeOf(gather).emit, &gather);
    const owned = items.toOwnedSlice(self.allocator) catch {
        for (items.items) |it| self.allocator.free(it.title);
        items.deinit(self.allocator);
        self.outline = &.{};
        return &.{};
    };
    if (rc != 0) {
        freeOutline(self.allocator, owned);
        self.outline = &.{};
    } else self.outline = owned;
    return self.outline.?;
}

/// An entry of a PDF's layer list: a heading, or a layer turned on or off alone or, as a
/// radio, one of a group
pub const Layer = struct {
    text: [:0]u8,
    depth: u32,
    kind: Kind,
    shown: bool,
    /// It can't be turned on or off
    locked: bool,

    pub const Kind = enum { label, checkbox, radio };
};

fn layer(allocator: Allocator, raw: *const mc.TpzLayer) Allocator.Error!?Layer {
    return .{
        .text = try allocator.dupeSentinel(u8, std.mem.span(raw.text), 0),
        .depth = @intCast(@max(0, raw.depth)),
        .kind = switch (raw.kind) {
            mc.PDF_LAYER_UI_CHECKBOX => .checkbox,
            mc.PDF_LAYER_UI_RADIOBOX => .radio,
            else => .label,
        },
        .shown = raw.shown != 0,
        .locked = raw.locked != 0,
    };
}

/// The PDF's layer list, none for other documents; free it with `freeLayers`
pub fn layers(self: *Document, allocator: Allocator) ![]Layer {
    var items: std.ArrayList(Layer) = .empty;
    var gather: Gather(mc.TpzLayer, Layer, layer) = .{ .allocator = allocator, .list = &items };
    const rc = mc.tpz_doc_layers(self.root_ctx, self.doc, @TypeOf(gather).emit, &gather);
    const owned = items.toOwnedSlice(allocator) catch |err| {
        for (items.items) |it| allocator.free(it.text);
        items.deinit(allocator);
        return err;
    };
    if (rc != 0) {
        freeLayers(allocator, owned);
        allocator.free(owned);
        return error.LayersFailed;
    }
    return owned;
}

pub fn freeLayers(allocator: Allocator, items: []const Layer) void {
    for (items) |it| allocator.free(it.text);
    allocator.free(items);
}

/// Show layer entry `index` or hide it, as a click on its check box does; only the
/// drawing of the pages changes, which are to be rendered again
pub fn toggleLayer(self: *Document, index: usize) !void {
    if (mc.tpz_doc_toggle_layer(self.root_ctx, self.doc, @intCast(index)) != 0) return error.LayerFailed;
    self.invalidateAllPages();
}

fn pageLink(allocator: Allocator, raw: *const mc.TpzLink) Allocator.Error!?PageLink {
    return .{
        .rect = as(SelectionRect, raw.rect),
        .target = if (try dupeString(allocator, raw.uri)) |uri|
            .{ .external = uri }
        else
            .{ .internal = .{ .page = @intCast(raw.target_page), .y_pt = raw.target_y_pt } },
    };
}

fn freeLinks(allocator: Allocator, links: []const PageLink) void {
    for (links) |lnk| switch (lnk.target) {
        .external => |uri| allocator.free(uri),
        .internal => {},
    };
    allocator.free(links);
}

/// Lazily load and cache interactive links for `page_index` (main thread).
/// The links of `page_index` if they are listed already: nothing is read
pub fn cachedPageLinks(self: *const Document, page_index: usize) ?[]const PageLink {
    return if (page_index < self.page_links.len) self.page_links[page_index] else null;
}

pub fn getPageLinks(self: *Document, page_index: usize) []const PageLink {
    if (page_index >= self.page_links.len) return &.{};
    if (self.page_links[page_index]) |cached| return cached;
    var links: std.ArrayList(PageLink) = .empty;
    var gather: Gather(mc.TpzLink, PageLink, pageLink) = .{ .allocator = self.allocator, .list = &links };
    const rc = mc.tpz_doc_load_page_links(self.root_ctx, self.doc, @intCast(page_index), @TypeOf(gather).emit, &gather);
    const owned = links.toOwnedSlice(self.allocator) catch {
        for (links.items) |lnk| if (lnk.target == .external) self.allocator.free(lnk.target.external);
        links.deinit(self.allocator);
        self.page_links[page_index] = &.{};
        return &.{};
    };
    if (rc != 0) {
        freeLinks(self.allocator, owned);
        self.page_links[page_index] = &.{};
        return &.{};
    }
    self.page_links[page_index] = owned;
    return owned;
}

/// Whether `needle_z` can be searched for with `options` (a regexp may not compile)
pub fn searchNeedleValid(self: *Document, needle_z: [:0]const u8, options: SearchOptions) bool {
    return mc.tpz_search_needle_valid(self.root_ctx, needle_z.ptr, options.flags()) != 0;
}

fn searchMatch(allocator: Allocator, hit: *const mc.TpzSearchHit) Allocator.Error!?SearchMatch {
    const rects: []const SelectionRect = @ptrCast(hit.rects[0..@intCast(hit.rect_count)]);
    const more = try allocator.dupe(SelectionRect, rects[1..]);
    errdefer allocator.free(more);
    // The context is optional: a match keeps its place without one
    const context: ?mupdf.MatchContext = mupdf.matchContext(allocator, @ptrCast(@alignCast(hit.begin_line)), @ptrCast(@alignCast(hit.begin_ch)), @ptrCast(@alignCast(hit.end_line)), @ptrCast(@alignCast(hit.end_ch))) catch null;
    return .{
        .page_index = undefined,
        .rect = rects[0],
        .more = more,
        .context = if (context) |cx| cx.text else null,
        .match_start = if (context) |cx| cx.start else 0,
        .match_len = if (context) |cx| cx.len else 0,
    };
}

/// Search `page_index` for `needle_z`, appending the matches to `out`
pub fn searchPage(
    self: *Document,
    allocator: Allocator,
    page_index: usize,
    needle_z: [:0]const u8,
    options: SearchOptions,
    out: *std.ArrayList(SearchMatch),
) !void {
    if (needle_z.len == 0) return;
    // A cached page's text, or a passing one: a search shouldn't evict what is hovered
    const cached = self.cachedStext(page_index);
    const stext = cached orelse self.newStext(page_index, false) orelse return error.SearchFailed;
    defer if (cached == null) mupdf.dropStext(self.root_ctx, stext);
    return self.searchStext(allocator, stext, page_index, needle_z, options, out);
}

/// Search the text `stext` of `page_index`, as `searchPage` does
fn searchStext(
    self: *Document,
    allocator: Allocator,
    stext: *mc.fz_stext_page,
    page_index: usize,
    needle_z: [:0]const u8,
    options: SearchOptions,
    out: *std.ArrayList(SearchMatch),
) !void {
    const first = out.items.len;
    var gather: Gather(mc.TpzSearchHit, SearchMatch, searchMatch) = .{ .allocator = allocator, .list = out };
    const rc = mc.tpz_stext_search(self.root_ctx, stext, needle_z.ptr, options.flags(), @TypeOf(gather).emit, &gather);
    for (out.items[first..]) |*m| m.page_index = page_index;
    if (rc != 0) return error.SearchFailed;
}

/// Whether an image of `page_index` holds (x_pt, y_pt)
pub fn imageAt(self: *Document, page_index: usize, x_pt: f32, y_pt: f32) bool {
    const stext = self.stextFor(page_index) orelse return false;
    return mupdf.imageAt(stext, .{ .x = x_pt, .y = y_pt }) != null;
}

/// The topmost image at (x_pt, y_pt) on `page_index`: an embedded JPEG byte for byte,
/// anything else as a PNG at its full resolution. The caller frees `bytes` with
/// `allocator`.
pub fn extractImage(self: *Document, allocator: Allocator, page_index: usize, x_pt: f32, y_pt: f32) !ExtractedImage {
    const stext = self.stextFor(page_index) orelse return error.NoImage;
    const image = mupdf.imageAt(stext, .{ .x = x_pt, .y = y_pt }) orelse return error.NoImage;
    if (mupdf.embeddedJpeg(self.root_ctx, image)) |jpeg| return .{ .bytes = try allocator.dupe(u8, jpeg), .format = .jpeg };
    var one: GatherOne(mc.TpzBytes, []u8, dupeBytes) = .{ .allocator = allocator };
    if (mc.tpz_image_png(self.root_ctx, image, @TypeOf(one).emit, &one) != 0) return error.NoImage;
    return .{ .bytes = one.item orelse return error.NoImage, .format = .png };
}

/// The fonts the document uses (empty if not a PDF), each once however many objects
/// share it, as subsets of one font often do. The caller frees the slice with `allocator`.
pub fn fonts(self: *Document, allocator: Allocator) ![]FontInfo {
    const Collect = struct {
        allocator: Allocator,
        ctx: *mc.TpzContext,
        list: std.ArrayList(FontInfo) = .empty,

        fn emit(user: ?*anyopaque, item: ?*const anyopaque) callconv(.c) c_int {
            const c: *@This() = @ptrCast(@alignCast(user));
            const fi: FontInfo = .fromFacts(c.ctx, @ptrCast(@alignCast(item)));
            c.list.append(c.allocator, fi) catch return 1;
            return 0;
        }
    };
    var collect: Collect = .{ .allocator = allocator, .ctx = self.root_ctx };
    const list = &collect.list;
    errdefer list.deinit(allocator);
    if (mc.tpz_doc_list_fonts(self.root_ctx, self.doc, Collect.emit, &collect) != 0) return error.FontsFailed;
    var n: usize = 0;
    for (list.items) |f| {
        const seen = for (list.items[0..n]) |kept| {
            if (std.meta.eql(kept, f)) break true;
        } else false;
        if (!seen) {
            list.items[n] = f;
            n += 1;
        }
    }
    list.shrinkRetainingCapacity(n);
    return list.toOwnedSlice(allocator);
}

/// Whether the PDF is linearized ("optimized" for the web)
pub fn isLinearized(self: *Document) bool {
    return mc.tpz_doc_is_linearized(self.root_ctx, self.doc) != 0;
}

/// Whether the PDF holds JavaScript, which this viewer never runs
pub fn hasJavaScript(self: *Document) bool {
    return mc.tpz_doc_has_javascript(self.root_ctx, self.doc) != 0;
}

/// Whether (x_pt, y_pt) on `page_index` lies on a line of text, which a drag would select
pub fn textAt(self: *Document, page_index: usize, x_pt: f32, y_pt: f32) bool {
    const stext = self.stextFor(page_index) orelse return false;
    return mupdf.lineAt(stext, .{ .x = x_pt, .y = y_pt }) != null;
}

pub const SnapMode = mupdf.SelectMode;

/// Widen the selection from `a` to `b` on `page_index`, in place, to whole words or lines
pub fn snapSelection(self: *Document, page_index: usize, a: *geometry.PointPt, b: *geometry.PointPt, mode: SnapMode) void {
    const stext = self.stextFor(page_index) orelse return;
    mupdf.snapSelection(self.root_ctx, stext, @ptrCast(a), @ptrCast(b), mode);
}

/// What a selection from one point to another takes: the text read between them, or that in
/// the box they are corners of
pub const SelectionShape = enum { flow, block };

/// Compute highlight rectangles for a text selection on `page_index` (in PDF points).
/// Caller owns the returned slice and must free it with `allocator.free`.
pub fn highlightSelection(
    self: *Document,
    allocator: Allocator,
    page_index: usize,
    ax: f32,
    ay: f32,
    bx: f32,
    by: f32,
    shape: SelectionShape,
) ![]SelectionRect {
    const stext = self.stextFor(page_index) orelse return &.{};
    const rects = switch (shape) {
        .flow => try mupdf.highlightSelection(allocator, self.root_ctx, stext, .{ .x = ax, .y = ay }, .{ .x = bx, .y = by }),
        .block => try mupdf.highlightArea(allocator, stext, .{ .x0 = @min(ax, bx), .y0 = @min(ay, by), .x1 = @max(ax, bx), .y1 = @max(ay, by) }),
    };
    return @ptrCast(rects);
}

fn selectionText(allocator: Allocator, text: *const u8) Allocator.Error!?[:0]u8 {
    const s = std.mem.span(@as([*:0]const u8, @ptrCast(text)));
    return if (s.len == 0) null else try allocator.dupeSentinel(u8, s, 0);
}

/// Extract UTF-8 text for a selection on `page_index` (in PDF points).
/// Caller owns the returned sentinel-terminated string and must free it with `allocator.free`.
pub fn copySelection(
    self: *Document,
    allocator: Allocator,
    page_index: usize,
    ax: f32,
    ay: f32,
    bx: f32,
    by: f32,
    shape: SelectionShape,
) !?[:0]u8 {
    const stext = self.stextFor(page_index) orelse return null;
    var one: GatherOne(u8, [:0]u8, selectionText) = .{ .allocator = allocator };
    if (mc.tpz_stext_copy(self.root_ctx, stext, .{ .x = ax, .y = ay }, .{ .x = bx, .y = by }, @intFromBool(shape == .block), @TypeOf(one).emit, &one) != 0) return error.OutOfMemory;
    return one.item;
}

/// How many words `wordsFrom` takes: enough to be found once in a book
const PLACE_WORDS = 6;

/// The first words on `page_index` from `y_pt` down, as a search matches them: joined by
/// single spaces over line ends too, and a word hyphenated over two lines whole. What to
/// look for to find the place again once the document is laid out anew; null if there
/// are fewer than three.
pub fn wordsFrom(self: *Document, allocator: Allocator, page_index: usize, y_pt: f32) ?[:0]u8 {
    if (page_index >= self.pageCount()) return null;
    const size = self.page_sizes[page_index];
    const text = (self.copySelection(allocator, page_index, 0.0, y_pt, size.width, size.height, .flow) catch null) orelse return null;
    defer allocator.free(text);

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    var n: usize = 0;
    var joined = false;
    var it = std.mem.tokenizeAny(u8, text, " \t\r\n");
    while (it.next()) |word| {
        if (!joined) {
            if (n == PLACE_WORDS) break;
            if (n > 0) out.append(allocator, ' ') catch return null;
            n += 1;
        }
        // Books are hyphenated at soft hyphens, which show where they break a line
        const soft_hyphen = "\u{AD}";
        joined = std.mem.endsWith(u8, word, soft_hyphen) and it.index < text.len and text[it.index] == '\n';
        out.appendSlice(allocator, word[0 .. word.len - if (joined) soft_hyphen.len else 0]) catch return null;
    }
    if (n < 3) return null;
    return out.toOwnedSliceSentinel(allocator, 0) catch null;
}

/// How far from the page it is expected `findNear` looks for a place: pages, or a
/// fraction of the document, the more
const PLACE_RADIUS = .{ .pages = 20, .divisor = 16 };

/// Where `words` (as `wordsFrom` gives them) are on the page closest to `near` that has
/// them, within `PLACE_RADIUS` of it. A search matches over lines but not pages, and a
/// new layout may break a page within the words, so the words before the break are
/// looked for too: the most of them, down to two. The match has no context.
pub fn findNear(self: *Document, allocator: Allocator, words: [:0]const u8, near: usize) ?SearchMatch {
    var found: std.ArrayList(SearchMatch) = .empty;
    defer {
        for (found.items) |m| m.deinit(allocator);
        found.deinit(allocator);
    }
    const buf = allocator.allocSentinel(u8, words.len, 0) catch return null;
    defer allocator.free(buf);
    const radius = @max(PLACE_RADIUS.pages, self.pageCount() / PLACE_RADIUS.divisor);
    for (0..radius + 1) |d| {
        // `near`, then the pages after and before it in turn
        for ([_]?usize{ near + d, if (d > 0 and d <= near) near - d else null }) |maybe| {
            const page = maybe orelse continue;
            if (page >= self.pageCount()) continue;
            const cached = self.cachedStext(page);
            const stext = cached orelse self.newStext(page, false) orelse continue;
            defer if (cached == null) mupdf.dropStext(self.root_ctx, stext);
            var len = words.len;
            while (true) {
                @memcpy(buf[0..len], words[0..len]);
                buf[len] = 0;
                self.searchStext(allocator, stext, page, buf[0..len :0], .{}, &found) catch {};
                if (found.items.len > 0) {
                    var first = found.items[0];
                    first.context = null; // freed with the rest
                    first.more = &.{};
                    return first;
                }
                len = std.mem.lastIndexOfScalar(u8, words[0..len], ' ') orelse break;
                if (std.mem.indexOfScalar(u8, words[0..len], ' ') == null) break;
            }
        }
    }
    return null;
}

/// A line of text on a page, as its first character styles it
pub const TextLine = struct {
    rect: SelectionRect,
    /// Where the first character sits on the baseline
    origin: geometry.PointPt,
    size: f32,
    color: [3]f32,
    /// In the order of the toolbar's font families
    family: enum(u8) { sans, serif, mono },
    text: [:0]u8,

    /// The band across the line's characters between its baseline and their x-height,
    /// which the lines above and below don't reach into: removing the text overlapping
    /// it removes this line alone
    pub fn band(self: TextLine) SelectionRect {
        return .{
            .x0 = self.rect.x0,
            .y0 = self.origin.y - self.size * 0.45,
            .x1 = self.rect.x1,
            .y1 = self.origin.y - self.size * 0.15,
        };
    }

    pub fn deinit(self: TextLine, allocator: Allocator) void {
        allocator.free(self.text);
    }
};

/// The horizontal line of text at (x_pt, y_pt) on `page_index`, if any. The caller owns
/// it and frees it with `deinit`.
pub fn lineAt(self: *Document, allocator: Allocator, page_index: usize, x_pt: f32, y_pt: f32) ?TextLine {
    const stext = self.stextFor(page_index) orelse return null;
    const line = mupdf.lineAt(stext, .{ .x = x_pt, .y = y_pt }) orelse return null;
    // Only text running left to right along the page can be retyped in place
    const first: *const mupdf.StextChar = line.first_char orelse return null;
    if (line.wmode != 0 or line.dir.x < 0.99) return null;
    const text = mupdf.lineText(allocator, line) catch return null;
    defer allocator.free(text);
    const ctx = mupdf.context(self.root_ctx);
    return .{
        .rect = as(SelectionRect, line.bbox),
        .origin = as(geometry.PointPt, first.origin),
        .size = first.size,
        .color = .{
            @as(f32, @floatFromInt((first.argb >> 16) & 0xff)) / 255.0,
            @as(f32, @floatFromInt((first.argb >> 8) & 0xff)) / 255.0,
            @as(f32, @floatFromInt(first.argb & 0xff)) / 255.0,
        },
        .family = if (mupdf.fontIsMonospaced(ctx, first.font) != 0)
            .mono
        else if (mupdf.fontIsSerif(ctx, first.font) != 0)
            .serif
        else
            .sans,
        .text = allocator.dupeSentinel(u8, std.mem.trimEnd(u8, text, " \t"), 0) catch return null,
    };
}

pub fn pageCount(self: *const Document) usize {
    return self.page_sizes.len;
}

pub fn isReflowable(self: *const Document) bool {
    return self.is_reflowable;
}

pub fn isPdf(self: *const Document) bool {
    return self.is_pdf;
}

/// Whether the PDF is encrypted, with a password to open it or restrictions
pub fn isEncrypted(self: *Document) bool {
    if (!self.is_pdf) return false;
    var buf: [128]u8 = undefined;
    const method = self.metadata("encryption", &buf) orelse return false;
    return !std.mem.eql(u8, method, "None");
}

pub fn hasUnsavedChanges(self: *Document) bool {
    return mc.tpz_doc_has_unsaved_changes(self.root_ctx, self.doc) != 0;
}

pub fn canSaveIncrementally(self: *Document) bool {
    return mc.tpz_doc_can_save_incrementally(self.root_ctx, self.doc) != 0;
}

fn dropCachedAnnots(self: *Document, page_index: usize) void {
    if (self.page_annots[page_index]) |annots| freePageAnnots(self.allocator, annots);
    self.page_annots[page_index] = null;
}

/// The structured text of `page_index`, recorded from its display list once and kept
/// while it is among the pages last used
fn stextFor(self: *Document, page_index: usize) ?*mc.fz_stext_page {
    if (self.cachedStext(page_index)) |stext| return stext;
    const stext = self.newStext(page_index, true) orelse return null;
    var slot = &self.stext_cache[0];
    for (&self.stext_cache) |*e| {
        if (e.* == null) {
            slot = e;
            break;
        }
        if (e.*.?.last_used < slot.*.?.last_used) slot = e;
    }
    if (slot.*) |old| mupdf.dropStext(self.root_ctx, old.stext);
    self.stext_tick += 1;
    slot.* = .{ .page_index = page_index, .stext = stext, .last_used = self.stext_tick };
    return stext;
}

fn cachedStext(self: *Document, page_index: usize) ?*mc.fz_stext_page {
    for (&self.stext_cache) |*e| if (e.*) |*entry| if (entry.page_index == page_index) {
        self.stext_tick += 1;
        entry.last_used = self.stext_tick;
        return entry.stext;
    };
    return null;
}

/// A new structured text of `page_index`, which the caller drops. With `cache_dl` the
/// page's display list is kept for rendering too; else a cached one is reused, or the
/// text, without images, read from the page.
fn newStext(self: *Document, page_index: usize, cache_dl: bool) ?*mc.fz_stext_page {
    if (page_index >= self.pageCount()) return null;
    const dl = if (cache_dl) self.acquireDisplayList(self.root_ctx, page_index) else blk: {
        self.dl_mutex.lockUncancelable(self.io);
        const cached = self.findCachedDisplayList(page_index);
        const kept = if (cached) |entry| mupdf.keepDisplayList(self.root_ctx, entry.dl) else null;
        self.dl_mutex.unlock(self.io);
        break :blk kept orelse return mc.tpz_doc_new_text(self.root_ctx, self.doc, @intCast(page_index));
    };
    defer if (dl) |d| mupdf.dropDisplayList(self.root_ctx, d);
    return mc.tpz_stext_new(self.root_ctx, dl orelse return null);
}

/// Drop the cached text of `page_index`, or of every page
fn dropStext(self: *Document, page_index: ?usize) void {
    for (&self.stext_cache) |*e| if (e.*) |entry| if (page_index == null or entry.page_index == page_index.?) {
        mupdf.dropStext(self.root_ctx, entry.stext);
        e.* = null;
    };
}

/// Evict the cached display list, text and annotations of `page_index`, so later renders
/// and lookups pick up its changes
pub fn invalidatePage(self: *Document, page_index: usize) void {
    self.dropCachedAnnots(page_index);
    self.dropDrawing(page_index);
}

/// Evict the cached display list of `page_index`, and the text recorded from it
fn dropDrawing(self: *Document, page_index: usize) void {
    self.dropStext(page_index);

    self.dl_mutex.lockUncancelable(self.io);
    defer self.dl_mutex.unlock(self.io);
    self.dl_epoch += 1;

    for (self.dl_cache.items, 0..) |entry, i| {
        if (entry.page_index == page_index) {
            const removed = self.dl_cache.swapRemove(i);
            mupdf.dropDisplayList(self.root_ctx, removed.dl);
            break;
        }
    }
}

/// Leave `annot` (or nothing, if null) out of rendering. Only the drawing of the pages
/// affected changes, not their annotations; render them again afterwards.
pub fn setHiddenAnnot(self: *Document, annot: ?AnnotRef) void {
    const old = self.hidden_annot;
    self.hidden_annot = annot;
    if (annot) |a| {
        mc.tpz_doc_hide_annot(self.root_ctx, self.doc, @intCast(a.page_index), a.obj_num);
    } else {
        mc.tpz_doc_hide_annot(self.root_ctx, self.doc, 0, 0);
    }
    if (old) |o| self.dropDrawing(o.page_index);
    if (annot) |a| self.dropDrawing(a.page_index);
}

/// Evict all cached display lists (e.g. after document-level undo/redo).
fn invalidateAllPages(self: *Document) void {
    for (0..self.page_annots.len) |i| self.dropCachedAnnots(i);
    self.dropStext(null);

    self.dl_mutex.lockUncancelable(self.io);
    defer self.dl_mutex.unlock(self.io);
    self.dl_epoch += 1;

    for (self.dl_cache.items) |entry| {
        mupdf.dropDisplayList(self.root_ctx, entry.dl);
    }
    self.dl_cache.clearRetainingCapacity();
}

pub fn canUndo(self: *Document) bool {
    return self.undoState().current > 0;
}

pub fn canRedo(self: *Document) bool {
    const st = self.undoState();
    return st.current < st.steps;
}

/// Where the undo history stands: `current` steps applied out of `steps`.
pub const UndoState = struct { current: c_int, steps: c_int };

pub fn undoState(self: *Document) UndoState {
    var st: UndoState = .{ .current = 0, .steps = 0 };
    mc.tpz_doc_undo_state(self.root_ctx, self.doc, &st.current, &st.steps);
    return st;
}

/// What an edit, undo or redo changed: one page's content, any page's, or the pages
/// themselves (their number, order, sizes or rotation)
pub const Changed = union(enum) {
    page: usize,
    any,
    pages,
    outline,

    /// What a step holding both `a` and `b` changed
    fn join(a: Changed, b: Changed) Changed {
        if (a == .outline and b == .outline) return .outline;
        // Laying the pages out again reads the outline again too
        if (a == .pages or b == .pages or a == .outline or b == .outline) return .pages;
        if (a == .page and b == .page and a.page == b.page) return a;
        return .any;
    }
};

/// An undo step: what it changed, and for a change to the pages, where each went
const Step = struct {
    changed: Changed,
    /// As `page_map`, owned
    page_map: ?[]?usize = null,
    /// The pages turned, owned
    turned: []usize = &.{},
};

/// Undo the last step; returns what it changed. When the pages changed, their sizes
/// and count are already current again, and `page_map` tells where each went.
pub fn undo(self: *Document) !Changed {
    const step = self.stepAt(self.undoState().current - 1);
    // Back to where each page was: the step's map turned round
    const map: ?[]?usize = if (step.changed == .pages) invertPageMap(self.allocator, step.page_map, self.pageCount()) else null;
    const rc = mc.tpz_doc_undo(self.root_ctx, self.doc, 0, self.errBuf(), self.last_error.len);
    if (rc != 0) {
        if (map) |m| self.allocator.free(m);
        return error.UndoFailed;
    }
    self.undo_pos = self.undoState().current;
    try self.invalidate(step.changed, map, step.turned);
    self.notifyStep(step.changed);
    return step.changed;
}

/// Redo the next step; returns what it changed, as `undo`
pub fn redo(self: *Document) !Changed {
    const step = self.stepAt(self.undoState().current);
    const map: ?[]?usize = if (step.page_map) |m| self.allocator.dupe(?usize, m) catch null else null;
    const rc = mc.tpz_doc_undo(self.root_ctx, self.doc, 1, self.errBuf(), self.last_error.len);
    if (rc != 0) {
        if (map) |m| self.allocator.free(m);
        return error.RedoFailed;
    }
    self.undo_pos = self.undoState().current;
    try self.invalidate(step.changed, map, step.turned);
    self.notifyStep(step.changed);
    return step.changed;
}

fn notifyStep(self: *Document, changed: Changed) void {
    switch (changed) {
        .page => |p| self.notify(.{ .pages = &.{p} }),
        .any => self.notify(.all_pages),
        .pages => self.notify(.layout),
        .outline => self.notify(.outline),
    }
}

fn stepAt(self: *const Document, step: c_int) Step {
    if (step < 0 or step >= self.steps.items.len) return .{ .changed = .any };
    return self.steps.items[@intCast(step)];
}

/// `map`, from `count` pages after a change, back to the pages before it; owned
fn invertPageMap(allocator: Allocator, map: ?[]const ?usize, count: usize) ?[]?usize {
    const m = map orelse return null;
    const inverse = allocator.alloc(?usize, count) catch return null;
    @memset(inverse, null);
    for (m, 0..) |to, from| if (to) |t| if (t < count) {
        inverse[t] = from;
    };
    return inverse;
}

/// Takes `map` (with `changed` .pages)
fn invalidate(self: *Document, changed: Changed, map: ?[]?usize, turned: []const usize) Allocator.Error!void {
    switch (changed) {
        .page => |p| self.invalidatePage(p),
        .any => self.invalidateAllPages(),
        .pages => return self.refreshPages(map, turned),
        .outline => self.dropOutline(),
    }
    if (map) |m| self.allocator.free(m);
}

/// Takes `map`
fn setPageMap(self: *Document, map: ?[]?usize, turned: []const usize) void {
    if (self.page_map) |m| self.allocator.free(m);
    if (self.render_map) |m| self.allocator.free(m);
    self.page_map = map;
    self.render_map = if (map) |m| self.allocator.dupe(?usize, m) catch null else null;
    if (self.render_map) |m| for (turned) |p| if (p < m.len) {
        m[p] = null;
    };
}

/// After an edit of `page_index`: drop what showed it, note the page against the undo
/// step the edit made or joined, and tell `on_change`
fn edited(self: *Document, page_index: usize) void {
    self.invalidatePage(page_index);
    self.noteStep(.{ .page = page_index }, null, &.{});
    self.notify(.{ .pages = &.{page_index} });
}

/// Note what an edit changed against the undo step it made or joined; takes `page_map`
/// and `turned`
fn noteStep(self: *Document, changed: Changed, page_map: ?[]?usize, turned: []usize) void {
    const pos = self.undoState().current;
    const joined = pos == self.undo_pos and pos > 0;
    self.undo_pos = pos;
    const n: usize = @intCast(pos);
    if (joined and self.steps.items.len >= n) {
        self.dropSteps(n);
        const last = &self.steps.items[n - 1];
        last.changed = last.changed.join(changed);
        // Two changes in one step: where the pages went is no longer known
        if (last.page_map) |m| self.allocator.free(m);
        last.page_map = null;
        self.allocator.free(last.turned);
        last.turned = &.{};
        freeStep(self.allocator, .{ .changed = changed, .page_map = page_map, .turned = turned });
        return;
    }
    // A new step, replacing any that could have been redone
    const step: Step = .{ .changed = changed, .page_map = page_map, .turned = turned };
    if (n == 0) return freeStep(self.allocator, step);
    self.dropSteps(@min(self.steps.items.len, n - 1));
    while (self.steps.items.len + 1 < n) self.steps.append(self.allocator, .{ .changed = .any }) catch return freeStep(self.allocator, step);
    self.steps.append(self.allocator, step) catch freeStep(self.allocator, step);
}

/// Drop the steps from `keep` on
fn dropSteps(self: *Document, keep: usize) void {
    if (keep >= self.steps.items.len) return;
    for (self.steps.items[keep..]) |step| freeStep(self.allocator, step);
    self.steps.shrinkRetainingCapacity(keep);
}

fn freeStep(allocator: Allocator, step: Step) void {
    if (step.page_map) |m| allocator.free(m);
    allocator.free(step.turned);
}

/// After the pages changed, each going where `map` says (taken) and `turned` turned:
/// count them and read their sizes again, and drop everything kept by page index (links,
/// annotations, text, display lists, labels, outline)
fn refreshPages(self: *Document, map: ?[]?usize, turned: []const usize) Allocator.Error!void {
    self.setPageMap(map, turned);
    self.invalidateAllPages();
    self.hidden_annot = null;

    const tables = PageTables.load(self.allocator, self.root_ctx, self.doc, mc.tpz_doc_recount_pages(self.root_ctx, self.doc), null) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.PageSizeFailed => unreachable,
    };
    for (self.page_links) |maybe_links| if (maybe_links) |links| freeLinks(self.allocator, links);
    // page_annots was emptied by invalidateAllPages
    (PageTables{ .sizes = self.page_sizes, .links = self.page_links, .annots = self.page_annots }).free(self.allocator);
    self.page_sizes = tables.sizes;
    self.page_links = tables.links;
    self.page_annots = tables.annots;

    self.dropLabelsAndOutline();
}

fn dropLabelsAndOutline(self: *Document) void {
    if (self.page_labels) |labels| {
        for (labels) |l| if (l) |s| self.allocator.free(s);
        self.allocator.free(labels);
    }
    self.page_labels = null;
    self.page_labels_loaded = false;
    self.dropOutline();
}

fn dropOutline(self: *Document) void {
    if (self.outline) |items| freeOutline(self.allocator, items);
    self.outline = null;
}

/// Make the PDF's bookmarks `items`, depth first, as one undo step. An item from
/// `getOutline` keeps what else it holds; a new one (`obj` 0) goes to its page. The
/// items may be those of `getOutline`, which this frees.
pub fn setOutline(self: *Document, items: []const OutlineItem) !void {
    if (!self.is_pdf) return error.NotPdf;
    const raw = try self.allocator.alloc(mc.TpzOutlineItem, items.len);
    defer self.allocator.free(raw);
    for (items, raw) |it, *r| r.* = .{
        .title = it.title.ptr,
        .page = if (it.page) |p| @intCast(p) else -1,
        .y_pt = it.y_pt,
        .depth = @intCast(it.depth),
        .obj_num = it.obj,
        .open = @intFromBool(it.open),
    };
    if (mc.tpz_doc_set_outline(self.root_ctx, self.doc, raw.ptr, @intCast(raw.len), self.errBuf(), self.last_error.len) != 0) return error.OutlineFailed;
    self.dropOutline();
    self.noteStep(.outline, null, &.{});
    self.notify(.outline);
}

/// After a change to the pages, each going where `map` says (taken), `turned` turned
fn pagesChanged(self: *Document, map: ?[]?usize, turned: []const usize) Allocator.Error!void {
    const copy: ?[]?usize = if (map) |m| self.allocator.dupe(?usize, m) catch null else null;
    // Without the turned pages noted, undo would show their old renders on them
    if (self.allocator.dupe(usize, turned)) |t| {
        self.noteStep(.pages, map, t);
    } else |_| {
        if (map) |m| self.allocator.free(m);
        self.noteStep(.pages, null, &.{});
    }
    try self.refreshPages(copy, turned);
    self.notify(.layout);
}

/// A map of the `count` pages, each staying where it is; owned
fn identityPageMap(self: *const Document, count: usize) ?[]?usize {
    const map = self.allocator.alloc(?usize, count) catch return null;
    for (map, 0..) |*to, i| to.* = i;
    return map;
}

/// A map of the pages, those from `at` on moving `by` further
fn shiftedPageMap(self: *const Document, at: usize, by: usize) ?[]?usize {
    const map = self.identityPageMap(self.pageCount()) orelse return null;
    for (map[at..]) |*to| to.* = to.*.? + by;
    return map;
}

/// `pages` as MuPDF takes them, checked to be pages of the document; the caller frees them
fn pageIndices(self: *const Document, pages: []const usize) ![]c_int {
    const idx = try self.allocator.alloc(c_int, pages.len);
    for (pages, idx) |p, *i| {
        if (p >= self.pageCount()) {
            self.allocator.free(idx);
            return error.NoSuchPage;
        }
        i.* = @intCast(p);
    }
    return idx;
}

/// Make the pages those at `order`, in that order, as one undo step: a page left out
/// is deleted. At least one page has to stay.
fn rearrangePages(self: *Document, order: []const usize) !void {
    if (order.len == 0) return error.PagesFailed;
    const idx = try self.pageIndices(order);
    defer self.allocator.free(idx);
    if (mc.tpz_doc_rearrange_pages(self.root_ctx, self.doc, idx.ptr, @intCast(idx.len), self.errBuf(), self.last_error.len) != 0) return error.PagesFailed;
    const map: ?[]?usize = self.allocator.alloc(?usize, self.pageCount()) catch null;
    if (map) |m| {
        @memset(m, null);
        for (order, 0..) |from, to| m[from] = to;
    }
    try self.pagesChanged(map, &.{});
}

/// `pages` as a mask over the document's pages
fn pageMask(self: *const Document, pages: []const usize) !std.DynamicBitSetUnmanaged {
    var mask = try std.DynamicBitSetUnmanaged.initEmpty(self.allocator, self.pageCount());
    for (pages) |p| if (p < self.pageCount()) mask.set(p);
    return mask;
}

/// Delete `pages`, as one undo step; not all of them
pub fn deletePages(self: *Document, pages: []const usize) !void {
    var mask = try self.pageMask(pages);
    defer mask.deinit(self.allocator);
    var order: std.ArrayList(usize) = try .initCapacity(self.allocator, self.pageCount());
    defer order.deinit(self.allocator);
    var it = mask.iterator(.{ .kind = .unset });
    while (it.next()) |i| order.appendAssumeCapacity(i);
    try self.rearrangePages(order.items);
}

/// Move `pages` (in the order given) to stand before page `before`, which may be the
/// page count, as one undo step
pub fn movePages(self: *Document, pages: []const usize, before: usize) !void {
    var mask = try self.pageMask(pages);
    defer mask.deinit(self.allocator);
    var order: std.ArrayList(usize) = try .initCapacity(self.allocator, self.pageCount() + pages.len);
    defer order.deinit(self.allocator);
    for (0..self.pageCount() + 1) |i| {
        if (i == before) order.appendSliceAssumeCapacity(pages);
        if (i < self.pageCount() and !mask.isSet(i)) order.appendAssumeCapacity(i);
    }
    try self.rearrangePages(order.items);
}

/// Turn `pages` by `degrees` (a multiple of 90) clockwise, in the document, as one undo step
pub fn rotatePages(self: *Document, pages: []const usize, degrees: i32) !void {
    const idx = try self.pageIndices(pages);
    defer self.allocator.free(idx);
    if (mc.tpz_doc_rotate_pages(self.root_ctx, self.doc, idx.ptr, @intCast(idx.len), degrees, self.errBuf(), self.last_error.len) != 0) return error.PagesFailed;
    try self.pagesChanged(self.identityPageMap(self.pageCount()), pages);
}

/// How `cropPages` crops
pub const Crop = struct {
    /// Points kept around what is drawn
    margin: f32 = 14,
    /// One box for all the pages, so they keep one size
    same_size: bool = false,
    /// The crop taken away, showing the whole page
    full: bool = false,
};

/// Crop `pages` to what is drawn on them, as one undo step; a blank page is left as is
pub fn cropPages(self: *Document, pages: []const usize, crop: Crop) !void {
    const idx = try self.pageIndices(pages);
    defer self.allocator.free(idx);
    if (mc.tpz_doc_crop_pages(self.root_ctx, self.doc, idx.ptr, @intCast(idx.len), crop.margin, @intFromBool(crop.same_size), @intFromBool(crop.full), self.errBuf(), self.last_error.len) != 0) return error.PagesFailed;
    try self.pagesChanged(self.identityPageMap(self.pageCount()), pages);
}

/// Insert a blank page of `size` before page `at` (the page count: at the end), as one
/// undo step
pub fn insertBlankPage(self: *Document, at: usize, size: geometry.PageSizePt) !void {
    if (at > self.pageCount()) return error.NoSuchPage;
    if (mc.tpz_doc_insert_blank_page(self.root_ctx, self.doc, @intCast(at), size.width, size.height, self.errBuf(), self.last_error.len) != 0) return error.PagesFailed;
    try self.pagesChanged(self.shiftedPageMap(at, 1), &.{});
}

/// Insert every page of the PDFs at `paths`, in that order, before page `at`, as one
/// undo step; returns how many
pub fn insertFiles(self: *Document, at: usize, paths: []const [*:0]const u8) !usize {
    if (at > self.pageCount()) return error.NoSuchPage;
    if (paths.len == 0) return 0;
    if (mc.tpz_doc_insert_files(self.root_ctx, self.doc, @intCast(at), @ptrCast(paths.ptr), @intCast(paths.len), self.errBuf(), self.last_error.len) != 0) return error.PagesFailed;
    const after: usize = @intCast(@max(0, mc.tpz_doc_recount_pages(self.root_ctx, self.doc)));
    const inserted = after -| self.pageCount();
    try self.pagesChanged(self.shiftedPageMap(at, inserted), &.{});
    return inserted;
}

/// Write a new PDF at `dest` holding copies of `pages`, in that order
pub fn extractPages(self: *Document, pages: []const usize, dest: [:0]const u8) !void {
    const idx = try self.pageIndices(pages);
    defer self.allocator.free(idx);
    if (mc.tpz_doc_extract_pages(self.root_ctx, self.doc, idx.ptr, @intCast(idx.len), dest.ptr, self.errBuf(), self.last_error.len) != 0) return error.ExtractFailed;
}

/// Sign the annotations made from now on, in any document, with `name`; empty for no one
pub fn setAnnotAuthor(name: [:0]const u8) void {
    mc.tpz_set_annot_author(name.ptr);
}

/// Annotations and AcroForm widgets on `page_index`, cached until the page is next
/// modified. The slice (and each `contents`) is owned by the document and stays
/// valid until then. GTK main thread only.
/// The annotations of `page_index` if they are listed already: nothing is read
pub fn cachedPageAnnots(self: *const Document, page_index: usize) ?[]const PageAnnot {
    return if (page_index < self.page_annots.len) self.page_annots[page_index] else null;
}

pub fn getPageAnnots(self: *Document, page_index: usize) []const PageAnnot {
    if (page_index >= self.page_annots.len) return &.{};
    if (self.page_annots[page_index]) |cached| return cached;
    // A failure is kept too, so a draw doesn't ask again and again
    const annots: []PageAnnot = self.listPageAnnots(self.allocator, page_index) catch &.{};
    self.page_annots[page_index] = annots;
    return annots;
}

/// Annotation `ref` as its page now lists it, if it is still there; borrowed as with
/// `getPageAnnots`
pub fn findAnnot(self: *Document, ref: AnnotRef) ?PageAnnot {
    for (self.getPageAnnots(ref.page_index)) |a| if (a.obj_num == ref.obj_num) return a;
    return null;
}

fn pageAnnot(allocator: Allocator, raw: *const mc.TpzAnnotInfo) Allocator.Error!?PageAnnot {
    const contents = try dupeString(allocator, raw.contents);
    errdefer if (contents) |t| allocator.free(t);
    const author = try dupeString(allocator, raw.author);
    errdefer if (author) |t| allocator.free(t);
    var font_name: [16]u8 = @splat(0);
    copyZ(&font_name, if (raw.font_name[0] != 0) std.mem.sliceTo(&raw.font_name, 0) else default_font);
    return .{
        .obj_num = raw.obj_num,
        .annot_type = @fromBackingInt(@intCast(raw.type)),
        .widget_type = if (raw.type != @backingInt(AnnotType.widget)) .none else switch (raw.widget_type) {
            mc.PDF_WIDGET_TYPE_TEXT => .text,
            mc.PDF_WIDGET_TYPE_CHECKBOX => .checkbox,
            mc.PDF_WIDGET_TYPE_RADIOBUTTON => .radiobutton,
            else => .other,
        },
        .is_readonly = raw.is_readonly != 0,
        .rect = as(SelectionRect, raw.rect),
        .color = raw.color,
        .font_size = if (raw.font_size > 1) raw.font_size else default_font_size,
        .font_name = font_name,
        .border_width = raw.border_width,
        .contents = contents,
        .author = author,
        .modified = raw.modified,
        .in_reply_to = raw.in_reply_to,
        .has_color = raw.has_color != 0,
    };
}

/// Enumerate annotations and AcroForm widgets on `page_index` (uncached).
/// Caller owns the returned slice and must free it with `freePageAnnots`.
fn listPageAnnots(self: *Document, allocator: Allocator, page_index: usize) ![]PageAnnot {
    var items: std.ArrayList(PageAnnot) = .empty;
    var gather: Gather(mc.TpzAnnotInfo, PageAnnot, pageAnnot) = .{ .allocator = allocator, .list = &items };
    const rc = mc.tpz_doc_list_page_annots(self.root_ctx, self.doc, @intCast(page_index), @TypeOf(gather).emit, &gather);
    const owned = try items.toOwnedSlice(allocator);
    if (rc != 0) {
        freePageAnnots(allocator, owned);
        return &.{};
    }
    return owned;
}

pub const MarkedText = struct { obj_num: i32, text: [:0]u8 };

/// The page text each text markup of `page_index` marks, its lines and any tabs run
/// together. Read from the page's own text on demand, as it costs a text layer. Free with
/// `freeMarkedTexts`.
pub fn markedTexts(self: *Document, allocator: Allocator, page_index: usize) ![]const MarkedText {
    for (self.getPageAnnots(page_index)) |a| {
        if (Markup.of(a.annot_type) != null) break;
    } else return &.{};
    var items: std.ArrayList(MarkedText) = .empty;
    var gather: Gather(mc.TpzMarkedText, MarkedText, markedText) = .{ .allocator = allocator, .list = &items };
    const rc = mc.tpz_doc_marked_texts(self.root_ctx, self.doc, @intCast(page_index), @TypeOf(gather).emit, &gather);
    const owned = try items.toOwnedSlice(allocator);
    if (rc != 0) {
        freeMarkedTexts(allocator, owned);
        return error.TextFailed;
    }
    return owned;
}

fn markedText(allocator: Allocator, raw: *const mc.TpzMarkedText) Allocator.Error!?MarkedText {
    const text = try allocator.dupeSentinel(u8, std.mem.span(raw.text), 0);
    for (text) |*ch| switch (ch.*) {
        '\n', '\r', '\t' => ch.* = ' ',
        else => {},
    };
    return .{ .obj_num = raw.obj_num, .text = text };
}

pub fn freeMarkedTexts(allocator: Allocator, texts: []const MarkedText) void {
    for (texts) |t| allocator.free(t.text);
    allocator.free(texts);
}

/// Whether any page has an area marked for redaction
pub fn hasRedactions(self: *Document) bool {
    return mc.tpz_doc_has_redactions(self.root_ctx, self.doc) != 0;
}

/// How see-through a highlight is, so the text under it shows
pub const highlight_opacity: f32 = 0.45;
/// The standard font, and size, of FreeText that names none
const default_font = "Helv";
const default_font_size: f32 = 12;
/// A note's icon, as wide as tall, the size MuPDF draws it at
const note_icon_pt: f32 = 20;
/// The size of a page that has none, US Letter
const fallback_page_size: geometry.PageSizePt = .{ .width = 612, .height = 792 };

/// Make the annotation `spec` describes on `page_index`; returns it
fn addAnnot(self: *Document, page_index: usize, spec: mc.TpzAnnotSpec) !i32 {
    const obj = mc.tpz_doc_add_annot(self.root_ctx, self.doc, @intCast(page_index), &spec, self.errBuf(), self.last_error.len);
    try self.annotEdited(page_index, @min(obj, 0));
    return obj;
}

/// Set the `fields` (mc.TPZ_EDIT_*) of annotation `obj_num` of `page_index` to `spec`'s
fn editAnnot(self: *Document, page_index: usize, obj_num: i32, fields: c_int, spec: mc.TpzAnnotSpec) !void {
    try self.annotEdited(page_index, mc.tpz_doc_edit_annot(self.root_ctx, self.doc, @intCast(page_index), obj_num, fields, &spec, self.errBuf(), self.last_error.len));
}

/// After an annotation edit of `page_index` that returned `rc`
fn annotEdited(self: *Document, page_index: usize, rc: c_int) !void {
    if (rc != 0) return error.AnnotFailed;
    self.edited(page_index);
}

/// A FreeText's font, or the default one
fn fontOrDefault(font_name: [:0]const u8) [*:0]const u8 {
    return if (font_name.len > 0) font_name.ptr else default_font;
}

/// Put the image in file `path` on `page_index` as a Stamp annotation, its top-left
/// corner at (x_pt, y_pt) as far as it fits, at its own size scaled down to fit
/// `max_w` x `max_h` points. Returns the annotation.
pub fn addImageStamp(self: *Document, page_index: usize, path: [:0]const u8, x_pt: f32, y_pt: f32, max_w: f32, max_h: f32) !i32 {
    return self.addStamp(page_index, path, x_pt, y_pt, max_w, max_h, false);
}

/// Put signature picture `path` on `page_index` as addImageStamp does, named "Signature"
pub fn addSignature(self: *Document, page_index: usize, path: [:0]const u8, x_pt: f32, y_pt: f32, max_w: f32, max_h: f32) !i32 {
    return self.addStamp(page_index, path, x_pt, y_pt, max_w, max_h, true);
}

fn addStamp(self: *Document, page_index: usize, path: [:0]const u8, x_pt: f32, y_pt: f32, max_w: f32, max_h: f32, signature: bool) !i32 {
    if (!(max_w > 0 and max_h > 0)) return error.AnnotFailed;
    return self.addAnnot(page_index, .{
        .type = mc.PDF_ANNOT_STAMP,
        .step = if (signature) "Add Signature" else "Add Image",
        .rect = .{ .x0 = x_pt, .y0 = y_pt, .x1 = x_pt + max_w, .y1 = y_pt + max_h },
        .image_path = path.ptr,
        .contents = if (signature) "Signature" else null,
    });
}

/// Show the image in file `path` in Stamp annotation `obj_num` of `page_index`, in place
/// of its own, as wide as before and as tall as the new image's proportions make it
pub fn setStampImage(self: *Document, page_index: usize, obj_num: i32, path: [:0]const u8) !void {
    try self.editAnnot(page_index, obj_num, mc.TPZ_EDIT_IMAGE, .{ .step = "Change Image", .image_path = path.ptr });
}

/// Put a note holding `text` on `page_index` in `rgb`, its icon's top-left corner at
/// (x_pt, y_pt) as far as it fits. Returns the annotation.
pub fn addNote(self: *Document, page_index: usize, x_pt: f32, y_pt: f32, rgb: [3]f32, text: [:0]const u8) !i32 {
    if (page_index >= self.pageCount()) return error.AnnotFailed;
    const size = self.page_sizes[page_index];
    const x = @max(0, @min(x_pt, size.width - note_icon_pt));
    const y = @max(0, @min(y_pt, size.height - note_icon_pt));
    return self.addAnnot(page_index, .{
        .type = mc.PDF_ANNOT_TEXT,
        .step = "Add Note",
        .icon = "Note",
        .rect = .{ .x0 = x, .y0 = y, .x1 = x + note_icon_pt, .y1 = y + note_icon_pt },
        .rgb = &rgb,
        .contents = text.ptr,
    });
}

/// Answer annotation `parent` of `page_index` with `text`, as an undo step of its own, or
/// with `merge` as part of the last one: a note of its own, which isn't drawn, where the
/// parent starts. Returns the reply.
pub fn addReply(self: *Document, page_index: usize, parent: i32, text: [:0]const u8, merge: bool) !i32 {
    const r = for (self.getPageAnnots(page_index)) |a| {
        if (a.obj_num == parent) break a.rect;
    } else return error.AnnotFailed;
    return self.addAnnot(page_index, .{
        .type = mc.PDF_ANNOT_TEXT,
        .step = "Reply",
        .merge = @intFromBool(merge),
        .icon = "Comment",
        .rect = .{ .x0 = r.x0, .y0 = r.y0, .x1 = r.x0 + note_icon_pt, .y1 = r.y0 + note_icon_pt },
        .in_reply_to = parent,
        .contents = text.ptr,
    });
}

/// Draw `shape` on `page_index` in `rgb`, `width` points wide: an arrow from `a` to `b`,
/// or a rectangle or ellipse filling the box between them. Returns the annotation.
pub fn addShape(self: *Document, page_index: usize, shape: Shape, a: geometry.PointPt, b: geometry.PointPt, rgb: [3]f32, width: f32) !i32 {
    if (!(width > 0)) return error.AnnotFailed;
    const ends = [2]geometry.PointPt{ a, b };
    return self.addAnnot(page_index, .{
        .type = switch (shape) {
            .arrow => mc.PDF_ANNOT_LINE,
            .ellipse => mc.PDF_ANNOT_CIRCLE,
            .rectangle, .polygon => mc.PDF_ANNOT_SQUARE,
        },
        .step = "Add Shape",
        .points = if (shape == .arrow) @ptrCast(&ends) else null,
        .rect = if (shape == .arrow) .{} else .{ .x0 = @min(a.x, b.x), .y0 = @min(a.y, b.y), .x1 = @max(a.x, b.x), .y1 = @max(a.y, b.y) },
        .rgb = &rgb,
        .border_width = width,
    });
}

/// Draw a closed polygon through `points` on `page_index` in `rgb`, `width` points wide.
/// Returns the annotation.
pub fn addPolygon(self: *Document, page_index: usize, points: []const geometry.PointPt, rgb: [3]f32, width: f32) !i32 {
    if (points.len < 3 or !(width > 0)) return error.AnnotFailed;
    return self.addAnnot(page_index, .{
        .type = mc.PDF_ANNOT_POLYGON,
        .step = "Add Shape",
        .points = @ptrCast(points.ptr),
        .point_count = @intCast(points.len),
        .rgb = &rgb,
        .border_width = width,
    });
}

/// Mark where text is to be inserted on `page_index` with a caret filling `rect`.
/// Returns the annotation.
pub fn addCaret(self: *Document, page_index: usize, rect: SelectionRect, rgb: [3]f32) !i32 {
    return self.addAnnot(page_index, .{ .type = mc.PDF_ANNOT_CARET, .step = "Mark Insertion", .rect = as(mc.fz_rect, rect), .rgb = &rgb });
}

/// Give annotation `obj_num` of `page_index` the text `text`, as an undo step of its own,
/// or with `merge` as part of the last one
pub fn setAnnotContents(self: *Document, page_index: usize, obj_num: i32, text: [:0]const u8, merge: bool) !void {
    try self.editAnnot(page_index, obj_num, mc.TPZ_EDIT_CONTENTS | mc.TPZ_EDIT_DATE, .{ .step = "Edit Note", .merge = @intFromBool(merge), .contents = text.ptr });
}

/// How text is marked
pub const Markup = enum(u8) {
    highlight,
    strike_out,
    underline,
    squiggly,

    fn annotType(self: Markup) c_int {
        return @backingInt(switch (self) {
            .highlight => AnnotType.highlight,
            .strike_out => .strike_out,
            .underline => .underline,
            .squiggly => .squiggly,
        });
    }

    /// How annotations of `t` mark their text, if they are text markup
    pub fn of(t: AnnotType) ?Markup {
        return switch (t) {
            .highlight => .highlight,
            .strike_out => .strike_out,
            .underline => .underline,
            .squiggly => .squiggly,
            else => null,
        };
    }

    /// A highlight see-through, so the text shows, the lines solid
    fn opacity(self: Markup) f32 {
        return if (self == .highlight) highlight_opacity else 1.0;
    }
};

/// Mark the text under `rects` of `page_index` as `kind` says, coloured `rgb`. Returns the
/// annotation.
pub fn addTextMarkup(self: *Document, page_index: usize, kind: Markup, rects: []const SelectionRect, rgb: [3]f32) !i32 {
    const step = switch (kind) {
        .highlight => "Add Highlight",
        .strike_out => "Add Strikeout",
        .underline => "Add Underline",
        .squiggly => "Add Squiggly Underline",
    };
    return self.addMarkup(page_index, kind.annotType(), step, rects, &rgb, kind.opacity());
}

/// Make text markup `obj_num` of `page_index` mark its text as `kind` in `rgb` instead,
/// joining the last undo step with `merge`. Returns the markup now there, a new one when
/// the kind changes.
pub fn remark(self: *Document, page_index: usize, obj_num: i32, kind: Markup, rgb: [3]f32, merge: bool) !i32 {
    const obj = mc.tpz_doc_remark(self.root_ctx, self.doc, @intCast(page_index), obj_num, kind.annotType(), &rgb, kind.opacity(), @intFromBool(merge), self.errBuf(), self.last_error.len);
    try self.annotEdited(page_index, @min(obj, 0));
    return obj;
}

/// Mark `rects` of `page_index` for redaction, as one Redact annotation
pub fn addRedaction(self: *Document, page_index: usize, rects: []const SelectionRect) !i32 {
    return self.addMarkup(page_index, mc.PDF_ANNOT_REDACT, "Mark for Redaction", rects, null, 0);
}

fn addMarkup(self: *Document, page_index: usize, annot_type: c_int, step: [*:0]const u8, rects: []const SelectionRect, rgb: ?*const [3]f32, opacity: f32) !i32 {
    if (rects.len == 0) return error.InvalidArgument;
    return self.addAnnot(page_index, .{
        .type = annot_type,
        .step = step,
        .quads = @ptrCast(rects.ptr),
        .quad_count = @intCast(rects.len),
        .rgb = if (rgb) |c| c else null,
        .opacity = opacity,
    });
}

/// Replace page text, as one undo step: remove the text overlapping `remove` on
/// `page_index`, leaving what is drawn under it, then write `text` in a FreeText
/// annotation at `rect` unless it is empty. Returns that annotation, if any.
pub fn replaceText(
    self: *Document,
    page_index: usize,
    remove: SelectionRect,
    rect: SelectionRect,
    text: [:0]const u8,
    font_name: [:0]const u8,
    font_size: f32,
    rgb: [3]f32,
) !?i32 {
    var spec = freeTextSpec("Edit Text", rect, text, font_name, font_size, &rgb);
    if (text.len == 0) spec.type = mc.PDF_ANNOT_UNKNOWN;
    spec.erase = @ptrCast(&remove);
    const obj = try self.addAnnot(page_index, spec);
    return if (obj > 0) obj else null;
}

fn freeTextSpec(step: [*:0]const u8, rect: SelectionRect, text: [:0]const u8, font_name: [:0]const u8, font_size: f32, rgb: *const [3]f32) mc.TpzAnnotSpec {
    return .{
        .type = mc.PDF_ANNOT_FREE_TEXT,
        .step = step,
        .rect = as(mc.fz_rect, rect),
        .contents = text.ptr,
        .font_name = fontOrDefault(font_name),
        .font_size = if (font_size > 1) font_size else default_font_size,
        .rgb = rgb,
    };
}

/// Redact `rects` on `page_index` at once, as one undo step: what lies under them is
/// removed from the document and painted over in black. Other marks are left as they are.
pub fn redact(self: *Document, page_index: usize, rects: []const SelectionRect) !void {
    if (rects.len == 0) return error.RedactFailed;
    _ = self.addAnnot(page_index, .{
        .type = mc.PDF_ANNOT_REDACT,
        .step = "Redact",
        .quads = @ptrCast(rects.ptr),
        .quad_count = @intCast(rects.len),
        .redact_now = 1,
    }) catch return error.RedactFailed;
}

/// Apply every redaction mark, as one undo step: what lies under each is removed from
/// the document and painted over in black. Returns the number of pages changed. Saving
/// then rewrites the whole file, so the removed content is not left in it.
pub fn applyRedactions(self: *Document) !usize {
    var pages: c_int = 0;
    if (mc.tpz_doc_apply_redactions(self.root_ctx, self.doc, &pages, self.errBuf(), self.last_error.len) != 0) return error.RedactFailed;
    if (pages > 0) {
        self.invalidateAllPages();
        self.noteStep(.any, null, &.{});
        self.notify(.all_pages);
    }
    return @intCast(pages);
}

pub fn addFreeText(
    self: *Document,
    page_index: usize,
    rect: SelectionRect,
    text_z: [:0]const u8,
    font_name_z: [:0]const u8,
    font_size: f32,
    rgb: [3]f32,
) !i32 {
    return self.addAnnot(page_index, freeTextSpec("Add Text", rect, text_z, font_name_z, font_size, &rgb));
}

/// FreeText `text` in standard font `font_name` ("Helv"…), as MuPDF lays it out unwrapped:
/// the width of its widest line, in ems, and its number of lines
pub fn freeTextSize(self: *Document, text: []const u8, font_name: [:0]const u8) struct { width_em: f32, lines: usize } {
    var width: f32 = 0;
    var lines: usize = 0;
    var rest = text;
    // Lines end at "\n", "\r" or "\r\n", and the last needs none
    while (rest.len > 0) : (lines += 1) {
        const end = std.mem.indexOfAny(u8, rest, "\r\n") orelse rest.len;
        width = @max(width, mc.tpz_free_text_width(self.root_ctx, font_name.ptr, rest.ptr, end));
        const crlf = std.mem.startsWith(u8, rest[end..], "\r\n");
        rest = rest[@min(rest.len, end + @as(usize, if (crlf) 2 else 1))..];
    }
    return .{ .width_em = width, .lines = lines };
}

pub fn updateFreeText(
    self: *Document,
    page_index: usize,
    obj_num: i32,
    rect: SelectionRect,
    text_z: [:0]const u8,
    font_name_z: [:0]const u8,
    font_size: f32,
    rgb: [3]f32,
    merge: bool,
) !void {
    var spec = freeTextSpec("Edit Text", rect, text_z, font_name_z, font_size, &rgb);
    spec.merge = @intFromBool(merge);
    try self.editAnnot(page_index, obj_num, mc.TPZ_EDIT_RECT | mc.TPZ_EDIT_FONT | mc.TPZ_EDIT_CONTENTS, spec);
}

/// Draw the strokes of `points`, `stroke_counts` in each, on `page_index`: `stroke_width`
/// wide, or 2 points if thinner than 0.2, at `opacity`, or opaque if 0
pub fn addInk(
    self: *Document,
    page_index: usize,
    stroke_counts: []const c_int,
    points: []const geometry.PointPt,
    stroke_width: f32,
    rgb: [3]f32,
    opacity: f32,
) !i32 {
    var total: usize = 0;
    for (stroke_counts) |n| total += @intCast(@max(n, 0));
    if (total == 0 or points.len == 0) return error.InvalidArgument;
    return self.addAnnot(page_index, .{
        .type = mc.PDF_ANNOT_INK,
        .step = "Add Drawing",
        .strokes = stroke_counts.ptr,
        .stroke_count = @intCast(stroke_counts.len),
        .points = @ptrCast(points.ptr),
        .border_width = if (stroke_width > 0.2) stroke_width else 2.0,
        .rgb = &rgb,
        .opacity = if (opacity > 0) opacity else 1.0,
    });
}

/// Transform an annotation by `m` in page space: an Ink annotation's strokes point by
/// point, their width multiplied by `border_scale`, or else the bounds of its rectangle.
/// With `merge`, part of the last undo step.
pub fn transformAnnot(
    self: *Document,
    page_index: usize,
    obj_num: i32,
    m: Matrix,
    border_scale: f32,
    merge: bool,
) !void {
    try self.annotEdited(page_index, mc.tpz_doc_transform_annot(self.root_ctx, self.doc, @intCast(page_index), obj_num, &m, border_scale, @intFromBool(merge), self.errBuf(), self.last_error.len));
}

/// Move annotation `obj_num` from `src_page` to `dst_page`, transformed there by `m`, as one
/// undo step. Returns the annotation on its new page.
pub fn moveAnnotToPage(self: *Document, src_page: usize, obj_num: i32, dst_page: usize, m: Matrix) !i32 {
    const moved = mc.tpz_doc_move_annot(self.root_ctx, self.doc, @intCast(src_page), obj_num, @intCast(dst_page), &m, self.errBuf(), self.last_error.len);
    if (moved < 0) return error.AnnotFailed;
    self.invalidatePage(src_page);
    self.invalidatePage(dst_page);
    self.noteStep(.any, null, &.{});
    self.notify(.{ .pages = &.{ src_page, dst_page } });
    return moved;
}

fn dupeBytes(allocator: Allocator, raw: *const mc.TpzBytes) Allocator.Error!?[]u8 {
    return try allocator.dupe(u8, raw.data[0..raw.len]);
}

/// Annotation `obj_num` of `page_index` for the clipboard: a one-page PDF holding a copy
/// of it, which `pasteAnnot` of this or another document takes. The caller owns it.
pub fn copyAnnot(self: *Document, allocator: Allocator, page_index: usize, obj_num: i32) ![]u8 {
    var one: GatherOne(mc.TpzBytes, []u8, dupeBytes) = .{ .allocator = allocator };
    if (mc.tpz_doc_copy_annot(self.root_ctx, self.doc, @intCast(page_index), obj_num, @TypeOf(one).emit, &one) != 0) return error.CopyFailed;
    return one.item orelse error.CopyFailed;
}

/// Paste an annotation `copyAnnot` gave on `page_index`, its top-left corner at `at`, or
/// where it was; either way kept on the page. Returns the new annotation.
pub fn pasteAnnot(self: *Document, page_index: usize, clip: []const u8, at: ?geometry.PointPt) !i32 {
    const obj = mc.tpz_doc_paste_annot(self.root_ctx, self.doc, @intCast(page_index), clip.ptr, clip.len, if (at) |*p| @ptrCast(p) else null, self.errBuf(), self.last_error.len);
    try self.annotEdited(page_index, @min(obj, 0));
    return obj;
}

/// Render annotation `obj_num` alone, as the page would draw it at `scale` and
/// `rotation_deg`: premultiplied RGBA over transparency, covering its bounds.
pub fn renderAnnot(self: *Document, page_index: usize, obj_num: i32, scale: f32, rotation_deg: i32, recolor_dark: bool) ?RenderedPixmap {
    if (scale <= 0 or obj_num <= 0) return null;
    const dl = mc.tpz_doc_annot_display_list(self.root_ctx, self.doc, @intCast(page_index), obj_num) orelse return null;
    defer mupdf.dropDisplayList(self.root_ctx, dl);
    const ctm = pageTransform(scale, rotation_deg);
    const bbox = mupdf.roundRect(mupdf.transformRect(mupdf.boundDisplayList(self.root_ctx, dl), ctm));
    const w = bbox.x1 - bbox.x0;
    const h = bbox.y1 - bbox.y0;
    if (w < 1 or h < 1 or w > 8192 or h > 8192) return null;
    const pix = RenderedPixmap.draw(self.root_ctx, dl, ctm, bbox, mc.TPZ_RENDER_TRANSPARENT, false) orelse return null;
    if (recolor_dark) dark.premultiplied(pix.samples, @intCast(pix.width), @intCast(pix.height), @intCast(pix.stride));
    return pix;
}

/// Recolour a Highlight or Ink annotation and set a stroked one's width; null keeps
/// either as it is.
pub fn setAnnotStyle(
    self: *Document,
    page_index: usize,
    obj_num: i32,
    rgb: ?[3]f32,
    border_width: ?f32,
    merge: bool,
) !void {
    const width = border_width orelse 0;
    var fields: c_int = 0;
    if (rgb != null) fields |= mc.TPZ_EDIT_COLOR;
    if (width > 0) fields |= mc.TPZ_EDIT_BORDER;
    try self.editAnnot(page_index, obj_num, fields, .{
        .step = "Restyle Annotation",
        .merge = @intFromBool(merge),
        .rgb = if (rgb) |*col| col else null,
        .border_width = width,
    });
}

/// Delete annotation `obj_num` of `page_index`, with its replies, and theirs, as an undo
/// step of its own, or with `merge` as part of the last one
pub fn deleteAnnot(
    self: *Document,
    page_index: usize,
    obj_num: i32,
    merge: bool,
) !void {
    var gone: std.ArrayList(c_int) = .empty;
    defer gone.deinit(self.allocator);
    try gone.append(self.allocator, obj_num);
    const annots = self.getPageAnnots(page_index);
    var i: usize = 0;
    while (i < gone.items.len) : (i += 1) for (annots) |a| {
        if (a.in_reply_to == gone.items[i] and std.mem.indexOfScalar(c_int, gone.items, a.obj_num) == null) {
            try gone.append(self.allocator, a.obj_num);
        }
    };
    try self.annotEdited(page_index, mc.tpz_doc_delete_annots(self.root_ctx, self.doc, @intCast(page_index), gone.items.ptr, @intCast(gone.items.len), @intFromBool(merge), self.errBuf(), self.last_error.len));
}

/// Check or uncheck checkbox or radio button `obj_num` of `page_index`
pub fn toggleWidget(
    self: *Document,
    page_index: usize,
    obj_num: i32,
) !void {
    try self.editAnnot(page_index, obj_num, mc.TPZ_EDIT_TOGGLE, .{ .step = "Toggle Field" });
}

pub fn setTextWidgetValue(
    self: *Document,
    page_index: usize,
    obj_num: i32,
    text_z: [:0]const u8,
) !void {
    try self.editAnnot(page_index, obj_num, mc.TPZ_EDIT_VALUE, .{ .step = "Edit Field", .contents = text_z.ptr });
}

pub fn save(
    self: *Document,
    dest_path_z: [:0]const u8,
    incremental: bool,
) !void {
    // Saving changes updates the modification date, unless it was set by hand
    if (self.hasUnsavedChanges() and !self.mod_date_set) {
        self.setDate("info:ModDate", Io.Clock.real.now(self.io).toSeconds()) catch {};
    }
    const rc = mc.tpz_doc_save(
        self.root_ctx,
        self.doc,
        dest_path_z.ptr,
        if (incremental) 1 else 0,
        self.errBuf(),
        self.last_error.len,
    );
    if (rc != 0) return error.SaveFailed;
    self.mod_date_set = false;
}

/// How the Compress tool rewrites a PDF, as `mutool clean` does
pub const CompressOptions = struct {
    /// 0 to 4: remove unused objects, renumber them, merge duplicate objects, then
    /// duplicate streams; each level does what the ones below it do
    garbage: u3 = 3,
    object_streams: bool = true,
    max_effort: bool = false,
    clean_content: bool = false,
    sanitize: bool = false,
    subset_fonts: bool = false,
    /// Images above 1.5 times this resolution brought down to it
    image_dpi: ?u16 = null,
    /// Color and gray images recompressed as JPEG at this quality, where that is smaller
    jpeg_quality: ?u8 = null,
    /// Every color, of drawing, text and images, turned gray
    grayscale: bool = false,
};

/// How `rewrite` rewrites a PDF. By default, plainly: unused objects dropped and streams
/// compressed, nothing else changed.
pub const RewriteOptions = struct {
    compress: CompressOptions = .{ .garbage = 1, .object_streams = false },
    /// Annotations, and form fields, drawn into the pages' content, as `mutool bake` does:
    /// they look the same, but can no longer be changed
    bake_annots: bool = false,
    bake_widgets: bool = false,
    /// Form fields' appearances drawn anew from their values, for viewers that only draw
    /// what is stored and show them blank
    redraw_fields: bool = false,
    encryption: Encryption = .keep,
};

/// What happens to the copy's password: the file's kept, taken away, or a new one
pub const Encryption = union(enum) {
    keep,
    remove,
    protect: Protection,
};

/// A password, and what readers may do without the owner's, for AES-256 encryption
pub const Protection = struct {
    /// Asked for to open the PDF; empty for none
    user_password: []const u8 = "",
    /// Lifts the restrictions; empty for the user password
    owner_password: []const u8 = "",
    allow: Permissions = .{},
};

/// What readers may do; they are trusted to keep to it, as most do
pub const Permissions = struct {
    print: bool = true,
    copy: bool = true,
    /// Annotate, fill in forms, and change the pages
    edit: bool = true,
};

/// The longest password MuPDF takes, in bytes
pub const MAX_PASSWORD = 127;

/// Write a rewritten copy of the PDF file at `src_path_z`, which `password_z` unlocks, to
/// `dest_path_z`. It is read anew from the file: changes not saved aren't in the copy, and
/// the open document is left alone.
pub fn rewrite(
    self: *Document,
    src_path_z: [:0]const u8,
    dest_path_z: [:0]const u8,
    password_z: ?[:0]const u8,
    opts: RewriteOptions,
) !void {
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

    // Images above 1.5 times the resolution brought down to it, and recompressed as
    // JPEG where that is smaller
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
    const rw: mc.TpzRewrite = .{
        .images = if (co.image_dpi != null or co.jpeg_quality != null) &images else null,
        .subset_fonts = @intFromBool(co.subset_fonts),
        .grayscale = @intFromBool(co.grayscale),
        .bake_annots = @intFromBool(opts.bake_annots),
        .bake_widgets = @intFromBool(opts.bake_widgets),
        .redraw_widgets = @intFromBool(opts.redraw_fields),
    };
    const pw: ?[*:0]const u8 = if (password_z) |p| p.ptr else null;
    if (mc.tpz_rewrite_file(self.root_ctx, src_path_z.ptr, pw, dest_path_z.ptr, &rw, &w, self.errBuf(), self.last_error.len) != 0) return error.RewriteFailed;
}

/// Pages being written, one at a time, to another format
pub const Export = *mc.TpzExport;

/// Start writing to `path_z` as `format` ("png", "text", "docx", "odt", "pdf") with
/// MuPDF's writer `options`; for images, a %d in the path takes each page's number
pub fn exportBegin(self: *Document, path_z: [:0]const u8, format: [*:0]const u8, options: [*:0]const u8) !Export {
    return mc.tpz_export_begin(self.root_ctx, path_z.ptr, format, options, self.errBuf(), self.last_error.len) orelse error.ExportFailed;
}

/// Write page `page_index` as it is shown, annotations and all
pub fn exportPage(self: *Document, ex: Export, page_index: usize) !void {
    if (mc.tpz_export_page(self.root_ctx, self.doc, ex, @intCast(page_index), self.errBuf(), self.last_error.len) != 0) return error.ExportFailed;
}

/// Finish writing; `ex` is gone either way
pub fn exportEnd(self: *Document, ex: Export) !void {
    if (mc.tpz_export_end(self.root_ctx, ex, self.errBuf(), self.last_error.len) != 0) return error.ExportFailed;
}

/// Stop writing, leaving what was written
pub fn exportAbandon(self: *Document, ex: Export) void {
    mc.tpz_export_abandon(self.root_ctx, ex);
}

/// Whether the PDF file at `path_z` is broken, and MuPDF repaired it to read it: then
/// `rewrite` writes a whole one
pub fn needsRepair(self: *Document, path_z: [:0]const u8, password_z: ?[:0]const u8) !bool {
    const pw: ?[*:0]const u8 = if (password_z) |p| p.ptr else null;
    return switch (mc.tpz_file_needs_repair(self.root_ctx, path_z.ptr, pw, self.errBuf(), self.last_error.len)) {
        0 => false,
        1 => true,
        else => error.OpenFailed,
    };
}

/// Whether the PDF file at `path_z`, opened with `password_z`, withholds nothing from its
/// reader: it has no restrictions, or the password is the owner's. Only then may
/// `rewrite` change or remove its password.
pub fn isUnrestricted(self: *Document, path_z: [:0]const u8, password_z: ?[:0]const u8) !bool {
    const pw: ?[*:0]const u8 = if (password_z) |p| p.ptr else null;
    return switch (mc.tpz_file_unrestricted(self.root_ctx, path_z.ptr, pw, self.errBuf(), self.last_error.len)) {
        0 => false,
        1 => true,
        else => error.OpenFailed,
    };
}

/// Create a per-thread cloned MuPDF context sharing the document's resource store.
pub fn cloneContext(self: *Document) ?*mc.TpzContext {
    return mc.tpz_context_clone(self.root_ctx);
}

pub fn freeContext(ctx: *mc.TpzContext) void {
    mc.tpz_context_free(ctx);
}

/// Obtain a retained display list for `page_index` (thread-safe).
/// Caller must call `mupdf.dropDisplayList(worker_ctx, dl)` when done.
/// Concurrent requests for the same uncached page wait for a single build.
fn acquireDisplayList(
    self: *Document,
    worker_ctx: *mc.TpzContext,
    page_index: usize,
) ?*mc.fz_display_list {
    if (page_index >= self.page_sizes.len) return null;

    self.dl_mutex.lockUncancelable(self.io);
    while (true) {
        if (self.findCachedDisplayList(page_index)) |entry| {
            const kept = mupdf.keepDisplayList(worker_ctx, entry.dl);
            self.dl_mutex.unlock(self.io);
            return kept;
        }
        if (std.mem.indexOfScalar(usize, self.dl_building.items, page_index) == null) break;
        self.dl_built.waitUncancelable(self.io, &self.dl_mutex);
    }
    const claimed = if (self.dl_building.append(self.allocator, page_index)) true else |_| false;
    const epoch = self.dl_epoch;
    self.dl_mutex.unlock(self.io);

    const created = mc.tpz_doc_new_display_list(worker_ctx, self.doc, @intCast(page_index), null, 0);

    // Cached unless the page was invalidated meanwhile
    self.dl_mutex.lockUncancelable(self.io);
    defer self.dl_mutex.unlock(self.io);
    if (claimed) {
        if (std.mem.indexOfScalar(usize, self.dl_building.items, page_index)) |i| _ = self.dl_building.swapRemove(i);
        self.dl_built.broadcast(self.io);
    }
    const dl = created orelse return null;
    if (epoch == self.dl_epoch and self.findCachedDisplayList(page_index) == null) {
        self.cacheDisplayList(worker_ctx, page_index, dl);
    }
    return dl;
}

/// Cached entry for `page_index`, marked as most recently used. Requires dl_mutex.
fn findCachedDisplayList(self: *Document, page_index: usize) ?*DisplayListEntry {
    for (self.dl_cache.items) |*entry| {
        if (entry.page_index == page_index) {
            self.dl_tick += 1;
            entry.last_used = self.dl_tick;
            return entry;
        }
    }
    return null;
}

/// Insert a new reference to `dl` into the LRU, evicting the oldest entry if full. Requires dl_mutex.
fn cacheDisplayList(self: *Document, worker_ctx: *mc.TpzContext, page_index: usize, dl: *mc.fz_display_list) void {
    if (self.dl_cache.items.len >= MAX_CACHED_DISPLAY_LISTS) {
        const oldest = std.sort.argMin(DisplayListEntry, self.dl_cache.items, {}, struct {
            fn lessThan(_: void, a: DisplayListEntry, b: DisplayListEntry) bool {
                return a.last_used < b.last_used;
            }
        }.lessThan).?;
        mupdf.dropDisplayList(worker_ctx, self.dl_cache.swapRemove(oldest).dl);
    }

    const cached_ref = mupdf.keepDisplayList(worker_ctx, dl) orelse return;
    self.dl_tick += 1;
    self.dl_cache.append(self.allocator, .{
        .page_index = page_index,
        .dl = cached_ref,
        .last_used = self.dl_tick,
    }) catch mupdf.dropDisplayList(worker_ctx, cached_ref);
}

/// Render a page to opaque BGRA bytes (Cairo RGB24 layout) for printing, without
/// touching the shared display-list cache.
pub fn renderPageForPrint(self: *Document, page_index: usize, scale: f32, rotation_deg: i32) ?RenderedPixmap {
    const dl = mc.tpz_doc_new_display_list(self.root_ctx, self.doc, @intCast(page_index), null, 0) orelse return null;
    defer mupdf.dropDisplayList(self.root_ctx, dl);
    const at = placePage(self.root_ctx, dl, scale, rotation_deg, null) orelse return null;
    return .draw(self.root_ctx, dl, at.ctm, at.bbox, mc.TPZ_RENDER_BGR, false);
}

/// Render a page (or, with `clip`, one physical-pixel tile of it) to an RGBA8888
/// buffer using `worker_ctx` (thread-safe).
pub fn renderPage(
    self: *Document,
    worker_ctx: *mc.TpzContext,
    page_index: usize,
    scale: f32,
    rotation_deg: i32,
    recolor_dark: bool,
    clip: ?Clip,
) ?RenderedPixmap {
    const dl = self.acquireDisplayList(worker_ctx, page_index) orelse return null;
    defer mupdf.dropDisplayList(worker_ctx, dl);

    const at = placePage(worker_ctx, dl, scale, rotation_deg, clip) orelse return null;
    return .draw(worker_ctx, dl, at.ctm, at.bbox, 0, recolor_dark);
}

// ---------------- Unit Tests ----------------

test "mupdf_shim safely handles missing file without aborting" {
    var err_buf: [256]u8 = @splat(0);
    const io = std.Io.Threaded.global_single_threaded.io();
    const res = Document.open(std.testing.allocator, io, "/nonexistent/tpz_test_missing.pdf", null, &err_buf);
    try std.testing.expectError(Document.OpenError.OpenFailed, res);
    // MuPDF's message is passed on
    const err_msg = std.mem.sliceTo(&err_buf, 0);
    try std.testing.expect(err_msg.len > 0);
}

test "mupdf annotations create, update, move, delete, save and reload" {
    const alloc = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    var err_buf: [256]u8 = @splat(0);

    const src_path = "/tmp/trapezist_annot_test_src.pdf";
    const dst_path = "/tmp/trapezist_annot_test_dst.pdf";

    try writeBlankPdf(io, src_path, 1);
    defer std.Io.Dir.deleteFileAbsolute(io, src_path) catch {};
    defer std.Io.Dir.deleteFileAbsolute(io, dst_path) catch {};

    {
        const doc = try Document.open(alloc, io, src_path, null, &err_buf);
        defer doc.deinit();

        try std.testing.expect(doc.isPdf());
        try std.testing.expect(!doc.hasUnsavedChanges());

        const ft_id = try doc.addFreeText(
            0,
            .{ .x0 = 72.0, .y0 = 100.0, .x1 = 260.0, .y1 = 130.0 },
            "Hello Trapezist",
            "TiRo",
            14.0,
            .{ 0.1, 0.1, 0.1 },
        );
        try std.testing.expect(ft_id > 0);

        const hl_rects = [_]SelectionRect{.{ .x0 = 72.0, .y0 = 200.0, .x1 = 220.0, .y1 = 216.0 }};
        const hl_id = try doc.addTextMarkup(0, .highlight, &hl_rects, .{ 1.0, 0.92, 0.25 });
        try std.testing.expect(hl_id > 0);

        const counts = [_]c_int{ 3, 2 };
        const pts = [_]geometry.PointPt{
            .{ .x = 100.0, .y = 300.0 },
            .{ .x = 140.0, .y = 320.0 },
            .{ .x = 180.0, .y = 305.0 },
            .{ .x = 120.0, .y = 330.0 },
            .{ .x = 160.0, .y = 330.0 },
        };
        const ink_id = try doc.addInk(0, &counts, &pts, 2.0, .{ 0.1, 0.17, 0.36 }, 1.0);
        try std.testing.expect(ink_id > 0);
        try std.testing.expect(doc.hasUnsavedChanges());

        const annots = try doc.listPageAnnots(alloc, 0);
        defer freePageAnnots(alloc, annots);
        try std.testing.expectEqual(@as(usize, 3), annots.len);
        // The cached view agrees, and is refreshed by edits and undo/redo
        try std.testing.expectEqual(@as(usize, 3), doc.getPageAnnots(0).len);

        // Update FreeText, move Ink, delete Highlight
        try doc.updateFreeText(
            0,
            ft_id,
            .{ .x0 = 72.0, .y0 = 100.0, .x1 = 280.0, .y1 = 130.0 },
            "Updated Text",
            "Cour",
            14.0,
            .{ 0.0, 0.0, 0.8 },
            false,
        );
        // A merged edit joins the previous undo step
        const before_move = doc.undoState();
        try doc.transformAnnot(0, ink_id, mupdf.translate(10.0, 5.0), 1.0, false);
        try doc.transformAnnot(0, ink_id, mupdf.translate(10.0, 10.0), 1.0, true);
        try doc.setAnnotStyle(0, ink_id, .{ 0.8, 0.1, 0.1 }, 3.0, true);
        try std.testing.expectEqual(before_move.steps + 1, doc.undoState().steps);
        // Scaling about a corner keeps that corner and scales the stroke width
        const before_scale = for (doc.getPageAnnots(0)) |a| {
            if (a.obj_num == ink_id) break a;
        } else unreachable;
        try doc.transformAnnot(0, ink_id, mupdf.scaleAbout(2.0, 2.0, before_scale.rect.x0, before_scale.rect.y0), 2.0, false);
        // It renders alone, over transparency
        const annot_pix = doc.renderAnnot(0, ink_id, 1.0, 0, false) orelse return error.TestUnexpectedResult;
        defer annot_pix.deinit();
        try std.testing.expect(annot_pix.width > 0 and annot_pix.height > 0);
        try std.testing.expectEqual(@as(u8, 0), annot_pix.samples[3]);
        for (doc.getPageAnnots(0)) |a| if (a.obj_num == ink_id) {
            try std.testing.expectApproxEqAbs(@as(f32, 6.0), a.border_width, 0.01);
            try std.testing.expect(a.rect.x1 - a.rect.x0 > 1.8 * (before_scale.rect.x1 - before_scale.rect.x0));
        };
        _ = try doc.undo();
        for (doc.getPageAnnots(0)) |a| if (a.obj_num == ink_id) {
            try std.testing.expectApproxEqAbs(@as(f32, 3.0), a.border_width, 0.01);
        };
        try doc.deleteAnnot(0, hl_id, false);
        try std.testing.expectEqual(@as(usize, 2), doc.getPageAnnots(0).len);

        // Verify Undo / Redo restores deleted Highlight and re-applies deletion
        try std.testing.expect(doc.canUndo());
        try std.testing.expect(!doc.canRedo());
        _ = try doc.undo();
        {
            const after_undo = try doc.listPageAnnots(alloc, 0);
            defer freePageAnnots(alloc, after_undo);
            try std.testing.expectEqual(@as(usize, 3), after_undo.len);
        }
        try std.testing.expectEqual(@as(usize, 3), doc.getPageAnnots(0).len);
        try std.testing.expect(doc.canRedo());
        _ = try doc.redo();
        {
            const after_redo = try doc.listPageAnnots(alloc, 0);
            defer freePageAnnots(alloc, after_redo);
            try std.testing.expectEqual(@as(usize, 2), after_redo.len);
        }
        try std.testing.expectEqual(@as(usize, 2), doc.getPageAnnots(0).len);

        // Render page to verify MuPDF appearance streams rasterize cleanly
        const pix = doc.renderPage(doc.root_ctx, 0, 1.0, 0, false, null).?;
        defer pix.deinit();
        try std.testing.expect(pix.width > 0 and pix.height > 0);

        // Verify high-zoom tiled rendering allocates only a 512x512 tile at 1200% scale
        // and actually rasterizes non-white content (FreeText at x=72..280, y=100..130 -> 864..3360, 1200..1560)
        const tile = doc.renderPage(doc.root_ctx, 0, 12.0, 0, false, .{ .x = 1024, .y = 1024, .w = 512, .h = 512 }).?;
        defer tile.deinit();
        try std.testing.expectEqual(@as(i32, 512), tile.width);
        try std.testing.expectEqual(@as(i32, 512), tile.height);
        var non_white_pixels: usize = 0;
        var idx: usize = 0;
        while (idx + 3 < tile.len) : (idx += 4) {
            if (tile.samples[idx] < 250 or tile.samples[idx + 1] < 250 or tile.samples[idx + 2] < 250) {
                non_white_pixels += 1;
            }
        }
        try std.testing.expect(non_white_pixels > 100);

        // Print rendering yields BGRA: the dark-blue FreeText (rgb 0,0,0.8) has blue in byte 0
        const print_pix = doc.renderPageForPrint(0, 2.0, 0).?;
        defer print_pix.deinit();
        try std.testing.expectEqual(print_pix.width * 4, print_pix.stride);
        var blue_pixels: usize = 0;
        idx = 0;
        while (idx + 3 < print_pix.len) : (idx += 4) {
            if (print_pix.samples[idx] > 150 and print_pix.samples[idx + 2] < 80) blue_pixels += 1;
        }
        try std.testing.expect(blue_pixels > 20);

        try doc.save(dst_path, false);
    }

    // The edits survive saving
    {
        const reloaded = try Document.open(alloc, io, dst_path, null, &err_buf);
        defer reloaded.deinit();

        const annots = try reloaded.listPageAnnots(alloc, 0);
        defer freePageAnnots(alloc, annots);
        try std.testing.expectEqual(@as(usize, 2), annots.len);

        var found_ft = false;
        var found_ink = false;
        for (annots) |a| {
            if (a.annot_type == .free_text) {
                found_ft = true;
                try std.testing.expect(a.contents != null);
                try std.testing.expectEqualStrings("Updated Text", a.contents.?);
            } else if (a.annot_type == .ink) {
                found_ink = true;
                // Ink vertices moved from x=100..180 by +20 -> 120..200, plus MuPDF's ~8pt stroke margin
                try std.testing.expect(a.rect.x0 >= 110.0 and a.rect.x1 >= 200.0);
            }
        }
        try std.testing.expect(found_ft);
        try std.testing.expect(found_ink);
    }
}

test "title and page labels come from the PDF, or are absent" {
    const alloc = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    var err_buf: [256]u8 = @splat(0);

    // Three pages labelled i, ii, 1, and a title padded with spaces
    const path = "/tmp/trapezist_labels_test.pdf";
    try writePdfWithTrailer(io, path, &.{
        "<< /Type /Catalog /Pages 2 0 R /PageLabels << /Nums [0 << /S /r >> 2 << /S /D >>] >> >>",
        "<< /Type /Pages /Kids [4 0 R 5 0 R 6 0 R] /Count 3 >>",
        "<< /Title ( Labelled Pages ) >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] >>",
    }, "/Info 3 0 R");
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};

    {
        const doc = try Document.open(alloc, io, path, null, &err_buf);
        defer doc.deinit();
        var buf: [64]u8 = undefined;
        try std.testing.expectEqualStrings("Labelled Pages", doc.title(&buf).?);
        try std.testing.expect(doc.hasPageLabels());
        try std.testing.expectEqualStrings("i", doc.pageLabel(0).?);
        try std.testing.expectEqualStrings("ii", doc.pageLabel(1).?);
        try std.testing.expectEqualStrings("1", doc.pageLabel(2).?);
        try std.testing.expectEqual(@as(?usize, 2), doc.findPageLabel("1"));
        try std.testing.expectEqual(@as(?usize, 1), doc.findPageLabel("ii"));
        try std.testing.expectEqual(@as(?usize, null), doc.findPageLabel("iii"));
    }

    // A PDF without either
    const blank_path = "/tmp/trapezist_labels_test_blank.pdf";
    try writeBlankPdf(io, blank_path, 2);
    defer std.Io.Dir.deleteFileAbsolute(io, blank_path) catch {};
    {
        const doc = try Document.open(alloc, io, blank_path, null, &err_buf);
        defer doc.deinit();
        var buf: [64]u8 = undefined;
        try std.testing.expectEqual(@as(?[]const u8, null), doc.title(&buf));
        try std.testing.expect(!doc.hasPageLabels());
        try std.testing.expectEqual(@as(?[:0]const u8, null), doc.pageLabel(0));
        try std.testing.expectEqual(@as(?usize, null), doc.findPageLabel("1"));
    }
}

test "paperName knows A4 and Letter either way round" {
    try std.testing.expectEqualStrings("A4", paperName(595.28, 841.89).?);
    try std.testing.expectEqualStrings("Letter", paperName(792, 612).?);
    try std.testing.expect(paperName(500, 500) == null);
}

/// Write a one-page PDF drawing an image XObject (`dict` entries, `data` its stream) 200pt
/// square, its corner 100pt from the page's top-left (test fixture)
fn writeImagePdf(io: std.Io, path: []const u8, dict: []const u8, data: []const u8) !void {
    const content = "q 200 0 0 200 100 492 cm /Im1 Do Q";
    var obj_bufs: [2][1024]u8 = undefined;
    try writePdf(io, path, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Resources << /XObject << /Im1 5 0 R >> >> /Contents 4 0 R >>",
        try std.fmt.bufPrint(&obj_bufs[0], "<< /Length {d} >> stream\n{s}\nendstream", .{ content.len, content }),
        try std.fmt.bufPrint(&obj_bufs[1], "<< /Type /XObject /Subtype /Image {s} /Length {d} >> stream\n{s}\nendstream", .{ dict, data.len, data }),
    });
}

/// A PDF of `objs`, numbered from 1; the first is the catalog
fn writePdf(io: std.Io, path: []const u8, objs: []const []const u8) !void {
    try writePdfWithTrailer(io, path, objs, "");
}

/// A PDF of blank Letter pages
fn writeBlankPdf(io: std.Io, path: []const u8, comptime pages: usize) !void {
    comptime var kids: []const u8 = "";
    inline for (0..pages) |i| kids = kids ++ std.fmt.comptimePrint(" {d} 0 R", .{i + 3});
    var objs: [pages + 2][]const u8 = undefined;
    objs[0] = "<< /Type /Catalog /Pages 2 0 R >>";
    objs[1] = std.fmt.comptimePrint("<< /Type /Pages /Kids [{s} ] /Count {d} >>", .{ kids, pages });
    for (objs[2..]) |*o| o.* = "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] >>";
    try writePdf(io, path, &objs);
}

/// As `writePdf`, with `extra` entries in the trailer
fn writePdfWithTrailer(io: std.Io, path: []const u8, objs: []const []const u8, extra: []const u8) !void {
    var buf: [8192]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    var offsets: [32]usize = undefined;
    try w.writeAll("%PDF-1.4\n");
    for (objs, 1..) |o, i| {
        offsets[i] = w.end;
        try w.print("{d} 0 obj {s} endobj\n", .{ i, o });
    }
    const xref_at = w.end;
    try w.print("xref\n0 {d}\n0000000000 65535 f \n", .{objs.len + 1});
    for (1..objs.len + 1) |i| try w.print("{d:0>10} 00000 n \n", .{offsets[i]});
    try w.print("trailer << /Size {d} /Root 1 0 R {s} >>\nstartxref\n{d}\n%%EOF\n", .{ objs.len + 1, extra, xref_at });

    const file = try std.Io.Dir.createFileAbsolute(io, path, .{});
    defer file.close(io);
    try file.writeStreamingAll(io, w.buffered());
}

/// Write an EPUB whose package file holds `meta` and whose one chapter's body is
/// `body`, as an uncompressed zip (test fixture)
fn writeEpub(io: std.Io, path: []const u8, meta: []const u8, body: []const u8) !void {
    var bufs: [2][4096]u8 = undefined;
    const entries = [_]struct { []const u8, []const u8 }{
        .{ "mimetype", "application/epub+zip" },
        .{
            "META-INF/container.xml",
            \\<?xml version="1.0"?><container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
            \\<rootfiles><rootfile media-type="application/oebps-package+xml" full-path="OEBPS/content.opf"/></rootfiles></container>
        },
        .{
            "OEBPS/content.opf",
            try std.fmt.bufPrint(&bufs[0],
                \\<?xml version="1.0" encoding="UTF-8"?><package xmlns="http://www.idpf.org/2007/opf" version="2.0">
                \\<metadata xmlns:dc="http://purl.org/dc/elements/1.1/">{s}</metadata>
                \\<manifest><item id="c" href="c.xhtml" media-type="application/xhtml+xml"/></manifest><spine><itemref idref="c"/></spine></package>
            , .{meta}),
        },
        .{ "OEBPS/c.xhtml", try std.fmt.bufPrint(&bufs[1], "<html xmlns=\"http://www.w3.org/1999/xhtml\"><body>{s}</body></html>", .{body}) },
    };
    var out: [16384]u8 = undefined;
    var w: std.Io.Writer = .fixed(&out);
    var offsets: [entries.len]u32 = undefined;
    for (entries, &offsets) |e, *offset| {
        offset.* = @intCast(w.end);
        try w.writeStruct(std.zip.LocalFileHeader{
            .signature = std.zip.local_file_header_sig,
            .version_needed_to_extract = 10,
            .flags = @bitCast(@as(u16, 0)),
            .compression_method = .store,
            .last_modification_time = 0,
            .last_modification_date = 0,
            .crc32 = std.hash.Crc32.hash(e[1]),
            .compressed_size = @intCast(e[1].len),
            .uncompressed_size = @intCast(e[1].len),
            .filename_len = @intCast(e[0].len),
            .extra_len = 0,
        }, .little);
        try w.writeAll(e[0]);
        try w.writeAll(e[1]);
    }
    const cd_start = w.end;
    for (entries, offsets) |e, offset| {
        try w.writeStruct(std.zip.CentralDirectoryFileHeader{
            .signature = std.zip.central_file_header_sig,
            .version_made_by = 10,
            .version_needed_to_extract = 10,
            .flags = @bitCast(@as(u16, 0)),
            .compression_method = .store,
            .last_modification_time = 0,
            .last_modification_date = 0,
            .crc32 = std.hash.Crc32.hash(e[1]),
            .compressed_size = @intCast(e[1].len),
            .uncompressed_size = @intCast(e[1].len),
            .filename_len = @intCast(e[0].len),
            .extra_len = 0,
            .comment_len = 0,
            .disk_number = 0,
            .internal_file_attributes = 0,
            .external_file_attributes = 0,
            .local_file_header_offset = offset,
        }, .little);
        try w.writeAll(e[0]);
    }
    try w.writeStruct(std.zip.EndRecord{
        .signature = std.zip.end_record_sig,
        .disk_number = 0,
        .central_directory_disk_number = 0,
        .record_count_disk = entries.len,
        .record_count_total = entries.len,
        .central_directory_size = @intCast(w.end - cd_start),
        .central_directory_offset = @intCast(cd_start),
        .comment_len = 0,
    }, .little);

    const file = try std.Io.Dir.createFileAbsolute(io, path, .{});
    defer file.close(io);
    try file.writeStreamingAll(io, w.buffered());
}

test "FreeText is measured in the standard font MuPDF draws it in" {
    const alloc = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    var err_buf: [256]u8 = @splat(0);
    const path = "/tmp/trapezist_free_text_size_test.pdf";
    try writeBlankPdf(io, path, 1);
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};
    const doc = try Document.open(alloc, io, path, null, &err_buf);
    defer doc.deinit();

    // Helvetica's H, e, l, l, o: 722 + 556 + 222 + 222 + 556 thousandths of an em
    const hello = doc.freeTextSize("Hello", "Helv");
    try std.testing.expectApproxEqAbs(@as(f32, 2.278), hello.width_em, 0.001);
    try std.testing.expectEqual(@as(usize, 1), hello.lines);
    // Courier is fixed-width; the widest line counts, and a last line break adds none
    const lines = doc.freeTextSize("ab\r\nabcd\rx\n", "Cour");
    try std.testing.expectApproxEqAbs(@as(f32, 2.4), lines.width_em, 0.001);
    try std.testing.expectEqual(@as(usize, 3), lines.lines);
    // Bold and italic names are drawn, and measured, as Helvetica
    try std.testing.expectEqual(hello.width_em, doc.freeTextSize("Hello", "HeBo").width_em);
}

test "an EPUB's title is read whole, which MuPDF's isn't" {
    const alloc = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    var err_buf: [256]u8 = @splat(0);
    var buf: [256]u8 = undefined;

    const path = "/tmp/trapezist_epub_title_test.epub";
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};
    try writeEpub(io, path, "<dc:titles>No</dc:titles><dc:title id='t'> Café &amp; L&#224; &#x263A; &bogus;</dc:title>", "<p>Hi</p>");
    {
        const doc = try Document.open(alloc, io, path, null, &err_buf);
        defer doc.deinit();
        try std.testing.expectEqualStrings("Café & Là ☺ &bogus;", doc.title(&buf).?);
    }
    try writeEpub(io, path, "<dc:title/>", "<p>Hi</p>");
    const doc = try Document.open(alloc, io, path, null, &err_buf);
    defer doc.deinit();
    try std.testing.expect(doc.title(&buf) == null);
}

test "an image is found under a point, and extracted at its own size" {
    const alloc = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    var err_buf: [256]u8 = @splat(0);

    const path = "/tmp/trapezist_image_test.pdf";
    // A 2×2 RGB image as raw pixels
    try writeImagePdf(io, path, "/Width 2 /Height 2 /ColorSpace /DeviceRGB /BitsPerComponent 8", "\xff\x00\x00\x00\xff\x00\x00\x00\xff\xff\xff\xff");
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};

    const doc = try Document.open(alloc, io, path, null, &err_buf);
    defer doc.deinit();
    try std.testing.expect(doc.imageAt(0, 200, 200));
    try std.testing.expect(!doc.imageAt(0, 50, 50));
    try std.testing.expectError(error.NoImage, doc.extractImage(alloc, 0, 50, 50));

    // Raw pixels, so a PNG
    const img = try doc.extractImage(alloc, 0, 200, 200);
    defer alloc.free(img.bytes);
    try std.testing.expectEqual(.png, img.format);
    const png = img.bytes;
    try std.testing.expectEqualStrings("\x89PNG", png[0..4]);
    // IHDR's width and height: the image's own 2×2, not the 200pt it is drawn at
    try std.testing.expectEqual(@as(u32, 2), std.mem.readInt(u32, png[16..20], .big));
    try std.testing.expectEqual(@as(u32, 2), std.mem.readInt(u32, png[20..24], .big));
}

test "an embedded JPEG is extracted byte for byte" {
    const alloc = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    var err_buf: [256]u8 = @splat(0);

    // A 2×2 red JPEG
    const jpeg = "\xff\xd8\xff\xe0\x00\x10\x4a\x46\x49\x46\x00\x01\x01\x00\x00\x01\x00\x01\x00\x00\xff\xdb\x00\x43\x00\x10\x0b\x0c\x0e\x0c\x0a\x10\x0e\x0d\x0e\x12\x11\x10\x13\x18\x28\x1a\x18\x16\x16\x18\x31\x23\x25\x1d\x28\x3a\x33\x3d\x3c\x39\x33\x38\x37\x40\x48\x5c\x4e\x40\x44\x57\x45\x37\x38\x50\x6d\x51\x57\x5f\x62\x67\x68\x67\x3e\x4d\x71\x79\x70\x64\x78\x5c\x65\x67\x63\xff\xdb\x00\x43\x01\x11\x12\x12\x18\x15\x18\x2f\x1a\x1a\x2f\x63\x42\x38\x42\x63\x63\x63\x63\x63\x63\x63\x63\x63\x63\x63\x63\x63\x63\x63\x63\x63\x63\x63\x63\x63\x63\x63\x63\x63\x63\x63\x63\x63\x63\x63\x63\x63\x63\x63\x63\x63\x63\x63\x63\x63\x63\x63\x63\x63\x63\x63\x63\x63\x63\xff\xc0\x00\x11\x08\x00\x02\x00\x02\x03\x01\x22\x00\x02\x11\x01\x03\x11\x01\xff\xc4\x00\x15\x00\x01\x01\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x05\xff\xc4\x00\x14\x10\x01\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\xff\xc4\x00\x15\x01\x01\x01\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x05\x06\xff\xc4\x00\x14\x11\x01\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\xff\xda\x00\x0c\x03\x01\x00\x02\x11\x03\x11\x00\x3f\x00\x8a\x00\xb5\xe3\xff\xd9";
    const path = "/tmp/trapezist_jpeg_test.pdf";
    try writeImagePdf(io, path, "/Width 2 /Height 2 /ColorSpace /DeviceRGB /BitsPerComponent 8 /Filter /DCTDecode", jpeg);
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};

    const doc = try Document.open(alloc, io, path, null, &err_buf);
    defer doc.deinit();
    const img = try doc.extractImage(alloc, 0, 200, 200);
    defer alloc.free(img.bytes);
    try std.testing.expectEqual(.jpeg, img.format);
    try std.testing.expectEqualSlices(u8, jpeg, img.bytes);
}

test "metadata can be set, even without an Info dictionary" {
    const alloc = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    var err_buf: [256]u8 = @splat(0);

    const path = "/tmp/trapezist_metadata_test.pdf";
    try writeImagePdf(io, path, "/Width 1 /Height 1 /ColorSpace /DeviceGray /BitsPerComponent 8", "\x80");
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};

    const doc = try Document.open(alloc, io, path, null, &err_buf);
    defer doc.deinit();
    var buf: [256]u8 = undefined;
    try std.testing.expect(doc.metadata("info:Author", &buf) == null);
    try doc.setMetadata("info:Author", "Adrià");
    try doc.setMetadata("info:CreationDate", "D:20250520090406+02'00'");
    try std.testing.expectEqualStrings("Adrià", doc.metadata("info:Author", &buf).?);
    try std.testing.expectEqualStrings("D:20250520090406+02'00'", doc.metadata("info:CreationDate", &buf).?);
    try std.testing.expectEqual(@as(?i64, 1_747_724_646), doc.date("info:CreationDate"));
    // Written in UTC, read as the same time
    try doc.setDate("info:CreationDate", 1_747_724_646);
    try std.testing.expectEqualStrings("D:20250520070406Z", doc.metadata("info:CreationDate", &buf).?);
    try std.testing.expectEqual(@as(?i64, 1_747_724_646), doc.date("info:CreationDate"));
    try doc.setMetadata("info:CreationDate", "yesterday");
    try std.testing.expectEqual(@as(?i64, null), doc.date("info:CreationDate"));
    try std.testing.expect(doc.hasUnsavedChanges());
}

test "saving changes updates the modification date, unless it was set by hand" {
    const alloc = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    var err_buf: [256]u8 = @splat(0);
    var buf: [256]u8 = undefined;

    const path = "/tmp/trapezist_moddate_test.pdf";
    try writeImagePdf(io, path, "/Width 1 /Height 1 /ColorSpace /DeviceGray /BitsPerComponent 8", "\x80");
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};
    const rect = [_]SelectionRect{.{ .x0 = 0, .y0 = 0, .x1 = 1, .y1 = 1 }};

    {
        const doc = try Document.open(alloc, io, path, null, &err_buf);
        defer doc.deinit();
        // Nothing changed: the date is left alone
        try doc.save(path, true);
        try std.testing.expect(doc.metadata("info:ModDate", &buf) == null);
        // An annotation saved: the date is now
        _ = try doc.addTextMarkup(0, .highlight, &rect, .{ 1, 1, 0 });
        try doc.save(path, true);
    }
    {
        const doc = try Document.open(alloc, io, path, null, &err_buf);
        defer doc.deinit();
        // Some time after this test was written
        try std.testing.expect(doc.date("info:ModDate").? > 1_790_000_000);
        // A date set by hand is kept, even with other changes
        try doc.setMetadata("info:ModDate", "D:20200101000000+00'00'");
        _ = try doc.addTextMarkup(0, .highlight, &rect, .{ 1, 1, 0 });
        try doc.save(path, true);
    }
    const doc = try Document.open(alloc, io, path, null, &err_buf);
    defer doc.deinit();
    try std.testing.expectEqualStrings("D:20200101000000+00'00'", doc.metadata("info:ModDate", &buf).?);
}

test "fonts are listed from pages and their forms, once each" {
    const alloc = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    var err_buf: [256]u8 = @splat(0);

    const path = "/tmp/trapezist_fonts_test.pdf";
    try writePdf(io, path, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 /Resources << /Font << /F1 5 0 R /F2 5 0 R /F3 9 0 R >> /XObject << /X1 6 0 R >> >> >>",
        // Resources inherited from the page tree
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Contents 4 0 R >>",
        "<< /Length 0 >> stream\n\nendstream",
        "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>",
        "<< /Type /XObject /Subtype /Form /BBox [0 0 1 1] /Resources << /Font << /F1 7 0 R >> >> /Length 0 >> stream\n\nendstream",
        "<< /Type /Font /Subtype /TrueType /BaseFont /ABCDEF+Arial,Bold /Encoding << /Differences [32 /space] >> /FontDescriptor 8 0 R >>",
        "<< /Type /FontDescriptor /FontName /ABCDEF+Arial,Bold /FontFile2 4 0 R >>",
        "<< /Type /Font /Subtype /Type0 /BaseFont /Noto /Encoding /Identity-H /DescendantFonts [10 0 R] >>",
        "<< /Type /Font /Subtype /CIDFontType2 /BaseFont /Noto /FontDescriptor 11 0 R >>",
        "<< /Type /FontDescriptor /FontName /Noto >>",
    });
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};

    const doc = try Document.open(alloc, io, path, null, &err_buf);
    defer doc.deinit();
    const found = try doc.fonts(alloc);
    defer alloc.free(found);
    try std.testing.expectEqual(3, found.len);

    try std.testing.expectEqualStrings("Helvetica", std.mem.sliceTo(&found[0].name, 0));
    try std.testing.expectEqualStrings("Type 1", std.mem.sliceTo(&found[0].type, 0));
    try std.testing.expectEqualStrings("WinAnsi", std.mem.sliceTo(&found[0].encoding, 0));
    try std.testing.expect(found[0].embedded == 0 and found[0].standard != 0);

    try std.testing.expectEqualStrings("Noto", std.mem.sliceTo(&found[1].name, 0));
    try std.testing.expectEqualStrings("TrueType (CID)", std.mem.sliceTo(&found[1].type, 0));
    try std.testing.expectEqualStrings("Identity-H", std.mem.sliceTo(&found[1].encoding, 0));
    try std.testing.expect(found[1].embedded == 0 and found[1].standard == 0);

    try std.testing.expectEqualStrings("Arial,Bold", std.mem.sliceTo(&found[2].name, 0));
    try std.testing.expectEqualStrings("TrueType", std.mem.sliceTo(&found[2].type, 0));
    try std.testing.expectEqualStrings("Custom", std.mem.sliceTo(&found[2].encoding, 0));
    try std.testing.expect(found[2].embedded != 0 and found[2].subset != 0);
}

test "JavaScript is found in field actions" {
    const alloc = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    var err_buf: [256]u8 = @splat(0);

    const path = "/tmp/trapezist_js_test.pdf";
    try writePdf(io, path, &.{
        "<< /Type /Catalog /Pages 2 0 R /AcroForm << /Fields [4 0 R] >> >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] >>",
        "<< /T (parent) /Kids [5 0 R] >>",
        "<< /T (child) /AA << /K << /S /JavaScript /JS (event.rc = true;) >> >> >>",
    });
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};
    const doc = try Document.open(alloc, io, path, null, &err_buf);
    defer doc.deinit();
    try std.testing.expect(doc.hasJavaScript());
    try std.testing.expect(!doc.isLinearized());

    const plain = "/tmp/trapezist_nojs_test.pdf";
    try writeImagePdf(io, plain, "/Width 1 /Height 1 /ColorSpace /DeviceGray /BitsPerComponent 8", "\x80");
    defer std.Io.Dir.deleteFileAbsolute(io, plain) catch {};
    const doc2 = try Document.open(alloc, io, plain, null, &err_buf);
    defer doc2.deinit();
    try std.testing.expect(!doc2.hasJavaScript());
}

test "dark mode recolours pages as UI colours are" {
    const alloc = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    var err_buf: [256]u8 = @splat(0);

    const path = "/tmp/trapezist_dark_test.pdf";
    // Black, red and teal squares, and white paper, on a 100 pt page
    const content = "0 0 0 rg 0 0 50 50 re f 1 0 0 rg 50 0 50 50 re f 0.2 0.6 0.8 rg 0 50 50 50 re f";
    var stream_buf: [256]u8 = undefined;
    try writePdf(io, path, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 100 100] /Contents 4 0 R >>",
        try std.fmt.bufPrint(&stream_buf, "<< /Length {d} >> stream\n{s}\nendstream", .{ content.len, content }),
    });
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};
    const doc = try Document.open(alloc, io, path, null, &err_buf);
    defer doc.deinit();

    const light = doc.renderPage(doc.root_ctx, 0, 1.0, 0, false, null).?;
    defer light.deinit();
    const night = doc.renderPage(doc.root_ctx, 0, 1.0, 0, true, null).?;
    defer night.deinit();

    for ([_][2]usize{ .{ 25, 75 }, .{ 75, 75 }, .{ 25, 25 }, .{ 75, 25 } }) |xy| {
        const at = xy[1] * @as(usize, @intCast(light.stride)) + xy[0] * 4;
        const src = light.samples[at..][0..3].*;
        var ui = src;
        dark.pixel(&ui);
        const got = night.samples[at..][0..3].*;
        try std.testing.expectEqual(ui, got);
    }
}

test "an annotation hidden for editing is left out of rendering" {
    const alloc = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    var err_buf: [256]u8 = @splat(0);

    const path = "/tmp/trapezist_hidden_test.pdf";
    try writeBlankPdf(io, path, 1);
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};
    const doc = try Document.open(alloc, io, path, null, &err_buf);
    defer doc.deinit();

    const counts = [_]c_int{2};
    const pts = [_]geometry.PointPt{ .{ .x = 100, .y = 100 }, .{ .x = 500, .y = 700 } };
    const ink_id = try doc.addInk(0, &counts, &pts, 20.0, .{ 0, 0, 0 }, 1.0);

    const Ink = struct {
        /// Dark pixels on the rendered page
        fn amount(d: *Document) usize {
            const pix = d.renderPage(d.root_ctx, 0, 0.5, 0, false, null).?;
            defer pix.deinit();
            var n: usize = 0;
            for (pix.samples[0..pix.len]) |v| n += @intFromBool(v < 128);
            return n;
        }
    };
    try std.testing.expect(Ink.amount(doc) > 0);
    doc.setHiddenAnnot(.{ .page_index = 0, .obj_num = ink_id });
    try std.testing.expectEqual(0, Ink.amount(doc));
    doc.setHiddenAnnot(null);
    try std.testing.expect(Ink.amount(doc) > 0);
}

test "text under the pointer follows edits and undo" {
    const alloc = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    var err_buf: [256]u8 = @splat(0);

    const path = "/tmp/trapezist_stext_test.pdf";
    try writeBlankPdf(io, path, 1);
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};
    const doc = try Document.open(alloc, io, path, null, &err_buf);
    defer doc.deinit();

    try std.testing.expect(!doc.textAt(0, 120, 110));
    _ = try doc.addFreeText(0, .{ .x0 = 100, .y0 = 100, .x1 = 400, .y1 = 130 }, "Some text", "Helv", 18, .{ 0, 0, 0 });
    try std.testing.expect(doc.textAt(0, 120, 115));
    _ = try doc.undo();
    try std.testing.expect(!doc.textAt(0, 120, 115));
}

test "undo and redo tell which page they changed" {
    const alloc = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    var err_buf: [256]u8 = @splat(0);

    const path = "/tmp/trapezist_undo_pages_test.pdf";
    try writeBlankPdf(io, path, 2);
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};
    const doc = try Document.open(alloc, io, path, null, &err_buf);
    defer doc.deinit();

    const rect: SelectionRect = .{ .x0 = 100, .y0 = 100, .x1 = 300, .y1 = 130 };
    const first = try doc.addFreeText(0, rect, "one", "Helv", 12, .{ 0, 0, 0 });
    _ = try doc.addFreeText(1, rect, "two", "Helv", 12, .{ 0, 0, 0 });
    // A merged move joins the step that made the annotation on page 0
    try doc.transformAnnot(0, first, mupdf.translate(5, 5), 1.0, false);
    try doc.transformAnnot(0, first, mupdf.translate(5, 5), 1.0, true);

    try std.testing.expectEqual(Changed{ .page = 0 }, try doc.undo());
    try std.testing.expectEqual(Changed{ .page = 1 }, try doc.undo());
    try std.testing.expectEqual(Changed{ .page = 1 }, try doc.redo());
    // A new edit after undoing replaces the step that could have been redone
    _ = try doc.addFreeText(1, rect, "three", "Helv", 12, .{ 0, 0, 0 });
    try std.testing.expectEqual(Changed{ .page = 1 }, try doc.undo());
    try std.testing.expectEqual(Changed{ .page = 1 }, try doc.undo());
    try std.testing.expectEqual(Changed{ .page = 0 }, try doc.undo());
}

test "every change is told to on_change, once" {
    const alloc = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    var err_buf: [256]u8 = @splat(0);

    const path = "/tmp/trapezist_on_change_test.pdf";
    try writeBlankPdf(io, path, 2);
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};
    const doc = try Document.open(alloc, io, path, null, &err_buf);
    defer doc.deinit();

    const Heard = struct {
        tags: [8]std.meta.Tag(Change) = undefined,
        pages: [8]usize = undefined,
        n: usize = 0,

        fn onChange(context: *anyopaque, change: Change) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.tags[self.n] = change;
            self.pages[self.n] = switch (change) {
                .pages => |p| p.len,
                else => 0,
            };
            self.n += 1;
        }
    };
    var heard: Heard = .{};
    doc.on_change = .{ .context = &heard, .func = Heard.onChange };

    const rect: SelectionRect = .{ .x0 = 100, .y0 = 100, .x1 = 300, .y1 = 130 };
    const text = try doc.addFreeText(0, rect, "one", "Helv", 12, .{ 0, 0, 0 });
    _ = try doc.moveAnnotToPage(0, text, 1, mupdf.translate(0, 50));
    _ = try doc.undo();
    try doc.rotatePages(&.{1}, 90);
    try doc.setMetadata("info:Title", "Told");
    // Hiding an annotation while it is dragged is no change
    doc.setHiddenAnnot(.{ .page_index = 0, .obj_num = text });
    doc.setHiddenAnnot(null);

    try std.testing.expectEqual(@as(usize, 5), heard.n);
    try std.testing.expectEqualSlices(std.meta.Tag(Change), &.{ .pages, .pages, .all_pages, .layout, .metadata }, heard.tags[0..5]);
    try std.testing.expectEqualSlices(usize, &.{ 1, 2 }, heard.pages[0..2]);
}

test "redaction marks remove what lies under them once applied, undoably, and saving drops it" {
    const alloc = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    var err_buf: [256]u8 = @splat(0);

    const src_path = "/tmp/trapezist_redact_test_src.pdf";
    const dst_path = "/tmp/trapezist_redact_test_dst.pdf";
    const content = "BT /F1 24 Tf 72 700 Td (Secret) Tj 228 0 Td (Public) Tj ET";
    try writePdf(io, src_path, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Contents 4 0 R /Resources << /Font << /F1 5 0 R >> >> >>",
        std.fmt.comptimePrint("<< /Length {d} >> stream\n{s}\nendstream", .{ content.len, content }),
        "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
    });
    defer std.Io.Dir.deleteFileAbsolute(io, src_path) catch {};
    defer std.Io.Dir.deleteFileAbsolute(io, dst_path) catch {};

    // "Secret" is drawn from (72, 92) on the page as MuPDF sees it, "Public" from (300, 92)
    const secret: SelectionRect = .{ .x0 = 70, .y0 = 70, .x1 = 150, .y1 = 100 };
    {
        const doc = try Document.open(alloc, io, src_path, null, &err_buf);
        defer doc.deinit();
        try std.testing.expect(doc.textAt(0, 90, 85));
        try std.testing.expect(doc.textAt(0, 320, 85));

        // Marked, the text is still there
        const mark = try doc.addRedaction(0, &.{secret});
        try std.testing.expect(mark > 0);
        const annots = doc.getPageAnnots(0);
        try std.testing.expectEqual(@as(usize, 1), annots.len);
        try std.testing.expectEqual(AnnotType.redact, annots[0].annot_type);
        try std.testing.expect(doc.textAt(0, 90, 85));
        try std.testing.expect(doc.canSaveIncrementally());

        // Applied, it is gone along with the mark; the rest stays
        try std.testing.expectEqual(@as(usize, 1), try doc.applyRedactions());
        try std.testing.expect(!doc.textAt(0, 90, 85));
        try std.testing.expect(doc.textAt(0, 320, 85));
        try std.testing.expectEqual(@as(usize, 0), doc.getPageAnnots(0).len);
        try std.testing.expect(!doc.canSaveIncrementally());

        // Undo brings the text and the mark back; redo removes them again
        try std.testing.expectEqual(Changed.any, try doc.undo());
        try std.testing.expect(doc.textAt(0, 90, 85));
        try std.testing.expectEqual(@as(usize, 1), doc.getPageAnnots(0).len);
        _ = try doc.redo();
        try std.testing.expect(!doc.textAt(0, 90, 85));

        // Nothing left to apply
        try std.testing.expectEqual(@as(usize, 0), try doc.applyRedactions());

        // Redacted at once, "Public" goes too, without a mark to apply, as one undo step
        const public: SelectionRect = .{ .x0 = 298, .y0 = 70, .x1 = 380, .y1 = 100 };
        try doc.redact(0, &.{public});
        try std.testing.expect(!doc.textAt(0, 320, 85));
        try std.testing.expectEqual(@as(usize, 0), doc.getPageAnnots(0).len);
        try std.testing.expectEqual(Changed{ .page = 0 }, try doc.undo());
        try std.testing.expect(doc.textAt(0, 320, 85));
        try std.testing.expectEqual(@as(usize, 0), doc.getPageAnnots(0).len);
        try doc.save(dst_path, false);
    }

    const saved = try Document.open(alloc, io, dst_path, null, &err_buf);
    defer saved.deinit();
    try std.testing.expect(!saved.textAt(0, 90, 85));
    try std.testing.expect(saved.textAt(0, 320, 85));
    try std.testing.expectEqual(@as(usize, 0), saved.getPageAnnots(0).len);
}

test "a line of page text is found, and replaced alone, as one undo step" {
    const alloc = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    var err_buf: [256]u8 = @splat(0);

    const path = "/tmp/trapezist_replace_test.pdf";
    // Three lines 14 pt apart at 12 pt, tightly set; the middle one over a grey band
    const content =
        "0.8 g 60 680 300 16 re f 0 g " ++
        "BT /F1 12 Tf 72 700 Td (First line, above.) Tj ET " ++
        "BT /F1 12 Tf 72 686 Td (Meeting on Thursday.) Tj ET " ++
        "BT /F2 12 Tf 72 672 Td (Last line, below.) Tj ET";
    try writePdf(io, path, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Contents 4 0 R /Resources << /Font << /F1 5 0 R /F2 6 0 R >> >> >>",
        std.fmt.comptimePrint("<< /Length {d} >> stream\n{s}\nendstream", .{ content.len, content }),
        "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
        "<< /Type /Font /Subtype /Type1 /BaseFont /Times-Roman >>",
    });
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};
    const doc = try Document.open(alloc, io, path, null, &err_buf);
    defer doc.deinit();

    // Baselines at y = 92, 106 and 120 as MuPDF sees the page
    try std.testing.expect(doc.lineAt(alloc, 0, 300, 103) == null);
    const line = doc.lineAt(alloc, 0, 80, 102) orelse return error.TestUnexpectedResult;
    defer line.deinit(alloc);
    try std.testing.expectEqualStrings("Meeting on Thursday.", line.text);
    try std.testing.expectApproxEqAbs(@as(f32, 106), line.origin.y, 0.5);
    try std.testing.expectApproxEqAbs(@as(f32, 12), line.size, 0.1);
    try std.testing.expectEqual(.sans, line.family);
    const last = doc.lineAt(alloc, 0, 80, 116) orelse return error.TestUnexpectedResult;
    defer last.deinit(alloc);
    try std.testing.expectEqual(.serif, last.family);

    // A pending redaction mark elsewhere on the page is left alone
    _ = try doc.addRedaction(0, &.{.{ .x0 = 400, .y0 = 400, .x1 = 450, .y1 = 450 }});

    const rect: SelectionRect = .{ .x0 = 72, .y0 = 96.4, .x1 = 250, .y1 = 112 };
    const obj = try doc.replaceText(0, line.band(), rect, "Meeting on Friday.", "Helv", 12, line.color);
    try std.testing.expect(obj != null);
    const Text = struct {
        fn at(d: *Document, x: f32, y: f32) ![:0]u8 {
            return (try d.copySelection(std.testing.allocator, 0, x, y, 400, y, .flow)) orelse try std.testing.allocator.dupeSentinel(u8, "", 0);
        }
    };
    {
        const above = try Text.at(doc, 72, 88);
        defer alloc.free(above);
        try std.testing.expectEqualStrings("First line, above.", std.mem.trim(u8, above, " \n"));
        const below = try Text.at(doc, 72, 116);
        defer alloc.free(below);
        try std.testing.expectEqualStrings("Last line, below.", std.mem.trim(u8, below, " \n"));
        const retyped = try Text.at(doc, 72, 102);
        defer alloc.free(retyped);
        try std.testing.expectEqualStrings("Meeting on Friday.", std.mem.trim(u8, retyped, " \n"));
    }
    var kinds: [2]AnnotType = undefined;
    for (doc.getPageAnnots(0), 0..) |a, i| kinds[i] = a.annot_type;
    try std.testing.expectEqual(@as(usize, 2), doc.getPageAnnots(0).len);
    try std.testing.expectEqual(AnnotType.redact, kinds[0]);
    try std.testing.expectEqual(AnnotType.free_text, kinds[1]);

    // One step undoes both the removal and the new text
    _ = try doc.undo();
    const back = try Text.at(doc, 72, 102);
    defer alloc.free(back);
    try std.testing.expectEqualStrings("Meeting on Thursday.", std.mem.trim(u8, back, " \n"));
    try std.testing.expectEqual(@as(usize, 1), doc.getPageAnnots(0).len);

    // Emptied, the line is only removed
    try std.testing.expect(try doc.replaceText(0, line.band(), rect, "", "Helv", 12, line.color) == null);
    try std.testing.expect(!doc.textAt(0, 80, 102));
}

test "annotations move to another page, and are copied and pasted within and across documents" {
    const alloc = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    var err_buf: [256]u8 = @splat(0);

    const path = "/tmp/trapezist_clip_test.pdf";
    const other_path = "/tmp/trapezist_clip_other_test.pdf";
    try writeBlankPdf(io, path, 2);
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};
    try writeBlankPdf(io, other_path, 1);
    defer std.Io.Dir.deleteFileAbsolute(io, other_path) catch {};
    const doc = try Document.open(alloc, io, path, null, &err_buf);
    defer doc.deinit();

    const text = try doc.addFreeText(0, .{ .x0 = 100, .y0 = 100, .x1 = 200, .y1 = 120 }, "Moved", "Helv", 12, .{ 0, 0, 0 });
    const hl = try doc.addTextMarkup(0, .highlight, &.{.{ .x0 = 100, .y0 = 300, .x1 = 200, .y1 = 316 }}, .{ 1, 1, 0 });
    try std.testing.expectEqualStrings("", doc.lastError());
    // A failed edit says why
    try std.testing.expectError(error.AnnotFailed, doc.addImageStamp(0, "/nonexistent/tpz.png", 0, 0, 100, 100));
    try std.testing.expect(doc.lastError().len > 0);

    // Dragged onto page 2, lower down: gone from page 1, there as one undo step
    const moved = try doc.moveAnnotToPage(0, text, 1, mupdf.translate(0, 50));
    try std.testing.expectEqual(@as(usize, 1), doc.getPageAnnots(0).len);
    const on_two = doc.getPageAnnots(1);
    try std.testing.expectEqual(@as(usize, 1), on_two.len);
    try std.testing.expectEqual(moved, on_two[0].obj_num);
    try std.testing.expectEqual(AnnotType.free_text, on_two[0].annot_type);
    try std.testing.expectEqualStrings("Moved", on_two[0].contents.?);
    try std.testing.expectApproxEqAbs(@as(f32, 150), on_two[0].rect.y0, 1.0);
    _ = try doc.undo();
    try std.testing.expectEqual(@as(usize, 2), doc.getPageAnnots(0).len);
    try std.testing.expectEqual(@as(usize, 0), doc.getPageAnnots(1).len);
    _ = try doc.redo();

    // The highlight, copied and pasted at a point on page 2, takes its quads along
    const clip = try doc.copyAnnot(alloc, 0, hl);
    defer alloc.free(clip);
    const pasted = try doc.pasteAnnot(1, clip, .{ .x = 300, .y = 500 });
    for (doc.getPageAnnots(1)) |a| if (a.obj_num == pasted) {
        try std.testing.expectEqual(AnnotType.highlight, a.annot_type);
        try std.testing.expectApproxEqAbs(@as(f32, 300), a.rect.x0, 2.0);
        try std.testing.expectApproxEqAbs(@as(f32, 500), a.rect.y0, 2.0);
    };
    // Pasted where it was, the original stays as it is
    _ = try doc.pasteAnnot(0, clip, null);
    try std.testing.expectEqual(@as(usize, 2), doc.getPageAnnots(0).len);

    // Into another document, kept on its page however far off the point is
    const other = try Document.open(alloc, io, other_path, null, &err_buf);
    defer other.deinit();
    const text_clip = try doc.copyAnnot(alloc, 1, moved);
    defer alloc.free(text_clip);
    _ = try other.pasteAnnot(0, text_clip, .{ .x = 5000, .y = 5000 });
    const there = other.getPageAnnots(0);
    try std.testing.expectEqual(@as(usize, 1), there.len);
    try std.testing.expectEqualStrings("Moved", there[0].contents.?);
    try std.testing.expect(there[0].rect.x1 <= 612.5 and there[0].rect.y1 <= 792.5);
}

test "a selection snaps to the word or the line around a point" {
    const alloc = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    var err_buf: [256]u8 = @splat(0);

    const path = "/tmp/trapezist_snap_test.pdf";
    const content =
        "BT /F1 12 Tf 72 700 Td (First line, above.) Tj ET " ++
        "BT /F1 12 Tf 72 686 Td (Meeting on Thursday.) Tj ET";
    try writePdf(io, path, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Contents 4 0 R /Resources << /Font << /F1 5 0 R >> >> >>",
        std.fmt.comptimePrint("<< /Length {d} >> stream\n{s}\nendstream", .{ content.len, content }),
        "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
    });
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};
    const doc = try Document.open(alloc, io, path, null, &err_buf);
    defer doc.deinit();

    // Inside "on", on the second line (baseline at y = 106 as MuPDF sees the page)
    const at: geometry.PointPt = .{ .x = 122, .y = 102 };
    const expected = [_]struct { SnapMode, []const u8 }{ .{ .words, "on" }, .{ .lines, "Meeting on Thursday." } };
    for (expected) |e| {
        var a = at;
        var b = at;
        doc.snapSelection(0, &a, &b, e[0]);
        const text = (try doc.copySelection(alloc, 0, a.x, a.y, b.x, b.y, .flow)) orelse return error.TestUnexpectedResult;
        defer alloc.free(text);
        try std.testing.expectEqualStrings(e[1], std.mem.trim(u8, text, " \n"));
    }

    // Dragged from inside "on" into "Thursday", either way, by whole words
    const into: geometry.PointPt = .{ .x = 150, .y = 102 };
    for ([_][2]geometry.PointPt{ .{ at, into }, .{ into, at } }) |ends| {
        var a = ends[0];
        var b = ends[1];
        doc.snapSelection(0, &a, &b, .words);
        const text = (try doc.copySelection(alloc, 0, a.x, a.y, b.x, b.y, .flow)) orelse return error.TestUnexpectedResult;
        defer alloc.free(text);
        try std.testing.expectEqualStrings("on Thursday.", std.mem.trim(u8, text, " \n"));
    }
}

/// A PDF of four pages told apart by width (100, 200, 300, 400 pt), the third with
/// a word at (72, 700)
fn writePagesPdf(io: std.Io, path: []const u8) !void {
    const content = "BT /F1 24 Tf 72 700 Td (Third) Tj ET";
    var buf: [128]u8 = undefined;
    try writePdf(io, path, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R 4 0 R 5 0 R 6 0 R] /Count 4 /Resources << /Font << /F1 8 0 R >> >> >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 100 792] >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 200 792] >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 300 792] /Contents 7 0 R >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 400 792] >>",
        try std.fmt.bufPrint(&buf, "<< /Length {d} >> stream\n{s}\nendstream", .{ content.len, content }),
        "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
    });
}

/// The pages' widths, which tell `writePagesPdf`'s pages apart
fn expectWidths(doc: *const Document, widths: []const f32) !void {
    try std.testing.expectEqual(widths.len, doc.pageCount());
    for (widths, doc.page_sizes) |w, s| try std.testing.expectEqual(w, s.width);
}

test "pages are moved, deleted, rotated and inserted, each undoably, and saved" {
    const alloc = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    var err_buf: [256]u8 = @splat(0);

    const path = "/tmp/trapezist_pages_test.pdf";
    const other = "/tmp/trapezist_pages_other_test.pdf";
    const saved = "/tmp/trapezist_pages_saved_test.pdf";
    try writePagesPdf(io, path);
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};
    try writeBlankPdf(io, other, 2);
    defer std.Io.Dir.deleteFileAbsolute(io, other) catch {};
    defer std.Io.Dir.deleteFileAbsolute(io, saved) catch {};

    {
        const doc = try Document.open(alloc, io, path, null, &err_buf);
        defer doc.deinit();
        try std.testing.expect(doc.textAt(2, 80, 85));

        // The third page goes first, its text with it
        try doc.movePages(&.{2}, 0);
        try expectWidths(doc, &.{ 300, 100, 200, 400 });
        try std.testing.expectEqualSlices(?usize, &.{ 1, 2, 0, 3 }, doc.page_map.?);
        try std.testing.expect(doc.textAt(0, 80, 85));
        try std.testing.expect(!doc.textAt(2, 80, 85));

        // Two pages move to the end, in the order given
        try doc.movePages(&.{ 1, 0 }, 4);
        try expectWidths(doc, &.{ 200, 400, 100, 300 });

        try doc.deletePages(&.{ 0, 2 });
        try expectWidths(doc, &.{ 400, 300 });
        try std.testing.expectEqualSlices(?usize, &.{ null, 0, null, 1 }, doc.page_map.?);
        try std.testing.expectError(error.PagesFailed, doc.deletePages(&.{ 0, 1 }));

        // Turned a quarter, a page is as wide as it was tall
        try doc.rotatePages(&.{1}, 90);
        try expectWidths(doc, &.{ 400, 792 });
        try std.testing.expectEqualSlices(?usize, &.{ 0, 1 }, doc.page_map.?);
        try std.testing.expectEqualSlices(?usize, &.{ 0, null }, doc.render_map.?);

        try doc.insertBlankPage(1, .{ .width = 500, .height = 600 });
        try expectWidths(doc, &.{ 400, 500, 792 });
        try std.testing.expectEqualSlices(?usize, &.{ 0, 2 }, doc.page_map.?);
        try std.testing.expectEqual(@as(usize, 4), try doc.insertFiles(3, &.{ other, other }));
        try expectWidths(doc, &.{ 400, 500, 792, 612, 612, 612, 612 });

        // Each change is one step, undone and redone with the pages as they were
        try std.testing.expectEqual(Changed.pages, try doc.undo());
        try expectWidths(doc, &.{ 400, 500, 792 });
        // Undone, the pages go back where they were, and the inserted ones go
        try std.testing.expectEqualSlices(?usize, &.{ 0, 1, 2, null, null, null, null }, doc.page_map.?);
        _ = try doc.undo();
        _ = try doc.undo();
        try expectWidths(doc, &.{ 400, 300 });
        try std.testing.expect(doc.textAt(1, 80, 85));
        _ = try doc.undo();
        _ = try doc.undo();
        try expectWidths(doc, &.{ 300, 100, 200, 400 });
        try std.testing.expectEqual(Changed.pages, try doc.redo());
        try expectWidths(doc, &.{ 200, 400, 100, 300 });
        try std.testing.expectEqualSlices(?usize, &.{ 3, 2, 0, 1 }, doc.page_map.?);
        try std.testing.expect(doc.textAt(3, 80, 85));

        try doc.save(saved, false);
    }

    const doc = try Document.open(alloc, io, saved, null, &err_buf);
    defer doc.deinit();
    try expectWidths(doc, &.{ 200, 400, 100, 300 });
    try std.testing.expect(doc.textAt(3, 80, 85));
}

test "pages are extracted to a new PDF, leaving the document as it was" {
    const alloc = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    var err_buf: [256]u8 = @splat(0);

    const path = "/tmp/trapezist_extract_test.pdf";
    const dest = "/tmp/trapezist_extract_dest_test.pdf";
    try writePagesPdf(io, path);
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};
    defer std.Io.Dir.deleteFileAbsolute(io, dest) catch {};

    const doc = try Document.open(alloc, io, path, null, &err_buf);
    defer doc.deinit();
    try doc.extractPages(&.{ 3, 2 }, dest);
    try expectWidths(doc, &.{ 100, 200, 300, 400 });
    try std.testing.expect(!doc.hasUnsavedChanges());

    const out = try Document.open(alloc, io, dest, null, &err_buf);
    defer out.deinit();
    try expectWidths(out, &.{ 400, 300 });
    try std.testing.expect(out.textAt(1, 80, 85));
}

test "a search matches over lines and soft hyphens, but not pages, which wordsFrom follows" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = undefined;
    const path = "/tmp/trapezist_search_lines_test.epub";
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};
    // At 30pt a few words fit on a line, the long ones broken at their soft hyphens
    try writeEpub(io, path, "",
        \\<p>alpha beta gamma delta epsilon zeta eta theta iota kappa lambda mu nu xi omicron pi rho
        \\sigma tau upsilon phi chi psi omega alpha2 beta2 gamma2 delta2 epsilon2 zeta2 eta2 theta2 iota2
        \\kappa2 lambda2 mu2 nu2 xi2 omicron2 pi2 rho2 sigma2 tau2 upsilon2 phi2 chi2 psi2 omega2
        \\super&#173;cali&#173;fragi&#173;listic expi&#173;ali&#173;docious</p><p>at the end</p>
    );
    const doc = try openWithLayout(allocator, io, path, null, .{ .em = 30 }, &err_buf);
    defer doc.deinit();

    var found: std.ArrayList(SearchMatch) = .empty;
    defer {
        for (found.items) |hit| hit.deinit(allocator);
        found.deinit(allocator);
    }
    for ([_]struct { [:0]const u8, ?usize }{
        // Over lines, so a place's words needn't be on one line
        .{ "beta gamma delta epsilon zeta eta theta", 0 },
        // Words hyphenated over lines whole, as wordsFrom gives them
        .{ "supercalifragilistic expialidocious", 1 },
        // Not over a page break, which findNear looks for the words before
        .{ "the end", 2 },
        .{ "expialidocious at the end", null },
        .{ "chi2", 1 },
    }) |case| {
        for (found.items) |hit| hit.deinit(allocator);
        found.clearRetainingCapacity();
        for (0..doc.pageCount()) |p| try doc.searchPage(allocator, p, case[0], .{}, &found);
        try std.testing.expectEqual(case[1], if (found.items.len > 0) found.items[0].page_index else null);
    }

    // A match over lines is one, with a box on each line, and its first line for context
    {
        var over: std.ArrayList(SearchMatch) = .empty;
        defer {
            for (over.items) |hit| hit.deinit(allocator);
            over.deinit(allocator);
        }
        try doc.searchPage(allocator, 0, "beta gamma delta epsilon zeta eta theta", .{}, &over);
        try std.testing.expectEqual(@as(usize, 1), over.items.len);
        const hit = over.items[0];
        try std.testing.expect(hit.more.len > 0);
        const cx = hit.context.?;
        try std.testing.expect(std.mem.startsWith(u8, cx[hit.match_start..], "beta"));
        try std.testing.expectEqual(cx.len, hit.match_start + hit.match_len);
    }

    // Six words from the line of "chi2", over the lines and hyphens after it
    const chi = found.items[0];
    const words = doc.wordsFrom(allocator, chi.page_index, chi.rect.y0) orelse return error.NoWords;
    defer allocator.free(words);
    try std.testing.expectEqualStrings("upsilon2 phi2 chi2 psi2 omega2 supercalifragilistic", words);
}

test "a place in a book is found again once its text is laid out larger, even over a page break" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // Numbered sentences, so every line reads differently
    var html: std.ArrayList(u8) = .empty;
    defer html.deinit(allocator);
    try html.appendSlice(allocator, "<html><body>");
    for (0..400) |i| try html.print(allocator, "<p>Paragraph {d} tells of the river number {d} and the town of {d} beside it.</p>", .{ i, i * 7, i * 13 });
    try html.appendSlice(allocator, "</body></html>");
    try tmp.dir.writeFile(io, .{ .sub_path = "book.html", .data = html.items });
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &path_buf);
    const path = try std.fmt.allocPrintSentinel(allocator, "{s}/book.html", .{path_buf[0..dir_len]}, 0);
    defer allocator.free(path);

    var err_buf: [256]u8 = undefined;
    const small = try openWithLayout(allocator, io, path, null, .{ .em = 10 }, &err_buf);
    defer small.deinit();
    try std.testing.expect(small.isReflowable());
    const page = small.pageCount() / 2;
    const words = small.wordsFrom(allocator, page, small.page_sizes[page].height / 2) orelse return error.NoWords;
    defer allocator.free(words);
    const two = words[0..std.mem.indexOfScalarPos(u8, words, std.mem.indexOfScalar(u8, words, ' ').? + 1, ' ').?];

    // At 16pt the words are found whole; at 48pt a page breaks within them, and the
    // first ones are found at the end of the page
    for ([_]f32{ 16, 48 }) |em| {
        const large = try openWithLayout(allocator, io, path, null, .{ .em = em }, &err_buf);
        defer large.deinit();
        try std.testing.expect(large.pageCount() > small.pageCount());
        const guess = page * large.pageCount() / small.pageCount();
        const m = large.findNear(allocator, words, guess) orelse return error.NotFound;
        // The rest of the page from the match, its lines joined
        const size = large.page_sizes[m.page_index];
        const rest = (try large.copySelection(allocator, m.page_index, 0.0, m.rect.y0, size.width, size.height, .flow)) orelse return error.NoText;
        defer allocator.free(rest);
        std.mem.replaceScalar(u8, rest, '\n', ' ');
        try std.testing.expect(std.mem.startsWith(u8, rest, two));
        try std.testing.expectEqual(em == 16, std.mem.indexOf(u8, rest, words) != null);
    }
}

test "form fields are listed with the page's annotations, and filled in" {
    const alloc = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    var err_buf: [256]u8 = @splat(0);

    const path = "/tmp/trapezist_form_test.pdf";
    try writePdf(io, path, &.{
        "<< /Type /Catalog /Pages 2 0 R /AcroForm << /Fields [4 0 R 5 0 R] /DA (/Helv 0 Tf 0 g) >> >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Annots [4 0 R 5 0 R] >>",
        "<< /Type /Annot /Subtype /Widget /FT /Tx /T (Name) /Rect [72 700 300 720] /P 3 0 R /F 4 /DA (/Helv 0 Tf 0 g) >>",
        "<< /Type /Annot /Subtype /Widget /FT /Btn /T (Agree) /Rect [72 650 90 668] /P 3 0 R /F 4 /V /Off /AS /Off /AP << /N << /Yes 6 0 R /Off 6 0 R >> >> >>",
        "<< /Type /XObject /Subtype /Form /BBox [0 0 18 18] /Length 0 >> stream\n\nendstream",
    });
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};

    const doc = try Document.open(alloc, io, path, null, &err_buf);
    defer doc.deinit();
    const annots = doc.getPageAnnots(0);
    try std.testing.expectEqual(@as(usize, 2), annots.len);
    var text: ?PageAnnot = null;
    var check: ?PageAnnot = null;
    for (annots) |an| {
        try std.testing.expectEqual(AnnotType.widget, an.annot_type);
        switch (an.widget_type) {
            .text => text = an,
            .checkbox => check = an,
            else => {},
        }
    }

    try doc.setTextWidgetValue(0, text.?.obj_num, "Ada");
    try doc.toggleWidget(0, check.?.obj_num);
    for (doc.getPageAnnots(0)) |an| if (an.widget_type == .text) {
        try std.testing.expectEqualStrings("Ada", an.contents.?);
    } else {
        try std.testing.expectEqualStrings("Yes", an.contents.?);
    };
}

test "annotations and form fields are listed together, bottom to top as /Annots has them" {
    const alloc = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    var err_buf: [256]u8 = @splat(0);

    // A stamp under a field, and another over it, as when a picture is put on a form
    const path = "/tmp/trapezist_annot_order_test.pdf";
    try writePdf(io, path, &.{
        "<< /Type /Catalog /Pages 2 0 R /AcroForm << /Fields [5 0 R] >> >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Annots [4 0 R 5 0 R 6 0 R] >>",
        "<< /Type /Annot /Subtype /Stamp /Rect [72 600 200 700] /P 3 0 R >>",
        "<< /Type /Annot /Subtype /Widget /FT /Btn /Ff 65536 /T (Photo) /Rect [72 600 200 700] /P 3 0 R /F 4 >>",
        "<< /Type /Annot /Subtype /Stamp /Rect [80 610 190 690] /P 3 0 R >>",
    });
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};

    const doc = try Document.open(alloc, io, path, null, &err_buf);
    defer doc.deinit();
    const annots = doc.getPageAnnots(0);
    try std.testing.expectEqual(@as(usize, 3), annots.len);
    for (annots, [_]i32{ 4, 5, 6 }, [_]AnnotType{ .stamp, .widget, .stamp }) |a, num, kind| {
        try std.testing.expectEqual(num, a.obj_num);
        try std.testing.expectEqual(kind, a.annot_type);
    }
}

fn expectMarked(doc: *Document, page_index: usize, expected: []const []const u8) !void {
    const marked = try doc.markedTexts(std.testing.allocator, page_index);
    defer freeMarkedTexts(std.testing.allocator, marked);
    try std.testing.expectEqual(expected.len, marked.len);
    for (expected, marked) |e, m| try std.testing.expectEqualStrings(e, m.text);
}

test "a highlight is listed with the text it marks, its colour and its kind" {
    const alloc = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    var err_buf: [256]u8 = @splat(0);

    const path = "/tmp/trapezist_marked_text_test.pdf";
    const content = "BT /F1 24 Tf 72 700 Td (Secret) Tj 228 0 Td (Public) Tj ET";
    try writePdf(io, path, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Contents 4 0 R /Resources << /Font << /F1 5 0 R >> >> >>",
        std.fmt.comptimePrint("<< /Length {d} >> stream\n{s}\nendstream", .{ content.len, content }),
        "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
    });
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};

    const doc = try Document.open(alloc, io, path, null, &err_buf);
    defer doc.deinit();
    // "Secret" is drawn from (72, 92) on the page as MuPDF sees it
    _ = try doc.addTextMarkup(0, .highlight, &.{.{ .x0 = 70, .y0 = 70, .x1 = 150, .y1 = 100 }}, .{ 1.0, 0.9, 0.2 });
    const annots = doc.getPageAnnots(0);
    try std.testing.expectEqual(@as(usize, 1), annots.len);
    try std.testing.expectEqual(AnnotType.highlight, annots[0].annot_type);
    try std.testing.expect(annots[0].has_color);
    try expectMarked(doc, 0, &.{"Secret"});
    try std.testing.expect(annots[0].author == null);

    // The other kinds of markup, listed by their own names
    const struck = try doc.addTextMarkup(0, .strike_out, &.{.{ .x0 = 298, .y0 = 70, .x1 = 380, .y1 = 100 }}, .{ 0.9, 0.1, 0.1 });
    const listed = doc.getPageAnnots(0);
    try std.testing.expectEqual(@as(usize, 2), listed.len);
    try std.testing.expectEqual(struck, listed[1].obj_num);
    try std.testing.expectEqual(AnnotType.strike_out, listed[1].annot_type);
    try expectMarked(doc, 0, &.{ "Secret", "Public" });

    // Recoloured in place, then made an underline over the same word, in one undo step
    const red = try doc.remark(0, struck, .strike_out, .{ 0.2, 0.8, 0.4 }, true);
    try std.testing.expectEqual(struck, red);
    const under = try doc.remark(0, red, .underline, .{ 0.2, 0.8, 0.4 }, true);
    const relisted = doc.getPageAnnots(0);
    try std.testing.expectEqual(@as(usize, 2), relisted.len);
    try std.testing.expectEqual(under, relisted[1].obj_num);
    try std.testing.expectEqual(AnnotType.underline, relisted[1].annot_type);
    try expectMarked(doc, 0, &.{ "Secret", "Public" });
    _ = try doc.undo();
    try std.testing.expectEqual(@as(usize, 1), doc.getPageAnnots(0).len);

    // Signed once there is a name to sign with
    setAnnotAuthor("Ada Lovelace");
    defer setAnnotAuthor("");
    _ = try doc.addTextMarkup(0, .highlight, &.{.{ .x0 = 298, .y0 = 70, .x1 = 380, .y1 = 100 }}, .{ 1.0, 0.9, 0.2 });
    const signed = doc.getPageAnnots(0);
    try std.testing.expectEqual(@as(usize, 2), signed.len);
    try std.testing.expectEqualStrings("Ada Lovelace", signed[1].author.?);
    try expectMarked(doc, 0, &.{ "Secret", "Public" });
}

test "a note is put on a page, kept on it, and given new text" {
    const alloc = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    var err_buf: [256]u8 = @splat(0);

    const path = "/tmp/trapezist_note_test.pdf";
    try writeBlankPdf(io, path, 1);
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};

    const doc = try Document.open(alloc, io, path, null, &err_buf);
    defer doc.deinit();
    // At the right edge, its icon moves left to stay on the page
    const size = doc.page_sizes[0];
    const obj = try doc.addNote(0, size.width, 100, .{ 0.96, 0.83, 0.18 }, "First");
    var a = doc.getPageAnnots(0)[0];
    try std.testing.expectEqual(obj, a.obj_num);
    try std.testing.expectEqual(AnnotType.note, a.annot_type);
    try std.testing.expect(a.annot_type.can(.move));
    try std.testing.expectEqualStrings("First", a.contents.?);
    // Dated, for who reads it in a review
    try std.testing.expect(a.modified > 0);
    try std.testing.expect(a.rect.x1 <= size.width + 0.5);
    try std.testing.expectApproxEqAbs(@as(f32, 100), a.rect.y0, 0.5);

    try doc.setAnnotContents(0, obj, "Second\nline", false);
    a = doc.getPageAnnots(0)[0];
    try std.testing.expectEqualStrings("Second\nline", a.contents.?);
    try std.testing.expect(doc.canUndo());
    _ = try doc.undo();
    try std.testing.expectEqualStrings("First", doc.getPageAnnots(0)[0].contents.?);
}

test "a note is answered, and its replies go with it" {
    const alloc = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    var err_buf: [256]u8 = @splat(0);

    const path = "/tmp/trapezist_reply_test.pdf";
    try writeBlankPdf(io, path, 1);
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};

    const doc = try Document.open(alloc, io, path, null, &err_buf);
    defer doc.deinit();
    const note = try doc.addNote(0, 100, 100, .{ 0.96, 0.83, 0.18 }, "Why?");
    const reply = try doc.addReply(0, note, "Because.", false);
    const again = try doc.addReply(0, reply, "Ah.", true);
    const annots = doc.getPageAnnots(0);
    try std.testing.expectEqual(@as(usize, 3), annots.len);
    try std.testing.expectEqual(@as(i32, 0), annots[0].in_reply_to);
    try std.testing.expectEqual(note, annots[1].in_reply_to);
    try std.testing.expectEqualStrings("Because.", annots[1].contents.?);
    try std.testing.expectEqual(AnnotType.note, annots[1].annot_type);
    try std.testing.expectEqual(reply, annots[2].in_reply_to);
    try std.testing.expectEqual(again, annots[2].obj_num);

    // Both replies were one step
    _ = try doc.undo();
    try std.testing.expectEqual(@as(usize, 1), doc.getPageAnnots(0).len);
    _ = try doc.redo();

    // Deleting a reply, with the one answering it, as part of the last edit
    try doc.setAnnotContents(0, note, "Why not?", false);
    try doc.deleteAnnot(0, reply, true);
    try std.testing.expectEqual(@as(usize, 1), doc.getPageAnnots(0).len);
    _ = try doc.undo();
    try std.testing.expectEqual(@as(usize, 3), doc.getPageAnnots(0).len);
    try std.testing.expectEqualStrings("Why?", doc.getPageAnnots(0)[0].contents.?);
    _ = try doc.redo();

    try doc.deleteAnnot(0, note, false);
    try std.testing.expectEqual(@as(usize, 0), doc.getPageAnnots(0).len);
}

test "shapes are drawn, moved, resized and restyled" {
    const alloc = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    var err_buf: [256]u8 = @splat(0);

    const path = "/tmp/trapezist_shape_test.pdf";
    try writeBlankPdf(io, path, 1);
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};

    const doc = try Document.open(alloc, io, path, null, &err_buf);
    defer doc.deinit();
    const red = [3]f32{ 0.88, 0.11, 0.14 };
    const box = try doc.addShape(0, .rectangle, .{ .x = 200, .y = 300 }, .{ .x = 100, .y = 200 }, red, 2);
    const ring = try doc.addShape(0, .ellipse, .{ .x = 300, .y = 300 }, .{ .x = 400, .y = 350 }, red, 2);
    const arrow = try doc.addShape(0, .arrow, .{ .x = 100, .y = 500 }, .{ .x = 300, .y = 400 }, red, 3);
    var annots = doc.getPageAnnots(0);
    try std.testing.expectEqual(@as(usize, 3), annots.len);
    for (annots, [_]AnnotType{ .square, .circle, .line }) |a, t| {
        try std.testing.expectEqual(t, a.annot_type);
        try std.testing.expect(a.annot_type.can(.move));
    }
    // The box between the corners, whichever way it was drawn
    try std.testing.expect(annots[0].rect.x0 <= 100.5 and annots[0].rect.x1 >= 199.5);
    try std.testing.expect(annots[0].rect.y0 <= 200.5 and annots[0].rect.y1 >= 299.5);
    try std.testing.expectApproxEqAbs(@as(f32, 3), annots[2].border_width, 0.01);
    // The arrow spans its ends, and its head
    try std.testing.expect(annots[2].rect.x0 <= 100 and annots[2].rect.x1 >= 300);

    try doc.transformAnnot(0, arrow, mupdf.translate(10, 20), 1.0, false);
    annots = doc.getPageAnnots(0);
    try std.testing.expect(annots[2].rect.x0 <= 110 and annots[2].rect.x1 >= 310);
    try std.testing.expect(annots[2].rect.y0 <= 420 and annots[2].rect.y1 >= 520);
    try std.testing.expect(annots[2].rect.x0 > 100);

    // Twice as big: its line too
    try doc.transformAnnot(0, ring, mupdf.scaleAbout(2, 2, 300, 300), 2.0, false);
    try doc.setAnnotStyle(0, box, null, 5, false);
    annots = doc.getPageAnnots(0);
    try std.testing.expect(annots[1].rect.x1 >= 499);
    try std.testing.expectApproxEqAbs(@as(f32, 4), annots[1].border_width, 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 5), annots[0].border_width, 0.01);
}

test "polygons are drawn, and a rectangle turned becomes one, keeping its replies" {
    const alloc = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    var err_buf: [256]u8 = @splat(0);

    const path = "/tmp/trapezist_polygon_test.pdf";
    try writeBlankPdf(io, path, 1);
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};

    const doc = try Document.open(alloc, io, path, null, &err_buf);
    defer doc.deinit();
    const blue = [3]f32{ 0.21, 0.52, 0.89 };
    const tri = try doc.addPolygon(0, &.{ .{ .x = 100, .y = 100 }, .{ .x = 200, .y = 100 }, .{ .x = 150, .y = 180 } }, blue, 2);
    var a = doc.getPageAnnots(0)[0];
    try std.testing.expectEqual(tri, a.obj_num);
    try std.testing.expectEqual(AnnotType.polygon, a.annot_type);
    try std.testing.expect(a.rect.x0 <= 100 and a.rect.x1 >= 200 and a.rect.y1 >= 180);
    try doc.transformAnnot(0, tri, mupdf.translate(50, 0), 1.0, false);
    a = doc.getPageAnnots(0)[0];
    try std.testing.expect(a.rect.x0 > 140 and a.rect.x1 >= 250);

    const box = try doc.addShape(0, .rectangle, .{ .x = 300, .y = 300 }, .{ .x = 400, .y = 340 }, blue, 2);
    _ = try doc.addReply(0, box, "Turn it", false);
    // A quarter turn about its middle: as tall as it was wide
    try doc.transformAnnot(0, box, mupdf.rotateAbout(90.0, 350, 320), 1.0, false);
    const annots = doc.getPageAnnots(0);
    try std.testing.expectEqual(@as(usize, 3), annots.len);
    try std.testing.expectEqual(box, annots[1].obj_num);
    try std.testing.expectEqual(AnnotType.polygon, annots[1].annot_type);
    try std.testing.expect(annots[1].rect.y1 - annots[1].rect.y0 > 95);
    try std.testing.expect(annots[1].rect.x1 - annots[1].rect.x0 < 50);
    try std.testing.expectEqual(box, annots[2].in_reply_to);
}

test "a caret marks where text goes, and says what" {
    const alloc = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    var err_buf: [256]u8 = @splat(0);

    const path = "/tmp/trapezist_caret_test.pdf";
    try writeBlankPdf(io, path, 1);
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};

    const doc = try Document.open(alloc, io, path, null, &err_buf);
    defer doc.deinit();
    const obj = try doc.addCaret(0, .{ .x0 = 100, .y0 = 200, .x1 = 106, .y1 = 206 }, .{ 0.21, 0.52, 0.89 });
    try doc.setAnnotContents(0, obj, "not ", true);
    const a = doc.getPageAnnots(0)[0];
    try std.testing.expectEqual(AnnotType.caret, a.annot_type);
    try std.testing.expectEqualStrings("not ", a.contents.?);
    // MuPDF draws it with some room around
    try std.testing.expect(a.rect.x0 <= 100 and a.rect.x1 >= 106);
    try std.testing.expect(a.rect.y0 <= 200 and a.rect.y1 >= 206);
    try std.testing.expect(a.rect.x1 - a.rect.x0 < 30);
    // Added and said in one step
    _ = try doc.undo();
    try std.testing.expectEqual(@as(usize, 0), doc.getPageAnnots(0).len);
}

test "an image is put on a page as a stamp, scaled down to fit and kept on the page" {
    const alloc = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    var err_buf: [256]u8 = @splat(0);

    const pdf_path = "/tmp/trapezist_stamp_test.pdf";
    const img_path = "/tmp/trapezist_stamp_test.ppm";
    try writeBlankPdf(io, pdf_path, 1);
    defer std.Io.Dir.deleteFileAbsolute(io, pdf_path) catch {};
    // 400 x 200 pixels of red
    var ppm: std.ArrayList(u8) = .empty;
    defer ppm.deinit(alloc);
    try ppm.appendSlice(alloc, "P6\n400 200\n255\n");
    for (0..400 * 200) |_| try ppm.appendSlice(alloc, &.{ 255, 0, 0 });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = img_path, .data = ppm.items });
    defer std.Io.Dir.deleteFileAbsolute(io, img_path) catch {};

    const doc = try Document.open(alloc, io, pdf_path, null, &err_buf);
    defer doc.deinit();
    // Near the right edge, and no more than 100pt wide: it keeps its proportions, and
    // moves left to stay on the page
    const size = doc.page_sizes[0];
    const obj = try doc.addImageStamp(0, img_path, size.width - 10, 50, 100, 300);
    const annots = doc.getPageAnnots(0);
    try std.testing.expectEqual(@as(usize, 1), annots.len);
    const a = annots[0];
    try std.testing.expectEqual(obj, a.obj_num);
    try std.testing.expectEqual(AnnotType.stamp, a.annot_type);
    try std.testing.expect(a.annot_type.can(.move));
    try std.testing.expectEqualStrings("trapezist_stamp_test.ppm", a.contents.?);
    try std.testing.expectApproxEqAbs(@as(f32, 100), a.rect.x1 - a.rect.x0, 1.0);
    try std.testing.expectApproxEqAbs(@as(f32, 50), a.rect.y1 - a.rect.y0, 1.0);
    try std.testing.expect(a.rect.x1 <= size.width + 0.5);
    try std.testing.expectApproxEqAbs(@as(f32, 50), a.rect.y0, 1.0);

    // Another image, square: as wide, from the same corner, as tall as it is wide
    const square_path = "/tmp/trapezist_stamp_square.ppm";
    ppm.clearRetainingCapacity();
    try ppm.appendSlice(alloc, "P6\n10 10\n255\n");
    for (0..10 * 10) |_| try ppm.appendSlice(alloc, &.{ 0, 0, 255 });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = square_path, .data = ppm.items });
    defer std.Io.Dir.deleteFileAbsolute(io, square_path) catch {};
    const before = a.rect;
    try doc.setStampImage(0, obj, square_path);
    const changed = doc.getPageAnnots(0)[0];
    try std.testing.expectEqual(obj, changed.obj_num);
    try std.testing.expectEqualStrings("trapezist_stamp_square.ppm", changed.contents.?);
    try std.testing.expectApproxEqAbs(before.x0, changed.rect.x0, 0.5);
    try std.testing.expectApproxEqAbs(before.y0, changed.rect.y0, 0.5);
    try std.testing.expectApproxEqAbs(changed.rect.x1 - changed.rect.x0, changed.rect.y1 - changed.rect.y0, 0.5);
}

test "compress writes a copy of the file and leaves the open document alone" {
    const alloc = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    var err_buf: [256]u8 = @splat(0);

    const src_path = "/tmp/trapezist_compress_test_src.pdf";
    const dst_path = "/tmp/trapezist_compress_test_dst.pdf";
    const saved_path = "/tmp/trapezist_compress_test_saved.pdf";
    try writeBlankPdf(io, src_path, 2);
    defer std.Io.Dir.deleteFileAbsolute(io, saved_path) catch {};
    defer std.Io.Dir.deleteFileAbsolute(io, src_path) catch {};
    defer std.Io.Dir.deleteFileAbsolute(io, dst_path) catch {};

    {
        const doc = try Document.open(alloc, io, src_path, null, &err_buf);
        defer doc.deinit();
        _ = try doc.addFreeText(0, .{ .x0 = 72.0, .y0 = 100.0, .x1 = 260.0, .y1 = 130.0 }, "Kept", "Helv", 12.0, .{ 0, 0, 0 });
        try doc.save(src_path, true);
        _ = try doc.addFreeText(0, .{ .x0 = 72.0, .y0 = 200.0, .x1 = 260.0, .y1 = 230.0 }, "Unsaved", "Helv", 12.0, .{ 0, 0, 0 });
        try doc.rewrite(src_path, dst_path, null, .{ .compress = .{
            .garbage = 4,
            .max_effort = true,
            .clean_content = true,
            .sanitize = true,
            .subset_fonts = true,
            .image_dpi = 72,
            .jpeg_quality = 50,
        } });
        // Untouched, with its unsaved change
        try std.testing.expect(doc.hasUnsavedChanges());
        try std.testing.expectEqual(@as(usize, 2), doc.getPageAnnots(0).len);
        try doc.save(saved_path, false);
    }
    {
        const saved = try Document.open(alloc, io, saved_path, null, &err_buf);
        defer saved.deinit();
        try std.testing.expectEqual(@as(usize, 2), saved.getPageAnnots(0).len);
    }

    const copy = try Document.open(alloc, io, dst_path, null, &err_buf);
    defer copy.deinit();
    try std.testing.expectEqual(@as(usize, 2), copy.pageCount());
    try std.testing.expectEqual(@as(usize, 1), copy.getPageAnnots(0).len);
}

test "a signature is put on a page as a stamp named Signature" {
    const alloc = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    var err_buf: [256]u8 = @splat(0);

    const pdf_path = "/tmp/trapezist_signature_test.pdf";
    const img_path = "/tmp/trapezist_signature_test.ppm";
    try writeBlankPdf(io, pdf_path, 1);
    defer std.Io.Dir.deleteFileAbsolute(io, pdf_path) catch {};
    // 300 x 100 pixels of black
    var ppm: std.ArrayList(u8) = .empty;
    defer ppm.deinit(alloc);
    try ppm.appendSlice(alloc, "P6\n300 100\n255\n");
    for (0..300 * 100) |_| try ppm.appendSlice(alloc, &.{ 0, 0, 0 });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = img_path, .data = ppm.items });
    defer std.Io.Dir.deleteFileAbsolute(io, img_path) catch {};

    const doc = try Document.open(alloc, io, pdf_path, null, &err_buf);
    defer doc.deinit();
    const obj = try doc.addSignature(0, img_path, 72, 72, 150, 100);
    const a = doc.getPageAnnots(0)[0];
    try std.testing.expectEqual(obj, a.obj_num);
    try std.testing.expectEqual(AnnotType.stamp, a.annot_type);
    try std.testing.expectEqualStrings("Signature", a.contents.?);
    try std.testing.expectApproxEqAbs(@as(f32, 150), a.rect.x1 - a.rect.x0, 1.0);
    try std.testing.expectApproxEqAbs(@as(f32, 50), a.rect.y1 - a.rect.y0, 1.0);
}

test "a picture turns about its centre, keeps its size when moved, and turns back" {
    const alloc = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    var err_buf: [256]u8 = @splat(0);

    const pdf_path = "/tmp/trapezist_turn_stamp_test.pdf";
    const img_path = "/tmp/trapezist_turn_stamp_test.ppm";
    try writeBlankPdf(io, pdf_path, 1);
    defer std.Io.Dir.deleteFileAbsolute(io, pdf_path) catch {};
    // 200 x 100 pixels
    var ppm: std.ArrayList(u8) = .empty;
    defer ppm.deinit(alloc);
    try ppm.appendSlice(alloc, "P6\n200 100\n255\n");
    for (0..200 * 100) |_| try ppm.appendSlice(alloc, &.{ 0, 0, 0 });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = img_path, .data = ppm.items });
    defer std.Io.Dir.deleteFileAbsolute(io, img_path) catch {};

    const doc = try Document.open(alloc, io, pdf_path, null, &err_buf);
    defer doc.deinit();
    const obj = try doc.addSignature(0, img_path, 100, 100, 200, 100);
    const r0 = doc.getPageAnnots(0)[0].rect;
    try std.testing.expectApproxEqAbs(@as(f32, 200), r0.x1 - r0.x0, 0.5);
    try std.testing.expectApproxEqAbs(@as(f32, 100), r0.y1 - r0.y0, 0.5);
    const cx = (r0.x0 + r0.x1) / 2;
    const cy = (r0.y0 + r0.y1) / 2;

    // A quarter turn: 100 wide, 200 high, about the same centre
    try doc.transformAnnot(0, obj, mupdf.rotateAbout(90.0, cx, cy), 1.0, false);
    const r1 = doc.getPageAnnots(0)[0].rect;
    try std.testing.expectApproxEqAbs(@as(f32, 100), r1.x1 - r1.x0, 0.5);
    try std.testing.expectApproxEqAbs(@as(f32, 200), r1.y1 - r1.y0, 0.5);
    try std.testing.expectApproxEqAbs(cx, (r1.x0 + r1.x1) / 2, 0.5);
    try std.testing.expectApproxEqAbs(cy, (r1.y0 + r1.y1) / 2, 0.5);

    // Moved, it stays as turned
    try doc.transformAnnot(0, obj, mupdf.translate(10, 20), 1.0, false);
    const r2 = doc.getPageAnnots(0)[0].rect;
    try std.testing.expectApproxEqAbs(@as(f32, 100), r2.x1 - r2.x0, 0.5);
    try std.testing.expectApproxEqAbs(@as(f32, 200), r2.y1 - r2.y0, 0.5);
    try std.testing.expectApproxEqAbs(r1.x0 + 10, r2.x0, 0.5);

    // Turned back, it is upright and as it was
    try doc.transformAnnot(0, obj, mupdf.rotateAbout(-90.0, cx + 10, cy + 20), 1.0, false);
    const r3 = doc.getPageAnnots(0)[0].rect;
    try std.testing.expectApproxEqAbs(@as(f32, 200), r3.x1 - r3.x0, 0.5);
    try std.testing.expectApproxEqAbs(@as(f32, 100), r3.y1 - r3.y0, 0.5);
}

test "protecting asks for the password to open, and removing it takes it away" {
    const alloc = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    var err_buf: [256]u8 = @splat(0);

    const src_path = "/tmp/trapezist_protect_test_src.pdf";
    const locked_path = "/tmp/trapezist_protect_test_locked.pdf";
    const open_path = "/tmp/trapezist_protect_test_open.pdf";
    try writeBlankPdf(io, src_path, 1);
    defer std.Io.Dir.deleteFileAbsolute(io, src_path) catch {};
    defer std.Io.Dir.deleteFileAbsolute(io, locked_path) catch {};
    defer std.Io.Dir.deleteFileAbsolute(io, open_path) catch {};

    {
        const doc = try Document.open(alloc, io, src_path, null, &err_buf);
        defer doc.deinit();
        try std.testing.expect(!doc.isEncrypted());
        try doc.rewrite(src_path, locked_path, null, .{ .encryption = .{ .protect = .{
            .user_password = "sesame",
            .owner_password = "owner",
            .allow = .{ .copy = false },
        } } });
    }
    try std.testing.expectError(OpenError.NeedsPassword, Document.open(alloc, io, locked_path, null, &err_buf));
    try std.testing.expectError(OpenError.NeedsPassword, Document.open(alloc, io, locked_path, "wrong", &err_buf));
    {
        const doc = try Document.open(alloc, io, locked_path, "sesame", &err_buf);
        defer doc.deinit();
        try std.testing.expect(doc.isEncrypted());
        var buf: [128]u8 = undefined;
        try std.testing.expect(std.mem.indexOf(u8, doc.metadata("encryption", &buf).?, "AES") != null);
        // Kept as it was by any other rewrite
        try doc.rewrite(locked_path, open_path, "sesame", .{});
    }
    try std.testing.expectError(OpenError.NeedsPassword, Document.open(alloc, io, open_path, null, &err_buf));
    {
        const doc = try Document.open(alloc, io, locked_path, "owner", &err_buf);
        defer doc.deinit();
        // Its restrictions hold for whoever has only the password to open it
        try std.testing.expect(!try doc.isUnrestricted(locked_path, "sesame"));
        try std.testing.expectError(error.RewriteFailed, doc.rewrite(locked_path, open_path, "sesame", .{ .encryption = .remove }));
        try std.testing.expectError(error.RewriteFailed, doc.rewrite(locked_path, open_path, "sesame", .{ .encryption = .{ .protect = .{ .user_password = "x" } } }));
        try std.testing.expect(try doc.isUnrestricted(locked_path, "owner"));
        try doc.rewrite(locked_path, open_path, "owner", .{ .encryption = .remove });
    }
    const doc = try Document.open(alloc, io, open_path, null, &err_buf);
    defer doc.deinit();
    try std.testing.expect(!doc.isEncrypted());
    // With only a password to open it, that password is the owner's too
    try doc.rewrite(open_path, locked_path, null, .{ .encryption = .{ .protect = .{ .user_password = "sesame" } } });
    try std.testing.expect(try doc.isUnrestricted(locked_path, "sesame"));
}

test "compressing to grayscale turns the page's colors gray" {
    const alloc = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    var err_buf: [256]u8 = @splat(0);

    const src_path = "/tmp/trapezist_gray_test_src.pdf";
    const dst_path = "/tmp/trapezist_gray_test_dst.pdf";
    defer std.Io.Dir.deleteFileAbsolute(io, src_path) catch {};
    defer std.Io.Dir.deleteFileAbsolute(io, dst_path) catch {};
    const red = "1 0 0 rg 0 0 612 792 re f";
    try writePdf(io, src_path, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [ 3 0 R ] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Contents 4 0 R >>",
        std.fmt.comptimePrint("<< /Length {d} >> stream\n{s}\nendstream", .{ red.len, red }),
    });

    const Pixel = struct {
        fn middle(doc: *Document) ![3]u8 {
            const px = doc.renderPageForPrint(0, 0.1, 0) orelse return error.RenderFailed;
            defer px.deinit();
            const at: usize = @intCast(@divTrunc(px.height, 2) * px.stride + @divTrunc(px.width, 2) * 4);
            return px.samples[at..][0..3].*;
        }
    };
    const doc = try Document.open(alloc, io, src_path, null, &err_buf);
    defer doc.deinit();
    const before = try Pixel.middle(doc);
    try std.testing.expect(before[0] != before[2]);
    try doc.rewrite(src_path, dst_path, null, .{ .compress = .{ .grayscale = true } });

    const gray = try Document.open(alloc, io, dst_path, null, &err_buf);
    defer gray.deinit();
    const after = try Pixel.middle(gray);
    try std.testing.expectEqual(after[0], after[1]);
    try std.testing.expectEqual(after[1], after[2]);
}

test "exporting writes each page as an image, and the text as text" {
    const alloc = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    var err_buf: [256]u8 = @splat(0);

    const src_path = "/tmp/trapezist_export_test.pdf";
    const text_path = "/tmp/trapezist_export_test.txt";
    const docx_path = "/tmp/trapezist_export_test.docx";
    const png_pattern = "/tmp/trapezist_export_test-%d.png";
    const pngs = [_][]const u8{ "/tmp/trapezist_export_test-1.png", "/tmp/trapezist_export_test-2.png" };
    const hello = "BT /F1 24 Tf 72 700 Td (Hello export) Tj ET";
    try writePdf(io, src_path, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [ 3 0 R 6 0 R ] /Count 2 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Contents 4 0 R /Resources << /Font << /F1 5 0 R >> >> >>",
        std.fmt.comptimePrint("<< /Length {d} >> stream\n{s}\nendstream", .{ hello.len, hello }),
        "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] >>",
    });
    defer for ([_][]const u8{ src_path, text_path, docx_path } ++ pngs) |p| std.Io.Dir.deleteFileAbsolute(io, p) catch {};

    const doc = try Document.open(alloc, io, src_path, null, &err_buf);
    defer doc.deinit();
    for ([_]struct { [:0]const u8, [*:0]const u8, [*:0]const u8 }{
        .{ png_pattern, "png", "resolution=36" },
        .{ text_path, "text", "" },
        .{ docx_path, "docx", "" },
    }) |job| {
        const ex = try doc.exportBegin(job[0], job[1], job[2]);
        for (0..doc.pageCount()) |i| doc.exportPage(ex, i) catch |err| {
            doc.exportAbandon(ex);
            return err;
        };
        try doc.exportEnd(ex);
    }

    for (pngs) |p| {
        const png = try std.Io.Dir.cwd().readFileAlloc(io, p, alloc, .limited(1 << 20));
        defer alloc.free(png);
        try std.testing.expect(std.mem.startsWith(u8, png, "\x89PNG"));
    }
    const text = try std.Io.Dir.cwd().readFileAlloc(io, text_path, alloc, .limited(1 << 20));
    defer alloc.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "Hello export") != null);
    const docx = try std.Io.Dir.cwd().readFileAlloc(io, docx_path, alloc, .limited(1 << 20));
    defer alloc.free(docx);
    try std.testing.expect(std.mem.startsWith(u8, docx, "PK"));
}

test "cropping trims the pages to what is drawn on them, and undoing brings them back" {
    const alloc = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    var err_buf: [256]u8 = @splat(0);

    const path = "/tmp/trapezist_crop_test.pdf";
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};
    const small = "0 g 100 100 100 100 re f";
    const wide = "0 g 50 300 400 50 re f";
    try writePdf(io, path, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [ 3 0 R 5 0 R 7 0 R ] /Count 3 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Contents 4 0 R >>",
        std.fmt.comptimePrint("<< /Length {d} >> stream\n{s}\nendstream", .{ small.len, small }),
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Contents 6 0 R >>",
        std.fmt.comptimePrint("<< /Length {d} >> stream\n{s}\nendstream", .{ wide.len, wide }),
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] >>",
    });
    const doc = try Document.open(alloc, io, path, null, &err_buf);
    defer doc.deinit();
    const near = struct {
        fn f(want: f64, got: f64) !void {
            try std.testing.expectApproxEqAbs(want, got, 3);
        }
    }.f;

    try doc.cropPages(&.{ 0, 1, 2 }, .{ .margin = 10 });
    try near(120, doc.page_sizes[0].width);
    try near(120, doc.page_sizes[0].height);
    try near(420, doc.page_sizes[1].width);
    try near(70, doc.page_sizes[1].height);
    // Blank, so left whole
    try near(612, doc.page_sizes[2].width);

    // Cropping again measures the whole page, not what the crop left
    try doc.cropPages(&.{ 0, 1 }, .{ .margin = 10, .same_size = true });
    try near(420, doc.page_sizes[0].width);
    try near(270, doc.page_sizes[0].height);
    try near(420, doc.page_sizes[1].width);

    try doc.cropPages(&.{0}, .{ .full = true });
    try near(612, doc.page_sizes[0].width);
    try near(792, doc.page_sizes[0].height);

    _ = try doc.undo();
    try near(420, doc.page_sizes[0].width);
    _ = try doc.undo();
    _ = try doc.undo();
    try near(612, doc.page_sizes[1].width);
    try near(792, doc.page_sizes[1].height);
}

test "repairing a broken file writes a whole one" {
    const alloc = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    var err_buf: [256]u8 = @splat(0);

    const src_path = "/tmp/trapezist_repair_test_src.pdf";
    const dst_path = "/tmp/trapezist_repair_test_dst.pdf";
    defer std.Io.Dir.deleteFileAbsolute(io, src_path) catch {};
    defer std.Io.Dir.deleteFileAbsolute(io, dst_path) catch {};
    // No cross-reference table, nor where to find one
    {
        const file = try std.Io.Dir.createFileAbsolute(io, src_path, .{});
        defer file.close(io);
        try file.writeStreamingAll(io,
            \\%PDF-1.4
            \\1 0 obj << /Type /Catalog /Pages 2 0 R >> endobj
            \\2 0 obj << /Type /Pages /Kids [ 3 0 R ] /Count 1 >> endobj
            \\3 0 obj << /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] >> endobj
            \\trailer << /Root 1 0 R >>
            \\%%EOF
            \\
        );
    }

    const doc = try Document.open(alloc, io, src_path, null, &err_buf);
    defer doc.deinit();
    try std.testing.expect(try doc.needsRepair(src_path, null));
    try doc.rewrite(src_path, dst_path, null, .{});
    try std.testing.expect(!try doc.needsRepair(dst_path, null));
    const fixed = try Document.open(alloc, io, dst_path, null, &err_buf);
    defer fixed.deinit();
    try std.testing.expectEqual(@as(usize, 1), fixed.pageCount());
}

test "repairing redraws form fields that have a value but no appearance" {
    const alloc = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    var err_buf: [256]u8 = @splat(0);

    const src_path = "/tmp/trapezist_redraw_test_src.pdf";
    const dst_path = "/tmp/trapezist_redraw_test_dst.pdf";
    defer std.Io.Dir.deleteFileAbsolute(io, src_path) catch {};
    defer std.Io.Dir.deleteFileAbsolute(io, dst_path) catch {};
    try writePdf(io, src_path, &.{
        "<< /Type /Catalog /Pages 2 0 R /AcroForm << /Fields [ 4 0 R ] /DA (/Helv 12 Tf 0 g) >> >>",
        "<< /Type /Pages /Kids [ 3 0 R ] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Annots [ 4 0 R ] >>",
        "<< /Type /Annot /Subtype /Widget /FT /Tx /T (name) /V (Filled) /Rect [72 700 300 720] /P 3 0 R >>",
    });

    const doc = try Document.open(alloc, io, src_path, null, &err_buf);
    defer doc.deinit();
    try doc.rewrite(src_path, dst_path, null, .{ .redraw_fields = true });

    const file = try std.Io.Dir.cwd().readFileAlloc(io, dst_path, alloc, .limited(1 << 20));
    defer alloc.free(file);
    try std.testing.expect(std.mem.indexOf(u8, file, "/AP") != null);
}

test "flattening draws the annotations into the page, where they are no longer annotations" {
    const alloc = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    var err_buf: [256]u8 = @splat(0);

    const src_path = "/tmp/trapezist_flatten_test_src.pdf";
    const dst_path = "/tmp/trapezist_flatten_test_dst.pdf";
    try writeBlankPdf(io, src_path, 1);
    defer std.Io.Dir.deleteFileAbsolute(io, src_path) catch {};
    defer std.Io.Dir.deleteFileAbsolute(io, dst_path) catch {};

    {
        const doc = try Document.open(alloc, io, src_path, null, &err_buf);
        defer doc.deinit();
        _ = try doc.addFreeText(0, .{ .x0 = 72.0, .y0 = 100.0, .x1 = 260.0, .y1 = 130.0 }, "Flattened", "Helv", 12.0, .{ 0, 0, 0 });
        try doc.save(src_path, true);
        try doc.rewrite(src_path, dst_path, null, .{ .bake_annots = true, .bake_widgets = true });
    }

    const flat = try Document.open(alloc, io, dst_path, null, &err_buf);
    defer flat.deinit();
    try std.testing.expectEqual(@as(usize, 0), flat.getPageAnnots(0).len);
    // Its text is now the page's own
    var hits: std.ArrayList(SearchMatch) = .empty;
    defer {
        for (hits.items) |hit| hit.deinit(alloc);
        hits.deinit(alloc);
    }
    try flat.searchPage(alloc, 0, "Flattened", .{}, &hits);
    try std.testing.expect(hits.items.len > 0);
}

test "bookmarks are written as one undo step each, keeping what else an item holds" {
    const alloc = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    const bookmarks = @import("bookmarks.zig");
    var err_buf: [256]u8 = @splat(0);

    const path = "/tmp/trapezist_bookmarks_test.pdf";
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};
    try writePdf(io, path, &.{
        "<< /Type /Catalog /Pages 2 0 R /Outlines 6 0 R >>",
        "<< /Type /Pages /Kids [ 3 0 R 4 0 R 5 0 R ] /Count 3 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] >>",
        "<< /Type /Outlines /First 7 0 R /Last 7 0 R /Count 1 >>",
        // Going by an action, to the page's top
        "<< /Title (Intro) /Parent 6 0 R /A << /S /GoTo /D [ 4 0 R /XYZ null 792 null ] >> /C [1 0 0] >>",
    });
    const doc = try Document.open(alloc, io, path, null, &err_buf);
    defer doc.deinit();

    const start = doc.getOutline();
    try std.testing.expectEqual(1, start.len);
    try std.testing.expectEqualStrings("Intro", start[0].title);
    try std.testing.expectEqual(1, start[0].page.?);
    try std.testing.expectEqual(7, start[0].obj);

    const added = try bookmarks.insert(alloc, start, .{ .title = "End", .page = 2, .y_pt = 100, .depth = 0 });
    defer alloc.free(added);
    try doc.setOutline(added);
    const two = doc.getOutline();
    try std.testing.expectEqual(2, two.len);
    try std.testing.expectEqualStrings("End", two[1].title);
    try std.testing.expectEqual(2, two[1].page.?);
    try std.testing.expectApproxEqAbs(100, two[1].y_pt, 0.5);

    // Renamed and moved, the first still goes where its action does
    const renamed = (try bookmarks.apply(alloc, two, 0, .{ .rename = "Start" })).?;
    defer alloc.free(renamed);
    const moved = (try bookmarks.apply(alloc, renamed, 0, .move_down)).?;
    defer alloc.free(moved);
    try doc.setOutline(moved);
    const after = doc.getOutline();
    try std.testing.expectEqualStrings("End", after[0].title);
    try std.testing.expectEqualStrings("Start", after[1].title);
    try std.testing.expectEqual(1, after[1].page.?);
    try std.testing.expectEqual(7, after[1].obj);

    try doc.setOutline(&.{});
    try std.testing.expectEqual(0, doc.getOutline().len);

    try std.testing.expectEqual(Changed.outline, try doc.undo());
    try std.testing.expectEqual(2, doc.getOutline().len);
    _ = try doc.undo();
    _ = try doc.undo();
    try std.testing.expectEqualStrings("Intro", doc.getOutline()[0].title);
    try std.testing.expectEqual(1, doc.getOutline().len);
}

test "a book is laid out without its own stylesheets when asked" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // Its own style sets the text four times as large
    var html: std.ArrayList(u8) = .empty;
    defer html.deinit(allocator);
    try html.appendSlice(allocator, "<html><head><style>p { font-size: 400%; }</style></head><body>");
    for (0..100) |i| try html.print(allocator, "<p>Paragraph {d} of the book.</p>", .{i});
    try html.appendSlice(allocator, "</body></html>");
    try tmp.dir.writeFile(io, .{ .sub_path = "styled.html", .data = html.items });
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &path_buf);
    const path = try std.fmt.allocPrintSentinel(allocator, "{s}/styled.html", .{path_buf[0..dir_len]}, 0);
    defer allocator.free(path);

    var err_buf: [256]u8 = undefined;
    const styled = try openWithLayout(allocator, io, path, null, .{ .em = 11 }, &err_buf);
    defer styled.deinit();
    const plain = try openWithLayout(allocator, io, path, null, .{ .em = 11, .document_css = false }, &err_buf);
    defer plain.deinit();
    try std.testing.expect(plain.pageCount() * 3 < styled.pageCount());
}

test "a PDF's layers are listed, and hiding one leaves its text out" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = undefined;
    const path = "/tmp/trapezist_layers_test.pdf";
    const content = "/OC /oc1 BDC BT /F1 24 Tf 72 700 Td (Shown) Tj ET EMC /OC /oc2 BDC BT /F1 24 Tf 72 600 Td (Hidden) Tj ET EMC";
    try writePdf(io, path, &.{
        "<< /Type /Catalog /Pages 2 0 R /OCProperties << /OCGs [5 0 R 6 0 R] /D << /Order [(Notes) [5 0 R 6 0 R]] /OFF [6 0 R] >> >> >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Contents 4 0 R /Resources << /Font << /F1 << /Type /Font /Subtype /Type1 /BaseFont /Helvetica >> >> /Properties << /oc1 5 0 R /oc2 6 0 R >> >> >>",
        std.fmt.comptimePrint("<< /Length {d} >> stream\n{s}\nendstream", .{ content.len, content }),
        "<< /Type /OCG /Name (Text) >>",
        "<< /Type /OCG /Name (Answers) >>",
    });
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};

    const doc = try Document.open(alloc, io, path, null, &err_buf);
    defer doc.deinit();
    const before = try doc.layers(alloc);
    defer freeLayers(alloc, before);
    try std.testing.expectEqual(3, before.len);
    try std.testing.expectEqualStrings("Notes", before[0].text);
    try std.testing.expectEqual(Layer.Kind.label, before[0].kind);
    try std.testing.expectEqualStrings("Answers", before[2].text);
    try std.testing.expectEqual(Layer.Kind.checkbox, before[2].kind);
    // Under their heading
    try std.testing.expect(before[1].depth > before[0].depth and before[2].depth == before[1].depth);
    try std.testing.expect(before[1].shown and !before[2].shown);
    try std.testing.expect(doc.textAt(0, 90, 85));
    try std.testing.expect(!doc.textAt(0, 90, 185));

    try doc.toggleLayer(1);
    try doc.toggleLayer(2);
    const after = try doc.layers(alloc);
    defer freeLayers(alloc, after);
    try std.testing.expect(!after[1].shown and after[2].shown);
    try std.testing.expect(!doc.textAt(0, 90, 85));
    try std.testing.expect(doc.textAt(0, 90, 185));
    // Seen otherwise, the PDF itself is as it was
    try std.testing.expect(!doc.hasUnsavedChanges());
}

test "a box selects one column of text, line by line" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = undefined;
    const path = "/tmp/trapezist_block_select_test.pdf";
    const content = "BT /F1 18 Tf 72 700 Td (Left one) Tj 228 0 Td (Right one) Tj -228 -30 Td (Left two) Tj 228 0 Td (Right two) Tj ET";
    try writePdf(io, path, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Contents 4 0 R /Resources << /Font << /F1 << /Type /Font /Subtype /Type1 /BaseFont /Helvetica >> >> >> >>",
        std.fmt.comptimePrint("<< /Length {d} >> stream\n{s}\nendstream", .{ content.len, content }),
    });
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};

    const doc = try Document.open(alloc, io, path, null, &err_buf);
    defer doc.deinit();
    // From the bottom right of the left column to its top left: the corners either way
    const text = (try doc.copySelection(alloc, 0, 200, 130, 60, 75, .block)) orelse return error.NoText;
    defer alloc.free(text);
    try std.testing.expectEqualStrings("Left one\nLeft two", text);
    const rects = try doc.highlightSelection(alloc, 0, 200, 130, 60, 75, .block);
    defer alloc.free(rects);
    try std.testing.expectEqual(2, rects.len);
    for (rects) |r| try std.testing.expect(r.x1 < 300);

    // The same points read in order take the right column's first line too
    const flow = (try doc.copySelection(alloc, 0, 60, 75, 200, 130, .flow)) orelse return error.NoText;
    defer alloc.free(flow);
    try std.testing.expect(std.mem.indexOf(u8, flow, "Right one") != null);
}
