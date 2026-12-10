//! Markup kind and colour rows for the selected-text menu. Either marks the text at once;
//! further choices change that markup until the menu closes.
const std = @import("std");
const c = @import("c");
const ui = @import("../ui.zig");
const i18n = @import("../i18n.zig");
const tr = i18n.tr;
const Document = @import("core").Document;
const Annotator = @import("../Annotator.zig");

/// Yellow, orange, red, purple, blue, green, as in Papers
pub const colors = [_][3]f32{
    .{ 0.96, 0.83, 0.18 },
    .{ 0.96, 0.47, 0.0 },
    .{ 0.88, 0.11, 0.14 },
    .{ 0.75, 0.38, 0.85 },
    .{ 0.21, 0.52, 0.89 },
    .{ 0.2, 0.82, 0.48 },
};

/// Name (marked with `i18n.mark`, translate where shown), toolbar icon and menu sample of each markup kind
pub const kinds = std.enums.EnumArray(Document.Markup, struct { name: [*:0]const u8, icon: [*:0]const u8, sample: [*:0]const u8 }).init(.{
    .highlight = .{ .name = i18n.mark("Highlight"), .icon = "marker-symbolic", .sample = "<span background='#f6d32d80'>Aa</span>" },
    .strike_out = .{ .name = i18n.mark("Strikeout"), .icon = "format-text-strikethrough-symbolic", .sample = "<s>Aa</s>" },
    .underline = .{ .name = i18n.mark("Underline"), .icon = "format-text-underline-symbolic", .sample = "<u>Aa</u>" },
    .squiggly = .{ .name = i18n.mark("Squiggly Underline"), .icon = "tools-check-spelling-symbolic", .sample = "<span underline='error'>Aa</span>" },
});

/// The rows' buttons, freed with the box
const Rows = struct {
    annotator: *Annotator,
    kinds: [kinds.values.len]*c.GtkWidget = undefined,
    swatches: [colors.len]*c.GtkWidget = undefined,

    fn destroy(data: ?*anyopaque) callconv(.c) void {
        std.heap.c_allocator.destroy(ui.cast(*Rows, data.?));
    }

    /// Mark the text and update both rows
    fn mark(self: *Rows, kind: Document.Markup, rgb: [3]f32) void {
        self.annotator.markSelectionAs(kind, rgb);
        for (self.kinds, 0..) |k, i| {
            c.gtk_toggle_button_set_active(ui.cast(*c.GtkToggleButton, k), @intFromBool(i == @backingInt(self.annotator.markup_kind)));
        }
        for (self.swatches) |s| c.gtk_widget_queue_draw(s);
    }
};

pub fn create(annotator: *Annotator) ?*c.GtkWidget {
    const rows = std.heap.c_allocator.create(Rows) catch return null;
    rows.* = .{ .annotator = annotator };
    const box = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 6);
    c.g_object_set_data_full(ui.cast(*c.GObject, box), "tpz-markup-rows", rows, &Rows.destroy);
    c.gtk_widget_set_margin_top(box, 2);
    c.gtk_widget_set_margin_bottom(box, 2);

    const kind_row = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 0);
    c.gtk_box_set_homogeneous(ui.cast(*c.GtkBox, kind_row), 1);
    for (kinds.values, &rows.kinds, 0..) |kind, *slot, i| {
        const label = c.gtk_label_new(null);
        c.gtk_label_set_markup(ui.cast(*c.GtkLabel, label), kind.sample);
        const btn = c.gtk_toggle_button_new();
        c.gtk_button_set_child(ui.cast(*c.GtkButton, btn), label);
        c.gtk_widget_add_css_class(btn, "flat");
        c.gtk_widget_set_tooltip_text(btn, tr(kind.name));
        c.gtk_toggle_button_set_active(ui.cast(*c.GtkToggleButton, btn), @intFromBool(@backingInt(annotator.markup_kind) == i));
        ui.connect(btn, "clicked", &onKindClicked, rows);
        c.gtk_box_append(ui.cast(*c.GtkBox, kind_row), btn);
        slot.* = btn;
    }
    c.gtk_box_append(ui.cast(*c.GtkBox, box), kind_row);

    const swatches = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 0);
    c.gtk_box_set_homogeneous(ui.cast(*c.GtkBox, swatches), 1);
    for (&rows.swatches) |*slot| {
        const dot = swatch(24);
        c.gtk_drawing_area_set_draw_func(ui.cast(*c.GtkDrawingArea, dot), &drawSwatch, rows, null);
        const btn = c.gtk_widget_get_parent(dot);
        ui.connect(btn, "clicked", &onColorClicked, rows);
        c.gtk_box_append(ui.cast(*c.GtkBox, swatches), btn);
        slot.* = dot;
    }
    c.gtk_box_append(ui.cast(*c.GtkBox, box), swatches);
    // Once closed, the next menu adds a new markup
    ui.connect(box, "unmap", &onUnmap, annotator);
    return box;
}

fn onUnmap(_: *c.GtkWidget, data: ?*anyopaque) callconv(.c) void {
    ui.cast(*Annotator, data.?).endMenuMarkup();
}

fn onKindClicked(btn: *c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    const rows = ui.cast(*Rows, data.?);
    const i = std.mem.findScalar(*c.GtkWidget, &rows.kinds, ui.cast(*c.GtkWidget, btn)) orelse return;
    rows.mark(@fromBackingInt(@intCast(i)), rows.annotator.highlightColor());
}

fn onColorClicked(btn: *c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    const rows = ui.cast(*Rows, data.?);
    const dot = c.gtk_button_get_child(btn) orelse return;
    const i = std.mem.findScalar(*c.GtkWidget, &rows.swatches, dot) orelse return;
    rows.mark(rows.annotator.markup_kind, colors[i]);
}

fn drawSwatch(area: ?*c.GtkDrawingArea, cr: ?*c.cairo_t, w: c_int, h: c_int, data: ?*anyopaque) callconv(.c) void {
    const rows = ui.cast(*Rows, data.?);
    const i = std.mem.findScalar(*c.GtkWidget, &rows.swatches, ui.cast(*c.GtkWidget, area.?)) orelse return;
    drawDot(area.?, cr, w, h, colors[i], std.meta.eql(colors[i], rows.annotator.highlightColor()));
}

/// A round flat button around a `size` drawing area, which it returns for a draw func
/// calling `drawDot`
pub fn swatch(size: c_int) *c.GtkWidget {
    const dot = c.gtk_drawing_area_new();
    c.gtk_widget_set_size_request(dot, size, size);
    const btn = c.gtk_button_new();
    c.gtk_button_set_child(ui.cast(*c.GtkButton, btn), dot);
    c.gtk_widget_add_css_class(btn, "flat");
    c.gtk_widget_add_css_class(btn, "circular");
    return dot;
}

/// A dot of `rgb` filling the area, ringed when it is the current colour, as in Papers
pub fn drawDot(area: *c.GtkDrawingArea, cr: ?*c.cairo_t, w: c_int, h: c_int, rgb: [3]f32, current: bool) void {
    const cx = @as(f64, @floatFromInt(w)) / 2.0;
    const cy = @as(f64, @floatFromInt(h)) / 2.0;
    const r = @min(cx, cy);
    c.cairo_set_source_rgb(cr, rgb[0], rgb[1], rgb[2]);
    c.cairo_arc(cr, cx, cy, if (current) r - 5.0 else r - 1.0, 0, 2 * std.math.pi);
    c.cairo_fill_preserve(cr);
    // Dark colours show on a dark background by their edge
    c.cairo_set_source_rgba(cr, 0.5, 0.5, 0.5, 0.6);
    c.cairo_set_line_width(cr, 1.0);
    c.cairo_stroke(cr);
    if (current) {
        // In the text colour, as the selection ring
        var fg: c.GdkRGBA = undefined;
        c.gtk_widget_get_color(ui.cast(*c.GtkWidget, area), &fg);
        c.cairo_set_source_rgba(cr, fg.red, fg.green, fg.blue, fg.alpha);
        c.cairo_set_line_width(cr, 2.0);
        c.cairo_arc(cr, cx, cy, r - 1.5, 0, 2 * std.math.pi);
        c.cairo_stroke(cr);
    }
}
