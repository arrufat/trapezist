//! Annotation toolbar: tool selector, per-tool options pill/row, undo/redo, and save.

const std = @import("std");
const c = @import("c");
const ui = @import("../ui.zig");
const i18n = @import("../i18n.zig");
const tr = i18n.tr;
const MarkupPicker = @import("MarkupPicker.zig");
const InlineText = @import("InlineText.zig");
const fonts = @import("../fonts.zig");
const installed_fonts = @import("core").installed_fonts;
const Document = @import("core").Document;
const FreeTextFont = Document.FreeTextFont;
const Bar = @This();

/// Annotation tools in toolbar display order.
pub const Tool = enum(u8) { select, select_area, highlight, note, caret, freetext, ink, shape, image, form_field, edit_text, redact };

const tool_groups = [_]usize{ 2, 3, 5, 2 };

comptime {
    var n: usize = 0;
    for (tool_groups) |g| n += g;
    std.debug.assert(n == std.enums.values(Tool).len);
}

const font_families = [_][*:0]const u8{ i18n.mark("Sans"), i18n.mark("Serif"), i18n.mark("Mono") };

comptime {
    std.debug.assert(font_families.len == std.enums.values(FreeTextFont).len);
}

/// User interaction events emitted by the annotation toolbar.
pub const Event = union(enum) {
    tool: Tool,
    color: [3]f32,
    markup: Document.Markup,
    shape: Document.Shape,
    field: Document.FieldKind,
    font: struct { family: FreeTextFont, size: f32 },
    /// Borrowed family name valid only during callback invocation.
    text_family: Document.FontFamily,
    decoration: struct { d: InlineText.Decoration, on: bool },
    highlight: ?[3]f32,
    alignment: Document.Wrap.Alignment,
    spacing: f32,
    list: Document.lists.Kind,
    stroke_width: f32,
    /// Borrowed overlay text valid only during callback invocation.
    overlay_text: [:0]const u8,
    overlay_repeat: bool,
    change_image,
    find_redact,
    apply_redactions,
    undo,
    redo,
    save,
};

revealer: *c.GtkWidget,
strip: *c.GtkWidget,
strip_box: *c.GtkBox = undefined,
pill: *c.GtkWidget,
undo_box: *c.GtkWidget = undefined,
revealed: bool = false,
chrome: bool = true,
built: bool = false,
dirty: bool = false,
can_undo: bool = false,
can_redo: bool = false,
toggle: *c.GtkToggleButton,
tools: [tool_groups.len]*c.GtkWidget = undefined,
tool_btns: [tool_specs.len]*c.GtkWidget = undefined,
main_row: *c.AdwWrapBox = undefined,
options: *c.GtkWidget = undefined,
options_row: *c.GtkBox = undefined,
narrow: bool = false,
has_options: bool = false,
color_btn: *c.GtkWidget = undefined,
color_box: *c.GtkWidget = undefined,
swatches: [swatch_colors.len]*c.GtkWidget = undefined,
markup_group: *c.AdwToggleGroup = undefined,
shape_group: *c.AdwToggleGroup = undefined,
field_group: *c.AdwToggleGroup = undefined,
font_box: *c.GtkWidget = undefined,
font_family: *c.GtkDropDown = undefined,
font_size: *c.GtkSpinButton = undefined,
width_spin: *c.GtkSpinButton = undefined,
text_family: *c.GtkDropDown = undefined,
family_lists: [3]*c.GtkStringList = undefined,
doc_families: []const fonts.DocFamily = &.{},
installed: []const installed_fonts.Family = &.{},
shows_text: bool = false,
decoration_btns: [decoration_specs.len]*c.GtkWidget = undefined,
highlight_btn: *c.GtkWidget = undefined,
highlight_swatches: [MarkupPicker.colors.len]*c.GtkWidget = undefined,
highlight: ?[3]f32 = null,
align_group: *c.AdwToggleGroup = undefined,
spacing_drop: *c.GtkDropDown = undefined,
spacing_list: *c.GtkStringList = undefined,
spacing_values: [spacing_presets.len + 1]f32 = undefined,
spacing_count: usize = 0,
list_btns: [list_specs.len]*c.GtkWidget = undefined,
text_widgets: [5]*c.GtkWidget = undefined,
find_redact_btn: *c.GtkWidget = undefined,
apply_btn: *c.GtkWidget = undefined,
overlay_entry: *c.GtkWidget = undefined,
repeat_btn: *c.GtkWidget = undefined,
change_image_btn: *c.GtkWidget = undefined,
undo_btn: *c.GtkWidget = undefined,
redo_btn: *c.GtkWidget = undefined,
save_btn: *c.GtkWidget = undefined,
updating: bool = false,
on_event: *const fn (?*anyopaque, Event) void,
userdata: ?*anyopaque,

const ToggleSpec = struct { [*:0]const u8, [*:0]const u8 };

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
    .{ "form-fields-symbolic", i18n.mark("Add Form Fields") },
    .{ "text-editor-symbolic", i18n.mark("Edit Text") },
    .{ "redact-symbolic", i18n.mark("Redact") },
};

const shape_specs = [_]ToggleSpec{
    .{ "shape-arrow-symbolic", i18n.mark("Arrow") },
    .{ "shape-rectangle-symbolic", i18n.mark("Rectangle") },
    .{ "shape-ellipse-symbolic", i18n.mark("Ellipse") },
    .{ "shape-polygon-symbolic", i18n.mark("Polygon") },
};

const field_specs = [_]ToggleSpec{
    .{ "field-text-symbolic", i18n.mark("Text Field") },
    .{ "checkbox-checked-symbolic", i18n.mark("Checkbox") },
    .{ "radio-checked-symbolic", i18n.mark("Radio Button") },
    .{ "field-dropdown-symbolic", i18n.mark("Drop-Down List") },
    .{ "field-signature-symbolic", i18n.mark("Signature Field") },
};

const decoration_specs = [_]ToggleSpec{
    .{ "format-text-bold-symbolic", i18n.mark("Bold") },
    .{ "format-text-italic-symbolic", i18n.mark("Italic") },
    .{ "format-text-underline-symbolic", i18n.mark("Underline") },
    .{ "format-text-strikethrough-symbolic", i18n.mark("Strikethrough") },
};

const align_specs = [_]ToggleSpec{
    .{ "format-justify-left-symbolic", i18n.mark("Align Left") },
    .{ "format-justify-center-symbolic", i18n.mark("Center") },
    .{ "format-justify-right-symbolic", i18n.mark("Align Right") },
    .{ "format-justify-fill-symbolic", i18n.mark("Justify") },
};

const list_specs = [_]ToggleSpec{
    .{ "view-list-bullet-symbolic", i18n.mark("Bulleted List") },
    .{ "view-list-ordered-symbolic", i18n.mark("Numbered List") },
};

const spacing_presets = [_]f32{ 1.0, 1.15, 1.5, 2.0 };

const markup_specs = blk: {
    var specs: [MarkupPicker.kinds.values.len]ToggleSpec = undefined;
    for (&specs, MarkupPicker.kinds.values) |*s, k| s.* = .{ k.icon, k.name };
    break :blk specs;
};

/// Construct the toolbar outer shells and defer inner controls until first reveal; free with `destroy`.
pub fn create(on_event: *const fn (?*anyopaque, Event) void, userdata: ?*anyopaque) !*Bar {
    const self = try std.heap.c_allocator.create(Bar);

    const revealer = c.gtk_revealer_new();
    c.gtk_revealer_set_transition_type(ui.cast(*c.GtkRevealer, revealer), c.GTK_REVEALER_TRANSITION_TYPE_SLIDE_UP);

    const strip = c.gtk_revealer_new();
    c.gtk_revealer_set_transition_type(ui.cast(*c.GtkRevealer, strip), c.GTK_REVEALER_TRANSITION_TYPE_SLIDE_LEFT);

    const pill = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 0);
    for ([_][*:0]const u8{ "toolbar", "tpz-floating", "tpz-options" }) |class| c.gtk_widget_add_css_class(pill, class);
    c.gtk_widget_set_halign(pill, c.GTK_ALIGN_CENTER);
    c.gtk_widget_set_valign(pill, c.GTK_ALIGN_START);
    c.gtk_widget_set_margin_top(pill, 12);
    c.gtk_widget_set_visible(pill, 0);

    const toggle = ui.iconToggle("document-edit-symbolic", tr("Annotate"));

    self.* = .{
        .revealer = revealer,
        .strip = strip,
        .pill = pill,
        .toggle = ui.cast(*c.GtkToggleButton, toggle),
        .on_event = on_event,
        .userdata = userdata,
    };
    return self;
}

fn ensureBuilt(self: *Bar) void {
    if (self.built) return;
    self.built = true;

    const box_w = wrapBox();
    const box = ui.cast(*c.AdwWrapBox, box_w);
    c.gtk_widget_add_css_class(box_w, "toolbar");
    const options_row_w = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 6);
    c.gtk_widget_add_css_class(options_row_w, "toolbar");
    c.gtk_widget_set_halign(options_row_w, c.GTK_ALIGN_CENTER);
    c.gtk_widget_set_visible(options_row_w, 0);

    const strip_box_w = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 12);
    c.gtk_widget_add_css_class(strip_box_w, "toolbar");
    var tools: [tool_groups.len]*c.GtkWidget = undefined;
    var tool_btns: [tool_specs.len]*c.GtkWidget = undefined;
    var next: usize = 0;
    for (&tools, tool_groups) |*group, len| {
        group.* = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 0);
        c.gtk_widget_add_css_class(group.*, "linked");
        for (tool_btns[next..][0..len], tool_specs[next..][0..len]) |*btn, spec| {
            btn.* = ui.iconToggle(spec[0], tr(spec[1]));
            if (btn != &tool_btns[0]) c.gtk_toggle_button_set_group(ui.cast(*c.GtkToggleButton, btn.*), ui.cast(*c.GtkToggleButton, tool_btns[0]));
            c.gtk_box_append(ui.cast(*c.GtkBox, group.*), btn.*);
        }
        next += len;
    }
    c.gtk_toggle_button_set_active(ui.cast(*c.GtkToggleButton, tool_btns[0]), 1);

    const options_w = wrapBox();
    const options = ui.cast(*c.AdwWrapBox, options_w);

    const cdlg = c.gtk_color_dialog_new();
    c.gtk_color_dialog_set_with_alpha(cdlg, 0);
    const color_btn = c.gtk_color_dialog_button_new(cdlg);
    c.gtk_widget_set_tooltip_text(color_btn, tr("Annotation Color"));
    const init_col: c.GdkRGBA = .{ .red = 1.0, .green = 0.92, .blue = 0.25, .alpha = 1.0 };
    c.gtk_color_dialog_button_set_rgba(ui.cast(*c.GtkColorDialogButton, color_btn), &init_col);
    const swatch_box = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 0);
    var swatches: [swatch_colors.len]*c.GtkWidget = undefined;
    for (&swatches) |*slot| {
        slot.* = MarkupPicker.swatch(22);
        c.gtk_box_append(ui.cast(*c.GtkBox, swatch_box), c.gtk_widget_get_parent(slot.*));
    }
    const color_box = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 6);
    c.gtk_box_append(ui.cast(*c.GtkBox, color_box), swatch_box);
    c.gtk_box_append(ui.cast(*c.GtkBox, color_box), color_btn);
    c.adw_wrap_box_append(options, color_box);

    const markup_group = toggleGroup(&markup_specs);
    c.adw_wrap_box_append(options, ui.cast(*c.GtkWidget, markup_group));

    const shape_group = toggleGroup(&shape_specs);
    c.adw_wrap_box_append(options, ui.cast(*c.GtkWidget, shape_group));

    const field_group = toggleGroup(&field_specs);
    c.adw_wrap_box_append(options, ui.cast(*c.GtkWidget, field_group));

    const font_box = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 4);
    var family_names: [font_families.len + 1]?[*:0]const u8 = undefined;
    for (family_names[0..font_families.len], font_families) |*n, f| n.* = tr(f);
    family_names[font_families.len] = null;
    const font_family = c.gtk_drop_down_new_from_strings(@ptrCast(&family_names));
    c.gtk_widget_set_tooltip_text(font_family, tr("Font"));
    c.gtk_box_append(ui.cast(*c.GtkBox, font_box), font_family);
    const text_family = familyDropDown();
    c.gtk_box_append(ui.cast(*c.GtkBox, font_box), text_family.widget);
    const font_size = c.gtk_spin_button_new_with_range(6.0, 300.0, 1.0);
    c.gtk_spin_button_set_value(ui.cast(*c.GtkSpinButton, font_size), 12.0);
    c.gtk_widget_set_tooltip_text(font_size, tr("Font Size"));
    c.gtk_box_append(ui.cast(*c.GtkBox, font_box), font_size);
    c.adw_wrap_box_append(options, font_box);

    var decoration_btns: [decoration_specs.len]*c.GtkWidget = undefined;
    const decoration_box = linkedToggles(&decoration_specs, &decoration_btns);
    c.adw_wrap_box_append(options, decoration_box);

    const highlight_btn = c.gtk_menu_button_new();
    c.gtk_menu_button_set_icon_name(ui.cast(*c.GtkMenuButton, highlight_btn), "marker-symbolic");
    c.gtk_widget_set_tooltip_text(highlight_btn, tr("Highlight"));
    const highlight_box = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 0);
    const none_btn = c.gtk_button_new_with_label(tr("None"));
    c.gtk_widget_add_css_class(none_btn, "flat");
    c.gtk_box_append(ui.cast(*c.GtkBox, highlight_box), none_btn);
    var highlight_swatches: [MarkupPicker.colors.len]*c.GtkWidget = undefined;
    for (&highlight_swatches) |*slot| {
        slot.* = MarkupPicker.swatch(22);
        c.gtk_box_append(ui.cast(*c.GtkBox, highlight_box), c.gtk_widget_get_parent(slot.*));
    }
    const highlight_popover = c.gtk_popover_new();
    c.gtk_popover_set_child(ui.cast(*c.GtkPopover, highlight_popover), highlight_box);
    c.gtk_menu_button_set_popover(ui.cast(*c.GtkMenuButton, highlight_btn), highlight_popover);
    c.adw_wrap_box_append(options, highlight_btn);

    const align_group = toggleGroup(&align_specs);
    c.adw_wrap_box_append(options, ui.cast(*c.GtkWidget, align_group));

    const spacing_list = c.gtk_string_list_new(null).?;
    const spacing_drop = c.gtk_drop_down_new(ui.cast(*c.GListModel, spacing_list), null);
    c.gtk_widget_set_tooltip_text(spacing_drop, tr("Line Spacing"));
    c.adw_wrap_box_append(options, spacing_drop);

    var list_btns: [list_specs.len]*c.GtkWidget = undefined;
    const list_box = linkedToggles(&list_specs, &list_btns);
    c.adw_wrap_box_append(options, list_box);

    const width_spin = c.gtk_spin_button_new_with_range(0.5, 12.0, 0.5);
    c.gtk_spin_button_set_value(ui.cast(*c.GtkSpinButton, width_spin), 2.0);
    c.gtk_spin_button_set_digits(ui.cast(*c.GtkSpinButton, width_spin), 1);
    c.gtk_widget_set_tooltip_text(width_spin, tr("Line Width"));
    c.adw_wrap_box_append(options, width_spin);

    const overlay_entry = c.gtk_entry_new();
    c.gtk_entry_set_placeholder_text(ui.cast(*c.GtkEntry, overlay_entry), tr("Overlay Text"));
    c.gtk_widget_set_tooltip_text(overlay_entry, tr("Text Shown on Redacted Areas"));
    c.gtk_editable_set_width_chars(ui.cast(*c.GtkEditable, overlay_entry), 12);
    c.gtk_entry_set_max_length(ui.cast(*c.GtkEntry, overlay_entry), OVERLAY_MAX_CHARS);
    c.adw_wrap_box_append(options, overlay_entry);
    const repeat_btn = ui.iconToggle("media-playlist-repeat-symbolic", tr("Repeat Text to Fill the Area"));
    c.adw_wrap_box_append(options, repeat_btn);

    const find_redact_btn = ui.iconButton("edit-find-symbolic", tr("Find and Redact…"), &.{});
    c.adw_wrap_box_append(options, find_redact_btn);

    const apply_btn = c.gtk_button_new_with_label(tr("Apply"));
    c.gtk_widget_add_css_class(apply_btn, "destructive-action");
    c.adw_wrap_box_append(options, apply_btn);

    const change_image_btn = c.gtk_button_new_with_label(tr("Change Image…"));
    c.adw_wrap_box_append(options, change_image_btn);

    const undo_box = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 0);
    c.gtk_widget_add_css_class(undo_box, "linked");
    const undo_btn = ui.iconButton("edit-undo-symbolic", tr("Undo"), &.{});
    const redo_btn = ui.iconButton("edit-redo-symbolic", tr("Redo"), &.{});
    c.gtk_box_append(ui.cast(*c.GtkBox, undo_box), undo_btn);
    c.gtk_box_append(ui.cast(*c.GtkBox, undo_box), redo_btn);

    const save_btn = ui.iconButton("document-save-symbolic", tr("Save PDF"), &.{});

    c.gtk_widget_add_css_class(strip_box_w, "tpz-tool-column");
    c.gtk_revealer_set_child(ui.cast(*c.GtkRevealer, self.strip), strip_box_w);
    for ([_]*c.GtkWidget{ undo_btn, redo_btn, save_btn }) |b| c.gtk_widget_set_sensitive(b, 0);

    const rows = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 0);
    c.gtk_box_append(ui.cast(*c.GtkBox, rows), options_row_w);
    c.gtk_box_append(ui.cast(*c.GtkBox, rows), box_w);
    c.gtk_revealer_set_child(ui.cast(*c.GtkRevealer, self.revealer), rows);

    self.strip_box = ui.cast(*c.GtkBox, strip_box_w);
    self.undo_box = undo_box;
    self.tools = tools;
    self.tool_btns = tool_btns;
    self.main_row = box;
    self.options = options_w;
    self.options_row = ui.cast(*c.GtkBox, options_row_w);
    self.color_btn = color_btn;
    self.color_box = color_box;
    self.swatches = swatches;
    self.markup_group = markup_group;
    self.shape_group = shape_group;
    self.field_group = field_group;
    self.font_box = font_box;
    self.font_family = ui.cast(*c.GtkDropDown, font_family);
    self.font_size = ui.cast(*c.GtkSpinButton, font_size);
    self.width_spin = ui.cast(*c.GtkSpinButton, width_spin);
    self.text_family = ui.cast(*c.GtkDropDown, text_family.widget);
    self.family_lists = text_family.lists;
    self.decoration_btns = decoration_btns;
    self.highlight_btn = highlight_btn;
    self.highlight_swatches = highlight_swatches;
    self.align_group = align_group;
    self.spacing_drop = ui.cast(*c.GtkDropDown, spacing_drop);
    self.spacing_list = spacing_list;
    self.list_btns = list_btns;
    self.text_widgets = .{ decoration_box, highlight_btn, ui.cast(*c.GtkWidget, align_group), spacing_drop, list_box };
    self.find_redact_btn = find_redact_btn;
    self.apply_btn = apply_btn;
    self.overlay_entry = overlay_entry;
    self.repeat_btn = repeat_btn;
    self.change_image_btn = change_image_btn;
    self.undo_btn = undo_btn;
    self.redo_btn = redo_btn;
    self.save_btn = save_btn;

    self.applyNarrow();
    self.showOptions(.select);
    self.setFamilyHeaders();
    self.setDirty(self.dirty);
    self.setUndoRedo(self.can_undo, self.can_redo);
    const installed = self.installed;
    self.installed = &.{};
    self.setFamilies(self.doc_families, installed);

    for (tool_btns) |btn| ui.connect(btn, "toggled", &onToolToggled, self);
    ui.connect(color_btn, "notify::rgba", &onColorNotify, self);
    for (swatches) |dot| {
        c.gtk_drawing_area_set_draw_func(ui.cast(*c.GtkDrawingArea, dot), &drawSwatch, self, null);
        ui.connect(c.gtk_widget_get_parent(dot).?, "clicked", &onSwatchClicked, self);
    }
    ui.connect(markup_group, "notify::active", &onMarkupNotify, self);
    ui.connect(shape_group, "notify::active", &onShapeNotify, self);
    ui.connect(field_group, "notify::active", &onFieldNotify, self);
    ui.connect(font_family, "notify::selected", &onFontNotify, self);
    ui.connect(font_size, "value-changed", &onFontSizeChanged, self);
    ui.connect(width_spin, "value-changed", &onStrokeWidthChanged, self);
    ui.connect(text_family.widget, "notify::selected", &onTextFamilyNotify, self);
    for (decoration_btns) |btn| ui.connect(btn, "toggled", &onDecorationToggled, self);
    ui.connect(none_btn, "clicked", &onHighlightNone, self);
    for (highlight_swatches) |dot| {
        c.gtk_drawing_area_set_draw_func(ui.cast(*c.GtkDrawingArea, dot), &drawHighlightSwatch, self, null);
        ui.connect(c.gtk_widget_get_parent(dot).?, "clicked", &onHighlightClicked, self);
    }
    ui.connect(align_group, "notify::active", &onAlignNotify, self);
    ui.connect(spacing_drop, "notify::selected", &onSpacingNotify, self);
    for (list_btns) |btn| ui.connect(btn, "toggled", &onListToggled, self);
    ui.connect(overlay_entry, "changed", &onOverlayChanged, self);
    ui.connect(repeat_btn, "toggled", &onRepeatToggled, self);
    ui.connect(find_redact_btn, "clicked", &buttonHandler(.find_redact), self);
    ui.connect(apply_btn, "clicked", &buttonHandler(.apply_redactions), self);
    ui.connect(change_image_btn, "clicked", &buttonHandler(.change_image), self);
    ui.connect(undo_btn, "clicked", &buttonHandler(.undo), self);
    ui.connect(redo_btn, "clicked", &buttonHandler(.redo), self);
    ui.connect(save_btn, "clicked", &buttonHandler(.save), self);
}

/// Free the `Bar` struct (call after GTK has destroyed its widgets).
pub fn destroy(self: *Bar) void {
    std.heap.c_allocator.destroy(self);
}

/// Bottom revealer widget mounted in the window's toolbar view.
pub fn widget(self: *const Bar) *c.GtkWidget {
    return self.revealer;
}

/// Show or hide the annotation toolbar.
pub fn setRevealed(self: *Bar, revealed: bool) void {
    self.revealed = revealed;
    if (revealed) self.ensureBuilt();
    self.sync();
}

/// Toggle visibility of floating/side chrome (disabled in fullscreen).
pub fn setChrome(self: *Bar, visible: bool) void {
    self.chrome = visible;
    self.sync();
}

/// Switch between narrow bottom wrapping layout and wide vertical strip + top floating pill.
pub fn setNarrow(self: *Bar, narrow: bool) void {
    if (narrow == self.narrow) return;
    self.narrow = narrow;
    if (self.built) self.applyNarrow();
}

fn applyNarrow(self: *Bar) void {
    const narrow = self.narrow;
    const orientation: c.GtkOrientation = if (narrow) c.GTK_ORIENTATION_HORIZONTAL else c.GTK_ORIENTATION_VERTICAL;
    for (self.tools) |group| self.placeTool(group);
    for (self.tools) |group| c.gtk_orientable_set_orientation(ui.cast(*c.GtkOrientable, group), orientation);
    self.placeTool(self.undo_box);
    c.gtk_orientable_set_orientation(ui.cast(*c.GtkOrientable, self.undo_box), orientation);
    c.gtk_widget_set_vexpand(self.undo_box, @intFromBool(!narrow));
    c.gtk_widget_set_valign(self.undo_box, if (narrow) c.GTK_ALIGN_FILL else c.GTK_ALIGN_END);
    self.placeTool(self.save_btn);
    c.gtk_widget_set_visible(self.save_btn, @intFromBool(!narrow));
    _ = c.g_object_ref(self.options);
    defer c.g_object_unref(self.options);
    unparent(self.options);
    c.gtk_box_append(if (narrow) self.options_row else ui.cast(*c.GtkBox, self.pill), self.options);
    self.sync();
}

fn placeTool(self: *Bar, w: *c.GtkWidget) void {
    _ = c.g_object_ref(w);
    defer c.g_object_unref(w);
    unparent(w);
    if (self.narrow) c.adw_wrap_box_append(self.main_row, w) else c.gtk_box_append(self.strip_box, w);
}

fn unparent(w: *c.GtkWidget) void {
    if (c.gtk_widget_get_parent(w) != null) c.gtk_widget_unparent(w);
}

fn wrapBox() *c.GtkWidget {
    const w = c.adw_wrap_box_new();
    const box = ui.cast(*c.AdwWrapBox, w);
    c.adw_wrap_box_set_child_spacing(box, 6);
    c.adw_wrap_box_set_line_spacing(box, 6);
    c.adw_wrap_box_set_align(box, 0.5);
    return w;
}

fn sync(self: *Bar) void {
    if (!self.built) return;
    const shown = self.revealed and self.chrome;
    c.gtk_revealer_set_reveal_child(ui.cast(*c.GtkRevealer, self.revealer), @intFromBool(self.narrow and self.revealed));
    c.gtk_revealer_set_reveal_child(ui.cast(*c.GtkRevealer, self.strip), @intFromBool(!self.narrow and shown));
    c.gtk_widget_set_visible(self.pill, @intFromBool(!self.narrow and shown and self.has_options));
    c.gtk_widget_set_visible(ui.cast(*c.GtkWidget, self.options_row), @intFromBool(self.narrow and self.has_options));
}

/// Select `tool` and display its option controls without emitting an event.
pub fn setTool(self: *Bar, tool: Tool) void {
    if (!self.built) return;
    self.updating = true;
    defer self.updating = false;
    c.gtk_toggle_button_set_active(ui.cast(*c.GtkToggleButton, self.tool_btns[@backingInt(tool)]), 1);
    self.showOptions(tool);
}

/// Display option controls for `kind` without changing the active tool button.
pub fn showOptions(self: *Bar, kind: Tool) void {
    self.showOptionsFor(kind, false);
}

fn showOptionsFor(self: *Bar, kind: Tool, text: bool) void {
    self.shows_text = text;
    self.has_options = switch (kind) {
        .select, .select_area, .edit_text, .image => false,
        .form_field => self.activeTool() == .form_field,
        else => true,
    };
    c.gtk_widget_set_visible(self.color_box, @intFromBool(self.has_options and kind != .form_field));
    c.gtk_widget_set_tooltip_text(self.color_btn, if (kind == .redact) tr("Redaction Color") else tr("Annotation Color"));
    c.gtk_widget_set_visible(ui.cast(*c.GtkWidget, self.markup_group), @intFromBool(kind == .highlight));
    const shapes_tool = self.activeTool() == .shape;
    c.gtk_widget_set_visible(ui.cast(*c.GtkWidget, self.shape_group), @intFromBool(kind == .shape and shapes_tool));
    c.gtk_widget_set_visible(ui.cast(*c.GtkWidget, self.field_group), @intFromBool(kind == .form_field and self.activeTool() == .form_field));
    c.gtk_widget_set_visible(self.font_box, @intFromBool(kind == .freetext));
    c.gtk_widget_set_visible(ui.cast(*c.GtkWidget, self.font_family), @intFromBool(!text));
    c.gtk_widget_set_visible(ui.cast(*c.GtkWidget, self.text_family), @intFromBool(text));
    for (self.text_widgets) |w| c.gtk_widget_set_visible(w, @intFromBool(text));
    c.gtk_widget_set_visible(ui.cast(*c.GtkWidget, self.width_spin), @intFromBool(kind == .ink or kind == .shape));
    c.gtk_widget_set_visible(self.find_redact_btn, @intFromBool(kind == .redact));
    c.gtk_widget_set_visible(self.apply_btn, @intFromBool(kind == .redact));
    c.gtk_widget_set_visible(self.overlay_entry, @intFromBool(kind == .redact));
    c.gtk_widget_set_visible(self.repeat_btn, @intFromBool(kind == .redact));
    c.gtk_widget_set_visible(self.change_image_btn, 0);
    self.sync();
}

/// Display rich page-text controls initialized to `look`.
pub fn showTextLook(self: *Bar, look: InlineText.Look) void {
    if (!self.shows_text) self.showOptionsFor(.freetext, true);
    self.updating = true;
    defer self.updating = false;
    c.gtk_drop_down_set_selected(self.text_family, self.familyPosition(look.char.family));
    for (self.decoration_btns, std.enums.values(InlineText.Decoration)) |btn, d| {
        c.gtk_toggle_button_set_active(ui.cast(*c.GtkToggleButton, btn), @intFromBool(look.char.decorated(d)));
    }
    const same_highlight = std.meta.eql(self.highlight, look.char.highlight);
    self.highlight = look.char.highlight;
    if (!same_highlight) for (self.highlight_swatches) |dot| c.gtk_widget_queue_draw(dot);
    c.adw_toggle_group_set_active(self.align_group, @backingInt(look.alignment));
    self.showSpacing(look.spacing);
    for (self.list_btns, [_]Document.lists.Kind{ .bullet, .numbered }) |btn, kind| {
        c.gtk_toggle_button_set_active(ui.cast(*c.GtkToggleButton, btn), @intFromBool(look.list == kind));
    }
}

/// Populate the rich-text font dropdown with `document` and `installed` families (slices borrowed).
pub fn setFamilies(self: *Bar, document: []const fonts.DocFamily, installed: []const installed_fonts.Family) void {
    if (!self.built) {
        self.doc_families = document;
        self.installed = installed;
        return;
    }
    self.updating = true;
    defer self.updating = false;
    const a = std.heap.c_allocator;
    self.doc_families = document;
    if (a.alloc([:0]const u8, document.len)) |own| {
        defer a.free(own);
        for (own, document) |*n, f| n.* = f.name;
        setStrings(self.family_lists[1], own) catch {};
    } else |_| {}
    if (installed.len == self.installed.len) return;
    const names = a.alloc([:0]const u8, installed.len) catch return;
    defer a.free(names);
    for (names, installed) |*n, f| n.* = f.name;
    setStrings(self.family_lists[2], names) catch return;
    self.installed = installed;
}

/// Drop borrowed document font families, optionally clearing the dropdown list.
pub fn clearDocFamilies(self: *Bar, update_ui: bool) void {
    self.doc_families = &.{};
    if (!self.built or !update_ui) return;
    self.updating = true;
    defer self.updating = false;
    setStrings(self.family_lists[1], &.{}) catch {};
}

fn setStrings(list: *c.GtkStringList, strings: []const [:0]const u8) !void {
    const a = std.heap.c_allocator;
    const strv = try a.alloc(?[*:0]const u8, strings.len + 1);
    defer a.free(strv);
    for (strv[0..strings.len], strings) |*p, s| p.* = s.ptr;
    strv[strings.len] = null;
    const model = ui.cast(*c.GListModel, list);
    c.gtk_string_list_splice(list, 0, c.g_list_model_get_n_items(model), @ptrCast(strv.ptr));
}

fn familyPosition(self: *const Bar, family: Document.FontFamily) c.guint {
    const n_standard = c.g_list_model_get_n_items(ui.cast(*c.GListModel, self.family_lists[0]));
    switch (family) {
        .standard => |f| return @backingInt(f),
        .document => |id| return if (fonts.docFamilyOf(self.doc_families, id)) |i| n_standard + @as(c.guint, @intCast(i)) else c.GTK_INVALID_LIST_POSITION,
        .named => |name| {
            for (self.doc_families, 0..) |f, i| {
                if (std.ascii.eqlIgnoreCase(f.name, name)) return n_standard + @as(c.guint, @intCast(i));
            }
            const i = std.sort.binarySearch(installed_fonts.Family, self.installed, name, struct {
                fn order(key: []const u8, f: installed_fonts.Family) std.math.Order {
                    return std.ascii.orderIgnoreCase(key, f.name);
                }
            }.order) orelse return c.GTK_INVALID_LIST_POSITION;
            return n_standard + @as(c.guint, @intCast(self.doc_families.len + i));
        },
    }
}

fn showSpacing(self: *Bar, spacing: f32) void {
    var values: [spacing_presets.len + 1]f32 = undefined;
    @memcpy(values[0..spacing_presets.len], &spacing_presets);
    var count: usize = spacing_presets.len;
    const preset = for (spacing_presets) |p| {
        if (@abs(p - spacing) < 0.005) break true;
    } else false;
    if (!preset) {
        var i: usize = count;
        while (i > 0 and values[i - 1] > spacing) : (i -= 1) values[i] = values[i - 1];
        values[i] = spacing;
        count += 1;
    }
    if (count != self.spacing_count or !std.mem.eql(f32, values[0..count], self.spacing_values[0..count])) {
        var labels: [spacing_presets.len + 1][16]u8 = undefined;
        var strings: [spacing_presets.len + 1][:0]const u8 = undefined;
        for (values[0..count], 0..) |v, i| {
            const digits: usize = if (@abs(v * 10.0 - @round(v * 10.0)) < 0.001) 1 else 2;
            strings[i] = (if (digits == 1)
                std.fmt.bufPrintSentinel(&labels[i], "{d:.1}", .{v}, 0)
            else
                std.fmt.bufPrintSentinel(&labels[i], "{d:.2}", .{v}, 0)) catch "?";
        }
        setStrings(self.spacing_list, strings[0..count]) catch return;
        self.spacing_values = values;
        self.spacing_count = count;
    }
    for (self.spacing_values[0..self.spacing_count], 0..) |v, i| {
        if (@abs(v - spacing) < 0.005) c.gtk_drop_down_set_selected(self.spacing_drop, @intCast(i));
    }
}

/// Reveal the Change Image action button for a selected stamp annotation (call after `showOptions`).
pub fn showChangeImage(self: *Bar) void {
    c.gtk_widget_set_visible(self.change_image_btn, 1);
    self.has_options = true;
    self.sync();
}

/// Maximum character length of the redaction overlay text entry.
pub const OVERLAY_MAX_CHARS = 120;

/// Set the redaction overlay entry text without disturbing cursor position when unchanged.
pub fn setOverlayText(self: *Bar, text: [:0]const u8) void {
    const editable = ui.cast(*c.GtkEditable, self.overlay_entry);
    if (std.mem.eql(u8, ui.textOf(editable), text)) return;
    self.updating = true;
    defer self.updating = false;
    c.gtk_editable_set_text(editable, text.ptr);
}

/// Set the redaction overlay repeat toggle without emitting an event.
pub fn setOverlayRepeat(self: *Bar, repeat: bool) void {
    self.updating = true;
    defer self.updating = false;
    c.gtk_toggle_button_set_active(ui.cast(*c.GtkToggleButton, self.repeat_btn), @intFromBool(repeat));
}

/// Set the color button and swatch highlight without emitting an event.
pub fn setColor(self: *Bar, rgb: [3]f32) void {
    self.updating = true;
    defer self.updating = false;
    c.gtk_color_dialog_button_set_rgba(ui.cast(*c.GtkColorDialogButton, self.color_btn), &ui.rgba(rgb));
}

/// Set the active shape toggle without emitting an event.
pub fn setShape(self: *Bar, shape: Document.Shape) void {
    self.updating = true;
    defer self.updating = false;
    c.adw_toggle_group_set_active(self.shape_group, @backingInt(shape));
}

/// Set the active form-field kind toggle without emitting an event.
pub fn setField(self: *Bar, kind: Document.FieldKind) void {
    self.updating = true;
    defer self.updating = false;
    c.adw_toggle_group_set_active(self.field_group, @backingInt(kind));
}

/// Set the active text-markup toggle without emitting an event.
pub fn setMarkup(self: *Bar, markup: Document.Markup) void {
    self.updating = true;
    defer self.updating = false;
    c.adw_toggle_group_set_active(self.markup_group, @backingInt(markup));
}

/// Set the FreeText font family and size (PDF points) without emitting an event.
pub fn setFont(self: *Bar, family: FreeTextFont, size_pt: f32) void {
    self.updating = true;
    defer self.updating = false;
    c.gtk_drop_down_set_selected(self.font_family, @backingInt(family));
    c.gtk_spin_button_set_value(self.font_size, size_pt);
    updateFontSizeStep(self.font_size);
}

/// Set the line-width spinner (PDF points) without emitting an event.
pub fn setStrokeWidth(self: *Bar, width_pt: f32) void {
    self.updating = true;
    defer self.updating = false;
    c.gtk_spin_button_set_value(self.width_spin, width_pt);
}

/// Update the Save button's sensitivity and suggested-action highlight.
pub fn setDirty(self: *Bar, dirty: bool) void {
    self.dirty = dirty;
    if (!self.built) return;
    c.gtk_widget_set_sensitive(self.save_btn, @intFromBool(dirty));
    if (dirty) {
        c.gtk_widget_add_css_class(self.save_btn, "suggested-action");
    } else {
        c.gtk_widget_remove_css_class(self.save_btn, "suggested-action");
    }
}

/// Update Undo and Redo button sensitivity.
pub fn setUndoRedo(self: *Bar, can_undo: bool, can_redo: bool) void {
    self.can_undo = can_undo;
    self.can_redo = can_redo;
    if (!self.built) return;
    c.gtk_widget_set_sensitive(self.undo_btn, @intFromBool(can_undo));
    c.gtk_widget_set_sensitive(self.redo_btn, @intFromBool(can_redo));
}

fn emit(self: *Bar, event: Event) void {
    if (!self.updating) self.on_event(self.userdata, event);
}

fn emitFont(self: *Bar) void {
    const selected = c.gtk_drop_down_get_selected(self.font_family);
    if (selected >= font_families.len) return;
    self.emit(.{ .font = .{
        .family = @fromBackingInt(@intCast(selected)),
        .size = @floatCast(c.gtk_spin_button_get_value(self.font_size)),
    } });
}

fn updateFontSizeStep(spin: *c.GtkSpinButton) void {
    const v = c.gtk_spin_button_get_value(spin);
    const step: f64 = if (v < 24.0) 1.0 else if (v < 48.0) 2.0 else if (v < 96.0) 4.0 else 12.0;
    c.gtk_spin_button_set_increments(spin, step, step * 5.0);
}

fn activeTool(self: *const Bar) Tool {
    for (self.tool_btns, 0..) |btn, i| {
        if (c.gtk_toggle_button_get_active(ui.cast(*c.GtkToggleButton, btn)) != 0) return @fromBackingInt(@intCast(i));
    }
    return .select;
}

fn onToolToggled(btn: *c.GtkToggleButton, data: ?*anyopaque) callconv(.c) void {
    const self = ui.cast(*Bar, data.?);
    if (self.updating or c.gtk_toggle_button_get_active(btn) == 0) return;
    const tool = self.activeTool();
    self.showOptions(tool);
    self.emit(.{ .tool = tool });
}

fn onColorNotify(btn: *c.GtkColorDialogButton, _: ?*c.GParamSpec, data: ?*anyopaque) callconv(.c) void {
    const self = ui.cast(*Bar, data.?);
    for (self.swatches) |dot| c.gtk_widget_queue_draw(dot);
    const rgba = c.gtk_color_dialog_button_get_rgba(btn) orelse return;
    self.emit(.{ .color = .{ rgba.*.red, rgba.*.green, rgba.*.blue } });
}

const swatch_colors = [_][3]f32{.{ 0, 0, 0 }} ++ MarkupPicker.colors;

fn onSwatchClicked(btn: *c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    const self = ui.cast(*Bar, data.?);
    const dot = c.gtk_button_get_child(btn) orelse return;
    const i = std.mem.findScalar(*c.GtkWidget, &self.swatches, dot) orelse return;
    c.gtk_color_dialog_button_set_rgba(ui.cast(*c.GtkColorDialogButton, self.color_btn), &ui.rgba(swatch_colors[i]));
}

fn drawSwatch(area: ?*c.GtkDrawingArea, cr: ?*c.cairo_t, w: c_int, h: c_int, data: ?*anyopaque) callconv(.c) void {
    const self = ui.cast(*Bar, data.?);
    const i = std.mem.findScalar(*c.GtkWidget, &self.swatches, ui.cast(*c.GtkWidget, area.?)) orelse return;
    const color = swatch_colors[i];
    const now = c.gtk_color_dialog_button_get_rgba(ui.cast(*c.GtkColorDialogButton, self.color_btn));
    const current = if (now) |rgba| @abs(rgba.*.red - color[0]) < 0.01 and @abs(rgba.*.green - color[1]) < 0.01 and @abs(rgba.*.blue - color[2]) < 0.01 else false;
    MarkupPicker.drawDot(area.?, cr, w, h, color, current);
}

fn onOverlayChanged(editable: *c.GtkEditable, data: ?*anyopaque) callconv(.c) void {
    ui.cast(*Bar, data.?).emit(.{ .overlay_text = ui.textOf(editable) });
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

fn onFieldNotify(group: *c.AdwToggleGroup, _: ?*c.GParamSpec, data: ?*anyopaque) callconv(.c) void {
    const index = c.adw_toggle_group_get_active(group);
    if (index >= field_specs.len) return;
    ui.cast(*Bar, data.?).emit(.{ .field = @fromBackingInt(@as(u8, @intCast(index))) });
}

fn onFontNotify(_: *c.GtkDropDown, _: ?*c.GParamSpec, data: ?*anyopaque) callconv(.c) void {
    ui.cast(*Bar, data.?).emitFont();
}

fn onFontSizeChanged(spin: *c.GtkSpinButton, data: ?*anyopaque) callconv(.c) void {
    updateFontSizeStep(spin);
    ui.cast(*Bar, data.?).emitFont();
}

fn onTextFamilyNotify(drop: *c.GtkDropDown, _: ?*c.GParamSpec, data: ?*anyopaque) callconv(.c) void {
    const self = ui.cast(*Bar, data.?);
    if (self.updating) return;
    const item = c.gtk_drop_down_get_selected_item(drop) orelse return;
    const string = c.gtk_string_object_get_string(ui.cast(*c.GtkStringObject, item)) orelse return;
    const position = c.gtk_drop_down_get_selected(drop);
    if (position < font_families.len) return self.emit(.{ .text_family = .{ .standard = @fromBackingInt(@intCast(position)) } });
    if (position - font_families.len < self.doc_families.len) return self.emit(.{ .text_family = .{ .document = self.doc_families[position - font_families.len].ids[0] } });
    self.emit(.{ .text_family = .{ .named = std.mem.span(string) } });
}

fn onDecorationToggled(btn: *c.GtkToggleButton, data: ?*anyopaque) callconv(.c) void {
    const self = ui.cast(*Bar, data.?);
    const i = std.mem.findScalar(*c.GtkWidget, &self.decoration_btns, ui.cast(*c.GtkWidget, btn)) orelse return;
    self.emit(.{ .decoration = .{ .d = @fromBackingInt(@intCast(i)), .on = c.gtk_toggle_button_get_active(btn) != 0 } });
}

fn onHighlightNone(_: *c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    const self = ui.cast(*Bar, data.?);
    c.gtk_menu_button_popdown(ui.cast(*c.GtkMenuButton, self.highlight_btn));
    self.emit(.{ .highlight = null });
}

fn onHighlightClicked(btn: *c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    const self = ui.cast(*Bar, data.?);
    const dot = c.gtk_button_get_child(btn) orelse return;
    const i = std.mem.findScalar(*c.GtkWidget, &self.highlight_swatches, dot) orelse return;
    c.gtk_menu_button_popdown(ui.cast(*c.GtkMenuButton, self.highlight_btn));
    self.emit(.{ .highlight = MarkupPicker.colors[i] });
}

fn drawHighlightSwatch(area: ?*c.GtkDrawingArea, cr: ?*c.cairo_t, w: c_int, h: c_int, data: ?*anyopaque) callconv(.c) void {
    const self = ui.cast(*Bar, data.?);
    const i = std.mem.findScalar(*c.GtkWidget, &self.highlight_swatches, ui.cast(*c.GtkWidget, area.?)) orelse return;
    const color = MarkupPicker.colors[i];
    const current = if (self.highlight) |h_rgb| @abs(h_rgb[0] - color[0]) < 0.01 and @abs(h_rgb[1] - color[1]) < 0.01 and @abs(h_rgb[2] - color[2]) < 0.01 else false;
    MarkupPicker.drawDot(area.?, cr, w, h, color, current);
}

fn onAlignNotify(group: *c.AdwToggleGroup, _: ?*c.GParamSpec, data: ?*anyopaque) callconv(.c) void {
    const index = c.adw_toggle_group_get_active(group);
    if (index >= align_specs.len) return;
    ui.cast(*Bar, data.?).emit(.{ .alignment = @fromBackingInt(@intCast(index)) });
}

fn onSpacingNotify(drop: *c.GtkDropDown, _: ?*c.GParamSpec, data: ?*anyopaque) callconv(.c) void {
    const self = ui.cast(*Bar, data.?);
    const i = c.gtk_drop_down_get_selected(drop);
    if (i >= self.spacing_count) return;
    self.emit(.{ .spacing = self.spacing_values[i] });
}

fn onListToggled(btn: *c.GtkToggleButton, data: ?*anyopaque) callconv(.c) void {
    const self = ui.cast(*Bar, data.?);
    const i = std.mem.findScalar(*c.GtkWidget, &self.list_btns, ui.cast(*c.GtkWidget, btn)) orelse return;
    self.emit(.{ .list = if (i == 0) .bullet else .numbered });
}

fn familyDropDown() struct { widget: *c.GtkWidget, lists: [3]*c.GtkStringList } {
    var standard: [font_families.len + 1]?[*:0]const u8 = undefined;
    for (standard[0..font_families.len], font_families) |*n, f| n.* = tr(f);
    standard[font_families.len] = null;
    const lists: [3]*c.GtkStringList = .{ c.gtk_string_list_new(@ptrCast(&standard)).?, c.gtk_string_list_new(null).?, c.gtk_string_list_new(null).? };
    const store = c.g_list_store_new(c.gtk_string_list_get_type());
    for (lists) |l| c.g_list_store_append(store, l);
    for (lists) |l| c.g_object_unref(l);
    const model = c.gtk_flatten_list_model_new(ui.cast(*c.GListModel, store));
    const expression = c.gtk_property_expression_new(c.gtk_string_object_get_type(), null, "string");
    const drop = c.gtk_drop_down_new(ui.cast(*c.GListModel, model), expression);
    const dd = ui.cast(*c.GtkDropDown, drop);
    c.gtk_drop_down_set_enable_search(dd, 1);
    c.gtk_drop_down_set_search_match_mode(dd, c.GTK_STRING_FILTER_MATCH_MODE_SUBSTRING);
    c.gtk_widget_set_tooltip_text(drop, tr("Font"));
    return .{ .widget = drop, .lists = lists };
}

fn setFamilyHeaders(self: *Bar) void {
    const headers = c.gtk_signal_list_item_factory_new();
    ui.connect(headers, "setup", &onHeaderSetup, null);
    ui.connect(headers, "bind", &onHeaderBind, self);
    c.gtk_drop_down_set_header_factory(self.text_family, headers);
    c.g_object_unref(headers);
}

/// Resolve which of `family_lists` owns `item` (index cannot be used because search filters positions).
fn familyListOf(self: *const Bar, item: ?*anyopaque) usize {
    if (item == null) return 0;
    for (self.family_lists[0..2], 0..) |list, l| {
        const model = ui.cast(*c.GListModel, list);
        for (0..c.g_list_model_get_n_items(model)) |i| {
            const obj = c.g_list_model_get_item(model, @intCast(i));
            defer c.g_object_unref(obj);
            if (obj == item) return l;
        }
    }
    return 2;
}

fn onHeaderSetup(_: *c.GtkSignalListItemFactory, object: *c.GObject, _: ?*anyopaque) callconv(.c) void {
    const label = c.gtk_label_new(null);
    c.gtk_label_set_xalign(ui.cast(*c.GtkLabel, label), 0.0);
    c.gtk_widget_add_css_class(label, "heading");
    c.gtk_widget_set_margin_start(label, 6);
    c.gtk_widget_set_margin_top(label, 6);
    c.gtk_list_header_set_child(ui.cast(*c.GtkListHeader, object), label);
}

fn onHeaderBind(_: *c.GtkSignalListItemFactory, object: *c.GObject, data: ?*anyopaque) callconv(.c) void {
    const self = ui.cast(*Bar, data.?);
    const header = ui.cast(*c.GtkListHeader, object);
    const label = c.gtk_list_header_get_child(header) orelse return;
    const title: ?[*:0]const u8 = switch (self.familyListOf(c.gtk_list_header_get_item(header))) {
        1 => tr("In this document"),
        2 => tr("Installed"),
        else => null,
    };
    c.gtk_widget_set_visible(label, @intFromBool(title != null));
    if (title) |t| c.gtk_label_set_text(ui.cast(*c.GtkLabel, label), t);
}

fn onStrokeWidthChanged(spin: *c.GtkSpinButton, data: ?*anyopaque) callconv(.c) void {
    ui.cast(*Bar, data.?).emit(.{ .stroke_width = @floatCast(c.gtk_spin_button_get_value(spin)) });
}

fn linkedToggles(specs: []const ToggleSpec, btns: []*c.GtkWidget) *c.GtkWidget {
    const box = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 0);
    c.gtk_widget_add_css_class(box, "linked");
    for (btns, specs) |*btn, spec| {
        btn.* = ui.iconToggle(spec[0], tr(spec[1]));
        c.gtk_box_append(ui.cast(*c.GtkBox, box), btn.*);
    }
    return box;
}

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
