//! A preview beside a tool dialog's settings, filling most of the window

const std = @import("std");
const c = @import("c");
const ui = @import("../ui.zig");
const i18n = @import("../i18n.zig");
const tr = i18n.tr;
const tools = @import("../tools.zig");

/// Most of the window, for a larger preview; narrow windows stack it, as `besideSettings` sets
pub fn fitToWindow(d: tools.Dialog, parent: *c.GtkWidget) void {
    const w = c.gtk_widget_get_width(parent);
    const h = c.gtk_widget_get_height(parent);
    if (w <= 0 or h <= 0) return;
    c.adw_dialog_set_content_width(d.dialog, std.math.clamp(@divTrunc(w * 85, 100), 360, 1400));
    c.adw_dialog_set_content_height(d.dialog, std.math.clamp(@divTrunc(h * 85, 100), 400, 1100));
}

pub const Preview = struct {
    area: *c.GtkWidget,
    slider: *c.GtkWidget,
    /// The shown page's file, when there are several
    name: *c.GtkWidget,
    prev: *c.GtkWidget,
    next: *c.GtkWidget,
    label: *c.GtkWidget,
};

/// A page as it will look, left of the settings; above them in a narrow window. Back and
/// forward step through the pages, and a slider, shown by the caller, moves through many.
pub fn besideSettings(d: tools.Dialog) Preview {
    const toolbar = ui.cast(*c.AdwToolbarView, c.adw_dialog_get_child(d.dialog));
    const page = ui.cast(*c.GtkWidget, d.page);
    _ = c.g_object_ref(page);
    defer c.g_object_unref(page);
    c.adw_toolbar_view_set_content(toolbar, null);

    const preview = c.gtk_drawing_area_new();
    const area = ui.cast(*c.GtkDrawingArea, preview);
    c.gtk_drawing_area_set_content_width(area, 300);
    c.gtk_drawing_area_set_content_height(area, 220);
    c.gtk_widget_set_vexpand(preview, 1);

    // Through the chosen pages, by their place among them
    const slider = c.gtk_scale_new_with_range(c.GTK_ORIENTATION_HORIZONTAL, 0, 1, 1);
    c.gtk_scale_set_draw_value(ui.cast(*c.GtkScale, slider), 0);
    c.gtk_range_set_round_digits(ui.cast(*c.GtkRange, slider), 0);
    c.gtk_widget_set_tooltip_text(slider, tr("Previewed Page"));

    const name = c.gtk_label_new(null);
    c.gtk_label_set_ellipsize(ui.cast(*c.GtkLabel, name), c.PANGO_ELLIPSIZE_MIDDLE);
    c.gtk_widget_add_css_class(name, "dim-label");
    c.gtk_widget_set_visible(name, 0);

    const nav = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 6);
    c.gtk_widget_set_halign(nav, c.GTK_ALIGN_CENTER);
    const prev = ui.iconButton("go-previous-symbolic", tr("Previous Page"), &.{ "flat", "circular" });
    const label = c.gtk_label_new(null);
    c.gtk_widget_add_css_class(label, "numeric");
    c.gtk_widget_set_size_request(label, 80, -1);
    const next = ui.iconButton("go-next-symbolic", tr("Next Page"), &.{ "flat", "circular" });
    c.gtk_box_append(ui.cast(*c.GtkBox, nav), prev);
    c.gtk_box_append(ui.cast(*c.GtkBox, nav), label);
    c.gtk_box_append(ui.cast(*c.GtkBox, nav), next);

    const column = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 6);
    c.gtk_widget_set_margin_start(column, 12);
    c.gtk_widget_set_margin_top(column, 12);
    c.gtk_widget_set_margin_bottom(column, 12);
    c.gtk_box_append(ui.cast(*c.GtkBox, column), preview);
    c.gtk_box_append(ui.cast(*c.GtkBox, column), slider);
    c.gtk_box_append(ui.cast(*c.GtkBox, column), name);
    c.gtk_box_append(ui.cast(*c.GtkBox, column), nav);

    // Halves, so the preview grows with the dialog
    const box = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 0);
    c.gtk_box_set_homogeneous(ui.cast(*c.GtkBox, box), 1);
    c.gtk_widget_set_hexpand(column, 1);
    c.gtk_box_append(ui.cast(*c.GtkBox, box), column);
    c.gtk_widget_set_hexpand(page, 1);
    c.gtk_box_append(ui.cast(*c.GtkBox, box), page);
    c.adw_toolbar_view_set_content(toolbar, box);
    // The dialog's own width, not its content's, so it narrows with the window and
    // the breakpoint below can tell
    const wide: c_int = 800;
    c.gtk_widget_set_size_request(ui.cast(*c.GtkWidget, toolbar), 360, -1);
    // The breakpoint below needs one
    c.gtk_widget_set_size_request(ui.cast(*c.GtkWidget, d.dialog), 360, 400);
    c.adw_dialog_set_follows_content_size(d.dialog, 0);
    c.adw_dialog_set_content_width(d.dialog, wide);

    // Narrow: stacked
    const bp = c.adw_breakpoint_new(c.adw_breakpoint_condition_new_length(c.ADW_BREAKPOINT_CONDITION_MAX_WIDTH, 640, c.ADW_LENGTH_UNIT_SP));
    var vertical = std.mem.zeroes(c.GValue);
    _ = c.g_value_init(&vertical, c.gtk_orientation_get_type());
    defer c.g_value_unset(&vertical);
    c.g_value_set_enum(&vertical, c.GTK_ORIENTATION_VERTICAL);
    c.adw_breakpoint_add_setter(bp, ui.cast(*c.GObject, box), "orientation", &vertical);
    var margin = std.mem.zeroes(c.GValue);
    _ = c.g_value_init(&margin, c.G_TYPE_INT);
    defer c.g_value_unset(&margin);
    c.g_value_set_int(&margin, 12);
    c.adw_breakpoint_add_setter(bp, ui.cast(*c.GObject, column), "margin-end", &margin);
    c.adw_dialog_add_breakpoint(d.dialog, bp);
    return .{ .area = preview, .slider = slider, .name = name, .prev = prev, .next = next, .label = label };
}
