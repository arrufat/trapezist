//! Pictures of documents for the start page's cards: the first page, and the page where
//! reading stopped. Kept in $XDG_CACHE_HOME by a hash of the document's path, so recent
//! documents and the collection share them

const std = @import("std");
const c = @import("c");

/// Covers are drawn this many pixels across at most, for 2x screens
pub const cover_px = .{ .w = 368, .h = 520 };

/// The first page, or the one where reading stopped
pub const Picture = enum { cover, page };

/// Where a picture of `path` is kept, whether drawn yet or not
pub fn filePath(buf: []u8, path: []const u8, picture: Picture) ?[:0]const u8 {
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(path, &digest, .{});
    const hex = std.fmt.bytesToHex(digest[0..8], .lower);
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const suffix = switch (picture) {
        .cover => "",
        .page => "-page",
    };
    return std.fmt.bufPrintSentinel(buf, "{s}/{s}{s}.png", .{ folder(&dir_buf) orelse return null, hex, suffix }, 0) catch null;
}

/// In $XDG_CACHE_HOME, as they can be drawn again: a card whose picture is gone shows a
/// placeholder until the document is next opened
fn folder(buf: []u8) ?[:0]const u8 {
    return std.fmt.bufPrintSentinel(buf, "{s}/trapezist/covers", .{std.mem.span(c.g_get_user_cache_dir())}, 0) catch null;
}

/// The picture of `path` kept, if any; the caller owns it
pub fn load(path: []const u8, picture: Picture) ?*c.GdkTexture {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const file = filePath(&buf, path, picture) orelse return null;
    if (c.g_file_test(file.ptr, c.G_FILE_TEST_EXISTS) == 0) return null;
    return c.gdk_texture_new_from_filename(file.ptr, null);
}

/// In microseconds since the epoch; null if there is no such file
pub fn modified(file_path: [:0]const u8) ?i64 {
    const file = c.g_file_new_for_path(file_path.ptr);
    defer c.g_object_unref(file);
    const info = c.g_file_query_info(file, "time::modified,time::modified-usec", c.G_FILE_QUERY_INFO_NONE, null, null) orelse return null;
    defer c.g_object_unref(info);
    const time = c.g_file_info_get_modification_date_time(info) orelse return null;
    defer c.g_date_time_unref(time);
    return c.g_date_time_to_unix(time) * std.time.us_per_s + c.g_date_time_get_microsecond(time);
}

/// When `path`'s `picture` was last kept; 0 if there is none
pub fn version(path: []const u8, picture: Picture) i64 {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    return modified(filePath(&buf, path, picture) orelse return 0) orelse 0;
}

/// When any picture was last kept or deleted, by whichever process: they are renamed into
/// their folder, changing its time
pub fn dirVersion() i64 {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    return modified(folder(&buf) orelse return 0) orelse 0;
}

/// Keep `texture` as a picture of `path`
pub fn save(path: []const u8, picture: Picture, texture: *c.GdkTexture) void {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const file = filePath(&buf, path, picture) orelse return;
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = std.fmt.bufPrintSentinel(&dir_buf, "{s}", .{std.fs.path.dirname(file) orelse return}, 0) catch return;
    if (c.g_mkdir_with_parents(dir.ptr, 0o700) != 0) return;
    // Renamed into place, so that no half-written picture is read, and the folder's time
    // tells of it
    var tmp_buf: [std.fs.max_path_bytes]u8 = undefined;
    const tmp = std.fmt.bufPrintSentinel(&tmp_buf, "{s}.tmp", .{file}, 0) catch return;
    if (c.gdk_texture_save_to_png(texture, tmp.ptr) == 0 or c.g_rename(tmp.ptr, file.ptr) != 0) _ = c.g_remove(tmp.ptr);
}

/// The pictures of `old` kept for `new`, as the file was renamed
pub fn moved(old: []const u8, new: []const u8) void {
    for ([_]Picture{ .cover, .page }) |picture| {
        var from_buf: [std.fs.max_path_bytes]u8 = undefined;
        var to_buf: [std.fs.max_path_bytes]u8 = undefined;
        const from = filePath(&from_buf, old, picture) orelse continue;
        const to = filePath(&to_buf, new, picture) orelse continue;
        _ = c.g_rename(from.ptr, to.ptr);
    }
}

pub fn delete(path: []const u8, picture: Picture) void {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const file = filePath(&buf, path, picture) orelse return;
    _ = c.g_remove(file.ptr);
}
