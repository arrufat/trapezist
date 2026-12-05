//! Which pages a tool works on, as Export and Crop Margins ask it: every page, the current
//! one, or a range typed as "1-3, 7". The rows go in a dialog's group; the `Choice` they
//! make outlives the dialog, as the tool's last choice.

const std = @import("std");
const c = @import("c");
const ui = @import("ui.zig");
const rows = @import("rows.zig");
const page_ranges = @import("page_ranges.zig");
const PagePicker = @This();

which_row: *c.AdwComboRow,
range_row: *c.GtkEditable,
page_count: usize,

pub const Which = enum { all, current, range };

pub const Choice = struct {
    which: Which = .all,
    /// With `which` .range: pages from 1, as "1-3, 7"
    range: [256]u8 = @splat(0),
    range_len: usize = 0,

    pub fn rangeText(self: *const Choice) []const u8 {
        return self.range[0..self.range_len];
    }

    /// A range naming `pages`, from 0, as to extract them
    pub fn of(indices: []const usize) Choice {
        var chosen: Choice = .{ .which = .range };
        const text = page_ranges.format(&chosen.range, indices) orelse "";
        chosen.range_len = text.len;
        return chosen;
    }

    /// The pages chosen, as indices from 0 into `count` pages, `current` the current one;
    /// owned. Null if they are no longer there, as the document changed.
    pub fn pages(self: *const Choice, allocator: std.mem.Allocator, current: usize, count: usize) ?[]usize {
        return switch (self.which) {
            .all => blk: {
                const all = allocator.alloc(usize, count) catch return null;
                for (all, 0..) |*p, i| p.* = i;
                break :blk all;
            },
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

/// The rows in `group`, set to `start`, for a document of `page_count` pages; with one page
/// there is nothing to choose, and the group is hidden
pub fn add(group: *c.AdwPreferencesGroup, start: Choice, page_count: usize) PagePicker {
    const labels = [_:null]?[*:0]const u8{ "All", "Current Page", "Range" };
    const which_row = rows.comboRow(group, "Pages", &labels, @backingInt(start.which));
    var range_buf: [start.range.len + 1]u8 = @splat(0);
    @memcpy(range_buf[0..start.range_len], start.rangeText());
    const range_row = rows.entryRow(group, "Range, as 1-3, 7", range_buf[0..start.range_len :0]);
    c.gtk_widget_set_visible(ui.cast(*c.GtkWidget, group), @intFromBool(page_count > 1));
    return .{ .which_row = which_row, .range_row = ui.cast(*c.GtkEditable, range_row), .page_count = page_count };
}

/// Call `onChange` with `data` whenever the choice changes
pub fn connect(self: PagePicker, onChange: anytype, data: ?*anyopaque) void {
    ui.connect(self.which_row, "notify::selected", onChange, data);
    ui.connect(self.range_row, "notify::text", onChange, data);
}

/// How pages are chosen now; with one page, all of them
pub fn which(self: PagePicker) Which {
    if (self.page_count <= 1) return .all;
    return @fromBackingInt(@intCast(@min(c.adw_combo_row_get_selected(self.which_row), 2)));
}

/// Whether more than one page may be chosen
pub fn many(self: PagePicker) bool {
    return self.page_count > 1 and self.which() != .current;
}

/// Show the range only when pages are chosen by it, marked when it names none; false if
/// the choice can't be used
pub fn update(self: PagePicker, allocator: std.mem.Allocator) bool {
    const by_range = self.which() == .range;
    const range_w = ui.cast(*c.GtkWidget, self.range_row);
    c.gtk_widget_set_visible(range_w, @intFromBool(by_range));
    if (!by_range) return true;
    const text = std.mem.span(c.gtk_editable_get_text(self.range_row));
    const named = page_ranges.parse(allocator, text, self.page_count) catch null;
    defer if (named) |p| allocator.free(p);
    const ok = named != null and text.len <= (Choice{}).range.len;
    if (ok or text.len == 0) c.gtk_widget_remove_css_class(range_w, "error") else c.gtk_widget_add_css_class(range_w, "error");
    return ok;
}

/// What the rows say now
pub fn choice(self: PagePicker) Choice {
    const text = std.mem.span(c.gtk_editable_get_text(self.range_row));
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
