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

pub const Options = Document.Files.NUp;

const counts = [_]u8{ 2, 4, 6, 9, 16 };
const count_labels = [_:null]?[*:0]const u8{ "2", "4", "6", "9", "16" };

const sheet_labels = [_:null]?[*:0]const u8{
    // Translators: the sheets are as large as the pages put on them
    i18n.mark("Same as the Pages"),
} ++ tools.paper_labels;

/// The last choices, kept for the session
var last: struct { count: usize = 1, sheet: usize = 0, margin_mm: f64 = 5, borders: bool = false } = .{};

const State = struct {
    allocator: std.mem.Allocator,
    dialog: tools.Dialog,
    chosen: tools.Callback(Options),
    count: *c.AdwComboRow,
    sheet: *c.AdwComboRow,
    margin: *c.AdwSpinRow,
    borders: *c.AdwSwitchRow,
    preview: preview_pane.Preview,
    drawn: [16]preview_pane.Cached = @splat(.{}),

    pub fn deinit(self: *State) void {
        for (&self.drawn) |*d| d.deinit();
        self.preview.deinit();
    }
};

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
    const preview = preview_pane.besideSettings(d, parent);

    const g = d.group(null, tr("Each page is scaled to fit, in rows from the top left"));
    const count = rows.comboRow(g, tr("Pages per Sheet"), &count_labels, last.count);
    const sheet = rows.comboRow(g, tr("Sheet Size"), &sheet_labels, last.sheet);
    const margin = rows.spinRow(g, tr("Margins"), tr("Around and between the pages"), 0, 50, last.margin_mm);
    rows.setUnit(margin, "mm");
    const borders = rows.switchRow(g, tr("Borders"), tr("A thin line around each page"), last.borders);

    state.* = .{
        .allocator = allocator,
        .dialog = d,
        .chosen = .init(T, target, onChosen),
        .count = count,
        .sheet = sheet,
        .margin = margin,
        .borders = borders,
        .preview = preview,
    };
    state.preview.openFirst(allocator, io, paths, password);
    state.preview.connect(State, state, goTo, &onDraw);
    rows.onChange(.{ count, sheet, margin, borders }, State, state, update);
    ui.connect(d.ok, "clicked", &onArrange, state);
    update(state);
    d.present(parent, State, state);
}

fn optionsOf(state: *State) Options {
    return .{
        .per_sheet = counts[@min(c.adw_combo_row_get_selected(state.count), counts.len - 1)],
        // After Same as the Pages
        .sheet = switch (c.adw_combo_row_get_selected(state.sheet)) {
            0 => null,
            else => |i| tools.papers[@min(i - 1, tools.papers.len - 1)],
        },
        .margin = rows.points(state.margin),
        .borders = rows.isOn(state.borders),
    };
}

/// Where the first file's pages go, and how many sheets they fill
fn layoutOf(state: *State) ?struct { layout: Document.Files.NUpLayout, per_sheet: usize, sheets: usize } {
    const doc = state.preview.doc orelse return null;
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

fn onArrange(_: *c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    const state = ui.cast(*State, data.?);
    last = .{
        .count = c.adw_combo_row_get_selected(state.count),
        .sheet = c.adw_combo_row_get_selected(state.sheet),
        .margin_mm = c.adw_spin_row_get_value(state.margin),
        .borders = rows.isOn(state.borders),
    };
    state.dialog.submit(state.chosen, optionsOf(state));
}

/// The sheet fitted in, its pages drawn where they go
fn onDraw(area: ?*c.GtkDrawingArea, cr_opt: ?*c.cairo_t, width: c_int, height: c_int, data: ?*anyopaque) callconv(.c) void {
    const state = ui.cast(*State, data.?);
    const cr = cr_opt orelse return;
    const doc = state.preview.doc orelse return;
    const l = layoutOf(state) orelse return;
    const sheet = l.layout;
    const at = preview_pane.drawSheet(cr, width, height, sheet.width, sheet.height) orelse return;
    const fit = at.fit;
    const index = state.preview.index;

    const sf = preview_pane.scaleFactor(area);
    const borders = rows.isOn(state.borders);
    const first = index * l.per_sheet;
    const end = @min(first + l.per_sheet, doc.pageCount());
    for (state.drawn[end - first ..]) |*d| d.deinit();
    for (first..end) |page| {
        const size = doc.page_sizes[page];
        const place = sheet.place(page - first, size.width, size.height);
        const x = at.x + place[0] * fit;
        const y = at.y + place[1] * fit;
        const pw = place[2] * fit;
        const ph = place[3] * fit;
        const scale = pw / size.width;
        const px: c_int = @intFromFloat(@round(pw * sf));
        if (state.drawn[page - first].get(doc, page, scale * sf, px)) |p| p.paint(cr, x, y, sf);
        if (borders) {
            c.cairo_rectangle(cr, x, y, pw, ph);
            c.cairo_set_source_rgb(cr, 0, 0, 0);
            c.cairo_set_line_width(cr, @max(0.5, 0.5 * fit));
            c.cairo_stroke(cr);
        }
    }
}
