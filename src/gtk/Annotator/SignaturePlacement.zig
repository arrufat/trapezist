//! A signature being placed: drawn on the page as it will be, it is moved and resized
//! until confirmed, then added: a handwritten one as a picture, a certificate one saved
//! signed. Nothing is added to the document before then
const SignaturePlacement = @This();

const std = @import("std");
const c = @import("c");
const core = @import("core");
const Document = core.Document;
const geometry = core.geometry;
const SelectionRect = Document.SelectionRect;
const PointPt = geometry.PointPt;
const Annotator = @import("../Annotator.zig");
const Window = @import("../Window.zig");
const Canvas = @import("../Canvas.zig");
const SignWithCertificate = @import("../signatures/SignWithCertificate.zig");
const draw = @import("../draw.zig");
const i18n = @import("../i18n.zig");
const tr = i18n.tr;

const ACCENT = Annotator.ACCENT;
const HANDLE_SIZE = 7.0;
const HANDLE_REACH = 7.0;
const BUTTON_RADIUS = 11.0;
/// Smallest box, in points, that still holds a legible certificate signature
const MIN_SIZE: PointPt = .{ .x = 60, .y = 20 };
/// Smallest width of a handwritten one
const MIN_WIDTH = 20.0;

const gpa = std.heap.c_allocator;

/// What is being placed
pub const What = union(enum) {
    /// The signing waiting on a place
    certificate: *SignWithCertificate.Job,
    /// A saved signature's picture, owned, in an ink or as drawn
    handwritten: struct { path: [:0]u8, ink: ?[3]u8 },

    fn deinit(what: What) void {
        switch (what) {
            .certificate => |job| job.deinit(),
            .handwritten => |h| gpa.free(h.path),
        }
    }
};

/// Null when not placing
what: ?What = null,
page: usize = 0,
rect: SelectionRect = .{ .x0 = 0, .y0 = 0, .x1 = 0, .y1 = 0 },
/// The signature drawn at `rect`'s size, turned as the pages are
texture: ?draw.Texture = null,
rotation_deg: i32 = 0,
drag: ?Drag = null,
hover: ?Part = null,
/// Saying what to do, until placing ends
hint: ?*c.AdwToast = null,

const Drag = struct {
    /// Moving from `from`; resizing from the corner opposite `anchor`
    kind: union(enum) { move: PointPt, resize: PointPt },
    start: SelectionRect,
};

const Part = union(enum) { confirm, cancel, body, corner: u2 };

fn annotator(self: *SignaturePlacement) *Annotator {
    return @fieldParentPtr("signature_placement", self);
}

fn window(self: *SignaturePlacement) *Window {
    return self.annotator().window();
}

pub fn active(self: *const SignaturePlacement) bool {
    return self.what != null;
}

/// Place `job`'s signature, at first in `rect` on page `page`; the job is now ours
pub fn begin(self: *SignaturePlacement, job: *SignWithCertificate.Job, page: usize, rect: SelectionRect) void {
    self.start(.{ .certificate = job }, page, rect);
}

/// Place the signature at `path`, in `ink`, at first at most a third of the page's width
/// and a sixth of its height, from `at`
pub fn beginHandwritten(self: *SignaturePlacement, path: [:0]const u8, ink: ?[3]u8, page: usize, at: PointPt) void {
    const w = self.window();
    if (page >= w.layout.page_sizes_pt.len) return;
    const texture = c.gdk_texture_new_from_filename(path.ptr, null) orelse
        return w.showDocError(tr("Couldn't add the signature"));
    const pw: f32 = @floatFromInt(c.gdk_texture_get_width(texture));
    const ph: f32 = @floatFromInt(c.gdk_texture_get_height(texture));
    c.g_object_unref(texture);
    const page_size = w.layout.page_sizes_pt[page];
    // As a picture is placed: scaled down to fit, never up
    const fit = @min(1.0, page_size.width / 3.0 / pw, page_size.height / 6.0 / ph);
    const rect = (SelectionRect{ .x0 = at.x, .y0 = at.y, .x1 = at.x + pw * fit, .y1 = at.y + ph * fit }).shiftedOnto(page_size);
    const copy = gpa.dupeSentinel(u8, path, 0) catch return;
    self.start(.{ .handwritten = .{ .path = copy, .ink = ink } }, page, rect);
}

/// `what` is now ours
fn start(self: *SignaturePlacement, what: What, page: usize, rect: SelectionRect) void {
    self.cancel();
    self.* = .{ .what = what, .page = page, .rect = rect };
    self.render();
    const w = self.window();
    const hint = c.adw_toast_new(tr("Move the signature into place, then confirm it")).?;
    c.adw_toast_set_timeout(hint, 0);
    self.hint = @ptrCast(c.g_object_ref(hint));
    c.adw_toast_overlay_add_toast(w.toast_overlay, hint);
    w.updateCanvasCursor();
    Canvas.queueDraw(w.canvas);
    // For Enter and Esc; once the dialog that began this has given focus back
    _ = c.g_idle_add(&focusCanvas, c.g_object_ref(w.canvas));
}

fn focusCanvas(data: ?*anyopaque) callconv(.c) c.gboolean {
    const canvas: *c.GtkWidget = @ptrCast(@alignCast(data.?));
    defer c.g_object_unref(canvas);
    _ = c.gtk_widget_grab_focus(canvas);
    return c.G_SOURCE_REMOVE;
}

/// Drop the signature, and with it any unlocked certificate
pub fn cancel(self: *SignaturePlacement) void {
    const what = self.what orelse return;
    self.clear();
    what.deinit();
}

/// Free what placing holds, without drawing, as the window goes
pub fn release(self: *SignaturePlacement) void {
    if (self.texture) |t| draw.unref(t);
    if (self.hint) |h| c.g_object_unref(h);
    if (self.what) |what| what.deinit();
    self.* = .{};
}

fn confirm(self: *SignaturePlacement) void {
    const what = self.what orelse return;
    const page = self.page;
    const rect = self.rect;
    self.clear();
    switch (what) {
        .certificate => |job| SignWithCertificate.save(job, page, rect),
        .handwritten => |h| {
            defer what.deinit();
            self.annotator().addSignatureIn(h.path, h.ink, page, rect);
        },
    }
}

fn clear(self: *SignaturePlacement) void {
    if (self.texture) |t| draw.unref(t);
    if (self.hint) |h| {
        c.adw_toast_dismiss(h);
        c.g_object_unref(h);
    }
    self.* = .{};
    const w = self.window();
    w.updateCanvasCursor();
    Canvas.queueDraw(w.canvas);
}

/// Draw the signature again at the box's size, as text flows anew
fn render(self: *SignaturePlacement) void {
    const what = self.what orelse return;
    const w = self.window();
    const size: PointPt = .{ .x = self.rect.x1 - self.rect.x0, .y = self.rect.y1 - self.rect.y0 };
    // Sharp on a screen of twice the density
    const scale: f32 = @floatCast(@min(8.0, w.layout.pxPerPt() * 2.0));
    self.rotation_deg = w.layout.rotation_deg;
    const pix = switch (what) {
        .certificate => |job| SignWithCertificate.preview(job, size, scale, self.rotation_deg),
        // The picture alone fills the box, as it keeps its shape
        .handwritten => |h| if (w.doc) |doc| doc.signaturePreview(size, .{ .image_path = h.path, .ink = h.ink, .show_name = false }, "", scale, self.rotation_deg) else null,
    } orelse return;
    const tex = draw.textureFromRgba(pix.samples, pix.len, pix.width, pix.height, pix.stride, false, &Document.freeSamples) orelse return;
    if (self.texture) |t| draw.unref(t);
    self.texture = tex;
}

// ---------------- Pointer and keys ----------------

/// True if placing, which takes every drag
pub fn dragBegin(self: *SignaturePlacement, x: f64, y: f64) bool {
    if (!self.active()) return false;
    const part = self.partAt(x, y) orelse return true;
    const w = self.window();
    switch (part) {
        .confirm => self.confirm(),
        .cancel => self.cancel(),
        .body => self.drag = .{ .kind = .{ .move = w.viewportToPagePt(self.page, x, y) }, .start = self.rect },
        .corner => |i| {
            const r = self.outline() orelse return true;
            const far = corner(r, i +% 2);
            self.drag = .{ .kind = .{ .resize = w.viewportToPagePt(self.page, far[0], far[1]) }, .start = self.rect };
        },
    }
    return true;
}

pub fn dragUpdate(self: *SignaturePlacement, x: f64, y: f64) bool {
    if (!self.active()) return false;
    const d = self.drag orelse return true;
    const w = self.window();
    const pt = w.viewportToPagePt(self.page, x, y);
    const page_size = w.layout.page_sizes_pt[self.page];
    switch (d.kind) {
        .move => |from| {
            const dx = pt.x - from.x;
            const dy = pt.y - from.y;
            self.rect = (SelectionRect{ .x0 = d.start.x0 + dx, .y0 = d.start.y0 + dy, .x1 = d.start.x1 + dx, .y1 = d.start.y1 + dy }).shiftedOnto(page_size);
        },
        .resize => |anchor| {
            var r: SelectionRect = .spanning(anchor, pt);
            if (self.what.? == .handwritten) {
                // A picture keeps its shape: its corner follows the pointer along the
                // diagonal, the pointer projected onto it
                const w0 = d.start.x1 - d.start.x0;
                const h0 = d.start.y1 - d.start.y0;
                const along = (@abs(pt.x - anchor.x) * w0 + @abs(pt.y - anchor.y) * h0) / (w0 * w0 + h0 * h0);
                const width = @max(MIN_WIDTH, along * w0);
                const height = width * h0 / w0;
                r.x0 = if (pt.x < anchor.x) anchor.x - width else anchor.x;
                r.x1 = r.x0 + width;
                r.y0 = if (pt.y < anchor.y) anchor.y - height else anchor.y;
                r.y1 = r.y0 + height;
            } else {
                // Grown from the anchor, whichever way the pointer went
                if (r.x1 - r.x0 < MIN_SIZE.x) {
                    if (pt.x < anchor.x) r.x0 = anchor.x - MIN_SIZE.x else r.x1 = anchor.x + MIN_SIZE.x;
                }
                if (r.y1 - r.y0 < MIN_SIZE.y) {
                    if (pt.y < anchor.y) r.y0 = anchor.y - MIN_SIZE.y else r.y1 = anchor.y + MIN_SIZE.y;
                }
            }
            self.rect = r.shiftedOnto(page_size);
            self.render();
        },
    }
    Canvas.queueDraw(w.canvas);
    return true;
}

pub fn dragEnd(self: *SignaturePlacement) bool {
    if (!self.active()) return false;
    self.drag = null;
    return true;
}

/// Track what is under the pointer, for the cursor and the buttons' hover
pub fn pointerMoved(self: *SignaturePlacement, x: f64, y: f64) void {
    if (!self.active() or self.drag != null) return;
    const part = self.partAt(x, y);
    if (std.meta.eql(part, self.hover)) return;
    self.hover = part;
    const w = self.window();
    w.updateCanvasCursor();
    Canvas.queueDraw(w.canvas);
}

/// Enter confirms, Esc drops, and arrows move it 1 pt, or 1 px with Ctrl or Alt, 10 times
/// as far with Shift, as they move annotations; true if handled
pub fn onKey(self: *SignaturePlacement, keyval: c.guint, state: c.GdkModifierType) bool {
    if (!self.active()) return false;
    const dir: [2]f64 = switch (keyval) {
        c.GDK_KEY_Return, c.GDK_KEY_KP_Enter => return self.confirmed(),
        c.GDK_KEY_Escape => {
            self.cancel();
            return true;
        },
        c.GDK_KEY_Left => .{ -1, 0 },
        c.GDK_KEY_Right => .{ 1, 0 },
        c.GDK_KEY_Up => .{ 0, -1 },
        c.GDK_KEY_Down => .{ 0, 1 },
        else => return false,
    };
    const w = self.window();
    const fine = state & (c.GDK_CONTROL_MASK | c.GDK_ALT_MASK) != 0;
    const px: f64 = (if (fine) 1.0 else w.layout.pxPerPt()) * @as(f64, if (state & c.GDK_SHIFT_MASK != 0) 10.0 else 1.0);
    // On screen, whichever way the page is turned
    const r = self.outline() orelse return true;
    const cx: f64 = r.x + r.w / 2.0;
    const cy: f64 = r.y + r.h / 2.0;
    const from = w.viewportToPagePt(self.page, cx, cy);
    const to = w.viewportToPagePt(self.page, cx + dir[0] * px, cy + dir[1] * px);
    const dx = to.x - from.x;
    const dy = to.y - from.y;
    self.rect = (SelectionRect{ .x0 = self.rect.x0 + dx, .y0 = self.rect.y0 + dy, .x1 = self.rect.x1 + dx, .y1 = self.rect.y1 + dy })
        .shiftedOnto(w.layout.page_sizes_pt[self.page]);
    Canvas.queueDraw(w.canvas);
    return true;
}

fn confirmed(self: *SignaturePlacement) bool {
    self.confirm();
    return true;
}

pub fn cursor(self: *const SignaturePlacement) ?[*:0]const u8 {
    if (!self.active()) return null;
    if (self.drag) |d| return if (d.kind == .move) "grabbing" else "crosshair";
    const part = self.hover orelse return "default";
    return switch (part) {
        .confirm, .cancel => "pointer",
        .body => "move",
        .corner => |i| if (i % 2 == 0) "nwse-resize" else "nesw-resize",
    };
}

fn partAt(self: *SignaturePlacement, x: f64, y: f64) ?Part {
    const r = self.outline() orelse return null;
    const px: f32 = @floatCast(x);
    const py: f32 = @floatCast(y);
    const b = buttons(r);
    if (std.math.hypot(px - b.confirm[0], py - b.confirm[1]) <= BUTTON_RADIUS + 2) return .confirm;
    if (std.math.hypot(px - b.cancel[0], py - b.cancel[1]) <= BUTTON_RADIUS + 2) return .cancel;
    for (corners) |i| {
        const p = corner(r, i);
        if (@abs(p[0] - px) <= HANDLE_REACH and @abs(p[1] - py) <= HANDLE_REACH) return .{ .corner = i };
    }
    if (px >= r.x and px <= r.x + r.w and py >= r.y and py <= r.y + r.h) return .body;
    return null;
}

// ---------------- Drawing ----------------

/// The top corners hold the buttons
const corners = [_]u2{ 2, 3 };

fn outline(self: *SignaturePlacement) ?geometry.ViewRect {
    return self.window().screenRect(self.page, self.rect, 0.0);
}

fn corner(r: geometry.ViewRect, i: u2) [2]f32 {
    return switch (i) {
        0 => .{ r.x, r.y },
        1 => .{ r.x + r.w, r.y },
        2 => .{ r.x + r.w, r.y + r.h },
        3 => .{ r.x, r.y + r.h },
    };
}

/// Centres of the two buttons, on the top corners: cancel on the left, confirm on the
/// right, the box's width apart so that one isn't hit for the other
fn buttons(r: geometry.ViewRect) struct { confirm: [2]f32, cancel: [2]f32 } {
    return .{ .confirm = .{ r.x + r.w, r.y }, .cancel = .{ r.x, r.y } };
}

pub fn drawOver(self: *SignaturePlacement, snapshot: draw.Snapshot) void {
    if (!self.active()) return;
    // The view turned since
    if (self.rotation_deg != self.window().layout.rotation_deg) self.render();
    const r = self.outline() orelse return;
    if (self.texture) |t| draw.texture(snapshot, t, r.x, r.y, r.w, r.h, true);
    draw.border(snapshot, r.x, r.y, r.w, r.h, 1.5, draw.rgba3(ACCENT, 0.9));
    const half = HANDLE_SIZE / 2.0;
    for (corners) |i| {
        const p = corner(r, i);
        draw.rect(snapshot, p[0] - half, p[1] - half, HANDLE_SIZE, HANDLE_SIZE, .{ 1, 1, 1, 1 });
        draw.border(snapshot, p[0] - half, p[1] - half, HANDLE_SIZE, HANDLE_SIZE, 1.5, draw.rgba3(ACCENT, 1.0));
    }
    const b = buttons(r);
    self.drawButton(snapshot, b.cancel, .cancel, draw.rgba3(.{ 0.36, 0.36, 0.40 }, 1.0));
    self.drawButton(snapshot, b.confirm, .confirm, draw.rgba3(ACCENT, 1.0));
}

/// A round button with a cross or a check, as the selection's delete button
fn drawButton(self: *SignaturePlacement, snapshot: draw.Snapshot, p: [2]f32, part: Part, fill: draw.Color) void {
    const R = BUTTON_RADIUS;
    const hovered = std.meta.eql(self.hover, @as(?Part, part));
    // White ring for contrast on dark pages
    draw.roundedRect(snapshot, p[0] - R - 1.5, p[1] - R - 1.5, 2 * R + 3, 2 * R + 3, R + 1.5, .{ 1, 1, 1, 1 });
    var f = fill;
    if (hovered) for (0..3) |i| {
        f[i] = @min(1.0, f[i] * 1.2 + 0.05);
    };
    draw.roundedRect(snapshot, p[0] - R, p[1] - R, 2 * R, 2 * R, R, f);
    const a = R * 0.4;
    const white: draw.Color = .{ 1, 1, 1, 1 };
    switch (part) {
        .cancel => {
            draw.polyline(snapshot, &.{ p[0] - a, p[1] - a, p[0] + a, p[1] + a }, 2.0, white);
            draw.polyline(snapshot, &.{ p[0] - a, p[1] + a, p[0] + a, p[1] - a }, 2.0, white);
        },
        else => draw.polyline(snapshot, &.{ p[0] - a, p[1], p[0] - a * 0.25, p[1] + a * 0.75, p[0] + a, p[1] - a * 0.7 }, 2.0, white),
    }
}
