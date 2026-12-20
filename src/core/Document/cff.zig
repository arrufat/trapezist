//! The charset of a CID-keyed CFF font in an OpenType file, rewritten by hand so that
//! each glyph's CID is its glyph id.
//!
//! MuPDF's `pdf_add_cid_font` writes such a font with codes, widths and ToUnicode by
//! glyph id, and `fz_subset_ttf_for_gids` takes its glyphs by CID, while readers,
//! MuPDF's own among them, take a CIDFontType0's codes as CIDs. These agree only where
//! CIDs are glyph ids, as in full fonts such as Noto CJK's but not in subsets of them.
//! Drop this when MuPDF writes and subsets such fonts by CID.

const std = @import("std");

/// Make each glyph's CID its glyph id in the charset of face `index` of OpenType font or
/// collection `file`, in place, if its CFF is CID-keyed; true if it changed. The glyphs,
/// their outlines and the cmap stay as they are.
pub fn identityCharset(file: []u8, index: u32) bool {
    const cff = table(file, index, "CFF ") orelse return false;
    if (cff.len < 4) return false;
    const names = Index.at(cff, cff[2]) orelse return false;
    const tops = Index.at(cff, names.end) orelse return false;
    const top = tops.item(cff, 0) orelse return false;
    const dict = Dict.read(top) orelse return false;
    // ROS marks a CID-keyed font, whose charset holds CIDs, not names
    if (!dict.ros or dict.charset < 3 or dict.charset >= cff.len) return false;
    const glyphs = (Index.at(cff, dict.charstrings orelse return false) orelse return false).count;
    if (glyphs < 2) return false;
    const charset = cff[dict.charset..];
    const len = charsetLen(charset, glyphs) orelse return false;
    if (isIdentity(charset, glyphs)) return false;
    // In its own format, which never takes more room than it had
    switch (charset[0]) {
        0 => for (1..glyphs) |gid| std.mem.writeInt(u16, charset[1 + 2 * (gid - 1) ..][0..2], @intCast(gid), .big),
        1 => {
            const ranges = (glyphs - 1 + 255) / 256;
            if (1 + 3 * ranges > len) return false;
            for (0..ranges) |r| {
                const first = 1 + 256 * r;
                const at = charset[1 + 3 * r ..];
                std.mem.writeInt(u16, at[0..2], @intCast(first), .big);
                at[2] = @intCast(@min(glyphs - first, 256) - 1);
            }
        },
        2 => {
            std.mem.writeInt(u16, charset[1..3], 1, .big);
            std.mem.writeInt(u16, charset[3..5], @intCast(glyphs - 2), .big);
        },
        else => unreachable,
    }
    return true;
}

/// Table `tag` of face `index` of OpenType font or collection `file`
fn table(file: []u8, index: u32, tag: *const [4]u8) ?[]u8 {
    if (file.len < 12) return null;
    // A collection's faces' table directories, whose offsets count from the file's start
    var dir: usize = 0;
    if (std.mem.eql(u8, file[0..4], "ttcf")) {
        const faces = std.mem.readInt(u32, file[8..12], .big);
        if (index >= faces or 16 + 4 * @as(usize, index) > file.len) return null;
        dir = std.mem.readInt(u32, file[12 + 4 * @as(usize, index) ..][0..4], .big);
    } else if (index != 0) return null;
    if (dir + 12 > file.len or !std.mem.eql(u8, file[dir..][0..4], "OTTO")) return null;
    const count = std.mem.readInt(u16, file[dir + 4 ..][0..2], .big);
    for (0..count) |i| {
        const rec = dir + 12 + 16 * i;
        if (rec + 16 > file.len) return null;
        if (!std.mem.eql(u8, file[rec..][0..4], tag)) continue;
        const offset = std.mem.readInt(u32, file[rec + 8 ..][0..4], .big);
        const len = std.mem.readInt(u32, file[rec + 12 ..][0..4], .big);
        if (offset > file.len or len > file.len - offset) return null;
        return file[offset..][0..len];
    }
    return null;
}

/// A CFF INDEX: a count, then offsets into the data that follows
const Index = struct {
    count: u16,
    off_size: u8 = 0,
    offsets: usize = 0,
    /// Where the data starts, less one, as offsets count from 1
    base: usize = 0,
    end: usize,

    fn at(cff: []const u8, pos: usize) ?Index {
        if (pos + 2 > cff.len) return null;
        const count = std.mem.readInt(u16, cff[pos..][0..2], .big);
        if (count == 0) return .{ .count = 0, .end = pos + 2 };
        if (pos + 3 > cff.len) return null;
        const off_size = cff[pos + 2];
        if (off_size < 1 or off_size > 4) return null;
        const offsets = pos + 3;
        const base = offsets + (@as(usize, count) + 1) * off_size - 1;
        var index: Index = .{ .count = count, .off_size = off_size, .offsets = offsets, .base = base, .end = 0 };
        index.end = base + (index.offset(cff, count) orelse return null);
        if (index.end > cff.len) return null;
        return index;
    }

    fn offset(index: Index, cff: []const u8, i: usize) ?usize {
        const pos = index.offsets + i * index.off_size;
        if (pos + index.off_size > cff.len) return null;
        var value: usize = 0;
        for (cff[pos..][0..index.off_size]) |b| value = value << 8 | b;
        return value;
    }

    fn item(index: Index, cff: []const u8, i: usize) ?[]const u8 {
        if (i >= index.count) return null;
        const start = index.base + (index.offset(cff, i) orelse return null);
        const end = index.base + (index.offset(cff, i + 1) orelse return null);
        if (start > end or end > cff.len) return null;
        return cff[start..end];
    }
};

/// What the top DICT says of the charset
const Dict = struct {
    ros: bool = false,
    charset: usize = 0,
    charstrings: ?usize = null,

    fn read(data: []const u8) ?Dict {
        var dict: Dict = .{};
        // The last operand before an operator
        var last: i64 = 0;
        var i: usize = 0;
        while (i < data.len) {
            const b0 = data[i];
            switch (b0) {
                0...11, 13...21 => {
                    i += 1;
                    switch (b0) {
                        15 => dict.charset = std.math.cast(usize, last) orelse return null,
                        17 => dict.charstrings = std.math.cast(usize, last) orelse return null,
                        else => {},
                    }
                },
                12 => {
                    if (i + 1 >= data.len) return null;
                    if (data[i + 1] == 30) dict.ros = true;
                    i += 2;
                },
                28 => {
                    if (i + 3 > data.len) return null;
                    last = std.mem.readInt(i16, data[i + 1 ..][0..2], .big);
                    i += 3;
                },
                29 => {
                    if (i + 5 > data.len) return null;
                    last = std.mem.readInt(i32, data[i + 1 ..][0..4], .big);
                    i += 5;
                },
                // A real number, in nibbles up to an 0xf
                30 => {
                    i += 1;
                    while (i < data.len) : (i += 1) {
                        if (data[i] & 0xf == 0xf or data[i] >> 4 == 0xf) break;
                    } else return null;
                    i += 1;
                    last = 0;
                },
                32...246 => {
                    last = @as(i64, b0) - 139;
                    i += 1;
                },
                247...250 => {
                    if (i + 2 > data.len) return null;
                    last = (@as(i64, b0) - 247) * 256 + data[i + 1] + 108;
                    i += 2;
                },
                251...254 => {
                    if (i + 2 > data.len) return null;
                    last = -(@as(i64, b0) - 251) * 256 - data[i + 1] - 108;
                    i += 2;
                },
                else => return null,
            }
        }
        return dict;
    }
};

/// The bytes of `charset`, for `glyphs` glyphs; null if it runs past its end
fn charsetLen(charset: []const u8, glyphs: usize) ?usize {
    switch (charset[0]) {
        0 => {
            const len = 1 + 2 * (glyphs - 1);
            return if (len <= charset.len) len else null;
        },
        // Ranges of a first CID and how many more follow it, in one byte or two
        1, 2 => {
            const size: usize = if (charset[0] == 2) 4 else 3;
            var p: usize = 1;
            var gid: usize = 1;
            while (gid < glyphs) {
                if (p + size > charset.len) return null;
                const left: usize = if (size == 4) std.mem.readInt(u16, charset[p + 2 ..][0..2], .big) else charset[p + 2];
                gid += left + 1;
                p += size;
            }
            return p;
        },
        else => return null,
    }
}

/// Whether `charset`, of `charsetLen`, gives each glyph its id as CID
fn isIdentity(charset: []const u8, glyphs: usize) bool {
    switch (charset[0]) {
        0 => {
            for (1..glyphs) |gid| if (std.mem.readInt(u16, charset[1 + 2 * (gid - 1) ..][0..2], .big) != gid) return false;
            return true;
        },
        else => {
            const size: usize = if (charset[0] == 2) 4 else 3;
            var p: usize = 1;
            var gid: usize = 1;
            while (gid < glyphs) : (p += size) {
                if (std.mem.readInt(u16, charset[p..][0..2], .big) != gid) return false;
                const left: usize = if (size == 4) std.mem.readInt(u16, charset[p + 2 ..][0..2], .big) else charset[p + 2];
                gid += left + 1;
            }
            return true;
        },
    }
}

test "a CID-keyed CFF font's charset is made to give each glyph its id as CID" {
    const alloc = std.testing.allocator;
    // Noto Sans CJK JP cut to A to z, whose 58 glyphs are CIDs 34 to 59, 66 to 91 and five
    // past 58000
    const file = try alloc.dupe(u8, @embedFile("cid-keyed.otf"));
    defer alloc.free(file);
    try std.testing.expect(identityCharset(file, 0));
    const cff = table(file, 0, "CFF ").?;
    const tops = Index.at(cff, Index.at(cff, cff[2]).?.end).?;
    const dict = Dict.read(tops.item(cff, 0).?).?;
    try std.testing.expect(dict.ros);
    try std.testing.expect(isIdentity(cff[dict.charset..], 58));
    // Once is enough
    try std.testing.expect(!identityCharset(file, 0));
}

test "fonts that aren't CID-keyed CFF are left as they are" {
    const alloc = std.testing.allocator;
    const file = try alloc.dupe(u8, @embedFile("glyphless.ttf"));
    defer alloc.free(file);
    try std.testing.expect(!identityCharset(file, 0));
    try std.testing.expectEqualSlices(u8, @embedFile("glyphless.ttf"), file);
}
