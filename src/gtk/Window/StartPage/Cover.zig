//! A card's cover on the start page, lying over the page where reading stopped: it swings
//! open toward the viewer on its left edge, as a book's, to show that page
const Cover = @This();

const std = @import("std");
const c = @import("c");

const Canvas = @import("../../Canvas.zig");
const covers = @import("../../covers.zig");
const draw = @import("../../draw.zig");
const ui = @import("../../ui.zig");
const cast = ui.cast;

/// As far as it opens: further, its inside would turn to the viewer
const open_angle = 80.0;
/// From shut to open
const swing_ms = 400;
/// Seen from this many cover widths away
const distance = 4.0;
const radius = 6.0;

allocator: std.mem.Allocator,
widget: *c.GtkWidget,
cover: *c.GdkTexture,
/// The cover's, premultiplied RGBA with rounded corners, while it turns
pixels: ?Pixels = null,
/// The document's, when it has a picture of where reading stopped: `page` as it opens
page_path: ?[:0]u8 = null,
page: ?*c.GdkTexture = null,
/// The cover as last turned, and where it shows, turned how far and drawn for what scale
turned: ?*c.GdkTexture = null,
turned_rect: c.graphene_rect_t = undefined,
turned_angle: f64 = -1.0,
turned_scale: f32 = 0.0,
/// Degrees, from 0 when shut to `open_angle`
angle: f64 = 0.0,
animation: ?*c.AdwAnimation = null,
/// Held open while its card's menu is up, whatever the pointer does
held: bool = false,

/// Drawn `width` by `height`; takes a reference to `cover`. `page_path` is the document's,
/// if it has a picture of where reading stopped past the cover
pub fn create(allocator: std.mem.Allocator, cover: *c.GdkTexture, page_path: ?[]const u8, width: c_int, height: c_int) ?*Cover {
    const self = allocator.create(Cover) catch return null;
    const owned_path: ?[:0]u8 = if (page_path) |p| allocator.dupeSentinel(u8, p, 0) catch {
        allocator.destroy(self);
        return null;
    } else null;
    const cb: Canvas.Callbacks = .{
        .on_snapshot = onSnapshot,
    };
    const widget = Canvas.create(cb, self);
    // The cover swinging out of its box toward the viewer grows past it
    c.gtk_widget_set_overflow(widget, c.GTK_OVERFLOW_VISIBLE);
    c.gtk_widget_set_focusable(widget, 0);
    c.gtk_widget_set_can_target(widget, 0);
    c.gtk_widget_set_hexpand(widget, 0);
    c.gtk_widget_set_vexpand(widget, 0);
    c.gtk_widget_set_size_request(widget, width, height);
    c.gtk_widget_add_css_class(widget, "tpz-cover");
    self.* = .{
        .allocator = allocator,
        .widget = widget,
        .cover = cast(*c.GdkTexture, c.g_object_ref(cover)),
        .page_path = owned_path,
    };
    ui.connect(widget, "destroy", &onDestroy, self);
    return self;
}

fn freeTurnBuffers(self: *Cover) void {
    if (self.turned) |t| {
        c.g_object_unref(t);
        self.turned = null;
    }
    self.turned_angle = -1.0;
    if (self.pixels) |px| {
        self.allocator.free(px.data);
        self.pixels = null;
    }
}

/// All a shut cover can do without: the page too, unless held
fn dropBuffers(self: *Cover) void {
    self.freeTurnBuffers();
    if (!self.held) if (self.page) |p| {
        c.g_object_unref(p);
        self.page = null;
    };
}

/// Drop transient turn/page buffers and snap shut (e.g. when the start page is hidden).
pub fn releaseTransient(self: *Cover) void {
    const was_open = self.angle != 0.0;
    self.stopSwing();
    self.angle = 0.0;
    self.dropBuffers();
    if (was_open) c.gtk_widget_queue_draw(self.widget);
}

/// Refit the already-loaded cover texture to `(w, h)` without re-reading from disk.
pub fn resize(self: *Cover, w: c_int, h: c_int) c_int {
    const fitted = fit(self.cover, @floatFromInt(w), @floatFromInt(h)).size;
    const width: c_int = @max(1, @as(c_int, @intFromFloat(@round(fitted.width))));
    const height: c_int = @max(1, @as(c_int, @intFromFloat(@round(fitted.height))));
    var cur_w: c_int = 0;
    var cur_h: c_int = 0;
    c.gtk_widget_get_size_request(self.widget, &cur_w, &cur_h);
    if (cur_w == width and cur_h == height) return width;
    c.gtk_widget_set_size_request(self.widget, width, height);
    self.freeTurnBuffers();
    c.gtk_widget_queue_draw(self.widget);
    return width;
}

fn onDestroy(_: *c.GtkWidget, userdata: ?*anyopaque) callconv(.c) void {
    const self: *Cover = cast(*Cover, userdata orelse return);
    self.stopSwing();
    c.g_object_unref(self.cover);
    self.freeTurnBuffers();
    if (self.page) |p| c.g_object_unref(p);
    if (self.page_path) |p| self.allocator.free(p);
    self.allocator.destroy(self);
}

fn ensurePage(self: *Cover) ?*c.GdkTexture {
    if (self.page) |p| return p;
    const path = self.page_path orelse return null;
    const loaded = covers.load(path, .page) orelse return null;
    self.page = loaded;
    return loaded;
}

/// What stands for a document on a card: its cover, over `page` where reading stopped if
/// past the cover, as large as fits `w` by `h`; else a placeholder that size, locked for a
/// document that asks for a password
pub const Made = struct {
    widget: *c.GtkWidget,
    /// As drawn, for what goes under it
    width: c_int,
    cover: ?*Cover,
};

/// Takes ownership of `preloaded` if non-null; otherwise loads the cover PNG from disk.
pub fn forDocument(allocator: std.mem.Allocator, path: []const u8, has_page: bool, locked: bool, preloaded: ?*c.GdkTexture, w: c_int, h: c_int) Made {
    const texture = preloaded orelse covers.load(path, .cover);
    defer if (texture) |t| c.g_object_unref(t);
    if (texture) |t| {
        const size = fit(t, @floatFromInt(w), @floatFromInt(h)).size;
        const width: c_int = @intFromFloat(@round(size.width));
        const height: c_int = @intFromFloat(@round(size.height));
        if (create(allocator, t, if (has_page) path else null, width, height)) |cover| {
            c.gtk_widget_set_halign(cover.widget, c.GTK_ALIGN_CENTER);
            return .{ .widget = cover.widget, .width = width, .cover = cover };
        }
    }
    const icon = c.gtk_image_new_from_icon_name(if (locked) "document-locked-symbolic" else "x-office-document-symbolic");
    c.gtk_image_set_pixel_size(cast(*c.GtkImage, icon), 48);
    c.gtk_widget_add_css_class(icon, "dim-label");
    c.gtk_widget_set_size_request(icon, w, h);
    c.gtk_widget_add_css_class(icon, "tpz-cover");
    c.gtk_widget_set_halign(icon, c.GTK_ALIGN_CENTER);
    return .{ .widget = icon, .width = w, .cover = null };
}

/// The pointer at `x`, `y` in `over`, its card: open while over the cover itself, not the
/// box around it
pub fn pointerAt(self: *Cover, over: *c.GtkWidget, x: f64, y: f64) void {
    if (self.held) return;
    var bounds: c.graphene_rect_t = undefined;
    if (c.gtk_widget_compute_bounds(self.widget, over, &bounds) == 0) return;
    const point: c.graphene_point_t = .{ .x = @floatCast(x), .y = @floatCast(y) };
    self.swing(c.graphene_rect_contains_point(&bounds, &point), c.ADW_EASE_OUT_CUBIC);
}

/// The pointer left its card
pub fn pointerLeft(self: *Cover) void {
    if (!self.held) self.swing(false, c.ADW_EASE_OUT_CUBIC);
}

/// Open at once, for the page closing into it
pub fn setOpen(self: *Cover) void {
    if (self.ensurePage() == null) return;
    self.stopSwing();
    self.angle = open_angle;
    c.gtk_widget_queue_draw(self.widget);
}

/// Swing open or shut, from wherever it is
pub fn swing(self: *Cover, open: bool, easing: c.AdwEasing) void {
    if (self.page_path == null) return;
    if (open and self.ensurePage() == null) return;
    const to: f64 = if (open) open_angle else 0.0;
    const heading = if (self.animation) |a|
        if (c.adw_animation_get_state(a) == c.ADW_ANIMATION_PLAYING) c.adw_timed_animation_get_value_to(cast(*c.AdwTimedAnimation, a)) else self.angle
    else
        self.angle;
    if (heading == to) return;
    self.stopSwing();
    const span = @abs(to - self.angle);
    if (span < 0.5) {
        self.angle = to;
        c.gtk_widget_queue_draw(self.widget);
        return;
    }
    const duration: c.guint = @intFromFloat(@max(swing_ms * span / open_angle, 1.0));
    const animation_target = c.adw_callback_animation_target_new(&onValue, self, null);
    const animation = c.adw_timed_animation_new(self.widget, self.angle, to, duration, animation_target);
    c.adw_timed_animation_set_easing(cast(*c.AdwTimedAnimation, animation), easing);
    self.animation = animation;
    c.adw_animation_play(animation);
}

fn stopSwing(self: *Cover) void {
    const a = self.animation orelse return;
    self.animation = null;
    // Its target calls back into this, resetting to where it started: stays where it is
    const angle = self.angle;
    c.adw_animation_reset(a);
    c.g_object_unref(a);
    self.angle = angle;
}

fn onValue(value: f64, userdata: ?*anyopaque) callconv(.c) void {
    const self: *Cover = cast(*Cover, userdata orelse return);
    self.angle = value;
    c.gtk_widget_queue_draw(self.widget);
}

pub const Shown = struct {
    texture: *c.GdkTexture,
    rect: c.graphene_rect_t,
    /// The page where reading stopped, not the cover
    page: bool,
};

/// What shows of the cover, mostly: the page once it is half open, else the cover; and
/// where, in `relative_to`'s coordinates
pub fn shown(self: *Cover, relative_to: *c.GtkWidget) ?Shown {
    var box: c.graphene_rect_t = undefined;
    if (c.gtk_widget_compute_bounds(self.widget, relative_to, &box) == 0) return null;
    if (self.page) |page| if (self.angle >= open_angle / 2) {
        const r = fit(page, box.size.width, box.size.height);
        return .{
            .texture = page,
            .rect = .{ .origin = .{ .x = box.origin.x + r.origin.x, .y = box.origin.y + r.origin.y }, .size = r.size },
            .page = true,
        };
    };
    return .{ .texture = self.cover, .rect = box, .page = false };
}

/// Where `texture` shows in a box `w` by `h`: as large as fits, standing on its bottom edge
pub fn fit(texture: *c.GdkTexture, w: f32, h: f32) c.graphene_rect_t {
    const tw: f32 = @floatFromInt(c.gdk_texture_get_width(texture));
    const th: f32 = @floatFromInt(c.gdk_texture_get_height(texture));
    const scale = @min(w / tw, h / th);
    const fw = tw * scale;
    const fh = th * scale;
    return .{ .origin = .{ .x = (w - fw) / 2, .y = h - fh }, .size = .{ .width = fw, .height = fh } };
}

/// Bilinear: trilinear filtering smears drawn turned
fn picture(snapshot: draw.Snapshot, texture: *c.GdkTexture, r: c.graphene_rect_t) void {
    draw.texture(snapshot, texture, r.origin.x, r.origin.y, r.size.width, r.size.height, false);
}

/// The page, flat, clipped to rounded corners
fn roundedPicture(snapshot: draw.Snapshot, texture: *c.GdkTexture, r: c.graphene_rect_t) void {
    const outline = draw.roundedRectShape(r.origin.x, r.origin.y, r.size.width, r.size.height, radius);
    c.gtk_snapshot_push_rounded_clip(snapshot, &outline);
    defer c.gtk_snapshot_pop(snapshot);
    picture(snapshot, texture, r);
}

const Pixels = struct {
    data: []u8,
    width: usize,
    height: usize,

    fn of(allocator: std.mem.Allocator, source: *c.GdkTexture, shown_width: f32) ?Pixels {
        const tw: usize = @intCast(c.gdk_texture_get_width(source));
        const th: usize = @intCast(c.gdk_texture_get_height(source));
        if (shown_width <= 0 or tw == 0 or th == 0) return null;
        const stride = tw * 4;
        const data = allocator.alloc(u8, stride * th) catch return null;
        ui.downloadRgba(source, true, data.ptr);
        const r: f32 = radius * @as(f32, @floatFromInt(tw)) / shown_width;
        const span: usize = @min(@as(usize, @intFromFloat(@ceil(r))), @min(tw, th) / 2);
        const fw: f32 = @floatFromInt(tw);
        const fh: f32 = @floatFromInt(th);
        for (0..th) |y| {
            if (y >= span and y < th - span) continue;
            for (0..tw) |x| {
                if (x >= span and x < tw - span) continue;
                // Distance past the corner's circle, from the pixel's centre
                const px = @as(f32, @floatFromInt(x)) + 0.5;
                const py = @as(f32, @floatFromInt(y)) + 0.5;
                const cx = std.math.clamp(px, r, fw - r);
                const cy = std.math.clamp(py, r, fh - r);
                const past = std.math.hypot(px - cx, py - cy) - r;
                const coverage = std.math.clamp(0.5 - past, 0.0, 1.0);
                if (coverage >= 1.0) continue;
                for (data[y * stride + x * 4 ..][0..4]) |*channel| {
                    channel.* = @intFromFloat(@round(@as(f32, @floatFromInt(channel.*)) * coverage));
                }
            }
        }
        return .{ .data = data, .width = tw, .height = th };
    }

    /// Bilinear, transparent outside
    fn sample(self: Pixels, x: f32, y: f32, out: *[4]f32) void {
        const fx = x - 0.5;
        const fy = y - 0.5;
        const x0f = @floor(fx);
        const y0f = @floor(fy);
        const ax = fx - x0f;
        const ay = fy - y0f;
        const x0: isize = @intFromFloat(x0f);
        const y0: isize = @intFromFloat(y0f);
        inline for (.{ 0, 1 }) |dy| {
            inline for (.{ 0, 1 }) |dx| {
                const px = x0 + dx;
                const py = y0 + dy;
                if (px >= 0 and py >= 0 and px < self.width and py < self.height) {
                    const weight = (if (dx == 0) 1.0 - ax else ax) * (if (dy == 0) 1.0 - ay else ay);
                    const at = (@as(usize, @intCast(py)) * self.width + @as(usize, @intCast(px))) * 4;
                    for (out, self.data[at..][0..4]) |*o, channel| o.* += weight * @as(f32, @floatFromInt(channel));
                }
            }
        }
    }
};

/// The cover turned `degrees` toward the viewer on its left edge, seen in perspective
/// from in front of the middle of its `w` by `h` box, drawn into pixels of its own: GSK
/// draws a 3D transform in pieces as only part of the window redraws, seams showing
/// between them. Drawn `out_scale` pixels per box unit
fn turn(self: *Cover, degrees: f32, w: f32, h: f32, out_scale: f32) ?struct { texture: *c.GdkTexture, rect: c.graphene_rect_t } {
    if (self.pixels == null) self.pixels = Pixels.of(self.allocator, self.cover, w);
    const px = self.pixels orelse return null;
    // The cover's pixels per box unit
    const scale = @as(f32, @floatFromInt(px.width)) / w;
    const v_scale = @as(f32, @floatFromInt(px.height)) / h;
    // Its rows per row drawn, averaged over as it is drawn smaller
    const rows: usize = std.math.clamp(@as(usize, @intFromFloat(@ceil(v_scale / out_scale - 0.01))), 1, 4);
    const m: f32 = @floatFromInt(rows);
    const theta = std.math.degreesToRadians(degrees);
    const sin = @sin(theta);
    const cos = @cos(theta);
    const d = distance * w;
    // From the box's middle: the spine stays, its far edge comes out and grows
    const grown = d / (d - w * sin);
    const edge = (-w / 2 + w * cos) * grown;
    const left = @min(-w / 2, edge);
    const right = @max(-w / 2, edge);
    const half_h = h / 2 * grown;
    // In pixels drawn, a pixel around for the edges' smoothing
    const ox = @floor(left * out_scale) - 1;
    const oy = @floor(-half_h * out_scale) - 1;
    const ow: usize = @intFromFloat(@ceil(right * out_scale) - ox + 1);
    const oh: usize = @intFromFloat(@ceil(half_h * out_scale) - oy + 1);
    const stride = ow * 4;
    const len = stride * oh;
    const out: [*]u8 = @ptrCast(c.g_malloc0(len) orelse return null);
    const shade = 1.0 - 0.3 * sin;
    for (0..ow) |i| {
        const x = (ox + @as(f32, @floatFromInt(i)) + 0.5) / out_scale;
        // Along the cover, and how many of its pixels run across the pixel, to average over
        const denominator = d * cos + x * sin;
        if (denominator <= 0) continue;
        const du = (d * d * cos - d * w / 2 * sin) / (denominator * denominator);
        const samples: usize = std.math.clamp(@as(usize, @intFromFloat(@ceil(du * scale / out_scale - 0.01))), 1, 8);
        const n: f32 = @floatFromInt(samples);
        // Where each sample falls along the cover, the same down the column, and how much
        // nearer the viewer it is there
        var tx: [8]f32 = undefined;
        var far: [8]f32 = undefined;
        for (0..samples) |k| {
            const sx = x + ((@as(f32, @floatFromInt(k)) + 0.5) / n - 0.5) / out_scale;
            const u = (sx * d + d * w / 2) / (d * cos + sx * sin);
            tx[k] = u * scale;
            far[k] = (d - u * sin) / d;
        }
        for (0..oh) |j| {
            var acc: [4]f32 = .{ 0, 0, 0, 0 };
            for (0..rows) |l| {
                const y = (oy + @as(f32, @floatFromInt(j)) + (@as(f32, @floatFromInt(l)) + 0.5) / m) / out_scale;
                for (0..samples) |k| px.sample(tx[k], (y * far[k] + h / 2) * v_scale, &acc);
            }
            const at = j * stride + i * 4;
            for (out[at..][0..4], acc, 0..) |*o, a, ch| {
                const value = a / (n * m) * (if (ch < 3) shade else 1.0);
                o.* = @intFromFloat(std.math.clamp(@round(value), 0, 255));
            }
        }
    }
    const texture = draw.textureFromRgba(out, len, @intCast(ow), @intCast(oh), @intCast(stride), true, &c.g_free) orelse return null;
    return .{
        .texture = texture,
        .rect = .{
            .origin = .{ .x = w / 2 + ox / out_scale, .y = h / 2 + oy / out_scale },
            .size = .{ .width = @as(f32, @floatFromInt(ow)) / out_scale, .height = @as(f32, @floatFromInt(oh)) / out_scale },
        },
    };
}

const GrapheneMatrix = opaque {};
const GrapheneVec4 = opaque {};
extern "c" fn graphene_matrix_alloc() ?*GrapheneMatrix;
extern "c" fn graphene_matrix_init_scale(m: *GrapheneMatrix, x: f32, y: f32, z: f32) *GrapheneMatrix;
extern "c" fn graphene_matrix_free(m: *GrapheneMatrix) void;
extern "c" fn graphene_vec4_zero() *const GrapheneVec4;
extern "c" fn gtk_snapshot_push_color_matrix(snapshot: *c.GtkSnapshot, color_matrix: *const GrapheneMatrix, color_offset: *const GrapheneVec4) void;

/// Opt in to GSK's 3D transform with `TRAPEZIST_GPU_TURN=1`, to re-test on newer GTK releases;
/// read once, as it is asked on every frame
fn useGpuTurn() bool {
    const S = struct {
        var gpu: ?bool = null;
    };
    if (S.gpu == null) {
        const val = c.g_getenv("TRAPEZIST_GPU_TURN");
        S.gpu = if (val) |v| v[0] != 0 and v[0] != '0' else false;
    }
    return S.gpu.?;
}

/// The cover turned on the GPU via GSK's 3D transform; currently hits upstream partial-redraw
/// bugs in GSK's GPU renderers (see `zig build test-gsk-turn`)
fn turnGpu(snapshot: draw.Snapshot, cover: *c.GdkTexture, degrees: f32, w: f32, h: f32) void {
    var buf: [48]u8 = undefined;
    // Toward the viewer; degrees without a unit, as GSK's parser takes no CSS units
    const rotation = std.fmt.bufPrintSentinel(&buf, "rotateY({d:.2})", .{-degrees}, 0) catch return;
    var transform: ?*c.GskTransform = null;
    if (c.gsk_transform_parse(rotation.ptr, &transform) == 0) return;
    defer c.gsk_transform_unref(transform);

    const color_matrix = graphene_matrix_alloc() orelse return;
    defer graphene_matrix_free(color_matrix);
    const shade = 1.0 - 0.3 * @sin(std.math.degreesToRadians(degrees));
    _ = graphene_matrix_init_scale(color_matrix, shade, shade, shade);

    c.gtk_snapshot_save(snapshot);
    defer c.gtk_snapshot_restore(snapshot);
    gtk_snapshot_push_color_matrix(snapshot, color_matrix, graphene_vec4_zero());
    defer c.gtk_snapshot_pop(snapshot);
    c.gtk_snapshot_translate(snapshot, &.{ .x = w / 2, .y = h / 2 });
    c.gtk_snapshot_perspective(snapshot, distance * w);
    c.gtk_snapshot_translate(snapshot, &.{ .x = -w / 2, .y = -h / 2 });
    c.gtk_snapshot_transform(snapshot, transform);
    draw.texture(snapshot, cover, 0, 0, w, h, true);
}

fn onSnapshot(userdata: ?*anyopaque, snapshot: draw.Snapshot, width: c_int, height: c_int) void {
    const self: *Cover = cast(*Cover, userdata orelse return);
    const w: f32 = @floatFromInt(width);
    const h: f32 = @floatFromInt(height);
    const whole: c.graphene_rect_t = .{ .origin = .{ .x = 0, .y = 0 }, .size = .{ .width = w, .height = h } };
    if (self.page_path == null or self.angle <= 0.0) {
        self.dropBuffers();
        return roundedPicture(snapshot, self.cover, whole);
    }
    const page = self.ensurePage() orelse return roundedPicture(snapshot, self.cover, whole);
    roundedPicture(snapshot, page, fit(page, w, h));

    if (useGpuTurn()) return turnGpu(snapshot, self.cover, @floatCast(self.angle), w, h);

    const cover_scale = @as(f32, @floatFromInt(c.gdk_texture_get_width(self.cover))) / w;
    const out_scale = @min(@as(f32, @floatCast(Canvas.getSurfaceScale(self.widget))), cover_scale);
    if (self.turned_angle != self.angle or self.turned_scale != out_scale) {
        if (self.turned) |t| c.g_object_unref(t);
        self.turned = null;
        self.turned_angle = self.angle;
        self.turned_scale = out_scale;
        if (self.turn(@floatCast(self.angle), w, h, out_scale)) |turned| {
            self.turned = turned.texture;
            self.turned_rect = turned.rect;
        }
    }
    if (self.turned) |t| picture(snapshot, t, self.turned_rect);
}
