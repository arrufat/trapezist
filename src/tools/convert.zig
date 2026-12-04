//! The Export dialog: what format to write the document's pages in, as `mutool convert`
//! does, and for images their resolution. Books can be written as PDF.

const std = @import("std");
const c = @import("c");
const ui = @import("../ui.zig");
const tools = @import("../tools.zig");
const dialogs = @import("../dialogs.zig");

pub const Format = enum {
    pdf,
    png,
    text,
    docx,
    odt,

    fn label(f: Format) [*:0]const u8 {
        return switch (f) {
            .pdf => "PDF",
            .png => "Images (PNG)",
            .text => "Plain Text",
            .docx => "Word Document (DOCX)",
            .odt => "OpenDocument Text (ODT)",
        };
    }

    fn describe(f: Format) [*:0]const u8 {
        return switch (f) {
            .pdf => "The pages as they are laid out now",
            .png => "One image for each page, in a folder",
            .text => "The words alone, without the layout",
            .docx, .odt => "Editable, with the layout approximated",
        };
    }

    /// MuPDF's name for the writer
    pub fn writer(f: Format) [*:0]const u8 {
        return switch (f) {
            .pdf => "pdf",
            .png => "png",
            .text => "text",
            .docx => "docx",
            .odt => "odt",
        };
    }

    pub fn extension(f: Format) []const u8 {
        return switch (f) {
            .pdf => "pdf",
            .png => "png",
            .text => "txt",
            .docx => "docx",
            .odt => "odt",
        };
    }

    /// What the save dialog lists
    pub fn files(f: Format) dialogs.Files {
        return switch (f) {
            .pdf => .pdf,
            .png => .png,
            .text => .text,
            .docx => .docx,
            .odt => .odt,
        };
    }
};

pub const Options = struct {
    format: Format = .png,
    /// For images
    dpi: u16 = 150,
};

var last: Options = .{};

const State = struct {
    allocator: std.mem.Allocator,
    dialog: tools.Dialog,
    chosen: tools.Callback(Options),
    /// The formats offered, in the combo's order
    formats: []const Format,
    combo: *c.AdwComboRow,
    dpi: *c.AdwSpinRow,

    fn format(self: *const State) Format {
        const i = c.adw_combo_row_get_selected(self.combo);
        return if (i < self.formats.len) self.formats[i] else self.formats[0];
    }
};

const pdf_formats = [_]Format{ .png, .text, .docx, .odt };
const book_formats = [_]Format{ .pdf, .png, .text, .docx, .odt };

/// Show the dialog over `parent`; a PDF is not offered as PDF. Choosing Export closes it
/// and calls `onChosen`.
pub fn show(
    allocator: std.mem.Allocator,
    parent: *c.GtkWidget,
    is_pdf: bool,
    comptime T: type,
    target: *T,
    comptime onChosen: fn (*T, Options) void,
) void {
    const state = allocator.create(State) catch return;
    const formats: []const Format = if (is_pdf) &pdf_formats else &book_formats;
    const d = tools.Dialog.create("Export", "_Export…", false);
    const g = d.group("Every Page", null);

    var labels: [book_formats.len + 1]?[*:0]const u8 = @splat(null);
    for (formats, 0..) |f, i| labels[i] = f.label();
    const model = c.gtk_string_list_new(@ptrCast(&labels));
    const combo = ui.cast(*c.AdwComboRow, c.adw_combo_row_new());
    c.adw_combo_row_set_model(combo, ui.cast(*c.GListModel, model));
    c.g_object_unref(model);
    c.adw_preferences_row_set_title(ui.cast(*c.AdwPreferencesRow, combo), "Format");
    const at = std.mem.indexOfScalar(Format, formats, last.format) orelse 0;
    c.adw_combo_row_set_selected(combo, @intCast(at));
    c.adw_preferences_group_add(g, ui.cast(*c.GtkWidget, combo));

    const dpi_row = c.adw_spin_row_new_with_range(36, 600, 1);
    c.adw_preferences_row_set_title(ui.cast(*c.AdwPreferencesRow, dpi_row), "Resolution");
    c.adw_action_row_set_subtitle(ui.cast(*c.AdwActionRow, dpi_row), "Dots per inch");
    c.adw_spin_row_set_value(ui.cast(*c.AdwSpinRow, dpi_row), @floatFromInt(last.dpi));
    c.adw_preferences_group_add(g, dpi_row);

    state.* = .{
        .allocator = allocator,
        .dialog = d,
        .chosen = .init(T, target, onChosen),
        .formats = formats,
        .combo = combo,
        .dpi = ui.cast(*c.AdwSpinRow, dpi_row),
    };
    ui.connect(combo, "notify::selected", &onFormat, state);
    ui.connect(d.ok, "clicked", &onExport, state);
    update(state);
    d.present(parent, State, state);
}

/// Say what the format keeps, and ask the resolution of images only
fn update(state: *State) void {
    const f = state.format();
    c.adw_action_row_set_subtitle(ui.cast(*c.AdwActionRow, state.combo), f.describe());
    c.gtk_widget_set_visible(ui.cast(*c.GtkWidget, state.dpi), @intFromBool(f == .png));
}

fn onFormat(_: *c.AdwComboRow, _: ?*c.GParamSpec, data: ?*anyopaque) callconv(.c) void {
    update(ui.cast(*State, data.?));
}

fn onExport(_: *c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    const state = ui.cast(*State, data.?);
    last = .{ .format = state.format(), .dpi = @intFromFloat(c.adw_spin_row_get_value(state.dpi)) };
    const chosen = state.chosen;
    state.dialog.close();
    chosen.run(last);
}
