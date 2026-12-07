//! What a window without a document shows: the documents opened lately, by their covers, or
//! a prompt to open one
const StartPage = @This();

const std = @import("std");
const c = @import("c");

const Window = @import("../Window.zig");
const recents = @import("../recents.zig");
const Cover = @import("StartPage/Cover.zig");
const Details = @import("StartPage/Details.zig");
const ui = @import("../ui.zig");
const cast = ui.cast;

/// Cards hold the path of their document under this key
const PATH_KEY = "tpz-path";
/// and their cover under this one, unless a placeholder stands for it
const COVER_KEY = "tpz-cover";
/// Cover box, in CSS px; covers fit in it, standing on its bottom edge
const cover_size = .{ .w = 184, .h = 260 };
const shown_max = 24;

pub const Filter = enum {
    all,
    pdf,
    books,
    annotated,
    in_progress,
};

pub const Sort = enum {
    recent,
    name,
    modified,
    size,
};

/// Switches between "none" and "recents"
root: *c.GtkStack,
/// Switches between "grid" and "no-matches" inside "recents"
recents_stack: *c.GtkStack,
search_bar: *c.GtkSearchBar,
search_entry: *c.GtkSearchEntry,
/// Start page header controls (packed into the window's header bar)
open_header_btn: *c.GtkWidget,
search_btn: *c.GtkToggleButton,
filter_btn: *c.GtkMenuButton,
reset_filter_btn: *c.GtkWidget,
filter_action: *c.GSimpleAction,
sort_action: *c.GSimpleAction,
grid: *c.GtkFlowBox,
/// Runs Open Document, nothing listed; once some are, the header bar and main menu have it
open_button: *c.GtkWidget,
/// The selected card's, in the window's sidebar
details: Details,
/// As last read, for the cards' details
listed: ?recents.List = null,
/// What the cards show of `listed`, to leave them be while it stays the same
listed_stamp: u64 = 0,
has_listable: bool = false,
filter: Filter = .all,
sort: Sort = .recent,

fn window(self: *StartPage) *Window {
    return @alignCast(@fieldParentPtr("start_page", self));
}

pub fn create() StartPage {
    const root: *c.GtkStack = cast(*c.GtkStack, c.gtk_stack_new());

    // Nothing opened yet
    const none: *c.AdwStatusPage = cast(*c.AdwStatusPage, c.adw_status_page_new());
    c.adw_status_page_set_title(none, "Open a Document");
    c.adw_status_page_set_description(none, "Drop a PDF, ebook or comic here");
    const none_open = openButton();
    c.adw_status_page_set_child(none, none_open);
    _ = c.gtk_stack_add_named(root, cast(*c.GtkWidget, none), "none");

    // Recent documents
    const grid: *c.GtkFlowBox = cast(*c.GtkFlowBox, c.gtk_flow_box_new());
    // A click selects, for its details; a double click or Enter opens
    c.gtk_flow_box_set_selection_mode(grid, c.GTK_SELECTION_SINGLE);
    c.gtk_flow_box_set_activate_on_single_click(grid, 0);
    c.gtk_flow_box_set_homogeneous(grid, 1);
    c.gtk_flow_box_set_min_children_per_line(grid, 2);
    c.gtk_flow_box_set_max_children_per_line(grid, 8);
    c.gtk_flow_box_set_column_spacing(grid, 12);
    c.gtk_flow_box_set_row_spacing(grid, 24);
    c.gtk_widget_set_valign(cast(*c.GtkWidget, grid), c.GTK_ALIGN_START);
    c.gtk_widget_set_margin_top(cast(*c.GtkWidget, grid), 24);
    c.gtk_widget_set_margin_bottom(cast(*c.GtkWidget, grid), 24);
    c.gtk_widget_set_margin_start(cast(*c.GtkWidget, grid), 12);
    c.gtk_widget_set_margin_end(cast(*c.GtkWidget, grid), 12);
    const clamp = c.adw_clamp_new();
    c.adw_clamp_set_maximum_size(cast(*c.AdwClamp, clamp), 1000);
    c.adw_clamp_set_child(cast(*c.AdwClamp, clamp), cast(*c.GtkWidget, grid));
    const scrolled = c.gtk_scrolled_window_new();
    c.gtk_scrolled_window_set_policy(cast(*c.GtkScrolledWindow, scrolled), c.GTK_POLICY_NEVER, c.GTK_POLICY_AUTOMATIC);
    c.gtk_scrolled_window_set_child(cast(*c.GtkScrolledWindow, scrolled), clamp);
    c.gtk_widget_set_vexpand(scrolled, 1);

    const no_matches: *c.AdwStatusPage = cast(*c.AdwStatusPage, c.adw_status_page_new());
    c.adw_status_page_set_icon_name(no_matches, "edit-find-symbolic");
    c.adw_status_page_set_title(no_matches, "No Matching Documents");
    c.adw_status_page_set_description(no_matches, "Try a different search or filter");
    const reset_filter_btn = c.gtk_button_new_with_mnemonic("_Reset Filters");
    c.gtk_widget_add_css_class(reset_filter_btn, "pill");
    c.gtk_widget_set_halign(reset_filter_btn, c.GTK_ALIGN_CENTER);
    c.adw_status_page_set_child(no_matches, reset_filter_btn);

    const recents_stack: *c.GtkStack = cast(*c.GtkStack, c.gtk_stack_new());
    c.gtk_widget_set_vexpand(cast(*c.GtkWidget, recents_stack), 1);
    _ = c.gtk_stack_add_named(recents_stack, scrolled, "grid");
    _ = c.gtk_stack_add_named(recents_stack, cast(*c.GtkWidget, no_matches), "no-matches");
    c.gtk_stack_set_visible_child_name(recents_stack, "grid");

    const search_bar: *c.GtkSearchBar = cast(*c.GtkSearchBar, c.gtk_search_bar_new());
    const search_entry: *c.GtkSearchEntry = cast(*c.GtkSearchEntry, c.gtk_search_entry_new());
    c.gtk_search_entry_set_placeholder_text(search_entry, "Search recent documents…");
    c.gtk_widget_set_hexpand(cast(*c.GtkWidget, search_entry), 1);
    const search_clamp = c.adw_clamp_new();
    c.adw_clamp_set_maximum_size(cast(*c.AdwClamp, search_clamp), 420);
    c.adw_clamp_set_child(cast(*c.AdwClamp, search_clamp), cast(*c.GtkWidget, search_entry));
    c.gtk_search_bar_set_child(search_bar, search_clamp);
    c.gtk_search_bar_connect_entry(search_bar, cast(*c.GtkEditable, search_entry));

    const recents_box = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 0);
    c.gtk_box_append(cast(*c.GtkBox, recents_box), cast(*c.GtkWidget, search_bar));
    c.gtk_box_append(cast(*c.GtkBox, recents_box), cast(*c.GtkWidget, recents_stack));
    _ = c.gtk_stack_add_named(root, recents_box, "recents");

    // Header bar controls for the start page
    const open_header_btn = ui.iconButton("document-open-symbolic", "Open Document…", &.{});
    const search_btn: *c.GtkToggleButton = cast(*c.GtkToggleButton, c.gtk_toggle_button_new());
    c.gtk_button_set_icon_name(cast(*c.GtkButton, search_btn), "edit-find-symbolic");
    c.gtk_widget_set_tooltip_text(cast(*c.GtkWidget, search_btn), "Search Recent Documents");

    const filter_menu = createFilterMenu();
    defer c.g_object_unref(filter_menu);
    const filter_btn: *c.GtkMenuButton = cast(*c.GtkMenuButton, c.gtk_menu_button_new());
    c.gtk_menu_button_set_icon_name(filter_btn, "view-sort-descending-symbolic");
    c.gtk_menu_button_set_menu_model(filter_btn, cast(*c.GMenuModel, filter_menu));
    c.gtk_widget_set_tooltip_text(cast(*c.GtkWidget, filter_btn), "Filter & Sort");

    const group = c.g_simple_action_group_new().?;
    defer c.g_object_unref(group);
    const str_type = c.g_variant_type_new("s");
    defer c.g_variant_type_free(str_type);
    const filter_action = c.g_simple_action_new_stateful("filter", str_type, c.g_variant_new_string("all")).?;
    const sort_action = c.g_simple_action_new_stateful("sort", str_type, c.g_variant_new_string("recent")).?;
    c.g_action_map_add_action(cast(*c.GActionMap, group), cast(*c.GAction, filter_action));
    c.g_action_map_add_action(cast(*c.GActionMap, group), cast(*c.GAction, sort_action));
    c.gtk_widget_insert_action_group(cast(*c.GtkWidget, filter_btn), "start", cast(*c.GActionGroup, group));
    c.g_object_unref(filter_action);
    c.g_object_unref(sort_action);

    c.gtk_stack_set_visible_child_name(root, "none");
    return .{
        .root = root,
        .recents_stack = recents_stack,
        .search_bar = search_bar,
        .search_entry = search_entry,
        .open_header_btn = open_header_btn,
        .search_btn = search_btn,
        .filter_btn = filter_btn,
        .reset_filter_btn = reset_filter_btn,
        .filter_action = filter_action,
        .sort_action = sort_action,
        .grid = grid,
        .open_button = none_open,
        .details = Details.create(),
    };
}

fn createFilterMenu() *c.GMenu {
    const root = c.g_menu_new().?;
    const filter_sec = c.g_menu_new().?;
    defer c.g_object_unref(filter_sec);
    for ([_][2][*:0]const u8{
        .{ "All Documents", "start.filter::all" },
        .{ "PDFs", "start.filter::pdf" },
        .{ "Books & Comics", "start.filter::books" },
        .{ "Annotated", "start.filter::annotated" },
        .{ "In Progress", "start.filter::in_progress" },
    }) |item| c.g_menu_append(filter_sec, item[0], item[1]);
    c.g_menu_append_section(root, "Filter", cast(*c.GMenuModel, filter_sec));

    const sort_sec = c.g_menu_new().?;
    defer c.g_object_unref(sort_sec);
    for ([_][2][*:0]const u8{
        .{ "Last Opened", "start.sort::recent" },
        .{ "Name", "start.sort::name" },
        .{ "Recently Modified", "start.sort::modified" },
        .{ "File Size", "start.sort::size" },
    }) |item| c.g_menu_append(sort_sec, item[0], item[1]);
    c.g_menu_append_section(root, "Sort By", cast(*c.GMenuModel, sort_sec));
    return root;
}

fn openButton() *c.GtkWidget {
    const button = c.gtk_button_new_with_mnemonic("_Open Document…");
    c.gtk_widget_add_css_class(button, "pill");
    c.gtk_widget_add_css_class(button, "suggested-action");
    c.gtk_widget_set_halign(button, c.GTK_ALIGN_CENTER);
    c.gtk_widget_set_valign(button, c.GTK_ALIGN_CENTER);
    return button;
}

pub fn connect(self: *StartPage) void {
    ui.connect(self.grid, "child-activated", &onCardActivated, self);
    ui.connect(self.grid, "selected-children-changed", &onSelectionChanged, self);
    ui.connect(self.search_btn, "toggled", &onSearchBtnToggled, self);
    ui.connect(self.search_bar, "notify::search-mode-enabled", &onSearchModeChanged, self);
    ui.connect(self.search_entry, "search-changed", &onSearchChanged, self);
    ui.connect(self.search_entry, "stop-search", &onStopSearch, self);
    ui.connect(self.reset_filter_btn, "clicked", &onResetFilters, self);
    ui.connect(self.filter_action, "change-state", &onFilterChanged, self);
    ui.connect(self.sort_action, "change-state", &onSortChanged, self);
    const keys = c.gtk_event_controller_key_new().?;
    ui.connect(keys, "key-pressed", &onGridKey, self);
    c.gtk_widget_add_controller(cast(*c.GtkWidget, self.grid), keys);
    self.details.connect();
}

pub fn toggleSearch(self: *StartPage, active: bool) void {
    if (active and !self.has_listable) return;
    c.gtk_search_bar_set_search_mode(self.search_bar, @intFromBool(active));
    if (active) _ = c.gtk_widget_grab_focus(cast(*c.GtkWidget, self.search_entry));
}

fn onSearchBtnToggled(btn: *c.GtkToggleButton, userdata: ?*anyopaque) callconv(.c) void {
    const self: *StartPage = cast(*StartPage, userdata orelse return);
    const active = c.gtk_toggle_button_get_active(btn) != 0;
    if ((c.gtk_search_bar_get_search_mode(self.search_bar) != 0) != active) {
        c.gtk_search_bar_set_search_mode(self.search_bar, @intFromBool(active));
    }
    if (active) _ = c.gtk_widget_grab_focus(cast(*c.GtkWidget, self.search_entry));
}

fn onSearchModeChanged(_: *c.GObject, _: *c.GParamSpec, userdata: ?*anyopaque) callconv(.c) void {
    const self: *StartPage = cast(*StartPage, userdata orelse return);
    const active = c.gtk_search_bar_get_search_mode(self.search_bar) != 0;
    if ((c.gtk_toggle_button_get_active(self.search_btn) != 0) != active) {
        c.gtk_toggle_button_set_active(self.search_btn, @intFromBool(active));
    }
    if (!active) {
        const text = std.mem.span(c.gtk_editable_get_text(cast(*c.GtkEditable, self.search_entry)));
        if (text.len > 0) c.gtk_editable_set_text(cast(*c.GtkEditable, self.search_entry), "");
    }
}

fn onSearchChanged(_: *c.GtkSearchEntry, userdata: ?*anyopaque) callconv(.c) void {
    cast(*StartPage, userdata orelse return).rebuildGrid();
}

fn onStopSearch(_: *c.GtkSearchEntry, userdata: ?*anyopaque) callconv(.c) void {
    cast(*StartPage, userdata orelse return).toggleSearch(false);
}

fn onResetFilters(_: *c.GtkButton, userdata: ?*anyopaque) callconv(.c) void {
    const self: *StartPage = cast(*StartPage, userdata orelse return);
    self.filter = .all;
    c.g_simple_action_set_state(self.filter_action, c.g_variant_new_string("all"));
    c.gtk_widget_remove_css_class(cast(*c.GtkWidget, self.filter_btn), "accent");
    c.gtk_editable_set_text(cast(*c.GtkEditable, self.search_entry), "");
    self.toggleSearch(false);
    self.rebuildGrid();
}

fn onFilterChanged(action: *c.GSimpleAction, value: ?*c.GVariant, userdata: ?*anyopaque) callconv(.c) void {
    const self: *StartPage = cast(*StartPage, userdata orelse return);
    const v = value orelse return;
    const name = std.mem.span(c.g_variant_get_string(v, null));
    self.filter = std.meta.stringToEnum(Filter, name) orelse .all;
    c.g_simple_action_set_state(action, v);
    if (self.filter != .all) {
        c.gtk_widget_add_css_class(cast(*c.GtkWidget, self.filter_btn), "accent");
    } else {
        c.gtk_widget_remove_css_class(cast(*c.GtkWidget, self.filter_btn), "accent");
    }
    self.rebuildGrid();
}

fn onSortChanged(action: *c.GSimpleAction, value: ?*c.GVariant, userdata: ?*anyopaque) callconv(.c) void {
    const self: *StartPage = cast(*StartPage, userdata orelse return);
    const v = value orelse return;
    const name = std.mem.span(c.g_variant_get_string(v, null));
    self.sort = std.meta.stringToEnum(Sort, name) orelse .recent;
    c.g_simple_action_set_state(action, v);
    self.rebuildGrid();
}

pub fn deinit(self: *StartPage) void {
    if (self.listed) |*l| l.deinit();
    self.listed = null;
}

/// List the documents still on disk
pub fn refresh(self: *StartPage) void {
    const w = self.window();
    var list = recents.load(w.allocator);
    // As on most refreshes, the window coming to the front, nothing shown changed
    const stamp = shownStamp(list);
    if (self.listed != null and stamp == self.listed_stamp) {
        list.deinit();
        // The file's size and times, and "Today" turning to "Yesterday", may have
        return self.showSelected();
    }
    self.listed_stamp = stamp;
    if (self.listed) |*l| l.deinit();
    self.listed = list;
    self.rebuildGrid();
}

fn rebuildGrid(self: *StartPage) void {
    const list = self.listed orelse return;
    // Selected again once listed, else the newest
    var selected_buf: [std.fs.max_path_bytes]u8 = undefined;
    const selected: ?[]const u8 = if (self.selectedCard()) |card| blk: {
        const p = childPath(card) orelse break :blk null;
        @memcpy(selected_buf[0..p.len], p);
        break :blk selected_buf[0..p.len];
    } else null;

    const query = std.mem.trim(u8, std.mem.span(c.gtk_editable_get_text(cast(*c.GtkEditable, self.search_entry))), " \t\r\n");
    const filtering = query.len > 0 or self.filter != .all or self.sort != .recent;

    const Candidate = struct {
        index: usize,
        size: u64 = 0,
        modified: i64 = 0,
    };
    var candidates: [recents.max]Candidate = undefined;
    var count: usize = 0;
    var any_listable = false;

    for (list.items.items, 0..) |e, i| {
        if (!listable(e)) continue;
        any_listable = true;
        if (!matchesFilter(e, self.filter)) continue;
        if (query.len > 0 and !matchesQuery(e, query)) continue;
        var cand: Candidate = .{ .index = i };
        if (self.sort == .size) cand.size = ui.fileSize(e.path) orelse 0;
        if (self.sort == .modified) cand.modified = fileModified(e.path);
        candidates[count] = cand;
        count += 1;
        if (count == candidates.len) break;
    }

    self.has_listable = any_listable;
    const slice = candidates[0..count];
    switch (self.sort) {
        .recent => {},
        .name => std.mem.sort(Candidate, slice, list.items.items, struct {
            fn lessThan(items: []const recents.Entry, a: Candidate, b: Candidate) bool {
                return std.ascii.orderIgnoreCase(basename(items[a.index].path), basename(items[b.index].path)) == .lt;
            }
        }.lessThan),
        .modified => std.mem.sort(Candidate, slice, {}, struct {
            fn lessThan(_: void, a: Candidate, b: Candidate) bool {
                return a.modified > b.modified;
            }
        }.lessThan),
        .size => std.mem.sort(Candidate, slice, {}, struct {
            fn lessThan(_: void, a: Candidate, b: Candidate) bool {
                return a.size > b.size;
            }
        }.lessThan),
    }

    c.gtk_flow_box_remove_all(self.grid);
    const limit = if (filtering) slice.len else @min(slice.len, shown_max);
    for (slice[0..limit]) |cand| self.addCard(list.items.items[cand.index]);

    c.gtk_stack_set_visible_child_name(self.root, if (any_listable) "recents" else "none");
    if (!any_listable) {
        self.toggleSearch(false);
        self.details.clear();
        return;
    }
    c.gtk_stack_set_visible_child_name(self.recents_stack, if (limit > 0) "grid" else "no-matches");
    if (limit == 0) {
        self.details.clear();
        return;
    }
    const card = (if (selected) |p| self.cardOf(p) else null) orelse
        cast(*c.GtkWidget, c.gtk_flow_box_get_child_at_index(self.grid, 0) orelse return);
    c.gtk_flow_box_select_child(self.grid, cast(*c.GtkFlowBoxChild, card));
}

pub fn isPdfEntry(e: recents.Entry) bool {
    if (e.format) |f| return std.ascii.startsWithIgnoreCase(f, "PDF");
    return std.ascii.endsWithIgnoreCase(e.path, ".pdf");
}

fn matchesFilter(e: recents.Entry, filter: Filter) bool {
    return switch (filter) {
        .all => true,
        .pdf => isPdfEntry(e),
        .books => !isPdfEntry(e),
        .annotated => (e.annotations orelse 0) > 0,
        .in_progress => if (e.progress()) |p| p.page > 1 and p.page < e.page_count else false,
    };
}

fn matchesQuery(e: recents.Entry, query: []const u8) bool {
    if (containsIgnoreCase(basename(e.path), query)) return true;
    if (e.title) |t| if (containsIgnoreCase(t, query)) return true;
    if (e.author) |a| if (containsIgnoreCase(a, query)) return true;
    if (std.fs.path.dirname(e.path)) |d| if (containsIgnoreCase(d, query)) return true;
    return false;
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

fn fileModified(path: [:0]const u8) i64 {
    const file = c.g_file_new_for_path(path.ptr);
    defer c.g_object_unref(file);
    const info = c.g_file_query_info(file, "time::modified", c.G_FILE_QUERY_INFO_NONE, null, null) orelse return 0;
    defer c.g_object_unref(info);
    const dt = c.g_file_info_get_modification_date_time(info) orelse return 0;
    defer c.g_date_time_unref(dt);
    return c.g_date_time_to_unix(dt);
}

fn listable(e: recents.Entry) bool {
    return c.g_file_test(e.path.ptr, c.G_FILE_TEST_EXISTS) != 0;
}

/// Of all that the cards and their details show of `list`, pictures included
fn shownStamp(list: recents.List) u64 {
    var h: std.hash.Wyhash = .init(0);
    for (list.items.items) |e| {
        if (!listable(e)) continue;
        h.update(e.path);
        h.update(std.mem.asBytes(&e.page_count));
        h.update(std.mem.asBytes(&e.position.page));
        h.update(std.mem.asBytes(&e.opened));
        const annotations: u64 = e.annotations orelse std.math.maxInt(u64);
        h.update(std.mem.asBytes(&annotations));
        for ([_]?[:0]u8{ e.title, e.author, e.format }) |text| {
            // Its length first, so that no text runs into the next
            const t = text orelse "";
            h.update(std.mem.asBytes(&t.len));
            h.update(t);
        }
        for ([_]recents.Picture{ .cover, .page }) |picture| {
            const modified = recents.pictureModified(e.path, picture) orelse 0;
            h.update(std.mem.asBytes(&modified));
        }
    }
    return h.final();
}

/// Listing some, under the window's title "Recent Documents"
pub fn listing(self: *StartPage) bool {
    return self.has_listable;
}

/// Select the card of `path`, if listed
pub fn select(self: *StartPage, path: []const u8) void {
    const card = self.cardOf(path) orelse return;
    c.gtk_flow_box_select_child(self.grid, cast(*c.GtkFlowBoxChild, card));
}

/// The selected card's document
pub fn selectedPath(self: *StartPage) ?[:0]const u8 {
    return childPath(self.selectedCard() orelse return null);
}

fn selectedCard(self: *StartPage) ?*c.GtkWidget {
    const list = c.gtk_flow_box_get_selected_children(self.grid) orelse return null;
    defer c.g_list_free(list);
    return cast(*c.GtkWidget, list.*.data orelse return null);
}

fn onSelectionChanged(_: *c.GtkFlowBox, userdata: ?*anyopaque) callconv(.c) void {
    cast(*StartPage, userdata orelse return).showSelected();
}

/// The selected card's details, in the sidebar
fn showSelected(self: *StartPage) void {
    const card = self.selectedCard() orelse return;
    const list = self.listed orelse return;
    const i = list.find(childPath(card) orelse return) orelse return;
    self.details.show(list.items.items[i]);
}

fn onGridKey(_: *c.GtkEventControllerKey, keyval: c.guint, _: c.guint, state: c.GdkModifierType, userdata: ?*anyopaque) callconv(.c) c.gboolean {
    const self: *StartPage = cast(*StartPage, userdata orelse return 0);
    if (state & (c.GDK_CONTROL_MASK | c.GDK_ALT_MASK | c.GDK_SHIFT_MASK) != 0) return 0;
    if (keyval != c.GDK_KEY_Delete and keyval != c.GDK_KEY_KP_Delete) return 0;
    self.removeSelected();
    return 1;
}

/// Open the selected card's document, as if activated
pub fn openSelected(self: *StartPage) void {
    const card = self.selectedCard() orelse return;
    self.openCard(card);
}

/// Forget the selected card's document, selecting the one after it
pub fn removeSelected(self: *StartPage) void {
    const card = self.selectedCard() orelse return;
    const path = childPath(card) orelse return;
    const index = c.gtk_flow_box_child_get_index(cast(*c.GtkFlowBoxChild, card));
    // The next one takes its place, or else the one before
    const next = c.gtk_flow_box_get_child_at_index(self.grid, index + 1) orelse
        (if (index > 0) c.gtk_flow_box_get_child_at_index(self.grid, index - 1) else null);
    if (next) |n| c.gtk_flow_box_select_child(self.grid, n);
    recents.remove(self.window().allocator, path);
    Window.refreshRecents();
    if (self.selectedCard()) |selected| _ = c.gtk_widget_grab_focus(selected);
}

fn addCard(self: *StartPage, e: recents.Entry) void {
    // Over the rest of the card, the cover, which grows past it turning toward the viewer,
    // and over that, a remove button
    const card = c.gtk_overlay_new();
    c.gtk_widget_add_css_class(card, "tpz-recent");
    const column = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 6);
    c.gtk_overlay_set_child(cast(*c.GtkOverlay, card), column);

    // Where the cover stands, opening on hover onto the page where reading stopped
    const cover_box = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 0);
    c.gtk_widget_set_size_request(cover_box, cover_size.w, cover_size.h);
    const cover = self.coverWidget(e);
    if (cover.cover) |opens| if (opens.page != null) {
        const motion = c.gtk_event_controller_motion_new().?;
        ui.connect(motion, "enter", &onCoverMotion, opens);
        ui.connect(motion, "motion", &onCoverMotion, opens);
        ui.connect(motion, "leave", &onCoverLeave, opens);
        c.gtk_widget_add_controller(card, motion);
    };
    c.gtk_box_append(cast(*c.GtkBox, column), cover_box);
    // On the bottom of its box
    var cover_h: c_int = 0;
    c.gtk_widget_get_size_request(cover.widget, null, &cover_h);
    c.gtk_widget_set_valign(cover.widget, c.GTK_ALIGN_START);
    c.gtk_widget_set_margin_top(cover.widget, @max(cover_size.h - cover_h, 0));
    c.gtk_overlay_add_overlay(cast(*c.GtkOverlay, card), cover.widget);
    const remove_btn = ui.iconButton("window-close-symbolic", "Remove From Recent", &.{ "circular", "osd", "tpz-recent-remove" });
    c.gtk_widget_set_halign(remove_btn, c.GTK_ALIGN_END);
    c.gtk_widget_set_valign(remove_btn, c.GTK_ALIGN_START);
    c.gtk_widget_set_margin_top(remove_btn, 6);
    c.gtk_widget_set_margin_end(remove_btn, 6);
    c.gtk_overlay_add_overlay(cast(*c.GtkOverlay, card), remove_btn);
    ui.connect(remove_btn, "clicked", &onRemoveClicked, self);

    // The reading progress, under the cover as wide as it; holding its place unknown, for
    // the titles to line up
    const progress = e.progress();
    const bar = c.gtk_progress_bar_new();
    if (progress) |p| {
        c.gtk_progress_bar_set_fraction(cast(*c.GtkProgressBar, bar), p.fraction);
    } else {
        c.gtk_widget_set_opacity(bar, 0);
    }
    c.gtk_widget_set_halign(bar, c.GTK_ALIGN_CENTER);
    c.gtk_widget_set_size_request(bar, cover.width, -1);
    c.gtk_widget_set_can_target(bar, 0);
    c.gtk_box_append(cast(*c.GtkBox, column), bar);

    const title = c.gtk_label_new(basename(e.path).ptr);
    const title_label = cast(*c.GtkLabel, title);
    // Two lines, then cut short
    c.gtk_label_set_wrap(title_label, 1);
    c.gtk_label_set_wrap_mode(title_label, c.PANGO_WRAP_WORD_CHAR);
    c.gtk_label_set_lines(title_label, 2);
    c.gtk_label_set_ellipsize(title_label, c.PANGO_ELLIPSIZE_END);
    c.gtk_label_set_justify(title_label, c.GTK_JUSTIFY_CENTER);
    c.gtk_label_set_max_width_chars(title_label, 1);
    c.gtk_widget_set_hexpand(title, 1);
    c.gtk_box_append(cast(*c.GtkBox, column), title);

    if (progress) |p| {
        var buf: [48]u8 = undefined;
        const text = std.fmt.bufPrintSentinel(&buf, "Page {d} of {d}", .{ p.page, e.page_count }, 0) catch "";
        const sub = c.gtk_label_new(text.ptr);
        c.gtk_widget_add_css_class(sub, "caption");
        c.gtk_widget_add_css_class(sub, "dim-label");
        c.gtk_box_append(cast(*c.GtkBox, column), sub);
    }

    const child = c.gtk_flow_box_child_new();
    c.gtk_flow_box_child_set_child(cast(*c.GtkFlowBoxChild, child), card);
    c.g_object_set_data_full(cast(*c.GObject, child), PATH_KEY, c.g_strdup(e.path.ptr), &c.g_free);
    if (cover.cover) |cv| c.g_object_set_data(cast(*c.GObject, child), COVER_KEY, cv);
    c.gtk_flow_box_append(self.grid, child);
}

/// Open while the pointer is over the cover itself, not the box around it
fn onCoverMotion(motion: *c.GtkEventControllerMotion, x: f64, y: f64, userdata: ?*anyopaque) callconv(.c) void {
    const cover: *Cover = cast(*Cover, userdata orelse return);
    const box = c.gtk_event_controller_get_widget(cast(*c.GtkEventController, motion)) orelse return;
    var bounds: c.graphene_rect_t = undefined;
    if (c.gtk_widget_compute_bounds(cover.widget, box, &bounds) == 0) return;
    const point: c.graphene_point_t = .{ .x = @floatCast(x), .y = @floatCast(y) };
    cover.swing(c.graphene_rect_contains_point(&bounds, &point), c.ADW_EASE_OUT_CUBIC);
}

fn onCoverLeave(_: *c.GtkEventControllerMotion, userdata: ?*anyopaque) callconv(.c) void {
    cast(*Cover, userdata orelse return).swing(false, c.ADW_EASE_OUT_CUBIC);
}

/// The cover drawn of `e`, over the page where reading stopped, else a placeholder; either
/// one sized to fit the cover box
fn coverWidget(self: *StartPage, e: recents.Entry) struct { widget: *c.GtkWidget, width: c_int, cover: ?*Cover } {
    const texture = recents.loadPicture(e.path, .cover);
    defer if (texture) |t| c.g_object_unref(t);
    const page = if (e.position.page > 0) recents.loadPicture(e.path, .page) else null;
    defer if (page) |t| c.g_object_unref(t);
    if (texture) |t| {
        const size = Cover.fit(t, cover_size.w, cover_size.h).size;
        const width: c_int = @intFromFloat(@round(size.width));
        const height: c_int = @intFromFloat(@round(size.height));
        if (Cover.create(self.window().allocator, t, page, width, height)) |cover| {
            c.gtk_widget_set_halign(cover.widget, c.GTK_ALIGN_CENTER);
            return .{ .widget = cover.widget, .width = width, .cover = cover };
        }
    }
    const icon = c.gtk_image_new_from_icon_name("x-office-document-symbolic");
    c.gtk_image_set_pixel_size(cast(*c.GtkImage, icon), 48);
    c.gtk_widget_add_css_class(icon, "dim-label");
    c.gtk_widget_set_size_request(icon, cover_size.w, cover_size.h);
    c.gtk_widget_add_css_class(icon, "tpz-cover");
    c.gtk_widget_set_halign(icon, c.GTK_ALIGN_CENTER);
    return .{ .widget = icon, .width = cover_size.w, .cover = null };
}

/// NUL-terminated within `path`, which is
pub fn basename(path: [:0]const u8) [:0]const u8 {
    const name = std.fs.path.basename(path);
    return path[path.len - name.len ..];
}

fn childPath(child: *c.GtkWidget) ?[:0]const u8 {
    const data = c.g_object_get_data(cast(*c.GObject, child), PATH_KEY) orelse return null;
    return std.mem.span(@as([*:0]const u8, @ptrCast(data)));
}

fn cardOf(self: *StartPage, path: []const u8) ?*c.GtkWidget {
    var i: c_int = 0;
    while (c.gtk_flow_box_get_child_at_index(self.grid, i)) |child| : (i += 1) {
        const p = childPath(cast(*c.GtkWidget, child)) orelse continue;
        if (std.mem.eql(u8, p, path)) return cast(*c.GtkWidget, child);
    }
    return null;
}

fn coverOfCard(card: *c.GtkWidget) ?*Cover {
    return cast(*Cover, c.g_object_get_data(cast(*c.GObject, card), COVER_KEY) orelse return null);
}

fn coverOf(self: *StartPage, path: []const u8) ?*Cover {
    return coverOfCard(self.cardOf(path) orelse return null);
}

/// What shows on the card of `path`, unless a placeholder, and where, in `relative_to`'s
/// coordinates
pub fn shownOn(self: *StartPage, path: []const u8, relative_to: *c.GtkWidget) ?Cover.Shown {
    return (self.coverOf(path) orelse return null).shown(relative_to);
}

/// Open the card of `path` on the page where reading stopped, if any, for that page
/// closing into it
pub fn openCover(self: *StartPage, path: []const u8) void {
    (self.coverOf(path) orelse return).setOpen();
}

/// Close the card of `path` on its cover, as a book
pub fn closeCover(self: *StartPage, path: []const u8) void {
    (self.coverOf(path) orelse return).swing(false, c.ADW_EASE_IN_OUT_CUBIC);
}

fn onCardActivated(_: *c.GtkFlowBox, child: *c.GtkFlowBoxChild, userdata: ?*anyopaque) callconv(.c) void {
    const self: *StartPage = cast(*StartPage, userdata orelse return);
    self.openCard(cast(*c.GtkWidget, child));
}

fn openCard(self: *StartPage, child: *c.GtkWidget) void {
    const path = childPath(child) orelse return;
    // The card goes as the grid refreshes
    const w = self.window();
    const copy = w.allocator.dupeSentinel(u8, path, 0) catch return;
    defer w.allocator.free(copy);
    if (coverOfCard(child)) |cover| if (cover.shown(w.page_zoom.widget)) |picture| w.page_zoom.open(picture.texture, picture.rect);
    w.session.open(copy);
    // Asking for a password, or failed
    if (w.doc == null) w.page_zoom.stop();
}

fn onRemoveClicked(button: *c.GtkWidget, userdata: ?*anyopaque) callconv(.c) void {
    const self: *StartPage = cast(*StartPage, userdata orelse return);
    const child = c.gtk_widget_get_ancestor(button, c.gtk_flow_box_child_get_type()) orelse return;
    const path = childPath(child) orelse return;
    recents.remove(self.window().allocator, path);
    Window.refreshRecents();
}
