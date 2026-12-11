//! A boxed list of files for a tool to work on, in order: more can be added, and each
//! moved up or down, or removed
const FileList = @This();

const std = @import("std");
const c = @import("c");
const ui = @import("../ui.zig");
const i18n = @import("../i18n.zig");
const tr = i18n.tr;
const dialogs = @import("../dialogs.zig");

const ROW_INDEX_KEY = "tpz-file-list-index";

allocator: std.mem.Allocator,
/// Where the file chooser opens from
parent: *c.GtkWidget,
list: *c.GtkListBox,
/// Owned, in order
paths: std.ArrayList([:0]const u8) = .empty,
/// Shown when there are none
empty_text: [*:0]const u8,
/// The file chooser's title
add_title: [*:0]const u8,
on_change: *const fn (?*anyopaque) void,
userdata: ?*anyopaque,

/// In `group`, with an Add button in its header, `add_title` its tooltip and its file
/// chooser's title; `on_change` follows every change,
/// `initial` included. Free with `destroy` once the dialog is gone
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

/// The files, in order; valid until the next change
pub fn items(self: *const FileList) []const [:0]const u8 {
    return self.paths.items;
}

/// Copies `new_paths` to the end
pub fn addPaths(self: *FileList, new_paths: []const [:0]const u8) void {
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
        if (std.fs.path.dirname(path)) |dir| {
            var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
            if (std.fmt.bufPrintSentinel(&dir_buf, "{s}", .{dir}, 0)) |dir_z| {
                c.adw_action_row_set_subtitle(row, dir_z.ptr);
            } else |_| {}
        }
        self.addButton(row, i, "go-up-symbolic", tr("Move Up"), i > 0, &onMoveUp);
        self.addButton(row, i, "go-down-symbolic", tr("Move Down"), i + 1 < count, &onMoveDown);
        self.addButton(row, i, "list-remove-symbolic", tr("Remove"), true, &onRemove);
        c.gtk_list_box_append(self.list, ui.cast(*c.GtkWidget, row));
    }
}

fn addButton(
    self: *FileList,
    row: *c.AdwActionRow,
    index: usize,
    icon: [*:0]const u8,
    tip: [*:0]const u8,
    sensitive: bool,
    handler: *const fn (*c.GtkWidget, ?*anyopaque) callconv(.c) void,
) void {
    const btn = ui.iconButton(icon, tip, &.{"flat"});
    c.gtk_widget_set_valign(btn, c.GTK_ALIGN_CENTER);
    c.gtk_widget_set_sensitive(btn, @intFromBool(sensitive));
    c.g_object_set_data(ui.cast(*c.GObject, btn), ROW_INDEX_KEY, @ptrFromInt(index + 1));
    ui.connect(btn, "clicked", handler, self);
    c.adw_action_row_add_suffix(row, btn);
}

fn buttonIndex(btn: *c.GtkWidget) ?usize {
    const raw = c.g_object_get_data(ui.cast(*c.GObject, btn), ROW_INDEX_KEY) orelse return null;
    return @intFromPtr(raw) - 1;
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

fn onMoveUp(btn: *c.GtkWidget, data: ?*anyopaque) callconv(.c) void {
    const self = ui.cast(*FileList, data.?);
    const i = buttonIndex(btn) orelse return;
    if (i == 0 or i >= self.paths.items.len) return;
    std.mem.swap([:0]const u8, &self.paths.items[i - 1], &self.paths.items[i]);
    self.changed();
}

fn onMoveDown(btn: *c.GtkWidget, data: ?*anyopaque) callconv(.c) void {
    const self = ui.cast(*FileList, data.?);
    const i = buttonIndex(btn) orelse return;
    if (i + 1 >= self.paths.items.len) return;
    std.mem.swap([:0]const u8, &self.paths.items[i], &self.paths.items[i + 1]);
    self.changed();
}

fn onRemove(btn: *c.GtkWidget, data: ?*anyopaque) callconv(.c) void {
    const self = ui.cast(*FileList, data.?);
    const i = buttonIndex(btn) orelse return;
    if (i >= self.paths.items.len) return;
    self.allocator.free(self.paths.orderedRemove(i));
    self.changed();
}
