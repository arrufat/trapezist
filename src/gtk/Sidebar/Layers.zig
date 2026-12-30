//! Sidebar Layers tab: PDF optional-content toggles (display only, does not mutate the PDF).
const Layers = @This();

const std = @import("std");
const c = @import("c");
const Document = @import("core").Document;
const Sidebar = @import("../Sidebar.zig");
const ui = @import("../ui.zig");
const i18n = @import("../i18n.zig");
const tr = i18n.tr;
const cast = ui.cast;

const INDEX_KEY = "tpz-layer-index";
const INDENT = 18;

allocator: std.mem.Allocator,
page: *c.AdwViewStackPage,
list: *c.GtkListBox,
entries: std.ArrayList(Entry) = .empty,
doc: ?*Document = null,
syncing: bool = false,

const Entry = struct {
    button: ?*c.GtkCheckButton,
    kind: Document.Layer.Kind,
};

/// Create the Layers tab in `stack` (initially hidden).
pub fn create(allocator: std.mem.Allocator, stack: *c.AdwViewStack) Layers {
    const tab = Sidebar.listTab(stack, "layers", tr("Layers"), "layers-symbolic", c.GTK_SELECTION_NONE);
    ui.onKey(tab.list, false, &Sidebar.onListKey, null);
    return .{ .allocator = allocator, .page = tab.page, .list = tab.list };
}

pub fn deinit(self: *Layers) void {
    self.entries.deinit(self.allocator);
}

/// Populate layer toggles for `doc` (null clears and hides the tab).
pub fn load(self: *Layers, doc: ?*Document) void {
    self.doc = doc;
    self.entries.clearRetainingCapacity();
    c.gtk_list_box_remove_all(self.list);
    const items: []Document.Layer = if (doc) |d| d.layers(self.allocator) catch &.{} else &.{};
    defer if (items.len > 0) Document.freeLayers(self.allocator, items);
    self.entries.ensureTotalCapacity(self.allocator, items.len) catch return c.adw_view_stack_page_set_visible(self.page, 0);

    self.syncing = true;
    defer self.syncing = false;
    var group: ?*c.GtkCheckButton = null;
    for (items, 0..) |it, i| {
        const widget: *c.GtkWidget = switch (it.kind) {
            .label => blk: {
                const label = c.gtk_label_new(it.text.ptr);
                c.gtk_label_set_xalign(cast(*c.GtkLabel, label), 0.0);
                c.gtk_label_set_ellipsize(cast(*c.GtkLabel, label), c.PANGO_ELLIPSIZE_END);
                c.gtk_widget_add_css_class(label, "heading");
                break :blk label;
            },
            .checkbox, .radio => blk: {
                const button = c.gtk_check_button_new_with_label(it.text.ptr);
                const check = cast(*c.GtkCheckButton, button);
                if (it.kind == .radio) {
                    const prev = if (i > 0) items[i - 1] else null;
                    if (prev == null or prev.?.kind != .radio or prev.?.depth != it.depth) group = null;
                    if (group) |g| c.gtk_check_button_set_group(check, g) else group = check;
                }
                c.gtk_check_button_set_active(check, @intFromBool(it.shown));
                c.gtk_widget_set_sensitive(button, @intFromBool(!it.locked));
                c.g_object_set_data(cast(*c.GObject, button), INDEX_KEY, @ptrFromInt(i + 1));
                ui.connect(button, "toggled", &onToggled, self);
                break :blk button;
            },
        };
        c.gtk_widget_set_margin_start(widget, @intCast(6 + INDENT * @as(u32, @min(it.depth, 8))));
        c.gtk_list_box_append(self.list, widget);
        const row = c.gtk_widget_get_parent(widget);
        c.gtk_list_box_row_set_activatable(cast(*c.GtkListBoxRow, row), 0);
        self.entries.appendAssumeCapacity(.{
            .button = if (it.kind == .label) null else cast(*c.GtkCheckButton, widget),
            .kind = it.kind,
        });
    }
    c.adw_view_stack_page_set_visible(self.page, @intFromBool(items.len > 0));
}

fn sync(self: *Layers) void {
    const doc = self.doc orelse return;
    const items = doc.layers(self.allocator) catch return;
    defer Document.freeLayers(self.allocator, items);
    if (items.len != self.entries.items.len) return;
    self.syncing = true;
    defer self.syncing = false;
    for (items, self.entries.items) |it, e| {
        if (e.button) |b| c.gtk_check_button_set_active(b, @intFromBool(it.shown));
    }
}

fn onToggled(button: *c.GtkCheckButton, data: ?*anyopaque) callconv(.c) void {
    const self = cast(*Layers, data.?);
    if (self.syncing) return;
    const doc = self.doc orelse return;
    const index = @intFromPtr(c.g_object_get_data(cast(*c.GObject, button), INDEX_KEY)) -| 1;
    if (index >= self.entries.items.len) return;
    if (self.entries.items[index].kind == .radio and c.gtk_check_button_get_active(button) == 0) return;
    doc.toggleLayer(index) catch {};
    self.sync();
}
