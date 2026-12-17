//! The documents opened lately, newest first, and where reading stopped in each, in
//! $XDG_STATE_HOME/trapezist/recents.ini. Each change reads the file again, as other
//! instances write it too

const std = @import("std");
const c = @import("c");
const Allocator = std.mem.Allocator;
const covers = @import("covers.zig");
const ui = @import("ui.zig");

/// Older ones are forgotten
pub const max = 50;

/// Where reading stopped: a page, and how far down it the top of the view was, 0 to 1
pub const Position = struct {
    page: u32 = 0,
    fraction: f32 = 0.0,
};

/// From the document itself, as last opened
pub const Info = struct {
    title: ?[]const u8 = null,
    author: ?[]const u8 = null,
    /// "PDF 1.7", "EPUB"…
    format: ?[]const u8 = null,
    /// Opened with a password
    locked: bool = false,
};

pub const Entry = struct {
    path: [:0]u8,
    page_count: u32,
    position: Position,
    title: ?[:0]u8 = null,
    author: ?[:0]u8 = null,
    format: ?[:0]u8 = null,
    /// Unix seconds, 0 if unknown
    opened: i64 = 0,
    /// As last saved; null if unknown, or not a PDF
    annotations: ?u32 = null,
    /// Asks for a password to open
    locked: bool = false,

    pub const Progress = struct {
        /// From 1
        page: u32,
        fraction: f64,
    };

    /// Where reading stopped, unless the page count is unknown
    pub fn progress(self: Entry) ?Progress {
        if (self.page_count == 0) return null;
        const page = @min(self.position.page + 1, self.page_count);
        return .{ .page = page, .fraction = @as(f64, @floatFromInt(page)) / @as(f64, @floatFromInt(self.page_count)) };
    }

    fn free(self: Entry, allocator: Allocator) void {
        allocator.free(self.path);
        if (self.title) |t| allocator.free(t);
        if (self.author) |a| allocator.free(a);
        if (self.format) |f| allocator.free(f);
    }
};

pub const List = struct {
    allocator: Allocator,
    items: std.ArrayList(Entry) = .empty,

    pub fn deinit(self: *List) void {
        for (self.items.items) |e| e.free(self.allocator);
        self.items.deinit(self.allocator);
    }

    pub fn find(self: *const List, path: []const u8) ?usize {
        for (self.items.items, 0..) |e, i| {
            if (std.mem.eql(u8, e.path, path)) return i;
        }
        return null;
    }

    /// Its cover goes too
    fn removeAt(self: *List, io: std.Io, i: usize) void {
        const e = self.items.orderedRemove(i);
        deletePictures(io, e.path);
        e.free(self.allocator);
    }
};

fn filePath(buf: []u8) ?[:0]const u8 {
    return std.fmt.bufPrintSentinel(buf, "{s}/trapezist/recents.ini", .{std.mem.span(c.g_get_user_state_dir())}, 0) catch null;
}

/// When the list was last written, by whichever process
pub fn listVersion(io: std.Io) i64 {
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    return covers.modified(io, filePath(&buf) orelse return 0) orelse 0;
}

/// Both pictures of `path`
fn deletePictures(io: std.Io, path: []const u8) void {
    covers.delete(io, path, .cover);
    covers.delete(io, path, .page);
}

fn readInt(kf: *c.GKeyFile, group: [*:0]const u8, key: [*:0]const u8) ?c_int {
    var err: ?*c.GError = null;
    const v = c.g_key_file_get_integer(kf, group, key, &err);
    if (err) |e| {
        c.g_error_free(e);
        return null;
    }
    return v;
}

const readString = ui.keyFileString;

fn dupeZ(allocator: Allocator, text: ?[]const u8) ?[:0]u8 {
    const t = text orelse return null;
    if (t.len == 0) return null;
    return allocator.dupeSentinel(u8, t, 0) catch null;
}

/// Empty when there is no file
pub fn load(allocator: Allocator, io: std.Io) List {
    var list: List = .{ .allocator = allocator };
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = filePath(&buf) orelse return list;
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(16 << 20)) catch return list;
    defer allocator.free(bytes);
    const kf = c.g_key_file_new().?;
    defer c.g_key_file_free(kf);
    if (c.g_key_file_load_from_data(kf, bytes.ptr, bytes.len, c.G_KEY_FILE_NONE, null) == 0) return list;

    var n_groups: usize = 0;
    const groups = c.g_key_file_get_groups(kf, &n_groups) orelse return list;
    defer c.g_strfreev(groups);
    for (groups[0..n_groups]) |group_opt| {
        const group = group_opt orelse continue;
        const doc_path = c.g_key_file_get_string(kf, group, "path", null) orelse continue;
        defer c.g_free(doc_path);
        const span = std.mem.span(doc_path);
        if (span.len == 0 or list.find(span) != null) continue;
        // Past the cap, as an older version may have written; the next write drops it
        if (list.items.items.len == max) {
            deletePictures(io, span);
            continue;
        }
        const page = readInt(kf, group, "page") orelse 0;
        const pages = readInt(kf, group, "pages") orelse 0;
        var err: ?*c.GError = null;
        const fraction = c.g_key_file_get_double(kf, group, "fraction", &err);
        if (err) |e| c.g_error_free(e);
        var err_opened: ?*c.GError = null;
        const opened_at = c.g_key_file_get_int64(kf, group, "opened", &err_opened);
        if (err_opened) |e| c.g_error_free(e);
        const entry: Entry = .{
            .path = allocator.dupeSentinel(u8, span, 0) catch break,
            .page_count = @intCast(@max(pages, 0)),
            .position = .{
                .page = @intCast(@max(page, 0)),
                .fraction = if (err == null) @floatCast(std.math.clamp(fraction, 0.0, 1.0)) else 0.0,
            },
            .title = readString(allocator, kf, group, "title"),
            .author = readString(allocator, kf, group, "author"),
            .format = readString(allocator, kf, group, "format"),
            .opened = if (err_opened == null) @max(opened_at, 0) else 0,
            .annotations = if (readInt(kf, group, "annotations")) |n| @intCast(@max(n, 0)) else null,
            .locked = c.g_key_file_get_boolean(kf, group, "locked", null) != 0,
        };
        list.items.append(allocator, entry) catch {
            entry.free(allocator);
            break;
        };
    }
    return list;
}

fn save(io: std.Io, list: *const List) void {
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = filePath(&buf) orelse return;
    if (!ui.makeParentDir(io, path)) return;

    const kf = c.g_key_file_new().?;
    defer c.g_key_file_free(kf);
    for (list.items.items, 0..) |e, i| {
        var group_buf: [32]u8 = undefined;
        const group = std.fmt.bufPrintSentinel(&group_buf, "Document {d}", .{i}, 0) catch continue;
        c.g_key_file_set_string(kf, group.ptr, "path", e.path.ptr);
        c.g_key_file_set_integer(kf, group.ptr, "pages", @intCast(e.page_count));
        c.g_key_file_set_integer(kf, group.ptr, "page", @intCast(e.position.page));
        c.g_key_file_set_double(kf, group.ptr, "fraction", e.position.fraction);
        if (e.title) |t| c.g_key_file_set_string(kf, group.ptr, "title", t.ptr);
        if (e.author) |a| c.g_key_file_set_string(kf, group.ptr, "author", a.ptr);
        if (e.format) |f| c.g_key_file_set_string(kf, group.ptr, "format", f.ptr);
        if (e.opened > 0) c.g_key_file_set_int64(kf, group.ptr, "opened", e.opened);
        if (e.annotations) |n| c.g_key_file_set_integer(kf, group.ptr, "annotations", @intCast(n));
        if (e.locked) c.g_key_file_set_boolean(kf, group.ptr, "locked", 1);
    }
    var len: usize = 0;
    const data = c.g_key_file_to_data(kf, &len, null) orelse return;
    defer c.g_free(data);
    _ = ui.writeFile(io, path, data[0..len]);
}

/// Puts `path` first, opened now, and returns where reading stopped in it, if it was there
pub fn opened(allocator: Allocator, io: std.Io, path: []const u8, page_count: usize, info: Info) ?Position {
    var list = load(allocator, io);
    defer list.deinit();
    var entry: Entry = .{
        .path = allocator.dupeSentinel(u8, path, 0) catch return null,
        .page_count = @intCast(page_count),
        .position = .{},
        .title = dupeZ(allocator, info.title),
        .author = dupeZ(allocator, info.author),
        .format = dupeZ(allocator, info.format),
        .opened = std.Io.Clock.real.now(io).toSeconds(),
        .locked = info.locked,
    };
    var found: ?Position = null;
    if (list.find(path)) |i| {
        found = list.items.items[i].position;
        entry.position = found.?;
        entry.annotations = list.items.items[i].annotations;
        list.items.orderedRemove(i).free(allocator);
    }
    list.items.insert(allocator, 0, entry) catch {
        entry.free(allocator);
        return found;
    };
    while (list.items.items.len > max) list.removeAt(io, list.items.items.len - 1);
    save(io, &list);
    return found;
}

/// Remembers where reading stopped in `path`, if it is listed; true if that changed it
pub fn moved(allocator: Allocator, io: std.Io, path: []const u8, position: Position) bool {
    var list = load(allocator, io);
    defer list.deinit();
    const i = list.find(path) orelse return false;
    const e = &list.items.items[i];
    if (std.meta.eql(e.position, position)) return false;
    e.position = position;
    save(io, &list);
    return true;
}

/// Remembers how many annotations `path` has, if it is listed
pub fn annotated(allocator: Allocator, io: std.Io, path: []const u8, annotations: ?u32) void {
    var list = load(allocator, io);
    defer list.deinit();
    const i = list.find(path) orelse return;
    const e = &list.items.items[i];
    if (e.annotations == annotations) return;
    e.annotations = annotations;
    save(io, &list);
}

pub const Description = struct { path: []const u8, title: ?[]const u8, author: ?[]const u8 };

/// Remembers what each document says it is, as written into it, if it is listed; in one
/// write
pub fn described(allocator: Allocator, io: std.Io, descriptions: []const Description) void {
    var list = load(allocator, io);
    defer list.deinit();
    var changed = false;
    for (descriptions) |d| {
        const i = list.find(d.path) orelse continue;
        const e = &list.items.items[i];
        const same_title = std.mem.eql(u8, e.title orelse "", d.title orelse "");
        const same_author = std.mem.eql(u8, e.author orelse "", d.author orelse "");
        if (same_title and same_author) continue;
        if (e.title) |t| allocator.free(t);
        if (e.author) |a| allocator.free(a);
        e.title = dupeZ(allocator, d.title);
        e.author = dupeZ(allocator, d.author);
        changed = true;
    }
    if (changed) save(io, &list);
}

/// Remembers that `path` asks for a password, if it is listed; true if that changed it
pub fn needsPassword(allocator: Allocator, io: std.Io, path: []const u8) bool {
    var list = load(allocator, io);
    defer list.deinit();
    const i = list.find(path) orelse return false;
    const e = &list.items.items[i];
    if (e.locked) return false;
    e.locked = true;
    save(io, &list);
    return true;
}

/// `old`, if listed, was renamed to `new`, keeping where reading stopped
pub const Move = struct { old: []const u8, new: []const u8 };

pub fn renamed(allocator: Allocator, io: std.Io, moves: []const Move) void {
    var list = load(allocator, io);
    defer list.deinit();
    var changed = false;
    for (moves) |m| {
        const i = list.find(m.old) orelse continue;
        const e = &list.items.items[i];
        const path = allocator.dupeSentinel(u8, m.new, 0) catch continue;
        allocator.free(e.path);
        e.path = path;
        changed = true;
    }
    if (changed) save(io, &list);
}

pub fn remove(allocator: Allocator, io: std.Io, path: []const u8) void {
    removeMany(allocator, io, &.{path});
}

/// Forget `paths`, in one write
pub fn removeMany(allocator: Allocator, io: std.Io, paths: []const []const u8) void {
    var list = load(allocator, io);
    defer list.deinit();
    var removed = false;
    for (paths) |path| {
        const i = list.find(path) orelse continue;
        list.removeAt(io, i);
        removed = true;
    }
    if (removed) save(io, &list);
}
