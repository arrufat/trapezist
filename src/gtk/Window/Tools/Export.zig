//! Export in progress: pages written in slices between frames, with a progress banner and
//! Stop button
const Export = @This();

const std = @import("std");
const c = @import("c");

const Document = @import("core").Document;
const Tools = @import("../Tools.zig");
const Window = @import("../../Window.zig");
const ui = @import("../../ui.zig");
const i18n = @import("../../i18n.zig");
const tr = i18n.tr;
const cast = ui.cast;

doc: ?*Document = null,
handle: ?Document.Export = null,
/// Pages to write (owned) and how many are written
pages: []usize = &.{},
next: usize = 0,
idle: c_uint = 0,
/// File written, removed if stopped; null for images written to a folder
file: ?[:0]u8 = null,
/// Toast text once done, null-terminated
done: [256]u8 = undefined,
done_len: usize = 0,

fn window(self: *Export) *Window {
    const tools: *Tools = @alignCast(@fieldParentPtr("exporting", self));
    return tools.window();
}

/// Write `pages` (owned, taken even on failure) of `doc` to `path`; `file` is false
/// for images
pub fn start(
    self: *Export,
    doc: *Document,
    pages: []usize,
    path: [:0]const u8,
    to: Document.Files.Conversion,
    file: bool,
    done: []const u8,
) void {
    const w = self.window();
    self.stop(false);
    const handle = doc.exportBegin(path, to) catch {
        w.allocator.free(pages);
        return w.showDocError(tr("Couldn't export"));
    };
    self.* = .{
        .doc = doc,
        .handle = handle,
        .pages = pages,
        .file = if (file) w.allocator.dupeSentinel(u8, path, 0) catch null else null,
    };
    const n = @min(done.len, self.done.len - 1);
    @memcpy(self.done[0..n], done[0..n]);
    self.done[n] = 0;
    self.done_len = n;

    w.progress.show(self, tr("Exporting…"), &onStop);
    self.idle = c.g_idle_add(&onIdle, self);
}

/// Stop and remove the partial file; `told` shows a toast
pub fn stop(self: *Export, told: bool) void {
    const handle = self.handle orelse return;
    self.doc.?.exportAbandon(handle);
    self.discard();
    if (told) self.window().showToast(tr("Stopped exporting"));
}

/// Remove the partial file; its writer is already gone
fn discard(self: *Export) void {
    self.handle = null;
    if (self.file) |f| std.Io.Dir.deleteFileAbsolute(self.window().io, f) catch {};
    self.finish();
}

fn finish(self: *Export) void {
    const w = self.window();
    if (self.idle != 0) _ = c.g_source_remove(self.idle);
    self.idle = 0;
    w.progress.hide(self);
    if (self.file) |f| w.allocator.free(f);
    self.file = null;
    w.allocator.free(self.pages);
    self.pages = &.{};
    self.next = 0;
}

fn onIdle(data: ?*anyopaque) callconv(.c) c.gboolean {
    const self = cast(*Export, data.?);
    const w = self.window();
    const doc = self.doc.?;
    const handle = self.handle orelse return c.G_SOURCE_REMOVE;

    const slice: ui.Slice = .long(w.io);
    const count = self.pages.len;
    while (self.next < count) {
        doc.exportPage(handle, self.pages[self.next]) catch return self.fail();
        self.next += 1;
        if (slice.over()) break;
    }
    if (self.next < count) {
        var buf: [128]u8 = undefined;
        const msg = i18n.print(&buf, tr("Exporting page %d of %d…"), .{ @as(c_int, @intCast(self.next + 1)), @as(c_int, @intCast(count)) });
        w.progress.update(self, msg.ptr, .{ .done = self.next, .total = count });
        return @intFromBool(true);
    }

    self.handle = null;
    self.idle = 0;
    doc.exportEnd(handle) catch return self.fail();
    self.finish();
    w.showToast(self.done[0..self.done_len :0]);

    return c.G_SOURCE_REMOVE;
}

/// Called from the idle, which this removes
fn fail(self: *Export) c.gboolean {
    self.idle = 0;
    if (self.handle) |h| self.doc.?.exportAbandon(h);
    self.discard();
    self.window().showDocError(tr("Couldn't export"));
    return c.G_SOURCE_REMOVE;
}

fn onStop(data: *anyopaque) void {
    cast(*Export, data).stop(true);
}
