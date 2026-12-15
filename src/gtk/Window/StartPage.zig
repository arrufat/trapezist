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
const menus = @import("../menus.zig");
const i18n = @import("../i18n.zig");
const tr = i18n.tr;
const cast = ui.cast;

/// Cards hold the path of their document under this key
const PATH_KEY = "tpz-path";
/// and their cover under this one, unless a placeholder stands for it
const COVER_KEY = "tpz-cover";
/// and the labels for where reading stopped, if any, and for its full-text matches
const PAGE_KEY = "tpz-page-label";
const MATCHES_KEY = "tpz-matches-label";
const shown_max = 24;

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
/// The recent documents as a list, in the list layout
recents_list: Listing,
/// Recent documents or the collection
view: settings.StartView = .recents,
/// Switches between "grid" and "no-matches" inside "recents"
recents_stack: *c.GtkStack,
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
/// Set while the grid is built again, to leave its selection changes be
rebuilding: bool = false,
/// Start page header controls (packed into the window's header bar)
open_header_btn: *c.GtkWidget,
/// Covers or list, and the menu of size, sort and filter
view_btn: *c.AdwSplitButton,
group_action: *c.GSimpleAction,
size_down_btn: *c.GtkWidget,
size_up_btn: *c.GtkWidget,
reset_filter_btn: *c.GtkWidget,
/// Nothing named so: look in the content instead
search_content_btn: *c.GtkWidget,
filter_action: *c.GSimpleAction,
sort_action: *c.GSimpleAction,
scrolled: *c.GtkWidget,
/// Transparent overlay over `scrolled` that draws the rubberband selection rectangle
band_canvas: *c.GtkWidget,
grid: *c.GtkFlowBox,
/// Runs Open Document, nothing listed; once some are, the header bar and main menu have it
open_button: *c.GtkWidget,
/// The selected card's, in the window's sidebar
details: Details,
/// As last read, for the cards' details
listed: ?recents.List = null,
/// What the cards show of `listed`, to leave them be while it stays the same
listed_stamp: u64 = 0,
/// Of the files `listed` came from, and which listed documents were on disk
files_stamp: u64 = 0,
has_listable: bool = false,
/// Per entry of `listed`
slots: [recents.max]Slot = @splat(.{}),
filter: Filter = .all,
sort: Sort = .recent,
/// Rubberband drag on empty space (same style as Organize Pages)
band_active: bool = false,
band_start_x: f64 = 0,
band_start_y: f64 = 0,
band_cur_x: f64 = 0,
band_cur_y: f64 = 0,
/// Selected as the drag began with Ctrl, staying so
band_base: std.StaticBitSet(recents.max) = .empty,

const Slot = struct {
    /// Its document was there as listed
    present: bool = false,
    /// Of all its card and details show
    stamp: u64 = 0,
    /// As first shown, owned; kept while searching, filtering and sorting, which only show
    /// others, and while the entry stays as it was
    card: ?*c.GtkWidget = null,
    /// Its file's size and time, as first sorted by them
    size: ?u64 = null,
    time: ?i64 = null,

    fn deinit(slot: *Slot) void {
        if (slot.card) |w| c.g_object_unref(w);
        slot.* = .{};
    }
};

pub fn window(self: *StartPage) *Window {
    return @alignCast(@fieldParentPtr("start_page", self));
}

pub fn create() StartPage {
    const root: *c.GtkStack = cast(*c.GtkStack, c.gtk_stack_new());

    // Nothing opened yet
    const none: *c.AdwStatusPage = cast(*c.AdwStatusPage, c.adw_status_page_new());
    c.adw_status_page_set_title(none, tr("Open a Document"));
    c.adw_status_page_set_description(none, tr("Drop a PDF, ebook or comic here"));
    const none_open = openButton();
    c.adw_status_page_set_child(none, none_open);
    _ = c.gtk_stack_add_named(root, cast(*c.GtkWidget, none), "none");

    // Recent documents
    const grid: *c.GtkFlowBox = cast(*c.GtkFlowBox, c.gtk_flow_box_new());
    c.gtk_widget_add_css_class(cast(*c.GtkWidget, grid), "tpz-recents");
    // Single click selects; Ctrl/Shift+click or rubberband drag selects multiple; double click or Enter opens
    c.gtk_flow_box_set_selection_mode(grid, c.GTK_SELECTION_MULTIPLE);
    c.gtk_flow_box_set_activate_on_single_click(grid, 0);
    c.gtk_flow_box_set_homogeneous(grid, 1);
    c.gtk_flow_box_set_min_children_per_line(grid, 1);
    c.gtk_flow_box_set_max_children_per_line(grid, 20);
    c.gtk_flow_box_set_column_spacing(grid, 12);
    c.gtk_flow_box_set_row_spacing(grid, 24);
    // In the middle, whatever the window's width leaves to either side
    c.gtk_widget_set_halign(cast(*c.GtkWidget, grid), c.GTK_ALIGN_CENTER);
    c.gtk_widget_set_valign(cast(*c.GtkWidget, grid), c.GTK_ALIGN_START);
    c.gtk_widget_set_margin_top(cast(*c.GtkWidget, grid), 24);
    c.gtk_widget_set_margin_bottom(cast(*c.GtkWidget, grid), 24);
    c.gtk_widget_set_margin_start(cast(*c.GtkWidget, grid), 24);
    c.gtk_widget_set_margin_end(cast(*c.GtkWidget, grid), 24);

    const scrolled = c.gtk_scrolled_window_new();
    c.gtk_scrolled_window_set_policy(cast(*c.GtkScrolledWindow, scrolled), c.GTK_POLICY_NEVER, c.GTK_POLICY_AUTOMATIC);
    c.gtk_scrolled_window_set_child(cast(*c.GtkScrolledWindow, scrolled), cast(*c.GtkWidget, grid));
    c.gtk_widget_set_vexpand(scrolled, 1);

    const band_overlay: *c.GtkOverlay = cast(*c.GtkOverlay, c.gtk_overlay_new());
    c.gtk_overlay_set_child(band_overlay, scrolled);
    const band_canvas = c.gtk_drawing_area_new();
    c.gtk_widget_set_can_target(band_canvas, 0);
    c.gtk_widget_set_hexpand(band_canvas, 1);
    c.gtk_widget_set_vexpand(band_canvas, 1);
    c.gtk_overlay_add_overlay(band_overlay, band_canvas);

    const no_matches: *c.AdwStatusPage = cast(*c.AdwStatusPage, c.adw_status_page_new());
    c.adw_status_page_set_icon_name(no_matches, "edit-find-symbolic");
    c.adw_status_page_set_title(no_matches, tr("No Matching Documents"));
    c.adw_status_page_set_description(no_matches, tr("Try a different search or filter"));
    const reset_filter_btn = c.gtk_button_new_with_mnemonic(tr("_Reset Filters"));
    c.gtk_widget_add_css_class(reset_filter_btn, "pill");
    const search_content_btn = c.gtk_button_new_with_mnemonic(tr("Search _Content"));
    c.gtk_widget_add_css_class(search_content_btn, "pill");
    c.gtk_widget_add_css_class(search_content_btn, "suggested-action");
    c.gtk_widget_set_visible(search_content_btn, 0);
    const no_matches_btns = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 12);
    c.gtk_widget_set_halign(no_matches_btns, c.GTK_ALIGN_CENTER);
    c.gtk_box_append(cast(*c.GtkBox, no_matches_btns), search_content_btn);
    c.gtk_box_append(cast(*c.GtkBox, no_matches_btns), reset_filter_btn);
    c.adw_status_page_set_child(no_matches, no_matches_btns);

    const recents_stack: *c.GtkStack = cast(*c.GtkStack, c.gtk_stack_new());
    c.gtk_widget_set_vexpand(cast(*c.GtkWidget, recents_stack), 1);
    _ = c.gtk_stack_add_named(recents_stack, cast(*c.GtkWidget, band_overlay), "grid");
    _ = c.gtk_stack_add_named(recents_stack, cast(*c.GtkWidget, no_matches), "no-matches");
    c.gtk_stack_set_visible_child_name(recents_stack, "grid");

    const search_status = cast(*c.GtkLabel, captionLabel(""));
    c.gtk_widget_set_margin_top(cast(*c.GtkWidget, search_status), 6);
    c.gtk_widget_set_visible(cast(*c.GtkWidget, search_status), 0);

    const recents_box = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 0);
    c.gtk_box_append(cast(*c.GtkBox, recents_box), cast(*c.GtkWidget, search_status));
    c.gtk_box_append(cast(*c.GtkBox, recents_box), cast(*c.GtkWidget, recents_stack));
    _ = c.gtk_stack_add_named(root, recents_box, "recents");
    const recents_list = Listing.create(.recents);
    _ = c.gtk_stack_add_named(recents_stack, recents_list.root, "list");
    const collection_view = Listing.create(.collection);
    _ = c.gtk_stack_add_named(root, collection_view.root, "collection");

    // Header bar controls for the start page
    // Search In: Names or Content, as radio buttons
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

    const open_header_btn = ui.iconButton("document-open-symbolic", tr("Open Document…"), &.{});

    // As Files has it: the layout toggled by the button, the rest in its menu
    const view_menu = createViewMenu();
    defer c.g_object_unref(view_menu);
    const view_btn: *c.AdwSplitButton = cast(*c.AdwSplitButton, c.adw_split_button_new());
    c.adw_split_button_set_dropdown_tooltip(view_btn, tr("View Options"));
    const popover = c.gtk_popover_menu_new_from_model(cast(*c.GMenuModel, view_menu)).?;
    c.adw_split_button_set_popover(view_btn, cast(*c.GtkPopover, popover));
    // Icon Size: smaller and larger, as in Files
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
    const group_action = c.g_simple_action_new_stateful("group-by-folder", null, c.g_variant_new_boolean(@intFromBool(settings.current.group_by_folder))).?;
    c.g_action_map_add_action(cast(*c.GActionMap, group), cast(*c.GAction, filter_action));
    c.g_action_map_add_action(cast(*c.GActionMap, group), cast(*c.GAction, sort_action));
    c.g_action_map_add_action(cast(*c.GActionMap, group), cast(*c.GAction, group_action));
    c.gtk_widget_insert_action_group(cast(*c.GtkWidget, view_btn), "start", cast(*c.GActionGroup, group));
    c.g_object_unref(filter_action);
    c.g_object_unref(sort_action);
    c.g_object_unref(group_action);

    c.gtk_stack_set_visible_child_name(root, "none");
    return .{
        .root = root,
        .collection = collection_view,
        .recents_list = recents_list,
        .view = settings.current.start_view,
        .recents_stack = recents_stack,
        .search_status = search_status,
        .scope_box = scope_box,
        .scope_names = cast(*c.GtkCheckButton, scope_names),
        .scope_content = cast(*c.GtkCheckButton, scope_content),
        .open_header_btn = open_header_btn,
        .view_btn = view_btn,
        .group_action = group_action,
        .size_down_btn = size_down_btn,
        .size_up_btn = size_up_btn,
        .reset_filter_btn = reset_filter_btn,
        .search_content_btn = search_content_btn,
        .filter_action = filter_action,
        .sort_action = sort_action,
        .scrolled = scrolled,
        .band_canvas = band_canvas,
        .grid = grid,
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

    const group_sec = c.g_menu_new().?;
    defer c.g_object_unref(group_sec);
    c.g_menu_append(group_sec, tr("_Group by Folder"), "start.group-by-folder");
    c.g_menu_append_section(root, null, cast(*c.GMenuModel, group_sec));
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
    ui.connect(self.grid, "child-activated", &onCardActivated, self);
    ui.connect(self.grid, "selected-children-changed", &onSelectionChanged, self);
    ui.connect(w.preview.sidebar.search_toggle, "toggled", &onTextSearchToggled, self);
    self.search_entry = w.header_search.entry;
    // Atop the search options
    c.gtk_box_prepend(w.header_search.options_box, self.scope_box);
    ui.connect(self.scope_content, "toggled", &onScopeToggled, self);
    ui.connect(self.search_entry, "search-changed", &onSearchChanged, self);
    ui.connect(self.search_entry, "activate", &onSearchActivate, self);
    ui.connect(self.search_entry, "stop-search", &onSearchStop, self);
    // Shared by the document's search and the preview's
    ui.connect(w.header_search.options, "action-state-changed", &onSearchOptionChanged, self);
    ui.connect(self.reset_filter_btn, "clicked", &onResetFilters, self);
    ui.connect(self.search_content_btn, "clicked", &onSearchContent, self);
    ui.connect(self.filter_action, "change-state", &onFilterChanged, self);
    ui.connect(self.sort_action, "change-state", &onSortChanged, self);
    c.gtk_drawing_area_set_draw_func(cast(*c.GtkDrawingArea, self.band_canvas), &onBandDraw, self, null);
    // Before the flow box, whose own gestures take the drag otherwise
    const band = ui.onDrag(self.scrolled, 1, &onBandBegin, &onBandUpdate, &onBandEnd, self);
    c.gtk_event_controller_set_propagation_phase(cast(*c.GtkEventController, band), c.GTK_PHASE_CAPTURE);
    // Its keys are the grid's own
    ui.onContextMenu(cast(*c.GtkWidget, self.grid), StartPage, self, .{ .show = cardMenuAt });
    self.addCardActions();
    const keys = c.gtk_event_controller_key_new().?;
    ui.connect(keys, "key-pressed", &onGridKey, self);
    c.gtk_widget_add_controller(cast(*c.GtkWidget, self.grid), keys);
    ui.connect(self.view_btn, "clicked", &onLayoutClicked, self);
    ui.connect(self.group_action, "change-state", &onGroupChanged, self);
    ui.connect(self.size_down_btn, "clicked", &onCoverSmaller, self);
    ui.connect(self.size_up_btn, "clicked", &onCoverLarger, self);
    self.details.connect();
    self.collection.connect(self);
    self.recents_list.connect(self);
    self.syncViewButton();
}

fn onBandBegin(gesture: *c.GtkGestureDrag, x: f64, y: f64, userdata: ?*anyopaque) callconv(.c) void {
    const self: *StartPage = cast(*StartPage, userdata orelse return);
    // Only rubberband when starting on empty space; a card keeps its clicks and drags
    if (c.gtk_widget_pick(self.scrolled, x, y, c.GTK_PICK_DEFAULT)) |hit| {
        if (c.gtk_widget_get_ancestor(hit, c.gtk_flow_box_child_get_type()) != null) {
            _ = c.gtk_gesture_set_state(cast(*c.GtkGesture, gesture), c.GTK_EVENT_SEQUENCE_DENIED);
            return;
        }
    }
    _ = c.gtk_gesture_set_state(cast(*c.GtkGesture, gesture), c.GTK_EVENT_SEQUENCE_CLAIMED);
    const state = c.gtk_event_controller_get_current_event_state(cast(*c.GtkEventController, gesture));
    const ctrl = (state & c.GDK_CONTROL_MASK) != 0;
    self.band_base = .empty;
    if (ctrl) {
        var i: usize = 0;
        while (c.gtk_flow_box_get_child_at_index(self.grid, @intCast(i))) |child| : (i += 1) {
            self.band_base.setValue(i, c.gtk_flow_box_child_is_selected(child) != 0);
        }
    } else {
        c.gtk_flow_box_unselect_all(self.grid);
    }
    self.band_active = true;
    self.band_start_x = x;
    self.band_start_y = y;
    self.band_cur_x = x;
    self.band_cur_y = y;
    c.gtk_widget_queue_draw(self.band_canvas);
}

fn onBandUpdate(_: *c.GtkGestureDrag, dx: f64, dy: f64, userdata: ?*anyopaque) callconv(.c) void {
    const self: *StartPage = cast(*StartPage, userdata orelse return);
    if (!self.band_active) return;
    self.band_cur_x = self.band_start_x + dx;
    self.band_cur_y = self.band_start_y + dy;

    const bx0: f32 = @floatCast(@min(self.band_start_x, self.band_cur_x));
    const by0: f32 = @floatCast(@min(self.band_start_y, self.band_cur_y));
    const bx1: f32 = @floatCast(@max(self.band_start_x, self.band_cur_x));
    const by1: f32 = @floatCast(@max(self.band_start_y, self.band_cur_y));

    var i: usize = 0;
    while (c.gtk_flow_box_get_child_at_index(self.grid, @intCast(i))) |child| : (i += 1) {
        var bounds: c.graphene_rect_t = undefined;
        var hit = false;
        if (c.gtk_widget_compute_bounds(cast(*c.GtkWidget, child), self.scrolled, &bounds) != 0) {
            const cx0 = bounds.origin.x;
            const cy0 = bounds.origin.y;
            const cx1 = cx0 + bounds.size.width;
            const cy1 = cy0 + bounds.size.height;
            hit = cx0 <= bx1 and cx1 >= bx0 and cy0 <= by1 and cy1 >= by0;
        }
        const want = hit or self.band_base.isSet(i);
        const is_sel = c.gtk_flow_box_child_is_selected(child) != 0;
        if (want and !is_sel) {
            c.gtk_flow_box_select_child(self.grid, child);
        } else if (!want and is_sel) {
            c.gtk_flow_box_unselect_child(self.grid, child);
        }
    }
    c.gtk_widget_queue_draw(self.band_canvas);
}

fn onBandEnd(_: *c.GtkGestureDrag, _: f64, _: f64, userdata: ?*anyopaque) callconv(.c) void {
    const self: *StartPage = cast(*StartPage, userdata orelse return);
    if (!self.band_active) return;
    self.band_active = false;
    c.gtk_widget_queue_draw(self.band_canvas);
}

fn onBandDraw(_: [*c]c.GtkDrawingArea, cr: ?*c.cairo_t, _: c_int, _: c_int, userdata: ?*anyopaque) callconv(.c) void {
    const self: *StartPage = cast(*StartPage, userdata orelse return);
    if (!self.band_active) return;
    const ctx = cr orelse return;
    const x = @min(self.band_start_x, self.band_cur_x);
    const y = @min(self.band_start_y, self.band_cur_y);
    const w = @abs(self.band_cur_x - self.band_start_x);
    const h = @abs(self.band_cur_y - self.band_start_y);
    if (w < 1.0 and h < 1.0) return;

    // Only drawn while dragging, so asked as drawn
    const accent = ui.accentColor();
    c.cairo_set_source_rgba(ctx, accent.red, accent.green, accent.blue, 0.2);
    c.cairo_rectangle(ctx, x, y, w, h);
    c.cairo_fill(ctx);

    c.cairo_set_source_rgba(ctx, accent.red, accent.green, accent.blue, 0.8);
    c.cairo_set_line_width(ctx, 1.0);
    c.cairo_rectangle(ctx, x + 0.5, y + 0.5, @max(w - 1.0, 0.0), @max(h - 1.0, 0.0));
    c.cairo_stroke(ctx);
}

pub fn selectAll(self: *StartPage) void {
    if (self.listingShown()) |l| return l.selectAll();
    c.gtk_flow_box_select_all(self.grid);
}

pub fn clearSelection(self: *StartPage) void {
    if (self.listingShown()) |l| return l.clearSelection();
    c.gtk_flow_box_unselect_all(self.grid);
}

/// Paths of the selected cards, borrowed from them; only PDFs if `pdf_only`
pub fn selectedPaths(self: *StartPage, allocator: std.mem.Allocator, pdf_only: bool) std.ArrayList([:0]const u8) {
    if (self.listingShown()) |l| return l.selectedPaths(allocator, pdf_only);
    var out: std.ArrayList([:0]const u8) = .empty;
    const list = self.listed orelse return out;
    const sel = c.gtk_flow_box_get_selected_children(self.grid) orelse return out;
    defer c.g_list_free(sel);
    var node: ?*c.GList = sel;
    while (node) |n| : (node = n.next) {
        const path = childPath(cast(*c.GtkWidget, n.data orelse continue)) orelse continue;
        if (pdf_only) {
            const i = list.find(path) orelse continue;
            if (!isPdfEntry(list.items.items[i])) continue;
        }
        out.append(allocator, path) catch break;
    }
    return out;
}

/// Its buttons in the window's header bar, while it shows and lists some
pub fn showHeaderButtons(self: *StartPage, shown: bool) void {
    if (!shown) self.closeSearch();
    const visible = @intFromBool(shown and self.listing());
    c.gtk_widget_set_visible(self.open_header_btn, visible);
    c.gtk_widget_set_visible(cast(*c.GtkWidget, self.view_btn), visible);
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
            c.gtk_stack_set_visible_child_name(self.root, "collection");
            self.collection.shown();
        },
        .recents => c.gtk_stack_set_visible_child_name(self.root, if (self.has_listable) "recents" else "none"),
    }
    self.showHeaderButtons(true);
    self.syncViewButton();
    self.showSelected();
}

/// The listing that shows, if a list view shows: the collection's, or the recent
/// documents' in the list layout
pub fn listingShown(self: *StartPage) ?*Listing {
    return switch (self.view) {
        .collection => &self.collection,
        .recents => if (self.recentsAsList()) &self.recents_list else null,
    };
}

/// The recent documents listed, not as covers; searching their text shows covers, with
/// the matches on them
fn recentsAsList(self: *StartPage) bool {
    return settings.current.start_layout == .list and self.fullTextQuery() == null;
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
    // Covers in either layout's view
    c.gtk_widget_set_sensitive(self.size_down_btn, @intFromBool(!list and level > 0));
    c.gtk_widget_set_sensitive(self.size_up_btn, @intFromBool(!list and level + 1 < settings.cover_sizes.len));
    if (self.filter != .all) {
        c.gtk_widget_add_css_class(cast(*c.GtkWidget, self.view_btn), "accent");
    } else {
        c.gtk_widget_remove_css_class(cast(*c.GtkWidget, self.view_btn), "accent");
    }
}

fn onLayoutClicked(_: *c.AdwSplitButton, userdata: ?*anyopaque) callconv(.c) void {
    const self: *StartPage = cast(*StartPage, userdata orelse return);
    settings.setStartLayout(if (settings.current.start_layout == .list) .covers else .list);
    self.collection.applyLayout();
    self.recents_list.applyLayout();
    self.syncViewButton();
    self.rebuildGrid();
    self.showSelected();
}

fn onGroupChanged(action: *c.GSimpleAction, value: ?*c.GVariant, userdata: ?*anyopaque) callconv(.c) void {
    const self: *StartPage = cast(*StartPage, userdata orelse return);
    const v = value orelse return;
    c.g_simple_action_set_state(action, v);
    settings.setGroupByFolder(c.g_variant_get_boolean(v) != 0);
    self.collection.applyGrouping();
    self.recents_list.applyGrouping();
}

fn onCoverSmaller(_: *c.GtkButton, userdata: ?*anyopaque) callconv(.c) void {
    const self: *StartPage = cast(*StartPage, userdata orelse return);
    if (settings.current.cover_size > 0) self.setCoverSize(settings.current.cover_size - 1);
}

fn onCoverLarger(_: *c.GtkButton, userdata: ?*anyopaque) callconv(.c) void {
    const self: *StartPage = cast(*StartPage, userdata orelse return);
    self.setCoverSize(settings.current.cover_size + 1);
}

fn setCoverSize(self: *StartPage, level: u8) void {
    settings.setCoverSize(level);
    self.collection.applyCoverSize();
    self.recents_list.applyCoverSize();
    // The recent documents' cards are made again at the new size
    for (&self.slots) |*slot| {
        if (slot.card) |w| c.g_object_unref(w);
        slot.card = null;
    }
    self.rebuildGrid();
    self.syncViewButton();
}

/// The recent document at `path`, if it is one
pub fn recentEntry(self: *StartPage, path: []const u8) ?recents.Entry {
    const list = self.listed orelse return null;
    const i = list.find(path) orelse return null;
    return list.items.items[i];
}

/// What names are searched for, if searching them; the collection searches names only
pub fn nameQuery(self: *StartPage) []const u8 {
    if (self.search_mode == null) return "";
    if (self.search_mode == .text and self.view != .collection) return "";
    return self.typed();
}

/// Open `path` in a tab
pub fn openPath(self: *StartPage, path: []const u8) void {
    const w = self.window();
    const copy = w.allocator.dupeSentinel(u8, path, 0) catch return;
    defer w.allocator.free(copy);
    w.tabs.open(copy, .none);
}

/// Search names, or the text in the documents; the entry keeps what it has
pub fn openSearch(self: *StartPage, mode: SearchMode) void {
    if (!self.listing()) return;
    // The collection's documents are searched by name only
    self.setSearchScope(if (self.view == .collection) .name else mode);
    _ = c.gtk_widget_grab_focus(cast(*c.GtkWidget, self.search_entry));
}

/// Searching `mode`, the entry left as it is, focused or not
fn setSearchScope(self: *StartPage, mode: SearchMode) void {
    const changed = self.search_mode != mode;
    self.search_mode = mode;
    self.last_mode = mode;
    self.syncSearchButtons();
    const w = self.window();
    w.header_search.setStatus("");
    c.gtk_search_entry_set_placeholder_text(self.search_entry, if (mode == .text) tr("Search document content…") else tr("Search document names…"));
    w.showHeaderSearch(true);
    if (changed) self.searchChanged();
}

/// A key that types, with no shortcut modifier, starts a search, or goes on with the one
/// open: the entry takes it as typed there, through the input method for accents and the like
pub fn typeToSearch(self: *StartPage, keys: *c.GtkEventControllerKey, keyval: c.guint, state: c.GdkModifierType) bool {
    if ((state & (c.GDK_CONTROL_MASK | c.GDK_ALT_MASK | c.GDK_SUPER_MASK)) != 0) return false;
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
    // Its change searches again, as for nothing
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
    // The options are for the content
    c.gtk_widget_set_sensitive(w.header_search.option_checks, @intFromBool(self.search_mode != .name));
    // Unsetting one of a group sets none
    if (self.search_mode) |mode| c.gtk_check_button_set_active(if (mode == .text) self.scope_content else self.scope_names, 1);
    c.gtk_toggle_button_set_active(self.window().preview.sidebar.search_toggle, @intFromBool(self.search_mode == .text));
}

fn onScopeToggled(check: *c.GtkCheckButton, userdata: ?*anyopaque) callconv(.c) void {
    const self: *StartPage = cast(*StartPage, userdata orelse return);
    if (self.syncing_search or self.search_mode == null) return;
    // The popover stays open, the entry unfocused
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
    self.rebuildGrid();
    self.collection.refilter();
}

/// The search entry's text, trimmed
fn typed(self: *StartPage) []const u8 {
    return std.mem.trim(u8, std.mem.span(c.gtk_editable_get_text(cast(*c.GtkEditable, self.search_entry))), " \t\r\n");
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
        if (!self.slots[i].present or !matchesFilter(e, self.filter)) continue;
        paths[n] = e.path;
        n += 1;
    }
    const options = w.header_search.searchOptions();
    self.full_text.start(paths[0..n], query, options) catch self.full_text.clear();
    w.preview.setQuery(query, options);
    self.updateSearchStatus();
}

fn onFullTextUpdate(userdata: ?*anyopaque) void {
    const self: *StartPage = cast(*StartPage, userdata orelse return);
    self.rebuildGrid();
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

fn onResetFilters(_: *c.GtkButton, userdata: ?*anyopaque) callconv(.c) void {
    const self: *StartPage = cast(*StartPage, userdata orelse return);
    self.closeSearch();
    // Rebuilds the grid
    c.g_action_change_state(cast(*c.GAction, self.filter_action), c.g_variant_new_string("all"));
}

fn onSearchContent(_: *c.GtkButton, userdata: ?*anyopaque) callconv(.c) void {
    cast(*StartPage, userdata orelse return).openSearch(.text);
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
    self.rebuildGrid();
    self.collection.refilter();
}

pub fn deinit(self: *StartPage) void {
    self.details.deinit();
    self.collection.deinit();
    self.recents_list.deinit();
    self.full_text.deinit();
    for (&self.slots) |*slot| slot.deinit();
    if (self.listed) |*l| l.deinit();
    self.listed = null;
}

/// List the documents still on disk
pub fn refresh(self: *StartPage) void {
    const w = self.window();
    // As on most refreshes, the window coming to the front, no file changed
    const list_version = recents.listVersion();
    const pictures_version = covers.dirVersion();
    if (self.listed) |l| {
        var present: [recents.max]bool = undefined;
        for (l.items.items, 0..) |e, i| present[i] = listable(e);
        if (filesStamp(list_version, pictures_version, present[0..l.items.items.len]) == self.files_stamp) return self.showSelected();
    }
    var list = recents.load(w.allocator);
    var slots: [recents.max]Slot = @splat(.{});
    for (list.items.items, 0..) |e, i| {
        slots[i].present = listable(e);
        if (slots[i].present) slots[i].stamp = entryStamp(e);
    }
    var present: [recents.max]bool = undefined;
    for (slots[0..list.items.items.len], 0..) |slot, i| present[i] = slot.present;
    self.files_stamp = filesStamp(list_version, pictures_version, present[0..list.items.items.len]);
    // Nor, if one did, anything shown
    const stamp = shownStamp(slots[0..list.items.items.len]);
    if (self.listed != null and stamp == self.listed_stamp) {
        list.deinit();
        // The file's size and times, and "Today" turning to "Yesterday", may have
        return self.showSelected();
    }
    self.listed_stamp = stamp;
    // Cards of entries as they were are kept; others are made again
    if (self.listed) |*old| {
        for (old.items.items, self.slots[0..old.items.items.len]) |e, *slot| {
            const i = list.find(e.path) orelse continue;
            if (slots[i].present and slots[i].stamp == slot.stamp) {
                slots[i].card = slot.card;
                slot.card = null;
            }
        }
        old.deinit();
    }
    for (&self.slots) |*slot| slot.deinit();
    self.slots = slots;
    self.listed = list;
    self.listRecents();
    self.searchChanged();
}

/// The recent documents still on disk, to the list layout
fn listRecents(self: *StartPage) void {
    const list = self.listed orelse return;
    const a = self.window().allocator;
    var paths: std.ArrayList([:0]const u8) = .empty;
    defer paths.deinit(a);
    for (list.items.items, self.slots[0..list.items.items.len]) |e, slot| {
        if (slot.present) paths.append(a, e.path) catch {};
    }
    self.recents_list.setPaths(paths.items);
}

fn rebuildGrid(self: *StartPage) void {
    const list = self.listed orelse return;
    // Selected again once listed, else the newest
    var was_selected: std.StaticBitSet(recents.max) = .empty;
    if (c.gtk_flow_box_get_selected_children(self.grid)) |sel| {
        defer c.g_list_free(sel);
        var node: ?*c.GList = sel;
        while (node) |n| : (node = n.next) {
            const path = childPath(cast(*c.GtkWidget, n.data orelse continue)) orelse continue;
            if (list.find(path)) |i| was_selected.set(i);
        }
    }

    // Searching the text, the documents holding it; else those named so
    const full_text = self.fullTextQuery() != null;
    const query = if (self.search_mode == .name) self.typed() else "";
    const filtering = full_text or query.len > 0 or self.filter != .all or self.sort != .recent;

    const Candidate = struct {
        index: usize,
        matches: ?usize = null,
    };
    var candidates: [recents.max]Candidate = undefined;
    var count: usize = 0;
    var any_listable = false;

    for (list.items.items, 0..) |e, i| {
        if (!self.slots[i].present) continue;
        any_listable = true;
        if (!matchesFilter(e, self.filter)) continue;
        if (query.len > 0 and !matchesQuery(e, query)) continue;
        var cand: Candidate = .{ .index = i };
        if (full_text) {
            const n = self.full_text.count(e.path) orelse continue;
            if (n == 0) continue;
            cand.matches = n;
        }
        candidates[count] = cand;
        count += 1;
        if (count == candidates.len) break;
    }

    self.has_listable = any_listable;
    const slice = candidates[0..count];
    // As the list sorts them
    const Ctx = struct {
        sort: Sort,
        listing: *const Listing,
        items: []const recents.Entry,
        fn lessThan(ctx: @This(), x: Candidate, y: Candidate) bool {
            const rx = ctx.listing.rowAt(ctx.items[x.index].path) orelse return false;
            const ry = ctx.listing.rowAt(ctx.items[y.index].path) orelse return true;
            return Listing.orderBy(ctx.sort, rx, ry) == .lt;
        }
    };
    if (self.sort != .recent) std.mem.sort(Candidate, slice, Ctx{ .sort = self.sort, .listing = &self.recents_list, .items = list.items.items }, Ctx.lessThan);

    // The selection as it was, told once the grid is done
    self.rebuilding = true;
    defer {
        self.rebuilding = false;
        self.showSelected();
    }
    // Unselected first: cards kept would come back thinking they still are
    c.gtk_flow_box_unselect_all(self.grid);
    c.gtk_flow_box_remove_all(self.grid);
    const limit = if (filtering) slice.len else @min(slice.len, shown_max);
    var reselected = false;
    for (slice[0..limit]) |cand| {
        const slot = &self.slots[cand.index];
        if (slot.card == null) slot.card = self.newCard(list.items.items[cand.index]);
        const card = slot.card.?;
        showMatches(card, cand.matches);
        c.gtk_flow_box_append(self.grid, card);
        if (was_selected.isSet(cand.index)) {
            c.gtk_flow_box_select_child(self.grid, cast(*c.GtkFlowBoxChild, card));
            reselected = true;
        }
    }

    if (self.view == .recents) c.gtk_stack_set_visible_child_name(self.root, if (any_listable) "recents" else "none");
    self.recents_list.refilter();
    // Still searching the text, more may come
    const pending = full_text and self.full_text.running();
    c.gtk_stack_set_visible_child_name(self.recents_stack, if (self.recentsAsList()) "list" else if (limit > 0 or pending) "grid" else "no-matches");
    if (self.view == .collection) {
        c.gtk_stack_set_visible_child_name(self.root, "collection");
        self.collection.shown();
        return;
    }
    if (!any_listable) {
        self.closeSearch();
        self.details.showNone(false);
        return;
    }
    c.gtk_widget_set_visible(self.search_content_btn, @intFromBool(query.len > 0));
    if (reselected) return;
    const first = c.gtk_flow_box_get_child_at_index(self.grid, 0) orelse return;
    c.gtk_flow_box_select_child(self.grid, first);
}

/// A card's full-text matches, if searching the text, in place of where reading stopped
fn showMatches(card: *c.GtkWidget, matches: ?usize) void {
    const obj = cast(*c.GObject, card);
    const label = cast(*c.GtkWidget, c.g_object_get_data(obj, MATCHES_KEY) orelse return);
    if (matches) |n| {
        var buf: [64]u8 = undefined;
        const text = i18n.print(&buf, i18n.trn("%d match", "%d matches", n), .{@as(c_int, @intCast(n))});
        c.gtk_label_set_text(cast(*c.GtkLabel, label), text.ptr);
    }
    c.gtk_widget_set_visible(label, @intFromBool(matches != null));
    if (c.g_object_get_data(obj, PAGE_KEY)) |page| c.gtk_widget_set_visible(cast(*c.GtkWidget, page), @intFromBool(matches == null));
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
    if (std.ascii.findIgnoreCase(basename(e.path), query) != null) return true;
    if (e.title) |t| if (std.ascii.findIgnoreCase(t, query) != null) return true;
    if (e.author) |a| if (std.ascii.findIgnoreCase(a, query) != null) return true;
    if (std.fs.path.dirname(e.path)) |d| if (std.ascii.findIgnoreCase(d, query) != null) return true;
    return false;
}

fn listable(e: recents.Entry) bool {
    return c.g_file_test(e.path.ptr, c.G_FILE_TEST_EXISTS) != 0;
}

/// Of all that `e`'s card and details show
fn entryStamp(e: recents.Entry) u64 {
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
    for ([_]covers.Picture{ .cover, .page }) |picture| h.update(std.mem.asBytes(&covers.version(e.path, picture)));
    return h.final();
}

/// Of all that the cards and their details show
fn shownStamp(slots: []const Slot) u64 {
    var h: std.hash.Wyhash = .init(0);
    for (slots) |slot| if (slot.present) h.update(std.mem.asBytes(&slot.stamp));
    return h.final();
}

/// Of the files the list came from, and which of its documents are on disk
fn filesStamp(list_version: i64, pictures_version: i64, present: []const bool) u64 {
    var h: std.hash.Wyhash = .init(0);
    h.update(std.mem.asBytes(&list_version));
    h.update(std.mem.asBytes(&pictures_version));
    h.update(std.mem.sliceAsBytes(present));
    return h.final();
}

/// Listing some, under the window's title "Recent Documents"
pub fn listing(self: *StartPage) bool {
    return self.view == .collection or self.has_listable;
}

/// Select the card of `path`, if listed
pub fn select(self: *StartPage, path: []const u8) void {
    if (self.listingShown()) |l| return l.select(path);
    const card = self.cardOf(path) orelse return;
    c.gtk_flow_box_select_child(self.grid, cast(*c.GtkFlowBoxChild, card));
}

fn selectedCard(self: *StartPage) ?*c.GtkWidget {
    const list = c.gtk_flow_box_get_selected_children(self.grid) orelse return null;
    defer c.g_list_free(list);
    return cast(*c.GtkWidget, list.*.data orelse return null);
}

fn onSelectionChanged(_: *c.GtkFlowBox, userdata: ?*anyopaque) callconv(.c) void {
    const self: *StartPage = cast(*StartPage, userdata orelse return);
    if (!self.rebuilding) self.showSelected();
}

/// The selected card's details, or batch actions when multiple cards are selected
pub fn showSelected(self: *StartPage) void {
    if (self.listingShown()) |l| return self.showSelectedIn(l);
    var one: ?recents.Entry = null;
    defer if (one) |e| self.window().preview.want(e.path, e.position.page) else self.window().preview.want(null, 0);
    const list = self.listed orelse return self.details.showNone(false);
    const sel = c.gtk_flow_box_get_selected_children(self.grid) orelse {
        self.details.showNone(self.has_listable);
        return;
    };
    defer c.g_list_free(sel);

    var total: usize = 0;
    var pdfs: usize = 0;
    var first_entry: ?recents.Entry = null;
    var node: ?*c.GList = sel;
    while (node) |n| : (node = n.next) {
        const card = cast(*c.GtkWidget, n.data orelse continue);
        const path = childPath(card) orelse continue;
        total += 1;
        if (list.find(path)) |i| {
            const entry = list.items.items[i];
            if (first_entry == null) first_entry = entry;
            if (isPdfEntry(entry)) pdfs += 1;
        }
    }
    if (total == 0) {
        self.details.showNone(self.has_listable);
        return;
    }
    if (total == 1) {
        if (first_entry) |e| {
            self.details.show(e);
            self.showEditable(e.path);
        } else self.details.showNone(true);
        one = first_entry;
        return;
    }
    self.details.showMulti(total, pdfs);
}

/// As `showSelected`, of a list's: a recent document's details tell where reading stopped
fn showSelectedIn(self: *StartPage, l: *Listing) void {
    const w = self.window();
    const total = l.selectedCount();
    const listed = c.g_list_model_get_n_items(cast(*c.GListModel, l.store)) > 0;
    if (total == 0) {
        w.preview.want(null, 0);
        return self.details.showNone(listed);
    }
    if (total > 1) {
        w.preview.want(null, 0);
        var pdfs = l.selectedPaths(w.allocator, true);
        defer pdfs.deinit(w.allocator);
        return self.details.showMulti(total, pdfs.items.len);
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
    self.details.show(entry);
    self.showEditable(row.path);
    w.preview.want(row.path, entry.position.page);
}

/// What `path` says of itself, to change in the sidebar: as the collection read it, else
/// read now, as a PDF's details read fast
fn showEditable(self: *StartPage, path: []const u8) void {
    if (library_index.find(path)) |pos| {
        const item = &library_index.all()[pos];
        if (item.probed) return self.details.showEditable(path, item.details);
    }
    if (!std.ascii.endsWithIgnoreCase(path, ".pdf")) return self.details.showEditable(path, null);
    if (self.details.showsEditable(path)) return;
    const w = self.window();
    const path_z = w.allocator.dupeSentinel(u8, path, 0) catch return;
    defer w.allocator.free(path_z);
    const probe = library.probe(w.allocator, w.io, path_z, null) catch return self.details.showEditable(path, null);
    defer probe.deinit(w.allocator);
    self.details.showEditable(path, probe.details);
}

fn selectedCount(self: *StartPage) usize {
    if (self.listingShown()) |l| return l.selectedCount();
    const sel = c.gtk_flow_box_get_selected_children(self.grid) orelse return 0;
    defer c.g_list_free(sel);
    return @intCast(c.g_list_length(sel));
}

// ---- The cards' context menu ----

/// "card.*", for the selected documents
fn addCardActions(self: *StartPage) void {
    const group = c.g_simple_action_group_new().?;
    defer c.g_object_unref(group);
    inline for (.{
        .{ "open", openSelected },
        .{ "open-location", openSelectedLocation },
        .{ "remove", removeSelected },
        .{ "edit-details", editSelectedDetails },
        .{ "rename", renameSelected },
    }) |a| {
        const Handler = struct {
            fn activate(_: *c.GSimpleAction, _: ?*c.GVariant, data: ?*anyopaque) callconv(.c) void {
                a[1](cast(*StartPage, data.?));
            }
        };
        const act = c.g_simple_action_new(a[0], null).?;
        defer c.g_object_unref(act);
        ui.connect(act, "activate", &Handler.activate, self);
        c.g_action_map_add_action(cast(*c.GActionMap, group), cast(*c.GAction, act));
    }
    // Where the menus pop up from
    c.gtk_widget_insert_action_group(self.menuHost(), "card", cast(*c.GActionGroup, group));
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

/// A card right-clicked joins the selection if it's in it, else is selected alone, as in Files
fn cardMenuAt(self: *StartPage, x: f64, y: f64) void {
    const hit = c.gtk_widget_pick(cast(*c.GtkWidget, self.grid), x, y, c.GTK_PICK_DEFAULT) orelse return;
    const card = c.gtk_widget_get_ancestor(hit, c.gtk_flow_box_child_get_type()) orelse return;
    if (c.gtk_flow_box_child_is_selected(cast(*c.GtkFlowBoxChild, card)) == 0) {
        c.gtk_flow_box_unselect_all(self.grid);
        c.gtk_flow_box_select_child(self.grid, cast(*c.GtkFlowBoxChild, card));
    }
    _ = c.gtk_widget_grab_focus(card);
    self.showCardMenu(card, x, y);
}

/// The menu for the selected cards, at `x`, `y` in the grid: opening, the tools that fit
/// them, and forgetting them
fn showCardMenu(self: *StartPage, card: *c.GtkWidget, x: f64, y: f64) void {
    const root = self.selectionMenu() orelse return;
    const host = self.menuHost();
    const src: c.graphene_point_t = .{ .x = @floatCast(x), .y = @floatCast(y) };
    var dst = src;
    _ = c.gtk_widget_compute_point(cast(*c.GtkWidget, self.grid), host, &src, &dst);
    const popover = menus.popupMenuAt(host, root, dst.x, dst.y);
    // Its cover open while the menu is up, as the pointer leaves the card for the menu
    if (coverOfCard(card)) |cover| {
        cover.held = true;
        cover.swing(true, c.ADW_EASE_OUT_CUBIC);
        // Kept, should the card go while the menu is up
        ui.connect(popover, "closed", &onCardMenuClosed, c.g_object_ref(card));
    }
}

/// The menu for the selected documents: opening, the tools that fit them, changing their
/// details, and forgetting them
fn selectionMenu(self: *StartPage) ?*c.GMenu {
    const a = self.window().allocator;
    const total = self.selectedCount();
    if (total == 0) return null;
    var pdfs = self.selectedPaths(a, true);
    const pdf_count = pdfs.items.len;
    pdfs.deinit(a);

    const root = c.g_menu_new().?;
    if (total == 1) menus.appendSection(root, &.{.{ i18n.mark("_Open"), "card.open" }});

    menus.appendToolsSubmenu(root, .{ .files = .{ .total = total, .pdfs = pdf_count } });

    if (pdf_count > 1) {
        menus.appendSection(root, &.{ .{ i18n.mark("_Edit Details…"), "card.edit-details" }, .{ i18n.mark("Re_name From Details…"), "card.rename" } });
    } else menus.appendSection(root, &.{.{ i18n.mark("Re_name From Details…"), "card.rename" }});
    if (total == 1) menus.appendSection(root, &.{.{ i18n.mark("Open File _Location"), "card.open-location" }});
    if (self.view == .recents) menus.appendSection(root, &.{.{ i18n.mark("_Remove From Recent"), "card.remove" }});
    return root;
}

/// The menu for the selected documents of list `l`, at `x`, `y` in `view`
pub fn showListMenu(self: *StartPage, l: *Listing, view: *c.GtkWidget, x: f64, y: f64) void {
    const root = self.selectionMenu() orelse return;
    const src: c.graphene_point_t = .{ .x = @floatCast(x), .y = @floatCast(y) };
    var dst = src;
    _ = c.gtk_widget_compute_point(view, l.root, &src, &dst);
    _ = menus.popupMenuAt(l.root, root, dst.x, dst.y);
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

/// The cards' menu's parent: the overlay over the scrolled window, not the flow box, whose
/// refreshes would take a popover in it for a card; and laid out by a layout manager, which
/// presents the popover again as it changes size, as a submenu slides in
fn menuHost(self: *StartPage) *c.GtkWidget {
    return c.gtk_widget_get_parent(self.scrolled).?;
}

/// The menu from the keyboard, under the focused card
fn showCardMenuForKeyboard(self: *StartPage) void {
    const card = self.selectedCard() orelse return;
    var bounds: c.graphene_rect_t = undefined;
    if (c.gtk_widget_compute_bounds(card, cast(*c.GtkWidget, self.grid), &bounds) == 0) return;
    self.showCardMenu(card, bounds.origin.x + bounds.size.width / 2, bounds.origin.y + bounds.size.height / 2);
}

fn onGridKey(_: *c.GtkEventControllerKey, keyval: c.guint, _: c.guint, state: c.GdkModifierType, userdata: ?*anyopaque) callconv(.c) c.gboolean {
    const self: *StartPage = cast(*StartPage, userdata orelse return 0);
    if ((state & c.GDK_CONTROL_MASK) != 0 and (state & (c.GDK_ALT_MASK | c.GDK_SHIFT_MASK)) == 0) {
        if (keyval == c.GDK_KEY_a or keyval == c.GDK_KEY_A) {
            self.selectAll();
            return 1;
        }
        return 0;
    }
    // The context menu's keys
    if (keyval == c.GDK_KEY_Menu or (keyval == c.GDK_KEY_F10 and (state & c.GDK_SHIFT_MASK) != 0)) {
        self.showCardMenuForKeyboard();
        return 1;
    }
    if (state & (c.GDK_CONTROL_MASK | c.GDK_ALT_MASK | c.GDK_SHIFT_MASK) != 0) return 0;
    if (keyval == c.GDK_KEY_Escape and self.selectedCount() > 1) {
        const first = self.selectedCard();
        c.gtk_flow_box_unselect_all(self.grid);
        if (first) |card| c.gtk_flow_box_select_child(self.grid, cast(*c.GtkFlowBoxChild, card));
        return 1;
    }
    if (keyval != c.GDK_KEY_Delete and keyval != c.GDK_KEY_KP_Delete) return 0;
    self.removeSelected();
    return 1;
}

/// Open the selected card's document, as if activated
pub fn openSelected(self: *StartPage) void {
    if (self.listingShown()) |l| {
        const row = l.selectedRow() orelse return;
        return self.openPath(row.path);
    }
    const card = self.selectedCard() orelse return;
    self.openCard(card);
}

/// Forget the selected document(s); for a single card, selects the one after it
pub fn removeSelected(self: *StartPage) void {
    if (self.view == .collection) return;
    const allocator = self.window().allocator;
    if (self.listingShown() != null) {
        var paths = self.selectedPaths(allocator, false);
        defer paths.deinit(allocator);
        recents.removeMany(allocator, @ptrCast(paths.items));
        Window.refreshRecents();
        return;
    }
    if (self.selectedCount() > 1) {
        // Borrowed from the cards, which stay until the refresh
        var paths = self.selectedPaths(allocator, false);
        defer paths.deinit(allocator);
        recents.removeMany(allocator, @ptrCast(paths.items));
        Window.refreshRecents();
        return;
    }
    const card = self.selectedCard() orelse return;
    const path = childPath(card) orelse return;
    const index = c.gtk_flow_box_child_get_index(cast(*c.GtkFlowBoxChild, card));
    // The next one takes its place, or else the one before
    const next = c.gtk_flow_box_get_child_at_index(self.grid, index + 1) orelse
        (if (index > 0) c.gtk_flow_box_get_child_at_index(self.grid, index - 1) else null);
    if (next) |n| c.gtk_flow_box_select_child(self.grid, n);
    recents.remove(allocator, path);
    Window.refreshRecents();
    if (self.selectedCard()) |selected| _ = c.gtk_widget_grab_focus(selected);
}

/// Owned
fn newCard(self: *StartPage, e: recents.Entry) *c.GtkWidget {
    // Over the rest of the card, the cover, which grows past it turning toward the viewer
    const card = c.gtk_overlay_new();
    c.gtk_widget_add_css_class(card, "tpz-recent");
    const column = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 6);
    c.gtk_overlay_set_child(cast(*c.GtkOverlay, card), column);

    // Where the cover stands, opening on hover onto the page where reading stopped
    const cover_box = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 0);
    c.gtk_widget_set_size_request(cover_box, settings.coverSize().w, settings.coverSize().h);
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
    c.gtk_widget_set_margin_top(cover.widget, @max(settings.coverSize().h - cover_h, 0));
    c.gtk_overlay_add_overlay(cast(*c.GtkOverlay, card), cover.widget);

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

    var page_label: ?*c.GtkWidget = null;
    if (progress) |p| {
        var buf: [96]u8 = undefined;
        const text = i18n.print(&buf, tr("Page %d of %d"), .{ @as(c_int, @intCast(p.page)), @as(c_int, @intCast(e.page_count)) });
        page_label = captionLabel(text.ptr);
        c.gtk_box_append(cast(*c.GtkBox, column), page_label.?);
    }
    const matches_label = captionLabel("");
    c.gtk_widget_set_visible(matches_label, 0);
    c.gtk_box_append(cast(*c.GtkBox, column), matches_label);

    const child = c.gtk_flow_box_child_new();
    c.g_object_set_data(cast(*c.GObject, child), MATCHES_KEY, matches_label);
    if (page_label) |l| c.g_object_set_data(cast(*c.GObject, child), PAGE_KEY, l);
    c.gtk_flow_box_child_set_child(cast(*c.GtkFlowBoxChild, child), card);
    c.g_object_set_data_full(cast(*c.GObject, child), PATH_KEY, c.g_strdup(e.path.ptr), &c.g_free);
    if (cover.cover) |cv| c.g_object_set_data(cast(*c.GObject, child), COVER_KEY, cv);
    return cast(*c.GtkWidget, c.g_object_ref_sink(child));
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

/// Open while the pointer is over the cover itself, not the box around it
fn onCoverMotion(motion: *c.GtkEventControllerMotion, x: f64, y: f64, userdata: ?*anyopaque) callconv(.c) void {
    const cover: *Cover = cast(*Cover, userdata orelse return);
    if (cover.held) return;
    const box = c.gtk_event_controller_get_widget(cast(*c.GtkEventController, motion)) orelse return;
    var bounds: c.graphene_rect_t = undefined;
    if (c.gtk_widget_compute_bounds(cover.widget, box, &bounds) == 0) return;
    const point: c.graphene_point_t = .{ .x = @floatCast(x), .y = @floatCast(y) };
    cover.swing(c.graphene_rect_contains_point(&bounds, &point), c.ADW_EASE_OUT_CUBIC);
}

fn onCoverLeave(_: *c.GtkEventControllerMotion, userdata: ?*anyopaque) callconv(.c) void {
    const cover: *Cover = cast(*Cover, userdata orelse return);
    if (!cover.held) cover.swing(false, c.ADW_EASE_OUT_CUBIC);
}

/// The cover drawn of `e`, over the page where reading stopped, else a placeholder, locked
/// for a document that asks for a password; either
/// one sized to fit the cover box
fn coverWidget(self: *StartPage, e: recents.Entry) struct { widget: *c.GtkWidget, width: c_int, cover: ?*Cover } {
    const texture = covers.load(e.path, .cover);
    defer if (texture) |t| c.g_object_unref(t);
    const page = if (e.position.page > 0) covers.load(e.path, .page) else null;
    defer if (page) |t| c.g_object_unref(t);
    if (texture) |t| {
        const size = Cover.fit(t, @floatFromInt(settings.coverSize().w), @floatFromInt(settings.coverSize().h)).size;
        const width: c_int = @intFromFloat(@round(size.width));
        const height: c_int = @intFromFloat(@round(size.height));
        if (Cover.create(self.window().allocator, t, page, width, height)) |cover| {
            c.gtk_widget_set_halign(cover.widget, c.GTK_ALIGN_CENTER);
            return .{ .widget = cover.widget, .width = width, .cover = cover };
        }
    }
    const icon = c.gtk_image_new_from_icon_name(if (e.locked) "document-locked-symbolic" else "x-office-document-symbolic");
    c.gtk_image_set_pixel_size(cast(*c.GtkImage, icon), 48);
    c.gtk_widget_add_css_class(icon, "dim-label");
    c.gtk_widget_set_size_request(icon, settings.coverSize().w, settings.coverSize().h);
    c.gtk_widget_add_css_class(icon, "tpz-cover");
    c.gtk_widget_set_halign(icon, c.GTK_ALIGN_CENTER);
    return .{ .widget = icon, .width = settings.coverSize().w, .cover = null };
}

const basename = ui.basename;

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
    const w = self.window();
    // Searching its text: at the first match, the search going on
    if (self.fullTextQuery() != null and w.preview.matchesIn(path) > 0) return w.preview.openAtFirstMatch();
    // The card goes as the grid refreshes
    const copy = w.allocator.dupeSentinel(u8, path, 0) catch return;
    defer w.allocator.free(copy);
    if (coverOfCard(child)) |cover| if (cover.shown(w.page_zoom.widget)) |picture| w.page_zoom.open(picture.texture, picture.rect);
    w.tabs.open(copy, .none);
    // Asking for a password, or failed
    if (w.doc == null) w.page_zoom.stop();
}
