//! Reproducer / regression check for upstream GTK/GSK GPU bugs when rendering a 3D
//! perspective-rotated cover (`Cover.zig`) under partial redraws.
//!
//! Run with `zig build test-gsk-turn` after a GTK4 upgrade: when all cases pass on
//! `vulkan` and `gl`, `Cover.zig` can switch back from CPU projection to GSK.

const std = @import("std");
const c = @import("c");

const GrapheneMatrix = opaque {};
const GrapheneVec4 = opaque {};
extern "c" fn graphene_matrix_alloc() ?*GrapheneMatrix;
extern "c" fn graphene_matrix_init_scale(m: *GrapheneMatrix, x: f32, y: f32, z: f32) *GrapheneMatrix;
extern "c" fn graphene_matrix_free(m: *GrapheneMatrix) void;
extern "c" fn graphene_vec4_zero() *const GrapheneVec4;
extern "c" fn gtk_snapshot_push_color_matrix(snapshot: *c.GtkSnapshot, color_matrix: *const GrapheneMatrix, color_offset: *const GrapheneVec4) void;

const cover_w: f32 = 184;
const cover_h: f32 = 260;
const pad: f32 = 20;
const canvas_w: usize = @intFromFloat(cover_w + 2 * pad);
const canvas_h: usize = @intFromFloat(cover_h + 2 * pad);
const angle_deg: f32 = 45.0;
const distance: f32 = 4.0;

const Case = enum {
    single_texture,
    color_matrix_outside,
    trilinear,
    rounded_clip,
    container_shade,

    fn label(self: Case) []const u8 {
        return switch (self) {
            .single_texture => "3d(texture)",
            .color_matrix_outside => "color_matrix(3d(texture))",
            .trilinear => "3d(trilinear(texture))",
            .rounded_clip => "3d(rounded_clip(texture))",
            .container_shade => "3d(texture + shade_rect)",
        };
    }
};

fn makeCoverTexture(w: usize, h: usize) !*c.GdkTexture {
    const stride = w * 4;
    const len = stride * h;
    const data: [*]u8 = @ptrCast(c.g_malloc(len) orelse return error.OutOfMemory);
    for (0..h) |y| {
        for (0..w) |x| {
            const p = data[y * stride + x * 4 ..][0..4];
            const cell = ((x / 16) + (y / 16)) & 1;
            p[0] = if (cell != 0) 240 else 40;
            p[1] = @intCast((x * 255) / w);
            p[2] = @intCast((y * 255) / h);
            p[3] = 255;
        }
    }
    const bytes = c.g_bytes_new_take(data, len);
    defer c.g_bytes_unref(bytes);
    return @ptrCast(c.gdk_memory_texture_new(
        @intCast(w),
        @intCast(h),
        c.GDK_MEMORY_R8G8B8A8_PREMULTIPLIED,
        bytes,
        stride,
    ) orelse return error.OutOfMemory);
}

fn buildNode(cover: *c.GdkTexture, kind: Case) !*c.GskRenderNode {
    const snap = c.gtk_snapshot_new() orelse return error.OutOfMemory;

    // Solid magenta background so any missing/shifted pixels stand out
    const bg: c.GdkRGBA = .{ .red = 1, .green = 0, .blue = 1, .alpha = 1 };
    const bg_rect: c.graphene_rect_t = .{
        .origin = .{ .x = 0, .y = 0 },
        .size = .{ .width = @floatFromInt(canvas_w), .height = @floatFromInt(canvas_h) },
    };
    c.gtk_snapshot_append_color(snap, &bg, &bg_rect);

    c.gtk_snapshot_save(snap);
    c.gtk_snapshot_translate(snap, &.{ .x = pad, .y = pad });

    const shade = 1.0 - 0.3 * @sin(std.math.degreesToRadians(angle_deg));
    if (kind == .color_matrix_outside) {
        const cm = graphene_matrix_alloc() orelse return error.OutOfMemory;
        defer graphene_matrix_free(cm);
        _ = graphene_matrix_init_scale(cm, shade, shade, shade);
        gtk_snapshot_push_color_matrix(snap, cm, graphene_vec4_zero());
    }

    var buf: [48]u8 = undefined;
    const rot_str = try std.fmt.bufPrintSentinel(&buf, "rotateY({d:.2})", .{-angle_deg}, 0);
    var rot: ?*c.GskTransform = null;
    try std.testing.expect(c.gsk_transform_parse(rot_str.ptr, &rot) != 0);
    defer c.gsk_transform_unref(rot);

    c.gtk_snapshot_translate(snap, &.{ .x = cover_w / 2, .y = cover_h / 2 });
    c.gtk_snapshot_perspective(snap, distance * cover_w);
    c.gtk_snapshot_translate(snap, &.{ .x = -cover_w / 2, .y = -cover_h / 2 });
    c.gtk_snapshot_transform(snap, rot);

    const r: c.graphene_rect_t = .{
        .origin = .{ .x = 0, .y = 0 },
        .size = .{ .width = cover_w, .height = cover_h },
    };
    switch (kind) {
        .single_texture, .color_matrix_outside => c.gtk_snapshot_append_texture(snap, cover, &r),
        .trilinear => c.gtk_snapshot_append_scaled_texture(snap, cover, c.GSK_SCALING_FILTER_TRILINEAR, &r),
        .rounded_clip => {
            var outline: c.GskRoundedRect = undefined;
            _ = c.gsk_rounded_rect_init_from_rect(&outline, &r, 6.0);
            c.gtk_snapshot_push_rounded_clip(snap, &outline);
            c.gtk_snapshot_append_texture(snap, cover, &r);
            c.gtk_snapshot_pop(snap);
        },
        .container_shade => {
            c.gtk_snapshot_append_texture(snap, cover, &r);
            const sh: c.GdkRGBA = .{ .red = 0, .green = 0, .blue = 0, .alpha = 1.0 - shade };
            c.gtk_snapshot_append_color(snap, &sh, &r);
        },
    }

    if (kind == .color_matrix_outside) c.gtk_snapshot_pop(snap);
    c.gtk_snapshot_restore(snap);

    return c.gtk_snapshot_free_to_node(snap) orelse return error.OutOfMemory;
}

const Image = struct {
    data: []u8,
    w: usize,
    h: usize,

    fn download(allocator: std.mem.Allocator, tex: *c.GdkTexture) !Image {
        const w: usize = @intCast(c.gdk_texture_get_width(tex));
        const h: usize = @intCast(c.gdk_texture_get_height(tex));
        const data = try allocator.alloc(u8, w * h * 4);
        const dl = c.gdk_texture_downloader_new(tex).?;
        defer c.gdk_texture_downloader_free(dl);
        c.gdk_texture_downloader_set_format(dl, c.GDK_MEMORY_R8G8B8A8_PREMULTIPLIED);
        c.gdk_texture_downloader_download_into(dl, data.ptr, w * 4);
        return .{ .data = data, .w = w, .h = h };
    }
};

const Diff = struct {
    pixels: usize = 0,
    max_channel: u8 = 0,
};

fn compare(full: Image, sub: Image, ox: usize, oy: usize, sw: usize, sh: usize, sub_ox: usize, sub_oy: usize) Diff {
    var diff: Diff = .{};
    for (0..sh) |y| {
        for (0..sw) |x| {
            const p1 = full.data[((oy + y) * full.w + (ox + x)) * 4 ..][0..4];
            const p2 = sub.data[((sub_oy + y) * sub.w + (sub_ox + x)) * 4 ..][0..4];
            var d: u8 = 0;
            for (p1, p2) |a, b| {
                const cd: u8 = if (a > b) a - b else b - a;
                if (cd > d) d = cd;
            }
            if (d > 2) {
                diff.pixels += 1;
                if (d > diff.max_channel) diff.max_channel = d;
            }
        }
    }
    return diff;
}

fn testRenderer(allocator: std.mem.Allocator, name: []const u8, renderer: *c.GskRenderer, cover: *c.GdkTexture) !usize {
    var err: ?*c.GError = null;
    if (c.gsk_renderer_realize_for_display(renderer, c.gdk_display_get_default(), &err) == 0) {
        if (err) |e| {
            std.debug.print("=== {s}: skipped ({s}) ===\n", .{ name, e.message });
            c.g_error_free(e);
        }
        return 0;
    }
    defer c.gsk_renderer_unrealize(renderer);

    std.debug.print("=== {s} ===\n", .{name});
    var failures: usize = 0;
    const full_vp: c.graphene_rect_t = .{
        .origin = .{ .x = 0, .y = 0 },
        .size = .{ .width = @floatFromInt(canvas_w), .height = @floatFromInt(canvas_h) },
    };

    const SubRect = struct { x: usize, y: usize, w: usize, h: usize };
    const sub_vps = [_]SubRect{
        .{ .x = 100, .y = 30, .w = 80, .h = 80 }, // top-right button fade-in
        .{ .x = 0, .y = 100, .w = canvas_w, .h = 100 }, // horizontal strip
    };
    const clip_box: SubRect = .{ .x = 60, .y = 30, .w = 100, .h = 100 };

    for (std.enums.values(Case)) |kind| {
        const node = try buildNode(cover, kind);
        defer c.gsk_render_node_unref(node);

        const full_tex = c.gsk_renderer_render_texture(renderer, node, &full_vp) orelse return error.RenderFailed;
        defer c.g_object_unref(full_tex);
        const full_img = try Image.download(allocator, full_tex);
        defer allocator.free(full_img.data);

        var worst: Diff = .{};
        for (sub_vps) |vp| {
            const rect: c.graphene_rect_t = .{
                .origin = .{ .x = @floatFromInt(vp.x), .y = @floatFromInt(vp.y) },
                .size = .{ .width = @floatFromInt(vp.w), .height = @floatFromInt(vp.h) },
            };
            const sub_tex = c.gsk_renderer_render_texture(renderer, node, &rect) orelse return error.RenderFailed;
            defer c.g_object_unref(sub_tex);
            const sub_img = try Image.download(allocator, sub_tex);
            defer allocator.free(sub_img.data);
            const d = compare(full_img, sub_img, vp.x, vp.y, vp.w, vp.h, 0, 0);
            worst.pixels += d.pixels;
            worst.max_channel = @max(worst.max_channel, d.max_channel);
        }

        const clip_rect: c.graphene_rect_t = .{
            .origin = .{ .x = @floatFromInt(clip_box.x), .y = @floatFromInt(clip_box.y) },
            .size = .{ .width = @floatFromInt(clip_box.w), .height = @floatFromInt(clip_box.h) },
        };
        const clipped = c.gsk_clip_node_new(node, &clip_rect) orelse return error.OutOfMemory;
        defer c.gsk_render_node_unref(clipped);
        const clip_tex = c.gsk_renderer_render_texture(renderer, clipped, &full_vp) orelse return error.RenderFailed;
        defer c.g_object_unref(clip_tex);
        const clip_img = try Image.download(allocator, clip_tex);
        defer allocator.free(clip_img.data);
        const cd = compare(full_img, clip_img, clip_box.x, clip_box.y, clip_box.w, clip_box.h, clip_box.x, clip_box.y);
        worst.pixels += cd.pixels;
        worst.max_channel = @max(worst.max_channel, cd.max_channel);

        if (worst.pixels == 0) {
            std.debug.print("  PASS  {s}\n", .{kind.label()});
        } else {
            failures += 1;
            std.debug.print("  FAIL  {s:<26} diff_pixels={d}, max_channel_diff={d}\n", .{
                kind.label(),
                worst.pixels,
                worst.max_channel,
            });
        }
    }
    return failures;
}

test "GSK 3D turn partial redraw consistency" {
    if (c.gtk_init_check() == 0) return error.SkipZigTest;

    std.debug.print("\nGTK {d}.{d}.{d}\n", .{
        c.gtk_get_major_version(),
        c.gtk_get_minor_version(),
        c.gtk_get_micro_version(),
    });

    const allocator = std.testing.allocator;
    const cover = try makeCoverTexture(368, 520);
    defer c.g_object_unref(cover);

    var total_failures: usize = 0;

    if (c.gsk_vulkan_renderer_new()) |vk| {
        defer c.g_object_unref(vk);
        total_failures += try testRenderer(allocator, "vulkan", vk, cover);
    }
    if (c.gsk_gl_renderer_new()) |gl| {
        defer c.g_object_unref(gl);
        total_failures += try testRenderer(allocator, "gl", gl, cover);
    }
    if (c.gsk_cairo_renderer_new()) |cairo| {
        defer c.g_object_unref(cairo);
        const cairo_failures = try testRenderer(allocator, "cairo", cairo, cover);
        try std.testing.expectEqual(@as(usize, 0), cairo_failures);
    }

    try std.testing.expectEqual(@as(usize, 0), total_failures);
}
