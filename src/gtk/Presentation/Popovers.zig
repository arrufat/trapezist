//! Controls shared by the Audience HUD and the Console header: popovers (transitions, pointer/ink,
//! blank screen), button handlers and state sync.
const Popovers = @This();

const std = @import("std");
const c = @import("c");
const ui = @import("../ui.zig");
const settings = @import("../settings.zig");
const i18n = @import("../i18n.zig");
const tr = i18n.tr;
const cast = ui.cast;
const connect = ui.connect;

const Presentation = @import("../Presentation.zig");
const Transitions = @import("Transitions.zig");
const Drawing = @import("Drawing.zig");

pub fn onPrevClicked(_: *c.GtkButton, userdata: ?*anyopaque) callconv(.c) void {
    cast(*Presentation, userdata orelse return).step(-1);
}

pub fn onNextClicked(_: *c.GtkButton, userdata: ?*anyopaque) callconv(.c) void {
    cast(*Presentation, userdata orelse return).step(1);
}

pub fn onOverviewClicked(_: *c.GtkButton, userdata: ?*anyopaque) callconv(.c) void {
    cast(*Presentation, userdata orelse return).toggleOverview();
}

/// For buttons in and out of popovers
pub fn onClearClicked(btn: *c.GtkButton, userdata: ?*anyopaque) callconv(.c) void {
    cast(*Presentation, userdata orelse return).clearDrawings();
    ui.popdownAncestor(btn);
}

pub fn onExitClicked(_: *c.GtkButton, userdata: ?*anyopaque) callconv(.c) void {
    cast(*Presentation, userdata orelse return).requestExit();
}

pub fn onLaserToggled(btn: *c.GtkToggleButton, userdata: ?*anyopaque) callconv(.c) void {
    const p = cast(*Presentation, userdata orelse return);
    if (p.closing) return;
    p.setLaserEnabled(c.gtk_toggle_button_get_active(btn) != 0);
}

/// Show the session's state in the controls both windows have
pub fn sync(p: *const Presentation, slide_label: *c.GtkLabel, laser_btn: *c.GtkToggleButton, clear_btn: *c.GtkWidget, blank_btn: *c.GtkWidget) void {
    var buf: [48]u8 = undefined;
    const text = std.fmt.bufPrintSentinel(&buf, "{d} / {d}", .{ p.current_slide + 1, p.page_count }, 0) catch "";
    c.gtk_label_set_text(slide_label, text.ptr);
    c.gtk_toggle_button_set_active(laser_btn, @intFromBool(p.laser.enabled));
    c.gtk_widget_set_sensitive(clear_btn, @intFromBool(p.drawing.hasStrokes(p.current_slide)));
    if (p.blank != .none) {
        c.gtk_widget_add_css_class(blank_btn, "suggested-action");
    } else {
        c.gtk_widget_remove_css_class(blank_btn, "suggested-action");
    }
}

/// Menu button whose popover `on_show` fills
fn menuButton(
    icon: [*:0]const u8,
    tip: [*:0]const u8,
    css_classes: []const [*:0]const u8,
    on_show: *const fn (*c.GtkPopover, ?*anyopaque) callconv(.c) void,
    p: *Presentation,
) *c.GtkWidget {
    const btn = c.gtk_menu_button_new();
    c.gtk_menu_button_set_icon_name(cast(*c.GtkMenuButton, btn), icon);
    c.gtk_widget_set_tooltip_text(btn, tip);
    for (css_classes) |cls| c.gtk_widget_add_css_class(btn, cls);

    const pop = c.gtk_popover_new();
    c.gtk_menu_button_set_popover(cast(*c.GtkMenuButton, btn), pop);
    connect(pop, "show", on_show, p);
    return btn;
}

fn appendSwitchRow(
    box: *c.GtkBox,
    title: [*:0]const u8,
    active: bool,
    on_toggled: *const fn (*c.GtkSwitch, ?*c.GParamSpec, ?*anyopaque) callconv(.c) void,
    p: *Presentation,
) void {
    const row = cast(*c.GtkBox, c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 12));
    const label = c.gtk_label_new(title);
    c.gtk_widget_set_hexpand(label, 1);
    c.gtk_label_set_xalign(cast(*c.GtkLabel, label), 0.0);
    const sw = c.gtk_switch_new();
    c.gtk_widget_set_valign(sw, c.GTK_ALIGN_CENTER);
    c.gtk_switch_set_active(cast(*c.GtkSwitch, sw), @intFromBool(active));
    connect(sw, "notify::active", on_toggled, p);
    c.gtk_box_append(row, label);
    c.gtk_box_append(row, sw);
    c.gtk_box_append(box, cast(*c.GtkWidget, row));
}

/// Dim caption above what it describes
fn appendCaption(box: *c.GtkBox, text: [*:0]const u8) void {
    const label = c.gtk_label_new(text);
    c.gtk_label_set_xalign(cast(*c.GtkLabel, label), 0.0);
    c.gtk_widget_add_css_class(label, "caption");
    c.gtk_widget_add_css_class(label, "dim-label");
    c.gtk_box_append(box, label);
}

/// Build a menu button with transition picker and "Use PDF transitions" switch.
pub fn transitionsButton(p: *Presentation, css_classes: []const [*:0]const u8) *c.GtkWidget {
    return menuButton("view-paged-symbolic", tr("Slide Transitions"), css_classes, &onTransitionsShow, p);
}

fn onTransitionsShow(pop: *c.GtkPopover, userdata: ?*anyopaque) callconv(.c) void {
    const p = cast(*Presentation, userdata orelse return);
    const box = cast(*c.GtkBox, c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 6));
    ui.setMargins(box, 8);

    appendSwitchRow(box, tr("Use PDF Transitions"), settings.current.presentation_use_pdf_transitions, &onUsePdfToggled, p);
    c.gtk_box_append(box, c.gtk_separator_new(c.GTK_ORIENTATION_HORIZONTAL));

    appendCaption(box, tr("Default Transition"));

    var group: ?*c.GtkCheckButton = null;
    for (std.enums.values(Transitions.DefaultKind)) |kind| {
        const rb = c.gtk_check_button_new_with_label(kind.label());
        const cb = cast(*c.GtkCheckButton, rb);
        if (group) |g| c.gtk_check_button_set_group(cb, g) else group = cb;
        c.gtk_check_button_set_active(cb, @intFromBool(settings.current.presentation_transition == kind));
        c.g_object_set_data(cast(*c.GObject, rb), "tpz-kind", @ptrFromInt(@backingInt(kind)));
        connect(rb, "toggled", &onTransitionPicked, p);
        c.gtk_box_append(box, rb);
    }

    c.gtk_popover_set_child(pop, cast(*c.GtkWidget, box));
}

fn onUsePdfToggled(sw: *c.GtkSwitch, _: ?*c.GParamSpec, _: ?*anyopaque) callconv(.c) void {
    settings.setPresentationUsePdfTransitions(c.gtk_switch_get_active(sw) != 0);
}

fn onTransitionPicked(btn: *c.GtkCheckButton, _: ?*anyopaque) callconv(.c) void {
    if (c.gtk_check_button_get_active(btn) == 0) return;
    const raw = @intFromPtr(c.g_object_get_data(cast(*c.GObject, btn), "tpz-kind"));
    settings.setPresentationTransition(@fromBackingInt(@intCast(raw)));
}

/// Build a menu button for pointer/ink options: Laser Pointer & Trail switches, 4 ink colors, Undo & Clear.
pub fn pointerOptionsButton(p: *Presentation, css_classes: []const [*:0]const u8) *c.GtkWidget {
    return menuButton("document-edit-symbolic", tr("Pointer & Drawing"), css_classes, &onPointerShow, p);
}

fn onPointerShow(pop: *c.GtkPopover, userdata: ?*anyopaque) callconv(.c) void {
    const p = cast(*Presentation, userdata orelse return);
    const box = cast(*c.GtkBox, c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 8));
    ui.setMargins(box, 8);

    appendSwitchRow(box, tr("Laser Pointer (L)"), p.laser.enabled, &onLaserSwToggled, p);
    appendSwitchRow(box, tr("Fading Trail"), p.laser.trail_enabled, &onTrailSwToggled, p);

    c.gtk_box_append(box, c.gtk_separator_new(c.GTK_ORIENTATION_HORIZONTAL));

    // Ink color swatches
    appendCaption(box, tr("Drag left button to draw, right-click to erase"));

    const swatch_row = cast(*c.GtkBox, c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 8));
    c.gtk_widget_set_halign(cast(*c.GtkWidget, swatch_row), c.GTK_ALIGN_CENTER);
    const swatches = [_]struct { color: Drawing.Color, css: [*:0]const u8, tip: [*:0]const u8 }{
        .{ .color = .red, .css = "tpz-pen-red", .tip = tr("Red") },
        .{ .color = .blue, .css = "tpz-pen-blue", .tip = tr("Blue") },
        .{ .color = .green, .css = "tpz-pen-green", .tip = tr("Green") },
        .{ .color = .amber, .css = "tpz-pen-amber", .tip = tr("Amber") },
    };
    var first_btn: ?*c.GtkToggleButton = null;
    for (swatches) |sw| {
        const b = c.gtk_toggle_button_new();
        const tb = cast(*c.GtkToggleButton, b);
        if (first_btn) |g| c.gtk_toggle_button_set_group(tb, g) else first_btn = tb;
        c.gtk_widget_add_css_class(b, "tpz-ink");
        c.gtk_widget_add_css_class(b, sw.css);
        c.gtk_widget_set_tooltip_text(b, sw.tip);
        c.gtk_toggle_button_set_active(tb, @intFromBool(p.drawing.color == sw.color));
        c.g_object_set_data(cast(*c.GObject, b), "tpz-color", @ptrFromInt(@backingInt(sw.color)));
        connect(b, "toggled", &onInkColorPicked, p);
        c.gtk_box_append(swatch_row, b);
    }
    c.gtk_box_append(box, cast(*c.GtkWidget, swatch_row));

    const has_strokes = p.drawing.hasStrokes(p.current_slide);
    const action_row = cast(*c.GtkBox, c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 6));
    const undo_btn = c.gtk_button_new_with_label(tr("Undo"));
    c.gtk_widget_set_hexpand(undo_btn, 1);
    c.gtk_widget_set_sensitive(undo_btn, @intFromBool(has_strokes));
    connect(undo_btn, "clicked", &onUndoClicked, p);

    const clear_btn = c.gtk_button_new_with_label(tr("Clear Slide"));
    c.gtk_widget_set_hexpand(clear_btn, 1);
    c.gtk_widget_set_sensitive(clear_btn, @intFromBool(has_strokes));
    connect(clear_btn, "clicked", &onClearClicked, p);

    c.gtk_box_append(action_row, undo_btn);
    c.gtk_box_append(action_row, clear_btn);
    c.gtk_box_append(box, cast(*c.GtkWidget, action_row));

    c.gtk_popover_set_child(pop, cast(*c.GtkWidget, box));
}

fn onLaserSwToggled(sw: *c.GtkSwitch, _: ?*c.GParamSpec, userdata: ?*anyopaque) callconv(.c) void {
    const p = cast(*Presentation, userdata orelse return);
    p.setLaserEnabled(c.gtk_switch_get_active(sw) != 0);
}

fn onTrailSwToggled(sw: *c.GtkSwitch, _: ?*c.GParamSpec, userdata: ?*anyopaque) callconv(.c) void {
    const p = cast(*Presentation, userdata orelse return);
    p.setLaserTrail(c.gtk_switch_get_active(sw) != 0);
}

fn onInkColorPicked(btn: *c.GtkToggleButton, userdata: ?*anyopaque) callconv(.c) void {
    if (c.gtk_toggle_button_get_active(btn) == 0) return;
    const p = cast(*Presentation, userdata orelse return);
    const raw = @intFromPtr(c.g_object_get_data(cast(*c.GObject, btn), "tpz-color"));
    p.drawing.color = @fromBackingInt(@intCast(raw));
}

fn onUndoClicked(btn: *c.GtkButton, userdata: ?*anyopaque) callconv(.c) void {
    cast(*Presentation, userdata orelse return).undoDrawing();
    ui.popdownAncestor(btn);
}

/// Build a menu button for blanking the audience screen (Black / White / Resume).
pub fn blankButton(p: *Presentation, css_classes: []const [*:0]const u8) *c.GtkWidget {
    return menuButton("weather-clear-night-symbolic", tr("Blank Screen"), css_classes, &onBlankShow, p);
}

fn onBlankShow(pop: *c.GtkPopover, userdata: ?*anyopaque) callconv(.c) void {
    const p = cast(*Presentation, userdata orelse return);
    const box = cast(*c.GtkBox, c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 4));
    ui.setMargins(box, 6);

    const entries = [_]struct { state: Presentation.Blank, label: [*:0]const u8 }{
        .{ .state = .black, .label = tr("Black Screen (B)") },
        .{ .state = .white, .label = tr("White Screen (W)") },
        .{ .state = .none, .label = tr("Show Slide") },
    };
    for (entries) |e| {
        if (e.state == .none and p.blank == .none) continue;
        const b = c.gtk_button_new_with_label(e.label);
        c.gtk_widget_add_css_class(b, "flat");
        if (p.blank == e.state) c.gtk_widget_add_css_class(b, "suggested-action");
        c.g_object_set_data(cast(*c.GObject, b), "tpz-blank", @ptrFromInt(@backingInt(e.state)));
        connect(b, "clicked", &onBlankPicked, p);
        c.gtk_box_append(box, b);
    }
    c.gtk_popover_set_child(pop, cast(*c.GtkWidget, box));
}

fn onBlankPicked(btn: *c.GtkButton, userdata: ?*anyopaque) callconv(.c) void {
    const p = cast(*Presentation, userdata orelse return);
    const state: Presentation.Blank = @fromBackingInt(@intCast(@intFromPtr(c.g_object_get_data(cast(*c.GObject, btn), "tpz-blank"))));
    p.toggleBlank(state);
    ui.popdownAncestor(btn);
}
