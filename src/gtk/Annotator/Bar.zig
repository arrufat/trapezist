//! Annotation toolbar: tools, the current tool's options, undo, redo and save. In a narrow
//! window it sits at the bottom with options on their own row and no Save button.

const std = @import("std");
const c = @import("c");
const ui = @import("../ui.zig");
const i18n = @import("../i18n.zig");
const tr = i18n.tr;
const MarkupPicker = @import("MarkupPicker.zig");
const Document = @import("core").Document;
const FreeTextFont = Document.FreeTextFont;
const Bar = @This();

/// In the bar's order, `tool_groups` long each
pub const Tool = enum(u8) { select, select_area, highlight, note, caret, freetext, ink, shape, image, edit_text, redact };

/// Selecting; commenting on the text; adding to the page; changing the page itself
const tool_groups = [_]usize{ 2, 3, 4, 2 };

comptime {
    var n: usize = 0;
    for (tool_groups) |g| n += g;
    std.debug.assert(n == std.enums.values(Tool).len);
}

/// No toggle of a group active
const NONE: c.guint = std.math.maxInt(c.guint);

/// In FreeTextFont's order
const font_families = [_][*:0]const u8{ i18n.mark("Sans"), i18n.mark("Serif"), i18n.mark("Mono") };

comptime {
    std.debug.assert(font_families.len == std.enums.values(FreeTextFont).len);
}

pub const Event = union(enum) {
    tool: Tool,
    color: [3]f32,
    markup: Document.Markup,
    shape: Document.Shape,
    font: struct { family: FreeTextFont, size: f32 },
    stroke_width: f32,
    /// Valid during the call only
    overlay_text: [:0]const u8,
    overlay_repeat: bool,
    change_image,
    apply_redactions,
    undo,
    redo,
    save,
};

revealer: *c.GtkWidget,
/// Annotate toggle for the header bar; the window listens to it
toggle: *c.GtkToggleButton,
/// One linked set per `tool_groups`, one tool active among all
tools: [tool_groups.len]*c.AdwToggleGroup,
/// Tools, and the options unless narrow
main_row: *c.GtkBox,
separator: *c.GtkWidget,
/// In `main_row` after `separator`, or in `options_row` when narrow
options: *c.GtkWidget,
/// Holds the options above `main_row` when narrow
options_row: *c.GtkBox,
narrow: bool = false,
has_options: bool = false,
color_btn: *c.GtkWidget,
markup_group: *c.AdwToggleGroup,
shape_group: *c.AdwToggleGroup,
font_box: *c.GtkWidget,
font_family: *c.GtkDropDown,
font_size: *c.GtkSpinButton,
width_spin: *c.GtkSpinButton,
apply_btn: *c.GtkWidget,
/// Redact only: text drawn on the areas once applied
overlay_entry: *c.GtkWidget,
/// Redact only: the text repeated to fill the areas
repeat_btn: *c.GtkWidget,
/// For a selected picture
change_image_btn: *c.GtkWidget,
undo_btn: *c.GtkWidget,
redo_btn: *c.GtkWidget,
save_btn: *c.GtkWidget,
/// Set while setters change widgets, so they don't emit events
updating: bool = false,
on_event: *const fn (?*anyopaque, Event) void,
userdata: ?*anyopaque,

/// Icon and tooltip, marked with `i18n.mark`
const ToggleSpec = struct { [*:0]const u8, [*:0]const u8 };

/// In `Tool` order
const tool_specs = [_]ToggleSpec{
    .{ "pointer-symbolic", i18n.mark("Select") },
    .{ "select-area-symbolic", i18n.mark("Select Area") },
    .{ "marker-symbolic", i18n.mark("Highlight") },
    .{ "sticky-note-symbolic", i18n.mark("Add Note") },
    .{ "insert-caret-symbolic", i18n.mark("Insertion Mark") },
    .{ "insert-text-symbolic", i18n.mark("Add Text") },
    .{ "document-edit-symbolic", i18n.mark("Draw") },
    .{ "shapes-symbolic", i18n.mark("Draw Shapes") },
    .{ "image-x-generic-symbolic", i18n.mark("Add Image") },
    .{ "text-editor-symbolic", i18n.mark("Edit Text") },
    .{ "redact-symbolic", i18n.mark("Redact") },
};

/// In `Document.Shape` order
const shape_specs = [_]ToggleSpec{
    .{ "shape-arrow-symbolic", i18n.mark("Arrow") },
    .{ "shape-rectangle-symbolic", i18n.mark("Rectangle") },
    .{ "shape-ellipse-symbolic", i18n.mark("Ellipse") },
    .{ "shape-polygon-symbolic", i18n.mark("Polygon") },
};

/// In `Document.Markup` order
const markup_specs = blk: {
    var specs: [MarkupPicker.kinds.values.len]ToggleSpec = undefined;
    for (&specs, MarkupPicker.kinds.values) |*s, k| s.* = .{ k.icon, k.name };
    break :blk specs;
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

    var tools: [tool_groups.len]*c.AdwToggleGroup = undefined;
    var start: usize = 0;
    for (&tools, tool_groups, 0..) |*group, len, i| {
        group.* = toggleGroup(tool_specs[start..][0..len]);
        if (i > 0) c.adw_toggle_group_set_active(group.*, NONE);
        c.gtk_box_append(box, ui.cast(*c.GtkWidget, group.*));
        start += len;
    }
    const separator = c.gtk_separator_new(c.GTK_ORIENTATION_VERTICAL);
    c.gtk_box_append(box, separator);

    // Only this part of the bar changes with the tool
    const options_w = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 6);
    const options = ui.cast(*c.GtkBox, options_w);
    c.gtk_box_append(box, options_w);

    const cdlg = c.gtk_color_dialog_new();
    c.gtk_color_dialog_set_with_alpha(cdlg, 0);
    const color_btn = c.gtk_color_dialog_button_new(cdlg);
    c.gtk_widget_set_tooltip_text(color_btn, tr("Annotation Color"));
    const init_col: c.GdkRGBA = .{ .red = 1.0, .green = 0.92, .blue = 0.25, .alpha = 1.0 };
    c.gtk_color_dialog_button_set_rgba(ui.cast(*c.GtkColorDialogButton, color_btn), &init_col);
    c.gtk_box_append(options, color_btn);

    const markup_group = toggleGroup(&markup_specs);
    c.gtk_box_append(options, ui.cast(*c.GtkWidget, markup_group));

    const shape_group = toggleGroup(&shape_specs);
    c.gtk_box_append(options, ui.cast(*c.GtkWidget, shape_group));

    const font_box = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 4);
    var family_names: [font_families.len + 1]?[*:0]const u8 = undefined;
    for (family_names[0..font_families.len], font_families) |*n, f| n.* = tr(f);
    family_names[font_families.len] = null;
    const font_family = c.gtk_drop_down_new_from_strings(@ptrCast(&family_names));
    c.gtk_widget_set_tooltip_text(font_family, tr("Font"));
    c.gtk_box_append(ui.cast(*c.GtkBox, font_box), font_family);
    const font_size = c.gtk_spin_button_new_with_range(6.0, 300.0, 1.0);
    c.gtk_spin_button_set_value(ui.cast(*c.GtkSpinButton, font_size), 12.0);
    c.gtk_widget_set_tooltip_text(font_size, tr("Font Size"));
    c.gtk_box_append(ui.cast(*c.GtkBox, font_box), font_size);
    c.gtk_box_append(options, font_box);

    const width_spin = c.gtk_spin_button_new_with_range(0.5, 12.0, 0.5);
    c.gtk_spin_button_set_value(ui.cast(*c.GtkSpinButton, width_spin), 2.0);
    c.gtk_spin_button_set_digits(ui.cast(*c.GtkSpinButton, width_spin), 1);
    c.gtk_widget_set_tooltip_text(width_spin, tr("Line Width"));
    c.gtk_box_append(options, width_spin);

    const overlay_entry = c.gtk_entry_new();
    c.gtk_entry_set_placeholder_text(ui.cast(*c.GtkEntry, overlay_entry), tr("Overlay Text"));
    c.gtk_widget_set_tooltip_text(overlay_entry, tr("Text Shown on Redacted Areas"));
    c.gtk_editable_set_width_chars(ui.cast(*c.GtkEditable, overlay_entry), 12);
    c.gtk_entry_set_max_length(ui.cast(*c.GtkEntry, overlay_entry), OVERLAY_MAX_CHARS);
    c.gtk_box_append(options, overlay_entry);
    const repeat_btn = ui.iconToggle("media-playlist-repeat-symbolic", tr("Repeat Text to Fill the Area"));
    c.gtk_box_append(options, repeat_btn);

    const apply_btn = c.gtk_button_new_with_label(tr("Apply"));
    c.gtk_widget_add_css_class(apply_btn, "destructive-action");
    c.gtk_box_append(options, apply_btn);

    const change_image_btn = c.gtk_button_new_with_label(tr("Change Image…"));
    c.gtk_box_append(options, change_image_btn);

    const undo_box = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 0);
    c.gtk_widget_add_css_class(undo_box, "linked");
    // Pushes Save to the right end
    c.gtk_widget_set_hexpand(undo_box, 1);
    c.gtk_widget_set_halign(undo_box, c.GTK_ALIGN_END);
    const undo_btn = ui.iconButton("edit-undo-symbolic", tr("Undo"), &.{});
    const redo_btn = ui.iconButton("edit-redo-symbolic", tr("Redo"), &.{});
    c.gtk_box_append(ui.cast(*c.GtkBox, undo_box), undo_btn);
    c.gtk_box_append(ui.cast(*c.GtkBox, undo_box), redo_btn);
    c.gtk_box_append(box, undo_box);

    const save_btn = ui.iconButton("document-save-symbolic", tr("Save PDF"), &.{});
    c.gtk_box_append(box, save_btn);
    for ([_]*c.GtkWidget{ undo_btn, redo_btn, save_btn }) |b| c.gtk_widget_set_sensitive(b, 0);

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

    const toggle = ui.iconToggle("document-edit-symbolic", tr("Annotate"));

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
        .width_spin = ui.cast(*c.GtkSpinButton, width_spin),
        .apply_btn = apply_btn,
        .overlay_entry = overlay_entry,
        .repeat_btn = repeat_btn,
        .change_image_btn = change_image_btn,
        .undo_btn = undo_btn,
        .redo_btn = redo_btn,
        .save_btn = save_btn,
        .on_event = on_event,
        .userdata = userdata,
    };
    self.showOptions(.select);
    self.setRevealed(false);

    for (tools) |group| ui.connect(group, "notify::active", &onToolNotify, self);
    ui.connect(color_btn, "notify::rgba", &onColorNotify, self);
    ui.connect(markup_group, "notify::active", &onMarkupNotify, self);
    ui.connect(shape_group, "notify::active", &onShapeNotify, self);
    ui.connect(font_family, "notify::selected", &onFontNotify, self);
    ui.connect(font_size, "value-changed", &onFontSizeChanged, self);
    ui.connect(width_spin, "value-changed", &onStrokeWidthChanged, self);
    ui.connect(overlay_entry, "changed", &onOverlayChanged, self);
    ui.connect(repeat_btn, "toggled", &onRepeatToggled, self);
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

pub fn widget(self: *const Bar) *c.GtkWidget {
    return self.revealer;
}

pub fn setRevealed(self: *Bar, revealed: bool) void {
    c.gtk_revealer_set_reveal_child(ui.cast(*c.GtkRevealer, self.revealer), @intFromBool(revealed));
}

/// Narrow: at the bottom, options on a row above the tools, no Save. Wide: one row at the top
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
    c.gtk_widget_set_visible(self.save_btn, @intFromBool(!narrow));
    self.syncOptionsRow();
}

/// The options shown below the tools when narrow, else after the separator, which goes
/// with them when there are none
fn syncOptionsRow(self: *Bar) void {
    c.gtk_widget_set_visible(ui.cast(*c.GtkWidget, self.options_row), @intFromBool(self.narrow and self.has_options));
    c.gtk_widget_set_visible(self.separator, @intFromBool(!self.narrow and self.has_options));
}

pub fn setTool(self: *Bar, tool: Tool) void {
    self.updating = true;
    defer self.updating = false;
    var start: usize = 0;
    for (self.tools, tool_groups) |group, len| {
        const i = @as(usize, @backingInt(tool)) -% start;
        c.adw_toggle_group_set_active(group, if (i < len) @intCast(i) else NONE);
        start += len;
    }
    self.showOptions(tool);
}

/// Show the options for `kind` without changing the tool, e.g. for a selected annotation
pub fn showOptions(self: *Bar, kind: Tool) void {
    c.gtk_widget_set_visible(self.color_btn, @intFromBool(kind != .select and kind != .select_area and kind != .edit_text and kind != .image));
    c.gtk_widget_set_tooltip_text(self.color_btn, if (kind == .redact) tr("Redaction Color") else tr("Annotation Color"));
    c.gtk_widget_set_visible(ui.cast(*c.GtkWidget, self.markup_group), @intFromBool(kind == .highlight));
    // Shape choice is only for the Shapes tool, not a selected shape
    const shapes_tool = self.activeTool() == .shape;
    c.gtk_widget_set_visible(ui.cast(*c.GtkWidget, self.shape_group), @intFromBool(kind == .shape and shapes_tool));
    c.gtk_widget_set_visible(self.font_box, @intFromBool(kind == .freetext));
    c.gtk_widget_set_visible(ui.cast(*c.GtkWidget, self.width_spin), @intFromBool(kind == .ink or kind == .shape));
    c.gtk_widget_set_visible(self.apply_btn, @intFromBool(kind == .redact));
    c.gtk_widget_set_visible(self.overlay_entry, @intFromBool(kind == .redact));
    c.gtk_widget_set_visible(self.repeat_btn, @intFromBool(kind == .redact));
    c.gtk_widget_set_visible(self.change_image_btn, 0);
    self.has_options = kind != .select and kind != .select_area and kind != .edit_text and kind != .image;
    self.syncOptionsRow();
}

/// Call after `showOptions`
pub fn showChangeImage(self: *Bar) void {
    c.gtk_widget_set_visible(self.change_image_btn, 1);
    self.has_options = true;
    self.syncOptionsRow();
}

/// Longest overlay text the entry takes
pub const OVERLAY_MAX_CHARS = 120;

/// Leaves the entry, and where its cursor is, alone when it already shows `text`
pub fn setOverlayText(self: *Bar, text: [:0]const u8) void {
    const editable = ui.cast(*c.GtkEditable, self.overlay_entry);
    if (std.mem.eql(u8, std.mem.span(c.gtk_editable_get_text(editable)), text)) return;
    self.updating = true;
    defer self.updating = false;
    c.gtk_editable_set_text(editable, text.ptr);
}

pub fn setOverlayRepeat(self: *Bar, repeat: bool) void {
    self.updating = true;
    defer self.updating = false;
    c.gtk_toggle_button_set_active(ui.cast(*c.GtkToggleButton, self.repeat_btn), @intFromBool(repeat));
}

pub fn setColor(self: *Bar, rgb: [3]f32) void {
    self.updating = true;
    defer self.updating = false;
    const rgba: c.GdkRGBA = .{ .red = rgb[0], .green = rgb[1], .blue = rgb[2], .alpha = 1.0 };
    c.gtk_color_dialog_button_set_rgba(ui.cast(*c.GtkColorDialogButton, self.color_btn), &rgba);
}

pub fn setShape(self: *Bar, shape: Document.Shape) void {
    self.updating = true;
    defer self.updating = false;
    c.adw_toggle_group_set_active(self.shape_group, @backingInt(shape));
}

pub fn setMarkup(self: *Bar, markup: Document.Markup) void {
    self.updating = true;
    defer self.updating = false;
    c.adw_toggle_group_set_active(self.markup_group, @backingInt(markup));
}

pub fn setFont(self: *Bar, family: FreeTextFont, size_pt: f32) void {
    self.updating = true;
    defer self.updating = false;
    c.gtk_drop_down_set_selected(self.font_family, @backingInt(family));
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
        .family = @fromBackingInt(@intCast(c.gtk_drop_down_get_selected(self.font_family))),
        .size = @floatCast(c.gtk_spin_button_get_value(self.font_size)),
    } });
}

/// Bigger steps at bigger sizes
fn updateFontSizeStep(spin: *c.GtkSpinButton) void {
    const v = c.gtk_spin_button_get_value(spin);
    const step: f64 = if (v < 24.0) 1.0 else if (v < 48.0) 2.0 else if (v < 96.0) 4.0 else 12.0;
    c.gtk_spin_button_set_increments(spin, step, step * 5.0);
}

/// The tool active in whichever group has one
fn activeTool(self: *const Bar) Tool {
    var start: usize = 0;
    for (self.tools, tool_groups) |group, len| {
        const i = c.adw_toggle_group_get_active(group);
        if (i < len) return std.enums.fromInt(Tool, start + i) orelse .select;
        start += len;
    }
    return .select;
}

fn onToolNotify(group: *c.AdwToggleGroup, _: ?*c.GParamSpec, data: ?*anyopaque) callconv(.c) void {
    const self = ui.cast(*Bar, data.?);
    if (self.updating) return;
    // Another group's tool taken: the one picked clears this group
    if (c.adw_toggle_group_get_active(group) == NONE) return;
    self.updating = true;
    for (self.tools) |other| if (other != group) c.adw_toggle_group_set_active(other, NONE);
    self.updating = false;
    const tool = self.activeTool();
    self.showOptions(tool);
    self.emit(.{ .tool = tool });
}


fn onColorNotify(btn: *c.GtkColorDialogButton, _: ?*c.GParamSpec, data: ?*anyopaque) callconv(.c) void {
    const rgba = c.gtk_color_dialog_button_get_rgba(btn) orelse return;
    ui.cast(*Bar, data.?).emit(.{ .color = .{ rgba.*.red, rgba.*.green, rgba.*.blue } });
}

fn onOverlayChanged(editable: *c.GtkEditable, data: ?*anyopaque) callconv(.c) void {
    ui.cast(*Bar, data.?).emit(.{ .overlay_text = std.mem.span(c.gtk_editable_get_text(editable)) });
}

fn onRepeatToggled(btn: *c.GtkToggleButton, data: ?*anyopaque) callconv(.c) void {
    ui.cast(*Bar, data.?).emit(.{ .overlay_repeat = c.gtk_toggle_button_get_active(btn) != 0 });
}

fn onMarkupNotify(group: *c.AdwToggleGroup, _: ?*c.GParamSpec, data: ?*anyopaque) callconv(.c) void {
    const index = c.adw_toggle_group_get_active(group);
    if (index >= markup_specs.len) return;
    ui.cast(*Bar, data.?).emit(.{ .markup = @fromBackingInt(@as(u8, @intCast(index))) });
}

fn onShapeNotify(group: *c.AdwToggleGroup, _: ?*c.GParamSpec, data: ?*anyopaque) callconv(.c) void {
    const index = c.adw_toggle_group_get_active(group);
    if (index >= shape_specs.len) return;
    ui.cast(*Bar, data.?).emit(.{ .shape = @fromBackingInt(@as(u8, @intCast(index))) });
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

/// The first active
fn toggleGroup(specs: []const ToggleSpec) *c.AdwToggleGroup {
    const group = ui.cast(*c.AdwToggleGroup, c.adw_toggle_group_new());
    for (specs) |spec| {
        const t = c.adw_toggle_new();
        c.adw_toggle_set_icon_name(t, spec[0]);
        c.adw_toggle_set_tooltip(t, tr(spec[1]));
        c.adw_toggle_group_add(group, t);
    }
    c.adw_toggle_group_set_active(group, 0);
    return group;
}

fn buttonHandler(comptime event: Event) fn (*c.GtkButton, ?*anyopaque) callconv(.c) void {
    return struct {
        fn cb(_: *c.GtkButton, data: ?*anyopaque) callconv(.c) void {
            ui.cast(*Bar, data.?).on_event(ui.cast(*Bar, data.?).userdata, event);
        }
    }.cb;
}
