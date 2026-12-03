const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const mc = @import("mupdf_c");
const layout = @import("layout.zig");

pub const MAX_CACHED_DISPLAY_LISTS: usize = 32;

pub const RenderedPixmap = struct {
    samples: [*]u8,
    len: usize,
    width: i32,
    height: i32,
    stride: i32,

    pub fn deinit(self: RenderedPixmap) void {
        mc.zpdf_samples_free(self.samples);
    }
};

const DisplayListEntry = struct {
    page_index: usize,
    dl: *mc.ZpdfDisplayList,
    last_used: u64,
};

/// Thread-safe PDF document handle wrapping libmupdf via mupdf_shim.
pub const Document = struct {
    allocator: Allocator,
    io: Io,
    root_ctx: *mc.ZpdfContext,
    doc: *mc.ZpdfDoc,
    page_sizes: []layout.PageSizePt,

    dl_mutex: Io.Mutex = .init,
    dl_cache: std.ArrayList(DisplayListEntry) = .empty,
    dl_tick: u64 = 0,

    pub const OpenError = error{
        ContextInitFailed,
        OpenFailed,
        PageSizeFailed,
        OutOfMemory,
    };

    pub fn open(
        allocator: Allocator,
        io: Io,
        path_z: [:0]const u8,
        err_buf: []u8,
    ) OpenError!*Document {
        const root_ctx = mc.zpdf_context_new(256 * 1024 * 1024) orelse return error.ContextInitFailed;
        errdefer mc.zpdf_context_free(root_ctx);

        const c_doc = mc.zpdf_doc_open(
            root_ctx,
            path_z.ptr,
            if (err_buf.len > 0) @ptrCast(err_buf.ptr) else null,
            err_buf.len,
        ) orelse return error.OpenFailed;
        errdefer mc.zpdf_doc_close(root_ctx, c_doc);

        const count_i = mc.zpdf_doc_page_count(c_doc);
        const count: usize = if (count_i > 0) @intCast(count_i) else 0;

        const widths = try allocator.alloc(f32, count);
        defer allocator.free(widths);
        const heights = try allocator.alloc(f32, count);
        defer allocator.free(heights);

        if (count > 0) {
            const rc = mc.zpdf_doc_load_page_sizes(
                root_ctx,
                c_doc,
                widths.ptr,
                heights.ptr,
                count_i,
                if (err_buf.len > 0) @ptrCast(err_buf.ptr) else null,
                err_buf.len,
            );
            if (rc != 0) return error.PageSizeFailed;
        }

        const page_sizes = try allocator.alloc(layout.PageSizePt, count);
        errdefer allocator.free(page_sizes);
        for (0..count) |i| {
            page_sizes[i] = .{ .width = widths[i], .height = heights[i] };
        }

        const self = try allocator.create(Document);
        self.* = .{
            .allocator = allocator,
            .io = io,
            .root_ctx = root_ctx,
            .doc = c_doc,
            .page_sizes = page_sizes,
        };
        return self;
    }

    pub fn deinit(self: *Document) void {
        for (self.dl_cache.items) |entry| {
            mc.zpdf_display_list_drop(self.root_ctx, entry.dl);
        }
        self.dl_cache.deinit(self.allocator);
        self.allocator.free(self.page_sizes);
        mc.zpdf_doc_close(self.root_ctx, self.doc);
        mc.zpdf_context_free(self.root_ctx);
        self.allocator.destroy(self);
    }

    pub fn pageCount(self: *const Document) usize {
        return self.page_sizes.len;
    }

    /// Create a per-thread cloned MuPDF context sharing the document's resource store.
    pub fn cloneContext(self: *Document) ?*mc.ZpdfContext {
        return mc.zpdf_context_clone(self.root_ctx);
    }

    pub fn freeContext(ctx: *mc.ZpdfContext) void {
        mc.zpdf_context_free(ctx);
    }

    /// Obtain a retained display list for `page_index` (thread-safe).
    /// Caller must call `dropDisplayList(worker_ctx, dl)` when done.
    pub fn acquireDisplayList(
        self: *Document,
        worker_ctx: *mc.ZpdfContext,
        page_index: usize,
    ) ?*mc.ZpdfDisplayList {
        if (page_index >= self.page_sizes.len) return null;

        // 1. Check display list LRU cache
        self.dl_mutex.lockUncancelable(self.io);
        for (self.dl_cache.items) |*entry| {
            if (entry.page_index == page_index) {
                self.dl_tick += 1;
                entry.last_used = self.dl_tick;
                const kept = mc.zpdf_display_list_keep(worker_ctx, entry.dl);
                self.dl_mutex.unlock(self.io);
                return kept;
            }
        }
        self.dl_mutex.unlock(self.io);

        // 2. Build display list from document (mupdf_shim locks doc_mutex internally)
        var err_buf: [256]u8 = undefined;
        const created = mc.zpdf_doc_new_display_list(
            worker_ctx,
            self.doc,
            @intCast(page_index),
            @ptrCast(&err_buf),
            err_buf.len,
        ) orelse return null;

        // 3. Insert into cache (retaining one ref for the cache, returning one ref to caller)
        self.dl_mutex.lockUncancelable(self.io);
        defer self.dl_mutex.unlock(self.io);

        // Double-check if another worker inserted it concurrently
        for (self.dl_cache.items) |*entry| {
            if (entry.page_index == page_index) {
                self.dl_tick += 1;
                entry.last_used = self.dl_tick;
                // Caller already owns `created`; just return it
                return created;
            }
        }

        if (self.dl_cache.items.len >= MAX_CACHED_DISPLAY_LISTS) {
            var oldest_idx: usize = 0;
            var oldest_tick: u64 = self.dl_cache.items[0].last_used;
            for (self.dl_cache.items[1..], 1..) |entry, i| {
                if (entry.last_used < oldest_tick) {
                    oldest_tick = entry.last_used;
                    oldest_idx = i;
                }
            }
            const evicted = self.dl_cache.swapRemove(oldest_idx);
            mc.zpdf_display_list_drop(worker_ctx, evicted.dl);
        }

        self.dl_tick += 1;
        if (mc.zpdf_display_list_keep(worker_ctx, created)) |cached_ref| {
            self.dl_cache.append(self.allocator, .{
                .page_index = page_index,
                .dl = cached_ref,
                .last_used = self.dl_tick,
            }) catch {
                mc.zpdf_display_list_drop(worker_ctx, cached_ref);
            };
        }

        return created;
    }

    /// Render a single page to an RGBA8888 buffer using `worker_ctx` (thread-safe).
    pub fn renderPage(
        self: *Document,
        worker_ctx: *mc.ZpdfContext,
        page_index: usize,
        scale: f32,
        rotation_deg: i32,
    ) ?RenderedPixmap {
        const dl = self.acquireDisplayList(worker_ctx, page_index) orelse return null;
        defer mc.zpdf_display_list_drop(worker_ctx, dl);

        var pix: mc.ZpdfPixmap = .{};
        var err_buf: [256]u8 = undefined;
        const rc = mc.zpdf_render_display_list(
            worker_ctx,
            dl,
            scale,
            rotation_deg,
            &pix,
            @ptrCast(&err_buf),
            err_buf.len,
        );
        if (rc != 0 or pix.samples == null) return null;

        return .{
            .samples = pix.samples,
            .len = pix.len,
            .width = pix.width,
            .height = pix.height,
            .stride = pix.stride,
        };
    }
};

// ---------------- Headless Smoke Test ----------------

test "mupdf_shim safely handles missing file without aborting" {
    var err_buf: [256]u8 = @splat(0);
    const io = std.Io.Threaded.global_single_threaded.io();
    const res = Document.open(std.testing.allocator, io, "/nonexistent/zpdf_test_missing.pdf", &err_buf);
    try std.testing.expectError(Document.OpenError.OpenFailed, res);
    // Error message should be populated by fz_caught_message
    const err_msg = std.mem.sliceTo(&err_buf, 0);
    try std.testing.expect(err_msg.len > 0);
}
