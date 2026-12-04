//! The Tools menu's dialogs, each asking how to rewrite the PDF into a new file: what
//! they share, then each tool's in tools/. Choosing a dialog's action closes it and calls
//! back with the options, and the window asks where to write the copy.

const std = @import("std");
const c = @import("c");
const ui = @import("ui.zig");
pub const compress = @import("tools/compress.zig");
pub const flatten = @import("tools/flatten.zig");
pub const password = @import("tools/password.zig");
pub const repair = @import("tools/repair.zig");
pub const convert = @import("tools/convert.zig");

/// A function to call back with `Options`, on a target of any type
pub fn Callback(comptime Options: type) type {
    return struct {
        target: *anyopaque,
        call: *const fn (*anyopaque, Options) void,

        pub fn init(comptime T: type, target: *T, comptime f: fn (*T, Options) void) @This() {
            const Wrap = struct {
                fn call(t: *anyopaque, opts: Options) void {
                    f(ui.cast(*T, t), opts);
                }
            };
            return .{ .target = target, .call = &Wrap.call };
        }

        pub fn run(self: @This(), opts: Options) void {
            self.call(self.target, opts);
        }
    };
}

/// A tool's dialog: its options as rows of a page, Cancel, and the button that applies
/// them, `ok`, which the tool connects
pub const Dialog = struct {
    dialog: *c.AdwDialog,
    page: *c.AdwPreferencesPage,
    ok: *c.GtkWidget,

    /// `unsaved`: the document has changes not saved, which the tool saves first
    pub fn create(title: [*:0]const u8, action: [*:0]const u8, unsaved: bool) Dialog {
        const page = ui.cast(*c.AdwPreferencesPage, c.adw_preferences_page_new());
        const header = c.adw_header_bar_new();
        const hb = ui.cast(*c.AdwHeaderBar, header);
        c.adw_header_bar_set_show_start_title_buttons(hb, 0);
        c.adw_header_bar_set_show_end_title_buttons(hb, 0);
        const cancel = c.gtk_button_new_with_mnemonic("_Cancel");
        c.adw_header_bar_pack_start(hb, cancel);
        const ok = c.gtk_button_new_with_mnemonic(action);
        c.gtk_widget_add_css_class(ok, "suggested-action");
        c.adw_header_bar_pack_end(hb, ok);

        const toolbar = c.adw_toolbar_view_new();
        c.adw_toolbar_view_add_top_bar(ui.cast(*c.AdwToolbarView, toolbar), header);
        if (unsaved) {
            const banner = c.adw_banner_new("Unsaved changes will be saved first");
            c.adw_banner_set_revealed(ui.cast(*c.AdwBanner, banner), 1);
            c.adw_toolbar_view_add_top_bar(ui.cast(*c.AdwToolbarView, toolbar), banner);
        }
        c.adw_toolbar_view_set_content(ui.cast(*c.AdwToolbarView, toolbar), ui.cast(*c.GtkWidget, page));

        // Sized by what it holds, to grow as rows show, as one does when its switch opens
        // its rows
        const dialog = ui.cast(*c.AdwDialog, c.adw_dialog_new());
        c.adw_dialog_set_title(dialog, title);
        c.adw_dialog_set_follows_content_size(dialog, 1);
        c.gtk_widget_set_size_request(toolbar, 480, -1);
        c.adw_dialog_set_child(dialog, toolbar);
        c.adw_dialog_set_default_widget(dialog, ok);
        ui.connect(cancel, "clicked", &onCancel, dialog);
        return .{ .dialog = dialog, .page = page, .ok = ok };
    }

    /// Show it over `parent`, freeing `state` (with an `allocator` field) once it closes
    pub fn present(self: Dialog, parent: *c.GtkWidget, comptime S: type, state: *S) void {
        const Free = struct {
            fn onClosed(_: *c.AdwDialog, data: ?*anyopaque) callconv(.c) void {
                const s = ui.cast(*S, data.?);
                s.allocator.destroy(s);
            }
        };
        ui.connect(self.dialog, "closed", &Free.onClosed, state);
        c.adw_dialog_present(self.dialog, parent);
    }

    /// Larger than most, for longer rows, or rows that come and go; -1 keeps the default
    pub fn setSize(self: Dialog, width: c_int, height: c_int) void {
        c.gtk_widget_set_size_request(c.adw_dialog_get_child(self.dialog), width, height);
    }

    pub fn close(self: Dialog) void {
        _ = c.adw_dialog_close(self.dialog);
    }

    pub fn group(self: Dialog, title: [*:0]const u8, description: ?[*:0]const u8) *c.AdwPreferencesGroup {
        const g = ui.cast(*c.AdwPreferencesGroup, c.adw_preferences_group_new());
        c.adw_preferences_group_set_title(g, title);
        if (description) |d| c.adw_preferences_group_set_description(g, d);
        c.adw_preferences_page_add(self.page, g);
        return g;
    }
};

fn onCancel(_: *c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    _ = c.adw_dialog_close(ui.cast(*c.AdwDialog, data.?));
}

pub fn switchRow(g: *c.AdwPreferencesGroup, title: [*:0]const u8, subtitle: [*:0]const u8, active: bool) *c.AdwSwitchRow {
    const row = c.adw_switch_row_new();
    c.adw_preferences_row_set_title(ui.cast(*c.AdwPreferencesRow, row), title);
    c.adw_action_row_set_subtitle(ui.cast(*c.AdwActionRow, row), subtitle);
    c.adw_switch_row_set_active(ui.cast(*c.AdwSwitchRow, row), @intFromBool(active));
    c.adw_preferences_group_add(g, row);
    return ui.cast(*c.AdwSwitchRow, row);
}

pub fn isOn(row: *c.AdwSwitchRow) bool {
    return c.adw_switch_row_get_active(row) != 0;
}

/// A row that opens on its switch, to set what it turns on
pub fn expanderRow(g: *c.AdwPreferencesGroup, title: [*:0]const u8, subtitle: [*:0]const u8, enabled: bool) *c.AdwExpanderRow {
    const row = c.adw_expander_row_new();
    const er = ui.cast(*c.AdwExpanderRow, row);
    c.adw_preferences_row_set_title(ui.cast(*c.AdwPreferencesRow, row), title);
    c.adw_expander_row_set_subtitle(er, subtitle);
    c.adw_expander_row_set_show_enable_switch(er, 1);
    c.adw_expander_row_set_enable_expansion(er, @intFromBool(enabled));
    c.adw_preferences_group_add(g, row);
    return er;
}

pub fn spinRow(parent: *c.AdwExpanderRow, title: [*:0]const u8, subtitle: [*:0]const u8, min: f64, max: f64, value: anytype) *c.AdwSpinRow {
    const row = c.adw_spin_row_new_with_range(min, max, 1);
    c.adw_preferences_row_set_title(ui.cast(*c.AdwPreferencesRow, row), title);
    c.adw_action_row_set_subtitle(ui.cast(*c.AdwActionRow, row), subtitle);
    c.adw_spin_row_set_value(ui.cast(*c.AdwSpinRow, row), @floatFromInt(value));
    c.adw_expander_row_add_row(parent, row);
    return ui.cast(*c.AdwSpinRow, row);
}
