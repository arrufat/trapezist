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
        if (self.details.format) |f| return std.ascii.startsWithIgnoreCase(f, "PDF");
        return std.ascii.endsWithIgnoreCase(self.path, ".pdf");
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
        s.cancel.store(true, .release);
        s.finish();
        scan = null;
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
        if (!std.mem.startsWith(u8, dir, root)) continue;
        if (dir.len == root.len or std.fs.path.isSep(dir[root.len]) or (root.len > 0 and std.fs.path.isSep(root[root.len - 1]))) return root;
    }
    return null;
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
        s.cancel.store(true, .release);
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
    const item = &items.items[pos];
    item.details.deinit(gpa);
    item.details = details;
    item.probed = true;
    if (fileStamp(item.path)) |stamp| {
        item.modified = stamp.modified;
        item.size = stamp.size;
    }
    tell(.{ .changed = pos });
    saveCache();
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
    saveCache();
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

    // Gone, from the end so positions before stay
    var i: usize = items.items.len;
    while (i > 0) {
        i -= 1;
        if (seen.contains(items.items[i].path)) continue;
        const item = items.orderedRemove(i);
        _ = positions.remove(item.path);
        item.deinit(gpa);
        reindexFrom(i);
        tell(.{ .splice = .{ .pos = @intCast(i), .removed = 1, .added = 0 } });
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
    const item = &items.items[pos];
    item.details.deinit(gpa);
    item.details = details;
    item.probed = true;
    tell(.{ .changed = pos });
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
    cancel: std.atomic.Value(bool) = .init(false),
    mutex: Io.Mutex = .init,
    /// Handed over on the main thread
    messages: std.ArrayList(Message) = .empty,
    /// The idle that hands them over, if one is queued
    idle: c_uint = 0,
    thread: std.Thread = undefined,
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
        self.thread = try std.Thread.spawn(.{}, run, .{self});
        return self;
    }

    /// Wait for the thread and free all, nothing more handed over
    fn finish(self: *Scan) void {
        if (!self.joined) self.thread.join();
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
        return self.cancel.load(.acquire);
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
                    covers.save(path, .cover, texture);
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
    const dir = c.g_file_new_for_path(folder.ptr) orelse return;
    defer c.g_object_unref(dir);
    const attributes = "standard::name,standard::type,standard::is-hidden,standard::size,time::modified";
    const children = c.g_file_enumerate_children(dir, attributes, c.G_FILE_QUERY_INFO_NOFOLLOW_SYMLINKS, null, null) orelse return;
    defer c.g_object_unref(children);
    while (c.g_file_enumerator_next_file(children, null, null)) |info| {
        defer c.g_object_unref(info);
        if (scan_.cancelled()) return;
        if (c.g_file_info_get_is_hidden(info) != 0) continue;
        const name = std.mem.span(c.g_file_info_get_name(info) orelse continue);
        var path_buf: [std.fs.max_path_bytes]u8 = undefined;
        const path = std.fmt.bufPrintSentinel(&path_buf, "{s}{c}{s}", .{ folder, std.fs.path.sep, name }, 0) catch continue;
        switch (c.g_file_info_get_file_type(info)) {
            c.G_FILE_TYPE_DIRECTORY => walk(scan_, path, found, depth + 1),
            c.G_FILE_TYPE_REGULAR => {
                if (!dialogs.isDocumentName(name)) continue;
                const time = c.g_file_info_get_modification_date_time(info);
                defer if (time) |t| c.g_date_time_unref(t);
                found.append(gpa, .{
                    .path = gpa.dupeSentinel(u8, path, 0) catch continue,
                    .modified = if (time) |t| c.g_date_time_to_unix(t) else 0,
                    .size = @intCast(@max(c.g_file_info_get_size(info), 0)),
                }) catch continue;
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
    self.thread.join();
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

/// Raised when what a probe reads changes, so documents read before are read again: 2, as
/// EPUBs' and CBZs' details became writable and an EPUB's description its subject
const cache_version = 2;

fn loadCache() void {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = cachePath(&buf) orelse return;
    const kf = c.g_key_file_new().?;
    defer c.g_key_file_free(kf);
    if (c.g_key_file_load_from_file(kf, path.ptr, c.G_KEY_FILE_NONE, null) == 0) return;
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

fn saveCache() void {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = cachePath(&buf) orelse return;
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = std.fmt.bufPrintSentinel(&dir_buf, "{s}", .{std.fs.path.dirname(path) orelse return}, 0) catch return;
    if (c.g_mkdir_with_parents(dir.ptr, 0o700) != 0) return;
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
    _ = c.g_key_file_save_to_file(kf, path.ptr, null);
}

fn readString(kf: *c.GKeyFile, group: [*:0]const u8, key: [*:0]const u8) ?[:0]u8 {
    const v = c.g_key_file_get_string(kf, group, key, null) orelse return null;
    defer c.g_free(v);
    const span = std.mem.span(v);
    if (span.len == 0) return null;
    return gpa.dupeSentinel(u8, span, 0) catch null;
}

const Stamp = struct { modified: i64, size: u64 };

fn fileStamp(path: [:0]const u8) ?Stamp {
    const file = c.g_file_new_for_path(path.ptr) orelse return null;
    defer c.g_object_unref(file);
    const info = c.g_file_query_info(file, "standard::size,time::modified", c.G_FILE_QUERY_INFO_NONE, null, null) orelse return null;
    defer c.g_object_unref(info);
    const time = c.g_file_info_get_modification_date_time(info) orelse return null;
    defer c.g_date_time_unref(time);
    return .{ .modified = c.g_date_time_to_unix(time), .size = @intCast(@max(c.g_file_info_get_size(info), 0)) };
}
