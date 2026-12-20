//! An OpenType font with CFF outlines, built from glyph outlines and the characters they
//! draw: what text layout reads, for fonts a document embeds as Type 1 or bare CFF, which
//! it doesn't.
//!
//! Hand-built: MuPDF writes no font programs, only subsets of TrueType and CFF ones, and
//! none it can't read back as is. Drop this when MuPDF can convert a Type 1 or CFF font
//! to OpenType.
//!
//! Outlines are unhinted, in units of 1/1000 em, with no glyph names but made-up ones and
//! no layout tables: for showing typed text, not for print.

const std = @import("std");
const Allocator = std.mem.Allocator;

const OpenType = @This();

/// Units an em is divided in
pub const units_per_em = 1000;

/// The glyphs, the first `.notdef`
glyphs: std.ArrayList(Glyph) = .empty,
/// The characters each draws
chars: std.ArrayList(Mapping) = .empty,

const Glyph = struct {
    /// Width, in units
    advance: u16,
    /// Its Type 2 charstring
    charstring: []u8,
    /// Its outline's bounds, in units; null if it has none
    box: ?Box,
};

const Box = struct { x0: i16, y0: i16, x1: i16, y1: i16 };

const Mapping = struct { char: u21, glyph: u16 };

/// A piece of a glyph's outline, in ems, y up: each `move` starts a closed contour
pub const Segment = union(enum) {
    move: [2]f32,
    line: [2]f32,
    curve: [6]f32,
};

/// How the font is named and stands
pub const Info = struct {
    /// PostScript name
    ps_name: []const u8,
    family: []const u8,
    bold: bool = false,
    italic: bool = false,
    /// Above the baseline and below it (negative), in ems
    ascent: f32 = 0.8,
    descent: f32 = -0.2,
};

/// Glyphs in a font, at most
pub const max_glyphs = 65535;

pub fn init(allocator: Allocator) Allocator.Error!OpenType {
    var self: OpenType = .{};
    errdefer self.deinit(allocator);
    _ = self.addGlyph(allocator, 0.5, &.{}) catch |e| switch (e) {
        error.TooManyGlyphs => unreachable,
        else => |other| return other,
    };
    return self;
}

pub fn deinit(self: *OpenType, allocator: Allocator) void {
    for (self.glyphs.items) |g| allocator.free(g.charstring);
    self.glyphs.deinit(allocator);
    self.chars.deinit(allocator);
}

pub const Error = Allocator.Error || error{TooManyGlyphs};

/// Add a glyph `advance` ems wide drawn by `path`; its index
pub fn addGlyph(self: *OpenType, allocator: Allocator, advance: f32, path: []const Segment) Error!u16 {
    if (self.glyphs.items.len >= max_glyphs) return error.TooManyGlyphs;
    try self.glyphs.ensureUnusedCapacity(allocator, 1);
    var cs: Bytes = .{ .allocator = allocator };
    errdefer cs.list.deinit(allocator);
    var box: ?Box = null;
    // Where the pen is, in units: each move is relative to the last point, whatever
    // contour it closed
    var at: [2]i32 = .{ 0, 0 };
    for (path) |seg| {
        const points: []const f32 = switch (seg) {
            inline else => |*p| p,
        };
        var i: usize = 0;
        while (i < points.len) : (i += 2) {
            const x = unit(points[i]);
            const y = unit(points[i + 1]);
            try charNumber(&cs, x - at[0]);
            try charNumber(&cs, y - at[1]);
            at = .{ x, y };
            box = grow(box, x, y);
        }
        try cs.byte(switch (seg) {
            .move => 21, // rmoveto
            .line => 5, // rlineto
            .curve => 8, // rrcurveto
        });
    }
    try cs.byte(14); // endchar
    self.glyphs.appendAssumeCapacity(.{
        .advance = @intCast(std.math.clamp(unit(advance), 0, std.math.maxInt(u16))),
        .charstring = try cs.list.toOwnedSlice(allocator),
        .box = box,
    });
    return @intCast(self.glyphs.items.len - 1);
}

/// Have `char` drawn by `glyph`
pub fn map(self: *OpenType, allocator: Allocator, char: u21, glyph: u16) Allocator.Error!void {
    try self.chars.append(allocator, .{ .char = char, .glyph = glyph });
}

fn unit(em: f32) i32 {
    if (!std.math.isFinite(em)) return 0;
    return @intFromFloat(std.math.clamp(@round(em * units_per_em), -32000, 32000));
}

fn grow(box: ?Box, x: i32, y: i32) Box {
    const xi: i16 = @intCast(x);
    const yi: i16 = @intCast(y);
    const b = box orelse return .{ .x0 = xi, .y0 = yi, .x1 = xi, .y1 = yi };
    return .{ .x0 = @min(b.x0, xi), .y0 = @min(b.y0, yi), .x1 = @max(b.x1, xi), .y1 = @max(b.y1, yi) };
}

/// The font, as an OpenType file. Caller frees.
pub fn write(self: *const OpenType, allocator: Allocator, info: Info) Allocator.Error![]u8 {
    var chars = try allocator.dupe(Mapping, self.chars.items);
    defer allocator.free(chars);
    std.mem.sortUnstable(Mapping, chars, {}, struct {
        fn lt(_: void, a: Mapping, b: Mapping) bool {
            return a.char < b.char;
        }
    }.lt);
    // One glyph for each character, the first given
    var kept: usize = 0;
    for (chars) |m| {
        if (kept > 0 and chars[kept - 1].char == m.char) continue;
        chars[kept] = m;
        kept += 1;
    }
    chars = chars[0..kept];

    var ps_buf: [63]u8 = undefined;
    const ps_name = psName(&ps_buf, info.ps_name);

    const Table = struct { tag: *const [4]u8, data: []u8 };
    var tables: [9]Table = undefined;
    var made: usize = 0;
    defer for (tables[0..made]) |t| allocator.free(t.data);
    // In the order of their tags, as the directory lists them
    const makers = .{
        .{ "CFF ", cff },
        .{ "OS/2", os2 },
        .{ "cmap", cmap },
        .{ "head", head },
        .{ "hhea", hhea },
        .{ "hmtx", hmtx },
        .{ "maxp", maxp },
        .{ "name", nameTable },
        .{ "post", post },
    };
    inline for (makers) |m| {
        var b: Bytes = .{ .allocator = allocator };
        errdefer b.list.deinit(allocator);
        try m[1](self, &b, info, ps_name, chars);
        tables[made] = .{ .tag = m[0], .data = try b.list.toOwnedSlice(allocator) };
        made += 1;
    }

    var out: Bytes = .{ .allocator = allocator };
    errdefer out.list.deinit(allocator);
    const n: u16 = tables.len;
    const log = std.math.log2_int(u16, n);
    try out.bytes("OTTO");
    try out.int(u16, n);
    try out.int(u16, (@as(u16, 1) << log) * 16);
    try out.int(u16, log);
    try out.int(u16, n * 16 - (@as(u16, 1) << log) * 16);
    var offset: u32 = 12 + 16 * @as(u32, n);
    var head_at: usize = 0;
    for (tables) |t| {
        try out.bytes(t.tag);
        try out.int(u32, checksum(t.data));
        try out.int(u32, offset);
        try out.int(u32, @intCast(t.data.len));
        offset += @intCast(std.mem.alignForward(usize, t.data.len, 4));
    }
    for (tables) |t| {
        if (std.mem.eql(u8, t.tag, "head")) head_at = out.list.items.len;
        try out.bytes(t.data);
        try out.list.appendNTimes(allocator, 0, std.mem.alignForward(usize, t.data.len, 4) - t.data.len);
    }
    // head's checkSumAdjustment, for the whole file to sum to the magic number
    std.mem.writeInt(u32, out.list.items[head_at + 8 ..][0..4], 0xB1B0AFBA -% checksum(out.list.items), .big);
    return out.list.toOwnedSlice(allocator);
}

/// `name` as a PostScript name may be: printable ASCII without delimiters, 63 at most
fn psName(buf: *[63]u8, name: []const u8) []const u8 {
    var n: usize = 0;
    for (name) |ch| {
        if (n == buf.len) break;
        if (ch <= ' ' or ch >= 0x7F or std.mem.findScalar(u8, "[](){}<>/%", ch) != null) continue;
        buf[n] = ch;
        n += 1;
    }
    if (n == 0) {
        @memcpy(buf[0..4], "Font");
        n = 4;
    }
    return buf[0..n];
}

fn checksum(data: []const u8) u32 {
    var sum: u32 = 0;
    var i: usize = 0;
    while (i < data.len) : (i += 4) {
        var word: [4]u8 = @splat(0);
        const end = @min(data.len, i + 4);
        @memcpy(word[0 .. end - i], data[i..end]);
        sum +%= std.mem.readInt(u32, &word, .big);
    }
    return sum;
}

const Bytes = struct {
    allocator: Allocator,
    list: std.ArrayList(u8) = .empty,

    fn byte(self: *Bytes, b: u8) Allocator.Error!void {
        try self.list.append(self.allocator, b);
    }

    fn bytes(self: *Bytes, b: []const u8) Allocator.Error!void {
        try self.list.appendSlice(self.allocator, b);
    }

    fn int(self: *Bytes, comptime T: type, v: T) Allocator.Error!void {
        var buf: [@sizeOf(T)]u8 = undefined;
        std.mem.writeInt(T, &buf, v, .big);
        try self.bytes(&buf);
    }
};

/// A number in a Type 2 charstring
fn charNumber(b: *Bytes, v: i32) Allocator.Error!void {
    if (v >= -107 and v <= 107) return b.byte(@intCast(v + 139));
    if (v >= 108 and v <= 1131) {
        const w: u16 = @intCast(v - 108);
        try b.byte(@intCast(247 + (w >> 8)));
        return b.byte(@truncate(w));
    }
    if (v >= -1131 and v <= -108) {
        const w: u16 = @intCast(-v - 108);
        try b.byte(@intCast(251 + (w >> 8)));
        return b.byte(@truncate(w));
    }
    try b.byte(28);
    try b.int(i16, @intCast(std.math.clamp(v, std.math.minInt(i16), std.math.maxInt(i16))));
}

/// A number in a CFF DICT, always five bytes, so offsets can be known before what they
/// point to is laid out
fn dictNumber(b: *Bytes, v: i32) Allocator.Error!void {
    try b.byte(29);
    try b.int(i32, v);
}

/// A CFF INDEX of `items`
fn index(b: *Bytes, items: []const []const u8) Allocator.Error!void {
    try b.int(u16, @intCast(items.len));
    if (items.len == 0) return;
    var total: usize = 1;
    for (items) |it| total += it.len;
    const off_size: u8 = if (total <= 0xFF) 1 else if (total <= 0xFFFF) 2 else if (total <= 0xFFFFFF) 3 else 4;
    try b.byte(off_size);
    var at: u32 = 1;
    for (0..items.len + 1) |i| {
        var buf: [4]u8 = undefined;
        std.mem.writeInt(u32, &buf, at, .big);
        try b.bytes(buf[4 - off_size ..]);
        if (i < items.len) at += @intCast(items[i].len);
    }
    for (items) |it| try b.bytes(it);
}

fn indexLen(items: []const []const u8) usize {
    if (items.len == 0) return 2;
    var total: usize = 1;
    for (items) |it| total += it.len;
    const off_size: usize = if (total <= 0xFF) 1 else if (total <= 0xFFFF) 2 else if (total <= 0xFFFFFF) 3 else 4;
    return 3 + off_size * (items.len + 1) + total - 1;
}

/// The bounds of all glyphs
fn fontBox(self: *const OpenType) Box {
    var box: ?Box = null;
    for (self.glyphs.items) |g| if (g.box) |gb| {
        box = grow(grow(box, gb.x0, gb.y0), gb.x1, gb.y1);
    };
    return box orelse .{ .x0 = 0, .y0 = 0, .x1 = 0, .y1 = 0 };
}

/// The outlines, as a name-keyed CFF font (Adobe TN 5176), glyphs named "g1" on
fn cff(self: *const OpenType, b: *Bytes, _: Info, ps_name: []const u8, _: []const Mapping) Allocator.Error!void {
    const allocator = b.allocator;
    const n = self.glyphs.items.len;
    var names = try allocator.alloc([]const u8, n - 1);
    defer allocator.free(names);
    var made: usize = 0;
    defer for (names[0..made]) |s| allocator.free(s);
    for (names) |*s| {
        s.* = try std.fmt.allocPrint(allocator, "g{d}", .{made + 1});
        made += 1;
    }
    const charstrings = try allocator.alloc([]const u8, n);
    defer allocator.free(charstrings);
    for (self.glyphs.items, charstrings) |g, *cs| cs.* = g.charstring;

    // Five-byte numbers: FontBBox (4 + op), charset, CharStrings, Private (2 + op)
    const top_len = 4 * 5 + 1 + 5 + 1 + 5 + 1 + 2 * 5 + 1;
    const charset_len: usize = if (n > 1) 5 else 1;
    const charset_at = 4 + indexLen(&.{ps_name}) + (2 + 1 + 2 + top_len) + indexLen(names) + 2;
    const charstrings_at = charset_at + charset_len;
    const private_at = charstrings_at + indexLen(charstrings);
    // defaultWidthX and nominalWidthX 0: charstrings give no widths, hmtx does
    const private = [_]u8{ 139, 20, 139, 21 };

    var top: Bytes = .{ .allocator = allocator };
    defer top.list.deinit(allocator);
    const box = self.fontBox();
    for ([_]i16{ box.x0, box.y0, box.x1, box.y1 }) |v| try dictNumber(&top, v);
    try top.byte(5); // FontBBox
    try dictNumber(&top, @intCast(charset_at));
    try top.byte(15); // charset
    try dictNumber(&top, @intCast(charstrings_at));
    try top.byte(17); // CharStrings
    try dictNumber(&top, private.len);
    try dictNumber(&top, @intCast(private_at));
    try top.byte(18); // Private
    std.debug.assert(top.list.items.len == top_len);

    try b.bytes(&.{ 1, 0, 4, 4 }); // version 1.0, header size, offset size
    try index(b, &.{ps_name});
    try index(b, &.{top.list.items});
    // Custom strings are numbered from 391, after the standard ones
    try index(b, names);
    try index(b, &.{}); // no global subroutines
    std.debug.assert(b.list.items.len == charset_at);
    if (n > 1) {
        try b.byte(2); // format 2: one range of strings
        try b.int(u16, 391);
        try b.int(u16, @intCast(n - 2));
    } else try b.byte(0);
    try index(b, charstrings);
    std.debug.assert(b.list.items.len == private_at);
    try b.bytes(&private);
}

fn os2(self: *const OpenType, b: *Bytes, info: Info, _: []const u8, chars: []const Mapping) Allocator.Error!void {
    var total: u32 = 0;
    var counted: u32 = 0;
    for (self.glyphs.items[1..]) |g| if (g.advance > 0) {
        total += g.advance;
        counted += 1;
    };
    const ascent = unit(info.ascent);
    const descent = unit(info.descent);
    try b.int(u16, 4); // version
    try b.int(i16, @intCast(if (counted > 0) total / counted else 500));
    try b.int(u16, if (info.bold) 700 else 400);
    try b.int(u16, 5); // usWidthClass, medium
    try b.int(u16, 0); // fsType, installable
    // Sub- and superscripts, strikeout
    for ([_]i16{ 650, 600, 0, 75, 650, 600, 0, 350, 50, 300 }) |v| try b.int(i16, v);
    try b.int(i16, 0); // sFamilyClass
    try b.list.appendNTimes(b.allocator, 0, 10); // panose
    try b.int(u32, 1); // ulUnicodeRange1: Basic Latin
    for (0..3) |_| try b.int(u32, 0);
    try b.bytes("    "); // achVendID
    var selection: u16 = 0;
    if (info.italic) selection |= 1;
    if (info.bold) selection |= 1 << 5;
    if (!info.bold and !info.italic) selection |= 1 << 6;
    selection |= 1 << 7; // USE_TYPO_METRICS
    try b.int(u16, selection);
    const first: u16 = if (chars.len > 0) @intCast(@min(chars[0].char, 0xFFFF)) else 0;
    const last: u16 = if (chars.len > 0) @intCast(@min(chars[chars.len - 1].char, 0xFFFF)) else 0;
    try b.int(u16, first);
    try b.int(u16, last);
    try b.int(i16, @intCast(ascent));
    try b.int(i16, @intCast(descent));
    try b.int(i16, 0); // sTypoLineGap
    try b.int(u16, @intCast(@max(0, ascent)));
    try b.int(u16, @intCast(@max(0, -descent)));
    try b.int(u32, 1); // ulCodePageRange1: Latin 1
    try b.int(u32, 0);
    try b.int(i16, self.heightOf(chars, 'x'));
    try b.int(i16, self.heightOf(chars, 'H'));
    try b.int(u16, 0); // usDefaultChar
    try b.int(u16, ' '); // usBreakChar
    try b.int(u16, 0); // usMaxContext
}

/// How high `char`'s glyph reaches, 0 if it has none
fn heightOf(self: *const OpenType, chars: []const Mapping, char: u21) i16 {
    for (chars) |m| if (m.char == char) {
        const box = self.glyphs.items[m.glyph].box orelse return 0;
        return box.y1;
    };
    return 0;
}

/// Ranges of characters drawn by consecutive glyphs
const Group = struct { first: u21, last: u21, glyph: u16 };

fn groups(allocator: Allocator, chars: []const Mapping, bmp: bool) Allocator.Error![]Group {
    var out: std.ArrayList(Group) = .empty;
    errdefer out.deinit(allocator);
    for (chars) |m| {
        if (bmp and m.char > 0xFFFF) break;
        if (out.items.len > 0) {
            const g = &out.items[out.items.len - 1];
            if (m.char == g.last + 1 and @as(u32, m.glyph) == @as(u32, g.glyph) + (m.char - g.first)) {
                g.last = m.char;
                continue;
            }
        }
        try out.append(allocator, .{ .first = m.char, .last = m.char, .glyph = m.glyph });
    }
    return out.toOwnedSlice(allocator);
}

/// Characters to glyphs: format 4 for those of the BMP, if it fits, and format 12 for all
fn cmap(_: *const OpenType, b: *Bytes, _: Info, _: []const u8, chars: []const Mapping) Allocator.Error!void {
    const allocator = b.allocator;
    const bmp = try groups(allocator, chars, true);
    defer allocator.free(bmp);
    const all = try groups(allocator, chars, false);
    defer allocator.free(all);
    // With the closing segment, format 4's length must fit 16 bits
    const seg_count = bmp.len + 1;
    const fmt4_len = 16 + 8 * seg_count;
    const with_fmt4 = fmt4_len <= 0xFFFF;
    const subtables: u16 = if (with_fmt4) 2 else 1;
    try b.int(u16, 0); // version
    try b.int(u16, subtables);
    const fmt12_at: u32 = 4 + 8 * @as(u32, subtables) + if (with_fmt4) @as(u32, @intCast(fmt4_len)) else 0;
    if (with_fmt4) {
        try b.int(u16, 3); // Windows
        try b.int(u16, 1); // Unicode BMP
        try b.int(u32, 4 + 8 * @as(u32, subtables));
    }
    try b.int(u16, 3);
    try b.int(u16, 10); // Unicode full
    try b.int(u32, fmt12_at);

    if (with_fmt4) {
        const n: u16 = @intCast(seg_count);
        const log = std.math.log2_int(u16, n);
        const range: u16 = (@as(u16, 1) << log) * 2;
        try b.int(u16, 4);
        try b.int(u16, @intCast(fmt4_len));
        try b.int(u16, 0); // language
        try b.int(u16, n * 2);
        try b.int(u16, range);
        try b.int(u16, log);
        try b.int(u16, n * 2 - range);
        for (bmp) |g| try b.int(u16, @intCast(g.last));
        try b.int(u16, 0xFFFF);
        try b.int(u16, 0); // reservedPad
        for (bmp) |g| try b.int(u16, @intCast(g.first));
        try b.int(u16, 0xFFFF);
        for (bmp) |g| try b.int(u16, g.glyph -% @as(u16, @intCast(g.first)));
        try b.int(u16, 1);
        for (0..seg_count) |_| try b.int(u16, 0); // idRangeOffset
    }

    try b.int(u16, 12);
    try b.int(u16, 0);
    try b.int(u32, @intCast(16 + 12 * all.len));
    try b.int(u32, 0); // language
    try b.int(u32, @intCast(all.len));
    for (all) |g| {
        try b.int(u32, g.first);
        try b.int(u32, g.last);
        try b.int(u32, g.glyph);
    }
}

fn head(self: *const OpenType, b: *Bytes, info: Info, _: []const u8, _: []const Mapping) Allocator.Error!void {
    const box = self.fontBox();
    try b.int(u32, 0x00010000);
    try b.int(u32, 0x00010000); // fontRevision
    try b.int(u32, 0); // checkSumAdjustment, set last
    try b.int(u32, 0x5F0F3CF5);
    try b.int(u16, 3); // baseline at 0, left sidebearing at 0
    try b.int(u16, units_per_em);
    try b.int(i64, 0); // created
    try b.int(i64, 0); // modified
    for ([_]i16{ box.x0, box.y0, box.x1, box.y1 }) |v| try b.int(i16, v);
    try b.int(u16, @as(u16, @intFromBool(info.bold)) | @as(u16, @intFromBool(info.italic)) << 1);
    try b.int(u16, 8); // lowestRecPPEM
    try b.int(i16, 2); // fontDirectionHint
    try b.int(i16, 0); // indexToLocFormat
    try b.int(i16, 0); // glyphDataFormat
}

fn hhea(self: *const OpenType, b: *Bytes, info: Info, _: []const u8, _: []const Mapping) Allocator.Error!void {
    var max_advance: u16 = 0;
    var min_lsb: i16 = std.math.maxInt(i16);
    var min_rsb: i16 = std.math.maxInt(i16);
    var max_extent: i16 = std.math.minInt(i16);
    for (self.glyphs.items) |g| {
        max_advance = @max(max_advance, g.advance);
        const box = g.box orelse continue;
        min_lsb = @min(min_lsb, box.x0);
        min_rsb = @min(min_rsb, @as(i16, @intCast(std.math.clamp(@as(i32, g.advance) - box.x1, std.math.minInt(i16), std.math.maxInt(i16)))));
        max_extent = @max(max_extent, box.x1);
    }
    if (max_extent == std.math.minInt(i16)) {
        min_lsb = 0;
        min_rsb = 0;
        max_extent = 0;
    }
    try b.int(u32, 0x00010000);
    try b.int(i16, @intCast(unit(info.ascent)));
    try b.int(i16, @intCast(unit(info.descent)));
    try b.int(i16, 0); // lineGap
    try b.int(u16, max_advance);
    try b.int(i16, min_lsb);
    try b.int(i16, min_rsb);
    try b.int(i16, max_extent);
    try b.int(i16, 1); // caretSlopeRise
    try b.int(i16, 0); // caretSlopeRun
    try b.int(i16, 0); // caretOffset
    for (0..4) |_| try b.int(i16, 0);
    try b.int(i16, 0); // metricDataFormat
    try b.int(u16, @intCast(self.glyphs.items.len));
}

fn hmtx(self: *const OpenType, b: *Bytes, _: Info, _: []const u8, _: []const Mapping) Allocator.Error!void {
    for (self.glyphs.items) |g| {
        try b.int(u16, g.advance);
        try b.int(i16, if (g.box) |box| box.x0 else 0);
    }
}

fn maxp(self: *const OpenType, b: *Bytes, _: Info, _: []const u8, _: []const Mapping) Allocator.Error!void {
    try b.int(u32, 0x00005000); // version 0.5, for CFF outlines
    try b.int(u16, @intCast(self.glyphs.items.len));
}

fn nameTable(_: *const OpenType, b: *Bytes, info: Info, ps_name: []const u8, _: []const Mapping) Allocator.Error!void {
    const allocator = b.allocator;
    const style = if (info.bold and info.italic) "Bold Italic" else if (info.bold) "Bold" else if (info.italic) "Italic" else "Regular";
    const family = if (info.family.len > 0) info.family else ps_name;
    const full = try std.fmt.allocPrint(allocator, "{s} {s}", .{ family, style });
    defer allocator.free(full);
    const records = [_]struct { id: u16, text: []const u8 }{
        .{ .id = 1, .text = family },
        .{ .id = 2, .text = style },
        .{ .id = 3, .text = ps_name },
        .{ .id = 4, .text = full },
        .{ .id = 6, .text = ps_name },
    };
    var strings: Bytes = .{ .allocator = allocator };
    defer strings.list.deinit(allocator);
    try b.int(u16, 0); // format
    try b.int(u16, records.len);
    try b.int(u16, 6 + 12 * records.len);
    for (records) |r| {
        const start = strings.list.items.len;
        // UTF-16BE, as Windows names are
        var it = (std.unicode.Utf8View.init(r.text) catch std.unicode.Utf8View.initUnchecked(ps_name)).iterator();
        while (it.nextCodepoint()) |cp| {
            if (cp > 0xFFFF) continue;
            try strings.int(u16, @intCast(cp));
        }
        try b.int(u16, 3); // Windows
        try b.int(u16, 1); // Unicode BMP
        try b.int(u16, 0x409); // English
        try b.int(u16, r.id);
        try b.int(u16, @intCast(strings.list.items.len - start));
        try b.int(u16, @intCast(start));
    }
    try b.bytes(strings.list.items);
}

fn post(_: *const OpenType, b: *Bytes, info: Info, _: []const u8, _: []const Mapping) Allocator.Error!void {
    try b.int(u32, 0x00030000); // no glyph names
    try b.int(i32, if (info.italic) -12 << 16 else 0); // italicAngle
    try b.int(i16, -100); // underlinePosition
    try b.int(i16, 50); // underlineThickness
    for (0..5) |_| try b.int(u32, 0);
}

test "charstring numbers take the shortest encoding" {
    const a = std.testing.allocator;
    var b: Bytes = .{ .allocator = a };
    defer b.list.deinit(a);
    for ([_]i32{ 0, 107, -107, 108, 1131, -108, -1131, 1132, -2000 }) |v| try charNumber(&b, v);
    try std.testing.expectEqualSlices(u8, &.{ 139, 246, 32, 247, 0, 250, 255, 251, 0, 254, 255, 28, 0x04, 0x6C, 28, 0xF8, 0x30 }, b.list.items);
}

test "a font's tables are listed in order, each summed, the whole summing to the magic number" {
    const a = std.testing.allocator;
    var otf: OpenType = try .init(a);
    defer otf.deinit(a);
    const square = [_]Segment{ .{ .move = .{ 0.1, 0 } }, .{ .line = .{ 0.5, 0 } }, .{ .line = .{ 0.5, 0.4 } }, .{ .curve = .{ 0.4, 0.5, 0.2, 0.5, 0.1, 0.4 } } };
    const g = try otf.addGlyph(a, 0.6, &square);
    try otf.map(a, 'A', g);
    try otf.map(a, 'B', try otf.addGlyph(a, 0.6, &square));
    try otf.map(a, ' ', try otf.addGlyph(a, 0.25, &.{}));
    try otf.map(a, 0x1F600, g);
    const bytes = try otf.write(a, .{ .ps_name = "Test Font-Regular", .family = "Test" });
    defer a.free(bytes);
    try std.testing.expectEqualStrings("OTTO", bytes[0..4]);
    const n = std.mem.readInt(u16, bytes[4..6], .big);
    try std.testing.expectEqual(@as(u16, 9), n);
    var last: [4]u8 = @splat(0);
    for (0..n) |i| {
        const rec = bytes[12 + 16 * i ..][0..16];
        try std.testing.expect(std.mem.order(u8, &last, rec[0..4]) == .lt);
        last = rec[0..4].*;
        const off = std.mem.readInt(u32, rec[8..12], .big);
        const len = std.mem.readInt(u32, rec[12..16], .big);
        try std.testing.expect(off % 4 == 0 and off + len <= bytes.len);
        if (!std.mem.eql(u8, rec[0..4], "head")) try std.testing.expectEqual(std.mem.readInt(u32, rec[4..8], .big), checksum(bytes[off .. off + len]));
    }
    try std.testing.expectEqual(@as(u32, 0xB1B0AFBA), checksum(bytes));
    // The PostScript name, without its space, opens the CFF table's Name INDEX
    try std.testing.expect(std.mem.find(u8, bytes, "TestFont-Regular") != null);
}
