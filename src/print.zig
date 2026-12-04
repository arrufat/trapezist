//! Printing through GtkPrintOperation, with pages rendered as images.

const std = @import("std");
const builtin = @import("builtin");
const c = @import("c");
const ui = @import("gtk_util.zig");
const RenderedPixmap = @import("Document.zig").RenderedPixmap;

const PRINT_DPI = 300.0;

comptime {
    // Pages come as BGRA, which is Cairo's RGB24 layout only on little-endian hosts
    std.debug.assert(builtin.cpu.arch.endian() == .little);
}

/// Show the print dialog and print `page_count` pages, each rendered by
/// `render(target, page_index, dpi)` as opaque BGRA with Cairo's RGB24 stride.
pub fn printDocument(
    parent: *c.GtkWindow,
    page_count: usize,
    comptime T: type,
    target: *T,
    comptime render: fn (*T, usize, f32) ?RenderedPixmap,
) void {
    if (page_count == 0) return;
    const Handler = struct {
        fn drawPage(_: *c.GtkPrintOperation, context: *c.GtkPrintContext, page_nr: c_int, data: ?*anyopaque) callconv(.c) void {
            const pix = render(ui.cast(*T, data.?), @intCast(page_nr), PRINT_DPI) orelse return;
            defer pix.deinit();
            if (pix.width <= 0 or pix.height <= 0) return;
            if (pix.stride != c.cairo_format_stride_for_width(c.CAIRO_FORMAT_RGB24, pix.width)) return;

            const surface = c.cairo_image_surface_create_for_data(pix.samples, c.CAIRO_FORMAT_RGB24, pix.width, pix.height, pix.stride);
            defer c.cairo_surface_destroy(surface);
            const cr = c.gtk_print_context_get_cairo_context(context);
            const ctx_w = c.gtk_print_context_get_width(context);
            const ctx_h = c.gtk_print_context_get_height(context);
            const w: f64 = @floatFromInt(pix.width);
            const h: f64 = @floatFromInt(pix.height);

            // Fit the page and centre it
            const s = @min(ctx_w / w, ctx_h / h);
            c.cairo_save(cr);
            defer c.cairo_restore(cr);
            c.cairo_translate(cr, (ctx_w - w * s) * 0.5, (ctx_h - h * s) * 0.5);
            c.cairo_scale(cr, s, s);
            c.cairo_set_source_surface(cr, surface, 0.0, 0.0);
            c.cairo_paint(cr);
        }
    };

    const op = c.gtk_print_operation_new();
    defer c.g_object_unref(op);
    c.gtk_print_operation_set_n_pages(op, @intCast(page_count));
    c.gtk_print_operation_set_use_full_page(op, 1);
    c.gtk_print_operation_set_unit(op, c.GTK_UNIT_POINTS);
    c.gtk_print_operation_set_embed_page_setup(op, 1);
    ui.connect(op, "draw-page", &Handler.drawPage, target);

    // Runs to completion: the dialog and the printing happen within this call
    var err: ?*c.GError = null;
    _ = c.gtk_print_operation_run(op, c.GTK_PRINT_OPERATION_ACTION_PRINT_DIALOG, parent, &err);
    if (err) |e| c.g_error_free(e);
}
