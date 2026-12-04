//! Editing the bookmarks: the outline as `Document.getOutline` lists it, depth first, each
//! item's children after it and one deeper. An edit makes a new list for
//! `Document.setOutline`, its titles borrowed from the old one or the edit.

const std = @import("std");
const Document = @import("Document.zig");

const Item = Document.OutlineItem;

pub const Edit = union(enum) {
    move_up,
    move_down,
    /// Into the item before it, as its last child
    indent,
    /// Out of its parent, after it; the items after it there become its children, so the
    /// order stays
    outdent,
    remove,
    rename: [:0]const u8,
};

/// The end of item `i` and its children: the first item after it that is no deeper
pub fn subtreeEnd(items: []const Item, i: usize) usize {
    var e = i + 1;
    while (e < items.len and items[e].depth > items[i].depth) e += 1;
    return e;
}

fn prevSibling(items: []const Item, i: usize) ?usize {
    var j = i;
    while (j > 0) {
        j -= 1;
        if (items[j].depth < items[i].depth) return null;
        if (items[j].depth == items[i].depth) return j;
    }
    return null;
}

fn nextSibling(items: []const Item, i: usize) ?usize {
    const e = subtreeEnd(items, i);
    return if (e < items.len and items[e].depth == items[i].depth) e else null;
}

/// Whether `edit` can be made to item `i`
pub fn can(items: []const Item, i: usize, edit: Edit) bool {
    if (i >= items.len) return false;
    return switch (edit) {
        .move_up, .indent => prevSibling(items, i) != null,
        .move_down => nextSibling(items, i) != null,
        .outdent => items[i].depth > 0,
        .remove, .rename => true,
    };
}

/// `items` with `edit` made to item `i`, owned; null if it can't be
pub fn apply(allocator: std.mem.Allocator, items: []const Item, i: usize, edit: Edit) !?[]Item {
    if (!can(items, i, edit)) return null;
    const e = subtreeEnd(items, i);
    var out: std.ArrayList(Item) = try .initCapacity(allocator, items.len);
    errdefer out.deinit(allocator);
    switch (edit) {
        .move_up => {
            const j = prevSibling(items, i).?;
            for ([_][]const Item{ items[0..j], items[i..e], items[j..i], items[e..] }) |part| out.appendSliceAssumeCapacity(part);
        },
        .move_down => {
            const k = nextSibling(items, i).?;
            const ke = subtreeEnd(items, k);
            for ([_][]const Item{ items[0..i], items[k..ke], items[i..k], items[ke..] }) |part| out.appendSliceAssumeCapacity(part);
        },
        .indent => {
            out.appendSliceAssumeCapacity(items);
            for (out.items[i..e]) |*it| it.depth += 1;
            // Shown open, as the item it went into may have had no children
            out.items[prevSibling(items, i).?].open = true;
        },
        .outdent => {
            out.appendSliceAssumeCapacity(items);
            for (out.items[i..e]) |*it| it.depth -= 1;
            if (subtreeEnd(out.items, i) > i + 1) out.items[i].open = true;
        },
        .remove => {
            out.appendSliceAssumeCapacity(items[0..i]);
            out.appendSliceAssumeCapacity(items[e..]);
        },
        .rename => |title| {
            out.appendSliceAssumeCapacity(items);
            out.items[i].title = title;
        },
    }
    return try out.toOwnedSlice(allocator);
}

/// `items` with `new` put where its page and line come in reading order: after the last
/// item before it and that item's children, beside it; owned
pub fn insert(allocator: std.mem.Allocator, items: []const Item, new: Item) ![]Item {
    var after: ?usize = null;
    for (items, 0..) |it, j| {
        const p = it.page orelse continue;
        const np = new.page orelse break;
        if (p < np or (p == np and it.y_pt <= new.y_pt)) after = j;
    }
    var item = new;
    item.depth = if (after) |a| items[a].depth else 0;
    item.obj = 0;
    const at = if (after) |a| subtreeEnd(items, a) else 0;
    var out: std.ArrayList(Item) = try .initCapacity(allocator, items.len + 1);
    out.appendSliceAssumeCapacity(items[0..at]);
    out.appendAssumeCapacity(item);
    out.appendSliceAssumeCapacity(items[at..]);
    return out.toOwnedSlice(allocator);
}

fn testItems(comptime spec: []const struct { [:0]const u8, u32 }) [spec.len]Item {
    var items: [spec.len]Item = undefined;
    for (spec, &items, 0..) |s, *it, n| it.* = .{ .title = s[0], .page = n, .y_pt = 0, .depth = s[1] };
    return items;
}

fn expectOutline(expected: []const struct { []const u8, u32 }, items: []const Item) !void {
    try std.testing.expectEqual(expected.len, items.len);
    for (expected, items) |e, it| {
        try std.testing.expectEqualStrings(e[0], it.title);
        try std.testing.expectEqual(e[1], it.depth);
    }
}

test "moving keeps an item's children with it, among its siblings" {
    const a = std.testing.allocator;
    const items = testItems(&.{ .{ "A", 0 }, .{ "A1", 1 }, .{ "B", 0 }, .{ "B1", 1 }, .{ "B2", 1 } });
    try std.testing.expect(!can(&items, 0, .move_up));
    try std.testing.expect(!can(&items, 1, .move_down));

    const up = (try apply(a, &items, 2, .move_up)).?;
    defer a.free(up);
    try expectOutline(&.{ .{ "B", 0 }, .{ "B1", 1 }, .{ "B2", 1 }, .{ "A", 0 }, .{ "A1", 1 } }, up);

    const down = (try apply(a, &items, 3, .move_down)).?;
    defer a.free(down);
    try expectOutline(&.{ .{ "A", 0 }, .{ "A1", 1 }, .{ "B", 0 }, .{ "B2", 1 }, .{ "B1", 1 } }, down);
}

test "indenting and outdenting keep the order" {
    const a = std.testing.allocator;
    const items = testItems(&.{ .{ "A", 0 }, .{ "B", 0 }, .{ "B1", 1 }, .{ "B2", 1 }, .{ "B3", 1 } });
    try std.testing.expect(!can(&items, 0, .indent));
    try std.testing.expect(!can(&items, 2, .indent));
    try std.testing.expect(!can(&items, 0, .outdent));

    const in = (try apply(a, &items, 1, .indent)).?;
    defer a.free(in);
    try expectOutline(&.{ .{ "A", 0 }, .{ "B", 1 }, .{ "B1", 2 }, .{ "B2", 2 }, .{ "B3", 2 } }, in);
    try std.testing.expect(in[0].open);

    const out = (try apply(a, &items, 3, .outdent)).?;
    defer a.free(out);
    try expectOutline(&.{ .{ "A", 0 }, .{ "B", 0 }, .{ "B1", 1 }, .{ "B2", 0 }, .{ "B3", 1 } }, out);
    try std.testing.expect(out[3].open);
}

test "removing takes the children too; renaming only the title" {
    const a = std.testing.allocator;
    const items = testItems(&.{ .{ "A", 0 }, .{ "A1", 1 }, .{ "B", 0 } });
    const removed = (try apply(a, &items, 0, .remove)).?;
    defer a.free(removed);
    try expectOutline(&.{.{ "B", 0 }}, removed);

    const renamed = (try apply(a, &items, 1, .{ .rename = "First" })).?;
    defer a.free(renamed);
    try expectOutline(&.{ .{ "A", 0 }, .{ "First", 1 }, .{ "B", 0 } }, renamed);
}

test "a new bookmark goes where its page comes, beside the item before it" {
    const a = std.testing.allocator;
    // Pages 0, 1 and 2
    const items = testItems(&.{ .{ "A", 0 }, .{ "A1", 1 }, .{ "B", 0 } });
    const mid = try insert(a, &items, .{ .title = "New", .page = 1, .y_pt = 100, .depth = 5, .obj = 9 });
    defer a.free(mid);
    try expectOutline(&.{ .{ "A", 0 }, .{ "A1", 1 }, .{ "New", 1 }, .{ "B", 0 } }, mid);
    try std.testing.expectEqual(0, mid[2].obj);

    const first = try insert(a, items[1..], .{ .title = "New", .page = 0, .y_pt = 0, .depth = 0 });
    defer a.free(first);
    try expectOutline(&.{ .{ "New", 0 }, .{ "A1", 1 }, .{ "B", 0 } }, first);

    const none = try insert(a, &.{}, .{ .title = "New", .page = 3, .y_pt = 0, .depth = 0 });
    defer a.free(none);
    try expectOutline(&.{.{ "New", 0 }}, none);
}
