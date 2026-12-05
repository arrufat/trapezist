//! The part of MuPDF that Zig calls itself: its data, functions that never throw, and
//! lookups in structured text built on them. A MuPDF error longjmps to the innermost
//! fz_try, past any Zig frame between, which is undefined behaviour: whatever may throw,
//! allocation included, is called from the C shim, under its fz_try.

const std = @import("std");
const Allocator = std.mem.Allocator;
const c = @import("fitz");
const mc = @import("mupdf_c");

pub const Context = c.fz_context;
pub const Point = c.fz_point;
pub const Rect = c.fz_rect;
pub const StextPage = c.fz_stext_page;
pub const StextLine = c.fz_stext_line;
pub const StextChar = c.fz_stext_char;
pub const Image = c.fz_image;

pub const fontIsSerif = c.fz_font_is_serif;
pub const fontIsMonospaced = c.fz_font_is_monospaced;

pub const Matrix = c.fz_matrix;
pub const IRect = c.fz_irect;
pub const scale = c.fz_scale;
pub const preRotate = c.fz_pre_rotate;
pub const postScale = c.fz_post_scale;
pub const transformRect = c.fz_transform_rect;
pub const roundRect = c.fz_round_rect;
pub const intersectIRect = c.fz_intersect_irect;
pub const isEmptyIRect = c.fz_is_empty_irect;
pub const translate = c.fz_translate;
pub const transformPoint = c.fz_transform_point;

/// Scale by (sx, sy) about (ox, oy)
pub fn scaleAbout(sx: f32, sy: f32, ox: f32, oy: f32) Matrix {
    return c.fz_concat(c.fz_concat(c.fz_translate(-ox, -oy), c.fz_scale(sx, sy)), c.fz_translate(ox, oy));
}

/// Turn by `degrees` about (cx, cy): clockwise as seen, y pointing down
pub fn rotateAbout(degrees: f32, cx: f32, cy: f32) Matrix {
    return c.fz_concat(c.fz_concat(c.fz_translate(-cx, -cy), c.fz_rotate(degrees)), c.fz_translate(cx, cy));
}

const isPointInsideRect = c.fz_is_point_inside_rect;
const intersectRect = c.fz_intersect_rect;
const isValidRect = c.fz_is_valid_rect;
const expandRect = c.fz_expand_rect;

/// The MuPDF version built against; the library refuses a context for any other
pub const version = c.FZ_VERSION;

/// A PDF date ("D:20250520123456+02'00'"…) as seconds since 1970, or null
pub fn parseDate(ctx: *mc.TpzContext, text: [*:0]const u8) ?i64 {
    const t = c.pdf_parse_date(context(ctx), text);
    return if (t > 0) t else null;
}

/// `time`, seconds since 1970, as a PDF date in UTC
pub fn formatDate(ctx: *mc.TpzContext, time: i64, buf: []u8) ?[:0]const u8 {
    const text = c.pdf_format_date(context(ctx), time, buf.ptr, buf.len) orelse return null;
    return std.mem.span(text);
}

/// Whether `name` is one of the 14 standard fonts
pub fn isBase14Font(ctx: *mc.TpzContext, name: [*:0]const u8) bool {
    var len: c_int = undefined;
    return c.fz_lookup_base14_font(context(ctx), name, &len) != null;
}

/// The MuPDF context of a shim one
pub fn context(ctx: *mc.TpzContext) *Context {
    return @ptrCast(@alignCast(ctx.fz.?));
}

/// The MuPDF page of the shim's structured text
pub fn stextPage(st: *mc.TpzStext) *StextPage {
    return @ptrCast(@alignCast(st));
}

/// The shim's image of a MuPDF one
pub fn tpzImage(image: *Image) *mc.TpzImage {
    return @ptrCast(image);
}

pub fn keepDisplayList(ctx: *mc.TpzContext, dl: *mc.TpzDisplayList) ?*mc.TpzDisplayList {
    return @ptrCast(c.fz_keep_display_list(context(ctx), @ptrCast(dl)));
}

pub fn dropDisplayList(ctx: *mc.TpzContext, dl: *mc.TpzDisplayList) void {
    c.fz_drop_display_list(context(ctx), @ptrCast(dl));
}

pub fn boundDisplayList(ctx: *mc.TpzContext, dl: *mc.TpzDisplayList) Rect {
    return c.fz_bound_display_list(context(ctx), @ptrCast(dl));
}

pub fn dropStext(ctx: *mc.TpzContext, st: *mc.TpzStext) void {
    c.fz_drop_stext_page(context(ctx), stextPage(st));
}

/// The bytes of `image` as its file embeds them, if a JPEG: they need no re-encoding
pub fn embeddedJpeg(ctx: *mc.TpzContext, image: *Image) ?[]const u8 {
    const cbuf = c.fz_compressed_image_buffer(context(ctx), image);
    if (cbuf == null or cbuf.*.buffer == null or cbuf.*.params.type != c.FZ_IMAGE_JPEG) return null;
    var data: [*c]u8 = undefined;
    const len = c.fz_buffer_storage(context(ctx), cbuf.*.buffer, &data);
    return data[0..len];
}

/// Each text or image block of a page, inside structure blocks too, in reading order
const Blocks = struct {
    it: c.fz_stext_page_block_iterator,

    pub fn init(page: *StextPage) Blocks {
        return .{ .it = c.fz_stext_page_block_iterator_begin_dfs(page) };
    }

    pub fn next(self: *Blocks) ?*c.fz_stext_block {
        if (c.fz_stext_page_block_iterator_eod_dfs(self.it) != 0) return null;
        const block = self.it.block;
        self.it = c.fz_stext_page_block_iterator_next_dfs(self.it);
        return block;
    }
};

// ---- Structured text lookups ----

pub const SelectMode = enum(c_int) {
    chars = c.FZ_SELECT_CHARS,
    words = c.FZ_SELECT_WORDS,
    lines = c.FZ_SELECT_LINES,
};

/// Widen the selection from `a` to `b`, in place, to whole words or lines
pub fn snapSelection(ctx: *mc.TpzContext, page: *StextPage, a: *Point, b: *Point, mode: SelectMode) void {
    _ = c.fz_snap_selection(context(ctx), page, a, b, @backingInt(mode));
}

/// The rectangles highlighting the text read from `a` to `b`
pub fn highlightSelection(allocator: Allocator, ctx: *mc.TpzContext, page: *StextPage, a: Point, b: Point) Allocator.Error![]Rect {
    var quads: [1024]c.fz_quad = undefined;
    const n: usize = @intCast(c.fz_highlight_selection(context(ctx), page, a, b, &quads, quads.len));
    const rects = try allocator.alloc(Rect, n);
    for (quads[0..n], rects) |q, *r| r.* = c.fz_rect_from_quad(q);
    return rects;
}

/// One rectangle per line, around its characters in `area`, as fz_copy_rectangle takes
/// them: top-level blocks only
pub fn highlightArea(allocator: Allocator, page: *StextPage, area: Rect) Allocator.Error![]Rect {
    var rects: std.ArrayList(Rect) = .empty;
    errdefer rects.deinit(allocator);
    var block = page.first_block;
    while (block != null) : (block = block.*.next) {
        if (block.*.type != c.FZ_STEXT_BLOCK_TEXT) continue;
        var line = block.*.u.t.first_line;
        while (line != null) : (line = line.*.next) {
            var r = c.fz_empty_rect;
            var ch = line.*.first_char;
            while (ch != null) : (ch = ch.*.next) {
                const cr = c.fz_rect_from_quad(ch.*.quad);
                if (c.fz_is_empty_rect(intersectRect(cr, area)) == 0) r = c.fz_union_rect(r, cr);
            }
            if (c.fz_is_empty_rect(r) == 0) try rects.append(allocator, r);
        }
    }
    return rects.toOwnedSlice(allocator);
}

/// The line of text holding `p`
pub fn lineAt(page: *StextPage, p: Point) ?*StextLine {
    var blocks: Blocks = .init(page);
    while (blocks.next()) |block| {
        if (block.type != c.FZ_STEXT_BLOCK_TEXT or isPointInsideRect(p, block.bbox) == 0) continue;
        var line = block.u.t.first_line;
        while (line != null) : (line = line.*.next) {
            if (isPointInsideRect(p, line.*.bbox) != 0) return line;
        }
    }
    return null;
}

/// The topmost image holding `p`: the last, as later ones are drawn over earlier ones
pub fn imageAt(page: *StextPage, p: Point) ?*Image {
    var found: ?*Image = null;
    var blocks: Blocks = .init(page);
    while (blocks.next()) |block| {
        if (block.type == c.FZ_STEXT_BLOCK_IMAGE and isPointInsideRect(p, block.bbox) != 0) found = block.u.i.image;
    }
    return found;
}

fn charInside(ch: *const StextChar, area: Rect) bool {
    const mid: Point = .{ .x = (ch.quad.ul.x + ch.quad.lr.x) * 0.5, .y = (ch.quad.ul.y + ch.quad.lr.y) * 0.5 };
    return isPointInsideRect(mid, area) != 0;
}

/// The line holding `area`: the first with a character centred inside it
fn lineHolding(page: *StextPage, area: Rect) ?*StextLine {
    var blocks: Blocks = .init(page);
    while (blocks.next()) |block| {
        if (block.type != c.FZ_STEXT_BLOCK_TEXT or isValidRect(intersectRect(block.bbox, area)) == 0) continue;
        var line = block.u.t.first_line;
        while (line != null) : (line = line.*.next) {
            if (isValidRect(intersectRect(line.*.bbox, area)) == 0) continue;
            var ch = line.*.first_char;
            while (ch != null) : (ch = ch.*.next) {
                if (charInside(ch, area)) return line;
            }
        }
    }
    return null;
}

/// The text of the line holding a match, and the byte range of the match in it
pub const MatchContext = struct { text: [:0]u8, start: usize, len: usize };

/// The context of the match `rect` bounds, by the characters centred inside it; null if
/// none are
pub fn matchContext(allocator: Allocator, page: *StextPage, rect: Rect) Allocator.Error!?MatchContext {
    // A little slack, so characters drawn at the box's edge count
    const area = expandRect(rect, 0.5);
    const line = lineHolding(page, area) orelse return null;
    var text: std.ArrayList(u8) = .empty;
    errdefer text.deinit(allocator);
    var start: ?usize = null;
    var end: usize = 0;
    var ch = line.first_char;
    while (ch != null) : (ch = ch.*.next) {
        const inside = charInside(ch, area);
        if (inside and start == null) start = text.items.len;
        try appendRune(allocator, &text, ch.*.c);
        if (inside) end = text.items.len;
    }
    const from = start orelse 0;
    return .{ .text = try text.toOwnedSliceSentinel(allocator, 0), .start = from, .len = end - from };
}

/// The UTF-8 text of `line`
pub fn lineText(allocator: Allocator, line: *const StextLine) Allocator.Error![:0]u8 {
    var text: std.ArrayList(u8) = .empty;
    errdefer text.deinit(allocator);
    var ch = line.first_char;
    while (ch != null) : (ch = ch.*.next) try appendRune(allocator, &text, ch.*.c);
    return text.toOwnedSliceSentinel(allocator, 0);
}

fn appendRune(allocator: Allocator, text: *std.ArrayList(u8), rune: c_int) Allocator.Error!void {
    const replacement = std.unicode.replacement_character;
    var buf: [4]u8 = undefined;
    const n = std.unicode.utf8Encode(std.math.cast(u21, rune) orelse replacement, &buf) catch
        std.unicode.utf8Encode(replacement, &buf) catch unreachable;
    try text.appendSlice(allocator, buf[0..n]);
}
