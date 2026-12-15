//! XML changed as text: the elements asked for are replaced in place, and everything else
//! is kept byte for byte, as an EPUB's package or a comic's ComicInfo.xml must be.
//!
//! Hand-built on purpose: MuPDF's DOM can't write back what it read. Its parser drops
//! namespace prefixes (dc:title reads as title), and fz_write_xml writes each byte of a
//! non-ASCII character as a character reference of its own ("é" as "&#xc3;&#xa9;"). Drop
//! this for fz_dom_* and fz_write_xml once MuPDF keeps both.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Error = error{ NoContainer, OutOfMemory };

const Tag = struct {
    start: usize,
    /// Past its ">"
    end: usize,
    /// As written, "dc:title"
    name: []const u8,
    kind: enum { open, close, empty, other },

    fn local(self: Tag) []const u8 {
        const colon = std.mem.findScalarLast(u8, self.name, ':') orelse return self.name;
        return self.name[colon + 1 ..];
    }
};

/// The next tag from `from`, comments, CDATA and declarations as `.other`
fn nextTag(xml: []const u8, from: usize) ?Tag {
    const start = std.mem.findScalarPos(u8, xml, from, '<') orelse return null;
    const rest = xml[start..];
    inline for (.{ .{ "<!--", "-->" }, .{ "<![CDATA[", "]]>" }, .{ "<?", "?>" } }) |pair| {
        if (std.mem.startsWith(u8, rest, pair[0])) {
            const close = std.mem.findPos(u8, xml, start + pair[0].len, pair[1]) orelse return null;
            return .{ .start = start, .end = close + pair[1].len, .name = "", .kind = .other };
        }
    }
    const closing = rest.len > 1 and rest[1] == '/';
    const name_start = start + 1 + @intFromBool(closing);
    var i = name_start;
    while (i < xml.len and !std.ascii.isWhitespace(xml[i]) and xml[i] != '>' and xml[i] != '/') : (i += 1) {}
    const name = xml[name_start..i];
    // Past the attributes, whose values may hold ">"
    var quote: ?u8 = null;
    while (i < xml.len) : (i += 1) {
        const ch = xml[i];
        if (quote) |q| {
            if (ch == q) quote = null;
        } else if (ch == '"' or ch == '\'') {
            quote = ch;
        } else if (ch == '>') break;
    }
    if (i >= xml.len) return null;
    const kind: @FieldType(Tag, "kind") = if (rest[1] == '!') .other else if (closing) .close else if (xml[i - 1] == '/') .empty else .open;
    return .{ .start = start, .end = i + 1, .name = name, .kind = kind };
}

/// An element: its tags, as written
const Element = struct {
    open: Tag,
    /// Its end tag; none for an empty element
    close: ?Tag,

    fn end(self: Element) usize {
        return if (self.close) |c| c.end else self.open.end;
    }
};

/// `xml` with the elements named `name`, as written with its prefix, inside the first
/// element whose local name is `container`, holding `values`, one element each, where the
/// first of them stood, or before the container's end if there were none. An element that
/// holds a value already is kept as it is; a value changed takes the attributes of one that
/// is left over, but its file-as, as that sorts the old value. No values removes them all.
/// Owned.
pub fn setElements(allocator: Allocator, xml: []const u8, container: []const u8, name: []const u8, values: []const []const u8) Error![]u8 {
    // The container, and where it ends
    var pos: usize = 0;
    const open = while (nextTag(xml, pos)) |tag| : (pos = tag.end) {
        if (tag.kind == .open and std.mem.eql(u8, tag.local(), container)) break tag;
    } else return error.NoContainer;
    var depth: usize = 0;
    var found: std.ArrayList(Element) = .empty;
    defer found.deinit(allocator);
    // Where its children start their lines, to start added ones alike
    var indent: ?[]const u8 = null;
    pos = open.end;
    const close = while (nextTag(xml, pos)) |tag| : (pos = tag.end) {
        if (std.mem.eql(u8, tag.local(), container)) switch (tag.kind) {
            .open => depth += 1,
            .close => if (depth == 0) break tag else {
                depth -= 1;
            },
            else => {},
        };
        if (depth == 0 and indent == null and tag.kind != .close) indent = lineStart(xml, open.end, tag.start);
        if (depth != 0 or !std.mem.eql(u8, tag.name, name)) continue;
        switch (tag.kind) {
            .empty => try found.append(allocator, .{ .open = tag, .close = null }),
            .open => {
                // These hold text: the first end tag so named is theirs
                var p = tag.end;
                const end_tag = while (nextTag(xml, p)) |t| : (p = t.end) {
                    if (t.kind == .close and std.mem.eql(u8, t.name, name)) break t;
                } else return error.NoContainer;
                try found.append(allocator, .{ .open = tag, .close = end_tag });
            },
            else => {},
        }
    } else return error.NoContainer;
    const ind = indent orelse "\n";

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    if (found.items.len == 0) {
        if (values.len == 0) return allocator.dupe(u8, xml);
        // Before the container's end tag, past the last child's line
        const at = std.mem.trimEnd(u8, xml[0..close.start], " \t\r\n").len;
        try out.appendSlice(allocator, xml[0..at]);
        for (values) |v| try appendElement(allocator, &out, ind, name, v);
        try out.appendSlice(allocator, xml[at..]);
        return out.toOwnedSlice(allocator);
    }

    // Which element each value takes: the one holding it already, else one left over
    const taken = try allocator.alloc(bool, found.items.len);
    defer allocator.free(taken);
    @memset(taken, false);
    const source = try allocator.alloc(?usize, values.len);
    defer allocator.free(source);
    const same = try allocator.alloc(bool, values.len);
    defer allocator.free(same);
    var escaped: std.ArrayList(u8) = .empty;
    defer escaped.deinit(allocator);
    for (values, source, same) |v, *src, *eq| {
        escaped.clearRetainingCapacity();
        try appendEscaped(allocator, &escaped, v);
        src.* = for (found.items, taken, 0..) |e, *t, j| {
            if (t.* or e.close == null) continue;
            const text = std.mem.trim(u8, xml[e.open.end..e.close.?.start], " \t\r\n");
            if (!std.mem.eql(u8, text, escaped.items)) continue;
            t.* = true;
            break j;
        } else null;
        eq.* = src.* != null;
    }
    for (source) |*src| {
        if (src.* != null) continue;
        src.* = for (taken, 0..) |*t, j| {
            if (t.*) continue;
            t.* = true;
            break j;
        } else null;
    }

    var copied: usize = 0;
    for (found.items, 0..) |e, i| {
        const before = xml[copied..e.open.start];
        if (i == 0 and values.len > 0) {
            try out.appendSlice(allocator, before);
            for (values, source, same, 0..) |v, src, eq, n| {
                if (n > 0) try out.appendSlice(allocator, ind);
                const old = found.items[
                    src orelse {
                        try appendElement(allocator, &out, "", name, v);
                        continue;
                    }
                ];
                if (eq) {
                    try out.appendSlice(allocator, xml[old.open.start..old.end()]);
                    continue;
                }
                // Its start tag, attributes kept
                var tag_text = xml[old.open.start..old.open.end];
                if (old.close == null) tag_text = std.mem.trimEnd(u8, tag_text[0 .. tag_text.len - 2], " \t\r\n");
                try appendWithout(allocator, &out, tag_text, "file-as");
                if (old.close == null) try out.append(allocator, '>');
                try appendEscaped(allocator, &out, v);
                try out.print(allocator, "</{s}>", .{name});
            }
        } else {
            // Gone, with the space it stood in
            try out.appendSlice(allocator, std.mem.trimEnd(u8, before, " \t\r\n"));
        }
        copied = e.end();
    }
    try out.appendSlice(allocator, xml[copied..]);
    return out.toOwnedSlice(allocator);
}

/// `tag`, a start tag without its ">" if empty, less the attributes whose local name is
/// `attribute`
fn appendWithout(allocator: Allocator, out: *std.ArrayList(u8), tag: []const u8, attribute: []const u8) Allocator.Error!void {
    var i: usize = 1;
    while (i < tag.len and !std.ascii.isWhitespace(tag[i]) and tag[i] != '>' and tag[i] != '/') : (i += 1) {}
    try out.appendSlice(allocator, tag[0..i]);
    while (i < tag.len) {
        const space_start = i;
        while (i < tag.len and std.ascii.isWhitespace(tag[i])) : (i += 1) {}
        const name_start = i;
        while (i < tag.len and tag[i] != '=' and !std.ascii.isWhitespace(tag[i]) and tag[i] != '>' and tag[i] != '/') : (i += 1) {}
        const attr_name = tag[name_start..i];
        // Its value, quoted
        while (i < tag.len and (tag[i] == '=' or std.ascii.isWhitespace(tag[i]))) : (i += 1) {}
        if (attr_name.len > 0 and i < tag.len and (tag[i] == '"' or tag[i] == '\'')) {
            const quote = tag[i];
            i = (std.mem.findScalarPos(u8, tag, i + 1, quote) orelse tag.len - 1) + 1;
        }
        if (attr_name.len == 0) {
            // ">" and what may stand before it
            try out.appendSlice(allocator, tag[space_start..]);
            return;
        }
        const colon = std.mem.findScalarLast(u8, attr_name, ':');
        const local = if (colon) |c| attr_name[c + 1 ..] else attr_name;
        if (!std.mem.eql(u8, local, attribute)) try out.appendSlice(allocator, tag[space_start..i]);
    }
}

/// From the line break before `at` to it, if only spaces stand between; else nothing
fn lineStart(xml: []const u8, from: usize, at: usize) ?[]const u8 {
    var i = at;
    while (i > from and (xml[i - 1] == ' ' or xml[i - 1] == '\t')) i -= 1;
    if (i > from and xml[i - 1] == '\n') {
        i -= 1;
        if (i > from and xml[i - 1] == '\r') i -= 1;
        return xml[i..at];
    }
    return if (i == at) "" else null;
}

fn appendElement(allocator: Allocator, out: *std.ArrayList(u8), indent: []const u8, name: []const u8, value: []const u8) Allocator.Error!void {
    try out.appendSlice(allocator, indent);
    try out.print(allocator, "<{s}>", .{name});
    try appendEscaped(allocator, out, value);
    try out.print(allocator, "</{s}>", .{name});
}

fn appendEscaped(allocator: Allocator, out: *std.ArrayList(u8), text: []const u8) Allocator.Error!void {
    for (text) |ch| switch (ch) {
        '&' => try out.appendSlice(allocator, "&amp;"),
        '<' => try out.appendSlice(allocator, "&lt;"),
        '>' => try out.appendSlice(allocator, "&gt;"),
        else => try out.append(allocator, ch),
    };
}

/// The prefix `xml` binds to `namespace`, as "dc"; null if none
pub fn prefixFor(xml: []const u8, namespace: []const u8) ?[]const u8 {
    var from: usize = 0;
    while (std.mem.findPos(u8, xml, from, namespace)) |at| : (from = at + namespace.len) {
        // xmlns:dc="…"
        if (at < 2 or (xml[at - 1] != '"' and xml[at - 1] != '\'')) continue;
        const before = std.mem.trimEnd(u8, xml[0 .. at - 1], " \t\r\n");
        if (before.len == 0 or before[before.len - 1] != '=') continue;
        const attr_end = std.mem.trimEnd(u8, before[0 .. before.len - 1], " \t\r\n");
        var s = attr_end.len;
        while (s > 0 and !std.ascii.isWhitespace(attr_end[s - 1])) s -= 1;
        const attr = attr_end[s..];
        if (std.mem.startsWith(u8, attr, "xmlns:")) return attr["xmlns:".len..];
    }
    return null;
}

test "elements are replaced in place, their attributes and all else kept" {
    const a = std.testing.allocator;
    const opf =
        \\<package><metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
        \\    <dc:title id="t">Old &amp; Gone</dc:title>
        \\    <dc:creator>A</dc:creator>
        \\    <dc:creator>B</dc:creator>
        \\    <meta property="x">dc:title</meta>
        \\  </metadata><manifest/></package>
    ;
    const title = try setElements(a, opf, "metadata", "dc:title", &.{"Café & <Co>"});
    defer a.free(title);
    try std.testing.expectEqualStrings(
        \\<package><metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
        \\    <dc:title id="t">Café &amp; &lt;Co&gt;</dc:title>
        \\    <dc:creator>A</dc:creator>
        \\    <dc:creator>B</dc:creator>
        \\    <meta property="x">dc:title</meta>
        \\  </metadata><manifest/></package>
    , title);

    const creators = try setElements(a, opf, "metadata", "dc:creator", &.{"Solo"});
    defer a.free(creators);
    try std.testing.expectEqualStrings(
        \\<package><metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
        \\    <dc:title id="t">Old &amp; Gone</dc:title>
        \\    <dc:creator>Solo</dc:creator>
        \\    <meta property="x">dc:title</meta>
        \\  </metadata><manifest/></package>
    , creators);

    const subjects = try setElements(a, opf, "metadata", "dc:subject", &.{ "One", "Two" });
    defer a.free(subjects);
    try std.testing.expectEqualStrings(
        \\<package><metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
        \\    <dc:title id="t">Old &amp; Gone</dc:title>
        \\    <dc:creator>A</dc:creator>
        \\    <dc:creator>B</dc:creator>
        \\    <meta property="x">dc:title</meta>
        \\    <dc:subject>One</dc:subject>
        \\    <dc:subject>Two</dc:subject>
        \\  </metadata><manifest/></package>
    , subjects);

    const none = try setElements(a, opf, "metadata", "dc:creator", &.{});
    defer a.free(none);
    try std.testing.expectEqualStrings(
        \\<package><metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
        \\    <dc:title id="t">Old &amp; Gone</dc:title>
        \\    <meta property="x">dc:title</meta>
        \\  </metadata><manifest/></package>
    , none);

    try std.testing.expectEqualStrings("dc", prefixFor(opf, "http://purl.org/dc/elements/1.1/").?);
    try std.testing.expectError(error.NoContainer, setElements(a, "<a/>", "metadata", "dc:title", &.{"x"}));
}

test "an empty element takes its value, and one on a single line its siblings' place" {
    const a = std.testing.allocator;
    const out = try setElements(a, "<ComicInfo><Series>S</Series><Summary/></ComicInfo>", "ComicInfo", "Summary", &.{"Text"});
    defer a.free(out);
    try std.testing.expectEqualStrings("<ComicInfo><Series>S</Series><Summary>Text</Summary></ComicInfo>", out);
    const added = try setElements(a, "<ComicInfo><Series>S</Series></ComicInfo>", "ComicInfo", "Writer", &.{"W"});
    defer a.free(added);
    try std.testing.expectEqualStrings("<ComicInfo><Series>S</Series><Writer>W</Writer></ComicInfo>", added);
}

test "elements holding a value already are kept, attributes and all" {
    const a = std.testing.allocator;
    const xml =
        \\<metadata>
        \\  <dc:creator opf:role="aut" opf:file-as="Müller, Anna">Anna Müller</dc:creator>
        \\  <dc:creator id="b" opf:file-as="Ng, Ben">Ben Ng</dc:creator>
        \\</metadata>
    ;
    const out = try setElements(a, xml, "metadata", "dc:creator", &.{ "Ben Ng", "Cleo Park" });
    defer a.free(out);
    try std.testing.expectEqualStrings(
        \\<metadata>
        \\  <dc:creator id="b" opf:file-as="Ng, Ben">Ben Ng</dc:creator>
        \\  <dc:creator opf:role="aut">Cleo Park</dc:creator>
        \\</metadata>
    , out);
}
