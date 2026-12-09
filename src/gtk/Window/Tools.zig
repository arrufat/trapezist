//! The Tools menu: each tool asks how, then where, to write new files from PDFs on disk,
//! on its own thread. On the open document it writes from its file, saving unsaved changes
//! first, then opens the copy; from the start page, on the files chosen there or asked for
const Tools = @This();

const std = @import("std");
const c = @import("c");

const Document = @import("core").Document;
pub const Export = @import("Tools/Export.zig");
const Job = @import("Tools/Job.zig");
const Window = @import("../Window.zig");
const dialogs = @import("../dialogs.zig");
const tools = @import("../tools.zig");
const watermarks = @import("../watermarks.zig");
const ui = @import("../ui.zig");
const i18n = @import("../i18n.zig");
const tr = i18n.tr;
const cast = ui.cast;

/// The tools writing a copy of each PDF
pub const Kind = enum {
    compress,
    flatten,
    repair,
    protect,
    unprotect,
    watermark,
    bates,
    n_up,

    /// Suffix for the copy's name
    pub fn suffix(kind: Kind) []const u8 {
        return switch (kind) {
            .compress => "compressed",
            .flatten => "flattened",
            .repair => "repaired",
            .protect => "protected",
            .unprotect => "unlocked",
            .watermark => "watermarked",
            .bates => "numbered",
            .n_up => "n-up",
        };
    }

    /// Toast text while one copy is written
    fn progress(kind: Kind) [*:0]const u8 {
        return switch (kind) {
            .compress => tr("Compressing…"),
            .flatten => tr("Flattening…"),
            .repair => tr("Repairing…"),
            .protect => tr("Protecting…"),
            .unprotect => tr("Removing the password…"),
            .watermark => tr("Adding the watermark…"),
            .bates => tr("Adding Bates numbers…"),
            .n_up => tr("Arranging the pages…"),
        };
    }

    /// Toast text once one copy is written, but for Compress, which tells the sizes
    fn done(kind: Kind) [*:0]const u8 {
        return switch (kind) {
            .compress => tr("Compressed PDF"),
            .flatten => tr("Flattened PDF"),
            .repair => tr("Repaired PDF"),
            .protect => tr("Protected PDF"),
            .unprotect => tr("Removed the password"),
            .watermark => tr("Added the watermark"),
            .bates => tr("Added Bates numbers"),
            .n_up => tr("Arranged the pages"),
        };
    }

    /// Writing `n` copies: a printf format taking `n`
    fn progressMany(kind: Kind, n: usize) [*:0]const u8 {
        return switch (kind) {
            .compress => i18n.trn("Compressing %d PDF…", "Compressing %d PDFs…", n),
            .flatten => i18n.trn("Flattening %d PDF…", "Flattening %d PDFs…", n),
            .repair => i18n.trn("Repairing %d PDF…", "Repairing %d PDFs…", n),
            .protect => i18n.trn("Protecting %d PDF…", "Protecting %d PDFs…", n),
            .unprotect => i18n.trn("Removing the password from %d PDF…", "Removing the password from %d PDFs…", n),
            .watermark => i18n.trn("Adding the watermark to %d PDF…", "Adding the watermark to %d PDFs…", n),
            .bates => i18n.trn("Numbering %d PDF…", "Numbering %d PDFs…", n),
            .n_up => i18n.trn("Arranging %d PDF…", "Arranging %d PDFs…", n),
        };
    }

    /// Some of `n` copies written: a printf format taking how many, then `n`
    fn doneSome(kind: Kind, n: usize) [*:0]const u8 {
        return switch (kind) {
            .compress => i18n.trn("Compressed %d of %d PDF", "Compressed %d of %d PDFs", n),
            .flatten => i18n.trn("Flattened %d of %d PDF", "Flattened %d of %d PDFs", n),
            .repair => i18n.trn("Repaired %d of %d PDF", "Repaired %d of %d PDFs", n),
            .protect => i18n.trn("Protected %d of %d PDF", "Protected %d of %d PDFs", n),
            .unprotect => i18n.trn("Unlocked %d of %d PDF", "Unlocked %d of %d PDFs", n),
            .watermark => i18n.trn("Watermarked %d of %d PDF", "Watermarked %d of %d PDFs", n),
            .bates => i18n.trn("Numbered %d of %d PDF", "Numbered %d of %d PDFs", n),
            .n_up => i18n.trn("Arranged %d of %d PDF", "Arranged %d of %d PDFs", n),
        };
    }

    /// All `n` copies written: a printf format taking `n`, then the folder's name
    fn doneAll(kind: Kind, n: usize) [*:0]const u8 {
        return switch (kind) {
            .compress => i18n.trn("Compressed %d PDF in %s", "Compressed %d PDFs in %s", n),
            .flatten => i18n.trn("Flattened %d PDF in %s", "Flattened %d PDFs in %s", n),
            .repair => i18n.trn("Repaired %d PDF in %s", "Repaired %d PDFs in %s", n),
            .protect => i18n.trn("Protected %d PDF in %s", "Protected %d PDFs in %s", n),
            .unprotect => i18n.trn("Unlocked %d PDF in %s", "Unlocked %d PDFs in %s", n),
            .watermark => i18n.trn("Watermarked %d PDF in %s", "Watermarked %d PDFs in %s", n),
            .bates => i18n.trn("Numbered %d PDF in %s", "Numbered %d PDFs in %s", n),
            .n_up => i18n.trn("Arranged %d PDF in %s", "Arranged %d PDFs in %s", n),
        };
    }

    pub fn title(kind: Kind) [*:0]const u8 {
        return switch (kind) {
            .compress => tr("Save Compressed PDF"),
            .flatten => tr("Save Flattened PDF"),
            .repair => tr("Save Repaired PDF"),
            .protect => tr("Save Protected PDF"),
            .unprotect => tr("Save PDF Without Password"),
            .watermark => tr("Save Watermarked PDF"),
            .bates => tr("Save Numbered PDF"),
            .n_up => tr("Save Arranged PDF"),
        };
    }
};

/// The chosen tool, kept while the destination is chosen
kind: Kind = .compress,
opts: Document.RewriteOptions = .{},
/// New passwords while protecting; `opts` points into them
secrets: tools.password.Options = .{},
/// Files the chosen tool runs on, owned: the open document's for its own tools
sources: std.ArrayList([:0]u8) = .empty,
/// `sources` is the open document's file
from_doc: bool = false,
/// Opens a file chosen on the start page, as entered to unlock it, or the open document,
/// as it was opened
password: tools.password.Secret = .{},
/// Owner password, needed to change protection on a PDF with restrictions; empty when
/// the file's own password suffices
owner: tools.password.Secret = .{},
split_opts: tools.split.Options = .{},
/// Of the one file split or exported
page_count: usize = 0,
convert: tools.convert.Options = .{},
/// Export of the open document in progress, or its request while the destination is chosen
exporting: Export = .{},
/// Page shown when Export was requested
export_page: usize = 0,
job: ?*Job = null,

fn window(self: *Tools) *Window {
    return @alignCast(@fieldParentPtr("tools", self));
}

fn parent(self: *Tools) *c.GtkWidget {
    return cast(*c.GtkWidget, self.window().window);
}

fn parentWindow(self: *Tools) *c.GtkWindow {
    return cast(*c.GtkWindow, self.window().window);
}

/// No copy being written; forgets the last tool's choices
fn ready(self: *Tools) bool {
    // Its actions are off meanwhile, but keys still come
    if (self.job != null) return false;
    self.forget();
    return true;
}

/// Wipe held passwords and files
fn forget(self: *Tools) void {
    const a = self.window().allocator;
    for (self.sources.items) |p| a.free(p);
    self.sources.clearRetainingCapacity();
    self.from_doc = false;
    self.secrets.clear();
    self.owner.clear();
    self.password.clear();
    self.opts = .{};
}

/// Run on `paths`, copied, instead
fn setSources(self: *Tools, paths: []const [:0]const u8) bool {
    const a = self.window().allocator;
    for (self.sources.items) |p| a.free(p);
    self.sources.clearRetainingCapacity();
    for (paths) |p| {
        const dup = a.dupeSentinel(u8, p, 0) catch return false;
        self.sources.append(a, dup) catch {
            a.free(dup);
            return false;
        };
    }
    return self.sources.items.len > 0;
}

/// Run on the open document's file: a PDF read from one
fn useDocument(self: *Tools) bool {
    const w = self.window();
    if (!self.ready()) return false;
    _ = w.session.prepareSave() orelse return false;
    const path = w.session.path orelse return false;
    if (!self.setSources(&.{path})) return false;
    self.from_doc = true;
    if (w.session.password) |pw| self.password.set(pw);
    return true;
}

/// The one file's name without its extension
fn stem(self: *Tools) []const u8 {
    return std.Io.Dir.path.stem(if (self.sources.items.len > 0) self.sources.items[0] else "document");
}

/// Copies of the open document are made from its file, warning of unsaved changes
fn dirty(self: *Tools) bool {
    return self.from_doc and self.window().session.dirty;
}

// ---- Compress, Flatten, Repair, Protect, Remove Password ----

pub fn compress(self: *Tools) void {
    if (self.useDocument()) self.showRewrite(.compress);
}

pub fn flatten(self: *Tools) void {
    if (self.useDocument()) self.showRewrite(.flatten);
}

/// MuPDF repairs a broken file on load, so any rewrite writes it whole
pub fn repair(self: *Tools) void {
    if (self.useDocument()) self.showRewrite(.repair);
}

/// Several pages to a sheet
pub fn nUp(self: *Tools) void {
    if (self.useDocument()) self.showRewrite(.n_up);
}

pub fn protect(self: *Tools) void {
    if (self.useDocument()) self.showRewrite(.protect);
}

pub fn removePassword(self: *Tools) void {
    const doc = self.window().doc orelse return;
    if (!doc.isEncrypted()) return;
    if (self.useDocument()) self.showRewrite(.unprotect);
}

/// `kind` on `paths`, the documents selected on the start page
pub fn rewriteFiles(self: *Tools, kind: Kind, paths: []const [:0]const u8) void {
    if (paths.len == 0 or !self.ready()) return;
    self.kind = kind;
    if (self.setSources(paths)) self.showRewrite(kind);
}

fn showRewrite(self: *Tools, kind: Kind) void {
    const w = self.window();
    self.kind = kind;
    const a = w.allocator;
    const dirty_doc = self.dirty();
    switch (kind) {
        .compress => tools.compress.show(a, self.parent(), dirty_doc, Tools, self, onCompressChosen),
        .flatten => tools.flatten.show(a, self.parent(), dirty_doc, Tools, self, onFlattenChosen),
        .repair => {
            const broken = if (self.from_doc) blk: {
                const doc = w.doc orelse return;
                break :blk doc.needsRepair(self.sources.items[0], w.session.password) catch return w.showDocError(tr("Couldn't read the PDF"));
            } else false;
            tools.repair.show(a, self.parent(), dirty_doc, broken, Tools, self, onRepairChosen);
        },
        .protect, .unprotect => self.unlock(),
        .n_up => tools.n_up.show(a, w.io, self.parent(), self.sources.items, if (self.password.len > 0) self.password.slice() else null, dirty_doc, Tools, self, onNUpChosen),
        .watermark, .bates => watermarks.show(a, self.parent(), if (kind == .bates) .bates else .watermark, .{ .files = .{ .io = w.io, .paths = self.sources.items } }, Tools, self, onMarksChosen),
    }
}

/// Bates numbers run on from one file to the next, in the order given
fn onMarksChosen(self: *Tools, opts: watermarks.Options) void {
    defer opts.deinit(self.window().allocator);
    // As the dialog left them: some added, removed or moved
    if (opts.paths.len > 0 and !self.setSources(opts.paths)) return self.forget();
    var marks: Document.Marks = .{
        .mark = opts.mark,
        .bates = if (opts.kind == .bates) .{ .start = opts.start, .digits = opts.digits } else null,
    };
    marks.setText(opts.text);
    self.chooseRewriteDest(.{ .marks = marks });
}

fn onNUpChosen(self: *Tools, opts: tools.n_up.Options) void {
    self.chooseRewriteDest(.{ .n_up = opts });
}

fn onCompressChosen(self: *Tools, opts: tools.compress.Options) void {
    self.chooseRewriteDest(.{ .compress = opts });
}

fn onFlattenChosen(self: *Tools, opts: tools.flatten.Options) void {
    self.chooseRewriteDest(.{ .bake_annots = opts.annotations, .bake_widgets = opts.form_fields });
}

fn onRepairChosen(self: *Tools, opts: tools.repair.Options) void {
    self.chooseRewriteDest(.{ .redraw_fields = opts.redraw_fields });
}

/// Ask for the owner password if the open PDF has restrictions, or for the password of a
/// protected file to unlock, then go on
fn unlock(self: *Tools) void {
    const w = self.window();
    const path = self.sources.items[0];
    if (self.from_doc) {
        const doc = w.doc orelse return;
        if (doc.isUnrestricted(path, w.session.password) catch false) return self.unlocked();
        return dialogs.promptPassword(self.parent(), tr("Enter the permissions password to change the protection."), Tools, self, onOwnerPassword);
    }
    if (self.kind == .unprotect and self.sources.items.len == 1) if (Document.newContext()) |ctx| {
        defer Document.freeContext(ctx);
        if (Document.inspectFile(ctx, path)) |info| if (info.needs_password)
            return dialogs.promptPassword(self.parent(), tr("Enter the password to remove protection."), Tools, self, onFilePassword);
    };
    self.unlocked();
}

fn onOwnerPassword(self: *Tools, pw: [:0]const u8) void {
    const w = self.window();
    const doc = w.doc orelse return;
    if (!(doc.isUnrestricted(self.sources.items[0], pw) catch false)) return w.showToast(tr("Incorrect permissions password"));
    self.owner.set(pw);
    self.unlocked();
}

fn onFilePassword(self: *Tools, pw: [:0]const u8) void {
    self.password.set(pw);
    self.unlocked();
}

fn unlocked(self: *Tools) void {
    switch (self.kind) {
        .protect => tools.password.show(self.window().allocator, self.parent(), self.dirty(), Tools, self, onProtectChosen),
        .unprotect => self.chooseRewriteDest(.{ .encryption = .remove }),
        else => {},
    }
}

fn onProtectChosen(self: *Tools, opts: tools.password.Options) void {
    self.secrets = opts;
    self.chooseRewriteDest(.{ .encryption = .{ .protect = .{
        .user_password = self.secrets.user.slice(),
        .owner_password = self.secrets.owner.slice(),
        .allow = self.secrets.allow,
    } } });
}

/// Ask where to write the copy, named after the file, or the copies
fn chooseRewriteDest(self: *Tools, opts: Document.RewriteOptions) void {
    self.opts = opts;
    if (self.sources.items.len > 1) return dialogs.showFolderDialog(self.parentWindow(), tr("Choose Output Folder"), Tools, self, onRewriteDest);
    var name_buf: [256]u8 = undefined;
    const name = std.fmt.bufPrintSentinel(&name_buf, "{s}-{s}.pdf", .{ self.stem(), self.kind.suffix() }, 0) catch "document.pdf";
    dialogs.showSaveDialog(self.parentWindow(), dialogs.fileDialog(self.kind.title(), .pdf), name.ptr, Tools, self, onRewriteDest);
}

fn onRewriteDest(self: *Tools, dest: [:0]const u8) void {
    if (dest.len == 0) return self.forget();
    if (self.dirty()) {
        const session = &self.window().session;
        session.save();
        if (session.dirty) return self.forget();
    }
    self.start(.{ .rewrite = .{ .kind = self.kind, .opts = self.opts } }, dest);
}

// ---- Merge, Split ----

/// Merge PDFs, starting with `paths`
pub fn merge(self: *Tools, paths: []const [:0]const u8) void {
    if (!self.ready()) return;
    tools.merge.show(self.window().allocator, self.parent(), paths, Tools, self, onMergeChosen);
}

/// Merge PDFs, starting with the open one, opened with its password
pub fn mergeDocument(self: *Tools) void {
    if (!self.useDocument()) return;
    tools.merge.show(self.window().allocator, self.parent(), &.{self.sources.items[0]}, Tools, self, onMergeChosen);
}

fn onMergeChosen(self: *Tools, opts: tools.merge.Options) void {
    if (opts.paths.len < 2 or !self.setSources(opts.paths)) return self.forget();
    dialogs.showSaveDialog(self.parentWindow(), dialogs.fileDialog(tr("Save Merged PDF"), .pdf), "merged.pdf", Tools, self, onMergeDest);
}

fn onMergeDest(self: *Tools, dest: [:0]const u8) void {
    if (dest.len == 0) return self.forget();
    self.start(.merge, dest);
}

/// Split the open PDF
pub fn splitDocument(self: *Tools) void {
    if (!self.useDocument()) return;
    self.showSplit();
}

/// Split `path`, the PDF selected on the start page
pub fn splitFile(self: *Tools, path: [:0]const u8) void {
    if (!self.ready()) return;
    if (self.setSources(&.{path})) self.showSplit();
}

fn showSplit(self: *Tools) void {
    const w = self.window();
    const path = self.sources.items[0];
    const ctx = Document.newContext() orelse return w.showToast(tr("Couldn't open the PDF"));
    defer Document.freeContext(ctx);
    const pw: ?[:0]const u8 = if (self.password.len > 0) self.password.slice() else null;
    const count = Document.pageCountOfFile(ctx, path, pw) catch {
        self.forget();
        return w.showToast(tr("Couldn't read the PDF. It may be password protected."));
    };
    if (count == 0) {
        self.forget();
        return w.showToast(tr("The PDF has no pages"));
    }
    self.page_count = count;
    tools.split.show(w.allocator, self.parent(), ui.basename(path).ptr, count, Tools, self, onSplitChosen);
}

fn onSplitChosen(self: *Tools, opts: tools.split.Options) void {
    self.split_opts = opts;
    if (opts.mode != .range) return dialogs.showFolderDialog(self.parentWindow(), tr("Choose Output Folder"), Tools, self, onSplitDest);
    var name_buf: [256]u8 = undefined;
    const name = std.fmt.bufPrintSentinel(&name_buf, "{s}-pages.pdf", .{self.stem()}, 0) catch "pages.pdf";
    dialogs.showSaveDialog(self.parentWindow(), dialogs.fileDialog(tr("Save Extracted Pages"), .pdf), name.ptr, Tools, self, onSplitDest);
}

fn onSplitDest(self: *Tools, dest: [:0]const u8) void {
    if (dest.len == 0) return self.forget();
    self.start(.{ .split = .{ .opts = self.split_opts, .page_count = self.page_count } }, dest);
}

// ---- Export ----

/// Write the open document's pages in another format as shown, unsaved changes included
pub fn exportDocument(self: *Tools) void {
    self.showExport(null);
}

/// Extract Pages: export `pages` (0-based, in order) of the open document, as PDF
pub fn extractPages(self: *Tools, pages: []const usize) void {
    if (pages.len == 0) return;
    self.showExport(.{ .format = .pdf, .pages = pages });
}

/// Export `paths`, the documents selected on the start page
pub fn exportFiles(self: *Tools, paths: []const [:0]const u8) void {
    if (paths.len == 0 or !self.ready()) return;
    self.onExportFilesChosen(paths);
}

fn onExportFilesChosen(self: *Tools, paths: []const [:0]const u8) void {
    if (!self.setSources(paths)) return;
    var own: ?tools.convert.Format = null;
    self.page_count = 1;
    // Pages to pick from, and the format kept, as for an open document
    if (self.sources.items.len == 1) if (Document.newContext()) |ctx| {
        defer Document.freeContext(ctx);
        if (Document.inspectFile(ctx, self.sources.items[0])) |info| {
            if (info.is_pdf) own = .pdf;
            if (info.page_count) |n| if (n > 0) {
                self.page_count = n;
            };
        }
    };
    tools.convert.show(self.window().allocator, self.parent(), own, self.page_count, null, Tools, self, onExportFilesOptions);
}

fn onExportFilesOptions(self: *Tools, opts: tools.convert.Options) void {
    self.convert = opts;
    if (opts.format.perPage() or self.sources.items.len > 1)
        return dialogs.showFolderDialog(self.parentWindow(), tr("Choose Output Folder"), Tools, self, onExportFilesDest);
    var name_buf: [256]u8 = undefined;
    const name = std.fmt.bufPrintSentinel(&name_buf, "{s}.{s}", .{ self.stem(), opts.format.extension() }, 0) catch "document";
    dialogs.showSaveDialog(self.parentWindow(), dialogs.fileDialog(tr("Export"), opts.format.files()), name.ptr, Tools, self, onExportFilesDest);
}

fn onExportFilesDest(self: *Tools, dest: [:0]const u8) void {
    if (dest.len == 0) return self.forget();
    self.start(.{ .export_files = .{ .opts = self.convert, .page_count = self.page_count } }, dest);
}

fn showExport(self: *Tools, preset: ?tools.convert.Preset) void {
    const w = self.window();
    w.annotator.finishPending();
    const doc = w.doc orelse return;
    self.export_page = w.currentPage();
    const own: ?tools.convert.Format = if (doc.isPdf()) .pdf else null;
    tools.convert.show(w.allocator, self.parent(), own, doc.pageCount(), preset, Tools, self, onConvertChosen);
}

/// The open document's file name without its extension
fn docStem(self: *Tools) []const u8 {
    return std.Io.Dir.path.stem(self.window().session.path orelse return "document");
}

fn onConvertChosen(self: *Tools, opts: tools.convert.Options) void {
    const w = self.window();
    self.convert = opts;
    if (opts.format.perPage())
        return dialogs.showFolderDialog(self.parentWindow(), null, Tools, self, onExportFolder);
    var name_buf: [256]u8 = undefined;
    const doc = w.doc orelse return;
    // Copied PDF pages are named apart, as the open file can't be overwritten
    if (opts.format == .pdf and doc.isPdf()) {
        const pages = self.exportPages(doc) orelse return;
        defer w.allocator.free(pages);
        const name = if (pages.len == 1)
            std.fmt.bufPrintSentinel(&name_buf, "{s} (page {d}).pdf", .{ self.docStem(), pages[0] + 1 }, 0) catch "page.pdf"
        else
            std.fmt.bufPrintSentinel(&name_buf, "{s} (pages).pdf", .{self.docStem()}, 0) catch "pages.pdf";
        return dialogs.showSaveDialog(self.parentWindow(), dialogs.fileDialog(tr("Export"), .pdf), name.ptr, Tools, self, onExtractFile);
    }
    const name = std.fmt.bufPrintSentinel(&name_buf, "{s}.{s}", .{ self.docStem(), opts.format.extension() }, 0) catch "document";
    dialogs.showSaveDialog(self.parentWindow(), dialogs.fileDialog(tr("Export"), opts.format.files()), name.ptr, Tools, self, onExportFile);
}

/// Copy whole pages into a new PDF, keeping links, forms and annotations
fn onExtractFile(self: *Tools, dest: [:0]const u8) void {
    const w = self.window();
    const doc = w.doc orelse return;
    const pages = self.exportPages(doc) orelse return;
    defer w.allocator.free(pages);
    if (self.isOpenFile(dest)) return w.showToast(tr("Choose a file other than the open one"));
    doc.extractPages(pages, dest) catch return w.showDocError(tr("Couldn't export the pages"));
    var buf: [300]u8 = undefined;
    w.showToast(i18n.print(&buf, tr("Exported %s"), .{ui.basename(dest).ptr}));
}

fn isOpenFile(self: *Tools, dest: []const u8) bool {
    const path = self.window().session.path orelse return false;
    return std.mem.eql(u8, path, dest);
}

/// Pages chosen to export, owned; null if none remain after a document change
fn exportPages(self: *Tools, doc: *Document) ?[]usize {
    const w = self.window();
    const count = doc.pageCount();
    const pages = self.convert.pages.pages(w.allocator, self.export_page, count);
    if (pages == null) w.showToast(tr("Pages no longer exist"));
    return pages;
}

fn onExportFile(self: *Tools, dest: [:0]const u8) void {
    const w = self.window();
    const doc = w.doc orelse return;
    const pages = self.exportPages(doc) orelse return;
    var opt_buf: [32]u8 = undefined;
    var done_buf: [300]u8 = undefined;
    const done = i18n.print(&done_buf, tr("Exported %s"), .{ui.basename(dest).ptr});
    self.exporting.start(w, doc, pages, dest, self.convert.format.writer(), self.convert.writerOptions(&opt_buf), true, done);
}

/// Images are named after the file and page number, zero-padded to sort
fn onExportFolder(self: *Tools, folder: [:0]const u8) void {
    const w = self.window();
    const doc = w.doc orelse return;
    const digits = std.math.log10_int(@max(doc.pageCount(), 1)) + 1;
    var path_buf: [4096]u8 = undefined;
    const format = self.convert.format;
    const path = std.fmt.bufPrintSentinel(&path_buf, "{s}/{s}-%0{d}d.{s}", .{ folder, self.docStem(), digits, format.extension() }, 0) catch {
        std.log.warn("export path too long in {s}", .{folder});
        w.showToast(tr("Couldn't export"));
        return;
    };
    const pages = self.exportPages(doc) orelse return;
    var opt_buf: [32]u8 = undefined;
    var done_buf: [300]u8 = undefined;
    const n = pages.len;
    const done = i18n.print(&done_buf, i18n.trn("Exported %d image to %s", "Exported %d images to %s", n), .{ @as(c_int, @intCast(n)), ui.basename(folder).ptr });
    self.exporting.start(w, doc, pages, path, format.writer(), self.convert.writerOptions(&opt_buf), false, done);
}

// ---- Background job ----

fn start(self: *Tools, task: Job.Task, dest: [:0]const u8) void {
    self.startJob(task, dest) catch |err| {
        std.log.err("couldn't start the tool: {s}", .{@errorName(err)});
        self.forget();
        self.window().showToast(tr("Couldn't run the tool"));
    };
}

fn startJob(self: *Tools, task: Job.Task, dest: [:0]const u8) !void {
    const w = self.window();
    const a = w.allocator;
    const ctx = Document.newContext() orelse return error.OutOfMemory;
    errdefer Document.freeContext(ctx);
    const job = try a.create(Job);
    errdefer a.destroy(job);
    const dest_copy = try a.dupeSentinel(u8, dest, 0);
    errdefer a.free(dest_copy);
    // Taken from the sources kept while choosing
    const sources = try self.sources.toOwnedSlice(a);
    errdefer self.sources = .fromOwnedSlice(sources);

    const n = sources.len;
    const n_c: c_int = @intCast(n);
    var title_buf: [128]u8 = undefined;
    const title: [*:0]const u8 = switch (task) {
        .rewrite => |rw| if (n == 1)
            rw.kind.progress()
        else
            i18n.print(&title_buf, rw.kind.progressMany(n), .{n_c}),
        .merge => tr("Merging PDFs…"),
        .split => tr("Splitting PDF…"),
        .export_files => if (n == 1)
            tr("Exporting…")
        else
            i18n.print(&title_buf, i18n.trn("Exporting %d document…", "Exporting %d documents…", n), .{n_c}),
    };

    job.* = .{
        .owner = self,
        .allocator = a,
        .io = w.io,
        .ctx = ctx,
        .task = task,
        .sources = sources,
        .dest = dest_copy,
        .password = if (self.owner.len > 0) self.owner else self.password,
        .before = if (n == 1) ui.fileSize(sources[0]) else null,
    };
    errdefer job.password.clear();
    job.thread = try std.Thread.spawn(.{}, Job.run, .{job});
    self.job = job;
    w.syncToolActions();
    w.progress.show(job, title, null);
    // Not reloading the open file as it is written over
    if (self.from_doc) w.session.watch(null);
}

/// Wait for any task, without opening what it wrote
pub fn deinit(self: *Tools) void {
    if (self.job) |job| {
        job.thread.join();
        const idle = job.idle.load(.acquire);
        if (idle != 0) _ = c.g_source_remove(idle);
        self.endJob(job);
    }
    self.forget();
    self.sources.deinit(self.window().allocator);
}

fn endJob(self: *Tools, job: *Job) void {
    const a = job.allocator;
    self.job = null;
    self.window().progress.hide(job);
    Document.freeContext(job.ctx);
    job.password.clear();
    for (job.sources) |s| a.free(s);
    a.free(job.sources);
    a.free(job.dest);
    a.destroy(job);
    self.forget();
}

pub fn onJobDone(data: ?*anyopaque) callconv(.c) void {
    const job = cast(*Job, data.?);
    const self = job.owner;
    const w = self.window();
    job.thread.join();
    defer w.syncToolActions();
    defer self.endJob(job);

    // Written from the open file: watched again, and reopened as a copy of it
    const session = &w.session;
    if (self.from_doc) session.watch(session.path);
    const same = self.from_doc and if (session.path) |p| std.mem.eql(u8, p, job.sources[0]) else false;

    if (job.succeeded == 0) {
        if (job.reason()) |r| std.log.warn("task failed: {s}", .{r});
        return w.showToast(tr("Couldn't write the file"));
    }
    var buf: [512]u8 = undefined;
    const name = ui.basename(job.dest).ptr;
    const n = job.sources.len;
    const n_c: c_int = @intCast(n);
    const ok_c: c_int = @intCast(job.succeeded);
    switch (job.task) {
        .rewrite => |rw| {
            if (n > 1) return w.showToast(if (job.failed > 0)
                i18n.print(&buf, rw.kind.doneSome(n), .{ ok_c, n_c })
            else
                i18n.print(&buf, rw.kind.doneAll(job.succeeded), .{ ok_c, name }));
            if (same) {
                // Reopen with the new password, or the file's (kept by the rewrite); copied,
                // as opening forgets the file's
                var reopen: tools.password.Secret = .{};
                defer reopen.clear();
                switch (rw.kind) {
                    .protect => reopen = self.secrets.user,
                    .unprotect => {},
                    else => if (session.password) |pw| reopen.set(pw),
                }
                session.openUnlocked(job.dest, if (reopen.len > 0) reopen.slice() else null);
            }
            if (rw.kind == .compress) return showSizes(w, job.before, ui.fileSize(job.dest));
            w.showToast(rw.kind.done());
        },
        .merge => w.showToast(i18n.print(&buf, i18n.trn("Merged %d PDF into %s", "Merged %d PDFs into %s", job.succeeded), .{ ok_c, name })),
        .split => |sp| w.showToast(if (sp.opts.mode == .range)
            i18n.print(&buf, tr("Saved %s"), .{name})
        else
            i18n.print(&buf, i18n.trn("Created %d PDF in %s", "Created %d PDFs in %s", job.created), .{ @as(c_int, @intCast(job.created)), name })),
        .export_files => |ex| w.showToast(if (n == 1 and !ex.opts.format.perPage())
            i18n.print(&buf, tr("Exported %s"), .{name})
        else if (job.failed > 0)
            i18n.print(&buf, i18n.trn("Exported %d of %d document", "Exported %d of %d documents", n), .{ ok_c, n_c })
        else if (n == 1)
            i18n.print(&buf, tr("Exported images to %s"), .{name})
        else
            i18n.print(&buf, i18n.trn("Exported %d document to %s", "Exported %d documents to %s", job.succeeded), .{ ok_c, name })),
    }
}

/// Toast how much compression shrank the file
fn showSizes(w: *Window, before: ?u64, after_size: ?u64) void {
    const after = after_size orelse return w.showToast(tr("Compressed PDF"));
    const after_text = c.g_format_size(after);
    defer c.g_free(after_text);
    var msg_buf: [256]u8 = undefined;
    const b = before orelse 0;
    if (after < b) {
        const before_text = c.g_format_size(b);
        defer c.g_free(before_text);
        const pct: c_int = @intCast(100 - after * 100 / b);
        // Translators: the sizes before and after, then how much smaller in percent
        w.showToast(i18n.print(&msg_buf, tr("Compressed from %s to %s, %d%% smaller"), .{ before_text, after_text, pct }));
    } else if (b > 0)
        w.showToast(tr("Couldn't make it smaller"))
    else
        w.showToast(i18n.print(&msg_buf, tr("Compressed to %s"), .{after_text}));
}
