//! Asking web servers, for signing (timestamps, issuers' revocation lists) and for
//! documents' details (Crossref, arXiv)

const std = @import("std");
const Allocator = std.mem.Allocator;

/// As servers see Trapezist
pub const user_agent = "Trapezist";

pub const Post = struct { body: []const u8, content_type: []const u8 };

/// GET `url`, or POST `post` to it, giving the 200 answer's body
pub const Fetch = *const fn (io: std.Io, allocator: Allocator, url: []const u8, post: ?Post) anyerror![]u8;

/// The most a server's answer may be: a timestamp token, an issuer's list or a paper's
/// details are far smaller
pub const max_bytes: usize = 16 * 1024 * 1024;

/// Collects a response, failing once it passes `limit`
const CappedWriter = struct {
    allocator: Allocator,
    list: std.ArrayList(u8) = .empty,
    limit: usize,
    interface: std.Io.Writer,

    fn init(allocator: Allocator, limit: usize, buf: []u8) CappedWriter {
        return .{
            .allocator = allocator,
            .limit = limit,
            .interface = .{ .vtable = &.{ .drain = drain }, .buffer = buf },
        };
    }

    fn deinit(self: *CappedWriter) void {
        self.list.deinit(self.allocator);
    }

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *CappedWriter = @fieldParentPtr("interface", w);
        var total = w.end;
        for (data[0 .. data.len - 1]) |s| total +|= s.len;
        total +|= data[data.len - 1].len *| splat;
        if (self.list.items.len +| total > self.limit) return error.WriteFailed;
        self.list.ensureUnusedCapacity(self.allocator, total) catch return error.WriteFailed;
        self.list.appendSliceAssumeCapacity(w.buffered());
        w.end = 0;
        var written: usize = 0;
        for (data[0 .. data.len - 1]) |s| {
            self.list.appendSliceAssumeCapacity(s);
            written += s.len;
        }
        const last = data[data.len - 1];
        for (0..splat) |_| {
            self.list.appendSliceAssumeCapacity(last);
            written += last.len;
        }
        return written;
    }
};

pub fn fetch(io: std.Io, allocator: Allocator, url: []const u8, post: ?Post) anyerror![]u8 {
    return fetchToLimit(io, allocator, url, post, max_bytes);
}

pub fn fetchToLimit(io: std.Io, allocator: Allocator, url: []const u8, post: ?Post, limit: usize) anyerror![]u8 {
    var client: std.http.Client = .{ .allocator = allocator, .io = io };
    defer client.deinit();
    var buf: [4096]u8 = undefined;
    var out: CappedWriter = .init(allocator, limit, &buf);
    defer out.deinit();
    const headers = [_]std.http.Header{.{ .name = "Content-Type", .value = if (post) |p| p.content_type else "" }};
    const result = try client.fetch(.{
        .location = .{ .url = url },
        .method = if (post != null) .POST else .GET,
        .payload = if (post) |p| p.body else null,
        .extra_headers = if (post != null) &headers else &.{},
        // Who asks, and nothing of the user
        .headers = .{ .user_agent = .{ .override = user_agent } },
        .response_writer = &out.interface,
    });
    if (result.status != .ok) return error.HttpFailed;
    try out.interface.flush();
    return out.list.toOwnedSlice(allocator);
}
