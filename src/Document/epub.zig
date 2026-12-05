//! An EPUB's title, read from its package file: MuPDF's drops its non-ASCII letters

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

/// The <dc:title> of the EPUB at `path`, from the package file META-INF/container.xml
/// names; null when anything is missing
pub fn title(allocator: Allocator, io: Io, path: []const u8) ?[]u8 {
    const file = Io.Dir.cwd().openFile(io, path, .{}) catch return null;
    defer file.close(io);
    var read_buf: [4096]u8 = undefined;
    var reader = file.reader(io, &read_buf);
    const container = zipEntry(allocator, &reader, "META-INF/container.xml") orelse return null;
    defer allocator.free(container);
    const opf_path = xmlAttr(container, "rootfile", "full-path") orelse return null;
    const opf = zipEntry(allocator, &reader, opf_path) orelse return null;
    defer allocator.free(opf);
    const text = xmlText(opf, "dc:title") orelse xmlText(opf, "title") orelse return null;
    return xmlUnescape(allocator, text);
}

/// The contents of the zip entry `name`, if there is one and it is small
fn zipEntry(allocator: Allocator, reader: *Io.File.Reader, name: []const u8) ?[]u8 {
    var it = std.zip.Iterator.init(reader) catch return null;
    var name_buf: [256]u8 = undefined;
    while (it.next() catch return null) |entry| {
        const entry_name = entry.getFilename(reader, &name_buf, .{}) catch continue;
        if (!std.mem.eql(u8, entry_name, name)) continue;
        if (entry.uncompressed_size > 1 << 22) return null;
        const out = allocator.alloc(u8, @intCast(entry.uncompressed_size)) catch return null;
        var w: Io.Writer = .fixed(out);
        entry.extractTo(reader, &w) catch {
            allocator.free(out);
            return null;
        };
        return out;
    }
    return null;
}

/// What follows the name of the first element `tag` in `xml`
fn xmlFind(xml: []const u8, tag: []const u8) ?[]const u8 {
    var i: usize = 0;
    while (std.mem.indexOfScalarPos(u8, xml, i, '<')) |at| : (i = at + 1) {
        const rest = xml[at + 1 ..];
        if (!std.mem.startsWith(u8, rest, tag) or rest.len == tag.len) continue;
        // Not a longer name that starts alike
        switch (rest[tag.len]) {
            ' ', '\t', '\r', '\n', '/', '>' => return rest[tag.len..],
            else => {},
        }
    }
    return null;
}

/// The value of attribute `attr` of the first element `tag` in `xml`, as written
fn xmlAttr(xml: []const u8, tag: []const u8, attr: []const u8) ?[]const u8 {
    const rest = xmlFind(xml, tag) orelse return null;
    const head = rest[0 .. std.mem.indexOfScalar(u8, rest, '>') orelse return null];
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, head, i, attr)) |at| : (i = at + 1) {
        if (at == 0 or !std.ascii.isWhitespace(head[at - 1])) continue;
        const after = std.mem.trimStart(u8, head[at + attr.len ..], " \t\r\n");
        if (after.len == 0 or after[0] != '=') continue;
        const value = std.mem.trimStart(u8, after[1..], " \t\r\n");
        if (value.len == 0 or (value[0] != '"' and value[0] != '\'')) return null;
        const end = std.mem.indexOfScalarPos(u8, value, 1, value[0]) orelse return null;
        return value[1..end];
    }
    return null;
}

/// The text of the first element `tag` in `xml`, as written
fn xmlText(xml: []const u8, tag: []const u8) ?[]const u8 {
    const rest = xmlFind(xml, tag) orelse return null;
    const open_end = std.mem.indexOfScalar(u8, rest, '>') orelse return null;
    if (open_end > 0 and rest[open_end - 1] == '/') return null;
    const body = rest[open_end + 1 ..];
    return body[0 .. std.mem.indexOfScalar(u8, body, '<') orelse return null];
}

/// `text` with its character and entity references replaced
fn xmlUnescape(allocator: Allocator, text: []const u8) ?[]u8 {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    var i: usize = 0;
    while (std.mem.indexOfScalarPos(u8, text, i, '&')) |amp| {
        const end = std.mem.indexOfScalarPos(u8, text, amp, ';') orelse break;
        const ref = text[amp + 1 .. end];
        const entities = [_]struct { []const u8, []const u8 }{ .{ "amp", "&" }, .{ "lt", "<" }, .{ "gt", ">" }, .{ "quot", "\"" }, .{ "apos", "'" } };
        var buf: [4]u8 = undefined;
        const char: []const u8 = for (entities) |e| {
            if (std.mem.eql(u8, ref, e[0])) break e[1];
        } else if (ref.len > 1 and ref[0] == '#') char: {
            const hex = ref[1] == 'x' or ref[1] == 'X';
            const cp = std.fmt.parseInt(u21, ref[if (hex) 2 else 1..], if (hex) 16 else 10) catch break :char text[amp .. end + 1];
            break :char buf[0 .. std.unicode.utf8Encode(cp, &buf) catch break :char text[amp .. end + 1]];
        } else text[amp .. end + 1];
        out.appendSlice(allocator, text[i..amp]) catch return null;
        out.appendSlice(allocator, char) catch return null;
        i = end + 1;
    }
    out.appendSlice(allocator, text[i..]) catch return null;
    return out.toOwnedSlice(allocator) catch null;
}
