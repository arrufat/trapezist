//! Dark mode: pages keep their hues with luminance inverted, onto charcoal paper (#1e1e22)
//! with warm off-white ink (#e8e8e4)

const paper = [3]i32{ 30, 30, 34 };
const ink = [3]i32{ 232, 232, 228 };

/// Recolour one 8-bit RGB pixel
pub fn pixel(p: *[3]u8) void {
    const r: i32 = p[0];
    const g: i32 = p[1];
    const b: i32 = p[2];
    const lum = (77 * r + 150 * g + 29 * b) >> 8;
    const delta = 255 - 2 * lum;
    inline for (0..3, [3]i32{ r, g, b }) |i, v| {
        const inv = @min(255, @max(0, v + delta));
        p[i] = @intCast(paper[i] + ((inv * (ink[i] - paper[i])) >> 8));
    }
}

/// Recolour an RGBA buffer, its colour premultiplied by alpha or not
pub fn rgba(buf: [*]u8, width: usize, height: usize, stride: usize, premultiplied: bool) void {
    for (0..height) |y| {
        var p = buf + y * stride;
        for (0..width) |_| {
            defer p += 4;
            const a: u32 = p[3];
            if (!premultiplied) {
                pixel(p[0..3]);
            } else if (a > 0) {
                for (0..3) |k| p[k] = @intCast((@as(u32, p[k]) * 255 + a / 2) / a);
                pixel(p[0..3]);
                for (0..3) |k| p[k] = @intCast((@as(u32, p[k]) * a + 127) / 255);
            }
        }
    }
}

/// The colour a page drawn in `rgb` (0..1) shows in dark mode
pub fn color(rgb: [3]f32) [3]f32 {
    var p: [3]u8 = undefined;
    for (&p, rgb) |*v, f| v.* = @intFromFloat(@round(@min(1, @max(0, f)) * 255));
    pixel(&p);
    var out: [3]f32 = undefined;
    for (&out, p) |*f, v| f.* = @as(f32, @floatFromInt(v)) / 255;
    return out;
}

test "white paper turns charcoal and black ink off-white" {
    const std = @import("std");
    var white = [3]u8{ 255, 255, 255 };
    pixel(&white);
    try std.testing.expectEqual([3]u8{ 30, 30, 34 }, white);
    var black = [3]u8{ 0, 0, 0 };
    pixel(&black);
    try std.testing.expectEqual([3]u8{ 231, 231, 227 }, black);
}
