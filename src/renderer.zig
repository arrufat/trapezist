const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const c = @import("c");
const Document = @import("document.zig").Document;
const RenderedPixmap = @import("document.zig").RenderedPixmap;

/// Which consumer a render belongs to: the main page view or the sidebar thumbnails.
pub const Target = enum { view, thumb };

/// Identity of a render; also the dedupe key for queued / in-flight jobs.
pub const JobKey = struct {
    target: Target = .view,
    page_index: usize,
    scale_key: u32,
    rotation_deg: i32 = 0,
    recolor_dark: bool = false,
    is_tile: bool = false,
    tile_x: u16 = 0,
    tile_y: u16 = 0,
};

pub const Clip = @import("document.zig").Clip;

const RenderJob = struct {
    key: JobKey,
    effective_scale: f32,
    generation: u64,
    priority: u32, // lower = higher priority (distance from viewport center)
    clip: ?Clip,
};

pub const CompletedRender = struct {
    key: JobKey,
    pixmap: RenderedPixmap,
};

pub const NotifyFn = *const fn (userdata: ?*anyopaque) callconv(.c) void;

/// Multi-threaded background PDF page rasterizer.
/// Owns a pool of worker threads, each with its own cloned MuPDF fz_context.
pub const Renderer = struct {
    allocator: Allocator,
    io: Io,
    doc: *Document,
    notify_fn: NotifyFn,
    notify_userdata: ?*anyopaque,

    mutex: Io.Mutex = .init,
    cond: Io.Condition = .init,
    pending: std.ArrayList(RenderJob) = .empty,
    in_flight: std.ArrayList(JobKey) = .empty,
    completed: std.ArrayList(CompletedRender) = .empty,

    generation: std.atomic.Value(u64) = .init(1),
    idle_scheduled: std.atomic.Value(bool) = .init(false),
    stopping: bool = false,

    threads: []std.Thread = &.{},

    pub fn init(
        allocator: Allocator,
        io: Io,
        doc: *Document,
        notify_fn: NotifyFn,
        notify_userdata: ?*anyopaque,
    ) !*Renderer {
        const self = try allocator.create(Renderer);
        errdefer allocator.destroy(self);

        self.* = .{
            .allocator = allocator,
            .io = io,
            .doc = doc,
            .notify_fn = notify_fn,
            .notify_userdata = notify_userdata,
        };

        const cpu_count = std.Thread.getCpuCount() catch 4;
        const worker_count = std.math.clamp(cpu_count / 2, 2, 4);
        self.threads = try allocator.alloc(std.Thread, worker_count);
        errdefer allocator.free(self.threads);

        var spawned: usize = 0;
        errdefer {
            self.mutex.lockUncancelable(self.io);
            self.stopping = true;
            self.cond.broadcast(self.io);
            self.mutex.unlock(self.io);
            for (self.threads[0..spawned]) |t| t.join();
        }

        for (self.threads) |*slot| {
            slot.* = try std.Thread.spawn(.{}, workerMain, .{self});
            spawned += 1;
        }

        return self;
    }

    pub fn deinit(self: *Renderer) void {
        self.mutex.lockUncancelable(self.io);
        self.stopping = true;
        self.pending.clearRetainingCapacity();
        self.cond.broadcast(self.io);
        self.mutex.unlock(self.io);

        for (self.threads) |t| t.join();
        self.allocator.free(self.threads);

        for (self.completed.items) |item| {
            item.pixmap.deinit();
        }
        self.pending.deinit(self.allocator);
        self.in_flight.deinit(self.allocator);
        self.completed.deinit(self.allocator);
        self.allocator.destroy(self);
    }

    /// Drop all queued work (e.g. on zoom change); in-flight jobs still complete.
    pub fn bumpGeneration(self: *Renderer) void {
        _ = self.generation.fetchAdd(1, .acq_rel);
        self.mutex.lockUncancelable(self.io);
        self.pending.clearRetainingCapacity();
        self.mutex.unlock(self.io);
    }

    /// Enqueue a render (a tile when `clip` is set) if it is not already queued or in-flight.
    pub fn enqueue(self: *Renderer, key: JobKey, effective_scale: f32, priority: u32, clip: ?Clip) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        if (self.stopping) return;

        const generation = self.generation.load(.acquire);
        for (self.in_flight.items) |k| {
            if (std.meta.eql(k, key)) return;
        }
        for (self.pending.items) |*job| {
            if (std.meta.eql(job.key, key)) {
                job.priority = @min(job.priority, priority);
                job.generation = generation;
                return;
            }
        }

        self.pending.append(self.allocator, .{
            .key = key,
            .effective_scale = effective_scale,
            .generation = generation,
            .priority = priority,
            .clip = clip,
        }) catch return;
        self.cond.signal(self.io);
    }

    /// Drain all completed renders on the GTK main thread.
    pub fn drainCompleted(self: *Renderer, out: *std.ArrayList(CompletedRender)) void {
        self.idle_scheduled.store(false, .release);

        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        if (self.completed.items.len == 0) return;
        out.appendSlice(self.allocator, self.completed.items) catch {
            for (self.completed.items) |item| item.pixmap.deinit();
        };
        self.completed.clearRetainingCapacity();
    }

    fn popBestJob(self: *Renderer) ?RenderJob {
        const cur_gen = self.generation.load(.acquire);

        // Discard stale generation jobs
        var i: usize = 0;
        while (i < self.pending.items.len) {
            if (self.pending.items[i].generation != cur_gen) {
                _ = self.pending.swapRemove(i);
            } else {
                i += 1;
            }
        }

        if (self.pending.items.len == 0) return null;

        var best_idx: usize = 0;
        var best_prio: u32 = self.pending.items[0].priority;
        for (self.pending.items[1..], 1..) |job, idx| {
            if (job.priority < best_prio) {
                best_prio = job.priority;
                best_idx = idx;
            }
        }
        return self.pending.swapRemove(best_idx);
    }

    fn workerMain(self: *Renderer) void {
        const worker_ctx = self.doc.cloneContext() orelse return;
        defer Document.freeContext(worker_ctx);

        while (true) {
            const job = blk: {
                self.mutex.lockUncancelable(self.io);
                defer self.mutex.unlock(self.io);

                while (!self.stopping) {
                    if (self.popBestJob()) |j| {
                        self.in_flight.append(self.allocator, j.key) catch {};
                        break :blk j;
                    }
                    self.cond.waitUncancelable(self.io, &self.mutex);
                }
                return;
            };

            // Render outside the lock (completely parallel across workers)
            const maybe_pix = self.doc.renderPage(
                worker_ctx,
                job.key.page_index,
                job.effective_scale,
                job.key.rotation_deg,
                job.key.recolor_dark,
                job.clip,
            );

            var should_notify = false;
            {
                self.mutex.lockUncancelable(self.io);
                defer self.mutex.unlock(self.io);

                // Remove from in_flight
                for (self.in_flight.items, 0..) |k, idx| {
                    if (std.meta.eql(k, job.key)) {
                        _ = self.in_flight.swapRemove(idx);
                        break;
                    }
                }

                if (maybe_pix) |pix| {
                    if (!self.stopping) {
                        self.completed.append(self.allocator, .{ .key = job.key, .pixmap = pix }) catch {
                            pix.deinit();
                        };
                        should_notify = true;
                    } else {
                        pix.deinit();
                    }
                }
            }

            if (should_notify) {
                if (!self.idle_scheduled.swap(true, .acq_rel)) {
                    _ = c.g_idle_add_once(self.notify_fn, self.notify_userdata);
                }
            }
        }
    }
};
