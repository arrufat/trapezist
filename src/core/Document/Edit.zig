//! PDF edits, made inside an undo step that Document begins and ends.
//! Throwing MuPDF calls go through the shim and fail with error.MuPdf.

const std = @import("std");
const Allocator = std.mem.Allocator;
const mc = @import("mupdf_c");
const mupdf = @import("../mupdf.zig");
const geometry = @import("../geometry.zig");
const name = mupdf.pdfName;
const Document = @import("../Document.zig");
const FontMap = @import("FontMap.zig");
const installed_fonts = @import("../installed_fonts.zig");
const DocFonts = @import("DocFonts.zig");
const lists = @import("lists.zig");
const FormData = @import("FormData.zig");
const ocr = @import("../ocr.zig");
const cff = @import("cff.zig");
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
/// Unix seconds, for annotation dates
now: i64,
/// Author of new annotations; empty for none
author: [:0]const u8,

fn call(self: Edit, comptime f: @TypeOf(.enum_literal), args: anytype) mupdf.Error!mupdf.Result(f, @TypeOf(args)) {
    return mupdf.call(self.fz, f, args);
}

fn fail(self: Edit, msg: [*:0]const u8) mupdf.Error {
    return mupdf.fail(self.fz, msg);
}

fn loadPage(self: Edit, doc: *mc.pdf_document, index: usize) mupdf.Error!*Page {
    return try self.call(.pdf_load_page, .{ doc, @as(c_int, @intCast(index)) });
}

fn dropPage(self: Edit, page: *Page) void {
    mc.pdf_drop_page(self.fz, page);
}

fn findAnnot(self: Edit, page: *Page, obj_num: i32) mupdf.Error!*Annot {
    return mupdf.findAnnot(self.fz, page, obj_num) orelse self.fail("Annotation not found");
}

fn objNum(self: Edit, annot: *Annot) i32 {
    return mc.pdf_to_num(self.fz, mc.pdf_annot_obj(self.fz, annot));
}

fn annotType(self: Edit, annot: *Annot) mupdf.Error!AnnotType {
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

// ---- Annotations ----

/// A new annotation, or the changes to one
pub const AnnotSpec = struct {
    type: AnnotType = mc.PDF_ANNOT_UNKNOWN,
    /// A Stamp's image is fitted top-left first
    rect: ?Rect = null,
    /// Text markup and Redact
    quads: []const Rect = &.{},
    /// Line ends, Polygon corners, Ink strokes
    points: []const Point = &.{},
    /// Points in each Ink stroke
    strokes: []const c_int = &.{},
    /// Text colour for FreeText
    rgb: ?[3]f32 = null,
    opacity: ?f32 = null,
    border_width: ?f32 = null,
    /// Also a text field's value
    contents: ?[*:0]const u8 = null,
    /// Notes only
    icon: ?[*:0]const u8 = null,
    in_reply_to: ?i32 = null,
    /// FreeText only
    font: ?struct { name: [*:0]const u8, size: f32 } = null,
    /// FileAttachment only: the file it carries
    file: ?NewFile = null,
    /// Stamp only; the file name goes in its contents
    image_path: ?[*:0]const u8 = null,
    /// Stamp only, in place of `image_path`: an image file's bytes, as PNG or JPEG
    image_data: ?[]const u8 = null,
    /// Stamp only: the picture's every pixel in this colour, keeping its transparency, as
    /// a handwritten signature in another ink
    ink: ?[3]u8 = null,
    /// Redact only: text drawn on the area once applied
    overlay_text: ?[*:0]const u8 = null,
    /// Redact only: `overlay_text` repeated to fill the area
    overlay_repeat: bool = false,
};

/// A file to embed, modified at `modified` (Unix seconds)
pub const NewFile = struct {
    name: [:0]const u8,
    mime: ?[*:0]const u8 = null,
    data: []const u8,
    modified: i64,
};

/// Which parts of an AnnotSpec `editAnnot` sets
pub const Fields = packed struct {
    rect: bool = false,
    /// FreeText font, size and colour
    font: bool = false,
    contents: bool = false,
    /// Set modification date to now
    date: bool = false,
    color: bool = false,
    /// Stroked annotations only
    border: bool = false,
    /// Stamp image, keeping the width; height follows the image
    image: bool = false,
    /// Toggle a checkbox or radio button
    toggle: bool = false,
    /// Text field value, from `contents`
    value: bool = false,
    /// Redact only, from `overlay_text`
    overlay_text: bool = false,
    /// Redact only, from `overlay_repeat`
    overlay_repeat: bool = false,
};

/// MuPDF sets neither date itself
fn date(self: Edit, annot: *Annot, made: bool) void {
    // Not every type holds dates
    if (made) self.call(.pdf_set_annot_creation_date, .{ annot, self.now }) catch {};
    self.call(.pdf_set_annot_modification_date, .{ annot, self.now }) catch {};
}

/// Sets author and dates
fn createAnnot(self: Edit, page: *Page, t: AnnotType) mupdf.Error!*Annot {
    const annot: *Annot = (try self.call(.pdf_create_annot, .{ page, t })).?;
    errdefer mc.pdf_drop_annot(self.fz, annot);
    if (self.author.len > 0) try self.call(.pdf_set_annot_author, .{ annot, self.author.ptr });
    self.date(annot, true);
    return annot;
}

/// Natural size scaled down to fit `box`, top-left at the box's, kept on the page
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

/// The stamp's picture, from its file or its bytes, in its ink
fn newImage(self: Edit, spec: AnnotSpec) mupdf.Error!?*mc.fz_image {
    const image = if (spec.image_path) |path| try self.call(.fz_new_image_from_file, .{path}) else blk: {
        const data = spec.image_data orelse return null;
        const buffer = try self.call(.fz_new_buffer_from_copied_data, .{ data.ptr, data.len });
        defer mc.fz_drop_buffer(self.fz, buffer);
        break :blk try self.call(.fz_new_image_from_buffer, .{buffer});
    };
    return inInk(self.fz, image.?, spec.ink);
}

/// Owned `image`, turned into `ink` if any
fn inInk(fz: *mc.fz_context, image: *mc.fz_image, ink: ?[3]u8) mupdf.Error!*mc.fz_image {
    const in = ink orelse return image;
    defer mc.fz_drop_image(fz, image);
    return inked(fz, image, in);
}

/// `image` with every pixel in `ink`, keeping its transparency; owned. One with no
/// transparency would turn a solid block, so it stays as it is
pub fn inked(fz: *mc.fz_context, image: *mc.fz_image, ink: [3]u8) mupdf.Error!*mc.fz_image {
    const pix = (try mupdf.call(fz, .fz_get_pixmap_from_image, .{ image, null, null, null, null })).?;
    defer mc.fz_drop_pixmap(fz, pix);
    if (mc.fz_pixmap_alpha(fz, pix) == 0) return mc.fz_keep_image(fz, image).?;
    const rgb = (try mupdf.call(fz, .fz_convert_pixmap, .{ pix, mc.fz_device_rgb(fz), null, null, mc.fz_default_color_params, @as(c_int, 1) })).?;
    defer mc.fz_drop_pixmap(fz, rgb);
    const w: usize = @intCast(mc.fz_pixmap_width(fz, rgb));
    const h: usize = @intCast(mc.fz_pixmap_height(fz, rgb));
    const stride: usize = @intCast(mc.fz_pixmap_stride(fz, rgb));
    const samples = mc.fz_pixmap_samples(fz, rgb);
    // MuPDF's pixmaps are premultiplied
    Document.tintPremultiplied(samples[0 .. stride * h], w, h, stride, ink);
    return (try mupdf.call(fz, .fz_new_image_from_pixmap, .{ rgb, null })).?;
}

/// The file's name, if any, goes in the contents
fn setStampImage(self: Edit, annot: *Annot, image: *mc.fz_image, path: ?[*:0]const u8) mupdf.Error!void {
    try self.call(.pdf_set_annot_stamp_image, .{ annot, image });
    if (path) |p| try self.call(.pdf_set_annot_contents, .{ annot, mc.fz_basename(p) });
}

/// Returns the new annotation's object number
pub fn addAnnot(self: Edit, page_index: usize, spec: AnnotSpec) Error!i32 {
    const page = try self.loadPage(self.pdf, page_index);
    defer self.dropPage(page);
    return self.addAnnotOn(page, spec);
}

/// As `addAnnot`, on a page the caller keeps loaded, for many annotations at once:
/// loading a page loads all its annotations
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
        // Typewriter: no border or background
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

/// Toggle or fill widget `obj_num`, as `fields` says; true if its field has other
/// widgets, which show the same value and may be on other pages
pub fn editFieldValue(self: Edit, page_index: usize, obj_num: i32, fields: Fields, spec: AnnotSpec) Error!bool {
    try self.editAnnot(page_index, obj_num, fields, spec);
    const page = try self.loadPage(self.pdf, page_index);
    defer self.dropPage(page);
    const obj = mc.pdf_annot_obj(self.fz, try self.findAnnot(page, obj_num)).?;
    return self.redrawShared(try mupdf.fieldOf(self.fz, obj));
}

/// Redraw `field`'s widgets on other pages if it has several; returns whether it has
fn redrawShared(self: Edit, field: *Obj) Error!bool {
    if (try mupdf.arrayLen(self.fz, try mupdf.get(self.fz, field, "Kids")) <= 1) return false;
    try mupdf.redrawWidgets(self.fz, self.pdf, field);
    return true;
}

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
        // Its field's other widgets change with it, maybe on other pages; see
        // editFieldValue for those not open
        _ = try self.call(.pdf_update_open_pages, .{self.pdf});
    } else {
        try self.call(.pdf_update_annot, .{annot});
        // pdf_update_annot redraws turned pictures upright
        try self.drawTurnedStamp(annot);
    }
}

// ---- Form fields ----
//
// MuPDF draws and fills form fields, but has no call to create one but a signature
// field (pdf_create_signature_widget), nor to set a field's flags, name or entries: so
// these write the field dictionaries by hand, as pdf_create_signature_widget does. If
// MuPDF ever offers such calls, drop this code for them.

/// The document's AcroForm field list, made if missing
fn formFields(self: Edit) mupdf.Error!*Obj {
    const root = (try mupdf.get(self.fz, try self.call(.pdf_trailer, .{self.pdf}), "Root")) orelse return self.fail("No document catalog");
    const form = try mupdf.get(self.fz, root, "AcroForm") orelse try self.call(.pdf_dict_put_dict, .{ root, name("AcroForm"), @as(c_int, 1) });
    return try mupdf.get(self.fz, form, "Fields") orelse (try self.call(.pdf_dict_put_array, .{ form, name("Fields"), @as(c_int, 1) })).?;
}

/// A colour array of one grey level, put at `key` of `dict`
fn putGray(self: Edit, dict: *Obj, comptime key: []const u8, level: f32) mupdf.Error!void {
    const a = (try self.call(.pdf_dict_put_array, .{ dict, name(key), @as(c_int, 1) })).?;
    try self.call(.pdf_array_push_real, .{ a, level });
}

/// Font size, in whole points up to 12, for a line of text in a field `height` points tall
pub fn fieldFontSize(height: f32) f32 {
    return std.math.clamp(@floor((height - 2.0) * 0.7), 4.0, 12.0);
}

/// A new field of `kind` filling `rect`, named after its kind ("Text0", "Check1"…),
/// with a thin black border on white, but for a signature field, which shows how to
/// sign it. A radio button joins the group of radio button
/// `join` on the page, if given, else starts a group ("Radio0"…). Returns its object
/// number. By hand, as MuPDF has no call for it; see above.
pub fn addField(self: Edit, page_index: usize, kind: Document.FieldKind, rect: Rect, join: ?i32) Error!i32 {
    const page = try self.loadPage(self.pdf, page_index);
    defer self.dropPage(page);
    if (kind == .signature) {
        const annot = try self.addSignatureField(page, rect, false);
        defer mc.pdf_drop_annot(self.fz, annot);
        try self.call(.pdf_update_annot, .{annot});
        return self.objNum(annot);
    }
    const group: ?*Obj = if (kind == .radio) try self.radioGroup(page, join) else null;
    defer if (group) |g| mc.pdf_drop_obj(self.fz, g);
    // Not createAnnot: a widget's /T is its name, not its author
    const annot: *Annot = (try self.call(.pdf_create_annot, .{ page, mc.PDF_ANNOT_WIDGET })).?;
    defer mc.pdf_drop_annot(self.fz, annot);
    const obj = mc.pdf_annot_obj(self.fz, annot);

    if (group == null) {
        var buf: [128:0]u8 = @splat(0);
        const field_name = try self.newFieldName(switch (kind) {
            .text => "Text",
            .checkbox => "Check",
            .radio, .signature => unreachable,
            .dropdown => "Choice",
        }, obj, &buf);
        try self.call(.pdf_dict_put_text_string, .{ obj, name("T"), field_name.ptr });
        try self.call(.pdf_array_push, .{ try self.formFields(), obj });
    }

    try self.call(.pdf_set_annot_rect, .{ annot, rect });
    // A size fitting the box's height, not 0: MuPDF's auto size makes a line of text
    // as tall as the box. A checkbox's mark fits its box whatever the size.
    var da: [32:0]u8 = @splat(0);
    _ = std.fmt.bufPrint(&da, "/Helv {d} Tf 0 g", .{switch (kind) {
        .checkbox, .radio => 0,
        .text, .dropdown => fieldFontSize(rect.y1 - rect.y0),
        .signature => unreachable,
    }}) catch unreachable;
    try self.call(.pdf_dict_put_text_string, .{ obj, name("DA"), &da });
    const mk = (try self.call(.pdf_dict_put_dict, .{ obj, name("MK"), @as(c_int, 2) })).?;
    try self.putGray(mk, "BC", 0);
    try self.putGray(mk, "BG", 1);
    try mupdf.turnWithPage(self.fz, page, obj);
    const bs = (try self.call(.pdf_dict_put_dict, .{ obj, name("BS"), @as(c_int, 2) })).?;
    try self.call(.pdf_dict_put_int, .{ bs, name("W"), @as(i64, 1) });
    try self.call(.pdf_dict_put, .{ bs, name("S"), name("S") });
    switch (kind) {
        .text => try self.call(.pdf_dict_put, .{ obj, name("FT"), name("Tx") }),
        .checkbox => {
            try self.call(.pdf_dict_put, .{ obj, name("FT"), name("Btn") });
            try self.call(.pdf_dict_put, .{ obj, name("V"), name("Off") });
            try self.call(.pdf_dict_put, .{ obj, name("AS"), name("Off") });
        },
        // A button of its group's field, named by it, with an on state of its own, or
        // choosing one would choose all
        .radio => try self.joinRadioGroup(annot, group.?),
        // Entries are added from its properties
        .dropdown => {
            try self.call(.pdf_dict_put, .{ obj, name("FT"), name("Ch") });
            try self.call(.pdf_dict_put_int, .{ obj, name("Ff"), mupdf.ff_combo });
            _ = try self.call(.pdf_dict_put_array, .{ obj, name("Opt"), @as(c_int, 0) });
        },
        .signature => unreachable,
    }
    try self.call(.pdf_update_annot, .{annot});
    return self.objNum(annot);
}

/// Where a certificate signature goes: an unsigned signature field, by its widget's
/// object number, a new one filling a rectangle, in points, or a new one of no size,
/// which shows nowhere, as Acrobat writes invisible signatures
pub const SignTarget = union(enum) {
    field: i32,
    rect: geometry.RectPt,
    /// A new field of no size, shown on no page: viewers list it with the others
    invisible,
};

/// Sign `target` on page `page_index` with `signer`, as `holder`, shown as `shown`. The
/// signature itself is made when saving; returns the field's object number.
pub fn signField(self: Edit, page_index: usize, target: SignTarget, signer: *mc.pdf_pkcs7_signer, opts: Document.SignOptions, holder: [:0]const u8, shown: [:0]const u8) Error!i32 {
    const page = try self.loadPage(self.pdf, page_index);
    defer self.dropPage(page);
    const created = switch (target) {
        .field => null,
        .rect => |rect| try self.addSignatureField(page, fzRect(rect), opts.lock_fields),
        .invisible => try self.addSignatureField(page, .{ .x0 = 0, .y0 = 0, .x1 = 0, .y1 = 0 }, opts.lock_fields),
    };
    defer if (created) |a| mc.pdf_drop_annot(self.fz, a);
    const annot = created orelse try self.findAnnot(page, target.field);
    const obj = mc.pdf_annot_obj(self.fz, annot);
    if (try self.call(.pdf_signature_is_signed, .{ self.pdf, obj }) != 0) return self.fail("The field is signed already");

    const rect = try self.call(.pdf_annot_rect, .{annot});
    // None for a field without size, an invisible signature
    const appearance = if (mc.fz_is_empty_rect(rect) != 0) null else try signatureAppearance(self.fz, rect, opts, shown);
    defer mc.fz_drop_display_list(self.fz, appearance);
    // Turned as the widget is, which MuPDF's signing doesn't do; drop once it does
    if (appearance) |list| {
        const turn = mc.fz_rotate(@floatFromInt(try mupdf.widgetTurn(self.fz, annot)));
        try self.call(.pdf_set_annot_appearance_from_display_list, .{ annot, "N", null, turn, list });
    }
    try self.call(.pdf_sign_signature_with_appearance, .{ annot, signer, self.now, null });
    // MuPDF starts a new increment for any change after signing (ensure_incremental_xref),
    // which the signature wouldn't cover; these changes, and the dates saving updates, are
    // the signature's own. Document clears this after saving. Drop it, but for the dates,
    // once MuPDF lets the signer set the /SubFilter.
    self.pdf.disallow_new_increments = 1;
    errdefer self.pdf.disallow_new_increments = 0;

    const v = try mupdf.get(self.fz, obj, "V") orelse return self.fail("The signature has no value");
    // MuPDF writes every signature as adbe.pkcs7.detached; ours are PAdES. Drop this once
    // MuPDF lets the signer say.
    try self.call(.pdf_dict_put_name, .{ v, name("SubFilter"), "ETSI.CAdES.detached" });
    if (holder.len > 0) try self.call(.pdf_dict_put_text_string, .{ v, name("Name"), holder.ptr });
    if (opts.reason) |r| if (r.len > 0) try self.call(.pdf_dict_put_text_string, .{ v, name("Reason"), r.ptr });
    if (opts.location) |l| if (l.len > 0) try self.call(.pdf_dict_put_text_string, .{ v, name("Location"), l.ptr });
    return self.objNum(annot);
}

/// How a signature by `shown` looks in `rect`: the handwritten signature `opts` gives, else
/// the name if it says to, beside its text; owned
pub fn signatureAppearance(fz: *mc.fz_context, rect: Rect, opts: Document.SignOptions, shown: [:0]const u8) mupdf.Error!*mc.fz_display_list {
    const image = if (opts.image_path) |p| try signatureImage(fz, p, opts.ink) else null;
    defer if (image) |i| mc.fz_drop_image(fz, i);
    return appearanceWith(fz, rect, image, opts, shown);
}

/// The handwritten signature at `path`, in `ink` if any; owned
pub fn signatureImage(fz: *mc.fz_context, path: [:0]const u8, ink: ?[3]u8) mupdf.Error!*mc.fz_image {
    return inInk(fz, (try mupdf.call(fz, .fz_new_image_from_file, .{path.ptr})).?, ink);
}

/// As `signatureAppearance`, with the handwritten signature `image` already read
pub fn appearanceWith(fz: *mc.fz_context, rect: Rect, image: ?*mc.fz_image, opts: Document.SignOptions, shown: [:0]const u8) mupdf.Error!*mc.fz_display_list {
    return (try mupdf.call(fz, .pdf_signature_appearance_signed, .{
        rect,
        @as(mc.fz_text_language, mc.FZ_LANG_UNSET),
        image,
        if (image == null and opts.show_name) shown.ptr else null,
        if (opts.text) |t| t.ptr else null,
        @as(c_int, 0),
    })) orelse error.MuPdf;
}

/// A signature field filling `rect`, as pdf_create_signature_widget makes one, but named
/// as other new fields ("Signature0"…) and locking the other fields only if `lock`.
/// pdf_create_signature_widget always locks them, and on failure returns a deleted widget.
fn addSignatureField(self: Edit, page: *Page, rect: Rect, lock: bool) Error!*Annot {
    const annot: *Annot = (try self.call(.pdf_create_annot, .{ page, mc.PDF_ANNOT_WIDGET })).?;
    errdefer mc.pdf_drop_annot(self.fz, annot);
    const obj = mc.pdf_annot_obj(self.fz, annot);
    var buf: [128:0]u8 = @splat(0);
    try self.call(.pdf_dict_put_text_string, .{ obj, name("T"), (try self.newFieldName("Signature", obj, &buf)).ptr });
    try self.call(.pdf_array_push, .{ try self.formFields(), obj });
    try self.call(.pdf_set_annot_rect, .{ annot, rect });
    try self.call(.pdf_dict_put, .{ obj, name("FT"), name("Sig") });
    try self.call(.pdf_dict_put_int, .{ obj, name("F"), @as(i64, mc.PDF_ANNOT_IS_PRINT) });
    try self.call(.pdf_dict_put_text_string, .{ obj, name("DA"), "/Helv 0 Tf 0 g" });
    try mupdf.turnWithPage(self.fz, page, obj);
    if (lock) {
        const l = (try self.call(.pdf_dict_put_dict, .{ obj, name("Lock"), @as(c_int, 1) })).?;
        try self.call(.pdf_dict_put, .{ l, name("Action"), name("All") });
    }
    return annot;
}

/// The radio group of radio button `join` on `page`, else a new one in the form; owned
fn radioGroup(self: Edit, page: *Page, join: ?i32) Error!*Obj {
    if (join) |j| if (mupdf.findAnnot(self.fz, page, j)) |a| {
        const parent = try mupdf.get(self.fz, mc.pdf_annot_obj(self.fz, a), "Parent");
        if (parent) |p| if (try self.call(.pdf_field_flags, .{p}) & mupdf.ff_radio != 0) return mc.pdf_keep_obj(self.fz, p).?;
    };
    var buf: [128:0]u8 = @splat(0);
    return self.newRadioGroup(try self.newFieldName("Radio", null, &buf));
}

/// `prefix` numbered from 0 ("Text0", "Text1"…), the first no field has, in `buf`.
/// Unlike pdf_create_field_name, which looks only in the form, it skips the names of
/// fields on the pages the form leaves out. `skip` is the widget being named.
fn newFieldName(self: Edit, prefix: []const u8, skip: ?*Obj, buf: *[128:0]u8) Error![:0]const u8 {
    var taken = try self.fieldNames(skip);
    defer freeFieldNames(self.allocator, &taken);
    var first: [32]u8 = undefined;
    return freeFieldName(&taken, std.fmt.bufPrint(&first, "{s}0", .{prefix}) catch unreachable, prefix, buf);
}

/// A radio group named `group_name`, in the form; owned
fn newRadioGroup(self: Edit, group_name: [*:0]const u8) Error!*Obj {
    const dict = (try self.call(.pdf_new_dict, .{ self.pdf, @as(c_int, 5) })).?;
    defer mc.pdf_drop_obj(self.fz, dict);
    try self.call(.pdf_dict_put_text_string, .{ dict, name("T"), group_name });
    try self.call(.pdf_dict_put, .{ dict, name("FT"), name("Btn") });
    // Choosing the chosen one keeps it, as readers expect of radio buttons
    try self.call(.pdf_dict_put_int, .{ dict, name("Ff"), mupdf.ff_radio | mupdf.ff_no_toggle_to_off });
    try self.call(.pdf_dict_put, .{ dict, name("V"), name("Off") });
    _ = try self.call(.pdf_dict_put_array, .{ dict, name("Kids"), @as(c_int, 2) });
    const group = (try self.call(.pdf_add_object, .{ self.pdf, dict })).?;
    errdefer mc.pdf_drop_obj(self.fz, group);
    try self.call(.pdf_array_push, .{ try self.formFields(), group });
    return group;
}

/// Radio button `annot` added to `group`, with an on state of its own
fn joinRadioGroup(self: Edit, annot: *Annot, group: *Obj) Error!void {
    const obj = mc.pdf_annot_obj(self.fz, annot);
    try self.call(.pdf_dict_put, .{ obj, name("Parent"), group });
    const kids = try mupdf.get(self.fz, group, "Kids") orelse (try self.call(.pdf_dict_put_array, .{ group, name("Kids"), @as(c_int, 1) })).?;
    try self.call(.pdf_array_push, .{ kids, obj });
    var value: [32:0]u8 = @splat(0);
    try self.setOnState(annot, try self.newOnState(group, &value), false);
}

/// Keys a field's widgets inherit from it, for a copy to stand alone (PDF 32000 table
/// 220 and 222; /V is left behind)
const inherited_field_keys = .{ "FT", "Ff", "DA", "Q", "Opt", "MaxLen", "TU" };

/// Copied widget `dst` made a field of its own, as the clipboard holds no form: what it
/// inherits from `src`'s field put on it, its value dropped. `map` grafts into the copy's
/// document.
fn standaloneField(self: Edit, src: *Obj, dst: *Obj, map: ?*mc.pdf_graft_map) Error!void {
    const field = try mupdf.fieldOf(self.fz, src);
    if (field != src) {
        if (try mupdf.get(self.fz, field, "T")) |t| try self.call(.pdf_dict_put_drop, .{ dst, name("T"), try self.call(.pdf_graft_mapped_object, .{ map, t }) });
    }
    // A widget with a name of its own may still take its type and flags from above
    if (try mupdf.get(self.fz, src, "Parent") != null) {
        inline for (inherited_field_keys) |k| if (try mupdf.get(self.fz, dst, k) == null) {
            if (try self.call(.pdf_dict_get_inheritable, .{ src, name(k) })) |v| {
                try self.call(.pdf_dict_put_drop, .{ dst, name(k), try self.call(.pdf_graft_mapped_object, .{ map, v }) });
            }
        };
    }
    try self.call(.pdf_dict_del, .{ dst, name("V") });
}

/// Pasted widget `annot`, a field of its own, joins the form, empty. A radio button
/// joins the group of its name if there is one, else starts one; any other field keeps
/// its name if free, else takes the next ("Text4" after "Text3").
fn adoptField(self: Edit, annot: *Annot) Error!void {
    const obj = mc.pdf_annot_obj(self.fz, annot).?;
    const fields = try self.formFields();
    const old = std.mem.span(try self.call(.pdf_dict_get_text_string, .{ obj, name("T") }));
    var taken = try self.fieldNames(obj);
    defer freeFieldNames(self.allocator, &taken);
    var buf: [128:0]u8 = @splat(0);
    if (try self.call(.pdf_widget_type, .{annot}) == mc.PDF_WIDGET_TYPE_RADIOBUTTON) {
        const same = try self.call(.pdf_lookup_field, .{ fields, if (old.len > 0) old.ptr else "Radio" });
        const joins = same != null and try mupdf.get(self.fz, same, "Kids") != null and try self.call(.pdf_field_flags, .{same}) & mupdf.ff_radio != 0;
        const group = if (joins) mc.pdf_keep_obj(self.fz, same).? else try self.newRadioGroup(try freeFieldName(&taken, old, "Radio", &buf));
        defer mc.pdf_drop_obj(self.fz, group);
        // A new group takes the copied one's tooltip and flags
        if (!joins) {
            if (try mupdf.get(self.fz, obj, "TU")) |tu| try self.call(.pdf_dict_put, .{ group, name("TU"), tu });
            const kept = @as(i64, try self.call(.pdf_field_flags, .{obj})) & (mupdf.ff_read_only | mupdf.ff_required);
            try self.call(.pdf_dict_put_int, .{ group, name("Ff"), mupdf.ff_radio | mupdf.ff_no_toggle_to_off | kept });
        }
        // The group's now
        inline for (.{ "T", "FT", "Ff", "TU" }) |k| try self.call(.pdf_dict_del, .{ obj, name(k) });
        return self.joinRadioGroup(annot, group);
    }
    try self.call(.pdf_dict_put_text_string, .{ obj, name("T"), (try freeFieldName(&taken, old, "Field", &buf)).ptr });
    try self.call(.pdf_array_push, .{ fields, obj });
    if (try self.call(.pdf_widget_type, .{annot}) == mc.PDF_WIDGET_TYPE_CHECKBOX) try self.call(.pdf_dict_put, .{ obj, name("AS"), name("Off") });
    mc.pdf_annot_request_resynthesis(self.fz, annot);
}

const FieldNames = std.StringHashMapUnmanaged(void);

/// The full names of the form's fields and of the fields on the pages, as some files
/// leave fields out of the form; widget `skip`'s left out. Keys owned.
fn fieldNames(self: Edit, skip: ?*Obj) Error!FieldNames {
    var names: FieldNames = .empty;
    errdefer freeFieldNames(self.allocator, &names);
    const fields = try self.formFields();
    for (0..try mupdf.arrayLen(self.fz, fields)) |i| try self.addFieldNames(&names, try mupdf.arrayGet(self.fz, fields, i), skip, 0);
    for (0..@intCast(try self.call(.pdf_count_pages, .{self.pdf}))) |p| {
        const page = try self.call(.pdf_lookup_page_obj, .{ self.pdf, @as(c_int, @intCast(p)) });
        const annots = try mupdf.get(self.fz, page, "Annots");
        for (0..try mupdf.arrayLen(self.fz, annots)) |i| {
            const a = try mupdf.arrayGet(self.fz, annots, i);
            if (try mupdf.isName(self.fz, try mupdf.get(self.fz, a, "Subtype"), "Widget")) try self.addFieldNames(&names, a, skip, 0);
        }
    }
    return names;
}

/// `field`'s full name and those of the fields under it
fn addFieldNames(self: Edit, names: *FieldNames, field: ?*Obj, skip: ?*Obj, depth: usize) Error!void {
    if (field == null or depth > 32) return;
    if (skip) |s| if (mc.pdf_to_num(self.fz, field) == mc.pdf_to_num(self.fz, s)) return;
    const full = try self.call(.pdf_load_field_name, .{field});
    defer mc.fz_free(self.fz, full);
    const key = std.mem.span(full);
    if (key.len > 0 and !names.contains(key)) {
        const owned = try self.allocator.dupe(u8, key);
        errdefer self.allocator.free(owned);
        try names.put(self.allocator, owned, {});
    }
    const kids = try mupdf.get(self.fz, field, "Kids");
    for (0..try mupdf.arrayLen(self.fz, kids)) |i| try self.addFieldNames(names, try mupdf.arrayGet(self.fz, kids, i), skip, depth + 1);
}

fn freeFieldNames(allocator: Allocator, names: *FieldNames) void {
    var it = names.keyIterator();
    while (it.next()) |k| allocator.free(k.*);
    names.deinit(allocator);
}

/// `wanted` if no field has that name, else it with its number counted up, or a number
/// added ("Text3" gives "Text4", "Email" "Email2"); `fallback` if empty
fn freeFieldName(taken: *const FieldNames, wanted: []const u8, fallback: []const u8, buf: *[128:0]u8) Error![:0]const u8 {
    // Cut to fit, not inside a UTF-8 sequence
    var end = @min(wanted.len, 100);
    while (end < wanted.len and end > 0 and wanted[end] & 0xC0 == 0x80) end -= 1;
    const base = if (end > 0) wanted[0..end] else fallback;
    var digits = base.len;
    while (digits > 0 and std.ascii.isDigit(base[digits - 1])) digits -= 1;
    var n: u64 = if (digits < base.len) std.math.add(u64, std.fmt.parseInt(u64, base[digits..], 10) catch 0, 1) catch 1 else 2;
    var candidate = std.fmt.bufPrintSentinel(buf, "{s}", .{base}, 0) catch unreachable;
    while (taken.contains(candidate)) : (n += 1) {
        candidate = std.fmt.bufPrintSentinel(buf, "{s}{d}", .{ base[0..digits], n }, 0) catch unreachable;
    }
    return candidate;
}

/// An on state ("Choice1"…) none of `group`'s buttons has, in `buf`
fn newOnState(self: Edit, group: *Obj, buf: *[32:0]u8) Error![:0]const u8 {
    const kids = try mupdf.get(self.fz, group, "Kids");
    const count = try mupdf.arrayLen(self.fz, kids);
    var n = count;
    while (true) : (n += 1) {
        const value = std.fmt.bufPrintSentinel(buf, "Choice{d}", .{n}, 0) catch unreachable;
        for (0..count) |i| {
            const kid = try mupdf.arrayGet(self.fz, kids, i);
            const on = try self.call(.pdf_button_field_on_state, .{kid});
            if (std.mem.eql(u8, try mupdf.toName(self.fz, on), value)) break;
        } else return value;
    }
}

/// Button `annot`'s on state, named `value`, chosen or not. MuPDF takes the on state from
/// the appearance's names, so a placeholder names it until MuPDF redraws the button.
fn setOnState(self: Edit, annot: *Annot, value: [:0]const u8, chosen: bool) Error!void {
    const obj = mc.pdf_annot_obj(self.fz, annot);
    const on = (try self.call(.pdf_new_name, .{value.ptr})).?;
    defer mc.pdf_drop_obj(self.fz, on);
    const ap = (try self.call(.pdf_dict_put_dict, .{ obj, name("AP"), @as(c_int, 1) })).?;
    const normal = (try self.call(.pdf_dict_put_dict, .{ ap, name("N"), @as(c_int, 2) })).?;
    _ = try self.call(.pdf_dict_put_dict, .{ normal, on, @as(c_int, 0) });
    try self.call(.pdf_dict_put, .{ obj, name("AS"), if (chosen) on else name("Off") });
    mc.pdf_annot_request_resynthesis(self.fz, annot);
}

/// Sets field `obj_num`'s name, tooltip and flags, and a choice field's entries unless
/// `options` is null. Multiline applies to text fields only. A radio button's name,
/// tooltip and flags are its group's. Returns whether the field has other widgets, which
/// may be on other pages.
pub fn setFieldProps(self: Edit, page_index: usize, obj_num: i32, props: Document.FieldProps, options: ?[]const Document.ChoiceOption) Error!bool {
    const page = try self.loadPage(self.pdf, page_index);
    defer self.dropPage(page);
    const annot = try self.findAnnot(page, obj_num);
    if (try self.annotType(annot) != mc.PDF_ANNOT_WIDGET) return self.fail("Not a form field");
    const obj = mc.pdf_annot_obj(self.fz, annot);
    const field = try mupdf.fieldOf(self.fz, obj.?);
    if (props.name.len == 0) return self.fail("A field needs a name");
    try self.call(.pdf_dict_put_text_string, .{ field, name("T"), props.name.ptr });
    if (props.tooltip.len > 0) {
        try self.call(.pdf_dict_put_text_string, .{ field, name("TU"), props.tooltip.ptr });
    } else {
        try self.call(.pdf_dict_del, .{ field, name("TU") });
    }
    const widget_type = try self.call(.pdf_widget_type, .{annot});
    var ff: i64 = try self.call(.pdf_field_flags, .{obj});
    ff &= ~(mupdf.ff_read_only | mupdf.ff_required | mupdf.ff_multiline);
    if (props.read_only) ff |= mupdf.ff_read_only;
    if (props.required) ff |= mupdf.ff_required;
    if (props.multiline and widget_type == mc.PDF_WIDGET_TYPE_TEXT) ff |= mupdf.ff_multiline;
    try self.call(.pdf_dict_put_int, .{ field, name("Ff"), ff });
    if (widget_type == mc.PDF_WIDGET_TYPE_RADIOBUTTON and props.value.len > 0) try self.setRadioValue(annot, field, props.value);
    if (options) |opts| try self.setChoiceOptions(field, widget_type, opts);
    // Keys set by hand don't make MuPDF redraw: multiline lays text out anew, and a
    // cleared choice shows empty
    try mupdf.markFieldDirty(self.fz, field, 0);
    mc.pdf_annot_request_resynthesis(self.fz, annot);
    _ = try self.call(.pdf_update_open_pages, .{self.pdf});
    return self.redrawShared(field);
}

/// Radio button `annot` of group `field` stores `value` when chosen
fn setRadioValue(self: Edit, annot: *Annot, field: *Obj, value: [:0]const u8) Error!void {
    // Off is the state of a button not chosen (PDF 32000 12.7.4.2.3)
    if (std.mem.eql(u8, value, "Off")) return self.fail("A radio button's value can't be Off");
    const obj = mc.pdf_annot_obj(self.fz, annot);
    const old = try self.call(.pdf_button_field_on_state, .{obj});
    if (std.mem.eql(u8, try mupdf.toName(self.fz, old), value)) return;
    const as = try mupdf.get(self.fz, obj, "AS");
    const chosen = as != null and !try mupdf.isName(self.fz, as, "Off");
    try self.setOnState(annot, value, chosen);
    if (chosen) try self.call(.pdf_dict_put, .{ field, name("V"), try mupdf.get(self.fz, obj, "AS") });
}

/// Fill the form with `entries`, by field name
pub fn fillForm(self: Edit, entries: []const FormData.Entry) mupdf.Error!FormData.Filled {
    return FormData.fill(self.fz, self.pdf, entries);
}

/// Choice field `field`'s /Opt: plain text where an entry stores what it shows, else
/// [value label]. A value no longer offered is cleared. By hand, as MuPDF only reads
/// entries (pdf_choice_widget_options); see above.
fn setChoiceOptions(self: Edit, field: *Obj, widget_type: c_uint, options: []const Document.ChoiceOption) Error!void {
    if (widget_type != mc.PDF_WIDGET_TYPE_COMBOBOX and widget_type != mc.PDF_WIDGET_TYPE_LISTBOX) return self.fail("Not a choice field");
    const opt = (try self.call(.pdf_dict_put_array, .{ field, name("Opt"), @as(c_int, @intCast(options.len)) })).?;
    for (options) |o| {
        if (std.mem.eql(u8, o.value, o.label)) {
            try self.call(.pdf_array_push_text_string, .{ opt, o.label.ptr });
            continue;
        }
        const pair = (try self.call(.pdf_new_array, .{ self.pdf, @as(c_int, 2) })).?;
        defer mc.pdf_drop_obj(self.fz, pair);
        try self.call(.pdf_array_push_text_string, .{ pair, o.value.ptr });
        try self.call(.pdf_array_push_text_string, .{ pair, o.label.ptr });
        try self.call(.pdf_array_push, .{ opt, pair });
    }
    const value = std.mem.span(try self.call(.pdf_dict_get_text_string, .{ field, name("V") }));
    for (options) |o| {
        if (std.mem.eql(u8, o.value, value)) break;
    } else try self.call(.pdf_dict_del, .{ field, name("V") });
}

/// A Redact mark's color fills its area once applied; others' is their stroke or text
fn setColor(self: Edit, annot: *Annot, rgb: *const [3]f32) Error!void {
    if (try self.annotType(annot) == mc.PDF_ANNOT_REDACT) {
        const ic = (try self.call(.pdf_new_array, .{ self.pdf, @as(c_int, 3) })).?;
        try self.call(.pdf_dict_put_drop, .{ mc.pdf_annot_obj(self.fz, annot), name("IC"), ic });
        for (rgb) |x| try self.call(.pdf_array_push_real, .{ ic, x });
        return self.overlayStyle(annot);
    }
    try self.call(.pdf_set_annot_color, .{ annot, @as(c_int, 3), rgb });
}

/// A Redact mark's /OverlayText, with how to draw it; none, and no style, when empty
fn setOverlayText(self: Edit, annot: *Annot, text: [*:0]const u8) Error!void {
    const obj = mc.pdf_annot_obj(self.fz, annot);
    if (text[0] == 0) {
        for ([_][*:0]const u8{ "OverlayText", "DA", "Q" }) |key| try self.call(.pdf_dict_dels, .{ obj, key });
        return;
    }
    // Not among MuPDF's names
    const s = try self.call(.pdf_new_text_string, .{text});
    defer mc.pdf_drop_obj(self.fz, s);
    try self.call(.pdf_dict_puts, .{ obj, "OverlayText", s });
    try self.overlayStyle(annot);
}

/// A Redact mark's /Repeat, kept while its text is empty to be there once it has some
fn setOverlayRepeat(self: Edit, annot: *Annot, repeat: bool) Error!void {
    const obj = mc.pdf_annot_obj(self.fz, annot);
    // Not among MuPDF's names
    if (repeat) try self.call(.pdf_dict_puts, .{ obj, "Repeat", @as(*mc.pdf_obj, @ptrFromInt(mc.PDF_ENUM_TRUE)) }) else try self.call(.pdf_dict_dels, .{ obj, "Repeat" });
}

/// White on dark fills, else black
fn overlayInk(fill: [3]f32) f32 {
    return if (0.299 * fill[0] + 0.587 * fill[1] + 0.114 * fill[2] < 0.5) 1 else 0;
}

/// How other tools should draw a Redact mark's /OverlayText, as `drawOverlayTexts` does:
/// Helvetica sized to fit (0), centered, in the ink for its fill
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

/// MuPDF fills applied redactions black, but draws a mark's overlay (/RO) in its place:
/// one filling its area with its color, if it has one
fn fillOverlay(self: Edit, annot: *Annot) Error!void {
    if (try self.annotType(annot) != mc.PDF_ANNOT_REDACT) return;
    const fz = self.fz;
    const rgb = try mupdf.redactFill(fz, annot) orelse return;
    const obj = mc.pdf_annot_obj(fz, annot);
    var ops: std.Io.Writer.Allocating = .init(self.allocator);
    defer ops.deinit();
    const w = &ops.writer;
    w.print("{d} {d} {d} rg\n", .{ rgb[0], rgb[1], rgb[2] }) catch return error.OutOfMemory;
    // As MuPDF fills them, in the page's own space
    const qp = try mupdf.get(fz, obj, "QuadPoints");
    const len = try mupdf.arrayLen(fz, qp);
    if (len >= 8) {
        var i: usize = 0;
        while (i + 8 <= len) : (i += 8) {
            var v: [8]f32 = undefined;
            for (&v, 0..) |*x, k| x.* = try self.call(.pdf_to_real, .{try mupdf.arrayGet(fz, qp, i + k)});
            // Upper left, upper right, lower left, lower right
            w.print("{d} {d} m {d} {d} l {d} {d} l {d} {d} l f\n", .{ v[4], v[5], v[6], v[7], v[2], v[3], v[0], v[1] }) catch return error.OutOfMemory;
        }
    } else {
        const r = try self.call(.pdf_dict_get_rect, .{ obj, name("Rect") });
        w.print("{d} {d} {d} {d} re f\n", .{ r.x0, r.y0, r.x1 - r.x0, r.y1 - r.y0 }) catch return error.OutOfMemory;
    }
    const buf = try self.call(.fz_new_buffer_from_copied_data, .{ ops.written().ptr, ops.written().len });
    defer mc.fz_drop_buffer(fz, buf);
    // A form XObject, as the spec has /RO; MuPDF runs its content in the page's space
    const form = try self.call(.pdf_new_dict, .{ self.pdf, @as(c_int, 3) }) orelse return self.fail("No object");
    defer mc.pdf_drop_obj(fz, form);
    try self.call(.pdf_dict_put, .{ form, name("Type"), name("XObject") });
    try self.call(.pdf_dict_put, .{ form, name("Subtype"), name("Form") });
    try self.call(.pdf_dict_put_rect, .{ form, name("BBox"), try self.call(.pdf_dict_get_rect, .{ obj, name("Rect") }) });
    const stream = try self.call(.pdf_add_stream, .{ self.pdf, buf, form, @as(c_int, 0) }) orelse return self.fail("No stream");
    defer mc.pdf_drop_obj(fz, stream);
    try self.call(.pdf_dict_put, .{ obj, name("RO"), stream });
}

/// A Redact mark's /OverlayText, kept to draw once the mark is applied and gone
const OverlayText = struct {
    /// On the page as shown, y down, as MuPDF gives annotations' quads
    box: Rect,
    text: [:0]u8,
    /// From the mark's /DA, as Trapezist writes it when there is none
    font: mupdf.Base14 = .helvetica,
    /// 0 to fit the box
    size: f32 = 0,
    ink: [3]f32,
    /// /Q
    alignment: enum { left, center, right } = .center,
    /// /Repeat: as many copies as fit, in rows filling the box
    repeat: bool = false,
};

/// Repeated overlay text with no size of its own is this size, or smaller to fit
const REPEAT_SIZE = 12;

fn freeOverlayTexts(alloc: std.mem.Allocator, texts: *std.ArrayList(OverlayText)) void {
    for (texts.items) |t| alloc.free(t.text);
    texts.deinit(alloc);
}

/// One for each of the mark's areas, as MuPDF fills each
fn overlayTexts(self: Edit, annot: *Annot, texts: *std.ArrayList(OverlayText)) Error!void {
    if (try self.annotType(annot) != mc.PDF_ANNOT_REDACT) return;
    const obj = mc.pdf_annot_obj(self.fz, annot);
    const text = std.mem.span(try self.call(.pdf_to_text_string, .{try self.call(.pdf_dict_gets, .{ obj, "OverlayText" })}));
    if (text.len == 0) return;
    const fill = try mupdf.redactFill(self.fz, annot) orelse @as([3]f32, @splat(0));
    var style: OverlayText = .{ .box = undefined, .text = undefined, .ink = @splat(overlayInk(fill)) };
    // As another tool asks: the spec's alignment is left unless /Q says otherwise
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

/// Each text in its box, upright, never larger than fits so as to stay inside it; repeated
/// ones in as many whole copies as fit, in rows centered in it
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
        // Copies across, and rows down, a line apart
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
        // Capitals stand about 0.72 em tall in the standard fonts
        const block = size * 0.72 + line * @as(f32, @floatFromInt(rows - 1));
        const top = b.y0 - pv.view.y0 + (bh - block) / 2 + size * 0.72;
        for (0..rows) |r| {
            const y = top + line * @as(f32, @floatFromInt(r));
            try self.call(.fz_fill_text, .{ pw.dev, tx, mc.fz_translate(x, y), mc.fz_device_rgb(fz), &t.ink, @as(f32, 1), mc.fz_default_color_params });
        }
    }
    try pw.finish(self);
}

/// Removes text touching the mark, covered image pixels and covered vector graphics
fn redactOptions() mc.pdf_redact_options {
    var opts = std.mem.zeroes(mc.pdf_redact_options);
    opts.black_boxes = 1;
    opts.image_method = mc.PDF_REDACT_IMAGE_PIXELS;
    opts.line_art = mc.PDF_REDACT_LINE_ART_REMOVE_IF_COVERED;
    opts.text = mc.PDF_REDACT_TEXT_REMOVE;
    return opts;
}

/// Remove only text overlapping `area`, leaving images and graphics
pub fn eraseText(self: Edit, page_index: usize, area: Rect) Error!void {
    try self.eraseIn(page_index, area, mc.PDF_REDACT_TEXT_REMOVE, mc.PDF_REDACT_LINE_ART_NONE);
}

/// Erase lines and shapes all within `area`, keeping text
fn eraseLineArt(self: Edit, page_index: usize, area: Rect) Error!void {
    try self.eraseIn(page_index, area, mc.PDF_REDACT_TEXT_NONE, mc.PDF_REDACT_LINE_ART_REMOVE_IF_COVERED);
}

fn eraseIn(self: Edit, page_index: usize, area: Rect, text: c_int, line_art: c_int) Error!void {
    const page = try self.loadPage(self.pdf, page_index);
    defer self.dropPage(page);
    var opts = std.mem.zeroes(mc.pdf_redact_options);
    opts.image_method = mc.PDF_REDACT_IMAGE_NONE;
    opts.line_art = line_art;
    opts.text = text;
    const mark: *Annot = (try self.call(.pdf_create_annot, .{ page, mc.PDF_ANNOT_REDACT })).?;
    defer mc.pdf_drop_annot(self.fz, mark);
    try self.call(.pdf_set_annot_rect, .{ mark, area });
    try self.call(.pdf_apply_redaction, .{ mark, &opts });
}

/// Apply a Redact annotation, filling it with its color, else black
pub fn redact(self: Edit, page_index: usize, obj_num: i32) Error!void {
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

/// Returns the number of pages changed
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

/// Recolour a text markup, or replace it with one of type `t` over the same quads.
/// Returns the resulting markup.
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

/// The first of `obj_nums` must exist; the rest are skipped if missing
pub fn deleteAnnots(self: Edit, page_index: usize, obj_nums: []const i32) Error!void {
    const page = try self.loadPage(self.pdf, page_index);
    defer self.dropPage(page);
    try self.deleteAnnot(page, try self.findAnnot(page, obj_nums[0]));
    for (obj_nums[1..]) |obj| {
        if (mupdf.findAnnot(self.fz, page, obj)) |annot| try self.deleteAnnot(page, annot);
    }
    try self.call(.pdf_update_page, .{page});
}

/// Delete `annot`, and the radio group it was the last button of
fn deleteAnnot(self: Edit, page: *Page, annot: *Annot) Error!void {
    const parent = if (try mupdf.get(self.fz, mc.pdf_annot_obj(self.fz, annot), "Parent")) |p| mc.pdf_keep_obj(self.fz, p) else null;
    defer if (parent) |p| mc.pdf_drop_obj(self.fz, p);
    try self.call(.pdf_delete_annot, .{ page, annot });
    const group = parent orelse return;
    // A group is found in the form by its object number, which a direct one lacks
    if (mc.pdf_to_num(self.fz, group) == 0) return;
    if (try mupdf.arrayLen(self.fz, try mupdf.get(self.fz, group, "Kids")) > 0) return;
    // MuPDF takes the button out of the form, but not a group left empty. By hand; see
    // "Form fields".
    const fields = try self.formFields();
    for (0..try mupdf.arrayLen(self.fz, fields)) |i| {
        const f = try mupdf.arrayGet(self.fz, fields, i);
        if (mc.pdf_to_num(self.fz, f) == mc.pdf_to_num(self.fz, group)) return self.call(.pdf_array_delete, .{ fields, @as(c_int, @intCast(i)) });
    }
}

/// See `transform`
pub fn transformAnnot(self: Edit, page_index: usize, obj_num: i32, m: Matrix, border_scale: f32) Error!void {
    const page = try self.loadPage(self.pdf, page_index);
    defer self.dropPage(page);
    try self.transform(try self.findAnnot(page, obj_num), m, border_scale);
}

/// Transform `annot` by `m` in page space. Ink widths are scaled by `border_scale`;
/// others get the bounds of their transformed rect, plus transformed vertices or quads.
fn transform(self: Edit, annot: *Annot, m: Matrix, border_scale: f32) Error!void {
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
        // A rotated Square can't stay upright, so turn it into a Polygon in place,
        // keeping its replies and other entries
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

// ---- Turned pictures ----
// MuPDF draws Stamp images upright. A turned one keeps its angle in /Rotate (degrees
// counter-clockwise, as Acrobat does) and its own appearance with a rotating /Matrix.

const Stamp = struct { image: *Obj, deg: f32 };

/// Null if not an image Stamp
fn stampAngle(self: Edit, annot: *Annot) mupdf.Error!?Stamp {
    if (try self.annotType(annot) != mc.PDF_ANNOT_STAMP) return null;
    const image: *Obj = try self.call(.pdf_annot_stamp_image_obj, .{annot}) orelse return null;
    return .{ .image = image, .deg = try self.call(.pdf_dict_get_real, .{ mc.pdf_annot_obj(self.fz, annot), name("Rotate") }) };
}

/// Unrotated size of an image of aspect `aspect` whose box, turned by `deg`, is `box_w` wide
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

/// Bounds of `size` turned by `deg` about `centre`
fn turnedBox(size: Point, deg: f32, centre: Point) Rect {
    const box = mc.fz_transform_rect(makeRect(0, 0, size.x, size.y), mc.fz_rotate(deg));
    const w = box.x1 - box.x0;
    const h = box.y1 - box.y0;
    return makeRect(centre.x - w / 2, centre.y - h / 2, centre.x + w / 2, centre.y + h / 2);
}

/// Set a turned image's appearance and Rect, keeping centre and width. Call after
/// pdf_update_annot, which draws it upright.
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

/// Rotate by the rotation in page-space `m`, about the centre; the box grows to fit
fn turnStamp(self: Edit, annot: *Annot, stamp: Stamp, m: Matrix) Error!void {
    const r = try self.call(.pdf_annot_rect, .{annot});
    const size = unturnedSize(r.x1 - r.x0, stamp.deg, try self.imageAspect(stamp.image));
    // Page space is y-down, so the angle is reversed in PDF space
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
    // Marks it dirty so it gets redrawn
    try self.call(.pdf_set_annot_rect, .{ annot, turnedBox(size, next, centre) });
}

// ---- Moving annotations between pages, and copying them through the clipboard ----

/// Entries not copied: links to page, popup, parent and name, and the type set at creation
fn copySkips(self: Edit, key: *Obj) mupdf.Error!bool {
    inline for (.{ "P", "Popup", "IRT", "NM", "Parent", "Type", "Subtype" }) |n| {
        if (try self.call(.pdf_name_eq, .{ key, name(n) }) != 0) return true;
    }
    return false;
}

/// Copy `src` onto `page`. Pass `map` when `src` is from another document, to graft what it
/// refers to; otherwise referenced objects such as its appearance are shared
fn copyAnnot(self: Edit, src: ?*Obj, page: *Page, map: ?*mc.pdf_graft_map) mupdf.Error!*Annot {
    const subtype = try self.call(.pdf_dict_get_name, .{ src, name("Subtype") });
    const annot: *Annot = (try self.call(.pdf_create_annot_raw, .{ page, mc.pdf_annot_type_from_string(self.fz, subtype) })).?;
    errdefer mc.pdf_drop_annot(self.fz, annot);
    const dst = mc.pdf_annot_obj(self.fz, annot);
    for (0..@intCast(try self.call(.pdf_dict_len, .{src}))) |i| {
        const key = (try self.call(.pdf_dict_get_key, .{ src, @as(c_int, @intCast(i)) })).?;
        if (try self.copySkips(key)) continue;
        const val = try self.call(.pdf_dict_get_val, .{ src, @as(c_int, @intCast(i)) });
        const copy = if (map) |g| try self.call(.pdf_graft_mapped_object, .{ g, val }) else try self.call(.pdf_deep_copy_obj, .{val});
        try self.call(.pdf_dict_put_drop, .{ dst, key, copy });
    }
    return annot;
}

/// Returns the moved annotation's object number
pub fn moveAnnot(self: Edit, src_page: usize, obj_num: i32, dst_page: usize, m: Matrix) Error!i32 {
    if (try self.isWidget(src_page, obj_num)) return self.moveWidget(src_page, obj_num, dst_page, m);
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

/// Move form widget `obj_num` itself, not a copy as other annotations, so it stays in
/// its field and the form. By hand, as MuPDF has no call to move an annotation.
fn moveWidget(self: Edit, src_page: usize, obj_num: i32, dst_page: usize, m: Matrix) Error!i32 {
    const from = try self.call(.pdf_lookup_page_obj, .{ self.pdf, @as(c_int, @intCast(src_page)) });
    const to = try self.call(.pdf_lookup_page_obj, .{ self.pdf, @as(c_int, @intCast(dst_page)) });
    const src_annots = try mupdf.get(self.fz, from, "Annots");
    const widget = for (0..try mupdf.arrayLen(self.fz, src_annots)) |i| {
        const a = try mupdf.arrayGet(self.fz, src_annots, i);
        if (mc.pdf_to_num(self.fz, a) != obj_num) continue;
        const kept = mc.pdf_keep_obj(self.fz, a).?;
        errdefer mc.pdf_drop_obj(self.fz, kept);
        try self.call(.pdf_array_delete, .{ src_annots, @as(c_int, @intCast(i)) });
        break kept;
    } else return self.fail("No such annotation");
    defer mc.pdf_drop_obj(self.fz, widget);
    const dst_annots = try mupdf.get(self.fz, to, "Annots") orelse (try self.call(.pdf_dict_put_array, .{ to, name("Annots"), @as(c_int, 1) })).?;
    try self.call(.pdf_array_push, .{ dst_annots, widget });
    try self.call(.pdf_dict_put, .{ widget, name("P"), to });
    try self.call(.pdf_sync_open_pages, .{self.pdf});
    const page = try self.loadPage(self.pdf, dst_page);
    defer self.dropPage(page);
    try self.transform(try self.findAnnot(page, obj_num), m, 1);
    try self.call(.pdf_update_page, .{page});
    return obj_num;
}

/// One-page PDF holding a copy of the annotation, for the clipboard; caller owns it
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
    if (try self.annotType(annot) == mc.PDF_ANNOT_WIDGET) try self.standaloneField(src, mc.pdf_annot_obj(self.fz, copy).?, map);

    const buf: *mc.fz_buffer = (try self.call(.fz_new_buffer, .{@as(usize, 4096)})).?;
    defer mc.fz_drop_buffer(self.fz, buf);
    const out = try self.call(.fz_new_output_with_buffer, .{buf});
    defer mc.fz_drop_output(self.fz, out);
    var opts = mc.pdf_default_write_options;
    opts.do_compress = 1;
    try self.call(.pdf_write_document, .{ clip, out, &opts });
    try self.call(.fz_close_output, .{out});
    var data: [*c]u8 = undefined;
    const len = mc.fz_buffer_storage(self.fz, buf, &data);
    return allocator.dupe(u8, data[0..len]);
}

/// Paste `clipAnnot` data with its top-left at `at` (or its old place), kept on the page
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
    // MuPDF lists form fields apart from other annotations
    const src = mc.pdf_first_annot(self.fz, clip_page) orelse mc.pdf_first_widget(self.fz, clip_page) orelse return self.fail("No annotation to paste");
    const map = try self.call(.pdf_new_graft_map, .{self.pdf});
    defer mc.pdf_drop_graft_map(self.fz, map);
    const copy = try self.copyAnnot(mc.pdf_annot_obj(self.fz, src), page, map);
    defer mc.pdf_drop_annot(self.fz, copy);
    if (try self.annotType(copy) == mc.PDF_ANNOT_WIDGET) try self.adoptField(copy);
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

// ---- Pages ----

/// `order` indexes current pages; pages left out are deleted
pub fn rearrangePages(self: Edit, order: []const c_int) Error!void {
    try self.call(.pdf_rearrange_pages, .{ self.pdf, @as(c_int, @intCast(order.len)), order.ptr, mc.PDF_CLEAN_STRUCTURE_KEEP });
}

/// `degrees` is a clockwise multiple of 90
pub fn rotatePages(self: Edit, pages: []const c_int, degrees: i32) Error!void {
    for (pages) |p| {
        const page = try self.call(.pdf_lookup_page_obj, .{ self.pdf, p });
        // Set on the page, since an inherited value may be shared
        const rotate = try self.call(.pdf_to_int, .{try self.call(.pdf_dict_get_inheritable, .{ page, name("Rotate") })});
        try self.call(.pdf_dict_put_int, .{ page, name("Rotate"), @as(i64, @mod(rotate + degrees, 360)) });
    }
}

fn fzRect(r: geometry.RectPt) Rect {
    return .{ .x0 = r.x0, .y0 = r.y0, .x1 = r.x1, .y1 = r.y1 };
}

/// Crop to `boxes` from `contentIn` (null for blank pages, left alone), or with
/// `crop.full` to the page less the margin; zero margin removes the crop
pub fn cropPages(self: Edit, pages: []const c_int, boxes: []const ?geometry.RectPt, crop: Document.Crop) Error!void {
    var all = mc.fz_empty_rect;
    if (!crop.full) for (boxes) |box| {
        if (box) |b| all = mc.fz_union_rect(all, mc.fz_expand_rect(fzRect(b), crop.margin));
    };
    for (pages, 0..) |p, i| {
        const page = try self.call(.pdf_lookup_page_obj, .{ self.pdf, p });
        const media = try self.call(.pdf_dict_get_inheritable_rect, .{ page, name("MediaBox") });
        // Set on the page, since an inherited value may be shared
        if (crop.full) {
            // A margin wider than the page keeps it whole; with no margin, uncropped
            // pages are skipped
            const inset = mc.fz_expand_rect(media, -crop.margin);
            if (crop.margin == 0 and !try self.isCropped(@intCast(p))) continue;
            try self.call(.pdf_dict_put_rect, .{ page, name("CropBox"), if (isEmpty(inset)) media else inset });
        } else if (boxes[i]) |b| {
            const cropped = mc.fz_intersect_rect(if (crop.same_size) all else mc.fz_expand_rect(fzRect(b), crop.margin), media);
            if (!isEmpty(cropped)) try self.call(.pdf_dict_put_rect, .{ page, name("CropBox"), cropped });
        }
    }
}

/// Whether a CropBox hides part of the MediaBox
pub fn isCropped(self: Edit, index: usize) mupdf.Error!bool {
    const page = try self.call(.pdf_lookup_page_obj, .{ self.pdf, @as(c_int, @intCast(index)) });
    const media = try self.call(.pdf_dict_get_inheritable_rect, .{ page, name("MediaBox") });
    const cropbox = try self.call(.pdf_dict_get_inheritable_rect, .{ page, name("CropBox") });
    if (isEmpty(cropbox)) return false;
    // Tolerance of a hundredth of a point
    const shown = mc.fz_intersect_rect(cropbox, media);
    const tolerance = 0.01;
    return shown.x0 - media.x0 > tolerance or shown.y0 - media.y0 > tolerance or
        media.x1 - shown.x1 > tolerance or media.y1 - shown.y1 > tolerance;
}

/// The whole MediaBox, ignoring crops, in page space, and the PDF-to-page `ctm`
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

/// Bounds of non-white content, in PDF space, from a small gray render; null if blank
pub fn contentIn(fz: *mc.fz_context, dl: *mc.fz_display_list, page: PageArea) mupdf.Error!?Rect {
    const area = page.area;
    const scale = 0.5; // 36 dpi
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

/// Size in points
pub fn insertBlankPage(self: Edit, at: usize, width: f32, height: f32) Error!void {
    const page = try self.call(.pdf_add_page, .{ self.pdf, makeRect(0, 0, width, height), @as(c_int, 0), null, null });
    defer mc.pdf_drop_obj(self.fz, page);
    try self.call(.pdf_insert_page, .{ self.pdf, @as(c_int, @intCast(at)), page });
}

/// Insert every page of the PDFs at `paths`, in that order, before page `at`
pub fn insertFiles(self: Edit, at: usize, paths: []const [*:0]const u8) Error!void {
    var to = at;
    for (paths) |path| {
        const src: *mc.pdf_document = (try self.call(.pdf_open_document, .{path})).?;
        defer mc.pdf_drop_document(self.fz, src);
        try self.insertPdf(&to, src);
    }
}

/// As `insertFiles`, from a PDF file's bytes
pub fn insertData(self: Edit, at: usize, data: []const u8) Error!void {
    const stream = try self.call(.fz_open_memory, .{ data.ptr, data.len });
    defer mc.fz_drop_stream(self.fz, stream);
    const src: *mc.pdf_document = (try self.call(.pdf_open_document_with_stream, .{stream})).?;
    defer mc.pdf_drop_document(self.fz, src);
    var to = at;
    try self.insertPdf(&to, src);
}

/// Every page of `src` before page `to`, which moves past them
fn insertPdf(self: Edit, to: *usize, src: *mc.pdf_document) Error!void {
    if (try self.call(.pdf_needs_password, .{src}) != 0) return self.fail("The document is password-protected");
    const map = try self.call(.pdf_new_graft_map, .{self.pdf});
    defer mc.pdf_drop_graft_map(self.fz, map);
    for (0..@intCast(try self.call(.pdf_count_pages, .{src}))) |i| {
        try self.call(.pdf_graft_mapped_page, .{ map, @as(c_int, @intCast(to.*)), src, @as(c_int, @intCast(i)) });
        to.* += 1;
    }
}

// ---- Outline ----

/// A link over each of `rects` on page `index` to `uri`
pub fn addLinks(self: Edit, index: usize, rects: []const Document.SelectionRect, uri: [:0]const u8) Error!void {
    const page = try self.loadPage(self.pdf, index);
    defer mc.pdf_drop_page(self.fz, page);
    for (rects) |r| {
        const link = try self.call(.pdf_create_link, .{ page, Rect{ .x0 = r.x0, .y0 = r.y0, .x1 = r.x1, .y1 = r.y1 }, uri.ptr });
        mc.fz_drop_link(self.fz, link);
    }
}

/// An embedded file's file specification, owned. Built here, as
/// `pdf_add_embedded_file` leaves its journal operation open.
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

/// Attach `f` to the document, renamed "name (2).ext" and so on if the name is taken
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

/// Remove the document's `index`th attachment, in `Read.attachments` order
pub fn removeAttachment(self: Edit, index: usize) Error!void {
    var entries = try self.attachmentEntries();
    defer entries.deinit(self);
    if (index >= entries.list.items.len) return self.fail("No such attachment");
    self.allocator.free(entries.list.orderedRemove(index).key);
    try self.writeAttachmentEntries(&entries);
}

const Entries = struct {
    /// Keys owned; values borrowed
    list: std.ArrayList(struct { key: []u8, fs: *mupdf.Obj }) = .empty,
    /// Null when there were none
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

/// The EmbeddedFiles name tree, flattened, in its order
fn attachmentEntries(self: Edit) Error!Entries {
    const tree = try self.call(.pdf_load_name_tree, .{ self.pdf, name("EmbeddedFiles") });
    var e: Entries = .{ .tree = tree };
    errdefer e.deinit(self);
    const n: usize = @intCast(try self.call(.pdf_dict_len, .{tree}));
    for (0..n) |i| {
        const k = try self.call(.pdf_dict_get_key, .{ tree, @as(c_int, @intCast(i)) });
        const v = try self.call(.pdf_dict_get_val, .{ tree, @as(c_int, @intCast(i)) }) orelse continue;
        const key = try self.allocator.dupe(u8, std.mem.span(mc.pdf_to_name(self.fz, k)));
        errdefer self.allocator.free(key);
        try e.list.append(self.allocator, .{ .key = key, .fs = v });
    }
    return e;
}

/// Rewrite the tree flat and sorted, as a name tree must be; dropped when empty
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

// ---- Text marks: watermarks and Bates numbers ----

/// Where a mark sits on the page as shown, turned or cropped as it is
pub const Placement = enum(u8) { diagonal, center, top_left, top_center, top_right, bottom_left, bottom_center, bottom_right, custom };

pub const TextMark = struct {
    size: f32 = 72,
    rgb: [3]f32 = .{ 0.5, 0.5, 0.5 },
    opacity: f32 = 0.3,
    place: Placement = .diagonal,
    /// From the page's edges, but for `diagonal`, `center` and `custom`
    margin: f32 = 36,
    /// `custom` only: where the text's middle goes, as a fraction of the page's width and
    /// height from its top left, so pages of other sizes get it in the same spot
    at: [2]f32 = .{ 0.5, 0.5 },
};

/// Where a mark goes on a page shown `w` by `h` points, y down: the text's baseline starts
/// at (`dx`, `dy`), turned by `angle` degrees about the origin, then moved to (`x`, `y`)
pub const MarkPlace = struct { x: f32, y: f32, angle: f32, dx: f32 = 0, dy: f32 = 0, width: f32 };

/// For text `width` points wide
pub fn placeMark(w: f32, h: f32, width: f32, mark: TextMark) MarkPlace {
    // Helvetica's capitals stand about 0.72 em tall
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

/// Draw `texts[i]` into the content of page `pages[i]`, over what is there, in Helvetica
pub fn markPages(self: Edit, pages: []const usize, texts: []const [:0]const u8, mark: TextMark) Error!void {
    const font = try self.call(.fz_new_base14_font, .{"Helvetica"}) orelse return self.fail("No font");
    defer mc.fz_drop_font(self.fz, font);
    for (pages, texts) |p, t| try self.markPage(p, t, font, mark);
}

// ---- Recognized text ----

/// Text read on a page, to lay over it
pub const TextLayer = struct {
    page_index: usize,
    lines: []const ocr.Line,
    /// Read only inside this, in points on the page as shown: the page's text read before
    /// stays outside it
    area: ?geometry.RectPt = null,
};

/// Lay each layer's text over its page, invisible but there to search, select and copy
pub fn addTextLayers(self: Edit, layers: []const TextLayer) Error!void {
    const font = try self.glyphlessFont();
    defer mc.pdf_drop_obj(self.fz, font);
    for (layers) |l| {
        if (l.area) |area| {
            var arena: std.heap.ArenaAllocator = .init(self.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            const kept = try linesOutside(a, try self.readTextLayer(a, l.page_index), fzRect(area));
            const lines = try a.alloc(ocr.Line, kept.len + l.lines.len);
            @memcpy(lines[0..kept.len], kept);
            @memcpy(lines[kept.len..], l.lines);
            std.mem.sortUnstable(ocr.Line, lines, {}, readingOrder);
            try self.addTextLayer(l.page_index, lines, font);
        } else try self.addTextLayer(l.page_index, l.lines, font);
    }
}

/// Top to bottom, then left to right
fn readingOrder(_: void, a: ocr.Line, b: ocr.Line) bool {
    if (a.box.y1 != b.box.y1) return a.box.y1 < b.box.y1;
    return a.box.x0 < b.box.x0;
}

/// The page's text read before, but inside `area`, which is taken off; whether there was any
pub fn removeTextLayerIn(self: Edit, index: usize, area_pt: geometry.RectPt) Error!bool {
    const area = fzRect(area_pt);
    var arena: std.heap.ArenaAllocator = .init(self.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const lines = try self.readTextLayer(a, index);
    const kept = try linesOutside(a, lines, area);
    if (wordCount(kept) == wordCount(lines)) return false;
    if (kept.len == 0) return self.removeTextLayer(index);
    const font = try self.glyphlessFont();
    defer mc.pdf_drop_obj(self.fz, font);
    try self.addTextLayer(index, kept, font);
    return true;
}

/// Whether text read before shows inside `area` on page `index`
pub fn hasTextLayerIn(self: Edit, index: usize, area_pt: geometry.RectPt) Error!bool {
    const area = fzRect(area_pt);
    var arena: std.heap.ArenaAllocator = .init(self.allocator);
    defer arena.deinit();
    for (try self.readTextLayer(arena.allocator(), index)) |line| {
        for (line.words) |word| if (inside(word.box, area)) return true;
    }
    return false;
}

/// The words of the page's text read before that `band` touches, a line's band as
/// `TextLine.band` gives it, typed anew as `text` (UTF-8) over the same stretch, unseen as
/// they were; empty takes them off
pub fn retypeTextLayer(self: Edit, index: usize, band_pt: geometry.RectPt, text: []const u8, origin: Point, size: f32) Error!void {
    const band = fzRect(band_pt);
    var arena: std.heap.ArenaAllocator = .init(self.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const lines = try self.readTextLayer(a, index);
    // Where the old words were, else from the origin as wide as the font's glyphs
    var was: ?Rect = null;
    for (lines) |line| for (line.words) |word| if (overlaps(word.box, band)) {
        was = if (was) |r| mc.fz_union_rect(r, word.box) else word.box;
    };
    const kept = try linesWithout(a, lines, band, overlaps);

    var chars: std.ArrayList(u21) = .empty;
    var it = (std.unicode.Utf8View.init(text) catch return self.fail("Not UTF-8")).iterator();
    while (it.nextCodepoint()) |char| try chars.append(a, if (FontMap.isSpace(char) or char == '\n') ' ' else char);
    const trimmed = std.mem.trim(u21, chars.items, &.{' '});
    var all: std.ArrayList(ocr.Line) = .empty;
    try all.appendSlice(a, kept);
    if (trimmed.len > 0) {
        const n: f32 = @floatFromInt(trimmed.len);
        const box = was orelse Rect{ .x0 = origin.x, .y0 = origin.y - size, .x1 = origin.x + n * 0.5 * size, .y1 = origin.y };
        const pitch = (box.x1 - box.x0) / n;
        var words: std.ArrayList(ocr.Word) = .empty;
        var start: usize = 0;
        while (start < trimmed.len) {
            const end = std.mem.findScalarPos(u21, trimmed, start, ' ') orelse trimmed.len;
            if (end > start) try words.append(a, .{
                .box = .{ .x0 = box.x0 + pitch * @as(f32, @floatFromInt(start)), .y0 = box.y0, .x1 = box.x0 + pitch * @as(f32, @floatFromInt(end)), .y1 = box.y1 },
                .text = trimmed[start..end],
            });
            start = end + 1;
        }
        try all.append(a, lineOf(words.items));
    }
    if (all.items.len == 0) {
        _ = try self.removeTextLayer(index);
        return;
    }
    std.mem.sortUnstable(ocr.Line, all.items, {}, readingOrder);
    const font = try self.glyphlessFont();
    defer mc.pdf_drop_obj(self.fz, font);
    try self.addTextLayer(index, all.items, font);
}

fn overlaps(box: Rect, area: Rect) bool {
    return box.x0 < area.x1 and box.x1 > area.x0 and box.y0 < area.y1 and box.y1 > area.y0;
}

fn wordCount(lines: []const ocr.Line) usize {
    var n: usize = 0;
    for (lines) |l| n += l.words.len;
    return n;
}

/// A word is in an area when its middle is
fn inside(box: Rect, area: Rect) bool {
    const x = (box.x0 + box.x1) / 2;
    const y = (box.y0 + box.y1) / 2;
    return x >= area.x0 and x <= area.x1 and y >= area.y0 and y <= area.y1;
}

/// `lines` without their words in `area`: a line it cuts through comes apart in two
fn linesOutside(arena: Allocator, lines: []const ocr.Line, area: Rect) Allocator.Error![]const ocr.Line {
    return linesWithout(arena, lines, area, inside);
}

/// `lines` without the words `in` says are in `area`, a line cut through coming apart
fn linesWithout(arena: Allocator, lines: []const ocr.Line, area: Rect, comptime in: fn (Rect, Rect) bool) Allocator.Error![]const ocr.Line {
    var out: std.ArrayList(ocr.Line) = .empty;
    for (lines) |line| {
        var start: usize = 0;
        for (line.words, 0..) |word, i| {
            if (!in(word.box, area)) continue;
            if (i > start) try out.append(arena, lineOf(line.words[start..i]));
            start = i + 1;
        }
        if (line.words.len > start) try out.append(arena, lineOf(line.words[start..]));
    }
    return out.items;
}

fn lineOf(words: []const ocr.Word) ocr.Line {
    var box = words[0].box;
    for (words[1..]) |w| box = mc.fz_union_rect(box, w.box);
    return .{ .box = box, .words = words };
}

/// The text `addTextLayer` laid over page `index`, read back from what it wrote: each
/// word as wide as it shows, without the space it stretches over to the next
fn readTextLayer(self: Edit, arena: Allocator, index: usize) Error![]const ocr.Line {
    const fz = self.fz;
    const xo = try self.pageXObjects(index) orelse return &.{};
    const n: usize = @intCast(try self.call(.pdf_dict_len, .{xo}));
    const form = for (0..n) |i| {
        const f = try self.call(.pdf_dict_get_val, .{ xo, @as(c_int, @intCast(i)) });
        if (try self.isTextLayer(f)) break f;
    } else return &.{};
    const buf = try self.call(.pdf_load_stream, .{form}) orelse return &.{};
    defer mc.fz_drop_buffer(fz, buf);
    var bytes: [*c]u8 = null;
    const len = mc.fz_buffer_storage(fz, buf, &bytes);
    return parseTextLayer(arena, bytes[0..len]);
}

/// What `writeTextLayer` wrote, back as lines
fn parseTextLayer(arena: Allocator, ops: []const u8) Allocator.Error![]const ocr.Line {
    var lines: std.ArrayList(ocr.Line) = .empty;
    var words: std.ArrayList(ocr.Word) = .empty;
    var nums: [6]f32 = @splat(0);
    var size: f32 = 0;
    var stretch: f32 = 100;
    var x: f32 = 0;
    var y: f32 = 0;
    var hex: []const u8 = "";
    var it = std.mem.tokenizeAny(u8, ops, " \n\r\t");
    while (it.next()) |tok| {
        if (std.fmt.parseFloat(f32, tok)) |v| {
            std.mem.copyForwards(f32, nums[0..5], nums[1..]);
            nums[5] = v;
        } else |_| if (tok[0] == '<') {
            hex = std.mem.trim(u8, tok, "<>");
        } else if (std.mem.eql(u8, tok, "Tf")) {
            try endLine(arena, &lines, &words);
            size = nums[5];
        } else if (std.mem.eql(u8, tok, "Tz")) {
            stretch = nums[5];
        } else if (std.mem.eql(u8, tok, "Tm")) {
            x = nums[4];
            y = nums[5];
        } else if (std.mem.eql(u8, tok, "Tj")) {
            const codes = hex.len / 4;
            if (codes == 0 or size <= 0) continue;
            var text: std.ArrayList(u21) = .empty;
            for (0..codes) |i| try text.append(arena, std.fmt.parseInt(u16, hex[4 * i ..][0..4], 16) catch '?');
            const width = stretch / 100 * @as(f32, @floatFromInt(codes)) * 0.5 * size;
            const spaced = text.items.len > 1 and text.items[text.items.len - 1] == ' ';
            const shown: usize = codes - @intFromBool(spaced);
            const w = width * @as(f32, @floatFromInt(shown)) / @as(f32, @floatFromInt(codes));
            try words.append(arena, .{
                .box = .{ .x0 = x, .y0 = y - size, .x1 = x + w, .y1 = y },
                .text = text.items[0..shown],
            });
        }
    }
    try endLine(arena, &lines, &words);
    return lines.items;
}

fn endLine(arena: Allocator, lines: *std.ArrayList(ocr.Line), words: *std.ArrayList(ocr.Word)) Allocator.Error!void {
    if (words.items.len == 0) return;
    try lines.append(arena, lineOf(try words.toOwnedSlice(arena)));
}

fn addTextLayer(self: Edit, index: usize, lines: []const ocr.Line, font: *Obj) Error!void {
    if (lines.len == 0) return;
    // Read again: the new text in place of the old, not over it
    _ = try self.removeTextLayer(index);
    const fz = self.fz;
    const pv = try self.pageView(index);
    var ops: std.Io.Writer.Allocating = .init(self.allocator);
    defer ops.deinit();
    writeTextLayer(&ops.writer, pv.h, lines) catch return error.OutOfMemory;

    const res = try self.call(.pdf_new_dict, .{ self.pdf, @as(c_int, 1) }) orelse return self.fail("No object");
    defer mc.pdf_drop_obj(fz, res);
    const fonts = try self.call(.pdf_dict_put_dict, .{ res, name("Font"), @as(c_int, 1) });
    try self.call(.pdf_dict_puts, .{ fonts, "TpzOcr", font });
    const written = ops.written();
    const buf = try self.call(.fz_new_buffer_from_copied_data, .{ written.ptr, written.len });
    defer mc.fz_drop_buffer(fz, buf);
    try self.stampForm(pv, res, buf);
}

/// Take what `addTextLayer` laid over `pages` off them; how many pages had any
pub fn removeTextLayers(self: Edit, pages: []const usize) Error!usize {
    var n: usize = 0;
    for (pages) |p| n += @intFromBool(try self.removeTextLayer(p));
    return n;
}

/// Whether page `index` has text `addTextLayer` laid over it
pub fn hasTextLayer(self: Edit, index: usize) mupdf.Error!bool {
    const xo = try self.pageXObjects(index) orelse return false;
    const n: usize = @intCast(try self.call(.pdf_dict_len, .{xo}));
    for (0..n) |i| if (try self.isTextLayer(try self.call(.pdf_dict_get_val, .{ xo, @as(c_int, @intCast(i)) }))) return true;
    return false;
}

fn pageXObjects(self: Edit, index: usize) mupdf.Error!?*Obj {
    const page = try self.call(.pdf_lookup_page_obj, .{ self.pdf, @as(c_int, @intCast(index)) });
    const res = try self.call(.pdf_dict_get_inheritable, .{ page, name("Resources") });
    return mupdf.get(self.fz, res, "XObject");
}

/// A form `addTextLayer` made: it alone uses /TpzOcr
fn isTextLayer(self: Edit, form: ?*Obj) mupdf.Error!bool {
    return try mupdf.getPath(self.fz, form, "Resources/Font/TpzOcr") != null;
}

/// Take each text layer off page `index`: its form, and the stream `stampForm` added to
/// draw it, which still closes what the page drew; whether there was any
fn removeTextLayer(self: Edit, index: usize) Error!bool {
    const fz = self.fz;
    const page = try self.call(.pdf_lookup_page_obj, .{ self.pdf, @as(c_int, @intCast(index)) });
    const contents = try mupdf.get(fz, page, "Contents");
    if (try self.call(.pdf_is_array, .{contents}) == 0) return false;
    const xo = try self.pageXObjects(index) orelse return false;
    var removed = false;
    // Backwards, as deleting moves the entries after
    var i: c_int = try self.call(.pdf_dict_len, .{xo});
    while (i > 0) {
        i -= 1;
        if (!try self.isTextLayer(try self.call(.pdf_dict_get_val, .{ xo, i }))) continue;
        const key = try self.call(.pdf_dict_get_key, .{ xo, i });
        var tail_buf: [64]u8 = undefined;
        const tail = std.fmt.bufPrint(&tail_buf, "Q\nq /{s} Do Q\n", .{try mupdf.toName(fz, key)}) catch continue;
        const at = try self.findStream(contents.?, tail) orelse continue;
        const closing = try self.newStream("Q\n");
        defer mc.pdf_drop_obj(fz, closing);
        try self.call(.pdf_array_put, .{ contents, @as(c_int, @intCast(at)), closing });
        try self.call(.pdf_dict_del, .{ xo, key });
        removed = true;
    }
    return removed;
}

/// Where in `array` a stream holds exactly `data`
fn findStream(self: Edit, array: *Obj, data: []const u8) Error!?usize {
    const fz = self.fz;
    for (0..try mupdf.arrayLen(fz, array)) |j| {
        const s = try mupdf.arrayGet(fz, array, j);
        if (try self.call(.pdf_is_stream, .{s}) == 0) continue;
        const buf = try self.call(.pdf_load_stream, .{s}) orelse continue;
        defer mc.fz_drop_buffer(fz, buf);
        var bytes: [*c]u8 = null;
        const len = mc.fz_buffer_storage(fz, buf, &bytes);
        if (len == data.len and std.mem.eql(u8, bytes[0..len], data)) return j;
    }
    return null;
}

/// `lines` as invisible text in /TpzOcr, on a page `h` high, y down: each line on its
/// foot and as high as it is, as the font's one glyph rises an em from the baseline;
/// each word stretched over its box and the space after it, so it selects where it shows
fn writeTextLayer(out: *std.Io.Writer, h: f32, lines: []const ocr.Line) std.Io.Writer.Error!void {
    try out.print("1 0 0 -1 0 {d} cm BT 3 Tr\n", .{h});
    for (lines) |line| {
        const size = line.box.y1 - line.box.y0;
        if (size <= 0) continue;
        try out.print("/TpzOcr {d:.2} Tf\n", .{size});
        for (line.words, 0..) |word, i| {
            const last = i + 1 == line.words.len;
            var codes: usize = @intFromBool(!last);
            for (word.text) |char| codes += @intFromBool(isTextCode(char));
            if (codes == 0) continue;
            const width = if (last) word.box.x1 - word.box.x0 else line.words[i + 1].box.x0 - word.box.x0;
            // The glyph is half an em wide
            const natural = @as(f32, @floatFromInt(codes)) * 0.5 * size;
            const stretch = 100 * @max(width, 0.01 * natural) / natural;
            try out.print("{d:.2} Tz 1 0 0 -1 {d:.2} {d:.2} Tm <", .{ stretch, word.box.x0, line.box.y1 });
            for (word.text) |char| if (isTextCode(char)) try out.print("{x:0>4}", .{char});
            if (!last) try out.writeAll("0020");
            try out.writeAll("> Tj\n");
        }
    }
    try out.writeAll("ET\n");
}

/// Characters the glyphless font's codes stand for: the Basic Multilingual Plane's
fn isTextCode(char: u21) bool {
    return char <= 0xFFFF and !(char >= 0xD800 and char < 0xE000);
}

/// Tesseract's glyphless font (Apache-2.0, from its pdf.ttf): one blank glyph, half an
/// em wide, rising an em from the baseline
const glyphless = @embedFile("glyphless.ttf");

/// A Type0 font over `glyphless` whose codes are UTF-16 code units, each drawn in its
/// one glyph: text in any script, to be found but not seen, as Tesseract writes it
fn glyphlessFont(self: Edit) Error!*Obj {
    const fz = self.fz;
    const program = try self.newStream(glyphless);
    defer mc.pdf_drop_obj(fz, program);
    try self.call(.pdf_dict_put_int, .{ program, name("Length1"), @as(i64, glyphless.len) });

    const desc = try self.call(.pdf_add_new_dict, .{ self.pdf, @as(c_int, 10) }) orelse return self.fail("No object");
    defer mc.pdf_drop_obj(fz, desc);
    try self.call(.pdf_dict_put, .{ desc, name("Type"), name("FontDescriptor") });
    try self.call(.pdf_dict_put_name, .{ desc, name("FontName"), "GlyphLessFont" });
    try self.call(.pdf_dict_put_int, .{ desc, name("Flags"), @as(i64, 5) });
    try self.call(.pdf_dict_put_rect, .{ desc, name("FontBBox"), makeRect(0, 0, 500, 1000) });
    try self.call(.pdf_dict_put_int, .{ desc, name("ItalicAngle"), @as(i64, 0) });
    try self.call(.pdf_dict_put_int, .{ desc, name("Ascent"), @as(i64, 1000) });
    try self.call(.pdf_dict_put_int, .{ desc, name("Descent"), @as(i64, 0) });
    try self.call(.pdf_dict_put_int, .{ desc, name("CapHeight"), @as(i64, 1000) });
    try self.call(.pdf_dict_put_int, .{ desc, name("StemV"), @as(i64, 80) });
    try self.call(.pdf_dict_put, .{ desc, name("FontFile2"), program });

    // Every code to glyph 1
    const map = try self.allocator.alloc(u8, 2 * 0x10000);
    defer self.allocator.free(map);
    for (0..0x10000) |i| map[2 * i ..][0..2].* = .{ 0, 1 };
    const cid_to_gid = try self.newStream(map);
    defer mc.pdf_drop_obj(fz, cid_to_gid);

    const cid = try self.call(.pdf_add_new_dict, .{ self.pdf, @as(c_int, 7) }) orelse return self.fail("No object");
    defer mc.pdf_drop_obj(fz, cid);
    try self.call(.pdf_dict_put, .{ cid, name("Type"), name("Font") });
    try self.call(.pdf_dict_put, .{ cid, name("Subtype"), name("CIDFontType2") });
    try self.call(.pdf_dict_put_name, .{ cid, name("BaseFont"), "GlyphLessFont" });
    const info = try self.call(.pdf_dict_put_dict, .{ cid, name("CIDSystemInfo"), @as(c_int, 3) });
    try self.call(.pdf_dict_put_text_string, .{ info, name("Registry"), "Adobe" });
    try self.call(.pdf_dict_put_text_string, .{ info, name("Ordering"), "Identity" });
    try self.call(.pdf_dict_put_int, .{ info, name("Supplement"), @as(i64, 0) });
    try self.call(.pdf_dict_put, .{ cid, name("FontDescriptor"), desc });
    try self.call(.pdf_dict_put_int, .{ cid, name("DW"), @as(i64, 500) });
    try self.call(.pdf_dict_put, .{ cid, name("CIDToGIDMap"), cid_to_gid });

    const to_unicode = try self.identityToUnicode();
    defer mc.pdf_drop_obj(fz, to_unicode);

    const font = try self.call(.pdf_add_new_dict, .{ self.pdf, @as(c_int, 6) }) orelse return self.fail("No object");
    errdefer mc.pdf_drop_obj(fz, font);
    try self.call(.pdf_dict_put, .{ font, name("Type"), name("Font") });
    try self.call(.pdf_dict_put, .{ font, name("Subtype"), name("Type0") });
    try self.call(.pdf_dict_put_name, .{ font, name("BaseFont"), "GlyphLessFont" });
    try self.call(.pdf_dict_put_name, .{ font, name("Encoding"), "Identity-H" });
    const descendants = try self.call(.pdf_dict_put_array, .{ font, name("DescendantFonts"), @as(c_int, 1) });
    try self.call(.pdf_array_push, .{ descendants, cid });
    try self.call(.pdf_dict_put, .{ font, name("ToUnicode"), to_unicode });
    return font;
}

const cmap_header =
    \\/CIDInit /ProcSet findresource begin
    \\12 dict begin
    \\begincmap
    \\/CIDSystemInfo << /Registry (Adobe) /Ordering (UCS) /Supplement 0 >> def
    \\/CMapName /Adobe-Identity-UCS def
    \\/CMapType 2 def
    \\1 begincodespacerange
    \\<0000> <FFFF>
    \\endcodespacerange
    \\
;

const cmap_footer =
    \\endcmap
    \\CMapName currentdict /CMap defineresource pop
    \\end
    \\end
    \\
;

/// A CMap reading each code as the UTF-16 code unit it is
fn identityToUnicode(self: Edit) Error!*Obj {
    var cmap: std.Io.Writer.Allocating = .init(self.allocator);
    defer cmap.deinit();
    writeIdentityCMap(&cmap.writer) catch return error.OutOfMemory;
    return self.newStream(cmap.written());
}

fn writeIdentityCMap(out: *std.Io.Writer) std.Io.Writer.Error!void {
    try out.writeAll(cmap_header);
    // A range may only vary in its last byte, and holds at most 100 of them; surrogates
    // aren't characters
    var highs: [0x100 - 8]u8 = undefined;
    var n: usize = 0;
    for (0..0x100) |hi| if (hi < 0xD8 or hi > 0xDF) {
        highs[n] = @intCast(hi);
        n += 1;
    };
    var i: usize = 0;
    while (i < highs.len) : (i += 100) {
        const section = highs[i..@min(i + 100, highs.len)];
        try out.print("{d} beginbfrange\n", .{section.len});
        for (section) |hi| try out.print("<{x:0>2}00> <{x:0>2}ff> <{x:0>2}00>\n", .{ hi, hi, hi });
        try out.writeAll("endbfrange\n");
    }
    try out.writeAll(cmap_footer);
}

/// A page and how it is shown, turned or cropped as it is, with y down
const PageView = struct { obj: *mupdf.Obj, ctm: Matrix, view: Rect, w: f32, h: f32 };

fn pageView(self: Edit, index: usize) Error!PageView {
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

/// Content drawn as page `index` is shown, y down from its top left, then put over the
/// page's own by `finish`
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

    /// Close the device and draw what it wrote over the page
    fn finish(pw: *PageWriter, edit: Edit) Error!void {
        try edit.call(.fz_close_device, .{pw.dev});
        try edit.stampForm(pw.pv, pw.res, pw.buf);
    }
};

/// Draw `buf`, written by `pdf_page_write` as the page is shown, over the page's content
fn stampForm(self: Edit, pv: PageView, res: ?*mupdf.Obj, buf: ?*mc.fz_buffer) Error!void {
    const fz = self.fz;
    const page_obj = pv.obj;
    const view = pv.view;
    const ctm = pv.ctm;
    const w = pv.w;
    const h = pv.h;

    // A form drawn as the page is shown: unflip, then back to the page's own space
    const unflip: Matrix = .{ .a = 1, .b = 0, .c = 0, .d = -1, .e = view.x0, .f = view.y0 + h };
    const matrix = mc.fz_concat(unflip, mc.fz_invert_matrix(ctm));
    const form = try self.call(.pdf_new_xobject, .{ self.pdf, makeRect(0, 0, w, h), matrix, res, buf }) orelse return self.fail("No stream");
    defer mc.pdf_drop_obj(fz, form);

    // Copies, as resources may be inherited or shared with other pages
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

    // What was there, in its own graphics state, then the mark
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

/// A content stream of `ops`, for the caller to drop
fn newStream(self: Edit, ops: []const u8) Error!*Obj {
    const buf = try self.call(.fz_new_buffer_from_copied_data, .{ ops.ptr, ops.len });
    defer mc.fz_drop_buffer(self.fz, buf);
    return try self.call(.pdf_add_stream, .{ self.pdf, buf, null, @as(c_int, 0) }) orelse self.fail("No stream");
}

/// Number pages from `index` on in `style`, after `prefix`, counting from `start`
pub fn setPageNumbering(self: Edit, index: usize, style: Document.NumberStyle, prefix: [:0]const u8, start: u32) Error!void {
    try self.call(.pdf_set_page_labels, .{ self.pdf, @as(c_int, @intCast(index)), @as(mc.pdf_page_label_style, @intCast(@backingInt(style))), prefix.ptr, @as(c_int, @intCast(start)) });
}

/// Pages from `index` on number as the pages before them; from the first page, as 1, 2, 3
pub fn removePageNumbering(self: Edit, index: usize) Error!void {
    try self.call(.pdf_delete_page_labels, .{ self.pdf, @as(c_int, @intCast(index)) });
}

/// `items` are depth first. Existing items keep their action, color and style; new
/// ones link to their page. Empty removes the outline.
pub fn setOutline(self: Edit, items: []const Document.OutlineItem) Error!void {
    const root = try self.call(.pdf_dict_get, .{ try self.call(.pdf_trailer, .{self.pdf}), name("Root") });
    if (items.len == 0) return self.call(.pdf_dict_del, .{ root, name("Outlines") });
    var outlines = try self.call(.pdf_dict_get, .{ root, name("Outlines") });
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
        /// Visible descendants when open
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
        // Clamp to one deeper than the previous item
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
    // Backwards, so each child's count is complete before its parent's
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

/// Reuses the item's object if unclaimed, else makes a new one to its page; tree links
/// cleared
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

/// XYZ destination at `y` points down page `page` as shown
fn newDest(self: Edit, page: usize, y: f32) mupdf.Error!*Obj {
    const nan = std.math.nan(f32);
    const uri = try self.call(.fz_format_link_uri, .{ &self.pdf.super, mc.fz_make_link_dest_xyz(0, @intCast(page), nan, y, nan) });
    defer mc.fz_free(self.fz, uri);
    return (try self.call(.pdf_new_dest_from_link, .{ self.pdf, uri, @as(c_int, 0) })).?;
}

// ---- Text ----

/// A character of the text being retyped, as the page shows it, y down
pub const LineChar = struct {
    char: u21,
    /// The glyph drawing it, -1 for one drawn by the glyph before (a ligature's), 0 if
    /// unknown
    gid: c_int = 0,
    font: *mc.fz_font,
    size: f32,
    origin: Point,
    rgb: [3]f32,
    /// Its line, counted from the paragraph's first, and that line's baseline
    line: u32 = 0,
    base: f32,
    /// Lines drawn under or through it, and its background, as MuPDF finds them
    underline: bool = false,
    strikethrough: bool = false,
    highlight: ?[3]f32 = null,
};

/// Text to put in the page's content, in place of a line or paragraph
pub const RetypedLine = struct {
    /// Lines end at "\n"
    text: []const u8,
    /// The first baseline's start, on the page as shown, y down
    origin: Point,
    /// The text as it was. Characters kept from it keep their font, size, colour, rise
    /// and decorations; new ones take those of the one before.
    was: []const LineChar = &.{},
    /// The lines and fills drawing `was`'s underlines, strikethroughs and highlights,
    /// erased to be drawn anew
    marks: []const Rect = &.{},
    /// Null to style characters as `was` did, else one for each character of `text`
    styles: ?[]const Document.CharStyle = null,
    /// Installed families `styles` may name
    installed: []const installed_fonts.Family = &.{},
    /// The document's fonts, if `styles` name a family of them
    fonts: ?*const DocFonts = null,
    /// For characters `was` doesn't style
    font: *mc.fz_font,
    size: f32,
    /// Lines wrapped within these bounds, else broken only at "\n" and started under
    /// the origin
    wrap: ?Document.Wrap = null,
    /// Lines that don't wrap set between the origin and `right`; justified, flush left
    alignment: ?Document.Wrap.Alignment = null,
    right: f32 = 0,
    /// From one baseline to the next, in ems of the largest text; null to keep
    spacing: ?f32 = null,
    /// The text under it in its column, pushed down as far as it grows
    below: Below = .{},
    /// Where to note installed faces added whole, as MuPDF couldn't subset them
    added_whole: ?*std.ArrayList(installed_fonts.FaceKey) = null,
};

/// Installed face `face`'s size in bytes if MuPDF can't reduce it to its glyphs for
/// `chars`, as it can't many glyph sets of CID-keyed CFF fonts such as Noto CJK's, so
/// retyped text adds it whole; else null
pub fn wholeFontSize(self: Edit, face: installed_fonts.FaceKey, chars: []const u21) Error!?usize {
    var inst = try LineWriter.Installed.open(self, face.path, face.index, null) orelse return null;
    defer inst.deinit(self.fz, self.allocator);
    // The glyphs drawn from it, as `LineWriter.resolveElse` takes them
    for (chars) |char| {
        if (FontMap.isSpace(char)) continue;
        const gid = try self.call(.fz_encode_character, .{ inst.font, @as(c_int, char) });
        if (gid <= 0 or !try mupdf.hasOutline(self.fz, inst.font, gid)) continue;
        if (std.mem.findScalar(c_int, inst.gids.items, gid) == null) try inst.gids.append(self.allocator, gid);
    }
    if (inst.gids.items.len == 0) return null;
    const sub = inst.subset(self, inst.gids.items) orelse return mc.fz_buffer_storage(self.fz, inst.file, null);
    mc.fz_drop_buffer(self.fz, sub);
    return null;
}

/// Text under retyped text, moved down unchanged as the retyped text grows
pub const Below = struct {
    /// Each character as the page shows it, drawn again as far lower
    chars: []const LineChar = &.{},
    /// The lines and fills drawing their underlines, strikethroughs and highlights
    marks: []const Rect = &.{},
    /// Erasing only its lines
    bands: []const Rect = &.{},
    /// Highlights, underlines and the like on it, moved with it
    annots: []const i32 = &.{},
    /// How low text may go, y down: the page's bottom margin
    limit: f32 = std.math.inf(f32),
};

/// Whether retyped text, and the text it pushed down, still fit on the page
pub const Fit = enum { fits, overflows };

const no_fonts: DocFonts = .{};

/// Lines of a RetypedLine that doesn't wrap are this many ems apart
pub const RETYPED_LINE_EM = 1.2;

/// Changed stretches longer than this, in characters, aren't compared with what they were
const max_compared = 2048;

/// Erase text overlapping `remove`, keeping graphics, then draw `line` in the page's
/// content. Each character is shown through the PDF font's own codes where it has the
/// glyph, else, for a document font, those of its other objects of the same face, else
/// from the font itself, else from the same font installed, else from the standard font
/// of its style or the fallbacks MuPDF finds from it. Document fonts from other pages are
/// named in the drawn text's own resources.
/// Text under it in its column moves down as far as it grows, as far as `line.below.limit`
/// lets it: if not as far, or the text goes past it, it overflows.
pub fn replaceText(self: Edit, page_index: usize, remove: Rect, line: RetypedLine) Error!Fit {
    const alloc = self.allocator;
    const pv = try self.pageView(page_index);

    var text: LineWriter = .{ .edit = self, .page = pv.obj, .installed_families = line.installed, .document = line.fonts orelse &no_fonts, .ops = .init(alloc), .added_whole = line.added_whole };
    defer text.deinit();
    // Before the erasure, which may leave the fonts out of the page's resources
    try text.addStyle(line.font);
    for (line.was) |ch| try text.addStyle(ch.font);
    for (line.below.chars) |ch| try text.addStyle(ch.font);
    if (line.text.len == 0) {
        try self.eraseLine(page_index, remove, line.marks);
        return .fits;
    }

    var chars: std.ArrayList(u21) = .empty;
    defer chars.deinit(alloc);
    var looks: std.ArrayList(Document.CharStyle) = .empty;
    defer looks.deinit(alloc);
    var it = (std.unicode.Utf8View.init(line.text) catch return self.fail("Not UTF-8")).iterator();
    var at: usize = 0;
    while (it.nextCodepoint()) |char| : (at += 1) {
        if (char == '\r') continue;
        try chars.append(alloc, char);
        if (line.styles) |styles| if (at < styles.len) try looks.append(alloc, styles[at]);
    }
    if (line.styles) |styles| if (styles.len != at) return self.fail("Not a style for each character");
    const was = line.was;
    const kept = try alloc.alloc(?usize, chars.items.len);
    defer alloc.free(kept);
    try matchChars(alloc, chars.items, was, kept);

    // Justified spaces were stretched, so all take the font's width, to stretch anew
    const alignment = if (line.wrap) |w| w.alignment else line.alignment orelse .left;
    const justified = line.wrap != null and alignment == .justify;
    // The text's own spaces, for new ones
    var space: ?f32 = null;
    if (!justified) for (was[0 .. @max(was.len, 1) - 1], 0..) |ch, i| {
        if (FontMap.isSpace(ch.char) and was[i + 1].line == ch.line) space = (was[i + 1].origin.x - ch.origin.x) / ch.size;
    };

    const variants = text.variants(was);

    // Each character styled and measured, before the lines are laid out
    const glyphs = try alloc.alloc(Glyph, chars.items.len);
    defer alloc.free(glyphs);
    var style: ?usize = null;
    var rise: f32 = 0;
    // The largest text, as was and as now, which lines are spaced by
    var was_size: f32 = 0;
    for (was) |ch| was_size = @max(was_size, ch.size);
    var new_size: f32 = 0;
    // The font the character before was asked for, and the one it was set in
    var last: ?struct { own: *mc.fz_font, family: ?Document.FontFamily, bold: ?bool, italic: ?bool, variant: LineWriter.Variant } = null;
    for (chars.items, kept, glyphs, 0..) |char, k, *g, n| {
        if (k) |i| {
            // Kept characters stay raised or lowered from their line as they were, and
            // new ones after them too
            rise = was[i].origin.y - was[i].base;
            style = i;
        } else if (style == null) style = for (kept[n..]) |later| (if (later) |l| break l) else if (was.len > 0) 0 else null;
        // The character it is, or follows
        const s: ?LineChar = if (style) |i| was[i] else null;
        const asked: Document.CharStyle = if (looks.items.len > 0) looks.items[n] else .{};
        const own_font = if (s) |c| c.font else line.font;
        const size = asked.size orelse if (s) |c| c.size else line.size;
        const rgb = asked.color orelse if (s) |c| c.rgb else .{ 0, 0, 0 };
        if (char == '\n') {
            g.* = .{ .size = size };
            rise = 0;
            continue;
        }
        new_size = @max(new_size, size);
        // Most characters in the font of the one before
        const same_look = if (last) |l| l.own == own_font and std.meta.eql(l.family, asked.family) and l.bold == asked.bold and l.italic == asked.italic else false;
        if (!same_look) {
            const own_style: mupdf.Base14.Style = .of(self.fz, own_font, null);
            last = .{
                .own = own_font,
                .family = asked.family,
                .bold = asked.bold,
                .italic = asked.italic,
                .variant = try text.variant(own_font, asked.family, asked.bold orelse own_style.bold, asked.italic orelse own_style.italic),
            };
        }
        const font = last.?.variant;
        // Kept characters in their own glyphs and places, a ligature's only if all of it
        // is kept; new ones in the same variant as the one before
        var want: LineWriter.Want = .{};
        var broken = false;
        const same: ?usize = if (k) |i| (if (font.font == was[i].font and size == was[i].size) i else null) else null;
        if (same) |i| {
            const lig = ligatureOf(was, kept, n, i);
            broken = lig.len > 1 and !lig.whole;
            if (i == lig.head and was[i].gid > 0 and !broken) want.gid = was[i].gid;
            // Drawn by the ligature it ends
            if (i != lig.head and lig.whole) want.drawn = true;
        } else want.alternate = if (n > 0 and isWordChar(chars.items[n - 1])) variants.inner else variants.initial;
        const shown = try text.resolve(font.font, char, want);
        var advance = shown.advance * size;
        // Kept characters move the pen as far as they did, spacing and kerning included,
        // unless their ligature is now broken up
        if (same) |i| if (!broken and !(justified and FontMap.isSpace(char)) and i + 1 < was.len and was[i + 1].line == was[i].line and was[i + 1].origin.x > was[i].origin.x) {
            advance = was[i + 1].origin.x - was[i].origin.x;
        };
        if (k == null and FontMap.isSpace(char)) if (space) |em| {
            advance = em * size;
        };
        g.* = .{
            .shown = shown,
            .advance = advance,
            .size = size,
            .rgb = rgb,
            .rise = rise,
            .fake = font.fake,
            .ascent = mc.fz_font_ascender(self.fz, font.font),
            .descent = mc.fz_font_descender(self.fz, font.font),
            .underline = asked.underline orelse if (s) |c| c.underline else false,
            .strikethrough = asked.strikethrough orelse if (s) |c| c.strikethrough else false,
            .highlight = asked.highlight orelse if (s) |c| c.highlight else null,
        };
    }

    var wrap = line.wrap;
    if (wrap) |*w| {
        if (line.spacing) |em| {
            w.pitch = em * @max(new_size, was_size * @intFromBool(new_size == 0));
        } else if (was_size > 0 and new_size > 0 and new_size != was_size) w.pitch *= new_size / was_size;
    }
    const rows = try layOut(alloc, chars.items, glyphs, line.origin, wrap, .{
        .alignment = alignment,
        .right = line.right,
        .em = line.spacing orelse RETYPED_LINE_EM,
    });
    defer alloc.free(rows);

    // Where each character is drawn, and the lines and fills under, through and behind
    const xs = try alloc.alloc(f32, chars.items.len);
    defer alloc.free(xs);
    var marks: std.ArrayList(Decoration) = .empty;
    defer marks.deinit(alloc);
    for (rows) |row| {
        var x = row.x;
        for (chars.items[row.start..row.drawn], glyphs[row.start..row.drawn], row.start..) |char, g, i| {
            xs[i] = x;
            const width = g.advance + if (FontMap.isSpace(char)) row.stretch else 0;
            try decorate(&marks, alloc, g, x, width, row.y + g.rise);
            x += width;
        }
    }

    // The text under it moved down as far as it grows, or as far as there's room for
    const below = line.below;
    const was_bottom = if (was.len > 0) bottomOf(self.fz, was) else null;
    const grown = if (was_bottom) |b| rowsBottom(rows, glyphs, line.size) - b else 0;
    const push = if (grown > 0.5 and below.chars.len > 0) @max(0, @min(grown, below.limit - bottomOf(self.fz, below.chars))) else 0;
    const short = below.chars.len > 0 and push < grown - 0.5;
    const fit: Fit = if (grown > 0.5 and (short or was_bottom.? + grown > below.limit + 0.5)) .overflows else .fits;
    const moved = try alloc.alloc(LineWriter.Shown, if (push > 0) below.chars.len else 0);
    defer alloc.free(moved);
    for (moved, 0..) |*shown, i| {
        const ch = below.chars[i];
        // A ligature's later letters are drawn by its glyph, if known
        var head = i;
        while (head > 0 and below.chars[head].gid == -1) head -= 1;
        shown.* = try text.resolve(ch.font, ch.char, .{ .gid = @max(ch.gid, 0), .drawn = head != i and below.chars[head].gid > 0 });
        const next: ?LineChar = if (i + 1 < below.chars.len) below.chars[i + 1] else null;
        const width = if (next != null and next.?.base == ch.base and next.?.origin.x > ch.origin.x) next.?.origin.x - ch.origin.x else shown.advance * ch.size;
        try decorate(&marks, alloc, .{
            .size = ch.size,
            .rgb = ch.rgb,
            .ascent = mc.fz_font_ascender(self.fz, ch.font),
            .descent = mc.fz_font_descender(self.fz, ch.font),
            .underline = ch.underline,
            .strikethrough = ch.strikethrough,
            .highlight = ch.highlight,
        }, ch.origin.x, width, ch.origin.y + push);
    }

    try self.eraseLine(page_index, remove, line.marks);
    if (push > 0) {
        for (below.bands) |band| try self.eraseText(page_index, band);
        for (below.marks) |m| try self.eraseLineArt(page_index, mc.fz_expand_rect(m, 0.5));
        for (below.annots) |obj| try self.transformAnnot(page_index, obj, mc.fz_translate(0, push), 1);
    }
    // y down from the top left of the page as shown, as `stampForm` takes it
    text.print("1 0 0 -1 {d} {d} cm\n", .{ -pv.view.x0, pv.h + pv.view.y0 }) catch return error.OutOfMemory;
    // Highlights behind the text, lines over it
    for (marks.items) |m| if (m.kind == .highlight) m.write(&text.ops.writer) catch return error.OutOfMemory;
    text.writeAll("BT\n") catch return error.OutOfMemory;
    for (rows) |row| {
        for (row.start..row.drawn) |i| {
            const g = glyphs[i];
            try text.draw(g.shown, g.size, g.rgb, g.fake, .{ .x = xs[i], .y = row.y + g.rise });
        }
    }
    for (moved, below.chars[0..moved.len]) |shown, ch| try text.draw(shown, ch.size, ch.rgb, .{}, .{ .x = ch.origin.x, .y = ch.origin.y + push });
    try text.endRun();
    text.writeAll("ET\n") catch return error.OutOfMemory;
    for (marks.items) |m| if (m.kind != .highlight) m.write(&text.ops.writer) catch return error.OutOfMemory;
    try text.stamp(pv);
    return fit;
}

/// How low `chars` reach, y down: their fonts' descent below their baselines
pub fn bottomOf(fz: *mc.fz_context, chars: []const LineChar) f32 {
    var bottom = -std.math.inf(f32);
    for (chars) |ch| bottom = @max(bottom, ch.origin.y - mc.fz_font_descender(fz, ch.font) * ch.size);
    return bottom;
}

/// How low laid out `rows` reach, y down; an empty line as text `size` points would
fn rowsBottom(rows: []const Row, glyphs: []const Glyph, size: f32) f32 {
    var bottom = -std.math.inf(f32);
    for (rows) |row| {
        if (row.drawn == row.start) {
            const empty = if (row.end < glyphs.len) glyphs[row.end].size else size;
            bottom = @max(bottom, row.y + 0.2 * empty);
        }
        for (glyphs[row.start..row.drawn]) |g| bottom = @max(bottom, row.y + g.rise - g.descent * g.size);
    }
    return bottom;
}

/// Add the lines under and through `g`, and the fill behind it, drawn `width` wide from
/// `x` on baseline `base`, to `marks`
fn decorate(marks: *std.ArrayList(Decoration), alloc: Allocator, g: Glyph, x: f32, width: f32, base: f32) Allocator.Error!void {
    if (g.highlight) |h| try Decoration.add(marks, alloc, .{ .kind = .highlight, .x0 = x, .x1 = x + width, .y0 = base - g.ascent * g.size, .y1 = base - g.descent * g.size, .rgb = h });
    inline for (.{ .underline, .strikethrough }) |kind| if (@field(g, @tagName(kind))) {
        const mid = base + g.size * Decoration.offset(kind);
        const h = g.size * Decoration.thickness / 2;
        try Decoration.add(marks, alloc, .{ .kind = kind, .x0 = x, .x1 = x + width, .y0 = mid - h, .y1 = mid + h, .rgb = g.rgb });
    };
}

/// A line drawn under or through retyped text, in its colour, or a fill behind it, as
/// MuPDF has no call to draw them: drop for one if it gains it
const Decoration = struct {
    kind: Kind,
    x0: f32,
    x1: f32,
    /// y down
    y0: f32,
    y1: f32,
    rgb: [3]f32,

    const Kind = enum { underline, strikethrough, highlight };

    /// A line's middle, below the baseline, in ems: as the standard fonts put them,
    /// which MuPDF doesn't tell for others
    fn offset(comptime kind: Kind) f32 {
        return switch (kind) {
            .underline => 0.1,
            .strikethrough => -0.27,
            .highlight => unreachable,
        };
    }

    /// A line's thickness, in ems
    const thickness = 0.05;

    /// Add `d`, or go on with the one it continues
    fn add(marks: *std.ArrayList(Decoration), alloc: Allocator, d: Decoration) Allocator.Error!void {
        for (marks.items) |*m| if (m.kind == d.kind and @abs(m.x1 - d.x0) < 0.01 and @abs(m.y0 - d.y0) < 0.01 and @abs(m.y1 - d.y1) < 0.01 and std.mem.eql(f32, &m.rgb, &d.rgb)) {
            m.x1 = d.x1;
            return;
        };
        try marks.append(alloc, d);
    }

    fn write(m: Decoration, out: *std.Io.Writer) std.Io.Writer.Error!void {
        try out.print("{d} {d} {d} rg {d} {d} {d} {d} re f\n", .{ m.rgb[0], m.rgb[1], m.rgb[2], m.x0, m.y0, m.x1 - m.x0, m.y1 - m.y0 });
    }
};

/// Erase text overlapping `remove`, and the lines and fills of `marks`, which retyped text
/// draws anew
fn eraseLine(self: Edit, page_index: usize, remove: Rect, marks: []const Rect) Error!void {
    try self.eraseText(page_index, remove);
    for (marks) |m| try self.eraseLineArt(page_index, mc.fz_expand_rect(m, 0.5));
}

/// The ligature character `was[i]`, kept as `chars[n]`, is part of: its first character,
/// its length (1 for a glyph of its own), and whether all of it is kept, in order, and
/// its glyph known
fn ligatureOf(was: []const LineChar, kept: []const ?usize, n: usize, i: usize) struct { head: usize, len: usize, whole: bool } {
    var head = i;
    while (head > 0 and was[head].gid == -1) head -= 1;
    var end = head + 1;
    while (end < was.len and was[end].gid == -1) end += 1;
    var whole = was[head].gid > 0;
    for (head..end) |j| {
        // Where `was[j]` would be in the new text, were all of it kept
        const at = @as(isize, @intCast(n)) + @as(isize, @intCast(j)) - @as(isize, @intCast(i));
        if (at < 0 or at >= kept.len or kept[@intCast(at)] != j) whole = false;
    }
    return .{ .head = head, .len = end - head, .whole = whole };
}

/// A character of retyped text, styled and measured
const Glyph = struct {
    shown: LineWriter.Shown = .{ .advance = 0 },
    /// How far it moves the pen, in points
    advance: f32 = 0,
    size: f32,
    rgb: [3]f32 = .{ 0, 0, 0 },
    /// Below its line's baseline, y down
    rise: f32 = 0,
    fake: LineWriter.Fake = .{},
    /// Its font's, in ems
    ascent: f32 = 0.8,
    descent: f32 = -0.2,
    underline: bool = false,
    strikethrough: bool = false,
    highlight: ?[3]f32 = null,
};

/// A line of retyped text: characters `start` to `end`, "\n" left out, from `x` on
/// baseline `y`, each space widened by `stretch`; those to `drawn`, spaces left hanging
/// at its end left out, drawn
const Row = struct { start: usize, end: usize, drawn: usize = 0, x: f32, y: f32, stretch: f32 = 0 };

/// How lines that don't wrap are set
const Unwrapped = struct {
    alignment: Document.Wrap.Alignment,
    /// Where they're aligned to, from the origin
    right: f32,
    /// From one baseline to the next, in ems
    em: f32,
};

/// Break `chars` into lines at "\n", and within `wrap` if given, and place them. A list
/// item's lines after its first start where its text does, after the marker.
fn layOut(alloc: Allocator, chars: []const u21, glyphs: []const Glyph, origin: Point, wrap: ?Document.Wrap, unwrapped: Unwrapped) Allocator.Error![]Row {
    var rows: std.ArrayList(Row) = .empty;
    errdefer rows.deinit(alloc);
    var y = origin.y;
    var from: usize = 0;
    while (true) {
        const stop = std.mem.findScalarPos(u21, chars, from, '\n') orelse chars.len;
        // Past a list item's marker
        const hanging: ?f32 = if (lists.marker(chars[from..stop])) |m| x: {
            var x = origin.x;
            for (glyphs[from..][0..m.len]) |g| x += g.advance;
            break :x x;
        } else null;
        var start = from;
        while (true) {
            // Paragraphs start at the origin's x, indented or not as the first line was
            const x = if (wrap == null or start == from) origin.x else hanging orelse wrap.?.left;
            const end = if (wrap) |w| breakAt(chars, glyphs, start, stop, w.right - x) else stop;
            var row: Row = .{ .start = start, .end = end, .x = x, .y = y };
            row.drawn = end;
            while (row.drawn > start and FontMap.isSpace(chars[row.drawn - 1])) row.drawn -= 1;
            if (wrap) |w| alignRow(&row, chars, glyphs, w.alignment, w.left, w.right, end == stop) else alignRow(&row, chars, glyphs, unwrapped.alignment, origin.x, @max(unwrapped.right, origin.x), true);
            try rows.append(alloc, row);
            if (end >= stop) break;
            start = end;
            y += wrap.?.pitch;
        }
        if (stop >= chars.len) break;
        y += if (wrap) |w| w.pitch else glyphs[stop].size * unwrapped.em;
        from = stop + 1;
    }
    return rows.toOwnedSlice(alloc);
}

/// Where the line from `start` ends to fit `room`: after the last space or hyphen
/// before it runs over, spaces left hanging; at `stop` if it fits or can't break
fn breakAt(chars: []const u21, glyphs: []const Glyph, start: usize, stop: usize, room: f32) usize {
    var width: f32 = 0;
    var after: ?usize = null;
    for (start..stop) |i| {
        width += glyphs[i].advance;
        if (FontMap.isSpace(chars[i])) {
            after = i + 1;
            continue;
        }
        if (width > room + 0.01) if (after) |a| {
            var end = a;
            while (end < stop and FontMap.isSpace(chars[end])) end += 1;
            return end;
        };
        // Within a word, as in "well-known"
        if (chars[i] == '-' and i > start and isWordChar(chars[i - 1]) and i + 1 < stop and isWordChar(chars[i + 1])) after = i + 1;
    }
    return stop;
}

/// Move `row` to `alignment` between `left` and `right`, its trailing spaces not counted;
/// a paragraph's `last` line justified is set flush left
fn alignRow(row: *Row, chars: []const u21, glyphs: []const Glyph, alignment: Document.Wrap.Alignment, left: f32, right: f32, last: bool) void {
    var end = row.end;
    while (end > row.start and FontMap.isSpace(chars[end - 1])) end -= 1;
    var width: f32 = 0;
    var spaces: usize = 0;
    for (row.start..end) |i| {
        width += glyphs[i].advance;
        if (FontMap.isSpace(chars[i])) spaces += 1;
    }
    // Too wide to move, as a line that doesn't wrap may be
    if (width > right - left and alignment != .justify) return;
    switch (alignment) {
        .left => {},
        .center => row.x = (left + right - width) / 2,
        .right => row.x = right - width,
        .justify => if (!last and spaces > 0) {
            row.stretch = @max(0, (right - row.x - width) / @as(f32, @floatFromInt(spaces)));
        },
    }
}

/// Not a space or ASCII punctuation
fn isWordChar(char: u21) bool {
    return !FontMap.isSpace(char) and !(char < 128 and std.ascii.isPunctuation(@intCast(char))) and char > ' ';
}

/// For each of `chars`, the index of the character of `was` it is: the same at either end,
/// and between, by their longest common subsequence
fn matchChars(alloc: Allocator, all_chars: []const u21, all_was: []const LineChar, kept: []?usize) Allocator.Error!void {
    @memset(kept, null);
    // Edits are local, so most of a paragraph is the same at its ends
    var pre: usize = 0;
    while (pre < all_chars.len and pre < all_was.len and all_chars[pre] == all_was[pre].char) : (pre += 1) kept[pre] = pre;
    var post: usize = 0;
    while (post < all_chars.len - pre and post < all_was.len - pre and
        all_chars[all_chars.len - 1 - post] == all_was[all_was.len - 1 - post].char) : (post += 1)
    {
        kept[all_chars.len - 1 - post] = all_was.len - 1 - post;
    }
    const chars = all_chars[pre .. all_chars.len - post];
    const was = all_was[pre .. all_was.len - post];
    if (was.len == 0 or chars.len == 0 or was.len > max_compared or chars.len > max_compared) return;
    const w = was.len + 1;
    // Lengths of the longest common subsequences of the suffixes
    const lcs = try alloc.alloc(u16, (chars.len + 1) * w);
    defer alloc.free(lcs);
    @memset(lcs, 0);
    var a = chars.len;
    while (a > 0) {
        a -= 1;
        var b = was.len;
        while (b > 0) {
            b -= 1;
            lcs[a * w + b] = if (chars[a] == was[b].char) lcs[(a + 1) * w + b + 1] + 1 else @max(lcs[(a + 1) * w + b], lcs[a * w + b + 1]);
        }
    }
    var i: usize = 0;
    var j: usize = 0;
    while (i < chars.len and j < was.len) {
        if (chars[i] == was[j].char) {
            kept[pre + i] = pre + j;
            i += 1;
            j += 1;
        } else if (lcs[(i + 1) * w + j] >= lcs[i * w + j + 1]) i += 1 else j += 1;
    }
}

/// Text written as content operators in reading order, in runs of one font, size and
/// colour, its fonts named TpzText0, TpzText1…
const LineWriter = struct {
    edit: Edit,
    /// The page's object, whose fonts the text's are looked up in
    page: *Obj,
    /// Families characters may be set in by name
    installed_families: []const installed_fonts.Family = &.{},
    /// The document's fonts, which characters may be set in by id
    document: *const DocFonts,
    /// Where to note installed faces added whole
    added_whole: ?*std.ArrayList(installed_fonts.FaceKey) = null,
    ops: std.Io.Writer.Allocating,
    /// The fonts the text is styled in, with their PDF fonts where the page has them
    styles: std.ArrayList(Style) = .empty,
    /// Resources to name, in the order first used; null until `stamp` for installed fonts,
    /// embedded with only the glyphs used
    fonts: std.ArrayList(struct { obj: ?*Obj, font: *mc.fz_font }) = .empty,
    run: ?Run = null,

    /// How to show a character
    const Want = struct {
        /// This glyph of the font, if it has a code for it
        gid: c_int = 0,
        /// The font's alternate glyph for the character, if it has one
        alternate: bool = false,
        /// Already drawn, by a ligature: only move the pen
        drawn: bool = false,
    };

    /// Where a style's font comes from
    const Origin = union(enum) {
        /// The page's text, or the document
        page,
        /// The standard font of this name, which `variant` loaded and drops
        standard: [*:0]const u8,
        /// The installed font of this file and face, which `variant` loaded and drops,
        /// drawn as its subset
        file: installed_fonts.FaceKey,
    };

    const Style = struct {
        font: *mc.fz_font,
        map: ?FontMap,
        /// The installed font of its name, once looked for, if there is one
        installed: ?Installed = null,
        looked: bool = false,
        /// The standard font of its style, once needed
        standard: ?*mc.fz_font = null,
        origin: Origin = .page,
        /// The document's font it is, set in by id: its other objects of the same face
        /// draw what it lacks
        face: ?*const DocFonts.Face = null,
    };

    /// Bold or italic a font hasn't, drawn by stroking or slanting its glyphs
    const Fake = struct { bold: bool = false, italic: bool = false };

    const Installed = struct {
        font: *mc.fz_font,
        file: *mc.fz_buffer,
        name: [:0]u8,
        /// Glyphs drawn from it, and the characters they stand for
        gids: std.ArrayList(c_int) = .empty,
        chars: std.ArrayList(u21) = .empty,

        /// Face `index` of the font file at `path`, named `as` if given, else as its
        /// program names itself; null if it can't be read
        fn open(edit: Edit, path: [*:0]const u8, index: c_int, as: ?[]const u8) Error!?Installed {
            const read = try edit.call(.fz_read_file, .{path}) orelse return null;
            defer mc.fz_drop_buffer(edit.fz, read);
            // Embedded and subset by glyph id, which a CID-keyed CFF font's CIDs are made
            var data: [*c]u8 = undefined;
            const len = mc.fz_buffer_storage(edit.fz, read, &data);
            if (std.math.cast(u32, index)) |face| _ = cff.identityCharset(data[0..len], face);
            const given: ?[:0]u8 = if (as) |n| try edit.allocator.dupeSentinel(u8, n, 0) else null;
            errdefer if (given) |n| edit.allocator.free(n);
            const font = try edit.call(.fz_new_font_from_buffer, .{ if (given) |n| n.ptr else null, read, index, @as(c_int, 0) }) orelse {
                if (given) |n| edit.allocator.free(n);
                return null;
            };
            errdefer mc.fz_drop_font(edit.fz, font);
            // Subsetting takes a single font, not a collection's face
            const file = if (isCollection(edit.fz, read))
                try edit.call(.fz_extract_ttf_from_ttc, .{font}) orelse return edit.fail("No font")
            else
                mc.fz_keep_buffer(edit.fz, read).?;
            errdefer mc.fz_drop_buffer(edit.fz, file);
            const name_z = given orelse try edit.allocator.dupeSentinel(u8, std.mem.span(mc.fz_font_name(edit.fz, font)), 0);
            return .{ .font = font, .file = file, .name = name_z };
        }

        /// Its font program with only glyphs `gids`, keeping their numbers; null if MuPDF
        /// can't subset it. MuPDF 1.28's CFF subsetter fails on most glyph sets of
        /// CID-keyed fonts with several font dicts, such as Noto CJK's: a MuPDF bug in
        /// subset-cff.c, which scans subroutines apart from the glyphs calling them, with
        /// the wrong font dict's local ones and without their stem hints.
        fn subset(i: *const Installed, edit: Edit, gids: []c_int) ?*mc.fz_buffer {
            // A CID-keyed CFF font's glyphs go by CID, which `open` made their ids
            return edit.call(.fz_subset_ttf_for_gids, .{ i.file, gids.ptr, @as(c_int, @intCast(gids.len)), @as(c_int, 0), @as(c_int, 1) }) catch null;
        }

        fn isCollection(fz: *mc.fz_context, file: *mc.fz_buffer) bool {
            var data: [*c]u8 = undefined;
            const len = mc.fz_buffer_storage(fz, file, &data);
            return len >= 4 and std.mem.eql(u8, data[0..4], "ttcf");
        }

        fn deinit(i: *Installed, fz: *mc.fz_context, allocator: Allocator) void {
            mc.fz_drop_font(fz, i.font);
            mc.fz_drop_buffer(fz, i.file);
            allocator.free(i.name);
            i.gids.deinit(allocator);
            i.chars.deinit(allocator);
        }
    };

    const Run = struct {
        font: usize,
        size: f32,
        rgb: [3]f32,
        fake: Fake,
        y: f32,
        /// Where the font's widths take the next glyph
        next_x: f32,
        /// A hex string is open
        open: bool,
    };

    fn deinit(w: *LineWriter) void {
        const fz = w.edit.fz;
        for (w.styles.items) |*s| {
            if (s.map) |*m| m.deinit(fz, w.edit.allocator);
            if (s.installed) |*i| i.deinit(fz, w.edit.allocator);
            mc.fz_drop_font(fz, s.standard);
            if (s.origin != .page) mc.fz_drop_font(fz, s.font);
        }
        w.styles.deinit(w.edit.allocator);
        for (w.fonts.items) |f| if (f.obj) |o| mc.pdf_drop_obj(fz, o);
        w.fonts.deinit(w.edit.allocator);
        w.ops.deinit();
    }

    fn print(w: *LineWriter, comptime fmt: []const u8, args: anytype) std.Io.Writer.Error!void {
        try w.ops.writer.print(fmt, args);
    }

    fn writeAll(w: *LineWriter, bytes: []const u8) std.Io.Writer.Error!void {
        try w.ops.writer.writeAll(bytes);
    }

    /// Look `font` up among the page's once
    fn addStyle(w: *LineWriter, font: *mc.fz_font) Error!void {
        for (w.styles.items) |s| if (s.font == font) return;
        const edit = w.edit;
        var map = try FontMap.find(edit.fz, edit.pdf, edit.allocator, w.page, font);
        errdefer if (map) |*m| m.deinit(edit.fz, edit.allocator);
        try w.styles.append(edit.allocator, .{ .font = font, .map = map });
    }

    /// A font to draw in, and the style it must fake
    const Variant = struct { font: *mc.fz_font, fake: Fake = .{} };

    /// `font`, or one like it in `family`, null for its own, `bold` and `italic`: of the
    /// line's fonts, else installed, else a standard font
    fn variant(w: *LineWriter, font: *mc.fz_font, family: ?Document.FontFamily, bold: bool, italic: bool) Error!Variant {
        const edit = w.edit;
        const fz = edit.fz;
        if (family) |f| if (f == .document) {
            if (try w.documentFace(font, f.document, bold, italic)) |v| return v;
            // A font the document hasn't: the character's own family
            return w.variant(font, null, bold, italic);
        };
        const has: mupdf.Base14.Style = .of(fz, font, null);
        // By name: of the font's own family, or another
        const own_name = std.mem.span(mc.tpz_font_family(font));
        var named: ?[]const u8 = if (own_name.len > 0) own_name else null;
        var standard: usize = @backingInt(has.family);
        var same_family = true;
        if (family) |f| switch (f) {
            .standard => |s| {
                named = null;
                standard = @backingInt(s);
                same_family = standard == @backingInt(has.family);
            },
            .named => |n| {
                named = n;
                same_family = std.ascii.eqlIgnoreCase(n, own_name);
            },
            .document => unreachable,
        };
        if (same_family and bold == has.bold and italic == has.italic) return .{ .font = font };
        // The line's own, of the family's name
        for (w.styles.items) |s| {
            if (s.origin == .file) continue;
            const style_of: mupdf.Base14.Style = .of(fz, s.font, null);
            if (style_of.bold != bold or style_of.italic != italic) continue;
            const alike = if (named) |n|
                std.ascii.eqlIgnoreCase(std.mem.span(mc.tpz_font_family(s.font)), n) or (family == null and std.ascii.eqlIgnoreCase(nameKey(fz, s.font), nameKey(fz, font)))
            else
                same_family and std.ascii.eqlIgnoreCase(nameKey(fz, s.font), nameKey(fz, font));
            if (alike) return .{ .font = s.font };
        }
        // Installed
        if (named) |n| if (installed_fonts.find(w.installed_families, n)) |fam| {
            const match = fam.face(bold, italic);
            return .{ .font = try w.loadFace(match.face), .fake = .{ .bold = match.fake_bold, .italic = match.fake_italic } };
        };
        const name14 = mupdf.Base14.styled(standard, bold, italic);
        for (w.styles.items) |s| if (s.origin == .standard and s.origin.standard == name14) return .{ .font = s.font };
        const loaded = try edit.call(.fz_new_base14_font, .{name14}) orelse return edit.fail("No font");
        // MuPDF keeps the standard fonts it loads: the text's own may be this one
        for (w.styles.items) |s| if (s.font == loaded) {
            mc.fz_drop_font(fz, loaded);
            return .{ .font = loaded };
        };
        w.addStyle(loaded) catch |e| {
            mc.fz_drop_font(fz, loaded);
            return e;
        };
        w.styles.items[w.styles.items.len - 1].origin = .{ .standard = name14 };
        return .{ .font = loaded };
    }

    /// `font`, if a face of the family of the document's font `id` in this style; else that
    /// family's face closest to it, of the line's fonts if one is; null if the document
    /// has no font `id`
    fn documentFace(w: *LineWriter, font: *mc.fz_font, id: i32, bold: bool, italic: bool) Error!?Variant {
        const fz = w.edit.fz;
        const list = w.document;
        const want = list.byId(id) orelse return null;
        const own = list.of(fz, font);
        if (own) |o| if (std.ascii.eqlIgnoreCase(o.family_name, want.family_name) and o.bold == bold and o.italic == italic) return .{ .font = font };
        var near_buf: [64]*mc.fz_font = undefined;
        var n_near: usize = 0;
        for (w.styles.items) |s| if (s.origin == .page and n_near < near_buf.len) {
            near_buf[n_near] = s.font;
            n_near += 1;
        };
        const pick = list.face(id, bold, italic, if (own) |o| o.font else null, near_buf[0..n_near]) orelse return null;
        try w.addFace(pick.face);
        return .{ .font = pick.face.font, .fake = .{ .bold = pick.fake_bold, .italic = pick.fake_italic } };
    }

    /// Document font `face` to draw in, through its own object's codes
    fn addFace(w: *LineWriter, face: *const DocFonts.Face) Error!void {
        const edit = w.edit;
        for (w.styles.items) |*s| if (s.font == face.font) {
            if (s.face != null) return;
            s.face = face;
            if (s.map == null) s.map = try FontMap.ofObj(edit.fz, edit.pdf, edit.allocator, face.obj);
            return;
        };
        var map = try FontMap.ofObj(edit.fz, edit.pdf, edit.allocator, face.obj);
        errdefer if (map) |*m| m.deinit(edit.fz, edit.allocator);
        try w.styles.append(edit.allocator, .{ .font = face.font, .map = map, .face = face });
    }

    /// The code of another object of document font `face`'s face for `char`, as LuaTeX
    /// and others split a font's glyphs among objects
    fn siblingCode(w: *LineWriter, face: *const DocFonts.Face, char: u21, alternate: bool) Error!?Shown {
        for (w.document.faces.items) |*other| {
            if (other == face or other.bold != face.bold or other.italic != face.italic) continue;
            if (!std.ascii.eqlIgnoreCase(other.family_name, face.family_name)) continue;
            try w.addFace(other);
            const m = w.style(other.font).map orelse continue;
            const code = m.get(char, alternate) orelse continue;
            return .{ .advance = code.advance, .draw = .{ .own = .{ .font = other.font, .obj = m.obj, .code = code.code, .bytes = code.bytes } } };
        }
        return null;
    }

    /// Installed face `f`, loaded once
    fn loadFace(w: *LineWriter, f: installed_fonts.Face) Error!*mc.fz_font {
        const key: installed_fonts.FaceKey = .of(f);
        for (w.styles.items) |s| if (s.origin == .file and std.meta.eql(s.origin.file, key)) return s.font;
        const edit = w.edit;
        try w.styles.ensureUnusedCapacity(edit.allocator, 1);
        const face = try Installed.open(edit, f.path.ptr, f.index, null) orelse return edit.fail("No font");
        w.styles.appendAssumeCapacity(.{
            .font = mc.fz_keep_font(edit.fz, face.font).?,
            .map = null,
            .installed = face,
            .looked = true,
            .origin = .{ .file = key },
        });
        return face.font;
    }

    /// `font`'s `DocFonts.familyKey`, alike for the fonts of a family
    fn nameKey(fz: *mc.fz_context, font: *mc.fz_font) []const u8 {
        return DocFonts.familyKey(mupdf.withoutSubsetPrefix(std.mem.span(mc.fz_font_name(fz, font))));
    }

    fn style(w: *LineWriter, font: *mc.fz_font) *Style {
        for (w.styles.items) |*s| if (s.font == font) return s;
        unreachable;
    }

    const Resource = union(enum) {
        /// The page's own font object
        obj: *Obj,
        /// The font, embedded whole as a Type0 font
        embed,
        /// An installed font, embedded with only the glyphs used by `stamp`
        installed,
    };

    /// The index of `font`'s resource, added as `res` the first time
    fn fontIndex(w: *LineWriter, font: *mc.fz_font, res: Resource) Error!usize {
        for (w.fonts.items, 0..) |f, i| if (f.font == font) return i;
        const edit = w.edit;
        const obj: ?*Obj = switch (res) {
            .obj => |o| mc.pdf_keep_obj(edit.fz, o).?,
            .embed => try edit.call(.pdf_add_cid_font, .{ edit.pdf, font }) orelse return edit.fail("No font"),
            .installed => null,
        };
        errdefer if (obj) |o| mc.pdf_drop_obj(edit.fz, o);
        try w.fonts.append(edit.allocator, .{ .obj = obj, .font = font });
        return w.fonts.items.len - 1;
    }

    /// The installed font of `s`'s name, loaded the first time; null if the app can't look
    /// fonts up, or it isn't installed
    fn installed(w: *LineWriter, s: *Style) ?*Installed {
        if (!s.looked) {
            s.looked = true;
            s.installed = w.loadInstalled(s.font) catch null;
        }
        return if (s.installed) |*i| i else null;
    }

    fn loadInstalled(w: *LineWriter, font: *mc.fz_font) Error!?Installed {
        const edit = w.edit;
        const find = mupdf.findSystemFont orelse return null;
        const font_name = mupdf.withoutSubsetPrefix(std.mem.span(mc.fz_font_name(edit.fz, font)));
        const found = find(edit.allocator, font_name) orelse return null;
        defer edit.allocator.free(found.path);
        // A variable font's named instance, in the upper bits, would embed as its default
        if (found.index < 0 or found.index > 0xFFFF) return null;
        return Installed.open(edit, found.path.ptr, found.index, font_name);
    }

    /// Whether the line draws letters starting words, and those within them, in their
    /// fonts' alternate glyphs (as small capitals) more often than not
    fn variants(w: *LineWriter, was: []const LineChar) struct { initial: bool, inner: bool } {
        var votes: [2][2]usize = @splat(@splat(0));
        for (was, 0..) |ch, i| {
            const map = w.style(ch.font).map orelse continue;
            if (!isWordChar(ch.char) or map.alternates.get(ch.char) == null) continue;
            const inner = i > 0 and isWordChar(was[i - 1].char);
            votes[@intFromBool(inner)][@intFromBool(map.isAlternate(ch.char, ch.gid))] += 1;
        }
        return .{ .initial = votes[0][1] > votes[0][0], .inner = votes[1][1] > votes[1][0] };
    }

    /// How to draw a character, and how far its font moves the pen, in ems
    const Shown = struct {
        advance: f32,
        draw: union(enum) {
            /// Nothing: a space, or drawn by a ligature before it
            none,
            /// A code of the page's own font object
            own: struct { font: *mc.fz_font, obj: *Obj, code: u32, bytes: u8 },
            /// A glyph of the installed font of `of`'s style, looked up when drawn, as
            /// styles move as they grow
            installed: struct { of: *mc.fz_font, gid: c_int, char: u21 },
            /// A glyph of a font embedded whole
            embed: struct { font: *mc.fz_font, gid: c_int },
        } = .none,
    };

    /// How to show `char` in `font`, or a font standing in for it
    fn resolve(w: *LineWriter, font: *mc.fz_font, char: u21, want: Want) Error!Shown {
        const s = w.style(font);
        if (want.drawn) return .{ .advance = 0 };
        // The page's own codes for its font, where it has the glyph
        const own = if (s.map) |m| (if (want.gid > 0) m.glyphs.get(want.gid) else null) orelse m.get(char, want.alternate) else null;
        if (own) |code| return .{ .advance = code.advance, .draw = .{ .own = .{ .font = font, .obj = s.map.?.obj, .code = code.code, .bytes = code.bytes } } };
        if (s.face) |face| if (try w.siblingCode(face, char, want.alternate)) |shown| return shown;
        // Looked up again: the styles may have grown
        return w.resolveElse(w.style(font), font, char);
    }

    /// How to show `char` in `font`, which hasn't a code for it, or a font standing in
    fn resolveElse(w: *LineWriter, s: *Style, font: *mc.fz_font, char: u21) Error!Shown {
        const edit = w.edit;
        const fz = edit.fz;
        // The font itself, re-embedded, else the standard font of its style or MuPDF's
        // fallbacks from it
        var found: ?*mc.fz_font = font;
        // An installed font's, from its subset
        var gid = if (s.origin == .file) 0 else try edit.call(.fz_encode_character, .{ font, @as(c_int, char) });
        if (gid > 0 and !FontMap.isSpace(char) and !try mupdf.hasOutline(fz, font, gid)) gid = 0;
        // Spaces subsets left without a width too
        if (gid > 0 and FontMap.isSpace(char) and try edit.call(.fz_advance_glyph, .{ font, gid, @as(c_int, 0) }) < 0.1) gid = 0;
        // The same font installed, as subsets often lack what's typed anew
        if (gid <= 0) if (w.installed(s)) |inst| {
            const g = try edit.call(.fz_encode_character, .{ inst.font, @as(c_int, char) });
            if (g > 0 and (FontMap.isSpace(char) or try mupdf.hasOutline(fz, inst.font, g))) {
                const advance = try edit.call(.fz_advance_glyph, .{ inst.font, g, @as(c_int, 0) });
                if (FontMap.isSpace(char)) return .{ .advance = advance };
                return .{ .advance = advance, .draw = .{ .installed = .{ .of = font, .gid = g, .char = char } } };
            }
        };
        if (gid <= 0) {
            if (s.standard == null) s.standard = try edit.call(.fz_new_base14_font, .{mupdf.Base14.like(fz, font, if (s.map) |m| m.flags else null)}) orelse return edit.fail("No font");
            gid = try edit.call(.fz_encode_character_with_fallback, .{ s.standard, @as(c_int, char), @as(c_int, 0), @as(c_int, 0), &found });
        }
        const f = found orelse return .{ .advance = 0 };
        const advance = try edit.call(.fz_advance_glyph, .{ f, gid, @as(c_int, 0) });
        // Spaces only move the pen
        if (gid <= 0 or FontMap.isSpace(char)) return .{ .advance = advance };
        return .{ .advance = advance, .draw = .{ .embed = .{ .font = f, .gid = gid } } };
    }

    /// Draw `shown` at `at`
    fn draw(w: *LineWriter, shown: Shown, size: f32, rgb: [3]f32, fake: Fake, at: Point) Error!void {
        switch (shown.draw) {
            .none => {},
            .own => |o| try w.glyph(try w.fontIndex(o.font, .{ .obj = o.obj }), o.code, o.bytes, shown.advance, size, rgb, fake, at),
            .installed => |i| {
                const inst = &w.style(i.of).installed.?;
                if (std.mem.findScalar(c_int, inst.gids.items, i.gid) == null) {
                    try inst.gids.ensureUnusedCapacity(w.edit.allocator, 1);
                    try inst.chars.append(w.edit.allocator, i.char);
                    inst.gids.appendAssumeCapacity(i.gid);
                }
                // Identity-H: the code is the glyph
                try w.glyph(try w.fontIndex(inst.font, .installed), @intCast(i.gid), 2, shown.advance, size, rgb, fake, at);
            },
            .embed => |e| try w.glyph(try w.fontIndex(e.font, .embed), @intCast(e.gid), 2, shown.advance, size, rgb, fake, at),
        }
    }

    /// Show `code`, `bytes` long and `advance` ems wide, in font `index` at `at`
    fn glyph(w: *LineWriter, index: usize, code: u32, bytes: u8, advance: f32, size: f32, rgb: [3]f32, fake: Fake, at: Point) Error!void {
        const same = if (w.run) |r| r.font == index and r.size == size and std.mem.eql(f32, &r.rgb, &rgb) and std.meta.eql(r.fake, fake) and @abs(r.y - at.y) < 0.01 and @abs(at.x - r.next_x) < size * 4 else false;
        if (!same) {
            try w.endRun();
            // Bold faked by stroking the glyphs too, italic by slanting them 12 degrees:
            // MuPDF fakes them only when drawing a font, not in a page's content
            const stroke = if (fake.bold) size * 0.03 else 0;
            w.print("{d} {d} {d} rg {d} {d} {d} RG {d} w {d} Tr /TpzText{d} {d} Tf 1 0 {d} -1 {d} {d} Tm [", .{
                rgb[0], rgb[1],                                   rgb[2],
                rgb[0], rgb[1],                                   rgb[2],
                stroke, @as(u8, if (fake.bold) 2 else 0),         index,
                size,   @as(f32, if (fake.italic) 0.2126 else 0), at.x,
                at.y,
            }) catch return error.OutOfMemory;
            w.run = .{ .font = index, .size = size, .rgb = rgb, .fake = fake, .y = at.y, .next_x = at.x, .open = false };
        }
        const r = &w.run.?;
        // Moved from where the widths put it, in thousandths of an em, against the pen
        const shift = (at.x - r.next_x) / size * 1000;
        if (@abs(shift) > 0.5) {
            if (r.open) w.writeAll(">") catch return error.OutOfMemory;
            w.print(" {d:.1} ", .{-shift}) catch return error.OutOfMemory;
            r.open = false;
        }
        if (!r.open) w.writeAll("<") catch return error.OutOfMemory;
        r.open = true;
        var b = bytes;
        while (b > 0) {
            b -= 1;
            w.print("{x:0>2}", .{@as(u8, @truncate(code >> @intCast(b * 8)))}) catch return error.OutOfMemory;
        }
        r.next_x = at.x + advance * size;
    }

    fn endRun(w: *LineWriter) Error!void {
        const r = w.run orelse return;
        w.writeAll(if (r.open) "> ] TJ\n" else " ] TJ\n") catch return error.OutOfMemory;
        w.run = null;
    }

    /// Installed font `font`, with only the glyphs drawn from it, as a Type0 font whose
    /// codes are still its glyphs
    fn embedInstalled(w: *LineWriter, font: *mc.fz_font) Error!*Obj {
        const edit = w.edit;
        const s = for (w.styles.items) |*s| {
            if (s.installed) |*i| if (i.font == font) break s;
        } else unreachable;
        const inst = &s.installed.?;
        if (try w.addSubset(inst)) |obj| {
            errdefer mc.pdf_drop_obj(edit.fz, obj);
            // The subset keeps glyph numbers but no cmap, which MuPDF reads characters from
            try w.putToUnicode(obj, inst.gids.items, inst.chars.items);
            return obj;
        }
        // Whole, then, with all its characters, which MuPDF reads from its cmap. MuPDF adds
        // a font once, so later text in it shares this object.
        const obj = try edit.call(.pdf_add_cid_font, .{ edit.pdf, inst.font }) orelse return edit.fail("No font");
        errdefer mc.pdf_drop_obj(edit.fz, obj);
        if (s.origin == .file) if (w.added_whole) |list| try list.append(edit.allocator, s.origin.file);
        return obj;
    }

    /// `inst` with only the glyphs drawn from it, added to the document; null if MuPDF
    /// can't subset it
    fn addSubset(w: *LineWriter, inst: *const Installed) Error!?*Obj {
        const edit = w.edit;
        const sub = inst.subset(edit, inst.gids.items) orelse return null;
        defer mc.fz_drop_buffer(edit.fz, sub);
        const subset = try edit.call(.fz_new_font_from_buffer, .{ inst.name.ptr, sub, @as(c_int, 0), @as(c_int, 0) }) orelse return edit.fail("No font");
        defer mc.fz_drop_font(edit.fz, subset);
        return try edit.call(.pdf_add_cid_font, .{ edit.pdf, subset }) orelse return edit.fail("No font");
    }

    /// Give Type0 font `obj`, whose codes are glyphs, the characters `chars[i]` for glyphs
    /// `gids[i]`
    fn putToUnicode(w: *LineWriter, obj: *Obj, gids: []const c_int, chars: []const u21) Error!void {
        const edit = w.edit;
        var cmap: std.Io.Writer.Allocating = .init(edit.allocator);
        defer cmap.deinit();
        const out = &cmap.writer;
        out.writeAll(cmap_header) catch return error.OutOfMemory;
        // At most 100 to a section
        var i: usize = 0;
        while (i < gids.len) {
            const n = @min(100, gids.len - i);
            out.print("{d} beginbfchar\n", .{n}) catch return error.OutOfMemory;
            for (gids[i..][0..n], chars[i..][0..n]) |gid, char| {
                out.print("<{x:0>4}> <", .{@as(u16, @intCast(gid))}) catch return error.OutOfMemory;
                if (char <= 0xFFFF) {
                    out.print("{x:0>4}", .{@as(u16, @intCast(char))}) catch return error.OutOfMemory;
                } else {
                    const s = char - 0x10000;
                    out.print("{x:0>4}{x:0>4}", .{ @as(u16, @intCast(0xD800 + (s >> 10))), @as(u16, @intCast(0xDC00 + (s & 0x3FF))) }) catch return error.OutOfMemory;
                }
                out.writeAll(">\n") catch return error.OutOfMemory;
            }
            out.writeAll("endbfchar\n") catch return error.OutOfMemory;
            i += n;
        }
        out.writeAll(cmap_footer) catch return error.OutOfMemory;
        const stream = try edit.newStream(cmap.written());
        defer mc.pdf_drop_obj(edit.fz, stream);
        try edit.call(.pdf_dict_put, .{ obj, name("ToUnicode"), stream });
    }

    /// Draw it over the page
    fn stamp(w: *LineWriter, pv: PageView) Error!void {
        const edit = w.edit;
        const fz = edit.fz;
        const res = try edit.call(.pdf_new_dict, .{ edit.pdf, @as(c_int, 1) }) orelse return edit.fail("No object");
        defer mc.pdf_drop_obj(fz, res);
        const fonts = try edit.call(.pdf_new_dict, .{ edit.pdf, @as(c_int, @intCast(w.fonts.items.len)) }) orelse return edit.fail("No object");
        try edit.call(.pdf_dict_put_drop, .{ res, name("Font"), fonts });
        for (w.fonts.items, 0..) |*f, i| {
            if (f.obj == null) f.obj = try w.embedInstalled(f.font);
            var key_buf: [32]u8 = undefined;
            const key = std.fmt.bufPrintSentinel(&key_buf, "TpzText{d}", .{i}, 0) catch unreachable;
            try edit.call(.pdf_dict_puts, .{ fonts, key.ptr, f.obj.? });
        }
        const ops = w.ops.written();
        const buf = try edit.call(.fz_new_buffer_from_copied_data, .{ ops.ptr, ops.len });
        defer mc.fz_drop_buffer(fz, buf);
        try edit.stampForm(pv, res, buf);
    }
};

pub fn redactNow(self: Edit, page_index: usize, spec: AnnotSpec) Error!void {
    try self.redact(page_index, try self.addAnnot(page_index, spec));
}

test "an installed CID-keyed CFF font is subset to the glyphs drawn, not those of their numbers as CIDs" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    const ctx = mupdf.Ctx.init(io, 0) orelse return error.NoContext;
    defer ctx.deinit();
    const fz = mupdf.context(ctx);
    const edit: Edit = .{ .fz = fz, .pdf = undefined, .allocator = alloc, .now = 0, .author = "" };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "cid-keyed.otf", .data = @embedFile("cid-keyed.otf") });
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir = path_buf[0..try tmp.dir.realPath(io, &path_buf)];
    const path = try std.fmt.allocPrintSentinel(alloc, "{s}/cid-keyed.otf", .{dir}, 0);
    defer alloc.free(path);
    // Noto Sans CJK JP cut to A to z: n is glyph 40 but CID 79, and CID 40 is G, glyph 7.
    // n is one of the letters MuPDF 1.28 can subset.
    var inst = try LineWriter.Installed.open(edit, path.ptr, 0, null) orelse return error.TestUnexpectedResult;
    defer inst.deinit(fz, alloc);
    var n = try mupdf.call(fz, .fz_encode_character, .{ inst.font, @as(c_int, 'n') });
    const g = try mupdf.call(fz, .fz_encode_character, .{ inst.font, @as(c_int, 'G') });
    try std.testing.expectEqual(@as(c_int, 40), n);
    try std.testing.expectEqual(@as(c_int, 7), g);

    const sub = inst.subset(edit, (&n)[0..1]) orelse return error.TestUnexpectedResult;
    defer mc.fz_drop_buffer(fz, sub);
    const subset = try mupdf.call(fz, .fz_new_font_from_buffer, .{ null, sub, @as(c_int, 0), @as(c_int, 0) }) orelse return error.TestUnexpectedResult;
    defer mc.fz_drop_font(fz, subset);
    try std.testing.expect(try outlined(fz, subset, n));
    try std.testing.expect(!try outlined(fz, subset, g));
}

/// Whether glyph `gid` of `font` draws anything, from its outline: MuPDF bounds some
/// fonts' glyphs by the font's box
fn outlined(fz: *mc.fz_context, font: *mc.fz_font, gid: c_int) mupdf.Error!bool {
    const path = try mupdf.call(fz, .fz_outline_glyph, .{ font, gid, mc.fz_identity }) orelse return false;
    defer mc.fz_drop_path(fz, path);
    const Count = struct {
        fn point(_: ?*mc.fz_context, arg: ?*anyopaque, _: f32, _: f32) callconv(.c) void {
            const n: *usize = @ptrCast(@alignCast(arg));
            n.* += 1;
        }
        fn curve(_: ?*mc.fz_context, arg: ?*anyopaque, _: f32, _: f32, _: f32, _: f32, _: f32, _: f32) callconv(.c) void {
            const n: *usize = @ptrCast(@alignCast(arg));
            n.* += 1;
        }
        fn close(_: ?*mc.fz_context, _: ?*anyopaque) callconv(.c) void {}
    };
    const walker: mc.fz_path_walker = .{ .moveto = Count.point, .lineto = Count.point, .curveto = Count.curve, .closepath = Count.close, .quadto = null, .curvetov = null, .curvetoy = null, .rectto = null };
    var segments: usize = 0;
    try mupdf.call(fz, .fz_walk_path, .{ path, &walker, @as(?*anyopaque, &segments) });
    return segments > 1;
}
