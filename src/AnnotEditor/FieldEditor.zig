//! A form field filled in on the page: a text box laid over a text field, with a menu
//! button at its right end, or a focus ring around a checkbox or radio button, which
//! Space ticks. Tab and Shift+Tab ask for the next and previous field, so a form is
//! filled in from the keyboard.
const std = @import("std");
const Allocator = std.mem.Allocator;
const c = @import("c");
const ui = @import("../ui.zig");
const Canvas = @import("../Canvas.zig");
const keymap = @import("../keymap.zig");
const geometry = @import("../geometry.zig");
const FieldEditor = @This();

pub const Kind = enum { text, toggle };

/// The field being filled in
pub const Field = struct {
    page_index: usize,
    obj_num: i32,
    kind: Kind,
};

/// What a key asks of the owner
pub const Action = enum {
    /// Tab: keep the text and go on to the next field
    next,
    /// Shift+Tab: keep the text and go back to the previous field
    previous,
    /// Enter: keep the text
    done,
    /// Esc: drop the text
    cancel,
    /// Space on a checkbox or radio button
    toggle,
};

pub const OnAction = *const fn (?*anyopaque, Action) void;

pub const Committed = struct {
    field: Field,
    /// Allocated with the allocator given to `finish`
    text: [:0]u8,
    /// Whether the text differs from the field's
    modified: bool,
};

canvas: ?*c.GtkWidget = null,
/// The box laid over the field while editing; we hold a reference to it
box: ?*c.GtkWidget = null,
/// The text box, for a text field
entry: ?*c.GtkWidget = null,
field: Field = undefined,
/// The field's text when the editor opened, owned
initial: ?[:0]u8 = null,
/// Font size the entry is set in, CSS px
font_px: f64 = 0.0,
on_action: ?OnAction = null,
owner: ?*anyopaque = null,

pub fn isActive(self: *const FieldEditor) bool {
    return self.box != null;
}

/// Whether it is editing `obj_num` on `page_index`
pub fn isEditing(self: *const FieldEditor, page_index: usize, obj_num: i32) bool {
    return self.isActive() and self.field.page_index == page_index and self.field.obj_num == obj_num;
}

/// Show an editor for `field`, holding `text` if it is a text field, in the colours of a
/// light page, or a dark one with `dark_page`. The canvas calls
/// `place` on every allocation, scroll and redraw, which must answer with `allocate`
/// or `hide`. Keys for the owner go to `on_action(owner, …)`.
pub fn begin(
    self: *FieldEditor,
    allocator: Allocator,
    canvas: *c.GtkWidget,
    field: Field,
    text: []const u8,
    dark_page: bool,
    place: Canvas.PlaceFn,
    on_action: OnAction,
    owner: ?*anyopaque,
) void {
    self.cancel(allocator, true);
    const initial = allocator.dupeSentinel(u8, text, 0) catch return;

    const box = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 0);
    _ = c.g_object_ref_sink(box);
    c.gtk_widget_add_css_class(box, "tpz-field-editor");
    if (dark_page) c.gtk_widget_add_css_class(box, "tpz-dark-page");

    var entry: ?*c.GtkWidget = null;
    switch (field.kind) {
        .text => {
            const e = c.gtk_text_new();
            c.gtk_widget_set_hexpand(e, 1);
            c.gtk_editable_set_text(ui.cast(*c.GtkEditable, e), initial.ptr);
            c.gtk_box_append(ui.cast(*c.GtkBox, box), e);
            entry = e;

            // Room for more: what the field can be filled with besides typing
            const menu = c.g_menu_new().?;
            defer c.g_object_unref(menu);
            c.g_menu_append(menu, "_Clear", "field.clear");
            const more = c.gtk_menu_button_new();
            c.gtk_menu_button_set_icon_name(ui.cast(*c.GtkMenuButton, more), "view-more-symbolic");
            c.gtk_menu_button_set_menu_model(ui.cast(*c.GtkMenuButton, more), ui.cast(*c.GMenuModel, menu));
            c.gtk_widget_set_tooltip_text(more, "Field Options");
            c.gtk_widget_set_focus_on_click(more, 0);
            c.gtk_widget_add_css_class(more, "flat");
            c.gtk_widget_set_valign(more, c.GTK_ALIGN_CENTER);
            c.gtk_box_append(ui.cast(*c.GtkBox, box), more);

            const group = c.g_simple_action_group_new();
            defer c.g_object_unref(group);
            const clear = c.g_simple_action_new("clear", null);
            defer c.g_object_unref(clear);
            ui.connect(clear, "activate", &onClear, self);
            c.g_action_map_add_action(ui.cast(*c.GActionMap, group), ui.cast(*c.GAction, clear));
            c.gtk_widget_insert_action_group(box, "field", ui.cast(*c.GActionGroup, group));
        },
        .toggle => {
            // A ring around the box, which shows through
            c.gtk_widget_set_focusable(box, 1);
            c.gtk_widget_add_css_class(box, "tpz-field-toggle");
        },
    }

    const keys = c.gtk_event_controller_key_new().?;
    c.gtk_event_controller_set_propagation_phase(keys, c.GTK_PHASE_CAPTURE);
    ui.connect(keys, "key-pressed", &onKeyPressed, self);
    c.gtk_widget_add_controller(box, keys);

    self.* = .{
        .canvas = canvas,
        .box = box,
        .entry = entry,
        .field = field,
        .initial = initial,
        .on_action = on_action,
        .owner = owner,
    };
    Canvas.setOverlay(canvas, box, place, owner);
    self.grabFocus();
}

pub fn grabFocus(self: *FieldEditor) void {
    const target = self.entry orelse self.box orelse return;
    _ = c.gtk_widget_grab_focus(target);
}

/// Lay the editor over the field, at widget rectangle `r`
pub fn allocate(self: *FieldEditor, r: geometry.ViewRect) void {
    const box = self.box orelse return;
    if (r.w <= 0 or r.h <= 0) return self.hide();
    c.gtk_widget_set_child_visible(box, 1);
    if (self.entry) |entry| {
        // The text fills most of the field's height, as MuPDF sets it when it is "auto"
        const font_px = @max(6.0, @as(f64, r.h) * 0.62);
        if (@abs(font_px - self.font_px) > 0.01) {
            self.font_px = font_px;
            const attrs = c.pango_attr_list_new();
            defer c.pango_attr_list_unref(attrs);
            c.pango_attr_list_insert(attrs, c.pango_attr_size_new_absolute(@intFromFloat(font_px * c.PANGO_SCALE)));
            c.gtk_text_set_attributes(ui.cast(*c.GtkText, entry), attrs);
        }
    }
    // Never smaller than the box needs, or GTK complains; a small field gets a box
    // spilling past it
    var min_w: c_int = 0;
    var min_h: c_int = 0;
    c.gtk_widget_measure(box, c.GTK_ORIENTATION_HORIZONTAL, -1, &min_w, null, null, null);
    c.gtk_widget_measure(box, c.GTK_ORIENTATION_VERTICAL, -1, &min_h, null, null, null);
    const w: c_int = @max(min_w, @as(c_int, @intFromFloat(@round(r.w))));
    const h: c_int = @max(min_h, @as(c_int, @intFromFloat(@round(r.h))));
    const y = r.y - @as(f32, @floatFromInt(h - @as(c_int, @intFromFloat(@round(r.h))))) / 2.0;
    const t = c.gsk_transform_translate(null, &c.graphene_point_t{ .x = @round(r.x), .y = @round(y) });
    c.gtk_widget_allocate(box, w, h, -1, t);
}

pub fn hide(self: *FieldEditor) void {
    if (self.box) |box| c.gtk_widget_set_child_visible(box, 0);
}

/// Whether widget point (x, y) is on the editor
pub fn contains(self: *const FieldEditor, x: f64, y: f64) bool {
    const box = self.box orelse return false;
    const canvas = self.canvas orelse return false;
    if (c.gtk_widget_get_child_visible(box) == 0) return false;
    var b: c.graphene_rect_t = undefined;
    if (c.gtk_widget_compute_bounds(box, canvas, &b) == 0) return false;
    return x >= b.origin.x and x <= b.origin.x + b.size.width and
        y >= b.origin.y and y <= b.origin.y + b.size.height;
}

/// Close the editor and return its text (null if it was not open, or out of memory)
pub fn finish(self: *FieldEditor, allocator: Allocator) ?Committed {
    if (!self.isActive()) return null;
    const field = self.field;
    const initial = self.initial orelse "";
    const now: [:0]const u8 = if (self.entry) |e| std.mem.span(c.gtk_editable_get_text(ui.cast(*c.GtkEditable, e))) else initial;
    const result: ?Committed = if (allocator.dupeSentinel(u8, now, 0)) |text| .{
        .field = field,
        .text = text,
        .modified = !std.mem.eql(u8, now, initial),
    } else |_| null;
    self.cancel(allocator, true);
    return result;
}

/// Drop the editor and its text. Pass `detach` false when the canvas is being destroyed.
pub fn cancel(self: *FieldEditor, allocator: Allocator, detach: bool) void {
    const box = self.box orelse return;
    if (self.initial) |s| allocator.free(s);
    if (detach) if (self.canvas) |canvas| {
        const root = c.gtk_widget_get_root(box);
        const focus = if (root) |r| c.gtk_root_get_focus(r) else null;
        if (focus) |f| if (f == box or c.gtk_widget_is_ancestor(f, box) != 0) {
            _ = c.gtk_widget_grab_focus(canvas);
        };
        Canvas.setOverlay(canvas, null, null, null);
    };
    // This can run inside the box's own key handler: release it once that returns
    _ = c.g_idle_add_once(&unrefIdle, box);
    self.* = .{ .canvas = self.canvas };
}

fn onClear(_: *c.GSimpleAction, _: ?*c.GVariant, data: ?*anyopaque) callconv(.c) void {
    const self = ui.cast(*FieldEditor, data.?);
    const entry = self.entry orelse return;
    c.gtk_editable_set_text(ui.cast(*c.GtkEditable, entry), "");
    self.grabFocus();
}

fn onKeyPressed(
    _: *c.GtkEventControllerKey,
    keyval: c.guint,
    _: c.guint,
    state: c.GdkModifierType,
    userdata: ?*anyopaque,
) callconv(.c) c.gboolean {
    const self: *FieldEditor = ui.cast(*FieldEditor, userdata orelse return 0);
    const shift = state & keymap.Mod.SHIFT != 0;
    const action: Action = switch (keyval) {
        c.GDK_KEY_Tab => if (shift) .previous else .next,
        c.GDK_KEY_ISO_Left_Tab => .previous,
        c.GDK_KEY_Return, c.GDK_KEY_KP_Enter => .done,
        c.GDK_KEY_Escape => .cancel,
        c.GDK_KEY_space => if (self.field.kind == .toggle) .toggle else return 0,
        else => return 0,
    };
    if (self.on_action) |f| f(self.owner, action);
    return 1;
}

fn unrefIdle(data: ?*anyopaque) callconv(.c) void {
    c.g_object_unref(data);
}
