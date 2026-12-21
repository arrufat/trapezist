//! XML DOM reading helpers (via MuPDF) and shared XML text/namespace/escaping utilities.

const std = @import("std");
const Allocator = std.mem.Allocator;

const mc = @import("mupdf_c");
const mupdf = @import("mupdf.zig");

/// Escaping options for `writeEscaped` and `appendEscaped`.
pub const EscapeOptions = struct {
    /// Also escape `"` as `&quot;` (for XML attribute values).
    quote: bool = false,
    /// Also escape `\r` as `&#13;`.
    cr: bool = false,
};

fn escapeEntity(ch: u8, opts: EscapeOptions) ?[]const u8 {
    return switch (ch) {
        '&' => "&amp;",
        '<' => "&lt;",
        '>' => "&gt;",
        '"' => if (opts.quote) "&quot;" else null,
        '\r' => if (opts.cr) "&#13;" else null,
        else => null,
    };
}

/// Writes XML-escaped `text` to `w`.
pub fn writeEscaped(w: *std.Io.Writer, text: []const u8, opts: EscapeOptions) std.Io.Writer.Error!void {
    for (text) |ch| {
        if (escapeEntity(ch, opts)) |ent| try w.writeAll(ent) else try w.writeByte(ch);
    }
}

/// Appends XML-escaped `text` to `out`.
pub fn appendEscaped(allocator: Allocator, out: *std.ArrayList(u8), text: []const u8, opts: EscapeOptions) Allocator.Error!void {
    for (text) |ch| {
        if (escapeEntity(ch, opts)) |ent| try out.appendSlice(allocator, ent) else try out.append(allocator, ch);
    }
}

/// XML whitespace (narrower than `std.ascii.isWhitespace`).
pub fn isSpace(ch: u8) bool {
    return ch == ' ' or ch == '\t' or ch == '\r' or ch == '\n';
}

/// Advances `from` past XML whitespace characters.
pub fn skipSpace(xml: []const u8, from: usize) usize {
    var p = from;
    while (p < xml.len and isSpace(xml[p])) p += 1;
    return p;
}

/// Byte span of the quoted value of an attribute whose name ends at `at`.
pub fn attributeValue(xml: []const u8, at: usize) ?[2]usize {
    var p = skipSpace(xml, at);
    if (p >= xml.len or xml[p] != '=') return null;
    p = skipSpace(xml, p + 1);
    if (p >= xml.len or (xml[p] != '"' and xml[p] != '\'')) return null;
    const end = std.mem.findScalarPos(u8, xml, p + 1, xml[p]) orelse return null;
    return .{ p + 1, end };
}

/// Whether `prefix` is bound to `namespace` via `xmlns:<prefix>=` in `xml`.
pub fn hasNamespacePrefix(xml: []const u8, prefix: []const u8, namespace: []const u8) bool {
    var cur: usize = 0;
    while (std.mem.findPos(u8, xml, cur, "xmlns:")) |at| {
        cur = at + "xmlns:".len;
        if (!std.mem.startsWith(u8, xml[cur..], prefix)) continue;
        const value = attributeValue(xml, cur + prefix.len) orelse continue;
        if (std.mem.eql(u8, xml[value[0]..value[1]], namespace)) return true;
    }
    return false;
}

/// Prefix bound to `namespace` via `xmlns:<prefix>=` in `xml`, or null.
pub fn prefixFor(xml: []const u8, namespace: []const u8) ?[]const u8 {
    var from: usize = 0;
    while (std.mem.findPos(u8, xml, from, namespace)) |at| : (from = at + namespace.len) {
        if (at < 2 or (xml[at - 1] != '"' and xml[at - 1] != '\'')) continue;
        const before = std.mem.trimEnd(u8, xml[0 .. at - 1], " \t\r\n");
        if (before.len == 0 or before[before.len - 1] != '=') continue;
        const attr_end = std.mem.trimEnd(u8, before[0 .. before.len - 1], " \t\r\n");
        var s = attr_end.len;
        while (s > 0 and !std.ascii.isWhitespace(attr_end[s - 1])) s -= 1;
        const attr = attr_end[s..];
        if (std.mem.startsWith(u8, attr, "xmlns:")) return attr["xmlns:".len..];
    }
    return null;
}

/// Trimmed text of every `tag` element under `parent` joined by `sep` (first only if `sep` is empty).
pub fn joined(allocator: Allocator, parent: ?*mc.fz_xml, tag: [*:0]const u8, sep: []const u8) Allocator.Error!?[:0]u8 {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    var element = mc.fz_xml_find_dfs(parent, tag, null, null);
    while (element) |e| : (element = mc.fz_xml_find_next_dfs_top(e, tag, null, null, parent)) {
        const start = out.items.len;
        if (start > 0) try out.appendSlice(allocator, sep);
        const text_start = out.items.len;
        try appendText(allocator, &out, e);
        const text = std.mem.trim(u8, out.items[text_start..], " \t\r\n");
        if (text.len == 0) {
            out.shrinkRetainingCapacity(start);
            continue;
        }
        std.mem.copyForwards(u8, out.items[text_start..], text);
        out.shrinkRetainingCapacity(text_start + text.len);
        if (sep.len == 0) break;
    }
    if (out.items.len == 0) return null;
    return try out.toOwnedSliceSentinel(allocator, 0);
}

/// Appends all descendant text nodes of `element` to `out`.
pub fn appendText(allocator: Allocator, out: *std.ArrayList(u8), element: *mc.fz_xml) Allocator.Error!void {
    var child = mc.fz_xml_down(element);
    while (child) |ch| : (child = mc.fz_xml_next(ch)) {
        if (mc.fz_xml_text(ch)) |text| {
            try out.appendSlice(allocator, std.mem.span(text));
        } else try appendText(allocator, out, ch);
    }
}

/// Trimmed text of a single leaf XML element, borrowing from the parsed tree.
pub fn elementText(element: ?*mc.fz_xml) []const u8 {
    const t = mc.fz_xml_text(mc.fz_xml_down(element)) orelse return "";
    return std.mem.trim(u8, std.mem.span(t), &std.ascii.whitespace);
}

/// Trimmed text of the first `tag` descendant within `top`, borrowing from the parsed tree.
pub fn firstText(top: *mc.fz_xml, tag: [*:0]const u8) []const u8 {
    return elementText(mc.fz_xml_find_dfs_top(top, tag, null, null, top));
}

/// Parses archive entry `name` as XML; caller drops returned tree with `fz_drop_xml`. Returns null if missing or invalid.
pub fn parseEntry(fz: *mupdf.Context, zip: *mc.fz_archive, name: [*:0]const u8) ?*mc.fz_xml {
    return mupdf.call(fz, .fz_try_parse_xml_archive_entry, .{ zip, name, @as(c_int, 0) }) catch null;
}
