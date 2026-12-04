//! The Compress dialog: how to rewrite a PDF smaller, with the options of `mutool clean`.
//! The choices are kept for the next time, while the app runs.

const std = @import("std");
const c = @import("c");
const ui = @import("ui.zig");
const Document = @import("Document.zig");
const Options = Document.CompressOptions;

/// What the slider's levels do, each adding to the one before
const garbage_levels = [_][*:0]const u8{
    "Keep every object",
    "Remove unused objects",
    "Remove unused objects and renumber the rest",
    "Also merge duplicate objects",
    "Also merge duplicate streams; slowest",
};

const DEFAULT_DPI = 150;
const DEFAULT_QUALITY = 75;

/// The last choices
var last: Options = .{};

const State = struct {
    allocator: std.mem.Allocator,
    dialog: *c.AdwDialog,
    target: *anyopaque,
    chosen: *const fn (*anyopaque, Options) void,
    garbage_row: *c.AdwActionRow,
    garbage_scale: *c.GtkRange,
    object_streams: *c.AdwSwitchRow,
    max_effort: *c.AdwSwitchRow,
    clean_content: *c.AdwSwitchRow,
    sanitize: *c.AdwSwitchRow,
    subset_fonts: *c.AdwSwitchRow,
    downsample: *c.AdwExpanderRow,
    dpi: *c.AdwSpinRow,
    recompress: *c.AdwExpanderRow,
    quality: *c.AdwSpinRow,

    fn options(self: *const State) Options {
        const on = struct {
            fn f(row: *c.AdwSwitchRow) bool {
                return c.adw_switch_row_get_active(row) != 0;
            }
        }.f;
        return .{
            .garbage = garbageLevel(self.garbage_scale),
            .object_streams = on(self.object_streams),
            .max_effort = on(self.max_effort),
            .clean_content = on(self.clean_content),
            .sanitize = on(self.sanitize),
            .subset_fonts = on(self.subset_fonts),
            .image_dpi = if (c.adw_expander_row_get_enable_expansion(self.downsample) != 0)
                @intFromFloat(c.adw_spin_row_get_value(self.dpi))
            else
                null,
            .jpeg_quality = if (c.adw_expander_row_get_enable_expansion(self.recompress) != 0)
                @intFromFloat(c.adw_spin_row_get_value(self.quality))
            else
                null,
        };
    }
};

/// Show the dialog over `parent`; choosing Compress closes it and calls `onChosen`, which
/// asks where to write the copy
pub fn show(
    allocator: std.mem.Allocator,
    parent: *c.GtkWidget,
    /// The document has changes not saved: compressing saves them first
    unsaved: bool,
    comptime T: type,
    target: *T,
    comptime onChosen: fn (*T, Options) void,
) void {
    const Chosen = struct {
        fn call(t: *anyopaque, opts: Options) void {
            onChosen(ui.cast(*T, t), opts);
        }
    };
    const state = allocator.create(State) catch return;

    const page = ui.cast(*c.AdwPreferencesPage, c.adw_preferences_page_new());

    const objects = group(page, "Objects", null);
    const garbage_row = ui.cast(*c.AdwActionRow, c.adw_action_row_new());
    c.adw_preferences_row_set_title(ui.cast(*c.AdwPreferencesRow, garbage_row), "Garbage Collection");
    const scale = c.gtk_scale_new_with_range(c.GTK_ORIENTATION_HORIZONTAL, 0, garbage_levels.len - 1, 1);
    const range = ui.cast(*c.GtkRange, scale);
    c.gtk_scale_set_draw_value(ui.cast(*c.GtkScale, scale), 0);
    c.gtk_range_set_round_digits(range, 0);
    for (0..garbage_levels.len) |i| c.gtk_scale_add_mark(ui.cast(*c.GtkScale, scale), @floatFromInt(i), c.GTK_POS_BOTTOM, null);
    c.gtk_widget_set_size_request(scale, 160, -1);
    c.gtk_widget_set_valign(scale, c.GTK_ALIGN_CENTER);
    c.gtk_range_set_value(range, @floatFromInt(last.garbage));
    c.adw_action_row_add_suffix(garbage_row, scale);
    c.adw_preferences_group_add(objects, ui.cast(*c.GtkWidget, garbage_row));
    c.adw_action_row_set_subtitle(garbage_row, garbage_levels[last.garbage]);
    ui.connect(scale, "value-changed", &onGarbageChanged, state);

    const object_streams = switchRow(objects, "Object Streams", "Pack objects into compressed streams", last.object_streams);
    const max_effort = switchRow(objects, "Maximum Effort", "Slower, for slightly smaller streams", last.max_effort);

    const content = group(page, "Content", null);
    const clean_content = switchRow(content, "Clean Content Streams", "Rewrite page drawing in a tidier form", last.clean_content);
    const sanitize = switchRow(content, "Remove Invisible Content", "Drop drawing that has no effect on the page", last.sanitize);
    const subset_fonts = switchRow(content, "Subset Fonts", "Keep only the characters used; experimental", last.subset_fonts);

    const images = group(page, "Images", "Each image is replaced only where the new one is smaller");
    const downsample = expanderRow(images, "Downsample", "Bring sharper images down to a resolution", last.image_dpi != null);
    const dpi = spinRow(downsample, "Resolution", "Dots per inch; images above 1.5× this are reduced", 36, 600, last.image_dpi orelse DEFAULT_DPI);
    const recompress = expanderRow(images, "Recompress as JPEG", "Lossy, for color and gray images", last.jpeg_quality != null);
    const quality = spinRow(recompress, "Quality", "From 1, the smallest, to 100", 1, 100, last.jpeg_quality orelse DEFAULT_QUALITY);

    const header = c.adw_header_bar_new();
    const hb = ui.cast(*c.AdwHeaderBar, header);
    c.adw_header_bar_set_show_start_title_buttons(hb, 0);
    c.adw_header_bar_set_show_end_title_buttons(hb, 0);
    const cancel = c.gtk_button_new_with_mnemonic("_Cancel");
    c.adw_header_bar_pack_start(hb, cancel);
    const ok = c.gtk_button_new_with_mnemonic("C_ompress…");
    c.gtk_widget_add_css_class(ok, "suggested-action");
    c.adw_header_bar_pack_end(hb, ok);

    const toolbar = c.adw_toolbar_view_new();
    c.adw_toolbar_view_add_top_bar(ui.cast(*c.AdwToolbarView, toolbar), header);
    if (unsaved) {
        const banner = c.adw_banner_new("Unsaved changes will be saved first");
        c.adw_banner_set_revealed(ui.cast(*c.AdwBanner, banner), 1);
        c.adw_toolbar_view_add_top_bar(ui.cast(*c.AdwToolbarView, toolbar), banner);
    }
    c.adw_toolbar_view_set_content(ui.cast(*c.AdwToolbarView, toolbar), ui.cast(*c.GtkWidget, page));

    const dialog = ui.cast(*c.AdwDialog, c.adw_dialog_new());
    c.adw_dialog_set_title(dialog, "Compress PDF");
    c.adw_dialog_set_content_width(dialog, 480);
    c.adw_dialog_set_child(dialog, toolbar);
    c.adw_dialog_set_default_widget(dialog, ok);

    state.* = .{
        .allocator = allocator,
        .dialog = dialog,
        .target = target,
        .chosen = &Chosen.call,
        .garbage_row = garbage_row,
        .garbage_scale = range,
        .object_streams = object_streams,
        .max_effort = max_effort,
        .clean_content = clean_content,
        .sanitize = sanitize,
        .subset_fonts = subset_fonts,
        .downsample = downsample,
        .dpi = dpi,
        .recompress = recompress,
        .quality = quality,
    };
    ui.connect(cancel, "clicked", &onCancel, state);
    ui.connect(ok, "clicked", &onCompress, state);
    ui.connect(dialog, "closed", &onClosed, state);
    c.adw_dialog_present(dialog, parent);
}

fn garbageLevel(range: *c.GtkRange) u3 {
    const v = @round(c.gtk_range_get_value(range));
    return @intFromFloat(std.math.clamp(v, 0.0, @as(f64, garbage_levels.len - 1)));
}

fn onGarbageChanged(range: *c.GtkRange, data: ?*anyopaque) callconv(.c) void {
    const state = ui.cast(*State, data.?);
    c.adw_action_row_set_subtitle(state.garbage_row, garbage_levels[garbageLevel(range)]);
}

fn onCancel(_: *c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    const state = ui.cast(*State, data.?);
    _ = c.adw_dialog_close(state.dialog);
}

fn onCompress(_: *c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    const state = ui.cast(*State, data.?);
    last = state.options();
    const target = state.target;
    const chosen = state.chosen;
    // Closing frees the state
    _ = c.adw_dialog_close(state.dialog);
    chosen(target, last);
}

fn onClosed(_: *c.AdwDialog, data: ?*anyopaque) callconv(.c) void {
    const state = ui.cast(*State, data.?);
    state.allocator.destroy(state);
}

fn group(page: *c.AdwPreferencesPage, title: [*:0]const u8, description: ?[*:0]const u8) *c.AdwPreferencesGroup {
    const g = ui.cast(*c.AdwPreferencesGroup, c.adw_preferences_group_new());
    c.adw_preferences_group_set_title(g, title);
    if (description) |d| c.adw_preferences_group_set_description(g, d);
    c.adw_preferences_page_add(page, g);
    return g;
}

fn switchRow(g: *c.AdwPreferencesGroup, title: [*:0]const u8, subtitle: [*:0]const u8, active: bool) *c.AdwSwitchRow {
    const row = c.adw_switch_row_new();
    c.adw_preferences_row_set_title(ui.cast(*c.AdwPreferencesRow, row), title);
    c.adw_action_row_set_subtitle(ui.cast(*c.AdwActionRow, row), subtitle);
    c.adw_switch_row_set_active(ui.cast(*c.AdwSwitchRow, row), @intFromBool(active));
    c.adw_preferences_group_add(g, row);
    return ui.cast(*c.AdwSwitchRow, row);
}

/// A row that opens on its switch, to set what it turns on
fn expanderRow(g: *c.AdwPreferencesGroup, title: [*:0]const u8, subtitle: [*:0]const u8, enabled: bool) *c.AdwExpanderRow {
    const row = c.adw_expander_row_new();
    const er = ui.cast(*c.AdwExpanderRow, row);
    c.adw_preferences_row_set_title(ui.cast(*c.AdwPreferencesRow, row), title);
    c.adw_expander_row_set_subtitle(er, subtitle);
    c.adw_expander_row_set_show_enable_switch(er, 1);
    c.adw_expander_row_set_enable_expansion(er, @intFromBool(enabled));
    c.adw_preferences_group_add(g, row);
    return er;
}

fn spinRow(parent: *c.AdwExpanderRow, title: [*:0]const u8, subtitle: [*:0]const u8, min: f64, max: f64, value: anytype) *c.AdwSpinRow {
    const row = c.adw_spin_row_new_with_range(min, max, 1);
    c.adw_preferences_row_set_title(ui.cast(*c.AdwPreferencesRow, row), title);
    c.adw_action_row_set_subtitle(ui.cast(*c.AdwActionRow, row), subtitle);
    c.adw_spin_row_set_value(ui.cast(*c.AdwSpinRow, row), @floatFromInt(value));
    c.adw_expander_row_add_row(parent, row);
    return ui.cast(*c.AdwSpinRow, row);
}
