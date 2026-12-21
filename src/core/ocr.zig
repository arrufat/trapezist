//! OCR via MuPDF's Tesseract device, producing word boxes laid over pages as invisible text.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const mc = @import("mupdf_c");
const mupdf = @import("mupdf.zig");
const http = @import("http.zig");

pub const Rect = mc.fz_rect;

/// False in builds against MuPDF's Android AAR, which omits the OCR device.
pub const built_in = @hasDecl(mc, "tpz_fz_new_ocr_device");

const dpi: f32 = 300;
const max_side: f32 = 10000;

/// Recognized word with bounding box in PDF points (y-down) and Unicode codepoints.
pub const Word = struct {
    box: Rect,
    text: []const u21,
};

/// Horizontal line of recognized words in reading order.
pub const Line = struct {
    box: Rect,
    words: []const Word,
};

/// Arena-owned OCR output for one page; free with `deinit`.
pub const Page = struct {
    arena: std.heap.ArenaAllocator,
    lines: []const Line,

    pub fn deinit(p: *Page) void {
        p.arena.deinit();
    }
};

/// OCR execution options; `area` restricts recognition in PDF points when non-null.
pub const Options = struct {
    language: [:0]const u8,
    data_dir: [:0]const u8,
    cancel: ?*const std.atomic.Value(bool) = null,
    area: ?Rect = null,
};

var engine_state: std.atomic.Value(i8) = .init(-1);

/// Returns whether MuPDF's Tesseract OCR device is compiled in and operational (cached).
pub fn engineAvailable() bool {
    if (comptime !built_in) return false;
    var state = engine_state.load(.acquire);
    if (state < 0) {
        state = @intFromBool(probeEngine());
        engine_state.store(state, .release);
    }
    return state == 1;
}

fn probeEngine() bool {
    const fz = mc.fz_new_context_imp(null, null, 1, mupdf.version) orelse return false;
    defer mc.fz_drop_context(fz);
    mc.fz_set_warning_callback(fz, mupdf.Ctx.quiet, null);
    const target = mupdf.call(fz, .fz_new_device_of_size, .{@as(c_int, @sizeOf(mc.fz_device))}) catch return false;
    defer mc.fz_drop_device(fz, target);
    const area: Rect = .{ .x0 = 0, .y0 = 0, .x1 = 1, .y1 = 1 };
    const dev = mupdf.call(fz, .fz_new_ocr_device, .{ target, mc.fz_identity, area, 0, null, null, null, null }) catch return false;
    // Skip close_device so dropping does not run OCR on the empty 1x1 page.
    dev.*.close_device = null;
    mc.fz_drop_device(fz, dev);
    return true;
}

pub const max_model_bytes: usize = 128 * 1024 * 1024;
pub const best_url_prefix = "https://github.com/tesseract-ocr/tessdata_best/raw/main/";

const system_dirs: []const [:0]const u8 = if (builtin.os.tag == .windows) &.{
    "C:\\Program Files\\Tesseract-OCR\\tessdata",
    "C:\\Program Files (x86)\\Tesseract-OCR\\tessdata",
} else &.{
    "/usr/share/tessdata",
    "/usr/share/tesseract-ocr/5/tessdata",
    "/usr/share/tesseract-ocr/4.00/tessdata",
    "/usr/local/share/tessdata",
};

/// Returns the first tessdata directory (`TESSDATA_PREFIX` or system paths) containing at least one language model.
pub fn dataDir(io: Io) ?[:0]const u8 {
    if (std.c.getenv("TESSDATA_PREFIX")) |env| {
        const dir = std.mem.span(env);
        if (isDataDir(io, dir)) return dir;
    }
    for (system_dirs) |dir| if (isDataDir(io, dir)) return dir;
    return null;
}

/// Returns the first directory (`TESSDATA_PREFIX`, system dirs, or `cache_dir`) containing `<code >.traineddata`.
pub fn findLanguageDir(io: Io, code: []const u8, cache_dir: ?[:0]const u8) ?[:0]const u8 {
    if (!isValidLanguageCode(code)) return null;
    if (std.c.getenv("TESSDATA_PREFIX")) |env| {
        const dir = std.mem.span(env);
        if (hasLanguage(io, dir, code)) return dir;
    }
    for (system_dirs) |dir| if (hasLanguage(io, dir, code)) return dir;
    if (cache_dir) |dir| {
        if (hasLanguage(io, dir, code)) return dir;
    }
    return null;
}

fn hasLanguage(io: Io, dir: []const u8, code: []const u8) bool {
    if (!isValidLanguageCode(code)) return false;
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const path = std.fmt.bufPrint(&buf, "{s}/{s}.traineddata", .{ dir, code }) catch return false;
    Io.Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}

fn isValidLanguageCode(code: []const u8) bool {
    if (code.len == 0 or code.len > 31) return false;
    if (std.mem.eql(u8, code, "osd") or std.mem.eql(u8, code, "equ")) return false;
    for (code) |ch| {
        if (!((ch >= 'a' and ch <= 'z') or (ch >= '0' and ch <= '9') or ch == '_')) return false;
    }
    return true;
}

pub const Progress = http.Progress;

/// Downloads `<code>.traineddata` from `tessdata_best` and atomically writes it into `dest_dir`.
pub fn downloadLanguageWithProgress(allocator: Allocator, io: Io, code: []const u8, dest_dir: []const u8, progress_opt: ?*Progress) !void {
    if (!isValidLanguageCode(code)) return error.InvalidLanguage;
    var url_buf: [256]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "{s}{s}.traineddata", .{ best_url_prefix, code });
    const bytes = try http.fetchToLimitWithProgress(io, allocator, url, null, max_model_bytes, progress_opt);
    defer allocator.free(bytes);
    if (bytes.len == 0) return error.EmptyResponse;

    try Io.Dir.cwd().createDirPath(io, dest_dir);
    var dir = try Io.Dir.openDirAbsolute(io, dest_dir, .{});
    defer dir.close(io);

    var final_name_buf: [64]u8 = undefined;
    const final_name = try std.fmt.bufPrint(&final_name_buf, "{s}.traineddata", .{code});
    var atomic = try dir.createFileAtomic(io, final_name, .{ .replace = true });
    defer atomic.deinit(io);
    try atomic.file.writeStreamingAll(io, bytes);
    try atomic.replace(io);
}

/// Deletes `<code>.traineddata` from `dir_path` if present.
pub fn deleteLanguage(io: Io, dir_path: []const u8, code: []const u8) void {
    if (!isValidLanguageCode(code)) return;
    var dir = Io.Dir.openDirAbsolute(io, dir_path, .{}) catch return;
    defer dir.close(io);
    var name_buf: [64]u8 = undefined;
    const name = std.fmt.bufPrint(&name_buf, "{s}.traineddata", .{code}) catch return;
    dir.deleteFile(io, name) catch {};
}

fn isDataDir(io: Io, path: []const u8) bool {
    var dir = Io.Dir.openDirAbsolute(io, path, .{ .iterate = true }) catch return false;
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch return false) |entry| if (languageOf(entry.name) != null) return true;
    return false;
}

fn languageOf(file: []const u8) ?[]const u8 {
    const lang = std.mem.cutSuffix(u8, file, ".traineddata") orelse return null;
    if (lang.len == 0 or std.mem.eql(u8, lang, "osd") or std.mem.eql(u8, lang, "equ")) return null;
    return lang;
}

/// Returns sorted available language codes in `data_dir` (excluding `osd` and `equ`); caller frees strings and slice.
pub fn languages(allocator: Allocator, io: Io, data_dir: []const u8) ![][:0]u8 {
    var list: std.ArrayList([:0]u8) = .empty;
    errdefer {
        for (list.items) |l| allocator.free(l);
        list.deinit(allocator);
    }
    var dir = Io.Dir.openDirAbsolute(io, data_dir, .{ .iterate = true }) catch return list.toOwnedSlice(allocator);
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        const lang = languageOf(entry.name) orelse continue;
        try list.ensureUnusedCapacity(allocator, 1);
        list.appendAssumeCapacity(try allocator.dupeSentinel(u8, lang, 0));
    }
    std.mem.sortUnstable([:0]u8, list.items, {}, struct {
        fn lessThan(_: void, a: [:0]u8, b: [:0]u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lessThan);
    return list.toOwnedSlice(allocator);
}

/// MuPDF's Tesseract binding installs a process-global Leptonica allocator.
var one_at_a_time: Io.Mutex = .init;

/// Runs Tesseract OCR on display list `dl` at 300 dpi (clamped to `max_side` px); thread-safe (serialized internally).
pub fn recognize(allocator: Allocator, io: Io, ctx: *mupdf.Ctx, dl: *mc.fz_display_list, opts: Options) !Page {
    if (comptime !built_in) return error.Unsupported;
    if (opts.cancel) |flag| if (flag.load(.monotonic)) return error.Canceled;
    const fz = mupdf.context(ctx);
    const bound = mupdf.boundDisplayList(ctx, dl);
    const area = if (opts.area) |a| mc.fz_intersect_rect(bound, a) else bound;
    if (mc.fz_is_empty_rect(area) != 0) return .{ .arena = .init(allocator), .lines = &.{} };
    const side = @max(area.x1 - area.x0, area.y1 - area.y0);
    const s = @min(dpi / 72.0, max_side / @max(side, 1));
    const ctm = mc.fz_scale(s, s);
    const pixels = mc.fz_round_rect(mc.fz_transform_rect(area, ctm));

    var page: Page = .{ .arena = .init(allocator), .lines = &.{} };
    errdefer page.deinit();
    var reader: WordReader = .{
        .arena = page.arena.allocator(),
        .origin = .{ .x = @floatFromInt(pixels.x0), .y = @floatFromInt(pixels.y0) },
        .scale = s,
    };

    const target = try mupdf.call(fz, .fz_new_device_of_size, .{@as(c_int, @sizeOf(WordReader.Device))});
    defer mc.fz_drop_device(fz, target);
    const device: *WordReader.Device = @ptrCast(@alignCast(target));
    device.reader = &reader;
    target.*.fill_text = WordReader.fillText;

    const cancel: ?*anyopaque = if (opts.cancel) |flag| @constCast(flag) else null;
    const dev = try mupdf.call(fz, .fz_new_ocr_device, .{ target, ctm, area, 0, opts.language.ptr, opts.data_dir.ptr, &progress, cancel });
    defer mc.fz_drop_device(fz, dev);
    const run = blk: {
        one_at_a_time.lock(io) catch return error.Canceled;
        defer one_at_a_time.unlock(io);
        if (opts.cancel) |flag| if (flag.load(.monotonic)) return error.Canceled;
        break :blk runDevice(fz, dl, dev, target, ctm, mc.fz_transform_rect(area, ctm));
    };
    if (opts.cancel) |flag| if (flag.load(.monotonic)) return error.Canceled;
    try run;
    if (reader.failed) return error.OutOfMemory;
    page.lines = try lineUp(page.arena.allocator(), reader.words.items);
    return page;
}

fn runDevice(fz: *mupdf.Context, dl: *mc.fz_display_list, dev: *mc.fz_device, target: *mc.fz_device, ctm: mc.fz_matrix, scissor: Rect) !void {
    try mupdf.call(fz, .fz_run_display_list, .{ dl, dev, ctm, scissor, null });
    try mupdf.call(fz, .fz_close_device, .{dev});
    try mupdf.call(fz, .fz_close_device, .{target});
}

fn progress(_: ?*mc.fz_context, arg: ?*anyopaque, _: c_int) callconv(.c) c_int {
    const cancel: *const std.atomic.Value(bool) = @ptrCast(@alignCast(arg orelse return 0));
    return @intFromBool(cancel.load(.monotonic));
}

/// MuPDF's `flush_word` scales each glyph to 10/6 of its cell share (ocr-device.c), so
/// `trm.a * 0.6` and `trm.d * 0.6` recover the glyph cell extent.
const WordReader = struct {
    arena: Allocator,
    origin: mupdf.Point,
    scale: f32,
    words: std.ArrayList(Word) = .empty,
    failed: bool = false,

    const Device = extern struct {
        super: mc.fz_device,
        reader: *WordReader,
    };

    fn fillText(_: [*c]mc.fz_context, dev: [*c]mc.fz_device, text: [*c]const mc.fz_text, _: mc.fz_matrix, _: [*c]mc.fz_colorspace, _: [*c]const f32, _: f32, _: mc.fz_color_params) callconv(.c) void {
        const r = @as(*Device, @ptrCast(@alignCast(dev))).reader;
        r.add(text.*.head) catch {
            r.failed = true;
        };
    }

    fn add(r: *WordReader, head: ?*const mc.fz_text_span) Allocator.Error!void {
        var count: usize = 0;
        var span = head;
        while (span) |ptr| {
            const sp = mc.tpz_text_span_info(ptr);
            count += @intCast(@max(sp.len, 0));
            span = sp.next;
        }
        const text = try r.arena.alloc(u21, count);
        var n: usize = 0;
        var box = mc.fz_empty_rect;
        span = head;
        while (span) |ptr| {
            const sp = mc.tpz_text_span_info(ptr);
            span = sp.next;
            if (sp.len <= 0) continue;
            const items = sp.items[0..@intCast(sp.len)];
            const first = items[0];
            const last = items[items.len - 1];
            box = mc.fz_union_rect(box, .{
                .x0 = first.x,
                .y0 = first.y,
                .x1 = last.x + sp.trm.a * 0.6,
                .y1 = first.y + sp.trm.d * 0.6,
            });
            for (items) |item| {
                const ucs = std.math.cast(u21, item.ucs) orelse continue;
                if (ucs == 0 or ucs == '\t' or mupdf.isSpace(ucs)) continue;
                text[n] = ucs;
                n += 1;
            }
        }
        if (n == 0 or box.x1 <= box.x0 or box.y1 <= box.y0) return;
        try r.words.append(r.arena, .{
            .box = .{
                .x0 = (r.origin.x + box.x0) / r.scale,
                .y0 = (r.origin.y + box.y0) / r.scale,
                .x1 = (r.origin.x + box.x1) / r.scale,
                .y1 = (r.origin.y + box.y1) / r.scale,
            },
            .text = text[0..n],
        });
    }
};

fn lineUp(allocator: Allocator, words: []const Word) Allocator.Error![]const Line {
    var lines: std.ArrayList(Line) = .empty;
    errdefer lines.deinit(allocator);
    var start: usize = 0;
    var box: Rect = undefined;
    for (words, 0..) |w, i| {
        if (i > start and sameLine(box, words[i - 1].box, w.box)) {
            box = mc.fz_union_rect(box, w.box);
            continue;
        }
        if (i > start) try lines.append(allocator, .{ .box = box, .words = words[start..i] });
        start = i;
        box = w.box;
    }
    if (words.len > start) try lines.append(allocator, .{ .box = box, .words = words[start..] });
    return lines.toOwnedSlice(allocator);
}

fn sameLine(line: Rect, before: Rect, word: Rect) bool {
    const overlap = @min(line.y1, word.y1) - @max(line.y0, word.y0);
    const h = @min(line.y1 - line.y0, word.y1 - word.y0);
    return overlap > 0.5 * h and word.x0 > before.x0;
}

test "words level with each other make a line, one further left starts the next" {
    const a = [_]u21{'a'};
    const words = [_]Word{
        .{ .box = .{ .x0 = 10, .y0 = 10, .x1 = 30, .y1 = 20 }, .text = &a },
        .{ .box = .{ .x0 = 35, .y0 = 12, .x1 = 50, .y1 = 20 }, .text = &a },
        .{ .box = .{ .x0 = 10, .y0 = 25, .x1 = 40, .y1 = 35 }, .text = &a },
        .{ .box = .{ .x0 = 60, .y0 = 40, .x1 = 70, .y1 = 50 }, .text = &a },
    };
    const lines = try lineUp(std.testing.allocator, &words);
    defer std.testing.allocator.free(lines);
    try std.testing.expectEqual(3, lines.len);
    try std.testing.expectEqual(2, lines[0].words.len);
    try std.testing.expectEqual(50, lines[0].box.x1);
    try std.testing.expectEqual(1, lines[1].words.len);
    try std.testing.expectEqual(1, lines[2].words.len);
}

test "a span read through tpz_text_span_info is the one MuPDF made" {
    const ctx = mupdf.Ctx.init(std.testing.io, 0) orelse return error.OutOfMemory;
    defer ctx.deinit();
    const fz = mupdf.context(ctx);
    const font = try mupdf.call(fz, .fz_new_base14_font, .{"Courier"});
    defer mc.fz_drop_font(fz, font);
    const text = try mupdf.call(fz, .fz_new_text, .{});
    defer mc.fz_drop_text(fz, text);
    const trm: mc.fz_matrix = .{ .a = 12, .b = 0, .c = 0, .d = 24, .e = 5, .f = 7 };
    try mupdf.call(fz, .fz_show_glyph, .{ text, font, trm, @as(c_int, 1), @as(c_int, 'H'), @as(c_int, 0), @as(c_int, 0), @as(c_uint, mc.FZ_BIDI_LTR), @as(c_uint, mc.FZ_LANG_UNSET) });
    const span = mc.tpz_text_span_info(text.*.head);
    try std.testing.expectEqual(24, span.trm.d);
    try std.testing.expectEqual(1, span.len);
    try std.testing.expectEqual('H', span.items[0].ucs);
    try std.testing.expectEqual(5, span.items[0].x);
    try std.testing.expect(span.next == null);
}
