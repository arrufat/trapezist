//! A zip archive written again with some entries replaced or added, through MuPDF's archive
//! reader and zip writer: beside the file, then moved over it

const std = @import("std");
const Io = std.Io;

const mc = @import("mupdf_c");
const mupdf = @import("../mupdf.zig");
const Files = @import("Files.zig");

pub const Error = error{ NotZip, OpenFailed, SaveFailed };

/// An entry's name in the archive and what it holds
pub const Entry = struct { name: [:0]const u8, data: []const u8 };

/// `path`, a zip, with `entries` in place of those so named, or added after the rest. An
/// EPUB's "mimetype" stays first and stored, as the format asks; text is compressed, and
/// what is compressed already, as pictures, is stored
pub fn rewrite(io: Io, fz: *mupdf.Context, path: [:0]const u8, entries: []const Entry) Error!void {
    const zip = (mupdf.call(fz, .fz_open_archive, .{path.ptr}) catch null) orelse return error.OpenFailed;
    // Closed before the new file moves over it, which Windows refuses while it's open
    var zip_open = true;
    defer if (zip_open) mc.fz_drop_archive(fz, zip);
    if (!std.mem.eql(u8, std.mem.span(mc.fz_archive_format(fz, zip)), "zip")) return error.NotZip;
    const count: usize = @intCast(mupdf.call(fz, .fz_count_archive_entries, .{zip}) catch return error.OpenFailed);

    var beside: Files.Beside = Files.Beside.init(io, path) catch return error.SaveFailed;
    const writer = (mupdf.call(fz, .fz_new_zip_writer, .{beside.path().ptr}) catch null) orelse return error.SaveFailed;
    var committed = false;
    defer {
        mc.fz_drop_zip_writer(fz, writer);
        if (!committed) beside.abandon(io);
    }

    var used: [8]bool = @splat(false);
    std.debug.assert(entries.len <= used.len);
    const mimetype_first = (mupdf.call(fz, .fz_has_archive_entry, .{ zip, "mimetype" }) catch 0) != 0;
    if (mimetype_first) try copyEntry(fz, zip, writer, "mimetype", entries, &used);
    for (0..count) |i| {
        const name = mupdf.call(fz, .fz_list_archive_entry, .{ zip, @as(c_int, @intCast(i)) }) catch return error.OpenFailed;
        const n = std.mem.span(name orelse continue);
        // Folders are implied by their files
        if (n.len == 0 or n[n.len - 1] == '/') continue;
        if (mimetype_first and std.mem.eql(u8, n, "mimetype")) continue;
        try copyEntry(fz, zip, writer, name.?, entries, &used);
    }
    for (entries, used[0..entries.len]) |e, u| {
        if (!u) try put(fz, writer, e.name, e.data);
    }
    mupdf.call(fz, .fz_close_zip_writer, .{writer}) catch return error.SaveFailed;
    mc.fz_drop_archive(fz, zip);
    zip_open = false;
    beside.commit(io, path) catch return error.SaveFailed;
    committed = true;
}

/// Entry `name` of `zip` into `writer`, or the replacement for it
fn copyEntry(fz: *mupdf.Context, zip: *mc.fz_archive, writer: *mc.fz_zip_writer, name: [*:0]const u8, entries: []const Entry, used: []bool) Error!void {
    const n = std.mem.span(name);
    for (entries, used[0..entries.len]) |e, *u| {
        if (!std.mem.eql(u8, e.name, n)) continue;
        u.* = true;
        return put(fz, writer, e.name, e.data);
    }
    const buf = mupdf.call(fz, .fz_read_archive_entry, .{ zip, name }) catch return error.OpenFailed;
    defer mc.fz_drop_buffer(fz, buf);
    mupdf.call(fz, .fz_write_zip_entry, .{ writer, name, buf, @as(c_int, @intFromBool(compressible(n))) }) catch return error.SaveFailed;
}

fn put(fz: *mupdf.Context, writer: *mc.fz_zip_writer, name: [:0]const u8, data: []const u8) Error!void {
    const buf = mupdf.call(fz, .fz_new_buffer_from_copied_data, .{ data.ptr, data.len }) catch return error.SaveFailed;
    defer mc.fz_drop_buffer(fz, buf);
    mupdf.call(fz, .fz_write_zip_entry, .{ writer, name.ptr, buf, @as(c_int, @intFromBool(compressible(name))) }) catch return error.SaveFailed;
}

/// Text, which deflate shrinks; not the "mimetype" an EPUB keeps stored, nor pictures and
/// fonts, compressed already
fn compressible(name: []const u8) bool {
    if (std.mem.eql(u8, name, "mimetype")) return false;
    const ext = std.fs.path.extension(name);
    inline for (.{ ".xml", ".opf", ".ncx", ".html", ".xhtml", ".htm", ".css", ".svg", ".txt", ".js" }) |e| {
        if (std.ascii.eqlIgnoreCase(ext, e)) return true;
    }
    return false;
}

/// The bytes of entry `name`, owned by the caller; null if it has none
pub fn read(allocator: std.mem.Allocator, fz: *mupdf.Context, zip: *mc.fz_archive, name: [*:0]const u8) error{OutOfMemory}!?[]u8 {
    if ((mupdf.call(fz, .fz_has_archive_entry, .{ zip, name }) catch 0) == 0) return null;
    const buf = mupdf.call(fz, .fz_read_archive_entry, .{ zip, name }) catch return null;
    defer mc.fz_drop_buffer(fz, buf);
    var data: [*c]u8 = undefined;
    const len = mc.fz_buffer_storage(fz, buf, &data);
    return try allocator.dupe(u8, data[0..len]);
}
