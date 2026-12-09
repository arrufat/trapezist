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

pub const Options = Document.NUp;

const counts = [_]u8{ 2, 4, 6, 9, 16 };
const count_labels = [_:null]?[*:0]const u8{ "2", "4", "6", "9", "16" };

/// Width and height in points, portrait; null keeps the first page's
const sheets = [_]?[2]f32{ null, .{ 595.28, 841.89 }, .{ 841.89, 1190.55 }, .{ 612, 792 }, .{ 612, 1008 } };
const sheet_labels = [_:null]?[*:0]const u8{
    // Translators: the sheets are as large as the pages put on them
    i18n.mark("Same as the Pages"),
    "A4",
    "A3",
    // Translators: US Letter paper
    i18n.mark("Letter"),
    // Translators: US Legal paper
    i18n.mark("Legal"),
};

const MM = 72.0 / 25.4;

/// The last choices, kept for the session
var last: struct { count: usize = 1, sheet: usize = 0, margin_mm: f64 = 5, borders: bool = false } = .{};

/// A page drawn for the preview, at `px` wide
const Drawn = struct {
    page: usize,
    px: c_int,
    pix: Document.RenderedPixmap,
    surface: *c.cairo_surface_t,
};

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
    /// Which sheet the preview shows
    index: usize = 0,
    sliding: bool = false,
    drawn: [16]?Drawn = @splat(null),

    pub fn deinit(self: *State) void {
        dropDrawn(self);
        if (self.doc) |d| d.deinit();
    }
};

fn dropDrawn(state: *State) void {
    for (&state.drawn) |*slot| if (slot.*) |d| {
        c.cairo_surface_destroy(d.surface);
        d.pix.deinit();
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
    ui.connect(preview.prev, "clicked", &onPrev, state);
    ui.connect(preview.next, "clicked", &onNext, state);
    ui.connect(preview.slider, "value-changed", &onSlide, state);
    c.gtk_drawing_area_set_draw_func(ui.cast(*c.GtkDrawingArea, preview.area), &onDraw, state, null);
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
        .margin = @floatCast(c.adw_spin_row_get_value(state.margin) * MM),
        .borders = rows.isOn(state.borders),
    };
}

/// Where the first file's pages go, and how many sheets they fill
fn layoutOf(state: *State) ?struct { layout: Document.NUpLayout, per_sheet: usize, sheets: usize } {
    const doc = state.doc orelse return null;
    const pages = doc.pageCount();
    if (pages == 0) return null;
    const first = doc.page_sizes[0];
    const layout = Document.NUpLayout.fit(optionsOf(state), first.width, first.height);
    const n = @as(usize, layout.cols) * layout.rows;
    return .{ .layout = layout, .per_sheet = n, .sheets = (pages + n - 1) / n };
}

fn update(state: *State) void {
    const pv = state.preview;
    const sheets_n = if (layoutOf(state)) |l| l.sheets else 1;
    state.index = @min(state.index, sheets_n - 1);
    var buf: [64]u8 = undefined;
    c.gtk_label_set_text(ui.cast(*c.GtkLabel, pv.label), i18n.print(&buf, tr("Sheet %d"), .{@as(c_int, @intCast(state.index + 1))}).ptr);
    c.gtk_widget_set_sensitive(pv.prev, @intFromBool(state.index > 0));
    c.gtk_widget_set_sensitive(pv.next, @intFromBool(state.index + 1 < sheets_n));
    c.gtk_widget_set_visible(pv.slider, @intFromBool(sheets_n >= 10));
    state.sliding = true;
    defer state.sliding = false;
    const range = ui.cast(*c.GtkRange, pv.slider);
    c.gtk_range_set_range(range, 0, @floatFromInt(@max(sheets_n, 2) - 1));
    c.gtk_range_set_value(range, @floatFromInt(state.index));
    c.gtk_widget_queue_draw(pv.area);
}

fn onChanged(_: *c.GObject, _: ?*c.GParamSpec, data: ?*anyopaque) callconv(.c) void {
    update(ui.cast(*State, data.?));
}

fn onSlide(range: *c.GtkRange, data: ?*anyopaque) callconv(.c) void {
    const state = ui.cast(*State, data.?);
    if (state.sliding) return;
    state.index = @intFromFloat(@max(0, @round(c.gtk_range_get_value(range))));
    update(state);
}

fn onPrev(_: *c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    const state = ui.cast(*State, data.?);
    state.index -|= 1;
    update(state);
}

fn onNext(_: *c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    const state = ui.cast(*State, data.?);
    state.index += 1;
    update(state);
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
fn drawnPage(state: *State, doc: *Document, page: usize, scale: f64, px: c_int) ?*c.cairo_surface_t {
    for (state.drawn) |slot| if (slot) |d| if (d.page == page and d.px == px) return d.surface;
    // Over a page not on this sheet, else the first
    var free: usize = 0;
    for (state.drawn, 0..) |slot, i| {
        if (slot == null) {
            free = i;
            break;
        }
    }
    if (state.drawn[free]) |d| {
        c.cairo_surface_destroy(d.surface);
        d.pix.deinit();
        state.drawn[free] = null;
    }
    const pix = doc.renderPageForPrint(page, @floatCast(scale), 0) orelse return null;
    if (pix.stride != c.cairo_format_stride_for_width(c.CAIRO_FORMAT_RGB24, pix.width)) {
        pix.deinit();
        return null;
    }
    const surface = c.cairo_image_surface_create_for_data(pix.samples, c.CAIRO_FORMAT_RGB24, pix.width, pix.height, pix.stride) orelse {
        pix.deinit();
        return null;
    };
    state.drawn[free] = .{ .page = page, .px = px, .pix = pix, .surface = surface };
    return surface;
}

/// The sheet fitted in, its pages drawn where they go
fn onDraw(area: ?*c.GtkDrawingArea, cr_opt: ?*c.cairo_t, width: c_int, height: c_int, data: ?*anyopaque) callconv(.c) void {
    const state = ui.cast(*State, data.?);
    const cr = cr_opt orelse return;
    const doc = state.doc orelse return;
    const l = layoutOf(state) orelse return;
    const sheet = l.layout;
    const pad = 8.0;
    const w: f64 = @floatFromInt(width);
    const h: f64 = @floatFromInt(height);
    const fit = @min((w - 2 * pad) / sheet.width, (h - 2 * pad) / sheet.height);
    if (fit <= 0) return;
    const sw = sheet.width * fit;
    const sh = sheet.height * fit;
    const ox = @round((w - sw) / 2);
    const oy = @round((h - sh) / 2);

    // The sheet, with an edge against the dialog
    c.cairo_rectangle(cr, ox - 1, oy - 1, sw + 2, sh + 2);
    c.cairo_set_source_rgba(cr, 0, 0, 0, 0.2);
    c.cairo_fill(cr);
    c.cairo_rectangle(cr, ox, oy, sw, sh);
    c.cairo_set_source_rgb(cr, 1, 1, 1);
    c.cairo_fill(cr);

    // Pages on other sheets make way
    for (&state.drawn) |*slot| if (slot.*) |d| {
        if (d.page / l.per_sheet != state.index) {
            c.cairo_surface_destroy(d.surface);
            d.pix.deinit();
            slot.* = null;
        }
    };

    const sf: f64 = @floatFromInt(@max(1, c.gtk_widget_get_scale_factor(ui.cast(*c.GtkWidget, area.?))));
    const borders = rows.isOn(state.borders);
    const first = state.index * l.per_sheet;
    for (first..@min(first + l.per_sheet, doc.pageCount())) |page| {
        const size = doc.page_sizes[page];
        const at = sheet.place(page - first, size.width, size.height);
        const x = ox + at[0] * fit;
        const y = oy + at[1] * fit;
        const pw = at[2] * fit;
        const ph = at[3] * fit;
        const scale = pw / size.width;
        const px: c_int = @intFromFloat(@round(pw * sf));
        if (drawnPage(state, doc, page, scale * sf, px)) |s| {
            c.cairo_save(cr);
            c.cairo_translate(cr, x, y);
            c.cairo_scale(cr, 1 / sf, 1 / sf);
            c.cairo_set_source_surface(cr, s, 0, 0);
            c.cairo_paint(cr);
            c.cairo_restore(cr);
        }
        if (borders) {
            c.cairo_rectangle(cr, x, y, pw, ph);
            c.cairo_set_source_rgb(cr, 0, 0, 0);
            c.cairo_set_line_width(cr, @max(0.5, 0.5 * fit));
            c.cairo_stroke(cr);
        }
    }
}
