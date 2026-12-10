//! Pages per Sheet dialog: several pages on each sheet of a new PDF, as for handouts,
//! with a preview of the sheets of the first file

const std = @import("std");
const c = @import("c");
const ui = @import("../ui.zig");
const i18n = @import("../i18n.zig");
const tr = i18n.tr;
const rows = @import("../rows.zig");
const tools = @import("../tools.zig");
const preview_pane = @import("preview.zig");
const Document = @import("core").Document;
const PT_PER_MM = @import("core").geometry.PT_PER_MM;

pub const Options = Document.Files.NUp;

const counts = [_]u8{ 2, 4, 6, 9, 16 };
const count_labels = [_:null]?[*:0]const u8{ "2", "4", "6", "9", "16" };

/// Paper sizes, width and height in points, portrait
pub const papers = [_][2]f32{ .{ 595.28, 841.89 }, .{ 841.89, 1190.55 }, .{ 612, 792 }, .{ 612, 1008 } };
pub const paper_labels = [_:null]?[*:0]const u8{
    "A4",
    "A3",
    // Translators: US Letter paper
    i18n.mark("Letter"),
    // Translators: US Legal paper
    i18n.mark("Legal"),
};

/// Null keeps the first page's size
const sheets = blk: {
    var all: [papers.len + 1]?[2]f32 = undefined;
    all[0] = null;
    for (papers, all[1..]) |p, *s| s.* = p;
    break :blk all;
};
const sheet_labels = [_:null]?[*:0]const u8{
    // Translators: the sheets are as large as the pages put on them
    i18n.mark("Same as the Pages"),
} ++ paper_labels;

/// The last choices, kept for the session
var last: struct { count: usize = 1, sheet: usize = 0, margin_mm: f64 = 5, borders: bool = false } = .{};

/// A page drawn for the preview, at `px` wide
const Drawn = struct { page: usize, px: c_int, rendered: preview_pane.Page };

const State = struct {
    allocator: std.mem.Allocator,
    dialog: tools.Dialog,
    chosen: tools.Callback(Options),
    count: *c.AdwComboRow,
    sheet: *c.AdwComboRow,
    margin: *c.AdwSpinRow,
    borders: *c.AdwSwitchRow,
    preview: preview_pane.Preview,
    /// The first file, for the preview; null if it won't open
    doc: ?*Document,
    drawn: [16]?Drawn = @splat(null),

    pub fn deinit(self: *State) void {
        dropDrawn(self);
        if (self.doc) |d| d.deinit();
    }
};

fn dropDrawn(state: *State) void {
    for (&state.drawn) |*slot| if (slot.*) |d| {
        d.rendered.deinit();
        slot.* = null;
    };
}

/// For `paths`, the first previewed, opened with `password`; Arrange closes it and calls
/// `onChosen`
pub fn show(
    allocator: std.mem.Allocator,
    io: std.Io,
    parent: *c.GtkWidget,
    paths: []const [:0]const u8,
    password: ?[:0]const u8,
    unsaved: bool,
    comptime T: type,
    target: *T,
    comptime onChosen: fn (*T, Options) void,
) void {
    const state = allocator.create(State) catch return;
    const d = tools.Dialog.create(tr("Pages per Sheet"), tr("_Arrange…"), unsaved);
    const preview = preview_pane.besideSettings(d);

    const g = d.group(null, tr("Each page is scaled to fit, in rows from the top left"));
    const count = rows.comboRow(g, tr("Pages per Sheet"), &count_labels, last.count);
    const sheet = rows.comboRow(g, tr("Sheet Size"), &sheet_labels, last.sheet);
    const margin = rows.spinRow(g, tr("Margins"), tr("Around and between the pages"), 0, 50, last.margin_mm);
    rows.setUnit(margin, "mm");
    const borders = rows.switchRow(g, tr("Borders"), tr("A thin line around each page"), last.borders);

    var err_buf: [256]u8 = undefined;
    const doc: ?*Document = if (paths.len > 0)
        Document.open(allocator, io, paths[0], password, &err_buf) catch null
    else
        null;

    state.* = .{
        .allocator = allocator,
        .dialog = d,
        .chosen = .init(T, target, onChosen),
        .count = count,
        .sheet = sheet,
        .margin = margin,
        .borders = borders,
        .preview = preview,
        .doc = doc,
    };
    state.preview.connect(State, state, goTo, &onDraw);
    if (paths.len > 1) {
        c.gtk_label_set_text(ui.cast(*c.GtkLabel, preview.name), ui.basename(paths[0]).ptr);
        c.gtk_widget_set_visible(preview.name, 1);
    }
    for ([_]*c.GObject{ ui.cast(*c.GObject, count), ui.cast(*c.GObject, sheet) }) |row| ui.connect(row, "notify::selected", &onChanged, state);
    ui.connect(margin, "notify::value", &onChanged, state);
    ui.connect(borders, "notify::active", &onChanged, state);
    ui.connect(d.ok, "clicked", &onArrange, state);
    preview_pane.fitToWindow(d, parent);
    update(state);
    d.present(parent, State, state);
}

fn optionsOf(state: *State) Options {
    return .{
        .per_sheet = counts[@min(c.adw_combo_row_get_selected(state.count), counts.len - 1)],
        .sheet = sheets[@min(c.adw_combo_row_get_selected(state.sheet), sheets.len - 1)],
        .margin = @floatCast(c.adw_spin_row_get_value(state.margin) * PT_PER_MM),
        .borders = rows.isOn(state.borders),
    };
}

/// Where the first file's pages go, and how many sheets they fill
fn layoutOf(state: *State) ?struct { layout: Document.Files.NUpLayout, per_sheet: usize, sheets: usize } {
    const doc = state.doc orelse return null;
    const pages = doc.pageCount();
    if (pages == 0) return null;
    const first = doc.page_sizes[0];
    const layout = Document.Files.NUpLayout.fit(optionsOf(state), first.width, first.height);
    const n = @as(usize, layout.cols) * layout.rows;
    return .{ .layout = layout, .per_sheet = n, .sheets = (pages + n - 1) / n };
}

/// The preview at sheet `index`, or the last
fn goTo(state: *State, index: usize) void {
    const sheets_n = if (layoutOf(state)) |l| l.sheets else 1;
    const i = @min(index, sheets_n - 1);
    var buf: [64]u8 = undefined;
    state.preview.show(i18n.print(&buf, tr("Sheet %d"), .{@as(c_int, @intCast(i + 1))}).ptr, i, sheets_n);
}

fn update(state: *State) void {
    goTo(state, state.preview.index);
}

fn onChanged(_: *c.GObject, _: ?*c.GParamSpec, data: ?*anyopaque) callconv(.c) void {
    update(ui.cast(*State, data.?));
}

fn onArrange(_: *c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    const state = ui.cast(*State, data.?);
    last = .{
        .count = c.adw_combo_row_get_selected(state.count),
        .sheet = c.adw_combo_row_get_selected(state.sheet),
        .margin_mm = c.adw_spin_row_get_value(state.margin),
        .borders = rows.isOn(state.borders),
    };
    const opts = optionsOf(state);
    const chosen = state.chosen;
    state.dialog.close();
    chosen.run(opts);
}

/// `page` rendered `px` wide, kept while it is shown
fn drawnPage(state: *State, doc: *Document, page: usize, scale: f64, px: c_int) ?preview_pane.Page {
    for (state.drawn) |slot| if (slot) |d| if (d.page == page and d.px == px) return d.rendered;
    // Over a page not on this sheet, else the first
    const free = for (state.drawn, 0..) |slot, i| {
        if (slot == null) break i;
    } else 0;
    if (state.drawn[free]) |d| d.rendered.deinit();
    state.drawn[free] = null;
    const rendered = preview_pane.Page.render(doc, page, scale) orelse return null;
    state.drawn[free] = .{ .page = page, .px = px, .rendered = rendered };
    return rendered;
}

/// The sheet fitted in, its pages drawn where they go
fn onDraw(area: ?*c.GtkDrawingArea, cr_opt: ?*c.cairo_t, width: c_int, height: c_int, data: ?*anyopaque) callconv(.c) void {
    const state = ui.cast(*State, data.?);
    const cr = cr_opt orelse return;
    const doc = state.doc orelse return;
    const l = layoutOf(state) orelse return;
    const sheet = l.layout;
    const at = preview_pane.drawSheet(cr, width, height, sheet.width, sheet.height) orelse return;
    const fit = at.fit;
    const index = state.preview.index;

    // Pages on other sheets make way
    for (&state.drawn) |*slot| if (slot.*) |d| {
        if (d.page / l.per_sheet != index) {
            d.rendered.deinit();
            slot.* = null;
        }
    };

    const sf = preview_pane.scaleFactor(area);
    const borders = rows.isOn(state.borders);
    const first = index * l.per_sheet;
    for (first..@min(first + l.per_sheet, doc.pageCount())) |page| {
        const size = doc.page_sizes[page];
        const place = sheet.place(page - first, size.width, size.height);
        const x = at.x + place[0] * fit;
        const y = at.y + place[1] * fit;
        const pw = place[2] * fit;
        const ph = place[3] * fit;
        const scale = pw / size.width;
        const px: c_int = @intFromFloat(@round(pw * sf));
        if (drawnPage(state, doc, page, scale * sf, px)) |p| p.paint(cr, x, y, sf);
        if (borders) {
            c.cairo_rectangle(cr, x, y, pw, ph);
            c.cairo_set_source_rgb(cr, 0, 0, 0);
            c.cairo_set_line_width(cr, @max(0.5, 0.5 * fit));
            c.cairo_stroke(cr);
        }
    }
}
