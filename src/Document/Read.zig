//! What is read of a document: its pages' drawing and annotations, with the document
//! locked by the caller. Each MuPDF call that may throw goes through the shim, under
//! fz_try, failing with error.MuPdf.

const std = @import("std");
const Allocator = std.mem.Allocator;
const mc = @import("mupdf_c");
const mupdf = @import("mupdf");
const Document = @import("../Document.zig");
const Read = @This();

pub const Error = mupdf.Error || Allocator.Error;

fz: *mc.fz_context,
doc: *mc.fz_document,
/// The document's PDF, if it is one
pdf: ?*mc.pdf_document,

fn call(self: Read, comptime f: @TypeOf(.enum_literal), args: anytype) mupdf.Error!mupdf.Result(f, @TypeOf(args)) {
    return mupdf.call(self.fz, f, args);
}

fn needPdf(self: Read) mupdf.Error!*mc.pdf_document {
    return self.pdf orelse mupdf.fail(self.fz, "not a PDF document");
}

// ---- Drawing ----

/// What `drawPage` records a page's drawing into
pub const Recording = enum { display_list, text };

fn Recorded(comptime kind: Recording) type {
    return switch (kind) {
        .display_list => *mc.fz_display_list,
        .text => *mc.fz_stext_page,
    };
}

/// What page `index` draws, recorded as `kind`: a PDF's annotations among its form fields
/// as it lists them, and replies, shown with what they answer, left out
fn drawPage(self: Read, index: usize, comptime kind: Recording) mupdf.Error!Recorded(kind) {
    const fz = self.fz;
    const page = try self.call(.fz_load_page, .{ self.doc, @as(c_int, @intCast(index)) }) orelse return mupdf.fail(fz, "no such page");
    defer mc.fz_drop_page(fz, page);
    const bounds = try self.call(.fz_bound_page, .{page});
    const result: Recorded(kind), const dev = switch (kind) {
        .display_list => blk: {
            const list = try self.call(.fz_new_display_list, .{bounds}) orelse return mupdf.fail(fz, "out of memory");
            errdefer mc.fz_drop_display_list(fz, list);
            break :blk .{ list, try self.call(.fz_new_list_device, .{list}) orelse return mupdf.fail(fz, "out of memory") };
        },
        .text => blk: {
            const text = try self.call(.fz_new_stext_page, .{bounds}) orelse return mupdf.fail(fz, "out of memory");
            errdefer mc.fz_drop_stext_page(fz, text);
            break :blk .{ text, try self.call(.fz_new_stext_device, .{ text, null }) orelse return mupdf.fail(fz, "out of memory") };
        },
    };
    errdefer switch (kind) {
        .display_list => mc.fz_drop_display_list(fz, result),
        .text => mc.fz_drop_stext_page(fz, result),
    };
    defer mc.fz_drop_device(fz, dev);
    if (mc.pdf_page_from_fz_page(fz, page)) |pdf_page| {
        try self.call(.pdf_run_page_contents, .{ pdf_page, dev, mc.fz_identity, null });
        var annots: mupdf.AnnotsInOrder = try .init(fz, pdf_page);
        while (try annots.next()) |item| {
            if (!item.is_widget and try self.isReplyNote(item.annot)) continue;
            try self.call(.pdf_run_annot, .{ item.annot, dev, mc.fz_identity, null });
        }
    } else {
        try self.call(.fz_run_page, .{ page, dev, mc.fz_identity, null });
    }
    try self.call(.fz_close_device, .{dev});
    return result;
}

/// What page `index` draws, as a display list
pub fn displayList(self: Read, index: usize) mupdf.Error!*mc.fz_display_list {
    return self.drawPage(index, .display_list);
}

/// The text of page `index`, without its images, read straight from the page: for a
/// search, which needs no display list
pub fn pageText(self: Read, index: usize) mupdf.Error!*mc.fz_stext_page {
    return self.drawPage(index, .text);
}

/// The display list of annotation `obj_num` of page `index` alone, as the page draws it
pub fn drawAnnot(self: Read, index: usize, obj_num: i32) mupdf.Error!*mc.fz_display_list {
    const page = try self.loadPage(index);
    defer mc.pdf_drop_page(self.fz, page);
    const annot = mupdf.findAnnot(self.fz, page, obj_num) orelse return mupdf.fail(self.fz, "annotation not found");
    return try self.call(.pdf_new_display_list_from_annot, .{annot}) orelse mupdf.fail(self.fz, "out of memory");
}

pub fn loadPage(self: Read, index: usize) mupdf.Error!*mc.pdf_page {
    return try self.call(.pdf_load_page, .{ try self.needPdf(), @as(c_int, @intCast(index)) }) orelse mupdf.fail(self.fz, "no such page");
}

// ---- Annotations ----

/// The object number of the annotation `annot` answers; 0 if none
fn replyParent(self: Read, annot: *mc.pdf_annot) mupdf.Error!i32 {
    return mc.pdf_to_num(self.fz, try mupdf.get(self.fz, mc.pdf_annot_obj(self.fz, annot), "IRT"));
}

/// A reply is a note shown with what it answers, as Acrobat shows it, not an icon of its own
fn isReplyNote(self: Read, annot: *mc.pdf_annot) mupdf.Error!bool {
    return try self.call(.pdf_annot_type, .{annot}) == mc.PDF_ANNOT_TEXT and try self.replyParent(annot) > 0;
}

/// The annotations and form widgets of page `index`, as it lists them, links and popups
/// left out; none if the document is no PDF. Free with `Document.freePageAnnots`.
pub fn pageAnnots(self: Read, allocator: Allocator, index: usize) Error![]Document.PageAnnot {
    if (self.pdf == null) return &.{};
    const page = try self.loadPage(index);
    defer mc.pdf_drop_page(self.fz, page);
    var list: std.ArrayList(Document.PageAnnot) = .empty;
    errdefer {
        for (list.items) |a| {
            if (a.contents) |s| allocator.free(s);
            if (a.author) |s| allocator.free(s);
        }
        list.deinit(allocator);
    }
    var annots: mupdf.AnnotsInOrder = try .init(self.fz, page);
    while (try annots.next()) |item| {
        if (mc.pdf_to_num(self.fz, mc.pdf_annot_obj(self.fz, item.annot)) <= 0) continue;
        const kind = if (item.is_widget) mc.PDF_ANNOT_WIDGET else try self.call(.pdf_annot_type, .{item.annot});
        if (kind == mc.PDF_ANNOT_LINK or kind == mc.PDF_ANNOT_POPUP) continue;
        try list.ensureUnusedCapacity(allocator, 1);
        list.appendAssumeCapacity(try self.pageAnnot(allocator, item.annot, kind));
    }
    return list.toOwnedSlice(allocator);
}

fn pageAnnot(self: Read, allocator: Allocator, a: *mc.pdf_annot, kind: mc.enum_pdf_annot_type) Error!Document.PageAnnot {
    const fz = self.fz;
    const widget = kind == mc.PDF_ANNOT_WIDGET;
    var info: Document.PageAnnot = .{
        .obj_num = mc.pdf_to_num(fz, mc.pdf_annot_obj(fz, a)),
        .annot_type = @fromBackingInt(@intCast(kind)),
        .widget_type = .none,
        .is_readonly = false,
        .rect = rect: {
            const r = try self.call(.pdf_bound_annot, .{a});
            break :rect .{ .x0 = r.x0, .y0 = r.y0, .x1 = r.x1, .y1 = r.y1 };
        },
        .color = @splat(0),
        .font_size = Document.default_font_size,
        .contents = null,
    };
    var n: c_int = 0;
    var color: [4]f32 = @splat(0);
    try self.call(.pdf_annot_color, .{ a, &n, &color });
    info.color = try self.rgb(n, color);
    info.has_color = n > 0;

    var font: [*c]const u8 = null;
    if (kind == mc.PDF_ANNOT_FREE_TEXT and try self.call(.pdf_annot_has_default_appearance, .{a}) != 0) {
        var size: f32 = 0;
        try self.call(.pdf_annot_default_appearance, .{ a, &font, &size, &n, &color });
        if (size > 1) info.font_size = size;
        info.color = try self.rgb(n, color);
    }
    const font_name = if (font != null and font[0] != 0) std.mem.span(font) else Document.default_font;
    const len = @min(font_name.len, info.font_name.len - 1);
    @memcpy(info.font_name[0..len], font_name[0..len]);

    switch (kind) {
        mc.PDF_ANNOT_INK, mc.PDF_ANNOT_LINE, mc.PDF_ANNOT_SQUARE, mc.PDF_ANNOT_CIRCLE, mc.PDF_ANNOT_POLYGON, mc.PDF_ANNOT_POLY_LINE => {
            info.border_width = try self.call(.pdf_annot_border_width, .{a});
        },
        else => {},
    }

    if (widget) {
        info.widget_type = switch (try self.call(.pdf_widget_type, .{a})) {
            mc.PDF_WIDGET_TYPE_TEXT => .text,
            mc.PDF_WIDGET_TYPE_CHECKBOX => .checkbox,
            mc.PDF_WIDGET_TYPE_RADIOBUTTON => .radiobutton,
            else => .other,
        };
        info.is_readonly = try self.call(.pdf_widget_is_readonly, .{a}) != 0;
    } else {
        info.in_reply_to = try self.replyParent(a);
        // A date it can't read is no date
        info.modified = self.call(.pdf_annot_modification_date, .{a}) catch 0;
        if (info.modified <= 0) info.modified = self.call(.pdf_annot_creation_date, .{a}) catch 0;
        info.modified = @max(0, info.modified);
    }

    const text = if (widget) try self.call(.pdf_annot_field_value, .{a}) else try self.call(.pdf_annot_contents, .{a});
    info.contents = try dupeNonEmpty(allocator, text);
    errdefer if (info.contents) |s| allocator.free(s);
    if (!widget and try self.call(.pdf_annot_has_author, .{a}) != 0) {
        info.author = try dupeNonEmpty(allocator, try self.call(.pdf_annot_author, .{a}));
    }
    return info;
}

/// An annotation's color, of `n` components (none, gray, RGB or CMYK), as RGB
fn rgb(self: Read, n: c_int, color: [4]f32) mupdf.Error![3]f32 {
    var out: [3]f32 = @splat(0);
    switch (n) {
        3 => out = color[0..3].*,
        1, 4 => {
            const cs = if (n == 1) mc.fz_device_gray(self.fz) else mc.fz_device_cmyk(self.fz);
            try self.call(.fz_convert_color, .{ cs, &color, mc.fz_device_rgb(self.fz), &out, null, mc.fz_default_color_params });
        },
        else => {},
    }
    return out;
}

fn dupeNonEmpty(allocator: Allocator, s: [*c]const u8) Allocator.Error!?[:0]u8 {
    if (s == null or s[0] == 0) return null;
    return try allocator.dupeSentinel(u8, std.mem.span(s), 0);
}

/// The page text each text markup of page `index` marks, its lines and any tabs run
/// together; markups over no text left out. Free with `Document.freeMarkedTexts`.
pub fn markedTexts(self: Read, allocator: Allocator, index: usize) Error![]Document.MarkedText {
    const fz = self.fz;
    if (self.pdf == null) return &.{};
    const page = try self.loadPage(index);
    defer mc.pdf_drop_page(fz, page);
    var stext: ?*mc.fz_stext_page = null;
    defer if (stext) |st| mc.fz_drop_stext_page(fz, st);
    var list: std.ArrayList(Document.MarkedText) = .empty;
    errdefer Document.freeMarkedTexts(allocator, list.items);
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(allocator);

    var a = mc.pdf_first_annot(fz, page);
    while (a) |annot| : (a = mc.pdf_next_annot(fz, annot)) {
        switch (try self.call(.pdf_annot_type, .{annot})) {
            mc.PDF_ANNOT_HIGHLIGHT, mc.PDF_ANNOT_UNDERLINE, mc.PDF_ANNOT_STRIKE_OUT, mc.PDF_ANNOT_SQUIGGLY => {},
            else => continue,
        }
        const st = stext orelse blk: {
            stext = try self.call(.fz_new_stext_page_from_page, .{ @as(*mc.fz_page, @ptrCast(page)), null });
            break :blk stext orelse continue;
        };
        text.clearRetainingCapacity();
        const quads: usize = @intCast(try self.call(.pdf_annot_quad_point_count, .{annot}));
        for (0..quads) |i| {
            const q = try self.call(.pdf_annot_quad_point, .{ annot, @as(c_int, @intCast(i)) });
            const line = try self.call(.fz_copy_rectangle, .{ st, mc.fz_rect_from_quad(q), @as(c_int, 0) }) orelse continue;
            defer mc.fz_free(fz, line);
            const s = std.mem.span(line);
            if (s.len == 0) continue;
            if (text.items.len > 0) try text.append(allocator, ' ');
            try text.appendSlice(allocator, s);
        }
        if (text.items.len == 0) continue;
        for (text.items) |*ch| switch (ch.*) {
            '\n', '\r', '\t' => ch.* = ' ',
            else => {},
        };
        try list.ensureUnusedCapacity(allocator, 1);
        list.appendAssumeCapacity(.{
            .obj_num = mc.pdf_to_num(fz, mc.pdf_annot_obj(fz, annot)),
            .text = try allocator.dupeSentinel(u8, text.items, 0),
        });
    }
    return list.toOwnedSlice(allocator);
}

/// Whether any page has an area marked for redaction
pub fn hasRedactions(self: Read) mupdf.Error!bool {
    const fz = self.fz;
    const pdf = self.pdf orelse return false;
    const pages: usize = @intCast(try self.call(.pdf_count_pages, .{pdf}));
    for (0..pages) |p| {
        const page = try self.call(.pdf_lookup_page_obj, .{ pdf, @as(c_int, @intCast(p)) });
        const annots = try mupdf.get(fz, page, "Annots");
        for (0..try mupdf.arrayLen(fz, annots)) |i| {
            if (try mupdf.isName(fz, try mupdf.get(fz, try mupdf.arrayGet(fz, annots, i), "Subtype"), "Redact")) return true;
        }
    }
    return false;
}
