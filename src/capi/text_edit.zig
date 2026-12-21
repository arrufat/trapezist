//! Inline text block inspection, styled text replacement, and document/system font C API exports.

const std = @import("std");
const core = @import("core");
const common = @import("common.zig");
const Document = common.Document;
const Status = common.Status;
const Rect = common.Rect;
const BlockBuilder = common.BlockBuilder;
const allocator = common.allocator;

pub const Wrap = extern struct {
    left: f32,
    right: f32,
    pitch: f32,
    alignment: i32,

    pub fn of(w: Document.Wrap) Wrap {
        return .{ .left = w.left, .right = w.right, .pitch = w.pitch, .alignment = @backingInt(w.alignment) };
    }

    pub fn toCore(self: Wrap) ?Document.Wrap {
        const alignment = std.enums.fromInt(Document.Wrap.Alignment, self.alignment) orelse return null;
        if (!(self.pitch > 0) or !(self.right > self.left)) return null;
        return .{ .left = self.left, .right = self.right, .pitch = self.pitch, .alignment = alignment };
    }
};

pub const StyleRun = extern struct {
    start: i32,
    len: i32,
    family: i32,
    family_name: ?[*:0]const u8,
    size: f32,
    rgb: [3]f32,
    highlight: [3]f32,
    bold: i8,
    italic: i8,
    underline: i8,
    strikethrough: i8,
    has_rgb: bool,
    has_highlight: i8,
    document_font: i32,

    pub fn of(run: Document.LineFont, len: usize, family_name: [*:0]const u8) StyleRun {
        return .{
            .start = @intCast(run.start),
            .len = @intCast(len),
            .family = @backingInt(run.family),
            .family_name = family_name,
            .size = run.size,
            .rgb = run.color,
            .highlight = run.highlight orelse .{ 0, 0, 0 },
            .bold = @intFromBool(run.bold),
            .italic = @intFromBool(run.italic),
            .underline = @intFromBool(run.underline),
            .strikethrough = @intFromBool(run.strikethrough),
            .has_rgb = true,
            .has_highlight = @intFromBool(run.highlight != null),
            .document_font = run.id,
        };
    }

    fn change(self: StyleRun) error{InvalidArgument}!Document.CharStyle {
        const flag = struct {
            fn f(v: i8) error{InvalidArgument}!?bool {
                return switch (v) {
                    -1 => null,
                    0 => false,
                    1 => true,
                    else => error.InvalidArgument,
                };
            }
        }.f;
        if (self.size != 0 and !common.validFontSize(self.size)) return error.InvalidArgument;
        return .{
            .family = if (self.document_font > 0)
                .{ .document = self.document_font }
            else if (self.family_name) |n|
                .{ .named = std.mem.span(n) }
            else if (self.family < 0)
                null
            else
                .{ .standard = common.freeTextFont(self.family) orelse return error.InvalidArgument },
            .size = if (self.size > 0) self.size else null,
            .color = if (self.has_rgb) self.rgb else null,
            .bold = try flag(self.bold),
            .italic = try flag(self.italic),
            .underline = try flag(self.underline),
            .strikethrough = try flag(self.strikethrough),
            .highlight = switch (self.has_highlight) {
                -1 => null,
                0 => @as(?[3]f32, null),
                1 => @as(?[3]f32, self.highlight),
                else => return error.InvalidArgument,
            },
        };
    }
};

pub const TextBlock = extern struct {
    x0: f32,
    y0: f32,
    x1: f32,
    y1: f32,
    origin_x: f32,
    origin_y: f32,
    text: [*:0]const u8,
    font_size: f32,
    recognized: bool,
    wrapped: bool,
    band: Rect,
    wrap: Wrap,
    family: i32,
    rgb: [3]f32,
    bold: bool,
    italic: bool,
    runs: [*]const StyleRun,
    n_runs: i32,
    spacing: f32,
};

pub const FontFamily = extern struct {
    name: [*:0]const u8,
    path: [*:0]const u8,
};

pub const DocumentFont = extern struct {
    id: i32,
    name: [*:0]const u8,
    family_name: [*:0]const u8,
    family: i32,
    bold: bool,
    italic: bool,
    has_file: bool,
};

pub const DocumentFamily = extern struct {
    name: [*:0]const u8,
    family: i32,
    faces: [*]const DocumentFont,
    n_faces: i32,
};

pub export fn tpz_text_block_at(doc: *Document, page: i32, x: f32, y: f32, out: *?*TextBlock) Status {
    out.* = null;
    const i = common.pageIndex(doc, page) orelse return .out_of_range;
    const line = doc.paragraphAt(allocator, i, x, y) orelse return .ok;
    defer line.deinit(allocator);
    const fonts = doc.lineFonts(allocator, i, line) orelse &.{};
    defer Document.LineFont.deinitAll(fonts, allocator);

    var builder: BlockBuilder(TextBlock) = .{};
    builder.addArray(StyleRun, fonts.len);
    for (fonts) |f| builder.addStr(f.family_name);
    builder.addStr(line.text);
    var block = builder.build(1) orelse return .out_of_memory;
    const runs = block.take(StyleRun, fonts.len);
    const n_chars = std.unicode.utf8CountCodepoints(line.text) catch line.text.len;
    for (fonts, runs, 0..) |f, *r, k| {
        const end = if (k + 1 < fonts.len) fonts[k + 1].start else n_chars;
        r.* = .of(f, end -| f.start, block.string(f.family_name));
    }
    const band = line.band();
    block.items[0] = .{
        .x0 = line.rect.x0,
        .y0 = line.rect.y0,
        .x1 = line.rect.x1,
        .y1 = line.rect.y1,
        .origin_x = line.origin.x,
        .origin_y = line.origin.y,
        .text = block.string(line.text),
        .font_size = line.size,
        .recognized = line.recognized,
        .wrapped = line.wrap != null,
        .band = band,
        .wrap = if (line.wrap) |w| .of(w) else std.mem.zeroes(Wrap),
        .family = @backingInt(line.family),
        .rgb = line.color,
        .bold = line.bold,
        .italic = line.italic,
        .runs = runs.ptr,
        .n_runs = @intCast(runs.len),
        .spacing = line.spacing(),
    };
    out.* = &block.items[0];
    return .ok;
}

fn charStyles(text: []const u8, runs: ?[*]const StyleRun, n_runs: i32) error{ InvalidArgument, OutOfMemory }!?[]Document.CharStyle {
    if (runs == null or n_runs <= 0) return null;
    const n_chars = std.unicode.utf8CountCodepoints(text) catch return error.InvalidArgument;
    const st = try allocator.alloc(Document.CharStyle, n_chars);
    errdefer allocator.free(st);
    @memset(st, .{});
    for (runs.?[0..@intCast(n_runs)]) |run| {
        if (run.start < 0 or run.len < 0 or @as(usize, @intCast(run.start)) + @as(usize, @intCast(run.len)) > n_chars) return error.InvalidArgument;
        @memset(st[@intCast(run.start)..][0..@intCast(run.len)], try run.change());
    }
    return st;
}

pub export fn tpz_replace_text(
    doc: *Document,
    page: i32,
    remove: ?*const Rect,
    text: ?[*:0]const u8,
    origin_x: f32,
    origin_y: f32,
    wrap: ?*const Wrap,
    alignment: i32,
    spacing: f32,
    runs: ?[*]const StyleRun,
    n_runs: i32,
    recognized: bool,
    overflows: ?*bool,
) Status {
    const i = common.pageIndex(doc, page) orelse return .out_of_range;
    const rem = remove orelse return .invalid_argument;
    const t = std.mem.span(text orelse return .invalid_argument);
    if (spacing < 0 or spacing > 10) return .invalid_argument;
    const paragraph: ?Document.Wrap = if (wrap) |w| (w.toCore() orelse return .invalid_argument) else null;
    const aligned: ?Document.Wrap.Alignment = if (alignment < 0) null else std.enums.fromInt(Document.Wrap.Alignment, alignment) orelse return .invalid_argument;
    const styles = charStyles(t, runs, n_runs) catch |e| return common.failed(e, .invalid_argument);
    defer if (styles) |st| allocator.free(st);

    const fit = doc.replaceText(i, rem.*, .{
        .text = t,
        .origin = .{ .x = origin_x, .y = origin_y },
        .styles = styles,
        .alignment = aligned,
        .spacing = if (spacing > 0) spacing else null,
        .wrap = paragraph,
        .recognized = recognized,
    }) catch |e| return common.editFailed(e);
    if (overflows) |o| o.* = fit == .overflows;
    return .ok;
}

pub export fn tpz_retype_whole_font(
    doc: *Document,
    text: ?[*:0]const u8,
    runs: ?[*]const StyleRun,
    n_runs: i32,
    run: *i32,
    bytes: *i64,
) Status {
    run.* = -1;
    bytes.* = 0;
    const t = std.mem.span(text orelse return .invalid_argument);
    const styles = charStyles(t, runs, n_runs) catch |e| return common.failed(e, .invalid_argument);
    defer if (styles) |st| allocator.free(st);
    const whole = (doc.retypeWholeFont(.{ .text = t, .origin = .{ .x = 0, .y = 0 }, .styles = styles }) catch |e| return common.failed(e, .invalid_argument)) orelse return .ok;
    for (runs.?[0..@intCast(n_runs)], 0..) |r, i| {
        const name = r.family_name orelse continue;
        if (r.document_font > 0 or std.mem.span(name).ptr != whole.family.ptr) continue;
        run.* = @intCast(i);
        bytes.* = @intCast(whole.bytes);
        return .ok;
    }
    return .ok;
}

pub export fn tpz_font_families(out: *?[*]FontFamily, n_out: *i32) Status {
    out.* = null;
    n_out.* = 0;
    const families = core.installed_fonts.families(common.io());
    if (families.len == 0) return .ok;
    var builder: BlockBuilder(FontFamily) = .{};
    for (families) |f| {
        builder.addStr(f.name);
        builder.addStr(f.face(false, false).face.path);
    }
    var block = builder.build(families.len) orelse return .out_of_memory;
    for (families, block.items) |f, *o| o.* = .{
        .name = block.string(f.name),
        .path = block.string(f.face(false, false).face.path),
    };
    out.* = block.items.ptr;
    n_out.* = @intCast(families.len);
    return .ok;
}

pub export fn tpz_document_families(doc: *Document, out: *?[*]DocumentFamily, n_out: *i32) Status {
    out.* = null;
    n_out.* = 0;
    const families = doc.documentFamilies(allocator, false) catch |e| return common.failed(e, .invalid_argument);
    defer families.deinit(allocator);
    if (families.list.len == 0) return .ok;
    var builder: BlockBuilder(DocumentFamily) = .{};
    builder.addArray(DocumentFont, families.fonts.len);
    for (families.fonts) |f| {
        builder.addStr(f.name);
        builder.addStr(f.family_name);
    }
    var block = builder.build(families.list.len) orelse return .out_of_memory;
    const faces = block.take(DocumentFont, families.fonts.len);
    for (families.fonts, faces) |f, *o| o.* = .{
        .id = f.id,
        .name = block.string(f.name),
        .family_name = block.string(f.family_name),
        .family = @backingInt(f.family),
        .bold = f.bold,
        .italic = f.italic,
        .has_file = f.has_file,
    };
    var at: usize = 0;
    for (families.list, block.items) |f, *o| {
        o.* = .{ .name = faces[at].family_name, .family = @backingInt(f.family), .faces = faces[at..].ptr, .n_faces = @intCast(f.faces.len) };
        at += f.faces.len;
    }
    out.* = block.items.ptr;
    n_out.* = @intCast(families.list.len);
    return .ok;
}

pub export fn tpz_document_font_file(doc: *Document, id: i32, out: *?[*]u8, len: *usize) Status {
    out.* = null;
    len.* = 0;
    const bytes = doc.documentFontFile(allocator, id) orelse return .ok;
    common.setBytesOut(bytes, out, len);
    return .ok;
}
