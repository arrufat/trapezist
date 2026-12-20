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
const recognize = @import("../recognize.zig");
const SignWithCertificate = @import("../signatures/SignWithCertificate.zig");
const signature_status = @import("../signatures/status.zig");
const watermarks = @import("../watermarks.zig");
const ui = @import("../ui.zig");
const i18n = @import("../i18n.zig");
const tr = i18n.tr;
const mark = i18n.mark;
const markn = i18n.markn;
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
    cut,
    poster,

    /// Its texts, untranslated
    const Texts = struct {
        /// For the copy's name
        suffix: []const u8,
        /// While one copy is written
        progress: [:0]const u8,
        /// Once one copy is written, but for Compress, which tells the sizes
        done: [:0]const u8,
        /// Writing `n` copies: a printf format taking `n`
        progress_many: i18n.Plural,
        /// Some of `n` copies written: a printf format taking how many, then `n`
        done_some: i18n.Plural,
        /// All `n` copies written: a printf format taking `n`, then the folder's name
        done_all: i18n.Plural,
        /// Of the save dialog
        title: [:0]const u8,
    };

    fn texts(kind: Kind) Texts {
        return switch (kind) {
            .compress => .{
                .suffix = "compressed",
                .progress = mark("Compressing…"),
                .done = mark("Compressed PDF"),
                .progress_many = markn("Compressing %d PDF…", "Compressing %d PDFs…"),
                .done_some = markn("Compressed %d of %d PDF", "Compressed %d of %d PDFs"),
                .done_all = markn("Compressed %d PDF in %s", "Compressed %d PDFs in %s"),
                .title = mark("Save Compressed PDF"),
            },
            .flatten => .{
                .suffix = "flattened",
                .progress = mark("Flattening…"),
                .done = mark("Flattened PDF"),
                .progress_many = markn("Flattening %d PDF…", "Flattening %d PDFs…"),
                .done_some = markn("Flattened %d of %d PDF", "Flattened %d of %d PDFs"),
                .done_all = markn("Flattened %d PDF in %s", "Flattened %d PDFs in %s"),
                .title = mark("Save Flattened PDF"),
            },
            .repair => .{
                .suffix = "repaired",
                .progress = mark("Repairing…"),
                .done = mark("Repaired PDF"),
                .progress_many = markn("Repairing %d PDF…", "Repairing %d PDFs…"),
                .done_some = markn("Repaired %d of %d PDF", "Repaired %d of %d PDFs"),
                .done_all = markn("Repaired %d PDF in %s", "Repaired %d PDFs in %s"),
                .title = mark("Save Repaired PDF"),
            },
            .protect => .{
                .suffix = "protected",
                .progress = mark("Protecting…"),
                .done = mark("Protected PDF"),
                .progress_many = markn("Protecting %d PDF…", "Protecting %d PDFs…"),
                .done_some = markn("Protected %d of %d PDF", "Protected %d of %d PDFs"),
                .done_all = markn("Protected %d PDF in %s", "Protected %d PDFs in %s"),
                .title = mark("Save Protected PDF"),
            },
            .unprotect => .{
                .suffix = "unlocked",
                .progress = mark("Removing the password…"),
                .done = mark("Removed the password"),
                .progress_many = markn("Removing the password from %d PDF…", "Removing the password from %d PDFs…"),
                .done_some = markn("Unlocked %d of %d PDF", "Unlocked %d of %d PDFs"),
                .done_all = markn("Unlocked %d PDF in %s", "Unlocked %d PDFs in %s"),
                .title = mark("Save PDF Without Password"),
            },
            .watermark => .{
                .suffix = "watermarked",
                .progress = mark("Adding the watermark…"),
                .done = mark("Added the watermark"),
                .progress_many = markn("Adding the watermark to %d PDF…", "Adding the watermark to %d PDFs…"),
                .done_some = markn("Watermarked %d of %d PDF", "Watermarked %d of %d PDFs"),
                .done_all = markn("Watermarked %d PDF in %s", "Watermarked %d PDFs in %s"),
                .title = mark("Save Watermarked PDF"),
            },
            .bates => .{
                .suffix = "numbered",
                .progress = mark("Adding Bates numbers…"),
                .done = mark("Added Bates numbers"),
                .progress_many = markn("Numbering %d PDF…", "Numbering %d PDFs…"),
                .done_some = markn("Numbered %d of %d PDF", "Numbered %d of %d PDFs"),
                .done_all = markn("Numbered %d PDF in %s", "Numbered %d PDFs in %s"),
                .title = mark("Save Numbered PDF"),
            },
            .n_up => .{
                .suffix = "n-up",
                .progress = mark("Arranging the pages…"),
                .done = mark("Arranged the pages"),
                .progress_many = markn("Arranging %d PDF…", "Arranging %d PDFs…"),
                .done_some = markn("Arranged %d of %d PDF", "Arranged %d of %d PDFs"),
                .done_all = markn("Arranged %d PDF in %s", "Arranged %d PDFs in %s"),
                .title = mark("Save Arranged PDF"),
            },
            .cut => .{
                .suffix = "cut",
                .progress = mark("Cutting the pages…"),
                .done = mark("Cut the pages"),
                .progress_many = markn("Cutting %d PDF…", "Cutting %d PDFs…"),
                .done_some = markn("Cut %d of %d PDF", "Cut %d of %d PDFs"),
                .done_all = markn("Cut %d PDF in %s", "Cut %d PDFs in %s"),
                .title = mark("Save Cut PDF"),
            },
            .poster => .{
                .suffix = "poster",
                .progress = mark("Making the poster…"),
                .done = mark("Made the poster"),
                .progress_many = markn("Making %d poster…", "Making %d posters…"),
                .done_some = markn("Made %d of %d poster", "Made %d of %d posters"),
                .done_all = markn("Made %d poster in %s", "Made %d posters in %s"),
                .title = mark("Save Poster"),
            },
        };
    }

    pub fn suffix(kind: Kind) []const u8 {
        return kind.texts().suffix;
    }

    pub fn title(kind: Kind) [*:0]const u8 {
        return tr(kind.texts().title);
    }
};

/// The chosen tool's task, filled in while its options and destination are chosen
pending: Job.Task = .merge,
/// New passwords while protecting; `pending` points into them
secrets: tools.password.Options = .{},
/// Files the chosen tool runs on, owned: the open document's for its own tools
sources: std.ArrayList([:0]u8) = .empty,
/// `sources` is the open document's file
from_doc: bool = false,
/// Opens each of `sources`, as entered to unlock it or as the open document was opened;
/// empty when it isn't protected
passwords: std.ArrayList(tools.password.Secret) = .empty,
/// The source whose password is being asked
unlocking: usize = 0,
/// Goes on once every source is unlocked
after_unlock: *const fn (*Tools) void = forget,
/// Owner password, needed to change protection on a PDF with restrictions; empty when
/// the file's own password suffices
owner: tools.password.Secret = .{},
/// Export of the open document: its choices while the destination is chosen
convert: tools.convert.Options = .{},
/// Export of the open document in progress
exporting: Export = .{},
/// Page shown when Export was requested
export_page: usize = 0,
job: ?*Job = null,
/// Shows how far Recognize Text has got through its files
job_timer: c.guint = 0,
job_done: ?usize = null,

/// For the copies Recognize Text writes
pub const ocr_suffix = "ocr";
/// For the copies Remove Recognized Text writes
pub const no_ocr_suffix = "no-ocr";
/// For the copies Sign with Certificate writes
pub const signed_suffix = "signed";

pub fn window(self: *Tools) *Window {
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
    self.dropSources();
    self.from_doc = false;
    self.secrets.clear();
    self.owner.clear();
    self.pending.deinit();
    self.pending = .merge;
}

fn dropSources(self: *Tools) void {
    const a = self.window().allocator;
    for (self.sources.items) |p| a.free(p);
    self.sources.clearRetainingCapacity();
    for (self.passwords.items) |*s| s.clear();
    self.passwords.clearRetainingCapacity();
}

/// Run on `paths`, copied, instead, keeping the passwords of those already there
fn setSources(self: *Tools, paths: []const [:0]const u8) bool {
    const a = self.window().allocator;
    // Sized at once, as growing would leave passwords in the memory freed
    var passwords: std.ArrayList(tools.password.Secret) = .empty;
    passwords.ensureTotalCapacityPrecise(a, paths.len) catch return false;
    for (paths) |p| {
        const kept = for (self.sources.items, self.passwords.items) |old, pw| {
            if (std.mem.eql(u8, old, p)) break pw;
        } else tools.password.Secret{};
        passwords.appendAssumeCapacity(kept);
    }
    self.dropSources();
    self.passwords.deinit(a);
    self.passwords = passwords;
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
    _ = w.tab.session.prepareSave() orelse return false;
    const path = w.tab.session.path orelse return false;
    if (!self.setSources(&.{path})) return false;
    self.from_doc = true;
    if (w.tab.session.password) |pw| self.passwords.items[0].set(pw);
    return true;
}

/// Run on the documents selected on the start page, PDFs only if `pdf_only`; false if
/// none are, or a copy is being written
fn useSelected(self: *Tools, pdf_only: bool) bool {
    const w = self.window();
    var paths = w.start_page.selectedPaths(w.allocator, pdf_only);
    defer paths.deinit(w.allocator);
    if (paths.items.len == 0 or !self.ready()) return false;
    return self.setSources(paths.items);
}

fn passwordOf(self: *Tools, index: usize) ?[:0]const u8 {
    return self.passwords.items[index].nonEmpty();
}

/// Ask for the password of each protected source not yet unlocked, then go on with `then`
fn unlockSources(self: *Tools, then: *const fn (*Tools) void) void {
    self.after_unlock = then;
    self.unlockFrom(0);
}

fn unlockFrom(self: *Tools, index: usize) void {
    for (self.sources.items[index..], self.passwords.items[index..], index..) |path, pw, i| {
        if (pw.len > 0 or !needsPassword(self.window().io, path)) continue;
        self.unlocking = i;
        var buf: [256]u8 = undefined;
        const body = i18n.print(&buf, tr("Enter the password to open %s."), .{ui.basename(path).ptr});
        return dialogs.promptPassword(self.parent(), body.ptr, Tools, self, onSourcePassword);
    }
    self.after_unlock(self);
}

fn needsPassword(io: std.Io, path: [:0]const u8) bool {
    const ctx = Document.Files.newContext(io) orelse return false;
    defer Document.freeContext(ctx);
    const info = Document.Files.inspect(ctx, path) orelse return false;
    return info.needs_password;
}

fn onSourcePassword(self: *Tools, pw: [:0]const u8) void {
    const index = self.unlocking;
    const ctx = Document.Files.newContext(self.window().io) orelse return self.forget();
    defer Document.freeContext(ctx);
    _ = Document.Files.pageCount(ctx, .{ .from = .{ .path = self.sources.items[index] }, .password = pw }) catch {
        self.forget();
        return self.window().showToast(tr("Incorrect password"));
    };
    self.passwords.items[index].set(pw);
    self.unlockFrom(index + 1);
}

/// The file's name without its extension
fn stem(path: ?[]const u8) []const u8 {
    return std.Io.Dir.path.stem(path orelse "document");
}

/// Copies of the open document are made from its file, warning of unsaved changes
fn dirty(self: *Tools) bool {
    return self.from_doc and self.window().tab.session.dirty;
}

/// Ask where to write: a folder for `many` files, else a file first named `name`
fn askDest(self: *Tools, title: [*:0]const u8, many: bool, name: [:0]const u8) void {
    if (many) return dialogs.showFolderDialog(self.parentWindow(), tr("Choose Output Folder"), Tools, self, onDest);
    const files: dialogs.Files = switch (self.pending) {
        .export_files => |ex| tools.convert.files(ex.opts.format),
        else => .pdf,
    };
    dialogs.showSaveDialog(self.parentWindow(), dialogs.fileDialog(title, files), name.ptr, Tools, self, onDest);
}

/// Ask where to write a PDF named after the last source with `suffix`, or copies
fn askPdfDest(self: *Tools, title: [*:0]const u8, suffix: []const u8, many: bool) void {
    var name_buf: [256]u8 = undefined;
    const last = self.sources.items[self.sources.items.len - 1];
    const name = std.fmt.bufPrintSentinel(&name_buf, "{s}-{s}.pdf", .{ stem(last), suffix }, 0) catch "document.pdf";
    self.askDest(title, many, name);
}

fn onDest(self: *Tools, dest: [:0]const u8) void {
    if (self.pending.readsDocument() and !self.saveFirst()) return self.forget();
    self.start(self.pending, dest);
}

/// Save the open document's changes, as the tool reads its file; false if they are
/// still unsaved, the error shown
fn saveFirst(self: *Tools) bool {
    if (!self.dirty()) return true;
    const session = &self.window().tab.session;
    session.save();
    return !session.dirty;
}

// ---- Compress, Flatten, Repair, Pages per Sheet, Cut Pages, Poster, Protect, Remove Password, Marks ----

/// `kind` on the open document, else on the PDFs selected on the start page
pub fn rewrite(self: *Tools, kind: Kind) void {
    const w = self.window();
    if (w.doc) |doc| {
        if (kind == .unprotect and !doc.isEncrypted()) return;
        if (!self.useDocument()) return;
    } else if (!self.useSelected(true)) return;
    self.pending = .{ .rewrite = .{ .kind = kind, .opts = .{} } };
    self.unlockSources(showRewrite);
}

fn showRewrite(self: *Tools) void {
    if (self.pending != .rewrite) return;
    const kind = self.pending.rewrite.kind;
    const w = self.window();
    const a = w.allocator;
    const dirty_doc = self.dirty();
    switch (kind) {
        .compress => tools.compress.show(a, self.parent(), dirty_doc, Tools, self, onCompressChosen),
        .flatten => tools.flatten.show(a, self.parent(), dirty_doc, Tools, self, onFlattenChosen),
        // MuPDF repairs a broken file on load, so any rewrite writes it whole
        .repair => {
            const broken: ?bool = if (self.from_doc) blk: {
                const doc = w.doc orelse {
                    self.forget();
                    return;
                };
                break :blk doc.needsRepair(self.sources.items[0], w.tab.session.password) catch {
                    self.forget();
                    return w.showDocError(tr("Couldn't read the PDF"));
                };
            } else null;
            tools.repair.show(a, self.parent(), dirty_doc, broken, Tools, self, onRepairChosen);
        },
        .protect, .unprotect => self.unlockOwner(),
        .n_up => tools.n_up.show(a, w.io, self.parent(), self.sources.items, self.passwordOf(0), dirty_doc, Tools, self, onNUpChosen),
        .cut => tools.cut.show(a, w.io, self.parent(), self.sources.items, self.passwordOf(0), dirty_doc, Tools, self, onCutChosen),
        .poster => tools.poster.show(a, w.io, self.parent(), self.sources.items, self.passwordOf(0), dirty_doc, Tools, self, onPosterChosen),
        .watermark, .bates => watermarks.show(a, self.parent(), if (kind == .bates) .bates else .watermark, .{ .files = .{ .io = w.io, .paths = self.sources.items } }, Tools, self, onMarksChosen),
    }
}

/// Bates numbers run on from one file to the next, in the order given
fn onMarksChosen(self: *Tools, opts: watermarks.Options) void {
    defer opts.deinit(self.window().allocator);
    // As the dialog left them: some added, removed or moved
    if (opts.paths.len > 0 and !self.setSources(opts.paths)) return self.forget();
    var marks: Document.Files.Marks = .{
        .mark = opts.mark,
        .bates = if (opts.kind == .bates) .{ .start = opts.start, .digits = opts.digits } else null,
    };
    marks.setText(opts.text);
    if (self.pending != .rewrite) return;
    self.pending.rewrite.opts = .{ .marks = marks };
    // Files added in the dialog may be protected
    self.unlockSources(askRewriteDest);
}

fn onNUpChosen(self: *Tools, opts: tools.n_up.Options) void {
    self.rewriteTo(.{ .impose = .{ .n_up = opts } });
}

fn onCutChosen(self: *Tools, opts: tools.cut.Options) void {
    self.rewriteTo(.{ .cut = opts });
}

fn onPosterChosen(self: *Tools, opts: tools.poster.Options) void {
    self.rewriteTo(.{ .impose = .{ .poster = opts } });
}

fn onCompressChosen(self: *Tools, opts: tools.compress.Options) void {
    self.rewriteTo(.{ .compress = opts });
}

fn onFlattenChosen(self: *Tools, opts: tools.flatten.Options) void {
    self.rewriteTo(.{ .bake_annots = opts.annotations, .bake_widgets = opts.form_fields });
}

fn onRepairChosen(self: *Tools, opts: tools.repair.Options) void {
    self.rewriteTo(.{ .redraw_fields = opts.redraw_fields });
}

/// Ask for the owner password if the open PDF has restrictions, then go on
fn unlockOwner(self: *Tools) void {
    if (!self.from_doc) return self.unlocked();
    const w = self.window();
    const doc = w.doc orelse return;
    if (doc.isUnrestricted(self.sources.items[0], w.tab.session.password) catch false) return self.unlocked();
    dialogs.promptPassword(self.parent(), tr("Enter the permissions password to change the protection."), Tools, self, onOwnerPassword);
}

fn onOwnerPassword(self: *Tools, pw: [:0]const u8) void {
    const w = self.window();
    const doc = w.doc orelse return;
    if (!(doc.isUnrestricted(self.sources.items[0], pw) catch false)) {
        self.forget();
        return w.showToast(tr("Incorrect permissions password"));
    }
    self.owner.set(pw);
    self.unlocked();
}

fn unlocked(self: *Tools) void {
    if (self.pending != .rewrite) return;
    switch (self.pending.rewrite.kind) {
        .protect => tools.password.show(self.window().allocator, self.parent(), self.dirty(), Tools, self, onProtectChosen),
        .unprotect => self.rewriteTo(.{ .encryption = .remove }),
        else => {},
    }
}

fn onProtectChosen(self: *Tools, opts: tools.password.Options) void {
    self.secrets = opts;
    self.rewriteTo(.{ .encryption = .{ .protect = .{
        .user_password = self.secrets.user.slice(),
        .owner_password = self.secrets.owner.slice(),
        .allow = self.secrets.allow,
    } } });
}

/// Ask where to write the copy, named after the file, or the copies
fn rewriteTo(self: *Tools, opts: Document.Files.RewriteOptions) void {
    if (self.pending != .rewrite) return;
    self.pending.rewrite.opts = opts;
    self.askRewriteDest();
}

fn askRewriteDest(self: *Tools) void {
    if (self.pending != .rewrite) return;
    const kind = self.pending.rewrite.kind;
    self.askPdfDest(kind.title(), kind.suffix(), self.sources.items.len > 1);
}

// ---- Recognize Text ----

/// Recognize Text on the PDFs selected on the start page, writing copies
pub fn recognizeFiles(self: *Tools) void {
    if (!self.useSelected(true)) return;
    self.unlockSources(showRecognize);
}

fn showRecognize(self: *Tools) void {
    recognize.show(self.window().allocator, self.parent(), null, Tools, self, onRecognizeChosen);
}

fn onRecognizeChosen(self: *Tools, opts: recognize.Options) void {
    if (self.sources.items.len == 0) return self.forget();
    self.pending = .{ .recognize = opts };
    self.askPdfDest(tr("Save Searchable PDF"), ocr_suffix, self.sources.items.len > 1);
}

/// Remove Recognized Text from the PDFs selected on the start page, writing copies
pub fn removeRecognizedFiles(self: *Tools) void {
    if (!self.useSelected(true)) return;
    self.pending = .remove_recognized;
    self.unlockSources(askRemoveRecognizedDest);
}

fn askRemoveRecognizedDest(self: *Tools) void {
    self.askPdfDest(tr("Save PDF Without Recognized Text"), no_ocr_suffix, self.sources.items.len > 1);
}

// ---- Sign with Certificate ----

/// Sign the open document, else the PDFs selected on the start page, invisibly into copies
pub fn sign(self: *Tools) void {
    const w = self.window();
    if (w.doc) |doc| {
        if (!doc.isPdf() or !self.useDocument()) return;
    } else if (!self.useSelected(true)) return;
    self.unlockSources(showSign);
}

fn showSign(self: *Tools) void {
    SignWithCertificate.showBatch(self.window(), self.sources.items.len);
}

/// From the dialog: the certificate and what it says, now ours
pub fn signChosen(self: *Tools, batch: SignWithCertificate.Chosen) void {
    if (self.sources.items.len == 0 or self.job != null) {
        batch.deinit();
        return;
    }
    self.pending = .{ .sign = batch };
    self.askPdfDest(tr("Save Signed Copy"), signed_suffix, self.sources.items.len > 1);
}

fn onStopJob(data: *anyopaque) void {
    const job = cast(*Job, data);
    job.cancel.store(true, .monotonic);
    _ = job.stop.set();
    // Done now: a card or a server may not answer for long, and what's made after is
    // thrown away
    const w = job.owner.window();
    w.progress.hide(job);
    w.showToast(switch (job.task) {
        .recognize => tr("Stopped recognizing text"),
        .compare => tr("Stopped comparing"),
        .sign => tr("Signing stopped"),
        // Only `cancelable` tasks have Stop
        else => unreachable,
    });
}

fn onJobTick(data: ?*anyopaque) callconv(.c) c.gboolean {
    const self = cast(*Tools, data.?);
    const job = self.job orelse {
        self.job_timer = 0;
        return c.G_SOURCE_REMOVE;
    };
    const n = job.sources.len;
    const done = job.done.load(.acquire);
    if (self.job_done == done) return @intFromBool(true);
    self.job_done = done;
    var buf: [128]u8 = undefined;
    const msg = i18n.print(&buf, tr("Recognizing text in PDF %d of %d…"), .{ @as(c_int, @intCast(@min(done + 1, n))), @as(c_int, @intCast(n)) });
    self.window().progress.update(job, msg.ptr, .{ .done = done, .total = n });
    return @intFromBool(true);
}

// ---- Merge, Split ----

/// Merge PDFs, starting with the open one, opened with its password, else with those
/// selected on the start page
pub fn merge(self: *Tools) void {
    const w = self.window();
    if (w.doc) |doc| {
        if (doc.isPdf() and self.useDocument()) tools.merge.show(w.allocator, self.parent(), &.{self.sources.items[0]}, Tools, self, onMergeChosen);
        return;
    }
    var paths = w.start_page.selectedPaths(w.allocator, true);
    defer paths.deinit(w.allocator);
    if (self.ready()) tools.merge.show(w.allocator, self.parent(), paths.items, Tools, self, onMergeChosen);
}

fn onMergeChosen(self: *Tools, opts: tools.merge.Options) void {
    if (opts.paths.len < 2 or !self.setSources(opts.paths)) return self.forget();
    self.pending = .merge;
    self.unlockSources(askMergeDest);
}

fn askMergeDest(self: *Tools) void {
    self.askDest(tr("Save Merged PDF"), false, "merged.pdf");
}

/// Split the open PDF, else the one selected on the start page
pub fn split(self: *Tools) void {
    const w = self.window();
    if (w.doc) |doc| {
        if (doc.isPdf() and self.useDocument()) self.showSplit();
        return;
    }
    var paths = w.start_page.selectedPaths(w.allocator, true);
    defer paths.deinit(w.allocator);
    if (paths.items.len == 1 and self.ready() and self.setSources(paths.items)) self.unlockSources(showSplit);
}

fn showSplit(self: *Tools) void {
    const w = self.window();
    const path = self.sources.items[0];
    const ctx = Document.Files.newContext(w.io) orelse {
        self.forget();
        return w.showToast(tr("Couldn't open the PDF"));
    };
    defer Document.freeContext(ctx);
    const count = Document.Files.pageCount(ctx, .{ .from = .{ .path = path }, .password = self.passwordOf(0) }) catch {
        self.forget();
        return w.showToast(tr("Couldn't read the PDF. It may be password protected."));
    };
    if (count == 0) {
        self.forget();
        return w.showToast(tr("The PDF has no pages"));
    }
    self.pending = .{ .split = .{ .opts = .{}, .page_count = count } };
    tools.split.show(w.allocator, self.parent(), ui.basename(path).ptr, count, Tools, self, onSplitChosen);
}

fn onSplitChosen(self: *Tools, opts: tools.split.Options) void {
    if (self.pending != .split) return;
    self.pending.split.opts = opts;
    self.askPdfDest(tr("Save Extracted Pages"), "pages", opts.mode != .range);
}

/// Compare the open PDF as the new version, or the PDFs selected on the start page,
/// the older first
pub fn compare(self: *Tools) void {
    const w = self.window();
    if (w.doc) |doc| {
        if (doc.isPdf() and self.useDocument()) {
            tools.compare.show(w.allocator, self.parent(), null, self.sources.items[0], self.dirty(), Tools, self, onCompareChosen);
        }
        return;
    }
    var paths = w.start_page.selectedPaths(w.allocator, true);
    defer paths.deinit(w.allocator);
    if (!self.ready()) return;
    var chosen: [2]?[:0]const u8 = .{ null, null };
    if (paths.items.len >= 2) {
        chosen = .{ paths.items[0], paths.items[1] };
        if ((ui.fileModified(w.io, paths.items[0]) orelse 0) > (ui.fileModified(w.io, paths.items[1]) orelse 0)) std.mem.swap(?[:0]const u8, &chosen[0], &chosen[1]);
    } else if (paths.items.len == 1) {
        chosen[1] = paths.items[0];
    }
    tools.compare.show(w.allocator, self.parent(), chosen[0], chosen[1], false, Tools, self, onCompareChosen);
}

fn onCompareChosen(self: *Tools, opts: tools.compare.Options) void {
    if (!self.setSources(&.{ opts.old, opts.new })) return self.forget();
    if (self.openedSource()) |i| {
        // The review replaces this window's; saving would first compare that again
        if (i == 1) self.window().comparing.stop();
        if (!self.saveFirst()) return self.forget();
    }
    self.unlockSources(review);
}

/// Which of the sources is the open document's file, the last if several, if any
fn openedSource(self: *Tools) ?usize {
    const w = self.window();
    if (w.doc == null) return null;
    const path = w.tab.session.path orelse return null;
    var i = self.sources.items.len;
    while (i > 0) {
        i -= 1;
        if (std.mem.eql(u8, self.sources.items[i], path)) return i;
    }
    return null;
}

/// Review the new version in a window, the old one beside it
fn review(self: *Tools) void {
    const w = self.window();
    defer self.forget();
    const old = self.sources.items[0];
    const new = self.sources.items[1];
    if (self.openedSource() == 1) return w.comparing.start(old, self.passwordOf(0));
    const new_win = if (w.doc != null) w.tabs.newWindow() orelse return w.showToast(tr("Couldn't open the PDF")) else null;
    const target = new_win orelse w;
    target.comparing.expect(old, self.passwordOf(0), new);
    target.tab.session.openUnlocked(new, self.passwordOf(1));
    if (new_win) |nw| nw.reveal();
}

/// Write the report of comparing `old` with `new`, the open document
pub fn saveComparisonReport(self: *Tools, old: [:0]const u8, old_password: ?[:0]const u8, new: [:0]const u8, new_password: ?[:0]const u8) void {
    if (!self.ready() or !self.setSources(&.{ old, new })) return self.forget();
    if (old_password) |pw| self.passwords.items[0].set(pw);
    if (new_password) |pw| self.passwords.items[1].set(pw);
    self.from_doc = true;
    self.pending = .{ .compare = compareLabels() };
    self.askCompareDest();
}

fn askCompareDest(self: *Tools) void {
    self.askPdfDest(tr("Save Comparison"), "compared", false);
}

pub fn compareErrorMessage(err: anyerror) ?[*:0]const u8 {
    return switch (err) {
        error.OpenFailed => tr("Couldn't open the PDF"),
        error.NoText => tr("One of the PDFs has no text to compare. Recognize Text first."),
        error.TooDifferent => tr("These PDFs are too different to compare"),
        else => null,
    };
}

pub fn compareLabels() Document.Files.CompareLabels {
    return .{
        // Translators: %s is words quoted from the document
        .deleted = std.mem.span(tr("Deleted: \"%s\"")),
        // Translators: %s is words quoted from the document
        .inserted = std.mem.span(tr("Inserted: \"%s\"")),
        // Translators: the old words, then the new
        .replaced = std.mem.span(tr("Replaced \"%s\" with \"%s\"")),
        // Translators: the old page's number, then the new one's
        .page_pair = std.mem.span(tr("Page %d → %d")),
        // Translators: a page of the old version, missing from the new
        .page_removed = std.mem.span(tr("Page %d (removed)")),
        // Translators: a page of the new version, not in the old
        .page_added = std.mem.span(tr("Page %d (added)")),
        // Translators: the comparison's title; the old file's name, then the new one's
        .title = std.mem.span(tr("Comparison of %s and %s")),
    };
}

// ---- Export ----

/// Write the open document's pages in another format as shown, unsaved changes included,
/// else the documents selected on the start page
pub fn exportDocuments(self: *Tools) void {
    if (self.window().doc != null) return self.showExport(null);
    if (!self.useSelected(false)) return;
    var own: ?tools.convert.Format = null;
    var page_count: usize = 1;
    // Pages to pick from, and the format kept, as for an open document
    if (self.sources.items.len == 1) if (Document.Files.newContext(self.window().io)) |ctx| {
        defer Document.freeContext(ctx);
        if (Document.Files.inspect(ctx, self.sources.items[0])) |info| {
            if (info.is_pdf) own = .pdf;
            if (info.page_count) |n| if (n > 0) {
                page_count = n;
            };
        }
    };
    self.pending = .{ .export_files = .{ .opts = .{}, .page_count = page_count } };
    tools.convert.show(self.window().allocator, self.parent(), own, page_count, null, Tools, self, onExportFilesChosen);
}

fn onExportFilesChosen(self: *Tools, opts: tools.convert.Options) void {
    if (self.pending != .export_files) return;
    self.pending.export_files.opts = opts;
    var name_buf: [256]u8 = undefined;
    const name = std.fmt.bufPrintSentinel(&name_buf, "{s}.{s}", .{ stem(self.sources.items[0]), opts.format.extension() }, 0) catch "document";
    self.askDest(tr("Export"), opts.format.perPage() or self.sources.items.len > 1, name);
}

/// Extract Pages: export `pages` (0-based, in order) of the open document, as PDF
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
    if (opts.format.perPage())
        return dialogs.showFolderDialog(self.parentWindow(), null, Tools, self, onExportFolder);
    var name_buf: [256]u8 = undefined;
    const doc = w.doc orelse return;
    const doc_stem = stem(w.tab.session.path);
    // Copied PDF pages are named apart, as the open file can't be overwritten
    if (opts.format == .pdf and doc.isPdf()) {
        const pages = self.exportPages(doc) orelse return;
        defer w.allocator.free(pages);
        const name = if (pages.len == 1)
            std.fmt.bufPrintSentinel(&name_buf, "{s} (page {d}).pdf", .{ doc_stem, pages[0] + 1 }, 0) catch "page.pdf"
        else
            std.fmt.bufPrintSentinel(&name_buf, "{s} (pages).pdf", .{doc_stem}, 0) catch "pages.pdf";
        return dialogs.showSaveDialog(self.parentWindow(), dialogs.fileDialog(tr("Export"), .pdf), name.ptr, Tools, self, onExtractFile);
    }
    const name = std.fmt.bufPrintSentinel(&name_buf, "{s}.{s}", .{ doc_stem, opts.format.extension() }, 0) catch "document";
    dialogs.showSaveDialog(self.parentWindow(), dialogs.fileDialog(tr("Export"), tools.convert.files(opts.format)), name.ptr, Tools, self, onExportFile);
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
    const path = self.window().tab.session.path orelse return false;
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
    var done_buf: [300]u8 = undefined;
    const done = i18n.print(&done_buf, tr("Exported %s"), .{ui.basename(dest).ptr});
    self.exporting.start(doc, pages, dest, self.convert.conversion(), true, done);
}

fn onExportFolder(self: *Tools, folder: [:0]const u8) void {
    const w = self.window();
    const doc = w.doc orelse return;
    var path_buf: [4096]u8 = undefined;
    const format = self.convert.format;
    const path = format.pagePath(&path_buf, folder, stem(w.tab.session.path), doc.pageCount()) catch {
        std.log.warn("export path too long in {s}", .{folder});
        w.showToast(tr("Couldn't export"));
        return;
    };
    const pages = self.exportPages(doc) orelse return;
    var done_buf: [300]u8 = undefined;
    const n = pages.len;
    const done = i18n.print(&done_buf, i18n.trn("Exported %d image to %s", "Exported %d images to %s", n), .{ @as(c_int, @intCast(n)), ui.basename(folder).ptr });
    self.exporting.start(doc, pages, path, self.convert.conversion(), false, done);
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
    const ctx = Document.Files.newContext(w.io) orelse return error.OutOfMemory;
    errdefer Document.freeContext(ctx);
    const job = try a.create(Job);
    errdefer a.destroy(job);
    const dest_copy = try a.dupeSentinel(u8, dest, 0);
    errdefer a.free(dest_copy);
    // Taken from the sources kept while choosing
    const sources = try self.sources.toOwnedSlice(a);
    errdefer self.sources = .fromOwnedSlice(sources);
    const passwords = try self.passwords.toOwnedSlice(a);
    errdefer self.passwords = .fromOwnedSlice(passwords);
    if (self.owner.len > 0) passwords[0] = self.owner;

    const n = sources.len;
    const n_c: c_int = @intCast(n);
    var title_buf: [128]u8 = undefined;
    const title: [*:0]const u8 = switch (task) {
        .rewrite => |rw| if (n == 1)
            tr(rw.kind.texts().progress)
        else
            i18n.print(&title_buf, rw.kind.texts().progress_many.tr(n), .{n_c}),
        .merge => tr("Merging PDFs…"),
        .split => tr("Splitting PDF…"),
        .compare => tr("Comparing PDFs…"),
        .recognize => if (n == 1)
            tr("Recognizing text…")
        else
            i18n.print(&title_buf, i18n.trn("Recognizing text in %d PDF…", "Recognizing text in %d PDFs…", n), .{n_c}),
        .remove_recognized => if (n == 1)
            tr("Removing recognized text…")
        else
            i18n.print(&title_buf, i18n.trn("Removing recognized text from %d PDF…", "Removing recognized text from %d PDFs…", n), .{n_c}),
        .sign => if (n == 1)
            tr("Signing…")
        else
            i18n.print(&title_buf, i18n.trn("Signing %d PDF…", "Signing %d PDFs…", n), .{n_c}),
        .export_files => if (n == 1)
            tr("Exporting…")
        else
            i18n.print(&title_buf, i18n.trn("Exporting %d document…", "Exporting %d documents…", n), .{n_c}),
    };

    job.* = .{
        .owner = self,
        .allocator = a,
        .io = w.io,
        .stop = .init(w.io),
        .ctx = ctx,
        .task = task,
        .sources = sources,
        .dest = dest_copy,
        .passwords = passwords,
        .before = if (n == 1) ui.fileSize(w.io, sources[0]) else null,
    };
    job.future = try w.io.concurrent(Job.run, .{job});
    self.job = job;
    // Now the job's, freed as it ends
    self.pending = .merge;
    w.syncToolActions();
    const recognizing = task == .recognize;
    w.progress.show(job, title, if (task.cancelable()) &onStopJob else null);
    self.job_done = null;
    if (recognizing and n > 1) self.job_timer = c.g_timeout_add(300, &onJobTick, self);
    // Not reloading the open file as it is written over
    if (self.from_doc) w.tab.session.watch(null);
}

/// Wait for any task, without opening what it wrote
pub fn deinit(self: *Tools) void {
    if (self.job) |job| {
        job.cancel.store(true, .monotonic);
        _ = job.stop.set();
        job.future.cancel(job.io);
        const idle = job.idle.load(.acquire);
        if (idle != 0) _ = c.g_source_remove(idle);
        self.endJob(job);
    }
    self.forget();
    self.sources.deinit(self.window().allocator);
    self.passwords.deinit(self.window().allocator);
}

fn endJob(self: *Tools, job: *Job) void {
    const a = job.allocator;
    self.job = null;
    if (self.job_timer != 0) _ = c.g_source_remove(self.job_timer);
    self.job_timer = 0;
    self.job_done = null;
    self.window().progress.hide(job);
    Document.freeContext(job.ctx);
    job.task.deinit();
    for (job.passwords) |*s| s.clear();
    a.free(job.passwords);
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
    job.future.await(job.io);
    defer w.syncToolActions();
    defer self.endJob(job);

    // Written from the open file: watched again, and reopened as a copy of it
    const session = &w.tab.session;
    if (self.from_doc) session.watch(session.path);
    const same = self.from_doc and if (session.path) |p| std.mem.eql(u8, p, job.sources[0]) else false;

    // Said when stopped
    if (job.canceled()) return;
    if (job.succeeded == 0 and job.skipped == 0) {
        if (job.reason()) |r| std.log.warn("task failed: {s}", .{r});
        if (job.task == .compare) {
            if (job.compare_err) |err| if (compareErrorMessage(err)) |msg| return w.showToast(msg);
        } else if (job.task == .sign) {
            if (job.sign_err) |err| switch (err) {
                error.Revoked => return w.showToast(tr("The certificate was revoked by its issuer, so it can't sign")),
                error.WouldBreakSignatures => return w.showToast(tr("This document can only be saved whole, which would break its signatures")),
                else => {},
            };
        }
        return w.showToast(tr("Couldn't write the file"));
    }
    var buf: [512]u8 = undefined;
    const name = ui.basename(job.dest).ptr;
    const n = job.sources.len;
    const n_c: c_int = @intCast(n);
    const ok_c: c_int = @intCast(job.succeeded);
    switch (job.task) {
        .rewrite => |rw| {
            if (n > 1) return toastWritten(w, job, if (job.failed > 0)
                i18n.print(&buf, rw.kind.texts().done_some.tr(n), .{ ok_c, n_c })
            else
                i18n.print(&buf, rw.kind.texts().done_all.tr(job.succeeded), .{ ok_c, name }), .folder);
            // Reopen with the new password, copied as opening may forget it, or the
            // file's (kept by the rewrite)
            if (same) switch (rw.kind) {
                .protect => {
                    var new = self.secrets.user;
                    defer new.clear();
                    session.openUnlocked(job.dest, new.nonEmpty());
                },
                .unprotect => session.openUnlocked(job.dest, null),
                else => session.openCopy(job.dest),
            };
            // Reopened here, else a copy to open
            const opened: ?Window.Written = if (same) null else .document;
            if (rw.kind == .compress) return toastWritten(w, job, compressedSizes(&buf, job.before, ui.fileSize(w.io, job.dest)), opened);
            toastWritten(w, job, tr(rw.kind.texts().done), opened);
        },
        .merge => toastWritten(w, job, i18n.print(&buf, i18n.trn("Merged %d PDF into %s", "Merged %d PDFs into %s", job.succeeded), .{ ok_c, name }), .document),
        .split => |sp| if (sp.opts.mode == .range)
            toastWritten(w, job, i18n.print(&buf, tr("Saved %s"), .{name}), .document)
        else
            toastWritten(w, job, i18n.print(&buf, i18n.trn("Created %d PDF in %s", "Created %d PDFs in %s", job.succeeded), .{ ok_c, name }), .folder),
        .compare => {
            if (w.comparing.active()) return w.showToast(i18n.print(&buf, tr("Saved %s"), .{name}));
            if (job.compare_summary.identical()) {
                const names = .{ ui.basename(job.sources[0]).ptr, ui.basename(job.sources[1]).ptr };
                // Translators: the old file's name, then the new one's
                const body = i18n.print(&buf, tr("The text of “%s” and “%s” is the same. No report was saved."), names);
                return dialogs.showMessage(self.parent(), tr("No Differences"), body.ptr);
            }
            const new_win = if (w.doc != null) w.tabs.newWindow() else null;
            const target = new_win orelse w;
            target.tab.session.open(job.dest);
            if (new_win) |nw| nw.reveal();
            const total = job.compare_summary.totalChanges();
            if (total == 0) {
                // Pages added or removed without text
                target.showToast(tr("No differences in the text"));
            } else {
                target.showToast(i18n.print(&buf, i18n.trn("Found %d change", "Found %d changes", total), .{@as(c_int, @intCast(total))}));
            }
        },
        .recognize => toastWritten(w, job, if (job.failed > 0)
            i18n.print(&buf, i18n.trn("Recognized text in %d of %d PDF", "Recognized text in %d of %d PDFs", n), .{ ok_c, n_c })
        else if (n == 1)
            i18n.print(&buf, tr("Saved %s"), .{name})
        else
            i18n.print(&buf, i18n.trn("Recognized text in %d PDF in %s", "Recognized text in %d PDFs in %s", job.succeeded), .{ ok_c, name }), copies(n)),
        .remove_recognized => toastWritten(w, job, if (job.failed > 0)
            i18n.print(&buf, i18n.trn("Removed recognized text from %d of %d PDF", "Removed recognized text from %d of %d PDFs", n), .{ ok_c, n_c })
        else if (n == 1)
            i18n.print(&buf, tr("Saved %s"), .{name})
        else
            i18n.print(&buf, i18n.trn("Removed recognized text from %d PDF in %s", "Removed recognized text from %d PDFs in %s", job.succeeded), .{ ok_c, name }), copies(n)),
        .sign => {
            if (job.unstamped > 0) w.showToast(signature_status.unstamped());
            if (job.unrevoked > 0) w.showToast(signature_status.unrevoked());
            if (job.skipped > 0) {
                const skipped_c: c_int = @intCast(job.skipped);
                w.showToast(i18n.print(&buf, i18n.trn("Skipped %d PDF signed with this certificate already", "Skipped %d PDFs signed with this certificate already", job.skipped), .{skipped_c}));
            }
            if (job.failed > 0) return w.showToast(i18n.print(&buf, i18n.trn("Signed %d of %d PDF", "Signed %d of %d PDFs", n), .{ ok_c, n_c }));
            if (n > 1) return if (job.succeeded > 0) toastWritten(w, job, i18n.print(&buf, i18n.trn("Signed %d PDF in %s", "Signed %d PDFs in %s", job.succeeded), .{ ok_c, name }), .folder);
            // The copy's signed state, as signing in the document does
            if (!same) return toastWritten(w, job, i18n.print(&buf, tr("Signed %s"), .{name}), .document);
            session.openCopy(job.dest);
            w.showToast(tr("Document signed"));
        },
        .export_files => |ex| if (n == 1 and !ex.opts.format.perPage())
            toastWritten(w, job, i18n.print(&buf, tr("Exported %s"), .{name}), .file)
        else
            toastWritten(w, job, if (job.failed > 0)
                i18n.print(&buf, i18n.trn("Exported %d of %d document", "Exported %d of %d documents", n), .{ ok_c, n_c })
            else if (n == 1)
                i18n.print(&buf, tr("Exported images to %s"), .{name})
            else
                i18n.print(&buf, i18n.trn("Exported %d document to %s", "Exported %d documents to %s", job.succeeded), .{ ok_c, name }), .folder),
    }
}

/// `msg`, with a button to open what `job` wrote as `what` says, if anything was, and
/// unless null: already open
fn toastWritten(w: *Window, job: *const Job, msg: [*:0]const u8, what: ?Window.Written) void {
    const kind = what orelse return w.showToast(msg);
    if (job.succeeded == 0) return w.showToast(msg);
    w.showWrittenToast(msg, job.dest, kind);
}

/// A copy of one PDF is opened, of several their folder
fn copies(n: usize) Window.Written {
    return if (n > 1) .folder else .document;
}

/// How much compression shrank the file
fn compressedSizes(buf: []u8, before: ?u64, after_size: ?u64) [*:0]const u8 {
    const after = after_size orelse return tr("Compressed PDF");
    const after_text = c.g_format_size(after);
    defer c.g_free(after_text);
    const b = before orelse 0;
    if (after < b) {
        const before_text = c.g_format_size(b);
        defer c.g_free(before_text);
        const pct: c_int = @intCast(100 - after * 100 / b);
        // Translators: the sizes before and after, then how much smaller in percent
        return i18n.print(buf, tr("Compressed from %s to %s, %d%% smaller"), .{ before_text, after_text, pct }).ptr;
    } else if (b > 0)
        return tr("Couldn't make it smaller")
    else
        return i18n.print(buf, tr("Compressed to %s"), .{after_text}).ptr;
}
