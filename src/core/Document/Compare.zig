//! Two versions of a PDF compared by their words: the changes, where they are in each,
//! and a report PDF of them, each old page beside its new one, deletions struck out,
//! insertions highlighted, each change bookmarked

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const mc = @import("mupdf_c");
const mupdf = @import("../mupdf.zig");
const diff = @import("../diff.zig");
const Document = @import("../Document.zig");
const Edit = @import("Edit.zig");
const Files = @import("Files.zig");
const Write = @import("Write.zig");
const geometry = @import("../geometry.zig");

const Context = mc.fz_context;
const Pdf = mc.pdf_document;

pub const Summary = struct {
    inserted: usize = 0,
    deleted: usize = 0,
    replaced: usize = 0,
    pages_added: usize = 0,
    pages_removed: usize = 0,

    pub fn totalChanges(self: Summary) usize {
        return self.inserted + self.deleted + self.replaced;
    }

    /// Same words on pages that pair up: no report is written
    pub fn identical(self: Summary) bool {
        return self.totalChanges() == 0 and self.pages_added == 0 and self.pages_removed == 0;
    }
};

/// Texts of the bookmarks, notes and title, translated: printf formats taking `%s` and
/// `%d`, or `%1$s` and the like to reorder
pub const Labels = struct {
    /// The deleted words
    deleted: []const u8 = "Deleted: \"%s\"",
    /// The inserted words
    inserted: []const u8 = "Inserted: \"%s\"",
    /// The old words, then the new
    replaced: []const u8 = "Replaced \"%s\" with \"%s\"",
    /// The old page's number, then the new one's
    page_pair: []const u8 = "Page %d → %d",
    page_removed: []const u8 = "Page %d (removed)",
    page_added: []const u8 = "Page %d (added)",
    /// The old file's name, then the new one's
    title: []const u8 = "Comparison of %s and %s",
};

pub const Error = error{
    OpenFailed,
    NoText,
    TooDifferent,
    Canceled,
    CompareFailed,
    NameTooLong,
    OutOfMemory,
};

/// Compare `old` with `new` into a report at `dest_path_z`, written beside it first,
/// unless they're identical. On any thread, with its own `ctx`.
pub fn compare(
    io: Io,
    ctx: *mupdf.Ctx,
    old: Files.Source,
    new: Files.Source,
    dest_path_z: [:0]const u8,
    labels: Labels,
    cancel: diff.Cancel,
) Error!Summary {
    var comparison = try analyze(std.heap.c_allocator, ctx, old, new, cancel);
    defer comparison.deinit();
    const summary = comparison.summary();
    if (!summary.identical()) try comparison.writeReport(io, ctx, old, new, dest_path_z, labels, cancel);
    return summary;
}

pub const Version = enum { old, new };

pub const Kind = enum { insert, delete, replace };

/// A place on a page, `y` points down from its top as shown
pub const Spot = struct { page: usize, y: f32 };

/// Words of a change on a page, one line of them; or a caret where the change would be
pub const Mark = struct { page: usize, rect: geometry.RectPt };

/// The same word in the old and new versions
const Anchor = [2]Spot;

/// Two versions' words and what changed between them
pub const Comparison = struct {
    allocator: Allocator,
    words: [2]WordList,
    changes: []Change,
    sheets: []diff.Sheet,
    /// One per line of unchanged words, in order on both sides
    anchors: []Anchor,

    pub fn deinit(self: *Comparison) void {
        for (&self.words) |*w| w.deinit(self.allocator);
        self.allocator.free(self.changes);
        self.allocator.free(self.sheets);
        self.allocator.free(self.anchors);
    }

    pub fn summary(self: *const Comparison) Summary {
        return summarize(self.changes, self.sheets);
    }

    pub fn count(self: *const Comparison) usize {
        return self.changes.len;
    }

    pub fn kind(self: *const Comparison, i: usize) Kind {
        return self.changes[i].kind();
    }

    pub fn pageCount(self: *const Comparison, version: Version) usize {
        return self.words[@intFromEnum(version)].page_count;
    }

    /// Change `i` in words, as the report labels it; caller frees
    pub fn label(self: *const Comparison, allocator: Allocator, labels: Labels, i: usize) Allocator.Error![:0]u8 {
        return formatChangeLabel(allocator, labels, self.changes[i], &self.words[0], &self.words[1]);
    }

    /// Change `i` by its words, to know it again in a later comparison
    pub fn key(self: *const Comparison, i: usize) u64 {
        var h: std.hash.Wyhash = .init(0);
        for (&self.words, [2]WordRange{ self.changes[i].old, self.changes[i].new }) |*list, range| {
            for (range.start..range.start + range.len) |w| {
                h.update(list.wordText(w));
                h.update(&.{0});
            }
            h.update(&.{0xFF});
        }
        return h.final();
    }

    /// The words of change `i` in `version`, a rect per line, appended to `out`
    pub fn marks(self: *const Comparison, allocator: Allocator, version: Version, i: usize, out: *std.ArrayList(Mark)) Allocator.Error!void {
        const list = &self.words[@intFromEnum(version)];
        const range = self.wordsOf(version, i);
        const first = out.items.len;
        for (range.start..range.start + range.len) |w| {
            const page = list.pages.items[w];
            for (list.wordRects(w)) |r| {
                if (out.items.len > first) {
                    const prev = &out.items[out.items.len - 1];
                    if (prev.page == page and continuesLine(fzRect(prev.rect), r)) {
                        prev.rect = rectPt(mc.fz_union_rect(fzRect(prev.rect), r));
                        continue;
                    }
                }
                try out.append(allocator, .{ .page = page, .rect = rectPt(r) });
            }
        }
    }

    /// Where change `i` would be in `version`, when it has no words there
    pub fn caret(self: *const Comparison, version: Version, i: usize) ?Mark {
        const list = &self.words[@intFromEnum(version)];
        const range = self.wordsOf(version, i);
        if (range.len > 0 or list.words.items.len == 0) return null;
        const before = range.start == list.words.items.len;
        const w = if (before) range.start - 1 else range.start;
        const rects = list.wordRects(w);
        const r = if (before) rects[rects.len - 1] else rects[0];
        const x = if (before) r.x1 else r.x0;
        return .{ .page = list.pages.items[w], .rect = .{ .x0 = x - 1, .y0 = r.y0, .x1 = x + 1, .y1 = r.y1 } };
    }

    /// Where change `i` starts in `version`: its first word, or its caret
    pub fn spot(self: *const Comparison, version: Version, i: usize) ?Spot {
        const list = &self.words[@intFromEnum(version)];
        const range = self.wordsOf(version, i);
        if (range.len == 0) {
            const m = self.caret(version, i) orelse return null;
            return .{ .page = m.page, .y = m.rect.y0 };
        }
        return .{ .page = list.pages.items[range.start], .y = list.wordRects(range.start)[0].y0 };
    }

    fn wordsOf(self: *const Comparison, version: Version, i: usize) WordRange {
        return switch (version) {
            .old => self.changes[i].old,
            .new => self.changes[i].new,
        };
    }

    /// The place in the other version level with `at` in `from`, by the unchanged words
    /// around it
    pub fn follow(self: *const Comparison, from: Version, at: Spot) ?Spot {
        const anchors = self.anchors;
        if (anchors.len == 0) return null;
        const f = @intFromEnum(from);
        const o = 1 - f;
        const tops = [2][]const f32{ self.words[0].page_tops.items, self.words[1].page_tops.items };
        const down = along(tops[f], at);
        const Ctx = struct {
            tops: []const f32,
            f: usize,
            down: f32,
            fn notAfter(ctx: @This(), a: Anchor) bool {
                return along(ctx.tops, a[ctx.f]) <= ctx.down;
            }
        };
        const n = std.sort.partitionPoint(Anchor, anchors, Ctx{ .tops = tops[f], .f = f, .down = down }, Ctx.notAfter);
        // Between two anchors, as far from each on the other side; before the first or
        // past the last, as far from it
        const to = if (n == 0)
            along(tops[o], anchors[0][o]) - (along(tops[f], anchors[0][f]) - down)
        else if (n == anchors.len)
            along(tops[o], anchors[n - 1][o]) + (down - along(tops[f], anchors[n - 1][f]))
        else blk: {
            const a = anchors[n - 1];
            const b = anchors[n];
            const a_f = along(tops[f], a[f]);
            const t = (down - a_f) / (along(tops[f], b[f]) - a_f);
            const a_o = along(tops[o], a[o]);
            break :blk a_o + t * (along(tops[o], b[o]) - a_o);
        };
        return spotAlong(tops[o], to);
    }

    /// A report of the comparison at `dest_path_z`, written beside it first
    pub fn writeReport(self: *const Comparison, io: Io, ctx: *mupdf.Ctx, old: Files.Source, new: Files.Source, dest_path_z: [:0]const u8, labels: Labels, cancel: diff.Cancel) Error!void {
        const allocator = self.allocator;
        const fz = mupdf.context(ctx);
        var beside: Files.Beside = try .init(dest_path_z);
        errdefer beside.abandon(io);
        var sides: [2]ReportSide = undefined;
        var opened: usize = 0;
        defer for (sides[0..opened]) |s| {
            mc.pdf_drop_document(fz, s.doc);
            allocator.free(s.sheet);
            allocator.free(s.place);
        };
        for (&sides, [2]Files.Source{ old, new }, &self.words, 0..) |*s, file, *list, i| {
            const doc = Write.openUnlocked(fz, file.path.ptr, Files.cPassword(file.password)) catch return error.OpenFailed;
            s.* = .{
                .doc = doc,
                .words = list,
                .annot_type = if (i == 0) mc.PDF_ANNOT_STRIKE_OUT else mc.PDF_ANNOT_HIGHLIGHT,
                .rgb = if (i == 0) .{ 0.85, 0.15, 0.15 } else .{ 0.35, 0.85, 0.45 },
            };
            opened += 1;
            s.sheet = try allocator.alloc(usize, list.page_count);
            s.place = try allocator.alloc(Write.Placement, list.page_count);
        }
        const title = try formatTemplate(allocator, labels.title, &.{ .{ .str = Io.Dir.path.basename(old.path) }, .{ .str = Io.Dir.path.basename(new.path) } });
        defer allocator.free(title);
        writeSheets(allocator, fz, &sides, self.changes, self.sheets, labels, title, beside.path(), cancel) catch |e| return switch (e) {
            error.MuPdf => error.CompareFailed,
            error.Canceled, error.OutOfMemory => |other| other,
        };
        beside.commit(io, dest_path_z) catch return error.CompareFailed;
    }
};

fn fzRect(r: geometry.RectPt) mc.fz_rect {
    return .{ .x0 = r.x0, .y0 = r.y0, .x1 = r.x1, .y1 = r.y1 };
}

fn rectPt(r: mc.fz_rect) geometry.RectPt {
    return .{ .x0 = r.x0, .y0 = r.y0, .x1 = r.x1, .y1 = r.y1 };
}

/// Compare the words of `old` and `new`. On any thread, with its own `ctx`.
pub fn analyze(allocator: Allocator, ctx: *mupdf.Ctx, old: Files.Source, new: Files.Source, cancel: diff.Cancel) Error!Comparison {
    if (diff.isCanceled(cancel)) return error.Canceled;

    // The new version is read on another thread meanwhile
    const worker = mupdf.Ctx.clone(ctx);
    defer if (worker) |w| w.deinit();
    var reader: Reader = .{ .allocator = allocator, .ctx = worker orelse ctx, .file = new, .cancel = cancel };
    errdefer reader.words.deinit(allocator);
    const thread: ?std.Thread = if (worker != null) std.Thread.spawn(.{}, Reader.run, .{&reader}) catch null else null;
    var old_words: WordList = .{};
    errdefer old_words.deinit(allocator);
    const old_read = readWords(allocator, mupdf.context(ctx), old, &old_words, cancel);
    if (thread) |t| t.join() else reader.run();
    try old_read;
    if (reader.err) |e| return e;
    const new_words = &reader.words;

    if (old_words.words.items.len == 0 or new_words.words.items.len == 0) return error.NoText;
    const runs = try diff.diff(allocator, old_words.hashes.items, new_words.hashes.items, cancel);
    defer allocator.free(runs);
    const changes = try findChanges(allocator, runs);
    errdefer allocator.free(changes);
    const sheets = try diff.pairPages(allocator, runs, old_words.pages.items, new_words.pages.items, old_words.page_count, new_words.page_count);
    errdefer allocator.free(sheets);
    const anchors = try findAnchors(allocator, runs, &old_words, new_words);
    return .{ .allocator = allocator, .words = .{ old_words, new_words.* }, .changes = changes, .sheets = sheets, .anchors = anchors };
}

/// The first word of each line of unchanged words, kept only when it's further on in both
/// versions, so they go in order on both sides
fn findAnchors(allocator: Allocator, runs: []const diff.Run, old: *const WordList, new: *const WordList) Allocator.Error![]Anchor {
    var anchors: std.ArrayList(Anchor) = .empty;
    errdefer anchors.deinit(allocator);
    for (runs) |r| {
        if (r.op != .equal) continue;
        for (0..r.len) |k| {
            const at: Anchor = .{ wordSpot(old, r.a + k), wordSpot(new, r.b + k) };
            if (anchors.items.len > 0) {
                const last = anchors.items[anchors.items.len - 1];
                if (!further(last[0], at[0]) or !further(last[1], at[1])) continue;
            }
            try anchors.append(allocator, at);
        }
    }
    return anchors.toOwnedSlice(allocator);
}

/// How far down the whole document `spot` is, pages end to end
fn along(tops: []const f32, spot: Spot) f32 {
    return tops[@min(spot.page, tops.len - 1)] + spot.y;
}

/// The spot `down` points down the whole document, kept within it
fn spotAlong(tops: []const f32, down: f32) Spot {
    const end = tops[tops.len - 1];
    const d = std.math.clamp(down, 0, end);
    // The last page starting at or above `d`
    var page = std.sort.partitionPoint(f32, tops[0 .. tops.len - 1], d, struct {
        fn startsAbove(x: f32, top: f32) bool {
            return top <= x;
        }
    }.startsAbove);
    page -|= 1;
    return .{ .page = page, .y = d - tops[page] };
}

fn wordSpot(list: *const WordList, w: usize) Spot {
    return .{ .page = list.pages.items[w], .y = list.wordRects(w)[0].y0 };
}

/// On a later page, or a line or more further down
fn further(before: Spot, after: Spot) bool {
    return after.page > before.page or (after.page == before.page and after.y > before.y + 1);
}

/// Reads one version on a thread of its own
const Reader = struct {
    allocator: Allocator,
    ctx: *mupdf.Ctx,
    file: Files.Source,
    cancel: diff.Cancel,
    words: WordList = .{},
    err: ?Error = null,

    fn run(r: *Reader) void {
        readWords(r.allocator, mupdf.context(r.ctx), r.file, &r.words, r.cancel) catch |e| {
            r.err = e;
        };
    }
};

// ---- Words ----

const Word = struct {
    rect_start: u32,
    rect_len: u16,
    text_start: u32,
    text_len: u16,
};

/// A document's words in reading order, with where they show, one rect per line
const WordList = struct {
    words: std.ArrayList(Word) = .empty,
    hashes: std.ArrayList(u64) = .empty,
    /// Each word's page
    pages: std.ArrayList(u32) = .empty,
    rects: std.ArrayList(mc.fz_rect) = .empty,
    text: std.ArrayList(u8) = .empty,
    page_count: usize = 0,
    /// Where each page starts down the whole document, in points, and then its end
    page_tops: std.ArrayList(f32) = .empty,

    fn deinit(self: *WordList, allocator: Allocator) void {
        self.page_tops.deinit(allocator);
        self.words.deinit(allocator);
        self.hashes.deinit(allocator);
        self.pages.deinit(allocator);
        self.rects.deinit(allocator);
        self.text.deinit(allocator);
    }

    fn wordText(self: *const WordList, i: usize) []const u8 {
        const w = self.words.items[i];
        return self.text.items[w.text_start..][0..w.text_len];
    }

    fn wordRects(self: *const WordList, i: usize) []const mc.fz_rect {
        const w = self.words.items[i];
        return self.rects.items[w.rect_start..][0..w.rect_len];
    }

    /// A word being read, and its part on the current line
    const Open = struct {
        rect_start: usize,
        text_start: usize,
        hash: std.hash.Wyhash = .init(0),
        line: ?mc.fz_rect = null,

        fn extend(w: *Open, quad: mc.fz_quad) void {
            const r = mc.fz_rect_from_quad(quad);
            w.line = if (w.line) |l| mc.fz_union_rect(l, r) else r;
        }
    };

    fn addPage(self: *WordList, allocator: Allocator, stext: *mc.fz_stext_page, page: u32) Allocator.Error!void {
        var blocks: mupdf.Blocks = .init(stext);
        while (blocks.next()) |b| {
            if (b.type != mc.FZ_STEXT_BLOCK_TEXT) continue;
            var open: ?Open = null;
            var line = b.u.t.first_line;
            while (line) |l| : (line = l.*.next) {
                const joined = (l.*.flags & mc.FZ_STEXT_LINE_FLAGS_JOINED) != 0;
                var carried = false;
                var ch = l.*.first_char;
                while (ch) |c| : (ch = c.*.next) {
                    const cp = std.math.cast(u21, c.*.c) orelse continue;
                    const last = c.*.next == null;
                    // A soft hyphen, or one MuPDF joined the line at, carries the word over
                    if (cp == 0xAD or (joined and last and mc.fz_is_unicode_hyphen(c.*.c) != 0)) {
                        if (last) if (open) |*w| {
                            w.extend(c.*.quad);
                            carried = true;
                        };
                        continue;
                    }
                    if (mupdf.isBlank(cp)) {
                        try self.finish(allocator, &open, page);
                        continue;
                    }
                    if (open == null) open = .{ .rect_start = self.rects.items.len, .text_start = self.text.items.len };
                    const w = &open.?;
                    w.extend(c.*.quad);
                    const start = self.text.items.len;
                    try mupdf.appendRune(allocator, &self.text, c.*.c);
                    if (plainPunct(cp)) |p| w.hash.update(&.{p}) else w.hash.update(self.text.items[start..]);
                }
                if (open) |*w| {
                    if (w.line) |r| try self.rects.append(allocator, r);
                    w.line = null;
                    if (!carried) try self.finish(allocator, &open, page);
                }
            }
            try self.finish(allocator, &open, page);
        }
    }

    fn finish(self: *WordList, allocator: Allocator, open: *?Open, page: u32) Allocator.Error!void {
        var w = open.* orelse return;
        open.* = null;
        if (w.line) |r| try self.rects.append(allocator, r);
        const rect_len = self.rects.items.len - w.rect_start;
        const text_len = self.text.items.len - w.text_start;
        if (rect_len == 0 or text_len == 0) return;
        try self.words.append(allocator, .{
            .rect_start = @intCast(w.rect_start),
            .rect_len = @intCast(@min(rect_len, std.math.maxInt(u16))),
            .text_start = @intCast(w.text_start),
            .text_len = @intCast(@min(text_len, std.math.maxInt(u16))),
        });
        try self.hashes.append(allocator, w.hash.final());
        try self.pages.append(allocator, page);
    }
};

/// ASCII for typographic quotes, primes and dashes, so they compare as typed
fn plainPunct(cp: u21) ?u8 {
    return switch (cp) {
        0x2018, 0x2019, 0x201A, 0x201B, 0x2032 => '\'',
        0x201C, 0x201D, 0x201E, 0x201F, 0x2033 => '"',
        0x2010, 0x2011, 0x2012, 0x2013, 0x2014, 0x2015, 0x2212 => '-',
        else => null,
    };
}

/// The words of `file` into `out`, from the pages' contents: annotations and fields
/// added in review aren't changes
fn readWords(allocator: Allocator, fz: *Context, file: Files.Source, out: *WordList, cancel: diff.Cancel) Error!void {
    const doc = Write.openUnlocked(fz, file.path.ptr, Files.cPassword(file.password)) catch return error.OpenFailed;
    defer mc.pdf_drop_document(fz, doc);
    out.page_count = @intCast(mupdf.call(fz, .pdf_count_pages, .{doc}) catch return error.OpenFailed);
    var opts: mc.fz_stext_options = .{ .flags = mc.FZ_STEXT_DEHYPHENATE };
    try out.page_tops.append(allocator, 0);
    for (0..out.page_count) |i| {
        if (diff.isCanceled(cancel)) return error.Canceled;
        const top = out.page_tops.items[i];
        const page = (mupdf.call(fz, .pdf_load_page, .{ doc, @as(c_int, @intCast(i)) }) catch return error.CompareFailed) orelse {
            try out.page_tops.append(allocator, top);
            continue;
        };
        defer mc.pdf_drop_page(fz, page);
        const bounds = mupdf.call(fz, .pdf_bound_page, .{ page, mc.FZ_CROP_BOX }) catch return error.CompareFailed;
        try out.page_tops.append(allocator, top + (bounds.y1 - bounds.y0));
        const stext = contentsText(fz, page, &opts) catch return error.CompareFailed;
        defer mc.fz_drop_stext_page(fz, stext);
        try out.addPage(allocator, stext, @intCast(i));
    }
}

fn contentsText(fz: *Context, page: *mc.pdf_page, opts: *const mc.fz_stext_options) mupdf.Error!*mc.fz_stext_page {
    const bounds = try mupdf.call(fz, .pdf_bound_page, .{ page, mc.FZ_CROP_BOX });
    const stext = try mupdf.call(fz, .fz_new_stext_page, .{bounds}) orelse return mupdf.fail(fz, "Out of memory");
    errdefer mc.fz_drop_stext_page(fz, stext);
    const dev = try mupdf.call(fz, .fz_new_stext_device, .{ stext, opts }) orelse return mupdf.fail(fz, "Out of memory");
    defer mc.fz_drop_device(fz, dev);
    try mupdf.call(fz, .pdf_run_page_contents, .{ page, dev, mc.fz_identity, null });
    try mupdf.call(fz, .fz_close_device, .{dev});
    return stext;
}

// ---- Changes ----

const WordRange = struct { start: usize = 0, len: usize = 0 };

/// Words deleted, inserted, or both for a replacement
const Change = struct {
    old: WordRange = .{},
    new: WordRange = .{},

    fn kind(ch: Change) Kind {
        if (ch.old.len == 0) return .insert;
        return if (ch.new.len == 0) .delete else .replace;
    }
};

/// A deletion followed by an insertion is a replacement; caller frees
fn findChanges(allocator: Allocator, runs: []const diff.Run) Allocator.Error![]Change {
    var changes: std.ArrayList(Change) = .empty;
    errdefer changes.deinit(allocator);
    for (runs, 0..) |r, i| switch (r.op) {
        .equal => {},
        .delete => try changes.append(allocator, .{ .old = .{ .start = r.a, .len = r.len }, .new = .{ .start = r.b } }),
        .insert => {
            const new: WordRange = .{ .start = r.b, .len = r.len };
            if (i > 0 and runs[i - 1].op == .delete) {
                changes.items[changes.items.len - 1].new = new;
            } else try changes.append(allocator, .{ .old = .{ .start = r.a }, .new = new });
        },
    };
    return changes.toOwnedSlice(allocator);
}

fn summarize(changes: []const Change, sheets: []const diff.Sheet) Summary {
    var s: Summary = .{};
    for (changes) |ch| switch (ch.kind()) {
        .insert => s.inserted += 1,
        .delete => s.deleted += 1,
        .replace => s.replaced += 1,
    };
    for (sheets) |sheet| {
        if (sheet.old == null) s.pages_added += 1;
        if (sheet.new == null) s.pages_removed += 1;
    }
    return s;
}

// ---- Report ----

/// One version in the report, and how its words are marked
const ReportSide = struct {
    doc: *Pdf,
    words: *const WordList,
    annot_type: Edit.AnnotType,
    rgb: [3]f32,
    /// Per page: its sheet, and where it shows there
    sheet: []usize = &.{},
    place: []Write.Placement = &.{},

    /// Mark the words of `range`, one annotation per page; where the first one is
    fn mark(s: *const ReportSide, allocator: Allocator, sheets: *SheetPage, range: WordRange, label: [:0]const u8, quads: *std.ArrayList(mc.fz_rect)) Edit.Error!?SheetSpot {
        var first: ?SheetSpot = null;
        var i = range.start;
        const end = range.start + range.len;
        while (i < end) {
            const page = s.words.pages.items[i];
            quads.clearRetainingCapacity();
            while (i < end and s.words.pages.items[i] == page) : (i += 1) {
                for (s.words.wordRects(i)) |r| try addToLine(allocator, quads, s.place[page].mapRect(r));
            }
            if (quads.items.len == 0) continue;
            first = first orelse .{ .sheet = s.sheet[page], .y = quads.items[0].y0 };
            _ = try sheets.edit.addAnnotOn(try sheets.load(s.sheet[page]), .{ .type = s.annot_type, .quads = quads.items, .rgb = s.rgb, .contents = label.ptr });
        }
        return first;
    }
};

const SheetSpot = struct { sheet: usize, y: f32 };

/// The sheet being marked, kept loaded while marks go on it
const SheetPage = struct {
    edit: Edit,
    index: usize = 0,
    page: ?*mc.pdf_page = null,

    fn load(self: *SheetPage, index: usize) mupdf.Error!*mc.pdf_page {
        if (self.page) |p| if (self.index == index) return p;
        self.deinit();
        const page = try mupdf.call(self.edit.fz, .pdf_load_page, .{ self.edit.pdf, @as(c_int, @intCast(index)) }) orelse return mupdf.fail(self.edit.fz, "No page");
        self.page = page;
        self.index = index;
        return page;
    }

    fn deinit(self: *SheetPage) void {
        if (self.page) |p| mc.pdf_drop_page(self.edit.fz, p);
        self.page = null;
    }
};

/// `r` merged into the last quad when it continues it on the same line
fn addToLine(allocator: Allocator, quads: *std.ArrayList(mc.fz_rect), r: mc.fz_rect) Allocator.Error!void {
    if (quads.items.len > 0) {
        const prev = &quads.items[quads.items.len - 1];
        if (continuesLine(prev.*, r)) {
            prev.* = mc.fz_union_rect(prev.*, r);
            return;
        }
    }
    try quads.append(allocator, r);
}

/// `r` goes on from `prev` on the same line
fn continuesLine(prev: mc.fz_rect, r: mc.fz_rect) bool {
    const h = @max(prev.y1 - prev.y0, r.y1 - r.y0);
    const same_line = @abs(prev.y0 - r.y0) <= h * 0.4 and @abs(prev.y1 - r.y1) <= h * 0.4;
    return same_line and r.x0 >= prev.x0 and r.x0 <= prev.x1 + h * 1.2;
}

fn writeSheets(
    allocator: Allocator,
    fz: *Context,
    sides: *[2]ReportSide,
    changes: []const Change,
    sheets: []const diff.Sheet,
    labels: Labels,
    title: [:0]const u8,
    dest_path: [:0]const u8,
    cancel: diff.Cancel,
) (Edit.Error || error{Canceled})!void {
    // Annotations and fields show as drawn
    for (sides) |s| try mupdf.call(fz, .pdf_bake_document, .{ s.doc, @as(c_int, 1), @as(c_int, 1) });
    const dst = try mupdf.call(fz, .pdf_create_document, .{}) orelse return mupdf.fail(fz, "Out of memory");
    defer mc.pdf_drop_document(fz, dst);
    var maps: [2]?*mc.pdf_graft_map = .{ null, null };
    defer for (maps) |m| if (m) |map| mc.pdf_drop_graft_map(fz, map);
    for (&maps) |*m| m.* = try mupdf.call(fz, .pdf_new_graft_map, .{dst}) orelse return mupdf.fail(fz, "Out of memory");

    const margin = 18.0;
    for (sheets, 0..) |sheet, i| {
        if (diff.isCanceled(cancel)) return error.Canceled;
        const pages = [2]?usize{ sheet.old, sheet.new };
        var cell: [2]f32 = .{ 0, 0 };
        for (sides, pages) |s, page| if (page) |p| {
            const size = try Write.shownSize(fz, s.doc, p);
            cell = .{ @max(cell[0], size[0]), @max(cell[1], size[1]) };
        };
        const out = try Write.Sheet.begin(fz, dst, .{ .width = 2 * cell[0] + 3 * margin, .height = cell[1] + 2 * margin, .cols = 2, .rows = 1, .margin = margin });
        defer out.deinit(fz);
        for (sides, pages, maps, 0..) |*s, page, map, slot| if (page) |p| {
            s.place[p] = try out.place(fz, s.doc, p, map.?, slot, true);
            s.sheet[p] = i;
        } else try out.markEmpty(fz, slot);
        try out.finish(fz);
    }

    const edit: Edit = .{ .fz = fz, .pdf = dst, .allocator = allocator, .now = 0, .author = "" };
    var marking: SheetPage = .{ .edit = edit };
    defer marking.deinit();
    const Bookmark = struct { at: SheetSpot, title: [:0]u8 };
    var bookmarks: std.ArrayList(Bookmark) = .empty;
    defer {
        for (bookmarks.items) |b| allocator.free(b.title);
        bookmarks.deinit(allocator);
    }
    var quads: std.ArrayList(mc.fz_rect) = .empty;
    defer quads.deinit(allocator);
    for (changes) |ch| {
        if (diff.isCanceled(cancel)) return error.Canceled;
        try bookmarks.ensureUnusedCapacity(allocator, 1);
        const label = try formatChangeLabel(allocator, labels, ch, sides[0].words, sides[1].words);
        errdefer allocator.free(label);
        var first: ?SheetSpot = null;
        for (sides, [2]WordRange{ ch.old, ch.new }) |*s, range| {
            const at = try s.mark(allocator, &marking, range, label, &quads);
            first = first orelse at;
        }
        if (first) |at| bookmarks.appendAssumeCapacity(.{ .at = at, .title = label }) else allocator.free(label);
    }

    // A heading for each sheet with changes, or one-sided, over its changes
    const byFirstSheet = struct {
        fn lessThan(_: void, a: Bookmark, b: Bookmark) bool {
            return a.at.sheet < b.at.sheet;
        }
    }.lessThan;
    std.mem.sort(Bookmark, bookmarks.items, {}, byFirstSheet);
    var outline: std.ArrayList(Document.OutlineItem) = .empty;
    defer {
        for (outline.items) |item| if (item.depth == 0) allocator.free(item.title);
        outline.deinit(allocator);
    }
    var next: usize = 0;
    for (sheets, 0..) |sheet, i| {
        const from = next;
        while (next < bookmarks.items.len and bookmarks.items[next].at.sheet == i) next += 1;
        if (next == from and sheet.old != null and sheet.new != null) continue;
        try outline.ensureUnusedCapacity(allocator, 1 + next - from);
        outline.appendAssumeCapacity(.{ .title = try formatSheetHeading(allocator, labels, sheet), .page = i, .y_pt = 0, .depth = 0, .open = true });
        for (bookmarks.items[from..next]) |b| outline.appendAssumeCapacity(.{ .title = b.title, .page = i, .y_pt = b.at.y, .depth = 1 });
    }
    if (outline.items.len > 0) try edit.setOutline(outline.items);

    mupdf.call(fz, .fz_set_metadata, .{ @as(*mc.fz_document, @ptrCast(dst)), "info:Title", title.ptr }) catch {};
    try Write.save(fz, dst, dest_path.ptr, false);
}

// ---- Labels ----

const Arg = union(enum) { str: []const u8, num: usize };

/// `tmpl` with its `%s`, `%d`, `%%` and `%1$s`-style specifiers filled from `args`
fn formatTemplate(allocator: Allocator, tmpl: []const u8, args: []const Arg) Allocator.Error![:0]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var next_arg: usize = 0;
    var i: usize = 0;
    while (i < tmpl.len) {
        if (tmpl[i] != '%' or i + 1 >= tmpl.len) {
            try out.append(allocator, tmpl[i]);
            i += 1;
            continue;
        }
        if (tmpl[i + 1] == '%') {
            try out.append(allocator, '%');
            i += 2;
            continue;
        }
        var arg_idx: usize = next_arg;
        var spec_pos: usize = i + 1;
        if (tmpl[spec_pos] >= '1' and tmpl[spec_pos] <= '9' and spec_pos + 2 < tmpl.len and tmpl[spec_pos + 1] == '$') {
            arg_idx = tmpl[spec_pos] - '1';
            spec_pos += 2;
        }
        const spec = tmpl[spec_pos];
        if ((spec == 's' or spec == 'd') and arg_idx < args.len) {
            if (spec_pos == i + 1) next_arg += 1;
            switch (args[arg_idx]) {
                .str => |s| try out.appendSlice(allocator, s),
                .num => |n| try out.print(allocator, "{d}", .{n}),
            }
            i = spec_pos + 1;
        } else {
            try out.append(allocator, tmpl[i]);
            i += 1;
        }
    }
    return out.toOwnedSliceSentinel(allocator, 0);
}

/// The words of `range`, cut with an ellipsis past `max_bytes`
fn appendExcerpt(allocator: Allocator, out: *std.ArrayList(u8), list: *const WordList, range: WordRange, max_bytes: usize) Allocator.Error!void {
    const start_len = out.items.len;
    for (range.start..range.start + range.len) |i| {
        const w = list.wordText(i);
        const sep: usize = @intFromBool(out.items.len > start_len);
        if (out.items.len - start_len + sep + w.len > max_bytes) {
            if (out.items.len == start_len) {
                // A single long word, cut where no UTF-8 sequence is split
                var n = @min(w.len, max_bytes);
                while (n > 0 and (w[n - 1] & 0xC0) == 0x80) n -= 1;
                if (n > 0 and (w[n - 1] & 0x80) != 0) n -= 1;
                try out.appendSlice(allocator, w[0..n]);
            }
            try out.appendSlice(allocator, "…");
            return;
        }
        if (sep > 0) try out.append(allocator, ' ');
        try out.appendSlice(allocator, w);
    }
}

fn formatChangeLabel(allocator: Allocator, labels: Labels, ch: Change, old_words: *const WordList, new_words: *const WordList) Allocator.Error![:0]u8 {
    const limit: usize = if (ch.kind() == .replace) 34 else 72;
    var old_text: std.ArrayList(u8) = .empty;
    defer old_text.deinit(allocator);
    var new_text: std.ArrayList(u8) = .empty;
    defer new_text.deinit(allocator);
    try appendExcerpt(allocator, &old_text, old_words, ch.old, limit);
    try appendExcerpt(allocator, &new_text, new_words, ch.new, limit);
    return switch (ch.kind()) {
        .delete => formatTemplate(allocator, labels.deleted, &.{.{ .str = old_text.items }}),
        .insert => formatTemplate(allocator, labels.inserted, &.{.{ .str = new_text.items }}),
        .replace => formatTemplate(allocator, labels.replaced, &.{ .{ .str = old_text.items }, .{ .str = new_text.items } }),
    };
}

fn formatSheetHeading(allocator: Allocator, labels: Labels, sheet: diff.Sheet) Allocator.Error![:0]u8 {
    const old = sheet.old orelse return formatTemplate(allocator, labels.page_added, &.{.{ .num = sheet.new.? + 1 }});
    const new = sheet.new orelse return formatTemplate(allocator, labels.page_removed, &.{.{ .num = old + 1 }});
    return formatTemplate(allocator, labels.page_pair, &.{ .{ .num = old + 1 }, .{ .num = new + 1 } });
}
