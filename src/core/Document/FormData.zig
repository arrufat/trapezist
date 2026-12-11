//! Form data: each field's value keyed by its full name, saved as FDF or XFDF and filled
//! back in from either, as Acrobat's Export and Import Data. MuPDF names, reads and sets
//! fields (pdf_load_field_name, pdf_field_value, pdf_lookup_field, pdf_set_field_value)
//! and parses both files, but has no call to write them nor to fill a form from one: that
//! part is ours, to drop should MuPDF gain such calls.

const std = @import("std");
const Allocator = std.mem.Allocator;
const mc = @import("mupdf_c");
const mupdf = @import("../mupdf.zig");

pub const Format = enum {
    /// PDF syntax, Acrobat's default
    fdf,
    /// XML
    xfdf,
};

pub const Entry = struct {
    /// Full name, its parts joined by dots
    name: [:0]u8,
    /// Text, a choice's entry, or a checkbox or radio button's state ("Off" or its on
    /// state)
    value: [:0]u8,
    /// A checkbox or radio button, whose value FDF writes as a name
    button: bool = false,
};

pub fn freeEntries(allocator: Allocator, entries: []Entry) void {
    for (entries) |e| {
        allocator.free(e.name);
        allocator.free(e.value);
    }
    allocator.free(entries);
}

/// Fields nest no deeper than this; deeper is taken for a loop
const MAX_DEPTH = 32;

// ---------------- Reading a form ----------------

/// Every text, choice, checkbox and radio button field of `pdf`, in form order.
/// Free with `freeEntries`.
pub fn collect(fz: *mc.fz_context, pdf: *mc.pdf_document, allocator: Allocator) (mupdf.Error || Allocator.Error)![]Entry {
    var list: std.ArrayList(Entry) = .empty;
    errdefer {
        for (list.items) |e| {
            allocator.free(e.name);
            allocator.free(e.value);
        }
        list.deinit(allocator);
    }
    const fields = try mupdf.getPath(fz, try mupdf.call(fz, .pdf_trailer, .{pdf}), "Root/AcroForm/Fields");
    for (0..try mupdf.arrayLen(fz, fields)) |i| {
        try collectField(fz, allocator, &list, try mupdf.arrayGet(fz, fields, i), 0);
    }
    return list.toOwnedSlice(allocator);
}

fn collectField(fz: *mc.fz_context, allocator: Allocator, list: *std.ArrayList(Entry), field: ?*mupdf.Obj, depth: usize) (mupdf.Error || Allocator.Error)!void {
    if (depth > MAX_DEPTH) return;
    // Kids with names are fields of their own; without, the field's widgets
    const kids = try mupdf.get(fz, field, "Kids");
    var named_kids = false;
    for (0..try mupdf.arrayLen(fz, kids)) |i| {
        const kid = try mupdf.arrayGet(fz, kids, i);
        if (try mupdf.get(fz, kid, "T") == null) continue;
        named_kids = true;
        try collectField(fz, allocator, list, kid, depth + 1);
    }
    if (named_kids) return;

    const button = switch (try mupdf.call(fz, .pdf_field_type, .{field})) {
        mc.PDF_WIDGET_TYPE_TEXT, mc.PDF_WIDGET_TYPE_COMBOBOX, mc.PDF_WIDGET_TYPE_LISTBOX => false,
        mc.PDF_WIDGET_TYPE_CHECKBOX, mc.PDF_WIDGET_TYPE_RADIOBUTTON => true,
        // Push buttons and signatures hold no data
        else => return,
    };
    const full_name = try mupdf.call(fz, .pdf_load_field_name, .{field});
    defer mc.fz_free(fz, full_name);
    const name = try allocator.dupeSentinel(u8, std.mem.span(full_name), 0);
    errdefer allocator.free(name);
    const raw = try mupdf.call(fz, .pdf_field_value, .{field});
    const text: []const u8 = if (raw == null) "" else std.mem.span(raw);
    const value = try allocator.dupeSentinel(u8, if (button and text.len == 0) "Off" else text, 0);
    errdefer allocator.free(value);
    try list.append(allocator, .{ .name = name, .value = value, .button = button });
}

// ---------------- Writing ----------------

/// `entries` as `format`, naming `pdf_name` as the document they came from
pub fn write(allocator: Allocator, entries: []const Entry, format: Format, pdf_name: []const u8) Allocator.Error![]u8 {
    // Grouped by name parts, as both formats nest a parent's fields in it
    const sorted = try allocator.dupe(Entry, entries);
    defer allocator.free(sorted);
    std.mem.sort(Entry, sorted, {}, lessByParts);

    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    const w = &out.writer;
    writeAll(w, sorted, format, pdf_name) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

fn writeAll(w: *std.Io.Writer, entries: []const Entry, format: Format, pdf_name: []const u8) std.Io.Writer.Error!void {
    switch (format) {
        .fdf => {
            // The binary comment marks the file as binary, as in PDF
            try w.writeAll("%FDF-1.2\n%\xe2\xe3\xcf\xd3\n1 0 obj\n<< /FDF << /F ");
            try writePdfString(w, pdf_name);
            try w.writeAll("\n/Fields [\n");
            try writeLevel(w, entries, 0, .fdf);
            try w.writeAll("] >> >>\nendobj\ntrailer\n<< /Root 1 0 R >>\n%%EOF\n");
        },
        .xfdf => {
            try w.writeAll("<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<xfdf xmlns=\"http://ns.adobe.com/xfdf/\" xml:space=\"preserve\">\n<f href=\"");
            try writeXml(w, pdf_name);
            try w.writeAll("\"/>\n<fields>\n");
            try writeLevel(w, entries, 0, .xfdf);
            try w.writeAll("</fields>\n</xfdf>\n");
        },
    }
}

/// The name part of `name` starting at `from`
fn partAt(name: []const u8, from: usize) []const u8 {
    const rest = name[from..];
    return rest[0 .. std.mem.findScalar(u8, rest, '.') orelse rest.len];
}

fn lessByParts(_: void, a: Entry, b: Entry) bool {
    var ia = std.mem.splitScalar(u8, a.name, '.');
    var ib = std.mem.splitScalar(u8, b.name, '.');
    while (true) {
        const pa = ia.next() orelse return ib.peek() != null;
        const pb = ib.next() orelse return false;
        switch (std.mem.order(u8, pa, pb)) {
            .lt => return true,
            .gt => return false,
            .eq => {},
        }
    }
}

/// `entries`, sorted and sharing their name up to `from`, a field per name part there
fn writeLevel(w: *std.Io.Writer, entries: []const Entry, from: usize, format: Format) std.Io.Writer.Error!void {
    var i: usize = 0;
    while (i < entries.len) {
        const part = partAt(entries[i].name, from);
        var j = i + 1;
        while (j < entries.len and std.mem.eql(u8, partAt(entries[j].name, from), part)) j += 1;
        const group = entries[i..j];
        const next = from + part.len + 1;
        // A field with this name, and fields under it
        const leaf: ?Entry = if (group[0].name.len == from + part.len) group[0] else null;
        const kids = if (leaf != null) group[1..] else group;
        switch (format) {
            .fdf => {
                try w.writeAll("<< /T ");
                try writePdfString(w, part);
                if (leaf) |e| {
                    try w.writeAll(" /V ");
                    if (e.button) try writePdfName(w, e.value) else try writePdfString(w, e.value);
                }
                if (kids.len > 0) {
                    try w.writeAll(" /Kids [\n");
                    try writeLevel(w, kids, next, format);
                    try w.writeAll("]");
                }
                try w.writeAll(" >>\n");
            },
            .xfdf => {
                try w.writeAll("<field name=\"");
                try writeXml(w, part);
                try w.writeAll("\">");
                if (leaf) |e| {
                    try w.writeAll("<value>");
                    try writeXml(w, e.value);
                    try w.writeAll("</value>");
                }
                if (kids.len > 0) {
                    try w.writeAll("\n");
                    try writeLevel(w, kids, next, format);
                }
                try w.writeAll("</field>\n");
            },
        }
        i = j;
    }
}

/// A PDF string: literal for printable ASCII, else UTF-16BE in hex with its mark
fn writePdfString(w: *std.Io.Writer, s: []const u8) std.Io.Writer.Error!void {
    const ascii = for (s) |ch| {
        if (ch < 0x20 or ch > 0x7e) break false;
    } else true;
    if (ascii or !std.unicode.utf8ValidateSlice(s)) {
        try w.writeByte('(');
        for (s) |ch| switch (ch) {
            '(', ')', '\\' => try w.print("\\{c}", .{ch}),
            '\n' => try w.writeAll("\\n"),
            '\r' => try w.writeAll("\\r"),
            else => try w.writeByte(ch),
        };
        return w.writeByte(')');
    }
    try w.writeAll("<FEFF");
    var it = std.unicode.Utf8View.initUnchecked(s).iterator();
    while (it.nextCodepoint()) |cp| {
        if (cp < 0x10000) {
            try w.print("{X:0>4}", .{cp});
        } else {
            const v = cp - 0x10000;
            try w.print("{X:0>4}{X:0>4}", .{ 0xD800 + (v >> 10), 0xDC00 + (v & 0x3FF) });
        }
    }
    try w.writeByte('>');
}

/// A PDF name, escaping what a name can't hold as #xx
fn writePdfName(w: *std.Io.Writer, s: []const u8) std.Io.Writer.Error!void {
    try w.writeByte('/');
    for (s) |ch| switch (ch) {
        0...0x20, 0x7f...0xff, '#', '/', '%', '(', ')', '<', '>', '[', ']', '{', '}' => try w.print("#{X:0>2}", .{ch}),
        else => try w.writeByte(ch),
    };
}

fn writeXml(w: *std.Io.Writer, s: []const u8) std.Io.Writer.Error!void {
    for (s) |ch| switch (ch) {
        '&' => try w.writeAll("&amp;"),
        '<' => try w.writeAll("&lt;"),
        '>' => try w.writeAll("&gt;"),
        '"' => try w.writeAll("&quot;"),
        '\r' => try w.writeAll("&#13;"),
        else => try w.writeByte(ch),
    };
}

// ---------------- Reading a file ----------------

/// The values in FDF or XFDF `bytes`, whichever they are. Free with `freeEntries`.
pub fn parse(fz: *mc.fz_context, allocator: Allocator, bytes: []const u8) (mupdf.Error || Allocator.Error)![]Entry {
    var list: std.ArrayList(Entry) = .empty;
    errdefer {
        for (list.items) |e| {
            allocator.free(e.name);
            allocator.free(e.value);
        }
        list.deinit(allocator);
    }
    const start = std.mem.trimStart(u8, bytes, " \t\r\n\xef\xbb\xbf");
    if (std.mem.startsWith(u8, start, "%FDF") or std.mem.startsWith(u8, start, "%PDF")) {
        try parseFdf(fz, allocator, &list, bytes);
    } else if (std.mem.startsWith(u8, start, "<")) {
        try parseXfdf(fz, allocator, &list, bytes);
    } else return mupdf.fail(fz, "Not an FDF or XFDF file");
    return list.toOwnedSlice(allocator);
}

fn parseFdf(fz: *mc.fz_context, allocator: Allocator, list: *std.ArrayList(Entry), bytes: []const u8) (mupdf.Error || Allocator.Error)!void {
    const stream = (try mupdf.call(fz, .fz_open_memory, .{ bytes.ptr, bytes.len })).?;
    defer mc.fz_drop_stream(fz, stream);
    const fdf: *mc.pdf_document = (try mupdf.call(fz, .pdf_open_document_with_stream, .{stream})).?;
    defer mc.pdf_drop_document(fz, fdf);
    const fields = try mupdf.getPath(fz, try mupdf.call(fz, .pdf_trailer, .{fdf}), "Root/FDF/Fields");
    for (0..try mupdf.arrayLen(fz, fields)) |i| {
        try parseFdfField(fz, allocator, list, try mupdf.arrayGet(fz, fields, i), "", 0);
    }
}

fn parseFdfField(fz: *mc.fz_context, allocator: Allocator, list: *std.ArrayList(Entry), field: ?*mupdf.Obj, parent: []const u8, depth: usize) (mupdf.Error || Allocator.Error)!void {
    if (depth > MAX_DEPTH) return;
    const part = std.mem.span(try mupdf.call(fz, .pdf_dict_get_text_string, .{ field, mupdf.pdfName("T") }));
    const name = if (parent.len == 0)
        try allocator.dupeSentinel(u8, part, 0)
    else
        try std.fmt.allocPrintSentinel(allocator, "{s}.{s}", .{ parent, part }, 0);
    defer allocator.free(name);

    if (try mupdf.get(fz, field, "V")) |v| {
        // A name for a checkbox or radio button, else text; a list box's several
        // entries are not kept
        const is_name = mc.pdf_is_name(fz, v) != 0;
        const text: []const u8 = if (is_name)
            try mupdf.toName(fz, v)
        else
            std.mem.span(try mupdf.call(fz, .pdf_to_text_string, .{v}));
        const value = try allocator.dupeSentinel(u8, text, 0);
        errdefer allocator.free(value);
        const owned = try allocator.dupeSentinel(u8, name, 0);
        errdefer allocator.free(owned);
        try list.append(allocator, .{ .name = owned, .value = value, .button = is_name });
    }
    const kids = try mupdf.get(fz, field, "Kids");
    for (0..try mupdf.arrayLen(fz, kids)) |i| {
        try parseFdfField(fz, allocator, list, try mupdf.arrayGet(fz, kids, i), name, depth + 1);
    }
}

fn parseXfdf(fz: *mc.fz_context, allocator: Allocator, list: *std.ArrayList(Entry), bytes: []const u8) (mupdf.Error || Allocator.Error)!void {
    const buf = (try mupdf.call(fz, .fz_new_buffer_from_copied_data, .{ bytes.ptr, bytes.len })).?;
    defer mc.fz_drop_buffer(fz, buf);
    const xml = (try mupdf.call(fz, .fz_parse_xml, .{ buf, @as(c_int, 1) })).?;
    defer mc.fz_drop_xml(fz, xml);
    const root = mc.fz_xml_find_dfs(mc.fz_xml_root(xml), "xfdf", null, null) orelse return mupdf.fail(fz, "Not an XFDF file");
    const fields = mc.fz_xml_find_down(root, "fields") orelse return;
    try parseXfdfFields(fz, allocator, list, fields, "", 0);
}

fn parseXfdfFields(fz: *mc.fz_context, allocator: Allocator, list: *std.ArrayList(Entry), parent_node: *mc.fz_xml, parent: []const u8, depth: usize) (mupdf.Error || Allocator.Error)!void {
    if (depth > MAX_DEPTH) return;
    var node = mc.fz_xml_find_down(parent_node, "field");
    while (node) |field| : (node = mc.fz_xml_find_next(field, "field")) {
        const part: []const u8 = if (mc.fz_xml_att(field, "name")) |n| std.mem.span(n) else "";
        const name = if (parent.len == 0)
            try allocator.dupeSentinel(u8, part, 0)
        else
            try std.fmt.allocPrintSentinel(allocator, "{s}.{s}", .{ parent, part }, 0);
        defer allocator.free(name);
        if (mc.fz_xml_find_down(field, "value")) |v| {
            var text: std.ArrayList(u8) = .empty;
            defer text.deinit(allocator);
            var child = mc.fz_xml_down(v);
            while (child) |ch| : (child = mc.fz_xml_next(ch)) {
                if (mc.fz_xml_text(ch)) |t| try text.appendSlice(allocator, std.mem.span(t));
            }
            const value = try allocator.dupeSentinel(u8, text.items, 0);
            errdefer allocator.free(value);
            const owned = try allocator.dupeSentinel(u8, name, 0);
            errdefer allocator.free(owned);
            try list.append(allocator, .{ .name = owned, .value = value });
        }
        try parseXfdfFields(fz, allocator, list, field, name, depth + 1);
    }
}

// ---------------- Filling a form ----------------

pub const Filled = struct {
    /// Values given to fields
    filled: usize = 0,
    /// Values for fields the form doesn't have, or can't take
    skipped: usize = 0,
};

/// Give `pdf`'s fields the values of `entries` with their names
pub fn fill(fz: *mc.fz_context, pdf: *mc.pdf_document, entries: []const Entry) mupdf.Error!Filled {
    var result: Filled = .{};
    const fields = try mupdf.getPath(fz, try mupdf.call(fz, .pdf_trailer, .{pdf}), "Root/AcroForm/Fields");
    for (entries) |e| {
        const field = try mupdf.call(fz, .pdf_lookup_field, .{ fields, e.name.ptr }) orelse {
            result.skipped += 1;
            continue;
        };
        const t = try mupdf.call(fz, .pdf_field_type, .{field});
        const button = t == mc.PDF_WIDGET_TYPE_CHECKBOX or t == mc.PDF_WIDGET_TYPE_RADIOBUTTON;
        const text = t == mc.PDF_WIDGET_TYPE_TEXT or t == mc.PDF_WIDGET_TYPE_COMBOBOX or t == mc.PDF_WIDGET_TYPE_LISTBOX;
        if (!button and !text) {
            result.skipped += 1;
            continue;
        }
        // Scripts are not run
        if (try mupdf.call(fz, .pdf_set_field_value, .{ pdf, field, e.value.ptr, @as(c_int, 1) }) == 0) {
            result.skipped += 1;
            continue;
        }
        // MuPDF stores a button's state as text (a TODO in update_field_value); PDF
        // wants a name
        if (button) {
            const state = (try mupdf.call(fz, .pdf_new_name, .{e.value.ptr})).?;
            defer mc.pdf_drop_obj(fz, state);
            try mupdf.call(fz, .pdf_dict_put, .{ field, mupdf.pdfName("V"), state });
        }
        result.filled += 1;
    }
    // Redraw the fields on every page
    const pages: usize = @intCast(try mupdf.call(fz, .pdf_count_pages, .{pdf}));
    for (0..pages) |i| {
        const page = (try mupdf.call(fz, .pdf_load_page, .{ pdf, @as(c_int, @intCast(i)) })).?;
        defer mc.pdf_drop_page(fz, page);
        try mupdf.call(fz, .pdf_update_page, .{page});
    }
    return result;
}

test "names group into nested fields, sorted by part" {
    const alloc = std.testing.allocator;
    var e = [_]Entry{
        .{ .name = @constCast("b"), .value = @constCast("x") },
        .{ .name = @constCast("a-z"), .value = @constCast("") },
        .{ .name = @constCast("a.c"), .value = @constCast("Off"), .button = true },
        .{ .name = @constCast("a.b"), .value = @constCast("caf\xc3\xa9 (1)") },
    };
    const fdf = try write(alloc, &e, .fdf, "f.pdf");
    defer alloc.free(fdf);
    try std.testing.expect(std.mem.find(u8, fdf, "<< /T (a) /Kids [\n<< /T (b) /V <FEFF00630061006600E90020002800310029> >>\n<< /T (c) /V /Off >>\n] >>\n<< /T (a-z) /V () >>\n<< /T (b) /V (x) >>\n") != null);
    const xfdf = try write(alloc, &e, .xfdf, "f&.pdf");
    defer alloc.free(xfdf);
    try std.testing.expect(std.mem.find(u8, xfdf, "<f href=\"f&amp;.pdf\"/>") != null);
    try std.testing.expect(std.mem.find(u8, xfdf, "<field name=\"a\">\n<field name=\"b\"><value>caf\xc3\xa9 (1)</value></field>\n") != null);
}
