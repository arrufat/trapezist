//! Compare Files dialog: the old and new versions of a PDF to compare

const std = @import("std");
const c = @import("c");
const ui = @import("../ui.zig");
const i18n = @import("../i18n.zig");
const tr = i18n.tr;
const Document = @import("core").Document;
const dialogs = @import("../dialogs.zig");
const rows = @import("../rows.zig");
const tools = @import("../tools.zig");

const Mode = Document.Files.CompareMode;

pub const Options = struct {
    /// Borrowed, for the callback
    old: [:0]const u8,
    new: [:0]const u8,
    mode: Mode = .text,
};

var last_mode: Mode = .text;

const mode_labels = [_:null]?[*:0]const u8{
    i18n.mark("Text"),
    i18n.mark("Visual (Page Images)"),
};

const State = struct {
    allocator: std.mem.Allocator,
    parent: *c.GtkWindow,
    dialog: tools.Dialog,
    chosen: tools.Callback(Options),
    swap: *c.GtkWidget,
    mode_row: *c.AdwComboRow,
    /// Old, then new
    sides: [2]Side,

    pub fn deinit(self: *State) void {
        for (self.sides) |s| if (s.path) |p| self.allocator.free(p);
    }
};

const Side = struct {
    state: *State,
    row: *c.AdwActionRow,
    path: ?[:0]u8 = null,
    title: [*:0]const u8,
};

/// Compare closes the dialog and calls `onChosen` with both paths
pub fn show(
    allocator: std.mem.Allocator,
    parent: *c.GtkWidget,
    initial_old: ?[:0]const u8,
    initial_new: ?[:0]const u8,
    unsaved: bool,
    comptime T: type,
    target: *T,
    comptime onChosen: fn (*T, Options) void,
) void {
    const state = allocator.create(State) catch return;
    const d = tools.Dialog.create(tr("Compare Files"), tr("_Compare"), unsaved);
    d.setWidth(520);
    const group = d.group(tr("Documents"), tr("Deletions appear on the left, insertions on the right"));
    const swap = ui.iconButton("object-flip-vertical-symbolic", tr("Swap Old and New"), &.{"flat"});
    c.gtk_widget_set_valign(swap, c.GTK_ALIGN_CENTER);
    c.adw_preferences_group_set_header_suffix(group, swap);
    const old = rows.buttonRow(group, tr("Old Version"), tr("Choose…"));
    const new = rows.buttonRow(group, tr("New Version"), tr("Choose…"));
    const mode_group = d.group(tr("Comparison"), null);
    const mode_row = rows.comboRow(mode_group, tr("Compare"), &mode_labels, @backingInt(last_mode));

    state.* = .{
        .allocator = allocator,
        .parent = ui.cast(*c.GtkWindow, parent),
        .dialog = d,
        .chosen = .init(T, target, onChosen),
        .swap = swap,
        .mode_row = mode_row,
        .sides = .{
            .{ .state = state, .row = old.row, .title = tr("Choose Old Version") },
            .{ .state = state, .row = new.row, .title = tr("Choose New Version") },
        },
    };
    for (&state.sides, [2]?[:0]const u8{ initial_old, initial_new }) |*s, initial| {
        c.adw_action_row_set_subtitle_lines(s.row, 1);
        if (initial) |p| s.path = allocator.dupeSentinel(u8, p, 0) catch null;
    }
    ui.connect(old.button, "clicked", &onChoose, &state.sides[0]);
    ui.connect(new.button, "clicked", &onChoose, &state.sides[1]);
    ui.connect(swap, "clicked", &onSwap, state);
    rows.onChange(.{mode_row}, State, state, sync);
    ui.connect(d.ok, "clicked", &onCompare, state);
    sync(state);
    d.present(parent, State, state);
}

fn currentMode(state: *const State) Mode {
    return if (c.adw_combo_row_get_selected(state.mode_row) == 1) .visual else .text;
}

fn sync(state: *State) void {
    for (state.sides) |s| c.adw_action_row_set_subtitle(s.row, if (s.path) |p| ui.basename(p).ptr else tr("No file chosen"));
    const mode_desc: [*:0]const u8 = switch (currentMode(state)) {
        .text => tr("Compare words and follow reflowed paragraphs"),
        .visual => tr("Compare rendered pages for scans, figures and layout"),
    };
    c.adw_action_row_set_subtitle(ui.cast(*c.AdwActionRow, state.mode_row), mode_desc);
    const old = state.sides[0].path != null;
    const new = state.sides[1].path != null;
    c.gtk_widget_set_sensitive(state.dialog.ok, @intFromBool(old and new));
    c.gtk_widget_set_sensitive(state.swap, @intFromBool(old or new));
}

fn onChoose(_: *c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    const side = ui.cast(*Side, data.?);
    dialogs.showOpenDialog(side.state.parent, dialogs.fileDialog(side.title, .pdf), Side, side, onChosenFile);
}

fn onChosenFile(side: *Side, path: [:0]const u8) void {
    const allocator = side.state.allocator;
    const copy = allocator.dupeSentinel(u8, path, 0) catch return;
    if (side.path) |old| allocator.free(old);
    side.path = copy;
    sync(side.state);
}

fn onSwap(_: *c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    const state = ui.cast(*State, data.?);
    std.mem.swap(?[:0]u8, &state.sides[0].path, &state.sides[1].path);
    sync(state);
}

fn onCompare(_: *c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    const state = ui.cast(*State, data.?);
    const old = state.sides[0].path orelse return;
    const new = state.sides[1].path orelse return;
    const mode = currentMode(state);
    last_mode = mode;
    state.dialog.submit(state.chosen, .{ .old = old, .new = new, .mode = mode });
}
