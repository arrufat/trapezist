//! The Tools menu: each tool asks how, then where, to write a rewritten copy of the PDF,
//! which then opens, as Save As's copy does. The copy is made from the file, so changes
//! not saved yet are saved first.
const Tools = @This();

const std = @import("std");
const c = @import("c");

const Document = @import("../Document.zig");
const mc = @import("mupdf_c");
const mupdf = @import("mupdf");
pub const Export = @import("Tools/Export.zig");
const Window = @import("../Window.zig");
const dialogs = @import("../dialogs.zig");
const tools = @import("../tools.zig");
const page_ranges = @import("../page_ranges.zig");
const ui = @import("../ui.zig");
const cast = ui.cast;

pub const Kind = enum {
    compress,
    flatten,
    repair,
    protect,
    unprotect,

    /// The copy's name after the file's, and the save dialog's title
    fn suffix(kind: Kind) []const u8 {
        return switch (kind) {
            .compress => "compressed",
            .flatten => "flattened",
            .repair => "repaired",
            .protect => "protected",
            .unprotect => "unlocked",
        };
    }

    /// What the toast says while the copy is written
    fn progress(kind: Kind) [*:0]const u8 {
        return switch (kind) {
            .compress => "Compressing…",
            .flatten => "Flattening…",
            .repair => "Repairing…",
            .protect => "Protecting…",
            .unprotect => "Removing the password…",
        };
    }

    fn title(kind: Kind) [*:0]const u8 {
        return switch (kind) {
            .compress => "Save Compressed PDF",
            .flatten => "Save Flattened PDF",
            .repair => "Save Repaired PDF",
            .protect => "Save Protected PDF",
            .unprotect => "Save PDF Without Password",
        };
    }
};

/// The tool chosen, and how it rewrites, while the file to write is chosen
kind: Kind = .compress,
opts: Document.RewriteOptions = .{},
/// The new passwords, which `opts` points to, while protecting
secrets: tools.password.Options = .{},
/// The export under way, and how it was asked for while its destination is chosen
exporting: Export = .{},
convert: tools.convert.Options = .{},
/// The page shown when Export was asked for
export_page: usize = 0,
/// The owner password, asked for to change the password of a PDF that restricts
/// its readers; empty when the file's own password is enough
owner: tools.password.Secret = .{},
/// The copy being written, if any
job: ?*Job = null,

fn window(self: *Tools) *Window {
    return @alignCast(@fieldParentPtr("tools", self));
}

/// Whether a tool can run: a PDF read from a file is open
fn ready(self: *Tools) bool {
    const w = self.window();
    if (self.job != null) {
        w.showToast("Wait for the copy being written");
        return false;
    }
    _ = w.session.prepareSave() orelse return false;
    return w.session.path != null;
}

fn parent(self: *Tools) *c.GtkWidget {
    return cast(*c.GtkWidget, self.window().window);
}

pub fn compress(self: *Tools) void {
    if (!self.ready()) return;
    const w = self.window();
    tools.compress.show(w.allocator, self.parent(), w.session.dirty, Tools, self, onCompressChosen);
}

fn onCompressChosen(self: *Tools, opts: tools.compress.Options) void {
    self.chooseDest(.compress, .{ .compress = opts });
}

pub fn flatten(self: *Tools) void {
    if (!self.ready()) return;
    const w = self.window();
    tools.flatten.show(w.allocator, self.parent(), w.session.dirty, Tools, self, onFlattenChosen);
}

fn onFlattenChosen(self: *Tools, opts: tools.flatten.Options) void {
    self.chooseDest(.flatten, .{ .bake_annots = opts.annotations, .bake_widgets = opts.form_fields });
}

/// A broken file is read by repairing it, so any rewrite writes it whole
pub fn repair(self: *Tools) void {
    if (!self.ready()) return;
    const w = self.window();
    const doc = w.doc orelse return;
    const path = w.session.path orelse return;
    const broken = doc.needsRepair(path, w.session.password) catch return w.showDocError("Failed to read the PDF");
    tools.repair.show(w.allocator, self.parent(), w.session.dirty, broken, Tools, self, onRepairChosen);
}

fn onRepairChosen(self: *Tools, opts: tools.repair.Options) void {
    self.chooseDest(.repair, .{ .redraw_fields = opts.redraw_fields });
}

pub fn protect(self: *Tools) void {
    if (!self.ready()) return;
    self.unlock(.protect);
}

pub fn removePassword(self: *Tools) void {
    if (!self.ready()) return;
    const doc = self.window().doc orelse return;
    if (!doc.isEncrypted()) return;
    self.unlock(.unprotect);
}

/// Changing how a PDF is protected takes its owner password, when it restricts its
/// readers; then go on to `kind`
fn unlock(self: *Tools, kind: Kind) void {
    const w = self.window();
    self.forget();
    self.kind = kind;
    const doc = w.doc orelse return;
    const path = w.session.path orelse return;
    if (doc.isUnrestricted(path, w.session.password) catch false) return self.unlocked();
    dialogs.promptPassword(self.parent(), "This PDF restricts what readers can do. Enter its owner password to change how it is protected.", Tools, self, onOwnerPassword);
}

fn onOwnerPassword(self: *Tools, pw: [:0]const u8) void {
    const w = self.window();
    const doc = w.doc orelse return;
    const path = w.session.path orelse return;
    if (!(doc.isUnrestricted(path, pw) catch false)) return w.showToast("Incorrect owner password");
    self.owner.set(pw);
    self.unlocked();
}

fn unlocked(self: *Tools) void {
    const w = self.window();
    switch (self.kind) {
        .protect => tools.password.show(w.allocator, self.parent(), w.session.dirty, Tools, self, onProtectChosen),
        .unprotect => self.chooseDest(.unprotect, .{ .encryption = .remove }),
        else => {},
    }
}

fn onProtectChosen(self: *Tools, opts: tools.password.Options) void {
    self.secrets = opts;
    self.chooseDest(.protect, .{ .encryption = .{ .protect = .{
        .user_password = self.secrets.user.slice(),
        .owner_password = self.secrets.owner.slice(),
        .allow = self.secrets.allow,
    } } });
}

/// Write the pages in another format, the open document's pages as they are shown,
/// changes not saved included
pub fn exportDocument(self: *Tools) void {
    self.showExport(null);
}

/// Export `pages`, from 0 in order, as a PDF of them to start with: Extract Pages
pub fn extractPages(self: *Tools, pages: []const usize) void {
    if (pages.len == 0) return;
    self.showExport(.{ .format = .pdf, .pages = pages });
}

fn showExport(self: *Tools, preset: ?tools.convert.Preset) void {
    const w = self.window();
    w.annotator.finishPending();
    const doc = w.doc orelse return;
    self.export_page = w.currentPage();
    const own: ?tools.convert.Format = if (doc.isPdf()) .pdf else null;
    tools.convert.show(w.allocator, self.parent(), own, doc.pageCount(), preset, Tools, self, onConvertChosen);
}

fn onConvertChosen(self: *Tools, opts: tools.convert.Options) void {
    const w = self.window();
    self.convert = opts;
    const gw = cast(*c.GtkWindow, w.window);
    if (opts.format == .png)
        return dialogs.showFolderDialog(gw, c.gtk_file_dialog_new().?, Tools, self, onExportFolder);
    var name_buf: [256]u8 = undefined;
    const doc = w.doc orelse return;
    // A PDF's own pages, copied, are named for them, as the file can't be written over
    if (opts.format == .pdf and doc.isPdf()) {
        const pages = self.exportPages(doc) orelse return;
        defer w.allocator.free(pages);
        const name = if (pages.len == 1)
            std.fmt.bufPrintSentinel(&name_buf, "{s} (page {d}).pdf", .{ self.stem(), pages[0] + 1 }, 0) catch "page.pdf"
        else
            std.fmt.bufPrintSentinel(&name_buf, "{s} (pages).pdf", .{self.stem()}, 0) catch "pages.pdf";
        return dialogs.showSaveDialog(gw, dialogs.fileDialog("Export", .pdf), name.ptr, Tools, self, onExtractFile);
    }
    const name = std.fmt.bufPrintSentinel(&name_buf, "{s}.{s}", .{ self.stem(), opts.format.extension() }, 0) catch "document";
    dialogs.showSaveDialog(gw, dialogs.fileDialog("Export", opts.format.files()), name.ptr, Tools, self, onExportFile);
}

/// A PDF's pages copied whole into a new one, so links, forms and annotations stay
fn onExtractFile(self: *Tools, dest: [:0]const u8) void {
    const w = self.window();
    const doc = w.doc orelse return;
    const pages = self.exportPages(doc) orelse return;
    defer w.allocator.free(pages);
    if (self.isOpenFile(dest)) return w.showToast("Choose another file than the one open");
    doc.extractPages(pages, dest) catch return w.showDocError("Couldn't export the pages");
    var buf: [300]u8 = undefined;
    w.showToast(std.fmt.bufPrint(&buf, "Exported {s}", .{std.Io.Dir.path.basename(dest)}) catch "Exported");
}

fn isOpenFile(self: *Tools, dest: []const u8) bool {
    const path = self.window().session.path orelse return false;
    return std.mem.eql(u8, path, dest);
}

/// The file's name without its extension
fn stem(self: *Tools) []const u8 {
    return std.Io.Dir.path.stem(self.window().session.path orelse return "document");
}

/// The pages chosen to export, owned; null if there are none now, as the document changed
fn exportPages(self: *Tools, doc: *Document) ?[]usize {
    const w = self.window();
    const count = doc.pageCount();
    const pages = switch (self.convert.which) {
        .all, .current => blk: {
            const one = self.convert.which == .current;
            if (one and self.export_page >= count) break :blk null;
            const pages = w.allocator.alloc(usize, if (one) 1 else count) catch return null;
            if (one) pages[0] = self.export_page else for (pages, 0..) |*p, i| {
                p.* = i;
            }
            break :blk pages;
        },
        .range => page_ranges.parse(w.allocator, self.convert.rangeText(), count) catch null,
    };
    if (pages == null) w.showToast("Those pages are no longer there");
    return pages;
}

/// The writer's options: the resolution of images, or compressed PDF
fn writerOptions(self: *Tools, buf: []u8) [:0]const u8 {
    const f = self.convert.format;
    if (f.drawn()) return std.fmt.bufPrintSentinel(buf, "resolution={d}", .{self.convert.dpi}, 0) catch "";
    return if (f == .pdf) "compress" else "";
}

fn onExportFile(self: *Tools, dest: [:0]const u8) void {
    const w = self.window();
    const doc = w.doc orelse return;
    const pages = self.exportPages(doc) orelse return;
    var opt_buf: [32]u8 = undefined;
    var done_buf: [300]u8 = undefined;
    const done = std.fmt.bufPrint(&done_buf, "Exported {s}", .{std.Io.Dir.path.basename(dest)}) catch "Exported";
    self.exporting.start(w, doc, pages, dest, self.convert.format.writer(), self.writerOptions(&opt_buf), true, done);
}

/// Images are named after the file and numbered by page, zero-padded to sort in order
fn onExportFolder(self: *Tools, folder: [:0]const u8) void {
    const w = self.window();
    const doc = w.doc orelse return;
    const digits = std.math.log10_int(@max(doc.pageCount(), 1)) + 1;
    var path_buf: [4096]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&path_buf, "{s}/{s}-%0{d}d.png", .{ folder, self.stem(), digits }, 0) catch {
        w.showToast("Path too long to export");
        return;
    };
    const pages = self.exportPages(doc) orelse return;
    var opt_buf: [32]u8 = undefined;
    var done_buf: [300]u8 = undefined;
    const n = pages.len;
    const done = std.fmt.bufPrint(&done_buf, "Exported {d} {s} to {s}", .{ n, if (n == 1) "image" else "images", std.Io.Dir.path.basename(folder) }) catch "Exported";
    self.exporting.start(w, doc, pages, path, "png", self.writerOptions(&opt_buf), false, done);
}

/// Wipe the passwords held for a tool
fn forget(self: *Tools) void {
    self.secrets.clear();
    self.owner.clear();
    self.opts.encryption = .keep;
}

/// Ask where to write the copy, named after the file
fn chooseDest(self: *Tools, kind: Kind, opts: Document.RewriteOptions) void {
    const w = self.window();
    self.kind = kind;
    self.opts = opts;
    var name_buf: [256]u8 = undefined;
    const name_z = std.mem.printSentinel(&name_buf, "{s}-{s}.pdf", .{ self.stem(), kind.suffix() }, 0) catch "document.pdf";
    dialogs.showSaveDialog(cast(*c.GtkWindow, w.window), dialogs.fileDialog(kind.title(), .pdf), name_z.ptr, Tools, self, onDestChosen);
}

fn onDestChosen(self: *Tools, dest: [:0]const u8) void {
    const w = self.window();
    const session = &w.session;
    if (dest.len == 0 or self.job != null) return self.forget();
    if (session.dirty) {
        session.save();
        if (session.dirty) return self.forget();
    }
    const src = session.path orelse return self.forget();
    self.startJob(src, dest) catch {
        self.forget();
        w.showToast("Failed to write the PDF");
    };
}

/// A copy being written on a thread of its own, from the file, so the window goes on
const Job = struct {
    tools: *Tools,
    thread: std.Thread = undefined,
    /// A MuPDF context of its own: the document may close meanwhile
    ctx: *mc.TpzContext,
    src: [:0]u8,
    dest: [:0]u8,
    /// Written here, beside `dest`, and then moved over it, as it may be the open file
    tmp: [:0]u8,
    password: tools.password.Secret = .{},
    before: ?u64,
    toast: *c.AdwToast,
    /// Set on the thread
    failed: bool = false,
    message: [256]u8 = @splat(0),
    /// The idle that finishes it, once the thread queued it
    idle: std.atomic.Value(c_uint) = .init(0),

    fn run(job: *Job) void {
        const t = job.tools;
        const password: ?[:0]const u8 = if (job.password.len > 0) job.password.slice() else null;
        Document.rewriteFile(job.ctx, job.src, job.tmp, password, t.opts) catch {
            job.failed = true;
            const msg = mupdf.caughtMessage(job.ctx);
            const n = @min(msg.len, job.message.len - 1);
            @memcpy(job.message[0..n], msg[0..n]);
        };
        job.idle.store(c.g_idle_add_once(&onJobDone, job), .release);
    }
};

fn startJob(self: *Tools, src: [:0]const u8, dest: [:0]const u8) !void {
    const w = self.window();
    const a = w.allocator;
    const ctx = Document.newContext() orelse return error.OutOfMemory;
    errdefer Document.freeContext(ctx);
    const job = try a.create(Job);
    errdefer a.destroy(job);
    const src_copy = try a.dupeSentinel(u8, src, 0);
    errdefer a.free(src_copy);
    const dest_copy = try a.dupeSentinel(u8, dest, 0);
    errdefer a.free(dest_copy);
    const tmp = try std.mem.concatWithSentinel(a, u8, &.{ dest, ".tpz.tmp" }, 0);
    errdefer a.free(tmp);
    job.* = .{
        .tools = self,
        .ctx = ctx,
        .src = src_copy,
        .dest = dest_copy,
        .tmp = tmp,
        .before = ui.fileSize(src),
        .toast = undefined,
    };
    if (if (self.owner.len > 0) self.owner.slice() else w.session.password) |p| job.password.set(p);
    errdefer job.password.clear();
    job.thread = try std.Thread.spawn(.{}, Job.run, .{job});
    self.job = job;
    job.toast = c.adw_toast_new(self.kind.progress()).?;
    c.adw_toast_set_timeout(job.toast, 0);
    _ = c.g_object_ref(job.toast);
    c.adw_toast_overlay_add_toast(w.toast_overlay, job.toast);
    w.session.watch(null);
}

/// Wait for the copy being written, if any, without opening it: the window is going
pub fn deinit(self: *Tools) void {
    const job = self.job orelse return;
    job.thread.join();
    const idle = job.idle.load(.acquire);
    if (idle != 0) _ = c.g_source_remove(idle);
    std.Io.Dir.deleteFileAbsolute(self.window().io, job.tmp) catch {};
    self.endJob(job);
}

fn endJob(self: *Tools, job: *Job) void {
    const a = self.window().allocator;
    self.job = null;
    self.forget();
    c.adw_toast_dismiss(job.toast);
    c.g_object_unref(job.toast);
    Document.freeContext(job.ctx);
    job.password.clear();
    a.free(job.src);
    a.free(job.dest);
    a.free(job.tmp);
    a.destroy(job);
}

fn onJobDone(data: ?*anyopaque) callconv(.c) void {
    const job = cast(*Job, data.?);
    const self = job.tools;
    job.thread.join();
    defer self.endJob(job);
    const w = self.window();
    const session = &w.session;
    // It was written from this file: still open, it opens the copy in its place
    const same = if (session.path) |p| std.mem.eql(u8, p, job.src) else false;
    if (same) session.watch(session.path);
    if (job.failed) {
        std.Io.Dir.deleteFileAbsolute(w.io, job.tmp) catch {};
        const msg = std.mem.sliceTo(&job.message, 0);
        return w.showToast(if (msg.len > 0) msg else "Failed to write the PDF");
    }
    std.Io.Dir.renameAbsolute(job.tmp, job.dest, w.io) catch {
        std.Io.Dir.deleteFileAbsolute(w.io, job.tmp) catch {};
        return w.showToast("Failed to write the PDF");
    };
    if (same) {
        // It opens with the password just given, or the file's, which a rewrite keeps;
        // copied, as opening forgets the file's
        var reopen: tools.password.Secret = .{};
        defer reopen.clear();
        switch (self.kind) {
            .protect => reopen = self.secrets.user,
            .unprotect => {},
            else => reopen = job.password,
        }
        session.openUnlocked(job.dest, if (reopen.len > 0) reopen.slice() else null);
    }
    switch (self.kind) {
        .compress => showSizes(w, job.before, ui.fileSize(job.dest)),
        .flatten => w.showToast("Flattened PDF"),
        .repair => w.showToast("Repaired PDF"),
        .protect => w.showToast("Protected PDF"),
        .unprotect => w.showToast("Removed the password"),
    }
}

/// How much smaller compressing made the file
fn showSizes(w: *Window, before: ?u64, after_size: ?u64) void {
    const after = after_size orelse return w.showToast("Compressed PDF");
    const after_text = c.g_format_size(after);
    defer c.g_free(after_text);
    const new_size = std.mem.span(after_text);
    var msg_buf: [128]u8 = undefined;
    const b = before orelse 0;
    const msg = if (after < b) blk: {
        const before_text = c.g_format_size(b);
        defer c.g_free(before_text);
        break :blk std.fmt.bufPrint(&msg_buf, "Compressed from {s} to {s}, {d}% smaller", .{ std.mem.span(before_text), new_size, 100 - after * 100 / b });
    } else if (b > 0)
        std.fmt.bufPrint(&msg_buf, "Compressed PDF is {s}, no smaller", .{new_size})
    else
        std.fmt.bufPrint(&msg_buf, "Compressed to {s}", .{new_size});
    w.showToast(msg catch "Compressed PDF");
}
