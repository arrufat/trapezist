//! Textures and GtkSnapshot drawing helpers.

const c = @import("c");

pub const Snapshot = *c.GtkSnapshot;
pub const Texture = *c.GdkTexture;
pub const Color = [4]f32;

pub fn rgba3(rgb: [3]f32, alpha: f32) Color {
    return .{ rgb[0], rgb[1], rgb[2], alpha };
}

pub fn withAlpha(color: c.GdkRGBA, alpha: f32) Color {
    return .{ color.red, color.green, color.blue, alpha };
}

/// `free_fn` releases `samples` once GTK is done with them (including when returning null)
pub fn textureFromRgba(samples: [*]u8, len: usize, width: c_int, height: c_int, stride: c_int, premultiplied: bool, free_fn: *const fn (?*anyopaque) callconv(.c) void) ?Texture {
    const bytes = c.g_bytes_new_with_free_func(samples, len, free_fn, samples);
    defer c.g_bytes_unref(bytes);
    const format: c.GdkMemoryFormat = if (premultiplied) c.GDK_MEMORY_R8G8B8A8_PREMULTIPLIED else c.GDK_MEMORY_R8G8B8A8;
    return @ptrCast(c.gdk_memory_texture_new(width, height, format, bytes, @intCast(stride)));
}

pub fn unref(tex: Texture) void {
    c.g_object_unref(tex);
}

pub fn bounds(x: f32, y: f32, w: f32, h: f32) c.graphene_rect_t {
    return .{ .origin = .{ .x = x, .y = y }, .size = .{ .width = w, .height = h } };
}

fn rgba(color: Color) c.GdkRGBA {
    return .{ .red = color[0], .green = color[1], .blue = color[2], .alpha = color[3] };
}

pub fn roundedRectShape(x: f32, y: f32, w: f32, h: f32, radius: f32) c.GskRoundedRect {
    var outline: c.GskRoundedRect = undefined;
    const r = bounds(x, y, w, h);
    _ = c.gsk_rounded_rect_init_from_rect(&outline, &r, radius);
    return outline;
}

/// Rotate what follows clockwise about (cx, cy) until `restore`
pub fn pushRotation(snap: Snapshot, cx: f32, cy: f32, degrees: f32) void {
    c.gtk_snapshot_save(snap);
    c.gtk_snapshot_translate(snap, &c.graphene_point_t{ .x = cx, .y = cy });
    c.gtk_snapshot_rotate(snap, degrees);
    c.gtk_snapshot_translate(snap, &c.graphene_point_t{ .x = -cx, .y = -cy });
}

pub fn restore(snap: Snapshot) void {
    c.gtk_snapshot_restore(snap);
}

pub fn rect(snap: Snapshot, x: f32, y: f32, w: f32, h: f32, color: Color) void {
    const col = rgba(color);
    const r = bounds(x, y, w, h);
    c.gtk_snapshot_append_color(snap, &col, &r);
}

pub fn roundedRect(snap: Snapshot, x: f32, y: f32, w: f32, h: f32, radius: f32, color: Color) void {
    if (radius <= 0) return rect(snap, x, y, w, h, color);
    const outline = roundedRectShape(x, y, w, h, radius);
    c.gtk_snapshot_push_rounded_clip(snap, &outline);
    rect(snap, x, y, w, h, color);
    c.gtk_snapshot_pop(snap);
}

/// (x, y) is the top left corner
pub fn layout(snap: Snapshot, pango_layout: *c.PangoLayout, x: f32, y: f32, color: Color) void {
    c.gtk_snapshot_save(snap);
    c.gtk_snapshot_translate(snap, &c.graphene_point_t{ .x = x, .y = y });
    const col = rgba(color);
    c.gtk_snapshot_append_layout(snap, pango_layout, &col);
    c.gtk_snapshot_restore(snap);
}

/// A blank page with its shadow
pub fn paper(snap: Snapshot, x: f32, y: f32, w: f32, h: f32, color: Color) void {
    const outline = roundedRectShape(x, y, w, h, 0);
    const col = rgba(.{ 0, 0, 0, 0.28 });
    c.gtk_snapshot_append_outset_shadow(snap, &outline, &col, 0, 2, 1, 6);
    rect(snap, x, y, w, h, color);
}

pub const white: Color = .{ 1.0, 1.0, 1.0, 1.0 };
const dark_paper: Color = .{ 30.0 / 255.0, 30.0 / 255.0, 34.0 / 255.0, 1.0 };

/// Page paper fill color for light or dark reading mode.
pub fn paperColor(dark: bool) Color {
    return if (dark) dark_paper else white;
}
/// Default accent color for selections, links, and handles.
pub const accent = [3]f32{ 0.21, 0.52, 0.89 };

/// `trilinear` smooths a texture drawn far from its own size
pub fn texture(snap: Snapshot, tex: Texture, x: f32, y: f32, w: f32, h: f32, trilinear: bool) void {
    const r = bounds(x, y, w, h);
    if (trilinear) {
        c.gtk_snapshot_append_scaled_texture(snap, tex, c.GSK_SCALING_FILTER_TRILINEAR, &r);
    } else {
        c.gtk_snapshot_append_texture(snap, tex, &r);
    }
}

/// Drawn inside (x, y, w, h)
pub fn border(snap: Snapshot, x: f32, y: f32, w: f32, h: f32, thickness: f32, color: Color) void {
    const outline = roundedRectShape(x, y, w, h, 3);
    const widths = [4]f32{ thickness, thickness, thickness, thickness };
    const col = rgba(color);
    const colors = [4]c.GdkRGBA{ col, col, col, col };
    c.gtk_snapshot_append_border(snap, &outline, &widths, &colors);
}

/// `xy` is x0, y0, x1, y1, ...; a single point draws a dot
pub fn polyline(snap: Snapshot, xy: []const f32, line_width: f32, color: Color) void {
    if (xy.len < 2) return;
    const builder = c.gsk_path_builder_new();
    c.gsk_path_builder_move_to(builder, xy[0], xy[1]);
    if (xy.len < 4) {
        c.gsk_path_builder_line_to(builder, xy[0] + 0.5, xy[1] + 0.5);
    } else {
        var i: usize = 2;
        while (i + 1 < xy.len) : (i += 2) c.gsk_path_builder_line_to(builder, xy[i], xy[i + 1]);
    }
    strokePath(snap, builder, line_width, color, .round);
}

/// Takes `builder`
pub fn fillPath(snap: Snapshot, builder: ?*c.GskPathBuilder, color: Color) void {
    const path = c.gsk_path_builder_free_to_path(builder);
    defer c.gsk_path_unref(path);
    const col = rgba(color);
    c.gtk_snapshot_append_fill(snap, path, c.GSK_FILL_RULE_WINDING, &col);
}

pub fn ellipse(snap: Snapshot, x: f32, y: f32, w: f32, h: f32, line_width: f32, color: Color) void {
    const builder = c.gsk_path_builder_new();
    const cx = x + w / 2.0;
    const cy = y + h / 2.0;
    // Four quarter arcs, each a conic of weight √2/2
    const k: f32 = @sqrt(2.0) / 2.0;
    c.gsk_path_builder_move_to(builder, x + w, cy);
    c.gsk_path_builder_conic_to(builder, x + w, y + h, cx, y + h, k);
    c.gsk_path_builder_conic_to(builder, x, y + h, x, cy, k);
    c.gsk_path_builder_conic_to(builder, x, y, cx, y, k);
    c.gsk_path_builder_conic_to(builder, x + w, y, x + w, cy, k);
    c.gsk_path_builder_close(builder);
    strokePath(snap, builder, line_width, color, .miter);
}

/// Square-cornered
pub fn rectOutline(snap: Snapshot, x: f32, y: f32, w: f32, h: f32, line_width: f32, color: Color) void {
    const lw = if (line_width > 0.5) line_width else 1.0;
    const half = lw * 0.5;
    const rx = if (w >= 0) x else x + w;
    const ry = if (h >= 0) y else y + h;
    const outline = roundedRectShape(rx - half, ry - half, @abs(w) + lw, @abs(h) + lw, 0);
    const widths = [4]f32{ lw, lw, lw, lw };
    const col = rgba(color);
    const colors = [4]c.GdkRGBA{ col, col, col, col };
    c.gtk_snapshot_append_border(snap, &outline, &widths, &colors);
}

/// Mitred strokes have butt caps
const Joins = enum { round, miter };

fn strokePath(snap: Snapshot, builder: ?*c.GskPathBuilder, line_width: f32, color: Color, joins: Joins) void {
    const path = c.gsk_path_builder_free_to_path(builder);
    defer c.gsk_path_unref(path);
    const stroke = c.gsk_stroke_new(if (line_width > 0.5) line_width else 1.0);
    defer c.gsk_stroke_free(stroke);
    switch (joins) {
        .round => {
            c.gsk_stroke_set_line_cap(stroke, c.GSK_LINE_CAP_ROUND);
            c.gsk_stroke_set_line_join(stroke, c.GSK_LINE_JOIN_ROUND);
        },
        .miter => c.gsk_stroke_set_line_join(stroke, c.GSK_LINE_JOIN_MITER),
    }
    const col = rgba(color);
    c.gtk_snapshot_append_stroke(snap, path, stroke, &col);
}
