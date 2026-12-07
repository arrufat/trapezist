//! Document search from the sidebar, scanned in idle-time slices, matches stepped
//! through on the page
const Find = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const c = @import("c");

const Canvas = @import("../Canvas.zig");
const Search = @import("core").Search;
const Window = @import("../Window.zig");
const ui = @import("../ui.zig");
const i18n = @import("../i18n.zig");
const tr = i18n.tr;
const cast = ui.cast;

/// Main-thread time spent searching per idle callback before yielding to the UI
const SLICE_US: i64 = 8_000;

search: Search,
idle: c.guint = 0,
/// Selects `search.current` once the sidebar has laid its results out
select_idle: c.guint = 0,
/// The sidebar shows the entry and matches; the page highlights them
active: bool = false,
/// Sidebar was open when searching began; closed again after if not
sidebar_shown_before: bool = false,

pub fn init(allocator: Allocator) Find {
    return .{ .search = .init(allocator) };
}

pub fn deinit(self: *Find) void {
    if (self.select_idle != 0) _ = c.g_source_remove(self.select_idle);
    self.stopScan();
    self.search.deinit();
}

fn window(self: *Find) *Window {
    return @fieldParentPtr("find", self);
}

fn entry(self: *Find) *c.GtkEditable {
    return cast(*c.GtkEditable, self.window().sidebar.search_entry);
}

pub fn connect(self: *Find) void {
    const sidebar = self.window().sidebar;
    sidebar.search = &self.search;
    ui.connect(sidebar.search_toggle, "toggled", &onToggled, self);
    ui.connect(sidebar.search_entry, "search-changed", &onChanged, self);
    ui.connect(sidebar.search_entry, "activate", &onActivate, self);
    ui.connect(sidebar.search_entry, "stop-search", &onStop, self);
}

/// Open the sidebar if needed and focus the search entry
pub fn enter(self: *Find) void {
    const w = self.window();
    w.setChromeVisible(true);
    const shown = c.adw_overlay_split_view_get_show_sidebar(w.split_view) != 0;
    if (!self.active) {
        self.active = true;
        self.sidebar_shown_before = shown;
        w.sidebar.setSearchMode(true);
    }
    if (!shown) c.adw_overlay_split_view_set_show_sidebar(w.split_view, 1);
    _ = c.gtk_widget_grab_focus(cast(*c.GtkWidget, self.entry()));
    c.gtk_editable_select_region(self.entry(), 0, -1);
}

/// Restore the sidebar's views, or close it if it opened for search
pub fn leave(self: *Find, focus_canvas: bool) void {
    if (!self.active) return;
    const w = self.window();
    self.active = false;
    w.sidebar.setSearchMode(false);
    c.gtk_editable_set_text(self.entry(), "");
    self.clear(true);
    if (!self.sidebar_shown_before) c.adw_overlay_split_view_set_show_sidebar(w.split_view, 0);
    Canvas.queueDraw(w.canvas);
    if (focus_canvas) _ = c.gtk_widget_grab_focus(w.canvas);
}

fn stopScan(self: *Find) void {
    if (self.idle != 0) _ = c.g_source_remove(self.idle);
    self.idle = 0;
}

pub fn clear(self: *Find, update_ui: bool) void {
    self.stopScan();
    self.search.clear();
    if (update_ui) {
        const sidebar = self.window().sidebar;
        sidebar.searchCleared();
        sidebar.setSearchStatus("");
    }
}

fn updateLabel(self: *Find) void {
    const sidebar = self.window().sidebar;
    const n = self.search.matches.items.len;
    const running = self.search.isRunning();
    if (n == 0) {
        const q = std.mem.span(c.gtk_editable_get_text(self.entry()));
        sidebar.setSearchStatus(if (q.len == 0) "" else if (running) tr("Searching…") else tr("No matches"));
        return;
    }
    var buf: [64]u8 = undefined;
    const idx = (self.search.current orelse 0) + 1;
    // Translators: the match shown and how many; "+" while more are being searched for
    const format = if (running) tr("%d of %d+") else tr("%d of %d");
    const txt = i18n.print(&buf, format, .{ @as(c_int, @intCast(idx)), @as(c_int, @intCast(n)) });
    sidebar.setSearchStatus(txt.ptr);
}

/// Scan from the current page onward; the first match found is selected
pub fn perform(self: *Find) void {
    const w = self.window();
    const query = std.mem.span(c.gtk_editable_get_text(self.entry()));
    // Unchanged, as when the entry is given the text of a search handed over
    if (query.len > 0 and std.mem.eql(u8, query, self.search.queryText()) and
        std.meta.eql(w.sidebar.searchOptions(), self.search.options)) return;
    self.stopScan();
    defer Canvas.queueDraw(w.canvas);
    const doc = w.doc orelse return self.clear(true);
    if (query.len == 0) return self.clear(true);

    const options = w.sidebar.searchOptions();
    self.search.start(doc.pageCount(), query, w.currentPage(), options) catch return self.clear(true);
    w.sidebar.searchCleared();
    // A regexp being typed, like "a(", doesn't compile yet
    if (!doc.searchNeedleValid(self.search.needleText(), options)) {
        self.clear(true);
        w.sidebar.setSearchStatus(tr("Invalid pattern"));

        return;
    }
    self.updateLabel();
    self.idle = c.g_idle_add(&onIdle, self);
}

/// Carry on `other`, a search of this document begun in the start page's preview with
/// `options`, showing its match `index`; `other` is left cleared
pub fn adopt(self: *Find, other: *Search, index: usize, options: Search.Options) void {
    const w = self.window();
    // Searching nothing yet, these don't restart it
    w.sidebar.setSearchOptions(options);
    if (!self.active) {
        self.active = true;
        self.sidebar_shown_before = c.adw_overlay_split_view_get_show_sidebar(w.split_view) != 0;
        w.sidebar.setSearchMode(true);
    }
    c.adw_overlay_split_view_set_show_sidebar(w.split_view, 1);
    self.clear(true);
    std.mem.swap(Search, &self.search, other);
    other.clear();
    // Taken for the search it is, by `perform`
    c.gtk_editable_set_text(self.entry(), self.search.queryText().ptr);
    w.sidebar.searchInserted(0, self.search.matches.items.len);
    if (self.search.isRunning()) self.idle = c.g_idle_add(&onIdle, self);
    // The results just listed have no size yet to scroll to one
    self.search.current = index;
    if (self.select_idle == 0) self.select_idle = c.g_idle_add(&onSelectIdle, self);
}

fn onSelectIdle(userdata: ?*anyopaque) callconv(.c) c.gboolean {
    const self: *Find = cast(*Find, userdata orelse return c.G_SOURCE_REMOVE);
    self.select_idle = 0;
    if (self.search.current) |index| self.select(index);
    return c.G_SOURCE_REMOVE;
}

fn onIdle(userdata: ?*anyopaque) callconv(.c) c.gboolean {
    const self: *Find = cast(*Find, userdata orelse return c.G_SOURCE_REMOVE);
    const w = self.window();
    const doc = w.doc orelse {
        self.idle = 0;
        return c.G_SOURCE_REMOVE;
    };

    const deadline = c.g_get_monotonic_time() + SLICE_US;
    var found = false;
    while (self.search.isRunning()) {
        const before = self.search.matches.items.len;
        if (self.search.stepPage(doc)) |idx| {
            found = true;
            w.sidebar.searchInserted(idx, self.search.matches.items.len - before);
            if (self.search.current == null) self.select(idx);
        }
        if (c.g_get_monotonic_time() >= deadline) break;
    }

    const running = self.search.isRunning();
    if (!running) self.idle = 0;
    self.updateLabel();
    if (found) Canvas.queueDraw(w.canvas);
    return @intFromBool(running);
}

/// Show match `idx` (wrapping), a third of the way down the view
pub fn select(self: *Find, idx: usize) void {
    const w = self.window();
    const matches = self.search.matches.items;
    if (matches.len == 0) return;
    const target = idx % matches.len;
    self.search.current = target;
    const m = matches[target];
    const y_top = w.layout.viewYScrollY(m.page_index, w.layout.pageRectToView(m.page_index, m.rect).y);
    const scroll_y = @max(0.0, y_top - w.layout.viewport_height * 0.35);
    const scroll = w.scrollPos();
    w.history.push(.{ .x = scroll.x, .y = scroll.y });
    w.scrollToView(scroll.x, scroll_y, m.page_index);
    w.sidebar.selectSearchResult(target);
    self.updateLabel();
    Canvas.queueDraw(w.canvas);
}

/// `delta` 1 for the next match, -1 for the previous
pub fn step(self: *Find, delta: isize) void {
    const n: isize = @intCast(self.search.matches.items.len);
    if (n == 0) return;
    const cur: isize = @intCast(self.search.current orelse 0);
    self.select(@intCast(@mod(cur + delta, n)));
}

pub fn hasMatches(self: *const Find) bool {
    return self.search.matches.items.len > 0;
}

fn onToggled(btn: *c.GtkToggleButton, userdata: ?*anyopaque) callconv(.c) void {
    const self: *Find = cast(*Find, userdata orelse return);
    const active = c.gtk_toggle_button_get_active(btn) != 0;
    if (active == self.active) return;
    if (active) self.enter() else self.leave(true);
}

/// Sidebar callbacks carry the window
fn onChanged(_: *c.GtkSearchEntry, userdata: ?*anyopaque) callconv(.c) void {
    cast(*Find, userdata orelse return).perform();
}

fn onActivate(_: *c.GtkSearchEntry, userdata: ?*anyopaque) callconv(.c) void {
    cast(*Find, userdata orelse return).step(1);
}

fn onStop(_: *c.GtkSearchEntry, userdata: ?*anyopaque) callconv(.c) void {
    cast(*Find, userdata orelse return).leave(true);
}
