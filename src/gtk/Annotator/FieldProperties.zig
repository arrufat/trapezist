//! Field Properties: a form field's name, tooltip, and whether it is required, read-only
//! or, for text, multiline
const std = @import("std");
const c = @import("c");
const Document = @import("core").Document;
const Window = @import("../Window.zig");
const rows = @import("../rows.zig");
const ui = @import("../ui.zig");
const i18n = @import("../i18n.zig");
const tr = i18n.tr;

const gpa = std.heap.c_allocator;

const State = struct {
    window: *Window,
    ref: Document.AnnotRef,
    alert: *c.AdwAlertDialog,
    name: *c.AdwEntryRow,
    tooltip: *c.AdwEntryRow,
    required: *c.AdwSwitchRow,
    read_only: *c.AdwSwitchRow,
    /// Text fields only
    multiline: ?*c.AdwSwitchRow,
};

/// Ask for field `ref`'s properties, as it has them now
pub fn show(window: *Window, ref: Document.AnnotRef) void {
    const doc = window.doc orelse return;
    const field = doc.findAnnot(ref) orelse return;
    if (field.annot_type != .widget) return;
    const props = doc.fieldProps(gpa, ref.page_index, ref.obj_num) catch return window.showDocError(tr("Couldn't read the field"));
    defer Document.freeFieldProps(gpa, props);

    const alert = ui.cast(*c.AdwAlertDialog, c.adw_alert_dialog_new(tr("Field Properties"), null));
    c.adw_alert_dialog_add_response(alert, "cancel", tr("_Cancel"));
    c.adw_alert_dialog_add_response(alert, "apply", tr("_Apply"));
    c.adw_alert_dialog_set_response_appearance(alert, "apply", c.ADW_RESPONSE_SUGGESTED);
    c.adw_alert_dialog_set_default_response(alert, "apply");
    c.adw_alert_dialog_set_close_response(alert, "cancel");

    const group = ui.cast(*c.AdwPreferencesGroup, c.adw_preferences_group_new());
    const state = gpa.create(State) catch return;
    state.* = .{
        .window = window,
        .ref = ref,
        .alert = alert,
        .name = rows.entryRow(group, tr("Name"), props.name.ptr),
        // Translators: text that readers show on pointing at the field
        .tooltip = rows.entryRow(group, tr("Tooltip"), props.tooltip.ptr),
        .required = rows.switchRow(group, tr("Required"), tr("Must be filled in before the form is sent"), props.required),
        .read_only = rows.switchRow(group, tr("Read Only"), tr("Can't be changed when filling in the form"), props.read_only),
        .multiline = if (field.widget_type == .text) rows.switchRow(group, tr("Multiline"), tr("Text wraps onto several lines"), props.multiline) else null,
    };
    c.adw_alert_dialog_set_extra_child(alert, ui.cast(*c.GtkWidget, group));
    // Freed with the dialog, as "closed" may come before "response"
    c.g_object_set_data_full(ui.cast(*c.GObject, alert), "tpz-state", state, &freeState);
    ui.connect(state.name, "changed", &onNameChanged, state);
    ui.connect(alert, "response", &onResponse, state);
    c.adw_dialog_present(ui.cast(*c.AdwDialog, alert), ui.cast(*c.GtkWidget, window.window));
}

fn nameOf(state: *State) [:0]const u8 {
    return std.mem.span(c.gtk_editable_get_text(ui.cast(*c.GtkEditable, state.name)));
}

/// A field needs a name
fn onNameChanged(_: *c.GtkEditable, data: ?*anyopaque) callconv(.c) void {
    const state = ui.cast(*State, data.?);
    c.adw_alert_dialog_set_response_enabled(state.alert, "apply", @intFromBool(std.mem.trim(u8, nameOf(state), " ").len > 0));
}

fn onResponse(_: *c.AdwAlertDialog, response: [*:0]const u8, data: ?*anyopaque) callconv(.c) void {
    const state = ui.cast(*State, data.?);
    if (!std.mem.eql(u8, std.mem.span(response), "apply")) return;
    const w = state.window;
    const doc = w.doc orelse return;
    doc.setFieldProps(state.ref.page_index, state.ref.obj_num, .{
        .name = nameOf(state),
        .tooltip = std.mem.span(c.gtk_editable_get_text(ui.cast(*c.GtkEditable, state.tooltip))),
        .required = rows.isOn(state.required),
        .read_only = rows.isOn(state.read_only),
        .multiline = if (state.multiline) |m| rows.isOn(m) else false,
    }) catch w.showDocError(tr("Couldn't change the field"));
}

fn freeState(data: ?*anyopaque) callconv(.c) void {
    gpa.destroy(ui.cast(*State, data.?));
}
