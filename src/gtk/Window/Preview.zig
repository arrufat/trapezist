//! The start page sidebar's look into the selected recent document: its pages, outline,
//! annotations and search. The document opens only for those, once the selection settles,
//! and opening it for reading then takes it over, already open, with the search going on
const Preview = @This();

const std = @import("std");
const c = @import("c");

const Document = @import("core").Document;
const Window = @import("../Window.zig");
const Sidebar = @import("../Sidebar.zig");
const Renderer = @import("../Renderer.zig");
const Canvas = @import("../Canvas.zig");
const Session = @import("Session.zig");
const Search = @import("core").Search;
const draw = @import("../draw.zig");
const ui = @import("../ui.zig");
const i18n = @import("../i18n.zig");
const tr = i18n.tr;
const cast = ui.cast;

const log = std.log.scoped(.preview);

/// How long the selection stays on a card before its document opens
const SETTLE_MS = 200;
/// Main-thread time spent searching per idle callback before yielding to the UI
const SEARCH_SLICE_US: i64 = 8_000;
const THUMB_CACHE_BYTES = 64 * 1024 * 1024;

sidebar: *Sidebar,
thumbs: ui.TextureCache,
/// The card selected, to preview, and the page where reading stopped
wanted: ?[:0]u8 = null,
wanted_page: usize = 0,
/// The document open, and its path
doc: ?*Document = null,
path: ?[:0]u8 = null,
renderer: ?*Renderer = null,
completed: std.ArrayList(Renderer.CompletedRender) = .empty,
/// Pending open, once the selection settles
settle_timer: c.guint = 0,
/// A place chosen in the preview, to open the document at: a page, or a search match
jump: ?union(enum) { page: struct { index: usize, y_pt: f32 }, match: usize } = null,
jump_idle: c.guint = 0,
/// The search entry is shown; the query is searched for in each document previewed
searching: bool = false,
search: Search,
search_idle: c.guint = 0,

fn window(self: *Preview) *Window {
    return @fieldParentPtr("preview", self);
}

pub fn init(allocator: std.mem.Allocator, sidebar: *Sidebar) Preview {
    return .{ .sidebar = sidebar, .thumbs = .init(allocator, THUMB_CACHE_BYTES), .search = .init(allocator) };
}

pub fn connect(self: *Preview) void {
    self.sidebar.search = &self.search;
    ui.connect(self.sidebar.search_toggle, "toggled", &onSearchToggled, self);
    ui.connect(self.sidebar.search_entry, "search-changed", &onSearchChanged, self);
    ui.connect(self.sidebar.search_entry, "activate", &onSearchActivate, self);
    ui.connect(self.sidebar.search_entry, "stop-search", &onSearchStop, self);
}

pub fn deinit(self: *Preview) void {
    const allocator = self.window().allocator;
    // The window's widgets are gone by now
    self.cancelSettle();
    self.close(false);
    if (self.wanted) |w| allocator.free(w);
    if (self.jump_idle != 0) _ = c.g_source_remove(self.jump_idle);
    self.search.deinit();
    self.completed.deinit(allocator);
    self.sidebar.deinit();
    self.thumbs.deinit();
}

/// Preview `path`, opened at `page` when last read; null for none or several selected
pub fn want(self: *Preview, path: ?[]const u8, page: usize) void {
    self.cancelSettle();
    self.sidebar.showDocumentTabs(path != null);
    const p = path orelse {
        self.leaveSearch();
        return self.release();
    };
    if (self.path) |shown| if (std.mem.eql(u8, shown, p)) {
        self.setWanted(p, page);
        self.sidebar.setActivePage(page);
        return;
    };
    self.close(true);
    self.setWanted(p, page);
    if (self.needsDocument()) {
        self.settle_timer = c.g_timeout_add(SETTLE_MS, &onSettled, self);
    }
}

/// Close the document and forget the selection, as the window shows one of its own
pub fn release(self: *Preview) void {
    self.cancelSettle();
    self.close(true);
    if (self.wanted) |w| self.window().allocator.free(w);
    self.wanted = null;
}

pub fn setVisible(self: *Preview, visible: bool) void {
    self.sidebar.setVisible(visible);
    if (visible) self.openIfShown();
}

/// The document previewed at `path`, handed over to be read: the preview lets go of it
pub fn take(self: *Preview, path: []const u8) ?*Document {
    const shown = self.path orelse return null;
    if (!std.mem.eql(u8, shown, path)) return null;
    const doc = self.doc.?;
    self.doc = null;
    self.close(true);
    log.info("handed over {s}", .{path});
    return doc;
}

fn setWanted(self: *Preview, path: []const u8, page: usize) void {
    const allocator = self.window().allocator;
    self.wanted_page = page;
    if (self.wanted) |w| if (std.mem.eql(u8, w, path)) return;
    const copy = allocator.dupeSentinel(u8, path, 0) catch return;
    if (self.wanted) |w| allocator.free(w);
    self.wanted = copy;
}

fn cancelSettle(self: *Preview) void {
    if (self.settle_timer != 0) _ = c.g_source_remove(self.settle_timer);
    self.settle_timer = 0;
}

fn onSettled(userdata: ?*anyopaque) callconv(.c) c.gboolean {
    const self: *Preview = cast(*Preview, userdata orelse return c.G_SOURCE_REMOVE);
    self.settle_timer = 0;
    self.openIfShown();
    return c.G_SOURCE_REMOVE;
}

/// Its tabs or search show the document, not only its details
fn needsDocument(self: *const Preview) bool {
    return self.sidebar.visible and (self.searching or self.sidebar.documentTabShown());
}

/// Open the selected document, if one of its tabs is shown and it isn't open yet
fn openIfShown(self: *Preview) void {
    if (!self.needsDocument()) return;
    const wanted = self.wanted orelse return;
    if (self.path != null) return;
    // Still settling: its timer opens it
    if (self.settle_timer != 0) return;
    self.open(wanted);
}

fn open(self: *Preview, path: [:0]const u8) void {
    const w = self.window();
    var err_buf: [256]u8 = @splat(0);
    const started = c.g_get_monotonic_time();
    const doc = Document.openWithLayout(w.allocator, w.io, path, null, Session.bookLayout(), Document.default_store, &err_buf) catch |err| {
        log.info("can't preview {s}: {s}", .{ path, @errorName(err) });
        return;
    };
    const renderer = Renderer.init(w.allocator, w.io, doc, &onRenderedIdle, self) catch {
        doc.deinit();
        return;
    };
    const copy = w.allocator.dupeSentinel(u8, path, 0) catch {
        renderer.deinit();
        doc.deinit();
        return;
    };
    log.info("opened {s} in {d} ms", .{ path, @divTrunc(c.g_get_monotonic_time() - started, 1000) });
    self.doc = doc;
    self.renderer = renderer;
    self.path = copy;
    self.sidebar.loadDocument(doc, renderer, Canvas.getSurfaceScale(self.sidebar.thumb_canvas));
    self.sidebar.setActivePage(self.wanted_page);
    if (self.searching) self.performSearch();
}

/// Close the document open, keeping the selection; the sidebar is left as it is without
/// `update_ui`, as the window goes
fn close(self: *Preview, update_ui: bool) void {
    const allocator = self.window().allocator;
    self.stopSearchScan();
    self.search.clear();
    if (update_ui) {
        self.sidebar.searchCleared();
        self.sidebar.setSearchStatus("");
    }
    self.sidebar.clear(update_ui);
    if (self.renderer) |r| r.deinit();
    self.renderer = null;
    self.thumbs.clear();
    if (self.doc) |d| d.deinit();
    self.doc = null;
    if (self.path) |p| allocator.free(p);
    self.path = null;
}

fn onRenderedIdle(userdata: ?*anyopaque) callconv(.c) void {
    const self: *Preview = cast(*Preview, userdata orelse return);
    const r = self.renderer orelse return;
    self.completed.clearRetainingCapacity();
    if (r.drainCompleted(&self.completed)) self.sidebar.scheduleVisibleThumbnails();
    var rendered = false;
    for (self.completed.items) |item| {
        const t = draw.textureFromRgba(
            item.pixmap.samples,
            item.pixmap.len,
            item.pixmap.width,
            item.pixmap.height,
            item.pixmap.stride,
            false,
            &Document.freeSamples,
        ) orelse {
            item.pixmap.deinit();
            continue;
        };
        self.thumbs.put(item.key.cache_key, t, item.pixmap.len) catch draw.unref(t);
        rendered = true;
    }
    if (rendered) self.sidebar.thumbnailsRendered();
}

/// Clicks in the preview open the document there; its menus are the open document's
pub fn onSidebarEvent(userdata: ?*anyopaque, event: Sidebar.Event) void {
    const self: *Preview = cast(*Preview, userdata orelse return);
    switch (event) {
        .tab_shown => self.openIfShown(),
        .jump => |e| self.openAt(.{ .page = .{ .index = e.page, .y_pt = e.y_pt } }),
        .select_annot => |e| self.openAt(.{ .page = .{ .index = e.page, .y_pt = e.y_pt } }),
        .search_result => |index| self.openAt(.{ .match = index }),
        .search_options => self.performSearch(),
        else => {},
    }
}

/// Once out of the sidebar's handler, as opening the document clears the sidebar
fn openAt(self: *Preview, jump: @FieldType(Preview, "jump")) void {
    if (self.path == null) return;
    self.jump = jump;
    if (self.jump_idle == 0) self.jump_idle = c.g_idle_add(&onJumpIdle, self);
}

fn onJumpIdle(userdata: ?*anyopaque) callconv(.c) c.gboolean {
    const self: *Preview = cast(*Preview, userdata orelse return c.G_SOURCE_REMOVE);
    self.jump_idle = 0;
    const jump = self.jump orelse return c.G_SOURCE_REMOVE;
    self.jump = null;
    const w = self.window();
    const path = self.path orelse return c.G_SOURCE_REMOVE;
    var buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    const path_z = std.fmt.bufPrintSentinel(&buf, "{s}", .{path}, 0) catch return c.G_SOURCE_REMOVE;
    // Kept from the preview, which lets go of the document and its search
    var search: Search = .init(w.allocator);
    defer search.deinit();
    std.mem.swap(Search, &search, &self.search);
    const options = self.sidebar.searchOptions();
    self.stopSearchScan();
    w.session.open(path_z);
    if (w.doc == null) return c.G_SOURCE_REMOVE;
    switch (jump) {
        .page => |p| w.jumpTo(p.index, p.y_pt),
        .match => |index| w.find.adopt(&search, index, options),
    }
    return c.G_SOURCE_REMOVE;
}

// ---------------- Search ----------------

fn entry(self: *Preview) *c.GtkEditable {
    return cast(*c.GtkEditable, self.sidebar.search_entry);
}

fn enterSearch(self: *Preview) void {
    if (!self.searching) {
        self.searching = true;
        self.sidebar.setSearchMode(true);
    }
    _ = c.gtk_widget_grab_focus(cast(*c.GtkWidget, self.entry()));
    c.gtk_editable_select_region(self.entry(), 0, -1);
    // Searching needs the document, now
    if (self.settle_timer != 0) {
        self.cancelSettle();
    }
    self.openIfShown();
}

fn leaveSearch(self: *Preview) void {
    if (!self.searching) return;
    self.searching = false;
    self.sidebar.setSearchMode(false);
    c.gtk_editable_set_text(self.entry(), "");
    self.clearSearch();
}

fn stopSearchScan(self: *Preview) void {
    if (self.search_idle != 0) _ = c.g_source_remove(self.search_idle);
    self.search_idle = 0;
}

fn clearSearch(self: *Preview) void {
    self.stopSearchScan();
    self.search.clear();
    self.sidebar.searchCleared();
    self.sidebar.setSearchStatus("");
}

/// Search the document open for the entry's text, all of it from the first page
fn performSearch(self: *Preview) void {
    self.stopSearchScan();
    const query = std.mem.span(c.gtk_editable_get_text(self.entry()));
    const doc = self.doc orelse return self.clearSearch();
    if (query.len == 0) return self.clearSearch();
    const options = self.sidebar.searchOptions();
    self.search.start(doc.pageCount(), query, 0, options) catch return self.clearSearch();
    self.sidebar.searchCleared();
    if (!doc.searchNeedleValid(self.search.needleText(), options)) {
        self.clearSearch();
        self.sidebar.setSearchStatus(tr("Invalid pattern"));

        return;
    }
    self.updateSearchStatus();
    self.search_idle = c.g_idle_add(&onSearchIdle, self);
}

fn onSearchIdle(userdata: ?*anyopaque) callconv(.c) c.gboolean {
    const self: *Preview = cast(*Preview, userdata orelse return c.G_SOURCE_REMOVE);
    const doc = self.doc orelse {
        self.search_idle = 0;
        return c.G_SOURCE_REMOVE;
    };
    const deadline = c.g_get_monotonic_time() + SEARCH_SLICE_US;
    while (self.search.isRunning()) {
        const before = self.search.matches.items.len;
        if (self.search.stepPage(doc)) |idx| self.sidebar.searchInserted(idx, self.search.matches.items.len - before);
        if (c.g_get_monotonic_time() >= deadline) break;
    }
    const running = self.search.isRunning();
    if (!running) self.search_idle = 0;
    self.updateSearchStatus();
    return @intFromBool(running);
}

fn updateSearchStatus(self: *Preview) void {
    const n = self.search.matches.items.len;
    const running = self.search.isRunning();
    if (n == 0) {
        const q = std.mem.span(c.gtk_editable_get_text(self.entry()));
        self.sidebar.setSearchStatus(if (q.len == 0) "" else if (running) tr("Searching…") else tr("No matches"));
        return;
    }
    var buf: [32]u8 = undefined;
    const txt = std.fmt.bufPrintSentinel(&buf, "{d}{s}", .{ n, if (running) "+" else "" }, 0) catch "";
    self.sidebar.setSearchStatus(txt.ptr);
}

fn onSearchToggled(btn: *c.GtkToggleButton, userdata: ?*anyopaque) callconv(.c) void {
    const self: *Preview = cast(*Preview, userdata orelse return);
    const active = c.gtk_toggle_button_get_active(btn) != 0;
    if (active == self.searching) return;
    if (active) self.enterSearch() else self.leaveSearch();
}

fn onSearchChanged(_: *c.GtkSearchEntry, userdata: ?*anyopaque) callconv(.c) void {
    cast(*Preview, userdata orelse return).performSearch();
}

/// Enter opens the document at the first match
fn onSearchActivate(_: *c.GtkSearchEntry, userdata: ?*anyopaque) callconv(.c) void {
    const self: *Preview = cast(*Preview, userdata orelse return);
    if (self.search.matches.items.len > 0) self.openAt(.{ .match = 0 });
}

fn onSearchStop(_: *c.GtkSearchEntry, userdata: ?*anyopaque) callconv(.c) void {
    cast(*Preview, userdata orelse return).leaveSearch();
}
