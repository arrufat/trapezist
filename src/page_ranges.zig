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

test "page ranges name pages from 1, in order and once each" {
    const alloc = std.testing.allocator;
    const pages = (try parse(alloc, "7, 2-4,3 9-", 10)).?;
    defer alloc.free(pages);
    try std.testing.expectEqualSlices(usize, &.{ 1, 2, 3, 6, 8, 9 }, pages);
    for ([_][]const u8{ "", "0", "11", "3-2", "a", "1-x", " , " }) |bad| {
        try std.testing.expect(try parse(alloc, bad, 10) == null);
    }
}
