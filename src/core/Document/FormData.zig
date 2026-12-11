//! Form data: each field's value keyed by its full name, saved as FDF or XFDF and filled
//! back in from either, as Acrobat's Export and Import Data. MuPDF names, reads and sets
//! fields (pdf_load_field_name, pdf_field_value, pdf_lookup_field, pdf_set_field_value),
//! writes PDF strings and names, and parses both files, but has no call to write either
//! file nor to fill a form from one: that part is ours, to drop should MuPDF gain such
//! calls.

const std = @import("std");
const Allocator = std.mem.Allocator;
const mc = @import("mupdf_c");
const mupdf = @import("../mupdf.zig");

pub const Error = mupdf.Error || Allocator.Error;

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

    fn deinit(e: Entry, allocator: Allocator) void {
        allocator.free(e.name);
        allocator.free(e.value);
    }
};

pub fn freeEntries(allocator: Allocator, entries: []Entry) void {
    for (entries) |e| e.deinit(allocator);
    allocator.free(entries);
}

/// Entries gathered so far, and the full name of the field being read
const Builder = struct {
    allocator: Allocator,
    list: std.ArrayList(Entry) = .empty,
    /// The current field's name parts, joined by dots
    path: std.ArrayList(u8) = .empty,

    fn deinit(b: *Builder) void {
        for (b.list.items) |e| e.deinit(b.allocator);
        b.list.deinit(b.allocator);
        b.path.deinit(b.allocator);
    }

    /// Owned by the caller
    fn finish(b: *Builder) Allocator.Error![]Entry {
        b.path.deinit(b.allocator);
        return b.list.toOwnedSlice(b.allocator);
    }

    /// Descend into field `part`; returns the length to `leave` back to
    fn enter(b: *Builder, part: []const u8) Allocator.Error!usize {
        const len = b.path.items.len;
        if (len > 0) try b.path.append(b.allocator, '.');
        try b.path.appendSlice(b.allocator, part);
        return len;
    }

    fn leave(b: *Builder, len: usize) void {
        b.path.shrinkRetainingCapacity(len);
    }

    /// `value` for the current field
    fn add(b: *Builder, value: []const u8, button: bool) Allocator.Error!void {
        return b.addNamed(b.path.items, value, button);
    }

    fn addNamed(b: *Builder, name: []const u8, value: []const u8, button: bool) Allocator.Error!void {
        const n = try b.allocator.dupeSentinel(u8, name, 0);
        errdefer b.allocator.free(n);
        const v = try b.allocator.dupeSentinel(u8, value, 0);
        errdefer b.allocator.free(v);
        try b.list.append(b.allocator, .{ .name = n, .value = v, .button = button });
    }
};

/// Fields nest no deeper than this; deeper is taken for a loop
const MAX_DEPTH = 32;

/// Whether a field of widget type `t` holds data, and if so whether as a button's state;
/// push buttons and signatures hold none
fn holdsData(t: c_int) ?bool {
    return switch (t) {
        mc.PDF_WIDGET_TYPE_TEXT, mc.PDF_WIDGET_TYPE_COMBOBOX, mc.PDF_WIDGET_TYPE_LISTBOX => false,
        mc.PDF_WIDGET_TYPE_CHECKBOX, mc.PDF_WIDGET_TYPE_RADIOBUTTON => true,
        else => null,
    };
}

// ---------------- Reading a form ----------------

/// Every text, choice, checkbox and radio button field of `pdf`, in form order.
/// Free with `freeEntries`.
pub fn collect(fz: *mc.fz_context, pdf: *mc.pdf_document, allocator: Allocator) Error![]Entry {
    var b: Builder = .{ .allocator = allocator };
    errdefer b.deinit();
    const fields = try mupdf.formFields(fz, pdf);
    for (0..try mupdf.arrayLen(fz, fields)) |i| try collectField(fz, &b, try mupdf.arrayGet(fz, fields, i), 0);
    return b.finish();
}

fn collectField(fz: *mc.fz_context, b: *Builder, field: ?*mupdf.Obj, depth: usize) Error!void {
    if (depth > MAX_DEPTH) return;
    // Kids with names are fields of their own; without, the field's widgets
    const kids = try mupdf.get(fz, field, "Kids");
    var named_kids = false;
    for (0..try mupdf.arrayLen(fz, kids)) |i| {
        const kid = try mupdf.arrayGet(fz, kids, i);
        if (try mupdf.get(fz, kid, "T") == null) continue;
        named_kids = true;
        try collectField(fz, b, kid, depth + 1);
    }
    if (named_kids) return;

    const button = holdsData(try mupdf.call(fz, .pdf_field_type, .{field})) orelse return;
    const full_name = try mupdf.call(fz, .pdf_load_field_name, .{field});
    defer mc.fz_free(fz, full_name);
    const raw = try mupdf.call(fz, .pdf_field_value, .{field});
    const text: []const u8 = if (raw == null) "" else std.mem.span(raw);
    try b.addNamed(std.mem.span(full_name), if (button and text.len == 0) "Off" else text, button);
}

// ---------------- Writing ----------------

/// `entries` as `format`, naming `pdf_name` as the document they came from
pub fn write(fz: *mc.fz_context, allocator: Allocator, entries: []const Entry, format: Format, pdf_name: []const u8) Error![]u8 {
    // Grouped by name parts, as both formats nest a parent's fields in it
    const sorted = try allocator.dupe(Entry, entries);
    defer allocator.free(sorted);
    std.mem.sort(Entry, sorted, {}, lessByParts);

    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    const w: Writer = .{ .fz = fz, .allocator = allocator, .out = &out.writer, .format = format };
    w.document(sorted, pdf_name) catch |e| return switch (e) {
        error.WriteFailed => error.OutOfMemory,
        else => |other| other,
    };
    return out.toOwnedSlice();
}

const Writer = struct {
    fz: *mc.fz_context,
    allocator: Allocator,
    out: *std.Io.Writer,
    format: Format,

    const WriteError = Error || std.Io.Writer.Error;

    fn document(w: Writer, entries: []const Entry, pdf_name: []const u8) WriteError!void {
        switch (w.format) {
            .fdf => {
                // The binary comment marks the file as binary, as in PDF
                try w.out.writeAll("%FDF-1.2\n%\xe2\xe3\xcf\xd3\n1 0 obj\n<< /FDF << /F ");
                try w.string(pdf_name);
                try w.out.writeAll("\n/Fields [\n");
                try w.level(entries, 0);
                try w.out.writeAll("] >> >>\nendobj\ntrailer\n<< /Root 1 0 R >>\n%%EOF\n");
            },
            .xfdf => {
                try w.out.writeAll("<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<xfdf xmlns=\"http://ns.adobe.com/xfdf/\" xml:space=\"preserve\">\n<f href=\"");
                try w.xml(pdf_name);
                try w.out.writeAll("\"/>\n<fields>\n");
                try w.level(entries, 0);
                try w.out.writeAll("</fields>\n</xfdf>\n");
            },
        }
    }

    /// `entries`, sorted and sharing their name up to `from`, a field per name part there
    fn level(w: Writer, entries: []const Entry, from: usize) WriteError!void {
        var i: usize = 0;
        while (i < entries.len) {
            const part = partAt(entries[i].name, from);
            var j = i + 1;
            while (j < entries.len and std.mem.eql(u8, partAt(entries[j].name, from), part)) j += 1;
            const group = entries[i..j];
            // A field with this name, and fields under it. Names sort before the names
            // under them; of fields sharing a name, as a malformed form may have, the
            // first is taken.
            var leaves: usize = 0;
            while (leaves < group.len and group[leaves].name.len == from + part.len) leaves += 1;
            const leaf: ?Entry = if (leaves > 0) group[0] else null;
            const kids = group[leaves..];
            const next = from + part.len + 1;
            switch (w.format) {
                .fdf => {
                    try w.out.writeAll("<< /T ");
                    try w.string(part);
                    if (leaf) |e| {
                        try w.out.writeAll(" /V ");
                        if (e.button) try w.pdfName(e.value) else try w.string(e.value);
                    }
                    if (kids.len > 0) {
                        try w.out.writeAll(" /Kids [\n");
                        try w.level(kids, next);
                        try w.out.writeAll("]");
                    }
                    try w.out.writeAll(" >>\n");
                },
                .xfdf => {
                    try w.out.writeAll("<field name=\"");
                    try w.xml(part);
                    try w.out.writeAll("\">");
                    if (leaf) |e| {
                        try w.out.writeAll("<value>");
                        try w.xml(e.value);
                        try w.out.writeAll("</value>");
                    }
                    if (kids.len > 0) {
                        try w.out.writeAll("\n");
                        try w.level(kids, next);
                    }
                    try w.out.writeAll("</field>\n");
                },
            }
            i = j;
        }
    }

    /// A PDF text string, as MuPDF writes one
    fn string(w: Writer, s: []const u8) WriteError!void {
        const z = try w.allocator.dupeSentinel(u8, s, 0);
        defer w.allocator.free(z);
        const o = (try mupdf.call(w.fz, .pdf_new_text_string, .{z.ptr})).?;
        defer mc.pdf_drop_obj(w.fz, o);
        try w.obj(o);
    }

    fn pdfName(w: Writer, s: [:0]const u8) WriteError!void {
        const o = (try mupdf.call(w.fz, .pdf_new_name, .{s.ptr})).?;
        defer mc.pdf_drop_obj(w.fz, o);
        try w.obj(o);
    }

    fn obj(w: Writer, o: *mupdf.Obj) WriteError!void {
        var len: usize = 0;
        const text = (try mupdf.call(w.fz, .pdf_sprint_obj, .{ null, 0, &len, o, 1, 1 })).?;
        defer mc.fz_free(w.fz, text);
        try w.out.writeAll(text[0..len]);
    }

    fn xml(w: Writer, s: []const u8) WriteError!void {
        for (s) |ch| switch (ch) {
            '&' => try w.out.writeAll("&amp;"),
            '<' => try w.out.writeAll("&lt;"),
            '>' => try w.out.writeAll("&gt;"),
            '"' => try w.out.writeAll("&quot;"),
            '\r' => try w.out.writeAll("&#13;"),
            else => try w.out.writeByte(ch),
        };
    }
};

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

// ---------------- Reading a file ----------------

/// The values in FDF or XFDF `bytes`, whichever they are. Free with `freeEntries`.
pub fn parse(fz: *mc.fz_context, allocator: Allocator, bytes: []const u8) Error![]Entry {
    var b: Builder = .{ .allocator = allocator };
    errdefer b.deinit();
    const start = std.mem.trimStart(u8, bytes, " \t\r\n\xef\xbb\xbf");
    if (std.mem.startsWith(u8, start, "%FDF") or std.mem.startsWith(u8, start, "%PDF")) {
        try parseFdf(fz, &b, bytes);
    } else if (std.mem.startsWith(u8, start, "<")) {
        try parseXfdf(fz, &b, bytes);
    } else return mupdf.fail(fz, "Not an FDF or XFDF file");
    return b.finish();
}

fn parseFdf(fz: *mc.fz_context, b: *Builder, bytes: []const u8) Error!void {
    const stream = (try mupdf.call(fz, .fz_open_memory, .{ bytes.ptr, bytes.len })).?;
    defer mc.fz_drop_stream(fz, stream);
    const fdf: *mc.pdf_document = (try mupdf.call(fz, .pdf_open_document_with_stream, .{stream})).?;
    defer mc.pdf_drop_document(fz, fdf);
    const fields = try mupdf.getPath(fz, try mupdf.call(fz, .pdf_trailer, .{fdf}), "Root/FDF/Fields");
    for (0..try mupdf.arrayLen(fz, fields)) |i| try parseFdfField(fz, b, try mupdf.arrayGet(fz, fields, i), 0);
}

fn parseFdfField(fz: *mc.fz_context, b: *Builder, field: ?*mupdf.Obj, depth: usize) Error!void {
    if (depth > MAX_DEPTH) return;
    const len = try b.enter(std.mem.span(try mupdf.call(fz, .pdf_dict_get_text_string, .{ field, mupdf.pdfName("T") })));
    defer b.leave(len);
    // A name for a checkbox or radio button, else text. A list box's several entries,
    // and text in a stream, are left out rather than read as an empty value.
    if (try mupdf.get(fz, field, "V")) |v| {
        if (try mupdf.call(fz, .pdf_is_name, .{v}) != 0) {
            try b.add(try mupdf.toName(fz, v), true);
        } else if (try mupdf.call(fz, .pdf_is_string, .{v}) != 0) {
            try b.add(std.mem.span(try mupdf.call(fz, .pdf_to_text_string, .{v})), false);
        }
    }
    const kids = try mupdf.get(fz, field, "Kids");
    for (0..try mupdf.arrayLen(fz, kids)) |i| try parseFdfField(fz, b, try mupdf.arrayGet(fz, kids, i), depth + 1);
}

fn parseXfdf(fz: *mc.fz_context, b: *Builder, bytes: []const u8) Error!void {
    const buf = (try mupdf.call(fz, .fz_new_buffer_from_copied_data, .{ bytes.ptr, bytes.len })).?;
    defer mc.fz_drop_buffer(fz, buf);
    const xml = (try mupdf.call(fz, .fz_parse_xml, .{ buf, @as(c_int, 1) })).?;
    defer mc.fz_drop_xml(fz, xml);
    const root = mc.fz_xml_find_dfs(mc.fz_xml_root(xml), "xfdf", null, null) orelse return mupdf.fail(fz, "Not an XFDF file");
    const fields = mc.fz_xml_find_down(root, "fields") orelse return;
    try parseXfdfFields(b, fields, 0);
}

fn parseXfdfFields(b: *Builder, parent: *mc.fz_xml, depth: usize) Error!void {
    if (depth > MAX_DEPTH) return;
    var node = mc.fz_xml_find_down(parent, "field");
    while (node) |field| : (node = mc.fz_xml_find_next(field, "field")) {
        const len = try b.enter(if (mc.fz_xml_att(field, "name")) |n| std.mem.span(n) else "");
        defer b.leave(len);
        if (mc.fz_xml_find_down(field, "value")) |v| {
            var text: std.ArrayList(u8) = .empty;
            defer text.deinit(b.allocator);
            var child = mc.fz_xml_down(v);
            while (child) |ch| : (child = mc.fz_xml_next(ch)) {
                if (mc.fz_xml_text(ch)) |t| try text.appendSlice(b.allocator, std.mem.span(t));
            }
            try b.add(text.items, false);
        }
        try parseXfdfFields(b, field, depth + 1);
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
    const fields = try mupdf.formFields(fz, pdf);
    for (entries) |e| {
        if (try fillField(fz, pdf, fields, e)) result.filled += 1 else result.skipped += 1;
    }
    if (result.filled > 0) try mupdf.redrawWidgets(fz, pdf, null);
    return result;
}

fn fillField(fz: *mc.fz_context, pdf: *mc.pdf_document, fields: ?*mupdf.Obj, e: Entry) mupdf.Error!bool {
    const field = try mupdf.call(fz, .pdf_lookup_field, .{ fields, e.name.ptr }) orelse return false;
    const button = holdsData(try mupdf.call(fz, .pdf_field_type, .{field})) orelse return false;
    // A button takes "Off" or one of its on states; MuPDF turns any other value off yet
    // stores it
    const value: [:0]const u8 = if (button and e.value.len == 0) "Off" else e.value;
    if (button and !std.mem.eql(u8, value, "Off") and !try hasOnState(fz, field, value, 0)) return false;
    // Scripts are not run
    if (try mupdf.call(fz, .pdf_set_field_value, .{ pdf, field, value.ptr, @as(c_int, 1) }) == 0) return false;
    // MuPDF stores a button's state as text (a TODO in update_field_value); PDF wants a
    // name
    if (button) {
        const state = (try mupdf.call(fz, .pdf_new_name, .{value.ptr})).?;
        defer mc.pdf_drop_obj(fz, state);
        try mupdf.call(fz, .pdf_dict_put, .{ field, mupdf.pdfName("V"), state });
    }
    return true;
}

/// Whether one of button field `field`'s widgets has on state `value`
fn hasOnState(fz: *mc.fz_context, field: ?*mupdf.Obj, value: [:0]const u8, depth: usize) mupdf.Error!bool {
    if (depth > MAX_DEPTH) return false;
    const kids = try mupdf.get(fz, field, "Kids") orelse
        return std.mem.eql(u8, try mupdf.toName(fz, try mupdf.call(fz, .pdf_button_field_on_state, .{field})), value);
    for (0..try mupdf.arrayLen(fz, kids)) |i| {
        if (try hasOnState(fz, try mupdf.arrayGet(fz, kids, i), value, depth + 1)) return true;
    }
    return false;
}
