//! Background OCR page recognition with progress reporting and single-undo text layer insertion.
const std = @import("std");
const c = @import("c");
const core = @import("core");
const Document = core.Document;
const mupdf = core.mupdf;
const ocr = core.ocr;

const i18n = @import("../i18n.zig");
const tr = i18n.tr;
const ui = @import("../ui.zig");
const async = @import("../async.zig");
const cast = ui.cast;
const Window = @import("../Window.zig");
const recognize = @import("../recognize.zig");

const Recognizing = @This();

const gpa = std.heap.c_allocator;

const OcrData = struct {
    owner: *Recognizing,
    window: *Window,
    doc: *Document,
    ctx: *mupdf.Ctx,
    pages: []usize,
    read: []?ocr.Page,
    opts: recognize.Options,
    area: ?Document.SelectionRect,
    changes: u64,
    done: std.atomic.Value(usize) = .init(0),
    last_done: usize = std.math.maxInt(usize),
    failed: bool = false,

    fn work(s: *OcrData, cancel: *const std.atomic.Value(bool)) void {
        const data_dir = recognize.dataDirFor(s.opts.language) orelse {
            s.failed = true;
            return;
        };
        s.doc.recognizePages(gpa, s.ctx, s.pages, s.read, .{
            .language = s.opts.language,
            .data_dir = data_dir,
            .cancel = cancel,
            .area = if (s.area) |a| .{ .x0 = a.x0, .y0 = a.y0, .x1 = a.x1, .y1 = a.y1 } else null,
        }, s.opts.skip_text, &s.done) catch |err| {
            if (err != error.Canceled) {
                const page = s.pages[s.done.load(.acquire)];
                std.log.warn("Couldn't recognize page {d}: {s} ({s})", .{ page + 1, @errorName(err), mupdf.caughtMessage(s.ctx) });
                s.failed = true;
            }
        };
    }

    fn deinit(_: std.mem.Allocator, s: *OcrData) void {
        for (s.read) |*p| if (p.*) |*page| page.deinit();
        s.window.allocator.free(s.read);
        s.window.allocator.free(s.pages);
        Document.freeContext(s.ctx);
    }
};

const OcrTask = async.Task(OcrData);

window: ?*Window = null,
task: ?*OcrTask = null,

pub fn running(self: *const Recognizing) bool {
    return self.task != null;
}

/// Run OCR on `pages` (takes ownership even on failure), restricted to `area` if set.
pub fn start(self: *Recognizing, w: *Window, pages: []usize, opts: recognize.Options, area: ?Document.SelectionRect) void {
    self.stop(false);
    const doc = w.doc orelse return w.allocator.free(pages);
    const ctx = doc.cloneContext() orelse return fail(w, pages);
    const read = w.allocator.alloc(?ocr.Page, pages.len) catch {
        Document.freeContext(ctx);
        return fail(w, pages);
    };
    @memset(read, null);
    var data: OcrData = .{
        .owner = self,
        .window = w,
        .doc = doc,
        .ctx = ctx,
        .pages = pages,
        .read = read,
        .opts = opts,
        .area = area,
        .changes = doc.content_changes,
    };
    self.window = w;
    self.task = OcrTask.start(gpa, w.io, data, .{
        .work = OcrData.work,
        .on_done = onDone,
        .on_progress = onProgress,
        .progress_ms = 150,
        .deinit = OcrData.deinit,
    }) catch {
        OcrData.deinit(gpa, &data);
        self.window = null;
        return w.showToast(tr("Couldn't recognize the text"));
    };
    w.progress.show(self, tr("Recognizing text…"), &onStop);
}

fn fail(w: *Window, pages: []usize) void {
    w.allocator.free(pages);
    w.showToast(tr("Couldn't recognize the text"));
}

/// Cancel OCR and wait for the worker to exit; shows a toast when `told` is true.
pub fn stop(self: *Recognizing, told: bool) void {
    const task = self.task orelse return;
    const w = self.window.?;
    self.task = null;
    self.window = null;
    task.cancelAndWait();
    w.progress.hide(self);
    if (told) w.showToast(tr("Stopped recognizing text"));
}

fn onProgress(s: *OcrData) void {
    const w = s.window;
    if (w.doc == null or w.doc.? != s.doc or w.doc.?.content_changes != s.changes) {
        s.owner.stop(false);
        w.showToast(tr("Pages changed. Recognize the text again."));
        return;
    }
    if (s.pages.len < 2) return;
    const done = s.done.load(.acquire);
    if (done == s.last_done) return;
    s.last_done = done;
    var buf: [128]u8 = undefined;
    const page = @min(done + 1, s.pages.len);
    const msg = i18n.print(&buf, tr("Recognizing page %d of %d…"), .{ @as(c_int, @intCast(page)), @as(c_int, @intCast(s.pages.len)) });
    w.progress.update(s.owner, msg.ptr, .{ .done = done, .total = s.pages.len });
}

fn onDone(s: *OcrData) void {
    const self = s.owner;
    const w = s.window;
    self.task = null;
    self.window = null;
    w.progress.hide(self);
    if (s.failed) return w.showToast(tr("Couldn't recognize the text"));
    const doc = w.doc orelse return;
    if (doc != s.doc or doc.content_changes != s.changes) return w.showToast(tr("Pages changed. Recognize the text again."));

    const layers = Document.recognizedLayers(w.allocator, s.pages, s.read, s.area) catch return w.showToast(tr("Couldn't recognize the text"));
    defer w.allocator.free(layers);
    const any_read = for (s.read) |read| {
        if (read != null) break true;
    } else false;
    if (layers.len == 0) return w.showToast(if (any_read) tr("No text found") else if (s.pages.len == 1) tr("This page has text already") else tr("These pages have text already"));
    doc.addTextLayers(layers) catch return w.showDocError(tr("Couldn't add the text"));
    if (s.area != null) return w.showToast(tr("Text recognized in the area"));
    var buf: [128]u8 = undefined;
    const n = layers.len;
    w.showToast(i18n.print(&buf, i18n.trn("Text recognized on %d page", "Text recognized on %d pages", n), .{@as(c_int, @intCast(n))}).ptr);
}

fn onStop(data: *anyopaque) void {
    cast(*Recognizing, data).stop(true);
}
