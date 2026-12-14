//! MuPDF bindings. MuPDF errors longjmp past Zig frames (UB), so anything that may throw,
//! allocation included, goes through `call`; only non-throwing functions are called directly.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const c = @import("mupdf_c");

pub const Context = c.fz_context;
pub const Point = c.fz_point;
pub const Rect = c.fz_rect;
pub const StextPage = c.fz_stext_page;
pub const StextLine = c.fz_stext_line;
pub const StextChar = c.fz_stext_char;
pub const Image = c.fz_image;

pub const Matrix = c.fz_matrix;
pub const IRect = c.fz_irect;
pub const scale = c.fz_scale;
pub const preRotate = c.fz_pre_rotate;
pub const postScale = c.fz_post_scale;
pub const transformRect = c.fz_transform_rect;
pub const roundRect = c.fz_round_rect;
pub const intersectIRect = c.fz_intersect_irect;
pub const isEmptyIRect = c.fz_is_empty_irect;
pub const translate = c.fz_translate;
pub const transformPoint = c.fz_transform_point;

/// Scale by (sx, sy) about (ox, oy)
pub fn scaleAbout(sx: f32, sy: f32, ox: f32, oy: f32) Matrix {
    return c.fz_concat(c.fz_concat(c.fz_translate(-ox, -oy), c.fz_scale(sx, sy)), c.fz_translate(ox, oy));
}

/// Turn by `degrees` about (cx, cy): clockwise as seen, y pointing down
pub fn rotateAbout(degrees: f32, cx: f32, cy: f32) Matrix {
    return c.fz_concat(c.fz_concat(c.fz_translate(-cx, -cy), c.fz_rotate(degrees)), c.fz_translate(cx, cy));
}

const isPointInsideRect = c.fz_is_point_inside_rect;
const intersectRect = c.fz_intersect_rect;

/// The MuPDF version built against; contexts fail with any other library version
pub const version = c.FZ_VERSION;

/// False in builds against MuPDF's Android AAR, which lacks pdf_recolor_page
pub const can_recolor = @hasDecl(c, "tpz_pdf_recolor_page");

/// A PDF date ("D:20250520123456+02'00'"…) as seconds since 1970, or null
pub fn parseDate(fz: *Context, text: [*:0]const u8) ?i64 {
    const t = c.pdf_parse_date(fz, text);
    return if (t > 0) t else null;
}

/// `time`, seconds since 1970, as a PDF date in UTC
pub fn formatDate(fz: *Context, time: i64, buf: []u8) ?[:0]const u8 {
    const text = c.pdf_format_date(fz, time, buf.ptr, buf.len) orelse return null;
    return std.mem.span(text);
}

/// Whether `name` is one of the 14 standard fonts
pub fn isBase14Font(fz: *Context, name: [*:0]const u8) bool {
    var len: c_int = undefined;
    return c.fz_lookup_base14_font(fz, name, &len) != null;
}

/// The size of `image`, in points at its resolution
pub fn imageSize(image: *Image) Point {
    var xres: c_int = 96;
    var yres: c_int = 96;
    c.fz_image_resolution(image, &xres, &yres);
    var w: c_int = 0;
    var h: c_int = 0;
    c.tpz_image_size(image, &w, &h);
    return .{
        .x = @as(f32, @floatFromInt(w)) * 72 / @as(f32, @floatFromInt(if (xres > 0) xres else 96)),
        .y = @as(f32, @floatFromInt(h)) * 72 / @as(f32, @floatFromInt(if (yres > 0) yres else 96)),
    };
}

/// An installed font's file, and its face in it
pub const SystemFont = struct { path: [:0]u8, index: c_int };

/// Where the platform has the font of PostScript name `name` installed, if it does; the
/// caller frees `path`. Set by the app, if it can look fonts up. Main thread only.
pub var findSystemFont: ?*const fn (allocator: Allocator, name: []const u8) ?SystemFont = null;

/// A font name without a subset's "ABCDEF+" prefix
pub fn withoutSubsetPrefix(font_name: []const u8) []const u8 {
    const prefixed = font_name.len > 6 and font_name[6] == '+' and for (font_name[0..6]) |ch| {
        if (ch < 'A' or ch > 'Z') break false;
    } else true;
    return if (prefixed) font_name[7..] else font_name;
}

/// The standard fonts MuPDF draws a /DA's font in
pub const Base14 = enum {
    helvetica,
    times,
    courier,
    symbol,
    dingbats,

    pub fn name(f: Base14) [*:0]const u8 {
        return switch (f) {
            .helvetica => "Helvetica",
            .times => "Times-Roman",
            .courier => "Courier",
            .symbol => "Symbol",
            .dingbats => "ZapfDingbats",
        };
    }

    /// The standard font closest in style to `font`
    pub fn like(fz: *Context, font: *c.fz_font, pdf_flags: ?c_int) [*:0]const u8 {
        const names: [3][4][*:0]const u8 = .{
            .{ "Helvetica", "Helvetica-Bold", "Helvetica-Oblique", "Helvetica-BoldOblique" },
            .{ "Times-Roman", "Times-Bold", "Times-Italic", "Times-BoldItalic" },
            .{ "Courier", "Courier-Bold", "Courier-Oblique", "Courier-BoldOblique" },
        };
        const style: Style = .of(fz, font, pdf_flags);
        return names[@backingInt(style.family)][@as(usize, @intFromBool(style.bold)) + 2 * @as(usize, @intFromBool(style.italic))];
    }

    /// A font's style, as far as the standard fonts tell apart
    pub const Style = struct {
        family: enum { sans, serif, mono },
        bold: bool,
        italic: bool,

        /// By `font`'s name first, as MuPDF takes fonts without a family class, such as
        /// subsets, for serif ones; then by `pdf_flags`, its PDF font descriptor's, if
        /// known; else sans
        pub fn of(fz: *Context, font: *c.fz_font, pdf_flags: ?c_int) Style {
            const font_name = std.mem.span(c.fz_font_name(fz, font));
            return .{
                .family = if (c.fz_font_is_monospaced(fz, font) != 0 or hasAny(font_name, &.{ "mono", "courier", "code", "consol", "typewriter" }))
                    .mono
                else if (hasAny(font_name, &.{ "sans", "helvet", "arial", "gothic", "grotesk" }))
                    .sans
                else if (hasAny(font_name, &.{ "serif", "times", "roman", "slab", "garamond", "georgia", "minion", "palatino", "cambria" }) or
                    // As LaTeX embeds them: URW's Nimbus Roman abbreviated, Computer Modern
                    hasAny(font_name, &.{ "nimbusrom", "cmr", "charter", "utopia", "bookman", "schlbk", "schoolbook", "baskerville", "libertine" }))
                    .serif
                else if (pdf_flags) |flags|
                    // Serif, in PDF font descriptor flags
                    if (flags & 2 != 0) .serif else .sans
                else
                    .sans,
                .bold = c.fz_font_is_bold(fz, font) != 0 or hasAny(font_name, &.{ "bold", "black", "heavy", "semibold", "demi" }),
                .italic = c.fz_font_is_italic(fz, font) != 0 or hasAny(font_name, &.{ "italic", "oblique" }),
            };
        }
    };

    fn hasAny(text: []const u8, words: []const []const u8) bool {
        for (words) |w| if (std.ascii.findIgnoreCase(text, w) != null) return true;
        return false;
    }

    /// Names from pdf-appearance.c; others are drawn in Helvetica
    pub fn fromDa(abbr: []const u8) Base14 {
        const names = [_]struct { []const u8, Base14 }{ .{ "TiRo", .times }, .{ "Cour", .courier }, .{ "Symb", .symbol }, .{ "ZaDb", .dingbats } };
        for (names) |n| if (std.mem.eql(u8, abbr, n[0])) return n[1];
        return .helvetica;
    }
};

/// Add one line of UTF-8 `text` to `tx` at `size` points, flipped for a page drawn y down,
/// as MuPDF lays out appearances: missing glyphs come from fallback fonts. Returns its width
pub fn showString(fz: *Context, tx: *c.fz_text, font: *c.fz_font, text: [*:0]const u8, size: f32) Error!f32 {
    const trm: Matrix = .{ .a = size, .b = 0, .c = 0, .d = -size, .e = 0, .f = 0 };
    const end = try call(fz, .fz_show_string, .{ tx, font, trm, text, @as(c_int, 0), @as(c_int, 0), @as(c.fz_bidi_direction, c.FZ_BIDI_LTR), @as(c.fz_text_language, c.FZ_LANG_UNSET) });
    return end.e;
}

/// Whether glyph `gid` of `font` draws anything: subsets keep slots for glyphs they leave
/// out, empty, which MuPDF bounds by a tiny box
pub fn hasOutline(fz: *Context, font: *c.fz_font, gid: c_int) Error!bool {
    const box = try call(fz, .fz_bound_glyph, .{ font, gid, c.fz_identity });
    return box.x1 - box.x0 > 1e-4 and box.y1 - box.y0 > 1e-4;
}

/// Width of one line of UTF-8 `text` at `size` points
pub fn textWidth(fz: *Context, font: *c.fz_font, text: [*:0]const u8, size: f32) Error!f32 {
    const tx = try call(fz, .fz_new_text, .{}) orelse return fail(fz, "Out of memory");
    defer c.fz_drop_text(fz, tx);
    return showString(fz, tx, font, text, size);
}

/// `color` with `n` components, 0 (none), 1 (gray), 3 (RGB) or 4 (CMYK), as RGB
pub fn toRgb(fz: *Context, n: c_int, color: [4]f32) Error![3]f32 {
    var out: [3]f32 = @splat(0);
    switch (n) {
        3 => out = color[0..3].*,
        1, 4 => {
            const cs = if (n == 1) c.fz_device_gray(fz) else c.fz_device_cmyk(fz);
            try call(fz, .fz_convert_color, .{ cs, &color, c.fz_device_rgb(fz), &out, null, c.fz_default_color_params });
        },
        else => {},
    }
    return out;
}

/// Forget which objects hold the fonts, colorspaces and images added so far, for undo, redo
/// and abandoned operations, which free those objects and let others take their numbers.
/// MuPDF's tables would still point there: text then shows in another font
pub fn forgetAddedResources(fz: *Context, pdf: *c.pdf_document) void {
    // Frees the tables but leaves the pointers; the next addition makes new ones
    c.pdf_drop_resource_tables(fz, pdf);
    pdf.resources = .{};
}

/// A MuPDF call failed; see `caughtMessage`
pub const Error = error{MuPdf};

/// Call MuPDF `f` with `args` (context first) via the shim's tpz_<f>, under fz_try
pub fn call(fz: *Context, comptime f: @TypeOf(.enum_literal), args: anytype) Error!Result(f, @TypeOf(args)) {
    const func = @field(c, "tpz_" ++ @tagName(f));
    const R = Result(f, @TypeOf(args));
    if (R == void) {
        if (@call(.auto, func, .{fz} ++ args) != 0) return error.MuPdf;
    } else {
        var out: R = undefined;
        if (@call(.auto, func, .{fz} ++ args ++ .{&out}) != 0) return error.MuPdf;
        return out;
    }
}

pub fn Result(comptime f: @TypeOf(.enum_literal), comptime Args: type) type {
    const params = @typeInfo(@TypeOf(@field(c, "tpz_" ++ @tagName(f)))).@"fn".param_types;
    const n = @typeInfo(Args).@"struct".field_names.len;
    return if (params.len == n + 1) void else @typeInfo(params[n + 1].?).pointer.child;
}

/// Fail with `msg` for `caughtMessage`, as if MuPDF had thrown
pub fn fail(fz: *Context, msg: [*:0]const u8) Error {
    _ = c.tpz_fail(fz, msg);
    return error.MuPdf;
}

/// PDF name `n`, as MuPDF's PDF_NAME(n)
pub fn pdfName(comptime n: []const u8) *c.pdf_obj {
    return @ptrFromInt(@field(c, "PDF_ENUM_NAME_" ++ n));
}

pub const Obj = c.pdf_obj;

/// The value of PDF name `key` in dictionary `obj`
pub fn get(fz: *Context, obj: ?*Obj, comptime key: []const u8) Error!?*Obj {
    return call(fz, .pdf_dict_get, .{ obj, pdfName(key) });
}

/// The value at `path` ("Root/AcroForm/Fields"…) from dictionary `obj`
pub fn getPath(fz: *Context, obj: ?*Obj, path: [*:0]const u8) Error!?*Obj {
    return call(fz, .pdf_dict_getp, .{ obj, path });
}

/// Whether `obj` is PDF name `n`
pub fn isName(fz: *Context, obj: ?*Obj, comptime n: []const u8) Error!bool {
    return try call(fz, .pdf_name_eq, .{ obj, pdfName(n) }) != 0;
}

/// The name `obj` is, "" if it is none
pub fn toName(fz: *Context, obj: ?*Obj) Error![:0]const u8 {
    return std.mem.span(try call(fz, .pdf_to_name, .{obj}));
}

/// The length of array `obj`, 0 if it is none
pub fn arrayLen(fz: *Context, obj: ?*Obj) Error!usize {
    return @intCast(try call(fz, .pdf_array_len, .{obj}));
}

/// Form field flags, /Ff (PDF 32000 tables 221 and 228)
pub const ff_read_only: i64 = 1 << 0;
pub const ff_required: i64 = 1 << 1;
pub const ff_multiline: i64 = 1 << 12;
pub const ff_no_toggle_to_off: i64 = 1 << 14;
pub const ff_radio: i64 = 1 << 15;
pub const ff_combo: i64 = 1 << 17;

/// The form's top-level fields, null if it has none
pub fn formFields(fz: *Context, pdf: *c.pdf_document) Error!?*Obj {
    return getPath(fz, try call(fz, .pdf_trailer, .{pdf}), "Root/AcroForm/Fields");
}

/// `bytes` parsed as XML, namespace prefixes dropped; free with fz_drop_xml
pub fn parseXml(fz: *Context, bytes: []const u8, preserve_white: bool) Error!*c.fz_xml {
    const buf = (try call(fz, .fz_new_buffer_from_copied_data, .{ bytes.ptr, bytes.len })).?;
    defer c.fz_drop_buffer(fz, buf);
    return (try call(fz, .fz_parse_xml, .{ buf, @as(c_int, @intFromBool(preserve_white)) })).?;
}

pub fn arrayGet(fz: *Context, obj: ?*Obj, i: usize) Error!?*Obj {
    return call(fz, .pdf_array_get, .{ obj, @as(c_int, @intCast(i)) });
}

/// A Redact mark's fill once applied (its /IC, which MuPDF's interior-color calls refuse
/// for Redact), null for none
pub fn redactFill(fz: *Context, annot: *c.pdf_annot) Error!?[3]f32 {
    const ic = try get(fz, c.pdf_annot_obj(fz, annot), "IC");
    const n = try arrayLen(fz, ic);
    if (n != 1 and n != 3 and n != 4) return null;
    var color: [4]f32 = @splat(0);
    for (0..n) |i| color[i] = try call(fz, .pdf_to_real, .{try arrayGet(fz, ic, i)});
    return try toRgb(fz, @intCast(n), color);
}

fn findAnnotItem(fz: *Context, page: *c.pdf_page, obj_num: i32) ?AnnotsInOrder.Item {
    var a = c.pdf_first_annot(fz, page);
    while (a) |annot| : (a = c.pdf_next_annot(fz, annot)) {
        if (c.pdf_to_num(fz, c.pdf_annot_obj(fz, annot)) == obj_num) return .{ .annot = annot, .is_widget = false };
    }
    var w = c.pdf_first_widget(fz, page);
    while (w) |widget| : (w = c.pdf_next_widget(fz, widget)) {
        if (c.pdf_to_num(fz, c.pdf_annot_obj(fz, widget)) == obj_num) return .{ .annot = widget, .is_widget = true };
    }
    return null;
}

/// The form field widget `obj` belongs to, which holds its name: itself, or the nearest
/// parent with a /T, as a radio button's group
pub fn fieldOf(fz: *Context, obj: *Obj) Error!*Obj {
    var field = obj;
    // Deeper is taken for a loop
    for (0..32) |_| {
        if (try get(fz, field, "T") != null) break;
        field = try get(fz, field, "Parent") orelse break;
    }
    return field;
}

/// Mark `field` and the fields and widgets under it as changed, so MuPDF redraws them;
/// a changed key alone doesn't. MuPDF's pdf_field_mark_dirty does this but is private.
pub fn markFieldDirty(fz: *Context, field: ?*Obj, depth: usize) Error!void {
    if (depth > 32) return;
    try call(fz, .pdf_dirty_obj, .{field});
    const kids = try get(fz, field, "Kids");
    for (0..try arrayLen(fz, kids)) |i| try markFieldDirty(fz, try arrayGet(fz, kids, i), depth + 1);
}

/// How far widget `annot` is drawn turned, counter-clockwise: its /MK /R, else its page's
/// /Rotate, as a widget upright on a page stored turned is
pub fn widgetTurn(fz: *Context, annot: *c.pdf_annot) Error!i32 {
    const obj = c.pdf_annot_obj(fz, annot);
    if (try get(fz, try get(fz, obj, "MK"), "R")) |r| return @mod(try call(fz, .pdf_to_int, .{r}), 360);
    const page = c.pdf_annot_page(fz, annot) orelse return 0;
    return pageTurn(fz, page);
}

/// The page's /Rotate, from 0 to 270
fn pageTurn(fz: *Context, page: *c.pdf_page) Error!i32 {
    return @mod(try call(fz, .pdf_to_int, .{try call(fz, .pdf_dict_get_inheritable, .{ page.obj, pdfName("Rotate") })}), 360);
}

/// Give a new widget on `page` the page's /Rotate as its /MK /R, so MuPDF draws it
/// upright as the page shows
pub fn turnWithPage(fz: *Context, page: *c.pdf_page, obj: ?*Obj) Error!void {
    const rotate = try pageTurn(fz, page);
    if (rotate == 0) return;
    const mk = try get(fz, obj, "MK") orelse (try call(fz, .pdf_dict_put_dict, .{ obj, pdfName("MK"), @as(c_int, 1) })).?;
    try call(fz, .pdf_dict_put_int, .{ mk, pdfName("R"), @as(i64, rotate) });
}

/// Redraw the changed widgets of `field`, or of every field if null, on pages not open.
/// MuPDF redraws a widget when its page next loads, but a document saved before then
/// keeps the old look.
pub fn redrawWidgets(fz: *Context, pdf: *c.pdf_document, field: ?*Obj) Error!void {
    const count: usize = @intCast(try call(fz, .pdf_count_pages, .{pdf}));
    var pages: [32]c_int = undefined;
    var n: usize = 0;
    const some = if (field) |f| try widgetPages(fz, pdf, f, &pages, &n, 0) else false;
    for (0..if (some) n else count) |i| {
        const index: c_int = if (some) pages[i] else @intCast(i);
        const page = try call(fz, .pdf_load_page, .{ pdf, index }) orelse continue;
        defer c.pdf_drop_page(fz, page);
        try call(fz, .pdf_update_page, .{page});
    }
}

/// Add the pages `field`'s widgets are on to `pages`; false if some page is unknown or
/// they don't fit, so all must be redrawn
fn widgetPages(fz: *Context, pdf: *c.pdf_document, field: *Obj, pages: []c_int, n: *usize, depth: usize) Error!bool {
    if (depth > 32) return false;
    if (try get(fz, field, "Kids")) |kids| {
        for (0..try arrayLen(fz, kids)) |i| {
            const kid = try arrayGet(fz, kids, i) orelse continue;
            if (!try widgetPages(fz, pdf, kid, pages, n, depth + 1)) return false;
        }
        return true;
    }
    const page = try get(fz, field, "P") orelse return false;
    const index = try call(fz, .pdf_lookup_page_number, .{ pdf, page });
    if (index < 0) return false;
    if (std.mem.findScalar(c_int, pages[0..n.*], index) != null) return true;
    if (n.* == pages.len) return false;
    pages[n.*] = index;
    n.* += 1;
    return true;
}

/// Annotation or form widget `obj_num` of `page` (MuPDF lists them apart); never throws
pub fn findAnnot(fz: *Context, page: *c.pdf_page, obj_num: i32) ?*c.pdf_annot {
    return if (findAnnotItem(fz, page, obj_num)) |item| item.annot else null;
}

/// A page's annotations and widgets bottom to top in /Annots order, as Acrobat draws
/// them; MuPDF lists widgets apart and draws them above other annotations
pub const AnnotsInOrder = struct {
    fz: *Context,
    page: *c.pdf_page,
    annots: ?*Obj,
    count: usize,
    next_index: usize = 0,

    pub const Item = struct { annot: *c.pdf_annot, is_widget: bool };

    pub fn init(fz: *Context, page: *c.pdf_page) Error!AnnotsInOrder {
        const annots = try get(fz, page.obj, "Annots");
        return .{ .fz = fz, .page = page, .annots = annots, .count = try arrayLen(fz, annots) };
    }

    pub fn next(self: *AnnotsInOrder) Error!?Item {
        const fz = self.fz;
        while (self.next_index < self.count) {
            const i = self.next_index;
            self.next_index += 1;
            const raw = try arrayGet(fz, self.annots, i) orelse continue;
            const num = c.pdf_to_num(fz, raw);
            if (num != 0) {
                if (findAnnotItem(fz, self.page, num)) |item| return item;
                continue;
            }
            const obj = try call(fz, .pdf_resolve_indirect, .{raw}) orelse continue;
            var a = c.pdf_first_annot(fz, self.page);
            while (a) |annot| : (a = c.pdf_next_annot(fz, annot)) {
                if (try call(fz, .pdf_resolve_indirect, .{c.pdf_annot_obj(fz, annot)}) == obj) return .{ .annot = annot, .is_widget = false };
            }
            var w = c.pdf_first_widget(fz, self.page);
            while (w) |widget| : (w = c.pdf_next_widget(fz, widget)) {
                if (try call(fz, .pdf_resolve_indirect, .{c.pdf_annot_obj(fz, widget)}) == obj) return .{ .annot = widget, .is_widget = true };
            }
        }
        return null;
    }
};

/// Lock for MuPDF callbacks, which get no `Io` for an `Io.Mutex`: a pthread mutex, an SRW
/// lock on Windows, or nothing on WASI, which has one thread. Needs no deinit
pub const Mutex = struct {
    impl: Impl = .{},

    const windows = std.os.windows;
    const Impl = switch (builtin.os.tag) {
        .windows => windows.SRWLOCK,
        .wasi => struct {},
        else => std.c.pthread_mutex_t,
    };

    pub fn lock(m: *Mutex) void {
        switch (builtin.os.tag) {
            .windows => windows.ntdll.RtlAcquireSRWLockExclusive(&m.impl),
            .wasi => {},
            else => _ = std.c.pthread_mutex_lock(&m.impl),
        }
    }

    pub fn unlock(m: *Mutex) void {
        switch (builtin.os.tag) {
            .windows => windows.ntdll.RtlReleaseSRWLockExclusive(&m.impl),
            .wasi => {},
            else => _ = std.c.pthread_mutex_unlock(&m.impl),
        }
    }
};

/// A MuPDF context for one thread. The root owns the locks shared with its clones
/// (allocation, resource store, glyphs)
pub const Ctx = struct {
    fz: *Context,
    /// Null in a clone
    locks: ?*Locks,

    const Locks = struct {
        mutexes: [c.FZ_LOCK_MAX]Mutex = @splat(.{}),
        fz: c.fz_locks_context = undefined,

        fn lock(user: ?*anyopaque, i: c_int) callconv(.c) void {
            const locks: *Locks = @ptrCast(@alignCast(user));
            locks.mutexes[@intCast(i)].lock();
        }

        fn unlock(user: ?*anyopaque, i: c_int) callconv(.c) void {
            const locks: *Locks = @ptrCast(@alignCast(user));
            locks.mutexes[@intCast(i)].unlock();
        }
    };

    const gpa = std.heap.c_allocator;

    fn quiet(_: ?*anyopaque, _: [*c]const u8) callconv(.c) void {}

    fn wrap(fz: *Context, locks: ?*Locks) ?*Ctx {
        const ctx = gpa.create(Ctx) catch return null;
        ctx.* = .{ .fz = fz, .locks = locks };
        c.fz_set_warning_callback(fz, quiet, null);
        c.fz_set_error_callback(fz, quiet, null);
        return ctx;
    }

    /// A root context for all document types, its store capped at `max_store` bytes (0 for
    /// MuPDF's default). Free with `deinit`
    pub fn init(max_store: usize) ?*Ctx {
        const locks = gpa.create(Locks) catch return null;
        locks.* = .{};
        locks.fz = .{ .user = locks, .lock = Locks.lock, .unlock = Locks.unlock };
        const store = if (max_store > 0) max_store else c.FZ_STORE_DEFAULT;
        const fz = c.fz_new_context_imp(null, &locks.fz, store, version) orelse {
            gpa.destroy(locks);
            return null;
        };
        const ctx = wrap(fz, locks) orelse {
            c.fz_drop_context(fz);
            gpa.destroy(locks);
            return null;
        };
        call(fz, .fz_register_document_handlers, .{}) catch {
            ctx.deinit();
            return null;
        };
        return ctx;
    }

    /// A context for another thread sharing `root`'s store; free it before `root`
    pub fn clone(root: *Ctx) ?*Ctx {
        const fz = c.fz_clone_context(root.fz) orelse return null;
        return wrap(fz, null) orelse {
            c.fz_drop_context(fz);
            return null;
        };
    }

    pub fn deinit(ctx: *Ctx) void {
        c.fz_drop_context(ctx.fz);
        if (ctx.locks) |locks| {
            gpa.destroy(locks);
        }
        gpa.destroy(ctx);
    }
};

/// The message of the last error MuPDF threw in `ctx`, or a shim call failed with
pub fn caughtMessage(ctx: *Ctx) [:0]const u8 {
    return std.mem.span(c.fz_caught_message(ctx.fz));
}

pub fn context(ctx: *Ctx) *Context {
    return ctx.fz;
}

pub fn keepDisplayList(ctx: *Ctx, dl: *c.fz_display_list) ?*c.fz_display_list {
    return c.fz_keep_display_list(context(ctx), dl);
}

pub fn dropDisplayList(ctx: *Ctx, dl: *c.fz_display_list) void {
    c.fz_drop_display_list(context(ctx), dl);
}

pub fn boundDisplayList(ctx: *Ctx, dl: *c.fz_display_list) Rect {
    return c.fz_bound_display_list(context(ctx), dl);
}

pub fn dropStext(ctx: *Ctx, st: *c.fz_stext_page) void {
    c.fz_drop_stext_page(context(ctx), st);
}

/// A copy of `buf`'s bytes; drops `buf`
pub fn takeBuffer(fz: *Context, allocator: Allocator, buf: *c.fz_buffer) Allocator.Error![]u8 {
    defer c.fz_drop_buffer(fz, buf);
    var data: [*c]u8 = undefined;
    const len = c.fz_buffer_storage(fz, buf, &data);
    if (len == 0 or data == null) return allocator.alloc(u8, 0);
    return allocator.dupe(u8, data[0..len]);
}

/// A copy of `text`, freeing `text`; null if empty
pub fn takeString(fz: *Context, allocator: Allocator, text: [*:0]u8) Allocator.Error!?[:0]u8 {
    defer c.fz_free(fz, text);
    const s = std.mem.span(text);
    return if (s.len == 0) null else try allocator.dupeSentinel(u8, s, 0);
}

/// `image`'s embedded bytes if it is a JPEG, usable without re-encoding
pub fn embeddedJpeg(ctx: *Ctx, image: *Image) ?[]const u8 {
    const cbuf = c.fz_compressed_image_buffer(context(ctx), image);
    if (cbuf == null or cbuf.*.buffer == null or cbuf.*.params.type != c.FZ_IMAGE_JPEG) return null;
    var data: [*c]u8 = undefined;
    const len = c.fz_buffer_storage(context(ctx), cbuf.*.buffer, &data);
    if (len == 0 or data == null) return null;
    return data[0..len];
}

/// Each text or image block of a page, inside structure blocks too, in reading order
pub const Blocks = struct {
    it: c.fz_stext_page_block_iterator,

    pub fn init(page: *StextPage) Blocks {
        return .{ .it = c.fz_stext_page_block_iterator_begin_dfs(page) };
    }

    pub fn next(self: *Blocks) ?*c.fz_stext_block {
        if (c.fz_stext_page_block_iterator_eod_dfs(self.it) != 0) return null;
        const block = self.it.block;
        self.it = c.fz_stext_page_block_iterator_next_dfs(self.it);
        return block;
    }
};

// ---- Structured text lookups ----

pub const SelectMode = enum(c_int) {
    chars = c.FZ_SELECT_CHARS,
    words = c.FZ_SELECT_WORDS,
    lines = c.FZ_SELECT_LINES,
};

/// Widen the selection from `a` to `b`, in place, to whole words or lines
pub fn snapSelection(ctx: *Ctx, page: *StextPage, a: *Point, b: *Point, mode: SelectMode) void {
    _ = c.fz_snap_selection(context(ctx), page, a, b, @backingInt(mode));
}

/// Highlight rectangles for the text from `a` to `b`
pub fn highlightSelection(allocator: Allocator, ctx: *Ctx, page: *StextPage, a: Point, b: Point) Allocator.Error![]Rect {
    var quads: [1024]c.fz_quad = undefined;
    const n: usize = @intCast(c.fz_highlight_selection(context(ctx), page, a, b, &quads, quads.len));
    const rects = try allocator.alloc(Rect, n);
    for (quads[0..n], rects) |q, *r| r.* = c.fz_rect_from_quad(q);
    return rects;
}

/// One rectangle per line around its characters in `area`, as fz_copy_rectangle selects
/// them; top-level blocks only
pub fn highlightArea(allocator: Allocator, page: *StextPage, area: Rect) Allocator.Error![]Rect {
    var rects: std.ArrayList(Rect) = .empty;
    errdefer rects.deinit(allocator);
    var block = page.first_block;
    while (block != null) : (block = block.*.next) {
        if (block.*.type != c.FZ_STEXT_BLOCK_TEXT) continue;
        var line = block.*.u.t.first_line;
        while (line != null) : (line = line.*.next) {
            var r = c.fz_empty_rect;
            var ch = line.*.first_char;
            while (ch != null) : (ch = ch.*.next) {
                const cr = c.fz_rect_from_quad(ch.*.quad);
                if (c.fz_is_empty_rect(intersectRect(cr, area)) == 0) r = c.fz_union_rect(r, cr);
            }
            if (c.fz_is_empty_rect(r) == 0) try rects.append(allocator, r);
        }
    }
    return rects.toOwnedSlice(allocator);
}

pub fn isSpace(char: u21) bool {
    return switch (char) {
        ' ', 0xA0, 0x2000...0x200A, 0x202F, 0x205F, 0x3000 => true,
        else => false,
    };
}

/// Spaces, tabs and line breaks
pub fn isBlank(char: u21) bool {
    return char == '\t' or char == '\n' or char == '\r' or isSpace(char);
}

/// Whether `page` has any character but spaces
pub fn hasText(page: *StextPage) bool {
    var blocks: Blocks = .init(page);
    while (blocks.next()) |block| {
        if (block.type != c.FZ_STEXT_BLOCK_TEXT) continue;
        var line = block.u.t.first_line;
        while (line != null) : (line = line.*.next) {
            var ch = line.*.first_char;
            while (ch != null) : (ch = ch.*.next) {
                const u = std.math.cast(u21, ch.*.c) orelse return true;
                if (!isBlank(u)) return true;
            }
        }
    }
    return false;
}

/// The line of text holding `p`
pub fn lineAt(page: *StextPage, p: Point) ?*StextLine {
    return (textAt(page, p) orelse return null).line;
}

/// A line of text and the block it is in
pub const TextHit = struct { block: *c.fz_stext_block, line: *StextLine };

/// The line of text holding `p`, and its block
pub fn textAt(page: *StextPage, p: Point) ?TextHit {
    var blocks: Blocks = .init(page);
    while (blocks.next()) |block| {
        if (block.type != c.FZ_STEXT_BLOCK_TEXT or isPointInsideRect(p, block.bbox) == 0) continue;
        var line = block.u.t.first_line;
        while (line != null) : (line = line.*.next) {
            if (isPointInsideRect(p, line.*.bbox) != 0) return .{ .block = block, .line = line };
        }
    }
    return null;
}

/// The topmost image holding `p` (the last, as later ones draw over earlier)
pub fn imageAt(page: *StextPage, p: Point) ?*Image {
    var found: ?*Image = null;
    var blocks: Blocks = .init(page);
    while (blocks.next()) |block| {
        if (block.type == c.FZ_STEXT_BLOCK_IMAGE and isPointInsideRect(p, block.bbox) != 0) found = block.u.i.image;
    }
    return found;
}

/// The text of the line a match begins on, and the byte range of the match in it
pub const MatchContext = struct { text: [:0]u8, start: usize, len: usize };

/// Lines of the match from `begin` on `begin_line` to `end` (inclusive) on `end_line`,
/// joined as the search does: with a space, or none after a hyphen
pub fn matchContext(allocator: Allocator, begin_line: *const StextLine, begin: *const StextChar, end_line: *const StextLine, end: *const StextChar) Allocator.Error!MatchContext {
    var text: std.ArrayList(u8) = .empty;
    errdefer text.deinit(allocator);
    var start: usize = 0;
    var stop: ?usize = null;
    var line: ?*const StextLine = begin_line;
    while (line) |l| : (line = if (l == end_line) null else l.next) {
        if (l != begin_line) {
            if (std.mem.endsWith(u8, text.items, "-")) text.items.len -= 1 else if (std.mem.endsWith(u8, text.items, "\u{AD}")) text.items.len -= 2 else try text.append(allocator, ' ');
        }
        var ch = l.first_char;
        while (ch != null) : (ch = ch.*.next) {
            if (ch == begin) start = text.items.len;
            try appendRune(allocator, &text, ch.*.c);
            if (ch == end) stop = text.items.len;
        }
    }
    const len = @min(stop orelse text.items.len, text.items.len) - start;
    return .{ .text = try text.toOwnedSliceSentinel(allocator, 0), .start = start, .len = len };
}

/// The UTF-8 text of `line`
pub fn lineText(allocator: Allocator, line: *const StextLine) Allocator.Error![:0]u8 {
    var text: std.ArrayList(u8) = .empty;
    errdefer text.deinit(allocator);
    var ch = line.first_char;
    while (ch != null) : (ch = ch.*.next) try appendRune(allocator, &text, ch.*.c);
    return text.toOwnedSliceSentinel(allocator, 0);
}

pub fn appendRune(allocator: Allocator, text: *std.ArrayList(u8), rune: c_int) Allocator.Error!void {
    const replacement = std.unicode.replacement_character;
    var buf: [4]u8 = undefined;
    const n = std.unicode.utf8Encode(std.math.cast(u21, rune) orelse replacement, &buf) catch
        std.unicode.utf8Encode(replacement, &buf) catch unreachable;
    try text.appendSlice(allocator, buf[0..n]);
}
