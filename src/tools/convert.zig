//! The Export dialog: what format to write the document's pages in, as `mutool convert`
//! does, which pages, and for images their resolution. Books can be written as PDF; a
//! PDF's pages are copied whole into a new one, which is how pages are extracted.

const std = @import("std");
const c = @import("c");
const ui = @import("../ui.zig");
const tools = @import("../tools.zig");
const dialogs = @import("../dialogs.zig");
const page_ranges = @import("../page_ranges.zig");

pub const Format = enum {
    pdf,
    png,
    cbz,
    text,
    html,
    docx,
    odt,

    fn label(f: Format) [*:0]const u8 {
        return switch (f) {
            .pdf => "PDF",
            .png => "Images (PNG)",
            .cbz => "Comic Book (CBZ)",
            .text => "Plain Text",
            .html => "Web Page (HTML)",
            .docx => "Word (DOCX)",
            .odt => "OpenDocument (ODT)",
        };
    }

    /// What it keeps, as the document's `own` format or not
    fn describe(f: Format, own: ?Format) [*:0]const u8 {
        if (f == own) return "The pages copied as they are, links, forms and annotations too";
        return switch (f) {
            .pdf => "The pages as they are laid out now",
            .png => "One image for each page, in a folder",
            .cbz => "An image of each page in one file, for ebook readers",
            .text => "The words alone, without the layout",
            .html => "The text and its layout, for a browser",
            .docx, .odt => "Editable, with the layout approximated",
        };
    }

    /// Whether its pages are images, drawn at a resolution
    pub fn drawn(f: Format) bool {
        return f == .png or f == .cbz;
    }

    /// MuPDF's name for the writer
    pub fn writer(f: Format) [*:0]const u8 {
        return switch (f) {
            .pdf => "pdf",
            .png => "png",
            .cbz => "cbz",
            .text => "text",
            .html => "html",
            .docx => "docx",
            .odt => "odt",
        };
    }

    pub fn extension(f: Format) []const u8 {
        return switch (f) {
            .text => "txt",
            else => @tagName(f),
        };
    }

    /// What the save dialog lists
    pub fn files(f: Format) dialogs.Files {
        return switch (f) {
            .pdf => .pdf,
            .png => .png,
            .cbz => .cbz,
            .text => .text,
            .html => .html,
            .docx => .docx,
            .odt => .odt,
        };
    }
};

pub const Which = enum { all, current, range };

pub const Options = struct {
    format: Format = .png,
    /// For images
    dpi: u16 = 150,
    which: Which = .all,
    /// With `which` .range: pages from 1, as "1-3, 7"
    range: [256]u8 = @splat(0),
    range_len: usize = 0,

    pub fn rangeText(self: *const Options) []const u8 {
        return self.range[0..self.range_len];
    }
};

/// What to start from instead of the last choices, as to extract pages: those `pages`,
/// from 0, as `format`
pub const Preset = struct {
    format: Format,
    pages: []const usize,
};

var last: Options = .{};

const State = struct {
    allocator: std.mem.Allocator,
    dialog: tools.Dialog,
    chosen: tools.Callback(Options),
    page_count: usize,
    /// The document's own format, if it is one Export writes
    own: ?Format,
    combo: *c.AdwComboRow,
    dpi: *c.AdwSpinRow,
    which: *c.AdwComboRow,
    range: *c.GtkEditable,

    fn format(self: *const State) Format {
        const i = c.adw_combo_row_get_selected(self.combo);
        return if (i < formats.len) formats[i] else formats[0];
    }

    fn whichPages(self: *const State) Which {
        return @fromBackingInt(@intCast(@min(c.adw_combo_row_get_selected(self.which), 2)));
    }
};

/// The document's own among them, as a copy of its pages
const formats = [_]Format{ .pdf, .png, .cbz, .text, .html, .docx, .odt };

fn comboRow(g: *c.AdwPreferencesGroup, title: [*:0]const u8, labels: [*:null]const ?[*:0]const u8, selected: usize) *c.AdwComboRow {
    const model = c.gtk_string_list_new(@ptrCast(labels));
    const combo = ui.cast(*c.AdwComboRow, c.adw_combo_row_new());
    c.adw_combo_row_set_model(combo, ui.cast(*c.GListModel, model));
    c.g_object_unref(model);
    c.adw_preferences_row_set_title(ui.cast(*c.AdwPreferencesRow, combo), title);
    c.adw_combo_row_set_selected(combo, @intCast(selected));
    c.adw_preferences_group_add(g, ui.cast(*c.GtkWidget, combo));
    return combo;
}

/// Show the dialog over `parent`, for a document of `page_count` pages in its `own` format,
/// if Export writes it, from the last choices or `preset`. Choosing Export closes it and
/// calls `onChosen`.
pub fn show(
    allocator: std.mem.Allocator,
    parent: *c.GtkWidget,
    own: ?Format,
    page_count: usize,
    preset: ?Preset,
    comptime T: type,
    target: *T,
    comptime onChosen: fn (*T, Options) void,
) void {
    const state = allocator.create(State) catch return;
    var start = last;
    if (preset) |p| {
        start.format = p.format;
        start.which = .range;
        const text = page_ranges.format(&start.range, p.pages) orelse "";
        start.range_len = text.len;
    }
    const d = tools.Dialog.create("Export", "_Export…", false);
    // Room for the formats' names beside their row's title
    d.setWidth(560);

    const fg = d.group("", null);
    var labels: [formats.len:null]?[*:0]const u8 = @splat(null);
    for (formats, 0..) |f, i| labels[i] = f.label();
    const combo = comboRow(fg, "Format", &labels, std.mem.indexOfScalar(Format, &formats, start.format) orelse 0);
    const dpi_row = c.adw_spin_row_new_with_range(36, 600, 1);
    c.adw_preferences_row_set_title(ui.cast(*c.AdwPreferencesRow, dpi_row), "Resolution");
    c.adw_action_row_set_subtitle(ui.cast(*c.AdwActionRow, dpi_row), "Dots per inch");
    c.adw_spin_row_set_value(ui.cast(*c.AdwSpinRow, dpi_row), @floatFromInt(start.dpi));
    c.adw_preferences_group_add(fg, dpi_row);

    const pg = d.group("", null);
    const which_labels = [_:null]?[*:0]const u8{ "All", "Current Page", "Range" };
    const which = comboRow(pg, "Pages", &which_labels, @backingInt(start.which));
    const range = c.adw_entry_row_new();
    c.adw_preferences_row_set_title(ui.cast(*c.AdwPreferencesRow, range), "Range, as 1-3, 7");
    var range_buf: [start.range.len + 1]u8 = @splat(0);
    @memcpy(range_buf[0..start.range_len], start.rangeText());
    c.gtk_editable_set_text(ui.cast(*c.GtkEditable, range), &range_buf);
    c.adw_preferences_group_add(pg, range);
    c.gtk_widget_set_visible(ui.cast(*c.GtkWidget, pg), @intFromBool(page_count > 1));

    state.* = .{
        .allocator = allocator,
        .dialog = d,
        .chosen = .init(T, target, onChosen),
        .page_count = page_count,
        .own = own,
        .combo = combo,
        .dpi = ui.cast(*c.AdwSpinRow, dpi_row),
        .which = which,
        .range = ui.cast(*c.GtkEditable, range),
    };
    ui.connect(combo, "notify::selected", &onNotify, state);
    ui.connect(which, "notify::selected", &onNotify, state);
    ui.connect(range, "changed", &onChanged, state);
    ui.connect(d.ok, "clicked", &onExport, state);
    update(state);
    d.present(parent, State, state);
}

/// Say what the format keeps, ask the resolution of images only, and the range when
/// pages are chosen by it, which must name some
fn update(state: *State) void {
    const f = state.format();
    c.adw_action_row_set_subtitle(ui.cast(*c.AdwActionRow, state.combo), f.describe(state.own));
    c.gtk_widget_set_visible(ui.cast(*c.GtkWidget, state.dpi), @intFromBool(f.drawn()));

    const by_range = state.whichPages() == .range and state.page_count > 1;
    const range_w = ui.cast(*c.GtkWidget, state.range);
    c.gtk_widget_set_visible(range_w, @intFromBool(by_range));
    var ok = true;
    if (by_range) {
        const text = std.mem.span(c.gtk_editable_get_text(state.range));
        const pages = page_ranges.parse(state.allocator, text, state.page_count) catch null;
        ok = pages != null and text.len <= last.range.len;
        if (pages) |p| state.allocator.free(p);
        if (ok or text.len == 0) c.gtk_widget_remove_css_class(range_w, "error") else c.gtk_widget_add_css_class(range_w, "error");
    }
    c.gtk_widget_set_sensitive(state.dialog.ok, @intFromBool(ok));
}

fn onNotify(_: *c.GObject, _: ?*c.GParamSpec, data: ?*anyopaque) callconv(.c) void {
    update(ui.cast(*State, data.?));
}

fn onChanged(_: *c.GtkEditable, data: ?*anyopaque) callconv(.c) void {
    update(ui.cast(*State, data.?));
}

fn onExport(_: *c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    const state = ui.cast(*State, data.?);
    const text = std.mem.span(c.gtk_editable_get_text(state.range));
    last = .{
        .format = state.format(),
        .dpi = @intFromFloat(c.adw_spin_row_get_value(state.dpi)),
        .which = if (state.page_count > 1) state.whichPages() else .all,
        .range_len = @min(text.len, last.range.len),
    };
    @memcpy(last.range[0..last.range_len], text[0..last.range_len]);
    const chosen = state.chosen;
    state.dialog.close();
    chosen.run(last);
}
