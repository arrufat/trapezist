//! Crop Margins in progress: pages measured in slices between frames with a progress
//! banner and Stop button, then all cropped as one undo step
const c = @import("c");
const core = @import("core");
const Document = core.Document;
const RectPt = core.geometry.RectPt;

const i18n = @import("../i18n.zig");
const tr = i18n.tr;
const ui = @import("../ui.zig");
const cast = ui.cast;
const Window = @import("../Window.zig");

const Cropping = @This();

window: ?*Window = null,
/// Pages to crop (owned), their measured content, and how many are measured
pages: []usize = &.{},
boxes: []?RectPt = &.{},
next: usize = 0,
crop: Document.Crop = .{},
/// The document's `content_changes` when measuring began
changes: u64 = 0,
idle: c_uint = 0,

pub fn running(self: *const Cropping) bool {
    return self.pages.len > 0;
}

/// Crop `pages` (owned, taken even on failure) as `crop` says
pub fn start(self: *Cropping, w: *Window, pages: []usize, crop: Document.Crop) void {
    self.stop(false);
    const doc = w.doc orelse return w.allocator.free(pages);
    if (crop.full) {
        defer w.allocator.free(pages);
        return doc.cropPagesTo(pages, &.{}, crop) catch w.showDocError(tr("Couldn't crop the pages"));
    }
    const boxes = w.allocator.alloc(?RectPt, pages.len) catch {
        w.allocator.free(pages);
        return w.showToast(tr("Couldn't crop the pages"));
    };
    self.* = .{
        .window = w,
        .pages = pages,
        .boxes = boxes,
        .crop = crop,
        .changes = doc.content_changes,
    };
    // Small jobs finish before the next frame, with no banner
    if (!self.measure()) return;
    w.progress.show(self, tr("Cropping…"), &onStop);
    self.idle = c.g_idle_add(&onIdle, self);
}

/// Stop without cropping; `told` shows a toast
pub fn stop(self: *Cropping, told: bool) void {
    if (!self.running()) return;
    self.finish();
    if (told) self.window.?.showToast(tr("Stopped cropping"));
}

fn finish(self: *Cropping) void {
    const a = self.window.?.allocator;
    if (self.idle != 0) _ = c.g_source_remove(self.idle);
    self.idle = 0;
    self.window.?.progress.hide(self);
    a.free(self.pages);
    a.free(self.boxes);
    self.pages = &.{};
    self.boxes = &.{};
    self.next = 0;
}

/// Measure pages for one turn, cropping once all are done; returns whether any remain
fn measure(self: *Cropping) bool {
    const w = self.window.?;
    const doc = w.doc orelse {
        self.finish();
        return false;
    };
    if (doc.content_changes != self.changes) {
        self.finish();
        w.showToast(tr("Pages changed. Crop again."));
        return false;
    }
    const slice: ui.Slice = .long(w.io);
    while (self.next < self.pages.len) {
        self.boxes[self.next] = doc.contentBox(self.pages[self.next]) catch {
            self.finish();
            w.showDocError(tr("Couldn't crop the pages"));
            return false;
        };
        self.next += 1;
        if (slice.over()) break;
    }
    if (self.next < self.pages.len) {
        var buf: [128]u8 = undefined;
        const msg = i18n.print(&buf, tr("Cropping page %d of %d…"), .{ @as(c_int, @intCast(self.next + 1)), @as(c_int, @intCast(self.pages.len)) });

        w.progress.update(self, msg.ptr, .{ .done = self.next, .total = self.pages.len });
        return true;
    }

    defer self.finish();
    // The pages changed since they were measured
    if (doc.content_changes != self.changes) {
        w.showToast(tr("Pages changed. Crop again."));
    } else {
        doc.cropPagesTo(self.pages, self.boxes, self.crop) catch w.showDocError(tr("Couldn't crop the pages"));
    }
    return false;
}

fn onIdle(data: ?*anyopaque) callconv(.c) c.gboolean {
    const self = cast(*Cropping, data.?);
    // Cleared so `finish` doesn't remove it; returning does
    const idle = self.idle;
    self.idle = 0;
    if (!self.measure()) return c.G_SOURCE_REMOVE;
    self.idle = idle;
    return @intFromBool(true);
}

fn onStop(data: *anyopaque) void {
    cast(*Cropping, data).stop(true);
}
