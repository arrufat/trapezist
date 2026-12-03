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

pub const OutlineItem = struct {
    title: [:0]u8,
    page: ?usize,
    y_pt: f32,
    depth: u32,
};

pub const LinkTarget = union(enum) {
    internal: struct {
        page: usize,
        y_pt: f32,
    },
    external: [:0]u8,
};

pub const PageLink = struct {
    x0: f32,
    y0: f32,
    x1: f32,
    y1: f32,
    target: LinkTarget,

    pub fn contains(self: PageLink, x_pt: f32, y_pt: f32) bool {
        return x_pt >= self.x0 and x_pt <= self.x1 and y_pt >= self.y0 and y_pt <= self.y1;
    }
};

pub const SearchMatch = struct {
    page_index: usize,
    x0: f32,
    y0: f32,
    x1: f32,
    y1: f32,
};

pub const SelectionRect = struct {
    x0: f32,
    y0: f32,
    x1: f32,
    y1: f32,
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
    outline: ?[]OutlineItem = null,
    page_links: []?[]PageLink,

    dl_mutex: Io.Mutex = .init,
    dl_cache: std.ArrayList(DisplayListEntry) = .empty,
    dl_tick: u64 = 0,

    pub const OpenError = error{
        ContextInitFailed,
        NeedsPassword,
        OpenFailed,
        PageSizeFailed,
        OutOfMemory,
    };

    pub fn open(
        allocator: Allocator,
        io: Io,
        path_z: [:0]const u8,
        password_z: ?[:0]const u8,
        err_buf: []u8,
    ) OpenError!*Document {
        const root_ctx = mc.zpdf_context_new(256 * 1024 * 1024) orelse return error.ContextInitFailed;
        errdefer mc.zpdf_context_free(root_ctx);

        var needs_pw: c_int = 0;
        const c_doc = mc.zpdf_doc_open(
            root_ctx,
            path_z.ptr,
            if (password_z) |pw| pw.ptr else null,
            &needs_pw,
            if (err_buf.len > 0) @ptrCast(err_buf.ptr) else null,
            err_buf.len,
        ) orelse {
            if (needs_pw != 0) return error.NeedsPassword;
            return error.OpenFailed;
        };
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

        const page_links = try allocator.alloc(?[]PageLink, count);
        errdefer allocator.free(page_links);
        @memset(page_links, null);

        const self = try allocator.create(Document);
        self.* = .{
            .allocator = allocator,
            .io = io,
            .root_ctx = root_ctx,
            .doc = c_doc,
            .page_sizes = page_sizes,
            .page_links = page_links,
        };
        return self;
    }

    pub fn deinit(self: *Document) void {
        if (self.outline) |items| {
            for (items) |it| self.allocator.free(it.title);
            self.allocator.free(items);
        }
        for (self.page_links) |maybe_links| {
            if (maybe_links) |links| {
                for (links) |lnk| {
                    switch (lnk.target) {
                        .external => |uri| self.allocator.free(uri),
                        .internal => {},
                    }
                }
                self.allocator.free(links);
            }
        }
        self.allocator.free(self.page_links);
        for (self.dl_cache.items) |entry| {
            mc.zpdf_display_list_drop(self.root_ctx, entry.dl);
        }
        self.dl_cache.deinit(self.allocator);
        self.allocator.free(self.page_sizes);
        mc.zpdf_doc_close(self.root_ctx, self.doc);
        mc.zpdf_context_free(self.root_ctx);
        self.allocator.destroy(self);
    }

    /// Load and cache the document's Table of Contents (main thread).
    pub fn getOutline(self: *Document) []const OutlineItem {
        if (self.outline) |cached| return cached;

        var c_list: mc.ZpdfOutlineList = .{};
        if (mc.zpdf_doc_load_outline(self.root_ctx, self.doc, &c_list) != 0) {
            self.outline = &.{};
            return &.{};
        }
        defer mc.zpdf_outline_free(&c_list);

        if (c_list.count == 0 or c_list.items == null) {
            self.outline = &.{};
            return &.{};
        }

        var items: std.ArrayList(OutlineItem) = .empty;
        for (0..c_list.count) |i| {
            const raw = c_list.items[i];
            const src = if (raw.title != null) std.mem.span(raw.title) else "";
            const dup = self.allocator.allocSentinel(u8, src.len, 0) catch continue;
            @memcpy(dup, src);
            items.append(self.allocator, .{
                .title = dup,
                .page = if (raw.page >= 0) @intCast(raw.page) else null,
                .y_pt = raw.y_pt,
                .depth = if (raw.depth >= 0) @intCast(raw.depth) else 0,
            }) catch {
                self.allocator.free(dup);
            };
        }

        self.outline = items.toOwnedSlice(self.allocator) catch &.{};
        return self.outline.?;
    }

    /// Lazily load and cache interactive links for `page_index` (main thread).
    pub fn getPageLinks(self: *Document, page_index: usize) []const PageLink {
        if (page_index >= self.page_links.len) return &.{};
        if (self.page_links[page_index]) |cached| return cached;

        var c_list: mc.ZpdfLinkList = .{};
        if (mc.zpdf_doc_load_page_links(self.root_ctx, self.doc, @intCast(page_index), &c_list) != 0) {
            self.page_links[page_index] = &.{};
            return &.{};
        }
        defer mc.zpdf_links_free(&c_list);

        if (c_list.count == 0 or c_list.items == null) {
            self.page_links[page_index] = &.{};
            return &.{};
        }

        var links: std.ArrayList(PageLink) = .empty;
        for (0..c_list.count) |i| {
            const raw = c_list.items[i];
            if (raw.is_external != 0) {
                if (raw.uri == null) continue;
                const src = std.mem.span(raw.uri);
                const dup = self.allocator.allocSentinel(u8, src.len, 0) catch continue;
                @memcpy(dup, src);
                links.append(self.allocator, .{
                    .x0 = raw.x0,
                    .y0 = raw.y0,
                    .x1 = raw.x1,
                    .y1 = raw.y1,
                    .target = .{ .external = dup },
                }) catch {
                    self.allocator.free(dup);
                };
            } else if (raw.target_page >= 0) {
                links.append(self.allocator, .{
                    .x0 = raw.x0,
                    .y0 = raw.y0,
                    .x1 = raw.x1,
                    .y1 = raw.y1,
                    .target = .{ .internal = .{
                        .page = @intCast(raw.target_page),
                        .y_pt = raw.target_y_pt,
                    } },
                }) catch {};
            }
        }

        const owned = links.toOwnedSlice(self.allocator) catch {
            links.deinit(self.allocator);
            return &.{};
        };
        self.page_links[page_index] = owned;
        return owned;
    }

    /// Search every page in the document for `needle_z` (case-insensitive via MuPDF).
    /// Caller owns the returned slice and must free it with `allocator.free`.
    pub fn searchAll(self: *Document, allocator: Allocator, needle_z: [:0]const u8) ![]SearchMatch {
        if (needle_z.len == 0) return &.{};

        var matches: std.ArrayList(SearchMatch) = .empty;
        errdefer matches.deinit(allocator);

        for (0..self.page_sizes.len) |page_idx| {
            var c_rects: mc.ZpdfRectList = .{};
            if (mc.zpdf_doc_search_page(self.root_ctx, self.doc, @intCast(page_idx), needle_z.ptr, &c_rects) != 0) {
                continue;
            }
            defer mc.zpdf_rects_free(&c_rects);

            if (c_rects.count == 0 or c_rects.items == null) continue;
            for (0..c_rects.count) |i| {
                const r = c_rects.items[i];
                try matches.append(allocator, .{
                    .page_index = page_idx,
                    .x0 = r.x0,
                    .y0 = r.y0,
                    .x1 = r.x1,
                    .y1 = r.y1,
                });
            }
        }

        return matches.toOwnedSlice(allocator);
    }

    /// Compute highlight rectangles for a text selection on `page_index` (in PDF points).
    /// Caller owns the returned slice and must free it with `allocator.free`.
    pub fn highlightSelection(
        self: *Document,
        allocator: Allocator,
        page_index: usize,
        ax: f32,
        ay: f32,
        bx: f32,
        by: f32,
    ) ![]SelectionRect {
        var c_rects: mc.ZpdfRectList = .{};
        if (mc.zpdf_doc_highlight_selection(
            self.root_ctx,
            self.doc,
            @intCast(page_index),
            ax,
            ay,
            bx,
            by,
            &c_rects,
        ) != 0) {
            return &.{};
        }
        defer mc.zpdf_rects_free(&c_rects);

        if (c_rects.count == 0 or c_rects.items == null) return &.{};
        const out = try allocator.alloc(SelectionRect, c_rects.count);
        for (0..c_rects.count) |i| {
            const r = c_rects.items[i];
            out[i] = .{ .x0 = r.x0, .y0 = r.y0, .x1 = r.x1, .y1 = r.y1 };
        }
        return out;
    }

    /// Extract UTF-8 text for a selection on `page_index` (in PDF points).
    /// Caller owns the returned sentinel-terminated string and must free it with `allocator.free`.
    pub fn copySelection(
        self: *Document,
        allocator: Allocator,
        page_index: usize,
        ax: f32,
        ay: f32,
        bx: f32,
        by: f32,
    ) !?[:0]u8 {
        const raw = mc.zpdf_doc_copy_selection(
            self.root_ctx,
            self.doc,
            @intCast(page_index),
            ax,
            ay,
            bx,
            by,
        ) orelse return null;
        defer mc.zpdf_string_free(raw);

        const slice = std.mem.span(raw);
        if (slice.len == 0) return null;
        const dup = try allocator.allocSentinel(u8, slice.len, 0);
        @memcpy(dup, slice);
        return dup;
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
        recolor_dark: bool,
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
            if (recolor_dark) 1 else 0,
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
    const res = Document.open(std.testing.allocator, io, "/nonexistent/zpdf_test_missing.pdf", null, &err_buf);
    try std.testing.expectError(Document.OpenError.OpenFailed, res);
    // Error message should be populated by fz_caught_message
    const err_msg = std.mem.sliceTo(&err_buf, 0);
    try std.testing.expect(err_msg.len > 0);
}
