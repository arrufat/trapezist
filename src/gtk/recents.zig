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

pub const Entry = struct {
    path: [:0]u8,
    page_count: u32,
    position: Position,
};

pub const List = struct {
    allocator: Allocator,
    items: std.ArrayList(Entry) = .empty,

    pub fn deinit(self: *List) void {
        for (self.items.items) |e| self.allocator.free(e.path);
        self.items.deinit(self.allocator);
    }

    fn find(self: *const List, path: []const u8) ?usize {
        for (self.items.items, 0..) |e, i| {
            if (std.mem.eql(u8, e.path, path)) return i;
        }
        return null;
    }

    /// Its cover goes too
    fn removeAt(self: *List, i: usize) void {
        const path = self.items.orderedRemove(i).path;
        deletePicture(path, .cover);
        deletePicture(path, .page);
        self.allocator.free(path);
    }
};

fn filePath(buf: []u8) ?[:0]const u8 {
    return std.fmt.bufPrintSentinel(buf, "{s}/trapezist/recents.ini", .{std.mem.span(c.g_get_user_state_dir())}, 0) catch null;
}

/// Covers are drawn this many pixels across at most, for 2x screens
pub const cover_px = .{ .w = 264, .h = 372 };

/// The first page, or the one where reading stopped
pub const Picture = enum { cover, page };

/// Where a picture of `path` is kept, whether drawn yet or not
pub fn picturePath(buf: []u8, path: []const u8, picture: Picture) ?[:0]const u8 {
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(path, &digest, .{});
    const hex = std.fmt.bytesToHex(digest[0..8], .lower);
    const suffix = switch (picture) {
        .cover => "",
        .page => "-page",
    };
    return std.fmt.bufPrintSentinel(buf, "{s}/trapezist/covers/{s}{s}.png", .{ std.mem.span(c.g_get_user_state_dir()), hex, suffix }, 0) catch null;
}

/// Keep `texture` as a picture of `path`
pub fn savePicture(path: []const u8, picture: Picture, texture: *c.GdkTexture) void {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const file = picturePath(&buf, path, picture) orelse return;
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = std.fmt.bufPrintSentinel(&dir_buf, "{s}", .{std.fs.path.dirname(file) orelse return}, 0) catch return;
    if (c.g_mkdir_with_parents(dir.ptr, 0o700) != 0) return;
    _ = c.gdk_texture_save_to_png(texture, file.ptr);
}

pub fn deletePicture(path: []const u8, picture: Picture) void {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const file = picturePath(&buf, path, picture) orelse return;
    _ = c.g_remove(file.ptr);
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
        const page = readInt(kf, group, "page") orelse 0;
        const pages = readInt(kf, group, "pages") orelse 0;
        var err: ?*c.GError = null;
        const fraction = c.g_key_file_get_double(kf, group, "fraction", &err);
        if (err) |e| c.g_error_free(e);
        const owned = allocator.dupeSentinel(u8, span, 0) catch break;
        list.items.append(allocator, .{
            .path = owned,
            .page_count = @intCast(@max(pages, 0)),
            .position = .{
                .page = @intCast(@max(page, 0)),
                .fraction = if (err == null) @floatCast(std.math.clamp(fraction, 0.0, 1.0)) else 0.0,
            },
        }) catch {
            allocator.free(owned);
            break;
        };
        if (list.items.items.len == max) break;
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
    }
    _ = c.g_key_file_save_to_file(kf, path.ptr, null);
}

/// Puts `path` first and returns where reading stopped in it, if it was there
pub fn opened(allocator: Allocator, path: []const u8, page_count: usize) ?Position {
    var list = load(allocator);
    defer list.deinit();
    var entry: Entry = .{
        .path = allocator.dupeSentinel(u8, path, 0) catch return null,
        .page_count = @intCast(page_count),
        .position = .{},
    };
    var found: ?Position = null;
    if (list.find(path)) |i| {
        found = list.items.items[i].position;
        entry.position = found.?;
        allocator.free(list.items.orderedRemove(i).path);
    }
    list.items.insert(allocator, 0, entry) catch {
        allocator.free(entry.path);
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

pub fn remove(allocator: Allocator, path: []const u8) void {
    var list = load(allocator);
    defer list.deinit();
    const i = list.find(path) orelse return;
    list.removeAt(i);
    save(&list);
}
