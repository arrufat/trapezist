//! Shared C API types, status mapping, arena block packing, and argument validation helpers.

const std = @import("std");
const core = @import("core");

pub const Document = core.Document;
pub const mupdf = core.mupdf;
pub const Rect = Document.SelectionRect;
pub const Point = core.geometry.PointPt;
pub const allocator = std.heap.c_allocator;

/// C callers manage their own threads; `global_single_threaded` provides thread-safe
/// `Io.Mutex`, `Io.Condition`, file I/O, clocks, and `random` without installing process-wide
/// signal handlers or spawning a hidden thread pool inside a host runtime (Android/iOS/WASI).
pub fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

pub const Status = enum(c_int) {
    ok = 0,
    needs_password = 1,
    open_failed = 2,
    out_of_memory = 3,
    out_of_range = 4,
    render_failed = 5,
    save_failed = 6,
    invalid_argument = 7,
    edit_failed = 8,
    read_failed = 9,
    not_pdf = 10,
};

pub const StatusError = error{ OutOfRange, InvalidArgument, OutOfMemory };

pub fn status(e: StatusError) Status {
    return switch (e) {
        error.OutOfRange => .out_of_range,
        error.InvalidArgument => .invalid_argument,
        error.OutOfMemory => .out_of_memory,
    };
}

pub fn failed(e: anyerror, otherwise: Status) Status {
    return switch (e) {
        error.NotPdf => .not_pdf,
        error.OutOfMemory => .out_of_memory,
        else => otherwise,
    };
}

pub fn editFailed(e: anyerror) Status {
    return failed(e, .edit_failed);
}

pub const OpenOptions = extern struct {
    password: ?[*:0]const u8 = null,
    em: f32 = 0,
    publisher_styles: bool = true,
    book_font: i32 = 0,
    max_store: usize = 0,
};

pub const Changed = extern struct {
    kind: i32,
    page: i32,
};

pub fn changed(c: Document.Changed) Changed {
    return switch (c) {
        .page => |p| .{ .kind = 0, .page = @intCast(p) },
        .any, .attachments => .{ .kind = 1, .page = -1 },
        // Labels map to .pages so frontends reread page labels alongside page metadata
        .pages, .labels => .{ .kind = 2, .page = -1 },
        .outline => .{ .kind = 3, .page = -1 },
    };
}

pub const Source = extern struct {
    path: ?[*:0]const u8 = null,
    data: ?[*]const u8 = null,
    len: usize = 0,
    password: ?[*:0]const u8 = null,

    pub fn files(src: ?*const Source) ?Document.Files.Source {
        const s = src orelse return null;
        const from: Document.Files.Source.From = if (s.path) |p|
            .{ .path = std.mem.span(p) }
        else if (s.data) |d|
            (if (s.len > 0) .{ .bytes = d[0..s.len] } else return null)
        else
            return null;
        return .{ .from = from, .password = optSpan(s.password) };
    }
};

pub const Dest = extern struct {
    data: ?[*]u8 = null,
    len: usize = 0,
    path: ?[*:0]const u8 = null,

    pub fn begin(dst: *Dest, bytes: *[]u8) Document.Files.Dest {
        dst.data = null;
        dst.len = 0;
        return if (dst.path) |p| .{ .path = std.mem.span(p) } else .{ .bytes = bytes };
    }

    pub fn finish(dst: *Dest, bytes: []u8) void {
        if (dst.path == null) setBytesOut(bytes, &dst.data, &dst.len);
    }
};

pub const Task = struct {
    stop: std.atomic.Value(bool) = .init(false),
    done: std.atomic.Value(usize) = .init(0),
    total: std.atomic.Value(usize) = .init(0),
};

/// Single malloc block for `tpz_free`: an array of `T`, followed by aligned sub-arrays,
/// followed by NUL-terminated strings.
fn Block(comptime T: type) type {
    return struct {
        items: []T,
        rest: []u8,

        fn alloc(n: usize, extra_bytes: usize) ?@This() {
            comptime std.debug.assert(@alignOf(T) <= @alignOf(std.c.max_align_t));
            const head = std.math.mul(usize, n, @sizeOf(T)) catch return null;
            const total = std.math.add(usize, head, extra_bytes) catch return null;
            const raw: [*]u8 = @ptrCast(std.c.malloc(@max(total, 1)) orelse return null);
            return .{
                .items = @as([*]T, @ptrCast(@alignCast(raw)))[0..n],
                .rest = raw[head..total],
            };
        }

        /// Take `n` elements of `U` before calling `string`, keeping alignment intact.
        pub fn take(self: *@This(), comptime U: type, n: usize) []U {
            comptime std.debug.assert(@sizeOf(T) % @alignOf(U) == 0);
            std.debug.assert(std.mem.isAligned(@intFromPtr(self.rest.ptr), @alignOf(U)));
            const bytes = self.rest[0 .. n * @sizeOf(U)];
            self.rest = self.rest[bytes.len..];
            return @as([*]U, @ptrCast(@alignCast(bytes.ptr)))[0..n];
        }

        pub fn string(self: *@This(), s: []const u8) [*:0]const u8 {
            const dst = self.rest[0 .. s.len + 1];
            @memcpy(dst[0..s.len], s);
            dst[s.len] = 0;
            self.rest = self.rest[s.len + 1 ..];
            return dst[0..s.len :0];
        }

        pub fn optString(self: *@This(), s: ?[]const u8) ?[*:0]const u8 {
            return if (s) |t| self.string(t) else null;
        }
    };
}

/// Two-pass sizing helper for packing variable sub-arrays and strings into a `Block(T)`.
pub fn BlockBuilder(comptime T: type) type {
    return struct {
        extra: usize = 0,
        overflow: bool = false,

        fn addBytes(self: *@This(), bytes: usize) void {
            self.extra = std.math.add(usize, self.extra, bytes) catch {
                self.overflow = true;
                return;
            };
        }

        pub fn addArray(self: *@This(), comptime U: type, n: usize) void {
            comptime std.debug.assert(@sizeOf(T) % @alignOf(U) == 0);
            const bytes = std.math.mul(usize, n, @sizeOf(U)) catch {
                self.overflow = true;
                return;
            };
            self.addBytes(bytes);
        }

        pub fn addStr(self: *@This(), s: []const u8) void {
            const bytes = std.math.add(usize, s.len, 1) catch {
                self.overflow = true;
                return;
            };
            self.addBytes(bytes);
        }

        pub fn addOptStr(self: *@This(), s: ?[]const u8) void {
            if (s) |t| self.addStr(t);
        }

        pub fn build(self: @This(), n: usize) ?Block(T) {
            if (self.overflow) return null;
            return Block(T).alloc(n, self.extra);
        }
    };
}

/// Hands a `c_allocator` byte slice to C callers, turning empty slices into NULL so
/// `tpz_free(*out)` never frees a Zig empty-slice sentinel pointer.
pub fn setBytesOut(bytes: []u8, out: *?[*]u8, len: *usize) void {
    if (bytes.len == 0) {
        allocator.free(bytes);
        out.* = null;
        len.* = 0;
    } else {
        out.* = bytes.ptr;
        len.* = bytes.len;
    }
}

pub fn dupeCString(s: []const u8) ?[*:0]u8 {
    const dup = allocator.dupeSentinel(u8, s, 0) catch return null;
    return dup.ptr;
}

pub fn errBuf(err: ?[*]u8, err_len: usize) []u8 {
    const b = (err orelse return &.{})[0..err_len];
    if (b.len > 0) b[0] = 0;
    return b;
}

pub fn setErr(err: []u8, msg: []const u8) void {
    if (err.len > 0) Document.copyZ(err, msg);
}

pub fn caughtFailed(ctx: *mupdf.Ctx, err: []u8, st: Status) Status {
    setErr(err, mupdf.caughtMessage(ctx));
    return st;
}

pub fn optSpan(s: ?[*:0]const u8) ?[:0]const u8 {
    return if (s) |p| std.mem.span(p) else null;
}

pub fn pageIndex(doc: *const Document, page: i32) ?usize {
    if (page < 0 or page >= doc.pageCount()) return null;
    return @intCast(page);
}

pub fn rectList(rects: ?[*]const Rect, count: i32) ?[]const Rect {
    const r = rects orelse return null;
    if (count <= 0) return null;
    return r[0..@intCast(count)];
}

pub fn pageList(doc: *Document, pages: ?[*]const i32, count: i32) StatusError![]usize {
    if (count <= 0) return error.InvalidArgument;
    const given = (pages orelse return error.InvalidArgument)[0..@intCast(count)];
    var seen = try std.DynamicBitSetUnmanaged.initEmpty(allocator, doc.pageCount());
    defer seen.deinit(allocator);
    const list = try allocator.alloc(usize, given.len);
    errdefer allocator.free(list);
    for (given, list) |page, *to| {
        const i = pageIndex(doc, page) orelse return error.OutOfRange;
        if (seen.isSet(i)) return error.InvalidArgument;
        seen.set(i);
        to.* = i;
    }
    return list;
}

pub fn pageIndices(pages: ?[*]const i32, count: i32) StatusError![]usize {
    if (count <= 0) return error.InvalidArgument;
    const given = (pages orelse return error.InvalidArgument)[0..@intCast(count)];
    const list = try allocator.alloc(usize, given.len);
    errdefer allocator.free(list);
    for (given, list) |p, *to| {
        if (p < 0) return error.OutOfRange;
        to.* = @intCast(p);
    }
    return list;
}

pub fn allOrGivenPages(doc: *Document, pages: ?[*]const i32, count: i32) StatusError![]usize {
    if (pages == null and count == 0) {
        const list = try allocator.alloc(usize, doc.pageCount());
        for (list, 0..) |*p, idx| p.* = idx;
        return list;
    }
    return pageList(doc, pages, count);
}

pub fn freeTextFont(font: i32) ?Document.FreeTextFont {
    return std.enums.fromInt(Document.FreeTextFont, font);
}

pub fn validFontSize(size: f32) bool {
    return size >= 1 and size <= 300;
}

pub fn sameTag(comptime E: type, v: anytype) E {
    return switch (v) {
        inline else => |t| @field(E, @tagName(t)),
    };
}
