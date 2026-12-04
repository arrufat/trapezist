//! Searching the document from the sidebar: the entry and its options start a search,
//! scanned in idle-time slices, and the matches are stepped through on the page.
const Find = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const c = @import("c");

const Canvas = @import("../Canvas.zig");
const Search = @import("../Search.zig");
const Window = @import("../Window.zig");
const ui = @import("../ui.zig");
const cast = ui.cast;

/// Main-thread time spent searching per idle callback before yielding to the UI
const SLICE_US: i64 = 8_000;

search: Search,
idle: c.guint = 0,
/// Searching: the sidebar shows the entry and matches, the page highlights them
active: bool = false,
/// Whether the sidebar was open when searching began, to close it again after
sidebar_shown_before: bool = false,

pub fn init(allocator: Allocator) Find {
    return .{ .search = .init(allocator) };
}

pub fn deinit(self: *Find) void {
    self.stopScan();
    self.search.deinit();
}

fn window(self: *Find) *Window {
    return @fieldParentPtr("find", self);
}

fn entry(self: *Find) *c.GtkEditable {
    return cast(*c.GtkEditable, self.window().sidebar.search_entry);
}

/// Hook up the sidebar's search toggle, entry and results
pub fn connect(self: *Find) void {
    const sidebar = self.window().sidebar;
    sidebar.search = &self.search;
    sidebar.on_search_result = &onResultChosen;
    sidebar.on_search_options = &onOptionsChanged;
    ui.connect(sidebar.search_toggle, "toggled", &onToggled, self);
    ui.connect(sidebar.search_entry, "search-changed", &onChanged, self);
    ui.connect(sidebar.search_entry, "activate", &onActivate, self);
    ui.connect(sidebar.search_entry, "stop-search", &onStop, self);
}

/// Search in the sidebar, opening it if need be, with the entry focused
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

/// Stop searching: the sidebar goes back to its views, or closes if it opened for search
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
        sidebar.setSearchStatus(if (q.len == 0) "" else if (running) "Searching…" else "No matches");
        return;
    }
    var buf: [32]u8 = undefined;
    const idx = (self.search.current orelse 0) + 1;
    const more = if (running) "+" else "";
    const txt = std.mem.printSentinel(&buf, "{d} of {d}{s}", .{ idx, n, more }, 0) catch "";
    sidebar.setSearchStatus(txt.ptr);
}

/// Search for the entry's text. Pages are scanned from the current page onward; the
/// first match found is selected.
fn perform(self: *Find) void {
    const w = self.window();
    self.stopScan();
    defer Canvas.queueDraw(w.canvas);
    const query = std.mem.span(c.gtk_editable_get_text(self.entry()));
    const doc = w.doc orelse return self.clear(true);
    if (query.len == 0) return self.clear(true);

    const options = w.sidebar.searchOptions();
    self.search.start(doc.pageCount(), query, w.currentPage(), options) catch return self.clear(true);
    w.sidebar.searchCleared();
    // A regexp being typed, like "a(", doesn't compile yet
    if (!doc.searchNeedleValid(self.search.needleText(), options)) {
        self.clear(true);
        w.sidebar.setSearchStatus("Invalid pattern");
        return;
    }
    self.updateLabel();
    self.idle = c.g_idle_add(&onIdle, self);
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

/// Show match `idx` (wrapping around), a third of the way down the view
fn select(self: *Find, idx: usize) void {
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

/// Show the next match (`delta` 1) or the previous one (-1)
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

/// The sidebar's callbacks carry the window
fn onResultChosen(userdata: ?*anyopaque, index: usize) void {
    cast(*Window, userdata orelse return).find.select(index);
}

fn onOptionsChanged(userdata: ?*anyopaque) void {
    cast(*Window, userdata orelse return).find.perform();
}

fn onChanged(_: *c.GtkSearchEntry, userdata: ?*anyopaque) callconv(.c) void {
    cast(*Find, userdata orelse return).perform();
}

fn onActivate(_: *c.GtkSearchEntry, userdata: ?*anyopaque) callconv(.c) void {
    cast(*Find, userdata orelse return).step(1);
}

fn onStop(_: *c.GtkSearchEntry, userdata: ?*anyopaque) callconv(.c) void {
    cast(*Find, userdata orelse return).leave(true);
}
