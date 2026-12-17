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

    fn deinit(self: Item, allocator: Allocator) void {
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
var items: std.ArrayList(Item) = .empty;
/// Path → position in `items`
var positions: std.StringHashMapUnmanaged(u32) = .empty;
var listeners: std.ArrayList(Listener) = .empty;
var scan: ?*Scan = null;
/// A scan was asked for while one ran
var rescan_pending = false;
/// Scanned since the app started
var scanned = false;
var progress_now: Progress = .{};
/// Details being written into files, if any
var writing_now: ?Progress = null;
/// The library folders, as last scanned or read
var roots: [][:0]u8 = &.{};
/// The idle that saves the cache, if one is queued
var save_source: c_uint = 0;

/// Before any window; lists what was found last time
pub fn init(allocator: Allocator, app_io: Io) void {
    gpa = allocator;
    io = app_io;
    started = true;
    readRoots();
    loadCache();
}

/// Stop scanning, and keep what was found
pub fn deinit() void {
    if (!started) return;
    if (scan) |s| {
        s.cancel.set(io);
        s.finish();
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
    if (roots.len > 0) settings.freeFolders(gpa, roots);
    roots = &.{};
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
    if (roots.len > 0) settings.freeFolders(gpa, roots);
    roots = settings.libraryFolders(gpa) catch &.{};
}

/// The library folders, as last scanned or read
pub fn libraryRoots() []const [:0]const u8 {
    return roots;
}

/// The library folder `dir` is in, or is
pub fn rootOf(dir: []const u8) ?[]const u8 {
    for (roots) |root| {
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

/// Walk the folders again, for new, changed and gone documents
pub fn rescan() void {
    if (!started) return;
    scanned = true;
    readRoots();
    if (scan) |s| {
        rescan_pending = true;
        s.cancel.set(io);
        return;
    }
    scan = Scan.start() catch |e| {
        log.warn("can't scan the library: {s}", .{@errorName(e)});
        return;
    };
    progress_now = .{ .walking = true };
    tell(.progress);
}

/// `path`'s details, written into it: listed so at once, without waiting for a scan
pub fn updated(path: []const u8, details: library.Details) void {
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
    const pos = find(old) orelse return;
    const item = &items.items[pos];
    const path = gpa.dupeSentinel(u8, new, 0) catch return;
    _ = positions.remove(item.path);
    gpa.free(item.path);
    item.path = path;
    positions.put(gpa, item.path, pos) catch {};
    // Listed again under its new path
    tell(.{ .splice = .{ .pos = pos, .removed = 1, .added = 1 } });
    saveCacheSoon();
}

// ---- Merging what a scan found ----

const Found = struct {
    path: [:0]u8,
    modified: i64,
    size: u64,
    /// `path` went to an item
    taken: bool = false,
};

/// The folders were walked: what isn't there any more goes, what's new comes, and what
/// changed is read again
fn applyListing(found: []Found) void {
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    defer seen.deinit(gpa);
    seen.ensureTotalCapacity(gpa, @intCast(found.len)) catch return;
    for (found) |f| seen.putAssumeCapacity(f.path, {});

    // Gone, in one pass, told as runs from the end so the positions before stay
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

// ---- The scan, on its thread ----

const Message = union(enum) {
    /// Every document in the folders, owned, and how many of them will be read
    listing: struct { found: []Found, to_probe: u32 },
    probed: struct { path: [:0]u8, details: library.Details },
    done,
};

const Scan = struct {
    folders: [][:0]u8,
    /// Path → when it was last read, and its size then; keys owned
    known: std.StringHashMapUnmanaged(Stamp),
    cancel: Io.Event = .unset,
    mutex: Io.Mutex = .init,
    /// Handed over on the main thread
    messages: std.ArrayList(Message) = .empty,
    /// The idle that hands them over, if one is queued
    idle: c_uint = 0,
    future: Io.Future(void) = undefined,
    joined: bool = false,

    fn start() !*Scan {
        const self = try gpa.create(Scan);
        errdefer gpa.destroy(self);
        const folders = try settings.libraryFolders(gpa);
        errdefer settings.freeFolders(gpa, folders);
        self.* = .{ .folders = folders, .known = .empty };
        errdefer self.freeKnown();
        try self.known.ensureTotalCapacity(gpa, @intCast(items.items.len));
        for (items.items) |item| {
            if (!item.probed) continue;
            const key = try gpa.dupe(u8, item.path);
            self.known.putAssumeCapacity(key, .{ .modified = item.modified, .size = item.size });
        }
        self.future = try io.concurrent(run, .{self});
        return self;
    }

    /// Wait for the task and free all, nothing more handed over
    fn finish(self: *Scan) void {
        if (!self.joined) self.future.cancel(io);
        self.mutex.lockUncancelable(io);
        if (self.idle != 0) _ = c.g_source_remove(self.idle);
        self.idle = 0;
        self.mutex.unlock(io);
        for (self.messages.items) |m| freeMessage(m);
        self.messages.deinit(gpa);
        self.freeKnown();
        settings.freeFolders(gpa, self.folders);
        gpa.destroy(self);
    }

    fn freeKnown(self: *Scan) void {
        var keys = self.known.keyIterator();
        while (keys.next()) |k| gpa.free(k.*);
        self.known.deinit(gpa);
    }

    fn post(self: *Scan, message: Message) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.messages.append(gpa, message) catch return freeMessage(message);
        if (self.idle == 0) self.idle = c.g_idle_add_full(c.G_PRIORITY_DEFAULT_IDLE, &drain, self, null);
    }

    fn cancelled(self: *Scan) bool {
        return self.cancel.isSet();
    }

    fn run(self: *Scan) void {
        defer self.post(.done);
        var found: std.ArrayList(Found) = .empty;
        for (self.folders) |folder| {
            if (self.cancelled()) break;
            walk(self, folder, &found, 0);
        }
        // Read the new and changed ones first in the order listed, newest first, so that
        // what was just added shows soonest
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
        if (self.cancelled()) {
            for (found.items) |f| gpa.free(f.path);
            found.deinit(gpa);
            return;
        }
        const listed = found.toOwnedSlice(gpa) catch {
            for (found.items) |f| gpa.free(f.path);
            found.deinit(gpa);
            return;
        };
        self.post(.{ .listing = .{ .found = listed, .to_probe = @intCast(to_probe.items.len) } });

        for (to_probe.items) |path| {
            if (self.cancelled()) return;
            const probe = library.probe(gpa, io, path, .{ .w = covers.cover_px.w, .h = covers.cover_px.h }) catch |e| {
                log.info("can't read {s}: {s}", .{ path, @errorName(e) });
                self.post(.{ .probed = .{ .path = gpa.dupeSentinel(u8, path, 0) catch continue, .details = .{} } });
                continue;
            };
            if (probe.cover) |pix| {
                // The texture takes the pixels
                if (draw.textureFromRgba(pix.samples, pix.len, pix.width, pix.height, pix.stride, true, &Document.freeSamples)) |texture| {
                    defer draw.unref(texture);
                    covers.save(io, path, .cover, texture);
                }
            }
            self.post(.{ .probed = .{ .path = gpa.dupeSentinel(u8, path, 0) catch {
                probe.details.deinit(gpa);
                continue;
            }, .details = probe.details } });
        }
    }
};

/// Folders this deep and deeper are left alone, as a link loop could go on forever
const max_depth = 16;

fn walk(scan_: *Scan, folder: [:0]const u8, found: *std.ArrayList(Found), depth: usize) void {
    if (depth > max_depth or scan_.cancelled()) return;
    var dir = Io.Dir.openDirAbsolute(io, folder, .{ .iterate = true }) catch return;
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (scan_.cancelled()) return;
        const name = entry.name;
        if (name.len == 0 or name[0] == '.') continue;
        var path_buf: [Io.Dir.max_path_bytes]u8 = undefined;
        const path = std.fmt.bufPrintSentinel(&path_buf, "{s}{c}{s}", .{ folder, Io.Dir.path.sep, name }, 0) catch continue;
        switch (entry.kind) {
            .directory => walk(scan_, path, found, depth + 1),
            .file => {
                if (!dialogs.isDocumentName(name)) continue;
                const stat = dir.statFile(io, name, .{ .follow_symlinks = false }) catch continue;
                found.append(gpa, .{
                    .path = gpa.dupeSentinel(u8, path, 0) catch continue,
                    .modified = stat.mtime.toSeconds(),
                    .size = stat.size,
                }) catch continue;
            },
            .unknown => {
                const stat = dir.statFile(io, name, .{ .follow_symlinks = false }) catch continue;
                switch (stat.kind) {
                    .directory => walk(scan_, path, found, depth + 1),
                    .file => {
                        if (!dialogs.isDocumentName(name)) continue;
                        found.append(gpa, .{
                            .path = gpa.dupeSentinel(u8, path, 0) catch continue,
                            .modified = stat.mtime.toSeconds(),
                            .size = stat.size,
                        }) catch continue;
                    },
                    else => {},
                }
            },
            else => {},
        }
    }
}

fn freeMessage(message: Message) void {
    switch (message) {
        .listing => |l| {
            for (l.found) |f| if (!f.taken) gpa.free(f.path);
            gpa.free(l.found);
        },
        .probed => |p| {
            gpa.free(p.path);
            p.details.deinit(gpa);
        },
        .done => {},
    }
}

/// On the main thread
fn drain(data: ?*anyopaque) callconv(.c) c.gboolean {
    const self: *Scan = @ptrCast(@alignCast(data orelse return 0));
    self.mutex.lockUncancelable(io);
    self.idle = 0;
    const messages = self.messages;
    self.messages = .empty;
    self.mutex.unlock(io);
    defer {
        var m = messages;
        m.deinit(gpa);
    }

    var done = false;
    for (messages.items) |message| switch (message) {
        .listing => |l| {
            // The known paths borrowed from `items` are no longer looked at
            applyListing(l.found);
            freeMessage(message);
            progress_now = .{ .total = l.to_probe };
            tell(.progress);
        },
        .probed => |p| {
            applyProbe(p.path, p.details);
            gpa.free(p.path);
            progress_now.done += 1;
        },
        .done => done = true,
    };
    if (progress_now.total > 0) tell(.progress);
    if (!done) return 0;

    self.joined = true;
    self.future.await(io);
    scan = null;
    self.finish();
    progress_now = .{};
    saveCache();
    tell(.progress);
    if (rescan_pending) {
        rescan_pending = false;
        rescan();
    }
    return 0;
}

// ---- What was found, kept for next time ----

fn cachePath(buf: []u8) ?[:0]const u8 {
    return std.fmt.bufPrintSentinel(buf, "{s}/trapezist/collection.ini", .{std.mem.span(c.g_get_user_cache_dir())}, 0) catch null;
}

/// Raised when what a probe reads changes, so documents read before are read again
const cache_version = 2;

fn loadCache() void {
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const path = cachePath(&buf) orelse return;
    const bytes = Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(64 << 20)) catch return;
    defer gpa.free(bytes);
    const kf = c.g_key_file_new().?;
    defer c.g_key_file_free(kf);
    if (c.g_key_file_load_from_data(kf, bytes.ptr, bytes.len, c.G_KEY_FILE_NONE, null) == 0) return;
    if (c.g_key_file_get_integer(kf, "Collection", "version", null) != cache_version) return;
    var n_groups: usize = 0;
    const groups = c.g_key_file_get_groups(kf, &n_groups) orelse return;
    defer c.g_strfreev(groups);
    for (groups[0..n_groups]) |group_opt| {
        const group = group_opt orelse continue;
        const doc_path = readString(kf, group, "path") orelse continue;
        if (positions.contains(doc_path)) {
            gpa.free(doc_path);
            continue;
        }
        var item: Item = .{
            .path = doc_path,
            .modified = c.g_key_file_get_int64(kf, group, "modified", null),
            .size = @intCast(@max(c.g_key_file_get_int64(kf, group, "size", null), 0)),
            .probed = true,
            .details = .{
                .format = readString(kf, group, "format"),
                .title = readString(kf, group, "title"),
                .author = readString(kf, group, "author"),
                .subject = readString(kf, group, "subject"),
                .keywords = readString(kf, group, "keywords"),
                .pages = @intCast(@max(c.g_key_file_get_integer(kf, group, "pages", null), 0)),
                .locked = c.g_key_file_get_boolean(kf, group, "locked", null) != 0,
                .writable = c.g_key_file_get_boolean(kf, group, "writable", null) != 0,
                .signed = c.g_key_file_get_boolean(kf, group, "signed", null) != 0,
            },
        };
        const year = c.g_key_file_get_integer(kf, group, "year", null);
        if (year > 0 and year < std.math.maxInt(u16)) item.details.year = @intCast(year);
        items.append(gpa, item) catch {
            item.deinit(gpa);
            break;
        };
        positions.put(gpa, item.path, @intCast(items.items.len - 1)) catch {
            items.items.len -= 1;
            item.deinit(gpa);
            break;
        };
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
    const path = cachePath(&buf) orelse return;
    if (!ui.makeParentDir(io, path)) return;
    const kf = c.g_key_file_new().?;
    defer c.g_key_file_free(kf);
    c.g_key_file_set_integer(kf, "Collection", "version", cache_version);
    var n: usize = 0;
    for (items.items) |item| {
        // Read again next time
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
    var len: usize = 0;
    const data = c.g_key_file_to_data(kf, &len, null) orelse return;
    defer c.g_free(data);
    _ = ui.writeFile(io, path, data[0..len]);
}

fn readString(kf: *c.GKeyFile, group: [*:0]const u8, key: [*:0]const u8) ?[:0]u8 {
    return ui.keyFileString(gpa, kf, group, key);
}

const Stamp = ui.FileStamp;
const fileStamp = ui.fileStamp;
