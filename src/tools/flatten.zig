//! The Flatten dialog: which of a PDF's annotations and form fields to draw into its pages,
//! where they look the same but can no longer be changed, as `mutool bake` does: for a
//! signed form, so nobody can move the signature or edit what was filled in.

const std = @import("std");
const c = @import("c");
const ui = @import("../ui.zig");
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

/// Show the dialog over `parent`; choosing Flatten closes it and calls `onChosen`
pub fn show(
    allocator: std.mem.Allocator,
    parent: *c.GtkWidget,
    unsaved: bool,
    comptime T: type,
    target: *T,
    comptime onChosen: fn (*T, Options) void,
) void {
    const state = allocator.create(State) catch return;
    const d = tools.Dialog.create("Flatten PDF", "_Flatten…", unsaved);
    const g = d.group("Make Part of the Pages", "They look the same, but can no longer be moved, edited or deleted");
    state.* = .{
        .allocator = allocator,
        .dialog = d,
        .chosen = .init(T, target, onChosen),
        .annotations = rows.switchRow(g, "Annotations", "Highlights, notes, drawings, pictures and signatures", last.annotations),
        .form_fields = rows.switchRow(g, "Form Fields", "With what was filled in", last.form_fields),
    };
    for ([_]*c.AdwSwitchRow{ state.annotations, state.form_fields }) |row| ui.connect(row, "notify::active", &onToggled, state);
    ui.connect(d.ok, "clicked", &onFlatten, state);
    d.present(parent, State, state);
}

/// With neither, there is nothing to flatten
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
