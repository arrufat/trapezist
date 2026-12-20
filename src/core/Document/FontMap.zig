//! A font of a page as the PDF has it: its dictionary, and the codes that draw each
//! character it has a glyph for, so new text can be shown in it as the page's own is

const std = @import("std");
const Allocator = std.mem.Allocator;
const mc = @import("mupdf_c");
const mupdf = @import("../mupdf.zig");
const name = mupdf.pdfName;
const FontMap = @This();

pub const Error = mupdf.Error || Allocator.Error;

/// A code to show, `bytes` long, the glyph it draws, and how far it moves the pen, in ems
pub const Code = struct { code: u32, bytes: u8, gid: c_int, advance: f32 };

/// The font's dictionary, to name in a content stream's resources
obj: *mc.pdf_obj,
/// Its font descriptor's flags
flags: c_int,
/// For each character, the lowest code drawing it
codes: std.AutoHashMapUnmanaged(u21, Code) = .empty,
/// Another, where there is: a small capital or an old-style figure, say
alternates: std.AutoHashMapUnmanaged(u21, Code) = .empty,
/// For each glyph drawn, the lowest code drawing it, ligatures included
glyphs: std.AutoHashMapUnmanaged(c_int, Code) = .empty,

pub fn deinit(self: *FontMap, fz: *mc.fz_context, allocator: Allocator) void {
    mc.pdf_drop_obj(fz, self.obj);
    self.codes.deinit(allocator);
    self.alternates.deinit(allocator);
    self.glyphs.deinit(allocator);
}

/// The code for `char`, its alternate if asked for and there is one
pub fn get(self: FontMap, char: u21, alternate: bool) ?Code {
    if (alternate) if (self.alternates.get(char)) |code| return code;
    return self.codes.get(char);
}

/// Whether glyph `gid` is `char`'s alternate
pub fn isAlternate(self: FontMap, char: u21, gid: c_int) bool {
    const alt = self.alternates.get(char) orelse return false;
    return alt.gid == gid;
}

/// Resources looked through at most, Form XObjects included
const max_resources = 256;

/// The font of page `page_obj`'s resources, or of the Form XObjects it draws, that MuPDF
/// loaded as `font`; null if none is. Of several, as pdfTeX writes for one font program
/// with codes split between them, the one drawing the most characters.
pub fn find(fz: *mc.fz_context, pdf: *mc.pdf_document, allocator: Allocator, page_obj: *mc.pdf_obj, font: *mc.fz_font) Error!?FontMap {
    var best: ?FontMap = null;
    errdefer if (best) |*b| b.deinit(fz, allocator);
    var digest: ?[16]u8 = null;
    var queue: std.ArrayList(*mc.pdf_obj) = .empty;
    defer queue.deinit(allocator);
    var seen: std.AutoHashMapUnmanaged(i32, void) = .empty;
    defer seen.deinit(allocator);

    const page_res = try mupdf.call(fz, .pdf_dict_get_inheritable, .{ page_obj, name("Resources") }) orelse return null;
    try queue.append(allocator, page_res);
    var next: usize = 0;
    while (next < queue.items.len and next < max_resources) : (next += 1) {
        const res = queue.items[next];
        var stack: mc.pdf_resource_stack = .{ .next = null, .resources = res };
        const fonts = try mupdf.get(fz, res, "Font");
        for (0..try dictLen(fz, fonts)) |i| {
            const obj = try mupdf.call(fz, .pdf_dict_get_val, .{ fonts, @as(c_int, @intCast(i)) }) orelse continue;
            if (try mupdf.call(fz, .pdf_is_dict, .{obj}) == 0) continue;
            const desc = mupdf.call(fz, .pdf_load_font, .{ pdf, &stack, obj }) catch continue orelse continue;
            defer mc.pdf_drop_font(fz, desc);
            if (!try sameFont(fz, desc.*.font, font, &digest)) continue;
            var map = try ofDesc(fz, allocator, obj, desc);
            errdefer map.deinit(fz, allocator);
            if (best) |*b| {
                if (b.codes.count() >= map.codes.count()) {
                    map.deinit(fz, allocator);
                    continue;
                }
                b.deinit(fz, allocator);
            }
            best = map;
        }
        // Forms drawn by this one, each once
        const xobjects = try mupdf.get(fz, res, "XObject");
        for (0..try dictLen(fz, xobjects)) |i| {
            const xo = try mupdf.call(fz, .pdf_dict_get_val, .{ xobjects, @as(c_int, @intCast(i)) }) orelse continue;
            if (mc.pdf_is_indirect(fz, xo) != 0 and (try seen.getOrPut(allocator, mc.pdf_to_num(fz, xo))).found_existing) continue;
            if (try mupdf.get(fz, xo, "Subtype") != name("Form")) continue;
            if (try mupdf.get(fz, xo, "Resources")) |r| try queue.append(allocator, r);
        }
    }
    return best;
}

/// Font `obj`, of any page, as MuPDF loads it; null if it can't. Not for Type 3 fonts,
/// whose glyphs need their resources.
pub fn ofObj(fz: *mc.fz_context, pdf: *mc.pdf_document, allocator: Allocator, obj: *mc.pdf_obj) Error!?FontMap {
    var stack: mc.pdf_resource_stack = .{ .next = null, .resources = null };
    const desc = mupdf.call(fz, .pdf_load_font, .{ pdf, &stack, obj }) catch return null orelse return null;
    defer mc.pdf_drop_font(fz, desc);
    return try ofDesc(fz, allocator, obj, desc);
}

fn ofDesc(fz: *mc.fz_context, allocator: Allocator, obj: *mc.pdf_obj, desc: *mc.pdf_font_desc) Error!FontMap {
    var map: FontMap = .{ .obj = mc.pdf_keep_obj(fz, obj).?, .flags = desc.flags };
    errdefer map.deinit(fz, allocator);
    const simple = try mupdf.get(fz, obj, "Subtype") != name("Type0");
    try map.fill(fz, allocator, desc, simple);
    return map;
}

fn dictLen(fz: *mc.fz_context, dict: ?*mc.pdf_obj) mupdf.Error!usize {
    if (dict == null) return 0;
    return @intCast(try mupdf.call(fz, .pdf_dict_len, .{dict}));
}

/// The same object, or, as the store may have loaded the font again since, the same
/// font program
fn sameFont(fz: *mc.fz_context, a: ?*mc.fz_font, b: *mc.fz_font, b_digest: *?[16]u8) mupdf.Error!bool {
    const font = a orelse return false;
    if (font == b) return true;
    if (b_digest.* == null) {
        var d: [16]u8 = undefined;
        mupdf.call(fz, .fz_font_digest, .{ b, &d }) catch return false;
        b_digest.* = d;
    }
    var d: [16]u8 = undefined;
    mupdf.call(fz, .fz_font_digest, .{ font, &d }) catch return false;
    return std.mem.eql(u8, &d, &b_digest.*.?);
}

/// Codes the font reads in at most this many bytes are looked at
const max_code_bytes = 2;

/// Each character the font's ToUnicode (or encoding) gives a drawn glyph, from its
/// lowest code; for a `simple` font, only codes its widths give a width
fn fill(self: *FontMap, fz: *mc.fz_context, allocator: Allocator, desc: *mc.pdf_font_desc, simple: bool) Error!void {
    const encoding: *mc.pdf_cmap = desc.encoding orelse return;
    const n: usize = @intCast(@max(0, encoding.codespace_len));
    for (encoding.codespace[0..@min(n, encoding.codespace.len)]) |range| {
        if (range.n < 1 or range.n > max_code_bytes) continue;
        var code: u32 = range.low;
        while (code <= range.high) : (code += 1) {
            try self.add(fz, allocator, desc, code, @intCast(range.n), simple);
            if (code == std.math.maxInt(u32)) break;
        }
    }
}

fn add(self: *FontMap, fz: *mc.fz_context, allocator: Allocator, desc: *mc.pdf_font_desc, code: u32, bytes: u8, simple: bool) Error!void {
    const cid = mc.pdf_lookup_cmap(desc.encoding, code);
    if (cid < 0) return;
    const char = unicodeOf(desc, cid);
    const gid = try mupdf.call(fz, .pdf_font_cid_to_gid, .{ desc, cid });
    const space = if (char) |ch| isSpace(ch) else false;
    // .notdef draws a box; a space needs no glyph, only its code and width
    if (gid <= 0 and !space) return;
    // Subsets may keep a code whose outline is gone
    if (!space and !try mupdf.hasOutline(fz, desc.font, gid)) return;
    const hmtx = try mupdf.call(fz, .pdf_lookup_hmtx, .{ desc, cid });
    // A simple font's dictionary leaves codes it doesn't use without a width, though its
    // program may draw them
    if (simple and hmtx.w == 0 and !space) return;
    const entry: Code = .{ .code = code, .bytes = bytes, .gid = gid, .advance = @as(f32, @floatFromInt(hmtx.w)) / 1000 };
    const by_glyph = try self.glyphs.getOrPut(allocator, gid);
    if (!by_glyph.found_existing) by_glyph.value_ptr.* = entry;
    const ch = char orelse return;
    const first = try self.codes.getOrPut(allocator, ch);
    if (!first.found_existing) {
        first.value_ptr.* = entry;
    } else if (first.value_ptr.gid != gid and !self.alternates.contains(ch)) {
        try self.alternates.put(allocator, ch, entry);
    }
}

/// The one character `cid` stands for, if it is a single one
fn unicodeOf(desc: *mc.pdf_font_desc, cid: c_int) ?u21 {
    var out: [8]c_int = undefined;
    const ucs: c_int = if (desc.to_unicode) |tu| blk: {
        if (mc.pdf_lookup_cmap_full(tu, @intCast(cid), &out) != 1) return null;
        break :blk out[0];
    } else if (@as(usize, @intCast(cid)) < desc.cid_to_ucs_len)
        desc.cid_to_ucs[@intCast(cid)]
    else
        return null;
    const char = std.math.cast(u21, ucs) orelse return null;
    if (char == 0 or char == std.unicode.replacement_character or !std.unicode.utf8ValidCodepoint(char)) return null;
    return char;
}

pub const isSpace = mupdf.isSpace;
