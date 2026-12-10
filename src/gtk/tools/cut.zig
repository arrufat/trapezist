//! Cut Pages dialog: each page cut into pieces, each a page of its own, as for scanned
//! spreads, with a preview of the cuts on the first file

const std = @import("std");
const c = @import("c");
const ui = @import("../ui.zig");
const i18n = @import("../i18n.zig");
const tr = i18n.tr;
const rows = @import("../rows.zig");
const tools = @import("../tools.zig");
const preview_pane = @import("preview.zig");
const Document = @import("core").Document;

pub const Options = Document.Files.Cut;

const how_labels = [_:null]?[*:0]const u8{
    // Translators: how pages are cut: each in two, across its longer side
    i18n.mark("In Half"),
    // Translators: how pages are cut: into the columns and rows chosen
    i18n.mark("Into a Grid"),
};

/// The last choices, kept for the session
var last: struct { how: usize = 0, cols: f64 = 2, rows: f64 = 2, overlap_mm: f64 = 0, rtl: bool = false } = .{};

const State = struct {
    allocator: std.mem.Allocator,
    dialog: tools.Dialog,
    chosen: tools.Callback(Options),
    how: *c.AdwComboRow,
    cols: *c.AdwSpinRow,
    rows: *c.AdwSpinRow,
    overlap: *c.AdwSpinRow,
    rtl: *c.AdwSwitchRow,
    preview: preview_pane.Preview,
    /// The first file, for the preview; null if it won't open
    doc: ?*Document,
    drawn: preview_pane.Cached = .{},

    pub fn deinit(self: *State) void {
        self.drawn.deinit();
        if (self.doc) |d| d.deinit();
    }
};

/// For `paths`, the first previewed, opened with `password`; Cut closes it and calls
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
    const d = tools.Dialog.create(tr("Cut Pages"), tr("_Cut…"), unsaved);
    const preview = preview_pane.besideSettings(d);

    const g = d.group(null, tr("Each piece becomes a page of its own. In half cuts wide pages down the middle and tall ones across."));
    const how = rows.comboRow(g, tr("Cut"), &how_labels, last.how);
    const cols_row = rows.spinRow(g, tr("Columns"), null, 1, 10, last.cols);
    const rows_row = rows.spinRow(g, tr("Rows"), null, 1, 10, last.rows);
    const overlap = rows.spinRow(g, tr("Overlap"), tr("Kept on both sides of each cut"), 0, 50, last.overlap_mm);
    rows.setUnit(overlap, "mm");
    const rtl = rows.switchRow(g, tr("Right to Left"), tr("The right piece first, as for books read right to left"), last.rtl);

    state.* = .{
        .allocator = allocator,
        .dialog = d,
        .chosen = .init(T, target, onChosen),
        .how = how,
        .cols = cols_row,
        .rows = rows_row,
        .overlap = overlap,
        .rtl = rtl,
        .preview = preview,
        .doc = null,
    };
    state.doc = state.preview.openFirst(allocator, io, paths, password);
    state.preview.connect(State, state, goTo, &onDraw);
    ui.connect(how, "notify::selected", &onChanged, state);
    for ([_]*c.GObject{ ui.cast(*c.GObject, cols_row), ui.cast(*c.GObject, rows_row), ui.cast(*c.GObject, overlap) }) |row|
        ui.connect(row, "notify::value", &onChanged, state);
    ui.connect(rtl, "notify::active", &onChanged, state);
    ui.connect(d.ok, "clicked", &onCut, state);
    preview_pane.fitToWindow(d, parent);
    update(state);
    d.present(parent, State, state);
}

fn grid(state: *State) bool {
    return c.adw_combo_row_get_selected(state.how) == 1;
}

fn optionsOf(state: *State) Options {
    return .{
        .grid = if (grid(state)) .{ rows.whole(u8, state.cols, 1, 10), rows.whole(u8, state.rows, 1, 10) } else null,
        .overlap = rows.points(state.overlap),
        .rtl = rows.isOn(state.rtl),
    };
}

fn goTo(state: *State, index: usize) void {
    _ = state.preview.showPage(state.doc, index);
}

fn update(state: *State) void {
    const opts = optionsOf(state);
    for ([_]*c.AdwSpinRow{ state.cols, state.rows }) |row| c.gtk_widget_set_visible(ui.cast(*c.GtkWidget, row), @intFromBool(opts.grid != null));
    const g = opts.grid orelse .{ 2, 1 };
    c.gtk_widget_set_sensitive(state.dialog.ok, @intFromBool(g[0] > 1 or g[1] > 1));
    goTo(state, state.preview.index);
}

fn onChanged(_: *c.GObject, _: ?*c.GParamSpec, data: ?*anyopaque) callconv(.c) void {
    update(ui.cast(*State, data.?));
}

fn onCut(_: *c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    const state = ui.cast(*State, data.?);
    last = .{
        .how = c.adw_combo_row_get_selected(state.how),
        .cols = c.adw_spin_row_get_value(state.cols),
        .rows = c.adw_spin_row_get_value(state.rows),
        .overlap_mm = c.adw_spin_row_get_value(state.overlap),
        .rtl = rows.isOn(state.rtl),
    };
    const opts = optionsOf(state);
    const chosen = state.chosen;
    state.dialog.close();
    chosen.run(opts);
}

/// The page fitted in, its pieces drawn over it, numbered in order
fn onDraw(area: ?*c.GtkDrawingArea, cr_opt: ?*c.cairo_t, width: c_int, height: c_int, data: ?*anyopaque) callconv(.c) void {
    const state = ui.cast(*State, data.?);
    const cr = cr_opt orelse return;
    const doc = state.doc orelse return;
    const at = preview_pane.drawPage(cr, area, width, height, doc, state.preview.index, &state.drawn) orelse return;
    const size = doc.page_sizes[@min(state.preview.index, doc.pageCount() - 1)];

    const opts = optionsOf(state);
    // Up to 10 by 10, as the rows allow
    var pieces: [100][4]f32 = undefined;
    const n = opts.count(size.width, size.height);
    for (pieces[0..n], 0..) |*p, k| p.* = opts.pieceAt(size.width, size.height, k);
    if (n > 1) preview_pane.drawPieces(cr, at, pieces[0..n], null);
}
