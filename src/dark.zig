//! Dark mode: pages keep their hues with luminance inverted, onto charcoal paper (#1e1e22)
//! with warm off-white ink (#e8e8e4)

/// The colours fz_tint_pixmap maps black and white to, after fz_invert_pixmap_luminance.
/// That leaves white at 4, not 0: black sits that far below the paper, for white to land
/// on it.
pub const tint = .{ .black = 0x1b1b1f, .white = 0xe8e8e4 };

/// Recolour one 8-bit RGB pixel as MuPDF recolours pages, so UI colours match them
pub fn pixel(p: *[3]u8) void {
    const r: i32 = p[0];
    const g: i32 = p[1];
    const b: i32 = p[2];
    const luma2 = (39336 * r + 76884 * g + 14900 * b + 32768) >> 16;
    inline for (0..3, [3]i32{ r, g, b }) |i, v| {
        const shift = 8 * (2 - i);
        const black: i32 = (tint.black >> shift) & 0xff;
        const white: i32 = (tint.white >> shift) & 0xff;
        const inv = @min(255, @max(0, v + 259 - luma2));
        p[i] = @intCast(black + mul255(inv, white - black));
    }
}

/// a * b / 255, rounded as MuPDF's fz_mul255
fn mul255(a: i32, b: i32) i32 {
    var x = a * b + 128;
    x += x >> 8;
    return x >> 8;
}

/// Recolour a buffer of premultiplied RGBA, such as an annotation drawn over transparency,
/// which MuPDF only recolours as opaque
pub fn premultiplied(buf: [*]u8, width: usize, height: usize, stride: usize) void {
    for (0..height) |y| {
        var p = buf + y * stride;
        for (0..width) |_| {
            defer p += 4;
            const a: u32 = p[3];
            if (a == 0) continue;
            for (0..3) |k| p[k] = @intCast((@as(u32, p[k]) * 255 + a / 2) / a);
            pixel(p[0..3]);
            for (0..3) |k| p[k] = @intCast((@as(u32, p[k]) * a + 127) / 255);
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
    try std.testing.expectEqual([3]u8{ 232, 232, 228 }, black);
}
