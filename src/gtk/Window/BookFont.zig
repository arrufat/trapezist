//! Text size, typeface and publisher styles for books, in the document menu. Settings are
//! shared by all windows, so the controls re-read them whenever the menu opens

const std = @import("std");
const c = @import("c");
const ui = @import("../ui.zig");
const i18n = @import("../i18n.zig");
const tr = i18n.tr;
const settings = @import("../settings.zig");

/// In the order of `settings.BookFont`
const family_names = [_][*:0]const u8{ i18n.mark("Original"), i18n.mark("Serif"), i18n.mark("Sans"), i18n.mark("Mono") };

const SIZE_LABEL_KEY = "tpz-size-label";
const FAMILY_GROUP_KEY = "tpz-family-group";
const STYLES_SWITCH_KEY = "tpz-styles-switch";

pub fn create() *c.GtkWidget {
    const box = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 12);
    for ([_]*const fn (?*c.GtkWidget, c_int) callconv(.c) void{
        c.gtk_widget_set_margin_top,   c.gtk_widget_set_margin_bottom,
        c.gtk_widget_set_margin_start, c.gtk_widget_set_margin_end,
    }) |set| set(box, 6);

    // Size: [−] 11 pt [+]
    const size_box = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 12);
    const size_title = c.gtk_label_new(tr("Size"));
    c.gtk_widget_set_hexpand(size_title, 1);
    c.gtk_label_set_xalign(ui.cast(*c.GtkLabel, size_title), 0.0);
    c.gtk_box_append(ui.cast(*c.GtkBox, size_box), size_title);
    const stepper = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 0);
    c.gtk_widget_add_css_class(stepper, "linked");
    const smaller = ui.iconButton("list-remove-symbolic", tr("Smaller Text"), &.{});
    // Clicking the size resets it, as in GNOME Text Editor's zoom
    const size_label = c.gtk_label_new("");
    c.gtk_label_set_width_chars(ui.cast(*c.GtkLabel, size_label), 6);
    c.gtk_widget_add_css_class(size_label, "numeric");
    const reset = c.gtk_button_new();
    c.gtk_button_set_child(ui.cast(*c.GtkButton, reset), size_label);
    c.gtk_widget_set_tooltip_text(reset, tr("Reset Text Size"));
    const larger = ui.iconButton("list-add-symbolic", tr("Larger Text"), &.{});
    c.gtk_box_append(ui.cast(*c.GtkBox, stepper), smaller);
    c.gtk_box_append(ui.cast(*c.GtkBox, stepper), reset);
    c.gtk_box_append(ui.cast(*c.GtkBox, stepper), larger);
    c.gtk_box_append(ui.cast(*c.GtkBox, size_box), stepper);
    c.gtk_box_append(ui.cast(*c.GtkBox, box), size_box);

    // Typeface: Original | Serif | Sans | Mono
    const group = ui.cast(*c.AdwToggleGroup, c.adw_toggle_group_new());
    for (family_names) |name| {
        const t = c.adw_toggle_new();
        c.adw_toggle_set_label(t, tr(name));
        c.adw_toggle_group_add(group, t);
    }
    c.gtk_box_append(ui.cast(*c.GtkBox, box), ui.cast(*c.GtkWidget, group));

    // Publisher Styles: the book's own margins, colors, indents and fonts
    const styles_box = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 12);
    const styles_title = c.gtk_label_new_with_mnemonic(tr("_Publisher Styles"));
    c.gtk_widget_set_hexpand(styles_title, 1);
    c.gtk_label_set_xalign(ui.cast(*c.GtkLabel, styles_title), 0.0);
    c.gtk_box_append(ui.cast(*c.GtkBox, styles_box), styles_title);
    const styles = c.gtk_switch_new();
    c.gtk_widget_set_valign(styles, c.GTK_ALIGN_CENTER);
    c.gtk_widget_set_tooltip_text(styles, tr("Use the Book's Own Styles"));
    c.gtk_label_set_mnemonic_widget(ui.cast(*c.GtkLabel, styles_title), styles);
    c.gtk_box_append(ui.cast(*c.GtkBox, styles_box), styles);
    c.gtk_box_append(ui.cast(*c.GtkBox, box), styles_box);

    const obj = ui.cast(*c.GObject, box);
    c.g_object_set_data(obj, SIZE_LABEL_KEY, size_label);
    c.g_object_set_data(obj, FAMILY_GROUP_KEY, group);
    c.g_object_set_data(obj, STYLES_SWITCH_KEY, styles);
    sync(box);

    ui.connect(box, "map", &onMap, null);
    ui.connect(smaller, "clicked", &onSmaller, box);
    ui.connect(larger, "clicked", &onLarger, box);
    ui.connect(reset, "clicked", &onReset, box);
    ui.connect(group, "notify::active", &onFamilyChanged, null);
    ui.connect(styles, "notify::active", &onStylesChanged, null);
    return box;
}

fn sync(box: *c.GtkWidget) void {
    const obj = ui.cast(*c.GObject, box);
    const label = ui.cast(*c.GtkLabel, c.g_object_get_data(obj, SIZE_LABEL_KEY).?);
    var buf: [32]u8 = undefined;
    // Translators: the books' text size in points
    const text = i18n.print(&buf, tr("%d pt"), .{@as(c_int, settings.current.ebook_font_size)});

    c.gtk_label_set_text(label, text.ptr);
    const group = ui.cast(*c.AdwToggleGroup, c.g_object_get_data(obj, FAMILY_GROUP_KEY).?);
    // Setting the same typeface is a no-op, so this causes no relayout
    c.adw_toggle_group_set_active(group, @backingInt(settings.current.ebook_font_family));
    const styles = ui.cast(*c.GtkSwitch, c.g_object_get_data(obj, STYLES_SWITCH_KEY).?);
    c.gtk_switch_set_active(styles, @intFromBool(settings.current.ebook_publisher_styles));
}

fn onMap(box: *c.GtkWidget, _: ?*anyopaque) callconv(.c) void {
    sync(box);
}

fn stepSize(box: *c.GtkWidget, delta: i8) void {
    const size: i16 = @as(i16, settings.current.ebook_font_size) + delta;
    const clamped = std.math.clamp(size, settings.ebook_font_sizes.min, settings.ebook_font_sizes.max);
    settings.setBookFont(@intCast(clamped), settings.current.ebook_font_family);
    sync(box);
}

fn onSmaller(_: *c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    stepSize(ui.cast(*c.GtkWidget, data.?), -1);
}

fn onLarger(_: *c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    stepSize(ui.cast(*c.GtkWidget, data.?), 1);
}

fn onReset(_: *c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    const default = (settings.Settings{}).ebook_font_size;
    settings.setBookFont(default, settings.current.ebook_font_family);
    sync(ui.cast(*c.GtkWidget, data.?));
}

fn onFamilyChanged(group: *c.AdwToggleGroup, _: ?*c.GParamSpec, _: ?*anyopaque) callconv(.c) void {
    const family = std.enums.fromInt(settings.BookFont, c.adw_toggle_group_get_active(group)) orelse return;
    settings.setBookFont(settings.current.ebook_font_size, family);
}

fn onStylesChanged(sw: *c.GtkSwitch, _: ?*c.GParamSpec, _: ?*anyopaque) callconv(.c) void {
    settings.setPublisherStyles(c.gtk_switch_get_active(sw) != 0);
}
