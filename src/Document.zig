//! Thread-safe PDF document handle wrapping libmupdf via mupdf_shim.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const mc = @import("mupdf_c");
const mupdf = @import("mupdf");
const geometry = @import("geometry.zig");
const dark = @import("dark.zig");
const epub = @import("Document/epub.zig");
const Edit = @import("Document/Edit.zig");
const Read = @import("Document/Read.zig");
const Write = @import("Document/Write.zig");
const Document = @This();

const MAX_CACHED_DISPLAY_LISTS: usize = 32;

const StextEntry = struct { page_index: usize, stext: *mc.fz_stext_page, last_used: u64 };

pub const RenderedPixmap = struct {
    samples: [*]u8,
    len: usize,
    width: i32,
    height: i32,
    stride: i32,

    pub fn deinit(self: RenderedPixmap) void {
        std.c.free(self.samples);
    }

    /// How `draw` lays out its pixels
    const Layout = struct {
        /// BGRA, Cairo's byte order on little-endian; else RGBA
        bgr: bool = false,
        /// Premultiplied over transparency; else over white
        transparent: bool = false,
        /// An opaque render then has its luminance inverted and is tinted as dark mode
        /// reads
        dark: bool = false,
    };

    /// `dl` drawn through `ctm` onto the device pixels of `bbox`, 4 bytes each.
    /// Thread-safe with a context of the thread's own.
    fn draw(ctx: *mupdf.Ctx, dl: *mc.fz_display_list, ctm: mupdf.Matrix, bbox: mupdf.IRect, layout: Layout) ?RenderedPixmap {
        const w = bbox.x1 - bbox.x0;
        const h = bbox.y1 - bbox.y0;
        const stride = w * 4;
        const len = @as(usize, @intCast(stride)) * @as(usize, @intCast(h));
        const samples: [*]u8 = @ptrCast(std.c.malloc(len) orelse return null);
        render(mupdf.context(ctx), dl, ctm, bbox, layout, samples) catch {
            std.c.free(samples);
            return null;
        };
        return .{ .samples = samples, .len = len, .width = w, .height = h, .stride = stride };
    }

    fn render(fz: *mc.fz_context, dl: *mc.fz_display_list, ctm: mupdf.Matrix, area: mupdf.IRect, layout: Layout, samples: [*]u8) mupdf.Error!void {
        const cs = if (layout.bgr) mc.fz_device_bgr(fz) else mc.fz_device_rgb(fz);
        const pix = try mupdf.call(fz, .fz_new_pixmap_with_bbox_and_data, .{ cs, area, null, @as(c_int, 1), samples });
        defer mc.fz_drop_pixmap(fz, pix);
        if (layout.transparent) {
            try mupdf.call(fz, .fz_clear_pixmap, .{pix});
        } else {
            try mupdf.call(fz, .fz_clear_pixmap_with_value, .{ pix, @as(c_int, 255) });
        }
        {
            const dev = try mupdf.call(fz, .fz_new_draw_device, .{ mc.fz_identity, pix });
            defer mc.fz_drop_device(fz, dev);
            try mupdf.call(fz, .fz_run_display_list, .{ dl, dev, ctm, mc.fz_rect_from_irect(area), null });
            try mupdf.call(fz, .fz_close_device, .{dev});
        }
        if (layout.dark) {
            try mupdf.call(fz, .fz_invert_pixmap_luminance, .{pix});
            try mupdf.call(fz, .fz_tint_pixmap, .{ pix, @as(c_int, dark.tint.black), @as(c_int, dark.tint.white) });
        }
    }
};

/// The transform drawing a page at `scale`, turned `rotation_deg` clockwise
fn pageTransform(scale: f32, rotation_deg: i32) mupdf.Matrix {
    return mupdf.preRotate(mupdf.scale(scale, scale), @floatFromInt(rotation_deg));
}

/// Pages are drawn at most this many pixels across, which a texture can hold
const MAX_PAGE_PIXELS = 16384;

/// Where page display list `dl` lands drawn at `scale`, turned `rotation_deg`: through
/// `ctm`, onto the device pixels `bbox`, or with `clip` those of one tile of it
fn placePage(ctx: *mupdf.Ctx, dl: *mc.fz_display_list, scale: f32, rotation_deg: i32, clip: ?Clip) ?struct { ctm: mupdf.Matrix, bbox: mupdf.IRect } {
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

/// Frees `RenderedPixmap.samples` once handed over, as to a GdkTexture
pub fn freeSamples(samples: ?*anyopaque) callconv(.c) void {
    std.c.free(samples);
}

/// The standard fonts MuPDF draws FreeText annotations in, in the toolbar's order; it
/// draws any other font name in Helvetica
pub const FreeTextFont = enum(u8) {
    sans,
    serif,
    mono,

    /// The name MuPDF knows it by
    pub fn pdfName(self: FreeTextFont) [:0]const u8 {
        return switch (self) {
            .sans => "Helv",
            .serif => "TiRo",
            .mono => "Cour",
        };
    }

    /// The font MuPDF draws `name` in
    pub fn of(name: []const u8) FreeTextFont {
        for ([_]FreeTextFont{ .serif, .mono }) |f| if (std.mem.eql(u8, name, f.pdfName())) return f;
        return .sans;
    }
};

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

// The shim's geometry is MuPDF's, which these share
comptime {
    for ([_][2]type{ .{ SelectionRect, mc.fz_rect }, .{ geometry.PointPt, mc.fz_point } }) |pair| {
        const Z, const C = pair;
        if (@sizeOf(Z) != @sizeOf(C)) @compileError(@typeName(Z) ++ " layout mismatch");
        for (@typeInfo(C).@"struct".field_names) |name| {
            if (@offsetOf(Z, name) != @offsetOf(C, name)) @compileError(@typeName(Z) ++ " layout mismatch");
        }
    }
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

    pub fn fromFacts(fz: *mc.fz_context, ff: Read.FontFacts) FontInfo {
        const subtype = ff.subtype;
        const file3 = ff.font_file == 3;
        const otf = ff.open_type;
        var fi: FontInfo = .{};
        fi.embedded = @intFromBool(std.mem.eql(u8, subtype, "Type3") or ff.font_file != 0);
        const kind = if (std.mem.eql(u8, subtype, "Type0"))
            if (otf) "OpenType (CID)" else if (std.mem.eql(u8, ff.cid_subtype, "CIDFontType2")) "TrueType (CID)" else if (file3) "Type 1C (CID)" else "Type 1 (CID)"
        else if (std.mem.eql(u8, subtype, "Type3"))
            "Type 3"
        else if (std.mem.eql(u8, subtype, "TrueType"))
            if (otf) "OpenType" else "TrueType"
        else if (otf) "OpenType" else if (file3) "Type 1C" else "Type 1";
        copyZ(&fi.type, kind);

        var name: []const u8 = ff.name;
        const prefixed = name.len > 6 and name[6] == '+' and for (name[0..6]) |ch| {
            if (ch < 'A' or ch > 'Z') break false;
        } else true;
        if (prefixed) {
            fi.subset = 1;
            name = name[7..];
        }
        copyZ(&fi.name, if (name.len > 0) name else "Unnamed");
        fi.standard = @intFromBool(fi.embedded == 0 and mupdf.isBase14Font(fz, ff.name[if (prefixed) 7 else 0..].ptr));

        const encoding: []const u8 = if (ff.encoding) |e|
            if (e.len == 0) "Custom" else if (ff.cmap) e else trimEncoding(e)
        else
            "Built-in";
        copyZ(&fi.encoding, encoding);
        return fi;
    }

    /// The name of an encoding, without the "Encoding" of "WinAnsiEncoding"
    fn trimEncoding(name: []const u8) []const u8 {
        return if (name.len > 8 and std.mem.endsWith(u8, name, "Encoding")) name[0 .. name.len - 8] else name;
    }
};

/// Copy `s` into `buf`, as much as fits before a NUL
fn copyZ(buf: []u8, s: []const u8) void {
    const n = @min(s.len, buf.len - 1);
    @memcpy(buf[0..n], s[0..n]);
    buf[n] = 0;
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
            if (!self.regex and std.mem.findScalar(u8, "\\^$.|?*+()[]{}", ch) != null) {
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
pub const Clip = struct { x: i32, y: i32, w: i32, h: i32 };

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
root_ctx: *mupdf.Ctx,
doc: Doc,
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
/// The page of the annotation left out of rendering, kept loaded so MuPDF's later loads of
/// it return it, with the annotation's flag; and the annotation. Under the document's lock.
hidden: ?struct { page: *mc.pdf_page, obj_num: i32 } = null,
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
/// The title epub.title reads, in place of MuPDF's
epub_title: ?[]u8 = null,
/// Why the last edit, undo, save or change to the pages failed, as MuPDF told. Written
/// on the main thread only: the render workers' calls record no errors.
last_error: [256]u8 = @splat(0),
/// Told of every change made through this handle, once it is made
on_change: ?ChangeListener = null,
/// Counts the changes to what pages show or where they are, so work begun before one can
/// tell it is out of date
content_changes: u64 = 0,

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

    /// Tables for `count_i` pages, sized from the document. Unless `strict`, sizes that
    /// can't be read are `fallback_page_size` rather than an error.
    fn load(allocator: Allocator, r: Read, count_i: c_int, strict: bool) error{ OutOfMemory, PageSizeFailed }!PageTables {
        const count: usize = if (count_i > 0) @intCast(count_i) else 0;
        const sizes = try allocator.alloc(geometry.PageSizePt, count);
        errdefer allocator.free(sizes);
        @memset(sizes, fallback_page_size);
        if (count > 0) {
            if (std.meta.isError(r.pageSizes(sizes))) {
                if (strict) return error.PageSizeFailed;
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

/// The open document, and the lock the calls on it are made under. It is recursive, as the
/// calls of an undo step take it again.
const Doc = struct {
    fz: *mc.fz_document,
    mutex: mupdf.Mutex = .{},
    /// The thread holding the lock, 0 for none, and how many times it took it
    owner: std.atomic.Value(std.Thread.Id) = .init(0),
    depth: u32 = 0,

    fn lock(d: *Doc) void {
        const me = std.Thread.getCurrentId();
        // Only this thread can have set the owner to itself
        if (d.owner.load(.monotonic) != me) {
            d.mutex.lock();
            d.owner.store(me, .monotonic);
        }
        d.depth += 1;
    }

    fn unlock(d: *Doc) void {
        d.depth -= 1;
        if (d.depth > 0) return;
        d.owner.store(0, .monotonic);
        d.mutex.unlock();
    }

    /// The document's PDF, or null if it is not one
    fn pdf(d: *const Doc, fz: *mc.fz_context) ?*mc.pdf_document {
        return mc.pdf_specifics(fz, d.fz);
    }
};

const OpenedFile = struct {
    doc: *mc.fz_document,
    page_count: c_int,
    is_pdf: bool,
    is_reflowable: bool,
};

/// Open the document at `path` in `fz`, whose context is its alone. Reflowable documents
/// are laid out on A5 pages as `book` says. `needs_password` is set when it fails for want
/// of the right password.
fn openFile(fz: *mc.fz_context, path: [*:0]const u8, password: ?[*:0]const u8, book: BookLayout, needs_password: *bool) mupdf.Error!OpenedFile {
    // Read when the document is laid out
    mc.fz_set_use_document_css(fz, @intFromBool(book.document_css));
    if (book.css) |css| try mupdf.call(fz, .fz_set_user_css, .{css});
    const doc = try mupdf.call(fz, .fz_open_document, .{path}) orelse return mupdf.fail(fz, "Couldn't open the document");
    errdefer mc.fz_drop_document(fz, doc);
    if (try mupdf.call(fz, .fz_needs_password, .{doc}) != 0) {
        const ok = if (password) |p| try mupdf.call(fz, .fz_authenticate_password, .{ doc, p }) != 0 else false;
        if (!ok) {
            needs_password.* = true;
            return mupdf.fail(fz, if (password != null) "Incorrect password" else "Document is password-protected");
        }
    }
    const reflowable = try mupdf.call(fz, .fz_is_document_reflowable, .{doc}) != 0;
    if (book.em > 0 and reflowable)
        try mupdf.call(fz, .fz_layout_document, .{ doc, @as(f32, mc.FZ_DEFAULT_LAYOUT_W), @as(f32, mc.FZ_DEFAULT_LAYOUT_H), book.em });
    return .{
        .doc = doc,
        .page_count = try mupdf.call(fz, .fz_count_pages, .{doc}),
        .is_pdf = mc.pdf_specifics(fz, doc) != null,
        .is_reflowable = reflowable,
    };
}

/// Open `path_z`, laying it out as `book` says when it is reflowable
pub fn openWithLayout(
    allocator: Allocator,
    io: Io,
    path_z: [:0]const u8,
    password_z: ?[:0]const u8,
    book: BookLayout,
    err_buf: []u8,
) OpenError!*Document {
    const root_ctx = mupdf.Ctx.init(256 * 1024 * 1024) orelse return error.ContextInitFailed;
    errdefer root_ctx.deinit();

    var needs_password = false;
    const info = openFile(root_ctx.fz, path_z.ptr, if (password_z) |pw| pw.ptr else null, book, &needs_password) catch {
        if (err_buf.len > 0) copyZ(err_buf, mupdf.caughtMessage(root_ctx));
        return if (needs_password) error.NeedsPassword else error.OpenFailed;
    };
    errdefer mc.fz_drop_document(root_ctx.fz, info.doc);

    const tables = PageTables.load(allocator, readerOf(root_ctx, info.doc), info.page_count, true) catch |err| {
        if (err == error.PageSizeFailed and err_buf.len > 0) copyZ(err_buf, mupdf.caughtMessage(root_ctx));
        return err;
    };
    errdefer tables.free(allocator);

    const self = try allocator.create(Document);
    self.* = .{
        .allocator = allocator,
        .io = io,
        .root_ctx = root_ctx,
        .doc = .{ .fz = info.doc },
        .page_sizes = tables.sizes,
        .page_links = tables.links,
        .page_annots = tables.annots,
        .is_pdf = info.is_pdf,
        .is_reflowable = info.is_reflowable,
    };
    var format_buf: [16]u8 = undefined;
    const format = self.metadata("format", &format_buf) orelse "";
    if (std.mem.startsWith(u8, format, "EPUB")) self.epub_title = epub.title(allocator, io, path_z);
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

/// `err`, for a shim call that failed, keeping MuPDF's message for `lastError`
fn fail(self: *Document, err: anytype) @TypeOf(err) {
    copyZ(&self.last_error, mupdf.caughtMessage(self.root_ctx));
    return err;
}

/// Make a change of the PDF, `f` given an Edit and `args`, as one undo step named `name`,
/// or with `merge` as part of the last one: undone if it fails, failing with `err`
fn editStep(self: *Document, name: [*:0]const u8, merge: bool, err: anytype, comptime f: anytype, args: anytype) @TypeOf(err)!EditResult(f) {
    self.doc.lock();
    defer self.doc.unlock();
    const fz = mupdf.context(self.root_ctx);
    const pdf = self.needPdf() catch return self.fail(err);
    beginStep(fz, pdf, name, merge) catch return self.fail(err);
    const result = @call(.auto, f, .{self.editor()} ++ args) catch |e| {
        // The failed call's message, before undoing the step may replace it
        copyZ(&self.last_error, if (e == error.OutOfMemory) "Out of memory" else mupdf.caughtMessage(self.root_ctx));
        mupdf.call(fz, .pdf_abandon_operation, .{pdf}) catch {};
        return err;
    };
    mupdf.call(fz, .pdf_end_operation, .{pdf}) catch return self.fail(err);
    return result;
}

/// Begin an undo step named `name`, or with `merge` go on with the last one
fn beginStep(fz: *mc.fz_context, pdf: *mc.pdf_document, name: [*:0]const u8, merge: bool) mupdf.Error!void {
    try mupdf.call(fz, .pdf_enable_journal, .{pdf});
    if (merge and mc.pdf_can_undo(fz, pdf) != 0) {
        try mupdf.call(fz, .pdf_begin_implicit_operation, .{pdf});
    } else {
        try mupdf.call(fz, .pdf_begin_operation, .{ pdf, name });
    }
}

/// The document's PDF, failing for any other document
fn needPdf(self: *Document) mupdf.Error!*mc.pdf_document {
    return self.doc.pdf(self.root_ctx.fz) orelse mupdf.fail(mupdf.context(self.root_ctx), "Not a PDF");
}

/// `f(fz, pdf, args...)` on the document's PDF under its lock; a failure, with why kept for
/// `lastError`, fails with `err`
fn withPdf(self: *Document, err: anytype, comptime f: anytype, args: anytype) @TypeOf(err)!void {
    self.doc.lock();
    defer self.doc.unlock();
    const pdf = self.needPdf() catch return self.fail(err);
    @call(.auto, f, .{ mupdf.context(self.root_ctx), pdf } ++ args) catch return self.fail(err);
}

/// Change the pages, as `editStep`, showing the annotation edited in place again first, as
/// its page may go
fn pagesStep(self: *Document, name: [*:0]const u8, err: anytype, comptime f: anytype, args: anytype) @TypeOf(err)!EditResult(f) {
    self.hideAnnot(null);
    return self.editStep(name, false, err, f, args);
}

fn EditResult(comptime f: anytype) type {
    return @typeInfo(@typeInfo(@TypeOf(f)).@"fn".return_type.?).error_union.payload;
}

/// Reads of the document with `ctx`; the caller holds the document's lock
fn reader(self: *Document, ctx: *mupdf.Ctx) Read {
    return readerOf(ctx, self.doc.fz);
}

fn readerOf(ctx: *mupdf.Ctx, doc: *mc.fz_document) Read {
    return .{ .fz = ctx.fz, .doc = doc, .pdf = mc.pdf_specifics(ctx.fz, doc) };
}

/// `f(reader, args...)`, reading with `ctx` under the document's lock
fn read(self: *Document, ctx: *mupdf.Ctx, comptime f: anytype, args: anytype) @typeInfo(@TypeOf(f)).@"fn".return_type.? {
    self.doc.lock();
    defer self.doc.unlock();
    return @call(.auto, f, .{self.reader(ctx)} ++ args);
}

/// Edits of the PDF, which must be one; the caller holds the document's lock
fn editor(self: *Document) Edit {
    return .{
        .fz = mupdf.context(self.root_ctx),
        .pdf = self.doc.pdf(self.root_ctx.fz).?,
        .allocator = self.allocator,
        .now = Io.Clock.real.now(self.io).toSeconds(),
        .author = std.mem.sliceTo(&annot_author, 0),
    };
}

/// Who annotations made are by, in any document; empty for no one. Main thread only.
var annot_author: [255:0]u8 = @splat(0);

/// What a change touched, as told to `on_change`
pub const Change = union(enum) {
    /// The content (drawing, annotations) of these pages
    pages: []const usize,
    /// The content of any page
    all_pages,
    /// Only how these pages are drawn, not the PDF: an annotation left out while edited
    /// in place, or shown again
    drawing: []const usize,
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
    switch (change) {
        .pages, .all_pages, .layout => self.content_changes +%= 1,
        .drawing, .metadata, .outline => {},
    }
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
    self.unhideAnnot();
    mc.fz_drop_document(self.root_ctx.fz, self.doc.fz);
    self.root_ctx.deinit();
    self.allocator.destroy(self);
}

/// The document's own title from its metadata, trimmed, or null if it has none
pub fn title(self: *Document, buf: []u8) ?[]const u8 {
    return self.metadata("info:Title", buf);
}

/// Set metadata `key` ("info:Author"…) to `value`, a change to save like any other
pub fn setMetadata(self: *Document, key: [*:0]const u8, value: [:0]const u8) !void {
    {
        self.doc.lock();
        defer self.doc.unlock();
        mupdf.call(mupdf.context(self.root_ctx), .fz_set_metadata, .{ self.doc.fz, key, value.ptr }) catch return error.MetadataFailed;
    }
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
        break :text (self.read(self.root_ctx, Read.metadata, .{ key, buf }) catch null) orelse return null;
    };
    const t = std.mem.trim(u8, text, " \t\r\n");
    return if (t.len > 0) t else null;
}

fn loadPageLabels(self: *Document) void {
    if (self.page_labels_loaded) return;
    self.page_labels_loaded = true;
    const labels = (self.read(self.root_ctx, Read.pageLabels, .{self.allocator}) catch null) orelse return;
    if (labels.len == self.pageCount()) {
        self.page_labels = labels;
    } else freePageLabels(self.allocator, labels);
}

pub fn freePageLabels(allocator: Allocator, labels: []const ?[:0]u8) void {
    for (labels) |l| if (l) |s| allocator.free(s);
    allocator.free(labels);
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

fn freeOutline(allocator: Allocator, items: []const OutlineItem) void {
    for (items) |it| allocator.free(it.title);
    allocator.free(items);
}

/// Load and cache the document's Table of Contents (main thread).
pub fn getOutline(self: *Document) []const OutlineItem {
    if (self.outline) |cached| return cached;
    self.doc.lock();
    defer self.doc.unlock();
    self.outline = self.readOutline() catch &.{};
    return self.outline.?;
}

/// Outlines nested deeper are cut there, and longer ones (a PDF's may loop) cut short
pub const max_outline_depth = 64;
const max_outline_items = 100_000;

/// The outline as MuPDF's iterator walks it, depth first, with a PDF's own objects
/// followed alongside, so each item is known by its object to edit it
fn readOutline(self: *Document) (mupdf.Error || Allocator.Error)![]OutlineItem {
    const fz = mupdf.context(self.root_ctx);
    const doc = self.doc.fz;
    var items: std.ArrayList(OutlineItem) = .empty;
    defer {
        for (items.items) |it| self.allocator.free(it.title);
        items.deinit(self.allocator);
    }
    const it = try mupdf.call(fz, .fz_new_outline_iterator, .{doc}) orelse return &.{};
    defer mc.fz_drop_outline_iterator(fz, it);
    var objs: [max_outline_depth]?*mc.pdf_obj = @splat(null);
    if (self.doc.pdf(self.root_ctx.fz)) |pdf| {
        const root = try mupdf.call(fz, .pdf_dict_get, .{ try mupdf.call(fz, .pdf_trailer, .{pdf}), mupdf.pdfName("Root") });
        const outlines = try mupdf.call(fz, .pdf_dict_get, .{ root, mupdf.pdfName("Outlines") });
        objs[0] = try mupdf.call(fz, .pdf_dict_get, .{ outlines, mupdf.pdfName("First") });
    }
    var depth: usize = 0;
    walk: while (items.items.len < max_outline_items) {
        const item: *mc.fz_outline_item = try mupdf.call(fz, .fz_outline_iterator_item, .{it}) orelse break;
        var page: ?usize = null;
        var y: f32 = 0;
        if (item.uri != null and mc.fz_is_external_link(fz, item.uri) == 0) {
            var x: f32 = undefined;
            const loc = mupdf.call(fz, .fz_resolve_link, .{ doc, item.uri, &x, &y }) catch mc.fz_location{ .chapter = -1, .page = -1 };
            page = std.math.cast(usize, mupdf.call(fz, .fz_page_number_from_location, .{ doc, loc }) catch -1);
        }
        try items.ensureUnusedCapacity(self.allocator, 1);
        items.appendAssumeCapacity(.{
            .title = try self.allocator.dupeSentinel(u8, if (item.title != null) std.mem.span(item.title) else "", 0),
            .page = page,
            .y_pt = if (page != null and y > 0) y else 0,
            .depth = @intCast(depth),
            .obj = if (objs[depth]) |obj| mc.pdf_to_num(fz, obj) else 0,
            .open = item.is_open != 0,
        });

        if (depth + 1 < max_outline_depth) switch (try mupdf.call(fz, .fz_outline_iterator_down, .{it})) {
            mc.FZ_OUTLINE_ITERATOR_AT_ITEM => {
                depth += 1;
                objs[depth] = try mupdf.call(fz, .pdf_dict_get, .{ objs[depth - 1], mupdf.pdfName("First") });
                continue;
            },
            // Below a childless item: back to it
            mc.FZ_OUTLINE_ITERATOR_AT_EMPTY => _ = try mupdf.call(fz, .fz_outline_iterator_up, .{it}),
            else => {},
        };
        // On to the next item, or its parent's, or theirs
        while (true) {
            const at = try mupdf.call(fz, .fz_outline_iterator_next, .{it});
            objs[depth] = try mupdf.call(fz, .pdf_dict_get, .{ objs[depth], mupdf.pdfName("Next") });
            if (at == mc.FZ_OUTLINE_ITERATOR_AT_ITEM) continue :walk;
            if (depth == 0) break :walk;
            _ = try mupdf.call(fz, .fz_outline_iterator_up, .{it});
            depth -= 1;
        }
    }
    return items.toOwnedSlice(self.allocator);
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

/// The PDF's layer list, none for other documents; free it with `freeLayers`
pub fn layers(self: *Document, allocator: Allocator) ![]Layer {
    return self.read(self.root_ctx, Read.layers, .{allocator}) catch |e| switch (e) {
        error.OutOfMemory => e,
        error.MuPdf => error.LayersFailed,
    };
}

pub fn freeLayers(allocator: Allocator, items: []const Layer) void {
    for (items) |it| allocator.free(it.text);
    allocator.free(items);
}

/// Show layer entry `index` or hide it, as a click on its check box does; only the
/// drawing of the pages changes, which are to be rendered again
pub fn toggleLayer(self: *Document, index: usize) !void {
    {
        self.doc.lock();
        defer self.doc.unlock();
        const pdf = self.needPdf() catch return error.LayerFailed;
        mupdf.call(mupdf.context(self.root_ctx), .pdf_toggle_layer_config_ui, .{ pdf, @as(c_int, @intCast(index)) }) catch return error.LayerFailed;
    }
    self.invalidateAllPages();
    self.notify(.all_pages);
}

pub fn freeLinks(allocator: Allocator, links: []const PageLink) void {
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
    // A failure is kept too, so a draw doesn't ask again and again
    const links: []PageLink = self.read(self.root_ctx, Read.pageLinks, .{ self.allocator, page_index }) catch &.{};
    self.page_links[page_index] = links;
    return links;
}

/// Whether `needle_z` can be searched for with `options` (a regexp may not compile)
pub fn searchNeedleValid(self: *Document, needle_z: [:0]const u8, options: SearchOptions) bool {
    const fz = mupdf.context(self.root_ctx);
    const search = mupdf.call(fz, .fz_new_search, .{ needle_z.ptr, @as(mc.fz_search_options, @intCast(options.flags())) }) catch return false;
    mc.fz_drop_search(fz, search);
    return true;
}

/// The match `m`, on page `page_index`: a rectangle per line it runs over
fn searchMatch(allocator: Allocator, page_index: usize, m: *const mc.fz_search_match) Allocator.Error!SearchMatch {
    const quads = m.quads[0..@intCast(m.num_quads)];
    const more = try allocator.alloc(SelectionRect, quads.len - 1);
    errdefer allocator.free(more);
    for (quads[1..], more) |q, *r| r.* = as(SelectionRect, mc.fz_rect_from_quad(q.quad));
    // The context is optional: a match keeps its place without one
    const context: ?mupdf.MatchContext = mupdf.matchContext(allocator, m.begin.line, m.begin.ch, m.end.line, m.end.ch) catch null;
    return .{
        .page_index = page_index,
        .rect = as(SelectionRect, mc.fz_rect_from_quad(quads[0].quad)),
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
    const fz = mupdf.context(self.root_ctx);
    const search = mupdf.call(fz, .fz_new_search, .{ needle_z.ptr, @as(mc.fz_search_options, @intCast(options.flags())) }) catch return error.SearchFailed;
    defer mc.fz_drop_search(fz, search);
    // The search drops the reference it is fed
    mupdf.call(fz, .fz_feed_search, .{ search, mc.fz_keep_stext_page(fz, stext), @as(c_int, 0) }) catch return error.SearchFailed;
    while (true) {
        const res = mupdf.call(fz, .fz_search_forwards, .{search}) catch return error.SearchFailed;
        if (res.reason == mc.FZ_SEARCH_MORE_INPUT) {
            mupdf.call(fz, .fz_feed_search, .{ search, null, res.u.seq_needed }) catch return error.SearchFailed;
            continue;
        }
        if (res.reason != mc.FZ_SEARCH_MATCH) break;
        const m: *const mc.fz_search_match = res.u.match orelse continue;
        if (m.num_quads <= 0) continue;
        try out.ensureUnusedCapacity(allocator, 1);
        out.appendAssumeCapacity(try searchMatch(allocator, page_index, m));
    }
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
    const png = (mupdf.call(mupdf.context(self.root_ctx), .fz_new_buffer_from_image_as_png, .{ image, mc.fz_default_color_params }) catch null) orelse return error.NoImage;
    return .{ .bytes = try mupdf.takeBuffer(self.root_ctx, allocator, png), .format = .png };
}

/// The fonts the document uses (empty if not a PDF), each once however many objects
/// share it, as subsets of one font often do. The caller frees the slice with `allocator`.
pub fn fonts(self: *Document, allocator: Allocator) ![]FontInfo {
    var found: std.ArrayList(FontInfo) = .fromOwnedSlice(self.read(self.root_ctx, Read.fonts, .{allocator}) catch |e| switch (e) {
        error.OutOfMemory => return e,
        error.MuPdf => return error.FontsFailed,
    });
    const list = &found;
    errdefer list.deinit(allocator);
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
    const pdf = self.doc.pdf(self.root_ctx.fz) orelse return false;
    return mc.pdf_doc_was_linearized(mupdf.context(self.root_ctx), pdf) != 0;
}

/// Whether the PDF holds JavaScript, which this viewer never runs
pub fn hasJavaScript(self: *Document) bool {
    return self.read(self.root_ctx, Read.hasJavaScript, .{}) catch false;
}

/// Whether (x_pt, y_pt) on `page_index` lies on a line of text, which a drag would select
pub fn textAt(self: *Document, page_index: usize, x_pt: f32, y_pt: f32) bool {
    const stext = self.stextFor(page_index) orelse return false;
    return mupdf.lineAt(stext, .{ .x = x_pt, .y = y_pt }) != null;
}

/// What lies at (x_pt, y_pt) on `page_index`, if its text is read already, so the answer
/// waits on no render: null if not
pub fn cachedContentAt(self: *Document, page_index: usize, x_pt: f32, y_pt: f32) ?enum { text, image, none } {
    const stext = self.cachedStext(page_index) orelse return null;
    const p: mupdf.Point = .{ .x = x_pt, .y = y_pt };
    return if (mupdf.lineAt(stext, p) != null) .text else if (mupdf.imageAt(stext, p) != null) .image else .none;
}

/// Read the text of `page_index` for `cachedContentAt`, if its display list is built, so
/// none is built here; whether it is read
pub fn readTextIfDrawn(self: *Document, page_index: usize) bool {
    if (self.cachedStext(page_index) != null) return true;
    self.dl_mutex.lockUncancelable(self.io);
    const drawn = self.findCachedDisplayList(page_index) != null;
    self.dl_mutex.unlock(self.io);
    return drawn and self.stextFor(page_index) != null;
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
        .block => try mupdf.highlightArea(allocator, stext, as(mupdf.Rect, SelectionRect.spanning(.{ .x = ax, .y = ay }, .{ .x = bx, .y = by }))),
    };
    return @ptrCast(rects);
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
    const fz = mupdf.context(self.root_ctx);
    const text = switch (shape) {
        .flow => mupdf.call(fz, .fz_copy_selection, .{ stext, mupdf.Point{ .x = ax, .y = ay }, mupdf.Point{ .x = bx, .y = by }, @as(c_int, 0) }),
        .block => mupdf.call(fz, .fz_copy_rectangle, .{ stext, as(mupdf.Rect, SelectionRect.spanning(.{ .x = ax, .y = ay }, .{ .x = bx, .y = by })), @as(c_int, 0) }),
    } catch return error.OutOfMemory;
    return mupdf.takeString(self.root_ctx, allocator, text);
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
                len = std.mem.findScalarLast(u8, words[0..len], ' ') orelse break;
                if (std.mem.findScalar(u8, words[0..len], ' ') == null) break;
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
    family: FreeTextFont,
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
    self.doc.lock();
    defer self.doc.unlock();
    const pdf = self.doc.pdf(self.root_ctx.fz) orelse return false;
    return mc.pdf_has_unsaved_changes(mupdf.context(self.root_ctx), pdf) != 0;
}

pub fn canSaveIncrementally(self: *Document) bool {
    self.doc.lock();
    defer self.doc.unlock();
    const pdf = self.doc.pdf(self.root_ctx.fz) orelse return false;
    return (mupdf.call(mupdf.context(self.root_ctx), .pdf_can_be_saved_incrementally, .{pdf}) catch 0) != 0;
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
        break :blk kept orelse return self.read(self.root_ctx, Read.pageText, .{page_index}) catch null;
    };
    defer if (dl) |d| mupdf.dropDisplayList(self.root_ctx, d);
    const opts: mc.fz_stext_options = .{ .flags = mc.FZ_STEXT_PRESERVE_IMAGES };
    return mupdf.call(mupdf.context(self.root_ctx), .fz_new_stext_page_from_display_list, .{ dl orelse return null, &opts }) catch null;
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
    self.hideAnnot(annot);
    var pages: [2]usize = undefined;
    var n: usize = 0;
    for ([_]?AnnotRef{ old, annot }) |ref| if (ref) |r| {
        self.dropDrawing(r.page_index);
        pages[n] = r.page_index;
        n += 1;
    };
    if (n > 0) self.notify(.{ .drawing = pages[0..n] });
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
    self.doc.lock();
    defer self.doc.unlock();
    const pdf = self.doc.pdf(self.root_ctx.fz) orelse return st;
    st.current = mc.pdf_undoredo_state(mupdf.context(self.root_ctx), pdf, &st.steps);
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
    self.withPdf(error.UndoFailed, undoStep, .{false}) catch |e| {
        if (map) |m| self.allocator.free(m);
        return e;
    };
    self.undo_pos = self.undoState().current;
    try self.invalidate(step.changed, map, step.turned);
    self.notifyStep(step.changed);
    return step.changed;
}

/// Redo the next step; returns what it changed, as `undo`
pub fn redo(self: *Document) !Changed {
    const step = self.stepAt(self.undoState().current);
    const map: ?[]?usize = if (step.page_map) |m| self.allocator.dupe(?usize, m) catch null else null;
    self.withPdf(error.RedoFailed, undoStep, .{true}) catch |e| {
        if (map) |m| self.allocator.free(m);
        return e;
    };
    self.undo_pos = self.undoState().current;
    try self.invalidate(step.changed, map, step.turned);
    self.notifyStep(step.changed);
    return step.changed;
}

/// Undo the last step, or with `redo` redo the next
fn undoStep(fz: *mc.fz_context, pdf: *mc.pdf_document, redo_it: bool) mupdf.Error!void {
    if (redo_it) {
        if (mc.pdf_can_redo(fz, pdf) == 0) return mupdf.fail(fz, "Nothing to redo");
        try mupdf.call(fz, .pdf_redo, .{pdf});
    } else {
        if (mc.pdf_can_undo(fz, pdf) == 0) return mupdf.fail(fz, "Nothing to undo");
        try mupdf.call(fz, .pdf_undo, .{pdf});
    }
}

/// The pages counted again, after a change to them or an undo or redo
fn recountPages(self: *Document) mupdf.Error!usize {
    self.doc.lock();
    defer self.doc.unlock();
    return @intCast(try mupdf.call(mupdf.context(self.root_ctx), .fz_count_pages, .{self.doc.fz}));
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
    // Its page was drawn without it, and it is shown again
    if (self.hidden_annot) |h| self.dropDrawing(h.page_index);
    self.hidden_annot = null;

    const count: c_int = @intCast(self.recountPages() catch self.pageCount());
    const tables = blk: {
        self.doc.lock();
        defer self.doc.unlock();
        break :blk PageTables.load(self.allocator, self.reader(self.root_ctx), count, false);
    } catch |err| switch (err) {
        error.OutOfMemory => {
            self.invalidateAllPages();
            return error.OutOfMemory;
        },
        error.PageSizeFailed => unreachable,
    };
    self.remapCaches(tables.annots);
    // Links are dropped, as those within the document go by page number
    for (self.page_links) |maybe_links| if (maybe_links) |links| freeLinks(self.allocator, links);
    (PageTables{ .sizes = self.page_sizes, .links = self.page_links, .annots = self.page_annots }).free(self.allocator);
    self.page_sizes = tables.sizes;
    self.page_links = tables.links;
    self.page_annots = tables.annots;

    self.dropLabelsAndOutline();
}

/// Keep what is cached of each page (its display list, text and annotations, these into
/// `annots`, the new pages' table) with it where it went, as `render_map` says, and drop
/// the rest
fn remapCaches(self: *Document, annots: []?[]PageAnnot) void {
    const map = self.render_map orelse return self.invalidateAllPages();
    const to = struct {
        fn page(m: []const ?usize, from: usize, count: usize) ?usize {
            const p = (if (from < m.len) m[from] else null) orelse return null;
            return if (p < count) p else null;
        }
    }.page;

    for (self.page_annots, 0..) |cached, from| if (cached) |list| {
        if (to(map, from, annots.len)) |p| annots[p] = list else freePageAnnots(self.allocator, list);
    };
    @memset(self.page_annots, null);

    for (&self.stext_cache) |*e| if (e.*) |*entry| {
        if (to(map, entry.page_index, annots.len)) |p| entry.page_index = p else {
            mupdf.dropStext(self.root_ctx, entry.stext);
            e.* = null;
        }
    };

    self.dl_mutex.lockUncancelable(self.io);
    defer self.dl_mutex.unlock(self.io);
    // Builds begun for the old pages are not cached
    self.dl_epoch += 1;
    var i: usize = 0;
    while (i < self.dl_cache.items.len) {
        const entry = &self.dl_cache.items[i];
        if (to(map, entry.page_index, annots.len)) |p| {
            entry.page_index = p;
            i += 1;
        } else {
            mupdf.dropDisplayList(self.root_ctx, self.dl_cache.swapRemove(i).dl);
        }
    }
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
    try self.pagesStep("Edit Bookmarks", error.OutlineFailed, Edit.setOutline, .{items});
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
    try self.pagesStep("Rearrange Pages", error.PagesFailed, Edit.rearrangePages, .{idx});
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
    try self.pagesStep("Rotate Pages", error.PagesFailed, Edit.rotatePages, .{ idx, degrees });
    try self.pagesChanged(self.identityPageMap(self.pageCount()), pages);
}

/// How `cropPages` crops
pub const Crop = struct {
    /// Points kept around what is drawn; with `full`, taken off the page's edges
    margin: f32 = 14,
    /// One box for all the pages, so they keep one size
    same_size: bool = false,
    /// From the whole page, not what is drawn: the margin off its edges, or with none
    /// the crop taken away
    full: bool = false,
};

/// Crop `pages` to what is drawn on them, as one undo step; a blank page is left as is
pub fn cropPages(self: *Document, pages: []const usize, crop: Crop) !void {
    const boxes = try self.allocator.alloc(?mc.fz_rect, if (crop.full) 0 else pages.len);
    defer self.allocator.free(boxes);
    for (boxes, pages[0..boxes.len]) |*box, p| box.* = try self.contentBox(p);
    try self.cropPagesTo(pages, boxes, crop);
}

/// Crop `pages` to `boxes`, what `contentBox` measured of each, as one undo step; or,
/// with `crop.full`, from the whole page, `boxes` empty
pub fn cropPagesTo(self: *Document, pages: []const usize, boxes: []const ?mc.fz_rect, crop: Crop) !void {
    const idx = try self.pageIndices(pages);
    defer self.allocator.free(idx);
    try self.pagesStep(if (crop.full and crop.margin == 0) "Restore Full Pages" else "Crop Pages", error.PagesFailed, Edit.cropPages, .{ idx, boxes, crop });
    try self.pagesChanged(self.identityPageMap(self.pageCount()), pages);
}

/// Which pages are cropped, by index from 0; owned
pub fn croppedPages(self: *Document, allocator: std.mem.Allocator) ![]bool {
    if (!self.is_pdf) return error.NotPdf;
    const cropped = try allocator.alloc(bool, self.pageCount());
    errdefer allocator.free(cropped);
    self.doc.lock();
    defer self.doc.unlock();
    const ed = self.editor();
    for (cropped, 0..) |*is, i| is.* = ed.isCropped(i) catch return self.fail(error.PagesFailed);
    return cropped;
}

/// What is drawn on page `page`, in PDF space, beyond any crop, for `cropPagesTo`: null if
/// it is blank. From its drawing, kept for the pages shown.
pub fn contentBox(self: *Document, page: usize) !?mc.fz_rect {
    if (page >= self.pageCount()) return error.NoSuchPage;
    const fz = mupdf.context(self.root_ctx);
    const area = blk: {
        self.doc.lock();
        defer self.doc.unlock();
        break :blk self.editor().pageArea(page) catch return self.fail(error.PagesFailed);
    };
    const dl = self.acquireDisplayList(self.root_ctx, page) orelse return self.fail(error.PagesFailed);
    defer mupdf.dropDisplayList(self.root_ctx, dl);
    return Edit.contentIn(fz, dl, area) catch self.fail(error.PagesFailed);
}

/// Insert a blank page of `size` before page `at` (the page count: at the end), as one
/// undo step
pub fn insertBlankPage(self: *Document, at: usize, size: geometry.PageSizePt) !void {
    if (at > self.pageCount()) return error.NoSuchPage;
    try self.pagesStep("Insert Page", error.PagesFailed, Edit.insertBlankPage, .{ at, size.width, size.height });
    try self.pagesChanged(self.shiftedPageMap(at, 1), &.{});
}

/// Insert every page of the PDFs at `paths`, in that order, before page `at`, as one
/// undo step; returns how many
pub fn insertFiles(self: *Document, at: usize, paths: []const [*:0]const u8) !usize {
    if (at > self.pageCount()) return error.NoSuchPage;
    if (paths.len == 0) return 0;
    try self.pagesStep("Insert Pages", error.PagesFailed, Edit.insertFiles, .{ at, paths });
    const after = self.recountPages() catch 0;
    const inserted = after -| self.pageCount();
    try self.pagesChanged(self.shiftedPageMap(at, inserted), &.{});
    return inserted;
}

/// Write a new PDF at `dest` holding copies of `pages`, in that order
pub fn extractPages(self: *Document, pages: []const usize, dest: [:0]const u8) !void {
    const idx = try self.pageIndices(pages);
    defer self.allocator.free(idx);
    try self.withPdf(error.ExtractFailed, Write.extractPages, .{ idx, dest.ptr });
}

/// Sign the annotations made from now on, in any document, with `name`; empty for no one
pub fn setAnnotAuthor(name: [:0]const u8) void {
    copyZ(&annot_author, name);
}

/// The annotations of `page_index` if they are listed already: nothing is read
pub fn cachedPageAnnots(self: *const Document, page_index: usize) ?[]const PageAnnot {
    return if (page_index < self.page_annots.len) self.page_annots[page_index] else null;
}

/// Annotations and AcroForm widgets on `page_index`, cached until the page is next
/// modified. The slice (and each `contents`) is owned by the document and stays
/// valid until then. GTK main thread only.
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

/// Enumerate annotations and AcroForm widgets on `page_index` (uncached).
/// Caller owns the returned slice and must free it with `freePageAnnots`.
pub fn listPageAnnots(self: *Document, allocator: Allocator, page_index: usize) ![]PageAnnot {
    return self.read(self.root_ctx, Read.pageAnnots, .{ allocator, page_index }) catch |e| switch (e) {
        error.OutOfMemory => e,
        error.MuPdf => &.{},
    };
}

pub const MarkedText = struct { obj_num: i32, text: [:0]u8 };

/// The page text each text markup of `page_index` marks, its lines and any tabs run
/// together. Read from the page's own text on demand, as it costs a text layer. Free with
/// `freeMarkedTexts`.
pub fn markedTexts(self: *Document, allocator: Allocator, page_index: usize) ![]const MarkedText {
    for (self.getPageAnnots(page_index)) |a| {
        if (Markup.of(a.annot_type) != null) break;
    } else return &.{};
    return self.read(self.root_ctx, Read.markedTexts, .{ allocator, page_index }) catch |e| switch (e) {
        error.OutOfMemory => e,
        error.MuPdf => error.TextFailed,
    };
}

pub fn freeMarkedTexts(allocator: Allocator, texts: []const MarkedText) void {
    for (texts) |t| allocator.free(t.text);
    allocator.free(texts);
}

/// Whether any page has an area marked for redaction
pub fn hasRedactions(self: *Document) bool {
    return self.read(self.root_ctx, Read.hasRedactions, .{}) catch false;
}

/// How see-through a highlight is, so the text under it shows
pub const highlight_opacity: f32 = 0.45;
/// The standard font, and size, of FreeText that names none
pub const default_font = "Helv";
pub const default_font_size: f32 = 12;
/// A note's icon, as wide as tall, the size MuPDF draws it at
const note_icon_pt: f32 = 20;
/// The size of a page that has none, US Letter
const fallback_page_size: geometry.PageSizePt = .{ .width = 612, .height = 792 };

/// Make the annotation `spec` describes on `page_index`, as undo step `step`; returns it
fn addAnnot(self: *Document, page_index: usize, step: [*:0]const u8, merge: bool, spec: Edit.AnnotSpec) !i32 {
    const obj = try self.editStep(step, merge, error.AnnotFailed, Edit.addAnnot, .{ page_index, spec });
    self.edited(page_index);
    return obj;
}

/// Set the `fields` of annotation `obj_num` of `page_index` to `spec`'s, as undo step `step`
fn editAnnot(self: *Document, page_index: usize, obj_num: i32, step: [*:0]const u8, merge: bool, fields: Edit.Fields, spec: Edit.AnnotSpec) !void {
    try self.editStep(step, merge, error.AnnotFailed, Edit.editAnnot, .{ page_index, obj_num, fields, spec });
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
    return self.addAnnot(page_index, if (signature) "Add Signature" else "Add Image", false, .{
        .type = mc.PDF_ANNOT_STAMP,
        .rect = .{ .x0 = x_pt, .y0 = y_pt, .x1 = x_pt + max_w, .y1 = y_pt + max_h },
        .image_path = path.ptr,
        .contents = if (signature) "Signature" else null,
    });
}

/// Show the image in file `path` in Stamp annotation `obj_num` of `page_index`, in place
/// of its own, as wide as before and as tall as the new image's proportions make it
pub fn setStampImage(self: *Document, page_index: usize, obj_num: i32, path: [:0]const u8) !void {
    try self.editAnnot(page_index, obj_num, "Change Image", false, .{ .image = true }, .{ .image_path = path.ptr });
}

/// Put a note holding `text` on `page_index` in `rgb`, its icon's top-left corner at
/// (x_pt, y_pt) as far as it fits. Returns the annotation.
pub fn addNote(self: *Document, page_index: usize, x_pt: f32, y_pt: f32, rgb: [3]f32, text: [:0]const u8) !i32 {
    if (page_index >= self.pageCount()) return error.AnnotFailed;
    const size = self.page_sizes[page_index];
    const x = @max(0, @min(x_pt, size.width - note_icon_pt));
    const y = @max(0, @min(y_pt, size.height - note_icon_pt));
    return self.addAnnot(page_index, "Add Note", false, .{
        .type = mc.PDF_ANNOT_TEXT,
        .icon = "Note",
        .rect = .{ .x0 = x, .y0 = y, .x1 = x + note_icon_pt, .y1 = y + note_icon_pt },
        .rgb = rgb,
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
    return self.addAnnot(page_index, "Reply", merge, .{
        .type = mc.PDF_ANNOT_TEXT,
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
    return self.addAnnot(page_index, "Add Shape", false, .{
        .type = switch (shape) {
            .arrow => mc.PDF_ANNOT_LINE,
            .ellipse => mc.PDF_ANNOT_CIRCLE,
            .rectangle, .polygon => mc.PDF_ANNOT_SQUARE,
        },
        .points = if (shape == .arrow) @ptrCast(&ends) else &.{},
        .rect = if (shape == .arrow) null else .{ .x0 = @min(a.x, b.x), .y0 = @min(a.y, b.y), .x1 = @max(a.x, b.x), .y1 = @max(a.y, b.y) },
        .rgb = rgb,
        .border_width = width,
    });
}

/// Draw a closed polygon through `points` on `page_index` in `rgb`, `width` points wide.
/// Returns the annotation.
pub fn addPolygon(self: *Document, page_index: usize, points: []const geometry.PointPt, rgb: [3]f32, width: f32) !i32 {
    if (points.len < 3 or !(width > 0)) return error.AnnotFailed;
    return self.addAnnot(page_index, "Add Shape", false, .{
        .type = mc.PDF_ANNOT_POLYGON,
        .points = @ptrCast(points),
        .rgb = rgb,
        .border_width = width,
    });
}

/// Mark where text is to be inserted on `page_index` with a caret filling `rect`.
/// Returns the annotation.
pub fn addCaret(self: *Document, page_index: usize, rect: SelectionRect, rgb: [3]f32) !i32 {
    return self.addAnnot(page_index, "Mark Insertion", false, .{ .type = mc.PDF_ANNOT_CARET, .rect = as(mc.fz_rect, rect), .rgb = rgb });
}

/// Give annotation `obj_num` of `page_index` the text `text`, as an undo step of its own,
/// or with `merge` as part of the last one
pub fn setAnnotContents(self: *Document, page_index: usize, obj_num: i32, text: [:0]const u8, merge: bool) !void {
    try self.editAnnot(page_index, obj_num, "Edit Note", merge, .{ .contents = true, .date = true }, .{ .contents = text.ptr });
}

/// How text is marked
pub const Markup = enum(u8) {
    highlight,
    strike_out,
    underline,
    squiggly,

    fn annotType(self: Markup) Edit.AnnotType {
        return @intCast(@backingInt(switch (self) {
            .highlight => AnnotType.highlight,
            .strike_out => .strike_out,
            .underline => .underline,
            .squiggly => .squiggly,
        }));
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
    return self.addMarkup(page_index, kind.annotType(), step, rects, rgb, kind.opacity());
}

/// Make text markup `obj_num` of `page_index` mark its text as `kind` in `rgb` instead,
/// joining the last undo step with `merge`. Returns the markup now there, a new one when
/// the kind changes.
pub fn remark(self: *Document, page_index: usize, obj_num: i32, kind: Markup, rgb: [3]f32, merge: bool) !i32 {
    const obj = try self.editStep("Change Markup", merge, error.AnnotFailed, Edit.remark, .{ page_index, obj_num, kind.annotType(), rgb, kind.opacity() });
    self.edited(page_index);
    return obj;
}

/// Mark `rects` of `page_index` for redaction, as one Redact annotation
pub fn addRedaction(self: *Document, page_index: usize, rects: []const SelectionRect) !i32 {
    return self.addMarkup(page_index, mc.PDF_ANNOT_REDACT, "Mark for Redaction", rects, null, null);
}

fn addMarkup(self: *Document, page_index: usize, annot_type: Edit.AnnotType, step: [*:0]const u8, rects: []const SelectionRect, rgb: ?[3]f32, opacity: ?f32) !i32 {
    if (rects.len == 0) return error.InvalidArgument;
    return self.addAnnot(page_index, step, false, .{ .type = annot_type, .quads = @ptrCast(rects), .rgb = rgb, .opacity = opacity });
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
    const spec = freeTextSpec(rect, text, font_name, font_size, rgb);
    const obj = try self.editStep("Edit Text", false, error.AnnotFailed, Edit.replaceText, .{ page_index, as(mc.fz_rect, remove), spec });
    self.edited(page_index);
    return obj;
}

fn freeTextSpec(rect: SelectionRect, text: [:0]const u8, font_name: [:0]const u8, font_size: f32, rgb: [3]f32) Edit.AnnotSpec {
    return .{
        .type = mc.PDF_ANNOT_FREE_TEXT,
        .rect = as(mc.fz_rect, rect),
        .contents = text.ptr,
        .font = .{ .name = fontOrDefault(font_name), .size = if (font_size > 1) font_size else default_font_size },
        .rgb = rgb,
    };
}

/// Redact `rects` on `page_index` at once, as one undo step: what lies under them is
/// removed from the document and painted over in black. Other marks are left as they are.
pub fn redact(self: *Document, page_index: usize, rects: []const SelectionRect) !void {
    if (rects.len == 0) return error.RedactFailed;
    try self.editStep("Redact", false, error.RedactFailed, Edit.redactNow, .{ page_index, Edit.AnnotSpec{ .type = mc.PDF_ANNOT_REDACT, .quads = @ptrCast(rects) } });
    self.edited(page_index);
}

/// Apply every redaction mark, as one undo step: what lies under each is removed from
/// the document and painted over in black. Returns the number of pages changed. Saving
/// then rewrites the whole file, so the removed content is not left in it.
pub fn applyRedactions(self: *Document) !usize {
    const pages = try self.editStep("Apply Redactions", false, error.RedactFailed, Edit.applyRedactions, .{});
    if (pages > 0) {
        self.invalidateAllPages();
        self.noteStep(.any, null, &.{});
        self.notify(.all_pages);
    }
    return pages;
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
    return self.addAnnot(page_index, "Add Text", false, freeTextSpec(rect, text_z, font_name_z, font_size, rgb));
}

/// FreeText `text` in standard font `font_name` ("Helv"…), as MuPDF lays it out unwrapped:
/// the width of its widest line, in ems, and its number of lines
pub fn freeTextSize(self: *Document, text: []const u8, font_name: [:0]const u8) struct { width_em: f32, lines: usize } {
    var width: f32 = 0;
    var lines: usize = 0;
    var rest = text;
    // Lines end at "\n", "\r" or "\r\n", and the last needs none
    while (rest.len > 0) : (lines += 1) {
        const end = std.mem.findAny(u8, rest, "\r\n") orelse rest.len;
        width = @max(width, mupdf.freeTextWidth(mupdf.context(self.root_ctx), font_name, rest[0..end]) catch 0);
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
    try self.editAnnot(page_index, obj_num, "Edit Text", merge, .{ .rect = true, .font = true, .contents = true }, freeTextSpec(rect, text_z, font_name_z, font_size, rgb));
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
    return self.addAnnot(page_index, "Add Drawing", false, .{
        .type = mc.PDF_ANNOT_INK,
        .strokes = stroke_counts,
        .points = @ptrCast(points),
        .border_width = if (stroke_width > 0.2) stroke_width else 2.0,
        .rgb = rgb,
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
    if (!(border_scale > 0)) return error.AnnotFailed;
    try self.editStep("Transform Annotation", merge, error.AnnotFailed, Edit.transformAnnot, .{ page_index, obj_num, m, border_scale });
    self.edited(page_index);
}

/// Move annotation `obj_num` from `src_page` to `dst_page`, transformed there by `m`, as one
/// undo step. Returns the annotation on its new page.
pub fn moveAnnotToPage(self: *Document, src_page: usize, obj_num: i32, dst_page: usize, m: Matrix) !i32 {
    const moved = try self.editStep("Move Annotation", false, error.AnnotFailed, Edit.moveAnnot, .{ src_page, obj_num, dst_page, m });
    self.invalidatePage(src_page);
    self.invalidatePage(dst_page);
    self.noteStep(.any, null, &.{});
    self.notify(.{ .pages = &.{ src_page, dst_page } });
    return moved;
}

/// Annotation `obj_num` of `page_index` for the clipboard: a one-page PDF holding a copy
/// of it, which `pasteAnnot` of this or another document takes. The caller owns it.
pub fn copyAnnot(self: *Document, allocator: Allocator, page_index: usize, obj_num: i32) ![]u8 {
    if (!self.is_pdf) return error.CopyFailed;
    self.doc.lock();
    defer self.doc.unlock();
    return self.editor().clipAnnot(allocator, page_index, obj_num) catch |e| switch (e) {
        error.OutOfMemory => e,
        error.MuPdf => self.fail(error.CopyFailed),
    };
}

/// Paste an annotation `copyAnnot` gave on `page_index`, its top-left corner at `at`, or
/// where it was; either way kept on the page. Returns the new annotation.
/// Leave `annot` out of rendering, the one left out before drawn again
fn hideAnnot(self: *Document, annot: ?AnnotRef) void {
    self.doc.lock();
    defer self.doc.unlock();
    self.unhideAnnot();
    const a = annot orelse return;
    const r = self.reader(self.root_ctx);
    if (r.pdf == null or a.obj_num <= 0) return;
    const page = r.loadPage(a.page_index) catch return;
    const found = mupdf.findAnnot(r.fz, page, a.obj_num) orelse return mc.pdf_drop_page(r.fz, page);
    mc.pdf_set_annot_hidden_for_editing(r.fz, found, 1);
    self.hidden = .{ .page = page, .obj_num = a.obj_num };
}

/// Draw the annotation left out of rendering again; the caller holds the document's lock
fn unhideAnnot(self: *Document) void {
    const h = self.hidden orelse return;
    self.hidden = null;
    const fz = mupdf.context(self.root_ctx);
    // Looked up again, as undo may have replaced the page's annotation objects
    if (mupdf.findAnnot(fz, h.page, h.obj_num)) |a| mc.pdf_set_annot_hidden_for_editing(fz, a, 0);
    mc.pdf_drop_page(fz, h.page);
}

pub fn pasteAnnot(self: *Document, page_index: usize, clip: []const u8, at: ?geometry.PointPt) !i32 {
    const point: ?mupdf.Point = if (at) |p| .{ .x = p.x, .y = p.y } else null;
    const obj = try self.editStep("Paste Annotation", false, error.AnnotFailed, Edit.pasteAnnot, .{ page_index, clip, point });
    self.edited(page_index);
    return obj;
}

/// Render annotation `obj_num` alone, as the page would draw it at `scale` and
/// `rotation_deg`: premultiplied RGBA over transparency, covering its bounds.
pub fn renderAnnot(self: *Document, page_index: usize, obj_num: i32, scale: f32, rotation_deg: i32, recolor_dark: bool) ?RenderedPixmap {
    if (scale <= 0 or obj_num <= 0) return null;
    const dl = self.read(self.root_ctx, Read.drawAnnot, .{ page_index, obj_num }) catch return null;
    defer mupdf.dropDisplayList(self.root_ctx, dl);
    const ctm = pageTransform(scale, rotation_deg);
    const bbox = mupdf.roundRect(mupdf.transformRect(mupdf.boundDisplayList(self.root_ctx, dl), ctm));
    const w = bbox.x1 - bbox.x0;
    const h = bbox.y1 - bbox.y0;
    if (w < 1 or h < 1 or w > 8192 or h > 8192) return null;
    const pix = RenderedPixmap.draw(self.root_ctx, dl, ctm, bbox, .{ .transparent = true }) orelse return null;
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
    try self.editAnnot(page_index, obj_num, "Restyle Annotation", merge, .{ .color = rgb != null, .border = width > 0 }, .{
        .rgb = rgb,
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
    var gone: std.ArrayList(i32) = .empty;
    defer gone.deinit(self.allocator);
    try gone.append(self.allocator, obj_num);
    const annots = self.getPageAnnots(page_index);
    var i: usize = 0;
    while (i < gone.items.len) : (i += 1) for (annots) |a| {
        if (a.in_reply_to == gone.items[i] and std.mem.findScalar(i32, gone.items, a.obj_num) == null) {
            try gone.append(self.allocator, a.obj_num);
        }
    };
    try self.editStep("Delete Annotation", merge, error.AnnotFailed, Edit.deleteAnnots, .{ page_index, gone.items });
    self.edited(page_index);
}

/// Check or uncheck checkbox or radio button `obj_num` of `page_index`
pub fn toggleWidget(
    self: *Document,
    page_index: usize,
    obj_num: i32,
) !void {
    try self.editAnnot(page_index, obj_num, "Toggle Field", false, .{ .toggle = true }, .{});
}

pub fn setTextWidgetValue(
    self: *Document,
    page_index: usize,
    obj_num: i32,
    text_z: [:0]const u8,
) !void {
    try self.editAnnot(page_index, obj_num, "Edit Field", false, .{ .value = true }, .{ .contents = text_z.ptr });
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
    try self.withPdf(error.SaveFailed, Write.save, .{ dest_path_z.ptr, incremental });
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
    rewriteFile(self.root_ctx, src_path_z, dest_path_z, password_z, opts) catch |e| return switch (e) {
        error.RewriteFailed => self.fail(e),
        else => e,
    };
}

/// A MuPDF context of its own, for work on another thread that outlives no document,
/// such as `rewriteFile`; free it with `freeContext`
pub fn newContext() ?*mupdf.Ctx {
    return mupdf.Ctx.init(0);
}

/// As `rewrite`, in `ctx`, on any thread: why it failed is left for `mupdf.caughtMessage`
pub fn rewriteFile(
    ctx: *mupdf.Ctx,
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
    const rw: Write.Rewrite = .{
        .images = if (co.image_dpi != null or co.jpeg_quality != null) &images else null,
        .subset_fonts = co.subset_fonts,
        .grayscale = co.grayscale,
        .bake_annots = opts.bake_annots,
        .bake_widgets = opts.bake_widgets,
        .redraw_widgets = opts.redraw_fields,
    };
    const pw: ?[*:0]const u8 = if (password_z) |p| p.ptr else null;
    Write.rewrite(mupdf.context(ctx), src_path_z.ptr, pw, dest_path_z.ptr, rw, &w) catch return error.RewriteFailed;
}

/// Pages being written, one at a time, to another format
pub const Export = *Write.Export;

/// Start writing to `path_z` as `format` ("png", "text", "docx", "odt", "pdf") with
/// MuPDF's writer `options`; for images, a %d in the path takes each page's number
pub fn exportBegin(self: *Document, path_z: [:0]const u8, format: [*:0]const u8, options: [*:0]const u8) !Export {
    return Write.Export.begin(self.allocator, mupdf.context(self.root_ctx), path_z, format, options) catch |e| switch (e) {
        error.OutOfMemory => e,
        error.MuPdf => self.fail(error.ExportFailed),
    };
}

/// Write page `page_index` as it is shown, annotations and all
pub fn exportPage(self: *Document, ex: Export, page_index: usize) !void {
    self.doc.lock();
    defer self.doc.unlock();
    ex.page(mupdf.context(self.root_ctx), self.doc.fz, page_index) catch return self.fail(error.ExportFailed);
}

/// Finish writing; `ex` is gone either way
pub fn exportEnd(self: *Document, ex: Export) !void {
    ex.end(self.allocator, mupdf.context(self.root_ctx)) catch return self.fail(error.ExportFailed);
}

/// Stop writing, leaving what was written
pub fn exportAbandon(self: *Document, ex: Export) void {
    ex.abandon(self.allocator, mupdf.context(self.root_ctx));
}

/// Whether the PDF file at `path_z` is broken, and MuPDF repaired it to read it: then
/// `rewrite` writes a whole one
pub fn needsRepair(self: *Document, path_z: [:0]const u8, password_z: ?[:0]const u8) !bool {
    const pw: ?[*:0]const u8 = if (password_z) |p| p.ptr else null;
    return Write.needsRepair(mupdf.context(self.root_ctx), path_z.ptr, pw) catch self.fail(error.OpenFailed);
}

/// Whether the PDF file at `path_z`, opened with `password_z`, withholds nothing from its
/// reader: it has no restrictions, or the password is the owner's. Only then may
/// `rewrite` change or remove its password.
pub fn isUnrestricted(self: *Document, path_z: [:0]const u8, password_z: ?[:0]const u8) !bool {
    const pw: ?[*:0]const u8 = if (password_z) |p| p.ptr else null;
    return Write.isUnrestricted(mupdf.context(self.root_ctx), path_z.ptr, pw) catch self.fail(error.OpenFailed);
}

/// Create a per-thread cloned MuPDF context sharing the document's resource store.
pub fn cloneContext(self: *Document) ?*mupdf.Ctx {
    return self.root_ctx.clone();
}

pub fn freeContext(ctx: *mupdf.Ctx) void {
    ctx.deinit();
}

/// Obtain a retained display list for `page_index` (thread-safe).
/// Caller must call `mupdf.dropDisplayList(worker_ctx, dl)` when done.
/// Concurrent requests for the same uncached page wait for a single build.
fn acquireDisplayList(
    self: *Document,
    worker_ctx: *mupdf.Ctx,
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
        if (std.mem.findScalar(usize, self.dl_building.items, page_index) == null) break;
        self.dl_built.waitUncancelable(self.io, &self.dl_mutex);
    }
    const claimed = if (self.dl_building.append(self.allocator, page_index)) true else |_| false;
    const epoch = self.dl_epoch;
    self.dl_mutex.unlock(self.io);

    const created = self.read(worker_ctx, Read.displayList, .{page_index}) catch null;

    // Cached unless the page was invalidated meanwhile
    self.dl_mutex.lockUncancelable(self.io);
    defer self.dl_mutex.unlock(self.io);
    if (claimed) {
        if (std.mem.findScalar(usize, self.dl_building.items, page_index)) |i| _ = self.dl_building.swapRemove(i);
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
fn cacheDisplayList(self: *Document, worker_ctx: *mupdf.Ctx, page_index: usize, dl: *mc.fz_display_list) void {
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
    const dl = self.read(self.root_ctx, Read.displayList, .{page_index}) catch return null;
    defer mupdf.dropDisplayList(self.root_ctx, dl);
    const at = placePage(self.root_ctx, dl, scale, rotation_deg, null) orelse return null;
    return .draw(self.root_ctx, dl, at.ctm, at.bbox, .{ .bgr = true });
}

/// Render a page (or, with `clip`, one physical-pixel tile of it) to an RGBA8888
/// buffer using `worker_ctx` (thread-safe).
pub fn renderPage(
    self: *Document,
    worker_ctx: *mupdf.Ctx,
    page_index: usize,
    scale: f32,
    rotation_deg: i32,
    recolor_dark: bool,
    clip: ?Clip,
) ?RenderedPixmap {
    const dl = self.acquireDisplayList(worker_ctx, page_index) orelse return null;
    defer mupdf.dropDisplayList(worker_ctx, dl);

    const at = placePage(worker_ctx, dl, scale, rotation_deg, clip) orelse return null;
    return .draw(worker_ctx, dl, at.ctm, at.bbox, .{ .dark = recolor_dark });
}
