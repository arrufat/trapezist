//! The search in the header bar, in place of the title: its entry, what it found and its
//! options. The document's search and the start page's take turns with it
const HeaderSearch = @This();

const std = @import("std");
const c = @import("c");

const Search = @import("core").Search;
const ui = @import("../ui.zig");
const i18n = @import("../i18n.zig");
const tr = i18n.tr;
const cast = ui.cast;

/// Label (marked with `i18n.mark`) and action name in the "search" group
const option_items = [_]struct { [*:0]const u8, [:0]const u8 }{
    .{ i18n.mark("_Case Sensitive"), "case-sensitive" },
    .{ i18n.mark("_Whole Words Only"), "whole-words" },
    .{ i18n.mark("Ignore _Accents"), "ignore-accents" },
    .{ i18n.mark("_Regular Expression"), "regex" },
};

/// The entry, its status and the options button, held for the header bar's title stack
root: *c.GtkWidget,
entry: *c.GtkSearchEntry,
status: *c.GtkLabel,
/// The options popover's content, where the start page adds what it searches
options_box: *c.GtkBox,
/// The check buttons for the options
option_checks: *c.GtkWidget,
/// The options, as stateful boolean actions in the "search" group
options: *c.GActionMap,
/// In place of the title
shown: bool = false,

pub fn create() HeaderSearch {
    const bar: *c.GtkBox = cast(*c.GtkBox, c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 6));
    const root = cast(*c.GtkWidget, c.g_object_ref_sink(bar));
    c.gtk_widget_set_valign(root, c.GTK_ALIGN_CENTER);
    const entry: *c.GtkSearchEntry = cast(*c.GtkSearchEntry, c.gtk_search_entry_new());
    c.gtk_widget_set_hexpand(cast(*c.GtkWidget, entry), 1);
    c.gtk_editable_set_width_chars(cast(*c.GtkEditable, entry), 6);
    c.gtk_box_append(bar, cast(*c.GtkWidget, entry));
    const status: *c.GtkLabel = cast(*c.GtkLabel, c.gtk_label_new(""));
    c.gtk_widget_add_css_class(cast(*c.GtkWidget, status), "dim-label");
    c.gtk_widget_add_css_class(cast(*c.GtkWidget, status), "numeric");
    c.gtk_box_append(bar, cast(*c.GtkWidget, status));

    // The bar keeps its own reference
    const group = c.g_simple_action_group_new().?;
    defer c.g_object_unref(group);
    for (option_items) |item| {
        const act = c.g_simple_action_new_stateful(item[1], null, c.g_variant_new_boolean(0));
        defer c.g_object_unref(act);
        c.g_action_map_add_action(cast(*c.GActionMap, group), cast(*c.GAction, act));
    }
    c.gtk_widget_insert_action_group(root, "search", cast(*c.GActionGroup, group));

    // Check buttons rather than a menu model keep the popover open while toggling
    const box: *c.GtkBox = cast(*c.GtkBox, c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 6));
    const checks: *c.GtkBox = cast(*c.GtkBox, c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 0));
    c.gtk_box_append(box, cast(*c.GtkWidget, checks));
    for (option_items) |item| {
        var detailed: [64]u8 = undefined;
        const name = std.fmt.bufPrintSentinel(&detailed, "search.{s}", .{item[1]}, 0) catch unreachable;
        const check = c.gtk_check_button_new_with_mnemonic(tr(item[0]));
        c.gtk_actionable_set_action_name(cast(*c.GtkActionable, check), name.ptr);
        c.gtk_box_append(checks, check);
    }
    const popover = c.gtk_popover_new();
    c.gtk_popover_set_child(cast(*c.GtkPopover, popover), cast(*c.GtkWidget, box));
    const button = c.gtk_menu_button_new();
    c.gtk_menu_button_set_icon_name(cast(*c.GtkMenuButton, button), "view-more-symbolic");
    c.gtk_menu_button_set_popover(cast(*c.GtkMenuButton, button), popover);
    c.gtk_widget_add_css_class(button, "flat");
    c.gtk_widget_set_tooltip_text(button, tr("Search Options"));
    c.gtk_widget_set_valign(button, c.GTK_ALIGN_CENTER);
    c.gtk_box_append(bar, button);

    return .{
        .root = root,
        .entry = entry,
        .status = status,
        .options_box = box,
        .option_checks = cast(*c.GtkWidget, checks),
        .options = cast(*c.GActionMap, group),
    };
}

pub fn deinit(self: *HeaderSearch) void {
    c.g_object_unref(self.root);
}

pub fn setStatus(self: *const HeaderSearch, text: [*:0]const u8) void {
    c.gtk_label_set_text(self.status, text);
}

pub fn searchOptions(self: *const HeaderSearch) Search.Options {
    return .{
        .case_sensitive = self.option("case-sensitive"),
        .whole_words = self.option("whole-words"),
        .ignore_accents = self.option("ignore-accents"),
        .regex = self.option("regex"),
    };
}

pub fn setSearchOptions(self: *const HeaderSearch, options: Search.Options) void {
    const values = [_]struct { [*:0]const u8, bool }{
        .{ "case-sensitive", options.case_sensitive },
        .{ "whole-words", options.whole_words },
        .{ "ignore-accents", options.ignore_accents },
        .{ "regex", options.regex },
    };
    for (values) |v| {
        const act = c.g_action_map_lookup_action(self.options, v[0]) orelse continue;
        c.g_action_change_state(act, c.g_variant_new_boolean(@intFromBool(v[1])));
    }
}

fn option(self: *const HeaderSearch, name: [*:0]const u8) bool {
    const act = c.g_action_map_lookup_action(self.options, name) orelse return false;
    const state = c.g_action_get_state(act) orelse return false;
    defer c.g_variant_unref(state);
    return c.g_variant_get_boolean(state) != 0;
}
