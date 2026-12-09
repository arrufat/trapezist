//! Add Watermark and Add Bates Numbers dialogs: text drawn into the pages, as one undo
//! step

const std = @import("std");
const c = @import("c");
const ui = @import("ui.zig");
const i18n = @import("i18n.zig");
const tr = i18n.tr;
const rows = @import("rows.zig");
const tools = @import("tools.zig");
const Document = @import("core").Document;
const PagePicker = @import("PagePicker.zig");
const FileList = @import("tools/FileList.zig");

pub const Kind = enum { watermark, bates };

/// What gets marked
pub const Source = union(enum) {
    /// The open document, from its page `current`
    doc: struct { doc: *Document, current: usize },
    /// Files on disk, every page of each, in turn; more can be added, and the order changed
    files: struct { io: std.Io, paths: []const [:0]const u8 },
};

/// A file on disk, and how many pages it has: null if it won't open, as one needing a
/// password
const File = struct { path: [:0]u8, pages: ?usize };

/// Owned text, freed by `deinit`
pub const Options = struct {
    kind: Kind,
    pages: PagePicker.Choice,
    /// The watermark, or the Bates prefix
    text: [:0]u8,
    /// For files, in the order to mark them, which Bates numbers run through; borrowed,
    /// valid during the callback
    paths: []const [:0]const u8 = &.{},
    start: u64,
    digits: u8,
    mark: Document.TextMark,

    pub fn deinit(self: Options, allocator: std.mem.Allocator) void {
        allocator.free(self.text);
    }
};

const places = [_]Document.Placement{ .diagonal, .center, .top_left, .top_center, .top_right, .bottom_left, .bottom_center, .bottom_right, .custom };
const place_labels = [_:null]?[*:0]const u8{
    i18n.mark("Across the Page"),
    i18n.mark("Center"),
    i18n.mark("Top Left"),
    i18n.mark("Top Center"),
    i18n.mark("Top Right"),
    i18n.mark("Bottom Left"),
    i18n.mark("Bottom Center"),
    i18n.mark("Bottom Right"),
    // Translators: a position chosen by dragging the mark in the preview
    i18n.mark("Custom"),
};
/// Bates numbers go in a margin: the places after the first two
const margin_places = 2;

/// The last choices of each kind, kept for the session
const Last = struct {
    text: [64]u8 = undefined,
    text_len: usize = 0,
    pages: PagePicker.Choice = .{},
    start: u64 = 1,
    digits: u8 = 6,
    place: usize,
    size: f64,
    color: [3]f32,
    opacity: f64,
    /// Where a custom mark goes, as `TextMark.at`
    at: [2]f32 = .{ 0.5, 0.5 },
};
var last: [2]Last = .{
    .{ .place = 0, .size = 72, .color = .{ 0.5, 0.5, 0.5 }, .opacity = 30 },
    .{ .place = 7 - margin_places, .size = 12, .color = .{ 0, 0, 0 }, .opacity = 100 },
};

const State = struct {
    allocator: std.mem.Allocator,
    dialog: tools.Dialog,
    chosen: tools.Callback(Options),
    kind: Kind,
    text: *c.AdwEntryRow,
    start: ?*c.AdwSpinRow = null,
    digits: ?*c.AdwSpinRow = null,
    place: *c.AdwComboRow,
    size: *c.AdwSpinRow,
    color: *c.GtkColorDialogButton,
    opacity: *c.AdwSpinRow,
    /// None for files not open, which are marked on every page
    pages: ?PagePicker,
    current: usize,
    page_count: usize,
    /// None for files not open
    doc: ?*Document,
    /// Files not open, and the list they are chosen in
    file_list: ?*FileList = null,
    /// `file_list`'s files, as the preview knows them; it shows each in turn up to the
    /// first that won't open, as the numbers shown on later ones would be wrong. Owned
    files: []File = &.{},
    io: ?std.Io = null,
    /// The one of `files` open for the preview, `file_open`
    file_doc: ?*Document = null,
    file_open: usize = 0,
    preview: ?Preview,
    /// Which of the chosen pages the preview shows
    preview_index: usize = 0,
    /// Set while the slider follows the preview, so it doesn't move it back
    sliding: bool = false,
    /// The page drawn under the preview's mark, as rendered for `shown_page` at `shown_px` wide
    shown: ?Document.RenderedPixmap = null,
    surface: ?*c.cairo_surface_t = null,
    shown_page: usize = 0,
    shown_file: usize = 0,
    shown_px: c_int = 0,
    /// Where a custom mark goes, as `TextMark.at`
    at: [2]f32 = .{ 0.5, 0.5 },
    /// The Position chosen before, to start a custom spot where the mark was
    last_place: usize = 0,
    /// The page as last drawn in the preview, in its own pixels, for dragging the mark
    sheet: ?struct { x: f64, y: f64, w: f64, h: f64 } = null,
    /// Where a drag in the preview began
    drag_from: [2]f64 = .{ 0, 0 },

    pub fn deinit(self: *State) void {
        dropShown(self);
        if (self.file_doc) |d| d.deinit();
        freeFiles(self.allocator, self.files);
        if (self.file_list) |f| f.destroy();
    }
};

fn freeFiles(allocator: std.mem.Allocator, files: []File) void {
    for (files) |f| allocator.free(f.path);
    allocator.free(files);
}

/// The pages of `path`, opened for the count; null if it won't open
fn countPages(allocator: std.mem.Allocator, io: std.Io, path: [:0]const u8) ?usize {
    var err_buf: [256]u8 = undefined;
    const doc = Document.open(allocator, io, path, null, &err_buf) catch return null;
    defer doc.deinit();
    return doc.pageCount();
}

/// Follow `file_list`: files known keep their counts, and only new ones are opened
fn onFilesChanged(data: ?*anyopaque) void {
    const state = ui.cast(*State, data.?);
    // During `FileList.create`, not yet set
    const list = state.file_list orelse return;
    const paths = list.items();
    const files = state.allocator.alloc(File, paths.len) catch return;
    var done: usize = 0;
    for (paths) |path| {
        const known = for (state.files) |f| {
            if (std.mem.eql(u8, f.path, path)) break f.pages;
        } else countPages(state.allocator, state.io.?, path);
        const copy = state.allocator.dupeSentinel(u8, path, 0) catch break;
        files[done] = .{ .path = copy, .pages = known };
        done += 1;
    }
    freeFiles(state.allocator, state.files);
    state.files = files[0..done];
    // Its place in the list may have changed
    dropShown(state);
    if (state.file_doc) |d| d.deinit();
    state.file_doc = null;
    update(state);
}

/// Pages in the files the preview shows, and whether that's all of them
fn previewedPages(state: *const State) struct { pages: usize, all: bool } {
    var total: usize = 0;
    for (state.files) |f| total += f.pages orelse return .{ .pages = total, .all = false };
    return .{ .pages = total, .all = true };
}

/// The document to draw `file` from: the open one, else that file, opened in place of
/// the last
fn previewDoc(state: *State, file: usize) ?*Document {
    if (state.doc) |d| return d;
    if (state.file_doc) |d| if (state.file_open == file) return d;
    if (file >= state.files.len) return null;
    dropShown(state);
    if (state.file_doc) |d| d.deinit();
    state.file_doc = null;
    var err_buf: [256]u8 = undefined;
    const d = Document.open(state.allocator, state.io.?, state.files[file].path, null, &err_buf) catch return null;
    state.file_doc = d;
    state.file_open = file;
    return d;
}

fn dropShown(state: *State) void {
    if (state.surface) |s| c.cairo_surface_destroy(s);
    if (state.shown) |p| p.deinit();
    state.surface = null;
    state.shown = null;
}

/// About `source`; Add closes it and calls `onChosen`, which owns the options
pub fn show(
    allocator: std.mem.Allocator,
    parent: *c.GtkWidget,
    kind: Kind,
    source: Source,
    comptime T: type,
    target: *T,
    comptime onChosen: fn (*T, Options) void,
) void {
    const state = allocator.create(State) catch return;
    const l = &last[@backingInt(kind)];
    const d = switch (kind) {
        .watermark => tools.Dialog.create(tr("Add Watermark"), tr("_Add"), false),
        .bates => tools.Dialog.create(tr("Add Bates Numbers"), tr("_Number"), false),
    };

    const doc: ?*Document, const current: usize = switch (source) {
        .doc => |s| .{ s.doc, s.current },
        .files => .{ null, 0 },
    };
    const page_count = if (doc) |dd| dd.pageCount() else 0;
    const preview: ?Preview = besidePreview(d);

    const g = d.group("", null);
    var text_buf: [65]u8 = undefined;
    const initial: [:0]const u8 = if (l.text_len > 0)
        std.fmt.bufPrintSentinel(&text_buf, "{s}", .{l.text[0..l.text_len]}, 0) catch ""
    else if (kind == .watermark) std.mem.span(tr("DRAFT")) else "";
    const text = rows.entryRow(g, if (kind == .watermark) tr("Text") else tr("Prefix"), initial.ptr);
    var start: ?*c.AdwSpinRow = null;
    var digits: ?*c.AdwSpinRow = null;
    if (kind == .bates) {
        start = rows.spinRow(g, tr("Start At"), null, 0, 999_999_999, @floatFromInt(l.start));
        digits = rows.spinRow(g, tr("Digits"), tr("Zeros fill in before the number"), 1, 12, @floatFromInt(l.digits));
    }

    const lg = d.group("", null);
    const labels: [*:null]const ?[*:0]const u8 = if (kind == .bates) place_labels[margin_places..] else &place_labels;
    const place = rows.comboRow(lg, tr("Position"), labels, l.place);
    const size = rows.spinRow(lg, tr("Size"), null, 4, 300, l.size);
    rows.setUnit(size, "pt");
    const color = rows.colorRow(lg, tr("Color"), l.color);
    const opacity = rows.spinRow(lg, tr("Opacity"), null, 5, 100, l.opacity);
    rows.setUnit(opacity, "%");

    const pages: ?PagePicker = if (doc != null) PagePicker.add(d.group("", null), l.pages, page_count) else null;

    state.* = .{
        .allocator = allocator,
        .dialog = d,
        .chosen = .init(T, target, onChosen),
        .kind = kind,
        .text = text,
        .start = start,
        .digits = digits,
        .place = place,
        .size = size,
        .color = color,
        .opacity = opacity,
        .pages = pages,
        .current = current,
        .page_count = page_count,
        .doc = doc,
        .io = switch (source) {
            .doc => null,
            .files => |s| s.io,
        },
        .preview = preview,
    };
    if (preview) |pv| {
        ui.connect(pv.prev, "clicked", &onPrev, state);
        ui.connect(pv.next, "clicked", &onNext, state);
        ui.connect(pv.slider, "value-changed", &onSlide, state);
        c.gtk_drawing_area_set_draw_func(ui.cast(*c.GtkDrawingArea, pv.area), &onDraw, state, null);
        // Dragging on the page puts the mark there
        const drag = c.gtk_gesture_drag_new();
        c.gtk_widget_add_controller(pv.area, ui.cast(*c.GtkEventController, drag));
        ui.connect(drag, "drag-begin", &onDragBegin, state);
        ui.connect(drag, "drag-update", &onDragUpdate, state);
        c.gtk_widget_set_cursor_from_name(pv.area, "move");
        c.gtk_widget_set_tooltip_text(pv.area, tr("Drag to Place the Mark"));
    }
    ui.connect(text, "changed", &onTextChanged, state);
    if (start) |s| ui.connect(s, "notify::value", &onChanged, state);
    if (digits) |s| ui.connect(s, "notify::value", &onChanged, state);
    if (pages) |pp| pp.connect(&onChanged, state);
    state.at = l.at;
    state.last_place = c.adw_combo_row_get_selected(place);
    ui.connect(place, "notify::selected", &onPlaceChanged, state);
    ui.connect(color, "notify::rgba", &onChanged, state);
    ui.connect(size, "notify::value", &onChanged, state);
    ui.connect(opacity, "notify::value", &onChanged, state);
    ui.connect(d.ok, "clicked", &onAdd, state);
    fitToWindow(d, parent);
    switch (source) {
        .doc => {},
        .files => |s| {
            const group = d.group(tr("Documents"), if (kind == .bates) tr("Numbered in the order shown below, running on from one to the next") else null);
            state.file_list = FileList.create(allocator, parent, group, tr("_Add PDFs…"), tr("Add PDFs"), tr("Add PDFs to mark"), s.paths, &onFilesChanged, state) catch null;
            onFilesChanged(state);
        },
    }
    update(state);
    d.present(parent, State, state);
}

/// Most of the window, for a larger preview; narrow windows stack it, as `besidePreview` sets
fn fitToWindow(d: tools.Dialog, parent: *c.GtkWidget) void {
    const w = c.gtk_widget_get_width(parent);
    const h = c.gtk_widget_get_height(parent);
    if (w <= 0 or h <= 0) return;
    c.adw_dialog_set_content_width(d.dialog, std.math.clamp(@divTrunc(w * 85, 100), 360, 1400));
    c.adw_dialog_set_content_height(d.dialog, std.math.clamp(@divTrunc(h * 85, 100), 400, 1100));
}

const Preview = struct {
    area: *c.GtkWidget,
    slider: *c.GtkWidget,
    /// The shown page's file, when there are several
    name: *c.GtkWidget,
    prev: *c.GtkWidget,
    next: *c.GtkWidget,
    label: *c.GtkWidget,
};

/// Fewer chosen pages than this step through with the buttons alone
const SLIDER_MIN_PAGES = 10;

/// A chosen page as it will look, left of the settings; above them in a narrow window.
/// Back and forward step through the chosen pages, and a slider moves through many.
fn besidePreview(d: tools.Dialog) Preview {
    const toolbar = ui.cast(*c.AdwToolbarView, c.adw_dialog_get_child(d.dialog));
    const page = ui.cast(*c.GtkWidget, d.page);
    _ = c.g_object_ref(page);
    defer c.g_object_unref(page);
    c.adw_toolbar_view_set_content(toolbar, null);

    const preview = c.gtk_drawing_area_new();
    const area = ui.cast(*c.GtkDrawingArea, preview);
    c.gtk_drawing_area_set_content_width(area, 300);
    c.gtk_drawing_area_set_content_height(area, 220);
    c.gtk_widget_set_vexpand(preview, 1);

    // Through the chosen pages, by their place among them
    const slider = c.gtk_scale_new_with_range(c.GTK_ORIENTATION_HORIZONTAL, 0, 1, 1);
    c.gtk_scale_set_draw_value(ui.cast(*c.GtkScale, slider), 0);
    c.gtk_range_set_round_digits(ui.cast(*c.GtkRange, slider), 0);
    c.gtk_widget_set_tooltip_text(slider, tr("Previewed Page"));

    const name = c.gtk_label_new(null);
    c.gtk_label_set_ellipsize(ui.cast(*c.GtkLabel, name), c.PANGO_ELLIPSIZE_MIDDLE);
    c.gtk_widget_add_css_class(name, "dim-label");
    c.gtk_widget_set_visible(name, 0);

    const nav = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 6);
    c.gtk_widget_set_halign(nav, c.GTK_ALIGN_CENTER);
    const prev = ui.iconButton("go-previous-symbolic", tr("Previous Page"), &.{ "flat", "circular" });
    const label = c.gtk_label_new(null);
    c.gtk_widget_add_css_class(label, "numeric");
    c.gtk_widget_set_size_request(label, 80, -1);
    const next = ui.iconButton("go-next-symbolic", tr("Next Page"), &.{ "flat", "circular" });
    c.gtk_box_append(ui.cast(*c.GtkBox, nav), prev);
    c.gtk_box_append(ui.cast(*c.GtkBox, nav), label);
    c.gtk_box_append(ui.cast(*c.GtkBox, nav), next);

    const column = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 6);
    c.gtk_widget_set_margin_start(column, 12);
    c.gtk_widget_set_margin_top(column, 12);
    c.gtk_widget_set_margin_bottom(column, 12);
    c.gtk_box_append(ui.cast(*c.GtkBox, column), preview);
    c.gtk_box_append(ui.cast(*c.GtkBox, column), slider);
    c.gtk_box_append(ui.cast(*c.GtkBox, column), name);
    c.gtk_box_append(ui.cast(*c.GtkBox, column), nav);

    // Halves, so the preview grows with the dialog
    const box = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 0);
    c.gtk_box_set_homogeneous(ui.cast(*c.GtkBox, box), 1);
    c.gtk_widget_set_hexpand(column, 1);
    c.gtk_box_append(ui.cast(*c.GtkBox, box), column);
    c.gtk_widget_set_hexpand(page, 1);
    c.gtk_box_append(ui.cast(*c.GtkBox, box), page);
    c.adw_toolbar_view_set_content(toolbar, box);
    // The dialog's own width, not its content's, so it narrows with the window and
    // the breakpoint below can tell
    const wide: c_int = 800;
    c.gtk_widget_set_size_request(ui.cast(*c.GtkWidget, toolbar), 360, -1);
    // The breakpoint below needs one
    c.gtk_widget_set_size_request(ui.cast(*c.GtkWidget, d.dialog), 360, 400);
    c.adw_dialog_set_follows_content_size(d.dialog, 0);
    c.adw_dialog_set_content_width(d.dialog, wide);

    // Narrow: stacked
    const bp = c.adw_breakpoint_new(c.adw_breakpoint_condition_new_length(c.ADW_BREAKPOINT_CONDITION_MAX_WIDTH, 640, c.ADW_LENGTH_UNIT_SP));
    var vertical = std.mem.zeroes(c.GValue);
    _ = c.g_value_init(&vertical, c.gtk_orientation_get_type());
    defer c.g_value_unset(&vertical);
    c.g_value_set_enum(&vertical, c.GTK_ORIENTATION_VERTICAL);
    c.adw_breakpoint_add_setter(bp, ui.cast(*c.GObject, box), "orientation", &vertical);
    var margin = std.mem.zeroes(c.GValue);
    _ = c.g_value_init(&margin, c.G_TYPE_INT);
    defer c.g_value_unset(&margin);
    c.g_value_set_int(&margin, 12);
    c.adw_breakpoint_add_setter(bp, ui.cast(*c.GObject, column), "margin-end", &margin);
    c.adw_dialog_add_breakpoint(d.dialog, bp);
    return .{ .area = preview, .slider = slider, .name = name, .prev = prev, .next = next, .label = label };
}

fn textOf(state: *State) []const u8 {
    return std.mem.span(c.gtk_editable_get_text(ui.cast(*c.GtkEditable, state.text)));
}

fn spin(row: ?*c.AdwSpinRow) u64 {
    return @intFromFloat(@max(0, c.adw_spin_row_get_value(row orelse return 0)));
}

/// A watermark needs text; Bates numbers show the first and last of the range
fn update(state: *State) void {
    updatePreview(state);
    const pages_ok = if (state.pages) |pp|
        pp.update(state.allocator)
    else if (state.file_list) |fl| fl.items().len > 0 else true;
    const text_ok = state.kind == .bates or std.mem.trim(u8, textOf(state), " ").len > 0;
    c.gtk_widget_set_sensitive(state.dialog.ok, @intFromBool(pages_ok and text_ok));
    if (state.kind != .bates) return;
    const row = ui.cast(*c.AdwActionRow, state.start.?);
    const prefix = textOf(state);
    const digits: u8 = @intCast(spin(state.digits));
    const first = Document.batesNumber(state.allocator, prefix, spin(state.start), digits) catch return;
    defer state.allocator.free(first);
    var buf: [160]u8 = undefined;
    // How many pages get a number, if known: not past a file that won't open
    const count: usize = if (state.pages) |picker| count: {
        const chosen = picker.choice().pages(state.allocator, state.current, state.page_count) orelse
            return c.adw_action_row_set_subtitle(row, "");
        defer state.allocator.free(chosen);
        break :count chosen.len;
    } else count: {
        const known = previewedPages(state);
        if (!known.all or known.pages == 0) return c.adw_action_row_set_subtitle(row,
            // Translators: the first Bates number, e.g. "ABC000001", numbering files one after another
            i18n.print(&buf, tr("%s on, through the files in turn"), .{first.ptr}).ptr);
        break :count known.pages;
    };
    const final = Document.batesNumber(state.allocator, prefix, spin(state.start) + count -| 1, digits) catch return;
    defer state.allocator.free(final);
    c.adw_action_row_set_subtitle(row, if (count == 1)
        first.ptr
    else
        // Translators: the first and last Bates numbers, e.g. "ABC000001 to ABC000012"
        i18n.print(&buf, tr("%s to %s"), .{ first.ptr, final.ptr }).ptr);
}

fn onChanged(_: *c.GObject, _: ?*c.GParamSpec, data: ?*anyopaque) callconv(.c) void {
    update(ui.cast(*State, data.?));
}

fn onTextChanged(_: *c.GtkEditable, data: ?*anyopaque) callconv(.c) void {
    update(ui.cast(*State, data.?));
}

fn onAdd(_: *c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    const state = ui.cast(*State, data.?);
    const l = &last[@backingInt(state.kind)];
    const text = std.mem.trim(u8, textOf(state), " ");
    l.text_len = @min(text.len, l.text.len);
    @memcpy(l.text[0..l.text_len], text[0..l.text_len]);
    if (state.pages) |pp| l.pages = pp.choice();
    l.start = spin(state.start);
    l.digits = @intCast(@max(1, spin(state.digits)));
    l.place = c.adw_combo_row_get_selected(state.place);
    l.size = c.adw_spin_row_get_value(state.size);
    l.color = rows.colorOf(state.color);
    l.opacity = c.adw_spin_row_get_value(state.opacity);
    l.at = state.at;

    const files: []const [:0]u8 = if (state.file_list) |fl| fl.items() else &.{};
    const paths = state.allocator.alloc([:0]const u8, files.len) catch return;
    defer state.allocator.free(paths);
    for (files, paths) |f, *p| p.* = f;
    const opts: Options = .{
        .kind = state.kind,
        .pages = l.pages,
        .text = state.allocator.dupeSentinel(u8, text, 0) catch return,
        .paths = paths,
        .start = l.start,
        .digits = l.digits,
        .mark = markOf(state),
    };
    const chosen = state.chosen;
    // Destroyed later, so `paths` stay valid through the callback
    state.dialog.close();
    chosen.run(opts);
}

/// The Position row's index of Custom
fn customIndex(state: *const State) usize {
    const offset: usize = if (state.kind == .bates) margin_places else 0;
    return places.len - 1 - offset;
}

/// Chosen from the menu, Custom starts where the mark was
fn onPlaceChanged(row: *c.AdwComboRow, _: ?*c.GParamSpec, data: ?*anyopaque) callconv(.c) void {
    const state = ui.cast(*State, data.?);
    const now: usize = c.adw_combo_row_get_selected(row);
    if (now == customIndex(state) and state.last_place != now) startCustom(state);
    state.last_place = now;
    update(state);
}

/// `at` where the mark is now drawn on the shown page, with the Position before
fn startCustom(state: *State) void {
    const at = shownPage(state);
    const doc = previewDoc(state, at.file) orelse return;
    const text = previewText(state, at.index) orelse return;
    defer state.allocator.free(text);
    var mark = markOf(state);
    const offset: usize = if (state.kind == .bates) margin_places else 0;
    mark.place = places[@min(state.last_place + offset, places.len - 1)];
    const p = doc.markPlace(at.page, text, mark) orelse return;
    const size = doc.page_sizes[at.page];
    if (size.width <= 0 or size.height <= 0) return;
    // Turned only across the page, about its middle
    state.at = .{ (p.x + p.dx + p.width / 2) / size.width, (p.y + p.dy - mark.size * 0.72 / 2) / size.height };
}

/// The mark's middle to (`x`, `y`) in the preview, on the page; Position becomes Custom
fn placeAt(state: *State, x: f64, y: f64) void {
    const sheet = state.sheet orelse return;
    if (sheet.w <= 0 or sheet.h <= 0) return;
    state.at = .{
        @floatCast(std.math.clamp((x - sheet.x) / sheet.w, 0, 1)),
        @floatCast(std.math.clamp((y - sheet.y) / sheet.h, 0, 1)),
    };
    const custom = customIndex(state);
    state.last_place = custom;
    if (c.adw_combo_row_get_selected(state.place) != custom) {
        // Its handler updates
        c.adw_combo_row_set_selected(state.place, @intCast(custom));
    } else update(state);
}

fn onDragBegin(_: *c.GtkGestureDrag, x: f64, y: f64, data: ?*anyopaque) callconv(.c) void {
    const state = ui.cast(*State, data.?);
    state.drag_from = .{ x, y };
    placeAt(state, x, y);
}

fn onDragUpdate(_: *c.GtkGestureDrag, dx: f64, dy: f64, data: ?*anyopaque) callconv(.c) void {
    const state = ui.cast(*State, data.?);
    placeAt(state, state.drag_from[0] + dx, state.drag_from[1] + dy);
}

/// The mark as the rows now set it
fn markOf(state: *State) Document.TextMark {
    const offset: usize = if (state.kind == .bates) margin_places else 0;
    const place: usize = c.adw_combo_row_get_selected(state.place);
    return .{
        .size = @floatCast(c.adw_spin_row_get_value(state.size)),
        .rgb = rows.colorOf(state.color),
        .opacity = @floatCast(c.adw_spin_row_get_value(state.opacity) / 100),
        .place = places[@min(place + offset, places.len - 1)],
        .at = state.at,
    };
}

/// Page `page` of `file`, the one of `files` if any, `index` into the `count` marked
const Shown = struct { file: usize = 0, page: usize, index: usize, count: usize };

/// The chosen page the preview is at, else the current one; for files, a page of them
/// all, counted on from one to the next
fn shownPage(state: *State) Shown {
    const alone: Shown = .{ .page = state.current, .index = 0, .count = 1 };
    if (state.file_list != null) {
        const total = previewedPages(state).pages;
        if (total == 0) return alone;
        const i = @min(state.preview_index, total - 1);
        var rest = i;
        for (state.files, 0..) |f, n| {
            const pages = f.pages orelse break;
            if (rest < pages) return .{ .file = n, .page = rest, .index = i, .count = total };
            rest -= pages;
        }
        return alone;
    }
    const picker = state.pages orelse return alone;
    const chosen = picker.choice().pages(state.allocator, state.current, state.page_count) orelse return alone;
    defer state.allocator.free(chosen);
    if (chosen.len == 0) return alone;
    const i = @min(state.preview_index, chosen.len - 1);
    return .{ .page = chosen[i], .index = i, .count = chosen.len };
}

fn updatePreview(state: *State) void {
    const pv = state.preview orelse return;
    const at = shownPage(state);
    var buf: [64]u8 = undefined;
    c.gtk_label_set_text(ui.cast(*c.GtkLabel, pv.label), i18n.print(&buf, tr("Page %d"), .{@as(c_int, @intCast(at.page + 1))}).ptr);
    c.gtk_widget_set_visible(pv.name, @intFromBool(state.files.len > 1));
    if (state.files.len > 1) {
        // The end of the path, so ended as it is
        const path = state.files[at.file].path;
        const name = std.fs.path.basename(path);
        c.gtk_label_set_text(ui.cast(*c.GtkLabel, pv.name), path[path.len - name.len ..].ptr);
    }
    c.gtk_widget_set_sensitive(pv.prev, @intFromBool(at.index > 0));
    c.gtk_widget_set_sensitive(pv.next, @intFromBool(at.index + 1 < at.count));
    c.gtk_widget_set_visible(pv.slider, @intFromBool(at.count >= SLIDER_MIN_PAGES));
    state.sliding = true;
    defer state.sliding = false;
    const range = ui.cast(*c.GtkRange, pv.slider);
    c.gtk_range_set_range(range, 0, @floatFromInt(@max(at.count, 2) - 1));
    c.gtk_range_set_value(range, @floatFromInt(at.index));
    c.gtk_widget_queue_draw(pv.area);
}

fn step(state: *State, forward: bool) void {
    const at = shownPage(state);
    state.preview_index = if (forward) @min(at.index + 1, at.count - 1) else at.index -| 1;
    updatePreview(state);
}

fn onSlide(range: *c.GtkRange, data: ?*anyopaque) callconv(.c) void {
    const state = ui.cast(*State, data.?);
    if (state.sliding) return;
    state.preview_index = @intFromFloat(@max(0, @round(c.gtk_range_get_value(range))));
    updatePreview(state);
}

fn onPrev(_: *c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    step(ui.cast(*State, data.?), false);
}

fn onNext(_: *c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    step(ui.cast(*State, data.?), true);
}

/// What the preview's page gets: the watermark, or its Bates number, `index` pages into
/// the chosen ones; caller frees
fn previewText(state: *State, index: usize) ?[:0]u8 {
    const text = std.mem.trim(u8, textOf(state), " ");
    return switch (state.kind) {
        .watermark => if (text.len == 0) null else state.allocator.dupeSentinel(u8, text, 0) catch null,
        .bates => Document.batesNumber(state.allocator, textOf(state), spin(state.start) + index, @intCast(@max(1, spin(state.digits)))) catch null,
    };
}

/// The page fitted in, and the mark drawn over it where the document will get it; the
/// text is stretched to MuPDF's measure, as the font here may be a stand-in for Helvetica
fn onDraw(area: ?*c.GtkDrawingArea, cr_opt: ?*c.cairo_t, width: c_int, height: c_int, data: ?*anyopaque) callconv(.c) void {
    const state = ui.cast(*State, data.?);
    const cr = cr_opt orelse return;
    const at = shownPage(state);
    const page = at.page;
    const doc = previewDoc(state, at.file) orelse return;
    if (page >= doc.pageCount()) return;
    const size = doc.page_sizes[page];
    const pad = 8.0;
    const w: f64 = @floatFromInt(width);
    const h: f64 = @floatFromInt(height);
    const fit = @min((w - 2 * pad) / size.width, (h - 2 * pad) / size.height);
    if (fit <= 0) return;
    const pw = size.width * fit;
    const ph = size.height * fit;
    const ox = @round((w - pw) / 2);
    const oy = @round((h - ph) / 2);
    state.sheet = .{ .x = ox, .y = oy, .w = pw, .h = ph };

    const sf: f64 = @floatFromInt(@max(1, c.gtk_widget_get_scale_factor(ui.cast(*c.GtkWidget, area.?))));
    const px: c_int = @intFromFloat(@round(pw * sf));
    if (state.surface == null or state.shown_page != page or state.shown_file != at.file or state.shown_px != px) {
        dropShown(state);
        state.shown_page = page;
        state.shown_file = at.file;
        state.shown_px = px;
        if (doc.renderPageForPrint(page, @floatCast(fit * sf), 0)) |pix| {
            state.shown = pix;
            if (pix.stride == c.cairo_format_stride_for_width(c.CAIRO_FORMAT_RGB24, pix.width))
                state.surface = c.cairo_image_surface_create_for_data(pix.samples, c.CAIRO_FORMAT_RGB24, pix.width, pix.height, pix.stride);
        }
    }

    // The sheet, with an edge against the dialog
    c.cairo_rectangle(cr, ox - 1, oy - 1, pw + 2, ph + 2);
    c.cairo_set_source_rgba(cr, 0, 0, 0, 0.2);
    c.cairo_fill(cr);
    c.cairo_rectangle(cr, ox, oy, pw, ph);
    c.cairo_set_source_rgb(cr, 1, 1, 1);
    c.cairo_fill(cr);
    if (state.surface) |s| {
        c.cairo_save(cr);
        c.cairo_translate(cr, ox, oy);
        c.cairo_scale(cr, 1 / sf, 1 / sf);
        c.cairo_set_source_surface(cr, s, 0, 0);
        c.cairo_paint(cr);
        c.cairo_restore(cr);
    }

    const text = previewText(state, at.index) orelse return;
    defer state.allocator.free(text);
    const mark = markOf(state);
    const p = doc.markPlace(page, text, mark) orelse return;
    c.cairo_save(cr);
    defer c.cairo_restore(cr);
    c.cairo_rectangle(cr, ox, oy, pw, ph);
    c.cairo_clip(cr);
    c.cairo_translate(cr, ox, oy);
    c.cairo_scale(cr, fit, fit);
    c.cairo_translate(cr, p.x, p.y);
    c.cairo_rotate(cr, std.math.degreesToRadians(@as(f64, p.angle)));
    c.cairo_translate(cr, p.dx, p.dy);
    c.cairo_select_font_face(cr, "Helvetica", c.CAIRO_FONT_SLANT_NORMAL, c.CAIRO_FONT_WEIGHT_NORMAL);
    c.cairo_set_font_size(cr, mark.size);
    var ext: c.cairo_text_extents_t = undefined;
    c.cairo_text_extents(cr, text.ptr, &ext);
    if (ext.x_advance > 0) c.cairo_scale(cr, p.width / ext.x_advance, 1);
    c.cairo_set_source_rgba(cr, mark.rgb[0], mark.rgb[1], mark.rgb[2], mark.opacity);
    c.cairo_move_to(cr, 0, 0);
    c.cairo_show_text(cr, text.ptr);
}
