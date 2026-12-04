//! The annotation toolbar, under the header bar (or at the bottom of a narrow window), which
//! the Annotate toggle in the header bar reveals: the tools on the left, the options of the
//! one in use in the middle, undo, redo and save on the right. In a narrow window the
//! options take a row of their own above the tools, and Save is left to the menu.

const std = @import("std");
const c = @import("c");
const ui = @import("../ui.zig");
const Bar = @This();

pub const Tool = enum(u8) { select, highlight, freetext, note, caret, edit_text, ink, shape, image, redact };

/// The PDF standard fonts MuPDF draws text annotations with, in the font menu's order
pub const font_families = [_][*:0]const u8{ "Sans", "Serif", "Mono" };

pub const Event = union(enum) {
    tool: Tool,
    color: [3]f32,
    /// How the Highlight tool marks text, in the order of `markup_specs`
    markup: u8,
    /// What the Shapes tool draws, in the order of `shape_specs`
    shape: u8,
    /// `family` indexes `font_families`
    font: struct { family: usize, size: f32 },
    stroke_width: f32,
    change_image,
    apply_redactions,
    undo,
    redo,
    save,
};

/// The bar, a revealer the window adds to its toolbar view
revealer: *c.GtkWidget,
/// The Annotate toggle, for the header bar: shows and hides the bar; the window listens to it
toggle: *c.GtkToggleButton,
tools: *c.AdwToggleGroup,
/// The row with the tools, and the options unless narrow
main_row: *c.GtkBox,
separator: *c.GtkWidget,
/// The options of the tool in use, in `main_row` after `separator`, or in `options_row`
options: *c.GtkWidget,
/// Above `main_row` in a narrow window, holding the options
options_row: *c.GtkBox,
narrow: bool = false,
/// Whether the options shown are any at all
has_options: bool = false,
color_btn: *c.GtkWidget,
/// How the Highlight tool marks text
markup_group: *c.AdwToggleGroup,
/// What the Shapes tool draws
shape_group: *c.AdwToggleGroup,
font_box: *c.GtkWidget,
font_family: *c.GtkDropDown,
font_size: *c.GtkSpinButton,
width_box: *c.GtkWidget,
width_spin: *c.GtkSpinButton,
apply_btn: *c.GtkWidget,
/// For a selected picture
change_image_btn: *c.GtkWidget,
undo_btn: *c.GtkWidget,
redo_btn: *c.GtkWidget,
save_btn: *c.GtkWidget,
/// Set while the setters below change the widgets, so they don't report back
updating: bool = false,
on_event: *const fn (?*anyopaque, Event) void,
userdata: ?*anyopaque,

const tool_specs = [_]struct { [*:0]const u8, [*:0]const u8, [*:0]const u8 }{
    .{ "pointer-symbolic", "select", "Select" },
    .{ "marker-symbolic", "highlight", "Highlight" },
    .{ "insert-text-symbolic", "text", "Add Text" },
    .{ "sticky-note-symbolic", "note", "Add Note" },
    .{ "insert-caret-symbolic", "caret", "Mark Insertion" },
    .{ "text-editor-symbolic", "edit-text", "Edit Text" },
    .{ "document-edit-symbolic", "draw", "Draw" },
    .{ "shapes-symbolic", "shapes", "Draw Shapes" },
    .{ "image-x-generic-symbolic", "image", "Add Image" },
    .{ "redact-symbolic", "redact", "Redact" },
};

/// What the Shapes tool draws, in the order of `Document.Shape`
const shape_specs = [_]struct { [*:0]const u8, [*:0]const u8 }{
    .{ "shape-arrow-symbolic", "Arrow" },
    .{ "shape-rectangle-symbolic", "Rectangle" },
    .{ "shape-ellipse-symbolic", "Ellipse" },
    .{ "shape-polygon-symbolic", "Polygon: click each corner, double-click to close" },
};

/// The ways the Highlight tool marks text, in the order of `Document.Markup`
const markup_specs = [_]struct { [*:0]const u8, [*:0]const u8 }{
    .{ "marker-symbolic", "Highlight" },
    .{ "format-text-strikethrough-symbolic", "Strike Out" },
    .{ "format-text-underline-symbolic", "Underline" },
    .{ "tools-check-spelling-symbolic", "Squiggly Underline" },
};

pub fn create(on_event: *const fn (?*anyopaque, Event) void, userdata: ?*anyopaque) !*Bar {
    const self = try std.heap.c_allocator.create(Bar);

    const revealer = c.gtk_revealer_new();
    c.gtk_revealer_set_transition_type(ui.cast(*c.GtkRevealer, revealer), c.GTK_REVEALER_TRANSITION_TYPE_SLIDE_DOWN);

    const box_w = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 6);
    const box = ui.cast(*c.GtkBox, box_w);
    c.gtk_widget_add_css_class(box_w, "toolbar");
    const options_row_w = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 6);
    c.gtk_widget_add_css_class(options_row_w, "toolbar");
    c.gtk_widget_set_halign(options_row_w, c.GTK_ALIGN_CENTER);
    c.gtk_widget_set_visible(options_row_w, 0);

    const tools = ui.cast(*c.AdwToggleGroup, c.adw_toggle_group_new());
    for (tool_specs) |spec| {
        const t = c.adw_toggle_new();
        c.adw_toggle_set_icon_name(t, spec[0]);
        c.adw_toggle_set_name(t, spec[1]);
        c.adw_toggle_set_tooltip(t, spec[2]);
        c.adw_toggle_group_add(tools, t);
    }
    c.adw_toggle_group_set_active(tools, 0);
    c.gtk_box_append(box, ui.cast(*c.GtkWidget, tools));
    const separator = c.gtk_separator_new(c.GTK_ORIENTATION_VERTICAL);
    c.gtk_box_append(box, separator);

    // The options of the tool in use; only this part of the bar changes
    const options_w = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 6);
    const options = ui.cast(*c.GtkBox, options_w);
    c.gtk_box_append(box, options_w);

    const cdlg = c.gtk_color_dialog_new();
    c.gtk_color_dialog_set_with_alpha(cdlg, 0);
    const color_btn = c.gtk_color_dialog_button_new(cdlg);
    c.gtk_widget_set_tooltip_text(color_btn, "Annotation Color");
    const init_col: c.GdkRGBA = .{ .red = 1.0, .green = 0.92, .blue = 0.25, .alpha = 1.0 };
    c.gtk_color_dialog_button_set_rgba(ui.cast(*c.GtkColorDialogButton, color_btn), &init_col);
    c.gtk_box_append(options, color_btn);

    const markup_group = ui.cast(*c.AdwToggleGroup, c.adw_toggle_group_new());
    for (markup_specs) |spec| {
        const t = c.adw_toggle_new();
        c.adw_toggle_set_icon_name(t, spec[0]);
        c.adw_toggle_set_tooltip(t, spec[1]);
        c.adw_toggle_group_add(markup_group, t);
    }
    c.adw_toggle_group_set_active(markup_group, 0);
    c.gtk_box_append(options, ui.cast(*c.GtkWidget, markup_group));

    const shape_group = ui.cast(*c.AdwToggleGroup, c.adw_toggle_group_new());
    for (shape_specs) |spec| {
        const t = c.adw_toggle_new();
        c.adw_toggle_set_icon_name(t, spec[0]);
        c.adw_toggle_set_tooltip(t, spec[1]);
        c.adw_toggle_group_add(shape_group, t);
    }
    c.adw_toggle_group_set_active(shape_group, 0);
    c.gtk_box_append(options, ui.cast(*c.GtkWidget, shape_group));

    const font_box = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 4);
    const family_names = font_families ++ [_]?[*:0]const u8{null};
    const font_family = c.gtk_drop_down_new_from_strings(@ptrCast(&family_names));
    c.gtk_widget_set_tooltip_text(font_family, "Font");
    c.gtk_box_append(ui.cast(*c.GtkBox, font_box), font_family);
    const font_size = c.gtk_spin_button_new_with_range(6.0, 300.0, 1.0);
    c.gtk_spin_button_set_value(ui.cast(*c.GtkSpinButton, font_size), 12.0);
    c.gtk_widget_set_tooltip_text(font_size, "Font Size (pt)");
    c.gtk_box_append(ui.cast(*c.GtkBox, font_box), font_size);
    c.gtk_box_append(options, font_box);

    const width_box = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 4);
    const width_spin = c.gtk_spin_button_new_with_range(0.5, 12.0, 0.5);
    c.gtk_spin_button_set_value(ui.cast(*c.GtkSpinButton, width_spin), 2.0);
    c.gtk_spin_button_set_digits(ui.cast(*c.GtkSpinButton, width_spin), 1);
    c.gtk_widget_set_tooltip_text(width_spin, "Stroke Width (pt)");
    c.gtk_box_append(ui.cast(*c.GtkBox, width_box), width_spin);
    c.gtk_box_append(options, width_box);

    const apply_btn = c.gtk_button_new_with_label("Apply");
    c.gtk_widget_add_css_class(apply_btn, "destructive-action");
    c.gtk_widget_set_tooltip_text(apply_btn, "Apply Redactions");
    c.gtk_box_append(options, apply_btn);

    const change_image_btn = c.gtk_button_new_with_label("Change Image…");
    c.gtk_box_append(options, change_image_btn);

    const undo_box = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 0);
    c.gtk_widget_add_css_class(undo_box, "linked");
    // Pushes itself and Save to the right end
    c.gtk_widget_set_hexpand(undo_box, 1);
    c.gtk_widget_set_halign(undo_box, c.GTK_ALIGN_END);
    const undo_btn = iconButton("edit-undo-symbolic", "Undo (Ctrl+Z)");
    const redo_btn = iconButton("edit-redo-symbolic", "Redo (Ctrl+Shift+Z)");
    c.gtk_box_append(ui.cast(*c.GtkBox, undo_box), undo_btn);
    c.gtk_box_append(ui.cast(*c.GtkBox, undo_box), redo_btn);
    c.gtk_box_append(box, undo_box);

    const save_btn = iconButton("document-save-symbolic", "Save PDF (Ctrl+S)");
    c.gtk_box_append(box, save_btn);

    // Scrolls sideways when the window is narrower than the toolbar
    const scroller = c.gtk_scrolled_window_new();
    const sw = ui.cast(*c.GtkScrolledWindow, scroller);
    c.gtk_scrolled_window_set_policy(sw, c.GTK_POLICY_AUTOMATIC, c.GTK_POLICY_NEVER);
    c.gtk_scrolled_window_set_propagate_natural_height(sw, 1);
    const rows = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 0);
    c.gtk_box_append(ui.cast(*c.GtkBox, rows), options_row_w);
    c.gtk_box_append(ui.cast(*c.GtkBox, rows), box_w);
    c.gtk_scrolled_window_set_child(sw, rows);
    c.gtk_revealer_set_child(ui.cast(*c.GtkRevealer, revealer), scroller);

    const toggle = c.gtk_toggle_button_new();
    c.gtk_button_set_icon_name(ui.cast(*c.GtkButton, toggle), "document-edit-symbolic");
    c.gtk_widget_set_tooltip_text(toggle, "Annotate (e)");

    self.* = .{
        .revealer = revealer,
        .toggle = ui.cast(*c.GtkToggleButton, toggle),
        .tools = tools,
        .main_row = box,
        .separator = separator,
        .options = options_w,
        .options_row = ui.cast(*c.GtkBox, options_row_w),
        .color_btn = color_btn,
        .markup_group = markup_group,
        .shape_group = shape_group,
        .font_box = font_box,
        .font_family = ui.cast(*c.GtkDropDown, font_family),
        .font_size = ui.cast(*c.GtkSpinButton, font_size),
        .width_box = width_box,
        .width_spin = ui.cast(*c.GtkSpinButton, width_spin),
        .apply_btn = apply_btn,
        .change_image_btn = change_image_btn,
        .undo_btn = undo_btn,
        .redo_btn = redo_btn,
        .save_btn = save_btn,
        .on_event = on_event,
        .userdata = userdata,
    };
    self.showOptions(.select);
    self.setRevealed(false);

    ui.connect(tools, "notify::active", &onToolNotify, self);
    ui.connect(color_btn, "notify::rgba", &onColorNotify, self);
    ui.connect(markup_group, "notify::active", &onMarkupNotify, self);
    ui.connect(shape_group, "notify::active", &onShapeNotify, self);
    ui.connect(font_family, "notify::selected", &onFontNotify, self);
    ui.connect(font_size, "value-changed", &onFontSizeChanged, self);
    ui.connect(width_spin, "value-changed", &onStrokeWidthChanged, self);
    ui.connect(apply_btn, "clicked", &buttonHandler(.apply_redactions), self);
    ui.connect(change_image_btn, "clicked", &buttonHandler(.change_image), self);
    ui.connect(undo_btn, "clicked", &buttonHandler(.undo), self);
    ui.connect(redo_btn, "clicked", &buttonHandler(.redo), self);
    ui.connect(save_btn, "clicked", &buttonHandler(.save), self);
    return self;
}

pub fn destroy(self: *Bar) void {
    std.heap.c_allocator.destroy(self);
}

fn iconButton(icon: [*:0]const u8, tip: [*:0]const u8) *c.GtkWidget {
    const btn = c.gtk_button_new_from_icon_name(icon);
    c.gtk_widget_set_tooltip_text(btn, tip);
    c.gtk_widget_set_sensitive(btn, 0);
    return btn;
}

pub fn widget(self: *const Bar) *c.GtkWidget {
    return self.revealer;
}

pub fn setRevealed(self: *Bar, revealed: bool) void {
    c.gtk_revealer_set_reveal_child(ui.cast(*c.GtkRevealer, self.revealer), @intFromBool(revealed));
}

/// Lay the bar out for a narrow window, at its bottom, sliding in from below: the options
/// in a row above the tools, and no Save button. Or else for a wide one, under the header
/// bar, everything in one row.
pub fn setNarrow(self: *Bar, narrow: bool) void {
    c.gtk_revealer_set_transition_type(
        ui.cast(*c.GtkRevealer, self.revealer),
        if (narrow) c.GTK_REVEALER_TRANSITION_TYPE_SLIDE_UP else c.GTK_REVEALER_TRANSITION_TYPE_SLIDE_DOWN,
    );
    if (narrow == self.narrow) return;
    self.narrow = narrow;
    _ = c.g_object_ref(self.options);
    defer c.g_object_unref(self.options);
    if (narrow) {
        c.gtk_box_remove(self.main_row, self.options);
        c.gtk_box_append(self.options_row, self.options);
    } else {
        c.gtk_box_remove(self.options_row, self.options);
        c.gtk_box_insert_child_after(self.main_row, self.options, self.separator);
    }
    c.gtk_widget_set_visible(self.separator, @intFromBool(!narrow));
    c.gtk_widget_set_visible(self.save_btn, @intFromBool(!narrow));
    self.syncOptionsRow();
}

/// The options row shows while narrow, if there are options to show
fn syncOptionsRow(self: *Bar) void {
    c.gtk_widget_set_visible(ui.cast(*c.GtkWidget, self.options_row), @intFromBool(self.narrow and self.has_options));
}

pub fn setTool(self: *Bar, tool: Tool) void {
    self.updating = true;
    defer self.updating = false;
    c.adw_toggle_group_set_active(self.tools, @backingInt(tool));
    self.showOptions(tool);
}

/// Show the options for `kind` without changing the tool, e.g. for a selected annotation.
/// Like the other setters, this doesn't report back.
pub fn showOptions(self: *Bar, kind: Tool) void {
    c.gtk_widget_set_visible(self.color_btn, @intFromBool(kind != .select and kind != .redact and kind != .edit_text and kind != .image));
    c.gtk_widget_set_visible(ui.cast(*c.GtkWidget, self.markup_group), @intFromBool(kind == .highlight));
    c.gtk_widget_set_visible(ui.cast(*c.GtkWidget, self.shape_group), @intFromBool(kind == .shape));
    c.gtk_widget_set_visible(self.font_box, @intFromBool(kind == .freetext));
    c.gtk_widget_set_visible(self.width_box, @intFromBool(kind == .ink or kind == .shape));
    c.gtk_widget_set_visible(self.apply_btn, @intFromBool(kind == .redact));
    c.gtk_widget_set_visible(self.change_image_btn, 0);
    self.has_options = kind != .select and kind != .edit_text and kind != .image;
    self.syncOptionsRow();
}

/// Leave out what the Shapes tool draws, after `showOptions`, for a shape drawn
pub fn hideShapeChoice(self: *Bar) void {
    c.gtk_widget_set_visible(ui.cast(*c.GtkWidget, self.shape_group), 0);
}

/// Offer to change the image of the selected picture, after `showOptions`
pub fn showChangeImage(self: *Bar) void {
    c.gtk_widget_set_visible(self.change_image_btn, 1);
    self.has_options = true;
    self.syncOptionsRow();
}

pub fn setColor(self: *Bar, rgb: [3]f32) void {
    self.updating = true;
    defer self.updating = false;
    const rgba: c.GdkRGBA = .{ .red = rgb[0], .green = rgb[1], .blue = rgb[2], .alpha = 1.0 };
    c.gtk_color_dialog_button_set_rgba(ui.cast(*c.GtkColorDialogButton, self.color_btn), &rgba);
}

/// Show what the Shapes tool draws, `index` in the order of `shape_specs`
pub fn setShape(self: *Bar, index: u8) void {
    self.updating = true;
    defer self.updating = false;
    c.adw_toggle_group_set_active(self.shape_group, index);
}

/// Show how text is marked, `index` in the order of `markup_specs`
pub fn setMarkup(self: *Bar, index: u8) void {
    self.updating = true;
    defer self.updating = false;
    c.adw_toggle_group_set_active(self.markup_group, index);
}

pub fn setFont(self: *Bar, family: usize, size_pt: f32) void {
    self.updating = true;
    defer self.updating = false;
    c.gtk_drop_down_set_selected(self.font_family, @intCast(if (family < font_families.len) family else 0));
    c.gtk_spin_button_set_value(self.font_size, size_pt);
    updateFontSizeStep(self.font_size);
}

pub fn setStrokeWidth(self: *Bar, width_pt: f32) void {
    self.updating = true;
    defer self.updating = false;
    c.gtk_spin_button_set_value(self.width_spin, width_pt);
}

pub fn setDirty(self: *Bar, dirty: bool) void {
    c.gtk_widget_set_sensitive(self.save_btn, @intFromBool(dirty));
    if (dirty) {
        c.gtk_widget_add_css_class(self.save_btn, "suggested-action");
    } else {
        c.gtk_widget_remove_css_class(self.save_btn, "suggested-action");
    }
}

pub fn setUndoRedo(self: *Bar, can_undo: bool, can_redo: bool) void {
    c.gtk_widget_set_sensitive(self.undo_btn, @intFromBool(can_undo));
    c.gtk_widget_set_sensitive(self.redo_btn, @intFromBool(can_redo));
}

fn emit(self: *Bar, event: Event) void {
    if (!self.updating) self.on_event(self.userdata, event);
}

fn emitFont(self: *Bar) void {
    self.emit(.{ .font = .{
        .family = c.gtk_drop_down_get_selected(self.font_family),
        .size = @floatCast(c.gtk_spin_button_get_value(self.font_size)),
    } });
}

/// Bigger steps at bigger sizes, so large text is a few clicks away
fn updateFontSizeStep(spin: *c.GtkSpinButton) void {
    const v = c.gtk_spin_button_get_value(spin);
    const step: f64 = if (v < 24.0) 1.0 else if (v < 48.0) 2.0 else if (v < 96.0) 4.0 else 12.0;
    c.gtk_spin_button_set_increments(spin, step, step * 5.0);
}

fn onToolNotify(group: *c.AdwToggleGroup, _: ?*c.GParamSpec, data: ?*anyopaque) callconv(.c) void {
    const self = ui.cast(*Bar, data.?);
    if (self.updating) return;
    const tool = std.enums.fromInt(Tool, c.adw_toggle_group_get_active(group)) orelse .select;
    self.showOptions(tool);
    self.emit(.{ .tool = tool });
}

fn onColorNotify(btn: *c.GtkColorDialogButton, _: ?*c.GParamSpec, data: ?*anyopaque) callconv(.c) void {
    const rgba = c.gtk_color_dialog_button_get_rgba(btn) orelse return;
    ui.cast(*Bar, data.?).emit(.{ .color = .{ rgba.*.red, rgba.*.green, rgba.*.blue } });
}

fn onMarkupNotify(group: *c.AdwToggleGroup, _: ?*c.GParamSpec, data: ?*anyopaque) callconv(.c) void {
    const index = c.adw_toggle_group_get_active(group);
    if (index >= markup_specs.len) return;
    ui.cast(*Bar, data.?).emit(.{ .markup = @intCast(index) });
}

fn onShapeNotify(group: *c.AdwToggleGroup, _: ?*c.GParamSpec, data: ?*anyopaque) callconv(.c) void {
    const index = c.adw_toggle_group_get_active(group);
    if (index >= shape_specs.len) return;
    ui.cast(*Bar, data.?).emit(.{ .shape = @intCast(index) });
}

fn onFontNotify(_: *c.GtkDropDown, _: ?*c.GParamSpec, data: ?*anyopaque) callconv(.c) void {
    ui.cast(*Bar, data.?).emitFont();
}

fn onFontSizeChanged(spin: *c.GtkSpinButton, data: ?*anyopaque) callconv(.c) void {
    updateFontSizeStep(spin);
    ui.cast(*Bar, data.?).emitFont();
}

fn onStrokeWidthChanged(spin: *c.GtkSpinButton, data: ?*anyopaque) callconv(.c) void {
    ui.cast(*Bar, data.?).emit(.{ .stroke_width = @floatCast(c.gtk_spin_button_get_value(spin)) });
}

fn buttonHandler(comptime event: Event) fn (*c.GtkButton, ?*anyopaque) callconv(.c) void {
    return struct {
        fn cb(_: *c.GtkButton, data: ?*anyopaque) callconv(.c) void {
            ui.cast(*Bar, data.?).on_event(ui.cast(*Bar, data.?).userdata, event);
        }
    }.cb;
}
