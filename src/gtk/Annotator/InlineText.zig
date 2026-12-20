//! On-page text editor: a transparent GtkTextView over the canvas, laid out to match the
//! FreeText annotation MuPDF will draw
const std = @import("std");
const Allocator = std.mem.Allocator;
const c = @import("c");
const ui = @import("../ui.zig");
const fonts = @import("../fonts.zig");
const Canvas = @import("../Canvas.zig");
const Document = @import("core").Document;
const geometry = @import("core").geometry;
const RectPt = geometry.RectPt;
const InlineText = @This();

/// MuPDF puts FreeText's first baseline 0.8 em below the rectangle top, lines 1.2 em apart
pub const BASELINE_EM = 0.8;
const LINE_HEIGHT_EM = Document.FREE_TEXT_LINE_EM;

pub const Target = struct {
    page_index: usize,
    x_pt: f32,
    y_pt: f32,
    font: Document.FreeTextFont,
    font_size: f32,
    color: [3]f32,
    /// FreeText annotation being edited, or 0 for a new one
    obj_num: i32 = 0,
    /// Page line being retyped: covered while editing; text overlapping `band` is removed on commit
    replaces: ?Replaced = null,
};

/// A page line as found, before any change
pub const Replaced = struct {
    bbox: RectPt,
    band: RectPt,
    /// Where its first baseline starts
    origin: geometry.PointPt,
    /// Its exact size, and as the editor shows it, rounded
    size: f32,
    shown_size: f32,
    /// The family closest to its font
    family: Document.FreeTextFont,
    /// Its first character's colour
    color: [3]f32,
    /// How it wraps, if a paragraph
    wrap: ?Document.Wrap = null,
    /// Recognized text, retyped unseen where it was
    recognized: bool = false,

    /// Where the editor starts, at the left of a paragraph, else at the line
    fn left(self: Replaced) f32 {
        return if (self.wrap) |w| w.left else self.origin.x;
    }
};

pub const Committed = struct {
    target: Target,
    /// Allocated with the allocator given to `finish`
    text: [:0]u8,
    /// Text or style changed since the editor opened
    modified: bool,
    /// Typed text size, page points
    width_pt: f32,
    height_pt: f32,

    pub fn annotRect(self: Committed) RectPt {
        const t = self.target;
        // The editor never wraps, as MuPDF wraps only lines that don't fit
        return Document.freeTextRect(t.x_pt, t.y_pt, self.width_pt, self.height_pt, t.font_size);
    }

    /// The retyped line: in its own fonts, sizes, colours and place, unless the family,
    /// size, colour or place was changed
    pub fn retype(self: Committed) Document.Retype {
        const t = self.target;
        const r = t.replaces.?;
        const same_size = t.font_size == r.shown_size;
        const moved = t.x_pt != r.left() or t.y_pt != r.origin.y - r.shown_size * BASELINE_EM;
        return .{
            .text = if (self.isBlank()) "" else self.text,
            .origin = if (same_size and !moved) r.origin else .{ .x = t.x_pt, .y = t.y_pt + t.font_size * BASELINE_EM },
            .size = if (same_size) null else t.font_size,
            .rgb = if (std.mem.eql(f32, &t.color, &r.color)) null else t.color,
            .family = if (t.font == r.family) null else t.font,
            .wrap = if (moved) null else r.wrap,
            .recognized = r.recognized,
        };
    }

    pub fn isBlank(self: Committed) bool {
        return std.mem.trim(u8, self.text, " \t\r\n").len == 0;
    }
};

/// A run of a retyped line's text in one font and size
pub const Run = struct {
    /// Its first character's index in the initial text, counted in characters
    start: usize,
    /// Pango families, in fallback order
    families: [:0]const u8,
    bold: bool,
    italic: bool,
    /// Capitals shown as small capitals
    small_caps: bool,
    /// Its size over the line's
    scale: f32,
};

canvas: ?*c.GtkWidget = null,
/// GtkTextView while editing; owned reference
view: ?*c.GtkWidget = null,
css: ?*c.GtkCssProvider = null,
target: Target = undefined,
family: [:0]const u8 = undefined,
/// The first run's families, owned with GLib, when retyping a line in its own fonts
run_family: ?[*:0]u8 = null,
/// Runs' tags in effect: until the line is restyled, which retypes it in one font
runs_on: bool = false,
/// The first run's weight and slant, which a restyled line takes, as the page will
bold: bool = false,
italic: bool = false,
rgb: [3]u8 = .{ 0, 0, 0 },
/// Font size the CSS was built for, its ascent, and line spacing (CSS px)
font_px: f64 = 0.0,
ascent_px: f64 = 0.0,
line_px: f64 = 0.0,
/// Cached `textSize()` for the current buffer text and style
cached_size: ?Size = null,
on_finish: ?*const fn (?*anyopaque) void = null,
owner: ?*anyopaque = null,

const Size = struct { w: f64, h: f64 };

pub fn isActive(self: *const InlineText) bool {
    return self.view != null;
}

pub fn grabFocus(self: *InlineText) void {
    if (self.view) |view| _ = c.gtk_widget_grab_focus(view);
}

/// Restyle the text, shown in `display_rgb`; counts as a modification
pub fn setStyle(self: *InlineText, font: Document.FreeTextFont, font_size: f32, color: [3]f32, display_rgb: [3]f32) void {
    const view = self.view orelse return;
    self.target.font = font;
    self.target.font_size = font_size;
    self.target.color = color;
    self.rgb = .{ toByte(display_rgb[0]), toByte(display_rgb[1]), toByte(display_rgb[2]) };
    if (self.run_family) |run_family| {
        const r = self.target.replaces.?;
        self.setRunsOn(font == r.family and font_size == r.shown_size);
        // A new size keeps the line's first font, a new family doesn't
        self.family = if (font == r.family) std.mem.span(run_family) else fonts.standardFamilies(font);
    } else self.family = fonts.standardFamilies(font);
    // Rebuild the style at the next placement, triggered by the redraw below
    self.font_px = 0.0;
    c.gtk_text_buffer_set_modified(c.gtk_text_view_get_buffer(ui.cast(*c.GtkTextView, view)), 1);
    if (self.canvas) |canvas| Canvas.queueDraw(canvas);
}

/// Show an editor for `target`. The canvas calls `place` on every allocation, scroll and
/// redraw, which must answer with `allocate` or `hide`. Esc and Ctrl+Enter call `on_finish`.
pub fn begin(
    self: *InlineText,
    canvas: *c.GtkWidget,
    target: Target,
    initial_text: []const u8,
    /// The initial text's fonts, to retype a line in; empty for the target's
    runs: []const Run,
    display_rgb: [3]f32,
    place: Canvas.PlaceFn,
    on_finish: *const fn (?*anyopaque) void,
    owner: ?*anyopaque,
) void {
    self.cancel(true);

    const view: *c.GtkWidget = c.gtk_text_view_new();
    _ = c.g_object_ref_sink(view);
    const tv = ui.cast(*c.GtkTextView, view);
    c.gtk_widget_add_css_class(view, "tpz-inline-text");
    var class_buf: [32]u8 = undefined;
    if (std.fmt.bufPrintSentinel(&class_buf, "tpz-inline-{x}", .{@intFromPtr(self)}, 0)) |class| {
        c.gtk_widget_add_css_class(view, class.ptr);
    } else |_| {}
    // A paragraph wraps within its width, as it will on the page
    const wrap = if (target.replaces) |r| r.wrap else null;
    c.gtk_text_view_set_wrap_mode(tv, if (wrap != null) c.GTK_WRAP_WORD else c.GTK_WRAP_NONE);
    if (wrap) |wr| c.gtk_text_view_set_justification(tv, switch (wr.alignment) {
        .left => c.GTK_JUSTIFY_LEFT,
        .center => c.GTK_JUSTIFY_CENTER,
        .right => c.GTK_JUSTIFY_RIGHT,
        .justify => c.GTK_JUSTIFY_FILL,
    });
    c.gtk_text_view_set_left_margin(tv, 0);
    c.gtk_text_view_set_right_margin(tv, 0);
    c.gtk_text_view_set_top_margin(tv, 0);
    c.gtk_text_view_set_bottom_margin(tv, 0);

    const buffer = c.gtk_text_view_get_buffer(tv);
    c.gtk_text_buffer_set_text(buffer, initial_text.ptr, @intCast(initial_text.len));
    const font_map = if (runs.len > 0) fonts.editorFontMap() else null;
    if (font_map) |map| {
        c.gtk_widget_set_font_map(view, map);
        tagRuns(buffer, runs);
        // Typed text takes the style of the text before it
        _ = c.g_signal_connect_data(buffer, "insert-text", @ptrCast(&onInsertText), null, null, c.G_CONNECT_AFTER);
    }
    c.gtk_text_buffer_set_modified(buffer, 0);
    var end: c.GtkTextIter = undefined;
    c.gtk_text_buffer_get_end_iter(buffer, &end);
    c.gtk_text_buffer_place_cursor(buffer, &end);

    ui.onKey(view, true, &onKeyPressed, self);
    // The view doesn't request more room as it fills, so re-place it on every edit
    ui.connect(buffer, "changed", &onBufferChanged, self);

    const css = c.gtk_css_provider_new().?;
    c.gtk_style_context_add_provider_for_display(
        c.gtk_widget_get_display(canvas),
        ui.cast(*c.GtkStyleProvider, css),
        c.GTK_STYLE_PROVIDER_PRIORITY_APPLICATION,
    );

    self.* = .{
        .canvas = canvas,
        .view = view,
        .css = css,
        .target = target,
        .family = fonts.standardFamilies(target.font),
        .run_family = if (font_map != null) c.g_strdup(runs[0].families.ptr) else null,
        .runs_on = font_map != null,
        .bold = font_map != null and runs[0].bold,
        .italic = font_map != null and runs[0].italic,
        .rgb = .{ toByte(display_rgb[0]), toByte(display_rgb[1]), toByte(display_rgb[2]) },
        .on_finish = on_finish,
        .owner = owner,
    };

    if (self.run_family) |f| self.family = std.mem.span(f);

    Canvas.setOverlay(canvas, view, place, owner);
    _ = c.gtk_widget_grab_focus(view);
}

/// Tag each run of `buffer`'s text with its font
fn tagRuns(buffer: *c.GtkTextBuffer, runs: []const Run) void {
    const chars = c.gtk_text_buffer_get_char_count(buffer);
    for (runs, 0..) |run, i| {
        const start: c_int = @intCast(@min(run.start, @as(usize, @intCast(chars))));
        const end: c_int = if (i + 1 < runs.len) @intCast(@min(runs[i + 1].start, @as(usize, @intCast(chars)))) else chars;
        if (end <= start) continue;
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
            @as(?*anyopaque, null),
        );
        var a: c.GtkTextIter = undefined;
        var b: c.GtkTextIter = undefined;
        c.gtk_text_buffer_get_iter_at_offset(buffer, &a, start);
        c.gtk_text_buffer_get_iter_at_offset(buffer, &b, end);
        c.gtk_text_buffer_apply_tag(buffer, tag, &a, &b);
    }
}

fn onInsertText(buffer: *c.GtkTextBuffer, location: *c.GtkTextIter, text: [*c]const u8, len: c_int, _: ?*anyopaque) callconv(.c) void {
    const inserted: c_int = @intCast(c.g_utf8_strlen(text, len));
    const end = c.gtk_text_iter_get_offset(location);
    const start = end - inserted;
    // The character before, else the one after
    var from: c.GtkTextIter = undefined;
    c.gtk_text_buffer_get_iter_at_offset(buffer, &from, if (start > 0) start - 1 else end);
    const tags = c.gtk_text_iter_get_tags(&from);
    defer c.g_slist_free(tags);
    var a: c.GtkTextIter = undefined;
    var b: c.GtkTextIter = undefined;
    c.gtk_text_buffer_get_iter_at_offset(buffer, &a, start);
    c.gtk_text_buffer_get_iter_at_offset(buffer, &b, end);
    c.gtk_text_buffer_remove_all_tags(buffer, &a, &b);
    var node = tags;
    while (node) |n| : (node = n.*.next) {
        c.gtk_text_buffer_apply_tag(buffer, @ptrCast(@alignCast(n.*.data)), &a, &b);
    }
    // Tagging invalidates iterators; later handlers expect it at the inserted text's end
    c.gtk_text_buffer_get_iter_at_offset(buffer, location, end);
}

/// Show the runs' fonts and sizes, or not
fn setRunsOn(self: *InlineText, on: bool) void {
    if (self.runs_on == on) return;
    self.runs_on = on;
    self.cached_size = null;
    const view = self.view orelse return;
    const table = c.gtk_text_buffer_get_tag_table(c.gtk_text_view_get_buffer(ui.cast(*c.GtkTextView, view)));
    c.gtk_text_tag_table_foreach(table, &setTagOn, @constCast(&on));
}

fn setTagOn(tag: ?*c.GtkTextTag, data: ?*anyopaque) callconv(.c) void {
    const on: c.gboolean = @intFromBool(@as(*const bool, @ptrCast(data.?)).*);
    c.g_object_set(tag, "family-set", on, "weight-set", on, "style-set", on, "scale-set", on, "font-features-set", on, @as(?*anyopaque, null));
}

/// Place the text's top-left at widget (x, y), rotated clockwise by `rotation_deg` with the page
pub fn allocate(self: *InlineText, x: f64, y: f64, font_px: f64, rotation_deg: i32) void {
    const view = self.view orelse return;
    if (font_px <= 0.0) return self.hide();
    c.gtk_widget_set_child_visible(view, 1);
    if (@abs(font_px - self.font_px) > 0.001) self.applyStyle(font_px);

    const size = self.textSize();
    // Room for the caret, and a visible box while empty
    const width: c_int = @intFromFloat(@ceil(if (self.wrapPx()) |wp| wp.width else @max(size.w + 2.0, font_px * 0.5)));
    const height: c_int = @intFromFloat(@ceil(size.h));
    // Shift the view so its first baseline lands where MuPDF's will
    const baseline_shift: f32 = @floatCast(font_px * BASELINE_EM - self.ascent_px);
    var t = c.gsk_transform_translate(null, &c.graphene_point_t{ .x = @floatCast(x), .y = @floatCast(y) });
    t = c.gsk_transform_rotate(t, @floatFromInt(rotation_deg));
    t = c.gsk_transform_translate(t, &c.graphene_point_t{ .x = 0.0, .y = baseline_shift });
    c.gtk_widget_allocate(view, width, height, -1, t);
}

pub fn hide(self: *InlineText) void {
    if (self.view) |view| c.gtk_widget_set_child_visible(view, 0);
}

/// Whether widget point (x, y) is on the editor, with a small margin
pub fn contains(self: *const InlineText, x: f64, y: f64) bool {
    const view = self.view orelse return false;
    const canvas = self.canvas orelse return false;
    if (c.gtk_widget_get_child_visible(view) == 0) return false;
    var b: c.graphene_rect_t = undefined;
    if (c.gtk_widget_compute_bounds(view, canvas, &b) == 0) return false;
    const m = 4.0;
    return x >= b.origin.x - m and x <= b.origin.x + b.size.width + m and
        y >= b.origin.y - m and y <= b.origin.y + b.size.height + m;
}

/// Close the editor and return its text; null if not open or out of memory
pub fn finish(self: *InlineText, allocator: Allocator) ?Committed {
    const view = self.view orelse return null;
    const buf = c.gtk_text_view_get_buffer(ui.cast(*c.GtkTextView, view));
    var start: c.GtkTextIter = undefined;
    var end: c.GtkTextIter = undefined;
    c.gtk_text_buffer_get_bounds(buf, &start, &end);
    const raw = c.gtk_text_buffer_get_text(buf, &start, &end, 0);
    defer c.g_free(raw);

    // CSS px back to page points
    const pt_per_px: f32 = if (self.font_px > 0.0) self.target.font_size / @as(f32, @floatCast(self.font_px)) else 1.0;
    const size = self.textSize();
    const width_pt = @as(f32, @floatCast(size.w)) * pt_per_px;
    const height_pt = @as(f32, @floatCast(size.h)) * pt_per_px;
    const target = self.target;
    const modified = c.gtk_text_buffer_get_modified(buf) != 0;
    self.cancel(true);

    return .{
        .target = target,
        .text = allocator.dupeSentinel(u8, std.mem.span(raw), 0) catch return null,
        .modified = modified,
        .width_pt = width_pt,
        .height_pt = height_pt,
    };
}

/// Pass `detach` false when the canvas is being destroyed
pub fn cancel(self: *InlineText, detach: bool) void {
    const view = self.view orelse return;
    if (self.run_family) |f| c.g_free(f);
    if (self.css) |css| {
        // The view is ours until `unrefLater`; the canvas may be freed already
        c.gtk_style_context_remove_provider_for_display(c.gtk_widget_get_display(view), ui.cast(*c.GtkStyleProvider, css));
        c.g_object_unref(css);
    }
    if (detach) if (self.canvas) |canvas| {
        if (c.gtk_widget_has_focus(view) != 0) _ = c.gtk_widget_grab_focus(canvas);
        Canvas.setOverlay(canvas, null, null, null);
    };
    // May run inside the view's own key handler, so release it later
    ui.unrefLater(view);
    self.* = .{ .canvas = self.canvas };
}

fn applyStyle(self: *InlineText, font_px: f64) void {
    const view = self.view orelse return;
    const css = self.css orelse return;
    self.font_px = font_px;
    self.cached_size = null;

    var buf: [512]u8 = undefined;
    const rule = std.fmt.bufPrintSentinel(&buf,
        \\textview.tpz-inline-{0x}, textview.tpz-inline-{0x} > text {{
        \\  color: rgb({1d},{2d},{3d}); caret-color: rgb({1d},{2d},{3d});
        \\  font-family: {4s}; font-size: {5d:.3}px;
        \\  font-weight: {6s}; font-style: {7s};
        \\}}
    , .{
        @intFromPtr(self),
        self.rgb[0],
        self.rgb[1],
        self.rgb[2],
        self.family,
        font_px,
        if (self.bold) "bold" else "normal",
        if (self.italic) "italic" else "normal",
    }, 0) catch return;
    c.gtk_css_provider_load_from_string(css, rule.ptr);

    // Pad lines to MuPDF's line height, or the paragraph's, and note the first baseline
    const tv = ui.cast(*c.GtkTextView, view);
    const wrap = self.wrapPx();
    const desc = self.fontDescription();
    defer c.pango_font_description_free(desc);
    const metrics = c.pango_context_get_metrics(c.gtk_widget_get_pango_context(view), desc, null);
    defer c.pango_font_metrics_unref(metrics);
    const ascent = @as(f64, @floatFromInt(c.pango_font_metrics_get_ascent(metrics))) / c.PANGO_SCALE;
    const descent = @as(f64, @floatFromInt(c.pango_font_metrics_get_descent(metrics))) / c.PANGO_SCALE;
    const line_height = if (wrap) |wp| wp.line else font_px * LINE_HEIGHT_EM;
    const gap: c_int = @intFromFloat(@round(@max(0.0, line_height - (ascent + descent))));
    c.gtk_text_view_set_pixels_below_lines(tv, gap);
    c.gtk_text_view_set_pixels_inside_wrap(tv, gap);
    c.gtk_text_view_set_indent(tv, if (wrap) |wp| @intFromFloat(@round(wp.indent)) else 0);
    self.ascent_px = ascent;
    self.line_px = ascent + descent + @as(f64, @floatFromInt(gap));
}

/// A paragraph's wrapping in CSS px: its width, first-line indent and line height; null
/// for a line, or before the style is built
fn wrapPx(self: *const InlineText) ?struct { width: f64, indent: f64, line: f64 } {
    const r = self.target.replaces orelse return null;
    const w = r.wrap orelse return null;
    if (self.font_px <= 0.0 or self.target.font_size <= 0.0) return null;
    const px_per_pt = self.font_px / self.target.font_size;
    const indented = w.alignment == .left or w.alignment == .justify;
    return .{
        .width = (w.right - w.left) * px_per_pt,
        .indent = if (indented) (r.origin.x - w.left) * px_per_pt else 0.0,
        // Its spacing in ems, so a new size scales it as the page will
        .line = w.pitch / r.size * self.font_px,
    };
}

fn fontDescription(self: *const InlineText) ?*c.PangoFontDescription {
    const desc = c.pango_font_description_new();
    c.pango_font_description_set_family(desc, self.family.ptr);
    c.pango_font_description_set_absolute_size(desc, self.font_px * c.PANGO_SCALE);
    if (self.bold) c.pango_font_description_set_weight(desc, c.PANGO_WEIGHT_BOLD);
    if (self.italic) c.pango_font_description_set_style(desc, c.PANGO_STYLE_ITALIC);
    return desc;
}

/// Typed text size in CSS px: widest line, and line count at MuPDF's spacing
fn textSize(self: *InlineText) Size {
    const view = self.view orelse return .{ .w = 0.0, .h = 0.0 };
    if (self.font_px <= 0.0) return .{ .w = 0.0, .h = 0.0 };
    if (self.cached_size) |size| return size;
    const buf = c.gtk_text_view_get_buffer(ui.cast(*c.GtkTextView, view));
    var start: c.GtkTextIter = undefined;
    var end: c.GtkTextIter = undefined;
    c.gtk_text_buffer_get_bounds(buf, &start, &end);
    const text = c.gtk_text_buffer_get_text(buf, &start, &end, 0);
    defer c.g_free(text);

    const pl = c.pango_layout_new(c.gtk_widget_get_pango_context(view));
    defer c.g_object_unref(pl);
    const desc = self.fontDescription();
    defer c.pango_font_description_free(desc);
    c.pango_layout_set_font_description(pl, desc);
    c.pango_layout_set_text(pl, text, -1);
    if (self.wrapPx()) |wp| {
        c.pango_layout_set_width(pl, @intFromFloat(wp.width * c.PANGO_SCALE));
        c.pango_layout_set_wrap(pl, c.PANGO_WRAP_WORD);
        c.pango_layout_set_indent(pl, @intFromFloat(wp.indent * c.PANGO_SCALE));
    }
    if (self.runs_on) {
        const attrs = runAttributes(buf);
        defer c.pango_attr_list_unref(attrs);
        c.pango_layout_set_attributes(pl, attrs);
    }
    var w: c_int = 0;
    var h: c_int = 0;
    c.pango_layout_get_pixel_size(pl, &w, &h);
    const lines: f64 = @floatFromInt(@max(1, c.pango_layout_get_line_count(pl)));
    const size: Size = .{ .w = @floatFromInt(w), .h = lines * self.line_px };
    self.cached_size = size;
    return size;
}

/// The runs' tags as Pango attributes, over the buffer's whole text
fn runAttributes(buf: *c.GtkTextBuffer) ?*c.PangoAttrList {
    const attrs = c.pango_attr_list_new();
    var it: c.GtkTextIter = undefined;
    c.gtk_text_buffer_get_start_iter(buf, &it);
    var byte: c_uint = 0;
    while (c.gtk_text_iter_is_end(&it) == 0) {
        var next = it;
        _ = c.gtk_text_iter_forward_to_tag_toggle(&next, null);
        const seg = c.gtk_text_iter_get_text(&it, &next);
        const len: c_uint = @intCast(std.mem.len(seg));
        c.g_free(seg);
        const tags = c.gtk_text_iter_get_tags(&it);
        defer c.g_slist_free(tags);
        var node = tags;
        while (node) |n| : (node = n.*.next) {
            var desc: ?*c.PangoFontDescription = null;
            var scale: f64 = 1.0;
            var features: [*c]u8 = null;
            c.g_object_get(n.*.data, "font-desc", &desc, "scale", &scale, "font-features", &features, @as(?*anyopaque, null));
            if (features) |f| {
                defer c.g_free(f);
                const a: *c.PangoAttribute = c.pango_attr_font_features_new(f);
                a.start_index = byte;
                a.end_index = byte + len;
                c.pango_attr_list_insert(attrs, a);
            }
            if (desc) |d| {
                defer c.pango_font_description_free(d);
                const a: *c.PangoAttribute = c.pango_attr_font_desc_new(d);
                a.start_index = byte;
                a.end_index = byte + len;
                c.pango_attr_list_insert(attrs, a);
            }
            const s: *c.PangoAttribute = c.pango_attr_scale_new(scale);
            s.start_index = byte;
            s.end_index = byte + len;
            c.pango_attr_list_insert(attrs, s);
        }
        byte += len;
        it = next;
    }
    return attrs;
}

fn onBufferChanged(_: *c.GtkTextBuffer, userdata: ?*anyopaque) callconv(.c) void {
    const self: *InlineText = ui.cast(*InlineText, userdata orelse return);
    self.cached_size = null;
    if (self.canvas) |canvas| Canvas.queueDraw(canvas);
}

fn onKeyPressed(
    _: *c.GtkEventControllerKey,
    keyval: c.guint,
    _: c.guint,
    state: c.GdkModifierType,
    userdata: ?*anyopaque,
) callconv(.c) c.gboolean {
    const self: *InlineText = ui.cast(*InlineText, userdata orelse return 0);
    const enter = keyval == c.GDK_KEY_Return or keyval == c.GDK_KEY_KP_Enter;
    if (keyval == c.GDK_KEY_Escape or (enter and (state & c.GDK_CONTROL_MASK) != 0)) {
        if (self.on_finish) |f| f(self.owner);
        return 1;
    }
    return 0;
}

fn toByte(v: f32) u8 {
    return @intFromFloat(@round(std.math.clamp(v, 0.0, 1.0) * 255.0));
}
