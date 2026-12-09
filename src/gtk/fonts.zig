//! Installed fonts, found by fontconfig, for the core to borrow glyphs from

const std = @import("std");
const Allocator = std.mem.Allocator;
const c = @import("c");
const mupdf = @import("core").mupdf;

/// The installed font of PostScript name `name`, exactly; the caller frees `path`
pub fn find(allocator: Allocator, name: []const u8) ?mupdf.SystemFont {
    const name_z = allocator.dupeSentinel(u8, name, 0) catch return null;
    defer allocator.free(name_z);
    const pattern = c.FcPatternCreate() orelse return null;
    defer c.FcPatternDestroy(pattern);
    if (c.FcPatternAddString(pattern, c.FC_POSTSCRIPT_NAME, name_z.ptr) == 0) return null;
    if (c.FcConfigSubstitute(null, pattern, c.FcMatchPattern) == 0) return null;
    c.FcDefaultSubstitute(pattern);
    var result: c.FcResult = undefined;
    const match = c.FcFontMatch(null, pattern, &result) orelse return null;
    defer c.FcPatternDestroy(match);
    // fontconfig matches the closest font: only the one asked for will do
    var found: [*c]c.FcChar8 = null;
    if (c.FcPatternGetString(match, c.FC_POSTSCRIPT_NAME, 0, &found) != c.FcResultMatch) return null;
    if (!std.mem.eql(u8, std.mem.span(found), name)) return null;
    var file: [*c]c.FcChar8 = null;
    if (c.FcPatternGetString(match, c.FC_FILE, 0, &file) != c.FcResultMatch) return null;
    var index: c_int = 0;
    _ = c.FcPatternGetInteger(match, c.FC_INDEX, 0, &index);
    const path = allocator.dupeSentinel(u8, std.mem.span(file), 0) catch return null;
    return .{ .path = path, .index = index };
}
