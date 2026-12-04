//! Annotating: the tool in use and the style it gives new annotations, the selected
//! annotation (restyled, moved, resized, turned or deleted), text typed on the page,
//! drawings in progress, areas marked for redaction and applying them, form fields, and undo.
const AnnotEditor = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const c = @import("c");

const Document = @import("Document.zig");
const PageAnnot = Document.PageAnnot;
const AnnotType = Document.AnnotType;
const AnnotRef = Document.AnnotRef;
const Matrix = Document.Matrix;
const SelectionRect = Document.SelectionRect;
const Layout = @import("Layout.zig");
const geometry = @import("geometry.zig");
const PointPt = geometry.PointPt;
const Window = @import("Window.zig");
pub const Bar = @import("AnnotEditor/Bar.zig");
const Ink = @import("AnnotEditor/Ink.zig");
const InlineText = @import("AnnotEditor/InlineText.zig");
const FieldEditor = @import("AnnotEditor/FieldEditor.zig");
const Comments = @import("AnnotEditor/Comments.zig");
pub const MarkupPicker = @import("AnnotEditor/MarkupPicker.zig");
const Canvas = @import("Canvas.zig");
const dark = @import("dark.zig");
const dialogs = @import("dialogs.zig");
const draw = @import("draw.zig");
const keymap = @import("keymap.zig");
const settings = @import("settings.zig");
const ui = @import("ui.zig");
const cast = ui.cast;

pub const Tool = Bar.Tool;

/// Edits to the selected annotation that a quick repeat folds into the same undo step
const EditKind = enum { move, restyle };

/// Font sizes a text annotation can be given (pt), as in the toolbar
const MIN_FONT_PT = 6.0;
const MAX_FONT_PT = 300.0;

/// How long after one edit a like one still joins its undo step
const EDIT_MERGE_US = 2_000_000;

/// The standard fonts MuPDF draws text annotations with, in the toolbar's family order
/// (Sans, Serif, Mono). It draws any other font name in Helvetica.
const FONT_NAMES = [_][]const u8{ "Helv", "TiRo", "Cour" };

/// Strokes this close (pt) to a drawing in progress join it
const INK_GROUP_PROXIMITY_PT: f32 = 80.0;

/// The pointer must move this far (px) before a press becomes a drag
const DRAG_THRESHOLD_PX = 4.0;

/// What a drag on a selected annotation does
const TransformKind = enum { move, resize, rotate };

/// Where on the selection a press lands: one of its corners (clockwise on screen from the
/// top-left), the middle of one of its sides (clockwise from the top), or the rotation knob
pub const SelectionHandle = union(enum) { corner: u2, edge: u2, rotate };

/// Selection handles' size and reach on screen (px)
const HANDLE_SIZE = 7.0;
const HANDLE_REACH = 7.0;
/// Distance of the rotation knob above the selection (px)
const ROTATE_KNOB_GAP = 22.0;
/// Room between an annotation and its selection outline (px)
const SELECTION_PAD = 3.0;

const ACCENT = [3]f32{ 0.21, 0.52, 0.89 };

/// Text or a box being marked for redaction
pub const REDACT_FILL = [4]f32{ 0.0, 0.0, 0.0, 0.3 };
const REDACT_BORDER = [4]f32{ 0.88, 0.11, 0.14, 1.0 };
/// A box narrower or lower than this (pt) is taken for a slip, not a mark
const MIN_REDACT_PT = 2.0;

/// Top-most annotation under a viewport point. `annot.contents` is borrowed from the
/// document's annotation cache and is invalidated by the next edit of that page.
pub const AnnotHit = struct { page_index: usize, annot: PageAnnot };

/// An annotation being moved, resized or rotated with the pointer. A picture of it follows
/// the pointer while the page is drawn without it; once applied, the picture stays where
/// it landed until the page has been drawn again with the change.
const Transform = struct {
    ref: AnnotRef,
    /// The page a move takes it to, which the pointer may have dragged it onto; the rest
    /// stay on `ref`'s page
    page: usize,
    annot_type: AnnotType,
    kind: TransformKind,
    /// The annotation's rectangle and font size when the drag began
    rect: SelectionRect,
    font_size: f32,
    /// Pointer at the start: page points to move or resize, widget pixels to rotate
    start: PointPt,
    /// Resize: the corner staying put and the one dragged (page points), and the page axes
    /// that scale: both from a corner, one from a side
    anchor: PointPt = .{ .x = 0.0, .y = 0.0 },
    corner: PointPt = .{ .x = 0.0, .y = 0.0 },
    axes: enum { both, x, y } = .both,
    dx: f32 = 0.0,
    dy: f32 = 0.0,
    sx: f32 = 1.0,
    sy: f32 = 1.0,
    /// Clockwise on screen
    angle: f32 = 0.0,
    /// Set once the pointer moved past the drag threshold
    active: bool = false,
    /// Applied, and drawn until the page shows the result
    applied: bool = false,
    texture: ?draw.Texture = null,

    /// Where the annotation's rectangle is now (points on `page`), before any rotation
    fn currentRect(t: Transform) SelectionRect {
        return switch (t.kind) {
            .move => t.rect.offset(t.dx, t.dy),
            .resize => blk: {
                const a = t.anchor;
                const x0 = a.x + (t.rect.x0 - a.x) * t.sx;
                const x1 = a.x + (t.rect.x1 - a.x) * t.sx;
                const y0 = a.y + (t.rect.y0 - a.y) * t.sy;
                const y1 = a.y + (t.rect.y1 - a.y) * t.sy;
                break :blk .{ .x0 = @min(x0, x1), .y0 = @min(y0, y1), .x1 = @max(x0, x1), .y1 = @max(y0, y1) };
            },
            .rotate => t.rect,
        };
    }

    /// Being dragged, not yet applied
    fn dragging(t: Transform) bool {
        return !t.applied;
    }
};

/// The corners of a polygon placed so far, on one page
const PolygonDraft = struct {
    page: usize,
    points: [MAX_CORNERS]PointPt = undefined,
    n: usize = 0,

    const MAX_CORNERS = 256;

    fn corners(self: *const PolygonDraft) []const PointPt {
        return self.points[0..self.n];
    }
};

tool: Tool = .select,
highlight_color: [3]f32 = MarkupPicker.colors[0],
/// How the menu of selected text last marked it
markup_kind: Document.Markup = .highlight,
/// Where the Image tool was clicked, for the image to go once chosen
image_target: ?struct { page: usize, at: PointPt } = null,
/// The picture whose image is being chosen anew
image_change: ?AnnotRef = null,
/// The text markup made from that menu while it is open, which its further choices
/// change rather than add to
menu_markup: ?AnnotRef = null,
freetext_color: [3]f32 = .{ 0.10, 0.10, 0.12 },
note_color: [3]f32 = MarkupPicker.colors[0],
caret_color: [3]f32 = ACCENT,
/// What the Shapes tool draws, and how
shape_kind: Document.Shape = .arrow,
shape_color: [3]f32 = .{ 0.88, 0.11, 0.14 },
shape_width: f32 = 2.0,
/// A shape being dragged out with the Shapes tool, between two page points
shape_draft: ?struct { page: usize, start: PointPt, end: PointPt } = null,
/// A polygon being placed corner by corner with the Shapes tool
polygon: ?PolygonDraft = null,
/// The comments of an annotation, being read and written
comments: Comments = .{},
ink_color: [3]f32 = .{ 0.10, 0.17, 0.36 },
freetext_font_name: [16]u8 = fontNameBuf(0),
freetext_font_size: f32 = 12.0,
ink_stroke_width: f32 = 2.0,
/// Form field being filled in on the page
field_editor: FieldEditor = .{},
/// Text being typed directly on the page with the Text tool
inline_text: InlineText = .{},
/// Proximity-grouped multi-stroke drawing
ink: Ink = .{},
ink_screen_scratch: std.ArrayList(f32) = .empty,
/// Annotation being moved, resized or turned
xform: ?Transform = null,
/// Selection handle under the pointer, for the cursor
hover_handle: ?SelectionHandle = null,
/// The clipboard read under way for a paste, cancelled if the window goes first
paste_cancel: ?*c.GCancellable = null,
/// Where that paste goes: a page, and its top-left corner there unless in place
paste_target: struct { page: usize, at: ?PointPt } = .{ .page = 0, .at = null },
/// Box being dragged with the Redact tool, between two page points
redact_area: ?struct { page: usize, start: PointPt, end: PointPt } = null,
/// Annotation clicked with the Select tool: outlined, restyled from the toolbar, moved
/// with the arrow keys
selected: ?AnnotRef = null,
/// The latest edit of the selected annotation, which a like one soon after joins
last_edit: ?struct { kind: EditKind, annot: AnnotRef, undo: Document.UndoState, time_us: i64 } = null,

fn window(self: *AnnotEditor) *Window {
    return @fieldParentPtr("annots", self);
}

pub fn deinit(self: *AnnotEditor, allocator: Allocator) void {
    self.cancelPaste();
    self.ink.deinit(allocator);
    self.ink_screen_scratch.deinit(allocator);
}

/// Drop everything in progress, as the document closes
pub fn reset(self: *AnnotEditor, update_ui: bool) void {
    self.field_editor.cancel(self.window().allocator, update_ui);
    self.comments.cancel();
    self.inline_text.cancel(update_ui);
    self.ink.clear();
    self.dropTransform();
    self.redact_area = null;
    self.shape_draft = null;
    self.polygon = null;
    self.selected = null;
    self.last_edit = null;
    self.menu_markup = null;
    self.image_target = null;
    self.image_change = null;
}

fn fontFamilyIndex(font_name: *const [16]u8) usize {
    const name = std.mem.sliceTo(font_name, 0);
    for (FONT_NAMES, 0..) |n, i| if (std.mem.eql(u8, n, name)) return i;
    return 0;
}

fn fontNameBuf(family: usize) [16]u8 {
    const name = FONT_NAMES[if (family < FONT_NAMES.len) family else 0];
    var buf: [16]u8 = @splat(0);
    @memcpy(buf[0..name.len], name);
    return buf;
}

// ---------------- Tools, undo ----------------

pub fn setTool(self: *AnnotEditor, tool: Tool) void {
    const w = self.window();
    self.finishInlineText();
    self.finishPolygon();
    const drawn = if (self.tool == .ink and tool != .ink) self.commitInk() else null;
    self.tool = tool;
    if (tool != .select) self.selected = null;
    // A drawing just finished is selected, as with Enter
    if (tool == .select and drawn != null) self.selected = drawn;
    w.annot_bar.setTool(tool);
    self.syncBar();
    Canvas.queueDraw(w.canvas);
    // What is clickable depends on the tool; the next pointer motion re-checks
    w.hover = .none;
    w.updateCanvasCursor();
}

/// Add any text being typed, and the drawing in progress
pub fn finishPending(self: *AnnotEditor) void {
    self.comments.finish();
    self.finishPolygon();
    self.finishField();
    self.finishInlineText();
    _ = self.commitInk();
}

pub fn updateUndoRedoState(self: *AnnotEditor) void {
    const w = self.window();
    const has_ink_strokes = self.ink.hasStrokes();
    const can_undo = has_ink_strokes or (if (w.doc) |d| d.canUndo() else false);
    const can_redo = !has_ink_strokes and (if (w.doc) |d| d.canRedo() else false);
    w.annot_bar.setUndoRedo(can_undo, can_redo);
    const actions = ui.cast(*c.GActionMap, w.window);
    ui.setActionEnabled(actions, "undo", can_undo);
    ui.setActionEnabled(actions, "redo", can_redo);
}

pub fn undo(self: *AnnotEditor) void {
    const w = self.window();
    self.finishInlineText();
    // Mid-drawing, the last stroke not yet added goes first
    if (self.ink.hasStrokes()) {
        self.ink.popStroke();
        self.updateUndoRedoState();
        Canvas.queueDraw(w.canvas);
        return;
    }
    const doc = w.doc orelse return;
    if (!doc.canUndo()) return;
    var err_buf: [256]u8 = @splat(0);
    const changed = doc.undo(&err_buf) catch {
        w.showErrorToast(&err_buf, "Nothing to undo");
        return;
    };
    self.afterHistoryChange(doc, changed);
}

pub fn redo(self: *AnnotEditor) void {
    const w = self.window();
    self.finishInlineText();
    if (self.ink.hasStrokes()) return;
    const doc = w.doc orelse return;
    if (!doc.canRedo()) return;
    var err_buf: [256]u8 = @splat(0);
    const changed = doc.redo(&err_buf) catch {
        w.showErrorToast(&err_buf, "Nothing to redo");
        return;
    };
    self.afterHistoryChange(doc, changed);
}

fn afterHistoryChange(self: *AnnotEditor, doc: *Document, changed: Document.Changed) void {
    const w = self.window();
    self.dropTransform();
    switch (changed) {
        .page => |p| w.invalidateAndRerenderPage(p),
        .any => w.invalidateAndRerenderAll(),
        .pages => w.pagesChanged(),
    }
    w.session.setDirty(doc.hasUnsavedChanges());
    self.syncBar();
}

/// After an annotation or form edit on `page_index`
fn edited(self: *AnnotEditor, page_index: usize) void {
    const w = self.window();
    w.session.setDirty(true);
    w.invalidateAndRerenderPage(page_index);
    self.syncBar();
}

/// Show the toolbar's options for what its changes apply to: the text being typed, else
/// the selected annotation, else the current tool's defaults for new annotations.
pub fn syncBar(self: *AnnotEditor) void {
    const bar = self.window().annot_bar;
    if (self.inline_text.isActive()) {
        const t = self.inline_text.target;
        bar.showOptions(.freetext);
        bar.setFont(fontFamilyIndex(&t.font_name), t.font_size);
        bar.setColor(t.color);
        return;
    }
    if (self.selected != null) {
        if (self.selectedAnnot()) |sel| {
            const a = sel.annot;
            const markup = markupOf(a);
            const kind: Tool = switch (a.annot_type) {
                .free_text => .freetext,
                .note => .note,
                .caret => .caret,
                .shape => .shape,
                .ink => .ink,
                .redact => .redact,
                else => if (markup != null) .highlight else .select,
            };
            bar.showOptions(kind);
            if (a.annot_type == .stamp) bar.showChangeImage();
            bar.setColor(a.color);
            if (markup) |m| bar.setMarkup(@backingInt(m));
            if (kind == .freetext) bar.setFont(fontFamilyIndex(&a.font_name), a.font_size);
            // Drawing shapes, the choice is for the next
            if (kind == .shape and self.tool != .shape) bar.hideShapeChoice();
            if ((kind == .ink or kind == .shape) and a.border_width > 0.0) bar.setStrokeWidth(a.border_width);
            return;
        }
        // Deleted, or undone
        self.selected = null;
    }
    bar.showOptions(self.tool);
    const col = switch (self.tool) {
        .highlight, .select, .redact, .edit_text, .image => self.highlight_color,
        .freetext => self.freetext_color,
        .note => self.note_color,
        .caret => self.caret_color,
        .shape => self.shape_color,
        .ink => self.ink_color,
    };
    bar.setColor(col);
    bar.setMarkup(@backingInt(self.markup_kind));
    bar.setFont(fontFamilyIndex(&self.freetext_font_name), self.freetext_font_size);
    bar.setShape(@backingInt(self.shape_kind));
    bar.setStrokeWidth(if (self.tool == .shape) self.shape_width else self.ink_stroke_width);
}

// ---------------- Toolbar changes ----------------

pub fn setColor(self: *AnnotEditor, rgb: [3]f32) void {
    defer self.refocusAfterToolbar();
    if (self.inline_text.isActive()) {
        const t = self.inline_text.target;
        return self.restyleInlineText(t.font_name, t.font_size, rgb);
    }
    // What restyles the shape just drawn draws the next
    if (self.tool == .shape) self.shape_color = rgb;
    if (self.selectedAnnot()) |sel| {
        const a = sel.annot;
        if (a.annot_type == .free_text) return self.restyleFreeText(sel, a.font_name, a.font_size, rgb);
        return self.restyle(sel, rgb, null);
    }
    switch (self.tool) {
        .highlight, .select => self.highlight_color = rgb,
        .freetext => self.freetext_color = rgb,
        .note => self.note_color = rgb,
        .caret => self.caret_color = rgb,
        .shape => self.shape_color = rgb,
        .ink => self.ink_color = rgb,
        .redact, .edit_text, .image => {},
    }
}

pub fn setFont(self: *AnnotEditor, family: usize, size_pt: f32) void {
    defer self.refocusAfterToolbar();
    const name = fontNameBuf(family);
    if (self.inline_text.isActive()) {
        return self.restyleInlineText(name, size_pt, self.inline_text.target.color);
    }
    if (self.selectedAnnot()) |sel| {
        if (sel.annot.annot_type == .free_text) return self.restyleFreeText(sel, name, size_pt, sel.annot.color);
        return;
    }
    self.freetext_font_name = name;
    self.freetext_font_size = size_pt;
}

/// How text markup `a` marks its text, if it is text markup
fn markupOf(a: PageAnnot) ?Document.Markup {
    const name = a.subtypeName();
    if (std.mem.eql(u8, name, "Highlight")) return .highlight;
    if (std.mem.eql(u8, name, "StrikeOut")) return .strike_out;
    if (std.mem.eql(u8, name, "Underline")) return .underline;
    if (std.mem.eql(u8, name, "Squiggly")) return .squiggly;
    return null;
}

/// Mark text as `kind` with the Highlight tool, or mark the selected markup's text so
pub fn setMarkupKind(self: *AnnotEditor, kind: Document.Markup) void {
    defer self.refocusAfterToolbar();
    if (self.selectedAnnot()) |sel| {
        const old = markupOf(sel.annot) orelse return;
        if (old == kind) return;
        const w = self.window();
        const doc = w.doc orelse return;
        const ref: AnnotRef = .{ .page_index = sel.page_index, .obj_num = sel.annot.obj_num };
        var err_buf: [256]u8 = @splat(0);
        const obj = doc.remark(ref.page_index, ref.obj_num, kind, sel.annot.color, self.joinsLastEdit(.restyle, ref), &err_buf) catch {
            return w.showErrorToast(&err_buf, "Failed to change the markup");
        };
        // A new annotation in its place, still selected
        const now: AnnotRef = .{ .page_index = ref.page_index, .obj_num = obj };
        self.selected = now;
        self.noteEdit(.restyle, now);
        self.edited(ref.page_index);
        return;
    }
    self.markup_kind = kind;
}

pub fn setStrokeWidth(self: *AnnotEditor, width_pt: f32) void {
    defer self.refocusAfterToolbar();
    if (self.tool == .shape) self.shape_width = width_pt;
    if (self.selectedAnnot()) |sel| {
        if (sel.annot.annot_type == .ink or sel.annot.annot_type == .shape) self.restyle(sel, null, width_pt);
        return;
    }
    if (self.tool == .shape) self.shape_width = width_pt else self.ink_stroke_width = width_pt;
}

/// Draw `kind` with the Shapes tool
pub fn setShapeKind(self: *AnnotEditor, kind: Document.Shape) void {
    self.finishPolygon();
    self.shape_kind = kind;
}

/// Once the toolbar changed the text being typed or the selected annotation, give the
/// keyboard back to them, so typing, arrow keys and undo carry on.
fn refocusAfterToolbar(self: *AnnotEditor) void {
    if (self.inline_text.isActive()) {
        self.inline_text.grabFocus();
    } else if (self.selected != null) {
        _ = c.gtk_widget_grab_focus(self.window().canvas);
    }
}

// ---------------- Finding and selecting annotations ----------------

pub fn annotAtViewport(self: *AnnotEditor, vx: f64, vy: f64, include_widgets: bool) ?AnnotHit {
    const w = self.window();
    const doc = w.doc orelse return null;
    if (w.layout.pageCount() == 0 or !doc.isPdf()) return null;

    const hit = w.hitTestViewport(vx, vy) orelse return null;
    // Iterate in reverse so the top-most (most recently created) annotation wins
    const annots = doc.getPageAnnots(hit.page_index);
    var i: usize = annots.len;
    while (i > 0) {
        i -= 1;
        const a = annots[i];
        if (a.annot_type == .widget and !include_widgets) continue;
        // A reply is shown with what it answers
        if (a.in_reply_to != 0) continue;
        if (a.rect.contains(hit.x_pt, hit.y_pt, 4.0)) return .{ .page_index = hit.page_index, .annot = a };
    }
    return null;
}

/// The FreeText annotation under viewport point (vx, vy), if the top-most annotation there is one.
pub fn freeTextAtViewport(self: *AnnotEditor, vx: f64, vy: f64) ?AnnotHit {
    const hit = self.annotAtViewport(vx, vy, false) orelse return null;
    return if (hit.annot.annot_type == .free_text) hit else null;
}

/// Annotation `ref` as the page now has it, if it still exists. `annot.contents` is
/// borrowed as with `annotAtViewport`.
fn findAnnot(self: *AnnotEditor, ref: AnnotRef) ?AnnotHit {
    const doc = self.window().doc orelse return null;
    if (ref.page_index >= doc.pageCount()) return null;
    for (doc.getPageAnnots(ref.page_index)) |a| {
        if (a.obj_num == ref.obj_num) return .{ .page_index = ref.page_index, .annot = a };
    }
    return null;
}

fn selectedAnnot(self: *AnnotEditor) ?AnnotHit {
    return self.findAnnot(self.selected orelse return null);
}

pub fn select(self: *AnnotEditor, ref: ?AnnotRef) void {
    const same = if (self.selected) |cur| if (ref) |r| cur.eql(r) else false else ref == null;
    if (same) return;
    self.selected = ref;
    self.syncBar();
    Canvas.queueDraw(self.window().canvas);
}

// ---------------- Editing ----------------

/// Whether an edit of `kind` to `annot` should join the undo step of the previous one:
/// it is the same kind of edit to the same annotation, made soon after, and that step
/// is still the latest.
fn joinsLastEdit(self: *AnnotEditor, kind: EditKind, annot: AnnotRef) bool {
    const last = self.last_edit orelse return false;
    const doc = self.window().doc orelse return false;
    const now = doc.undoState();
    return last.kind == kind and
        last.annot.page_index == annot.page_index and last.annot.obj_num == annot.obj_num and
        now.current == now.steps and now.current == last.undo.current and now.steps == last.undo.steps and
        c.g_get_monotonic_time() - last.time_us < EDIT_MERGE_US;
}

fn noteEdit(self: *AnnotEditor, kind: EditKind, annot: AnnotRef) void {
    const doc = self.window().doc orelse return;
    self.last_edit = .{ .kind = kind, .annot = annot, .undo = doc.undoState(), .time_us = c.g_get_monotonic_time() };
}

/// Redraw text annotation `sel` in another font, size or colour, refitting its
/// rectangle to the text when the font changes.
fn restyleFreeText(self: *AnnotEditor, sel: AnnotHit, font_name: [16]u8, font_size: f32, color: [3]f32) void {
    self.restyleFreeTextAt(sel, font_name, font_size, color, .{ .x = sel.annot.rect.x0, .y = sel.annot.rect.y0 }, true);
}

/// Same, with the text's top-left corner at `origin`; `join` lets a quick repeat share
/// the undo step.
fn restyleFreeTextAt(self: *AnnotEditor, sel: AnnotHit, font_name: [16]u8, font_size: f32, color: [3]f32, origin: PointPt, join: bool) void {
    const w = self.window();
    const doc = w.doc orelse return;
    const a = sel.annot;
    const page = sel.page_index;
    if (page >= w.layout.page_sizes_pt.len) return;
    const text: [:0]const u8 = a.contents orelse "";
    const name_len = std.mem.indexOfScalar(u8, &font_name, 0) orelse return;
    const name_z: [:0]const u8 = font_name[0..name_len :0];
    const same_font = std.mem.eql(u8, std.mem.sliceTo(&a.font_name, 0), name_z) and a.font_size == font_size;
    const rect = if (same_font and origin.x == a.rect.x0 and origin.y == a.rect.y0)
        a.rect
    else
        // Text that grows past the page's edge moves back onto it
        InlineText.fitTextRect(w.canvas, text, origin.x, origin.y, name_z, font_size).shiftedOnto(w.layout.page_sizes_pt[page]);
    const ref: AnnotRef = .{ .page_index = page, .obj_num = a.obj_num };
    var err_buf: [256]u8 = @splat(0);
    doc.updateFreeText(page, a.obj_num, rect, text, name_z, font_size, color, join and self.joinsLastEdit(.restyle, ref), &err_buf) catch {
        w.showErrorToast(&err_buf, "Failed to restyle text annotation");
        return;
    };
    if (join) self.noteEdit(.restyle, ref);
    self.edited(page);
}

/// Recolour annotation `sel`, or set an Ink annotation's stroke width
fn restyle(self: *AnnotEditor, sel: AnnotHit, rgb: ?[3]f32, border_width: ?f32) void {
    const w = self.window();
    const doc = w.doc orelse return;
    const ref: AnnotRef = .{ .page_index = sel.page_index, .obj_num = sel.annot.obj_num };
    var err_buf: [256]u8 = @splat(0);
    doc.setAnnotStyle(ref.page_index, ref.obj_num, rgb, border_width, self.joinsLastEdit(.restyle, ref), &err_buf) catch {
        w.showErrorToast(&err_buf, "Failed to restyle annotation");
        return;
    };
    self.noteEdit(.restyle, ref);
    self.edited(ref.page_index);
}

/// Move the selected annotation by (dx, dy) points as seen on screen, keeping it on its page.
fn nudgeSelected(self: *AnnotEditor, dx_view: f32, dy_view: f32) void {
    const w = self.window();
    const sel = self.selectedAnnot() orelse return;
    const doc = w.doc orelse return;
    const page = sel.page_index;
    if (page >= w.layout.page_sizes_pt.len) return;
    // Screen directions to page directions, whatever the rotation
    const o = w.layout.viewPtToPagePt(page, 0.0, 0.0);
    const d = w.layout.viewPtToPagePt(page, dx_view, dy_view);
    const r = sel.annot.rect;
    const size = w.layout.page_sizes_pt[page];
    const dx = std.math.clamp(d.x - o.x, @min(0.0, -r.x0), @max(0.0, size.width - r.x1));
    const dy = std.math.clamp(d.y - o.y, @min(0.0, -r.y0), @max(0.0, size.height - r.y1));
    if (dx == 0.0 and dy == 0.0) return;
    const ref: AnnotRef = .{ .page_index = page, .obj_num = sel.annot.obj_num };
    var err_buf: [256]u8 = @splat(0);
    doc.transformAnnot(page, ref.obj_num, .translate(dx, dy), 1.0, self.joinsLastEdit(.move, ref), &err_buf) catch {
        w.showErrorToast(&err_buf, "Failed to move annotation");
        return;
    };
    self.noteEdit(.move, ref);
    self.edited(page);
}

pub fn delete(self: *AnnotEditor, ref: AnnotRef) void {
    const w = self.window();
    self.finishInlineText();
    const doc = w.doc orelse return;
    var err_buf: [256]u8 = @splat(0);
    doc.deleteAnnot(ref.page_index, ref.obj_num, &err_buf) catch {
        w.showErrorToast(&err_buf, "Failed to delete annotation");
        return;
    };
    self.edited(ref.page_index);
}

/// Keys acting on the selected annotation; returns whether `keyval` was one.
pub fn onKey(self: *AnnotEditor, keyval: c.guint, state: c.GdkModifierType) bool {
    // Placing a polygon: Enter closes it, Backspace takes back a corner, Esc drops it
    if (self.polygon) |*p| {
        switch (keyval) {
            keymap.Key.Return, keymap.Key.KP_Enter => self.finishPolygon(),
            keymap.Key.BackSpace => {
                p.n -|= 1;
                if (p.n == 0) self.polygon = null;
            },
            keymap.Key.Escape => self.polygon = null,
            else => return false,
        }
        Canvas.queueDraw(self.window().canvas);
        return true;
    }
    if (self.selected == null) return false;
    const sel = self.selectedAnnot() orelse {
        self.selected = null;
        return false;
    };
    const ctrl = (state & keymap.Mod.CONTROL) != 0;
    const alt = (state & keymap.Mod.ALT) != 0;
    // Arrows move 1 pt, or a screen pixel with Ctrl or Alt (as Alt does in Inkscape),
    // and Shift makes that 10x. Other Ctrl and Alt shortcuts (undo...) pass through.
    const unit: f32 = if (ctrl or alt) @floatCast(1.0 / (self.window().layout.zoom * geometry.PT_TO_CSS_PX)) else 1.0;
    const step: f32 = unit * @as(f32, if ((state & keymap.Mod.SHIFT) != 0) 10.0 else 1.0);
    const arrow = switch (keyval) {
        keymap.Key.Left, keymap.Key.Right, keymap.Key.Up, keymap.Key.Down => true,
        else => false,
    };
    if ((ctrl or alt) and !arrow) return false;
    switch (keyval) {
        keymap.Key.Escape => self.select(null),
        keymap.Key.Delete, keymap.Key.BackSpace => self.delete(.{ .page_index = sel.page_index, .obj_num = sel.annot.obj_num }),
        keymap.Key.Return, keymap.Key.KP_Enter => switch (sel.annot.annot_type) {
            .free_text => self.beginFreeTextEdit(sel.page_index, sel.annot),
            .stamp => self.changeImage(.{ .page_index = sel.page_index, .obj_num = sel.annot.obj_num }),
            .note, .caret => self.showComments(.{ .page_index = sel.page_index, .obj_num = sel.annot.obj_num }, false, false),
            else => return false,
        },
        keymap.Key.Left, keymap.Key.Right, keymap.Key.Up, keymap.Key.Down => {
            if (!sel.annot.isMovable()) return false;
            switch (keyval) {
                keymap.Key.Left => self.nudgeSelected(-step, 0.0),
                keymap.Key.Right => self.nudgeSelected(step, 0.0),
                keymap.Key.Up => self.nudgeSelected(0.0, -step),
                else => self.nudgeSelected(0.0, step),
            }
        },
        else => return false,
    }
    return true;
}

/// Highlight the selected text
pub fn highlightSelection(self: *AnnotEditor) void {
    _ = self.addMarkup(.highlight, self.highlight_color);
}

/// Mark the selected text as `kind` in `rgb`, which the menu of selected text then
/// offers first, and highlights are made in
/// offers first, and highlights are made in. Once marked, while the menu stays open, the
/// same text is marked anew, in one undo step.
pub fn markSelectionAs(self: *AnnotEditor, kind: Document.Markup, rgb: [3]f32) void {
    self.markup_kind = kind;
    self.highlight_color = rgb;
    self.syncBar();
    const w = self.window();
    if (self.menu_markup) |m| {
        const doc = w.doc orelse return;
        var err_buf: [256]u8 = @splat(0);
        const obj = doc.remark(m.page_index, m.obj_num, kind, rgb, true, &err_buf) catch {
            return w.showErrorToast(&err_buf, "Failed to change the markup");
        };
        self.menu_markup = .{ .page_index = m.page_index, .obj_num = obj };
        self.edited(m.page_index);
        return;
    }
    self.menu_markup = self.addMarkup(kind, rgb);
}

/// The menu of selected text closed: its markup is done with
pub fn endMenuMarkup(self: *AnnotEditor) void {
    self.menu_markup = null;
}

/// Mark the selected text as `kind` in `rgb`; returns the markup made, if any
fn addMarkup(self: *AnnotEditor, kind: Document.Markup, rgb: [3]f32) ?AnnotRef {
    const w = self.window();
    const doc = w.doc orelse return null;
    const page = w.selection.page orelse return null;
    if (w.selection.isEmpty()) return null;
    if (!doc.isPdf()) {
        w.showToast("Annotations are only supported on PDF files");
        return null;
    }
    var err_buf: [256]u8 = @splat(0);
    const obj = doc.addTextMarkup(page, kind, w.selection.rects, rgb, &err_buf) catch {
        w.showErrorToast(&err_buf, "Failed to mark the text");
        return null;
    };
    w.selection.clear(w.allocator);
    self.edited(page);
    return .{ .page_index = page, .obj_num = obj };
}

// ---------------- Images ----------------

/// Put the image chosen for the Image tool where it was clicked, no bigger than half the
/// page, then select it to move and resize
fn onImageChosen(self: *AnnotEditor, path: [:0]const u8) void {
    const w = self.window();
    const target = self.image_target orelse return;
    self.image_target = null;
    const doc = w.doc orelse return;
    if (target.page >= w.layout.page_sizes_pt.len) return;
    const size = w.layout.page_sizes_pt[target.page];
    var err_buf: [256]u8 = @splat(0);
    const obj = doc.addImageStamp(target.page, path, target.at.x, target.at.y, size.width / 2.0, size.height / 2.0, &err_buf) catch {
        return w.showErrorToast(&err_buf, "Failed to add the image");
    };
    self.edited(target.page);
    self.setTool(.select);
    self.select(.{ .page_index = target.page, .obj_num = obj });
    _ = c.gtk_widget_grab_focus(w.canvas);
}

/// Ask for another image for picture `ref`
pub fn changeImage(self: *AnnotEditor, ref: AnnotRef) void {
    const w = self.window();
    self.image_change = ref;
    dialogs.showOpenDialog(cast(*c.GtkWindow, w.window), dialogs.imageOpenFileDialog("Change Image"), AnnotEditor, self, onImageReplaced);
}

fn onImageReplaced(self: *AnnotEditor, path: [:0]const u8) void {
    const w = self.window();
    const ref = self.image_change orelse return;
    self.image_change = null;
    const doc = w.doc orelse return;
    var err_buf: [256]u8 = @splat(0);
    doc.setStampImage(ref.page_index, ref.obj_num, path, &err_buf) catch {
        return w.showErrorToast(&err_buf, "Failed to change the image");
    };
    self.edited(ref.page_index);
    // The selection outline follows its new height
    Canvas.queueDraw(w.canvas);
}

// ---------------- Notes, carets and replies ----------------

/// Put a note at `at` on page `page`, selected, and write its text
pub fn addNote(self: *AnnotEditor, page: usize, at: PointPt) void {
    const w = self.window();
    const doc = w.doc orelse return;
    if (!doc.isPdf()) return w.showToast("Annotations are only supported on PDF files");
    var err_buf: [256]u8 = @splat(0);
    const obj = doc.addNote(page, at.x, at.y, self.note_color, "", &err_buf) catch {
        return w.showErrorToast(&err_buf, "Failed to add the note");
    };
    self.justAdded(.{ .page_index = page, .obj_num = obj });
}

/// Mark that text is to be inserted at `at` on page `page`, selected, and write what.
/// On a line of text, the caret sits under its baseline, as big as its letters.
pub fn addCaret(self: *AnnotEditor, page: usize, at: PointPt) void {
    const w = self.window();
    const doc = w.doc orelse return;
    if (!doc.isPdf()) return w.showToast("Annotations are only supported on PDF files");
    var size: f32 = 12.0;
    var base = at.y;
    if (doc.lineAt(w.allocator, page, at.x, at.y)) |line| {
        defer line.deinit(w.allocator);
        size = line.size;
        base = line.origin.y;
    }
    const half = size * 0.3;
    const rect: SelectionRect = .{ .x0 = at.x - half, .y0 = base - size * 0.1, .x1 = at.x + half, .y1 = base + size * 0.4 };
    var err_buf: [256]u8 = @splat(0);
    const obj = doc.addCaret(page, rect, self.caret_color, &err_buf) catch {
        return w.showErrorToast(&err_buf, "Failed to mark the insertion");
    };
    self.justAdded(.{ .page_index = page, .obj_num = obj });
}

/// Annotation `ref` was just put on the page: select it and write what it says
fn justAdded(self: *AnnotEditor, ref: AnnotRef) void {
    self.edited(ref.page_index);
    self.setTool(.select);
    self.select(ref);
    self.showComments(ref, true, false);
}

/// Show the comments of annotation `ref`, which was just put on the page if `fresh`, to
/// be answered if `to_reply`
pub fn showComments(self: *AnnotEditor, ref: AnnotRef, fresh: bool, to_reply: bool) void {
    const w = self.window();
    const doc = w.doc orelse return;
    const hit = self.findAnnot(ref) orelse return;
    if (!Comments.answerable(hit.annot)) return;
    const r = w.screenRect(ref.page_index, hit.annot.rect, 0.0) orelse return;
    self.comments.begin(doc, settings.annotAuthor(), w.canvas, r, ref, fresh, to_reply, &onCommentsDone, self);
}

fn onCommentsDone(owner: ?*anyopaque, page_index: usize, changed: bool, err: ?[]const u8) void {
    const self: *AnnotEditor = cast(*AnnotEditor, owner orelse return);
    const w = self.window();
    if (err) |msg| w.showToast(if (msg.len > 0) msg else "Failed to save the comments");
    if (changed) self.edited(page_index);
    _ = c.gtk_widget_grab_focus(w.canvas);
}

// ---------------- Cut, copy and paste ----------------

/// Annotations on the clipboard: a one-page PDF holding a copy of one, which Trapezist
/// windows, whatever their document, paste
const CLIP_MIME = "application/x-trapezist-annotation";

/// Whether an annotation is on the clipboard, to paste
pub fn canPaste(self: *AnnotEditor) bool {
    const clipboard = c.gtk_widget_get_clipboard(self.window().canvas);
    const formats = c.gdk_clipboard_get_formats(clipboard);
    return c.gdk_content_formats_contain_mime_type(formats, CLIP_MIME) != 0;
}

/// Copy annotation `ref` to the clipboard, with its text for other apps if it has any;
/// false when there is no such annotation
pub fn copy(self: *AnnotEditor, ref: AnnotRef) bool {
    const w = self.window();
    const doc = w.doc orelse return false;
    const hit = self.findAnnot(ref) orelse return false;
    if (hit.annot.annot_type == .widget) return false;
    const clip = doc.copyAnnot(w.allocator, ref.page_index, ref.obj_num) catch {
        w.showToast("Failed to copy annotation");
        return false;
    };
    defer w.allocator.free(clip);
    const pdf = c.g_bytes_new(clip.ptr, clip.len);
    defer c.g_bytes_unref(pdf);
    var providers: [2]*c.GdkContentProvider = undefined;
    providers[0] = c.gdk_content_provider_new_for_bytes(CLIP_MIME, pdf).?;
    var n: usize = 1;
    if (hit.annot.contents) |text| if (hit.annot.annot_type == .free_text) {
        const bytes = c.g_bytes_new(text.ptr, text.len);
        defer c.g_bytes_unref(bytes);
        providers[1] = c.gdk_content_provider_new_for_bytes("text/plain;charset=utf-8", bytes).?;
        n = 2;
    };
    const content = c.gdk_content_provider_new_union(@ptrCast(&providers), n);
    defer c.g_object_unref(content);
    _ = c.gdk_clipboard_set_content(c.gtk_widget_get_clipboard(w.canvas), content);
    return true;
}

pub fn cut(self: *AnnotEditor, ref: AnnotRef) void {
    if (!self.copy(ref)) return;
    if (self.selected) |s| if (s.eql(ref)) {
        self.selected = null;
    };
    self.delete(ref);
}

/// Paste the annotation on the clipboard: with its top-left corner at viewport point
/// `at` if that is on a page, else where it was, on the current page
pub fn paste(self: *AnnotEditor, at: ?[2]f64) void {
    const w = self.window();
    const doc = w.doc orelse return;
    if (!doc.isPdf()) return;
    if (!self.canPaste()) return w.showToast("No annotation to paste");
    self.finishPending();
    self.paste_target = .{ .page = w.currentPage(), .at = null };
    if (at) |p| if (w.hitTestViewport(p[0], p[1])) |hit| {
        self.paste_target = .{ .page = hit.page_index, .at = .{ .x = hit.x_pt, .y = hit.y_pt } };
    };

    self.cancelPaste();
    const cancel = c.g_cancellable_new().?;
    self.paste_cancel = cancel;
    var mimes = [_:null]?[*:0]const u8{CLIP_MIME};
    c.gdk_clipboard_read_async(c.gtk_widget_get_clipboard(w.canvas), @ptrCast(&mimes), c.G_PRIORITY_DEFAULT, cancel, &onClipboardRead, self);
}

fn cancelPaste(self: *AnnotEditor) void {
    const cancel = self.paste_cancel orelse return;
    self.paste_cancel = null;
    c.g_cancellable_cancel(cancel);
    c.g_object_unref(cancel);
}

fn cancelled(err: ?*c.GError) bool {
    return c.g_error_matches(err, c.g_io_error_quark(), c.G_IO_ERROR_CANCELLED) != 0;
}

fn onClipboardRead(source: ?*c.GObject, res: ?*c.GAsyncResult, data: ?*anyopaque) callconv(.c) void {
    var err: ?*c.GError = null;
    const stream = c.gdk_clipboard_read_finish(cast(*c.GdkClipboard, source.?), res, null, &err);
    defer if (err) |e| c.g_error_free(e);
    if (cancelled(err)) return;
    const self = cast(*AnnotEditor, data.?);
    const input = stream orelse return self.window().showToast("Failed to read the clipboard");
    defer c.g_object_unref(input);
    // Read it all, then paste
    const out = c.g_memory_output_stream_new_resizable();
    c.g_output_stream_splice_async(
        cast(*c.GOutputStream, out),
        input,
        c.G_OUTPUT_STREAM_SPLICE_CLOSE_SOURCE | c.G_OUTPUT_STREAM_SPLICE_CLOSE_TARGET,
        c.G_PRIORITY_DEFAULT,
        self.paste_cancel,
        &onClipboardSpliced,
        self,
    );
}

fn onClipboardSpliced(source: ?*c.GObject, res: ?*c.GAsyncResult, data: ?*anyopaque) callconv(.c) void {
    const out = cast(*c.GOutputStream, source.?);
    defer c.g_object_unref(out);
    var err: ?*c.GError = null;
    const n = c.g_output_stream_splice_finish(out, res, &err);
    defer if (err) |e| c.g_error_free(e);
    if (cancelled(err)) return;
    const self = cast(*AnnotEditor, data.?);
    self.cancelPaste();
    if (n < 0) return self.window().showToast("Failed to read the clipboard");
    const bytes = c.g_memory_output_stream_steal_as_bytes(cast(*c.GMemoryOutputStream, out)).?;
    defer c.g_bytes_unref(bytes);
    var len: usize = 0;
    const ptr: [*]const u8 = @ptrCast(c.g_bytes_get_data(bytes, &len) orelse return);
    self.pasteClip(ptr[0..len]);
}

fn pasteClip(self: *AnnotEditor, clip: []const u8) void {
    const w = self.window();
    const doc = w.doc orelse return;
    const target = self.paste_target;
    if (target.page >= doc.pageCount()) return;
    var err_buf: [256]u8 = @splat(0);
    const obj = doc.pasteAnnot(target.page, clip, target.at, &err_buf) catch {
        w.showErrorToast(&err_buf, "Failed to paste annotation");
        return;
    };
    self.edited(target.page);
    // Selected, to move it on with the arrow keys or the pointer
    self.select(.{ .page_index = target.page, .obj_num = obj });
}

// ---------------- Redaction ----------------

/// With the Highlight or Redact tool, mark the text just selected
pub fn markSelection(self: *AnnotEditor) void {
    switch (self.tool) {
        .highlight => _ = self.addMarkup(self.markup_kind, self.highlight_color),
        .redact => self.markRedaction(),
        else => {},
    }
}

/// Mark the selected text for redaction, to apply with the rest of the marks
fn markRedaction(self: *AnnotEditor) void {
    const w = self.window();
    const page = self.redactablePage() orelse return;
    var err_buf: [256]u8 = @splat(0);
    _ = w.doc.?.addRedaction(page, w.selection.rects, &err_buf) catch {
        w.showErrorToast(&err_buf, "Failed to mark text for redaction");
        return;
    };
    w.selection.clear(w.allocator);
    self.edited(page);
}

/// Redact the selected text at once, leaving other marks for later: an undoable step
/// like any edit, so it isn't asked about
pub fn redactSelection(self: *AnnotEditor) void {
    const w = self.window();
    const page = self.redactablePage() orelse return;
    var err_buf: [256]u8 = @splat(0);
    w.doc.?.redact(page, w.selection.rects, &err_buf) catch {
        w.showErrorToast(&err_buf, "Failed to redact the text");
        return;
    };
    w.selection.clear(w.allocator);
    self.edited(page);
}

/// The page of the selected text, if it can be redacted
fn redactablePage(self: *AnnotEditor) ?usize {
    const w = self.window();
    const doc = w.doc orelse return null;
    const page = w.selection.page orelse return null;
    if (w.selection.isEmpty()) return null;
    if (!doc.isPdf()) {
        w.showToast("Redaction is only supported on PDF files");
        return null;
    }
    return page;
}

/// Mark the box dragged with the Redact tool, unless it is too small to be meant
fn commitRedactArea(self: *AnnotEditor) void {
    const w = self.window();
    const area = self.redact_area orelse return;
    self.redact_area = null;
    const doc = w.doc orelse return;
    const rect: SelectionRect = .spanning(area.start, area.end);
    if (rect.x1 - rect.x0 < MIN_REDACT_PT or rect.y1 - rect.y0 < MIN_REDACT_PT) return;
    var err_buf: [256]u8 = @splat(0);
    _ = doc.addRedaction(area.page, &.{rect}, &err_buf) catch {
        w.showErrorToast(&err_buf, "Failed to mark area for redaction");
        return;
    };
    self.edited(area.page);
}

/// Whether any page has a redaction mark
fn hasRedactions(doc: *Document) bool {
    for (0..doc.pageCount()) |p| {
        for (doc.getPageAnnots(p)) |a| if (a.annot_type == .redact) return true;
    }
    return false;
}

/// Ask, then remove what lies under every redaction mark
pub fn applyRedactions(self: *AnnotEditor) void {
    const w = self.window();
    self.finishPending();
    const doc = w.doc orelse return;
    if (!doc.isPdf()) return;
    if (!hasRedactions(doc)) {
        w.showToast("Nothing is marked for redaction");
        return;
    }
    dialogs.confirmRedaction(cast(*c.GtkWidget, w.window), AnnotEditor, self, onRedactionConfirmed);
}

fn onRedactionConfirmed(self: *AnnotEditor) void {
    const w = self.window();
    const doc = w.doc orelse return;
    var err_buf: [256]u8 = @splat(0);
    const pages = doc.applyRedactions(&err_buf) catch {
        w.showErrorToast(&err_buf, "Failed to apply redactions");
        return;
    };
    self.selected = null;
    self.last_edit = null;
    w.session.setDirty(true);
    w.invalidateAndRerenderAll();
    self.syncBar();
    var buf: [64]u8 = undefined;
    w.showToast(std.fmt.bufPrint(&buf, "Redacted {d} page{s}", .{ pages, if (pages == 1) "" else "s" }) catch "Redacted");
}

/// The box being marked on page `page_index`, drawn at (rx, ry)
pub fn drawRedactArea(self: *AnnotEditor, snapshot: draw.Snapshot, page_index: usize, rx: f32, ry: f32) void {
    const area = self.redact_area orelse return;
    if (area.page != page_index) return;
    const rect: SelectionRect = .spanning(area.start, area.end);
    const r = self.window().pageRectToScreen(page_index, rx, ry, rect, 0.0);
    draw.rect(snapshot, r.x, r.y, r.w, r.h, REDACT_FILL);
    draw.border(snapshot, r.x, r.y, r.w, r.h, 1.5, REDACT_BORDER);
}

// ---------------- Shapes ----------------

/// A shape smaller than this (pt) across is taken for a slip, not a shape
const MIN_SHAPE_PT = 3.0;

/// With Shift, a square or circle, or an arrow at a multiple of 45°
fn constrainShape(kind: Document.Shape, start: PointPt, end: PointPt) PointPt {
    const dx = end.x - start.x;
    const dy = end.y - start.y;
    switch (kind) {
        .rectangle, .ellipse => {
            const side = @max(@abs(dx), @abs(dy));
            return .{ .x = start.x + std.math.copysign(side, dx), .y = start.y + std.math.copysign(side, dy) };
        },
        .arrow, .polygon => {
            const len = @sqrt(dx * dx + dy * dy);
            const step = std.math.pi / 4.0;
            const angle = @round(std.math.atan2(dy, dx) / step) * step;
            return .{ .x = start.x + len * @cos(angle), .y = start.y + len * @sin(angle) };
        },
    }
}

/// Add the shape dragged out, unless too small to be meant
fn commitShape(self: *AnnotEditor) void {
    const d = self.shape_draft orelse return;
    self.shape_draft = null;
    const w = self.window();
    const doc = w.doc orelse return;
    const dx = @abs(d.end.x - d.start.x);
    const dy = @abs(d.end.y - d.start.y);
    const big_enough = switch (self.shape_kind) {
        .arrow => @max(dx, dy) >= MIN_SHAPE_PT,
        .rectangle, .ellipse => @min(dx, dy) >= MIN_SHAPE_PT,
        .polygon => false,
    };
    if (!big_enough) return;
    if (!doc.isPdf()) return w.showToast("Annotations are only supported on PDF files");
    var err_buf: [256]u8 = @splat(0);
    const obj = doc.addShape(d.page, self.shape_kind, d.start, d.end, self.shape_color, self.shape_width, &err_buf) catch {
        return w.showErrorToast(&err_buf, "Failed to add the shape");
    };
    self.selectDrawn(.{ .page_index = d.page, .obj_num = obj });
}

/// A corner of the polygon being placed, clicked at (x, y): a double click, or a click
/// on its first corner, closes it
fn placeCorner(self: *AnnotEditor, n_press: c_int, x: f64, y: f64) void {
    const w = self.window();
    const doc = w.doc orelse return;
    if (!doc.isPdf()) return w.showToast("Annotations are only supported on PDF files");
    // The second click of a double click is where the first put a corner
    if (n_press >= 2) return self.finishPolygon();
    const scroll = w.scrollPos();
    if (self.polygon) |*p| {
        const pt = w.docToClampedPagePt(p.page, x + scroll.x, y + scroll.y);
        const reach: f32 = @floatCast(HANDLE_REACH / (w.layout.zoom * geometry.PT_TO_CSS_PX));
        const first = p.points[0];
        if (p.n >= 3 and @abs(pt.x - first.x) <= reach and @abs(pt.y - first.y) <= reach) return self.finishPolygon();
        if (p.n < p.points.len) {
            p.points[p.n] = pt;
            p.n += 1;
        }
    } else {
        const hit = w.hitTestViewport(x, y) orelse return;
        self.select(null);
        self.polygon = .{ .page = hit.page_index };
        self.polygon.?.points[0] = .{ .x = hit.x_pt, .y = hit.y_pt };
        self.polygon.?.n = 1;
    }
    Canvas.queueDraw(w.canvas);
}

/// Add the polygon placed, if it has corners enough
fn finishPolygon(self: *AnnotEditor) void {
    const p = self.polygon orelse return;
    self.polygon = null;
    const w = self.window();
    Canvas.queueDraw(w.canvas);
    if (p.n < 3) return;
    const doc = w.doc orelse return;
    var err_buf: [256]u8 = @splat(0);
    const obj = doc.addPolygon(p.page, p.corners(), self.shape_color, self.shape_width, &err_buf) catch {
        return w.showErrorToast(&err_buf, "Failed to add the shape");
    };
    self.selectDrawn(.{ .page_index = p.page, .obj_num = obj });
}

/// Shape `ref` was just drawn: selected, still with the Shapes tool, to move, resize,
/// turn or restyle it before drawing the next
fn selectDrawn(self: *AnnotEditor, ref: AnnotRef) void {
    self.selected = ref;
    self.last_edit = null;
    self.edited(ref.page_index);
}

/// The shape selected with the Shapes tool, if (x, y) is on it
fn drawnShapeAt(self: *AnnotEditor, x: f64, y: f64) ?AnnotHit {
    const sel = self.selected orelse return null;
    const hit = self.annotAtViewport(x, y, false) orelse return null;
    return if (hit.page_index == sel.page_index and hit.annot.obj_num == sel.obj_num) hit else null;
}

/// The polygon being placed on page `page_index`, drawn at (rx, ry), its next side to
/// the pointer
fn drawPolygonDraft(self: *AnnotEditor, snapshot: draw.Snapshot, page_index: usize, rx: f32, ry: f32, px_per_pt: f64) void {
    const p = &(self.polygon orelse return);
    if (p.page != page_index) return;
    const w = self.window();
    const scale: f32 = @floatCast(px_per_pt);
    var xy: [2 * (PolygonDraft.MAX_CORNERS + 1)]f32 = undefined;
    var n: usize = 0;
    for (p.corners()) |pt| {
        const v = w.layout.pagePtToViewPt(page_index, pt.x, pt.y);
        xy[n] = rx + v.x * scale;
        xy[n + 1] = ry + v.y * scale;
        n += 2;
    }
    xy[n] = @floatCast(w.pointer_x);
    xy[n + 1] = @floatCast(w.pointer_y);
    n += 2;
    const line_w: f32 = @max(1.0, self.shape_width * scale);
    draw.polyline(snapshot, xy[0..n], line_w, .{ self.shape_color[0], self.shape_color[1], self.shape_color[2], 1.0 });
}

/// The shape being dragged out or placed, on page `page_index` drawn at (rx, ry)
pub fn drawShapeDraft(self: *AnnotEditor, snapshot: draw.Snapshot, page_index: usize, rx: f32, ry: f32, px_per_pt: f64) void {
    self.drawPolygonDraft(snapshot, page_index, rx, ry, px_per_pt);
    const d = self.shape_draft orelse return;
    if (d.page != page_index) return;
    const w = self.window();
    const line_w: f32 = @floatCast(@max(1.0, @as(f64, self.shape_width) * px_per_pt));
    const color: draw.Color = .{ self.shape_color[0], self.shape_color[1], self.shape_color[2], 1.0 };
    switch (self.shape_kind) {
        .rectangle, .ellipse => {
            const r = w.pageRectToScreen(page_index, rx, ry, .spanning(d.start, d.end), 0.0);
            // The line runs inside the box, as MuPDF draws it
            const inset = line_w / 2.0;
            const x = r.x + inset;
            const y = r.y + inset;
            const bw = @max(0.0, r.w - line_w);
            const bh = @max(0.0, r.h - line_w);
            if (self.shape_kind == .rectangle) draw.rectOutline(snapshot, x, y, bw, bh, line_w, color) else draw.ellipse(snapshot, x, y, bw, bh, line_w, color);
        },
        .polygon => {},
        .arrow => {
            const a = w.layout.pagePtToViewPt(page_index, d.start.x, d.start.y);
            const b = w.layout.pagePtToViewPt(page_index, d.end.x, d.end.y);
            const scale: f32 = @floatCast(px_per_pt);
            const ax = rx + a.x * scale;
            const ay = ry + a.y * scale;
            const bx = rx + b.x * scale;
            const by = ry + b.y * scale;
            draw.polyline(snapshot, &.{ ax, ay, bx, by }, line_w, color);
            const len = @sqrt((bx - ax) * (bx - ax) + (by - ay) * (by - ay));
            if (len < 1.0) return;
            // An open head, its sides at 30° to the line
            const head = @max(8.0, line_w * 4.5);
            const ux = (ax - bx) / len;
            const uy = (ay - by) / len;
            const cos30: f32 = @cos(std.math.pi / 6.0);
            const sin30: f32 = 0.5;
            const l = .{ bx + head * (ux * cos30 - uy * sin30), by + head * (uy * cos30 + ux * sin30) };
            const r = .{ bx + head * (ux * cos30 + uy * sin30), by + head * (uy * cos30 - ux * sin30) };
            draw.polyline(snapshot, &.{ l[0], l[1], bx, by, r[0], r[1] }, line_w, color);
        },
    }
}

// ---------------- Pointer ----------------

/// Handle a press before the window does; true when it was the editor's. Clicks on the
/// text being typed are its own, the selection's handles start a drag, and with the Text
/// tool clicking text edits it, while a click elsewhere finishes typing.
pub fn preClick(self: *AnnotEditor, button: c.guint, x: f64, y: f64) bool {
    if (self.inline_text.contains(x, y)) return true;
    // A click away from the field being filled in keeps its text, and goes on
    if (self.field_editor.contains(x, y)) return true;
    self.finishField();
    if (button == 1) {
        if (self.handleAt(x, y) != null) return true;
        if (self.xform) |t| if (t.dragging() and t.kind != .move) return true;
    }
    if (button == 1 and self.tool == .freetext) {
        if (self.freeTextAtViewport(x, y)) |hit| {
            if (!self.inline_text.isActive() or hit.annot.obj_num != self.inline_text.target.obj_num) {
                self.beginFreeTextEdit(hit.page_index, hit.annot);
                return true;
            }
        }
    }
    // With Edit Text, text added earlier is edited as with the Text tool, and a line of
    // the document's text is retyped in place. While typing, a click elsewhere only
    // finishes, as the page has changed under it.
    if (button == 1 and self.tool == .edit_text) {
        if (self.freeTextAtViewport(x, y)) |hit| {
            if (!self.inline_text.isActive() or hit.annot.obj_num != self.inline_text.target.obj_num) {
                self.beginFreeTextEdit(hit.page_index, hit.annot);
                return true;
            }
        }
        if (!self.inline_text.isActive()) {
            _ = self.beginLineEdit(x, y);
            return true;
        }
    }
    if (self.inline_text.isActive()) {
        self.finishInlineText();
        if (button == 1 and (self.tool == .freetext or self.tool == .edit_text)) return true;
    }
    return false;
}

/// A primary click at (x, y): place text with the Text tool; with Select, use a form
/// field, edit text on a double click, or select the annotation there. True when done
/// with the click; false lets a link under it be followed.
pub fn click(self: *AnnotEditor, n_press: c_int, x: f64, y: f64) bool {
    const w = self.window();
    if (self.tool == .freetext) {
        const doc = w.doc orelse return true;
        if (!doc.isPdf()) {
            w.showToast("Annotations are only supported on PDF files");
            return true;
        }
        const hit = w.hitTestViewport(x, y) orelse return true;
        self.beginInlineText(.{
            .page_index = hit.page_index,
            .x_pt = hit.x_pt,
            .y_pt = hit.y_pt,
            .font_name = self.freetext_font_name,
            .font_size = self.freetext_font_size,
            .color = self.freetext_color,
        }, "");
        return true;
    }
    if (self.tool == .shape and self.shape_kind == .polygon) {
        // A click on the shape just drawn is for it, not a corner
        if (self.polygon == null and self.drawnShapeAt(x, y) != null) return true;
        self.placeCorner(n_press, x, y);
        return true;
    }
    if (self.tool == .shape) {
        // A click elsewhere is done with the shape just drawn
        if (self.drawnShapeAt(x, y) == null) self.select(null);
        return true;
    }
    if (self.tool == .note or self.tool == .caret) {
        const hit = w.hitTestViewport(x, y) orelse return true;
        const at: PointPt = .{ .x = hit.x_pt, .y = hit.y_pt };
        if (self.tool == .note) self.addNote(hit.page_index, at) else self.addCaret(hit.page_index, at);
        return true;
    }
    if (self.tool == .image) {
        const doc = w.doc orelse return true;
        if (!doc.isPdf()) {
            w.showToast("Annotations are only supported on PDF files");
            return true;
        }
        const hit = w.hitTestViewport(x, y) orelse return true;
        self.image_target = .{ .page = hit.page_index, .at = .{ .x = hit.x_pt, .y = hit.y_pt } };
        dialogs.showOpenDialog(cast(*c.GtkWindow, w.window), dialogs.imageOpenFileDialog("Add Image"), AnnotEditor, self, onImageChosen);
        return true;
    }
    if (self.tool == .redact) {
        // A mark can be selected, to delete it
        const hit = self.annotAtViewport(x, y, false);
        const mark = if (hit) |h| h.annot.annot_type == .redact else false;
        self.select(if (mark) .{ .page_index = hit.?.page_index, .obj_num = hit.?.annot.obj_num } else null);
        return true;
    }
    if (self.tool != .select) return true;

    const hit_annot = self.annotAtViewport(x, y, true);
    if (hit_annot) |hit| {
        const ref: AnnotRef = .{ .page_index = hit.page_index, .obj_num = hit.annot.obj_num };
        if (hit.annot.annot_type == .widget and !hit.annot.is_readonly) {
            const doc = w.doc orelse return true;
            switch (hit.annot.widget_type) {
                .checkbox, .radiobutton => {
                    var err_buf: [256]u8 = @splat(0);
                    doc.toggleWidget(ref.page_index, ref.obj_num, &err_buf) catch {
                        w.showErrorToast(&err_buf, "Failed to toggle form field");
                        return true;
                    };
                    self.edited(ref.page_index);
                    return true;
                },
                .text => {
                    self.beginFieldEdit(ref.page_index, hit.annot);
                    return true;
                },
                else => {},
            }
        } else if (hit.annot.annot_type == .free_text and n_press == 2) {
            self.beginFreeTextEdit(hit.page_index, hit.annot);
            return true;
        } else if ((hit.annot.annot_type == .note or hit.annot.annot_type == .caret) and n_press == 2) {
            self.select(ref);
            self.showComments(ref, false, false);
            return true;
        } else if (hit.annot.annot_type == .stamp and n_press == 2) {
            // Selected, as the first click left it, while another image is chosen
            self.select(ref);
            self.changeImage(ref);
            return true;
        }
    }

    // Select the annotation clicked, or nothing when clicking elsewhere
    self.select(if (hit_annot) |h| if (h.annot.annot_type != .widget)
        .{ .page_index = h.page_index, .obj_num = h.annot.obj_num }
    else
        null else null);
    return false;
}

/// A drag begins at (x, y), on page point `hit`: from a selection handle, a stroke of the
/// Ink tool, or with Select on an annotation that moves. True when it is the editor's.
pub fn dragBegin(self: *AnnotEditor, x: f64, y: f64, hit: ?Layout.HitResult) bool {
    const w = self.window();
    // The selection's handles resize or turn it, whatever the tool
    if (self.handleAt(x, y)) |h| {
        const sel = self.selectedAnnot() orelse return true;
        self.beginTransform(sel, if (h == .rotate) .rotate else .resize, h == .edge, x, y);
        return true;
    }
    if (self.tool == .freetext or self.tool == .edit_text) return true;
    const at = hit orelse return false;
    if (self.tool == .ink) {
        const pt: PointPt = .{ .x = at.x_pt, .y = at.y_pt };
        // A stroke away from the current drawing starts a new annotation
        if (self.ink.page != null and !self.ink.isNear(at.page_index, pt, INK_GROUP_PROXIMITY_PT)) {
            _ = self.commitInk();
        }
        self.select(null);
        self.ink.beginStroke(w.allocator, at.page_index, pt) catch return true;
        Canvas.queueDraw(w.canvas);
        return true;
    }
    if (self.tool == .shape) if (self.drawnShapeAt(x, y)) |sel| {
        self.beginTransform(sel, .move, false, x, y);
        return true;
    };
    // A polygon is placed by clicking
    if (self.tool == .shape and self.shape_kind == .polygon) return true;
    if (self.tool == .shape) {
        const pt: PointPt = .{ .x = at.x_pt, .y = at.y_pt };
        self.select(null);
        self.shape_draft = .{ .page = at.page_index, .start = pt, .end = pt };
        return true;
    }
    if (self.tool == .redact) {
        // Text is marked as it is selected; anywhere else, a box is
        if (w.textAtViewport(x, y)) return false;
        const pt: PointPt = .{ .x = at.x_pt, .y = at.y_pt };
        self.redact_area = .{ .page = at.page_index, .start = pt, .end = pt };
        return true;
    }
    if (self.tool == .select) {
        if (self.annotAtViewport(x, y, false)) |hit_a| if (hit_a.annot.isMovable()) {
            self.beginTransform(hit_a, .move, false, x, y);
            return true;
        };
    }
    return false;
}

/// The drag that began at (x0, y0) moved by (dx, dy); true when it is the editor's.
pub fn dragUpdate(self: *AnnotEditor, x0: f64, y0: f64, dx: f64, dy: f64, shift: bool) bool {
    const w = self.window();
    if (self.xform) |*t| if (t.dragging()) {
        if (!t.active) {
            if (@abs(dx) < DRAG_THRESHOLD_PX and @abs(dy) < DRAG_THRESHOLD_PX) return true;
            self.activateTransform(t);
        }
        self.updateTransform(t, x0 + dx, y0 + dy, shift);
        return true;
    };
    if (self.redact_area) |*area| {
        const scroll = w.scrollPos();
        area.end = w.docToClampedPagePt(area.page, x0 + dx + scroll.x, y0 + dy + scroll.y);
        Canvas.queueDraw(w.canvas);
        return true;
    }
    if (self.shape_draft) |*d| {
        const scroll = w.scrollPos();
        d.end = w.docToClampedPagePt(d.page, x0 + dx + scroll.x, y0 + dy + scroll.y);
        if (shift) d.end = constrainShape(self.shape_kind, d.start, d.end);
        Canvas.queueDraw(w.canvas);
        return true;
    }
    if (self.tool == .ink and self.ink.dragging) {
        const page = self.ink.page orelse return true;
        const scroll = w.scrollPos();
        const pt = w.docToClampedPagePt(page, x0 + dx + scroll.x, y0 + dy + scroll.y);
        const added = self.ink.addPoint(w.allocator, pt) catch return true;
        if (added) Canvas.queueDraw(w.canvas);
        return true;
    }
    return false;
}

/// The drag ended; true when it was the editor's.
pub fn dragEnd(self: *AnnotEditor) bool {
    const w = self.window();
    // One stroke of the drawing in progress
    if (self.tool == .ink and self.ink.dragging) {
        self.ink.endStroke(w.allocator);
        self.updateUndoRedoState();
        Canvas.queueDraw(w.canvas);
        return true;
    }
    if (self.redact_area != null) {
        self.commitRedactArea();
        Canvas.queueDraw(w.canvas);
        return true;
    }
    if (self.shape_draft != null) {
        self.commitShape();
        Canvas.queueDraw(w.canvas);
        return true;
    }
    if (self.xform) |*t| if (t.dragging()) {
        if (t.active) self.applyTransform(t) else self.dropTransform();
        Canvas.queueDraw(w.canvas);
        return true;
    };
    return false;
}

/// Mid-drag the cursor stays as it was; else what the pointer at (x, y) is over
pub fn pointerMoved(self: *AnnotEditor, x: f64, y: f64) enum { dragging, idle } {
    const w = self.window();
    // The polygon's next side follows the pointer
    if (self.polygon != null) Canvas.queueDraw(w.canvas);
    const dragging = if (self.xform) |t| t.dragging() else false;
    const handle = if (dragging) self.hover_handle else self.handleAt(x, y);
    if (!std.meta.eql(handle, self.hover_handle)) {
        self.hover_handle = handle;
        w.updateCanvasCursor();
    }
    return if (dragging) .dragging else .idle;
}

/// Page `page` has been drawn: it now shows a moved, resized or turned annotation itself
pub fn pageRendered(self: *AnnotEditor, page: usize) void {
    if (self.xform) |x| if (x.applied and x.ref.page_index == page) self.dropTransform();
}

// ---------------- Drawing ----------------

/// The drawing in progress on page `page_index`, drawn at (rx, ry)
pub fn drawInk(self: *AnnotEditor, snapshot: draw.Snapshot, page_index: usize, rx: f32, ry: f32, px_per_pt: f64) void {
    if (self.ink.page != page_index) return;
    const w = self.window();
    const line_w: f32 = @floatCast(@max(1.0, @as(f64, self.ink_stroke_width) * px_per_pt));
    var strokes = self.ink.strokeIterator();
    while (strokes.next()) |pts| {
        if (pts.len == 0) continue;
        self.ink_screen_scratch.clearRetainingCapacity();
        for (pts) |pt| {
            const vp = w.layout.pagePtToViewPt(page_index, pt.x, pt.y);
            self.ink_screen_scratch.append(w.allocator, rx + @as(f32, @floatCast(@as(f64, vp.x) * px_per_pt))) catch break;
            self.ink_screen_scratch.append(w.allocator, ry + @as(f32, @floatCast(@as(f64, vp.y) * px_per_pt))) catch break;
        }
        if (self.ink_screen_scratch.items.len >= 2) {
            draw.polyline(snapshot, self.ink_screen_scratch.items, line_w, .{ self.ink_color[0], self.ink_color[1], self.ink_color[2], 1.0 });
        }
    }
}

/// The selected annotation's outline and handles, or the picture of one being
/// transformed, on top of the pages.
pub fn drawSelection(self: *AnnotEditor, snapshot: draw.Snapshot) void {
    const w = self.window();
    if (self.xform) |t| if (t.active or t.applied) {
        const r = w.screenRect(t.page, t.currentRect(), 0.0) orelse return;
        const turned = t.kind == .rotate and t.angle != 0.0;
        if (turned) draw.pushRotation(snapshot, r.x + r.w / 2.0, r.y + r.h / 2.0, std.math.radiansToDegrees(t.angle));
        defer if (turned) draw.restore(snapshot);
        if (t.texture) |tex| draw.texture(snapshot, tex, r.x, r.y, r.w, r.h, true);
        if (!t.applied) {
            const pad = SELECTION_PAD;
            draw.border(snapshot, r.x - pad, r.y - pad, r.w + 2 * pad, r.h + 2 * pad, 1.5, .{ ACCENT[0], ACCENT[1], ACCENT[2], 0.9 });
        }
        return;
    };
    const f = self.selectionFrame() orelse return;
    const r = f.outline;
    draw.border(snapshot, r.x, r.y, r.w, r.h, 1.5, .{ ACCENT[0], ACCENT[1], ACCENT[2], 0.9 });
    if (!resizes(f.hit.annot)) return;
    const half = HANDLE_SIZE / 2.0;
    // Drawings and pictures also stretch along one axis from the middle of a side
    const sides: usize = if (stretches(f.hit.annot)) 2 else 1;
    for (0..sides) |side| for (0..4) |i| {
        const p = if (side == 0) cornerPoint(r, @intCast(i)) else edgePoint(r, @intCast(i));
        draw.rect(snapshot, p[0] - half, p[1] - half, HANDLE_SIZE, HANDLE_SIZE, .{ 1.0, 1.0, 1.0, 1.0 });
        draw.border(snapshot, p[0] - half, p[1] - half, HANDLE_SIZE, HANDLE_SIZE, 1.5, .{ ACCENT[0], ACCENT[1], ACCENT[2], 1.0 });
    };
    if (turns(f.hit.annot)) {
        const k = rotateKnob(r);
        draw.rect(snapshot, k[0] - 0.75, r.y - ROTATE_KNOB_GAP + half, 1.5, ROTATE_KNOB_GAP - half, .{ ACCENT[0], ACCENT[1], ACCENT[2], 0.9 });
        draw.rect(snapshot, k[0] - half, k[1] - half, HANDLE_SIZE, HANDLE_SIZE, .{ ACCENT[0], ACCENT[1], ACCENT[2], 1.0 });
    }
}

const SelectionFrame = struct { hit: AnnotHit, outline: geometry.ViewRect };

/// The selected annotation and its outline on screen, unless it is being typed in
fn selectionFrame(self: *AnnotEditor) ?SelectionFrame {
    const sel = self.selectedAnnot() orelse return null;
    if (self.inline_text.isActive()) return null;
    const r = self.window().screenRect(sel.page_index, sel.annot.rect, 6.0) orelse return null;
    const pad = SELECTION_PAD;
    return .{ .hit = sel, .outline = .{ .x = r.x - pad, .y = r.y - pad, .w = r.w + 2 * pad, .h = r.h + 2 * pad } };
}

fn cornerPoint(r: geometry.ViewRect, i: u2) [2]f32 {
    return switch (i) {
        0 => .{ r.x, r.y },
        1 => .{ r.x + r.w, r.y },
        2 => .{ r.x + r.w, r.y + r.h },
        3 => .{ r.x, r.y + r.h },
    };
}

fn edgePoint(r: geometry.ViewRect, i: u2) [2]f32 {
    return switch (i) {
        0 => .{ r.x + r.w / 2.0, r.y },
        1 => .{ r.x + r.w, r.y + r.h / 2.0 },
        2 => .{ r.x + r.w / 2.0, r.y + r.h },
        3 => .{ r.x, r.y + r.h / 2.0 },
    };
}

fn rotateKnob(r: geometry.ViewRect) [2]f32 {
    return .{ r.x + r.w / 2.0, r.y - ROTATE_KNOB_GAP };
}

/// The selection handle at widget point (x, y). Text and drawings resize; drawings turn.
fn handleAt(self: *AnnotEditor, x: f64, y: f64) ?SelectionHandle {
    if (self.xform) |t| if (t.dragging()) return null;
    const f = self.selectionFrame() orelse return null;
    if (!resizes(f.hit.annot)) return null;
    const px: f32 = @floatCast(x);
    const py: f32 = @floatCast(y);
    const near = struct {
        fn within(p: [2]f32, qx: f32, qy: f32) bool {
            return @abs(p[0] - qx) <= HANDLE_REACH and @abs(p[1] - qy) <= HANDLE_REACH;
        }
    }.within;
    for (0..4) |i| {
        if (near(cornerPoint(f.outline, @intCast(i)), px, py)) return .{ .corner = @intCast(i) };
    }
    if (!stretches(f.hit.annot)) return null;
    // A picture or ellipse keeps an upright box: turning it would only resize it
    if (turns(f.hit.annot) and near(rotateKnob(f.outline), px, py)) return .rotate;
    for (0..4) |i| {
        if (near(edgePoint(f.outline, @intCast(i)), px, py)) return .{ .edge = @intCast(i) };
    }
    return null;
}

/// Whether annotation `a` has handles to resize it: a note's icon and a caret keep their size
fn resizes(a: PageAnnot) bool {
    return a.isMovable() and a.annot_type != .note and a.annot_type != .caret;
}

/// Whether annotation `a` turns: drawings, lines and polygons are points, which turn,
/// and rectangles become polygons too; the boxes of pictures and ellipses stay upright
fn turns(a: PageAnnot) bool {
    if (a.annot_type == .ink) return true;
    if (a.annot_type != .shape) return false;
    // A rectangle turned becomes a polygon
    return !std.mem.eql(u8, a.subtypeName(), "Circle");
}

/// Whether annotation `a` stretches along one axis from the middle of a side
fn stretches(a: PageAnnot) bool {
    return a.annot_type == .ink or a.annot_type == .stamp or a.annot_type == .shape;
}

// ---------------- Moving, resizing and turning ----------------

/// Start dragging annotation `hit` from widget point (x, y).
fn beginTransform(self: *AnnotEditor, hit: AnnotHit, kind: TransformKind, from_side: bool, x: f64, y: f64) void {
    const w = self.window();
    self.dropTransform();
    const page = hit.page_index;
    const scroll = w.scrollPos();
    const pt = w.docToClampedPagePt(page, x + scroll.x, y + scroll.y);
    var t: Transform = .{
        .ref = .{ .page_index = page, .obj_num = hit.annot.obj_num },
        .page = page,
        .annot_type = hit.annot.annot_type,
        .kind = kind,
        .rect = hit.annot.rect,
        .font_size = hit.annot.font_size,
        .start = if (kind == .rotate) .{ .x = @floatCast(x), .y = @floatCast(y) } else pt,
    };
    if (kind == .resize) {
        // The rectangle corner nearest the press is dragged, the opposite one stays
        const r = hit.annot.rect;
        const left = @abs(pt.x - r.x0) < @abs(pt.x - r.x1);
        const top = @abs(pt.y - r.y0) < @abs(pt.y - r.y1);
        t.corner = .{ .x = if (left) r.x0 else r.x1, .y = if (top) r.y0 else r.y1 };
        t.anchor = .{ .x = if (left) r.x1 else r.x0, .y = if (top) r.y1 else r.y0 };
        if (from_side) {
            // A side scales the page axis across it: whichever edge is nearer the press
            const dx = @min(@abs(pt.x - r.x0), @abs(pt.x - r.x1));
            const dy = @min(@abs(pt.y - r.y0), @abs(pt.y - r.y1));
            t.axes = if (dx < dy) .x else .y;
        }
    }
    self.xform = t;
}

/// Past the drag threshold: draw the annotation as a picture that follows the pointer,
/// and the page without it.
fn activateTransform(self: *AnnotEditor, t: *Transform) void {
    const w = self.window();
    t.active = true;
    const doc = w.doc orelse return;
    const scale: f32 = @floatCast(w.layout.zoom * geometry.PT_TO_CSS_PX * w.surface_scale);
    if (doc.renderAnnot(t.ref.page_index, t.ref.obj_num, scale, w.layout.rotation_deg, w.dark_mode)) |pix| {
        t.texture = draw.textureFromRgba(pix.samples, pix.len, pix.width, pix.height, pix.stride, true, &Document.freeSamples);
    }
    doc.setHiddenAnnot(t.ref);
    w.invalidateAndRerenderPage(t.ref.page_index);
}

fn updateTransform(self: *AnnotEditor, t: *Transform, x: f64, y: f64, shift: bool) void {
    const w = self.window();
    const scroll = w.scrollPos();
    const page = t.ref.page_index;
    switch (t.kind) {
        .move => {
            // Onto the page under the pointer; between pages, the last one
            if (w.hitTestViewport(x, y)) |hit| t.page = hit.page_index;
            // The point grabbed lands under the pointer, on whichever page, as far as the
            // annotation stays on it
            const pt = w.docToClampedPagePt(t.page, x + scroll.x, y + scroll.y);
            const moved = t.rect.offset(pt.x - t.start.x, pt.y - t.start.y).shiftedOnto(w.layout.page_sizes_pt[t.page]);
            t.dx = moved.x0 - t.rect.x0;
            t.dy = moved.y0 - t.rect.y0;
        },
        .resize => {
            const pt = w.docToClampedPagePt(page, x + scroll.x, y + scroll.y);
            const a = t.anchor;
            const width = t.corner.x - a.x;
            const height = t.corner.y - a.y;
            if (width == 0.0 or height == 0.0) return;
            // Never flip, nor shrink below a few points
            var sx = @max((pt.x - a.x) / width, 4.0 / @abs(width));
            var sy = @max((pt.y - a.y) / height, 4.0 / @abs(height));
            // Text scales its font; drawings keep their proportions unless Shift is held
            switch (t.axes) {
                .x => sy = 1.0,
                .y => sx = 1.0,
                .both => if (t.annot_type == .free_text or !shift) {
                    sx = @max(sx, sy);
                    sy = sx;
                },
            }
            if (t.annot_type == .free_text and t.font_size > 0.0) {
                const size = std.math.clamp(@round(t.font_size * sx * 2.0) / 2.0, MIN_FONT_PT, MAX_FONT_PT);
                sx = size / t.font_size;
                sy = sx;
            }
            t.sx = sx;
            t.sy = sy;
        },
        .rotate => {
            const r = w.screenRect(page, t.rect, 0.0) orelse return;
            const cx = r.x + r.w / 2.0;
            const cy = r.y + r.h / 2.0;
            const px: f32 = @floatCast(x);
            const py: f32 = @floatCast(y);
            var angle = std.math.atan2(py - cy, px - cx) - std.math.atan2(t.start.y - cy, t.start.x - cx);
            if (shift) {
                const step = std.math.degreesToRadians(15.0);
                angle = @round(angle / step) * step;
            }
            t.angle = angle;
        },
    }
    Canvas.queueDraw(w.canvas);
}

/// Apply the dragged change to the document, as one undo step.
fn applyTransform(self: *AnnotEditor, t: *Transform) void {
    const w = self.window();
    t.applied = true;
    const doc = w.doc orelse return;
    doc.setHiddenAnnot(null);
    const page = t.ref.page_index;
    var err_buf: [256]u8 = @splat(0);
    const changed = switch (t.kind) {
        .move => @abs(t.dx) >= 0.5 or @abs(t.dy) >= 0.5,
        .resize => @abs(t.sx - 1.0) > 0.001 or @abs(t.sy - 1.0) > 0.001,
        .rotate => @abs(t.angle) > 0.001,
    };
    if (!changed and t.page == page) return w.invalidateAndRerenderPage(page);
    if (t.kind == .move and t.page != page) return self.moveToPage(t);

    if (t.kind == .resize and t.annot_type == .free_text) {
        // Text grows with its font, from where its top-left corner lands
        const hit = self.findAnnot(t.ref) orelse return w.invalidateAndRerenderPage(page);
        const r = t.currentRect();
        self.restyleFreeTextAt(hit, hit.annot.font_name, t.font_size * t.sx, hit.annot.color, .{ .x = r.x0, .y = r.y0 }, false);
        return;
    }
    const r = t.rect;
    const m: Matrix = switch (t.kind) {
        .move => .translate(t.dx, t.dy),
        .resize => .scaleAbout(t.sx, t.sy, t.anchor.x, t.anchor.y),
        .rotate => .rotateAbout(t.angle, (r.x0 + r.x1) / 2.0, (r.y0 + r.y1) / 2.0),
    };
    const border_scale = if (t.kind == .resize) @sqrt(t.sx * t.sy) else 1.0;
    doc.transformAnnot(page, t.ref.obj_num, m, border_scale, false, &err_buf) catch {
        w.showErrorToast(&err_buf, "Failed to change annotation");
        return w.invalidateAndRerenderPage(page);
    };
    self.edited(page);
}

/// Apply a move onto another page: the annotation leaves its page for that one
fn moveToPage(self: *AnnotEditor, t: *Transform) void {
    const w = self.window();
    const doc = w.doc orelse return;
    const from = t.ref.page_index;
    var err_buf: [256]u8 = @splat(0);
    const moved = doc.moveAnnotToPage(from, t.ref.obj_num, t.page, .translate(t.dx, t.dy), &err_buf) catch {
        w.showErrorToast(&err_buf, "Failed to move annotation");
        return w.invalidateAndRerenderPage(from);
    };
    const ref: AnnotRef = .{ .page_index = t.page, .obj_num = moved };
    if (self.selected) |s| if (s.eql(t.ref)) {
        self.selected = ref;
    };
    // The picture stays where it landed until its new page is drawn
    t.ref = ref;
    w.session.setDirty(true);
    w.invalidateAndRerenderPages(&.{ from, t.page });
    self.syncBar();
}

pub fn dropTransform(self: *AnnotEditor) void {
    const t = self.xform orelse return;
    self.xform = null;
    if (t.texture) |tex| draw.unref(tex);
    if (t.active and !t.applied) {
        const w = self.window();
        if (w.doc) |doc| doc.setHiddenAnnot(null);
        w.invalidateAndRerenderPage(t.ref.page_index);
    }
}

// ---------------- Drawings ----------------

/// Add the drawing in progress to its page, as one Ink annotation, and return it
pub fn commitInk(self: *AnnotEditor) ?AnnotRef {
    const w = self.window();
    const page = self.ink.page orelse return null;
    defer self.ink.clear();
    const doc = w.doc orelse return null;
    if (!self.ink.hasStrokes()) return null;

    var err_buf: [256]u8 = @splat(0);
    const obj = doc.addInk(page, self.ink.strokes.items, self.ink.points.items, self.ink_stroke_width, self.ink_color, 1.0, &err_buf) catch {
        w.showErrorToast(&err_buf, "Failed to add ink annotation");
        return null;
    };
    self.edited(page);
    return .{ .page_index = page, .obj_num = obj };
}

/// Enter or Esc: add the drawing in progress and select it, so its handles resize and
/// turn it, and the arrow keys move it, whatever the tool
pub fn finishInk(self: *AnnotEditor) void {
    if (self.commitInk()) |ref| self.select(ref);
}

// ---------------- Text typed on the page ----------------

/// Restyle the text being typed. New text sets the Text tool's style for the next too.
fn restyleInlineText(self: *AnnotEditor, font_name: [16]u8, font_size: f32, color: [3]f32) void {
    var display = color;
    if (self.window().dark_mode) display = dark.color(color);
    self.inline_text.setStyle(font_name, font_size, color, display);
    if (self.inline_text.target.obj_num == 0) {
        self.freetext_font_name = font_name;
        self.freetext_font_size = font_size;
        self.freetext_color = color;
    }
}

/// Type on the page: new text at `target`, or the FreeText annotation `target.obj_num`,
/// which is hidden from the page meanwhile so its text does not show twice.
fn beginInlineText(self: *AnnotEditor, target: InlineText.Target, initial_text: []const u8) void {
    const w = self.window();
    // The text may live in the page's annotation cache, which the steps below invalidate
    const text = w.allocator.dupe(u8, initial_text) catch return;
    defer w.allocator.free(text);
    self.finishInlineText();
    self.selected = null;
    const doc = w.doc orelse return;
    if (target.obj_num != 0) {
        doc.setHiddenAnnot(.{ .page_index = target.page_index, .obj_num = target.obj_num });
        w.invalidateAndRerenderPage(target.page_index);
    }
    self.finishField();
    // Show the text in the colour the page will draw it in
    var rgb = target.color;
    if (w.dark_mode) rgb = dark.color(target.color);
    self.inline_text.begin(w.canvas, target, text, rgb, &onPlaceInlineText, &onInlineTextDone, self);
    self.syncBar();
}

/// Retype the line of page text at viewport point (x, y), in the standard font, size and
/// colour closest to its own; false when there is no such line
fn beginLineEdit(self: *AnnotEditor, x: f64, y: f64) bool {
    const w = self.window();
    const doc = w.doc orelse return false;
    if (!doc.isPdf()) return false;
    const hit = w.hitTestViewport(x, y) orelse return false;
    const line = doc.lineAt(w.allocator, hit.page_index, hit.x_pt, hit.y_pt) orelse return false;
    defer line.deinit(w.allocator);
    const size = std.math.clamp(@round(line.size * 2.0) / 2.0, MIN_FONT_PT, MAX_FONT_PT);
    self.beginInlineText(.{
        .page_index = hit.page_index,
        .x_pt = line.origin.x,
        // The editor's first baseline lands on the line's
        .y_pt = line.origin.y - size * InlineText.BASELINE_EM,
        .font_name = fontNameBuf(@backingInt(line.family)),
        .font_size = size,
        .color = line.color,
        .replaces = .{ .bbox = line.rect, .band = line.band() },
    }, line.text);
    Canvas.queueDraw(w.canvas);
    return true;
}

/// Cover the line of page text being retyped on page `page_index`, drawn at (rx, ry),
/// so only the editor's text shows
pub fn drawReplacedLine(self: *AnnotEditor, snapshot: draw.Snapshot, page_index: usize, rx: f32, ry: f32) void {
    if (!self.inline_text.isActive()) return;
    const t = self.inline_text.target;
    const r = t.replaces orelse return;
    if (t.page_index != page_index) return;
    const w = self.window();
    const paper: [3]f32 = if (w.dark_mode) dark.color(.{ 1.0, 1.0, 1.0 }) else .{ 1.0, 1.0, 1.0 };
    const s = w.pageRectToScreen(page_index, rx, ry, .{
        .x0 = r.bbox.x0 - 1.0,
        .y0 = r.bbox.y0 - 1.0,
        .x1 = r.bbox.x1 + 1.0,
        .y1 = r.bbox.y1 + 1.0,
    }, 0.0);
    draw.rect(snapshot, s.x, s.y, s.w, s.h, .{ paper[0], paper[1], paper[2], 1.0 });
}

fn onPlaceInlineText(userdata: ?*anyopaque, _: *c.GtkWidget) void {
    const self: *AnnotEditor = cast(*AnnotEditor, userdata orelse return);
    const w = self.window();
    const t = self.inline_text.target;
    if (t.page_index >= w.layout.pageCount()) return self.inline_text.hide();
    const scroll = w.scrollPos();
    const page = w.layout.page_rects[t.page_index];
    const v = w.layout.pagePtToViewPt(t.page_index, t.x_pt, t.y_pt);
    const px_per_pt = w.layout.zoom * geometry.PT_TO_CSS_PX;
    self.inline_text.allocate(
        page.x - scroll.x + @as(f64, v.x) * px_per_pt,
        page.y - scroll.y + @as(f64, v.y) * px_per_pt,
        @as(f64, t.font_size) * px_per_pt,
        w.layout.rotation_deg,
    );
}

/// Esc or Ctrl+Enter in the editor: commit the text and select it, so the arrow keys
/// move it and Enter edits it again, whatever the tool.
fn onInlineTextDone(userdata: ?*anyopaque) void {
    const self: *AnnotEditor = cast(*AnnotEditor, userdata orelse return);
    self.select(self.commitInlineText());
}

pub fn finishInlineText(self: *AnnotEditor) void {
    _ = self.commitInlineText();
}

/// Apply the text typed on the page: add, update or (when emptied) delete the FreeText
/// annotation. Returns the text annotation now on the page, if any.
fn commitInlineText(self: *AnnotEditor) ?AnnotRef {
    const w = self.window();
    const done = self.inline_text.finish(w.allocator) orelse return null;
    defer w.allocator.free(done.text);
    defer self.syncBar();
    const doc = w.doc orelse return null;
    const t = done.target;
    if (t.replaces != null) return self.commitLineEdit(done);
    const editing = t.obj_num != 0;
    if (editing) doc.setHiddenAnnot(null);
    if (t.page_index >= w.layout.page_sizes_pt.len) return null;
    var ref: AnnotRef = .{ .page_index = t.page_index, .obj_num = t.obj_num };

    if (editing and !done.modified) {
        w.invalidateAndRerenderPage(t.page_index);
        return ref;
    }
    if (done.isBlank()) {
        if (!editing) return null;
        var err_buf: [256]u8 = @splat(0);
        doc.deleteAnnot(t.page_index, t.obj_num, &err_buf) catch {
            w.showErrorToast(&err_buf, "Failed to delete text annotation");
            w.invalidateAndRerenderPage(t.page_index);
            return ref;
        };
        self.edited(t.page_index);
        return null;
    }

    // An empty name makes the C side fall back to "Helv"
    const font_z = t.fontName();
    // Where it was typed, even if it runs off the page: the writer saw it do so
    const rect = done.annotRect();
    var err_buf: [256]u8 = @splat(0);
    const result = if (editing)
        doc.updateFreeText(t.page_index, t.obj_num, rect, done.text, font_z, t.font_size, t.color, false, &err_buf)
    else if (doc.addFreeText(t.page_index, rect, done.text, font_z, t.font_size, t.color, &err_buf)) |obj_num| {
        ref.obj_num = obj_num;
    } else |e| e;
    _ = result catch {
        w.showErrorToast(&err_buf, "Failed to save text annotation");
        w.invalidateAndRerenderPage(t.page_index);
        return if (editing) ref else null;
    };
    self.edited(t.page_index);
    return ref;
}

/// Apply a retyped line of page text: remove the line's text and write the new one in
/// its place, or only remove it when emptied. Unchanged, the page is left alone.
fn commitLineEdit(self: *AnnotEditor, done: InlineText.Committed) ?AnnotRef {
    const w = self.window();
    const t = done.target;
    Canvas.queueDraw(w.canvas);
    if (!done.modified) return null;
    const doc = w.doc orelse return null;
    const text: [:0]const u8 = if (done.isBlank()) "" else done.text;
    var err_buf: [256]u8 = @splat(0);
    const obj = doc.replaceText(t.page_index, t.replaces.?.band, done.annotRect(), text, t.fontName(), t.font_size, t.color, &err_buf) catch {
        w.showErrorToast(&err_buf, "Failed to edit text");
        return null;
    };
    self.edited(t.page_index);
    return if (obj) |o| .{ .page_index = t.page_index, .obj_num = o } else null;
}

/// Edit the text of annotation `ref`: in place for added text, in a popover for a note
pub fn editAnnot(self: *AnnotEditor, ref: AnnotRef) void {
    const hit = self.findAnnot(ref) orelse return;
    switch (hit.annot.annot_type) {
        .free_text => self.beginFreeTextEdit(ref.page_index, hit.annot),
        .note, .caret => self.showComments(ref, false, false),
        else => {},
    }
}

fn beginFreeTextEdit(self: *AnnotEditor, page_index: usize, a: PageAnnot) void {
    self.beginInlineText(.{
        .page_index = page_index,
        .x_pt = a.rect.x0,
        .y_pt = a.rect.y0,
        .font_name = a.font_name,
        .font_size = a.font_size,
        .color = a.color,
        .obj_num = a.obj_num,
    }, if (a.contents) |s| s else "");
}

// ---------------- Form fields ----------------

// ---------------- Form fields ----------------

/// Whether a click or the keyboard fills in, ticks or picks form field `a`
fn isFillable(a: PageAnnot) bool {
    if (a.annot_type != .widget or a.is_readonly) return false;
    return switch (a.widget_type) {
        .text, .checkbox, .radiobutton => true,
        else => false,
    };
}

/// Fill in text field, or focus checkbox or radio button, `field` of page `page_index`
fn beginFieldEdit(self: *AnnotEditor, page_index: usize, field: PageAnnot) void {
    const w = self.window();
    // Its text lives in the page's annotation cache, which finishing may invalidate
    const text = w.allocator.dupe(u8, if (field.contents) |s| s else "") catch return;
    defer w.allocator.free(text);
    self.finishPending();
    self.selected = null;
    const kind: FieldEditor.Kind = if (field.widget_type == .text) .text else .toggle;
    self.field_editor.begin(w.allocator, w.canvas, .{
        .page_index = page_index,
        .obj_num = field.obj_num,
        .kind = kind,
    }, text, w.dark_mode, &onPlaceField, &onFieldAction, self);
    Canvas.queueDraw(w.canvas);
}

/// The form field `obj_num` of page `page_index`, as listed now
fn fieldAnnot(self: *AnnotEditor, page_index: usize, obj_num: i32) ?PageAnnot {
    const doc = self.window().doc orelse return null;
    for (doc.getPageAnnots(page_index)) |a| if (a.obj_num == obj_num) return a;
    return null;
}

fn onPlaceField(userdata: ?*anyopaque, _: *c.GtkWidget) void {
    const self: *AnnotEditor = cast(*AnnotEditor, userdata orelse return);
    const f = self.field_editor.field;
    const annot = self.fieldAnnot(f.page_index, f.obj_num) orelse return self.field_editor.hide();
    const r = self.window().screenRect(f.page_index, annot.rect, 0.0) orelse return self.field_editor.hide();
    self.field_editor.allocate(r);
}

fn onFieldAction(userdata: ?*anyopaque, action: FieldEditor.Action) void {
    const self: *AnnotEditor = cast(*AnnotEditor, userdata orelse return);
    const w = self.window();
    const f = self.field_editor.field;
    switch (action) {
        .next, .previous => {
            self.finishField();
            const next = self.adjacentField(f.page_index, f.obj_num, action == .next) orelse return;
            self.revealField(next.page_index, next.annot);
            self.beginFieldEdit(next.page_index, next.annot);
        },
        .done => self.finishField(),
        .cancel => self.field_editor.cancel(w.allocator, true),
        .toggle => {
            const doc = w.doc orelse return;
            var err_buf: [256]u8 = @splat(0);
            doc.toggleWidget(f.page_index, f.obj_num, &err_buf) catch {
                return w.showErrorToast(&err_buf, "Failed to toggle form field");
            };
            self.edited(f.page_index);
        },
    }
}

/// The fillable form field after (or before) field `obj_num` of page `page_index`, in
/// page order and then the order each page lists them in, which is their tab order;
/// from the last field, the first
fn adjacentField(self: *AnnotEditor, page_index: usize, obj_num: i32, forward: bool) ?struct { page_index: usize, annot: PageAnnot } {
    const doc = self.window().doc orelse return null;
    const count = doc.pageCount();
    if (count == 0) return null;
    var page = page_index;
    // The current field's place on its page, then each page in turn, all the way round
    var start: ?usize = blk: {
        for (doc.getPageAnnots(page), 0..) |a, i| if (a.obj_num == obj_num) break :blk i;
        break :blk null;
    };
    for (0..count + 1) |_| {
        const annots = doc.getPageAnnots(page);
        if (forward) {
            const from = if (start) |i| i + 1 else 0;
            for (annots[@min(from, annots.len)..]) |a| if (isFillable(a)) return .{ .page_index = page, .annot = a };
            page = (page + 1) % count;
        } else {
            const to = start orelse annots.len;
            var i = @min(to, annots.len);
            while (i > 0) {
                i -= 1;
                if (isFillable(annots[i])) return .{ .page_index = page, .annot = annots[i] };
            }
            page = (page + count - 1) % count;
        }
        start = null;
    }
    return null;
}

/// Scroll field `annot` of page `page_index` into view, unless it is in it
fn revealField(self: *AnnotEditor, page_index: usize, annot: PageAnnot) void {
    const w = self.window();
    if (w.screenRect(page_index, annot.rect, 0.0)) |r| {
        const vp = Canvas.getViewport(w.canvas);
        if (r.y >= 0 and r.y + r.h <= @as(f32, @floatFromInt(vp.h)) and r.x >= 0 and r.x + r.w <= @as(f32, @floatFromInt(vp.w))) return;
    }
    // Some room above it, for what labels it
    w.showPageAt(page_index, @max(0.0, annot.rect.y0 - 48.0));
}

/// Keep the text typed in the field being filled in, if any
pub fn finishField(self: *AnnotEditor) void {
    const w = self.window();
    const done = self.field_editor.finish(w.allocator) orelse return;
    defer w.allocator.free(done.text);
    if (!done.modified) return;
    const doc = w.doc orelse return;
    var err_buf: [256]u8 = @splat(0);
    doc.setTextWidgetValue(done.field.page_index, done.field.obj_num, done.text, &err_buf) catch {
        return w.showErrorToast(&err_buf, "Failed to update form field");
    };
    self.edited(done.field.page_index);
}

test {
    _ = Ink;
}
