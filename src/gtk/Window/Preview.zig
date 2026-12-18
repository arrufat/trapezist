//! The start page sidebar's look into the selected recent document: its pages, outline,
//! annotations, and the matches of the start page's full-text search. The document opens
//! only for those, once the selection settles, and opening it for reading then takes it
//! over, already open, with the search going on
const Preview = @This();

const std = @import("std");
const c = @import("c");

const Document = @import("core").Document;
const Window = @import("../Window.zig");
const Sidebar = @import("../Sidebar.zig");
const Renderer = @import("../Renderer.zig");
const Canvas = @import("../Canvas.zig");
const Opener = @import("Opener.zig");
const Search = @import("core").Search;
const draw = @import("../draw.zig");
const ui = @import("../ui.zig");
const cast = ui.cast;

/// How long the selection stays on a card before its document opens
const SETTLE_MS = 200;
const THUMB_CACHE_BYTES = 16 * 1024 * 1024;

sidebar: *Sidebar,
thumbs: ui.TextureCache,
/// The card selected, to preview, and the page where reading stopped
wanted: ?[:0]u8 = null,
wanted_page: usize = 0,
/// Opening on a thread, one at a time
opening: ?*Opener = null,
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
/// The start page's full-text query, owned, searched for in each document previewed with
/// `search_options`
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
    // The window's widgets are gone by now
    self.cancelSettle();
    if (self.opening) |op| op.cancel();
    self.close(false);
    if (self.wanted) |w| allocator.free(w);
    if (self.query) |q| allocator.free(q);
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
    // Matches only for a single document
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
    return self.sidebar.visible and (self.query != null or self.sidebar.documentTabShown());
}

/// Open the selected document, if one of its tabs is shown and it isn't open yet
fn openIfShown(self: *Preview) void {
    if (!self.needsDocument()) return;
    const wanted = self.wanted orelse return;
    if (self.path != null) return;
    // Still settling: its timer opens it. Once one opening is done, it looks again
    if (self.settle_timer != 0 or self.opening != null) return;
    const w = self.window();
    self.opening = Opener.start(w.allocator, w.io, wanted, Document.default_store, onOpened, self) catch null;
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
    self.sidebar.loadDocument(doc, renderer, Canvas.getSurfaceScale(self.sidebar.thumb_canvas));
    self.sidebar.signatures.check(w.io, copy, null, false);
    self.sidebar.setActivePage(self.wanted_page);
    if (self.query != null) self.performSearch();
}

/// Close the document open, keeping the selection; the sidebar is left as it is without
/// `update_ui`, as the window goes
fn close(self: *Preview, update_ui: bool) void {
    const allocator = self.window().allocator;
    self.stopSearchScan();
    self.search.clear();
    if (update_ui) self.sidebar.searchCleared();
    self.sidebar.clear(update_ui);
    if (self.renderer) |r| r.deinit();
    self.renderer = null;
    self.thumbs.clear();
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
        ) orelse continue;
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
    var buf: [std.Io.Dir.max_path_bytes + 1]u8 = undefined;
    const path_z = std.fmt.bufPrintSentinel(&buf, "{s}", .{path}, 0) catch return c.G_SOURCE_REMOVE;
    // Kept from the preview, which lets go of the document and its search
    var search: Search = .init(w.allocator);
    defer search.deinit();
    std.mem.swap(Search, &search, &self.search);
    const options = self.search_options;
    self.stopSearchScan();
    w.tabs.open(path_z, .none);
    if (w.doc == null) return c.G_SOURCE_REMOVE;
    switch (jump) {
        .page => |p| w.jumpTo(p.index, p.y_pt),
        .match => |index| w.find.adopt(&search, index, options),
    }
    return c.G_SOURCE_REMOVE;
}

// ---------------- Search ----------------

/// Search each document previewed for `query`, or stop with null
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
    // Searching needs the document, now
    self.cancelSettle();
    self.openIfShown();
}

/// Matches found so far in the document previewed at `path`
pub fn matchesIn(self: *const Preview, path: []const u8) usize {
    const shown = self.path orelse return 0;
    if (!std.mem.eql(u8, shown, path)) return 0;
    return self.search.matches.items.len;
}

/// Open the document previewed at its first match
pub fn openAtFirstMatch(self: *Preview) void {
    self.openAt(.{ .match = 0 });
}

fn stopSearchScan(self: *Preview) void {
    if (self.search_idle != 0) _ = c.g_source_remove(self.search_idle);
    self.search_idle = 0;
}

fn clearSearch(self: *Preview) void {
    self.stopSearchScan();
    self.search.clear();
    self.sidebar.searchCleared();
}

/// Search the document open for the entry's text, all of it from the first page
fn performSearch(self: *Preview) void {
    self.stopSearchScan();
    const query = self.query orelse return self.clearSearch();
    const doc = self.doc orelse return self.clearSearch();
    const options = self.search_options;
    // The start page's search may have been through it already
    if (self.window().start_page.full_text.finished(self.path.?, query, options)) |found| {
        self.search.copyFrom(found) catch return self.clearSearch();
        self.sidebar.searchCleared();
        self.sidebar.searchInserted(0, self.search.matches.items.len);
        return;
    }
    self.search.start(doc.pageCount(), query, 0, options) catch return self.clearSearch();
    self.sidebar.searchCleared();
    if (!doc.searchNeedleValid(self.search.needleText(), options)) {
        // The start page says so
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
