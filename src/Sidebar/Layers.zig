//! The sidebar's Layers tab: a PDF's optional content as its layer list shows it, each
//! layer shown or hidden by its check box. Only documents with layers have the tab, and
//! showing or hiding one changes how the pages are drawn, not the PDF.
const Layers = @This();

const std = @import("std");
const c = @import("c");
const Document = @import("../Document.zig");
const ui = @import("../ui.zig");
const cast = ui.cast;

const INDEX_KEY = "tpz-layer-index";
/// Each level of the list, indented
const INDENT = 18;

allocator: std.mem.Allocator,
page: *c.GtkStackPage,
list: *c.GtkListBox,
/// One for each entry of the list, in its order; no button for a heading
entries: std.ArrayList(Entry) = .empty,
doc: ?*Document = null,
/// Set while the check boxes are set from the document, which isn't a click
syncing: bool = false,
/// After a layer was shown or hidden, to draw the pages again
on_change: ?*const fn (userdata: ?*anyopaque) void = null,
userdata: ?*anyopaque = null,

const Entry = struct {
    button: ?*c.GtkCheckButton,
    kind: Document.Layer.Kind,
};

/// The tab, in `stack`, hidden until a document with layers is shown
pub fn create(allocator: std.mem.Allocator, stack: *c.GtkStack) Layers {
    const list: *c.GtkListBox = cast(*c.GtkListBox, c.gtk_list_box_new());
    c.gtk_widget_add_css_class(cast(*c.GtkWidget, list), "navigation-sidebar");
    c.gtk_list_box_set_selection_mode(list, c.GTK_SELECTION_NONE);
    const scrolled: *c.GtkScrolledWindow = cast(*c.GtkScrolledWindow, c.gtk_scrolled_window_new());
    c.gtk_scrolled_window_set_policy(scrolled, c.GTK_POLICY_NEVER, c.GTK_POLICY_AUTOMATIC);
    c.gtk_scrolled_window_set_child(scrolled, cast(*c.GtkWidget, list));
    const page = c.gtk_stack_add_titled(stack, cast(*c.GtkWidget, scrolled), "layers", "Layers").?;
    c.gtk_stack_page_set_icon_name(page, "layers-symbolic");
    c.gtk_stack_page_set_visible(page, 0);
    return .{ .allocator = allocator, .page = page, .list = list };
}

pub fn deinit(self: *Layers) void {
    self.entries.deinit(self.allocator);
}

/// List the layers of `doc`, showing the tab if it has any; null lists none
pub fn load(self: *Layers, doc: ?*Document) void {
    self.doc = doc;
    self.entries.clearRetainingCapacity();
    c.gtk_list_box_remove_all(self.list);
    const items: []Document.Layer = if (doc) |d| d.layers(self.allocator) catch &.{} else &.{};
    defer if (items.len > 0) Document.freeLayers(self.allocator, items);
    self.entries.ensureTotalCapacity(self.allocator, items.len) catch return c.gtk_stack_page_set_visible(self.page, 0);

    self.syncing = true;
    defer self.syncing = false;
    // The radios one after another at a depth are one group, as GTK draws radios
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
        // Nothing to do on the row itself: its check box takes the clicks
        const row = c.gtk_widget_get_parent(widget);
        c.gtk_list_box_row_set_activatable(cast(*c.GtkListBoxRow, row), 0);
        self.entries.appendAssumeCapacity(.{
            .button = if (it.kind == .label) null else cast(*c.GtkCheckButton, widget),
            .kind = it.kind,
        });
    }
    c.gtk_stack_page_set_visible(self.page, @intFromBool(items.len > 0));
}

/// Set the check boxes from the document, as a change to one can change others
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
    // A radio turned off is one another in its group was picked over
    if (self.entries.items[index].kind == .radio and c.gtk_check_button_get_active(button) == 0) return;
    doc.toggleLayer(index) catch {};
    self.sync();
    if (self.on_change) |f| f(self.userdata);
}
