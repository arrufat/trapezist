//! Page, tile, thumbnail, and area-PNG rendering C API exports.

const std = @import("std");
const common = @import("common.zig");
const Document = common.Document;
const mupdf = common.mupdf;
const Status = common.Status;
const Rect = common.Rect;

pub const RenderContext = mupdf.Ctx;

pub const Pixmap = extern struct {
    samples: ?[*]u8,
    len: usize,
    width: i32,
    height: i32,
    stride: i32,
};

pub const Clip = extern struct {
    x: i32,
    y: i32,
    w: i32,
    h: i32,
};

pub export fn tpz_render_context_new(doc: *Document) ?*RenderContext {
    return mupdf.Ctx.clone(doc.root_ctx);
}

pub export fn tpz_render_context_free(ctx: ?*RenderContext) void {
    if (ctx) |c| c.deinit();
}

pub export fn tpz_render_page(
    doc: *Document,
    ctx: *RenderContext,
    page: i32,
    scale: f32,
    rotation: i32,
    dark: bool,
    clip: ?*const Clip,
    out: *Pixmap,
) Status {
    out.* = .{ .samples = null, .len = 0, .width = 0, .height = 0, .stride = 0 };
    const i = common.pageIndex(doc, page) orelse return .out_of_range;
    if (!(scale > 0) or @mod(rotation, 90) != 0) return .invalid_argument;
    const tile: ?Document.Clip = if (clip) |c| .{ .x = c.x, .y = c.y, .w = c.w, .h = c.h } else null;
    const pix = doc.renderPage(ctx, i, scale, rotation, dark, tile, true) orelse return .render_failed;
    out.* = .{ .samples = pix.samples, .len = pix.len, .width = pix.width, .height = pix.height, .stride = pix.stride };
    return .ok;
}

pub export fn tpz_render_thumbnail(
    doc: *Document,
    ctx: *RenderContext,
    page: i32,
    width: i32,
    height: i32,
    dark: bool,
    out: *Pixmap,
) Status {
    out.* = .{ .samples = null, .len = 0, .width = 0, .height = 0, .stride = 0 };
    const i = common.pageIndex(doc, page) orelse return .out_of_range;
    if (width <= 0 or height <= 0) return .invalid_argument;
    const pix = doc.renderPageTransient(ctx, i, @intCast(width), @intCast(height), dark) orelse return .render_failed;
    out.* = .{ .samples = pix.samples, .len = pix.len, .width = pix.width, .height = pix.height, .stride = pix.stride };
    return .ok;
}

pub export fn tpz_render_error(ctx: *RenderContext) [*:0]const u8 {
    return mupdf.caughtMessage(ctx).ptr;
}

pub export fn tpz_pixmap_free(pix: ?*Pixmap) void {
    const p = pix orelse return;
    if (p.samples) |s| std.c.free(s);
    p.* = .{ .samples = null, .len = 0, .width = 0, .height = 0, .stride = 0 };
}

pub export fn tpz_render_area_png(
    doc: *Document,
    page: i32,
    x0: f32,
    y0: f32,
    x1: f32,
    y1: f32,
    scale: f32,
    out: *?[*]u8,
    len: *usize,
) Status {
    out.* = null;
    len.* = 0;
    const i = common.pageIndex(doc, page) orelse return .out_of_range;
    if (!(scale > 0)) return .invalid_argument;
    const area: Rect = .{ .x0 = @min(x0, x1), .y0 = @min(y0, y1), .x1 = @max(x0, x1), .y1 = @max(y0, y1) };
    if (!(area.x1 > area.x0 and area.y1 > area.y0)) return .invalid_argument;
    const png = doc.renderAreaPng(i, area, scale) catch |e| return common.failed(e, .render_failed);
    common.setBytesOut(png, out, len);
    return .ok;
}
