//! Preference groups and the rows dialogs build them from. A row goes into `parent`: a
//! preferences group, or an expander row it opens.

const c = @import("c");
const ui = @import("ui.zig");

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

/// A row that opens on its switch, to set what it turns on
pub fn expanderRow(g: *c.AdwPreferencesGroup, title: [*:0]const u8, subtitle: [*:0]const u8, enabled: bool) *c.AdwExpanderRow {
    const row = ui.cast(*c.AdwExpanderRow, c.adw_expander_row_new());
    c.adw_preferences_row_set_title(ui.cast(*c.AdwPreferencesRow, row), title);
    c.adw_expander_row_set_subtitle(row, subtitle);
    c.adw_expander_row_set_show_enable_switch(row, 1);
    c.adw_expander_row_set_enable_expansion(row, @intFromBool(enabled));
    c.adw_preferences_group_add(g, ui.cast(*c.GtkWidget, row));
    return row;
}

/// A whole number from `min` to `max`
pub fn spinRow(parent: anytype, title: [*:0]const u8, subtitle: ?[*:0]const u8, min: f64, max: f64, value: f64) *c.AdwSpinRow {
    const row = ui.cast(*c.AdwSpinRow, c.adw_spin_row_new_with_range(min, max, 1));
    c.adw_spin_row_set_value(row, value);
    add(parent, row, title, subtitle);
    return row;
}

/// One of `labels`, `selected` at first
pub fn comboRow(parent: anytype, title: [*:0]const u8, labels: [*:null]const ?[*:0]const u8, selected: usize) *c.AdwComboRow {
    const model = c.gtk_string_list_new(@ptrCast(labels));
    const row = ui.cast(*c.AdwComboRow, c.adw_combo_row_new());
    c.adw_combo_row_set_model(row, ui.cast(*c.GListModel, model));
    c.g_object_unref(model);
    c.adw_combo_row_set_selected(row, @intCast(selected));
    add(parent, row, title, null);
    return row;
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
