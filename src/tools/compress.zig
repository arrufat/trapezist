//! The Compress dialog: how to rewrite a PDF smaller, with the options of `mutool clean`.
//! The choices are kept for the next time, while the app runs.

const std = @import("std");
const c = @import("c");
const ui = @import("../ui.zig");
const rows = @import("../rows.zig");
const tools = @import("../tools.zig");
const Document = @import("../Document.zig");
pub const Options = Document.CompressOptions;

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
    dialog: tools.Dialog,
    chosen: tools.Callback(Options),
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
    grayscale: *c.AdwSwitchRow,

    fn options(self: *const State) Options {
        return .{
            .garbage = garbageLevel(self.garbage_scale),
            .object_streams = rows.isOn(self.object_streams),
            .max_effort = rows.isOn(self.max_effort),
            .clean_content = rows.isOn(self.clean_content),
            .sanitize = rows.isOn(self.sanitize),
            .subset_fonts = rows.isOn(self.subset_fonts),
            .image_dpi = if (c.adw_expander_row_get_enable_expansion(self.downsample) != 0)
                @intFromFloat(c.adw_spin_row_get_value(self.dpi))
            else
                null,
            .jpeg_quality = if (c.adw_expander_row_get_enable_expansion(self.recompress) != 0)
                @intFromFloat(c.adw_spin_row_get_value(self.quality))
            else
                null,
            .grayscale = rows.isOn(self.grayscale),
        };
    }
};

/// Show the dialog over `parent`; choosing Compress closes it and calls `onChosen`
pub fn show(
    allocator: std.mem.Allocator,
    parent: *c.GtkWidget,
    unsaved: bool,
    comptime T: type,
    target: *T,
    comptime onChosen: fn (*T, Options) void,
) void {
    const state = allocator.create(State) catch return;
    const d = tools.Dialog.create("Compress PDF", "C_ompress…", unsaved);

    const objects = d.group("Objects", null);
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

    const object_streams = rows.switchRow(objects, "Object Streams", "Pack objects into compressed streams", last.object_streams);
    const max_effort = rows.switchRow(objects, "Maximum Effort", "Slower, for slightly smaller streams", last.max_effort);

    const content = d.group("Content", null);
    const clean_content = rows.switchRow(content, "Clean Content Streams", "Rewrite page drawing in a tidier form", last.clean_content);
    const sanitize = rows.switchRow(content, "Remove Invisible Content", "Drop drawing that has no effect on the page", last.sanitize);
    const subset_fonts = rows.switchRow(content, "Subset Fonts", "Keep only the characters used; experimental", last.subset_fonts);

    const images = d.group("Images", "Each image is replaced only where the new one is smaller");
    const downsample = rows.expanderRow(images, "Downsample", "Bring sharper images down to a resolution", last.image_dpi != null);
    const dpi = rows.spinRow(downsample, "Resolution", "Dots per inch; images above 1.5× this are reduced", 36, 600, @floatFromInt(last.image_dpi orelse DEFAULT_DPI));
    const recompress = rows.expanderRow(images, "Recompress as JPEG", "Lossy, for color and gray images", last.jpeg_quality != null);
    const quality = rows.spinRow(recompress, "Quality", "From 1, the smallest, to 100", 1, 100, @floatFromInt(last.jpeg_quality orelse DEFAULT_QUALITY));

    const color = d.group("Color", null);
    const grayscale = rows.switchRow(color, "Grayscale", "Turn every color gray, for printing in black", last.grayscale);

    state.* = .{
        .allocator = allocator,
        .dialog = d,
        .chosen = .init(T, target, onChosen),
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
        .grayscale = grayscale,
    };
    ui.connect(d.ok, "clicked", &onCompress, state);
    d.present(parent, State, state);
}

fn garbageLevel(range: *c.GtkRange) u3 {
    const v = @round(c.gtk_range_get_value(range));
    return @intFromFloat(std.math.clamp(v, 0.0, @as(f64, garbage_levels.len - 1)));
}

fn onGarbageChanged(range: *c.GtkRange, data: ?*anyopaque) callconv(.c) void {
    const state = ui.cast(*State, data.?);
    c.adw_action_row_set_subtitle(state.garbage_row, garbage_levels[garbageLevel(range)]);
}

fn onCompress(_: *c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    const state = ui.cast(*State, data.?);
    last = state.options();
    const chosen = state.chosen;
    // Closing frees the state
    state.dialog.close();
    chosen.run(last);
}
