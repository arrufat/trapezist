//! Optional GNOME Shell search provider (`org.gnome.Shell.SearchProvider2`).
//!
//! Runs headlessly when invoked as `tpz --search-provider`, reading the cached
//! collection (`collection.ini`) and recent documents (`recents.ini`) without
//! initializing GTK, MuPDF, or a display. Exits automatically after a brief
//! period of inactivity once GNOME Shell stops querying.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const c = @import("c");

const App = @import("App.zig");
const collection = @import("collection.zig");
const covers = @import("covers.zig");
const recents = @import("recents.zig");
const ui = @import("ui.zig");
const library = @import("core").library;

const log = std.log.scoped(.search_provider);

pub const bus_name: [:0]const u8 = App.app_id ++ ".SearchProvider";
pub const object_path: [:0]const u8 = if (builtin.mode == .debug)
    "/io/arrufat/trapezist/Devel/SearchProvider"
else
    "/io/arrufat/trapezist/SearchProvider";

/// Shut down the headless service after this many seconds with no D-Bus calls.
const inactivity_timeout_s: c_uint = 15;
/// Maximum identifiers returned per query to keep D-Bus payloads bounded.
const max_results: usize = 64;
/// Maximum cover PNG size serialized over D-Bus.
const max_cover_bytes: usize = 2 * 1024 * 1024;

const introspection_xml: [:0]const u8 =
    \\<node>
    \\  <interface name="org.gnome.Shell.SearchProvider2">
    \\    <method name="GetInitialResultSet">
    \\      <arg type="as" name="terms" direction="in"/>
    \\      <arg type="as" name="results" direction="out"/>
    \\    </method>
    \\    <method name="GetSubsearchResultSet">
    \\      <arg type="as" name="previous_results" direction="in"/>
    \\      <arg type="as" name="terms" direction="in"/>
    \\      <arg type="as" name="results" direction="out"/>
    \\    </method>
    \\    <method name="GetResultMetas">
    \\      <arg type="as" name="identifiers" direction="in"/>
    \\      <arg type="aa{sv}" name="metas" direction="out"/>
    \\    </method>
    \\    <method name="ActivateResult">
    \\      <arg type="s" name="identifier" direction="in"/>
    \\      <arg type="as" name="terms" direction="in"/>
    \\      <arg type="u" name="timestamp" direction="in"/>
    \\    </method>
    \\    <method name="LaunchSearch">
    \\      <arg type="as" name="terms" direction="in"/>
    \\      <arg type="u" name="timestamp" direction="in"/>
    \\    </method>
    \\  </interface>
    \\</node>
;

/// One searchable document merged from `collection.ini` and `recents.ini`.
pub const Entry = struct {
    path: [:0]u8,
    title: ?[:0]u8 = null,
    author: ?[:0]u8 = null,
    subject: ?[:0]u8 = null,
    keywords: ?[:0]u8 = null,
    format: ?[:0]u8 = null,
    year: ?u16 = null,
    /// Unix seconds when last opened in Trapezist (0 if only in collection).
    opened: i64 = 0,
    /// File modification time in Unix seconds (0 if unknown).
    modified: i64 = 0,
    locked: bool = false,

    pub fn deinit(self: Entry, allocator: Allocator) void {
        allocator.free(self.path);
        if (self.title) |v| allocator.free(v);
        if (self.author) |v| allocator.free(v);
        if (self.subject) |v| allocator.free(v);
        if (self.keywords) |v| allocator.free(v);
        if (self.format) |v| allocator.free(v);
    }

    pub fn displayName(self: *const Entry) [:0]const u8 {
        if (self.title) |t| if (t.len > 0) return t;
        return basenameZ(self.path);
    }

    pub fn isPdf(self: *const Entry) bool {
        return library.isPdf(self.format, self.path);
    }
};

fn basenameZ(path: [:0]const u8) [:0]const u8 {
    const name = Io.Dir.path.basename(path);
    return path[path.len - name.len ..];
}

/// In-memory merged index of collection and recent documents.
pub const Index = struct {
    allocator: Allocator,
    entries: std.ArrayList(Entry) = .empty,
    /// Path -> position in `entries`, keys borrowed from `entries[i].path`.
    positions: std.StringHashMapUnmanaged(usize) = .empty,
    collection_mtime: i64 = -1,
    recents_mtime: i64 = -1,

    pub fn init(allocator: Allocator) Index {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Index) void {
        self.clear();
        self.entries.deinit(self.allocator);
        self.positions.deinit(self.allocator);
    }

    fn clear(self: *Index) void {
        for (self.entries.items) |e| e.deinit(self.allocator);
        self.entries.clearRetainingCapacity();
        self.positions.clearRetainingCapacity();
    }

    pub fn get(self: *const Index, path: []const u8) ?*const Entry {
        const pos = self.positions.get(path) orelse return null;
        return &self.entries.items[pos];
    }

    /// Add or merge an entry into the index (takes ownership of `entry`).
    pub fn put(self: *Index, entry: Entry) Allocator.Error!void {
        if (self.positions.get(entry.path)) |pos| {
            const existing = &self.entries.items[pos];
            if (entry.opened > existing.opened) existing.opened = entry.opened;
            if (entry.modified > existing.modified) existing.modified = entry.modified;
            if (entry.locked) existing.locked = true;
            if (existing.title == null and entry.title != null) {
                existing.title = try self.allocator.dupeSentinel(u8, entry.title.?, 0);
            }
            if (existing.author == null and entry.author != null) {
                existing.author = try self.allocator.dupeSentinel(u8, entry.author.?, 0);
            }
            if (existing.format == null and entry.format != null) {
                existing.format = try self.allocator.dupeSentinel(u8, entry.format.?, 0);
            }
            entry.deinit(self.allocator);
            return;
        }
        try self.entries.append(self.allocator, entry);
        errdefer _ = self.entries.pop();
        try self.positions.put(self.allocator, entry.path, self.entries.items.len - 1);
    }

    /// Reload from disk if either `collection.ini` or `recents.ini` changed.
    fn reloadIfChanged(self: *Index, io: Io) void {
        var col_buf: [Io.Dir.max_path_bytes]u8 = undefined;
        const col_path = ui.paths.collectionCache(&col_buf);
        const col_mtime = if (col_path) |p| covers.modified(io, p) orelse 0 else 0;
        const rec_mtime = recents.listVersion(io);
        if (col_mtime == self.collection_mtime and rec_mtime == self.recents_mtime) return;

        self.clear();
        self.collection_mtime = col_mtime;
        self.recents_mtime = rec_mtime;
        if (col_path) |p| self.loadCollection(io, p);
        self.loadRecents(io);
    }

    fn loadCollection(self: *Index, io: Io, path: [:0]const u8) void {
        const kf = c.g_key_file_new() orelse return;
        defer c.g_key_file_free(kf);
        if (!ui.loadKeyFile(io, kf, path, .limited(64 << 20))) return;
        if (c.g_key_file_get_integer(kf, "Collection", "version", null) != collection.cache_version) return;

        var n_groups: usize = 0;
        const groups = c.g_key_file_get_groups(kf, &n_groups) orelse return;
        defer c.g_strfreev(groups);
        for (groups[0..n_groups]) |group_opt| {
            const group = group_opt orelse continue;
            const doc_path = ui.keyFileString(self.allocator, kf, group, "path") orelse continue;
            var entry: Entry = .{
                .path = doc_path,
                .modified = c.g_key_file_get_int64(kf, group, "modified", null),
                .title = ui.keyFileString(self.allocator, kf, group, "title"),
                .author = ui.keyFileString(self.allocator, kf, group, "author"),
                .subject = ui.keyFileString(self.allocator, kf, group, "subject"),
                .keywords = ui.keyFileString(self.allocator, kf, group, "keywords"),
                .format = ui.keyFileString(self.allocator, kf, group, "format"),
                .locked = c.g_key_file_get_boolean(kf, group, "locked", null) != 0,
            };
            const year = c.g_key_file_get_integer(kf, group, "year", null);
            if (year > 0 and year < std.math.maxInt(u16)) entry.year = @intCast(year);
            self.put(entry) catch {
                entry.deinit(self.allocator);
                break;
            };
        }
    }

    fn loadRecents(self: *Index, io: Io) void {
        var list = recents.load(self.allocator, io);
        defer list.deinit();
        for (list.items.items) |r| {
            const doc_path = self.allocator.dupeSentinel(u8, r.path, 0) catch break;
            var entry: Entry = .{
                .path = doc_path,
                .title = if (r.title) |t| self.allocator.dupeSentinel(u8, t, 0) catch null else null,
                .author = if (r.author) |a| self.allocator.dupeSentinel(u8, a, 0) catch null else null,
                .format = if (r.format) |f| self.allocator.dupeSentinel(u8, f, 0) catch null else null,
                .opened = r.opened,
                .locked = r.locked,
            };
            self.put(entry) catch {
                entry.deinit(self.allocator);
                break;
            };
        }
    }
};

pub const Scored = struct {
    entry: *const Entry,
    score: u32,
};

/// Relevance score for `entry` matching every non-empty term in `terms`, or null if any term misses.
pub fn scoreEntry(entry: *const Entry, terms: []const []const u8) ?u32 {
    var total: u32 = 0;
    var had_term = false;
    const name = entry.displayName();
    const base = basenameZ(entry.path);
    var year_buf: [8]u8 = undefined;
    const year_str: ?[]const u8 = if (entry.year) |y| std.fmt.bufPrint(&year_buf, "{d}", .{y}) catch null else null;

    for (terms) |raw_term| {
        const term = std.mem.trim(u8, raw_term, " \t\r\n");
        if (term.len == 0) continue;
        had_term = true;

        var best: u32 = 0;
        if (std.ascii.startsWithIgnoreCase(name, term) or std.ascii.startsWithIgnoreCase(base, term)) {
            best = 40;
        } else if (std.ascii.findIgnoreCase(name, term) != null or std.ascii.findIgnoreCase(base, term) != null) {
            best = 25;
        } else if (entry.author != null and std.ascii.findIgnoreCase(entry.author.?, term) != null) {
            best = 15;
        } else if ((entry.keywords != null and std.ascii.findIgnoreCase(entry.keywords.?, term) != null) or
            (entry.subject != null and std.ascii.findIgnoreCase(entry.subject.?, term) != null) or
            (year_str != null and std.mem.find(u8, year_str.?, term) != null))
        {
            best = 10;
        } else if (std.ascii.findIgnoreCase(entry.path, term) != null) {
            best = 5;
        } else {
            return null;
        }
        total +|= best;
    }
    if (!had_term) return null;
    if (entry.opened > 0) total +|= 8;
    return total;
}

/// Rank all entries in `index` matching `terms` (or only `subset` if provided and smaller than `limit`).
pub fn searchEntries(
    allocator: Allocator,
    index: *const Index,
    subset: ?[]const []const u8,
    terms: []const []const u8,
    limit: usize,
) Allocator.Error![]Scored {
    var out: std.ArrayList(Scored) = .empty;
    errdefer out.deinit(allocator);

    if (subset) |prev| {
        if (prev.len < limit) {
            for (prev) |path| {
                const entry = index.get(path) orelse continue;
                const s = scoreEntry(entry, terms) orelse continue;
                try out.append(allocator, .{ .entry = entry, .score = s });
            }
        } else {
            for (index.entries.items) |*entry| {
                const s = scoreEntry(entry, terms) orelse continue;
                try out.append(allocator, .{ .entry = entry, .score = s });
            }
        }
    } else {
        for (index.entries.items) |*entry| {
            const s = scoreEntry(entry, terms) orelse continue;
            try out.append(allocator, .{ .entry = entry, .score = s });
        }
    }

    std.mem.sort(Scored, out.items, {}, struct {
        fn lessThan(_: void, a: Scored, b: Scored) bool {
            if (a.score != b.score) return a.score > b.score;
            if (a.entry.opened != b.entry.opened) return a.entry.opened > b.entry.opened;
            if (a.entry.modified != b.entry.modified) return a.entry.modified > b.entry.modified;
            const name_ord = std.ascii.orderIgnoreCase(a.entry.displayName(), b.entry.displayName());
            if (name_ord != .eq) return name_ord == .lt;
            return std.ascii.orderIgnoreCase(a.entry.path, b.entry.path) == .lt;
        }
    }.lessThan);

    if (out.items.len > limit) out.shrinkRetainingCapacity(limit);
    return out.toOwnedSlice(allocator);
}

/// Concise subtitle for GNOME Shell's result row: author/year when available, else parent folder.
pub fn formatDescription(entry: *const Entry, home_dir: ?[]const u8, buf: []u8) [:0]const u8 {
    if (entry.author) |author| {
        if (entry.year) |year| {
            return std.fmt.bufPrintSentinel(buf, "{s} · {d}", .{ author, year }, 0) catch fallbackCopy(buf, author);
        }
        return fallbackCopy(buf, author);
    }
    if (entry.year) |year| {
        if (entry.format) |fmt| {
            return std.fmt.bufPrintSentinel(buf, "{d} · {s}", .{ year, fmt }, 0) catch fallbackCopy(buf, fmt);
        }
        return std.fmt.bufPrintSentinel(buf, "{d}", .{year}, 0) catch "";
    }
    const dir = Io.Dir.path.dirname(entry.path) orelse return "";
    if (home_dir) |home| {
        if (home.len > 0 and std.mem.startsWith(u8, dir, home)) {
            const rest = dir[home.len..];
            if (rest.len == 0) return fallbackCopy(buf, "~");
            if (rest[0] == '/') return std.fmt.bufPrintSentinel(buf, "~{s}", .{rest}, 0) catch fallbackCopy(buf, dir);
        }
    }
    return fallbackCopy(buf, dir);
}

fn fallbackCopy(buf: []u8, text: []const u8) [:0]const u8 {
    if (buf.len == 0) unreachable;
    const len = @min(text.len, buf.len - 1);
    @memcpy(buf[0..len], text[0..len]);
    buf[len] = 0;
    return buf[0..len :0];
}

/// Fallback themed icon name when no cached cover PNG is available.
pub fn fallbackIconName(entry: *const Entry) [:0]const u8 {
    if (entry.isPdf()) return "application-pdf";
    if (std.ascii.endsWithIgnoreCase(entry.path, ".epub")) return "application-epub+zip";
    return "x-office-document";
}

// ---------------------------------------------------------------------------
// Headless GDBus service
// ---------------------------------------------------------------------------

const Service = struct {
    allocator: Allocator,
    io: Io,
    loop: *c.GMainLoop,
    index: Index,
    node_info: *c.GDBusNodeInfo,
    reg_id: c.guint = 0,
    timeout_id: c.guint = 0,
    conn: ?*c.GDBusConnection = null,

    fn resetTimeout(self: *Service) void {
        ui.removeSource(&self.timeout_id);
        self.timeout_id = c.g_timeout_add_seconds(inactivity_timeout_s, &onInactivityTimeout, self);
    }
};

/// Run the headless GNOME Shell search provider service until idle or disconnected.
pub fn run(allocator: Allocator, io: Io) u8 {
    var err: ?*c.GError = null;
    const node_info = c.g_dbus_node_info_new_for_xml(introspection_xml.ptr, &err) orelse {
        if (err) |e| {
            log.err("Failed to parse introspection XML: {s}", .{std.mem.span(e.message)});
            c.g_error_free(e);
        }
        return 1;
    };
    defer c.g_dbus_node_info_unref(node_info);

    const loop = c.g_main_loop_new(null, 0) orelse return 1;
    defer c.g_main_loop_unref(loop);

    var service: Service = .{
        .allocator = allocator,
        .io = io,
        .loop = loop,
        .index = .init(allocator),
        .node_info = node_info,
    };
    defer service.index.deinit();
    defer ui.removeSource(&service.timeout_id);
    defer if (service.conn) |conn| if (service.reg_id != 0) {
        _ = c.g_dbus_connection_unregister_object(conn, service.reg_id);
    };

    const owner_id = c.g_bus_own_name(
        c.G_BUS_TYPE_SESSION,
        bus_name.ptr,
        c.G_BUS_NAME_OWNER_FLAGS_NONE,
        &onBusAcquired,
        &onNameAcquired,
        &onNameLost,
        &service,
        null,
    );
    defer c.g_bus_unown_name(owner_id);

    service.resetTimeout();
    c.g_main_loop_run(loop);
    return 0;
}

const vtable: c.GDBusInterfaceVTable = .{
    .method_call = &onMethodCall,
    .get_property = null,
    .set_property = null,
};

fn onBusAcquired(conn: ?*c.GDBusConnection, _: ?[*:0]const u8, userdata: ?*anyopaque) callconv(.c) void {
    const self: *Service = ui.cast(*Service, userdata orelse return);
    const connection = conn orelse return;
    self.conn = connection;
    var err: ?*c.GError = null;
    self.reg_id = c.g_dbus_connection_register_object(
        connection,
        object_path.ptr,
        self.node_info.interfaces[0],
        &vtable,
        self,
        null,
        &err,
    );
    if (err) |e| {
        log.err("Failed to register search provider object: {s}", .{std.mem.span(e.message)});
        c.g_error_free(e);
        c.g_main_loop_quit(self.loop);
    }
}

fn onNameAcquired(_: ?*c.GDBusConnection, _: ?[*:0]const u8, userdata: ?*anyopaque) callconv(.c) void {
    const self: *Service = ui.cast(*Service, userdata orelse return);
    self.resetTimeout();
}

fn onNameLost(_: ?*c.GDBusConnection, _: ?[*:0]const u8, userdata: ?*anyopaque) callconv(.c) void {
    const self: *Service = ui.cast(*Service, userdata orelse return);
    c.g_main_loop_quit(self.loop);
}

fn onInactivityTimeout(userdata: ?*anyopaque) callconv(.c) c.gboolean {
    const self: *Service = ui.cast(*Service, userdata orelse return c.G_SOURCE_REMOVE);
    self.timeout_id = 0;
    c.g_main_loop_quit(self.loop);
    return c.G_SOURCE_REMOVE;
}

fn onMethodCall(
    _: ?*c.GDBusConnection,
    _: ?[*:0]const u8,
    _: ?[*:0]const u8,
    _: ?[*:0]const u8,
    method_name: ?[*:0]const u8,
    parameters: ?*c.GVariant,
    invocation: ?*c.GDBusMethodInvocation,
    userdata: ?*anyopaque,
) callconv(.c) void {
    const self: *Service = ui.cast(*Service, userdata orelse return);
    const inv = invocation orelse return;
    const params = parameters orelse return;
    const method = std.mem.span(method_name orelse return);
    self.resetTimeout();

    if (std.mem.eql(u8, method, "GetInitialResultSet")) {
        handleSearch(self, inv, params, false);
    } else if (std.mem.eql(u8, method, "GetSubsearchResultSet")) {
        handleSearch(self, inv, params, true);
    } else if (std.mem.eql(u8, method, "GetResultMetas")) {
        handleGetResultMetas(self, inv, params);
    } else if (std.mem.eql(u8, method, "ActivateResult")) {
        handleActivateResult(self, inv, params);
    } else if (std.mem.eql(u8, method, "LaunchSearch")) {
        handleLaunchSearch(self, inv, params);
    } else {
        c.g_dbus_method_invocation_return_error_literal(inv, c.g_dbus_error_quark(), c.G_DBUS_ERROR_UNKNOWN_METHOD, "Unknown method");
    }
}

fn readStrv(allocator: Allocator, variant: *c.GVariant) Allocator.Error![][]const u8 {
    var len: usize = 0;
    const raw = c.g_variant_get_strv(variant, &len);
    defer c.g_free(@ptrCast(raw));
    const slices = try allocator.alloc([]const u8, len);
    for (0..len) |i| {
        slices[i] = std.mem.span(raw[i].?);
    }
    return slices;
}

fn handleSearch(self: *Service, inv: *c.GDBusMethodInvocation, params: *c.GVariant, subsearch: bool) void {
    self.index.reloadIfChanged(self.io);

    const prev_var = if (subsearch) c.g_variant_get_child_value(params, 0) else null;
    defer if (prev_var) |v| c.g_variant_unref(v);
    const terms_var = c.g_variant_get_child_value(params, if (subsearch) 1 else 0) orelse return returnEmptyStrv(inv);
    defer c.g_variant_unref(terms_var);

    const prev: ?[][]const u8 = if (prev_var) |v| (readStrv(self.allocator, v) catch null) else null;
    defer if (prev) |p| self.allocator.free(p);

    const terms = readStrv(self.allocator, terms_var) catch return returnEmptyStrv(inv);
    defer self.allocator.free(terms);

    const matches = searchEntries(self.allocator, &self.index, prev, terms, max_results) catch return returnEmptyStrv(inv);
    defer self.allocator.free(matches);

    var ptrs: std.ArrayList([*:0]const u8) = .empty;
    defer ptrs.deinit(self.allocator);
    for (matches) |m| {
        if (!ui.exists(self.io, m.entry.path)) continue;
        ptrs.append(self.allocator, m.entry.path.ptr) catch break;
    }

    const strv = c.g_variant_new_strv(
        if (ptrs.items.len == 0) null else @ptrCast(ptrs.items.ptr),
        @intCast(ptrs.items.len),
    );
    var children = [1]?*c.GVariant{strv};
    c.g_dbus_method_invocation_return_value(inv, c.g_variant_new_tuple(&children, 1));
}

fn returnEmptyStrv(inv: *c.GDBusMethodInvocation) void {
    const strv = c.g_variant_new_strv(null, 0);
    var children = [1]?*c.GVariant{strv};
    c.g_dbus_method_invocation_return_value(inv, c.g_variant_new_tuple(&children, 1));
}

fn handleGetResultMetas(self: *Service, inv: *c.GDBusMethodInvocation, params: *c.GVariant) void {
    self.index.reloadIfChanged(self.io);

    const ids_var = c.g_variant_get_child_value(params, 0) orelse return;
    defer c.g_variant_unref(ids_var);
    const ids = readStrv(self.allocator, ids_var) catch return;
    defer self.allocator.free(ids);

    const home_ptr = c.g_get_home_dir();
    const home: ?[]const u8 = if (home_ptr) |h| std.mem.span(h) else null;

    var metas_builder: c.GVariantBuilder = undefined;
    c.g_variant_builder_init(&metas_builder, c.g_variant_type_checked_("aa{sv}"));

    for (ids) |id| {
        const entry = self.index.get(id) orelse continue;

        var dict: c.GVariantBuilder = undefined;
        c.g_variant_builder_init(&dict, c.g_variant_type_checked_("a{sv}"));

        addDictString(&dict, "id", entry.path);
        addDictString(&dict, "name", entry.displayName());

        var desc_buf: [512]u8 = undefined;
        const desc = formatDescription(entry, home, &desc_buf);
        if (desc.len > 0) addDictString(&dict, "description", desc);

        if (serializedCoverIcon(self, entry)) |icon_var| {
            addDictVariant(&dict, "icon", icon_var);
        } else {
            addDictString(&dict, "gicon", fallbackIconName(entry));
        }

        c.g_variant_builder_add_value(&metas_builder, c.g_variant_builder_end(&dict));
    }

    var children = [1]?*c.GVariant{c.g_variant_builder_end(&metas_builder)};
    c.g_dbus_method_invocation_return_value(inv, c.g_variant_new_tuple(&children, 1));
}

/// Serialize the cached cover PNG as a `GBytesIcon` so thumbnails work both natively and in Flatpak.
fn serializedCoverIcon(self: *Service, entry: *const Entry) ?*c.GVariant {
    if (entry.locked) return null;
    var path_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const cover_path = covers.filePath(&path_buf, entry.path, .cover) orelse return null;
    const png_bytes = Io.Dir.cwd().readFileAlloc(self.io, cover_path, self.allocator, .limited(max_cover_bytes)) catch return null;
    defer self.allocator.free(png_bytes);
    if (png_bytes.len == 0) return null;

    const gbytes = c.g_bytes_new(png_bytes.ptr, png_bytes.len) orelse return null;
    defer c.g_bytes_unref(gbytes);
    const icon = c.g_bytes_icon_new(gbytes) orelse return null;
    defer c.g_object_unref(icon);
    return c.g_icon_serialize(icon);
}

fn addDictString(dict: *c.GVariantBuilder, key: [:0]const u8, value: [:0]const u8) void {
    addDictVariant(dict, key, c.g_variant_new_string(value.ptr).?);
}

fn addDictVariant(dict: *c.GVariantBuilder, key: [:0]const u8, value: *c.GVariant) void {
    const entry = c.g_variant_new_dict_entry(
        c.g_variant_new_string(key.ptr),
        c.g_variant_new_variant(value),
    );
    c.g_variant_builder_add_value(dict, entry);
}

fn handleActivateResult(self: *Service, inv: *c.GDBusMethodInvocation, params: *c.GVariant) void {
    const id_var = c.g_variant_get_child_value(params, 0) orelse {
        c.g_dbus_method_invocation_return_value(inv, null);
        return;
    };
    defer c.g_variant_unref(id_var);
    const id_ptr = c.g_variant_get_string(id_var, null);
    if (id_ptr) |p| {
        const path = std.mem.span(p);
        if (path.len > 0) spawnApp(self, &.{path});
    }
    c.g_dbus_method_invocation_return_value(inv, null);
}

fn handleLaunchSearch(self: *Service, inv: *c.GDBusMethodInvocation, params: *c.GVariant) void {
    const terms_var = c.g_variant_get_child_value(params, 0) orelse {
        c.g_dbus_method_invocation_return_value(inv, null);
        return;
    };
    defer c.g_variant_unref(terms_var);

    if (readStrv(self.allocator, terms_var)) |terms| {
        defer self.allocator.free(terms);
        if (std.mem.joinZ(self.allocator, " ", terms)) |joined| {
            defer self.allocator.free(joined);
            if (joined.len > 0) {
                spawnApp(self, &.{ "--search", joined });
            } else {
                spawnApp(self, &.{});
            }
        } else |_| {}
    } else |_| {}
    c.g_dbus_method_invocation_return_value(inv, null);
}

fn spawnApp(self: *Service, extra_args: []const [:0]const u8) void {
    var exe_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const exe_len = std.process.executablePath(self.io, &exe_buf) catch |err| {
        log.warn("Couldn't resolve tpz path: {s}", .{@errorName(err)});
        return;
    };
    if (exe_len >= exe_buf.len) return;
    exe_buf[exe_len] = 0;

    var argv: [8]?[*:0]u8 = @splat(null);
    argv[0] = @ptrCast(&exe_buf);
    for (extra_args, 0..) |arg, i| {
        if (i + 1 >= argv.len - 1) break;
        argv[i + 1] = @constCast(arg.ptr);
    }

    var err: ?*c.GError = null;
    if (c.g_spawn_async(null, @ptrCast(&argv), null, c.G_SPAWN_DEFAULT, null, null, null, &err) == 0) {
        if (err) |e| {
            log.warn("Couldn't launch tpz: {s}", .{std.mem.span(e.message)});
            c.g_error_free(e);
        }
    }
}

// ---------------------------------------------------------------------------
// Unit tests
// ---------------------------------------------------------------------------

fn makeTestEntry(
    allocator: Allocator,
    path: []const u8,
    opts: struct {
        title: ?[]const u8 = null,
        author: ?[]const u8 = null,
        subject: ?[]const u8 = null,
        keywords: ?[]const u8 = null,
        format: ?[]const u8 = null,
        year: ?u16 = null,
        opened: i64 = 0,
        modified: i64 = 0,
        locked: bool = false,
    },
) !Entry {
    return .{
        .path = try allocator.dupeSentinel(u8, path, 0),
        .title = if (opts.title) |v| try allocator.dupeSentinel(u8, v, 0) else null,
        .author = if (opts.author) |v| try allocator.dupeSentinel(u8, v, 0) else null,
        .subject = if (opts.subject) |v| try allocator.dupeSentinel(u8, v, 0) else null,
        .keywords = if (opts.keywords) |v| try allocator.dupeSentinel(u8, v, 0) else null,
        .format = if (opts.format) |v| try allocator.dupeSentinel(u8, v, 0) else null,
        .year = opts.year,
        .opened = opts.opened,
        .modified = opts.modified,
        .locked = opts.locked,
    };
}

test "multi-term search ranks title prefix above author and folder matches" {
    const alloc = std.testing.allocator;
    var index = Index.init(alloc);
    defer index.deinit();

    try index.put(try makeTestEntry(alloc, "/home/u/Documents/quantum/notes.pdf", .{
        .title = "Lab Notes",
        .modified = 100,
    }));
    try index.put(try makeTestEntry(alloc, "/home/u/Documents/papers/nielsen.pdf", .{
        .title = "Quantum Computation",
        .author = "Michael Nielsen",
        .year = 2010,
        .modified = 50,
    }));
    try index.put(try makeTestEntry(alloc, "/home/u/Documents/books/intro.pdf", .{
        .title = "Introduction to Quantum Physics",
        .author = "Griffiths",
        .opened = 500,
    }));

    const results = try searchEntries(alloc, &index, null, &.{"quantum"}, max_results);
    defer alloc.free(results);

    try std.testing.expectEqual(@as(usize, 3), results.len);
    // Title prefix ("Quantum Computation") beats mid-title + recents bonus (40 vs 25+8=33)
    try std.testing.expectEqualStrings("/home/u/Documents/papers/nielsen.pdf", results[0].entry.path);
    try std.testing.expectEqualStrings("/home/u/Documents/books/intro.pdf", results[1].entry.path);
    try std.testing.expectEqualStrings("/home/u/Documents/quantum/notes.pdf", results[2].entry.path);

    // Multi-term AND across title + year
    const narrow = try searchEntries(alloc, &index, &.{ results[0].entry.path, results[1].entry.path }, &.{ "quantum", "2010" }, max_results);
    defer alloc.free(narrow);
    try std.testing.expectEqual(@as(usize, 1), narrow.len);
    try std.testing.expectEqualStrings("/home/u/Documents/papers/nielsen.pdf", narrow[0].entry.path);
}

test "index merges recent opened timestamp into existing collection entry" {
    const alloc = std.testing.allocator;
    var index = Index.init(alloc);
    defer index.deinit();

    try index.put(try makeTestEntry(alloc, "/docs/paper.pdf", .{
        .title = "Attention Is All You Need",
        .author = "Vaswani et al.",
        .keywords = "transformers, nlp",
        .year = 2017,
    }));
    try index.put(try makeTestEntry(alloc, "/docs/paper.pdf", .{
        .title = "Ignored Duplicate Title",
        .opened = 1_700_000_000,
    }));

    try std.testing.expectEqual(@as(usize, 1), index.entries.items.len);
    const e = index.get("/docs/paper.pdf").?;
    try std.testing.expectEqualStrings("Attention Is All You Need", e.title.?);
    try std.testing.expectEqualStrings("transformers, nlp", e.keywords.?);
    try std.testing.expectEqual(@as(i64, 1_700_000_000), e.opened);
}

test "empty or whitespace queries return no results" {
    const alloc = std.testing.allocator;
    var index = Index.init(alloc);
    defer index.deinit();
    try index.put(try makeTestEntry(alloc, "/docs/a.pdf", .{ .title = "Alpha" }));

    const r1 = try searchEntries(alloc, &index, null, &.{}, max_results);
    defer alloc.free(r1);
    try std.testing.expectEqual(@as(usize, 0), r1.len);

    const r2 = try searchEntries(alloc, &index, null, &.{ "   ", "\t" }, max_results);
    defer alloc.free(r2);
    try std.testing.expectEqual(@as(usize, 0), r2.len);
}

test "description formats author+year, year+format, or tilde-shortened folder" {
    const alloc = std.testing.allocator;
    var buf: [256]u8 = undefined;

    const e1 = try makeTestEntry(alloc, "/home/adria/Documents/a.pdf", .{ .author = "Ada Lovelace", .year = 1843 });
    defer e1.deinit(alloc);
    try std.testing.expectEqualStrings("Ada Lovelace · 1843", formatDescription(&e1, "/home/adria", &buf));

    const e2 = try makeTestEntry(alloc, "/home/adria/Documents/Papers/b.pdf", .{ .year = 2024, .format = "PDF 1.7" });
    defer e2.deinit(alloc);
    try std.testing.expectEqualStrings("2024 · PDF 1.7", formatDescription(&e2, "/home/adria", &buf));

    const e3 = try makeTestEntry(alloc, "/home/adria/Documents/Papers/c.epub", .{});
    defer e3.deinit(alloc);
    try std.testing.expectEqualStrings("~/Documents/Papers", formatDescription(&e3, "/home/adria", &buf));
    try std.testing.expectEqualStrings("application-epub+zip", fallbackIconName(&e3));
}
