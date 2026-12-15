//! EPUB details from the package file; MuPDF's title drops non-ASCII letters, and it reads
//! neither subjects nor dates

const std = @import("std");
const Allocator = std.mem.Allocator;

const mc = @import("mupdf_c");
const mupdf = @import("../mupdf.zig");
const archive = @import("archive.zig");
const xml_edit = @import("xml_edit.zig");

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
    description: ?[:0]u8 = null,

    pub fn deinit(self: Info, allocator: Allocator) void {
        inline for (.{ self.title, self.author, self.subject, self.date, self.description }) |field| if (field) |f| allocator.free(f);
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
    result.description = try joined(allocator, meta, "description", "");
    return result;
}

/// What to write into a book's package; null leaves a field as it is, empty removes it
pub const Written = struct {
    /// <dc:title>
    title: ?[]const u8 = null,
    /// One <dc:creator>, in place of all
    author: ?[]const u8 = null,
    /// <dc:description>
    description: ?[]const u8 = null,
    /// A <dc:subject> each, comma- or semicolon-separated
    subjects: ?[]const u8 = null,
};

const dc_namespace = "http://purl.org/dc/elements/1.1/";

pub const WriteError = archive.Error || xml_edit.Error;

/// `values` into the package of the book at `path`, the rest of it kept as it was
pub fn write(allocator: Allocator, io: std.Io, fz: *mupdf.Context, path: [:0]const u8, values: Written) WriteError!void {
    var entry_name: [std.fs.max_path_bytes]u8 = undefined;
    var opf_name: [:0]const u8 = undefined;
    // Read, and the archive closed before it's written again
    var opf = read: {
        const zip = mupdf.call(fz, .fz_open_archive, .{path.ptr}) catch return error.OpenFailed;
        defer mc.fz_drop_archive(fz, zip);
        opf_name = packageName(fz, zip, &entry_name) orelse return error.OpenFailed;
        break :read (try archive.read(allocator, fz, zip, opf_name.ptr)) orelse return error.OpenFailed;
    };
    defer allocator.free(opf);

    var name_buf: [64]u8 = undefined;
    // Copied, as each edit frees the text it was found in. Not declared, the elements would
    // have to be written in a namespace of their own
    var prefix_buf: [32]u8 = undefined;
    const found = xml_edit.prefixFor(opf, dc_namespace) orelse return error.NoContainer;
    if (found.len > prefix_buf.len) return error.NoContainer;
    const prefix = prefix_buf[0..found.len];
    @memcpy(prefix, found);
    // What the book says now, to know its names whole, commas and all
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    const parsed = mupdf.parseXml(fz, opf, false) catch return error.OpenFailed;
    defer mc.fz_drop_xml(fz, parsed);
    const meta = mc.fz_xml_find_dfs(mc.fz_xml_root(parsed), "metadata", null, null) orelse mc.fz_xml_root(parsed);

    const fields = [_]struct { [:0]const u8, ?[]const u8, bool }{
        .{ "title", values.title, false },
        .{ "creator", values.author, true },
        .{ "description", values.description, false },
        .{ "subject", values.subjects, true },
    };
    var list_buf: [64][]const u8 = undefined;
    for (fields) |f| {
        const value = f[1] orelse continue;
        const name = std.fmt.bufPrint(&name_buf, "{s}:{s}", .{ prefix, f[0] }) catch return error.OpenFailed;
        const trimmed = std.mem.trim(u8, value, " \t\r\n");
        const list: []const []const u8 = if (f[2])
            list_buf[0..splitList(trimmed, try texts(arena.allocator(), meta, f[0]), &list_buf)]
        else if (trimmed.len > 0) &.{trimmed} else &.{};
        const next = try xml_edit.setElements(allocator, opf, "metadata", name, list);
        allocator.free(opf);
        opf = next;
    }
    try archive.rewrite(allocator, io, path, &.{.{ .name = opf_name, .data = opf }});
}

/// The trimmed text of each element `tag` under `parent`, those empty left out
fn texts(arena: Allocator, parent: ?*mc.fz_xml, tag: [*:0]const u8) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var element = mc.fz_xml_find_dfs(parent, tag, null, null);
    while (element) |e| : (element = mc.fz_xml_find_next_dfs_top(e, tag, null, null, parent)) {
        var text: std.ArrayList(u8) = .empty;
        try appendText(arena, &text, e);
        const t = std.mem.trim(u8, text.items, " \t\r\n");
        if (t.len > 0) try out.append(arena, t);
    }
    return out.items;
}

/// `list`'s entries, separated by commas or semicolons, into `out`; how many. Those `known`
/// are taken whole, so that "Müller, Anna" stays one name
fn splitList(list: []const u8, known: []const []const u8, out: [][]const u8) usize {
    var n: usize = 0;
    var rest = list;
    while (n < out.len) {
        rest = std.mem.trimStart(u8, rest, " \t\r\n,;");
        if (rest.len == 0) break;
        const whole = for (known) |k| {
            if (std.mem.startsWith(u8, rest, k) and (rest.len == k.len or std.mem.findScalar(u8, ",;", rest[k.len]) != null)) break k;
        } else null;
        const entry = whole orelse rest[0 .. std.mem.findAny(u8, rest, ",;") orelse rest.len];
        rest = rest[entry.len..];
        const t = std.mem.trim(u8, entry, " \t\r\n");
        if (t.len == 0) continue;
        out[n] = t;
        n += 1;
    }
    return n;
}

test "a list splits at commas and semicolons, but for the entries known" {
    var out: [8][]const u8 = undefined;
    const n = splitList("Müller, Anna, Ben Ng; Cleo", &.{"Müller, Anna"}, &out);
    try std.testing.expectEqual(@as(usize, 3), n);
    try std.testing.expectEqualStrings("Müller, Anna", out[0]);
    try std.testing.expectEqualStrings("Ben Ng", out[1]);
    try std.testing.expectEqualStrings("Cleo", out[2]);
    try std.testing.expectEqual(@as(usize, 2), splitList("Müller, Annabel", &.{"Müller, Anna"}, &out));
}

/// The package file's entry name, as META-INF/container.xml gives it, copied into `buf`
fn packageName(fz: *mupdf.Context, zip: *mc.fz_archive, buf: []u8) ?[:0]const u8 {
    const container = parse(fz, zip, "META-INF/container.xml") orelse return null;
    defer mc.fz_drop_xml(fz, container);
    const rootfile = mc.fz_xml_find_dfs(mc.fz_xml_root(container), "rootfile", null, null);
    const full_path = std.mem.span(mc.fz_xml_att(rootfile, "full-path") orelse return null);
    return std.fmt.bufPrintSentinel(buf, "{s}", .{full_path}, 0) catch null;
}

/// The package file, parsed
const Package = struct {
    zip: *mc.fz_archive,
    opf: *mc.fz_xml,

    fn open(fz: *mupdf.Context, path: [:0]const u8) ?Package {
        const zip = mupdf.call(fz, .fz_open_archive, .{path.ptr}) catch return null;
        errdefer mc.fz_drop_archive(fz, zip);
        var name_buf: [std.fs.max_path_bytes]u8 = undefined;
        const name = packageName(fz, zip, &name_buf) orelse return null;
        const opf = parse(fz, zip, name.ptr) orelse return null;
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
