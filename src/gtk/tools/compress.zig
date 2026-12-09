//! Compress dialog: a level of compression, or `mutool clean`'s options one by one; choices
//! last while the app runs

const std = @import("std");
const c = @import("c");
const ui = @import("../ui.zig");
const i18n = @import("../i18n.zig");
const tr = i18n.tr;
const rows = @import("../rows.zig");
const tools = @import("../tools.zig");
const Document = @import("core").Document;
pub const Options = Document.Files.CompressOptions;

/// Each level adds to the one before; marked for translation
const garbage_levels = [_][*:0]const u8{
    i18n.mark("Keep every object"),
    i18n.mark("Remove unused objects"),
    i18n.mark("Remove unused objects and renumber the rest"),
    i18n.mark("Also merge duplicate objects"),
    i18n.mark("Also merge duplicate streams, slowest"),
};

const DEFAULT_DPI = Document.Files.CompressLevel.balanced.options().image_dpi.?;
const DEFAULT_QUALITY = Document.Files.CompressLevel.balanced.options().jpeg_quality.?;

const Level = enum(u2) {
    lossless,
    balanced,
    smallest,
    custom,

    const labels = [_:null]?[*:0]const u8{ i18n.mark("Lossless"), i18n.mark("Balanced"), i18n.mark("Smallest"), i18n.mark("Custom") };

    fn subtitle(self: Level) [*:0]const u8 {
        return switch (self) {
            .lossless => tr("Pages look the same"),
            .balanced => tr("Images at 150 dpi"),
            .smallest => tr("Images at 100 dpi, in lower quality"),
            .custom => tr("Choose each step"),
        };
    }

    /// Null for custom
    fn options(self: Level) ?Options {
        return switch (self) {
            .lossless => Document.Files.CompressLevel.lossless.options(),
            .balanced => Document.Files.CompressLevel.balanced.options(),
            .smallest => Document.Files.CompressLevel.smallest.options(),
            .custom => null,
        };
    }
};

var last: Options = Level.balanced.options().?;
var last_level: Level = .balanced;

const State = struct {
    allocator: std.mem.Allocator,
    dialog: tools.Dialog,
    chosen: tools.Callback(Options),
    level_row: *c.AdwComboRow,
    /// Shown for a custom level
    steps: [3]*c.AdwPreferencesGroup,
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

/// Compress closes it and calls `onChosen`
pub fn show(
    allocator: std.mem.Allocator,
    parent: *c.GtkWidget,
    unsaved: bool,
    comptime T: type,
    target: *T,
    comptime onChosen: fn (*T, Options) void,
) void {
    const state = allocator.create(State) catch return;
    const d = tools.Dialog.create(tr("Compress PDF"), tr("C_ompress…"), unsaved);

    const levels = d.group(null, null);
    const level_row = rows.comboRow(levels, tr("Compression"), &Level.labels, @backingInt(last_level));
    const grayscale = rows.switchRow(levels, tr("Grayscale"), tr("Turn colors gray, for black and white printing"), last.grayscale);

    const objects = d.group(tr("Objects"), null);
    const garbage_row = ui.cast(*c.AdwActionRow, c.adw_action_row_new());
    c.adw_preferences_row_set_title(ui.cast(*c.AdwPreferencesRow, garbage_row), tr("Garbage Collection"));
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
    c.adw_action_row_set_subtitle(garbage_row, tr(garbage_levels[last.garbage]));
    ui.connect(scale, "value-changed", &onGarbageChanged, state);

    const object_streams = rows.switchRow(objects, tr("Object Streams"), tr("Pack objects into compressed streams"), last.object_streams);
    const max_effort = rows.switchRow(objects, tr("Maximum Effort"), tr("Slower, slightly smaller"), last.max_effort);

    const content = d.group(tr("Content"), null);
    const clean_content = rows.switchRow(content, tr("Clean Content Streams"), tr("Rewrite page drawing more compactly"), last.clean_content);
    const sanitize = rows.switchRow(content, tr("Remove Invisible Content"), tr("Drop drawing that isn't seen"), last.sanitize);
    const subset_fonts = rows.switchRow(content, tr("Subset Fonts"), tr("Keep only the characters used, experimental"), last.subset_fonts);

    const images = d.group(tr("Images"), tr("An image is replaced only if the new one is smaller"));
    const downsample = rows.expanderRow(images, tr("Downsample"), tr("Reduce images to a resolution"), last.image_dpi != null);
    const dpi = rows.spinRow(downsample, tr("Resolution"), tr("Dots per inch, for images above 1.5× this"), 36, 600, @floatFromInt(last.image_dpi orelse DEFAULT_DPI));
    const recompress = rows.expanderRow(images, tr("Recompress as JPEG"), tr("Lossy, for color and gray images"), last.jpeg_quality != null);
    const quality = rows.spinRow(recompress, tr("Quality"), tr("1 is the smallest, 100 the best"), 1, 100, @floatFromInt(last.jpeg_quality orelse DEFAULT_QUALITY));

    state.* = .{
        .allocator = allocator,
        .dialog = d,
        .chosen = .init(T, target, onChosen),
        .level_row = level_row,
        .steps = .{ objects, content, images },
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
    showLevel(state);
    ui.connect(level_row, "notify::selected", &onLevelChanged, state);
    ui.connect(d.ok, "clicked", &onCompress, state);
    d.present(parent, State, state);
}

fn level(state: *const State) Level {
    return @fromBackingInt(@intCast(@min(c.adw_combo_row_get_selected(state.level_row), @backingInt(Level.custom))));
}

/// The steps show only for a custom level
fn showLevel(state: *State) void {
    const l = level(state);
    c.adw_action_row_set_subtitle(ui.cast(*c.AdwActionRow, state.level_row), l.subtitle());
    for (state.steps) |g| c.gtk_widget_set_visible(ui.cast(*c.GtkWidget, g), @intFromBool(l == .custom));
}

/// A level sets the steps, which a custom level starts from
fn onLevelChanged(_: *c.GObject, _: ?*c.GParamSpec, data: ?*anyopaque) callconv(.c) void {
    const state = ui.cast(*State, data.?);
    if (level(state).options()) |o| {
        c.gtk_range_set_value(state.garbage_scale, @floatFromInt(o.garbage));
        for ([_]struct { *c.AdwSwitchRow, bool }{
            .{ state.object_streams, o.object_streams },
            .{ state.max_effort, o.max_effort },
            .{ state.clean_content, o.clean_content },
            .{ state.sanitize, o.sanitize },
            .{ state.subset_fonts, o.subset_fonts },
        }) |s| c.adw_switch_row_set_active(s[0], @intFromBool(s[1]));
        c.adw_expander_row_set_enable_expansion(state.downsample, @intFromBool(o.image_dpi != null));
        if (o.image_dpi) |v| c.adw_spin_row_set_value(state.dpi, @floatFromInt(v));
        c.adw_expander_row_set_enable_expansion(state.recompress, @intFromBool(o.jpeg_quality != null));
        if (o.jpeg_quality) |v| c.adw_spin_row_set_value(state.quality, @floatFromInt(v));
    }
    showLevel(state);
}

fn garbageLevel(range: *c.GtkRange) u3 {
    const v = @round(c.gtk_range_get_value(range));
    return @intFromFloat(std.math.clamp(v, 0.0, @as(f64, garbage_levels.len - 1)));
}

fn onGarbageChanged(range: *c.GtkRange, data: ?*anyopaque) callconv(.c) void {
    const state = ui.cast(*State, data.?);
    c.adw_action_row_set_subtitle(state.garbage_row, tr(garbage_levels[garbageLevel(range)]));
}

fn onCompress(_: *c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    const state = ui.cast(*State, data.?);
    last = state.options();
    last_level = level(state);
    const chosen = state.chosen;
    // Frees the state
    state.dialog.close();
    chosen.run(last);
}
