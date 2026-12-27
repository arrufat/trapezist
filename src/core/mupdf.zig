//! MuPDF bindings. MuPDF errors longjmp past Zig frames (UB), so any throwing call goes
//! through `call`; only non-throwing functions are called directly.

const std = @import("std");
const Allocator = std.mem.Allocator;
const c = @import("mupdf_c");
const geometry = @import("geometry.zig");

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

pub fn fzRect(r: geometry.RectPt) Rect {
    return .{ .x0 = r.x0, .y0 = r.y0, .x1 = r.x1, .y1 = r.y1 };
}

pub fn rectPt(r: Rect) geometry.RectPt {
    return .{ .x0 = r.x0, .y0 = r.y0, .x1 = r.x1, .y1 = r.y1 };
}

pub fn scaleAbout(sx: f32, sy: f32, ox: f32, oy: f32) Matrix {
    return c.fz_concat(c.fz_concat(c.fz_translate(-ox, -oy), c.fz_scale(sx, sy)), c.fz_translate(ox, oy));
}

/// Clockwise rotation in degrees about (cx, cy) with y pointing down.
pub fn rotateAbout(degrees: f32, cx: f32, cy: f32) Matrix {
    return c.fz_concat(c.fz_concat(c.fz_translate(-cx, -cy), c.fz_rotate(degrees)), c.fz_translate(cx, cy));
}

const isPointInsideRect = c.fz_is_point_inside_rect;

pub const version = c.FZ_VERSION;

/// False in builds against MuPDF's Android AAR, which omits pdf_recolor_page.
pub const can_recolor = @hasDecl(c, "tpz_pdf_recolor_page");

pub fn parseDate(fz: *Context, text: [*:0]const u8) ?i64 {
    const t = c.pdf_parse_date(fz, text);
    return if (t > 0) t else null;
}

pub fn formatDate(fz: *Context, time: i64, buf: []u8) ?[:0]const u8 {
    const text = c.pdf_format_date(fz, time, buf.ptr, buf.len) orelse return null;
    return std.mem.span(text);
}

pub fn isBase14Font(fz: *Context, name: [*:0]const u8) bool {
    var len: c_int = undefined;
    return c.fz_lookup_base14_font(fz, name, &len) != null;
}

/// Returns the image's natural size in PDF points (72 dpi, defaulting to 96 dpi when unset).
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

pub const SystemFont = struct { path: [:0]u8, index: c_int };

/// Optional platform font lookup by PostScript name; caller frees `path`. Main thread only.
pub var findSystemFont: ?*const fn (allocator: Allocator, name: []const u8) ?SystemFont = null;

/// Strip an "ABCDEF+" subset prefix. Kept over `pdf_clean_font_name` because MuPDF returns
/// the prefixed name unchanged for non-Base14 fonts.
pub fn withoutSubsetPrefix(font_name: []const u8) []const u8 {
    const prefixed = font_name.len > 6 and font_name[6] == '+' and for (font_name[0..6]) |ch| {
        if (ch < 'A' or ch > 'Z') break false;
    } else true;
    return if (prefixed) font_name[7..] else font_name;
}

/// Longest prefix of `text` of at most `max_bytes` bytes that does not split a UTF-8 sequence.
pub fn utf8Prefix(text: []const u8, max_bytes: usize) []const u8 {
    if (text.len <= max_bytes) return text;
    var end = max_bytes;
    while (end > 0 and (text[end] & 0xC0) == 0x80) end -= 1;
    return text[0..end];
}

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

    pub fn like(fz: *Context, font: *c.fz_font, pdf_flags: ?c_int) [*:0]const u8 {
        const style: Style = .of(fz, font, pdf_flags);
        return styled(@backingInt(style.family), style.bold, style.italic);
    }

    pub fn styled(family: usize, bold: bool, italic: bool) [*:0]const u8 {
        const names: [3][4][*:0]const u8 = .{
            .{ "Helvetica", "Helvetica-Bold", "Helvetica-Oblique", "Helvetica-BoldOblique" },
            .{ "Times-Roman", "Times-Bold", "Times-Italic", "Times-BoldItalic" },
            .{ "Courier", "Courier-Bold", "Courier-Oblique", "Courier-BoldOblique" },
        };
        return names[family][@as(usize, @intFromBool(bold)) + 2 * @as(usize, @intFromBool(italic))];
    }

    pub const Style = struct {
        family: enum { sans, serif, mono },
        bold: bool,
        italic: bool,

        /// Checks name first because MuPDF treats fonts without a family class (e.g. subsets)
        /// as serif; falls back to PDF font descriptor flags (bit 1 = Serif), else sans.
        pub fn of(fz: *Context, font: *c.fz_font, pdf_flags: ?c_int) Style {
            const font_name = std.mem.span(c.fz_font_name(fz, font));
            return .{
                .family = if (c.fz_font_is_monospaced(fz, font) != 0 or hasAny(font_name, &.{ "mono", "courier", "code", "consol", "typewriter" }))
                    .mono
                else if (hasAny(font_name, &.{ "sans", "helvet", "arial", "gothic", "grotesk" }))
                    .sans
                else if (hasAny(font_name, &.{ "serif", "times", "roman", "slab", "garamond", "georgia", "minion", "palatino", "cambria" }) or
                    hasAny(font_name, &.{ "nimbusrom", "cmr", "charter", "utopia", "bookman", "schlbk", "schoolbook", "baskerville", "libertine" }))
                    .serif
                else if (pdf_flags) |flags|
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

    /// Standard /DA font abbreviations from pdf-appearance.c.
    pub fn fromDa(abbr: []const u8) Base14 {
        const names = [_]struct { []const u8, Base14 }{ .{ "TiRo", .times }, .{ "Cour", .courier }, .{ "Symb", .symbol }, .{ "ZaDb", .dingbats } };
        for (names) |n| if (std.mem.eql(u8, abbr, n[0])) return n[1];
        return .helvetica;
    }
};

/// Add one line of UTF-8 `text` to `tx` at `size` pt, flipped for y-down appearance space.
pub fn showString(fz: *Context, tx: *c.fz_text, font: *c.fz_font, text: [*:0]const u8, size: f32) Error!f32 {
    const trm: Matrix = .{ .a = size, .b = 0, .c = 0, .d = -size, .e = 0, .f = 0 };
    const end = try call(fz, .fz_show_string, .{ tx, font, trm, text, @as(c_int, 0), @as(c_int, 0), @as(c.fz_bidi_direction, c.FZ_BIDI_LTR), @as(c.fz_text_language, c.FZ_LANG_UNSET) });
    return end.e;
}

/// Subsets retain empty slots for omitted glyphs, which MuPDF bounds by a degenerate box.
pub fn hasOutline(fz: *Context, font: *c.fz_font, gid: c_int) Error!bool {
    const box = try call(fz, .fz_bound_glyph, .{ font, gid, c.fz_identity });
    return box.x1 - box.x0 > 1e-4 and box.y1 - box.y0 > 1e-4;
}

/// Returns width in points of UTF-8 `text` rendered in `font` at `size` pt.
pub fn textWidth(fz: *Context, font: *c.fz_font, text: [*:0]const u8, size: f32) Error!f32 {
    const tx = try call(fz, .fz_new_text, .{}) orelse return fail(fz, "Out of memory");
    defer c.fz_drop_text(fz, tx);
    return showString(fz, tx, font, text, size);
}

/// Converts a 1-component (gray), 3-component (RGB), or 4-component (CMYK) PDF color to sRGB `[0, 1]`.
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

/// Drop MuPDF's added-resource tables after undo/redo/abandon so freed object numbers
/// reused by later operations are not aliased by stale font/image/colorspace entries.
pub fn forgetAddedResources(fz: *Context, pdf: *c.pdf_document) void {
    c.pdf_drop_resource_tables(fz, pdf);
    pdf.resources = .{};
}

pub const Error = error{MuPdf};

/// Invoke `tpz_<f>` under `fz_try` so MuPDF longjmps never cross Zig frames.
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

pub fn fail(fz: *Context, msg: [*:0]const u8) Error {
    _ = c.tpz_fail(fz, msg);
    return error.MuPdf;
}

pub fn pdfName(comptime n: []const u8) *c.pdf_obj {
    return @ptrFromInt(@field(c, "PDF_ENUM_NAME_" ++ n));
}

pub const Obj = c.pdf_obj;

pub fn get(fz: *Context, obj: ?*Obj, comptime key: []const u8) Error!?*Obj {
    return call(fz, .pdf_dict_get, .{ obj, pdfName(key) });
}

pub fn dictLen(fz: *Context, dict: ?*Obj) Error!usize {
    if (dict == null) return 0;
    return @intCast(try call(fz, .pdf_dict_len, .{dict}));
}

pub fn getPath(fz: *Context, obj: ?*Obj, path: [*:0]const u8) Error!?*Obj {
    return call(fz, .pdf_dict_getp, .{ obj, path });
}

pub fn isName(fz: *Context, obj: ?*Obj, comptime n: []const u8) Error!bool {
    return try call(fz, .pdf_name_eq, .{ obj, pdfName(n) }) != 0;
}

pub fn toName(fz: *Context, obj: ?*Obj) Error![:0]const u8 {
    return std.mem.span(try call(fz, .pdf_to_name, .{obj}));
}

pub fn arrayLen(fz: *Context, obj: ?*Obj) Error!usize {
    return @intCast(try call(fz, .pdf_array_len, .{obj}));
}

pub fn formFields(fz: *Context, pdf: *c.pdf_document) Error!?*Obj {
    return getPath(fz, try call(fz, .pdf_trailer, .{pdf}), "Root/AcroForm/Fields");
}

/// Parses UTF-8 XML `bytes` into an owned MuPDF XML tree; caller drops with `fz_drop_xml`.
pub fn parseXml(fz: *Context, bytes: []const u8, preserve_white: bool) Error!*c.fz_xml {
    const buf = (try call(fz, .fz_new_buffer_from_copied_data, .{ bytes.ptr, bytes.len })).?;
    defer c.fz_drop_buffer(fz, buf);
    return (try call(fz, .fz_parse_xml, .{ buf, @as(c_int, @intFromBool(preserve_white)) })).?;
}

pub fn arrayGet(fz: *Context, obj: ?*Obj, i: usize) Error!?*Obj {
    return call(fz, .pdf_array_get, .{ obj, @as(c_int, @intCast(i)) });
}

/// Read Redact /IC directly because MuPDF's interior-color API rejects Redact annotations.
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

/// Nearest ancestor (or self) carrying `/T`, capped at depth 32 to avoid cycles.
pub fn fieldOf(fz: *Context, obj: *Obj) Error!*Obj {
    var field = obj;
    for (0..32) |_| {
        if (try get(fz, field, "T") != null) break;
        field = try get(fz, field, "Parent") orelse break;
    }
    return field;
}

/// Mirrors MuPDF's private `pdf_field_mark_dirty` so widget appearances are regenerated.
pub fn markFieldDirty(fz: *Context, field: ?*Obj, depth: usize) Error!void {
    if (depth > 32) return;
    try call(fz, .pdf_dirty_obj, .{field});
    const kids = try get(fz, field, "Kids");
    for (0..try arrayLen(fz, kids)) |i| try markFieldDirty(fz, try arrayGet(fz, kids, i), depth + 1);
}

/// Returns the widget's rotation in degrees (`[0, 360)`), from `/MK /R` or inherited page `/Rotate`.
pub fn widgetTurn(fz: *Context, annot: *c.pdf_annot) Error!i32 {
    const obj = c.pdf_annot_obj(fz, annot);
    if (try get(fz, try get(fz, obj, "MK"), "R")) |r| return @mod(try call(fz, .pdf_to_int, .{r}), 360);
    const page = c.pdf_annot_page(fz, annot) orelse return 0;
    return pageTurn(fz, page);
}

fn pageTurn(fz: *Context, page: *c.pdf_page) Error!i32 {
    return @mod(try call(fz, .pdf_to_int, .{try call(fz, .pdf_dict_get_inheritable, .{ page.obj, pdfName("Rotate") })}), 360);
}

/// Copies page `/Rotate` onto `obj`'s `/MK /R` so the widget renders upright on rotated pages.
pub fn turnWithPage(fz: *Context, page: *c.pdf_page, obj: ?*Obj) Error!void {
    const rotate = try pageTurn(fz, page);
    if (rotate == 0) return;
    const mk = try get(fz, obj, "MK") orelse (try call(fz, .pdf_dict_put_dict, .{ obj, pdfName("MK"), @as(c_int, 1) })).?;
    try call(fz, .pdf_dict_put_int, .{ mk, pdfName("R"), @as(i64, rotate) });
}

/// Update widget appearances on pages holding `field` (or all pages if null). When
/// `resynthesize` is true, forces appearance regeneration even if widgets were not dirtied.
pub fn redrawWidgets(fz: *Context, pdf: *c.pdf_document, field: ?*Obj, resynthesize: bool) Error!void {
    const count: usize = @intCast(try call(fz, .pdf_count_pages, .{pdf}));
    var pages: [32]c_int = undefined;
    var n: usize = 0;
    const some = if (field) |f| try widgetPages(fz, pdf, f, &pages, &n, 0) else false;
    for (0..if (some) n else count) |i| {
        const index: c_int = if (some) pages[i] else @intCast(i);
        const page = try call(fz, .pdf_load_page, .{ pdf, index }) orelse continue;
        defer c.pdf_drop_page(fz, page);
        if (resynthesize) {
            var w = c.pdf_first_widget(fz, page);
            while (w) |widget| : (w = c.pdf_next_widget(fz, widget)) {
                c.pdf_annot_request_resynthesis(fz, widget);
                try call(fz, .pdf_update_annot, .{widget});
            }
        } else {
            try call(fz, .pdf_update_page, .{page});
        }
    }
}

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

/// Looks up an annotation or widget on `page` by PDF object number; returns null if absent.
pub fn findAnnot(fz: *Context, page: *c.pdf_page, obj_num: i32) ?*c.pdf_annot {
    return if (findAnnotItem(fz, page, obj_num)) |item| item.annot else null;
}

/// Iterates annotations and widgets together in `/Annots` z-order (MuPDF splits widgets out).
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

/// Per-thread MuPDF context; the root owns `locks` shared with clones and must outlive them.
pub const Ctx = struct {
    fz: *Context,
    locks: ?*Locks,

    const Locks = struct {
        io: std.Io,
        mutexes: [c.FZ_LOCK_MAX]std.Io.Mutex = @splat(.init),
        fz: c.fz_locks_context = undefined,

        fn lock(user: ?*anyopaque, i: c_int) callconv(.c) void {
            const locks: *Locks = @ptrCast(@alignCast(user));
            locks.mutexes[@intCast(i)].lockUncancelable(locks.io);
        }

        fn unlock(user: ?*anyopaque, i: c_int) callconv(.c) void {
            const locks: *Locks = @ptrCast(@alignCast(user));
            locks.mutexes[@intCast(i)].unlock(locks.io);
        }
    };

    const gpa = std.heap.c_allocator;

    pub fn quiet(_: ?*anyopaque, _: [*c]const u8) callconv(.c) void {}

    fn wrap(fz: *Context, locks: ?*Locks) ?*Ctx {
        const ctx = gpa.create(Ctx) catch return null;
        ctx.* = .{ .fz = fz, .locks = locks };
        c.fz_set_warning_callback(fz, quiet, null);
        c.fz_set_error_callback(fz, quiet, null);
        return ctx;
    }

    pub fn init(io: std.Io, max_store: usize) ?*Ctx {
        const locks = gpa.create(Locks) catch return null;
        locks.* = .{ .io = io };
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

/// Copies `buf`'s bytes into `allocator` and drops `buf`.
pub fn takeBuffer(fz: *Context, allocator: Allocator, buf: *c.fz_buffer) Allocator.Error![]u8 {
    defer c.fz_drop_buffer(fz, buf);
    var data: [*c]u8 = undefined;
    const len = c.fz_buffer_storage(fz, buf, &data);
    if (len == 0 or data == null) return allocator.alloc(u8, 0);
    return allocator.dupe(u8, data[0..len]);
}

/// Copies `text` into `allocator` and frees `text` with `fz_free`; returns null if empty.
pub fn takeString(fz: *Context, allocator: Allocator, text: [*:0]u8) Allocator.Error!?[:0]u8 {
    defer c.fz_free(fz, text);
    const s = std.mem.span(text);
    return if (s.len == 0) null else try allocator.dupeSentinel(u8, s, 0);
}

/// Returns borrowed raw JPEG bytes if `image` is backed by a compressed JPEG buffer, else null.
pub fn embeddedJpeg(ctx: *Ctx, image: *Image) ?[]const u8 {
    const cbuf = c.fz_compressed_image_buffer(context(ctx), image);
    if (cbuf == null or cbuf.*.buffer == null or cbuf.*.params.type != c.FZ_IMAGE_JPEG) return null;
    var data: [*c]u8 = undefined;
    const len = c.fz_buffer_storage(context(ctx), cbuf.*.buffer, &data);
    if (len == 0 or data == null) return null;
    return data[0..len];
}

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

pub const SelectMode = enum(c_int) {
    chars = c.FZ_SELECT_CHARS,
    words = c.FZ_SELECT_WORDS,
    lines = c.FZ_SELECT_LINES,
};

fn dot(a: Point, b: Point) f32 {
    return a.x * b.x + a.y * b.y;
}

fn midPoint(a: Point, b: Point) Point {
    return .{ .x = (a.x + b.x) * 0.5, .y = (a.y + b.y) * 0.5 };
}

fn lineDir(line: *const StextLine) Point {
    return if (dot(line.dir, line.dir) > 1e-6) line.dir else .{ .x = 1, .y = 0 };
}

fn intervalDist(x: f32, lo: f32, hi: f32) f32 {
    return @max(0, @max(lo - x, x - hi));
}

fn charSpan(ch: *const StextChar) [2]Point {
    const l = midPoint(ch.quad.ll, ch.quad.ul);
    const r = midPoint(ch.quad.lr, ch.quad.ur);
    return if (ch.bidi & 1 != 0) .{ r, l } else .{ l, r };
}

fn isRuneBlank(rune: c_int) bool {
    return isBlank(std.math.cast(u21, rune) orelse return false);
}

const LineDist = struct {
    v: f32 = std.math.inf(f32),
    h: f32 = std.math.inf(f32),
    mid: f32 = std.math.inf(f32),

    fn closerThan(a: LineDist, b: LineDist) bool {
        const tol: f32 = 1e-2;
        if ((a.v == 0) != (b.v == 0)) return a.v == 0;
        if (a.v == 0 and (a.h == 0) != (b.h == 0)) return a.h == 0;
        if (@abs(a.v - b.v) > tol) return a.v < b.v;
        if (@abs(a.h - b.h) > tol) return a.h < b.h;
        return a.mid < b.mid;
    }
};

const CharHit = struct { line: *StextLine, ch: *StextChar, idx: usize };

/// Nearest character to `q`, ranking exact line-box hits before same-row columns before vertical distance.
fn closestChar(page: *StextPage, q: Point) ?CharHit {
    var best_line: ?*StextLine = null;
    var best_idx: usize = 0;
    var best_len: usize = 0;
    var best_rel: i2 = 0;
    var best_dist: LineDist = .{};
    var idx: usize = 0;

    var blocks: Blocks = .init(page);
    while (blocks.next()) |block| {
        if (block.type != c.FZ_STEXT_BLOCK_TEXT) continue;
        var line = block.u.t.first_line;
        while (line != null) : (line = line.*.next) {
            if (line.*.first_char == null) continue;
            const hdir = lineDir(line.?);
            const vdir: Point = .{ .x = -hdir.y, .y = hdir.x };
            var h0: f32 = std.math.inf(f32);
            var h1: f32 = -std.math.inf(f32);
            var v0: f32 = std.math.inf(f32);
            var v1: f32 = -std.math.inf(f32);
            var len: usize = 0;
            var ch = line.*.first_char;
            while (ch != null) : (ch = ch.*.next) {
                for ([4]Point{ ch.*.quad.ul, ch.*.quad.ur, ch.*.quad.ll, ch.*.quad.lr }) |pt| {
                    h0 = @min(h0, dot(pt, hdir));
                    h1 = @max(h1, dot(pt, hdir));
                    v0 = @min(v0, dot(pt, vdir));
                    v1 = @max(v1, dot(pt, vdir));
                }
                len += 1;
            }
            const hq = dot(q, hdir);
            const vq = dot(q, vdir);
            const dist: LineDist = .{
                .v = intervalDist(vq, v0, v1),
                .h = intervalDist(hq, h0, h1),
                .mid = @abs(vq - (v0 + v1) * 0.5),
            };
            if (best_line == null or dist.closerThan(best_dist)) {
                best_line = line;
                best_idx = idx;
                best_len = len;
                best_rel = if (vq < v0) -1 else if (vq > v1) 1 else 0;
                best_dist = dist;
            }
            idx += len;
        }
    }

    const line = best_line orelse return null;
    if (best_rel < 0) return .{ .line = line, .ch = line.first_char, .idx = best_idx };
    if (best_rel > 0) return .{ .line = line, .ch = line.last_char, .idx = best_idx + best_len - 1 };

    const hdir = lineDir(line);
    const hq = dot(q, hdir);
    var best_ch: *StextChar = line.first_char;
    var best_ch_idx: usize = best_idx;
    var best_d: f32 = std.math.inf(f32);
    var best_c: f32 = std.math.inf(f32);
    var i = best_idx;
    var ch = line.first_char;
    while (ch != null) : (ch = ch.*.next) {
        const ends = charSpan(ch.?);
        const a = dot(ends[0], hdir);
        const b = dot(ends[1], hdir);
        const lo = @min(a, b);
        const hi = @max(a, b);
        const d = intervalDist(hq, lo, hi);
        const c_dist = @abs(hq - (lo + hi) * 0.5);
        if (d < best_d or (d == best_d and c_dist < best_c)) {
            best_d = d;
            best_c = c_dist;
            best_ch = ch.?;
            best_ch_idx = i;
        }
        i += 1;
    }
    return .{ .line = line, .ch = best_ch, .idx = best_ch_idx };
}

/// Point on `line`'s midline just inside `ch`'s start or end edge, so MuPDF's
/// `fz_highlight_selection`/`fz_copy_selection` resolve it back to `ch`'s boundary.
fn snappedEdge(line: *const StextLine, ch: *const StextChar, is_end: bool) Point {
    const hdir = lineDir(line);
    const origin = midPoint(line.first_char.*.quad.ll, line.first_char.*.quad.ul);
    const ends = charSpan(ch);
    const h0 = dot(.{ .x = ends[0].x - origin.x, .y = ends[0].y - origin.y }, hdir);
    const h1 = dot(.{ .x = ends[1].x - origin.x, .y = ends[1].y - origin.y }, hdir);
    const eps = @min(0.01, @abs(h1 - h0) * 0.05);
    const dir: f32 = if (h1 >= h0) 1.0 else -1.0;
    const h = if (is_end) h1 - dir * eps else h0 + dir * eps;
    return .{ .x = origin.x + hdir.x * h, .y = origin.y + hdir.y * h };
}

/// Replaces `fz_snap_selection`, whose end-of-line `quad.lr` falls outside its own
/// line's `size / 2` band on tall fonts and whose caret lookup jumps off final glyphs.
pub fn snapSelection(page: *StextPage, a: *Point, b: *Point, mode: SelectMode) void {
    var start = closestChar(page, a.*) orelse return;
    var end = if (a.x == b.x and a.y == b.y) start else closestChar(page, b.*) orelse return;
    if (start.idx > end.idx) std.mem.swap(CharHit, &start, &end);

    const start_ch: *StextChar = switch (mode) {
        .chars => start.ch,
        .lines => start.line.first_char,
        .words => blk: {
            var cur: *StextChar = start.line.first_char;
            var run = cur;
            var blank = isRuneBlank(run.c);
            while (cur != start.ch) {
                cur = cur.next;
                if (isRuneBlank(cur.c) != blank) {
                    run = cur;
                    blank = !blank;
                }
            }
            break :blk run;
        },
    };
    const end_ch: *StextChar = switch (mode) {
        .chars => end.ch,
        .lines => end.line.last_char,
        .words => blk: {
            var cur = end.ch;
            const blank = isRuneBlank(cur.c);
            while (cur.next != null and isRuneBlank(cur.next.*.c) == blank) cur = cur.next;
            break :blk cur;
        },
    };
    a.* = snappedEdge(start.line, start_ch, false);
    b.* = snappedEdge(end.line, end_ch, true);
}

pub fn highlightSelection(allocator: Allocator, ctx: *Ctx, page: *StextPage, a: Point, b: Point) Allocator.Error![]Rect {
    var quads: [1024]c.fz_quad = undefined;
    const n: usize = @intCast(c.fz_highlight_selection(context(ctx), page, a, b, &quads, quads.len));
    const rects = try allocator.alloc(Rect, n);
    for (quads[0..n], rects) |q, *r| r.* = c.fz_rect_from_quad(q);
    return rects;
}

/// Returns per-line bounding rectangles for characters overlapping `area`; caller frees slice.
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
                if (c.fz_overlaps_rect(cr, area) != 0) r = c.fz_union_rect(r, cr);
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

pub fn isBlank(char: u21) bool {
    return char == '\t' or char == '\n' or char == '\r' or isSpace(char);
}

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

pub fn lineAt(page: *StextPage, p: Point) ?*StextLine {
    return (textAt(page, p) orelse return null).line;
}

pub const TextHit = struct { block: *c.fz_stext_block, line: *StextLine };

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

/// Returns the topmost image whose bounding box contains `p`, or null.
pub fn imageAt(page: *StextPage, p: Point) ?*Image {
    var found: ?*Image = null;
    var blocks: Blocks = .init(page);
    while (blocks.next()) |block| {
        if (block.type == c.FZ_STEXT_BLOCK_IMAGE and isPointInsideRect(p, block.bbox) != 0) found = block.u.i.image;
    }
    return found;
}

pub const MatchContext = struct { text: [:0]u8, start: usize, len: usize };

/// Extracts the context line text and byte range `[start, start + len)` for a search match; caller frees `text`.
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

pub fn lineText(allocator: Allocator, line: *const StextLine) Allocator.Error![:0]u8 {
    var text: std.ArrayList(u8) = .empty;
    errdefer text.deinit(allocator);
    var ch = line.first_char;
    while (ch != null) : (ch = ch.*.next) try appendRune(allocator, &text, ch.*.c);
    return text.toOwnedSliceSentinel(allocator, 0);
}

/// Appends `rune` encoded as UTF-8 to `text`, substituting U+FFFD for invalid codepoints.
pub fn appendRune(allocator: Allocator, text: *std.ArrayList(u8), rune: c_int) Allocator.Error!void {
    const replacement = std.unicode.replacement_character;
    var buf: [4]u8 = undefined;
    const n = std.unicode.utf8Encode(std.math.cast(u21, rune) orelse replacement, &buf) catch
        std.unicode.utf8Encode(replacement, &buf) catch unreachable;
    try text.appendSlice(allocator, buf[0..n]);
}
