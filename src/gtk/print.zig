//! Printing: a PDF sent as itself through GtkPrintDialog, other documents through
//! GtkPrintOperation with pages rendered as images.

const std = @import("std");
const builtin = @import("builtin");
const c = @import("c");
const ui = @import("ui.zig");
const RenderedPixmap = @import("core").Document.RenderedPixmap;

const gpa = std.heap.c_allocator;

const PRINT_DPI = 300.0;

comptime {
    // Pages come as BGRA, which is Cairo's RGB24 layout only on little-endian hosts
    std.debug.assert(builtin.cpu.arch.endian() == .little);
}

/// `render(target, page_index, dpi)` gives opaque BGRA with Cairo's RGB24 stride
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

    // Blocks until printing is done
    var err: ?*c.GError = null;
    _ = c.gtk_print_operation_run(op, c.GTK_PRINT_OPERATION_ACTION_PRINT_DIALOG, parent, &err);
    if (err) |e| c.g_error_free(e);
}

/// Where a PDF is printed as itself, so the printer gets its text and vectors rather than
/// pictures of its pages; GtkPrintDialog can't send it on Windows
pub const prints_pdf = builtin.os.tag != .windows;

/// Settings chosen last, offered again the next time
var last_settings: ?*c.GtkPrintSettings = null;

/// Ask for a printer and pages through GtkPrintDialog (the print portal in a sandbox), then
/// print the PDF `write(target, pages, path)` writes there; `write` says why when it can't,
/// and `failed(target, reason)` is called when the printing fails. `target` lives as long
/// as `parent`.
pub fn printPdf(
    io: std.Io,
    parent: *c.GtkWindow,
    page_count: usize,
    current_page: usize,
    comptime T: type,
    target: *T,
    comptime write: fn (*T, []const usize, [:0]const u8) bool,
    comptime failed: fn (*T, [*:0]const u8) void,
) void {
    if (page_count == 0) return;
    const Job = struct {
        io: std.Io,
        dialog: *c.GtkPrintDialog,
        /// Cleared as the window goes, and `target` with it
        parent: ?*c.GtkWindow,
        target: *T,
        page_count: usize,
        current_page: usize,
        /// The PDF sent to the printer, removed once sent
        path: ?[:0]u8 = null,

        fn alive(job: *@This()) ?*T {
            return if (job.parent != null) job.target else null;
        }

        fn deinit(job: *@This()) void {
            if (job.path) |p| {
                std.Io.Dir.deleteFileAbsolute(job.io, p) catch {};
                gpa.free(p);
            }
            if (job.parent) |p| c.g_object_remove_weak_pointer(ui.cast(*c.GObject, p), @ptrCast(&job.parent));
            c.g_object_unref(job.dialog);
            gpa.destroy(job);
        }

        fn createTempPath(job: *@This()) ?[:0]u8 {
            const dir = std.mem.span(c.g_get_tmp_dir());
            for (0..16) |_| {
                var rnd: [8]u8 = undefined;
                job.io.random(&rnd);
                const hex = std.fmt.bytesToHex(rnd, .lower);
                const path = std.fmt.allocPrintSentinel(gpa, "{s}{c}trapezist-print-{s}.pdf", .{ dir, std.Io.Dir.path.sep, hex }, 0) catch return null;
                const file = std.Io.Dir.createFileAbsolute(job.io, path, .{ .exclusive = true }) catch |err| {
                    gpa.free(path);
                    if (err == error.PathAlreadyExists) continue;
                    return null;
                };
                file.close(job.io);
                return path;
            }
            return null;
        }

        fn onSetup(source: ?*c.GObject, res: ?*c.GAsyncResult, data: ?*anyopaque) callconv(.c) void {
            const job: *@This() = ui.cast(*@This(), data.?);
            var err: ?*c.GError = null;
            const setup = c.gtk_print_dialog_setup_finish(ui.cast(*c.GtkPrintDialog, source.?), res, &err) orelse {
                if (err) |e| {
                    if (job.alive()) |t| if (!dismissed(e)) failed(t, e.message);
                    c.g_error_free(e);
                }
                return job.deinit();
            };
            defer c.gtk_print_setup_unref(setup);
            const t = job.alive() orelse return job.deinit();
            const settings = c.gtk_print_setup_get_print_settings(setup);
            if (settings) |s| remember(s);

            const pages = chosenPages(settings, job.page_count, job.current_page) catch return job.deinit();
            defer gpa.free(pages);
            if (pages.len == 0) return job.deinit();

            const path = job.createTempPath() orelse {
                failed(t, "Couldn't create a temporary file");
                return job.deinit();
            };
            job.path = path;
            if (!write(t, pages, path)) return job.deinit();

            const file = c.g_file_new_for_path(path.ptr);
            defer c.g_object_unref(file);
            c.gtk_print_dialog_print_file(job.dialog, job.parent, setup, file, null, &onPrinted, job);
        }

        fn onPrinted(source: ?*c.GObject, res: ?*c.GAsyncResult, data: ?*anyopaque) callconv(.c) void {
            const job: *@This() = ui.cast(*@This(), data.?);
            defer job.deinit();
            var err: ?*c.GError = null;
            if (c.gtk_print_dialog_print_file_finish(ui.cast(*c.GtkPrintDialog, source.?), res, &err) != 0) return;
            const e = err orelse return;
            defer c.g_error_free(e);
            if (job.alive()) |t| if (!dismissed(e)) failed(t, e.message);
        }
    };

    const job = gpa.create(Job) catch return;
    job.* = .{
        .io = io,
        .dialog = c.gtk_print_dialog_new().?,
        .parent = parent,
        .target = target,
        .page_count = page_count,
        .current_page = current_page,
    };
    c.g_object_add_weak_pointer(ui.cast(*c.GObject, parent), @ptrCast(&job.parent));
    if (last_settings) |s| c.gtk_print_dialog_set_print_settings(job.dialog, s);
    c.gtk_print_dialog_setup(job.dialog, parent, null, &Job.onSetup, job);
}

/// Keep `settings` for the next time, printing to a file as PDF, as that is what is sent
fn remember(settings: *c.GtkPrintSettings) void {
    const copy = c.gtk_print_settings_copy(settings) orelse return;
    c.gtk_print_settings_set(copy, c.GTK_PRINT_SETTINGS_OUTPUT_FILE_FORMAT, "pdf");
    if (last_settings) |s| c.g_object_unref(s);
    last_settings = copy;
}

fn dismissed(e: *c.GError) bool {
    return e.domain == c.gtk_dialog_error_quark() and
        (e.code == c.GTK_DIALOG_ERROR_DISMISSED or e.code == c.GTK_DIALOG_ERROR_CANCELLED);
}

/// The pages the settings ask for, in their order and each once: the print job sends a
/// file whole, whatever pages are chosen
fn chosenPages(settings: ?*c.GtkPrintSettings, page_count: usize, current_page: usize) ![]usize {
    const s = settings orelse return allPages(page_count);
    switch (c.gtk_print_settings_get_print_pages(s)) {
        c.GTK_PRINT_PAGES_CURRENT => return gpa.dupe(usize, &.{@min(current_page, page_count - 1)}),
        c.GTK_PRINT_PAGES_RANGES => {},
        else => return allPages(page_count),
    }
    var n: c_int = 0;
    const ranges = c.gtk_print_settings_get_page_ranges(s, &n) orelse return allPages(page_count);
    defer c.g_free(ranges);

    const seen = try gpa.alloc(bool, page_count);
    defer gpa.free(seen);
    @memset(seen, false);
    var pages: std.ArrayList(usize) = .empty;
    errdefer pages.deinit(gpa);
    for (ranges[0..@intCast(n)]) |r| {
        if (r.start < 0 or r.end < r.start or r.start >= page_count) continue;
        const last = @min(@as(usize, @intCast(r.end)), page_count - 1);
        for (@as(usize, @intCast(r.start))..last + 1) |p| {
            if (seen[p]) continue;
            seen[p] = true;
            try pages.append(gpa, p);
        }
    }
    return pages.toOwnedSlice(gpa);
}

fn allPages(page_count: usize) ![]usize {
    const pages = try gpa.alloc(usize, page_count);
    for (pages, 0..) |*p, i| p.* = i;
    return pages;
}
