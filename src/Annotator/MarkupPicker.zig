//! Two rows for the menu of selected text, as Papers has: how to mark it (highlight,
//! strike out, underline, squiggly line) and in which colour. Either marks the text at
//! once, the other taken from the last time; the menu stays open, and further choices
//! change that markup until it closes.
const std = @import("std");
const c = @import("c");
const ui = @import("../ui.zig");
const Document = @import("../Document.zig");
const Annotator = @import("../Annotator.zig");

/// The colours offered, as Papers offers them: yellow, orange, red, purple, blue, green
pub const colors = [_][3]f32{
    .{ 0.96, 0.83, 0.18 },
    .{ 0.96, 0.47, 0.0 },
    .{ 0.88, 0.11, 0.14 },
    .{ 0.75, 0.38, 0.85 },
    .{ 0.21, 0.52, 0.89 },
    .{ 0.2, 0.82, 0.48 },
};

/// Each way to mark text, in the order of `Document.Markup`: its name, icon in the toolbar
/// and sample in this menu
pub const kinds = std.enums.EnumArray(Document.Markup, struct { name: [*:0]const u8, icon: [*:0]const u8, sample: [*:0]const u8 }).init(.{
    .highlight = .{ .name = "Highlight", .icon = "marker-symbolic", .sample = "<span background='#f6d32d80'>Aa</span>" },
    .strike_out = .{ .name = "Strike Out", .icon = "format-text-strikethrough-symbolic", .sample = "<s>Aa</s>" },
    .underline = .{ .name = "Underline", .icon = "format-text-underline-symbolic", .sample = "<u>Aa</u>" },
    .squiggly = .{ .name = "Squiggly Underline", .icon = "tools-check-spelling-symbolic", .sample = "<span underline='error'>Aa</span>" },
});

const INDEX_KEY = "tpz-index";

/// The rows, marking the text selected in `annotator`'s window when clicked
pub fn create(annotator: *Annotator) *c.GtkWidget {
    const box = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 6);
    c.gtk_widget_set_margin_top(box, 2);
    c.gtk_widget_set_margin_bottom(box, 2);

    const kind_row = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 0);
    c.gtk_box_set_homogeneous(ui.cast(*c.GtkBox, kind_row), 1);
    for (kinds.values, 0..) |kind, i| {
        const label = c.gtk_label_new(null);
        c.gtk_label_set_markup(ui.cast(*c.GtkLabel, label), kind.sample);
        const btn = c.gtk_toggle_button_new();
        c.gtk_button_set_child(ui.cast(*c.GtkButton, btn), label);
        c.gtk_widget_add_css_class(btn, "flat");
        c.gtk_widget_set_tooltip_text(btn, kind.name);
        c.gtk_toggle_button_set_active(ui.cast(*c.GtkToggleButton, btn), @intFromBool(@backingInt(annotator.markup_kind) == i));
        c.g_object_set_data(ui.cast(*c.GObject, btn), INDEX_KEY, @ptrFromInt(i + 1));
        ui.connect(btn, "clicked", &onKindClicked, annotator);
        c.gtk_box_append(ui.cast(*c.GtkBox, kind_row), btn);
    }
    c.gtk_box_append(ui.cast(*c.GtkBox, box), kind_row);

    const swatches = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 0);
    c.gtk_box_set_homogeneous(ui.cast(*c.GtkBox, swatches), 1);
    for (0..colors.len) |i| {
        const dot = c.gtk_drawing_area_new();
        c.gtk_widget_set_size_request(dot, 24, 24);
        c.g_object_set_data(ui.cast(*c.GObject, dot), INDEX_KEY, @ptrFromInt(i + 1));
        c.gtk_drawing_area_set_draw_func(ui.cast(*c.GtkDrawingArea, dot), &drawSwatch, annotator, null);
        const btn = c.gtk_button_new();
        c.gtk_button_set_child(ui.cast(*c.GtkButton, btn), dot);
        c.gtk_widget_add_css_class(btn, "flat");
        c.gtk_widget_add_css_class(btn, "circular");
        c.g_object_set_data(ui.cast(*c.GObject, btn), INDEX_KEY, @ptrFromInt(i + 1));
        ui.connect(btn, "clicked", &onColorClicked, annotator);
        c.gtk_box_append(ui.cast(*c.GtkBox, swatches), btn);
    }
    c.gtk_box_append(ui.cast(*c.GtkBox, box), swatches);
    // Closed, the markup is done with: the next menu marks text anew
    ui.connect(box, "unmap", &onUnmap, annotator);
    return box;
}

fn onUnmap(_: *c.GtkWidget, data: ?*anyopaque) callconv(.c) void {
    ui.cast(*Annotator, data.?).endMenuMarkup();
}

fn indexOf(widget: anytype) usize {
    return @intFromPtr(c.g_object_get_data(ui.cast(*c.GObject, widget), INDEX_KEY)) - 1;
}

/// Mark the text, and show the choices now made in the rows `btn` is in
fn mark(btn: *c.GtkButton, annotator: *Annotator, kind: Document.Markup, rgb: [3]f32) void {
    annotator.markSelectionAs(kind, rgb);
    const row = c.gtk_widget_get_parent(ui.cast(*c.GtkWidget, btn)) orelse return;
    const rows = c.gtk_widget_get_parent(row) orelse return;
    const kind_row = c.gtk_widget_get_first_child(rows) orelse return;
    var child = c.gtk_widget_get_first_child(kind_row);
    while (child) |k| : (child = c.gtk_widget_get_next_sibling(k)) {
        c.gtk_toggle_button_set_active(ui.cast(*c.GtkToggleButton, k), @intFromBool(indexOf(k) == @backingInt(annotator.markup_kind)));
    }
    const swatches = c.gtk_widget_get_next_sibling(kind_row) orelse return;
    child = c.gtk_widget_get_first_child(swatches);
    while (child) |s| : (child = c.gtk_widget_get_next_sibling(s)) {
        if (c.gtk_button_get_child(ui.cast(*c.GtkButton, s))) |dot| c.gtk_widget_queue_draw(dot);
    }
}

fn onKindClicked(btn: *c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    const annotator = ui.cast(*Annotator, data.?);
    const kind: Document.Markup = @fromBackingInt(@intCast(indexOf(btn)));
    mark(btn, annotator, kind, annotator.highlightColor());
}

fn onColorClicked(btn: *c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    const annotator = ui.cast(*Annotator, data.?);
    mark(btn, annotator, annotator.markup_kind, colors[indexOf(btn)]);
}

fn drawSwatch(area: ?*c.GtkDrawingArea, cr: ?*c.cairo_t, w: c_int, h: c_int, data: ?*anyopaque) callconv(.c) void {
    const annotator = ui.cast(*Annotator, data.?);
    const dot = ui.cast(*c.GtkWidget, area.?);
    const color = colors[indexOf(dot)];
    const cx = @as(f64, @floatFromInt(w)) / 2.0;
    const cy = @as(f64, @floatFromInt(h)) / 2.0;
    const r = @min(cx, cy);
    c.cairo_set_source_rgb(cr, color[0], color[1], color[2]);
    // The current colour is ringed, as in Papers
    const current = std.meta.eql(color, annotator.highlightColor());
    c.cairo_arc(cr, cx, cy, if (current) r - 5.0 else r - 1.0, 0, 2 * std.math.pi);
    c.cairo_fill(cr);
    if (current) {
        c.cairo_set_line_width(cr, 2.0);
        c.cairo_arc(cr, cx, cy, r - 1.5, 0, 2 * std.math.pi);
        c.cairo_stroke(cr);
    }
}
