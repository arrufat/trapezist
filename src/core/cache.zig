const std = @import("std");
const Allocator = std.mem.Allocator;

/// Identity of one rendering: a page (or one tile of it) at a given scale and look.
/// Rotation and dark mode are part of the key, so toggling them back reuses textures.
pub const CacheKey = struct {
    page_index: usize,
    scale_key: u32,
    rotation_deg: u16 = 0,
    dark: bool = false,
    is_tile: bool = false,
    tile_x: u16 = 0,
    tile_y: u16 = 0,

    pub fn tile(self: CacheKey, tile_x: u16, tile_y: u16) CacheKey {
        var k = self;
        k.is_tile = true;
        k.tile_x = tile_x;
        k.tile_y = tile_y;
        return k;
    }

    /// Same page and look (rotation, dark mode), ignoring scale and tile.
    fn sameLook(self: CacheKey, other: CacheKey) bool {
        return self.page_index == other.page_index and
            self.rotation_deg == other.rotation_deg and
            self.dark == other.dark;
    }
};

/// Generic bounded LRU cache for rendered page textures.
/// Parameterized on handle type and release function so it can be unit-tested
/// without GTK/GdkTexture dependencies.
pub fn PageCache(comptime Handle: type, comptime releaseFn: fn (Handle) void) type {
    return struct {
        const Self = @This();

        const none: u32 = std.math.maxInt(u32);

        pub const Entry = struct {
            handle: Handle,
            byte_size: usize,
            /// Doubly-linked LRU indices into `entries` (head = most recently used).
            prev: u32 = none,
            next: u32 = none,
            /// Rendered from content that has since changed; still drawn until replaced, so the
            /// page doesn't flash blank
            stale: bool = false,
        };

        pub const FallbackResult = struct {
            handle: Handle,
            scale_key: u32,
        };

        allocator: Allocator,
        entries: std.AutoArrayHashMapUnmanaged(CacheKey, Entry) = .empty,
        max_bytes: usize,
        used_bytes: usize = 0,
        lru_head: u32 = none,
        lru_tail: u32 = none,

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
            for (self.entries.values()) |entry| {
                releaseFn(entry.handle);
            }
            self.entries.clearRetainingCapacity();
            self.used_bytes = 0;
            self.lru_head = none;
            self.lru_tail = none;
        }

        /// Update the cache byte budget and immediately evict excess LRU entries.
        pub fn setMaxBytes(self: *Self, max_bytes: usize) void {
            self.max_bytes = max_bytes;
            self.evictIfNeeded();
        }

        /// Evict least-recently-used entries until `used_bytes <= target_bytes`
        /// (when 0, clears everything and frees the backing table).
        pub fn trimTo(self: *Self, target_bytes: usize) void {
            if (target_bytes == 0) {
                self.clear();
                self.entries.shrinkAndFree(self.allocator, 0);
                return;
            }
            while (self.used_bytes > target_bytes and self.entries.count() > 0) {
                self.removeAt(self.lru_tail);
            }
        }

        /// Mark every rendering of a page stale (e.g. after editing annotations); still drawn
        /// until replaced
        pub fn invalidatePage(self: *Self, page_index: usize) void {
            for (self.entries.keys(), self.entries.values()) |k, *entry| {
                if (k.page_index == page_index) entry.stale = true;
            }
        }

        /// Mark every rendering stale (e.g. after undo or redo).
        pub fn invalidateAll(self: *Self) void {
            for (self.entries.values()) |*entry| entry.stale = true;
        }

        /// Move page `i`'s renderings to page `map[i]` as stale, dropping them where null; no
        /// map drops all. `map` must not send two pages to one
        pub fn remapPages(self: *Self, map: ?[]const ?usize) void {
            const m = map orelse return self.clear();
            const keys = self.entries.keys();
            const vals = self.entries.values();

            var kept: usize = 0;
            for (keys) |k| {
                if (k.page_index < m.len and m[k.page_index] != null) kept += 1;
            }
            if (kept == 0) return self.clear();

            var moved: std.AutoArrayHashMapUnmanaged(CacheKey, Entry) = .empty;
            moved.ensureTotalCapacity(self.allocator, kept) catch return self.clear();

            // Walk MRU -> LRU so the rebuilt cache keeps its eviction order.
            var new_head: u32 = none;
            var new_tail: u32 = none;
            var cur = self.lru_head;
            while (cur != none) {
                const idx: usize = cur;
                const next = vals[idx].next;
                const k = keys[idx];
                const e = vals[idx];
                const to = if (k.page_index < m.len) m[k.page_index] else null;
                if (to) |p| {
                    var key = k;
                    key.page_index = p;
                    const new_idx: u32 = @intCast(moved.count());
                    moved.putAssumeCapacityNoClobber(key, .{
                        .handle = e.handle,
                        .byte_size = e.byte_size,
                        .prev = new_tail,
                        .next = none,
                        .stale = true,
                    });
                    if (new_tail != none) {
                        moved.values()[new_tail].next = new_idx;
                    } else {
                        new_head = new_idx;
                    }
                    new_tail = new_idx;
                } else {
                    releaseFn(e.handle);
                    self.used_bytes -= e.byte_size;
                }
                cur = next;
            }
            self.entries.deinit(self.allocator);
            self.entries = moved;
            self.lru_head = new_head;
            self.lru_tail = new_tail;
        }

        /// Drop every entry whose `scale_key` is not `keep`, freeing its handle
        pub fn dropOtherScales(self: *Self, keep: u32) void {
            var i: usize = 0;
            while (i < self.entries.count()) {
                if (self.entries.keys()[i].scale_key != keep) self.removeAt(i) else i += 1;
            }
        }

        fn unlink(self: *Self, idx: u32) void {
            const vals = self.entries.values();
            const e = &vals[idx];
            if (e.prev != none) {
                vals[e.prev].next = e.next;
            } else {
                self.lru_head = e.next;
            }
            if (e.next != none) {
                vals[e.next].prev = e.prev;
            } else {
                self.lru_tail = e.prev;
            }
            e.prev = none;
            e.next = none;
        }

        fn pushFront(self: *Self, idx: u32) void {
            const vals = self.entries.values();
            vals[idx].prev = none;
            vals[idx].next = self.lru_head;
            if (self.lru_head != none) {
                vals[self.lru_head].prev = idx;
            } else {
                self.lru_tail = idx;
            }
            self.lru_head = idx;
        }

        fn moveToFront(self: *Self, idx: u32) void {
            if (self.lru_head == idx) return;
            self.unlink(idx);
            self.pushFront(idx);
        }

        fn removeAt(self: *Self, i: usize) void {
            const idx: u32 = @intCast(i);
            const last_idx: u32 = @intCast(self.entries.count() - 1);
            self.unlink(idx);
            const removed = self.entries.values()[i];
            releaseFn(removed.handle);
            self.used_bytes -= removed.byte_size;
            self.entries.swapRemoveAt(i);
            if (idx != last_idx) {
                // `last_idx` was moved into slot `idx`; fix pointers referencing it.
                const vals = self.entries.values();
                const moved = &vals[idx];
                if (moved.prev != none) {
                    vals[moved.prev].next = idx;
                } else {
                    self.lru_head = idx;
                }
                if (moved.next != none) {
                    vals[moved.next].prev = idx;
                } else {
                    self.lru_tail = idx;
                }
            }
        }

        /// O(1) presence check that does not disturb LRU order.
        pub fn contains(self: *const Self, key: CacheKey) bool {
            return self.entries.contains(key);
        }

        /// Whether `key` has an up-to-date rendering; if not, it should be (re-)rendered.
        pub fn hasFresh(self: *const Self, key: CacheKey) bool {
            const entry = self.entries.getPtr(key) orelse return false;
            return !entry.stale;
        }

        /// O(1) exact hit for a full page or a tile, for drawing: it may be stale.
        pub fn get(self: *Self, key: CacheKey) ?Handle {
            const idx = self.entries.getIndex(key) orelse return null;
            self.moveToFront(@intCast(idx));
            return self.entries.values()[idx].handle;
        }

        /// Closest cached full-page scale of `key`'s page and look, preferring higher resolution
        /// on ties, to draw scaled while the target renders
        pub fn getBestFallback(self: *Self, key: CacheKey) ?FallbackResult {
            var best_idx: ?usize = null;
            var best_dist: u64 = std.math.maxInt(u64);

            const keys = self.entries.keys();
            for (keys, 0..) |k, i| {
                if (k.is_tile or !k.sameLook(key)) continue;
                const dist: u64 = if (k.scale_key >= key.scale_key)
                    k.scale_key - key.scale_key
                else
                    (@as(u64, key.scale_key - k.scale_key) * 3) / 2;

                if (dist < best_dist) {
                    best_dist = dist;
                    best_idx = i;
                }
            }

            const idx = best_idx orelse return null;
            self.moveToFront(@intCast(idx));
            return .{
                .handle = self.entries.values()[idx].handle,
                .scale_key = keys[idx].scale_key,
            };
        }

        /// Insert or replace an entry in O(1) amortized time, evicting least-recently-used
        /// entries in O(1) each if over budget.
        pub fn put(self: *Self, key: CacheKey, handle: Handle, byte_size: usize) !void {
            const gop = try self.entries.getOrPut(self.allocator, key);
            const idx: u32 = @intCast(gop.index);
            if (gop.found_existing) {
                releaseFn(gop.value_ptr.handle);
                self.used_bytes -= gop.value_ptr.byte_size;
                gop.value_ptr.handle = handle;
                gop.value_ptr.byte_size = byte_size;
                gop.value_ptr.stale = false;
                self.moveToFront(idx);
            } else {
                gop.value_ptr.* = .{
                    .handle = handle,
                    .byte_size = byte_size,
                    .stale = false,
                };
                self.pushFront(idx);
            }
            self.used_bytes += byte_size;
            self.evictIfNeeded();
        }

        fn evictIfNeeded(self: *Self) void {
            while (self.used_bytes > self.max_bytes and self.entries.count() > 1) {
                self.removeAt(self.lru_tail);
            }
        }
    };
}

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

    try cache.put(.{ .page_index = 0, .scale_key = 1000 }, 1, 40);
    try cache.put(.{ .page_index = 1, .scale_key = 1000 }, 2, 40);
    try std.testing.expectEqual(@as(?usize, 1), cache.get(.{ .page_index = 0, .scale_key = 1000 }));

    try cache.put(.{ .page_index = 0, .scale_key = 2000 }, 3, 40);
    try std.testing.expectEqual(@as(usize, 1), test_freed_count);
    try std.testing.expectEqual(@as(?usize, null), cache.get(.{ .page_index = 1, .scale_key = 1000 }));
    try std.testing.expectEqual(@as(?usize, 1), cache.get(.{ .page_index = 0, .scale_key = 1000 }));
    try std.testing.expectEqual(@as(?usize, 3), cache.get(.{ .page_index = 0, .scale_key = 2000 }));

    const fb = cache.getBestFallback(.{ .page_index = 0, .scale_key = 1600 }).?;
    try std.testing.expectEqual(@as(usize, 3), fb.handle);
    try std.testing.expectEqual(@as(u32, 2000), fb.scale_key);
}

test "PageCache invalidatePage keeps stale renderings drawable until replaced" {
    test_freed_count = 0;
    const Cache = PageCache(usize, mockRelease);
    var cache = Cache.init(std.testing.allocator, 1000);
    defer cache.deinit();

    const p0: CacheKey = .{ .page_index = 0, .scale_key = 1000 };
    const p0_tile = p0.tile(1, 1);
    const p1: CacheKey = .{ .page_index = 1, .scale_key = 1000 };
    try cache.put(p0, 1, 50);
    try cache.put(p0_tile, 2, 70);
    try cache.put(p1, 3, 40);

    cache.invalidatePage(0);
    try std.testing.expect(!cache.hasFresh(p0));
    try std.testing.expect(!cache.hasFresh(p0_tile));
    try std.testing.expect(cache.hasFresh(p1));
    try std.testing.expectEqual(@as(?usize, 1), cache.get(p0));
    try std.testing.expectEqual(@as(?usize, 2), cache.get(p0_tile));
    try std.testing.expectEqual(@as(usize, 1), cache.getBestFallback(p0).?.handle);
    try std.testing.expectEqual(@as(usize, 0), test_freed_count);

    try cache.put(p0, 4, 50);
    try std.testing.expect(cache.hasFresh(p0));
    try std.testing.expectEqual(@as(?usize, 4), cache.get(p0));
    try std.testing.expectEqual(@as(usize, 1), test_freed_count);
    try std.testing.expectEqual(@as(usize, 160), cache.used_bytes);

    cache.invalidateAll();
    try std.testing.expect(!cache.hasFresh(p0));
    try std.testing.expect(!cache.hasFresh(p1));
}

test "PageCache keys include rotation and dark mode" {
    test_freed_count = 0;
    const Cache = PageCache(usize, mockRelease);
    var cache = Cache.init(std.testing.allocator, 1000);
    defer cache.deinit();

    const light: CacheKey = .{ .page_index = 0, .scale_key = 1000 };
    var dark = light;
    dark.dark = true;
    var rotated = light;
    rotated.rotation_deg = 90;

    try cache.put(light, 1, 10);
    try cache.put(dark, 2, 10);
    try std.testing.expectEqual(@as(?usize, 1), cache.get(light));
    try std.testing.expectEqual(@as(?usize, 2), cache.get(dark));
    try std.testing.expectEqual(@as(?usize, null), cache.get(rotated));
    try std.testing.expectEqual(@as(?Cache.FallbackResult, null), cache.getBestFallback(rotated));
    try std.testing.expectEqual(@as(usize, 2), cache.getBestFallback(.{ .page_index = 0, .scale_key = 500, .dark = true }).?.handle);
    try cache.put(rotated.tile(1, 2), 3, 10);
    try std.testing.expectEqual(@as(?usize, 3), cache.get(rotated.tile(1, 2)));
    try std.testing.expectEqual(@as(?Cache.FallbackResult, null), cache.getBestFallback(rotated));
}

test "PageCache remapPages moves renderings with their pages, stale, and drops the rest" {
    test_freed_count = 0;
    const Cache = PageCache(usize, mockRelease);
    var cache = Cache.init(std.testing.allocator, 1000);
    defer cache.deinit();
    try cache.put(.{ .page_index = 0, .scale_key = 1000 }, 10, 10);
    try cache.put(.{ .page_index = 1, .scale_key = 1000 }, 11, 10);
    try cache.put(.{ .page_index = 2, .scale_key = 1000 }, 12, 10);

    cache.remapPages(&.{ 1, null, 0 });
    try std.testing.expectEqual(@as(usize, 1), test_freed_count);
    try std.testing.expectEqual(@as(usize, 20), cache.used_bytes);
    try std.testing.expectEqual(@as(?usize, 12), cache.get(.{ .page_index = 0, .scale_key = 1000 }));
    try std.testing.expectEqual(@as(?usize, 10), cache.get(.{ .page_index = 1, .scale_key = 1000 }));
    try std.testing.expect(!cache.hasFresh(.{ .page_index = 0, .scale_key = 1000 }));

    cache.remapPages(null);
    try std.testing.expectEqual(@as(usize, 0), cache.entries.count());
    try std.testing.expectEqual(@as(usize, 3), test_freed_count);
}

test "PageCache dropOtherScales frees non-matching scales and keeps matching entries" {
    test_freed_count = 0;
    const Cache = PageCache(usize, mockRelease);
    var cache = Cache.init(std.testing.allocator, 1000);
    defer cache.deinit();
    try cache.put(.{ .page_index = 0, .scale_key = 100 }, 1, 10);
    try cache.put(.{ .page_index = 1, .scale_key = 200 }, 2, 20);
    try cache.put(.{ .page_index = 2, .scale_key = 100 }, 3, 30);

    cache.dropOtherScales(100);
    try std.testing.expectEqual(@as(usize, 1), test_freed_count);
    try std.testing.expectEqual(@as(usize, 40), cache.used_bytes);
    try std.testing.expectEqual(@as(?usize, 1), cache.get(.{ .page_index = 0, .scale_key = 100 }));
    try std.testing.expectEqual(@as(?usize, null), cache.get(.{ .page_index = 1, .scale_key = 200 }));
    try std.testing.expectEqual(@as(?usize, 3), cache.get(.{ .page_index = 2, .scale_key = 100 }));
}

test "PageCache O(1) LRU preserves order across swapRemove, remapPages, setMaxBytes, trimTo, and contains" {
    test_freed_count = 0;
    const Cache = PageCache(usize, mockRelease);
    var cache = Cache.init(std.testing.allocator, 100);
    defer cache.deinit();

    const k0: CacheKey = .{ .page_index = 0, .scale_key = 100 };
    const k1: CacheKey = .{ .page_index = 1, .scale_key = 100 };
    const k2: CacheKey = .{ .page_index = 2, .scale_key = 100 };
    const k3: CacheKey = .{ .page_index = 3, .scale_key = 100 };

    try cache.put(k0, 10, 25);
    try cache.put(k1, 11, 25);
    try cache.put(k2, 12, 25);
    try cache.put(k3, 13, 25);
    // LRU order (MRU -> LRU): k3, k2, k1, k0
    // `contains` must not disturb LRU order.
    try std.testing.expect(cache.contains(k0));
    try std.testing.expect(!cache.contains(.{ .page_index = 9, .scale_key = 100 }));

    // Remap dropping k1 (triggers removal in the middle) and shifting indices.
    cache.remapPages(&.{ 0, null, 2, 1 });
    // Now page 0 -> k0 (LRU), page 1 -> k3 (MRU), page 2 -> k2 (mid).
    try std.testing.expectEqual(@as(usize, 1), test_freed_count);
    try std.testing.expectEqual(@as(usize, 75), cache.used_bytes);

    // Lower budget so the oldest (page 0) must be evicted immediately.
    cache.setMaxBytes(50);
    try std.testing.expectEqual(@as(usize, 2), test_freed_count);
    try std.testing.expect(!cache.contains(.{ .page_index = 0, .scale_key = 100 }));
    try std.testing.expect(cache.contains(.{ .page_index = 1, .scale_key = 100 }));
    try std.testing.expect(cache.contains(.{ .page_index = 2, .scale_key = 100 }));

    // Trim down to 25 evicts page 2 (older than page 1).
    cache.trimTo(25);
    try std.testing.expectEqual(@as(usize, 3), test_freed_count);
    try std.testing.expect(!cache.contains(.{ .page_index = 2, .scale_key = 100 }));
    try std.testing.expect(cache.contains(.{ .page_index = 1, .scale_key = 100 }));

    // Trim to 0 empties cache completely (unlike evictIfNeeded which keeps 1).
    cache.trimTo(0);
    try std.testing.expectEqual(@as(usize, 4), test_freed_count);
    try std.testing.expectEqual(@as(usize, 0), cache.used_bytes);
    try std.testing.expectEqual(@as(usize, 0), cache.entries.count());
}
