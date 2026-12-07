//! Merge PDFs dialog: pick and reorder PDFs to join into a single file

const std = @import("std");
const c = @import("c");
const ui = @import("../ui.zig");
const dialogs = @import("../dialogs.zig");
const tools = @import("../tools.zig");

pub const Options = struct {
    /// Borrowed slice valid during the callback
    paths: []const [:0]const u8,
};

const ROW_INDEX_KEY = "tpz-merge-index";

const State = struct {
    allocator: std.mem.Allocator,
    parent: *c.GtkWidget,
    dialog: tools.Dialog,
    chosen: tools.Callback(Options),
    list: *c.GtkListBox,
    empty_row: *c.AdwActionRow,
    paths: std.ArrayList([:0]u8) = .empty,

    pub fn deinit(self: *State) void {
        for (self.paths.items) |p| self.allocator.free(p);
        self.paths.deinit(self.allocator);
    }

    fn rebuild(self: *State) void {
        c.gtk_list_box_remove_all(self.list);
        if (self.paths.items.len == 0) {
            const empty = ui.cast(*c.AdwActionRow, c.adw_action_row_new());
            c.adw_preferences_row_set_title(ui.cast(*c.AdwPreferencesRow, empty), "Add at least two PDFs to merge");
            c.gtk_widget_add_css_class(ui.cast(*c.GtkWidget, empty), "dim-label");
            c.gtk_list_box_append(self.list, ui.cast(*c.GtkWidget, empty));
            self.empty_row = empty;
        } else {
            const count = self.paths.items.len;
            for (self.paths.items, 0..) |path, i| {
                const row = ui.cast(*c.AdwActionRow, c.adw_action_row_new());
                const base = std.fs.path.basename(path);
                const base_z = path[path.len - base.len ..];
                c.adw_preferences_row_set_title(ui.cast(*c.AdwPreferencesRow, row), base_z.ptr);
                c.adw_preferences_row_set_use_markup(ui.cast(*c.AdwPreferencesRow, row), 0);
                if (std.fs.path.dirname(path)) |dir| {
                    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
                    if (std.fmt.bufPrintSentinel(&dir_buf, "{s}", .{dir}, 0)) |dir_z| {
                        c.adw_action_row_set_subtitle(row, dir_z.ptr);
                    } else |_| {}
                }

                const up_btn = ui.iconButton("go-up-symbolic", "Move Up", &.{"flat"});
                c.gtk_widget_set_valign(up_btn, c.GTK_ALIGN_CENTER);
                c.gtk_widget_set_sensitive(up_btn, @intFromBool(i > 0));
                c.g_object_set_data(ui.cast(*c.GObject, up_btn), ROW_INDEX_KEY, @ptrFromInt(i + 1));
                ui.connect(up_btn, "clicked", &onMoveUp, self);
                c.adw_action_row_add_suffix(row, up_btn);

                const down_btn = ui.iconButton("go-down-symbolic", "Move Down", &.{"flat"});
                c.gtk_widget_set_valign(down_btn, c.GTK_ALIGN_CENTER);
                c.gtk_widget_set_sensitive(down_btn, @intFromBool(i + 1 < count));
                c.g_object_set_data(ui.cast(*c.GObject, down_btn), ROW_INDEX_KEY, @ptrFromInt(i + 1));
                ui.connect(down_btn, "clicked", &onMoveDown, self);
                c.adw_action_row_add_suffix(row, down_btn);

                const rm_btn = ui.iconButton("list-remove-symbolic", "Remove", &.{"flat"});
                c.gtk_widget_set_valign(rm_btn, c.GTK_ALIGN_CENTER);
                c.g_object_set_data(ui.cast(*c.GObject, rm_btn), ROW_INDEX_KEY, @ptrFromInt(i + 1));
                ui.connect(rm_btn, "clicked", &onRemove, self);
                c.adw_action_row_add_suffix(row, rm_btn);

                c.gtk_list_box_append(self.list, ui.cast(*c.GtkWidget, row));
            }
        }
        c.gtk_widget_set_sensitive(self.dialog.ok, @intFromBool(self.paths.items.len >= 2));
    }

    fn addPaths(self: *State, new_paths: []const [:0]const u8) void {
        for (new_paths) |p| {
            const dup = self.allocator.dupeSentinel(u8, p, 0) catch continue;
            self.paths.append(self.allocator, dup) catch {
                self.allocator.free(dup);
                continue;
            };
        }
        self.rebuild();
    }
};

/// Merge closes the dialog and calls `onChosen` with the ordered PDF paths
pub fn show(
    allocator: std.mem.Allocator,
    parent: *c.GtkWidget,
    initial_paths: []const [:0]const u8,
    comptime T: type,
    target: *T,
    comptime onChosen: fn (*T, Options) void,
) void {
    const state = allocator.create(State) catch return;
    const d = tools.Dialog.create("Merge PDFs", "_Merge…", false);
    d.setWidth(540);

    const group = d.group("Documents", "Merged in the order shown below");
    const add_btn = c.gtk_button_new_with_mnemonic("_Add PDFs…");
    c.gtk_widget_add_css_class(add_btn, "flat");
    c.adw_preferences_group_set_header_suffix(group, add_btn);

    const list = ui.cast(*c.GtkListBox, c.gtk_list_box_new());
    c.gtk_list_box_set_selection_mode(list, c.GTK_SELECTION_NONE);
    c.gtk_widget_add_css_class(ui.cast(*c.GtkWidget, list), "boxed-list");
    c.adw_preferences_group_add(group, ui.cast(*c.GtkWidget, list));

    state.* = .{
        .allocator = allocator,
        .parent = parent,
        .dialog = d,
        .chosen = .init(T, target, onChosen),
        .list = list,
        .empty_row = undefined,
    };
    state.addPaths(initial_paths);

    ui.connect(add_btn, "clicked", &onAddClicked, state);
    ui.connect(d.ok, "clicked", &onMergeClicked, state);
    d.present(parent, State, state);
}

fn buttonIndex(btn: *c.GtkWidget) ?usize {
    const raw = c.g_object_get_data(ui.cast(*c.GObject, btn), ROW_INDEX_KEY) orelse return null;
    return @intFromPtr(raw) - 1;
}

fn onAddClicked(_: *c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    const state = ui.cast(*State, data.?);
    const root = c.gtk_widget_get_root(state.parent) orelse return;
    dialogs.showOpenMultipleDialog(
        ui.cast(*c.GtkWindow, root),
        dialogs.fileDialog("Add PDFs to Merge", .pdf),
        State,
        state,
        State.addPaths,
    );
}

fn onMoveUp(btn: *c.GtkWidget, data: ?*anyopaque) callconv(.c) void {
    const state = ui.cast(*State, data.?);
    const i = buttonIndex(btn) orelse return;
    if (i == 0 or i >= state.paths.items.len) return;
    std.mem.swap([:0]u8, &state.paths.items[i - 1], &state.paths.items[i]);
    state.rebuild();
}

fn onMoveDown(btn: *c.GtkWidget, data: ?*anyopaque) callconv(.c) void {
    const state = ui.cast(*State, data.?);
    const i = buttonIndex(btn) orelse return;
    if (i + 1 >= state.paths.items.len) return;
    std.mem.swap([:0]u8, &state.paths.items[i], &state.paths.items[i + 1]);
    state.rebuild();
}

fn onRemove(btn: *c.GtkWidget, data: ?*anyopaque) callconv(.c) void {
    const state = ui.cast(*State, data.?);
    const i = buttonIndex(btn) orelse return;
    if (i >= state.paths.items.len) return;
    const removed = state.paths.orderedRemove(i);
    state.allocator.free(removed);
    state.rebuild();
}

fn onMergeClicked(_: *c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    const state = ui.cast(*State, data.?);
    if (state.paths.items.len < 2) return;
    const slices = state.allocator.alloc([:0]const u8, state.paths.items.len) catch return;
    defer state.allocator.free(slices);
    for (state.paths.items, slices) |p, *s| s.* = p;
    state.dialog.close();
    state.chosen.run(.{ .paths = slices });
}
