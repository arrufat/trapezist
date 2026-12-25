//! Hardware-accelerated 2D GSK slide transitions honoring PDF `/Trans` and user defaults.
const Transitions = @This();

const std = @import("std");
const c = @import("c");
const Document = @import("core").Document;
const PageTransition = Document.PageTransition;
const draw = @import("../draw.zig");
const ui = @import("../ui.zig");
const i18n = @import("../i18n.zig");
const cast = ui.cast;

pub const DefaultKind = enum {
    none,
    fade,
    dissolve,
    push,
    wipe,
    cover,
    uncover,
    split,
    box,

    pub fn fromName(name: []const u8) DefaultKind {
        inline for (std.enums.values(DefaultKind)) |k| {
            if (std.mem.eql(u8, name, @tagName(k))) return k;
        }
        return .fade;
    }

    pub fn label(self: DefaultKind) [*:0]const u8 {
        return switch (self) {
            .none => i18n.tr("None"),
            .fade => i18n.tr("Fade"),
            .dissolve => i18n.tr("Dissolve"),
            .push => i18n.tr("Push"),
            .wipe => i18n.tr("Wipe"),
            .cover => i18n.tr("Cover"),
            .uncover => i18n.tr("Uncover"),
            .split => i18n.tr("Split"),
            .box => i18n.tr("Box"),
        };
    }
};

/// Resolve the effective transition between slides given the target page's PDF `/Trans`,
/// the user's fallback preference, whether PDF transitions are honored, and navigation direction.
pub fn resolve(
    pdf_trans: ?PageTransition,
    default_kind: DefaultKind,
    use_pdf: bool,
    going_back: bool,
) ?PageTransition {
    var trans: PageTransition = if (use_pdf and pdf_trans != null) blk: {
        const pt = pdf_trans.?;
        if (pt.style == .replace) return null;
        break :blk pt;
    } else switch (default_kind) {
        .none => return null,
        .fade => .{ .style = .fade, .duration_s = 0.28 },
        .dissolve => .{ .style = .dissolve, .duration_s = 0.35 },
        .push => .{ .style = .push, .duration_s = 0.32, .direction_deg = 180 },
        .wipe => .{ .style = .wipe, .duration_s = 0.32, .direction_deg = 0 },
        .cover => .{ .style = .cover, .duration_s = 0.32, .direction_deg = 180 },
        .uncover => .{ .style = .uncover, .duration_s = 0.32, .direction_deg = 180 },
        .split => .{ .style = .split, .duration_s = 0.32, .dimension = .vertical, .motion = .outward },
        .box => .{ .style = .box, .duration_s = 0.32, .motion = .outward },
    };

    trans.duration_s = std.math.clamp(trans.duration_s, 0.05, 5.0);
    if (going_back) {
        trans.direction_deg = @intCast((@as(u32, trans.direction_deg) + 180) % 360);
        trans.motion = if (trans.motion == .inward) .outward else .inward;
    }
    return trans;
}

/// Unit screen-space motion vector (y-down) for an ISO 32000-1 `/Di` angle.
pub fn directionVector(deg: u16) [2]f32 {
    return switch ((deg + 45) % 360 / 90) {
        0 => .{ 1.0, 0.0 }, // 0°: left → right
        1 => .{ 0.0, -1.0 }, // 90°: bottom → top
        2 => .{ -1.0, 0.0 }, // 180°: right → left
        else => .{ 0.0, 1.0 }, // 270°: top → bottom
    };
}

/// Deterministic reveal threshold in `[0, 0.72]` for cell `(col, row)` in a dissolve grid.
pub fn dissolveThreshold(col: usize, row: usize) f32 {
    const idx: u32 = @intCast(row * 31 + col * 17 + 7);
    var x = idx ^ 0x9e3779b9;
    x = (x ^ (x >> 16)) *% 0x7feb352d;
    x = (x ^ (x >> 15)) *% 0x846ca68b;
    x = x ^ (x >> 16);
    const unit: f32 = @as(f32, @floatFromInt(x & 0xFFFF)) / 65535.0;
    return unit * 0.72;
}

pub const SlideBox = struct { x: f32, y: f32, w: f32, h: f32 };

pub const UpdateFn = *const fn (?*anyopaque) void;

from_tex: ?*c.GdkTexture = null,
to_tex: ?*c.GdkTexture = null,
from_box: SlideBox = .{ .x = 0, .y = 0, .w = 0, .h = 0 },
to_box: SlideBox = .{ .x = 0, .y = 0, .w = 0, .h = 0 },
spec: PageTransition = .{},
progress: f64 = 0.0,
animation: ?*c.AdwAnimation = null,
on_update: ?UpdateFn = null,
userdata: ?*anyopaque = null,

pub fn active(self: *const Transitions) bool {
    return self.animation != null and self.from_tex != null and self.to_tex != null;
}

pub fn stop(self: *Transitions) void {
    if (self.animation) |a| {
        self.animation = null;
        _ = c.g_signal_handlers_disconnect_matched(a, c.G_SIGNAL_MATCH_DATA, 0, 0, null, null, self);
        c.adw_animation_reset(a);
        c.g_object_unref(a);
    }
    if (self.from_tex) |t| c.g_object_unref(t);
    if (self.to_tex) |t| c.g_object_unref(t);
    self.from_tex = null;
    self.to_tex = null;
    self.progress = 0.0;
}

pub fn deinit(self: *Transitions) void {
    self.stop();
}

/// Start an animated transition between `from` and `to` on `widget`. Retains both textures.
pub fn start(
    self: *Transitions,
    widget: *c.GtkWidget,
    spec: PageTransition,
    from: *c.GdkTexture,
    from_box: SlideBox,
    to: *c.GdkTexture,
    to_box: SlideBox,
    on_update: UpdateFn,
    userdata: ?*anyopaque,
) void {
    self.stop();
    if (spec.style == .replace) return;

    self.from_tex = cast(*c.GdkTexture, c.g_object_ref(from));
    self.to_tex = cast(*c.GdkTexture, c.g_object_ref(to));
    self.from_box = from_box;
    self.to_box = to_box;
    self.spec = spec;
    self.progress = 0.0;
    self.on_update = on_update;
    self.userdata = userdata;

    const target = c.adw_callback_animation_target_new(&onAnimValue, self, null);
    const ms: c_uint = @intFromFloat(@round(std.math.clamp(spec.duration_s, 0.05, 5.0) * 1000.0));
    const anim = c.adw_timed_animation_new(widget, 0.0, 1.0, ms, target);
    const easing: c.AdwEasing = switch (spec.style) {
        .push, .split, .box => c.ADW_EASE_IN_OUT_CUBIC,
        else => c.ADW_EASE_OUT_CUBIC,
    };
    c.adw_timed_animation_set_easing(cast(*c.AdwTimedAnimation, anim), easing);
    ui.connect(anim, "done", &onAnimDone, self);
    self.animation = anim;
    c.adw_animation_play(anim);
}

fn onAnimValue(value: f64, userdata: ?*anyopaque) callconv(.c) void {
    const self = cast(*Transitions, userdata orelse return);
    self.progress = std.math.clamp(value, 0.0, 1.0);
    if (self.on_update) |cb| cb(self.userdata);
}

fn onAnimDone(_: *c.AdwAnimation, userdata: ?*anyopaque) callconv(.c) void {
    const self = cast(*Transitions, userdata orelse return);
    const cb = self.on_update;
    const data = self.userdata;
    self.stop();
    if (cb) |f| f(data);
}

/// Composite the active transition frame into `snap` within viewport `(vp_w, vp_h)`.
pub fn render(self: *const Transitions, snap: draw.Snapshot, vp_w: f32, vp_h: f32) void {
    const from = self.from_tex orelse return;
    const to = self.to_tex orelse return;
    const t: f32 = @floatCast(std.math.clamp(self.progress, 0.0, 1.0));
    const fb = self.from_box;
    const tb = self.to_box;

    // Union bounds covering both slides (supports mixed aspect-ratio decks cleanly)
    const ux0 = @min(fb.x, tb.x);
    const uy0 = @min(fb.y, tb.y);
    const ux1 = @max(fb.x + fb.w, tb.x + tb.w);
    const uy1 = @max(fb.y + fb.h, tb.y + tb.h);
    const uw = @max(1.0, ux1 - ux0);
    const uh = @max(1.0, uy1 - uy0);

    const vp_clip: c.graphene_rect_t = .{
        .origin = .{ .x = 0, .y = 0 },
        .size = .{ .width = vp_w, .height = vp_h },
    };
    c.gtk_snapshot_push_clip(snap, &vp_clip);
    defer c.gtk_snapshot_pop(snap);

    switch (self.spec.style) {
        .replace => draw.texture(snap, to, tb.x, tb.y, tb.w, tb.h, false),

        .fade => {
            draw.texture(snap, from, fb.x, fb.y, fb.w, fb.h, false);
            c.gtk_snapshot_push_opacity(snap, t);
            draw.texture(snap, to, tb.x, tb.y, tb.w, tb.h, false);
            c.gtk_snapshot_pop(snap);
        },

        .dissolve => {
            draw.texture(snap, from, fb.x, fb.y, fb.w, fb.h, false);
            const cols: usize = 16;
            const rows: usize = 12;
            const cw = uw / @as(f32, @floatFromInt(cols));
            const ch = uh / @as(f32, @floatFromInt(rows));
            for (0..rows) |r| {
                for (0..cols) |col| {
                    const threshold = dissolveThreshold(col, r);
                    const alpha = std.math.clamp((t - threshold) / 0.28, 0.0, 1.0);
                    if (alpha <= 0.001) continue;
                    const cell: c.graphene_rect_t = .{
                        .origin = .{
                            .x = ux0 + @as(f32, @floatFromInt(col)) * cw - 0.5,
                            .y = uy0 + @as(f32, @floatFromInt(r)) * ch - 0.5,
                        },
                        .size = .{ .width = cw + 1.0, .height = ch + 1.0 },
                    };
                    c.gtk_snapshot_push_clip(snap, &cell);
                    if (alpha < 0.999) {
                        c.gtk_snapshot_push_opacity(snap, alpha);
                        draw.texture(snap, to, tb.x, tb.y, tb.w, tb.h, false);
                        c.gtk_snapshot_pop(snap);
                    } else {
                        draw.texture(snap, to, tb.x, tb.y, tb.w, tb.h, false);
                    }
                    c.gtk_snapshot_pop(snap);
                }
            }
        },

        .push => {
            const dir = directionVector(self.spec.direction_deg);
            const dx = dir[0] * vp_w;
            const dy = dir[1] * vp_h;
            draw.texture(snap, from, fb.x + dx * t, fb.y + dy * t, fb.w, fb.h, false);
            draw.texture(snap, to, tb.x - dx * (1.0 - t), tb.y - dy * (1.0 - t), tb.w, tb.h, false);
        },

        .cover => {
            const dir = directionVector(self.spec.direction_deg);
            const dx = dir[0] * vp_w;
            const dy = dir[1] * vp_h;
            draw.texture(snap, from, fb.x, fb.y, fb.w, fb.h, false);
            draw.texture(snap, to, tb.x - dx * (1.0 - t), tb.y - dy * (1.0 - t), tb.w, tb.h, false);
        },

        .uncover => {
            const dir = directionVector(self.spec.direction_deg);
            const dx = dir[0] * vp_w;
            const dy = dir[1] * vp_h;
            draw.texture(snap, to, tb.x, tb.y, tb.w, tb.h, false);
            draw.texture(snap, from, fb.x + dx * t, fb.y + dy * t, fb.w, fb.h, false);
        },

        .wipe => {
            draw.texture(snap, from, fb.x, fb.y, fb.w, fb.h, false);
            const clip: c.graphene_rect_t = switch ((self.spec.direction_deg + 45) % 360 / 90) {
                0 => .{ .origin = .{ .x = ux0, .y = uy0 }, .size = .{ .width = uw * t, .height = uh } }, // L → R
                1 => .{ .origin = .{ .x = ux0, .y = uy0 + uh * (1.0 - t) }, .size = .{ .width = uw, .height = uh * t } }, // B → T
                2 => .{ .origin = .{ .x = ux0 + uw * (1.0 - t), .y = uy0 }, .size = .{ .width = uw * t, .height = uh } }, // R → L
                else => .{ .origin = .{ .x = ux0, .y = uy0 }, .size = .{ .width = uw, .height = uh * t } }, // T → B
            };
            c.gtk_snapshot_push_clip(snap, &clip);
            draw.texture(snap, to, tb.x, tb.y, tb.w, tb.h, false);
            c.gtk_snapshot_pop(snap);
        },

        .split => {
            const outward = self.spec.motion == .outward;
            const frac = if (outward) t else 1.0 - t;
            const bg = if (outward) from else to;
            const bg_b = if (outward) fb else tb;
            const fg = if (outward) to else from;
            const fg_b = if (outward) tb else fb;

            draw.texture(snap, bg, bg_b.x, bg_b.y, bg_b.w, bg_b.h, false);
            const clip: c.graphene_rect_t = if (self.spec.dimension == .vertical) .{
                .origin = .{ .x = ux0 + uw * (1.0 - frac) * 0.5, .y = uy0 },
                .size = .{ .width = uw * frac, .height = uh },
            } else .{
                .origin = .{ .x = ux0, .y = uy0 + uh * (1.0 - frac) * 0.5 },
                .size = .{ .width = uw, .height = uh * frac },
            };
            c.gtk_snapshot_push_clip(snap, &clip);
            draw.texture(snap, fg, fg_b.x, fg_b.y, fg_b.w, fg_b.h, false);
            c.gtk_snapshot_pop(snap);
        },

        .blinds => {
            draw.texture(snap, from, fb.x, fb.y, fb.w, fb.h, false);
            const strips: usize = 8;
            if (self.spec.dimension == .vertical) {
                const sw = uw / @as(f32, @floatFromInt(strips));
                for (0..strips) |i| {
                    const clip: c.graphene_rect_t = .{
                        .origin = .{ .x = ux0 + @as(f32, @floatFromInt(i)) * sw, .y = uy0 },
                        .size = .{ .width = sw * t + 0.5, .height = uh },
                    };
                    c.gtk_snapshot_push_clip(snap, &clip);
                    draw.texture(snap, to, tb.x, tb.y, tb.w, tb.h, false);
                    c.gtk_snapshot_pop(snap);
                }
            } else {
                const sh = uh / @as(f32, @floatFromInt(strips));
                for (0..strips) |i| {
                    const clip: c.graphene_rect_t = .{
                        .origin = .{ .x = ux0, .y = uy0 + @as(f32, @floatFromInt(i)) * sh },
                        .size = .{ .width = uw, .height = sh * t + 0.5 },
                    };
                    c.gtk_snapshot_push_clip(snap, &clip);
                    draw.texture(snap, to, tb.x, tb.y, tb.w, tb.h, false);
                    c.gtk_snapshot_pop(snap);
                }
            }
        },

        .box => {
            const outward = self.spec.motion == .outward;
            const frac = if (outward) t else 1.0 - t;
            const bg = if (outward) from else to;
            const bg_b = if (outward) fb else tb;
            const fg = if (outward) to else from;
            const fg_b = if (outward) tb else fb;

            draw.texture(snap, bg, bg_b.x, bg_b.y, bg_b.w, bg_b.h, false);
            const clip: c.graphene_rect_t = .{
                .origin = .{
                    .x = ux0 + uw * (1.0 - frac) * 0.5,
                    .y = uy0 + uh * (1.0 - frac) * 0.5,
                },
                .size = .{ .width = uw * frac, .height = uh * frac },
            };
            c.gtk_snapshot_push_clip(snap, &clip);
            draw.texture(snap, fg, fg_b.x, fg_b.y, fg_b.w, fg_b.h, false);
            c.gtk_snapshot_pop(snap);
        },
    }
}

test "resolve honors PDF /Trans when enabled and falls back to default otherwise" {
    const pdf_wipe: PageTransition = .{ .style = .wipe, .duration_s = 0.6, .direction_deg = 90 };

    // Honored forward
    const fwd = resolve(pdf_wipe, .fade, true, false).?;
    try std.testing.expectEqual(Document.TransitionStyle.wipe, fwd.style);
    try std.testing.expectEqual(@as(u16, 90), fwd.direction_deg);

    // Honored backward flips direction 180°
    const back = resolve(pdf_wipe, .fade, true, true).?;
    try std.testing.expectEqual(@as(u16, 270), back.direction_deg);

    // Overridden when use_pdf == false
    const forced = resolve(pdf_wipe, .push, false, false).?;
    try std.testing.expectEqual(Document.TransitionStyle.push, forced.style);
    try std.testing.expectEqual(@as(u16, 180), forced.direction_deg);

    // Backward reverses push direction and box motion
    const push_back = resolve(null, .push, true, true).?;
    try std.testing.expectEqual(@as(u16, 0), push_back.direction_deg);
    const box_back = resolve(null, .box, true, true).?;
    try std.testing.expectEqual(Document.TransitionMotion.inward, box_back.motion);

    // Explicit /R (replace) cancels transition when PDF transitions are honored
    const replace: PageTransition = .{ .style = .replace };
    try std.testing.expectEqual(@as(?PageTransition, null), resolve(replace, .fade, true, false));
    try std.testing.expectEqual(@as(?PageTransition, null), resolve(null, .none, true, false));
}

test "dissolve thresholds stay within [0, 0.72]" {
    for (0..12) |r| {
        for (0..16) |col| {
            const th = dissolveThreshold(col, r);
            try std.testing.expect(th >= 0.0 and th <= 0.72);
        }
    }
}
