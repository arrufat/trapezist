//! Synchronized optical laser pointer with optional fading trail in normalized slide space.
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

pub const MAX_SAMPLES = 32;
pub const TRAIL_LIFETIME_US: i64 = 300_000;
/// Minimum normalized step between recorded trail samples.
const MIN_STEP_SQ: f32 = 0.0025 * 0.0025;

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

/// Render the fading trail and glowing optical laser dot inside `box`.
/// Returns true if the trail still has animating samples and needs another frame.
pub fn render(self: *Laser, snap: draw.Snapshot, box: SlideBox, now_us: i64) bool {
    if (!self.enabled) return false;
    const has_trail = self.trail_enabled and self.prune(now_us);
    if (!self.active and !has_trail) return false;

    const scale = std.math.clamp(box.h / 720.0, 0.45, 2.2);

    if (has_trail and self.len >= 2) {
        for (1..self.len) |i| {
            const a = self.sampleAt(i - 1);
            const b = self.sampleAt(i);
            const age = @max(@as(i64, 0), now_us - b.time_us);
            const life = 1.0 - @as(f32, @floatFromInt(age)) / @as(f32, @floatFromInt(TRAIL_LIFETIME_US));
            if (life <= 0.0) continue;
            const alpha = life * life * 0.58;
            const width = (1.5 + 4.5 * life) * scale;
            const pa = fromNormalized(a.nx, a.ny, box);
            const pb = fromNormalized(b.nx, b.ny, box);
            const pts = [_]f32{ pa[0], pa[1], pb[0], pb[1] };
            draw.polyline(snap, &pts, width, .{ 1.0, 0.12, 0.12, alpha });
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
    for (0..40) |i| {
        const f: f32 = @as(f32, @floatFromInt(i)) / 40.0;
        laser.move(f, f * 0.5, @as(i64, @intCast(i)) * 10_000);
    }
    try std.testing.expectEqual(@as(usize, MAX_SAMPLES), laser.len);
    // Oldest sample should be index 8 (t = 80_000)
    try std.testing.expectEqual(@as(i64, 80_000), laser.sampleAt(0).time_us);
    // Prune at t = 450_000 removes everything older than 150_000
    try std.testing.expect(laser.prune(450_000));
    try std.testing.expect(laser.sampleAt(0).time_us >= 150_000);
    // Prune far in the future empties trail
    try std.testing.expect(!laser.prune(1_000_000));
    try std.testing.expectEqual(@as(usize, 0), laser.len);
}
