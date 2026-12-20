//! Thread-safe PDF document handle wrapping libmupdf via mupdf_shim.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const mc = @import("mupdf_c");
const mupdf = @import("mupdf.zig");
const geometry = @import("geometry.zig");
const signing = @import("signing.zig");
const dark = @import("dark.zig");
const bookmarks = @import("bookmarks.zig");
const epub = @import("Document/epub.zig");
const xmp = @import("Document/xmp.zig");
pub const Files = @import("Document/Files.zig");
const DisplayLists = @import("Document/DisplayLists.zig");
const annot_types = @import("Document/annot.zig");
pub const AnnotType = annot_types.AnnotType;
pub const Shape = annot_types.Shape;
pub const WidgetType = annot_types.WidgetType;
pub const ChoiceOption = annot_types.ChoiceOption;
pub const freeChoiceOptions = annot_types.freeChoiceOptions;
pub const FieldKind = annot_types.FieldKind;
pub const FieldProps = annot_types.FieldProps;
pub const freeFieldProps = annot_types.freeFieldProps;
pub const PageAnnot = annot_types.PageAnnot;
pub const freePageAnnots = annot_types.freePageAnnots;
pub const AnnotRef = annot_types.AnnotRef;
const Edit = @import("Document/Edit.zig");
const Read = @import("Document/Read.zig");
pub const ocr = @import("ocr.zig");
const Write = @import("Document/Write.zig");
const Tables = @import("Document/Tables.zig");
const FontMap = @import("Document/FontMap.zig");
pub const DocFonts = @import("Document/DocFonts.zig");
/// List items in edited text
pub const lists = @import("Document/lists.zig");
const installed_fonts = @import("installed_fonts.zig");
pub const FormData = @import("Document/FormData.zig");
const Document = @This();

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

    const Layout = struct {
        /// BGRA (Cairo's order on little-endian); else RGBA
        bgr: bool = false,
        /// Premultiplied over transparency; else over white
        transparent: bool = false,
        /// Invert luminance and tint an opaque render for dark mode
        dark: bool = false,
    };

    /// 4 bytes per pixel. Thread-safe given a per-thread context.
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

/// `rotation_deg` is clockwise
fn pageTransform(scale: f32, rotation_deg: i32) mupdf.Matrix {
    return mupdf.preRotate(mupdf.scale(scale, scale), @floatFromInt(rotation_deg));
}

/// Largest page render side, in pixels; what a texture can hold
const MAX_PAGE_PIXELS = 16384;

/// Transform and device bbox for drawing `dl`; with `clip`, the bbox of that tile only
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

/// Frees `RenderedPixmap.samples` after handing them off, e.g. to a GdkTexture
pub fn freeSamples(samples: ?*anyopaque) callconv(.c) void {
    std.c.free(samples);
}

/// FreeText fonts, in toolbar order; MuPDF draws any other font name as Helvetica
pub const FreeTextFont = enum(u8) {
    sans,
    serif,
    mono,

    pub fn pdfName(self: FreeTextFont) [:0]const u8 {
        return switch (self) {
            .sans => "Helv",
            .serif => "TiRo",
            .mono => "Cour",
        };
    }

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
    /// PDF object number; 0 for a new item
    obj: i32 = 0,
    /// Expanded in other apps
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

// These types must share MuPDF's layout
comptime {
    for ([_][2]type{ .{ SelectionRect, mc.fz_rect }, .{ geometry.PointPt, mc.fz_point } }) |pair| {
        const Z, const C = pair;
        if (@sizeOf(Z) != @sizeOf(C)) @compileError(@typeName(Z) ++ " layout mismatch");
        for (@typeInfo(C).@"struct".field_names) |name| {
            if (@offsetOf(Z, name) != @offsetOf(C, name)) @compileError(@typeName(Z) ++ " layout mismatch");
        }
    }
}

/// Reinterpret `value` as T of the same layout
fn as(comptime T: type, value: anytype) T {
    return @as(*const T, @ptrCast(&value)).*;
}

pub const PageLink = struct {
    rect: SelectionRect,
    target: LinkTarget,
};

/// A document font, described as Papers lists them
pub const FontInfo = struct {
    /// Without a subset's "ABCDEF+" prefix
    name: [128]u8 = @splat(0),
    /// "TrueType", "Type 1C (CID)"…
    type: [24]u8 = @splat(0),
    /// "WinAnsi", "Identity-H", "Custom", "Built-in"…
    encoding: [64]u8 = @splat(0),
    embedded: c_int = 0,
    subset: c_int = 0,
    /// One of the standard 14, not embedded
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

        const name = mupdf.withoutSubsetPrefix(ff.name);
        const prefixed = name.len < ff.name.len;
        fi.subset = @intFromBool(prefixed);
        copyZ(&fi.name, if (name.len > 0) name else "Unnamed");
        fi.standard = @intFromBool(fi.embedded == 0 and mupdf.isBase14Font(fz, ff.name[if (prefixed) 7 else 0..].ptr));

        const encoding: []const u8 = if (ff.encoding) |e|
            if (e.len == 0) "Custom" else if (ff.cmap) e else trimEncoding(e)
        else
            "Built-in";
        copyZ(&fi.encoding, encoding);
        return fi;
    }

    /// "WinAnsiEncoding" -> "WinAnsi"
    fn trimEncoding(name: []const u8) []const u8 {
        return if (name.len > 8 and std.mem.endsWith(u8, name, "Encoding")) name[0 .. name.len - 8] else name;
    }
};

/// Copy `s` into `buf`, truncated to fit a NUL terminator
pub fn copyZ(buf: []u8, s: []const u8) void {
    const n = @min(s.len, buf.len - 1);
    @memcpy(buf[0..n], s[0..n]);
    buf[n] = 0;
}

/// Standard paper size name for `w` × `h` points, in either orientation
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
    /// Implemented as a regexp
    whole_words: bool = false,
    /// "cafe" finds "café"
    ignore_accents: bool = false,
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

    /// The query, or a regexp built from it for whole words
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
    /// Match bounds on its first line
    rect: SelectionRect,
    /// Bounds on each further line
    more: []const SelectionRect = &.{},
    /// Text of the match's first line
    context: ?[:0]u8 = null,
    /// Byte range of the match within `context`
    match_start: usize = 0,
    match_len: usize = 0,

    /// A copy owning its own `more` and `context`
    pub fn clone(self: SearchMatch, allocator: Allocator) !SearchMatch {
        var copy = self;
        copy.more = try allocator.dupe(SelectionRect, self.more);
        errdefer allocator.free(copy.more);
        copy.context = if (self.context) |cx| try allocator.dupeSentinel(u8, cx, 0) else null;
        return copy;
    }

    /// Frees `more` and `context`
    pub fn deinit(self: SearchMatch, allocator: Allocator) void {
        allocator.free(self.more);
        if (self.context) |cx| allocator.free(cx);
    }
};

/// The entries of choice field `obj_num`, in order; free with `freeChoiceOptions`
pub fn choiceOptions(self: *Document, allocator: Allocator, page_index: usize, obj_num: i32) ![]ChoiceOption {
    return self.read(self.root_ctx, Read.choiceOptions, .{ allocator, page_index, obj_num }) catch |e| switch (e) {
        error.OutOfMemory => e,
        error.MuPdf => self.fail(error.FieldFailed),
    };
}

/// Field `obj_num`'s name, tooltip and flags; free with `freeFieldProps`
pub fn fieldProps(self: *Document, allocator: Allocator, page_index: usize, obj_num: i32) !FieldProps {
    return self.read(self.root_ctx, Read.fieldProps, .{ allocator, page_index, obj_num }) catch |e| switch (e) {
        error.OutOfMemory => e,
        error.MuPdf => self.fail(error.FieldFailed),
    };
}

/// Physical-pixel tile clip rectangle for `Document.renderPage`.
pub const Clip = struct { x: i32, y: i32, w: i32, h: i32 };

allocator: Allocator,
io: Io,
root_ctx: *mupdf.Ctx,
doc: Doc,
page_sizes: []geometry.PageSizePt,
outline: ?[]OutlineItem = null,
/// Loaded once on first use (main thread), so drawing labels never waits on the
/// document lock; null when the PDF has none
page_labels: ?[]?[:0]u8 = null,
page_labels_loaded: bool = false,
/// Recently hovered or selected pages (main thread only)
stext_cache: [4]?StextEntry = @splat(null),
stext_tick: u64 = 0,
page_links: []?[]PageLink,
/// Main thread only; dropped by invalidatePage/invalidateAllPages
page_annots: []?[]PageAnnot,
is_pdf: bool,
/// EPUB, MOBI, FB2…; pages depend on the text size
is_reflowable: bool,

display_lists: DisplayLists,
/// Hidden from rendering while edited in place
hidden_annot: ?AnnotRef = null,
/// Page of the hidden annotation, kept loaded so MuPDF's later loads return it with the
/// hidden flag. Requires the document lock.
hidden: ?struct { page: *mc.pdf_page, obj_num: i32 } = null,
steps: std.ArrayList(Step) = .empty,
/// Old page `i` is now `page_map[i]`, null if deleted, after the last page change (undo
/// and redo included); null when unknown
page_map: ?[]?usize = null,
/// As `page_map`, but also null for rotated pages, whose renders no longer fit
render_map: ?[]?usize = null,
undo_pos: c_int = 0,
/// Modification date set by hand since the last save; saving keeps it
mod_date_set: bool = false,
/// From epub.title, replacing MuPDF's
epub_title: ?[:0]u8 = null,
/// The bytes a document opened from memory reads, for incremental saves to memory
memory: ?*mc.fz_buffer = null,
/// The handwritten signature last previewed, read once while its box is resized
previewed_image: ?struct { path: []u8, ink: ?[3]u8, image: *mc.fz_image } = null,
/// MuPDF's message for the last failed edit, undo, save or page change. Main thread
/// only; render workers record no errors.
last_error: [256]u8 = @splat(0),
/// Called after every change made through this handle
on_change: ?ChangeListener = null,
/// Bumped on content or page changes, so in-flight work can detect it is stale
content_changes: u64 = 0,
/// Cached result of `hasAnyTextLayer`; null until scanned or after relevant edits
has_text_layer: ?bool = null,
/// The fonts the pages draw text in, with the programs read of them, as listed when
/// `content_changes` was `doc_fonts_at`; null until needed. Requires the document lock.
doc_fonts: ?DocFonts = null,
doc_fonts_at: u64 = 0,
/// Installed faces retyped text added whole, which MuPDF adds once. Requires the
/// document lock.
added_whole: std.ArrayList(installed_fonts.FaceKey) = .empty,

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
    return openWithLayout(allocator, io, path_z, password_z, .{}, default_store, err_buf);
}

/// How much MuPDF may keep of fonts, images and display lists, unless told otherwise
pub const default_store = 64 * 1024 * 1024;

/// Books' typeface, over their own; in the C API's TPZ_BOOK_FONT_* order
pub const BookFont = enum(u8) {
    original,
    serif,
    sans,
    monospace,

    pub fn css(self: BookFont) ?[*:0]const u8 {
        return switch (self) {
            .original => null,
            .serif => "* { font-family: serif !important; }",
            .sans => "* { font-family: sans-serif !important; }",
            .monospace => "* { font-family: monospace !important; }",
        };
    }
};

/// Layout for reflowable documents (EPUB, MOBI, FB2…)
pub const BookLayout = struct {
    /// Text size, in points; 0 keeps MuPDF's default
    em: f32 = 0,
    /// Use the book's stylesheets; off uses MuPDF's only
    document_css: bool = true,
    /// Over the book's stylesheets
    font: BookFont = .original,
};

/// Per-page sizes, and links and annotations once read
const PageTables = struct {
    sizes: []geometry.PageSizePt,
    links: []?[]PageLink,
    annots: []?[]PageAnnot,

    /// Unless `strict`, unreadable sizes become `fallback_page_size` instead of an error
    fn load(allocator: Allocator, r: Read, count_i: c_int, strict: bool, use: Use) error{ OutOfMemory, PageSizeFailed }!PageTables {
        const count: usize = if (count_i > 0) @intCast(count_i) else 0;
        const sizes = try allocator.alloc(geometry.PageSizePt, count);
        errdefer allocator.free(sizes);
        @memset(sizes, fallback_page_size);
        if (count > 0) {
            if (std.meta.isError(r.pageSizes(if (use == .reading) sizes else sizes[0..1]))) {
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

/// The document and its lock
const Doc = struct {
    fz: *mc.fz_document,
    mutex: Io.Mutex = .init,

    fn lock(d: *Doc, io: Io) void {
        d.mutex.lockUncancelable(io);
    }

    fn unlock(d: *Doc, io: Io) void {
        d.mutex.unlock(io);
    }

    fn pdf(d: *const Doc, fz: *mc.fz_context) ?*mc.pdf_document {
        return mc.pdf_specifics(fz, d.fz);
    }
};

/// Where a document's bytes come from
pub const Source = union(enum) {
    path: [:0]const u8,
    memory: Memory,

    /// Bytes from malloc, which the document takes in every case and frees once closed
    pub const Memory = struct {
        data: [*]u8,
        len: usize,
        /// A file name or MIME type, for the format: "doc.pdf", "application/epub+zip"
        magic: [:0]const u8,
    };
};

const OpenedFile = struct {
    doc: *mc.fz_document,
    /// For a document opened from memory, a reference to its bytes
    memory: ?*mc.fz_buffer,
    page_count: c_int,
    is_pdf: bool,
    is_reflowable: bool,
};

/// `fz` must be dedicated to this document. Sets `needs_password` when failing for lack
/// of the right password.
fn openFile(fz: *mc.fz_context, source: Source, password: ?[*:0]const u8, book: BookLayout, needs_password: *bool) mupdf.Error!OpenedFile {
    // First, so the bytes are MuPDF's to free whatever fails next
    const memory = switch (source) {
        .path => null,
        .memory => |m| try mupdf.call(fz, .fz_new_buffer_from_data, .{ m.data, m.len }) orelse return mupdf.fail(fz, "Out of memory"),
    };
    errdefer if (memory) |buf| mc.fz_drop_buffer(fz, buf);
    // Must be set before layout
    mc.fz_set_use_document_css(fz, @intFromBool(book.document_css));
    if (book.font.css()) |css| try mupdf.call(fz, .fz_set_user_css, .{css});
    const doc = switch (source) {
        .path => |path| try mupdf.call(fz, .open_document_sharing_delete, .{path.ptr}),
        .memory => |m| doc: {
            const stream = try mupdf.call(fz, .fz_open_buffer, .{memory.?}) orelse return mupdf.fail(fz, "Out of memory");
            defer mc.fz_drop_stream(fz, stream);
            break :doc try mupdf.call(fz, .fz_open_document_with_stream, .{ m.magic.ptr, stream });
        },
    } orelse return mupdf.fail(fz, "Couldn't open the document");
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
        .memory = memory,
        .page_count = try mupdf.call(fz, .fz_count_pages, .{doc}),
        .is_pdf = mc.pdf_specifics(fz, doc) != null,
        .is_reflowable = reflowable,
    };
}

pub fn openWithLayout(
    allocator: Allocator,
    io: Io,
    path_z: [:0]const u8,
    password_z: ?[:0]const u8,
    book: BookLayout,
    /// Bytes MuPDF may keep in its store; see `default_store`
    store: usize,
    err_buf: []u8,
) OpenError!*Document {
    return openSource(allocator, io, .{ .path = path_z }, password_z, book, store, err_buf);
}

/// What a document is opened for
const Use = enum {
    reading,
    /// Its details and cover: only the first page measured, and an EPUB's own title unread
    details,
};

/// As `openWithLayout`, without a password, to read its details and draw its cover, not to
/// show it; see `Use.details`
pub fn openForDetails(allocator: Allocator, io: Io, path_z: [:0]const u8, store: usize, err_buf: []u8) OpenError!*Document {
    return openFor(allocator, io, .{ .path = path_z }, null, .{}, store, err_buf, .details);
}

/// From a file or from memory; see `Source.Memory` for who frees the bytes
pub fn openSource(
    allocator: Allocator,
    io: Io,
    source: Source,
    password_z: ?[:0]const u8,
    book: BookLayout,
    /// Bytes MuPDF may keep in its store; see `default_store`
    store: usize,
    err_buf: []u8,
) OpenError!*Document {
    return openFor(allocator, io, source, password_z, book, store, err_buf, .reading);
}

fn openFor(
    allocator: Allocator,
    io: Io,
    source: Source,
    password_z: ?[:0]const u8,
    book: BookLayout,
    store: usize,
    err_buf: []u8,
    use: Use,
) OpenError!*Document {
    const root_ctx = mupdf.Ctx.init(io, store) orelse {
        if (source == .memory) std.c.free(source.memory.data);
        return error.ContextInitFailed;
    };
    errdefer root_ctx.deinit();

    var needs_password = false;
    const info = openFile(root_ctx.fz, source, Files.cPassword(password_z), book, &needs_password) catch {
        if (err_buf.len > 0) copyZ(err_buf, mupdf.caughtMessage(root_ctx));
        return if (needs_password) error.NeedsPassword else error.OpenFailed;
    };
    errdefer mc.fz_drop_document(root_ctx.fz, info.doc);
    errdefer if (info.memory) |buf| mc.fz_drop_buffer(root_ctx.fz, buf);

    const tables = PageTables.load(allocator, readerOf(root_ctx, info.doc), info.page_count, true, use) catch |err| {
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
        .display_lists = .{ .allocator = allocator, .io = io },
        .page_sizes = tables.sizes,
        .page_links = tables.links,
        .page_annots = tables.annots,
        .is_pdf = info.is_pdf,
        .is_reflowable = info.is_reflowable,
        .memory = info.memory,
    };
    var format_buf: [16]u8 = undefined;
    const format = self.metadata("format", &format_buf) orelse "";
    // From memory, MuPDF's title stands
    if (std.mem.startsWith(u8, format, "EPUB") and source == .path and use == .reading) self.epub_title = epub.title(allocator, root_ctx.fz, source.path);
    return self;
}

/// Empty when MuPDF gave no message
pub fn lastError(self: *const Document) []const u8 {
    return std.mem.sliceTo(&self.last_error, 0);
}

/// Call once shown, so a later failure outside MuPDF doesn't repeat it
pub fn clearError(self: *Document) void {
    self.last_error[0] = 0;
}

/// Keep MuPDF's message for `lastError` and return `err`
fn fail(self: *Document, err: anytype) @TypeOf(err) {
    copyZ(&self.last_error, mupdf.caughtMessage(self.root_ctx));
    return err;
}

/// Run `f` as undo step `name`, or merged into the last one; abandoned on failure
fn editStep(self: *Document, name: [*:0]const u8, merge: bool, err: anytype, comptime f: anytype, args: anytype) (@TypeOf(err) || error{NotPdf})!EditResult(f) {
    self.doc.lock(self.io);
    defer self.doc.unlock(self.io);
    const fz = mupdf.context(self.root_ctx);
    const ed = try self.editor();
    const pdf = ed.pdf;
    beginStep(fz, pdf, name, merge) catch return self.fail(err);
    const result = @call(.auto, f, .{ed} ++ args) catch |e| {
        // Copy before abandoning the operation overwrites it
        copyZ(&self.last_error, if (e == error.OutOfMemory) "Out of memory" else mupdf.caughtMessage(self.root_ctx));
        mupdf.call(fz, .pdf_abandon_operation, .{pdf}) catch {};
        mupdf.forgetAddedResources(fz, pdf);
        return err;
    };
    mupdf.call(fz, .pdf_end_operation, .{pdf}) catch return self.fail(err);
    return result;
}

fn beginStep(fz: *mc.fz_context, pdf: *mc.pdf_document, name: [*:0]const u8, merge: bool) mupdf.Error!void {
    try mupdf.call(fz, .pdf_enable_journal, .{pdf});
    if (merge and mc.pdf_can_undo(fz, pdf) != 0) {
        try mupdf.call(fz, .pdf_begin_implicit_operation, .{pdf});
    } else {
        try mupdf.call(fz, .pdf_begin_operation, .{ pdf, name });
    }
}

/// Requires the document lock
fn needPdf(self: *Document) error{NotPdf}!*mc.pdf_document {
    return self.doc.pdf(self.root_ctx.fz) orelse error.NotPdf;
}

/// `f(fz, pdf, args...)` under the document lock; on failure, keeps the message and
/// returns `err`
fn withPdf(self: *Document, err: anytype, comptime f: anytype, args: anytype) (@TypeOf(err) || error{NotPdf})!void {
    self.doc.lock(self.io);
    defer self.doc.unlock(self.io);
    const pdf = try self.needPdf();
    @call(.auto, f, .{ mupdf.context(self.root_ctx), pdf } ++ args) catch return self.fail(err);
}

/// `editStep` that first unhides the annotation being edited, since its page may go
fn pagesStep(self: *Document, name: [*:0]const u8, err: anytype, comptime f: anytype, args: anytype) (@TypeOf(err) || error{NotPdf})!EditResult(f) {
    self.hideAnnot(null);
    return self.editStep(name, false, err, f, args);
}

fn EditResult(comptime f: anytype) type {
    return @typeInfo(@typeInfo(@TypeOf(f)).@"fn".return_type.?).error_union.payload;
}

/// Requires the document lock
fn reader(self: *Document, ctx: *mupdf.Ctx) Read {
    return readerOf(ctx, self.doc.fz);
}

fn readerOf(ctx: *mupdf.Ctx, doc: *mc.fz_document) Read {
    return .{ .fz = ctx.fz, .doc = doc, .pdf = mc.pdf_specifics(ctx.fz, doc) };
}

/// `f(reader, args...)` under the document lock
fn read(self: *Document, ctx: *mupdf.Ctx, comptime f: anytype, args: anytype) @typeInfo(@TypeOf(f)).@"fn".return_type.? {
    self.doc.lock(self.io);
    defer self.doc.unlock(self.io);
    return @call(.auto, f, .{self.reader(ctx)} ++ args);
}

/// Must be a PDF. Requires the document lock.
/// Requires the document lock
fn editor(self: *Document) error{NotPdf}!Edit {
    return .{
        .fz = mupdf.context(self.root_ctx),
        .pdf = try self.needPdf(),
        .allocator = self.allocator,
        .now = Io.Clock.real.now(self.io).toSeconds(),
        .author = std.mem.sliceTo(&annot_author, 0),
    };
}

/// Author for new annotations in all documents; empty for none. Main thread only.
var annot_author: [255:0]u8 = @splat(0);

pub const Change = union(enum) {
    /// Content (drawing, annotations) of these pages
    pages: []const usize,
    /// The content of any page
    all_pages,
    /// Rendering only, not the PDF, e.g. an annotation hidden while edited in place
    drawing: []const usize,
    /// Page count, order, sizes or rotation; see `page_map` and `render_map`
    layout,
    metadata,
    /// `getOutline` rereads it
    outline,
    /// `pageLabel` rereads them
    labels,
    /// Files attached to the document, not to a page
    attachments,
};

pub const ChangeListener = struct {
    context: *anyopaque,
    func: *const fn (context: *anyopaque, change: Change) void,
};

fn notify(self: *Document, change: Change) void {
    switch (change) {
        .pages, .all_pages, .layout => self.content_changes +%= 1,
        .drawing, .metadata, .outline, .labels, .attachments => {},
    }
    if (self.on_change) |l| l.func(l.context, change);
}

/// Drop what is cached of the pages and MuPDF's resources and glyphs, keeping the document
/// and its undo history open
pub fn shrinkMemory(self: *Document) void {
    self.dropStext(null);
    self.display_lists.drop(self.root_ctx, null);
    self.dropPreviewedImage();
    self.doc.lock(self.io);
    defer self.doc.unlock(self.io);
    self.dropFonts();
    mc.fz_empty_store(self.root_ctx.fz);
    mc.fz_purge_glyph_cache(self.root_ctx.fz);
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
    self.display_lists.deinit(self.root_ctx);
    self.allocator.free(self.page_sizes);
    if (self.epub_title) |t| self.allocator.free(t);
    self.unhideAnnot();
    self.dropFonts();
    self.added_whole.deinit(self.allocator);
    mc.fz_drop_document(self.root_ctx.fz, self.doc.fz);
    if (self.memory) |buf| mc.fz_drop_buffer(self.root_ctx.fz, buf);
    self.dropPreviewedImage();
    self.root_ctx.deinit();
    self.allocator.destroy(self);
}

pub fn title(self: *Document, buf: []u8) ?[]const u8 {
    return self.metadata("info:Title", buf);
}

/// `key` is "info:Author"…
pub fn setMetadata(self: *Document, key: [*:0]const u8, value: [:0]const u8) !void {
    {
        self.doc.lock(self.io);
        defer self.doc.unlock(self.io);
        mupdf.call(mupdf.context(self.root_ctx), .fz_set_metadata, .{ self.doc.fz, key, value.ptr }) catch return error.MetadataFailed;
    }
    if (std.mem.eql(u8, std.mem.span(key), "info:ModDate")) self.mod_date_set = true;
    self.notify(.metadata);
}

/// PDF date at `key` ("info:CreationDate"…) as Unix seconds
pub fn date(self: *Document, key: [*:0]const u8) ?i64 {
    var buf: [64]u8 = undefined;
    const text = self.metadata(key, &buf) orelse return null;
    // Trimmed, but still NUL-terminated within buf
    return mupdf.parseDate(self.root_ctx.fz, @ptrCast(text.ptr));
}

/// `seconds` is Unix time
pub fn setDate(self: *Document, key: [*:0]const u8, seconds: i64) !void {
    var buf: [32]u8 = undefined;
    const text = mupdf.formatDate(self.root_ctx.fz, seconds, &buf) orelse return error.MetadataFailed;
    try self.setMetadata(key, text);
}

/// `key` is "format", "encryption", "info:Author"…; trimmed, null if empty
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

/// Such as "iv" or "A-3"; null when the PDF has none or it is the page number
pub fn pageLabel(self: *Document, index: usize) ?[:0]const u8 {
    self.loadPageLabels();
    const labels = self.page_labels orelse return null;
    return if (index < labels.len) labels[index] else null;
}

pub fn hasPageLabels(self: *Document) bool {
    self.loadPageLabels();
    return self.page_labels != null;
}

/// First page labelled `label`; unlabelled pages match their number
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
    self.doc.lock(self.io);
    defer self.doc.unlock(self.io);
    self.outline = self.readOutline() catch &.{};
    return self.outline.?;
}

/// Limits on outline depth and size; a PDF's outline may loop
pub const max_outline_depth = 64;
const max_outline_items = 100_000;

/// Depth first via MuPDF's iterator, tracking the PDF objects alongside for editing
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
            // Childless item: step back up
            mc.FZ_OUTLINE_ITERATOR_AT_EMPTY => _ = try mupdf.call(fz, .fz_outline_iterator_up, .{it}),
            else => {},
        };
        // Next sibling, else climb to an ancestor's next sibling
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

/// A layer list entry: a heading, a checkbox, or a radio in a group
pub const Layer = struct {
    text: [:0]u8,
    depth: u32,
    kind: Kind,
    shown: bool,
    locked: bool,

    pub const Kind = enum { label, checkbox, radio };
};

/// Empty if not a PDF; free with `freeLayers`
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

/// A file the PDF carries: attached to the document, or to a page as an annotation
pub const Attachment = struct {
    /// Without any folders
    name: [:0]u8,
    /// Bytes, if the file says
    size: ?u64,
    place: Place,

    pub const Place = union(enum) {
        /// Index among the document's embedded files
        document: usize,
        annot: AnnotRef,
    };
};

/// Files attached to the document, then to its pages; empty if not a PDF. Free with
/// `freeAttachments`.
pub fn attachments(self: *Document, allocator: Allocator) ![]Attachment {
    return self.read(self.root_ctx, Read.attachments, .{allocator}) catch |e| switch (e) {
        error.OutOfMemory => e,
        error.MuPdf => self.fail(error.AttachmentsFailed),
    };
}

pub const NewFile = Edit.NewFile;
pub const TextMark = Edit.TextMark;
pub const Placement = Edit.Placement;
pub const MarkPlace = Edit.MarkPlace;

/// Where `text` would be drawn on page `page` as shown, in points with y down, as
/// `addWatermark` and `addBatesNumbers` place it; null if it can't be measured
pub fn markPlace(self: *Document, page: usize, text: [:0]const u8, mark: TextMark) ?MarkPlace {
    if (page >= self.pageCount()) return null;
    const width = self.read(self.root_ctx, Read.markWidth, .{ text, mark.size }) catch return null;
    const size = self.page_sizes[page];
    return Edit.placeMark(size.width, size.height, width, mark);
}

/// Draw `text` into each of `pages`, over what is there; one undo step
pub fn addWatermark(self: *Document, pages: []const usize, text: [:0]const u8, mark: TextMark) !void {
    const texts = try self.allocator.alloc([:0]const u8, pages.len);
    defer self.allocator.free(texts);
    @memset(texts, text);
    try self.markPages("Add Watermark", pages, texts, mark);
}

/// Number `pages` in order from `start`, as `prefix` and the number padded to `digits`,
/// drawn into each; one undo step
pub fn addBatesNumbers(self: *Document, pages: []const usize, prefix: []const u8, start: u64, digits: u8, mark: TextMark) !void {
    const texts = try self.allocator.alloc([:0]const u8, pages.len);
    var made: usize = 0;
    defer {
        for (texts[0..made]) |t| self.allocator.free(t);
        self.allocator.free(texts);
    }
    for (texts, 0..) |*t, i| {
        t.* = try batesNumber(self.allocator, prefix, start + i, digits);
        made += 1;
    }
    try self.markPages("Add Bates Numbers", pages, texts, mark);
}

/// "ABC000042"; caller frees
pub fn batesNumber(allocator: Allocator, prefix: []const u8, n: u64, digits: u8) ![:0]u8 {
    var num_buf: [24]u8 = undefined;
    const num = std.fmt.bufPrint(&num_buf, "{d}", .{n}) catch unreachable;
    const pad = digits -| num.len;
    const out = try allocator.allocSentinel(u8, prefix.len + pad + num.len, 0);
    @memcpy(out[0..prefix.len], prefix);
    @memset(out[prefix.len..][0..pad], '0');
    @memcpy(out[prefix.len + pad ..], num);
    return out;
}

/// Text read on a page, to lay over it
pub const TextLayer = Edit.TextLayer;

/// Lay each layer's text over its page, invisible but there to search, select and copy;
/// one undo step
pub fn addTextLayers(self: *Document, texts: []const TextLayer) !void {
    if (texts.len == 0) return error.InvalidArgument;
    for (texts) |l| if (l.page_index >= self.pageCount()) return error.InvalidArgument;
    try self.editStep("Recognize Text", false, error.MarkFailed, Edit.addTextLayers, .{texts});
    self.has_text_layer = true;
    for (texts) |l| self.invalidatePage(l.page_index);
    self.noteStep(.any, null, &.{});
    self.notify(.all_pages);
}

/// Read the text page `page_index` shows, with Tesseract; thread-safe, on a worker's
/// context, one page at a time in the whole process
pub fn recognizePage(self: *Document, allocator: Allocator, worker_ctx: *mupdf.Ctx, page_index: usize, opts: ocr.Options) !ocr.Page {
    const dl = self.acquireDisplayList(worker_ctx, page_index) orelse return error.RenderFailed;
    defer mupdf.dropDisplayList(worker_ctx, dl);
    return ocr.recognize(allocator, self.io, worker_ctx, dl, opts);
}

/// Read the text each of `pages` shows into `texts` (as long, all null), leaving those with
/// text already null if `skip_text`; `done` counts the pages done. error.Canceled once
/// `opts.cancel` is set, the pages read until then kept in `texts`; on failure, the page that
/// failed is `pages[done]`. Thread-safe, on a worker's context
pub fn recognizePages(self: *Document, allocator: Allocator, worker_ctx: *mupdf.Ctx, pages: []const usize, texts: []?ocr.Page, opts: ocr.Options, skip_text: bool, done: *std.atomic.Value(usize)) !void {
    std.debug.assert(texts.len == pages.len);
    for (pages, texts, 0..) |page, *r, i| {
        if (opts.cancel) |flag| if (flag.load(.monotonic)) return error.Canceled;
        if (!(skip_text and self.pageHasText(worker_ctx, page))) r.* = try self.recognizePage(allocator, worker_ctx, page, opts);
        done.store(i + 1, .release);
    }
}

/// The text `recognizePages` read, as layers for `addTextLayers`, only inside `area` if set;
/// pages it found no text on left out. Caller frees the list; the lines stay `texts`'
pub fn recognizedLayers(allocator: Allocator, pages: []const usize, texts: []const ?ocr.Page, area: ?SelectionRect) ![]TextLayer {
    var list: std.ArrayList(TextLayer) = .empty;
    errdefer list.deinit(allocator);
    for (pages, texts) |page, r| {
        const p = r orelse continue;
        if (p.lines.len == 0) continue;
        try list.append(allocator, .{ .page_index = page, .lines = p.lines, .area = area });
    }
    return list.toOwnedSlice(allocator);
}

/// Take the text Recognize Text laid over `pages` off them; one undo step, if any had
/// some. How many pages had
pub fn removeTextLayers(self: *Document, pages: []const usize) !usize {
    for (pages) |p| if (p >= self.pageCount()) return error.InvalidArgument;
    if (!try self.hasTextLayers(pages)) return 0;
    const n = try self.editStep("Remove Recognized Text", false, error.MarkFailed, Edit.removeTextLayers, .{pages});
    self.has_text_layer = null;
    for (pages) |p| self.invalidatePage(p);
    self.noteStep(.any, null, &.{});
    self.notify(.all_pages);
    return n;
}

/// Whether Recognize Text laid text over any of `pages`
pub fn hasTextLayers(self: *Document, pages: []const usize) !bool {
    self.doc.lock(self.io);
    defer self.doc.unlock(self.io);
    const ed = try self.editor();
    for (pages) |p| if (ed.hasTextLayer(p) catch return self.fail(error.PagesFailed)) return true;
    return false;
}

/// Take the text Recognize Text laid over page `page` off it inside `area`, in points as
/// shown; one undo step, if there was any
pub fn removeTextLayerIn(self: *Document, page: usize, area: SelectionRect) !bool {
    if (page >= self.pageCount()) return error.InvalidArgument;
    if (!try self.hasTextLayerIn(page, area)) return false;
    _ = try self.editStep("Remove Recognized Text", false, error.MarkFailed, Edit.removeTextLayerIn, .{ page, area });
    self.has_text_layer = null;
    self.invalidatePage(page);
    self.noteStep(.any, null, &.{});
    self.notify(.all_pages);
    return true;
}

/// Whether text Recognize Text laid over page `page` shows inside `area`
pub fn hasTextLayerIn(self: *Document, page: usize, area: SelectionRect) !bool {
    if (!self.isPdf() or page >= self.pageCount()) return false;
    self.doc.lock(self.io);
    defer self.doc.unlock(self.io);
    const ed = try self.editor();
    return ed.hasTextLayerIn(page, area) catch return self.fail(error.PagesFailed);
}

/// Whether any page has text Recognize Text laid over it
pub fn hasAnyTextLayer(self: *Document) !bool {
    if (!self.isPdf()) return false;
    if (self.has_text_layer) |cached| return cached;
    self.doc.lock(self.io);
    defer self.doc.unlock(self.io);
    const ed = try self.editor();
    for (0..self.pageCount()) |p| if (ed.hasTextLayer(p) catch return self.fail(error.PagesFailed)) {
        self.has_text_layer = true;
        return true;
    };
    self.has_text_layer = false;
    return false;
}

/// The PDF `src_path_z` written to `dest_path_z` without the text Recognize Text laid
/// over its pages; on any thread. How many pages had some
pub fn removeTextLayersFile(
    allocator: Allocator,
    io: Io,
    src_path_z: [:0]const u8,
    dest_path_z: [:0]const u8,
    password_z: ?[:0]const u8,
) !usize {
    var err_buf: [256]u8 = @splat(0);
    const doc = try open(allocator, io, src_path_z, password_z, &err_buf);
    defer doc.deinit();
    if (!doc.isPdf()) return error.NotPdf;
    const pages = try allocator.alloc(usize, doc.pageCount());
    defer allocator.free(pages);
    for (pages, 0..) |*p, i| p.* = i;
    const n = try doc.removeTextLayers(pages);
    try doc.save(dest_path_z, false);
    return n;
}

/// The PDF `src_path_z`, opened with `password_z`, signed with `cert` through `signer`
/// (from `prepareSigner`) and shown on no page, to `dest_path_z`; a document signed
/// already keeps its signatures. Off a UI's thread, as `signWithCertificate`.
pub fn signFile(
    allocator: Allocator,
    io: Io,
    src_path_z: [:0]const u8,
    dest_path_z: [:0]const u8,
    password_z: ?[:0]const u8,
    cert: signing.Certificate,
    signer: signing.Prepared,
    opts: SignOptions,
) !SignResult {
    var err_buf: [256]u8 = @splat(0);
    const doc = try open(allocator, io, src_path_z, password_z, &err_buf);
    defer doc.deinit();
    if (!doc.isPdf()) return error.NotPdf;
    return doc.signWithSigner(0, .invisible, cert, signer, opts, dest_path_z);
}

pub const RemoveSignatureError = error{
    /// No signature is `Signature.removable`
    NotRemovable,
    /// The version before it couldn't be told apart in the file
    NoVersionBefore,
    NotPdf,
    SaveFailed,
    OutOfMemory,
} || OpenError;

/// `pdf` unlocked with `password_z` if it needs it, to read without loading its pages
fn authPdf(fz: *mc.fz_context, pdf: *mc.pdf_document, password_z: ?[:0]const u8) OpenError!Read {
    if ((mupdf.call(fz, .pdf_needs_password, .{pdf}) catch return error.OpenFailed) != 0) {
        const ok = if (Files.cPassword(password_z)) |p|
            (mupdf.call(fz, .pdf_authenticate_password, .{ pdf, p }) catch return error.OpenFailed) != 0
        else
            false;
        if (!ok) return error.NeedsPassword;
    }
    return .{ .fz = fz, .doc = &pdf.super, .pdf = pdf };
}

/// `src` without its latest signature, as `Signature.removable` says, written to `dest`,
/// which may be the same file: the file as it was before it was signed, byte for byte, so
/// the other signatures hold as they did. A file is read with `allocator`; paths are
/// absolute.
pub fn removeLatestSignature(allocator: Allocator, io: Io, src: Files.Source, dest: Files.Dest) RemoveSignatureError!void {
    const bytes = switch (src.from) {
        .bytes => |b| b,
        .path => |p| Io.Dir.cwd().readFileAlloc(io, p, allocator, .unlimited) catch |e| return switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.OpenFailed,
        },
    };
    defer if (src.from == .path) allocator.free(bytes);
    const trimmed = bytes[0..try beforeLatestSignature(io, bytes, src.password)];
    switch (dest) {
        .bytes => |out| out.* = try std.heap.c_allocator.dupe(u8, trimmed),
        .path => |p| {
            const work = Files.Beside.init(io, p) catch return error.SaveFailed;
            errdefer work.abandon(io);
            Io.Dir.cwd().writeFile(io, .{ .sub_path = work.path(), .data = trimmed }) catch return error.SaveFailed;
            work.commit(io, p) catch return error.SaveFailed;
        },
    }
}

/// Where the version of `bytes` before its latest signature, as `Signature.removable`
/// says, ends
fn beforeLatestSignature(io: Io, bytes: []const u8, password_z: ?[:0]const u8) RemoveSignatureError!usize {
    const ctx = mupdf.Ctx.init(io, 0) orelse return error.ContextInitFailed;
    defer ctx.deinit();
    const fz = mupdf.context(ctx);

    const latest = blk: {
        const stm = (mupdf.call(fz, .fz_open_memory, .{ bytes.ptr, bytes.len }) catch return error.OpenFailed) orelse return error.OpenFailed;
        defer mc.fz_drop_stream(fz, stm);
        const pdf = (mupdf.call(fz, .pdf_open_document_with_stream, .{stm}) catch return error.OpenFailed) orelse return error.OpenFailed;
        defer mc.pdf_drop_document(fz, pdf);
        const r = try authPdf(fz, pdf, password_z);
        break :blk (r.removableSignature() catch return error.NotRemovable) orelse return error.NotRemovable;
    };

    return versionBefore(fz, bytes[0..@min(latest.start, bytes.len)], password_z, latest.prior) orelse error.NoVersionBefore;
}

/// Where the version of the file before `head`, all of it up to a signature's value,
/// ends: after the last end-of-file marker in it that ends a file MuPDF opens whole with
/// `signed` signatures. A marker may be in a stream's bytes, so a few are tried.
fn versionBefore(fz: *mc.fz_context, head: []const u8, password_z: ?[:0]const u8, signed: usize) ?usize {
    const marker = "%%EOF";
    var tries: usize = 0;
    var before = head.len;
    while (tries < 8) : (tries += 1) {
        const at = std.mem.findLast(u8, head[0..before], marker) orelse return null;
        before = at;
        var end = at + marker.len;
        // Its line's end is the version's
        if (end < head.len and head[end] == '\r') end += 1;
        if (end < head.len and head[end] == '\n') end += 1;
        if (opensWith(fz, head[0..end], password_z, signed)) return end;
    }
    return null;
}

/// Whether `bytes` open as a PDF without repair, with `signed` signatures
fn opensWith(fz: *mc.fz_context, bytes: []const u8, password_z: ?[:0]const u8, signed: usize) bool {
    const stm = (mupdf.call(fz, .fz_open_memory, .{ bytes.ptr, bytes.len }) catch return false) orelse return false;
    defer mc.fz_drop_stream(fz, stm);
    const pdf = (mupdf.call(fz, .pdf_open_document_with_stream, .{stm}) catch return false) orelse return false;
    defer mc.pdf_drop_document(fz, pdf);
    const r = authPdf(fz, pdf, password_z) catch return false;
    const count = r.signedCount() catch return false;
    return count == signed and !r.wasRepaired();
}

pub const RecognizeFileOptions = struct {
    ocr: ocr.Options,
    /// Leave pages that have text already
    skip_text: bool = true,
};

/// The PDF `src_path_z` written to `dest_path_z` with the text read on its pages laid over
/// them; on any thread. How many pages got text
pub fn recognizeFile(
    allocator: Allocator,
    io: Io,
    src_path_z: [:0]const u8,
    dest_path_z: [:0]const u8,
    password_z: ?[:0]const u8,
    opts: RecognizeFileOptions,
) !usize {
    var err_buf: [256]u8 = @splat(0);
    const doc = try open(allocator, io, src_path_z, password_z, &err_buf);
    defer doc.deinit();
    if (!doc.isPdf()) return error.NotPdf;

    var pages_read: std.ArrayList(ocr.Page) = .empty;
    defer {
        for (pages_read.items) |*p| p.deinit();
        pages_read.deinit(allocator);
    }
    var text_layers: std.ArrayList(TextLayer) = .empty;
    defer text_layers.deinit(allocator);
    for (0..doc.pageCount()) |page| {
        if (opts.ocr.cancel) |cancel| if (cancel.load(.monotonic)) return error.Canceled;
        if (opts.skip_text and doc.pageHasText(doc.root_ctx, page)) continue;
        try pages_read.ensureUnusedCapacity(allocator, 1);
        pages_read.appendAssumeCapacity(try doc.recognizePage(allocator, doc.root_ctx, page, opts.ocr));
        const lines = pages_read.items[pages_read.items.len - 1].lines;
        if (lines.len > 0) try text_layers.append(allocator, .{ .page_index = page, .lines = lines });
    }
    if (text_layers.items.len > 0) try doc.addTextLayers(text_layers.items);
    try doc.save(dest_path_z, false);
    return text_layers.items.len;
}

/// Whether page `page_index` has any text to search and select, seen or not;
/// thread-safe, on a worker's context
pub fn pageHasText(self: *Document, worker_ctx: *mupdf.Ctx, page_index: usize) bool {
    const dl = self.acquireDisplayList(worker_ctx, page_index) orelse return false;
    defer mupdf.dropDisplayList(worker_ctx, dl);
    const stext = (mupdf.call(mupdf.context(worker_ctx), .fz_new_stext_page_from_display_list, .{ dl, null }) catch return false) orelse return false;
    defer mupdf.dropStext(worker_ctx, stext);
    return mupdf.hasText(stext);
}

fn markPages(self: *Document, step: [*:0]const u8, pages: []const usize, texts: []const [:0]const u8, mark: TextMark) !void {
    if (pages.len == 0) return error.InvalidArgument;
    for (pages) |p| if (p >= self.pageCount()) return error.InvalidArgument;
    try self.editStep(step, false, error.MarkFailed, Edit.markPages, .{ pages, texts, mark });
    for (pages) |p| self.invalidatePage(p);
    self.noteStep(.any, null, &.{});
    self.notify(.all_pages);
}

/// Attach `data` to the document as `name`, numbered if taken; one undo step
pub fn addAttachment(self: *Document, name: [:0]const u8, mime: ?[*:0]const u8, data: []const u8) !void {
    const file: NewFile = .{ .name = name, .mime = mime, .data = data, .modified = Io.Clock.real.now(self.io).toSeconds() };
    try self.editStep("Attach File", false, error.AttachmentFailed, Edit.addAttachment, .{file});
    self.attachmentsChanged();
}

/// Attach `data` as `name` in an icon at the point; returns its object number
pub fn addAttachmentIcon(self: *Document, page_index: usize, x_pt: f32, y_pt: f32, name: [:0]const u8, mime: ?[*:0]const u8, data: []const u8) !i32 {
    if (page_index >= self.pageCount()) return error.AnnotFailed;
    const size = self.page_sizes[page_index];
    const x = @max(0, @min(x_pt, size.width - note_icon_pt));
    const y = @max(0, @min(y_pt, size.height - note_icon_pt));
    return self.addAnnot(page_index, "Attach File", false, .{
        .type = mc.PDF_ANNOT_FILE_ATTACHMENT,
        .rect = .{ .x0 = x, .y0 = y, .x1 = x + note_icon_pt, .y1 = y + note_icon_pt },
        .contents = name.ptr,
        .file = .{ .name = name, .mime = mime, .data = data, .modified = Io.Clock.real.now(self.io).toSeconds() },
    });
}

/// Remove an attachment from `attachments`: from the document, or its icon from a page
pub fn removeAttachment(self: *Document, place: Attachment.Place) !void {
    switch (place) {
        .document => |i| {
            try self.editStep("Remove Attachment", false, error.AttachmentFailed, Edit.removeAttachment, .{i});
            self.attachmentsChanged();
        },
        .annot => |ref| try self.deleteAnnot(ref.page_index, ref.obj_num, false),
    }
}

fn attachmentsChanged(self: *Document) void {
    self.noteStep(.attachments, null, &.{});
    self.notify(.attachments);
}

pub fn freeAttachments(allocator: Allocator, items: []const Attachment) void {
    for (items) |it| allocator.free(it.name);
    allocator.free(items);
}

/// The bytes of an attachment from `attachments`; caller frees
pub fn attachmentData(self: *Document, allocator: Allocator, place: Attachment.Place) ![]u8 {
    return self.read(self.root_ctx, Read.attachmentData, .{ allocator, place }) catch |e| switch (e) {
        error.OutOfMemory => e,
        error.MuPdf => self.fail(error.AttachmentFailed),
    };
}

/// What a signature says of itself. Its certificate and digest are not checked.
pub const Signature = struct {
    /// The signature field's name
    field: ?[:0]u8 = null,
    /// As the signer gave it
    signer: ?[:0]u8 = null,
    /// Unix seconds
    date: ?i64 = null,
    reason: ?[:0]u8 = null,
    location: ?[:0]u8 = null,
    /// The file was saved again after signing; null if that can't be told
    changed: ?bool,
    /// Its field's widget, by object number, and the page that shows it; null if none
    widget: ?i32 = null,
    page: ?usize = null,
    /// Whether it holds and whom it's by; null in builds that can't check, or if it isn't
    /// a signature one can
    check: ?signing.Check = null,
    /// It's the latest, and the file was saved before it was signed: removing it goes back
    /// to that version, all the others as they were. Changes after it go too, as `changed`.
    removable: bool = false,

    pub fn deinit(self: Signature, allocator: Allocator) void {
        inline for (.{ self.field, self.signer, self.reason, self.location }) |s| if (s) |t| allocator.free(t);
        if (self.check) |c| c.deinit(allocator);
    }

    /// The certificate's name, else the one the signature gives, else its field's; null if
    /// none has one
    pub fn signerName(self: Signature) ?[:0]const u8 {
        if (self.check) |ch| if (ch.signer) |s| {
            if (s.display_name.len > 0) return s.display_name;
            if (s.name.len > 0) return s.name;
        };
        if (self.signer) |s| if (s.len > 0) return s;
        if (self.field) |f| if (f.len > 0) return f;
        return null;
    }

    /// Whether it holds: altered, revoked, else how far its certificate is trusted
    pub const Verdict = enum { unchecked, broken, revoked, trusted, untrusted, self_signed, expired, not_yet_valid, invalid };

    pub fn verdict(self: Signature) Verdict {
        const ch = self.check orelse return .unchecked;
        if (!ch.intact) return .broken;
        if (ch.revoked()) return .revoked;
        return switch (ch.trust) {
            inline else => |t| @field(Verdict, @tagName(t)),
        };
    }

    /// How much to worry: `none` if unchecked and unchanged
    pub const Severity = enum { none, good, warning, bad };

    /// Bad if broken or revoked, a warning if not fully trusted or changed since, else good
    pub fn severity(self: Signature) Severity {
        const changed = self.changed orelse false;
        return switch (self.verdict()) {
            .unchecked => if (changed) .warning else .none,
            .broken, .revoked => .bad,
            .trusted => if (changed) .warning else .good,
            .untrusted, .self_signed, .expired, .not_yet_valid, .invalid => .warning,
        };
    }

    /// What its issuers said of revocation, beside the verdict
    pub const RevocationNote = enum {
        /// Revoked after it signed, at `signing.Revocation.revoked_at`
        revoked_after,
        /// Not revoked when it signed, as the file keeps, so it checks later too
        stored,
        /// Not revoked, as its issuer said
        good,
        unknown,
        unchecked,
    };

    /// Null when the verdict says it's revoked, or no certificate is trusted to ask about
    pub fn revocationNote(self: Signature) ?RevocationNote {
        const ch = self.check orelse return null;
        if (ch.trust != .trusted and ch.trust != .expired) return null;
        const r = ch.revocation;
        return switch (r.status) {
            .revoked => null,
            .good => if (r.revoked_at != null) .revoked_after else if (r.stored) .stored else .good,
            .unknown => .unknown,
            .unchecked => .unchecked,
        };
    }

    /// Whether to say the file was saved again since, or not; null if that can't be told,
    /// or broken and unchanged, where that would read as untouched
    pub fn changeNote(self: Signature) ?bool {
        const changed = self.changed orelse return null;
        if (!changed and self.verdict() == .broken) return null;
        return changed;
    }
};

/// The document's signed signatures, each checked offline; empty if none or not a PDF.
/// Free with `freeSignatures`. Checking reads all the file each covers: `listSignatures`,
/// then `checkedSignaturesOf` on another thread, keep that off a UI's.
pub fn signatures(self: *Document, allocator: Allocator) ![]Signature {
    return self.readSignatures(allocator, .{});
}

/// As `signatures`, none checked
pub fn listSignatures(self: *Document, allocator: Allocator) ![]Signature {
    return self.readSignatures(allocator, null);
}

/// Null for none checked; the file's own DSS is read for `checking.stored`
fn readSignatures(self: *Document, allocator: Allocator, checking: ?signing.CheckOptions) ![]Signature {
    return self.read(self.root_ctx, Read.signatures, .{ allocator, checking }) catch |e| switch (e) {
        error.OutOfMemory => e,
        error.MuPdf => self.fail(error.SignaturesFailed),
    };
}

/// The signatures of the file at `path_z`, opened with `password_z`, each checked, as
/// `signatures` but asking issuers `online` if set; on a thread of its own, the file
/// opened apart from any other
pub fn checkedSignaturesOf(allocator: Allocator, io: Io, path_z: [:0]const u8, password_z: ?[:0]const u8, online: bool) ![]Signature {
    return checkSignaturesOf(allocator, io, path_z, password_z, if (online) .{ .online = .{ .io = io } } else .{});
}

/// As `checkedSignaturesOf`, never asking issuers online
pub fn offlineCheckedSignaturesOf(allocator: Allocator, io: Io, path_z: [:0]const u8, password_z: ?[:0]const u8) ![]Signature {
    return checkSignaturesOf(allocator, io, path_z, password_z, .{});
}

fn checkSignaturesOf(allocator: Allocator, io: Io, path_z: [:0]const u8, password_z: ?[:0]const u8, checking: signing.CheckOptions) ![]Signature {
    var err_buf: [256]u8 = @splat(0);
    const doc = try open(allocator, io, path_z, password_z, &err_buf);
    defer doc.deinit();
    return doc.readSignatures(allocator, checking);
}

/// When a certificate signed a document before
pub const SignedBefore = struct {
    /// Unix seconds, as the signature says; null if it doesn't
    date: ?i64,
};

/// When `cert` signed this document, the latest if more than once; null if it didn't.
/// Signatures aren't checked, only whom they name.
pub fn signedBy(self: *Document, cert: signing.Certificate) ?SignedBefore {
    return self.read(self.root_ctx, Read.signedBy, .{cert}) catch null;
}

/// `signedBy` of the document at `path_z`, not open
pub fn signedByFile(allocator: Allocator, io: Io, path_z: [:0]const u8, password_z: ?[:0]const u8, cert: signing.Certificate) OpenError!?SignedBefore {
    _ = allocator;
    const ctx = mupdf.Ctx.init(io, 0) orelse return error.ContextInitFailed;
    defer ctx.deinit();
    const fz = mupdf.context(ctx);
    const pdf = (mupdf.call(fz, .pdf_open_document, .{path_z.ptr}) catch return error.OpenFailed) orelse return error.OpenFailed;
    defer mc.pdf_drop_document(fz, pdf);
    const r = try authPdf(fz, pdf, password_z);
    return r.signedBy(cert) catch null;
}

pub fn freeSignatures(allocator: Allocator, items: []const Signature) void {
    for (items) |s| s.deinit(allocator);
    allocator.free(items);
}

/// As clicking its check box; only rendering changes
pub fn toggleLayer(self: *Document, index: usize) !void {
    {
        self.doc.lock(self.io);
        defer self.doc.unlock(self.io);
        const pdf = try self.needPdf();
        mupdf.call(mupdf.context(self.root_ctx), .pdf_toggle_layer_config_ui, .{ pdf, @as(c_int, @intCast(index)) }) catch return error.LayerFailed;
    }
    self.invalidateAllPages();
    self.notify(.all_pages);
}

/// Link the text in `rects` on page `index` to `target`, one link over each; one undo
/// step. An internal target goes to the top of its page.
pub fn addLinks(self: *Document, page_index: usize, rects: []const SelectionRect, target: LinkTarget) !void {
    if (rects.len == 0) return error.InvalidArgument;
    var buf: [32]u8 = undefined;
    const uri: [:0]const u8 = switch (target) {
        .external => |u| u,
        .internal => |t| try std.fmt.bufPrintSentinel(&buf, "#page={d}", .{t.page + 1}, 0),
    };
    try self.editStep("Add Link", false, error.LinkFailed, Edit.addLinks, .{ page_index, rects, uri });
    self.edited(page_index);
}

pub fn freeLinks(allocator: Allocator, links: []const PageLink) void {
    for (links) |lnk| switch (lnk.target) {
        .external => |uri| allocator.free(uri),
        .internal => {},
    };
    allocator.free(links);
}

/// Null if not loaded yet; reads nothing
pub fn cachedPageLinks(self: *const Document, page_index: usize) ?[]const PageLink {
    return if (page_index < self.page_links.len) self.page_links[page_index] else null;
}

pub fn getPageLinks(self: *Document, page_index: usize) []const PageLink {
    if (page_index >= self.page_links.len) return &.{};
    if (self.page_links[page_index]) |cached| return cached;
    // Cache failures too, so drawing doesn't retry every frame
    const links: []PageLink = self.read(self.root_ctx, Read.pageLinks, .{ self.allocator, page_index }) catch &.{};
    self.page_links[page_index] = links;
    return links;
}

/// False if the regexp doesn't compile
pub fn searchNeedleValid(self: *Document, needle_z: [:0]const u8, options: SearchOptions) bool {
    const fz = mupdf.context(self.root_ctx);
    const search = mupdf.call(fz, .fz_new_search, .{ needle_z.ptr, @as(mc.fz_search_options, @intCast(options.flags())) }) catch return false;
    mc.fz_drop_search(fz, search);
    return true;
}

/// One rectangle per line the match spans
fn searchMatch(allocator: Allocator, page_index: usize, m: *const mc.fz_search_match) Allocator.Error!SearchMatch {
    const quads = m.quads[0..@intCast(m.num_quads)];
    const more = try allocator.alloc(SelectionRect, quads.len - 1);
    errdefer allocator.free(more);
    for (quads[1..], more) |q, *r| r.* = as(SelectionRect, mc.fz_rect_from_quad(q.quad));
    // Context is optional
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

/// Appends matches to `out`
pub fn searchPage(
    self: *Document,
    allocator: Allocator,
    page_index: usize,
    needle_z: [:0]const u8,
    options: SearchOptions,
    out: *std.ArrayList(SearchMatch),
) !void {
    if (needle_z.len == 0) return;
    // Use a temporary stext if uncached, so searching doesn't evict the hovered page
    const cached = self.cachedStext(page_index);
    const stext = cached orelse self.newStext(page_index, false) orelse return error.SearchFailed;
    defer if (cached == null) mupdf.dropStext(self.root_ctx, stext);
    return self.searchStext(allocator, stext, page_index, needle_z, options, out);
}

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
    // fz_feed_search takes ownership of a reference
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

pub fn imageAt(self: *Document, page_index: usize, x_pt: f32, y_pt: f32) bool {
    const stext = self.stextFor(page_index) orelse return false;
    return mupdf.imageAt(stext, .{ .x = x_pt, .y = y_pt }) != null;
}

/// Topmost image at the point: embedded JPEGs as is, else full-resolution PNG. Caller
/// frees `bytes`.
pub fn extractImage(self: *Document, allocator: Allocator, page_index: usize, x_pt: f32, y_pt: f32) !ExtractedImage {
    const stext = self.stextFor(page_index) orelse return error.NoImage;
    const image = mupdf.imageAt(stext, .{ .x = x_pt, .y = y_pt }) orelse return error.NoImage;
    if (mupdf.embeddedJpeg(self.root_ctx, image)) |jpeg| return .{ .bytes = try allocator.dupe(u8, jpeg), .format = .jpeg };
    const png = (mupdf.call(mupdf.context(self.root_ctx), .fz_new_buffer_from_image_as_png, .{ image, mc.fz_default_color_params }) catch null) orelse return error.NoImage;
    return .{ .bytes = try mupdf.takeBuffer(self.root_ctx.fz, allocator, png), .format = .png };
}

/// Deduplicated, since subsets of one font often share it; empty if not a PDF. Caller
/// frees.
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

/// "Optimized" for the web
pub fn isLinearized(self: *Document) bool {
    const pdf = self.doc.pdf(self.root_ctx.fz) orelse return false;
    return mc.pdf_doc_was_linearized(mupdf.context(self.root_ctx), pdf) != 0;
}

/// Never run by this viewer
pub fn hasJavaScript(self: *Document) bool {
    return self.read(self.root_ctx, Read.hasJavaScript, .{}) catch false;
}

/// Whether the point is on a line of text, where a drag selects
pub fn textAt(self: *Document, page_index: usize, x_pt: f32, y_pt: f32) bool {
    const stext = self.stextFor(page_index) orelse return false;
    return mupdf.lineAt(stext, .{ .x = x_pt, .y = y_pt }) != null;
}

/// Null unless the page text is already cached, so it never waits on a render
pub fn cachedContentAt(self: *Document, page_index: usize, x_pt: f32, y_pt: f32) ?enum { text, image, none } {
    const stext = self.cachedStext(page_index) orelse return null;
    const p: mupdf.Point = .{ .x = x_pt, .y = y_pt };
    return if (mupdf.lineAt(stext, p) != null) .text else if (mupdf.imageAt(stext, p) != null) .image else .none;
}

/// Cache page text for `cachedContentAt` only if the display list exists; returns
/// whether the text is cached
pub fn readTextIfDrawn(self: *Document, page_index: usize) bool {
    if (self.cachedStext(page_index) != null) return true;
    return self.display_lists.has(page_index) and self.stextFor(page_index) != null;
}

pub const SnapMode = mupdf.SelectMode;

/// Widen `a`..`b` in place to whole words or lines
pub fn snapSelection(self: *Document, page_index: usize, a: *geometry.PointPt, b: *geometry.PointPt, mode: SnapMode) void {
    const stext = self.stextFor(page_index) orelse return;
    mupdf.snapSelection(self.root_ctx, stext, @ptrCast(a), @ptrCast(b), mode);
}

/// Text in reading order between the points, or within the box they span
pub const SelectionShape = enum { flow, block };

/// In PDF points. Caller frees.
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

/// UTF-8 text of a selection in PDF points. Caller frees.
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
    return mupdf.takeString(self.root_ctx.fz, allocator, text);
}

pub const Table = Tables.Table;

/// Ruled tables on the page, as MuPDF finds them unasked; free with `Table.freeAll`
pub fn tablesOn(self: *Document, allocator: Allocator, page_index: usize) Allocator.Error![]Table {
    const stext = self.tableText(page_index, true) orelse return allocator.alloc(Table, 0);
    defer mupdf.dropStext(self.root_ctx, stext);
    return Tables.collect(allocator, stext.*.first_block);
}

/// The table in `area`, ruled or not, as an Alt+drag box spans it; null if MuPDF finds none,
/// or only prose split at its spaces
pub fn tableIn(self: *Document, allocator: Allocator, page_index: usize, area: SelectionRect) Allocator.Error!?Table {
    const stext = self.tableText(page_index, false) orelse return null;
    defer mupdf.dropStext(self.root_ctx, stext);
    const fz = mupdf.context(self.root_ctx);
    var hunt: mc.fz_table_hunt_options = undefined;
    mc.fz_init_table_hunt_options(fz, &hunt);
    _ = mupdf.call(fz, .fz_find_table_within_bounds, .{ stext, as(mupdf.Rect, area), &hunt }) catch return null;
    const tables = try Tables.collect(allocator, stext.*.first_block);
    defer allocator.free(tables);
    // The one most inside the area
    var best: ?usize = null;
    var best_overlap: f32 = 0;
    for (tables, 0..) |t, i| {
        if (t.tight) continue;
        const b = t.bounds;
        const overlap = @max(0, @min(b.x1, area.x1) - @max(b.x0, area.x0)) * @max(0, @min(b.y1, area.y1) - @max(b.y0, area.y0));
        if (overlap > best_overlap) {
            best = i;
            best_overlap = overlap;
        }
    }
    for (tables, 0..) |t, i| if (i != best) t.deinit(allocator);
    return if (best) |i| tables[i] else null;
}

/// Page text with its lines and boxes, which tables are found by; caller drops it
fn tableText(self: *Document, page_index: usize, hunt: bool) ?*mc.fz_stext_page {
    if (page_index >= self.pageCount()) return null;
    const dl = self.acquireDisplayList(self.root_ctx, page_index) orelse return null;
    defer mupdf.dropDisplayList(self.root_ctx, dl);
    const fz = mupdf.context(self.root_ctx);
    var opts: mc.fz_stext_options = undefined;
    mc.fz_init_stext_options(fz, &opts);
    opts.flags |= mc.FZ_STEXT_COLLECT_VECTORS;
    if (hunt) opts.flags |= mc.FZ_STEXT_TABLE_HUNT;
    return mupdf.call(fz, .fz_new_stext_page_from_display_list, .{ dl, &opts }) catch null;
}

/// Enough to be unique in a book
const PLACE_WORDS = 6;

/// First words from `y_pt` down, single-spaced with hyphenated words rejoined, to find the
/// place again after relayout; null if fewer than three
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
        // Soft hyphens mark line-break hyphenation in books
        const soft_hyphen = "\u{AD}";
        joined = std.mem.endsWith(u8, word, soft_hyphen) and it.index < text.len and text[it.index] == '\n';
        out.appendSlice(allocator, word[0 .. word.len - if (joined) soft_hyphen.len else 0]) catch return null;
    }
    if (n < 3) return null;
    return out.toOwnedSliceSentinel(allocator, 0) catch null;
}

/// `findNear` range: the larger of a page count and a fraction of the document
const PLACE_RADIUS = .{ .pages = 20, .divisor = 16 };

/// Match for `wordsFrom` output on the page nearest `near`. Search doesn't cross pages, so
/// shorter prefixes (down to two words) are tried too. No context.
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
        // `near`, then alternately after and before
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
                    first.context = null; // Freed with the rest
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

/// A line of page text, or a paragraph of them, styled as its first character
pub const TextLine = struct {
    rect: SelectionRect,
    /// Baseline origin of the first character
    origin: geometry.PointPt,
    /// The last line's baseline
    last_y: f32,
    size: f32,
    color: [3]f32,
    family: FreeTextFont,
    bold: bool = false,
    italic: bool = false,
    /// A paragraph's lines are joined with spaces, words hyphenated over them rejoined
    text: [:0]u8,
    /// How a paragraph of more than one line wraps
    wrap: ?Wrap = null,
    /// Laid over the page unseen by Recognize Text: retyped there, unseen still, to put
    /// right what it misread
    recognized: bool = false,

    /// From the first line's baseline to the last's x-height, which neighbouring lines
    /// don't reach, so erasing text there removes only these lines
    /// From one baseline to the next, in ems: a paragraph's pitch over its size, else as
    /// retyped lines are
    pub fn spacing(self: TextLine) f32 {
        return if (self.wrap) |w| w.pitch / self.size else RETYPED_LINE_EM;
    }

    pub fn band(self: TextLine) SelectionRect {
        return .{
            .x0 = self.rect.x0,
            .y0 = self.origin.y - self.size * 0.45,
            .x1 = self.rect.x1,
            .y1 = self.last_y - self.size * 0.15,
        };
    }

    pub fn deinit(self: TextLine, allocator: Allocator) void {
        allocator.free(self.text);
    }
};

pub const RETYPED_LINE_EM = Edit.RETYPED_LINE_EM;

/// A family of fonts for retyped text
pub const FontFamily = union(enum) {
    /// The standard fonts'
    standard: FreeTextFont,
    /// A family of the line's fonts, or installed, by name
    named: []const u8,
    /// The family of the document's font of this id, as `documentFonts` lists them:
    /// in the document's own fonts of it
    document: i32,
};

/// How a character of retyped text is to look; null keeps what the character, or the
/// one it follows, has
pub const CharStyle = struct {
    /// In a font of this family, else in its own
    family: ?FontFamily = null,
    size: ?f32 = null,
    color: ?[3]f32 = null,
    bold: ?bool = null,
    italic: ?bool = null,
    underline: ?bool = null,
    strikethrough: ?bool = null,
    /// Its background colour; null within for none
    highlight: ??[3]f32 = null,
};

/// A font's style, as the standard fonts tell apart
const TextStyle = struct {
    family: FreeTextFont,
    bold: bool,
    italic: bool,

    fn of(fz: *mupdf.Context, font: *mc.fz_font) TextStyle {
        const style: mupdf.Base14.Style = .of(fz, font, null);
        return .{ .family = @fromBackingInt(@intCast(@backingInt(style.family))), .bold = style.bold, .italic = style.italic };
    }
};

/// Horizontal text line at the point, unless unseen and not laid by Recognize Text: in
/// its font, as other tools lay text over scans, it would show as boxes. Caller frees
/// with `deinit`.
pub fn lineAt(self: *Document, allocator: Allocator, page_index: usize, x_pt: f32, y_pt: f32) ?TextLine {
    const stext = self.stextFor(page_index) orelse return null;
    const line = mupdf.lineAt(stext, .{ .x = x_pt, .y = y_pt }) orelse return null;
    // Only horizontal left-to-right text can be retyped in place
    const first: *const mupdf.StextChar = line.first_char orelse return null;
    if (line.wmode != 0 or line.dir.x < 0.99) return null;
    const recognized = first.flags & (mc.FZ_STEXT_FILLED | mc.FZ_STEXT_STROKED) == 0;
    if (recognized and !(self.hasTextLayerIn(page_index, as(SelectionRect, line.bbox)) catch false)) return null;
    const text = mupdf.lineText(allocator, line) catch return null;
    defer allocator.free(text);
    const style: TextStyle = .of(mupdf.context(self.root_ctx), first.font);
    return .{
        .rect = as(SelectionRect, line.bbox),
        .origin = as(geometry.PointPt, first.origin),
        .last_y = first.origin.y,
        .size = first.size,
        .color = .{
            @as(f32, @floatFromInt((first.argb >> 16) & 0xff)) / 255.0,
            @as(f32, @floatFromInt((first.argb >> 8) & 0xff)) / 255.0,
            @as(f32, @floatFromInt(first.argb & 0xff)) / 255.0,
        },
        // Its font has no letters to show while typing
        .family = if (recognized) .sans else style.family,
        .bold = !recognized and style.bold,
        .italic = !recognized and style.italic,
        .text = allocator.dupeSentinel(u8, std.mem.trimEnd(u8, text, " \t"), 0) catch return null,
        .recognized = recognized,
    };
}

/// How a paragraph's lines wrap, on the page as shown, y down
pub const Wrap = struct {
    /// Where lines start, but for the first of each paragraph, which starts at the
    /// origin, indented or not
    left: f32,
    /// Where lines end
    right: f32,
    /// From one baseline to the next
    pitch: f32,
    alignment: Alignment,

    pub const Alignment = enum { left, center, right, justify };

    /// How the horizontal lines of `block`, one under another, are set; null if fewer
    /// than two, or not so
    fn of(block: *const mc.fz_stext_block, size: f32) ?Wrap {
        var first: ?Edges = null;
        var last: Edges = undefined;
        var n: usize = 0;
        // Where lines after the first start, and where any starts and ends
        var left = std.math.inf(f32);
        var any_left = std.math.inf(f32);
        var right = -std.math.inf(f32);
        var rows: Rows = .{ .line = block.u.t.first_line, .size = size };
        while (rows.next()) |row| {
            const ln = row orelse return null;
            if (n > 0 and ln.base < last.base + size * 0.5) return null;
            if (first == null) first = ln else left = @min(left, ln.start);
            any_left = @min(any_left, ln.start);
            right = @max(right, ln.end);
            last = ln;
            n += 1;
        }
        if (n < 2) return null;
        const f = first.?;
        // Lines line up within a third of an em
        const tol = @max(1, size * 0.3);
        var flush_left = n >= 3 or @abs(f.start - left) <= tol;
        var flush_right = true;
        var full = true;
        var centred = true;
        const middle = (any_left + right) / 2;
        rows = .{ .line = block.u.t.first_line, .size = size };
        var i: usize = 0;
        while (rows.next()) |row| : (i += 1) {
            const ln = row.?;
            if (i > 0 and @abs(ln.start - left) > tol) flush_left = false;
            if (@abs(ln.end - right) > tol) {
                flush_right = false;
                if (i + 1 < n) full = false;
            }
            if (@abs((ln.start + ln.end) / 2 - middle) > tol) centred = false;
        }
        const alignment: Alignment = if (flush_left and full and n >= 3)
            .justify
        else if (flush_left)
            .left
        else if (flush_right)
            .right
        else if (centred)
            .center
        else
            .left;
        return .{
            .left = if (alignment == .left or alignment == .justify) left else any_left,
            .right = right,
            .pitch = (last.base - f.base) / @as(f32, @floatFromInt(n - 1)),
            .alignment = alignment,
        };
    }

    /// Where a horizontal line starts and its last letter ends, and its baseline
    const Edges = struct { start: f32, end: f32, base: f32 };

    /// The lines as the page shows them: MuPDF splits a justified line's widely spaced
    /// words into lines of their own, on the same baseline
    const Rows = struct {
        line: ?*const mc.fz_stext_line,
        size: f32,

        /// The next row's edges, null within if not horizontal
        fn next(self: *Rows) ??Edges {
            const l = self.line orelse return null;
            var row = edges(l) orelse return @as(?Edges, null);
            self.line = l.next;
            while (self.line) |more| {
                const e = edges(more) orelse break;
                if (!sameRow(row.base, e.base, self.size)) break;
                row.end = @max(row.end, e.end);
                self.line = more.next;
            }
            return row;
        }
    };

    fn edges(line: *const mc.fz_stext_line) ?Edges {
        if (line.wmode != 0 or line.dir.x < 0.99) return null;
        const first: *const mc.fz_stext_char = line.first_char orelse return null;
        var end = first.origin.x;
        var ch: ?*const mc.fz_stext_char = first;
        while (ch) |c| : (ch = c.next) {
            if (!FontMap.isSpace(std.math.cast(u21, c.c) orelse 0)) end = @max(end, mc.fz_rect_from_quad(c.quad).x1);
        }
        return .{ .start = first.origin.x, .end = end, .base = first.origin.y };
    }
};

/// The paragraph at the point: the line there, with the lines of its text block if
/// they are set one under another, which wrap as they did. Caller frees with `deinit`.
pub fn paragraphAt(self: *Document, allocator: Allocator, page_index: usize, x_pt: f32, y_pt: f32) ?TextLine {
    var line = self.lineAt(allocator, page_index, x_pt, y_pt) orelse return null;
    // Recognized lines are retyped one at a time
    if (line.recognized) return line;
    const stext = self.stextFor(page_index) orelse return line;
    const hit = mupdf.textAt(stext, .{ .x = x_pt, .y = y_pt }) orelse return line;
    const wrap = Wrap.of(hit.block, line.size) orelse return line;
    // From the first line on
    const first = hit.block.u.t.first_line.*.first_char orelse return line;
    var last_line: *const mc.fz_stext_line = hit.block.u.t.first_line;
    while (last_line.next) |l| last_line = l;
    const origin = as(geometry.PointPt, first.*.origin);
    const fz = mupdf.context(self.root_ctx);
    var chars: std.ArrayList(Edit.LineChar) = .empty;
    defer {
        for (chars.items) |ch| mc.fz_drop_font(fz, ch.font);
        chars.deinit(self.allocator);
    }
    self.lineChars(page_index, origin, true, &chars, null) catch return line;
    if (chars.items.len == 0) return line;
    const joined = joinLines(allocator, chars.items) catch return line;
    allocator.free(joined.at);
    line.deinit(allocator);
    const lead = chars.items[0];
    const style: TextStyle = .of(fz, lead.font);
    line = .{
        .rect = as(SelectionRect, hit.block.bbox),
        .origin = origin,
        .last_y = last_line.first_char.*.origin.y,
        .size = lead.size,
        .color = lead.rgb,
        .family = style.family,
        .bold = style.bold,
        .italic = style.italic,
        .text = joined.text,
        .wrap = wrap,
    };
    return line;
}

/// The text of `chars`, its lines joined with a space, or with none after a hyphen
/// breaking a word, and trailing spaces left out; and where each character is in it,
/// counted in characters, null for those left out
fn joinLines(allocator: Allocator, chars: []const Edit.LineChar) Allocator.Error!struct { text: [:0]u8, at: []?usize } {
    const at = try allocator.alloc(?usize, chars.len);
    errdefer allocator.free(at);
    @memset(at, null);
    var text: std.ArrayList(u8) = .empty;
    errdefer text.deinit(allocator);
    // Characters in the text, and the last of `chars` put there
    var count: usize = 0;
    var prev: ?usize = null;
    for (chars, 0..) |ch, i| {
        if (prev) |p| if (ch.line != chars[p].line) {
            const c = chars[p].char;
            // A list item starts a paragraph of its own
            var head: [8]u21 = undefined;
            var n_head: usize = 0;
            while (n_head < head.len and i + n_head < chars.len and chars[i + n_head].line == ch.line) : (n_head += 1) head[n_head] = chars[i + n_head].char;
            if (lists.marker(head[0..n_head]) != null) {
                if (FontMap.isSpace(c)) {
                    text.items.len -= std.unicode.utf8CodepointSequenceLength(c) catch 1;
                    at[p] = null;
                    count -= 1;
                }
                try text.append(allocator, '\n');
                count += 1;
            } else {
                const soft = c == 0xAD;
                const hyphen = c == '-' and p > 0 and isLetter(chars[p - 1].char) and isLetter(ch.char) and !(ch.char < 128 and std.ascii.isUpper(@intCast(ch.char)));
                if (soft or hyphen) {
                    text.items.len -= std.unicode.utf8CodepointSequenceLength(c) catch 1;
                    at[p] = null;
                    count -= 1;
                } else if (!FontMap.isSpace(c)) {
                    try text.append(allocator, ' ');
                    count += 1;
                }
            }
        };
        var buf: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(ch.char, &buf) catch std.unicode.utf8Encode(std.unicode.replacement_character, &buf) catch unreachable;
        try text.appendSlice(allocator, buf[0..n]);
        at[i] = count;
        count += 1;
        prev = i;
    }
    // Trailing spaces
    var i = chars.len;
    while (i > 0 and at[i - 1] != null and FontMap.isSpace(chars[i - 1].char)) {
        i -= 1;
        at[i] = null;
        text.items.len -= std.unicode.utf8CodepointSequenceLength(chars[i].char) catch 1;
    }
    return .{ .text = try text.toOwnedSliceSentinel(allocator, 0), .at = at };
}

/// Whether baselines `a` and `b` of text `size` points are one line's
fn sameRow(a: f32, b: f32, size: f32) bool {
    return @abs(a - b) < size * 0.2;
}

fn isLetter(char: u21) bool {
    return if (char < 128) std.ascii.isAlphabetic(@intCast(char)) else !FontMap.isSpace(char);
}

/// A run of a page line in one font, size, case, colour and decoration
pub const LineFont = struct {
    /// Its first character's index in `TextLine.text`, counted in characters
    start: usize,
    /// The font's PostScript name, without a subset's prefix
    name: [:0]u8,
    /// Its family's name, as people know it; see `DocFonts.displayFamily`
    family_name: [:0]u8,
    /// Its font's id among `documentFonts`, 0 if none
    id: i32 = 0,
    /// If it has no id, its embedded program if text layout reads it; else
    /// `documentFontFile` gives its program
    file: ?[]u8,
    /// Its size over the line's first character's
    scale: f32,
    family: FreeTextFont,
    bold: bool,
    italic: bool,
    /// Capitals drawn as small capitals
    small_caps: bool,
    size: f32 = 0,
    color: [3]f32 = .{ 0, 0, 0 },
    /// Lines drawn under or through it, and its background, as MuPDF finds them
    underline: bool = false,
    strikethrough: bool = false,
    highlight: ?[3]f32 = null,

    pub fn deinitAll(runs: []const LineFont, allocator: Allocator) void {
        for (runs) |r| {
            allocator.free(r.name);
            allocator.free(r.family_name);
            if (r.file) |f| allocator.free(f);
        }
        allocator.free(runs);
    }
};

/// The runs of `line`'s text, each in one font, size, case, colour and decoration; free with
/// `LineFont.deinitAll`
pub fn lineFonts(self: *Document, allocator: Allocator, page_index: usize, line: TextLine) ?[]LineFont {
    const fz = mupdf.context(self.root_ctx);
    var chars: std.ArrayList(Edit.LineChar) = .empty;
    defer {
        for (chars.items) |ch| mc.fz_drop_font(fz, ch.font);
        chars.deinit(self.allocator);
    }
    self.lineChars(page_index, line.origin, line.wrap != null, &chars, null) catch return null;
    const joined = joinLines(self.allocator, chars.items) catch return null;
    defer self.allocator.free(joined.text);
    defer self.allocator.free(joined.at);
    self.doc.lock(self.io);
    defer self.doc.unlock(self.io);
    return lineRuns(fz, allocator, chars.items, joined.at, self.docFonts() catch null) catch null;
}

/// The document's fonts, as `DocFonts.list` finds them, listed again after a change; none
/// if not a PDF. Requires the document lock.
fn docFonts(self: *Document) DocFonts.Error!*DocFonts {
    if (self.doc_fonts) |*f| {
        if (self.doc_fonts_at == self.content_changes) return f;
        self.dropFonts();
    }
    self.doc_fonts = if (self.needPdf()) |pdf| try DocFonts.list(mupdf.context(self.root_ctx), pdf, self.allocator) else |_| .{};
    self.doc_fonts_at = self.content_changes;
    return &self.doc_fonts.?;
}

/// Requires the document lock
fn dropFonts(self: *Document) void {
    if (self.doc_fonts) |*f| f.deinit(mupdf.context(self.root_ctx), self.allocator);
    self.doc_fonts = null;
}

/// A font the document's pages draw text in
pub const DocumentFont = struct {
    /// Its PDF font object's number, to set text in with `FontFamily.document`
    id: i32,
    /// Its PostScript name, without a subset's prefix
    name: [:0]u8,
    /// Its family, as people know it: "Times" for Times-Roman and its clones, say
    family_name: [:0]u8,
    family: FreeTextFont,
    bold: bool,
    italic: bool,
    /// Whether `documentFontFile` may have its program
    has_file: bool,
    /// That program, if asked for and there is one
    file: ?[]u8 = null,

    fn deinit(f: DocumentFont, allocator: Allocator) void {
        allocator.free(f.name);
        allocator.free(f.family_name);
        if (f.file) |bytes| allocator.free(bytes);
    }

    pub fn deinitAll(list: []const DocumentFont, allocator: Allocator) void {
        for (list) |f| f.deinit(allocator);
        allocator.free(list);
    }
};

/// A family of the document's fonts, by name whatever its case
pub const DocumentFamily = struct {
    /// As people know it, as its first face names it
    name: [:0]const u8,
    /// The standard family closest to it
    family: FreeTextFont,
    /// Its fonts, a regular face first if it has one, which text set in it takes
    faces: []const DocumentFont,

    /// `faces`' families, in the order they first come; reorders `faces`, which the
    /// families' are slices of, so each family's are together
    pub fn group(allocator: Allocator, faces: []DocumentFont) Allocator.Error![]DocumentFamily {
        const order = try allocator.alloc(DocumentFont, faces.len);
        defer allocator.free(order);
        const taken = try allocator.alloc(bool, faces.len);
        defer allocator.free(taken);
        @memset(taken, false);
        var families: std.ArrayList(DocumentFamily) = .empty;
        errdefer families.deinit(allocator);
        var n: usize = 0;
        for (faces, 0..) |first, i| {
            if (taken[i]) continue;
            const start = n;
            var regular: ?usize = null;
            for (faces[i..], taken[i..]) |f, *t| {
                if (t.* or !std.ascii.eqlIgnoreCase(f.family_name, first.family_name)) continue;
                t.* = true;
                if (regular == null and !f.bold and !f.italic) regular = n;
                order[n] = f;
                n += 1;
            }
            // The regular face first, the others in the order they come
            if (regular) |r| std.mem.rotate(DocumentFont, order[start .. r + 1], r - start);
            try families.append(allocator, .{ .name = order[start].family_name, .family = first.family, .faces = faces[start..n] });
        }
        @memcpy(faces, order);
        return families.toOwnedSlice(allocator);
    }
};

/// The document's font families, as `DocumentFamily.group` gives them, of `documentFonts`
pub const DocumentFamilies = struct {
    /// The families' faces, each family's together
    fonts: []DocumentFont = &.{},
    list: []DocumentFamily = &.{},

    pub fn deinit(self: DocumentFamilies, allocator: Allocator) void {
        DocumentFont.deinitAll(self.fonts, allocator);
        allocator.free(self.list);
    }
};

/// The families of the fonts `documentFonts` gives, in the order the pages first use them
pub fn documentFamilies(self: *Document, allocator: Allocator, with_files: bool) !DocumentFamilies {
    const all = try self.documentFonts(allocator, with_files);
    errdefer DocumentFont.deinitAll(all, allocator);
    return .{ .fonts = all, .list = try DocumentFamily.group(allocator, all) };
}

/// The fonts the document's pages draw text in, one for each of its font objects, in the
/// order the pages first use them; not Type 3 or symbol fonts; with their programs
/// `documentFontFile` gives, if `with_files`. Free with `DocumentFont.deinitAll`.
pub fn documentFonts(self: *Document, allocator: Allocator, with_files: bool) ![]DocumentFont {
    const fz = mupdf.context(self.root_ctx);
    self.doc.lock(self.io);
    defer self.doc.unlock(self.io);
    const list = try self.docFonts();
    var out: std.ArrayList(DocumentFont) = .empty;
    errdefer {
        for (out.items) |f| f.deinit(allocator);
        out.deinit(allocator);
    }
    try out.ensureTotalCapacity(allocator, list.faces.items.len);
    for (list.faces.items) |*f| {
        const name_z = try allocator.dupeSentinel(u8, f.name, 0);
        errdefer allocator.free(name_z);
        const family_z = try allocator.dupeSentinel(u8, f.family_name, 0);
        errdefer allocator.free(family_z);
        const has_file = DocFonts.hasProgram(fz, f);
        const file = if (with_files and has_file) try self.fontProgram(allocator, list, f) else null;
        errdefer if (file) |bytes| allocator.free(bytes);
        out.appendAssumeCapacity(.{
            .id = f.id,
            .name = name_z,
            .family_name = family_z,
            .family = @fromBackingInt(@intCast(@backingInt(f.family))),
            .bold = f.bold,
            .italic = f.italic,
            .has_file = has_file,
            .file = file,
        });
    }
    return out.toOwnedSlice(allocator);
}

/// The program of the document's font `id` as text layout reads it, TrueType or OpenType,
/// as `DocFonts.program` gives it; null if it embeds none, or no such font. Caller frees.
pub fn documentFontFile(self: *Document, allocator: Allocator, id: i32) ?[]u8 {
    self.doc.lock(self.io);
    defer self.doc.unlock(self.io);
    const list = self.docFonts() catch return null;
    const face = list.byId(id) orelse return null;
    return self.fontProgram(allocator, list, face) catch null;
}

/// A copy of `face`'s program, of `list`'s, as `DocFonts.program` gives it; null if none
/// or it can't be read. Requires the document lock.
fn fontProgram(self: *Document, allocator: Allocator, list: *DocFonts, face: *const DocFonts.Face) Allocator.Error!?[]u8 {
    const pdf = self.needPdf() catch return null;
    const bytes = list.program(mupdf.context(self.root_ctx), pdf, self.allocator, face) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    } orelse return null;
    return try allocator.dupe(u8, bytes);
}

/// `at` gives where each of `chars` is in the text, null if left out
fn lineRuns(fz: *mupdf.Context, allocator: Allocator, chars: []const Edit.LineChar, at: []const ?usize, doc_fonts: ?*const DocFonts) Allocator.Error![]LineFont {
    var runs: std.ArrayList(LineFont) = .empty;
    errdefer {
        for (runs.items) |r| {
            allocator.free(r.name);
            allocator.free(r.family_name);
            if (r.file) |f| allocator.free(f);
        }
        runs.deinit(allocator);
    }
    if (chars.len == 0) return &.{};
    // The run's first character, in `chars`
    var first: usize = 0;
    for (chars, at, 0..) |ch, where, i| {
        const start = where orelse continue;
        // Drawn with another glyph than the font's own for it: small capitals, as a rule
        const plain = mupdf.call(fz, .fz_encode_character, .{ ch.font, @as(c_int, ch.char) }) catch 0;
        const small_caps = ch.gid > 0 and plain > 0 and plain != ch.gid and std.ascii.isUpper(std.math.cast(u8, ch.char) orelse 0);
        if (runs.items.len > 0) {
            const last = runs.items[runs.items.len - 1];
            if (chars[first].font == ch.font and chars[first].size == ch.size and last.small_caps == small_caps and
                std.mem.eql(f32, &last.color, &ch.rgb) and last.underline == ch.underline and
                last.strikethrough == ch.strikethrough and std.meta.eql(last.highlight, ch.highlight)) continue;
        }
        first = i;
        const style: mupdf.Base14.Style = .of(fz, ch.font, null);
        try runs.ensureUnusedCapacity(allocator, 1);
        const name = try allocator.dupeSentinel(u8, mupdf.withoutSubsetPrefix(std.mem.span(mc.fz_font_name(fz, ch.font))), 0);
        errdefer allocator.free(name);
        const face = if (doc_fonts) |d| d.of(fz, ch.font) else null;
        const family_name = if (face) |f|
            try allocator.dupeSentinel(u8, f.family_name, 0)
        else
            try DocFonts.displayFamily(allocator, name, mupdf.withoutSubsetPrefix(std.mem.span(mc.tpz_font_family(ch.font))));
        errdefer allocator.free(family_name);
        // A document face's program is `documentFontFile`'s; else its own, if text layout
        // reads it
        const file = if (face != null) null else if (DocFonts.sfntProgram(fz, ch.font)) |f| try allocator.dupe(u8, f) else null;
        runs.appendAssumeCapacity(.{
            .start = start,
            .name = name,
            .family_name = family_name,
            .id = if (face) |f| f.id else 0,
            .file = file,
            .scale = if (chars[0].size > 0) ch.size / chars[0].size else 1,
            .family = @fromBackingInt(@intCast(@backingInt(style.family))),
            .bold = style.bold,
            .italic = style.italic,
            .small_caps = small_caps,
            .size = ch.size,
            .color = ch.rgb,
            .underline = ch.underline,
            .strikethrough = ch.strikethrough,
            .highlight = ch.highlight,
        });
    }
    return runs.toOwnedSlice(allocator);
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

/// Password-protected or restricted
pub fn isEncrypted(self: *Document) bool {
    if (!self.is_pdf) return false;
    var buf: [128]u8 = undefined;
    const method = self.metadata("encryption", &buf) orelse return false;
    return !std.mem.eql(u8, method, "None");
}

pub fn hasUnsavedChanges(self: *Document) bool {
    self.doc.lock(self.io);
    defer self.doc.unlock(self.io);
    const pdf = self.doc.pdf(self.root_ctx.fz) orelse return false;
    return mc.pdf_has_unsaved_changes(mupdf.context(self.root_ctx), pdf) != 0;
}

/// Has a signature field that is signed
pub fn isSigned(self: *Document) bool {
    return self.read(self.root_ctx, Read.isSigned, .{}) catch false;
}

pub fn canSaveIncrementally(self: *Document) bool {
    self.doc.lock(self.io);
    defer self.doc.unlock(self.io);
    const pdf = self.doc.pdf(self.root_ctx.fz) orelse return false;
    return (mupdf.call(mupdf.context(self.root_ctx), .pdf_can_be_saved_incrementally, .{pdf}) catch 0) != 0;
}

fn dropCachedAnnots(self: *Document, page_index: usize) void {
    if (page_index >= self.page_annots.len) return;
    if (self.page_annots[page_index]) |annots| freePageAnnots(self.allocator, annots);
    self.page_annots[page_index] = null;
}

/// From the display list, cached LRU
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

/// Caller drops it. With `cache_dl`, builds and caches the display list; otherwise
/// reuses a cached one or reads the text without images.
fn newStext(self: *Document, page_index: usize, cache_dl: bool) ?*mc.fz_stext_page {
    if (page_index >= self.pageCount()) return null;
    const dl = if (cache_dl) self.acquireDisplayList(self.root_ctx, page_index) else self.display_lists.get(self.root_ctx, page_index) orelse
        return self.read(self.root_ctx, Read.pageText, .{page_index}) catch null;
    defer if (dl) |d| mupdf.dropDisplayList(self.root_ctx, d);
    const opts: mc.fz_stext_options = .{ .flags = mc.FZ_STEXT_PRESERVE_IMAGES };
    return mupdf.call(mupdf.context(self.root_ctx), .fz_new_stext_page_from_display_list, .{ dl orelse return null, &opts }) catch null;
}

/// Null drops all pages
fn dropStext(self: *Document, page_index: ?usize) void {
    for (&self.stext_cache) |*e| if (e.*) |entry| if (page_index == null or entry.page_index == page_index.?) {
        mupdf.dropStext(self.root_ctx, entry.stext);
        e.* = null;
    };
}

/// Evict the page's cached display list, text and annotations
pub fn invalidatePage(self: *Document, page_index: usize) void {
    self.dropCachedAnnots(page_index);
    self.dropDrawing(page_index);
    self.dropLinks(page_index);
}

fn dropLinks(self: *Document, page_index: usize) void {
    if (page_index >= self.page_links.len) return;
    if (self.page_links[page_index]) |links| freeLinks(self.allocator, links);
    self.page_links[page_index] = null;
}

/// Evict the display list and the text recorded from it
fn dropDrawing(self: *Document, page_index: usize) void {
    self.dropStext(page_index);
    self.display_lists.drop(self.root_ctx, page_index);
}

/// Hide `annot` from rendering (null for none); affected pages need re-rendering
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

/// Evict all cached display lists, text and annotations
fn invalidateAllPages(self: *Document) void {
    for (0..self.page_annots.len) |i| self.dropCachedAnnots(i);
    for (0..self.page_links.len) |i| self.dropLinks(i);
    self.dropStext(null);
    self.display_lists.drop(self.root_ctx, null);
}

pub fn canUndo(self: *Document) bool {
    return self.undoState().current > 0;
}

pub fn canRedo(self: *Document) bool {
    const st = self.undoState();
    return st.current < st.steps;
}

/// `current` of `steps` applied
pub const UndoState = struct { current: c_int, steps: c_int };

pub fn undoState(self: *Document) UndoState {
    var st: UndoState = .{ .current = 0, .steps = 0 };
    self.doc.lock(self.io);
    defer self.doc.unlock(self.io);
    const pdf = self.doc.pdf(self.root_ctx.fz) orelse return st;
    st.current = mc.pdf_undoredo_state(mupdf.context(self.root_ctx), pdf, &st.steps);
    return st;
}

/// One page's content, any page's, or the pages themselves (count, order, size, rotation)
pub const Changed = union(enum) {
    page: usize,
    any,
    pages,
    outline,
    labels,
    /// The document's attachments, apart from pages
    attachments,

    fn join(a: Changed, b: Changed) Changed {
        // Nothing to reread
        if (a == .attachments) return b;
        if (b == .attachments) return a;
        if (a == .outline and b == .outline) return .outline;
        if (a == .labels and b == .labels) return .labels;
        // Refreshing pages also rereads the outline and labels
        if (a == .pages or b == .pages or a == .outline or b == .outline or a == .labels or b == .labels) return .pages;
        if (a == .page and b == .page and a.page == b.page) return a;
        return .any;
    }
};

const Step = struct {
    changed: Changed,
    /// As `page_map`, owned
    page_map: ?[]?usize = null,
    /// Rotated pages, owned
    turned: []usize = &.{},
};

/// On page changes, sizes and count are already updated and `page_map` is set
pub fn undo(self: *Document) !Changed {
    const step = self.stepAt(self.undoState().current - 1);
    // Inverse of the step's map
    const map: ?[]?usize = if (step.changed == .pages) invertPageMap(self.allocator, step.page_map, self.pageCount()) else null;
    return self.replay(step, map, false);
}

/// See `undo`
pub fn redo(self: *Document) !Changed {
    const step = self.stepAt(self.undoState().current);
    const map: ?[]?usize = if (step.page_map) |m| self.allocator.dupe(?usize, m) catch null else null;
    return self.replay(step, map, true);
}

/// Takes `map`
fn replay(self: *Document, step: Step, map: ?[]?usize, redo_it: bool) !Changed {
    self.withPdf(if (redo_it) error.RedoFailed else error.UndoFailed, undoStep, .{redo_it}) catch |e| {
        if (map) |m| self.allocator.free(m);
        return e;
    };
    self.undo_pos = self.undoState().current;
    self.has_text_layer = null;
    try self.invalidate(step.changed, map, step.turned);
    self.notifyStep(step.changed);
    return step.changed;
}

fn undoStep(fz: *mc.fz_context, pdf: *mc.pdf_document, redo_it: bool) mupdf.Error!void {
    if (redo_it) {
        if (mc.pdf_can_redo(fz, pdf) == 0) return mupdf.fail(fz, "Nothing to redo");
        try mupdf.call(fz, .pdf_redo, .{pdf});
    } else {
        if (mc.pdf_can_undo(fz, pdf) == 0) return mupdf.fail(fz, "Nothing to undo");
        try mupdf.call(fz, .pdf_undo, .{pdf});
    }
    mupdf.forgetAddedResources(fz, pdf);
}

fn recountPages(self: *Document) mupdf.Error!usize {
    self.doc.lock(self.io);
    defer self.doc.unlock(self.io);
    return @intCast(try mupdf.call(mupdf.context(self.root_ctx), .fz_count_pages, .{self.doc.fz}));
}

fn notifyStep(self: *Document, changed: Changed) void {
    switch (changed) {
        .page => |p| self.notify(.{ .pages = &.{p} }),
        .any => self.notify(.all_pages),
        .pages => self.notify(.layout),
        .outline => self.notify(.outline),
        .labels => self.notify(.labels),
        .attachments => self.notify(.attachments),
    }
}

fn stepAt(self: *const Document, step: c_int) Step {
    if (step < 0 or step >= self.steps.items.len) return .{ .changed = .any };
    return self.steps.items[@intCast(step)];
}

/// Inverse of `map` over `count` new pages; owned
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
        .labels => self.dropLabels(),
        .attachments => {},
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

/// Invalidate the page, record it on the undo step and notify
/// After an edit that may change any page
fn editedAll(self: *Document) void {
    self.invalidateAllPages();
    self.noteStep(.any, null, &.{});
    self.notify(.all_pages);
}

fn edited(self: *Document, page_index: usize) void {
    self.invalidatePage(page_index);
    self.noteStep(.{ .page = page_index }, null, &.{});
    self.notify(.{ .pages = &.{page_index} });
}

/// Record a change on its new or joined undo step; takes `page_map` and `turned`
fn noteStep(self: *Document, changed: Changed, page_map: ?[]?usize, turned: []usize) void {
    const pos = self.undoState().current;
    const joined = pos == self.undo_pos and pos > 0;
    self.undo_pos = pos;
    const n: usize = @intCast(pos);
    if (joined and self.steps.items.len >= n) {
        self.dropSteps(n);
        const last = &self.steps.items[n - 1];
        last.changed = last.changed.join(changed);
        // Merged changes make the page map unknown
        if (last.page_map) |m| self.allocator.free(m);
        last.page_map = null;
        self.allocator.free(last.turned);
        last.turned = &.{};
        freeStep(self.allocator, .{ .changed = changed, .page_map = page_map, .turned = turned });
        return;
    }
    // New step, discarding redoable ones
    const step: Step = .{ .changed = changed, .page_map = page_map, .turned = turned };
    if (n == 0) return freeStep(self.allocator, step);
    self.dropSteps(@min(self.steps.items.len, n - 1));
    while (self.steps.items.len + 1 < n) self.steps.append(self.allocator, .{ .changed = .any }) catch return freeStep(self.allocator, step);
    self.steps.append(self.allocator, step) catch freeStep(self.allocator, step);
}

fn dropSteps(self: *Document, keep: usize) void {
    if (keep >= self.steps.items.len) return;
    for (self.steps.items[keep..]) |step| freeStep(self.allocator, step);
    self.steps.shrinkRetainingCapacity(keep);
}

fn freeStep(allocator: Allocator, step: Step) void {
    if (step.page_map) |m| allocator.free(m);
    allocator.free(step.turned);
}

/// After a page change: recount, reread sizes, and remap or drop per-page caches. Takes
/// `map`.
fn refreshPages(self: *Document, map: ?[]?usize, turned: []const usize) Allocator.Error!void {
    self.setPageMap(map, turned);
    // The hidden annotation is shown again
    if (self.hidden_annot) |h| self.dropDrawing(h.page_index);
    self.hidden_annot = null;
    self.hideAnnot(null);

    const count: c_int = @intCast(self.recountPages() catch self.pageCount());
    const tables = blk: {
        self.doc.lock(self.io);
        defer self.doc.unlock(self.io);
        break :blk PageTables.load(self.allocator, self.reader(self.root_ctx), count, false, .reading);
    } catch |err| switch (err) {
        error.OutOfMemory => {
            self.invalidateAllPages();
            return error.OutOfMemory;
        },
        error.PageSizeFailed => unreachable,
    };
    self.remapCaches(tables.annots);
    // Dropped, since internal links target page numbers
    for (self.page_links) |maybe_links| if (maybe_links) |links| freeLinks(self.allocator, links);
    (PageTables{ .sizes = self.page_sizes, .links = self.page_links, .annots = self.page_annots }).free(self.allocator);
    self.page_sizes = tables.sizes;
    self.page_links = tables.links;
    self.page_annots = tables.annots;

    self.dropLabelsAndOutline();
}

/// Move cached display lists, text and annotations (into `annots`) per `render_map`;
/// drop the rest
fn remapCaches(self: *Document, annots: []?[]PageAnnot) void {
    const map: PageMap = .{ .map = self.render_map orelse return self.invalidateAllPages(), .count = annots.len };

    for (self.page_annots, 0..) |cached, from| if (cached) |list| {
        if (map.to(from)) |p| annots[p] = list else freePageAnnots(self.allocator, list);
    };
    @memset(self.page_annots, null);

    for (&self.stext_cache) |*e| if (e.*) |*entry| {
        if (map.to(entry.page_index)) |p| entry.page_index = p else {
            mupdf.dropStext(self.root_ctx, entry.stext);
            e.* = null;
        }
    };
    // Builds started for the old pages are not kept
    self.display_lists.remap(self.root_ctx, map);
}

/// Where `render_map` moves a page, if still among `count`
const PageMap = struct {
    map: []const ?usize,
    count: usize,

    pub fn to(m: PageMap, from: usize) ?usize {
        const p = (if (from < m.map.len) m.map[from] else null) orelse return null;
        return if (p < m.count) p else null;
    }
};

fn dropLabelsAndOutline(self: *Document) void {
    self.dropLabels();
    self.dropOutline();
}

fn dropLabels(self: *Document) void {
    if (self.page_labels) |labels| freePageLabels(self.allocator, labels);
    self.page_labels = null;
    self.page_labels_loaded = false;
}

fn dropOutline(self: *Document) void {
    if (self.outline) |items| freeOutline(self.allocator, items);
    self.outline = null;
}

/// How page labels count: 1, 2, 3; i, ii, iii; and so on. `none` is the prefix alone.
pub const NumberStyle = enum(u8) {
    decimal = 'D',
    roman_upper = 'R',
    roman_lower = 'r',
    letters_upper = 'A',
    letters_lower = 'a',
    none = 0,
};

/// A range of page labels, from `first_page` to the next range
pub const PageNumbering = struct {
    first_page: usize,
    style: NumberStyle,
    prefix: [:0]u8,
    /// Number of `first_page`
    start: u32,

    pub fn deinit(self: PageNumbering, allocator: Allocator) void {
        allocator.free(self.prefix);
    }
};

/// The range of page labels that page `index` falls in; null if none, or unreadable.
/// Free with `deinit`.
pub fn pageNumbering(self: *Document, allocator: Allocator, index: usize) ?PageNumbering {
    return self.read(self.root_ctx, Read.pageNumbering, .{ allocator, index }) catch null;
}

/// Label pages from `index` on as `prefix` and a number from `start` in `style`, until
/// the next range; one undo step
pub fn setPageNumbering(self: *Document, index: usize, style: NumberStyle, prefix: [:0]const u8, start: u32) !void {
    try self.editStep("Number Pages", false, error.LabelsFailed, Edit.setPageNumbering, .{ index, style, prefix, start });
    self.labelsChanged();
}

/// End the range of page labels that starts at `index`; one undo step
pub fn removePageNumbering(self: *Document, index: usize) !void {
    try self.editStep("Number Pages", false, error.LabelsFailed, Edit.removePageNumbering, .{index});
    self.labelsChanged();
}

fn labelsChanged(self: *Document) void {
    self.dropLabels();
    self.noteStep(.labels, null, &.{});
    self.notify(.labels);
}

/// One undo step; see `Edit.setOutline`. `items` may come from `getOutline`, which
/// this frees.
pub fn setOutline(self: *Document, items: []const OutlineItem) !void {
    try self.pagesStep("Edit Bookmarks", error.OutlineFailed, Edit.setOutline, .{items});
    self.dropOutline();
    self.noteStep(.outline, null, &.{});
    self.notify(.outline);
}

/// A bookmark at `y_pt` on `page`, placed by `bookmarks.insert`; returns its index
pub fn addBookmark(self: *Document, name: [:0]const u8, page: usize, y_pt: f32) !usize {
    const new = try bookmarks.insert(self.allocator, self.getOutline(), .{ .title = name, .page = page, .y_pt = y_pt, .depth = 0 });
    defer self.allocator.free(new);
    try self.setOutline(new);
    return bookmarks.inserted(new);
}

/// Bookmark `index` changed by `edit`; returns where it is now, null if `edit` can't apply
pub fn editBookmark(self: *Document, index: usize, edit: bookmarks.Edit) !?usize {
    const items = self.getOutline();
    const new = try bookmarks.apply(self.allocator, items, index, edit) orelse return null;
    defer self.allocator.free(new);
    const after = bookmarks.indexAfter(items, index, edit, new.len);
    try self.setOutline(new);
    return after;
}

/// Takes `map`
fn pagesChanged(self: *Document, map: ?[]?usize, turned: []const usize) Allocator.Error!void {
    const copy: ?[]?usize = if (map) |m| self.allocator.dupe(?usize, m) catch null else null;
    // Record rotated pages, or undo would reuse their stale renders
    if (self.allocator.dupe(usize, turned)) |t| {
        self.noteStep(.pages, map, t);
    } else |_| {
        if (map) |m| self.allocator.free(m);
        self.noteStep(.pages, null, &.{});
    }
    self.has_text_layer = null;
    try self.refreshPages(copy, turned);
    self.notify(.layout);
}

/// Owned
fn identityPageMap(self: *const Document, count: usize) ?[]?usize {
    const map = self.allocator.alloc(?usize, count) catch return null;
    for (map, 0..) |*to, i| to.* = i;
    return map;
}

/// Pages from `at` on shift by `by`; owned
fn shiftedPageMap(self: *const Document, at: usize, by: usize) ?[]?usize {
    const map = self.identityPageMap(self.pageCount()) orelse return null;
    for (map[at..]) |*to| to.* = to.*.? + by;
    return map;
}

/// Validated `pages` as c_int; caller frees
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

/// One undo step; pages left out are deleted, but at least one must stay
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

fn pageMask(self: *const Document, pages: []const usize) !std.DynamicBitSetUnmanaged {
    var mask = try std.DynamicBitSetUnmanaged.initEmpty(self.allocator, self.pageCount());
    for (pages) |p| if (p < self.pageCount()) mask.set(p);
    return mask;
}

/// One undo step; must not be all pages
pub fn deletePages(self: *Document, pages: []const usize) !void {
    var mask = try self.pageMask(pages);
    defer mask.deinit(self.allocator);
    var order: std.ArrayList(usize) = try .initCapacity(self.allocator, self.pageCount());
    defer order.deinit(self.allocator);
    var it = mask.iterator(.{ .kind = .unset });
    while (it.next()) |i| order.appendAssumeCapacity(i);
    try self.rearrangePages(order.items);
}

/// One undo step; `before` may be the page count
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

/// `degrees` is a clockwise multiple of 90. One undo step.
pub fn rotatePages(self: *Document, pages: []const usize, degrees: i32) !void {
    const idx = try self.pageIndices(pages);
    defer self.allocator.free(idx);
    try self.pagesStep("Rotate Pages", error.PagesFailed, Edit.rotatePages, .{ idx, degrees });
    try self.pagesChanged(self.identityPageMap(self.pageCount()), pages);
}

pub const Crop = struct {
    /// Points around the content; with `full`, inset from the page edges
    margin: f32 = 14,
    /// One box for all pages
    same_size: bool = false,
    /// Crop from the whole page instead of the content; zero margin removes the crop
    full: bool = false,
};

/// Crop to content as one undo step; blank pages are left alone
pub fn cropPages(self: *Document, pages: []const usize, crop: Crop) !void {
    const boxes = try self.allocator.alloc(?geometry.RectPt, if (crop.full) 0 else pages.len);
    defer self.allocator.free(boxes);
    for (boxes, pages[0..boxes.len]) |*box, p| box.* = try self.contentBox(p);
    try self.cropPagesTo(pages, boxes, crop);
}

/// `boxes` from `contentBox`, empty with `crop.full`. One undo step.
pub fn cropPagesTo(self: *Document, pages: []const usize, boxes: []const ?geometry.RectPt, crop: Crop) !void {
    const idx = try self.pageIndices(pages);
    defer self.allocator.free(idx);
    try self.pagesStep(if (crop.full and crop.margin == 0) "Restore Full Pages" else "Crop Pages", error.PagesFailed, Edit.cropPages, .{ idx, boxes, crop });
    try self.pagesChanged(self.identityPageMap(self.pageCount()), pages);
}

/// Owned
pub fn croppedPages(self: *Document, allocator: std.mem.Allocator) ![]bool {
    self.doc.lock(self.io);
    defer self.doc.unlock(self.io);
    const ed = try self.editor();
    const cropped = try allocator.alloc(bool, self.pageCount());
    errdefer allocator.free(cropped);
    for (cropped, 0..) |*is, i| is.* = ed.isCropped(i) catch return self.fail(error.PagesFailed);
    return cropped;
}

/// Content bounds in PDF space, ignoring crops; null if blank. Caches the display list.
pub fn contentBox(self: *Document, page: usize) !?geometry.RectPt {
    if (page >= self.pageCount()) return error.NoSuchPage;
    const fz = mupdf.context(self.root_ctx);
    const area = blk: {
        self.doc.lock(self.io);
        defer self.doc.unlock(self.io);
        break :blk (try self.editor()).pageArea(page) catch return self.fail(error.PagesFailed);
    };
    const dl = self.displayList(self.root_ctx, page, false) orelse return self.fail(error.PagesFailed);
    defer mupdf.dropDisplayList(self.root_ctx, dl);
    const box = Edit.contentIn(fz, dl, area) catch return self.fail(error.PagesFailed);
    return if (box) |b| as(geometry.RectPt, b) else null;
}

/// `at` may be the page count. One undo step.
pub fn insertBlankPage(self: *Document, at: usize, size: geometry.PageSizePt) !void {
    if (at > self.pageCount()) return error.NoSuchPage;
    try self.pagesStep("Insert Page", error.PagesFailed, Edit.insertBlankPage, .{ at, size.width, size.height });
    try self.pagesChanged(self.shiftedPageMap(at, 1), &.{});
}

/// One undo step; returns the number of pages inserted
pub fn insertFiles(self: *Document, at: usize, paths: []const [*:0]const u8) !usize {
    if (at > self.pageCount()) return error.NoSuchPage;
    if (paths.len == 0) return 0;
    try self.pagesStep("Insert Pages", error.PagesFailed, Edit.insertFiles, .{ at, paths });
    const after = self.recountPages() catch 0;
    const inserted = after -| self.pageCount();
    try self.pagesChanged(self.shiftedPageMap(at, inserted), &.{});
    return inserted;
}

/// As `insertFiles`, from one PDF file's bytes, which stay the caller's
pub fn insertData(self: *Document, at: usize, data: []const u8) !usize {
    if (at > self.pageCount()) return error.NoSuchPage;
    try self.pagesStep("Insert Pages", error.PagesFailed, Edit.insertData, .{ at, data });
    const after = self.recountPages() catch 0;
    const inserted = after -| self.pageCount();
    try self.pagesChanged(self.shiftedPageMap(at, inserted), &.{});
    return inserted;
}

pub fn extractPages(self: *Document, pages: []const usize, dest: [:0]const u8) !void {
    const idx = try self.pageIndices(pages);
    defer self.allocator.free(idx);
    try self.withPdf(error.ExtractFailed, Write.extractPages, .{ idx, Files.Dest{ .path = dest } });
}

/// As `extractPages`, to a new PDF's bytes, for `std.c.free`
pub fn extractPagesToMemory(self: *Document, pages: []const usize) ![]u8 {
    const idx = try self.pageIndices(pages);
    defer self.allocator.free(idx);
    var bytes: []u8 = &.{};
    try self.withPdf(error.ExtractFailed, Write.extractPages, .{ idx, Files.Dest{ .bytes = &bytes } });
    return bytes;
}

/// Author of new annotations in all documents; empty for none
pub fn setAnnotAuthor(name: [:0]const u8) void {
    copyZ(&annot_author, name);
}

/// Null if not loaded yet; reads nothing
pub fn cachedPageAnnots(self: *const Document, page_index: usize) ?[]const PageAnnot {
    return if (page_index < self.page_annots.len) self.page_annots[page_index] else null;
}

/// Cached until the page changes; owned by the document and valid until then. Main
/// thread only.
pub fn getPageAnnots(self: *Document, page_index: usize) []const PageAnnot {
    if (page_index >= self.page_annots.len) return &.{};
    if (self.page_annots[page_index]) |cached| return cached;
    // Cache failures too, so drawing doesn't retry every frame
    const annots: []PageAnnot = self.listPageAnnots(self.allocator, page_index) catch &.{};
    self.page_annots[page_index] = annots;
    return annots;
}

/// Borrowed, as with `getPageAnnots`
pub fn findAnnot(self: *Document, ref: AnnotRef) ?PageAnnot {
    for (self.getPageAnnots(ref.page_index)) |a| if (a.obj_num == ref.obj_num) return a;
    return null;
}

/// Uncached. Free with `freePageAnnots`.
pub fn listPageAnnots(self: *Document, allocator: Allocator, page_index: usize) ![]PageAnnot {
    return self.read(self.root_ctx, Read.pageAnnots, .{ allocator, page_index }) catch |e| switch (e) {
        error.OutOfMemory => e,
        error.MuPdf => &.{},
    };
}

pub const MarkedText = struct { obj_num: i32, text: [:0]u8 };

/// Text under each markup, read on demand since it costs a text layer. Free with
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

pub fn hasRedactions(self: *Document) bool {
    return self.read(self.root_ctx, Read.hasRedactions, .{}) catch false;
}

/// As the annotations sidebar lists them; null when not a PDF, or unreadable
pub fn annotationCount(self: *Document) ?u32 {
    if (!self.isPdf()) return null;
    return self.read(self.root_ctx, Read.annotationCount, .{}) catch null;
}

pub const highlight_opacity: f32 = 0.45;
/// FreeText font and size when none is given
pub const default_font = "Helv";
pub const default_font_size: f32 = 12;
/// Note icon side, as MuPDF draws it
const note_icon_pt: f32 = 20;
/// US Letter, for pages without a size
const fallback_page_size: geometry.PageSizePt = .{ .width = 612, .height = 792 };

fn addAnnot(self: *Document, page_index: usize, step: [*:0]const u8, merge: bool, spec: Edit.AnnotSpec) !i32 {
    const obj = try self.editStep(step, merge, error.AnnotFailed, Edit.addAnnot, .{ page_index, spec });
    self.edited(page_index);
    return obj;
}

fn editAnnot(self: *Document, page_index: usize, obj_num: i32, step: [*:0]const u8, merge: bool, fields: Edit.Fields, spec: Edit.AnnotSpec) !void {
    try self.editStep(step, merge, error.AnnotFailed, Edit.editAnnot, .{ page_index, obj_num, fields, spec });
    self.edited(page_index);
}

/// Natural size scaled down to fit `max_w` x `max_h` points, top-left at the point,
/// kept on the page
pub fn addImageStamp(self: *Document, page_index: usize, path: [:0]const u8, x_pt: f32, y_pt: f32, max_w: f32, max_h: f32) !i32 {
    return self.addStamp(page_index, .{ .path = path }, x_pt, y_pt, max_w, max_h, null);
}

/// As `addImageStamp`, with contents "Signature", in `ink` if given
pub fn addSignature(self: *Document, page_index: usize, path: [:0]const u8, x_pt: f32, y_pt: f32, max_w: f32, max_h: f32, ink: ?[3]u8) !i32 {
    return self.addStamp(page_index, .{ .path = path }, x_pt, y_pt, max_w, max_h, .{ .ink = ink });
}

/// As `addSignature`, from the image file's bytes, where there are no files
pub fn addSignatureData(self: *Document, page_index: usize, data: []const u8, x_pt: f32, y_pt: f32, max_w: f32, max_h: f32, ink: ?[3]u8) !i32 {
    return self.addStamp(page_index, .{ .data = data }, x_pt, y_pt, max_w, max_h, .{ .ink = ink });
}

/// Every pixel of a premultiplied picture in `ink`, keeping its transparency; `order`
/// says where red, green and blue are in each 4-byte pixel
pub fn tintPremultiplied(pixels: []u8, width: usize, height: usize, stride: usize, ink: [3]u8) void {
    for (0..height) |y| {
        const row = pixels[y * stride ..][0 .. width * 4];
        for (0..width) |x| {
            const px = row[x * 4 ..][0..4];
            const a: u16 = px[3];
            for (px[0..3], ink) |*channel, value| channel.* = @intCast(@as(u16, value) * a / 255);
        }
    }
}

/// As `addImageStamp`, from the image file's bytes, where there are no files
pub fn addImageStampData(self: *Document, page_index: usize, data: []const u8, x_pt: f32, y_pt: f32, max_w: f32, max_h: f32) !i32 {
    return self.addStamp(page_index, .{ .data = data }, x_pt, y_pt, max_w, max_h, null);
}

const StampImage = union(enum) { path: [:0]const u8, data: []const u8 };

/// A handwritten signature, in its ink, or else a picture
const Signed = ?struct { ink: ?[3]u8 };

fn addStamp(self: *Document, page_index: usize, image: StampImage, x_pt: f32, y_pt: f32, max_w: f32, max_h: f32, signed: Signed) !i32 {
    const signature = signed != null;
    if (!(max_w > 0 and max_h > 0)) return error.AnnotFailed;
    return self.addAnnot(page_index, if (signature) "Add Signature" else "Add Image", false, .{
        .type = mc.PDF_ANNOT_STAMP,
        .rect = .{ .x0 = x_pt, .y0 = y_pt, .x1 = x_pt + max_w, .y1 = y_pt + max_h },
        .image_path = switch (image) {
            .path => |p| p.ptr,
            .data => null,
        },
        .image_data = switch (image) {
            .path => null,
            .data => |d| d,
        },
        .contents = if (signature) "Signature" else null,
        .ink = if (signed) |s| s.ink else null,
    });
}

/// Keeps the width; height follows the new image
pub fn setStampImage(self: *Document, page_index: usize, obj_num: i32, path: [:0]const u8) !void {
    try self.editAnnot(page_index, obj_num, "Change Image", false, .{ .image = true }, .{ .image_path = path.ptr });
}

/// As `setStampImage`, from image file bytes in memory (PNG or JPEG)
pub fn setStampImageData(self: *Document, page_index: usize, obj_num: i32, data: []const u8) !void {
    if (data.len == 0) return error.AnnotFailed;
    try self.editAnnot(page_index, obj_num, "Change Image", false, .{ .image = true }, .{ .image_data = data });
}

/// Icon top-left at the point, kept on the page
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

/// A hidden note at the parent's corner, replying to it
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

/// Arrow from `a` to `b`, or rectangle or ellipse in their box; `width` in points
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

/// Closed; `width` in points
pub fn addPolygon(self: *Document, page_index: usize, points: []const geometry.PointPt, rgb: [3]f32, width: f32) !i32 {
    if (points.len < 3 or !(width > 0)) return error.AnnotFailed;
    return self.addAnnot(page_index, "Add Shape", false, .{
        .type = mc.PDF_ANNOT_POLYGON,
        .points = @ptrCast(points),
        .rgb = rgb,
        .border_width = width,
    });
}

pub fn addCaret(self: *Document, page_index: usize, rect: SelectionRect, rgb: [3]f32) !i32 {
    return self.addCaretWithText(page_index, rect, rgb, null);
}

pub fn addCaretWithText(self: *Document, page_index: usize, rect: SelectionRect, rgb: [3]f32, text: ?[:0]const u8) !i32 {
    return self.addAnnot(page_index, "Mark Insertion", false, .{
        .type = mc.PDF_ANNOT_CARET,
        .rect = as(mc.fz_rect, rect),
        .rgb = rgb,
        .contents = if (text) |t| (if (t.len > 0) t.ptr else null) else null,
    });
}

pub fn setAnnotContents(self: *Document, page_index: usize, obj_num: i32, text: [:0]const u8, merge: bool) !void {
    try self.editAnnot(page_index, obj_num, "Edit Note", merge, .{ .contents = true, .date = true }, .{ .contents = text.ptr });
}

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

    /// Null if `t` is not text markup
    pub fn of(t: AnnotType) ?Markup {
        return switch (t) {
            .highlight => .highlight,
            .strike_out => .strike_out,
            .underline => .underline,
            .squiggly => .squiggly,
            else => null,
        };
    }

    /// Highlights are translucent; lines are opaque
    fn opacity(self: Markup) f32 {
        return if (self == .highlight) highlight_opacity else 1.0;
    }
};

pub fn addTextMarkup(self: *Document, page_index: usize, kind: Markup, rects: []const SelectionRect, rgb: [3]f32) !i32 {
    const step = switch (kind) {
        .highlight => "Add Highlight",
        .strike_out => "Add Strikeout",
        .underline => "Add Underline",
        .squiggly => "Add Squiggly Underline",
    };
    return self.addMarkup(page_index, kind.annotType(), step, rects, rgb, kind.opacity());
}

/// Returns the resulting markup, a new one if the kind changes
pub fn remark(self: *Document, page_index: usize, obj_num: i32, kind: Markup, rgb: [3]f32, merge: bool) !i32 {
    const obj = try self.editStep("Change Markup", merge, error.AnnotFailed, Edit.remark, .{ page_index, obj_num, kind.annotType(), rgb, kind.opacity() });
    self.edited(page_index);
    return obj;
}

/// One Redact annotation over all `rects`
/// How a redacted area looks once applied
pub const Redaction = struct {
    /// What covers the area; null for black
    fill: ?[3]f32 = null,
    /// Drawn on the area, such as "REDACTED"; empty for none
    text: [:0]const u8 = "",
    /// `text` repeated to fill the area
    repeat: bool = false,
};

pub fn addRedaction(self: *Document, page_index: usize, rects: []const SelectionRect, opts: Redaction) !i32 {
    if (rects.len == 0) return error.InvalidArgument;
    return self.addAnnot(page_index, "Mark for Redaction", false, .{ .type = mc.PDF_ANNOT_REDACT, .quads = @ptrCast(rects), .rgb = opts.fill, .overlay_text = opts.text, .overlay_repeat = opts.repeat });
}

fn addMarkup(self: *Document, page_index: usize, annot_type: Edit.AnnotType, step: [*:0]const u8, rects: []const SelectionRect, rgb: ?[3]f32, opacity: ?f32) !i32 {
    if (rects.len == 0) return error.InvalidArgument;
    return self.addAnnot(page_index, step, false, .{ .type = annot_type, .quads = @ptrCast(rects), .rgb = rgb, .opacity = opacity });
}

/// A page line typed anew
pub const Retype = struct {
    text: [:0]const u8,
    /// The line's first baseline starts here
    origin: geometry.PointPt,
    /// Null to keep each character's size, else this one for all
    size: ?f32 = null,
    /// Null to keep each character's colour, else this one for all
    rgb: ?[3]f32 = null,
    /// Null for the line's own fonts, else the standard font of this family for all
    family: ?FreeTextFont = null,
    /// Null to keep each character's style, else one for each character of `text`
    styles: ?[]const CharStyle = null,
    /// Null to keep a paragraph's, or set a line flush left
    alignment: ?Wrap.Alignment = null,
    /// From one baseline to the next, in ems of the line's largest text; null to keep
    spacing: ?f32 = null,
    /// A paragraph's, as `paragraphAt` found it: its lines are retyped as one text
    wrap: ?Wrap = null,
    /// A recognized line's, retyped unseen in its place: style and place are ignored
    recognized: bool = false,
};

/// Whether retyped text, and the text it pushed down, still fit on the page
pub const Fit = Edit.Fit;

/// One undo step: erase text overlapping `remove`, keeping graphics but the line's
/// underlines and strikethroughs, then draw `line` in the page's content, unless empty.
/// Text under it in its column, to the page's bottom margin, moves down as far as it
/// grows, looking the same; graphics and images stay. It overflows if there isn't room.
/// Characters kept from the line at `line.origin`, or its paragraph, keep its fonts,
/// sizes, colours, places and decorations, as far as the text didn't change before them
/// and `line.styles` doesn't restyle them.
pub fn replaceText(self: *Document, page_index: usize, remove: SelectionRect, line: Retype) !Fit {
    if (line.recognized) {
        try self.editStep("Edit Text", false, error.AnnotFailed, Edit.retypeTextLayer, .{ page_index, remove, line.text, as(mc.fz_point, line.origin), line.size orelse default_font_size });
        self.invalidatePage(page_index);
        self.noteStep(.any, null, &.{});
        self.notify(.all_pages);
        return .fits;
    }
    const fz = mupdf.context(self.root_ctx);
    var was: std.ArrayList(Edit.LineChar) = .empty;
    defer {
        for (was.items) |ch| mc.fz_drop_font(fz, ch.font);
        was.deinit(self.allocator);
    }
    var marks: std.ArrayList(mc.fz_rect) = .empty;
    defer marks.deinit(self.allocator);
    try self.lineChars(page_index, line.origin, line.wrap != null, &was, &marks);
    // The text under it, to push down as it grows
    var below: BelowText = .{};
    defer below.deinit(fz, self.allocator);
    const column: [2]f32 = if (line.wrap) |w| .{ @min(w.left, line.origin.x, remove.x0), @max(w.right, remove.x1) } else .{ remove.x0, remove.x1 };
    try self.textBelow(page_index, column, was.items, &below);
    // For text where there was none
    const font = mupdf.call(fz, .fz_new_base14_font, .{mupdf.Base14.styled(if (line.family) |f| @backingInt(f) else 0, false, false)}) catch null orelse return error.AnnotFailed;
    defer mc.fz_drop_font(fz, font);
    // A family, size or colour for all is each character's
    var styles: ?[]Document.CharStyle = null;
    defer if (styles) |st| self.allocator.free(st);
    if (line.family != null or line.size != null or line.rgb != null) {
        const n = std.unicode.utf8CountCodepoints(line.text) catch return error.InvalidArgument;
        const st = try self.allocator.alloc(Document.CharStyle, n);
        styles = st;
        if (line.styles) |given| {
            if (given.len != n) return error.InvalidArgument;
            @memcpy(st, given);
        } else @memset(st, .{});
        for (st) |*c| {
            if (line.family) |f| c.family = .{ .standard = f };
            if (line.size) |size| c.size = size;
            if (line.rgb) |rgb| c.color = rgb;
        }
    }
    var wrap = line.wrap;
    if (wrap) |*w| if (line.alignment) |a| {
        w.alignment = a;
    };
    var families: []const installed_fonts.Family = &.{};
    var in_doc_fonts = false;
    for (styles orelse line.styles orelse &.{}) |c| if (c.family) |f| switch (f) {
        .named => if (families.len == 0) {
            families = installed_fonts.families(self.io);
        },
        .document => in_doc_fonts = true,
        .standard => {},
    };
    const fit = try self.editStep("Edit Text", false, error.AnnotFailed, retype, .{ self, in_doc_fonts, page_index, as(mc.fz_rect, remove), Edit.RetypedLine{
        .text = line.text,
        .origin = as(mc.fz_point, line.origin),
        .was = was.items,
        .marks = marks.items,
        .styles = styles orelse line.styles,
        .installed = families,
        .font = font,
        .size = if (was.items.len > 0) was.items[0].size else default_font_size,
        .wrap = wrap,
        .alignment = line.alignment,
        .right = remove.x1,
        .spacing = line.spacing,
        .below = below.edit(),
        .added_whole = &self.added_whole,
    } });
    self.edited(page_index);
    return fit;
}

/// An installed font retyped text would add to the document whole
pub const WholeFont = struct {
    family: []const u8,
    /// About how much it adds to the file
    bytes: usize,
};

/// The first family `line.styles` sets text in whose installed face `replaceText` would
/// add to the document whole, as MuPDF can't reduce some fonts (CID-keyed CFF ones, as
/// Noto CJK) to the letters used, to ask first; null if none would, or the document has
/// it whole already. A style keeping a character's bold or italic counts either.
pub fn retypeWholeFont(self: *Document, line: Retype) !?WholeFont {
    const styles = line.styles orelse return null;
    if (line.recognized) return null;
    // Each face, and the characters set in it
    const Uses = struct { key: installed_fonts.FaceKey, family: []const u8, chars: std.ArrayList(u21) = .empty };
    var uses: std.ArrayList(Uses) = .empty;
    defer {
        for (uses.items) |*u| u.chars.deinit(self.allocator);
        uses.deinit(self.allocator);
    }
    const families = installed_fonts.families(self.io);
    var it = (std.unicode.Utf8View.init(line.text) catch return error.InvalidArgument).iterator();
    var i: usize = 0;
    while (it.nextCodepoint()) |char| : (i += 1) {
        if (i >= styles.len) return error.InvalidArgument;
        const st = styles[i];
        const f = st.family orelse continue;
        if (f != .named) continue;
        const fam = installed_fonts.find(families, f.named) orelse continue;
        for ([_]bool{ false, true }) |b| {
            if (st.bold) |want| if (want != b) continue;
            for ([_]bool{ false, true }) |slant| {
                if (st.italic) |want| if (want != slant) continue;
                const key: installed_fonts.FaceKey = .of(fam.face(b, slant).face);
                const use = for (uses.items) |*u| {
                    if (std.meta.eql(u.key, key)) break u;
                } else blk: {
                    try uses.append(self.allocator, .{ .key = key, .family = f.named });
                    break :blk &uses.items[uses.items.len - 1];
                };
                try use.chars.append(self.allocator, char);
            }
        }
    }
    for (uses.items) |u| {
        if (self.faceWholeSize(u.key, u.chars.items)) |bytes| return .{ .family = u.family, .bytes = bytes };
    }
    return null;
}

/// Installed face `face`'s size in bytes if text of `chars` in it would add it whole,
/// and the document hasn't it whole already; else null
pub fn faceWholeSize(self: *Document, face: installed_fonts.FaceKey, chars: []const u21) ?usize {
    self.doc.lock(self.io);
    defer self.doc.unlock(self.io);
    for (self.added_whole.items) |added| if (std.meta.eql(added, face)) return null;
    const edit = self.editor() catch return null;
    return edit.wholeFontSize(face, chars) catch null;
}

/// `Edit.replaceText`, in the document's fonts if `in_doc_fonts`; under the document lock
fn retype(ed: Edit, self: *Document, in_doc_fonts: bool, page_index: usize, remove: mc.fz_rect, line: Edit.RetypedLine) Edit.Error!Edit.Fit {
    var l = line;
    if (in_doc_fonts) l.fonts = try self.docFonts();
    return ed.replaceText(page_index, remove, l);
}

/// Text under retyped text, as `textBelow` finds it
const BelowText = struct {
    chars: std.ArrayList(Edit.LineChar) = .empty,
    marks: std.ArrayList(mc.fz_rect) = .empty,
    bands: std.ArrayList(mc.fz_rect) = .empty,
    /// Highlights, underlines and the like on it
    annots: std.ArrayList(i32) = .empty,
    limit: f32 = std.math.inf(f32),

    fn deinit(self: *BelowText, fz: *mupdf.Context, allocator: Allocator) void {
        for (self.chars.items) |ch| mc.fz_drop_font(fz, ch.font);
        self.chars.deinit(allocator);
        self.marks.deinit(allocator);
        self.bands.deinit(allocator);
        self.annots.deinit(allocator);
    }

    fn edit(self: *const BelowText) Edit.Below {
        return .{ .chars = self.chars.items, .marks = self.marks.items, .bands = self.bands.items, .annots = self.annots.items, .limit = self.limit };
    }
};

/// The text under `was`, retyped in `column`, to push down as it grows: the horizontal
/// lines starting lower in the column, but in the page's bottom margin, and those from
/// one reaching past a column with text beside it on, which spans columns; with the text
/// markup on them. How low text may go is the top of a footer, else the bottom margin,
/// as wide as the top one; or the lowest of that text if lower.
fn textBelow(self: *Document, page_index: usize, column: [2]f32, was: []const Edit.LineChar, out: *BelowText) !void {
    if (was.len == 0) return;
    const stext = self.stextFor(page_index) orelse return;
    const fz = mupdf.context(self.root_ctx);
    var last_base = -std.math.inf(f32);
    var top = std.math.inf(f32);
    for (was) |ch| {
        last_base = @max(last_base, ch.base);
        top = @min(top, ch.origin.y - ch.size);
    }
    const bottom = Edit.bottomOf(fz, was);
    // Annotations' text, which isn't the page's, stays
    const annots = try self.listPageAnnots(self.allocator, page_index);
    defer freePageAnnots(self.allocator, annots);
    // Whether the middle of `r` is in `area`
    const inside = struct {
        fn f(r: mc.fz_rect, area: mc.fz_rect) bool {
            return mc.fz_is_point_inside_rect(.{ .x = (r.x0 + r.x1) / 2, .y = (r.y0 + r.y1) / 2 }, area) != 0;
        }
    }.f;
    const Line = struct { line: *const mupdf.StextLine, block: *const mc.fz_stext_block, base: f32, size: f32 };
    var under: std.ArrayList(Line) = .empty;
    defer under.deinit(self.allocator);
    // Text beside it, as in another column
    var beside = false;
    var text_top = std.math.inf(f32);
    var blocks: mupdf.Blocks = .init(stext);
    while (blocks.next()) |block| {
        if (block.type != mc.FZ_STEXT_BLOCK_TEXT) continue;
        var line: ?*const mupdf.StextLine = block.u.t.first_line;
        lines: while (line) |l| : (line = l.next) {
            const first: *const mupdf.StextChar = l.first_char orelse continue;
            text_top = @min(text_top, l.bbox.y0);
            const across = l.bbox.x1 > column[0] + 0.5 and l.bbox.x0 < column[1] - 0.5;
            if (!across and l.bbox.y1 > top and l.bbox.y0 < bottom) beside = true;
            if (!across or l.wmode != 0 or l.dir.x < 0.99) continue;
            if (first.origin.y <= last_base + first.size * 0.5) continue;
            // Unseen, as Recognize Text lays it, it would show retyped
            if (first.flags & (mc.FZ_STEXT_FILLED | mc.FZ_STEXT_STROKED) == 0) continue;
            for (annots) |a| if (Markup.of(a.annot_type) == null and inside(l.bbox, as(mc.fz_rect, a.rect))) continue :lines;
            try under.append(self.allocator, .{ .line = l, .block = block, .base = first.origin.y, .size = first.size });
        }
    }
    const Order = struct {
        fn lessThan(_: void, a: Line, b: Line) bool {
            return a.base < b.base;
        }
    };
    std.mem.sort(Line, under.items, {}, Order.lessThan);
    const page = stext.mediabox;
    const margin = if (text_top < page.y1) @max(0, text_top - page.y0) else 0;
    out.limit = @max(page.y1 - margin, bottom);
    var lines: std.ArrayList(*const mupdf.StextLine) = .empty;
    defer lines.deinit(self.allocator);
    var prev_bottom = bottom;
    for (under.items, 0..) |u, i| {
        const box = u.line.bbox;
        const tol = @max(2, u.size);
        if (beside and (box.x0 < column[0] - tol or box.x1 > column[1] + tol)) break;
        // A footer, well apart in the bottom margin, stays: text may go down to it. A page
        // starting lower, as a chapter's first, has a wider top margin than its bottom one
        if (box.y0 >= page.y1 - margin and box.y0 - prev_bottom > u.size) {
            out.limit = @max(out.limit, box.y0);
            break;
        }
        prev_bottom = @max(prev_bottom, box.y1);
        out.limit = @max(out.limit, box.y1);
        try lines.append(self.allocator, u.line);
        // One band for each run of a block's lines
        const band: mc.fz_rect = .{ .x0 = box.x0, .y0 = u.base - u.size * 0.45, .x1 = box.x1, .y1 = u.base - u.size * 0.15 };
        if (i > 0 and under.items[i - 1].block == u.block) {
            const b = &out.bands.items[out.bands.items.len - 1];
            b.* = mc.fz_union_rect(b.*, band);
        } else try out.bands.append(self.allocator, band);
    }
    for (annots) |a| if (Markup.of(a.annot_type) != null) for (lines.items) |l| {
        if (!inside(as(mc.fz_rect, a.rect), mc.fz_expand_rect(l.bbox, 1))) continue;
        try out.annots.append(self.allocator, a.obj_num);
        break;
    };
    const from = out.chars.items.len;
    try self.charsOfLines(page_index, lines.items, &out.chars, &out.marks);
    settleSpaces(out.chars.items[from..]);
}

/// The glyph of `glyphs` drawing `c`: in its font, for its character, at its origin, or
/// for a ligature's later characters (-1), which MuPDF puts within the ligature, before
/// it; 0 if none
fn glyphOf(glyphs: []const mc.tpz_glyph, used: []bool, c: *const mupdf.StextChar) c_int {
    var best: ?usize = null;
    var best_d: f32 = std.math.inf(f32);
    for (glyphs, 0..) |g, i| {
        if (used[i] or g.font != c.font or (g.ucs != c.c and ligatureHead(g.ucs) != c.c) or @abs(g.origin.y - c.origin.y) > c.size * 0.2) continue;
        const d = @abs(g.origin.x - c.origin.x);
        const reach: f32 = if (g.gid == -1) c.size * 2 else c.size * 0.6;
        if (d < reach and d < best_d) {
            best = i;
            best_d = d;
        }
    }
    const i = best orelse return 0;
    used[i] = true;
    return glyphs[i].gid;
}

/// The first letter of presentation-form ligature `ucs` (ﬀ, ﬁ, ﬂ, ﬃ, ﬄ, ﬅ, ﬆ), which
/// the text gives as its letters; 0 if not one
fn ligatureHead(ucs: c_int) c_int {
    return switch (ucs) {
        0xFB00...0xFB04 => 'f',
        0xFB05, 0xFB06 => 's',
        else => 0,
    };
}

/// The characters of the line whose first baseline starts at `origin`, or of all lines
/// of its text block if `paragraph`, their fonts kept
/// With `marks`, the lines and fills drawing their underlines, strikethroughs and
/// highlights too.
fn lineChars(self: *Document, page_index: usize, origin: geometry.PointPt, paragraph: bool, out: *std.ArrayList(Edit.LineChar), marks: ?*std.ArrayList(mc.fz_rect)) !void {
    const stext = self.stextFor(page_index) orelse return;
    // Just above the baseline, inside the first character
    const hit = mupdf.textAt(stext, .{ .x = origin.x + 0.5, .y = origin.y - 1 }) orelse return;
    var lines: std.ArrayList(*const mupdf.StextLine) = .empty;
    defer lines.deinit(self.allocator);
    var line: ?*const mupdf.StextLine = if (paragraph) hit.block.u.t.first_line else hit.line;
    while (line) |l| : (line = if (paragraph) l.next else null) try lines.append(self.allocator, l);
    const from = out.items.len;
    try self.charsOfLines(page_index, lines.items, out, marks);
    settleSpaces(out.items[from..]);
}

/// A space a line under or through a word reaches into is decorated only within a run
fn settleSpaces(chars: []Edit.LineChar) void {
    for (chars, 0..) |*ch, i| if (FontMap.isSpace(ch.char)) {
        // Between two characters of its line, else not decorated
        if (i == 0 or i + 1 == chars.len or chars[i - 1].line != ch.line or chars[i + 1].line != ch.line) {
            ch.underline = false;
            ch.strikethrough = false;
            ch.highlight = null;
            continue;
        }
        const prev = chars[i - 1];
        const next = chars[i + 1];
        ch.underline = ch.underline and prev.underline and next.underline;
        ch.strikethrough = ch.strikethrough and prev.strikethrough and next.strikethrough;
        if (prev.highlight == null or next.highlight == null) ch.highlight = null;
    };
}

/// The characters of `lines` of the page's text, their fonts kept, as `lineChars` gives them
fn charsOfLines(self: *Document, page_index: usize, lines: []const *const mupdf.StextLine, out: *std.ArrayList(Edit.LineChar), marks: ?*std.ArrayList(mc.fz_rect)) !void {
    if (lines.len == 0) return;
    const fz = mupdf.context(self.root_ctx);
    // The glyphs drawing them, which the text doesn't tell
    var area = mc.fz_empty_rect;
    var n_chars: usize = 0;
    for (lines) |l| {
        area = mc.fz_union_rect(area, l.bbox);
        var ch: ?*const mupdf.StextChar = l.first_char;
        while (ch) |c| : (ch = c.next) n_chars += 1;
    }
    // Room for other text drawn there too
    const glyphs = try self.allocator.alloc(mc.tpz_glyph, n_chars * 2 + 64);
    defer self.allocator.free(glyphs);
    var count: c_int = 0;
    const dl = self.acquireDisplayList(self.root_ctx, page_index);
    defer if (dl) |d| mupdf.dropDisplayList(self.root_ctx, d);
    if (dl) |d| if (mc.tpz_glyphs_in(fz, d, mc.fz_expand_rect(area, 1), glyphs.ptr, @intCast(glyphs.len), &count) != 0) {
        count = 0;
    };
    const decorated: Decorations = if (dl) |d| try .find(fz, self.allocator, d, area) else .empty;
    defer decorated.deinit(self.allocator);
    // Where each character is, to tell the lines and fills drawn for it
    var boxes: std.ArrayList(mc.fz_rect) = .empty;
    defer boxes.deinit(self.allocator);
    const from = out.items.len;
    defer settleDecorations(self.allocator, decorated.rects, out.items[from..], boxes.items, marks) catch {};
    const used = try self.allocator.alloc(bool, glyphs.len);
    defer self.allocator.free(used);
    @memset(used, false);
    // Lines on one baseline are one, as `Wrap.Rows` takes them
    var index: u32 = 0;
    var base: ?f32 = null;
    for (lines) |l| {
        const c0 = l.first_char orelse continue;
        if (base) |b| {
            if (!sameRow(b, c0.*.origin.y, c0.*.size)) {
                index += 1;
                base = c0.*.origin.y;
            }
        } else base = c0.*.origin.y;
        var ch: ?*const mupdf.StextChar = l.first_char;
        while (ch) |c| : (ch = c.next) {
            const font = c.font orelse continue;
            // No width of its own, after another: drawn by it, as a ligature's later
            // letters are, before a glyph further on is taken for it
            const char = std.math.cast(u21, c.c) orelse std.unicode.replacement_character;
            const drawn = c != l.first_char and c.quad.ur.x - c.quad.ul.x < 0.01 and !FontMap.isSpace(char);
            const gid = if (drawn) -1 else glyphOf(glyphs[0..@intCast(count)], used, c);
            const decor = decorated.of(c.c, c.origin);
            const flags: u16 = if (decor) |d| d.flags else 0;
            try boxes.append(self.allocator, mc.fz_rect_from_quad(c.quad));
            try out.append(self.allocator, .{
                .underline = flags & mc.FZ_STEXT_UNDERLINE != 0,
                .strikethrough = flags & mc.FZ_STEXT_STRIKEOUT != 0,
                .highlight = if (decor) |d| d.highlight else null,
                .gid = gid,
                .char = char,
                .font = mc.fz_keep_font(fz, font).?,
                .size = c.size,
                .origin = c.origin,
                .rgb = rgbOf(c.argb),
                .line = index,
                .base = base.?,
            });
        }
    }
}

/// Keep the decorations of `chars` drawn by lines and fills of `rects` only for those
/// under, through or behind them alone, which `marks` takes; others, such as a table's
/// rules or a box's background, are no decorations of theirs
fn settleDecorations(allocator: Allocator, rects: []const Decorations.Mark, chars: []Edit.LineChar, boxes: []const mc.fz_rect, marks: ?*std.ArrayList(mc.fz_rect)) !void {
    for (rects) |m| {
        const r = m.rect;
        var reach = mc.fz_empty_rect;
        var size: f32 = 0;
        for (chars, boxes) |ch, box| {
            if (!decoratedBy(ch, m.flags) or !touches(r, box, ch.size)) continue;
            reach = mc.fz_union_rect(reach, box);
            size = @max(size, ch.size);
        }
        if (mc.fz_is_empty_rect(reach) != 0) continue;
        const tight = r.x0 >= reach.x0 - size * 0.6 and r.x1 <= reach.x1 + size * 0.6 and r.y1 - r.y0 <= size * 2;
        if (tight) {
            if (marks) |list| try list.append(allocator, r);
            continue;
        }
        for (chars, boxes) |*ch, box| {
            if (!touches(r, box, ch.size)) continue;
            if (m.flags & mc.FZ_STEXT_VECTOR_IS_UNDERLINE != 0) ch.underline = false;
            if (m.flags & mc.FZ_STEXT_VECTOR_IS_STRIKEOUT != 0) ch.strikethrough = false;
            if (m.flags & mc.FZ_STEXT_VECTOR_IS_HIGHLIGHT != 0) ch.highlight = null;
        }
    }
}

/// Whether `r` reaches `box`, a character of `size` points's, or within half its size
/// above or below
fn touches(r: mc.fz_rect, box: mc.fz_rect, size: f32) bool {
    return box.x0 <= r.x1 and box.x1 >= r.x0 and box.y0 - size * 0.5 <= r.y1 and box.y1 + size * 0.5 >= r.y0;
}

fn decoratedBy(ch: Edit.LineChar, flags: u32) bool {
    return (flags & mc.FZ_STEXT_VECTOR_IS_UNDERLINE != 0 and ch.underline) or
        (flags & mc.FZ_STEXT_VECTOR_IS_STRIKEOUT != 0 and ch.strikethrough) or
        (flags & mc.FZ_STEXT_VECTOR_IS_HIGHLIGHT != 0 and ch.highlight != null);
}

/// Underlines, strikethroughs and highlights found on a page, and where
const Decorations = struct {
    chars: []const Char,
    /// The lines and fills drawing them
    rects: []const Mark,

    const Mark = struct { rect: mc.fz_rect, flags: u32 };

    const Char = struct { char: c_int, origin: mc.fz_point, flags: u16, highlight: ?[3]f32 };

    const empty: Decorations = .{ .chars = &.{}, .rects = &.{} };

    fn deinit(self: Decorations, allocator: Allocator) void {
        allocator.free(self.chars);
        allocator.free(self.rects);
    }

    /// Those of the characters in `area`, as MuPDF finds lines under, through and fills
    /// behind them
    fn find(fz: *mupdf.Context, allocator: Allocator, dl: *mc.fz_display_list, area: mc.fz_rect) !Decorations {
        var chars: std.ArrayList(Char) = .empty;
        errdefer chars.deinit(allocator);
        var rects: std.ArrayList(Mark) = .empty;
        errdefer rects.deinit(allocator);
        // Looking for them takes all the page's graphics, so only here, not for every page
        const opts: mc.fz_stext_options = .{ .flags = mc.FZ_STEXT_COLLECT_STYLES | mc.FZ_STEXT_COLLECT_VECTORS };
        const stext = mupdf.call(fz, .fz_new_stext_page_from_display_list, .{ dl, &opts }) catch null orelse return .empty;
        defer mc.fz_drop_stext_page(fz, stext);
        const within = mc.fz_expand_rect(area, 1);
        const kinds = mc.FZ_STEXT_VECTOR_IS_UNDERLINE | mc.FZ_STEXT_VECTOR_IS_STRIKEOUT | mc.FZ_STEXT_VECTOR_IS_HIGHLIGHT;
        var block = stext.*.first_block;
        while (block) |b| : (block = b.*.next) {
            if (mc.fz_is_empty_rect(mc.fz_intersect_rect(b.*.bbox, within)) != 0) continue;
            if (b.*.type == mc.FZ_STEXT_BLOCK_VECTOR and b.*.u.v.flags & kinds != 0) try rects.append(allocator, .{ .rect = b.*.bbox, .flags = b.*.u.v.flags });
        }
        block = stext.*.first_block;
        while (block) |b| : (block = b.*.next) {
            if (b.*.type != mc.FZ_STEXT_BLOCK_TEXT or mc.fz_is_empty_rect(mc.fz_intersect_rect(b.*.bbox, within)) != 0) continue;
            var line = b.*.u.t.first_line;
            while (line) |l| : (line = l.*.next) {
                var ch = l.*.first_char;
                while (ch) |c| : (ch = c.*.next) {
                    const flags = c.*.flags & (mc.FZ_STEXT_UNDERLINE | mc.FZ_STEXT_STRIKEOUT | mc.FZ_STEXT_HIGHLIGHT);
                    if (flags == 0) continue;
                    try chars.append(allocator, .{
                        .char = c.*.c,
                        .origin = c.*.origin,
                        .flags = @intCast(flags),
                        .highlight = if (flags & mc.FZ_STEXT_HIGHLIGHT != 0) highlightOf(stext, mc.fz_rect_from_quad(c.*.quad)) else null,
                    });
                }
            }
        }
        return .{ .chars = try chars.toOwnedSlice(allocator), .rects = try rects.toOwnedSlice(allocator) };
    }

    /// The colour of the highlight behind `box`
    fn highlightOf(stext: *mc.fz_stext_page, box: mc.fz_rect) [3]f32 {
        const mid: mc.fz_point = .{ .x = (box.x0 + box.x1) / 2, .y = (box.y0 + box.y1) / 2 };
        var block = stext.first_block;
        while (block) |b| : (block = b.*.next) {
            if (b.*.type != mc.FZ_STEXT_BLOCK_VECTOR or b.*.u.v.flags & mc.FZ_STEXT_VECTOR_IS_HIGHLIGHT == 0) continue;
            if (mc.fz_is_point_inside_rect(mid, b.*.bbox) != 0) return rgbOf(b.*.u.v.argb);
        }
        return .{ 1, 1, 0 };
    }

    /// Those of `chars`, a character of `ch` at `origin`
    fn of(self: Decorations, char: c_int, origin: mc.fz_point) ?Char {
        for (self.chars) |d| if (d.char == char and @abs(d.origin.x - origin.x) < 0.01 and @abs(d.origin.y - origin.y) < 0.01) return d;
        return null;
    }
};

fn rgbOf(argb: u32) [3]f32 {
    return .{
        @as(f32, @floatFromInt((argb >> 16) & 0xff)) / 255.0,
        @as(f32, @floatFromInt((argb >> 8) & 0xff)) / 255.0,
        @as(f32, @floatFromInt(argb & 0xff)) / 255.0,
    };
}

fn freeTextSpec(rect: SelectionRect, text: [:0]const u8, font: FreeTextFont, font_size: f32, rgb: [3]f32) Edit.AnnotSpec {
    return .{
        .type = mc.PDF_ANNOT_FREE_TEXT,
        .rect = as(mc.fz_rect, rect),
        .contents = text.ptr,
        .font = .{ .name = font.pdfName(), .size = if (font_size > 1) font_size else default_font_size },
        .rgb = rgb,
    };
}

/// Redact immediately as one undo step, leaving other marks alone
pub fn redact(self: *Document, page_index: usize, rects: []const SelectionRect, opts: Redaction) !void {
    if (rects.len == 0) return error.RedactFailed;
    try self.editStep("Redact", false, error.RedactFailed, Edit.redactNow, .{ page_index, Edit.AnnotSpec{ .type = mc.PDF_ANNOT_REDACT, .quads = @ptrCast(rects), .rgb = opts.fill, .overlay_text = opts.text, .overlay_repeat = opts.repeat } });
    self.edited(page_index);
}

/// One undo step; returns the number of pages changed. Saving then rewrites the whole
/// file so removed content doesn't linger.
pub fn applyRedactions(self: *Document) !usize {
    const pages = try self.editStep("Apply Redactions", false, error.RedactFailed, Edit.applyRedactions, .{});
    if (pages > 0) {
        self.editedAll();
    }
    return pages;
}

pub fn addFreeText(
    self: *Document,
    page_index: usize,
    rect: SelectionRect,
    text_z: [:0]const u8,
    font: FreeTextFont,
    font_size: f32,
    rgb: [3]f32,
) !i32 {
    return self.addAnnot(page_index, "Add Text", false, freeTextSpec(rect, text_z, font, font_size, rgb));
}

/// MuPDF puts FreeText's lines 1.2 em apart
pub const FREE_TEXT_LINE_EM = 1.2;

/// Rectangle for text of `width_pt` x `height_pt` at (x_pt, y_pt), with slack and even past
/// the page edge: MuPDF wraps lines that don't fit
pub fn freeTextRect(x_pt: f32, y_pt: f32, width_pt: f32, height_pt: f32, font_size: f32) SelectionRect {
    const h = @max(height_pt, font_size * FREE_TEXT_LINE_EM);
    return .{
        .x0 = x_pt,
        .y0 = y_pt,
        .x1 = x_pt + width_pt + font_size * 0.5,
        .y1 = y_pt + h + font_size * 0.2,
    };
}

/// Rectangle `text` needs at (x_pt, y_pt), measured by MuPDF in the font it draws with
pub fn fitFreeText(self: *Document, text: []const u8, x_pt: f32, y_pt: f32, font: FreeTextFont, font_size: f32) SelectionRect {
    const size = self.freeTextSize(text, font);
    const lines: f32 = @floatFromInt(size.lines);
    return freeTextRect(x_pt, y_pt, size.width_em * font_size, lines * font_size * FREE_TEXT_LINE_EM, font_size);
}

/// As `fitFreeText`, moved back onto page `page_index` if it runs off
pub fn fitFreeTextOnPage(self: *Document, page_index: usize, text: []const u8, x_pt: f32, y_pt: f32, font: FreeTextFont, font_size: f32) SelectionRect {
    return self.fitFreeText(text, x_pt, y_pt, font, font_size).shiftedOnto(self.page_sizes[page_index]);
}

/// Free text `obj_num`'s text and style, its box sized anew from the same corner and kept
/// on the page
pub fn refitFreeText(
    self: *Document,
    page_index: usize,
    obj_num: i32,
    text_z: [:0]const u8,
    font: FreeTextFont,
    font_size: f32,
    rgb: [3]f32,
) !void {
    const corner = for (self.getPageAnnots(page_index)) |a| {
        if (a.obj_num == obj_num) break a.rect;
    } else return error.AnnotFailed;
    const box = self.fitFreeTextOnPage(page_index, text_z, corner.x0, corner.y0, font, font_size);
    try self.updateFreeText(page_index, obj_num, box, text_z, font, font_size, rgb, false);
}

/// Widest line in ems and line count, as MuPDF lays out unwrapped FreeText
pub fn freeTextSize(self: *Document, text: []const u8, family: FreeTextFont) struct { width_em: f32, lines: usize } {
    const fz = self.root_ctx.fz;
    const font = mupdf.call(fz, .fz_new_base14_font, .{mupdf.Base14.fromDa(family.pdfName()).name()}) catch null;
    defer mc.fz_drop_font(fz, font);
    var width: f32 = 0;
    var lines: usize = 0;
    var rest = text;
    // Lines end at "\n", "\r" or "\r\n"
    while (rest.len > 0) : (lines += 1) {
        const end = std.mem.findAny(u8, rest, "\r\n") orelse rest.len;
        if (font) |f| if (self.allocator.dupeSentinel(u8, rest[0..end], 0)) |line| {
            defer self.allocator.free(line);
            width = @max(width, mupdf.textWidth(fz, f, line, 1) catch 0);
        } else |_| {};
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
    font: FreeTextFont,
    font_size: f32,
    rgb: [3]f32,
    merge: bool,
) !void {
    try self.editAnnot(page_index, obj_num, "Edit Text", merge, .{ .rect = true, .font = true, .contents = true }, freeTextSpec(rect, text_z, font, font_size, rgb));
}

/// Widths under 0.2 become 2 points; zero opacity becomes opaque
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

/// See `Edit.transform`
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

/// One undo step; returns the new object number
pub fn moveAnnotToPage(self: *Document, src_page: usize, obj_num: i32, dst_page: usize, m: Matrix) !i32 {
    const moved = try self.editStep("Move Annotation", false, error.AnnotFailed, Edit.moveAnnot, .{ src_page, obj_num, dst_page, m });
    self.invalidatePage(src_page);
    self.invalidatePage(dst_page);
    self.noteStep(.any, null, &.{});
    self.notify(.{ .pages = &.{ src_page, dst_page } });
    return moved;
}

/// One-page PDF for the clipboard, pasteable into any document. Caller owns it.
pub fn copyAnnot(self: *Document, allocator: Allocator, page_index: usize, obj_num: i32) ![]u8 {
    self.doc.lock(self.io);
    defer self.doc.unlock(self.io);
    return (try self.editor()).clipAnnot(allocator, page_index, obj_num) catch |e| switch (e) {
        error.OutOfMemory => e,
        error.MuPdf => self.fail(error.CopyFailed),
    };
}

/// Unhides the previous one
fn hideAnnot(self: *Document, annot: ?AnnotRef) void {
    self.doc.lock(self.io);
    defer self.doc.unlock(self.io);
    self.unhideAnnot();
    const a = annot orelse return;
    const r = self.reader(self.root_ctx);
    if (r.pdf == null or a.obj_num <= 0) return;
    const page = r.loadPage(a.page_index) catch return;
    const found = mupdf.findAnnot(r.fz, page, a.obj_num) orelse return mc.pdf_drop_page(r.fz, page);
    mc.pdf_set_annot_hidden_for_editing(r.fz, found, 1);
    self.hidden = .{ .page = page, .obj_num = a.obj_num };
}

/// Requires the document lock
fn unhideAnnot(self: *Document) void {
    const h = self.hidden orelse return;
    self.hidden = null;
    const fz = mupdf.context(self.root_ctx);
    // Undo may have replaced the annotation objects
    if (mupdf.findAnnot(fz, h.page, h.obj_num)) |a| mc.pdf_set_annot_hidden_for_editing(fz, a, 0);
    mc.pdf_drop_page(fz, h.page);
}

/// Top-left at `at`, or its old place, kept on the page
pub fn pasteAnnot(self: *Document, page_index: usize, clip: []const u8, at: ?geometry.PointPt) !i32 {
    const point: ?mupdf.Point = if (at) |p| .{ .x = p.x, .y = p.y } else null;
    const obj = try self.editStep("Paste Annotation", false, error.AnnotFailed, Edit.pasteAnnot, .{ page_index, clip, point });
    self.edited(page_index);
    return obj;
}

/// One annotation alone, as premultiplied RGBA over transparency, cropped to its bounds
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

/// What redaction mark `obj_num` draws on its area once applied; empty for nothing
pub fn setOverlayText(self: *Document, page_index: usize, obj_num: i32, text: [:0]const u8, merge: bool) !void {
    try self.editAnnot(page_index, obj_num, "Change Overlay Text", merge, .{ .overlay_text = true }, .{ .overlay_text = text });
}

/// Redaction mark `obj_num`'s overlay text, cut to fit `buf`; null for none
pub fn overlayText(self: *Document, page_index: usize, obj_num: i32, buf: []u8) ?[:0]const u8 {
    return self.read(self.root_ctx, Read.overlayText, .{ page_index, obj_num, buf }) catch null;
}

/// Whether redaction mark `obj_num` repeats its overlay text to fill its area
pub fn setOverlayRepeat(self: *Document, page_index: usize, obj_num: i32, repeat: bool, merge: bool) !void {
    try self.editAnnot(page_index, obj_num, "Change Overlay Text", merge, .{ .overlay_repeat = true }, .{ .overlay_repeat = repeat });
}

pub fn overlayRepeats(self: *Document, page_index: usize, obj_num: i32) bool {
    return self.read(self.root_ctx, Read.overlayRepeats, .{ page_index, obj_num }) catch false;
}

/// Null leaves colour or width unchanged; width applies to stroked annotations only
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

/// Also deletes replies, recursively. A signed field stays: its signature, which covers
/// it, goes only by `removeLatestSignature`.
pub fn deleteAnnot(
    self: *Document,
    page_index: usize,
    obj_num: i32,
    merge: bool,
) !void {
    const annots = self.getPageAnnots(page_index);
    for (annots) |a| if (a.obj_num == obj_num and a.widget_type == .signed) return error.SignedField;
    var gone: std.ArrayList(i32) = .empty;
    defer gone.deinit(self.allocator);
    try gone.append(self.allocator, obj_num);
    var i: usize = 0;
    while (i < gone.items.len) : (i += 1) for (annots) |a| {
        if (a.in_reply_to == gone.items[i] and std.mem.findScalar(i32, gone.items, a.obj_num) == null) {
            try gone.append(self.allocator, a.obj_num);
        }
    };
    try self.editStep("Delete Annotation", merge, error.AnnotFailed, Edit.deleteAnnots, .{ page_index, gone.items });
    self.edited(page_index);
}

/// Whether the document has form fields, whose data can be exported
pub fn hasFormFields(self: *Document) bool {
    return self.withForm(Read.hasFormFields, .{}) catch false;
}

/// The form's data as `format`, naming `pdf_name` as the document it belongs to;
/// owned by `allocator`
pub fn exportFormData(self: *Document, allocator: Allocator, format: FormData.Format, pdf_name: []const u8) ![]u8 {
    return self.withForm(Read.formData, .{ allocator, format, pdf_name });
}

/// Fill the form from FDF or XFDF `bytes`, as one undo step
pub fn importFormData(self: *Document, bytes: []const u8) !FormData.Filled {
    const entries = try self.withForm(Read.parseFormData, .{ self.allocator, bytes });
    defer FormData.freeEntries(self.allocator, entries);
    const result = try self.editStep("Import Form Data", false, error.FieldFailed, Edit.fillForm, .{entries});
    if (result.filled > 0) self.editedAll();
    return result;
}

/// Read `f` for a form, its MuPDF failures as FieldFailed
fn withForm(self: *Document, comptime f: anytype, args: anytype) (error{ OutOfMemory, FieldFailed })!EditResult(f) {
    return self.read(self.root_ctx, f, args) catch |e| switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.MuPdf => self.fail(error.FieldFailed),
    };
}

pub fn toggleWidget(
    self: *Document,
    page_index: usize,
    obj_num: i32,
) !void {
    try self.editFieldValue(page_index, obj_num, "Toggle Field", .{ .toggle = true }, .{});
}

/// A field with several widgets, a radio group or a field repeated on several pages,
/// shows its value in each, so every page may change
fn editFieldValue(self: *Document, page_index: usize, obj_num: i32, step: [*:0]const u8, fields: Edit.Fields, spec: Edit.AnnotSpec) !void {
    const shared = try self.editStep(step, false, error.AnnotFailed, Edit.editFieldValue, .{ page_index, obj_num, fields, spec });
    if (shared) self.editedAll() else self.edited(page_index);
}

/// A new form field of `kind` filling `rect` (points); a radio button joins the group of
/// radio button `join` on the page. Returns its object number.
pub fn addField(self: *Document, page_index: usize, kind: FieldKind, rect: geometry.RectPt, join: ?i32) !i32 {
    if (!(rect.x1 > rect.x0 and rect.y1 > rect.y0)) return error.AnnotFailed;
    const obj = try self.editStep("Add Field", false, error.AnnotFailed, Edit.addField, .{ page_index, kind, mc.fz_rect{ .x0 = rect.x0, .y0 = rect.y0, .x1 = rect.x1, .y1 = rect.y1 }, join });
    self.edited(page_index);
    return obj;
}

/// Field `obj_num`'s name, tooltip and flags, and a choice field's entries unless
/// `options` is null, in one step
pub fn setFieldProps(self: *Document, page_index: usize, obj_num: i32, props: FieldProps, options: ?[]const ChoiceOption) !void {
    const shared = try self.editStep("Edit Field Properties", false, error.AnnotFailed, Edit.setFieldProps, .{ page_index, obj_num, props, options });
    if (shared) self.editedAll() else self.edited(page_index);
}

/// A text field's text, or the value of a choice field's entry
pub fn setTextWidgetValue(
    self: *Document,
    page_index: usize,
    obj_num: i32,
    text_z: [:0]const u8,
) !void {
    try self.editFieldValue(page_index, obj_num, "Edit Field", .{ .value = true }, .{ .contents = text_z.ptr });
}

/// How a signature by `shown` will look in a box `size` points across, drawn at `scale`
/// over white and turned `rotation_deg` clockwise, as the page is shown, as signing draws it
pub fn signaturePreview(self: *Document, size: geometry.PointPt, opts: SignOptions, shown: [:0]const u8, scale: f32, rotation_deg: i32) ?RenderedPixmap {
    if (!(size.x > 0 and size.y > 0 and scale > 0)) return null;
    const fz = mupdf.context(self.root_ctx);
    const image = if (opts.image_path) |p| self.previewedImage(p, opts.ink) orelse return null else null;
    const dl = Edit.appearanceWith(fz, .{ .x0 = 0, .y0 = 0, .x1 = size.x, .y1 = size.y }, image, opts, shown) catch return null;
    defer mupdf.dropDisplayList(self.root_ctx, dl);
    const ctm = pageTransform(scale, rotation_deg);
    const bbox = mupdf.roundRect(mupdf.transformRect(.{ .x0 = 0, .y0 = 0, .x1 = size.x, .y1 = size.y }, ctm));
    if (bbox.x1 - bbox.x0 > 4096 or bbox.y1 - bbox.y0 > 4096) return null;
    return RenderedPixmap.draw(self.root_ctx, dl, ctm, bbox, .{});
}

/// The handwritten signature at `path` in `ink`, kept for the next preview; null if it
/// can't be read
fn previewedImage(self: *Document, path: [:0]const u8, ink: ?[3]u8) ?*mc.fz_image {
    if (self.previewed_image) |p| if (std.mem.eql(u8, p.path, path) and std.meta.eql(p.ink, ink)) return p.image;
    self.dropPreviewedImage();
    const fz = mupdf.context(self.root_ctx);
    const image = Edit.signatureImage(fz, path, ink) catch return null;
    const copy = self.allocator.dupe(u8, path) catch {
        mc.fz_drop_image(fz, image);
        return null;
    };
    self.previewed_image = .{ .path = copy, .ink = ink, .image = image };
    return image;
}

fn dropPreviewedImage(self: *Document) void {
    const p = self.previewed_image orelse return;
    mc.fz_drop_image(mupdf.context(self.root_ctx), p.image);
    self.allocator.free(p.path);
    self.previewed_image = null;
}

pub const SignTarget = Edit.SignTarget;

/// How a certificate signature shows, and what it says of itself
pub const SignOptions = struct {
    /// On the left: a handwritten signature's image file, else with `show_name`, the
    /// holder's name written large
    image_path: ?[:0]const u8 = null,
    show_name: bool = true,
    /// The handwritten signature in this colour, keeping its transparency
    ink: ?[3]u8 = null,
    /// On the right: lines of text, such as the holder and the date, in the reader's
    /// language; MuPDF's own are in English
    text: ?[:0]const u8 = null,
    reason: ?[:0]const u8 = null,
    location: ?[:0]const u8 = null,
    /// Make the other form fields read-only, as Acrobat's "Lock document after signing"
    lock_fields: bool = false,
    /// The RFC 3161 server to timestamp the signature; none without
    timestamp_url: ?[:0]const u8 = null,
    /// Set to stop: `signWithCertificate` then writes nothing, even once signed
    stop: ?*signing.Stop = null,
    /// Not if the certificate signed the document before: `error.SignedAlready`
    once: bool = false,
};

/// A certificate signature made
pub const SignResult = struct {
    /// Its field's object number
    obj: i32,
    /// Where it sits in the file saved
    slot: SignatureSlot = .{ .start = 0, .end = 0, .tail_end = 0 },
    /// Made without the timestamp asked for, as the server failed
    timestamp_failed: bool,
    /// Made without its certificates' revocation status, as an issuer couldn't be reached
    revocation_failed: bool,
};

pub const SignError = error{
    SignFailed,
    /// The certificate's issuer says it was revoked
    Revoked,
    SaveFailed,
    /// The document can only be written whole, which would break the signatures it has
    WouldBreakSignatures,
    /// The certificate signed it before, and `SignOptions.once` was set
    SignedAlready,
    NotPdf,
    OutOfMemory,
};

/// Sign `target` on page `page_index` with `cert` and save the signed document at
/// `dest_path_z`, which may be the document's own file. Earlier signatures stay valid:
/// the document is saved incrementally where it can be, else whole if it has none.
/// Saved beside it first, it's moved into place once signed, so a card or a server that
/// fails, or `opts.stop`, leaves no file. Afterwards, open `dest_path_z` for more changes;
/// if it failed, reopen the document, as it holds a signature that wasn't made. Asks the
/// card and the network, so keep this off a UI's thread.
pub fn signWithCertificate(self: *Document, page_index: usize, target: SignTarget, cert: signing.Certificate, opts: SignOptions, dest_path_z: [:0]const u8) SignError!SignResult {
    const signer = try prepareSigner(self.io, cert);
    defer signing.releaseSigner(signer);
    return self.signWithSigner(page_index, target, cert, signer, opts, dest_path_z);
}

/// As `signWithCertificate`, with `signer` from `prepareSigner`, as for signing many
/// documents having asked the issuers once
pub fn signWithSigner(self: *Document, page_index: usize, target: SignTarget, cert: signing.Certificate, signer: signing.Prepared, opts: SignOptions, dest_path_z: [:0]const u8) SignError!SignResult {
    var pending: PendingSignature = try .save(self, page_index, target, cert, signer, opts, dest_path_z);
    pending.complete(self.allocator, .{ .io = self.io }, signer, opts.timestamp_url) catch |e| {
        pending.abandon(self.io);
        return e;
    };
    try pending.commit(self.io, dest_path_z, opts.stop);
    return pending.result;
}

/// `signWithSigner`'s steps, for a UI to take on different threads: saved beside where
/// it goes with a placeholder, then signed, then moved into place
pub const PendingSignature = struct {
    work: Files.Beside,
    result: SignResult,

    /// `doc` signed as `signWithSigner` says, with a placeholder, saved beside
    /// `dest_path_z`; on the document's thread. Failing, `doc` holds a signature that
    /// wasn't made.
    pub fn save(doc: *Document, page_index: usize, target: SignTarget, cert: signing.Certificate, signer: signing.Prepared, opts: SignOptions, dest_path_z: [:0]const u8) SignError!PendingSignature {
        const work = Files.Beside.init(doc.io, dest_path_z) catch return error.SaveFailed;
        errdefer work.abandon(doc.io);
        return .{ .work = work, .result = try doc.signPrepared(page_index, target, cert, signer, opts, work.path()) };
    }

    /// The placeholder signed by `signer` and timestamped by `url`'s server if given; on
    /// any thread, as it asks the card and the network
    pub fn complete(self: *PendingSignature, allocator: Allocator, online: signing.Online, signer: signing.Prepared, url: ?[:0]const u8) SignError!void {
        self.result.timestamp_failed = try completeSignatureFile(allocator, online, self.work.path(), self.result.slot, signer, url);
    }

    /// Moved to `dest_path_z`, unless `stop` is set first; else, or failing, removed
    pub fn commit(self: *const PendingSignature, io: Io, dest_path_z: [:0]const u8, stop: ?*signing.Stop) SignError!void {
        errdefer self.abandon(io);
        if (stop) |s| if (!s.hold()) return error.SignFailed;
        defer if (stop) |s| s.release();
        self.work.commit(io, dest_path_z) catch return error.SaveFailed;
    }

    pub fn abandon(self: *const PendingSignature, io: Io) void {
        self.work.abandon(io);
    }
};

/// A signer for `signPrepared`, having asked `cert`'s issuers whether it was revoked; it
/// saves a placeholder, which `completeSignatureFile` signs. On the network, on any
/// thread. Free with `signing.releaseSigner`.
pub fn prepareSigner(io: Io, cert: signing.Certificate) SignError!signing.Prepared {
    return cert.signer(.{ .online = .{ .io = io } }) catch |e| signerError(e);
}

fn signerError(e: signing.SignerError) SignError {
    return switch (e) {
        error.Revoked => error.Revoked,
        else => keepOom(e, error.SignFailed),
    };
}

/// As `signWithCertificate`, signing with `signer`, from `cert`
pub fn signPrepared(self: *Document, page_index: usize, target: SignTarget, cert: signing.Certificate, signer: signing.Prepared, opts: SignOptions, dest_path_z: [:0]const u8) SignError!SignResult {
    if (opts.once and self.signedBy(cert) != null) return error.SignedAlready;
    const incremental = self.canSaveIncrementally();
    if (!incremental and (self.read(self.root_ctx, Read.isSigned, .{}) catch return error.SignFailed)) return error.WouldBreakSignatures;
    const info = cert.info(self.allocator) catch |e| return keepOom(e, error.SignFailed);
    defer info.deinit(self.allocator);

    if (target == .rect and !(target.rect.x1 > target.rect.x0 and target.rect.y1 > target.rect.y0)) return error.SignFailed;
    const obj = try self.editStep("Sign", false, error.SignFailed, Edit.signField, .{ page_index, target, signer, opts, info.name, info.display_name });
    // The signature locks fields on other pages too
    if (opts.lock_fields) self.editedAll() else self.edited(page_index);
    defer {
        self.doc.lock(self.io);
        defer self.doc.unlock(self.io);
        if (self.needPdf()) |pdf| pdf.disallow_new_increments = 0 else |_| {}
    }
    self.save(dest_path_z, incremental) catch |e| return keepOom(e, error.SaveFailed);
    // Saving wrote the byte range it signs into the field
    const slot = (self.read(self.root_ctx, Read.signatureSlot, .{obj}) catch |e| return keepOom(e, error.SignFailed)) orelse return error.SignFailed;
    return .{ .obj = obj, .slot = slot, .timestamp_failed = false, .revocation_failed = signing.revocationFailed(signer) };
}

/// `e`, if out of memory, else `other`
fn keepOom(e: anyerror, other: SignError) SignError {
    return if (e == error.OutOfMemory) error.OutOfMemory else other;
}

/// Where a signature's value sits in its file, its hex string '<' to '>' from `start`
/// to `end`, and the bytes it covers: those before, and those from `end` to `tail_end`
pub const SignatureSlot = struct {
    start: u64,
    end: u64,
    tail_end: u64,
};

/// Sign the PDF at `path_z`, saved by `signPrepared` with `signer`'s placeholder at
/// `slot`: the signature, timestamped by `url`'s server if given, goes over the
/// placeholder. Whether the timestamp failed. Asks the card and the network, so a UI
/// keeps it off its thread: MuPDF signs as it saves, on the document's. Drop this when
/// MuPDF can sign a saved file.
pub fn completeSignatureFile(allocator: Allocator, online: signing.Online, path_z: [:0]const u8, slot: SignatureSlot, signer: signing.Prepared, url: ?[:0]const u8) SignError!bool {
    const io = online.io;
    if (slot.end < slot.start + 2 or slot.tail_end < slot.end) return error.SignFailed;
    const file = Io.Dir.openFileAbsolute(io, path_z, .{ .mode = .read_write }) catch return error.SaveFailed;
    defer file.close(io);

    const Covered = struct {
        io: Io,
        file: Io.File,
        ranges: [2][2]u64,
        i: usize = 0,

        pub fn next(self: *@This(), buf: []u8) !usize {
            while (self.i < self.ranges.len) {
                const r = &self.ranges[self.i];
                if (r[0] == r[1]) {
                    self.i += 1;
                    continue;
                }
                const want: usize = @intCast(@min(buf.len, r[1] - r[0]));
                const n = try self.file.readPositionalAll(self.io, buf[0..want], r[0]);
                if (n == 0) return error.EndOfStream;
                r[0] += n;
                return n;
            }
            return 0;
        }
    };
    var covered: Covered = .{ .io = io, .file = file, .ranges = .{ .{ 0, slot.start }, .{ slot.end, slot.tail_end } } };
    const signed = signing.signLater(allocator, signer, online, url, &covered) catch |e| return keepOom(e, error.SignFailed);
    defer allocator.free(signed.der);

    if (signed.der.len * 2 > slot.end - slot.start - 2) return error.SignFailed;
    const hex = try std.fmt.allocPrint(allocator, "{x}", .{signed.der});
    defer allocator.free(hex);
    var marks: [2]u8 = undefined;
    if ((file.readPositionalAll(io, marks[0..1], slot.start) catch return error.SaveFailed) != 1 or
        (file.readPositionalAll(io, marks[1..2], slot.end - 1) catch return error.SaveFailed) != 1 or
        marks[0] != '<' or marks[1] != '>') return error.SignFailed;
    // The rest of the placeholder stays zeros
    file.writePositionalAll(io, hex, slot.start + 1) catch return error.SaveFailed;
    file.sync(io) catch return error.SaveFailed;
    return signed.timestamp_failed;
}

pub fn save(
    self: *Document,
    dest_path_z: [:0]const u8,
    incremental: bool,
) !void {
    self.touchModDate();
    if (incremental) {
        try self.withPdf(error.SaveFailed, Write.save, .{ dest_path_z.ptr, true });
    } else {
        // Whole, beside it, as the document may be reading from it
        var beside: Files.Beside = try .init(self.io, dest_path_z);
        errdefer beside.abandon(self.io);
        const tmp = beside.path();
        try self.withPdf(error.SaveFailed, Write.save, .{ tmp.ptr, false });
        beside.commit(self.io, dest_path_z) catch return error.SaveFailed;
    }
    self.mod_date_set = false;
}

/// The document as PDF bytes, for `std.c.free`. `incremental` needs a document opened
/// from memory, and gives the bytes it was opened from followed by its changes.
pub fn saveToMemory(self: *Document, incremental: bool) error{ SaveFailed, NotPdf }![]u8 {
    if (incremental and self.memory == null) return error.SaveFailed;
    self.touchModDate();
    var bytes: []u8 = &.{};
    try self.withPdf(error.SaveFailed, Write.saveToMemory, .{ if (incremental) self.memory else null, &bytes });
    self.mod_date_set = false;
    return bytes;
}

/// Update the modification dates before a save: Info's unless set by hand, then XMP's
/// to match
fn touchModDate(self: *Document) void {
    if (!self.hasUnsavedChanges()) return;
    const now = Io.Clock.real.now(self.io).toSeconds();
    if (!self.mod_date_set) self.setDate("info:ModDate", now) catch {};
    const modified = self.date("info:ModDate") orelse now;

    self.doc.lock(self.io);
    defer self.doc.unlock(self.io);
    const fz = mupdf.context(self.root_ctx);
    const pdf = self.needPdf() catch return;
    // Folded into the last undo step, never one of its own, nor turning the journal on
    mupdf.call(fz, .pdf_begin_implicit_operation, .{pdf}) catch return;
    xmp.updateModDate(fz, pdf, self.allocator, modified, now) catch {
        mupdf.call(fz, .pdf_abandon_operation, .{pdf}) catch {};
        return;
    };
    mupdf.call(fz, .pdf_end_operation, .{pdf}) catch {};
}

/// Rewrite from the file on disk: unsaved changes are not included, and the open document
/// is untouched
pub fn rewrite(
    self: *Document,
    src_path_z: [:0]const u8,
    dest_path_z: [:0]const u8,
    password_z: ?[:0]const u8,
    opts: Files.RewriteOptions,
) !void {
    Files.rewrite(self.io, self.root_ctx, .{ .from = .{ .path = src_path_z }, .password = password_z }, .{ .path = dest_path_z }, opts) catch |e| return switch (e) {
        error.RewriteFailed => self.fail(e),
        else => e,
    };
}

pub const Export = *Write.Export;

/// For a file per page, %d in the path is the page number
pub fn exportBegin(self: *Document, path_z: [:0]const u8, to: Files.Conversion) !Export {
    var options_buf: [32]u8 = undefined;
    return Write.Export.begin(self.allocator, mupdf.context(self.root_ctx), path_z, to.writer(), to.options(&options_buf)) catch |e| switch (e) {
        error.OutOfMemory => e,
        error.MuPdf => self.fail(error.ExportFailed),
    };
}

/// Includes annotations
pub fn exportPage(self: *Document, ex: Export, page_index: usize) !void {
    self.doc.lock(self.io);
    defer self.doc.unlock(self.io);
    ex.page(mupdf.context(self.root_ctx), self.doc.fz, page_index) catch return self.fail(error.ExportFailed);
}

/// Frees `ex` even on failure
pub fn exportEnd(self: *Document, ex: Export) !void {
    ex.end(self.allocator, mupdf.context(self.root_ctx)) catch return self.fail(error.ExportFailed);
}

/// Leaves partial output in place
pub fn exportAbandon(self: *Document, ex: Export) void {
    ex.abandon(self.allocator, mupdf.context(self.root_ctx));
}

/// Export `pages` of this open document to `dest`: a file is written beside it, then moved
/// over it, bytes come from malloc (for `std.c.free`). Per-page formats (PNG, SVG) are a
/// file per page where `%d` in a path is the page number; else one page is its image,
/// several a zip of an image per page named after `stem`
pub fn exportTo(self: *Document, pages: []const usize, dest: Files.Dest, to: Files.Conversion, stem: []const u8) !void {
    const path = switch (dest) {
        .bytes => |out| {
            self.doc.lock(self.io);
            defer self.doc.unlock(self.io);
            Write.exportDocToMemory(mupdf.context(self.root_ctx), self.doc.fz, pages, to, stem, out) catch return self.fail(error.ExportFailed);
            return;
        },
        .path => |p| p,
    };
    if (to.format == .pdf and self.isPdf()) {
        return self.extractPages(pages, path);
    }
    if (to.format.perPage() and std.mem.findScalar(u8, path, '%') != null) {
        const ex = try self.exportBegin(path, to);
        errdefer self.exportAbandon(ex);
        for (pages) |p| try self.exportPage(ex, p);
        try self.exportEnd(ex);
        return;
    }
    var beside: Files.Beside = try .init(self.io, path);
    errdefer beside.abandon(self.io);
    if (to.format.perPage()) {
        self.doc.lock(self.io);
        defer self.doc.unlock(self.io);
        Write.exportImages(mupdf.context(self.root_ctx), self.doc.fz, pages, to, stem, .{ .path = beside.path() }) catch return self.fail(error.ExportFailed);
    } else {
        const ex = try self.exportBegin(beside.path(), to);
        errdefer self.exportAbandon(ex);
        for (pages) |p| try self.exportPage(ex, p);
        try self.exportEnd(ex);
    }
    beside.commit(self.io, path) catch return error.ExportFailed;
}

/// Whether MuPDF had to repair this open PDF
pub fn needsRepairOpen(self: *Document) bool {
    if (!self.isPdf()) return false;
    self.doc.lock(self.io);
    defer self.doc.unlock(self.io);
    const pdf = self.doc.pdf(self.root_ctx.fz) orelse return false;
    return Write.needsRepairDoc(mupdf.context(self.root_ctx), pdf) catch false;
}

/// Whether MuPDF had to repair the file; `rewrite` then writes a fixed one
pub fn needsRepair(self: *Document, path_z: [:0]const u8, password_z: ?[:0]const u8) !bool {
    return Write.needsRepair(mupdf.context(self.root_ctx), .{ .from = .{ .path = path_z }, .password = password_z }) catch self.fail(error.OpenFailed);
}

/// No restrictions, or the owner password given; required for `rewrite` to change the
/// password
pub fn isUnrestricted(self: *Document, path_z: [:0]const u8, password_z: ?[:0]const u8) !bool {
    return Write.isUnrestricted(mupdf.context(self.root_ctx), .{ .from = .{ .path = path_z }, .password = password_z }) catch self.fail(error.OpenFailed);
}

/// Per-thread context sharing the document's resource store
pub fn cloneContext(self: *Document) ?*mupdf.Ctx {
    return self.root_ctx.clone();
}

pub fn freeContext(ctx: *mupdf.Ctx) void {
    ctx.deinit();
}

/// As `acquireDisplayList` with `keep`; without, a page not drawn already stays out of
/// the cache, which holds the pages being read
fn displayList(self: *Document, worker_ctx: *mupdf.Ctx, page_index: usize, keep: bool) ?*mc.fz_display_list {
    if (keep) return self.acquireDisplayList(worker_ctx, page_index);
    return self.display_lists.get(worker_ctx, page_index) orelse self.newDisplayList(worker_ctx, page_index);
}

/// Thread-safe; caller drops with `mupdf.dropDisplayList(worker_ctx, dl)`
fn acquireDisplayList(self: *Document, worker_ctx: *mupdf.Ctx, page_index: usize) ?*mc.fz_display_list {
    return self.display_lists.acquire(worker_ctx, page_index, struct {
        doc: *Document,
        pub fn build(b: @This(), ctx: *mupdf.Ctx, page: usize) ?*mc.fz_display_list {
            return b.doc.newDisplayList(ctx, page);
        }
    }{ .doc = self });
}

/// Uncached
fn newDisplayList(self: *Document, worker_ctx: *mupdf.Ctx, page_index: usize) ?*mc.fz_display_list {
    if (page_index > std.math.maxInt(c_int)) return null;
    return self.read(worker_ctx, Read.displayList, .{page_index}) catch null;
}

/// Opaque BGRA (Cairo RGB24) for printing; bypasses the display list cache
pub fn renderPageForPrint(self: *Document, page_index: usize, scale: f32, rotation_deg: i32) ?RenderedPixmap {
    const dl = self.read(self.root_ctx, Read.displayList, .{page_index}) catch return null;
    defer mupdf.dropDisplayList(self.root_ctx, dl);
    const at = placePage(self.root_ctx, dl, scale, rotation_deg, null) orelse return null;
    return .draw(self.root_ctx, dl, at.ctm, at.bbox, .{ .bgr = true });
}

/// PNG bytes (for `std.c.free`) of `area` of the page as shown, at `scale` pixels a point
pub fn renderAreaPng(self: *Document, page_index: usize, area: SelectionRect, scale: f32) ![]u8 {
    const pix = self.renderArea(page_index, area, scale) orelse return error.RenderFailed;
    defer pix.deinit();
    const fz = mupdf.context(self.root_ctx);
    const bbox: mupdf.IRect = .{ .x0 = 0, .y0 = 0, .x1 = pix.width, .y1 = pix.height };
    const fz_pix = (mupdf.call(fz, .fz_new_pixmap_with_bbox_and_data, .{ mc.fz_device_rgb(fz), bbox, null, @as(c_int, 1), pix.samples }) catch return self.fail(error.RenderFailed)) orelse return error.RenderFailed;
    defer mc.fz_drop_pixmap(fz, fz_pix);
    const buf = (mupdf.call(fz, .fz_new_buffer_from_pixmap_as_png, .{ fz_pix, mc.fz_default_color_params }) catch return self.fail(error.RenderFailed)) orelse return error.RenderFailed;
    defer mc.fz_drop_buffer(fz, buf);
    var data: [*c]u8 = null;
    const len = mc.fz_buffer_extract(fz, buf, &data);
    if (len == 0) {
        if (data) |d| mc.fz_free(fz, d);
        return error.RenderFailed;
    }
    return if (data) |d| d[0..len] else error.RenderFailed;
}

/// RGBA over white of `area` of the page as shown, at `scale` pixels a point, annotations
/// included; null if the area is off the page or empty
pub fn renderArea(self: *Document, page_index: usize, area: SelectionRect, scale: f32) ?RenderedPixmap {
    const dl = self.acquireDisplayList(self.root_ctx, page_index) orelse return null;
    defer mupdf.dropDisplayList(self.root_ctx, dl);
    if (scale <= 0) return null;
    const ctm = pageTransform(scale, 0);
    const page = mupdf.roundRect(mupdf.transformRect(mupdf.boundDisplayList(self.root_ctx, dl), ctm));
    const bbox = mupdf.intersectIRect(mupdf.roundRect(mupdf.transformRect(as(mupdf.Rect, area), ctm)), page);
    if (mupdf.isEmptyIRect(bbox) != 0) return null;
    return .draw(self.root_ctx, dl, ctm, bbox, .{});
}

/// As `renderPage`, of the whole page fitted into `width` by `height` pixels, but a page not
/// drawn already stays out of the display list cache, which holds the pages being read; for
/// thumbnails and covers. Measured by its display list, not `page_sizes`, which page edits
/// replace meanwhile. Thread-safe.
pub fn renderPageTransient(self: *Document, worker_ctx: *mupdf.Ctx, page_index: usize, width: u31, height: u31, recolor_dark: bool) ?RenderedPixmap {
    const dl = self.displayList(worker_ctx, page_index, false) orelse return null;
    defer mupdf.dropDisplayList(worker_ctx, dl);

    const bounds = mupdf.boundDisplayList(worker_ctx, dl);
    const w = bounds.x1 - bounds.x0;
    const h = bounds.y1 - bounds.y0;
    if (!(w > 0 and h > 0) or width == 0 or height == 0) return null;
    const scale = @min(@as(f32, @floatFromInt(width)) / w, @as(f32, @floatFromInt(height)) / h);
    const at = placePage(worker_ctx, dl, scale, 0, null) orelse return null;
    return .draw(worker_ctx, dl, at.ctm, at.bbox, .{ .dark = recolor_dark });
}

/// RGBA8888, of the whole page or one physical-pixel `clip` tile. Thread-safe. `keep`
/// caches the display list: false for thumbnails, which would evict the pages being read
pub fn renderPage(
    self: *Document,
    worker_ctx: *mupdf.Ctx,
    page_index: usize,
    scale: f32,
    rotation_deg: i32,
    recolor_dark: bool,
    clip: ?Clip,
    keep: bool,
) ?RenderedPixmap {
    const dl = self.displayList(worker_ctx, page_index, keep) orelse return null;
    defer mupdf.dropDisplayList(worker_ctx, dl);

    const at = placePage(worker_ctx, dl, scale, rotation_deg, clip) orelse return null;
    return .draw(worker_ctx, dl, at.ctm, at.bbox, .{ .dark = recolor_dark });
}
