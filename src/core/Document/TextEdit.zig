//! Inline text/paragraph inspection, font discovery, reflow layout, and PDF content-stream
//! text replacement (`LineWriter`, font subsetting, and reflow push-down).

const std = @import("std");
const Allocator = std.mem.Allocator;
const mc = @import("mupdf_c");
const mupdf = @import("../mupdf.zig");
const geometry = @import("../geometry.zig");
const name = mupdf.pdfName;
const Document = @import("../Document.zig");
const Edit = @import("Edit.zig");
const OcrLayer = @import("OcrLayer.zig");
const FontMap = @import("FontMap.zig");
const DocFonts = @import("DocFonts.zig");
const lists = @import("lists.zig");
const cff = @import("cff.zig");
const installed_fonts = @import("../installed_fonts.zig");

const Rect = mc.fz_rect;
const Point = mc.fz_point;
const Annot = mc.pdf_annot;
const Obj = mc.pdf_obj;
const Error = Edit.Error;
const SelectionRect = Document.SelectionRect;
const FreeTextFont = Document.FreeTextFont;

/// Default line spacing multiplier (in ems) for unwrapped retyped lines.
pub const RETYPED_LINE_EM = 1.2;

/// Maximum changed-span length compared with LCS diffing during character style matching.
const max_compared = 2048;

const no_fonts: DocFonts = .{};

/// Horizontal text line or wrapped paragraph extracted from a PDF page (coordinates in points, y-down).
pub const TextLine = struct {
    rect: SelectionRect,
    /// Baseline origin of the first character.
    origin: geometry.PointPt,
    /// Baseline y-coordinate of the last line.
    last_y: f32,
    size: f32,
    color: [3]f32,
    family: FreeTextFont,
    bold: bool = false,
    italic: bool = false,
    /// UTF-8 text; wrapped paragraph lines are joined with spaces and de-hyphenated.
    text: [:0]u8,
    /// Paragraph wrapping parameters when spanning multiple aligned lines.
    wrap: ?Wrap = null,
    /// True when the line originates from an invisible `/TpzOcr` text layer.
    recognized: bool = false,

    /// Line-to-line baseline spacing in ems.
    pub fn spacing(self: TextLine) f32 {
        return if (self.wrap) |w| w.pitch / self.size else RETYPED_LINE_EM;
    }

    /// Narrow vertical band covering the x-height of the line/paragraph without touching adjacent lines.
    pub fn band(self: TextLine) SelectionRect {
        return .{
            .x0 = self.rect.x0,
            .y0 = self.origin.y - self.size * 0.45,
            .x1 = self.rect.x1,
            .y1 = self.last_y - self.size * 0.15,
        };
    }

    pub fn deinit(self: TextLine, allocator: Allocator) void {
        allocator.free(self.text);
    }
};

/// Font family selector for inline text styling.
pub const FontFamily = union(enum) {
    standard: FreeTextFont,
    named: []const u8,
    /// PDF font object number from `Document.documentFonts`.
    document: i32,
};

/// Per-character style override; null fields preserve the original/preceding character's style.
pub const CharStyle = struct {
    family: ?FontFamily = null,
    size: ?f32 = null,
    color: ?[3]f32 = null,
    bold: ?bool = null,
    italic: ?bool = null,
    underline: ?bool = null,
    strikethrough: ?bool = null,
    /// Outer null preserves existing highlight; inner null clears it.
    highlight: ??[3]f32 = null,
};

/// Paragraph wrapping geometry in page points (y-down).
pub const Wrap = struct {
    /// Left margin for continuation lines (first line starts at `origin.x`).
    left: f32,
    right: f32,
    /// Baseline-to-baseline pitch in points.
    pitch: f32,
    alignment: Alignment,

    pub const Alignment = enum { left, center, right, justify };

    fn of(block: *const mc.fz_stext_block, size: f32) ?Wrap {
        var first: ?Edges = null;
        var last: Edges = undefined;
        var n: usize = 0;
        var left = std.math.inf(f32);
        var any_left = std.math.inf(f32);
        var right = -std.math.inf(f32);
        var rows: Rows = .{ .line = block.u.t.first_line, .size = size };
        while (rows.next()) |row| {
            const ln = row orelse return null;
            if (n > 0 and ln.base < last.base + size * 0.5) return null;
            if (first == null) first = ln else left = @min(left, ln.start);
            any_left = @min(any_left, ln.start);
            right = @max(right, ln.end);
            last = ln;
            n += 1;
        }
        if (n < 2) return null;
        const f = first.?;
        const tol = @max(1, size * 0.3);
        var flush_left = n >= 3 or @abs(f.start - left) <= tol;
        var flush_right = true;
        var full = true;
        var centred = true;
        const middle = (any_left + right) / 2;
        rows = .{ .line = block.u.t.first_line, .size = size };
        var i: usize = 0;
        while (rows.next()) |row| : (i += 1) {
            const ln = row.?;
            if (i > 0 and @abs(ln.start - left) > tol) flush_left = false;
            if (@abs(ln.end - right) > tol) {
                flush_right = false;
                if (i + 1 < n) full = false;
            }
            if (@abs((ln.start + ln.end) / 2 - middle) > tol) centred = false;
        }
        const alignment: Alignment = if (flush_left and full and n >= 3)
            .justify
        else if (flush_left)
            .left
        else if (flush_right)
            .right
        else if (centred)
            .center
        else
            .left;
        return .{
            .left = if (alignment == .left or alignment == .justify) left else any_left,
            .right = right,
            .pitch = (last.base - f.base) / @as(f32, @floatFromInt(n - 1)),
            .alignment = alignment,
        };
    }

    const Edges = struct { start: f32, end: f32, base: f32 };

    /// Merges MuPDF lines sharing a baseline (which MuPDF splits on wide justified spaces).
    const Rows = struct {
        line: ?*const mc.fz_stext_line,
        size: f32,

        fn next(self: *Rows) ??Edges {
            const l = self.line orelse return null;
            var row = edges(l) orelse return @as(?Edges, null);
            self.line = l.next;
            while (self.line) |more| {
                const e = edges(more) orelse break;
                if (!sameRow(row.base, e.base, self.size)) break;
                row.end = @max(row.end, e.end);
                self.line = more.next;
            }
            return row;
        }
    };

    fn edges(line: *const mc.fz_stext_line) ?Edges {
        if (line.wmode != 0 or line.dir.x < 0.99) return null;
        const first: *const mc.fz_stext_char = line.first_char orelse return null;
        var end = first.origin.x;
        var ch: ?*const mc.fz_stext_char = first;
        while (ch) |c| : (ch = c.next) {
            if (!FontMap.isSpace(std.math.cast(u21, c.c) orelse 0)) end = @max(end, mc.fz_rect_from_quad(c.quad).x1);
        }
        return .{ .start = first.origin.x, .end = end, .base = first.origin.y };
    }
};

/// Style run within a `TextLine`, starting at codepoint index `start`.
pub const LineFont = struct {
    start: usize,
    /// PostScript font name without subset prefix.
    name: [:0]u8,
    family_name: [:0]u8,
    /// Document font object number, or 0 if not listed in `documentFonts`.
    id: i32 = 0,
    /// SFNT program bytes when `id == 0` and readable by UI text layout; null otherwise.
    file: ?[]u8,
    scale: f32,
    family: FreeTextFont,
    bold: bool,
    italic: bool,
    small_caps: bool,
    size: f32 = 0,
    color: [3]f32 = .{ 0, 0, 0 },
    underline: bool = false,
    strikethrough: bool = false,
    highlight: ?[3]f32 = null,

    pub fn deinitAll(runs: []const LineFont, allocator: Allocator) void {
        for (runs) |r| {
            allocator.free(r.name);
            allocator.free(r.family_name);
            if (r.file) |f| allocator.free(f);
        }
        allocator.free(runs);
    }
};

/// Embedded/referenced PDF font available for inline text editing.
pub const DocumentFont = struct {
    /// PDF font object number for `FontFamily.document`.
    id: i32,
    name: [:0]u8,
    family_name: [:0]u8,
    family: FreeTextFont,
    bold: bool,
    italic: bool,
    has_file: bool,
    file: ?[]u8 = null,

    fn deinit(f: DocumentFont, allocator: Allocator) void {
        allocator.free(f.name);
        allocator.free(f.family_name);
        if (f.file) |bytes| allocator.free(bytes);
    }

    pub fn deinitAll(list: []const DocumentFont, allocator: Allocator) void {
        for (list) |f| f.deinit(allocator);
        allocator.free(list);
    }
};

/// Group of `DocumentFont` faces sharing a display family name (case-insensitive).
pub const DocumentFamily = struct {
    name: [:0]const u8,
    family: FreeTextFont,
    /// Faces of this family, with the regular face rotated first when present.
    faces: []const DocumentFont,

    /// Groups `faces` in place by `family_name` and returns owned family slices referencing `faces`.
    pub fn group(allocator: Allocator, faces: []DocumentFont) Allocator.Error![]DocumentFamily {
        const order = try allocator.alloc(DocumentFont, faces.len);
        defer allocator.free(order);
        const taken = try allocator.alloc(bool, faces.len);
        defer allocator.free(taken);
        @memset(taken, false);
        var families: std.ArrayList(DocumentFamily) = .empty;
        errdefer families.deinit(allocator);
        var n: usize = 0;
        for (faces, 0..) |first, i| {
            if (taken[i]) continue;
            const start = n;
            var regular: ?usize = null;
            for (faces[i..], taken[i..]) |f, *t| {
                if (t.* or !std.ascii.eqlIgnoreCase(f.family_name, first.family_name)) continue;
                t.* = true;
                if (regular == null and !f.bold and !f.italic) regular = n;
                order[n] = f;
                n += 1;
            }
            if (regular) |r| std.mem.rotate(DocumentFont, order[start .. r + 1], r - start);
            try families.append(allocator, .{ .name = order[start].family_name, .family = first.family, .faces = faces[start..n] });
        }
        @memcpy(faces, order);
        return families.toOwnedSlice(allocator);
    }
};

/// Owned pair of document fonts and their grouped families.
pub const DocumentFamilies = struct {
    fonts: []DocumentFont = &.{},
    list: []DocumentFamily = &.{},

    pub fn deinit(self: DocumentFamilies, allocator: Allocator) void {
        DocumentFont.deinitAll(self.fonts, allocator);
        allocator.free(self.list);
    }
};

/// Specification for replacing an existing text line or paragraph in place.
pub const Retype = struct {
    text: [:0]const u8,
    origin: geometry.PointPt,
    size: ?f32 = null,
    rgb: ?[3]f32 = null,
    family: ?FreeTextFont = null,
    styles: ?[]const CharStyle = null,
    alignment: ?Wrap.Alignment = null,
    spacing: ?f32 = null,
    wrap: ?Wrap = null,
    recognized: bool = false,
};

/// Installed font face that would be embedded unsubsetted because MuPDF cannot subset it.
pub const WholeFont = struct {
    family: []const u8,
    bytes: usize,
};

/// Whether retyped text and pushed-down following lines fit within the page's bottom limit.
pub const Fit = enum { fits, overflows };

/// Character from an existing PDF text line with glyph id, font, baseline, and decoration metadata.
pub const LineChar = struct {
    char: u21,
    /// Glyph id, -1 for a continuation character of a ligature, or 0 if unknown.
    gid: c_int = 0,
    font: *mc.fz_font,
    size: f32,
    origin: Point,
    rgb: [3]f32,
    line: u32 = 0,
    base: f32,
    underline: bool = false,
    strikethrough: bool = false,
    highlight: ?[3]f32 = null,
};

/// Text and markup below a retyped block, shifted down if the block grows.
pub const Below = struct {
    chars: []const LineChar = &.{},
    marks: []const Rect = &.{},
    bands: []const Rect = &.{},
    annots: []const i32 = &.{},
    limit: f32 = std.math.inf(f32),
};

/// Internal specification passed into `replaceText` under the document lock.
pub const RetypedLine = struct {
    text: []const u8,
    origin: Point,
    was: []const LineChar = &.{},
    marks: []const Rect = &.{},
    styles: ?[]const CharStyle = null,
    installed: []const installed_fonts.Family = &.{},
    fonts: ?*const DocFonts = null,
    font: *mc.fz_font,
    size: f32,
    wrap: ?Wrap = null,
    alignment: ?Wrap.Alignment = null,
    right: f32 = 0,
    spacing: ?f32 = null,
    below: Below = .{},
    added_whole: ?*std.ArrayList(installed_fonts.FaceKey) = null,
};

const TextStyle = struct {
    family: FreeTextFont,
    bold: bool,
    italic: bool,

    fn of(fz: *mupdf.Context, font: *mc.fz_font) TextStyle {
        const style: mupdf.Base14.Style = .of(fz, font, null);
        return .{ .family = @fromBackingInt(@intCast(@backingInt(style.family))), .bold = style.bold, .italic = style.italic };
    }
};

fn rgbOf(argb: u32) [3]f32 {
    return .{
        @as(f32, @floatFromInt((argb >> 16) & 0xff)) / 255.0,
        @as(f32, @floatFromInt((argb >> 8) & 0xff)) / 255.0,
        @as(f32, @floatFromInt(argb & 0xff)) / 255.0,
    };
}

fn sameRow(a: f32, b: f32, size: f32) bool {
    return @abs(a - b) < size * 0.2;
}

fn isLetter(char: u21) bool {
    return if (char < 128) std.ascii.isAlphabetic(@intCast(char)) else !FontMap.isSpace(char);
}

// ---- Document-level text inspection & editing orchestration ----

/// Returns the horizontal LTR text line at `(x_pt, y_pt)`, or null if none or non-editable.
pub fn lineAt(doc: *Document, allocator: Allocator, page_index: usize, x_pt: f32, y_pt: f32) ?TextLine {
    const stext = doc.stextFor(page_index) orelse return null;
    const line = mupdf.lineAt(stext, .{ .x = x_pt, .y = y_pt }) orelse return null;
    const first: *const mupdf.StextChar = line.first_char orelse return null;
    if (line.wmode != 0 or line.dir.x < 0.99) return null;
    const recognized = first.flags & (mc.FZ_STEXT_FILLED | mc.FZ_STEXT_STROKED) == 0;
    if (recognized and !(doc.hasTextLayerIn(page_index, mupdf.rectPt(line.bbox)) catch false)) return null;
    const text = mupdf.lineText(allocator, line) catch return null;
    defer allocator.free(text);
    const style: TextStyle = .of(mupdf.context(doc.root_ctx), first.font);
    return .{
        .rect = mupdf.rectPt(line.bbox),
        .origin = .{ .x = first.origin.x, .y = first.origin.y },
        .last_y = first.origin.y,
        .size = first.size,
        .color = rgbOf(first.argb),
        .family = if (recognized) .sans else style.family,
        .bold = !recognized and style.bold,
        .italic = !recognized and style.italic,
        .text = allocator.dupeSentinel(u8, std.mem.trimEnd(u8, text, " \t"), 0) catch return null,
        .recognized = recognized,
    };
}

/// Returns the text line or full wrapped paragraph at `(x_pt, y_pt)`.
pub fn paragraphAt(doc: *Document, allocator: Allocator, page_index: usize, x_pt: f32, y_pt: f32) ?TextLine {
    var line = lineAt(doc, allocator, page_index, x_pt, y_pt) orelse return null;
    if (line.recognized) return line;
    const stext = doc.stextFor(page_index) orelse return line;
    const hit = mupdf.textAt(stext, .{ .x = x_pt, .y = y_pt }) orelse return line;
    const wrap = Wrap.of(hit.block, line.size) orelse return line;
    const first = hit.block.u.t.first_line.*.first_char orelse return line;
    var last_line: *const mc.fz_stext_line = hit.block.u.t.first_line;
    while (last_line.next) |l| last_line = l;
    const origin: geometry.PointPt = .{ .x = first.*.origin.x, .y = first.*.origin.y };
    const fz = mupdf.context(doc.root_ctx);
    var chars: std.ArrayList(LineChar) = .empty;
    defer {
        for (chars.items) |ch| mc.fz_drop_font(fz, ch.font);
        chars.deinit(doc.allocator);
    }
    lineChars(doc, page_index, origin, true, &chars, null) catch return line;
    if (chars.items.len == 0) return line;
    const joined = joinLines(allocator, chars.items) catch return line;
    allocator.free(joined.at);
    line.deinit(allocator);
    const lead = chars.items[0];
    const style: TextStyle = .of(fz, lead.font);
    line = .{
        .rect = mupdf.rectPt(hit.block.bbox),
        .origin = origin,
        .last_y = last_line.first_char.*.origin.y,
        .size = lead.size,
        .color = lead.rgb,
        .family = style.family,
        .bold = style.bold,
        .italic = style.italic,
        .text = joined.text,
        .wrap = wrap,
    };
    return line;
}

fn joinLines(allocator: Allocator, chars: []const LineChar) Allocator.Error!struct { text: [:0]u8, at: []?usize } {
    const at = try allocator.alloc(?usize, chars.len);
    errdefer allocator.free(at);
    @memset(at, null);
    var text: std.ArrayList(u8) = .empty;
    errdefer text.deinit(allocator);
    var count: usize = 0;
    var prev: ?usize = null;
    for (chars, 0..) |ch, i| {
        if (prev) |p| if (ch.line != chars[p].line) {
            const c = chars[p].char;
            var head: [8]u21 = undefined;
            var n_head: usize = 0;
            while (n_head < head.len and i + n_head < chars.len and chars[i + n_head].line == ch.line) : (n_head += 1) head[n_head] = chars[i + n_head].char;
            if (lists.marker(head[0..n_head]) != null) {
                if (FontMap.isSpace(c)) {
                    text.items.len -= std.unicode.utf8CodepointSequenceLength(c) catch 1;
                    at[p] = null;
                    count -= 1;
                }
                try text.append(allocator, '\n');
                count += 1;
            } else {
                const soft = c == 0xAD;
                const hyphen = c == '-' and p > 0 and isLetter(chars[p - 1].char) and isLetter(ch.char) and !(ch.char < 128 and std.ascii.isUpper(@intCast(ch.char)));
                if (soft or hyphen) {
                    text.items.len -= std.unicode.utf8CodepointSequenceLength(c) catch 1;
                    at[p] = null;
                    count -= 1;
                } else if (!FontMap.isSpace(c)) {
                    try text.append(allocator, ' ');
                    count += 1;
                }
            }
        };
        try mupdf.appendRune(allocator, &text, @intCast(ch.char));
        at[i] = count;
        count += 1;
        prev = i;
    }
    var i = chars.len;
    while (i > 0 and at[i - 1] != null and FontMap.isSpace(chars[i - 1].char)) {
        i -= 1;
        at[i] = null;
        text.items.len -= std.unicode.utf8CodepointSequenceLength(chars[i].char) catch 1;
    }
    return .{ .text = try text.toOwnedSliceSentinel(allocator, 0), .at = at };
}

/// Returns per-run font, size, color, and decoration metadata for `line`.
pub fn lineFonts(doc: *Document, allocator: Allocator, page_index: usize, line: TextLine) ?[]LineFont {
    const fz = mupdf.context(doc.root_ctx);
    var chars: std.ArrayList(LineChar) = .empty;
    defer {
        for (chars.items) |ch| mc.fz_drop_font(fz, ch.font);
        chars.deinit(doc.allocator);
    }
    lineChars(doc, page_index, line.origin, line.wrap != null, &chars, null) catch return null;
    const joined = joinLines(doc.allocator, chars.items) catch return null;
    defer doc.allocator.free(joined.text);
    defer doc.allocator.free(joined.at);
    doc.doc.lock(doc.io);
    defer doc.doc.unlock(doc.io);
    return lineRuns(fz, allocator, chars.items, joined.at, doc.docFonts() catch null) catch null;
}

/// Lists document fonts grouped by display family name.
pub fn documentFamilies(doc: *Document, allocator: Allocator, with_files: bool) !DocumentFamilies {
    const all = try documentFonts(doc, allocator, with_files);
    errdefer DocumentFont.deinitAll(all, allocator);
    return .{ .fonts = all, .list = try DocumentFamily.group(allocator, all) };
}

/// Lists all editable PDF fonts used across pages, optionally including OpenType/TrueType program bytes.
pub fn documentFonts(doc: *Document, allocator: Allocator, with_files: bool) ![]DocumentFont {
    const fz = mupdf.context(doc.root_ctx);
    doc.doc.lock(doc.io);
    defer doc.doc.unlock(doc.io);
    const list = try doc.docFonts();
    var out: std.ArrayList(DocumentFont) = .empty;
    errdefer {
        for (out.items) |f| f.deinit(allocator);
        out.deinit(allocator);
    }
    try out.ensureTotalCapacity(allocator, list.faces.items.len);
    for (list.faces.items) |*f| {
        const name_z = try allocator.dupeSentinel(u8, f.name, 0);
        errdefer allocator.free(name_z);
        const family_z = try allocator.dupeSentinel(u8, f.family_name, 0);
        errdefer allocator.free(family_z);
        const has_file = DocFonts.hasProgram(fz, f);
        const file = if (with_files and has_file) try fontProgram(doc, allocator, list, f) else null;
        errdefer if (file) |bytes| allocator.free(bytes);
        out.appendAssumeCapacity(.{
            .id = f.id,
            .name = name_z,
            .family_name = family_z,
            .family = @fromBackingInt(@intCast(@backingInt(f.family))),
            .bold = f.bold,
            .italic = f.italic,
            .has_file = has_file,
            .file = file,
        });
    }
    return out.toOwnedSlice(allocator);
}

/// Returns a copy of the SFNT/OpenType program bytes for document font `id`, or null.
pub fn documentFontFile(doc: *Document, allocator: Allocator, id: i32) ?[]u8 {
    doc.doc.lock(doc.io);
    defer doc.doc.unlock(doc.io);
    const list = doc.docFonts() catch return null;
    const face = list.byId(id) orelse return null;
    return fontProgram(doc, allocator, list, face) catch null;
}

fn fontProgram(doc: *Document, allocator: Allocator, list: *DocFonts, face: *const DocFonts.Face) Allocator.Error!?[]u8 {
    const pdf = doc.needPdf() catch return null;
    const bytes = list.program(mupdf.context(doc.root_ctx), pdf, doc.allocator, face) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    } orelse return null;
    return try allocator.dupe(u8, bytes);
}

fn lineRuns(fz: *mupdf.Context, allocator: Allocator, chars: []const LineChar, at: []const ?usize, doc_fonts: ?*const DocFonts) Allocator.Error![]LineFont {
    var runs: std.ArrayList(LineFont) = .empty;
    errdefer {
        for (runs.items) |r| {
            allocator.free(r.name);
            allocator.free(r.family_name);
            if (r.file) |f| allocator.free(f);
        }
        runs.deinit(allocator);
    }
    if (chars.len == 0) return &.{};
    var first: usize = 0;
    for (chars, at, 0..) |ch, where, i| {
        const start = where orelse continue;
        const plain = mupdf.call(fz, .fz_encode_character, .{ ch.font, @as(c_int, ch.char) }) catch 0;
        const small_caps = ch.gid > 0 and plain > 0 and plain != ch.gid and std.ascii.isUpper(std.math.cast(u8, ch.char) orelse 0);
        if (runs.items.len > 0) {
            const last = runs.items[runs.items.len - 1];
            if (chars[first].font == ch.font and chars[first].size == ch.size and last.small_caps == small_caps and
                std.mem.eql(f32, &last.color, &ch.rgb) and last.underline == ch.underline and
                last.strikethrough == ch.strikethrough and std.meta.eql(last.highlight, ch.highlight)) continue;
        }
        first = i;
        const style: mupdf.Base14.Style = .of(fz, ch.font, null);
        try runs.ensureUnusedCapacity(allocator, 1);
        const font_name = try allocator.dupeSentinel(u8, mupdf.withoutSubsetPrefix(std.mem.span(mc.fz_font_name(fz, ch.font))), 0);
        errdefer allocator.free(font_name);
        const face = if (doc_fonts) |d| d.of(fz, ch.font) else null;
        const family_name = if (face) |f|
            try allocator.dupeSentinel(u8, f.family_name, 0)
        else
            try DocFonts.displayFamily(allocator, font_name, mupdf.withoutSubsetPrefix(std.mem.span(mc.tpz_font_family(ch.font))));
        errdefer allocator.free(family_name);
        const file = if (face != null) null else if (DocFonts.sfntProgram(fz, ch.font)) |f| try allocator.dupe(u8, f) else null;
        runs.appendAssumeCapacity(.{
            .start = start,
            .name = font_name,
            .family_name = family_name,
            .id = if (face) |f| f.id else 0,
            .file = file,
            .scale = if (chars[0].size > 0) ch.size / chars[0].size else 1,
            .family = @fromBackingInt(@intCast(@backingInt(style.family))),
            .bold = style.bold,
            .italic = style.italic,
            .small_caps = small_caps,
            .size = ch.size,
            .color = ch.rgb,
            .underline = ch.underline,
            .strikethrough = ch.strikethrough,
            .highlight = ch.highlight,
        });
    }
    return runs.toOwnedSlice(allocator);
}

/// Replaces the text overlapping `remove` on `page_index` with `line` in one undo step,
/// reflowing following lines in the same column when the paragraph grows.
pub fn replaceTextDoc(doc: *Document, page_index: usize, remove: SelectionRect, line: Retype) !Fit {
    if (line.recognized) {
        try doc.editStep("Edit Text", false, error.AnnotFailed, OcrLayer.retypeTextLayer, .{ page_index, remove, line.text, Point{ .x = line.origin.x, .y = line.origin.y }, line.size orelse Document.default_font_size });
        doc.invalidatePage(page_index);
        doc.noteStep(.any, null, &.{});
        doc.notify(.all_pages);
        return .fits;
    }
    const fz = mupdf.context(doc.root_ctx);
    var was: std.ArrayList(LineChar) = .empty;
    defer {
        for (was.items) |ch| mc.fz_drop_font(fz, ch.font);
        was.deinit(doc.allocator);
    }
    var marks: std.ArrayList(mc.fz_rect) = .empty;
    defer marks.deinit(doc.allocator);
    try lineChars(doc, page_index, line.origin, line.wrap != null, &was, &marks);
    var below: BelowText = .{};
    defer below.deinit(fz, doc.allocator);
    const column: [2]f32 = if (line.wrap) |w| .{ @min(w.left, line.origin.x, remove.x0), @max(w.right, remove.x1) } else .{ remove.x0, remove.x1 };
    try textBelow(doc, page_index, column, was.items, &below);
    const font = mupdf.call(fz, .fz_new_base14_font, .{mupdf.Base14.styled(if (line.family) |f| @backingInt(f) else 0, false, false)}) catch null orelse return error.AnnotFailed;
    defer mc.fz_drop_font(fz, font);
    var styles: ?[]CharStyle = null;
    defer if (styles) |st| doc.allocator.free(st);
    if (line.family != null or line.size != null or line.rgb != null) {
        const n = std.unicode.utf8CountCodepoints(line.text) catch return error.InvalidArgument;
        const st = try doc.allocator.alloc(CharStyle, n);
        styles = st;
        if (line.styles) |given| {
            if (given.len != n) return error.InvalidArgument;
            @memcpy(st, given);
        } else @memset(st, .{});
        for (st) |*c| {
            if (line.family) |f| c.family = .{ .standard = f };
            if (line.size) |size| c.size = size;
            if (line.rgb) |rgb| c.color = rgb;
        }
    }
    var wrap = line.wrap;
    if (wrap) |*w| if (line.alignment) |a| {
        w.alignment = a;
    };
    var families: []const installed_fonts.Family = &.{};
    var in_doc_fonts = false;
    for (styles orelse line.styles orelse &.{}) |c| if (c.family) |f| switch (f) {
        .named => if (families.len == 0) {
            families = installed_fonts.families(doc.io);
        },
        .document => in_doc_fonts = true,
        .standard => {},
    };
    const fit = try doc.editStep("Edit Text", false, error.AnnotFailed, retype, .{ doc, in_doc_fonts, page_index, mupdf.fzRect(remove), RetypedLine{
        .text = line.text,
        .origin = .{ .x = line.origin.x, .y = line.origin.y },
        .was = was.items,
        .marks = marks.items,
        .styles = styles orelse line.styles,
        .installed = families,
        .font = font,
        .size = if (was.items.len > 0) was.items[0].size else Document.default_font_size,
        .wrap = wrap,
        .alignment = line.alignment,
        .right = remove.x1,
        .spacing = line.spacing,
        .below = below.edit(),
        .added_whole = &doc.added_whole,
    } });
    doc.edited(page_index);
    return fit;
}

/// Returns the first installed font family in `line.styles` that cannot be subsetted and would
/// be embedded whole, or null if all faces subset cleanly or are already embedded whole.
pub fn retypeWholeFont(doc: *Document, line: Retype) !?WholeFont {
    const styles = line.styles orelse return null;
    if (line.recognized) return null;
    const Uses = struct { key: installed_fonts.FaceKey, family: []const u8, chars: std.ArrayList(u21) = .empty };
    var uses: std.ArrayList(Uses) = .empty;
    defer {
        for (uses.items) |*u| u.chars.deinit(doc.allocator);
        uses.deinit(doc.allocator);
    }
    const families = installed_fonts.families(doc.io);
    var it = (std.unicode.Utf8View.init(line.text) catch return error.InvalidArgument).iterator();
    var i: usize = 0;
    while (it.nextCodepoint()) |char| : (i += 1) {
        if (i >= styles.len) return error.InvalidArgument;
        const st = styles[i];
        const f = st.family orelse continue;
        if (f != .named) continue;
        const fam = installed_fonts.find(families, f.named) orelse continue;
        for ([_]bool{ false, true }) |b| {
            if (st.bold) |want| if (want != b) continue;
            for ([_]bool{ false, true }) |slant| {
                if (st.italic) |want| if (want != slant) continue;
                const key: installed_fonts.FaceKey = .of(fam.face(b, slant).face);
                const use = for (uses.items) |*u| {
                    if (std.meta.eql(u.key, key)) break u;
                } else blk: {
                    try uses.append(doc.allocator, .{ .key = key, .family = f.named });
                    break :blk &uses.items[uses.items.len - 1];
                };
                try use.chars.append(doc.allocator, char);
            }
        }
    }
    for (uses.items) |u| {
        if (faceWholeSize(doc, u.key, u.chars.items)) |bytes| return .{ .family = u.family, .bytes = bytes };
    }
    return null;
}

/// Returns `face`'s full file size in bytes if embedding `chars` requires the whole font and
/// it has not already been embedded whole in `doc`; otherwise null.
pub fn faceWholeSize(doc: *Document, face: installed_fonts.FaceKey, chars: []const u21) ?usize {
    doc.doc.lock(doc.io);
    defer doc.doc.unlock(doc.io);
    for (doc.added_whole.items) |added| if (std.meta.eql(added, face)) return null;
    const ed = doc.editor() catch return null;
    return wholeFontSize(ed, face, chars) catch null;
}

fn retype(ed: Edit, doc: *Document, in_doc_fonts: bool, page_index: usize, remove: mc.fz_rect, line: RetypedLine) Error!Fit {
    var l = line;
    if (in_doc_fonts) l.fonts = try doc.docFonts();
    return replaceText(ed, page_index, remove, l);
}

const BelowText = struct {
    chars: std.ArrayList(LineChar) = .empty,
    marks: std.ArrayList(mc.fz_rect) = .empty,
    bands: std.ArrayList(mc.fz_rect) = .empty,
    annots: std.ArrayList(i32) = .empty,
    limit: f32 = std.math.inf(f32),

    fn deinit(self: *BelowText, fz: *mupdf.Context, allocator: Allocator) void {
        for (self.chars.items) |ch| mc.fz_drop_font(fz, ch.font);
        self.chars.deinit(allocator);
        self.marks.deinit(allocator);
        self.bands.deinit(allocator);
        self.annots.deinit(allocator);
    }

    fn edit(self: *const BelowText) Below {
        return .{ .chars = self.chars.items, .marks = self.marks.items, .bands = self.bands.items, .annots = self.annots.items, .limit = self.limit };
    }
};

fn textBelow(doc: *Document, page_index: usize, column: [2]f32, was: []const LineChar, out: *BelowText) !void {
    if (was.len == 0) return;
    const stext = doc.stextFor(page_index) orelse return;
    const fz = mupdf.context(doc.root_ctx);
    var last_base = -std.math.inf(f32);
    var top = std.math.inf(f32);
    for (was) |ch| {
        last_base = @max(last_base, ch.base);
        top = @min(top, ch.origin.y - ch.size);
    }
    const bottom = bottomOf(fz, was);
    const annots = try doc.listPageAnnots(doc.allocator, page_index);
    defer Document.freePageAnnots(doc.allocator, annots);
    const inside = struct {
        fn f(r: mc.fz_rect, area: mc.fz_rect) bool {
            return mc.fz_is_point_inside_rect(.{ .x = (r.x0 + r.x1) / 2, .y = (r.y0 + r.y1) / 2 }, area) != 0;
        }
    }.f;
    const Line = struct { line: *const mupdf.StextLine, block: *const mc.fz_stext_block, base: f32, size: f32 };
    var under: std.ArrayList(Line) = .empty;
    defer under.deinit(doc.allocator);
    var beside = false;
    var text_top = std.math.inf(f32);
    var blocks: mupdf.Blocks = .init(stext);
    while (blocks.next()) |block| {
        if (block.type != mc.FZ_STEXT_BLOCK_TEXT) continue;
        var line: ?*const mupdf.StextLine = block.u.t.first_line;
        lines: while (line) |l| : (line = l.next) {
            const first: *const mupdf.StextChar = l.first_char orelse continue;
            text_top = @min(text_top, l.bbox.y0);
            const across = l.bbox.x1 > column[0] + 0.5 and l.bbox.x0 < column[1] - 0.5;
            if (!across and l.bbox.y1 > top and l.bbox.y0 < bottom) beside = true;
            if (!across or l.wmode != 0 or l.dir.x < 0.99) continue;
            if (first.origin.y <= last_base + first.size * 0.5) continue;
            if (first.flags & (mc.FZ_STEXT_FILLED | mc.FZ_STEXT_STROKED) == 0) continue;
            for (annots) |a| if (Document.Markup.of(a.annot_type) == null and inside(l.bbox, mupdf.fzRect(a.rect))) continue :lines;
            try under.append(doc.allocator, .{ .line = l, .block = block, .base = first.origin.y, .size = first.size });
        }
    }
    const Order = struct {
        fn lessThan(_: void, a: Line, b: Line) bool {
            return a.base < b.base;
        }
    };
    std.mem.sort(Line, under.items, {}, Order.lessThan);
    const page = stext.mediabox;
    const margin = if (text_top < page.y1) @max(0, text_top - page.y0) else 0;
    out.limit = @max(page.y1 - margin, bottom);
    var lines: std.ArrayList(*const mupdf.StextLine) = .empty;
    defer lines.deinit(doc.allocator);
    var prev_bottom = bottom;
    for (under.items, 0..) |u, i| {
        const box = u.line.bbox;
        const tol = @max(2, u.size);
        if (beside and (box.x0 < column[0] - tol or box.x1 > column[1] + tol)) break;
        if (box.y0 >= page.y1 - margin and box.y0 - prev_bottom > u.size) {
            out.limit = @max(out.limit, box.y0);
            break;
        }
        prev_bottom = @max(prev_bottom, box.y1);
        out.limit = @max(out.limit, box.y1);
        try lines.append(doc.allocator, u.line);
        const band: mc.fz_rect = .{ .x0 = box.x0, .y0 = u.base - u.size * 0.45, .x1 = box.x1, .y1 = u.base - u.size * 0.15 };
        if (i > 0 and under.items[i - 1].block == u.block) {
            const b = &out.bands.items[out.bands.items.len - 1];
            b.* = mc.fz_union_rect(b.*, band);
        } else try out.bands.append(doc.allocator, band);
    }
    for (annots) |a| if (Document.Markup.of(a.annot_type) != null) for (lines.items) |l| {
        if (!inside(mupdf.fzRect(a.rect), mc.fz_expand_rect(l.bbox, 1))) continue;
        try out.annots.append(doc.allocator, a.obj_num);
        break;
    };
    const from = out.chars.items.len;
    try charsOfLines(doc, page_index, lines.items, &out.chars, &out.marks);
    settleSpaces(out.chars.items[from..]);
}

fn glyphOf(glyphs: []const mc.tpz_glyph, used: []bool, c: *const mupdf.StextChar) c_int {
    var best: ?usize = null;
    var best_d: f32 = std.math.inf(f32);
    for (glyphs, 0..) |g, i| {
        if (used[i] or g.font != c.font or (g.ucs != c.c and ligatureHead(g.ucs) != c.c) or @abs(g.origin.y - c.origin.y) > c.size * 0.2) continue;
        const d = @abs(g.origin.x - c.origin.x);
        const reach: f32 = if (g.gid == -1) c.size * 2 else c.size * 0.6;
        if (d < reach and d < best_d) {
            best = i;
            best_d = d;
        }
    }
    const i = best orelse return 0;
    used[i] = true;
    return glyphs[i].gid;
}

fn ligatureHead(ucs: c_int) c_int {
    return switch (ucs) {
        0xFB00...0xFB04 => 'f',
        0xFB05, 0xFB06 => 's',
        else => 0,
    };
}

fn lineChars(doc: *Document, page_index: usize, origin: geometry.PointPt, paragraph: bool, out: *std.ArrayList(LineChar), marks: ?*std.ArrayList(mc.fz_rect)) !void {
    const stext = doc.stextFor(page_index) orelse return;
    const hit = mupdf.textAt(stext, .{ .x = origin.x + 0.5, .y = origin.y - 1 }) orelse return;
    var lines: std.ArrayList(*const mupdf.StextLine) = .empty;
    defer lines.deinit(doc.allocator);
    var line: ?*const mupdf.StextLine = if (paragraph) hit.block.u.t.first_line else hit.line;
    while (line) |l| : (line = if (paragraph) l.next else null) try lines.append(doc.allocator, l);
    const from = out.items.len;
    try charsOfLines(doc, page_index, lines.items, out, marks);
    settleSpaces(out.items[from..]);
}

fn settleSpaces(chars: []LineChar) void {
    for (chars, 0..) |*ch, i| if (FontMap.isSpace(ch.char)) {
        if (i == 0 or i + 1 == chars.len or chars[i - 1].line != ch.line or chars[i + 1].line != ch.line) {
            ch.underline = false;
            ch.strikethrough = false;
            ch.highlight = null;
            continue;
        }
        const prev = chars[i - 1];
        const next = chars[i + 1];
        ch.underline = ch.underline and prev.underline and next.underline;
        ch.strikethrough = ch.strikethrough and prev.strikethrough and next.strikethrough;
        if (prev.highlight == null or next.highlight == null) ch.highlight = null;
    };
}

fn charsOfLines(doc: *Document, page_index: usize, lines: []const *const mupdf.StextLine, out: *std.ArrayList(LineChar), marks: ?*std.ArrayList(mc.fz_rect)) !void {
    if (lines.len == 0) return;
    const fz = mupdf.context(doc.root_ctx);
    var area = mc.fz_empty_rect;
    var n_chars: usize = 0;
    for (lines) |l| {
        area = mc.fz_union_rect(area, l.bbox);
        var ch: ?*const mupdf.StextChar = l.first_char;
        while (ch) |c| : (ch = c.next) n_chars += 1;
    }
    const glyphs = try doc.allocator.alloc(mc.tpz_glyph, n_chars * 2 + 64);
    defer doc.allocator.free(glyphs);
    var count: c_int = 0;
    const dl = doc.acquireDisplayList(doc.root_ctx, page_index);
    defer if (dl) |d| mupdf.dropDisplayList(doc.root_ctx, d);
    if (dl) |d| if (mc.tpz_glyphs_in(fz, d, mc.fz_expand_rect(area, 1), glyphs.ptr, @intCast(glyphs.len), &count) != 0) {
        count = 0;
    };
    const decorated: Decorations = if (dl) |d| try .find(fz, doc.allocator, d, area) else .empty;
    defer decorated.deinit(doc.allocator);
    var boxes: std.ArrayList(mc.fz_rect) = .empty;
    defer boxes.deinit(doc.allocator);
    const from = out.items.len;
    defer settleDecorations(doc.allocator, decorated.rects, out.items[from..], boxes.items, marks) catch {};
    const used = try doc.allocator.alloc(bool, glyphs.len);
    defer doc.allocator.free(used);
    @memset(used, false);
    var index: u32 = 0;
    var base: ?f32 = null;
    for (lines) |l| {
        const c0 = l.first_char orelse continue;
        if (base) |b| {
            if (!sameRow(b, c0.*.origin.y, c0.*.size)) {
                index += 1;
                base = c0.*.origin.y;
            }
        } else base = c0.*.origin.y;
        var ch: ?*const mupdf.StextChar = l.first_char;
        while (ch) |c| : (ch = c.next) {
            const font = c.font orelse continue;
            const char = std.math.cast(u21, c.c) orelse std.unicode.replacement_character;
            const drawn = c != l.first_char and c.quad.ur.x - c.quad.ul.x < 0.01 and !FontMap.isSpace(char);
            const gid = if (drawn) -1 else glyphOf(glyphs[0..@intCast(count)], used, c);
            const decor = decorated.of(c.c, c.origin);
            const flags: u16 = if (decor) |d| d.flags else 0;
            try boxes.append(doc.allocator, mc.fz_rect_from_quad(c.quad));
            try out.append(doc.allocator, .{
                .underline = flags & mc.FZ_STEXT_UNDERLINE != 0,
                .strikethrough = flags & mc.FZ_STEXT_STRIKEOUT != 0,
                .highlight = if (decor) |d| d.highlight else null,
                .gid = gid,
                .char = char,
                .font = mc.fz_keep_font(fz, font).?,
                .size = c.size,
                .origin = c.origin,
                .rgb = rgbOf(c.argb),
                .line = index,
                .base = base.?,
            });
        }
    }
}

fn settleDecorations(allocator: Allocator, rects: []const Decorations.Mark, chars: []LineChar, boxes: []const mc.fz_rect, marks: ?*std.ArrayList(mc.fz_rect)) !void {
    for (rects) |m| {
        const r = m.rect;
        var reach = mc.fz_empty_rect;
        var size: f32 = 0;
        for (chars, boxes) |ch, box| {
            if (!decoratedBy(ch, m.flags) or !touches(r, box, ch.size)) continue;
            reach = mc.fz_union_rect(reach, box);
            size = @max(size, ch.size);
        }
        if (mc.fz_is_empty_rect(reach) != 0) continue;
        const tight = r.x0 >= reach.x0 - size * 0.6 and r.x1 <= reach.x1 + size * 0.6 and r.y1 - r.y0 <= size * 2;
        if (tight) {
            if (marks) |list| try list.append(allocator, r);
            continue;
        }
        for (chars, boxes) |*ch, box| {
            if (!touches(r, box, ch.size)) continue;
            if (m.flags & mc.FZ_STEXT_VECTOR_IS_UNDERLINE != 0) ch.underline = false;
            if (m.flags & mc.FZ_STEXT_VECTOR_IS_STRIKEOUT != 0) ch.strikethrough = false;
            if (m.flags & mc.FZ_STEXT_VECTOR_IS_HIGHLIGHT != 0) ch.highlight = null;
        }
    }
}

fn touches(r: mc.fz_rect, box: mc.fz_rect, size: f32) bool {
    return box.x0 <= r.x1 and box.x1 >= r.x0 and box.y0 - size * 0.5 <= r.y1 and box.y1 + size * 0.5 >= r.y0;
}

fn decoratedBy(ch: LineChar, flags: u32) bool {
    return (flags & mc.FZ_STEXT_VECTOR_IS_UNDERLINE != 0 and ch.underline) or
        (flags & mc.FZ_STEXT_VECTOR_IS_STRIKEOUT != 0 and ch.strikethrough) or
        (flags & mc.FZ_STEXT_VECTOR_IS_HIGHLIGHT != 0 and ch.highlight != null);
}

const Decorations = struct {
    chars: []const Char,
    rects: []const Mark,

    const Mark = struct { rect: mc.fz_rect, flags: u32 };
    const Char = struct { char: c_int, origin: mc.fz_point, flags: u16, highlight: ?[3]f32 };
    const empty: Decorations = .{ .chars = &.{}, .rects = &.{} };

    fn deinit(self: Decorations, allocator: Allocator) void {
        allocator.free(self.chars);
        allocator.free(self.rects);
    }

    fn find(fz: *mupdf.Context, allocator: Allocator, dl: *mc.fz_display_list, area: mc.fz_rect) !Decorations {
        var chars: std.ArrayList(Char) = .empty;
        errdefer chars.deinit(allocator);
        var rects: std.ArrayList(Mark) = .empty;
        errdefer rects.deinit(allocator);
        const opts: mc.fz_stext_options = .{ .flags = mc.FZ_STEXT_COLLECT_STYLES | mc.FZ_STEXT_COLLECT_VECTORS };
        const stext = mupdf.call(fz, .fz_new_stext_page_from_display_list, .{ dl, &opts }) catch null orelse return .empty;
        defer mc.fz_drop_stext_page(fz, stext);
        const within = mc.fz_expand_rect(area, 1);
        const kinds = mc.FZ_STEXT_VECTOR_IS_UNDERLINE | mc.FZ_STEXT_VECTOR_IS_STRIKEOUT | mc.FZ_STEXT_VECTOR_IS_HIGHLIGHT;
        var block = stext.*.first_block;
        while (block) |b| : (block = b.*.next) {
            if (mc.fz_overlaps_rect(b.*.bbox, within) == 0) continue;
            if (b.*.type == mc.FZ_STEXT_BLOCK_VECTOR and b.*.u.v.flags & kinds != 0) try rects.append(allocator, .{ .rect = b.*.bbox, .flags = b.*.u.v.flags });
        }
        block = stext.*.first_block;
        while (block) |b| : (block = b.*.next) {
            if (b.*.type != mc.FZ_STEXT_BLOCK_TEXT or mc.fz_overlaps_rect(b.*.bbox, within) == 0) continue;
            var line = b.*.u.t.first_line;
            while (line) |l| : (line = l.*.next) {
                var ch = l.*.first_char;
                while (ch) |c| : (ch = c.*.next) {
                    const flags = c.*.flags & (mc.FZ_STEXT_UNDERLINE | mc.FZ_STEXT_STRIKEOUT | mc.FZ_STEXT_HIGHLIGHT);
                    if (flags == 0) continue;
                    try chars.append(allocator, .{
                        .char = c.*.c,
                        .origin = c.*.origin,
                        .flags = @intCast(flags),
                        .highlight = if (flags & mc.FZ_STEXT_HIGHLIGHT != 0) highlightOf(stext, mc.fz_rect_from_quad(c.*.quad)) else null,
                    });
                }
            }
        }
        return .{ .chars = try chars.toOwnedSlice(allocator), .rects = try rects.toOwnedSlice(allocator) };
    }

    fn highlightOf(stext: *mc.fz_stext_page, box: mc.fz_rect) [3]f32 {
        const mid: mc.fz_point = .{ .x = (box.x0 + box.x1) / 2, .y = (box.y0 + box.y1) / 2 };
        var block = stext.first_block;
        while (block) |b| : (block = b.*.next) {
            if (b.*.type != mc.FZ_STEXT_BLOCK_VECTOR or b.*.u.v.flags & mc.FZ_STEXT_VECTOR_IS_HIGHLIGHT == 0) continue;
            if (mc.fz_is_point_inside_rect(mid, b.*.bbox) != 0) return rgbOf(b.*.u.v.argb);
        }
        return .{ 1, 1, 0 };
    }

    fn of(self: Decorations, char: c_int, origin: mc.fz_point) ?Char {
        for (self.chars) |d| if (d.char == char and @abs(d.origin.x - origin.x) < 0.01 and @abs(d.origin.y - origin.y) < 0.01) return d;
        return null;
    }
};

// ---- Edit-level PDF text replacement ----

fn eraseText(ed: Edit, page_index: usize, area: Rect) Error!void {
    try eraseIn(ed, page_index, area, mc.PDF_REDACT_TEXT_REMOVE, mc.PDF_REDACT_LINE_ART_NONE);
}

fn eraseLineArt(ed: Edit, page_index: usize, area: Rect) Error!void {
    try eraseIn(ed, page_index, area, mc.PDF_REDACT_TEXT_NONE, mc.PDF_REDACT_LINE_ART_REMOVE_IF_COVERED);
}

fn eraseIn(ed: Edit, page_index: usize, area: Rect, text: c_int, line_art: c_int) Error!void {
    const page = try ed.loadPage(ed.pdf, page_index);
    defer ed.dropPage(page);
    var opts = std.mem.zeroes(mc.pdf_redact_options);
    opts.image_method = mc.PDF_REDACT_IMAGE_NONE;
    opts.line_art = line_art;
    opts.text = text;
    const mark: *Annot = (try ed.call(.pdf_create_annot, .{ page, mc.PDF_ANNOT_REDACT })).?;
    defer mc.pdf_drop_annot(ed.fz, mark);
    try ed.call(.pdf_set_annot_rect, .{ mark, area });
    try ed.call(.pdf_apply_redaction, .{ mark, &opts });
}

fn eraseLine(ed: Edit, page_index: usize, remove: Rect, marks: []const Rect) Error!void {
    try eraseText(ed, page_index, remove);
    for (marks) |m| try eraseLineArt(ed, page_index, mc.fz_expand_rect(m, 0.5));
}

/// Returns `face`'s full file size in bytes if MuPDF cannot subset it for `chars`, else null.
pub fn wholeFontSize(ed: Edit, face: installed_fonts.FaceKey, chars: []const u21) Error!?usize {
    var inst = try LineWriter.Installed.open(ed, face.path, face.index, null) orelse return null;
    defer inst.deinit(ed.fz, ed.allocator);
    for (chars) |char| {
        if (FontMap.isSpace(char)) continue;
        const gid = try ed.call(.fz_encode_character, .{ inst.font, @as(c_int, char) });
        if (gid <= 0 or !try mupdf.hasOutline(ed.fz, inst.font, gid)) continue;
        if (std.mem.findScalar(c_int, inst.gids.items, gid) == null) try inst.gids.append(ed.allocator, gid);
    }
    if (inst.gids.items.len == 0) return null;
    const sub = inst.subset(ed, inst.gids.items) orelse return mc.fz_buffer_storage(ed.fz, inst.file, null);
    mc.fz_drop_buffer(ed.fz, sub);
    return null;
}

/// Erases text overlapping `remove` (and its decoration vectors), then stamps `line` and any
/// pushed-down following lines over page `page_index`.
pub fn replaceText(ed: Edit, page_index: usize, remove: Rect, line: RetypedLine) Error!Fit {
    const alloc = ed.allocator;
    const pv = try ed.pageView(page_index);

    var text: LineWriter = .{ .edit = ed, .page = pv.obj, .installed_families = line.installed, .document = line.fonts orelse &no_fonts, .ops = .init(alloc), .added_whole = line.added_whole };
    defer text.deinit();
    // Resolve page font resources before erasure, which may drop unused font references.
    try text.addStyle(line.font);
    for (line.was) |ch| try text.addStyle(ch.font);
    for (line.below.chars) |ch| try text.addStyle(ch.font);
    if (line.text.len == 0) {
        try eraseLine(ed, page_index, remove, line.marks);
        return .fits;
    }

    var chars: std.ArrayList(u21) = .empty;
    defer chars.deinit(alloc);
    var looks: std.ArrayList(CharStyle) = .empty;
    defer looks.deinit(alloc);
    var it = (std.unicode.Utf8View.init(line.text) catch return ed.fail("Not UTF-8")).iterator();
    var at: usize = 0;
    while (it.nextCodepoint()) |char| : (at += 1) {
        if (char == '\r') continue;
        try chars.append(alloc, char);
        if (line.styles) |styles| if (at < styles.len) try looks.append(alloc, styles[at]);
    }
    if (line.styles) |styles| if (styles.len != at) return ed.fail("Not a style for each character");
    const was = line.was;
    const kept = try alloc.alloc(?usize, chars.items.len);
    defer alloc.free(kept);
    try matchChars(alloc, chars.items, was, kept);

    const alignment = if (line.wrap) |w| w.alignment else line.alignment orelse .left;
    const justified = line.wrap != null and alignment == .justify;
    var space: ?f32 = null;
    if (!justified) for (was[0 .. @max(was.len, 1) - 1], 0..) |ch, i| {
        if (FontMap.isSpace(ch.char) and was[i + 1].line == ch.line) space = (was[i + 1].origin.x - ch.origin.x) / ch.size;
    };

    const variants = text.variants(was);

    const glyphs = try alloc.alloc(Glyph, chars.items.len);
    defer alloc.free(glyphs);
    var style: ?usize = null;
    var rise: f32 = 0;
    var was_size: f32 = 0;
    for (was) |ch| was_size = @max(was_size, ch.size);
    var new_size: f32 = 0;
    var last: ?struct { own: *mc.fz_font, family: ?FontFamily, bold: ?bool, italic: ?bool, variant: LineWriter.Variant } = null;
    for (chars.items, kept, glyphs, 0..) |char, k, *g, n| {
        if (k) |i| {
            rise = was[i].origin.y - was[i].base;
            style = i;
        } else if (style == null) style = for (kept[n..]) |later| (if (later) |l| break l) else if (was.len > 0) 0 else null;
        const s: ?LineChar = if (style) |i| was[i] else null;
        const asked: CharStyle = if (looks.items.len > 0) looks.items[n] else .{};
        const own_font = if (s) |c| c.font else line.font;
        const size = asked.size orelse if (s) |c| c.size else line.size;
        const rgb = asked.color orelse if (s) |c| c.rgb else .{ 0, 0, 0 };
        if (char == '\n') {
            g.* = .{ .size = size };
            rise = 0;
            continue;
        }
        new_size = @max(new_size, size);
        const same_look = if (last) |l| l.own == own_font and std.meta.eql(l.family, asked.family) and l.bold == asked.bold and l.italic == asked.italic else false;
        if (!same_look) {
            const own_style: mupdf.Base14.Style = .of(ed.fz, own_font, null);
            last = .{
                .own = own_font,
                .family = asked.family,
                .bold = asked.bold,
                .italic = asked.italic,
                .variant = try text.variant(own_font, asked.family, asked.bold orelse own_style.bold, asked.italic orelse own_style.italic),
            };
        }
        const font = last.?.variant;
        var want: LineWriter.Want = .{};
        var broken = false;
        const same: ?usize = if (k) |i| (if (font.font == was[i].font and size == was[i].size) i else null) else null;
        if (same) |i| {
            const lig = ligatureOf(was, kept, n, i);
            broken = lig.len > 1 and !lig.whole;
            if (i == lig.head and was[i].gid > 0 and !broken) want.gid = was[i].gid;
            if (i != lig.head and lig.whole) want.drawn = true;
        } else want.alternate = if (n > 0 and isWordChar(chars.items[n - 1])) variants.inner else variants.initial;
        const shown = try text.resolve(font.font, char, want);
        var advance = shown.advance * size;
        if (same) |i| if (!broken and !(justified and FontMap.isSpace(char)) and i + 1 < was.len and was[i + 1].line == was[i].line and was[i + 1].origin.x > was[i].origin.x) {
            advance = was[i + 1].origin.x - was[i].origin.x;
        };
        if (k == null and FontMap.isSpace(char)) if (space) |em| {
            advance = em * size;
        };
        g.* = .{
            .shown = shown,
            .advance = advance,
            .size = size,
            .rgb = rgb,
            .rise = rise,
            .fake = font.fake,
            .ascent = mc.fz_font_ascender(ed.fz, font.font),
            .descent = mc.fz_font_descender(ed.fz, font.font),
            .underline = asked.underline orelse if (s) |c| c.underline else false,
            .strikethrough = asked.strikethrough orelse if (s) |c| c.strikethrough else false,
            .highlight = asked.highlight orelse if (s) |c| c.highlight else null,
        };
    }

    var wrap = line.wrap;
    if (wrap) |*w| {
        if (line.spacing) |em| {
            w.pitch = em * @max(new_size, was_size * @intFromBool(new_size == 0));
        } else if (was_size > 0 and new_size > 0 and new_size != was_size) w.pitch *= new_size / was_size;
    }
    const rows = try layOut(alloc, chars.items, glyphs, line.origin, wrap, .{
        .alignment = alignment,
        .right = line.right,
        .em = line.spacing orelse RETYPED_LINE_EM,
    });
    defer alloc.free(rows);

    const xs = try alloc.alloc(f32, chars.items.len);
    defer alloc.free(xs);
    var marks: std.ArrayList(Decoration) = .empty;
    defer marks.deinit(alloc);
    for (rows) |row| {
        var x = row.x;
        for (chars.items[row.start..row.drawn], glyphs[row.start..row.drawn], row.start..) |char, g, i| {
            xs[i] = x;
            const width = g.advance + if (FontMap.isSpace(char)) row.stretch else 0;
            try decorate(&marks, alloc, g, x, width, row.y + g.rise);
            x += width;
        }
    }

    const below = line.below;
    const was_bottom = if (was.len > 0) bottomOf(ed.fz, was) else null;
    const grown = if (was_bottom) |b| rowsBottom(rows, glyphs, line.size) - b else 0;
    const push = if (grown > 0.5 and below.chars.len > 0) @max(0, @min(grown, below.limit - bottomOf(ed.fz, below.chars))) else 0;
    const short = below.chars.len > 0 and push < grown - 0.5;
    const fit: Fit = if (grown > 0.5 and (short or was_bottom.? + grown > below.limit + 0.5)) .overflows else .fits;
    const moved = try alloc.alloc(LineWriter.Shown, if (push > 0) below.chars.len else 0);
    defer alloc.free(moved);
    for (moved, 0..) |*shown, i| {
        const ch = below.chars[i];
        var head = i;
        while (head > 0 and below.chars[head].gid == -1) head -= 1;
        shown.* = try text.resolve(ch.font, ch.char, .{ .gid = @max(ch.gid, 0), .drawn = head != i and below.chars[head].gid > 0 });
        const next: ?LineChar = if (i + 1 < below.chars.len) below.chars[i + 1] else null;
        const width = if (next != null and next.?.base == ch.base and next.?.origin.x > ch.origin.x) next.?.origin.x - ch.origin.x else shown.advance * ch.size;
        try decorate(&marks, alloc, .{
            .size = ch.size,
            .rgb = ch.rgb,
            .ascent = mc.fz_font_ascender(ed.fz, ch.font),
            .descent = mc.fz_font_descender(ed.fz, ch.font),
            .underline = ch.underline,
            .strikethrough = ch.strikethrough,
            .highlight = ch.highlight,
        }, ch.origin.x, width, ch.origin.y + push);
    }

    try eraseLine(ed, page_index, remove, line.marks);
    if (push > 0) {
        for (below.bands) |band| try eraseText(ed, page_index, band);
        for (below.marks) |m| try eraseLineArt(ed, page_index, mc.fz_expand_rect(m, 0.5));
        for (below.annots) |obj| try ed.transformAnnot(page_index, obj, mc.fz_translate(0, push), 1);
    }
    text.print("1 0 0 -1 {d} {d} cm\n", .{ -pv.view.x0, pv.h + pv.view.y0 }) catch return error.OutOfMemory;
    for (marks.items) |m| if (m.kind == .highlight) m.write(&text.ops.writer) catch return error.OutOfMemory;
    text.writeAll("BT\n") catch return error.OutOfMemory;
    for (rows) |row| {
        for (row.start..row.drawn) |i| {
            const g = glyphs[i];
            try text.draw(g.shown, g.size, g.rgb, g.fake, .{ .x = xs[i], .y = row.y + g.rise });
        }
    }
    for (moved, below.chars[0..moved.len]) |shown, ch| try text.draw(shown, ch.size, ch.rgb, .{}, .{ .x = ch.origin.x, .y = ch.origin.y + push });
    try text.endRun();
    text.writeAll("ET\n") catch return error.OutOfMemory;
    for (marks.items) |m| if (m.kind != .highlight) m.write(&text.ops.writer) catch return error.OutOfMemory;
    try text.stamp(pv);
    return fit;
}

/// Lowest descender y-coordinate (y-down) across `chars`.
pub fn bottomOf(fz: *mc.fz_context, chars: []const LineChar) f32 {
    var bottom = -std.math.inf(f32);
    for (chars) |ch| bottom = @max(bottom, ch.origin.y - mc.fz_font_descender(fz, ch.font) * ch.size);
    return bottom;
}

fn rowsBottom(rows: []const Row, glyphs: []const Glyph, size: f32) f32 {
    var bottom = -std.math.inf(f32);
    for (rows) |row| {
        if (row.drawn == row.start) {
            const empty = if (row.end < glyphs.len) glyphs[row.end].size else size;
            bottom = @max(bottom, row.y + 0.2 * empty);
        }
        for (glyphs[row.start..row.drawn]) |g| bottom = @max(bottom, row.y + g.rise - g.descent * g.size);
    }
    return bottom;
}

fn decorate(marks: *std.ArrayList(Decoration), alloc: Allocator, g: Glyph, x: f32, width: f32, base: f32) Allocator.Error!void {
    if (g.highlight) |h| try Decoration.add(marks, alloc, .{ .kind = .highlight, .x0 = x, .x1 = x + width, .y0 = base - g.ascent * g.size, .y1 = base - g.descent * g.size, .rgb = h });
    inline for (.{ .underline, .strikethrough }) |kind| if (@field(g, @tagName(kind))) {
        const mid = base + g.size * Decoration.offset(kind);
        const h = g.size * Decoration.thickness / 2;
        try Decoration.add(marks, alloc, .{ .kind = kind, .x0 = x, .x1 = x + width, .y0 = mid - h, .y1 = mid + h, .rgb = g.rgb });
    };
}

const Decoration = struct {
    kind: Kind,
    x0: f32,
    x1: f32,
    y0: f32,
    y1: f32,
    rgb: [3]f32,

    const Kind = enum { underline, strikethrough, highlight };
    const thickness = 0.05;

    fn offset(comptime kind: Kind) f32 {
        return switch (kind) {
            .underline => 0.1,
            .strikethrough => -0.27,
            .highlight => unreachable,
        };
    }

    fn add(marks: *std.ArrayList(Decoration), alloc: Allocator, d: Decoration) Allocator.Error!void {
        for (marks.items) |*m| if (m.kind == d.kind and @abs(m.x1 - d.x0) < 0.01 and @abs(m.y0 - d.y0) < 0.01 and @abs(m.y1 - d.y1) < 0.01 and std.mem.eql(f32, &m.rgb, &d.rgb)) {
            m.x1 = d.x1;
            return;
        };
        try marks.append(alloc, d);
    }

    fn write(m: Decoration, out: *std.Io.Writer) std.Io.Writer.Error!void {
        try out.print("{d} {d} {d} rg {d} {d} {d} {d} re f\n", .{ m.rgb[0], m.rgb[1], m.rgb[2], m.x0, m.y0, m.x1 - m.x0, m.y1 - m.y0 });
    }
};

fn ligatureOf(was: []const LineChar, kept: []const ?usize, n: usize, i: usize) struct { head: usize, len: usize, whole: bool } {
    var head = i;
    while (head > 0 and was[head].gid == -1) head -= 1;
    var end = head + 1;
    while (end < was.len and was[end].gid == -1) end += 1;
    var whole = was[head].gid > 0;
    for (head..end) |j| {
        const at = @as(isize, @intCast(n)) + @as(isize, @intCast(j)) - @as(isize, @intCast(i));
        if (at < 0 or at >= kept.len or kept[@intCast(at)] != j) whole = false;
    }
    return .{ .head = head, .len = end - head, .whole = whole };
}

const Glyph = struct {
    shown: LineWriter.Shown = .{ .advance = 0 },
    advance: f32 = 0,
    size: f32,
    rgb: [3]f32 = .{ 0, 0, 0 },
    rise: f32 = 0,
    fake: LineWriter.Fake = .{},
    ascent: f32 = 0.8,
    descent: f32 = -0.2,
    underline: bool = false,
    strikethrough: bool = false,
    highlight: ?[3]f32 = null,
};

const Row = struct { start: usize, end: usize, drawn: usize = 0, x: f32, y: f32, stretch: f32 = 0 };

const Unwrapped = struct {
    alignment: Wrap.Alignment,
    right: f32,
    em: f32,
};

fn layOut(alloc: Allocator, chars: []const u21, glyphs: []const Glyph, origin: Point, wrap: ?Wrap, unwrapped: Unwrapped) Allocator.Error![]Row {
    var rows: std.ArrayList(Row) = .empty;
    errdefer rows.deinit(alloc);
    var y = origin.y;
    var from: usize = 0;
    while (true) {
        const stop = std.mem.findScalarPos(u21, chars, from, '\n') orelse chars.len;
        const hanging: ?f32 = if (lists.marker(chars[from..stop])) |m| x: {
            var x = origin.x;
            for (glyphs[from..][0..m.len]) |g| x += g.advance;
            break :x x;
        } else null;
        var start = from;
        while (true) {
            const x = if (wrap == null or start == from) origin.x else hanging orelse wrap.?.left;
            const end = if (wrap) |w| breakAt(chars, glyphs, start, stop, w.right - x) else stop;
            var row: Row = .{ .start = start, .end = end, .x = x, .y = y };
            row.drawn = end;
            while (row.drawn > start and FontMap.isSpace(chars[row.drawn - 1])) row.drawn -= 1;
            if (wrap) |w| alignRow(&row, chars, glyphs, w.alignment, w.left, w.right, end == stop) else alignRow(&row, chars, glyphs, unwrapped.alignment, origin.x, @max(unwrapped.right, origin.x), true);
            try rows.append(alloc, row);
            if (end >= stop) break;
            start = end;
            y += wrap.?.pitch;
        }
        if (stop >= chars.len) break;
        y += if (wrap) |w| w.pitch else glyphs[stop].size * unwrapped.em;
        from = stop + 1;
    }
    return rows.toOwnedSlice(alloc);
}

fn breakAt(chars: []const u21, glyphs: []const Glyph, start: usize, stop: usize, room: f32) usize {
    var width: f32 = 0;
    var after: ?usize = null;
    for (start..stop) |i| {
        width += glyphs[i].advance;
        if (FontMap.isSpace(chars[i])) {
            after = i + 1;
            continue;
        }
        if (width > room + 0.01) if (after) |a| {
            var end = a;
            while (end < stop and FontMap.isSpace(chars[end])) end += 1;
            return end;
        };
        if (chars[i] == '-' and i > start and isWordChar(chars[i - 1]) and i + 1 < stop and isWordChar(chars[i + 1])) after = i + 1;
    }
    return stop;
}

fn alignRow(row: *Row, chars: []const u21, glyphs: []const Glyph, alignment: Wrap.Alignment, left: f32, right: f32, last: bool) void {
    var end = row.end;
    while (end > row.start and FontMap.isSpace(chars[end - 1])) end -= 1;
    var width: f32 = 0;
    var spaces: usize = 0;
    for (row.start..end) |i| {
        width += glyphs[i].advance;
        if (FontMap.isSpace(chars[i])) spaces += 1;
    }
    if (width > right - left and alignment != .justify) return;
    switch (alignment) {
        .left => {},
        .center => row.x = (left + right - width) / 2,
        .right => row.x = right - width,
        .justify => if (!last and spaces > 0) {
            row.stretch = @max(0, (right - row.x - width) / @as(f32, @floatFromInt(spaces)));
        },
    }
}

fn isWordChar(char: u21) bool {
    return !FontMap.isSpace(char) and !(char < 128 and std.ascii.isPunctuation(@intCast(char))) and char > ' ';
}

fn matchChars(alloc: Allocator, all_chars: []const u21, all_was: []const LineChar, kept: []?usize) Allocator.Error!void {
    @memset(kept, null);
    var pre: usize = 0;
    while (pre < all_chars.len and pre < all_was.len and all_chars[pre] == all_was[pre].char) : (pre += 1) kept[pre] = pre;
    var post: usize = 0;
    while (post < all_chars.len - pre and post < all_was.len - pre and
        all_chars[all_chars.len - 1 - post] == all_was[all_was.len - 1 - post].char) : (post += 1)
    {
        kept[all_chars.len - 1 - post] = all_was.len - 1 - post;
    }
    const chars = all_chars[pre .. all_chars.len - post];
    const was = all_was[pre .. all_was.len - post];
    if (was.len == 0 or chars.len == 0 or was.len > max_compared or chars.len > max_compared) return;
    const w = was.len + 1;
    const lcs = try alloc.alloc(u16, (chars.len + 1) * w);
    defer alloc.free(lcs);
    @memset(lcs, 0);
    var a = chars.len;
    while (a > 0) {
        a -= 1;
        var b = was.len;
        while (b > 0) {
            b -= 1;
            lcs[a * w + b] = if (chars[a] == was[b].char) lcs[(a + 1) * w + b + 1] + 1 else @max(lcs[(a + 1) * w + b], lcs[a * w + b + 1]);
        }
    }
    var i: usize = 0;
    var j: usize = 0;
    while (i < chars.len and j < was.len) {
        if (chars[i] == was[j].char) {
            kept[pre + i] = pre + j;
            i += 1;
            j += 1;
        } else if (lcs[(i + 1) * w + j] >= lcs[i * w + j + 1]) i += 1 else j += 1;
    }
}

const LineWriter = struct {
    edit: Edit,
    page: *Obj,
    installed_families: []const installed_fonts.Family = &.{},
    document: *const DocFonts,
    added_whole: ?*std.ArrayList(installed_fonts.FaceKey) = null,
    ops: std.Io.Writer.Allocating,
    styles: std.ArrayList(Style) = .empty,
    fonts: std.ArrayList(struct { obj: ?*Obj, font: *mc.fz_font }) = .empty,
    run: ?Run = null,

    const Want = struct {
        gid: c_int = 0,
        alternate: bool = false,
        drawn: bool = false,
    };

    const Origin = union(enum) {
        page,
        standard: [*:0]const u8,
        file: installed_fonts.FaceKey,
    };

    const Style = struct {
        font: *mc.fz_font,
        map: ?FontMap,
        installed: ?Installed = null,
        looked: bool = false,
        standard: ?*mc.fz_font = null,
        origin: Origin = .page,
        face: ?*const DocFonts.Face = null,
    };

    const Fake = struct { bold: bool = false, italic: bool = false };

    const Installed = struct {
        font: *mc.fz_font,
        file: *mc.fz_buffer,
        name: [:0]u8,
        gids: std.ArrayList(c_int) = .empty,
        chars: std.ArrayList(u21) = .empty,

        fn open(ed: Edit, path: [*:0]const u8, index: c_int, as: ?[]const u8) Error!?Installed {
            const read = try ed.call(.fz_read_file, .{path}) orelse return null;
            defer mc.fz_drop_buffer(ed.fz, read);
            // Rewrite CID-keyed CFF charsets to identity before subsetting (MuPDF 1.28 CID-vs-GID bug).
            var data: [*c]u8 = undefined;
            const len = mc.fz_buffer_storage(ed.fz, read, &data);
            if (std.math.cast(u32, index)) |face| _ = cff.identityCharset(data[0..len], face);
            const given: ?[:0]u8 = if (as) |n| try ed.allocator.dupeSentinel(u8, n, 0) else null;
            errdefer if (given) |n| ed.allocator.free(n);
            const font = try ed.call(.fz_new_font_from_buffer, .{ if (given) |n| n.ptr else null, read, index, @as(c_int, 0) }) orelse {
                if (given) |n| ed.allocator.free(n);
                return null;
            };
            errdefer mc.fz_drop_font(ed.fz, font);
            const file = if (isCollection(ed.fz, read))
                try ed.call(.fz_extract_ttf_from_ttc, .{font}) orelse return ed.fail("No font")
            else
                mc.fz_keep_buffer(ed.fz, read).?;
            errdefer mc.fz_drop_buffer(ed.fz, file);
            const name_z = given orelse try ed.allocator.dupeSentinel(u8, std.mem.span(mc.fz_font_name(ed.fz, font)), 0);
            return .{ .font = font, .file = file, .name = name_z };
        }

        /// Returns a subset font buffer for `gids`, or null if MuPDF's subsetter rejects it
        /// (e.g. MuPDF 1.28 CFF subroutine-scanning bug on multi-FD CID-keyed fonts like Noto CJK).
        fn subset(i: *const Installed, ed: Edit, gids: []c_int) ?*mc.fz_buffer {
            return ed.call(.fz_subset_ttf_for_gids, .{ i.file, gids.ptr, @as(c_int, @intCast(gids.len)), @as(c_int, 0), @as(c_int, 1) }) catch null;
        }

        fn isCollection(fz: *mc.fz_context, file: *mc.fz_buffer) bool {
            var data: [*c]u8 = undefined;
            const len = mc.fz_buffer_storage(fz, file, &data);
            return len >= 4 and std.mem.eql(u8, data[0..4], "ttcf");
        }

        fn deinit(i: *Installed, fz: *mc.fz_context, allocator: Allocator) void {
            mc.fz_drop_font(fz, i.font);
            mc.fz_drop_buffer(fz, i.file);
            allocator.free(i.name);
            i.gids.deinit(allocator);
            i.chars.deinit(allocator);
        }
    };

    const Run = struct {
        font: usize,
        size: f32,
        rgb: [3]f32,
        fake: Fake,
        y: f32,
        next_x: f32,
        open: bool,
    };

    fn deinit(w: *LineWriter) void {
        const fz = w.edit.fz;
        for (w.styles.items) |*s| {
            if (s.map) |*m| m.deinit(fz, w.edit.allocator);
            if (s.installed) |*i| i.deinit(fz, w.edit.allocator);
            mc.fz_drop_font(fz, s.standard);
            if (s.origin != .page) mc.fz_drop_font(fz, s.font);
        }
        w.styles.deinit(w.edit.allocator);
        for (w.fonts.items) |f| if (f.obj) |o| mc.pdf_drop_obj(fz, o);
        w.fonts.deinit(w.edit.allocator);
        w.ops.deinit();
    }

    fn print(w: *LineWriter, comptime fmt: []const u8, args: anytype) std.Io.Writer.Error!void {
        try w.ops.writer.print(fmt, args);
    }

    fn writeAll(w: *LineWriter, bytes: []const u8) std.Io.Writer.Error!void {
        try w.ops.writer.writeAll(bytes);
    }

    fn addStyle(w: *LineWriter, font: *mc.fz_font) Error!void {
        for (w.styles.items) |s| if (s.font == font) return;
        const ed = w.edit;
        var map = try FontMap.find(ed.fz, ed.pdf, ed.allocator, w.page, font);
        errdefer if (map) |*m| m.deinit(ed.fz, ed.allocator);
        try w.styles.append(ed.allocator, .{ .font = font, .map = map });
    }

    const Variant = struct { font: *mc.fz_font, fake: Fake = .{} };

    fn variant(w: *LineWriter, font: *mc.fz_font, family: ?FontFamily, bold: bool, italic: bool) Error!Variant {
        const ed = w.edit;
        const fz = ed.fz;
        if (family) |f| if (f == .document) {
            if (try w.documentFace(font, f.document, bold, italic)) |v| return v;
            return w.variant(font, null, bold, italic);
        };
        const has: mupdf.Base14.Style = .of(fz, font, null);
        const own_name = std.mem.span(mc.tpz_font_family(font));
        var named: ?[]const u8 = if (own_name.len > 0) own_name else null;
        var standard: usize = @backingInt(has.family);
        var same_family = true;
        if (family) |f| switch (f) {
            .standard => |s| {
                named = null;
                standard = @backingInt(s);
                same_family = standard == @backingInt(has.family);
            },
            .named => |n| {
                named = n;
                same_family = std.ascii.eqlIgnoreCase(n, own_name);
            },
            .document => unreachable,
        };
        if (same_family and bold == has.bold and italic == has.italic) return .{ .font = font };
        for (w.styles.items) |s| {
            if (s.origin == .file) continue;
            const style_of: mupdf.Base14.Style = .of(fz, s.font, null);
            if (style_of.bold != bold or style_of.italic != italic) continue;
            const alike = if (named) |n|
                std.ascii.eqlIgnoreCase(std.mem.span(mc.tpz_font_family(s.font)), n) or (family == null and std.ascii.eqlIgnoreCase(nameKey(fz, s.font), nameKey(fz, font)))
            else
                same_family and std.ascii.eqlIgnoreCase(nameKey(fz, s.font), nameKey(fz, font));
            if (alike) return .{ .font = s.font };
        }
        if (named) |n| if (installed_fonts.find(w.installed_families, n)) |fam| {
            const match = fam.face(bold, italic);
            return .{ .font = try w.loadFace(match.face), .fake = .{ .bold = match.fake_bold, .italic = match.fake_italic } };
        };
        const name14 = mupdf.Base14.styled(standard, bold, italic);
        for (w.styles.items) |s| if (s.origin == .standard and s.origin.standard == name14) return .{ .font = s.font };
        const loaded = try ed.call(.fz_new_base14_font, .{name14}) orelse return ed.fail("No font");
        for (w.styles.items) |s| if (s.font == loaded) {
            mc.fz_drop_font(fz, loaded);
            return .{ .font = loaded };
        };
        w.addStyle(loaded) catch |e| {
            mc.fz_drop_font(fz, loaded);
            return e;
        };
        w.styles.items[w.styles.items.len - 1].origin = .{ .standard = name14 };
        return .{ .font = loaded };
    }

    fn documentFace(w: *LineWriter, font: *mc.fz_font, id: i32, bold: bool, italic: bool) Error!?Variant {
        const fz = w.edit.fz;
        const list = w.document;
        const want = list.byId(id) orelse return null;
        const own = list.of(fz, font);
        if (own) |o| if (std.ascii.eqlIgnoreCase(o.family_name, want.family_name) and o.bold == bold and o.italic == italic) return .{ .font = font };
        var near_buf: [64]*mc.fz_font = undefined;
        var n_near: usize = 0;
        for (w.styles.items) |s| if (s.origin == .page and n_near < near_buf.len) {
            near_buf[n_near] = s.font;
            n_near += 1;
        };
        const pick = list.face(id, bold, italic, if (own) |o| o.font else null, near_buf[0..n_near]) orelse return null;
        try w.addFace(pick.face);
        return .{ .font = pick.face.font, .fake = .{ .bold = pick.fake_bold, .italic = pick.fake_italic } };
    }

    fn addFace(w: *LineWriter, face: *const DocFonts.Face) Error!void {
        const ed = w.edit;
        for (w.styles.items) |*s| if (s.font == face.font) {
            if (s.face != null) return;
            s.face = face;
            if (s.map == null) s.map = try FontMap.ofObj(ed.fz, ed.pdf, ed.allocator, face.obj);
            return;
        };
        var map = try FontMap.ofObj(ed.fz, ed.pdf, ed.allocator, face.obj);
        errdefer if (map) |*m| m.deinit(ed.fz, ed.allocator);
        try w.styles.append(ed.allocator, .{ .font = face.font, .map = map, .face = face });
    }

    fn siblingCode(w: *LineWriter, face: *const DocFonts.Face, char: u21, alternate: bool) Error!?Shown {
        for (w.document.faces.items) |*other| {
            if (other == face or other.bold != face.bold or other.italic != face.italic) continue;
            if (!std.ascii.eqlIgnoreCase(other.family_name, face.family_name)) continue;
            try w.addFace(other);
            const m = w.style(other.font).map orelse continue;
            const code = m.get(char, alternate) orelse continue;
            return .{ .advance = code.advance, .draw = .{ .own = .{ .font = other.font, .obj = m.obj, .code = code.code, .bytes = code.bytes } } };
        }
        return null;
    }

    fn loadFace(w: *LineWriter, f: installed_fonts.Face) Error!*mc.fz_font {
        const key: installed_fonts.FaceKey = .of(f);
        for (w.styles.items) |s| if (s.origin == .file and std.meta.eql(s.origin.file, key)) return s.font;
        const ed = w.edit;
        try w.styles.ensureUnusedCapacity(ed.allocator, 1);
        const face = try Installed.open(ed, f.path.ptr, f.index, null) orelse return ed.fail("No font");
        w.styles.appendAssumeCapacity(.{
            .font = mc.fz_keep_font(ed.fz, face.font).?,
            .map = null,
            .installed = face,
            .looked = true,
            .origin = .{ .file = key },
        });
        return face.font;
    }

    fn nameKey(fz: *mc.fz_context, font: *mc.fz_font) []const u8 {
        return DocFonts.familyKey(mupdf.withoutSubsetPrefix(std.mem.span(mc.fz_font_name(fz, font))));
    }

    fn style(w: *LineWriter, font: *mc.fz_font) *Style {
        for (w.styles.items) |*s| if (s.font == font) return s;
        unreachable;
    }

    const Resource = union(enum) {
        obj: *Obj,
        embed,
        installed,
    };

    fn fontIndex(w: *LineWriter, font: *mc.fz_font, res: Resource) Error!usize {
        for (w.fonts.items, 0..) |f, i| if (f.font == font) return i;
        const ed = w.edit;
        const obj: ?*Obj = switch (res) {
            .obj => |o| mc.pdf_keep_obj(ed.fz, o).?,
            .embed => try ed.call(.pdf_add_cid_font, .{ ed.pdf, font }) orelse return ed.fail("No font"),
            .installed => null,
        };
        errdefer if (obj) |o| mc.pdf_drop_obj(ed.fz, o);
        try w.fonts.append(ed.allocator, .{ .obj = obj, .font = font });
        return w.fonts.items.len - 1;
    }

    fn installed(w: *LineWriter, s: *Style) ?*Installed {
        if (!s.looked) {
            s.looked = true;
            s.installed = w.loadInstalled(s.font) catch null;
        }
        return if (s.installed) |*i| i else null;
    }

    fn loadInstalled(w: *LineWriter, font: *mc.fz_font) Error!?Installed {
        const ed = w.edit;
        const find = mupdf.findSystemFont orelse return null;
        const font_name = mupdf.withoutSubsetPrefix(std.mem.span(mc.fz_font_name(ed.fz, font)));
        const found = find(ed.allocator, font_name) orelse return null;
        defer ed.allocator.free(found.path);
        // Reject named variable-font instances (upper 16 bits of face index) which embed as default.
        if (found.index < 0 or found.index > 0xFFFF) return null;
        return Installed.open(ed, found.path.ptr, found.index, font_name);
    }

    fn variants(w: *LineWriter, was: []const LineChar) struct { initial: bool, inner: bool } {
        var votes: [2][2]usize = @splat(@splat(0));
        for (was, 0..) |ch, i| {
            const map = w.style(ch.font).map orelse continue;
            if (!isWordChar(ch.char) or map.alternates.get(ch.char) == null) continue;
            const inner = i > 0 and isWordChar(was[i - 1].char);
            votes[@intFromBool(inner)][@intFromBool(map.isAlternate(ch.char, ch.gid))] += 1;
        }
        return .{ .initial = votes[0][1] > votes[0][0], .inner = votes[1][1] > votes[1][0] };
    }

    const Shown = struct {
        advance: f32,
        draw: union(enum) {
            none,
            own: struct { font: *mc.fz_font, obj: *Obj, code: u32, bytes: u8 },
            installed: struct { of: *mc.fz_font, gid: c_int, char: u21 },
            embed: struct { font: *mc.fz_font, gid: c_int },
        } = .none,
    };

    fn resolve(w: *LineWriter, font: *mc.fz_font, char: u21, want: Want) Error!Shown {
        const s = w.style(font);
        if (want.drawn) return .{ .advance = 0 };
        const own = if (s.map) |m| (if (want.gid > 0) m.glyphs.get(want.gid) else null) orelse m.get(char, want.alternate) else null;
        if (own) |code| return .{ .advance = code.advance, .draw = .{ .own = .{ .font = font, .obj = s.map.?.obj, .code = code.code, .bytes = code.bytes } } };
        if (s.face) |face| if (try w.siblingCode(face, char, want.alternate)) |shown| return shown;
        return w.resolveElse(w.style(font), font, char);
    }

    fn resolveElse(w: *LineWriter, s: *Style, font: *mc.fz_font, char: u21) Error!Shown {
        const ed = w.edit;
        const fz = ed.fz;
        var found: ?*mc.fz_font = font;
        var gid = if (s.origin == .file) 0 else try ed.call(.fz_encode_character, .{ font, @as(c_int, char) });
        if (gid > 0 and !FontMap.isSpace(char) and !try mupdf.hasOutline(fz, font, gid)) gid = 0;
        if (gid > 0 and FontMap.isSpace(char) and try ed.call(.fz_advance_glyph, .{ font, gid, @as(c_int, 0) }) < 0.1) gid = 0;
        if (gid <= 0) if (w.installed(s)) |inst| {
            const g = try ed.call(.fz_encode_character, .{ inst.font, @as(c_int, char) });
            if (g > 0 and (FontMap.isSpace(char) or try mupdf.hasOutline(fz, inst.font, g))) {
                const advance = try ed.call(.fz_advance_glyph, .{ inst.font, g, @as(c_int, 0) });
                if (FontMap.isSpace(char)) return .{ .advance = advance };
                return .{ .advance = advance, .draw = .{ .installed = .{ .of = font, .gid = g, .char = char } } };
            }
        };
        if (gid <= 0) {
            if (s.standard == null) s.standard = try ed.call(.fz_new_base14_font, .{mupdf.Base14.like(fz, font, if (s.map) |m| m.flags else null)}) orelse return ed.fail("No font");
            gid = try ed.call(.fz_encode_character_with_fallback, .{ s.standard, @as(c_int, char), @as(c_int, 0), @as(c_int, 0), &found });
        }
        const f = found orelse return .{ .advance = 0 };
        const advance = try ed.call(.fz_advance_glyph, .{ f, gid, @as(c_int, 0) });
        if (gid <= 0 or FontMap.isSpace(char)) return .{ .advance = advance };
        return .{ .advance = advance, .draw = .{ .embed = .{ .font = f, .gid = gid } } };
    }

    fn draw(w: *LineWriter, shown: Shown, size: f32, rgb: [3]f32, fake: Fake, at: Point) Error!void {
        switch (shown.draw) {
            .none => {},
            .own => |o| try w.glyph(try w.fontIndex(o.font, .{ .obj = o.obj }), o.code, o.bytes, shown.advance, size, rgb, fake, at),
            .installed => |i| {
                const inst = &w.style(i.of).installed.?;
                if (std.mem.findScalar(c_int, inst.gids.items, i.gid) == null) {
                    try inst.gids.ensureUnusedCapacity(w.edit.allocator, 1);
                    try inst.chars.append(w.edit.allocator, i.char);
                    inst.gids.appendAssumeCapacity(i.gid);
                }
                try w.glyph(try w.fontIndex(inst.font, .installed), @intCast(i.gid), 2, shown.advance, size, rgb, fake, at);
            },
            .embed => |e| try w.glyph(try w.fontIndex(e.font, .embed), @intCast(e.gid), 2, shown.advance, size, rgb, fake, at),
        }
    }

    fn glyph(w: *LineWriter, index: usize, code: u32, bytes: u8, advance: f32, size: f32, rgb: [3]f32, fake: Fake, at: Point) Error!void {
        const same = if (w.run) |r| r.font == index and r.size == size and std.mem.eql(f32, &r.rgb, &rgb) and std.meta.eql(r.fake, fake) and @abs(r.y - at.y) < 0.01 and @abs(at.x - r.next_x) < size * 4 else false;
        if (!same) {
            try w.endRun();
            const stroke = if (fake.bold) size * 0.03 else 0;
            w.print("{d} {d} {d} rg {d} {d} {d} RG {d} w {d} Tr /TpzText{d} {d} Tf 1 0 {d} -1 {d} {d} Tm [", .{
                rgb[0], rgb[1],                                   rgb[2],
                rgb[0], rgb[1],                                   rgb[2],
                stroke, @as(u8, if (fake.bold) 2 else 0),         index,
                size,   @as(f32, if (fake.italic) 0.2126 else 0), at.x,
                at.y,
            }) catch return error.OutOfMemory;
            w.run = .{ .font = index, .size = size, .rgb = rgb, .fake = fake, .y = at.y, .next_x = at.x, .open = false };
        }
        const r = &w.run.?;
        const shift = (at.x - r.next_x) / size * 1000;
        if (@abs(shift) > 0.5) {
            if (r.open) w.writeAll(">") catch return error.OutOfMemory;
            w.print(" {d:.1} ", .{-shift}) catch return error.OutOfMemory;
            r.open = false;
        }
        if (!r.open) w.writeAll("<") catch return error.OutOfMemory;
        r.open = true;
        var b = bytes;
        while (b > 0) {
            b -= 1;
            w.print("{x:0>2}", .{@as(u8, @truncate(code >> @intCast(b * 8)))}) catch return error.OutOfMemory;
        }
        r.next_x = at.x + advance * size;
    }

    fn endRun(w: *LineWriter) Error!void {
        const r = w.run orelse return;
        w.writeAll(if (r.open) "> ] TJ\n" else " ] TJ\n") catch return error.OutOfMemory;
        w.run = null;
    }

    fn embedInstalled(w: *LineWriter, font: *mc.fz_font) Error!*Obj {
        const ed = w.edit;
        const s = for (w.styles.items) |*s| {
            if (s.installed) |*i| if (i.font == font) break s;
        } else unreachable;
        const inst = &s.installed.?;
        if (try w.addSubset(inst)) |obj| {
            errdefer mc.pdf_drop_obj(ed.fz, obj);
            try w.putToUnicode(obj, inst.gids.items, inst.chars.items);
            return obj;
        }
        const obj = try ed.call(.pdf_add_cid_font, .{ ed.pdf, inst.font }) orelse return ed.fail("No font");
        errdefer mc.pdf_drop_obj(ed.fz, obj);
        if (s.origin == .file) if (w.added_whole) |list| try list.append(ed.allocator, s.origin.file);
        return obj;
    }

    fn addSubset(w: *LineWriter, inst: *const Installed) Error!?*Obj {
        const ed = w.edit;
        const sub = inst.subset(ed, inst.gids.items) orelse return null;
        defer mc.fz_drop_buffer(ed.fz, sub);
        const subset = try ed.call(.fz_new_font_from_buffer, .{ inst.name.ptr, sub, @as(c_int, 0), @as(c_int, 0) }) orelse return ed.fail("No font");
        defer mc.fz_drop_font(ed.fz, subset);
        return try ed.call(.pdf_add_cid_font, .{ ed.pdf, subset }) orelse return ed.fail("No font");
    }

    fn putToUnicode(w: *LineWriter, obj: *Obj, gids: []const c_int, chars: []const u21) Error!void {
        const ed = w.edit;
        var cmap: std.Io.Writer.Allocating = .init(ed.allocator);
        defer cmap.deinit();
        const out = &cmap.writer;
        out.writeAll(OcrLayer.cmap_header) catch return error.OutOfMemory;
        var i: usize = 0;
        while (i < gids.len) {
            const n = @min(100, gids.len - i);
            out.print("{d} beginbfchar\n", .{n}) catch return error.OutOfMemory;
            for (gids[i..][0..n], chars[i..][0..n]) |gid, char| {
                out.print("<{x:0>4}> <", .{@as(u16, @intCast(gid))}) catch return error.OutOfMemory;
                if (char <= 0xFFFF) {
                    out.print("{x:0>4}", .{@as(u16, @intCast(char))}) catch return error.OutOfMemory;
                } else {
                    const s = char - 0x10000;
                    out.print("{x:0>4}{x:0>4}", .{ @as(u16, @intCast(0xD800 + (s >> 10))), @as(u16, @intCast(0xDC00 + (s & 0x3FF))) }) catch return error.OutOfMemory;
                }
                out.writeAll(">\n") catch return error.OutOfMemory;
            }
            out.writeAll("endbfchar\n") catch return error.OutOfMemory;
            i += n;
        }
        out.writeAll(OcrLayer.cmap_footer) catch return error.OutOfMemory;
        const stream = try ed.newStream(cmap.written());
        defer mc.pdf_drop_obj(ed.fz, stream);
        try ed.call(.pdf_dict_put, .{ obj, name("ToUnicode"), stream });
    }

    fn stamp(w: *LineWriter, pv: Edit.PageView) Error!void {
        const ed = w.edit;
        const fz = ed.fz;
        const res = try ed.call(.pdf_new_dict, .{ ed.pdf, @as(c_int, 1) }) orelse return ed.fail("No object");
        defer mc.pdf_drop_obj(fz, res);
        const fonts = try ed.call(.pdf_new_dict, .{ ed.pdf, @as(c_int, @intCast(w.fonts.items.len)) }) orelse return ed.fail("No object");
        try ed.call(.pdf_dict_put_drop, .{ res, name("Font"), fonts });
        for (w.fonts.items, 0..) |*f, i| {
            if (f.obj == null) f.obj = try w.embedInstalled(f.font);
            var key_buf: [32]u8 = undefined;
            const key = std.fmt.bufPrintSentinel(&key_buf, "TpzText{d}", .{i}, 0) catch unreachable;
            try ed.call(.pdf_dict_puts, .{ fonts, key.ptr, f.obj.? });
        }
        const ops = w.ops.written();
        const buf = try ed.call(.fz_new_buffer_from_copied_data, .{ ops.ptr, ops.len });
        defer mc.fz_drop_buffer(fz, buf);
        try ed.stampForm(pv, res, buf);
    }
};

test "an installed CID-keyed CFF font is subset to the glyphs drawn, not those of their numbers as CIDs" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    const ctx = mupdf.Ctx.init(io, 0) orelse return error.NoContext;
    defer ctx.deinit();
    const fz = mupdf.context(ctx);
    const ed: Edit = .{ .fz = fz, .pdf = undefined, .allocator = alloc, .now = 0, .author = "" };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "cid-keyed.otf", .data = @embedFile("cid-keyed.otf") });
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir = path_buf[0..try tmp.dir.realPath(io, &path_buf)];
    const path = try std.fmt.allocPrintSentinel(alloc, "{s}/cid-keyed.otf", .{dir}, 0);
    defer alloc.free(path);
    var inst = try LineWriter.Installed.open(ed, path.ptr, 0, null) orelse return error.TestUnexpectedResult;
    defer inst.deinit(fz, alloc);
    var n = try mupdf.call(fz, .fz_encode_character, .{ inst.font, @as(c_int, 'n') });
    const g = try mupdf.call(fz, .fz_encode_character, .{ inst.font, @as(c_int, 'G') });
    try std.testing.expectEqual(@as(c_int, 40), n);
    try std.testing.expectEqual(@as(c_int, 7), g);

    const sub = inst.subset(ed, (&n)[0..1]) orelse return error.TestUnexpectedResult;
    defer mc.fz_drop_buffer(fz, sub);
    const subset = try mupdf.call(fz, .fz_new_font_from_buffer, .{ null, sub, @as(c_int, 0), @as(c_int, 0) }) orelse return error.TestUnexpectedResult;
    defer mc.fz_drop_font(fz, subset);
    try std.testing.expect(try outlined(fz, subset, n));
    try std.testing.expect(!try outlined(fz, subset, g));
}

fn outlined(fz: *mc.fz_context, font: *mc.fz_font, gid: c_int) mupdf.Error!bool {
    const path = try mupdf.call(fz, .fz_outline_glyph, .{ font, gid, mc.fz_identity }) orelse return false;
    defer mc.fz_drop_path(fz, path);
    const Count = struct {
        fn point(_: ?*mc.fz_context, arg: ?*anyopaque, _: f32, _: f32) callconv(.c) void {
            const n: *usize = @ptrCast(@alignCast(arg));
            n.* += 1;
        }
        fn curve(_: ?*mc.fz_context, arg: ?*anyopaque, _: f32, _: f32, _: f32, _: f32, _: f32, _: f32) callconv(.c) void {
            const n: *usize = @ptrCast(@alignCast(arg));
            n.* += 1;
        }
        fn close(_: ?*mc.fz_context, _: ?*anyopaque) callconv(.c) void {}
    };
    const walker: mc.fz_path_walker = .{ .moveto = Count.point, .lineto = Count.point, .curveto = Count.curve, .closepath = Count.close, .quadto = null, .curvetov = null, .curvetoy = null, .rectto = null };
    var segments: usize = 0;
    try mupdf.call(fz, .fz_walk_path, .{ path, &walker, @as(?*anyopaque, &segments) });
    return segments > 1;
}
