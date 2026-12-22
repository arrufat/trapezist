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

const bus_name: [:0]const u8 = App.app_id ++ ".SearchProvider";
const object_path: [:0]const u8 = if (builtin.mode == .debug)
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
const Entry = struct {
    path: [:0]u8,
    details: library.Details = .{},
    /// Unix seconds when last opened in Trapezist (0 if only in collection).
    opened: i64 = 0,
    /// File modification time in Unix seconds (0 if unknown).
    modified: i64 = 0,

    fn deinit(self: Entry, allocator: Allocator) void {
        allocator.free(self.path);
        self.details.deinit(allocator);
    }

    fn displayName(self: *const Entry) [:0]const u8 {
        if (self.details.title) |t| if (t.len > 0) return t;
        return ui.basename(self.path);
    }
};

/// In-memory merged index of collection and recent documents.
const Index = struct {
    allocator: Allocator,
    entries: std.ArrayList(Entry) = .empty,
    /// Path -> position in `entries`, keys borrowed from `entries[i].path`.
    positions: std.StringHashMapUnmanaged(usize) = .empty,
    collection_mtime: i64 = -1,
    recents_mtime: i64 = -1,
    loaded: bool = false,

    fn init(allocator: Allocator) Index {
        return .{ .allocator = allocator };
    }

    fn deinit(self: *Index) void {
        self.clear();
        self.entries.deinit(self.allocator);
        self.positions.deinit(self.allocator);
    }

    fn clear(self: *Index) void {
        for (self.entries.items) |e| e.deinit(self.allocator);
        self.entries.clearRetainingCapacity();
        self.positions.clearRetainingCapacity();
    }

    fn get(self: *const Index, path: []const u8) ?*const Entry {
        const pos = self.positions.get(path) orelse return null;
        return &self.entries.items[pos];
    }

    /// Add or merge `entry` into the index, always taking ownership of its allocations.
    fn put(self: *Index, entry: Entry) Allocator.Error!void {
        var incoming = entry;
        errdefer incoming.deinit(self.allocator);

        try self.entries.ensureUnusedCapacity(self.allocator, 1);
        const gop = try self.positions.getOrPut(self.allocator, incoming.path);
        if (gop.found_existing) {
            const existing = &self.entries.items[gop.value_ptr.*];
            if (incoming.opened > existing.opened) existing.opened = incoming.opened;
            if (incoming.modified > existing.modified) existing.modified = incoming.modified;
            if (incoming.details.locked) existing.details.locked = true;
            if (existing.details.year == null) existing.details.year = incoming.details.year;
            inline for (.{ "title", "author", "subject", "keywords", "format" }) |field| {
                if (@field(existing.details, field) == null and @field(incoming.details, field) != null) {
                    @field(existing.details, field) = @field(incoming.details, field);
                    @field(incoming.details, field) = null;
                }
            }
            incoming.deinit(self.allocator);
            return;
        }
        gop.value_ptr.* = self.entries.items.len;
        self.entries.appendAssumeCapacity(incoming);
    }

    /// Reload from disk if either `collection.ini` or `recents.ini` changed.
    fn reloadIfChanged(self: *Index, io: Io) void {
        const col_mtime = collection.cacheVersion(io);
        const rec_mtime = recents.listVersion(io);
        if (self.loaded and col_mtime == self.collection_mtime and rec_mtime == self.recents_mtime) return;

        self.clear();
        self.loadCollection(io);
        self.loadRecents(io);
        self.collection_mtime = col_mtime;
        self.recents_mtime = rec_mtime;
        self.loaded = true;
    }

    fn loadCollection(self: *Index, io: Io) void {
        var cached = collection.readCache(self.allocator, io);
        defer {
            for (cached.items) |item| item.deinit(self.allocator);
            cached.deinit(self.allocator);
        }
        self.entries.ensureUnusedCapacity(self.allocator, cached.items.len) catch {};
        self.positions.ensureUnusedCapacity(self.allocator, @intCast(cached.items.len)) catch {};
        while (cached.pop()) |item| {
            self.put(.{
                .path = item.path,
                .details = item.details,
                .modified = item.modified,
            }) catch break;
        }
    }

    fn loadRecents(self: *Index, io: Io) void {
        var list = recents.load(self.allocator, io);
        defer list.deinit();
        self.entries.ensureUnusedCapacity(self.allocator, list.items.items.len) catch {};
        self.positions.ensureUnusedCapacity(self.allocator, @intCast(list.items.items.len)) catch {};
        while (list.items.pop()) |r| {
            self.put(.{
                .path = r.path,
                .details = .{
                    .title = r.title,
                    .author = r.author,
                    .format = r.format,
                    .locked = r.locked,
                },
                .opened = r.opened,
            }) catch break;
        }
    }
};

const Scored = struct {
    entry: *const Entry,
    score: u32,
};

fn containsOpt(field: ?[:0]const u8, term: []const u8) bool {
    const text = field orelse return false;
    return std.ascii.findIgnoreCase(text, term) != null;
}

fn isDigits(text: []const u8) bool {
    if (text.len == 0 or text.len > 5) return false;
    for (text) |ch| if (!std.ascii.isDigit(ch)) return false;
    return true;
}

/// Relevance score for `entry` matching every non-empty term in `trimmed_terms`, or null if any misses.
fn scoreEntry(entry: *const Entry, trimmed_terms: []const []const u8) ?u32 {
    if (trimmed_terms.len == 0) return null;
    const base = ui.basename(entry.path);
    const title: ?[:0]const u8 = if (entry.details.title) |t| if (t.len > 0) t else null else null;
    var year_buf: [8]u8 = undefined;
    var year_str: ?[]const u8 = null;
    var total: u32 = 0;

    for (trimmed_terms) |term| {
        const best: u32 = if ((title != null and std.ascii.startsWithIgnoreCase(title.?, term)) or
            std.ascii.startsWithIgnoreCase(base, term))
            40
        else if ((title != null and std.ascii.findIgnoreCase(title.?, term) != null) or
            std.ascii.findIgnoreCase(base, term) != null)
            25
        else if (containsOpt(entry.details.author, term))
            15
        else if (containsOpt(entry.details.keywords, term) or
            containsOpt(entry.details.subject, term) or
            yearMatches(entry.details.year, term, &year_buf, &year_str))
            10
        else if (std.ascii.findIgnoreCase(entry.path, term) != null)
            5
        else
            return null;
        total +|= best;
    }
    if (entry.opened > 0) total +|= 8;
    return total;
}

fn yearMatches(year: ?u16, term: []const u8, buf: *[8]u8, cached: *?[]const u8) bool {
    const y = year orelse return false;
    if (!isDigits(term)) return false;
    const str = cached.* orelse blk: {
        const formatted = std.fmt.bufPrint(buf, "{d}", .{y}) catch return false;
        cached.* = formatted;
        break :blk formatted;
    };
    return std.mem.find(u8, str, term) != null;
}

/// Rank all entries in `index` matching `terms` (or only `subset` when shorter than `full_limit`).
fn searchEntries(
    allocator: Allocator,
    index: *const Index,
    subset: ?[]const []const u8,
    terms: []const []const u8,
    full_limit: usize,
) Allocator.Error![]Scored {
    var stack_terms: [16][]const u8 = undefined;
    var heap_terms: std.ArrayList([]const u8) = .empty;
    defer heap_terms.deinit(allocator);

    var n_terms: usize = 0;
    for (terms) |raw| {
        const t = std.mem.trim(u8, raw, " \t\r\n");
        if (t.len == 0) continue;
        if (heap_terms.items.len == 0 and n_terms < stack_terms.len) {
            stack_terms[n_terms] = t;
            n_terms += 1;
        } else {
            if (heap_terms.items.len == 0) try heap_terms.appendSlice(allocator, stack_terms[0..n_terms]);
            try heap_terms.append(allocator, t);
        }
    }
    const trimmed = if (heap_terms.items.len > 0) heap_terms.items else stack_terms[0..n_terms];
    if (trimmed.len == 0) return &.{};

    var out: std.ArrayList(Scored) = .empty;
    errdefer out.deinit(allocator);

    const narrow = if (subset) |prev| if (prev.len < full_limit) prev else null else null;
    if (narrow) |prev| {
        for (prev) |path| {
            const entry = index.get(path) orelse continue;
            const s = scoreEntry(entry, trimmed) orelse continue;
            try out.append(allocator, .{ .entry = entry, .score = s });
        }
    } else {
        for (index.entries.items) |*entry| {
            const s = scoreEntry(entry, trimmed) orelse continue;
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

    return out.toOwnedSlice(allocator);
}

/// Concise subtitle for GNOME Shell's result row: author/year, year/format, or parent folder.
fn formatDescription(entry: *const Entry, home_dir: ?[]const u8, buf: []u8) [:0]const u8 {
    if (entry.details.author) |author| {
        if (author.len > 0) {
            if (entry.details.year) |year| {
                return std.fmt.bufPrintSentinel(buf, "{s} · {d}", .{ author, year }, 0) catch ui.copyZTrunc(buf, author);
            }
            return ui.copyZTrunc(buf, author);
        }
    }
    if (entry.details.year) |year| {
        if (entry.details.format) |fmt| {
            if (fmt.len > 0) {
                return std.fmt.bufPrintSentinel(buf, "{d} · {s}", .{ year, fmt }, 0) catch ui.copyZTrunc(buf, fmt);
            }
        }
        return std.fmt.bufPrintSentinel(buf, "{d}", .{year}, 0) catch "";
    }
    const dir = Io.Dir.path.dirname(entry.path) orelse return "";
    return ui.abbreviateHome(buf, dir, home_dir) orelse ui.copyZTrunc(buf, dir);
}

/// Fallback themed icon name when no cached cover PNG is available.
fn fallbackIconName(entry: *const Entry) [:0]const u8 {
    if (library.isPdf(entry.details.format, entry.path)) return "application-pdf";
    if (std.ascii.endsWithIgnoreCase(entry.path, ".epub")) return "application-epub+zip";
    return "x-office-document";
}

// ---- Headless GDBus service ----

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

    fn unregister(self: *Service) void {
        const conn = self.conn orelse return;
        if (self.reg_id != 0) {
            _ = c.g_dbus_connection_unregister_object(conn, self.reg_id);
            self.reg_id = 0;
        }
        c.g_object_unref(conn);
        self.conn = null;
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
    // Unregister the exported object before releasing the bus name ownership.
    defer service.unregister();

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
    self.unregister();
    self.conn = ui.cast(*c.GDBusConnection, c.g_object_ref(connection));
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
    ui.cast(*Service, userdata orelse return).resetTimeout();
}

fn onNameLost(_: ?*c.GDBusConnection, _: ?[*:0]const u8, userdata: ?*anyopaque) callconv(.c) void {
    c.g_main_loop_quit(ui.cast(*Service, userdata orelse return).loop);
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
    for (0..len) |i| slices[i] = std.mem.span(raw[i].?);
    return slices;
}

fn returnSingle(inv: *c.GDBusMethodInvocation, value: ?*c.GVariant) void {
    var children = [1]?*c.GVariant{value};
    c.g_dbus_method_invocation_return_value(inv, c.g_variant_new_tuple(&children, 1));
}

fn returnStrv(inv: *c.GDBusMethodInvocation, ptrs: []const [*:0]const u8) void {
    returnSingle(inv, c.g_variant_new_strv(
        if (ptrs.len == 0) null else @ptrCast(ptrs.ptr),
        @intCast(ptrs.len),
    ));
}

fn handleSearch(self: *Service, inv: *c.GDBusMethodInvocation, params: *c.GVariant, subsearch: bool) void {
    self.index.reloadIfChanged(self.io);

    const prev_var = if (subsearch) c.g_variant_get_child_value(params, 0) else null;
    defer if (prev_var) |v| c.g_variant_unref(v);
    const terms_var = c.g_variant_get_child_value(params, if (subsearch) 1 else 0) orelse return returnStrv(inv, &.{});
    defer c.g_variant_unref(terms_var);

    const prev: ?[][]const u8 = if (prev_var) |v| (readStrv(self.allocator, v) catch null) else null;
    defer if (prev) |p| self.allocator.free(p);

    const terms = readStrv(self.allocator, terms_var) catch return returnStrv(inv, &.{});
    defer self.allocator.free(terms);

    const matches = searchEntries(self.allocator, &self.index, prev, terms, max_results) catch return returnStrv(inv, &.{});
    defer self.allocator.free(matches);

    // Filter deleted files before capping so missing entries don't push the count below
    // `max_results` and cause a later `GetSubsearchResultSet` to miss truncated matches.
    var ptrs: [max_results][*:0]const u8 = undefined;
    var count: usize = 0;
    for (matches) |m| {
        if (!ui.exists(self.io, m.entry.path)) continue;
        ptrs[count] = m.entry.path.ptr;
        count += 1;
        if (count == max_results) break;
    }
    returnStrv(inv, ptrs[0..count]);
}

fn handleGetResultMetas(self: *Service, inv: *c.GDBusMethodInvocation, params: *c.GVariant) void {
    if (!self.index.loaded) self.index.reloadIfChanged(self.io);

    var metas_builder: c.GVariantBuilder = undefined;
    c.g_variant_builder_init(&metas_builder, c.g_variant_type_checked_("aa{sv}"));

    const ids_var = c.g_variant_get_child_value(params, 0) orelse return returnSingle(inv, c.g_variant_builder_end(&metas_builder));
    defer c.g_variant_unref(ids_var);

    const home_ptr = c.g_get_home_dir();
    const home: ?[]const u8 = if (home_ptr) |h| std.mem.span(h) else null;
    const count = @min(c.g_variant_n_children(ids_var), max_results);

    for (0..count) |i| {
        const id_var = c.g_variant_get_child_value(ids_var, i) orelse continue;
        defer c.g_variant_unref(id_var);
        const id_ptr = c.g_variant_get_string(id_var, null) orelse continue;
        const entry = self.index.get(std.mem.span(id_ptr)) orelse continue;

        var dict: c.GVariantBuilder = undefined;
        c.g_variant_builder_init(&dict, c.g_variant_type_checked_("a{sv}"));

        addDictString(&dict, "id", entry.path);
        addDictString(&dict, "name", entry.displayName());

        var desc_buf: [512]u8 = undefined;
        const desc = formatDescription(entry, home, &desc_buf);
        if (desc.len > 0) addDictString(&dict, "description", desc);

        if (serializedCoverIcon(self, entry)) |icon_var| {
            // `g_icon_serialize` returns a non-floating full ref, so unref after wrapping.
            defer c.g_variant_unref(icon_var);
            addDictVariant(&dict, "icon", icon_var);
        } else {
            addDictString(&dict, "gicon", fallbackIconName(entry));
        }

        c.g_variant_builder_add_value(&metas_builder, c.g_variant_builder_end(&dict));
    }

    returnSingle(inv, c.g_variant_builder_end(&metas_builder));
}

/// Serialize the cached cover PNG as a `GBytesIcon` so thumbnails work both natively and in Flatpak.
fn serializedCoverIcon(self: *Service, entry: *const Entry) ?*c.GVariant {
    if (entry.details.locked) return null;
    var path_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const cover_path = covers.filePath(&path_buf, entry.path, .cover) orelse return null;

    const file = Io.Dir.cwd().openFile(self.io, cover_path, .{}) catch return null;
    defer file.close(self.io);
    const stat = file.stat(self.io) catch return null;
    if (stat.size == 0 or stat.size > max_cover_bytes) return null;
    const size: usize = @intCast(stat.size);

    const buf: [*]u8 = @ptrCast(c.g_malloc(size) orelse return null);
    const n = file.readPositionalAll(self.io, buf[0..size], 0) catch {
        c.g_free(buf);
        return null;
    };
    if (n == 0) {
        c.g_free(buf);
        return null;
    }

    const gbytes = c.g_bytes_new_take(buf, n) orelse {
        c.g_free(buf);
        return null;
    };
    defer c.g_bytes_unref(gbytes);
    const icon = c.g_bytes_icon_new(gbytes) orelse return null;
    defer c.g_object_unref(icon);
    return c.g_icon_serialize(icon);
}

fn addDictString(dict: *c.GVariantBuilder, key: [:0]const u8, value: [:0]const u8) void {
    const str = c.g_variant_new_string(value.ptr) orelse return;
    addDictVariant(dict, key, str);
}

fn addDictVariant(dict: *c.GVariantBuilder, key: [:0]const u8, value: *c.GVariant) void {
    const entry = c.g_variant_new_dict_entry(
        c.g_variant_new_string(key.ptr),
        c.g_variant_new_variant(value),
    );
    c.g_variant_builder_add_value(dict, entry);
}

fn handleActivateResult(self: *Service, inv: *c.GDBusMethodInvocation, params: *c.GVariant) void {
    defer c.g_dbus_method_invocation_return_value(inv, null);
    const id_var = c.g_variant_get_child_value(params, 0) orelse return;
    defer c.g_variant_unref(id_var);
    const id_ptr = c.g_variant_get_string(id_var, null) orelse return;
    const path = std.mem.span(id_ptr);
    if (path.len > 0) spawnApp(self, &.{ "--", path });
}

fn handleLaunchSearch(self: *Service, inv: *c.GDBusMethodInvocation, params: *c.GVariant) void {
    defer c.g_dbus_method_invocation_return_value(inv, null);
    const terms_var = c.g_variant_get_child_value(params, 0) orelse return;
    defer c.g_variant_unref(terms_var);
    const terms = readStrv(self.allocator, terms_var) catch return;
    defer self.allocator.free(terms);
    const joined = std.mem.joinZ(self.allocator, " ", terms) catch return;
    defer self.allocator.free(joined);
    if (joined.len > 0) {
        spawnApp(self, &.{ "--search", joined });
    } else {
        spawnApp(self, &.{});
    }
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

// ---- Unit tests ----

const TestEntryOpts = struct {
    title: ?[]const u8 = null,
    author: ?[]const u8 = null,
    subject: ?[]const u8 = null,
    keywords: ?[]const u8 = null,
    format: ?[]const u8 = null,
    year: ?u16 = null,
    opened: i64 = 0,
    modified: i64 = 0,
    locked: bool = false,
};

fn makeTestEntry(allocator: Allocator, path: []const u8, opts: TestEntryOpts) !Entry {
    var out: Entry = .{
        .path = try allocator.dupeSentinel(u8, path, 0),
        .details = .{ .year = opts.year, .locked = opts.locked },
        .opened = opts.opened,
        .modified = opts.modified,
    };
    errdefer out.deinit(allocator);
    inline for (.{ "title", "author", "subject", "keywords", "format" }) |field| {
        if (@field(opts, field)) |v| @field(out.details, field) = try allocator.dupeSentinel(u8, v, 0);
    }
    return out;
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
    // Title prefix ("Quantum Computation") beats mid-title + recents bonus (40 vs 25+8=33).
    try std.testing.expectEqualStrings("/home/u/Documents/papers/nielsen.pdf", results[0].entry.path);
    try std.testing.expectEqualStrings("/home/u/Documents/books/intro.pdf", results[1].entry.path);
    try std.testing.expectEqualStrings("/home/u/Documents/quantum/notes.pdf", results[2].entry.path);

    // Multi-term AND across title + year.
    const narrow = try searchEntries(alloc, &index, &.{ results[0].entry.path, results[1].entry.path }, &.{ "quantum", "2010" }, max_results);
    defer alloc.free(narrow);
    try std.testing.expectEqual(@as(usize, 1), narrow.len);
    try std.testing.expectEqualStrings("/home/u/Documents/papers/nielsen.pdf", narrow[0].entry.path);
}

test "index merges recent opened timestamp and missing fields across duplicates" {
    const alloc = std.testing.allocator;
    var index = Index.init(alloc);
    defer index.deinit();

    try index.put(try makeTestEntry(alloc, "/docs/paper.pdf", .{
        .title = "Attention Is All You Need",
        .opened = 1_700_000_000,
    }));
    try index.put(try makeTestEntry(alloc, "/docs/paper.pdf", .{
        .title = "Ignored Duplicate Title",
        .author = "Vaswani et al.",
        .keywords = "transformers, nlp",
        .year = 2017,
    }));

    try std.testing.expectEqual(@as(usize, 1), index.entries.items.len);
    const e = index.get("/docs/paper.pdf").?;
    try std.testing.expectEqualStrings("Attention Is All You Need", e.details.title.?);
    try std.testing.expectEqualStrings("Vaswani et al.", e.details.author.?);
    try std.testing.expectEqualStrings("transformers, nlp", e.details.keywords.?);
    try std.testing.expectEqual(@as(?u16, 2017), e.details.year);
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
    try std.testing.expectEqualStrings("~/Documents/Papers", formatDescription(&e3, "/home/adria/", &buf));
    try std.testing.expectEqualStrings("application-epub+zip", fallbackIconName(&e3));

    const e4 = try makeTestEntry(alloc, "/home/adria/book.pdf", .{ .author = "" });
    defer e4.deinit(alloc);
    try std.testing.expectEqualStrings("~", formatDescription(&e4, "/home/adria", &buf));
}
