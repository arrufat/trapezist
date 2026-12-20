//! Annotation toolbar: tools, the current tool's options, undo, redo and save. In a wide
//! window the tools, undo, redo and save make a column right of the pages, and the options
//! float over the pages' top when the tool has any, so the pages keep their height. In a
//! narrow one all sit at the bottom, options above the tools, in as many rows as they
//! take, without Save.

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

/// In the bar's order, in groups `tool_groups` long
pub const Tool = enum(u8) { select, select_area, highlight, note, caret, freetext, ink, shape, image, form_field, edit_text, redact };

/// Selecting; commenting on the text; adding to the page; changing the page itself
const tool_groups = [_]usize{ 2, 3, 5, 2 };

comptime {
    var n: usize = 0;
    for (tool_groups) |g| n += g;
    std.debug.assert(n == std.enums.values(Tool).len);
}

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
    field: Document.FieldKind,
    font: struct { family: FreeTextFont, size: f32 },
    /// Page text being retyped: its selected words, or all; names valid during the call only
    text_family: Document.FontFamily,
    /// Its selected words, or the words typed next
    decoration: struct { d: InlineText.Decoration, on: bool },
    /// Null for none
    highlight: ?[3]f32,
    alignment: Document.Wrap.Alignment,
    spacing: f32,
    list: Document.lists.Kind,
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

/// The bottom bar when narrow
revealer: *c.GtkWidget,
/// Right of the pages when wide
strip: *c.GtkWidget,
/// Holds the tools, undo, redo and save when wide
strip_box: *c.GtkBox,
/// Over the pages' top when wide, holding the options
pill: *c.GtkWidget,
undo_box: *c.GtkWidget,
/// Annotating: the bar shows
revealed: bool = false,
/// Off in full screen, as the window's other controls
chrome: bool = true,
/// Annotate toggle for the header bar; the window listens to it
toggle: *c.GtkToggleButton,
/// One linked box per `tool_groups`
tools: [tool_groups.len]*c.GtkWidget,
/// In `Tool`'s order, one active among all
tool_btns: [tool_specs.len]*c.GtkWidget,
/// The tools, undo and redo when narrow
main_row: *c.AdwWrapBox,
/// In `options_row` when narrow, else in `pill`
options: *c.GtkWidget,
/// Holds the options above `main_row` when narrow
options_row: *c.GtkBox,
/// Until `create` lays the bar out wide, as windows start
narrow: bool = true,
has_options: bool = false,
color_btn: *c.GtkWidget,
/// The preset swatches and the colour button
color_box: *c.GtkWidget,
/// Drawing areas in their buttons, `swatch_colors` each
swatches: [swatch_colors.len]*c.GtkWidget,
markup_group: *c.AdwToggleGroup,
shape_group: *c.AdwToggleGroup,
field_group: *c.AdwToggleGroup,
font_box: *c.GtkWidget,
font_family: *c.GtkDropDown,
font_size: *c.GtkSpinButton,
width_spin: *c.GtkSpinButton,
/// Page text's family: the standard ones, its own, then the installed ones, a list each
text_family: *c.GtkDropDown,
family_lists: [3]*c.GtkStringList,
/// The document's families, which the second list names; the annotator's
doc_families: []const fonts.DocFamily = &.{},
/// Installed families listed, which the third list names, sorted by name
installed: []const installed_fonts.Family = &.{},
/// The options shown are page text's
shows_text: bool = false,
/// Bold, italic, underline and strikethrough, in `InlineText.Decoration` order
decoration_btns: [decoration_specs.len]*c.GtkWidget,
highlight_btn: *c.GtkWidget,
/// In `MarkupPicker.colors` order
highlight_swatches: [MarkupPicker.colors.len]*c.GtkWidget,
/// The selected words' background, for the ring around its swatch
highlight: ?[3]f32 = null,
align_group: *c.AdwToggleGroup,
spacing_drop: *c.GtkDropDown,
spacing_list: *c.GtkStringList,
/// The values `spacing_list` lists: the presets, and the text's own
spacing_values: [spacing_presets.len + 1]f32 = undefined,
spacing_count: usize = 0,
/// Bulleted and numbered, in `Document.lists.Kind` order after none
list_btns: [list_specs.len]*c.GtkWidget,
/// Shown only for page text being retyped
text_widgets: [5]*c.GtkWidget,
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
    .{ "form-fields-symbolic", i18n.mark("Add Form Fields") },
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

/// In `Document.FieldKind` order
const field_specs = [_]ToggleSpec{
    .{ "field-text-symbolic", i18n.mark("Text Field") },
    .{ "checkbox-checked-symbolic", i18n.mark("Checkbox") },
    .{ "radio-checked-symbolic", i18n.mark("Radio Button") },
    .{ "field-dropdown-symbolic", i18n.mark("Drop-Down List") },
    .{ "field-signature-symbolic", i18n.mark("Signature Field") },
};

/// In `InlineText.Decoration` order
const decoration_specs = [_]ToggleSpec{
    .{ "format-text-bold-symbolic", i18n.mark("Bold") },
    .{ "format-text-italic-symbolic", i18n.mark("Italic") },
    .{ "format-text-underline-symbolic", i18n.mark("Underline") },
    .{ "format-text-strikethrough-symbolic", i18n.mark("Strikethrough") },
};

/// In `Document.Wrap.Alignment` order
const align_specs = [_]ToggleSpec{
    .{ "format-justify-left-symbolic", i18n.mark("Align Left") },
    .{ "format-justify-center-symbolic", i18n.mark("Center") },
    .{ "format-justify-right-symbolic", i18n.mark("Align Right") },
    .{ "format-justify-fill-symbolic", i18n.mark("Justify") },
};

/// Bulleted, then numbered, as in `Document.lists.Kind`
const list_specs = [_]ToggleSpec{
    .{ "view-list-bullet-symbolic", i18n.mark("Bulleted List") },
    .{ "view-list-ordered-symbolic", i18n.mark("Numbered List") },
};

/// Line spacings offered, in ems
const spacing_presets = [_]f32{ 1.0, 1.15, 1.5, 2.0 };

/// In `Document.Markup` order
const markup_specs = blk: {
    var specs: [MarkupPicker.kinds.values.len]ToggleSpec = undefined;
    for (&specs, MarkupPicker.kinds.values) |*s, k| s.* = .{ k.icon, k.name };
    break :blk specs;
};

pub fn create(on_event: *const fn (?*anyopaque, Event) void, userdata: ?*anyopaque) !*Bar {
    const self = try std.heap.c_allocator.create(Bar);

    const revealer = c.gtk_revealer_new();
    c.gtk_revealer_set_transition_type(ui.cast(*c.GtkRevealer, revealer), c.GTK_REVEALER_TRANSITION_TYPE_SLIDE_UP);

    // Rows of the tools, as many as it takes
    const box_w = wrapBox();
    const box = ui.cast(*c.AdwWrapBox, box_w);
    c.gtk_widget_add_css_class(box_w, "toolbar");
    const options_row_w = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 6);
    c.gtk_widget_add_css_class(options_row_w, "toolbar");
    c.gtk_widget_set_halign(options_row_w, c.GTK_ALIGN_CENTER);
    c.gtk_widget_set_visible(options_row_w, 0);

    const strip_box_w = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 12);
    c.gtk_widget_add_css_class(strip_box_w, "toolbar");
    // Placed by `setNarrow`, as are undo, redo, save and the options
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

    // Only this part of the bar changes with the tool
    const options_w = wrapBox();
    const options = ui.cast(*c.AdwWrapBox, options_w);
    const pill = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 0);
    for ([_][*:0]const u8{ "toolbar", "tpz-floating", "tpz-options" }) |class| c.gtk_widget_add_css_class(pill, class);
    c.gtk_widget_set_halign(pill, c.GTK_ALIGN_CENTER);
    c.gtk_widget_set_valign(pill, c.GTK_ALIGN_START);
    c.gtk_widget_set_margin_top(pill, 12);

    const cdlg = c.gtk_color_dialog_new();
    c.gtk_color_dialog_set_with_alpha(cdlg, 0);
    const color_btn = c.gtk_color_dialog_button_new(cdlg);
    c.gtk_widget_set_tooltip_text(color_btn, tr("Annotation Color"));
    const init_col: c.GdkRGBA = .{ .red = 1.0, .green = 0.92, .blue = 0.25, .alpha = 1.0 };
    c.gtk_color_dialog_button_set_rgba(ui.cast(*c.GtkColorDialogButton, color_btn), &init_col);
    // Preset colours before it, when wide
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

    // For page text being retyped
    const decoration_box = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 0);
    c.gtk_widget_add_css_class(decoration_box, "linked");
    var decoration_btns: [decoration_specs.len]*c.GtkWidget = undefined;
    for (&decoration_btns, decoration_specs) |*btn, spec| {
        btn.* = ui.iconToggle(spec[0], tr(spec[1]));
        c.gtk_box_append(ui.cast(*c.GtkBox, decoration_box), btn.*);
    }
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

    const list_box = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 0);
    c.gtk_widget_add_css_class(list_box, "linked");
    var list_btns: [list_specs.len]*c.GtkWidget = undefined;
    for (&list_btns, list_specs) |*btn, spec| {
        btn.* = ui.iconToggle(spec[0], tr(spec[1]));
        c.gtk_box_append(ui.cast(*c.GtkBox, list_box), btn.*);
    }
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

    const strip = c.gtk_revealer_new();
    c.gtk_revealer_set_transition_type(ui.cast(*c.GtkRevealer, strip), c.GTK_REVEALER_TRANSITION_TYPE_SLIDE_LEFT);
    // Coloured as the header bar, as the bottom bar it becomes when narrow is
    c.gtk_widget_add_css_class(strip_box_w, "tpz-tool-column");
    c.gtk_revealer_set_child(ui.cast(*c.GtkRevealer, strip), strip_box_w);
    for ([_]*c.GtkWidget{ undo_btn, redo_btn, save_btn }) |b| c.gtk_widget_set_sensitive(b, 0);

    const rows = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 0);
    c.gtk_box_append(ui.cast(*c.GtkBox, rows), options_row_w);
    c.gtk_box_append(ui.cast(*c.GtkBox, rows), box_w);
    c.gtk_revealer_set_child(ui.cast(*c.GtkRevealer, revealer), rows);

    const toggle = ui.iconToggle("document-edit-symbolic", tr("Annotate"));

    self.* = .{
        .revealer = revealer,
        .strip = strip,
        .strip_box = ui.cast(*c.GtkBox, strip_box_w),
        .pill = pill,
        .undo_box = undo_box,
        .toggle = ui.cast(*c.GtkToggleButton, toggle),
        .tools = tools,
        .tool_btns = tool_btns,
        .main_row = box,
        .options = options_w,
        .options_row = ui.cast(*c.GtkBox, options_row_w),
        .color_btn = color_btn,
        .color_box = color_box,
        .swatches = swatches,
        .markup_group = markup_group,
        .shape_group = shape_group,
        .field_group = field_group,
        .font_box = font_box,
        .font_family = ui.cast(*c.GtkDropDown, font_family),
        .font_size = ui.cast(*c.GtkSpinButton, font_size),
        .width_spin = ui.cast(*c.GtkSpinButton, width_spin),
        .text_family = ui.cast(*c.GtkDropDown, text_family.widget),
        .family_lists = text_family.lists,
        .decoration_btns = decoration_btns,
        .highlight_btn = highlight_btn,
        .highlight_swatches = highlight_swatches,
        .align_group = align_group,
        .spacing_drop = ui.cast(*c.GtkDropDown, spacing_drop),
        .spacing_list = spacing_list,
        .list_btns = list_btns,
        .text_widgets = .{ decoration_box, highlight_btn, ui.cast(*c.GtkWidget, align_group), spacing_drop, list_box },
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
    self.setNarrow(false);
    self.setFamilyHeaders();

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
    ui.connect(apply_btn, "clicked", &buttonHandler(.apply_redactions), self);
    ui.connect(change_image_btn, "clicked", &buttonHandler(.change_image), self);
    ui.connect(undo_btn, "clicked", &buttonHandler(.undo), self);
    ui.connect(redo_btn, "clicked", &buttonHandler(.redo), self);
    ui.connect(save_btn, "clicked", &buttonHandler(.save), self);
    return self;
}

/// From the window's destroy, when its widgets and their handlers are already gone
pub fn destroy(self: *Bar) void {
    std.heap.c_allocator.destroy(self);
}

pub fn widget(self: *const Bar) *c.GtkWidget {
    return self.revealer;
}

pub fn setRevealed(self: *Bar, revealed: bool) void {
    self.revealed = revealed;
    self.sync();
}

/// Full screen hides the column and the options with the window's other controls
pub fn setChrome(self: *Bar, visible: bool) void {
    self.chrome = visible;
    self.sync();
}

/// Narrow: at the bottom, options above the tools, wrapping, no Save. Wide: a column right
/// of the pages, the options over their top
pub fn setNarrow(self: *Bar, narrow: bool) void {
    if (narrow == self.narrow) return;
    self.narrow = narrow;
    const orientation: c.GtkOrientation = if (narrow) c.GTK_ORIENTATION_HORIZONTAL else c.GTK_ORIENTATION_VERTICAL;
    for (self.tools) |group| self.placeTool(group);
    for (self.tools) |group| c.gtk_orientable_set_orientation(ui.cast(*c.GtkOrientable, group), orientation);
    self.placeTool(self.undo_box);
    c.gtk_orientable_set_orientation(ui.cast(*c.GtkOrientable, self.undo_box), orientation);
    // At the foot of the column; in rows, after the tools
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

/// Move `w` to the end of the tools' rows when narrow, else of the column
fn placeTool(self: *Bar, w: *c.GtkWidget) void {
    _ = c.g_object_ref(w);
    defer c.g_object_unref(w);
    unparent(w);
    if (self.narrow) c.adw_wrap_box_append(self.main_row, w) else c.gtk_box_append(self.strip_box, w);
}

/// All a box's or a wrap box's remove does
fn unparent(w: *c.GtkWidget) void {
    if (c.gtk_widget_get_parent(w) != null) c.gtk_widget_unparent(w);
}

/// Children in rows, centered, each as wide as they are, wrapping when they don't fit
fn wrapBox() *c.GtkWidget {
    const w = c.adw_wrap_box_new();
    const box = ui.cast(*c.AdwWrapBox, w);
    c.adw_wrap_box_set_child_spacing(box, 6);
    c.adw_wrap_box_set_line_spacing(box, 6);
    c.adw_wrap_box_set_align(box, 0.5);
    return w;
}

/// Show what the layout and the tool call for
fn sync(self: *Bar) void {
    const shown = self.revealed and self.chrome;
    c.gtk_revealer_set_reveal_child(ui.cast(*c.GtkRevealer, self.revealer), @intFromBool(self.narrow and self.revealed));
    c.gtk_revealer_set_reveal_child(ui.cast(*c.GtkRevealer, self.strip), @intFromBool(!self.narrow and shown));
    c.gtk_widget_set_visible(self.pill, @intFromBool(!self.narrow and shown and self.has_options));
    c.gtk_widget_set_visible(ui.cast(*c.GtkWidget, self.options_row), @intFromBool(self.narrow and self.has_options));
}

pub fn setTool(self: *Bar, tool: Tool) void {
    self.updating = true;
    defer self.updating = false;
    c.gtk_toggle_button_set_active(ui.cast(*c.GtkToggleButton, self.tool_btns[@backingInt(tool)]), 1);
    self.showOptions(tool);
}

/// Show the options for `kind` without changing the tool, e.g. for a selected annotation
pub fn showOptions(self: *Bar, kind: Tool) void {
    self.showOptionsFor(kind, false);
}

/// `text`: page text being retyped, with options of its own
fn showOptionsFor(self: *Bar, kind: Tool, text: bool) void {
    self.shows_text = text;
    self.has_options = switch (kind) {
        .select, .select_area, .edit_text, .image => false,
        // Only the kind of field to add; a selected field has no options here
        .form_field => self.activeTool() == .form_field,
        else => true,
    };
    // Every tool with options takes a colour, but fields, drawn as readers draw them
    c.gtk_widget_set_visible(self.color_box, @intFromBool(self.has_options and kind != .form_field));
    c.gtk_widget_set_tooltip_text(self.color_btn, if (kind == .redact) tr("Redaction Color") else tr("Annotation Color"));
    c.gtk_widget_set_visible(ui.cast(*c.GtkWidget, self.markup_group), @intFromBool(kind == .highlight));
    // Shape choice is only for the Shapes tool, not a selected shape
    const shapes_tool = self.activeTool() == .shape;
    c.gtk_widget_set_visible(ui.cast(*c.GtkWidget, self.shape_group), @intFromBool(kind == .shape and shapes_tool));
    c.gtk_widget_set_visible(ui.cast(*c.GtkWidget, self.field_group), @intFromBool(kind == .form_field and self.activeTool() == .form_field));
    c.gtk_widget_set_visible(self.font_box, @intFromBool(kind == .freetext));
    c.gtk_widget_set_visible(ui.cast(*c.GtkWidget, self.font_family), @intFromBool(!text));
    c.gtk_widget_set_visible(ui.cast(*c.GtkWidget, self.text_family), @intFromBool(text));
    for (self.text_widgets) |w| c.gtk_widget_set_visible(w, @intFromBool(text));
    c.gtk_widget_set_visible(ui.cast(*c.GtkWidget, self.width_spin), @intFromBool(kind == .ink or kind == .shape));
    c.gtk_widget_set_visible(self.apply_btn, @intFromBool(kind == .redact));
    c.gtk_widget_set_visible(self.overlay_entry, @intFromBool(kind == .redact));
    c.gtk_widget_set_visible(self.repeat_btn, @intFromBool(kind == .redact));
    c.gtk_widget_set_visible(self.change_image_btn, 0);
    self.sync();
}

/// Show the options of page text being retyped, as `look`
pub fn showTextLook(self: *Bar, look: InlineText.Look) void {
    if (!self.shows_text) self.showOptionsFor(.freetext, true);
    self.updating = true;
    defer self.updating = false;
    c.gtk_drop_down_set_selected(self.text_family, self.familyPosition(look.char.family));
    for (self.decoration_btns, std.enums.values(InlineText.Decoration)) |btn, d| {
        c.gtk_toggle_button_set_active(ui.cast(*c.GtkToggleButton, btn), @intFromBool(look.char.decorated(d)));
    }
    self.highlight = look.char.highlight;
    for (self.highlight_swatches) |dot| c.gtk_widget_queue_draw(dot);
    c.adw_toggle_group_set_active(self.align_group, @backingInt(look.alignment));
    self.showSpacing(look.spacing);
    for (self.list_btns, [_]Document.lists.Kind{ .bullet, .numbered }) |btn, kind| {
        c.gtk_toggle_button_set_active(ui.cast(*c.GtkToggleButton, btn), @intFromBool(look.list == kind));
    }
}

/// List the document's families, the caller's while the text is retyped, then the
/// installed ones
pub fn setFamilies(self: *Bar, document: []const fonts.DocFamily, installed: []const installed_fonts.Family) void {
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

fn setStrings(list: *c.GtkStringList, strings: []const [:0]const u8) !void {
    const a = std.heap.c_allocator;
    const strv = try a.alloc(?[*:0]const u8, strings.len + 1);
    defer a.free(strv);
    for (strv[0..strings.len], strings) |*p, s| p.* = s.ptr;
    strv[strings.len] = null;
    const model = ui.cast(*c.GListModel, list);
    c.gtk_string_list_splice(list, 0, c.g_list_model_get_n_items(model), @ptrCast(strv.ptr));
}

/// Where `family` is in the font choice; the standard ones first, then the document's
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

/// Select `spacing`, listing it if no preset is it
fn showSpacing(self: *Bar, spacing: f32) void {
    var values: [spacing_presets.len + 1]f32 = undefined;
    @memcpy(values[0..spacing_presets.len], &spacing_presets);
    var count: usize = spacing_presets.len;
    const preset = for (spacing_presets) |p| {
        if (@abs(p - spacing) < 0.005) break true;
    } else false;
    if (!preset) {
        // In order
        var i: usize = count;
        while (i > 0 and values[i - 1] > spacing) : (i -= 1) values[i] = values[i - 1];
        values[i] = spacing;
        count += 1;
    }
    if (count != self.spacing_count or !std.mem.eql(f32, values[0..count], self.spacing_values[0..count])) {
        var labels: [spacing_presets.len + 1][16]u8 = undefined;
        var strings: [spacing_presets.len + 1][:0]const u8 = undefined;
        for (values[0..count], 0..) |v, i| {
            // One decimal at least, as "1.0"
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

/// Call after `showOptions`
pub fn showChangeImage(self: *Bar) void {
    c.gtk_widget_set_visible(self.change_image_btn, 1);
    self.has_options = true;
    self.sync();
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
    c.gtk_color_dialog_button_set_rgba(ui.cast(*c.GtkColorDialogButton, self.color_btn), &ui.rgba(rgb));
}

pub fn setShape(self: *Bar, shape: Document.Shape) void {
    self.updating = true;
    defer self.updating = false;
    c.adw_toggle_group_set_active(self.shape_group, @backingInt(shape));
}

pub fn setField(self: *Bar, kind: Document.FieldKind) void {
    self.updating = true;
    defer self.updating = false;
    c.adw_toggle_group_set_active(self.field_group, @backingInt(kind));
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
    const selected = c.gtk_drop_down_get_selected(self.font_family);
    if (selected >= font_families.len) return;
    self.emit(.{ .font = .{
        .family = @fromBackingInt(@intCast(selected)),
        .size = @floatCast(c.gtk_spin_button_get_value(self.font_size)),
    } });
}

/// Bigger steps at bigger sizes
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
    // The tool left also toggles
    if (self.updating or c.gtk_toggle_button_get_active(btn) == 0) return;
    const tool = self.activeTool();
    self.showOptions(tool);
    self.emit(.{ .tool = tool });
}

fn onColorNotify(btn: *c.GtkColorDialogButton, _: ?*c.GParamSpec, data: ?*anyopaque) callconv(.c) void {
    const self = ui.cast(*Bar, data.?);
    // Ring the swatch of the colour, set here or picked
    for (self.swatches) |dot| c.gtk_widget_queue_draw(dot);
    const rgba = c.gtk_color_dialog_button_get_rgba(btn) orelse return;
    self.emit(.{ .color = .{ rgba.*.red, rgba.*.green, rgba.*.blue } });
}

/// Black, then the markup colours
const swatch_colors = [_][3]f32{.{ 0, 0, 0 }} ++ MarkupPicker.colors;

fn onSwatchClicked(btn: *c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    const self = ui.cast(*Bar, data.?);
    const dot = c.gtk_button_get_child(btn) orelse return;
    const i = std.mem.findScalar(*c.GtkWidget, &self.swatches, dot) orelse return;
    // Its notify emits the colour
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
    // The standard families come first
    const position = c.gtk_drop_down_get_selected(drop);
    if (position < font_families.len) return self.emit(.{ .text_family = .{ .standard = @fromBackingInt(@intCast(position)) } });
    // The document's, by one of its fonts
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

/// The page text's family choice: searchable, in three lists, the text's own and the
/// installed ones headed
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

/// Head the text's own families and the installed ones
fn setFamilyHeaders(self: *Bar) void {
    const headers = c.gtk_signal_list_item_factory_new();
    ui.connect(headers, "setup", &onHeaderSetup, null);
    ui.connect(headers, "bind", &onHeaderBind, self);
    c.gtk_drop_down_set_header_factory(self.text_family, headers);
    c.g_object_unref(headers);
}

/// Which of `family_lists` `item` is in: the installed one unless one of the short ones
/// before it. Not by its position, which counts only the families a search shows.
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
    // In line with the families
    c.gtk_widget_set_margin_start(label, 6);
    c.gtk_widget_set_margin_top(label, 6);
    c.gtk_list_header_set_child(ui.cast(*c.GtkListHeader, object), label);
}

fn onHeaderBind(_: *c.GtkSignalListItemFactory, object: *c.GObject, data: ?*anyopaque) callconv(.c) void {
    const self = ui.cast(*Bar, data.?);
    const header = ui.cast(*c.GtkListHeader, object);
    const label = c.gtk_list_header_get_child(header) orelse return;
    // The standard families go unheaded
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
