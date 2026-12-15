//! EPUB details from the package file; MuPDF's title drops non-ASCII letters, and it reads
//! neither subjects nor dates

const std = @import("std");
const Allocator = std.mem.Allocator;

const mc = @import("mupdf_c");
const mupdf = @import("../mupdf.zig");

/// <dc:title> from the package file named in META-INF/container.xml; null if missing
pub fn title(allocator: Allocator, fz: *mupdf.Context, path: [:0]const u8) ?[:0]u8 {
    var package = Package.open(fz, path) orelse return null;
    defer package.close(fz);
    return joined(allocator, package.metadata(), "title", "") catch null;
}

/// What a library lists of a book; each null if missing
pub const Info = struct {
    title: ?[:0]u8 = null,
    /// Every <dc:creator>, comma-separated
    author: ?[:0]u8 = null,
    /// Every <dc:subject>, comma-separated
    subject: ?[:0]u8 = null,
    /// <dc:date>, as written: "2019", "2019-05-04"…
    date: ?[:0]u8 = null,

    pub fn deinit(self: Info, allocator: Allocator) void {
        inline for (.{ self.title, self.author, self.subject, self.date }) |field| if (field) |f| allocator.free(f);
    }
};

pub fn info(allocator: Allocator, fz: *mupdf.Context, path: [:0]const u8) Allocator.Error!Info {
    var package = Package.open(fz, path) orelse return .{};
    defer package.close(fz);
    const meta = package.metadata();
    var result: Info = .{};
    errdefer result.deinit(allocator);
    result.title = try joined(allocator, meta, "title", "");
    result.author = try joined(allocator, meta, "creator", ", ");
    result.subject = try joined(allocator, meta, "subject", ", ");
    result.date = try joined(allocator, meta, "date", "");
    return result;
}

/// The package file, parsed
const Package = struct {
    zip: *mc.fz_archive,
    opf: *mc.fz_xml,

    fn open(fz: *mupdf.Context, path: [:0]const u8) ?Package {
        const zip = mupdf.call(fz, .fz_open_archive, .{path.ptr}) catch return null;
        errdefer mc.fz_drop_archive(fz, zip);
        const container = parse(fz, zip, "META-INF/container.xml") orelse return null;
        defer mc.fz_drop_xml(fz, container);
        const rootfile = mc.fz_xml_find_dfs(mc.fz_xml_root(container), "rootfile", null, null);
        const opf = parse(fz, zip, mc.fz_xml_att(rootfile, "full-path") orelse return null) orelse return null;
        return .{ .zip = zip, .opf = opf };
    }

    fn close(self: *Package, fz: *mupdf.Context) void {
        mc.fz_drop_xml(fz, self.opf);
        mc.fz_drop_archive(fz, self.zip);
    }

    /// <metadata>, or the whole package if it has none, as some books put it elsewhere
    fn metadata(self: Package) ?*mc.fz_xml {
        const root = mc.fz_xml_root(self.opf);
        return mc.fz_xml_find_dfs(root, "metadata", null, null) orelse root;
    }
};

/// The text of every `tag` element under `parent`, in order, trimmed and joined with
/// `sep`; the first only if `sep` is empty. Null if none has any
pub fn joined(allocator: Allocator, parent: ?*mc.fz_xml, tag: [*:0]const u8, sep: []const u8) Allocator.Error!?[:0]u8 {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    var element = mc.fz_xml_find_dfs(parent, tag, null, null);
    while (element) |e| : (element = mc.fz_xml_find_next_dfs_top(e, tag, null, null, parent)) {
        const start = out.items.len;
        if (start > 0) try out.appendSlice(allocator, sep);
        const text_start = out.items.len;
        try appendText(allocator, &out, e);
        const text = std.mem.trim(u8, out.items[text_start..], " \t\r\n");
        if (text.len == 0) {
            out.shrinkRetainingCapacity(start);
            continue;
        }
        std.mem.copyForwards(u8, out.items[text_start..], text);
        out.shrinkRetainingCapacity(text_start + text.len);
        if (sep.len == 0) break;
    }
    if (out.items.len == 0) return null;
    return try out.toOwnedSliceSentinel(allocator, 0);
}

/// The text under `element`, child elements' included
pub fn appendText(allocator: Allocator, out: *std.ArrayList(u8), element: *mc.fz_xml) Allocator.Error!void {
    var child = mc.fz_xml_down(element);
    while (child) |ch| : (child = mc.fz_xml_next(ch)) {
        if (mc.fz_xml_text(ch)) |text| {
            try out.appendSlice(allocator, std.mem.span(text));
        } else try appendText(allocator, out, ch);
    }
}

pub fn parse(fz: *mupdf.Context, zip: *mc.fz_archive, name: [*:0]const u8) ?*mc.fz_xml {
    const buf = mupdf.call(fz, .fz_read_archive_entry, .{ zip, name }) catch return null;
    defer mc.fz_drop_buffer(fz, buf);
    return mupdf.call(fz, .fz_parse_xml, .{ buf, @as(c_int, 0) }) catch null;
}
