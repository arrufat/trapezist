//! Start-page sidebar document preview: deferred background open, thumbnails, outline,
//! annotations, and full-text match handoff into the reader.
const Preview = @This();

const std = @import("std");
const c = @import("c");

const Document = @import("core").Document;
const Window = @import("../Window.zig");
const Sidebar = @import("../Sidebar.zig");
const PagePane = @import("../PagePane.zig");
const Renderer = @import("../Renderer.zig");
const Canvas = @import("../Canvas.zig");
const Session = @import("Session.zig");
const Search = @import("core").Search;
const ui = @import("../ui.zig");
const cast = ui.cast;

const SETTLE_MS = 200;
const THUMB_CACHE_BYTES = 16 * 1024 * 1024;

sidebar: *Sidebar,
thumbs: ui.TextureCache,
wanted: ?[:0]u8 = null,
wanted_page: usize = 0,
opening: ?*Session.OpenTask = null,
doc: ?*Document = null,
path: ?[:0]u8 = null,
renderer: ?*Renderer = null,
completed: std.ArrayList(Renderer.CompletedRender) = .empty,
settle_timer: c.guint = 0,
jump: ?union(enum) { page: struct { index: usize, y_pt: f32 }, match: usize } = null,
jump_idle: c.guint = 0,
query: ?[:0]u8 = null,
search_options: Search.Options = .{},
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
}

pub fn deinit(self: *Preview) void {
    const allocator = self.window().allocator;
    self.cancelSettle();
    if (self.opening) |op| op.cancelAndWait();
    self.close(false);
    if (self.wanted) |w| allocator.free(w);
    if (self.query) |q| allocator.free(q);
    ui.removeSource(&self.jump_idle);
    self.search.deinit();
    self.completed.deinit(allocator);
    self.sidebar.deinit();
    self.thumbs.deinit();
}

/// Request preview of `path` at `page` (or clear when `path` is null).
pub fn want(self: *Preview, path: ?[]const u8, page: usize) void {
    self.cancelSettle();
    self.sidebar.showDocumentTabs(path != null);
    self.sidebar.setSearchMode(path != null and self.query != null);
    const p = path orelse return self.release();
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

/// Close the previewed document and clear the selection.
pub fn release(self: *Preview) void {
    self.cancelSettle();
    self.close(true);
    if (self.wanted) |w| self.window().allocator.free(w);
    self.wanted = null;
}

pub fn setVisible(self: *Preview, visible: bool) void {
    self.sidebar.setVisible(visible);
    if (visible) {
        self.openIfShown();
        self.window().start_page.sidebarShown();
    } else if (self.thumbs.used_bytes > 0) {
        self.thumbs.clearAndFree();
        ui.trimHeap();
    }
}

/// Transfer ownership of the currently previewed document for `path`, if open.
pub fn take(self: *Preview, path: []const u8) ?*Document {
    const shown = self.path orelse return null;
    if (!std.mem.eql(u8, shown, path)) return null;
    const doc = self.doc.?;
    self.doc = null;
    self.close(true);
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
    ui.removeSource(&self.settle_timer);
}

fn onSettled(userdata: ?*anyopaque) callconv(.c) c.gboolean {
    const self: *Preview = cast(*Preview, userdata orelse return c.G_SOURCE_REMOVE);
    self.settle_timer = 0;
    self.openIfShown();
    return c.G_SOURCE_REMOVE;
}

fn needsDocument(self: *const Preview) bool {
    return self.sidebar.visible and (self.query != null or self.sidebar.documentTabShown());
}

fn openIfShown(self: *Preview) void {
    if (!self.needsDocument()) return;
    const wanted = self.wanted orelse return;
    if (self.path != null) return;
    if (self.settle_timer != 0 or self.opening != null) return;
    const w = self.window();
    self.opening = Session.openAsync(w.allocator, w.io, wanted, Document.default_store, onOpened, self) catch null;
}

fn onOpened(userdata: ?*anyopaque, path: [:0]const u8, opened: ?*Document) void {
    const self: *Preview = cast(*Preview, userdata.?);
    self.opening = null;
    const still = if (self.wanted) |w| std.mem.eql(u8, w, path) else false;
    const doc = opened orelse {
        if (!still) self.openIfShown();
        return;
    };
    if (!still or self.path != null or !self.needsDocument()) {
        doc.deinit();
        return self.openIfShown();
    }
    self.show(doc, path);
}

fn show(self: *Preview, doc: *Document, path: [:0]const u8) void {
    const w = self.window();
    const renderer = Renderer.init(w.allocator, w.io, doc, 1, &onRenderedIdle, self) catch {
        doc.deinit();
        return;
    };
    const copy = w.allocator.dupeSentinel(u8, path, 0) catch {
        renderer.deinit();
        doc.deinit();
        return;
    };
    self.doc = doc;
    self.renderer = renderer;
    self.path = copy;
    self.sidebar.loadDocument(doc, renderer, Canvas.getSurfaceScale(self.sidebar.thumbCanvas()));
    self.sidebar.signatures.check(w.io, copy, null, false);
    self.sidebar.setActivePage(self.wanted_page);
    if (self.query != null) self.performSearch();
}

fn close(self: *Preview, update_ui: bool) void {
    const allocator = self.window().allocator;
    self.stopSearchScan();
    self.search.clear();
    if (update_ui) self.sidebar.searchCleared();
    self.sidebar.clear(update_ui);
    if (self.renderer) |r| r.deinit();
    self.renderer = null;
    self.thumbs.clearAndFree();
    if (self.doc) |d| {
        d.deinit();
        ui.trimHeap();
    }
    self.doc = null;
    if (self.path) |p| allocator.free(p);
    self.path = null;
}

fn onRenderedIdle(userdata: ?*anyopaque) callconv(.c) void {
    const self: *Preview = cast(*Preview, userdata orelse return);
    const r = self.renderer orelse return;
    const res = PagePane.drainCompleted(r, &self.completed, null, &self.thumbs, {}, null);
    if (res.dropped_stale) self.sidebar.scheduleVisibleThumbnails();
    if (res.thumbs) self.sidebar.thumbnailsRendered();
}

pub fn onSidebarEvent(userdata: ?*anyopaque, event: Sidebar.Event) void {
    const self: *Preview = cast(*Preview, userdata orelse return);
    switch (event) {
        .tab_shown => self.openIfShown(),
        .jump => |e| self.openAt(.{ .page = .{ .index = e.page, .y_pt = e.y_pt } }),
        .select_annot => |e| self.openAt(.{ .page = .{ .index = e.page, .y_pt = e.y_pt } }),
        .search_result => |index| self.openAt(.{ .match = index }),
        else => {},
    }
}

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
    var buf: [std.Io.Dir.max_path_bytes + 1]u8 = undefined;
    const path_z = ui.copyZ(&buf, path) orelse return c.G_SOURCE_REMOVE;
    var search: Search = .init(w.allocator);
    defer search.deinit();
    std.mem.swap(Search, &search, &self.search);
    const options = self.search_options;
    self.stopSearchScan();
    w.tabs.openFromStart(path_z, .none);
    if (w.doc == null) return c.G_SOURCE_REMOVE;
    switch (jump) {
        .page => |p| w.jumpTo(p.index, p.y_pt),
        .match => |index| w.search.adopt(&search, index, options),
    }
    return c.G_SOURCE_REMOVE;
}

/// Set or clear the full-text query searched across previewed documents.
pub fn setQuery(self: *Preview, query: ?[]const u8, options: Search.Options) void {
    const allocator = self.window().allocator;
    const q = query orelse {
        if (self.query == null) return;
        allocator.free(self.query.?);
        self.query = null;
        self.sidebar.setSearchMode(false);
        self.clearSearch();
        return;
    };
    if (self.query) |old| if (std.mem.eql(u8, old, q) and std.meta.eql(self.search_options, options)) return;
    self.search_options = options;
    const copy = allocator.dupeSentinel(u8, q, 0) catch return;
    if (self.query) |old| allocator.free(old);
    self.query = copy;
    self.sidebar.setSearchMode(self.wanted != null);
    if (self.doc != null) return self.performSearch();
    self.cancelSettle();
    self.openIfShown();
}

/// Match count found so far in the currently previewed document at `path`.
pub fn matchesIn(self: *const Preview, path: []const u8) usize {
    const shown = self.path orelse return 0;
    if (!std.mem.eql(u8, shown, path)) return 0;
    return self.search.matches.items.len;
}

/// Open the previewed document at its first match.
pub fn openAtFirstMatch(self: *Preview) void {
    self.openAt(.{ .match = 0 });
}

fn stopSearchScan(self: *Preview) void {
    ui.removeSource(&self.search_idle);
}

fn clearSearch(self: *Preview) void {
    self.stopSearchScan();
    self.search.clear();
    self.sidebar.searchCleared();
}

fn performSearch(self: *Preview) void {
    self.stopSearchScan();
    const query = self.query orelse return self.clearSearch();
    const doc = self.doc orelse return self.clearSearch();
    const options = self.search_options;
    if (self.window().start_page.full_text.finished(self.path.?, query, options)) |found| {
        self.search.copyFrom(found) catch return self.clearSearch();
        self.sidebar.searchCleared();
        self.sidebar.searchInserted(0, self.search.matches.items.len);
        return;
    }
    self.search.start(doc.pageCount(), query, 0, options) catch return self.clearSearch();
    self.sidebar.searchCleared();
    if (!doc.searchNeedleValid(self.search.needleText(), options)) {
        return self.clearSearch();
    }
    self.search_idle = c.g_idle_add(&onSearchIdle, self);
}

fn onSearchIdle(userdata: ?*anyopaque) callconv(.c) c.gboolean {
    const self: *Preview = cast(*Preview, userdata orelse return c.G_SOURCE_REMOVE);
    const doc = self.doc orelse {
        self.search_idle = 0;
        return c.G_SOURCE_REMOVE;
    };
    const slice: ui.Slice = .short(self.window().io);
    while (self.search.isRunning()) {
        const before = self.search.matches.items.len;
        if (self.search.stepPage(doc)) |idx| self.sidebar.searchInserted(idx, self.search.matches.items.len - before);
        if (slice.over()) break;
    }
    const running = self.search.isRunning();
    if (!running) self.search_idle = 0;
    return @intFromBool(running);
}
