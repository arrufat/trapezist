//! The documents opened lately, newest first, and where reading stopped in each, in
//! $XDG_STATE_HOME/trapezist/recents.ini. Each change reads the file again, as other
//! instances write it too

const std = @import("std");
const c = @import("c");
const Allocator = std.mem.Allocator;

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
    fn removeAt(self: *List, i: usize) void {
        const e = self.items.orderedRemove(i);
        deletePictures(e.path);
        e.free(self.allocator);
    }
};

fn filePath(buf: []u8) ?[:0]const u8 {
    return std.fmt.bufPrintSentinel(buf, "{s}/trapezist/recents.ini", .{std.mem.span(c.g_get_user_state_dir())}, 0) catch null;
}

/// Covers are drawn this many pixels across at most, for 2x screens
pub const cover_px = .{ .w = 368, .h = 520 };

/// The first page, or the one where reading stopped
pub const Picture = enum { cover, page };

/// Where a picture of `path` is kept, whether drawn yet or not
pub fn picturePath(buf: []u8, path: []const u8, picture: Picture) ?[:0]const u8 {
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(path, &digest, .{});
    const hex = std.fmt.bytesToHex(digest[0..8], .lower);
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const suffix = switch (picture) {
        .cover => "",
        .page => "-page",
    };
    return std.fmt.bufPrintSentinel(buf, "{s}/{s}{s}.png", .{ picturesDir(&dir_buf) orelse return null, hex, suffix }, 0) catch null;
}

/// In $XDG_CACHE_HOME, as they can be drawn again: a card whose picture is gone shows a
/// placeholder until the document is next opened
fn picturesDir(buf: []u8) ?[:0]const u8 {
    return std.fmt.bufPrintSentinel(buf, "{s}/trapezist/covers", .{std.mem.span(c.g_get_user_cache_dir())}, 0) catch null;
}

/// The picture of `path` kept, if any; the caller owns it
pub fn loadPicture(path: []const u8, picture: Picture) ?*c.GdkTexture {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const file = picturePath(&buf, path, picture) orelse return null;
    if (c.g_file_test(file.ptr, c.G_FILE_TEST_EXISTS) == 0) return null;
    return c.gdk_texture_new_from_filename(file.ptr, null);
}

/// In microseconds since the epoch; null if there is no such file
fn modified(file_path: [:0]const u8) ?i64 {
    const file = c.g_file_new_for_path(file_path.ptr);
    defer c.g_object_unref(file);
    const info = c.g_file_query_info(file, "time::modified,time::modified-usec", c.G_FILE_QUERY_INFO_NONE, null, null) orelse return null;
    defer c.g_object_unref(info);
    const time = c.g_file_info_get_modification_date_time(info) orelse return null;
    defer c.g_date_time_unref(time);
    return c.g_date_time_to_unix(time) * std.time.us_per_s + c.g_date_time_get_microsecond(time);
}

/// When `path`'s `picture` was last kept; 0 if there is none
pub fn pictureVersion(path: []const u8, picture: Picture) i64 {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    return modified(picturePath(&buf, path, picture) orelse return 0) orelse 0;
}

/// When the list was last written, by whichever process
pub fn listVersion() i64 {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    return modified(filePath(&buf) orelse return 0) orelse 0;
}

/// When any picture was last kept or deleted, by whichever process: they are renamed into
/// their folder, changing its time
pub fn picturesVersion() i64 {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    return modified(picturesDir(&buf) orelse return 0) orelse 0;
}

/// Keep `texture` as a picture of `path`
pub fn savePicture(path: []const u8, picture: Picture, texture: *c.GdkTexture) void {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const file = picturePath(&buf, path, picture) orelse return;
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = std.fmt.bufPrintSentinel(&dir_buf, "{s}", .{std.fs.path.dirname(file) orelse return}, 0) catch return;
    if (c.g_mkdir_with_parents(dir.ptr, 0o700) != 0) return;
    // Renamed into place, so that no half-written picture is read, and the folder's time
    // tells of it
    var tmp_buf: [std.fs.max_path_bytes]u8 = undefined;
    const tmp = std.fmt.bufPrintSentinel(&tmp_buf, "{s}.tmp", .{file}, 0) catch return;
    if (c.gdk_texture_save_to_png(texture, tmp.ptr) == 0 or c.g_rename(tmp.ptr, file.ptr) != 0) _ = c.g_remove(tmp.ptr);
}

pub fn deletePicture(path: []const u8, picture: Picture) void {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const file = picturePath(&buf, path, picture) orelse return;
    _ = c.g_remove(file.ptr);
}

/// Both pictures of `path`
fn deletePictures(path: []const u8) void {
    deletePicture(path, .cover);
    deletePicture(path, .page);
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

fn readString(allocator: Allocator, kf: *c.GKeyFile, group: [*:0]const u8, key: [*:0]const u8) ?[:0]u8 {
    const v = c.g_key_file_get_string(kf, group, key, null) orelse return null;
    defer c.g_free(v);
    return dupeZ(allocator, std.mem.span(v));
}

fn dupeZ(allocator: Allocator, text: ?[]const u8) ?[:0]u8 {
    const t = text orelse return null;
    if (t.len == 0) return null;
    return allocator.dupeSentinel(u8, t, 0) catch null;
}

/// Empty when there is no file
pub fn load(allocator: Allocator) List {
    var list: List = .{ .allocator = allocator };
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = filePath(&buf) orelse return list;
    const kf = c.g_key_file_new().?;
    defer c.g_key_file_free(kf);
    if (c.g_key_file_load_from_file(kf, path.ptr, c.G_KEY_FILE_NONE, null) == 0) return list;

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
            deletePictures(span);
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

fn save(list: *const List) void {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = filePath(&buf) orelse return;
    const dir = std.fs.path.dirname(path) orelse return;
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_z = std.fmt.bufPrintSentinel(&dir_buf, "{s}", .{dir}, 0) catch return;
    if (c.g_mkdir_with_parents(dir_z.ptr, 0o700) != 0) return;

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
    _ = c.g_key_file_save_to_file(kf, path.ptr, null);
}

/// Puts `path` first, opened now, and returns where reading stopped in it, if it was there
pub fn opened(allocator: Allocator, path: []const u8, page_count: usize, info: Info) ?Position {
    var list = load(allocator);
    defer list.deinit();
    var entry: Entry = .{
        .path = allocator.dupeSentinel(u8, path, 0) catch return null,
        .page_count = @intCast(page_count),
        .position = .{},
        .title = dupeZ(allocator, info.title),
        .author = dupeZ(allocator, info.author),
        .format = dupeZ(allocator, info.format),
        .opened = @divTrunc(c.g_get_real_time(), std.time.us_per_s),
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
    while (list.items.items.len > max) list.removeAt(list.items.items.len - 1);
    save(&list);
    return found;
}

/// Remembers where reading stopped in `path`, if it is listed; true if that changed it
pub fn moved(allocator: Allocator, path: []const u8, position: Position) bool {
    var list = load(allocator);
    defer list.deinit();
    const i = list.find(path) orelse return false;
    const e = &list.items.items[i];
    if (std.meta.eql(e.position, position)) return false;
    e.position = position;
    save(&list);
    return true;
}

/// Remembers how many annotations `path` has, if it is listed
pub fn annotated(allocator: Allocator, path: []const u8, annotations: ?u32) void {
    var list = load(allocator);
    defer list.deinit();
    const i = list.find(path) orelse return;
    const e = &list.items.items[i];
    if (e.annotations == annotations) return;
    e.annotations = annotations;
    save(&list);
}

/// Remembers that `path` asks for a password, if it is listed; true if that changed it
pub fn needsPassword(allocator: Allocator, path: []const u8) bool {
    var list = load(allocator);
    defer list.deinit();
    const i = list.find(path) orelse return false;
    const e = &list.items.items[i];
    if (e.locked) return false;
    e.locked = true;
    save(&list);
    return true;
}

pub fn remove(allocator: Allocator, path: []const u8) void {
    removeMany(allocator, &.{path});
}

/// Forget `paths`, in one write
pub fn removeMany(allocator: Allocator, paths: []const []const u8) void {
    var list = load(allocator);
    defer list.deinit();
    var removed = false;
    for (paths) |path| {
        const i = list.find(path) orelse continue;
        list.removeAt(i);
        removed = true;
    }
    if (removed) save(&list);
}
