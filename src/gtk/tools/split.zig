//! Split PDF dialog: extract a page range, split every N pages, or split into single pages

const std = @import("std");
const c = @import("c");
const ui = @import("../ui.zig");
const i18n = @import("../i18n.zig");
const tr = i18n.tr;
const rows = @import("../rows.zig");
const tools = @import("../tools.zig");
const PagePicker = @import("../PagePicker.zig");

pub const Mode = enum {
    range,
    every_n,
    each_page,
};

pub const Options = struct {
    mode: Mode = .range,
    /// When mode == .range
    range: PagePicker.Choice = .{ .which = .range },
    /// Pages per file when mode == .every_n
    every_n: usize = 1,
};

var last_mode: Mode = .range;
var last_every_n: usize = 2;

const State = struct {
    allocator: std.mem.Allocator,
    dialog: tools.Dialog,
    chosen: tools.Callback(Options),
    page_count: usize,
    mode_row: *c.AdwComboRow,
    range_row: *c.GtkEditable,
    every_row: *c.AdwSpinRow,

    fn mode(self: *const State) Mode {
        const i = c.adw_combo_row_get_selected(self.mode_row);
        return switch (i) {
            0 => .range,
            1 => .every_n,
            else => .each_page,
        };
    }
};

/// Split closes the dialog and calls `onChosen`
pub fn show(
    allocator: std.mem.Allocator,
    parent: *c.GtkWidget,
    filename: [*:0]const u8,
    page_count: usize,
    comptime T: type,
    target: *T,
    comptime onChosen: fn (*T, Options) void,
) void {
    const state = allocator.create(State) catch return;
    const d = tools.Dialog.create(tr("Split PDF"), tr("_Split…"), false);
    d.setWidth(500);

    var desc_buf: [64]u8 = undefined;
    const desc = i18n.print(&desc_buf, i18n.trn("%d page", "%d pages", page_count), .{@as(c_int, @intCast(page_count))});
    const group = d.group(filename, desc.ptr);

    const labels = [_:null]?[*:0]const u8{
        i18n.mark("Extract Page Range"),
        i18n.mark("Split Every Few Pages"),
        i18n.mark("One PDF per Page"),
    };
    const mode_row = rows.comboRow(group, tr("Method"), &labels, @backingInt(last_mode));

    var default_range_buf: [32]u8 = undefined;
    const default_range = if (page_count > 1)
        std.fmt.bufPrintSentinel(&default_range_buf, "1-{d}", .{page_count}, 0) catch "1"
    else
        "1";
    const range_row = rows.entryRow(group, tr("Pages, like 1-3, 7"), default_range.ptr);

    const max_every: f64 = @floatFromInt(@max(page_count, 1));
    const init_every: f64 = @floatFromInt(std.math.clamp(last_every_n, 1, @max(page_count, 1)));
    const every_row = rows.spinRow(group, tr("Pages per File"), tr("Written into a chosen folder"), 1, max_every, init_every);

    state.* = .{
        .allocator = allocator,
        .dialog = d,
        .chosen = .init(T, target, onChosen),
        .page_count = page_count,
        .mode_row = mode_row,
        .range_row = ui.cast(*c.GtkEditable, range_row),
        .every_row = every_row,
    };
    ui.connect(mode_row, "notify::selected", &onChanged, state);
    ui.connect(range_row, "notify::text", &onChanged, state);
    ui.connect(d.ok, "clicked", &onSplit, state);
    update(state);
    d.present(parent, State, state);
}

fn update(state: *State) void {
    const m = state.mode();
    const range_w = ui.cast(*c.GtkWidget, state.range_row);
    const every_w = ui.cast(*c.GtkWidget, state.every_row);
    c.gtk_widget_set_visible(range_w, @intFromBool(m == .range));
    c.gtk_widget_set_visible(every_w, @intFromBool(m == .every_n));

    var valid = state.page_count > 0;
    if (m == .range) {
        const parsed = if (rangeOf(state)) |r| r.pages(state.allocator, 0, state.page_count) else null;
        defer if (parsed) |p| state.allocator.free(p);
        valid = parsed != null;
        if (valid or c.gtk_editable_get_text(state.range_row)[0] == 0) {
            c.gtk_widget_remove_css_class(range_w, "error");
        } else {
            c.gtk_widget_add_css_class(range_w, "error");
        }
    }
    c.gtk_widget_set_sensitive(state.dialog.ok, @intFromBool(valid));
}

/// The range typed; null if too long to keep
fn rangeOf(state: *State) ?PagePicker.Choice {
    const text = std.mem.span(c.gtk_editable_get_text(state.range_row));
    var range: PagePicker.Choice = .{ .which = .range };
    if (text.len > range.range.len) return null;
    range.range_len = text.len;
    @memcpy(range.range[0..text.len], text);
    return range;
}

fn onChanged(_: *c.GObject, _: *c.GParamSpec, data: ?*anyopaque) callconv(.c) void {
    update(ui.cast(*State, data.?));
}

fn onSplit(_: *c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    const state = ui.cast(*State, data.?);
    const m = state.mode();
    const opts: Options = .{
        .mode = m,
        .range = if (m == .range) rangeOf(state) orelse return else .{ .which = .range },
        .every_n = @max(@as(usize, @intFromFloat(c.adw_spin_row_get_value(state.every_row))), 1),
    };
    last_mode = m;
    last_every_n = opts.every_n;
    state.dialog.close();
    state.chosen.run(opts);
}
