//! The Export dialog: what format to write the document's pages in, as `mutool convert`
//! does, which pages, and for images their resolution. Books can be written as PDF; a
//! PDF's pages are copied whole into a new one, which is how pages are extracted.

const std = @import("std");
const c = @import("c");
const ui = @import("../ui.zig");
const rows = @import("../rows.zig");
const tools = @import("../tools.zig");
const dialogs = @import("../dialogs.zig");
const PagePicker = @import("../PagePicker.zig");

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

pub const Options = struct {
    format: Format = .png,
    /// For images
    dpi: u16 = 150,
    pages: PagePicker.Choice = .{},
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
    pages: PagePicker,

    fn format(self: *const State) Format {
        const i = c.adw_combo_row_get_selected(self.combo);
        return if (i < formats.len) formats[i] else formats[0];
    }
};

/// The document's own among them, as a copy of its pages
const formats = [_]Format{ .pdf, .png, .cbz, .text, .html, .docx, .odt };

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
        start.pages = .of(p.pages);
    }
    const d = tools.Dialog.create("Export", "_Export…", false);
    // Room for the formats' names beside their row's title
    d.setWidth(560);

    const fg = d.group("", null);
    var labels: [formats.len:null]?[*:0]const u8 = @splat(null);
    for (formats, 0..) |f, i| labels[i] = f.label();
    const combo = rows.comboRow(fg, "Format", &labels, std.mem.findScalar(Format, &formats, start.format) orelse 0);
    const dpi_row = rows.spinRow(fg, "Resolution", "Dots per inch", 36, 600, @floatFromInt(start.dpi));

    const pages = PagePicker.add(d.group("", null), start.pages, page_count);

    state.* = .{
        .allocator = allocator,
        .dialog = d,
        .chosen = .init(T, target, onChosen),
        .page_count = page_count,
        .own = own,
        .combo = combo,
        .dpi = ui.cast(*c.AdwSpinRow, dpi_row),
        .pages = pages,
    };
    ui.connect(combo, "notify::selected", &onNotify, state);
    pages.connect(&onNotify, state);
    ui.connect(d.ok, "clicked", &onExport, state);
    update(state);
    d.present(parent, State, state);
}

/// Say what the format keeps, ask the resolution of images only, and the pages, which
/// must be there
fn update(state: *State) void {
    const f = state.format();
    c.adw_action_row_set_subtitle(ui.cast(*c.AdwActionRow, state.combo), f.describe(state.own));
    c.gtk_widget_set_visible(ui.cast(*c.GtkWidget, state.dpi), @intFromBool(f.drawn()));
    c.gtk_widget_set_sensitive(state.dialog.ok, @intFromBool(state.pages.update(state.allocator)));
}

fn onNotify(_: *c.GObject, _: ?*c.GParamSpec, data: ?*anyopaque) callconv(.c) void {
    update(ui.cast(*State, data.?));
}

fn onExport(_: *c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    const state = ui.cast(*State, data.?);
    last = .{
        .format = state.format(),
        .dpi = @intFromFloat(c.adw_spin_row_get_value(state.dpi)),
        .pages = state.pages.choice(),
    };
    const chosen = state.chosen;
    state.dialog.close();
    chosen.run(last);
}
