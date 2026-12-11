//! Two versions of a PDF compared by their words, in a report PDF: each old page beside
//! its new one, deletions struck out, insertions highlighted, each change bookmarked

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
    var beside: Files.Beside = try .init(dest_path_z);
    errdefer beside.abandon(io);
    const summary = try compareTo(
        std.heap.c_allocator,
        ctx,
        old,
        new,
        beside.path(),
        labels,
        cancel,
    );
    if (summary.identical()) {
        beside.abandon(io);
        return summary;
    }
    beside.commit(io, dest_path_z) catch return error.CompareFailed;
    return summary;
}

fn compareTo(allocator: Allocator, ctx: *mupdf.Ctx, old: Files.Source, new: Files.Source, dest_path: [:0]const u8, labels: Labels, cancel: diff.Cancel) Error!Summary {
    const fz = mupdf.context(ctx);
    if (diff.isCanceled(cancel)) return error.Canceled;

    // The new version is read on another thread meanwhile
    const worker = mupdf.Ctx.clone(ctx);
    defer if (worker) |w| w.deinit();
    var reader: Reader = .{ .allocator = allocator, .ctx = worker orelse ctx, .file = new, .cancel = cancel };
    defer reader.words.deinit(allocator);
    const thread: ?std.Thread = if (worker != null) std.Thread.spawn(.{}, Reader.run, .{&reader}) catch null else null;
    var old_words: WordList = .{};
    defer old_words.deinit(allocator);
    const old_read = readWords(allocator, fz, old, &old_words, cancel);
    if (thread) |t| t.join() else reader.run();
    const old_doc = try old_read;
    defer mc.pdf_drop_document(fz, old_doc);
    if (reader.err) |e| return e;
    const new_words = &reader.words;

    if (old_words.words.items.len == 0 or new_words.words.items.len == 0) return error.NoText;
    const runs = try diff.diff(allocator, old_words.hashes.items, new_words.hashes.items, cancel);
    defer allocator.free(runs);
    const changes = try findChanges(allocator, runs);
    defer allocator.free(changes);
    const sheets = try diff.pairPages(allocator, runs, old_words.pages.items, new_words.pages.items, old_words.page_count, new_words.page_count);
    defer allocator.free(sheets);
    const summary = summarize(changes, sheets);
    if (summary.identical()) return summary;

    const new_doc = Write.openUnlocked(fz, new.path.ptr, Files.cPassword(new.password)) catch return error.OpenFailed;
    defer mc.pdf_drop_document(fz, new_doc);
    var sides = [2]Side{
        .{ .doc = old_doc, .words = &old_words, .annot_type = mc.PDF_ANNOT_STRIKE_OUT, .rgb = .{ 0.85, 0.15, 0.15 } },
        .{ .doc = new_doc, .words = new_words, .annot_type = mc.PDF_ANNOT_HIGHLIGHT, .rgb = .{ 0.35, 0.85, 0.45 } },
    };
    defer for (sides) |s| {
        allocator.free(s.sheet);
        allocator.free(s.place);
    };
    for (&sides) |*s| {
        s.sheet = try allocator.alloc(usize, s.words.page_count);
        s.place = try allocator.alloc(Write.Placement, s.words.page_count);
    }

    const title = try formatTemplate(allocator, labels.title, &.{ .{ .str = Io.Dir.path.basename(old.path) }, .{ .str = Io.Dir.path.basename(new.path) } });
    defer allocator.free(title);
    writeReport(allocator, fz, &sides, changes, sheets, labels, title, dest_path, cancel) catch |e| return switch (e) {
        error.MuPdf => error.CompareFailed,
        error.Canceled, error.OutOfMemory => |other| other,
    };
    return summary;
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
        const fz = mupdf.context(r.ctx);
        const doc = readWords(r.allocator, fz, r.file, &r.words, r.cancel) catch |e| {
            r.err = e;
            return;
        };
        mc.pdf_drop_document(fz, doc);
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

    fn deinit(self: *WordList, allocator: Allocator) void {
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

/// The words of `file` into `out`; the document stays open for the caller to drop
fn readWords(allocator: Allocator, fz: *Context, file: Files.Source, out: *WordList, cancel: diff.Cancel) Error!*Pdf {
    const doc = Write.openUnlocked(fz, file.path.ptr, Files.cPassword(file.password)) catch return error.OpenFailed;
    errdefer mc.pdf_drop_document(fz, doc);
    out.page_count = @intCast(mupdf.call(fz, .pdf_count_pages, .{doc}) catch return error.OpenFailed);
    var opts: mc.fz_stext_options = .{ .flags = mc.FZ_STEXT_DEHYPHENATE };
    for (0..out.page_count) |i| {
        if (diff.isCanceled(cancel)) return error.Canceled;
        const page = (mupdf.call(fz, .pdf_load_page, .{ doc, @as(c_int, @intCast(i)) }) catch return error.CompareFailed) orelse continue;
        defer mc.pdf_drop_page(fz, page);
        const stext = (mupdf.call(fz, .fz_new_stext_page_from_page, .{ @as(*mc.fz_page, @ptrCast(page)), &opts }) catch return error.CompareFailed) orelse continue;
        defer mc.fz_drop_stext_page(fz, stext);
        try out.addPage(allocator, stext, @intCast(i));
    }
    return doc;
}

// ---- Changes ----

const WordRange = struct { start: usize = 0, len: usize = 0 };

/// Words deleted, inserted, or both for a replacement
const Change = struct {
    old: WordRange = .{},
    new: WordRange = .{},

    fn kind(ch: Change) enum { insert, delete, replace } {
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
        .delete => try changes.append(allocator, .{ .old = .{ .start = r.a, .len = r.len } }),
        .insert => {
            const new: WordRange = .{ .start = r.b, .len = r.len };
            if (i > 0 and runs[i - 1].op == .delete) {
                changes.items[changes.items.len - 1].new = new;
            } else try changes.append(allocator, .{ .new = new });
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
const Side = struct {
    doc: *Pdf,
    words: *const WordList,
    annot_type: Edit.AnnotType,
    rgb: [3]f32,
    /// Per page: its sheet, and where it shows there
    sheet: []usize = &.{},
    place: []Write.Placement = &.{},

    /// Mark the words of `range`, one annotation per page; where the first one is
    fn mark(s: *const Side, allocator: Allocator, sheets: *SheetPage, range: WordRange, label: [:0]const u8, quads: *std.ArrayList(mc.fz_rect)) Edit.Error!?Spot {
        var first: ?Spot = null;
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

const Spot = struct { sheet: usize, y: f32 };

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
        const h = @max(prev.y1 - prev.y0, r.y1 - r.y0);
        const same_line = @abs(prev.y0 - r.y0) <= h * 0.4 and @abs(prev.y1 - r.y1) <= h * 0.4;
        if (same_line and r.x0 >= prev.x0 and r.x0 <= prev.x1 + h * 1.2) {
            prev.* = mc.fz_union_rect(prev.*, r);
            return;
        }
    }
    try quads.append(allocator, r);
}

fn writeReport(
    allocator: Allocator,
    fz: *Context,
    sides: *[2]Side,
    changes: []const Change,
    sheets: []const diff.Sheet,
    labels: Labels,
    title: [:0]const u8,
    dest_path: [:0]const u8,
    cancel: diff.Cancel,
) (Edit.Error || error{Canceled})!void {
    // After reading the words: annotations and fields show, but don't count as text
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
    const Bookmark = struct { at: Spot, title: [:0]u8 };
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
        var first: ?Spot = null;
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
