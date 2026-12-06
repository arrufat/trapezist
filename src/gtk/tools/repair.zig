//! Repair dialog: any rewrite mends damage; optionally redraw form fields, as
//! `mutool clean -AA` does for every annotation

const std = @import("std");
const c = @import("c");
const ui = @import("../ui.zig");
const rows = @import("../rows.zig");
const tools = @import("../tools.zig");

pub const Options = struct {
    redraw_fields: bool = false,
};

var last: Options = .{};

const State = struct {
    allocator: std.mem.Allocator,
    dialog: tools.Dialog,
    chosen: tools.Callback(Options),
    broken: bool,
    redraw_fields: *c.AdwSwitchRow,
};

/// Repair closes it and calls `onChosen`
pub fn show(
    allocator: std.mem.Allocator,
    parent: *c.GtkWidget,
    unsaved: bool,
    broken: bool,
    comptime T: type,
    target: *T,
    comptime onChosen: fn (*T, Options) void,
) void {
    const state = allocator.create(State) catch return;
    const d = tools.Dialog.create("Repair PDF", "_Repair…", unsaved);

    _ = if (broken)
        d.group("Damaged File", "The repaired copy opens in other apps too")
    else
        d.group("No Damage Found", "The file is intact");

    const forms = d.group("Forms", null);
    const redraw = rows.switchRow(forms, "Redraw Form Fields", "For apps that show fields blank", last.redraw_fields);

    state.* = .{
        .allocator = allocator,
        .dialog = d,
        .chosen = .init(T, target, onChosen),
        .broken = broken,
        .redraw_fields = redraw,
    };
    ui.connect(redraw, "notify::active", &onToggled, state);
    ui.connect(d.ok, "clicked", &onRepair, state);
    validate(state);
    d.present(parent, State, state);
}

/// Nothing to do for a whole file with fields left alone
fn validate(state: *State) void {
    c.gtk_widget_set_sensitive(state.dialog.ok, @intFromBool(state.broken or rows.isOn(state.redraw_fields)));
}

fn onToggled(_: *c.AdwSwitchRow, _: ?*c.GParamSpec, data: ?*anyopaque) callconv(.c) void {
    validate(ui.cast(*State, data.?));
}

fn onRepair(_: *c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    const state = ui.cast(*State, data.?);
    last = .{ .redraw_fields = rows.isOn(state.redraw_fields) };
    const chosen = state.chosen;
    state.dialog.close();
    chosen.run(last);
}
