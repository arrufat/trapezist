//! Transparent on-page `GtkTextView` editor for FreeText annotations and rich page-text retyping.
const std = @import("std");
const Allocator = std.mem.Allocator;
const c = @import("c");
const ui = @import("../ui.zig");
const fonts = @import("../fonts.zig");
const Canvas = @import("../Canvas.zig");
const Document = @import("core").Document;
const geometry = @import("core").geometry;
const RectPt = geometry.RectPt;
const lists = Document.lists;
pub const history = @import("InlineText/history.zig");
pub const RichTags = @import("InlineText/RichTags.zig");
const InlineText = @This();

/// MuPDF places FreeText's first baseline 0.8 em below the rect top, with lines 1.2 em apart.
pub const BASELINE_EM = 0.8;
const LINE_HEIGHT_EM = Document.FREE_TEXT_LINE_EM;

const Alignment = Document.Wrap.Alignment;
const gpa = std.heap.c_allocator;

pub const Run = RichTags.Run;
pub const Decoration = RichTags.Decoration;
pub const CharLook = RichTags.CharLook;
const Kind = RichTags.Kind;
const Change = RichTags.Change;

pub const Target = struct {
    page_index: usize,
    x_pt: f32,
    y_pt: f32,
    font: Document.FreeTextFont,
    font_size: f32,
    color: [3]f32,
    /// Existing FreeText annotation object number, or 0 for a new annotation.
    obj_num: i32 = 0,
    /// Page text being retyped; text overlapping `band` is replaced on commit.
    replaces: ?Replaced = null,
};

/// Original page line/paragraph geometry and style prior to retyping.
pub const Replaced = struct {
    bbox: RectPt,
    band: RectPt,
    origin: geometry.PointPt,
    size: f32,
    shown_size: f32,
    family: Document.FreeTextFont,
    color: [3]f32,
    wrap: ?Document.Wrap = null,
    recognized: bool = false,
    spacing: f32 = Document.RETYPED_LINE_EM,

    fn left(self: Replaced) f32 {
        return if (self.wrap) |w| w.left else self.origin.x;
    }
};

pub const Committed = struct {
    target: Target,
    /// Owned by caller (allocated with the allocator passed to `finish`/`peek`).
    text: [:0]u8,
    modified: bool,
    width_pt: f32,
    height_pt: f32,
    /// Per-character style overrides for rich text, or null if unchanged.
    styles: ?[]Document.CharStyle = null,
    /// Owned named-family strings referenced by `styles`.
    names: [][:0]u8 = &.{},
    alignment: ?Alignment = null,
    spacing: ?f32 = null,

    pub fn deinit(self: Committed, allocator: Allocator) void {
        allocator.free(self.text);
        if (self.styles) |s| allocator.free(s);
        for (self.names) |n| allocator.free(n);
        allocator.free(self.names);
    }

    pub fn annotRect(self: Committed) RectPt {
        const t = self.target;
        return Document.freeTextRect(t.x_pt, t.y_pt, self.width_pt, self.height_pt, t.font_size);
    }

    pub fn retype(self: Committed) Document.Retype {
        const t = self.target;
        const r = t.replaces.?;
        const same_size = t.font_size == r.shown_size;
        const moved = t.x_pt != r.left() or t.y_pt != r.origin.y - r.shown_size * BASELINE_EM;
        const blank = self.isBlank();
        return .{
            .text = if (blank) "" else self.text,
            .origin = if (same_size and !moved) r.origin else .{ .x = t.x_pt, .y = t.y_pt + t.font_size * BASELINE_EM },
            .size = if (same_size) null else t.font_size,
            .rgb = if (std.mem.eql(f32, &t.color, &r.color)) null else t.color,
            .family = if (t.font == r.family) null else t.font,
            .styles = if (blank) null else self.styles,
            .alignment = self.alignment,
            .spacing = self.spacing,
            .wrap = if (moved) null else r.wrap,
            .recognized = r.recognized,
        };
    }

    pub fn isBlank(self: Committed) bool {
        return std.mem.trim(u8, self.text, " \t\r\n").len == 0;
    }
};

/// Effective appearance at the selection or caret.
pub const Look = struct {
    char: CharLook,
    alignment: Alignment = .left,
    spacing: f32 = Document.RETYPED_LINE_EM,
    list: lists.Kind = .none,
};

const pending_kinds = [_]Kind{ .bold, .italic, .underline, .strikethrough, .highlight };

canvas: ?*c.GtkWidget = null,
/// Owned reference to the active `GtkTextView`.
view: ?*c.GtkWidget = null,
css: ?*c.GtkCssProvider = null,
target: Target = undefined,
family: [:0]const u8 = undefined,
rgb: [3]u8 = .{ 0, 0, 0 },
rich: bool = false,
runs: []Run = &.{},
tags: RichTags = .{},
dark_mode: bool = false,
/// Borrowed from `Annotator`; must outlive the active editor.
doc_families: []const fonts.DocFamily = &.{},
alignment: ?Alignment = null,
spacing: ?f32 = null,
/// Saved selection while toolbar focus steals primary selection.
kept: ?[2]c_int = null,
pending_at: c_int = -1,
pending: [pending_kinds.len]?*c.GtkTextTag = @splat(null),
hangs_hash: u64 = 0,
hangs_idle: c.guint = 0,
hangs_tagged: bool = false,
has_hangs: bool = false,
look_idle: c.guint = 0,
steps: history.Stack(State) = .{},
typing: history.Typing = .{},
quiet: bool = false,
in_action: bool = false,
action_stepped: bool = false,
font_px: f64 = 0.0,
ascent_px: f64 = 0.0,
line_px: f64 = 0.0,
cached_size: ?Size = null,
on_finish: ?*const fn (?*anyopaque) void = null,
on_look: ?*const fn (?*anyopaque) void = null,
owner: ?*anyopaque = null,

const Size = struct { w: f64, h: f64 };

const State = struct {
    text: [:0]u8,
    spans: []Span,
    sel: [2]c_int,
    alignment: ?Alignment,
    spacing: ?f32,
    font: Document.FreeTextFont,
    font_size: f32,
    color: [3]f32,
    rgb: [3]u8,
    family: [:0]const u8,
    modified: bool,

    pub fn deinit(self: State, allocator: Allocator) void {
        allocator.free(self.text);
        allocator.free(self.spans);
    }
};

const Span = struct { tag: *c.GtkTextTag, start: c_int, end: c_int };

pub fn isActive(self: *const InlineText) bool {
    return self.view != null;
}

pub fn isModified(self: *const InlineText) bool {
    return self.view != null and c.gtk_text_buffer_get_modified(self.textBuffer()) != 0;
}

pub fn isRich(self: *const InlineText) bool {
    return self.view != null and self.rich;
}

pub fn grabFocus(self: *InlineText) void {
    if (self.view) |view| _ = c.gtk_widget_grab_focus(view);
}

/// Restyle the entire plain/FreeText editor and mark it modified.
pub fn setStyle(self: *InlineText, font: Document.FreeTextFont, font_size: f32, color: [3]f32, display_rgb: [3]f32) void {
    if (self.view == null) return;
    self.step();
    self.target.font = font;
    self.target.font_size = font_size;
    self.target.color = color;
    self.rgb = .{ toByte(display_rgb[0]), toByte(display_rgb[1]), toByte(display_rgb[2]) };
    self.family = fonts.standardFamilies(font);
    self.changed();
}

/// Open the overlay editor on `canvas`. `place` is called on layout/scroll/redraw to invoke `allocate` or `hide`.
pub fn begin(
    self: *InlineText,
    canvas: *c.GtkWidget,
    target: Target,
    initial_text: []const u8,
    runs: []const Run,
    display_rgb: [3]f32,
    dark_mode: bool,
    place: Canvas.PlaceFn,
    on_finish: *const fn (?*anyopaque) void,
    on_look: ?*const fn (?*anyopaque) void,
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
    const wrap = if (target.replaces) |r| r.wrap else null;
    c.gtk_text_view_set_wrap_mode(tv, if (wrap != null) c.GTK_WRAP_WORD else c.GTK_WRAP_NONE);
    if (wrap) |wr| c.gtk_text_view_set_justification(tv, justification(wr.alignment));
    c.gtk_text_view_set_left_margin(tv, 0);
    c.gtk_text_view_set_right_margin(tv, 0);
    c.gtk_text_view_set_top_margin(tv, 0);
    c.gtk_text_view_set_bottom_margin(tv, 0);

    const rich = if (target.replaces) |r| !r.recognized else false;
    const buffer = c.gtk_text_view_get_buffer(tv);
    // GtkTextBuffer's built-in undo omits GtkTextTag changes, so InlineText maintains its own history stack.
    c.gtk_text_buffer_set_enable_undo(buffer, 0);
    c.gtk_text_buffer_set_text(buffer, initial_text.ptr, @intCast(initial_text.len));
    const font_map = if (runs.len > 0) fonts.editorFontMap() else null;
    if (font_map) |map| c.gtk_widget_set_font_map(view, map);
    var styles: []Run = &.{};
    if (rich) {
        styles = keepRuns(runs);
        RichTags.tagRuns(buffer, runs, dark_mode);
    }
    c.gtk_text_buffer_set_modified(buffer, 0);
    var end: c.GtkTextIter = undefined;
    c.gtk_text_buffer_get_end_iter(buffer, &end);
    c.gtk_text_buffer_place_cursor(buffer, &end);

    ui.onKey(view, true, &onKeyPressed, self);
    ui.connect(buffer, "changed", &onBufferChanged, self);
    ui.connect(buffer, "modified-changed", &onModifiedChanged, self);
    ui.connect(buffer, "insert-text", &onBeforeInsert, self);
    ui.connect(buffer, "delete-range", &onBeforeDelete, self);
    ui.connect(buffer, "begin-user-action", &onBeginUserAction, self);
    ui.connect(buffer, "end-user-action", &onEndUserAction, self);
    if (rich) {
        _ = c.g_signal_connect_data(buffer, "insert-text", @ptrCast(&onInsertText), self, null, c.G_CONNECT_AFTER);
        ui.connect(buffer, "mark-set", &onMarkSet, self);
        const focus = c.gtk_event_controller_focus_new();
        ui.connect(focus, "enter", &onFocusEnter, self);
        ui.connect(focus, "leave", &onFocusLeave, self);
        c.gtk_widget_add_controller(view, focus);
    }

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
        .family = if (styles.len > 0) styles[0].families else fonts.standardFamilies(target.font),
        .rgb = .{ toByte(display_rgb[0]), toByte(display_rgb[1]), toByte(display_rgb[2]) },
        .rich = rich,
        .runs = styles,
        .dark_mode = dark_mode,
        .on_finish = on_finish,
        .on_look = on_look,
        .owner = owner,
    };

    Canvas.setOverlay(canvas, view, place, owner);
    _ = c.gtk_widget_grab_focus(view);
}

fn keepRuns(runs: []const Run) []Run {
    const out = gpa.dupe(Run, runs) catch return &.{};
    for (out, 0..) |*o, i| {
        o.families = gpa.dupeSentinel(u8, o.families, 0) catch {
            freeRuns(out[0..i]);
            return &.{};
        };
        o.family_name = gpa.dupeSentinel(u8, o.family_name, 0) catch {
            gpa.free(o.families);
            freeRuns(out[0..i]);
            return &.{};
        };
    }
    return out;
}

fn freeRuns(runs: []Run) void {
    for (runs) |r| {
        gpa.free(r.families);
        gpa.free(r.family_name);
    }
    if (runs.len > 0) gpa.free(runs);
}

fn baseStyle(self: *const InlineText) struct { bold: bool, italic: bool } {
    if (self.runs.len == 0) return .{ .bold = false, .italic = false };
    return .{ .bold = self.runs[0].bold, .italic = self.runs[0].italic };
}

fn justification(a: Alignment) c.GtkJustification {
    return switch (a) {
        .left => c.GTK_JUSTIFY_LEFT,
        .center => c.GTK_JUSTIFY_CENTER,
        .right => c.GTK_JUSTIFY_RIGHT,
        .justify => c.GTK_JUSTIFY_FILL,
    };
}

fn onInsertText(buffer: *c.GtkTextBuffer, location: *c.GtkTextIter, text: [*c]const u8, len: c_int, userdata: ?*anyopaque) callconv(.c) void {
    const self: *InlineText = ui.cast(*InlineText, userdata orelse return);
    const inserted: c_int = @intCast(c.g_utf8_strlen(text, len));
    const end = c.gtk_text_iter_get_offset(location);
    const start = end - inserted;
    var from: c.GtkTextIter = undefined;
    c.gtk_text_buffer_get_iter_at_offset(buffer, &from, if (start > 0) start - 1 else end);
    const tags = c.gtk_text_iter_get_tags(&from);
    defer c.g_slist_free(tags);
    var a: c.GtkTextIter = undefined;
    var b: c.GtkTextIter = undefined;
    c.gtk_text_buffer_get_iter_at_offset(buffer, &a, start);
    c.gtk_text_buffer_get_iter_at_offset(buffer, &b, end);
    const own = c.gtk_text_iter_get_tags(&a);
    defer c.g_slist_free(own);
    var node = own;
    while (node) |n| : (node = n.*.next) {
        const tag: *c.GtkTextTag = @ptrCast(@alignCast(n.*.data));
        if (!RichTags.isHang(tag) or !self.hangs_tagged) c.gtk_text_buffer_remove_tag(buffer, tag, &a, &b);
    }
    node = tags;
    while (node) |n| : (node = n.*.next) {
        const tag: *c.GtkTextTag = @ptrCast(@alignCast(n.*.data));
        if (!RichTags.isHang(tag)) c.gtk_text_buffer_apply_tag(buffer, tag, &a, &b);
    }
    if (self.pending_at == start) {
        for (self.pending, pending_kinds) |tag, kind| if (tag) |t| self.tags.applyRange(buffer, kind, t, start, end);
        self.pending_at = end;
    }
    // Revalidate `location` after tag mutations for subsequent signal handlers.
    c.gtk_text_buffer_get_iter_at_offset(buffer, location, end);
}

fn onMarkSet(buffer: *c.GtkTextBuffer, at: *const c.GtkTextIter, mark: *c.GtkTextMark, userdata: ?*anyopaque) callconv(.c) void {
    const self: *InlineText = ui.cast(*InlineText, userdata orelse return);
    if (mark != c.gtk_text_buffer_get_insert(buffer) and mark != c.gtk_text_buffer_get_selection_bound(buffer)) return;
    if (self.pending_at >= 0 and c.gtk_text_iter_get_offset(at) != self.pending_at) self.clearPending();
    self.notifyLook();
}

fn onFocusLeave(_: *c.GtkEventControllerFocus, userdata: ?*anyopaque) callconv(.c) void {
    const self: *InlineText = ui.cast(*InlineText, userdata orelse return);
    if (self.view == null) return;
    self.kept = self.selected(false);
}

fn onFocusEnter(_: *c.GtkEventControllerFocus, userdata: ?*anyopaque) callconv(.c) void {
    const self: *InlineText = ui.cast(*InlineText, userdata orelse return);
    if (self.view == null) return;
    const kept = self.kept orelse return;
    self.kept = null;
    const buf = self.textBuffer();
    var a: c.GtkTextIter = undefined;
    var b: c.GtkTextIter = undefined;
    if (c.gtk_text_buffer_get_selection_bounds(buf, &a, &b) != 0) return;
    c.gtk_text_buffer_get_iter_at_offset(buf, &a, kept[0]);
    c.gtk_text_buffer_get_iter_at_offset(buf, &b, kept[1]);
    c.gtk_text_buffer_select_range(buf, &b, &a);
}

fn notifyLook(self: *InlineText) void {
    if (self.view == null or self.look_idle != 0) return;
    self.look_idle = c.g_idle_add_full(c.G_PRIORITY_HIGH_IDLE, &onLookIdle, self, null);
}

fn onLookIdle(userdata: ?*anyopaque) callconv(.c) c.gboolean {
    const self: *InlineText = ui.cast(*InlineText, userdata.?);
    self.look_idle = 0;
    if (self.view == null) return 0;
    if (self.on_look) |f| f(self.owner);
    return 0;
}

fn clearPending(self: *InlineText) void {
    self.pending_at = -1;
    self.pending = @splat(null);
}

/// Position the editor at widget `(x, y)` scaled to `font_px` and rotated `rotation_deg` clockwise.
pub fn allocate(self: *InlineText, x: f64, y: f64, font_px: f64, rotation_deg: i32) void {
    const view = self.view orelse return;
    if (font_px <= 0.0) return self.hide();
    c.gtk_widget_set_child_visible(view, 1);
    if (@abs(font_px - self.font_px) > 0.001) self.applyStyle(font_px);

    const size = self.textSize();
    const width: c_int = @intFromFloat(@ceil(if (self.wrapPx()) |wp| wp.width else if (self.alignedLinePx()) |band| @max(band, size.w + 2.0) else @max(size.w + 2.0, font_px * 0.5)));
    const height: c_int = @intFromFloat(@ceil(size.h));
    // Shift vertically so Pango's first baseline aligns with MuPDF's 0.8 em baseline.
    const baseline_shift: f32 = @floatCast(font_px * BASELINE_EM - self.ascent_px);
    var t = c.gsk_transform_translate(null, &c.graphene_point_t{ .x = @floatCast(x), .y = @floatCast(y) });
    t = c.gsk_transform_rotate(t, @floatFromInt(rotation_deg));
    t = c.gsk_transform_translate(t, &c.graphene_point_t{ .x = 0.0, .y = baseline_shift });
    c.gtk_widget_allocate(view, width, height, -1, t);
}

pub fn hide(self: *InlineText) void {
    if (self.view) |view| c.gtk_widget_set_child_visible(view, 0);
}

/// True if widget point `(x, y)` lies within the editor bounds (plus a 4 px margin).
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

/// Close the editor and return the committed result, or null if inactive or OOM.
pub fn finish(self: *InlineText, allocator: Allocator) ?Committed {
    if (self.view == null) return null;
    defer self.cancel(true);
    return self.peek(allocator);
}

/// Snapshot the committed result without closing the editor.
pub fn peek(self: *InlineText, allocator: Allocator) ?Committed {
    if (self.view == null) return null;
    return self.committed(allocator) catch null;
}

fn committed(self: *InlineText, allocator: Allocator) Allocator.Error!Committed {
    const buf = self.textBuffer();
    var start: c.GtkTextIter = undefined;
    var end: c.GtkTextIter = undefined;
    c.gtk_text_buffer_get_bounds(buf, &start, &end);
    const raw = c.gtk_text_buffer_get_text(buf, &start, &end, 0);
    defer c.g_free(raw);

    const pt_per_px: f32 = if (self.font_px > 0.0) self.target.font_size / @as(f32, @floatCast(self.font_px)) else 1.0;
    const size = self.textSize();
    var out: Committed = .{
        .target = self.target,
        .text = try allocator.dupeSentinel(u8, std.mem.span(raw), 0),
        .modified = c.gtk_text_buffer_get_modified(buf) != 0,
        .width_pt = @as(f32, @floatCast(size.w)) * pt_per_px,
        .height_pt = @as(f32, @floatCast(size.h)) * pt_per_px,
        .alignment = self.alignment,
        .spacing = self.spacing,
    };
    errdefer out.deinit(allocator);
    if (self.rich) {
        var names: std.ArrayList([:0]u8) = .empty;
        errdefer {
            for (names.items) |n| allocator.free(n);
            names.deinit(allocator);
        }
        out.styles = self.charStyles(allocator, &names) catch null;
        out.names = try names.toOwnedSlice(allocator);
    }
    return out;
}

/// Dismiss the editor without committing; pass `detach == false` during canvas teardown.
pub fn cancel(self: *InlineText, detach: bool) void {
    const view = self.view orelse return;
    ui.removeSource(&self.look_idle);
    ui.removeSource(&self.hangs_idle);
    freeRuns(self.runs);
    self.steps.deinit(gpa);
    self.tags.deinit(gpa);
    if (self.css) |css| {
        c.gtk_style_context_remove_provider_for_display(c.gtk_widget_get_display(view), ui.cast(*c.GtkStyleProvider, css));
        c.g_object_unref(css);
    }
    if (detach) if (self.canvas) |canvas| {
        if (c.gtk_widget_has_focus(view) != 0) _ = c.gtk_widget_grab_focus(canvas);
        Canvas.setOverlay(canvas, null, null, null);
    };
    // May run from the view's own key handler, so defer unref.
    ui.unrefLater(view);
    self.* = .{ .canvas = self.canvas };
}

fn textBuffer(self: *const InlineText) *c.GtkTextBuffer {
    return c.gtk_text_view_get_buffer(ui.cast(*c.GtkTextView, self.view.?)).?;
}

fn changed(self: *InlineText) void {
    self.font_px = 0.0;
    self.cached_size = null;
    c.gtk_text_buffer_set_modified(self.textBuffer(), 1);
    if (self.canvas) |canvas| Canvas.queueDraw(canvas);
}

fn changeTag(self: *InlineText, change: Change) ?*c.GtkTextTag {
    return self.tags.getOrCreate(
        gpa,
        self.textBuffer(),
        change,
        self.runs,
        self.doc_families,
        self.target.font,
        self.target.font_size,
        self.dark_mode,
    );
}

fn selected(self: *InlineText, all: bool) ?[2]c_int {
    const buf = self.textBuffer();
    var a: c.GtkTextIter = undefined;
    var b: c.GtkTextIter = undefined;
    if (c.gtk_text_buffer_get_selection_bounds(buf, &a, &b) == 0) {
        if (self.kept) |kept| if (c.gtk_widget_has_focus(self.view.?) == 0) return kept;
        if (!all) return null;
        c.gtk_text_buffer_get_bounds(buf, &a, &b);
    }
    return .{ c.gtk_text_iter_get_offset(&a), c.gtk_text_iter_get_offset(&b) };
}

fn restyleSelectedOrAll(self: *InlineText, change: Change) void {
    if (!self.isRich()) return;
    const range = self.selected(true).?;
    const tag = self.changeTag(change) orelse return;
    self.step();
    self.tags.applyRange(self.textBuffer(), @as(Kind, change), tag, range[0], range[1]);
    self.changed();
}

fn restyleSelectedOrNext(self: *InlineText, change: Change) void {
    if (!self.isRich()) return;
    const kind: Kind = @as(Kind, change);
    const tag = self.changeTag(change) orelse return;
    if (self.selected(false)) |range| {
        self.step();
        self.tags.applyRange(self.textBuffer(), kind, tag, range[0], range[1]);
        self.changed();
        return;
    }
    const offset = self.caret();
    if (self.pending_at != offset) self.clearPending();
    self.pending_at = offset;
    const i = std.mem.findScalar(Kind, &pending_kinds, kind).?;
    self.pending[i] = tag;
}

pub fn setFamily(self: *InlineText, family: Document.FontFamily) void {
    self.restyleSelectedOrAll(.{ .family = family });
}

pub fn setSize(self: *InlineText, size_pt: f32) void {
    self.restyleSelectedOrAll(.{ .size = size_pt });
}

pub fn setColor(self: *InlineText, rgb: [3]f32) void {
    self.restyleSelectedOrAll(.{ .color = rgb });
}

pub fn setDecoration(self: *InlineText, d: Decoration, on: bool) void {
    self.restyleSelectedOrNext(switch (d) {
        .bold => .{ .bold = on },
        .italic => .{ .italic = on },
        .underline => .{ .underline = on },
        .strikethrough => .{ .strikethrough = on },
    });
}

fn toggleDecoration(self: *InlineText, d: Decoration) void {
    const now = self.look() orelse return;
    self.setDecoration(d, !now.char.decorated(d));
}

pub fn setHighlight(self: *InlineText, rgb: ?[3]f32) void {
    self.restyleSelectedOrNext(.{ .highlight = rgb });
}

pub fn setAlignment(self: *InlineText, alignment: Alignment) void {
    if (!self.isRich()) return;
    self.step();
    self.alignment = alignment;
    self.showAlignment();
    self.changed();
}

fn showAlignment(self: *InlineText) void {
    const tv = ui.cast(*c.GtkTextView, self.view.?);
    const wrap = if (self.target.replaces) |r| r.wrap else null;
    const alignment = self.alignment orelse if (wrap) |w| w.alignment else .left;
    c.gtk_text_view_set_justification(tv, justification(alignment));
    if (wrap == null) c.gtk_text_view_set_wrap_mode(tv, if (alignment == .left) c.GTK_WRAP_NONE else c.GTK_WRAP_WORD);
}

/// Set line spacing in ems of the largest character size.
pub fn setSpacing(self: *InlineText, spacing: f32) void {
    if (!self.isRich()) return;
    self.step();
    self.spacing = spacing;
    self.changed();
}

/// Toggle `kind` list markers on the paragraphs overlapping the selection or caret.
pub fn toggleList(self: *InlineText, kind: lists.Kind) void {
    if (!self.isRich()) return;
    const range = self.selectedOrCaret();
    const text = self.codepoints() orelse return;
    defer gpa.free(text);
    const edits = lists.toggle(gpa, text, @intCast(range[0]), @intCast(range[1]), kind) catch return;
    defer gpa.free(edits);
    self.applyListEdits(edits);
}

fn applyListEdits(self: *InlineText, edits: []const lists.Replacement) void {
    self.step();
    self.quiet = true;
    defer self.quiet = false;
    self.applyEdits(edits);
    self.renumber();
    self.changed();
}

fn selectedOrCaret(self: *InlineText) [2]c_int {
    if (self.selected(false)) |range| return range;
    const at = self.caret();
    return .{ at, at };
}

fn caret(self: *InlineText) c_int {
    var at: c.GtkTextIter = undefined;
    c.gtk_text_buffer_get_iter_at_mark(self.textBuffer(), &at, c.gtk_text_buffer_get_insert(self.textBuffer()));
    return c.gtk_text_iter_get_offset(&at);
}

fn renumber(self: *InlineText) void {
    const sel = self.selectedOrCaret();
    const text = self.codepoints() orelse return;
    defer gpa.free(text);
    const edits = lists.renumber(gpa, text, @intCast(sel[0]), @intCast(sel[1])) catch return;
    defer gpa.free(edits);
    self.applyEdits(edits);
}

fn applyEdits(self: *InlineText, edits: []const lists.Replacement) void {
    const buf = self.textBuffer();
    var i = edits.len;
    while (i > 0) {
        i -= 1;
        const e = edits[i];
        var a: c.GtkTextIter = undefined;
        var b: c.GtkTextIter = undefined;
        if (e.remove > 0) {
            c.gtk_text_buffer_get_iter_at_offset(buf, &a, @intCast(e.at));
            c.gtk_text_buffer_get_iter_at_offset(buf, &b, @intCast(e.at + e.remove));
            c.gtk_text_buffer_delete(buf, &a, &b);
        }
        const insert = e.insert();
        if (insert.len > 0) {
            c.gtk_text_buffer_get_iter_at_offset(buf, &a, @intCast(e.at));
            c.gtk_text_buffer_insert(buf, &a, insert.ptr, @intCast(insert.len));
        }
    }
}

fn listKindAt(self: *InlineText, at: c_int) lists.Kind {
    var a: c.GtkTextIter = undefined;
    c.gtk_text_buffer_get_iter_at_offset(self.textBuffer(), &a, at);
    c.gtk_text_iter_set_line_offset(&a, 0);
    var b = a;
    if (c.gtk_text_iter_ends_line(&b) == 0) _ = c.gtk_text_iter_forward_to_line_end(&b);
    const text = codepointsIn(&a, &b) orelse return .none;
    defer gpa.free(text);
    return lists.kindAt(text, 0);
}

fn codepoints(self: *InlineText) ?[]u21 {
    var a: c.GtkTextIter = undefined;
    var b: c.GtkTextIter = undefined;
    c.gtk_text_buffer_get_bounds(self.textBuffer(), &a, &b);
    return codepointsIn(&a, &b);
}

fn codepointsIn(a: *const c.GtkTextIter, b: *const c.GtkTextIter) ?[]u21 {
    const raw = c.gtk_text_iter_get_text(a, b);
    defer c.g_free(raw);
    const utf8 = std.mem.span(raw);
    const out = gpa.alloc(u21, std.unicode.utf8CountCodepoints(utf8) catch return null) catch return null;
    var it = (std.unicode.Utf8View.init(utf8) catch {
        gpa.free(out);
        return null;
    }).iterator();
    var n: usize = 0;
    while (it.nextCodepoint()) |ch| : (n += 1) out[n] = ch;
    return out;
}

fn charLook(self: *const InlineText, at: *const c.GtkTextIter) CharLook {
    const t = self.target;
    var l: CharLook = .{ .family = .{ .standard = t.font }, .size = t.font_size, .color = t.color };
    const tags = c.gtk_text_iter_get_tags(at);
    defer c.g_slist_free(tags);
    var node = tags;
    // Lowest priority first: change tags override run tags.
    while (node) |n| : (node = n.*.next) {
        const tag: *c.GtkTextTag = @ptrCast(@alignCast(n.*.data));
        if (RichTags.runIndex(tag)) |idx| {
            if (idx < self.runs.len) {
                const r = self.runs[idx];
                const family: Document.FontFamily = if (r.doc_font > 0) .{ .document = r.doc_font } else .{ .named = r.family_name };
                l = .{ .family = family, .size = r.size, .color = r.color, .bold = r.bold, .italic = r.italic, .underline = r.underline, .strikethrough = r.strikethrough, .highlight = r.highlight };
                continue;
            }
        }
        if (self.tags.changeOf(tag)) |ch| RichTags.apply(&l, RichTags.toCharStyle(ch));
    }
    return l;
}

/// Appearance at the selection (decorations active only if uniform across selection) or next typed char; null unless rich.
pub fn look(self: *InlineText) ?Look {
    if (!self.isRich()) return null;
    const buf = self.textBuffer();
    var a: c.GtkTextIter = undefined;
    var b: c.GtkTextIter = undefined;
    const has_selection = c.gtk_text_buffer_get_selection_bounds(buf, &a, &b) != 0;
    const at = c.gtk_text_iter_get_offset(&a);
    var first: CharLook = undefined;
    if (has_selection) {
        first = self.charLook(&a);
        var it = a;
        while (c.gtk_text_iter_compare(&it, &b) < 0) {
            const l = self.charLook(&it);
            first.bold = first.bold and l.bold;
            first.italic = first.italic and l.italic;
            first.underline = first.underline and l.underline;
            first.strikethrough = first.strikethrough and l.strikethrough;
            if (c.gtk_text_iter_forward_to_tag_toggle(&it, null) == 0) break;
        }
    } else {
        var probe: c.GtkTextIter = undefined;
        c.gtk_text_buffer_get_iter_at_offset(buf, &probe, if (at > 0) at - 1 else 0);
        first = self.charLook(&probe);
        if (self.pending_at == at) for (self.pending) |tag| if (tag) |t| if (self.tags.changeOf(t)) |ch| RichTags.apply(&first, RichTags.toCharStyle(ch));
    }
    const r = self.target.replaces.?;
    return .{
        .char = first,
        .alignment = self.alignment orelse if (r.wrap) |w| w.alignment else .left,
        .spacing = self.spacing orelse r.spacing,
        .list = self.listKindAt(at),
    };
}

fn charStyles(self: *InlineText, allocator: Allocator, names: *std.ArrayList([:0]u8)) !?[]Document.CharStyle {
    const buf = self.textBuffer();
    const count: usize = @intCast(c.gtk_text_buffer_get_char_count(buf));
    const styles = try allocator.alloc(Document.CharStyle, count);
    errdefer allocator.free(styles);
    var any = false;
    var it: c.GtkTextIter = undefined;
    c.gtk_text_buffer_get_start_iter(buf, &it);
    while (c.gtk_text_iter_is_end(&it) == 0) {
        var next = it;
        _ = c.gtk_text_iter_forward_to_tag_toggle(&next, null);
        var style: Document.CharStyle = .{};
        const tags = c.gtk_text_iter_get_tags(&it);
        defer c.g_slist_free(tags);
        var node = tags;
        while (node) |n| : (node = n.*.next) {
            const ch = self.tags.changeOf(@ptrCast(@alignCast(n.*.data))) orelse continue;
            any = true;
            RichTags.apply(&style, RichTags.toCharStyle(ch));
        }
        if (style.family) |f| if (f == .named) {
            style.family = .{ .named = try keepName(allocator, names, f.named) };
        };
        const from: usize = @intCast(c.gtk_text_iter_get_offset(&it));
        const to: usize = @intCast(c.gtk_text_iter_get_offset(&next));
        @memset(styles[from..@min(to, count)], style);
        it = next;
    }
    if (!any) {
        allocator.free(styles);
        return null;
    }
    return styles;
}

fn keepName(allocator: Allocator, names: *std.ArrayList([:0]u8), name: []const u8) ![]const u8 {
    for (names.items) |n| if (std.mem.eql(u8, n, name)) return n;
    const copy = try allocator.dupeSentinel(u8, name, 0);
    errdefer allocator.free(copy);
    try names.append(allocator, copy);
    return copy;
}

fn updateHangs(self: *InlineText, force: bool) bool {
    if (!self.rich or self.font_px <= 0.0) return false;
    const view = self.view orelse return false;
    const buf = self.textBuffer();
    const text = self.codepoints() orelse return false;
    defer gpa.free(text);
    const items = lists.markers(gpa, text) catch return false;
    defer gpa.free(items);
    if (items.len == 0 and !self.has_hangs) {
        self.hangs_hash = std.hash.Wyhash.hash(0, &.{});
        return false;
    }
    const widths = gpa.alloc(c_int, items.len) catch return false;
    defer gpa.free(widths);
    var hash: std.hash.Wyhash = .init(0);
    if (items.len > 0) {
        const pl = c.pango_layout_new(c.gtk_widget_get_pango_context(view)).?;
        defer c.g_object_unref(pl);
        const desc = self.fontDescription();
        defer c.pango_font_description_free(desc);
        c.pango_layout_set_font_description(pl, desc);
        for (items, widths) |m, *width| {
            var a: c.GtkTextIter = undefined;
            var b: c.GtkTextIter = undefined;
            c.gtk_text_buffer_get_iter_at_offset(buf, &a, @intCast(m[0]));
            c.gtk_text_buffer_get_iter_at_offset(buf, &b, @intCast(m[1]));
            width.* = @intFromFloat(@round(self.measureWith(pl, &a, &b, null).w));
            const end = std.mem.findScalarPos(u21, text, m[1], '\n') orelse text.len;
            hash.update(std.mem.asBytes(&m));
            hash.update(std.mem.asBytes(&end));
            hash.update(std.mem.asBytes(width));
        }
    }
    const sum = hash.final();
    if (!force and sum == self.hangs_hash) return false;
    self.hangs_hash = sum;

    const modified = c.gtk_text_buffer_get_modified(buf);
    defer c.gtk_text_buffer_set_modified(buf, modified);
    const table = c.gtk_text_buffer_get_tag_table(buf);
    c.gtk_text_tag_table_foreach(table, &RichTags.removeHang, buf);
    var applied = false;
    for (items, widths) |m, width| {
        var a: c.GtkTextIter = undefined;
        var b: c.GtkTextIter = undefined;
        if (width <= 0) continue;
        var name_buf: [32]u8 = undefined;
        const name = std.fmt.bufPrintSentinel(&name_buf, "tpz-hang-{d}", .{width}, 0) catch continue;
        const tag = c.gtk_text_tag_table_lookup(table, name.ptr) orelse tag: {
            const t = c.gtk_text_buffer_create_tag(buf, name.ptr, "indent", -width, @as(?*anyopaque, null)) orelse continue;
            c.g_object_set_data(ui.cast(*c.GObject, t), "tpz-hang", @ptrFromInt(@as(usize, @intCast(width))));
            break :tag t;
        };
        c.gtk_text_buffer_get_iter_at_offset(buf, &b, @intCast(m[0]));
        if (c.gtk_text_iter_ends_line(&b) == 0) _ = c.gtk_text_iter_forward_to_line_end(&b);
        _ = c.gtk_text_iter_forward_char(&b);
        c.gtk_text_buffer_get_iter_at_offset(buf, &a, @intCast(m[0]));
        c.gtk_text_buffer_apply_tag(buf, tag, &a, &b);
        applied = true;
    }
    self.has_hangs = applied;
    return true;
}

fn updateHangsLater(self: *InlineText) void {
    if (self.hangs_idle != 0 or !self.rich) return;
    self.hangs_idle = c.g_idle_add(&onHangsIdle, self);
}

fn onHangsIdle(userdata: ?*anyopaque) callconv(.c) c.gboolean {
    const self: *InlineText = ui.cast(*InlineText, userdata.?);
    self.hangs_idle = 0;
    if (self.updateHangs(false)) {
        self.cached_size = null;
        if (self.canvas) |canvas| Canvas.queueDraw(canvas);
    }
    return 0;
}

fn alignedLinePx(self: *const InlineText) ?f64 {
    const r = self.target.replaces orelse return null;
    if (r.wrap != null) return null;
    const a = self.alignment orelse return null;
    if (a == .left or self.font_px <= 0.0 or self.target.font_size <= 0.0) return null;
    return (r.band.x1 - r.band.x0) * self.font_px / self.target.font_size;
}

fn applyStyle(self: *InlineText, font_px: f64) void {
    const view = self.view orelse return;
    const css = self.css orelse return;
    self.font_px = font_px;
    self.cached_size = null;

    var families_buf: [1024]u8 = undefined;
    var families: std.Io.Writer = .fixed(&families_buf);
    cssFamilies(&families, self.family) catch return;
    var buf: [1536]u8 = undefined;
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
        families.buffered(),
        font_px,
        if (self.baseStyle().bold) "bold" else "normal",
        if (self.baseStyle().italic) "italic" else "normal",
    }, 0) catch return;
    c.gtk_css_provider_load_from_string(css, rule.ptr);

    const tv = ui.cast(*c.GtkTextView, view);
    const wrap = self.wrapPx();
    const desc = self.fontDescription();
    defer c.pango_font_description_free(desc);
    const metrics = c.pango_context_get_metrics(c.gtk_widget_get_pango_context(view), desc, null);
    defer c.pango_font_metrics_unref(metrics);
    const ascent = @as(f64, @floatFromInt(c.pango_font_metrics_get_ascent(metrics))) / c.PANGO_SCALE;
    const descent = @as(f64, @floatFromInt(c.pango_font_metrics_get_descent(metrics))) / c.PANGO_SCALE;
    const line_height = if (self.spacing) |s|
        s * font_px * self.largestScale()
    else if (wrap) |wp| wp.line else font_px * LINE_HEIGHT_EM;
    const gap: c_int = @intFromFloat(@round(@max(0.0, line_height - (ascent + descent))));
    c.gtk_text_view_set_pixels_below_lines(tv, gap);
    c.gtk_text_view_set_pixels_inside_wrap(tv, gap);
    c.gtk_text_view_set_indent(tv, if (wrap) |wp| @intFromFloat(@round(wp.indent)) else 0);
    self.ascent_px = ascent;
    self.line_px = ascent + descent + @as(f64, @floatFromInt(gap));
    self.updateHangsLater();
}

/// Format comma-separated Pango `families` as a CSS `font-family` list (quoting non-generic names).
fn cssFamilies(out: *std.Io.Writer, families: []const u8) std.Io.Writer.Error!void {
    var it = std.mem.splitScalar(u8, families, ',');
    var first = true;
    while (it.next()) |part| {
        const name = std.mem.trim(u8, part, " \t");
        if (name.len == 0) continue;
        if (!first) try out.writeAll(", ");
        first = false;
        const generic = for ([_][]const u8{ "serif", "sans-serif", "monospace", "cursive", "fantasy", "system-ui" }) |g| {
            if (std.ascii.eqlIgnoreCase(name, g)) break true;
        } else false;
        if (generic) {
            try out.writeAll(name);
            continue;
        }
        try out.writeByte('"');
        for (name) |ch| {
            if (ch == '"' or ch == '\\') try out.writeByte('\\');
            try out.writeByte(ch);
        }
        try out.writeByte('"');
    }
}

test cssFamilies {
    var buf: [128]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buf);
    try cssFamilies(&out, "Tpz Document Font 3, Liberation Serif,serif, A\"b");
    try std.testing.expectEqualStrings("\"Tpz Document Font 3\", \"Liberation Serif\", serif, \"A\\\"b\"", out.buffered());
}

fn largestScale(self: *InlineText) f64 {
    var largest: f64 = 0.0;
    var it: c.GtkTextIter = undefined;
    c.gtk_text_buffer_get_start_iter(self.textBuffer(), &it);
    while (c.gtk_text_iter_is_end(&it) == 0) {
        largest = @max(largest, self.charLook(&it).size);
        if (c.gtk_text_iter_forward_to_tag_toggle(&it, null) == 0) break;
    }
    const base = self.target.font_size;
    return if (largest > 0.0 and base > 0.0) largest / base else 1.0;
}

fn wrapPx(self: *const InlineText) ?struct { width: f64, indent: f64, line: f64 } {
    const r = self.target.replaces orelse return null;
    const w = r.wrap orelse return null;
    if (self.font_px <= 0.0 or self.target.font_size <= 0.0) return null;
    const px_per_pt = self.font_px / self.target.font_size;
    const indented = w.alignment == .left or w.alignment == .justify;
    return .{
        .width = (w.right - w.left) * px_per_pt,
        .indent = if (indented) (r.origin.x - w.left) * px_per_pt else 0.0,
        .line = w.pitch / r.size * self.font_px,
    };
}

fn fontDescription(self: *const InlineText) ?*c.PangoFontDescription {
    const desc = c.pango_font_description_new();
    c.pango_font_description_set_family(desc, self.family.ptr);
    c.pango_font_description_set_absolute_size(desc, self.font_px * c.PANGO_SCALE);
    const base = self.baseStyle();
    if (base.bold) c.pango_font_description_set_weight(desc, c.PANGO_WEIGHT_BOLD);
    if (base.italic) c.pango_font_description_set_style(desc, c.PANGO_STYLE_ITALIC);
    return desc;
}

fn measureWith(self: *const InlineText, pl: *c.PangoLayout, a: *const c.GtkTextIter, b: *const c.GtkTextIter, width: ?f64) struct { w: f64, lines: usize } {
    const text = c.gtk_text_iter_get_text(a, b);
    defer c.g_free(text);
    c.pango_layout_set_text(pl, text, -1);
    if (width) |wd| {
        c.pango_layout_set_width(pl, @intFromFloat(wd * c.PANGO_SCALE));
        c.pango_layout_set_wrap(pl, c.PANGO_WRAP_WORD);
        const hang = RichTags.hangOf(a);
        const indent: f64 = if (hang > 0) -@as(f64, @floatFromInt(hang)) else if (self.wrapPx()) |wp| wp.indent else 0.0;
        c.pango_layout_set_indent(pl, @intFromFloat(indent * c.PANGO_SCALE));
    }
    const attrs = RichTags.tagAttributesFor(a, b, @ptrCast(text));
    defer c.pango_attr_list_unref(attrs);
    c.pango_layout_set_attributes(pl, attrs);
    var w: c_int = 0;
    var h: c_int = 0;
    c.pango_layout_get_pixel_size(pl, &w, &h);
    return .{ .w = @floatFromInt(w), .lines = @intCast(@max(1, c.pango_layout_get_line_count(pl))) };
}

fn textSize(self: *InlineText) Size {
    const view = self.view orelse return .{ .w = 0.0, .h = 0.0 };
    if (self.font_px <= 0.0) return .{ .w = 0.0, .h = 0.0 };
    if (self.cached_size) |size| return size;
    const pl = c.pango_layout_new(c.gtk_widget_get_pango_context(view)).?;
    defer c.g_object_unref(pl);
    const desc = self.fontDescription();
    defer c.pango_font_description_free(desc);
    c.pango_layout_set_font_description(pl, desc);
    const buf = self.textBuffer();
    const width: ?f64 = if (self.wrapPx()) |wp| wp.width else null;
    var w: f64 = 0.0;
    var lines: usize = 0;
    var start: c.GtkTextIter = undefined;
    c.gtk_text_buffer_get_start_iter(buf, &start);
    while (true) {
        var end = start;
        if (c.gtk_text_iter_ends_line(&end) == 0) _ = c.gtk_text_iter_forward_to_line_end(&end);
        const m = self.measureWith(pl, &start, &end, width);
        w = @max(w, m.w);
        lines += m.lines;
        const line = c.gtk_text_iter_get_line(&start);
        if (c.gtk_text_iter_forward_line(&start) == 0) {
            if (c.gtk_text_iter_get_line(&start) != line) lines += 1;
            break;
        }
    }
    const size: Size = .{ .w = w, .h = @as(f64, @floatFromInt(@max(1, lines))) * self.line_px };
    self.cached_size = size;
    return size;
}

fn onBufferChanged(_: *c.GtkTextBuffer, userdata: ?*anyopaque) callconv(.c) void {
    const self: *InlineText = ui.cast(*InlineText, userdata orelse return);
    self.cached_size = null;
    self.hangs_tagged = self.updateHangs(false);
    if (self.canvas) |canvas| Canvas.queueDraw(canvas);
    if (!self.quiet) self.notifyLook();
}

fn onModifiedChanged(_: *c.GtkTextBuffer, userdata: ?*anyopaque) callconv(.c) void {
    ui.cast(*InlineText, userdata orelse return).notifyLook();
}

pub fn canUndo(self: *const InlineText) bool {
    return self.view != null and self.steps.canUndo();
}

pub fn canRedo(self: *const InlineText) bool {
    return self.view != null and self.steps.canRedo();
}

pub fn undo(self: *InlineText) void {
    if (!self.canUndo()) return;
    const now = self.capture() orelse return;
    const before = self.steps.undo(gpa, now) orelse return;
    defer before.deinit(gpa);
    self.restore(before);
}

pub fn redo(self: *InlineText) void {
    if (!self.canRedo()) return;
    const now = self.capture() orelse return;
    const after = self.steps.redo(gpa, now) orelse return;
    defer after.deinit(gpa);
    self.restore(after);
}

fn step(self: *InlineText) void {
    self.typing.reset();
    self.record();
}

fn record(self: *InlineText) void {
    self.steps.push(gpa, self.capture() orelse return);
}

fn typed(self: *InlineText, starts: bool) void {
    const joins_action = self.in_action and self.action_stepped;
    self.action_stepped = true;
    if (starts and !joins_action) self.record();
}

fn onBeforeInsert(_: *c.GtkTextBuffer, location: *c.GtkTextIter, text: [*c]const u8, len: c_int, userdata: ?*anyopaque) callconv(.c) void {
    const self: *InlineText = ui.cast(*InlineText, userdata orelse return);
    if (self.quiet or self.view == null or len == 0) return;
    const at: usize = @intCast(c.gtk_text_iter_get_offset(location));
    const bytes: []const u8 = if (len < 0) std.mem.span(text) else text[0..@intCast(len)];
    self.typed(self.typing.insert(at, bytes));
}

fn onBeforeDelete(_: *c.GtkTextBuffer, start: *c.GtkTextIter, end: *c.GtkTextIter, userdata: ?*anyopaque) callconv(.c) void {
    const self: *InlineText = ui.cast(*InlineText, userdata orelse return);
    if (self.quiet or self.view == null) return;
    const a: usize = @intCast(c.gtk_text_iter_get_offset(start));
    const b: usize = @intCast(c.gtk_text_iter_get_offset(end));
    if (a == b) return;
    self.typed(self.typing.delete(@min(a, b), @max(a, b)));
}

fn onBeginUserAction(_: *c.GtkTextBuffer, userdata: ?*anyopaque) callconv(.c) void {
    const self: *InlineText = ui.cast(*InlineText, userdata orelse return);
    self.in_action = true;
    self.action_stepped = false;
}

fn onEndUserAction(_: *c.GtkTextBuffer, userdata: ?*anyopaque) callconv(.c) void {
    const self: *InlineText = ui.cast(*InlineText, userdata orelse return);
    self.in_action = false;
}

fn capture(self: *InlineText) ?State {
    const buf = self.textBuffer();
    var a: c.GtkTextIter = undefined;
    var b: c.GtkTextIter = undefined;
    c.gtk_text_buffer_get_bounds(buf, &a, &b);
    const raw = c.gtk_text_buffer_get_text(buf, &a, &b, 0);
    defer c.g_free(raw);
    const text = gpa.dupeSentinel(u8, std.mem.span(raw), 0) catch return null;
    const spans = self.tagSpans() catch {
        gpa.free(text);
        return null;
    };
    return .{
        .text = text,
        .spans = spans,
        .sel = self.selectionEnds(),
        .alignment = self.alignment,
        .spacing = self.spacing,
        .font = self.target.font,
        .font_size = self.target.font_size,
        .color = self.target.color,
        .rgb = self.rgb,
        .family = self.family,
        .modified = c.gtk_text_buffer_get_modified(buf) != 0,
    };
}

fn tagSpans(self: *InlineText) Allocator.Error![]Span {
    var spans: std.ArrayList(Span) = .empty;
    errdefer spans.deinit(gpa);
    var it: c.GtkTextIter = undefined;
    c.gtk_text_buffer_get_start_iter(self.textBuffer(), &it);
    while (c.gtk_text_iter_is_end(&it) == 0) {
        var next = it;
        _ = c.gtk_text_iter_forward_to_tag_toggle(&next, null);
        const from = c.gtk_text_iter_get_offset(&it);
        const to = c.gtk_text_iter_get_offset(&next);
        const tags = c.gtk_text_iter_get_tags(&it);
        defer c.g_slist_free(tags);
        var node = tags;
        while (node) |n| : (node = n.*.next) {
            const tag: *c.GtkTextTag = @ptrCast(@alignCast(n.*.data));
            if (RichTags.isHang(tag)) continue;
            for (spans.items) |*s| {
                if (s.tag == tag and s.end == from) {
                    s.end = to;
                    break;
                }
            } else try spans.append(gpa, .{ .tag = tag, .start = from, .end = to });
        }
        it = next;
    }
    return spans.toOwnedSlice(gpa);
}

fn selectionEnds(self: *InlineText) [2]c_int {
    if (self.kept) |kept| if (c.gtk_widget_has_focus(self.view.?) == 0) return .{ kept[1], kept[0] };
    const buf = self.textBuffer();
    var a: c.GtkTextIter = undefined;
    var b: c.GtkTextIter = undefined;
    c.gtk_text_buffer_get_iter_at_mark(buf, &a, c.gtk_text_buffer_get_insert(buf));
    c.gtk_text_buffer_get_iter_at_mark(buf, &b, c.gtk_text_buffer_get_selection_bound(buf));
    return .{ c.gtk_text_iter_get_offset(&a), c.gtk_text_iter_get_offset(&b) };
}

fn restore(self: *InlineText, s: State) void {
    const buf = self.textBuffer();
    self.clearPending();
    self.kept = null;
    self.quiet = true;
    c.gtk_text_buffer_set_text(buf, s.text.ptr, -1);
    var a: c.GtkTextIter = undefined;
    var b: c.GtkTextIter = undefined;
    c.gtk_text_buffer_get_bounds(buf, &a, &b);
    c.gtk_text_buffer_remove_all_tags(buf, &a, &b);
    for (s.spans) |span| {
        c.gtk_text_buffer_get_iter_at_offset(buf, &a, span.start);
        c.gtk_text_buffer_get_iter_at_offset(buf, &b, span.end);
        c.gtk_text_buffer_apply_tag(buf, span.tag, &a, &b);
    }
    self.quiet = false;
    self.alignment = s.alignment;
    self.spacing = s.spacing;
    self.showAlignment();
    self.target.font = s.font;
    self.target.font_size = s.font_size;
    self.target.color = s.color;
    self.rgb = s.rgb;
    self.family = s.family;
    self.typing.reset();
    self.hangs_hash = 0;
    self.has_hangs = false;
    self.changed();
    c.gtk_text_buffer_set_modified(buf, @intFromBool(s.modified));
    c.gtk_text_buffer_get_iter_at_offset(buf, &a, s.sel[0]);
    c.gtk_text_buffer_get_iter_at_offset(buf, &b, s.sel[1]);
    c.gtk_text_buffer_select_range(buf, &a, &b);
    self.notifyLook();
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
    const ctrl = (state & c.GDK_CONTROL_MASK) != 0;
    if (keyval == c.GDK_KEY_Escape or (enter and ctrl)) {
        if (self.on_finish) |f| f(self.owner);
        return 1;
    }
    const shift = (state & c.GDK_SHIFT_MASK) != 0;
    if (ctrl and (state & c.GDK_ALT_MASK) == 0) {
        const decoration: ?Decoration = switch (c.gdk_keyval_to_lower(keyval)) {
            c.GDK_KEY_z => {
                if (shift) self.redo() else self.undo();
                return 1;
            },
            c.GDK_KEY_y => if (shift) null else {
                self.redo();
                return 1;
            },
            c.GDK_KEY_b => if (shift) null else .bold,
            c.GDK_KEY_i => if (shift) null else .italic,
            c.GDK_KEY_u => if (shift) null else .underline,
            c.GDK_KEY_x => if (shift) .strikethrough else null,
            else => null,
        };
        const d = decoration orelse return 0;
        if (!self.isRich()) return 0;
        self.toggleDecoration(d);
        self.notifyLook();
        return 1;
    }
    if (!self.isRich()) return 0;
    const plain = (state & (c.GDK_CONTROL_MASK | c.GDK_ALT_MASK | c.GDK_SHIFT_MASK | c.GDK_SUPER_MASK)) == 0;
    if (plain and (enter or keyval == c.GDK_KEY_BackSpace) and self.selected(false) == null) {
        const text = self.codepoints() orelse return 0;
        defer gpa.free(text);
        const at: usize = @intCast(self.caret());
        const edit = (if (enter) lists.enter(text, at) else lists.backspace(text, at)) orelse return 0;
        self.applyListEdits(&.{edit});
        self.notifyLook();
        return 1;
    }
    return 0;
}

fn toByte(v: f32) u8 {
    return @intFromFloat(@round(std.math.clamp(v, 0.0, 1.0) * 255.0));
}
