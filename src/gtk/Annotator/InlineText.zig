//! On-page text editor: a transparent GtkTextView over the canvas, laid out to match the
//! FreeText annotation MuPDF will draw, or the page text being retyped. Page text keeps
//! each run's look in tags, and takes changes to the selected words in tags of its own.
const std = @import("std");
const Allocator = std.mem.Allocator;
const c = @import("c");
const ui = @import("../ui.zig");
const fonts = @import("../fonts.zig");
const Canvas = @import("../Canvas.zig");
const Document = @import("core").Document;
const dark = @import("core").dark;
const geometry = @import("core").geometry;
const RectPt = geometry.RectPt;
const lists = Document.lists;
pub const history = @import("InlineText/history.zig");
const InlineText = @This();

/// MuPDF puts FreeText's first baseline 0.8 em below the rectangle top, lines 1.2 em apart
pub const BASELINE_EM = 0.8;
const LINE_HEIGHT_EM = Document.FREE_TEXT_LINE_EM;

const Alignment = Document.Wrap.Alignment;
const gpa = std.heap.c_allocator;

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
    /// From one baseline to the next, in ems, as found
    spacing: f32 = Document.RETYPED_LINE_EM,

    /// Where the editor starts, at the left of a paragraph, else at the line
    fn left(self: Replaced) f32 {
        return if (self.wrap) |w| w.left else self.origin.x;
    }
};

pub const Committed = struct {
    target: Target,
    /// Allocated with the allocator given to `finish`, as all here
    text: [:0]u8,
    /// Text or style changed since the editor opened
    modified: bool,
    /// Typed text size, page points
    width_pt: f32,
    height_pt: f32,
    /// Retyped text's changes, one for each character; null for none
    styles: ?[]Document.CharStyle = null,
    /// The named families `styles` sets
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
        // The editor never wraps, as MuPDF wraps only lines that don't fit
        return Document.freeTextRect(t.x_pt, t.y_pt, self.width_pt, self.height_pt, t.font_size);
    }

    /// The retyped line: in its own fonts, sizes, colours and place, but for the changes
    /// made to its characters, or to its family, size, colour or place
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

/// A run of a retyped line's text in one font, size, colour and decoration
pub const Run = struct {
    /// Its first character's index in the initial text, counted in characters
    start: usize,
    /// Pango families, in fallback order
    families: [:0]const u8,
    /// Its family's own name, which the font choice lists
    family_name: [:0]const u8,
    /// Its font's id among the document's, 0 if none
    doc_font: i32 = 0,
    /// The standard family closest to it
    family: Document.FreeTextFont,
    bold: bool,
    italic: bool,
    /// Capitals shown as small capitals
    small_caps: bool,
    /// Its size over the line's
    scale: f32,
    /// Page points
    size: f32,
    color: [3]f32,
    underline: bool = false,
    strikethrough: bool = false,
    highlight: ?[3]f32 = null,
};

/// A family to set text in
pub const Family = union(enum) {
    standard: Document.FreeTextFont,
    /// A run's family, or an installed one
    named: [:0]const u8,
    /// The family of the document's font of this id
    document: i32,
};

pub const Decoration = enum { bold, italic, underline, strikethrough };

/// How text looks: the selection's first character, and the decorations all of it has;
/// else the text typed next. Named families are valid until the editor closes.
pub const Look = struct {
    family: Family,
    size: f32,
    color: [3]f32,
    bold: bool = false,
    italic: bool = false,
    underline: bool = false,
    strikethrough: bool = false,
    highlight: ?[3]f32 = null,
    alignment: Alignment = .left,
    /// In ems
    spacing: f32 = Document.RETYPED_LINE_EM,
    list: lists.Kind = .none,

    pub fn decorated(self: Look, d: Decoration) bool {
        return switch (d) {
            .bold => self.bold,
            .italic => self.italic,
            .underline => self.underline,
            .strikethrough => self.strikethrough,
        };
    }
};

/// What a change tag changes; its tag is named "tpz:" ++ kind ++ ":" ++ value
const Kind = enum(u8) {
    family = 'f',
    size = 'z',
    color = 'c',
    bold = 'b',
    italic = 'i',
    underline = 'u',
    strikethrough = 's',
    highlight = 'h',

    fn of(d: Decoration) Kind {
        return switch (d) {
            .bold => .bold,
            .italic => .italic,
            .underline => .underline,
            .strikethrough => .strikethrough,
        };
    }
};

/// Kinds the text typed next can take without a selection, in this order
const pending_kinds = [_]Kind{ .bold, .italic, .underline, .strikethrough, .highlight };

/// A run's look, as the editor keeps it
const RunStyle = struct {
    families: [:0]u8,
    family_name: [:0]u8,
    doc_font: i32,
    family: Document.FreeTextFont,
    bold: bool,
    italic: bool,
    size: f32,
    color: [3]f32,
    underline: bool,
    strikethrough: bool,
    highlight: ?[3]f32,
};

canvas: ?*c.GtkWidget = null,
/// GtkTextView while editing; owned reference
view: ?*c.GtkWidget = null,
css: ?*c.GtkCssProvider = null,
target: Target = undefined,
family: [:0]const u8 = undefined,
/// The first run's families, owned with GLib, when retyping a line in its own fonts
run_family: ?[*:0]u8 = null,
/// The first run's weight and slant, the base the runs' tags change
bold: bool = false,
italic: bool = false,
rgb: [3]u8 = .{ 0, 0, 0 },
/// Page text, retyped with changes to its characters: runs' looks, and changes, in tags
rich: bool = false,
/// The runs' looks, `rich` only
runs: []RunStyle = &.{},
/// Colours shown as the dark page draws them
dark_mode: bool = false,
/// The document's font families, which text can be set in; the caller's, set after `begin`
/// and kept while the editor lives
doc_families: []const fonts.DocFamily = &.{},
/// Changes to the whole text; null keeps its own
alignment: ?Alignment = null,
spacing: ?f32 = null,
/// The selection when the editor lost the focus, which a spin button's text, taking the
/// primary selection, clears: toolbar changes still apply to it
kept: ?[2]c_int = null,
/// Where text typed next takes `pending`'s tags, else -1
pending_at: c_int = -1,
pending: [pending_kinds.len]?*c.GtkTextTag = @splat(null),
/// The list items' hanging indents as tagged: where each starts, and how wide
hangs_hash: u64 = 0,
/// An idle call will update them
hangs_later: bool = false,
/// The last change to the text put them on anew
hangs_tagged: bool = false,
/// An idle call will tell the owner the look changed
look_later: bool = false,
/// The states before each step, for Ctrl+Z, and those undone, for Ctrl+Shift+Z
steps: history.Stack(State) = .{},
typing: history.Typing = .{},
/// Changes the editor makes itself, in a step it took already
quiet: bool = false,
/// A user action, as one key typed over a selection, is under way, and has its step
in_action: bool = false,
action_stepped: bool = false,
/// Font size the CSS was built for, its ascent, and line spacing (CSS px)
font_px: f64 = 0.0,
ascent_px: f64 = 0.0,
line_px: f64 = 0.0,
/// Cached `textSize()` for the current buffer text and style
cached_size: ?Size = null,
on_finish: ?*const fn (?*anyopaque) void = null,
/// The cursor moved, or the look at it changed
on_look: ?*const fn (?*anyopaque) void = null,
owner: ?*anyopaque = null,

const Size = struct { w: f64, h: f64 };

/// The editor as it was before a step
const State = struct {
    text: [:0]u8,
    /// Every tag but the hanging indents, set anew from the text
    spans: []Span,
    /// The cursor and the selection's other end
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

/// Characters `start`..`end` have `tag`, which the tag table keeps while the editor lives
const Span = struct { tag: *c.GtkTextTag, start: c_int, end: c_int };

pub fn isActive(self: *const InlineText) bool {
    return self.view != null;
}

/// Retyping page text, whose words can be restyled one by one
pub fn isRich(self: *const InlineText) bool {
    return self.view != null and self.rich;
}

pub fn grabFocus(self: *InlineText) void {
    if (self.view) |view| _ = c.gtk_widget_grab_focus(view);
}

/// Restyle the whole text, shown in `display_rgb`; counts as a modification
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

/// Show an editor for `target`. The canvas calls `place` on every allocation, scroll and
/// redraw, which must answer with `allocate` or `hide`. Esc and Ctrl+Enter call `on_finish`.
pub fn begin(
    self: *InlineText,
    canvas: *c.GtkWidget,
    target: Target,
    initial_text: []const u8,
    /// The initial text's looks, to retype a line in; empty for the target's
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
    // A paragraph wraps within its width, as it will on the page
    const wrap = if (target.replaces) |r| r.wrap else null;
    c.gtk_text_view_set_wrap_mode(tv, if (wrap != null) c.GTK_WRAP_WORD else c.GTK_WRAP_NONE);
    if (wrap) |wr| c.gtk_text_view_set_justification(tv, justification(wr.alignment));
    c.gtk_text_view_set_left_margin(tv, 0);
    c.gtk_text_view_set_right_margin(tv, 0);
    c.gtk_text_view_set_top_margin(tv, 0);
    c.gtk_text_view_set_bottom_margin(tv, 0);

    const rich = if (target.replaces) |r| !r.recognized else false;
    const buffer = c.gtk_text_view_get_buffer(tv);
    // The editor keeps its own undo history, of restyling too
    c.gtk_text_buffer_set_enable_undo(buffer, 0);
    c.gtk_text_buffer_set_text(buffer, initial_text.ptr, @intCast(initial_text.len));
    const font_map = if (runs.len > 0) fonts.editorFontMap() else null;
    if (font_map) |map| c.gtk_widget_set_font_map(view, map);
    var styles: []RunStyle = &.{};
    if (rich) {
        styles = keepRuns(runs);
        tagRuns(buffer, runs, dark_mode);
    }
    c.gtk_text_buffer_set_modified(buffer, 0);
    var end: c.GtkTextIter = undefined;
    c.gtk_text_buffer_get_end_iter(buffer, &end);
    c.gtk_text_buffer_place_cursor(buffer, &end);

    ui.onKey(view, true, &onKeyPressed, self);
    // The view doesn't request more room as it fills, so re-place it on every edit
    ui.connect(buffer, "changed", &onBufferChanged, self);
    ui.connect(buffer, "insert-text", &onBeforeInsert, self);
    ui.connect(buffer, "delete-range", &onBeforeDelete, self);
    ui.connect(buffer, "begin-user-action", &onBeginUserAction, self);
    ui.connect(buffer, "end-user-action", &onEndUserAction, self);
    if (rich) {
        // Typed text takes the style of the text before it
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

    const first: ?Run = if (styles.len > 0) runs[0] else null;
    self.* = .{
        .canvas = canvas,
        .view = view,
        .css = css,
        .target = target,
        .family = fonts.standardFamilies(target.font),
        .run_family = if (first) |r| c.g_strdup(r.families.ptr) else null,
        .bold = if (first) |r| r.bold else false,
        .italic = if (first) |r| r.italic else false,
        .rgb = .{ toByte(display_rgb[0]), toByte(display_rgb[1]), toByte(display_rgb[2]) },
        .rich = rich,
        .runs = styles,
        .dark_mode = dark_mode,
        .on_finish = on_finish,
        .on_look = on_look,
        .owner = owner,
    };

    if (self.run_family) |f| self.family = std.mem.span(f);

    Canvas.setOverlay(canvas, view, place, owner);
    _ = c.gtk_widget_grab_focus(view);
}

/// The runs' looks, kept for the editor's life; empty if out of memory
fn keepRuns(runs: []const Run) []RunStyle {
    const out = gpa.alloc(RunStyle, runs.len) catch return &.{};
    for (out, runs, 0..) |*o, r, i| {
        const families = gpa.dupeSentinel(u8, r.families, 0) catch null;
        const name = gpa.dupeSentinel(u8, r.family_name, 0) catch null;
        if (families == null or name == null) {
            if (families) |f| gpa.free(f);
            if (name) |n| gpa.free(n);
            freeRuns(out[0..i]);
            return &.{};
        }
        o.* = .{
            .families = families.?,
            .family_name = name.?,
            .doc_font = r.doc_font,
            .family = r.family,
            .bold = r.bold,
            .italic = r.italic,
            .size = r.size,
            .color = r.color,
            .underline = r.underline,
            .strikethrough = r.strikethrough,
            .highlight = r.highlight,
        };
    }
    return out;
}

fn freeRuns(runs: []RunStyle) void {
    for (runs) |r| {
        gpa.free(r.families);
        gpa.free(r.family_name);
    }
    if (runs.len > 0) gpa.free(runs);
}

/// Tag each run of `buffer`'s text with its look
fn tagRuns(buffer: *c.GtkTextBuffer, runs: []const Run, dark_mode: bool) void {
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

fn shown(rgb: [3]f32, dark_mode: bool) [3]f32 {
    return if (dark_mode) dark.color(rgb) else rgb;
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
    // The character before, else the one after
    var from: c.GtkTextIter = undefined;
    c.gtk_text_buffer_get_iter_at_offset(buffer, &from, if (start > 0) start - 1 else end);
    const tags = c.gtk_text_iter_get_tags(&from);
    defer c.g_slist_free(tags);
    var a: c.GtkTextIter = undefined;
    var b: c.GtkTextIter = undefined;
    c.gtk_text_buffer_get_iter_at_offset(buffer, &a, start);
    c.gtk_text_buffer_get_iter_at_offset(buffer, &b, end);
    // Hanging indents are the paragraph's, which "changed" put on anew if an item changed;
    // else the text starts no item, and takes none
    const own = c.gtk_text_iter_get_tags(&a);
    defer c.g_slist_free(own);
    var node = own;
    while (node) |n| : (node = n.*.next) {
        const tag: *c.GtkTextTag = @ptrCast(@alignCast(n.*.data));
        if (!isHang(tag) or !self.hangs_tagged) c.gtk_text_buffer_remove_tag(buffer, tag, &a, &b);
    }
    node = tags;
    while (node) |n| : (node = n.*.next) {
        const tag: *c.GtkTextTag = @ptrCast(@alignCast(n.*.data));
        if (!isHang(tag)) c.gtk_text_buffer_apply_tag(buffer, tag, &a, &b);
    }
    // Typed where a style was chosen with nothing selected
    if (self.pending_at == start) {
        for (self.pending, pending_kinds) |tag, kind| if (tag) |t| self.tagRange(kind, t, start, end);
        self.pending_at = end;
    }
    // Tagging invalidates iterators; later handlers expect it at the inserted text's end
    c.gtk_text_buffer_get_iter_at_offset(buffer, location, end);
}

fn onMarkSet(buffer: *c.GtkTextBuffer, at: *const c.GtkTextIter, mark: *c.GtkTextMark, userdata: ?*anyopaque) callconv(.c) void {
    const self: *InlineText = ui.cast(*InlineText, userdata orelse return);
    if (mark != c.gtk_text_buffer_get_insert(buffer) and mark != c.gtk_text_buffer_get_selection_bound(buffer)) return;
    // A style chosen for typing holds only where it was chosen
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
    // Selected again, as it was
    c.gtk_text_buffer_get_iter_at_offset(buf, &a, kept[0]);
    c.gtk_text_buffer_get_iter_at_offset(buf, &b, kept[1]);
    c.gtk_text_buffer_select_range(buf, &b, &a);
}

/// Tell the owner the look changed, once, after the change under way has its tags
fn notifyLook(self: *InlineText) void {
    if (self.view == null or self.look_later) return;
    self.look_later = true;
    _ = c.g_idle_add_full(c.G_PRIORITY_HIGH_IDLE, &onLookIdle, self, null);
}

fn onLookIdle(userdata: ?*anyopaque) callconv(.c) c.gboolean {
    const self: *InlineText = ui.cast(*InlineText, userdata.?);
    self.look_later = false;
    if (self.view == null) return 0;
    if (self.on_look) |f| f(self.owner);
    return 0;
}

fn clearPending(self: *InlineText) void {
    self.pending_at = -1;
    self.pending = @splat(null);
}

/// Place the text's top-left at widget (x, y), rotated clockwise by `rotation_deg` with the page
pub fn allocate(self: *InlineText, x: f64, y: f64, font_px: f64, rotation_deg: i32) void {
    const view = self.view orelse return;
    if (font_px <= 0.0) return self.hide();
    c.gtk_widget_set_child_visible(view, 1);
    if (@abs(font_px - self.font_px) > 0.001) self.applyStyle(font_px);

    const size = self.textSize();
    // Room for the caret, and a visible box while empty
    const width: c_int = @intFromFloat(@ceil(if (self.wrapPx()) |wp| wp.width else if (self.alignedLinePx()) |band| @max(band, size.w + 2.0) else @max(size.w + 2.0, font_px * 0.5)));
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
    if (self.view == null) return null;
    const buf = self.textBuffer();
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
    var names: std.ArrayList([:0]u8) = .empty;
    const styles = if (self.rich) self.charStyles(allocator, &names) catch null else null;
    const alignment = self.alignment;
    const spacing = self.spacing;
    self.cancel(true);

    const text = allocator.dupeSentinel(u8, std.mem.span(raw), 0) catch {
        if (styles) |s| allocator.free(s);
        for (names.items) |n| allocator.free(n);
        names.deinit(allocator);
        return null;
    };
    return .{
        .target = target,
        .text = text,
        .modified = modified,
        .width_pt = width_pt,
        .height_pt = height_pt,
        .styles = styles,
        .names = names.toOwnedSlice(allocator) catch &.{},
        .alignment = alignment,
        .spacing = spacing,
    };
}

/// Pass `detach` false when the canvas is being destroyed
pub fn cancel(self: *InlineText, detach: bool) void {
    const view = self.view orelse return;
    if (self.run_family) |f| c.g_free(f);
    freeRuns(self.runs);
    self.steps.deinit(gpa);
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

fn textBuffer(self: *const InlineText) *c.GtkTextBuffer {
    return c.gtk_text_view_get_buffer(ui.cast(*c.GtkTextView, self.view.?)).?;
}

/// Rebuild the style and layout at the next placement, and count it as a modification
fn changed(self: *InlineText) void {
    self.font_px = 0.0;
    self.cached_size = null;
    c.gtk_text_buffer_set_modified(self.textBuffer(), 1);
    if (self.canvas) |canvas| Canvas.queueDraw(canvas);
}

// ---------------- Restyling words ----------------

/// The tag changing `kind` to `value`, made the first time
fn changeTag(self: *InlineText, kind: Kind, value: []const u8) ?*c.GtkTextTag {
    const table = c.gtk_text_buffer_get_tag_table(self.textBuffer());
    var name_buf: [256]u8 = undefined;
    const name = std.fmt.bufPrintSentinel(&name_buf, "tpz:{c}:{s}", .{ @backingInt(kind), value }, 0) catch return null;
    if (c.gtk_text_tag_table_lookup(table, name.ptr)) |tag| return tag;
    const tag = c.gtk_text_tag_new(name.ptr) orelse return null;
    defer c.g_object_unref(tag);
    const obj = ui.cast(*c.GObject, tag);
    switch (kind) {
        .family => {
            var families_buf: [512]u8 = undefined;
            var value_buf: [256]u8 = undefined;
            const value_z = std.fmt.bufPrintSentinel(&value_buf, "{s}", .{value}, 0) catch return null;
            const families: [*:0]const u8 = switch (parseFamily(value_z)) {
                .standard => |f| fonts.standardFamilies(f).ptr,
                // A run's own font if it is that family, else the installed one
                .named => |n| for (self.runs) |r| {
                    if (std.mem.eql(u8, r.family_name, n)) break r.families.ptr;
                } else (std.fmt.bufPrintSentinel(&families_buf, "{s}, {s}", .{ n, fonts.standardFamilies(.sans) }, 0) catch return null).ptr,
                // In its faces as the document embeds them, or installed
                .document => |id| if (fonts.docFamilyOf(self.doc_families, id)) |i| self.doc_families[i].families.ptr else fonts.standardFamilies(self.target.font).ptr,
            };
            c.g_object_set(obj, "family", families, @as(?*anyopaque, null));
        },
        .size => {
            const size = std.fmt.parseFloat(f32, value) catch return null;
            c.g_object_set(obj, "scale", @as(f64, size / self.target.font_size), @as(?*anyopaque, null));
        },
        .color => {
            const fg = ui.rgba(shown(parseRgb(value) orelse return null, self.dark_mode));
            c.g_object_set(obj, "foreground-rgba", &fg, @as(?*anyopaque, null));
        },
        .bold => c.g_object_set(obj, "weight", @as(c_int, if (isOn(value)) c.PANGO_WEIGHT_BOLD else c.PANGO_WEIGHT_NORMAL), @as(?*anyopaque, null)),
        .italic => c.g_object_set(obj, "style", @as(c_int, if (isOn(value)) c.PANGO_STYLE_ITALIC else c.PANGO_STYLE_NORMAL), @as(?*anyopaque, null)),
        .underline => c.g_object_set(obj, "underline", @as(c_int, if (isOn(value)) c.PANGO_UNDERLINE_SINGLE else c.PANGO_UNDERLINE_NONE), @as(?*anyopaque, null)),
        .strikethrough => c.g_object_set(obj, "strikethrough", @as(c_int, @intFromBool(isOn(value))), @as(?*anyopaque, null)),
        .highlight => {
            // None hides a run's own
            const bg: c.GdkRGBA = if (parseRgb(value)) |rgb| ui.rgba(shown(rgb, self.dark_mode)) else .{ .red = 0, .green = 0, .blue = 0, .alpha = 0 };
            c.g_object_set(obj, "background-rgba", &bg, @as(?*anyopaque, null));
        },
    }
    c.g_object_set_data(obj, "tpz-kind", @ptrFromInt(@backingInt(kind)));
    c.g_object_set_data_full(obj, "tpz-value", c.g_strndup(value.ptr, value.len), &c.g_free);
    if (c.gtk_text_tag_table_add(table, tag) == 0) return null;
    return tag;
}

/// A change tag's kind and value
fn changeOf(tag: *c.GtkTextTag) ?struct { kind: Kind, value: [:0]const u8 } {
    const obj = ui.cast(*c.GObject, tag);
    const kind = @intFromPtr(c.g_object_get_data(obj, "tpz-kind"));
    if (kind == 0) return null;
    const value: [*:0]const u8 = @ptrCast(c.g_object_get_data(obj, "tpz-value") orelse return null);
    return .{ .kind = @fromBackingInt(@intCast(@as(u8, @intCast(kind)))), .value = std.mem.span(value) };
}

fn isOn(value: []const u8) bool {
    return std.mem.eql(u8, value, "1");
}

fn parseFamily(value: [:0]const u8) Family {
    if (value.len == 2 and value[0] == 's' and value[1] >= '0' and value[1] <= '2') return .{ .standard = @fromBackingInt(@intCast(value[1] - '0')) };
    if (value.len > 1 and value[0] == 'd') if (std.fmt.parseInt(i32, value[1..], 10)) |id| return .{ .document = id } else |_| {};
    return .{ .named = value[@min(1, value.len)..] };
}

/// "rrggbb", else null for none
fn parseRgb(value: []const u8) ?[3]f32 {
    if (value.len != 6) return null;
    var rgb: [3]f32 = undefined;
    for (&rgb, 0..) |*v, i| v.* = @as(f32, @floatFromInt(std.fmt.parseInt(u8, value[i * 2 ..][0..2], 16) catch return null)) / 255.0;
    return rgb;
}

fn rgbValue(buf: *[6]u8, rgb: [3]f32) []const u8 {
    return std.fmt.bufPrint(buf, "{x:0>2}{x:0>2}{x:0>2}", .{ toByte(rgb[0]), toByte(rgb[1]), toByte(rgb[2]) }) catch unreachable;
}

/// Take `kind`'s other changes off characters `start`..`end`, then put `tag` on
fn tagRange(self: *InlineText, kind: Kind, tag: *c.GtkTextTag, start: c_int, end: c_int) void {
    const buf = self.textBuffer();
    var ctx: RemoveKind = .{ .buffer = buf, .kind = kind, .start = start, .end = end };
    c.gtk_text_tag_table_foreach(c.gtk_text_buffer_get_tag_table(buf), &RemoveKind.each, &ctx);
    var a: c.GtkTextIter = undefined;
    var b: c.GtkTextIter = undefined;
    c.gtk_text_buffer_get_iter_at_offset(buf, &a, start);
    c.gtk_text_buffer_get_iter_at_offset(buf, &b, end);
    c.gtk_text_buffer_apply_tag(buf, tag, &a, &b);
}

const RemoveKind = struct {
    buffer: *c.GtkTextBuffer,
    kind: Kind,
    start: c_int,
    end: c_int,

    fn each(tag: ?*c.GtkTextTag, data: ?*anyopaque) callconv(.c) void {
        const self: *RemoveKind = @ptrCast(@alignCast(data.?));
        const change = changeOf(tag.?) orelse return;
        if (change.kind != self.kind) return;
        var a: c.GtkTextIter = undefined;
        var b: c.GtkTextIter = undefined;
        c.gtk_text_buffer_get_iter_at_offset(self.buffer, &a, self.start);
        c.gtk_text_buffer_get_iter_at_offset(self.buffer, &b, self.end);
        c.gtk_text_buffer_remove_tag(self.buffer, tag, &a, &b);
    }
};

/// The selection's characters; else all, if `all`, or null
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

/// Change `kind` to `value` for the selection, else all the text
fn restyleSelectedOrAll(self: *InlineText, kind: Kind, value: []const u8) void {
    if (!self.isRich()) return;
    const range = self.selected(true).?;
    const tag = self.changeTag(kind, value) orelse return;
    self.step();
    self.tagRange(kind, tag, range[0], range[1]);
    self.changed();
}

/// Change `kind` to `value` for the selection, else for the text typed next
fn restyleSelectedOrNext(self: *InlineText, kind: Kind, value: []const u8) void {
    if (!self.isRich()) return;
    const tag = self.changeTag(kind, value) orelse return;
    if (self.selected(false)) |range| {
        self.step();
        self.tagRange(kind, tag, range[0], range[1]);
        self.changed();
        return;
    }
    var at: c.GtkTextIter = undefined;
    c.gtk_text_buffer_get_iter_at_mark(self.textBuffer(), &at, c.gtk_text_buffer_get_insert(self.textBuffer()));
    const offset = c.gtk_text_iter_get_offset(&at);
    if (self.pending_at != offset) self.clearPending();
    self.pending_at = offset;
    const i = std.mem.findScalar(Kind, &pending_kinds, kind).?;
    self.pending[i] = tag;
}

pub fn setFamily(self: *InlineText, family: Family) void {
    var buf: [200]u8 = undefined;
    const value = switch (family) {
        .standard => |f| std.fmt.bufPrint(&buf, "s{d}", .{@backingInt(f)}) catch return,
        .named => |n| std.fmt.bufPrint(&buf, "n{s}", .{n}) catch return,
        .document => |id| std.fmt.bufPrint(&buf, "d{d}", .{id}) catch return,
    };
    self.restyleSelectedOrAll(.family, value);
}

pub fn setSize(self: *InlineText, size_pt: f32) void {
    var buf: [32]u8 = undefined;
    self.restyleSelectedOrAll(.size, std.fmt.bufPrint(&buf, "{d:.2}", .{size_pt}) catch return);
}

pub fn setColor(self: *InlineText, rgb: [3]f32) void {
    var buf: [6]u8 = undefined;
    self.restyleSelectedOrAll(.color, rgbValue(&buf, rgb));
}

pub fn setDecoration(self: *InlineText, d: Decoration, on: bool) void {
    self.restyleSelectedOrNext(.of(d), if (on) "1" else "0");
}

/// Turn `d` off if the selection, or the text typed next, has it, else on
pub fn toggleDecoration(self: *InlineText, d: Decoration) void {
    const now = self.look() orelse return;
    self.setDecoration(d, !now.decorated(d));
}

/// Null for none
pub fn setHighlight(self: *InlineText, rgb: ?[3]f32) void {
    var buf: [6]u8 = undefined;
    self.restyleSelectedOrNext(.highlight, if (rgb) |v| rgbValue(&buf, v) else "none");
}

pub fn setAlignment(self: *InlineText, alignment: Alignment) void {
    if (!self.isRich()) return;
    self.step();
    self.alignment = alignment;
    self.showAlignment();
    self.changed();
}

/// Lay the text out as `alignment` aligns it, else as found
fn showAlignment(self: *InlineText) void {
    const tv = ui.cast(*c.GtkTextView, self.view.?);
    const wrap = if (self.target.replaces) |r| r.wrap else null;
    const alignment = self.alignment orelse if (wrap) |w| w.alignment else .left;
    c.gtk_text_view_set_justification(tv, justification(alignment));
    // A line aligns within its band, which wrapping lays out
    if (wrap == null) c.gtk_text_view_set_wrap_mode(tv, if (alignment == .left) c.GTK_WRAP_NONE else c.GTK_WRAP_WORD);
}

/// In ems of the largest text
pub fn setSpacing(self: *InlineText, spacing: f32) void {
    if (!self.isRich()) return;
    self.step();
    self.spacing = spacing;
    self.changed();
}

/// Turn the paragraphs the selection or the cursor touches into `kind` items, or back
pub fn toggleList(self: *InlineText, kind: lists.Kind) void {
    if (!self.isRich()) return;
    const range = self.selected(false) orelse caret: {
        const at = self.caret();
        break :caret [2]c_int{ at, at };
    };
    const text = self.codepoints() orelse return;
    defer gpa.free(text);
    const edits = lists.toggle(gpa, text, @intCast(range[0]), @intCast(range[1]), kind) catch return;
    defer gpa.free(edits);
    // Markers and numbers, one step
    self.step();
    self.quiet = true;
    defer self.quiet = false;
    self.applyEdits(edits);
    self.renumber();
    self.changed();
}

fn caret(self: *InlineText) c_int {
    var at: c.GtkTextIter = undefined;
    c.gtk_text_buffer_get_iter_at_mark(self.textBuffer(), &at, c.gtk_text_buffer_get_insert(self.textBuffer()));
    return c.gtk_text_iter_get_offset(&at);
}

/// Renumber the numbered items about the selection or the cursor
fn renumber(self: *InlineText) void {
    const at = self.caret();
    const sel = self.selected(false) orelse [2]c_int{ at, at };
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

/// The kind of list item the paragraph at `at` is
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

/// The buffer's text, a character each; null if out of memory
fn codepoints(self: *InlineText) ?[]u21 {
    var a: c.GtkTextIter = undefined;
    var b: c.GtkTextIter = undefined;
    c.gtk_text_buffer_get_bounds(self.textBuffer(), &a, &b);
    return codepointsIn(&a, &b);
}

/// Text `a`..`b`, a character each; null if out of memory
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

/// One character's look, as its tags give it
const CharLook = struct {
    family: Family,
    size: f32,
    color: [3]f32,
    bold: bool = false,
    italic: bool = false,
    underline: bool = false,
    strikethrough: bool = false,
    highlight: ?[3]f32 = null,
};

fn charLook(self: *const InlineText, at: *const c.GtkTextIter) CharLook {
    const t = self.target;
    var l: CharLook = .{ .family = .{ .standard = t.font }, .size = t.font_size, .color = t.color };
    const tags = c.gtk_text_iter_get_tags(at);
    defer c.g_slist_free(tags);
    var node = tags;
    // Lowest priority first: changes come after the runs
    while (node) |n| : (node = n.*.next) {
        const tag: *c.GtkTextTag = @ptrCast(@alignCast(n.*.data));
        const run = @intFromPtr(c.g_object_get_data(ui.cast(*c.GObject, tag), "tpz-run"));
        if (run > 0 and run <= self.runs.len) {
            const r = self.runs[run - 1];
            const family: Family = if (r.doc_font > 0) .{ .document = r.doc_font } else .{ .named = r.family_name };
            l = .{ .family = family, .size = r.size, .color = r.color, .bold = r.bold, .italic = r.italic, .underline = r.underline, .strikethrough = r.strikethrough, .highlight = r.highlight };
            continue;
        }
        if (changeOf(tag)) |ch| applyChange(&l, ch.kind, ch.value);
    }
    return l;
}

fn applyChange(l: *CharLook, kind: Kind, value: [:0]const u8) void {
    switch (kind) {
        .family => l.family = parseFamily(value),
        .size => l.size = std.fmt.parseFloat(f32, value) catch l.size,
        .color => l.color = parseRgb(value) orelse l.color,
        .bold => l.bold = isOn(value),
        .italic => l.italic = isOn(value),
        .underline => l.underline = isOn(value),
        .strikethrough => l.strikethrough = isOn(value),
        .highlight => l.highlight = parseRgb(value),
    }
}

/// How the selection, else the text typed next, looks; null unless retyping page text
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
        // A decoration shows on if all of it has it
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
        // The character before, which typed text takes after
        var probe: c.GtkTextIter = undefined;
        c.gtk_text_buffer_get_iter_at_offset(buf, &probe, if (at > 0) at - 1 else 0);
        first = self.charLook(&probe);
        if (self.pending_at == at) for (self.pending) |tag| if (tag) |t| if (changeOf(t)) |ch| applyChange(&first, ch.kind, ch.value);
    }
    const r = self.target.replaces.?;
    return .{
        .family = first.family,
        .size = first.size,
        .color = first.color,
        .bold = first.bold,
        .italic = first.italic,
        .underline = first.underline,
        .strikethrough = first.strikethrough,
        .highlight = first.highlight,
        .alignment = self.alignment orelse if (r.wrap) |w| w.alignment else .left,
        .spacing = self.spacing orelse r.spacing,
        .list = self.listKindAt(at),
    };
}

/// One change for each character, as their tags give them; null if none changed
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
            const ch = changeOf(@ptrCast(@alignCast(n.*.data))) orelse continue;
            any = true;
            switch (ch.kind) {
                .family => style.family = switch (parseFamily(ch.value)) {
                    .standard => |f| .{ .standard = f },
                    .named => |name| .{ .named = try keepName(allocator, names, name) },
                    .document => |id| .{ .document = id },
                },
                .size => style.size = std.fmt.parseFloat(f32, ch.value) catch null,
                .color => style.color = parseRgb(ch.value),
                .bold => style.bold = isOn(ch.value),
                .italic => style.italic = isOn(ch.value),
                .underline => style.underline = isOn(ch.value),
                .strikethrough => style.strikethrough = isOn(ch.value),
                .highlight => style.highlight = @as(?[3]f32, parseRgb(ch.value)),
            }
        }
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

// ---------------- Layout ----------------

/// Tag list items with a hanging indent, their marker's width, so lines wrap under their
/// text, as a negative indent indents the lines after the first; unless `force`, only if
/// an item, its width or its paragraph's end changed. Returns whether any did.
fn updateHangs(self: *InlineText, force: bool) bool {
    if (!self.rich or self.font_px <= 0.0) return false;
    const view = self.view orelse return false;
    const buf = self.textBuffer();
    const text = self.codepoints() orelse return false;
    defer gpa.free(text);
    const items = lists.markers(gpa, text) catch return false;
    defer gpa.free(items);
    const widths = gpa.alloc(c_int, items.len) catch return false;
    defer gpa.free(widths);
    var hash: std.hash.Wyhash = .init(0);
    for (items, widths) |m, *width| {
        var a: c.GtkTextIter = undefined;
        var b: c.GtkTextIter = undefined;
        c.gtk_text_buffer_get_iter_at_offset(buf, &a, @intCast(m[0]));
        c.gtk_text_buffer_get_iter_at_offset(buf, &b, @intCast(m[1]));
        width.* = @intFromFloat(@round(self.measure(view, &a, &b, null).w));
        // Text typed in it, or joined to it, takes its indent
        const end = std.mem.findScalarPos(u21, text, m[1], '\n') orelse text.len;
        hash.update(std.mem.asBytes(&m));
        hash.update(std.mem.asBytes(&end));
        hash.update(std.mem.asBytes(width));
    }
    const sum = hash.final();
    if (!force and sum == self.hangs_hash) return false;
    self.hangs_hash = sum;

    // Paragraph indents are no change to the text
    const modified = c.gtk_text_buffer_get_modified(buf);
    defer c.gtk_text_buffer_set_modified(buf, modified);
    const table = c.gtk_text_buffer_get_tag_table(buf);
    c.gtk_text_tag_table_foreach(table, &removeHang, buf);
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
        // The whole paragraph, its line break too
        c.gtk_text_buffer_get_iter_at_offset(buf, &b, @intCast(m[0]));
        if (c.gtk_text_iter_ends_line(&b) == 0) _ = c.gtk_text_iter_forward_to_line_end(&b);
        _ = c.gtk_text_iter_forward_char(&b);
        c.gtk_text_buffer_get_iter_at_offset(buf, &a, @intCast(m[0]));
        c.gtk_text_buffer_apply_tag(buf, tag, &a, &b);
    }
    return true;
}

/// Update the hanging indents once the layout in progress is done, as tagging changes it
fn updateHangsLater(self: *InlineText) void {
    if (self.hangs_later or !self.rich) return;
    self.hangs_later = true;
    _ = c.g_idle_add(&onHangsIdle, self);
}

fn onHangsIdle(userdata: ?*anyopaque) callconv(.c) c.gboolean {
    const self: *InlineText = ui.cast(*InlineText, userdata.?);
    self.hangs_later = false;
    if (self.updateHangs(false)) {
        self.cached_size = null;
        if (self.canvas) |canvas| Canvas.queueDraw(canvas);
    }
    return 0;
}

fn isHang(tag: *c.GtkTextTag) bool {
    return c.g_object_get_data(ui.cast(*c.GObject, tag), "tpz-hang") != null;
}

fn hangOf(at: *const c.GtkTextIter) c_int {
    const tags = c.gtk_text_iter_get_tags(at);
    defer c.g_slist_free(tags);
    var node = tags;
    while (node) |n| : (node = n.*.next) {
        const width = @intFromPtr(c.g_object_get_data(@ptrCast(@alignCast(n.*.data)), "tpz-hang"));
        if (width > 0) return @intCast(width);
    }
    return 0;
}

fn removeHang(tag: ?*c.GtkTextTag, data: ?*anyopaque) callconv(.c) void {
    if (!isHang(tag.?)) return;
    const buf: *c.GtkTextBuffer = @ptrCast(@alignCast(data.?));
    var a: c.GtkTextIter = undefined;
    var b: c.GtkTextIter = undefined;
    c.gtk_text_buffer_get_bounds(buf, &a, &b);
    c.gtk_text_buffer_remove_tag(buf, tag, &a, &b);
}

/// A line's width in CSS px when it aligns other than left, as its band is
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
    const line_height = if (self.spacing) |s|
        // In ems of the largest text, as the page will space it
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

/// Pango's comma-separated `families` as a CSS font-family value: each a quoted string
/// but the generic ones, as a name such as "Tpz Document Font 3" is no CSS identifier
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

/// The largest text's size over the base size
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

/// Text `a`..`b` laid out as the view does, in CSS px: its width, and its line count,
/// within `width` if given
fn measure(self: *const InlineText, view: *c.GtkWidget, a: *const c.GtkTextIter, b: *const c.GtkTextIter, width: ?f64) struct { w: f64, lines: usize } {
    const text = c.gtk_text_iter_get_text(a, b);
    defer c.g_free(text);
    const pl = c.pango_layout_new(c.gtk_widget_get_pango_context(view));
    defer c.g_object_unref(pl);
    const desc = self.fontDescription();
    defer c.pango_font_description_free(desc);
    c.pango_layout_set_font_description(pl, desc);
    c.pango_layout_set_text(pl, text, -1);
    if (width) |wd| {
        c.pango_layout_set_width(pl, @intFromFloat(wd * c.PANGO_SCALE));
        c.pango_layout_set_wrap(pl, c.PANGO_WRAP_WORD);
        // A list item's lines wrap under its text, others start at the paragraph's indent
        const hang = hangOf(a);
        const indent: f64 = if (hang > 0) -@as(f64, @floatFromInt(hang)) else if (self.wrapPx()) |wp| wp.indent else 0.0;
        c.pango_layout_set_indent(pl, @intFromFloat(indent * c.PANGO_SCALE));
    }
    const attrs = tagAttributes(a, b);
    defer c.pango_attr_list_unref(attrs);
    c.pango_layout_set_attributes(pl, attrs);
    var w: c_int = 0;
    var h: c_int = 0;
    c.pango_layout_get_pixel_size(pl, &w, &h);
    return .{ .w = @floatFromInt(w), .lines = @intCast(@max(1, c.pango_layout_get_line_count(pl))) };
}

/// Typed text size in CSS px: widest line, and line count at MuPDF's spacing
fn textSize(self: *InlineText) Size {
    const view = self.view orelse return .{ .w = 0.0, .h = 0.0 };
    if (self.font_px <= 0.0) return .{ .w = 0.0, .h = 0.0 };
    if (self.cached_size) |size| return size;
    const buf = self.textBuffer();
    const width: ?f64 = if (self.wrapPx()) |wp| wp.width else null;
    // Paragraph by paragraph, as each has its own indent
    var w: f64 = 0.0;
    var lines: usize = 0;
    var start: c.GtkTextIter = undefined;
    c.gtk_text_buffer_get_start_iter(buf, &start);
    while (true) {
        var end = start;
        if (c.gtk_text_iter_ends_line(&end) == 0) _ = c.gtk_text_iter_forward_to_line_end(&end);
        const m = self.measure(view, &start, &end, width);
        w = @max(w, m.w);
        lines += m.lines;
        const line = c.gtk_text_iter_get_line(&start);
        if (c.gtk_text_iter_forward_line(&start) == 0) {
            // An empty last line, after a line break
            if (c.gtk_text_iter_get_line(&start) != line) lines += 1;
            break;
        }
    }
    const size: Size = .{ .w = w, .h = @as(f64, @floatFromInt(@max(1, lines))) * self.line_px };
    self.cached_size = size;
    return size;
}

/// The tags' fonts and sizes over `a`..`b` as Pango attributes, from `a`
fn tagAttributes(a: *const c.GtkTextIter, b: *const c.GtkTextIter) *c.PangoAttrList {
    const attrs = c.pango_attr_list_new().?;
    var it = a.*;
    var byte: c_uint = 0;
    while (c.gtk_text_iter_compare(&it, b) < 0) {
        var next = it;
        _ = c.gtk_text_iter_forward_to_tag_toggle(&next, null);
        if (c.gtk_text_iter_compare(&next, b) > 0) next = b.*;
        const seg = c.gtk_text_iter_get_text(&it, &next);
        const len: c_uint = @intCast(std.mem.len(seg));
        c.g_free(seg);
        const tags = c.gtk_text_iter_get_tags(&it);
        defer c.g_slist_free(tags);
        var node = tags;
        // Lowest priority first, so the last inserted wins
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

fn onBufferChanged(_: *c.GtkTextBuffer, userdata: ?*anyopaque) callconv(.c) void {
    const self: *InlineText = ui.cast(*InlineText, userdata orelse return);
    self.cached_size = null;
    self.hangs_tagged = self.updateHangs(false);
    if (self.canvas) |canvas| Canvas.queueDraw(canvas);
    // Undo may have become possible
    if (!self.quiet) self.notifyLook();
}

// ---------------- Undo ----------------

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

/// Start a step that isn't typing: keep the editor as it is, to go back to
fn step(self: *InlineText) void {
    self.typing.reset();
    self.record();
}

fn record(self: *InlineText) void {
    self.steps.push(gpa, self.capture() orelse return);
}

/// Typing that `starts` a step takes one, unless the user action it is part of has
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

/// The editor as it is now; null if out of memory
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
            if (isHang(tag)) continue;
            // Continuing its span before, else a new one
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

/// The cursor and the selection's other end, as kept while the toolbar has the focus
fn selectionEnds(self: *InlineText) [2]c_int {
    if (self.kept) |kept| if (c.gtk_widget_has_focus(self.view.?) == 0) return .{ kept[1], kept[0] };
    const buf = self.textBuffer();
    var a: c.GtkTextIter = undefined;
    var b: c.GtkTextIter = undefined;
    c.gtk_text_buffer_get_iter_at_mark(buf, &a, c.gtk_text_buffer_get_insert(buf));
    c.gtk_text_buffer_get_iter_at_mark(buf, &b, c.gtk_text_buffer_get_selection_bound(buf));
    return .{ c.gtk_text_iter_get_offset(&a), c.gtk_text_iter_get_offset(&b) };
}

/// Put the editor back as `s` was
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
    // The hanging indents go on anew with the layout
    self.hangs_hash = 0;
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
    // The editor's own history, which the document's takes as one step when it closes
    if (ctrl and (state & c.GDK_ALT_MASK) == 0) switch (c.gdk_keyval_to_lower(keyval)) {
        c.GDK_KEY_z => {
            if (shift) self.redo() else self.undo();
            return 1;
        },
        c.GDK_KEY_y => if (!shift) {
            self.redo();
            return 1;
        },
        else => {},
    };
    if (!self.isRich()) return 0;
    const plain = (state & (c.GDK_CONTROL_MASK | c.GDK_ALT_MASK | c.GDK_SHIFT_MASK | c.GDK_SUPER_MASK)) == 0;
    if (ctrl and (state & c.GDK_ALT_MASK) == 0) {
        const decoration: ?Decoration = switch (c.gdk_keyval_to_lower(keyval)) {
            c.GDK_KEY_b => if (shift) null else .bold,
            c.GDK_KEY_i => if (shift) null else .italic,
            c.GDK_KEY_u => if (shift) null else .underline,
            c.GDK_KEY_x => if (shift) .strikethrough else null,
            else => null,
        };
        if (decoration) |d| {
            self.toggleDecoration(d);
            self.notifyLook();
            return 1;
        }
        return 0;
    }
    // In a list, Enter starts the next item and Backspace takes the marker off
    if (plain and (enter or keyval == c.GDK_KEY_BackSpace) and self.selected(false) == null) {
        const text = self.codepoints() orelse return 0;
        defer gpa.free(text);
        const at: usize = @intCast(self.caret());
        const edit = (if (enter) lists.enter(text, at) else lists.backspace(text, at)) orelse return 0;
        self.step();
        self.quiet = true;
        self.applyEdits(&.{edit});
        self.renumber();
        self.quiet = false;
        self.changed();
        self.notifyLook();
        return 1;
    }
    return 0;
}

fn toByte(v: f32) u8 {
    return @intFromFloat(@round(std.math.clamp(v, 0.0, 1.0) * 255.0));
}
