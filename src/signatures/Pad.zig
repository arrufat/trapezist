//! A pad to draw a signature on with the mouse, pen or finger, saved as a new signature: a
//! PNG of the ink alone, at three times the pad's size for sharp printing.
const Pad = @This();

const std = @import("std");
const c = @import("c");
const ui = @import("../ui.zig");
const signatures = @import("../signatures.zig");

const Point = struct { x: f64, y: f64 };

const WIDTH = 480;
const HEIGHT = 200;
const LINE_WIDTH = 2.5;
/// The saved picture's pixels per pad pixel
const SCALE = 3.0;

allocator: std.mem.Allocator,
dialog: *c.AdwDialog,
area: *c.GtkWidget,
save_btn: *c.GtkWidget,
points: std.ArrayList(Point) = .empty,
/// Where each stroke starts in `points`
strokes: std.ArrayList(usize) = .empty,
/// Where the drag began, which its updates are offsets from
origin: Point = .{ .x = 0, .y = 0 },
target: *anyopaque,
saved: *const fn (*anyopaque) void,

/// Show the pad over `parent`; saving closes it and calls `onSaved`
pub fn show(
    allocator: std.mem.Allocator,
    parent: *c.GtkWidget,
    comptime T: type,
    target: *T,
    comptime onSaved: fn (*T) void,
) void {
    const Saved = struct {
        fn call(t: *anyopaque) void {
            onSaved(ui.cast(*T, t));
        }
    };
    const self = allocator.create(Pad) catch return;

    const area = c.gtk_drawing_area_new();
    c.gtk_widget_set_size_request(area, WIDTH, HEIGHT);
    c.gtk_widget_add_css_class(area, "tpz-signature-pad");
    c.gtk_widget_set_cursor_from_name(area, "crosshair");
    c.gtk_drawing_area_set_draw_func(ui.cast(*c.GtkDrawingArea, area), &onDraw, self, null);
    const drag = c.gtk_gesture_drag_new();
    ui.connect(drag, "drag-begin", &onDragBegin, self);
    ui.connect(drag, "drag-update", &onDragUpdate, self);
    c.gtk_widget_add_controller(area, ui.cast(*c.GtkEventController, drag));

    const hint = c.gtk_label_new("Sign above");
    c.gtk_widget_add_css_class(hint, "dim-label");
    const clear = c.gtk_button_new_with_mnemonic("C_lear");
    c.gtk_widget_set_halign(clear, c.GTK_ALIGN_END);
    const below = c.gtk_center_box_new();
    c.gtk_center_box_set_center_widget(ui.cast(*c.GtkCenterBox, below), hint);
    c.gtk_center_box_set_end_widget(ui.cast(*c.GtkCenterBox, below), clear);
    const box = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 12);
    for ([_]*c.GtkWidget{ area, below }) |child| c.gtk_box_append(ui.cast(*c.GtkBox, box), child);
    c.gtk_widget_set_margin_start(box, 18);
    c.gtk_widget_set_margin_end(box, 18);
    c.gtk_widget_set_margin_top(box, 6);
    c.gtk_widget_set_margin_bottom(box, 18);

    const header = c.adw_header_bar_new();
    const hb = ui.cast(*c.AdwHeaderBar, header);
    c.adw_header_bar_set_show_start_title_buttons(hb, 0);
    c.adw_header_bar_set_show_end_title_buttons(hb, 0);
    const cancel = c.gtk_button_new_with_mnemonic("_Cancel");
    c.adw_header_bar_pack_start(hb, cancel);
    const save = c.gtk_button_new_with_mnemonic("_Save");
    c.gtk_widget_add_css_class(save, "suggested-action");
    c.gtk_widget_set_sensitive(save, 0);
    c.adw_header_bar_pack_end(hb, save);

    const toolbar = c.adw_toolbar_view_new();
    c.adw_toolbar_view_add_top_bar(ui.cast(*c.AdwToolbarView, toolbar), header);
    c.adw_toolbar_view_set_content(ui.cast(*c.AdwToolbarView, toolbar), box);
    const dialog = ui.cast(*c.AdwDialog, c.adw_dialog_new());
    c.adw_dialog_set_title(dialog, "Draw Signature");
    c.adw_dialog_set_child(dialog, toolbar);

    self.* = .{
        .allocator = allocator,
        .dialog = dialog,
        .area = area,
        .save_btn = save,
        .target = target,
        .saved = &Saved.call,
    };
    ui.connect(clear, "clicked", &onClear, self);
    ui.connect(cancel, "clicked", &onCancel, self);
    ui.connect(save, "clicked", &onSave, self);
    ui.connect(dialog, "closed", &onClosed, self);
    c.adw_dialog_present(dialog, parent);
}

fn onDragBegin(_: *c.GtkGestureDrag, x: f64, y: f64, data: ?*anyopaque) callconv(.c) void {
    const self = ui.cast(*Pad, data.?);
    self.origin = .{ .x = x, .y = y };
    self.strokes.append(self.allocator, self.points.items.len) catch return;
    self.points.append(self.allocator, self.origin) catch return;
    c.gtk_widget_set_sensitive(self.save_btn, 1);
    c.gtk_widget_queue_draw(self.area);
}

fn onDragUpdate(_: *c.GtkGestureDrag, dx: f64, dy: f64, data: ?*anyopaque) callconv(.c) void {
    const self = ui.cast(*Pad, data.?);
    self.points.append(self.allocator, .{ .x = self.origin.x + dx, .y = self.origin.y + dy }) catch return;
    c.gtk_widget_queue_draw(self.area);
}

fn onClear(_: *c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    const self = ui.cast(*Pad, data.?);
    self.points.clearRetainingCapacity();
    self.strokes.clearRetainingCapacity();
    c.gtk_widget_set_sensitive(self.save_btn, 0);
    c.gtk_widget_queue_draw(self.area);
}

fn onCancel(_: *c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    _ = c.adw_dialog_close(ui.cast(*Pad, data.?).dialog);
}

fn onSave(_: *c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    const self = ui.cast(*Pad, data.?);
    if (!self.write()) return;
    const target = self.target;
    const saved = self.saved;
    // Closing frees the pad
    _ = c.adw_dialog_close(self.dialog);
    saved(target);
}

fn onClosed(_: *c.AdwDialog, data: ?*anyopaque) callconv(.c) void {
    const self = ui.cast(*Pad, data.?);
    self.points.deinit(self.allocator);
    self.strokes.deinit(self.allocator);
    self.allocator.destroy(self);
}

fn onDraw(_: ?*c.GtkDrawingArea, cr: ?*c.cairo_t, _: c_int, _: c_int, data: ?*anyopaque) callconv(.c) void {
    const self = ui.cast(*Pad, data.?);
    // Black on the white pad, as it will be on paper
    c.cairo_set_source_rgb(cr, 0, 0, 0);
    self.stroke(cr.?);
}

/// Stroke the ink: each stroke a curve through the midpoints of its points, which smooths
/// the corners between pointer events
fn stroke(self: *const Pad, cr: *c.cairo_t) void {
    c.cairo_set_line_width(cr, LINE_WIDTH);
    c.cairo_set_line_cap(cr, c.CAIRO_LINE_CAP_ROUND);
    c.cairo_set_line_join(cr, c.CAIRO_LINE_JOIN_ROUND);
    for (self.strokes.items, 0..) |start, i| {
        const end = if (i + 1 < self.strokes.items.len) self.strokes.items[i + 1] else self.points.items.len;
        const pts = self.points.items[start..end];
        c.cairo_move_to(cr, pts[0].x, pts[0].y);
        // A tap leaves a dot: a round cap on a line of no length
        if (pts.len == 1) c.cairo_line_to(cr, pts[0].x, pts[0].y);
        var from = pts[0];
        if (pts.len > 2) for (pts[1 .. pts.len - 1], pts[2..]) |p, next| {
            const mid: Point = .{ .x = (p.x + next.x) / 2, .y = (p.y + next.y) / 2 };
            // The quadratic curve from `from` to `mid` about `p`, as cubic
            c.cairo_curve_to(
                cr,
                from.x + 2.0 / 3.0 * (p.x - from.x),
                from.y + 2.0 / 3.0 * (p.y - from.y),
                mid.x + 2.0 / 3.0 * (p.x - mid.x),
                mid.y + 2.0 / 3.0 * (p.y - mid.y),
                mid.x,
                mid.y,
            );
            from = mid;
        };
        if (pts.len > 1) c.cairo_line_to(cr, pts[pts.len - 1].x, pts[pts.len - 1].y);
        c.cairo_stroke(cr);
    }
}

/// Write the ink, cut to its bounds, as a new signature
fn write(self: *const Pad) bool {
    if (self.points.items.len == 0) return false;
    var x0: f64 = std.math.inf(f64);
    var y0: f64 = std.math.inf(f64);
    var x1: f64 = -std.math.inf(f64);
    var y1: f64 = -std.math.inf(f64);
    for (self.points.items) |p| {
        x0 = @min(x0, p.x);
        y0 = @min(y0, p.y);
        x1 = @max(x1, p.x);
        y1 = @max(y1, p.y);
    }
    const pad = LINE_WIDTH;
    x0 -= pad;
    y0 -= pad;
    const w: c_int = @intFromFloat(@ceil((x1 + pad - x0) * SCALE));
    const h: c_int = @intFromFloat(@ceil((y1 + pad - y0) * SCALE));

    const surface = c.cairo_image_surface_create(c.CAIRO_FORMAT_ARGB32, w, h) orelse return false;
    defer c.cairo_surface_destroy(surface);
    const cr = c.cairo_create(surface) orelse return false;
    defer c.cairo_destroy(cr);
    c.cairo_scale(cr, SCALE, SCALE);
    c.cairo_translate(cr, -x0, -y0);
    c.cairo_set_source_rgb(cr, 0, 0, 0);
    self.stroke(cr);
    c.cairo_surface_flush(surface);

    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = signatures.newPath(&buf) orelse return false;
    return c.cairo_surface_write_to_png(surface, path.ptr) == c.CAIRO_STATUS_SUCCESS;
}
