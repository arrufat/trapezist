//! The floating button books (EPUB, MOBI, FB2…) have where PDFs have Annotate: a popover
//! that sets their text size and typeface. The settings are the same for every window,
//! so the popover reads them each time it opens.

const std = @import("std");
const c = @import("c");
const ui = @import("gtk_util.zig");
const settings = @import("settings.zig");

/// In the order of `settings.BookFont`
const family_names = [_][*:0]const u8{ "Original", "Serif", "Sans", "Mono" };

const SIZE_LABEL_KEY = "tpz-size-label";
const FAMILY_GROUP_KEY = "tpz-family-group";

pub fn create() *c.GtkWidget {
    const button = c.gtk_menu_button_new();
    const menu_button = ui.cast(*c.GtkMenuButton, button);
    c.gtk_menu_button_set_icon_name(menu_button, "font-select-symbolic");
    c.gtk_widget_set_tooltip_text(button, "Text Size and Typeface");
    c.gtk_widget_set_halign(button, c.GTK_ALIGN_END);
    c.gtk_widget_add_css_class(button, "circular");
    c.gtk_widget_add_css_class(button, "flat");
    c.gtk_widget_add_css_class(button, "tpz-floating");

    const box = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 12);
    for ([_]*const fn (?*c.GtkWidget, c_int) callconv(.c) void{
        c.gtk_widget_set_margin_top,  c.gtk_widget_set_margin_bottom,
        c.gtk_widget_set_margin_start, c.gtk_widget_set_margin_end,
    }) |set| set(box, 6);

    // Size: [−] 11 pt [+]
    const size_box = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 12);
    const size_title = c.gtk_label_new("Size");
    c.gtk_widget_set_hexpand(size_title, 1);
    c.gtk_label_set_xalign(ui.cast(*c.GtkLabel, size_title), 0.0);
    c.gtk_box_append(ui.cast(*c.GtkBox, size_box), size_title);
    const stepper = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 0);
    c.gtk_widget_add_css_class(stepper, "linked");
    const smaller = c.gtk_button_new_from_icon_name("list-remove-symbolic");
    c.gtk_widget_set_tooltip_text(smaller, "Smaller Text");
    const size_label = c.gtk_label_new("");
    c.gtk_label_set_width_chars(ui.cast(*c.GtkLabel, size_label), 6);
    c.gtk_widget_add_css_class(size_label, "numeric");
    const larger = c.gtk_button_new_from_icon_name("list-add-symbolic");
    c.gtk_widget_set_tooltip_text(larger, "Larger Text");
    c.gtk_box_append(ui.cast(*c.GtkBox, stepper), smaller);
    c.gtk_box_append(ui.cast(*c.GtkBox, stepper), size_label);
    c.gtk_box_append(ui.cast(*c.GtkBox, stepper), larger);
    c.gtk_box_append(ui.cast(*c.GtkBox, size_box), stepper);
    c.gtk_box_append(ui.cast(*c.GtkBox, box), size_box);

    // Typeface: Original | Serif | Sans | Mono
    const group = ui.cast(*c.AdwToggleGroup, c.adw_toggle_group_new());
    for (family_names) |name| {
        const t = c.adw_toggle_new();
        c.adw_toggle_set_label(t, name);
        c.adw_toggle_group_add(group, t);
    }
    c.gtk_box_append(ui.cast(*c.GtkBox, box), ui.cast(*c.GtkWidget, group));

    const popover = c.gtk_popover_new();
    c.gtk_popover_set_child(ui.cast(*c.GtkPopover, popover), box);
    c.gtk_menu_button_set_popover(menu_button, popover);
    // At the bottom of the window, the popover goes up
    c.gtk_menu_button_set_direction(menu_button, c.GTK_ARROW_UP);

    const obj = ui.cast(*c.GObject, button);
    c.g_object_set_data(obj, SIZE_LABEL_KEY, size_label);
    c.g_object_set_data(obj, FAMILY_GROUP_KEY, group);
    sync(button);

    ui.connect(popover, "show", &onPopoverShow, button);
    ui.connect(smaller, "clicked", &onSmaller, button);
    ui.connect(larger, "clicked", &onLarger, button);
    ui.connect(group, "notify::active", &onFamilyChanged, button);
    return button;
}

/// Show the settings in the popover
fn sync(button: *c.GtkWidget) void {
    const obj = ui.cast(*c.GObject, button);
    const label = ui.cast(*c.GtkLabel, c.g_object_get_data(obj, SIZE_LABEL_KEY).?);
    var buf: [16]u8 = undefined;
    const text = std.fmt.bufPrintSentinel(&buf, "{d} pt", .{settings.current.ebook_font_size}, 0) catch return;
    c.gtk_label_set_text(label, text.ptr);
    const group = ui.cast(*c.AdwToggleGroup, c.g_object_get_data(obj, FAMILY_GROUP_KEY).?);
    // Setting the same typeface changes nothing, so this lays nothing out again
    c.adw_toggle_group_set_active(group, @intFromEnum(settings.current.ebook_font_family));
}

fn onPopoverShow(_: *c.GtkPopover, data: ?*anyopaque) callconv(.c) void {
    sync(ui.cast(*c.GtkWidget, data.?));
}

fn stepSize(button: *c.GtkWidget, delta: i8) void {
    const size: i16 = @as(i16, settings.current.ebook_font_size) + delta;
    const clamped = std.math.clamp(size, settings.ebook_font_sizes.min, settings.ebook_font_sizes.max);
    settings.setBookFont(@intCast(clamped), settings.current.ebook_font_family);
    sync(button);
}

fn onSmaller(_: *c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    stepSize(ui.cast(*c.GtkWidget, data.?), -1);
}

fn onLarger(_: *c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    stepSize(ui.cast(*c.GtkWidget, data.?), 1);
}

fn onFamilyChanged(group: *c.AdwToggleGroup, _: ?*c.GParamSpec, _: ?*anyopaque) callconv(.c) void {
    const family = std.enums.fromInt(settings.BookFont, c.adw_toggle_group_get_active(group)) orelse return;
    settings.setBookFont(settings.current.ebook_font_size, family);
}
