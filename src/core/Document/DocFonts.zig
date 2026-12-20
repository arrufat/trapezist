//! The fonts a PDF's pages draw text in, as its own font objects, by readable family:
//! to retype text in them, and to show them while typing

const std = @import("std");
const Allocator = std.mem.Allocator;
const mc = @import("mupdf_c");
const mupdf = @import("../mupdf.zig");
const name = mupdf.pdfName;
const FontMap = @import("FontMap.zig");
pub const OpenType = @import("DocFonts/OpenType.zig");

const DocFonts = @This();

pub const Error = mupdf.Error || Allocator.Error;

/// The faces, in the order the pages first use them
faces: std.ArrayList(Face) = .empty,
/// The programs `program` rebuilt, by face id; null for none
rebuilt: std.AutoHashMapUnmanaged(i32, ?[]u8) = .empty,

/// A font object of the document, and the font MuPDF loads from it
pub const Face = struct {
    /// Its dictionary's object number, which names it
    id: i32,
    obj: *mc.pdf_obj,
    font: *mc.fz_font,
    /// Its PostScript name, without a subset's prefix
    name: [:0]u8,
    /// Its family, as people know it
    family_name: [:0]u8,
    family: @FieldType(mupdf.Base14.Style, "family"),
    bold: bool,
    italic: bool,
    /// Whether the PDF has its program, not only its name
    embedded: bool,
};

pub fn deinit(self: *DocFonts, fz: *mc.fz_context, allocator: Allocator) void {
    for (self.faces.items) |f| {
        mc.pdf_drop_obj(fz, f.obj);
        mc.fz_drop_font(fz, f.font);
        allocator.free(f.name);
        allocator.free(f.family_name);
    }
    self.faces.deinit(allocator);
    var programs = self.rebuilt.valueIterator();
    while (programs.next()) |p| if (p.*) |bytes| allocator.free(bytes);
    self.rebuilt.deinit(allocator);
}

pub fn byId(self: *const DocFonts, id: i32) ?*const Face {
    for (self.faces.items) |*f| if (f.id == id) return f;
    return null;
}

/// The face MuPDF loaded as `font`, or, as the store may have loaded it again since,
/// with the same program
pub fn of(self: *const DocFonts, fz: *mc.fz_context, font: *mc.fz_font) ?*const Face {
    for (self.faces.items) |*f| if (f.font == font) return f;
    var want: [16]u8 = undefined;
    mupdf.call(fz, .fz_font_digest, .{ font, &want }) catch return null;
    // Of the same program, as standard fonts are, the one of the same name
    const font_name = std.mem.span(mc.fz_font_name(fz, font));
    var found: ?*const Face = null;
    for (self.faces.items) |*f| {
        var d: [16]u8 = undefined;
        mupdf.call(fz, .fz_font_digest, .{ f.font, &d }) catch continue;
        if (!std.mem.eql(u8, &d, &want)) continue;
        if (std.mem.eql(u8, std.mem.span(mc.fz_font_name(fz, f.font)), font_name)) return f;
        if (found == null) found = f;
    }
    return found;
}

/// The face of font `id`'s family closest to `bold` and `italic`: of faces as close, `own`,
/// a character's font, else `id` itself, else one MuPDF loaded as one of `near`. Null if
/// there's no font `id`; else whether it has to fake either.
pub fn face(self: *const DocFonts, id: i32, bold: bool, italic: bool, own: ?*mc.fz_font, near: []const *mc.fz_font) ?struct { face: *const Face, fake_bold: bool, fake_italic: bool } {
    const family_name = (self.byId(id) orelse return null).family_name;
    var best: ?*const Face = null;
    var best_score: u8 = 0;
    for (self.faces.items) |*f| {
        if (!std.ascii.eqlIgnoreCase(f.family_name, family_name)) continue;
        // Slant first, as faking it shows least; then weight
        var score: u8 = 1;
        if (f.italic == italic) score += 32;
        if (f.bold == bold) score += 16;
        if (f.font == own) score += 8;
        if (f.id == id) score += 4;
        if (std.mem.findScalar(*mc.fz_font, near, f.font) != null) score += 2;
        if (score > best_score) {
            best = f;
            best_score = score;
        }
    }
    const f = best orelse return null;
    return .{ .face = f, .fake_bold = bold and !f.bold, .fake_italic = italic and !f.italic };
}

/// Font objects looked at, at most
const max_faces = 256;
/// Resource dictionaries looked through, at most, Form XObjects included
const max_resources = 4096;

/// The fonts `pdf`'s pages and the forms they draw use, but Type 3 fonts, which draw
/// glyphs as content of their own, and symbol fonts, which have no letters to type
pub fn list(fz: *mc.fz_context, pdf: *mc.pdf_document, allocator: Allocator) Error!DocFonts {
    var out: DocFonts = .{};
    errdefer out.deinit(fz, allocator);
    var seen: std.AutoHashMapUnmanaged(i32, void) = .empty;
    defer seen.deinit(allocator);
    var queue: std.ArrayList(*mc.pdf_obj) = .empty;
    defer queue.deinit(allocator);
    const pages: usize = @intCast(try mupdf.call(fz, .pdf_count_pages, .{pdf}));
    var looked: usize = 0;
    for (0..pages) |p| {
        const page = try mupdf.call(fz, .pdf_lookup_page_obj, .{ pdf, @as(c_int, @intCast(p)) }) orelse continue;
        queue.clearRetainingCapacity();
        if (try mupdf.call(fz, .pdf_dict_get_inheritable, .{ page, name("Resources") })) |res| try queue.append(allocator, res);
        var next: usize = 0;
        while (next < queue.items.len and looked < max_resources) : (next += 1) {
            looked += 1;
            const res = queue.items[next];
            const font_dict = try mupdf.get(fz, res, "Font");
            for (0..try dictLen(fz, font_dict)) |i| {
                if (out.faces.items.len >= max_faces) break;
                const obj = try mupdf.call(fz, .pdf_dict_get_val, .{ font_dict, @as(c_int, @intCast(i)) }) orelse continue;
                // Named by object number: a font written into the resources has none
                if (mc.pdf_is_indirect(fz, obj) == 0) continue;
                if ((try seen.getOrPut(allocator, mc.pdf_to_num(fz, obj))).found_existing) continue;
                try add(fz, pdf, allocator, &out, obj);
            }
            const xobjects = try mupdf.get(fz, res, "XObject");
            for (0..try dictLen(fz, xobjects)) |i| {
                const xo = try mupdf.call(fz, .pdf_dict_get_val, .{ xobjects, @as(c_int, @intCast(i)) }) orelse continue;
                if (mc.pdf_is_indirect(fz, xo) == 0) continue;
                if ((try seen.getOrPut(allocator, -mc.pdf_to_num(fz, xo))).found_existing) continue;
                if (try mupdf.get(fz, xo, "Subtype") != name("Form")) continue;
                if (try mupdf.get(fz, xo, "Resources")) |r| try queue.append(allocator, r);
            }
        }
    }
    return out;
}

fn add(fz: *mc.fz_context, pdf: *mc.pdf_document, allocator: Allocator, out: *DocFonts, obj: *mc.pdf_obj) Error!void {
    if (try mupdf.call(fz, .pdf_is_dict, .{obj}) == 0) return;
    const subtype = try mupdf.get(fz, obj, "Subtype");
    if (subtype == name("Type3") or try mupdf.get(fz, obj, "CharProcs") != null) return;
    // Only a Type 3 font's glyphs read resources
    var stack: mc.pdf_resource_stack = .{ .next = null, .resources = null };
    const desc = mupdf.call(fz, .pdf_load_font, .{ pdf, &stack, obj }) catch return orelse return;
    defer mc.pdf_drop_font(fz, desc);
    const font: *mc.fz_font = desc.*.font orelse return;
    const ps_name = mupdf.withoutSubsetPrefix(std.mem.span(mc.fz_font_name(fz, font)));
    const own_family = mupdf.withoutSubsetPrefix(std.mem.span(mc.tpz_font_family(font)));
    if (isSymbolic(ps_name) or isSymbolic(own_family)) return;
    const style: mupdf.Base14.Style = .of(fz, font, desc.*.flags);
    try out.faces.ensureUnusedCapacity(allocator, 1);
    const name_z = try allocator.dupeSentinel(u8, ps_name, 0);
    errdefer allocator.free(name_z);
    const family_z = try displayFamily(allocator, ps_name, own_family);
    out.faces.appendAssumeCapacity(.{
        .id = mc.pdf_to_num(fz, obj),
        .obj = mc.pdf_keep_obj(fz, obj).?,
        .font = mc.fz_keep_font(fz, font).?,
        .name = name_z,
        .family_name = family_z,
        .family = style.family,
        .bold = style.bold or isUrwMedium(ps_name),
        .italic = style.italic,
        .embedded = try isEmbedded(fz, obj),
    });
}

/// Whether font `obj`, or its descendant font, has its program in the file
fn isEmbedded(fz: *mc.fz_context, obj: *mc.pdf_obj) mupdf.Error!bool {
    var font = obj;
    if (try mupdf.get(fz, obj, "Subtype") == name("Type0")) {
        const kids = try mupdf.get(fz, obj, "DescendantFonts");
        font = try mupdf.call(fz, .pdf_array_get, .{ kids, @as(c_int, 0) }) orelse return false;
    }
    const descriptor = try mupdf.get(fz, font, "FontDescriptor") orelse return false;
    for ([_]*mc.pdf_obj{ name("FontFile"), name("FontFile2"), name("FontFile3") }) |key| {
        if (try mupdf.call(fz, .pdf_dict_get, .{ descriptor, key }) != null) return true;
    }
    return false;
}

fn dictLen(fz: *mc.fz_context, dict: ?*mc.pdf_obj) mupdf.Error!usize {
    if (dict == null) return 0;
    return @intCast(try mupdf.call(fz, .pdf_dict_len, .{dict}));
}

/// Fonts of symbols, arrows and dingbats, by name: not for typing words in
fn isSymbolic(font_name: []const u8) bool {
    const words = [_][]const u8{ "symbol", "dingbat", "wingding", "webding", "cmsy", "cmex", "msam", "msbm", "wasy", "stmary", "esint" };
    for (words) |w| if (std.ascii.findIgnoreCase(font_name, w) != null) return true;
    return false;
}

/// URW's clones name their Times-Bold "Medi", medium
fn isUrwMedium(ps_name: []const u8) bool {
    const dash = std.mem.findScalar(u8, ps_name, '-') orelse return false;
    return std.ascii.startsWithIgnoreCase(ps_name, "Nimbus") and std.ascii.startsWithIgnoreCase(ps_name[dash + 1 ..], "Medi");
}

/// The family `ps_name` (without a subset's prefix) is of, as people know it: the
/// standard fonts' names for them and for the clones TeX and Ghostscript embed, else the
/// name its program gives, else its PostScript name before the style, without a
/// foundry's "MT" or "PS"
pub fn displayFamily(allocator: Allocator, ps_name: []const u8, program_family: []const u8) Allocator.Error![:0]u8 {
    const base = ps_name[0 .. std.mem.findAny(u8, ps_name, "-,") orelse ps_name.len];
    const standard = [_]struct { []const u8, []const u8 }{
        .{ "Times", "Times" },          .{ "Times-Roman", "Times" },     .{ "NimbusRomNo9L", "Times" },
        .{ "NimbusRoman", "Times" },    .{ "TeXGyreTermes", "Times" },   .{ "Helvetica", "Helvetica" },
        .{ "NimbusSanL", "Helvetica" }, .{ "NimbusSans", "Helvetica" },  .{ "TeXGyreHeros", "Helvetica" },
        .{ "Courier", "Courier" },      .{ "NimbusMonL", "Courier" },    .{ "NimbusMonoPS", "Courier" },
        .{ "NimbusMono", "Courier" },   .{ "TeXGyreCursor", "Courier" },
    };
    for (standard) |s| if (std.ascii.eqlIgnoreCase(base, s[0])) return allocator.dupeSentinel(u8, s[1], 0);
    // Not as MuPDF names a substitute's family, from the font's name with its style
    if (program_family.len > 0 and !std.mem.startsWith(u8, ps_name, program_family)) return allocator.dupeSentinel(u8, program_family, 0);
    var key = base;
    for ([_][]const u8{ "MT", "PS" }) |suffix| {
        if (key.len > suffix.len and std.mem.endsWith(u8, key, suffix)) key = key[0 .. key.len - suffix.len];
    }
    return allocator.dupeSentinel(u8, key, 0);
}

/// Whether `program` can give face `f`'s
pub fn hasProgram(fz: *mc.fz_context, f: *const Face) bool {
    return sfntProgram(fz, f.font) != null or rebuildable(fz, f);
}

/// Face `f`'s program as text layout reads it: as the document embeds it if TrueType or
/// OpenType, else, for Type 1 and bare CFF, its glyphs for the characters the PDF says
/// they draw, rebuilt as OpenType, with those of the other subsets of the same font the
/// document embeds. Null if it embeds none, or has no outlines to rebuild. Rebuilt once,
/// then kept; `allocator` must be the one `self` was listed with.
pub fn program(self: *DocFonts, fz: *mc.fz_context, pdf: *mc.pdf_document, allocator: Allocator, f: *const Face) Error!?[]const u8 {
    if (sfntProgram(fz, f.font)) |bytes| return bytes;
    if (!rebuildable(fz, f)) return null;
    if (self.rebuilt.get(f.id)) |kept| return kept;
    const bytes = try self.rebuild(fz, pdf, allocator, f);
    errdefer if (bytes) |b| allocator.free(b);
    try self.rebuilt.put(allocator, f.id, bytes);
    return bytes;
}

/// `f`'s glyphs, with those of its sibling subsets, as OpenType; caller frees
fn rebuild(self: *const DocFonts, fz: *mc.fz_context, pdf: *mc.pdf_document, allocator: Allocator, f: *const Face) Error!?[]u8 {
    var otf: OpenType = try .init(allocator);
    defer otf.deinit(allocator);
    var chars: std.AutoHashMapUnmanaged(u21, void) = .empty;
    defer chars.deinit(allocator);
    var drawn = try addFace(fz, pdf, allocator, &otf, &chars, f);
    for (self.faces.items) |*other| {
        if (other == f or !std.mem.eql(u8, other.name, f.name) or !rebuildable(fz, other)) continue;
        if (sfntProgram(fz, other.font) != null) continue;
        drawn = try addFace(fz, pdf, allocator, &otf, &chars, other) or drawn;
    }
    if (!drawn) return null;
    return try otf.write(allocator, .{
        .ps_name = f.name,
        .family = f.family_name,
        .bold = f.bold,
        .italic = f.italic,
        .ascent = mc.fz_font_ascender(fz, f.font),
        .descent = mc.fz_font_descender(fz, f.font),
    });
}

/// Whether `f`'s glyphs can be rebuilt from its outlines
fn rebuildable(fz: *mc.fz_context, f: *const Face) bool {
    return f.embedded and mc.fz_font_ft_face(fz, f.font) != null;
}

/// Add to `otf` the glyphs face `f` draws characters not in `chars` yet with, from the
/// codes of its PDF font; whether any has an outline
fn addFace(fz: *mc.fz_context, pdf: *mc.pdf_document, allocator: Allocator, otf: *OpenType, chars: *std.AutoHashMapUnmanaged(u21, void), f: *const Face) Error!bool {
    var map = try FontMap.ofObj(fz, pdf, allocator, f.obj) orelse return false;
    defer map.deinit(fz, allocator);
    var new: std.ArrayList(u21) = .empty;
    defer new.deinit(allocator);
    var keys = map.codes.keyIterator();
    while (keys.next()) |k| if (!chars.contains(k.*)) try new.append(allocator, k.*);
    std.mem.sortUnstable(u21, new.items, {}, std.sort.asc(u21));

    // Each of the program's glyphs once, whatever codes draw it
    var glyph_of: std.AutoHashMapUnmanaged(c_int, u16) = .empty;
    defer glyph_of.deinit(allocator);
    var path: Outline = .{ .allocator = allocator };
    defer path.segments.deinit(allocator);
    var drawn = false;
    for (new.items) |char| {
        const code = map.codes.get(char).?;
        const at = if (code.gid > 0) try glyph_of.getOrPut(allocator, code.gid) else null;
        const glyph = if (at != null and at.?.found_existing) at.?.value_ptr.* else glyph: {
            path.segments.clearRetainingCapacity();
            if (code.gid > 0) {
                try path.of(fz, f.font, code.gid);
                drawn = drawn or path.segments.items.len > 0;
            }
            const glyph = otf.addGlyph(allocator, code.advance, path.segments.items) catch |e| switch (e) {
                error.TooManyGlyphs => break,
                else => |other| return other,
            };
            if (at) |a| a.value_ptr.* = glyph;
            break :glyph glyph;
        };
        try otf.map(allocator, char, glyph);
        try chars.put(allocator, char, {});
    }
    return drawn;
}

/// A glyph's outline, as MuPDF walks it
const Outline = struct {
    allocator: Allocator,
    segments: std.ArrayList(OpenType.Segment) = .empty,
    failed: bool = false,

    /// Glyph `gid` of `font`'s outline, in ems; none if it has none
    fn of(self: *Outline, fz: *mc.fz_context, font: *mc.fz_font, gid: c_int) Error!void {
        const p = mupdf.call(fz, .fz_outline_glyph, .{ font, gid, mc.fz_identity }) catch return orelse return;
        defer mc.fz_drop_path(fz, p);
        const walker: mc.fz_path_walker = .{
            .moveto = moveTo,
            .lineto = lineTo,
            .curveto = curveTo,
            .closepath = closePath,
            .quadto = null,
            .curvetov = null,
            .curvetoy = null,
            .rectto = null,
        };
        try mupdf.call(fz, .fz_walk_path, .{ p, &walker, @as(?*anyopaque, self) });
        if (self.failed) return error.OutOfMemory;
    }

    fn push(arg: ?*anyopaque, seg: OpenType.Segment) void {
        const self: *Outline = @ptrCast(@alignCast(arg));
        self.segments.append(self.allocator, seg) catch {
            self.failed = true;
        };
    }

    fn moveTo(_: ?*mc.fz_context, arg: ?*anyopaque, x: f32, y: f32) callconv(.c) void {
        push(arg, .{ .move = .{ x, y } });
    }

    fn lineTo(_: ?*mc.fz_context, arg: ?*anyopaque, x: f32, y: f32) callconv(.c) void {
        push(arg, .{ .line = .{ x, y } });
    }

    fn curveTo(_: ?*mc.fz_context, arg: ?*anyopaque, x1: f32, y1: f32, x2: f32, y2: f32, x3: f32, y3: f32) callconv(.c) void {
        push(arg, .{ .curve = .{ x1, y1, x2, y2, x3, y3 } });
    }

    /// The next move closes a contour, as in a charstring
    fn closePath(_: ?*mc.fz_context, _: ?*anyopaque) callconv(.c) void {}
};

/// `font`'s program if it's TrueType or OpenType, which text layout reads; not Type 1 or
/// bare CFF
pub fn sfntProgram(fz: *mc.fz_context, font: *mc.fz_font) ?[]const u8 {
    const buffer = mc.tpz_font_buffer(font) orelse return null;
    var data: [*c]u8 = null;
    const len = mc.fz_buffer_storage(fz, buffer, &data);
    if (len < 12 or data == null) return null;
    const bytes = data[0..len];
    const magic = bytes[0..4];
    const known = std.mem.eql(u8, magic, "\x00\x01\x00\x00") or std.mem.eql(u8, magic, "true") or std.mem.eql(u8, magic, "OTTO");
    return if (known) bytes else null;
}

test displayFamily {
    const a = std.testing.allocator;
    const cases = [_][3][]const u8{
        .{ "NimbusRomNo9L-Regu", "Nimbus Roman No9 L", "Times" },
        .{ "Times-Roman", "Times", "Times" },
        .{ "NimbusSanL-Bold", "Nimbus Sans L", "Helvetica" },
        .{ "ArialMT", "Arial", "Arial" },
        .{ "TimesNewRomanPS-BoldMT", "Times New Roman", "Times New Roman" },
        .{ "LMRoman10-Regular", "", "LMRoman10" },
        .{ "Calibri,Bold", "Calibri,Bold", "Calibri" },
    };
    for (cases) |c| {
        const got = try displayFamily(a, c[0], c[1]);
        defer a.free(got);
        try std.testing.expectEqualStrings(c[2], got);
    }
}
