//! Header-bar progress menu button and task popover.
const Progress = @This();

const std = @import("std");
const c = @import("c");
const ui = @import("../ui.zig");
const i18n = @import("../i18n.zig");
const tr = i18n.tr;

/// Discrete task progress counts.
pub const Steps = struct { done: usize, total: usize };

const Task = struct {
    owner: *anyopaque,
    on_stop: ?*const fn (*anyopaque) void,
    row: *c.GtkWidget,
    title: *c.GtkLabel,
    bar: *c.GtkProgressBar,
    spinner: *c.GtkWidget,
    done: ?f64 = null,
};

const max_tasks = 8;

button: *c.GtkMenuButton,
pie: *c.GtkWidget,
spinner: *c.GtkWidget,
list: *c.GtkBox,
tasks: [max_tasks]?Task = @splat(null),
detached: bool = false,

/// Create the progress button, initially hidden.
pub fn create() Progress {
    const pie = c.gtk_drawing_area_new();
    c.gtk_widget_set_size_request(pie, 16, 16);
    c.gtk_widget_set_valign(pie, c.GTK_ALIGN_CENTER);
    const spinner = c.adw_spinner_new();
    c.gtk_widget_set_size_request(spinner, 16, 16);
    const icons = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 0);
    c.gtk_box_append(ui.cast(*c.GtkBox, icons), pie);
    c.gtk_box_append(ui.cast(*c.GtkBox, icons), spinner);

    const list = ui.cast(*c.GtkBox, c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 12));
    c.gtk_widget_set_size_request(ui.cast(*c.GtkWidget, list), 220, -1);
    const popover = c.gtk_popover_new();
    c.gtk_popover_set_child(ui.cast(*c.GtkPopover, popover), ui.cast(*c.GtkWidget, list));

    const button = ui.cast(*c.GtkMenuButton, c.gtk_menu_button_new());
    c.gtk_menu_button_set_child(button, icons);
    c.gtk_menu_button_set_popover(button, popover);
    c.gtk_widget_set_tooltip_text(ui.cast(*c.GtkWidget, button), tr("Work in Progress"));
    c.gtk_widget_set_visible(ui.cast(*c.GtkWidget, button), 0);
    return .{ .button = button, .pie = pie, .spinner = spinner, .list = list };
}

pub fn widget(self: *const Progress) *c.GtkWidget {
    return ui.cast(*c.GtkWidget, self.button);
}

/// Bind draw callbacks once `self` is at its permanent address.
pub fn connect(self: *Progress) void {
    c.gtk_drawing_area_set_draw_func(ui.cast(*c.GtkDrawingArea, self.pie), &drawPie, self, null);
}

/// Detach before window teardown so subsequent `hide` calls do not touch disposed widgets.
pub fn deinit(self: *Progress) void {
    self.detached = true;
    self.tasks = @splat(null);
}

/// Register a task keyed by `owner`; shows a Stop button when `on_stop` is non-null.
pub fn show(self: *Progress, owner: *anyopaque, title: [*:0]const u8, on_stop: ?*const fn (*anyopaque) void) void {
    if (self.detached) return;
    self.hide(owner);
    const slot = for (&self.tasks) |*t| {
        if (t.* == null) break t;
    } else return;

    const label = ui.cast(*c.GtkLabel, c.gtk_label_new(title));
    c.gtk_label_set_xalign(label, 0);
    c.gtk_label_set_ellipsize(label, c.PANGO_ELLIPSIZE_END);
    c.gtk_widget_set_hexpand(ui.cast(*c.GtkWidget, label), 1);
    const spinner = c.adw_spinner_new();
    c.gtk_widget_set_size_request(spinner, 16, 16);
    const head = ui.cast(*c.GtkBox, c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 6));
    c.gtk_box_append(head, ui.cast(*c.GtkWidget, label));
    c.gtk_box_append(head, spinner);

    const bar = ui.cast(*c.GtkProgressBar, c.gtk_progress_bar_new());
    c.gtk_widget_set_visible(ui.cast(*c.GtkWidget, bar), 0);
    const body = ui.cast(*c.GtkBox, c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 6));
    c.gtk_widget_set_hexpand(ui.cast(*c.GtkWidget, body), 1);
    c.gtk_widget_set_valign(ui.cast(*c.GtkWidget, body), c.GTK_ALIGN_CENTER);
    c.gtk_box_append(body, ui.cast(*c.GtkWidget, head));
    c.gtk_box_append(body, ui.cast(*c.GtkWidget, bar));

    const row = ui.cast(*c.GtkBox, c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 12));
    c.gtk_widget_set_margin_top(ui.cast(*c.GtkWidget, row), 6);
    c.gtk_widget_set_margin_bottom(ui.cast(*c.GtkWidget, row), 6);
    c.gtk_widget_set_margin_start(ui.cast(*c.GtkWidget, row), 6);
    c.gtk_box_append(row, ui.cast(*c.GtkWidget, body));

    slot.* = .{
        .owner = owner,
        .on_stop = on_stop,
        .row = ui.cast(*c.GtkWidget, row),
        .title = label,
        .bar = bar,
        .spinner = spinner,
    };
    if (on_stop != null) {
        const stop = ui.iconButton("process-stop-symbolic", tr("Stop"), &.{ "flat", "circular" });
        c.gtk_widget_set_valign(stop, c.GTK_ALIGN_CENTER);
        c.gtk_box_append(row, stop);
        ui.connect(stop, "clicked", &onStopClicked, &slot.*.?);
    }
    c.gtk_box_append(self.list, ui.cast(*c.GtkWidget, row));
    self.sync();
}

/// Update `owner`'s label and optional discrete step progress.
pub fn update(self: *Progress, owner: *anyopaque, title: [*:0]const u8, steps: ?Steps) void {
    if (self.detached) return;
    const task = self.find(owner) orelse return;
    c.gtk_label_set_text(task.title, title);
    task.done = if (steps) |s| (if (s.total > 0) @as(f64, @floatFromInt(@min(s.done, s.total))) / @as(f64, @floatFromInt(s.total)) else 0) else null;
    if (task.done) |d| c.gtk_progress_bar_set_fraction(task.bar, d);
    c.gtk_widget_set_visible(ui.cast(*c.GtkWidget, task.bar), @intFromBool(task.done != null));
    c.gtk_widget_set_visible(task.spinner, @intFromBool(task.done == null));
    self.sync();
}

/// Remove `owner`'s task entry.
pub fn hide(self: *Progress, owner: *anyopaque) void {
    if (self.detached) {
        for (&self.tasks) |*t| if (t.*) |task| if (task.owner == owner) {
            t.* = null;
        };
        return;
    }
    for (&self.tasks) |*t| if (t.*) |task| if (task.owner == owner) {
        c.gtk_box_remove(self.list, task.row);
        t.* = null;
    };
    self.sync();
}

fn find(self: *Progress, owner: *anyopaque) ?*Task {
    for (&self.tasks) |*t| if (t.*) |*task| if (task.owner == owner) return task;
    return null;
}

fn overall(self: *const Progress) ?f64 {
    var sum: f64 = 0;
    var n: usize = 0;
    for (self.tasks) |t| if (t) |task| if (task.done) |d| {
        sum += d;
        n += 1;
    };
    return if (n > 0) sum / @as(f64, @floatFromInt(n)) else null;
}

fn sync(self: *Progress) void {
    var any = false;
    for (self.tasks) |t| any = any or t != null;
    const button = ui.cast(*c.GtkWidget, self.button);
    if (!any) c.gtk_menu_button_popdown(self.button);
    c.gtk_widget_set_visible(button, @intFromBool(any));
    const counted = self.overall() != null;
    c.gtk_widget_set_visible(self.pie, @intFromBool(counted));
    c.gtk_widget_set_visible(self.spinner, @intFromBool(!counted));
    c.gtk_widget_queue_draw(self.pie);
}

fn drawPie(area: ?*c.GtkDrawingArea, cr: ?*c.cairo_t, w: c_int, h: c_int, data: ?*anyopaque) callconv(.c) void {
    const self = ui.cast(*Progress, data.?);
    var fg: c.GdkRGBA = undefined;
    c.gtk_widget_get_color(ui.cast(*c.GtkWidget, area.?), &fg);
    const cx = @as(f64, @floatFromInt(w)) / 2;
    const cy = @as(f64, @floatFromInt(h)) / 2;
    const r = @min(cx, cy) - 1;
    c.cairo_set_source_rgba(cr, fg.red, fg.green, fg.blue, fg.alpha * 0.25);
    c.cairo_arc(cr, cx, cy, r, 0, 2 * std.math.pi);
    c.cairo_fill(cr);
    const done = self.overall() orelse return;
    if (done <= 0) return;
    const top = -std.math.pi / 2.0;
    c.cairo_set_source_rgba(cr, fg.red, fg.green, fg.blue, fg.alpha);
    c.cairo_move_to(cr, cx, cy);
    c.cairo_arc(cr, cx, cy, r, top, top + 2 * std.math.pi * done);
    c.cairo_close_path(cr);
    c.cairo_fill(cr);
}

fn onStopClicked(_: *c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    const task = ui.cast(*Task, data.?);
    const stop = task.on_stop orelse return;
    stop(task.owner);
}
