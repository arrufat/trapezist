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

/// Tracks download progress across a worker thread and UI polling thread, in bytes; usize
/// so 32-bit builds (wasm) have atomics for it, answers being capped far below 4 GiB
pub const Progress = struct {
    received: std.atomic.Value(usize) = .init(0),
    total: std.atomic.Value(usize) = .init(0),
};

/// Collects a response, failing once it passes `limit`
const CappedWriter = struct {
    allocator: Allocator,
    list: std.ArrayList(u8) = .empty,
    limit: usize,
    progress: ?*Progress = null,
    interface: std.Io.Writer,

    fn init(allocator: Allocator, limit: usize, buf: []u8, progress: ?*Progress) CappedWriter {
        return .{
            .allocator = allocator,
            .limit = limit,
            .progress = progress,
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
        if (self.progress) |p| p.received.store(self.list.items.len, .release);
        return written;
    }
};

pub fn fetch(io: std.Io, allocator: Allocator, url: []const u8, post: ?Post) anyerror![]u8 {
    return fetchToLimit(io, allocator, url, post, max_bytes);
}

pub fn fetchToLimit(io: std.Io, allocator: Allocator, url: []const u8, post: ?Post, limit: usize) anyerror![]u8 {
    return fetchToLimitWithProgress(io, allocator, url, post, limit, null);
}

pub fn fetchToLimitWithProgress(io: std.Io, allocator: Allocator, url: []const u8, post: ?Post, limit: usize, progress: ?*Progress) anyerror![]u8 {
    var client: std.http.Client = .{ .allocator = allocator, .io = io };
    defer client.deinit();
    var buf: [16 * 1024]u8 = undefined;
    var out: CappedWriter = .init(allocator, limit, &buf, progress);
    defer out.deinit();

    // Fast path for non-progress or POST requests
    if (progress == null or post != null) {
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

    const uri = try std.Uri.parse(url);
    var req = try client.request(.GET, uri, .{
        .headers = .{ .user_agent = .{ .override = user_agent } },
    });
    defer req.deinit();
    try req.sendBodiless();
    var redirect_buf: [8 * 1024]u8 = undefined;
    var response = try req.receiveHead(&redirect_buf);
    if (response.head.status != .ok) return error.HttpFailed;
    if (response.head.content_length) |len| progress.?.total.store(std.math.cast(usize, len) orelse std.math.maxInt(usize), .release);

    var transfer_buf: [16 * 1024]u8 = undefined;
    const reader = response.reader(&transfer_buf);
    _ = try reader.streamRemaining(&out.interface);
    try out.interface.flush();
    progress.?.received.store(out.list.items.len, .release);
    return out.list.toOwnedSlice(allocator);
}
