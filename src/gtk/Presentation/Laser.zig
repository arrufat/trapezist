//! Synchronized optical laser pointer with optional seamless tapered trail in normalized slide space.
const Laser = @This();

const std = @import("std");
const c = @import("c");
const draw = @import("../draw.zig");
const SlideBox = @import("Transitions.zig").SlideBox;

pub const Sample = struct {
    nx: f32,
    ny: f32,
    time_us: i64,
};

pub const MAX_SAMPLES = 48;
/// 2 Chaikin subdivision passes over up to 48 samples produce at most 192 points.
const MAX_SMOOTH = 200;
pub const TRAIL_LIFETIME_US: i64 = 260_000;
/// Minimum normalized step between recorded trail samples.
const MIN_STEP_SQ: f32 = 0.0012 * 0.0012;

/// Laser pointer is on by default in presentation mode; 'L' toggles it.
enabled: bool = true,
trail_enabled: bool = true,
/// True while pointer is inside slide bounds and hasn't timed out from stillness.
active: bool = false,
nx: f32 = 0.5,
ny: f32 = 0.5,
samples: [MAX_SAMPLES]Sample = undefined,
/// Index of the oldest sample in the ring buffer.
start: usize = 0,
len: usize = 0,

/// Map widget pixel `(px, py)` into normalized `[0, 1] × [0, 1]` slide coordinates, or null if outside.
pub fn toNormalized(px: f64, py: f64, box: SlideBox) ?[2]f32 {
    if (box.w <= 0 or box.h <= 0) return null;
    const nx = (@as(f32, @floatCast(px)) - box.x) / box.w;
    const ny = (@as(f32, @floatCast(py)) - box.y) / box.h;
    if (nx < 0.0 or nx > 1.0 or ny < 0.0 or ny > 1.0) return null;
    return .{ nx, ny };
}

/// Map normalized `[0, 1] × [0, 1]` coordinates into widget pixels within `box`.
pub fn fromNormalized(nx: f32, ny: f32, box: SlideBox) [2]f32 {
    return .{ box.x + nx * box.w, box.y + ny * box.h };
}

pub fn clearTrail(self: *Laser) void {
    self.start = 0;
    self.len = 0;
}

pub fn hide(self: *Laser) void {
    self.active = false;
}

pub fn move(self: *Laser, nx: f32, ny: f32, now_us: i64) void {
    const cx = std.math.clamp(nx, 0.0, 1.0);
    const cy = std.math.clamp(ny, 0.0, 1.0);
    self.nx = cx;
    self.ny = cy;
    self.active = true;

    if (!self.trail_enabled) {
        self.clearTrail();
        return;
    }

    if (self.len > 0) {
        const last = self.sampleAt(self.len - 1);
        const dx = cx - last.nx;
        const dy = cy - last.ny;
        if (dx * dx + dy * dy < MIN_STEP_SQ) {
            self.samples[(self.start + self.len - 1) % MAX_SAMPLES] = .{ .nx = cx, .ny = cy, .time_us = now_us };
            return;
        }
    }
    self.push(.{ .nx = cx, .ny = cy, .time_us = now_us });
}

fn push(self: *Laser, sample: Sample) void {
    if (self.len < MAX_SAMPLES) {
        self.samples[(self.start + self.len) % MAX_SAMPLES] = sample;
        self.len += 1;
    } else {
        self.samples[self.start] = sample;
        self.start = (self.start + 1) % MAX_SAMPLES;
    }
}

pub fn sampleAt(self: *const Laser, i: usize) Sample {
    return self.samples[(self.start + i) % MAX_SAMPLES];
}

/// Drop samples older than `TRAIL_LIFETIME_US`. Returns true if any trail samples remain.
pub fn prune(self: *Laser, now_us: i64) bool {
    while (self.len > 0) {
        const age = now_us - self.sampleAt(0).time_us;
        if (age > TRAIL_LIFETIME_US) {
            self.start = (self.start + 1) % MAX_SAMPLES;
            self.len -= 1;
        } else break;
    }
    return self.len > 0;
}

const TrailPt = struct {
    x: f32,
    y: f32,
    life: f32,
};

fn chaikinPass(src: []const TrailPt, dst: []TrailPt) usize {
    if (src.len < 3) {
        const n = @min(src.len, dst.len);
        @memcpy(dst[0..n], src[0..n]);
        return n;
    }
    var n: usize = 0;
    dst[n] = src[0];
    n += 1;
    for (0..src.len - 1) |i| {
        if (n + 2 >= dst.len) break;
        const a = src[i];
        const b = src[i + 1];
        dst[n] = .{
            .x = a.x * 0.75 + b.x * 0.25,
            .y = a.y * 0.75 + b.y * 0.25,
            .life = a.life * 0.75 + b.life * 0.25,
        };
        n += 1;
        dst[n] = .{
            .x = a.x * 0.25 + b.x * 0.75,
            .y = a.y * 0.25 + b.y * 0.75,
            .life = a.life * 0.25 + b.life * 0.75,
        };
        n += 1;
    }
    if (n < dst.len) {
        dst[n] = src[src.len - 1];
        n += 1;
    }
    return n;
}

/// Apply 2 Chaikin corner-cutting passes to turn polygonal trail samples into a smooth curve.
fn smoothCurve(raw: []const TrailPt, out: *[MAX_SMOOTH]TrailPt) []const TrailPt {
    if (raw.len < 3) {
        @memcpy(out[0..raw.len], raw);
        return out[0..raw.len];
    }
    var mid: [MAX_SMOOTH]TrailPt = undefined;
    const mid_len = chaikinPass(raw, &mid);
    const out_len = chaikinPass(mid[0..mid_len], out);
    return out[0..out_len];
}

/// Fill one closed, seamlessly tapered ribbon along `pts` — zero joint beads or segment overlap.
fn appendTaperedRibbon(
    snap: draw.Snapshot,
    pts: []const TrailPt,
    max_radius: f32,
    taper_power: f32,
    color: draw.Color,
) void {
    if (pts.len < 2) return;
    var left_x: [MAX_SMOOTH]f32 = undefined;
    var left_y: [MAX_SMOOTH]f32 = undefined;
    var right_x: [MAX_SMOOTH]f32 = undefined;
    var right_y: [MAX_SMOOTH]f32 = undefined;

    const denom: f32 = @floatFromInt(pts.len - 1);
    var prev_nx: f32 = 0.0;
    var prev_ny: f32 = 1.0;

    for (pts, 0..) |pt, i| {
        const a = pts[if (i > 0) i - 1 else 0];
        const b = pts[if (i + 1 < pts.len) i + 1 else pts.len - 1];
        const tx = b.x - a.x;
        const ty = b.y - a.y;
        const tlen = @sqrt(tx * tx + ty * ty);
        var nx = prev_nx;
        var ny = prev_ny;
        if (tlen > 1e-4) {
            nx = -ty / tlen;
            ny = tx / tlen;
            prev_nx = nx;
            prev_ny = ny;
        }
        const pos = @as(f32, @floatFromInt(i)) / denom;
        const w_factor = std.math.clamp(pt.life * @sqrt(pos), 0.0, 1.0);
        const r = if (i == 0) 0.0 else max_radius * std.math.pow(f32, w_factor, taper_power);
        left_x[i] = pt.x + nx * r;
        left_y[i] = pt.y + ny * r;
        right_x[i] = pt.x - nx * r;
        right_y[i] = pt.y - ny * r;
    }

    const builder = c.gsk_path_builder_new();
    c.gsk_path_builder_move_to(builder, left_x[0], left_y[0]);
    for (1..pts.len) |i| c.gsk_path_builder_line_to(builder, left_x[i], left_y[i]);
    var i: usize = pts.len;
    while (i > 0) {
        i -= 1;
        c.gsk_path_builder_line_to(builder, right_x[i], right_y[i]);
    }
    c.gsk_path_builder_close(builder);

    const path = c.gsk_path_builder_free_to_path(builder);
    defer c.gsk_path_unref(path);
    const col: c.GdkRGBA = .{ .red = color[0], .green = color[1], .blue = color[2], .alpha = color[3] };
    c.gtk_snapshot_append_fill(snap, path, c.GSK_FILL_RULE_WINDING, &col);
}

/// Render the seamless tapered trail and glowing optical laser dot inside `box`.
/// Returns true if the trail still has animating samples and needs another frame.
pub fn render(self: *Laser, snap: draw.Snapshot, box: SlideBox, now_us: i64) bool {
    if (!self.enabled) return false;
    const has_trail = self.trail_enabled and self.prune(now_us);
    if (!self.active and !has_trail) return false;

    const scale = std.math.clamp(box.h / 720.0, 0.45, 2.2);

    if (has_trail and self.len >= 2) {
        var raw: [MAX_SAMPLES]TrailPt = undefined;
        var raw_len: usize = 0;
        const life_span: f32 = @floatFromInt(TRAIL_LIFETIME_US);
        for (0..self.len) |idx| {
            const s = self.sampleAt(idx);
            const age = @max(@as(i64, 0), now_us - s.time_us);
            const life = std.math.clamp(1.0 - @as(f32, @floatFromInt(age)) / life_span, 0.0, 1.0);
            if (life <= 0.001) continue;
            const p = fromNormalized(s.nx, s.ny, box);
            if (raw_len > 0) {
                const dx = p[0] - raw[raw_len - 1].x;
                const dy = p[1] - raw[raw_len - 1].y;
                if (dx * dx + dy * dy < 0.25) {
                    raw[raw_len - 1].life = @max(raw[raw_len - 1].life, life);
                    continue;
                }
            }
            raw[raw_len] = .{ .x = p[0], .y = p[1], .life = life };
            raw_len += 1;
        }

        if (raw_len >= 2) {
            var smooth_buf: [MAX_SMOOTH]TrailPt = undefined;
            const curve = smoothCurve(raw[0..raw_len], &smooth_buf);
            const head_life = curve[curve.len - 1].life;
            // Concentric single-fill ribbons: soft outer halo + crisp bright core
            appendTaperedRibbon(snap, curve, 6.2 * scale, 1.25, .{ 1.0, 0.10, 0.10, 0.24 * head_life });
            appendTaperedRibbon(snap, curve, 2.6 * scale, 1.55, .{ 1.0, 0.36, 0.36, 0.68 * head_life });
        }
    }

    if (self.active) {
        const pt = fromNormalized(self.nx, self.ny, box);
        const radius = 15.0 * scale;
        const rect: c.graphene_rect_t = .{
            .origin = .{ .x = pt[0] - radius, .y = pt[1] - radius },
            .size = .{ .width = radius * 2.0, .height = radius * 2.0 },
        };
        const center: c.graphene_point_t = .{ .x = pt[0], .y = pt[1] };
        const stops = [_]c.GskColorStop{
            .{ .offset = 0.0, .color = .{ .red = 1.0, .green = 0.92, .blue = 0.92, .alpha = 1.0 } },
            .{ .offset = 0.18, .color = .{ .red = 1.0, .green = 0.14, .blue = 0.14, .alpha = 0.96 } },
            .{ .offset = 0.38, .color = .{ .red = 1.0, .green = 0.08, .blue = 0.08, .alpha = 0.42 } },
            .{ .offset = 1.0, .color = .{ .red = 1.0, .green = 0.0, .blue = 0.0, .alpha = 0.0 } },
        };
        c.gtk_snapshot_append_radial_gradient(snap, &rect, &center, radius, radius, 0.0, 1.0, &stops, stops.len);
    }

    return has_trail;
}

test "normalized coordinate roundtrip and bounds check" {
    const box: SlideBox = .{ .x = 100, .y = 50, .w = 800, .h = 450 };
    try std.testing.expectEqual(@as(?[2]f32, null), toNormalized(50, 100, box));
    try std.testing.expectEqual(@as(?[2]f32, null), toNormalized(950, 100, box));
    const n = toNormalized(500, 275, box).?;
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), n[0], 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), n[1], 1e-4);
    const p = fromNormalized(n[0], n[1], box);
    try std.testing.expectApproxEqAbs(@as(f32, 500.0), p[0], 1e-3);
    try std.testing.expectApproxEqAbs(@as(f32, 275.0), p[1], 1e-3);
}

test "ring buffer wraps cleanly and prunes expired samples" {
    var laser: Laser = .{};
    for (0..60) |i| {
        const f: f32 = @as(f32, @floatFromInt(i)) / 60.0;
        laser.move(f, f * 0.5, @as(i64, @intCast(i)) * 10_000);
    }
    try std.testing.expectEqual(@as(usize, MAX_SAMPLES), laser.len);
    // Oldest sample should be index 12 (t = 120_000)
    try std.testing.expectEqual(@as(i64, 120_000), laser.sampleAt(0).time_us);
    // Prune at t = 450_000 removes everything older than 190_000
    try std.testing.expect(laser.prune(450_000));
    try std.testing.expect(laser.sampleAt(0).time_us >= 190_000);
    // Prune far in the future empties trail
    try std.testing.expect(!laser.prune(1_000_000));
    try std.testing.expectEqual(@as(usize, 0), laser.len);
}

test "chaikin smoothing preserves endpoints and refines corners" {
    const raw = [_]TrailPt{
        .{ .x = 0, .y = 0, .life = 0.2 },
        .{ .x = 50, .y = 0, .life = 0.6 },
        .{ .x = 50, .y = 50, .life = 1.0 },
    };
    var out: [MAX_SMOOTH]TrailPt = undefined;
    const curve = smoothCurve(&raw, &out);
    try std.testing.expect(curve.len > raw.len);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), curve[0].x, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 50.0), curve[curve.len - 1].x, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 50.0), curve[curve.len - 1].y, 1e-4);
    // Life stays monotonic along the smoothed curve
    for (1..curve.len) |i| try std.testing.expect(curve[i].life >= curve[i - 1].life - 1e-5);
}
