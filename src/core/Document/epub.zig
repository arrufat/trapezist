//! EPUB title from the package file; MuPDF's drops non-ASCII letters

const std = @import("std");
const Allocator = std.mem.Allocator;

const mc = @import("mupdf_c");
const mupdf = @import("../mupdf.zig");

/// <dc:title> from the package file named in META-INF/container.xml; null if missing
pub fn title(allocator: Allocator, fz: *mupdf.Context, path: [:0]const u8) ?[]u8 {
    const zip = mupdf.call(fz, .fz_open_archive, .{path.ptr}) catch return null;
    defer mc.fz_drop_archive(fz, zip);
    const container = parse(fz, zip, "META-INF/container.xml") orelse return null;
    defer mc.fz_drop_xml(fz, container);
    const rootfile = mc.fz_xml_find_dfs(mc.fz_xml_root(container), "rootfile", null, null);
    const opf = parse(fz, zip, mc.fz_xml_att(rootfile, "full-path") orelse return null) orelse return null;
    defer mc.fz_drop_xml(fz, opf);
    const element = mc.fz_xml_find_dfs(mc.fz_xml_root(opf), "title", null, null);
    const text = mc.fz_xml_text(mc.fz_xml_down(element)) orelse return null;
    return allocator.dupe(u8, std.mem.span(text)) catch null;
}

fn parse(fz: *mupdf.Context, zip: *mc.fz_archive, name: [*:0]const u8) ?*mc.fz_xml {
    const buf = mupdf.call(fz, .fz_read_archive_entry, .{ zip, name }) catch return null;
    defer mc.fz_drop_buffer(fz, buf);
    return mupdf.call(fz, .fz_parse_xml, .{ buf, @as(c_int, 0) }) catch null;
}
