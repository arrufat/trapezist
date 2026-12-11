//! On-page form field editor: a text box over a text field, a drop-down over a choice
//! field, or a focus ring around a checkbox or radio button. Tab and Shift+Tab move
//! between fields.
const std = @import("std");
const Allocator = std.mem.Allocator;
const c = @import("c");
const ui = @import("../ui.zig");
const i18n = @import("../i18n.zig");
const tr = i18n.tr;
const Canvas = @import("../Canvas.zig");
const geometry = @import("core").geometry;
const Document = @import("core").Document;
const FieldEditor = @This();

pub const Kind = enum { text, choice, toggle };

pub const Field = struct {
    page_index: usize,
    obj_num: i32,
    kind: Kind,
    /// Its text's size in points; 0 for sized to fit
    font_pt: f32 = 0,
};

/// Key actions reported to the owner
pub const Action = enum {
    /// Tab: keep the text, go to the next field
    next,
    /// Shift+Tab: keep the text, go to the previous field
    previous,
    /// Enter, or an entry chosen: keep the text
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
    /// Text differs from the field's
    modified: bool,
};

canvas: ?*c.GtkWidget = null,
/// Overlay box while editing; owned reference
box: ?*c.GtkWidget = null,
/// Text fields only
entry: ?*c.GtkWidget = null,
/// Choice fields only
drop_down: ?*c.GtkWidget = null,
/// A choice field's entries; owned
options: []Document.ChoiceOption = &.{},
/// The entry shown when the editor opened; entry 0 is None, then the options
start_entry: c.guint = 0,
field: Field = undefined,
/// Text when the editor opened; owned
initial: ?[:0]u8 = null,
/// The text's size as the page shows it; owned
css: ?*c.GtkCssProvider = null,
/// Text size, CSS px
font_px: f64 = 0.0,
on_action: ?OnAction = null,
owner: ?*anyopaque = null,

pub fn isActive(self: *const FieldEditor) bool {
    return self.box != null;
}

/// Show an editor for `field`. The canvas calls `place` on every allocation, scroll and
/// redraw, which must answer with `allocate` or `hide`. Takes `options`, a choice
/// field's entries.
pub fn begin(
    self: *FieldEditor,
    allocator: Allocator,
    canvas: *c.GtkWidget,
    field: Field,
    text: []const u8,
    options: []Document.ChoiceOption,
    dark_page: bool,
    place: Canvas.PlaceFn,
    on_action: OnAction,
    owner: ?*anyopaque,
) void {
    self.cancel(allocator, true);
    const initial = allocator.dupeSentinel(u8, text, 0) catch {
        Document.freeChoiceOptions(allocator, options);
        return;
    };

    const box = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 0);
    _ = c.g_object_ref_sink(box);
    c.gtk_widget_add_css_class(box, "tpz-field-editor");
    if (dark_page) c.gtk_widget_add_css_class(box, "tpz-dark-page");
    var class: [32:0]u8 = @splat(0);
    _ = std.fmt.bufPrint(&class, "tpz-field-{x}", .{@intFromPtr(self)}) catch unreachable;
    c.gtk_widget_add_css_class(box, &class);
    const css = c.gtk_css_provider_new().?;
    c.gtk_style_context_add_provider_for_display(
        c.gtk_widget_get_display(canvas),
        ui.cast(*c.GtkStyleProvider, css),
        c.GTK_STYLE_PROVIDER_PRIORITY_APPLICATION,
    );

    var entry: ?*c.GtkWidget = null;
    var drop_down: ?*c.GtkWidget = null;
    var start_entry: c.guint = 0;
    switch (field.kind) {
        .text => {
            const e = c.gtk_text_new();
            c.gtk_widget_set_hexpand(e, 1);
            c.gtk_editable_set_text(ui.cast(*c.GtkEditable, e), initial.ptr);
            c.gtk_box_append(ui.cast(*c.GtkBox, box), e);
            entry = e;

            // Other ways to fill the field besides typing
            const menu = c.g_menu_new().?;
            defer c.g_object_unref(menu);
            c.g_menu_append(menu, tr("_Clear"), "field.clear");
            const more = c.gtk_menu_button_new();
            c.gtk_menu_button_set_icon_name(ui.cast(*c.GtkMenuButton, more), "view-more-symbolic");
            c.gtk_menu_button_set_menu_model(ui.cast(*c.GtkMenuButton, more), ui.cast(*c.GMenuModel, menu));
            c.gtk_widget_set_tooltip_text(more, tr("Field Options"));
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
        .choice => {
            const labels = c.gtk_string_list_new(null).?;
            // A drop-down always shows an entry, and GTK picks the first should none be
            // chosen: so first None, which also clears the field
            c.gtk_string_list_append(labels, tr("None"));
            for (options) |o| c.gtk_string_list_append(labels, o.label.ptr);
            start_entry = for (options, 1..) |o, i| {
                if (std.mem.eql(u8, o.value, text)) break @intCast(i);
            } else 0;
            // Takes the list
            const d = c.gtk_drop_down_new(ui.cast(*c.GListModel, labels), null);
            c.gtk_drop_down_set_selected(ui.cast(*c.GtkDropDown, d), start_entry);
            c.gtk_widget_set_hexpand(d, 1);
            c.gtk_box_append(ui.cast(*c.GtkBox, box), d);
            ui.connect(d, "notify::selected", &onSelected, self);
            drop_down = d;
        },
        .toggle => {
            // A focus ring; the box is transparent
            c.gtk_widget_set_focusable(box, 1);
            c.gtk_widget_add_css_class(box, "tpz-field-toggle");
        },
    }

    ui.onKey(box, true, &onKeyPressed, self);

    self.* = .{
        .canvas = canvas,
        .box = box,
        .entry = entry,
        .drop_down = drop_down,
        .options = if (field.kind == .choice) options else &.{},
        .start_entry = start_entry,
        .field = field,
        .initial = initial,
        .css = css,
        .on_action = on_action,
        .owner = owner,
    };
    if (field.kind != .choice) Document.freeChoiceOptions(allocator, options);
    Canvas.setOverlay(canvas, box, place, owner);
    self.grabFocus();
}

pub fn grabFocus(self: *FieldEditor) void {
    const target = self.entry orelse self.drop_down orelse self.box orelse return;
    _ = c.gtk_widget_grab_focus(target);
}

/// Show a choice field's entries, once the editor is laid out
pub fn popup(self: *FieldEditor) void {
    const d = self.drop_down orelse return;
    _ = c.g_idle_add(&onPopupIdle, c.g_object_ref(d));
}

fn onPopupIdle(data: ?*anyopaque) callconv(.c) c.gboolean {
    const d = ui.cast(*c.GtkWidget, data.?);
    defer c.g_object_unref(d);
    if (c.gtk_widget_get_mapped(d) != 0) _ = c.gtk_widget_activate(d);
    return 0;
}

/// Lay the editor over widget rectangle `r`, on a page shown at `px_per_pt`
pub fn allocate(self: *FieldEditor, r: geometry.ViewRect, px_per_pt: f32) void {
    const box = self.box orelse return;
    if (r.w <= 0 or r.h <= 0) return self.hide();
    c.gtk_widget_set_child_visible(box, 1);
    // The field's own size, or near MuPDF's for text sized to fit
    const font_px: f64 = if (self.field.font_pt > 0)
        @max(6.0, self.field.font_pt * px_per_pt)
    else
        @max(6.0, @as(f64, r.h) * 0.62);
    if (@abs(font_px - self.font_px) > 0.01) if (self.css) |css| {
        self.font_px = font_px;
        var rule: [96:0]u8 = @splat(0);
        _ = std.fmt.bufPrint(&rule, ".tpz-field-{x} {{ font-size: {d:.3}px; }}", .{ @intFromPtr(self), font_px }) catch unreachable;
        c.gtk_css_provider_load_from_string(css, &rule);
    };
    // Never below the box's minimum size, or GTK warns; it may spill past a small field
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

pub fn contains(self: *const FieldEditor, x: f64, y: f64) bool {
    const box = self.box orelse return false;
    const canvas = self.canvas orelse return false;
    if (c.gtk_widget_get_child_visible(box) == 0) return false;
    var b: c.graphene_rect_t = undefined;
    if (c.gtk_widget_compute_bounds(box, canvas, &b) == 0) return false;
    return x >= b.origin.x and x <= b.origin.x + b.size.width and
        y >= b.origin.y and y <= b.origin.y + b.size.height;
}

/// Close the editor and return its text; null if not open or out of memory
pub fn finish(self: *FieldEditor, allocator: Allocator) ?Committed {
    if (!self.isActive()) return null;
    const field = self.field;
    const initial = self.initial orelse "";
    const now: [:0]const u8 = if (self.entry) |e|
        std.mem.span(c.gtk_editable_get_text(ui.cast(*c.GtkEditable, e)))
    else if (self.drop_down) |d| blk: {
        const shown = c.gtk_drop_down_get_selected(ui.cast(*c.GtkDropDown, d));
        // A value not among the entries stays until another is chosen
        if (shown == self.start_entry) break :blk initial;
        if (shown == 0) break :blk "";
        const i: usize = shown - 1;
        break :blk if (i < self.options.len) self.options[i].value else initial;
    } else initial;
    const result: ?Committed = if (allocator.dupeSentinel(u8, now, 0)) |text| .{
        .field = field,
        .text = text,
        .modified = !std.mem.eql(u8, now, initial),
    } else |_| null;
    self.cancel(allocator, true);
    return result;
}

/// Pass `detach` false when the canvas is being destroyed
pub fn cancel(self: *FieldEditor, allocator: Allocator, detach: bool) void {
    const box = self.box orelse return;
    if (self.initial) |s| allocator.free(s);
    Document.freeChoiceOptions(allocator, self.options);
    if (self.css) |css| {
        c.gtk_style_context_remove_provider_for_display(c.gtk_widget_get_display(box), ui.cast(*c.GtkStyleProvider, css));
        c.g_object_unref(css);
    }
    if (detach) if (self.canvas) |canvas| {
        const root = c.gtk_widget_get_root(box);
        const focus = if (root) |r| c.gtk_root_get_focus(r) else null;
        if (focus) |f| if (f == box or c.gtk_widget_is_ancestor(f, box) != 0) {
            _ = c.gtk_widget_grab_focus(canvas);
        };
        Canvas.setOverlay(canvas, null, null, null);
    };
    // May run inside the box's own key handler, so release it later
    ui.unrefLater(box);
    self.* = .{ .canvas = self.canvas };
}

fn onClear(_: *c.GSimpleAction, _: ?*c.GVariant, data: ?*anyopaque) callconv(.c) void {
    const self = ui.cast(*FieldEditor, data.?);
    const entry = self.entry orelse return;
    c.gtk_editable_set_text(ui.cast(*c.GtkEditable, entry), "");
    self.grabFocus();
}

fn onSelected(_: *c.GtkDropDown, _: ?*c.GParamSpec, data: ?*anyopaque) callconv(.c) void {
    const self = ui.cast(*FieldEditor, data.?);
    if (self.on_action) |f| f(self.owner, .done);
}

fn onKeyPressed(
    _: *c.GtkEventControllerKey,
    keyval: c.guint,
    _: c.guint,
    state: c.GdkModifierType,
    userdata: ?*anyopaque,
) callconv(.c) c.gboolean {
    const self: *FieldEditor = ui.cast(*FieldEditor, userdata orelse return 0);
    const shift = state & c.GDK_SHIFT_MASK != 0;
    const action: Action = switch (keyval) {
        c.GDK_KEY_Tab => if (shift) .previous else .next,
        c.GDK_KEY_ISO_Left_Tab => .previous,
        // Enter opens a drop-down
        c.GDK_KEY_Return, c.GDK_KEY_KP_Enter => if (self.field.kind == .choice) return 0 else .done,
        c.GDK_KEY_Escape => .cancel,
        c.GDK_KEY_space => if (self.field.kind == .toggle) .toggle else return 0,
        else => return 0,
    };
    if (self.on_action) |f| f(self.owner, action);
    return 1;
}
