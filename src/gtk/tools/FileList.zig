//! Reorderable boxed list of PDF paths with an Add button for tool dialogs.

const FileList = @This();

const std = @import("std");
const c = @import("c");
const ui = @import("../ui.zig");
const rows = @import("../rows.zig");
const dialogs = @import("../dialogs.zig");

allocator: std.mem.Allocator,
parent: *c.GtkWidget,
list: *c.GtkListBox,
paths: std.ArrayList([:0]const u8) = .empty,
empty_text: [*:0]const u8,
add_title: [*:0]const u8,
on_change: *const fn (?*anyopaque) void,
userdata: ?*anyopaque,
reorder: rows.ReorderableList = undefined,

/// Attach a reorderable file list and header Add button to `group`; free with `destroy` when the dialog closes.
pub fn create(
    allocator: std.mem.Allocator,
    parent: *c.GtkWidget,
    group: *c.AdwPreferencesGroup,
    add_title: [*:0]const u8,
    empty_text: [*:0]const u8,
    initial: []const [:0]const u8,
    on_change: *const fn (?*anyopaque) void,
    userdata: ?*anyopaque,
) !*FileList {
    const self = try allocator.create(FileList);
    const add_btn = ui.iconButton("list-add-symbolic", add_title, &.{"flat"});
    c.gtk_widget_set_valign(add_btn, c.GTK_ALIGN_CENTER);
    c.adw_preferences_group_set_header_suffix(group, add_btn);

    const list = ui.cast(*c.GtkListBox, c.gtk_list_box_new());
    c.gtk_list_box_set_selection_mode(list, c.GTK_SELECTION_NONE);
    c.gtk_widget_add_css_class(ui.cast(*c.GtkWidget, list), "boxed-list");
    c.adw_preferences_group_add(group, ui.cast(*c.GtkWidget, list));

    self.* = .{
        .allocator = allocator,
        .parent = parent,
        .list = list,
        .empty_text = empty_text,
        .add_title = add_title,
        .on_change = on_change,
        .userdata = userdata,
        .reorder = .{
            .on_move = &onMove,
            .on_remove = &onRemove,
            .userdata = self,
        },
    };
    ui.connect(add_btn, "clicked", &onAddClicked, self);
    self.addPaths(initial);
    return self;
}

pub fn destroy(self: *FileList) void {
    for (self.paths.items) |p| self.allocator.free(p);
    self.paths.deinit(self.allocator);
    self.allocator.destroy(self);
}

/// Ordered file paths; valid until the next mutation.
pub fn items(self: *const FileList) []const [:0]const u8 {
    return self.paths.items;
}

fn addPaths(self: *FileList, new_paths: []const [:0]const u8) void {
    for (new_paths) |p| {
        const dup = self.allocator.dupeSentinel(u8, p, 0) catch continue;
        self.paths.append(self.allocator, dup) catch {
            self.allocator.free(dup);
            continue;
        };
    }
    self.changed();
}

fn changed(self: *FileList) void {
    self.rebuild();
    self.on_change(self.userdata);
}

fn rebuild(self: *FileList) void {
    c.gtk_list_box_remove_all(self.list);
    if (self.paths.items.len == 0) {
        const empty = ui.cast(*c.AdwActionRow, c.adw_action_row_new());
        c.adw_preferences_row_set_title(ui.cast(*c.AdwPreferencesRow, empty), self.empty_text);
        c.gtk_widget_add_css_class(ui.cast(*c.GtkWidget, empty), "dim-label");
        c.gtk_list_box_append(self.list, ui.cast(*c.GtkWidget, empty));
        return;
    }
    const count = self.paths.items.len;
    for (self.paths.items, 0..) |path, i| {
        const row = ui.cast(*c.AdwActionRow, c.adw_action_row_new());
        c.adw_preferences_row_set_title(ui.cast(*c.AdwPreferencesRow, row), ui.basename(path).ptr);
        c.adw_preferences_row_set_use_markup(ui.cast(*c.AdwPreferencesRow, row), 0);
        if (std.Io.Dir.path.dirname(path)) |dir| {
            var dir_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
            if (ui.copyZ(&dir_buf, dir)) |dir_z| {
                c.adw_action_row_set_subtitle(row, dir_z.ptr);
            }
        }
        self.reorder.attachRow(row, i, count);
        c.gtk_list_box_append(self.list, ui.cast(*c.GtkWidget, row));
    }
}

fn onAddClicked(_: *c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    const self = ui.cast(*FileList, data.?);
    const root = c.gtk_widget_get_root(self.parent) orelse return;
    dialogs.showOpenMultipleDialog(
        ui.cast(*c.GtkWindow, root),
        dialogs.fileDialog(self.add_title, .pdf),
        FileList,
        self,
        addPaths,
    );
}

fn onMove(data: ?*anyopaque, from: usize, to: usize) void {
    const self = ui.cast(*FileList, data.?);
    if (from >= self.paths.items.len or to >= self.paths.items.len or from == to) return;
    const item = self.paths.orderedRemove(from);
    self.paths.insertAssumeCapacity(to, item);
    self.changed();
}

fn onRemove(data: ?*anyopaque, index: usize) void {
    const self = ui.cast(*FileList, data.?);
    if (index >= self.paths.items.len) return;
    self.allocator.free(self.paths.orderedRemove(index));
    self.changed();
}
