const std = @import("std");
const c = @import("c");
const draw = @import("draw.zig");
const PageCache = @import("cache.zig").PageCache;

pub fn cast(comptime T: type, ptr: anytype) T {
    return @ptrCast(@alignCast(ptr));
}

pub fn connect(obj: anytype, signal: [*:0]const u8, cb: anytype, data: ?*anyopaque) void {
    _ = c.g_signal_connect_data(
        @ptrCast(@alignCast(obj)),
        signal,
        @ptrCast(@alignCast(cb)),
        data,
        null,
        0,
    );
}

pub const TextureCache = PageCache(draw.Texture, draw.unref);

/// Enable or disable the simple action `name` of `map`
pub fn setActionEnabled(map: *c.GActionMap, name: [*:0]const u8, enabled: bool) void {
    const act = c.g_action_map_lookup_action(map, name) orelse return;
    c.g_simple_action_set_enabled(cast(*c.GSimpleAction, act), @intFromBool(enabled));
}

fn rotateCursorTexture(
    _: ?*c.GdkCursor,
    cursor_size: c_int,
    scale: f64,
    width: ?*c_int,
    height: ?*c_int,
    hotspot_x: ?*c_int,
    hotspot_y: ?*c_int,
    _: ?*anyopaque,
) callconv(.c) ?*c.GdkTexture {
    // Drawn at 24px, like Adwaita's cursors; pick the copy for the device scale
    const px = @as(f64, @floatFromInt(cursor_size)) * scale;
    const res = if (px > 54.0)
        "/io/arrufat/trapezist/cursors/rotate-72.png"
    else if (px > 30.0)
        "/io/arrufat/trapezist/cursors/rotate-48.png"
    else
        "/io/arrufat/trapezist/cursors/rotate-24.png";
    width.?.* = cursor_size;
    height.?.* = cursor_size;
    hotspot_x.?.* = @divTrunc(cursor_size, 2);
    hotspot_y.?.* = @divTrunc(cursor_size, 2);
    return c.gdk_texture_new_from_resource(res);
}

var rotate_cursor: ?*c.GdkCursor = null;

/// Any CSS or cursor-theme name, "tpz-rotate" for our rotation cursor, or null for the default.
pub fn setCursor(widget: *c.GtkWidget, name: ?[*:0]const u8) void {
    const n = name orelse return c.gtk_widget_set_cursor(widget, null);
    if (std.mem.orderZ(u8, n, "tpz-rotate") == .eq) {
        if (rotate_cursor == null) {
            const fallback = c.gdk_cursor_new_from_name("grab", null);
            defer c.g_object_unref(fallback);
            rotate_cursor = c.gdk_cursor_new_from_callback(&rotateCursorTexture, null, null, fallback);
        }
        c.gtk_widget_set_cursor(widget, rotate_cursor);
    } else if (n[0] != 0) {
        c.gtk_widget_set_cursor_from_name(widget, n);
    } else {
        c.gtk_widget_set_cursor(widget, null);
    }
}

pub fn launchUri(window: ?*c.GtkWindow, uri: [*:0]const u8) void {
    const launcher = c.gtk_uri_launcher_new(uri);
    defer c.g_object_unref(launcher);
    c.gtk_uri_launcher_launch(launcher, window, null, null, null);
}

pub fn setClipboardText(widget: *c.GtkWidget, text: [*:0]const u8) void {
    c.gdk_clipboard_set_text(c.gtk_widget_get_clipboard(widget), text);
}
