//! Cached cover and reading-position PNGs under `$XDG_CACHE_HOME/trapezist/covers`, keyed by path hash.

const std = @import("std");
const c = @import("c");
const ui = @import("ui.zig");

/// Maximum cover pixel dimensions (for 2x displays).
pub const cover_px = .{ .w = 368, .h = 520 };

pub const Picture = enum { cover, page };

pub fn filePath(buf: []u8, path: []const u8, picture: Picture) ?[:0]const u8 {
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(path, &digest, .{});
    const hex = std.fmt.bytesToHex(digest[0..8], .lower);
    var dir_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const suffix = switch (picture) {
        .cover => "",
        .page => "-page",
    };
    return std.fmt.bufPrintSentinel(buf, "{s}/{s}{s}.png", .{ ui.paths.covers(&dir_buf) orelse return null, hex, suffix }, 0) catch null;
}

/// Load cached `picture` for `path`, if present; caller owns the returned texture.
pub fn load(path: []const u8, picture: Picture) ?*c.GdkTexture {
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const file = filePath(&buf, path, picture) orelse return null;
    return c.gdk_texture_new_from_filename(file.ptr, null);
}

/// Load cached `picture` via `std.Io` file reads (cancelable and avoids GLib GVfs setup on workers).
/// Caller owns the returned texture.
pub fn loadIo(io: std.Io, path: []const u8, picture: Picture) ?*c.GdkTexture {
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const file = filePath(&buf, path, picture) orelse return null;
    const data = std.Io.Dir.cwd().readFileAlloc(io, file, std.heap.c_allocator, .limited(16 << 20)) catch return null;
    defer std.heap.c_allocator.free(data);
    const bytes = c.g_bytes_new(data.ptr, data.len) orelse return null;
    defer c.g_bytes_unref(bytes);
    return c.gdk_texture_new_from_bytes(bytes, null);
}

pub const Size = struct { w: u32, h: u32 };

/// Width and height of `path`'s cached cover PNG from its 24-byte IHDR header, without decoding pixels.
pub fn dimensions(io: std.Io, path: []const u8) ?Size {
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const file_path = filePath(&buf, path, .cover) orelse return null;
    const file = std.Io.Dir.openFileAbsolute(io, file_path, .{}) catch return null;
    defer file.close(io);
    var head: [24]u8 = undefined;
    if ((file.readPositionalAll(io, &head, 0) catch return null) < head.len) return null;
    return pngDimensions(&head);
}

fn pngDimensions(head: *const [24]u8) ?Size {
    if (!std.mem.eql(u8, head[0..8], "\x89PNG\r\n\x1a\n")) return null;
    if (!std.mem.eql(u8, head[12..16], "IHDR")) return null;
    return .{
        .w = std.mem.readInt(u32, head[16..20], .big),
        .h = std.mem.readInt(u32, head[20..24], .big),
    };
}

/// File mtime in microseconds since Unix epoch, or null if absent.
pub fn modified(io: std.Io, file_path: []const u8) ?i64 {
    const stat = std.Io.Dir.cwd().statFile(io, file_path, .{}) catch return null;
    return stat.mtime.toMicroseconds();
}

/// Cache mtime for `path`'s `picture` in microseconds, or 0 if missing.
pub fn version(io: std.Io, path: []const u8, picture: Picture) i64 {
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    return modified(io, filePath(&buf, path, picture) orelse return 0) orelse 0;
}

/// True if `path`'s cached `picture` exists and is at least as new as `path`.
pub fn isFresh(io: std.Io, path: []const u8, picture: Picture) bool {
    const pic_mtime = version(io, path, picture);
    if (pic_mtime == 0) return false;
    const doc_mtime = modified(io, path) orelse return false;
    return pic_mtime >= doc_mtime;
}

/// Directory mtime of the covers cache (bumped by atomic renames and deletes across processes).
pub fn dirVersion(io: std.Io) i64 {
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    return modified(io, ui.paths.covers(&buf) orelse return 0) orelse 0;
}

/// Atomically save `texture` as `path`'s cached `picture`.
pub fn save(io: std.Io, path: []const u8, picture: Picture, texture: *c.GdkTexture) void {
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const file = filePath(&buf, path, picture) orelse return;
    if (!ui.makeParentDir(io, file)) return;
    const png = c.gdk_texture_save_to_png_bytes(texture) orelse return;
    defer c.g_bytes_unref(png);
    var len: usize = 0;
    const data: [*]const u8 = @ptrCast(c.g_bytes_get_data(png, &len) orelse return);
    _ = ui.writeFile(io, file, data[0..len]);
}

/// Re-key cached pictures when a document moves from `old` to `new`.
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
