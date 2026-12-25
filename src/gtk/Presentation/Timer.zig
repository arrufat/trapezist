//! Elapsed talk timer and optional countdown with warning/overtime thresholds.
const Timer = @This();

const std = @import("std");

pub const Status = enum {
    normal,
    /// Countdown has under 2 minutes remaining.
    warning,
    /// Countdown has passed 0.
    overtime,
};

running: bool = false,
auto_started: bool = false,
accumulated_us: i64 = 0,
started_at_us: i64 = 0,
/// Optional target talk duration in seconds (null = count up).
target_seconds: ?u32 = null,

pub fn start(self: *Timer, now_us: i64) void {
    if (self.running) return;
    self.running = true;
    self.auto_started = true;
    self.started_at_us = now_us;
}

pub fn pause(self: *Timer, now_us: i64) void {
    if (!self.running) return;
    self.accumulated_us += @max(@as(i64, 0), now_us - self.started_at_us);
    self.running = false;
}

pub fn toggle(self: *Timer, now_us: i64) void {
    if (self.running) self.pause(now_us) else self.start(now_us);
}

pub fn reset(self: *Timer) void {
    self.running = false;
    self.auto_started = false;
    self.accumulated_us = 0;
    self.started_at_us = 0;
}

/// Start automatically on the first slide advance unless already started or paused by the user.
pub fn onSlideAdvanced(self: *Timer, now_us: i64) void {
    if (!self.auto_started and !self.running and self.accumulated_us == 0) {
        self.start(now_us);
    }
}

pub fn elapsedSeconds(self: *const Timer, now_us: i64) u64 {
    const extra: i64 = if (self.running) @max(@as(i64, 0), now_us - self.started_at_us) else 0;
    return @intCast(@divTrunc(self.accumulated_us + extra, 1_000_000));
}

pub fn status(self: *const Timer, now_us: i64) Status {
    const target = self.target_seconds orelse return .normal;
    const elapsed = self.elapsedSeconds(now_us);
    if (elapsed > target) return .overtime;
    const rem = target - elapsed;
    if (rem <= 120) return .warning;
    return .normal;
}

/// Format elapsed (or remaining/overtime countdown) into `buf` as NUL-terminated text.
pub fn formatDisplay(self: *const Timer, now_us: i64, buf: []u8) [:0]const u8 {
    const elapsed = self.elapsedSeconds(now_us);
    if (self.target_seconds) |target| {
        if (elapsed <= target) {
            return formatDuration(target - elapsed, false, buf);
        }
        return formatDuration(elapsed - target, true, buf);
    }
    return formatDuration(elapsed, false, buf);
}

pub fn formatDuration(secs: u64, negative: bool, buf: []u8) [:0]const u8 {
    const h = secs / 3600;
    const m = (secs % 3600) / 60;
    const s = secs % 60;
    const prefix: []const u8 = if (negative) "-" else "";
    if (h > 0) {
        return std.fmt.bufPrintSentinel(buf, "{s}{d}:{d:0>2}:{d:0>2}", .{ prefix, h, m, s }, 0) catch "00:00";
    }
    return std.fmt.bufPrintSentinel(buf, "{s}{d:0>2}:{d:0>2}", .{ prefix, m, s }, 0) catch "00:00";
}

test "elapsed accumulation, pause/resume, auto-start and countdown formatting" {
    var t: Timer = .{};
    var buf: [32]u8 = undefined;

    try std.testing.expectEqualStrings("00:00", t.formatDisplay(0, &buf));
    t.onSlideAdvanced(1_000_000);
    try std.testing.expect(t.running);
    try std.testing.expectEqualStrings("01:05", t.formatDisplay(66_000_000, &buf));

    t.pause(66_000_000);
    try std.testing.expect(!t.running);
    // Advancing slides while manually paused doesn't auto-restart
    t.onSlideAdvanced(100_000_000);
    try std.testing.expect(!t.running);
    try std.testing.expectEqualStrings("01:05", t.formatDisplay(100_000_000, &buf));

    // Countdown warning & overtime
    t.target_seconds = 180; // 3:00
    try std.testing.expectEqual(Status.warning, t.status(100_000_000));
    try std.testing.expectEqualStrings("01:55", t.formatDisplay(100_000_000, &buf));

    t.start(100_000_000);
    try std.testing.expectEqual(Status.overtime, t.status(230_000_000));
    try std.testing.expectEqualStrings("-00:15", t.formatDisplay(230_000_000, &buf));

    // Hour formatting
    try std.testing.expectEqualStrings("1:02:03", formatDuration(3723, false, &buf));
    t.reset();
    try std.testing.expectEqual(@as(u64, 0), t.elapsedSeconds(500_000_000));
}
