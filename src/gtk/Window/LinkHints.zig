//! Keyboard link hints overlay (`f`): labels visible links for mouse-free navigation.

const LinkHints = @This();

const std = @import("std");
const c = @import("c");
const Document = @import("core").Document;
const Window = @import("../Window.zig");
const Viewport = @import("Viewport.zig");
const Canvas = @import("../Canvas.zig");
const VimNav = @import("VimNav.zig");
const draw = @import("../draw.zig");
const ui = @import("../ui.zig");
const tr = @import("../i18n.zig").tr;

pub const Item = struct {
    page: usize,
    link_index: usize,
    rect: Document.SelectionRect,
    sort_x: f32,
    sort_y: f32,
    label: [4]u8 = undefined,
    label_len: u8 = 0,
};

active: bool = false,
items: std.ArrayList(Item) = .empty,
typed: [4]u8 = undefined,
typed_len: u8 = 0,
pango: ?*c.PangoLayout = null,

pub fn deinit(self: *LinkHints, allocator: std.mem.Allocator) void {
    self.items.deinit(allocator);
    if (self.pango) |l| {
        c.g_object_unref(l);
        self.pango = null;
    }
}

pub fn enter(self: *LinkHints, w: *Window) void {
    const doc = w.doc orelse return;
    if (w.organizing()) return;
    w.clearVimPending();
    self.items.clearRetainingCapacity();

    const scroll = Viewport.scrollPos(w);
    const vw: f32 = @floatCast(w.layout.viewport_width);
    const vh: f32 = @floatCast(w.layout.viewport_height);
    const vis = w.layout.visibleRange(scroll.y, w.layout.viewport_height, 0);

    var p = vis.start;
    while (p < vis.end) : (p += 1) {
        const links = doc.getPageLinks(p);
        for (links, 0..) |lnk, li| {
            const r = Viewport.screenRect(w, p, lnk.rect, 0.0) orelse continue;
            if (r.x + r.w < 0 or r.x > vw or r.y + r.h < 0 or r.y > vh) continue;
            self.items.append(w.allocator, .{
                .page = p,
                .link_index = li,
                .rect = lnk.rect,
                .sort_x = r.x,
                .sort_y = r.y,
            }) catch break;
        }
    }

    if (self.items.items.len == 0) {
        w.showToast(tr("No links on screen"));
        return;
    }

    std.mem.sort(Item, self.items.items, {}, struct {
        fn lessThan(_: void, a: Item, b: Item) bool {
            if (a.page != b.page) return a.page < b.page;
            const ay = @floor(a.sort_y / 4.0);
            const by = @floor(b.sort_y / 4.0);
            if (ay != by) return ay < by;
            return a.sort_x < b.sort_x;
        }
    }.lessThan);

    const len = VimNav.HintLabels.labelLen(self.items.items.len);
    for (self.items.items, 0..) |*item, i| {
        VimNav.HintLabels.labelFor(i, len, &item.label);
        item.label_len = len;
    }

    self.active = true;
    self.typed_len = 0;
    w.syncVimBadge();
    Canvas.queueDraw(w.canvas);
}

/// Drop the hints without touching widgets
pub fn reset(self: *LinkHints) void {
    self.active = false;
    self.typed_len = 0;
    self.items.clearRetainingCapacity();
}

pub fn cancel(self: *LinkHints, w: *Window) void {
    if (!self.active) return;
    self.reset();
    w.syncVimBadge();
    Canvas.queueDraw(w.canvas);
}

pub fn onKey(self: *LinkHints, w: *Window, keyval: c.guint, state: c.GdkModifierType) bool {
    if (!self.active) return false;
    if (ui.hasCommandModifier(state)) {
        self.cancel(w);
        return false;
    }
    if (keyval == c.GDK_KEY_Escape) {
        self.cancel(w);
        return true;
    }
    if (keyval == c.GDK_KEY_BackSpace) {
        if (self.typed_len > 0) {
            self.typed_len -= 1;
            w.syncVimBadge();
            Canvas.queueDraw(w.canvas);
        } else {
            self.cancel(w);
        }
        return true;
    }

    const ch = ui.asciiChar(keyval) orelse return true;
    if (!std.ascii.isAlphabetic(ch) or self.typed_len == self.typed.len) return true;
    self.typed[self.typed_len] = std.ascii.toLower(ch);
    switch (VimNav.HintLabels.matchTyped(self.typed[0 .. self.typed_len + 1], self.items.items)) {
        .exact => |idx| {
            const item = self.items.items[idx];
            self.cancel(w);
            const doc = w.doc orelse return true;
            const links = doc.getPageLinks(item.page);
            if (item.link_index < links.len) Viewport.followLink(w, links[item.link_index]);
        },
        .partial => {
            self.typed_len += 1;
            w.syncVimBadge();
            Canvas.queueDraw(w.canvas);
        },
        .none => {},
    }
    return true;
}

pub fn drawHints(self: *LinkHints, w: *Window, snapshot: draw.Snapshot) void {
    if (!self.active) return;
    if (self.pango == null) {
        const layout = c.gtk_widget_create_pango_layout(w.canvas, null) orelse return;
        const desc = c.pango_font_description_from_string("Monospace Bold 10");
        if (desc != null) {
            c.pango_layout_set_font_description(layout, desc);
            c.pango_font_description_free(desc);
        }
        self.pango = layout;
    }
    const pango = self.pango.?;
    const vw: f32 = @floatCast(w.layout.viewport_width);
    const vh: f32 = @floatCast(w.layout.viewport_height);
    const typed_slice = self.typed[0..self.typed_len];

    const link_fill: draw.Color = .{ 0.98, 0.80, 0.14, 0.16 };
    const link_edge: draw.Color = .{ 0.72, 0.50, 0.04, 0.75 };
    const pill_bg: draw.Color = .{ 0.98, 0.80, 0.14, 0.96 };
    const pill_edge: draw.Color = .{ 0.20, 0.14, 0.02, 0.90 };
    const pill_fg: draw.Color = .{ 0.10, 0.08, 0.02, 1.0 };

    const pad_x: f32 = 4.0;
    const pad_y: f32 = 1.5;

    for (self.items.items) |item| {
        const label = item.label[0..item.label_len];
        if (!std.mem.startsWith(u8, label, typed_slice)) continue;
        const r = Viewport.screenRect(w, item.page, item.rect, 0.0) orelse continue;

        draw.rect(snapshot, r.x, r.y, r.w, r.h, link_fill);
        draw.border(snapshot, r.x, r.y, r.w, r.h, 1.0, link_edge);

        var upper: [5]u8 = undefined;
        for (label, 0..) |ch, i| upper[i] = std.ascii.toUpper(ch);
        upper[label.len] = 0;

        c.pango_layout_set_text(pango, @ptrCast(&upper), @intCast(label.len));
        if (self.typed_len > 0) {
            const attrs = c.pango_attr_list_new();
            defer c.pango_attr_list_unref(attrs);
            const dim = c.pango_attr_foreground_alpha_new(22000);
            dim.*.start_index = 0;
            dim.*.end_index = self.typed_len;
            c.pango_attr_list_insert(attrs, dim);
            c.pango_layout_set_attributes(pango, attrs);
        } else {
            c.pango_layout_set_attributes(pango, null);
        }

        var tw_i: c_int = 0;
        var th_i: c_int = 0;
        c.pango_layout_get_pixel_size(pango, &tw_i, &th_i);
        const tw: f32 = @floatFromInt(tw_i);
        const th: f32 = @floatFromInt(th_i);
        const pw = tw + pad_x * 2.0;
        const ph = th + pad_y * 2.0;

        const max_x = @max(2.0, vw - pw - 2.0);
        const max_y = @max(2.0, vh - ph - 2.0);
        const px = std.math.clamp(r.x - 2.0, 2.0, max_x);
        const py = std.math.clamp(r.y - 2.0, 2.0, max_y);

        draw.roundedRect(snapshot, px, py, pw, ph, 4.0, pill_bg);
        draw.border(snapshot, px, py, pw, ph, 1.0, pill_edge);
        draw.layout(snapshot, pango, px + pad_x, py + pad_y, pill_fg);
    }
}

pub fn formatBadge(self: *const LinkHints, buf: []u8) [:0]const u8 {
    if (self.typed_len == 0) return "f";
    return std.fmt.bufPrintSentinel(buf, "f: {s}", .{self.typed[0..self.typed_len]}, 0) catch "f";
}
