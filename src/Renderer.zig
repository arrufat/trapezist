//! Multi-threaded background PDF page rasterizer.
//! Owns a pool of worker threads, each with its own cloned MuPDF fz_context.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const c = @import("c");
const Document = @import("Document.zig");
const RenderedPixmap = Document.RenderedPixmap;
const CacheKey = @import("cache.zig").CacheKey;
const TextureCache = @import("ui.zig").TextureCache;

/// Which consumer a render belongs to: the main page view, the sidebar thumbnails, or
/// the Organize Pages grid.
pub const Target = enum { view, thumb, grid };

/// Identity of a render; also the dedupe key for queued / in-flight jobs.
pub const JobKey = struct {
    target: Target = .view,
    /// What to render, and where the result is cached
    cache_key: CacheKey,
};

pub const Clip = Document.Clip;
const Renderer = @This();

const RenderJob = struct {
    key: JobKey,
    effective_scale: f32,
    /// Lower first: the distance from the viewport's center
    priority: u32,
    clip: ?Clip,
    /// Queued again since `beginQueue` for its target
    wanted: bool = true,
};

pub const CompletedRender = struct {
    key: JobKey,
    pixmap: RenderedPixmap,
};

pub const NotifyFn = *const fn (userdata: ?*anyopaque) callconv(.c) void;

allocator: Allocator,
io: Io,
doc: *Document,
notify_fn: NotifyFn,
notify_userdata: ?*anyopaque,

mutex: Io.Mutex = .init,
cond: Io.Condition = .init,
/// Queued jobs by key, so queueing one already there is found at once
pending: std.AutoArrayHashMapUnmanaged(JobKey, RenderJob) = .empty,
in_flight: std.ArrayList(JobKey) = .empty,
completed: std.ArrayList(CompletedRender) = .empty,

/// Bumped when document content changes (guarded by `mutex`); renders started
/// under an older value are discarded instead of being delivered.
content_gen: u64 = 0,
/// Set when a stale render was discarded, so its key was never delivered (guarded by `mutex`)
dropped_stale: bool = false,
idle_scheduled: std.atomic.Value(bool) = .init(false),
/// The main-loop source of the scheduled notification, removed if the renderer goes first
idle_source: std.atomic.Value(c.guint) = .init(0),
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
    // A notification still to come would reach a window that may be gone by then
    if (self.idle_scheduled.load(.acquire)) _ = c.g_source_remove(self.idle_source.load(.acquire));

    for (self.completed.items) |item| {
        item.pixmap.deinit();
    }
    self.pending.deinit(self.allocator);
    self.in_flight.deinit(self.allocator);
    self.completed.deinit(self.allocator);
    self.allocator.destroy(self);
}

/// Drop all queued work (e.g. on zoom change); in-flight jobs still complete.
pub fn dropQueued(self: *Renderer) void {
    self.mutex.lockUncancelable(self.io);
    self.pending.clearRetainingCapacity();
    self.mutex.unlock(self.io);
}

/// Discard renders currently in flight once they finish: they may have used the
/// document's content from before an edit. Call after modifying the document.
pub fn invalidateContent(self: *Renderer) void {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    self.content_gen += 1;
}

/// All that a target wants rendered now, queued page by page: what it queued before and
/// doesn't queue again by `end` is dropped, and what it does takes its new priority
pub const Queue = struct {
    renderer: *Renderer,
    target: Target,
    /// Where the renders go: one already fresh there isn't queued
    cache: *const TextureCache,
    /// The page at the viewport's center, rendered first, and the priority it takes
    center: usize,
    base: u32,

    /// Queue `key` of page `p` at `scale` (a tile of it when `clip` is set)
    pub fn page(q: Queue, p: usize, key: CacheKey, scale: f32, clip: ?Clip) void {
        if (q.cache.hasFresh(key)) return;
        const dist: u32 = @intCast(if (p >= q.center) p - q.center else q.center - p);
        q.renderer.enqueue(.{ .target = q.target, .cache_key = key }, scale, q.base + dist, clip);
    }

    pub fn end(q: Queue) void {
        q.renderer.endQueue(q.target);
    }
};

/// Start queueing all that `target` wants now, for `cache`, nearest page `center` first
/// at priority `base`
pub fn queue(self: *Renderer, target: Target, cache: *const TextureCache, center: usize, base: u32) Queue {
    self.beginQueue(target);
    return .{ .renderer = self, .target = target, .cache = cache, .center = center, .base = base };
}

fn beginQueue(self: *Renderer, target: Target) void {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    for (self.pending.values()) |*job| {
        if (job.key.target == target) job.wanted = false;
    }
}

fn endQueue(self: *Renderer, target: Target) void {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    var i: usize = 0;
    while (i < self.pending.count()) {
        const job = self.pending.values()[i];
        if (job.key.target == target and !job.wanted) self.pending.swapRemoveAt(i) else i += 1;
    }
}

/// Enqueue a render (a tile when `clip` is set) if it is not already queued or in-flight.
pub fn enqueue(self: *Renderer, key: JobKey, effective_scale: f32, priority: u32, clip: ?Clip) void {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);

    if (self.stopping) return;

    for (self.in_flight.items) |k| {
        if (std.meta.eql(k, key)) return;
    }
    const gop = self.pending.getOrPut(self.allocator, key) catch return;
    if (gop.found_existing) {
        gop.value_ptr.priority = priority;
        gop.value_ptr.wanted = true;
        return;
    }
    gop.value_ptr.* = .{
        .key = key,
        .effective_scale = effective_scale,
        .priority = priority,
        .clip = clip,
    };
    self.cond.signal(self.io);
}

/// Drain all completed renders on the GTK main thread. Returns true if stale renders
/// were discarded since the last drain, in which case the caller should re-queue
/// what is visible (those keys were never delivered).
pub fn drainCompleted(self: *Renderer, out: *std.ArrayList(CompletedRender)) bool {
    self.idle_scheduled.store(false, .release);

    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);

    const dropped_stale = self.dropped_stale;
    self.dropped_stale = false;
    if (self.completed.items.len == 0) return dropped_stale;
    defer self.completed.clearRetainingCapacity();
    out.appendSlice(self.allocator, self.completed.items) catch {
        for (self.completed.items) |item| item.pixmap.deinit();
    };
    return dropped_stale;
}

fn popBestJob(self: *Renderer) ?RenderJob {
    const jobs = self.pending.values();
    if (jobs.len == 0) return null;

    var best_idx: usize = 0;
    for (jobs[1..], 1..) |job, idx| {
        if (job.priority < jobs[best_idx].priority) best_idx = idx;
    }
    const best = jobs[best_idx];
    self.pending.swapRemoveAt(best_idx);
    return best;
}

fn workerMain(self: *Renderer) void {
    const worker_ctx = self.doc.cloneContext() orelse return;
    defer Document.freeContext(worker_ctx);

    while (true) {
        var content_gen: u64 = undefined;
        const job = blk: {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);

            while (!self.stopping) {
                if (self.popBestJob()) |j| {
                    self.in_flight.append(self.allocator, j.key) catch {};
                    content_gen = self.content_gen;
                    break :blk j;
                }
                self.cond.waitUncancelable(self.io, &self.mutex);
            }
            return;
        };

        // Outside the lock
        const ck = job.key.cache_key;
        const maybe_pix = self.doc.renderPage(worker_ctx, ck.page_index, job.effective_scale, ck.rotation_deg, ck.dark, job.clip);

        var should_notify = false;
        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);

            for (self.in_flight.items, 0..) |k, idx| {
                if (std.meta.eql(k, job.key)) {
                    _ = self.in_flight.swapRemove(idx);
                    break;
                }
            }

            if (maybe_pix) |pix| {
                if (self.stopping) {
                    pix.deinit();
                } else if (content_gen != self.content_gen) {
                    pix.deinit();
                    self.dropped_stale = true;
                    should_notify = true;
                } else {
                    self.completed.append(self.allocator, .{ .key = job.key, .pixmap = pix }) catch {
                        pix.deinit();
                    };
                    should_notify = true;
                }
            }
        }

        if (should_notify) {
            if (!self.idle_scheduled.swap(true, .acq_rel)) {
                self.idle_source.store(c.g_idle_add_once(self.notify_fn, self.notify_userdata), .release);
            }
        }
    }
}
