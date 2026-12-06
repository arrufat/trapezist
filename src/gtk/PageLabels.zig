//! Page labels under thumbnails, laid out once instead of every frame
const PageLabels = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const c = @import("c");

const Document = @import("core").Document;
const ui = @import("ui.zig");

pub const Label = struct { layout: *c.PangoLayout, w: f32, h: f32 };

allocator: Allocator,
widget: *c.GtkWidget,
/// By page, laid out lazily
layouts: std.ArrayList(?*c.PangoLayout) = .empty,
/// Pango context serial at layout time; font or scale changes bump it
serial: c.guint = 0,

pub fn init(allocator: Allocator, widget: *c.GtkWidget) PageLabels {
    return .{ .allocator = allocator, .widget = widget };
}

pub fn deinit(self: *PageLabels) void {
    self.clear();
    self.layouts.deinit(self.allocator);
}

pub fn clear(self: *PageLabels) void {
    for (self.layouts.items) |l| if (l) |layout| c.g_object_unref(layout);
    self.layouts.clearRetainingCapacity();
}

pub fn get(self: *PageLabels, doc: ?*Document, page: usize) ?Label {
    const serial = c.pango_context_get_serial(c.gtk_widget_get_pango_context(self.widget));
    if (serial != self.serial) {
        self.clear();
        self.serial = serial;
    }
    const n = self.layouts.items.len;
    if (page >= n) self.layouts.appendNTimes(self.allocator, null, page + 1 - n) catch return null;
    const layout = self.layouts.items[page] orelse blk: {
        var buf: [24]u8 = undefined;
        const l = c.gtk_widget_create_pango_layout(self.widget, ui.pageLabel(doc, page, &buf).ptr) orelse return null;
        self.layouts.items[page] = l;
        break :blk l;
    };
    var w: c_int = 0;
    var h: c_int = 0;
    c.pango_layout_get_pixel_size(layout, &w, &h);
    return .{ .layout = layout, .w = @floatFromInt(w), .h = @floatFromInt(h) };
}
