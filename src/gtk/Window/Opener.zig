//! A document opened on a thread of its own, as a book may take long to lay out, and handed
//! over on the main thread
const Opener = @This();

const std = @import("std");
const c = @import("c");

const Document = @import("core").Document;
const Session = @import("Session.zig");

const log = std.log.scoped(.opener);

/// Takes the document, null if it couldn't be opened; the opener is freed after
pub const OnOpened = *const fn (userdata: ?*anyopaque, path: [:0]const u8, doc: ?*Document) void;

allocator: std.mem.Allocator,
io: std.Io,
/// Owned
path: [:0]u8,
store: usize,
on_opened: OnOpened,
userdata: ?*anyopaque,
future: std.Io.Future(void) = undefined,
/// Set on the thread
doc: ?*Document = null,
/// The idle that hands `doc` over, set once the thread queued it
idle: std.atomic.Value(c_uint) = .init(0),

/// Open `path`, laid out as the reader does, MuPDF keeping up to `store` bytes for it
pub fn start(allocator: std.mem.Allocator, io: std.Io, path: []const u8, store: usize, on_opened: OnOpened, userdata: ?*anyopaque) !*Opener {
    const op = try allocator.create(Opener);
    errdefer allocator.destroy(op);
    op.* = .{
        .allocator = allocator,
        .io = io,
        .path = try allocator.dupeSentinel(u8, path, 0),
        .store = store,
        .on_opened = on_opened,
        .userdata = userdata,
    };
    errdefer allocator.free(op.path);
    op.future = try io.concurrent(run, .{op});
    return op;
}

/// Wait for the task, and close the document without telling
pub fn cancel(op: *Opener) void {
    op.future.cancel(op.io);
    const idle = op.idle.load(.acquire);
    if (idle != 0) _ = c.g_source_remove(idle);
    op.deinit();
}

fn run(op: *Opener) void {
    var err_buf: [256]u8 = @splat(0);
    op.doc = Document.openWithLayout(op.allocator, op.io, op.path, null, Session.bookLayout(), op.store, &err_buf) catch |err| blk: {
        log.info("can't open {s}: {s}", .{ op.path, @errorName(err) });
        break :blk null;
    };
    op.idle.store(c.g_idle_add_once(&onOpened, op), .release);
}

fn onOpened(userdata: ?*anyopaque) callconv(.c) void {
    const op: *Opener = @ptrCast(@alignCast(userdata orelse return));
    op.future.await(op.io);
    defer op.deinit();
    const doc = op.doc;
    op.doc = null;
    op.on_opened(op.userdata, op.path, doc);
}

fn deinit(op: *Opener) void {
    if (op.doc) |d| d.deinit();
    op.allocator.free(op.path);
    op.allocator.destroy(op);
}
