//! Typed `GtkTextTag` style table, run tags, hanging-indent tags, and Pango attribute extraction for `InlineText`.
const RichTags = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const c = @import("c");
const ui = @import("../../ui.zig");
const fonts = @import("../../fonts.zig");
const Document = @import("core").Document;
const dark = @import("core").dark;

/// Style run of a retyped page line (character offset, font fallback list, metrics, and colors).
pub const Run = struct {
    /// Start index in characters within the initial text.
    start: usize,
    /// Comma-separated Pango font families in fallback order.
    families: [:0]const u8,
    /// Display family name shown in the font chooser.
    family_name: [:0]const u8,
    /// Document font id, or 0 if not an embedded document font.
    doc_font: i32 = 0,
    family: Document.FreeTextFont,
    bold: bool,
    italic: bool,
    small_caps: bool,
    /// Font size ratio relative to the line's base size.
    scale: f32,
    /// Font size in PDF points.
    size: f32,
    color: [3]f32,
    underline: bool = false,
    strikethrough: bool = false,
    highlight: ?[3]f32 = null,
};

pub const Decoration = enum { bold, italic, underline, strikethrough };

/// Resolved character appearance; `.family.named` slices are borrowed for the editor's lifetime.
pub const CharLook = struct {
    family: Document.FontFamily,
    size: f32,
    color: [3]f32,
    bold: bool = false,
    italic: bool = false,
    underline: bool = false,
    strikethrough: bool = false,
    highlight: ?[3]f32 = null,

    pub fn decorated(self: CharLook, d: Decoration) bool {
        return switch (d) {
            .bold => self.bold,
            .italic => self.italic,
            .underline => self.underline,
            .strikethrough => self.strikethrough,
        };
    }
};

pub const Kind = enum(u8) {
    family,
    size,
    color,
    bold,
    italic,
    underline,
    strikethrough,
    highlight,
};

/// Typed style override stored per `GtkTextTag` in the table.
pub const Change = union(Kind) {
    family: Document.FontFamily,
    size: f32,
    color: [3]f32,
    bold: bool,
    italic: bool,
    underline: bool,
    strikethrough: bool,
    highlight: ?[3]f32,
};

const Entry = struct {
    tag: *c.GtkTextTag,
    change: Change,
};

entries: std.ArrayList(Entry) = .empty,
owned_names: std.ArrayList([:0]u8) = .empty,

pub fn deinit(self: *RichTags, allocator: Allocator) void {
    for (self.owned_names.items) |n| allocator.free(n);
    self.owned_names.deinit(allocator);
    self.entries.deinit(allocator);
    self.* = .{};
}

/// Convert `change` into a single-field `Document.CharStyle`.
pub fn toCharStyle(change: Change) Document.CharStyle {
    return switch (change) {
        .family => |v| .{ .family = v },
        .size => |v| .{ .size = v },
        .color => |v| .{ .color = v },
        .bold => |v| .{ .bold = v },
        .italic => |v| .{ .italic = v },
        .underline => |v| .{ .underline = v },
        .strikethrough => |v| .{ .strikethrough = v },
        .highlight => |v| .{ .highlight = v },
    };
}

/// Overlay non-null fields of `change` onto `to` (`*CharLook` or `*Document.CharStyle`).
pub fn apply(to: anytype, change: Document.CharStyle) void {
    inline for (@typeInfo(Document.CharStyle).@"struct".field_names) |name| {
        if (@field(change, name)) |v| @field(to, name) = v;
    }
}

fn rgbEql(a: [3]f32, b: [3]f32) bool {
    return @abs(a[0] - b[0]) < 0.002 and @abs(a[1] - b[1]) < 0.002 and @abs(a[2] - b[2]) < 0.002;
}

fn changeEql(a: Change, b: Change) bool {
    if (@as(Kind, a) != @as(Kind, b)) return false;
    return switch (a) {
        .family => |af| switch (af) {
            .standard => |s| b.family == .standard and s == b.family.standard,
            .document => |id| b.family == .document and id == b.family.document,
            .named => |n| b.family == .named and std.mem.eql(u8, n, b.family.named),
        },
        .size => |s| @abs(s - b.size) < 0.005,
        .color => |col| rgbEql(col, b.color),
        .bold => |v| v == b.bold,
        .italic => |v| v == b.italic,
        .underline => |v| v == b.underline,
        .strikethrough => |v| v == b.strikethrough,
        .highlight => |h| if (h) |hv| (if (b.highlight) |bv| rgbEql(hv, bv) else false) else b.highlight == null,
    };
}

fn shown(rgb: [3]f32, dark_mode: bool) [3]f32 {
    return if (dark_mode) dark.color(rgb) else rgb;
}

fn internName(self: *RichTags, allocator: Allocator, name: []const u8) ![:0]const u8 {
    for (self.owned_names.items) |existing| {
        if (std.mem.eql(u8, existing, name)) return existing;
    }
    const copy = try allocator.dupeSentinel(u8, name, 0);
    errdefer allocator.free(copy);
    try self.owned_names.append(allocator, copy);
    return copy;
}

/// Return an existing or newly created `GtkTextTag` representing `change`.
pub fn getOrCreate(
    self: *RichTags,
    allocator: Allocator,
    buffer: *c.GtkTextBuffer,
    change: Change,
    runs: []const Run,
    doc_families: []const fonts.DocFamily,
    base_font: Document.FreeTextFont,
    base_font_size: f32,
    dark_mode: bool,
) ?*c.GtkTextTag {
    for (self.entries.items) |e| {
        if (changeEql(e.change, change)) return e.tag;
    }

    var stored = change;
    if (change == .family and change.family == .named) {
        const owned = self.internName(allocator, change.family.named) catch return null;
        stored = .{ .family = .{ .named = owned } };
    }

    const table = c.gtk_text_buffer_get_tag_table(buffer);
    const tag = c.gtk_text_tag_new(null) orelse return null;
    defer c.g_object_unref(tag);
    const obj = ui.cast(*c.GObject, tag);
    switch (stored) {
        .family => |fam| {
            var families_buf: [512]u8 = undefined;
            const families: [*:0]const u8 = switch (fam) {
                .standard => |f| fonts.standardFamilies(f).ptr,
                .named => |n| for (runs) |r| {
                    if (std.mem.eql(u8, r.family_name, n)) break r.families.ptr;
                } else (std.fmt.bufPrintSentinel(&families_buf, "{s}, {s}", .{ n, fonts.standardFamilies(.sans) }, 0) catch return null).ptr,
                .document => |id| if (fonts.docFamilyOf(doc_families, id)) |i| doc_families[i].families.ptr else fonts.standardFamilies(base_font).ptr,
            };
            c.g_object_set(obj, "family", families, @as(?*anyopaque, null));
        },
        .size => |size| {
            c.g_object_set(obj, "scale", @as(f64, size / base_font_size), @as(?*anyopaque, null));
        },
        .color => |rgb| {
            const fg = ui.rgba(shown(rgb, dark_mode));
            c.g_object_set(obj, "foreground-rgba", &fg, @as(?*anyopaque, null));
        },
        .bold => |on| c.g_object_set(obj, "weight", @as(c_int, if (on) c.PANGO_WEIGHT_BOLD else c.PANGO_WEIGHT_NORMAL), @as(?*anyopaque, null)),
        .italic => |on| c.g_object_set(obj, "style", @as(c_int, if (on) c.PANGO_STYLE_ITALIC else c.PANGO_STYLE_NORMAL), @as(?*anyopaque, null)),
        .underline => |on| c.g_object_set(obj, "underline", @as(c_int, if (on) c.PANGO_UNDERLINE_SINGLE else c.PANGO_UNDERLINE_NONE), @as(?*anyopaque, null)),
        .strikethrough => |on| c.g_object_set(obj, "strikethrough", @as(c_int, @intFromBool(on)), @as(?*anyopaque, null)),
        .highlight => |maybe_rgb| {
            // Transparent background overrides any highlight inherited from a run tag.
            const bg: c.GdkRGBA = if (maybe_rgb) |rgb| ui.rgba(shown(rgb, dark_mode)) else .{ .red = 0, .green = 0, .blue = 0, .alpha = 0 };
            c.g_object_set(obj, "background-rgba", &bg, @as(?*anyopaque, null));
        },
    }

    const idx = self.entries.items.len;
    self.entries.ensureUnusedCapacity(allocator, 1) catch return null;
    c.g_object_set_data(obj, "tpz-change", @ptrFromInt(idx + 1));
    if (c.gtk_text_tag_table_add(table, tag) == 0) return null;
    self.entries.appendAssumeCapacity(.{ .tag = tag, .change = stored });
    return tag;
}

/// Typed `Change` attached to `tag`, or null if `tag` is not a change tag.
pub fn changeOf(self: *const RichTags, tag: *c.GtkTextTag) ?Change {
    const raw = @intFromPtr(c.g_object_get_data(ui.cast(*c.GObject, tag), "tpz-change"));
    if (raw == 0 or raw > self.entries.items.len) return null;
    return self.entries.items[raw - 1].change;
}

/// Replace any existing change tag of `kind` over `start..end` with `tag`.
pub fn applyRange(self: *const RichTags, buffer: *c.GtkTextBuffer, kind: Kind, tag: *c.GtkTextTag, start: c_int, end: c_int) void {
    var a: c.GtkTextIter = undefined;
    var b: c.GtkTextIter = undefined;
    for (self.entries.items) |entry| {
        if (@as(Kind, entry.change) != kind) continue;
        c.gtk_text_buffer_get_iter_at_offset(buffer, &a, start);
        c.gtk_text_buffer_get_iter_at_offset(buffer, &b, end);
        c.gtk_text_buffer_remove_tag(buffer, entry.tag, &a, &b);
    }
    c.gtk_text_buffer_get_iter_at_offset(buffer, &a, start);
    c.gtk_text_buffer_get_iter_at_offset(buffer, &b, end);
    c.gtk_text_buffer_apply_tag(buffer, tag, &a, &b);
}

/// Tag each initial run of `buffer` with its font, scale, color, and decorations.
pub fn tagRuns(buffer: *c.GtkTextBuffer, runs: []const Run, dark_mode: bool) void {
    const chars = c.gtk_text_buffer_get_char_count(buffer);
    for (runs, 0..) |run, i| {
        const start: c_int = @intCast(@min(run.start, @as(usize, @intCast(chars))));
        const end: c_int = if (i + 1 < runs.len) @intCast(@min(runs[i + 1].start, @as(usize, @intCast(chars)))) else chars;
        if (end <= start) continue;
        const fg = ui.rgba(shown(run.color, dark_mode));
        const tag = c.gtk_text_buffer_create_tag(
            buffer,
            null,
            "family",
            run.families.ptr,
            "weight",
            @as(c_int, if (run.bold) c.PANGO_WEIGHT_BOLD else c.PANGO_WEIGHT_NORMAL),
            "style",
            @as(c_int, if (run.italic) c.PANGO_STYLE_ITALIC else c.PANGO_STYLE_NORMAL),
            "scale",
            @as(f64, run.scale),
            "font-features",
            @as([*:0]const u8, if (run.small_caps) "c2sc" else ""),
            "foreground-rgba",
            &fg,
            @as(?*anyopaque, null),
        );
        if (run.underline) c.g_object_set(tag, "underline", @as(c_int, c.PANGO_UNDERLINE_SINGLE), @as(?*anyopaque, null));
        if (run.strikethrough) c.g_object_set(tag, "strikethrough", @as(c_int, 1), @as(?*anyopaque, null));
        if (run.highlight) |h| {
            const bg = ui.rgba(shown(h, dark_mode));
            c.g_object_set(tag, "background-rgba", &bg, @as(?*anyopaque, null));
        }
        c.g_object_set_data(ui.cast(*c.GObject, tag), "tpz-run", @ptrFromInt(i + 1));
        var a: c.GtkTextIter = undefined;
        var b: c.GtkTextIter = undefined;
        c.gtk_text_buffer_get_iter_at_offset(buffer, &a, start);
        c.gtk_text_buffer_get_iter_at_offset(buffer, &b, end);
        c.gtk_text_buffer_apply_tag(buffer, tag, &a, &b);
    }
}

/// 0-based run index if `tag` is a run tag.
pub fn runIndex(tag: *c.GtkTextTag) ?usize {
    const raw = @intFromPtr(c.g_object_get_data(ui.cast(*c.GObject, tag), "tpz-run"));
    return if (raw > 0) raw - 1 else null;
}

pub fn isHang(tag: *c.GtkTextTag) bool {
    return c.g_object_get_data(ui.cast(*c.GObject, tag), "tpz-hang") != null;
}

pub fn hangOf(at: *const c.GtkTextIter) c_int {
    const tags = c.gtk_text_iter_get_tags(at);
    defer c.g_slist_free(tags);
    var node = tags;
    while (node) |n| : (node = n.*.next) {
        const width = @intFromPtr(c.g_object_get_data(@ptrCast(@alignCast(n.*.data)), "tpz-hang"));
        if (width > 0) return @intCast(width);
    }
    return 0;
}

pub fn removeHang(tag: ?*c.GtkTextTag, data: ?*anyopaque) callconv(.c) void {
    if (!isHang(tag.?)) return;
    const buf: *c.GtkTextBuffer = @ptrCast(@alignCast(data.?));
    var a: c.GtkTextIter = undefined;
    var b: c.GtkTextIter = undefined;
    c.gtk_text_buffer_get_bounds(buf, &a, &b);
    c.gtk_text_buffer_remove_tag(buf, tag, &a, &b);
}

/// Extract font, scale, and feature Pango attributes for applied tags in `a..b`.
pub fn tagAttributes(a: *const c.GtkTextIter, b: *const c.GtkTextIter) *c.PangoAttrList {
    return tagAttributesFor(a, b, null);
}

/// Like `tagAttributes`, reusing `utf8` (the text of `a..b`) to compute span byte lengths
/// without allocating per-span substrings.
pub fn tagAttributesFor(a: *const c.GtkTextIter, b: *const c.GtkTextIter, utf8: ?[*:0]const u8) *c.PangoAttrList {
    const attrs = c.pango_attr_list_new().?;
    var it = a.*;
    var byte: c_uint = 0;
    var cursor: ?[*:0]const u8 = utf8;
    while (c.gtk_text_iter_compare(&it, b) < 0) {
        var next = it;
        _ = c.gtk_text_iter_forward_to_tag_toggle(&next, null);
        if (c.gtk_text_iter_compare(&next, b) > 0) next = b.*;
        const len: c_uint = if (cursor) |ptr| blk: {
            const chars = c.gtk_text_iter_get_offset(&next) - c.gtk_text_iter_get_offset(&it);
            const end_ptr = c.g_utf8_offset_to_pointer(ptr, chars);
            cursor = end_ptr;
            break :blk @intCast(@intFromPtr(end_ptr) - @intFromPtr(ptr));
        } else blk: {
            const seg = c.gtk_text_iter_get_text(&it, &next);
            const n: c_uint = @intCast(std.mem.len(seg));
            c.g_free(seg);
            break :blk n;
        };
        const tags = c.gtk_text_iter_get_tags(&it);
        defer c.g_slist_free(tags);
        var node = tags;
        // Lowest priority first so later insertions override earlier ones.
        while (node) |n| : (node = n.*.next) {
            var desc: ?*c.PangoFontDescription = null;
            var scale: f64 = 1.0;
            var scale_set: c.gboolean = 0;
            var features: [*c]u8 = null;
            c.g_object_get(n.*.data, "font-desc", &desc, "scale", &scale, "scale-set", &scale_set, "font-features", &features, @as(?*anyopaque, null));
            if (features) |f| {
                defer c.g_free(f);
                insertAttr(attrs, c.pango_attr_font_features_new(f), byte, len);
            }
            if (desc) |d| {
                defer c.pango_font_description_free(d);
                insertAttr(attrs, c.pango_attr_font_desc_new(d), byte, len);
            }
            if (scale_set != 0) insertAttr(attrs, c.pango_attr_scale_new(scale), byte, len);
        }
        byte += len;
        it = next;
    }
    return attrs;
}

fn insertAttr(attrs: *c.PangoAttrList, attr: [*c]c.PangoAttribute, byte: c_uint, len: c_uint) void {
    const a: *c.PangoAttribute = attr orelse return;
    a.start_index = byte;
    a.end_index = byte + len;
    c.pango_attr_list_insert(attrs, a);
}

test "RichTags: typed Change equality and CharStyle overlay" {
    try std.testing.expect(changeEql(.{ .family = .{ .named = "Inter" } }, .{ .family = .{ .named = "Inter" } }));
    try std.testing.expect(!changeEql(.{ .family = .{ .named = "Inter" } }, .{ .family = .{ .named = "Sans" } }));
    try std.testing.expect(changeEql(.{ .size = 12.001 }, .{ .size = 12.004 }));
    try std.testing.expect(!changeEql(.{ .size = 12.0 }, .{ .size = 12.5 }));
    try std.testing.expect(changeEql(.{ .highlight = null }, .{ .highlight = null }));
    try std.testing.expect(!changeEql(.{ .highlight = null }, .{ .highlight = .{ 1, 1, 0 } }));

    var look: CharLook = .{ .family = .{ .standard = .sans }, .size = 12.0, .color = .{ 0, 0, 0 } };
    apply(&look, toCharStyle(.{ .bold = true }));
    apply(&look, toCharStyle(.{ .color = .{ 1, 0, 0 } }));
    apply(&look, toCharStyle(.{ .highlight = .{ 1, 1, 0 } }));
    try std.testing.expect(look.bold);
    try std.testing.expectEqual([3]f32{ 1, 0, 0 }, look.color);
    try std.testing.expectEqual(@as(?[3]f32, .{ 1, 1, 0 }), look.highlight);
    apply(&look, toCharStyle(.{ .highlight = null }));
    try std.testing.expectEqual(@as(?[3]f32, null), look.highlight);
}
