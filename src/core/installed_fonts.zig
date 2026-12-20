//! Fonts installed on the system, by family, as the folders each system keeps them in
//! hold them: for retyped text to be set in. Their names and styles are read from the
//! files' own tables, which MuPDF has no call for without loading each whole.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const Face = struct {
    path: [:0]const u8,
    bold: bool,
    italic: bool,
    /// 100 to 900, 400 regular
    weight: u16,
};

pub const Family = struct {
    name: [:0]const u8,
    faces: []const Face,

    /// The face closest to `bold` and `italic`, and which of them it would have to fake
    pub fn face(self: Family, bold: bool, italic: bool) Match(Face) {
        var best: ?Face = null;
        var best_score: u32 = std.math.maxInt(u32);
        for (self.faces) |f| {
            const want: u16 = if (bold) 700 else 400;
            const score = @as(u32, styleMiss(f.bold, f.italic, bold, italic)) * 1000 + @abs(@as(i32, f.weight) - want);
            if (score < best_score) {
                best = f;
                best_score = score;
            }
        }
        const f = best.?;
        return .of(f, f.bold, f.italic, bold, italic);
    }
};

/// A face of a family picked for a style, and which of the style it has to fake
pub fn Match(comptime FaceT: type) type {
    return struct {
        face: FaceT,
        fake_bold: bool,
        fake_italic: bool,

        /// `face`, `has_bold` and `has_italic`, for text `bold` and `italic`
        pub fn of(face: FaceT, has_bold: bool, has_italic: bool, bold: bool, italic: bool) @This() {
            return .{ .face = face, .fake_bold = bold and !has_bold, .fake_italic = italic and !has_italic };
        }
    };
}

/// How far a face `has_bold` and `has_italic` is from `bold` and `italic`, 0 to 3: the
/// slant first, then the weight
pub fn styleMiss(has_bold: bool, has_italic: bool, bold: bool, italic: bool) u2 {
    return @as(u2, @intFromBool(has_italic != italic)) * 2 + @intFromBool(has_bold != bold);
}

var lock: Io.Mutex = .init;
var arena_state: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
var found: ?[]const Family = null;

/// The installed families, sorted by name; read the first time, then kept
pub fn families(io: Io) []const Family {
    lock.lockUncancelable(io);
    defer lock.unlock(io);
    if (found) |f| return f;
    const list = scan(io, arena_state.allocator()) catch &.{};
    found = list;
    return list;
}

/// The family named `name`, ignoring case
pub fn find(list: []const Family, name: []const u8) ?Family {
    for (list) |f| if (std.ascii.eqlIgnoreCase(f.name, name)) return f;
    return null;
}

fn scan(io: Io, arena: Allocator) ![]const Family {
    var faces: std.StringArrayHashMapUnmanaged(std.ArrayList(Face)) = .empty;
    var path_buf: [3][std.fs.max_path_bytes]u8 = undefined;
    for (folders(&path_buf)) |folder| {
        const dir_path = folder orelse continue;
        var dir = Io.Dir.openDirAbsolute(io, dir_path, .{ .iterate = true }) catch continue;
        defer dir.close(io);
        var walker = dir.walk(arena) catch continue;
        defer walker.deinit();
        while (walker.next(io) catch null) |entry| {
            if (entry.kind != .file and entry.kind != .sym_link) continue;
            if (!isFontFile(entry.basename)) continue;
            const info = readFace(io, entry.dir, entry.basename) catch continue orelse continue;
            const path = try std.fs.path.joinZ(arena, &.{ dir_path, entry.path });
            const gop = try faces.getOrPut(arena, info.family);
            if (!gop.found_existing) {
                gop.key_ptr.* = try arena.dupe(u8, info.family);
                gop.value_ptr.* = .empty;
            }
            // One file for each style, as some systems keep a font in two folders
            const twin = for (gop.value_ptr.items) |f| {
                if (f.bold == info.bold and f.italic == info.italic and f.weight == info.weight) break true;
            } else false;
            if (!twin) try gop.value_ptr.append(arena, .{ .path = path, .bold = info.bold, .italic = info.italic, .weight = info.weight });
        }
    }
    const list = try arena.alloc(Family, faces.count());
    for (faces.keys(), faces.values(), list) |name, f, *out| out.* = .{ .name = try arena.dupeSentinel(u8, name, 0), .faces = f.items };
    std.mem.sortUnstable(Family, list, {}, struct {
        fn lessThan(_: void, a: Family, b: Family) bool {
            return std.ascii.lessThanIgnoreCase(a.name, b.name);
        }
    }.lessThan);
    return list;
}

fn isFontFile(name: []const u8) bool {
    const ext = std.fs.path.extension(name);
    // Collections hold many faces, which retyped text can't embed a subset of
    return std.ascii.eqlIgnoreCase(ext, ".ttf") or std.ascii.eqlIgnoreCase(ext, ".otf");
}

/// The folders fonts are installed in, on this system
fn folders(buf: *[3][std.fs.max_path_bytes]u8) [6]?[]const u8 {
    const home = std.c.getenv(if (builtin.os.tag == .windows) "USERPROFILE" else "HOME");
    const join = struct {
        fn f(b: *[std.fs.max_path_bytes]u8, base: ?[*:0]const u8, rest: []const u8) ?[]const u8 {
            const start = std.mem.span(base orelse return null);
            return std.fmt.bufPrint(b, "{s}{s}", .{ start, rest }) catch null;
        }
    }.f;
    if (builtin.abi.isAndroid()) return .{ "/system/fonts", "/product/fonts", null, null, null, null };
    return switch (builtin.os.tag) {
        .windows => .{ join(&buf[0], std.c.getenv("WINDIR"), "\\Fonts"), join(&buf[1], std.c.getenv("LOCALAPPDATA"), "\\Microsoft\\Windows\\Fonts"), null, null, null, null },
        .macos => .{ "/System/Library/Fonts", "/Library/Fonts", join(&buf[0], home, "/Library/Fonts"), null, null, null },
        .wasi, .freestanding => @splat(null),
        else => .{
            "/usr/share/fonts",
            "/usr/local/share/fonts",
            join(&buf[0], home, "/.local/share/fonts"),
            join(&buf[1], home, "/.fonts"),
            // A Flatpak's view of the host's
            "/run/host/fonts",
            "/run/host/user-fonts",
        },
    };
}

const Info = struct { family: []const u8, bold: bool, italic: bool, weight: u16 };

/// A TrueType or OpenType file's family and style, from its "name", "OS/2" and "head"
/// tables; null if it has none
fn readFace(io: Io, dir: Io.Dir, name: []const u8) !?Info {
    const file = try dir.openFile(io, name, .{});
    defer file.close(io);
    var head: [12]u8 = undefined;
    if (try file.readPositionalAll(io, &head, 0) < head.len) return null;
    const n_tables = be16(head[4..]);
    if (n_tables == 0 or n_tables > 64) return null;
    var records: [64 * 16]u8 = undefined;
    const table_bytes = records[0 .. @as(usize, n_tables) * 16];
    if (try file.readPositionalAll(io, table_bytes, 12) < table_bytes.len) return null;
    var name_table: ?[2]u32 = null;
    var os2: ?[2]u32 = null;
    var head_table: ?[2]u32 = null;
    for (0..n_tables) |i| {
        const r = table_bytes[i * 16 ..][0..16];
        const at: [2]u32 = .{ be32(r[8..]), be32(r[12..]) };
        if (std.mem.eql(u8, r[0..4], "name")) name_table = at;
        if (std.mem.eql(u8, r[0..4], "OS/2")) os2 = at;
        if (std.mem.eql(u8, r[0..4], "head")) head_table = at;
    }
    var info: Info = .{ .family = "", .bold = false, .italic = false, .weight = 400 };
    if (os2) |t| {
        var b: [64]u8 = undefined;
        if (t[1] >= 64 and try file.readPositionalAll(io, &b, t[0]) == b.len) {
            info.weight = be16(b[4..]);
            const selection = be16(b[62..]);
            info.italic = selection & 0x201 != 0;
            info.bold = selection & 0x20 != 0 or info.weight >= 600;
        }
    } else if (head_table) |t| {
        var b: [46]u8 = undefined;
        if (t[1] >= 46 and try file.readPositionalAll(io, &b, t[0]) == b.len) {
            const style = be16(b[44..]);
            info.bold = style & 1 != 0;
            info.italic = style & 2 != 0;
            if (info.bold) info.weight = 700;
        }
    }
    const t = name_table orelse return null;
    if (t[1] > 64 * 1024) return null;
    var names: [64 * 1024]u8 = undefined;
    const table = names[0..t[1]];
    if (try file.readPositionalAll(io, table, t[0]) < table.len or table.len < 6) return null;
    info.family = familyName(table) orelse return null;
    // Copied, as `names` goes with this call
    const copy = familyBuf(info.family);
    info.family = copy;
    return info;
}

threadlocal var family_buf: [128]u8 = undefined;

fn familyBuf(name: []const u8) []const u8 {
    const n = @min(name.len, family_buf.len);
    @memcpy(family_buf[0..n], name[0..n]);
    return family_buf[0..n];
}

/// The typographic family (name 16), else the family (name 1), from a "name" table: in
/// English for Windows, else for the Mac, as ASCII
fn familyName(table: []const u8) ?[]const u8 {
    const count = be16(table[2..]);
    const strings = be16(table[4..]);
    var best: ?[]const u8 = null;
    var best_rank: u8 = 0;
    for (0..count) |i| {
        const at = 6 + i * 12;
        if (at + 12 > table.len) break;
        const r = table[at..][0..12];
        const platform = be16(r[0..]);
        const language = be16(r[4..]);
        const id = be16(r[6..]);
        const len = be16(r[8..]);
        const offset = @as(usize, strings) + be16(r[10..]);
        if (id != 1 and id != 16) continue;
        if (offset + len > table.len) continue;
        const english = (platform == 3 and language == 0x409) or (platform == 1 and language == 0);
        if (platform != 3 and platform != 1) continue;
        const rank: u8 = @as(u8, if (id == 16) 4 else 0) + @as(u8, if (english) 2 else 0) + @as(u8, if (platform == 3) 1 else 0);
        if (rank <= best_rank and best != null) continue;
        const raw = table[offset..][0..len];
        best = if (platform == 3) asciiOfUtf16(raw) orelse continue else raw;
        best_rank = rank;
    }
    const name = best orelse return null;
    return if (std.mem.trim(u8, name, " ").len == 0) null else name;
}

threadlocal var ascii_buf: [128]u8 = undefined;

/// UTF-16BE `raw` as ASCII, other characters as "?"
fn asciiOfUtf16(raw: []const u8) ?[]const u8 {
    const n = @min(raw.len / 2, ascii_buf.len);
    for (0..n) |i| {
        const unit = be16(raw[i * 2 ..]);
        ascii_buf[i] = if (unit < 128) @intCast(unit) else '?';
    }
    return ascii_buf[0..n];
}

fn be16(b: []const u8) u16 {
    return std.mem.readInt(u16, b[0..2], .big);
}

fn be32(b: []const u8) u32 {
    return std.mem.readInt(u32, b[0..4], .big);
}

test "families are read from fonts' own tables" {
    // Whatever is installed: each family has a face, each face a file
    for (families(std.testing.io)) |f| {
        try std.testing.expect(f.faces.len > 0);
        try std.testing.expect(f.name.len > 0);
    }
}
