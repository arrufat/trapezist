//! OCR text-layer generation, inspection, editing, removal, and standalone file recognition.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const mc = @import("mupdf_c");
const mupdf = @import("../mupdf.zig");
const geometry = @import("../geometry.zig");
const name = mupdf.pdfName;
const Document = @import("../Document.zig");
const Edit = @import("Edit.zig");
const FontMap = @import("FontMap.zig");
const ocr = @import("../ocr.zig");

const Rect = mc.fz_rect;
const Point = mc.fz_point;
const Obj = mc.pdf_obj;
const Error = Edit.Error;

/// Recognized lines to overlay as invisible searchable text on `page_index`.
pub const TextLayer = struct {
    page_index: usize,
    lines: []const ocr.Line,
    /// When set, restricts replacement to this rectangle (in page points, y-down), preserving
    /// any previously recognized words outside it.
    area: ?geometry.RectPt = null,
};

/// Options for standalone `recognizeFile`.
pub const RecognizeFileOptions = struct {
    ocr: ocr.Options,
    /// Skip pages that already contain extractable text.
    skip_text: bool = true,
};

/// CMap header shared by the glyphless OCR font and embedded subset ToUnicode tables.
pub const cmap_header =
    \\/CIDInit /ProcSet findresource begin
    \\12 dict begin
    \\begincmap
    \\/CIDSystemInfo << /Registry (Adobe) /Ordering (UCS) /Supplement 0 >> def
    \\/CMapName /Adobe-Identity-UCS def
    \\/CMapType 2 def
    \\1 begincodespacerange
    \\<0000> <FFFF>
    \\endcodespacerange
    \\
;

/// CMap footer paired with `cmap_header`.
pub const cmap_footer =
    \\endcmap
    \\CMapName currentdict /CMap defineresource pop
    \\end
    \\end
    \\
;

/// Tesseract's Apache-2.0 glyphless font (`pdf.ttf`): one blank glyph, 0.5 em wide, 1.0 em tall.
const glyphless = @embedFile("glyphless.ttf");

// ---- Edit-level PDF text-layer operations ----

/// Overlays each layer's lines as invisible `/TpzOcr` text on its target page.
pub fn addTextLayers(ed: Edit, layers: []const TextLayer) Error!void {
    const font = try glyphlessFont(ed);
    defer mc.pdf_drop_obj(ed.fz, font);
    for (layers) |l| {
        if (l.area) |area| {
            var arena: std.heap.ArenaAllocator = .init(ed.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            const kept = try linesOutside(a, try readTextLayer(ed, a, l.page_index), mupdf.fzRect(area));
            const lines = try a.alloc(ocr.Line, kept.len + l.lines.len);
            @memcpy(lines[0..kept.len], kept);
            @memcpy(lines[kept.len..], l.lines);
            std.mem.sortUnstable(ocr.Line, lines, {}, readingOrder);
            try addTextLayer(ed, l.page_index, lines, font);
        } else try addTextLayer(ed, l.page_index, l.lines, font);
    }
}

fn readingOrder(_: void, a: ocr.Line, b: ocr.Line) bool {
    if (a.box.y1 != b.box.y1) return a.box.y1 < b.box.y1;
    return a.box.x0 < b.box.x0;
}

/// Removes previously overlaid OCR words whose centers fall inside `area_pt`.
/// Returns true if any words were removed.
pub fn removeTextLayerIn(ed: Edit, index: usize, area_pt: geometry.RectPt) Error!bool {
    const area = mupdf.fzRect(area_pt);
    var arena: std.heap.ArenaAllocator = .init(ed.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const lines = try readTextLayer(ed, a, index);
    const kept = try linesOutside(a, lines, area);
    if (wordCount(kept) == wordCount(lines)) return false;
    if (kept.len == 0) return removeTextLayer(ed, index);
    const font = try glyphlessFont(ed);
    defer mc.pdf_drop_obj(ed.fz, font);
    try addTextLayer(ed, index, kept, font);
    return true;
}

/// Reports whether page `index` has OCR text-layer words centered inside `area_pt`.
pub fn hasTextLayerIn(ed: Edit, index: usize, area_pt: geometry.RectPt) Error!bool {
    const area = mupdf.fzRect(area_pt);
    var arena: std.heap.ArenaAllocator = .init(ed.allocator);
    defer arena.deinit();
    for (try readTextLayer(ed, arena.allocator(), index)) |line| {
        for (line.words) |word| if (inside(word.box, area)) return true;
    }
    return false;
}

/// Replaces OCR text-layer words overlapping `band_pt` with UTF-8 `text` (or deletes them if empty).
pub fn retypeTextLayer(ed: Edit, index: usize, band_pt: geometry.RectPt, text: []const u8, origin: Point, size: f32) Error!void {
    const band = mupdf.fzRect(band_pt);
    var arena: std.heap.ArenaAllocator = .init(ed.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const lines = try readTextLayer(ed, a, index);
    var was: ?Rect = null;
    for (lines) |line| for (line.words) |word| if (overlaps(word.box, band)) {
        was = if (was) |r| mc.fz_union_rect(r, word.box) else word.box;
    };
    const kept = try linesWithout(a, lines, band, overlaps);

    var chars: std.ArrayList(u21) = .empty;
    var it = (std.unicode.Utf8View.init(text) catch return ed.fail("Not UTF-8")).iterator();
    while (it.nextCodepoint()) |char| try chars.append(a, if (FontMap.isSpace(char) or char == '\n') ' ' else char);
    const trimmed = std.mem.trim(u21, chars.items, &.{' '});
    var all: std.ArrayList(ocr.Line) = .empty;
    try all.appendSlice(a, kept);
    if (trimmed.len > 0) {
        const n: f32 = @floatFromInt(trimmed.len);
        const box = was orelse Rect{ .x0 = origin.x, .y0 = origin.y - size, .x1 = origin.x + n * 0.5 * size, .y1 = origin.y };
        const pitch = (box.x1 - box.x0) / n;
        var words: std.ArrayList(ocr.Word) = .empty;
        var start: usize = 0;
        while (start < trimmed.len) {
            const end = std.mem.findScalarPos(u21, trimmed, start, ' ') orelse trimmed.len;
            if (end > start) try words.append(a, .{
                .box = .{ .x0 = box.x0 + pitch * @as(f32, @floatFromInt(start)), .y0 = box.y0, .x1 = box.x0 + pitch * @as(f32, @floatFromInt(end)), .y1 = box.y1 },
                .text = trimmed[start..end],
            });
            start = end + 1;
        }
        try all.append(a, lineOf(words.items));
    }
    if (all.items.len == 0) {
        _ = try removeTextLayer(ed, index);
        return;
    }
    std.mem.sortUnstable(ocr.Line, all.items, {}, readingOrder);
    const font = try glyphlessFont(ed);
    defer mc.pdf_drop_obj(ed.fz, font);
    try addTextLayer(ed, index, all.items, font);
}

/// Removes OCR text layers from all `pages`; returns how many pages had a layer removed.
pub fn removeTextLayers(ed: Edit, pages: []const usize) Error!usize {
    var n: usize = 0;
    for (pages) |p| n += @intFromBool(try removeTextLayer(ed, p));
    return n;
}

/// Reports whether page `index` has an OCR text layer (`/TpzOcr` form XObject).
pub fn hasTextLayer(ed: Edit, index: usize) mupdf.Error!bool {
    const xo = try pageXObjects(ed, index) orelse return false;
    const n: usize = @intCast(try ed.call(.pdf_dict_len, .{xo}));
    for (0..n) |i| if (try isTextLayer(ed, try ed.call(.pdf_dict_get_val, .{ xo, @as(c_int, @intCast(i)) }))) return true;
    return false;
}

fn overlaps(box: Rect, area: Rect) bool {
    return mc.fz_overlaps_rect(box, area) != 0;
}

fn wordCount(lines: []const ocr.Line) usize {
    var n: usize = 0;
    for (lines) |l| n += l.words.len;
    return n;
}

fn inside(box: Rect, area: Rect) bool {
    return mc.fz_is_point_inside_rect(.{ .x = (box.x0 + box.x1) / 2, .y = (box.y0 + box.y1) / 2 }, area) != 0;
}

fn linesOutside(arena: Allocator, lines: []const ocr.Line, area: Rect) Allocator.Error![]const ocr.Line {
    return linesWithout(arena, lines, area, inside);
}

fn linesWithout(arena: Allocator, lines: []const ocr.Line, area: Rect, comptime in: fn (Rect, Rect) bool) Allocator.Error![]const ocr.Line {
    var out: std.ArrayList(ocr.Line) = .empty;
    for (lines) |line| {
        var start: usize = 0;
        for (line.words, 0..) |word, i| {
            if (!in(word.box, area)) continue;
            if (i > start) try out.append(arena, lineOf(line.words[start..i]));
            start = i + 1;
        }
        if (line.words.len > start) try out.append(arena, lineOf(line.words[start..]));
    }
    return out.items;
}

fn lineOf(words: []const ocr.Word) ocr.Line {
    var box = words[0].box;
    for (words[1..]) |w| box = mc.fz_union_rect(box, w.box);
    return .{ .box = box, .words = words };
}

fn readTextLayer(ed: Edit, arena: Allocator, index: usize) Error![]const ocr.Line {
    const fz = ed.fz;
    const xo = try pageXObjects(ed, index) orelse return &.{};
    const n: usize = @intCast(try ed.call(.pdf_dict_len, .{xo}));
    const form = for (0..n) |i| {
        const f = try ed.call(.pdf_dict_get_val, .{ xo, @as(c_int, @intCast(i)) });
        if (try isTextLayer(ed, f)) break f;
    } else return &.{};
    const buf = try ed.call(.pdf_load_stream, .{form}) orelse return &.{};
    defer mc.fz_drop_buffer(fz, buf);
    var bytes: [*c]u8 = null;
    const len = mc.fz_buffer_storage(fz, buf, &bytes);
    return parseTextLayer(arena, bytes[0..len]);
}

fn parseTextLayer(arena: Allocator, ops: []const u8) Allocator.Error![]const ocr.Line {
    var lines: std.ArrayList(ocr.Line) = .empty;
    var words: std.ArrayList(ocr.Word) = .empty;
    var nums: [6]f32 = @splat(0);
    var size: f32 = 0;
    var stretch: f32 = 100;
    var x: f32 = 0;
    var y: f32 = 0;
    var hex: []const u8 = "";
    var it = std.mem.tokenizeAny(u8, ops, " \n\r\t");
    while (it.next()) |tok| {
        if (std.fmt.parseFloat(f32, tok)) |v| {
            std.mem.copyForwards(f32, nums[0..5], nums[1..]);
            nums[5] = v;
        } else |_| if (tok[0] == '<') {
            hex = std.mem.trim(u8, tok, "<>");
        } else if (std.mem.eql(u8, tok, "Tf")) {
            try endLine(arena, &lines, &words);
            size = nums[5];
        } else if (std.mem.eql(u8, tok, "Tz")) {
            stretch = nums[5];
        } else if (std.mem.eql(u8, tok, "Tm")) {
            x = nums[4];
            y = nums[5];
        } else if (std.mem.eql(u8, tok, "Tj")) {
            const codes = hex.len / 4;
            if (codes == 0 or size <= 0) continue;
            var text: std.ArrayList(u21) = .empty;
            for (0..codes) |i| try text.append(arena, std.fmt.parseInt(u16, hex[4 * i ..][0..4], 16) catch '?');
            const width = stretch / 100 * @as(f32, @floatFromInt(codes)) * 0.5 * size;
            const spaced = text.items.len > 1 and text.items[text.items.len - 1] == ' ';
            const shown: usize = codes - @intFromBool(spaced);
            const w = width * @as(f32, @floatFromInt(shown)) / @as(f32, @floatFromInt(codes));
            try words.append(arena, .{
                .box = .{ .x0 = x, .y0 = y - size, .x1 = x + w, .y1 = y },
                .text = text.items[0..shown],
            });
        }
    }
    try endLine(arena, &lines, &words);
    return lines.items;
}

fn endLine(arena: Allocator, lines: *std.ArrayList(ocr.Line), words: *std.ArrayList(ocr.Word)) Allocator.Error!void {
    if (words.items.len == 0) return;
    try lines.append(arena, lineOf(try words.toOwnedSlice(arena)));
}

fn addTextLayer(ed: Edit, index: usize, lines: []const ocr.Line, font: *Obj) Error!void {
    if (lines.len == 0) return;
    _ = try removeTextLayer(ed, index);
    const fz = ed.fz;
    const pv = try ed.pageView(index);
    var ops: std.Io.Writer.Allocating = .init(ed.allocator);
    defer ops.deinit();
    writeTextLayer(&ops.writer, pv.h, lines) catch return error.OutOfMemory;

    const res = try ed.call(.pdf_new_dict, .{ ed.pdf, @as(c_int, 1) }) orelse return ed.fail("No object");
    defer mc.pdf_drop_obj(fz, res);
    const fonts = try ed.call(.pdf_dict_put_dict, .{ res, name("Font"), @as(c_int, 1) });
    try ed.call(.pdf_dict_puts, .{ fonts, "TpzOcr", font });
    const written = ops.written();
    const buf = try ed.call(.fz_new_buffer_from_copied_data, .{ written.ptr, written.len });
    defer mc.fz_drop_buffer(fz, buf);
    try ed.stampForm(pv, res, buf);
}

fn pageXObjects(ed: Edit, index: usize) mupdf.Error!?*Obj {
    const page = try ed.call(.pdf_lookup_page_obj, .{ ed.pdf, @as(c_int, @intCast(index)) });
    const res = try ed.call(.pdf_dict_get_inheritable, .{ page, name("Resources") });
    return mupdf.get(ed.fz, res, "XObject");
}

fn isTextLayer(ed: Edit, form: ?*Obj) mupdf.Error!bool {
    return try mupdf.getPath(ed.fz, form, "Resources/Font/TpzOcr") != null;
}

fn removeTextLayer(ed: Edit, index: usize) Error!bool {
    const fz = ed.fz;
    const page = try ed.call(.pdf_lookup_page_obj, .{ ed.pdf, @as(c_int, @intCast(index)) });
    const contents = try mupdf.get(fz, page, "Contents");
    if (try ed.call(.pdf_is_array, .{contents}) == 0) return false;
    const xo = try pageXObjects(ed, index) orelse return false;
    var removed = false;
    var i: c_int = try ed.call(.pdf_dict_len, .{xo});
    while (i > 0) {
        i -= 1;
        if (!try isTextLayer(ed, try ed.call(.pdf_dict_get_val, .{ xo, i }))) continue;
        const key = try ed.call(.pdf_dict_get_key, .{ xo, i });
        var tail_buf: [64]u8 = undefined;
        const tail = std.fmt.bufPrint(&tail_buf, "Q\nq /{s} Do Q\n", .{try mupdf.toName(fz, key)}) catch continue;
        const at = try findStream(ed, contents.?, tail) orelse continue;
        const closing = try ed.newStream("Q\n");
        defer mc.pdf_drop_obj(fz, closing);
        try ed.call(.pdf_array_put, .{ contents, @as(c_int, @intCast(at)), closing });
        try ed.call(.pdf_dict_del, .{ xo, key });
        removed = true;
    }
    return removed;
}

fn findStream(ed: Edit, array: *Obj, data: []const u8) Error!?usize {
    const fz = ed.fz;
    for (0..try mupdf.arrayLen(fz, array)) |j| {
        const s = try mupdf.arrayGet(fz, array, j);
        if (try ed.call(.pdf_is_stream, .{s}) == 0) continue;
        const buf = try ed.call(.pdf_load_stream, .{s}) orelse continue;
        defer mc.fz_drop_buffer(fz, buf);
        var bytes: [*c]u8 = null;
        const len = mc.fz_buffer_storage(fz, buf, &bytes);
        if (len == data.len and std.mem.eql(u8, bytes[0..len], data)) return j;
    }
    return null;
}

fn writeTextLayer(out: *std.Io.Writer, h: f32, lines: []const ocr.Line) std.Io.Writer.Error!void {
    try out.print("1 0 0 -1 0 {d} cm BT 3 Tr\n", .{h});
    for (lines) |line| {
        const size = line.box.y1 - line.box.y0;
        if (size <= 0) continue;
        try out.print("/TpzOcr {d:.2} Tf\n", .{size});
        for (line.words, 0..) |word, i| {
            const last = i + 1 == line.words.len;
            var codes: usize = @intFromBool(!last);
            for (word.text) |char| codes += @intFromBool(isTextCode(char));
            if (codes == 0) continue;
            const width = if (last) word.box.x1 - word.box.x0 else line.words[i + 1].box.x0 - word.box.x0;
            const natural = @as(f32, @floatFromInt(codes)) * 0.5 * size;
            const stretch = 100 * @max(width, 0.01 * natural) / natural;
            try out.print("{d:.2} Tz 1 0 0 -1 {d:.2} {d:.2} Tm <", .{ stretch, word.box.x0, line.box.y1 });
            for (word.text) |char| if (isTextCode(char)) try out.print("{x:0>4}", .{char});
            if (!last) try out.writeAll("0020");
            try out.writeAll("> Tj\n");
        }
    }
    try out.writeAll("ET\n");
}

fn isTextCode(char: u21) bool {
    return char <= 0xFFFF and !(char >= 0xD800 and char < 0xE000);
}

fn glyphlessFont(ed: Edit) Error!*Obj {
    const fz = ed.fz;
    const program = try ed.newStream(glyphless);
    defer mc.pdf_drop_obj(fz, program);
    try ed.call(.pdf_dict_put_int, .{ program, name("Length1"), @as(i64, glyphless.len) });

    const desc = try ed.call(.pdf_add_new_dict, .{ ed.pdf, @as(c_int, 10) }) orelse return ed.fail("No object");
    defer mc.pdf_drop_obj(fz, desc);
    try ed.call(.pdf_dict_put, .{ desc, name("Type"), name("FontDescriptor") });
    try ed.call(.pdf_dict_put_name, .{ desc, name("FontName"), "GlyphLessFont" });
    try ed.call(.pdf_dict_put_int, .{ desc, name("Flags"), @as(i64, 5) });
    try ed.call(.pdf_dict_put_rect, .{ desc, name("FontBBox"), Rect{ .x0 = 0, .y0 = 0, .x1 = 500, .y1 = 1000 } });
    try ed.call(.pdf_dict_put_int, .{ desc, name("ItalicAngle"), @as(i64, 0) });
    try ed.call(.pdf_dict_put_int, .{ desc, name("Ascent"), @as(i64, 1000) });
    try ed.call(.pdf_dict_put_int, .{ desc, name("Descent"), @as(i64, 0) });
    try ed.call(.pdf_dict_put_int, .{ desc, name("CapHeight"), @as(i64, 1000) });
    try ed.call(.pdf_dict_put_int, .{ desc, name("StemV"), @as(i64, 80) });
    try ed.call(.pdf_dict_put, .{ desc, name("FontFile2"), program });

    const map = try ed.allocator.alloc(u8, 2 * 0x10000);
    defer ed.allocator.free(map);
    for (0..0x10000) |i| map[2 * i ..][0..2].* = .{ 0, 1 };
    const cid_to_gid = try ed.newStream(map);
    defer mc.pdf_drop_obj(fz, cid_to_gid);

    const cid = try ed.call(.pdf_add_new_dict, .{ ed.pdf, @as(c_int, 7) }) orelse return ed.fail("No object");
    defer mc.pdf_drop_obj(fz, cid);
    try ed.call(.pdf_dict_put, .{ cid, name("Type"), name("Font") });
    try ed.call(.pdf_dict_put, .{ cid, name("Subtype"), name("CIDFontType2") });
    try ed.call(.pdf_dict_put_name, .{ cid, name("BaseFont"), "GlyphLessFont" });
    const info = try ed.call(.pdf_dict_put_dict, .{ cid, name("CIDSystemInfo"), @as(c_int, 3) });
    try ed.call(.pdf_dict_put_text_string, .{ info, name("Registry"), "Adobe" });
    try ed.call(.pdf_dict_put_text_string, .{ info, name("Ordering"), "Identity" });
    try ed.call(.pdf_dict_put_int, .{ info, name("Supplement"), @as(i64, 0) });
    try ed.call(.pdf_dict_put, .{ cid, name("FontDescriptor"), desc });
    try ed.call(.pdf_dict_put_int, .{ cid, name("DW"), @as(i64, 500) });
    try ed.call(.pdf_dict_put, .{ cid, name("CIDToGIDMap"), cid_to_gid });

    const to_unicode = try identityToUnicode(ed);
    defer mc.pdf_drop_obj(fz, to_unicode);

    const font = try ed.call(.pdf_add_new_dict, .{ ed.pdf, @as(c_int, 6) }) orelse return ed.fail("No object");
    errdefer mc.pdf_drop_obj(fz, font);
    try ed.call(.pdf_dict_put, .{ font, name("Type"), name("Font") });
    try ed.call(.pdf_dict_put, .{ font, name("Subtype"), name("Type0") });
    try ed.call(.pdf_dict_put_name, .{ font, name("BaseFont"), "GlyphLessFont" });
    try ed.call(.pdf_dict_put_name, .{ font, name("Encoding"), "Identity-H" });
    const descendants = try ed.call(.pdf_dict_put_array, .{ font, name("DescendantFonts"), @as(c_int, 1) });
    try ed.call(.pdf_array_push, .{ descendants, cid });
    try ed.call(.pdf_dict_put, .{ font, name("ToUnicode"), to_unicode });
    return font;
}

fn identityToUnicode(ed: Edit) Error!*Obj {
    var cmap: std.Io.Writer.Allocating = .init(ed.allocator);
    defer cmap.deinit();
    writeIdentityCMap(&cmap.writer) catch return error.OutOfMemory;
    return ed.newStream(cmap.written());
}

fn writeIdentityCMap(out: *std.Io.Writer) std.Io.Writer.Error!void {
    try out.writeAll(cmap_header);
    // CMap bfrange entries vary only in the low byte, cap at 100 per section, and exclude UTF-16 surrogates.
    var highs: [0x100 - 8]u8 = undefined;
    var n: usize = 0;
    for (0..0x100) |hi| if (hi < 0xD8 or hi > 0xDF) {
        highs[n] = @intCast(hi);
        n += 1;
    };
    var i: usize = 0;
    while (i < highs.len) : (i += 100) {
        const section = highs[i..@min(i + 100, highs.len)];
        try out.print("{d} beginbfrange\n", .{section.len});
        for (section) |hi| try out.print("<{x:0>2}00> <{x:0>2}ff> <{x:0>2}00>\n", .{ hi, hi, hi });
        try out.writeAll("endbfrange\n");
    }
    try out.writeAll(cmap_footer);
}

// ---- Document-level & standalone OCR workflows ----

/// Adds invisible OCR text layers in a single undo step.
pub fn addTextLayersDoc(doc: *Document, texts: []const TextLayer) !void {
    if (texts.len == 0) return error.InvalidArgument;
    for (texts) |l| if (l.page_index >= doc.pageCount()) return error.InvalidArgument;
    try doc.editStep("Recognize Text", false, error.MarkFailed, addTextLayers, .{texts});
    doc.has_text_layer = true;
    for (texts) |l| doc.invalidatePage(l.page_index);
    doc.noteStep(.any, null, &.{});
    doc.notify(.all_pages);
}

/// Runs Tesseract OCR on `page_index` using a worker context. Thread-safe.
pub fn recognizePage(doc: *Document, allocator: Allocator, worker_ctx: *mupdf.Ctx, page_index: usize, opts: ocr.Options) !ocr.Page {
    const dl = doc.acquireDisplayList(worker_ctx, page_index) orelse return error.RenderFailed;
    defer mupdf.dropDisplayList(worker_ctx, dl);
    return ocr.recognize(allocator, doc.io, worker_ctx, dl, opts);
}

/// Runs OCR across `pages` into `texts`, optionally skipping pages that already contain text.
/// Updates `done` atomically after each page; returns `error.Canceled` if `opts.cancel` is set.
pub fn recognizePages(doc: *Document, allocator: Allocator, worker_ctx: *mupdf.Ctx, pages: []const usize, texts: []?ocr.Page, opts: ocr.Options, skip_text: bool, done: *std.atomic.Value(usize)) !void {
    std.debug.assert(texts.len == pages.len);
    for (pages, texts, 0..) |page, *r, i| {
        if (opts.cancel) |flag| if (flag.load(.monotonic)) return error.Canceled;
        if (!(skip_text and pageHasText(doc, worker_ctx, page))) r.* = try recognizePage(doc, allocator, worker_ctx, page, opts);
        done.store(i + 1, .release);
    }
}

/// Builds `TextLayer` slices borrowing lines from non-empty `texts`. Caller frees the returned slice.
pub fn recognizedLayers(allocator: Allocator, pages: []const usize, texts: []const ?ocr.Page, area: ?Document.SelectionRect) ![]TextLayer {
    var list: std.ArrayList(TextLayer) = .empty;
    errdefer list.deinit(allocator);
    for (pages, texts) |page, r| {
        const p = r orelse continue;
        if (p.lines.len == 0) continue;
        try list.append(allocator, .{ .page_index = page, .lines = p.lines, .area = area });
    }
    return list.toOwnedSlice(allocator);
}

/// Removes OCR text layers from `pages` in a single undo step; returns the number of pages modified.
pub fn removeTextLayersDoc(doc: *Document, pages: []const usize) !usize {
    for (pages) |p| if (p >= doc.pageCount()) return error.InvalidArgument;
    if (!try hasTextLayers(doc, pages)) return 0;
    const n = try doc.editStep("Remove Recognized Text", false, error.MarkFailed, removeTextLayers, .{pages});
    doc.has_text_layer = null;
    for (pages) |p| doc.invalidatePage(p);
    doc.noteStep(.any, null, &.{});
    doc.notify(.all_pages);
    return n;
}

/// Reports whether any of `pages` carries an OCR text layer.
pub fn hasTextLayers(doc: *Document, pages: []const usize) !bool {
    doc.doc.lock(doc.io);
    defer doc.doc.unlock(doc.io);
    const ed = try doc.editor();
    for (pages) |p| if (hasTextLayer(ed, p) catch return doc.fail(error.PagesFailed)) return true;
    return false;
}

/// Removes OCR text-layer words inside `area` on `page` in a single undo step.
pub fn removeTextLayerInDoc(doc: *Document, page: usize, area: Document.SelectionRect) !bool {
    if (page >= doc.pageCount()) return error.InvalidArgument;
    if (!try hasTextLayerInDoc(doc, page, area)) return false;
    _ = try doc.editStep("Remove Recognized Text", false, error.MarkFailed, removeTextLayerIn, .{ page, area });
    doc.has_text_layer = null;
    doc.invalidatePage(page);
    doc.noteStep(.any, null, &.{});
    doc.notify(.all_pages);
    return true;
}

/// Reports whether `page` has OCR text-layer words inside `area`.
pub fn hasTextLayerInDoc(doc: *Document, page: usize, area: Document.SelectionRect) !bool {
    if (!doc.isPdf() or page >= doc.pageCount()) return false;
    doc.doc.lock(doc.io);
    defer doc.doc.unlock(doc.io);
    const ed = try doc.editor();
    return hasTextLayerIn(ed, page, area) catch return doc.fail(error.PagesFailed);
}

/// Cached check for whether any page in `doc` carries an OCR text layer.
pub fn hasAnyTextLayer(doc: *Document) !bool {
    if (!doc.isPdf()) return false;
    if (doc.has_text_layer) |cached| return cached;
    doc.doc.lock(doc.io);
    defer doc.doc.unlock(doc.io);
    const ed = try doc.editor();
    for (0..doc.pageCount()) |p| if (hasTextLayer(ed, p) catch return doc.fail(error.PagesFailed)) {
        doc.has_text_layer = true;
        return true;
    };
    doc.has_text_layer = false;
    return false;
}

/// Reports whether `page_index` contains any non-blank text (visible or invisible). Thread-safe.
pub fn pageHasText(doc: *Document, worker_ctx: *mupdf.Ctx, page_index: usize) bool {
    const dl = doc.acquireDisplayList(worker_ctx, page_index) orelse return false;
    defer mupdf.dropDisplayList(worker_ctx, dl);
    const stext = (mupdf.call(mupdf.context(worker_ctx), .fz_new_stext_page_from_display_list, .{ dl, null }) catch return false) orelse return false;
    defer mupdf.dropStext(worker_ctx, stext);
    return mupdf.hasText(stext);
}

/// Strips OCR text layers from `src_path_z` and writes the result to `dest_path_z`.
/// Returns the number of pages modified.
pub fn removeTextLayersFile(
    allocator: Allocator,
    io: Io,
    src_path_z: [:0]const u8,
    dest_path_z: [:0]const u8,
    password_z: ?[:0]const u8,
) !usize {
    var err_buf: [256]u8 = @splat(0);
    const doc = try Document.open(allocator, io, src_path_z, password_z, &err_buf);
    defer doc.deinit();
    if (!doc.isPdf()) return error.NotPdf;
    const pages = try allocator.alloc(usize, doc.pageCount());
    defer allocator.free(pages);
    for (pages, 0..) |*p, i| p.* = i;
    const n = try removeTextLayersDoc(doc, pages);
    try doc.save(dest_path_z, false);
    return n;
}

/// Recognizes text on `src_path_z`, overlays invisible OCR layers, and writes to `dest_path_z`.
/// Returns the number of pages that received recognized text.
pub fn recognizeFile(
    allocator: Allocator,
    io: Io,
    src_path_z: [:0]const u8,
    dest_path_z: [:0]const u8,
    password_z: ?[:0]const u8,
    opts: RecognizeFileOptions,
) !usize {
    var err_buf: [256]u8 = @splat(0);
    const doc = try Document.open(allocator, io, src_path_z, password_z, &err_buf);
    defer doc.deinit();
    if (!doc.isPdf()) return error.NotPdf;

    var pages_read: std.ArrayList(ocr.Page) = .empty;
    defer {
        for (pages_read.items) |*p| p.deinit();
        pages_read.deinit(allocator);
    }
    var text_layers: std.ArrayList(TextLayer) = .empty;
    defer text_layers.deinit(allocator);
    for (0..doc.pageCount()) |page| {
        if (opts.ocr.cancel) |cancel| if (cancel.load(.monotonic)) return error.Canceled;
        if (opts.skip_text and pageHasText(doc, doc.root_ctx, page)) continue;
        try pages_read.ensureUnusedCapacity(allocator, 1);
        pages_read.appendAssumeCapacity(try recognizePage(doc, allocator, doc.root_ctx, page, opts.ocr));
        const lines = pages_read.items[pages_read.items.len - 1].lines;
        if (lines.len > 0) try text_layers.append(allocator, .{ .page_index = page, .lines = lines });
    }
    if (text_layers.items.len > 0) try addTextLayersDoc(doc, text_layers.items);
    try doc.save(dest_path_z, false);
    return text_layers.items.len;
}
