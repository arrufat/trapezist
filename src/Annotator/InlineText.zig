//! On-page text editor: a transparent GtkTextView over the canvas, laid out to match the
//! FreeText annotation MuPDF will draw
const std = @import("std");
const Allocator = std.mem.Allocator;
const c = @import("c");
const ui = @import("../ui.zig");
const Canvas = @import("../Canvas.zig");
const Document = @import("../Document.zig");
const keymap = @import("../keymap.zig");
const geometry = @import("../geometry.zig");
const RectPt = geometry.RectPt;
const InlineText = @This();

/// MuPDF puts FreeText's first baseline 0.8 em below the rectangle top, lines 1.2 em apart
pub const BASELINE_EM = 0.8;
const LINE_HEIGHT_EM = 1.2;

pub const Target = struct {
    page_index: usize,
    x_pt: f32,
    y_pt: f32,
    /// PDF base-14 short name (Helv, TiBo, CoOb...), NUL-terminated
    font_name: [16]u8,
    font_size: f32,
    color: [3]f32,
    /// FreeText annotation being edited, or 0 for a new one
    obj_num: i32 = 0,
    /// Page line being retyped: covered while editing; text overlapping `band` is removed on commit
    replaces: ?struct { bbox: RectPt, band: RectPt } = null,

    pub fn fontName(t: *const Target) [:0]const u8 {
        const len = std.mem.findScalar(u8, &t.font_name, 0) orelse 0;
        return t.font_name[0..len :0];
    }
};

/// Rectangle for text of `width_pt` x `height_pt` at (x_pt, y_pt), with slack and even past
/// the page edge: MuPDF wraps lines that don't fit, and the editor never wraps
fn textRect(x_pt: f32, y_pt: f32, width_pt: f32, height_pt: f32, font_size: f32) RectPt {
    const h = @max(height_pt, font_size * LINE_HEIGHT_EM);
    return .{
        .x0 = x_pt,
        .y0 = y_pt,
        .x1 = x_pt + width_pt + font_size * 0.5,
        .y1 = y_pt + h + font_size * 0.2,
    };
}

/// Rectangle committing `text` from the editor would give; measured by MuPDF in the font
/// it draws with, so the two agree
pub fn fitTextRect(
    doc: *Document,
    text: []const u8,
    x_pt: f32,
    y_pt: f32,
    font_name: [:0]const u8,
    font_size: f32,
) RectPt {
    const size = doc.freeTextSize(text, font_name);
    const lines: f32 = @floatFromInt(size.lines);
    return textRect(x_pt, y_pt, size.width_em * font_size, lines * font_size * LINE_HEIGHT_EM, font_size);
}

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
        return textRect(t.x_pt, t.y_pt, self.width_pt, self.height_pt, t.font_size);
    }

    pub fn isBlank(self: Committed) bool {
        return std.mem.trim(u8, self.text, " \t\r\n").len == 0;
    }
};

/// Installed families metric-compatible with the font MuPDF draws `name` in. MuPDF knows
/// only Helv, TiRo and Cour; any other name (bold and italic included) draws as Helvetica.
fn familyForBase14(name: []const u8) [:0]const u8 {
    return switch (Document.FreeTextFont.of(name)) {
        .sans => "Liberation Sans, Arimo, Nimbus Sans, Helvetica, Arial, sans-serif",
        .serif => "Liberation Serif, Tinos, Nimbus Roman, Times New Roman, serif",
        .mono => "Liberation Mono, Cousine, Nimbus Mono PS, Courier New, monospace",
    };
}

canvas: ?*c.GtkWidget = null,
/// GtkTextView while editing; owned reference
view: ?*c.GtkWidget = null,
css: ?*c.GtkCssProvider = null,
target: Target = undefined,
family: [:0]const u8 = undefined,
rgb: [3]u8 = .{ 0, 0, 0 },
/// Font size the CSS was built for, its ascent, and line spacing (CSS px)
font_px: f64 = 0.0,
ascent_px: f64 = 0.0,
line_px: f64 = 0.0,
on_finish: ?*const fn (?*anyopaque) void = null,
owner: ?*anyopaque = null,

pub fn isActive(self: *const InlineText) bool {
    return self.view != null;
}

pub fn grabFocus(self: *InlineText) void {
    if (self.view) |view| _ = c.gtk_widget_grab_focus(view);
}

/// Restyle the text, shown in `display_rgb`; counts as a modification
pub fn setStyle(self: *InlineText, font_name: [16]u8, font_size: f32, color: [3]f32, display_rgb: [3]f32) void {
    const view = self.view orelse return;
    self.target.font_name = font_name;
    self.target.font_size = font_size;
    self.target.color = color;
    const name_len = std.mem.findScalar(u8, &font_name, 0) orelse font_name.len;
    self.family = familyForBase14(font_name[0..name_len]);
    self.rgb = .{ toByte(display_rgb[0]), toByte(display_rgb[1]), toByte(display_rgb[2]) };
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
    c.gtk_text_view_set_wrap_mode(tv, c.GTK_WRAP_NONE);
    c.gtk_text_view_set_left_margin(tv, 0);
    c.gtk_text_view_set_right_margin(tv, 0);
    c.gtk_text_view_set_top_margin(tv, 0);
    c.gtk_text_view_set_bottom_margin(tv, 0);

    const buffer = c.gtk_text_view_get_buffer(tv);
    c.gtk_text_buffer_set_text(buffer, initial_text.ptr, @intCast(initial_text.len));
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

    const name_len = std.mem.findScalar(u8, &target.font_name, 0) orelse target.font_name.len;
    self.* = .{
        .canvas = canvas,
        .view = view,
        .css = css,
        .target = target,
        .family = familyForBase14(target.font_name[0..name_len]),
        .rgb = .{ toByte(display_rgb[0]), toByte(display_rgb[1]), toByte(display_rgb[2]) },
        .on_finish = on_finish,
        .owner = owner,
    };

    Canvas.setOverlay(canvas, view, place, owner);
    _ = c.gtk_widget_grab_focus(view);
}

/// Place the text's top-left at widget (x, y), rotated clockwise by `rotation_deg` with the page
pub fn allocate(self: *InlineText, x: f64, y: f64, font_px: f64, rotation_deg: i32) void {
    const view = self.view orelse return;
    if (font_px <= 0.0) return self.hide();
    c.gtk_widget_set_child_visible(view, 1);
    if (@abs(font_px - self.font_px) > 0.001) self.applyStyle(font_px);

    const size = self.textSize();
    // Room for the caret, and a visible box while empty
    const width: c_int = @intFromFloat(@ceil(@max(size.w + 2.0, font_px * 0.5)));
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
    if (self.css) |css| {
        c.gtk_style_context_remove_provider_for_display(c.gdk_display_get_default(), ui.cast(*c.GtkStyleProvider, css));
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

    var buf: [512]u8 = undefined;
    const rule = std.fmt.bufPrintSentinel(&buf,
        \\textview.tpz-inline-text, textview.tpz-inline-text > text {{
        \\  background: none; color: rgb({0d},{1d},{2d}); caret-color: rgb({0d},{1d},{2d});
        \\  font-family: {3s}; font-size: {4d:.3}px;
        \\}}
        \\textview.tpz-inline-text {{ outline: 1px dashed alpha(@accent_color, 0.8); outline-offset: 3px; }}
    , .{
        self.rgb[0],
        self.rgb[1],
        self.rgb[2],
        self.family,
        font_px,
    }, 0) catch return;
    c.gtk_css_provider_load_from_string(css, rule.ptr);

    // Pad lines to MuPDF's line height, and note the first baseline
    const desc = self.fontDescription();
    defer c.pango_font_description_free(desc);
    const metrics = c.pango_context_get_metrics(c.gtk_widget_get_pango_context(view), desc, null);
    defer c.pango_font_metrics_unref(metrics);
    const ascent = @as(f64, @floatFromInt(c.pango_font_metrics_get_ascent(metrics))) / c.PANGO_SCALE;
    const descent = @as(f64, @floatFromInt(c.pango_font_metrics_get_descent(metrics))) / c.PANGO_SCALE;
    const gap: c_int = @intFromFloat(@round(@max(0.0, font_px * LINE_HEIGHT_EM - (ascent + descent))));
    c.gtk_text_view_set_pixels_below_lines(ui.cast(*c.GtkTextView, view), gap);
    self.ascent_px = ascent;
    self.line_px = ascent + descent + @as(f64, @floatFromInt(gap));
}

fn fontDescription(self: *const InlineText) ?*c.PangoFontDescription {
    const desc = c.pango_font_description_new();
    c.pango_font_description_set_family(desc, self.family.ptr);
    c.pango_font_description_set_absolute_size(desc, self.font_px * c.PANGO_SCALE);
    return desc;
}

/// Typed text size in CSS px: widest line, and line count at MuPDF's spacing
fn textSize(self: *const InlineText) struct { w: f64, h: f64 } {
    const view = self.view orelse return .{ .w = 0.0, .h = 0.0 };
    if (self.font_px <= 0.0) return .{ .w = 0.0, .h = 0.0 };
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
    var w: c_int = 0;
    var h: c_int = 0;
    c.pango_layout_get_pixel_size(pl, &w, &h);
    const lines: f64 = @floatFromInt(@max(1, c.pango_layout_get_line_count(pl)));
    return .{ .w = @floatFromInt(w), .h = lines * self.line_px };
}

fn onBufferChanged(_: *c.GtkTextBuffer, userdata: ?*anyopaque) callconv(.c) void {
    const self: *InlineText = ui.cast(*InlineText, userdata orelse return);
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
    const enter = keyval == keymap.Key.Return or keyval == c.GDK_KEY_KP_Enter;
    if (keyval == keymap.Key.Escape or (enter and (state & keymap.Mod.CONTROL) != 0)) {
        if (self.on_finish) |f| f(self.owner);
        return 1;
    }
    return 0;
}

fn toByte(v: f32) u8 {
    return @intFromFloat(@round(std.math.clamp(v, 0.0, 1.0) * 255.0));
}
