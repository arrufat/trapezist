//! Annotation tools and styles, the selected annotation, inline text, drawings,
//! redaction, form fields and undo
const Annotator = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const c = @import("c");

const Document = @import("core").Document;
const fonts = @import("fonts.zig");
const mupdf = @import("core").mupdf;
const PageAnnot = Document.PageAnnot;
const AnnotType = Document.AnnotType;
const AnnotRef = Document.AnnotRef;
const Matrix = Document.Matrix;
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
const SignWithCertificate = @import("signatures/SignWithCertificate.zig");
const signing = @import("core").signing;
const attachments = @import("attachments.zig");
const Comments = @import("Annotator/Comments.zig");
pub const MarkupPicker = @import("Annotator/MarkupPicker.zig");
pub const SignaturePicker = @import("Annotator/SignaturePicker.zig");
const SignaturePlacement = @import("Annotator/SignaturePlacement.zig");
const Canvas = @import("Canvas.zig");
const dark = @import("core").dark;
const dialogs = @import("dialogs.zig");
const draw = @import("draw.zig");
const settings = @import("settings.zig");
const ui = @import("ui.zig");
const cast = ui.cast;
const i18n = @import("i18n.zig");
const tr = i18n.tr;

pub const Tool = Bar.Tool;

/// Edits to the selected annotation that a quick repeat folds into the same undo step
const EditKind = enum { move, restyle };

/// Font size range for text annotations (pt), matching the toolbar
const MIN_FONT_PT = 6.0;
const MAX_FONT_PT = 300.0;

/// How long after one edit a like one still joins its undo step
const EDIT_MERGE_US = 2 * std.time.us_per_s;

/// Strokes this close (pt) to a drawing in progress join it
const INK_GROUP_PROXIMITY_PT: f32 = 80.0;

/// The pointer must move this far (px) before a press becomes a drag
const DRAG_THRESHOLD_PX = 4.0;

/// Corners clockwise on screen from the top-left, side midpoints clockwise from the top
pub const SelectionHandle = union(enum) { corner: u2, edge: u2, rotate, delete };

/// Selection handles' size and reach on screen (px)
const HANDLE_SIZE = 7.0;
const HANDLE_REACH = 7.0;
/// Distance of the rotation knob above the selection (px)
const ROTATE_KNOB_GAP = 22.0;
/// Room between an annotation and its selection outline (px)
const SELECTION_PAD = 3.0;
/// Delete button radius (px); replaces the outline's top-right corner handle
const DELETE_RADIUS = 9.0;
/// Snap distance in screen pixels, converted to page points at the current zoom
const SNAP_THRESHOLD_PX: f64 = 6.0;

const ACCENT = draw.accent;
const SNAP_GUIDE: draw.Color = .{ 0.93, 0.15, 0.55, 0.9 };

/// Colours of an area being marked for redaction
const REDACT_FILL = [4]f32{ 0.0, 0.0, 0.0, 0.3 };
const REDACT_BORDER = [4]f32{ 0.88, 0.11, 0.14, 1.0 };
/// Smaller boxes (pt) are taken for slips
const MIN_REDACT_PT = 2.0;

/// Top-most annotation under a viewport point. `annot.contents` is borrowed from the
/// document's annotation cache and is invalidated by the next edit of that page.
pub const AnnotHit = struct {
    page_index: usize,
    annot: PageAnnot,

    pub fn ref(h: AnnotHit) AnnotRef {
        return .{ .page_index = h.page_index, .obj_num = h.annot.obj_num };
    }
};

/// An annotation being moved, resized or rotated. Its texture follows the pointer while
/// the page renders without it, and stays after applying until the page re-renders.
const Transform = struct {
    ref: AnnotRef,
    /// Destination page of a move; other kinds stay on `ref`'s page
    page: usize,
    annot_type: AnnotType,
    op: Op,
    /// Rectangle and font size when the drag began
    rect: SelectionRect,
    font_size: f32,
    /// Pointer at the start: page points to move or resize, widget pixels to rotate
    start: PointPt,
    /// Set once the pointer moved past the drag threshold
    active: bool = false,
    /// Drawn until the page shows the result; till then, being dragged
    applied: bool = false,
    texture: ?draw.Texture = null,
    /// Active alignment guides while moving or resizing
    snap: geometry.Snap = .{},

    const Op = union(enum) {
        move: struct { dx: f32 = 0.0, dy: f32 = 0.0 },
        resize: struct {
            /// Fixed and dragged corners (page pt), and the axes that scale
            anchor: PointPt,
            corner: PointPt,
            axes: enum { both, x, y } = .both,
            sx: f32 = 1.0,
            sy: f32 = 1.0,
        },
        /// Clockwise on screen
        rotate: struct { angle: f32 = 0.0 },
    };

    /// Current rectangle (pt on `page`), before rotation
    fn currentRect(t: Transform) SelectionRect {
        return switch (t.op) {
            .move => |m| t.rect.offset(m.dx, m.dy),
            .resize => |s| scaledRect(t.rect, s.anchor, s.sx, s.sy),
            .rotate => t.rect,
        };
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
/// The colour each tool gives what it adds; see `colorTool`
colors: std.EnumArray(Tool, [3]f32) = .initDefault(MarkupPicker.colors[0], .{
    .freetext = .{ 0.10, 0.10, 0.12 },
    .caret = ACCENT,
    .shape = .{ 0.88, 0.11, 0.14 },
    .ink = .{ 0.10, 0.17, 0.36 },
    // What covers a redacted area
    .redact = .{ 0, 0, 0 },
}),
/// What the Redact tool's marks show once applied; UTF-8, up to the bar's limit
redact_text: [4 * Bar.OVERLAY_MAX_CHARS:0]u8 = @splat(0),
/// The Redact tool's marks repeat `redact_text` to fill their areas
redact_repeat: bool = false,
/// Markup last chosen from the selected-text menu
markup_kind: Document.Markup = .highlight,
/// What the file being chosen is for
pending_file: ?PendingFile = null,
/// Markup made from the selected-text menu while open; further choices change it
menu_markup: ?AnnotRef = null,
/// Selected text awaiting where its link goes; owned
linking: ?struct { page: usize, rects: []SelectionRect } = null,
/// What the Shapes tool draws, and how
shape_kind: Document.Shape = .arrow,
shape_width: f32 = 2.0,
/// What the Form Field tool adds
field_kind: Document.FieldKind = .text,
/// The radio button selected last, whose group a new one joins; forgotten on Esc, on
/// choosing a tool, or on clicking an empty place with Select
radio_join: ?Document.AnnotRef = null,
/// A shape, or a box to redact, being dragged out between two page points
area: ?AreaDraft = null,
/// A certificate signature drawn on the page, waiting to be put in place and confirmed
signature_placement: SignaturePlacement = .{},
/// A polygon being placed corner by corner with the Shapes tool
polygon: ?PolygonDraft = null,
/// Comments popover of an annotation
comments: Comments = .{},
freetext_font: Document.FreeTextFont = .sans,
freetext_font_size: f32 = 12.0,
ink_stroke_width: f32 = 2.0,
/// Form field being filled in on the page
field_editor: FieldEditor = .{},
/// Text being typed on the page with the Text tool
inline_text: InlineText = .{},
/// What follows once the user agrees to add a font whole, while Add Whole Font? asks
/// with the editor still open; null when no longer wanted
whole_font_then: ?AfterWholeFont = null,
/// The font families of the document whose text was last retyped, which it can be set in,
/// as its content was when they were read
doc_families: fonts.DocFamilies = .{},
doc_families_of: ?struct { doc: *Document, changes: u64 } = null,
/// Proximity-grouped multi-stroke drawing
ink: Ink = .{},
ink_screen_scratch: std.ArrayList(f32) = .empty,
snap_targets_scratch: std.ArrayList(geometry.RectPt) = .empty,
/// Annotation being moved, resized or turned
xform: ?Transform = null,
/// Selection handle under the pointer, for the cursor
hover_handle: ?SelectionHandle = null,
/// Pending clipboard read for a paste; cancelled if the window closes first
paste_cancel: ?*c.GCancellable = null,
/// Paste destination page, and top-left there unless pasting in place
paste_target: struct { page: usize, at: ?PointPt } = .{ .page = 0, .at = null },
/// Annotation clicked with Select, or just made with another tool
selected: ?AnnotRef = null,
/// Latest edit of the selected annotation, for merging undo steps
last_edit: ?struct { kind: EditKind, annot: AnnotRef, undo: Document.UndoState, time_us: i64 } = null,

/// A point on a page
const Spot = struct { page: usize, at: PointPt };

const PendingFile = union(enum) { image: Spot, change_image: AnnotRef, attach: Spot };

const AreaDraft = struct { kind: enum { shape, redact, field }, page: usize, start: PointPt, end: PointPt };

pub fn window(self: *Annotator) *Window {
    return @fieldParentPtr("annotator", self);
}

pub fn deinit(self: *Annotator, allocator: Allocator) void {
    self.cancelPaste();
    self.signature_placement.release();
    if (self.linking) |l| allocator.free(l.rects);
    self.ink.deinit(allocator);
    self.ink_screen_scratch.deinit(allocator);
    self.snap_targets_scratch.deinit(allocator);
    self.doc_families.deinit(allocator);
}

/// Drop everything in progress when the document closes
pub fn reset(self: *Annotator, update_ui: bool) void {
    self.cancelPaste();
    self.dropLinking();
    self.field_editor.cancel(self.window().allocator, update_ui);
    self.radio_join = null;
    self.comments.cancel();
    self.inline_text.cancel(update_ui);
    self.whole_font_then = null;
    self.ink.clear();
    self.dropTransform();
    self.area = null;
    self.signature_placement.cancel();
    self.polygon = null;
    self.selected = null;
    self.last_edit = null;
    self.menu_markup = null;
    self.pending_file = null;
    // Read again for the next document, which may come at the same address
    self.doc_families_of = null;
}

fn fontOf(a: PageAnnot) Document.FreeTextFont {
    return .of(std.mem.sliceTo(&a.font_name, 0));
}

// ---------------- Tools, undo ----------------

/// A tool picked in the bar; false while asking first, if the text being typed would
/// add a font whole
pub fn pickTool(self: *Annotator, tool: Tool) bool {
    if (self.askWholeFont(.{ .tool = tool })) {
        // The bar shows the tool still in use, once done with the button's toggling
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

pub fn setTool(self: *Annotator, tool: Tool) void {
    const w = self.window();
    // Commit what the tool was making; it stays selected for the Select tool
    self.finishInlineText();
    self.finishField();
    self.finishPolygon();
    if (tool != self.tool) self.commitInk();
    self.tool = tool;
    self.radio_join = null;
    // For the font choice of the text it edits
    if (tool == .edit_text) fonts.readInstalledFamilies(w.io, onInstalledFamilies);
    if (tool != .select) self.selected = null;
    w.annot_bar.setTool(tool);
    self.syncBar();
    Canvas.queueDraw(w.canvas);
    // Clickable targets depend on the tool; the next motion re-checks
    w.hover = .none;
    w.updateCanvasCursor();
}

/// Add any text being typed, and the drawing in progress
pub fn finishPending(self: *Annotator) void {
    self.comments.finish();
    self.finishPolygon();
    self.finishField();
    self.finishInlineText();
    self.commitInk();
}

pub fn updateUndoRedoState(self: *Annotator) void {
    const w = self.window();
    const has_ink_strokes = self.ink.hasStrokes();
    const st: Document.UndoState = if (w.doc) |d| d.undoState() else .{ .current = 0, .steps = 0 };
    // Text being typed undoes its own changes, and the document's once it closes
    const editing = self.inline_text.isActive();
    const can_undo = if (editing) self.inline_text.canUndo() else has_ink_strokes or st.current > 0;
    const can_redo = if (editing) self.inline_text.canRedo() else !has_ink_strokes and st.current < st.steps;
    w.annot_bar.setUndoRedo(can_undo, can_redo);
    const actions = ui.cast(*c.GActionMap, w.window);
    ui.setActionEnabled(actions, "undo", can_undo);
    ui.setActionEnabled(actions, "redo", can_redo);
}

pub fn undo(self: *Annotator) void {
    const w = self.window();
    if (self.inline_text.isActive()) {
        self.inline_text.undo();
        return self.refocusAfterToolbar();
    }
    self.finishField();
    // Mid-drawing, undo the last uncommitted stroke first
    if (self.ink.hasStrokes()) {
        self.ink.popStroke();
        self.updateUndoRedoState();
        Canvas.queueDraw(w.canvas);
        return;
    }
    const doc = w.doc orelse return;
    if (!doc.canUndo()) return;
    _ = doc.undo() catch return w.showDocError(tr("Couldn't undo"));
    self.dropTransform();
}

pub fn redo(self: *Annotator) void {
    const w = self.window();
    if (self.inline_text.isActive()) {
        self.inline_text.redo();
        return self.refocusAfterToolbar();
    }
    self.finishField();
    if (self.ink.hasStrokes()) return;
    const doc = w.doc orelse return;
    if (!doc.canRedo()) return;
    _ = doc.redo() catch return w.showDocError(tr("Couldn't redo"));
    self.dropTransform();
}

/// Show toolbar options for the text being typed, else the selection, else the tool's defaults
pub fn syncBar(self: *Annotator) void {
    const bar = self.window().annot_bar;
    if (self.inline_text.isActive()) {
        const t = self.inline_text.target;
        // Recognized text stays unseen, so it has no look to change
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
        // Deleted, or undone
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

// ---------------- Toolbar changes ----------------

/// Tool whose colour `tool` uses; uncoloured tools share Highlight's, as does the selected-text menu
fn colorTool(tool: Tool) Tool {
    return switch (tool) {
        .select, .edit_text, .image => .highlight,
        else => tool,
    };
}

/// How the Redact tool's marks look once applied
fn redaction(self: *Annotator) Document.Redaction {
    return .{ .fill = self.colors.get(.redact), .text = std.mem.sliceTo(&self.redact_text, 0), .repeat = self.redact_repeat };
}

pub fn highlightColor(self: *const Annotator) [3]f32 {
    return self.colors.get(.highlight);
}

/// The tool that makes annotations of type `t`, or Select for none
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

/// Whether toolbar changes set the tool's style: nothing selected, or the tool just made the selection
fn stylesNext(self: *Annotator) bool {
    const sel = self.selectedAnnot() orelse return true;
    return self.tool != .select and toolOf(sel.annot.annot_type) == self.tool;
}

pub fn setColor(self: *Annotator, rgb: [3]f32) void {
    defer self.refocusAfterToolbar();
    if (self.inline_text.isRich()) return self.restyleWords(InlineText.setColor, .{rgb});
    if (self.inline_text.isActive()) {
        const t = self.inline_text.target;
        return self.restyleInlineText(t.font, t.font_size, rgb);
    }
    if (self.stylesNext()) self.colors.set(colorTool(self.tool), rgb);
    const sel = self.selectedAnnot() orelse return;
    const a = sel.annot;
    if (a.annot_type == .free_text) return self.restyleFreeText(sel, fontOf(a), a.font_size, rgb);
    self.restyle(sel, rgb, null);
}

pub fn setFont(self: *Annotator, family: Document.FreeTextFont, size_pt: f32) void {
    defer self.refocusAfterToolbar();
    // Page text takes its family from a choice of its own
    if (self.inline_text.isRich()) return self.restyleWords(InlineText.setSize, .{size_pt});
    if (self.inline_text.isActive()) {
        return self.restyleInlineText(family, size_pt, self.inline_text.target.color);
    }
    if (self.stylesNext()) {
        self.freetext_font = family;
        self.freetext_font_size = size_pt;
    }
    const sel = self.selectedAnnot() orelse return;
    if (sel.annot.annot_type == .free_text) self.restyleFreeText(sel, family, size_pt, sel.annot.color);
}

/// Change the selected words of the page text being retyped, else all of it or the
/// words typed next, as `f` does, then type on
pub fn restyleWords(self: *Annotator, comptime f: anytype, args: anytype) void {
    defer self.refocusAfterToolbar();
    @call(.auto, f, .{&self.inline_text} ++ args);
    self.syncBar();
    self.updateUndoRedoState();
}

/// Set the Highlight tool's markup kind, and change the selected markup's
pub fn setMarkupKind(self: *Annotator, kind: Document.Markup) void {
    defer self.refocusAfterToolbar();
    if (self.stylesNext()) self.markup_kind = kind;
    const sel = self.selectedAnnot() orelse return;
    const old = Document.Markup.of(sel.annot.annot_type) orelse return;
    if (old == kind) return;
    const ref = sel.ref();
    const obj = self.editSelected(.restyle, ref, Document.remark, .{ kind, sel.annot.color }, tr("Couldn't change the markup")) orelse return;
    // Remarking replaces the annotation; keep the new one selected, its edit too
    const now: AnnotRef = .{ .page_index = ref.page_index, .obj_num = obj };
    self.selected = now;
    self.last_edit.?.annot = now;
    self.syncBar();
}

pub fn setStrokeWidth(self: *Annotator, width_pt: f32) void {
    defer self.refocusAfterToolbar();
    if (self.stylesNext()) {
        if (self.tool == .shape) self.shape_width = width_pt else self.ink_stroke_width = width_pt;
    }
    const sel = self.selectedAnnot() orelse return;
    if (sel.annot.annot_type == .ink or sel.annot.annot_type.kind() == .shape) self.restyle(sel, null, width_pt);
}

/// Set the Redact tool's overlay text, and change the selected mark's. Keeps the
/// focus in the bar's entry, being typed in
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

/// Set whether the Redact tool's marks repeat their text, and the selected mark's
pub fn setOverlayRepeat(self: *Annotator, repeat: bool) void {
    defer self.refocusAfterToolbar();
    if (self.stylesNext()) self.redact_repeat = repeat;
    const sel = self.selectedAnnot() orelse return;
    if (sel.annot.annot_type != .redact) return;
    _ = self.editSelected(.restyle, sel.ref(), Document.setOverlayRepeat, .{repeat}, tr("Couldn't change the overlay text"));
}

pub fn setShapeKind(self: *Annotator, kind: Document.Shape) void {
    self.finishPolygon();
    self.shape_kind = kind;
}

/// A new kind of field starts no radio group of the last
pub fn setFieldKind(self: *Annotator, kind: Document.FieldKind) void {
    self.field_kind = kind;
    self.radio_join = null;
}

/// Return keyboard focus to the inline text or the selected annotation
fn refocusAfterToolbar(self: *Annotator) void {
    if (self.inline_text.isActive()) {
        self.inline_text.grabFocus();
    } else if (self.selected != null) {
        _ = c.gtk_widget_grab_focus(self.window().canvas);
    }
}

// ---------------- Finding and selecting annotations ----------------

pub fn annotAtViewport(self: *Annotator, vx: f64, vy: f64, include_widgets: bool) ?AnnotHit {
    return self.annotAt(self.window().hitTestViewport(vx, vy) orelse return null, include_widgets);
}

/// Top-most annotation at page point `hit`
pub fn annotAt(self: *Annotator, hit: Layout.HitResult, include_widgets: bool) ?AnnotHit {
    const doc = self.window().doc orelse return null;
    // Listed bottom to top: the last hit is the top-most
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

/// Top-most annotation at (vx, vy), if it is FreeText
fn freeTextAtViewport(self: *Annotator, vx: f64, vy: f64) ?AnnotHit {
    const hit = self.annotAtViewport(vx, vy, false) orelse return null;
    return if (hit.annot.annot_type == .free_text) hit else null;
}

/// Annotation `ref` as the page now has it, if it still exists. `annot.contents` is
/// borrowed as with `annotAtViewport`.
fn findAnnot(self: *Annotator, ref: AnnotRef) ?AnnotHit {
    const doc = self.window().doc orelse return null;
    return .{ .page_index = ref.page_index, .annot = doc.findAnnot(ref) orelse return null };
}

fn selectedAnnot(self: *Annotator) ?AnnotHit {
    return self.findAnnot(self.selected orelse return null);
}

pub fn isSelected(self: *const Annotator, ref: AnnotRef) bool {
    const sel = self.selected orelse return false;
    return sel.eql(ref);
}

/// The selected annotation, if (x, y) is on it
fn selectionAt(self: *Annotator, x: f64, y: f64) ?AnnotHit {
    const hit = self.annotAtViewport(x, y, self.tool == .form_field) orelse return null;
    return if (self.isSelected(hit.ref())) hit else null;
}

/// Select just-made annotation `ref`, keeping the current tool
fn keepAdded(self: *Annotator, ref: AnnotRef) void {
    self.last_edit = null;
    self.select(ref);
}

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

// ---------------- Editing ----------------

/// Whether an edit joins the previous undo step: same kind and annotation, within
/// EDIT_MERGE_US, and that step is still the latest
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

/// Call `edit(doc, page, obj_num, args..., merge)` on annotation `ref`, joining a like
/// edit's undo step; null on failure, reported
fn editSelected(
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

/// Restyle text annotation `sel`; refits its rectangle when the font changes
fn restyleFreeText(self: *Annotator, sel: AnnotHit, font: Document.FreeTextFont, font_size: f32, color: [3]f32) void {
    self.restyleFreeTextAt(sel, font, font_size, color, .{ .x = sel.annot.rect.x0, .y = sel.annot.rect.y0 }, true);
}

/// Same, with the top-left at `origin`; `join` allows merging into the previous undo step
fn restyleFreeTextAt(self: *Annotator, sel: AnnotHit, font: Document.FreeTextFont, font_size: f32, color: [3]f32, origin: PointPt, join: bool) void {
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
        // Keep grown text on the page
        doc.fitFreeTextOnPage(page, text, origin.x, origin.y, font, font_size);
    const ref = sel.ref();
    doc.updateFreeText(page, a.obj_num, rect, text, font, font_size, color, join and self.joinsLastEdit(.restyle, ref)) catch {
        w.showDocError(tr("Couldn't restyle the text"));
        // Re-render in case it was hidden while resized
        return w.rerenderPages(&.{page});
    };
    if (join) self.noteEdit(.restyle, ref);
}

/// Recolour annotation `sel`, or set its stroke width
fn restyle(self: *Annotator, sel: AnnotHit, rgb: ?[3]f32, border_width: ?f32) void {
    _ = self.editSelected(.restyle, sel.ref(), Document.setAnnotStyle, .{ rgb, border_width }, tr("Couldn't restyle the annotation"));
}

/// Move the selection by screen-aligned (dx, dy) pt, keeping it on its page
fn nudgeSelected(self: *Annotator, dx_view: f32, dy_view: f32) void {
    const w = self.window();
    const sel = self.selectedAnnot() orelse return;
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
    _ = self.editSelected(.move, sel.ref(), Document.transformAnnot, .{ mupdf.translate(dx, dy), 1.0 }, tr("Couldn't move the annotation"));
}

pub fn delete(self: *Annotator, ref: AnnotRef) void {
    const w = self.window();
    self.finishInlineText();
    // Text typed in the field being deleted goes with it
    if (self.isEditingField(ref)) {
        self.field_editor.cancel(w.allocator, true);
    } else self.finishField();
    const doc = w.doc orelse return;
    doc.deleteAnnot(ref.page_index, ref.obj_num, false) catch |e| {
        w.showDocError(if (e == error.SignedField) signedFieldStays() else tr("Couldn't delete the annotation"));
        return;
    };
}

/// Why a signed field can't be cut or deleted
fn signedFieldStays() [*:0]const u8 {
    return tr("A signed field can't be deleted: remove its signature instead");
}

/// Keys for the drawing or polygon in progress, or the selection; returns whether handled
pub fn onKey(self: *Annotator, keyval: c.guint, state: c.GdkModifierType) bool {
    if (self.signature_placement.onKey(keyval, state)) return true;
    if ((keyval == c.GDK_KEY_Return or keyval == c.GDK_KEY_Escape) and self.ink.hasPoints()) {
        self.commitInk();
        return true;
    }
    // Placing a polygon: Enter closes it, Backspace takes back a corner, Esc drops it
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
    const step = nudgeStep(self.window(), state);
    const arrow = switch (keyval) {
        c.GDK_KEY_Left, c.GDK_KEY_Right, c.GDK_KEY_Up, c.GDK_KEY_Down => true,
        else => false,
    };
    // Other Ctrl/Alt shortcuts pass through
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
                c.GDK_KEY_Left => self.nudgeSelected(-step, 0.0),
                c.GDK_KEY_Right => self.nudgeSelected(step, 0.0),
                c.GDK_KEY_Up => self.nudgeSelected(0.0, -step),
                else => self.nudgeSelected(0.0, step),
            }
        },
        else => return false,
    }
    return true;
}

pub fn highlightSelection(self: *Annotator) void {
    _ = self.addMarkup(.highlight, self.highlightColor());
}

/// Mark the selected text; while the menu stays open, marking again replaces it in one undo step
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

/// Called when the selected-text menu closes
pub fn endMenuMarkup(self: *Annotator) void {
    self.menu_markup = null;
}

/// Returns the markup made, if any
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

// ---------------- Images ----------------

/// Ask for a file for `pending`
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

/// Place image `path` at `spot`, at most half the page, and select it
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

/// Add signature `path` where the context menu opened, in the ink chosen, at most a third
/// of the page's width, and select it while editing, to move and resize it at once; Undo
/// and Delete are at hand there
pub fn addSignatureAtContext(self: *Annotator, path: [:0]const u8) void {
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

/// Choose a new image for picture `ref`
pub fn changeImage(self: *Annotator, ref: AnnotRef) void {
    self.chooseFile(.{ .change_image = ref }, dialogs.fileDialog(tr("Change Image"), .images));
}

fn replaceImage(self: *Annotator, ref: AnnotRef, path: [:0]const u8) void {
    const w = self.window();
    const doc = w.doc orelse return;
    doc.setStampImage(ref.page_index, ref.obj_num, path) catch {
        return w.showDocError(tr("Couldn't change the image"));
    };
    // Its height may have changed
    Canvas.queueDraw(w.canvas);
}

// ---------------- Notes, carets and replies ----------------

/// Add a selected note and open its comments
pub fn addNote(self: *Annotator, page: usize, at: PointPt) void {
    self.addNoteWith(page, at, "");
}

/// As `addNote`, the note starting with `text`
pub fn addNoteWith(self: *Annotator, page: usize, at: PointPt, text: [:0]const u8) void {
    const w = self.window();
    const doc = w.doc orelse return;
    const obj = doc.addNote(page, at.x, at.y, self.colors.get(.note), text) catch {
        return w.showDocError(tr("Couldn't add the note"));
    };
    self.justAdded(.{ .page_index = page, .obj_num = obj });
}

/// Ask for a file, then attach it in an icon at `at`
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

/// Add a selected insertion caret and open its comments; on a text line it sits under the
/// baseline, sized to the text
pub fn addCaret(self: *Annotator, page: usize, at: PointPt) void {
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

/// Select just-added `ref` and open its comments
fn justAdded(self: *Annotator, ref: AnnotRef) void {
    self.keepAdded(ref);
    self.showComments(ref, true, false);
}

/// `fresh`: just added; `to_reply`: open for a reply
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

// ---------------- Cut, copy and paste ----------------

/// Clipboard format: a one-page PDF holding a copy of the annotation
const CLIP_MIME = "application/x-trapezist-annotation";

pub fn canPaste(self: *Annotator) bool {
    const clipboard = c.gtk_widget_get_clipboard(self.window().canvas);
    const formats = c.gdk_clipboard_get_formats(clipboard);
    return c.gdk_content_formats_contain_mime_type(formats, CLIP_MIME) != 0;
}

/// Copy annotation `ref` and say so
pub fn copyAndTell(self: *Annotator, ref: AnnotRef) void {
    const field = if (self.findAnnot(ref)) |hit| hit.annot.annot_type == .widget else false;
    if (self.copy(ref)) self.window().showToast(if (field) tr("Field copied") else tr("Annotation copied"));
}

/// Copy annotation `ref`, plus its text as text/plain; false if not found. A form field
/// pastes as a field of its own, under the next free name.
pub fn copy(self: *Annotator, ref: AnnotRef) bool {
    const w = self.window();
    const doc = w.doc orelse return false;
    const hit = self.findAnnot(ref) orelse return false;
    const clip = doc.copyAnnot(w.allocator, ref.page_index, ref.obj_num) catch {
        w.showToast(tr("Couldn't copy the annotation"));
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

pub fn cut(self: *Annotator, ref: AnnotRef) void {
    if (self.findAnnot(ref)) |hit| if (hit.annot.widget_type == .signed) return self.window().showDocError(signedFieldStays());
    if (!self.copy(ref)) return;
    if (self.selected) |s| if (s.eql(ref)) {
        self.selected = null;
    };
    self.delete(ref);
}

/// Paste with the top-left at viewport point `at` if on a page, else in place on the current page
pub fn paste(self: *Annotator, at: ?[2]f64) void {
    const w = self.window();
    if (w.doc == null) return;
    if (!self.canPaste()) return w.showToast(tr("No annotation to paste"));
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

fn cancelPaste(self: *Annotator) void {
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
    const self = cast(*Annotator, data.?);
    const input = stream orelse {
        self.cancelPaste();
        return self.window().showToast(tr("Couldn't read the clipboard"));
    };
    defer c.g_object_unref(input);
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
    const self = cast(*Annotator, data.?);
    self.cancelPaste();
    if (n < 0) return self.window().showToast(tr("Couldn't read the clipboard"));
    const bytes = c.g_memory_output_stream_steal_as_bytes(cast(*c.GMemoryOutputStream, out)).?;
    defer c.g_bytes_unref(bytes);
    var len: usize = 0;
    const ptr: [*]const u8 = @ptrCast(c.g_bytes_get_data(bytes, &len) orelse return);
    self.pasteClip(ptr[0..len]);
}

fn pasteClip(self: *Annotator, clip: []const u8) void {
    const w = self.window();
    const doc = w.doc orelse return;
    const target = self.paste_target;
    if (target.page >= doc.pageCount()) return;
    const obj = doc.pasteAnnot(target.page, clip, target.at) catch {
        w.showDocError(tr("Couldn't paste the annotation"));
        return;
    };
    self.select(.{ .page_index = target.page, .obj_num = obj });
}

// ---------------- Redaction ----------------

/// Mark the just-selected text with the Highlight or Redact tool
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

/// Redact the selected text now, leaving other marks; undoable, so no confirmation
pub fn redactSelection(self: *Annotator) void {
    const w = self.window();
    const page = self.redactablePage() orelse return;
    w.doc.?.redact(page, w.selection.rects, self.redaction()) catch {
        w.showDocError(tr("Couldn't redact the text"));
        return;
    };
    w.selection.clear(w.allocator);
}

/// Ask where the selected text links to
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

/// A page by its label or number, else a web or email address, given a scheme if it
/// has none; null for a page number past the end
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

/// Page of the selected text, if redactable
fn redactablePage(self: *Annotator) ?usize {
    const w = self.window();
    if (w.doc == null or w.selection.isEmpty()) return null;
    return w.selection.page;
}

/// Mark the dragged box for redaction, unless too small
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

/// Confirm, then apply every redaction mark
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

/// Box being marked on page `page_index`, drawn at (rx, ry)
fn drawRedactArea(self: *Annotator, snapshot: draw.Snapshot, page_index: usize, rx: f32, ry: f32) void {
    const area = self.area orelse return;
    if (area.kind != .redact or area.page != page_index) return;
    const rect: SelectionRect = .spanning(area.start, area.end);
    const r = self.window().layout.pageRectToScreen(page_index, rx, ry, rect, 0.0);
    draw.rect(snapshot, r.x, r.y, r.w, r.h, REDACT_FILL);
    draw.border(snapshot, r.x, r.y, r.w, r.h, 1.5, REDACT_BORDER);
}

// ---------------- Form fields ----------------

/// Size (pt) of a field placed with a click
fn defaultFieldSize(kind: Document.FieldKind) PointPt {
    return switch (kind) {
        .text, .dropdown => .{ .x = 150, .y = 20 },
        .checkbox, .radio => .{ .x = 12, .y = 12 },
        // Room for a name and a few lines of details
        .signature => .{ .x = 200, .y = 50 },
    };
}

/// Smaller fields (pt across) are taken for slips
const MIN_FIELD_PT = 6.0;

/// Top-most form field at (x, y)
fn fieldAtViewport(self: *Annotator, x: f64, y: f64) ?AnnotHit {
    const hit = self.annotAtViewport(x, y, true) orelse return null;
    return if (hit.annot.annot_type == .widget) hit else null;
}

/// What pointing at a form field shows: its tooltip, as readers show it, or with the
/// Form Field tool its name and then its tooltip. Null over no field, or none to show;
/// else owned.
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

/// Add the dragged-out field; a click, or a slip, places one of the default size there
fn commitFieldArea(self: *Annotator) void {
    const area = self.area orelse return;
    self.area = null;
    var rect: SelectionRect = .spanning(area.start, area.end);
    if (rect.x1 - rect.x0 < MIN_FIELD_PT or rect.y1 - rect.y0 < MIN_FIELD_PT) {
        const size = defaultFieldSize(self.field_kind);
        rect = .{ .x0 = area.start.x, .y0 = area.start.y, .x1 = area.start.x + size.x, .y1 = area.start.y + size.y };
        return self.addField(area.page, rect.shiftedOnto(self.window().layout.page_sizes_pt[area.page]));
    }
    // Checkboxes and radio buttons are drawn square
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
    // Clicking on builds a group; Esc first starts another
    const join: ?i32 = if (self.radio_join) |r| if (r.page_index == page) r.obj_num else null else null;
    const obj = doc.addField(page, self.field_kind, rect, join) catch return w.showDocError(tr("Couldn't add the field"));
    self.keepAdded(.{ .page_index = page, .obj_num = obj });
}

/// Field being dragged out on page `page_index`, drawn at (rx, ry)
fn drawFieldDraft(self: *Annotator, snapshot: draw.Snapshot, page_index: usize, rx: f32, ry: f32) void {
    const area = self.area orelse return;
    if (area.kind != .field or area.page != page_index) return;
    const r = self.window().layout.pageRectToScreen(page_index, rx, ry, .spanning(area.start, area.end), 0.0);
    draw.rect(snapshot, r.x, r.y, r.w, r.h, draw.rgba3(ACCENT, 0.15));
    draw.border(snapshot, r.x, r.y, r.w, r.h, 1.5, draw.rgba3(ACCENT, 1.0));
}

// ---------------- Shapes ----------------

/// Smaller shapes (pt across) are taken for slips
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

/// Add the dragged shape, unless too small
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

/// Place a polygon corner; a double click, or a click on the first corner, closes it
fn placeCorner(self: *Annotator, n_press: c_int, x: f64, y: f64) void {
    const w = self.window();
    // The double click's first press already placed a corner
    if (n_press >= 2) return self.finishPolygon();
    if (self.polygon) |*p| {
        const pt = w.viewportToPagePt(p.page, x, y);
        const reach: f32 = @floatCast(HANDLE_REACH / w.layout.pxPerPt());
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

/// Add the polygon if it has at least 3 corners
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

/// Polygon being placed on page `page_index`, with its next side to the pointer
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

/// Shape being dragged out on page `page_index`, drawn at (rx, ry)
fn drawShapeDraft(self: *Annotator, snapshot: draw.Snapshot, page_index: usize, rx: f32, ry: f32, px_per_pt: f64) void {
    const d = self.area orelse return;
    if (d.kind != .shape or d.page != page_index) return;
    const w = self.window();
    const line_w: f32 = @floatCast(@max(1.0, @as(f64, self.shape_width) * px_per_pt));
    const color = draw.rgba3(self.colors.get(.shape), 1.0);
    switch (self.shape_kind) {
        .rectangle, .ellipse => {
            const r = w.layout.pageRectToScreen(page_index, rx, ry, .spanning(d.start, d.end), 0.0);
            // MuPDF draws the line inside the box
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
            // Open head, sides at 30° to the line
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

/// Handle a press before the window does; true if consumed
pub fn preClick(self: *Annotator, button: c.guint, x: f64, y: f64) bool {
    if (self.inline_text.contains(x, y)) return true;
    // A click outside the text being typed finishes it, but only asks if it would add a
    // font whole
    if (self.askWholeFont(.finish)) return true;
    // A click outside the field commits it and continues
    if (self.field_editor.contains(x, y)) return true;
    self.finishField();
    if (button == 1) {
        if (self.handleAt(x, y)) |h| {
            if (h == .delete) if (self.selected) |ref| self.delete(ref);
            return true;
        }
        if (self.xform) |t| if (!t.applied and t.op != .move) return true;
    }
    // Text and Edit Text tools edit existing text annotations in place
    const typing_tool = self.tool == .freetext or self.tool == .edit_text;
    if (button == 1 and typing_tool) if (self.freeTextAtViewport(x, y)) |hit| {
        if (!self.inline_text.isActive() or hit.annot.obj_num != self.inline_text.target.obj_num) {
            self.beginFreeTextEdit(hit.page_index, hit.annot);
            return true;
        }
    };
    // Edit Text retypes a page line; while typing, a click elsewhere only finishes, as
    // the page changed under it
    if (button == 1 and self.tool == .edit_text and !self.inline_text.isActive()) {
        _ = self.beginLineEdit(x, y);
        return true;
    }
    if (self.inline_text.isActive()) {
        self.finishInlineText();
        if (button == 1 and typing_tool) return true;
    }
    return false;
}

/// Primary click; false lets a link under it be followed
pub fn click(self: *Annotator, n_press: c_int, x: f64, y: f64) bool {
    const w = self.window();
    // Clicking what the tool just made keeps it; elsewhere, make another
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
            self.beginInlineText(.{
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
            // Select a mark, to delete it
            const hit = self.annotAtViewport(x, y, false);
            self.select(if (hit) |h| if (h.annot.annot_type == .redact) h.ref() else null else null);
            return true;
        },
        // A new field is placed on release, as the press may begin a drag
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
        // While editing, a field is picked up like any annotation, and filled in with a
        // double click
        if (self.inEditMode() and n_press == 1) {
            self.select(hit.ref());
            return true;
        }
        if (self.fillField(hit)) return true;
        self.select(null);
        return false;
    }
    if (n_press == 2 and self.activate(hit)) return true;
    self.select(hit.ref());
    return false;
}

/// Open annotation `hit` (double click or Enter); false if it has nothing to open
fn activate(self: *Annotator, hit: AnnotHit) bool {
    switch (hit.annot.annot_type) {
        .free_text, .stamp => if (!self.inEditMode()) return false,
        else => {},
    }
    switch (hit.annot.annot_type) {
        .free_text => self.beginFreeTextEdit(hit.page_index, hit.annot),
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
        // The Form Field tool edits its properties; the others fill it in
        .widget => {
            if (self.tool != .form_field) return self.fillField(hit);
            if (!self.inEditMode()) return false;
            self.select(hit.ref());
            FieldProperties.show(self.window(), hit.ref());
        },
        else => return false,
    }
    return true;
}

/// Toggle field `hit`, or open an editor over it; false if it can't be filled in
fn fillField(self: *Annotator, hit: AnnotHit) bool {
    if (hit.annot.is_readonly) return false;
    switch (hit.annot.widget_type) {
        .checkbox, .radiobutton => {
            const w = self.window();
            const doc = w.doc orelse return true;
            doc.toggleWidget(hit.page_index, hit.annot.obj_num) catch w.showDocError(tr("Couldn't change the field"));
        },
        .text => self.beginFieldEdit(hit.page_index, hit.annot),
        .choice => {
            self.beginFieldEdit(hit.page_index, hit.annot);
            self.field_editor.popup();
        },
        .signature => {
            if (!isSignable(hit.annot)) return false;
            SignWithCertificate.showField(self.window(), hit.page_index, hit.annot.obj_num);
        },
        else => return false,
    }
    return true;
}

/// With the edit bar shown. Only then do gestures and keys move, resize, delete or
/// rewrite annotations, so reading can't change the document by mistake; menu entries
/// still do, as they are chosen on purpose
pub fn inEditMode(self: *Annotator) bool {
    return c.gtk_toggle_button_get_active(self.window().annot_bar.toggle) != 0;
}

/// Ask where to save the file attached by annotation `ref`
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

/// A drag begins at (x, y), on page point `hit`; true if consumed
pub fn dragBegin(self: *Annotator, x: f64, y: f64, hit: ?Layout.HitResult) bool {
    const w = self.window();
    // Placing a signature takes every drag, whatever the tool
    if (self.signature_placement.dragBegin(x, y)) return true;
    // Handles work with any tool
    if (self.handleAt(x, y)) |h| {
        if (h == .delete) return true;
        const sel = self.selectedAnnot() orelse return true;
        self.beginTransform(sel, if (h == .rotate) .rotate else .resize, h == .edge, x, y);
        return true;
    }
    if (self.tool == .freetext or self.tool == .edit_text) return true;
    // What the tool just made can be moved, as with Select
    if (self.tool != .select) if (self.selectionAt(x, y)) |sel| if (sel.annot.annot_type.can(.move)) {
        self.beginTransform(sel, .move, false, x, y);
        return true;
    };
    const at = hit orelse return false;
    const pt: PointPt = .{ .x = at.x_pt, .y = at.y_pt };
    switch (self.tool) {
        .ink => {
            // A distant stroke starts a new annotation
            if (self.ink.page != null and !self.ink.isNear(at.page_index, pt, INK_GROUP_PROXIMITY_PT)) {
                self.commitInk();
            }
            self.select(null);
            self.ink.beginStroke(w.allocator, at.page_index, pt) catch return true;
            Canvas.queueDraw(w.canvas);
        },
        // A polygon is placed by clicking
        .shape => if (self.shape_kind != .polygon) {
            self.select(null);
            self.area = .{ .kind = .shape, .page = at.page_index, .start = pt, .end = pt };
        },
        .redact => {
            // Over text, mark by selecting it; elsewhere, drag a box
            if (w.textAtViewport(x, y)) return false;
            self.area = .{ .kind = .redact, .page = at.page_index, .start = pt, .end = pt };
        },
        // A field is moved; elsewhere, a new one dragged out
        .form_field => if (self.fieldAtViewport(x, y)) |f| {
            self.select(f.ref());
            self.beginTransform(f, .move, false, x, y);
        } else {
            self.select(null);
            self.area = .{ .kind = .field, .page = at.page_index, .start = pt, .end = pt };
        },
        .select => {
            if (!self.inEditMode()) return false;
            const a = self.annotAtViewport(x, y, true) orelse return false;
            if (!a.annot.annot_type.can(.move)) return false;
            self.beginTransform(a, .move, false, x, y);
        },
        else => return false,
    }
    return true;
}

/// The drag from (x0, y0) moved by (dx, dy); true if consumed
pub fn dragUpdate(self: *Annotator, x0: f64, y0: f64, dx: f64, dy: f64, shift: bool, ctrl: bool) bool {
    const w = self.window();
    if (self.signature_placement.dragUpdate(x0 + dx, y0 + dy)) return true;
    if (self.xform) |*t| if (!t.applied) {
        if (!t.active) {
            if (@abs(dx) < DRAG_THRESHOLD_PX and @abs(dy) < DRAG_THRESHOLD_PX) return true;
            self.activateTransform(t);
        }
        self.updateTransform(t, x0 + dx, y0 + dy, shift, ctrl);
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

/// True if consumed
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
        if (t.active) self.applyTransform(t) else self.dropTransform();
        Canvas.queueDraw(w.canvas);
        return true;
    };
    return false;
}

/// Update the hovered handle, unless mid-drag
pub fn pointerMoved(self: *Annotator, x: f64, y: f64) enum { dragging, idle } {
    const w = self.window();
    self.signature_placement.pointerMoved(x, y);
    // The polygon's next side follows the pointer
    if (self.polygon != null) Canvas.queueDraw(w.canvas);
    const dragging = if (self.xform) |t| !t.applied else false;
    const handle = if (dragging) self.hover_handle else self.handleAt(x, y);
    if (!std.meta.eql(handle, self.hover_handle)) {
        // The delete button turns red under the pointer
        const del: ?SelectionHandle = .delete;
        if (std.meta.eql(handle, del) or std.meta.eql(self.hover_handle, del)) Canvas.queueDraw(w.canvas);
        self.hover_handle = handle;
        w.updateCanvasCursor();
    }
    return if (dragging) .dragging else .idle;
}

/// Page `page` re-rendered, so it now shows the transformed annotation itself
pub fn pageRendered(self: *Annotator, page: usize) void {
    if (self.xform) |x| if (x.applied and x.ref.page_index == page) self.dropTransform();
}

// ---------------- Drawing ----------------

/// Draw what is in progress on page `page_index`, drawn at (rx, ry)
pub fn drawPage(self: *Annotator, snapshot: draw.Snapshot, page_index: usize, rx: f32, ry: f32) void {
    const px_per_pt = self.window().layout.pxPerPt();
    self.drawInk(snapshot, page_index, rx, ry, px_per_pt);
    self.drawRedactArea(snapshot, page_index, rx, ry);
    self.drawPolygonDraft(snapshot, page_index, rx, ry, px_per_pt);
    self.drawShapeDraft(snapshot, page_index, rx, ry, px_per_pt);
    self.drawFieldDraft(snapshot, page_index, rx, ry);
    self.drawReplacedLine(snapshot, page_index, rx, ry);
}

/// Selected text colour: the markup the tool applies, or the plain selection colour
pub fn selectionColor(self: *const Annotator) draw.Color {
    return switch (self.tool) {
        .highlight => draw.rgba3(self.highlightColor(), Document.highlight_opacity),
        .redact => REDACT_FILL,
        else => draw.rgba3(ACCENT, 0.35),
    };
}

/// Drawing in progress on page `page_index`, drawn at (rx, ry)
fn drawInk(self: *Annotator, snapshot: draw.Snapshot, page_index: usize, rx: f32, ry: f32, px_per_pt: f64) void {
    if (self.ink.page != page_index) return;
    const w = self.window();
    const line_w: f32 = @floatCast(@max(1.0, @as(f64, self.ink_stroke_width) * px_per_pt));
    const color = draw.rgba3(self.colors.get(.ink), 1.0);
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
            draw.polyline(snapshot, self.ink_screen_scratch.items, line_w, color);
        }
    }
}

/// The selection outline and handles, or the texture of a transform, over the pages
pub fn drawSelection(self: *Annotator, snapshot: draw.Snapshot) void {
    const w = self.window();
    // Over everything else
    defer self.signature_placement.drawOver(snapshot);
    if (self.xform) |t| if (t.active or t.applied) {
        const r = w.screenRect(t.page, t.currentRect(), 0.0) orelse return;
        {
            const angle = if (t.op == .rotate) t.op.rotate.angle else 0.0;
            const turned = angle != 0.0;
            if (turned) draw.pushRotation(snapshot, r.x + r.w / 2.0, r.y + r.h / 2.0, std.math.radiansToDegrees(angle));
            defer if (turned) draw.restore(snapshot);
            if (t.texture) |tex| draw.texture(snapshot, tex, r.x, r.y, r.w, r.h, true);
            if (!t.applied) {
                const pad = SELECTION_PAD;
                draw.border(snapshot, r.x - pad, r.y - pad, r.w + 2 * pad, r.h + 2 * pad, 1.5, draw.rgba3(ACCENT, 0.9));
            }
        }
        if (t.active and !t.applied) self.drawSnapGuides(snapshot, t.page, t.snap);
        return;
    };
    const f = self.selectionFrame() orelse return;
    const r = f.outline;
    draw.border(snapshot, r.x, r.y, r.w, r.h, 1.5, draw.rgba3(ACCENT, 0.9));
    if (!self.inEditMode()) return;
    // On top of the handles
    defer self.drawDeleteButton(snapshot, r);
    if (!f.hit.annot.annot_type.can(.resize)) return;
    const half = HANDLE_SIZE / 2.0;
    // Stretchable types also get side handles
    const sides: usize = if (f.hit.annot.annot_type.can(.stretch)) 2 else 1;
    for (0..sides) |side| for (0..4) |i| {
        // The top-right corner holds the delete button
        if (side == 0 and i == 1) continue;
        drawHandle(snapshot, if (side == 0) cornerPoint(r, @intCast(i)) else edgePoint(r, @intCast(i)));
    };
    if (f.hit.annot.annot_type.can(.turn)) {
        const k = rotateKnob(r);
        draw.rect(snapshot, k[0] - 0.75, r.y - ROTATE_KNOB_GAP + half, 1.5, ROTATE_KNOB_GAP - half, draw.rgba3(ACCENT, 0.9));
        draw.rect(snapshot, k[0] - half, k[1] - half, HANDLE_SIZE, HANDLE_SIZE, draw.rgba3(ACCENT, 1.0));
    }
}

/// Round delete button with a cross, as in Papers
fn drawDeleteButton(self: *Annotator, snapshot: draw.Snapshot, outline: geometry.ViewRect) void {
    const p = self.deleteButton(outline);
    const d = 2 * DELETE_RADIUS;
    const del: ?SelectionHandle = .delete;
    const hovered = std.meta.eql(self.hover_handle, del);
    // White ring for contrast on dark pages
    draw.roundedRect(snapshot, p[0] - DELETE_RADIUS - 1.5, p[1] - DELETE_RADIUS - 1.5, d + 3, d + 3, DELETE_RADIUS + 1.5, .{ 1, 1, 1, 1 });
    const fill = if (hovered) draw.rgba3(.{ 0.88, 0.11, 0.14 }, 1.0) else draw.rgba3(ACCENT, 1.0);
    draw.roundedRect(snapshot, p[0] - DELETE_RADIUS, p[1] - DELETE_RADIUS, d, d, DELETE_RADIUS, fill);
    const arm = DELETE_RADIUS * 0.4;
    draw.polyline(snapshot, &.{ p[0] - arm, p[1] - arm, p[0] + arm, p[1] + arm }, 1.75, .{ 1, 1, 1, 1 });
    draw.polyline(snapshot, &.{ p[0] - arm, p[1] + arm, p[0] + arm, p[1] - arm }, 1.75, .{ 1, 1, 1, 1 });
}

/// Delete button centre: the outline's top-right corner, clamped to the view
fn deleteButton(self: *Annotator, outline: geometry.ViewRect) [2]f32 {
    const layout = &self.window().layout;
    const margin = DELETE_RADIUS + 2.0;
    const max_x = @max(margin, @as(f32, @floatCast(layout.viewport_width)) - margin);
    const max_y = @max(margin, @as(f32, @floatCast(layout.viewport_height)) - margin);
    return .{
        std.math.clamp(outline.x + outline.w, margin, max_x),
        std.math.clamp(outline.y, margin, max_y),
    };
}

const SelectionFrame = struct { hit: AnnotHit, outline: geometry.ViewRect };

/// Selection and its screen outline, unless it is being typed in
fn selectionFrame(self: *Annotator) ?SelectionFrame {
    const sel = self.selectedAnnot() orelse return null;
    if (self.inline_text.isActive()) return null;
    const r = self.window().screenRect(sel.page_index, sel.annot.rect, 6.0) orelse return null;
    const pad = SELECTION_PAD;
    return .{ .hit = sel, .outline = .{ .x = r.x - pad, .y = r.y - pad, .w = r.w + 2 * pad, .h = r.h + 2 * pad } };
}

/// How far, in points, an arrow key with modifiers `state` moves something: 1 pt, or 1 px
/// with Ctrl or Alt; with Shift 10 times as far
pub fn nudgeStep(w: *Window, state: c.GdkModifierType) f32 {
    const fine = state & (c.GDK_CONTROL_MASK | c.GDK_ALT_MASK) != 0;
    const unit: f32 = if (fine) @floatCast(1.0 / w.layout.pxPerPt()) else 1.0;
    return unit * @as(f32, if (state & c.GDK_SHIFT_MASK != 0) 10.0 else 1.0);
}

/// A square resize handle centred on `p`
pub fn drawHandle(snapshot: draw.Snapshot, p: [2]f32) void {
    const half = HANDLE_SIZE / 2.0;
    draw.rect(snapshot, p[0] - half, p[1] - half, HANDLE_SIZE, HANDLE_SIZE, .{ 1.0, 1.0, 1.0, 1.0 });
    draw.border(snapshot, p[0] - half, p[1] - half, HANDLE_SIZE, HANDLE_SIZE, 1.5, draw.rgba3(ACCENT, 1.0));
}

/// Corner `i` of `r`, clockwise from the top left
pub fn cornerPoint(r: geometry.ViewRect, i: u2) [2]f32 {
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

/// Selection handle at widget point (x, y)
fn handleAt(self: *Annotator, x: f64, y: f64) ?SelectionHandle {
    if (!self.inEditMode()) return null;
    if (self.xform) |t| if (!t.applied) return null;
    const f = self.selectionFrame() orelse return null;
    const px: f32 = @floatCast(x);
    const py: f32 = @floatCast(y);
    // Checked first: it replaces the top-right corner handle
    const del = self.deleteButton(f.outline);
    if (std.math.hypot(px - del[0], py - del[1]) <= DELETE_RADIUS + 2.0) return .delete;
    if (!f.hit.annot.annot_type.can(.resize)) return null;
    const near = struct {
        fn within(p: [2]f32, qx: f32, qy: f32) bool {
            return @abs(p[0] - qx) <= HANDLE_REACH and @abs(p[1] - qy) <= HANDLE_REACH;
        }
    }.within;
    for (0..4) |i| {
        if (near(cornerPoint(f.outline, @intCast(i)), px, py)) return .{ .corner = @intCast(i) };
    }
    if (!f.hit.annot.annot_type.can(.stretch)) return null;
    // Ellipses can't turn: their box stays upright, so turning would only resize
    if (f.hit.annot.annot_type.can(.turn) and near(rotateKnob(f.outline), px, py)) return .rotate;
    for (0..4) |i| {
        if (near(edgePoint(f.outline, @intCast(i)), px, py)) return .{ .edge = @intCast(i) };
    }
    return null;
}

// ---------------- Moving, resizing and turning ----------------

/// Start dragging annotation `hit` from widget point (x, y)
fn beginTransform(self: *Annotator, hit: AnnotHit, kind: std.meta.Tag(Transform.Op), from_side: bool, x: f64, y: f64) void {
    const w = self.window();
    self.dropTransform();
    const page = hit.page_index;
    const pt = w.viewportToPagePt(page, x, y);
    const r = hit.annot.rect;
    self.xform = .{
        .ref = hit.ref(),
        .page = page,
        .annot_type = hit.annot.annot_type,
        .op = switch (kind) {
            .move => .{ .move = .{} },
            .rotate => .{ .rotate = .{} },
            .resize => blk: {
                // Drag the corner nearest the press; the opposite one stays
                const left = @abs(pt.x - r.x0) < @abs(pt.x - r.x1);
                const top = @abs(pt.y - r.y0) < @abs(pt.y - r.y1);
                // A side scales the axis across the nearer edge
                const dx = @min(@abs(pt.x - r.x0), @abs(pt.x - r.x1));
                const dy = @min(@abs(pt.y - r.y0), @abs(pt.y - r.y1));
                break :blk .{ .resize = .{
                    .corner = .{ .x = if (left) r.x0 else r.x1, .y = if (top) r.y0 else r.y1 },
                    .anchor = .{ .x = if (left) r.x1 else r.x0, .y = if (top) r.y1 else r.y0 },
                    .axes = if (!from_side) .both else if (dx < dy) .x else .y,
                } };
            },
        },
        .rect = r,
        .font_size = hit.annot.font_size,
        .start = if (kind == .rotate) .{ .x = @floatCast(x), .y = @floatCast(y) } else pt,
    };
}

/// Past the drag threshold: render the annotation to a texture and hide it from the page
fn activateTransform(self: *Annotator, t: *Transform) void {
    const w = self.window();
    t.active = true;
    const doc = w.doc orelse return;
    const scale: f32 = @floatCast(w.layout.pxPerPt() * w.surface_scale);
    if (doc.renderAnnot(t.ref.page_index, t.ref.obj_num, scale, w.layout.rotation_deg, w.dark_mode)) |pix| {
        t.texture = draw.textureFromRgba(pix.samples, pix.len, pix.width, pix.height, pix.stride, true, &Document.freeSamples);
    }
    doc.setHiddenAnnot(t.ref);
}

/// Snap targets on `page`, skipping `skip`, replies, text markups, non-visual types and
/// empty rectangles
fn snapTargets(self: *Annotator, page: usize, skip: AnnotRef) []const geometry.RectPt {
    const w = self.window();
    self.snap_targets_scratch.clearRetainingCapacity();
    const doc = w.doc orelse return &.{};
    for (doc.getPageAnnots(page)) |a| {
        if (page == skip.page_index and a.obj_num == skip.obj_num) continue;
        if (a.in_reply_to != 0) continue;
        const kind = a.annot_type.kind();
        if (kind == .other or kind == .markup) continue;
        if (a.rect.x1 <= a.rect.x0 or a.rect.y1 <= a.rect.y0) continue;
        self.snap_targets_scratch.append(w.allocator, a.rect) catch break;
    }
    return self.snap_targets_scratch.items;
}

fn snapTolerancePt(self: *Annotator) f32 {
    const px_per_pt = self.window().layout.pxPerPt();
    if (px_per_pt <= 0.0) return 0.0;
    return @floatCast(SNAP_THRESHOLD_PX / px_per_pt);
}

fn drawSnapGuides(self: *Annotator, snapshot: draw.Snapshot, page: usize, snap: geometry.Snap) void {
    const w = self.window();
    if (snap.x) |sx| {
        const line: SelectionRect = .{ .x0 = sx.line, .y0 = sx.from, .x1 = sx.line, .y1 = sx.to };
        if (w.screenRect(page, line, 0.0)) |g| drawGuideRect(snapshot, g);
    }
    if (snap.y) |sy| {
        const line: SelectionRect = .{ .x0 = sy.from, .y0 = sy.line, .x1 = sy.to, .y1 = sy.line };
        if (w.screenRect(page, line, 0.0)) |g| drawGuideRect(snapshot, g);
    }
}

fn scaledRect(r: SelectionRect, anchor: PointPt, sx: f32, sy: f32) SelectionRect {
    return .spanning(
        .{ .x = anchor.x + (r.x0 - anchor.x) * sx, .y = anchor.y + (r.y0 - anchor.y) * sy },
        .{ .x = anchor.x + (r.x1 - anchor.x) * sx, .y = anchor.y + (r.y1 - anchor.y) * sy },
    );
}

fn drawGuideRect(snapshot: draw.Snapshot, g: geometry.ViewRect) void {
    if (g.w < 1.0) {
        draw.rect(snapshot, g.x - 0.5, g.y, 1.0, @max(1.0, g.h), SNAP_GUIDE);
    } else {
        draw.rect(snapshot, g.x, g.y - 0.5, @max(1.0, g.w), 1.0, SNAP_GUIDE);
    }
}

fn updateTransform(self: *Annotator, t: *Transform, x: f64, y: f64, shift: bool, ctrl: bool) void {
    const w = self.window();
    const page = t.ref.page_index;
    switch (t.op) {
        .move => |*m| {
            // Page under the pointer; between pages, keep the last
            if (w.hitTestViewport(x, y)) |hit| t.page = hit.page_index;
            // Keep the grabbed point under the pointer, within the page
            const pt = w.viewportToPagePt(t.page, x, y);
            const page_size = w.layout.page_sizes_pt[t.page];
            const raw = t.rect.offset(pt.x - t.start.x, pt.y - t.start.y);
            const snap: geometry.Snap = if (ctrl) .{} else geometry.snapRect(
                raw,
                self.snapTargets(t.page, t.ref),
                page_size,
                self.snapTolerancePt(),
                .all,
            );
            const snapped = raw.offset(
                if (snap.x) |sx| sx.delta else 0.0,
                if (snap.y) |sy| sy.delta else 0.0,
            );
            const moved = snapped.shiftedOnto(page_size);
            t.snap = .{
                .x = if (@abs(moved.x0 - snapped.x0) < 1e-3) snap.x else null,
                .y = if (@abs(moved.y0 - snapped.y0) < 1e-3) snap.y else null,
            };
            m.dx = moved.x0 - t.rect.x0;
            m.dy = moved.y0 - t.rect.y0;
        },
        .resize => |*s| {
            const pt = w.viewportToPagePt(page, x, y);
            const a = s.anchor;
            const width = s.corner.x - a.x;
            const height = s.corner.y - a.y;
            if (width == 0.0 or height == 0.0) return;
            // Never flip, nor shrink below a few points
            const min_sx = 4.0 / @abs(width);
            const min_sy = 4.0 / @abs(height);
            var sx = @max((pt.x - a.x) / width, min_sx);
            var sy = @max((pt.y - a.y) / height, min_sy);
            const locked = s.axes == .both and (t.annot_type == .free_text or !shift);
            // Text scales its font; others keep proportions unless Shift is held, the
            // corner following the pointer projected onto the diagonal, so it shrinks
            // as readily as it grows
            switch (s.axes) {
                .x => sy = 1.0,
                .y => sx = 1.0,
                .both => if (locked) {
                    const along = ((pt.x - a.x) * width + (pt.y - a.y) * height) / (width * width + height * height);
                    sx = @max(along, min_sx, min_sy);
                    sy = sx;
                },
            }
            if (t.annot_type == .free_text and t.font_size > 0.0) {
                const size = std.math.clamp(@round(t.font_size * sx * 2.0) / 2.0, MIN_FONT_PT, MAX_FONT_PT);
                sx = size / t.font_size;
                sy = sx;
                t.snap = .{};
            } else if (!ctrl) {
                const targets = self.snapTargets(page, t.ref);
                const page_size = w.layout.page_sizes_pt[page];
                const cur = scaledRect(t.rect, a, sx, sy);
                const drag_x = s.axes == .both or s.axes == .x;
                const drag_y = s.axes == .both or s.axes == .y;
                const edges: geometry.SnapEdges = .{
                    .left = drag_x and width < 0.0,
                    .right = drag_x and width > 0.0,
                    .top = drag_y and height < 0.0,
                    .bottom = drag_y and height > 0.0,
                };
                var snap = geometry.snapRect(cur, targets, page_size, self.snapTolerancePt(), edges);
                if (locked) {
                    const min_s = @max(min_sx, min_sy);
                    const pick_x = if (snap.x) |gx|
                        (if (snap.y) |gy| @abs(gx.delta) <= @abs(gy.delta) else true)
                    else
                        false;
                    const picked: ?struct { scale: f32, edge: geometry.SnapEdges } = if (pick_x)
                        .{ .scale = sx + snap.x.?.delta / width, .edge = .{ .left = edges.left, .right = edges.right } }
                    else if (snap.y) |gy|
                        .{ .scale = sy + gy.delta / height, .edge = .{ .top = edges.top, .bottom = edges.bottom } }
                    else
                        null;
                    if (picked) |p| if (p.scale >= min_s) {
                        sx = p.scale;
                        sy = p.scale;
                        snap = geometry.snapRect(scaledRect(t.rect, a, sx, sy), targets, page_size, 1e-2, p.edge);
                    } else {
                        snap = .{};
                    };
                } else {
                    if (snap.x) |gx| {
                        const cand = sx + gx.delta / width;
                        if (cand >= min_sx) sx = cand else snap.x = null;
                    }
                    if (snap.y) |gy| {
                        const cand = sy + gy.delta / height;
                        if (cand >= min_sy) sy = cand else snap.y = null;
                    }
                }
                t.snap = snap;
            } else {
                t.snap = .{};
            }
            s.sx = sx;
            s.sy = sy;
        },
        .rotate => |*o| {
            t.snap = .{};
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
            o.angle = angle;
        },
    }
    Canvas.queueDraw(w.canvas);
}

/// Apply the dragged change as one undo step
fn applyTransform(self: *Annotator, t: *Transform) void {
    const w = self.window();
    t.applied = true;
    t.snap = .{};
    const doc = w.doc orelse return;
    doc.setHiddenAnnot(null);
    const page = t.ref.page_index;
    if (t.op == .move and t.page != page) return self.moveToPage(t);
    const r = t.rect;
    const m: Matrix, const border_scale: f32 = switch (t.op) {
        .move => |o| blk: {
            if (@abs(o.dx) < 0.5 and @abs(o.dy) < 0.5) return;
            break :blk .{ mupdf.translate(o.dx, o.dy), 1.0 };
        },
        .resize => |o| blk: {
            if (@abs(o.sx - 1.0) <= 0.001 and @abs(o.sy - 1.0) <= 0.001) return;
            if (t.annot_type == .free_text) {
                // Text resizes through its font size, from its new top-left
                const hit = self.findAnnot(t.ref) orelse return w.invalidateAndRerenderPage(page);
                const now = t.currentRect();
                return self.restyleFreeTextAt(hit, fontOf(hit.annot), t.font_size * o.sx, hit.annot.color, .{ .x = now.x0, .y = now.y0 }, false);
            }
            break :blk .{ mupdf.scaleAbout(o.sx, o.sy, o.anchor.x, o.anchor.y), @sqrt(o.sx * o.sy) };
        },
        .rotate => |o| blk: {
            if (@abs(o.angle) <= 0.001) return;
            break :blk .{ mupdf.rotateAbout(std.math.radiansToDegrees(o.angle), (r.x0 + r.x1) / 2.0, (r.y0 + r.y1) / 2.0), 1.0 };
        },
    };
    doc.transformAnnot(page, t.ref.obj_num, m, border_scale, false) catch {
        w.showDocError(tr("Couldn't change the annotation"));
        return w.invalidateAndRerenderPage(page);
    };
}

fn moveToPage(self: *Annotator, t: *Transform) void {
    const w = self.window();
    const doc = w.doc orelse return;
    const from = t.ref.page_index;
    const was_selected = if (self.selected) |s| s.eql(t.ref) else false;
    const moved = doc.moveAnnotToPage(from, t.ref.obj_num, t.page, mupdf.translate(t.op.move.dx, t.op.move.dy)) catch {
        w.showDocError(tr("Couldn't move the annotation"));
        return w.invalidateAndRerenderPage(from);
    };
    const ref: AnnotRef = .{ .page_index = t.page, .obj_num = moved };
    // The move dropped the selection; it has a new ref
    if (was_selected) self.selected = ref;
    // A radio button keeps its group, which new buttons still join
    if (self.radio_join) |j| if (j.eql(t.ref)) {
        self.radio_join = ref;
    };
    // Texture stays until the new page renders
    t.ref = ref;
    self.syncBar();
}

fn dropTransform(self: *Annotator) void {
    const t = self.xform orelse return;
    self.xform = null;
    if (t.texture) |tex| draw.unref(tex);
    if (t.active and !t.applied) {
        const w = self.window();
        if (w.doc) |doc| doc.setHiddenAnnot(null);
    }
}

// ---------------- Drawings ----------------

/// Add the drawing in progress as one Ink annotation
fn commitInk(self: *Annotator) void {
    const w = self.window();
    const page = self.ink.page orelse return;
    defer self.ink.clear();
    const doc = w.doc orelse return;
    if (!self.ink.hasStrokes()) return;

    const obj = doc.addInk(page, self.ink.strokes.items, self.ink.points.items, self.ink_stroke_width, self.colors.get(.ink), 1.0) catch {
        return w.showDocError(tr("Couldn't add the drawing"));
    };
    self.keepAdded(.{ .page_index = page, .obj_num = obj });
}

// ---------------- Text typed on the page ----------------

/// Restyle the text being typed; for new text, also the Text tool's style
fn restyleInlineText(self: *Annotator, font: Document.FreeTextFont, font_size: f32, color: [3]f32) void {
    var display = color;
    if (self.window().dark_mode) display = dark.color(color);
    self.inline_text.setStyle(font, font_size, color, display);
    self.updateUndoRedoState();
    if (self.inline_text.target.obj_num == 0) {
        self.freetext_font = font;
        self.freetext_font_size = font_size;
        self.colors.set(.freetext, color);
    }
}

/// Type new text at `target`, or edit FreeText `target.obj_num`, hidden meanwhile so its
/// text doesn't show twice
fn beginInlineText(self: *Annotator, target: InlineText.Target, initial_text: []const u8, runs: []const InlineText.Run) void {
    const w = self.window();
    // May point into the annotation cache, which the steps below invalidate
    const text = w.allocator.dupe(u8, initial_text) catch return;
    defer w.allocator.free(text);
    self.finishInlineText();
    self.selected = null;
    const doc = w.doc orelse return;
    if (target.obj_num != 0) {
        doc.setHiddenAnnot(.{ .page_index = target.page_index, .obj_num = target.obj_num });
    }
    self.finishField();
    // Colour as the page will draw it
    var rgb = target.color;
    if (w.dark_mode) rgb = dark.color(target.color);
    self.inline_text.begin(w.canvas, target, text, runs, rgb, w.dark_mode, &onPlaceInlineText, &onInlineTextDone, &onInlineTextLook, self);
    if (self.inline_text.isRich()) {
        self.inline_text.doc_families = self.doc_families.list;
        // The installed ones as read so far, and again once they are
        fonts.readInstalledFamilies(w.io, onInstalledFamilies);
        w.annot_bar.setFamilies(self.doc_families.list, fonts.installed);
    }
    self.syncBar();
    self.updateUndoRedoState();
}

/// List the installed families, now read, in the font choice of page text being retyped
fn onInstalledFamilies() void {
    Window.forEachWindowCtx({}, struct {
        fn call(_: void, w: *Window, _: void) void {
            const self = &w.annotator;
            if (self.inline_text.isRich()) w.annot_bar.setFamilies(self.doc_families.list, fonts.installed);
        }
    }.call, {});
}

/// Retype the paragraph, or lone line, of page text at (x, y), shown in its own fonts,
/// sizes and colour while typing where they can be; false if there is none
fn beginLineEdit(self: *Annotator, x: f64, y: f64) bool {
    const w = self.window();
    const doc = w.doc orelse return false;
    const hit = w.hitTestViewport(x, y) orelse return false;
    const line = doc.paragraphAt(w.allocator, hit.page_index, hit.x_pt, hit.y_pt) orelse return false;
    defer line.deinit(w.allocator);
    const size = std.math.clamp(@round(line.size * 2.0) / 2.0, MIN_FONT_PT, MAX_FONT_PT);
    // Its fonts, and the document's, as the editor can show them
    if (!line.recognized) self.readDocFamilies(doc);
    const line_fonts = (if (line.recognized) null else doc.lineFonts(w.allocator, hit.page_index, line)) orelse &.{};
    defer Document.LineFont.deinitAll(line_fonts, w.allocator);
    var runs: std.ArrayList(InlineText.Run) = .empty;
    defer {
        for (runs.items) |r| w.allocator.free(r.families);
        runs.deinit(w.allocator);
    }
    for (line_fonts) |f| {
        // In its family of the document's fonts, which Pango picks its face of
        const doc_family = fonts.docFamilyOf(self.doc_families.list, f.id);
        const families = (if (doc_family) |i| w.allocator.dupeSentinel(u8, self.doc_families.list[i].families, 0) catch null else runFamilies(doc, w, f)) orelse break;
        runs.append(w.allocator, .{
            .start = f.start,
            .families = families,
            .family_name = f.family_name,
            .doc_font = if (doc_family != null) f.id else 0,
            .family = f.family,
            .bold = f.bold,
            .italic = f.italic,
            .small_caps = f.small_caps,
            .scale = f.scale,
            .size = f.size,
            .color = f.color,
            .underline = f.underline,
            .strikethrough = f.strikethrough,
            .highlight = f.highlight,
        }) catch {
            w.allocator.free(families);
            break;
        };
    }
    self.beginInlineText(.{
        .page_index = hit.page_index,
        // A paragraph's editor spans its width, its first line indented as it is
        .x_pt = if (line.wrap) |wrap| wrap.left else line.origin.x,
        // Align the editor's first baseline with the line's
        .y_pt = line.origin.y - size * InlineText.BASELINE_EM,
        .font = line.family,
        .font_size = size,
        .color = line.color,
        .replaces = .{ .bbox = line.rect, .band = line.band(), .origin = line.origin, .size = line.size, .shown_size = size, .family = line.family, .color = line.color, .wrap = line.wrap, .recognized = line.recognized, .spacing = line.spacing() },
    }, line.text, runs.items);
    Canvas.queueDraw(w.canvas);
    return true;
}

/// The document's font families, read again only once its content changed
fn readDocFamilies(self: *Annotator, doc: *Document) void {
    if (self.doc_families_of) |of| if (of.doc == doc and of.changes == doc.content_changes) return;
    const w = self.window();
    self.doc_families.deinit(w.allocator);
    self.doc_families = fonts.documentFamilies(w.allocator, w.io, doc);
    self.doc_families_of = .{ .doc = doc, .changes = doc.content_changes };
}

/// The families to show run `f` in, outside the document's families: its document font's
/// program if it has one, else its own
fn runFamilies(doc: *Document, w: *Window, f: Document.LineFont) ?[:0]u8 {
    var run = f;
    const file = if (f.id != 0) doc.documentFontFile(w.allocator, f.id) else null;
    defer if (file) |bytes| w.allocator.free(bytes);
    if (file) |bytes| run.file = bytes;
    return fonts.editorFamilies(w.allocator, w.io, run);
}

fn onInlineTextLook(userdata: ?*anyopaque) void {
    const self = cast(*Annotator, userdata orelse return);
    self.syncBar();
    self.updateUndoRedoState();
    self.window().syncSave();
}

/// Cover the page line being retyped, so only the editor's text shows
fn drawReplacedLine(self: *Annotator, snapshot: draw.Snapshot, page_index: usize, rx: f32, ry: f32) void {
    if (!self.inline_text.isActive()) return;
    const t = self.inline_text.target;
    const r = t.replaces orelse return;
    if (t.page_index != page_index) return;
    const w = self.window();
    const paper: [3]f32 = if (w.dark_mode) dark.color(.{ 1.0, 1.0, 1.0 }) else .{ 1.0, 1.0, 1.0 };
    const s = w.layout.pageRectToScreen(page_index, rx, ry, .{
        .x0 = r.bbox.x0 - 1.0,
        .y0 = r.bbox.y0 - 1.0,
        .x1 = r.bbox.x1 + 1.0,
        .y1 = r.bbox.y1 + 1.0,
    }, 0.0);
    draw.rect(snapshot, s.x, s.y, s.w, s.h, draw.rgba3(paper, 1.0));
}

fn onPlaceInlineText(userdata: ?*anyopaque, _: *c.GtkWidget) void {
    const self: *Annotator = cast(*Annotator, userdata orelse return);
    const w = self.window();
    const t = self.inline_text.target;
    if (t.page_index >= w.layout.pageCount()) return self.inline_text.hide();
    const scroll = w.scrollPos();
    const page = w.layout.page_rects[t.page_index];
    const v = w.layout.pagePtToViewPt(t.page_index, t.x_pt, t.y_pt);
    const px_per_pt = w.layout.pxPerPt();
    self.inline_text.allocate(
        page.x - scroll.x + @as(f64, v.x) * px_per_pt,
        page.y - scroll.y + @as(f64, v.y) * px_per_pt,
        @as(f64, t.font_size) * px_per_pt,
        w.layout.rotation_deg,
    );
}

/// Esc or Ctrl+Enter: commit and select the text, whatever the tool
fn onInlineTextDone(userdata: ?*anyopaque) void {
    const self: *Annotator = cast(*Annotator, userdata orelse return);
    if (self.askWholeFont(.finish)) return;
    self.select(self.commitInlineText());
}

pub fn finishInlineText(self: *Annotator) void {
    if (self.commitInlineText()) |ref| self.keepAdded(ref);
}

/// Add, update or (when emptied) delete the FreeText annotation; returns it if it remains
fn commitInlineText(self: *Annotator) ?AnnotRef {
    const w = self.window();
    // Any question about it is moot: it's committed as is
    self.whole_font_then = null;
    const done = self.inline_text.finish(w.allocator) orelse return null;
    defer done.deinit(w.allocator);
    // Off again if the change came to nothing
    defer w.syncSave();
    defer self.updateUndoRedoState();
    defer self.syncBar();
    const t = done.target;
    if (t.replaces != null) {
        self.commitLineEdit(done);
        return null;
    }
    const doc = w.doc orelse return null;
    const editing = t.obj_num != 0;
    if (editing) doc.setHiddenAnnot(null);
    if (t.page_index >= w.layout.page_sizes_pt.len) return null;
    var ref: AnnotRef = .{ .page_index = t.page_index, .obj_num = t.obj_num };

    if (editing and !done.modified) return ref;
    if (done.isBlank()) {
        if (!editing) return null;
        doc.deleteAnnot(t.page_index, t.obj_num, false) catch {
            w.showDocError(tr("Couldn't delete the text"));
            w.invalidateAndRerenderPage(t.page_index);
            return ref;
        };
        return null;
    }

    // Where it was typed, even if off the page
    const rect = done.annotRect();
    const result = if (editing)
        doc.updateFreeText(t.page_index, t.obj_num, rect, done.text, t.font, t.font_size, t.color, false)
    else if (doc.addFreeText(t.page_index, rect, done.text, t.font, t.font_size, t.color)) |obj_num| {
        ref.obj_num = obj_num;
    } else |e| e;
    _ = result catch {
        w.showDocError(tr("Couldn't save the text"));
        w.invalidateAndRerenderPage(t.page_index);
        return if (editing) ref else null;
    };
    return ref;
}

/// Replace the retyped line's text in the page, or remove it when emptied; no-op if
/// unchanged. Leaves nothing selected, as the line is page text again.
fn commitLineEdit(self: *Annotator, done: InlineText.Committed) void {
    const w = self.window();
    Canvas.queueDraw(w.canvas);
    if (!done.modified) return;
    const doc = w.doc orelse return;
    const fit = doc.replaceText(done.target.page_index, done.target.replaces.?.band, done.retype()) catch {
        w.showDocError(tr("Couldn't edit the text"));
        return;
    };
    if (fit == .overflows) w.showToast(tr("The text no longer fits on the page"));
}

/// What a commit the user asked for goes on to do once the text is in
pub const AfterWholeFont = union(enum) {
    finish,
    tool: Tool,
    save,
    save_as,
};

/// If the line being retyped would add an installed font to the document whole, ask
/// first, the editor kept open: Add Font commits it and goes on with `then`, Cancel goes
/// back to the editor to pick another font. True while asking, when the caller stops.
/// Commits that can't wait don't ask, and add the font.
pub fn askWholeFont(self: *Annotator, then: AfterWholeFont) bool {
    if (self.whole_font_then != null) return true;
    if (!self.inline_text.isActive() or self.inline_text.target.replaces == null) return false;
    const w = self.window();
    const doc = w.doc orelse return false;
    const done = self.inline_text.peek(w.allocator) orelse return false;
    defer done.deinit(w.allocator);
    if (!done.modified) return false;
    const font = (doc.retypeWholeFont(done.retype()) catch null) orelse return false;
    const size = c.g_format_size(font.bytes);
    defer c.g_free(size);
    var body_buf: [512]u8 = undefined;
    // Translators: %.*s is a font's family, %s a size such as "15.2 MB"
    const body = i18n.print(&body_buf, tr("“%.*s” can't be reduced to the letters used, so the whole font is added to the document, about %s."), .{ @as(c_int, @intCast(@min(font.family.len, 256))), font.family.ptr, size });
    self.whole_font_then = then;
    dialogs.confirm(cast(*c.GtkWidget, w.window), tr("Add Whole Font?"), body.ptr, tr("_Add Font"), Annotator, self, onAddWholeFont, onKeepEditing);
    return true;
}

fn onAddWholeFont(self: *Annotator) void {
    const then = self.whole_font_then orelse return;
    self.whole_font_then = null;
    if (!self.inline_text.isActive()) return;
    // Committed first, so what follows doesn't ask again
    self.select(self.commitInlineText());
    const w = self.window();
    switch (then) {
        .finish => {},
        .tool => |tool| self.setTool(tool),
        .save => w.tab.session.save(),
        .save_as => w.tab.session.saveAs(),
    }
}

/// Back to the editor, its text, styles, selection and history as they were
fn onKeepEditing(self: *Annotator) void {
    if (self.whole_font_then == null) return;
    self.whole_font_then = null;
    self.inline_text.grabFocus();
}

/// Edit `ref`'s text: in place for FreeText, in a popover for a note
pub fn editAnnot(self: *Annotator, ref: AnnotRef) void {
    const hit = self.findAnnot(ref) orelse return;
    switch (hit.annot.annot_type) {
        .free_text => self.beginFreeTextEdit(ref.page_index, hit.annot),
        .note, .caret => self.showComments(ref, false, false),
        .widget => FieldProperties.show(self.window(), ref),
        else => {},
    }
}

fn beginFreeTextEdit(self: *Annotator, page_index: usize, a: PageAnnot) void {
    self.beginInlineText(.{
        .page_index = page_index,
        .x_pt = a.rect.x0,
        .y_pt = a.rect.y0,
        .font = fontOf(a),
        .font_size = a.font_size,
        .color = a.color,
        .obj_num = a.obj_num,
    }, if (a.contents) |s| s else "", &.{});
}

// ---------------- Form fields ----------------

/// Whether form field `a` can be filled in or toggled
pub fn isFillable(a: PageAnnot) bool {
    if (a.annot_type != .widget or a.is_readonly) return false;
    return switch (a.widget_type) {
        .text, .choice, .checkbox, .radiobutton => true,
        else => false,
    };
}

/// Whether a click on form field `a` fills it in, toggles it or signs it
pub fn isActionable(a: PageAnnot) bool {
    return isFillable(a) or isSignable(a);
}

/// Whether `a` is a signature field that a click signs: not signed yet, and this build
/// signs with certificates
pub fn isSignable(a: PageAnnot) bool {
    return signing.available and a.annot_type == .widget and a.widget_type == .signature and !a.is_readonly;
}

/// Fill in a text field, choose in a choice field, or focus a checkbox or radio button
fn beginFieldEdit(self: *Annotator, page_index: usize, field: PageAnnot) void {
    const w = self.window();
    const doc = w.doc orelse return;
    const options: []Document.ChoiceOption = if (field.widget_type == .choice)
        doc.choiceOptions(w.allocator, page_index, field.obj_num) catch return w.showDocError(tr("Couldn't read the field"))
    else
        &.{};
    // Points into the annotation cache, which finishing may invalidate
    const text = w.allocator.dupe(u8, if (field.contents) |s| s else "") catch {
        if (field.widget_type == .choice) Document.freeChoiceOptions(w.allocator, options);
        return;
    };
    defer w.allocator.free(text);
    self.finishPending();
    self.selected = null;
    const kind: FieldEditor.Kind = switch (field.widget_type) {
        .text => .text,
        .choice => .choice,
        else => .toggle,
    };
    self.field_editor.begin(w.allocator, w.canvas, .{
        .page_index = page_index,
        .obj_num = field.obj_num,
        .kind = kind,
        .font_pt = field.font_size,
    }, text, options, w.dark_mode, &onPlaceField, &onFieldAction, self);
    Canvas.queueDraw(w.canvas);
}

fn onPlaceField(userdata: ?*anyopaque, _: *c.GtkWidget) void {
    const self: *Annotator = cast(*Annotator, userdata orelse return);
    const f = self.field_editor.field;
    const doc = self.window().doc orelse return self.field_editor.hide();
    const annot = doc.findAnnot(.{ .page_index = f.page_index, .obj_num = f.obj_num }) orelse return self.field_editor.hide();
    const r = self.window().screenRect(f.page_index, annot.rect, 0.0) orelse return self.field_editor.hide();
    const h_pt = annot.rect.y1 - annot.rect.y0;
    self.field_editor.allocate(r, if (h_pt > 0) r.h / h_pt else 1.0);
}

fn onFieldAction(userdata: ?*anyopaque, action: FieldEditor.Action) void {
    const self: *Annotator = cast(*Annotator, userdata orelse return);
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
            doc.toggleWidget(f.page_index, f.obj_num) catch {
                return w.showDocError(tr("Couldn't change the field"));
            };
        },
    }
}

/// Next (or previous) fillable field in tab order (page, then annotation order); wraps around
fn adjacentField(self: *Annotator, page_index: usize, obj_num: i32, forward: bool) ?struct { page_index: usize, annot: PageAnnot } {
    const doc = self.window().doc orelse return null;
    const count = doc.pageCount();
    if (count == 0) return null;
    var page = page_index;
    // Index of the current field on its page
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

/// Scroll field `annot` into view, unless already visible
fn revealField(self: *Annotator, page_index: usize, annot: PageAnnot) void {
    const w = self.window();
    if (w.screenRect(page_index, annot.rect, 0.0)) |r| {
        const vp = Canvas.getViewport(w.canvas);
        if (r.y >= 0 and r.y + r.h <= @as(f32, @floatFromInt(vp.h)) and r.x >= 0 and r.x + r.w <= @as(f32, @floatFromInt(vp.w))) return;
    }
    // Room above for its label
    w.showPageAt(page_index, @max(0.0, annot.rect.y0 - 48.0));
}

/// Whether field `ref` is open in the field editor
fn isEditingField(self: *const Annotator, ref: AnnotRef) bool {
    // The field is undefined while the editor is closed
    if (!self.field_editor.isActive()) return false;
    const f = self.field_editor.field;
    return f.page_index == ref.page_index and f.obj_num == ref.obj_num;
}

/// Whether (x, y) is on the field editor, or on the field it covers: the editor is
/// laid out on the next frame, after the press that opened it
pub fn onFieldEditor(self: *Annotator, x: f64, y: f64) bool {
    if (self.field_editor.contains(x, y)) return true;
    if (!self.field_editor.isActive()) return false;
    const hit = self.annotAtViewport(x, y, true) orelse return false;
    return self.isEditingField(hit.ref());
}

/// Commit the text typed in the field, if any
fn finishField(self: *Annotator) void {
    const w = self.window();
    const done = self.field_editor.finish(w.allocator) orelse return;
    defer w.allocator.free(done.text);
    if (!done.modified) return;
    const doc = w.doc orelse return;
    doc.setTextWidgetValue(done.field.page_index, done.field.obj_num, done.text) catch {
        return w.showDocError(tr("Couldn't change the field"));
    };
}

test {
    _ = Ink;
    _ = InlineText;
    _ = @import("Annotator/InlineText/history.zig");
}
