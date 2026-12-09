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

pub const Kind = enum { watermark, bates };

/// Owned text, freed by `deinit`
pub const Options = struct {
    kind: Kind,
    pages: PagePicker.Choice,
    /// The watermark, or the Bates prefix
    text: [:0]u8,
    start: u64,
    digits: u8,
    mark: Document.TextMark,

    pub fn deinit(self: Options, allocator: std.mem.Allocator) void {
        allocator.free(self.text);
    }
};

const places = [_]Document.Placement{ .diagonal, .center, .top_left, .top_center, .top_right, .bottom_left, .bottom_center, .bottom_right };
const place_labels = [_:null]?[*:0]const u8{
    i18n.mark("Across the Page"),
    i18n.mark("Center"),
    i18n.mark("Top Left"),
    i18n.mark("Top Center"),
    i18n.mark("Top Right"),
    i18n.mark("Bottom Left"),
    i18n.mark("Bottom Center"),
    i18n.mark("Bottom Right"),
};
/// Bates numbers go in a margin: the places after the first two
const margin_places = 2;

const colors = [_][3]f32{ .{ 0.5, 0.5, 0.5 }, .{ 0.8, 0.1, 0.1 }, .{ 0.1, 0.3, 0.8 }, .{ 0, 0, 0 } };
const color_labels = [_:null]?[*:0]const u8{ i18n.mark("Gray"), i18n.mark("Red"), i18n.mark("Blue"), i18n.mark("Black") };

/// The last choices of each kind, kept for the session
const Last = struct {
    text: [64]u8 = undefined,
    text_len: usize = 0,
    pages: PagePicker.Choice = .{},
    start: u64 = 1,
    digits: u8 = 6,
    place: usize,
    size: f64,
    color: usize,
    opacity: f64,
};
var last: [2]Last = .{
    .{ .place = 0, .size = 72, .color = 0, .opacity = 30 },
    .{ .place = 7 - margin_places, .size = 12, .color = 3, .opacity = 100 },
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
    color: *c.AdwComboRow,
    opacity: *c.AdwSpinRow,
    pages: PagePicker,
    current: usize,
    page_count: usize,
};

/// About page `current`; Add closes it and calls `onChosen`, which owns the options
pub fn show(
    allocator: std.mem.Allocator,
    parent: *c.GtkWidget,
    kind: Kind,
    current: usize,
    page_count: usize,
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

    const g = d.group("", switch (kind) {
        .watermark => tr("Drawn into the pages, over what is there"),
        .bates => tr("A running number on each page, for legal filing"),
    });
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
    const color = rows.comboRow(lg, tr("Color"), &color_labels, l.color);
    const opacity = rows.spinRow(lg, tr("Opacity"), null, 5, 100, l.opacity);
    rows.setUnit(opacity, "%");

    const pg = d.group("", null);
    const pages = PagePicker.add(pg, l.pages, page_count);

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
    };
    ui.connect(text, "changed", &onTextChanged, state);
    if (start) |s| ui.connect(s, "notify::value", &onChanged, state);
    if (digits) |s| ui.connect(s, "notify::value", &onChanged, state);
    pages.connect(&onChanged, state);
    ui.connect(d.ok, "clicked", &onAdd, state);
    update(state);
    d.present(parent, State, state);
}

fn textOf(state: *State) []const u8 {
    return std.mem.span(c.gtk_editable_get_text(ui.cast(*c.GtkEditable, state.text)));
}

fn spin(row: ?*c.AdwSpinRow) u64 {
    return @intFromFloat(@max(0, c.adw_spin_row_get_value(row orelse return 0)));
}

/// A watermark needs text; Bates numbers show the first and last of the range
fn update(state: *State) void {
    const pages_ok = state.pages.update(state.allocator);
    const text_ok = state.kind == .bates or std.mem.trim(u8, textOf(state), " ").len > 0;
    c.gtk_widget_set_sensitive(state.dialog.ok, @intFromBool(pages_ok and text_ok));
    if (state.kind != .bates) return;
    const row = ui.cast(*c.AdwActionRow, state.start.?);
    const chosen = state.pages.choice().pages(state.allocator, state.current, state.page_count) orelse
        return c.adw_action_row_set_subtitle(row, "");
    defer state.allocator.free(chosen);
    const prefix = textOf(state);
    const digits: u8 = @intCast(spin(state.digits));
    const first = Document.batesNumber(state.allocator, prefix, spin(state.start), digits) catch return;
    defer state.allocator.free(first);
    const final = Document.batesNumber(state.allocator, prefix, spin(state.start) + chosen.len -| 1, digits) catch return;
    defer state.allocator.free(final);
    var buf: [160]u8 = undefined;
    c.adw_action_row_set_subtitle(row, if (chosen.len == 1)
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
    l.pages = state.pages.choice();
    l.start = spin(state.start);
    l.digits = @intCast(@max(1, spin(state.digits)));
    l.place = c.adw_combo_row_get_selected(state.place);
    l.size = c.adw_spin_row_get_value(state.size);
    l.color = @min(c.adw_combo_row_get_selected(state.color), colors.len - 1);
    l.opacity = c.adw_spin_row_get_value(state.opacity);

    const offset: usize = if (state.kind == .bates) margin_places else 0;
    const opts: Options = .{
        .kind = state.kind,
        .pages = l.pages,
        .text = state.allocator.dupeSentinel(u8, text, 0) catch return,
        .start = l.start,
        .digits = l.digits,
        .mark = .{
            .size = @floatCast(l.size),
            .rgb = colors[l.color],
            .opacity = @floatCast(l.opacity / 100),
            .place = places[@min(l.place + offset, places.len - 1)],
        },
    };
    const chosen = state.chosen;
    state.dialog.close();
    chosen.run(opts);
}
