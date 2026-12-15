//! Comic book details from ComicInfo.xml, which MuPDF doesn't read: drop this if MuPDF ever
//! looks them up for its CBZ documents

const std = @import("std");
const Allocator = std.mem.Allocator;

const mc = @import("mupdf_c");
const mupdf = @import("../mupdf.zig");
const epub = @import("epub.zig");

/// Where comic archives keep their details, as ComicRack started it
pub const entry_name = "ComicInfo.xml";

/// What a library lists of a comic; each null if missing
pub const Info = struct {
    title: ?[:0]u8 = null,
    series: ?[:0]u8 = null,
    number: ?[:0]u8 = null,
    writer: ?[:0]u8 = null,
    year: ?u16 = null,
    /// <Tags>, else <Genre>
    tags: ?[:0]u8 = null,
    summary: ?[:0]u8 = null,

    pub fn deinit(self: Info, allocator: Allocator) void {
        inline for (.{ self.title, self.series, self.number, self.writer, self.tags, self.summary }) |field| if (field) |f| allocator.free(f);
    }

    /// The title, else "Series #Number", else the series; owned
    pub fn displayTitle(self: Info, allocator: Allocator) Allocator.Error!?[:0]u8 {
        if (self.title) |t| return try allocator.dupeSentinel(u8, t, 0);
        const series = self.series orelse return null;
        if (self.number) |n| return try std.fmt.allocPrintSentinel(allocator, "{s} #{s}", .{ series, n }, 0);
        return try allocator.dupeSentinel(u8, series, 0);
    }
};

/// Empty if the archive has no ComicInfo.xml
pub fn info(allocator: Allocator, fz: *mupdf.Context, path: [:0]const u8) Allocator.Error!Info {
    const zip = mupdf.call(fz, .fz_open_archive, .{path.ptr}) catch return .{};
    defer mc.fz_drop_archive(fz, zip);
    const xml = epub.parse(fz, zip, entry_name) orelse return .{};
    defer mc.fz_drop_xml(fz, xml);
    const root = mc.fz_xml_find_dfs(mc.fz_xml_root(xml), "ComicInfo", null, null) orelse return .{};

    var result: Info = .{};
    errdefer result.deinit(allocator);
    result.title = try text(allocator, root, "Title");
    result.series = try text(allocator, root, "Series");
    result.number = try text(allocator, root, "Number");
    result.writer = try text(allocator, root, "Writer");
    result.tags = try text(allocator, root, "Tags") orelse try text(allocator, root, "Genre");
    result.summary = try text(allocator, root, "Summary");
    if (try text(allocator, root, "Year")) |y| {
        defer allocator.free(y);
        result.year = std.fmt.parseInt(u16, y, 10) catch null;
    }
    return result;
}

/// The trimmed text of `root`'s child `tag`; null if missing or blank
fn text(allocator: Allocator, root: *mc.fz_xml, tag: [*:0]const u8) Allocator.Error!?[:0]u8 {
    const element = mc.fz_xml_find_down(root, tag) orelse return null;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    try epub.appendText(allocator, &out, element);
    const trimmed = std.mem.trim(u8, out.items, " \t\r\n");
    if (trimmed.len == 0) return null;
    return try allocator.dupeSentinel(u8, trimmed, 0);
}
