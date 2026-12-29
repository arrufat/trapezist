//! Hardware-accelerated 2D GSK slide transitions honoring PDF `/Trans` and user defaults.
const Transitions = @This();

const std = @import("std");
const c = @import("c");
const Document = @import("core").Document;
const Canvas = @import("../Canvas.zig");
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

/// Resolve the effective transition between slides given the PDF `/Trans` to honor, if any,
/// the user's fallback preference, and navigation direction.
pub fn resolve(
    pdf_trans: ?PageTransition,
    default_kind: DefaultKind,
    going_back: bool,
) ?PageTransition {
    var trans: PageTransition = if (pdf_trans) |pt| blk: {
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

pub const SlideBox = @import("core").geometry.ViewRect;

from_tex: ?*c.GdkTexture = null,
to_tex: ?*c.GdkTexture = null,
from_box: SlideBox = .{ .x = 0, .y = 0, .w = 0, .h = 0 },
to_box: SlideBox = .{ .x = 0, .y = 0, .w = 0, .h = 0 },
spec: PageTransition = .{},
progress: f64 = 0.0,
animation: ?*c.AdwAnimation = null,
/// Canvas being animated
canvas: ?*c.GtkWidget = null,

pub fn active(self: *const Transitions) bool {
    return self.animation != null and self.from_tex != null and self.to_tex != null;
}

pub fn stop(self: *Transitions) void {
    ui.stopAnimation(&self.animation, self);
    if (self.from_tex) |t| c.g_object_unref(t);
    if (self.to_tex) |t| c.g_object_unref(t);
    self.from_tex = null;
    self.to_tex = null;
    self.progress = 0.0;
}

/// Start an animated transition between `from` and `to` on `canvas`. Retains both textures.
pub fn start(
    self: *Transitions,
    canvas: *c.GtkWidget,
    spec: PageTransition,
    from: *c.GdkTexture,
    from_box: SlideBox,
    to: *c.GdkTexture,
    to_box: SlideBox,
) void {
    self.stop();
    self.from_tex = cast(*c.GdkTexture, c.g_object_ref(from));
    self.to_tex = cast(*c.GdkTexture, c.g_object_ref(to));
    self.from_box = from_box;
    self.to_box = to_box;
    self.spec = spec;
    self.progress = 0.0;
    self.canvas = canvas;

    ui.playAnimation(
        &self.animation,
        canvas,
        0.0,
        1.0,
        @intFromFloat(@round(spec.duration_s * 1000.0)),
        switch (spec.style) {
            .push, .split, .box => c.ADW_EASE_IN_OUT_CUBIC,
            else => c.ADW_EASE_OUT_CUBIC,
        },
        &onAnimValue,
        &onAnimDone,
        self,
    );
}

fn onAnimValue(value: f64, userdata: ?*anyopaque) callconv(.c) void {
    const self = cast(*Transitions, userdata orelse return);
    self.progress = std.math.clamp(value, 0.0, 1.0);
    if (self.canvas) |canvas| Canvas.queueDraw(canvas);
}

fn onAnimDone(_: *c.AdwAnimation, userdata: ?*anyopaque) callconv(.c) void {
    const self = cast(*Transitions, userdata orelse return);
    self.stop();
    if (self.canvas) |canvas| Canvas.queueDraw(canvas);
}

fn drawSlide(snap: draw.Snapshot, tex: draw.Texture, box: SlideBox, dx: f32, dy: f32) void {
    draw.texture(snap, tex, box.x + dx, box.y + dy, box.w, box.h, false);
}

fn drawClipped(snap: draw.Snapshot, tex: draw.Texture, box: SlideBox, clip: c.graphene_rect_t) void {
    c.gtk_snapshot_push_clip(snap, &clip);
    drawSlide(snap, tex, box, 0, 0);
    c.gtk_snapshot_pop(snap);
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

    const dir = directionVector(self.spec.direction_deg);
    const dx = dir[0] * vp_w;
    const dy = dir[1] * vp_h;

    c.gtk_snapshot_push_clip(snap, &draw.bounds(0, 0, vp_w, vp_h));
    defer c.gtk_snapshot_pop(snap);

    switch (self.spec.style) {
        .replace => drawSlide(snap, to, tb, 0, 0),

        .fade => {
            drawSlide(snap, from, fb, 0, 0);
            c.gtk_snapshot_push_opacity(snap, t);
            drawSlide(snap, to, tb, 0, 0);
            c.gtk_snapshot_pop(snap);
        },

        .dissolve => {
            drawSlide(snap, from, fb, 0, 0);
            const cols: usize = 16;
            const rows: usize = 12;
            const cw = uw / @as(f32, @floatFromInt(cols));
            const ch = uh / @as(f32, @floatFromInt(rows));
            for (0..rows) |r| {
                const y = uy0 + @as(f32, @floatFromInt(r)) * ch - 0.5;
                var opaque_start: ?usize = null;
                for (0..cols) |col| {
                    const alpha = std.math.clamp((t - dissolveThreshold(col, r)) / 0.28, 0.0, 1.0);
                    if (alpha >= 0.999) {
                        if (opaque_start == null) opaque_start = col;
                        continue;
                    }
                    if (opaque_start) |run_start| {
                        const x = ux0 + @as(f32, @floatFromInt(run_start)) * cw - 0.5;
                        drawClipped(snap, to, tb, draw.bounds(x, y, @as(f32, @floatFromInt(col - run_start)) * cw + 1.0, ch + 1.0));
                        opaque_start = null;
                    }
                    if (alpha <= 0.001) continue;
                    const x = ux0 + @as(f32, @floatFromInt(col)) * cw - 0.5;
                    c.gtk_snapshot_push_opacity(snap, alpha);
                    drawClipped(snap, to, tb, draw.bounds(x, y, cw + 1.0, ch + 1.0));
                    c.gtk_snapshot_pop(snap);
                }
                if (opaque_start) |run_start| {
                    const x = ux0 + @as(f32, @floatFromInt(run_start)) * cw - 0.5;
                    drawClipped(snap, to, tb, draw.bounds(x, y, @as(f32, @floatFromInt(cols - run_start)) * cw + 1.0, ch + 1.0));
                }
            }
        },

        .push => {
            drawSlide(snap, from, fb, dx * t, dy * t);
            drawSlide(snap, to, tb, -dx * (1.0 - t), -dy * (1.0 - t));
        },

        .cover => {
            drawSlide(snap, from, fb, 0, 0);
            drawSlide(snap, to, tb, -dx * (1.0 - t), -dy * (1.0 - t));
        },

        .uncover => {
            drawSlide(snap, to, tb, 0, 0);
            drawSlide(snap, from, fb, dx * t, dy * t);
        },

        .wipe => {
            drawSlide(snap, from, fb, 0, 0);
            // The revealed part grows from the edge the wipe starts at
            const w = if (dir[0] != 0) uw * t else uw;
            const h = if (dir[1] != 0) uh * t else uh;
            const x = if (dir[0] < 0) ux1 - w else ux0;
            const y = if (dir[1] < 0) uy1 - h else uy0;
            drawClipped(snap, to, tb, draw.bounds(x, y, w, h));
        },

        .split, .box => {
            const outward = self.spec.motion == .outward;
            const frac = if (outward) t else 1.0 - t;
            const both = self.spec.style == .box;
            const w = if (both or self.spec.dimension == .vertical) uw * frac else uw;
            const h = if (both or self.spec.dimension == .horizontal) uh * frac else uh;
            const clip = draw.bounds(ux0 + (uw - w) * 0.5, uy0 + (uh - h) * 0.5, w, h);
            if (outward) {
                drawSlide(snap, from, fb, 0, 0);
                drawClipped(snap, to, tb, clip);
            } else {
                drawSlide(snap, to, tb, 0, 0);
                drawClipped(snap, from, fb, clip);
            }
        },

        .blinds => {
            drawSlide(snap, from, fb, 0, 0);
            const strips: usize = 8;
            const vertical = self.spec.dimension == .vertical;
            const step = (if (vertical) uw else uh) / @as(f32, @floatFromInt(strips));
            for (0..strips) |i| {
                const at = @as(f32, @floatFromInt(i)) * step;
                const len = step * t + 0.5;
                drawClipped(snap, to, tb, if (vertical)
                    draw.bounds(ux0 + at, uy0, len, uh)
                else
                    draw.bounds(ux0, uy0 + at, uw, len));
            }
        },
    }
}

test "resolve honors PDF /Trans when given and falls back to default otherwise" {
    const pdf_wipe: PageTransition = .{ .style = .wipe, .duration_s = 0.6, .direction_deg = 90 };

    // Honored forward
    const fwd = resolve(pdf_wipe, .fade, false).?;
    try std.testing.expectEqual(Document.TransitionStyle.wipe, fwd.style);
    try std.testing.expectEqual(@as(u16, 90), fwd.direction_deg);

    // Honored backward flips direction 180°
    const back = resolve(pdf_wipe, .fade, true).?;
    try std.testing.expectEqual(@as(u16, 270), back.direction_deg);

    const forced = resolve(null, .push, false).?;
    try std.testing.expectEqual(Document.TransitionStyle.push, forced.style);
    try std.testing.expectEqual(@as(u16, 180), forced.direction_deg);

    // Backward reverses push direction and box motion
    const push_back = resolve(null, .push, true).?;
    try std.testing.expectEqual(@as(u16, 0), push_back.direction_deg);
    const box_back = resolve(null, .box, true).?;
    try std.testing.expectEqual(Document.TransitionMotion.inward, box_back.motion);

    // Explicit /R (replace) cancels transition when PDF transitions are honored
    const replace: PageTransition = .{ .style = .replace };
    try std.testing.expectEqual(@as(?PageTransition, null), resolve(replace, .fade, false));
    try std.testing.expectEqual(@as(?PageTransition, null), resolve(null, .none, false));
}

test "dissolve thresholds stay within [0, 0.72]" {
    for (0..12) |r| {
        for (0..16) |col| {
            const th = dissolveThreshold(col, r);
            try std.testing.expect(th >= 0.0 and th <= 0.72);
        }
    }
}
