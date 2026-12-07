//! Flatten dialog: bake annotations and form fields into the pages, as `mutool bake` does

const std = @import("std");
const c = @import("c");
const ui = @import("../ui.zig");
const i18n = @import("../i18n.zig");
const tr = i18n.tr;
const rows = @import("../rows.zig");
const tools = @import("../tools.zig");

pub const Options = struct {
    annotations: bool = true,
    form_fields: bool = true,
};

var last: Options = .{};

const State = struct {
    allocator: std.mem.Allocator,
    dialog: tools.Dialog,
    chosen: tools.Callback(Options),
    annotations: *c.AdwSwitchRow,
    form_fields: *c.AdwSwitchRow,
};

/// Flatten closes it and calls `onChosen`
pub fn show(
    allocator: std.mem.Allocator,
    parent: *c.GtkWidget,
    unsaved: bool,
    comptime T: type,
    target: *T,
    comptime onChosen: fn (*T, Options) void,
) void {
    const state = allocator.create(State) catch return;
    const d = tools.Dialog.create(tr("Flatten PDF"), tr("_Flatten…"), unsaved);
    const g = d.group(null, tr("Flattened items look the same but can't be edited"));
    state.* = .{
        .allocator = allocator,
        .dialog = d,
        .chosen = .init(T, target, onChosen),
        .annotations = rows.switchRow(g, tr("Annotations"), tr("Highlights, notes, drawings, pictures and signatures"), last.annotations),
        .form_fields = rows.switchRow(g, tr("Form Fields"), tr("With their values"), last.form_fields),
    };
    for ([_]*c.AdwSwitchRow{ state.annotations, state.form_fields }) |row| ui.connect(row, "notify::active", &onToggled, state);
    ui.connect(d.ok, "clicked", &onFlatten, state);
    d.present(parent, State, state);
}

fn onToggled(_: *c.AdwSwitchRow, _: ?*c.GParamSpec, data: ?*anyopaque) callconv(.c) void {
    const state = ui.cast(*State, data.?);
    c.gtk_widget_set_sensitive(state.dialog.ok, @intFromBool(rows.isOn(state.annotations) or rows.isOn(state.form_fields)));
}

fn onFlatten(_: *c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    const state = ui.cast(*State, data.?);
    last = .{ .annotations = rows.isOn(state.annotations), .form_fields = rows.isOn(state.form_fields) };
    const chosen = state.chosen;
    state.dialog.close();
    chosen.run(last);
}
