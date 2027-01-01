//! Annotation tool state, toolbar synchronization, creation workflows, and input dispatch.
const Annotator = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const c = @import("c");

const Document = @import("core").Document;
const fonts = @import("fonts.zig");
const PageAnnot = Document.PageAnnot;
const AnnotType = Document.AnnotType;
const AnnotRef = Document.AnnotRef;
const SelectionRect = Document.SelectionRect;
const Layout = @import("core").Layout;
const geometry = @import("core").geometry;
const PointPt = geometry.PointPt;
const Window = @import("Window.zig");
pub const Bar = @import("Annotator/Bar.zig");
const Ink = @import("Annotator/Ink.zig");
pub const InlineText = @import("Annotator/InlineText.zig");
const FieldEditor = @import("Annotator/FieldEditor.zig");
const FieldProperties = @import("Annotator/FieldProperties.zig");
const attachments = @import("attachments.zig");
const Comments = @import("Annotator/Comments.zig");
pub const MarkupPicker = @import("Annotator/MarkupPicker.zig");
const SignaturePlacement = @import("Annotator/SignaturePlacement.zig");
const Transform = @import("Annotator/Transform.zig");
const Overlays = @import("Annotator/Overlays.zig");
const signatures = @import("signatures.zig");
const Canvas = @import("Canvas.zig");
const dialogs = @import("dialogs.zig");
const draw = @import("draw.zig");
const settings = @import("settings.zig");
const ui = @import("ui.zig");
const cast = ui.cast;
const i18n = @import("i18n.zig");
const tr = i18n.tr;

const Tool = Bar.Tool;
const EditKind = enum { move, restyle };

/// Minimum and maximum FreeText font sizes in PDF points.
pub const MIN_FONT_PT = 6.0;
pub const MAX_FONT_PT = 300.0;
const EDIT_MERGE_US = 2 * std.time.us_per_s;
const INK_GROUP_PROXIMITY_PT: f32 = 80.0;
const DRAG_THRESHOLD_PX = 4.0;
const ACCENT = draw.accent;
const REDACT_FILL = [4]f32{ 0.0, 0.0, 0.0, 0.3 };
const REDACT_BORDER = [4]f32{ 0.88, 0.11, 0.14, 1.0 };
const MIN_REDACT_PT = 2.0;
const MIN_FIELD_PT = 6.0;
const MIN_SHAPE_PT = 3.0;

/// Forwarding wrapper for the context menu's saved-signature picker buttons.
pub const SignaturePicker = struct {
    /// Returns picker widget for saved signatures (newest first), or null if none exist.
    pub fn create(allocator: Allocator, annotator: *Annotator) ?*c.GtkWidget {
        const paths = signatures.list(allocator, annotator.window().io);
        defer ui.freePaths(allocator, paths);
        if (paths.len == 0) return null;
        return signatures.pickerButtons(paths, &onClicked, annotator);
    }

    fn onClicked(btn: *c.GtkButton, data: ?*anyopaque) callconv(.c) void {
        cast(*Annotator, data.?).addSignatureAtContext(signatures.pickedPath(btn) orelse return);
    }
};

/// Top-most annotation hit at a point; `annot.contents` is borrowed from the page annotation cache.
pub const AnnotHit = struct {
    page_index: usize,
    annot: PageAnnot,

    pub fn ref(h: AnnotHit) AnnotRef {
        return .{ .page_index = h.page_index, .obj_num = h.annot.obj_num };
    }
};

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
colors: std.EnumArray(Tool, [3]f32) = .initDefault(MarkupPicker.colors[0], .{
    .freetext = .{ 0.10, 0.10, 0.12 },
    .caret = ACCENT,
    .shape = .{ 0.88, 0.11, 0.14 },
    .ink = .{ 0.10, 0.17, 0.36 },
    .redact = .{ 0, 0, 0 },
}),
redact_text: [4 * Bar.OVERLAY_MAX_CHARS:0]u8 = @splat(0),
redact_repeat: bool = false,
markup_kind: Document.Markup = .highlight,
pending_file: ?PendingFile = null,
menu_markup: ?AnnotRef = null,
linking: ?struct { page: usize, rects: []SelectionRect } = null,
shape_kind: Document.Shape = .arrow,
shape_width: f32 = 2.0,
field_kind: Document.FieldKind = .text,
radio_join: ?Document.AnnotRef = null,
area: ?AreaDraft = null,
signature_placement: SignaturePlacement = .{},
polygon: ?PolygonDraft = null,
comments: Comments = .{},
freetext_font: Document.FreeTextFont = .sans,
freetext_font_size: f32 = 12.0,
ink_stroke_width: f32 = 2.0,
field_editor: FieldEditor = .{},
inline_text: InlineText = .{},
whole_font_then: ?Overlays.AfterWholeFont = null,
doc_families: fonts.DocFamilies = .{},
doc_families_of: ?struct { doc: *Document, changes: u64 } = null,
ink: Ink = .{},
ink_screen_scratch: std.ArrayList(f32) = .empty,
snap_targets_scratch: std.ArrayList(geometry.RectPt) = .empty,
xform: ?Transform.State = null,
hover_handle: ?Transform.SelectionHandle = null,
paste_cancel: ?*c.GCancellable = null,
paste_target: struct { page: usize, at: ?PointPt } = .{ .page = 0, .at = null },
selected: ?AnnotRef = null,
last_edit: ?struct { kind: EditKind, annot: AnnotRef, undo: Document.UndoState, time_us: i64 } = null,

const Spot = struct { page: usize, at: PointPt };
const PendingFile = union(enum) { image: Spot, change_image: AnnotRef, attach: Spot };
const AreaDraft = struct { kind: enum { shape, redact, field }, page: usize, start: PointPt, end: PointPt };

/// Owning `Window` (resolved via `@fieldParentPtr`).
pub fn window(self: *Annotator) *Window {
    return @fieldParentPtr("annotator", self);
}

/// Release owned buffers, scratch lists, and active placement/clipboard state.
pub fn deinit(self: *Annotator, allocator: Allocator) void {
    Transform.cancelPaste(self);
    self.signature_placement.release();
    if (self.linking) |l| allocator.free(l.rects);
    self.ink.deinit(allocator);
    self.ink_screen_scratch.deinit(allocator);
    self.snap_targets_scratch.deinit(allocator);
    self.doc_families.deinit(allocator);
}

/// Clear all active annotation/editor state when closing or switching documents.
pub fn reset(self: *Annotator, update_ui: bool) void {
    const allocator = self.window().allocator;
    Transform.cancelPaste(self);
    self.dropLinking();
    self.field_editor.cancel(allocator, update_ui);
    self.radio_join = null;
    self.comments.cancel();
    self.inline_text.cancel(update_ui);
    self.whole_font_then = null;
    self.ink.release(allocator);
    self.ink_screen_scratch.clearAndFree(allocator);
    self.snap_targets_scratch.clearAndFree(allocator);
    Transform.drop(self);
    self.area = null;
    self.signature_placement.cancel();
    self.polygon = null;
    self.selected = null;
    self.last_edit = null;
    self.menu_markup = null;
    self.pending_file = null;
    self.inline_text.doc_families = &.{};
    self.window().annot_bar.clearDocFamilies(update_ui);
    self.doc_families.deinit(allocator);
    self.doc_families_of = null;
}

pub fn fontOf(a: PageAnnot) Document.FreeTextFont {
    return .of(std.mem.sliceTo(&a.font_name, 0));
}

/// Select `tool` from the toolbar; returns false if deferred behind a whole-font confirmation prompt.
pub fn pickTool(self: *Annotator, tool: Tool) bool {
    if (Overlays.askWholeFont(self, .{ .tool = tool })) {
        _ = c.g_idle_add_once(&onToolKept, self);
        return false;
    }
    self.setTool(tool);
    return true;
}

fn onToolKept(userdata: ?*anyopaque) callconv(.c) void {
    const self = cast(*Annotator, userdata.?);
    self.window().annot_bar.setTool(self.tool);
    self.syncBar();
}

/// Switch active tool, committing pending drafts and updating the toolbar and cursor.
pub fn setTool(self: *Annotator, tool: Tool) void {
    const w = self.window();
    Overlays.finishInlineText(self);
    Overlays.finishField(self);
    self.finishPolygon();
    if (tool != self.tool) self.commitInk();
    self.tool = tool;
    self.radio_join = null;
    if (tool == .edit_text) fonts.readInstalledFamilies(w.io, Overlays.onInstalledFamilies);
    if (tool != .select) self.selected = null;
    w.annot_bar.setTool(tool);
    if (!w.selection.isEmpty() and (tool == .highlight or tool == .redact)) self.markSelection();
    self.syncBar();
    Canvas.queueDraw(w.canvas);
    w.hover = .none;
    w.updateCanvasCursor();
}

/// Commit any in-progress comments, polygon, field editor, inline text, and ink strokes.
pub fn finishPending(self: *Annotator) void {
    self.comments.finish();
    self.finishPolygon();
    Overlays.finishField(self);
    Overlays.finishInlineText(self);
    self.commitInk();
}

/// Refresh toolbar and window action sensitivity for undo/redo.
pub fn updateUndoRedoState(self: *Annotator) void {
    const w = self.window();
    const has_ink_strokes = self.ink.hasStrokes();
    const st: Document.UndoState = if (w.doc) |d| d.undoState() else .{ .current = 0, .steps = 0 };
    const editing = self.inline_text.isActive();
    const can_undo = if (editing) self.inline_text.canUndo() else has_ink_strokes or st.current > 0;
    const can_redo = if (editing) self.inline_text.canRedo() else !has_ink_strokes and st.current < st.steps;
    w.annot_bar.setUndoRedo(can_undo, can_redo);
    const actions = ui.cast(*c.GActionMap, w.window);
    ui.setActionEnabled(actions, "undo", can_undo);
    ui.setActionEnabled(actions, "redo", can_redo);
}

/// Undo the active inline-text edit, last uncommitted ink stroke, or document step.
pub fn undo(self: *Annotator) void {
    const w = self.window();
    if (self.inline_text.isActive()) {
        self.inline_text.undo();
        return self.refocusAfterToolbar();
    }
    Overlays.finishField(self);
    if (self.ink.hasStrokes()) {
        self.ink.popStroke();
        self.updateUndoRedoState();
        Canvas.queueDraw(w.canvas);
        return;
    }
    const doc = w.doc orelse return;
    if (!doc.canUndo()) return;
    _ = doc.undo() catch return w.showDocError(tr("Couldn't undo"));
    Transform.drop(self);
}

/// Redo the active inline-text edit or document step.
pub fn redo(self: *Annotator) void {
    const w = self.window();
    if (self.inline_text.isActive()) {
        self.inline_text.redo();
        return self.refocusAfterToolbar();
    }
    Overlays.finishField(self);
    if (self.ink.hasStrokes()) return;
    const doc = w.doc orelse return;
    if (!doc.canRedo()) return;
    _ = doc.redo() catch return w.showDocError(tr("Couldn't redo"));
    Transform.drop(self);
}

/// Synchronize the annotation toolbar options with active inline text, selection, or tool defaults.
pub fn syncBar(self: *Annotator) void {
    const bar = self.window().annot_bar;
    if (!bar.built) return;
    if (self.inline_text.isActive()) {
        const t = self.inline_text.target;
        if (t.replaces) |r| if (r.recognized) return bar.showOptions(.edit_text);
        if (self.inline_text.look()) |look| {
            bar.showTextLook(look);
            bar.setColor(look.char.color);
            bar.setFont(t.font, @round(look.char.size * 2.0) / 2.0);
            return;
        }
        bar.showOptions(.freetext);
        bar.setFont(t.font, t.font_size);
        bar.setColor(t.color);
        return;
    }
    if (self.selected != null) {
        if (self.selectedAnnot()) |sel| {
            const a = sel.annot;
            const markup = Document.Markup.of(a.annot_type);
            const kind = toolOf(a.annot_type);
            bar.showOptions(kind);
            if (a.annot_type == .stamp) bar.showChangeImage();
            bar.setColor(a.color);
            if (markup) |m| bar.setMarkup(m);
            if (kind == .freetext) bar.setFont(fontOf(a), a.font_size);
            if ((kind == .ink or kind == .shape) and a.border_width > 0.0) bar.setStrokeWidth(a.border_width);
            if (kind == .redact) {
                var buf: [@sizeOf(@TypeOf(self.redact_text))]u8 = undefined;
                bar.setOverlayText(self.window().doc.?.overlayText(sel.page_index, a.obj_num, &buf) orelse "");
                bar.setOverlayRepeat(self.window().doc.?.overlayRepeats(sel.page_index, a.obj_num));
            }
            return;
        }
        self.selected = null;
    }
    bar.showOptions(self.tool);
    bar.setColor(self.colors.get(colorTool(self.tool)));
    bar.setMarkup(self.markup_kind);
    bar.setFont(self.freetext_font, self.freetext_font_size);
    bar.setShape(self.shape_kind);
    bar.setField(self.field_kind);
    bar.setStrokeWidth(if (self.tool == .shape) self.shape_width else self.ink_stroke_width);
    bar.setOverlayText(std.mem.sliceTo(&self.redact_text, 0));
    bar.setOverlayRepeat(self.redact_repeat);
}

fn colorTool(tool: Tool) Tool {
    return switch (tool) {
        .select, .edit_text, .image => .highlight,
        else => tool,
    };
}

fn redaction(self: *Annotator) Document.Redaction {
    return .{ .fill = self.colors.get(.redact), .text = std.mem.sliceTo(&self.redact_text, 0), .repeat = self.redact_repeat };
}

pub fn highlightColor(self: *const Annotator) [3]f32 {
    return self.colors.get(.highlight);
}

fn toolOf(t: AnnotType) Tool {
    return switch (t.kind()) {
        .free_text => .freetext,
        .note => .note,
        .caret => .caret,
        .shape => .shape,
        .ink => .ink,
        .redact => .redact,
        .markup => .highlight,
        .stamp => .image,
        .widget => .form_field,
        else => .select,
    };
}

fn stylesNext(self: *Annotator) bool {
    const sel = self.selectedAnnot() orelse return true;
    return self.tool != .select and toolOf(sel.annot.annot_type) == self.tool;
}

/// Apply `rgb` to active inline text, the selected annotation, and/or the current tool default.
pub fn setColor(self: *Annotator, rgb: [3]f32) void {
    defer self.refocusAfterToolbar();
    if (self.inline_text.isRich()) return self.restyleWords(InlineText.setColor, .{rgb});
    if (self.inline_text.isActive()) {
        const t = self.inline_text.target;
        return Overlays.restyleInlineText(self, t.font, t.font_size, rgb);
    }
    if (self.stylesNext()) self.colors.set(colorTool(self.tool), rgb);
    const sel = self.selectedAnnot() orelse return;
    const a = sel.annot;
    if (a.annot_type == .free_text) return self.restyleFreeText(sel, fontOf(a), a.font_size, rgb);
    self.restyle(sel, rgb, null);
}

/// Apply font `family` and `size_pt` to active inline text, selected FreeText, and/or tool defaults.
pub fn setFont(self: *Annotator, family: Document.FreeTextFont, size_pt: f32) void {
    defer self.refocusAfterToolbar();
    if (self.inline_text.isRich()) return self.restyleWords(InlineText.setSize, .{size_pt});
    if (self.inline_text.isActive()) {
        return Overlays.restyleInlineText(self, family, size_pt, self.inline_text.target.color);
    }
    if (self.stylesNext()) {
        self.freetext_font = family;
        self.freetext_font_size = size_pt;
    }
    const sel = self.selectedAnnot() orelse return;
    if (sel.annot.annot_type == .free_text) self.restyleFreeText(sel, family, size_pt, sel.annot.color);
}

/// Invoke `f(&self.inline_text, args...)`, resync toolbar/undo state, and restore editor focus.
pub fn restyleWords(self: *Annotator, comptime f: anytype, args: anytype) void {
    defer self.refocusAfterToolbar();
    @call(.auto, f, .{&self.inline_text} ++ args);
    self.syncBar();
    self.updateUndoRedoState();
}

/// Set markup tool kind and remark any currently selected text markup annotation.
pub fn setMarkupKind(self: *Annotator, kind: Document.Markup) void {
    defer self.refocusAfterToolbar();
    if (self.stylesNext()) self.markup_kind = kind;
    const sel = self.selectedAnnot() orelse return;
    const old = Document.Markup.of(sel.annot.annot_type) orelse return;
    if (old == kind) return;
    const ref = sel.ref();
    const obj = self.editSelected(.restyle, ref, Document.remark, .{ kind, sel.annot.color }, tr("Couldn't change the markup")) orelse return;
    const now: AnnotRef = .{ .page_index = ref.page_index, .obj_num = obj };
    self.selected = now;
    self.last_edit.?.annot = now;
    self.syncBar();
}

/// Set stroke width (PDF points) for ink/shape tools and any selected ink or shape annotation.
pub fn setStrokeWidth(self: *Annotator, width_pt: f32) void {
    defer self.refocusAfterToolbar();
    if (self.stylesNext()) {
        if (self.tool == .shape) self.shape_width = width_pt else self.ink_stroke_width = width_pt;
    }
    const sel = self.selectedAnnot() orelse return;
    if (sel.annot.annot_type == .ink or sel.annot.annot_type.kind() == .shape) self.restyle(sel, null, width_pt);
}

/// Set redaction overlay text for the Redact tool and any selected redaction mark.
pub fn setOverlayText(self: *Annotator, text: [:0]const u8) void {
    if (self.stylesNext()) {
        const n = @min(text.len, self.redact_text.len);
        @memcpy(self.redact_text[0..n], text[0..n]);
        self.redact_text[n] = 0;
    }
    const sel = self.selectedAnnot() orelse return;
    if (sel.annot.annot_type != .redact) return;
    _ = self.editSelected(.restyle, sel.ref(), Document.setOverlayText, .{text}, tr("Couldn't change the overlay text"));
}

/// Set redaction overlay repeat flag for the Redact tool and any selected redaction mark.
pub fn setOverlayRepeat(self: *Annotator, repeat: bool) void {
    defer self.refocusAfterToolbar();
    if (self.stylesNext()) self.redact_repeat = repeat;
    const sel = self.selectedAnnot() orelse return;
    if (sel.annot.annot_type != .redact) return;
    _ = self.editSelected(.restyle, sel.ref(), Document.setOverlayRepeat, .{repeat}, tr("Couldn't change the overlay text"));
}

/// Set active shape tool kind, committing any in-progress polygon first.
pub fn setShapeKind(self: *Annotator, kind: Document.Shape) void {
    self.finishPolygon();
    self.shape_kind = kind;
}

/// Set active form-field kind and reset radio-group chaining.
pub fn setFieldKind(self: *Annotator, kind: Document.FieldKind) void {
    self.field_kind = kind;
    self.radio_join = null;
}

fn refocusAfterToolbar(self: *Annotator) void {
    if (self.inline_text.isActive()) {
        self.inline_text.grabFocus();
    } else if (self.selected != null) {
        _ = c.gtk_widget_grab_focus(self.window().canvas);
    }
}

/// Top-most annotation under viewport coordinates `(vx, vy)`.
pub fn annotAtViewport(self: *Annotator, vx: f64, vy: f64, include_widgets: bool) ?AnnotHit {
    return self.annotAt(self.window().hitTestViewport(vx, vy) orelse return null, include_widgets);
}

/// Top-most annotation at page point `hit` (excluding replies, and optionally form widgets).
pub fn annotAt(self: *Annotator, hit: Layout.HitResult, include_widgets: bool) ?AnnotHit {
    const doc = self.window().doc orelse return null;
    const annots = doc.getPageAnnots(hit.page_index);
    var i: usize = annots.len;
    while (i > 0) {
        i -= 1;
        const a = annots[i];
        if (a.annot_type == .widget and !include_widgets) continue;
        if (a.in_reply_to != 0) continue;
        if (a.rect.contains(hit.x_pt, hit.y_pt, 4.0)) return .{ .page_index = hit.page_index, .annot = a };
    }
    return null;
}

fn freeTextAtViewport(self: *Annotator, vx: f64, vy: f64) ?AnnotHit {
    const hit = self.annotAtViewport(vx, vy, false) orelse return null;
    return if (hit.annot.annot_type == .free_text) hit else null;
}

/// Look up annotation `ref` in the active document, or null if absent.
pub fn findAnnot(self: *Annotator, ref: AnnotRef) ?AnnotHit {
    const doc = self.window().doc orelse return null;
    return .{ .page_index = ref.page_index, .annot = doc.findAnnot(ref) orelse return null };
}

pub fn selectedAnnot(self: *Annotator) ?AnnotHit {
    return self.findAnnot(self.selected orelse return null);
}

/// True if `ref` matches the current selection.
pub fn isSelected(self: *const Annotator, ref: AnnotRef) bool {
    const sel = self.selected orelse return false;
    return sel.eql(ref);
}

fn selectionAt(self: *Annotator, x: f64, y: f64) ?AnnotHit {
    const hit = self.annotAtViewport(x, y, self.tool == .form_field) orelse return null;
    return if (self.isSelected(hit.ref())) hit else null;
}

pub fn keepAdded(self: *Annotator, ref: AnnotRef) void {
    self.last_edit = null;
    self.select(ref);
}

/// Select `ref` (or clear selection when null), resync the toolbar, and queue redraw.
pub fn select(self: *Annotator, ref: ?AnnotRef) void {
    const same = if (self.selected) |cur| if (ref) |r| cur.eql(r) else false else ref == null;
    if (same) return;
    self.selected = ref;
    if (self.selectedAnnot()) |sel| if (sel.annot.widget_type == .radiobutton) {
        self.radio_join = ref;
    };
    self.syncBar();
    Canvas.queueDraw(self.window().canvas);
}

fn joinsLastEdit(self: *Annotator, kind: EditKind, annot: AnnotRef) bool {
    const last = self.last_edit orelse return false;
    const doc = self.window().doc orelse return false;
    const now = doc.undoState();
    return last.kind == kind and last.annot.eql(annot) and
        now.current == now.steps and now.current == last.undo.current and now.steps == last.undo.steps and
        std.Io.Clock.awake.now(self.window().io).toMicroseconds() - last.time_us < EDIT_MERGE_US;
}

fn noteEdit(self: *Annotator, kind: EditKind, annot: AnnotRef) void {
    const doc = self.window().doc orelse return;
    self.last_edit = .{ .kind = kind, .annot = annot, .undo = doc.undoState(), .time_us = std.Io.Clock.awake.now(self.window().io).toMicroseconds() };
}

pub fn editSelected(
    self: *Annotator,
    kind: EditKind,
    ref: AnnotRef,
    comptime edit: anytype,
    args: anytype,
    failed: [*:0]const u8,
) ?@typeInfo(@typeInfo(@TypeOf(edit)).@"fn".return_type.?).error_union.payload {
    const w = self.window();
    const doc = w.doc orelse return null;
    const result = @call(.auto, edit, .{ doc, ref.page_index, ref.obj_num } ++ args ++ .{self.joinsLastEdit(kind, ref)}) catch {
        w.showDocError(failed);
        return null;
    };
    self.noteEdit(kind, ref);
    return result;
}

fn restyleFreeText(self: *Annotator, sel: AnnotHit, font: Document.FreeTextFont, font_size: f32, color: [3]f32) void {
    self.restyleFreeTextAt(sel, font, font_size, color, .{ .x = sel.annot.rect.x0, .y = sel.annot.rect.y0 }, true);
}

pub fn restyleFreeTextAt(self: *Annotator, sel: AnnotHit, font: Document.FreeTextFont, font_size: f32, color: [3]f32, origin: PointPt, join: bool) void {
    const w = self.window();
    const doc = w.doc orelse return;
    const a = sel.annot;
    const page = sel.page_index;
    if (page >= w.layout.page_sizes_pt.len) return;
    const text: [:0]const u8 = a.contents orelse "";
    const same_font = fontOf(a) == font and a.font_size == font_size;
    const rect = if (same_font and origin.x == a.rect.x0 and origin.y == a.rect.y0)
        a.rect
    else
        doc.fitFreeTextOnPage(page, text, origin.x, origin.y, font, font_size);
    const ref = sel.ref();
    doc.updateFreeText(page, a.obj_num, rect, text, font, font_size, color, join and self.joinsLastEdit(.restyle, ref)) catch {
        w.showDocError(tr("Couldn't restyle the text"));
        return w.rerenderPages(&.{page});
    };
    if (join) self.noteEdit(.restyle, ref);
}

fn restyle(self: *Annotator, sel: AnnotHit, rgb: ?[3]f32, border_width: ?f32) void {
    _ = self.editSelected(.restyle, sel.ref(), Document.setAnnotStyle, .{ rgb, border_width }, tr("Couldn't restyle the annotation"));
}

/// Delete annotation `ref`, cancelling any active editor covering it.
pub fn delete(self: *Annotator, ref: AnnotRef) void {
    const w = self.window();
    Overlays.finishInlineText(self);
    if (Overlays.isEditingField(self, ref)) {
        self.field_editor.cancel(w.allocator, true);
    } else Overlays.finishField(self);
    const doc = w.doc orelse return;
    doc.deleteAnnot(ref.page_index, ref.obj_num, false) catch |e| {
        w.showDocError(if (e == error.SignedField) signedFieldStays() else tr("Couldn't delete the annotation"));
        return;
    };
}

pub fn signedFieldStays() [*:0]const u8 {
    return tr("A signed field can't be deleted: remove its signature instead");
}

/// Handle keyboard input for signature placement, ink, polygon, or selection; returns true if consumed.
pub fn onKey(self: *Annotator, keyval: c.guint, state: c.GdkModifierType) bool {
    if (self.signature_placement.onKey(keyval, state)) return true;
    if ((keyval == c.GDK_KEY_Return or keyval == c.GDK_KEY_Escape) and self.ink.hasPoints()) {
        self.commitInk();
        return true;
    }
    if (self.polygon) |*p| {
        switch (keyval) {
            c.GDK_KEY_Return, c.GDK_KEY_KP_Enter => self.finishPolygon(),
            c.GDK_KEY_BackSpace => {
                p.n -|= 1;
                if (p.n == 0) self.polygon = null;
            },
            c.GDK_KEY_Escape => self.polygon = null,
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
    const ctrl = (state & c.GDK_CONTROL_MASK) != 0;
    const alt = (state & c.GDK_ALT_MASK) != 0;
    const step = Transform.nudgeStep(self.window(), state);
    const arrow = switch (keyval) {
        c.GDK_KEY_Left, c.GDK_KEY_Right, c.GDK_KEY_Up, c.GDK_KEY_Down => true,
        else => false,
    };
    if ((ctrl or alt) and !arrow) return false;
    switch (keyval) {
        c.GDK_KEY_Escape => {
            self.radio_join = null;
            self.select(null);
        },
        c.GDK_KEY_Delete, c.GDK_KEY_BackSpace => if (self.inEditMode()) self.delete(sel.ref()) else return false,
        c.GDK_KEY_Return, c.GDK_KEY_KP_Enter => return self.activate(sel),
        c.GDK_KEY_Left, c.GDK_KEY_Right, c.GDK_KEY_Up, c.GDK_KEY_Down => {
            if (!self.inEditMode() or !sel.annot.annot_type.can(.move)) return false;
            switch (keyval) {
                c.GDK_KEY_Left => Transform.nudgeSelected(self, -step, 0.0),
                c.GDK_KEY_Right => Transform.nudgeSelected(self, step, 0.0),
                c.GDK_KEY_Up => Transform.nudgeSelected(self, 0.0, -step),
                else => Transform.nudgeSelected(self, 0.0, step),
            }
        },
        else => return false,
    }
    return true;
}

/// Highlight the current text selection using the active highlight color.
pub fn highlightSelection(self: *Annotator) void {
    _ = self.addMarkup(.highlight, self.highlightColor());
}

/// Mark the current text selection (or update the open menu's markup in one undo step).
pub fn markSelectionAs(self: *Annotator, kind: Document.Markup, rgb: [3]f32) void {
    self.markup_kind = kind;
    self.colors.set(.highlight, rgb);
    self.syncBar();
    const w = self.window();
    if (self.menu_markup) |m| {
        const doc = w.doc orelse return;
        const obj = doc.remark(m.page_index, m.obj_num, kind, rgb, true) catch {
            return w.showDocError(tr("Couldn't change the markup"));
        };
        self.menu_markup = .{ .page_index = m.page_index, .obj_num = obj };
        return;
    }
    self.menu_markup = self.addMarkup(kind, rgb);
}

pub fn endMenuMarkup(self: *Annotator) void {
    self.menu_markup = null;
}

fn addMarkup(self: *Annotator, kind: Document.Markup, rgb: [3]f32) ?AnnotRef {
    const w = self.window();
    const doc = w.doc orelse return null;
    const page = w.selection.page orelse return null;
    if (w.selection.isEmpty()) return null;
    const obj = doc.addTextMarkup(page, kind, w.selection.rects, rgb) catch {
        w.showDocError(tr("Couldn't mark the text"));
        return null;
    };
    w.selection.clear(w.allocator);
    return .{ .page_index = page, .obj_num = obj };
}

fn chooseFile(self: *Annotator, pending: PendingFile, dialog: *c.GtkFileDialog) void {
    self.pending_file = pending;
    dialogs.showOpenDialog(cast(*c.GtkWindow, self.window().window), dialog, Annotator, self, onFileChosen);
}

fn onFileChosen(self: *Annotator, path: [:0]const u8) void {
    const pending = self.pending_file orelse return;
    self.pending_file = null;
    switch (pending) {
        .image => |spot| self.placeImage(spot, path),
        .change_image => |ref| self.replaceImage(ref, path),
        .attach => |spot| self.attach(spot, path),
    }
}

fn placeImage(self: *Annotator, spot: Spot, path: [:0]const u8) void {
    const w = self.window();
    const doc = w.doc orelse return;
    if (spot.page >= w.layout.page_sizes_pt.len) return;
    const size = w.layout.page_sizes_pt[spot.page];
    const obj = doc.addImageStamp(spot.page, path, spot.at.x, spot.at.y, size.width / 2.0, size.height / 2.0) catch
        return w.showDocError(tr("Couldn't add the image"));
    self.keepAdded(.{ .page_index = spot.page, .obj_num = obj });
    _ = c.gtk_widget_grab_focus(w.canvas);
}

fn addSignatureAtContext(self: *Annotator, path: [:0]const u8) void {
    const w = self.window();
    const doc = w.doc orelse return;
    const p = w.context_point orelse return;
    if (p.page >= w.layout.page_sizes_pt.len) return;
    const size = w.layout.page_sizes_pt[p.page];
    const obj = doc.addSignature(p.page, path, p.at.x, p.at.y, size.width / 3.0, size.height / 6.0, settings.current.signature_ink) catch
        return w.showDocError(tr("Couldn't add the signature"));
    if (!self.inEditMode()) c.gtk_toggle_button_set_active(w.annot_bar.toggle, 1);
    self.setTool(.select);
    self.keepAdded(.{ .page_index = p.page, .obj_num = obj });
    _ = c.gtk_widget_grab_focus(w.canvas);
}

/// Prompt for a replacement image for stamp annotation `ref`.
pub fn changeImage(self: *Annotator, ref: AnnotRef) void {
    self.chooseFile(.{ .change_image = ref }, dialogs.fileDialog(tr("Change Image"), .images));
}

fn replaceImage(self: *Annotator, ref: AnnotRef, path: [:0]const u8) void {
    const w = self.window();
    const doc = w.doc orelse return;
    doc.setStampImage(ref.page_index, ref.obj_num, path) catch {
        return w.showDocError(tr("Couldn't change the image"));
    };
    Canvas.queueDraw(w.canvas);
}

/// Add an empty note at `at` (PDF points) on `page` and open its comments popover.
pub fn addNote(self: *Annotator, page: usize, at: PointPt) void {
    self.addNoteWith(page, at, "");
}

/// Add a note initialized with `text` at `at` (PDF points) on `page` and open its comments popover.
pub fn addNoteWith(self: *Annotator, page: usize, at: PointPt, text: [:0]const u8) void {
    const w = self.window();
    const doc = w.doc orelse return;
    const obj = doc.addNote(page, at.x, at.y, self.colors.get(.note), text) catch {
        return w.showDocError(tr("Couldn't add the note"));
    };
    self.justAdded(.{ .page_index = page, .obj_num = obj });
}

/// Prompt for a file and attach it as an annotation icon at `at` (PDF points) on `page`.
pub fn attachFile(self: *Annotator, page: usize, at: PointPt) void {
    self.chooseFile(.{ .attach = .{ .page = page, .at = at } }, attachments.chooser());
}

fn attach(self: *Annotator, p: Spot, path: [:0]const u8) void {
    const w = self.window();
    const doc = w.doc orelse return;
    const file = attachments.Picked.load(w.allocator, w.io, path) orelse return w.showToast(tr("Couldn't read the file"));
    defer file.deinit();
    const obj = doc.addAttachmentIcon(p.page, p.at.x, p.at.y, file.name, file.mime, file.data) catch {
        return w.showDocError(tr("Couldn't attach the file"));
    };
    self.keepAdded(.{ .page_index = p.page, .obj_num = obj });
}

fn addCaret(self: *Annotator, page: usize, at: PointPt) void {
    const w = self.window();
    const doc = w.doc orelse return;
    var size: f32 = 12.0;
    var base = at.y;
    if (doc.lineAt(w.allocator, page, at.x, at.y)) |line| {
        defer line.deinit(w.allocator);
        size = line.size;
        base = line.origin.y;
    }
    const half = size * 0.3;
    const rect: SelectionRect = .{ .x0 = at.x - half, .y0 = base - size * 0.1, .x1 = at.x + half, .y1 = base + size * 0.4 };
    const obj = doc.addCaret(page, rect, self.colors.get(.caret)) catch {
        return w.showDocError(tr("Couldn't add the insertion mark"));
    };
    self.justAdded(.{ .page_index = page, .obj_num = obj });
}

fn justAdded(self: *Annotator, ref: AnnotRef) void {
    self.keepAdded(ref);
    self.showComments(ref, true, false);
}

/// Open the comments popover for `ref` (`fresh` merges into preceding add step; `to_reply` focuses reply).
pub fn showComments(self: *Annotator, ref: AnnotRef, fresh: bool, to_reply: bool) void {
    const w = self.window();
    const doc = w.doc orelse return;
    const hit = self.findAnnot(ref) orelse return;
    if (!Comments.answerable(hit.annot)) return;
    const r = w.screenRect(ref.page_index, hit.annot.rect, 0.0) orelse return;
    self.comments.begin(doc, settings.annotAuthor(), w.canvas, r, ref, fresh, to_reply, &onCommentsDone, self);
}

fn onCommentsDone(owner: ?*anyopaque, err: ?[]const u8) void {
    const self: *Annotator = cast(*Annotator, owner orelse return);
    const w = self.window();
    if (err) |reason| {
        if (reason.len > 0) std.log.warn("couldn't save the comments: {s}", .{reason});
        w.showToast(tr("Couldn't save the comments"));
    }
    _ = c.gtk_widget_grab_focus(w.canvas);
}

/// True if the clipboard contains a serialized Trapezist annotation payload.
pub const canPaste = Transform.canPaste;

/// Copy annotation `ref` to the clipboard and show a confirmation toast.
pub const copyAndTell = Transform.copyAndTell;

/// Copy annotation `ref` to the clipboard and delete it (refuses signed signature fields).
pub const cut = Transform.cut;

/// Paste an annotation from the clipboard at viewport point `at`, or in place if null.
pub const paste = Transform.paste;

/// Apply the active Highlight or Redact tool to the current text selection.
pub fn markSelection(self: *Annotator) void {
    switch (self.tool) {
        .highlight => if (self.addMarkup(self.markup_kind, self.highlightColor())) |ref| self.keepAdded(ref),
        .redact => self.markRedaction(),
        else => {},
    }
}

fn markRedaction(self: *Annotator) void {
    const w = self.window();
    const page = self.redactablePage() orelse return;
    const obj = w.doc.?.addRedaction(page, w.selection.rects, self.redaction()) catch {
        w.showDocError(tr("Couldn't mark the text for redaction"));
        return;
    };
    w.selection.clear(w.allocator);
    self.keepAdded(.{ .page_index = page, .obj_num = obj });
}

/// Immediately redact the current text selection (undoable, no confirmation prompt).
pub fn redactSelection(self: *Annotator) void {
    const w = self.window();
    const page = self.redactablePage() orelse return;
    w.doc.?.redact(page, w.selection.rects, self.redaction()) catch {
        w.showDocError(tr("Couldn't redact the text"));
        return;
    };
    w.selection.clear(w.allocator);
}

/// Prompt for a URL or page target and create link annotations over the current text selection.
pub fn linkSelection(self: *Annotator) void {
    const w = self.window();
    const page = self.redactablePage() orelse return;
    self.dropLinking();
    const rects = w.allocator.dupe(SelectionRect, w.selection.rects) catch return;
    self.linking = .{ .page = page, .rects = rects };
    dialogs.promptTextAbout(cast(*c.GtkWidget, w.window), tr("Add Link"), tr("Enter a web address, or a page number"), tr("_Add"), Annotator, self, onLinkTarget);
}

fn onLinkTarget(self: *Annotator, text: [:0]const u8) void {
    const w = self.window();
    defer self.dropLinking();
    const l = self.linking orelse return;
    const doc = w.doc orelse return;
    var buf: [2048]u8 = undefined;
    const target = linkTarget(doc, std.mem.trim(u8, text, " \t\n"), &buf) orelse return w.showToast(tr("No such page"));
    doc.addLinks(l.page, l.rects, target) catch return w.showDocError(tr("Couldn't add the link"));
    w.selection.clear(w.allocator);
}

fn linkTarget(doc: *Document, text: []const u8, buf: []u8) ?Document.LinkTarget {
    if (doc.findPageLabel(text)) |p| return .{ .internal = .{ .page = p, .y_pt = 0 } };
    if (std.fmt.parseInt(usize, text, 10)) |n| {
        return if (n >= 1 and n <= doc.pageCount()) .{ .internal = .{ .page = n - 1, .y_pt = 0 } } else null;
    } else |_| {}
    const scheme: []const u8 = if (std.mem.find(u8, text, ":") != null)
        ""
    else if (std.mem.findScalar(u8, text, '@') != null and std.mem.findScalar(u8, text, '/') == null)
        "mailto:"
    else
        "https://";
    const uri = std.fmt.bufPrintSentinel(buf, "{s}{s}", .{ scheme, text }, 0) catch return null;
    return .{ .external = uri };
}

fn dropLinking(self: *Annotator) void {
    if (self.linking) |l| self.window().allocator.free(l.rects);
    self.linking = null;
}

fn redactablePage(self: *Annotator) ?usize {
    const w = self.window();
    if (w.doc == null or w.selection.isEmpty()) return null;
    return w.selection.page;
}

fn commitRedactArea(self: *Annotator) void {
    const w = self.window();
    const area = self.area orelse return;
    self.area = null;
    const doc = w.doc orelse return;
    const rect: SelectionRect = .spanning(area.start, area.end);
    if (rect.x1 - rect.x0 < MIN_REDACT_PT or rect.y1 - rect.y0 < MIN_REDACT_PT) return;
    const obj = doc.addRedaction(area.page, &.{rect}, self.redaction()) catch {
        w.showDocError(tr("Couldn't mark the area for redaction"));
        return;
    };
    self.keepAdded(.{ .page_index = area.page, .obj_num = obj });
}

/// Mark all `targets` for redaction as one undo step and enter Redact mode for review.
pub fn markRedactions(self: *Annotator, targets: []const Document.RedactionTarget) void {
    const w = self.window();
    const doc = w.doc orelse return;
    if (targets.len == 0) return;
    doc.addRedactions(targets, self.redaction()) catch {
        w.showDocError(tr("Couldn't mark the matches for redaction"));
        return;
    };
    if (!self.inEditMode()) c.gtk_toggle_button_set_active(w.annot_bar.toggle, 1);
    w.selection.clear(w.allocator);
    self.setTool(.redact);
    self.last_edit = null;
    var buf: [64]u8 = undefined;
    w.showToast(i18n.print(&buf, i18n.trn("Marked %d match for redaction", "Marked %d matches for redaction", targets.len), .{@as(c_int, @intCast(targets.len))}).ptr);
}

/// Confirm and permanently apply all pending redaction marks across the document.
pub fn applyRedactions(self: *Annotator) void {
    const w = self.window();
    self.finishPending();
    const doc = w.doc orelse return;
    if (!doc.hasRedactions()) {
        w.showToast(tr("Nothing is marked for redaction"));
        return;
    }
    dialogs.confirmRedaction(cast(*c.GtkWidget, w.window), Annotator, self, onRedactionConfirmed);
}

fn onRedactionConfirmed(self: *Annotator) void {
    const w = self.window();
    const doc = w.doc orelse return;
    const pages = doc.applyRedactions() catch {
        w.showDocError(tr("Couldn't apply the redactions"));
        return;
    };
    self.last_edit = null;
    self.select(null);
    var buf: [64]u8 = undefined;
    w.showToast(i18n.print(&buf, i18n.trn("Redacted %d page", "Redacted %d pages", pages), .{@as(c_int, @intCast(pages))}).ptr);
}

fn drawRedactArea(self: *Annotator, snapshot: draw.Snapshot, page_index: usize, rx: f32, ry: f32) void {
    const area = self.area orelse return;
    if (area.kind != .redact or area.page != page_index) return;
    const rect: SelectionRect = .spanning(area.start, area.end);
    const r = self.window().layout.pageRectToScreen(page_index, rx, ry, rect, 0.0);
    draw.rect(snapshot, r.x, r.y, r.w, r.h, REDACT_FILL);
    draw.border(snapshot, r.x, r.y, r.w, r.h, 1.5, REDACT_BORDER);
}

fn defaultFieldSize(kind: Document.FieldKind) PointPt {
    return switch (kind) {
        .text, .dropdown => .{ .x = 150, .y = 20 },
        .checkbox, .radio => .{ .x = 12, .y = 12 },
        .signature => .{ .x = 200, .y = 50 },
    };
}

fn fieldAtViewport(self: *Annotator, x: f64, y: f64) ?AnnotHit {
    const hit = self.annotAtViewport(x, y, true) orelse return null;
    return if (hit.annot.annot_type == .widget) hit else null;
}

/// Owned tooltip text for the form field at `(x, y)`, or null if none.
pub fn fieldTooltip(self: *Annotator, allocator: Allocator, x: f64, y: f64) ?[:0]u8 {
    if (self.area != null or self.xform != null) return null;
    const f = self.fieldAtViewport(x, y) orelse return null;
    const doc = self.window().doc orelse return null;
    const props = doc.fieldProps(allocator, f.page_index, f.annot.obj_num) catch return null;
    defer Document.freeFieldProps(allocator, props);
    if (self.tool == .form_field and self.inEditMode()) {
        if (props.tooltip.len == 0) return allocator.dupeSentinel(u8, props.name, 0) catch null;
        return std.fmt.allocPrintSentinel(allocator, "{s}\n{s}", .{ props.name, props.tooltip }, 0) catch null;
    }
    if (props.tooltip.len == 0) return null;
    return allocator.dupeSentinel(u8, props.tooltip, 0) catch null;
}

fn commitFieldArea(self: *Annotator) void {
    const area = self.area orelse return;
    self.area = null;
    var rect: SelectionRect = .spanning(area.start, area.end);
    if (rect.x1 - rect.x0 < MIN_FIELD_PT or rect.y1 - rect.y0 < MIN_FIELD_PT) {
        const size = defaultFieldSize(self.field_kind);
        rect = .{ .x0 = area.start.x, .y0 = area.start.y, .x1 = area.start.x + size.x, .y1 = area.start.y + size.y };
        return self.addField(area.page, rect.shiftedOnto(self.window().layout.page_sizes_pt[area.page]));
    }
    if (self.field_kind == .checkbox or self.field_kind == .radio) {
        const side = @min(rect.x1 - rect.x0, rect.y1 - rect.y0);
        rect.x1 = rect.x0 + side;
        rect.y1 = rect.y0 + side;
    }
    self.addField(area.page, rect);
}

fn addField(self: *Annotator, page: usize, rect: SelectionRect) void {
    const w = self.window();
    const doc = w.doc orelse return;
    const join: ?i32 = if (self.radio_join) |r| if (r.page_index == page) r.obj_num else null else null;
    const obj = doc.addField(page, self.field_kind, rect, join) catch return w.showDocError(tr("Couldn't add the field"));
    self.keepAdded(.{ .page_index = page, .obj_num = obj });
}

fn drawFieldDraft(self: *Annotator, snapshot: draw.Snapshot, page_index: usize, rx: f32, ry: f32) void {
    const area = self.area orelse return;
    if (area.kind != .field or area.page != page_index) return;
    const r = self.window().layout.pageRectToScreen(page_index, rx, ry, .spanning(area.start, area.end), 0.0);
    draw.rect(snapshot, r.x, r.y, r.w, r.h, draw.rgba3(ACCENT, 0.15));
    draw.border(snapshot, r.x, r.y, r.w, r.h, 1.5, draw.rgba3(ACCENT, 1.0));
}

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

fn commitShape(self: *Annotator) void {
    const d = self.area orelse return;
    self.area = null;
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
    const obj = doc.addShape(d.page, self.shape_kind, d.start, d.end, self.colors.get(.shape), self.shape_width) catch {
        return w.showDocError(tr("Couldn't add the shape"));
    };
    self.keepAdded(.{ .page_index = d.page, .obj_num = obj });
}

fn placeCorner(self: *Annotator, n_press: c_int, x: f64, y: f64) void {
    const w = self.window();
    if (n_press >= 2) return self.finishPolygon();
    if (self.polygon) |*p| {
        const pt = w.viewportToPagePt(p.page, x, y);
        const reach: f32 = @floatCast(Transform.HANDLE_REACH / w.layout.pxPerPt());
        const first = p.points[0];
        if (p.n >= 3 and @abs(pt.x - first.x) <= reach and @abs(pt.y - first.y) <= reach) return self.finishPolygon();
        if (p.n < p.points.len) {
            p.points[p.n] = pt;
            p.n += 1;
        }
    } else {
        const hit = w.hitTestViewport(x, y) orelse return;
        self.polygon = .{ .page = hit.page_index };
        self.polygon.?.points[0] = .{ .x = hit.x_pt, .y = hit.y_pt };
        self.polygon.?.n = 1;
    }
    Canvas.queueDraw(w.canvas);
}

fn finishPolygon(self: *Annotator) void {
    const p = self.polygon orelse return;
    self.polygon = null;
    const w = self.window();
    Canvas.queueDraw(w.canvas);
    if (p.n < 3) return;
    const doc = w.doc orelse return;
    const obj = doc.addPolygon(p.page, p.corners(), self.colors.get(.shape), self.shape_width) catch {
        return w.showDocError(tr("Couldn't add the shape"));
    };
    self.keepAdded(.{ .page_index = p.page, .obj_num = obj });
}

fn drawPolygonDraft(self: *Annotator, snapshot: draw.Snapshot, page_index: usize, rx: f32, ry: f32, px_per_pt: f64) void {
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
    draw.polyline(snapshot, xy[0..n], line_w, draw.rgba3(self.colors.get(.shape), 1.0));
}

fn drawShapeDraft(self: *Annotator, snapshot: draw.Snapshot, page_index: usize, rx: f32, ry: f32, px_per_pt: f64) void {
    const d = self.area orelse return;
    if (d.kind != .shape or d.page != page_index) return;
    const w = self.window();
    const line_w: f32 = @floatCast(@max(1.0, @as(f64, self.shape_width) * px_per_pt));
    const color = draw.rgba3(self.colors.get(.shape), 1.0);
    switch (self.shape_kind) {
        .rectangle, .ellipse => {
            const r = w.layout.pageRectToScreen(page_index, rx, ry, .spanning(d.start, d.end), 0.0);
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

/// Intercept pointer press before window handling; returns true if consumed.
pub fn preClick(self: *Annotator, button: c.guint, x: f64, y: f64) bool {
    if (self.inline_text.contains(x, y)) return true;
    if (Overlays.askWholeFont(self, .finish)) return true;
    if (self.field_editor.contains(x, y)) return true;
    Overlays.finishField(self);
    if (button == 1) {
        if (Transform.handleAt(self, x, y)) |h| {
            if (h == .delete) if (self.selected) |ref| self.delete(ref);
            return true;
        }
        if (self.xform) |t| if (!t.applied and t.op != .move) return true;
    }
    const typing_tool = self.tool == .freetext or self.tool == .edit_text;
    if (button == 1 and typing_tool) if (self.freeTextAtViewport(x, y)) |hit| {
        if (!self.inline_text.isActive() or hit.annot.obj_num != self.inline_text.target.obj_num) {
            Overlays.beginFreeTextEdit(self, hit.page_index, hit.annot);
            return true;
        }
    };
    if (button == 1 and self.tool == .edit_text and !self.inline_text.isActive()) {
        _ = Overlays.beginLineEdit(self, x, y);
        return true;
    }
    if (self.inline_text.isActive()) {
        Overlays.finishInlineText(self);
        if (button == 1 and typing_tool) return true;
    }
    return false;
}

/// Handle primary click; returns false to allow link activation underneath.
pub fn click(self: *Annotator, n_press: c_int, x: f64, y: f64) bool {
    const w = self.window();
    if (self.tool != .select) {
        if (self.selectionAt(x, y)) |sel| {
            if (n_press == 2 and self.tool == .form_field) _ = self.activate(sel);
            return true;
        }
        self.select(null);
    }
    switch (self.tool) {
        .select, .select_area => {},
        .freetext => {
            const hit = w.hitTestViewport(x, y) orelse return true;
            Overlays.beginInlineText(self, .{
                .page_index = hit.page_index,
                .x_pt = hit.x_pt,
                .y_pt = hit.y_pt,
                .font = self.freetext_font,
                .font_size = self.freetext_font_size,
                .color = self.colors.get(.freetext),
            }, "", &.{});
            return true;
        },
        .shape => {
            if (self.shape_kind == .polygon) self.placeCorner(n_press, x, y);
            return true;
        },
        .note, .caret => {
            const hit = w.hitTestViewport(x, y) orelse return true;
            const at: PointPt = .{ .x = hit.x_pt, .y = hit.y_pt };
            if (self.tool == .note) self.addNote(hit.page_index, at) else self.addCaret(hit.page_index, at);
            return true;
        },
        .image => {
            const hit = w.hitTestViewport(x, y) orelse return true;
            self.chooseFile(.{ .image = .{ .page = hit.page_index, .at = .{ .x = hit.x_pt, .y = hit.y_pt } } }, dialogs.fileDialog(tr("Add Image"), .images));
            return true;
        },
        .redact => {
            const hit = self.annotAtViewport(x, y, false);
            self.select(if (hit) |h| if (h.annot.annot_type == .redact) h.ref() else null else null);
            return true;
        },
        .form_field => {
            if (self.fieldAtViewport(x, y)) |f| self.select(f.ref());
            return true;
        },
        .highlight, .edit_text, .ink => return true,
    }

    const hit = self.annotAtViewport(x, y, true) orelse {
        self.radio_join = null;
        self.select(null);
        return false;
    };
    if (hit.annot.annot_type == .widget) {
        if (self.inEditMode() and n_press == 1) {
            self.select(hit.ref());
            return true;
        }
        if (Overlays.fillField(self, hit)) return true;
        self.select(null);
        return false;
    }
    if (n_press == 2 and self.activate(hit)) return true;
    self.select(hit.ref());
    return false;
}

fn activate(self: *Annotator, hit: AnnotHit) bool {
    switch (hit.annot.annot_type) {
        .free_text, .stamp => if (!self.inEditMode()) return false,
        else => {},
    }
    switch (hit.annot.annot_type) {
        .free_text => Overlays.beginFreeTextEdit(self, hit.page_index, hit.annot),
        .note, .caret => {
            self.select(hit.ref());
            self.showComments(hit.ref(), false, false);
        },
        .stamp => {
            self.select(hit.ref());
            self.changeImage(hit.ref());
        },
        .file_attachment => {
            self.select(hit.ref());
            self.saveAttachment(hit.ref());
        },
        .widget => {
            if (self.tool != .form_field) return Overlays.fillField(self, hit);
            if (!self.inEditMode()) return false;
            self.select(hit.ref());
            FieldProperties.show(self.window(), hit.ref());
        },
        else => return false,
    }
    return true;
}

/// True when the annotation bar toggle is active (enables gesture/key editing of annotations).
pub fn inEditMode(self: *Annotator) bool {
    return c.gtk_toggle_button_get_active(self.window().annot_bar.toggle) != 0;
}

/// Prompt for a destination path to save the file embedded in attachment annotation `ref`.
pub fn saveAttachment(self: *Annotator, ref: AnnotRef) void {
    const w = self.window();
    const doc = w.doc orelse return;
    const files = doc.attachments(w.allocator) catch return w.showDocError(tr("Couldn't read the attachment"));
    defer Document.freeAttachments(w.allocator, files);
    for (files) |f| if (f.place == .annot and f.place.annot.eql(ref)) {
        return attachments.save(cast(*c.GtkWindow, w.window), w.toast_overlay, doc, f.place, f.name);
    };
    w.showToast(tr("This attachment has no file"));
}

/// Begin a drag gesture at viewport `(x, y)` (with optional page hit); returns true if consumed.
pub fn dragBegin(self: *Annotator, x: f64, y: f64, hit: ?Layout.HitResult) bool {
    const w = self.window();
    if (self.signature_placement.dragBegin(x, y)) return true;
    if (Transform.handleAt(self, x, y)) |h| {
        if (h == .delete) return true;
        const sel = self.selectedAnnot() orelse return true;
        Transform.begin(self, sel, if (h == .rotate) .rotate else .resize, h == .edge, x, y);
        return true;
    }
    if (self.tool == .freetext or self.tool == .edit_text) return true;
    if (self.tool != .select) if (self.selectionAt(x, y)) |sel| if (sel.annot.annot_type.can(.move)) {
        Transform.begin(self, sel, .move, false, x, y);
        return true;
    };
    const at = hit orelse return false;
    const pt: PointPt = .{ .x = at.x_pt, .y = at.y_pt };
    switch (self.tool) {
        .ink => {
            if (self.ink.page != null and !self.ink.isNear(at.page_index, pt, INK_GROUP_PROXIMITY_PT)) {
                self.commitInk();
            }
            self.select(null);
            self.ink.beginStroke(w.allocator, at.page_index, pt) catch return true;
            Canvas.queueDraw(w.canvas);
        },
        .shape => if (self.shape_kind != .polygon) {
            self.select(null);
            self.area = .{ .kind = .shape, .page = at.page_index, .start = pt, .end = pt };
        },
        .redact => {
            if (w.textAtViewport(x, y)) return false;
            self.area = .{ .kind = .redact, .page = at.page_index, .start = pt, .end = pt };
        },
        .form_field => if (self.fieldAtViewport(x, y)) |f| {
            self.select(f.ref());
            Transform.begin(self, f, .move, false, x, y);
        } else {
            self.select(null);
            self.area = .{ .kind = .field, .page = at.page_index, .start = pt, .end = pt };
        },
        .select => {
            if (!self.inEditMode()) return false;
            const a = self.annotAtViewport(x, y, true) orelse return false;
            if (!a.annot.annot_type.can(.move)) return false;
            Transform.begin(self, a, .move, false, x, y);
        },
        else => return false,
    }
    return true;
}

/// Update an active drag from `(x0, y0)` by `(dx, dy)` viewport pixels; returns true if consumed.
pub fn dragUpdate(self: *Annotator, x0: f64, y0: f64, dx: f64, dy: f64, shift: bool, ctrl: bool) bool {
    const w = self.window();
    if (self.signature_placement.dragUpdate(x0 + dx, y0 + dy)) return true;
    if (self.xform) |*t| if (!t.applied) {
        if (!t.active) {
            if (@abs(dx) < DRAG_THRESHOLD_PX and @abs(dy) < DRAG_THRESHOLD_PX) return true;
            Transform.activate(self, t);
        }
        Transform.update(self, t, x0 + dx, y0 + dy, shift, ctrl);
        return true;
    };
    if (self.area) |*area| {
        area.end = w.viewportToPagePt(area.page, x0 + dx, y0 + dy);
        if (shift and area.kind == .shape) area.end = constrainShape(self.shape_kind, area.start, area.end);
        Canvas.queueDraw(w.canvas);
        return true;
    }
    if (self.tool == .ink and self.ink.dragging) {
        const page = self.ink.page orelse return true;
        const pt = w.viewportToPagePt(page, x0 + dx, y0 + dy);
        const added = self.ink.addPoint(w.allocator, pt) catch return true;
        if (added) Canvas.queueDraw(w.canvas);
        return true;
    }
    return false;
}

/// Commit or clear an active drag gesture; returns true if consumed.
pub fn dragEnd(self: *Annotator) bool {
    const w = self.window();
    if (self.signature_placement.dragEnd()) return true;
    if (self.tool == .ink and self.ink.dragging) {
        self.ink.endStroke(w.allocator);
        self.updateUndoRedoState();
        Canvas.queueDraw(w.canvas);
        return true;
    }
    if (self.area) |area| {
        switch (area.kind) {
            .shape => self.commitShape(),
            .redact => self.commitRedactArea(),
            .field => self.commitFieldArea(),
        }
        Canvas.queueDraw(w.canvas);
        return true;
    }
    if (self.xform) |*t| if (!t.applied) {
        if (t.active) Transform.apply(self, t) else Transform.drop(self);
        Canvas.queueDraw(w.canvas);
        return true;
    };
    return false;
}

/// Update hovered selection handle and polygon preview at viewport `(x, y)`.
pub fn pointerMoved(self: *Annotator, x: f64, y: f64) enum { dragging, idle } {
    const w = self.window();
    self.signature_placement.pointerMoved(x, y);
    if (self.polygon != null) Canvas.queueDraw(w.canvas);
    const dragging = if (self.xform) |t| !t.applied else false;
    const handle = if (dragging) self.hover_handle else if (self.selected != null) Transform.handleAt(self, x, y) else null;
    if (!std.meta.eql(handle, self.hover_handle)) {
        const del: ?Transform.SelectionHandle = .delete;
        if (std.meta.eql(handle, del) or std.meta.eql(self.hover_handle, del)) Canvas.queueDraw(w.canvas);
        self.hover_handle = handle;
        w.updateCanvasCursor();
    }
    return if (dragging) .dragging else .idle;
}

/// Drop any applied transform preview texture once `page` has re-rendered.
pub const pageRendered = Transform.pageRendered;

/// Draw in-progress ink, redaction, shape, field, and replaced-line overlays on `page_index` at `(rx, ry)`.
pub fn drawPage(self: *Annotator, snapshot: draw.Snapshot, page_index: usize, rx: f32, ry: f32) void {
    const px_per_pt = self.window().layout.pxPerPt();
    self.drawInk(snapshot, page_index, rx, ry, px_per_pt);
    self.drawRedactArea(snapshot, page_index, rx, ry);
    self.drawPolygonDraft(snapshot, page_index, rx, ry, px_per_pt);
    self.drawShapeDraft(snapshot, page_index, rx, ry, px_per_pt);
    self.drawFieldDraft(snapshot, page_index, rx, ry);
    Overlays.drawReplacedLine(self, snapshot, page_index, rx, ry);
}

/// Text selection highlight color for the active tool.
pub fn selectionColor(self: *const Annotator) draw.Color {
    return switch (self.tool) {
        .highlight => draw.rgba3(self.highlightColor(), Document.highlight_opacity),
        .redact => REDACT_FILL,
        else => draw.rgba3(ACCENT, 0.35),
    };
}

fn drawInk(self: *Annotator, snapshot: draw.Snapshot, page_index: usize, rx: f32, ry: f32, px_per_pt: f64) void {
    if (self.ink.page != page_index) return;
    const w = self.window();
    const line_w: f32 = @floatCast(@max(1.0, @as(f64, self.ink_stroke_width) * px_per_pt));
    const color = draw.rgba3(self.colors.get(.ink), 1.0);
    var strokes = self.ink.strokeIterator();
    while (strokes.next()) |pts| {
        if (pts.len == 0) continue;
        self.ink_screen_scratch.clearRetainingCapacity();
        self.ink_screen_scratch.ensureTotalCapacity(w.allocator, pts.len * 2) catch continue;
        for (pts) |pt| {
            const vp = w.layout.pagePtToViewPt(page_index, pt.x, pt.y);
            self.ink_screen_scratch.appendAssumeCapacity(rx + @as(f32, @floatCast(@as(f64, vp.x) * px_per_pt)));
            self.ink_screen_scratch.appendAssumeCapacity(ry + @as(f32, @floatCast(@as(f64, vp.y) * px_per_pt)));
        }
        if (self.ink_screen_scratch.items.len >= 2) {
            draw.polyline(snapshot, self.ink_screen_scratch.items, line_w, color);
        }
    }
}

/// Draw selection frame, handles, active transform preview, and signature placement overlay.
pub const drawSelection = Transform.drawSelection;

fn commitInk(self: *Annotator) void {
    const w = self.window();
    const page = self.ink.page orelse return;
    defer self.ink.release(w.allocator);
    const doc = w.doc orelse return;
    if (!self.ink.hasStrokes()) return;

    const obj = doc.addInk(page, self.ink.strokes.items, self.ink.points.items, self.ink_stroke_width, self.colors.get(.ink), 1.0) catch {
        return w.showDocError(tr("Couldn't add the drawing"));
    };
    self.keepAdded(.{ .page_index = page, .obj_num = obj });
}

/// Commit active inline text and keep any resulting FreeText annotation selected.
pub const finishInlineText = Overlays.finishInlineText;

/// Prompt before embedding a non-subsettable font whole; returns true if awaiting confirmation.
pub const askWholeFont = Overlays.askWholeFont;

/// Open the appropriate editor (inline text, comments popover, or field properties) for `ref`.
pub fn editAnnot(self: *Annotator, ref: AnnotRef) void {
    const hit = self.findAnnot(ref) orelse return;
    switch (hit.annot.annot_type) {
        .free_text => Overlays.beginFreeTextEdit(self, ref.page_index, hit.annot),
        .note, .caret => self.showComments(ref, false, false),
        .widget => FieldProperties.show(self.window(), ref),
        else => {},
    }
}

/// True if clicking form widget `a` fills, toggles, or signs it.
pub const isActionable = Overlays.isActionable;

/// True if viewport point `(x, y)` hits the active field editor or the widget it covers.
pub const onFieldEditor = Overlays.onFieldEditor;

test {
    _ = Ink;
    _ = InlineText;
    _ = InlineText.RichTags;
    _ = InlineText.history;
}
