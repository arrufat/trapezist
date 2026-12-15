//! Documents listed as covers or as a list of their details, filtered, searched and sorted
//! with the start page's controls: every document in the library folders, the collection,
//! or the recent documents. Thousands may be listed,
//! so only those in view have widgets, as GtkGridView and GtkColumnView make them.
const Listing = @This();

const std = @import("std");
const c = @import("c");

const StartPage = @import("../StartPage.zig");
const Cover = @import("Cover.zig");
const collection = @import("../../collection.zig");
const recents = @import("../../recents.zig");
const settings = @import("../../settings.zig");
const ui = @import("../../ui.zig");
const i18n = @import("../../i18n.zig");
const tr = i18n.tr;
const cast = ui.cast;

/// The filter and sorting wait this long after a change, as a scan changes many at once
const refilter_delay_ms = 250;

pub const Source = enum {
    /// `collection`, kept in step with it
    collection,
    /// The start page's recent documents, as `setPaths` gives them
    recents,
};

/// What is shown of a document, from whichever source knows it
pub const Row = struct {
    path: [:0]const u8,
    /// Its title, else its file's name
    title: [:0]const u8,
    author: ?[:0]const u8 = null,
    subject: ?[:0]const u8 = null,
    keywords: ?[:0]const u8 = null,
    year: ?u16 = null,
    format: ?[:0]const u8 = null,
    pages: u32 = 0,
    /// Unix seconds, 0 if unknown
    modified: i64 = 0,
    size: u64 = 0,
    /// Last opened, Unix seconds; 0 if never
    opened: i64 = 0,
    annotations: ?u32 = null,
    progress: ?recents.Entry.Progress = null,
    /// Reading stopped past the cover, whose picture was kept
    reading_on: bool = false,
    locked: bool = false,
    pdf: bool,
};

source: Source,
/// Set in `connect`
owner: *StartPage = undefined,
/// Children: "items", "empty"
root: *c.GtkWidget,
stack: *c.GtkStack,
/// "covers", "list", "no-matches", inside "items"
layouts: *c.GtkStack,
banner: *c.AdwBanner,
empty: *c.AdwStatusPage,
/// On the page saying nothing matches
reset_btn: *c.GtkWidget,
/// Nothing named so: look in the content instead; the recent documents' only
search_content_btn: *c.GtkWidget,
/// Paths, in the source's order
store: *c.GtkStringList,
filter: *c.GtkCustomFilter,
filtered: *c.GtkFilterListModel,
/// The start page's sort, whichever the layout
sorter: *c.GtkCustomSorter,
/// By folder, while grouping by folder
folder_sorter: *c.GtkCustomSorter,
sorted: *c.GtkSortListModel,
selection: *c.GtkMultiSelection,
grid: *c.GtkGridView,
columns: *c.GtkColumnView,
/// A column per `Column`
column_list: [std.enums.values(Column).len]*c.GtkColumnViewColumn = undefined,
/// List items bound now, to show an item's change at once
bound: std.ArrayList(*c.GtkListItem) = .empty,
/// Of the recent documents, their files' times and sizes, as they are listed
stamps: std.StringHashMapUnmanaged(struct { modified: i64, size: u64 }) = .empty,
/// Waiting to filter and sort again
refilter_source: c_uint = 0,
/// Set while the column headers are set to show the start page's sort
syncing_sort: bool = false,
connected: bool = false,

pub fn create(source: Source) Listing {
    const store = c.gtk_string_list_new(null).?;
    // The models take the filter and sorters; set up in `connect`, as they call back
    const filter = c.gtk_custom_filter_new(null, null, null).?;
    const filtered = c.gtk_filter_list_model_new(cast(*c.GListModel, store), cast(*c.GtkFilter, filter)).?;
    _ = c.g_object_ref(filter);
    const sorter = c.gtk_custom_sorter_new(null, null, null).?;
    const sorted = c.gtk_sort_list_model_new(cast(*c.GListModel, filtered), cast(*c.GtkSorter, sorter)).?;
    _ = c.g_object_ref(sorter);
    const folder_sorter = c.gtk_custom_sorter_new(&compareFolders, null, null).?;
    const selection = c.gtk_multi_selection_new(cast(*c.GListModel, sorted)).?;

    const grid_factory = c.gtk_signal_list_item_factory_new().?;
    _ = c.g_object_ref(selection);
    const grid = cast(*c.GtkGridView, c.gtk_grid_view_new(cast(*c.GtkSelectionModel, selection), grid_factory));
    c.gtk_grid_view_set_max_columns(grid, 24);
    c.gtk_grid_view_set_enable_rubberband(grid, 1);
    c.gtk_widget_add_css_class(cast(*c.GtkWidget, grid), "tpz-collection");
    const grid_scrolled = scrolledFor(cast(*c.GtkWidget, grid));

    _ = c.g_object_ref(selection);
    const columns = cast(*c.GtkColumnView, c.gtk_column_view_new(cast(*c.GtkSelectionModel, selection)));
    c.gtk_column_view_set_enable_rubberband(columns, 1);
    c.gtk_widget_add_css_class(cast(*c.GtkWidget, columns), "data-table");
    const list_scrolled = scrolledFor(cast(*c.GtkWidget, columns));

    const no_matches = c.adw_status_page_new();
    c.adw_status_page_set_icon_name(cast(*c.AdwStatusPage, no_matches), "edit-find-symbolic");
    c.adw_status_page_set_title(cast(*c.AdwStatusPage, no_matches), tr("No Matching Documents"));
    c.adw_status_page_set_description(cast(*c.AdwStatusPage, no_matches), tr("Try a different search or filter"));
    const reset_btn = c.gtk_button_new_with_mnemonic(tr("_Reset Filters"));
    c.gtk_widget_add_css_class(reset_btn, "pill");
    const search_content_btn = c.gtk_button_new_with_mnemonic(tr("Search _Content"));
    c.gtk_widget_add_css_class(search_content_btn, "pill");
    c.gtk_widget_add_css_class(search_content_btn, "suggested-action");
    c.gtk_widget_set_visible(search_content_btn, 0);
    const no_matches_btns = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 12);
    c.gtk_widget_set_halign(no_matches_btns, c.GTK_ALIGN_CENTER);
    c.gtk_box_append(cast(*c.GtkBox, no_matches_btns), search_content_btn);
    c.gtk_box_append(cast(*c.GtkBox, no_matches_btns), reset_btn);
    c.adw_status_page_set_child(cast(*c.AdwStatusPage, no_matches), no_matches_btns);

    const layouts = cast(*c.GtkStack, c.gtk_stack_new());
    c.gtk_widget_set_vexpand(cast(*c.GtkWidget, layouts), 1);
    _ = c.gtk_stack_add_named(layouts, grid_scrolled, "covers");
    _ = c.gtk_stack_add_named(layouts, list_scrolled, "list");
    _ = c.gtk_stack_add_named(layouts, no_matches, "no-matches");

    const banner = c.adw_banner_new("").?;
    const items_box = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 0);
    c.gtk_box_append(cast(*c.GtkBox, items_box), cast(*c.GtkWidget, banner));
    c.gtk_box_append(cast(*c.GtkBox, items_box), cast(*c.GtkWidget, layouts));

    const empty = cast(*c.AdwStatusPage, c.adw_status_page_new());
    c.adw_status_page_set_icon_name(empty, "folder-documents-symbolic");
    c.adw_status_page_set_title(empty, tr("No Documents"));
    const choose = c.gtk_button_new_with_mnemonic(tr("_Choose Folder…"));
    c.gtk_widget_add_css_class(choose, "pill");
    c.gtk_widget_add_css_class(choose, "suggested-action");
    c.gtk_widget_set_halign(choose, c.GTK_ALIGN_CENTER);
    c.adw_status_page_set_child(empty, choose);
    c.g_object_set_data(cast(*c.GObject, empty), "tpz-choose", choose);

    const stack = cast(*c.GtkStack, c.gtk_stack_new());
    _ = c.gtk_stack_add_named(stack, items_box, "items");
    _ = c.gtk_stack_add_named(stack, cast(*c.GtkWidget, empty), "empty");

    return .{
        .source = source,
        .root = cast(*c.GtkWidget, stack),
        .stack = stack,
        .layouts = layouts,
        .banner = cast(*c.AdwBanner, banner),
        .empty = empty,
        .reset_btn = reset_btn,
        .search_content_btn = search_content_btn,
        .store = store,
        .filter = filter,
        .filtered = filtered,
        .sorter = sorter,
        .folder_sorter = folder_sorter,
        .sorted = sorted,
        .selection = selection,
        .grid = grid,
        .columns = columns,
    };
}

fn scrolledFor(child: *c.GtkWidget) *c.GtkWidget {
    const scrolled = c.gtk_scrolled_window_new();
    c.gtk_scrolled_window_set_policy(cast(*c.GtkScrolledWindow, scrolled), c.GTK_POLICY_AUTOMATIC, c.GTK_POLICY_AUTOMATIC);
    c.gtk_scrolled_window_set_child(cast(*c.GtkScrolledWindow, scrolled), child);
    c.gtk_widget_set_vexpand(scrolled, 1);
    return scrolled;
}

/// Once in place in `owner`
pub fn connect(self: *Listing, owner: *StartPage) void {
    self.owner = owner;
    c.gtk_custom_filter_set_filter_func(self.filter, &matchItem, self, null);
    c.gtk_custom_sorter_set_sort_func(self.sorter, &compareItems, self, null);
    c.gtk_custom_sorter_set_sort_func(self.folder_sorter, &compareFolders, self, null);

    const grid_factory = c.gtk_grid_view_get_factory(self.grid).?;
    ui.connect(grid_factory, "setup", &onCardSetup, self);
    ui.connect(grid_factory, "bind", &onCardBind, self);
    ui.connect(grid_factory, "unbind", &onUnbind, self);
    ui.connect(self.grid, "activate", &onActivate, self);
    ui.connect(self.columns, "activate", &onActivate, self);
    ui.connect(self.selection, "selection-changed", &onSelectionChanged, self);
    ui.onContextMenu(cast(*c.GtkWidget, self.grid), Listing, self, .{ .show = menuInGrid });
    ui.onContextMenu(cast(*c.GtkWidget, self.columns), Listing, self, .{ .show = menuInColumns });
    ui.connect(c.g_object_get_data(cast(*c.GObject, self.empty), "tpz-choose"), "clicked", &onChooseFolder, self);
    ui.connect(self.reset_btn, "clicked", &onResetFilters, self);
    ui.connect(self.search_content_btn, "clicked", &onSearchContent, self);
    for ([_]*c.GtkWidget{ cast(*c.GtkWidget, self.grid), cast(*c.GtkWidget, self.columns) }) |view| {
        const keys = c.gtk_event_controller_key_new().?;
        ui.connect(keys, "key-pressed", &onKey, self);
        c.gtk_widget_add_controller(view, keys);
    }

    inline for (comptime std.enums.values(Column), 0..) |col, i| {
        const factory = c.gtk_signal_list_item_factory_new().?;
        ui.connect(factory, "setup", &onCellSetup, self);
        ui.connect(factory, "bind", &Cell(col).bind, self);
        ui.connect(factory, "unbind", &onUnbind, self);
        const column = c.gtk_column_view_column_new(tr(col.heading()), factory).?;
        c.gtk_column_view_column_set_resizable(column, 1);
        c.gtk_column_view_column_set_expand(column, @intFromBool(col == .title or col == .author or col == .folder));
        // Clicking a header sorts by it, as the sort menu would: see `onColumnSort`
        if (col.sort(.ascending) != null) {
            const sorter = c.gtk_custom_sorter_new(null, null, null);
            c.gtk_column_view_column_set_sorter(column, cast(*c.GtkSorter, sorter));
            c.g_object_unref(sorter);
        }
        c.gtk_column_view_column_set_visible(column, @intFromBool(col != .opened or self.source == .recents));
        c.gtk_column_view_append_column(self.columns, column);
        self.column_list[i] = column;
        c.g_object_unref(column);
    }
    ui.connect(c.gtk_column_view_get_sorter(self.columns), "changed", &onColumnSort, self);

    // Each folder's documents under its name, while grouping by folder
    const header_factory = c.gtk_signal_list_item_factory_new().?;
    ui.connect(header_factory, "setup", &onHeaderSetup, self);
    ui.connect(header_factory, "bind", &onHeaderBind, self);
    c.gtk_column_view_set_header_factory(self.columns, header_factory);
    c.g_object_unref(header_factory);

    if (self.source == .collection) collection.subscribe(.{ .on_event = &onEvent, .data = self });
    self.connected = true;
    if (self.source == .collection) self.reload();
    self.applyLayout();
    self.applyGrouping();
}

pub fn deinit(self: *Listing) void {
    const a = self.owner.window().allocator;
    if (self.connected and self.source == .collection) collection.unsubscribe(self);
    if (self.refilter_source != 0) _ = c.g_source_remove(self.refilter_source);
    self.refilter_source = 0;
    self.bound.deinit(a);
    self.freeStamps();
    c.g_object_unref(self.filter);
    c.g_object_unref(self.sorter);
    c.g_object_unref(self.folder_sorter);
}

fn freeStamps(self: *Listing) void {
    const a = self.owner.window().allocator;
    var keys = self.stamps.keyIterator();
    while (keys.next()) |k| a.free(k.*);
    self.stamps.clearAndFree(a);
}

/// The collection shows: scanned if not yet
pub fn shown(self: *Listing) void {
    if (self.source == .collection) collection.ensureScanned();
    self.syncState();
}

// ---- What is listed ----

/// The recent documents to list, borrowed, newest first; their files' times and sizes are
/// read now, to sort by
pub fn setPaths(self: *Listing, paths: []const [:0]const u8) void {
    std.debug.assert(self.source == .recents);
    const a = self.owner.window().allocator;
    self.freeStamps();
    for (paths) |p| {
        const key = a.dupe(u8, p) catch continue;
        self.stamps.put(a, key, .{ .modified = ui.fileModified(p) orelse 0, .size = ui.fileSize(p) orelse 0 }) catch a.free(key);
    }
    const strv = a.alloc(?[*:0]const u8, paths.len + 1) catch return;
    defer a.free(strv);
    for (paths, 0..) |p, i| strv[i] = p.ptr;
    strv[paths.len] = null;
    // Selected as they were, else what takes the first's place, as one is forgotten
    var was = self.selectedPaths(a, false);
    defer was.deinit(a);
    const first = self.firstSelected();
    // Borrowed from the store, which lets them go
    for (was.items) |*p| p.* = a.dupeSentinel(u8, p.*, 0) catch "";
    defer for (was.items) |p| if (p.len > 0) a.free(p);
    c.gtk_string_list_splice(self.store, 0, c.g_list_model_get_n_items(cast(*c.GListModel, self.store)), @ptrCast(strv.ptr));
    self.rebindAll();
    self.syncState();
    self.reselect(was.items, first);
}

/// Select those of `paths` listed, else the one at `fallback`, or the last
fn reselect(self: *Listing, paths: []const [:0]const u8, fallback: ?c.guint) void {
    const model = cast(*c.GtkSelectionModel, self.selection);
    const n = c.g_list_model_get_n_items(cast(*c.GListModel, model));
    var any = false;
    var i: c.guint = 0;
    while (i < n and paths.len > 0) : (i += 1) {
        const p = self.pathAt(i) orelse continue;
        for (paths) |q| if (std.mem.eql(u8, p, q)) {
            _ = c.gtk_selection_model_select_item(model, i, 0);
            any = true;
            break;
        };
    }
    if (!any and n > 0) _ = c.gtk_selection_model_select_item(model, @min(fallback orelse 0, n - 1), 1);
}

/// Something selected while some are listed: the first, unless one is
fn ensureSelected(self: *Listing) void {
    if (self.selectedCount() > 0) return;
    if (c.g_list_model_get_n_items(cast(*c.GListModel, self.selection)) == 0) return;
    _ = c.gtk_selection_model_select_item(cast(*c.GtkSelectionModel, self.selection), 0, 1);
}

/// The path listed at `pos`, kept by the store
fn pathAt(self: *Listing, pos: c.guint) ?[:0]const u8 {
    const obj = c.g_list_model_get_item(cast(*c.GListModel, self.selection), pos) orelse return null;
    defer c.g_object_unref(obj);
    return std.mem.span(c.gtk_string_object_get_string(cast(*c.GtkStringObject, obj)) orelse return null);
}

/// Where the first selected is listed, if any is
fn firstSelected(self: *Listing) ?c.guint {
    const bitset = c.gtk_selection_model_get_selection(cast(*c.GtkSelectionModel, self.selection)) orelse return null;
    defer c.gtk_bitset_unref(bitset);
    if (c.gtk_bitset_is_empty(bitset) != 0) return null;
    return c.gtk_bitset_get_minimum(bitset);
}

/// Every item of the collection listed again, as after the index was read
fn reload(self: *Listing) void {
    const a = self.owner.window().allocator;
    const items = collection.all();
    const paths = a.alloc(?[*:0]const u8, items.len + 1) catch return;
    defer a.free(paths);
    for (items, 0..) |item, i| paths[i] = item.path.ptr;
    paths[items.len] = null;
    c.gtk_string_list_splice(self.store, 0, c.g_list_model_get_n_items(cast(*c.GListModel, self.store)), @ptrCast(paths.ptr));
    self.syncState();
}

fn onEvent(data: ?*anyopaque, event: collection.Event) void {
    const self: *Listing = cast(*Listing, data orelse return);
    switch (event) {
        .splice => |s| {
            const a = self.owner.window().allocator;
            const items = collection.all();
            const paths = a.alloc(?[*:0]const u8, s.added + 1) catch return self.reload();
            defer a.free(paths);
            for (items[s.pos..][0..s.added], 0..) |item, i| paths[i] = item.path.ptr;
            paths[s.added] = null;
            c.gtk_string_list_splice(self.store, s.pos, s.removed, @ptrCast(paths.ptr));
            self.syncState();
        },
        .changed => |pos| {
            const path = collection.all()[pos].path;
            self.rebind(path);
            self.refilterSoon();
            // Its details in the sidebar, if selected
            if (self.owner.shownListing() == self) if (self.selectedRow()) |sel| if (std.mem.eql(u8, sel.path, path)) self.owner.showSelected();
        },
        .progress => self.syncState(),
    }
}

/// The document at `obj`, a string object holding its path
pub fn rowOf(self: *const Listing, obj: ?*anyopaque) ?Row {
    const path = std.mem.span(c.gtk_string_object_get_string(cast(*c.GtkStringObject, obj orelse return null)) orelse return null);
    return self.rowAt(path);
}

/// What is known of `path`: what it says of itself, and where reading stopped in it
pub fn rowAt(self: *const Listing, path: [:0]const u8) ?Row {
    const item: ?*const collection.Item = if (collection.find(path)) |pos| &collection.all()[pos] else null;
    const entry = self.owner.recentEntry(path);
    if (self.source == .collection and item == null) return null;
    if (self.source == .recents and entry == null) return null;
    var row: Row = .{ .path = path, .title = ui.basename(path), .pdf = std.ascii.endsWithIgnoreCase(path, ".pdf") };
    if (entry) |e| {
        row.title = e.title orelse row.title;
        row.author = e.author;
        row.format = e.format;
        row.pages = e.page_count;
        row.opened = e.opened;
        row.annotations = e.annotations;
        row.progress = e.progress();
        row.reading_on = e.position.page > 0;
        row.locked = e.locked;
        if (e.format) |f| row.pdf = std.ascii.startsWithIgnoreCase(f, "PDF");
    }
    if (self.stamps.get(path)) |s| {
        row.modified = s.modified;
        row.size = s.size;
    }
    // What the file says, over what was kept when last opened
    if (item) |it| {
        row.modified = it.modified;
        row.size = it.size;
        if (it.probed) {
            const d = it.details;
            row.title = it.title();
            row.author = d.author;
            row.subject = d.subject;
            row.keywords = d.keywords;
            row.year = d.year;
            row.format = d.format orelse row.format;
            if (d.pages > 0) row.pages = d.pages;
            row.locked = d.locked;
            row.pdf = it.isPdf();
        }
    }
    return row;
}

/// Which page shows, and how indexing and writing go
fn syncState(self: *Listing) void {
    const has_items = c.g_list_model_get_n_items(cast(*c.GListModel, self.store)) > 0;
    const busy = self.source == .collection and collection.indexing();
    c.gtk_stack_set_visible_child_name(self.stack, if (has_items or busy or self.source == .recents) "items" else "empty");
    if (self.source == .collection and !has_items and !busy) {
        var buf: [1024]u8 = undefined;
        const a = self.owner.window().allocator;
        const folders = settings.libraryFolders(a) catch &.{};
        defer if (folders.len > 0) settings.freeFolders(a, folders);
        const first: []const u8 = if (folders.len > 0) folders[0] else "";
        const text = i18n.print(&buf, tr("Documents in %s show here, with those in its folders"), .{first.ptr});
        c.adw_status_page_set_description(self.empty, text.ptr);
    }
    var buf: [128]u8 = undefined;
    const p = collection.progress();
    if (self.source == .recents) {
        c.adw_banner_set_revealed(self.banner, 0);
    } else if (collection.writing()) |w| {
        const text = i18n.print(&buf, tr("Changing details: %d of %d"), .{ @as(c_int, @intCast(w.done)), @as(c_int, @intCast(w.total)) });
        c.adw_banner_set_title(self.banner, text.ptr);
        c.adw_banner_set_revealed(self.banner, 1);
    } else if (busy and p.total > 0) {
        const text = i18n.print(&buf, tr("Reading documents: %d of %d"), .{ @as(c_int, @intCast(p.done)), @as(c_int, @intCast(p.total)) });
        c.adw_banner_set_title(self.banner, text.ptr);
        c.adw_banner_set_revealed(self.banner, 1);
    } else if (busy and !has_items) {
        c.adw_banner_set_title(self.banner, tr("Looking for documents…"));
        c.adw_banner_set_revealed(self.banner, 1);
    } else c.adw_banner_set_revealed(self.banner, 0);
    self.syncMatches();
}

fn syncMatches(self: *Listing) void {
    const n = c.g_list_model_get_n_items(cast(*c.GListModel, self.sorted));
    const listed = c.g_list_model_get_n_items(cast(*c.GListModel, self.store)) > 0;
    // Searching the text, more may come
    const pending = self.source == .recents and self.owner.searchingText() and self.owner.full_text.running();
    const name: [*:0]const u8 = if (n == 0 and listed and !pending) "no-matches" else switch (self.layout()) {
        .covers => "covers",
        .list => "list",
    };
    c.gtk_stack_set_visible_child_name(self.layouts, name);
}

/// The start page's layout; but covers while searching the recent documents' text, for
/// the matches on them
fn layout(self: *const Listing) settings.StartLayout {
    if (self.source == .recents and self.owner.searchingText()) return .covers;
    return settings.current.start_layout;
}

/// Covers or list, as the start page's layout says
pub fn applyLayout(self: *Listing) void {
    self.syncMatches();
    self.syncColumnSort();
}

/// Under their folders, or not
pub fn applyGrouping(self: *Listing) void {
    c.gtk_sort_list_model_set_section_sorter(self.sorted, if (settings.current.group_by_folder) cast(*c.GtkSorter, self.folder_sorter) else null);
}

/// The covers drawn at the start page's size
pub fn applyCoverSize(self: *Listing) void {
    const size = settings.coverSize();
    for (self.bound.items) |list_item| {
        if (c.g_object_get_data(cast(*c.GObject, list_item), COLUMN_KEY) != null) continue;
        const card = c.gtk_list_item_get_child(list_item) orelse continue;
        sizeCard(card, size);
        self.bindCard(list_item, true);
    }
}

/// The cover of `path` on a card in view, if any
pub fn coverOf(self: *Listing, path: []const u8) ?*Cover {
    if (self.layout() != .covers) return null;
    for (self.bound.items) |list_item| {
        if (c.g_object_get_data(cast(*c.GObject, list_item), COLUMN_KEY) != null) continue;
        const obj = c.gtk_list_item_get_item(list_item) orelse continue;
        const item_path = std.mem.span(c.gtk_string_object_get_string(cast(*c.GtkStringObject, obj)) orelse continue);
        if (!std.mem.eql(u8, item_path, path)) continue;
        const card = c.gtk_list_item_get_child(list_item) orelse return null;
        return cast(*Cover, c.g_object_get_data(cast(*c.GObject, card), COVER_KEY) orelse return null);
    }
    return null;
}

fn onCardMotion(motion: *c.GtkEventControllerMotion, x: f64, y: f64, _: ?*anyopaque) callconv(.c) void {
    const card = c.gtk_event_controller_get_widget(cast(*c.GtkEventController, motion)) orelse return;
    const cover = cast(*Cover, c.g_object_get_data(cast(*c.GObject, card), COVER_KEY) orelse return);
    cover.pointerAt(card, x, y);
}

fn onCardLeave(motion: *c.GtkEventControllerMotion, _: ?*anyopaque) callconv(.c) void {
    const card = c.gtk_event_controller_get_widget(cast(*c.GtkEventController, motion)) orelse return;
    const cover = cast(*Cover, c.g_object_get_data(cast(*c.GObject, card), COVER_KEY) orelse return);
    cover.pointerLeft();
}

/// Filter and sort again, as the start page's controls changed
pub fn refilter(self: *Listing) void {
    if (self.refilter_source != 0) {
        _ = c.g_source_remove(self.refilter_source);
        self.refilter_source = 0;
    }
    c.gtk_filter_changed(cast(*c.GtkFilter, self.filter), c.GTK_FILTER_CHANGE_DIFFERENT);
    c.gtk_sorter_changed(cast(*c.GtkSorter, self.sorter), c.GTK_SORTER_CHANGE_DIFFERENT);
    self.syncMatches();
    self.syncColumnSort();
    self.ensureSelected();
    // What's selected may be filtered out
    if (self.owner.shownListing() == self) self.owner.showSelected();
}

fn refilterSoon(self: *Listing) void {
    if (self.refilter_source != 0) return;
    self.refilter_source = c.g_timeout_add(refilter_delay_ms, &onRefilterTimeout, self);
}

fn onRefilterTimeout(data: ?*anyopaque) callconv(.c) c.gboolean {
    const self: *Listing = cast(*Listing, data orelse return 0);
    self.refilter_source = 0;
    self.refilter();
    return 0;
}

// ---- Filter and sort ----

fn matchItem(obj: ?*anyopaque, data: ?*anyopaque) callconv(.c) c.gboolean {
    const self: *Listing = cast(*Listing, data orelse return 1);
    const row = self.rowOf(obj) orelse return 0;
    const sp = self.owner;
    const pass = switch (sp.filter) {
        .all => true,
        .pdf => row.pdf,
        .books => !row.pdf,
        .annotated => (row.annotations orelse 0) > 0,
        .in_progress => if (row.progress) |p| p.page > 1 and p.page < row.pages else false,
    };
    if (!pass) return 0;
    // Searching their text, those holding it
    if (self.source == .recents) if (sp.textMatches(row.path)) |n| if (n == 0) return 0;
    const query = sp.nameQuery();
    if (query.len == 0) return 1;
    return @intFromBool(matchesQuery(row, query));
}

pub fn matchesQuery(row: Row, query: []const u8) bool {
    if (std.ascii.findIgnoreCase(row.path, query) != null) return true;
    if (std.ascii.findIgnoreCase(row.title, query) != null) return true;
    inline for (.{ "author", "subject", "keywords" }) |field| {
        if (@field(row, field)) |text| if (std.ascii.findIgnoreCase(text, query) != null) return true;
    }
    return false;
}

fn compareItems(a_obj: ?*const anyopaque, b_obj: ?*const anyopaque, data: ?*anyopaque) callconv(.c) c_int {
    const self: *Listing = cast(*Listing, data orelse return 0);
    const a = self.rowOf(@constCast(a_obj)) orelse return 0;
    const b = self.rowOf(@constCast(b_obj)) orelse return 0;
    return toInt(orderBy(self.owner.sort, a, b));
}

/// `a` before `b`, as `sort` asks; by path when alike, so the order never wavers
pub fn orderBy(sort: StartPage.Sort, a: Row, b: Row) std.math.Order {
    const order: std.math.Order = switch (sort) {
        // Opened lately first, then the newest files
        .recent => if (a.opened != b.opened) std.math.order(b.opened, a.opened) else std.math.order(b.modified, a.modified),
        .name => orderText(a.title, b.title),
        .name_desc => orderText(b.title, a.title),
        .author => orderOptional(a.author, b.author),
        .year => std.math.order(b.year orelse 0, a.year orelse 0),
        .modified => std.math.order(b.modified, a.modified),
        .modified_oldest => std.math.order(a.modified, b.modified),
        .size => std.math.order(b.size, a.size),
    };
    return if (order != .eq) order else orderText(a.path, b.path);
}

fn compareFolders(a_obj: ?*const anyopaque, b_obj: ?*const anyopaque, _: ?*anyopaque) callconv(.c) c_int {
    const a = std.mem.span(c.gtk_string_object_get_string(cast(*c.GtkStringObject, @constCast(a_obj orelse return 0))) orelse return 0);
    const b = std.mem.span(c.gtk_string_object_get_string(cast(*c.GtkStringObject, @constCast(b_obj orelse return 0))) orelse return 0);
    return toInt(orderText(std.fs.path.dirname(a) orelse "", std.fs.path.dirname(b) orelse ""));
}

fn orderText(a: []const u8, b: []const u8) std.math.Order {
    return std.ascii.orderIgnoreCase(a, b);
}

/// Missing last
fn orderOptional(a: ?[:0]const u8, b: ?[:0]const u8) std.math.Order {
    if (a == null and b == null) return .eq;
    if (a == null) return .gt;
    if (b == null) return .lt;
    return orderText(a.?, b.?);
}

fn toInt(order: std.math.Order) c_int {
    return switch (order) {
        .lt => -1,
        .eq => 0,
        .gt => 1,
    };
}

// ---- Covers ----

/// The card's `Cover`, if its document has a picture
const COVER_KEY = "tpz-cover";
const COVER_BOX_KEY = "tpz-cover-box";
const PROGRESS_KEY = "tpz-progress";
const TITLE_KEY = "tpz-title";
const AUTHOR_KEY = "tpz-author";
/// Where reading stopped, or the full-text matches while searching
const CAPTION_KEY = "tpz-caption";

fn onCardSetup(_: *c.GtkSignalListItemFactory, obj: *c.GObject, _: ?*anyopaque) callconv(.c) void {
    const list_item = cast(*c.GtkListItem, obj);
    const card = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 6);
    c.gtk_widget_add_css_class(card, "tpz-recent");

    // The cover stands on the bottom of its box, opening on hover onto the page where
    // reading stopped; made as bound
    const cover_box = c.gtk_overlay_new();
    c.gtk_box_append(cast(*c.GtkBox, card), cover_box);
    const motion = c.gtk_event_controller_motion_new().?;
    ui.connect(motion, "enter", &onCardMotion, null);
    ui.connect(motion, "motion", &onCardMotion, null);
    ui.connect(motion, "leave", &onCardLeave, null);
    c.gtk_widget_add_controller(card, motion);

    // The reading progress, under the cover as wide as it; holding its place unknown, for
    // the titles to line up
    const bar = c.gtk_progress_bar_new();
    c.gtk_widget_set_halign(bar, c.GTK_ALIGN_CENTER);
    c.gtk_widget_set_can_target(bar, 0);
    c.gtk_box_append(cast(*c.GtkBox, card), bar);

    const title = c.gtk_label_new("");
    const title_label = cast(*c.GtkLabel, title);
    // Two lines, then cut short
    c.gtk_label_set_wrap(title_label, 1);
    c.gtk_label_set_wrap_mode(title_label, c.PANGO_WRAP_WORD_CHAR);
    c.gtk_label_set_lines(title_label, 2);
    c.gtk_label_set_ellipsize(title_label, c.PANGO_ELLIPSIZE_END);
    c.gtk_label_set_justify(title_label, c.GTK_JUSTIFY_CENTER);
    c.gtk_label_set_max_width_chars(title_label, 1);
    c.gtk_widget_set_hexpand(title, 1);
    c.gtk_box_append(cast(*c.GtkBox, card), title);

    const author = captionLabel();
    c.gtk_box_append(cast(*c.GtkBox, card), author);
    const caption = captionLabel();
    c.gtk_box_append(cast(*c.GtkBox, card), caption);

    const card_obj = cast(*c.GObject, card);
    c.g_object_set_data(card_obj, COVER_BOX_KEY, cover_box);
    c.g_object_set_data(card_obj, PROGRESS_KEY, bar);
    c.g_object_set_data(card_obj, TITLE_KEY, title);
    c.g_object_set_data(card_obj, AUTHOR_KEY, author);
    c.g_object_set_data(card_obj, CAPTION_KEY, caption);
    sizeCard(card, settings.coverSize());
    c.gtk_list_item_set_child(list_item, card);
}

fn captionLabel() *c.GtkWidget {
    const label = c.gtk_label_new("");
    c.gtk_label_set_ellipsize(cast(*c.GtkLabel, label), c.PANGO_ELLIPSIZE_END);
    c.gtk_label_set_max_width_chars(cast(*c.GtkLabel, label), 1);
    c.gtk_widget_add_css_class(label, "caption");
    c.gtk_widget_add_css_class(label, "dim-label");
    return label;
}

fn sizeCard(card: *c.GtkWidget, size: @TypeOf(settings.cover_sizes[0])) void {
    c.gtk_widget_set_size_request(card, size.w, -1);
    const cover_box = cast(*c.GtkWidget, c.g_object_get_data(cast(*c.GObject, card), COVER_BOX_KEY) orelse return);
    c.gtk_widget_set_size_request(cover_box, size.w, size.h);
}

fn onCardBind(_: *c.GtkSignalListItemFactory, obj: *c.GObject, data: ?*anyopaque) callconv(.c) void {
    const self: *Listing = cast(*Listing, data orelse return);
    const list_item = cast(*c.GtkListItem, obj);
    self.bound.append(self.owner.window().allocator, list_item) catch {};
    markItem(list_item);
    self.bindCard(list_item, true);
}

/// What the card of `list_item` shows of its document; its cover drawn again if `with_cover`
fn bindCard(self: *Listing, list_item: *c.GtkListItem, with_cover: bool) void {
    const card = cast(*c.GObject, c.gtk_list_item_get_child(list_item) orelse return);
    const row = self.rowOf(c.gtk_list_item_get_item(list_item)) orelse return;
    const bar = cast(*c.GtkWidget, c.g_object_get_data(card, PROGRESS_KEY));
    if (with_cover) {
        const cover_box = cast(*c.GtkOverlay, c.g_object_get_data(card, COVER_BOX_KEY));
        const size = settings.coverSize();
        const made = Cover.forDocument(self.owner.window().allocator, row.path, row.reading_on, row.locked, size.w, size.h);
        c.gtk_widget_set_valign(made.widget, c.GTK_ALIGN_END);
        // The one before goes with its widget
        c.gtk_overlay_set_child(cover_box, made.widget);
        c.g_object_set_data(card, COVER_KEY, made.cover);
        c.gtk_widget_set_size_request(bar, made.width, -1);
    }
    c.gtk_progress_bar_set_fraction(cast(*c.GtkProgressBar, bar), if (row.progress) |p| p.fraction else 0);
    c.gtk_widget_set_opacity(bar, if (row.progress != null) 1 else 0);

    c.gtk_label_set_text(cast(*c.GtkLabel, c.g_object_get_data(card, TITLE_KEY)), row.title.ptr);
    setCaption(cast(*c.GtkLabel, c.g_object_get_data(card, AUTHOR_KEY)), row.author orelse "");
    var buf: [96]u8 = undefined;
    const caption: [:0]const u8 = if (self.source == .recents and self.owner.textMatches(row.path) != null) blk: {
        const n = self.owner.textMatches(row.path).?;
        break :blk i18n.print(&buf, i18n.trn("%d match", "%d matches", n), .{@as(c_int, @intCast(n))});
    } else if (row.progress) |p|
        i18n.print(&buf, tr("Page %d of %d"), .{ @as(c_int, @intCast(p.page)), @as(c_int, @intCast(row.pages)) })
    else
        "";
    setCaption(cast(*c.GtkLabel, c.g_object_get_data(card, CAPTION_KEY)), caption);
}

/// `text` on `label`, which shows only with some
fn setCaption(label: *c.GtkLabel, text: [:0]const u8) void {
    c.gtk_label_set_text(label, text.ptr);
    c.gtk_widget_set_visible(cast(*c.GtkWidget, label), @intFromBool(text.len > 0));
}

fn onUnbind(_: *c.GtkSignalListItemFactory, obj: *c.GObject, data: ?*anyopaque) callconv(.c) void {
    const self: *Listing = cast(*Listing, data orelse return);
    const list_item = cast(*c.GtkListItem, obj);
    for (self.bound.items, 0..) |b, i| if (b == list_item) {
        _ = self.bound.swapRemove(i);
        break;
    };
}

/// What shows `path` now, with what it says now
fn rebind(self: *Listing, path: []const u8) void {
    for (self.bound.items) |list_item| {
        const obj = c.gtk_list_item_get_item(list_item) orelse continue;
        const item_path = std.mem.span(c.gtk_string_object_get_string(cast(*c.GtkStringObject, obj)) orelse continue);
        if (std.mem.eql(u8, item_path, path)) self.bindAgain(list_item);
    }
}

/// What shows again, as the recent documents changed: where reading stopped, the
/// details last kept
pub fn rebindAll(self: *Listing) void {
    for (self.bound.items) |list_item| self.bindAgain(list_item);
}

/// The cards' captions again, their covers left as they are: the full-text matches
/// as the search goes on
pub fn recaption(self: *Listing) void {
    for (self.bound.items) |list_item| {
        if (c.g_object_get_data(cast(*c.GObject, list_item), COLUMN_KEY) == null) self.bindCard(list_item, false);
    }
}

fn bindAgain(self: *Listing, list_item: *c.GtkListItem) void {
    if (c.g_object_get_data(cast(*c.GObject, list_item), COLUMN_KEY)) |k| {
        self.bindCellAs(list_item, @fromBackingInt(@intCast(@intFromPtr(k) - 1)));
    } else self.bindCard(list_item, true);
}

// ---- List ----

const Column = enum {
    title,
    author,
    year,
    format,
    pages,
    size,
    modified,
    opened,
    folder,

    fn heading(self: Column) [*:0]const u8 {
        return switch (self) {
            .title => i18n.mark("Title"),
            .author => i18n.mark("Author"),
            .year => i18n.mark("Year"),
            .format => i18n.mark("Format"),
            .pages => i18n.mark("Pages"),
            .size => i18n.mark("Size"),
            .modified => i18n.mark("Modified"),
            .opened => i18n.mark("Last Opened"),
            .folder => i18n.mark("Folder"),
        };
    }

    /// The start page's sort clicking its header gives, if any
    fn sort(self: Column, order: Direction) ?StartPage.Sort {
        return switch (self) {
            .title => if (order == .ascending) .name else .name_desc,
            .author => .author,
            .year => .year,
            .size => .size,
            .modified => if (order == .ascending) .modified_oldest else .modified,
            .opened => .recent,
            .format, .pages, .folder => null,
        };
    }
};

const Direction = enum { ascending, descending };
const COLUMN_KEY = "tpz-column";

fn onCellSetup(_: *c.GtkSignalListItemFactory, obj: *c.GObject, _: ?*anyopaque) callconv(.c) void {
    const label = c.gtk_label_new("");
    c.gtk_label_set_xalign(cast(*c.GtkLabel, label), 0);
    c.gtk_label_set_ellipsize(cast(*c.GtkLabel, label), c.PANGO_ELLIPSIZE_END);
    c.gtk_list_item_set_child(cast(*c.GtkListItem, obj), label);
}

fn Cell(comptime column: Column) type {
    return struct {
        fn bind(_: *c.GtkSignalListItemFactory, obj: *c.GObject, data: ?*anyopaque) callconv(.c) void {
            const self: *Listing = cast(*Listing, data orelse return);
            const list_item = cast(*c.GtkListItem, obj);
            c.g_object_set_data(obj, COLUMN_KEY, @ptrFromInt(@as(usize, @backingInt(column)) + 1));
            self.bound.append(self.owner.window().allocator, list_item) catch {};
            markItem(list_item);
            self.bindCellAs(list_item, column);
        }
    };
}

fn bindCellAs(self: *Listing, list_item: *c.GtkListItem, column: Column) void {
    const label = cast(*c.GtkLabel, c.gtk_list_item_get_child(list_item) orelse return);
    const row = self.rowOf(c.gtk_list_item_get_item(list_item)) orelse return;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const text: [:0]const u8 = switch (column) {
        .title => row.title,
        .author => row.author orelse "",
        .year => if (row.year) |y| std.fmt.bufPrintSentinel(&buf, "{d}", .{y}, 0) catch "" else "",
        .format => row.format orelse "",
        .pages => if (row.pages > 0) std.fmt.bufPrintSentinel(&buf, "{d}", .{row.pages}, 0) catch "" else "",
        .size => if (row.size > 0) sizeText(row.size, &buf) else "",
        .modified => if (row.modified > 0) whenText(row.modified, &buf) else "",
        .opened => if (row.opened > 0) whenText(row.opened, &buf) else "",
        .folder => folderName(row.path, &buf),
    };
    c.gtk_label_set_text(label, text.ptr);
    if (column == .folder) c.gtk_widget_set_tooltip_text(cast(*c.GtkWidget, label), std.fmt.bufPrintSentinel(&buf, "{s}", .{std.fs.path.dirname(row.path) orelse ""}, 0) catch "");
}

fn sizeText(size: u64, buf: []u8) [:0]const u8 {
    const text = c.g_format_size(size) orelse return "";
    defer c.g_free(text);
    return std.fmt.bufPrintSentinel(buf, "{s}", .{std.mem.span(text)}, 0) catch "";
}

/// A date, in the user's way of writing one
fn whenText(seconds: i64, buf: []u8) [:0]const u8 {
    const time = c.g_date_time_new_from_unix_local(seconds) orelse return "";
    defer c.g_date_time_unref(time);
    // Translators: a file's date in the start page's list, as strftime writes it
    const text = c.g_date_time_format(time, tr("%-d %b %Y")) orelse return "";
    defer c.g_free(text);
    return std.fmt.bufPrintSentinel(buf, "{s}", .{std.mem.span(text)}, 0) catch "";
}

/// Its folder: within a library folder, from there, as "papers/2024", or that folder's own
/// name; else from the home folder, as "~/…"
fn folderName(path: []const u8, buf: []u8) [:0]const u8 {
    const dir = std.fs.path.dirname(path) orelse return "";
    if (collection.rootOf(dir)) |root| {
        const rest = std.mem.trimStart(u8, dir[root.len..], "/\\");
        const name = if (rest.len > 0) rest else std.fs.path.basename(root);
        return std.fmt.bufPrintSentinel(buf, "{s}", .{name}, 0) catch "";
    }
    const home = std.mem.span(c.g_get_home_dir());
    if (home.len > 0 and std.mem.startsWith(u8, dir, home)) {
        return std.fmt.bufPrintSentinel(buf, "~{s}", .{dir[home.len..]}, 0) catch "";
    }
    return std.fmt.bufPrintSentinel(buf, "{s}", .{dir}, 0) catch "";
}

/// A header clicked: the start page sorts by it, covers too
fn onColumnSort(sorter: *c.GtkSorter, _: c.GtkSorterChange, data: ?*anyopaque) callconv(.c) void {
    const self: *Listing = cast(*Listing, data orelse return);
    if (self.syncing_sort) return;
    const cv_sorter = cast(*c.GtkColumnViewSorter, sorter);
    const column = c.gtk_column_view_sorter_get_primary_sort_column(cv_sorter) orelse return;
    const order: Direction = if (c.gtk_column_view_sorter_get_primary_sort_order(cv_sorter) == c.GTK_SORT_ASCENDING) .ascending else .descending;
    for (self.column_list, std.enums.values(Column)) |col, kind| {
        if (col != column) continue;
        const sort = kind.sort(order) orelse return;
        self.owner.setSort(sort);
        return;
    }
}

/// The header of the start page's sort shows it
fn syncColumnSort(self: *Listing) void {
    self.syncing_sort = true;
    defer self.syncing_sort = false;
    const sort = self.owner.sort;
    for (self.column_list, std.enums.values(Column)) |col, kind| {
        for ([_]Direction{ .ascending, .descending }) |dir| {
            if (kind.sort(dir) != sort) continue;
            // A sort both ways of one header shows its arrow; others show none
            const shown_dir: Direction = if (kind.sort(.ascending) == kind.sort(.descending)) .ascending else dir;
            c.gtk_column_view_sort_by_column(self.columns, col, if (shown_dir == .ascending) c.GTK_SORT_ASCENDING else c.GTK_SORT_DESCENDING);
            return;
        }
    }
    c.gtk_column_view_sort_by_column(self.columns, null, c.GTK_SORT_ASCENDING);
}

fn onHeaderSetup(_: *c.GtkSignalListItemFactory, obj: *c.GObject, _: ?*anyopaque) callconv(.c) void {
    const label = c.gtk_label_new("");
    c.gtk_label_set_xalign(cast(*c.GtkLabel, label), 0);
    c.gtk_label_set_ellipsize(cast(*c.GtkLabel, label), c.PANGO_ELLIPSIZE_MIDDLE);
    c.gtk_widget_add_css_class(label, "heading");
    c.gtk_widget_set_margin_top(label, 12);
    c.gtk_widget_set_margin_bottom(label, 6);
    c.gtk_widget_set_margin_start(label, 6);
    c.gtk_list_header_set_child(cast(*c.GtkListHeader, obj), label);
}

fn onHeaderBind(_: *c.GtkSignalListItemFactory, obj: *c.GObject, _: ?*anyopaque) callconv(.c) void {
    const header = cast(*c.GtkListHeader, obj);
    const label = cast(*c.GtkLabel, c.gtk_list_header_get_child(header) orelse return);
    const item = c.gtk_list_header_get_item(header) orelse return;
    const path = std.mem.span(c.gtk_string_object_get_string(cast(*c.GtkStringObject, item)) orelse return);
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    c.gtk_label_set_text(label, folderName(path, &buf).ptr);
}

// ---- Selection ----

/// Its child knows the list item, to find what was right-clicked
const LIST_ITEM_KEY = "tpz-list-item";

fn markItem(list_item: *c.GtkListItem) void {
    const child = c.gtk_list_item_get_child(list_item) orelse return;
    c.g_object_set_data(cast(*c.GObject, child), LIST_ITEM_KEY, list_item);
}

fn menuInGrid(self: *Listing, x: f64, y: f64) void {
    self.menuAt(cast(*c.GtkWidget, self.grid), x, y);
}

fn menuInColumns(self: *Listing, x: f64, y: f64) void {
    self.menuAt(cast(*c.GtkWidget, self.columns), x, y);
}

/// A document right-clicked joins the selection if it's in it, else is selected alone, as
/// in Files
fn menuAt(self: *Listing, view: *c.GtkWidget, x: f64, y: f64) void {
    var hit = c.gtk_widget_pick(view, x, y, c.GTK_PICK_DEFAULT);
    const list_item: *c.GtkListItem = while (hit) |w| : (hit = c.gtk_widget_get_parent(w)) {
        if (w == view) return;
        if (c.g_object_get_data(cast(*c.GObject, w), LIST_ITEM_KEY)) |li| break cast(*c.GtkListItem, li);
    } else return;
    const pos = c.gtk_list_item_get_position(list_item);
    if (pos == c.GTK_INVALID_LIST_POSITION) return;
    const model = cast(*c.GtkSelectionModel, self.selection);
    if (c.gtk_selection_model_is_selected(model, pos) == 0) _ = c.gtk_selection_model_select_item(model, pos, 1);
    const child = c.gtk_list_item_get_child(list_item).?;
    _ = c.gtk_widget_grab_focus(child);
    const cover: ?*Cover = if (c.g_object_get_data(cast(*c.GObject, child), COVER_KEY)) |cv| cast(*Cover, cv) else null;
    self.owner.showListMenu(self, view, x, y, if (cover != null) child else null);
}

/// The menu from the keyboard, under the first selected document in view
fn menuForKeyboard(self: *Listing) void {
    const view: *c.GtkWidget = switch (self.layout()) {
        .covers => cast(*c.GtkWidget, self.grid),
        .list => cast(*c.GtkWidget, self.columns),
    };
    for (self.bound.items) |list_item| {
        if (c.gtk_list_item_get_selected(list_item) == 0) continue;
        const child = c.gtk_list_item_get_child(list_item) orelse continue;
        if (c.gtk_widget_is_ancestor(child, view) == 0) continue;
        var bounds: c.graphene_rect_t = undefined;
        if (c.gtk_widget_compute_bounds(child, view, &bounds) == 0) continue;
        return self.menuAt(view, bounds.origin.x + bounds.size.width / 2, bounds.origin.y + bounds.size.height / 2);
    }
}

fn onKey(_: *c.GtkEventControllerKey, keyval: c.guint, _: c.guint, state: c.GdkModifierType, data: ?*anyopaque) callconv(.c) c.gboolean {
    const self: *Listing = cast(*Listing, data orelse return 0);
    // The context menu's keys
    if (keyval == c.GDK_KEY_Menu or (keyval == c.GDK_KEY_F10 and (state & c.GDK_SHIFT_MASK) != 0)) {
        self.menuForKeyboard();
        return 1;
    }
    if (state & (c.GDK_CONTROL_MASK | c.GDK_ALT_MASK | c.GDK_SHIFT_MASK) != 0) return 0;
    switch (keyval) {
        // Of several selected, the first alone
        c.GDK_KEY_Escape => {
            if (self.selectedCount() < 2) return 0;
            const first = self.firstSelected() orelse return 0;
            _ = c.gtk_selection_model_select_item(cast(*c.GtkSelectionModel, self.selection), first, 1);
            return 1;
        },
        c.GDK_KEY_Delete, c.GDK_KEY_KP_Delete => {
            if (self.source != .recents) return 0;
            self.owner.removeSelected();
            return 1;
        },
        else => return 0,
    }
}

fn onActivate(_: ?*anyopaque, position: c.guint, data: ?*anyopaque) callconv(.c) void {
    const self: *Listing = cast(*Listing, data orelse return);
    const obj = c.g_list_model_get_item(cast(*c.GListModel, self.selection), position) orelse return;
    defer c.g_object_unref(obj);
    const path = std.mem.span(c.gtk_string_object_get_string(cast(*c.GtkStringObject, obj)) orelse return);
    self.owner.openDocument(path);
}

fn onSelectionChanged(_: *c.GtkSelectionModel, _: c.guint, _: c.guint, data: ?*anyopaque) callconv(.c) void {
    const self: *Listing = cast(*Listing, data orelse return);
    if (self.owner.shownListing() == self) self.owner.showSelected();
}

/// Paths of the selected items, borrowed from the store
pub fn selectedPaths(self: *Listing, allocator: std.mem.Allocator, pdf_only: bool) std.ArrayList([:0]const u8) {
    var out: std.ArrayList([:0]const u8) = .empty;
    const bitset = c.gtk_selection_model_get_selection(cast(*c.GtkSelectionModel, self.selection)) orelse return out;
    defer c.gtk_bitset_unref(bitset);
    var iter: c.GtkBitsetIter = undefined;
    var pos: c.guint = 0;
    var more = c.gtk_bitset_iter_init_first(&iter, bitset, &pos) != 0;
    while (more) : (more = c.gtk_bitset_iter_next(&iter, &pos) != 0) {
        const obj = c.g_list_model_get_item(cast(*c.GListModel, self.selection), pos) orelse continue;
        defer c.g_object_unref(obj);
        // Kept by the store while listed
        const path = std.mem.span(c.gtk_string_object_get_string(cast(*c.GtkStringObject, obj)) orelse continue);
        if (pdf_only) {
            const row = self.rowAt(path) orelse continue;
            if (!row.pdf) continue;
        }
        out.append(allocator, path) catch break;
    }
    return out;
}

pub fn selectedCount(self: *Listing) usize {
    const bitset = c.gtk_selection_model_get_selection(cast(*c.GtkSelectionModel, self.selection)) orelse return 0;
    defer c.gtk_bitset_unref(bitset);
    return @intCast(c.gtk_bitset_get_size(bitset));
}

pub fn selectAll(self: *Listing) void {
    _ = c.gtk_selection_model_select_all(cast(*c.GtkSelectionModel, self.selection));
}

pub fn clearSelection(self: *Listing) void {
    _ = c.gtk_selection_model_unselect_all(cast(*c.GtkSelectionModel, self.selection));
}

/// Select `path` alone, if listed
pub fn select(self: *Listing, path: []const u8) void {
    const model = cast(*c.GListModel, self.selection);
    const n = c.g_list_model_get_n_items(model);
    var i: c.guint = 0;
    while (i < n) : (i += 1) {
        const obj = c.g_list_model_get_item(model, i) orelse continue;
        defer c.g_object_unref(obj);
        const p = std.mem.span(c.gtk_string_object_get_string(cast(*c.GtkStringObject, obj)) orelse continue);
        if (!std.mem.eql(u8, p, path)) continue;
        // In view, selected alone
        switch (self.layout()) {
            .covers => c.gtk_grid_view_scroll_to(self.grid, i, c.GTK_LIST_SCROLL_SELECT, null),
            .list => c.gtk_column_view_scroll_to(self.columns, i, null, c.GTK_LIST_SCROLL_SELECT, null),
        }
        return;
    }
}

/// The selected document, if one alone is
pub fn selectedRow(self: *Listing) ?Row {
    if (self.selectedCount() != 1) return null;
    const a = self.owner.window().allocator;
    var paths = self.selectedPaths(a, false);
    defer paths.deinit(a);
    if (paths.items.len != 1) return null;
    return self.rowAt(paths.items[0]);
}

fn onResetFilters(_: *c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    cast(*Listing, data orelse return).owner.resetFilters();
}

fn onSearchContent(_: *c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    cast(*Listing, data orelse return).owner.openSearch(.text);
}

// ---- Folders ----

fn onChooseFolder(_: *c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    const self: *Listing = cast(*Listing, data orelse return);
    const dialog = c.gtk_file_dialog_new().?;
    defer c.g_object_unref(dialog);
    c.gtk_file_dialog_set_title(dialog, tr("Choose a Folder of Documents"));
    c.gtk_file_dialog_select_folder(dialog, cast(*c.GtkWindow, self.owner.window().window), null, &onFolderChosen, null);
}

fn onFolderChosen(source: ?*c.GObject, result: ?*c.GAsyncResult, _: ?*anyopaque) callconv(.c) void {
    const file = c.gtk_file_dialog_select_folder_finish(cast(*c.GtkFileDialog, source), result, null) orelse return;
    defer c.g_object_unref(file);
    const path = c.g_file_get_path(file) orelse return;
    defer c.g_free(path);
    settings.setLibraryFolders(&.{std.mem.span(path)});
}
