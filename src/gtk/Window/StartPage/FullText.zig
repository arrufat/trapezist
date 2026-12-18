//! The start page's full-text search: the text searched for in each recent document, a
//! slice at a time on the main thread. Each document opens as its turn comes, on a thread
//! of its own as a book may take long to lay out, and stays open with its matches until
//! the search ends, so a longer query looks again only where the shorter one matched, and
//! a shorter one typed before, as on backspace, is found again at once.
const FullText = @This();

const std = @import("std");
const c = @import("c");

const Document = @import("core").Document;
const Search = @import("core").Search;
const Opener = @import("../Opener.zig");
const ui = @import("../../ui.zig");

/// What MuPDF may keep per document: only text is read
const STORE_BYTES = 8 * 1024 * 1024;
/// Finished searches kept per document, for the queries typed before
const PAST_MAX = 16;
/// Documents kept open, the latest with matches, for the query to be refined
const MAX_OPEN_DOCS = 8;

const Entry = struct {
    path: [:0]u8,
    doc: ?*Document = null,
    /// When it last found matches, by `use_tick`: the oldest is closed first
    last_used: u64 = 0,
    /// Couldn't be opened, as with a password
    failed: bool = false,
    search: Search,
    /// Its search for the query started, and is over
    started: bool = false,
    done: bool = false,
    /// What the search before found, told until this one is done
    last_count: ?usize = null,
    /// Finished searches for queries the current one begins with, oldest first
    past: std.ArrayList(Search) = .empty,

    fn deinit(self: *Entry, allocator: std.mem.Allocator) void {
        for (self.past.items) |*s| s.deinit();
        self.past.deinit(allocator);
        self.search.deinit();
        self.closeDoc();
        allocator.free(self.path);
    }

    fn closeDoc(self: *Entry) void {
        if (self.doc) |d| d.deinit();
        self.doc = null;
    }
};

allocator: std.mem.Allocator,
io: std.Io,
/// In the order searched
entries: std.ArrayList(Entry) = .empty,
query: ?[:0]u8 = null,
options: Search.Options = .{},
/// The first entry not searched yet
next: usize = 0,
use_tick: u64 = 0,
idle: c.guint = 0,
/// The query isn't a valid regular expression
invalid: bool = false,
/// A document being opened, one at a time
opener: ?*Opener = null,
/// The search goes on once `opener` is done
waiting: bool = false,
/// Told as each document is searched, and as the search ends
on_update: *const fn (?*anyopaque) void,
userdata: ?*anyopaque,

pub fn init(allocator: std.mem.Allocator, io: std.Io, on_update: *const fn (?*anyopaque) void, userdata: ?*anyopaque) FullText {
    return .{ .allocator = allocator, .io = io, .on_update = on_update, .userdata = userdata };
}

pub fn deinit(self: *FullText) void {
    if (self.opener) |op| op.cancel();
    self.clear();
    self.entries.deinit(self.allocator);
}

/// Stop, and close the documents
pub fn clear(self: *FullText) void {
    self.stop();
    if (self.entries.items.len > 0) ui.trimHeap();
    for (self.entries.items) |*e| e.deinit(self.allocator);
    self.entries.clearRetainingCapacity();
    if (self.query) |q| self.allocator.free(q);
    self.query = null;
    self.invalid = false;
}

fn stop(self: *FullText) void {
    if (self.idle != 0) _ = c.g_source_remove(self.idle);
    self.idle = 0;
    self.waiting = false;
}

/// Search `paths`, in that order, for `query`; documents already open stay so, and those
/// already searched for it keep their matches
pub fn start(self: *FullText, paths: []const [:0]const u8, query: []const u8, options: Search.Options) !void {
    self.stop();
    var kept: std.ArrayList(Entry) = try .initCapacity(self.allocator, paths.len);
    errdefer {
        for (kept.items) |*e| e.deinit(self.allocator);
        kept.deinit(self.allocator);
    }
    const copy = try self.allocator.dupeSentinel(u8, query, 0);
    errdefer self.allocator.free(copy);
    for (paths) |p| {
        const found = for (self.entries.items, 0..) |e, i| {
            if (std.mem.eql(u8, e.path, p)) break i;
        } else null;
        if (found) |i| {
            kept.appendAssumeCapacity(self.entries.swapRemove(i));
        } else {
            const path = try self.allocator.dupeSentinel(u8, p, 0);
            kept.appendAssumeCapacity(.{ .path = path, .search = .init(self.allocator) });
        }
    }
    // Those no longer searched
    for (self.entries.items) |*e| e.deinit(self.allocator);
    self.entries.deinit(self.allocator);
    self.entries = kept;
    // The same search keeps what it found; only documents new to it are searched
    const same = if (self.query) |q| std.mem.eql(u8, q, query) and std.meta.eql(self.options, options) else false;
    for (self.entries.items) |*e| {
        if (same and e.done) continue;
        if (e.failed) continue;
        const done = e.done;
        if (done) e.last_count = e.search.matches.items.len;
        e.started = false;
        e.done = false;
        self.recall(e, done, query, options);
    }
    if (self.query) |q| self.allocator.free(q);
    self.query = copy;
    self.options = options;
    self.invalid = false;
    self.next = 0;
    self.idle = c.g_idle_add(&onIdle, self);
}

/// Keep `e`'s search, `done` or not, for queries that begin with its own, and take up its
/// finished search for `query` with `options` if it has one
fn recall(self: *FullText, e: *Entry, done: bool, query: []const u8, options: Search.Options) void {
    // Only those `query` begins with may be typed back to
    var i: usize = 0;
    while (i < e.past.items.len) {
        if (std.mem.startsWith(u8, query, e.past.items[i].queryText())) {
            i += 1;
            continue;
        }
        var gone = e.past.orderedRemove(i);
        gone.deinit();
    }
    const prev = e.search.queryText();
    const keep = done and prev.len > 0 and std.mem.startsWith(u8, query, prev);
    const found = for (e.past.items, 0..) |*s, j| {
        if (std.mem.eql(u8, s.queryText(), query) and std.meta.eql(s.options, options)) break j;
    } else null;
    if (found) |j| {
        var search = e.past.orderedRemove(j);
        std.mem.swap(Search, &e.search, &search);
        e.started = true;
        e.done = true;
        if (keep) return self.remember(e, search);
        search.deinit();
    } else if (keep) {
        // A copy, as the search goes on from it, looking again where it matched
        var copy: Search = .init(self.allocator);
        copy.copyFrom(&e.search) catch return copy.deinit();
        self.remember(e, copy);
    }
}

/// Add `search` to `e`'s past ones, which own it
fn remember(self: *FullText, e: *Entry, search: Search) void {
    var s = search;
    if (e.past.items.len == PAST_MAX) {
        var oldest = e.past.orderedRemove(0);
        oldest.deinit();
    }
    e.past.append(self.allocator, s) catch s.deinit();
}

pub fn running(self: *const FullText) bool {
    return self.idle != 0 or self.waiting;
}

/// How many times the document at `path` holds the query; until searched, as many as the
/// search before found, for the cards to stay as they were; null if it never was
pub fn count(self: *const FullText, path: []const u8) ?usize {
    if (self.invalid) return null;
    for (self.entries.items) |e| if (std.mem.eql(u8, e.path, path)) {
        if (e.failed) return null;
        return if (e.done) e.search.matches.items.len else e.last_count;
    };
    return null;
}

/// The finished search of the document at `path` for `query` with `options`, if it has one
pub fn finished(self: *const FullText, path: []const u8, query: []const u8, options: Search.Options) ?*const Search {
    const q = self.query orelse return null;
    if (self.invalid or !std.mem.eql(u8, q, query) or !std.meta.eql(self.options, options)) return null;
    for (self.entries.items) |*e| if (std.mem.eql(u8, e.path, path)) {
        return if (e.done and !e.failed) &e.search else null;
    };
    return null;
}

pub const Progress = struct { searched: usize, total: usize, failed: usize };

pub fn progress(self: *const FullText) Progress {
    var p: Progress = .{ .searched = 0, .total = self.entries.items.len, .failed = 0 };
    for (self.entries.items) |e| {
        if (e.done) p.searched += 1;
        if (e.failed) p.failed += 1;
    }
    return p;
}

fn onIdle(userdata: ?*anyopaque) callconv(.c) c.gboolean {
    const self: *FullText = @ptrCast(@alignCast(userdata orelse return c.G_SOURCE_REMOVE));
    const slice: ui.Slice = .short(self.io);
    const query = self.query orelse "";
    // Told once a slice, however many documents it got done
    var updated = false;
    defer if (updated) self.on_update(self.userdata);
    while (self.next < self.entries.items.len) : (self.next += 1) {
        if (slice.over()) return @intFromBool(c.G_SOURCE_CONTINUE);
        const e = &self.entries.items[self.next];
        if (e.done) continue;
        const doc = e.doc orelse {
            if (self.opener == null) self.open(e.path) catch {
                e.failed = true;
                e.done = true;
                updated = true;
                continue;
            };
            // Back once it's open
            self.idle = 0;
            self.waiting = true;
            return c.G_SOURCE_REMOVE;
        };
        if (!e.started) {
            e.started = true;
            e.search.start(doc.pageCount(), query, 0, self.options) catch {
                e.done = true;
                updated = true;
                continue;
            };
            if (!doc.searchNeedleValid(e.search.needleText(), self.options)) {
                // The same for every document
                self.invalid = true;
                self.idle = 0;
                updated = true;
                return c.G_SOURCE_REMOVE;
            }
        }
        while (e.search.isRunning()) {
            _ = e.search.stepPage(doc);
            if (slice.over()) return @intFromBool(c.G_SOURCE_CONTINUE);
        }
        e.done = true;
        if (e.search.matches.items.len == 0) {
            e.closeDoc();
        } else {
            self.use_tick += 1;
            e.last_used = self.use_tick;
            if (e.doc) |d| d.shrinkMemory();
            self.evictOldDocs(e);
        }
        updated = true;
    }
    self.idle = 0;
    updated = true;
    return c.G_SOURCE_REMOVE;
}

/// Close the oldest document but `keep` when more than `MAX_OPEN_DOCS` are open; one
/// opens at a time, so that is enough
fn evictOldDocs(self: *FullText, keep: *const Entry) void {
    var open_count: usize = 0;
    var oldest: ?*Entry = null;
    for (self.entries.items) |*entry| {
        if (entry.doc == null) continue;
        open_count += 1;
        if (entry == keep) continue;
        if (oldest == null or entry.last_used < oldest.?.last_used) oldest = entry;
    }
    if (open_count > MAX_OPEN_DOCS) if (oldest) |o| o.closeDoc();
}

/// Open the document at `path` on a thread, for `onOpened`
fn open(self: *FullText, path: [:0]const u8) !void {
    self.opener = try .start(self.allocator, self.io, path, STORE_BYTES, onOpened, self);
}

fn onOpened(userdata: ?*anyopaque, path: [:0]const u8, doc: ?*Document) void {
    const self: *FullText = @ptrCast(@alignCast(userdata.?));
    self.opener = null;
    // Still searched; else let go
    const entry = for (self.entries.items) |*e| {
        if (std.mem.eql(u8, e.path, path) and e.doc == null) break e;
    } else null;
    if (entry) |e| {
        if (doc) |d| {
            e.doc = d;
        } else {
            e.failed = true;
            e.done = true;
        }
    } else if (doc) |d| d.deinit();
    if (!self.waiting) return;
    self.waiting = false;
    self.idle = c.g_idle_add(&onIdle, self);
}
