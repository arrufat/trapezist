//! Presentation mode session coordinator: owns dedicated Renderer & TextureCache,
//! fullscreen Audience window, optional Speaker Console, transitions, laser, drawing, and timer.
const Presentation = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const c = @import("c");

const Document = @import("core").Document;
const CacheKey = @import("core").cache.CacheKey;
const geometry = @import("core").geometry;
const Window = @import("Window.zig");
const Renderer = @import("Renderer.zig");
const PagePane = @import("PagePane.zig");
const Canvas = @import("Canvas.zig");
const draw = @import("draw.zig");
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

/// Timers & animation hooks; the clock runs while there's a console
clock_timer: c.guint = 0,
idle_hide_timer: c.guint = 0,
laser_tick_id: c.guint = 0,
jump_timer: c.guint = 0,
jump_digits: [8]u8 = undefined,
jump_len: usize = 0,
last_scroll_us: i64 = 0,

/// Gesture state for unified modeless left-drag draw / click link and right-click/drag erase
drag_canvas: ?*c.GtkWidget = null,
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
    if (mon_count >= 2) self.openConsole(app);

    // Inhibit screensaver/idle suspend during the presentation
    self.inhibit_cookie = c.gtk_application_inhibit(
        app,
        self.audience.window,
        c.GTK_APPLICATION_INHIBIT_IDLE,
        tr("Presenting slides"),
    );

    self.audience.syncUi(self);
    self.queueRenders();
    return self;
}

pub fn destroy(self: *Presentation) void {
    self.closing = true;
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

    self.overview.stop();
    self.clearPendingTransition();
    self.transitions.stop();
    self.closeConsole();
    self.audience.deinit();

    // After the windows, as signals fired while destroying them may start these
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

/// Follow a change of the document made in the main window
pub fn documentChanged(self: *Presentation, change: Document.Change) void {
    switch (change) {
        .pages, .drawing => |pages| for (pages) |p| self.cache.invalidatePage(p),
        .all_pages => self.cache.invalidateAll(),
        .layout => if (!self.followPages()) return self.requestExit(),
        .metadata, .outline, .labels, .attachments => return,
    }
    self.renderer.invalidateContent();
    if (change != .drawing) {
        if (self.console) |con| con.refreshNotes(self);
    }
    self.queueRenders();
    self.overview.queueVisibleThumbs(self);
    self.queueDrawAll();
}

/// Keep the slide shown, renderings and strokes with their pages; false when none are left
fn followPages(self: *Presentation) bool {
    self.page_count = self.doc.pageCount();
    if (self.page_count == 0) return false;
    self.overview.stop();
    self.clearPendingTransition();
    self.transitions.stop();
    self.drawing.endStroke();
    self.drag_drawing = false;

    self.cache.remapPages(self.doc.render_map);
    var slide = self.current_slide;
    if (self.doc.page_map) |map| {
        self.drawing.remapPages(map);
        if (slide < map.len) slide = map[slide] orelse slide;
    }
    self.current_slide = @min(slide, self.page_count - 1);
    self.syncUi();
    return true;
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

    if (animate and self.blank == .none) {
        const pdf_trans = if (settings.current.presentation_use_pdf_transitions)
            self.doc.pageTransition(if (going_back) prev else target)
        else
            null;
        if (Transitions.resolve(pdf_trans, settings.current.presentation_transition, going_back)) |spec| {
            const vp = self.audience.viewport();
            const from_eff = self.effectiveScale(prev, vp.w, vp.h, self.audience.surface_scale);
            if (self.bestTexture(prev, from_eff) orelse self.audience.last_tex) |from_tex| {
                self.pending_transition = .{
                    .spec = spec,
                    .from_tex = cast(*c.GdkTexture, c.g_object_ref(from_tex)),
                    .from_box = self.fitSlide(prev, vp),
                };
            }
        }
    }

    self.transitions.stop();
    self.current_slide = target;
    // Now if the target is rendered, or once it is, holding the previous slide until then
    self.maybeStartPendingTransition();

    self.timer.onSlideAdvanced(c.g_get_monotonic_time());
    self.syncUi();
    if (self.console) |con| {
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
    const vp = self.audience.viewport();
    const to_eff = self.effectiveScale(self.current_slide, vp.w, vp.h, self.audience.surface_scale);
    const to_tex = self.bestTexture(self.current_slide, to_eff) orelse return;
    const to_box = self.fitSlide(self.current_slide, vp);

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
    );
}

// ---- Controls & Settings ----

pub fn toggleBlank(self: *Presentation, target: Blank) void {
    self.blank = if (self.blank == target) .none else target;
    self.clearPendingTransition();
    self.transitions.stop();
    self.syncUi();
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
    self.syncUi();
    self.queueDrawAll();
}

pub fn setLaserTrail(self: *Presentation, on: bool) void {
    self.laser.trail_enabled = on;
    if (!on) self.laser.clearTrail();
    settings.setPresentationLaserTrail(on);
    self.queueDrawAll();
}

pub fn undoDrawing(self: *Presentation) void {
    if (!self.drawing.undo(self.current_slide)) return;
    self.syncUi();
    self.queueDrawAll();
}

pub fn clearDrawings(self: *Presentation) void {
    if (!self.drawing.clearSlide(self.current_slide)) return;
    self.syncUi();
    self.queueDrawAll();
}

pub fn syncUi(self: *Presentation) void {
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
    settings.setPresentationNotesSize(@as(i32, settings.current.presentation_notes_size) + delta);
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
        self.openConsole(app);
        self.queueRenders();
    }
}

fn openConsole(self: *Presentation, app: *c.GtkApplication) void {
    self.console = Console.create(self, app) catch return;
    self.clock_timer = c.g_timeout_add_seconds(1, &onClockTick, self);
}

pub fn closeConsole(self: *Presentation) void {
    if (self.console) |con| {
        if (self.overview.host == con.overview_canvas) self.overview.stop();
        ui.removeSource(&self.clock_timer);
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
        const hero = self.fitSlide(self.current_slide, self.audience.viewport());
        self.overview.open(self, self.audience.overview_canvas, hero);
    }
}

pub fn closeOverview(self: *Presentation, target: usize, commit: bool) void {
    const hero = blk: {
        if (self.console) |con| {
            if (self.overview.host == con.overview_canvas) break :blk con.heroBoxInOverview(self);
        }
        break :blk self.fitSlide(target, self.audience.viewport());
    };
    self.overview.close(self, target, commit, hero);
}

pub fn monitorCount(self: *const Presentation) usize {
    const model = self.monitors_model orelse return 1;
    return @intCast(c.g_list_model_get_n_items(model));
}

pub fn swapScreens(self: *Presentation) void {
    const model = self.monitors_model orelse return;
    const count = self.monitorCount();
    if (count < 2) return;

    const next = (self.audience_monitor_idx + 1) % count;
    const monitor = c.g_list_model_get_item(model, @intCast(next)) orelse return;
    defer c.g_object_unref(monitor);
    self.audience_monitor_idx = next;
    c.gtk_window_unfullscreen(self.audience.window);
    c.gtk_window_fullscreen_on_monitor(self.audience.window, cast(*c.GdkMonitor, monitor));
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
    const sz = geometry.rotatedSize(self.doc.page_sizes[@min(page, self.doc.page_sizes.len - 1)], self.rotation_deg);
    return .{ .w = @max(1.0, sz.width), .h = @max(1.0, sz.height) };
}

/// All of `canvas`, at least 1×1
pub fn canvasBox(canvas: *c.GtkWidget) SlideBox {
    const vp = Canvas.getViewport(canvas);
    return .{ .x = 0, .y = 0, .w = @floatFromInt(@max(vp.w, 1)), .h = @floatFromInt(@max(vp.h, 1)) };
}

/// Where `page` goes centered in `slot`
pub fn fitSlide(self: *const Presentation, page: usize, slot: SlideBox) SlideBox {
    const box = self.slideRect(page, slot.w, slot.h);
    return .{ .x = slot.x + box.x, .y = slot.y + box.y, .w = box.w, .h = box.h };
}

/// Draw `page` on paper centered in `slot`, returning where it went. `eff_scale` is the scale it was
/// queued at; `scaled` when drawn at another.
pub fn drawSlide(self: *Presentation, snap: draw.Snapshot, page: usize, slot: SlideBox, eff_scale: f32, scaled: bool) SlideBox {
    const box = self.fitSlide(page, slot);
    draw.paper(snap, box.x, box.y, box.w, box.h, draw.paperColor(self.dark_mode));
    ui.drawCached(snap, &self.cache, self.cacheKey(page, eff_scale), box.x, box.y, box.w, box.h, scaled);
    return box;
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
        const previews = [_]struct { *c.GtkWidget, usize, f32 }{
            .{ con.current_canvas, self.current_slide, Console.CURRENT_PAD },
            .{ con.next_canvas, self.current_slide + 1, Console.NEXT_PAD },
        };
        for (previews) |preview| {
            const canvas, const page, const pad = preview;
            const vp = canvasBox(canvas);
            if (page >= self.page_count or vp.w <= 2.0 * pad or vp.h <= 2.0 * pad) continue;
            const eff = self.effectiveScale(page, vp.w - 2.0 * pad, vp.h - 2.0 * pad, con.surface_scale);
            q.page(page, self.cacheKey(page, eff), eff, null);
        }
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

/// Redraw where the laser and strokes show: not the next slide's preview
fn queueDrawPointer(self: *Presentation) void {
    self.audience.queueDraw();
    if (self.console) |con| Canvas.queueDraw(con.current_canvas);
}

// ---- Laser Trail Tick & Idle Hide ----

pub fn ensureLaserTick(self: *Presentation) void {
    if (self.laser_tick_id != 0 or self.closing) return;
    self.laser_tick_id = c.gtk_widget_add_tick_callback(self.audience.canvas, &onLaserTick, self, null);
}

fn onLaserTick(_: ?*c.GtkWidget, _: ?*c.GdkFrameClock, userdata: ?*anyopaque) callconv(.c) c.gboolean {
    const self = cast(*Presentation, userdata orelse return c.G_SOURCE_REMOVE);
    const keep = self.laser.enabled and self.laser.trail_enabled and self.laser.prune(c.g_get_monotonic_time());
    self.queueDrawPointer();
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
    self.queueDrawPointer();
    return c.G_SOURCE_REMOVE;
}

fn onClockTick(userdata: ?*anyopaque) callconv(.c) c.gboolean {
    const self = cast(*Presentation, userdata orelse return c.G_SOURCE_REMOVE);
    if (self.console) |con| con.updateClockAndTimer(self);
    return @intFromBool(c.G_SOURCE_CONTINUE);
}

// ---- Unified Slide Pointer / Draw / Erase / Link / Scroll Controllers ----

pub fn attachSlideControllers(self: *Presentation, canvas: *c.GtkWidget) void {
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
    if (self.console) |con| {
        if (canvas == con.current_canvas) return con.currentSlideBox(self);
    }
    return self.fitSlide(self.current_slide, canvasBox(canvas));
}

fn hidePointer(self: *Presentation) void {
    ui.removeSource(&self.idle_hide_timer);
    const was_visible = self.laser.active or self.laser.len > 0;
    self.laser.hide();
    self.laser.clearTrail();
    ui.setCursor(self.audience.canvas, "none");
    if (was_visible) self.queueDrawPointer();
}

fn onSlideEnter(ctrl: *c.GtkEventControllerMotion, x: f64, y: f64, userdata: ?*anyopaque) callconv(.c) void {
    const self = cast(*Presentation, userdata orelse return);
    if (self.closing) return;
    const canvas = c.gtk_event_controller_get_widget(cast(*c.GtkEventController, ctrl)) orelse return;
    // Record entry position without waking the laser (avoids synthetic enter on map/focus/slide change)
    self.last_pointer_canvas = canvas;
    self.last_pointer_x = x;
    self.last_pointer_y = y;
}

fn onSlideMotion(ctrl: *c.GtkEventControllerMotion, x: f64, y: f64, userdata: ?*anyopaque) callconv(.c) void {
    const self = cast(*Presentation, userdata orelse return);
    if (self.closing) return;
    const canvas = c.gtk_event_controller_get_widget(cast(*c.GtkEventController, ctrl)) orelse return;
    if (canvas == self.audience.canvas and self.blank != .none) return;

    // Ignore synthetic zero-delta motion events emitted on focus/layout/redraw changes
    if (self.last_pointer_canvas == canvas and
        @abs(x - self.last_pointer_x) < 0.5 and @abs(y - self.last_pointer_y) < 0.5)
    {
        return;
    }
    self.last_pointer_canvas = canvas;
    self.last_pointer_x = x;
    self.last_pointer_y = y;

    const box = self.canvasSlideBox(canvas);

    if (Laser.toNormalized(x, y, box)) |n| {
        self.laser.move(n[0], n[1], c.g_get_monotonic_time());
        self.bumpIdleHide();
        if (self.laser.enabled) {
            ui.setCursor(canvas, "none");
            if (self.laser.trail_enabled) self.ensureLaserTick();
            self.queueDrawPointer();
        } else {
            ui.setCursor(canvas, if (self.linkAt(n[0], n[1]) != null) "pointer" else null);
        }
    } else {
        if (self.laser.active) self.queueDrawPointer();
        self.laser.hide();
        ui.setCursor(canvas, null);
    }
}

fn onSlideLeave(_: *c.GtkEventControllerMotion, userdata: ?*anyopaque) callconv(.c) void {
    const self = cast(*Presentation, userdata orelse return);
    if (self.closing) return;
    self.last_pointer_canvas = null;
    self.laser.hide();
    self.queueDrawPointer();
}

fn onLeftBegin(gesture: *c.GtkGestureDrag, x: f64, y: f64, userdata: ?*anyopaque) callconv(.c) void {
    const self = cast(*Presentation, userdata orelse return);
    if (self.closing) return;
    const canvas = c.gtk_event_controller_get_widget(cast(*c.GtkEventController, gesture)) orelse return;
    if (canvas == self.audience.canvas and self.blank != .none) return;
    self.drag_canvas = canvas;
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
            self.syncUi();
        }
    }
    if (self.drag_drawing) {
        const px = self.drag_start_x + off_x;
        const py = self.drag_start_y + off_y;
        const nx = std.math.clamp((@as(f32, @floatCast(px)) - box.x) / @max(1.0, box.w), 0.0, 1.0);
        const ny = std.math.clamp((@as(f32, @floatCast(py)) - box.y) / @max(1.0, box.h), 0.0, 1.0);
        _ = self.drawing.appendPoint(nx, ny);
        self.laser.move(nx, ny, c.g_get_monotonic_time());
        self.queueDrawPointer();
    }
}

fn onLeftEnd(_: *c.GtkGestureDrag, _: f64, _: f64, userdata: ?*anyopaque) callconv(.c) void {
    const self = cast(*Presentation, userdata orelse return);
    const canvas = self.drag_canvas;
    self.drag_canvas = null;

    if (self.drag_drawing) {
        self.drawing.endStroke();
        self.drag_drawing = false;
        self.syncUi();
        self.queueDrawPointer();
        return;
    }

    // Stationary left click: follow PDF link if one sits under the pointer
    if (canvas) |cv| {
        const box = self.canvasSlideBox(cv);
        if (Laser.toNormalized(self.drag_start_x, self.drag_start_y, box)) |n| {
            if (self.linkAt(n[0], n[1])) |lnk| {
                switch (lnk.target) {
                    .internal => |dest| self.goTo(dest.page, true),
                    .external => |uri| ui.launchUri(ui.rootWindow(cv), uri.ptr),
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
    self.eraseAt(canvas, x, y);
}

fn eraseAt(self: *Presentation, canvas: *c.GtkWidget, x: f64, y: f64) void {
    const n = Laser.toNormalized(x, y, self.canvasSlideBox(canvas)) orelse return;
    if (!self.drawing.hitErase(self.current_slide, n[0], n[1])) return;
    self.right_erased_any = true;
    self.syncUi();
    self.queueDrawPointer();
}

fn onRightUpdate(gesture: *c.GtkGestureDrag, off_x: f64, off_y: f64, userdata: ?*anyopaque) callconv(.c) void {
    const self = cast(*Presentation, userdata orelse return);
    const canvas = c.gtk_event_controller_get_widget(cast(*c.GtkEventController, gesture)) orelse return;
    self.eraseAt(canvas, self.right_start_x + off_x, self.right_start_y + off_y);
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
    const sz = self.pageSizeRotated(self.current_slide);
    const page_size = self.doc.page_sizes[self.current_slide];
    const pt = geometry.viewToPagePt(page_size, self.rotation_deg, nx * sz.w, ny * sz.h);
    return self.doc.linkAt(self.current_slide, pt.x, pt.y);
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
    const mods = state & (c.GDK_CONTROL_MASK | c.GDK_ALT_MASK | c.GDK_SUPER_MASK);
    if (mods == 0 and self.overview.handleKey(self, keyval)) return 1;
    // Don't hijack typing inside the jump-to-slide popover entry
    if (c.gtk_event_controller_get_widget(cast(*c.GtkEventController, ctrl))) |w| {
        if (ui.isA(w, c.gtk_window_get_type())) {
            if (c.gtk_window_get_focus(cast(*c.GtkWindow, w))) |f| {
                if (ui.isA(f, c.gtk_editable_get_type())) return 0;
            }
        }
    }

    // The rest are plain keys: Ctrl+C copies selected notes rather than clearing the drawings
    if (mods != 0) {
        if (mods != c.GDK_CONTROL_MASK or (keyval != c.GDK_KEY_z and keyval != c.GDK_KEY_Z)) return 0;
        self.undoDrawing();
        return 1;
    }

    // Multi-digit jump to slide (0..9 + Return)
    if (keyval >= c.GDK_KEY_0 and keyval <= c.GDK_KEY_9) {
        self.pushJumpDigit(@intCast('0' + (keyval - c.GDK_KEY_0)));
        return 1;
    }
    if (keyval >= c.GDK_KEY_KP_0 and keyval <= c.GDK_KEY_KP_9) {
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
        c.GDK_KEY_Tab, c.GDK_KEY_ISO_Left_Tab => self.toggleOverview(),
        c.GDK_KEY_Escape, c.GDK_KEY_F5, c.GDK_KEY_q, c.GDK_KEY_Q => self.requestExit(),
        c.GDK_KEY_Right, c.GDK_KEY_Down, c.GDK_KEY_Page_Down, c.GDK_KEY_space, c.GDK_KEY_Return, c.GDK_KEY_KP_Enter, c.GDK_KEY_n, c.GDK_KEY_N => {
            self.hidePointer();
            self.step(1);
        },
        c.GDK_KEY_Left, c.GDK_KEY_Up, c.GDK_KEY_Page_Up, c.GDK_KEY_BackSpace, c.GDK_KEY_p, c.GDK_KEY_P => {
            self.hidePointer();
            self.step(-1);
        },
        c.GDK_KEY_Home => {
            self.hidePointer();
            self.goTo(0, true);
        },
        c.GDK_KEY_End => {
            self.hidePointer();
            self.goTo(self.page_count - 1, true);
        },
        c.GDK_KEY_l, c.GDK_KEY_L => self.setLaserEnabled(!self.laser.enabled),
        c.GDK_KEY_c, c.GDK_KEY_C => self.clearDrawings(),
        c.GDK_KEY_b, c.GDK_KEY_B, c.GDK_KEY_period => self.toggleBlank(.black),
        c.GDK_KEY_w, c.GDK_KEY_W, c.GDK_KEY_comma => self.toggleBlank(.white),
        c.GDK_KEY_s, c.GDK_KEY_S => self.toggleConsole(),
        c.GDK_KEY_x, c.GDK_KEY_X => self.swapScreens(),
        c.GDK_KEY_t, c.GDK_KEY_T => self.toggleTimer(),
        c.GDK_KEY_r, c.GDK_KEY_R => self.resetTimer(),
        c.GDK_KEY_i, c.GDK_KEY_I => {
            self.dark_mode = !self.dark_mode;
            self.transitions.stop();
            self.queueRenders();
            self.queueDrawAll();
        },
        else => return 0,
    }
    return 1;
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
