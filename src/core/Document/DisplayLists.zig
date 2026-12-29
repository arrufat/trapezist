//! Display lists of recently drawn pages, least recently used dropped first; shared by
//! the threads drawing them
const DisplayLists = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const mc = @import("mupdf_c");
const mupdf = @import("../mupdf.zig");

const max = 12;

const Entry = struct {
    page_index: usize,
    dl: *mc.fz_display_list,
    last_used: u64,
};

allocator: Allocator,
io: Io,
mutex: Io.Mutex = .init,
entries: std.ArrayList(Entry) = .empty,
tick: u64 = 0,
/// Pages with a list being built
building: std.ArrayList(usize) = .empty,
/// Signalled when a build finishes
built: Io.Condition = .init,
/// Bumped on each drop; builds started before are not kept
epoch: u64 = 0,

pub fn deinit(self: *DisplayLists, ctx: *mupdf.Ctx) void {
    for (self.entries.items) |e| mupdf.dropDisplayList(ctx, e.dl);
    self.entries.deinit(self.allocator);
    self.building.deinit(self.allocator);
}

/// A new reference to the page's list, if kept
pub fn get(self: *DisplayLists, ctx: *mupdf.Ctx, page_index: usize) ?*mc.fz_display_list {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    const e = self.find(page_index) orelse return null;
    return mupdf.keepDisplayList(ctx, e.dl);
}

pub fn has(self: *DisplayLists, page_index: usize) bool {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    return self.find(page_index) != null;
}

/// The page's list, built with `builder.build(ctx, page_index)` and kept if not
/// already; concurrent requests for one page share a single build. Caller drops it
pub fn acquire(self: *DisplayLists, ctx: *mupdf.Ctx, page_index: usize, builder: anytype) ?*mc.fz_display_list {
    self.mutex.lockUncancelable(self.io);
    while (true) {
        if (self.find(page_index)) |e| {
            const kept = mupdf.keepDisplayList(ctx, e.dl);
            self.mutex.unlock(self.io);
            return kept;
        }
        if (std.mem.findScalar(usize, self.building.items, page_index) == null) break;
        self.built.waitUncancelable(self.io, &self.mutex);
    }
    const claimed = if (self.building.append(self.allocator, page_index)) true else |_| false;
    const epoch = self.epoch;
    self.mutex.unlock(self.io);

    const created = builder.build(ctx, page_index);

    var evicted: ?*mc.fz_display_list = null;
    {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (claimed) {
            if (std.mem.findScalar(usize, self.building.items, page_index)) |i| _ = self.building.swapRemove(i);
            self.built.broadcast(self.io);
        }
        const dl = created orelse return null;
        if (epoch == self.epoch and self.find(page_index) == null) evicted = self.keep(ctx, page_index, dl);
    }
    if (evicted) |e| mupdf.dropDisplayList(ctx, e);
    return created;
}

/// Null drops all pages
pub fn drop(self: *DisplayLists, ctx: *mupdf.Ctx, page_index: ?usize) void {
    self.remap(ctx, struct {
        page: ?usize,
        pub fn to(only: @This(), from: usize) ?usize {
            return if (only.page == null or only.page == from) null else from;
        }
    }{ .page = page_index });
}

/// Drop the least-recently-used cached lists until at most `keep_max` remain;
/// `0` drops all and releases the list buffer capacity.
pub fn trim(self: *DisplayLists, ctx: *mupdf.Ctx, keep_max: usize) void {
    var dropped: [max]*mc.fz_display_list = undefined;
    var dropped_count: usize = 0;
    {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (keep_max == 0) self.epoch += 1;
        while (self.entries.items.len > keep_max) {
            const oldest = std.sort.argMin(Entry, self.entries.items, {}, struct {
                fn lessThan(_: void, a: Entry, b: Entry) bool {
                    return a.last_used < b.last_used;
                }
            }.lessThan).?;
            const dl = self.entries.swapRemove(oldest).dl;
            if (dropped_count < dropped.len) {
                dropped[dropped_count] = dl;
                dropped_count += 1;
            } else {
                mupdf.dropDisplayList(ctx, dl);
            }
        }
        if (keep_max == 0) self.entries.clearAndFree(self.allocator);
    }
    for (dropped[0..dropped_count]) |dl| mupdf.dropDisplayList(ctx, dl);
}

/// Move each list to page `map.to(page)`, dropping those it gives null
pub fn remap(self: *DisplayLists, ctx: *mupdf.Ctx, map: anytype) void {
    var dropped: [max]*mc.fz_display_list = undefined;
    var dropped_count: usize = 0;
    {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.epoch += 1;
        var i: usize = 0;
        while (i < self.entries.items.len) {
            const e = &self.entries.items[i];
            if (map.to(e.page_index)) |p| {
                e.page_index = p;
                i += 1;
            } else {
                const dl = self.entries.swapRemove(i).dl;
                if (dropped_count < dropped.len) {
                    dropped[dropped_count] = dl;
                    dropped_count += 1;
                } else {
                    mupdf.dropDisplayList(ctx, dl);
                }
            }
        }
    }
    for (dropped[0..dropped_count]) |dl| mupdf.dropDisplayList(ctx, dl);
}

/// Marks it most recently used. Requires the mutex
fn find(self: *DisplayLists, page_index: usize) ?*Entry {
    for (self.entries.items) |*e| if (e.page_index == page_index) {
        self.tick += 1;
        e.last_used = self.tick;
        return e;
    };
    return null;
}

/// Adds a reference, returning an evicted list to drop outside the mutex. Requires the mutex
fn keep(self: *DisplayLists, ctx: *mupdf.Ctx, page_index: usize, dl: *mc.fz_display_list) ?*mc.fz_display_list {
    var evicted: ?*mc.fz_display_list = null;
    if (self.entries.items.len >= max) {
        const oldest = std.sort.argMin(Entry, self.entries.items, {}, struct {
            fn lessThan(_: void, a: Entry, b: Entry) bool {
                return a.last_used < b.last_used;
            }
        }.lessThan).?;
        evicted = self.entries.swapRemove(oldest).dl;
    }
    const ref = mupdf.keepDisplayList(ctx, dl) orelse return evicted;
    self.tick += 1;
    self.entries.append(self.allocator, .{ .page_index = page_index, .dl = ref, .last_used = self.tick }) catch
        mupdf.dropDisplayList(ctx, ref);
    return evicted;
}
