//! Collection folder browsing: subfolder listing/counting, breadcrumbs, back/forward history,
//! and animated 3D folder-card cover fan.
const Folders = @This();

const std = @import("std");
const c = @import("c");

const Listing = @import("Listing.zig");
const collection = @import("../../collection.zig");
const covers = @import("../../covers.zig");
const settings = @import("../../settings.zig");
const ui = @import("../../ui.zig");
const i18n = @import("../../i18n.zig");
const tr = i18n.tr;
const cast = ui.cast;

pub const Folder = struct {
    path: [:0]u8,
    count: usize = 0,
    pdfs: usize = 0,
    in_progress: usize = 0,
    size: u64 = 0,
    samples: [4]?[:0]u8 = @splat(null),

    pub fn deinit(self: Folder, a: std.mem.Allocator) void {
        a.free(self.path);
        for (self.samples) |sample| if (sample) |p| a.free(p);
    }
};

path_bar: *c.GtkBox,
store: *c.GtkStringList,
current: ?[:0]u8 = null,
items: std.ArrayList(Folder) = .empty,
back: std.ArrayList([:0]u8) = .empty,
forward: std.ArrayList([:0]u8) = .empty,
going_to: ?[:0]u8 = null,
go_idle: c.guint = 0,

fn listing(self: *Folders) *Listing {
    return @fieldParentPtr("folders", self);
}

pub fn create(store: *c.GtkStringList) Folders {
    const path_bar = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 0);
    c.gtk_widget_add_css_class(path_bar, "tpz-path-bar");
    c.gtk_widget_set_visible(path_bar, 0);
    return .{
        .path_bar = cast(*c.GtkBox, path_bar),
        .store = store,
    };
}

pub fn connect(self: *Folders, root: *c.GtkWidget) void {
    const nav = c.gtk_gesture_click_new().?;
    c.gtk_gesture_single_set_button(cast(*c.GtkGestureSingle, nav), 0);
    ui.connect(nav, "pressed", &onNavButton, self);
    c.gtk_widget_add_controller(root, cast(*c.GtkEventController, nav));
}

pub fn deinit(self: *Folders, a: std.mem.Allocator) void {
    ui.removeSource(&self.go_idle);
    self.freeItems(a);
    self.items.deinit(a);
    if (self.current) |f| a.free(f);
    for ([_]*std.ArrayList([:0]u8){ &self.back, &self.forward }) |list| {
        for (list.items) |p| a.free(p);
        list.deinit(a);
    }
    if (self.going_to) |p| a.free(p);
}

fn freeItems(self: *Folders, a: std.mem.Allocator) void {
    for (self.items.items) |f| f.deinit(a);
    self.items.clearRetainingCapacity();
}

/// Active directory being browsed (sole library root if at top, null when showing multiple roots).
pub fn here(self: *const Folders) ?[:0]const u8 {
    if (self.current) |f| return f;
    const roots = collection.libraryRoots();
    return if (roots.len == 1) roots[0] else null;
}

fn childOf(path: []const u8, dir: []const u8) ?[]const u8 {
    if (!collection.under(path, dir)) return null;
    const start = if (std.Io.Dir.path.isSep(dir[dir.len - 1])) dir.len else dir.len + 1;
    const sep = std.mem.findAnyPos(u8, path, start, std.Io.Dir.path.sep_str ++ "/") orelse return null;
    return path[0..sep];
}

/// Rebuild the visible subfolder list and counts for the current directory and filter.
pub fn rebuild(self: *Folders) void {
    const l = self.listing();
    const a = l.owner.window().allocator;
    self.freeItems(a);
    if (l.browsing() and !l.flattened()) {
        const h = self.here();
        var index_by_path: std.StringHashMapUnmanaged(usize) = .empty;
        defer index_by_path.deinit(a);
        for (collection.all()) |*item| {
            const child: []const u8 = if (h) |dir|
                childOf(item.path, dir) orelse continue
            else
                collection.rootOf(std.Io.Dir.path.dirname(item.path) orelse continue) orelse continue;
            const row = l.rowAt(item.path) orelse continue;
            if (!row.passes(l.owner.filter)) continue;
            const idx = index_by_path.get(child) orelse blk: {
                const path = a.dupeSentinel(u8, child, 0) catch continue;
                const new_idx = self.items.items.len;
                self.items.append(a, .{ .path = path }) catch {
                    a.free(path);
                    continue;
                };
                index_by_path.put(a, path, new_idx) catch {
                    _ = self.items.pop();
                    a.free(path);
                    continue;
                };
                break :blk new_idx;
            };
            const folder = &self.items.items[idx];
            if (folder.count < folder.samples.len) folder.samples[folder.count] = a.dupeSentinel(u8, item.path, 0) catch null;
            folder.count += 1;
            folder.pdfs += @intFromBool(row.pdf);
            folder.in_progress += @intFromBool(row.inProgress());
            folder.size += row.size;
        }
        std.mem.sort(Folder, self.items.items, {}, struct {
            fn lessThan(_: void, x: Folder, y: Folder) bool {
                return std.ascii.orderIgnoreCase(std.Io.Dir.path.basename(x.path), std.Io.Dir.path.basename(y.path)) == .lt;
            }
        }.lessThan);
    }
    // Splicing makes every card load its covers again
    if (Listing.samePaths(self.store, self.items.items)) return l.rebindFolders();
    const view: *c.GtkWidget = switch (l.layout()) {
        .covers => cast(*c.GtkWidget, l.grid),
        .list => cast(*c.GtkWidget, l.columns),
    };
    const at_top = if (c.gtk_scrollable_get_vadjustment(cast(*c.GtkScrollable, view))) |adj| c.gtk_adjustment_get_value(adj) == 0 else true;
    l.replaceAll(self.store, self.items.items) catch {};
    if (at_top) l.scrollToTop();
}

pub fn atPos(self: *const Folders, pos: c.guint) ?*const Folder {
    return if (pos < self.items.items.len) &self.items.items[pos] else null;
}

fn byPath(self: *const Folders, path: []const u8) ?*const Folder {
    for (self.items.items) |*f| if (std.mem.eql(u8, f.path, path)) return f;
    return null;
}

/// Reset current folder if library roots changed underneath it.
pub fn validateCurrent(self: *Folders) void {
    const f = self.current orelse return;
    if (collection.rootOf(f) != null) return;
    self.listing().owner.window().allocator.free(f);
    self.current = null;
}

/// Navigate to `path` (null for library roots), recording current folder in back history.
pub fn goTo(self: *Folders, path: ?[]const u8) void {
    const a = self.listing().owner.window().allocator;
    const from = a.dupeSentinel(u8, self.current orelse "", 0) catch return;
    self.back.append(a, from) catch a.free(from);
    for (self.forward.items) |p| a.free(p);
    self.forward.clearRetainingCapacity();
    self.setCurrent(path);
}

pub fn goUp(self: *Folders) void {
    const l = self.listing();
    if (!l.browsing()) return;
    const h = self.here() orelse return;
    if (self.current == null) return;
    const roots = collection.libraryRoots();
    const is_root = for (roots) |r| {
        if (std.mem.eql(u8, r, h)) break true;
    } else false;
    if (is_root and roots.len < 2) return;
    self.goTo(if (is_root) null else std.Io.Dir.path.dirname(h));
}

pub fn goBack(self: *Folders, forward: bool) void {
    const l = self.listing();
    if (!l.browsing()) return;
    const a = l.owner.window().allocator;
    const from = if (forward) &self.forward else &self.back;
    const to = if (forward) &self.back else &self.forward;
    const path = from.pop() orelse return;
    defer a.free(path);
    const here_now = a.dupeSentinel(u8, self.current orelse "", 0) catch return;
    to.append(a, here_now) catch a.free(here_now);
    self.setCurrent(if (path.len > 0) path else null);
}

fn setCurrent(self: *Folders, path: ?[]const u8) void {
    const l = self.listing();
    const a = l.owner.window().allocator;
    const new: ?[:0]u8 = if (path) |p| a.dupeSentinel(u8, p, 0) catch return else null;
    const left = self.current;
    defer if (left) |f| a.free(f);
    self.current = new;
    l.clearSelection();
    l.refilter();
    l.owner.window().syncHistoryActions();
    if (left) |f| if (self.byPath(f) != null) return l.select(f);
    l.scrollToTop();
}

pub fn syncPathBar(self: *Folders) void {
    const l = self.listing();
    const bar = self.path_bar;
    ui.clearBox(bar);
    c.gtk_widget_set_visible(cast(*c.GtkWidget, bar), @intFromBool(l.browsing()));
    if (!l.browsing()) return;
    const roots = collection.libraryRoots();
    if (roots.len > 1) self.addCrumb(tr("Library"), "", self.current == null);
    const h = self.here() orelse return;
    const root = collection.rootOf(h) orelse return;
    var end = root.len;
    while (true) {
        const path = h[0..end];
        const last = end == h.len;
        var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        if (path.len > root.len or roots.len > 1) self.addSeparator();
        const name = ui.copyZ(&buf, std.Io.Dir.path.basename(path)) orelse return;
        self.addCrumb(name.ptr, path, last);
        if (last) break;
        end = std.mem.findAnyPos(u8, h, end + 1, std.Io.Dir.path.sep_str ++ "/") orelse h.len;
    }
}

fn addSeparator(self: *Folders) void {
    const sep = c.gtk_label_new("/");
    c.gtk_widget_add_css_class(sep, "dim-label");
    c.gtk_box_append(self.path_bar, sep);
}

fn addCrumb(self: *Folders, name: [*:0]const u8, path: []const u8, current: bool) void {
    const btn = c.gtk_button_new_with_label(name);
    c.gtk_widget_add_css_class(btn, "flat");
    if (current) c.gtk_widget_add_css_class(btn, "heading");
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const z = ui.copyZ(&buf, path) orelse return;
    c.g_object_set_data_full(cast(*c.GObject, btn), "tpz-path", c.g_strdup(z.ptr), &c.g_free);
    ui.connect(btn, "clicked", &onCrumb, self);
    c.gtk_box_append(self.path_bar, btn);
}

fn onCrumb(btn: *c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    const self: *Folders = cast(*Folders, data orelse return);
    const path = std.mem.span(@as([*:0]const u8, @ptrCast(c.g_object_get_data(cast(*c.GObject, btn), "tpz-path") orelse return)));
    const a = self.listing().owner.window().allocator;
    if (self.going_to) |p| a.free(p);
    self.going_to = a.dupeSentinel(u8, path, 0) catch return;
    // Defer navigation until after the button's click handler so rebuilding path_bar doesn't destroy it mid-signal.
    ui.removeSource(&self.go_idle);
    self.go_idle = c.g_idle_add(&onGoTo, self);
}

fn onGoTo(data: ?*anyopaque) callconv(.c) c.gboolean {
    const self: *Folders = cast(*Folders, data orelse return c.G_SOURCE_REMOVE);
    self.go_idle = 0;
    const path = self.going_to orelse return c.G_SOURCE_REMOVE;
    defer {
        self.listing().owner.window().allocator.free(path);
        self.going_to = null;
    }
    const current = self.current orelse "";
    if (!std.mem.eql(u8, path, current)) self.goTo(if (path.len > 0) path else null);
    return c.G_SOURCE_REMOVE;
}

fn onNavButton(gesture: *c.GtkGestureClick, _: c_int, _: f64, _: f64, data: ?*anyopaque) callconv(.c) void {
    const self: *Folders = cast(*Folders, data orelse return);
    if (!self.listing().browsing()) return;
    switch (c.gtk_gesture_single_get_current_button(cast(*c.GtkGestureSingle, gesture))) {
        8 => self.goBack(false),
        9 => self.goBack(true),
        else => return,
    }
    _ = c.gtk_gesture_set_state(cast(*c.GtkGesture, gesture), c.GTK_EVENT_SEQUENCE_CLAIMED);
}

/// Hash identifying a folder card's rendered cover stack (never null).
pub fn stamp(io: std.Io, f: *const Folder) ?*anyopaque {
    var hash: std.hash.Wyhash = .init(1);
    hash.update(f.path);
    for (f.samples) |sample| {
        const path = sample orelse break;
        hash.update(path);
        hash.update(std.mem.asBytes(&covers.version(io, path, .cover)));
    }
    return stampOf(&hash);
}

/// As object data, where null is no stamp
pub fn stampOf(hash: *std.hash.Wyhash) *anyopaque {
    return @ptrFromInt(@as(usize, @truncate(hash.final())) | 1);
}

/// Refit an existing folder card widget to `(w, h)` without re-reading cover PNGs.
pub fn resize(shape: *c.GtkWidget, w: c_int, h: c_int) bool {
    const fan: *Fan = @ptrCast(@alignCast(c.g_object_get_data(@ptrCast(shape), FAN_KEY) orelse return false));
    if (fan.w == w and fan.h == h) return true;
    fan.layout(w, h);
    c.gtk_widget_queue_resize(shape);
    c.gtk_widget_queue_draw(fan.front);
    return true;
}

/// Folder icon widget showing stacked sample document covers that fan open on hover.
pub fn picture(f: *const Folder, w: c_int, h: c_int) *c.GtkWidget {
    const shape = c.gtk_overlay_new();
    c.gtk_widget_set_halign(shape, c.GTK_ALIGN_CENTER);
    c.gtk_widget_set_valign(shape, c.GTK_ALIGN_END);
    const back = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 0);
    const tab = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 0);
    c.gtk_widget_add_css_class(tab, "tpz-folder-tab");
    c.gtk_widget_set_halign(tab, c.GTK_ALIGN_START);
    c.gtk_box_append(cast(*c.GtkBox, back), tab);
    const body = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 0);
    c.gtk_widget_add_css_class(body, "tpz-folder");
    c.gtk_widget_set_vexpand(body, 1);
    c.gtk_box_append(cast(*c.GtkBox, back), body);
    c.gtk_overlay_set_child(cast(*c.GtkOverlay, shape), back);

    const fan: *Fan = @ptrCast(@alignCast(c.g_malloc0(@sizeOf(Fan)) orelse return shape));
    fan.* = .{ .shape = shape, .tab = tab, .w = w, .h = h, .front = c.gtk_drawing_area_new() };
    c.g_object_set_data_full(@ptrCast(shape), FAN_KEY, fan, &Fan.free);

    var textures: [4]*c.GdkTexture = undefined;
    for (f.samples) |sample| {
        const path = sample orelse break;
        textures[fan.n] = covers.load(path, .cover) orelse continue;
        fan.n += 1;
    }
    const n = fan.n;
    defer for (textures[0..n]) |t| c.g_object_unref(t);
    var i = n;
    while (i > 0) {
        i -= 1;
        const paper = c.gtk_picture_new_for_paintable(cast(*c.GdkPaintable, textures[i]));
        c.gtk_picture_set_content_fit(cast(*c.GtkPicture, paper), c.GTK_CONTENT_FIT_COVER);
        c.gtk_widget_set_overflow(paper, c.GTK_OVERFLOW_HIDDEN);
        c.gtk_widget_add_css_class(paper, "tpz-folder-cover");
        fan.papers[i] = paper;
        c.gtk_overlay_add_overlay(cast(*c.GtkOverlay, shape), paper);
    }
    fan.layout(w, h);
    c.gtk_widget_set_can_target(fan.front, 0);
    c.gtk_drawing_area_set_draw_func(cast(*c.GtkDrawingArea, fan.front), &Fan.drawFront, fan, null);
    c.gtk_overlay_add_overlay(cast(*c.GtkOverlay, shape), fan.front);
    ui.connect(shape, "get-child-position", &Fan.place, fan);
    if (n > 0) {
        const motion = c.gtk_event_controller_motion_new();
        ui.connect(motion, "enter", &Fan.onEnter, fan);
        ui.connect(motion, "leave", &Fan.onLeave, fan);
        c.gtk_widget_add_controller(shape, motion);
    }
    return shape;
}

const FAN_KEY = "tpz-fan";

const Fan = struct {
    shape: *c.GtkWidget,
    tab: *c.GtkWidget,
    w: c_int,
    h: c_int,
    front: *c.GtkWidget,
    front_stacked: c_int = 0,
    n: usize = 0,
    papers: [4]?*c.GtkWidget = @splat(null),
    stacked: [4][4]c_int = undefined,
    fanned: [4][4]c_int = undefined,
    t: f64 = 0,
    animation: ?*c.AdwAnimation = null,

    const fan_ms = 220.0;
    const open_degrees = 42.0;
    const distance = 2.2;

    fn layout(self: *Fan, w: c_int, h: c_int) void {
        const tab_h = 12;
        const pad = 8;
        const body_h = h - tab_h;
        self.w = w;
        self.h = h;
        c.gtk_widget_set_size_request(self.shape, w, h);
        c.gtk_widget_set_size_request(self.tab, @divTrunc(w * 2, 5), tab_h);
        const n = self.n;
        const inner_w = w - 2 * pad;
        const paper_w = @divTrunc(inner_w * @as(c_int, if (n < 2) 84 else 74), 100);
        const step = if (n < 2) 0 else @divTrunc(inner_w - paper_w, @as(c_int, @intCast(n - 1)));
        const offset = 4;
        const stack_left = pad + @divTrunc(inner_w - paper_w - offset * @as(c_int, @intCast(@max(n, 1) - 1)), 2);
        self.front_stacked = if (n == 0) body_h - pad else @divTrunc(body_h * 3, 8);
        for (0..n) |i| {
            const paper = self.papers[i] orelse continue;
            const paintable = c.gtk_picture_get_paintable(cast(*c.GtkPicture, paper)) orelse continue;
            const pw: f32 = @floatFromInt(@max(1, c.gdk_paintable_get_intrinsic_width(paintable)));
            const ph: f32 = @floatFromInt(@max(1, c.gdk_paintable_get_intrinsic_height(paintable)));
            const aspect = ph / pw;
            const k: c_int = @intCast(i);
            const paper_h = @min(@as(c_int, @intFromFloat(@as(f32, @floatFromInt(paper_w)) * aspect)), body_h - 2 * pad);
            const top = @max(tab_h + pad, h - self.front_stacked + @divTrunc(paper_h, 4) - paper_h);
            self.stacked[i] = .{ stack_left + k * offset, top - k * offset, paper_w, paper_h };
            self.fanned[i] = .{ pad + k * step, top - pad, paper_w, paper_h };
        }
    }

    fn free(data: ?*anyopaque) callconv(.c) void {
        const self: *Fan = @ptrCast(@alignCast(data orelse return));
        if (self.animation) |a| c.g_object_unref(a);
        c.g_free(self);
    }

    fn lerp(self: *const Fan, a: c_int, b: c_int) c_int {
        return a + @as(c_int, @intFromFloat(@round(@as(f64, @floatFromInt(b - a)) * self.t)));
    }

    fn place(_: *c.GtkOverlay, widget: *c.GtkWidget, alloc: *c.GdkRectangle, data: ?*anyopaque) callconv(.c) c.gboolean {
        const self: *Fan = @ptrCast(@alignCast(data orelse return 0));
        if (widget == self.front) {
            const m = margin(self.w);
            alloc.* = .{ .x = -m, .y = 0, .width = self.w + 2 * m, .height = self.h };
            return 1;
        }
        for (self.papers[0..self.n], self.stacked[0..self.n], self.fanned[0..self.n]) |paper, a, b| {
            if (paper != widget) continue;
            alloc.* = .{ .x = self.lerp(a[0], b[0]), .y = self.lerp(a[1], b[1]), .width = a[2], .height = a[3] };
            return 1;
        }
        return 0;
    }

    fn to(self: *Fan, target: f64) void {
        const span = @abs(target - self.t);
        if (span == 0) return;
        const animation = self.animation orelse blk: {
            const animation_target = c.adw_callback_animation_target_new(&onValue, self, null);
            const a = c.adw_timed_animation_new(self.shape, 0, 1, 1, animation_target);
            c.adw_timed_animation_set_easing(cast(*c.AdwTimedAnimation, a), c.ADW_EASE_OUT_CUBIC);
            self.animation = a;
            break :blk a;
        };
        const timed = cast(*c.AdwTimedAnimation, animation);
        c.adw_timed_animation_set_value_from(timed, self.t);
        c.adw_timed_animation_set_value_to(timed, target);
        c.adw_timed_animation_set_duration(timed, @intFromFloat(@max(fan_ms * span, 1.0)));
        c.adw_animation_play(animation);
    }

    fn onValue(value: f64, data: ?*anyopaque) callconv(.c) void {
        const self: *Fan = @ptrCast(@alignCast(data orelse return));
        self.t = value;
        c.gtk_widget_queue_allocate(self.shape);
        c.gtk_widget_queue_draw(self.front);
    }

    fn drawFront(_: ?*c.GtkDrawingArea, cr: ?*c.cairo_t, _: c_int, h: c_int, data: ?*anyopaque) callconv(.c) void {
        const self: *Fan = @ptrCast(@alignCast(data orelse return));
        c.cairo_translate(cr, @floatFromInt(margin(self.w)), 0);
        const fw: f64 = @floatFromInt(self.w);
        const fh: f64 = @floatFromInt(h);
        const tall: f64 = @floatFromInt(self.front_stacked);
        const theta = std.math.degreesToRadians(open_degrees * self.t);
        const cx = fw / 2;
        const cy = fh / 2;
        const d = distance * fh;
        const scale = d / (d - tall * @sin(theta));
        const top = cy + (fh - tall * @cos(theta) - cy) * scale;
        const half = fw / 2 * scale;
        const corners = [4][2]f64{ .{ cx - half, top }, .{ cx + half, top }, .{ fw, fh }, .{ 0, fh } };
        const radii = [4]f64{ 6 * scale, 6 * scale, 8, 8 };
        const accent = ui.accentColor();

        c.cairo_save(cr);
        c.cairo_translate(cr, 0, -1.5);
        quad(cr, corners, radii);
        c.cairo_set_source_rgba(cr, 0, 0, 0, 0.2);
        c.cairo_fill(cr);
        c.cairo_restore(cr);

        const gradient = c.cairo_pattern_create_linear(0, top, 0, fh);
        defer c.cairo_pattern_destroy(gradient);
        for ([2]f64{ 0, 1 }, [2]f64{ 0.3, 0.08 }) |at, most| {
            const light = most * @sin(theta);
            c.cairo_pattern_add_color_stop_rgb(gradient, at, accent.red + (1 - accent.red) * light, accent.green + (1 - accent.green) * light, accent.blue + (1 - accent.blue) * light);
        }
        quad(cr, corners, radii);
        c.cairo_set_source(cr, gradient);
        c.cairo_fill(cr);
    }

    fn margin(w: c_int) c_int {
        return @divTrunc(w, 4);
    }

    fn quad(cr: ?*c.cairo_t, corners: [4][2]f64, radii: [4]f64) void {
        for (corners, radii, 0..) |p, r, i| {
            const prev = corners[(i + 3) % 4];
            const next = corners[(i + 1) % 4];
            const in = towards(p, prev, r);
            const out = towards(p, next, r);
            if (i == 0) c.cairo_move_to(cr, in[0], in[1]) else c.cairo_line_to(cr, in[0], in[1]);
            c.cairo_curve_to(cr, p[0], p[1], p[0], p[1], out[0], out[1]);
        }
        c.cairo_close_path(cr);
    }

    fn towards(from: [2]f64, target: [2]f64, r: f64) [2]f64 {
        const dx = target[0] - from[0];
        const dy = target[1] - from[1];
        const len = @sqrt(dx * dx + dy * dy);
        if (len == 0) return from;
        const k = @min(r, len / 2) / len;
        return .{ from[0] + dx * k, from[1] + dy * k };
    }

    fn onEnter(_: *c.GtkEventControllerMotion, _: f64, _: f64, data: ?*anyopaque) callconv(.c) void {
        const self: *Fan = @ptrCast(@alignCast(data orelse return));
        self.to(1);
    }

    fn onLeave(_: *c.GtkEventControllerMotion, data: ?*anyopaque) callconv(.c) void {
        const self: *Fan = @ptrCast(@alignCast(data orelse return));
        self.to(0);
    }
};
