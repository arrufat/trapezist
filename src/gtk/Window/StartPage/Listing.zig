//! Virtualized cover grid and detail column view for recent documents and library collections.
const Listing = @This();

const std = @import("std");
const c = @import("c");

const StartPage = @import("../StartPage.zig");
const Cover = @import("Cover.zig");
const Folders = @import("Folders.zig");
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

pub const Folder = Folders.Folder;

const recount_delay_ms = 250;

/// Backing data source for a start-page listing.
pub const Source = enum {
    collection,
    recents,
};

/// Merged view-model row for a document across `collection` and `recents`.
pub const Row = struct {
    path: [:0]const u8,
    title: [:0]const u8,
    author: ?[:0]const u8 = null,
    subject: ?[:0]const u8 = null,
    keywords: ?[:0]const u8 = null,
    year: ?u16 = null,
    format: ?[:0]const u8 = null,
    pages: u32 = 0,
    modified: i64 = 0,
    size: u64 = 0,
    opened: i64 = 0,
    annotations: ?u32 = null,
    progress: ?recents.Entry.Progress = null,
    reading_on: bool = false,
    locked: bool = false,
    pdf: bool,

    pub fn inProgress(row: Row) bool {
        const p = row.progress orelse return false;
        return p.page > 1 and p.page < row.pages;
    }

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
owner: *StartPage = undefined,
/// GtkOverlay wrapper so resizing popovers are re-presented cleanly.
root: *c.GtkWidget,
stack: *c.GtkStack,
layouts: *c.GtkStack,
banner: *c.AdwBanner,
empty: *c.AdwStatusPage,
reset_btn: *c.GtkWidget,
search_content_btn: *c.GtkWidget,
folders: Folders,
store: *c.GtkStringList,
filter: *c.GtkCustomFilter,
filtered: *c.GtkFilterListModel,
sorter: *c.GtkCustomSorter,
sorted: *c.GtkSortListModel,
visible: *c.GListModel,
selection: *c.GtkMultiSelection,
grid: *c.GtkGridView,
columns: *c.GtkColumnView,
column_list: [std.enums.values(Column).len]?*c.GtkColumnViewColumn = @splat(null),
bound: std.ArrayList(*c.GtkListItem) = .empty,
stamps: std.StringHashMapUnmanaged(ui.FileStamp) = .empty,
recount_source: c_uint = 0,
syncing_sort: bool = false,
columns_built: bool = false,
pending: Pending = .none,
connected: bool = false,

/// Build a start-page listing widget backed by `source`.
pub fn create(source: Source) Listing {
    const store = c.gtk_string_list_new(null).?;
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
    const grid_scrolled = cast(*c.GtkWidget, ui.scrolledFor(cast(*c.GtkWidget, grid), .{ .hpolicy = c.GTK_POLICY_AUTOMATIC, .vexpand = true }));

    const columns = cast(*c.GtkColumnView, c.gtk_column_view_new(null));
    c.gtk_column_view_set_enable_rubberband(columns, 1);
    c.gtk_widget_add_css_class(cast(*c.GtkWidget, columns), "data-table");
    const list_scrolled = cast(*c.GtkWidget, ui.scrolledFor(cast(*c.GtkWidget, columns), .{ .hpolicy = c.GTK_POLICY_AUTOMATIC, .vexpand = true }));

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
    const folders = Folders.create(folder_store);
    const items_box = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 0);
    c.gtk_box_append(cast(*c.GtkBox, items_box), cast(*c.GtkWidget, banner));
    c.gtk_box_append(cast(*c.GtkBox, items_box), cast(*c.GtkWidget, folders.path_bar));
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
        .folders = folders,
        .store = store,
        .filter = filter,
        .filtered = filtered,
        .sorter = sorter,
        .sorted = sorted,
        .visible = flat,
        .selection = selection,
        .grid = grid,
        .columns = columns,
    };
}

/// Attach signals, gestures, and collection observers once `self` is pinned inside `owner`.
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
        ui.onKey(view, false, &onKey, self);
        const click = c.gtk_gesture_click_new().?;
        c.gtk_gesture_single_set_button(cast(*c.GtkGestureSingle, click), c.GDK_BUTTON_MIDDLE);
        c.gtk_event_controller_set_propagation_phase(cast(*c.GtkEventController, click), c.GTK_PHASE_CAPTURE);
        ui.connect(click, "pressed", &onOpenInTabClick, self);
        c.gtk_widget_add_controller(view, cast(*c.GtkEventController, click));
    }
    // Capture phase + discrete so each Ctrl+wheel notch steps one cover/list zoom level.
    for ([_]?*c.GtkWidget{ c.gtk_widget_get_parent(cast(*c.GtkWidget, self.grid)), c.gtk_widget_get_parent(cast(*c.GtkWidget, self.columns)) }) |scrolled| {
        const sw = scrolled orelse continue;
        const scroll = c.gtk_event_controller_scroll_new(c.GTK_EVENT_CONTROLLER_SCROLL_VERTICAL | c.GTK_EVENT_CONTROLLER_SCROLL_DISCRETE).?;
        c.gtk_event_controller_set_propagation_phase(scroll, c.GTK_PHASE_CAPTURE);
        ui.connect(scroll, "scroll", &onCtrlScroll, self);
        c.gtk_widget_add_controller(sw, scroll);
    }
    self.folders.connect(self.root);

    if (self.source == .collection) collection.subscribe(.{ .on_event = &onEvent, .data = self });
    self.connected = true;
    if (self.source == .collection and collection.isLoaded()) self.reload();
    self.applyLayout();
}

fn ensureColumns(self: *Listing) void {
    if (self.columns_built) return;
    self.columns_built = true;
    inline for (comptime std.enums.values(Column), 0..) |col, i| {
        if (col != .opened or self.source == .recents) {
            const factory = c.gtk_signal_list_item_factory_new().?;
            ui.connect(factory, "setup", if (col == .title) &onTitleCellSetup else &onCellSetup, self);
            ui.connect(factory, "bind", &Cell(col).bind, self);
            ui.connect(factory, "unbind", &onUnbind, self);
            const column = c.gtk_column_view_column_new(tr(col.heading()), factory).?;
            c.gtk_column_view_column_set_resizable(column, 1);
            c.gtk_column_view_column_set_expand(column, @intFromBool(col == .title or col == .author or col == .folder));
            if (col.sort(.ascending) != null) {
                const sorter = c.gtk_custom_sorter_new(null, null, null);
                c.gtk_column_view_column_set_sorter(column, cast(*c.GtkSorter, sorter));
                c.g_object_unref(sorter);
            }
            c.gtk_column_view_append_column(self.columns, column);
            self.column_list[i] = column;
            c.g_object_unref(column);
        }
    }
    ui.connect(c.gtk_column_view_get_sorter(self.columns), "changed", &onColumnSort, self);
}

pub fn syncViewModel(self: *Listing) void {
    const active = self.owner.shownListing() == self;
    const is_list = self.layout() == .list;
    if (active and is_list) self.ensureColumns();
    const model = cast(*c.GtkSelectionModel, self.selection);
    const grid_model: ?*c.GtkSelectionModel = if (active and !is_list) model else null;
    const cols_model: ?*c.GtkSelectionModel = if (active and is_list) model else null;
    if (c.gtk_grid_view_get_model(self.grid) != grid_model) c.gtk_grid_view_set_model(self.grid, grid_model);
    if (c.gtk_column_view_get_model(self.columns) != cols_model) c.gtk_column_view_set_model(self.columns, cols_model);
}

/// Release transient cover turn/page buffers on realized cards (when the start page hides).
pub fn releaseTransients(self: *Listing) void {
    for (self.bound.items) |list_item| {
        if (!isCard(list_item)) continue;
        const card = c.gtk_list_item_get_child(list_item) orelse continue;
        if (coverOfCard(card)) |cover| cover.releaseTransient();
    }
}

/// Release owned stores, stamps, folders, and signal subscriptions.
pub fn deinit(self: *Listing) void {
    const a = self.owner.window().allocator;
    if (self.connected and self.source == .collection) collection.unsubscribe(self);
    ui.removeSource(&self.recount_source);
    self.bound.deinit(a);
    self.freeStamps();
    c.g_object_unref(self.filter);
    c.g_object_unref(self.sorter);
    c.g_object_unref(self.selection);
    c.g_object_unref(self.visible);
    self.folders.deinit(a);
}

fn freeStamps(self: *Listing) void {
    const a = self.owner.window().allocator;
    var keys = self.stamps.keyIterator();
    while (keys.next()) |k| a.free(k.*);
    self.stamps.clearAndFree(a);
}

const Pending = enum { none, rebind, refilter, resort, reload };

/// Notify the listing that it is now visible, flushing any deferred collection updates.
pub fn shown(self: *Listing) void {
    if (self.source == .collection) collection.ensureScanned();
    const pending = self.pending;
    self.pending = .none;
    if (pending == .reload) {
        // Splicing sorts and binds everything anew
        self.replaceAll(self.store, collection.all()) catch {};
        self.relist(false);
        return self.syncState();
    }
    self.syncState();
    if (@backingInt(pending) >= @backingInt(Pending.refilter)) self.relist(pending == .resort);
    if (pending != .none) self.rebindAll();
}

fn waitFor(self: *Listing, work: Pending) bool {
    if (self.source != .collection or self.owner.view == .collection) return false;
    if (@backingInt(work) > @backingInt(self.pending)) self.pending = work;
    return true;
}

/// True when this listing supports hierarchical folder browsing (Collection view).
pub fn browsing(self: *const Listing) bool {
    return self.source == .collection;
}

/// True when active search or filter flattens subfolder hierarchy into matching documents.
pub fn flattened(self: *const Listing) bool {
    return self.owner.nameQuery().len > 0 or self.owner.filter != .all;
}

/// Sole selected folder item, or null if selection is empty, multiple, or a document.
pub fn selectedFolder(self: *Listing) ?*const Folder {
    if (self.folders.items.items.len == 0) return null;
    const bitset = c.gtk_selection_model_get_selection(cast(*c.GtkSelectionModel, self.selection)) orelse return null;
    defer c.gtk_bitset_unref(bitset);
    if (c.gtk_bitset_get_size(bitset) != 1) return null;
    return self.folders.atPos(c.gtk_bitset_get_minimum(bitset));
}

/// Navigate into folder `path`, or to the top-level library roots when null.
pub fn goTo(self: *Listing, path: ?[]const u8) void {
    self.folders.goTo(path);
}

/// Navigate to the parent directory of the current folder.
pub fn goUp(self: *Listing) void {
    self.folders.goUp();
}

/// Navigate backward or forward in folder browsing history.
pub fn goBack(self: *Listing, forward: bool) void {
    self.folders.goBack(forward);
}

/// Scroll the active grid or column view back to the first item.
pub fn scrollToTop(self: *Listing) void {
    if (c.g_list_model_get_n_items(self.visible) == 0) return;
    switch (self.layout()) {
        .covers => c.gtk_grid_view_scroll_to(self.grid, 0, c.GTK_LIST_SCROLL_NONE, null),
        .list => c.gtk_column_view_scroll_to(self.columns, 0, null, c.GTK_LIST_SCROLL_NONE, null),
    }
}

/// Whether `store` lists `items` (either `[:0]const u8` or structs with `.path`) already
pub fn samePaths(store: *c.GtkStringList, items: anytype) bool {
    const model = cast(*c.GListModel, store);
    if (c.g_list_model_get_n_items(model) != items.len) return false;
    for (items, 0..) |item, i| {
        const s = c.gtk_string_list_get_string(store, @intCast(i)) orelse return false;
        if (!std.mem.eql(u8, std.mem.span(s), itemPath(item))) return false;
    }
    return true;
}

/// Replace the recent-document path store and stamps, preserving selection where possible.
pub fn setPaths(self: *Listing, paths: []const [:0]const u8, file_stamps: []const ui.FileStamp) void {
    std.debug.assert(self.source == .recents);
    const w = self.owner.window();
    const a = w.allocator;
    self.freeStamps();
    for (paths, file_stamps) |p, s| {
        const key = a.dupe(u8, p) catch continue;
        self.stamps.put(a, key, s) catch a.free(key);
    }
    if (samePaths(self.store, paths)) {
        self.rebindAll();
        c.gtk_sorter_changed(cast(*c.GtkSorter, self.sorter), c.GTK_SORTER_CHANGE_DIFFERENT);
        self.syncState();
        return;
    }
    var was = self.selectedPaths(a, false);
    defer was.deinit(a);
    const first = self.firstSelected();
    for (was.items) |*p| p.* = a.dupeSentinel(u8, p.*, 0) catch "";
    defer for (was.items) |p| if (p.len > 0) a.free(p);
    self.replaceAll(self.store, paths) catch return;
    self.rebindAll();
    self.syncState();
    self.reselect(was.items, first);
}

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

fn ensureSelected(self: *Listing) void {
    if (self.firstSelected() != null) return;
    if (c.g_list_model_get_n_items(cast(*c.GListModel, self.selection)) == 0) return;
    _ = c.gtk_selection_model_select_item(cast(*c.GtkSelectionModel, self.selection), 0, 1);
}

fn pathAt(self: *Listing, pos: c.guint) ?[:0]const u8 {
    const obj = c.g_list_model_get_item(cast(*c.GListModel, self.selection), pos) orelse return null;
    defer c.g_object_unref(obj);
    return pathOf(obj);
}

fn pathOf(obj: ?*anyopaque) ?[:0]const u8 {
    return std.mem.span(c.gtk_string_object_get_string(cast(*c.GtkStringObject, obj orelse return null)) orelse return null);
}

fn firstSelected(self: *Listing) ?c.guint {
    const bitset = c.gtk_selection_model_get_selection(cast(*c.GtkSelectionModel, self.selection)) orelse return null;
    defer c.gtk_bitset_unref(bitset);
    if (c.gtk_bitset_is_empty(bitset) != 0) return null;
    return c.gtk_bitset_get_minimum(bitset);
}

fn reload(self: *Listing) void {
    self.replaceAll(self.store, collection.all()) catch return;
    self.syncState();
}

/// Replace all entries of `store` with `items` (either `[:0]const u8` or structs with `.path`).
pub fn replaceAll(self: *Listing, store: *c.GtkStringList, items: anytype) error{OutOfMemory}!void {
    try self.splice(store, 0, c.g_list_model_get_n_items(cast(*c.GListModel, store)), items);
}

fn itemPath(item: anytype) [:0]const u8 {
    return if (@TypeOf(item) == [:0]const u8) item else item.path;
}

fn splice(self: *Listing, store: *c.GtkStringList, pos: c.guint, removed: c.guint, items: anytype) error{OutOfMemory}!void {
    const a = self.owner.window().allocator;
    const strv = try a.alloc(?[*:0]const u8, items.len + 1);
    defer a.free(strv);
    for (items, 0..) |item, i| strv[i] = itemPath(item).ptr;
    strv[items.len] = null;
    c.gtk_string_list_splice(store, pos, removed, @ptrCast(strv.ptr));
}

fn onEvent(data: ?*anyopaque, event: collection.Event) void {
    const self: *Listing = cast(*Listing, data orelse return);
    switch (event) {
        .splice => |s| {
            if (self.waitFor(.reload)) return;
            self.splice(self.store, s.pos, s.removed, collection.all()[s.pos..][0..s.added]) catch
                self.replaceAll(self.store, collection.all()) catch return;
            ui.removeSource(&self.recount_source);
            self.folders.rebuild();
            self.syncState();
            self.ensureSelected();
        },
        .changed => |pos| {
            if (self.waitFor(.resort)) return;
            const path = collection.all()[pos].path;
            c.g_list_model_items_changed(cast(*c.GListModel, self.store), pos, 1, 1);
            self.rebind(path);
            self.syncMatches();
            self.recountSoon();
            if (self.owner.shownListing() == self) if (self.selectedRow()) |sel| if (std.mem.eql(u8, sel.path, path)) self.owner.showSelected();
        },
        .progress => {
            if (self.owner.view != .collection) return;
            self.syncState();
        },
    }
}

fn rowOf(self: *const Listing, obj: ?*anyopaque) ?Row {
    return self.rowAt(pathOf(obj) orelse return null);
}

/// Resolve display metadata for `path` from collection and recents.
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

fn syncState(self: *Listing) void {
    const has_items = c.g_list_model_get_n_items(cast(*c.GListModel, self.store)) > 0;
    const busy = self.source == .collection and collection.indexing();
    c.gtk_stack_set_visible_child_name(self.stack, if (has_items or busy or self.source == .recents) "items" else "empty");
    if (self.source == .collection and !has_items and !busy) {
        var buf: [1024]u8 = undefined;
        const roots = collection.libraryRoots();
        const first: []const u8 = if (roots.len > 0) roots[0] else "";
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
    const pending = self.source == .recents and self.owner.searchingText() and self.owner.full_text.running();
    self.syncViewModel();
    const name: [*:0]const u8 = if (n == 0 and listed and !pending) "no-matches" else switch (self.layout()) {
        .covers => "covers",
        .list => "list",
    };
    c.gtk_stack_set_visible_child_name(self.layouts, name);
}

/// Active layout mode (forced to `.covers` during full-text search on Recents).
pub fn layout(self: *const Listing) settings.StartLayout {
    if (self.source == .recents and self.owner.searchingText()) return .covers;
    return settings.current.start_layout;
}

/// Synchronize view stack and column sort indicator with the current layout setting.
pub fn applyLayout(self: *Listing) void {
    self.syncMatches();
    self.syncColumnSort();
}

/// Resize all realized cover cards and list title thumbnails to the current size preference.
pub fn applyCoverSize(self: *Listing) void {
    const size = settings.coverSize();
    for (self.bound.items) |list_item| {
        if (columnOf(list_item)) |col| {
            if (col != .title) continue;
            const child = cast(*c.GObject, c.gtk_list_item_get_child(list_item) orelse continue);
            const is_folder = self.folderOfItem(list_item) != null;
            const path = if (is_folder) null else pathOf(c.gtk_list_item_get_item(list_item));
            self.bindTitleVisual(child, is_folder, path, false);
            continue;
        }
        const card = c.gtk_list_item_get_child(list_item) orelse continue;
        resizeCard(card, size);
    }
}

fn resizeCard(card: *c.GtkWidget, size: @TypeOf(settings.cover_sizes[0])) void {
    sizeCard(card, size);
    const card_obj = cast(*c.GObject, card);
    const bar = cast(*c.GtkWidget, c.g_object_get_data(card_obj, PROGRESS_KEY) orelse return);
    if (coverOfCard(card)) |cover| {
        c.gtk_widget_set_size_request(bar, cover.resize(size.w, size.h), -1);
        return;
    }
    const cover_box = cast(*c.GtkOverlay, c.g_object_get_data(card_obj, COVER_BOX_KEY) orelse return);
    const child = c.gtk_overlay_get_child(cover_box) orelse return;
    if (!Folders.resize(child, size.w, size.h)) {
        c.gtk_widget_set_size_request(child, size.w, size.h);
    }
    c.gtk_widget_set_size_request(bar, size.w, -1);
}

/// Bound `Cover` controller for `path` in covers layout, if currently realized.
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

/// Re-evaluate filter predicates and folder summaries without re-sorting.
pub fn refilter(self: *Listing) void {
    self.relist(false);
}

/// Re-evaluate filter predicates, folder summaries, and sort order.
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
        self.folders.validateCurrent();
        self.folders.rebuild();
        self.folders.syncPathBar();
    }
    c.gtk_filter_changed(cast(*c.GtkFilter, self.filter), c.GTK_FILTER_CHANGE_DIFFERENT);
    if (sort) c.gtk_sorter_changed(cast(*c.GtkSorter, self.sorter), c.GTK_SORTER_CHANGE_DIFFERENT);
    self.syncMatches();
    self.syncColumnSort();
    self.ensureSelected();
    if (self.owner.shownListing() == self) self.owner.showSelected();
}

fn recountSoon(self: *Listing) void {
    if (self.recount_source != 0) return;
    self.recount_source = c.g_timeout_add(recount_delay_ms, &onRecountTimeout, self);
}

fn onRecountTimeout(data: ?*anyopaque) callconv(.c) c.gboolean {
    const self: *Listing = cast(*Listing, data orelse return 0);
    self.recount_source = 0;
    if (self.waitFor(.refilter)) return 0;
    self.folders.rebuild();
    self.syncMatches();
    self.ensureSelected();
    return 0;
}

fn matchItem(obj: ?*anyopaque, data: ?*anyopaque) callconv(.c) c.gboolean {
    const self: *Listing = cast(*Listing, data orelse return 1);
    const row = self.rowOf(obj) orelse return 0;
    if (!row.passes(self.owner.filter)) return 0;
    const sp = self.owner;
    if (self.source == .recents) if (sp.textMatches(row.path)) |n| if (n == 0) return 0;
    const query = sp.nameQuery();
    if (self.browsing()) {
        const flat_now = self.flattened();
        const in = if (self.folders.here()) |h|
            (if (flat_now) collection.under(row.path, h) else std.mem.eql(u8, std.Io.Dir.path.dirname(row.path) orelse "", h))
        else
            flat_now;
        if (!in) return 0;
    }
    if (query.len == 0) return 1;
    return @intFromBool(matchesQuery(row, query));
}

fn matchesQuery(row: Row, query: []const u8) bool {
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

fn orderBy(sort: StartPage.Sort, a: Row, b: Row) std.math.Order {
    const order: std.math.Order = switch (sort) {
        .recent => if (a.opened != b.opened) std.math.order(b.opened, a.opened) else std.math.order(b.modified, a.modified),
        .name => std.ascii.orderIgnoreCase(a.title, b.title),
        .name_desc => std.ascii.orderIgnoreCase(b.title, a.title),
        .author => orderOptional(a.author, b.author),
        .year => std.math.order(b.year orelse 0, a.year orelse 0),
        .modified => std.math.order(b.modified, a.modified),
        .modified_oldest => std.math.order(a.modified, b.modified),
        .size => std.math.order(b.size, a.size),
    };
    return if (order != .eq) order else std.ascii.orderIgnoreCase(a.path, b.path);
}

fn orderOptional(a: ?[:0]const u8, b: ?[:0]const u8) std.math.Order {
    if (a == null and b == null) return .eq;
    if (a == null) return .gt;
    if (b == null) return .lt;
    return std.ascii.orderIgnoreCase(a.?, b.?);
}

fn toInt(order: std.math.Order) c_int {
    return switch (order) {
        .lt => -1,
        .eq => 0,
        .gt => 1,
    };
}

const COVER_KEY = "tpz-cover";
const COVER_BOX_KEY = "tpz-cover-box";
const COVER_STAMP_KEY = "tpz-cover-stamp";
const PROGRESS_KEY = "tpz-progress";
const TITLE_KEY = "tpz-title";
const AUTHOR_KEY = "tpz-author";
const CAPTION_KEY = "tpz-caption";

pub fn coverOfCard(card: *c.GtkWidget) ?*Cover {
    return cast(*Cover, c.g_object_get_data(cast(*c.GObject, card), COVER_KEY) orelse return null);
}

fn isCard(list_item: *c.GtkListItem) bool {
    return c.g_object_get_data(cast(*c.GObject, list_item), COLUMN_KEY) == null;
}

fn onCardSetup(_: *c.GtkSignalListItemFactory, obj: *c.GObject, _: ?*anyopaque) callconv(.c) void {
    const list_item = cast(*c.GtkListItem, obj);
    const card = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 6);
    c.gtk_widget_add_css_class(card, "tpz-recent");

    const cover_box = c.gtk_overlay_new();
    c.gtk_box_append(cast(*c.GtkBox, card), cover_box);
    const motion = c.gtk_event_controller_motion_new().?;
    ui.connect(motion, "enter", &onCardMotion, null);
    ui.connect(motion, "motion", &onCardMotion, null);
    ui.connect(motion, "leave", &onCardLeave, null);
    c.gtk_widget_add_controller(card, motion);

    const bar = c.gtk_progress_bar_new();
    c.gtk_widget_set_halign(bar, c.GTK_ALIGN_CENTER);
    c.gtk_widget_set_can_target(bar, 0);
    c.gtk_box_append(cast(*c.GtkBox, card), bar);

    const title = c.gtk_label_new("");
    const title_label = cast(*c.GtkLabel, title);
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

fn bindCard(self: *Listing, list_item: *c.GtkListItem, with_cover: bool) void {
    const io = self.owner.window().io;
    const card = cast(*c.GObject, c.gtk_list_item_get_child(list_item) orelse return);
    const bar = cast(*c.GtkWidget, c.g_object_get_data(card, PROGRESS_KEY));
    if (self.folderOfItem(list_item)) |f| return bindFolder(io, card, bar, f);
    const row = self.rowOf(c.gtk_list_item_get_item(list_item)) orelse return;
    const size = settings.coverSize();
    const cover_info = if (with_cover) coverStamp(io, row) else null;
    const stamp = if (cover_info) |ci| ci.stamp else null;
    if (with_cover and c.g_object_get_data(card, COVER_STAMP_KEY) != stamp) {
        c.g_object_set_data(card, COVER_STAMP_KEY, stamp);
        const cover_box = cast(*c.GtkOverlay, c.g_object_get_data(card, COVER_BOX_KEY));
        const preloaded = self.owner.takePreloadedCover(row.path);
        const made = Cover.forDocument(self.owner.window().allocator, row.path, cover_info.?.has_page, row.locked, preloaded, size.w, size.h);
        c.gtk_widget_set_valign(made.widget, c.GTK_ALIGN_END);
        c.gtk_overlay_set_child(cover_box, made.widget);
        c.g_object_set_data(card, COVER_KEY, made.cover);
        c.gtk_widget_set_size_request(bar, made.width, -1);
    } else if (with_cover) {
        resizeCard(cast(*c.GtkWidget, card), size);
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

fn coverStamp(io: std.Io, row: Row) struct { stamp: ?*anyopaque, has_page: bool } {
    var hash: std.hash.Wyhash = .init(0);
    hash.update(row.path);
    hash.update(std.mem.asBytes(&[_]bool{ row.reading_on, row.locked }));
    hash.update(std.mem.asBytes(&covers.version(io, row.path, .cover)));
    const page_ver: i64 = if (row.reading_on) covers.version(io, row.path, .page) else 0;
    if (row.reading_on) hash.update(std.mem.asBytes(&page_ver));
    return .{ .stamp = Folders.stampOf(&hash), .has_page = page_ver != 0 };
}

fn bindFolder(io: std.Io, card: *c.GObject, bar: *c.GtkWidget, f: *const Folder) void {
    const size = settings.coverSize();
    const s = Folders.stamp(io, f);
    if (c.g_object_get_data(card, COVER_STAMP_KEY) != s) {
        c.g_object_set_data(card, COVER_STAMP_KEY, s);
        const cover_box = cast(*c.GtkOverlay, c.g_object_get_data(card, COVER_BOX_KEY));
        c.gtk_overlay_set_child(cover_box, Folders.picture(f, size.w, size.h));
    } else {
        resizeCard(cast(*c.GtkWidget, card), size);
    }
    c.g_object_set_data(card, COVER_KEY, null);
    c.gtk_widget_set_opacity(bar, 0);
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const name: [:0]const u8 = ui.copyZ(&buf, std.Io.Dir.path.basename(f.path)) orelse "";
    c.gtk_label_set_text(cast(*c.GtkLabel, c.g_object_get_data(card, TITLE_KEY)), name.ptr);
    var count_buf: [64]u8 = undefined;
    const count = i18n.print(&count_buf, i18n.trn("%d document", "%d documents", f.count), .{@as(c_int, @intCast(f.count))});
    setCaption(cast(*c.GtkLabel, c.g_object_get_data(card, AUTHOR_KEY)), count);
    setCaption(cast(*c.GtkLabel, c.g_object_get_data(card, CAPTION_KEY)), "");
}

fn folderOfItem(self: *const Listing, list_item: *c.GtkListItem) ?*const Folder {
    return self.folders.atPos(c.gtk_list_item_get_position(list_item));
}

fn setCaption(label: *c.GtkLabel, text: [:0]const u8) void {
    c.gtk_label_set_text(label, text.ptr);
    c.gtk_widget_set_visible(cast(*c.GtkWidget, label), @intFromBool(text.len > 0));
}

fn onUnbind(_: *c.GtkSignalListItemFactory, obj: *c.GObject, data: ?*anyopaque) callconv(.c) void {
    const self: *Listing = cast(*Listing, data orelse return);
    const list_item = cast(*c.GtkListItem, obj);
    if (c.gtk_list_item_get_child(list_item)) |child| {
        const obj_data = cast(*c.GObject, child);
        if (c.g_object_get_data(obj_data, THUMB_KEY)) |t| {
            c.gtk_picture_set_paintable(cast(*c.GtkPicture, t), null);
        }
        if (c.g_object_get_data(obj_data, COVER_BOX_KEY)) |cb| {
            c.gtk_overlay_set_child(cast(*c.GtkOverlay, cb), null);
        }
        c.g_object_set_data(obj_data, COVER_KEY, null);
        c.g_object_set_data(obj_data, COVER_STAMP_KEY, null);
    }
    for (self.bound.items, 0..) |b, i| if (b == list_item) {
        _ = self.bound.swapRemove(i);
        break;
    };
}

fn rebind(self: *Listing, path: []const u8) void {
    for (self.bound.items) |list_item| {
        const item_path = pathOf(c.gtk_list_item_get_item(list_item)) orelse continue;
        if (std.mem.eql(u8, item_path, path)) self.bindAgain(list_item);
    }
}

/// Rebind every realized card or list row with current metadata and covers.
pub fn rebindAll(self: *Listing) void {
    if (self.waitFor(.rebind)) return;
    for (self.bound.items) |list_item| self.bindAgain(list_item);
}

/// Rebind the realized folders, whose counts and samples may have changed
pub fn rebindFolders(self: *Listing) void {
    for (self.bound.items) |list_item| {
        if (self.folderOfItem(list_item) != null) self.bindAgain(list_item);
    }
}

/// Refresh only text captions on realized cards (e.g. search-match snippets).
pub fn recaption(self: *Listing) void {
    for (self.bound.items) |list_item| {
        if (isCard(list_item)) self.bindCard(list_item, false);
    }
}

fn columnOf(list_item: *c.GtkListItem) ?Column {
    const k = c.g_object_get_data(cast(*c.GObject, list_item), COLUMN_KEY) orelse return null;
    return @fromBackingInt(@intCast(@intFromPtr(k) - 1));
}

fn bindAgain(self: *Listing, list_item: *c.GtkListItem) void {
    if (columnOf(list_item)) |col| {
        self.bindCellAs(list_item, col);
    } else self.bindCard(list_item, true);
}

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
const LABEL_KEY = "tpz-label";
const SLOT_KEY = "tpz-slot";
const ICON_KEY = "tpz-icon";
const THUMB_KEY = "tpz-thumb";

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

fn onTitleCellSetup(_: *c.GtkSignalListItemFactory, obj: *c.GObject, _: ?*anyopaque) callconv(.c) void {
    const box = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 10);
    c.gtk_widget_set_hexpand(box, 1);
    // GtkStack keeps the slot strictly `size x size` without propagating hexpand from children.
    const slot = c.gtk_stack_new().?;
    const slot_stack = cast(*c.GtkStack, slot);
    c.gtk_stack_set_hhomogeneous(slot_stack, 0);
    c.gtk_stack_set_vhomogeneous(slot_stack, 0);
    c.gtk_widget_set_halign(slot, c.GTK_ALIGN_START);
    c.gtk_widget_set_valign(slot, c.GTK_ALIGN_CENTER);
    c.gtk_widget_set_hexpand(slot, 0);
    const icon = c.gtk_image_new();
    c.gtk_widget_set_halign(icon, c.GTK_ALIGN_CENTER);
    c.gtk_widget_set_valign(icon, c.GTK_ALIGN_CENTER);
    const thumb = c.gtk_picture_new();
    c.gtk_picture_set_content_fit(cast(*c.GtkPicture, thumb), c.GTK_CONTENT_FIT_CONTAIN);
    c.gtk_picture_set_can_shrink(cast(*c.GtkPicture, thumb), 1);
    c.gtk_widget_add_css_class(thumb, "tpz-folder-cover");
    c.gtk_widget_set_halign(thumb, c.GTK_ALIGN_CENTER);
    c.gtk_widget_set_valign(thumb, c.GTK_ALIGN_CENTER);
    _ = c.gtk_stack_add_named(slot_stack, icon, "icon");
    _ = c.gtk_stack_add_named(slot_stack, thumb, "thumb");
    c.gtk_box_append(cast(*c.GtkBox, box), slot);
    const label = cellLabel();
    c.gtk_box_append(cast(*c.GtkBox, box), label);
    const box_obj = cast(*c.GObject, box);
    c.g_object_set_data(box_obj, LABEL_KEY, label);
    c.g_object_set_data(box_obj, SLOT_KEY, slot);
    c.g_object_set_data(box_obj, ICON_KEY, icon);
    c.g_object_set_data(box_obj, THUMB_KEY, thumb);
    c.gtk_list_item_set_child(cast(*c.GtkListItem, obj), box);
}

fn thumbStamp(io: std.Io, path: []const u8) ?*anyopaque {
    var hash: std.hash.Wyhash = .init(0);
    hash.update(path);
    hash.update(std.mem.asBytes(&covers.version(io, path, .cover)));
    return Folders.stampOf(&hash);
}

fn bindTitleVisual(self: *Listing, child: *c.GObject, is_folder: bool, path: ?[:0]const u8, reload_thumb: bool) void {
    const slot = cast(*c.GtkWidget, c.g_object_get_data(child, SLOT_KEY) orelse return);
    const slot_stack = cast(*c.GtkStack, slot);
    const icon = cast(*c.GtkWidget, c.g_object_get_data(child, ICON_KEY) orelse return);
    const thumb = cast(*c.GtkWidget, c.g_object_get_data(child, THUMB_KEY) orelse return);
    const thumb_pic = cast(*c.GtkPicture, thumb);
    const size = settings.listSize();
    c.gtk_box_set_spacing(cast(*c.GtkBox, child), if (size == 16) 6 else 10);
    c.gtk_widget_set_size_request(slot, size, size);

    if (is_folder or size == 16) {
        if (is_folder) c.gtk_picture_set_paintable(thumb_pic, null);
        if (is_folder or reload_thumb) c.g_object_set_data(child, COVER_STAMP_KEY, null);
        c.gtk_image_set_from_icon_name(cast(*c.GtkImage, icon), if (is_folder) "folder-symbolic" else "x-office-document-symbolic");
        c.gtk_image_set_pixel_size(cast(*c.GtkImage, icon), if (size == 16) 16 else @min(size, 48));
        if (is_folder) c.gtk_widget_add_css_class(icon, "accent") else c.gtk_widget_remove_css_class(icon, "accent");
        c.gtk_stack_set_visible_child_name(slot_stack, "icon");
        return;
    }

    var tex: ?*c.GdkTexture = null;
    const loaded_stamp = c.g_object_get_data(child, COVER_STAMP_KEY);
    const stamp = if (loaded_stamp != null and !reload_thumb)
        loaded_stamp
    else if (path) |p| thumbStamp(self.owner.window().io, p) else null;
    if (stamp == null or stamp != loaded_stamp) {
        c.g_object_set_data(child, COVER_STAMP_KEY, stamp);
        if (path) |p| {
            if (covers.load(p, .cover)) |loaded| {
                tex = loaded;
                c.gtk_picture_set_paintable(thumb_pic, cast(*c.GdkPaintable, loaded));
                c.g_object_unref(loaded);
            } else c.gtk_picture_set_paintable(thumb_pic, null);
        } else c.gtk_picture_set_paintable(thumb_pic, null);
    } else if (c.gtk_picture_get_paintable(thumb_pic)) |paintable| {
        tex = cast(*c.GdkTexture, paintable);
    }

    if (tex) |t| if (c.gdk_texture_get_width(t) > 0 and c.gdk_texture_get_height(t) > 0) {
        const fitted = Cover.fit(t, @floatFromInt(size), @floatFromInt(size)).size;
        const w: c_int = @max(1, @as(c_int, @intFromFloat(@round(fitted.width))));
        const h: c_int = @max(1, @as(c_int, @intFromFloat(@round(fitted.height))));
        c.gtk_widget_set_size_request(thumb, w, h);
        c.gtk_stack_set_visible_child_name(slot_stack, "thumb");
        return;
    };
    c.gtk_image_set_from_icon_name(cast(*c.GtkImage, icon), "x-office-document-symbolic");
    c.gtk_image_set_pixel_size(cast(*c.GtkImage, icon), @min(size, 40));
    c.gtk_widget_remove_css_class(icon, "accent");
    c.gtk_stack_set_visible_child_name(slot_stack, "icon");
}

fn onCtrlScroll(ctrl: *c.GtkEventControllerScroll, _: f64, dy: f64, data: ?*anyopaque) callconv(.c) c.gboolean {
    const self: *Listing = cast(*Listing, data orelse return 0);
    const state = c.gtk_event_controller_get_current_event_state(cast(*c.GtkEventController, ctrl));
    if ((state & c.GDK_CONTROL_MASK) == 0 or dy == 0.0) return 0;
    self.owner.zoomCovers(if (dy < 0.0) .in else .out);
    return 1;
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
    if (folder) |f| {
        if (column == .title) self.bindTitleVisual(child, true, null, false);
        const text: [:0]const u8 = switch (column) {
            .title => ui.copyZ(&buf, std.Io.Dir.path.basename(f.path)) orelse "",
            .format => std.mem.span(tr("Folder")),
            .size => i18n.print(&buf, i18n.trn("%d document", "%d documents", f.count), .{@as(c_int, @intCast(f.count))}),
            else => "",
        };
        c.gtk_label_set_text(label, text.ptr);
        return;
    }
    const row = self.rowOf(c.gtk_list_item_get_item(list_item)) orelse return;
    if (column == .title) self.bindTitleVisual(child, false, row.path, true);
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
    if (column == .folder) {
        const tip: [:0]const u8 = ui.copyZ(&buf, std.Io.Dir.path.dirname(row.path) orelse "") orelse "";
        c.gtk_widget_set_tooltip_text(cast(*c.GtkWidget, label), tip.ptr);
    }
}

fn sizeText(size: u64, buf: []u8) [:0]const u8 {
    const text = c.g_format_size(size) orelse return "";
    defer c.g_free(text);
    return ui.copyZ(buf, std.mem.span(text)) orelse "";
}

fn whenText(seconds: i64, buf: []u8) [:0]const u8 {
    // Translators: a file's date in the start page's list, as strftime writes it
    return ui.formatDateAs(seconds, tr("%-d %b %Y"), buf) orelse "";
}

fn folderName(path: []const u8, buf: []u8) [:0]const u8 {
    const dir = std.Io.Dir.path.dirname(path) orelse return "";
    if (collection.rootOf(dir)) |root| {
        const rest = std.mem.trimStart(u8, dir[root.len..], "/\\");
        const name = if (rest.len > 0) rest else std.Io.Dir.path.basename(root);
        return ui.copyZ(buf, name) orelse "";
    }
    return dialogs.folderForDisplay(buf, path) orelse "";
}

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

fn syncColumnSort(self: *Listing) void {
    if (!self.columns_built) return;
    self.syncing_sort = true;
    defer self.syncing_sort = false;
    const sort = self.owner.sort;
    for (self.column_list, std.enums.values(Column)) |col, kind| {
        const col_ptr = col orelse continue;
        for ([_]Direction{ .ascending, .descending }) |dir| {
            if (kind.sort(dir) != sort) continue;
            const shown_dir: Direction = if (kind.sort(.ascending) == kind.sort(.descending)) .ascending else dir;
            c.gtk_column_view_sort_by_column(self.columns, col_ptr, if (shown_dir == .ascending) c.GTK_SORT_ASCENDING else c.GTK_SORT_DESCENDING);
            return;
        }
    }
    c.gtk_column_view_sort_by_column(self.columns, null, c.GTK_SORT_ASCENDING);
}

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

fn itemAt(view: *c.GtkWidget, x: f64, y: f64) ?*c.GtkListItem {
    var hit = c.gtk_widget_pick(view, x, y, c.GTK_PICK_DEFAULT);
    while (hit) |w| : (hit = c.gtk_widget_get_parent(w)) {
        if (w == view) return null;
        if (c.g_object_get_data(cast(*c.GObject, w), LIST_ITEM_KEY)) |li| return cast(*c.GtkListItem, li);
    }
    return null;
}

fn onOpenInTabClick(gesture: *c.GtkGestureClick, n_press: c_int, x: f64, y: f64, data: ?*anyopaque) callconv(.c) void {
    if (n_press != 1) return;
    const self: *Listing = cast(*Listing, data orelse return);
    const ctrl = cast(*c.GtkEventController, gesture);
    const state = c.gtk_event_controller_get_current_event_state(ctrl);
    if ((state & (c.GDK_SHIFT_MASK | c.GDK_ALT_MASK | c.GDK_CONTROL_MASK)) != 0) return;
    const view = c.gtk_event_controller_get_widget(ctrl) orelse return;
    const list_item = itemAt(view, x, y) orelse return;
    const pos = c.gtk_list_item_get_position(list_item);
    if (pos == c.GTK_INVALID_LIST_POSITION or self.folders.atPos(pos) != null) return;
    const path = self.pathAt(pos) orelse return;
    _ = c.gtk_gesture_set_state(cast(*c.GtkGesture, gesture), c.GTK_EVENT_SEQUENCE_CLAIMED);
    self.owner.window().tabs.openInBackground(path);
}

fn menuAt(self: *Listing, view: *c.GtkWidget, x: f64, y: f64) void {
    const list_item = itemAt(view, x, y) orelse return;
    const pos = c.gtk_list_item_get_position(list_item);
    if (pos == c.GTK_INVALID_LIST_POSITION) return;
    const model = cast(*c.GtkSelectionModel, self.selection);
    const alone = c.gtk_selection_model_is_selected(model, pos) == 0 or self.folders.atPos(pos) != null;
    if (alone) _ = c.gtk_selection_model_select_item(model, pos, 1);
    const child = c.gtk_list_item_get_child(list_item).?;
    _ = c.gtk_widget_grab_focus(child);
    self.owner.showListMenu(self, view, x, y, if (coverOfCard(child) != null) child else null);
}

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
    if (keyval == c.GDK_KEY_Menu or (keyval == c.GDK_KEY_F10 and (state & c.GDK_SHIFT_MASK) != 0)) {
        self.menuForKeyboard();
        return 1;
    }
    if (self.browsing() and state & (c.GDK_CONTROL_MASK | c.GDK_ALT_MASK | c.GDK_SHIFT_MASK) == 0 and keyval == c.GDK_KEY_BackSpace) {
        self.goUp();
        return 1;
    }
    if (state & (c.GDK_CONTROL_MASK | c.GDK_ALT_MASK | c.GDK_SHIFT_MASK) != 0) return 0;
    switch (keyval) {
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
    if (self.folders.atPos(position)) |f| return self.goTo(f.path);
    self.owner.openDocument(self.pathAt(position) orelse return);
}

fn onSelectionChanged(_: *c.GtkSelectionModel, _: c.guint, _: c.guint, data: ?*anyopaque) callconv(.c) void {
    const self: *Listing = cast(*Listing, data orelse return);
    if (self.owner.shownListing() == self) self.owner.showSelected();
}

/// Selected document paths (expanding selected folders recursively); borrowed from store/collection.
pub fn selectedPaths(self: *Listing, allocator: std.mem.Allocator, pdf_only: bool) std.ArrayList([:0]const u8) {
    var out: std.ArrayList([:0]const u8) = .empty;
    var has_folders = false;
    const bitset = c.gtk_selection_model_get_selection(cast(*c.GtkSelectionModel, self.selection)) orelse return out;
    defer c.gtk_bitset_unref(bitset);
    var iter: c.GtkBitsetIter = undefined;
    var pos: c.guint = 0;
    var more = c.gtk_bitset_iter_init_first(&iter, bitset, &pos) != 0;
    while (more) : (more = c.gtk_bitset_iter_next(&iter, &pos) != 0) {
        if (self.folders.atPos(pos)) |f| {
            has_folders = true;
            self.appendInFolder(allocator, &out, f.path, pdf_only);
            continue;
        }
        const path = self.pathAt(pos) orelse continue;
        if (pdf_only) {
            const row = self.rowAt(path) orelse continue;
            if (!row.pdf) continue;
        }
        out.append(allocator, path) catch break;
    }
    if (has_folders) {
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

fn appendInFolder(self: *Listing, allocator: std.mem.Allocator, out: *std.ArrayList([:0]const u8), dir: []const u8, pdf_only: bool) void {
    for (collection.all()) |*item| {
        if (!collection.under(item.path, dir)) continue;
        const row = self.rowAt(item.path) orelse continue;
        if (!row.passes(self.owner.filter) or (pdf_only and !row.pdf)) continue;
        out.append(allocator, item.path) catch return;
    }
}

/// Number of currently selected items (documents and folders).
pub fn selectedCount(self: *Listing) usize {
    const bitset = c.gtk_selection_model_get_selection(cast(*c.GtkSelectionModel, self.selection)) orelse return 0;
    defer c.gtk_bitset_unref(bitset);
    return @intCast(c.gtk_bitset_get_size(bitset));
}

/// Select all visible items in the listing.
pub fn selectAll(self: *Listing) void {
    _ = c.gtk_selection_model_select_all(cast(*c.GtkSelectionModel, self.selection));
}

/// Clear the current selection.
pub fn clearSelection(self: *Listing) void {
    _ = c.gtk_selection_model_unselect_all(cast(*c.GtkSelectionModel, self.selection));
}

/// Scroll to and select `path` if present in the visible model.
pub fn select(self: *Listing, path: []const u8) void {
    const n = c.g_list_model_get_n_items(cast(*c.GListModel, self.selection));
    var i: c.guint = 0;
    while (i < n) : (i += 1) {
        const p = self.pathAt(i) orelse continue;
        if (!std.mem.eql(u8, p, path)) continue;
        switch (self.layout()) {
            .covers => c.gtk_grid_view_scroll_to(self.grid, i, c.GTK_LIST_SCROLL_SELECT, null),
            .list => c.gtk_column_view_scroll_to(self.columns, i, null, c.GTK_LIST_SCROLL_SELECT, null),
        }
        return;
    }
}

/// Sole selected document row, or null when selection is empty, multiple, or a folder.
pub fn selectedRow(self: *Listing) ?Row {
    if (self.selectedCount() != 1) return null;
    const pos = self.firstSelected() orelse return null;
    if (self.folders.atPos(pos) != null) return null;
    return self.rowAt(self.pathAt(pos) orelse return null);
}

fn onResetFilters(_: *c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    cast(*Listing, data orelse return).owner.resetFilters();
}

fn onSearchContent(_: *c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    cast(*Listing, data orelse return).owner.openSearch(.text);
}

fn onChooseFolder(_: *c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    const self: *Listing = cast(*Listing, data orelse return);
    dialogs.showFolderDialog(cast(*c.GtkWindow, self.owner.window().window), tr("Choose a Folder of Documents"), Listing, self, onFolderChosen);
}

fn onFolderChosen(_: *Listing, path: [:0]const u8) void {
    settings.setLibraryFolders(&.{path});
}
