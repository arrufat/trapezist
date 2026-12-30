//! Resumable text search, one page per `stepPage`, from an anchor page forward with
//! wraparound. `matches` stays sorted by page.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Document = @import("Document.zig");
const SearchMatch = Document.SearchMatch;
pub const Options = Document.SearchOptions;
const Search = @This();

allocator: Allocator,
/// NUL-terminated copy of the active query (empty when idle)
query: std.ArrayList(u8) = .empty,
/// What MuPDF searches for: the query, or a regexp built from it and `options`
needle: ?[:0]u8 = null,
/// All matches found so far, sorted by page; their contexts are owned here
matches: std.ArrayList(SearchMatch) = .empty,
/// Index of the selected match in `matches`
current: ?usize = null,
/// Pages to scan, in scan order; pages before `next_pending` are done
pending: std.ArrayList(usize) = .empty,
next_pending: usize = 0,
page_scratch: std.ArrayList(SearchMatch) = .empty,
options: Options = .{},

pub fn init(allocator: Allocator) Search {
    return .{ .allocator = allocator };
}

pub fn deinit(self: *Search) void {
    self.freeContexts(self.matches.items);
    self.query.deinit(self.allocator);
    if (self.needle) |n| self.allocator.free(n);
    self.matches.deinit(self.allocator);
    self.pending.deinit(self.allocator);
    self.page_scratch.deinit(self.allocator);
}

fn freeContexts(self: *Search, matches: []const SearchMatch) void {
    for (matches) |m| m.deinit(self.allocator);
}

pub fn clear(self: *Search) void {
    self.query.clearRetainingCapacity();
    if (self.needle) |n| self.allocator.free(n);
    self.needle = null;
    self.freeContexts(self.matches.items);
    self.matches.clearRetainingCapacity();
    self.pending.clearRetainingCapacity();
    self.next_pending = 0;
    self.current = null;
}

pub fn isRunning(self: *const Search) bool {
    return self.next_pending < self.pending.items.len;
}

pub fn queryText(self: *const Search) [:0]const u8 {
    if (self.query.items.len == 0) return "";
    return self.query.items[0 .. self.query.items.len - 1 :0];
}

pub fn needleText(self: *const Search) [:0]const u8 {
    return self.needle orelse "";
}

/// Begin searching for `query` (non-empty) starting at `anchor_page`.
pub fn start(self: *Search, page_count: usize, query: []const u8, anchor_page: usize, options: Options) !void {
    errdefer self.clear();

    const prev = self.queryText();
    // A longer query only matches where the shorter one did, with the same options;
    // not so for a regexp ("ab" matches "ab", "ab?" more)
    const extends = if (options.case_sensitive)
        std.mem.startsWith(u8, query, prev)
    else
        std.ascii.startsWithIgnoreCase(query, prev);
    const refine = prev.len > 0 and !self.isRunning() and std.meta.eql(options, self.options) and
        !options.usesRegex() and extends;
    self.options = options;

    self.pending.clearRetainingCapacity();
    self.next_pending = 0;
    const anchor = if (anchor_page < page_count) anchor_page else 0;
    if (refine) {
        // Only pages that matched the shorter query can match now (once each; matches are
        // sorted)
        for (self.matches.items) |m| {
            const items = self.pending.items;
            if (items.len == 0 or items[items.len - 1] != m.page_index) {
                try self.pending.append(self.allocator, m.page_index);
            }
        }
        const split = std.sort.partitionPoint(usize, self.pending.items, anchor, struct {
            fn before(a: usize, page: usize) bool {
                return page < a;
            }
        }.before);
        std.mem.rotate(usize, self.pending.items, split);
    } else {
        try self.pending.ensureTotalCapacity(self.allocator, page_count);
        for (anchor..page_count) |p| self.pending.appendAssumeCapacity(p);
        for (0..anchor) |p| self.pending.appendAssumeCapacity(p);
    }

    const needle = try options.needle(self.allocator, query);
    if (self.needle) |n| self.allocator.free(n);
    self.needle = needle;
    self.freeContexts(self.matches.items);
    self.matches.clearRetainingCapacity();
    self.current = null;
    self.query.clearRetainingCapacity();
    try self.query.ensureTotalCapacity(self.allocator, query.len + 1);
    self.query.appendSliceAssumeCapacity(query);
    self.query.appendAssumeCapacity(0);
}

/// Reverse the pending scan order so searches scan backward from `anchor_page`.
pub fn reverseScanOrder(self: *Search, anchor_page: usize) void {
    if (self.pending.items.len <= 1) return;
    if (self.pending.items[0] == anchor_page) {
        std.mem.reverse(usize, self.pending.items[1..]);
    } else {
        std.mem.reverse(usize, self.pending.items);
    }
}

/// Search the next pending page. Returns the index in `matches` of the first match
/// found on it, or null if it has none (or the page could not be searched).
pub fn stepPage(self: *Search, doc: *Document) ?usize {
    if (!self.isRunning()) return null;
    const page = self.pending.items[self.next_pending];
    self.next_pending += 1;

    self.page_scratch.clearRetainingCapacity();
    doc.searchPage(self.allocator, page, self.needleText(), self.options, &self.page_scratch) catch {
        self.freeContexts(self.page_scratch.items);
        return null;
    };
    const found = self.page_scratch.items;
    if (found.len == 0) return null;

    const pos = self.firstOnOrAfter(page);
    self.matches.insertSlice(self.allocator, pos, found) catch {
        self.freeContexts(found);
        return null;
    };
    if (self.current) |*cur| {
        if (pos <= cur.*) cur.* += found.len;
    }
    return pos;
}

/// Take on `other`, a search of the same document, as far as it got
pub fn copyFrom(self: *Search, other: *const Search) !void {
    self.clear();
    errdefer self.clear();
    self.options = other.options;
    try self.query.appendSlice(self.allocator, other.query.items);
    if (other.needle) |n| self.needle = try self.allocator.dupeSentinel(u8, n, 0);
    try self.pending.appendSlice(self.allocator, other.pending.items);
    self.next_pending = other.next_pending;
    try self.matches.ensureTotalCapacity(self.allocator, other.matches.items.len);
    for (other.matches.items) |m| self.matches.appendAssumeCapacity(try m.clone(self.allocator));
    self.current = other.current;
}

/// The index in `matches` of the first match on page `page_index` or after it
pub fn firstOnOrAfter(self: *const Search, page_index: usize) usize {
    return std.sort.partitionPoint(SearchMatch, self.matches.items, page_index, struct {
        fn before(page: usize, m: SearchMatch) bool {
            return m.page_index < page;
        }
    }.before);
}

/// Write a minimal PDF with one Helvetica text line per page (test fixture).
fn writeTextPdf(io: std.Io, path: []const u8, page_texts: []const []const u8) !void {
    // Objects: 1 catalog, 2 pages, 3 font, then (page, content) pairs
    var objs: [16][]const u8 = undefined;
    var bufs: [16][256]u8 = undefined;
    var kids: std.Io.Writer = .fixed(&bufs[0]);
    for (0..page_texts.len) |i| try kids.print(" {d} 0 R", .{4 + 2 * i});
    objs[0] = "<< /Type /Catalog /Pages 2 0 R >>";
    objs[1] = try std.fmt.bufPrint(&bufs[1], "<< /Type /Pages /Kids [{s} ] /Count {d} >>", .{ kids.buffered(), page_texts.len });
    objs[2] = "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>";
    for (page_texts, 0..) |text, i| {
        const page_obj = 4 + 2 * i;
        objs[page_obj - 1] = try std.fmt.bufPrint(&bufs[page_obj - 1], "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Resources << /Font << /F1 3 0 R >> >> /Contents {d} 0 R >>", .{page_obj + 1});
        var stream_buf: [128]u8 = undefined;
        const stream = try std.fmt.bufPrint(&stream_buf, "BT /F1 14 Tf 72 700 Td ({s}) Tj ET", .{text});
        objs[page_obj] = try std.fmt.bufPrint(&bufs[page_obj], "<< /Length {d} >> stream\n{s}\nendstream", .{ stream.len, stream });
    }
    try @import("Document/tests.zig").writePdf(io, path, objs[0 .. 3 + 2 * page_texts.len]);
}

test "search scans from the anchor, keeps matches sorted, and refines" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);

    const path = @import("Document/tests.zig").tmpPath("trapezist_search_test.pdf");
    try writeTextPdf(io, path, &.{ "alpha beta", "alpha", "gamma alpha beta" });
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};

    const doc = try Document.open(alloc, io, path, null, &err_buf);
    defer doc.deinit();
    try std.testing.expectEqual(@as(usize, 3), doc.pageCount());

    var search = Search.init(alloc);
    defer search.deinit();
    try search.start(doc.pageCount(), "alpha", 1, .{});
    try std.testing.expectEqual(@as(?usize, 0), search.stepPage(doc));
    search.current = 0;
    try std.testing.expectEqual(@as(?usize, 1), search.stepPage(doc));
    try std.testing.expectEqual(@as(?usize, 0), search.stepPage(doc));
    try std.testing.expectEqual(@as(?usize, 1), search.current);
    try std.testing.expect(!search.isRunning());
    try std.testing.expectEqual(@as(usize, 3), search.matches.items.len);
    for (search.matches.items, 0..) |m, i| try std.testing.expectEqual(i, m.page_index);
    const third = search.matches.items[2];
    try std.testing.expectEqualStrings("gamma alpha beta", third.context.?);
    try std.testing.expectEqualStrings("alpha", third.context.?[third.match_start..][0..third.match_len]);

    try search.start(doc.pageCount(), "ALPHA B", 0, .{});
    try std.testing.expectEqualSlices(usize, &.{ 0, 1, 2 }, search.pending.items);
    while (search.isRunning()) _ = search.stepPage(doc);
    try std.testing.expectEqual(@as(usize, 2), search.matches.items.len);

    try search.start(doc.pageCount(), "alpha be", 2, .{});
    try std.testing.expectEqualSlices(usize, &.{ 2, 0 }, search.pending.items);

    search.next_pending = search.pending.items.len;
    try search.start(doc.pageCount(), "gamma", 0, .{});
    try std.testing.expectEqual(@as(usize, 3), search.pending.items.len);

    search.next_pending = search.pending.items.len;
    try search.start(doc.pageCount(), "Alpha", 0, .{ .case_sensitive = true });
    while (search.isRunning()) _ = search.stepPage(doc);
    try std.testing.expectEqual(@as(usize, 0), search.matches.items.len);
    try search.start(doc.pageCount(), "alpha", 0, .{ .case_sensitive = true });
    try std.testing.expectEqual(@as(usize, 3), search.pending.items.len);
    while (search.isRunning()) _ = search.stepPage(doc);
    try std.testing.expectEqual(@as(usize, 3), search.matches.items.len);

    var copy = Search.init(alloc);
    defer copy.deinit();
    try copy.copyFrom(&search);
    search.clear();
    try std.testing.expectEqualStrings("alpha", copy.queryText());
    try std.testing.expectEqual(@as(usize, 3), copy.matches.items.len);
    try std.testing.expectEqualStrings("gamma alpha beta", copy.matches.items[2].context.?);
    try copy.start(doc.pageCount(), "alpha b", 0, .{ .case_sensitive = true });
    try std.testing.expectEqualSlices(usize, &.{ 0, 1, 2 }, copy.pending.items);
}

test "whole words, regexps and accents" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);

    const path = @import("Document/tests.zig").tmpPath("trapezist_search_regex_test.pdf");
    // WinAnsi 0xE9 is "é"
    try writeTextPdf(io, path, &.{ "alpha beta", "alphabet", "gamma a.pha", "caf\xe9 cafe" });
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};

    const doc = try Document.open(alloc, io, path, null, &err_buf);
    defer doc.deinit();
    var search = Search.init(alloc);
    defer search.deinit();

    const Case = struct { query: []const u8, options: Options, pages: []const usize };
    const cases = [_]Case{
        .{ .query = "alpha", .options = .{ .whole_words = true }, .pages = &.{0} },
        .{ .query = "alp", .options = .{ .whole_words = true }, .pages = &.{} },
        .{ .query = "a.pha", .options = .{ .whole_words = true }, .pages = &.{2} },
        .{ .query = "a.pha", .options = .{ .regex = true }, .pages = &.{ 0, 1, 2 } },
        .{ .query = "al?pha\\b", .options = .{ .regex = true }, .pages = &.{0} },
        .{ .query = "a.pha|gam+a", .options = .{ .regex = true, .whole_words = true }, .pages = &.{ 0, 2, 2 } },
        .{ .query = "ALPHABET", .options = .{ .ignore_accents = true }, .pages = &.{1} },
        .{ .query = "caf\xc3\xa9", .options = .{}, .pages = &.{3} },
        .{ .query = "cafe", .options = .{ .ignore_accents = true }, .pages = &.{ 3, 3 } },
        .{ .query = "caf[e]\\b", .options = .{ .regex = true }, .pages = &.{3} },
        .{ .query = "caf[e]\\b", .options = .{ .regex = true, .ignore_accents = true }, .pages = &.{ 3, 3 } },
        .{ .query = "caf[\xc3\xa9]", .options = .{ .regex = true, .ignore_accents = true }, .pages = &.{ 3, 3 } },
        .{ .query = "[A]LPHA\\b", .options = .{ .regex = true }, .pages = &.{0} },
        .{ .query = "[A]LPHA\\b", .options = .{ .regex = true, .case_sensitive = true }, .pages = &.{} },
    };
    for (cases) |case| {
        search.next_pending = search.pending.items.len;
        try search.start(doc.pageCount(), case.query, 0, case.options);
        try std.testing.expect(doc.searchNeedleValid(search.needleText(), case.options));
        while (search.isRunning()) _ = search.stepPage(doc);
        var pages: [8]usize = undefined;
        for (search.matches.items, 0..) |m, i| pages[i] = m.page_index;
        std.testing.expectEqualSlices(usize, case.pages, pages[0..search.matches.items.len]) catch |err| {
            std.debug.print("query {s} needle {s}\n", .{ case.query, search.needleText() });
            return err;
        };
    }

    try std.testing.expect(!doc.searchNeedleValid("al(", .{ .regex = true }));
    try std.testing.expect(doc.searchNeedleValid("al(", .{}));
}

test "textAt finds lines of text, not blank page" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);

    const path = @import("Document/tests.zig").tmpPath("trapezist_text_at_test.pdf");
    try writeTextPdf(io, path, &.{"alpha beta"});
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};
    const doc = try Document.open(alloc, io, path, null, &err_buf);
    defer doc.deinit();

    // The line's baseline is 700pt up a 792pt page: 92pt from the top, in 14pt type
    try std.testing.expect(doc.textAt(0, 100, 88));
    try std.testing.expect(!doc.textAt(0, 100, 400));
    try std.testing.expect(!doc.textAt(0, 400, 88));
}

test "reverseScanOrder keeps anchor first when present" {
    const alloc = std.testing.allocator;
    var search = Search.init(alloc);
    defer search.deinit();

    try search.start(5, "foo", 2, .{});
    // Forward order from anchor 2: [2, 3, 4, 0, 1]
    try std.testing.expectEqualSlices(usize, &.{ 2, 3, 4, 0, 1 }, search.pending.items);
    search.reverseScanOrder(2);
    // Backward order from anchor 2: [2, 1, 0, 4, 3]
    try std.testing.expectEqualSlices(usize, &.{ 2, 1, 0, 4, 3 }, search.pending.items);

    // When anchor isn't the first pending page (e.g. refined search)
    search.pending.clearRetainingCapacity();
    try search.pending.appendSlice(alloc, &.{ 3, 4, 1 });
    search.reverseScanOrder(2);
    try std.testing.expectEqualSlices(usize, &.{ 1, 4, 3 }, search.pending.items);
}
