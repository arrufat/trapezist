const std = @import("std");
const Allocator = std.mem.Allocator;

pub const CacheKey = struct {
    page_index: usize,
    scale_key: u32,
    tile_x: u16 = 0,
    tile_y: u16 = 0,
    is_tile: bool = false,
};

/// Generic bounded LRU cache for rendered page textures.
/// Parameterized on handle type and release function so it can be unit-tested
/// without GTK/GdkTexture dependencies.
pub fn PageCache(comptime Handle: type, comptime releaseFn: fn (Handle) void) type {
    return struct {
        const Self = @This();

        pub const Entry = struct {
            key: CacheKey,
            handle: Handle,
            byte_size: usize,
            last_used: u64,
        };

        pub const FallbackResult = struct {
            handle: Handle,
            scale_key: u32,
        };

        allocator: Allocator,
        entries: std.ArrayList(Entry) = .empty,
        max_bytes: usize,
        used_bytes: usize = 0,
        tick: u64 = 0,

        pub fn init(allocator: Allocator, max_bytes: usize) Self {
            return .{
                .allocator = allocator,
                .max_bytes = max_bytes,
            };
        }

        pub fn deinit(self: *Self) void {
            self.clear();
            self.entries.deinit(self.allocator);
        }

        pub fn clear(self: *Self) void {
            for (self.entries.items) |entry| {
                releaseFn(entry.handle);
            }
            self.entries.clearRetainingCapacity();
            self.used_bytes = 0;
        }

        /// Evict all cached scale entries for a single page (e.g. after editing annotations).
        pub fn invalidatePage(self: *Self, page_index: usize) void {
            var i: usize = 0;
            while (i < self.entries.items.len) {
                if (self.entries.items[i].key.page_index == page_index) {
                    const removed = self.entries.swapRemove(i);
                    releaseFn(removed.handle);
                    self.used_bytes -= removed.byte_size;
                } else {
                    i += 1;
                }
            }
        }

        pub fn count(self: *const Self) usize {
            return self.entries.items.len;
        }

        /// Exact full-page cache hit for `(page_index, scale_key)`.
        pub fn getExact(self: *Self, page_index: usize, scale_key: u32) ?Handle {
            return self.getTile(page_index, scale_key, 0, 0, false);
        }

        /// Exact cache hit for a full page (`is_tile == false`) or a specific tile (`is_tile == true`).
        pub fn getTile(self: *Self, page_index: usize, scale_key: u32, tile_x: u16, tile_y: u16, is_tile: bool) ?Handle {
            for (self.entries.items) |*entry| {
                if (entry.key.page_index == page_index and
                    entry.key.scale_key == scale_key and
                    entry.key.is_tile == is_tile and
                    entry.key.tile_x == tile_x and
                    entry.key.tile_y == tile_y)
                {
                    self.tick += 1;
                    entry.last_used = self.tick;
                    return entry.handle;
                }
            }
            return null;
        }

        /// Returns the closest already-cached full-page scale for `page_index` (preferring higher
        /// resolution over lower resolution when equally distant) so the UI can draw
        /// a smooth GPU-scaled preview while the target resolution or tiles render.
        pub fn getBestFallback(self: *Self, page_index: usize, target_scale_key: u32) ?FallbackResult {
            var best_idx: ?usize = null;
            var best_dist: u64 = std.math.maxInt(u64);

            for (self.entries.items, 0..) |entry, i| {
                if (entry.key.page_index != page_index or entry.key.is_tile) continue;
                const dist: u64 = if (entry.key.scale_key >= target_scale_key)
                    entry.key.scale_key - target_scale_key
                else
                    // Slightly penalize downscaled previews compared to oversampled ones
                    (@as(u64, target_scale_key - entry.key.scale_key) * 3) / 2;

                if (dist < best_dist) {
                    best_dist = dist;
                    best_idx = i;
                }
            }

            if (best_idx) |idx| {
                self.tick += 1;
                self.entries.items[idx].last_used = self.tick;
                return .{
                    .handle = self.entries.items[idx].handle,
                    .scale_key = self.entries.items[idx].key.scale_key,
                };
            }
            return null;
        }

        /// Insert or replace a full-page entry, evicting least-recently-used entries if over budget.
        pub fn put(self: *Self, page_index: usize, scale_key: u32, handle: Handle, byte_size: usize) !void {
            return self.putTile(page_index, scale_key, 0, 0, false, handle, byte_size);
        }

        /// Insert or replace a full-page or tiled entry.
        pub fn putTile(
            self: *Self,
            page_index: usize,
            scale_key: u32,
            tile_x: u16,
            tile_y: u16,
            is_tile: bool,
            handle: Handle,
            byte_size: usize,
        ) !void {
            self.tick += 1;
            const now = self.tick;

            // Replace existing entry with identical key
            for (self.entries.items) |*entry| {
                if (entry.key.page_index == page_index and
                    entry.key.scale_key == scale_key and
                    entry.key.is_tile == is_tile and
                    entry.key.tile_x == tile_x and
                    entry.key.tile_y == tile_y)
                {
                    releaseFn(entry.handle);
                    self.used_bytes -= entry.byte_size;
                    entry.handle = handle;
                    entry.byte_size = byte_size;
                    entry.last_used = now;
                    self.used_bytes += byte_size;
                    self.evictIfNeeded();
                    return;
                }
            }

            try self.entries.append(self.allocator, .{
                .key = .{
                    .page_index = page_index,
                    .scale_key = scale_key,
                    .tile_x = tile_x,
                    .tile_y = tile_y,
                    .is_tile = is_tile,
                },
                .handle = handle,
                .byte_size = byte_size,
                .last_used = now,
            });
            self.used_bytes += byte_size;
            self.evictIfNeeded();
        }

        fn evictIfNeeded(self: *Self) void {
            while (self.used_bytes > self.max_bytes and self.entries.items.len > 1) {
                var oldest_idx: usize = 0;
                var oldest_tick: u64 = self.entries.items[0].last_used;
                for (self.entries.items[1..], 1..) |entry, i| {
                    if (entry.last_used < oldest_tick) {
                        oldest_tick = entry.last_used;
                        oldest_idx = i;
                    }
                }
                const removed = self.entries.swapRemove(oldest_idx);
                releaseFn(removed.handle);
                self.used_bytes -= removed.byte_size;
            }
        }
    };
}

// ---------------- Unit Tests ----------------

var test_freed_count: usize = 0;
fn mockRelease(h: usize) void {
    _ = h;
    test_freed_count += 1;
}

test "PageCache LRU eviction and fallback selection" {
    test_freed_count = 0;
    const Cache = PageCache(usize, mockRelease);
    var cache = Cache.init(std.testing.allocator, 100);
    defer cache.deinit();

    try cache.put(0, 1000, 1, 40);
    try cache.put(1, 1000, 2, 40);
    // Touch page 0 so page 1 becomes LRU
    try std.testing.expectEqual(@as(?usize, 1), cache.getExact(0, 1000));

    // Adding 40 bytes exceeds 100 -> page 1 (LRU) must be evicted
    try cache.put(0, 2000, 3, 40);
    try std.testing.expectEqual(@as(usize, 1), test_freed_count);
    try std.testing.expectEqual(@as(?usize, null), cache.getExact(1, 1000));
    try std.testing.expectEqual(@as(?usize, 1), cache.getExact(0, 1000));
    try std.testing.expectEqual(@as(?usize, 3), cache.getExact(0, 2000));

    // Fallback for page 0 at target 1600 should pick 2000 (higher res, dist 400 vs 900)
    const fb = cache.getBestFallback(0, 1600).?;
    try std.testing.expectEqual(@as(usize, 3), fb.handle);
    try std.testing.expectEqual(@as(u32, 2000), fb.scale_key);
}

test "PageCache invalidatePage evicts only the target page" {
    test_freed_count = 0;
    const Cache = PageCache(usize, mockRelease);
    var cache = Cache.init(std.testing.allocator, 1000);
    defer cache.deinit();

    try cache.put(0, 1000, 1, 50);
    try cache.put(0, 2000, 2, 70);
    try cache.put(1, 1000, 3, 40);

    cache.invalidatePage(0);
    try std.testing.expectEqual(@as(usize, 2), test_freed_count);
    try std.testing.expectEqual(@as(usize, 1), cache.count());
    try std.testing.expectEqual(@as(usize, 40), cache.used_bytes);
    try std.testing.expectEqual(@as(?usize, null), cache.getExact(0, 1000));
    try std.testing.expectEqual(@as(?usize, null), cache.getExact(0, 2000));
    try std.testing.expectEqual(@as(?usize, 3), cache.getExact(1, 1000));
}
