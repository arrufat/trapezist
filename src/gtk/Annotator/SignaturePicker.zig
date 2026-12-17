//! Saved signatures for the page's context menu; clicking one places it where the menu opened
const std = @import("std");
const c = @import("c");
const ui = @import("../ui.zig");
const signatures = @import("../signatures.zig");
const Annotator = @import("../Annotator.zig");

/// Newest first; null if there are none
pub fn create(allocator: std.mem.Allocator, annotator: *Annotator) ?*c.GtkWidget {
    const paths = signatures.list(allocator, annotator.window().io);
    defer signatures.freeList(allocator, paths);
    if (paths.len == 0) return null;
    return signatures.pickerButtons(paths, &onClicked, annotator);
}

fn onClicked(btn: *c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    const annotator = ui.cast(*Annotator, data.?);
    annotator.addSignatureAtContext(signatures.pickedPath(btn) orelse return);
}
