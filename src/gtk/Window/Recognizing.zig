//! Recognize Text in progress: Tesseract reads the pages on a thread of its own, with a
//! progress banner and Stop button; their text is then laid over them as one undo step
const std = @import("std");
const c = @import("c");
const core = @import("core");
const Document = core.Document;
const mupdf = core.mupdf;
const ocr = core.ocr;

const i18n = @import("../i18n.zig");
const tr = i18n.tr;
const ui = @import("../ui.zig");
const cast = ui.cast;
const Window = @import("../Window.zig");
const recognize = @import("../recognize.zig");

const Recognizing = @This();

/// The thread's: pages read are freed on the main thread once it is done
const gpa = std.heap.c_allocator;

window: ?*Window = null,
doc: ?*Document = null,
future: ?std.Io.Future(void) = null,
/// The thread's MuPDF context
ctx: ?*mupdf.Ctx = null,
/// Owned
pages: []usize = &.{},
/// Each page's text, null if not read; written by the thread, read once it is done
read: []?ocr.Page = &.{},
opts: recognize.Options = .{},
/// Only inside this, on the one page, keeping the page's text read before outside it
area: ?Document.SelectionRect = null,
/// The document's `content_changes` when reading began
changes: u64 = 0,
/// Pages done, from the thread
done: std.atomic.Value(usize) = .init(0),
last_done: usize = std.math.maxInt(usize),
finished: std.atomic.Value(bool) = .init(false),
cancel: std.atomic.Value(bool) = .init(false),
/// Set by the thread when a page couldn't be read
failed: bool = false,
timer: c_uint = 0,

pub fn running(self: *const Recognizing) bool {
    return self.future != null;
}

/// Read `pages` (owned, taken even on failure) as `opts` says, only inside `area` if set
pub fn start(self: *Recognizing, w: *Window, pages: []usize, opts: recognize.Options, area: ?Document.SelectionRect) void {
    self.stop(false);
    const doc = w.doc orelse return w.allocator.free(pages);
    const ctx = doc.cloneContext() orelse return self.fail(w, pages);
    const read = w.allocator.alloc(?ocr.Page, pages.len) catch {
        Document.freeContext(ctx);
        return self.fail(w, pages);
    };
    @memset(read, null);
    self.* = .{
        .window = w,
        .doc = doc,
        .ctx = ctx,
        .pages = pages,
        .read = read,
        .opts = opts,
        .area = area,
        .changes = doc.content_changes,
    };
    self.future = w.io.concurrent(run, .{self}) catch {
        self.finish();
        return w.showToast(tr("Couldn't recognize the text"));
    };
    w.progress.show(self, tr("Recognizing text…"), &onStop);
    self.timer = c.g_timeout_add(150, &onTick, self);
}

fn fail(_: *Recognizing, w: *Window, pages: []usize) void {
    w.allocator.free(pages);
    w.showToast(tr("Couldn't recognize the text"));
}

/// Stop, waiting for the page being read, and add nothing; `told` shows a toast
pub fn stop(self: *Recognizing, told: bool) void {
    if (!self.running()) return;
    const w = self.window.?;
    self.cancel.store(true, .monotonic);
    self.finish();
    if (told) w.showToast(tr("Stopped recognizing text"));
}

/// Wait for the task and free everything
fn finish(self: *Recognizing) void {
    const w = self.window.?;
    if (self.future) |*f| f.cancel(w.io);
    self.future = null;
    if (self.timer != 0) _ = c.g_source_remove(self.timer);
    self.timer = 0;
    w.progress.hide(self);
    for (self.read) |*p| if (p.*) |*page| page.deinit();
    w.allocator.free(self.read);
    w.allocator.free(self.pages);
    if (self.ctx) |ctx| Document.freeContext(ctx);
    self.* = .{};
}

/// On the thread
fn run(self: *Recognizing) void {
    defer self.finished.store(true, .release);
    const doc = self.doc.?;
    const ctx = self.ctx.?;
    for (self.pages, self.read, 0..) |page, *read, i| {
        if (self.cancel.load(.monotonic)) return;
        if (!(self.opts.skip_text and doc.pageHasText(ctx, page))) {
            read.* = doc.recognizePage(gpa, ctx, page, .{
                .language = self.opts.language,
                .data_dir = recognize.dataDirFor(self.opts.language) orelse {
                    self.failed = true;
                    return;
                },
                .cancel = &self.cancel,
                .area = if (self.area) |a| .{ .x0 = a.x0, .y0 = a.y0, .x1 = a.x1, .y1 = a.y1 } else null,
            }) catch |err| {
                if (err != error.Canceled) {
                    std.log.warn("Couldn't recognize page {d}: {s} ({s})", .{ page + 1, @errorName(err), mupdf.caughtMessage(ctx) });
                    self.failed = true;
                }
                return;
            };
        }
        self.done.store(i + 1, .release);
    }
}

fn onTick(data: ?*anyopaque) callconv(.c) c.gboolean {
    const self = cast(*Recognizing, data.?);
    if (!self.finished.load(.acquire)) {
        const w = self.window.?;
        if (w.doc == null or w.doc.? != self.doc or w.doc.?.content_changes != self.changes) {
            self.timer = 0;
            self.cancel.store(true, .monotonic);
            self.finish();
            w.showToast(tr("Pages changed. Recognize the text again."));
            return c.G_SOURCE_REMOVE;
        }
        self.showProgress();
        return @intFromBool(true);
    }
    // Returning removes it
    self.timer = 0;
    self.complete();
    return c.G_SOURCE_REMOVE;
}

fn showProgress(self: *Recognizing) void {
    if (self.pages.len < 2) return;
    const done = self.done.load(.acquire);
    if (done == self.last_done) return;
    self.last_done = done;
    var buf: [128]u8 = undefined;
    const page = @min(done + 1, self.pages.len);
    const msg = i18n.print(&buf, tr("Recognizing page %d of %d…"), .{ @as(c_int, @intCast(page)), @as(c_int, @intCast(self.pages.len)) });
    self.window.?.progress.update(self, msg.ptr, .{ .done = done, .total = self.pages.len });
}

/// The thread is done: lay the text read over the pages, unless they changed meanwhile
fn complete(self: *Recognizing) void {
    const w = self.window.?;
    defer self.finish();
    if (self.failed) return w.showToast(tr("Couldn't recognize the text"));
    const doc = w.doc orelse return;
    if (doc != self.doc or doc.content_changes != self.changes) return w.showToast(tr("Pages changed. Recognize the text again."));

    var layers: std.ArrayList(Document.TextLayer) = .empty;
    defer layers.deinit(w.allocator);
    var any_read = false;
    for (self.pages, self.read) |page, read| {
        const p = read orelse continue;
        any_read = true;
        if (p.lines.len == 0) continue;
        layers.append(w.allocator, .{ .page_index = page, .lines = p.lines, .area = self.area }) catch return w.showToast(tr("Couldn't recognize the text"));
    }
    if (layers.items.len == 0) return w.showToast(if (any_read) tr("No text found") else if (self.pages.len == 1) tr("This page has text already") else tr("These pages have text already"));
    doc.addTextLayers(layers.items) catch return w.showDocError(tr("Couldn't add the text"));
    if (self.area != null) return w.showToast(tr("Text recognized in the area"));
    var buf: [128]u8 = undefined;
    const n = layers.items.len;
    w.showToast(i18n.print(&buf, i18n.trn("Text recognized on %d page", "Text recognized on %d pages", n), .{@as(c_int, @intCast(n))}).ptr);
}

fn onStop(data: *anyopaque) void {
    cast(*Recognizing, data).stop(true);
}
