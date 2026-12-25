//! Shared popover builders for Presentation Mode controls (transitions, pointer/ink, blank screen).
const Popovers = @This();

const std = @import("std");
const c = @import("c");
const ui = @import("../ui.zig");
const i18n = @import("../i18n.zig");
const tr = i18n.tr;
const cast = ui.cast;
const connect = ui.connect;

const Presentation = @import("../Presentation.zig");
const Transitions = @import("Transitions.zig");
const Drawing = @import("Drawing.zig");

/// Build a menu button with transition picker and "Use PDF transitions" switch.
pub fn transitionsButton(p: *Presentation, css_classes: []const [*:0]const u8) *c.GtkWidget {
    const btn = c.gtk_menu_button_new();
    c.gtk_menu_button_set_icon_name(cast(*c.GtkMenuButton, btn), "view-paged-symbolic");
    c.gtk_widget_set_tooltip_text(btn, tr("Slide Transitions"));
    for (css_classes) |cls| c.gtk_widget_add_css_class(btn, cls);

    const pop = c.gtk_popover_new();
    c.gtk_menu_button_set_popover(cast(*c.GtkMenuButton, btn), pop);
    connect(pop, "show", &onTransitionsShow, p);
    return btn;
}

fn onTransitionsShow(pop: *c.GtkPopover, userdata: ?*anyopaque) callconv(.c) void {
    const p = cast(*Presentation, userdata orelse return);
    const box = cast(*c.GtkBox, c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 6));
    for ([_]*const fn (?*c.GtkWidget, c_int) callconv(.c) void{
        c.gtk_widget_set_margin_top,   c.gtk_widget_set_margin_bottom,
        c.gtk_widget_set_margin_start, c.gtk_widget_set_margin_end,
    }) |set| set(cast(*c.GtkWidget, box), 8);

    // "Use PDF transitions" switch row
    const pdf_row = cast(*c.GtkBox, c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 12));
    const pdf_lbl = c.gtk_label_new(tr("Use PDF Transitions"));
    c.gtk_widget_set_hexpand(pdf_lbl, 1);
    c.gtk_label_set_xalign(cast(*c.GtkLabel, pdf_lbl), 0.0);
    const pdf_sw = c.gtk_switch_new();
    c.gtk_widget_set_valign(pdf_sw, c.GTK_ALIGN_CENTER);
    c.gtk_switch_set_active(cast(*c.GtkSwitch, pdf_sw), @intFromBool(p.use_pdf_transitions));
    connect(pdf_sw, "notify::active", &onUsePdfToggled, p);
    c.gtk_box_append(pdf_row, pdf_lbl);
    c.gtk_box_append(pdf_row, pdf_sw);
    c.gtk_box_append(box, cast(*c.GtkWidget, pdf_row));

    c.gtk_box_append(box, c.gtk_separator_new(c.GTK_ORIENTATION_HORIZONTAL));

    const title = c.gtk_label_new(tr("Default Transition"));
    c.gtk_label_set_xalign(cast(*c.GtkLabel, title), 0.0);
    c.gtk_widget_add_css_class(title, "caption");
    c.gtk_widget_add_css_class(title, "dim-label");
    c.gtk_box_append(box, title);

    var group: ?*c.GtkCheckButton = null;
    for (std.enums.values(Transitions.DefaultKind)) |kind| {
        const rb = c.gtk_check_button_new_with_label(kind.label());
        const cb = cast(*c.GtkCheckButton, rb);
        if (group) |g| c.gtk_check_button_set_group(cb, g) else group = cb;
        c.gtk_check_button_set_active(cb, @intFromBool(p.default_transition == kind));
        c.g_object_set_data(cast(*c.GObject, rb), "tpz-kind", @ptrFromInt(@backingInt(kind)));
        connect(rb, "toggled", &onTransitionPicked, p);
        c.gtk_box_append(box, rb);
    }

    c.gtk_popover_set_child(pop, cast(*c.GtkWidget, box));
}

fn onUsePdfToggled(sw: *c.GtkSwitch, _: ?*c.GParamSpec, userdata: ?*anyopaque) callconv(.c) void {
    const p = cast(*Presentation, userdata orelse return);
    p.setUsePdfTransitions(c.gtk_switch_get_active(sw) != 0);
}

fn onTransitionPicked(btn: *c.GtkCheckButton, userdata: ?*anyopaque) callconv(.c) void {
    if (c.gtk_check_button_get_active(btn) == 0) return;
    const p = cast(*Presentation, userdata orelse return);
    const raw = @intFromPtr(c.g_object_get_data(cast(*c.GObject, btn), "tpz-kind"));
    const kind: Transitions.DefaultKind = @fromBackingInt(@intCast(raw));
    p.setDefaultTransition(kind);
}

/// Build a menu button for pointer/ink options: Laser Pointer & Trail switches, 4 ink colors, Undo & Clear.
pub fn pointerOptionsButton(p: *Presentation, css_classes: []const [*:0]const u8) *c.GtkWidget {
    const btn = c.gtk_menu_button_new();
    c.gtk_menu_button_set_icon_name(cast(*c.GtkMenuButton, btn), "document-edit-symbolic");
    c.gtk_widget_set_tooltip_text(btn, tr("Pointer & Drawing"));
    for (css_classes) |cls| c.gtk_widget_add_css_class(btn, cls);

    const pop = c.gtk_popover_new();
    c.gtk_menu_button_set_popover(cast(*c.GtkMenuButton, btn), pop);
    connect(pop, "show", &onPointerShow, p);
    return btn;
}

fn onPointerShow(pop: *c.GtkPopover, userdata: ?*anyopaque) callconv(.c) void {
    const p = cast(*Presentation, userdata orelse return);
    const box = cast(*c.GtkBox, c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 8));
    for ([_]*const fn (?*c.GtkWidget, c_int) callconv(.c) void{
        c.gtk_widget_set_margin_top,   c.gtk_widget_set_margin_bottom,
        c.gtk_widget_set_margin_start, c.gtk_widget_set_margin_end,
    }) |set| set(cast(*c.GtkWidget, box), 8);

    // Laser toggle row
    const laser_row = cast(*c.GtkBox, c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 12));
    const laser_lbl = c.gtk_label_new(tr("Laser Pointer (L)"));
    c.gtk_widget_set_hexpand(laser_lbl, 1);
    c.gtk_label_set_xalign(cast(*c.GtkLabel, laser_lbl), 0.0);
    const laser_sw = c.gtk_switch_new();
    c.gtk_widget_set_valign(laser_sw, c.GTK_ALIGN_CENTER);
    c.gtk_switch_set_active(cast(*c.GtkSwitch, laser_sw), @intFromBool(p.laser.enabled));
    connect(laser_sw, "notify::active", &onLaserSwToggled, p);
    c.gtk_box_append(laser_row, laser_lbl);
    c.gtk_box_append(laser_row, laser_sw);
    c.gtk_box_append(box, cast(*c.GtkWidget, laser_row));

    // Laser trail row
    const trail_row = cast(*c.GtkBox, c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 12));
    const trail_lbl = c.gtk_label_new(tr("Fading Trail"));
    c.gtk_widget_set_hexpand(trail_lbl, 1);
    c.gtk_label_set_xalign(cast(*c.GtkLabel, trail_lbl), 0.0);
    const trail_sw = c.gtk_switch_new();
    c.gtk_widget_set_valign(trail_sw, c.GTK_ALIGN_CENTER);
    c.gtk_switch_set_active(cast(*c.GtkSwitch, trail_sw), @intFromBool(p.laser.trail_enabled));
    connect(trail_sw, "notify::active", &onTrailSwToggled, p);
    c.gtk_box_append(trail_row, trail_lbl);
    c.gtk_box_append(trail_row, trail_sw);
    c.gtk_box_append(box, cast(*c.GtkWidget, trail_row));

    c.gtk_box_append(box, c.gtk_separator_new(c.GTK_ORIENTATION_HORIZONTAL));

    // Ink color swatches
    const hint = c.gtk_label_new(tr("Drag left button to draw, right-click to erase"));
    c.gtk_label_set_xalign(cast(*c.GtkLabel, hint), 0.0);
    c.gtk_widget_add_css_class(hint, "caption");
    c.gtk_widget_add_css_class(hint, "dim-label");
    c.gtk_box_append(box, hint);

    const swatch_row = cast(*c.GtkBox, c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 8));
    c.gtk_widget_set_halign(cast(*c.GtkWidget, swatch_row), c.GTK_ALIGN_CENTER);
    const swatches = [_]struct { color: Drawing.Color, css: [*:0]const u8, tip: [*:0]const u8 }{
        .{ .color = .red, .css = "tpz-ink-red", .tip = tr("Red") },
        .{ .color = .blue, .css = "tpz-ink-blue", .tip = tr("Blue") },
        .{ .color = .green, .css = "tpz-ink-green", .tip = tr("Green") },
        .{ .color = .amber, .css = "tpz-ink-amber", .tip = tr("Amber") },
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
    c.g_object_set_data(cast(*c.GObject, undo_btn), "tpz-pop", pop);
    connect(undo_btn, "clicked", &onUndoClicked, p);

    const clear_btn = c.gtk_button_new_with_label(tr("Clear Slide"));
    c.gtk_widget_set_hexpand(clear_btn, 1);
    c.gtk_widget_set_sensitive(clear_btn, @intFromBool(has_strokes));
    c.g_object_set_data(cast(*c.GObject, clear_btn), "tpz-pop", pop);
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
    const p = cast(*Presentation, userdata orelse return);
    p.undoDrawing();
    if (c.g_object_get_data(cast(*c.GObject, btn), "tpz-pop")) |pop| c.gtk_popover_popdown(cast(*c.GtkPopover, pop));
}

fn onClearClicked(btn: *c.GtkButton, userdata: ?*anyopaque) callconv(.c) void {
    const p = cast(*Presentation, userdata orelse return);
    p.clearDrawings();
    if (c.g_object_get_data(cast(*c.GObject, btn), "tpz-pop")) |pop| c.gtk_popover_popdown(cast(*c.GtkPopover, pop));
}

/// Build a menu button for blanking the audience screen (Black / White / Resume).
pub fn blankButton(p: *Presentation, css_classes: []const [*:0]const u8) *c.GtkWidget {
    const btn = c.gtk_menu_button_new();
    c.gtk_menu_button_set_icon_name(cast(*c.GtkMenuButton, btn), "weather-clear-night-symbolic");
    c.gtk_widget_set_tooltip_text(btn, tr("Blank Screen"));
    for (css_classes) |cls| c.gtk_widget_add_css_class(btn, cls);

    const pop = c.gtk_popover_new();
    c.gtk_menu_button_set_popover(cast(*c.GtkMenuButton, btn), pop);
    connect(pop, "show", &onBlankShow, p);
    return btn;
}

fn onBlankShow(pop: *c.GtkPopover, userdata: ?*anyopaque) callconv(.c) void {
    const p = cast(*Presentation, userdata orelse return);
    const box = cast(*c.GtkBox, c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 4));
    for ([_]*const fn (?*c.GtkWidget, c_int) callconv(.c) void{
        c.gtk_widget_set_margin_top,   c.gtk_widget_set_margin_bottom,
        c.gtk_widget_set_margin_start, c.gtk_widget_set_margin_end,
    }) |set| set(cast(*c.GtkWidget, box), 6);

    const entries = [_]struct { state: Presentation.Blank, label: [*:0]const u8 }{
        .{ .state = .black, .label = tr("Black Screen (B)") },
        .{ .state = .white, .label = tr("White Screen (W)") },
    };
    for (entries) |e| {
        const b = c.gtk_button_new_with_label(e.label);
        c.gtk_widget_add_css_class(b, "flat");
        if (p.blank == e.state) c.gtk_widget_add_css_class(b, "suggested-action");
        c.g_object_set_data(cast(*c.GObject, b), "tpz-blank", @ptrFromInt(@backingInt(e.state)));
        c.g_object_set_data(cast(*c.GObject, b), "tpz-pop", pop);
        connect(b, "clicked", &onBlankPicked, p);
        c.gtk_box_append(box, b);
    }
    if (p.blank != .none) {
        const resume_btn = c.gtk_button_new_with_label(tr("Show Slide"));
        c.gtk_widget_add_css_class(resume_btn, "flat");
        c.g_object_set_data(cast(*c.GObject, resume_btn), "tpz-blank", @ptrFromInt(@backingInt(Presentation.Blank.none)));
        c.g_object_set_data(cast(*c.GObject, resume_btn), "tpz-pop", pop);
        connect(resume_btn, "clicked", &onBlankPicked, p);
        c.gtk_box_append(box, resume_btn);
    }
    c.gtk_popover_set_child(pop, cast(*c.GtkWidget, box));
}

fn onBlankPicked(btn: *c.GtkButton, userdata: ?*anyopaque) callconv(.c) void {
    const p = cast(*Presentation, userdata orelse return);
    const state: Presentation.Blank = @fromBackingInt(@intCast(@intFromPtr(c.g_object_get_data(cast(*c.GObject, btn), "tpz-blank"))));
    p.toggleBlank(state);
    if (c.g_object_get_data(cast(*c.GObject, btn), "tpz-pop")) |pop| c.gtk_popover_popdown(cast(*c.GtkPopover, pop));
}
