//! Export dialog, as `mutool convert`. PDF to PDF copies pages whole, which is how pages
//! are extracted

const std = @import("std");
const c = @import("c");
const ui = @import("../ui.zig");
const i18n = @import("../i18n.zig");
const tr = i18n.tr;
const rows = @import("../rows.zig");
const tools = @import("../tools.zig");
const dialogs = @import("../dialogs.zig");
const PagePicker = @import("../PagePicker.zig");

pub const Format = enum {
    pdf,
    png,
    svg,
    cbz,
    text,
    html,
    docx,
    odt,

    /// Marked for translation, as `rows.comboRow` takes it
    fn label(f: Format) [*:0]const u8 {
        return switch (f) {
            .pdf => "PDF",
            .png => i18n.mark("Images (PNG)"),
            .svg => i18n.mark("Vector Images (SVG)"),
            .cbz => i18n.mark("Comic Book (CBZ)"),
            .text => i18n.mark("Plain Text"),
            .html => i18n.mark("Web Page (HTML)"),
            .docx => i18n.mark("Word (DOCX)"),
            .odt => i18n.mark("OpenDocument (ODT)"),
        };
    }

    fn describe(f: Format, own: ?Format) [*:0]const u8 {
        if (f == own) return tr("Pages as they are, with links, forms and annotations");
        return switch (f) {
            .pdf => tr("Pages as laid out now"),
            .png => tr("One image per page, in a folder"),
            .svg => tr("One scalable image per page, in a folder"),
            .cbz => tr("Page images in one file, for comic readers"),
            .text => tr("Text without the layout"),
            .html => tr("Text and layout, for browsers"),
            .docx, .odt => tr("Editable, with an approximate layout"),
        };
    }

    /// Pages are images, drawn at a resolution
    pub fn drawn(f: Format) bool {
        return f == .png or f == .cbz;
    }

    /// One file per page, in a folder
    pub fn perPage(f: Format) bool {
        return f == .png or f == .svg;
    }

    pub fn writer(f: Format) [*:0]const u8 {
        return switch (f) {
            .pdf => "pdf",
            .png => "png",
            .svg => "svg",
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

    pub fn files(f: Format) dialogs.Files {
        return switch (f) {
            .pdf => .pdf,
            .png => .png,
            .svg => .svg,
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

    /// Image resolution, or PDF compression
    pub fn writerOptions(opts: Options, buf: []u8) [:0]const u8 {
        if (opts.format.drawn()) return std.fmt.bufPrintSentinel(buf, "resolution={d}", .{opts.dpi}, 0) catch "";
        return if (opts.format == .pdf) "compress" else "";
    }
};

/// Overrides the last choices, e.g. to extract 0-based `pages`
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
    /// Null if Export can't write the document's format
    own: ?Format,
    combo: *c.AdwComboRow,
    dpi: *c.AdwSpinRow,
    pages: PagePicker,

    fn format(self: *const State) Format {
        const i = c.adw_combo_row_get_selected(self.combo);
        return if (i < formats.len) formats[i] else formats[0];
    }
};

/// The document's own format copies its pages
const formats = [_]Format{ .pdf, .png, .svg, .cbz, .text, .html, .docx, .odt };

/// Starts from the last choices or `preset`; Export closes it and calls `onChosen`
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
    const d = tools.Dialog.create(tr("Export"), tr("_Export…"), false);
    // Room for format names beside the row title
    d.setWidth(560);

    const fg = d.group("", null);
    var labels: [formats.len:null]?[*:0]const u8 = @splat(null);
    for (formats, 0..) |f, i| labels[i] = f.label();
    const combo = rows.comboRow(fg, tr("Format"), &labels, std.mem.findScalar(Format, &formats, start.format) orelse 0);
    const dpi_row = rows.spinRow(fg, tr("Resolution"), tr("Dots per inch"), 36, 600, @floatFromInt(start.dpi));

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
