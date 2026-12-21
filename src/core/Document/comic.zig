//! Comic book metadata from `ComicInfo.xml` (not exposed by MuPDF's CBZ handler).

const std = @import("std");
const Allocator = std.mem.Allocator;

const mc = @import("mupdf_c");
const mupdf = @import("../mupdf.zig");
const xml_read = @import("../xml.zig");
const archive = @import("archive.zig");
const xml_edit = @import("xml_edit.zig");

pub const entry_name = "ComicInfo.xml";

/// Fields to update in `ComicInfo.xml`; null leaves the field unchanged, empty removes it.
pub const Written = struct {
    title: ?[]const u8 = null,
    writer: ?[]const u8 = null,
    summary: ?[]const u8 = null,
    tags: ?[]const u8 = null,
};

pub const WriteError = archive.Error || xml_edit.Error;

const empty_info =
    \\<?xml version="1.0" encoding="utf-8"?>
    \\<ComicInfo xmlns:xsd="http://www.w3.org/2001/XMLSchema" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance">
    \\</ComicInfo>
    \\
;

/// Updates or creates `ComicInfo.xml` inside the CBZ archive at `path`.
pub fn write(allocator: Allocator, io: std.Io, fz: *mupdf.Context, path: [:0]const u8, values: Written) WriteError!void {
    var xml = read: {
        const zip = mupdf.call(fz, .fz_open_archive, .{path.ptr}) catch return error.OpenFailed;
        defer mc.fz_drop_archive(fz, zip);
        break :read (try archive.read(allocator, fz, zip, entry_name)) orelse try allocator.dupe(u8, empty_info);
    };
    defer allocator.free(xml);
    const fields = [_]struct { []const u8, ?[]const u8 }{
        .{ "Title", values.title },
        .{ "Writer", values.writer },
        .{ "Summary", values.summary },
        .{ "Tags", values.tags },
    };
    for (fields) |f| {
        const value = f[1] orelse continue;
        const trimmed = std.mem.trim(u8, value, " \t\r\n");
        const one: []const []const u8 = if (trimmed.len > 0) &.{trimmed} else &.{};
        const next = try xml_edit.setElements(allocator, xml, "ComicInfo", f[0], one);
        allocator.free(xml);
        xml = next;
    }
    try archive.rewrite(allocator, io, path, &.{.{ .name = entry_name, .data = xml }});
}

/// Parsed `ComicInfo.xml` metadata; free with `deinit`.
pub const Info = struct {
    title: ?[:0]u8 = null,
    series: ?[:0]u8 = null,
    number: ?[:0]u8 = null,
    writer: ?[:0]u8 = null,
    year: ?u16 = null,
    tags: ?[:0]u8 = null,
    summary: ?[:0]u8 = null,

    pub fn deinit(self: Info, allocator: Allocator) void {
        inline for (.{ self.title, self.series, self.number, self.writer, self.tags, self.summary }) |field| if (field) |f| allocator.free(f);
    }

    /// Returns `title`, else `series #number` or `series`; null if neither is present. Caller frees.
    pub fn displayTitle(self: Info, allocator: Allocator) Allocator.Error!?[:0]u8 {
        if (self.title) |t| return try allocator.dupeSentinel(u8, t, 0);
        const series = self.series orelse return null;
        if (self.number) |n| return try std.fmt.allocPrintSentinel(allocator, "{s} #{s}", .{ series, n }, 0);
        return try allocator.dupeSentinel(u8, series, 0);
    }
};

/// Reads `ComicInfo.xml` from the CBZ archive at `path`; returns empty `Info` if missing or unreadable.
pub fn info(allocator: Allocator, fz: *mupdf.Context, path: [:0]const u8) Allocator.Error!Info {
    const zip = mupdf.call(fz, .fz_open_archive, .{path.ptr}) catch return .{};
    defer mc.fz_drop_archive(fz, zip);
    const xml = xml_read.parseEntry(fz, zip, entry_name) orelse return .{};
    defer mc.fz_drop_xml(fz, xml);
    const root = mc.fz_xml_find_dfs(mc.fz_xml_root(xml), "ComicInfo", null, null) orelse return .{};

    var result: Info = .{};
    errdefer result.deinit(allocator);
    result.title = try xml_read.joined(allocator, root, "Title", "");
    result.series = try xml_read.joined(allocator, root, "Series", "");
    result.number = try xml_read.joined(allocator, root, "Number", "");
    result.writer = try xml_read.joined(allocator, root, "Writer", "");
    result.tags = try xml_read.joined(allocator, root, "Tags", "") orelse try xml_read.joined(allocator, root, "Genre", "");
    result.summary = try xml_read.joined(allocator, root, "Summary", "");
    if (try xml_read.joined(allocator, root, "Year", "")) |y| {
        defer allocator.free(y);
        result.year = std.fmt.parseInt(u16, y, 10) catch null;
    }
    return result;
}
