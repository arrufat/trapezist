//! Every document in the library folders and their subfolders, with what each says of
//! itself, for the start page's collection. The files are what is true: what they say is
//! kept in $XDG_CACHE_HOME/trapezist/collection.ini only to list them at once next time,
//! and read again from any whose size or time changed.
//!
//! One index for the app, on the main thread. A scan walks the folders on a thread of its
//! own, hands what it found over at once, then reads each new or changed document there,
//! drawing its cover, handing those over a few at a time.

const std = @import("std");
const c = @import("c");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const library = @import("core").library;
const async = @import("async.zig");
const covers = @import("covers.zig");
const draw = @import("draw.zig");
const dialogs = @import("dialogs.zig");
const settings = @import("settings.zig");
const ui = @import("ui.zig");
const Document = @import("core").Document;

const log = std.log.scoped(.collection);

pub const Item = struct {
    path: [:0]u8,
    /// Unix seconds
    modified: i64,
    size: u64,
    details: library.Details = .{},
    /// `details` were read; else only its name is known yet
    probed: bool = false,

    pub fn deinit(self: Item, allocator: Allocator) void {
        allocator.free(self.path);
        self.details.deinit(allocator);
    }

    /// What the cards and rows show it as: its title, else its file's name
    pub fn title(self: *const Item) [:0]const u8 {
        return self.details.title orelse ui.basename(self.path);
    }

    pub fn isPdf(self: *const Item) bool {
        return library.isPdf(self.details.format, self.path);
    }
};

/// What changed, as a GListModel tells it
pub const Event = union(enum) {
    /// From `pos`, `removed` items went and `added` came
    splice: struct { pos: u32, removed: u32, added: u32 },
    /// The item at this position has new details, or a new cover
    changed: u32,
    /// Indexing went on, began or ended: see `progress`
    progress,
};

pub const Listener = struct {
    on_event: *const fn (data: ?*anyopaque, event: Event) void,
    data: ?*anyopaque,
};

pub const Progress = struct {
    /// Documents read so far, of `total` to read
    done: u32 = 0,
    total: u32 = 0,
    /// Still walking the folders
    walking: bool = false,
};

var gpa: Allocator = undefined;
var io: Io = undefined;
var started = false;
var cache_loaded = false;
/// `roots` were read from the settings
var roots_read = false;
var items: std.ArrayList(Item) = .empty;
/// Path → position in `items`
var positions: std.StringHashMapUnmanaged(u32) = .empty;
var listeners: std.ArrayList(Listener) = .empty;
var scan: ?*ScanChannel = null;
var rescan_pending = false;
var scanned = false;
var progress_now: Progress = .{};
var writing_now: ?Progress = null;
var roots: [][:0]u8 = &.{};
var save_source: c_uint = 0;

pub fn init(allocator: Allocator, app_io: Io) void {
    gpa = allocator;
    io = app_io;
    started = true;
}

pub fn isLoaded() bool {
    return cache_loaded;
}

pub fn deinit() void {
    if (!started) return;
    if (scan) |s| {
        s.cancelAndWait();
        scan = null;
    }
    if (save_source != 0) {
        _ = c.g_source_remove(save_source);
        save_source = 0;
        saveCache();
    }
    for (items.items) |item| item.deinit(gpa);
    items.deinit(gpa);
    positions.deinit(gpa);
    listeners.deinit(gpa);
    if (roots.len > 0) ui.freePaths(gpa, roots);
    roots = &.{};
    roots_read = false;
    cache_loaded = false;
    started = false;
}

pub fn all() []const Item {
    return items.items;
}

pub fn find(path: []const u8) ?u32 {
    return positions.get(path);
}

/// The item of `path`, if listed
pub fn get(path: []const u8) ?*const Item {
    return &items.items[find(path) orelse return null];
}

fn readRoots() void {
    if (roots.len > 0) ui.freePaths(gpa, roots);
    roots = settings.libraryFolders(gpa) catch &.{};
    roots_read = true;
}

/// The library folders, as last scanned or read
pub fn libraryRoots() []const [:0]const u8 {
    if (started and !roots_read) readRoots();
    return roots;
}

/// The library folder `dir` is in, or is
pub fn rootOf(dir: []const u8) ?[]const u8 {
    for (libraryRoots()) |root| {
        if (std.mem.eql(u8, dir, root) or under(dir, root)) return root;
    }
    return null;
}

/// `path` is inside `dir`, at any depth
pub fn under(path: []const u8, dir: []const u8) bool {
    if (dir.len == 0 or !std.mem.startsWith(u8, path, dir) or path.len <= dir.len) return false;
    return Io.Dir.path.isSep(path[dir.len]) or Io.Dir.path.isSep(dir[dir.len - 1]);
}

pub fn progress() Progress {
    return progress_now;
}

/// How writing details into files goes, if it does
pub fn writing() ?Progress {
    return writing_now;
}

pub fn setWriting(p: ?Progress) void {
    writing_now = p;
    tell(.progress);
}

pub fn indexing() bool {
    return scan != null;
}

pub fn subscribe(listener: Listener) void {
    listeners.append(gpa, listener) catch {};
}

pub fn unsubscribe(data: ?*anyopaque) void {
    var i: usize = 0;
    while (i < listeners.items.len) {
        if (listeners.items[i].data == data) {
            _ = listeners.orderedRemove(i);
        } else i += 1;
    }
}

fn tell(event: Event) void {
    for (listeners.items) |l| l.on_event(l.data, event);
}

/// Scan, unless done since the app started
pub fn ensureScanned() void {
    if (!scanned) rescan();
}

pub fn rescan() void {
    if (!started) return;
    scanned = true;
    readRoots();
    if (scan) |s| {
        rescan_pending = true;
        s.requestCancel();
        return;
    }
    scan = startScan() catch |e| {
        log.warn("can't scan the library: {s}", .{@errorName(e)});
        return;
    };
    progress_now = .{ .walking = true };
    tell(.progress);
}

/// `path`'s details, written into it: listed so at once, without waiting for a scan
pub fn updated(path: []const u8, details: library.Details) void {
    if (!cache_loaded) return details.deinit(gpa);
    const pos = find(path) orelse return details.deinit(gpa);
    const item = setDetails(pos, details);
    if (fileStamp(io, item.path)) |stamp| {
        item.modified = stamp.modified;
        item.size = stamp.size;
    }
    tell(.{ .changed = pos });
    saveCacheSoon();
}

/// `old` moved to `new`, by the app: listed under its new name with what it said
pub fn renamed(old: []const u8, new: []const u8) void {
    if (!cache_loaded) return;
    const pos = find(old) orelse return;
    const item = &items.items[pos];
    const path = gpa.dupeSentinel(u8, new, 0) catch return;
    _ = positions.remove(item.path);
    gpa.free(item.path);
    item.path = path;
    positions.put(gpa, item.path, pos) catch {};
    tell(.{ .splice = .{ .pos = pos, .removed = 1, .added = 1 } });
    saveCacheSoon();
}

const Found = struct {
    path: [:0]u8,
    modified: i64,
    size: u64,
    taken: bool = false,
};

fn applyListing(found: []Found) void {
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    defer seen.deinit(gpa);
    seen.ensureTotalCapacity(gpa, @intCast(found.len)) catch return;
    for (found) |f| seen.putAssumeCapacity(f.path, {});

    // Emit removal runs in reverse index order so earlier splice positions remain valid.
    const Run = struct { pos: u32, removed: u32 };
    var runs: std.ArrayList(Run) = .empty;
    defer runs.deinit(gpa);
    var runs_kept = true;
    const old_len = items.items.len;
    var kept: usize = 0;
    for (items.items, 0..) |item, i| {
        if (seen.contains(item.path)) {
            items.items[kept] = item;
            kept += 1;
            continue;
        }
        _ = positions.remove(item.path);
        item.deinit(gpa);
        if (runs.items.len > 0 and runs.items[runs.items.len - 1].pos + runs.items[runs.items.len - 1].removed == i) {
            runs.items[runs.items.len - 1].removed += 1;
        } else runs.append(gpa, .{ .pos = @intCast(i), .removed = 1 }) catch {
            runs_kept = false;
        };
    }
    if (kept < old_len) {
        items.shrinkRetainingCapacity(kept);
        reindexFrom(0);
        if (runs_kept) {
            var r = runs.items.len;
            while (r > 0) {
                r -= 1;
                tell(.{ .splice = .{ .pos = runs.items[r].pos, .removed = runs.items[r].removed, .added = 0 } });
            }
        } else tell(.{ .splice = .{ .pos = 0, .removed = @intCast(old_len), .added = @intCast(kept) } });
    }

    // Changed: read again, still listed with what it said
    const first_new: u32 = @intCast(items.items.len);
    for (found) |*f| {
        if (positions.get(f.path)) |pos| {
            const item = &items.items[pos];
            if (item.modified != f.modified or item.size != f.size) {
                item.modified = f.modified;
                item.size = f.size;
                item.probed = false;
            }
            continue;
        }
        items.append(gpa, .{ .path = f.path, .modified = f.modified, .size = f.size }) catch continue;
        positions.put(gpa, f.path, @intCast(items.items.len - 1)) catch {
            items.items.len -= 1;
            continue;
        };
        f.taken = true;
    }
    const added: u32 = @intCast(items.items.len - first_new);
    if (added > 0) tell(.{ .splice = .{ .pos = first_new, .removed = 0, .added = added } });
}

fn reindexFrom(start: usize) void {
    for (items.items[start..], start..) |item, pos| {
        if (positions.getPtr(item.path)) |p| p.* = @intCast(pos);
    }
}

fn applyProbe(path: []const u8, details: library.Details) void {
    const pos = find(path) orelse return details.deinit(gpa);
    _ = setDetails(pos, details);
    tell(.{ .changed = pos });
}

/// The item at `pos` says `details`, which it takes
fn setDetails(pos: u32, details: library.Details) *Item {
    const item = &items.items[pos];
    item.details.deinit(gpa);
    item.details = details;
    item.probed = true;
    return item;
}

const Message = union(enum) {
    cached: []Item,
    listing: struct { found: []Found, to_probe: u32 },
    probed: struct { path: [:0]u8, details: library.Details },
};

const ScanChannel = async.BatchChannel(Scan, Message);

const Scan = struct {
    folders: [][:0]u8,
    known: std.StringHashMapUnmanaged(Stamp),
    load_cache: bool,

    fn deinit(allocator: Allocator, self: *Scan) void {
        var keys = self.known.keyIterator();
        while (keys.next()) |k| allocator.free(k.*);
        self.known.deinit(allocator);
        ui.freePaths(allocator, self.folders);
    }

    fn run(self: *Scan, ch: *ScanChannel) void {
        const per_folder = gpa.alloc(std.ArrayList(Found), self.folders.len) catch return;
        for (per_folder) |*list| list.* = .empty;
        defer {
            for (per_folder) |*list| {
                for (list.items) |f| gpa.free(f.path);
                list.deinit(gpa);
            }
            gpa.free(per_folder);
        }

        {
            var walk_group: Io.Group = .init;
            defer walk_group.cancel(io);
            for (self.folders, per_folder) |folder, *list| {
                walk_group.async(io, walk, .{ ch, folder, list, 0 });
            }
            if (self.load_cache and !ch.isCanceled()) {
                var cached = readCache(gpa, io);
                defer {
                    for (cached.items) |item| item.deinit(gpa);
                    cached.deinit(gpa);
                }
                self.known.ensureUnusedCapacity(gpa, @intCast(cached.items.len)) catch {};
                for (cached.items) |item| {
                    if (ch.isCanceled()) break;
                    if (self.known.contains(item.path)) continue;
                    const key = gpa.dupe(u8, item.path) catch continue;
                    self.known.put(gpa, key, .{ .modified = item.modified, .size = item.size }) catch {
                        gpa.free(key);
                        continue;
                    };
                }
                if (!ch.isCanceled()) {
                    if (cached.toOwnedSlice(gpa)) |slice| ch.send(.{ .cached = slice }) else |_| {}
                }
            }
            walk_group.await(io) catch {};
        }

        var found: std.ArrayList(Found) = .empty;
        for (per_folder) |*list| {
            found.appendSlice(gpa, list.items) catch continue;
            list.clearRetainingCapacity();
        }
        // Probe newest files first so recently added documents show metadata soonest.
        std.mem.sort(Found, found.items, {}, struct {
            fn lessThan(_: void, a: Found, b: Found) bool {
                return a.modified > b.modified;
            }
        }.lessThan);
        var to_probe: std.ArrayList([:0]u8) = .empty;
        defer {
            for (to_probe.items) |p| gpa.free(p);
            to_probe.deinit(gpa);
        }
        for (found.items) |f| {
            const known = self.known.get(f.path);
            if (known != null and known.?.modified == f.modified and known.?.size == f.size) continue;
            to_probe.append(gpa, gpa.dupeSentinel(u8, f.path, 0) catch continue) catch {};
        }
        if (ch.isCanceled()) {
            for (found.items) |f| gpa.free(f.path);
            found.deinit(gpa);
            return;
        }
        const listed = found.toOwnedSlice(gpa) catch {
            for (found.items) |f| gpa.free(f.path);
            found.deinit(gpa);
            return;
        };
        ch.send(.{ .listing = .{ .found = listed, .to_probe = @intCast(to_probe.items.len) } });

        for (to_probe.items) |path| {
            if (ch.isCanceled()) return;
            const cover_size: ?library.CoverSize = if (covers.isFresh(io, path, .cover)) null else .{ .w = covers.cover_px.w, .h = covers.cover_px.h };
            const probe = library.probe(gpa, io, path, cover_size) catch |e| {
                log.info("can't read {s}: {s}", .{ path, @errorName(e) });
                ch.send(.{ .probed = .{ .path = gpa.dupeSentinel(u8, path, 0) catch continue, .details = .{} } });
                continue;
            };
            if (probe.cover) |pix| {
                if (draw.textureFromRgba(pix.samples, pix.len, pix.width, pix.height, pix.stride, true, &Document.freeSamples)) |texture| {
                    defer draw.unref(texture);
                    covers.save(io, path, .cover, texture);
                }
            }
            ch.send(.{ .probed = .{ .path = gpa.dupeSentinel(u8, path, 0) catch {
                probe.details.deinit(gpa);
                continue;
            }, .details = probe.details } });
        }
    }
};

fn startScan() !*ScanChannel {
    const folders = try settings.libraryFolders(gpa);
    var s: Scan = .{ .folders = folders, .known = .empty, .load_cache = !cache_loaded };
    errdefer Scan.deinit(gpa, &s);
    try s.known.ensureTotalCapacity(gpa, @intCast(items.items.len));
    for (items.items) |item| {
        if (!item.probed) continue;
        const key = try gpa.dupe(u8, item.path);
        s.known.putAssumeCapacity(key, .{ .modified = item.modified, .size = item.size });
    }
    return ScanChannel.start(gpa, io, s, .{
        .work = &Scan.run,
        .on_batch = &onScanBatch,
        .free_msg = &freeMessage,
        .deinit = &Scan.deinit,
    });
}

/// Cap recursion depth to guard against symlink cycles.
const max_depth = 16;

fn walk(ch: *ScanChannel, folder: [:0]const u8, found: *std.ArrayList(Found), depth: usize) void {
    if (depth > max_depth or ch.isCanceled()) return;
    var dir = Io.Dir.openDirAbsolute(io, folder, .{ .iterate = true }) catch return;
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (ch.isCanceled()) return;
        const name = entry.name;
        if (name.len == 0 or name[0] == '.') continue;
        var path_buf: [Io.Dir.max_path_bytes]u8 = undefined;
        const path = std.fmt.bufPrintSentinel(&path_buf, "{s}{c}{s}", .{ folder, Io.Dir.path.sep, name }, 0) catch continue;
        const known: ?Io.Dir.Stat = if (entry.kind == .unknown) dir.statFile(io, name, .{ .follow_symlinks = false }) catch continue else null;
        switch (if (known) |s| s.kind else entry.kind) {
            .directory => walk(ch, path, found, depth + 1),
            .file => {
                if (!dialogs.isDocumentName(name)) continue;
                const stat = known orelse dir.statFile(io, name, .{ .follow_symlinks = false }) catch continue;
                found.append(gpa, .{
                    .path = gpa.dupeSentinel(u8, path, 0) catch continue,
                    .modified = stat.mtime.toSeconds(),
                    .size = stat.size,
                }) catch continue;
            },
            else => {},
        }
    }
}

fn freeMessage(allocator: Allocator, message: Message) void {
    switch (message) {
        .cached => |list| {
            for (list) |item| item.deinit(allocator);
            allocator.free(list);
        },
        .listing => |l| {
            for (l.found) |f| if (!f.taken) allocator.free(f.path);
            allocator.free(l.found);
        },
        .probed => |p| {
            allocator.free(p.path);
            p.details.deinit(allocator);
        },
    }
}

fn onScanBatch(_: *Scan, messages: []Message, finished: bool) void {
    for (messages) |message| switch (message) {
        .cached => |list| applyCached(list),
        .listing => |l| {
            applyListing(l.found);
            freeMessage(gpa, message);
            progress_now = .{ .total = l.to_probe };
            tell(.progress);
        },
        .probed => |p| {
            applyProbe(p.path, p.details);
            gpa.free(p.path);
            progress_now.done += 1;
        },
    };
    if (progress_now.total > 0) tell(.progress);
    if (!finished) return;

    scan = null;
    progress_now = .{};
    saveCache();
    ui.trimHeap();
    tell(.progress);
    if (rescan_pending) {
        rescan_pending = false;
        rescan();
    }
}

const cache_version = 2;

/// Last-modified timestamp of `collection.ini` in microseconds, or 0 if absent.
pub fn cacheVersion(app_io: Io) i64 {
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    return covers.modified(app_io, ui.paths.collectionCache(&buf) orelse return 0) orelse 0;
}

/// Read all cached collection items from `collection.ini`, or an empty list if absent/stale.
pub fn readCache(allocator: Allocator, app_io: Io) std.ArrayList(Item) {
    var out: std.ArrayList(Item) = .empty;
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const path = ui.paths.collectionCache(&buf) orelse return out;
    const kf = c.g_key_file_new() orelse return out;
    defer c.g_key_file_free(kf);
    if (!ui.loadKeyFile(app_io, kf, path, .limited(64 << 20))) return out;
    if (c.g_key_file_get_integer(kf, "Collection", "version", null) != cache_version) return out;
    var n_groups: usize = 0;
    const groups = c.g_key_file_get_groups(kf, &n_groups) orelse return out;
    defer c.g_strfreev(groups);
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    defer seen.deinit(allocator);
    out.ensureTotalCapacity(allocator, n_groups) catch {};
    seen.ensureTotalCapacity(allocator, @intCast(n_groups)) catch {};
    for (groups[0..n_groups]) |group_opt| {
        const group = group_opt orelse continue;
        const doc_path = ui.keyFileString(allocator, kf, group, "path") orelse continue;
        if (seen.contains(doc_path)) {
            allocator.free(doc_path);
            continue;
        }
        var item: Item = .{
            .path = doc_path,
            .modified = c.g_key_file_get_int64(kf, group, "modified", null),
            .size = @intCast(@max(c.g_key_file_get_int64(kf, group, "size", null), 0)),
            .probed = true,
            .details = .{
                .format = ui.keyFileString(allocator, kf, group, "format"),
                .title = ui.keyFileString(allocator, kf, group, "title"),
                .author = ui.keyFileString(allocator, kf, group, "author"),
                .subject = ui.keyFileString(allocator, kf, group, "subject"),
                .keywords = ui.keyFileString(allocator, kf, group, "keywords"),
                .pages = @intCast(@max(c.g_key_file_get_integer(kf, group, "pages", null), 0)),
                .locked = c.g_key_file_get_boolean(kf, group, "locked", null) != 0,
                .writable = c.g_key_file_get_boolean(kf, group, "writable", null) != 0,
                .signed = c.g_key_file_get_boolean(kf, group, "signed", null) != 0,
            },
        };
        const year = c.g_key_file_get_integer(kf, group, "year", null);
        if (year > 0 and year < std.math.maxInt(u16)) item.details.year = @intCast(year);
        out.append(allocator, item) catch {
            item.deinit(allocator);
            break;
        };
        seen.put(allocator, item.path, {}) catch {
            _ = out.pop();
            item.deinit(allocator);
            break;
        };
    }
    return out;
}

fn applyCached(cached: []Item) void {
    defer gpa.free(cached);
    cache_loaded = true;
    const first = items.items.len;
    items.ensureUnusedCapacity(gpa, cached.len) catch {};
    positions.ensureUnusedCapacity(gpa, @intCast(cached.len)) catch {};
    for (cached) |item| {
        if (positions.contains(item.path)) {
            item.deinit(gpa);
            continue;
        }
        items.append(gpa, item) catch {
            item.deinit(gpa);
            continue;
        };
        positions.put(gpa, item.path, @intCast(items.items.len - 1)) catch {
            _ = items.pop();
            item.deinit(gpa);
        };
    }
    if (items.items.len > first) {
        tell(.{ .splice = .{ .pos = @intCast(first), .removed = 0, .added = @intCast(items.items.len - first) } });
    }
}

/// Saved once the main loop is idle, as many change at once
fn saveCacheSoon() void {
    if (save_source == 0) save_source = c.g_idle_add(&onSaveIdle, null);
}

fn onSaveIdle(_: ?*anyopaque) callconv(.c) c.gboolean {
    save_source = 0;
    saveCache();
    return 0;
}

fn saveCache() void {
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const path = ui.paths.collectionCache(&buf) orelse return;
    const kf = c.g_key_file_new().?;
    defer c.g_key_file_free(kf);
    c.g_key_file_set_integer(kf, "Collection", "version", cache_version);
    var n: usize = 0;
    for (items.items) |item| {
        if (!item.probed) continue;
        var group_buf: [32]u8 = undefined;
        const group = std.fmt.bufPrintSentinel(&group_buf, "Document {d}", .{n}, 0) catch continue;
        n += 1;
        const d = item.details;
        c.g_key_file_set_string(kf, group.ptr, "path", item.path.ptr);
        c.g_key_file_set_int64(kf, group.ptr, "modified", item.modified);
        c.g_key_file_set_int64(kf, group.ptr, "size", @intCast(item.size));
        inline for (.{ "format", "title", "author", "subject", "keywords" }) |key| {
            if (@field(d, key)) |v| c.g_key_file_set_string(kf, group.ptr, key, v.ptr);
        }
        if (d.year) |y| c.g_key_file_set_integer(kf, group.ptr, "year", y);
        c.g_key_file_set_integer(kf, group.ptr, "pages", @intCast(@min(d.pages, std.math.maxInt(c_int))));
        if (d.locked) c.g_key_file_set_boolean(kf, group.ptr, "locked", 1);
        if (d.writable) c.g_key_file_set_boolean(kf, group.ptr, "writable", 1);
        if (d.signed) c.g_key_file_set_boolean(kf, group.ptr, "signed", 1);
    }
    _ = ui.saveKeyFile(io, kf, path);
}

const Stamp = ui.FileStamp;
const fileStamp = ui.fileStamp;
