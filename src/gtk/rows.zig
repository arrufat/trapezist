//! Preference rows; `parent` is a preferences group or an expander row. Titles and
//! subtitles come translated, except `comboRow`'s labels.

const std = @import("std");
const c = @import("c");
const ui = @import("ui.zig");
const i18n = @import("i18n.zig");
const tr = i18n.tr;
const PT_PER_MM = @import("core").geometry.PT_PER_MM;

pub fn group(page: *c.AdwPreferencesPage, title: ?[*:0]const u8, description: ?[*:0]const u8) *c.AdwPreferencesGroup {
    const g = ui.cast(*c.AdwPreferencesGroup, c.adw_preferences_group_new());
    if (title) |t| c.adw_preferences_group_set_title(g, t);
    if (description) |d| c.adw_preferences_group_set_description(g, d);
    c.adw_preferences_page_add(page, g);
    return g;
}

fn add(parent: anytype, row: anytype, title: [*:0]const u8, subtitle: ?[*:0]const u8) void {
    const widget = ui.cast(*c.GtkWidget, row);
    c.adw_preferences_row_set_title(ui.cast(*c.AdwPreferencesRow, row), title);
    if (subtitle) |s| c.adw_action_row_set_subtitle(ui.cast(*c.AdwActionRow, row), s);
    switch (@TypeOf(parent)) {
        *c.AdwPreferencesGroup => c.adw_preferences_group_add(parent, widget),
        *c.AdwExpanderRow => c.adw_expander_row_add_row(parent, widget),
        else => @compileError("rows go into a preferences group or an expander row"),
    }
}

pub fn switchRow(parent: anytype, title: [*:0]const u8, subtitle: ?[*:0]const u8, active: bool) *c.AdwSwitchRow {
    const row = ui.cast(*c.AdwSwitchRow, c.adw_switch_row_new());
    c.adw_switch_row_set_active(row, @intFromBool(active));
    add(parent, row, title, subtitle);
    return row;
}

pub fn isOn(row: *c.AdwSwitchRow) bool {
    return c.adw_switch_row_get_active(row) != 0;
}

pub fn isEnabled(row: *c.AdwExpanderRow) bool {
    return c.adw_expander_row_get_enable_expansion(row) != 0;
}

/// Call `changed` whenever any of `widgets` changes
pub fn onChange(widgets: anytype, comptime S: type, state: *S, comptime changed: fn (*S) void) void {
    const Wrap = struct {
        fn onNotify(_: *c.GObject, _: ?*c.GParamSpec, data: ?*anyopaque) callconv(.c) void {
            changed(ui.cast(*S, data.?));
        }
        fn onEditable(_: *c.GtkEditable, data: ?*anyopaque) callconv(.c) void {
            changed(ui.cast(*S, data.?));
        }
    };
    inline for (widgets) |w| {
        switch (@TypeOf(w)) {
            *c.AdwComboRow => ui.connect(w, "notify::selected", &Wrap.onNotify, state),
            *c.AdwSpinRow => ui.connect(w, "notify::value", &Wrap.onNotify, state),
            *c.AdwSwitchRow => ui.connect(w, "notify::active", &Wrap.onNotify, state),
            *c.AdwExpanderRow => ui.connect(w, "notify::enable-expansion", &Wrap.onNotify, state),
            *c.GtkEditable, *c.AdwEntryRow => ui.connect(w, "changed", &Wrap.onEditable, state),
            else => @compileError("unsupported row type: " ++ @typeName(@TypeOf(w))),
        }
    }
}

/// Opens when switched on
pub fn expanderRow(g: *c.AdwPreferencesGroup, title: [*:0]const u8, subtitle: [*:0]const u8, enabled: bool) *c.AdwExpanderRow {
    const row = ui.cast(*c.AdwExpanderRow, c.adw_expander_row_new());
    c.adw_preferences_row_set_title(ui.cast(*c.AdwPreferencesRow, row), title);
    c.adw_expander_row_set_subtitle(row, subtitle);
    c.adw_expander_row_set_show_enable_switch(row, 1);
    c.adw_expander_row_set_enable_expansion(row, @intFromBool(enabled));
    c.adw_preferences_group_add(g, ui.cast(*c.GtkWidget, row));
    return row;
}

/// Whole numbers; the wheel over the row steps them, as its buttons do
pub fn spinRow(parent: anytype, title: [*:0]const u8, subtitle: ?[*:0]const u8, min: f64, max: f64, value: f64) *c.AdwSpinRow {
    const row = ui.cast(*c.AdwSpinRow, c.adw_spin_row_new_with_range(min, max, 1));
    c.adw_spin_row_set_value(row, value);
    // Discrete: a touchpad's smooth scroll comes in whole steps
    const scroll = c.gtk_event_controller_scroll_new(c.GTK_EVENT_CONTROLLER_SCROLL_VERTICAL | c.GTK_EVENT_CONTROLLER_SCROLL_DISCRETE).?;
    ui.connect(scroll, "scroll", &onSpinScroll, row);
    c.gtk_widget_add_controller(ui.cast(*c.GtkWidget, row), scroll);
    add(parent, row, title, subtitle);
    return row;
}

/// Up raises the value; taken, so the page around doesn't scroll as well
fn onSpinScroll(_: *c.GtkEventControllerScroll, _: f64, dy: f64, data: ?*anyopaque) callconv(.c) c.gboolean {
    const row = ui.cast(*c.AdwSpinRow, data.?);
    const adj = c.adw_spin_row_get_adjustment(row);
    const v = c.gtk_adjustment_get_value(adj) - dy * c.gtk_adjustment_get_step_increment(adj);
    c.adw_spin_row_set_value(row, std.math.clamp(v, c.gtk_adjustment_get_lower(adj), c.gtk_adjustment_get_upper(adj)));
    return 1;
}

/// A spin row's value as a whole number, from `min` to `max`
pub fn whole(comptime T: type, row: *c.AdwSpinRow, min: T, max: T) T {
    return @intFromFloat(std.math.clamp(@round(c.adw_spin_row_get_value(row)), @as(f64, @floatFromInt(min)), @as(f64, @floatFromInt(max))));
}

/// A spin row's value in millimeters, in points
pub fn points(row: *c.AdwSpinRow) f32 {
    return @floatCast(c.adw_spin_row_get_value(row) * PT_PER_MM);
}

/// Shows the value followed by `unit`, as "12 mm", and still reads a bare number
pub fn setUnit(row: *c.AdwSpinRow, comptime unit: [:0]const u8) void {
    const Unit = struct {
        fn output(spin: *c.GtkSpinButton, _: ?*anyopaque) callconv(.c) c.gboolean {
            var buf: [32]u8 = undefined;
            const text = std.fmt.bufPrintSentinel(&buf, "{d} " ++ unit, .{c.gtk_spin_button_get_value(spin)}, 0) catch return 0;
            c.gtk_editable_set_text(ui.cast(*c.GtkEditable, spin), text.ptr);
            return 1;
        }

        fn input(spin: *c.GtkSpinButton, value: *f64, _: ?*anyopaque) callconv(.c) c_int {
            const text = std.mem.trim(u8, std.mem.span(c.gtk_editable_get_text(ui.cast(*c.GtkEditable, spin))), " ");
            const number = std.mem.trimEnd(u8, if (std.mem.endsWith(u8, text, unit)) text[0 .. text.len - unit.len] else text, " ");
            value.* = std.fmt.parseFloat(f64, number) catch return c.GTK_INPUT_ERROR;
            return 1;
        }
    };
    // The row's own text doesn't reach its spin button
    const spin = findSpinButton(ui.cast(*c.GtkWidget, row)) orelse return;
    // Numeric spin buttons refuse the unit
    c.adw_spin_row_set_numeric(row, 0);
    c.gtk_editable_set_width_chars(ui.cast(*c.GtkEditable, spin), 3 + unit.len);
    ui.connect(spin, "output", &Unit.output, null);
    ui.connect(spin, "input", &Unit.input, null);
    c.gtk_spin_button_update(spin);
}

fn findSpinButton(widget: *c.GtkWidget) ?*c.GtkSpinButton {
    if (c.g_type_check_instance_is_a(@ptrCast(widget), c.gtk_spin_button_get_type()) != 0) return ui.cast(*c.GtkSpinButton, widget);
    var child = c.gtk_widget_get_first_child(widget);
    while (child) |ch| : (child = c.gtk_widget_get_next_sibling(ch)) {
        if (findSpinButton(ch)) |spin| return spin;
    }
    return null;
}

/// `labels` are marked with `i18n.mark` and translated here
pub fn comboRow(parent: anytype, title: [*:0]const u8, labels: [*:null]const ?[*:0]const u8, selected: usize) *c.AdwComboRow {
    const model = c.gtk_string_list_new(null);
    var i: usize = 0;
    while (labels[i]) |label| : (i += 1) c.gtk_string_list_append(model, tr(label));
    const row = ui.cast(*c.AdwComboRow, c.adw_combo_row_new());
    c.adw_combo_row_set_model(row, ui.cast(*c.GListModel, model));
    c.g_object_unref(model);
    c.adw_combo_row_set_selected(row, @intCast(selected));
    add(parent, row, title, null);
    return row;
}

/// A flat icon button at `row`'s end, calling `handler` with `data`; it holds `value`,
/// which must not be 0, under `key`
pub fn suffixButton(
    row: *c.AdwActionRow,
    icon: [*:0]const u8,
    tip: [*:0]const u8,
    sensitive: bool,
    key: [*:0]const u8,
    value: usize,
    handler: anytype,
    data: ?*anyopaque,
) void {
    const btn = ui.iconButton(icon, tip, &.{"flat"});
    c.gtk_widget_set_valign(btn, c.GTK_ALIGN_CENTER);
    c.gtk_widget_set_sensitive(btn, @intFromBool(sensitive));
    c.g_object_set_data(ui.cast(*c.GObject, btn), key, @ptrFromInt(value));
    ui.connect(btn, "clicked", handler, data);
    c.adw_action_row_add_suffix(row, btn);
}

/// A row that opens more, with an arrow at its end; connect to its "activated"
pub fn navigationRow(parent: anytype, title: [*:0]const u8, subtitle: ?[*:0]const u8) *c.AdwActionRow {
    const row = ui.cast(*c.AdwActionRow, c.adw_action_row_new());
    c.adw_action_row_add_suffix(row, c.gtk_image_new_from_icon_name("go-next-symbolic"));
    c.gtk_list_box_row_set_activatable(ui.cast(*c.GtkListBoxRow, row), 1);
    add(parent, row, title, subtitle);
    return row;
}

/// A button labelled `label` at the row's end
pub fn buttonRow(parent: anytype, title: [*:0]const u8, label: [*:0]const u8) struct { row: *c.AdwActionRow, button: *c.GtkWidget } {
    const row = ui.cast(*c.AdwActionRow, c.adw_action_row_new());
    const button = c.gtk_button_new_with_label(label);
    c.gtk_widget_set_valign(button, c.GTK_ALIGN_CENTER);
    c.adw_action_row_add_suffix(row, button);
    c.adw_action_row_set_activatable_widget(row, button);
    add(parent, row, title, null);
    return .{ .row = row, .button = button };
}

/// A file's row: "Choose…" at its end opens a file dialog, and an icon button before it
/// clears the file; show the file with `setFile`
pub fn fileRow(parent: anytype, title: [*:0]const u8, clear_tip: [*:0]const u8) struct { row: *c.AdwActionRow, choose: *c.GtkWidget, clear: *c.GtkWidget } {
    const row = ui.cast(*c.AdwActionRow, c.adw_action_row_new());
    c.adw_preferences_row_set_use_markup(ui.cast(*c.AdwPreferencesRow, row), 0);
    const clear = ui.iconButton("edit-clear-symbolic", clear_tip, &.{"flat"});
    c.gtk_widget_set_valign(clear, c.GTK_ALIGN_CENTER);
    c.adw_action_row_add_suffix(row, clear);
    c.g_object_set_data(ui.cast(*c.GObject, row), clear_key, clear);
    const choose = c.gtk_button_new_with_label(tr("Choose…"));
    c.gtk_widget_set_valign(choose, c.GTK_ALIGN_CENTER);
    c.adw_action_row_add_suffix(row, choose);
    c.adw_action_row_set_activatable_widget(row, choose);
    add(parent, row, title, null);
    return .{ .row = row, .choose = choose, .clear = clear };
}

const clear_key = "tpz-clear";

/// A `fileRow`'s file under its title, else `none`; the clear button only with one
pub fn setFile(row: *c.AdwActionRow, path: ?[:0]const u8, none: [*:0]const u8) void {
    c.adw_action_row_set_subtitle(row, if (path) |p| p.ptr else none);
    const clear = c.g_object_get_data(ui.cast(*c.GObject, row), clear_key) orelse return;
    c.gtk_widget_set_visible(ui.cast(*c.GtkWidget, clear), @intFromBool(path != null));
}

/// A color button at the row's end, without alpha
pub fn colorRow(parent: anytype, title: [*:0]const u8, rgb: [3]f32) *c.GtkColorDialogButton {
    const row = ui.cast(*c.AdwActionRow, c.adw_action_row_new());
    const dialog = c.gtk_color_dialog_new();
    c.gtk_color_dialog_set_with_alpha(dialog, 0);
    const button = c.gtk_color_dialog_button_new(dialog);
    c.gtk_widget_set_valign(button, c.GTK_ALIGN_CENTER);
    c.gtk_color_dialog_button_set_rgba(ui.cast(*c.GtkColorDialogButton, button), &ui.rgba(rgb));
    c.adw_action_row_add_suffix(row, button);
    c.adw_action_row_set_activatable_widget(row, button);
    add(parent, row, title, null);
    return ui.cast(*c.GtkColorDialogButton, button);
}

/// The button's color, without alpha
pub fn colorOf(button: *c.GtkColorDialogButton) [3]f32 {
    const rgba = c.gtk_color_dialog_button_get_rgba(button) orelse return .{ 0, 0, 0 };
    return .{ rgba.*.red, rgba.*.green, rgba.*.blue };
}

pub fn entryRow(parent: anytype, title: [*:0]const u8, text: [*:0]const u8) *c.AdwEntryRow {
    const row = ui.cast(*c.AdwEntryRow, c.adw_entry_row_new());
    c.gtk_editable_set_text(ui.cast(*c.GtkEditable, row), text);
    add(parent, row, title, null);
    return row;
}

pub fn passwordRow(parent: anytype, title: [*:0]const u8) *c.GtkEditable {
    const row = c.adw_password_entry_row_new();
    add(parent, row, title, null);
    return ui.cast(*c.GtkEditable, row);
}
