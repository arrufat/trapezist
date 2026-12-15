//! The start page's collection: every document in the library folders, as covers or as a
//! list of their details, filtered, searched and sorted with the recent documents' controls.
//! Thousands may be listed, so only those in view have widgets, as GtkGridView and
//! GtkColumnView make them.
const Collection = @This();

const std = @import("std");
const c = @import("c");

const StartPage = @import("../StartPage.zig");
const collection = @import("../../collection.zig");
const covers = @import("../../covers.zig");
const recents = @import("../../recents.zig");
const settings = @import("../../settings.zig");
const library = @import("core").library;
const ui = @import("../../ui.zig");
const i18n = @import("../../i18n.zig");
const tr = i18n.tr;
const cast = ui.cast;

/// Cover box, in CSS px, as the recent documents'
const cover_size = .{ .w = 150, .h = 212 };
/// The filter and sorting wait this long after a change, as a scan changes many at once
const refilter_delay_ms = 250;

/// Children: "items", "empty"
root: *c.GtkWidget,
stack: *c.GtkStack,
/// "covers", "list", "no-matches", inside "items"
layouts: *c.GtkStack,
banner: *c.AdwBanner,
empty: *c.AdwStatusPage,
/// Paths, in `collection.all()`'s order
store: *c.GtkStringList,
filter: *c.GtkCustomFilter,
filtered: *c.GtkFilterListModel,
sorter: *c.GtkCustomSorter,
sorted: *c.GtkSortListModel,
selection: *c.GtkMultiSelection,
grid: *c.GtkGridView,
columns: *c.GtkColumnView,
layout_btn: *c.GtkWidget,
/// List items bound now, to show an item's change at once
bound: std.ArrayList(*c.GtkListItem) = .empty,
/// Waiting to filter and sort again
refilter_source: c_uint = 0,
connected: bool = false,

pub fn startPage(self: *Collection) *StartPage {
    return @alignCast(@fieldParentPtr("collection", self));
}

pub fn create() Collection {
    const store = c.gtk_string_list_new(null).?;
    // The models take the filter and sorter; set up in `connect`, as they call back into it
    const filter = c.gtk_custom_filter_new(null, null, null).?;
    const filtered = c.gtk_filter_list_model_new(cast(*c.GListModel, store), cast(*c.GtkFilter, filter)).?;
    _ = c.g_object_ref(filter);
    const sorter = c.gtk_custom_sorter_new(null, null, null).?;
    const sorted = c.gtk_sort_list_model_new(cast(*c.GListModel, filtered), cast(*c.GtkSorter, sorter)).?;
    _ = c.g_object_ref(sorter);
    c.gtk_sort_list_model_set_incremental(sorted, 1);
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

    const layout_btn = ui.iconButton("view-list-symbolic", tr("List"), &.{});

    return .{
        .root = cast(*c.GtkWidget, stack),
        .stack = stack,
        .layouts = layouts,
        .banner = cast(*c.AdwBanner, banner),
        .empty = empty,
        .store = store,
        .filter = filter,
        .filtered = filtered,
        .sorter = sorter,
        .sorted = sorted,
        .selection = selection,
        .grid = grid,
        .columns = columns,
        .layout_btn = layout_btn,
    };
}

fn scrolledFor(child: *c.GtkWidget) *c.GtkWidget {
    const scrolled = c.gtk_scrolled_window_new();
    c.gtk_scrolled_window_set_policy(cast(*c.GtkScrolledWindow, scrolled), c.GTK_POLICY_AUTOMATIC, c.GTK_POLICY_AUTOMATIC);
    c.gtk_scrolled_window_set_child(cast(*c.GtkScrolledWindow, scrolled), child);
    c.gtk_widget_set_vexpand(scrolled, 1);
    return scrolled;
}

/// Once in place in its start page
pub fn connect(self: *Collection) void {
    c.gtk_custom_filter_set_filter_func(self.filter, &matchItem, self, null);
    c.gtk_custom_sorter_set_sort_func(self.sorter, &compareItems, self, null);

    const grid_factory = c.gtk_grid_view_get_factory(self.grid).?;
    ui.connect(grid_factory, "setup", &onCardSetup, self);
    ui.connect(grid_factory, "bind", &onCardBind, self);
    ui.connect(grid_factory, "unbind", &onUnbind, self);
    ui.connect(self.grid, "activate", &onActivate, self);
    ui.connect(self.columns, "activate", &onActivate, self);
    ui.connect(self.selection, "selection-changed", &onSelectionChanged, self);
    ui.connect(self.layout_btn, "clicked", &onLayoutClicked, self);
    ui.connect(c.g_object_get_data(cast(*c.GObject, self.empty), "tpz-choose"), "clicked", &onChooseFolder, self);

    inline for (.{
        .{ i18n.mark("Title"), Column.title, true },
        .{ i18n.mark("Author"), Column.author, true },
        .{ i18n.mark("Year"), Column.year, false },
        .{ i18n.mark("Format"), Column.format, false },
        .{ i18n.mark("Pages"), Column.pages, false },
        .{ i18n.mark("Folder"), Column.folder, true },
    }) |col| {
        const factory = c.gtk_signal_list_item_factory_new().?;
        ui.connect(factory, "setup", &onCellSetup, self);
        ui.connect(factory, "bind", &Cell(col[1]).bind, self);
        ui.connect(factory, "unbind", &onUnbind, self);
        const column = c.gtk_column_view_column_new(i18n.tr(col[0]), factory).?;
        c.gtk_column_view_column_set_resizable(column, 1);
        c.gtk_column_view_column_set_expand(column, @intFromBool(col[2]));
        const sorter = c.gtk_custom_sorter_new(&Cell(col[1]).compare, null, null);
        c.gtk_column_view_column_set_sorter(column, cast(*c.GtkSorter, sorter));
        c.g_object_unref(sorter);
        c.gtk_column_view_append_column(self.columns, column);
        c.g_object_unref(column);
    }

    collection.subscribe(.{ .on_event = &onEvent, .data = self });
    self.connected = true;
    self.reload();
    self.applyLayout();
}

pub fn deinit(self: *Collection) void {
    if (self.connected) collection.unsubscribe(self);
    if (self.refilter_source != 0) _ = c.g_source_remove(self.refilter_source);
    self.refilter_source = 0;
    self.bound.deinit(self.startPage().window().allocator);
    c.g_object_unref(self.filter);
    c.g_object_unref(self.sorter);
}

/// The collection shows: scanned if not yet
pub fn shown(self: *Collection) void {
    collection.ensureScanned();
    self.syncState();
}

/// Every item listed again, as after the index was read
fn reload(self: *Collection) void {
    const a = self.startPage().window().allocator;
    const items = collection.all();
    const paths = a.alloc(?[*:0]const u8, items.len + 1) catch return;
    defer a.free(paths);
    for (items, 0..) |item, i| paths[i] = item.path.ptr;
    paths[items.len] = null;
    c.gtk_string_list_splice(self.store, 0, c.g_list_model_get_n_items(cast(*c.GListModel, self.store)), @ptrCast(paths.ptr));
    self.syncState();
}

fn onEvent(data: ?*anyopaque, event: collection.Event) void {
    const self: *Collection = cast(*Collection, data orelse return);
    switch (event) {
        .splice => |s| {
            const a = self.startPage().window().allocator;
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
            if (self.selectedItem()) |sel| if (std.mem.eql(u8, sel.path, path)) self.startPage().showSelected();
        },
        .progress => self.syncState(),
    }
}

/// Which page shows, and how indexing goes
fn syncState(self: *Collection) void {
    const p = collection.progress();
    const has_items = collection.all().len > 0;
    c.gtk_stack_set_visible_child_name(self.stack, if (has_items or collection.indexing()) "items" else "empty");
    if (!has_items and !collection.indexing()) {
        var buf: [1024]u8 = undefined;
        const a = self.startPage().window().allocator;
        const folders = settings.libraryFolders(a) catch &.{};
        defer if (folders.len > 0) settings.freeFolders(a, folders);
        const first: []const u8 = if (folders.len > 0) folders[0] else "";
        const text = i18n.print(&buf, tr("Documents in %s show here, with those in its folders"), .{first.ptr});
        c.adw_status_page_set_description(self.empty, text.ptr);
    }
    var buf: [128]u8 = undefined;
    if (collection.writing()) |w| {
        const text = i18n.print(&buf, tr("Changing details: %d of %d"), .{ @as(c_int, @intCast(w.done)), @as(c_int, @intCast(w.total)) });
        c.adw_banner_set_title(self.banner, text.ptr);
        c.adw_banner_set_revealed(self.banner, 1);
    } else if (collection.indexing() and p.total > 0) {
        const text = i18n.print(&buf, tr("Reading documents: %d of %d"), .{ @as(c_int, @intCast(p.done)), @as(c_int, @intCast(p.total)) });
        c.adw_banner_set_title(self.banner, text.ptr);
        c.adw_banner_set_revealed(self.banner, 1);
    } else if (collection.indexing() and !has_items) {
        c.adw_banner_set_title(self.banner, tr("Looking for documents…"));
        c.adw_banner_set_revealed(self.banner, 1);
    } else c.adw_banner_set_revealed(self.banner, 0);
    self.syncMatches();
}

fn syncMatches(self: *Collection) void {
    const n = c.g_list_model_get_n_items(cast(*c.GListModel, self.sorted));
    const name: [*:0]const u8 = if (n == 0 and collection.all().len > 0) "no-matches" else switch (settings.current.collection_layout) {
        .covers => "covers",
        .list => "list",
    };
    c.gtk_stack_set_visible_child_name(self.layouts, name);
}

fn applyLayout(self: *Collection) void {
    const list = settings.current.collection_layout == .list;
    c.gtk_button_set_icon_name(cast(*c.GtkButton, self.layout_btn), if (list) "view-grid-symbolic" else "view-list-symbolic");
    c.gtk_widget_set_tooltip_text(self.layout_btn, if (list) tr("Covers") else tr("List"));
    // The list's column headers sort it; the covers follow the sort menu
    const sorter: *c.GtkSorter = if (list) c.gtk_column_view_get_sorter(self.columns).? else cast(*c.GtkSorter, self.sorter);
    c.gtk_sort_list_model_set_sorter(self.sorted, sorter);
    self.syncMatches();
}

fn onLayoutClicked(_: *c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    const self: *Collection = cast(*Collection, data orelse return);
    settings.setCollectionLayout(if (settings.current.collection_layout == .list) .covers else .list);
    self.applyLayout();
}

/// Filter and sort again, as the start page's controls changed
pub fn refilter(self: *Collection) void {
    if (self.refilter_source != 0) {
        _ = c.g_source_remove(self.refilter_source);
        self.refilter_source = 0;
    }
    c.gtk_filter_changed(cast(*c.GtkFilter, self.filter), c.GTK_FILTER_CHANGE_DIFFERENT);
    c.gtk_sorter_changed(cast(*c.GtkSorter, self.sorter), c.GTK_SORTER_CHANGE_DIFFERENT);
    self.syncMatches();
    // What's selected may be filtered out
    if (self.startPage().view == .collection) self.startPage().showSelected();
}

fn refilterSoon(self: *Collection) void {
    if (self.refilter_source != 0) return;
    self.refilter_source = c.g_timeout_add(refilter_delay_ms, &onRefilterTimeout, self);
}

fn onRefilterTimeout(data: ?*anyopaque) callconv(.c) c.gboolean {
    const self: *Collection = cast(*Collection, data orelse return 0);
    self.refilter_source = 0;
    self.refilter();
    return 0;
}

// ---- Filter and sort ----

fn itemOf(obj: ?*anyopaque) ?*const collection.Item {
    const path = std.mem.span(c.gtk_string_object_get_string(cast(*c.GtkStringObject, obj orelse return null)) orelse return null);
    const pos = collection.find(path) orelse return null;
    return &collection.all()[pos];
}

fn matchItem(obj: ?*anyopaque, data: ?*anyopaque) callconv(.c) c.gboolean {
    const self: *Collection = cast(*Collection, data orelse return 1);
    const item = itemOf(obj) orelse return 0;
    const sp = self.startPage();
    const entry = sp.recentEntry(item.path);
    const pass = switch (sp.filter) {
        .all => true,
        .pdf => item.isPdf(),
        .books => !item.isPdf(),
        .annotated => if (entry) |e| (e.annotations orelse 0) > 0 else false,
        .in_progress => if (entry) |e| if (e.progress()) |p| p.page > 1 and p.page < e.page_count else false else false,
    };
    if (!pass) return 0;
    const query = sp.nameQuery();
    if (query.len == 0) return 1;
    return @intFromBool(matchesQuery(item, query));
}

pub fn matchesQuery(item: *const collection.Item, query: []const u8) bool {
    if (std.ascii.findIgnoreCase(item.path, query) != null) return true;
    inline for (.{ "title", "author", "subject", "keywords" }) |field| {
        if (@field(item.details, field)) |text| if (std.ascii.findIgnoreCase(text, query) != null) return true;
    }
    return false;
}

fn compareItems(a_obj: ?*const anyopaque, b_obj: ?*const anyopaque, data: ?*anyopaque) callconv(.c) c_int {
    const self: *Collection = cast(*Collection, data orelse return 0);
    const a = itemOf(@constCast(a_obj)) orelse return 0;
    const b = itemOf(@constCast(b_obj)) orelse return 0;
    const sp = self.startPage();
    const order: std.math.Order = switch (sp.sort) {
        // Opened lately first, as listed in recent documents, then the newest files
        .recent => blk: {
            const ao = if (sp.recentEntry(a.path)) |e| e.opened else 0;
            const bo = if (sp.recentEntry(b.path)) |e| e.opened else 0;
            if (ao != bo) break :blk std.math.order(bo, ao);
            break :blk std.math.order(b.modified, a.modified);
        },
        .name => orderText(a.title(), b.title()),
        .author => orderOptional(a.details.author, b.details.author),
        .year => std.math.order(b.details.year orelse 0, a.details.year orelse 0),
        .modified => std.math.order(b.modified, a.modified),
        .size => std.math.order(b.size, a.size),
    };
    if (order != .eq) return toInt(order);
    return toInt(orderText(a.path, b.path));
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

const PICTURE_KEY = "tpz-picture";
const PLACEHOLDER_KEY = "tpz-placeholder";
const TITLE_KEY = "tpz-title";
const AUTHOR_KEY = "tpz-author";

fn onCardSetup(_: *c.GtkSignalListItemFactory, obj: *c.GObject, _: ?*anyopaque) callconv(.c) void {
    const list_item = cast(*c.GtkListItem, obj);
    const card = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 6);
    c.gtk_widget_add_css_class(card, "tpz-recent");
    c.gtk_widget_set_size_request(card, cover_size.w, -1);

    // The cover stands on the bottom of its box, as the recent documents' do
    const cover_box = c.gtk_overlay_new();
    c.gtk_widget_set_size_request(cover_box, cover_size.w, cover_size.h);
    const picture = c.gtk_picture_new();
    c.gtk_picture_set_content_fit(cast(*c.GtkPicture, picture), c.GTK_CONTENT_FIT_CONTAIN);
    c.gtk_widget_set_valign(picture, c.GTK_ALIGN_END);
    c.gtk_widget_set_halign(picture, c.GTK_ALIGN_CENTER);
    c.gtk_widget_add_css_class(picture, "tpz-cover");
    c.gtk_overlay_set_child(cast(*c.GtkOverlay, cover_box), picture);
    const placeholder = c.gtk_image_new_from_icon_name("x-office-document-symbolic");
    c.gtk_image_set_pixel_size(cast(*c.GtkImage, placeholder), 48);
    c.gtk_widget_add_css_class(placeholder, "dim-label");
    c.gtk_widget_add_css_class(placeholder, "tpz-cover");
    c.gtk_overlay_add_overlay(cast(*c.GtkOverlay, cover_box), placeholder);
    c.gtk_box_append(cast(*c.GtkBox, card), cover_box);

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

    const author = c.gtk_label_new("");
    c.gtk_label_set_ellipsize(cast(*c.GtkLabel, author), c.PANGO_ELLIPSIZE_END);
    c.gtk_label_set_max_width_chars(cast(*c.GtkLabel, author), 1);
    c.gtk_widget_add_css_class(author, "caption");
    c.gtk_widget_add_css_class(author, "dim-label");
    c.gtk_box_append(cast(*c.GtkBox, card), author);

    const card_obj = cast(*c.GObject, card);
    c.g_object_set_data(card_obj, PICTURE_KEY, picture);
    c.g_object_set_data(card_obj, PLACEHOLDER_KEY, placeholder);
    c.g_object_set_data(card_obj, TITLE_KEY, title);
    c.g_object_set_data(card_obj, AUTHOR_KEY, author);
    c.gtk_list_item_set_child(list_item, card);
}

fn onCardBind(_: *c.GtkSignalListItemFactory, obj: *c.GObject, data: ?*anyopaque) callconv(.c) void {
    const self: *Collection = cast(*Collection, data orelse return);
    const list_item = cast(*c.GtkListItem, obj);
    self.bound.append(self.startPage().window().allocator, list_item) catch {};
    bindCard(list_item);
}

fn bindCard(list_item: *c.GtkListItem) void {
    const card = cast(*c.GObject, c.gtk_list_item_get_child(list_item) orelse return);
    const item = itemOf(c.gtk_list_item_get_item(list_item)) orelse return;
    const picture = cast(*c.GtkPicture, c.g_object_get_data(card, PICTURE_KEY));
    const placeholder = cast(*c.GtkWidget, c.g_object_get_data(card, PLACEHOLDER_KEY));
    const texture = covers.load(item.path, .cover);
    defer if (texture) |t| c.g_object_unref(t);
    c.gtk_picture_set_paintable(picture, if (texture) |t| cast(*c.GdkPaintable, t) else null);
    c.gtk_widget_set_visible(cast(*c.GtkWidget, picture), @intFromBool(texture != null));
    c.gtk_widget_set_visible(placeholder, @intFromBool(texture == null));
    c.gtk_image_set_from_icon_name(cast(*c.GtkImage, placeholder), if (item.details.locked) "document-locked-symbolic" else "x-office-document-symbolic");
    c.gtk_label_set_text(cast(*c.GtkLabel, c.g_object_get_data(card, TITLE_KEY)), item.title().ptr);
    const author = cast(*c.GtkLabel, c.g_object_get_data(card, AUTHOR_KEY));
    c.gtk_label_set_text(author, if (item.details.author) |a| a.ptr else "");
    c.gtk_widget_set_visible(cast(*c.GtkWidget, author), @intFromBool(item.details.author != null));
    c.gtk_widget_set_tooltip_text(c.gtk_list_item_get_child(list_item), item.path.ptr);
}

fn onUnbind(_: *c.GtkSignalListItemFactory, obj: *c.GObject, data: ?*anyopaque) callconv(.c) void {
    const self: *Collection = cast(*Collection, data orelse return);
    const list_item = cast(*c.GtkListItem, obj);
    for (self.bound.items, 0..) |b, i| if (b == list_item) {
        _ = self.bound.swapRemove(i);
        break;
    };
}

/// What shows `path` now, with what it says now
fn rebind(self: *Collection, path: []const u8) void {
    for (self.bound.items) |list_item| {
        const obj = c.gtk_list_item_get_item(list_item) orelse continue;
        const item_path = std.mem.span(c.gtk_string_object_get_string(cast(*c.GtkStringObject, obj)) orelse continue);
        if (!std.mem.eql(u8, item_path, path)) continue;
        const kind = c.g_object_get_data(cast(*c.GObject, list_item), COLUMN_KEY);
        if (kind) |k| {
            bindCellAs(list_item, @fromBackingInt(@intCast(@intFromPtr(k) - 1)));
        } else bindCard(list_item);
    }
}

// ---- List ----

const Column = enum { title, author, year, format, pages, folder };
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
            const self: *Collection = cast(*Collection, data orelse return);
            const list_item = cast(*c.GtkListItem, obj);
            c.g_object_set_data(obj, COLUMN_KEY, @ptrFromInt(@as(usize, @backingInt(column)) + 1));
            self.bound.append(self.startPage().window().allocator, list_item) catch {};
            bindCellAs(list_item, column);
        }

        fn compare(a_obj: ?*const anyopaque, b_obj: ?*const anyopaque, _: ?*anyopaque) callconv(.c) c_int {
            const a = itemOf(@constCast(a_obj)) orelse return 0;
            const b = itemOf(@constCast(b_obj)) orelse return 0;
            const order: std.math.Order = switch (column) {
                .title => orderText(a.title(), b.title()),
                .author => orderOptional(a.details.author, b.details.author),
                .year => std.math.order(a.details.year orelse 0, b.details.year orelse 0),
                .format => orderOptional(a.details.format, b.details.format),
                .pages => std.math.order(a.details.pages, b.details.pages),
                .folder => orderText(std.fs.path.dirname(a.path) orelse "", std.fs.path.dirname(b.path) orelse ""),
            };
            return toInt(if (order != .eq) order else orderText(a.path, b.path));
        }
    };
}

fn bindCellAs(list_item: *c.GtkListItem, column: Column) void {
    const label = cast(*c.GtkLabel, c.gtk_list_item_get_child(list_item) orelse return);
    const item = itemOf(c.gtk_list_item_get_item(list_item)) orelse return;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const text: [:0]const u8 = switch (column) {
        .title => item.title(),
        .author => item.details.author orelse "",
        .year => if (item.details.year) |y| std.fmt.bufPrintSentinel(&buf, "{d}", .{y}, 0) catch "" else "",
        .format => item.details.format orelse "",
        .pages => if (item.details.pages > 0) std.fmt.bufPrintSentinel(&buf, "{d}", .{item.details.pages}, 0) catch "" else "",
        .folder => folderName(item.path, &buf),
    };
    c.gtk_label_set_text(label, text.ptr);
    if (column == .folder) c.gtk_widget_set_tooltip_text(cast(*c.GtkWidget, label), std.fmt.bufPrintSentinel(&buf, "{s}", .{std.fs.path.dirname(item.path) orelse ""}, 0) catch "");
}

/// Its folder, from the home folder as "~/…"
fn folderName(path: []const u8, buf: []u8) [:0]const u8 {
    const dir = std.fs.path.dirname(path) orelse return "";
    const home = std.mem.span(c.g_get_home_dir());
    if (home.len > 0 and std.mem.startsWith(u8, dir, home)) {
        return std.fmt.bufPrintSentinel(buf, "~{s}", .{dir[home.len..]}, 0) catch "";
    }
    return std.fmt.bufPrintSentinel(buf, "{s}", .{dir}, 0) catch "";
}

// ---- Selection ----

fn onActivate(_: ?*anyopaque, position: c.guint, data: ?*anyopaque) callconv(.c) void {
    const self: *Collection = cast(*Collection, data orelse return);
    const obj = c.g_list_model_get_item(cast(*c.GListModel, self.selection), position) orelse return;
    defer c.g_object_unref(obj);
    const path = std.mem.span(c.gtk_string_object_get_string(cast(*c.GtkStringObject, obj)) orelse return);
    self.startPage().openPath(path);
}

fn onSelectionChanged(_: *c.GtkSelectionModel, _: c.guint, _: c.guint, data: ?*anyopaque) callconv(.c) void {
    const self: *Collection = cast(*Collection, data orelse return);
    self.startPage().showSelected();
}

/// Paths of the selected items, borrowed from the store
pub fn selectedPaths(self: *Collection, allocator: std.mem.Allocator, pdf_only: bool) std.ArrayList([:0]const u8) {
    var out: std.ArrayList([:0]const u8) = .empty;
    const bitset = c.gtk_selection_model_get_selection(cast(*c.GtkSelectionModel, self.selection)) orelse return out;
    defer c.gtk_bitset_unref(bitset);
    var iter: c.GtkBitsetIter = undefined;
    var pos: c.guint = 0;
    var more = c.gtk_bitset_iter_init_first(&iter, bitset, &pos) != 0;
    while (more) : (more = c.gtk_bitset_iter_next(&iter, &pos) != 0) {
        const obj = c.g_list_model_get_item(cast(*c.GListModel, self.selection), pos) orelse continue;
        defer c.g_object_unref(obj);
        const path = c.gtk_string_object_get_string(cast(*c.GtkStringObject, obj)) orelse continue;
        // Kept by the store while listed
        const span = std.mem.span(path);
        if (pdf_only) {
            const item = itemOf(obj) orelse continue;
            if (!item.isPdf()) continue;
        }
        out.append(allocator, span) catch break;
    }
    return out;
}

pub fn selectedCount(self: *Collection) usize {
    const bitset = c.gtk_selection_model_get_selection(cast(*c.GtkSelectionModel, self.selection)) orelse return 0;
    defer c.gtk_bitset_unref(bitset);
    return @intCast(c.gtk_bitset_get_size(bitset));
}

pub fn selectAll(self: *Collection) void {
    _ = c.gtk_selection_model_select_all(cast(*c.GtkSelectionModel, self.selection));
}

pub fn clearSelection(self: *Collection) void {
    _ = c.gtk_selection_model_unselect_all(cast(*c.GtkSelectionModel, self.selection));
}

/// Select `path` alone, if listed
pub fn select(self: *Collection, path: []const u8) void {
    const model = cast(*c.GListModel, self.selection);
    const n = c.g_list_model_get_n_items(model);
    var i: c.guint = 0;
    while (i < n) : (i += 1) {
        const obj = c.g_list_model_get_item(model, i) orelse continue;
        defer c.g_object_unref(obj);
        const p = std.mem.span(c.gtk_string_object_get_string(cast(*c.GtkStringObject, obj)) orelse continue);
        if (!std.mem.eql(u8, p, path)) continue;
        _ = c.gtk_selection_model_select_item(cast(*c.GtkSelectionModel, self.selection), i, 1);
        return;
    }
}

/// The selected item, if one alone is
pub fn selectedItem(self: *Collection) ?*const collection.Item {
    if (self.selectedCount() != 1) return null;
    const a = self.startPage().window().allocator;
    var paths = self.selectedPaths(a, false);
    defer paths.deinit(a);
    if (paths.items.len != 1) return null;
    const pos = collection.find(paths.items[0]) orelse return null;
    return &collection.all()[pos];
}

// ---- Folders ----

fn onChooseFolder(_: *c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    const self: *Collection = cast(*Collection, data orelse return);
    const dialog = c.gtk_file_dialog_new().?;
    defer c.g_object_unref(dialog);
    c.gtk_file_dialog_set_title(dialog, tr("Choose a Folder of Documents"));
    c.gtk_file_dialog_select_folder(dialog, cast(*c.GtkWindow, self.startPage().window().window), null, &onFolderChosen, null);
}

fn onFolderChosen(source: ?*c.GObject, result: ?*c.GAsyncResult, _: ?*anyopaque) callconv(.c) void {
    const file = c.gtk_file_dialog_select_folder_finish(cast(*c.GtkFileDialog, source), result, null) orelse return;
    defer c.g_object_unref(file);
    const path = c.g_file_get_path(file) orelse return;
    defer c.g_free(path);
    settings.setLibraryFolders(&.{std.mem.span(path)});
}
