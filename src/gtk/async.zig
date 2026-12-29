//! Background tasks and batched worker-to-main-thread channels built on `ui.spawn` (`std.Io.Group`)
//! so `App.zig` cancels and joins every running task on shutdown.

const std = @import("std");
const c = @import("c");
const ui = @import("ui.zig");

/// One-shot background task on `ui.spawn` with atomic cancel, main-thread completion,
/// and optional periodic progress polling on the main thread.
pub fn Task(comptime T: type) type {
    return struct {
        const Self = @This();

        pub const Callbacks = struct {
            work: *const fn (*T, *const std.atomic.Value(bool)) void,
            on_done: *const fn (*T) void,
            on_progress: ?*const fn (*T) void = null,
            progress_ms: c.guint = 100,
            /// Thread-safe cleanup for `T`; called once after `on_done` or on cancel.
            deinit: ?*const fn (std.mem.Allocator, *T) void = null,
        };

        allocator: std.mem.Allocator,
        io: std.Io,
        data: T,
        cb: Callbacks,
        cancel_flag: std.atomic.Value(bool) = .init(false),
        /// 2 refs while running (worker + main thread); last releaser frees `Self`.
        refs: std.atomic.Value(u8) = .init(2),
        mutex: std.Io.Mutex = .init,
        cond: std.Io.Condition = .init,
        done: bool = false,
        canceled: bool = false,
        waiter: bool = false,
        data_cleaned: bool = false,
        idle_id: c.guint = 0,
        timer_id: c.guint = 0,

        /// Takes ownership of `initial` on success.
        pub fn start(allocator: std.mem.Allocator, io: std.Io, initial: T, cb: Callbacks) !*Self {
            const self = try allocator.create(Self);
            errdefer allocator.destroy(self);
            self.* = .{
                .allocator = allocator,
                .io = io,
                .data = initial,
                .cb = cb,
            };
            try ui.spawn(io, worker, .{self});
            if (cb.on_progress != null) {
                self.timer_id = c.g_timeout_add(cb.progress_ms, &onTimer, self);
            }
            return self;
        }

        pub fn state(self: *Self) *T {
            return &self.data;
        }

        /// Non-blocking cancel from the main thread; suppresses `on_done` and lets the worker clean up if still running.
        pub fn cancel(self: *Self) void {
            self.cancel_flag.store(true, .release);
            self.stopTimer();
            self.mutex.lockUncancelable(self.io);
            self.canceled = true;
            const idle = self.idle_id;
            self.idle_id = 0;
            self.mutex.unlock(self.io);
            if (idle != 0) _ = c.g_source_remove(idle);
            self.release();
        }

        /// Blocking cancel from the main thread; guarantees `work` and `deinit` have finished before returning.
        pub fn cancelAndWait(self: *Self) void {
            self.cancel_flag.store(true, .release);
            self.stopTimer();
            self.mutex.lockUncancelable(self.io);
            self.canceled = true;
            self.waiter = true;
            while (!self.done) self.cond.waitUncancelable(self.io, &self.mutex);
            const idle = self.idle_id;
            self.idle_id = 0;
            self.mutex.unlock(self.io);
            if (idle != 0) _ = c.g_source_remove(idle);
            self.deinitData();
            self.release();
        }

        fn stopTimer(self: *Self) void {
            ui.removeSource(&self.timer_id);
        }

        fn deinitData(self: *Self) void {
            if (self.data_cleaned) return;
            self.data_cleaned = true;
            if (self.cb.deinit) |f| f(self.allocator, &self.data);
        }

        fn release(self: *Self) void {
            if (self.refs.fetchSub(1, .acq_rel) == 1) {
                self.deinitData();
                self.allocator.destroy(self);
            }
        }

        fn worker(self: *Self) void {
            self.cb.work(&self.data, &self.cancel_flag);
            self.mutex.lockUncancelable(self.io);
            self.done = true;
            if (self.waiter) {
                self.cond.signal(self.io);
            } else if (!self.canceled) {
                self.idle_id = c.g_idle_add_once(&onIdle, self);
            }
            self.mutex.unlock(self.io);
            self.release();
        }

        fn onTimer(ptr: ?*anyopaque) callconv(.c) c.gboolean {
            const self: *Self = @ptrCast(@alignCast(ptr orelse return 0));
            self.cb.on_progress.?(&self.data);
            return 1;
        }

        fn onIdle(ptr: ?*anyopaque) callconv(.c) void {
            const self: *Self = @ptrCast(@alignCast(ptr orelse return));
            self.stopTimer();
            self.mutex.lockUncancelable(self.io);
            self.idle_id = 0;
            const canceled = self.canceled;
            self.mutex.unlock(self.io);
            if (!canceled) {
                self.cb.on_done(&self.data);
                self.deinitData();
            }
            self.release();
        }
    };
}

/// Streaming worker-to-main-thread channel on `ui.spawn`, coalescing messages into idle batches.
pub fn BatchChannel(comptime Context: type, comptime Msg: type) type {
    return struct {
        const Self = @This();

        pub const Callbacks = struct {
            work: *const fn (*Context, *Self) void,
            /// Main-thread consumer; owns every `Msg` in `items`. Final call has `finished == true`.
            on_batch: *const fn (*Context, []Msg, bool) void,
            /// Frees an undrained message on OOM or cancel.
            free_msg: *const fn (std.mem.Allocator, Msg) void,
            deinit: ?*const fn (std.mem.Allocator, *Context) void = null,
        };

        allocator: std.mem.Allocator,
        io: std.Io,
        data: Context,
        cb: Callbacks,
        cancel_flag: std.atomic.Value(bool) = .init(false),
        refs: std.atomic.Value(u8) = .init(2),
        mutex: std.Io.Mutex = .init,
        cond: std.Io.Condition = .init,
        queue: std.ArrayList(Msg) = .empty,
        spare: std.ArrayList(Msg) = .empty,
        done: bool = false,
        canceled: bool = false,
        data_cleaned: bool = false,
        idle_id: c.guint = 0,

        /// Takes ownership of `initial` on success.
        pub fn start(allocator: std.mem.Allocator, io: std.Io, initial: Context, cb: Callbacks) !*Self {
            const self = try allocator.create(Self);
            errdefer allocator.destroy(self);
            self.* = .{
                .allocator = allocator,
                .io = io,
                .data = initial,
                .cb = cb,
            };
            try ui.spawn(io, worker, .{self});
            return self;
        }

        pub fn send(self: *Self, msg: Msg) void {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            if (self.canceled) {
                self.cb.free_msg(self.allocator, msg);
                return;
            }
            self.queue.append(self.allocator, msg) catch {
                self.cb.free_msg(self.allocator, msg);
                return;
            };
            if (self.idle_id == 0) {
                self.idle_id = c.g_idle_add_full(c.G_PRIORITY_DEFAULT_IDLE, &onDrain, self, null);
            }
        }

        pub fn isCanceled(self: *const Self) bool {
            return self.cancel_flag.load(.acquire);
        }

        /// Ask the worker to stop early while still delivering the final `finished == true` batch.
        pub fn requestCancel(self: *Self) void {
            self.cancel_flag.store(true, .release);
        }

        /// Stop the worker, wait for it to exit, discard queued messages, and free `Context`.
        pub fn cancelAndWait(self: *Self) void {
            self.cancel_flag.store(true, .release);
            self.mutex.lockUncancelable(self.io);
            self.canceled = true;
            while (!self.done) self.cond.waitUncancelable(self.io, &self.mutex);
            const idle = self.idle_id;
            self.idle_id = 0;
            var remaining = self.queue;
            self.queue = .empty;
            var spare = self.spare;
            self.spare = .empty;
            self.mutex.unlock(self.io);
            if (idle != 0) _ = c.g_source_remove(idle);
            for (remaining.items) |m| self.cb.free_msg(self.allocator, m);
            remaining.deinit(self.allocator);
            spare.deinit(self.allocator);
            self.deinitData();
            self.release();
        }

        fn deinitData(self: *Self) void {
            if (self.data_cleaned) return;
            self.data_cleaned = true;
            if (self.cb.deinit) |f| f(self.allocator, &self.data);
        }

        fn release(self: *Self) void {
            if (self.refs.fetchSub(1, .acq_rel) == 1) {
                for (self.queue.items) |m| self.cb.free_msg(self.allocator, m);
                self.queue.deinit(self.allocator);
                self.spare.deinit(self.allocator);
                self.deinitData();
                self.allocator.destroy(self);
            }
        }

        fn worker(self: *Self) void {
            self.cb.work(&self.data, self);
            self.mutex.lockUncancelable(self.io);
            self.done = true;
            if (self.canceled) {
                self.cond.signal(self.io);
            } else if (self.idle_id == 0) {
                self.idle_id = c.g_idle_add_full(c.G_PRIORITY_DEFAULT_IDLE, &onDrain, self, null);
            }
            self.mutex.unlock(self.io);
            self.release();
        }

        fn onDrain(ptr: ?*anyopaque) callconv(.c) c.gboolean {
            const self: *Self = @ptrCast(@alignCast(ptr orelse return c.G_SOURCE_REMOVE));
            self.mutex.lockUncancelable(self.io);
            self.idle_id = 0;
            var batch = self.queue;
            self.queue = self.spare;
            self.spare = .empty;
            const finished = self.done;
            const canceled = self.canceled;
            self.mutex.unlock(self.io);
            const allocator = self.allocator;
            if (canceled) {
                for (batch.items) |m| self.cb.free_msg(allocator, m);
                batch.deinit(allocator);
                return c.G_SOURCE_REMOVE;
            }
            self.cb.on_batch(&self.data, batch.items, finished);
            if (finished) {
                batch.deinit(allocator);
                self.deinitData();
                self.release();
                return c.G_SOURCE_REMOVE;
            }
            batch.clearRetainingCapacity();
            self.mutex.lockUncancelable(self.io);
            if (!self.canceled and self.spare.capacity < batch.capacity) {
                std.mem.swap(std.ArrayList(Msg), &self.spare, &batch);
            }
            self.mutex.unlock(self.io);
            batch.deinit(allocator);
            return c.G_SOURCE_REMOVE;
        }
    };
}
