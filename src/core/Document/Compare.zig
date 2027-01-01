//! Two versions of a PDF compared by their words or rendered pages: the changes, where
//! they are in each, and a report PDF of them, each old page beside its new one,
//! deletions struck out or boxed in red, insertions in green, each change bookmarked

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

pub const Mode = enum { text, visual };

pub const Summary = struct {
    inserted: usize = 0,
    deleted: usize = 0,
    replaced: usize = 0,
    pages_added: usize = 0,
    pages_removed: usize = 0,

    pub fn totalChanges(self: Summary) usize {
        return self.inserted + self.deleted + self.replaced;
    }

    /// Same words (or rendered pages) on pages that pair up: no report is written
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
    /// Visual change descriptions; %d is the 1-based page number
    visual_added: []const u8 = "Added area on page %d",
    visual_removed: []const u8 = "Removed area on page %d",
    visual_changed: []const u8 = "Visual change on page %d",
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

/// Compare `old` with `new` in `mode` into a report at `dest`, unless they're identical, as
/// `Comparison.writeReport` writes it. On any thread, with its own `ctx`.
pub fn compare(
    io: Io,
    ctx: *mupdf.Ctx,
    old: Files.Source,
    new: Files.Source,
    mode: Mode,
    dest: Files.Dest,
    labels: Labels,
    cancel: diff.Cancel,
) Error!Summary {
    var comparison = try analyze(std.heap.c_allocator, io, ctx, old, new, mode, cancel);
    defer comparison.deinit();
    const summary = comparison.summary();
    if (!summary.identical()) try comparison.writeReport(io, ctx, .{ old, new }, null, dest, labels, cancel);
    return summary;
}

const VisualChange = struct {
    kind: Kind,
    sides: [2]?Mark,
    whole_page: bool = false,
};

pub const Version = enum { old, new };

pub const Kind = enum { insert, delete, replace };

/// A place on a page, `y` points down from its top as shown
pub const Spot = struct { page: usize, y: f32 };

/// Words of a change on a page, one line of them; or a caret where the change would be
pub const Mark = struct { page: usize, rect: geometry.RectPt };

/// The same word (or paired page boundary) in the old and new versions
const Anchor = [2]Spot;

/// Two versions' words (or visual regions) and what changed between them
pub const Comparison = struct {
    allocator: Allocator,
    /// Per version: where each page starts down the whole document in points, then its end
    page_tops: [2][]f32,
    sheets: []diff.Sheet,
    /// One per line of unchanged words (or top/bottom of paired visual pages), in order on both sides
    anchors: []Anchor,
    data: union(Mode) {
        text: struct {
            words: [2]WordList,
            changes: []Change,
        },
        visual: []VisualChange,
    },

    pub fn deinit(self: *Comparison) void {
        switch (self.data) {
            .text => |*t| {
                for (&t.words) |*w| w.deinit(self.allocator);
                self.allocator.free(t.changes);
            },
            .visual => |vs| self.allocator.free(vs),
        }
        for (self.page_tops) |tops| self.allocator.free(tops);
        self.allocator.free(self.sheets);
        self.allocator.free(self.anchors);
    }

    fn pageCount(self: *const Comparison, side: usize) usize {
        return self.page_tops[side].len -| 1;
    }

    pub fn summary(self: *const Comparison) Summary {
        var s: Summary = .{};
        for (0..self.count()) |i| {
            if (self.data == .visual and self.data.visual[i].whole_page) continue;
            switch (self.kind(i)) {
                .insert => s.inserted += 1,
                .delete => s.deleted += 1,
                .replace => s.replaced += 1,
            }
        }
        for (self.sheets) |sheet| {
            if (sheet.old == null) s.pages_added += 1;
            if (sheet.new == null) s.pages_removed += 1;
        }
        return s;
    }

    pub fn count(self: *const Comparison) usize {
        return switch (self.data) {
            .text => |t| t.changes.len,
            .visual => |vs| vs.len,
        };
    }

    pub fn kind(self: *const Comparison, i: usize) Kind {
        return switch (self.data) {
            .text => |t| t.changes[i].kind(),
            .visual => |vs| vs[i].kind,
        };
    }

    /// Change `i` in words, as the report labels it; caller frees
    pub fn label(self: *const Comparison, allocator: Allocator, labels: Labels, i: usize) Allocator.Error![:0]u8 {
        return switch (self.data) {
            .text => |*t| formatChangeLabel(allocator, labels, t.changes[i], &t.words[0], &t.words[1]),
            .visual => |vs| formatVisualLabel(allocator, labels, vs[i]),
        };
    }

    /// Change `i` by its words or region, to know it again in a later comparison
    pub fn key(self: *const Comparison, i: usize) u64 {
        var h: std.hash.Wyhash = .init(0);
        switch (self.data) {
            .visual => |vs| {
                const vc = vs[i];
                h.update(&.{ @backingInt(vc.kind), @intFromBool(vc.whole_page) });
                for (vc.sides) |maybe_mark| {
                    if (maybe_mark) |m| {
                        const p: u64 = m.page;
                        const q: [4]i32 = .{
                            @intFromFloat(@round(m.rect.x0 / 4.0)),
                            @intFromFloat(@round(m.rect.y0 / 4.0)),
                            @intFromFloat(@round(m.rect.x1 / 4.0)),
                            @intFromFloat(@round(m.rect.y1 / 4.0)),
                        };
                        h.update(std.mem.asBytes(&p));
                        h.update(std.mem.asBytes(&q));
                    } else {
                        const missing: u64 = std.math.maxInt(u64);
                        h.update(std.mem.asBytes(&missing));
                    }
                }
                return h.final();
            },
            .text => |*t| {
                for (&t.words, [2]WordRange{ t.changes[i].old, t.changes[i].new }) |*list, range| {
                    for (range.start..range.start + range.len) |w| {
                        h.update(list.wordText(w));
                        h.update(&.{0});
                    }
                    h.update(&.{0xFF});
                }
                return h.final();
            },
        }
    }

    /// The words or visual region of change `i` in `version`, appended to `out`
    pub fn marks(self: *const Comparison, allocator: Allocator, version: Version, i: usize, out: *std.ArrayList(Mark)) Allocator.Error!void {
        const side = @backingInt(version);
        switch (self.data) {
            .visual => |vs| {
                const m = vs[i].sides[side] orelse return;
                return out.append(allocator, m);
            },
            .text => |*t| {
                const list = &t.words[side];
                const range = wordsOf(t.changes[i], version);
                const first = out.items.len;
                for (range.start..range.start + range.len) |w| {
                    const page = list.pages.items[w];
                    for (list.wordRects(w)) |r| {
                        if (out.items.len > first) {
                            const prev = &out.items[out.items.len - 1];
                            if (prev.page == page and continuesLine(mupdf.fzRect(prev.rect), r)) {
                                prev.rect = mupdf.rectPt(mc.fz_union_rect(mupdf.fzRect(prev.rect), r));
                                continue;
                            }
                        }
                        try out.append(allocator, .{ .page = page, .rect = mupdf.rectPt(r) });
                    }
                }
            },
        }
    }

    /// Where change `i` would be in `version`, when it has no words there
    pub fn caret(self: *const Comparison, version: Version, i: usize) ?Mark {
        const t = switch (self.data) {
            .text => |*text| text,
            .visual => return null,
        };
        const list = &t.words[@backingInt(version)];
        const range = wordsOf(t.changes[i], version);
        if (range.len > 0 or list.words.items.len == 0) return null;
        const before = range.start == list.words.items.len;
        const w = if (before) range.start - 1 else range.start;
        const rects = list.wordRects(w);
        const r = if (before) rects[rects.len - 1] else rects[0];
        const x = if (before) r.x1 else r.x0;
        return .{ .page = list.pages.items[w], .rect = .{ .x0 = x - 1, .y0 = r.y0, .x1 = x + 1, .y1 = r.y1 } };
    }

    /// Where change `i` starts in `version`: its first word, region, or caret
    pub fn spot(self: *const Comparison, version: Version, i: usize) ?Spot {
        switch (self.data) {
            .visual => |vs| {
                const m = vs[i].sides[@backingInt(version)] orelse return null;
                return .{ .page = m.page, .y = m.rect.y0 };
            },
            .text => |*t| {
                const list = &t.words[@backingInt(version)];
                const range = wordsOf(t.changes[i], version);
                if (range.len == 0) {
                    const m = self.caret(version, i) orelse return null;
                    return .{ .page = m.page, .y = m.rect.y0 };
                }
                return wordSpot(list, range.start);
            },
        }
    }

    /// Partner page in the opposite version if `page` belongs to a paired sheet.
    pub fn pairedPage(self: *const Comparison, version: Version, page: usize) ?usize {
        for (self.sheets[@min(page, self.sheets.len)..]) |sheet| switch (version) {
            .old => if (sheet.old == page) return sheet.new,
            .new => if (sheet.new == page) return sheet.old,
        };
        return null;
    }

    /// The place in the other version level with `at` in `from`, by the unchanged words
    /// around it
    pub fn follow(self: *const Comparison, from: Version, at: Spot) ?Spot {
        const anchors = self.anchors;
        if (anchors.len == 0) return null;
        const f = @backingInt(from);
        const o = 1 - f;
        const tops = self.page_tops;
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

    /// A report of the comparison of `versions`, old and new, at `dest`, a file written
    /// beside it first. Titled with `names`, by default the files' names, or for bytes
    /// "old.pdf" and "new.pdf"
    pub fn writeReport(
        self: *const Comparison,
        io: Io,
        ctx: *mupdf.Ctx,
        versions: [2]Files.Source,
        names: ?[2][]const u8,
        dest: Files.Dest,
        labels: Labels,
        cancel: diff.Cancel,
    ) Error!void {
        var out: Files.Out = try .init(io, dest);
        errdefer out.abandon(io);
        const titled = names orelse .{ versions[0].name() orelse "old.pdf", versions[1].name() orelse "new.pdf" };
        try self.writeReportTo(ctx, versions, titled, out.to(), labels, cancel);
        out.commit(io) catch return error.CompareFailed;
    }

    fn writeReportTo(
        self: *const Comparison,
        ctx: *mupdf.Ctx,
        versions: [2]Files.Source,
        names: [2][]const u8,
        dest: Files.Dest,
        labels: Labels,
        cancel: diff.Cancel,
    ) Error!void {
        const allocator = self.allocator;
        const fz = mupdf.context(ctx);
        var sides: [2]ReportSide = undefined;
        var opened: usize = 0;
        defer for (sides[0..opened]) |s| {
            mc.pdf_drop_document(fz, s.doc);
            allocator.free(s.sheet);
            allocator.free(s.place);
        };
        for (&sides, versions, 0..) |*s, source, i| {
            const doc = Write.openUnlocked(fz, source) catch return error.OpenFailed;
            const page_count = self.pageCount(i);
            s.* = .{
                .doc = doc,
                .words = switch (self.data) {
                    .text => |*t| &t.words[i],
                    .visual => null,
                },
                .annot_type = if (i == 0) mc.PDF_ANNOT_STRIKE_OUT else mc.PDF_ANNOT_HIGHLIGHT,
                .rgb = if (i == 0) old_rgb else new_rgb,
            };
            opened += 1;
            s.sheet = try allocator.alloc(usize, page_count);
            s.place = try allocator.alloc(Write.Placement, page_count);
        }
        const title = try formatTemplate(allocator, labels.title, &.{ .{ .str = names[0] }, .{ .str = names[1] } });
        defer allocator.free(title);
        writeSheets(self, allocator, fz, &sides, labels, title, dest, cancel) catch |e| return switch (e) {
            error.MuPdf => error.CompareFailed,
            error.Canceled, error.OutOfMemory => |other| other,
        };
    }
};

const old_rgb: [3]f32 = .{ 0.85, 0.15, 0.15 };
const new_rgb: [3]f32 = .{ 0.18, 0.72, 0.44 };

fn wordsOf(ch: Change, version: Version) WordRange {
    return switch (version) {
        .old => ch.old,
        .new => ch.new,
    };
}

/// Compare `old` and `new` in `mode`. On any thread, with its own `ctx`.
pub fn analyze(allocator: Allocator, io: Io, ctx: *mupdf.Ctx, old: Files.Source, new: Files.Source, mode: Mode, cancel: diff.Cancel) Error!Comparison {
    return switch (mode) {
        .text => analyzeText(allocator, io, ctx, old, new, cancel),
        .visual => analyzeVisual(allocator, io, ctx, old, new, cancel),
    };
}

/// Run `readFn` on `old_arg` (using `ctx`) and `new_arg` (concurrently using `worker` if present).
fn readBoth(
    comptime In: type,
    comptime Out: type,
    comptime readFn: fn (Allocator, *Context, In, *Out, diff.Cancel) Error!void,
    allocator: Allocator,
    io: Io,
    ctx: *mupdf.Ctx,
    worker: ?*mupdf.Ctx,
    old_arg: In,
    new_arg: In,
    out: *[2]Out,
    cancel: diff.Cancel,
) Error!void {
    var new_future = if (worker) |w| io.concurrent(readFn, .{ allocator, mupdf.context(w), new_arg, &out[1], cancel }) catch null else null;
    defer if (new_future) |*f| {
        _ = f.cancel(io) catch {};
    };
    const old_res = readFn(allocator, mupdf.context(ctx), old_arg, &out[0], cancel);
    const new_res = if (new_future) |*f| f.await(io) else readFn(allocator, mupdf.context(ctx), new_arg, &out[1], cancel);
    try old_res;
    try new_res;
}

fn analyzeText(allocator: Allocator, io: Io, ctx: *mupdf.Ctx, old: Files.Source, new: Files.Source, cancel: diff.Cancel) Error!Comparison {
    if (diff.isCanceled(cancel)) return error.Canceled;

    const worker = mupdf.Ctx.clone(ctx);
    defer if (worker) |w| w.deinit();
    var words: [2]WordList = .{ .{}, .{} };
    errdefer for (&words) |*w| w.deinit(allocator);
    try readBoth(Files.Source, WordList, readWords, allocator, io, ctx, worker, old, new, &words, cancel);

    if (words[0].words.items.len == 0 or words[1].words.items.len == 0) return error.NoText;
    const runs = try diff.diff(allocator, words[0].hashes.items, words[1].hashes.items, cancel);
    defer allocator.free(runs);
    words[0].hashes.clearAndFree(allocator);
    words[1].hashes.clearAndFree(allocator);
    const changes = try findChanges(allocator, runs);
    errdefer allocator.free(changes);
    const sheets = try diff.pairPages(allocator, runs, words[0].pages.items, words[1].pages.items, words[0].page_count, words[1].page_count);
    errdefer allocator.free(sheets);
    const anchors = try findAnchors(allocator, runs, &words[0], &words[1]);
    errdefer allocator.free(anchors);
    const old_tops = try words[0].page_tops.toOwnedSlice(allocator);
    errdefer allocator.free(old_tops);
    const new_tops = try words[1].page_tops.toOwnedSlice(allocator);
    return .{
        .allocator = allocator,
        .page_tops = .{ old_tops, new_tops },
        .sheets = sheets,
        .anchors = anchors,
        .data = .{ .text = .{ .words = words, .changes = changes } },
    };
}

fn appendAnchor(allocator: Allocator, anchors: *std.ArrayList(Anchor), at: Anchor) Allocator.Error!void {
    if (anchors.items.len > 0) {
        const last = anchors.items[anchors.items.len - 1];
        if (!further(last[0], at[0]) or !further(last[1], at[1])) return;
    }
    try anchors.append(allocator, at);
}

/// The first word of each line of unchanged words, kept only when it's further on in both
/// versions, so they go in order on both sides
fn findAnchors(allocator: Allocator, runs: []const diff.Run, old: *const WordList, new: *const WordList) Allocator.Error![]Anchor {
    var anchors: std.ArrayList(Anchor) = .empty;
    errdefer anchors.deinit(allocator);
    for (runs) |r| {
        if (r.op != .equal) continue;
        for (0..r.len) |k| try appendAnchor(allocator, &anchors, .{ wordSpot(old, r.a + k), wordSpot(new, r.b + k) });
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
                try self.addLine(allocator, l, &open, page);
            }
            try self.finish(allocator, &open, page);
        }
    }

    fn addLine(self: *WordList, allocator: Allocator, line: *mc.fz_stext_line, open: *?Open, page: u32) Allocator.Error!void {
        const joined = (line.flags & mc.FZ_STEXT_LINE_FLAGS_JOINED) != 0;
        var carried = false;
        var ch = line.first_char;
        while (ch) |c| : (ch = c.*.next) {
            const cp = std.math.cast(u21, c.*.c) orelse continue;
            const last = c.*.next == null;
            // A soft hyphen, or one MuPDF joined the line at, carries the word over
            if (cp == 0xAD or (joined and last and mc.fz_is_unicode_hyphen(c.*.c) != 0)) {
                if (last) if (open.*) |*w| {
                    w.extend(c.*.quad);
                    carried = true;
                };
                continue;
            }
            if (mupdf.isBlank(cp)) {
                try self.finish(allocator, open, page);
                continue;
            }
            if (open.* == null) open.* = .{ .rect_start = self.rects.items.len, .text_start = self.text.items.len };
            const w = &open.*.?;
            w.extend(c.*.quad);
            const start = self.text.items.len;
            try mupdf.appendRune(allocator, &self.text, c.*.c);
            if (plainPunct(cp)) |p| w.hash.update(&.{p}) else w.hash.update(self.text.items[start..]);
        }
        if (open.*) |*w| {
            if (w.line) |r| try self.rects.append(allocator, r);
            w.line = null;
            if (!carried) try self.finish(allocator, open, page);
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

/// The words of `source` into `out`, from the pages' contents: annotations and fields
/// added in review aren't changes
fn readWords(allocator: Allocator, fz: *Context, source: Files.Source, out: *WordList, cancel: diff.Cancel) Error!void {
    const doc = Write.openUnlocked(fz, source) catch return error.OpenFailed;
    defer mc.pdf_drop_document(fz, doc);
    out.page_count = @intCast(mupdf.call(fz, .pdf_count_pages, .{doc}) catch return error.OpenFailed);
    var opts: mc.fz_stext_options = .{ .flags = mc.FZ_STEXT_DEHYPHENATE };
    try out.page_tops.ensureTotalCapacity(allocator, out.page_count + 1);
    out.page_tops.appendAssumeCapacity(0);
    for (0..out.page_count) |i| {
        if (diff.isCanceled(cancel)) return error.Canceled;
        const top = out.page_tops.items[i];
        const page = (mupdf.call(fz, .pdf_load_page, .{ doc, @as(c_int, @intCast(i)) }) catch return error.CompareFailed) orelse {
            out.page_tops.appendAssumeCapacity(top);
            continue;
        };
        defer mc.pdf_drop_page(fz, page);
        const bounds = mupdf.call(fz, .pdf_bound_page, .{ page, mc.FZ_CROP_BOX }) catch return error.CompareFailed;
        out.page_tops.appendAssumeCapacity(top + (bounds.y1 - bounds.y0));
        const stext = contentsText(fz, page, bounds, &opts) catch return error.CompareFailed;
        defer mc.fz_drop_stext_page(fz, stext);
        try out.addPage(allocator, stext, @intCast(i));
    }
}

fn contentsText(fz: *Context, page: *mc.pdf_page, bounds: mc.fz_rect, opts: *const mc.fz_stext_options) mupdf.Error!*mc.fz_stext_page {
    const stext = try mupdf.call(fz, .fz_new_stext_page, .{bounds}) orelse return mupdf.fail(fz, "Out of memory");
    errdefer mc.fz_drop_stext_page(fz, stext);
    const dev = try mupdf.call(fz, .fz_new_stext_device, .{ stext, opts }) orelse return mupdf.fail(fz, "Out of memory");
    defer mc.fz_drop_device(fz, dev);
    try mupdf.call(fz, .pdf_run_page_contents, .{ page, dev, mc.fz_identity, null });
    try mupdf.call(fz, .fz_close_device, .{dev});
    return stext;
}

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

const ReportSide = struct {
    doc: *Pdf,
    words: ?*const WordList,
    annot_type: Edit.AnnotType,
    rgb: [3]f32,
    /// Per page: its sheet, and where it shows there
    sheet: []usize = &.{},
    place: []Write.Placement = &.{},

    /// Mark the words of `range`, one annotation per page; where the first one is
    fn mark(s: *const ReportSide, allocator: Allocator, sheets: *SheetPage, range: WordRange, label: [:0]const u8, quads: *std.ArrayList(mc.fz_rect)) Edit.Error!?SheetSpot {
        const words = s.words.?;
        var first: ?SheetSpot = null;
        var i = range.start;
        const end = range.start + range.len;
        while (i < end) {
            const page = words.pages.items[i];
            quads.clearRetainingCapacity();
            while (i < end and words.pages.items[i] == page) : (i += 1) {
                for (words.wordRects(i)) |r| try addToLine(allocator, quads, s.place[page].mapRect(r));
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
    self: *const Comparison,
    allocator: Allocator,
    fz: *Context,
    sides: *[2]ReportSide,
    labels: Labels,
    title: [:0]const u8,
    dest: Write.Dest,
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
    for (self.sheets, 0..) |sheet, i| {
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
    for (0..self.count()) |i| {
        if (diff.isCanceled(cancel)) return error.Canceled;
        if (self.data == .visual and self.data.visual[i].whole_page) continue;
        try bookmarks.ensureUnusedCapacity(allocator, 1);
        const label = try self.label(allocator, labels, i);
        errdefer allocator.free(label);
        var first: ?SheetSpot = null;
        switch (self.data) {
            .visual => |vs| {
                const vc = vs[i];
                for (sides, vc.sides) |*s, maybe_mark| {
                    const m = maybe_mark orelse continue;
                    const mapped = s.place[m.page].mapRect(mupdf.fzRect(m.rect));
                    first = first orelse .{ .sheet = s.sheet[m.page], .y = mapped.y0 };
                    const rgb: [3]f32 = switch (vc.kind) {
                        .delete => old_rgb,
                        .insert => new_rgb,
                        .replace => s.rgb,
                    };
                    _ = try edit.addAnnotOn(try marking.load(s.sheet[m.page]), .{
                        .type = mc.PDF_ANNOT_SQUARE,
                        .rect = mapped,
                        .rgb = rgb,
                        .border_width = 1.5,
                        .contents = label.ptr,
                    });
                }
            },
            .text => |t| {
                const ch = t.changes[i];
                for (sides, [2]WordRange{ ch.old, ch.new }) |*s, range| {
                    const at = try s.mark(allocator, &marking, range, label, &quads);
                    first = first orelse at;
                }
            },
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
    for (self.sheets, 0..) |sheet, i| {
        const from = next;
        while (next < bookmarks.items.len and bookmarks.items[next].at.sheet == i) next += 1;
        if (next == from and sheet.old != null and sheet.new != null) continue;
        try outline.ensureUnusedCapacity(allocator, 1 + next - from);
        outline.appendAssumeCapacity(.{ .title = try formatSheetHeading(allocator, labels, sheet), .page = i, .y_pt = 0, .depth = 0, .open = true });
        for (bookmarks.items[from..next]) |b| outline.appendAssumeCapacity(.{ .title = b.title, .page = i, .y_pt = b.at.y, .depth = 1 });
    }
    if (outline.items.len > 0) try edit.setOutline(outline.items);

    mupdf.call(fz, .fz_set_metadata, .{ @as(*mc.fz_document, @ptrCast(dst)), "info:Title", title.ptr }) catch {};
    try Write.writeNew(fz, dst, dest);
}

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

/// The words of `range`, cut with an ellipsis past `max_bytes`, written into `buf`
fn formatExcerpt(buf: []u8, list: *const WordList, range: WordRange, max_bytes: usize) []const u8 {
    var len: usize = 0;
    for (range.start..range.start + range.len) |i| {
        const w = list.wordText(i);
        const sep: usize = @intFromBool(len > 0);
        if (len + sep + w.len > max_bytes) {
            if (len == 0) {
                const prefix = mupdf.utf8Prefix(w, max_bytes);
                @memcpy(buf[0..prefix.len], prefix);
                len = prefix.len;
            }
            const ellipsis = "…";
            @memcpy(buf[len..][0..ellipsis.len], ellipsis);
            return buf[0 .. len + ellipsis.len];
        }
        if (sep > 0) {
            buf[len] = ' ';
            len += 1;
        }
        @memcpy(buf[len..][0..w.len], w);
        len += w.len;
    }
    return buf[0..len];
}

fn formatChangeLabel(allocator: Allocator, labels: Labels, ch: Change, old_words: *const WordList, new_words: *const WordList) Allocator.Error![:0]u8 {
    const limit: usize = if (ch.kind() == .replace) 34 else 72;
    var old_buf: [80]u8 = undefined;
    var new_buf: [80]u8 = undefined;
    const old_text = formatExcerpt(&old_buf, old_words, ch.old, limit);
    const new_text = formatExcerpt(&new_buf, new_words, ch.new, limit);
    return switch (ch.kind()) {
        .delete => formatTemplate(allocator, labels.deleted, &.{.{ .str = old_text }}),
        .insert => formatTemplate(allocator, labels.inserted, &.{.{ .str = new_text }}),
        .replace => formatTemplate(allocator, labels.replaced, &.{ .{ .str = old_text }, .{ .str = new_text } }),
    };
}

fn formatSheetHeading(allocator: Allocator, labels: Labels, sheet: diff.Sheet) Allocator.Error![:0]u8 {
    const old = sheet.old orelse return formatTemplate(allocator, labels.page_added, &.{.{ .num = sheet.new.? + 1 }});
    const new = sheet.new orelse return formatTemplate(allocator, labels.page_removed, &.{.{ .num = old + 1 }});
    return formatTemplate(allocator, labels.page_pair, &.{ .{ .num = old + 1 }, .{ .num = new + 1 } });
}

// ---- Visual (image-based) comparison ----

const THUMB_SCALE: f32 = 36.0 / 72.0;
const THUMB_MAX_DIM: f32 = 192.0;
const VISUAL_SCALE: f32 = @floatCast(geometry.PT_TO_CSS_PX);
const VISUAL_MAX_DIM: f32 = 1400.0;
const CELL: usize = 8;
const CHANNEL_THRESHOLD: u8 = 16;
const WHITE_THRESHOLD: u8 = 245;
const MIN_CELL_PIXELS: u8 = 2;
const BRIDGE_CELLS: usize = 2;
const REGION_PAD_PT: f32 = 2.0;

const PageMeta = struct {
    hashes: std.ArrayList(u64) = .empty,
    sizes: std.ArrayList([2]f32) = .empty,
    tops: std.ArrayList(f32) = .empty,

    fn deinit(self: *PageMeta, allocator: Allocator) void {
        self.hashes.deinit(allocator);
        self.sizes.deinit(allocator);
        self.tops.deinit(allocator);
    }
};

fn formatVisualLabel(allocator: Allocator, labels: Labels, vc: VisualChange) Allocator.Error![:0]u8 {
    if (vc.whole_page) return formatSheetHeading(allocator, labels, .{
        .old = if (vc.sides[0]) |m| m.page else null,
        .new = if (vc.sides[1]) |m| m.page else null,
    });
    const m = vc.sides[1] orelse vc.sides[0].?;
    const tmpl = switch (vc.kind) {
        .insert => labels.visual_added,
        .delete => labels.visual_removed,
        .replace => labels.visual_changed,
    };
    return formatTemplate(allocator, tmpl, &.{.{ .num = m.page + 1 }});
}

/// Rendered pixels, color first, in rows of `stride` bytes
pub const Raster = struct {
    samples: [*]const u8,
    w: usize,
    h: usize,
    stride: usize,

    /// Row `y`, empty past the last one
    fn row(self: Raster, comptime bpp: usize, y: usize) []const u8 {
        return if (y < self.h) self.samples[y * self.stride ..][0 .. self.w * bpp] else &.{};
    }
};

const RenderedPage = struct {
    pix: *mc.fz_pixmap,
    /// RGB
    raster: Raster,
    w_pt: f32,
    h_pt: f32,
    scale: f32,

    fn deinit(self: RenderedPage, fz: *Context) void {
        mc.fz_drop_pixmap(fz, self.pix);
    }

    /// `box` on `page`, padded and kept on it; null if it's all outside
    fn mark(self: RenderedPage, page: usize, box: ComponentBox) ?Mark {
        const padded: geometry.RectPt = .{
            .x0 = @as(f32, @floatFromInt(box.x0)) / self.scale - REGION_PAD_PT,
            .y0 = @as(f32, @floatFromInt(box.y0)) / self.scale - REGION_PAD_PT,
            .x1 = @as(f32, @floatFromInt(box.x1)) / self.scale + REGION_PAD_PT,
            .y1 = @as(f32, @floatFromInt(box.y1)) / self.scale + REGION_PAD_PT,
        };
        const r = padded.intersect(.{ .x0 = 0, .y0 = 0, .x1 = self.w_pt, .y1 = self.h_pt });
        if (r.x1 <= r.x0 or r.y1 <= r.y0) return null;
        return .{ .page = page, .rect = r };
    }
};

/// A page without its annotations, at `fixed_scale` or as a thumbnail
fn renderPageContents(fz: *Context, doc: *Pdf, page_index: usize, fixed_scale: ?f32) Error!RenderedPage {
    const page = (mupdf.call(fz, .pdf_load_page, .{ doc, @as(c_int, @intCast(page_index)) }) catch return error.CompareFailed) orelse return error.CompareFailed;
    defer mc.pdf_drop_page(fz, page);
    const bounds = mupdf.call(fz, .pdf_bound_page, .{ page, mc.FZ_CROP_BOX }) catch return error.CompareFailed;
    const w_pt = @max(1.0, bounds.x1 - bounds.x0);
    const h_pt = @max(1.0, bounds.y1 - bounds.y0);
    const scale = fixed_scale orelse @min(THUMB_SCALE, THUMB_MAX_DIM / @max(w_pt, h_pt));
    const ctm = mc.fz_concat(mc.fz_translate(-bounds.x0, -bounds.y0), mc.fz_scale(scale, scale));
    const pix = (mupdf.call(fz, .fz_new_pixmap_from_page_contents, .{ @as(*mc.fz_page, @ptrCast(page)), ctm, mc.fz_device_rgb(fz), @as(c_int, 0) }) catch return error.CompareFailed) orelse return error.OutOfMemory;
    return .{
        .pix = pix,
        .raster = .{
            .samples = mc.fz_pixmap_samples(fz, pix),
            .w = @intCast(mc.fz_pixmap_width(fz, pix)),
            .h = @intCast(mc.fz_pixmap_height(fz, pix)),
            .stride = @intCast(mc.fz_pixmap_stride(fz, pix)),
        },
        .w_pt = w_pt,
        .h_pt = h_pt,
        .scale = scale,
    };
}

fn readPageMeta(allocator: Allocator, fz: *Context, doc: *Pdf, out: *PageMeta, cancel: diff.Cancel) Error!void {
    const count: usize = @intCast(mupdf.call(fz, .pdf_count_pages, .{doc}) catch return error.OpenFailed);
    try out.hashes.ensureTotalCapacity(allocator, count);
    try out.sizes.ensureTotalCapacity(allocator, count);
    try out.tops.ensureTotalCapacity(allocator, count + 1);
    out.tops.appendAssumeCapacity(0);
    for (0..count) |i| {
        if (diff.isCanceled(cancel)) return error.Canceled;
        const r = try renderPageContents(fz, doc, i, null);
        defer r.deinit(fz);
        var hasher: std.hash.Wyhash = .init(0);
        const dim_key: [2]i32 = .{ @intFromFloat(@round(r.w_pt)), @intFromFloat(@round(r.h_pt)) };
        hasher.update(std.mem.asBytes(&dim_key));
        for (0..r.raster.h) |y| hasher.update(r.raster.row(3, y));
        out.hashes.appendAssumeCapacity(hasher.final());
        out.sizes.appendAssumeCapacity(.{ r.w_pt, r.h_pt });
        out.tops.appendAssumeCapacity(out.tops.items[i] + r.h_pt);
    }
}

fn pairVisualPages(allocator: Allocator, old_hashes: []const u64, new_hashes: []const u64, cancel: diff.Cancel) Error![]diff.Sheet {
    const runs = diff.diffRaw(allocator, old_hashes, new_hashes, cancel) catch |err| switch (err) {
        error.TooDifferent => &.{},
        else => |e| return e,
    };
    defer allocator.free(runs);
    return diff.pairRuns(allocator, runs, old_hashes.len, new_hashes.len);
}

fn pixelsDiffer(a: *const [3]u8, b: *const [3]u8) bool {
    const dr = @abs(@as(i16, a[0]) - @as(i16, b[0]));
    const dg = @abs(@as(i16, a[1]) - @as(i16, b[1]));
    const db = @abs(@as(i16, a[2]) - @as(i16, b[2]));
    return dr > CHANNEL_THRESHOLD or dg > CHANNEL_THRESHOLD or db > CHANNEL_THRESHOLD;
}

/// Call `visitor.differs(x, y, old_px, new_px)` for each pixel that differs, `bpp` bytes
/// each, those past either's edges taken as white there
fn forEachDiff(comptime bpp: usize, old: Raster, new: Raster, visitor: anytype) void {
    const pixelAt = struct {
        fn pixelAt(row: []const u8, x: usize) *const [3]u8 {
            return if (x * bpp < row.len) row[x * bpp ..][0..3] else &.{ 255, 255, 255 };
        }
    }.pixelAt;
    for (0..@max(old.h, new.h)) |y| {
        const old_row = old.row(bpp, y);
        const new_row = new.row(bpp, y);
        if (std.mem.eql(u8, old_row, new_row)) continue;
        for (0..@max(old.w, new.w)) |x| {
            const a = pixelAt(old_row, x);
            const b = pixelAt(new_row, x);
            if (pixelsDiffer(a, b)) visitor.differs(x, y, a, b);
        }
    }
}

fn isNearWhite(px: *const [3]u8) bool {
    return px[0] >= WHITE_THRESHOLD and px[1] >= WHITE_THRESHOLD and px[2] >= WHITE_THRESHOLD;
}

const Cell = struct {
    changed: u8 = 0,
    old_ink_only: u8 = 0,
    new_ink_only: u8 = 0,
    visited: bool = false,
    x0: u16 = std.math.maxInt(u16),
    y0: u16 = std.math.maxInt(u16),
    x1: u16 = 0,
    y1: u16 = 0,
};

const DiffScratch = struct {
    grid: std.ArrayList(Cell) = .empty,
    queue: std.ArrayList(usize) = .empty,

    fn deinit(self: *DiffScratch, allocator: Allocator) void {
        self.grid.deinit(allocator);
        self.queue.deinit(allocator);
    }
};

const DiffGrid = struct {
    cells: []Cell,
    w: usize,
    h: usize,

    fn differs(self: DiffGrid, x: usize, y: usize, a: *const [3]u8, b: *const [3]u8) void {
        const cell = &self.cells[(y / CELL) * self.w + (x / CELL)];
        cell.changed +|= 1;
        const a_white = isNearWhite(a);
        const b_white = isNearWhite(b);
        if (!a_white and b_white) cell.old_ink_only +|= 1;
        if (a_white and !b_white) cell.new_ink_only +|= 1;
        const ux: u16 = @intCast(x);
        const uy: u16 = @intCast(y);
        cell.x0 = @min(cell.x0, ux);
        cell.y0 = @min(cell.y0, uy);
        cell.x1 = @max(cell.x1, ux + 1);
        cell.y1 = @max(cell.y1, uy + 1);
    }
};

const ComponentBox = struct {
    kind: Kind,
    x0: u16,
    y0: u16,
    x1: u16,
    y1: u16,
};

/// The changed cells reached from `start_idx`, one of them, as a box
fn floodComponent(allocator: Allocator, grid: DiffGrid, queue: *std.ArrayList(usize), start_idx: usize) Allocator.Error!ComponentBox {
    const cells = grid.cells;
    cells[start_idx].visited = true;
    queue.clearRetainingCapacity();
    try queue.append(allocator, start_idx);

    var bx0: u16 = std.math.maxInt(u16);
    var by0: u16 = std.math.maxInt(u16);
    var bx1: u16 = 0;
    var by1: u16 = 0;
    var total_changed: usize = 0;
    var total_old_only: usize = 0;
    var total_new_only: usize = 0;

    var q_idx: usize = 0;
    while (q_idx < queue.items.len) : (q_idx += 1) {
        const idx = queue.items[q_idx];
        const cell = cells[idx];
        bx0 = @min(bx0, cell.x0);
        by0 = @min(by0, cell.y0);
        bx1 = @max(bx1, cell.x1);
        by1 = @max(by1, cell.y1);
        total_changed += cell.changed;
        total_old_only += cell.old_ink_only;
        total_new_only += cell.new_ink_only;

        const cx = idx % grid.w;
        const cy = idx / grid.w;
        for (cy -| BRIDGE_CELLS..@min(cy + BRIDGE_CELLS + 1, grid.h)) |ny| {
            for (cx -| BRIDGE_CELLS..@min(cx + BRIDGE_CELLS + 1, grid.w)) |nx| {
                const nidx = ny * grid.w + nx;
                if (cells[nidx].visited or cells[nidx].changed < MIN_CELL_PIXELS) continue;
                cells[nidx].visited = true;
                try queue.append(allocator, nidx);
            }
        }
    }

    const kind: Kind = if (total_old_only > 0 and total_new_only == 0 and total_old_only * 4 >= total_changed * 3)
        .delete
    else if (total_new_only > 0 and total_old_only == 0 and total_new_only * 4 >= total_changed * 3)
        .insert
    else
        .replace;
    return .{ .kind = kind, .x0 = bx0, .y0 = by0, .x1 = bx1, .y1 = by1 };
}

const PageRender = struct { doc: *Pdf, page: usize, scale: f32 };

fn renderInto(_: Allocator, fz: *Context, in: PageRender, out: *?RenderedPage, _: diff.Cancel) Error!void {
    out.* = try renderPageContents(fz, in.doc, in.page, in.scale);
}

fn diffPagePair(
    allocator: Allocator,
    io: Io,
    ctx: *mupdf.Ctx,
    worker: ?*mupdf.Ctx,
    old: PageRender,
    new: PageRender,
    scratch: *DiffScratch,
    out: *std.ArrayList(VisualChange),
) Error!void {
    var rendered: [2]?RenderedPage = .{ null, null };
    defer for (rendered, [2]*mupdf.Ctx{ ctx, worker orelse ctx }) |r, owner| if (r) |p| p.deinit(mupdf.context(owner));
    try readBoth(PageRender, ?RenderedPage, renderInto, allocator, io, ctx, worker, old, new, &rendered, null);
    const old_r = rendered[0].?;
    const new_r = rendered[1].?;

    const gw = std.math.divCeil(usize, @max(old_r.raster.w, new_r.raster.w), CELL) catch unreachable;
    const gh = std.math.divCeil(usize, @max(old_r.raster.h, new_r.raster.h), CELL) catch unreachable;
    try scratch.grid.resize(allocator, gw * gh);
    const grid: DiffGrid = .{ .cells = scratch.grid.items, .w = gw, .h = gh };
    @memset(grid.cells, .{});
    forEachDiff(3, old_r.raster, new_r.raster, grid);

    const start_len = out.items.len;
    for (0..grid.cells.len) |i| {
        if (grid.cells[i].visited or grid.cells[i].changed < MIN_CELL_PIXELS) continue;
        const box = try floodComponent(allocator, grid, &scratch.queue, i);
        // On at least one of the pages, as its pixels are
        try out.append(allocator, .{ .kind = box.kind, .sides = .{ old_r.mark(old.page, box), new_r.mark(new.page, box) } });
    }

    std.mem.sort(VisualChange, out.items[start_len..], {}, struct {
        fn lessThan(_: void, a: VisualChange, b: VisualChange) bool {
            const ar = (a.sides[1] orelse a.sides[0].?).rect;
            const br = (b.sides[1] orelse b.sides[0].?).rect;
            if (@abs(ar.y0 - br.y0) > 4.0) return ar.y0 < br.y0;
            return ar.x0 < br.x0;
        }
    }.lessThan);
}

/// A page only in `version`, as a change
fn wholePage(version: Version, page: usize, size: [2]f32) VisualChange {
    const mark: Mark = .{ .page = page, .rect = .{ .x0 = 0, .y0 = 0, .x1 = size[0], .y1 = size[1] } };
    return switch (version) {
        .old => .{ .kind = .delete, .sides = .{ mark, null }, .whole_page = true },
        .new => .{ .kind = .insert, .sides = .{ null, mark }, .whole_page = true },
    };
}

fn analyzeVisual(allocator: Allocator, io: Io, ctx: *mupdf.Ctx, old: Files.Source, new: Files.Source, cancel: diff.Cancel) Error!Comparison {
    if (diff.isCanceled(cancel)) return error.Canceled;

    const worker = mupdf.Ctx.clone(ctx);
    defer if (worker) |w| w.deinit();
    const old_fz = mupdf.context(ctx);
    const new_fz = mupdf.context(worker orelse ctx);

    const old_doc = Write.openUnlocked(old_fz, old) catch return error.OpenFailed;
    defer mc.pdf_drop_document(old_fz, old_doc);
    const new_doc = Write.openUnlocked(new_fz, new) catch return error.OpenFailed;
    defer mc.pdf_drop_document(new_fz, new_doc);

    var metas: [2]PageMeta = .{ .{}, .{} };
    defer for (&metas) |*m| m.deinit(allocator);
    try readBoth(*Pdf, PageMeta, readPageMeta, allocator, io, ctx, worker, old_doc, new_doc, &metas, cancel);

    const sheets = try pairVisualPages(allocator, metas[0].hashes.items, metas[1].hashes.items, cancel);
    errdefer allocator.free(sheets);

    var visual_changes: std.ArrayList(VisualChange) = .empty;
    errdefer visual_changes.deinit(allocator);
    var anchors: std.ArrayList(Anchor) = .empty;
    errdefer anchors.deinit(allocator);
    var scratch: DiffScratch = .{};
    defer scratch.deinit(allocator);

    for (sheets) |sheet| {
        if (diff.isCanceled(cancel)) return error.Canceled;
        const op = sheet.old orelse {
            const p = sheet.new.?;
            try visual_changes.append(allocator, wholePage(.new, p, metas[1].sizes.items[p]));
            continue;
        };
        const np = sheet.new orelse {
            try visual_changes.append(allocator, wholePage(.old, op, metas[0].sizes.items[op]));
            continue;
        };
        const old_sz = metas[0].sizes.items[op];
        const new_sz = metas[1].sizes.items[np];
        try appendAnchor(allocator, &anchors, .{ .{ .page = op, .y = 0 }, .{ .page = np, .y = 0 } });
        try appendAnchor(allocator, &anchors, .{
            .{ .page = op, .y = @max(0.0, old_sz[1] - 1.0) },
            .{ .page = np, .y = @max(0.0, new_sz[1] - 1.0) },
        });
        const scale = visualScale(old_sz, new_sz);
        try diffPagePair(
            allocator,
            io,
            ctx,
            worker,
            .{ .doc = old_doc, .page = op, .scale = scale },
            .{ .doc = new_doc, .page = np, .scale = scale },
            &scratch,
            &visual_changes,
        );
    }

    const old_tops = try metas[0].tops.toOwnedSlice(allocator);
    errdefer allocator.free(old_tops);
    const new_tops = try metas[1].tops.toOwnedSlice(allocator);
    errdefer allocator.free(new_tops);
    const owned_visual = try visual_changes.toOwnedSlice(allocator);
    errdefer allocator.free(owned_visual);
    const owned_anchors = try anchors.toOwnedSlice(allocator);
    return .{
        .allocator = allocator,
        .page_tops = .{ old_tops, new_tops },
        .sheets = sheets,
        .anchors = owned_anchors,
        .data = .{ .visual = owned_visual },
    };
}

/// Paints the pixels that differ on both masks, where each has them
const MaskPainter = struct {
    const colors = [2][4]u8{ .{ 132, 16, 21, 150 }, .{ 26, 114, 73, 150 } };

    masks: [2][]u8,
    rasters: [2]Raster,

    fn differs(self: MaskPainter, x: usize, y: usize, _: *const [3]u8, _: *const [3]u8) void {
        for (self.masks, self.rasters, colors) |mask, r, color| {
            if (x < r.w and y < r.h) mask[(y * r.w + x) * 4 ..][0..4].* = color;
        }
    }
};

/// Scale (px/pt) used to compare a pair of pages of sizes `old_size` and `new_size` in points
pub fn visualScale(old_size: [2]f32, new_size: [2]f32) f32 {
    return @min(VISUAL_SCALE, VISUAL_MAX_DIM / @max(old_size[0], old_size[1], new_size[0], new_size[1]));
}

/// Premultiplied RGBA overlays for a pair of rendered RGBA pages, each the size of its page
/// with no gaps between rows: transparent where the colors match within
/// `CHANNEL_THRESHOLD`, crimson on old, emerald on new. Caller frees both.
pub fn diffRgba(allocator: Allocator, old: Raster, new: Raster) Allocator.Error![2][]u8 {
    const old_mask = try allocator.alloc(u8, old.w * old.h * 4);
    errdefer allocator.free(old_mask);
    const new_mask = try allocator.alloc(u8, new.w * new.h * 4);
    @memset(old_mask, 0);
    @memset(new_mask, 0);
    forEachDiff(4, old, new, MaskPainter{ .masks = .{ old_mask, new_mask }, .rasters = .{ old, new } });
    return .{ old_mask, new_mask };
}
