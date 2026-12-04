//! The saved signatures, for the page's menu as Papers has them: clicking one puts it
//! where the menu was opened and closes the menu.
const std = @import("std");
const c = @import("c");
const ui = @import("../ui.zig");
const signatures = @import("../signatures.zig");
const Annotator = @import("../Annotator.zig");

const PATH_KEY = "tpz-signature-path";

/// A button for each signature, newest first; null if there are none
pub fn create(allocator: std.mem.Allocator, annotator: *Annotator) ?*c.GtkWidget {
    const paths = signatures.list(allocator);
    defer signatures.freeList(allocator, paths);
    if (paths.len == 0) return null;
    const box = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 2);
    for (paths) |path| {
        const btn = c.gtk_button_new();
        c.gtk_button_set_child(ui.cast(*c.GtkButton, btn), signatures.thumbnail(path, 180, 56));
        c.gtk_widget_add_css_class(btn, "flat");
        c.g_object_set_data_full(ui.cast(*c.GObject, btn), PATH_KEY, c.g_strdup(path.ptr), &c.g_free);
        ui.connect(btn, "clicked", &onClicked, annotator);
        c.gtk_box_append(ui.cast(*c.GtkBox, box), btn);
    }
    return box;
}

fn onClicked(btn: *c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    const annotator = ui.cast(*Annotator, data.?);
    const ptr: [*:0]const u8 = @ptrCast(c.g_object_get_data(ui.cast(*c.GObject, btn), PATH_KEY) orelse return);
    if (c.gtk_widget_get_ancestor(ui.cast(*c.GtkWidget, btn), c.gtk_popover_get_type())) |popover| {
        c.gtk_popover_popdown(ui.cast(*c.GtkPopover, popover));
    }
    annotator.addSignatureAtContext(std.mem.span(ptr));
}
