//! Pictures of documents for the start page's cards: the first page, and the page where
//! reading stopped. Kept in $XDG_CACHE_HOME by a hash of the document's path, so recent
//! documents and the collection share them

const std = @import("std");
const c = @import("c");
const ui = @import("ui.zig");

/// Covers are drawn this many pixels across at most, for 2x screens
pub const cover_px = .{ .w = 368, .h = 520 };

/// The first page, or the one where reading stopped
pub const Picture = enum { cover, page };

/// Where a picture of `path` is kept, whether drawn yet or not
pub fn filePath(buf: []u8, path: []const u8, picture: Picture) ?[:0]const u8 {
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(path, &digest, .{});
    const hex = std.fmt.bytesToHex(digest[0..8], .lower);
    var dir_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const suffix = switch (picture) {
        .cover => "",
        .page => "-page",
    };
    return std.fmt.bufPrintSentinel(buf, "{s}/{s}{s}.png", .{ folder(&dir_buf) orelse return null, hex, suffix }, 0) catch null;
}

/// In $XDG_CACHE_HOME, as they can be drawn again: a card whose picture is gone shows a
/// placeholder until the document is next opened
pub fn folder(buf: []u8) ?[:0]const u8 {
    return std.fmt.bufPrintSentinel(buf, "{s}/trapezist/covers", .{std.mem.span(c.g_get_user_cache_dir())}, 0) catch null;
}

/// The picture of `path` kept, if any; the caller owns it
pub fn load(io: std.Io, path: []const u8, picture: Picture) ?*c.GdkTexture {
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const file = filePath(&buf, path, picture) orelse return null;
    if (!ui.exists(io, file)) return null;
    return c.gdk_texture_new_from_filename(file.ptr, null);
}

/// In microseconds since the epoch; null if there is no such file
pub fn modified(io: std.Io, file_path: []const u8) ?i64 {
    const stat = std.Io.Dir.cwd().statFile(io, file_path, .{}) catch return null;
    return stat.mtime.toMicroseconds();
}

/// When `path`'s `picture` was last kept; 0 if there is none
pub fn version(io: std.Io, path: []const u8, picture: Picture) i64 {
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    return modified(io, filePath(&buf, path, picture) orelse return 0) orelse 0;
}

/// Whether `path`'s cached `picture` already exists and is at least as new as `path`
pub fn isFresh(io: std.Io, path: []const u8, picture: Picture) bool {
    const pic_mtime = version(io, path, picture);
    if (pic_mtime == 0) return false;
    const doc_mtime = modified(io, path) orelse return false;
    return pic_mtime >= doc_mtime;
}

/// When any picture was last kept or deleted, by whichever process: they are renamed into
/// their folder, changing its time
pub fn dirVersion(io: std.Io) i64 {
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    return modified(io, folder(&buf) orelse return 0) orelse 0;
}

/// Keep `texture` as a picture of `path`
pub fn save(io: std.Io, path: []const u8, picture: Picture, texture: *c.GdkTexture) void {
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const file = filePath(&buf, path, picture) orelse return;
    if (!ui.makeParentDir(io, file)) return;
    const png = c.gdk_texture_save_to_png_bytes(texture) orelse return;
    defer c.g_bytes_unref(png);
    var len: usize = 0;
    const data: [*]const u8 = @ptrCast(c.g_bytes_get_data(png, &len) orelse return);
    // Renamed into place, so that no half-written picture is read, and the folder's time
    // tells of it
    _ = ui.writeFile(io, file, data[0..len]);
}

/// The pictures of `old` kept for `new`, as the file was renamed
pub fn moved(io: std.Io, old: []const u8, new: []const u8) void {
    for ([_]Picture{ .cover, .page }) |picture| {
        var from_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        var to_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const from = filePath(&from_buf, old, picture) orelse continue;
        const to = filePath(&to_buf, new, picture) orelse continue;
        std.Io.Dir.renameAbsolute(from, to, io) catch {};
    }
}

pub fn delete(io: std.Io, path: []const u8, picture: Picture) void {
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const file = filePath(&buf, path, picture) orelse return;
    std.Io.Dir.deleteFileAbsolute(io, file) catch {};
}
