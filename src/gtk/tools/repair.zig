//! Repair dialog: any rewrite mends damage; optionally redraw form fields, as
//! `mutool clean -AA` does for every annotation

const std = @import("std");
const c = @import("c");
const ui = @import("../ui.zig");
const i18n = @import("../i18n.zig");
const tr = i18n.tr;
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
    const d = tools.Dialog.create(tr("Repair PDF"), tr("_Repair…"), unsaved);

    // What was found, as a row of its own, not as a group's title
    const status = ui.cast(*c.AdwActionRow, c.adw_action_row_new());
    c.adw_preferences_row_set_title(ui.cast(*c.AdwPreferencesRow, status), if (broken) tr("File Is Damaged") else tr("No Damage Found"));
    c.adw_action_row_set_subtitle(status, if (broken) tr("The repaired copy opens in other apps too") else tr("The file is intact"));
    const icon = c.gtk_image_new_from_icon_name(if (broken) "dialog-warning-symbolic" else "object-select-symbolic");
    c.gtk_widget_add_css_class(icon, if (broken) "warning" else "success");
    c.adw_action_row_add_prefix(status, icon);
    c.adw_preferences_group_add(d.group(null, null), ui.cast(*c.GtkWidget, status));

    const forms = d.group(tr("Forms"), null);
    const redraw = rows.switchRow(forms, tr("Redraw Form Fields"), tr("For apps that show fields blank"), last.redraw_fields);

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
