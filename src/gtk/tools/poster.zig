//! Poster dialog: each page printed larger over several sheets, to trim and glue
//! together, with a preview of the sheets over the first file's pages

const std = @import("std");
const c = @import("c");
const ui = @import("../ui.zig");
const i18n = @import("../i18n.zig");
const tr = i18n.tr;
const rows = @import("../rows.zig");
const tools = @import("../tools.zig");
const n_up = @import("n_up.zig");
const preview_pane = @import("preview.zig");
const Document = @import("core").Document;
const PT_PER_MM = @import("core").geometry.PT_PER_MM;

pub const Options = Document.Files.Poster;

const size_labels = [_:null]?[*:0]const u8{
    // Translators: how large a poster is: by a percentage of the page
    i18n.mark("By Scale"),
    // Translators: how large a poster is: as many sheets across as chosen
    i18n.mark("By Sheets Across"),
    // Translators: how large a poster is: as many sheets down as chosen
    i18n.mark("By Sheets Down"),
};

/// The last choices, kept for the session
var last: struct { paper: usize = 0, size: usize = 0, scale: f64 = 200, sheets: f64 = 3, margin_mm: f64 = 10, overlap_mm: f64 = 10, marks: bool = true } = .{};

const State = struct {
    allocator: std.mem.Allocator,
    dialog: tools.Dialog,
    chosen: tools.Callback(Options),
    paper: *c.AdwComboRow,
    size: *c.AdwComboRow,
    scale: *c.AdwSpinRow,
    /// Sheets across or down, as Size has it
    sheets: *c.AdwSpinRow,
    margin: *c.AdwSpinRow,
    overlap: *c.AdwSpinRow,
    marks: *c.AdwSwitchRow,
    preview: preview_pane.Preview,
    /// The first file, for the preview; null if it won't open
    doc: ?*Document,
    drawn: preview_pane.Cached = .{},

    pub fn deinit(self: *State) void {
        self.drawn.deinit();
        if (self.doc) |d| d.deinit();
    }
};

/// For `paths`, the first previewed, opened with `password`; Make closes it and calls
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
    const d = tools.Dialog.create(tr("Poster"), tr("_Make…"), unsaved);
    const preview = preview_pane.besideSettings(d);

    const g = d.group(null, tr("Each page is printed larger, over as few sheets as fit, to trim and glue together"));
    const paper = rows.comboRow(g, tr("Sheet Size"), &n_up.paper_labels, last.paper);
    const size = rows.comboRow(g, tr("Size"), &size_labels, last.size);
    const scale = rows.spinRow(g, tr("Scale"), null, 100, 1000, last.scale);
    rows.setUnit(scale, "%");
    const sheets = rows.spinRow(g, tr("Sheets Across"), null, 1, 20, last.sheets);
    const margin = rows.spinRow(g, tr("Margins"), tr("Left blank, where most printers can't print"), 0, 30, last.margin_mm);
    rows.setUnit(margin, "mm");
    const overlap = rows.spinRow(g, tr("Overlap"), tr("Printed on both neighboring sheets, to glue one over the other"), 0, 50, last.overlap_mm);
    rows.setUnit(overlap, "mm");
    const marks = rows.switchRow(g, tr("Cut Marks and Labels"), tr("Where to trim, and each sheet's place, in the margins"), last.marks);

    var err_buf: [256]u8 = undefined;
    const doc: ?*Document = if (paths.len > 0)
        Document.open(allocator, io, paths[0], password, &err_buf) catch null
    else
        null;

    state.* = .{
        .allocator = allocator,
        .dialog = d,
        .chosen = .init(T, target, onChosen),
        .paper = paper,
        .size = size,
        .scale = scale,
        .sheets = sheets,
        .margin = margin,
        .overlap = overlap,
        .marks = marks,
        .preview = preview,
        .doc = doc,
    };
    state.preview.connect(State, state, goTo, &onDraw);
    if (paths.len > 1) {
        c.gtk_label_set_text(ui.cast(*c.GtkLabel, preview.name), ui.basename(paths[0]).ptr);
        c.gtk_widget_set_visible(preview.name, 1);
    }
    for ([_]*c.GObject{ ui.cast(*c.GObject, paper), ui.cast(*c.GObject, size) }) |row|
        ui.connect(row, "notify::selected", &onChanged, state);
    for ([_]*c.GObject{ ui.cast(*c.GObject, scale), ui.cast(*c.GObject, sheets), ui.cast(*c.GObject, margin), ui.cast(*c.GObject, overlap) }) |row|
        ui.connect(row, "notify::value", &onChanged, state);
    ui.connect(marks, "notify::active", &onChanged, state);
    ui.connect(d.ok, "clicked", &onMake, state);
    preview_pane.fitToWindow(d, parent);
    update(state);
    d.present(parent, State, state);
}

/// Null for by scale
fn fitOf(state: *State) ?Options.Fit {
    const n: u8 = @intFromFloat(std.math.clamp(@round(c.adw_spin_row_get_value(state.sheets)), 1, 20));
    return switch (c.adw_combo_row_get_selected(state.size)) {
        1 => .{ .across = n },
        2 => .{ .down = n },
        else => null,
    };
}

fn optionsOf(state: *State) Options {
    return .{
        .sheet = n_up.papers[@min(c.adw_combo_row_get_selected(state.paper), n_up.papers.len - 1)],
        .scale = @floatCast(c.adw_spin_row_get_value(state.scale) / 100),
        .fit = fitOf(state),
        .margin = @floatCast(c.adw_spin_row_get_value(state.margin) * PT_PER_MM),
        .overlap = @floatCast(c.adw_spin_row_get_value(state.overlap) * PT_PER_MM),
        .marks = rows.isOn(state.marks),
    };
}

/// The sheets for the previewed page, if there is one
fn sheetsOf(state: *State) ?Options.Sheets {
    const doc = state.doc orelse return null;
    if (doc.pageCount() == 0) return null;
    const size = doc.page_sizes[@min(state.preview.index, doc.pageCount() - 1)];
    return optionsOf(state).layout(size.width, size.height);
}

fn goTo(state: *State, index: usize) void {
    const pages = if (state.doc) |doc| @max(1, doc.pageCount()) else 1;
    const i = @min(index, pages - 1);
    var buf: [64]u8 = undefined;
    state.preview.show(i18n.print(&buf, tr("Page %d"), .{@as(c_int, @intCast(i + 1))}).ptr, i, pages);
    showSize(state);
}

/// The poster's size and sheets under Scale or Sheets, whichever is shown, for the
/// previewed page; under Sheets, its scale as well
fn showSize(state: *State) void {
    const by_sheets = fitOf(state) != null;
    const row = ui.cast(*c.AdwActionRow, if (by_sheets) state.sheets else state.scale);
    const l = sheetsOf(state) orelse return c.adw_action_row_set_subtitle(row, "");
    var buf: [128]u8 = undefined;
    const n = l.sheets();
    const w: c_int = @intFromFloat(@round(l.poster_w / PT_PER_MM));
    const h: c_int = @intFromFloat(@round(l.poster_h / PT_PER_MM));
    const sheets: c_int = @intCast(n);
    const text = if (by_sheets)
        // Translators: the poster's scale, its size, and how many sheets it takes
        i18n.print(&buf, i18n.trn("%d%%, %d × %d mm, on %d sheet", "%d%%, %d × %d mm, on %d sheets", n), .{ @as(c_int, @intFromFloat(@round(l.scale * 100))), w, h, sheets })
    else
        i18n.print(&buf, i18n.trn("%d × %d mm, on %d sheet", "%d × %d mm, on %d sheets", n), .{ w, h, sheets });
    c.adw_action_row_set_subtitle(row, text.ptr);
}

fn update(state: *State) void {
    const fit = fitOf(state);
    c.gtk_widget_set_visible(ui.cast(*c.GtkWidget, state.scale), @intFromBool(fit == null));
    c.gtk_widget_set_visible(ui.cast(*c.GtkWidget, state.sheets), @intFromBool(fit != null));
    if (fit) |f| c.adw_preferences_row_set_title(ui.cast(*c.AdwPreferencesRow, state.sheets), if (f == .down) tr("Sheets Down") else tr("Sheets Across"));
    goTo(state, state.preview.index);
}

fn onChanged(_: *c.GObject, _: ?*c.GParamSpec, data: ?*anyopaque) callconv(.c) void {
    update(ui.cast(*State, data.?));
}

fn onMake(_: *c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    const state = ui.cast(*State, data.?);
    last = .{
        .paper = c.adw_combo_row_get_selected(state.paper),
        .size = c.adw_combo_row_get_selected(state.size),
        .scale = c.adw_spin_row_get_value(state.scale),
        .sheets = c.adw_spin_row_get_value(state.sheets),
        .margin_mm = c.adw_spin_row_get_value(state.margin),
        .overlap_mm = c.adw_spin_row_get_value(state.overlap),
        .marks = rows.isOn(state.marks),
    };
    const opts = optionsOf(state);
    const chosen = state.chosen;
    state.dialog.close();
    chosen.run(opts);
}

/// The page fitted in, the part each sheet holds drawn over it with the sheet's label
fn onDraw(area: ?*c.GtkDrawingArea, cr_opt: ?*c.cairo_t, width: c_int, height: c_int, data: ?*anyopaque) callconv(.c) void {
    const state = ui.cast(*State, data.?);
    const cr = cr_opt orelse return;
    const doc = state.doc orelse return;
    const l = sheetsOf(state) orelse return;
    const page = @min(state.preview.index, doc.pageCount() - 1);
    const size = doc.page_sizes[page];
    const at = preview_pane.drawSheet(cr, width, height, size.width, size.height) orelse return;

    const sf = preview_pane.scaleFactor(area);
    const px: c_int = @intFromFloat(@round(at.w * sf));
    if (state.drawn.get(doc, page, at.fit * sf, px)) |p| p.paint(cr, at.x, at.y, sf);

    // On the page, so in its points: the poster's over the scale
    const s = l.poster_w / size.width;
    var pieces: [144][4]f32 = undefined;
    var label_bufs: [144][8:0]u8 = undefined;
    var labels: [144][:0]const u8 = undefined;
    var n: usize = 0;
    for (0..l.rows) |row| for (0..l.cols) |col| {
        if (n == pieces.len) break;
        const part = l.part(col, row);
        pieces[n] = .{ part[0] / s, part[1] / s, part[2] / s, part[3] / s };
        const name = Options.label(label_bufs[n][0..7], col, row);
        label_bufs[n][name.len] = 0;
        labels[n] = label_bufs[n][0..name.len :0];
        n += 1;
    };
    preview_pane.drawPieces(cr, at, pieces[0..n], labels[0..n]);
}
