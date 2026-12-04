//! Pages named as people type them, from 1: "1-3, 7, 10-".

const std = @import("std");

/// The pages `text` names, from 1, as "1-3, 7, 10-", in order and once each, as indices
/// from 0 into `count` pages; null if it names none, or any not there
pub fn parse(allocator: std.mem.Allocator, text: []const u8, count: usize) error{OutOfMemory}!?[]usize {
    var chosen = try std.DynamicBitSetUnmanaged.initEmpty(allocator, count);
    defer chosen.deinit(allocator);
    var any = false;
    var parts = std.mem.tokenizeAny(u8, text, ", ");
    while (parts.next()) |part| {
        const dash = std.mem.indexOfScalar(u8, part, '-');
        const first_text = if (dash) |d| part[0..d] else part;
        const last_text = if (dash) |d| part[d + 1 ..] else part;
        const from = if (first_text.len == 0) 1 else std.fmt.parseInt(usize, first_text, 10) catch return null;
        const to = if (last_text.len == 0) count else std.fmt.parseInt(usize, last_text, 10) catch return null;
        if (from < 1 or to > count or from > to) return null;
        chosen.setRangeValue(.{ .start = from - 1, .end = to }, true);
        any = true;
    }
    if (!any) return null;
    const pages = try allocator.alloc(usize, chosen.count());
    var it = chosen.iterator(.{});
    var i: usize = 0;
    while (it.next()) |p| : (i += 1) pages[i] = p;
    return pages;
}

/// `pages`, indices from 0 in order, as `parse` reads them: "1-3, 7"; null if they don't
/// fit in `buf`
pub fn format(buf: []u8, pages: []const usize) ?[]const u8 {
    var w: std.Io.Writer = .fixed(buf);
    var i: usize = 0;
    while (i < pages.len) {
        var j = i;
        while (j + 1 < pages.len and pages[j + 1] == pages[j] + 1) j += 1;
        if (i > 0) w.writeAll(", ") catch return null;
        if (j == i) {
            w.print("{d}", .{pages[i] + 1}) catch return null;
        } else {
            w.print("{d}-{d}", .{ pages[i] + 1, pages[j] + 1 }) catch return null;
        }
        i = j + 1;
    }
    return w.buffered();
}

test "pages are written as ranges, which read back as the same pages" {
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("1-3, 7, 9-10", format(&buf, &.{ 0, 1, 2, 6, 8, 9 }).?);
    try std.testing.expectEqualStrings("4", format(&buf, &.{3}).?);
    var small: [4]u8 = undefined;
    try std.testing.expect(format(&small, &.{ 0, 2, 4 }) == null);
}

test "page ranges name pages from 1, in order and once each" {
    const alloc = std.testing.allocator;
    const pages = (try parse(alloc, "7, 2-4,3 9-", 10)).?;
    defer alloc.free(pages);
    try std.testing.expectEqualSlices(usize, &.{ 1, 2, 3, 6, 8, 9 }, pages);
    for ([_][]const u8{ "", "0", "11", "3-2", "a", "1-x", " , " }) |bad| {
        try std.testing.expect(try parse(alloc, bad, 10) == null);
    }
}
