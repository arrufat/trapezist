//! An export under way: pages written a few at a time between frames, so the window
//! stays responsive, with a toast telling how far it got and a button to stop it.
const Export = @This();

const std = @import("std");
const c = @import("c");

const Document = @import("../../Document.zig");
const Window = @import("../../Window.zig");
const ui = @import("../../ui.zig");
const cast = ui.cast;

/// How long a turn of writing may hold the main loop
const SLICE_US = 30_000;

window: ?*Window = null,
doc: ?*Document = null,
handle: ?Document.Export = null,
/// The pages to write, owned, and how many are written
pages: []usize = &.{},
next: usize = 0,
idle: c_uint = 0,
toast: ?*c.AdwToast = null,
/// The file written, removed if the export stops; null for images, written to a folder
file: ?[:0]u8 = null,
/// What the toast says once done
done: [256]u8 = undefined,
done_len: usize = 0,

pub fn running(self: *const Export) bool {
    return self.handle != null;
}

/// Write `pages` (owned, taken even on failure) of `doc` to `path` as `format` with the
/// writer's `options`; `file` says it is one file, rather than images
pub fn start(
    self: *Export,
    w: *Window,
    doc: *Document,
    pages: []usize,
    path: [:0]const u8,
    format: [*:0]const u8,
    options: [*:0]const u8,
    file: bool,
    done: []const u8,
) void {
    self.stop(false);
    const handle = doc.exportBegin(path, format, options) catch {
        w.allocator.free(pages);
        return w.showDocError("Failed to export");
    };
    self.* = .{
        .window = w,
        .doc = doc,
        .handle = handle,
        .pages = pages,
        .file = if (file) w.allocator.dupeSentinel(u8, path, 0) catch null else null,
    };
    const n = @min(done.len, self.done.len);
    @memcpy(self.done[0..n], done[0..n]);
    self.done_len = n;

    const toast = c.adw_toast_new("Exporting…");
    c.adw_toast_set_timeout(toast, 0);
    c.adw_toast_set_button_label(toast, "Stop");
    ui.connect(toast, "button-clicked", &onStopClicked, self);
    ui.connect(toast, "dismissed", &onDismissed, self);
    self.toast = cast(*c.AdwToast, c.g_object_ref(toast));
    c.adw_toast_overlay_add_toast(w.toast_overlay, toast);
    self.idle = c.g_idle_add(&onIdle, self);
}

/// Stop writing, removing the file begun; `told` says so in a toast
pub fn stop(self: *Export, told: bool) void {
    const handle = self.handle orelse return;
    const w = self.window.?;
    self.doc.?.exportAbandon(handle);
    self.handle = null;
    if (self.file) |f| std.Io.Dir.deleteFileAbsolute(w.io, f) catch {};
    self.finish();
    if (told) w.showToast("Stopped exporting");
}

fn finish(self: *Export) void {
    const w = self.window.?;
    if (self.idle != 0) _ = c.g_source_remove(self.idle);
    self.idle = 0;
    if (self.toast) |t| c.adw_toast_dismiss(t);
    if (self.file) |f| w.allocator.free(f);
    self.file = null;
    w.allocator.free(self.pages);
    self.pages = &.{};
    self.next = 0;
}

fn onIdle(data: ?*anyopaque) callconv(.c) c.gboolean {
    const self = cast(*Export, data.?);
    const w = self.window.?;
    const doc = self.doc.?;
    const handle = self.handle orelse return c.G_SOURCE_REMOVE;

    const deadline = c.g_get_monotonic_time() + SLICE_US;
    const count = self.pages.len;
    while (self.next < count) {
        doc.exportPage(handle, self.pages[self.next]) catch return self.fail();
        self.next += 1;
        if (c.g_get_monotonic_time() >= deadline) break;
    }
    if (self.next < count) {
        var buf: [64]u8 = undefined;
        const msg = std.fmt.bufPrintSentinel(&buf, "Exporting page {d} of {d}…", .{ self.next + 1, count }, 0) catch "Exporting…";
        if (self.toast) |t| c.adw_toast_set_title(t, msg.ptr);
        return @intFromBool(true);
    }

    self.handle = null;
    self.idle = 0;
    doc.exportEnd(handle) catch {
        if (self.file) |f| std.Io.Dir.deleteFileAbsolute(w.io, f) catch {};
        self.finish();
        w.showDocError("Failed to export");
        return c.G_SOURCE_REMOVE;
    };
    self.finish();
    w.showToast(self.done[0..self.done_len]);
    return c.G_SOURCE_REMOVE;
}

fn fail(self: *Export) c.gboolean {
    const w = self.window.?;
    self.idle = 0;
    self.doc.?.exportAbandon(self.handle.?);
    self.handle = null;
    if (self.file) |f| std.Io.Dir.deleteFileAbsolute(w.io, f) catch {};
    self.finish();
    w.showDocError("Failed to export");
    return c.G_SOURCE_REMOVE;
}

fn onStopClicked(_: *c.AdwToast, data: ?*anyopaque) callconv(.c) void {
    cast(*Export, data.?).stop(true);
}

/// Closing the toast leaves the export going, without telling its progress
fn onDismissed(toast: *c.AdwToast, data: ?*anyopaque) callconv(.c) void {
    const self = cast(*Export, data.?);
    if (self.toast == toast) self.toast = null;
    c.g_object_unref(toast);
}
