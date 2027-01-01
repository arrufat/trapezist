//! What a window without a document shows: the documents opened lately, by their covers, or
//! a prompt to open one
const StartPage = @This();

const std = @import("std");
const c = @import("c");

const Window = @import("../Window.zig");
const recents = @import("../recents.zig");
const covers = @import("../covers.zig");
const Cover = @import("StartPage/Cover.zig");
const Details = @import("StartPage/Details.zig");
const FullText = @import("StartPage/FullText.zig");
const Listing = @import("StartPage/Listing.zig");
const batch_edit = @import("../batch_edit.zig");
const rename = @import("../rename.zig");
const settings = @import("../settings.zig");
const library_index = @import("../collection.zig");
const library = @import("core").library;
const ui = @import("../ui.zig");
const async = @import("../async.zig");
const menus = @import("../menus.zig");
const i18n = @import("../i18n.zig");
const tr = i18n.tr;
const cast = ui.cast;

pub const Filter = enum {
    all,
    pdf,
    books,
    annotated,
    in_progress,
};

/// What the search entry searches, as its options say: Ctrl+F starts with names, the
/// sidebar's search button with the text in the documents
pub const SearchMode = enum {
    name,
    text,
};

pub const Sort = enum {
    recent,
    name,
    name_desc,
    author,
    year,
    modified,
    modified_oldest,
    size,
};

/// Switches between "none", "recents" and "collection"
root: *c.GtkStack,
/// Every document in the library folders
collection: Listing,
/// The recent documents
recents_list: Listing,
/// Recent documents or the collection
view: settings.StartView = .recents,
/// The window's search entry, in its header bar, shared with the document's search; set
/// in `connect`
search_entry: *c.GtkSearchEntry = undefined,
/// What is searched, atop the search options while searching; Names, then Content
scope_box: *c.GtkWidget,
scope_names: *c.GtkCheckButton,
scope_content: *c.GtkCheckButton,
/// How the full-text search goes, over the grid
search_status: *c.GtkLabel,
/// Null while not searching
search_mode: ?SearchMode = null,
/// What the last search searched, for typing to search the same
last_mode: SearchMode = .name,
/// Set while the search buttons are set to match `search_mode`
syncing_search: bool = false,
/// Set in `connect`
full_text: FullText = undefined,
/// Covers or list, and the menu of size, sort and filter
view_btn: *c.AdwSplitButton,
size_down_btn: *c.GtkWidget,
size_up_btn: *c.GtkWidget,
filter_action: *c.GSimpleAction,
sort_action: *c.GSimpleAction,
/// Runs Open Document, nothing listed; once some are, the main menu has it
open_button: *c.GtkWidget,
/// The selected card's, in the window's sidebar
details: Details,
/// As last read, for the cards' details
listed: ?recents.List = null,
/// Path → its index in `listed`, keys borrowed
listed_at: std.StringHashMapUnmanaged(u8) = .empty,
/// What the cards show of `listed`, to leave them be while it stays the same
listed_stamp: u64 = 0,
/// Of the files `listed` came from, and which listed documents were on disk
files_stamp: FilesStamp = .{},
has_listable: bool = false,
/// Per entry of `listed`: its document was there as listed
present: [recents.max]bool = @splat(false),
/// Per entry of `listed`: file timestamp and size from the last refresh
stamps: [recents.max]ui.FileStamp = @splat(.none),
filter: Filter = .all,
sort: Sort = .recent,
refreshing: ?*RefreshTask = null,
refresh_pending: bool = false,
last_refresh_us: i64 = 0,
/// Per entry of `listed`: its pre-decoded cover, until a card takes it
preloaded: [recents.max]?*c.GdkTexture = @splat(null),
reading: ?*DetailsTask = null,
details_settle_timer: c.guint = 0,
details_pending_path: ?[:0]u8 = null,
unreadable: ?[:0]u8 = null,

const MAX_PREDECODE = 24;
const DETAILS_SETTLE_MS = 250;
const REFRESH_DEBOUNCE_US: i64 = 500 * std.time.us_per_ms;

const FilesStamp = struct {
    list_version: i64 = 0,
    pictures_version: i64 = 0,
    present: u64 = 0,
};

/// Reads the recent documents, on a worker for `refreshAsync` or in place for `refresh`.
const RefreshJob = struct {
    const Previous = struct {
        paths: [][:0]u8,
        files_stamp: FilesStamp,
        listed_stamp: u64,
    };

    allocator: std.mem.Allocator,
    io: std.Io,
    owner: *StartPage,
    /// What the start page lists now; null reads everything
    prev: ?Previous,
    predecode: bool,
    /// Null if nothing changed since `prev`, or when canceled
    list: ?recents.List = null,
    present: [recents.max]bool = @splat(false),
    stamps: [recents.max]ui.FileStamp = @splat(.none),
    textures: [recents.max]?*c.GdkTexture = @splat(null),
    files_stamp: FilesStamp = .{},
    listed_stamp: u64 = 0,

    fn work(self: *RefreshJob, cancel_flag: *const std.atomic.Value(bool)) void {
        self.files_stamp = .{
            .list_version = recents.listVersion(self.io),
            .pictures_version = covers.dirVersion(self.io),
        };
        if (self.prev) |prev| {
            if (self.files_stamp.list_version == prev.files_stamp.list_version and
                self.files_stamp.pictures_version == prev.files_stamp.pictures_version)
            {
                var present: [recents.max]bool = @splat(false);
                if (!probeExists(self.io, prev.paths, present[0..prev.paths.len], cancel_flag)) return;
                if (presentStamp(present[0..prev.paths.len]) == prev.files_stamp.present) return;
            }
        }
        var list = recents.load(self.allocator, self.io);
        const entries = list.items.items;
        const present = self.present[0..entries.len];
        var entry_stamps: [recents.max]u64 = @splat(0);
        if (!probeEntries(self.io, entries, present, self.stamps[0..entries.len], entry_stamps[0..entries.len], cancel_flag)) {
            list.deinit();
            return;
        }
        self.files_stamp.present = presentStamp(present);
        self.listed_stamp = combineEntryStamps(present, entry_stamps[0..entries.len]);
        self.list = list;
        const same = if (self.prev) |prev| prev.listed_stamp == self.listed_stamp else false;
        if (self.predecode and !same) decodeCovers(self.io, entries, present, self.textures[0..entries.len], cancel_flag);
    }

    fn done(self: *RefreshJob) void {
        const sp = self.owner;
        sp.refreshing = null;
        sp.applyRefresh(self);
        sp.window().syncStartTitle();
        if (sp.refresh_pending) {
            sp.refresh_pending = false;
            if (sp.window().doc == null) sp.refreshAsync();
        }
    }

    fn deinit(allocator: std.mem.Allocator, self: *RefreshJob) void {
        unrefTextures(&self.textures);
        if (self.list) |*l| l.deinit();
        if (self.prev) |prev| ui.freePaths(allocator, prev.paths);
    }
};

const RefreshTask = async.Task(RefreshJob);

const DetailsRead = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    path: [:0]u8,
    owner: *StartPage,
    details: ?library.Details = null,

    fn work(self: *DetailsRead, _: *const std.atomic.Value(bool)) void {
        const probe = library.probe(self.allocator, self.io, self.path, null) catch return;
        self.details = probe.details;
    }

    fn done(self: *DetailsRead) void {
        const sp = self.owner;
        sp.reading = null;
        if (self.details == null) {
            if (sp.unreadable) |u| self.allocator.free(u);
            sp.unreadable = self.allocator.dupeSentinel(u8, self.path, 0) catch null;
        }
        const row = sp.shownListing().selectedRow() orelse return;
        if (std.mem.eql(u8, row.path, self.path)) sp.details.showEditable(self.path, self.details);
    }

    fn deinit(_: std.mem.Allocator, self: *DetailsRead) void {
        if (self.details) |d| d.deinit(self.allocator);
        self.allocator.free(self.path);
    }
};

const DetailsTask = async.Task(DetailsRead);

pub fn window(self: *StartPage) *Window {
    return @alignCast(@fieldParentPtr("start_page", self));
}

pub fn create() StartPage {
    const root: *c.GtkStack = cast(*c.GtkStack, c.gtk_stack_new());

    const loading = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 0);
    _ = c.gtk_stack_add_named(root, loading, "loading");

    const none: *c.AdwStatusPage = cast(*c.AdwStatusPage, c.adw_status_page_new());
    c.adw_status_page_set_title(none, tr("Open a Document"));
    c.adw_status_page_set_description(none, tr("Drop a PDF, ebook or comic here"));
    const none_open = openButton();
    c.adw_status_page_set_child(none, none_open);
    _ = c.gtk_stack_add_named(root, cast(*c.GtkWidget, none), "none");

    const search_status = cast(*c.GtkLabel, captionLabel(""));
    c.gtk_widget_set_margin_top(cast(*c.GtkWidget, search_status), 6);
    c.gtk_widget_set_visible(cast(*c.GtkWidget, search_status), 0);

    const recents_list = Listing.create(.recents);
    const recents_box = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 0);
    c.gtk_box_append(cast(*c.GtkBox, recents_box), cast(*c.GtkWidget, search_status));
    c.gtk_box_append(cast(*c.GtkBox, recents_box), recents_list.root);
    c.gtk_widget_set_vexpand(recents_list.root, 1);
    _ = c.gtk_stack_add_named(root, recents_box, "recents");
    const collection_view = Listing.create(.collection);
    _ = c.gtk_stack_add_named(root, collection_view.root, "collection");

    const scope_box = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 0);
    const scope_title = c.gtk_label_new(tr("Search In"));
    c.gtk_widget_add_css_class(scope_title, "heading");
    c.gtk_label_set_xalign(cast(*c.GtkLabel, scope_title), 0);
    c.gtk_widget_set_margin_start(scope_title, 6);
    c.gtk_widget_set_margin_bottom(scope_title, 3);
    c.gtk_box_append(cast(*c.GtkBox, scope_box), scope_title);
    const scope_names = c.gtk_check_button_new_with_mnemonic(tr("_Names"));
    const scope_content = c.gtk_check_button_new_with_mnemonic(tr("C_ontent"));
    c.gtk_check_button_set_group(cast(*c.GtkCheckButton, scope_content), cast(*c.GtkCheckButton, scope_names));
    c.gtk_box_append(cast(*c.GtkBox, scope_box), scope_names);
    c.gtk_box_append(cast(*c.GtkBox, scope_box), scope_content);
    c.gtk_box_append(cast(*c.GtkBox, scope_box), c.gtk_separator_new(c.GTK_ORIENTATION_HORIZONTAL));
    c.gtk_widget_set_visible(scope_box, 0);

    const view_menu = createViewMenu();
    defer c.g_object_unref(view_menu);
    const view_btn: *c.AdwSplitButton = cast(*c.AdwSplitButton, c.adw_split_button_new());
    c.adw_split_button_set_dropdown_tooltip(view_btn, tr("View Options"));
    const popover = c.gtk_popover_menu_new_from_model(cast(*c.GMenuModel, view_menu)).?;
    c.adw_split_button_set_popover(view_btn, cast(*c.GtkPopover, popover));
    const size_box = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 0);
    c.gtk_widget_add_css_class(size_box, "linked");
    c.gtk_widget_set_halign(size_box, c.GTK_ALIGN_CENTER);
    const size_down_btn = ui.iconButton("list-remove-symbolic", tr("Smaller Covers"), &.{});
    const size_up_btn = ui.iconButton("list-add-symbolic", tr("Larger Covers"), &.{});
    c.gtk_box_append(cast(*c.GtkBox, size_box), size_down_btn);
    c.gtk_box_append(cast(*c.GtkBox, size_box), size_up_btn);
    _ = c.gtk_popover_menu_add_child(cast(*c.GtkPopoverMenu, popover), size_box, "cover-size");

    const group = c.g_simple_action_group_new().?;
    defer c.g_object_unref(group);
    const str_type = c.g_variant_type_new("s");
    defer c.g_variant_type_free(str_type);
    const filter_action = c.g_simple_action_new_stateful("filter", str_type, c.g_variant_new_string("all")).?;
    const sort_action = c.g_simple_action_new_stateful("sort", str_type, c.g_variant_new_string("recent")).?;
    c.g_action_map_add_action(cast(*c.GActionMap, group), cast(*c.GAction, filter_action));
    c.g_action_map_add_action(cast(*c.GActionMap, group), cast(*c.GAction, sort_action));
    c.gtk_widget_insert_action_group(cast(*c.GtkWidget, view_btn), "start", cast(*c.GActionGroup, group));
    c.g_object_unref(filter_action);
    c.g_object_unref(sort_action);

    c.gtk_stack_set_visible_child_name(root, "loading");
    return .{
        .root = root,
        .collection = collection_view,
        .recents_list = recents_list,
        .view = settings.current.start_view,
        .search_status = search_status,
        .scope_box = scope_box,
        .scope_names = cast(*c.GtkCheckButton, scope_names),
        .scope_content = cast(*c.GtkCheckButton, scope_content),
        .view_btn = view_btn,
        .size_down_btn = size_down_btn,
        .size_up_btn = size_up_btn,
        .filter_action = filter_action,
        .sort_action = sort_action,
        .open_button = none_open,
        .details = Details.create(),
    };
}

fn createViewMenu() *c.GMenu {
    const root = c.g_menu_new().?;
    const size_sec = c.g_menu_new().?;
    defer c.g_object_unref(size_sec);
    const size_item = c.g_menu_item_new(null, null).?;
    defer c.g_object_unref(size_item);
    c.g_menu_item_set_attribute_value(size_item, "custom", c.g_variant_new_string("cover-size"));
    c.g_menu_append_item(size_sec, size_item);
    c.g_menu_append_section(root, tr("Cover Size"), cast(*c.GMenuModel, size_sec));

    const sort_sec = c.g_menu_new().?;
    defer c.g_object_unref(sort_sec);
    for ([_][2][*:0]const u8{
        .{ tr("A–Z"), "start.sort::name" },
        .{ tr("Z–A"), "start.sort::name_desc" },
        .{ tr("Last Opened"), "start.sort::recent" },
        .{ tr("Last Modified"), "start.sort::modified" },
        .{ tr("First Modified"), "start.sort::modified_oldest" },
        .{ tr("Size"), "start.sort::size" },
        .{ tr("Author"), "start.sort::author" },
        .{ tr("Year"), "start.sort::year" },
    }) |item| c.g_menu_append(sort_sec, item[0], item[1]);
    c.g_menu_append_section(root, tr("Sort"), cast(*c.GMenuModel, sort_sec));

    const filter_sec = c.g_menu_new().?;
    defer c.g_object_unref(filter_sec);
    for ([_][2][*:0]const u8{
        .{ tr("All Documents"), "start.filter::all" },
        .{ tr("PDFs"), "start.filter::pdf" },
        .{ tr("Books & Comics"), "start.filter::books" },
        .{ tr("Annotated"), "start.filter::annotated" },
        .{ tr("In Progress"), "start.filter::in_progress" },
    }) |item| c.g_menu_append(filter_sec, item[0], item[1]);
    c.g_menu_append_section(root, tr("Show"), cast(*c.GMenuModel, filter_sec));
    return root;
}

fn openButton() *c.GtkWidget {
    const button = c.gtk_button_new_with_mnemonic(tr("_Open Document…"));
    c.gtk_widget_add_css_class(button, "pill");
    c.gtk_widget_add_css_class(button, "suggested-action");
    c.gtk_widget_set_halign(button, c.GTK_ALIGN_CENTER);
    c.gtk_widget_set_valign(button, c.GTK_ALIGN_CENTER);
    return button;
}

pub fn connect(self: *StartPage) void {
    const w = self.window();
    self.full_text = .init(w.allocator, w.io, &onFullTextUpdate, self);
    ui.connect(w.preview.sidebar.search_toggle, "toggled", &onTextSearchToggled, self);
    self.search_entry = w.search.entry;
    c.gtk_box_prepend(w.search.options_box, self.scope_box);
    ui.connect(self.scope_content, "toggled", &onScopeToggled, self);
    ui.connect(self.search_entry, "search-changed", &onSearchChanged, self);
    ui.connect(self.search_entry, "activate", &onSearchActivate, self);
    ui.connect(self.search_entry, "stop-search", &onSearchStop, self);
    ui.connect(w.search.options, "action-state-changed", &onSearchOptionChanged, self);
    ui.connect(self.filter_action, "change-state", &onFilterChanged, self);
    ui.connect(self.sort_action, "change-state", &onSortChanged, self);
    self.addCardActions();
    ui.connect(self.view_btn, "clicked", &onLayoutClicked, self);
    ui.connect(self.size_down_btn, "clicked", &onCoverSmaller, self);
    ui.connect(self.size_up_btn, "clicked", &onCoverLarger, self);
    self.details.connect();
    self.collection.connect(self);
    self.recents_list.connect(self);
    self.syncViewButton();
}

pub fn selectAll(self: *StartPage) void {
    self.shownListing().selectAll();
}

pub fn clearSelection(self: *StartPage) void {
    self.shownListing().clearSelection();
}

/// Paths of the selected cards, borrowed from them; only PDFs if `pdf_only`
pub fn selectedPaths(self: *StartPage, allocator: std.mem.Allocator, pdf_only: bool) std.ArrayList([:0]const u8) {
    return self.shownListing().selectedPaths(allocator, pdf_only);
}

/// Its buttons in the window's header bar, while it shows and lists some
pub fn showHeaderButtons(self: *StartPage, shown: bool) void {
    if (!shown) {
        self.closeSearch();
        self.cancelDetails();
        unrefTextures(&self.preloaded);
        self.shownListing().releaseTransients();
    }
    c.gtk_widget_set_visible(cast(*c.GtkWidget, self.view_btn), @intFromBool(shown and self.listing()));
}

/// Show recent documents or the collection, as the header's switch says
pub fn setView(self: *StartPage, view: settings.StartView) void {
    if (self.view == view) return;
    self.view = view;
    settings.setStartView(view);
    self.showView();
}

fn showView(self: *StartPage) void {
    switch (self.view) {
        .collection => {
            self.recents_list.syncViewModel();
            c.gtk_stack_set_visible_child_name(self.root, "collection");
            self.collection.shown();
        },
        .recents => {
            self.collection.syncViewModel();
            self.recents_list.syncViewModel();
            c.gtk_stack_set_visible_child_name(self.root, if (self.has_listable) "recents" else "none");
        },
    }
    self.showHeaderButtons(true);
    self.syncViewButton();
    self.showSelected();
}

/// The listing that shows: the collection's, or the recent documents'
pub fn shownListing(self: *StartPage) *Listing {
    return switch (self.view) {
        .collection => &self.collection,
        .recents => &self.recents_list,
    };
}

/// Searching the text in the recent documents
pub fn searchingText(self: *StartPage) bool {
    return self.fullTextQuery() != null;
}

/// How many times `path` holds the text searched for, if searching it; 0 until searched
pub fn textMatches(self: *StartPage, path: []const u8) ?usize {
    if (!self.searchingText()) return null;
    return self.full_text.count(path) orelse 0;
}

/// Sort the documents so, as the menu or a list's header asks
pub fn setSort(self: *StartPage, sort: Sort) void {
    c.g_action_change_state(cast(*c.GAction, self.sort_action), c.g_variant_new_string(@tagName(sort)));
}

fn syncViewButton(self: *StartPage) void {
    const list = settings.current.start_layout == .list;
    // What clicking it shows
    c.adw_split_button_set_icon_name(self.view_btn, if (list) "view-grid-symbolic" else "view-list-symbolic");
    c.gtk_widget_set_tooltip_text(cast(*c.GtkWidget, self.view_btn), if (list) tr("Show Covers") else tr("Show List"));
    const level = settings.current.cover_size;
    c.gtk_widget_set_sensitive(self.size_down_btn, @intFromBool(level > 0));
    c.gtk_widget_set_sensitive(self.size_up_btn, @intFromBool(level + 1 < settings.cover_sizes.len));
    if (self.filter != .all) {
        c.gtk_widget_add_css_class(cast(*c.GtkWidget, self.view_btn), "accent");
    } else {
        c.gtk_widget_remove_css_class(cast(*c.GtkWidget, self.view_btn), "accent");
    }
}

pub fn setLayout(self: *StartPage, layout: settings.StartLayout) void {
    if (settings.current.start_layout == layout) return;
    settings.setStartLayout(layout);
    self.collection.applyLayout();
    self.recents_list.applyLayout();
    self.syncViewButton();
    self.showSelected();
}

fn onLayoutClicked(_: *c.AdwSplitButton, userdata: ?*anyopaque) callconv(.c) void {
    const self: *StartPage = cast(*StartPage, userdata orelse return);
    self.setLayout(if (settings.current.start_layout == .list) .covers else .list);
}

fn onCoverSmaller(_: *c.GtkButton, userdata: ?*anyopaque) callconv(.c) void {
    cast(*StartPage, userdata orelse return).zoomCovers(.out);
}

fn onCoverLarger(_: *c.GtkButton, userdata: ?*anyopaque) callconv(.c) void {
    cast(*StartPage, userdata orelse return).zoomCovers(.in);
}

pub fn zoomCovers(self: *StartPage, dir: enum { in, out, reset }) void {
    const level = settings.current.cover_size;
    switch (dir) {
        .in => self.setCoverSize(level + 1),
        .out => if (level > 0) self.setCoverSize(level - 1),
        .reset => self.setCoverSize(settings.default_cover_size),
    }
}

fn setCoverSize(self: *StartPage, level: u8) void {
    const clamped = @min(level, settings.cover_sizes.len - 1);
    if (clamped == settings.current.cover_size) return;
    settings.setCoverSize(clamped);
    self.collection.applyCoverSize();
    self.recents_list.applyCoverSize();
    self.syncViewButton();
}

pub fn canBrowse(self: *const StartPage, to: enum { back, forward }) bool {
    if (self.view != .collection) return false;
    return switch (to) {
        .back => self.collection.folders.back.items.len > 0,
        .forward => self.collection.folders.forward.items.len > 0,
    };
}

pub fn browse(self: *StartPage, to: enum { back, forward, up }) void {
    if (self.view != .collection) return;
    switch (to) {
        .back => self.collection.goBack(false),
        .forward => self.collection.goBack(true),
        .up => self.collection.goUp(),
    }
}

/// The recent document at `path`, if it is one
pub fn recentEntry(self: *StartPage, path: []const u8) ?recents.Entry {
    const list = self.listed orelse return null;
    return list.items.items[self.listed_at.get(path) orelse return null];
}

/// What names are searched for, if searching them; the collection searches names only
pub fn nameQuery(self: *StartPage) []const u8 {
    if (self.search_mode == null) return "";
    if (self.search_mode == .text and self.view != .collection) return "";
    return self.typed();
}

fn openPath(self: *StartPage, path: []const u8) void {
    const w = self.window();
    // The card goes as the list refreshes
    const copy = w.allocator.dupeSentinel(u8, path, 0) catch return;
    defer w.allocator.free(copy);
    if (self.coverOf(copy)) |cover| if (cover.shown(w.page_zoom.widget)) |picture| w.page_zoom.open(picture.texture, picture.rect);
    w.tabs.openFromStart(copy, .none);
    if (w.doc == null) w.page_zoom.stop();
}

/// Search names, or the text in the documents; the entry keeps what it has
pub fn openSearch(self: *StartPage, mode: SearchMode) void {
    if (!self.listing()) return;
    self.setSearchScope(if (self.view == .collection) .name else mode);
    _ = c.gtk_widget_grab_focus(cast(*c.GtkWidget, self.search_entry));
}

/// Open the start page's name search pre-filled with `query` (e.g. from GNOME Shell's LaunchSearch).
pub fn searchFor(self: *StartPage, query: [:0]const u8) void {
    const w = self.window();
    if (self.listed == null) self.refresh();
    if (self.view == .recents and !self.has_listable) {
        c.adw_toggle_group_set_active_name(w.view_switch, "collection");
    }
    self.applyNameSearch(query);

    // GNOME Shell searches both Recents and Collection, whereas the start page shows one view
    // at a time; fall back to Collection when Recents has no hits for `query`.
    if (self.view != .recents or c.g_list_model_get_n_items(self.recents_list.visible) != 0) return;
    if (library_index.cacheVersion(w.io) == 0) return;
    c.adw_toggle_group_set_active_name(w.view_switch, "collection");
    self.applyNameSearch(query);
}

fn applyNameSearch(self: *StartPage, query: [:0]const u8) void {
    const editable = cast(*c.GtkEditable, self.search_entry);
    c.gtk_editable_set_text(editable, query.ptr);
    c.gtk_editable_set_position(editable, -1);
    self.openSearch(.name);
    // GtkSearchEntry debounces "search-changed" by 150 ms; filter synchronously so callers
    // inspecting `visible` immediately see the result count for `query`.
    self.searchChanged();
}

/// Searching `mode`, the entry left as it is, focused or not
fn setSearchScope(self: *StartPage, mode: SearchMode) void {
    const changed = self.search_mode != mode;
    self.search_mode = mode;
    self.last_mode = mode;
    self.syncSearchButtons();
    const w = self.window();
    w.search.setStatus("");
    c.gtk_search_entry_set_placeholder_text(self.search_entry, if (mode == .text) tr("Search document content…") else tr("Search document names…"));
    w.showHeaderSearch(true);
    if (changed) self.searchChanged();
}

/// A key that types, with no shortcut modifier, starts a search, or goes on with the one
/// open: the entry takes it as typed there, through the input method for accents and the like
pub fn typeToSearch(self: *StartPage, keys: *c.GtkEventControllerKey, keyval: c.guint, state: c.GdkModifierType) bool {
    if (ui.hasCommandModifier(state)) return false;
    if (!self.listing() or !typesText(keyval)) return false;
    const editable = cast(*c.GtkEditable, self.search_entry);
    if (self.search_mode == null) {
        c.gtk_editable_set_text(editable, "");
        self.setSearchScope(self.last_mode);
    }
    // At the end of what's there, not selecting it to type over
    const text = c.gtk_editable_get_delegate(editable) orelse return false;
    _ = c.gtk_text_grab_focus_without_selecting(cast(*c.GtkText, text));
    c.gtk_editable_set_position(editable, -1);
    return c.gtk_event_controller_key_forward(keys, cast(*c.GtkWidget, text)) != 0;
}

/// A character but a space, which selects cards as do the arrows and Enter; or a key
/// composing one, as for an accent
fn typesText(keyval: c.guint) bool {
    const ch = c.gdk_keyval_to_unicode(keyval);
    if (ch > ' ' and ch != 0x7f) return true;
    return (keyval >= c.GDK_KEY_dead_grave and keyval <= c.GDK_KEY_dead_longsolidusoverlay) or keyval == c.GDK_KEY_Multi_key;
}

pub fn closeSearch(self: *StartPage) void {
    if (self.search_mode == null) return;
    self.search_mode = null;
    self.syncSearchButtons();
    self.window().showHeaderSearch(false);
    c.gtk_editable_set_text(cast(*c.GtkEditable, self.search_entry), "");
    self.searchChanged();
}

/// The sidebar's search button pressed while searching the text, and the toggle saying
/// what is searched
fn syncSearchButtons(self: *StartPage) void {
    self.syncing_search = true;
    defer self.syncing_search = false;
    const w = self.window();
    c.gtk_widget_set_visible(self.scope_box, @intFromBool(self.search_mode != null));
    c.gtk_widget_set_sensitive(w.search.option_checks, @intFromBool(self.search_mode != .name));
    // Unsetting one of a group sets none
    if (self.search_mode) |mode| c.gtk_check_button_set_active(if (mode == .text) self.scope_content else self.scope_names, 1);
    c.gtk_toggle_button_set_active(self.window().preview.sidebar.search_toggle, @intFromBool(self.search_mode == .text));
}

fn onScopeToggled(check: *c.GtkCheckButton, userdata: ?*anyopaque) callconv(.c) void {
    const self: *StartPage = cast(*StartPage, userdata orelse return);
    if (self.syncing_search or self.search_mode == null) return;
    self.setSearchScope(if (c.gtk_check_button_get_active(check) != 0) .text else .name);
}

fn onTextSearchToggled(btn: *c.GtkToggleButton, userdata: ?*anyopaque) callconv(.c) void {
    const self: *StartPage = cast(*StartPage, userdata orelse return);
    if (self.syncing_search) return;
    if (c.gtk_toggle_button_get_active(btn) != 0) return self.openSearch(.text);
    if (self.search_mode == .text) self.closeSearch();
}

fn onSearchStop(_: *c.GtkSearchEntry, userdata: ?*anyopaque) callconv(.c) void {
    cast(*StartPage, userdata orelse return).closeSearch();
}

/// The document's search shares the entry; it's this page's while searching
fn onSearchChanged(_: *c.GtkSearchEntry, userdata: ?*anyopaque) callconv(.c) void {
    const self: *StartPage = cast(*StartPage, userdata orelse return);
    if (self.search_mode != null) self.searchChanged();
}

fn onSearchOptionChanged(_: *c.GActionGroup, _: [*:0]const u8, _: *c.GVariant, userdata: ?*anyopaque) callconv(.c) void {
    const self: *StartPage = cast(*StartPage, userdata orelse return);
    if (self.fullTextQuery() != null) self.searchChanged();
}

/// Enter opens the selected document, at its first match for a full-text search
fn onSearchActivate(_: *c.GtkSearchEntry, userdata: ?*anyopaque) callconv(.c) void {
    const self: *StartPage = cast(*StartPage, userdata orelse return);
    if (self.search_mode == null or self.selectedCount() != 1) return;
    self.openSelected();
}

fn searchChanged(self: *StartPage) void {
    self.updateFullText();
    self.relist(false);
}

fn typed(self: *StartPage) []const u8 {
    return std.mem.trim(u8, ui.textOf(self.search_entry), " \t\r\n");
}

/// What to look for inside the documents, if searching them
fn fullTextQuery(self: *StartPage) ?[]const u8 {
    if (self.search_mode != .text) return null;
    const query = self.typed();
    return if (query.len > 0) query else null;
}

/// Search the documents listed for the search bar's text, or stop
fn updateFullText(self: *StartPage) void {
    const w = self.window();
    const query = self.fullTextQuery() orelse {
        self.full_text.clear();
        w.preview.setQuery(null, .{});
        self.updateSearchStatus();
        return;
    };
    const list = self.listed orelse return;
    var paths: [recents.max][:0]const u8 = undefined;
    var n: usize = 0;
    for (list.items.items, 0..) |e, i| {
        if (!self.present[i]) continue;
        const row = self.recents_list.rowAt(e.path) orelse continue;
        if (!row.passes(self.filter)) continue;
        paths[n] = e.path;
        n += 1;
    }
    const options = w.search.searchOptions();
    self.full_text.start(paths[0..n], query, options) catch self.full_text.clear();
    w.preview.setQuery(query, options);
    self.updateSearchStatus();
}

fn onFullTextUpdate(userdata: ?*anyopaque) void {
    const self: *StartPage = cast(*StartPage, userdata orelse return);
    self.recents_list.refilter();
    self.recents_list.recaption();
    self.updateSearchStatus();
}

fn updateSearchStatus(self: *StartPage) void {
    var buf: [128]u8 = undefined;
    const text: [*:0]const u8 = blk: {
        if (self.fullTextQuery() == null) break :blk "";
        if (self.full_text.invalid) break :blk tr("Invalid pattern");
        const p = self.full_text.progress();
        if (self.full_text.running()) {
            break :blk i18n.print(&buf, tr("Searching %d of %d…"), .{ @as(c_int, @intCast(@min(p.searched + 1, p.total))), @as(c_int, @intCast(p.total)) }).ptr;
        }
        if (p.failed > 0) {
            break :blk i18n.print(&buf, i18n.trn("%d document couldn't be searched", "%d documents couldn't be searched", p.failed), .{@as(c_int, @intCast(p.failed))}).ptr;
        }
        break :blk "";
    };
    c.gtk_label_set_text(self.search_status, text);
    c.gtk_widget_set_visible(cast(*c.GtkWidget, self.search_status), @intFromBool(text[0] != 0));
}

/// No search, and all documents shown
pub fn resetFilters(self: *StartPage) void {
    self.closeSearch();
    // Lists them again
    c.g_action_change_state(cast(*c.GAction, self.filter_action), c.g_variant_new_string("all"));
}

fn onFilterChanged(action: *c.GSimpleAction, value: ?*c.GVariant, userdata: ?*anyopaque) callconv(.c) void {
    const self: *StartPage = cast(*StartPage, userdata orelse return);
    const v = value orelse return;
    const name = std.mem.span(c.g_variant_get_string(v, null));
    self.filter = std.meta.stringToEnum(Filter, name) orelse .all;
    c.g_simple_action_set_state(action, v);
    self.syncViewButton();
    self.searchChanged();
}

fn onSortChanged(action: *c.GSimpleAction, value: ?*c.GVariant, userdata: ?*anyopaque) callconv(.c) void {
    const self: *StartPage = cast(*StartPage, userdata orelse return);
    const v = value orelse return;
    const name = std.mem.span(c.g_variant_get_string(v, null));
    self.sort = std.meta.stringToEnum(Sort, name) orelse .recent;
    c.g_simple_action_set_state(action, v);
    self.relist(true);
}

pub fn deinit(self: *StartPage) void {
    self.cancelRefresh();
    unrefTextures(&self.preloaded);
    self.cancelDetails();
    if (self.unreadable) |u| self.window().allocator.free(u);
    self.details.deinit();
    self.collection.deinit();
    self.recents_list.deinit();
    self.full_text.deinit();
    self.listed_at.deinit(self.window().allocator);
    if (self.listed) |*l| l.deinit();
    self.listed = null;
}

fn cancelRefresh(self: *StartPage) void {
    self.refresh_pending = false;
    if (self.refreshing) |t| {
        self.refreshing = null;
        t.cancel();
    }
}

fn cancelDetailsTimer(self: *StartPage) void {
    ui.removeSource(&self.details_settle_timer);
    if (self.details_pending_path) |p| {
        self.window().allocator.free(p);
        self.details_pending_path = null;
    }
}

fn cancelDetails(self: *StartPage) void {
    self.cancelDetailsTimer();
    if (self.reading) |t| {
        self.reading = null;
        t.cancel();
    }
}

fn unrefTextures(textures: *[recents.max]?*c.GdkTexture) void {
    for (textures) |texture| if (texture) |t| c.g_object_unref(t);
    textures.* = @splat(null);
}

/// Remove and return a pre-decoded cover texture for `path`, if available (caller owns ref).
pub fn takePreloadedCover(self: *StartPage, path: []const u8) ?*c.GdkTexture {
    const i = self.listed_at.get(path) orelse return null;
    defer self.preloaded[i] = null;
    return self.preloaded[i];
}

/// True while an async refresh is in flight or completed recently enough to debounce focus refreshes.
pub fn recentlyRefreshed(self: *StartPage) bool {
    if (self.refreshing != null) return true;
    const now = std.Io.Clock.awake.now(self.window().io).toMicroseconds();
    return now - self.last_refresh_us < REFRESH_DEBOUNCE_US;
}

fn refreshJob(self: *StartPage, allocator: std.mem.Allocator, predecode: bool) RefreshJob {
    return .{
        .allocator = allocator,
        .io = self.window().io,
        .owner = self,
        .prev = if (self.listed) |l| blk: {
            const paths = dupePaths(allocator, l.items.items) catch break :blk null;
            break :blk .{ .paths = paths, .files_stamp = self.files_stamp, .listed_stamp = self.listed_stamp };
        } else null,
        .predecode = predecode,
    };
}

fn dupePaths(allocator: std.mem.Allocator, entries: []const recents.Entry) ![][:0]u8 {
    var paths: std.ArrayList([:0]u8) = try .initCapacity(allocator, entries.len);
    errdefer {
        for (paths.items) |p| allocator.free(p);
        paths.deinit(allocator);
    }
    for (entries) |e| paths.appendAssumeCapacity(try allocator.dupeSentinel(u8, e.path, 0));
    return paths.toOwnedSlice(allocator);
}

/// Refresh recents on a background worker thread, pre-decoding the covers their grid is about to show.
pub fn refreshAsync(self: *StartPage) void {
    if (self.refreshing != null) {
        self.refresh_pending = true;
        return;
    }
    self.refresh_pending = false;
    const alloc = std.heap.c_allocator;
    var job = self.refreshJob(alloc, self.view == .recents and settings.current.start_layout == .covers);
    self.refreshing = RefreshTask.start(alloc, job.io, job, .{
        .work = RefreshJob.work,
        .on_done = RefreshJob.done,
        .deinit = RefreshJob.deinit,
    }) catch {
        RefreshJob.deinit(alloc, &job);
        self.refresh();
        return;
    };
}

/// List the documents still on disk
pub fn refresh(self: *StartPage) void {
    self.cancelRefresh();
    const alloc = std.heap.c_allocator;
    var job = self.refreshJob(alloc, false);
    defer RefreshJob.deinit(alloc, &job);
    const never_canceled: std.atomic.Value(bool) = .init(false);
    job.work(&never_canceled);
    self.applyRefresh(&job);
}

/// Show what `job` read, taking its list and textures if they changed
fn applyRefresh(self: *StartPage, job: *RefreshJob) void {
    const w = self.window();
    self.last_refresh_us = std.Io.Clock.awake.now(w.io).toMicroseconds();
    const list = job.list orelse return self.showSelected();
    self.files_stamp = job.files_stamp;
    if (self.listed != null and job.listed_stamp == self.listed_stamp) return self.showSelected();
    job.list = null;
    self.listed_stamp = job.listed_stamp;
    if (self.listed) |*old| old.deinit();
    self.listed = list;
    self.present = job.present;
    self.stamps = job.stamps;
    unrefTextures(&self.preloaded);
    self.preloaded = job.textures;
    job.textures = @splat(null);
    const entries = list.items.items;
    self.listed_at.clearRetainingCapacity();
    for (entries, 0..) |e, i| self.listed_at.put(w.allocator, e.path, @intCast(i)) catch {};
    self.has_listable = std.mem.findScalar(bool, self.present[0..entries.len], true) != null;
    self.listRecents();
    self.searchChanged();
}

/// The recent documents still on disk, to the list layout
fn listRecents(self: *StartPage) void {
    const list = self.listed orelse return;
    const a = self.window().allocator;
    var paths: std.ArrayList([:0]const u8) = .empty;
    defer paths.deinit(a);
    var stamps: std.ArrayList(ui.FileStamp) = .empty;
    defer stamps.deinit(a);
    for (list.items.items, self.present[0..list.items.items.len], self.stamps[0..list.items.items.len]) |e, present, s| {
        if (present) {
            paths.append(a, e.path) catch {};
            stamps.append(a, s) catch {};
        }
    }
    self.recents_list.setPaths(paths.items, stamps.items);
    self.collection.rebindAll();
}

/// Filtered and searched again, as the controls say, and sorted if `sort`
fn relist(self: *StartPage, sort: bool) void {
    for ([_]*Listing{ &self.recents_list, &self.collection }) |l| if (sort) l.resort() else l.refilter();
    const query = if (self.search_mode == .name) self.typed() else "";
    c.gtk_widget_set_visible(self.recents_list.search_content_btn, @intFromBool(query.len > 0));
    switch (self.view) {
        .collection => {
            c.gtk_stack_set_visible_child_name(self.root, "collection");
            self.collection.shown();
        },
        .recents => {
            c.gtk_stack_set_visible_child_name(self.root, if (self.has_listable) "recents" else "none");
            if (!self.has_listable) {
                self.closeSearch();
                self.details.showNone(false);
            }
        },
    }
}

fn probeExists(io: std.Io, paths: []const [:0]u8, present: []bool, cancel_flag: *const std.atomic.Value(bool)) bool {
    const Check = struct {
        fn run(check_io: std.Io, path: [:0]const u8, out: *bool, cancel: *const std.atomic.Value(bool)) void {
            if (cancel.load(.acquire)) return;
            out.* = ui.exists(check_io, path);
        }
    };
    var group: std.Io.Group = .init;
    defer group.cancel(io);
    for (paths, present) |p, *out| group.async(io, Check.run, .{ io, p, out, cancel_flag });
    group.await(io) catch return false;
    return !cancel_flag.load(.acquire);
}

fn probeEntries(
    io: std.Io,
    entries: []const recents.Entry,
    present: []bool,
    stamps: []ui.FileStamp,
    entry_stamps: []u64,
    cancel_flag: *const std.atomic.Value(bool),
) bool {
    const Probe = struct {
        fn run(
            probe_io: std.Io,
            e: recents.Entry,
            present_out: *bool,
            stamp_out: *ui.FileStamp,
            entry_stamp_out: *u64,
            cancel: *const std.atomic.Value(bool),
        ) void {
            if (cancel.load(.acquire)) return;
            stamp_out.* = ui.fileStamp(probe_io, e.path) orelse return;
            present_out.* = true;
            entry_stamp_out.* = entryStamp(probe_io, e);
        }
    };
    var group: std.Io.Group = .init;
    defer group.cancel(io);
    for (entries, present, stamps, entry_stamps) |e, *p, *s, *es| group.async(io, Probe.run, .{ io, e, p, s, es, cancel_flag });
    group.await(io) catch return false;
    return !cancel_flag.load(.acquire);
}

/// Decode the covers of the first `MAX_PREDECODE` entries on disk
fn decodeCovers(
    io: std.Io,
    entries: []const recents.Entry,
    present: []const bool,
    textures: []?*c.GdkTexture,
    cancel_flag: *const std.atomic.Value(bool),
) void {
    const Decode = struct {
        fn run(decode_io: std.Io, path: [:0]const u8, out: *?*c.GdkTexture, cancel: *const std.atomic.Value(bool)) void {
            if (cancel.load(.acquire)) return;
            out.* = covers.loadIo(decode_io, path, .cover);
        }
    };
    var group: std.Io.Group = .init;
    defer group.cancel(io);
    var left: usize = MAX_PREDECODE;
    for (entries, present, textures) |e, on_disk, *out| {
        if (!on_disk) continue;
        if (left == 0) break;
        left -= 1;
        group.async(io, Decode.run, .{ io, e.path, out, cancel_flag });
    }
    group.await(io) catch {};
}

fn combineEntryStamps(present: []const bool, entry_stamps: []const u64) u64 {
    var shown: std.hash.Wyhash = .init(0);
    for (present, entry_stamps) |is_present, est| {
        if (is_present) shown.update(std.mem.asBytes(&est));
    }
    return shown.final();
}

/// Of all that `e`'s card and details show
fn entryStamp(io: std.Io, e: recents.Entry) u64 {
    var h: std.hash.Wyhash = .init(0);
    h.update(e.path);
    h.update(std.mem.asBytes(&e.page_count));
    h.update(std.mem.asBytes(&e.position.page));
    h.update(std.mem.asBytes(&e.opened));
    const annotations: u64 = e.annotations orelse std.math.maxInt(u64);
    h.update(std.mem.asBytes(&annotations));
    h.update(std.mem.asBytes(&e.locked));
    for ([_]?[:0]u8{ e.title, e.author, e.format }) |text| {
        // Its length first, so that no text runs into the next
        const t = text orelse "";
        h.update(std.mem.asBytes(&t.len));
        h.update(t);
    }
    for ([_]covers.Picture{ .cover, .page }) |picture| h.update(std.mem.asBytes(&covers.version(io, e.path, picture)));
    return h.final();
}

/// Of the files the list came from, and which of its documents are on disk
fn presentStamp(present: []const bool) u64 {
    return std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(present));
}

/// Listing some, under the window's title "Recent Documents"
pub fn listing(self: *StartPage) bool {
    return self.view == .collection or self.has_listable;
}

/// Select the card of `path`, if listed
pub fn select(self: *StartPage, path: []const u8) void {
    self.shownListing().select(path);
}

/// The selected card's details, or batch actions when multiple cards are selected
pub fn showSelected(self: *StartPage) void {
    self.showSelectedIn(self.shownListing());
}

/// As `showSelected`, of a list's: a recent document's details tell where reading stopped
fn showSelectedIn(self: *StartPage, l: *Listing) void {
    const w = self.window();
    const selected = l.selectedCount();
    const listed = c.g_list_model_get_n_items(cast(*c.GListModel, l.store)) > 0;
    if (selected == 0) {
        w.preview.want(null, 0);
        return self.details.showNone(listed);
    }
    if (l.selectedFolder()) |f| {
        w.preview.want(null, 0);
        return self.details.showFolder(f);
    }
    if (selected > 1) {
        w.preview.want(null, 0);
        var all = l.selectedPaths(w.allocator, false);
        defer all.deinit(w.allocator);
        var pdfs: usize = 0;
        for (all.items) |p| pdfs += @intFromBool(if (l.rowAt(p)) |row| row.pdf else false);
        return self.details.showMulti(all.items.len, pdfs);
    }
    const row = l.selectedRow() orelse return self.details.showNone(listed);
    var entry: recents.Entry = self.recentEntry(row.path) orelse .{
        .path = @constCast(row.path),
        .page_count = row.pages,
        .position = .{},
        .locked = row.locked,
    };
    // What the file says, over what was kept when last opened
    entry.title = @constCast(if (row.title.ptr == ui.basename(row.path).ptr) entry.title else row.title);
    entry.author = @constCast(row.author);
    entry.format = @constCast(row.format);
    const known_stamp: ?ui.FileStamp = if (self.listed_at.get(row.path)) |idx| self.stamps[idx] else null;
    self.details.show(entry, known_stamp);
    self.showEditable(row.path);
    w.preview.want(row.path, entry.position.page);
}

/// Called when the start-page preview sidebar becomes visible so deferred metadata loads.
pub fn sidebarShown(self: *StartPage) void {
    const row = self.shownListing().selectedRow() orelse return;
    self.showEditable(row.path);
}

/// What `path` says of itself, to change in the sidebar: as the collection read it, else
/// read in the background after settling while the sidebar is visible.
fn showEditable(self: *StartPage, path: []const u8) void {
    if (library_index.get(path)) |item| if (item.probed) {
        self.cancelDetailsTimer();
        return self.details.showEditable(path, item.details);
    };
    if (!library.writableByName(path)) {
        self.cancelDetailsTimer();
        return self.details.showEditable(path, null);
    }
    if (self.details.showsEditable(path)) return;
    if (self.unreadable) |u| if (std.mem.eql(u8, u, path)) return self.details.showEditable(path, null);
    if (self.reading) |t| {
        if (std.mem.eql(u8, t.state().path, path)) return;
        self.reading = null;
        t.cancel();
    }
    self.details.showEditable(path, null);
    const w = self.window();
    if (!w.preview.sidebar.visible) {
        self.cancelDetailsTimer();
        return;
    }
    if (self.details_pending_path) |p| if (std.mem.eql(u8, p, path)) return;
    self.cancelDetailsTimer();
    self.details_pending_path = w.allocator.dupeSentinel(u8, path, 0) catch return;
    self.details_settle_timer = c.g_timeout_add(DETAILS_SETTLE_MS, &onDetailsSettled, self);
}

fn onDetailsSettled(userdata: ?*anyopaque) callconv(.c) c.gboolean {
    const self: *StartPage = cast(*StartPage, userdata orelse return c.G_SOURCE_REMOVE);
    self.details_settle_timer = 0;
    const w = self.window();
    const path = self.details_pending_path orelse return c.G_SOURCE_REMOVE;
    self.details_pending_path = null;
    if (!w.preview.sidebar.visible) {
        w.allocator.free(path);
        return c.G_SOURCE_REMOVE;
    }
    self.reading = DetailsTask.start(std.heap.c_allocator, w.io, .{
        .allocator = w.allocator,
        .io = w.io,
        .path = path,
        .owner = self,
    }, .{
        .work = DetailsRead.work,
        .on_done = DetailsRead.done,
        .deinit = DetailsRead.deinit,
    }) catch {
        w.allocator.free(path);
        return c.G_SOURCE_REMOVE;
    };
    return c.G_SOURCE_REMOVE;
}

fn selectedCount(self: *StartPage) usize {
    return self.shownListing().selectedCount();
}

fn addCardActions(self: *StartPage) void {
    const group = c.g_simple_action_group_new().?;
    defer c.g_object_unref(group);
    inline for (.{
        .{ "open", openSelected },
        .{ "present", presentSelected },
        .{ "open-location", openSelectedLocation },
        .{ "remove", removeSelected },
        .{ "edit-details", editSelectedDetails },
        .{ "rename", renameSelected },
        .{ "show-folder", showSelectedFolder },
    }) |a| menus.addAction(cast(*c.GActionMap, group), a[0], StartPage, self, a[1]);
    c.gtk_widget_insert_action_group(self.collection.root, "card", cast(*c.GActionGroup, group));
    c.gtk_widget_insert_action_group(self.recents_list.root, "card", cast(*c.GActionGroup, group));
}

fn openSelectedLocation(self: *StartPage) void {
    const a = self.window().allocator;
    var paths = self.selectedPaths(a, false);
    defer paths.deinit(a);
    if (paths.items.len != 1) return;
    const path = paths.items[0];
    ui.showInFolder(cast(*c.GtkWindow, self.window().window), path.ptr);
}

/// The menu for the selected documents: opening, the tools that fit them, changing their
/// details, and forgetting them
fn selectionMenu(self: *StartPage) ?*c.GMenu {
    const a = self.window().allocator;
    if (self.selectedCount() == 0) return null;
    const folder = self.shownListing().selectedFolder() != null;
    const one = self.selectedCount() == 1 and !folder;
    var pdfs = self.selectedPaths(a, true);
    const pdf_count = pdfs.items.len;
    pdfs.deinit(a);
    var all = self.selectedPaths(a, false);
    var writable: usize = 0;
    for (all.items) |p| writable += @intFromBool(batch_edit.isWritable(p));
    const total = all.items.len;
    all.deinit(a);

    const root = c.g_menu_new().?;
    if (one and self.selectedLooksLikeSlides()) {
        menus.appendSection(root, &.{
            .{ i18n.mark("_Open"), "card.open" },
            .{ i18n.mark("_Present"), "card.present" },
        });
    } else if (one or folder) {
        menus.appendSection(root, &.{.{ i18n.mark("_Open"), "card.open" }});
    }
    if (folder) menus.appendSection(root, &.{.{ i18n.mark("Open in File _Manager"), "card.show-folder" }});
    if (total == 0) return root;

    menus.syncOcrActions(self.window().window);
    menus.appendToolsSubmenu(root, .{ .files = .{ .total = total, .pdfs = pdf_count } });

    if (writable > 1) {
        menus.appendSection(root, &.{ .{ i18n.mark("_Edit Details…"), "card.edit-details" }, .{ i18n.mark("Re_name From Details…"), "card.rename" } });
    } else menus.appendSection(root, &.{.{ i18n.mark("Re_name From Details…"), "card.rename" }});
    if (one) menus.appendSection(root, &.{.{ i18n.mark("Open File _Location"), "card.open-location" }});
    if (self.view == .recents) menus.appendSection(root, &.{.{ i18n.mark("_Remove From Recent"), "card.remove" }});
    return root;
}

/// The menu for the selected documents of list `l`, at `x`, `y` in `view`; over `card`,
/// if a card with a cover
pub fn showListMenu(self: *StartPage, l: *Listing, view: *c.GtkWidget, x: f64, y: f64, card: ?*c.GtkWidget) void {
    const root = self.selectionMenu() orelse return;
    const src: c.graphene_point_t = .{ .x = @floatCast(x), .y = @floatCast(y) };
    var dst = src;
    _ = c.gtk_widget_compute_point(view, l.root, &src, &dst);
    const popover = menus.popupMenuAt(l.root, root, dst.x, dst.y);
    // Its cover open while the menu is up, as the pointer leaves the card for the menu
    const w = card orelse return;
    const cover = coverOfCard(w) orelse return;
    cover.held = true;
    cover.swing(true, c.ADW_EASE_OUT_CUBIC);
    // Kept, should the card go while the menu is up
    ui.connect(popover, "closed", &onCardMenuClosed, c.g_object_ref(w));
}

fn renameSelected(self: *StartPage) void {
    const w = self.window();
    var paths = self.selectedPaths(w.allocator, false);
    defer paths.deinit(w.allocator);
    rename.show(w, @ptrCast(paths.items));
}

fn editSelectedDetails(self: *StartPage) void {
    const w = self.window();
    var paths = self.selectedPaths(w.allocator, false);
    defer paths.deinit(w.allocator);
    batch_edit.show(w, @ptrCast(paths.items));
}

/// Open the selected card's document, as if activated
pub fn openSelected(self: *StartPage) void {
    const l = self.shownListing();
    if (l.selectedFolder()) |f| return l.goTo(f.path);
    const row = l.selectedRow() orelse return;
    self.openDocument(row.path);
}

fn selectedLooksLikeSlides(self: *StartPage) bool {
    const row = self.shownListing().selectedRow() orelse return false;
    if (self.coverOf(row.path)) |cover| {
        return c.gdk_texture_get_width(cover.cover) > c.gdk_texture_get_height(cover.cover);
    }
    const sz = covers.dimensions(self.window().io, row.path) orelse return false;
    return sz.w > sz.h;
}

pub fn presentSelected(self: *StartPage) void {
    const l = self.shownListing();
    if (l.selectedFolder() != null) return;
    const row = l.selectedRow() orelse return;
    const w = self.window();
    const copy = w.allocator.dupeSentinel(u8, row.path, 0) catch return;
    defer w.allocator.free(copy);
    w.tabs.openFromStart(copy, .start_presentation);
}

pub fn showSelectedFolder(self: *StartPage) void {
    const f = self.shownListing().selectedFolder() orelse return;
    ui.launchFile(cast(*c.GtkWindow, self.window().window), f.path.ptr);
}

/// Forget the selected documents; the one after them takes their place
pub fn removeSelected(self: *StartPage) void {
    if (self.view == .collection) return;
    const allocator = self.window().allocator;
    // Borrowed from the list, which keeps them until the refresh
    var paths = self.selectedPaths(allocator, false);
    defer paths.deinit(allocator);
    recents.removeMany(allocator, self.window().io, @ptrCast(paths.items));
    Window.refreshRecents();
}

fn captionLabel(text: [*:0]const u8) *c.GtkWidget {
    const label = c.gtk_label_new(text);
    c.gtk_widget_add_css_class(label, "caption");
    c.gtk_widget_add_css_class(label, "dim-label");
    return label;
}

/// The menu gone, its card's cover follows the pointer again
fn onCardMenuClosed(_: *c.GtkPopover, userdata: ?*anyopaque) callconv(.c) void {
    const card: *c.GtkWidget = cast(*c.GtkWidget, userdata orelse return);
    defer c.g_object_unref(card);
    const cover = coverOfCard(card) orelse return;
    cover.held = false;
    // Still over it, the pointer's next move says where; else it shuts
    const over = c.gtk_widget_get_parent(card) != null and pointerOver(cover.widget);
    if (!over) cover.swing(false, c.ADW_EASE_OUT_CUBIC);
}

/// The pointer is over `widget`
fn pointerOver(widget: *c.GtkWidget) bool {
    const native = c.gtk_widget_get_native(widget) orelse return false;
    const surface = c.gtk_native_get_surface(native) orelse return false;
    const display = c.gtk_widget_get_display(widget);
    const seat = c.gdk_display_get_default_seat(display) orelse return false;
    const pointer = c.gdk_seat_get_pointer(seat) orelse return false;
    var sx: f64 = 0;
    var sy: f64 = 0;
    if (c.gdk_surface_get_device_position(surface, pointer, &sx, &sy, null) == 0) return false;
    // Surface to widget coordinates
    var nx: f64 = 0;
    var ny: f64 = 0;
    c.gtk_native_get_surface_transform(native, &nx, &ny);
    const src: c.graphene_point_t = .{ .x = @floatCast(sx - nx), .y = @floatCast(sy - ny) };
    var dst: c.graphene_point_t = undefined;
    if (c.gtk_widget_compute_point(cast(*c.GtkWidget, native), widget, &src, &dst) == 0) return false;
    return c.gtk_widget_contains(widget, dst.x, dst.y) != 0;
}

const coverOfCard = Listing.coverOfCard;

fn coverOf(self: *StartPage, path: []const u8) ?*Cover {
    return self.shownListing().coverOf(path);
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

/// Open `path`, activated; searching its text, at the first match, the search going on
pub fn openDocument(self: *StartPage, path: []const u8) void {
    const w = self.window();
    if (self.searchingText() and w.preview.matchesIn(path) > 0) return w.preview.openAtFirstMatch();
    self.openPath(path);
}
