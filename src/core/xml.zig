//! Reading what MuPDF parsed of XML: an EPUB's package, a comic's ComicInfo.xml, arXiv's
//! answers

const std = @import("std");
const Allocator = std.mem.Allocator;

const mc = @import("mupdf_c");
const mupdf = @import("mupdf.zig");

/// The text of every `tag` element under `parent`, in order, trimmed and joined with
/// `sep`; the first only if `sep` is empty. Null if none has any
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

/// The text under `element`, child elements' included
pub fn appendText(allocator: Allocator, out: *std.ArrayList(u8), element: *mc.fz_xml) Allocator.Error!void {
    var child = mc.fz_xml_down(element);
    while (child) |ch| : (child = mc.fz_xml_next(ch)) {
        if (mc.fz_xml_text(ch)) |text| {
            try out.appendSlice(allocator, std.mem.span(text));
        } else try appendText(allocator, out, ch);
    }
}

/// The archive entry `name`, parsed; null if missing or not XML
pub fn parseEntry(fz: *mupdf.Context, zip: *mc.fz_archive, name: [*:0]const u8) ?*mc.fz_xml {
    const buf = mupdf.call(fz, .fz_read_archive_entry, .{ zip, name }) catch return null;
    defer mc.fz_drop_buffer(fz, buf);
    return mupdf.call(fz, .fz_parse_xml, .{ buf, @as(c_int, 0) }) catch null;
}
