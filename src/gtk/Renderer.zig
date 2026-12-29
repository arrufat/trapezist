//! Multi-threaded background PDF page rasterizer.
//! Owns a pool of worker threads, each with its own cloned MuPDF fz_context.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const c = @import("c");
const ui = @import("ui.zig");
const Document = @import("core").Document;
const RenderedPixmap = Document.RenderedPixmap;
const CacheKey = @import("core").cache.CacheKey;
const TextureCache = @import("ui.zig").TextureCache;

/// Consumer of a render: the page view, sidebar thumbnails or Organize Pages grid
pub const Target = enum { view, thumb, grid };

/// Identity of a render; also the dedupe key for queued / in-flight jobs.
pub const JobKey = struct {
    target: Target = .view,
    /// What to render, and its cache slot
    cache_key: CacheKey,
};

pub const Clip = Document.Clip;
const Renderer = @This();

const RenderJob = struct {
    key: JobKey,
    effective_scale: f32,
    /// Lower first: distance from the viewport's center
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
/// Queued jobs by key, for O(1) dedupe
pending: std.AutoArrayHashMapUnmanaged(JobKey, RenderJob) = .empty,
in_flight: std.ArrayList(JobKey) = .empty,
completed: std.ArrayList(CompletedRender) = .empty,

/// Bumped when document content changes (guarded by `mutex`); renders started
/// under an older value are discarded instead of being delivered.
content_gen: u64 = 0,
/// A stale render was discarded and its key never delivered (guarded by `mutex`)
dropped_stale: bool = false,
/// Main-loop source of the scheduled notification, removed on deinit (guarded by `mutex`)
idle_source: c.guint = 0,
/// Newly queued jobs awaiting wake-up at `endQueue` (guarded by `mutex`)
pending_signals: usize = 0,
stopping: bool = false,

workers: Io.Group = .init,

/// Rendering on half the CPUs, at least two, but no more than `max_workers`
pub fn init(
    allocator: Allocator,
    io: Io,
    doc: *Document,
    max_workers: usize,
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
    const worker_count = @min(max_workers, @max(cpu_count / 2, 2));

    errdefer {
        self.mutex.lockUncancelable(self.io);
        self.stopping = true;
        self.cond.broadcast(self.io);
        self.mutex.unlock(self.io);
        self.workers.await(self.io) catch {};
    }

    for (0..worker_count) |_| {
        try self.workers.concurrent(self.io, workerMain, .{self});
    }

    return self;
}

pub fn deinit(self: *Renderer) void {
    self.mutex.lockUncancelable(self.io);
    self.stopping = true;
    self.pending.clearRetainingCapacity();
    self.cond.broadcast(self.io);
    self.mutex.unlock(self.io);

    self.workers.await(self.io) catch {};
    // A pending notification could reach a window that is gone
    ui.removeSource(&self.idle_source);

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
    self.pending_signals = 0;
    self.mutex.unlock(self.io);
}

/// Drop queued jobs for a single `target` (e.g. when Sidebar or PageGrid is hidden).
pub fn dropTarget(self: *Renderer, target: Target) void {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    var i: usize = 0;
    while (i < self.pending.count()) {
        if (self.pending.values()[i].key.target == target) self.pending.swapRemoveAt(i) else i += 1;
    }
}

/// Discard in-flight renders when they finish, as they may predate an edit. Call after
/// modifying the document
pub fn invalidateContent(self: *Renderer) void {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    self.content_gen += 1;
}

/// Everything a target wants rendered now. Jobs queued before but not again by `end`
/// are dropped; requeued ones take their new priority
pub const Queue = struct {
    renderer: *Renderer,
    target: Target,
    /// Render destination; keys already fresh there aren't queued
    cache: *const TextureCache,
    /// Page at the viewport's center, rendered first, and its priority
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

/// Start queueing for `target` into `cache`, nearest page `center` first at priority
/// `base`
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
    // Wake workers once the whole batch is queued so priority 0 (center) runs before prefetch.
    const wake = self.pending_signals;
    self.pending_signals = 0;
    if (wake == 1) {
        self.cond.signal(self.io);
    } else if (wake > 1) {
        self.cond.broadcast(self.io);
    }
}

fn enqueue(self: *Renderer, key: JobKey, effective_scale: f32, priority: u32, clip: ?Clip) void {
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
    self.pending_signals += 1;
}

/// Drain all completed renders on the GTK main thread. Returns true if stale renders
/// were discarded since the last drain, in which case the caller should re-queue
/// what is visible (those keys were never delivered).
pub fn drainCompleted(self: *Renderer, out: *std.ArrayList(CompletedRender)) bool {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);

    self.idle_source = 0;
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

/// Tell the main thread there are renders to take, once until it does; with the lock held
fn scheduleNotify(self: *Renderer) void {
    if (self.idle_source == 0) self.idle_source = c.g_idle_add_once(self.notify_fn, self.notify_userdata);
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

        const ck = job.key.cache_key;
        const maybe_pix = self.doc.renderPage(worker_ctx, ck.page_index, job.effective_scale, ck.rotation_deg, ck.dark, job.clip, job.key.target == .view);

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
                    self.scheduleNotify();
                } else {
                    self.completed.append(self.allocator, .{ .key = job.key, .pixmap = pix }) catch {
                        pix.deinit();
                    };
                    self.scheduleNotify();
                }
            }
        }
    }
}
