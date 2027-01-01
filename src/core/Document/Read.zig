//! Reading pages, annotations and metadata; the caller holds the document lock.
//! Throwing MuPDF calls go through the shim and fail with error.MuPdf.

const std = @import("std");
const Allocator = std.mem.Allocator;
const mc = @import("mupdf_c");
const mupdf = @import("../mupdf.zig");
const Document = @import("../Document.zig");
const geometry = @import("../geometry.zig");
const FormData = @import("FormData.zig");
const signing = @import("../signing.zig");
const Read = @This();

pub const Error = mupdf.Error || Allocator.Error;

fz: *mc.fz_context,
doc: *mc.fz_document,
pdf: ?*mc.pdf_document,

fn call(self: Read, comptime f: @TypeOf(.enum_literal), args: anytype) mupdf.Error!mupdf.Result(f, @TypeOf(args)) {
    return mupdf.call(self.fz, f, args);
}

fn needPdf(self: Read) mupdf.Error!*mc.pdf_document {
    return self.pdf orelse mupdf.fail(self.fz, "Not a PDF");
}

/// Each page's object and its /Annots, read without loading the pages
const PageObjs = struct {
    fz: *mc.fz_context,
    pdf: *mc.pdf_document,
    count: usize,
    index: usize = 0,

    const Page = struct {
        fz: *mc.fz_context,
        index: usize,
        obj: ?*mupdf.Obj,
        annots: ?*mupdf.Obj,
        /// Of `annots`
        len: usize,

        fn annot(page: Page, i: usize) mupdf.Error!?*mupdf.Obj {
            return mupdf.arrayGet(page.fz, page.annots, i);
        }
    };

    fn init(fz: *mc.fz_context, pdf: *mc.pdf_document) mupdf.Error!PageObjs {
        return .{ .fz = fz, .pdf = pdf, .count = @intCast(try mupdf.call(fz, .pdf_count_pages, .{pdf})) };
    }

    fn next(it: *PageObjs) mupdf.Error!?Page {
        if (it.index == it.count) return null;
        defer it.index += 1;
        const obj = try mupdf.call(it.fz, .pdf_lookup_page_obj, .{ it.pdf, @as(c_int, @intCast(it.index)) });
        const annots = try mupdf.get(it.fz, obj, "Annots");
        return .{ .fz = it.fz, .index = it.index, .obj = obj, .annots = annots, .len = try mupdf.arrayLen(it.fz, annots) };
    }
};

pub const Recording = enum { display_list, text };

/// The width of `text` in Helvetica at `size` points, as marks are drawn
pub fn markWidth(self: Read, text: [:0]const u8, size: f32) mupdf.Error!f32 {
    const font = try self.call(.fz_new_base14_font, .{"Helvetica"}) orelse return error.MuPdf;
    defer mc.fz_drop_font(self.fz, font);
    return mupdf.textWidth(self.fz, font, text, size);
}

fn Recorded(comptime kind: Recording) type {
    return switch (kind) {
        .display_list => *mc.fz_display_list,
        .text => *mc.fz_stext_page,
    };
}

/// Annotations drawn in widget list order; replies left out, as they show with their parent
fn drawPage(self: Read, index: usize, comptime kind: Recording, contents_only: bool) mupdf.Error!Recorded(kind) {
    const fz = self.fz;
    const page = try self.call(.fz_load_page, .{ self.doc, @as(c_int, @intCast(index)) }) orelse return mupdf.fail(fz, "No such page");
    defer mc.fz_drop_page(fz, page);
    const bounds = try self.call(.fz_bound_page, .{page});
    const result: Recorded(kind), const dev = switch (kind) {
        .display_list => blk: {
            const list = try self.call(.fz_new_display_list, .{bounds}) orelse return mupdf.fail(fz, "Out of memory");
            errdefer mc.fz_drop_display_list(fz, list);
            break :blk .{ list, try self.call(.fz_new_list_device, .{list}) orelse return mupdf.fail(fz, "Out of memory") };
        },
        .text => blk: {
            const text = try self.call(.fz_new_stext_page, .{bounds}) orelse return mupdf.fail(fz, "Out of memory");
            errdefer mc.fz_drop_stext_page(fz, text);
            break :blk .{ text, try self.call(.fz_new_stext_device, .{ text, null }) orelse return mupdf.fail(fz, "Out of memory") };
        },
    };
    errdefer switch (kind) {
        .display_list => mc.fz_drop_display_list(fz, result),
        .text => mc.fz_drop_stext_page(fz, result),
    };
    defer mc.fz_drop_device(fz, dev);
    if (mc.pdf_page_from_fz_page(fz, page)) |pdf_page| {
        try self.call(.pdf_run_page_contents, .{ pdf_page, dev, mc.fz_identity, null });
        if (!contents_only) {
            var annots: mupdf.AnnotsInOrder = try .init(fz, pdf_page);
            while (try annots.next()) |item| {
                if (!item.is_widget and try self.isReplyNote(item.annot)) continue;
                try self.call(.pdf_run_annot, .{ item.annot, dev, mc.fz_identity, null });
            }
        }
    } else {
        try self.call(.fz_run_page, .{ page, dev, mc.fz_identity, null });
    }
    try self.call(.fz_close_device, .{dev});
    return result;
}

pub fn displayList(self: Read, index: usize) mupdf.Error!*mc.fz_display_list {
    return self.drawPage(index, .display_list, false);
}

/// Display list of the page's contents without annotations or form fields
pub fn contentsDisplayList(self: Read, index: usize) mupdf.Error!*mc.fz_display_list {
    return self.drawPage(index, .display_list, true);
}

/// Page text without images, read without a display list, for search
pub fn pageText(self: Read, index: usize) mupdf.Error!*mc.fz_stext_page {
    return self.drawPage(index, .text, false);
}

/// Display list of one annotation alone
pub fn drawAnnot(self: Read, index: usize, obj_num: i32) mupdf.Error!*mc.fz_display_list {
    const page = try self.loadPage(index);
    defer mc.pdf_drop_page(self.fz, page);
    const annot = mupdf.findAnnot(self.fz, page, obj_num) orelse return mupdf.fail(self.fz, "Annotation not found");
    return try self.call(.pdf_new_display_list_from_annot, .{annot}) orelse mupdf.fail(self.fz, "Out of memory");
}

pub fn loadPage(self: Read, index: usize) mupdf.Error!*mc.pdf_page {
    return try self.call(.pdf_load_page, .{ try self.needPdf(), @as(c_int, @intCast(index)) }) orelse mupdf.fail(self.fz, "No such page");
}

fn replyParent(self: Read, annot: *mc.pdf_annot) mupdf.Error!i32 {
    return mc.pdf_to_num(self.fz, try mupdf.get(self.fz, mc.pdf_annot_obj(self.fz, annot), "IRT"));
}

/// Replies show with their parent, as in Acrobat, not as icons of their own
fn isReplyNote(self: Read, annot: *mc.pdf_annot) mupdf.Error!bool {
    return try self.call(.pdf_annot_type, .{annot}) == mc.PDF_ANNOT_TEXT and try self.replyParent(annot) > 0;
}

/// Annotations and widgets in page order, without links and popups; empty if not a
/// PDF. Free with `Document.freePageAnnots`.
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
    // A Redact mark's is what fills it once applied, black by default
    if (kind == mc.PDF_ANNOT_REDACT) {
        info.color = try mupdf.redactFill(self.fz, a) orelse @splat(0);
        info.has_color = true;
    } else {
        try self.call(.pdf_annot_color, .{ a, &n, &color });
        info.color = try mupdf.toRgb(self.fz, n, color);
        info.has_color = n > 0;
    }

    var font: [*c]const u8 = null;
    if (kind == mc.PDF_ANNOT_FREE_TEXT and try self.call(.pdf_annot_has_default_appearance, .{a}) != 0) {
        var size: f32 = 0;
        try self.call(.pdf_annot_default_appearance, .{ a, &font, &size, &n, &color });
        if (size > 1) info.font_size = size;
        // Its text's color: free text has no other
        info.color = try mupdf.toRgb(self.fz, n, color);
        info.has_color = n > 0;
    } else if (kind == mc.PDF_ANNOT_WIDGET and try self.call(.pdf_annot_has_default_appearance, .{a}) != 0) {
        // 0 for text sized to fit
        var size: f32 = 0;
        try self.call(.pdf_annot_default_appearance, .{ a, &font, &size, &n, &color });
        info.font_size = size;
    }
    const font_name = if (font != null and font[0] != 0) std.mem.span(font) else Document.default_font;
    const len = @min(font_name.len, info.font_name.len - 1);
    @memcpy(info.font_name[0..len], font_name[0..len]);

    if (Document.AnnotType.stroked(kind)) info.border_width = try self.call(.pdf_annot_border_width, .{a});

    if (widget) {
        info.widget_type = switch (try self.call(.pdf_widget_type, .{a})) {
            mc.PDF_WIDGET_TYPE_TEXT => .text,
            mc.PDF_WIDGET_TYPE_CHECKBOX => .checkbox,
            mc.PDF_WIDGET_TYPE_RADIOBUTTON => .radiobutton,
            mc.PDF_WIDGET_TYPE_COMBOBOX, mc.PDF_WIDGET_TYPE_LISTBOX => .choice,
            mc.PDF_WIDGET_TYPE_SIGNATURE => if (try self.call(.pdf_signature_is_signed, .{ try self.needPdf(), mc.pdf_annot_obj(fz, a) }) != 0) .signed else .signature,
            else => .other,
        };
        info.is_readonly = try self.call(.pdf_widget_is_readonly, .{a}) != 0;
    } else {
        info.in_reply_to = try self.replyParent(a);
        // Unreadable dates count as none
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

/// Field `obj_num`'s name, tooltip and flags. Free with `Document.freeFieldProps`.
pub fn fieldProps(self: Read, allocator: Allocator, index: usize, obj_num: i32) Error!Document.FieldProps {
    const fz = self.fz;
    const page = try self.loadPage(index);
    defer mc.pdf_drop_page(fz, page);
    const widget = mupdf.findAnnot(fz, page, obj_num) orelse return mupdf.fail(fz, "No such field");
    const obj = mc.pdf_annot_obj(fz, widget);
    const field = try mupdf.fieldOf(fz, obj.?);
    const ff = try self.call(.pdf_field_flags, .{obj});
    const field_name = try self.dupeText(allocator, field, "T");
    errdefer allocator.free(field_name);
    const tooltip = try self.dupeText(allocator, field, "TU");
    errdefer allocator.free(tooltip);
    const radio = try self.call(.pdf_widget_type, .{widget}) == mc.PDF_WIDGET_TYPE_RADIOBUTTON;
    const on = if (radio) try mupdf.toName(fz, try self.call(.pdf_button_field_on_state, .{obj})) else "";
    return .{
        .name = field_name,
        .tooltip = tooltip,
        .value = try allocator.dupeSentinel(u8, on, 0),
        .read_only = ff & mc.PDF_FIELD_IS_READ_ONLY != 0,
        .required = ff & mc.PDF_FIELD_IS_REQUIRED != 0,
        .multiline = ff & mc.PDF_TX_FIELD_IS_MULTILINE != 0,
    };
}

/// What choice field `obj_num` offers, in order. Free with `Document.freeChoiceOptions`.
pub fn choiceOptions(self: Read, allocator: Allocator, index: usize, obj_num: i32) Error![]Document.ChoiceOption {
    const fz = self.fz;
    const page = try self.loadPage(index);
    defer mc.pdf_drop_page(fz, page);
    const widget = mupdf.findAnnot(fz, page, obj_num) orelse return mupdf.fail(fz, "No such field");
    const n: usize = @intCast(try self.call(.pdf_choice_widget_options, .{ widget, @as(c_int, 0), null }));
    const labels = try allocator.alloc([*c]const u8, n);
    defer allocator.free(labels);
    const values = try allocator.alloc([*c]const u8, n);
    defer allocator.free(values);
    _ = try self.call(.pdf_choice_widget_options, .{ widget, @as(c_int, 0), labels.ptr });
    _ = try self.call(.pdf_choice_widget_options, .{ widget, @as(c_int, 1), values.ptr });

    var list: std.ArrayList(Document.ChoiceOption) = try .initCapacity(allocator, n);
    errdefer {
        for (list.items) |o| {
            allocator.free(o.label);
            allocator.free(o.value);
        }
        list.deinit(allocator);
    }
    for (labels, values) |label, value| {
        const v = try allocator.dupeSentinel(u8, if (value != null) std.mem.span(value) else "", 0);
        errdefer allocator.free(v);
        const l = if (label != null and label[0] != 0) try allocator.dupeSentinel(u8, std.mem.span(label), 0) else try allocator.dupeSentinel(u8, v, 0);
        list.appendAssumeCapacity(.{ .label = l, .value = v });
    }
    return list.toOwnedSlice(allocator);
}

/// Text string `key` of `obj`, empty if absent
fn dupeText(self: Read, allocator: Allocator, obj: ?*mc.pdf_obj, comptime key: []const u8) Error![:0]u8 {
    const s = try self.call(.pdf_dict_get_text_string, .{ obj, mupdf.pdfName(key) });
    return allocator.dupeSentinel(u8, if (s == null) "" else std.mem.span(s), 0);
}

fn dupeNonEmpty(allocator: Allocator, s: [*c]const u8) Allocator.Error!?[:0]u8 {
    if (s == null or s[0] == 0) return null;
    return try allocator.dupeSentinel(u8, std.mem.span(s), 0);
}

/// Text under each text markup, lines and tabs joined; markups over no text left out.
/// Free with `Document.freeMarkedTexts`.
pub fn markedTexts(self: Read, allocator: Allocator, index: usize) Error![]Document.MarkedText {
    const fz = self.fz;
    if (self.pdf == null) return &.{};
    const page = try self.loadPage(index);
    defer mc.pdf_drop_page(fz, page);
    var stext: ?*mc.fz_stext_page = null;
    defer if (stext) |st| mc.fz_drop_stext_page(fz, st);
    var list: std.ArrayList(Document.MarkedText) = .empty;
    errdefer {
        for (list.items) |t| allocator.free(t.text);
        list.deinit(allocator);
    }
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

pub fn hasRedactions(self: Read) mupdf.Error!bool {
    const fz = self.fz;
    const pdf = self.pdf orelse return false;
    var pages: PageObjs = try .init(fz, pdf);
    while (try pages.next()) |page| for (0..page.len) |i| {
        if (try mupdf.isName(fz, try mupdf.get(fz, try page.annot(i), "Subtype"), "Redact")) return true;
    };
    return false;
}

/// Annotations on every page as the annotations sidebar lists them: no form fields, links
/// or popups, and replies counted with what they answer. Read from each page's /Annots,
/// without loading the page
pub fn annotationCount(self: Read) mupdf.Error!u32 {
    const fz = self.fz;
    const pdf = self.pdf orelse return 0;
    var count: u32 = 0;
    var pages: PageObjs = try .init(fz, pdf);
    while (try pages.next()) |page| for (0..page.len) |i| {
        const annot = try page.annot(i);
        const subtype = try mupdf.get(fz, annot, "Subtype");
        if (try mupdf.isName(fz, subtype, "Widget") or try mupdf.isName(fz, subtype, "Link") or try mupdf.isName(fz, subtype, "Popup")) continue;
        if (try mupdf.get(fz, annot, "IRT") != null) continue;
        count += 1;
    };
    return count;
}

/// Reads document metadata for `key` ("format", "encryption", "info:Author", …) into `buf`; null if absent.
pub fn metadata(self: Read, key: [*:0]const u8, buf: []u8) mupdf.Error!?[:0]const u8 {
    if (buf.len == 0) return null;
    buf[0] = 0;
    if (try self.call(.fz_lookup_metadata, .{ self.doc, key, buf.ptr, buf.len }) <= 1) return null;
    const len = std.mem.findScalar(u8, buf, 0) orelse return null;
    return buf[0..len :0];
}

/// Redaction mark `obj_num`'s /Repeat
pub fn overlayRepeats(self: Read, index: usize, obj_num: i32) mupdf.Error!bool {
    const fz = self.fz;
    const page = try self.loadPage(index);
    defer mc.pdf_drop_page(fz, page);
    const annot = mupdf.findAnnot(fz, page, obj_num) orelse return false;
    return try self.call(.pdf_to_bool, .{try self.call(.pdf_dict_gets, .{ mc.pdf_annot_obj(fz, annot), "Repeat" })}) != 0;
}

/// Redaction mark `obj_num`'s /OverlayText, cut to fit `buf`; null for none
pub fn overlayText(self: Read, index: usize, obj_num: i32, buf: []u8) mupdf.Error!?[:0]const u8 {
    const fz = self.fz;
    if (buf.len == 0) return null;
    const page = try self.loadPage(index);
    defer mc.pdf_drop_page(fz, page);
    const annot = mupdf.findAnnot(fz, page, obj_num) orelse return null;
    const obj = try self.call(.pdf_dict_gets, .{ mc.pdf_annot_obj(fz, annot), "OverlayText" }) orelse return null;
    const text = std.mem.span(try self.call(.pdf_to_text_string, .{obj}));
    if (text.len == 0) return null;
    const prefix = mupdf.utf8Prefix(text, buf.len - 1);
    @memcpy(buf[0..prefix.len], prefix);
    buf[prefix.len] = 0;
    return buf[0..prefix.len :0];
}

/// Fills at most as many entries of `out` as there are pages
pub fn pageSizes(self: Read, out: []geometry.PageSizePt) mupdf.Error!void {
    const count: usize = @intCast(try self.call(.fz_count_pages, .{self.doc}));
    for (out[0..@min(out.len, count)], 0..) |*size, i| {
        const r = if (self.pdf) |pdf| r: {
            // As pdf_bound_page, without loading the page
            var box: mc.fz_rect = undefined;
            var ctm: mc.fz_matrix = undefined;
            const page = try self.call(.pdf_lookup_page_obj, .{ pdf, @as(c_int, @intCast(i)) });
            try self.call(.pdf_page_obj_transform, .{ page, &box, &ctm });
            break :r mc.fz_transform_rect(box, ctm);
        } else r: {
            const page = try self.call(.fz_load_page, .{ self.doc, @as(c_int, @intCast(i)) }) orelse continue;
            defer mc.fz_drop_page(self.fz, page);
            break :r try self.call(.fz_bound_page, .{page});
        };
        size.* = .{ .width = r.x1 - r.x0, .height = r.y1 - r.y0 };
    }
}

/// Labels such as "iv", null where plain numbers; null if the PDF has none but numbers
pub fn pageLabels(self: Read, allocator: Allocator) Error!?[]?[:0]u8 {
    const pdf = self.pdf orelse return null;
    // Without /PageLabels MuPDF makes up numeric labels
    if (try mupdf.getPath(self.fz, try self.call(.pdf_trailer, .{pdf}), "Root/PageLabels") == null) return null;
    const count: usize = @intCast(try self.call(.pdf_count_pages, .{pdf}));
    const labels = try allocator.alloc(?[:0]u8, count);
    @memset(labels, null);
    var any = false;
    defer if (!any) Document.freePageLabels(allocator, labels);
    errdefer if (any) Document.freePageLabels(allocator, labels);
    for (labels, 0..) |*label, i| {
        var buf: [64]u8 = undefined;
        try self.call(.pdf_page_label, .{ pdf, @as(c_int, @intCast(i)), &buf, buf.len });
        const text = std.mem.sliceTo(&buf, 0);
        var num_buf: [24]u8 = undefined;
        if (std.mem.eql(u8, text, std.fmt.bufPrint(&num_buf, "{d}", .{i + 1}) catch "")) continue;
        label.* = try allocator.dupeSentinel(u8, text, 0);
        any = true;
    }
    return if (any) labels else null;
}

/// How the pages from `index` on are numbered, by the range of /PageLabels that holds
/// it; null if none does, or the labels are a tree MuPDF hasn't flattened
pub fn pageNumbering(self: Read, allocator: Allocator, index: usize) Error!?Document.PageNumbering {
    const fz = self.fz;
    const pdf = self.pdf orelse return null;
    const nums = try mupdf.getPath(fz, try self.call(.pdf_trailer, .{pdf}), "Root/PageLabels/Nums");
    const n = try mupdf.arrayLen(fz, nums);
    var found: ?usize = null;
    var i: usize = 0;
    while (i + 1 < n) : (i += 2) {
        const from = try self.call(.pdf_to_int64, .{try mupdf.arrayGet(fz, nums, i)});
        if (from < 0 or from > index) break;
        found = i;
    }
    const at = found orelse return null;
    const label = try mupdf.arrayGet(fz, nums, at + 1);
    const style = try mupdf.toName(fz, try mupdf.get(fz, label, "S"));
    const start = try self.call(.pdf_to_int64, .{try mupdf.get(fz, label, "St")});
    const prefix = try self.call(.pdf_dict_get_text_string, .{ label, mupdf.pdfName("P") });
    return .{
        .first_page = @intCast(try self.call(.pdf_to_int64, .{try mupdf.arrayGet(fz, nums, at)})),
        .style = if (style.len == 1) std.enums.fromInt(Document.NumberStyle, style[0]) orelse .none else .none,
        .prefix = try allocator.dupeSentinel(u8, if (prefix != null) std.mem.span(prefix) else "", 0),
        .start = if (start >= 1 and start <= std.math.maxInt(u32)) @intCast(start) else 1,
    };
}

/// Returns links on page `index`; caller frees each external URI and the slice.
pub fn pageLinks(self: Read, allocator: Allocator, index: usize) Error![]Document.PageLink {
    const fz = self.fz;
    const page = try self.call(.fz_load_page, .{ self.doc, @as(c_int, @intCast(index)) }) orelse return &.{};
    defer mc.fz_drop_page(fz, page);
    const links = try self.call(.fz_load_links, .{page});
    defer mc.fz_drop_link(fz, links);
    var list: std.ArrayList(Document.PageLink) = .empty;
    errdefer {
        for (list.items) |lnk| if (lnk.target == .external) allocator.free(lnk.target.external);
        list.deinit(allocator);
    }
    var l = links;
    while (l) |link| : (l = link.*.next) {
        const uri = link.*.uri orelse continue;
        const rect: Document.SelectionRect = .{ .x0 = link.*.rect.x0, .y0 = link.*.rect.y0, .x1 = link.*.rect.x1, .y1 = link.*.rect.y1 };
        try list.ensureUnusedCapacity(allocator, 1);
        if (mc.fz_is_external_link(fz, uri) != 0) {
            list.appendAssumeCapacity(.{ .rect = rect, .target = .{ .external = try allocator.dupeSentinel(u8, std.mem.span(uri), 0) } });
            continue;
        }
        var x: f32 = 0;
        var y: f32 = 0;
        const loc = try self.call(.fz_resolve_link, .{ self.doc, uri, &x, &y });
        if (loc.page < 0) continue;
        const target = try self.call(.fz_page_number_from_location, .{ self.doc, loc });
        list.appendAssumeCapacity(.{ .rect = rect, .target = .{ .internal = .{ .page = @intCast(target), .y_pt = @max(0, y) } } });
    }
    return list.toOwnedSlice(allocator);
}

/// Optional content UI list; empty if not a PDF. Free with `Document.freeLayers`.
pub fn layers(self: Read, allocator: Allocator) Error![]Document.Layer {
    const pdf = self.pdf orelse return &.{};
    const count: usize = @intCast(try self.call(.pdf_count_layer_config_ui, .{pdf}));
    var list: std.ArrayList(Document.Layer) = .empty;
    errdefer {
        for (list.items) |it| allocator.free(it.text);
        list.deinit(allocator);
    }
    try list.ensureTotalCapacity(allocator, count);
    for (0..count) |i| {
        var info = std.mem.zeroes(mc.pdf_layer_config_ui);
        try self.call(.pdf_layer_config_ui_info, .{ pdf, @as(c_int, @intCast(i)), &info });
        list.appendAssumeCapacity(.{
            .text = try allocator.dupeSentinel(u8, if (info.text != null) std.mem.span(info.text) else "", 0),
            .depth = @intCast(@max(0, info.depth)),
            .kind = switch (info.type) {
                mc.PDF_LAYER_UI_CHECKBOX => .checkbox,
                mc.PDF_LAYER_UI_RADIOBOX => .radio,
                else => .label,
            },
            .shown = info.selected != 0,
            .locked = info.locked != 0,
        });
    }
    return list.toOwnedSlice(allocator);
}

/// Lists document-level embedded files followed by page FileAttachment annotations; empty if not a PDF. Free with `Document.freeAttachments`.
pub fn attachments(self: Read, allocator: Allocator) Error![]Document.Attachment {
    const fz = self.fz;
    const pdf = self.pdf orelse return &.{};
    var list: std.ArrayList(Document.Attachment) = .empty;
    errdefer {
        for (list.items) |it| allocator.free(it.name);
        list.deinit(allocator);
    }

    const tree = try self.call(.pdf_load_name_tree, .{ pdf, mupdf.pdfName("EmbeddedFiles") });
    defer mc.pdf_drop_obj(fz, tree);
    const n = try mupdf.dictLen(fz, tree);
    for (0..n) |i| {
        const fs = try self.call(.pdf_dict_get_val, .{ tree, @as(c_int, @intCast(i)) });
        try self.appendAttachment(allocator, &list, fs, .{ .document = i });
    }

    var pages: PageObjs = try .init(fz, pdf);
    while (try pages.next()) |page| for (0..page.len) |i| {
        const annot = try page.annot(i);
        if (!try mupdf.isName(fz, try mupdf.get(fz, annot, "Subtype"), "FileAttachment")) continue;
        const place: Document.Attachment.Place = .{ .annot = .{ .page_index = page.index, .obj_num = mc.pdf_to_num(fz, annot) } };
        try self.appendAttachment(allocator, &list, try mupdf.get(fz, annot, "FS"), place);
    };
    return list.toOwnedSlice(allocator);
}

/// Skips `fs` unless it holds an embedded file
fn appendAttachment(self: Read, allocator: Allocator, list: *std.ArrayList(Document.Attachment), fs: ?*mupdf.Obj, place: Document.Attachment.Place) Error!void {
    if (fs == null or try self.call(.pdf_is_embedded_file, .{fs}) == 0) return;
    var params = std.mem.zeroes(mc.pdf_filespec_params);
    try self.call(.pdf_get_filespec_params, .{ fs, &params });
    const full: []const u8 = if (params.filename != null) std.mem.span(params.filename) else "";
    // A name may carry a path, from either system
    const base = full[if (std.mem.findLastAny(u8, full, "/\\")) |i| i + 1 else 0..];
    try list.ensureUnusedCapacity(allocator, 1);
    list.appendAssumeCapacity(.{
        .name = try allocator.dupeSentinel(u8, if (base.len > 0) base else "attachment", 0),
        // MuPDF gives 0 when /Params lacks /Size
        .size = if (params.size > 0) @intCast(params.size) else null,
        .place = place,
    });
}

/// The bytes of the attachment at `place`, as listed by `attachments`
pub fn attachmentData(self: Read, allocator: Allocator, place: Document.Attachment.Place) Error![]u8 {
    const fz = self.fz;
    const pdf = try self.needPdf();
    const buf = switch (place) {
        .document => |i| blk: {
            const tree = try self.call(.pdf_load_name_tree, .{ pdf, mupdf.pdfName("EmbeddedFiles") });
            defer mc.pdf_drop_obj(fz, tree);
            if (i >= try mupdf.dictLen(fz, tree)) return mupdf.fail(fz, "No such attachment");
            break :blk try self.embeddedFile(try self.call(.pdf_dict_get_val, .{ tree, @as(c_int, @intCast(i)) }));
        },
        .annot => |ref| blk: {
            const page = try self.call(.pdf_lookup_page_obj, .{ pdf, @as(c_int, @intCast(ref.page_index)) });
            const annots = try mupdf.get(fz, page, "Annots");
            for (0..try mupdf.arrayLen(fz, annots)) |i| {
                const annot = try mupdf.arrayGet(fz, annots, i);
                if (mc.pdf_to_num(fz, annot) == ref.obj_num) break :blk try self.embeddedFile(try mupdf.get(fz, annot, "FS"));
            }
            return mupdf.fail(fz, "No such attachment");
        },
    };
    return mupdf.takeBuffer(fz, allocator, buf);
}

fn embeddedFile(self: Read, fs: ?*mupdf.Obj) mupdf.Error!*mc.fz_buffer {
    if (fs == null or try self.call(.pdf_is_embedded_file, .{fs}) == 0) return mupdf.fail(self.fz, "No embedded file");
    return try self.call(.pdf_load_embedded_file_contents, .{fs}) orelse mupdf.fail(self.fz, "No embedded file");
}

/// Returns whether the PDF contains any AcroForm fields.
pub fn hasFormFields(self: Read) Error!bool {
    const pdf = self.pdf orelse return false;
    return try mupdf.arrayLen(self.fz, try mupdf.formFields(self.fz, pdf)) > 0;
}

/// The form's data as `format`; owned by `allocator`
pub fn formData(self: Read, allocator: Allocator, format: FormData.Format, pdf_name: []const u8) Error![]u8 {
    const entries = try FormData.collect(self.fz, try self.needPdf(), allocator);
    defer FormData.freeEntries(allocator, entries);
    return FormData.write(self.fz, allocator, entries, format, pdf_name);
}

/// The values in FDF or XFDF `bytes`; free with `FormData.freeEntries`
pub fn parseFormData(self: Read, allocator: Allocator, bytes: []const u8) Error![]FormData.Entry {
    return FormData.parse(self.fz, allocator, bytes);
}

/// The signed signature fields, in field order, with `checking` each checked, the file's
/// DSS read for it; empty if not a PDF. Free with `Document.freeSignatures`.
pub fn signatures(self: Read, allocator: Allocator, checking: ?signing.CheckOptions) Error![]Document.Signature {
    const pdf = self.pdf orelse return &.{};
    var dss: signing.Stored = .{};
    defer dss.deinit(allocator);
    var opts = checking;
    if (opts) |*o| {
        try self.loadDss(allocator, pdf, &dss);
        o.stored = &dss;
    }
    const Collect = struct {
        read: Read,
        allocator: Allocator,
        opts: ?signing.CheckOptions,
        list: std.ArrayList(Document.Signature) = .empty,
        versions: std.ArrayList(c_int) = .empty,
        fields: std.ArrayList(*mupdf.Obj) = .empty,

        fn visit(c: *@This(), p: *mc.pdf_document, field: *mupdf.Obj) Error!bool {
            try c.list.ensureUnusedCapacity(c.allocator, 1);
            try c.versions.ensureUnusedCapacity(c.allocator, 1);
            try c.fields.ensureUnusedCapacity(c.allocator, 1);
            const sig = try c.read.signature(c.allocator, p, field, c.opts);
            c.list.appendAssumeCapacity(sig);
            c.versions.appendAssumeCapacity(try c.read.versionOf(p, field));
            c.fields.appendAssumeCapacity(field);
            return false;
        }
    };
    var collect: Collect = .{ .read = self, .allocator = allocator, .opts = opts };
    defer collect.versions.deinit(allocator);
    defer collect.fields.deinit(allocator);
    errdefer {
        for (collect.list.items) |s| s.deinit(allocator);
        collect.list.deinit(allocator);
    }
    _ = try self.eachSigned(pdf, &collect, Collect.visit);
    if (latestOf(collect.versions.items)) |i| {
        collect.list.items[i].removable = collect.versions.items[i] < try self.oldestVersion(pdf) and
            (try self.slotOf(collect.fields.items[i])) != null;
    }
    return collect.list.toOwnedSlice(allocator);
}

/// Which of signatures in versions `versions` is the latest: the newest version is 0
fn latestOf(versions: []const c_int) ?usize {
    var latest: ?usize = null;
    for (versions, 0..) |v, i| {
        if (v < 0) continue;
        if (latest == null or v < versions[latest.?]) latest = i;
    }
    return latest;
}

/// The version of the file signature `field` was signed in, the newest 0; -1 if unknown
fn versionOf(self: Read, pdf: *mc.pdf_document, field: *mupdf.Obj) Error!c_int {
    const v = try mupdf.get(self.fz, field, "V") orelse return -1;
    return try self.call(.pdf_find_version_for_obj, .{ pdf, v });
}

/// The version of the file as first saved, before any increment
fn oldestVersion(self: Read, pdf: *mc.pdf_document) Error!c_int {
    return try self.call(.pdf_count_versions, .{pdf}) + try self.call(.pdf_count_unsaved_versions, .{pdf}) - 1;
}

/// The latest signature, if it can be removed by going back to the version before it
/// (see `Document.Signature.removable`): where its signed value starts, and how many
/// signatures belong to strictly older revisions
pub const Removable = struct { start: u64, prior: usize };

pub fn removableSignature(self: Read) Error!?Removable {
    const pdf = self.pdf orelse return null;
    const Latest = struct {
        read: Read,
        field: ?*mupdf.Obj = null,
        version: c_int = -1,
        prior: usize = 0,
        at_latest: usize = 0,

        fn visit(l: *@This(), p: *mc.pdf_document, field: *mupdf.Obj) Error!bool {
            const v = try l.read.versionOf(p, field);
            if (v < 0) {
                l.prior += 1;
                return false;
            }
            if (l.field == null or v < l.version) {
                l.prior += l.at_latest;
                l.field = field;
                l.version = v;
                l.at_latest = 1;
            } else if (v == l.version) {
                l.at_latest += 1;
            } else {
                l.prior += 1;
            }
            return false;
        }
    };
    var latest: Latest = .{ .read = self };
    _ = try self.eachSigned(pdf, &latest, Latest.visit);
    const field = latest.field orelse return null;
    if (latest.version >= try self.oldestVersion(pdf)) return null;
    const slot = try self.slotOf(field) orelse return null;
    return .{ .start = slot.start, .prior = latest.prior };
}

/// How many signature fields are signed
pub fn signedCount(self: Read) Error!usize {
    const pdf = self.pdf orelse return 0;
    var n: usize = 0;
    _ = try self.eachSigned(pdf, &n, struct {
        fn visit(count: *usize, _: *mc.pdf_document, _: *mupdf.Obj) Error!bool {
            count.* += 1;
            return false;
        }
    }.visit);
    return n;
}

/// The signature's value in signature field `field`, its CMS: free with `mc.fz_free`
fn signatureContents(self: Read, pdf: *mc.pdf_document, field: *mupdf.Obj) Error!?[]u8 {
    var contents: [*c]u8 = null;
    const len = try self.call(.pdf_signature_contents, .{ pdf, field, &contents });
    const p = contents orelse return null;
    return @as([*]u8, @ptrCast(p))[0..len];
}

/// When the signature value `v` says it was signed
fn signedDate(self: Read, v: ?*mupdf.Obj) Error!?i64 {
    return mupdf.parseDate(self.fz, try self.call(.pdf_dict_get_text_string, .{ v, mupdf.pdfName("M") }));
}

/// When `cert` signed the document, the latest if more than once, as the signature says;
/// null if it didn't. The date is null if the signature doesn't say.
pub fn signedBy(self: Read, cert: signing.Certificate) Error!?Document.SignedBefore {
    const pdf = self.pdf orelse return null;
    const Find = struct {
        read: Read,
        cert: signing.Certificate,
        found: ?Document.SignedBefore = null,

        fn visit(f: *@This(), p: *mc.pdf_document, field: *mupdf.Obj) Error!bool {
            const der = (f.read.signatureContents(p, field) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                error.MuPdf => return false,
            }) orelse return false;
            defer mc.fz_free(f.read.fz, der.ptr);
            if (!signing.signedBy(der, f.cert)) return false;
            const date = blk: {
                const v = mupdf.get(f.read.fz, field, "V") catch break :blk null;
                break :blk f.read.signedDate(v) catch null;
            };
            if (f.found == null or (date orelse 0) > (f.found.?.date orelse 0)) f.found = .{ .date = date };
            return false;
        }
    };
    var find: Find = .{ .read = self, .cert = cert };
    _ = try self.eachSigned(pdf, &find, Find.visit);
    return find.found;
}

/// `visit(context, pdf, field)` for each signed signature field, in field order, until it
/// returns true; whether one did
fn eachSigned(self: Read, pdf: *mc.pdf_document, context: anytype, comptime visit: anytype) Error!bool {
    const fields = try mupdf.formFields(self.fz, pdf);
    for (0..try mupdf.arrayLen(self.fz, fields)) |i| {
        if (try self.eachSignedIn(pdf, try mupdf.arrayGet(self.fz, fields, i), 0, context, visit)) return true;
    }
    return false;
}

fn eachSignedIn(self: Read, pdf: *mc.pdf_document, field: ?*mupdf.Obj, depth: usize, context: anytype, comptime visit: anytype) Error!bool {
    const f = field orelse return false;
    if (depth > 32) return false;
    const kids = try mupdf.get(self.fz, f, "Kids");
    for (0..try mupdf.arrayLen(self.fz, kids)) |i| {
        if (try self.eachSignedIn(pdf, try mupdf.arrayGet(self.fz, kids, i), depth + 1, context, visit)) return true;
    }
    if (!try mupdf.isName(self.fz, try self.call(.pdf_dict_get_inheritable, .{ f, mupdf.pdfName("FT") }), "Sig")) return false;
    if (try self.call(.pdf_signature_is_signed, .{ pdf, f }) == 0) return false;
    return visit(context, pdf, f);
}

/// The file's Document Security Store (ISO 32000-2, 12.8.4.3) into `dss`. MuPDF reads
/// none: drop this when it does.
fn loadDss(self: Read, allocator: Allocator, pdf: *mc.pdf_document, dss: *signing.Stored) Error!void {
    const fz = self.fz;
    const root = try mupdf.get(fz, try self.call(.pdf_trailer, .{pdf}), "Root");
    const store = try mupdf.getPath(fz, root, "DSS") orelse return;
    inline for (.{ .{ "Certs", .cert }, .{ "OCSPs", .ocsp }, .{ "CRLs", .crl } }) |entry| {
        const list = try mupdf.getPath(fz, store, entry[0]);
        for (0..try mupdf.arrayLen(fz, list)) |i| {
            const obj = (mupdf.arrayGet(fz, list, i) catch continue) orelse continue;
            if ((self.call(.pdf_is_stream, .{obj}) catch continue) == 0) continue;
            const buf = (self.call(.pdf_load_stream, .{obj}) catch continue) orelse continue;
            defer mc.fz_drop_buffer(fz, buf);
            var data: [*c]u8 = null;
            const len = mc.fz_buffer_storage(fz, buf, &data);
            if (data != null and len > 0) try dss.add(allocator, entry[1], data[0..len]);
        }
    }
}

/// Whether MuPDF had to repair the file to open it
pub fn wasRepaired(self: Read) bool {
    const pdf = self.pdf orelse return false;
    return mc.pdf_was_repaired(self.fz, pdf) != 0;
}

/// Whether a field is signed, checking none of them
pub fn isSigned(self: Read) Error!bool {
    const pdf = self.pdf orelse return false;
    return self.eachSigned(pdf, {}, struct {
        fn any(_: void, _: *mc.pdf_document, _: *mupdf.Obj) Error!bool {
            return true;
        }
    }.any);
}

/// The signed signature `field`, checked if `checking`
fn signature(self: Read, allocator: Allocator, pdf: *mc.pdf_document, field: *mupdf.Obj, checking: ?signing.CheckOptions) Error!Document.Signature {
    const fz = self.fz;
    const kids = try mupdf.get(fz, field, "Kids");
    const v = try mupdf.get(fz, field, "V");
    var sig: Document.Signature = .{
        // A file damaged after signing may not say
        .changed = if (self.call(.pdf_signature_incremental_change_since_signing, .{ pdf, field })) |n| n != 0 else |_| null,
    };
    errdefer sig.deinit(allocator);
    sig.field = try dupeNonEmpty(allocator, try self.call(.pdf_dict_get_text_string, .{ field, mupdf.pdfName("T") }));
    sig.signer = try dupeNonEmpty(allocator, try self.call(.pdf_dict_get_text_string, .{ v, mupdf.pdfName("Name") }));
    sig.reason = try dupeNonEmpty(allocator, try self.call(.pdf_dict_get_text_string, .{ v, mupdf.pdfName("Reason") }));
    sig.location = try dupeNonEmpty(allocator, try self.call(.pdf_dict_get_text_string, .{ v, mupdf.pdfName("Location") }));
    sig.date = try self.signedDate(v);
    // The field is its own widget, as most are, or its first kid is
    const widget = if (try mupdf.get(fz, field, "Rect") != null) field else try mupdf.arrayGet(fz, kids, 0);
    if (widget) |w| {
        sig.widget = mc.pdf_to_num(fz, w);
        sig.page = try self.widgetPage(pdf, w);
    }
    if (checking) |opts| sig.check = self.checkSignature(allocator, pdf, field, opts) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        // Damaged, or of a kind not checked, as adbe.pkcs7.sha1's
        else => null,
    };
    return sig;
}

/// The page widget `w` is on: as its /P says, else the one listing it
fn widgetPage(self: Read, pdf: *mc.pdf_document, w: *mupdf.Obj) mupdf.Error!?usize {
    if (try mupdf.get(self.fz, w, "P")) |p| {
        const n = try self.call(.pdf_lookup_page_number, .{ pdf, p });
        if (n >= 0) return @intCast(n);
    }
    const num = mc.pdf_to_num(self.fz, w);
    var pages: PageObjs = try .init(self.fz, pdf);
    while (try pages.next()) |page| {
        for (0..page.len) |i| if (mc.pdf_to_num(self.fz, try page.annot(i)) == num) return page.index;
    }
    return null;
}

/// Where signature field `num`'s value sits in the file, and the bytes it covers, as its
/// byte range says: read as numbers, as the document in memory may be the one saved from,
/// which MuPDF's own reading checks against
pub fn signatureSlot(self: Read, num: i32) Error!?Document.SignatureSlot {
    const pdf = self.pdf orelse return null;
    const field = try self.call(.pdf_new_indirect, .{ pdf, num, 0 }) orelse return null;
    defer mc.pdf_drop_obj(self.fz, field);
    return self.slotOf(field);
}

fn slotOf(self: Read, field: *mupdf.Obj) Error!?Document.SignatureSlot {
    const fz = self.fz;
    const range = try mupdf.get(fz, try mupdf.get(fz, field, "V"), "ByteRange");
    if (try mupdf.arrayLen(fz, range) != 4) return null;
    var n: [4]u64 = undefined;
    for (&n, 0..) |*v, i| v.* = std.math.cast(u64, try self.call(.pdf_to_int64, .{try mupdf.arrayGet(fz, range, i)})) orelse return null;
    if (n[0] != 0) return null;
    return .{ .start = n[1], .end = n[2], .tail_end = n[2] + n[3] };
}

fn checkSignature(self: Read, allocator: Allocator, pdf: *mc.pdf_document, field: *mupdf.Obj, opts: signing.CheckOptions) (Error || signing.Error)!?signing.Check {
    if (comptime !signing.available) return null;
    const der = try self.signatureContents(pdf, field) orelse return null;
    defer mc.fz_free(self.fz, der.ptr);
    const in = (try self.call(.pdf_signature_hash_bytes, .{ pdf, field })) orelse return null;
    defer mc.fz_drop_stream(self.fz, in);
    return try signing.check(allocator, self.fz, der, in, opts);
}

/// Checks document scripts, the open action, and field and annotation actions
pub fn hasJavaScript(self: Read) mupdf.Error!bool {
    const fz = self.fz;
    const pdf = self.pdf orelse return false;
    const root = try mupdf.get(fz, try self.call(.pdf_trailer, .{pdf}), "Root");
    if (try mupdf.getPath(fz, root, "Names/JavaScript") != null) return true;
    if (try actionIsJs(fz, try self.call(.pdf_dict_gets, .{ root, "OpenAction" })) or try actionsHaveJs(fz, root)) return true;
    const fields = try mupdf.getPath(fz, root, "AcroForm/Fields");
    for (0..try mupdf.arrayLen(fz, fields)) |i| {
        if (try fieldHasJs(fz, try mupdf.arrayGet(fz, fields, i), 0)) return true;
    }
    var pages: PageObjs = try .init(fz, pdf);
    while (try pages.next()) |page| {
        if (try actionsHaveJs(fz, page.obj)) return true;
        for (0..page.len) |i| if (try actionsHaveJs(fz, try page.annot(i))) return true;
    }
    return false;
}

fn actionIsJs(fz: *mc.fz_context, action: ?*mupdf.Obj) mupdf.Error!bool {
    return mupdf.isName(fz, try mupdf.get(fz, action, "S"), "JavaScript");
}

/// Also checks additional-actions dictionaries
fn actionsHaveJs(fz: *mc.fz_context, obj: ?*mupdf.Obj) mupdf.Error!bool {
    if (try actionIsJs(fz, try mupdf.get(fz, obj, "A"))) return true;
    const aa = try mupdf.get(fz, obj, "AA");
    const n = try mupdf.dictLen(fz, aa);
    for (0..n) |i| {
        if (try actionIsJs(fz, try mupdf.call(fz, .pdf_dict_get_val, .{ aa, @as(c_int, @intCast(i)) }))) return true;
    }
    return false;
}

fn fieldHasJs(fz: *mc.fz_context, field: ?*mupdf.Obj, depth: usize) mupdf.Error!bool {
    if (depth > 32) return false;
    if (try actionsHaveJs(fz, field)) return true;
    const kids = try mupdf.get(fz, field, "Kids");
    for (0..try mupdf.arrayLen(fz, kids)) |i| {
        if (try fieldHasJs(fz, try mupdf.arrayGet(fz, kids, i), depth + 1)) return true;
    }
    return false;
}

/// Strings borrow from the document; valid while it is locked
pub const FontFacts = struct {
    /// BaseFont, else Name, subset prefix kept
    name: [:0]const u8 = "",
    /// "Type1", "TrueType", "Type0", "Type3"…
    subtype: []const u8 = "",
    /// Of a Type0 font's descendant: "CIDFontType0" or "CIDFontType2"
    cid_subtype: []const u8 = "",
    /// Embedded FontFile 1, 2 or 3; 0 for none
    font_file: u2 = 0,
    /// FontFile3 is OpenType
    open_type: bool = false,
    /// Encoding or CMap name; "" if custom, null if built in
    encoding: ?[]const u8 = null,
    /// `encoding` names an embedded CMap
    cmap: bool = false,
};

/// Fonts of all pages, form XObjects and appearances, deduplicated, in first-seen order
pub fn fonts(self: Read, allocator: Allocator) Error![]Document.FontInfo {
    const pdf = self.pdf orelse return &.{};
    var scan: FontScan = .{
        .fz = self.fz,
        .allocator = allocator,
        .fonts = try self.call(.pdf_new_mark_bits, .{pdf}) orelse return mupdf.fail(self.fz, "Out of memory"),
        .forms = undefined,
    };
    defer mc.pdf_drop_mark_bits(self.fz, scan.fonts);
    scan.forms = try self.call(.pdf_new_mark_bits, .{pdf}) orelse return mupdf.fail(self.fz, "Out of memory");
    defer mc.pdf_drop_mark_bits(self.fz, scan.forms);
    errdefer scan.list.deinit(allocator);

    const fz = self.fz;
    var pages: PageObjs = try .init(fz, pdf);
    while (try pages.next()) |page| {
        try scan.resources(try self.call(.pdf_dict_get_inheritable, .{ page.obj, mupdf.pdfName("Resources") }), 0);
        for (0..page.len) |a| {
            const normal = try mupdf.getPath(fz, try page.annot(a), "AP/N");
            if (try self.call(.pdf_is_stream, .{normal}) != 0) {
                try scan.form(normal, 0);
            } else {
                // One appearance per state, e.g. checkbox on and off
                const states = try mupdf.dictLen(fz, normal);
                for (0..states) |s| try scan.form(try self.call(.pdf_dict_get_val, .{ normal, @as(c_int, @intCast(s)) }), 0);
            }
        }
    }
    return scan.list.toOwnedSlice(allocator);
}

const FontScan = struct {
    fz: *mc.fz_context,
    allocator: Allocator,
    fonts: *mc.pdf_mark_bits,
    forms: *mc.pdf_mark_bits,
    list: std.ArrayList(Document.FontInfo) = .empty,

    /// Direct objects always count as first visits
    fn firstVisit(scan: *FontScan, seen: *mc.pdf_mark_bits, obj: ?*mupdf.Obj) bool {
        return mc.pdf_is_indirect(scan.fz, obj) == 0 or mc.pdf_mark_bits_set(scan.fz, seen, obj) == 0;
    }

    fn addFont(scan: *FontScan, font: ?*mupdf.Obj) Error!void {
        if (try mupdf.call(scan.fz, .pdf_is_dict, .{font}) == 0 or !scan.firstVisit(scan.fonts, font)) return;
        try scan.list.append(scan.allocator, .fromFacts(scan.fz, try fontFacts(scan.fz, font)));
    }

    /// A form XObject or appearance stream, once
    fn form(scan: *FontScan, obj: ?*mupdf.Obj, depth: usize) Error!void {
        if (try mupdf.call(scan.fz, .pdf_is_stream, .{obj}) == 0 or !scan.firstVisit(scan.forms, obj)) return;
        try scan.resources(try mupdf.get(scan.fz, obj, "Resources"), depth + 1);
    }

    fn resources(scan: *FontScan, res: ?*mupdf.Obj, depth: usize) Error!void {
        const fz = scan.fz;
        if (depth > 32 or try mupdf.call(fz, .pdf_is_dict, .{res}) == 0) return;
        const font_dict = try mupdf.get(fz, res, "Font");
        const font_count = try mupdf.dictLen(fz, font_dict);
        for (0..font_count) |i| try scan.addFont(try mupdf.call(fz, .pdf_dict_get_val, .{ font_dict, @as(c_int, @intCast(i)) }));
        const xobjects = try mupdf.get(fz, res, "XObject");
        const xobject_count = try mupdf.dictLen(fz, xobjects);
        for (0..xobject_count) |i| {
            const x = try mupdf.call(fz, .pdf_dict_get_val, .{ xobjects, @as(c_int, @intCast(i)) });
            if (try mupdf.isName(fz, try mupdf.get(fz, x, "Subtype"), "Form")) try scan.form(x, depth);
        }
    }
};

fn fontFacts(fz: *mc.fz_context, font: ?*mupdf.Obj) mupdf.Error!FontFacts {
    const subtype = try mupdf.get(fz, font, "Subtype");
    var ff: FontFacts = .{ .subtype = try mupdf.toName(fz, subtype) };
    var described = font;
    if (try mupdf.isName(fz, subtype, "Type0")) {
        if (try mupdf.arrayGet(fz, try mupdf.get(fz, font, "DescendantFonts"), 0)) |d| described = d;
        ff.cid_subtype = try mupdf.toName(fz, try mupdf.get(fz, described, "Subtype"));
    }
    const desc = try mupdf.get(fz, described, "FontDescriptor");
    const file3 = try mupdf.get(fz, desc, "FontFile3");
    ff.font_file = if (file3 != null) 3 else if (try mupdf.get(fz, desc, "FontFile2") != null) 2 else if (try mupdf.get(fz, desc, "FontFile") != null) 1 else 0;
    ff.open_type = try mupdf.isName(fz, try mupdf.get(fz, file3, "Subtype"), "OpenType");

    ff.name = try mupdf.toName(fz, try mupdf.get(fz, font, "BaseFont"));
    if (ff.name.len == 0) ff.name = try mupdf.toName(fz, try mupdf.get(fz, font, "Name"));

    const enc = try mupdf.get(fz, font, "Encoding");
    if (try mupdf.call(fz, .pdf_is_name, .{enc}) != 0) {
        ff.encoding = try mupdf.toName(fz, enc);
    } else if (try mupdf.call(fz, .pdf_is_stream, .{enc}) != 0) {
        ff.encoding = try mupdf.toName(fz, try mupdf.call(fz, .pdf_dict_gets, .{ enc, "CMapName" }));
        ff.cmap = true;
    } else if (try mupdf.call(fz, .pdf_is_dict, .{enc}) != 0) {
        const base = try mupdf.get(fz, enc, "BaseEncoding");
        const custom = try mupdf.get(fz, enc, "Differences") != null or try mupdf.call(fz, .pdf_is_name, .{base}) == 0;
        ff.encoding = if (custom) "" else try mupdf.toName(fz, base);
    }
    return ff;
}

const transition_styles: std.StaticStringMap(Document.TransitionStyle) = .initComptime(.{
    .{ "Fade", .fade },
    .{ "Dissolve", .dissolve },
    .{ "Glitter", .dissolve },
    .{ "Wipe", .wipe },
    .{ "Push", .push },
    .{ "Cover", .cover },
    .{ "Uncover", .uncover },
    .{ "Split", .split },
    .{ "Blinds", .blinds },
    .{ "Box", .box },
});

/// ISO 32000-1 §12.4.4 page transition dictionary (`/Trans`), or null when absent or not a PDF.
/// Read by hand since `pdf_page_presentation` defaults an absent `/Dm` and `/M` to other than the standard's.
pub fn pageTransition(self: Read, index: usize) mupdf.Error!?Document.PageTransition {
    const pdf = self.pdf orelse return null;
    const fz = self.fz;
    const page_obj = try self.call(.pdf_lookup_page_obj, .{ pdf, @as(c_int, @intCast(index)) });
    const trans = try mupdf.get(fz, page_obj, "Trans") orelse return null;
    if (try self.call(.pdf_is_dict, .{trans}) == 0) return null;

    var out: Document.PageTransition = .{};

    if (try mupdf.get(fz, trans, "Dm")) |dm| {
        if (try mupdf.isName(fz, dm, "V")) out.dimension = .vertical;
    }
    if (try mupdf.get(fz, trans, "M")) |m| {
        if (try mupdf.isName(fz, m, "O")) out.motion = .outward;
    }
    if (try mupdf.get(fz, trans, "Di")) |di| {
        if (try self.call(.pdf_is_name, .{di}) == 0) {
            const raw = try self.call(.pdf_to_int, .{di});
            out.direction_deg = @intCast(@mod(raw, 360));
        }
    }
    if (try mupdf.get(fz, trans, "D")) |d_obj| {
        const d = try self.call(.pdf_to_real, .{d_obj});
        if (std.math.isFinite(d) and d > 0.0) {
            out.duration_s = std.math.clamp(d, 0.05, 5.0);
        }
    }
    if (try mupdf.get(fz, trans, "S")) |s_obj| {
        const name = try mupdf.toName(fz, s_obj);
        out.style = if (std.mem.eql(u8, name, "Fly"))
            (if (out.motion == .inward) .cover else .uncover)
        else
            transition_styles.get(name) orelse .replace;
    }
    return out;
}
