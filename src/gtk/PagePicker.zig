//! Rows choosing the pages a tool works on: all, current, or a range like "1-3, 7".
//! `Choice` outlives the dialog to remember the last choice

const std = @import("std");
const c = @import("c");
const ui = @import("ui.zig");
const i18n = @import("i18n.zig");
const tr = i18n.tr;
const rows = @import("rows.zig");
const page_ranges = @import("core").page_ranges;
const PagePicker = @This();

which_row: *c.AdwComboRow,
range_row: *c.GtkEditable,
page_count: usize,

const Which = enum { all, current, range };

/// Allocate the sequence `[0, 1, ..., count - 1]`.
pub fn allPages(allocator: std.mem.Allocator, count: usize) std.mem.Allocator.Error![]usize {
    const pages = try allocator.alloc(usize, count);
    for (pages, 0..) |*p, i| p.* = i;
    return pages;
}

pub const Choice = struct {
    which: Which = .all,
    /// 1-based range string (e.g. "1-3, 7").
    range: [256]u8 = @splat(0),
    range_len: usize = 0,

    fn rangeText(self: *const Choice) []const u8 {
        return self.range[0..self.range_len];
    }

    /// Build a `.range` choice covering 0-based `indices`.
    pub fn of(indices: []const usize) Choice {
        var chosen: Choice = .{ .which = .range };
        const text = page_ranges.format(&chosen.range, indices) orelse "";
        chosen.range_len = text.len;
        return chosen;
    }

    /// Resolve to owned 0-based page indices, or null if invalid for `count` pages.
    pub fn pages(self: *const Choice, allocator: std.mem.Allocator, current: usize, count: usize) ?[]usize {
        return switch (self.which) {
            .all => allPages(allocator, count) catch null,
            .current => blk: {
                if (current >= count) return null;
                const one = allocator.alloc(usize, 1) catch return null;
                one[0] = current;
                break :blk one;
            },
            .range => page_ranges.parse(allocator, self.rangeText(), count) catch null,
        };
    }
};

/// Hides `group` when there is only one page
pub fn add(group: *c.AdwPreferencesGroup, start: Choice, page_count: usize) PagePicker {
    const labels = [_:null]?[*:0]const u8{ i18n.mark("All"), i18n.mark("Current Page"), i18n.mark("Range") };
    const which_row = rows.comboRow(group, tr("Pages"), &labels, @backingInt(start.which));
    var range_buf: [start.range.len + 1]u8 = @splat(0);
    @memcpy(range_buf[0..start.range_len], start.rangeText());
    const range_row = rows.entryRow(group, tr("Pages, like 1-3, 7"), range_buf[0..start.range_len :0]);
    c.gtk_widget_set_visible(ui.cast(*c.GtkWidget, group), @intFromBool(page_count > 1));
    return .{ .which_row = which_row, .range_row = ui.cast(*c.GtkEditable, range_row), .page_count = page_count };
}

pub fn connect(self: PagePicker, onChange: anytype, data: ?*anyopaque) void {
    ui.connect(self.which_row, "notify::selected", onChange, data);
    ui.connect(self.range_row, "notify::text", onChange, data);
}

fn which(self: PagePicker) Which {
    if (self.page_count <= 1) return .all;
    return @fromBackingInt(@intCast(@min(c.adw_combo_row_get_selected(self.which_row), 2)));
}

pub fn many(self: PagePicker) bool {
    return self.page_count > 1 and self.which() != .current;
}

/// Update range-row visibility and error state; returns true if the current selection is valid.
pub fn update(self: PagePicker, allocator: std.mem.Allocator) bool {
    const by_range = self.which() == .range;
    const range_w = ui.cast(*c.GtkWidget, self.range_row);
    c.gtk_widget_set_visible(range_w, @intFromBool(by_range));
    if (!by_range) return true;
    const text = ui.textOf(self.range_row);
    const named = page_ranges.parse(allocator, text, self.page_count) catch null;
    defer if (named) |p| allocator.free(p);
    const ok = named != null and text.len <= (Choice{}).range.len;
    if (ok or text.len == 0) c.gtk_widget_remove_css_class(range_w, "error") else c.gtk_widget_add_css_class(range_w, "error");
    return ok;
}

pub fn choice(self: PagePicker) Choice {
    const text = ui.textOf(self.range_row);
    var chosen: Choice = .{ .which = self.which() };
    chosen.range_len = @min(text.len, chosen.range.len);
    @memcpy(chosen.range[0..chosen.range_len], text[0..chosen.range_len]);
    return chosen;
}

test "a choice names every page, the current one, or a range, while they are there" {
    const alloc = std.testing.allocator;

    const all = (Choice{}).pages(alloc, 1, 3).?;
    defer alloc.free(all);
    try std.testing.expectEqualSlices(usize, &.{ 0, 1, 2 }, all);

    const current = (Choice{ .which = .current }).pages(alloc, 1, 3).?;
    defer alloc.free(current);
    try std.testing.expectEqualSlices(usize, &.{1}, current);
    try std.testing.expectEqual(null, (Choice{ .which = .current }).pages(alloc, 3, 3));

    const range = Choice.of(&.{ 0, 1, 2, 6 });
    try std.testing.expectEqualStrings("1-3, 7", range.rangeText());
    const named = range.pages(alloc, 0, 10).?;
    defer alloc.free(named);
    try std.testing.expectEqualSlices(usize, &.{ 0, 1, 2, 6 }, named);
    // Page 7 is gone
    try std.testing.expectEqual(null, range.pages(alloc, 0, 5));
}
