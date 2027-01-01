//! Tools menu orchestration: option dialogs and source selection, delegating async execution to `Runner`.
const Tools = @This();

const std = @import("std");
const c = @import("c");

const Document = @import("core").Document;
pub const Export = @import("Tools/Export.zig");
const Job = @import("Tools/Job.zig");
const Runner = @import("Tools/Runner.zig");
const Window = @import("../Window.zig");
const dialogs = @import("../dialogs.zig");
const tools = @import("../tools.zig");
const recognize = @import("../recognize.zig");
const SignWithCertificate = @import("../signatures/SignWithCertificate.zig");
const watermarks = @import("../watermarks.zig");
const ui = @import("../ui.zig");
const i18n = @import("../i18n.zig");
const tr = i18n.tr;
const mark = i18n.mark;
const markn = i18n.markn;
const cast = ui.cast;

/// PDF rewrite operation offered by the Tools menu.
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

    pub const Texts = struct {
        suffix: []const u8,
        progress: [:0]const u8,
        done: [:0]const u8,
        progress_many: i18n.Plural,
        done_some: i18n.Plural,
        done_all: i18n.Plural,
        title: [:0]const u8,
    };

    pub fn texts(kind: Kind) Texts {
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

pending: Job.Task = .merge,
secrets: tools.password.Options = .{},
sources: std.ArrayList([:0]u8) = .empty,
from_doc: bool = false,
passwords: std.ArrayList(tools.password.Secret) = .empty,
owner: tools.password.Secret = .{},
convert: tools.convert.Options = .{},
exporting: Export = .{},
export_page: usize = 0,
runner: Runner = .{},

pub const ocr_suffix = "ocr";
pub const no_ocr_suffix = "no-ocr";
pub const signed_suffix = "signed";

pub fn window(self: *Tools) *Window {
    return @alignCast(@fieldParentPtr("tools", self));
}

pub fn parent(self: *Tools) *c.GtkWidget {
    return cast(*c.GtkWidget, self.window().window);
}

pub fn parentWindow(self: *Tools) *c.GtkWindow {
    return cast(*c.GtkWindow, self.window().window);
}

/// True while a background file-rewriting job is running.
pub fn running(self: *const Tools) bool {
    return self.runner.running();
}

/// Cancel any running job and free staged source paths, passwords, and pending options.
pub fn deinit(self: *Tools) void {
    self.runner.deinit();
    self.forget();
    self.sources.deinit(self.window().allocator);
    self.passwords.deinit(self.window().allocator);
}

fn ready(self: *Tools) bool {
    if (self.running()) return false;
    self.forget();
    return true;
}

/// Clear staged sources, secrets, and pending tool options.
pub fn forget(self: *Tools) void {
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

fn setSources(self: *Tools, paths: []const [:0]const u8) bool {
    const a = self.window().allocator;
    // Pre-size precisely so reallocations cannot leave stale password bytes in freed memory.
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

pub fn stem(path: ?[]const u8) []const u8 {
    return std.Io.Dir.path.stem(path orelse "document");
}

fn dirty(self: *Tools) bool {
    return self.from_doc and self.window().tab.session.dirty;
}

/// Save the open document first if it is staged as a tool source and has unsaved edits.
pub fn saveFirst(self: *Tools) bool {
    if (!self.dirty()) return true;
    const session = &self.window().tab.session;
    session.save();
    return !session.dirty;
}

/// Run rewrite tool `kind` on the open PDF or start-page selection.
pub fn rewrite(self: *Tools, kind: Kind) void {
    const w = self.window();
    if (w.doc) |doc| {
        if (kind == .unprotect and !doc.isEncrypted()) return;
        if (!self.useDocument()) return;
    } else if (!self.useSelected(true)) return;
    self.pending = .{ .rewrite = .{ .kind = kind, .opts = .{} } };
    self.runner.unlockSources(showRewrite);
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

fn onMarksChosen(self: *Tools, opts: watermarks.Options) void {
    defer opts.deinit(self.window().allocator);
    if (opts.paths.len > 0 and !self.setSources(opts.paths)) return self.forget();
    var marks: Document.Files.Marks = .{
        .mark = opts.mark,
        .bates = if (opts.kind == .bates) .{ .start = opts.start, .digits = opts.digits } else null,
    };
    marks.setText(opts.text);
    if (self.pending != .rewrite) return;
    self.pending.rewrite.opts = .{ .marks = marks };
    self.runner.unlockSources(askRewriteDest);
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

fn rewriteTo(self: *Tools, opts: Document.Files.RewriteOptions) void {
    if (self.pending != .rewrite) return;
    self.pending.rewrite.opts = opts;
    self.askRewriteDest();
}

fn askRewriteDest(self: *Tools) void {
    if (self.pending != .rewrite) return;
    const kind = self.pending.rewrite.kind;
    self.runner.askPdfDest(kind.title(), kind.suffix(), self.sources.items.len > 1);
}

/// Run OCR over the selected start-page PDF files, writing searchable copies.
pub fn recognizeFiles(self: *Tools) void {
    if (!self.useSelected(true)) return;
    self.runner.unlockSources(showRecognize);
}

fn showRecognize(self: *Tools) void {
    recognize.show(self.window().allocator, self.parent(), null, Tools, self, onRecognizeChosen);
}

fn onRecognizeChosen(self: *Tools, opts: recognize.Options) void {
    if (self.sources.items.len == 0) return self.forget();
    self.pending = .{ .recognize = opts };
    self.runner.askPdfDest(tr("Save Searchable PDF"), ocr_suffix, self.sources.items.len > 1);
}

/// Strip OCR text layers from the selected start-page PDF files, writing copies.
pub fn removeRecognizedFiles(self: *Tools) void {
    if (!self.useSelected(true)) return;
    self.pending = .remove_recognized;
    self.runner.unlockSources(askRemoveRecognizedDest);
}

fn askRemoveRecognizedDest(self: *Tools) void {
    self.runner.askPdfDest(tr("Save PDF Without Recognized Text"), no_ocr_suffix, self.sources.items.len > 1);
}

/// Sign the open PDF or start-page PDF selection with a certificate.
pub fn sign(self: *Tools) void {
    const w = self.window();
    if (w.doc) |doc| {
        if (!doc.isPdf() or !self.useDocument()) return;
    } else if (!self.useSelected(true)) return;
    self.runner.unlockSources(showSign);
}

fn showSign(self: *Tools) void {
    SignWithCertificate.showBatch(self.window(), self.sources.items.len);
}

/// Receive certificate choice from `SignWithCertificate` (takes ownership of `batch`).
pub fn signChosen(self: *Tools, batch: SignWithCertificate.Chosen) void {
    if (self.sources.items.len == 0 or self.running()) {
        batch.deinit();
        return;
    }
    self.pending = .{ .sign = batch };
    self.runner.askPdfDest(tr("Save Signed Copy"), signed_suffix, self.sources.items.len > 1);
}

/// Open the Merge PDFs dialog prefilled from the open PDF or start-page selection.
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
    self.runner.unlockSources(askMergeDest);
}

fn askMergeDest(self: *Tools) void {
    self.runner.askDest(tr("Save Merged PDF"), false, "merged.pdf");
}

/// Open the Split PDF dialog for the open PDF or single selected PDF.
pub fn split(self: *Tools) void {
    const w = self.window();
    if (w.doc) |doc| {
        if (doc.isPdf() and self.useDocument()) self.showSplit();
        return;
    }
    var paths = w.start_page.selectedPaths(w.allocator, true);
    defer paths.deinit(w.allocator);
    if (paths.items.len == 1 and self.ready() and self.setSources(paths.items)) self.runner.unlockSources(showSplit);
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
    self.runner.askPdfDest(tr("Save Extracted Pages"), "pages", opts.mode != .range);
}

/// Open the Compare PDFs dialog prefilled from the open PDF or start-page selection.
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
    self.pending = .{ .compare = .{ .labels = compareLabels(), .mode = opts.mode } };
    if (self.openedSource()) |i| {
        if (i == 1) self.window().comparing.stop();
        if (!self.saveFirst()) return self.forget();
    }
    self.runner.unlockSources(review);
}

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

fn review(self: *Tools) void {
    const w = self.window();
    defer self.forget();
    if (self.pending != .compare) return;
    const mode = self.pending.compare.mode;
    const old = self.sources.items[0];
    const new = self.sources.items[1];
    if (self.openedSource() == 1) return w.comparing.start(old, self.passwordOf(0), mode);
    const new_win = if (w.doc != null) w.tabs.newWindow() orelse return w.showToast(tr("Couldn't open the PDF")) else null;
    const target = new_win orelse w;
    target.comparing.expect(old, self.passwordOf(0), new, mode);
    target.tab.session.openUnlocked(new, self.passwordOf(1));
    if (new_win) |nw| nw.reveal();
}

/// Prompt for a destination and write a PDF comparison report between `old` and `new`.
pub fn saveComparisonReport(self: *Tools, old: [:0]const u8, old_password: ?[:0]const u8, new: [:0]const u8, new_password: ?[:0]const u8, mode: Document.Files.CompareMode) void {
    if (!self.ready() or !self.setSources(&.{ old, new })) return self.forget();
    if (old_password) |pw| self.passwords.items[0].set(pw);
    if (new_password) |pw| self.passwords.items[1].set(pw);
    self.from_doc = true;
    self.pending = .{ .compare = .{ .labels = compareLabels(), .mode = mode } };
    self.runner.askPdfDest(tr("Save Comparison"), "compared", false);
}

/// Localized user-facing message for a comparison failure, or null for generic fallback.
pub fn compareErrorMessage(err: anyerror) ?[*:0]const u8 {
    return switch (err) {
        error.OpenFailed => tr("Couldn't open the PDF"),
        error.NoText => tr("One of the PDFs has no text to compare. Try Visual comparison or Recognize Text first."),
        error.TooDifferent => tr("These PDFs are too different to compare"),
        else => null,
    };
}

/// Localized strings embedded in generated comparison reports.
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
        // Translators: %d is the 1-based page number
        .visual_added = std.mem.span(tr("Added area on page %d")),
        // Translators: %d is the 1-based page number
        .visual_removed = std.mem.span(tr("Removed area on page %d")),
        // Translators: %d is the 1-based page number
        .visual_changed = std.mem.span(tr("Visual change on page %d")),
    };
}

/// Open the Export dialog for the open document or start-page selection.
pub fn exportDocuments(self: *Tools) void {
    if (self.window().doc != null) return self.showExport(null);
    if (!self.useSelected(false)) return;
    var own: ?tools.convert.Format = null;
    var page_count: usize = 1;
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
    self.runner.askDest(tr("Export"), opts.format.perPage() or self.sources.items.len > 1, name);
}

/// Open Export prefilled to extract `pages` (0-based, ordered) of the open document as PDF.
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
