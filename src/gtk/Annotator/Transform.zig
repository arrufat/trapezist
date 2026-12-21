//! Selection frame, handles, move/resize/rotate transforms, snapping, and annotation clipboard.
const Transform = @This();

const std = @import("std");
const c = @import("c");
const core = @import("core");
const Document = core.Document;
const mupdf = core.mupdf;
const AnnotType = Document.AnnotType;
const AnnotRef = Document.AnnotRef;
const Matrix = Document.Matrix;
const SelectionRect = Document.SelectionRect;
const geometry = core.geometry;
const PointPt = geometry.PointPt;
const Annotator = @import("../Annotator.zig");
const Window = @import("../Window.zig");
const Canvas = @import("../Canvas.zig");
const draw = @import("../draw.zig");
const ui = @import("../ui.zig");
const cast = ui.cast;
const i18n = @import("../i18n.zig");
const tr = i18n.tr;

/// Corners clockwise from top-left, side midpoints clockwise from top, rotation knob, and delete button.
pub const SelectionHandle = union(enum) { corner: u2, edge: u2, rotate, delete };

pub const HANDLE_SIZE = 7.0;
pub const HANDLE_REACH = 7.0;
const ROTATE_KNOB_GAP = 22.0;
const SELECTION_PAD = 3.0;
const DELETE_RADIUS = 9.0;
const SNAP_THRESHOLD_PX: f64 = 6.0;
const ACCENT = draw.accent;
const SNAP_GUIDE: draw.Color = .{ 0.93, 0.15, 0.55, 0.9 };
const CLIP_MIME = "application/x-trapezist-annotation";

/// Active move/resize/rotate drag state; holds rendered texture until the page re-renders.
pub const State = struct {
    ref: AnnotRef,
    page: usize,
    annot_type: AnnotType,
    op: Op,
    rect: SelectionRect,
    font_size: f32,
    /// Pointer start: PDF points for move/resize, widget pixels for rotate.
    start: PointPt,
    active: bool = false,
    applied: bool = false,
    texture: ?draw.Texture = null,
    snap: geometry.Snap = .{},

    pub const Op = union(enum) {
        move: struct { dx: f32 = 0.0, dy: f32 = 0.0 },
        resize: struct {
            anchor: PointPt,
            corner: PointPt,
            axes: enum { both, x, y } = .both,
            sx: f32 = 1.0,
            sy: f32 = 1.0,
        },
        rotate: struct { angle: f32 = 0.0 },
    };

    pub fn currentRect(t: State) SelectionRect {
        return switch (t.op) {
            .move => |m| t.rect.offset(m.dx, m.dy),
            .resize => |s| scaledRect(t.rect, s.anchor, s.sx, s.sy),
            .rotate => t.rect,
        };
    }
};

const SelectionFrame = struct { hit: Annotator.AnnotHit, outline: geometry.ViewRect };

/// Screen-space nudge step in PDF points (1 pt, or 1 px with Ctrl/Alt; 10x with Shift).
pub fn nudgeStep(w: *Window, state: c.GdkModifierType) f32 {
    const fine = state & (c.GDK_CONTROL_MASK | c.GDK_ALT_MASK) != 0;
    const unit: f32 = if (fine) @floatCast(1.0 / w.layout.pxPerPt()) else 1.0;
    return unit * @as(f32, if (state & c.GDK_SHIFT_MASK != 0) 10.0 else 1.0);
}

/// Draw a square resize handle centered on `p`.
pub fn drawHandle(snapshot: draw.Snapshot, p: [2]f32) void {
    const half = HANDLE_SIZE / 2.0;
    draw.rect(snapshot, p[0] - half, p[1] - half, HANDLE_SIZE, HANDLE_SIZE, .{ 1.0, 1.0, 1.0, 1.0 });
    draw.border(snapshot, p[0] - half, p[1] - half, HANDLE_SIZE, HANDLE_SIZE, 1.5, draw.rgba3(ACCENT, 1.0));
}

/// Corner `i` of `r`, clockwise from top-left.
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

fn scaledRect(r: SelectionRect, anchor: PointPt, sx: f32, sy: f32) SelectionRect {
    return .spanning(
        .{ .x = anchor.x + (r.x0 - anchor.x) * sx, .y = anchor.y + (r.y0 - anchor.y) * sy },
        .{ .x = anchor.x + (r.x1 - anchor.x) * sx, .y = anchor.y + (r.y1 - anchor.y) * sy },
    );
}

fn selectionFrame(self: *Annotator) ?SelectionFrame {
    const sel = self.selectedAnnot() orelse return null;
    if (self.inline_text.isActive()) return null;
    const r = self.window().screenRect(sel.page_index, sel.annot.rect, 6.0) orelse return null;
    const pad = SELECTION_PAD;
    return .{ .hit = sel, .outline = .{ .x = r.x - pad, .y = r.y - pad, .w = r.w + 2 * pad, .h = r.h + 2 * pad } };
}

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

fn drawDeleteButton(self: *Annotator, snapshot: draw.Snapshot, outline: geometry.ViewRect) void {
    const p = deleteButton(self, outline);
    const d = 2 * DELETE_RADIUS;
    const del: ?SelectionHandle = .delete;
    const hovered = std.meta.eql(self.hover_handle, del);
    draw.roundedRect(snapshot, p[0] - DELETE_RADIUS - 1.5, p[1] - DELETE_RADIUS - 1.5, d + 3, d + 3, DELETE_RADIUS + 1.5, .{ 1, 1, 1, 1 });
    const fill = if (hovered) draw.rgba3(.{ 0.88, 0.11, 0.14 }, 1.0) else draw.rgba3(ACCENT, 1.0);
    draw.roundedRect(snapshot, p[0] - DELETE_RADIUS, p[1] - DELETE_RADIUS, d, d, DELETE_RADIUS, fill);
    const arm = DELETE_RADIUS * 0.4;
    draw.polyline(snapshot, &.{ p[0] - arm, p[1] - arm, p[0] + arm, p[1] + arm }, 1.75, .{ 1, 1, 1, 1 });
    draw.polyline(snapshot, &.{ p[0] - arm, p[1] + arm, p[0] + arm, p[1] - arm }, 1.75, .{ 1, 1, 1, 1 });
}

/// Hit-test selection handles at widget coordinates `(x, y)`.
pub fn handleAt(self: *Annotator, x: f64, y: f64) ?SelectionHandle {
    if (!self.inEditMode()) return null;
    if (self.xform) |t| if (!t.applied) return null;
    const f = selectionFrame(self) orelse return null;
    const px: f32 = @floatCast(x);
    const py: f32 = @floatCast(y);
    const del = deleteButton(self, f.outline);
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
    if (f.hit.annot.annot_type.can(.turn) and near(rotateKnob(f.outline), px, py)) return .rotate;
    for (0..4) |i| {
        if (near(edgePoint(f.outline, @intCast(i)), px, py)) return .{ .edge = @intCast(i) };
    }
    return null;
}

/// Draw selection outline, handles, active transform preview, snap guides, and signature placement.
pub fn drawSelection(self: *Annotator, snapshot: draw.Snapshot) void {
    const w = self.window();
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
        if (t.active and !t.applied) drawSnapGuides(self, snapshot, t.page, t.snap);
        return;
    };
    const f = selectionFrame(self) orelse return;
    const r = f.outline;
    draw.border(snapshot, r.x, r.y, r.w, r.h, 1.5, draw.rgba3(ACCENT, 0.9));
    if (!self.inEditMode()) return;
    defer drawDeleteButton(self, snapshot, r);
    if (!f.hit.annot.annot_type.can(.resize)) return;
    const half = HANDLE_SIZE / 2.0;
    const sides: usize = if (f.hit.annot.annot_type.can(.stretch)) 2 else 1;
    for (0..sides) |side| for (0..4) |i| {
        if (side == 0 and i == 1) continue;
        drawHandle(snapshot, if (side == 0) cornerPoint(r, @intCast(i)) else edgePoint(r, @intCast(i)));
    };
    if (f.hit.annot.annot_type.can(.turn)) {
        const k = rotateKnob(r);
        draw.rect(snapshot, k[0] - 0.75, r.y - ROTATE_KNOB_GAP + half, 1.5, ROTATE_KNOB_GAP - half, draw.rgba3(ACCENT, 0.9));
        draw.rect(snapshot, k[0] - half, k[1] - half, HANDLE_SIZE, HANDLE_SIZE, draw.rgba3(ACCENT, 1.0));
    }
}

/// Nudge the selected annotation by screen-aligned `(dx_view, dy_view)` PDF points, clamped to its page.
pub fn nudgeSelected(self: *Annotator, dx_view: f32, dy_view: f32) void {
    const w = self.window();
    const sel = self.selectedAnnot() orelse return;
    const page = sel.page_index;
    if (page >= w.layout.page_sizes_pt.len) return;
    const o = w.layout.viewPtToPagePt(page, 0.0, 0.0);
    const d = w.layout.viewPtToPagePt(page, dx_view, dy_view);
    const r = sel.annot.rect;
    const size = w.layout.page_sizes_pt[page];
    const dx = std.math.clamp(d.x - o.x, @min(0.0, -r.x0), @max(0.0, size.width - r.x1));
    const dy = std.math.clamp(d.y - o.y, @min(0.0, -r.y0), @max(0.0, size.height - r.y1));
    if (dx == 0.0 and dy == 0.0) return;
    _ = self.editSelected(.move, sel.ref(), Document.transformAnnot, .{ mupdf.translate(dx, dy), 1.0 }, tr("Couldn't move the annotation"));
}

pub fn begin(self: *Annotator, hit: Annotator.AnnotHit, kind: std.meta.Tag(State.Op), from_side: bool, x: f64, y: f64) void {
    const w = self.window();
    drop(self);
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
                const left = @abs(pt.x - r.x0) < @abs(pt.x - r.x1);
                const top = @abs(pt.y - r.y0) < @abs(pt.y - r.y1);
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

pub fn activate(self: *Annotator, t: *State) void {
    const w = self.window();
    t.active = true;
    const doc = w.doc orelse return;
    const scale: f32 = @floatCast(w.layout.pxPerPt() * w.surface_scale);
    if (doc.renderAnnot(t.ref.page_index, t.ref.obj_num, scale, w.layout.rotation_deg, w.dark_mode)) |pix| {
        t.texture = draw.textureFromRgba(pix.samples, pix.len, pix.width, pix.height, pix.stride, true, &Document.freeSamples);
    }
    doc.setHiddenAnnot(t.ref);
}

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

fn drawGuideRect(snapshot: draw.Snapshot, g: geometry.ViewRect) void {
    if (g.w < 1.0) {
        draw.rect(snapshot, g.x - 0.5, g.y, 1.0, @max(1.0, g.h), SNAP_GUIDE);
    } else {
        draw.rect(snapshot, g.x, g.y - 0.5, @max(1.0, g.w), 1.0, SNAP_GUIDE);
    }
}

pub fn update(self: *Annotator, t: *State, x: f64, y: f64, shift: bool, ctrl: bool) void {
    const w = self.window();
    const page = t.ref.page_index;
    switch (t.op) {
        .move => |*m| {
            if (w.hitTestViewport(x, y)) |hit| t.page = hit.page_index;
            const pt = w.viewportToPagePt(t.page, x, y);
            const page_size = w.layout.page_sizes_pt[t.page];
            const raw = t.rect.offset(pt.x - t.start.x, pt.y - t.start.y);
            const snap: geometry.Snap = if (ctrl) .{} else geometry.snapRect(
                raw,
                snapTargets(self, t.page, t.ref),
                page_size,
                snapTolerancePt(self),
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
            const min_sx = 4.0 / @abs(width);
            const min_sy = 4.0 / @abs(height);
            var sx = @max((pt.x - a.x) / width, min_sx);
            var sy = @max((pt.y - a.y) / height, min_sy);
            const locked = s.axes == .both and (t.annot_type == .free_text or !shift);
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
                const size = std.math.clamp(@round(t.font_size * sx * 2.0) / 2.0, Annotator.MIN_FONT_PT, Annotator.MAX_FONT_PT);
                sx = size / t.font_size;
                sy = sx;
                t.snap = .{};
            } else if (!ctrl) {
                const targets = snapTargets(self, page, t.ref);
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
                var snap = geometry.snapRect(cur, targets, page_size, snapTolerancePt(self), edges);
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

pub fn apply(self: *Annotator, t: *State) void {
    const w = self.window();
    t.applied = true;
    t.snap = .{};
    const doc = w.doc orelse return;
    doc.setHiddenAnnot(null);
    const page = t.ref.page_index;
    if (t.op == .move and t.page != page) return moveToPage(self, t);
    const r = t.rect;
    const m: Matrix, const border_scale: f32 = switch (t.op) {
        .move => |o| blk: {
            if (@abs(o.dx) < 0.5 and @abs(o.dy) < 0.5) return;
            break :blk .{ mupdf.translate(o.dx, o.dy), 1.0 };
        },
        .resize => |o| blk: {
            if (@abs(o.sx - 1.0) <= 0.001 and @abs(o.sy - 1.0) <= 0.001) return;
            if (t.annot_type == .free_text) {
                const hit = self.findAnnot(t.ref) orelse return w.invalidateAndRerenderPage(page);
                const now = t.currentRect();
                return self.restyleFreeTextAt(hit, Annotator.fontOf(hit.annot), t.font_size * o.sx, hit.annot.color, .{ .x = now.x0, .y = now.y0 }, false);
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

fn moveToPage(self: *Annotator, t: *State) void {
    const w = self.window();
    const doc = w.doc orelse return;
    const from = t.ref.page_index;
    const was_selected = if (self.selected) |s| s.eql(t.ref) else false;
    const moved = doc.moveAnnotToPage(from, t.ref.obj_num, t.page, mupdf.translate(t.op.move.dx, t.op.move.dy)) catch {
        w.showDocError(tr("Couldn't move the annotation"));
        return w.invalidateAndRerenderPage(from);
    };
    const ref: AnnotRef = .{ .page_index = t.page, .obj_num = moved };
    if (was_selected) self.selected = ref;
    if (self.radio_join) |j| if (j.eql(t.ref)) {
        self.radio_join = ref;
    };
    // Keep preview texture until the destination page renders.
    t.ref = ref;
    self.syncBar();
}

pub fn drop(self: *Annotator) void {
    const t = self.xform orelse return;
    self.xform = null;
    if (t.texture) |tex| draw.unref(tex);
    if (t.active and !t.applied) {
        const w = self.window();
        if (w.doc) |doc| doc.setHiddenAnnot(null);
    }
}

pub fn pageRendered(self: *Annotator, page: usize) void {
    if (self.xform) |x| if (x.applied and x.ref.page_index == page) drop(self);
}

pub fn canPaste(self: *Annotator) bool {
    const clipboard = c.gtk_widget_get_clipboard(self.window().canvas);
    const formats = c.gdk_clipboard_get_formats(clipboard);
    return c.gdk_content_formats_contain_mime_type(formats, CLIP_MIME) != 0;
}

pub fn copyAndTell(self: *Annotator, ref: AnnotRef) void {
    const field = if (self.findAnnot(ref)) |hit| hit.annot.annot_type == .widget else false;
    if (copy(self, ref)) self.window().showToast(if (field) tr("Field copied") else tr("Annotation copied"));
}

fn copy(self: *Annotator, ref: AnnotRef) bool {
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
    if (self.findAnnot(ref)) |hit| if (hit.annot.widget_type == .signed) return self.window().showDocError(Annotator.signedFieldStays());
    if (!copy(self, ref)) return;
    if (self.selected) |s| if (s.eql(ref)) {
        self.selected = null;
    };
    self.delete(ref);
}

pub fn paste(self: *Annotator, at: ?[2]f64) void {
    const w = self.window();
    if (w.doc == null) return;
    if (!canPaste(self)) return w.showToast(tr("No annotation to paste"));
    self.finishPending();
    self.paste_target = .{ .page = w.currentPage(), .at = null };
    if (at) |p| if (w.hitTestViewport(p[0], p[1])) |hit| {
        self.paste_target = .{ .page = hit.page_index, .at = .{ .x = hit.x_pt, .y = hit.y_pt } };
    };

    cancelPaste(self);
    const cancel = c.g_cancellable_new().?;
    self.paste_cancel = cancel;
    var mimes = [_:null]?[*:0]const u8{CLIP_MIME};
    c.gdk_clipboard_read_async(c.gtk_widget_get_clipboard(w.canvas), @ptrCast(&mimes), c.G_PRIORITY_DEFAULT, cancel, &onClipboardRead, self);
}

pub fn cancelPaste(self: *Annotator) void {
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
        cancelPaste(self);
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
    cancelPaste(self);
    if (n < 0) return self.window().showToast(tr("Couldn't read the clipboard"));
    const bytes = c.g_memory_output_stream_steal_as_bytes(cast(*c.GMemoryOutputStream, out)).?;
    defer c.g_bytes_unref(bytes);
    var len: usize = 0;
    const ptr: [*]const u8 = @ptrCast(c.g_bytes_get_data(bytes, &len) orelse return);
    pasteClip(self, ptr[0..len]);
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
