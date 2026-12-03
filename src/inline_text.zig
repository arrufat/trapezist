//! Text typed directly on the page: a transparent GtkTextView laid over the canvas, styled
//! and positioned so it matches the FreeText annotation MuPDF draws once it is committed.
const std = @import("std");
const Allocator = std.mem.Allocator;
const c = @import("c");
const ui = @import("gtk_util.zig");
const keymap = @import("keymap.zig");
const layout = @import("layout.zig");
const RectPt = layout.RectPt;

/// MuPDF draws FreeText with the first baseline 0.8 em below the top of the annotation
/// rectangle and 1.2 em between baselines, starting at its left edge.
const BASELINE_EM = 0.8;
const LINE_HEIGHT_EM = 1.2;

/// Where and how the text goes on the page.
pub const Target = struct {
    page_index: usize,
    x_pt: f32,
    y_pt: f32,
    /// PDF base-14 short name (Helv, TiBo, CoOb...), NUL-terminated
    font_name: [16]u8,
    font_size: f32,
    color: [3]f32,
    /// The FreeText annotation being edited, or 0 for a new one
    obj_num: i32 = 0,
};

/// Annotation rectangle holding text of `width_pt` x `height_pt` at (x_pt, y_pt), kept
/// inside a page of `page_size`. A little slack keeps MuPDF from wrapping lines the editor
/// showed on one line.
fn textRect(x_pt: f32, y_pt: f32, width_pt: f32, height_pt: f32, font_size: f32, page_size: layout.PageSizePt) RectPt {
    const h = @max(height_pt, font_size * LINE_HEIGHT_EM);
    return .{
        .x0 = x_pt,
        .y0 = y_pt,
        .x1 = @min(page_size.width, x_pt + width_pt + font_size * 0.5),
        .y1 = @min(page_size.height, y_pt + h + font_size * 0.2),
    };
}

/// The rectangle for FreeText `text` with its top-left corner at (x_pt, y_pt), drawn in
/// standard font `font_name` at `font_size`: what committing it from the editor would give.
/// `widget` supplies the Pango context to measure with.
pub fn fitTextRect(
    widget: *c.GtkWidget,
    text: [:0]const u8,
    x_pt: f32,
    y_pt: f32,
    font_name: []const u8,
    font_size: f32,
    page_size: layout.PageSizePt,
) RectPt {
    // Measure at 10x so hinting and rounding at small sizes do not skew the width
    const scale = 10.0;
    const pl = c.gtk_widget_create_pango_layout(widget, text.ptr);
    defer c.g_object_unref(pl);
    const desc = c.pango_font_description_new();
    defer c.pango_font_description_free(desc);
    c.pango_font_description_set_family(desc, familyForBase14(font_name).ptr);
    c.pango_font_description_set_absolute_size(desc, @as(f64, font_size) * scale * c.PANGO_SCALE);
    c.pango_layout_set_font_description(pl, desc);
    var w: c_int = 0;
    var h: c_int = 0;
    c.pango_layout_get_size(pl, &w, &h);
    const width_pt: f32 = @floatCast(@as(f64, @floatFromInt(w)) / c.PANGO_SCALE / scale);
    const lines: f32 = @floatFromInt(@max(1, c.pango_layout_get_line_count(pl)));
    return textRect(x_pt, y_pt, width_pt, lines * font_size * LINE_HEIGHT_EM, font_size, page_size);
}

pub const Committed = struct {
    target: Target,
    /// Allocated with the allocator given to `finish`
    text: [:0]u8,
    /// Whether the text differs from what the editor started with
    modified: bool,
    /// Size of the typed text, in page points
    width_pt: f32,
    height_pt: f32,

    pub fn annotRect(self: Committed, page_size: layout.PageSizePt) RectPt {
        const t = self.target;
        return textRect(t.x_pt, t.y_pt, self.width_pt, self.height_pt, t.font_size, page_size);
    }

    pub fn isBlank(self: Committed) bool {
        return std.mem.trim(u8, self.text, " \t\r\n").len == 0;
    }
};

/// An installed family metric-compatible with the standard font MuPDF draws an annotation
/// named `name` in its default appearance with. MuPDF knows only Helv, TiRo and Cour, and
/// draws any other name (bold and italic variants included) in Helvetica.
fn familyForBase14(name: []const u8) [:0]const u8 {
    if (std.mem.eql(u8, name, "TiRo")) return "Liberation Serif, Tinos, Nimbus Roman, Times New Roman, serif";
    if (std.mem.eql(u8, name, "Cour")) return "Liberation Mono, Cousine, Nimbus Mono PS, Courier New, monospace";
    return "Liberation Sans, Arimo, Nimbus Sans, Helvetica, Arial, sans-serif";
}

pub const InlineTextEditor = struct {
    canvas: ?*c.GtkWidget = null,
    /// The GtkTextView while editing; we hold a reference to it
    view: ?*c.GtkWidget = null,
    css: ?*c.GtkCssProvider = null,
    target: Target = undefined,
    family: [:0]const u8 = undefined,
    rgb: [3]u8 = .{ 0, 0, 0 },
    /// Font size the CSS was built for, that font's ascent, and the distance between
    /// lines (CSS px)
    font_px: f64 = 0.0,
    ascent_px: f64 = 0.0,
    line_px: f64 = 0.0,
    on_finish: ?*const fn (?*anyopaque) void = null,
    owner: ?*anyopaque = null,

    pub fn isActive(self: *const InlineTextEditor) bool {
        return self.view != null;
    }

    pub fn grabFocus(self: *InlineTextEditor) void {
        if (self.view) |view| _ = c.gtk_widget_grab_focus(view);
    }

    /// Switch the text being edited to another font, size or colour (shown in
    /// `display_rgb`). The change counts as an edit when it is committed.
    pub fn setStyle(self: *InlineTextEditor, font_name: [16]u8, font_size: f32, color: [3]f32, display_rgb: [3]f32) void {
        const view = self.view orelse return;
        self.target.font_name = font_name;
        self.target.font_size = font_size;
        self.target.color = color;
        const name_len = std.mem.indexOfScalar(u8, &font_name, 0) orelse font_name.len;
        self.family = familyForBase14(font_name[0..name_len]);
        self.rgb = .{ toByte(display_rgb[0]), toByte(display_rgb[1]), toByte(display_rgb[2]) };
        // Rebuild the style at the next placement, which the redraw below triggers
        self.font_px = 0.0;
        c.gtk_text_buffer_set_modified(c.gtk_text_view_get_buffer(ui.cast(*c.GtkTextView, view)), 1);
        if (self.canvas) |canvas| c.tpz_canvas_queue_draw(canvas);
    }

    /// Show an editor holding `initial_text` for `target`, drawn in `display_rgb`. The
    /// canvas calls `place` on every allocation, scroll and redraw, which must answer with
    /// `allocate` or `hide`. Esc and Ctrl+Enter call `on_finish(owner)`.
    pub fn begin(
        self: *InlineTextEditor,
        canvas: *c.GtkWidget,
        target: Target,
        initial_text: []const u8,
        display_rgb: [3]f32,
        place: c.TpzOverlayPlaceFn,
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

        const keys = c.gtk_event_controller_key_new().?;
        c.gtk_event_controller_set_propagation_phase(keys, c.GTK_PHASE_CAPTURE);
        ui.connect(keys, "key-pressed", &onKeyPressed, self);
        c.gtk_widget_add_controller(view, keys);
        // The view does not ask for more room as it fills up: re-place it on every edit
        ui.connect(buffer, "changed", &onBufferChanged, self);

        const css = c.gtk_css_provider_new().?;
        c.gtk_style_context_add_provider_for_display(
            c.gtk_widget_get_display(canvas),
            ui.cast(*c.GtkStyleProvider, css),
            c.GTK_STYLE_PROVIDER_PRIORITY_APPLICATION,
        );

        const name_len = std.mem.indexOfScalar(u8, &target.font_name, 0) orelse target.font_name.len;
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

        c.tpz_canvas_set_overlay(canvas, view, place, owner);
        _ = c.gtk_widget_grab_focus(view);
    }

    /// Put the text's top-left corner at widget position (x, y), with the font at `font_px`
    /// and the text turned clockwise by `rotation_deg` along with the page.
    pub fn allocate(self: *InlineTextEditor, x: f64, y: f64, font_px: f64, rotation_deg: i32) void {
        const view = self.view orelse return;
        if (font_px <= 0.0) return self.hide();
        c.gtk_widget_set_child_visible(view, 1);
        if (@abs(font_px - self.font_px) > 0.001) self.applyStyle(font_px);

        const size = self.textSize();
        // Room for the caret, and a visible box while empty
        const width: c_int = @intFromFloat(@ceil(@max(size.w + 2.0, font_px * 0.5)));
        const height: c_int = @intFromFloat(@ceil(size.h));
        // Lines are drawn from the top of the view, so shift it up or down to put the first
        // baseline where MuPDF will
        const baseline_shift: f32 = @floatCast(font_px * BASELINE_EM - self.ascent_px);
        var t = c.gsk_transform_translate(null, &c.graphene_point_t{ .x = @floatCast(x), .y = @floatCast(y) });
        t = c.gsk_transform_rotate(t, @floatFromInt(rotation_deg));
        t = c.gsk_transform_translate(t, &c.graphene_point_t{ .x = 0.0, .y = baseline_shift });
        c.gtk_widget_allocate(view, width, height, -1, t);
    }

    pub fn hide(self: *InlineTextEditor) void {
        if (self.view) |view| c.gtk_widget_set_child_visible(view, 0);
    }

    /// Whether widget point (x, y) is on the editor, with a small margin.
    pub fn contains(self: *const InlineTextEditor, x: f64, y: f64) bool {
        const view = self.view orelse return false;
        const canvas = self.canvas orelse return false;
        if (c.gtk_widget_get_child_visible(view) == 0) return false;
        var b: c.graphene_rect_t = undefined;
        if (c.gtk_widget_compute_bounds(view, canvas, &b) == 0) return false;
        const m = 4.0;
        return x >= b.origin.x - m and x <= b.origin.x + b.size.width + m and
            y >= b.origin.y - m and y <= b.origin.y + b.size.height + m;
    }

    /// Close the editor and return its text (null if it was not open, or out of memory).
    pub fn finish(self: *InlineTextEditor, allocator: Allocator) ?Committed {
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

    /// Drop the editor and its text. Pass `detach` false when the canvas is being destroyed.
    pub fn cancel(self: *InlineTextEditor, detach: bool) void {
        const view = self.view orelse return;
        if (self.css) |css| {
            c.gtk_style_context_remove_provider_for_display(c.gdk_display_get_default(), ui.cast(*c.GtkStyleProvider, css));
            c.g_object_unref(css);
        }
        if (detach) if (self.canvas) |canvas| {
            if (c.gtk_widget_has_focus(view) != 0) _ = c.gtk_widget_grab_focus(canvas);
            c.tpz_canvas_set_overlay(canvas, null, null, null);
        };
        // This can run inside the view's own key handler: release it once that returns
        _ = c.g_idle_add_once(&unrefIdle, view);
        self.* = .{ .canvas = self.canvas };
    }

    fn applyStyle(self: *InlineTextEditor, font_px: f64) void {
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

        // Pad each line out to MuPDF's line height, and note where the first baseline falls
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

    /// The editor's font at the current size
    fn fontDescription(self: *const InlineTextEditor) ?*c.PangoFontDescription {
        const desc = c.pango_font_description_new();
        c.pango_font_description_set_family(desc, self.family.ptr);
        c.pango_font_description_set_absolute_size(desc, self.font_px * c.PANGO_SCALE);
        return desc;
    }

    /// Size of the typed text in CSS px: its widest line, and its lines at MuPDF's spacing.
    fn textSize(self: *const InlineTextEditor) struct { w: f64, h: f64 } {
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
        const self: *InlineTextEditor = ui.cast(*InlineTextEditor, userdata orelse return);
        if (self.canvas) |canvas| c.tpz_canvas_queue_draw(canvas);
    }

    fn onKeyPressed(
        _: *c.GtkEventControllerKey,
        keyval: c.guint,
        _: c.guint,
        state: c.GdkModifierType,
        userdata: ?*anyopaque,
    ) callconv(.c) c.gboolean {
        const self: *InlineTextEditor = ui.cast(*InlineTextEditor, userdata orelse return 0);
        const enter = keyval == keymap.Key.Return or keyval == c.GDK_KEY_KP_Enter;
        if (keyval == keymap.Key.Escape or (enter and (state & keymap.Mod.CONTROL) != 0)) {
            if (self.on_finish) |f| f(self.owner);
            return 1;
        }
        return 0;
    }

    fn unrefIdle(data: ?*anyopaque) callconv(.c) void {
        c.g_object_unref(data);
    }
};

fn toByte(v: f32) u8 {
    return @intFromFloat(@round(std.math.clamp(v, 0.0, 1.0) * 255.0));
}
