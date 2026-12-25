//! Extracts and groups PDF Text (sticky note) annotations as speaker notes for a slide.
const Notes = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const Document = @import("core").Document;
const PageAnnot = Document.PageAnnot;

pub const Item = struct {
    author: ?[]const u8,
    text: []const u8,
    is_reply: bool = false,
};

/// Collect all non-empty `.note` annotations from `annots`, placing each top-level note
/// in page order followed immediately by any direct replies (`in_reply_to == parent.obj_num`).
/// Returned slices borrow strings owned by `annots`; caller frees the returned slice.
pub fn collect(allocator: Allocator, annots: []const PageAnnot) Allocator.Error![]Item {
    var out: std.ArrayList(Item) = .empty;
    errdefer out.deinit(allocator);

    // Track which reply annotations were attached to a visible parent.
    var attached: std.AutoHashMapUnmanaged(i32, void) = .empty;
    defer attached.deinit(allocator);

    for (annots) |a| {
        if (a.annot_type != .note or a.in_reply_to != 0) continue;
        const body = trimmed(a.contents) orelse continue;
        try out.append(allocator, .{
            .author = trimmed(a.author),
            .text = body,
            .is_reply = false,
        });
        for (annots) |r| {
            if (r.annot_type != .note or r.in_reply_to != a.obj_num) continue;
            const rbody = trimmed(r.contents) orelse continue;
            try attached.put(allocator, r.obj_num, {});
            try out.append(allocator, .{
                .author = trimmed(r.author),
                .text = rbody,
                .is_reply = true,
            });
        }
    }

    // Include orphaned replies whose parent had no body text.
    for (annots) |a| {
        if (a.annot_type != .note or a.in_reply_to == 0) continue;
        if (attached.contains(a.obj_num)) continue;
        const body = trimmed(a.contents) orelse continue;
        try out.append(allocator, .{
            .author = trimmed(a.author),
            .text = body,
            .is_reply = true,
        });
    }

    return out.toOwnedSlice(allocator);
}

fn trimmed(opt: ?[:0]const u8) ?[]const u8 {
    const raw = opt orelse return null;
    const s = std.mem.trim(u8, raw, " \t\r\n");
    return if (s.len > 0) s else null;
}

test "collect filters sticky notes, skips empty bodies, and groups replies" {
    const alloc = std.testing.allocator;
    const dummy_rect: Document.SelectionRect = .{ .x0 = 0, .y0 = 0, .x1 = 10, .y1 = 10 };
    const annots = [_]PageAnnot{
        .{
            .obj_num = 10,
            .annot_type = .highlight,
            .widget_type = .none,
            .is_readonly = false,
            .rect = dummy_rect,
            .color = .{ 1, 1, 0 },
            .font_size = 12,
            .contents = @constCast("not a sticky note"),
        },
        .{
            .obj_num = 11,
            .annot_type = .note,
            .widget_type = .none,
            .is_readonly = false,
            .rect = dummy_rect,
            .color = .{ 1, 1, 0 },
            .font_size = 12,
            .contents = @constCast("   \n  "),
        },
        .{
            .obj_num = 12,
            .annot_type = .note,
            .widget_type = .none,
            .is_readonly = false,
            .rect = dummy_rect,
            .color = .{ 1, 1, 0 },
            .font_size = 12,
            .contents = @constCast("  Introduce architecture  "),
            .author = @constCast("Adria"),
        },
        .{
            .obj_num = 13,
            .annot_type = .note,
            .widget_type = .none,
            .is_readonly = false,
            .rect = dummy_rect,
            .color = .{ 1, 1, 0 },
            .font_size = 12,
            .contents = @constCast("Second talking point"),
        },
        .{
            .obj_num = 14,
            .annot_type = .note,
            .widget_type = .none,
            .is_readonly = false,
            .rect = dummy_rect,
            .color = .{ 1, 1, 0 },
            .font_size = 12,
            .contents = @constCast("Mention 60fps GSK"),
            .in_reply_to = 12,
        },
    };

    const items = try collect(alloc, &annots);
    defer alloc.free(items);

    try std.testing.expectEqual(@as(usize, 3), items.len);
    try std.testing.expectEqualStrings("Introduce architecture", items[0].text);
    try std.testing.expectEqualStrings("Adria", items[0].author.?);
    try std.testing.expect(!items[0].is_reply);

    try std.testing.expectEqualStrings("Mention 60fps GSK", items[1].text);
    try std.testing.expect(items[1].is_reply);

    try std.testing.expectEqualStrings("Second talking point", items[2].text);
    try std.testing.expectEqual(@as(?[]const u8, null), items[2].author);
    try std.testing.expect(!items[2].is_reply);
}
