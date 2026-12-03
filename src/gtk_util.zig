const c = @import("c");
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

pub fn textureRelease(tex: *anyopaque) void {
    c.tpz_texture_unref(tex);
}

pub const TextureCache = PageCache(*anyopaque, textureRelease);
