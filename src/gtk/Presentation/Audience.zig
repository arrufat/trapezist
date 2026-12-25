//! Fullscreen Audience Window for Presentation Mode: slide rendering, transitions,
//! blank screen overlay, synced laser pointer, ephemeral drawing, digit-jump badge, and auto-hiding HUD.
const Audience = @This();

const std = @import("std");
const c = @import("c");
const ui = @import("../ui.zig");
const draw = @import("../draw.zig");
const Canvas = @import("../Canvas.zig");
const i18n = @import("../i18n.zig");
const tr = i18n.tr;
const cast = ui.cast;
const connect = ui.connect;

const Presentation = @import("../Presentation.zig");
const Popovers = @import("Popovers.zig");
const Overview = @import("Overview.zig");
const SlideBox = @import("Transitions.zig").SlideBox;

const HUD_TRIGGER_PX: f64 = 84.0;
const HUD_HIDE_MS: c.guint = 1500;

window: *c.GtkWindow,
canvas: *c.GtkWidget,
overview_canvas: *c.GtkWidget,
hud: *c.GtkWidget,
hud_shown: bool = false,
hud_hide_timer: c.guint = 0,
hud_last_x: f64 = 0,
hud_last_y: f64 = 0,
hud_has_pos: bool = false,
slide_label: *c.GtkLabel,
laser_btn: *c.GtkToggleButton,
clear_btn: *c.GtkWidget,
blank_btn: *c.GtkWidget,
jump_badge: *c.GtkLabel,
surface_scale: f64 = 1.0,
syncing_ui: bool = false,
/// Last rendered slide texture & box, held so uncached slides never flash white.
last_tex: ?*c.GdkTexture = null,
last_box: SlideBox = .{ .x = 0, .y = 0, .w = 0, .h = 0 },

pub fn create(p: *Presentation, app: *c.GtkApplication) Audience {
    const win = cast(*c.GtkWindow, c.gtk_application_window_new(app));
    c.gtk_window_set_title(win, tr("Presentation"));
    c.gtk_window_set_decorated(win, 0);
    c.gtk_widget_add_css_class(cast(*c.GtkWidget, win), "tpz-present-audience");

    const overlay = cast(*c.GtkOverlay, c.gtk_overlay_new());

    const canvas = Canvas.create(.{
        .on_snapshot = onSnapshot,
        .on_resize = onResize,
        .on_scale_changed = onScaleChanged,
    }, p);
    ui.setAccessibleLabel(canvas, tr("Slide"));
    c.gtk_overlay_set_child(overlay, canvas);

    // Digit-jump badge (top-right, visible only while typing slide digits)
    const jump_badge = cast(*c.GtkLabel, c.gtk_label_new(""));
    const jump_w = cast(*c.GtkWidget, jump_badge);
    c.gtk_widget_add_css_class(jump_w, "tpz-floating");
    c.gtk_widget_add_css_class(jump_w, "tpz-present-hud");
    c.gtk_widget_add_css_class(jump_w, "numeric");
    c.gtk_widget_set_halign(jump_w, c.GTK_ALIGN_END);
    c.gtk_widget_set_valign(jump_w, c.GTK_ALIGN_START);
    c.gtk_widget_set_margin_top(jump_w, 20);
    c.gtk_widget_set_margin_end(jump_w, 20);
    c.gtk_widget_set_visible(jump_w, 0);
    c.gtk_overlay_add_overlay(overlay, jump_w);

    // Auto-hiding bottom HUD bar
    const hud = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 4);
    c.gtk_widget_add_css_class(hud, "tpz-floating");
    c.gtk_widget_add_css_class(hud, "tpz-present-hud");
    c.gtk_widget_add_css_class(hud, "tpz-autohide");
    c.gtk_widget_add_css_class(hud, "tpz-hidden");
    c.gtk_widget_set_can_target(hud, 0);
    c.gtk_widget_set_halign(hud, c.GTK_ALIGN_CENTER);
    c.gtk_widget_set_valign(hud, c.GTK_ALIGN_END);
    c.gtk_widget_set_margin_bottom(hud, 20);

    const hud_box = cast(*c.GtkBox, hud);
    const flat: []const [*:0]const u8 = &.{"flat"};

    const prev_btn = ui.iconButton("go-previous-symbolic", tr("Previous Slide"), flat);
    const slide_label = cast(*c.GtkLabel, c.gtk_label_new("1 / 1"));
    c.gtk_widget_add_css_class(cast(*c.GtkWidget, slide_label), "numeric");
    c.gtk_widget_set_margin_start(cast(*c.GtkWidget, slide_label), 6);
    c.gtk_widget_set_margin_end(cast(*c.GtkWidget, slide_label), 6);
    const next_btn = ui.iconButton("go-next-symbolic", tr("Next Slide"), flat);

    const laser_w = ui.iconToggle("pointer-symbolic", tr("Laser Pointer (L)"));
    c.gtk_widget_add_css_class(laser_w, "flat");
    const laser_btn = cast(*c.GtkToggleButton, laser_w);
    c.gtk_toggle_button_set_active(laser_btn, @intFromBool(p.laser.enabled));

    const pointer_opts = Popovers.pointerOptionsButton(p, flat);
    const clear_btn = ui.iconButton("edit-clear-all-symbolic", tr("Clear Slide Drawings (C)"), flat);
    c.gtk_widget_set_sensitive(clear_btn, 0);
    const blank_btn = Popovers.blankButton(p, flat);
    const trans_btn = Popovers.transitionsButton(p, flat);
    const overview_btn = ui.iconButton("view-grid-symbolic", tr("Slide Overview (Tab)"), flat);
    const console_btn = ui.iconButton("sticky-note-symbolic", tr("Speaker Notes View (S)"), flat);
    const exit_btn = ui.iconButton("window-close-symbolic", tr("Exit Presentation (Esc)"), flat);

    c.gtk_box_append(hud_box, prev_btn);
    c.gtk_box_append(hud_box, cast(*c.GtkWidget, slide_label));
    c.gtk_box_append(hud_box, next_btn);
    c.gtk_box_append(hud_box, c.gtk_separator_new(c.GTK_ORIENTATION_VERTICAL));
    c.gtk_box_append(hud_box, laser_w);
    c.gtk_box_append(hud_box, pointer_opts);
    c.gtk_box_append(hud_box, clear_btn);
    c.gtk_box_append(hud_box, blank_btn);
    c.gtk_box_append(hud_box, trans_btn);
    c.gtk_box_append(hud_box, overview_btn);
    c.gtk_box_append(hud_box, console_btn);
    c.gtk_box_append(hud_box, c.gtk_separator_new(c.GTK_ORIENTATION_VERTICAL));
    c.gtk_box_append(hud_box, exit_btn);
    c.gtk_overlay_add_overlay(overlay, hud);

    const overview_canvas = Overview.createCanvas(p);
    c.gtk_overlay_add_overlay(overlay, overview_canvas);

    c.gtk_window_set_child(win, cast(*c.GtkWidget, overlay));

    connect(prev_btn, "clicked", &onPrevClicked, p);
    connect(next_btn, "clicked", &onNextClicked, p);
    connect(laser_btn, "toggled", &onLaserToggled, p);
    connect(clear_btn, "clicked", &onClearClicked, p);
    connect(overview_btn, "clicked", &onOverviewClicked, p);
    connect(console_btn, "clicked", &onConsoleClicked, p);
    connect(exit_btn, "clicked", &onExitClicked, p);
    connect(win, "close-request", &onCloseRequest, p);

    // Overlay motion controller drives auto-hiding HUD visibility
    const ov_motion = c.gtk_event_controller_motion_new().?;
    connect(ov_motion, "motion", &onOverlayMotion, p);
    connect(ov_motion, "leave", &onOverlayLeave, p);
    c.gtk_widget_add_controller(cast(*c.GtkWidget, overlay), ov_motion);

    // Shared keyboard + slide pointer/draw/erase/scroll controllers
    ui.onKey(win, true, &Presentation.onKeyPressed, p);
    p.attachSlideControllers(canvas, win);

    return .{
        .window = win,
        .canvas = canvas,
        .overview_canvas = overview_canvas,
        .hud = hud,
        .slide_label = slide_label,
        .laser_btn = laser_btn,
        .clear_btn = clear_btn,
        .blank_btn = blank_btn,
        .jump_badge = jump_badge,
    };
}

pub fn deinit(self: *Audience) void {
    ui.removeSource(&self.hud_hide_timer);
    if (self.last_tex) |t| c.g_object_unref(t);
    self.last_tex = null;
    c.gtk_window_destroy(self.window);
    // Re-clear in case any GTK teardown signal fired during destroy
    ui.removeSource(&self.hud_hide_timer);
}

pub fn rememberTexture(self: *Audience, tex: *c.GdkTexture, box: SlideBox) void {
    if (self.last_tex != tex) {
        if (self.last_tex) |old| c.g_object_unref(old);
        self.last_tex = cast(*c.GdkTexture, c.g_object_ref(tex));
    }
    self.last_box = box;
}

pub fn hasAllocation(self: *const Audience) bool {
    const vp = Canvas.getViewport(self.canvas);
    return vp.w > 1 and vp.h > 1;
}

pub fn queueDraw(self: *Audience) void {
    Canvas.queueDraw(self.canvas);
}

pub fn viewport(self: *const Audience) struct { w: f32, h: f32 } {
    const vp = Canvas.getViewport(self.canvas);
    return .{
        .w = @floatFromInt(@max(vp.w, 1)),
        .h = @floatFromInt(@max(vp.h, 1)),
    };
}

pub fn syncUi(self: *Audience, p: *const Presentation) void {
    var buf: [48]u8 = undefined;
    const text = std.fmt.bufPrintSentinel(&buf, "{d} / {d}", .{ p.current_slide + 1, p.page_count }, 0) catch "";
    c.gtk_label_set_text(self.slide_label, text.ptr);

    self.syncing_ui = true;
    defer self.syncing_ui = false;
    c.gtk_toggle_button_set_active(self.laser_btn, @intFromBool(p.laser.enabled));
    c.gtk_widget_set_sensitive(self.clear_btn, @intFromBool(p.drawing.hasStrokes(p.current_slide)));

    if (p.blank != .none) {
        c.gtk_widget_add_css_class(self.blank_btn, "suggested-action");
    } else {
        c.gtk_widget_remove_css_class(self.blank_btn, "suggested-action");
    }
}

pub fn showJumpDigits(self: *Audience, digits: []const u8) void {
    const w = cast(*c.GtkWidget, self.jump_badge);
    if (digits.len == 0) {
        c.gtk_widget_set_visible(w, 0);
        return;
    }
    var buf: [64]u8 = undefined;
    const text = std.fmt.bufPrintSentinel(&buf, "{s} {s}", .{ std.mem.span(tr("Slide")), digits }, 0) catch return;
    c.gtk_label_set_text(self.jump_badge, text.ptr);
    c.gtk_widget_set_visible(w, 1);
}

fn showHud(self: *Audience) void {
    ui.removeSource(&self.hud_hide_timer);
    if (self.hud_shown) return;
    self.hud_shown = true;
    c.gtk_widget_remove_css_class(self.hud, "tpz-hidden");
    c.gtk_widget_set_can_target(self.hud, 1);
}

pub fn hideHudNow(self: *Audience) void {
    ui.removeSource(&self.hud_hide_timer);
    if (!self.hud_shown) return;
    self.hud_shown = false;
    c.gtk_widget_add_css_class(self.hud, "tpz-hidden");
    c.gtk_widget_set_can_target(self.hud, 0);
}

fn hideHudLater(self: *Audience, delay_ms: c.guint) void {
    ui.removeSource(&self.hud_hide_timer);
    self.hud_hide_timer = c.g_timeout_add(delay_ms, &onHudHideTimeout, self);
}

fn hudHasPopoverOpen(self: *Audience) bool {
    var child = c.gtk_widget_get_first_child(self.hud);
    while (child) |ch| : (child = c.gtk_widget_get_next_sibling(ch)) {
        if (ui.isA(ch, c.gtk_menu_button_get_type())) {
            if (c.gtk_menu_button_get_active(cast(*c.GtkMenuButton, ch)) != 0) return true;
        }
    }
    return false;
}

fn onHudHideTimeout(userdata: ?*anyopaque) callconv(.c) c.gboolean {
    const self = cast(*Audience, userdata orelse return c.G_SOURCE_REMOVE);
    self.hud_hide_timer = 0;
    if (self.hud_shown and !self.hudHasPopoverOpen()) {
        self.hud_shown = false;
        c.gtk_widget_add_css_class(self.hud, "tpz-hidden");
        c.gtk_widget_set_can_target(self.hud, 0);
    }
    return c.G_SOURCE_REMOVE;
}

fn onOverlayMotion(_: *c.GtkEventControllerMotion, x: f64, y: f64, userdata: ?*anyopaque) callconv(.c) void {
    const p = cast(*Presentation, userdata orelse return);
    if (p.closing or p.overview.isOpen()) return;
    const a = &p.audience;
    if (!a.hud_has_pos) {
        a.hud_last_x = x;
        a.hud_last_y = y;
        a.hud_has_pos = true;
        return;
    }
    if (@abs(x - a.hud_last_x) < 0.5 and @abs(y - a.hud_last_y) < 0.5) return;
    a.hud_last_x = x;
    a.hud_last_y = y;

    const h: f64 = @floatFromInt(@max(c.gtk_widget_get_height(a.canvas), 1));
    if (y >= h - HUD_TRIGGER_PX) {
        a.showHud();
        p.laser.hide();
        ui.setCursor(a.canvas, null);
    } else if (a.hud_shown and a.hud_hide_timer == 0) {
        a.hideHudLater(HUD_HIDE_MS);
    }
}

fn onOverlayLeave(_: *c.GtkEventControllerMotion, userdata: ?*anyopaque) callconv(.c) void {
    const p = cast(*Presentation, userdata orelse return);
    if (p.closing) return;
    p.audience.hud_has_pos = false;
    if (p.audience.hud_shown) p.audience.hideHudLater(HUD_HIDE_MS);
}

fn onResize(userdata: ?*anyopaque, _: c_int, _: c_int) void {
    const p = cast(*Presentation, userdata orelse return);
    if (p.closing) return;
    p.queueRenders();
}

fn onScaleChanged(userdata: ?*anyopaque, scale: f64) void {
    const p = cast(*Presentation, userdata orelse return);
    if (p.closing) return;
    if (@abs(p.audience.surface_scale - scale) < 1e-4) return;
    p.audience.surface_scale = scale;
    p.queueRenders();
}

fn onSnapshot(userdata: ?*anyopaque, snap: draw.Snapshot, width: c_int, height: c_int) void {
    const p = cast(*Presentation, userdata orelse return);
    if (p.closing) return;
    const w: f32 = @floatFromInt(width);
    const h: f32 = @floatFromInt(height);

    // Pure black audience background
    draw.rect(snap, 0, 0, w, h, .{ 0.0, 0.0, 0.0, 1.0 });

    // Blank screen overlays sit on top of slide & drawings
    if (p.blank == .black) return;
    if (p.blank == .white) {
        draw.rect(snap, 0, 0, w, h, .{ 1.0, 1.0, 1.0, 1.0 });
        return;
    }

    const box: SlideBox = p.slideRect(p.current_slide, w, h);
    if (p.transitions.active()) {
        p.transitions.render(snap, w, h);
    } else {
        const eff = p.effectiveScale(p.current_slide, w, h, p.audience.surface_scale);
        const key = p.cacheKey(p.current_slide, eff);
        if (p.cache.get(key)) |tex| {
            p.audience.rememberTexture(tex, box);
            draw.texture(snap, tex, box.x, box.y, box.w, box.h, false);
        } else if (p.cache.getBestFallback(key)) |fb| {
            p.audience.rememberTexture(fb.handle, box);
            draw.texture(snap, fb.handle, box.x, box.y, box.w, box.h, true);
        } else if (p.audience.last_tex) |prev_tex| {
            // Keep showing the previous slide while the target rasterizes — no white flash
            const pb = p.audience.last_box;
            draw.texture(snap, prev_tex, pb.x, pb.y, pb.w, pb.h, true);
        }
    }

    p.drawing.render(snap, p.current_slide, box);

    const needs_trail = p.laser.render(snap, box, c.g_get_monotonic_time());
    if (needs_trail) p.ensureLaserTick();
}

fn onPrevClicked(_: *c.GtkButton, userdata: ?*anyopaque) callconv(.c) void {
    cast(*Presentation, userdata orelse return).step(-1);
}

fn onNextClicked(_: *c.GtkButton, userdata: ?*anyopaque) callconv(.c) void {
    cast(*Presentation, userdata orelse return).step(1);
}

fn onLaserToggled(btn: *c.GtkToggleButton, userdata: ?*anyopaque) callconv(.c) void {
    const p = cast(*Presentation, userdata orelse return);
    if (p.closing or p.audience.syncing_ui) return;
    p.setLaserEnabled(c.gtk_toggle_button_get_active(btn) != 0);
}

fn onClearClicked(_: *c.GtkButton, userdata: ?*anyopaque) callconv(.c) void {
    cast(*Presentation, userdata orelse return).clearDrawings();
}

fn onOverviewClicked(_: *c.GtkButton, userdata: ?*anyopaque) callconv(.c) void {
    cast(*Presentation, userdata orelse return).toggleOverview();
}

fn onConsoleClicked(_: *c.GtkButton, userdata: ?*anyopaque) callconv(.c) void {
    cast(*Presentation, userdata orelse return).toggleConsole();
}

fn onExitClicked(_: *c.GtkButton, userdata: ?*anyopaque) callconv(.c) void {
    cast(*Presentation, userdata orelse return).requestExit();
}

fn onCloseRequest(_: *c.GtkWindow, userdata: ?*anyopaque) callconv(.c) c.gboolean {
    const p = cast(*Presentation, userdata orelse return 0);
    if (p.closing) return 0;
    p.requestExit();
    return 1;
}
