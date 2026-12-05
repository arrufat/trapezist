//! Crop Margins under way: what is drawn on each page measured a few pages at a time
//! between frames, so the window stays responsive, with a toast telling how far it got
//! and a button to stop it; the pages cropped once all are measured, as one undo step.
const Cropping = @This();

const std = @import("std");
const c = @import("c");
const mc = @import("mupdf_c");

const Document = @import("../Document.zig");
const Window = @import("../Window.zig");
const ui = @import("../ui.zig");
const cast = ui.cast;

/// How long a turn of measuring may hold the main loop
const SLICE_US = 30_000;

window: ?*Window = null,
/// The pages to crop, owned, what is drawn on each, and how many are measured
pages: []usize = &.{},
boxes: []?mc.fz_rect = &.{},
next: usize = 0,
crop: Document.Crop = .{},
/// The document's `content_changes` when measuring began
changes: u64 = 0,
idle: c_uint = 0,
toast: ?*c.AdwToast = null,

pub fn running(self: *const Cropping) bool {
    return self.pages.len > 0;
}

/// Crop `pages` (owned, taken even on failure) of the window's document as `crop` says
pub fn start(self: *Cropping, w: *Window, pages: []usize, crop: Document.Crop) void {
    self.stop(false);
    const doc = w.doc orelse return w.allocator.free(pages);
    if (crop.full) {
        defer w.allocator.free(pages);
        return doc.cropPagesTo(pages, &.{}, crop) catch w.showDocError("Couldn't crop the pages");
    }
    const boxes = w.allocator.alloc(?mc.fz_rect, pages.len) catch {
        w.allocator.free(pages);
        return w.showToast("Out of memory");
    };
    self.* = .{
        .window = w,
        .pages = pages,
        .boxes = boxes,
        .crop = crop,
        .changes = doc.content_changes,
    };
    // A page or a few are done before the window draws again, with no toast
    if (!self.measure()) return;
    const toast = c.adw_toast_new("Cropping…");
    c.adw_toast_set_timeout(toast, 0);
    c.adw_toast_set_button_label(toast, "Stop");
    ui.connect(toast, "button-clicked", &onStopClicked, self);
    ui.connect(toast, "dismissed", &onDismissed, self);
    self.toast = cast(*c.AdwToast, c.g_object_ref(toast));
    c.adw_toast_overlay_add_toast(w.toast_overlay, toast);
    self.idle = c.g_idle_add(&onIdle, self);
}

/// Stop cropping, nothing cropped; `told` says so in a toast
pub fn stop(self: *Cropping, told: bool) void {
    if (!self.running()) return;
    self.finish();
    if (told) self.window.?.showToast("Stopped cropping");
}

fn finish(self: *Cropping) void {
    const a = self.window.?.allocator;
    if (self.idle != 0) _ = c.g_source_remove(self.idle);
    self.idle = 0;
    if (self.toast) |t| c.adw_toast_dismiss(t);
    a.free(self.pages);
    a.free(self.boxes);
    self.pages = &.{};
    self.boxes = &.{};
    self.next = 0;
}

/// Measure pages for a turn, and crop them once all are: whether some are left
fn measure(self: *Cropping) bool {
    const w = self.window.?;
    const doc = w.doc orelse {
        self.finish();
        return false;
    };
    const deadline = c.g_get_monotonic_time() + SLICE_US;
    while (self.next < self.pages.len) {
        self.boxes[self.next] = doc.contentBox(self.pages[self.next]) catch {
            self.finish();
            w.showDocError("Couldn't crop the pages");
            return false;
        };
        self.next += 1;
        if (c.g_get_monotonic_time() >= deadline) break;
    }
    if (self.next < self.pages.len) {
        var buf: [64]u8 = undefined;
        const msg = std.fmt.bufPrintSentinel(&buf, "Cropping page {d} of {d}…", .{ self.next + 1, self.pages.len }, 0) catch "Cropping…";
        if (self.toast) |t| c.adw_toast_set_title(t, msg.ptr);
        return true;
    }

    defer self.finish();
    // What was measured may no longer be what the pages show
    if (doc.content_changes != self.changes) {
        w.showToast("The pages changed while being measured: crop them again");
    } else {
        doc.cropPagesTo(self.pages, self.boxes, self.crop) catch w.showDocError("Couldn't crop the pages");
    }
    return false;
}

fn onIdle(data: ?*anyopaque) callconv(.c) c.gboolean {
    const self = cast(*Cropping, data.?);
    // Not for `finish` to remove: it goes by returning so
    const idle = self.idle;
    self.idle = 0;
    if (!self.measure()) return c.G_SOURCE_REMOVE;
    self.idle = idle;
    return @intFromBool(true);
}

fn onStopClicked(_: *c.AdwToast, data: ?*anyopaque) callconv(.c) void {
    cast(*Cropping, data.?).stop(true);
}

/// Closing the toast leaves the cropping going, without telling its progress
fn onDismissed(toast: *c.AdwToast, data: ?*anyopaque) callconv(.c) void {
    const self = cast(*Cropping, data.?);
    if (self.toast == toast) self.toast = null;
    c.g_object_unref(toast);
}
