//! PDF edits executed inside a Document undo step.
//! Throwing MuPDF calls route through the shim and return `error.MuPdf`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const mc = @import("mupdf_c");
const mupdf = @import("../mupdf.zig");
const geometry = @import("../geometry.zig");
const name = mupdf.pdfName;
const Document = @import("../Document.zig");
const FormEdit = @import("FormEdit.zig");
const Edit = @This();

const Rect = mc.fz_rect;
const Point = mc.fz_point;
const Matrix = mc.fz_matrix;
const Annot = mc.pdf_annot;
const Page = mc.pdf_page;
const Obj = mc.pdf_obj;
pub const AnnotType = mc.enum_pdf_annot_type;
pub const Error = mupdf.Error || Allocator.Error;

fz: *mc.fz_context,
pdf: *mc.pdf_document,
allocator: Allocator,
/// Unix seconds used for annotation creation and modification dates.
now: i64,
/// Author assigned to newly created annotations; empty for none.
author: [:0]const u8,

pub fn call(self: Edit, comptime f: @TypeOf(.enum_literal), args: anytype) mupdf.Error!mupdf.Result(f, @TypeOf(args)) {
    return mupdf.call(self.fz, f, args);
}

pub fn fail(self: Edit, msg: [*:0]const u8) mupdf.Error {
    return mupdf.fail(self.fz, msg);
}

pub fn loadPage(self: Edit, doc: *mc.pdf_document, index: usize) mupdf.Error!*Page {
    return try self.call(.pdf_load_page, .{ doc, @as(c_int, @intCast(index)) });
}

pub fn dropPage(self: Edit, page: *Page) void {
    mc.pdf_drop_page(self.fz, page);
}

pub fn findAnnot(self: Edit, page: *Page, obj_num: i32) mupdf.Error!*Annot {
    return mupdf.findAnnot(self.fz, page, obj_num) orelse self.fail("Annotation not found");
}

pub fn objNum(self: Edit, annot: *Annot) i32 {
    return mc.pdf_to_num(self.fz, mc.pdf_annot_obj(self.fz, annot));
}

pub fn annotType(self: Edit, annot: *Annot) mupdf.Error!AnnotType {
    return self.call(.pdf_annot_type, .{annot});
}

fn makeRect(x0: f32, y0: f32, x1: f32, y1: f32) Rect {
    return .{ .x0 = x0, .y0 = y0, .x1 = x1, .y1 = y1 };
}

fn isEmpty(r: Rect) bool {
    return mc.fz_is_empty_rect(r) != 0;
}

fn turns(m: Matrix) bool {
    return m.b != 0 or m.c != 0;
}

/// Specification for creating or modifying an annotation.
pub const AnnotSpec = struct {
    type: AnnotType = mc.PDF_ANNOT_UNKNOWN,
    /// Bounding rectangle in page space; stamp images are fitted top-left first.
    rect: ?Rect = null,
    /// Quad rectangles for text markup and redaction annotations.
    quads: []const Rect = &.{},
    /// Endpoints for Line, vertices for Polygon, or points for Ink strokes.
    points: []const Point = &.{},
    /// Point counts per Ink stroke.
    strokes: []const c_int = &.{},
    /// Stroke/fill RGB color, or text color for FreeText.
    rgb: ?[3]f32 = null,
    opacity: ?f32 = null,
    border_width: ?f32 = null,
    /// Annotation contents or text field value.
    contents: ?[*:0]const u8 = null,
    /// Icon name for Text (note) annotations.
    icon: ?[*:0]const u8 = null,
    in_reply_to: ?i32 = null,
    /// Default appearance font and size (pt) for FreeText.
    font: ?struct { name: [*:0]const u8, size: f32 } = null,
    /// Embedded file payload for FileAttachment.
    file: ?NewFile = null,
    /// Stamp image file path; basename is stored in contents.
    image_path: ?[*:0]const u8 = null,
    /// Stamp image bytes (PNG or JPEG), used when `image_path` is null.
    image_data: ?[]const u8 = null,
    /// Stamp tint color applied to pixels while preserving alpha.
    ink: ?[3]u8 = null,
    /// Redact overlay text drawn when applied.
    overlay_text: ?[*:0]const u8 = null,
    /// Repeat `overlay_text` across the redacted area when applied.
    overlay_repeat: bool = false,
};

/// File payload for embedding; `modified` is in Unix seconds.
pub const NewFile = struct {
    name: [:0]const u8,
    mime: ?[*:0]const u8 = null,
    data: []const u8,
    modified: i64,
};

/// Field mask selecting which properties `editAnnot` updates.
pub const Fields = packed struct {
    rect: bool = false,
    /// FreeText font, size, and color.
    font: bool = false,
    contents: bool = false,
    /// Update modification date to `Edit.now`.
    date: bool = false,
    color: bool = false,
    /// Border width for stroked annotation types.
    border: bool = false,
    /// Stamp image; preserves width and scales height to image aspect ratio.
    image: bool = false,
    /// Toggle checkbox or radio button state.
    toggle: bool = false,
    /// Set text field value from `contents`.
    value: bool = false,
    /// Redact `/OverlayText` from `overlay_text`.
    overlay_text: bool = false,
    /// Redact `/Repeat` from `overlay_repeat`.
    overlay_repeat: bool = false,
};

/// MuPDF does not populate creation or modification dates automatically.
fn date(self: Edit, annot: *Annot, made: bool) void {
    if (made) self.call(.pdf_set_annot_creation_date, .{ annot, self.now }) catch {};
    self.call(.pdf_set_annot_modification_date, .{ annot, self.now }) catch {};
}

fn createAnnot(self: Edit, page: *Page, t: AnnotType) mupdf.Error!*Annot {
    const annot: *Annot = (try self.call(.pdf_create_annot, .{ page, t })).?;
    errdefer mc.pdf_drop_annot(self.fz, annot);
    if (self.author.len > 0) try self.call(.pdf_set_annot_author, .{ annot, self.author.ptr });
    self.date(annot, true);
    return annot;
}

fn fitImage(self: Edit, page: *Page, image: *mc.fz_image, box: Rect) mupdf.Error!Rect {
    const size = mupdf.imageSize(image);
    const s = @min(1, @min((box.x1 - box.x0) / size.x, (box.y1 - box.y0) / size.y));
    const w = size.x * s;
    const h = size.y * s;
    const bounds = try self.call(.pdf_bound_page, .{ page, mc.FZ_CROP_BOX });
    const x = @max(bounds.x0, @min(box.x0, bounds.x1 - w));
    const y = @max(bounds.y0, @min(box.y0, bounds.y1 - h));
    return makeRect(x, y, x + w, y + h);
}

fn newImage(self: Edit, spec: AnnotSpec) mupdf.Error!?*mc.fz_image {
    const image = if (spec.image_path) |path| try self.call(.fz_new_image_from_file, .{path}) else blk: {
        const data = spec.image_data orelse return null;
        const buffer = try self.call(.fz_new_buffer_from_copied_data, .{ data.ptr, data.len });
        defer mc.fz_drop_buffer(self.fz, buffer);
        break :blk try self.call(.fz_new_image_from_buffer, .{buffer});
    };
    return inInk(self.fz, image.?, spec.ink);
}

/// Consumes `image` and returns it tinted with `ink` when non-null; caller owns result.
pub fn inInk(fz: *mc.fz_context, image: *mc.fz_image, ink: ?[3]u8) mupdf.Error!*mc.fz_image {
    const in = ink orelse return image;
    defer mc.fz_drop_image(fz, image);
    return inked(fz, image, in);
}

fn inked(fz: *mc.fz_context, image: *mc.fz_image, ink: [3]u8) mupdf.Error!*mc.fz_image {
    const pix = (try mupdf.call(fz, .fz_get_pixmap_from_image, .{ image, null, null, null, null })).?;
    defer mc.fz_drop_pixmap(fz, pix);
    if (mc.fz_pixmap_alpha(fz, pix) == 0) return mc.fz_keep_image(fz, image).?;
    const rgb = (try mupdf.call(fz, .fz_convert_pixmap, .{ pix, mc.fz_device_rgb(fz), null, null, mc.fz_default_color_params, @as(c_int, 1) })).?;
    defer mc.fz_drop_pixmap(fz, rgb);
    const w: usize = @intCast(mc.fz_pixmap_width(fz, rgb));
    const h: usize = @intCast(mc.fz_pixmap_height(fz, rgb));
    const stride: usize = @intCast(mc.fz_pixmap_stride(fz, rgb));
    const samples = mc.fz_pixmap_samples(fz, rgb);
    // MuPDF pixmaps store premultiplied alpha.
    Document.tintPremultiplied(samples[0 .. stride * h], w, h, stride, ink);
    return (try mupdf.call(fz, .fz_new_image_from_pixmap, .{ rgb, null })).?;
}

fn setStampImage(self: Edit, annot: *Annot, image: *mc.fz_image, path: ?[*:0]const u8) mupdf.Error!void {
    try self.call(.pdf_set_annot_stamp_image, .{ annot, image });
    if (path) |p| try self.call(.pdf_set_annot_contents, .{ annot, mc.fz_basename(p) });
}

/// Adds an annotation to `page_index` and returns its PDF object number.
pub fn addAnnot(self: Edit, page_index: usize, spec: AnnotSpec) Error!i32 {
    const page = try self.loadPage(self.pdf, page_index);
    defer self.dropPage(page);
    return self.addAnnotOn(page, spec);
}

/// Adds an annotation to an already-loaded `page` and returns its PDF object number.
pub fn addAnnotOn(self: Edit, page: *Page, spec: AnnotSpec) Error!i32 {
    const parent = if (spec.in_reply_to) |obj| try self.findAnnot(page, obj) else null;
    const image = try self.newImage(spec);
    defer mc.fz_drop_image(self.fz, image);
    const annot = try self.createAnnot(page, spec.type);
    defer mc.pdf_drop_annot(self.fz, annot);

    const rect = if (image) |i| try self.fitImage(page, i, spec.rect.?) else spec.rect;
    if (rect) |r| if (!isEmpty(r)) try self.call(.pdf_set_annot_rect, .{ annot, r });
    if (image) |i| try self.setStampImage(annot, i, spec.image_path);
    if (spec.quads.len > 0) {
        const quads = try self.allocator.alloc(mc.fz_quad, spec.quads.len);
        defer self.allocator.free(quads);
        for (spec.quads, quads) |r, *q| q.* = mc.fz_quad_from_rect(r);
        try self.call(.pdf_set_annot_quad_points, .{ annot, @as(c_int, @intCast(quads.len)), quads.ptr });
    }
    if (spec.type == mc.PDF_ANNOT_LINE) {
        try self.call(.pdf_set_annot_line, .{ annot, spec.points[0], spec.points[1] });
        try self.call(.pdf_set_annot_line_ending_styles, .{ annot, mc.PDF_ANNOT_LE_NONE, mc.PDF_ANNOT_LE_OPEN_ARROW });
    } else if (spec.type == mc.PDF_ANNOT_INK) {
        try self.call(.pdf_set_annot_ink_list, .{ annot, @as(c_int, @intCast(spec.strokes.len)), spec.strokes.ptr, spec.points.ptr });
    } else if (spec.points.len > 0) {
        try self.call(.pdf_set_annot_vertices, .{ annot, @as(c_int, @intCast(spec.points.len)), spec.points.ptr });
    }
    if (spec.type == mc.PDF_ANNOT_FREE_TEXT) {
        const font = spec.font.?;
        try self.call(.pdf_set_annot_intent, .{ annot, mc.PDF_ANNOT_IT_FREETEXT_TYPEWRITER });
        try self.call(.pdf_set_annot_border_width, .{ annot, @as(f32, 0) });
        try self.call(.pdf_set_annot_color, .{ annot, @as(c_int, 0), &[1]f32{0} });
        try self.call(.pdf_set_annot_default_appearance, .{ annot, font.name, font.size, @as(c_int, 3), &spec.rgb.? });
    } else if (spec.rgb) |*rgb| {
        try self.setColor(annot, rgb);
    }
    if (spec.border_width) |w| try self.call(.pdf_set_annot_border_width, .{ annot, w });
    if (spec.opacity) |o| try self.call(.pdf_set_annot_opacity, .{ annot, o });
    if (spec.icon) |icon| try self.call(.pdf_set_annot_icon_name, .{ annot, icon });
    if (spec.type == mc.PDF_ANNOT_REDACT) {
        try self.setOverlayText(annot, spec.overlay_text orelse "");
        try self.setOverlayRepeat(annot, spec.overlay_repeat);
    }
    if (spec.file) |f| {
        const fs = try self.embed(f);
        defer mc.pdf_drop_obj(self.fz, fs);
        try self.call(.pdf_set_annot_filespec, .{ annot, fs });
    }
    if (parent) |p| try self.call(.pdf_dict_put, .{ mc.pdf_annot_obj(self.fz, annot), name("IRT"), mc.pdf_annot_obj(self.fz, p) });
    if (spec.contents) |text| try self.call(.pdf_set_annot_contents, .{ annot, text });
    try self.call(.pdf_update_annot, .{annot});
    return self.objNum(annot);
}

/// Updates selected `fields` of annotation `obj_num` on `page_index`.
pub fn editAnnot(self: Edit, page_index: usize, obj_num: i32, fields: Fields, spec: AnnotSpec) Error!void {
    const page = try self.loadPage(self.pdf, page_index);
    defer self.dropPage(page);
    const annot = try self.findAnnot(page, obj_num);
    if (fields.image) {
        if (try self.annotType(annot) != mc.PDF_ANNOT_STAMP) return self.fail("Not an image");
        const image = try self.newImage(spec) orelse return self.fail("Bad image");
        defer mc.fz_drop_image(self.fz, image);
        const size = mupdf.imageSize(image);
        const r = try self.call(.pdf_annot_rect, .{annot});
        if (size.x > 0 and size.y > 0)
            try self.call(.pdf_set_annot_rect, .{ annot, makeRect(r.x0, r.y0, r.x1, r.y0 + (r.x1 - r.x0) * size.y / size.x) });
        try self.setStampImage(annot, image, spec.image_path);
    }
    if (fields.rect) try self.call(.pdf_set_annot_rect, .{ annot, spec.rect.? });
    if (fields.font) try self.call(.pdf_set_annot_default_appearance, .{ annot, spec.font.?.name, spec.font.?.size, @as(c_int, 3), &spec.rgb.? });
    if (fields.contents) try self.call(.pdf_set_annot_contents, .{ annot, spec.contents });
    if (fields.date) self.date(annot, false);
    if (fields.color) try self.setColor(annot, &spec.rgb.?);
    if (fields.overlay_text) {
        if (try self.annotType(annot) != mc.PDF_ANNOT_REDACT) return self.fail("Not a redaction mark");
        try self.setOverlayText(annot, spec.overlay_text orelse "");
    }
    if (fields.overlay_repeat) {
        if (try self.annotType(annot) != mc.PDF_ANNOT_REDACT) return self.fail("Not a redaction mark");
        try self.setOverlayRepeat(annot, spec.overlay_repeat);
    }
    if (fields.border and Document.AnnotType.stroked(try self.annotType(annot))) try self.call(.pdf_set_annot_border_width, .{ annot, spec.border_width.? });
    if (fields.toggle) try self.call(.pdf_toggle_widget, .{annot});
    if (fields.value) try self.call(.pdf_set_annot_field_value, .{ self.pdf, annot, spec.contents, @as(c_int, 1) });
    if (fields.toggle or fields.value) {
        // Other widgets sharing the field may live on other pages; FormEdit.editFieldValue handles closed pages.
        _ = try self.call(.pdf_update_open_pages, .{self.pdf});
    } else {
        try self.call(.pdf_update_annot, .{annot});
        // pdf_update_annot resets rotated stamp appearances to upright.
        try self.drawTurnedStamp(annot);
    }
}

fn setColor(self: Edit, annot: *Annot, rgb: *const [3]f32) Error!void {
    if (try self.annotType(annot) == mc.PDF_ANNOT_REDACT) {
        const ic = (try self.call(.pdf_new_array, .{ self.pdf, @as(c_int, 3) })).?;
        try self.call(.pdf_dict_put_drop, .{ mc.pdf_annot_obj(self.fz, annot), name("IC"), ic });
        for (rgb) |x| try self.call(.pdf_array_push_real, .{ ic, x });
        return self.overlayStyle(annot);
    }
    try self.call(.pdf_set_annot_color, .{ annot, @as(c_int, 3), rgb });
}

fn setOverlayText(self: Edit, annot: *Annot, text: [*:0]const u8) Error!void {
    const obj = mc.pdf_annot_obj(self.fz, annot);
    if (text[0] == 0) {
        for ([_][*:0]const u8{ "OverlayText", "DA", "Q" }) |key| try self.call(.pdf_dict_dels, .{ obj, key });
        return;
    }
    const s = try self.call(.pdf_new_text_string, .{text});
    defer mc.pdf_drop_obj(self.fz, s);
    try self.call(.pdf_dict_puts, .{ obj, "OverlayText", s });
    try self.overlayStyle(annot);
}

fn setOverlayRepeat(self: Edit, annot: *Annot, repeat: bool) Error!void {
    const obj = mc.pdf_annot_obj(self.fz, annot);
    if (repeat) try self.call(.pdf_dict_puts, .{ obj, "Repeat", @as(*mc.pdf_obj, @ptrFromInt(mc.PDF_ENUM_TRUE)) }) else try self.call(.pdf_dict_dels, .{ obj, "Repeat" });
}

fn overlayInk(fill: [3]f32) f32 {
    return if (0.299 * fill[0] + 0.587 * fill[1] + 0.114 * fill[2] < 0.5) 1 else 0;
}

fn overlayStyle(self: Edit, annot: *Annot) Error!void {
    const fz = self.fz;
    const obj = mc.pdf_annot_obj(fz, annot);
    if (try self.call(.pdf_dict_gets, .{ obj, "OverlayText" }) == null) return;
    const fill = try mupdf.redactFill(fz, annot) orelse @as([3]f32, @splat(0));
    var buf: [32]u8 = undefined;
    const da = std.fmt.bufPrintSentinel(&buf, "/Helv 0 Tf {d} g", .{overlayInk(fill)}, 0) catch unreachable;
    const s = try self.call(.pdf_new_text_string, .{da.ptr});
    defer mc.pdf_drop_obj(fz, s);
    try self.call(.pdf_dict_put, .{ obj, name("DA"), s });
    try self.call(.pdf_dict_put_int, .{ obj, name("Q"), @as(i64, 1) });
}

/// MuPDF fills applied redactions black unless `/RO` supplies a custom Form XObject.
fn fillOverlay(self: Edit, annot: *Annot) Error!void {
    if (try self.annotType(annot) != mc.PDF_ANNOT_REDACT) return;
    const fz = self.fz;
    const rgb = try mupdf.redactFill(fz, annot) orelse return;
    const obj = mc.pdf_annot_obj(fz, annot);
    var ops: std.Io.Writer.Allocating = .init(self.allocator);
    defer ops.deinit();
    const w = &ops.writer;
    w.print("{d} {d} {d} rg\n", .{ rgb[0], rgb[1], rgb[2] }) catch return error.OutOfMemory;
    const qp = try mupdf.get(fz, obj, "QuadPoints");
    const len = try mupdf.arrayLen(fz, qp);
    if (len >= 8) {
        var i: usize = 0;
        while (i + 8 <= len) : (i += 8) {
            var v: [8]f32 = undefined;
            for (&v, 0..) |*x, k| x.* = try self.call(.pdf_to_real, .{try mupdf.arrayGet(fz, qp, i + k)});
            w.print("{d} {d} m {d} {d} l {d} {d} l {d} {d} l f\n", .{ v[4], v[5], v[6], v[7], v[2], v[3], v[0], v[1] }) catch return error.OutOfMemory;
        }
    } else {
        const r = try self.call(.pdf_dict_get_rect, .{ obj, name("Rect") });
        w.print("{d} {d} {d} {d} re f\n", .{ r.x0, r.y0, r.x1 - r.x0, r.y1 - r.y0 }) catch return error.OutOfMemory;
    }
    const buf = try self.call(.fz_new_buffer_from_copied_data, .{ ops.written().ptr, ops.written().len });
    defer mc.fz_drop_buffer(fz, buf);
    const form = try self.call(.pdf_new_dict, .{ self.pdf, @as(c_int, 3) }) orelse return self.fail("No object");
    defer mc.pdf_drop_obj(fz, form);
    try self.call(.pdf_dict_put, .{ form, name("Type"), name("XObject") });
    try self.call(.pdf_dict_put, .{ form, name("Subtype"), name("Form") });
    try self.call(.pdf_dict_put_rect, .{ form, name("BBox"), try self.call(.pdf_dict_get_rect, .{ obj, name("Rect") }) });
    const stream = try self.call(.pdf_add_stream, .{ self.pdf, buf, form, @as(c_int, 0) }) orelse return self.fail("No stream");
    defer mc.pdf_drop_obj(fz, stream);
    try self.call(.pdf_dict_put, .{ obj, name("RO"), stream });
}

const OverlayText = struct {
    box: Rect,
    text: [:0]u8,
    font: mupdf.Base14 = .helvetica,
    size: f32 = 0,
    ink: [3]f32,
    alignment: enum { left, center, right } = .center,
    repeat: bool = false,
};

const REPEAT_SIZE = 12;

fn freeOverlayTexts(alloc: std.mem.Allocator, texts: *std.ArrayList(OverlayText)) void {
    for (texts.items) |t| alloc.free(t.text);
    texts.deinit(alloc);
}

fn overlayTexts(self: Edit, annot: *Annot, texts: *std.ArrayList(OverlayText)) Error!void {
    if (try self.annotType(annot) != mc.PDF_ANNOT_REDACT) return;
    const obj = mc.pdf_annot_obj(self.fz, annot);
    const text = std.mem.span(try self.call(.pdf_to_text_string, .{try self.call(.pdf_dict_gets, .{ obj, "OverlayText" })}));
    if (text.len == 0) return;
    const fill = try mupdf.redactFill(self.fz, annot) orelse @as([3]f32, @splat(0));
    var style: OverlayText = .{ .box = undefined, .text = undefined, .ink = @splat(overlayInk(fill)) };
    const da = std.mem.span(try self.call(.pdf_dict_get_text_string, .{ obj, name("DA") }));
    if (da.len > 0) {
        var font: [*c]const u8 = null;
        var n: c_int = 0;
        var color: [4]f32 = @splat(0);
        try self.call(.pdf_parse_default_appearance, .{ da.ptr, &font, &style.size, &n, &color });
        style.font = .fromDa(std.mem.span(font));
        if (n != 0) style.ink = try mupdf.toRgb(self.fz, n, color);
    }
    style.repeat = try self.call(.pdf_to_bool, .{try self.call(.pdf_dict_gets, .{ obj, "Repeat" })}) != 0;
    style.alignment = switch (try self.call(.pdf_to_int, .{try mupdf.get(self.fz, obj, "Q")})) {
        1 => .center,
        2 => .right,
        else => .left,
    };
    const n: usize = @intCast(try self.call(.pdf_annot_quad_point_count, .{annot}));
    for (0..@max(n, 1)) |i| {
        const box = if (n == 0)
            try self.call(.pdf_annot_rect, .{annot})
        else
            mc.fz_rect_from_quad(try self.call(.pdf_annot_quad_point, .{ annot, @as(c_int, @intCast(i)) }));
        const copy = try self.allocator.dupeSentinel(u8, text, 0);
        errdefer self.allocator.free(copy);
        style.box = box;
        style.text = copy;
        try texts.append(self.allocator, style);
    }
}

fn drawOverlayTexts(self: Edit, index: usize, texts: []const OverlayText) Error!void {
    if (texts.len == 0) return;
    const fz = self.fz;
    var fonts: std.EnumArray(mupdf.Base14, ?*mc.fz_font) = .initFill(null);
    defer for (fonts.values) |f| if (f) |font| mc.fz_drop_font(fz, font);
    var pw: PageWriter = try .begin(self, index);
    defer pw.deinit(fz);
    const pv = pw.pv;
    for (texts) |t| {
        const b = t.box;
        const bw = b.x1 - b.x0;
        const bh = b.y1 - b.y0;
        const font = fonts.get(t.font) orelse loaded: {
            const f = try self.call(.fz_new_base14_font, .{t.font.name()}) orelse return self.fail("No font");
            fonts.set(t.font, f);
            break :loaded f;
        };
        const em = try mupdf.textWidth(fz, font, t.text, 1);
        if (em <= 0 or bw <= 0 or bh <= 0) continue;
        const pad = @min(2, bw * 0.05);
        const fits = @min(bh * 0.7, (bw - 2 * pad) / em);
        const size = if (t.size > 0) @min(t.size, fits) else if (t.repeat) @min(REPEAT_SIZE, fits) else fits;
        const line = size * 1.2;
        var copies: usize = 1;
        var rows: usize = 1;
        if (t.repeat) {
            const gap = try mupdf.textWidth(fz, font, " ", size);
            copies = @max(1, @as(usize, @intFromFloat((bw - 2 * pad + gap) / (em * size + gap))));
            rows = @max(1, @as(usize, @intFromFloat((bh - size * 0.72) / line)) + 1);
        }
        var row_text: std.ArrayList(u8) = .empty;
        defer row_text.deinit(self.allocator);
        for (0..copies) |k| {
            if (k > 0) try row_text.append(self.allocator, ' ');
            try row_text.appendSlice(self.allocator, t.text);
        }
        try row_text.append(self.allocator, 0);
        const row: [:0]const u8 = row_text.items[0 .. row_text.items.len - 1 :0];
        const tx = try self.call(.fz_new_text, .{}) orelse return self.fail("No text");
        defer mc.fz_drop_text(fz, tx);
        const width = try mupdf.showString(fz, tx, font, row, size);
        const x = b.x0 - pv.view.x0 + switch (t.alignment) {
            .left => pad,
            .center => (bw - width) / 2,
            .right => bw - pad - width,
        };
        // Standard-font cap height is approximately 0.72 em.
        const block = size * 0.72 + line * @as(f32, @floatFromInt(rows - 1));
        const top = b.y0 - pv.view.y0 + (bh - block) / 2 + size * 0.72;
        for (0..rows) |r| {
            const y = top + line * @as(f32, @floatFromInt(r));
            try self.call(.fz_fill_text, .{ pw.dev, tx, mc.fz_translate(x, y), mc.fz_device_rgb(fz), &t.ink, @as(f32, 1), mc.fz_default_color_params });
        }
    }
    try pw.finish(self);
}

fn redactOptions() mc.pdf_redact_options {
    var opts = std.mem.zeroes(mc.pdf_redact_options);
    opts.black_boxes = 1;
    opts.image_method = mc.PDF_REDACT_IMAGE_PIXELS;
    opts.line_art = mc.PDF_REDACT_LINE_ART_REMOVE_IF_COVERED;
    opts.text = mc.PDF_REDACT_TEXT_REMOVE;
    return opts;
}

fn redact(self: Edit, page_index: usize, obj_num: i32) Error!void {
    const page = try self.loadPage(self.pdf, page_index);
    defer self.dropPage(page);
    var opts = redactOptions();
    const mark = try self.findAnnot(page, obj_num);
    var texts: std.ArrayList(OverlayText) = .empty;
    defer freeOverlayTexts(self.allocator, &texts);
    try self.overlayTexts(mark, &texts);
    try self.fillOverlay(mark);
    try self.call(.pdf_apply_redaction, .{ mark, &opts });
    try self.drawOverlayTexts(page_index, texts.items);
}

/// Applies all Redact annotations across the document; returns the number of modified pages.
pub fn applyRedactions(self: Edit) Error!usize {
    var opts = redactOptions();
    var changed: usize = 0;
    for (0..@intCast(try self.call(.pdf_count_pages, .{self.pdf}))) |i| {
        const page = try self.loadPage(self.pdf, i);
        defer self.dropPage(page);
        var texts: std.ArrayList(OverlayText) = .empty;
        defer freeOverlayTexts(self.allocator, &texts);
        var a = mc.pdf_first_annot(self.fz, page);
        while (a) |annot| : (a = mc.pdf_next_annot(self.fz, annot)) {
            try self.overlayTexts(annot, &texts);
            try self.fillOverlay(annot);
        }
        if (try self.call(.pdf_redact_page, .{ self.pdf, page, &opts }) != 0) changed += 1;
        try self.drawOverlayTexts(i, texts.items);
    }
    return changed;
}

/// Marks all `targets` as Redact annotations, loading the page once per run of targets on it.
pub fn addRedactions(self: Edit, targets: []const Document.RedactionTarget, opts: Document.Redaction) Error!void {
    var i: usize = 0;
    while (i < targets.len) {
        const page_index = targets[i].page_index;
        const page = try self.loadPage(self.pdf, page_index);
        defer self.dropPage(page);
        while (i < targets.len and targets[i].page_index == page_index) : (i += 1) {
            _ = try self.addAnnotOn(page, .{
                .type = mc.PDF_ANNOT_REDACT,
                .quads = @ptrCast(targets[i].rects),
                .rgb = opts.fill,
                .overlay_text = opts.text,
                .overlay_repeat = opts.repeat,
            });
        }
    }
}

/// Creates a Redact annotation from `spec` and applies it immediately.
pub fn redactNow(self: Edit, page_index: usize, spec: AnnotSpec) Error!void {
    try self.redact(page_index, try self.addAnnot(page_index, spec));
}

/// Recolors a text markup annotation or replaces it with type `t` over the same quads.
/// Returns the resulting annotation's object number.
pub fn remark(self: Edit, page_index: usize, obj_num: i32, t: AnnotType, rgb: [3]f32, opacity: f32) Error!i32 {
    const page = try self.loadPage(self.pdf, page_index);
    defer self.dropPage(page);
    const target = try self.findAnnot(page, obj_num);
    if (try self.annotType(target) == t) {
        try self.call(.pdf_set_annot_color, .{ target, @as(c_int, 3), &rgb });
        try self.call(.pdf_set_annot_opacity, .{ target, opacity });
        try self.call(.pdf_update_annot, .{target});
        return obj_num;
    }
    const n = try self.call(.pdf_annot_quad_point_count, .{target});
    if (n <= 0) return self.fail("Not a text markup");
    const quads = try self.allocator.alloc(mc.fz_quad, @intCast(n));
    defer self.allocator.free(quads);
    for (quads, 0..) |*q, i| q.* = try self.call(.pdf_annot_quad_point, .{ target, @as(c_int, @intCast(i)) });
    const annot = try self.createAnnot(page, t);
    defer mc.pdf_drop_annot(self.fz, annot);
    try self.call(.pdf_set_annot_quad_points, .{ annot, n, quads.ptr });
    try self.call(.pdf_set_annot_color, .{ annot, @as(c_int, 3), &rgb });
    try self.call(.pdf_set_annot_opacity, .{ annot, opacity });
    try self.call(.pdf_update_annot, .{annot});
    try self.call(.pdf_delete_annot, .{ page, target });
    try self.call(.pdf_update_page, .{page});
    return self.objNum(annot);
}

/// Deletes annotations by object number; the first must exist, subsequent missing ones are skipped.
pub fn deleteAnnots(self: Edit, page_index: usize, obj_nums: []const i32) Error!void {
    const page = try self.loadPage(self.pdf, page_index);
    defer self.dropPage(page);
    try self.deleteAnnot(page, try self.findAnnot(page, obj_nums[0]));
    for (obj_nums[1..]) |obj| {
        if (mupdf.findAnnot(self.fz, page, obj)) |annot| try self.deleteAnnot(page, annot);
    }
    try self.call(.pdf_update_page, .{page});
}

fn deleteAnnot(self: Edit, page: *Page, annot: *Annot) Error!void {
    const parent = if (try mupdf.get(self.fz, mc.pdf_annot_obj(self.fz, annot), "Parent")) |p| mc.pdf_keep_obj(self.fz, p) else null;
    defer if (parent) |p| mc.pdf_drop_obj(self.fz, p);
    try self.call(.pdf_delete_annot, .{ page, annot });
    if (parent) |group| try FormEdit.removeEmptyRadioGroup(self, group);
}

/// Transforms annotation `obj_num` on `page_index` by page-space matrix `m`.
pub fn transformAnnot(self: Edit, page_index: usize, obj_num: i32, m: Matrix, border_scale: f32) Error!void {
    const page = try self.loadPage(self.pdf, page_index);
    defer self.dropPage(page);
    try self.transform(try self.findAnnot(page, obj_num), m, border_scale);
}

/// Transforms `annot` by page-space matrix `m`, scaling stroked/ink widths by `border_scale`.
pub fn transform(self: Edit, annot: *Annot, m: Matrix, border_scale: f32) Error!void {
    const t = try self.annotType(annot);
    if (t == mc.PDF_ANNOT_INK) {
        const strokes: usize = @intCast(@max(0, try self.call(.pdf_annot_ink_list_count, .{annot})));
        if (strokes > 0) {
            const counts = try self.allocator.alloc(c_int, strokes);
            defer self.allocator.free(counts);
            var points: std.ArrayList(Point) = .empty;
            defer points.deinit(self.allocator);
            for (counts, 0..) |*n, i| {
                n.* = try self.call(.pdf_annot_ink_list_stroke_count, .{ annot, @as(c_int, @intCast(i)) });
                for (0..@intCast(@max(0, n.*))) |k| {
                    const p = try self.call(.pdf_annot_ink_list_stroke_vertex, .{ annot, @as(c_int, @intCast(i)), @as(c_int, @intCast(k)) });
                    try points.append(self.allocator, mc.fz_transform_point(p, m));
                }
            }
            if (points.items.len > 0) try self.call(.pdf_set_annot_ink_list, .{ annot, @as(c_int, @intCast(strokes)), counts.ptr, points.items.ptr });
            if (border_scale != 1) try self.scaleBorder(annot, border_scale);
        }
    } else if (t == mc.PDF_ANNOT_SQUARE and turns(m)) {
        // Convert rotated Square to Polygon in place to preserve replies and other dictionary entries.
        const r = try self.call(.pdf_annot_rect, .{annot});
        const inset = try self.call(.pdf_annot_border_width, .{annot}) / 2;
        var v = [4]Point{
            .{ .x = r.x0 + inset, .y = r.y0 + inset }, .{ .x = r.x1 - inset, .y = r.y0 + inset },
            .{ .x = r.x1 - inset, .y = r.y1 - inset }, .{ .x = r.x0 + inset, .y = r.y1 - inset },
        };
        for (&v) |*p| p.* = mc.fz_transform_point(p.*, m);
        const obj = mc.pdf_annot_obj(self.fz, annot);
        try self.call(.pdf_dict_put, .{ obj, name("Subtype"), name("Polygon") });
        try self.call(.pdf_dict_del, .{ obj, name("RD") });
        try self.call(.pdf_set_annot_vertices, .{ annot, @as(c_int, 4), &v });
    } else if (try self.call(.pdf_annot_has_vertices, .{annot}) != 0 and try self.call(.pdf_annot_vertex_count, .{annot}) > 0) {
        const v = try self.allocator.alloc(Point, @intCast(try self.call(.pdf_annot_vertex_count, .{annot})));
        defer self.allocator.free(v);
        for (v, 0..) |*p, i| p.* = mc.fz_transform_point(try self.call(.pdf_annot_vertex, .{ annot, @as(c_int, @intCast(i)) }), m);
        try self.call(.pdf_set_annot_vertices, .{ annot, @as(c_int, @intCast(v.len)), v.ptr });
    } else if (t == mc.PDF_ANNOT_LINE) {
        var a: Point = undefined;
        var b: Point = undefined;
        try self.call(.pdf_annot_line, .{ annot, &a, &b });
        try self.call(.pdf_set_annot_line, .{ annot, mc.fz_transform_point(a, m), mc.fz_transform_point(b, m) });
    } else if (try self.call(.pdf_annot_has_quad_points, .{annot}) != 0 and try self.call(.pdf_annot_quad_point_count, .{annot}) > 0) {
        const quads = try self.allocator.alloc(mc.fz_quad, @intCast(try self.call(.pdf_annot_quad_point_count, .{annot})));
        defer self.allocator.free(quads);
        for (quads, 0..) |*q, i| q.* = mc.fz_transform_quad(try self.call(.pdf_annot_quad_point, .{ annot, @as(c_int, @intCast(i)) }), m);
        try self.call(.pdf_set_annot_quad_points, .{ annot, @as(c_int, @intCast(quads.len)), quads.ptr });
    } else if (try self.stampAngle(annot)) |stamp| {
        if (turns(m)) try self.turnStamp(annot, stamp, m) else try self.call(.pdf_set_annot_rect, .{ annot, mc.fz_transform_rect(try self.call(.pdf_annot_rect, .{annot}), m) });
    } else {
        try self.call(.pdf_set_annot_rect, .{ annot, mc.fz_transform_rect(try self.call(.pdf_annot_rect, .{annot}), m) });
    }
    const now_type = try self.annotType(annot);
    if (border_scale != 1 and now_type != mc.PDF_ANNOT_INK and Document.AnnotType.stroked(now_type)) try self.scaleBorder(annot, border_scale);
    try self.call(.pdf_update_annot, .{annot});
    try self.drawTurnedStamp(annot);
}

fn scaleBorder(self: Edit, annot: *Annot, by: f32) mupdf.Error!void {
    try self.call(.pdf_set_annot_border_width, .{ annot, try self.call(.pdf_annot_border_width, .{annot}) * by });
}

// MuPDF draws Stamp images upright; rotated stamps store counter-clockwise degrees in /Rotate
// and rebuild their normal appearance with a rotating /Matrix.
const Stamp = struct { image: *Obj, deg: f32 };

fn stampAngle(self: Edit, annot: *Annot) mupdf.Error!?Stamp {
    if (try self.annotType(annot) != mc.PDF_ANNOT_STAMP) return null;
    const image: *Obj = try self.call(.pdf_annot_stamp_image_obj, .{annot}) orelse return null;
    return .{ .image = image, .deg = try self.call(.pdf_dict_get_real, .{ mc.pdf_annot_obj(self.fz, annot), name("Rotate") }) };
}

fn unturnedSize(box_w: f32, deg: f32, aspect: f32) Point {
    const rad = std.math.degreesToRadians(deg);
    const h = box_w / (aspect * @abs(@cos(rad)) + @abs(@sin(rad)));
    return .{ .x = aspect * h, .y = h };
}

fn imageAspect(self: Edit, image: *Obj) mupdf.Error!f32 {
    const w = try self.call(.pdf_dict_get_real, .{ image, name("Width") });
    const h = try self.call(.pdf_dict_get_real, .{ image, name("Height") });
    return if (w > 0 and h > 0) w / h else 1;
}

fn turnedBox(size: Point, deg: f32, centre: Point) Rect {
    const box = mc.fz_transform_rect(makeRect(0, 0, size.x, size.y), mc.fz_rotate(deg));
    const w = box.x1 - box.x0;
    const h = box.y1 - box.y0;
    return makeRect(centre.x - w / 2, centre.y - h / 2, centre.x + w / 2, centre.y + h / 2);
}

fn drawTurnedStamp(self: Edit, annot: *Annot) Error!void {
    const stamp = try self.stampAngle(annot) orelse return;
    if (stamp.deg == 0) return;
    const obj = mc.pdf_annot_obj(self.fz, annot);
    const r = try self.call(.pdf_dict_get_rect, .{ obj, name("Rect") });
    const size = unturnedSize(r.x1 - r.x0, stamp.deg, try self.imageAspect(stamp.image));
    const centre: Point = .{ .x = (r.x0 + r.x1) / 2, .y = (r.y0 + r.y1) / 2 };
    try self.call(.pdf_dict_put_rect, .{ obj, name("Rect"), turnedBox(size, stamp.deg, centre) });

    const res: *Obj = (try self.call(.pdf_new_dict, .{ self.pdf, @as(c_int, 1) })).?;
    defer mc.pdf_drop_obj(self.fz, res);
    const xobjects = try self.call(.pdf_dict_put_dict, .{ res, name("XObject"), @as(c_int, 1) });
    try self.call(.pdf_dict_put, .{ xobjects, name("I"), stamp.image });
    var text: [96]u8 = undefined;
    const content = std.fmt.bufPrint(&text, "q {d} 0 0 {d} 0 0 cm /I Do Q\n", .{ size.x, size.y }) catch unreachable;
    const buf = try self.call(.fz_new_buffer_from_copied_data, .{ content.ptr, content.len });
    defer mc.fz_drop_buffer(self.fz, buf);
    try self.call(.pdf_set_annot_appearance, .{ annot, "N", null, mc.fz_rotate(stamp.deg), makeRect(0, 0, size.x, size.y), res, buf });
}

fn turnStamp(self: Edit, annot: *Annot, stamp: Stamp, m: Matrix) Error!void {
    const r = try self.call(.pdf_annot_rect, .{annot});
    const size = unturnedSize(r.x1 - r.x0, stamp.deg, try self.imageAspect(stamp.image));
    // Page space is y-down, opposite to PDF space rotation direction.
    const turn = std.math.radiansToDegrees(std.math.atan2(m.b, m.a));
    var next = stamp.deg - turn;
    next -= 360 * @round(next / 360);
    if (@abs(next) < 0.05) next = 0;
    const centre = mc.fz_transform_point(.{ .x = (r.x0 + r.x1) / 2, .y = (r.y0 + r.y1) / 2 }, m);
    const obj = mc.pdf_annot_obj(self.fz, annot);
    if (next == 0)
        try self.call(.pdf_dict_del, .{ obj, name("Rotate") })
    else
        try self.call(.pdf_dict_put_real, .{ obj, name("Rotate"), @as(f64, next) });
    try self.call(.pdf_set_annot_rect, .{ annot, turnedBox(size, next, centre) });
}

fn copySkips(self: Edit, key: *Obj) mupdf.Error!bool {
    inline for (.{ "P", "Popup", "IRT", "NM", "Parent", "Type", "Subtype" }) |n| {
        if (try self.call(.pdf_name_eq, .{ key, name(n) }) != 0) return true;
    }
    return false;
}

fn copyAnnot(self: Edit, src: ?*Obj, page: *Page, map: ?*mc.pdf_graft_map) mupdf.Error!*Annot {
    const subtype = try self.call(.pdf_dict_get_name, .{ src, name("Subtype") });
    const annot: *Annot = (try self.call(.pdf_create_annot_raw, .{ page, mc.pdf_annot_type_from_string(self.fz, subtype) })).?;
    errdefer mc.pdf_drop_annot(self.fz, annot);
    const dst = mc.pdf_annot_obj(self.fz, annot);
    for (0..try mupdf.dictLen(self.fz, src)) |i| {
        const key = (try self.call(.pdf_dict_get_key, .{ src, @as(c_int, @intCast(i)) })).?;
        if (try self.copySkips(key)) continue;
        const val = try self.call(.pdf_dict_get_val, .{ src, @as(c_int, @intCast(i)) });
        const copy = if (map) |g| try self.call(.pdf_graft_mapped_object, .{ g, val }) else try self.call(.pdf_deep_copy_obj, .{val});
        try self.call(.pdf_dict_put_drop, .{ dst, key, copy });
    }
    return annot;
}

/// Moves annotation `obj_num` from `src_page` to `dst_page`, applying `m`; returns its object number.
pub fn moveAnnot(self: Edit, src_page: usize, obj_num: i32, dst_page: usize, m: Matrix) Error!i32 {
    if (try self.isWidget(src_page, obj_num)) return FormEdit.moveWidget(self, src_page, obj_num, dst_page, m);
    const src = try self.loadPage(self.pdf, src_page);
    defer self.dropPage(src);
    const annot = try self.findAnnot(src, obj_num);
    const dst = try self.loadPage(self.pdf, dst_page);
    defer self.dropPage(dst);
    const copy = try self.copyAnnot(mc.pdf_annot_obj(self.fz, annot), dst, null);
    defer mc.pdf_drop_annot(self.fz, copy);
    try self.transform(copy, m, 1);
    try self.call(.pdf_delete_annot, .{ src, annot });
    try self.call(.pdf_update_page, .{src});
    try self.call(.pdf_update_page, .{dst});
    return self.objNum(copy);
}

fn isWidget(self: Edit, page_index: usize, obj_num: i32) Error!bool {
    const page = try self.loadPage(self.pdf, page_index);
    defer self.dropPage(page);
    return try self.annotType(try self.findAnnot(page, obj_num)) == mc.PDF_ANNOT_WIDGET;
}

/// Serializes annotation `obj_num` as a single-page PDF clipboard payload; caller owns slice.
pub fn clipAnnot(self: Edit, allocator: Allocator, page_index: usize, obj_num: i32) Error![]u8 {
    const page = try self.loadPage(self.pdf, page_index);
    defer self.dropPage(page);
    const annot = try self.findAnnot(page, obj_num);
    const clip: *mc.pdf_document = (try self.call(.pdf_create_document, .{})).?;
    defer mc.pdf_drop_document(self.fz, clip);
    const page_obj = try self.call(.pdf_add_page, .{ clip, try self.call(.pdf_bound_page, .{ page, mc.FZ_MEDIA_BOX }), @as(c_int, 0), null, null });
    defer mc.pdf_drop_obj(self.fz, page_obj);
    try self.call(.pdf_insert_page, .{ clip, @as(c_int, -1), page_obj });
    const clip_page = try self.loadPage(clip, 0);
    defer self.dropPage(clip_page);
    const map = try self.call(.pdf_new_graft_map, .{clip});
    defer mc.pdf_drop_graft_map(self.fz, map);
    const src = mc.pdf_annot_obj(self.fz, annot).?;
    const copy = try self.copyAnnot(src, clip_page, map);
    defer mc.pdf_drop_annot(self.fz, copy);
    if (try self.annotType(annot) == mc.PDF_ANNOT_WIDGET) try FormEdit.standaloneField(self, src, mc.pdf_annot_obj(self.fz, copy).?, map);

    const buf: *mc.fz_buffer = (try self.call(.fz_new_buffer, .{@as(usize, 4096)})).?;
    {
        errdefer mc.fz_drop_buffer(self.fz, buf);
        const out = try self.call(.fz_new_output_with_buffer, .{buf});
        defer mc.fz_drop_output(self.fz, out);
        var opts = mc.pdf_default_write_options;
        opts.do_compress = 1;
        try self.call(.pdf_write_document, .{ clip, out, &opts });
        try self.call(.fz_close_output, .{out});
    }
    return mupdf.takeBuffer(self.fz, allocator, buf);
}

/// Pastes a `clipAnnot` payload onto `page_index`, clamped to crop bounds, at `at` or its original position.
/// Returns the pasted annotation's object number.
pub fn pasteAnnot(self: Edit, page_index: usize, data: []const u8, at: ?Point) Error!i32 {
    if (data.len == 0) return self.fail("Nothing to paste");
    const page = try self.loadPage(self.pdf, page_index);
    defer self.dropPage(page);
    const stm = try self.call(.fz_open_memory, .{ data.ptr, data.len });
    defer mc.fz_drop_stream(self.fz, stm);
    const clip: *mc.pdf_document = (try self.call(.pdf_open_document_with_stream, .{stm})).?;
    defer mc.pdf_drop_document(self.fz, clip);
    const clip_page = try self.loadPage(clip, 0);
    defer self.dropPage(clip_page);
    // MuPDF separates widgets from regular annotations on the page.
    const src = mc.pdf_first_annot(self.fz, clip_page) orelse mc.pdf_first_widget(self.fz, clip_page) orelse return self.fail("No annotation to paste");
    const map = try self.call(.pdf_new_graft_map, .{self.pdf});
    defer mc.pdf_drop_graft_map(self.fz, map);
    const copy = try self.copyAnnot(mc.pdf_annot_obj(self.fz, src), page, map);
    defer mc.pdf_drop_annot(self.fz, copy);
    if (try self.annotType(copy) == mc.PDF_ANNOT_WIDGET) try FormEdit.adoptField(self, copy);
    const r = try self.call(.pdf_bound_annot, .{copy});
    const bounds = try self.call(.pdf_bound_page, .{ page, mc.FZ_CROP_BOX });
    var dx = if (at) |p| p.x - r.x0 else 0;
    var dy = if (at) |p| p.y - r.y0 else 0;
    if (r.x1 + dx > bounds.x1) dx = bounds.x1 - r.x1;
    if (r.y1 + dy > bounds.y1) dy = bounds.y1 - r.y1;
    if (r.x0 + dx < bounds.x0) dx = bounds.x0 - r.x0;
    if (r.y0 + dy < bounds.y0) dy = bounds.y0 - r.y0;
    try self.transform(copy, mc.fz_translate(dx, dy), 1);
    try self.call(.pdf_update_page, .{page});
    return self.objNum(copy);
}

/// Reorders document pages by 0-based indices in `order`; omitted pages are deleted.
pub fn rearrangePages(self: Edit, order: []const c_int) Error!void {
    try self.call(.pdf_rearrange_pages, .{ self.pdf, @as(c_int, @intCast(order.len)), order.ptr, mc.PDF_CLEAN_STRUCTURE_KEEP });
}

/// Rotates `pages` clockwise by `degrees` (multiple of 90).
pub fn rotatePages(self: Edit, pages: []const c_int, degrees: i32) Error!void {
    for (pages) |p| {
        const page = try self.call(.pdf_lookup_page_obj, .{ self.pdf, p });
        // Write directly on the page object because an inherited /Rotate may be shared.
        const rotate = try self.call(.pdf_to_int, .{try self.call(.pdf_dict_get_inheritable, .{ page, name("Rotate") })});
        try self.call(.pdf_dict_put_int, .{ page, name("Rotate"), @as(i64, @mod(rotate + degrees, 360)) });
    }
}

/// Sets `/CropBox` on `pages` to `boxes` (null skips blank pages), or to MediaBox inset by `crop.margin` when `crop.full` is true.
pub fn cropPages(self: Edit, pages: []const c_int, boxes: []const ?geometry.RectPt, crop: Document.Crop) Error!void {
    var all = mc.fz_empty_rect;
    if (!crop.full) for (boxes) |box| {
        if (box) |b| all = mc.fz_union_rect(all, mc.fz_expand_rect(mupdf.fzRect(b), crop.margin));
    };
    for (pages, 0..) |p, i| {
        // Edit page dictionary directly via pdf_lookup_page_obj to avoid loading page objects.
        const page = try self.call(.pdf_lookup_page_obj, .{ self.pdf, p });
        const media = try self.call(.pdf_dict_get_inheritable_rect, .{ page, name("MediaBox") });
        if (crop.full) {
            const inset = mc.fz_expand_rect(media, -crop.margin);
            if (crop.margin == 0 and !try self.isCropped(@intCast(p))) continue;
            try self.call(.pdf_dict_put_rect, .{ page, name("CropBox"), if (isEmpty(inset)) media else inset });
        } else if (boxes[i]) |b| {
            const cropped = mc.fz_intersect_rect(if (crop.same_size) all else mc.fz_expand_rect(mupdf.fzRect(b), crop.margin), media);
            if (!isEmpty(cropped)) try self.call(.pdf_dict_put_rect, .{ page, name("CropBox"), cropped });
        }
    }
}

/// Returns whether page `index` has a CropBox strictly smaller than its MediaBox (0.01 pt tolerance).
pub fn isCropped(self: Edit, index: usize) mupdf.Error!bool {
    const page = try self.call(.pdf_lookup_page_obj, .{ self.pdf, @as(c_int, @intCast(index)) });
    const media = try self.call(.pdf_dict_get_inheritable_rect, .{ page, name("MediaBox") });
    const cropbox = try self.call(.pdf_dict_get_inheritable_rect, .{ page, name("CropBox") });
    if (isEmpty(cropbox)) return false;
    const shown = mc.fz_intersect_rect(cropbox, media);
    const tolerance = 0.01;
    return shown.x0 - media.x0 > tolerance or shown.y0 - media.y0 > tolerance or
        media.x1 - shown.x1 > tolerance or media.y1 - shown.y1 > tolerance;
}

/// Full MediaBox in page space (ignoring CropBox) and its PDF-to-page transform `ctm`.
pub const PageArea = struct { area: Rect, ctm: Matrix };

pub fn pageArea(self: Edit, index: usize) mupdf.Error!PageArea {
    const page = try self.loadPage(self.pdf, index);
    defer self.dropPage(page);
    const media = try self.call(.pdf_dict_get_inheritable_rect, .{ page.obj, name("MediaBox") });
    var shown: Rect = undefined;
    var ctm: Matrix = undefined;
    try self.call(.pdf_page_transform, .{ page, &shown, &ctm });
    return .{ .area = mc.fz_transform_rect(media, ctm), .ctm = ctm };
}

/// Returns non-white content bounds in PDF space from a 36 dpi grayscale render, or null if blank.
pub fn contentIn(fz: *mc.fz_context, dl: *mc.fz_display_list, page: PageArea) mupdf.Error!?Rect {
    const area = page.area;
    const scale = 0.5;
    const ctm = mc.fz_concat(mc.fz_translate(-area.x0, -area.y0), mc.fz_scale(scale, scale));
    const bbox = mc.fz_round_rect(mc.fz_transform_rect(area, ctm));
    const pix = try mupdf.call(fz, .fz_new_pixmap_with_bbox, .{ mc.fz_device_gray(fz), bbox, null, @as(c_int, 0) });
    defer mc.fz_drop_pixmap(fz, pix);
    try mupdf.call(fz, .fz_clear_pixmap_with_value, .{ pix, @as(c_int, 255) });
    {
        const dev = try mupdf.call(fz, .fz_new_draw_device, .{ mc.fz_identity, pix });
        defer mc.fz_drop_device(fz, dev);
        try mupdf.call(fz, .fz_run_display_list, .{ dl, dev, ctm, mc.fz_infinite_rect, null });
        try mupdf.call(fz, .fz_close_device, .{dev});
    }

    const w: usize = @intCast(mc.fz_pixmap_width(fz, pix));
    const h: usize = @intCast(mc.fz_pixmap_height(fz, pix));
    const stride: usize = @intCast(mc.fz_pixmap_stride(fz, pix));
    const samples = mc.fz_pixmap_samples(fz, pix);
    var x0: usize = w;
    var y0: usize = h;
    var x1: usize = 0;
    var y1: usize = 0;
    for (0..h) |y| for (samples[y * stride ..][0..w], 0..) |v, x| {
        if (v >= 224) continue;
        x0 = @min(x0, x);
        x1 = @max(x1, x + 1);
        y0 = @min(y0, y);
        y1 = @max(y1, y + 1);
    };
    if (x1 == 0) return null;
    const px = makeRect(
        @floatFromInt(bbox.x0 + @as(c_int, @intCast(x0))),
        @floatFromInt(bbox.y0 + @as(c_int, @intCast(y0))),
        @floatFromInt(bbox.x0 + @as(c_int, @intCast(x1))),
        @floatFromInt(bbox.y0 + @as(c_int, @intCast(y1))),
    );
    return mc.fz_transform_rect(px, mc.fz_invert_matrix(mc.fz_concat(page.ctm, ctm)));
}

/// Inserts a blank page of `width` by `height` points before index `at`.
pub fn insertBlankPage(self: Edit, at: usize, width: f32, height: f32) Error!void {
    const page = try self.call(.pdf_add_page, .{ self.pdf, makeRect(0, 0, width, height), @as(c_int, 0), null, null });
    defer mc.pdf_drop_obj(self.fz, page);
    try self.call(.pdf_insert_page, .{ self.pdf, @as(c_int, @intCast(at)), page });
}

/// Inserts all pages of the PDF files at `paths`, in order, before page `at`.
pub fn insertFiles(self: Edit, at: usize, paths: []const [*:0]const u8) Error!void {
    var to = at;
    for (paths) |path| {
        const src: *mc.pdf_document = (try self.call(.pdf_open_document, .{path})).?;
        defer mc.pdf_drop_document(self.fz, src);
        try self.insertPdf(&to, src);
    }
}

/// Inserts all pages of the PDF document in `data` before page `at`.
pub fn insertData(self: Edit, at: usize, data: []const u8) Error!void {
    const stream = try self.call(.fz_open_memory, .{ data.ptr, data.len });
    defer mc.fz_drop_stream(self.fz, stream);
    const src: *mc.pdf_document = (try self.call(.pdf_open_document_with_stream, .{stream})).?;
    defer mc.pdf_drop_document(self.fz, src);
    var to = at;
    try self.insertPdf(&to, src);
}

fn insertPdf(self: Edit, to: *usize, src: *mc.pdf_document) Error!void {
    if (try self.call(.pdf_needs_password, .{src}) != 0) return self.fail("The document is password-protected");
    const map = try self.call(.pdf_new_graft_map, .{self.pdf});
    defer mc.pdf_drop_graft_map(self.fz, map);
    for (0..@intCast(try self.call(.pdf_count_pages, .{src}))) |i| {
        try self.call(.pdf_graft_mapped_page, .{ map, @as(c_int, @intCast(to.*)), src, @as(c_int, @intCast(i)) });
        to.* += 1;
    }
}

/// Adds URI link annotations for each rectangle in `rects` on page `index`.
pub fn addLinks(self: Edit, index: usize, rects: []const Document.SelectionRect, uri: [:0]const u8) Error!void {
    const page = try self.loadPage(self.pdf, index);
    defer mc.pdf_drop_page(self.fz, page);
    for (rects) |r| {
        const link = try self.call(.pdf_create_link, .{ page, mupdf.fzRect(r), uri.ptr });
        mc.fz_drop_link(self.fz, link);
    }
}

/// Builds an owned embedded file specification dictionary.
/// Built directly because `pdf_add_embedded_file` leaves its journal operation open on success.
// TODO: on a MuPDF update past 1.28.7, check whether `pdf_add_embedded_file` ends its
// operation on success (source/pdf/pdf-annot.c); if so, call it here instead.
fn embed(self: Edit, f: NewFile) Error!*mupdf.Obj {
    const buf = try self.call(.fz_new_buffer_from_copied_data, .{ f.data.ptr, f.data.len });
    defer mc.fz_drop_buffer(self.fz, buf);
    const file = try self.call(.pdf_add_new_dict, .{ self.pdf, @as(c_int, 3) }) orelse return self.fail("No object");
    defer mc.pdf_drop_obj(self.fz, file);
    try self.call(.pdf_dict_put, .{ file, name("Type"), name("EmbeddedFile") });
    if (f.mime) |m| try self.call(.pdf_dict_put_name, .{ file, name("Subtype"), m });
    try self.call(.pdf_update_stream, .{ self.pdf, file, buf, @as(c_int, 0) });
    const params = try self.call(.pdf_dict_put_dict, .{ file, name("Params"), @as(c_int, 2) });
    try self.call(.pdf_dict_put_int, .{ params, name("Size"), @as(i64, @intCast(f.data.len)) });
    try self.call(.pdf_dict_put_date, .{ params, name("ModDate"), f.modified });

    const fs = try self.call(.pdf_add_new_dict, .{ self.pdf, @as(c_int, 4) }) orelse return self.fail("No object");
    errdefer mc.pdf_drop_obj(self.fz, fs);
    try self.call(.pdf_dict_put, .{ fs, name("Type"), name("Filespec") });
    try self.call(.pdf_dict_put_text_string, .{ fs, name("F"), f.name.ptr });
    try self.call(.pdf_dict_put_text_string, .{ fs, name("UF"), f.name.ptr });
    const ef = try self.call(.pdf_dict_put_dict, .{ fs, name("EF"), @as(c_int, 1) });
    try self.call(.pdf_dict_put, .{ ef, name("F"), file });
    return fs;
}

/// Attaches `f` to the document's `/EmbeddedFiles` name tree, disambiguating duplicate names as `name (N).ext`.
pub fn addAttachment(self: Edit, f: NewFile) Error!void {
    var entries = try self.attachmentEntries();
    defer entries.deinit(self);
    var name_buf: [512]u8 = undefined;
    var key: [:0]const u8 = f.name;
    var n: usize = 2;
    while (entries.find(key) != null) : (n += 1) {
        const ext = std.Io.Dir.path.extension(f.name);
        key = std.fmt.bufPrintSentinel(&name_buf, "{s} ({d}){s}", .{ f.name[0 .. f.name.len - ext.len], n, ext }, 0) catch return self.fail("Name too long");
    }
    var named = f;
    named.name = key;
    const fs = try self.embed(named);
    defer mc.pdf_drop_obj(self.fz, fs);
    try entries.list.ensureUnusedCapacity(self.allocator, 1);
    entries.list.appendAssumeCapacity(.{ .key = try self.allocator.dupe(u8, key), .fs = fs });
    try self.writeAttachmentEntries(&entries);
}

/// Removes the `index`th attachment in `Read.attachments` order.
pub fn removeAttachment(self: Edit, index: usize) Error!void {
    var entries = try self.attachmentEntries();
    defer entries.deinit(self);
    if (index >= entries.list.items.len) return self.fail("No such attachment");
    self.allocator.free(entries.list.orderedRemove(index).key);
    try self.writeAttachmentEntries(&entries);
}

const Entries = struct {
    list: std.ArrayList(struct { key: []u8, fs: *mupdf.Obj }) = .empty,
    tree: ?*mupdf.Obj,

    fn find(e: *const Entries, key: []const u8) ?usize {
        for (e.list.items, 0..) |it, i| if (std.mem.eql(u8, it.key, key)) return i;
        return null;
    }

    fn deinit(e: *Entries, edit: Edit) void {
        for (e.list.items) |it| edit.allocator.free(it.key);
        e.list.deinit(edit.allocator);
        mc.pdf_drop_obj(edit.fz, e.tree);
    }
};

fn attachmentEntries(self: Edit) Error!Entries {
    const tree = try self.call(.pdf_load_name_tree, .{ self.pdf, name("EmbeddedFiles") });
    var e: Entries = .{ .tree = tree };
    errdefer e.deinit(self);
    const n = try mupdf.dictLen(self.fz, tree);
    for (0..n) |i| {
        const k = try self.call(.pdf_dict_get_key, .{ tree, @as(c_int, @intCast(i)) });
        const v = try self.call(.pdf_dict_get_val, .{ tree, @as(c_int, @intCast(i)) }) orelse continue;
        const key = try self.allocator.dupe(u8, std.mem.span(mc.pdf_to_name(self.fz, k)));
        errdefer self.allocator.free(key);
        try e.list.append(self.allocator, .{ .key = key, .fs = v });
    }
    return e;
}

fn writeAttachmentEntries(self: Edit, e: *Entries) Error!void {
    const Item = @TypeOf(e.list.items[0]);
    std.mem.sort(Item, e.list.items, {}, struct {
        fn lt(_: void, a: Item, b: Item) bool {
            return std.mem.order(u8, a.key, b.key) == .lt;
        }
    }.lt);
    const root = try mupdf.get(self.fz, try self.call(.pdf_trailer, .{self.pdf}), "Root");
    var names = try mupdf.get(self.fz, root, "Names");
    if (e.list.items.len == 0) {
        if (names != null) try self.call(.pdf_dict_del, .{ names, name("EmbeddedFiles") });
        return;
    }
    if (names == null) names = try self.call(.pdf_dict_put_dict, .{ root, name("Names"), @as(c_int, 1) });
    const arr = try self.call(.pdf_new_array, .{ self.pdf, @as(c_int, @intCast(2 * e.list.items.len)) }) orelse return self.fail("No array");
    var arr_owned = true;
    defer if (arr_owned) mc.pdf_drop_obj(self.fz, arr);
    var key_buf: [1024]u8 = undefined;
    for (e.list.items) |it| {
        const key = std.fmt.bufPrintSentinel(&key_buf, "{s}", .{it.key}, 0) catch return self.fail("Name too long");
        try self.call(.pdf_array_push_text_string, .{ arr, key.ptr });
        try self.call(.pdf_array_push, .{ arr, it.fs });
    }
    const tree = try self.call(.pdf_dict_put_dict, .{ names, name("EmbeddedFiles"), @as(c_int, 1) });
    arr_owned = false;
    try self.call(.pdf_dict_put_drop, .{ tree, name("Names"), arr });
}

/// Text mark placement relative to the displayed (rotated and cropped) page.
pub const Placement = enum(u8) { diagonal, center, top_left, top_center, top_right, bottom_left, bottom_center, bottom_right, custom };

/// Style and placement options for watermarks and Bates numbers.
pub const TextMark = struct {
    size: f32 = 72,
    rgb: [3]f32 = .{ 0.5, 0.5, 0.5 },
    opacity: f32 = 0.3,
    place: Placement = .diagonal,
    /// Edge inset in points for edge/corner placements.
    margin: f32 = 36,
    /// Normalized `(x, y)` center position in `[0, 1]` for `.custom` placement.
    at: [2]f32 = .{ 0.5, 0.5 },
};

/// Computed baseline placement in page space (y-down): start at `(dx, dy)`, rotate by `angle` degrees, translate to `(x, y)`.
pub const MarkPlace = struct { x: f32, y: f32, angle: f32, dx: f32 = 0, dy: f32 = 0, width: f32 };

/// Computes mark placement on a `w` by `h` point page for text of `width` points.
pub fn placeMark(w: f32, h: f32, width: f32, mark: TextMark) MarkPlace {
    // Helvetica cap height is approximately 0.72 em.
    const cap = mark.size * 0.72;
    return switch (mark.place) {
        .diagonal, .center, .custom => .{
            .x = if (mark.place == .custom) mark.at[0] * w else w / 2,
            .y = if (mark.place == .custom) mark.at[1] * h else h / 2,
            .angle = if (mark.place == .diagonal) std.math.radiansToDegrees(std.math.atan2(-h, w)) else 0,
            .dx = -width / 2,
            .dy = cap / 2,
            .width = width,
        },
        else => blk: {
            const tag = @tagName(mark.place);
            const x = if (std.mem.endsWith(u8, tag, "left")) mark.margin else if (std.mem.endsWith(u8, tag, "right")) w - mark.margin - width else (w - width) / 2;
            const y = if (std.mem.startsWith(u8, tag, "top")) mark.margin + cap else h - mark.margin;
            break :blk .{ .x = x, .y = y, .angle = 0, .width = width };
        },
    };
}

/// Stamps `texts[i]` in Helvetica onto page `pages[i]`.
pub fn markPages(self: Edit, pages: []const usize, texts: []const [:0]const u8, mark: TextMark) Error!void {
    const font = try self.call(.fz_new_base14_font, .{"Helvetica"}) orelse return self.fail("No font");
    defer mc.fz_drop_font(self.fz, font);
    for (pages, texts) |p, t| try self.markPage(p, t, font, mark);
}

/// Displayed page geometry (rotated and cropped, y-down) and PDF-to-display transform.
pub const PageView = struct { obj: *mupdf.Obj, ctm: Matrix, view: Rect, w: f32, h: f32 };

pub fn pageView(self: Edit, index: usize) Error!PageView {
    const page_obj = try self.call(.pdf_lookup_page_obj, .{ self.pdf, @as(c_int, @intCast(index)) }) orelse return self.fail("No such page");
    var box: Rect = undefined;
    var ctm: Matrix = undefined;
    try self.call(.pdf_page_obj_transform, .{ page_obj, &box, &ctm });
    const view = mc.fz_transform_rect(box, ctm);
    return .{ .obj = page_obj, .ctm = ctm, .view = view, .w = view.x1 - view.x0, .h = view.y1 - view.y0 };
}

fn markPage(self: Edit, index: usize, text: [:0]const u8, font: *mc.fz_font, mark: TextMark) Error!void {
    const fz = self.fz;
    var pw: PageWriter = try .begin(self, index);
    defer pw.deinit(fz);

    const tx = try self.call(.fz_new_text, .{}) orelse return self.fail("No text");
    defer mc.fz_drop_text(fz, tx);
    const p = placeMark(pw.pv.w, pw.pv.h, try mupdf.showString(fz, tx, font, text, mark.size), mark);
    const at = mc.fz_concat(mc.fz_concat(mc.fz_translate(p.dx, p.dy), mc.fz_rotate(p.angle)), mc.fz_translate(p.x, p.y));
    try self.call(.fz_fill_text, .{ pw.dev, tx, at, mc.fz_device_rgb(fz), &mark.rgb, mark.opacity, mc.fz_default_color_params });
    try pw.finish(self);
}

const PageWriter = struct {
    pv: PageView,
    dev: *mc.fz_device,
    res: ?*mupdf.Obj,
    buf: ?*mc.fz_buffer,

    fn begin(edit: Edit, index: usize) Error!PageWriter {
        const pv = try edit.pageView(index);
        var res: ?*mupdf.Obj = null;
        var buf: ?*mc.fz_buffer = null;
        errdefer mc.pdf_drop_obj(edit.fz, res);
        errdefer mc.fz_drop_buffer(edit.fz, buf);
        const dev = try edit.call(.pdf_page_write, .{ edit.pdf, makeRect(0, 0, pv.w, pv.h), &res, &buf }) orelse return edit.fail("No device");
        return .{ .pv = pv, .dev = dev, .res = res, .buf = buf };
    }

    fn deinit(pw: *PageWriter, fz: *mc.fz_context) void {
        mc.fz_drop_device(fz, pw.dev);
        mc.pdf_drop_obj(fz, pw.res);
        mc.fz_drop_buffer(fz, pw.buf);
    }

    fn finish(pw: *PageWriter, edit: Edit) Error!void {
        try edit.call(.fz_close_device, .{pw.dev});
        try edit.stampForm(pw.pv, pw.res, pw.buf);
    }
};

/// Wraps `buf` (in displayed page space) as a Form XObject and appends it over `pv`'s content streams.
pub fn stampForm(self: Edit, pv: PageView, res: ?*mupdf.Obj, buf: ?*mc.fz_buffer) Error!void {
    const fz = self.fz;
    const page_obj = pv.obj;
    const view = pv.view;
    const ctm = pv.ctm;
    const w = pv.w;
    const h = pv.h;

    const unflip: Matrix = .{ .a = 1, .b = 0, .c = 0, .d = -1, .e = view.x0, .f = view.y0 + h };
    const matrix = mc.fz_concat(unflip, mc.fz_invert_matrix(ctm));
    const form = try self.call(.pdf_new_xobject, .{ self.pdf, makeRect(0, 0, w, h), matrix, res, buf }) orelse return self.fail("No stream");
    defer mc.pdf_drop_obj(fz, form);

    // Copy resource dictionaries because they may be inherited or shared across pages.
    const old_res = try self.call(.pdf_dict_get_inheritable, .{ page_obj, name("Resources") });
    const new_res = (if (old_res != null) try self.call(.pdf_copy_dict, .{old_res}) else try self.call(.pdf_new_dict, .{ self.pdf, @as(c_int, 1) })) orelse return self.fail("No object");
    try self.call(.pdf_dict_put_drop, .{ page_obj, name("Resources"), new_res });
    const old_xo = try mupdf.get(fz, new_res, "XObject");
    const new_xo = (if (old_xo != null) try self.call(.pdf_copy_dict, .{old_xo}) else try self.call(.pdf_new_dict, .{ self.pdf, @as(c_int, 1) })) orelse return self.fail("No object");
    try self.call(.pdf_dict_put_drop, .{ new_res, name("XObject"), new_xo });
    var key_buf: [32]u8 = undefined;
    var n: usize = 1;
    const key = while (true) : (n += 1) {
        const k = std.fmt.bufPrintSentinel(&key_buf, "TpzMark{d}", .{n}, 0) catch unreachable;
        if (try self.call(.pdf_dict_gets, .{ new_xo, k.ptr }) == null) break k;
    };
    try self.call(.pdf_dict_puts, .{ new_xo, key.ptr, form });

    // Wrap existing streams in q...Q so their graphics state cannot leak into the stamped form.
    var end_buf: [64]u8 = undefined;
    const tail = std.fmt.bufPrint(&end_buf, "Q\nq /{s} Do Q\n", .{key}) catch unreachable;
    const contents = try self.call(.pdf_new_array, .{ self.pdf, @as(c_int, 3) }) orelse return self.fail("No array");
    defer mc.pdf_drop_obj(fz, contents);
    try self.pushStream(contents, "q\n");
    const old = try mupdf.get(fz, page_obj, "Contents");
    if (try self.call(.pdf_is_array, .{old}) != 0) {
        for (0..try mupdf.arrayLen(fz, old)) |i| try self.call(.pdf_array_push, .{ contents, try mupdf.arrayGet(fz, old, i) });
    } else if (old != null) try self.call(.pdf_array_push, .{ contents, old });
    try self.pushStream(contents, tail);
    try self.call(.pdf_dict_put, .{ page_obj, name("Contents"), contents });
}

fn pushStream(self: Edit, array: *mupdf.Obj, ops: []const u8) Error!void {
    const s = try self.newStream(ops);
    defer mc.pdf_drop_obj(self.fz, s);
    try self.call(.pdf_array_push, .{ array, s });
}

/// Adds a PDF content stream containing `ops`; caller owns the returned indirect reference.
pub fn newStream(self: Edit, ops: []const u8) Error!*Obj {
    const buf = try self.call(.fz_new_buffer_from_copied_data, .{ ops.ptr, ops.len });
    defer mc.fz_drop_buffer(self.fz, buf);
    return try self.call(.pdf_add_stream, .{ self.pdf, buf, null, @as(c_int, 0) }) orelse self.fail("No stream");
}

/// Sets a page label range starting at `index` with `style`, `prefix`, and initial number `start`.
pub fn setPageNumbering(self: Edit, index: usize, style: Document.NumberStyle, prefix: [:0]const u8, start: u32) Error!void {
    try self.call(.pdf_set_page_labels, .{ self.pdf, @as(c_int, @intCast(index)), @as(mc.pdf_page_label_style, @intCast(@backingInt(style))), prefix.ptr, @as(c_int, @intCast(start)) });
}

/// Removes the page label range starting at `index`.
pub fn removePageNumbering(self: Edit, index: usize) Error!void {
    try self.call(.pdf_delete_page_labels, .{ self.pdf, @as(c_int, @intCast(index)) });
}

/// Replaces the PDF outline with depth-first `items`; empty removes `/Outlines`.
/// Existing items keep their action, color, and style; new items link to their target page.
pub fn setOutline(self: Edit, items: []const Document.OutlineItem) Error!void {
    const root = try mupdf.get(self.fz, try self.call(.pdf_trailer, .{self.pdf}), "Root");
    if (items.len == 0) return self.call(.pdf_dict_del, .{ root, name("Outlines") });
    var outlines = try mupdf.get(self.fz, root, "Outlines");
    if (try self.call(.pdf_is_dict, .{outlines}) == 0) {
        outlines = try self.call(.pdf_add_new_dict, .{ self.pdf, @as(c_int, 4) });
        try self.call(.pdf_dict_put_drop, .{ root, name("Outlines"), outlines });
    }
    try self.call(.pdf_dict_put, .{ outlines, name("Type"), name("Outlines") });
    try self.call(.pdf_dict_del, .{ outlines, name("First") });
    try self.call(.pdf_dict_del, .{ outlines, name("Last") });

    const Node = struct {
        obj: ?*Obj = null,
        parent: ?usize = null,
        last: ?usize = null,
        shown: i64 = 0,
    };
    const nodes = try self.allocator.alloc(Node, items.len);
    defer {
        for (nodes) |n| mc.pdf_drop_obj(self.fz, n.obj);
        self.allocator.free(nodes);
    }
    @memset(nodes, .{});
    var taken: std.AutoHashMapUnmanaged(i32, void) = .empty;
    defer taken.deinit(self.allocator);
    var root_last: ?usize = null;
    var stack: [Document.max_outline_depth]usize = undefined;
    var depth: usize = 0;
    for (items, nodes, 0..) |item, *node, i| {
        const d = @min(item.depth, if (i == 0) 0 else depth + 1, Document.max_outline_depth - 1);
        depth = d;
        stack[d] = i;
        node.parent = if (d > 0) stack[d - 1] else null;
        node.obj = try self.outlineObject(item, outlines, &taken);

        const p_obj = if (node.parent) |p| nodes[p].obj else outlines;
        const p_last = if (node.parent) |p| &nodes[p].last else &root_last;
        try self.call(.pdf_dict_put, .{ node.obj, name("Parent"), p_obj });
        if (p_last.*) |prev| {
            try self.call(.pdf_dict_put, .{ nodes[prev].obj, name("Next"), node.obj });
            try self.call(.pdf_dict_put, .{ node.obj, name("Prev"), nodes[prev].obj });
        } else {
            try self.call(.pdf_dict_put, .{ p_obj, name("First"), node.obj });
        }
        try self.call(.pdf_dict_put, .{ p_obj, name("Last"), node.obj });
        p_last.* = i;
    }
    // Accumulate descendant /Count bottom-up so each parent sees finalized child counts.
    var root_shown: i64 = 0;
    var i = items.len;
    while (i > 0) {
        i -= 1;
        const node = nodes[i];
        const adds = 1 + if (items[i].open) node.shown else 0;
        if (node.parent) |p| nodes[p].shown += adds else root_shown += adds;
        if (node.last != null) try self.call(.pdf_dict_put_int, .{ node.obj, name("Count"), if (items[i].open) node.shown else -node.shown });
    }
    try self.call(.pdf_dict_put_int, .{ outlines, name("Count"), root_shown });
}

fn outlineObject(self: Edit, item: Document.OutlineItem, outlines: ?*Obj, taken: *std.AutoHashMapUnmanaged(i32, void)) Error!*Obj {
    var found: ?*Obj = null;
    if (item.obj > 0 and item.obj < mc.pdf_xref_len(self.fz, self.pdf)) {
        const obj = try self.call(.pdf_new_indirect, .{ self.pdf, @as(i64, item.obj), @as(c_int, 0) });
        errdefer mc.pdf_drop_obj(self.fz, obj);
        const usable = try self.call(.pdf_is_dict, .{obj}) != 0 and try self.call(.pdf_objcmp, .{ obj, outlines }) != 0 and
            !(try taken.getOrPut(self.allocator, item.obj)).found_existing;
        if (usable) found = obj else mc.pdf_drop_obj(self.fz, obj);
    }
    const obj: *Obj = found orelse (try self.call(.pdf_add_new_dict, .{ self.pdf, @as(c_int, 4) })).?;
    errdefer mc.pdf_drop_obj(self.fz, obj);
    if (found == null) {
        if (item.page) |p| if (p < try self.call(.pdf_count_pages, .{self.pdf}))
            try self.call(.pdf_dict_put_drop, .{ obj, name("Dest"), try self.newDest(p, item.y_pt) });
    }
    inline for (.{ "Parent", "Prev", "Next", "First", "Last", "Count" }) |key| try self.call(.pdf_dict_del, .{ obj, name(key) });
    try self.call(.pdf_dict_put_text_string, .{ obj, name("Title"), item.title.ptr });
    return obj;
}

fn newDest(self: Edit, page: usize, y: f32) mupdf.Error!*Obj {
    const nan = std.math.nan(f32);
    const uri = try self.call(.fz_format_link_uri, .{ &self.pdf.super, mc.fz_make_link_dest_xyz(0, @intCast(page), nan, y, nan) });
    defer mc.fz_free(self.fz, uri);
    return (try self.call(.pdf_new_dest_from_link, .{ self.pdf, uri, @as(c_int, 0) })).?;
}
