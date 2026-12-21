//! Form field properties dialog: name, tooltip, flags, radio value, and choice entries.
const std = @import("std");
const c = @import("c");
const Document = @import("core").Document;
const Window = @import("../Window.zig");
const dialogs = @import("../dialogs.zig");
const rows = @import("../rows.zig");
const ui = @import("../ui.zig");
const i18n = @import("../i18n.zig");
const tr = i18n.tr;

const gpa = std.heap.c_allocator;

const MAX_HEIGHT = 480;

const Entry = struct {
    row: *c.AdwEntryRow,
    /// Owned export value when distinct from display label.
    value: ?[:0]u8 = null,
};

const State = struct {
    window: *Window,
    ref: Document.AnnotRef,
    alert: *c.AdwAlertDialog = undefined,
    name: *c.AdwEntryRow,
    tooltip: *c.AdwEntryRow,
    required: *c.AdwSwitchRow,
    read_only: *c.AdwSwitchRow,
    multiline: ?*c.AdwSwitchRow,
    value: ?*c.AdwEntryRow = null,
    entries_group: ?*c.AdwPreferencesGroup = null,
    entries: std.ArrayList(Entry) = .empty,
};

/// Present the Field Properties dialog for form widget `ref`.
pub fn show(window: *Window, ref: Document.AnnotRef) void {
    const doc = window.doc orelse return;
    const field = doc.findAnnot(ref) orelse return;
    if (field.annot_type != .widget) return;
    const props = doc.fieldProps(gpa, ref.page_index, ref.obj_num) catch return window.showDocError(tr("Couldn't read the field"));
    defer Document.freeFieldProps(gpa, props);
    const choice = field.widget_type == .choice;
    const radio = field.widget_type == .radiobutton;
    const options: []Document.ChoiceOption = if (choice)
        doc.choiceOptions(gpa, ref.page_index, ref.obj_num) catch return window.showDocError(tr("Couldn't read the field"))
    else
        &.{};
    defer Document.freeChoiceOptions(gpa, options);

    const box = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 18);
    const group = ui.cast(*c.AdwPreferencesGroup, c.adw_preferences_group_new());
    c.gtk_box_append(ui.cast(*c.GtkBox, box), ui.cast(*c.GtkWidget, group));
    const state = gpa.create(State) catch return;
    state.* = .{
        .window = window,
        .ref = ref,
        .name = rows.entryRow(group, if (radio) tr("Group Name") else tr("Name"), props.name.ptr),
        // Translators: text that readers show on pointing at the field
        .tooltip = rows.entryRow(group, tr("Tooltip"), props.tooltip.ptr),
        .required = rows.switchRow(group, tr("Required"), tr("Must be filled in before the form is sent"), props.required),
        .read_only = rows.switchRow(group, tr("Read Only"), tr("Can't be changed when filling in the form"), props.read_only),
        .multiline = if (field.widget_type == .text) rows.switchRow(group, tr("Multiline"), tr("Text wraps onto several lines"), props.multiline) else null,
    };
    if (radio) {
        const button = ui.cast(*c.AdwPreferencesGroup, c.adw_preferences_group_new());
        c.adw_preferences_group_set_title(button, tr("This Button"));
        // Translators: what the form stores when this radio button is chosen
        state.value = rows.entryRow(button, tr("Value"), props.value.ptr);
        c.gtk_box_append(ui.cast(*c.GtkBox, box), ui.cast(*c.GtkWidget, button));
    }

    if (choice) {
        const entries = ui.cast(*c.AdwPreferencesGroup, c.adw_preferences_group_new());
        c.adw_preferences_group_set_title(entries, tr("Entries"));
        const add_btn = ui.iconButton("list-add-symbolic", tr("Add Entry"), &.{"flat"});
        c.adw_preferences_group_set_header_suffix(entries, add_btn);
        ui.connect(add_btn, "clicked", &onAddClicked, state);
        c.gtk_box_append(ui.cast(*c.GtkBox, box), ui.cast(*c.GtkWidget, entries));
        state.entries_group = entries;
        for (options) |o| {
            const value: ?[:0]u8 = if (std.mem.eql(u8, o.value, o.label)) null else gpa.dupeSentinel(u8, o.value, 0) catch null;
            addEntry(state, o.label.ptr, value);
        }
    }

    const scroller = ui.scrolledFor(box, .{
        .propagate_natural_width = true,
        .propagate_natural_height = true,
        .max_content_height = MAX_HEIGHT,
    });
    const alert = dialogs.alert(ui.cast(*c.GtkWidget, window.window), .{
        .heading = tr("Field Properties"),
        .extra_child = ui.cast(*c.GtkWidget, scroller),
        .responses = &.{
            .{ .id = "cancel", .label = tr("_Cancel") },
            .{ .id = "apply", .label = tr("_Apply"), .appearance = c.ADW_RESPONSE_SUGGESTED },
        },
        .default_response = "apply",
    }, State, state, onResponse);
    state.alert = alert;
    c.g_object_set_data_full(ui.cast(*c.GObject, alert), "tpz-state", state, &freeState);

    if (state.value) |v| {
        rows.onChange(.{ state.name, v }, State, state, onNameChanged);
    } else rows.onChange(.{state.name}, State, state, onNameChanged);
    onNameChanged(state);
}

fn addEntry(state: *State, label: [*:0]const u8, value: ?[:0]u8) void {
    const group = state.entries_group orelse return;
    state.entries.ensureUnusedCapacity(gpa, 1) catch {
        if (value) |v| gpa.free(v);
        return;
    };
    const row = ui.cast(*c.AdwEntryRow, c.adw_entry_row_new());
    c.gtk_editable_set_text(ui.cast(*c.GtkEditable, row), label);
    c.adw_preferences_row_set_title(ui.cast(*c.AdwPreferencesRow, row), tr("Entry"));
    const remove = ui.iconButton("user-trash-symbolic", tr("Remove Entry"), &.{"flat"});
    c.gtk_widget_set_valign(remove, c.GTK_ALIGN_CENTER);
    c.adw_entry_row_add_suffix(row, remove);
    c.g_object_set_data(ui.cast(*c.GObject, remove), "tpz-row", row);
    ui.connect(remove, "clicked", &onRemoveClicked, state);
    c.adw_preferences_group_add(group, ui.cast(*c.GtkWidget, row));
    state.entries.appendAssumeCapacity(.{ .row = row, .value = value });
}

fn onAddClicked(_: *c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    const state = ui.cast(*State, data.?);
    addEntry(state, "", null);
    if (state.entries.items.len > 0) _ = c.gtk_widget_grab_focus(ui.cast(*c.GtkWidget, state.entries.getLast().row));
}

fn onRemoveClicked(btn: *c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    const state = ui.cast(*State, data.?);
    const row = ui.cast(*c.AdwEntryRow, c.g_object_get_data(ui.cast(*c.GObject, btn), "tpz-row") orelse return);
    for (state.entries.items, 0..) |e, i| if (e.row == row) {
        if (e.value) |v| gpa.free(v);
        _ = state.entries.orderedRemove(i);
        // Hide rather than destroy inside the button's own signal handler.
        c.gtk_widget_set_visible(ui.cast(*c.GtkWidget, row), 0);
        return;
    };
}

fn onNameChanged(state: *State) void {
    const named = std.mem.trim(u8, ui.textOf(state.name), " ").len > 0;
    const valued = if (state.value) |v| std.mem.trim(u8, ui.textOf(v), " ").len > 0 else true;
    c.adw_alert_dialog_set_response_enabled(state.alert, "apply", @intFromBool(named and valued));
}

fn onResponse(state: *State, response: [:0]const u8) void {
    if (!std.mem.eql(u8, response, "apply")) return;
    const w = state.window;
    const doc = w.doc orelse return;
    var options: std.ArrayList(Document.ChoiceOption) = .empty;
    defer options.deinit(gpa);
    for (state.entries.items) |e| {
        const label = ui.textOf(e.row);
        if (std.mem.trim(u8, label, " ").len == 0) continue;
        options.append(gpa, .{ .label = label, .value = e.value orelse label }) catch return w.showDocError(tr("Couldn't change the field"));
    }
    doc.setFieldProps(state.ref.page_index, state.ref.obj_num, .{
        .name = ui.textOf(state.name),
        .tooltip = ui.textOf(state.tooltip),
        .required = rows.isOn(state.required),
        .read_only = rows.isOn(state.read_only),
        .multiline = if (state.multiline) |m| rows.isOn(m) else false,
        .value = if (state.value) |v| ui.textOf(v) else "",
    }, if (state.entries_group != null) options.items else null) catch w.showDocError(tr("Couldn't change the field"));
}

fn freeState(data: ?*anyopaque) callconv(.c) void {
    const state = ui.cast(*State, data.?);
    for (state.entries.items) |e| if (e.value) |v| gpa.free(v);
    state.entries.deinit(gpa);
    gpa.destroy(state);
}
