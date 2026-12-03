const c = @import("c");
const PageCache = @import("cache.zig").PageCache;
const ScrollPos = @import("layout.zig").ScrollPos;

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

/// Current scroll offset of a TpzCanvas.
pub fn getScroll(canvas: *c.GtkWidget) ScrollPos {
    var pos: ScrollPos = .{ .x = 0.0, .y = 0.0 };
    c.tpz_canvas_get_scroll(canvas, &pos.x, &pos.y);
    return pos;
}

pub fn textureRelease(tex: *anyopaque) void {
    c.tpz_texture_unref(tex);
}

pub const TextureCache = PageCache(*anyopaque, textureRelease);
