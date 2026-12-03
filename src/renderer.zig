const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const c = @import("c");
const Document = @import("document.zig").Document;
const RenderedPixmap = @import("document.zig").RenderedPixmap;

pub const RenderJob = struct {
    page_index: usize,
    effective_scale: f32,
    scale_key: u32,
    generation: u64,
    priority: u32, // lower = higher priority (distance from viewport center)
    rotation_deg: i32 = 0,
    recolor_dark: bool = false,
    is_tile: bool = false,
    tile_x: u16 = 0,
    tile_y: u16 = 0,
    clip_x: i32 = 0,
    clip_y: i32 = 0,
    clip_w: i32 = 0,
    clip_h: i32 = 0,
};

pub const CompletedRender = struct {
    page_index: usize,
    scale_key: u32,
    generation: u64,
    is_tile: bool = false,
    tile_x: u16 = 0,
    tile_y: u16 = 0,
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
    in_flight: std.ArrayList(InFlightKey) = .empty,
    completed: std.ArrayList(CompletedRender) = .empty,

    generation: std.atomic.Value(u64) = .init(1),
    idle_scheduled: std.atomic.Value(bool) = .init(false),
    stopping: bool = false,

    threads: []std.Thread = &.{},

    const InFlightKey = struct {
        page_index: usize,
        scale_key: u32,
        rotation_deg: i32,
        recolor_dark: bool,
        is_tile: bool,
        tile_x: u16,
        tile_y: u16,
    };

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

    /// Invalidate all queued/in-flight work (e.g. on zoom change).
    pub fn bumpGeneration(self: *Renderer) u64 {
        const next = self.generation.fetchAdd(1, .acq_rel) + 1;
        self.mutex.lockUncancelable(self.io);
        self.pending.clearRetainingCapacity();
        self.mutex.unlock(self.io);
        return next;
    }

    pub fn currentGeneration(self: *const Renderer) u64 {
        return self.generation.load(.acquire);
    }

    /// Enqueue a full-page render if it is not already queued or in-flight.
    pub fn enqueue(
        self: *Renderer,
        page_index: usize,
        effective_scale: f32,
        scale_key: u32,
        priority: u32,
        rotation_deg: i32,
        recolor_dark: bool,
    ) void {
        self.enqueueInternal(.{
            .page_index = page_index,
            .effective_scale = effective_scale,
            .scale_key = scale_key,
            .generation = self.generation.load(.acquire),
            .priority = priority,
            .rotation_deg = rotation_deg,
            .recolor_dark = recolor_dark,
        });
    }

    /// Enqueue a single physical-pixel tile render if it is not already queued or in-flight.
    pub fn enqueueTile(
        self: *Renderer,
        page_index: usize,
        effective_scale: f32,
        scale_key: u32,
        priority: u32,
        rotation_deg: i32,
        recolor_dark: bool,
        tile_x: u16,
        tile_y: u16,
        clip_x: i32,
        clip_y: i32,
        clip_w: i32,
        clip_h: i32,
    ) void {
        self.enqueueInternal(.{
            .page_index = page_index,
            .effective_scale = effective_scale,
            .scale_key = scale_key,
            .generation = self.generation.load(.acquire),
            .priority = priority,
            .rotation_deg = rotation_deg,
            .recolor_dark = recolor_dark,
            .is_tile = true,
            .tile_x = tile_x,
            .tile_y = tile_y,
            .clip_x = clip_x,
            .clip_y = clip_y,
            .clip_w = clip_w,
            .clip_h = clip_h,
        });
    }

    fn enqueueInternal(self: *Renderer, new_job: RenderJob) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        if (self.stopping) return;

        // Deduplicate against in-flight renders
        for (self.in_flight.items) |k| {
            if (k.page_index == new_job.page_index and
                k.scale_key == new_job.scale_key and
                k.rotation_deg == new_job.rotation_deg and
                k.recolor_dark == new_job.recolor_dark and
                k.is_tile == new_job.is_tile and
                k.tile_x == new_job.tile_x and
                k.tile_y == new_job.tile_y) return;
        }

        // Deduplicate against pending jobs (update priority if improved)
        for (self.pending.items) |*job| {
            if (job.page_index == new_job.page_index and
                job.scale_key == new_job.scale_key and
                job.rotation_deg == new_job.rotation_deg and
                job.recolor_dark == new_job.recolor_dark and
                job.is_tile == new_job.is_tile and
                job.tile_x == new_job.tile_x and
                job.tile_y == new_job.tile_y)
            {
                if (new_job.priority < job.priority) job.priority = new_job.priority;
                job.generation = new_job.generation;
                return;
            }
        }

        self.pending.append(self.allocator, new_job) catch return;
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
                        self.in_flight.append(self.allocator, .{
                            .page_index = j.page_index,
                            .scale_key = j.scale_key,
                            .rotation_deg = j.rotation_deg,
                            .recolor_dark = j.recolor_dark,
                            .is_tile = j.is_tile,
                            .tile_x = j.tile_x,
                            .tile_y = j.tile_y,
                        }) catch {};
                        break :blk j;
                    }
                    self.cond.waitUncancelable(self.io, &self.mutex);
                }
                return;
            };

            // Render outside the lock (completely parallel across workers)
            const maybe_pix = if (job.is_tile)
                self.doc.renderPageTile(
                    worker_ctx,
                    job.page_index,
                    job.effective_scale,
                    job.rotation_deg,
                    job.recolor_dark,
                    job.clip_x,
                    job.clip_y,
                    job.clip_w,
                    job.clip_h,
                )
            else
                self.doc.renderPage(
                    worker_ctx,
                    job.page_index,
                    job.effective_scale,
                    job.rotation_deg,
                    job.recolor_dark,
                );

            var should_notify = false;
            {
                self.mutex.lockUncancelable(self.io);
                defer self.mutex.unlock(self.io);

                // Remove from in_flight
                for (self.in_flight.items, 0..) |k, idx| {
                    if (k.page_index == job.page_index and
                        k.scale_key == job.scale_key and
                        k.rotation_deg == job.rotation_deg and
                        k.recolor_dark == job.recolor_dark and
                        k.is_tile == job.is_tile and
                        k.tile_x == job.tile_x and
                        k.tile_y == job.tile_y)
                    {
                        _ = self.in_flight.swapRemove(idx);
                        break;
                    }
                }

                if (maybe_pix) |pix| {
                    if (!self.stopping) {
                        self.completed.append(self.allocator, .{
                            .page_index = job.page_index,
                            .scale_key = job.scale_key,
                            .generation = job.generation,
                            .is_tile = job.is_tile,
                            .tile_x = job.tile_x,
                            .tile_y = job.tile_y,
                            .pixmap = pix,
                        }) catch {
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
                    c.tpz_idle_add_once(self.notify_fn, self.notify_userdata);
                }
            }
        }
    }
};
