//! Documents listed as covers or as a list of their details, filtered, searched and sorted
//! with the start page's controls: every document in the library folders, the collection,
//! or the recent documents. Thousands may be listed, so only those in view have widgets, as
//! GtkGridView and GtkColumnView make them. The collection is browsed folder by folder;
//! searching or filtering lists the matches below the folder at any depth.
const Listing = @This();

const std = @import("std");
const c = @import("c");

const StartPage = @import("../StartPage.zig");
const Cover = @import("Cover.zig");
const collection = @import("../../collection.zig");
const covers = @import("../../covers.zig");
const dialogs = @import("../../dialogs.zig");
const library = @import("core").library;
const recents = @import("../../recents.zig");
const settings = @import("../../settings.zig");
const ui = @import("../../ui.zig");
const i18n = @import("../../i18n.zig");
const tr = i18n.tr;
const cast = ui.cast;

/// The folders are counted again this long after a document's details change
const recount_delay_ms = 250;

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

    /// Read past its first page, not to its end
    pub fn inProgress(row: Row) bool {
        const p = row.progress orelse return false;
        return p.page > 1 and p.page < row.pages;
    }

    /// Shown with the start page's `filter`
    pub fn passes(row: Row, filter: StartPage.Filter) bool {
        return switch (filter) {
            .all => true,
            .pdf => row.pdf,
            .books => !row.pdf,
            .annotated => (row.annotations orelse 0) > 0,
            .in_progress => row.inProgress(),
        };
    }
};

source: Source,
/// Set in `connect`
owner: *StartPage = undefined,
/// Holds `stack`; a GtkOverlay so its layout manager re-presents popovers that resize
root: *c.GtkWidget,
/// Children: "items", "empty"
stack: *c.GtkStack,
/// "covers", "list", "no-matches", inside "items"
layouts: *c.GtkStack,
banner: *c.AdwBanner,
empty: *c.AdwStatusPage,
/// On the page saying nothing matches
reset_btn: *c.GtkWidget,
/// Nothing named so: look in the content instead; the recent documents' only
search_content_btn: *c.GtkWidget,
/// A button per folder from the library folder down
path_bar: *c.GtkBox,
/// Paths, in the source's order
store: *c.GtkStringList,
filter: *c.GtkCustomFilter,
filtered: *c.GtkFilterListModel,
/// The start page's sort, whichever the layout
sorter: *c.GtkCustomSorter,
sorted: *c.GtkSortListModel,
/// The subfolders of the folder browsed, listed first
folder_store: *c.GtkStringList,
/// `folder_store`, then `sorted`
visible: *c.GListModel,
selection: *c.GtkMultiSelection,
grid: *c.GtkGridView,
columns: *c.GtkColumnView,
/// A column per `Column`
column_list: [std.enums.values(Column).len]*c.GtkColumnViewColumn = undefined,
/// List items bound now, to show an item's change at once
bound: std.ArrayList(*c.GtkListItem) = .empty,
/// Of the recent documents, their files' times and sizes, as they are listed
stamps: std.StringHashMapUnmanaged(ui.FileStamp) = .empty,
/// Waiting to count the folders again
recount_source: c_uint = 0,
/// Set while the column headers are set to show the start page's sort
syncing_sort: bool = false,
columns_built: bool = false,
/// What the collection, while not shown, does once it is
pending: Pending = .none,
connected: bool = false,
/// The folder browsed, owned; null in the library folder, or among them if several
folder: ?[:0]u8 = null,
folders: std.ArrayList(Folder) = .empty,
/// Folders browsed before, to go back to, and gone back from; "" for the library folders
back: std.ArrayList([:0]u8) = .empty,
forward: std.ArrayList([:0]u8) = .empty,
/// A path bar button's target, gone to once its click is over
going_to: ?[:0]u8 = null,

/// A folder holding some of the documents shown, at any depth
pub const Folder = struct {
    path: [:0]u8,
    /// Its documents shown
    count: usize = 0,
    /// Of those, the PDFs, those read partway, and the bytes of their files
    pdfs: usize = 0,
    in_progress: usize = 0,
    size: u64 = 0,
    /// The first of them, for their covers on its card
    samples: [4]?[:0]u8 = @splat(null),

    fn deinit(self: Folder, a: std.mem.Allocator) void {
        a.free(self.path);
        for (self.samples) |sample| if (sample) |p| a.free(p);
    }
};

pub fn create(source: Source) Listing {
    const store = c.gtk_string_list_new(null).?;
    // The models take the filter and sorters; set up in `connect`, as they call back
    const filter = c.gtk_custom_filter_new(null, null, null).?;
    const filtered = c.gtk_filter_list_model_new(cast(*c.GListModel, store), cast(*c.GtkFilter, filter)).?;
    _ = c.g_object_ref(filter);
    const sorter = c.gtk_custom_sorter_new(null, null, null).?;
    const sorted = c.gtk_sort_list_model_new(cast(*c.GListModel, filtered), cast(*c.GtkSorter, sorter)).?;
    _ = c.g_object_ref(sorter);
    const folder_store = c.gtk_string_list_new(null).?;
    const parts = c.g_list_store_new(c.g_list_model_get_type()).?;
    c.g_list_store_append(parts, folder_store);
    c.g_list_store_append(parts, sorted);
    c.g_object_unref(folder_store);
    c.g_object_unref(sorted);
    const flat = cast(*c.GListModel, c.gtk_flatten_list_model_new(cast(*c.GListModel, parts)).?);
    _ = c.g_object_ref(flat);
    const selection = c.gtk_multi_selection_new(flat).?;

    const grid_factory = c.gtk_signal_list_item_factory_new().?;
    const grid = cast(*c.GtkGridView, c.gtk_grid_view_new(null, grid_factory));
    c.gtk_grid_view_set_max_columns(grid, 24);
    c.gtk_grid_view_set_enable_rubberband(grid, 1);
    c.gtk_widget_add_css_class(cast(*c.GtkWidget, grid), "tpz-collection");
    const grid_scrolled = scrolledFor(cast(*c.GtkWidget, grid));

    const columns = cast(*c.GtkColumnView, c.gtk_column_view_new(null));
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
    const path_bar = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 0);
    c.gtk_widget_add_css_class(path_bar, "tpz-path-bar");
    c.gtk_widget_set_visible(path_bar, 0);
    const items_box = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 0);
    c.gtk_box_append(cast(*c.GtkBox, items_box), cast(*c.GtkWidget, banner));
    c.gtk_box_append(cast(*c.GtkBox, items_box), path_bar);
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

    const root = c.gtk_overlay_new().?;
    c.gtk_overlay_set_child(cast(*c.GtkOverlay, root), cast(*c.GtkWidget, stack));

    return .{
        .source = source,
        .pending = if (source == .collection) .refilter else .none,
        .root = root,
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
        .sorted = sorted,
        .folder_store = folder_store,
        .visible = flat,
        .path_bar = cast(*c.GtkBox, path_bar),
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

    const nav = c.gtk_gesture_click_new().?;
    c.gtk_gesture_single_set_button(cast(*c.GtkGestureSingle, nav), 0);
    ui.connect(nav, "pressed", &onNavButton, self);
    c.gtk_widget_add_controller(self.root, cast(*c.GtkEventController, nav));

    if (self.source == .collection) collection.subscribe(.{ .on_event = &onEvent, .data = self });
    self.connected = true;
    if (self.source == .collection and collection.isLoaded()) self.reload();
    self.applyLayout();
}

fn ensureColumns(self: *Listing) void {
    if (self.columns_built) return;
    self.columns_built = true;
    inline for (comptime std.enums.values(Column), 0..) |col, i| {
        const factory = c.gtk_signal_list_item_factory_new().?;
        ui.connect(factory, "setup", if (col == .title) &onTitleCellSetup else &onCellSetup, self);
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
}

fn syncViewModel(self: *Listing) void {
    const is_list = self.layout() == .list;
    if (is_list) self.ensureColumns();
    const model = cast(*c.GtkSelectionModel, self.selection);
    const grid_model: ?*c.GtkSelectionModel = if (is_list) null else model;
    const cols_model: ?*c.GtkSelectionModel = if (is_list) model else null;
    if (c.gtk_grid_view_get_model(self.grid) != grid_model) c.gtk_grid_view_set_model(self.grid, grid_model);
    if (c.gtk_column_view_get_model(self.columns) != cols_model) c.gtk_column_view_set_model(self.columns, cols_model);
}

pub fn deinit(self: *Listing) void {
    const a = self.owner.window().allocator;
    if (self.connected and self.source == .collection) collection.unsubscribe(self);
    if (self.recount_source != 0) _ = c.g_source_remove(self.recount_source);
    self.recount_source = 0;
    self.bound.deinit(a);
    self.freeStamps();
    c.g_object_unref(self.filter);
    c.g_object_unref(self.sorter);
    c.g_object_unref(self.selection);
    c.g_object_unref(self.visible);
    self.freeFolders();
    self.folders.deinit(a);
    if (self.folder) |f| a.free(f);
    for ([_]*std.ArrayList([:0]u8){ &self.back, &self.forward }) |list| {
        for (list.items) |p| a.free(p);
        list.deinit(a);
    }
    if (self.going_to) |p| a.free(p);
}

fn freeStamps(self: *Listing) void {
    const a = self.owner.window().allocator;
    var keys = self.stamps.keyIterator();
    while (keys.next()) |k| a.free(k.*);
    self.stamps.clearAndFree(a);
}

/// Each also does what those before it do
const Pending = enum { none, rebind, refilter, resort };

/// The collection shows: loaded and scanned if not yet, and listed as it changed meanwhile
pub fn shown(self: *Listing) void {
    if (self.source == .collection) collection.ensureScanned();
    self.syncState();
    const pending = self.pending;
    self.pending = .none;
    if (@backingInt(pending) >= @backingInt(Pending.refilter)) self.relist(pending == .resort);
    if (pending != .none) self.rebindAll();
}

/// The collection, while the recent documents show: what changes waits until it shows
fn waitFor(self: *Listing, work: Pending) bool {
    if (self.source != .collection or self.owner.view == .collection) return false;
    if (@backingInt(work) > @backingInt(self.pending)) self.pending = work;
    return true;
}

// ---- What is listed ----

/// The recent documents to list, borrowed, newest first, with their files' times and sizes
/// to sort by
pub fn setPaths(self: *Listing, paths: []const [:0]const u8, file_stamps: []const ui.FileStamp) void {
    std.debug.assert(self.source == .recents);
    const w = self.owner.window();
    const a = w.allocator;
    self.freeStamps();
    for (paths, file_stamps) |p, s| {
        const key = a.dupe(u8, p) catch continue;
        self.stamps.put(a, key, s) catch a.free(key);
    }
    // Selected as they were, else what takes the first's place, as one is forgotten
    var was = self.selectedPaths(a, false);
    defer was.deinit(a);
    const first = self.firstSelected();
    // Borrowed from the store, which lets them go
    for (was.items) |*p| p.* = a.dupeSentinel(u8, p.*, 0) catch "";
    defer for (was.items) |p| if (p.len > 0) a.free(p);
    self.replaceAll(self.store, paths) catch return;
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
    if (self.firstSelected() != null) return;
    // The first, folder or not: the view scrolls to what is selected
    if (c.g_list_model_get_n_items(cast(*c.GListModel, self.selection)) == 0) return;
    _ = c.gtk_selection_model_select_item(cast(*c.GtkSelectionModel, self.selection), 0, 1);
}

/// The path listed at `pos`, kept by the store
fn pathAt(self: *Listing, pos: c.guint) ?[:0]const u8 {
    const obj = c.g_list_model_get_item(cast(*c.GListModel, self.selection), pos) orelse return null;
    defer c.g_object_unref(obj);
    return pathOf(obj);
}

/// The path `obj`, a string object of the store, holds
fn pathOf(obj: ?*anyopaque) ?[:0]const u8 {
    return std.mem.span(c.gtk_string_object_get_string(cast(*c.GtkStringObject, obj orelse return null)) orelse return null);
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
    self.replaceAll(self.store, collection.all()) catch return;
    self.syncState();
}

/// `store` to list `items`: paths, or what has a `path`
fn replaceAll(self: *Listing, store: *c.GtkStringList, items: anytype) error{OutOfMemory}!void {
    try self.splice(store, 0, c.g_list_model_get_n_items(cast(*c.GListModel, store)), items);
}

/// Of `store`, `removed` from `pos` replaced with `items`: paths, or what has a `path`
fn splice(self: *Listing, store: *c.GtkStringList, pos: c.guint, removed: c.guint, items: anytype) error{OutOfMemory}!void {
    const a = self.owner.window().allocator;
    const strv = try a.alloc(?[*:0]const u8, items.len + 1);
    defer a.free(strv);
    for (items, 0..) |item, i| strv[i] = if (@TypeOf(item) == [:0]const u8) item.ptr else item.path.ptr;
    strv[items.len] = null;
    c.gtk_string_list_splice(store, pos, removed, @ptrCast(strv.ptr));
}

fn onEvent(data: ?*anyopaque, event: collection.Event) void {
    const self: *Listing = cast(*Listing, data orelse return);
    switch (event) {
        .splice => |s| {
            self.splice(self.store, s.pos, s.removed, collection.all()[s.pos..][0..s.added]) catch return self.reload();
            self.syncState();
        },
        .changed => |pos| {
            const path = collection.all()[pos].path;
            // Filtered and sorted again alone; the store is in the collection's order
            c.g_list_model_items_changed(cast(*c.GListModel, self.store), pos, 1, 1);
            self.rebind(path);
            self.syncMatches();
            self.recountSoon();
            // Its details in the sidebar, if selected
            if (self.owner.shownListing() == self) if (self.selectedRow()) |sel| if (std.mem.eql(u8, sel.path, path)) self.owner.showSelected();
        },
        .progress => self.syncState(),
    }
}

/// The document at `obj`, a string object holding its path
pub fn rowOf(self: *const Listing, obj: ?*anyopaque) ?Row {
    return self.rowAt(pathOf(obj) orelse return null);
}

/// What is known of `path`: what it says of itself, and where reading stopped in it
pub fn rowAt(self: *const Listing, path: [:0]const u8) ?Row {
    const item = collection.get(path);
    const entry = self.owner.recentEntry(path);
    if (self.source == .collection and item == null) return null;
    if (self.source == .recents and entry == null) return null;
    var row: Row = .{ .path = path, .title = ui.basename(path), .pdf = library.isPdf(null, path) };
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
        row.pdf = library.isPdf(e.format, path);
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
        const folders = collection.libraryRoots();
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
    const n = c.g_list_model_get_n_items(self.visible);
    const listed = c.g_list_model_get_n_items(cast(*c.GListModel, self.store)) > 0;
    // Searching the text, more may come
    const pending = self.source == .recents and self.owner.searchingText() and self.owner.full_text.running();
    self.syncViewModel();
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

/// The covers drawn at the start page's size
pub fn applyCoverSize(self: *Listing) void {
    const size = settings.coverSize();
    for (self.bound.items) |list_item| {
        if (!isCard(list_item)) continue;
        const card = c.gtk_list_item_get_child(list_item) orelse continue;
        sizeCard(card, size);
        self.bindCard(list_item, true);
    }
}

/// The cover of `path` on a card in view, if any
pub fn coverOf(self: *Listing, path: []const u8) ?*Cover {
    if (self.layout() != .covers) return null;
    for (self.bound.items) |list_item| {
        if (!isCard(list_item)) continue;
        const item_path = pathOf(c.gtk_list_item_get_item(list_item)) orelse continue;
        if (!std.mem.eql(u8, item_path, path)) continue;
        return coverOfCard(c.gtk_list_item_get_child(list_item) orelse return null);
    }
    return null;
}

fn onCardMotion(motion: *c.GtkEventControllerMotion, x: f64, y: f64, _: ?*anyopaque) callconv(.c) void {
    const card = c.gtk_event_controller_get_widget(cast(*c.GtkEventController, motion)) orelse return;
    const cover = coverOfCard(card) orelse return;
    cover.pointerAt(card, x, y);
}

fn onCardLeave(motion: *c.GtkEventControllerMotion, _: ?*anyopaque) callconv(.c) void {
    const card = c.gtk_event_controller_get_widget(cast(*c.GtkEventController, motion)) orelse return;
    const cover = coverOfCard(card) orelse return;
    cover.pointerLeft();
}

/// Filter again, as the start page's search, filter or folder changed
pub fn refilter(self: *Listing) void {
    self.relist(false);
}

/// Filter and sort again, as the sort or the documents' details changed
pub fn resort(self: *Listing) void {
    self.relist(true);
}

fn relist(self: *Listing, sort: bool) void {
    if (self.waitFor(if (sort) .resort else .refilter)) return;
    if (self.recount_source != 0) {
        _ = c.g_source_remove(self.recount_source);
        self.recount_source = 0;
    }
    if (self.source == .collection) {
        self.checkFolder();
        self.listFolders();
        self.syncPathBar();
    }
    c.gtk_filter_changed(cast(*c.GtkFilter, self.filter), c.GTK_FILTER_CHANGE_DIFFERENT);
    if (sort) c.gtk_sorter_changed(cast(*c.GtkSorter, self.sorter), c.GTK_SORTER_CHANGE_DIFFERENT);
    self.syncMatches();
    self.syncColumnSort();
    self.ensureSelected();
    // What's selected may be filtered out
    if (self.owner.shownListing() == self) self.owner.showSelected();
}

fn recountSoon(self: *Listing) void {
    if (self.recount_source != 0) return;
    self.recount_source = c.g_timeout_add(recount_delay_ms, &onRecountTimeout, self);
}

/// The folders and what they hold, as the documents' details changed
fn onRecountTimeout(data: ?*anyopaque) callconv(.c) c.gboolean {
    const self: *Listing = cast(*Listing, data orelse return 0);
    self.recount_source = 0;
    self.listFolders();
    self.ensureSelected();
    return 0;
}

// ---- Folders ----

fn browsing(self: *const Listing) bool {
    return self.source == .collection;
}

/// Searching or filtering: the matches below the folder at any depth, without folders
fn flattened(self: *const Listing) bool {
    return self.owner.nameQuery().len > 0 or self.owner.filter != .all;
}

/// The folder browsed: the library folder, if only one; null among several
fn here(self: *const Listing) ?[:0]const u8 {
    if (self.folder) |f| return f;
    const roots = collection.libraryRoots();
    return if (roots.len == 1) roots[0] else null;
}

const under = collection.under;

fn childOf(path: []const u8, dir: []const u8) ?[]const u8 {
    if (!under(path, dir)) return null;
    const start = if (std.Io.Dir.path.isSep(dir[dir.len - 1])) dir.len else dir.len + 1;
    const sep = std.mem.findAnyPos(u8, path, start, std.Io.Dir.path.sep_str ++ "/") orelse return null;
    return path[0..sep];
}

/// The subfolders holding documents the filter shows, by name
fn listFolders(self: *Listing) void {
    const a = self.owner.window().allocator;
    self.freeFolders();
    if (self.browsing() and !self.flattened()) {
        const h = self.here();
        for (collection.all()) |*item| {
            const child: []const u8 = if (h) |dir|
                childOf(item.path, dir) orelse continue
            else
                collection.rootOf(std.Io.Dir.path.dirname(item.path) orelse continue) orelse continue;
            const row = self.rowAt(item.path) orelse continue;
            if (!row.passes(self.owner.filter)) continue;
            const folder = for (self.folders.items) |*f| {
                if (std.mem.eql(u8, f.path, child)) break f;
            } else blk: {
                const path = a.dupeSentinel(u8, child, 0) catch continue;
                self.folders.append(a, .{ .path = path }) catch {
                    a.free(path);
                    continue;
                };
                break :blk &self.folders.items[self.folders.items.len - 1];
            };
            if (folder.count < folder.samples.len) folder.samples[folder.count] = a.dupeSentinel(u8, item.path, 0) catch null;
            folder.count += 1;
            folder.pdfs += @intFromBool(row.pdf);
            folder.in_progress += @intFromBool(row.inProgress());
            folder.size += row.size;
        }
        std.mem.sort(Folder, self.folders.items, {}, struct {
            fn lessThan(_: void, x: Folder, y: Folder) bool {
                return orderText(std.Io.Dir.path.basename(x.path), std.Io.Dir.path.basename(y.path)) == .lt;
            }
        }.lessThan);
    }
    // Listed above the documents: the view would keep to the one it showed first
    const view: *c.GtkWidget = switch (self.layout()) {
        .covers => cast(*c.GtkWidget, self.grid),
        .list => cast(*c.GtkWidget, self.columns),
    };
    const at_top = if (c.gtk_scrollable_get_vadjustment(cast(*c.GtkScrollable, view))) |adj| c.gtk_adjustment_get_value(adj) == 0 else true;
    self.replaceAll(self.folder_store, self.folders.items) catch {};
    if (at_top) self.scrollToTop();
}

fn freeFolders(self: *Listing) void {
    const a = self.owner.window().allocator;
    for (self.folders.items) |f| f.deinit(a);
    self.folders.clearRetainingCapacity();
}

pub fn selectedFolder(self: *Listing) ?*const Folder {
    if (self.folders.items.len == 0) return null;
    const bitset = c.gtk_selection_model_get_selection(cast(*c.GtkSelectionModel, self.selection)) orelse return null;
    defer c.gtk_bitset_unref(bitset);
    if (c.gtk_bitset_get_size(bitset) != 1) return null;
    return self.folderAtPos(c.gtk_bitset_get_minimum(bitset));
}

/// The folder listed at `pos`, if a folder is: they come first, in `folders`' order
fn folderAtPos(self: *const Listing, pos: c.guint) ?*const Folder {
    return if (pos < self.folders.items.len) &self.folders.items[pos] else null;
}

/// The folder listed with `path`, if any
fn folderAt(self: *const Listing, path: []const u8) ?*const Folder {
    for (self.folders.items) |*f| if (std.mem.eql(u8, f.path, path)) return f;
    return null;
}

/// Browse `path`, or the library folders if null; remembered to go back to
pub fn goTo(self: *Listing, path: ?[]const u8) void {
    const a = self.owner.window().allocator;
    const from = a.dupeSentinel(u8, self.folder orelse "", 0) catch return;
    self.back.append(a, from) catch a.free(from);
    for (self.forward.items) |p| a.free(p);
    self.forward.clearRetainingCapacity();
    self.setFolder(path);
}

pub fn goUp(self: *Listing) void {
    if (!self.browsing()) return;
    const h = self.here() orelse return;
    if (self.folder == null) return;
    const roots = collection.libraryRoots();
    const is_root = for (roots) |r| {
        if (std.mem.eql(u8, r, h)) break true;
    } else false;
    // Above a library folder, the library folders, if several
    if (is_root and roots.len < 2) return;
    self.goTo(if (is_root) null else std.Io.Dir.path.dirname(h));
}

/// The folder browsed before, or after, going back
pub fn goBack(self: *Listing, forward: bool) void {
    if (!self.browsing()) return;
    const a = self.owner.window().allocator;
    const from = if (forward) &self.forward else &self.back;
    const to = if (forward) &self.back else &self.forward;
    const path = from.pop() orelse return;
    defer a.free(path);
    const here_now = a.dupeSentinel(u8, self.folder orelse "", 0) catch return;
    to.append(a, here_now) catch a.free(here_now);
    self.setFolder(if (path.len > 0) path else null);
}

/// Browse `path`; the folder left selected if listed there, as on going up or back, else
/// from the top
fn setFolder(self: *Listing, path: ?[]const u8) void {
    const a = self.owner.window().allocator;
    const new: ?[:0]u8 = if (path) |p| a.dupeSentinel(u8, p, 0) catch return else null;
    const left = self.folder;
    defer if (left) |f| a.free(f);
    self.folder = new;
    self.clearSelection();
    self.refilter();
    if (left) |f| if (self.folderAt(f) != null) return self.select(f);
    self.scrollToTop();
}

fn scrollToTop(self: *Listing) void {
    if (c.g_list_model_get_n_items(self.visible) == 0) return;
    switch (self.layout()) {
        .covers => c.gtk_grid_view_scroll_to(self.grid, 0, c.GTK_LIST_SCROLL_NONE, null),
        .list => c.gtk_column_view_scroll_to(self.columns, 0, null, c.GTK_LIST_SCROLL_NONE, null),
    }
}

/// Back to the top if the library folders changed under the folder browsed
fn checkFolder(self: *Listing) void {
    const f = self.folder orelse return;
    if (collection.rootOf(f) != null) return;
    self.owner.window().allocator.free(f);
    self.folder = null;
}

fn syncPathBar(self: *Listing) void {
    const bar = self.path_bar;
    while (c.gtk_widget_get_first_child(cast(*c.GtkWidget, bar))) |child| c.gtk_box_remove(bar, child);
    c.gtk_widget_set_visible(cast(*c.GtkWidget, bar), @intFromBool(self.browsing()));
    if (!self.browsing()) return;
    const roots = collection.libraryRoots();
    if (roots.len > 1) self.addCrumb(tr("Library"), "", self.folder == null);
    const h = self.here() orelse return;
    const root = collection.rootOf(h) orelse return;
    var end = root.len;
    while (true) {
        const path = h[0..end];
        const last = end == h.len;
        var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        if (path.len > root.len or roots.len > 1) self.addSeparator();
        const name = std.fmt.bufPrintSentinel(&buf, "{s}", .{std.Io.Dir.path.basename(path)}, 0) catch return;
        self.addCrumb(name.ptr, path, last);
        if (last) break;
        end = std.mem.findAnyPos(u8, h, end + 1, std.Io.Dir.path.sep_str ++ "/") orelse h.len;
    }
}

fn addSeparator(self: *Listing) void {
    const sep = c.gtk_label_new("/");
    c.gtk_widget_add_css_class(sep, "dim-label");
    c.gtk_box_append(self.path_bar, sep);
}

/// `path` is "" for the library folders
fn addCrumb(self: *Listing, name: [*:0]const u8, path: []const u8, current: bool) void {
    const btn = c.gtk_button_new_with_label(name);
    c.gtk_widget_add_css_class(btn, "flat");
    if (current) c.gtk_widget_add_css_class(btn, "heading");
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const z = std.fmt.bufPrintSentinel(&buf, "{s}", .{path}, 0) catch return;
    c.g_object_set_data_full(cast(*c.GObject, btn), "tpz-path", c.g_strdup(z.ptr), &c.g_free);
    ui.connect(btn, "clicked", &onCrumb, self);
    c.gtk_box_append(self.path_bar, btn);
}

fn onCrumb(btn: *c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    const self: *Listing = cast(*Listing, data orelse return);
    const path = std.mem.span(@as([*:0]const u8, @ptrCast(c.g_object_get_data(cast(*c.GObject, btn), "tpz-path") orelse return)));
    const a = self.owner.window().allocator;
    if (self.going_to) |p| a.free(p);
    self.going_to = a.dupeSentinel(u8, path, 0) catch return;
    // The bar is made again, this button going with it, once its click is over
    _ = c.g_idle_add(&onGoTo, self);
}

fn onGoTo(data: ?*anyopaque) callconv(.c) c.gboolean {
    const self: *Listing = cast(*Listing, data orelse return 0);
    const path = self.going_to orelse return 0;
    defer {
        self.owner.window().allocator.free(path);
        self.going_to = null;
    }
    const current = self.folder orelse "";
    if (!std.mem.eql(u8, path, current)) self.goTo(if (path.len > 0) path else null);
    return 0;
}

fn onNavButton(gesture: *c.GtkGestureClick, _: c_int, _: f64, _: f64, data: ?*anyopaque) callconv(.c) void {
    const self: *Listing = cast(*Listing, data orelse return);
    if (!self.browsing()) return;
    switch (c.gtk_gesture_single_get_current_button(cast(*c.GtkGestureSingle, gesture))) {
        8 => self.goBack(false),
        9 => self.goBack(true),
        else => return,
    }
    _ = c.gtk_gesture_set_state(cast(*c.GtkGesture, gesture), c.GTK_EVENT_SEQUENCE_CLAIMED);
}

/// A folder holding its first documents' covers stacked, their feet behind its front: on
/// hover they fan out and the front tips open toward the viewer
fn folderPicture(io: std.Io, f: *const Folder, w: c_int, h: c_int) *c.GtkWidget {
    const tab_h = 12;
    const pad = 8;
    const body_h = h - tab_h;
    const shape = c.gtk_overlay_new();
    c.gtk_widget_set_size_request(shape, w, h);
    c.gtk_widget_set_halign(shape, c.GTK_ALIGN_CENTER);
    c.gtk_widget_set_valign(shape, c.GTK_ALIGN_END);
    const back = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 0);
    const tab = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 0);
    c.gtk_widget_add_css_class(tab, "tpz-folder-tab");
    c.gtk_widget_set_halign(tab, c.GTK_ALIGN_START);
    c.gtk_widget_set_size_request(tab, @divTrunc(w * 2, 5), tab_h);
    c.gtk_box_append(cast(*c.GtkBox, back), tab);
    const body = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 0);
    c.gtk_widget_add_css_class(body, "tpz-folder");
    c.gtk_widget_set_vexpand(body, 1);
    c.gtk_box_append(cast(*c.GtkBox, back), body);
    c.gtk_overlay_set_child(cast(*c.GtkOverlay, shape), back);

    const fan: *Fan = @ptrCast(@alignCast(c.g_malloc0(@sizeOf(Fan)) orelse return shape));
    fan.* = .{ .shape = shape, .w = w, .h = h, .front = c.gtk_drawing_area_new() };
    c.g_object_set_data_full(@ptrCast(shape), FAN_KEY, fan, &Fan.free);

    var textures: [4]*c.GdkTexture = undefined;
    for (f.samples) |sample| {
        const path = sample orelse break;
        textures[fan.n] = covers.load(io, path, .cover) orelse continue;
        fan.n += 1;
    }
    const n = fan.n;
    defer for (textures[0..n]) |t| c.g_object_unref(t);
    const inner_w = w - 2 * pad;
    const paper_w = @divTrunc(inner_w * @as(c_int, if (n < 2) 84 else 74), 100);
    // Fanned: spread across the folder, the first on the left
    const step = if (n < 2) 0 else @divTrunc(inner_w - paper_w, @as(c_int, @intCast(n - 1)));
    // Stacked: each behind the first this much further up and right
    const offset = 4;
    const stack_left = pad + @divTrunc(inner_w - paper_w - offset * @as(c_int, @intCast(@max(n, 1) - 1)), 2);
    fan.front_stacked = if (n == 0) body_h - pad else @divTrunc(body_h * 3, 8);
    // The first in front: added last
    var i = n;
    while (i > 0) {
        i -= 1;
        const t = textures[i];
        const aspect = @as(f32, @floatFromInt(c.gdk_texture_get_height(t))) / @as(f32, @floatFromInt(c.gdk_texture_get_width(t)));
        const k: c_int = @intCast(i);
        const paper_h = @min(@as(c_int, @intFromFloat(@as(f32, @floatFromInt(paper_w)) * aspect)), body_h - 2 * pad);
        const paper = c.gtk_picture_new_for_paintable(cast(*c.GdkPaintable, t));
        c.gtk_picture_set_content_fit(cast(*c.GtkPicture, paper), c.GTK_CONTENT_FIT_COVER);
        c.gtk_widget_set_overflow(paper, c.GTK_OVERFLOW_HIDDEN);
        c.gtk_widget_add_css_class(paper, "tpz-folder-cover");
        // A quarter of it behind the front, however short a landscape page is, but not
        // above the folder
        const top = @max(tab_h + pad, h - fan.front_stacked + @divTrunc(paper_h, 4) - paper_h);
        fan.papers[i] = paper;
        fan.stacked[i] = .{ stack_left + k * offset, top - k * offset, paper_w, paper_h };
        fan.fanned[i] = .{ pad + k * step, top - pad, paper_w, paper_h };
        c.gtk_overlay_add_overlay(cast(*c.GtkOverlay, shape), paper);
    }
    c.gtk_widget_set_can_target(fan.front, 0);
    c.gtk_drawing_area_set_draw_func(cast(*c.GtkDrawingArea, fan.front), &Fan.drawFront, fan, null);
    c.gtk_overlay_add_overlay(cast(*c.GtkOverlay, shape), fan.front);
    ui.connect(shape, "get-child-position", &Fan.place, fan);
    if (n > 0) {
        const motion = c.gtk_event_controller_motion_new();
        ui.connect(motion, "enter", &Fan.onEnter, fan);
        ui.connect(motion, "leave", &Fan.onLeave, fan);
        c.gtk_widget_add_controller(shape, motion);
    }
    return shape;
}

const FAN_KEY = "tpz-fan";

/// A folder card's papers and front, placed between stacked and fanned by `t`
const Fan = struct {
    shape: *c.GtkWidget,
    w: c_int,
    h: c_int,
    front: *c.GtkWidget,
    /// The front's height, standing
    front_stacked: c_int = 0,
    n: usize = 0,
    papers: [4]?*c.GtkWidget = @splat(null),
    /// x, y, width, height
    stacked: [4][4]c_int = undefined,
    fanned: [4][4]c_int = undefined,
    /// 0 stacked, 1 fanned
    t: f64 = 0,
    animation: ?*c.AdwAnimation = null,

    const fan_ms = 220.0;

    fn free(data: ?*anyopaque) callconv(.c) void {
        const self: *Fan = @ptrCast(@alignCast(data orelse return));
        if (self.animation) |a| c.g_object_unref(a);
        c.g_free(self);
    }

    fn lerp(self: *const Fan, a: c_int, b: c_int) c_int {
        return a + @as(c_int, @intFromFloat(@round(@as(f64, @floatFromInt(b - a)) * self.t)));
    }

    /// The overlay's children where `t` has them; a picture would ask for its texture's size
    fn place(_: *c.GtkOverlay, widget: *c.GtkWidget, alloc: *c.GdkRectangle, data: ?*anyopaque) callconv(.c) c.gboolean {
        const self: *Fan = @ptrCast(@alignCast(data orelse return 0));
        if (widget == self.front) {
            // Past the folder's sides, which its top edge passes as it nears
            const m = margin(self.w);
            alloc.* = .{ .x = -m, .y = 0, .width = self.w + 2 * m, .height = self.h };
            return 1;
        }
        for (self.papers[0..self.n], self.stacked[0..self.n], self.fanned[0..self.n]) |paper, a, b| {
            if (paper != widget) continue;
            alloc.* = .{ .x = self.lerp(a[0], b[0]), .y = self.lerp(a[1], b[1]), .width = a[2], .height = a[3] };
            return 1;
        }
        return 0;
    }

    fn to(self: *Fan, target: f64) void {
        const span = @abs(target - self.t);
        if (span == 0) return;
        const animation = self.animation orelse blk: {
            const animation_target = c.adw_callback_animation_target_new(&onValue, self, null);
            const a = c.adw_timed_animation_new(self.shape, 0, 1, 1, animation_target);
            c.adw_timed_animation_set_easing(cast(*c.AdwTimedAnimation, a), c.ADW_EASE_OUT_CUBIC);
            self.animation = a;
            break :blk a;
        };
        const timed = cast(*c.AdwTimedAnimation, animation);
        c.adw_timed_animation_set_value_from(timed, self.t);
        c.adw_timed_animation_set_value_to(timed, target);
        c.adw_timed_animation_set_duration(timed, @intFromFloat(@max(fan_ms * span, 1.0)));
        c.adw_animation_play(animation);
    }

    fn onValue(value: f64, data: ?*anyopaque) callconv(.c) void {
        const self: *Fan = @ptrCast(@alignCast(data orelse return));
        self.t = value;
        c.gtk_widget_queue_allocate(self.shape);
        c.gtk_widget_queue_draw(self.front);
    }

    /// Tipped this far open on hover
    const open_degrees = 42.0;
    /// The viewer's distance from the folder, in its heights
    const distance = 2.2;

    /// The front tipped open by `t` on its bottom edge, toward a viewer in front of the
    /// folder's middle: its top edge comes nearer, so lower and wider. A flat shape, drawn
    /// in 2D from its projected corners
    fn drawFront(_: ?*c.GtkDrawingArea, cr: ?*c.cairo_t, _: c_int, h: c_int, data: ?*anyopaque) callconv(.c) void {
        const self: *Fan = @ptrCast(@alignCast(data orelse return));
        c.cairo_translate(cr, @floatFromInt(margin(self.w)), 0);
        const fw: f64 = @floatFromInt(self.w);
        const fh: f64 = @floatFromInt(h);
        const tall: f64 = @floatFromInt(self.front_stacked);
        const theta = std.math.degreesToRadians(open_degrees * self.t);
        const cx = fw / 2;
        const cy = fh / 2;
        const d = distance * fh;
        const scale = d / (d - tall * @sin(theta));
        const top = cy + (fh - tall * @cos(theta) - cy) * scale;
        const half = fw / 2 * scale;
        const corners = [4][2]f64{ .{ cx - half, top }, .{ cx + half, top }, .{ fw, fh }, .{ 0, fh } };
        const radii = [4]f64{ 6 * scale, 6 * scale, 8, 8 };
        const accent = ui.accentColor();
        // Its shadow on what is behind, above its top edge
        c.cairo_save(cr);
        c.cairo_translate(cr, 0, -1.5);
        quad(cr, corners, radii);
        c.cairo_set_source_rgba(cr, 0, 0, 0, 0.2);
        c.cairo_fill(cr);
        c.cairo_restore(cr);
        // Lighter as it turns up to the light, most at its top edge, nearest
        const gradient = c.cairo_pattern_create_linear(0, top, 0, fh);
        defer c.cairo_pattern_destroy(gradient);
        for ([2]f64{ 0, 1 }, [2]f64{ 0.3, 0.08 }) |at, most| {
            const light = most * @sin(theta);
            c.cairo_pattern_add_color_stop_rgb(gradient, at, accent.red + (1 - accent.red) * light, accent.green + (1 - accent.green) * light, accent.blue + (1 - accent.blue) * light);
        }
        quad(cr, corners, radii);
        c.cairo_set_source(cr, gradient);
        c.cairo_fill(cr);
    }

    /// How far past the folder's sides the front may draw
    fn margin(w: c_int) c_int {
        return @divTrunc(w, 4);
    }

    /// The four `corners`, in order, joined by straight edges, each corner rounded by its radius
    fn quad(cr: ?*c.cairo_t, corners: [4][2]f64, radii: [4]f64) void {
        for (corners, radii, 0..) |p, r, i| {
            const prev = corners[(i + 3) % 4];
            const next = corners[(i + 1) % 4];
            const in = towards(p, prev, r);
            const out = towards(p, next, r);
            if (i == 0) c.cairo_move_to(cr, in[0], in[1]) else c.cairo_line_to(cr, in[0], in[1]);
            c.cairo_curve_to(cr, p[0], p[1], p[0], p[1], out[0], out[1]);
        }
        c.cairo_close_path(cr);
    }

    /// `r` from `from` toward `target`
    fn towards(from: [2]f64, target: [2]f64, r: f64) [2]f64 {
        const dx = target[0] - from[0];
        const dy = target[1] - from[1];
        const len = @sqrt(dx * dx + dy * dy);
        if (len == 0) return from;
        const k = @min(r, len / 2) / len;
        return .{ from[0] + dx * k, from[1] + dy * k };
    }

    fn onEnter(_: *c.GtkEventControllerMotion, _: f64, _: f64, data: ?*anyopaque) callconv(.c) void {
        const self: *Fan = @ptrCast(@alignCast(data orelse return));
        self.to(1);
    }

    fn onLeave(_: *c.GtkEventControllerMotion, data: ?*anyopaque) callconv(.c) void {
        const self: *Fan = @ptrCast(@alignCast(data orelse return));
        self.to(0);
    }
};

// ---- Filter and sort ----

fn matchItem(obj: ?*anyopaque, data: ?*anyopaque) callconv(.c) c.gboolean {
    const self: *Listing = cast(*Listing, data orelse return 1);
    const row = self.rowOf(obj) orelse return 0;
    if (!row.passes(self.owner.filter)) return 0;
    const sp = self.owner;
    // Searching their text, those holding it
    if (self.source == .recents) if (sp.textMatches(row.path)) |n| if (n == 0) return 0;
    const query = sp.nameQuery();
    if (self.browsing()) {
        const flat_now = self.flattened();
        const in = if (self.here()) |h|
            (if (flat_now) under(row.path, h) else std.mem.eql(u8, std.Io.Dir.path.dirname(row.path) orelse "", h))
        else
            flat_now;
        if (!in) return 0;
    }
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

pub fn coverOfCard(card: *c.GtkWidget) ?*Cover {
    return cast(*Cover, c.g_object_get_data(cast(*c.GObject, card), COVER_KEY) orelse return null);
}

/// A card of the covers layout, not a cell of the list
fn isCard(list_item: *c.GtkListItem) bool {
    return c.g_object_get_data(cast(*c.GObject, list_item), COLUMN_KEY) == null;
}
const COVER_BOX_KEY = "tpz-cover-box";
/// Of what the card's picture shows, to draw it again only if that changed
const COVER_STAMP_KEY = "tpz-cover-stamp";
const PROGRESS_KEY = "tpz-progress";
const TITLE_KEY = "tpz-title";
const AUTHOR_KEY = "tpz-author";
/// Where reading stopped, or the full-text matches while searching
const CAPTION_KEY = "tpz-caption";

fn onCardSetup(_: *c.GtkSignalListItemFactory, obj: *c.GObject, _: ?*anyopaque) callconv(.c) void {
    const list_item = cast(*c.GtkListItem, obj);
    const card = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 6);
    c.gtk_widget_add_css_class(card, "tpz-recent");

    // The cover, bottom-aligned; made as bound
    const cover_box = c.gtk_overlay_new();
    c.gtk_box_append(cast(*c.GtkBox, card), cover_box);
    const motion = c.gtk_event_controller_motion_new().?;
    ui.connect(motion, "enter", &onCardMotion, null);
    ui.connect(motion, "motion", &onCardMotion, null);
    ui.connect(motion, "leave", &onCardLeave, null);
    c.gtk_widget_add_controller(card, motion);

    // Reading progress, as wide as the cover; there even when unknown, so titles line up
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
    const io = self.owner.window().io;
    const card = cast(*c.GObject, c.gtk_list_item_get_child(list_item) orelse return);
    const bar = cast(*c.GtkWidget, c.g_object_get_data(card, PROGRESS_KEY));
    if (self.folderOfItem(list_item)) |f| return bindFolder(io, card, bar, f);
    const row = self.rowOf(c.gtk_list_item_get_item(list_item)) orelse return;
    const size = settings.coverSize();
    const stamp = if (with_cover) coverStamp(io, row, size.w, size.h) else null;
    if (with_cover and c.g_object_get_data(card, COVER_STAMP_KEY) != stamp) {
        c.g_object_set_data(card, COVER_STAMP_KEY, stamp);
        const cover_box = cast(*c.GtkOverlay, c.g_object_get_data(card, COVER_BOX_KEY));
        const made = Cover.forDocument(self.owner.window().allocator, io, row.path, row.reading_on, row.locked, size.w, size.h);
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

/// Of all a card's picture shows of `row`, at `w` by `h`: never null
fn coverStamp(io: std.Io, row: Row, w: c_int, h: c_int) ?*anyopaque {
    var hash: std.hash.Wyhash = .init(0);
    hash.update(row.path);
    hash.update(std.mem.asBytes(&[_]c_int{ w, h }));
    hash.update(std.mem.asBytes(&[_]bool{ row.reading_on, row.locked }));
    hash.update(std.mem.asBytes(&covers.version(io, row.path, .cover)));
    if (row.reading_on) hash.update(std.mem.asBytes(&covers.version(io, row.path, .page)));
    return @ptrFromInt(@as(usize, @truncate(hash.final())) | 1);
}

/// Of all a folder card's picture shows of `f`, at `w` by `h`: never null, nor a
/// document's
fn folderStamp(io: std.Io, f: *const Folder, w: c_int, h: c_int) ?*anyopaque {
    var hash: std.hash.Wyhash = .init(1);
    hash.update(f.path);
    hash.update(std.mem.asBytes(&[_]c_int{ w, h }));
    for (f.samples) |sample| {
        const path = sample orelse break;
        hash.update(path);
        hash.update(std.mem.asBytes(&covers.version(io, path, .cover)));
    }
    return @ptrFromInt(@as(usize, @truncate(hash.final())) | 1);
}

fn bindFolder(io: std.Io, card: *c.GObject, bar: *c.GtkWidget, f: *const Folder) void {
    const size = settings.coverSize();
    const stamp = folderStamp(io, f, size.w, size.h);
    if (c.g_object_get_data(card, COVER_STAMP_KEY) != stamp) {
        c.g_object_set_data(card, COVER_STAMP_KEY, stamp);
        const cover_box = cast(*c.GtkOverlay, c.g_object_get_data(card, COVER_BOX_KEY));
        c.gtk_overlay_set_child(cover_box, folderPicture(io, f, size.w, size.h));
    }
    c.g_object_set_data(card, COVER_KEY, null);
    c.gtk_widget_set_opacity(bar, 0);
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const name = std.fmt.bufPrintSentinel(&buf, "{s}", .{std.Io.Dir.path.basename(f.path)}, 0) catch "";
    c.gtk_label_set_text(cast(*c.GtkLabel, c.g_object_get_data(card, TITLE_KEY)), name.ptr);
    var count_buf: [64]u8 = undefined;
    const count = i18n.print(&count_buf, i18n.trn("%d document", "%d documents", f.count), .{@as(c_int, @intCast(f.count))});
    setCaption(cast(*c.GtkLabel, c.g_object_get_data(card, AUTHOR_KEY)), count);
    setCaption(cast(*c.GtkLabel, c.g_object_get_data(card, CAPTION_KEY)), "");
}

fn folderOfItem(self: *const Listing, list_item: *c.GtkListItem) ?*const Folder {
    return self.folderAtPos(c.gtk_list_item_get_position(list_item));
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
        const item_path = pathOf(c.gtk_list_item_get_item(list_item)) orelse continue;
        if (std.mem.eql(u8, item_path, path)) self.bindAgain(list_item);
    }
}

/// What shows again, as the recent documents changed: where reading stopped, the
/// details last kept
pub fn rebindAll(self: *Listing) void {
    if (self.waitFor(.rebind)) return;
    for (self.bound.items) |list_item| self.bindAgain(list_item);
}

/// The cards' captions again, their covers left as they are: the full-text matches
/// as the search goes on
pub fn recaption(self: *Listing) void {
    for (self.bound.items) |list_item| {
        if (isCard(list_item)) self.bindCard(list_item, false);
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
    c.gtk_list_item_set_child(cast(*c.GtkListItem, obj), cellLabel());
}

fn cellLabel() *c.GtkWidget {
    const label = c.gtk_label_new("");
    c.gtk_label_set_xalign(cast(*c.GtkLabel, label), 0);
    c.gtk_label_set_ellipsize(cast(*c.GtkLabel, label), c.PANGO_ELLIPSIZE_END);
    c.gtk_widget_set_hexpand(label, 1);
    return label;
}

/// A title cell's label and icon
const LABEL_KEY = "tpz-label";
const ICON_KEY = "tpz-icon";

fn onTitleCellSetup(_: *c.GtkSignalListItemFactory, obj: *c.GObject, _: ?*anyopaque) callconv(.c) void {
    const box = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 6);
    const icon = c.gtk_image_new();
    c.gtk_box_append(cast(*c.GtkBox, box), icon);
    const label = cellLabel();
    c.gtk_box_append(cast(*c.GtkBox, box), label);
    c.g_object_set_data(cast(*c.GObject, box), LABEL_KEY, label);
    c.g_object_set_data(cast(*c.GObject, box), ICON_KEY, icon);
    c.gtk_list_item_set_child(cast(*c.GtkListItem, obj), box);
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
    const child = cast(*c.GObject, c.gtk_list_item_get_child(list_item) orelse return);
    const label = cast(*c.GtkLabel, c.g_object_get_data(child, LABEL_KEY) orelse @as(*anyopaque, @ptrCast(child)));
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    c.gtk_widget_set_tooltip_text(cast(*c.GtkWidget, label), null);
    const folder = self.folderOfItem(list_item);
    if (c.g_object_get_data(child, ICON_KEY)) |icon| {
        c.gtk_image_set_from_icon_name(cast(*c.GtkImage, icon), if (folder != null) "folder-symbolic" else "x-office-document-symbolic");
        if (folder != null) c.gtk_widget_add_css_class(cast(*c.GtkWidget, icon), "accent") else c.gtk_widget_remove_css_class(cast(*c.GtkWidget, icon), "accent");
    }
    if (folder) |f| {
        const text: [:0]const u8 = switch (column) {
            .title => std.fmt.bufPrintSentinel(&buf, "{s}", .{std.Io.Dir.path.basename(f.path)}, 0) catch "",
            .format => std.mem.span(tr("Folder")),
            .size => i18n.print(&buf, i18n.trn("%d document", "%d documents", f.count), .{@as(c_int, @intCast(f.count))}),
            else => "",
        };
        c.gtk_label_set_text(label, text.ptr);
        return;
    }
    const row = self.rowOf(c.gtk_list_item_get_item(list_item)) orelse return;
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
    if (column == .folder) c.gtk_widget_set_tooltip_text(cast(*c.GtkWidget, label), std.fmt.bufPrintSentinel(&buf, "{s}", .{std.Io.Dir.path.dirname(row.path) orelse ""}, 0) catch "");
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
    const dir = std.Io.Dir.path.dirname(path) orelse return "";
    if (collection.rootOf(dir)) |root| {
        const rest = std.mem.trimStart(u8, dir[root.len..], "/\\");
        const name = if (rest.len > 0) rest else std.Io.Dir.path.basename(root);
        return std.fmt.bufPrintSentinel(buf, "{s}", .{name}, 0) catch "";
    }
    return dialogs.folderForDisplay(buf, path) orelse "";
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
    if (!self.columns_built) return;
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
    // A folder is always selected alone
    const alone = c.gtk_selection_model_is_selected(model, pos) == 0 or self.folderAtPos(pos) != null;
    if (alone) _ = c.gtk_selection_model_select_item(model, pos, 1);
    const child = c.gtk_list_item_get_child(list_item).?;
    _ = c.gtk_widget_grab_focus(child);
    self.owner.showListMenu(self, view, x, y, if (coverOfCard(child) != null) child else null);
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
    // Alt+Up, Alt+Left and Alt+Right are app shortcuts, see `StartPage.browse`
    if (self.browsing() and state & (c.GDK_CONTROL_MASK | c.GDK_ALT_MASK | c.GDK_SHIFT_MASK) == 0 and keyval == c.GDK_KEY_BackSpace) {
        self.goUp();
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
    if (self.folderAtPos(position)) |f| return self.goTo(f.path);
    self.owner.openDocument(self.pathAt(position) orelse return);
}

fn onSelectionChanged(_: *c.GtkSelectionModel, _: c.guint, _: c.guint, data: ?*anyopaque) callconv(.c) void {
    const self: *Listing = cast(*Listing, data orelse return);
    if (self.owner.shownListing() == self) self.owner.showSelected();
}

/// Paths of the selected documents, and of those in the selected folders at any depth;
/// borrowed from the store and the collection
pub fn selectedPaths(self: *Listing, allocator: std.mem.Allocator, pdf_only: bool) std.ArrayList([:0]const u8) {
    var out: std.ArrayList([:0]const u8) = .empty;
    var folders = false;
    const bitset = c.gtk_selection_model_get_selection(cast(*c.GtkSelectionModel, self.selection)) orelse return out;
    defer c.gtk_bitset_unref(bitset);
    var iter: c.GtkBitsetIter = undefined;
    var pos: c.guint = 0;
    var more = c.gtk_bitset_iter_init_first(&iter, bitset, &pos) != 0;
    while (more) : (more = c.gtk_bitset_iter_next(&iter, &pos) != 0) {
        if (self.folderAtPos(pos)) |f| {
            folders = true;
            self.appendInFolder(allocator, &out, f.path, pdf_only);
            continue;
        }
        // Kept by the store while listed
        const path = self.pathAt(pos) orelse continue;
        if (pdf_only) {
            const row = self.rowAt(path) orelse continue;
            if (!row.pdf) continue;
        }
        out.append(allocator, path) catch break;
    }
    // In path order, folder by folder, each once
    if (folders) {
        std.mem.sort([:0]const u8, out.items, {}, struct {
            fn lessThan(_: void, x: [:0]const u8, y: [:0]const u8) bool {
                return std.mem.order(u8, x, y) == .lt;
            }
        }.lessThan);
        var n: usize = 0;
        for (out.items) |p| {
            if (n > 0 and std.mem.eql(u8, out.items[n - 1], p)) continue;
            out.items[n] = p;
            n += 1;
        }
        out.shrinkRetainingCapacity(n);
    }
    return out;
}

/// The documents in `dir`, at any depth, that the start page's filter shows, as its
/// card counts them; borrowed from the collection
fn appendInFolder(self: *Listing, allocator: std.mem.Allocator, out: *std.ArrayList([:0]const u8), dir: []const u8, pdf_only: bool) void {
    for (collection.all()) |*item| {
        if (!under(item.path, dir)) continue;
        const row = self.rowAt(item.path) orelse continue;
        if (!row.passes(self.owner.filter) or (pdf_only and !row.pdf)) continue;
        out.append(allocator, item.path) catch return;
    }
}

/// The documents and folders selected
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
    const n = c.g_list_model_get_n_items(cast(*c.GListModel, self.selection));
    var i: c.guint = 0;
    while (i < n) : (i += 1) {
        const p = self.pathAt(i) orelse continue;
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
    const pos = self.firstSelected() orelse return null;
    if (self.folderAtPos(pos) != null) return null;
    return self.rowAt(self.pathAt(pos) orelse return null);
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
    dialogs.showFolderDialog(cast(*c.GtkWindow, self.owner.window().window), tr("Choose a Folder of Documents"), Listing, self, onFolderChosen);
}

fn onFolderChosen(_: *Listing, path: [:0]const u8) void {
    settings.setLibraryFolders(&.{path});
}
