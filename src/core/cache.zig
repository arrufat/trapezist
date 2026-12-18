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

        pub const Entry = struct {
            handle: Handle,
            byte_size: usize,
            last_used: u64,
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
            for (self.entries.values()) |entry| {
                releaseFn(entry.handle);
            }
            self.entries.clearRetainingCapacity();
            self.used_bytes = 0;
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
            var moved: std.AutoArrayHashMapUnmanaged(CacheKey, Entry) = .empty;
            moved.ensureTotalCapacity(self.allocator, self.entries.count()) catch return self.clear();
            for (self.entries.keys(), self.entries.values()) |k, e| {
                const to = if (k.page_index < m.len) m[k.page_index] else null;
                if (to) |p| {
                    var key = k;
                    key.page_index = p;
                    var entry = e;
                    entry.stale = true;
                    moved.putAssumeCapacityNoClobber(key, entry);
                } else {
                    releaseFn(e.handle);
                    self.used_bytes -= e.byte_size;
                }
            }
            self.entries.deinit(self.allocator);
            self.entries = moved;
        }

        /// Drop every entry whose `scale_key` is not `keep`, freeing its handle
        pub fn dropOtherScales(self: *Self, keep: u32) void {
            var i: usize = 0;
            while (i < self.entries.count()) {
                if (self.entries.keys()[i].scale_key != keep) self.removeAt(i) else i += 1;
            }
        }

        fn removeAt(self: *Self, i: usize) void {
            const removed = self.entries.values()[i];
            releaseFn(removed.handle);
            self.used_bytes -= removed.byte_size;
            self.entries.swapRemoveAt(i);
        }

        /// Whether `key` has an up-to-date rendering; if not, it should be (re-)rendered.
        pub fn hasFresh(self: *const Self, key: CacheKey) bool {
            const entry = self.entries.getPtr(key) orelse return false;
            return !entry.stale;
        }

        /// O(1) exact hit for a full page or a tile, for drawing: it may be stale.
        pub fn get(self: *Self, key: CacheKey) ?Handle {
            const entry = self.entries.getPtr(key) orelse return null;
            self.tick += 1;
            entry.last_used = self.tick;
            return entry.handle;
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
            self.tick += 1;
            const vals = self.entries.values();
            vals[idx].last_used = self.tick;
            return .{
                .handle = vals[idx].handle,
                .scale_key = keys[idx].scale_key,
            };
        }

        /// Insert or replace an entry in O(1) amortized time, evicting least-recently-used
        /// entries if over budget.
        pub fn put(self: *Self, key: CacheKey, handle: Handle, byte_size: usize) !void {
            self.tick += 1;
            const gop = try self.entries.getOrPut(self.allocator, key);
            if (gop.found_existing) {
                releaseFn(gop.value_ptr.handle);
                self.used_bytes -= gop.value_ptr.byte_size;
            }
            gop.value_ptr.* = .{
                .handle = handle,
                .byte_size = byte_size,
                .last_used = self.tick,
                .stale = false,
            };
            self.used_bytes += byte_size;
            self.evictIfNeeded();
        }

        fn evictIfNeeded(self: *Self) void {
            while (self.used_bytes > self.max_bytes and self.entries.count() > 1) {
                const vals = self.entries.values();
                const oldest_idx = std.sort.argMin(Entry, vals, {}, struct {
                    fn lessThan(_: void, a: Entry, b: Entry) bool {
                        return a.last_used < b.last_used;
                    }
                }.lessThan).?;
                self.removeAt(oldest_idx);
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

    try cache.put(.{ .page_index = 0, .scale_key = 1000 }, 1, 40);
    try cache.put(.{ .page_index = 1, .scale_key = 1000 }, 2, 40);
    // Touch page 0 so page 1 becomes LRU
    try std.testing.expectEqual(@as(?usize, 1), cache.get(.{ .page_index = 0, .scale_key = 1000 }));

    // Adding 40 bytes exceeds 100 -> page 1 (LRU) must be evicted
    try cache.put(.{ .page_index = 0, .scale_key = 2000 }, 3, 40);
    try std.testing.expectEqual(@as(usize, 1), test_freed_count);
    try std.testing.expectEqual(@as(?usize, null), cache.get(.{ .page_index = 1, .scale_key = 1000 }));
    try std.testing.expectEqual(@as(?usize, 1), cache.get(.{ .page_index = 0, .scale_key = 1000 }));
    try std.testing.expectEqual(@as(?usize, 3), cache.get(.{ .page_index = 0, .scale_key = 2000 }));

    // Fallback for page 0 at target 1600 should pick 2000 (higher res, dist 400 vs 900)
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
    // Page 0 needs re-rendering but still draws; page 1 is untouched
    try std.testing.expect(!cache.hasFresh(p0));
    try std.testing.expect(!cache.hasFresh(p0_tile));
    try std.testing.expect(cache.hasFresh(p1));
    try std.testing.expectEqual(@as(?usize, 1), cache.get(p0));
    try std.testing.expectEqual(@as(?usize, 2), cache.get(p0_tile));
    try std.testing.expectEqual(@as(usize, 1), cache.getBestFallback(p0).?.handle);
    try std.testing.expectEqual(@as(usize, 0), test_freed_count);

    // A fresh rendering replaces the stale one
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
    // Fallbacks never mix looks
    try std.testing.expectEqual(@as(?Cache.FallbackResult, null), cache.getBestFallback(rotated));
    try std.testing.expectEqual(@as(usize, 2), cache.getBestFallback(.{ .page_index = 0, .scale_key = 500, .dark = true }).?.handle);
    // Tiles are separate entries and never used as fallbacks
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

    // Page 0 goes last, page 1 is deleted, page 2 goes first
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
