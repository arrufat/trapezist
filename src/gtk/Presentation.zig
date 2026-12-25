//! Presentation mode session coordinator: owns dedicated Renderer & TextureCache,
//! fullscreen Audience window, optional Speaker Console, transitions, laser, drawing, and timer.
const Presentation = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const c = @import("c");

const Document = @import("core").Document;
const CacheKey = @import("core").cache.CacheKey;
const Window = @import("Window.zig");
const Renderer = @import("Renderer.zig");
const PagePane = @import("PagePane.zig");
const Canvas = @import("Canvas.zig");
const ui = @import("ui.zig");
const i18n = @import("i18n.zig");
const tr = i18n.tr;
const settings = @import("settings.zig");
const cast = ui.cast;
const connect = ui.connect;

pub const Transitions = @import("Presentation/Transitions.zig");
pub const Laser = @import("Presentation/Laser.zig");
pub const Drawing = @import("Presentation/Drawing.zig");
pub const Timer = @import("Presentation/Timer.zig");
pub const Notes = @import("Presentation/Notes.zig");
pub const Overview = @import("Presentation/Overview.zig");
pub const Audience = @import("Presentation/Audience.zig");
pub const Console = @import("Presentation/Console.zig");

pub const SlideBox = Transitions.SlideBox;

pub const Blank = enum(u8) { none, black, white };

const PendingTransition = struct {
    target_slide: usize,
    spec: Document.PageTransition,
    from_tex: *c.GdkTexture,
    from_box: SlideBox,

    fn deinit(self: PendingTransition) void {
        c.g_object_unref(self.from_tex);
    }
};

const MIN_CACHE_BYTES: usize = 128 * 1024 * 1024;
const MAX_CACHE_BYTES: usize = 512 * 1024 * 1024;
const IDLE_HIDE_MS: c.guint = 2500;
const JUMP_TIMEOUT_MS: c.guint = 2000;
const SCROLL_DEBOUNCE_US: i64 = 220_000;
const DRAG_THRESHOLD_SQ: f64 = 16.0; // 4px

allocator: Allocator,
io: Io,
owner: *Window,
doc: *Document,
renderer: *Renderer,
cache: ui.TextureCache,
completed: std.ArrayList(Renderer.CompletedRender) = .empty,

page_count: usize,
current_slide: usize,
rotation_deg: i32,
dark_mode: bool,
blank: Blank = .none,

default_transition: Transitions.DefaultKind,
use_pdf_transitions: bool,
transitions: Transitions = .{},
pending_transition: ?PendingTransition = null,
laser: Laser = .{},
drawing: Drawing,
timer: Timer = .{},
overview: Overview = .{},

audience: Audience,
console: ?*Console = null,
monitors_model: ?*c.GListModel = null,
audience_monitor_idx: usize = 0,
inhibit_cookie: c.guint = 0,

/// Timers & animation hooks
clock_timer: c.guint = 0,
idle_hide_timer: c.guint = 0,
laser_tick_id: c.guint = 0,
jump_timer: c.guint = 0,
jump_digits: [8]u8 = undefined,
jump_len: usize = 0,
last_scroll_us: i64 = 0,

/// Gesture state for unified modeless left-drag draw / click link and right-click/drag erase
drag_canvas: ?*c.GtkWidget = null,
drag_win: ?*c.GtkWindow = null,
drag_start_x: f64 = 0,
drag_start_y: f64 = 0,
drag_drawing: bool = false,
right_start_x: f64 = 0,
right_start_y: f64 = 0,
right_erased_any: bool = false,
/// Last observed pointer position so synthetic GTK enter/motion events don't wake the laser
last_pointer_canvas: ?*c.GtkWidget = null,
last_pointer_x: f64 = 0,
last_pointer_y: f64 = 0,
has_last_pointer: bool = false,

closing: bool = false,

pub fn start(owner: *Window) !*Presentation {
    const doc = owner.doc orelse return error.NoDocument;
    const n = doc.pageCount();
    if (n == 0) return error.EmptyDocument;

    owner.annotator.finishPending();

    const self = try owner.allocator.create(Presentation);
    errdefer owner.allocator.destroy(self);

    const renderer = try Renderer.init(owner.allocator, owner.io, doc, 2, &onRenderedIdle, self);
    errdefer renderer.deinit();

    const app = c.gtk_window_get_application(cast(*c.GtkWindow, owner.window)) orelse return error.NoApplication;

    self.* = .{
        .allocator = owner.allocator,
        .io = owner.io,
        .owner = owner,
        .doc = doc,
        .renderer = renderer,
        .cache = ui.TextureCache.init(owner.allocator, MIN_CACHE_BYTES),
        .page_count = n,
        .current_slide = @min(owner.currentPage(), n - 1),
        .rotation_deg = owner.layout.rotation_deg,
        .dark_mode = owner.dark_mode,
        .default_transition = settings.current.presentation_transition,
        .use_pdf_transitions = settings.current.presentation_use_pdf_transitions,
        .laser = .{
            .enabled = true,
            .trail_enabled = settings.current.presentation_laser_trail,
        },
        .drawing = Drawing.init(owner.allocator),
        .audience = undefined,
    };
    errdefer {
        self.cache.deinit();
        self.drawing.deinit();
    }

    self.audience = Audience.create(self, app);

    // Monitor discovery & placement
    var monitors: [16]*c.GdkMonitor = undefined;
    var mon_count: usize = 0;
    if (c.gdk_display_get_default()) |display| {
        if (c.gdk_display_get_monitors(display)) |model| {
            self.monitors_model = cast(*c.GListModel, c.g_object_ref(model));
            connect(model, "items-changed", &onMonitorsChanged, self);
            mon_count = listMonitors(model, &monitors);
        }
        if (mon_count >= 2) {
            const owner_mon = blk: {
                const native = c.gtk_widget_get_native(cast(*c.GtkWidget, owner.window)) orelse break :blk null;
                const surf = c.gtk_native_get_surface(native) orelse break :blk null;
                break :blk c.gdk_display_get_monitor_at_surface(display, surf);
            };
            self.audience_monitor_idx = 0;
            for (monitors[0..mon_count], 0..) |m, idx| {
                if (m != owner_mon) {
                    self.audience_monitor_idx = idx;
                    break;
                }
            }
            c.gtk_window_fullscreen_on_monitor(self.audience.window, monitors[self.audience_monitor_idx]);
        } else {
            c.gtk_window_fullscreen(self.audience.window);
        }
        for (monitors[0..mon_count]) |m| c.g_object_unref(m);
    } else {
        c.gtk_window_fullscreen(self.audience.window);
    }

    c.gtk_window_present(self.audience.window);
    // Start with cursor & laser hidden until the user actually moves the mouse
    ui.setCursor(self.audience.canvas, "none");

    // Automatically open Speaker Console when 2+ monitors are available
    if (mon_count >= 2) {
        self.console = Console.create(self, app) catch null;
    }

    // Inhibit screensaver/idle suspend during the presentation
    self.inhibit_cookie = c.gtk_application_inhibit(
        app,
        self.audience.window,
        c.GTK_APPLICATION_INHIBIT_IDLE,
        tr("Presenting slides"),
    );

    self.clock_timer = c.g_timeout_add_seconds(1, &onClockTick, self);
    self.audience.syncUi(self);
    self.queueRenders();
    return self;
}

pub fn destroy(self: *Presentation) void {
    self.closing = true;
    ui.removeSource(&self.clock_timer);
    ui.removeSource(&self.idle_hide_timer);
    ui.removeSource(&self.jump_timer);
    if (self.laser_tick_id != 0) {
        c.gtk_widget_remove_tick_callback(self.audience.canvas, self.laser_tick_id);
        self.laser_tick_id = 0;
    }
    if (self.inhibit_cookie != 0) {
        if (c.gtk_window_get_application(self.audience.window)) |app| {
            c.gtk_application_uninhibit(app, self.inhibit_cookie);
        }
        self.inhibit_cookie = 0;
    }
    if (self.monitors_model) |model| {
        _ = c.g_signal_handlers_disconnect_matched(model, c.G_SIGNAL_MATCH_DATA, 0, 0, null, null, self);
        c.g_object_unref(model);
        self.monitors_model = null;
    }

    self.overview.deinit();
    self.clearPendingTransition();
    self.transitions.deinit();
    if (self.console) |con| {
        self.console = null;
        con.destroy(self.allocator);
    }
    self.audience.deinit();

    // Ensure no GLib timeout could have been re-armed during window teardown
    ui.removeSource(&self.clock_timer);
    ui.removeSource(&self.idle_hide_timer);
    ui.removeSource(&self.jump_timer);

    self.renderer.deinit();
    self.cache.deinit();
    self.drawing.deinit();
    self.completed.deinit(self.allocator);
    self.allocator.destroy(self);
}

pub fn requestExit(self: *Presentation) void {
    if (self.closing) return;
    self.owner.stopPresentation();
}

pub fn documentChanged(self: *Presentation) void {
    const new_count = self.doc.pageCount();
    if (new_count == 0) return self.requestExit();
    self.page_count = new_count;
    if (self.current_slide >= new_count) self.current_slide = new_count - 1;
    self.overview.stop();
    self.clearPendingTransition();
    self.transitions.stop();
    self.cache.invalidateAll();
    self.renderer.invalidateContent();
    self.audience.syncUi(self);
    if (self.console) |con| {
        con.resetStrip(self.allocator, self);
        con.syncUi(self);
        con.refreshNotes(self);
    }
    self.queueRenders();
    self.queueDrawAll();
}

// ---- Navigation & Transitions ----

pub fn step(self: *Presentation, delta: isize) void {
    const cur: isize = @intCast(self.current_slide);
    const max: isize = @intCast(self.page_count - 1);
    const next: usize = @intCast(std.math.clamp(cur + delta, 0, max));
    if (next == self.current_slide) return;
    self.goTo(next, true);
}

pub fn goTo(self: *Presentation, target: usize, animate: bool) void {
    if (target >= self.page_count or target == self.current_slide) return;
    const prev = self.current_slide;
    const going_back = target < prev;

    self.drawing.endStroke();
    self.drag_drawing = false;
    self.clearPendingTransition();

    // Snapshot the currently displayed texture before cancelling any active transition
    const vp = self.audience.viewport();
    const from_eff = self.effectiveScale(prev, vp.w, vp.h, self.audience.surface_scale);
    const from_box = self.slideRect(prev, vp.w, vp.h);
    const from_tex = self.bestTexture(prev, from_eff) orelse self.audience.last_tex;
    const from_ref: ?*c.GdkTexture = if (from_tex) |t| cast(*c.GdkTexture, c.g_object_ref(t)) else null;
    defer if (from_ref) |r| c.g_object_unref(r);

    if (animate and self.blank == .none) {
        const pdf_trans = self.doc.pageTransition(if (going_back) prev else target);
        if (Transitions.resolve(pdf_trans, self.default_transition, self.use_pdf_transitions, going_back)) |spec| {
            const to_eff = self.effectiveScale(target, vp.w, vp.h, self.audience.surface_scale);
            const to_tex = self.bestTexture(target, to_eff);
            const to_box = self.slideRect(target, vp.w, vp.h);
            if (from_ref != null and to_tex != null) {
                self.audience.rememberTexture(to_tex.?, to_box);
                self.transitions.start(
                    self.audience.canvas,
                    spec,
                    from_ref.?,
                    from_box,
                    to_tex.?,
                    to_box,
                    onTransitionTick,
                    self,
                );
            } else if (from_ref != null) {
                // Target isn't rendered yet: hold previous slide and start transition once ready
                self.transitions.stop();
                self.pending_transition = .{
                    .target_slide = target,
                    .spec = spec,
                    .from_tex = cast(*c.GdkTexture, c.g_object_ref(from_ref.?)),
                    .from_box = from_box,
                };
            } else {
                self.transitions.stop();
            }
        } else {
            self.transitions.stop();
        }
    } else {
        self.transitions.stop();
    }

    self.current_slide = target;
    self.timer.onSlideAdvanced(c.g_get_monotonic_time());
    self.audience.syncUi(self);
    if (self.console) |con| {
        con.syncUi(self);
        con.refreshNotes(self);
        con.updateClockAndTimer(self);
    }
    self.queueRenders();
    self.queueDrawAll();
}

fn clearPendingTransition(self: *Presentation) void {
    if (self.pending_transition) |pt| {
        pt.deinit();
        self.pending_transition = null;
    }
}

fn maybeStartPendingTransition(self: *Presentation) void {
    const pt = self.pending_transition orelse return;
    if (pt.target_slide != self.current_slide or self.blank != .none) {
        self.clearPendingTransition();
        return;
    }
    const vp = self.audience.viewport();
    const to_eff = self.effectiveScale(self.current_slide, vp.w, vp.h, self.audience.surface_scale);
    const to_tex = self.bestTexture(self.current_slide, to_eff) orelse return;
    const to_box = self.slideRect(self.current_slide, vp.w, vp.h);

    self.pending_transition = null;
    defer pt.deinit();

    self.audience.rememberTexture(to_tex, to_box);
    self.transitions.start(
        self.audience.canvas,
        pt.spec,
        pt.from_tex,
        pt.from_box,
        to_tex,
        to_box,
        onTransitionTick,
        self,
    );
}

fn onTransitionTick(userdata: ?*anyopaque) void {
    const self = cast(*Presentation, userdata orelse return);
    self.audience.queueDraw();
}

// ---- Controls & Settings ----

pub fn toggleBlank(self: *Presentation, target: Blank) void {
    self.blank = if (self.blank == target) .none else target;
    self.clearPendingTransition();
    self.transitions.stop();
    self.audience.syncUi(self);
    if (self.console) |con| con.syncUi(self);
    self.queueDrawAll();
}

pub fn setLaserEnabled(self: *Presentation, on: bool) void {
    if (self.laser.enabled == on) return;
    self.laser.enabled = on;
    if (!on) {
        self.laser.hide();
        self.laser.clearTrail();
        ui.setCursor(self.audience.canvas, null);
        if (self.console) |con| ui.setCursor(con.current_canvas, null);
    }
    self.audience.syncUi(self);
    if (self.console) |con| con.syncUi(self);
    self.queueDrawAll();
}

pub fn setLaserTrail(self: *Presentation, on: bool) void {
    self.laser.trail_enabled = on;
    if (!on) self.laser.clearTrail();
    settings.setPresentationLaserTrail(on);
    self.queueDrawAll();
}

pub fn setDefaultTransition(self: *Presentation, kind: Transitions.DefaultKind) void {
    self.default_transition = kind;
    settings.setPresentationTransition(kind);
}

pub fn setUsePdfTransitions(self: *Presentation, on: bool) void {
    self.use_pdf_transitions = on;
    settings.setPresentationUsePdfTransitions(on);
}

pub fn undoDrawing(self: *Presentation) void {
    if (!self.drawing.undo(self.current_slide)) return;
    self.syncDrawUi();
    self.queueDrawAll();
}

pub fn clearDrawings(self: *Presentation) void {
    if (!self.drawing.clearSlide(self.current_slide)) return;
    self.syncDrawUi();
    self.queueDrawAll();
}

pub fn syncDrawUi(self: *Presentation) void {
    self.audience.syncUi(self);
    if (self.console) |con| con.syncUi(self);
}

pub fn toggleTimer(self: *Presentation) void {
    self.timer.toggle(c.g_get_monotonic_time());
    if (self.console) |con| con.updateClockAndTimer(self);
}

pub fn resetTimer(self: *Presentation) void {
    self.timer.reset();
    if (self.console) |con| con.updateClockAndTimer(self);
}

pub fn adjustNotesSize(self: *Presentation, delta: i8) void {
    const cur: i16 = settings.current.presentation_notes_size;
    const next: u8 = @intCast(std.math.clamp(cur + delta, 10, 36));
    settings.setPresentationNotesSize(next);
    if (self.console) |con| {
        con.syncUi(self);
        con.refreshNotes(self);
    }
}

pub fn toggleConsole(self: *Presentation) void {
    if (self.console != null) {
        self.closeConsole();
    } else {
        const app = c.gtk_window_get_application(self.audience.window) orelse return;
        self.console = Console.create(self, app) catch return;
        self.queueRenders();
    }
}

pub fn closeConsole(self: *Presentation) void {
    if (self.console) |con| {
        if (self.overview.host == con.overview_canvas) self.overview.stop();
        self.console = null;
        con.destroy(self.allocator);
    }
}

pub fn toggleOverview(self: *Presentation) void {
    if (self.overview.isOpen()) {
        self.closeOverview(self.current_slide, false);
    } else {
        self.openOverview();
    }
}

pub fn openOverview(self: *Presentation) void {
    self.hidePointer();
    self.audience.hideHudNow();
    self.transitions.stop();
    self.clearPendingTransition();
    // Dual-monitor (Console open): keep Audience untouched and open overview in Console
    if (self.console) |con| {
        const hero = con.heroBoxInOverview(self);
        self.overview.open(self, con.overview_canvas, hero);
    } else {
        const vp = self.audience.viewport();
        const hero = self.slideRect(self.current_slide, vp.w, vp.h);
        self.overview.open(self, self.audience.overview_canvas, hero);
    }
}

pub fn closeOverview(self: *Presentation, target: usize, commit: bool) void {
    const hero: SlideBox = if (self.console) |con| blk: {
        if (self.overview.host == con.overview_canvas) break :blk con.heroBoxInOverview(self);
        const vp = self.audience.viewport();
        break :blk self.slideRect(target, vp.w, vp.h);
    } else blk: {
        const vp = self.audience.viewport();
        break :blk self.slideRect(target, vp.w, vp.h);
    };
    self.overview.close(self, target, commit, hero);
}

pub fn monitorCount(self: *const Presentation) usize {
    const model = self.monitors_model orelse return 1;
    return @intCast(c.g_list_model_get_n_items(model));
}

pub fn swapScreens(self: *Presentation) void {
    const model = self.monitors_model orelse return;
    var monitors: [16]*c.GdkMonitor = undefined;
    const count = listMonitors(model, &monitors);
    defer for (monitors[0..count]) |m| c.g_object_unref(m);
    if (count < 2) return;

    self.audience_monitor_idx = (self.audience_monitor_idx + 1) % count;
    c.gtk_window_unfullscreen(self.audience.window);
    c.gtk_window_fullscreen_on_monitor(self.audience.window, monitors[self.audience_monitor_idx]);
    if (self.console) |con| c.gtk_window_present(cast(*c.GtkWindow, con.window));
}

fn listMonitors(model: *c.GListModel, out: *[16]*c.GdkMonitor) usize {
    const n: usize = @intCast(c.g_list_model_get_n_items(model));
    var count: usize = 0;
    for (0..@min(n, out.len)) |i| {
        const item = c.g_list_model_get_item(model, @intCast(i)) orelse continue;
        out[count] = cast(*c.GdkMonitor, item);
        count += 1;
    }
    return count;
}

fn onMonitorsChanged(_: *c.GListModel, _: c.guint, _: c.guint, _: c.guint, userdata: ?*anyopaque) callconv(.c) void {
    const self = cast(*Presentation, userdata orelse return);
    const count = self.monitorCount();
    if (count > 0 and self.audience_monitor_idx >= count) self.audience_monitor_idx = 0;
    if (self.console) |con| con.syncUi(self);
}

// ---- Geometry & Rendering ----

pub fn pageSizeRotated(self: *const Presentation, page: usize) struct { w: f32, h: f32 } {
    const sz = self.doc.page_sizes[@min(page, self.doc.page_sizes.len - 1)];
    const swapped = self.rotation_deg == 90 or self.rotation_deg == 270;
    return .{
        .w = @max(1.0, if (swapped) sz.height else sz.width),
        .h = @max(1.0, if (swapped) sz.width else sz.height),
    };
}

pub fn slideRect(self: *const Presentation, page: usize, vp_w: f32, vp_h: f32) SlideBox {
    const sz = self.pageSizeRotated(page);
    const scale = @min(vp_w / sz.w, vp_h / sz.h);
    const sw = sz.w * scale;
    const sh = sz.h * scale;
    return .{
        .x = (vp_w - sw) * 0.5,
        .y = (vp_h - sh) * 0.5,
        .w = sw,
        .h = sh,
    };
}

pub fn effectiveScale(self: *const Presentation, page: usize, vp_w: f32, vp_h: f32, surface_scale: f64) f32 {
    const sz = self.pageSizeRotated(page);
    const box = self.slideRect(page, vp_w, vp_h);
    return (box.w / sz.w) * @as(f32, @floatCast(@max(1.0, surface_scale)));
}

pub fn cacheKey(self: *const Presentation, page: usize, eff_scale: f32) CacheKey {
    const sk: u32 = @max(1, @as(u32, @intFromFloat(@round(@max(0.01, eff_scale) * 1000.0))));
    return .{
        .page_index = page,
        .scale_key = sk,
        .rotation_deg = @intCast(@mod(self.rotation_deg, 360)),
        .dark = self.dark_mode,
    };
}

fn bestTexture(self: *Presentation, page: usize, eff_scale: f32) ?*c.GdkTexture {
    const key = self.cacheKey(page, eff_scale);
    if (self.cache.get(key)) |t| return t;
    if (self.cache.getBestFallback(key)) |fb| {
        // Avoid using tiny filmstrip thumbnails as full-screen transition frames
        if (fb.scale_key * 2 >= key.scale_key) return fb.handle;
    }
    return null;
}

pub fn queueRenders(self: *Presentation) void {
    var q = self.renderer.queue(.view, &self.cache, self.current_slide, 0);
    defer q.end();

    // Audience: skip until allocated (avoids caching junk 1×1 white textures before fullscreen layout)
    if (self.audience.hasAllocation()) {
        const vp = self.audience.viewport();
        // Size cache to hold at least 8 full-res audience slides (important for 4K / HiDPI)
        const s: f64 = @max(1.0, self.audience.surface_scale);
        const px_w: usize = @intFromFloat(@ceil(@as(f64, vp.w) * s));
        const px_h: usize = @intFromFloat(@ceil(@as(f64, vp.h) * s));
        const slide_bytes: usize = px_w *| px_h *| 4;
        self.cache.max_bytes = std.math.clamp(slide_bytes *| 8, MIN_CACHE_BYTES, MAX_CACHE_BYTES);

        const targets = [_]?usize{
            self.current_slide,
            if (self.current_slide + 1 < self.page_count) self.current_slide + 1 else null,
            if (self.current_slide > 0) self.current_slide - 1 else null,
            if (self.current_slide + 2 < self.page_count) self.current_slide + 2 else null,
        };
        for (targets) |opt| {
            const p = opt orelse continue;
            const eff = self.effectiveScale(p, vp.w, vp.h, self.audience.surface_scale);
            q.page(p, self.cacheKey(p, eff), eff, null);
        }
    }

    // Console current & next previews (also skip until allocated)
    if (self.console) |con| {
        const cvp = Canvas.getViewport(con.current_canvas);
        if (cvp.w > 24 and cvp.h > 24) {
            const cw: f32 = @floatFromInt(cvp.w - 24);
            const ch: f32 = @floatFromInt(cvp.h - 24);
            const ceff = self.effectiveScale(self.current_slide, cw, ch, con.surface_scale);
            q.page(self.current_slide, self.cacheKey(self.current_slide, ceff), ceff, null);
        }

        if (self.current_slide + 1 < self.page_count) {
            const nvp = Canvas.getViewport(con.next_canvas);
            if (nvp.w > 12 and nvp.h > 12) {
                const nw: f32 = @floatFromInt(nvp.w - 12);
                const nh: f32 = @floatFromInt(nvp.h - 12);
                const neff = self.effectiveScale(self.current_slide + 1, nw, nh, con.surface_scale);
                q.page(self.current_slide + 1, self.cacheKey(self.current_slide + 1, neff), neff, null);
            }
        }
    }
}

pub fn queueStripThumbs(self: *Presentation) void {
    const con = self.console orelse return;
    var q = self.renderer.queue(.thumb, &self.cache, self.current_slide, 20);
    defer q.end();
    const limit = @min(self.page_count, 60);
    for (0..limit) |p| {
        const eff = self.effectiveScale(p, 112.0, 68.0, con.surface_scale);
        q.page(p, self.cacheKey(p, eff), eff, null);
    }
}

fn onRenderedIdle(userdata: ?*anyopaque) callconv(.c) void {
    const self = cast(*Presentation, userdata orelse return);
    if (self.closing) return;
    const res = PagePane.drainCompleted(self.renderer, &self.completed, &self.cache, &self.cache, {}, null);
    if (res.dropped_stale) self.queueRenders();
    if (res.view) self.maybeStartPendingTransition();
    if (res.view or res.thumbs) {
        self.queueDrawAll();
        self.overview.queueDraw();
    }
}

pub fn queueDrawAll(self: *Presentation) void {
    self.audience.queueDraw();
    if (self.console) |con| con.queueDraw();
}

// ---- Laser Trail Tick & Idle Hide ----

pub fn ensureLaserTick(self: *Presentation) void {
    if (self.laser_tick_id != 0 or self.closing) return;
    self.laser_tick_id = c.gtk_widget_add_tick_callback(self.audience.canvas, &onLaserTick, self, null);
}

fn onLaserTick(_: ?*c.GtkWidget, _: ?*c.GdkFrameClock, userdata: ?*anyopaque) callconv(.c) c.gboolean {
    const self = cast(*Presentation, userdata orelse return c.G_SOURCE_REMOVE);
    const keep = self.laser.enabled and self.laser.trail_enabled and self.laser.prune(c.g_get_monotonic_time());
    self.queueDrawAll();
    if (!keep) {
        self.laser_tick_id = 0;
        return c.G_SOURCE_REMOVE;
    }
    return @intFromBool(c.G_SOURCE_CONTINUE);
}

fn bumpIdleHide(self: *Presentation) void {
    ui.removeSource(&self.idle_hide_timer);
    self.idle_hide_timer = c.g_timeout_add(IDLE_HIDE_MS, &onIdleHideTimeout, self);
}

fn onIdleHideTimeout(userdata: ?*anyopaque) callconv(.c) c.gboolean {
    const self = cast(*Presentation, userdata orelse return c.G_SOURCE_REMOVE);
    self.idle_hide_timer = 0;
    if (self.drawing.isDrawing()) return c.G_SOURCE_REMOVE;
    self.laser.hide();
    ui.setCursor(self.audience.canvas, "none");
    self.queueDrawAll();
    return c.G_SOURCE_REMOVE;
}

fn onClockTick(userdata: ?*anyopaque) callconv(.c) c.gboolean {
    const self = cast(*Presentation, userdata orelse return c.G_SOURCE_REMOVE);
    if (self.console) |con| con.updateClockAndTimer(self);
    return @intFromBool(c.G_SOURCE_CONTINUE);
}

// ---- Unified Slide Pointer / Draw / Erase / Link / Scroll Controllers ----

pub fn attachSlideControllers(self: *Presentation, canvas: *c.GtkWidget, win: *c.GtkWindow) void {
    c.g_object_set_data(cast(*c.GObject, canvas), "tpz-win", win);

    const motion = c.gtk_event_controller_motion_new().?;
    connect(motion, "motion", &onSlideMotion, self);
    connect(motion, "enter", &onSlideEnter, self);
    connect(motion, "leave", &onSlideLeave, self);
    c.gtk_widget_add_controller(canvas, motion);

    _ = ui.onDrag(canvas, c.GDK_BUTTON_PRIMARY, &onLeftBegin, &onLeftUpdate, &onLeftEnd, self);
    _ = ui.onDrag(canvas, c.GDK_BUTTON_SECONDARY, &onRightBegin, &onRightUpdate, &onRightEnd, self);

    const scroll = c.gtk_event_controller_scroll_new(c.GTK_EVENT_CONTROLLER_SCROLL_VERTICAL).?;
    connect(scroll, "scroll", &onSlideScroll, self);
    c.gtk_widget_add_controller(canvas, scroll);
}

fn canvasSlideBox(self: *const Presentation, canvas: *c.GtkWidget) SlideBox {
    const vp = Canvas.getViewport(canvas);
    const w: f32 = @floatFromInt(@max(vp.w, 1));
    const h: f32 = @floatFromInt(@max(vp.h, 1));
    if (self.console) |con| {
        if (canvas == con.current_canvas) return Console.currentSlideBox(self, w, h);
    }
    return self.slideRect(self.current_slide, w, h);
}

fn hidePointer(self: *Presentation) void {
    ui.removeSource(&self.idle_hide_timer);
    const was_visible = self.laser.active or self.laser.len > 0;
    self.laser.hide();
    self.laser.clearTrail();
    ui.setCursor(self.audience.canvas, "none");
    if (was_visible) self.queueDrawAll();
}

fn onSlideEnter(ctrl: *c.GtkEventControllerMotion, x: f64, y: f64, userdata: ?*anyopaque) callconv(.c) void {
    const self = cast(*Presentation, userdata orelse return);
    if (self.closing) return;
    const canvas = c.gtk_event_controller_get_widget(cast(*c.GtkEventController, ctrl)) orelse return;
    // Record entry position without waking the laser (avoids synthetic enter on map/focus/slide change)
    self.last_pointer_canvas = canvas;
    self.last_pointer_x = x;
    self.last_pointer_y = y;
    self.has_last_pointer = true;
}

fn onSlideMotion(ctrl: *c.GtkEventControllerMotion, x: f64, y: f64, userdata: ?*anyopaque) callconv(.c) void {
    const self = cast(*Presentation, userdata orelse return);
    if (self.closing) return;
    const canvas = c.gtk_event_controller_get_widget(cast(*c.GtkEventController, ctrl)) orelse return;
    if (canvas == self.audience.canvas and self.blank != .none) return;

    // Ignore synthetic zero-delta motion events emitted on focus/layout/redraw changes
    if (self.has_last_pointer and self.last_pointer_canvas == canvas and
        @abs(x - self.last_pointer_x) < 0.5 and @abs(y - self.last_pointer_y) < 0.5)
    {
        return;
    }
    self.last_pointer_canvas = canvas;
    self.last_pointer_x = x;
    self.last_pointer_y = y;
    self.has_last_pointer = true;

    const box = self.canvasSlideBox(canvas);

    if (Laser.toNormalized(x, y, box)) |n| {
        self.laser.move(n[0], n[1], c.g_get_monotonic_time());
        self.bumpIdleHide();
        if (self.laser.enabled) {
            ui.setCursor(canvas, "none");
            if (self.laser.trail_enabled) self.ensureLaserTick();
        } else {
            ui.setCursor(canvas, if (self.linkAt(n[0], n[1]) != null) "pointer" else null);
        }
        self.queueDrawAll();
    } else {
        self.laser.hide();
        ui.setCursor(canvas, null);
        self.queueDrawAll();
    }
}

fn onSlideLeave(_: *c.GtkEventControllerMotion, userdata: ?*anyopaque) callconv(.c) void {
    const self = cast(*Presentation, userdata orelse return);
    if (self.closing) return;
    self.has_last_pointer = false;
    self.last_pointer_canvas = null;
    self.laser.hide();
    self.queueDrawAll();
}

fn onLeftBegin(gesture: *c.GtkGestureDrag, x: f64, y: f64, userdata: ?*anyopaque) callconv(.c) void {
    const self = cast(*Presentation, userdata orelse return);
    if (self.closing) return;
    const canvas = c.gtk_event_controller_get_widget(cast(*c.GtkEventController, gesture)) orelse return;
    if (canvas == self.audience.canvas and self.blank != .none) return;
    self.drag_canvas = canvas;
    self.drag_win = if (c.g_object_get_data(cast(*c.GObject, canvas), "tpz-win")) |w| cast(*c.GtkWindow, w) else null;
    self.drag_start_x = x;
    self.drag_start_y = y;
    self.drag_drawing = false;
}

fn onLeftUpdate(_: *c.GtkGestureDrag, off_x: f64, off_y: f64, userdata: ?*anyopaque) callconv(.c) void {
    const self = cast(*Presentation, userdata orelse return);
    const canvas = self.drag_canvas orelse return;
    const box = self.canvasSlideBox(canvas);

    if (!self.drag_drawing and (off_x * off_x + off_y * off_y) >= DRAG_THRESHOLD_SQ) {
        if (Laser.toNormalized(self.drag_start_x, self.drag_start_y, box)) |start_n| {
            self.drag_drawing = true;
            self.drawing.beginStroke(self.current_slide, start_n[0], start_n[1]);
            self.syncDrawUi();
        }
    }
    if (self.drag_drawing) {
        const px = self.drag_start_x + off_x;
        const py = self.drag_start_y + off_y;
        const nx = std.math.clamp((@as(f32, @floatCast(px)) - box.x) / @max(1.0, box.w), 0.0, 1.0);
        const ny = std.math.clamp((@as(f32, @floatCast(py)) - box.y) / @max(1.0, box.h), 0.0, 1.0);
        _ = self.drawing.appendPoint(nx, ny);
        self.laser.move(nx, ny, c.g_get_monotonic_time());
        self.queueDrawAll();
    }
}

fn onLeftEnd(_: *c.GtkGestureDrag, _: f64, _: f64, userdata: ?*anyopaque) callconv(.c) void {
    const self = cast(*Presentation, userdata orelse return);
    const canvas = self.drag_canvas;
    const win = self.drag_win;
    self.drag_canvas = null;
    self.drag_win = null;

    if (self.drag_drawing) {
        self.drawing.endStroke();
        self.drag_drawing = false;
        self.syncDrawUi();
        self.queueDrawAll();
        return;
    }

    // Stationary left click: follow PDF link if one sits under the pointer
    if (canvas) |cv| {
        const box = self.canvasSlideBox(cv);
        if (Laser.toNormalized(self.drag_start_x, self.drag_start_y, box)) |n| {
            if (self.linkAt(n[0], n[1])) |lnk| {
                switch (lnk.target) {
                    .internal => |dest| self.goTo(dest.page, true),
                    .external => |uri| ui.launchUri(win, uri.ptr),
                }
            }
        }
    }
}

fn onRightBegin(gesture: *c.GtkGestureDrag, x: f64, y: f64, userdata: ?*anyopaque) callconv(.c) void {
    const self = cast(*Presentation, userdata orelse return);
    if (self.closing) return;
    const canvas = c.gtk_event_controller_get_widget(cast(*c.GtkEventController, gesture)) orelse return;
    if (canvas == self.audience.canvas and self.blank != .none) return;
    self.right_start_x = x;
    self.right_start_y = y;
    self.right_erased_any = false;
    const box = self.canvasSlideBox(canvas);
    if (Laser.toNormalized(x, y, box)) |n| {
        if (self.drawing.hitErase(self.current_slide, n[0], n[1], Drawing.ERASE_RADIUS)) {
            self.right_erased_any = true;
            self.syncDrawUi();
            self.queueDrawAll();
        }
    }
}

fn onRightUpdate(gesture: *c.GtkGestureDrag, off_x: f64, off_y: f64, userdata: ?*anyopaque) callconv(.c) void {
    const self = cast(*Presentation, userdata orelse return);
    const canvas = c.gtk_event_controller_get_widget(cast(*c.GtkEventController, gesture)) orelse return;
    const box = self.canvasSlideBox(canvas);
    if (Laser.toNormalized(self.right_start_x + off_x, self.right_start_y + off_y, box)) |n| {
        if (self.drawing.hitErase(self.current_slide, n[0], n[1], Drawing.ERASE_RADIUS)) {
            self.right_erased_any = true;
            self.syncDrawUi();
            self.queueDrawAll();
        }
    }
}

fn onRightEnd(_: *c.GtkGestureDrag, off_x: f64, off_y: f64, userdata: ?*anyopaque) callconv(.c) void {
    const self = cast(*Presentation, userdata orelse return);
    // Plain right-click on empty space deletes the most recent stroke (quick undo)
    if (!self.right_erased_any and (off_x * off_x + off_y * off_y) < 36.0) {
        self.undoDrawing();
    }
}

fn onSlideScroll(_: *c.GtkEventControllerScroll, _: f64, dy: f64, userdata: ?*anyopaque) callconv(.c) c.gboolean {
    const self = cast(*Presentation, userdata orelse return 0);
    if (self.closing) return 0;
    if (@abs(dy) < 0.05) return 0;
    const now = c.g_get_monotonic_time();
    if (now - self.last_scroll_us < SCROLL_DEBOUNCE_US) return 1;
    self.last_scroll_us = now;
    self.step(if (dy > 0) 1 else -1);
    return 1;
}

/// Hit-test PDF links on `current_slide` at normalized slide coordinate `(nx, ny)`.
fn linkAt(self: *const Presentation, nx: f32, ny: f32) ?Document.PageLink {
    const sz = self.doc.page_sizes[@min(self.current_slide, self.doc.page_sizes.len - 1)];
    const rot = @mod(self.rotation_deg, 360);
    const pt: [2]f32 = switch (rot) {
        90 => .{ ny * sz.width, (1.0 - nx) * sz.height },
        180 => .{ (1.0 - nx) * sz.width, (1.0 - ny) * sz.height },
        270 => .{ (1.0 - ny) * sz.width, nx * sz.height },
        else => .{ nx * sz.width, ny * sz.height },
    };
    for (self.doc.getPageLinks(self.current_slide)) |lnk| {
        if (pt[0] >= lnk.rect.x0 and pt[0] <= lnk.rect.x1 and pt[1] >= lnk.rect.y0 and pt[1] <= lnk.rect.y1) {
            return lnk;
        }
    }
    return null;
}

// ---- Shared Keyboard Dispatch (both Audience & Console) ----

pub fn onKeyPressed(
    ctrl: *c.GtkEventControllerKey,
    keyval: c.guint,
    _: c.guint,
    state: c.GdkModifierType,
    userdata: ?*anyopaque,
) callconv(.c) c.gboolean {
    const self = cast(*Presentation, userdata orelse return 0);
    if (self.closing) return 0;
    if (self.overview.handleKey(self, keyval)) return 1;
    // Don't hijack typing inside the jump-to-slide popover entry
    if (c.gtk_event_controller_get_widget(cast(*c.GtkEventController, ctrl))) |w| {
        if (ui.isA(w, c.gtk_window_get_type())) {
            if (c.gtk_window_get_focus(cast(*c.GtkWindow, w))) |f| {
                if (ui.isA(f, c.gtk_editable_get_type())) return 0;
            }
        }
    }

    const ctrl_mod = (state & c.GDK_CONTROL_MASK) != 0;

    // Ctrl+Z: undo last drawing stroke
    if (ctrl_mod and (keyval == c.GDK_KEY_z or keyval == c.GDK_KEY_Z)) {
        self.undoDrawing();
        return 1;
    }

    // Multi-digit jump to slide (0..9 + Return)
    if (!ctrl_mod and keyval >= c.GDK_KEY_0 and keyval <= c.GDK_KEY_9) {
        self.pushJumpDigit(@intCast('0' + (keyval - c.GDK_KEY_0)));
        return 1;
    }
    if (!ctrl_mod and keyval >= c.GDK_KEY_KP_0 and keyval <= c.GDK_KEY_KP_9) {
        self.pushJumpDigit(@intCast('0' + (keyval - c.GDK_KEY_KP_0)));
        return 1;
    }
    if (self.jump_len > 0) {
        if (keyval == c.GDK_KEY_Return or keyval == c.GDK_KEY_KP_Enter) {
            self.commitJumpDigits();
            return 1;
        }
        if (keyval == c.GDK_KEY_BackSpace) {
            self.jump_len -= 1;
            self.audience.showJumpDigits(self.jump_digits[0..self.jump_len]);
            return 1;
        }
        if (keyval == c.GDK_KEY_Escape) {
            self.clearJumpDigits();
            return 1;
        }
    }

    switch (keyval) {
        c.GDK_KEY_Tab, c.GDK_KEY_ISO_Left_Tab => {
            self.toggleOverview();
            return 1;
        },
        c.GDK_KEY_Escape, c.GDK_KEY_F5, c.GDK_KEY_q, c.GDK_KEY_Q => {
            self.requestExit();
            return 1;
        },
        c.GDK_KEY_Right, c.GDK_KEY_Down, c.GDK_KEY_Page_Down, c.GDK_KEY_space, c.GDK_KEY_Return, c.GDK_KEY_KP_Enter, c.GDK_KEY_n, c.GDK_KEY_N => {
            self.hidePointer();
            self.step(1);
            return 1;
        },
        c.GDK_KEY_Left, c.GDK_KEY_Up, c.GDK_KEY_Page_Up, c.GDK_KEY_BackSpace, c.GDK_KEY_p, c.GDK_KEY_P => {
            self.hidePointer();
            self.step(-1);
            return 1;
        },
        c.GDK_KEY_Home => {
            self.hidePointer();
            self.goTo(0, true);
            return 1;
        },
        c.GDK_KEY_End => {
            self.hidePointer();
            self.goTo(self.page_count - 1, true);
            return 1;
        },
        c.GDK_KEY_l, c.GDK_KEY_L => {
            self.setLaserEnabled(!self.laser.enabled);
            return 1;
        },
        c.GDK_KEY_c, c.GDK_KEY_C => {
            self.clearDrawings();
            return 1;
        },
        c.GDK_KEY_b, c.GDK_KEY_B, c.GDK_KEY_period => {
            self.toggleBlank(.black);
            return 1;
        },
        c.GDK_KEY_w, c.GDK_KEY_W, c.GDK_KEY_comma => {
            self.toggleBlank(.white);
            return 1;
        },
        c.GDK_KEY_s, c.GDK_KEY_S => {
            self.toggleConsole();
            return 1;
        },
        c.GDK_KEY_x, c.GDK_KEY_X => {
            self.swapScreens();
            return 1;
        },
        c.GDK_KEY_t, c.GDK_KEY_T => {
            self.toggleTimer();
            return 1;
        },
        c.GDK_KEY_r, c.GDK_KEY_R => {
            self.resetTimer();
            return 1;
        },
        c.GDK_KEY_i, c.GDK_KEY_I => {
            self.dark_mode = !self.dark_mode;
            self.transitions.stop();
            self.queueRenders();
            self.queueDrawAll();
            return 1;
        },
        else => return 0,
    }
}

fn pushJumpDigit(self: *Presentation, ch: u8) void {
    if (self.jump_len < self.jump_digits.len) {
        self.jump_digits[self.jump_len] = ch;
        self.jump_len += 1;
    }
    self.audience.showJumpDigits(self.jump_digits[0..self.jump_len]);
    ui.removeSource(&self.jump_timer);
    self.jump_timer = c.g_timeout_add(JUMP_TIMEOUT_MS, &onJumpTimeout, self);
}

fn commitJumpDigits(self: *Presentation) void {
    const num = std.fmt.parseInt(usize, self.jump_digits[0..self.jump_len], 10) catch 0;
    self.clearJumpDigits();
    self.hidePointer();
    if (num >= 1 and num <= self.page_count) self.goTo(num - 1, true);
}

fn clearJumpDigits(self: *Presentation) void {
    self.jump_len = 0;
    ui.removeSource(&self.jump_timer);
    self.audience.showJumpDigits("");
}

fn onJumpTimeout(userdata: ?*anyopaque) callconv(.c) c.gboolean {
    const self = cast(*Presentation, userdata orelse return c.G_SOURCE_REMOVE);
    self.jump_timer = 0;
    self.clearJumpDigits();
    return c.G_SOURCE_REMOVE;
}

test {
    _ = Transitions;
    _ = Laser;
    _ = Drawing;
    _ = Timer;
    _ = Notes;
    _ = Overview;
}
