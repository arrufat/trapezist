//! Header-bar search widget (shared with the start page) and idle-sliced document search.
const WindowSearch = @This();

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

const Option = struct {
    label: [*:0]const u8,
    action: [:0]const u8,
    /// In `Search.Options`
    field: []const u8,
};
/// Also the options of the Find and Redact dialog
pub const option_items = [_]Option{
    .{ .label = i18n.mark("_Case Sensitive"), .action = "case-sensitive", .field = "case_sensitive" },
    .{ .label = i18n.mark("_Whole Words Only"), .action = "whole-words", .field = "whole_words" },
    .{ .label = i18n.mark("Ignore _Accents"), .action = "ignore-accents", .field = "ignore_accents" },
    .{ .label = i18n.mark("_Regular Expression"), .action = "regex", .field = "regex" },
};

root: *c.GtkWidget,
entry: *c.GtkSearchEntry,
status: *c.GtkLabel,
options_box: *c.GtkBox,
option_checks: *c.GtkWidget,
options: *c.GActionMap,
options_popover: *c.GtkPopover,
redact_sep: *c.GtkWidget,
redact_btn: *c.GtkWidget,
/// True while the header bar shows the search bar instead of the title/view-switch.
shown: bool = false,

search: Search,
idle: c.guint = 0,
select_idle: c.guint = 0,
/// True while document search owns the header entry and sidebar results view.
active: bool = false,
/// True when search was opened backward (`?`).
reverse: bool = false,
performed_reverse: bool = false,

pub fn create(allocator: Allocator) WindowSearch {
    const bar: *c.GtkBox = cast(*c.GtkBox, c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 6));
    const root = cast(*c.GtkWidget, c.g_object_ref_sink(bar));
    c.gtk_widget_set_valign(root, c.GTK_ALIGN_CENTER);
    const entry_w: *c.GtkSearchEntry = cast(*c.GtkSearchEntry, c.gtk_search_entry_new());
    c.gtk_widget_set_hexpand(cast(*c.GtkWidget, entry_w), 1);
    c.gtk_editable_set_width_chars(cast(*c.GtkEditable, entry_w), 6);
    c.gtk_box_append(bar, cast(*c.GtkWidget, entry_w));
    const status: *c.GtkLabel = cast(*c.GtkLabel, c.gtk_label_new(""));
    c.gtk_widget_add_css_class(cast(*c.GtkWidget, status), "dim-label");
    c.gtk_widget_add_css_class(cast(*c.GtkWidget, status), "numeric");
    c.gtk_box_append(bar, cast(*c.GtkWidget, status));

    const group = c.g_simple_action_group_new().?;
    defer c.g_object_unref(group);
    for (option_items) |item| {
        const act = c.g_simple_action_new_stateful(item.action, null, c.g_variant_new_boolean(0));
        defer c.g_object_unref(act);
        c.g_action_map_add_action(cast(*c.GActionMap, group), cast(*c.GAction, act));
    }
    c.gtk_widget_insert_action_group(root, "search", cast(*c.GActionGroup, group));

    // Check buttons instead of GMenu items keep the popover open while toggling options.
    const box: *c.GtkBox = cast(*c.GtkBox, c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 6));
    const checks: *c.GtkBox = cast(*c.GtkBox, c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 0));
    c.gtk_box_append(box, cast(*c.GtkWidget, checks));
    for (option_items) |item| {
        var detailed: [64]u8 = undefined;
        const name = std.fmt.bufPrintSentinel(&detailed, "search.{s}", .{item.action}, 0) catch unreachable;
        const check = c.gtk_check_button_new_with_mnemonic(tr(item.label));
        c.gtk_actionable_set_action_name(cast(*c.GtkActionable, check), name.ptr);
        c.gtk_box_append(checks, check);
    }
    const redact_sep = c.gtk_separator_new(c.GTK_ORIENTATION_HORIZONTAL);
    c.gtk_box_append(box, redact_sep);
    const redact_btn = c.gtk_button_new_with_label(tr("Find and Redact…"));
    c.gtk_widget_add_css_class(redact_btn, "flat");
    c.gtk_box_append(box, redact_btn);

    const popover = c.gtk_popover_new();
    c.gtk_popover_set_child(cast(*c.GtkPopover, popover), cast(*c.GtkWidget, box));
    const button = c.gtk_menu_button_new();
    c.gtk_menu_button_set_icon_name(cast(*c.GtkMenuButton, button), "view-more-symbolic");
    c.gtk_menu_button_set_popover(cast(*c.GtkMenuButton, button), popover);
    c.gtk_widget_add_css_class(button, "flat");
    c.gtk_widget_set_tooltip_text(button, tr("Search Options"));
    c.gtk_widget_set_valign(button, c.GTK_ALIGN_CENTER);
    c.gtk_box_append(bar, button);

    return .{
        .root = root,
        .entry = entry_w,
        .status = status,
        .options_box = box,
        .option_checks = cast(*c.GtkWidget, checks),
        .options = cast(*c.GActionMap, group),
        .options_popover = cast(*c.GtkPopover, popover),
        .redact_sep = redact_sep,
        .redact_btn = redact_btn,
        .search = .init(allocator),
    };
}

pub fn deinit(self: *WindowSearch) void {
    ui.removeSource(&self.select_idle);
    self.stopScan();
    self.search.deinit();
    c.g_object_unref(self.root);
}

fn window(self: *WindowSearch) *Window {
    return @fieldParentPtr("search", self);
}

fn editable(self: *WindowSearch) *c.GtkEditable {
    return cast(*c.GtkEditable, self.entry);
}

pub fn connect(self: *WindowSearch) void {
    const w = self.window();
    w.sidebar.search = &self.search;
    ui.connect(w.sidebar.search_toggle, "toggled", &onToggled, self);
    ui.connect(self.entry, "search-changed", &onChanged, self);
    ui.connect(self.entry, "activate", &onActivate, self);
    ui.connect(self.entry, "stop-search", &onStop, self);
    ui.connect(self.options, "action-state-changed", &onOptionChanged, self);
    ui.connect(self.options_popover, "show", &onOptionsPopoverShow, self);
    ui.connect(self.redact_btn, "clicked", &onFindAndRedact, self);
}

fn onOptionsPopoverShow(_: *c.GtkPopover, userdata: ?*anyopaque) callconv(.c) void {
    const self: *WindowSearch = cast(*WindowSearch, userdata orelse return);
    const show = self.active and self.window().hasPdf();
    c.gtk_widget_set_visible(self.redact_sep, @intFromBool(show));
    c.gtk_widget_set_visible(self.redact_btn, @intFromBool(show));
}

fn onFindAndRedact(_: *c.GtkButton, userdata: ?*anyopaque) callconv(.c) void {
    const self: *WindowSearch = cast(*WindowSearch, userdata orelse return);
    c.gtk_popover_popdown(self.options_popover);
    self.window().openFindAndRedact(ui.textOf(self.entry), self.searchOptions());
}

pub fn setStatus(self: *const WindowSearch, text: [*:0]const u8) void {
    c.gtk_label_set_text(self.status, text);
}

pub fn searchOptions(self: *const WindowSearch) Search.Options {
    var options: Search.Options = .{};
    inline for (option_items) |item| @field(options, item.field) = self.option(item.action);
    return options;
}

fn setSearchOptions(self: *const WindowSearch, options: Search.Options) void {
    inline for (option_items) |item| {
        if (c.g_action_map_lookup_action(self.options, item.action)) |act| {
            c.g_action_change_state(act, c.g_variant_new_boolean(@intFromBool(@field(options, item.field))));
        }
    }
}

fn option(self: *const WindowSearch, name: [*:0]const u8) bool {
    const act = c.g_action_map_lookup_action(self.options, name) orelse return false;
    const state = c.g_action_get_state(act) orelse return false;
    defer c.g_variant_unref(state);
    return c.g_variant_get_boolean(state) != 0;
}

/// Show and focus the header search bar for the open document.
pub fn enter(self: *WindowSearch) void {
    self.enterMode(false);
}

/// Show and focus the header search bar searching backward (`?`).
pub fn enterBackward(self: *WindowSearch) void {
    self.enterMode(true);
}

fn enterMode(self: *WindowSearch, reverse: bool) void {
    const w = self.window();
    w.cancelKeyModes();
    self.reverse = reverse;
    w.setChromeVisible(true);
    self.activate();
    self.syncPlaceholder();
    _ = c.gtk_widget_grab_focus(cast(*c.GtkWidget, self.entry));
    c.gtk_editable_select_region(self.editable(), 0, -1);
}

fn syncPlaceholder(self: *WindowSearch) void {
    c.gtk_search_entry_set_placeholder_text(self.entry, if (self.reverse) tr("Search backward…") else tr("Search document…"));
}

fn activate(self: *WindowSearch) void {
    if (self.active) return;
    const w = self.window();
    self.active = true;
    self.syncPlaceholder();
    w.sidebar.setSearchMode(true);
    w.showHeaderSearch(true);
}

/// Close document search and restore the header title and sidebar views.
pub fn leave(self: *WindowSearch, focus_canvas: bool) void {
    if (!self.active) return;
    const w = self.window();
    self.active = false;
    w.sidebar.setSearchMode(false);
    w.showHeaderSearch(false);
    c.gtk_editable_set_text(self.editable(), "");
    self.clear(true);
    Canvas.queueDraw(w.canvas);
    if (focus_canvas) _ = c.gtk_widget_grab_focus(w.canvas);
}

fn stopScan(self: *WindowSearch) void {
    ui.removeSource(&self.idle);
}

pub fn clear(self: *WindowSearch, update_ui: bool) void {
    self.stopScan();
    self.search.clear();
    if (update_ui) {
        self.window().sidebar.searchCleared();
        self.setStatus("");
    }
}

fn updateLabel(self: *WindowSearch) void {
    const n = self.search.matches.items.len;
    const running = self.search.isRunning();
    if (n == 0) {
        const q = ui.textOf(self.entry);
        self.setStatus(if (q.len == 0) "" else if (running) tr("Searching…") else tr("No matches"));
        return;
    }
    var buf: [64]u8 = undefined;
    const idx = (self.search.current orelse 0) + 1;
    // Translators: the match shown and how many; "+" while more are being searched for
    const format = if (running) tr("%d of %d+") else tr("%d of %d");
    const txt = i18n.print(&buf, format, .{ @as(c_int, @intCast(idx)), @as(c_int, @intCast(n)) });
    self.setStatus(txt.ptr);
}

pub fn perform(self: *WindowSearch) void {
    const w = self.window();
    const query = ui.textOf(self.entry);
    if (query.len > 0 and std.mem.eql(u8, query, self.search.queryText()) and
        std.meta.eql(self.searchOptions(), self.search.options) and
        self.performed_reverse == self.reverse) return;
    self.stopScan();
    defer Canvas.queueDraw(w.canvas);
    const doc = w.doc orelse return self.clear(true);
    if (query.len == 0) return self.clear(true);

    const options = self.searchOptions();
    const anchor = w.currentPage();
    self.search.start(doc.pageCount(), query, anchor, options) catch return self.clear(true);
    if (self.reverse) self.search.reverseScanOrder(anchor);
    self.performed_reverse = self.reverse;
    w.sidebar.searchCleared();
    if (!doc.searchNeedleValid(self.search.needleText(), options)) {
        self.clear(true);
        self.setStatus(tr("Invalid pattern"));
        return;
    }
    self.updateLabel();
    self.idle = c.g_idle_add(&onIdle, self);
}

/// Adopt an in-progress or completed preview search `other` (leaving `other` cleared) at match `index`.
pub fn adopt(self: *WindowSearch, other: *Search, index: usize, options: Search.Options) void {
    const w = self.window();
    self.setSearchOptions(options);
    self.activate();
    self.clear(true);
    std.mem.swap(Search, &self.search, other);
    other.clear();
    c.gtk_editable_set_text(self.editable(), self.search.queryText().ptr);
    w.sidebar.searchInserted(0, self.search.matches.items.len);
    if (self.search.isRunning()) self.idle = c.g_idle_add(&onIdle, self);
    self.search.current = index;
    if (self.select_idle == 0) self.select_idle = c.g_idle_add(&onSelectIdle, self);
}

fn onSelectIdle(userdata: ?*anyopaque) callconv(.c) c.gboolean {
    const self: *WindowSearch = cast(*WindowSearch, userdata orelse return c.G_SOURCE_REMOVE);
    self.select_idle = 0;
    if (self.search.current) |index| self.select(index);
    return c.G_SOURCE_REMOVE;
}

fn onIdle(userdata: ?*anyopaque) callconv(.c) c.gboolean {
    const self: *WindowSearch = cast(*WindowSearch, userdata orelse return c.G_SOURCE_REMOVE);
    const w = self.window();
    const doc = w.doc orelse {
        self.idle = 0;
        return c.G_SOURCE_REMOVE;
    };

    const slice: ui.Slice = .short(w.io);
    var found = false;
    while (self.search.isRunning()) {
        const before = self.search.matches.items.len;
        if (self.search.stepPage(doc)) |idx| {
            found = true;
            const inserted = self.search.matches.items.len - before;
            w.sidebar.searchInserted(idx, inserted);
            if (self.search.current == null) {
                self.select(if (self.reverse) idx + inserted - 1 else idx);
            }
        }
        if (slice.over()) break;
    }

    const running = self.search.isRunning();
    if (!running) self.idle = 0;
    self.updateLabel();
    if (found) Canvas.queueDraw(w.canvas);
    return @intFromBool(running);
}

/// Select and scroll to match `idx` (wrapping modulo match count).
pub fn select(self: *WindowSearch, idx: usize) void {
    const w = self.window();
    const matches = self.search.matches.items;
    if (matches.len == 0) return;
    const target = idx % matches.len;
    self.search.current = target;
    const m = matches[target];
    const y_top = w.layout.viewYScrollY(m.page_index, w.layout.pageRectToView(m.page_index, m.rect).y);
    const scroll_y = @max(0.0, y_top - w.layout.viewport_height * 0.35);
    const scroll = w.scrollPos();
    w.recordJump();
    w.scrollToView(scroll.x, scroll_y, m.page_index);
    w.sidebar.selectSearchResult(target);
    self.updateLabel();
    Canvas.queueDraw(w.canvas);
}

/// Step to the next (`delta > 0`) or previous (`delta < 0`) match.
pub fn step(self: *WindowSearch, delta: isize) void {
    const n: isize = @intCast(self.search.matches.items.len);
    if (n == 0) return;
    const cur: isize = @intCast(self.search.current orelse 0);
    self.select(@intCast(@mod(cur + delta, n)));
}

/// Step relative to the active search direction (`/` vs `?`).
pub fn stepDirected(self: *WindowSearch, delta: isize) void {
    self.step(if (self.reverse) -delta else delta);
}

pub fn hasMatches(self: *const WindowSearch) bool {
    return self.search.matches.items.len > 0;
}

fn onToggled(btn: *c.GtkToggleButton, userdata: ?*anyopaque) callconv(.c) void {
    const self: *WindowSearch = cast(*WindowSearch, userdata orelse return);
    const active = c.gtk_toggle_button_get_active(btn) != 0;
    if (active == self.active) return;
    if (active) self.enter() else self.leave(true);
}

fn onChanged(_: *c.GtkSearchEntry, userdata: ?*anyopaque) callconv(.c) void {
    const self: *WindowSearch = cast(*WindowSearch, userdata orelse return);
    if (self.active) self.perform();
}

fn onActivate(_: *c.GtkSearchEntry, userdata: ?*anyopaque) callconv(.c) void {
    const self: *WindowSearch = cast(*WindowSearch, userdata orelse return);
    if (!self.active) return;
    self.perform();
    _ = c.gtk_widget_grab_focus(self.window().canvas);
}

fn onStop(_: *c.GtkSearchEntry, userdata: ?*anyopaque) callconv(.c) void {
    cast(*WindowSearch, userdata orelse return).leave(true);
}

fn onOptionChanged(_: *c.GActionGroup, _: [*:0]const u8, _: *c.GVariant, userdata: ?*anyopaque) callconv(.c) void {
    const self: *WindowSearch = cast(*WindowSearch, userdata orelse return);
    if (self.active) self.perform();
}
