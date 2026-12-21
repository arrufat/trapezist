//! Annotation CRUD, redaction, transform, clipboard, and link C API exports.

const std = @import("std");
const common = @import("common.zig");
const Document = common.Document;
const mupdf = common.mupdf;
const Status = common.Status;
const Rect = common.Rect;
const Point = common.Point;
const BlockBuilder = common.BlockBuilder;
const allocator = common.allocator;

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

pub fn widgetCode(w: Document.WidgetType) i32 {
    return switch (w) {
        .none => 0,
        .text => 1,
        .checkbox => 2,
        .radiobutton => 3,
        .other => 4,
        .choice => 5,
        .signature => 6,
        .signed => 7,
    };
}

// TPZ_ANNOT_* constants mirror MuPDF's pdf_annot_type values.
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

pub export fn tpz_page_annots(doc: *Document, page: i32, out: *?[*]Annot, count: *i32) Status {
    out.* = null;
    count.* = 0;
    const i = common.pageIndex(doc, page) orelse return .out_of_range;
    const annots = doc.getPageAnnots(i);
    if (annots.len == 0) return .ok;
    var builder: BlockBuilder(Annot) = .{};
    for (annots) |a| {
        builder.addOptStr(a.contents);
        builder.addOptStr(a.author);
    }
    var block = builder.build(annots.len) orelse return .out_of_memory;
    for (annots, block.items) |a, *item| {
        item.* = .{
            .id = a.obj_num,
            .type = @backingInt(a.annot_type),
            .widget = widgetCode(a.widget_type),
            .readonly = a.is_readonly,
            .has_color = a.has_color,
            .rect = a.rect,
            .color = a.color,
            .border_width = a.border_width,
            .font_size = a.font_size,
            .contents = block.optString(a.contents),
            .author = block.optString(a.author),
            .modified = a.modified,
            .in_reply_to = a.in_reply_to,
            .font = @backingInt(Document.FreeTextFont.of(std.mem.sliceTo(&a.font_name, 0))),
        };
    }
    out.* = block.items.ptr;
    count.* = @intCast(annots.len);
    return .ok;
}

pub export fn tpz_set_annot_author(name: ?[*:0]const u8) void {
    Document.setAnnotAuthor(if (name) |n| std.mem.span(n) else "");
}

pub export fn tpz_add_text_markup(doc: *Document, page: i32, kind: i32, rects: ?[*]const Rect, count: i32, rgb: *const [3]f32, id: *i32) Status {
    id.* = 0;
    const i = common.pageIndex(doc, page) orelse return .out_of_range;
    const k = std.enums.fromInt(Document.Markup, kind) orelse return .invalid_argument;
    const many = common.rectList(rects, count) orelse return .invalid_argument;
    id.* = doc.addTextMarkup(i, k, many, rgb.*) catch |e| return common.editFailed(e);
    return .ok;
}

pub export fn tpz_remark(doc: *Document, page: i32, id: *i32, kind: i32, rgb: *const [3]f32) Status {
    const i = common.pageIndex(doc, page) orelse return .out_of_range;
    const k = std.enums.fromInt(Document.Markup, kind) orelse return .invalid_argument;
    id.* = doc.remark(i, id.*, k, rgb.*, false) catch |e| return common.editFailed(e);
    return .ok;
}

pub export fn tpz_delete_annot(doc: *Document, page: i32, id: i32) Status {
    const i = common.pageIndex(doc, page) orelse return .out_of_range;
    doc.deleteAnnot(i, id, false) catch |e| return common.editFailed(e);
    return .ok;
}

pub export fn tpz_add_ink(doc: *Document, page: i32, stroke_counts: ?[*]const i32, strokes: i32, points: ?[*]const f32, point_count: i32, width: f32, rgb: *const [3]f32, opacity: f32, id: *i32) Status {
    id.* = 0;
    const i = common.pageIndex(doc, page) orelse return .out_of_range;
    if (strokes <= 0 or point_count <= 0) return .invalid_argument;
    const counts = (stroke_counts orelse return .invalid_argument)[0..@intCast(strokes)];
    var total: i64 = 0;
    for (counts) |n| {
        if (n <= 0) return .invalid_argument;
        total += n;
    }
    if (total != point_count) return .invalid_argument;
    const xy: [*]const Point = @ptrCast(points orelse return .invalid_argument);
    id.* = doc.addInk(i, @ptrCast(counts), xy[0..@intCast(point_count)], width, rgb.*, opacity) catch |e| return common.editFailed(e);
    return .ok;
}

pub export fn tpz_set_annot_style(doc: *Document, page: i32, id: i32, rgb: ?*const [3]f32, border_width: f32) Status {
    const i = common.pageIndex(doc, page) orelse return .out_of_range;
    if (rgb == null and !(border_width > 0)) return .invalid_argument;
    doc.setAnnotStyle(i, id, if (rgb) |c| c.* else null, if (border_width > 0) border_width else null, false) catch |e| return common.editFailed(e);
    return .ok;
}

pub export fn tpz_add_note(doc: *Document, page: i32, x: f32, y: f32, rgb: *const [3]f32, text: [*:0]const u8, id: *i32) Status {
    id.* = 0;
    const i = common.pageIndex(doc, page) orelse return .out_of_range;
    id.* = doc.addNote(i, x, y, rgb.*, std.mem.span(text)) catch |e| return common.editFailed(e);
    return .ok;
}

pub export fn tpz_set_annot_contents(doc: *Document, page: i32, id: i32, text: [*:0]const u8) Status {
    const i = common.pageIndex(doc, page) orelse return .out_of_range;
    doc.setAnnotContents(i, id, std.mem.span(text), false) catch |e| return common.editFailed(e);
    return .ok;
}

pub export fn tpz_add_reply(doc: *Document, page: i32, parent: i32, text: [*:0]const u8, id: *i32) Status {
    id.* = 0;
    const i = common.pageIndex(doc, page) orelse return .out_of_range;
    id.* = doc.addReply(i, parent, std.mem.span(text), false) catch |e| return common.editFailed(e);
    return .ok;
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
    const name = common.freeTextFont(font) orelse return .invalid_argument;
    if (!common.validFontSize(font_size)) return .invalid_argument;
    const i = common.pageIndex(doc, page) orelse return .out_of_range;
    const t = std.mem.span(text);
    const box = doc.fitFreeTextOnPage(i, t, x, y, name, font_size);
    id.* = doc.addFreeText(i, box, t, name, font_size, rgb.*) catch |e| return common.editFailed(e);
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
    const name = common.freeTextFont(font) orelse return .invalid_argument;
    if (!common.validFontSize(font_size)) return .invalid_argument;
    const i = common.pageIndex(doc, page) orelse return .out_of_range;
    doc.refitFreeText(i, id, std.mem.span(text), name, font_size, rgb.*) catch |e| return common.editFailed(e);
    return .ok;
}

fn inkOf(rgb: ?*const [3]f32) ?[3]u8 {
    const c = rgb orelse return null;
    var out: [3]u8 = undefined;
    for (&out, c) |*to, v| to.* = @intFromFloat(@round(std.math.clamp(v, 0, 1) * 255));
    return out;
}

pub export fn tpz_add_signature(doc: *Document, page: i32, path: [*:0]const u8, x: f32, y: f32, max_w: f32, max_h: f32, ink: ?*const [3]f32, id: *i32) Status {
    id.* = 0;
    const i = common.pageIndex(doc, page) orelse return .out_of_range;
    if (!(max_w > 0 and max_h > 0)) return .invalid_argument;
    id.* = doc.addSignature(i, std.mem.span(path), x, y, max_w, max_h, inkOf(ink)) catch |e| return common.editFailed(e);
    return .ok;
}

pub export fn tpz_add_signature_memory(doc: *Document, page: i32, data: [*]const u8, len: usize, x: f32, y: f32, max_w: f32, max_h: f32, ink: ?*const [3]f32, id: *i32) Status {
    id.* = 0;
    const i = common.pageIndex(doc, page) orelse return .out_of_range;
    if (!(max_w > 0 and max_h > 0) or len == 0) return .invalid_argument;
    id.* = doc.addSignatureData(i, data[0..len], x, y, max_w, max_h, inkOf(ink)) catch |e| return common.editFailed(e);
    return .ok;
}

pub export fn tpz_add_image_stamp_memory(doc: *Document, page: i32, data: [*]const u8, len: usize, x: f32, y: f32, max_w: f32, max_h: f32, id: *i32) Status {
    id.* = 0;
    const i = common.pageIndex(doc, page) orelse return .out_of_range;
    if (!(max_w > 0 and max_h > 0) or len == 0) return .invalid_argument;
    id.* = doc.addImageStampData(i, data[0..len], x, y, max_w, max_h) catch |e| return common.editFailed(e);
    return .ok;
}

pub export fn tpz_set_stamp_image_memory(doc: *Document, page: i32, id: i32, data: ?[*]const u8, len: usize) Status {
    const i = common.pageIndex(doc, page) orelse return .out_of_range;
    const d = data orelse return .invalid_argument;
    if (len == 0) return .invalid_argument;
    doc.setStampImageData(i, id, d[0..len]) catch |e| return common.editFailed(e);
    return .ok;
}

pub export fn tpz_add_shape(doc: *Document, page: i32, shape: i32, ax: f32, ay: f32, bx: f32, by: f32, rgb: *const [3]f32, width: f32, id: *i32) Status {
    id.* = 0;
    const i = common.pageIndex(doc, page) orelse return .out_of_range;
    const kind = std.enums.fromInt(Document.Shape, shape) orelse return .invalid_argument;
    if (kind == .polygon) return .invalid_argument;
    if (!(width > 0)) return .invalid_argument;
    id.* = doc.addShape(i, kind, .{ .x = ax, .y = ay }, .{ .x = bx, .y = by }, rgb.*, width) catch |e| return common.editFailed(e);
    return .ok;
}

pub export fn tpz_add_polygon(doc: *Document, page: i32, points: ?[*]const f32, point_count: i32, rgb: *const [3]f32, width: f32, id: *i32) Status {
    id.* = 0;
    const i = common.pageIndex(doc, page) orelse return .out_of_range;
    if (point_count < 3 or !(width > 0)) return .invalid_argument;
    const xy: [*]const Point = @ptrCast(points orelse return .invalid_argument);
    id.* = doc.addPolygon(i, xy[0..@intCast(point_count)], rgb.*, width) catch |e| return common.editFailed(e);
    return .ok;
}

pub export fn tpz_add_caret(doc: *Document, page: i32, x0: f32, y0: f32, x1: f32, y1: f32, rgb: *const [3]f32, text: ?[*:0]const u8, id: *i32) Status {
    id.* = 0;
    const i = common.pageIndex(doc, page) orelse return .out_of_range;
    const r: Rect = .{ .x0 = @min(x0, x1), .y0 = @min(y0, y1), .x1 = @max(x0, x1), .y1 = @max(y0, y1) };
    id.* = doc.addCaretWithText(i, r, rgb.*, common.optSpan(text)) catch |e| return common.editFailed(e);
    return .ok;
}

pub export fn tpz_add_redaction_ex(doc: *Document, page: i32, rects: ?[*]const Rect, count: i32, rgb: ?*const [3]f32, text: ?[*:0]const u8, repeat: bool, id: *i32) Status {
    id.* = 0;
    const i = common.pageIndex(doc, page) orelse return .out_of_range;
    const many = common.rectList(rects, count) orelse return .invalid_argument;
    const opts: Document.Redaction = .{
        .fill = if (rgb) |c| c.* else null,
        .text = if (text) |t| std.mem.span(t) else "",
        .repeat = repeat,
    };
    id.* = doc.addRedaction(i, many, opts) catch |e| return common.editFailed(e);
    return .ok;
}

pub export fn tpz_set_overlay_text(doc: *Document, page: i32, id: i32, text: ?[*:0]const u8) Status {
    const i = common.pageIndex(doc, page) orelse return .out_of_range;
    const t: [:0]const u8 = if (text) |s| std.mem.span(s) else "";
    doc.setOverlayText(i, id, t, false) catch |e| return common.editFailed(e);
    return .ok;
}

pub export fn tpz_overlay_text(doc: *Document, page: i32, id: i32, out: *?[*:0]u8) Status {
    out.* = null;
    const i = common.pageIndex(doc, page) orelse return .out_of_range;
    var buf: [1024]u8 = undefined;
    const text = doc.overlayText(i, id, &buf) orelse return .ok;
    out.* = common.dupeCString(text) orelse return .out_of_memory;
    return .ok;
}

pub export fn tpz_set_overlay_repeat(doc: *Document, page: i32, id: i32, repeat: bool) Status {
    const i = common.pageIndex(doc, page) orelse return .out_of_range;
    doc.setOverlayRepeat(i, id, repeat, false) catch |e| return common.editFailed(e);
    return .ok;
}

pub export fn tpz_overlay_repeats(doc: *Document, page: i32, id: i32) bool {
    const i = common.pageIndex(doc, page) orelse return false;
    return doc.overlayRepeats(i, id);
}

pub export fn tpz_has_redactions(doc: *Document) bool {
    return doc.isPdf() and doc.hasRedactions();
}

pub export fn tpz_apply_redactions(doc: *Document, pages: *i32) Status {
    pages.* = 0;
    pages.* = @intCast(doc.applyRedactions() catch |e| return common.editFailed(e));
    return .ok;
}

pub export fn tpz_transform_annot(doc: *Document, page: i32, id: i32, m: *const [6]f32, border_scale: f32) Status {
    const i = common.pageIndex(doc, page) orelse return .out_of_range;
    if (!(border_scale > 0)) return .invalid_argument;
    const matrix: mupdf.Matrix = .{ .a = m[0], .b = m[1], .c = m[2], .d = m[3], .e = m[4], .f = m[5] };
    doc.transformAnnot(i, id, matrix, border_scale, false) catch |e| return common.editFailed(e);
    return .ok;
}

pub export fn tpz_copy_annot(doc: *Document, page: i32, id: i32, out: *?[*]u8, len: *usize) Status {
    out.* = null;
    len.* = 0;
    const i = common.pageIndex(doc, page) orelse return .out_of_range;
    const clip = doc.copyAnnot(allocator, i, id) catch |e| return common.failed(e, .read_failed);
    common.setBytesOut(clip, out, len);
    return .ok;
}

pub export fn tpz_paste_annot(doc: *Document, page: i32, data: ?[*]const u8, len: usize, has_pos: bool, x: f32, y: f32, id: *i32) Status {
    id.* = 0;
    const i = common.pageIndex(doc, page) orelse return .out_of_range;
    const d = data orelse return .invalid_argument;
    if (len == 0) return .invalid_argument;
    const at: ?Point = if (has_pos) .{ .x = x, .y = y } else null;
    id.* = doc.pasteAnnot(i, d[0..len], at) catch |e| return common.editFailed(e);
    return .ok;
}

pub export fn tpz_add_links(doc: *Document, page: i32, rects: ?[*]const Rect, count: i32, uri: ?[*:0]const u8) Status {
    const i = common.pageIndex(doc, page) orelse return .out_of_range;
    const many = common.rectList(rects, count) orelse return .invalid_argument;
    const u = std.mem.span(uri orelse return .invalid_argument);
    if (u.len == 0) return .invalid_argument;
    const copy = allocator.dupeSentinel(u8, u, 0) catch return .out_of_memory;
    defer allocator.free(copy);
    doc.addLinks(i, many, .{ .external = copy }) catch |e| return common.editFailed(e);
    return .ok;
}
