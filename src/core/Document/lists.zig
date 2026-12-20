//! List items in edited text, each a paragraph (text between "\n") starting with a marker:
//! toggled on and off, continued by Enter, ended by Enter on an empty item or Backspace
//! after the marker, and renumbered within each run of numbered items. Edits count in
//! characters, as text buffers do.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// The kinds of list items
pub const Kind = enum { none, bullet, numbered };

/// The marker starting list item `text`, and the spaces after it: a bullet or dash, or a
/// number, letter or roman numeral with "." or ")"; null if it starts none
pub fn marker(text: []const u21) ?struct { len: usize, kind: Kind } {
    if (text.len < 2) return null;
    const bullet = std.mem.findScalar(u21, &.{ 0x2022, 0x25E6, 0x2013, '-', '*', 0x25AA, 0x2023, 0x25CF }, text[0]) != null;
    var i: usize = if (bullet) 1 else 0;
    if (!bullet) {
        while (i < text.len and i < 6 and text[i] < 128 and std.ascii.isAlphanumeric(@intCast(text[i]))) i += 1;
        if (i == 0 or i >= text.len or (text[i] != '.' and text[i] != ')')) return null;
        const label = text[0..i];
        const number = for (label) |c| (if (!std.ascii.isDigit(@intCast(c))) break false) else true;
        const roman = for (label) |c| (if (std.mem.findScalar(u8, "ivxlcIVXLC", @intCast(c)) == null) break false) else true;
        if (!number and !roman and label.len != 1) return null;
        i += 1;
    }
    if (i >= text.len or (text[i] != ' ' and text[i] != '\t')) return null;
    while (i < text.len and (text[i] == ' ' or text[i] == '\t')) i += 1;
    return .{ .len = i, .kind = if (bullet) .bullet else .numbered };
}

/// Replace `remove` characters at `at` with `insert()`
pub const Replacement = struct {
    at: usize,
    remove: usize,
    buf: [24]u8 = undefined,
    len: u8 = 0,

    pub fn insert(self: *const Replacement) []const u8 {
        return self.buf[0..self.len];
    }

    fn init(at: usize, remove: usize, text: []const u8) Replacement {
        var e: Replacement = .{ .at = at, .remove = remove };
        const n = @min(text.len, e.buf.len);
        @memcpy(e.buf[0..n], text[0..n]);
        e.len = @intCast(n);
        return e;
    }
};

pub const BULLET = "• ";

const Paragraph = struct {
    start: usize,
    end: usize,
    /// Its marker's length with the spaces after it; 0 for none
    marker: usize,
    kind: Kind,

    fn of(text: []const u21, start: usize, end: usize) Paragraph {
        const m = marker(text[start..end]);
        return .{ .start = start, .end = end, .marker = if (m) |x| x.len else 0, .kind = if (m) |x| x.kind else .none };
    }

    /// Nothing but spaces after its marker
    fn isEmpty(self: Paragraph, text: []const u21) bool {
        for (text[self.start + self.marker .. self.end]) |ch| if (ch != ' ' and ch != '\t' and ch != '\r') return false;
        return true;
    }

    /// A number's digits, and what follows them: "." or ")" and the spaces
    fn number(self: Paragraph, text: []const u21) ?struct { n: usize, after: []const u21 } {
        if (self.kind != .numbered) return null;
        const head = text[self.start..][0..self.marker];
        var n: usize = 0;
        var i: usize = 0;
        while (i < head.len and head[i] >= '0' and head[i] <= '9') : (i += 1) n = n *| 10 +| (head[i] - '0');
        if (i == 0) return null;
        return .{ .n = n, .after = head[i..] };
    }
};

fn paragraphAt(text: []const u21, at: usize) Paragraph {
    const pos = @min(at, text.len);
    const start = if (std.mem.findScalarLast(u21, text[0..pos], '\n')) |i| i + 1 else 0;
    const end = if (std.mem.findScalarPos(u21, text, pos, '\n')) |i| i else text.len;
    return .of(text, start, end);
}

const Paragraphs = struct {
    text: []const u21,
    pos: ?usize = 0,

    fn next(self: *Paragraphs) ?Paragraph {
        const start = self.pos orelse return null;
        const end = std.mem.findScalarPos(u21, self.text, start, '\n') orelse self.text.len;
        self.pos = if (end < self.text.len) end + 1 else null;
        return .of(self.text, start, end);
    }
};

/// Turn `kind` items on for the paragraphs that `from`..`to` touches, replacing other
/// markers, or off if all are such items already. New numbers are 1: `renumber` after.
pub fn toggle(gpa: Allocator, text: []const u21, from: usize, to: usize, kind: Kind) Allocator.Error![]Replacement {
    var edits: std.ArrayList(Replacement) = .empty;
    errdefer edits.deinit(gpa);
    const first = paragraphAt(text, @min(from, to)).start;
    const last = paragraphAt(text, @max(from, to)).end;
    // Blank lines between the items stay so
    const several = paragraphAt(text, @min(from, to)).end < last;
    var all_on = true;
    var it: Paragraphs = .{ .text = text, .pos = first };
    while (it.next()) |p| {
        if (p.start > last) break;
        if (several and p.end == p.start) continue;
        if (p.kind != kind) all_on = false;
    }
    it = .{ .text = text, .pos = first };
    while (it.next()) |p| {
        if (p.start > last) break;
        if (several and p.end == p.start) continue;
        if (all_on) {
            try edits.append(gpa, .init(p.start, p.marker, ""));
        } else if (p.kind != kind) {
            try edits.append(gpa, .init(p.start, p.marker, if (kind == .bullet) BULLET else "1. "));
        }
    }
    return edits.toOwnedSlice(gpa);
}

/// Number each run of consecutive numbered items that `from`..`to`, or the paragraph
/// after, takes part in: from the run's first number if it starts before them, else
/// from 1. Only numbers are renumbered, not letters.
pub fn renumber(gpa: Allocator, text: []const u21, from: usize, to: usize) Allocator.Error![]Replacement {
    var edits: std.ArrayList(Replacement) = .empty;
    errdefer edits.deinit(gpa);
    const first = paragraphAt(text, @min(from, to)).start;
    const touched_end = paragraphAt(text, @max(from, to)).end;
    // The paragraph after counts too: removing an item renumbers those after it
    const last = if (touched_end < text.len) paragraphAt(text, touched_end + 1).start else touched_end;

    var it: Paragraphs = .{ .text = text };
    // The run being numbered: its next number, and its delimiter
    var next: ?usize = null;
    var delimiter: u8 = '.';
    var in_run = false;
    while (it.next()) |p| {
        if (p.kind != .numbered) {
            in_run = false;
            next = null;
            continue;
        }
        if (!in_run) {
            in_run = true;
            // A run is renumbered only if it reaches the touched paragraphs
            var scan = it;
            var end = p.start;
            while (scan.next()) |q| {
                if (q.kind != .numbered) break;
                end = q.start;
            }
            const reaches = p.start <= last and end >= first;
            if (!reaches) continue;
            const num = p.number(text);
            next = if (p.start < first and num != null) num.?.n else 1;
            delimiter = if (num) |x| (if (x.after.len > 0 and x.after[0] == ')') ')' else '.') else '.';
        }
        const n = next orelse continue;
        next = n + 1;
        const num = p.number(text) orelse continue;
        var buf: [24]u8 = undefined;
        const spaces = num.after[1..];
        const head = std.fmt.bufPrint(&buf, "{d}{c}", .{ n, delimiter }) catch continue;
        var len = head.len;
        for (spaces) |s| {
            if (len >= buf.len) break;
            buf[len] = @intCast(s);
            len += 1;
        }
        const want = buf[0..len];
        // Unchanged if the same
        const same = want.len == p.marker and for (want, text[p.start..][0..p.marker]) |a, b| {
            if (a != b) break false;
        } else true;
        if (!same) try edits.append(gpa, .init(p.start, p.marker, want));
    }
    return edits.toOwnedSlice(gpa);
}

/// Enter at `caret` with nothing selected: in an item, starts the next one, or ends the
/// list on an empty one, removing its marker; null if not in an item
pub fn enter(text: []const u21, caret: usize) ?Replacement {
    const p = paragraphAt(text, caret);
    if (p.marker == 0 or caret < p.start + p.marker) return null;
    if (p.isEmpty(text)) return .init(p.start, p.end - p.start, "");
    var buf: [24]u8 = undefined;
    buf[0] = '\n';
    var len: usize = 1;
    const own = text[p.start..][0..p.marker];
    if (p.number(text)) |num| {
        len += (std.fmt.bufPrint(buf[1..], "{d}", .{num.n + 1}) catch return null).len;
        len += encode(buf[len..], num.after);
    } else if (p.kind == .numbered and own[0] < 128 and std.ascii.isAlphabetic(@intCast(own[0])) and
        own.len > 1 and (own[1] == '.' or own[1] == ')') and own[0] != 'z' and own[0] != 'Z')
    {
        // "a)" goes on to "b)"
        buf[len] = @as(u8, @intCast(own[0])) + 1;
        len += 1;
        len += encode(buf[len..], own[1..]);
    } else {
        len += encode(buf[len..], own);
    }
    return .init(caret, 0, buf[0..len]);
}

/// Backspace at `caret` with nothing selected: removes the marker it follows; null if
/// it follows none
pub fn backspace(text: []const u21, caret: usize) ?Replacement {
    const p = paragraphAt(text, caret);
    if (p.marker == 0 or caret != p.start + p.marker) return null;
    return .init(p.start, p.marker, "");
}

/// The kind of item the paragraph at `at` is
pub fn kindAt(text: []const u21, at: usize) Kind {
    return paragraphAt(text, at).kind;
}

/// The markers' character ranges, one for each item, in order
pub fn markers(gpa: Allocator, text: []const u21) Allocator.Error![][2]usize {
    var list: std.ArrayList([2]usize) = .empty;
    var it: Paragraphs = .{ .text = text };
    while (it.next()) |p| if (p.marker > 0) try list.append(gpa, .{ p.start, p.start + p.marker });
    return list.toOwnedSlice(gpa);
}

fn encode(out: []u8, chars: []const u21) usize {
    var len: usize = 0;
    for (chars) |ch| {
        const n = std.unicode.utf8CodepointSequenceLength(ch) catch return len;
        if (len + n > out.len) return len;
        _ = std.unicode.utf8Encode(ch, out[len..][0..n]) catch return len;
        len += n;
    }
    return len;
}

// ---------------- Unit Tests ----------------

const testing = std.testing;

/// `text` with `edits` applied, as UTF-8
fn applied(text: []const u21, edits: []const Replacement) ![]u21 {
    var out: std.ArrayList(u21) = .empty;
    errdefer out.deinit(testing.allocator);
    var pos: usize = 0;
    for (edits) |e| {
        try out.appendSlice(testing.allocator, text[pos..e.at]);
        var view = try std.unicode.Utf8View.init(e.insert());
        var it = view.iterator();
        while (it.nextCodepoint()) |ch| try out.append(testing.allocator, ch);
        pos = e.at + e.remove;
    }
    try out.appendSlice(testing.allocator, text[pos..]);
    return out.toOwnedSlice(testing.allocator);
}

fn codepoints(s: []const u8) ![]u21 {
    var out: std.ArrayList(u21) = .empty;
    errdefer out.deinit(testing.allocator);
    var view = try std.unicode.Utf8View.init(s);
    var it = view.iterator();
    while (it.nextCodepoint()) |ch| try out.append(testing.allocator, ch);
    return out.toOwnedSlice(testing.allocator);
}

fn expectText(expected: []const u8, got: []const u21) !void {
    const want = try codepoints(expected);
    defer testing.allocator.free(want);
    try testing.expectEqualSlices(u21, want, got);
}

/// Toggle, then renumber, as the editor does
fn toggled(s: []const u8, from: usize, to: usize, kind: Kind) ![]u21 {
    const text = try codepoints(s);
    defer testing.allocator.free(text);
    const edits = try toggle(testing.allocator, text, from, to, kind);
    defer testing.allocator.free(edits);
    const once = try applied(text, edits);
    defer testing.allocator.free(once);
    const more = try renumber(testing.allocator, once, from, from);
    defer testing.allocator.free(more);
    return applied(once, more);
}

test marker {
    try testing.expectEqual(Kind.bullet, marker(&.{ 0x2022, ' ', 'a' }).?.kind);
    try testing.expectEqual(@as(usize, 3), marker(&.{ '1', '.', ' ', 'a' }).?.len);
    try testing.expectEqual(Kind.numbered, marker(&.{ 'i', 'v', ')', ' ', 'a' }).?.kind);
    try testing.expect(marker(&.{ 'w', 'o', 'r', 'd', '.', ' ' }) == null);
    try testing.expect(marker(&.{ '1', '.', '5' }) == null);
}

test "lists: numbering three paragraphs numbers them 1, 2, 3" {
    const got = try toggled("one\ntwo\nthree", 0, 9, .numbered);
    defer testing.allocator.free(got);
    try expectText("1. one\n2. two\n3. three", got);
}

test "lists: toggling bullets on and off" {
    const on = try toggled("one\ntwo", 1, 5, .bullet);
    defer testing.allocator.free(on);
    try expectText("• one\n• two", on);
    var buf: [64]u8 = undefined;
    var len: usize = 0;
    for (on) |ch| len += try std.unicode.utf8Encode(ch, buf[len..]);
    const off = try toggled(buf[0..len], 0, 6, .bullet);
    defer testing.allocator.free(off);
    try expectText("one\ntwo", off);
}

test "lists: numbering replaces bullets, and an item off renumbers the rest" {
    const got = try toggled("• a\n• b", 0, 0, .numbered);
    defer testing.allocator.free(got);
    try expectText("1. a\n• b", got);
    const off = try toggled("1. a\n2. b\n3. c", 0, 0, .numbered);
    defer testing.allocator.free(off);
    try expectText("a\n1. b\n2. c", off);
}

test "lists: a run started before keeps its first number" {
    const got = try toggled("5. a\nb", 5, 5, .numbered);
    defer testing.allocator.free(got);
    try expectText("5. a\n6. b", got);
}

test "lists: Enter continues an item, and ends the list on an empty one" {
    const text = try codepoints("1. a\n2. b");
    defer testing.allocator.free(text);
    const e = enter(text, 4).?;
    const once = try applied(text, &.{e});
    defer testing.allocator.free(once);
    try expectText("1. a\n2. \n2. b", once);
    const more = try renumber(testing.allocator, once, 8, 8);
    defer testing.allocator.free(more);
    const numbered = try applied(once, more);
    defer testing.allocator.free(numbered);
    try expectText("1. a\n2. \n3. b", numbered);

    const ended = try applied(numbered, &.{enter(numbered, 8).?});
    defer testing.allocator.free(ended);
    try expectText("1. a\n\n3. b", ended);
    try testing.expectEqual(null, enter(text, 1));

    const bullets = try codepoints("• a");
    defer testing.allocator.free(bullets);
    const next = try applied(bullets, &.{enter(bullets, 3).?});
    defer testing.allocator.free(next);
    try expectText("• a\n• ", next);
}

test "lists: Backspace after a marker removes it" {
    const text = try codepoints("1. a\n2. b");
    defer testing.allocator.free(text);
    try testing.expectEqual(null, backspace(text, 4));
    const got = try applied(text, &.{backspace(text, 3).?});
    defer testing.allocator.free(got);
    try expectText("a\n2. b", got);
    const more = try renumber(testing.allocator, got, 0, 0);
    defer testing.allocator.free(more);
    const numbered = try applied(got, more);
    defer testing.allocator.free(numbered);
    try expectText("a\n1. b", numbered);
}
