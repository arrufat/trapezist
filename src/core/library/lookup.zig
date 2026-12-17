//! A paper's details looked up by its identifier: Crossref for a DOI, arXiv for an arXiv
//! identifier. Only the identifier is sent.

const std = @import("std");
const Allocator = std.mem.Allocator;

const mc = @import("mupdf_c");
const mupdf = @import("../mupdf.zig");
const http = @import("../http.zig");
const xml_read = @import("../xml.zig");
const library = @import("../library.zig");
const Details = library.Details;
const Identifier = library.Identifier;

pub const Error = error{
    /// The server doesn't know it
    NotFound,
    /// No answer: offline, or the server is down
    Offline,
    OutOfMemory,
};

/// What the server says of `id`: title, authors, year, journal as the subject and
/// subjects as keywords, as far as it knows them. Blocks on the network
pub fn lookUp(allocator: Allocator, io: std.Io, fetch: http.Fetch, id: Identifier) Error!Details {
    const source = sourceOf(id);
    var url_buf: [1024]u8 = undefined;
    const url = switch (source.kind) {
        .doi => urlFor(&url_buf, "https://api.crossref.org/works/", source.id, ""),
        .arxiv => urlFor(&url_buf, "https://export.arxiv.org/api/query?id_list=", source.id, ""),
    } orelse return error.NotFound;
    const body = fetch(io, allocator, url, null) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.HttpFailed => error.NotFound,
        else => error.Offline,
    };
    defer allocator.free(body);
    return switch (source.kind) {
        .doi => parseCrossref(allocator, body),
        .arxiv => parseArxiv(allocator, io, body),
    };
}

/// arXiv's own DOIs, 10.48550/arXiv.…, are DataCite's, not Crossref's: asked of arXiv
fn sourceOf(id: Identifier) Identifier {
    const prefix = "10.48550/arxiv.";
    if (id.kind == .doi and std.ascii.startsWithIgnoreCase(id.id, prefix)) return .{ .kind = .arxiv, .id = id.id[prefix.len..] };
    return id;
}

/// `base` then `id`, percent-encoded but for its slashes
fn urlFor(buf: []u8, base: []const u8, id: []const u8, suffix: []const u8) ?[]const u8 {
    var w: std.Io.Writer = .fixed(buf);
    w.writeAll(base) catch return null;
    for (id) |ch| {
        const plain = std.ascii.isAlphanumeric(ch) or std.mem.findScalar(u8, "-._~/", ch) != null;
        if (plain) w.writeByte(ch) catch return null else w.print("%{X:0>2}", .{ch}) catch return null;
    }
    w.writeAll(suffix) catch return null;
    return w.buffered();
}

/// Crossref's answer for a work: https://api.crossref.org/swagger-ui/index.html
pub fn parseCrossref(allocator: Allocator, json: []const u8) Error!Details {
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, json, .{}) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.NotFound,
    };
    defer parsed.deinit();
    const message = field(parsed.value, "message") orelse return error.NotFound;

    var out: Details = .{};
    errdefer out.deinit(allocator);
    out.title = try firstString(allocator, field(message, "title"));
    if (out.title == null) return error.NotFound;
    out.subject = try firstString(allocator, field(message, "container-title"));

    // "Given Family", else the name of a group
    var authors: std.ArrayList(u8) = .empty;
    defer authors.deinit(allocator);
    if (field(message, "author")) |list| if (list == .array) for (list.array.items) |author| {
        const start = authors.items.len;
        if (start > 0) try authors.appendSlice(allocator, ", ");
        const name_start = authors.items.len;
        if (string(field(author, "given"))) |given| try appendWords(allocator, &authors, given);
        if (string(field(author, "family"))) |family| {
            if (authors.items.len > name_start) try authors.append(allocator, ' ');
            try appendWords(allocator, &authors, family);
        }
        if (authors.items.len == name_start) if (string(field(author, "name"))) |name| try appendWords(allocator, &authors, name);
        if (authors.items.len == name_start) authors.shrinkRetainingCapacity(start);
    };
    if (authors.items.len > 0) out.author = try authors.toOwnedSliceSentinel(allocator, 0);

    // As published, in print or online, else as registered
    for ([_][]const u8{ "issued", "published", "published-print", "published-online", "created" }) |key| {
        const parts = field(field(message, key) orelse continue, "date-parts") orelse continue;
        if (parts != .array or parts.array.items.len == 0) continue;
        const first = parts.array.items[0];
        if (first != .array or first.array.items.len == 0) continue;
        if (first.array.items[0] == .integer) {
            const y = first.array.items[0].integer;
            if (y > 0 and y < 10000) {
                out.year = @intCast(y);
                break;
            }
        }
    }

    out.keywords = try joinedStrings(allocator, field(message, "subject"));
    return out;
}

/// arXiv's Atom feed for one paper: https://info.arxiv.org/help/api/user-manual.html
pub fn parseArxiv(allocator: Allocator, io: std.Io, xml: []const u8) Error!Details {
    const ctx = mupdf.Ctx.init(io, 1024 * 1024) orelse return error.OutOfMemory;
    defer ctx.deinit();
    const fz = ctx.fz;
    // Namespace prefixes are dropped: arxiv:journal_ref is journal_ref
    const root_xml = mupdf.parseXml(fz, xml, false) catch return error.NotFound;
    defer mc.fz_drop_xml(fz, root_xml);
    const root = mc.fz_xml_root(root_xml);
    const entry = mc.fz_xml_find_dfs(root, "entry", null, null) orelse return error.NotFound;
    // An unknown identifier gives an entry saying so
    if (try xml_read.joined(allocator, entry, "id", "")) |id| {
        defer allocator.free(id);
        if (std.mem.find(u8, id, "/api/errors") != null) return error.NotFound;
    }

    var out: Details = .{};
    errdefer out.deinit(allocator);
    out.title = try collapsed(allocator, try xml_read.joined(allocator, entry, "title", ""));
    if (out.title == null) return error.NotFound;
    out.author = try collapsed(allocator, try xml_read.joined(allocator, entry, "name", ", "));
    out.subject = try collapsed(allocator, try xml_read.joined(allocator, entry, "journal_ref", ""));
    if (try xml_read.joined(allocator, entry, "published", "")) |date| {
        defer allocator.free(date);
        out.year = library.parseYear(date);
    }

    // Its categories, as "cs.LG, stat.ML"
    var categories: std.ArrayList(u8) = .empty;
    defer categories.deinit(allocator);
    var category = mc.fz_xml_find_dfs(entry, "category", null, null);
    while (category) |cat| : (category = mc.fz_xml_find_next_dfs_top(cat, "category", null, null, entry)) {
        const term = std.mem.span(mc.fz_xml_att(cat, "term") orelse continue);
        if (term.len == 0) continue;
        if (categories.items.len > 0) try categories.appendSlice(allocator, ", ");
        try categories.appendSlice(allocator, term);
    }
    if (categories.items.len > 0) out.keywords = try categories.toOwnedSliceSentinel(allocator, 0);
    return out;
}

fn field(value: std.json.Value, key: []const u8) ?std.json.Value {
    if (value != .object) return null;
    return value.object.get(key);
}

fn string(value: ?std.json.Value) ?[]const u8 {
    const v = value orelse return null;
    return if (v == .string) v.string else null;
}

/// The first of a list of strings, as Crossref gives titles
fn firstString(allocator: Allocator, value: ?std.json.Value) Allocator.Error!?[:0]u8 {
    const v = value orelse return null;
    const text = switch (v) {
        .string => |s| s,
        .array => |a| if (a.items.len > 0) string(a.items[0]) orelse return null else return null,
        else => return null,
    };
    return wordsOf(allocator, text);
}

fn joinedStrings(allocator: Allocator, value: ?std.json.Value) Allocator.Error!?[:0]u8 {
    const v = value orelse return null;
    if (v != .array) return null;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    for (v.array.items) |item| {
        const text = string(item) orelse continue;
        if (out.items.len > 0) try out.appendSlice(allocator, ", ");
        try appendWords(allocator, &out, text);
    }
    if (out.items.len == 0) return null;
    return try out.toOwnedSliceSentinel(allocator, 0);
}

/// `text`'s words, one space between them, as titles come broken over lines
fn appendWords(allocator: Allocator, out: *std.ArrayList(u8), text: []const u8) Allocator.Error!void {
    var words = std.mem.tokenizeAny(u8, text, " \t\r\n");
    var first = true;
    while (words.next()) |word| {
        if (!first) try out.append(allocator, ' ');
        try out.appendSlice(allocator, word);
        first = false;
    }
}

/// `text`, owned, with its words one space apart; freed
fn collapsed(allocator: Allocator, text: ?[:0]u8) Allocator.Error!?[:0]u8 {
    const t = text orelse return null;
    defer allocator.free(t);
    return wordsOf(allocator, t);
}

/// `text`'s words one space apart, owned; null if it has none
fn wordsOf(allocator: Allocator, text: []const u8) Allocator.Error!?[:0]u8 {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    try appendWords(allocator, &out, text);
    if (out.items.len == 0) return null;
    return try out.toOwnedSliceSentinel(allocator, 0);
}

test "Crossref's answer gives the title, authors, year, journal and subjects" {
    const a = std.testing.allocator;
    const json =
        \\{"status":"ok","message":{"title":["Deep  Residual\nLearning"],
        \\"author":[{"given":"Kaiming","family":"He"},{"given":"Xiangyu","family":"Zhang"},{"name":"CVPR Group"}],
        \\"container-title":["Proceedings of CVPR"],"issued":{"date-parts":[[2016,6]]},
        \\"subject":["Computer Vision","Learning"]}}
    ;
    const d = try parseCrossref(a, json);
    defer d.deinit(a);
    try std.testing.expectEqualStrings("Deep Residual Learning", d.title.?);
    try std.testing.expectEqualStrings("Kaiming He, Xiangyu Zhang, CVPR Group", d.author.?);
    try std.testing.expectEqualStrings("Proceedings of CVPR", d.subject.?);
    try std.testing.expectEqualStrings("Computer Vision, Learning", d.keywords.?);
    try std.testing.expectEqual(@as(?u16, 2016), d.year);

    try std.testing.expectError(error.NotFound, parseCrossref(a, "Resource not found."));
    try std.testing.expectError(error.NotFound, parseCrossref(a, "{\"message\":{\"title\":[]}}"));
}

test "arXiv's feed gives the title, authors, year and categories" {
    const a = std.testing.allocator;
    const xml =
        \\<?xml version="1.0" encoding="UTF-8"?>
        \\<feed xmlns="http://www.w3.org/2005/Atom" xmlns:arxiv="http://arxiv.org/schemas/atom">
        \\  <title>arXiv Query: id_list=1706.03762</title>
        \\  <entry>
        \\    <id>http://arxiv.org/abs/1706.03762v7</id>
        \\    <published>2017-06-12T17:57:34Z</published>
        \\    <title>Attention Is All
        \\  You Need</title>
        \\    <author><name>Ashish Vaswani</name></author>
        \\    <author><name>Noam Shazeer</name></author>
        \\    <arxiv:journal_ref>NeurIPS 2017</arxiv:journal_ref>
        \\    <category term="cs.CL" scheme="http://arxiv.org/schemas/atom"/>
        \\    <category term="cs.LG" scheme="http://arxiv.org/schemas/atom"/>
        \\  </entry>
        \\</feed>
    ;
    const d = try parseArxiv(a, std.testing.io, xml);
    defer d.deinit(a);
    try std.testing.expectEqualStrings("Attention Is All You Need", d.title.?);
    try std.testing.expectEqualStrings("Ashish Vaswani, Noam Shazeer", d.author.?);
    try std.testing.expectEqualStrings("NeurIPS 2017", d.subject.?);
    try std.testing.expectEqualStrings("cs.CL, cs.LG", d.keywords.?);
    try std.testing.expectEqual(@as(?u16, 2017), d.year);

    const unknown =
        \\<feed xmlns="http://www.w3.org/2005/Atom"><entry>
        \\<id>http://arxiv.org/api/errors#incorrect_id_format_for_1234</id><title>Error</title>
        \\</entry></feed>
    ;
    try std.testing.expectError(error.NotFound, parseArxiv(a, std.testing.io, unknown));
}

test "a lookup asks Crossref for a DOI and arXiv for its own DOIs" {
    const a = std.testing.allocator;
    const Fake = struct {
        var asked: [256]u8 = undefined;
        var asked_len: usize = 0;
        fn fetch(_: std.Io, allocator: Allocator, url: []const u8, _: ?http.Post) anyerror![]u8 {
            @memcpy(asked[0..url.len], url);
            asked_len = url.len;
            if (std.mem.startsWith(u8, url, "https://api.crossref.org/")) return allocator.dupe(u8, "{\"message\":{\"title\":[\"A Paper\"]}}");
            if (std.mem.startsWith(u8, url, "https://export.arxiv.org/")) return allocator.dupe(u8, "<feed><entry><id>x</id><title>Preprint</title></entry></feed>");
            return error.HttpFailed;
        }
    };
    const io = std.testing.io;
    const d = try lookUp(a, io, Fake.fetch, .{ .kind = .doi, .id = "10.1000/a<b>" });
    defer d.deinit(a);
    try std.testing.expectEqualStrings("A Paper", d.title.?);
    try std.testing.expectEqualStrings("https://api.crossref.org/works/10.1000/a%3Cb%3E", Fake.asked[0..Fake.asked_len]);

    const p = try lookUp(a, io, Fake.fetch, .{ .kind = .doi, .id = "10.48550/arXiv.2101.00001" });
    defer p.deinit(a);
    try std.testing.expectEqualStrings("Preprint", p.title.?);
    try std.testing.expectEqualStrings("https://export.arxiv.org/api/query?id_list=2101.00001", Fake.asked[0..Fake.asked_len]);
}
