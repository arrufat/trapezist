//! The sidebar, as in GNOME Papers: a header bar of its own, page thumbnails, the outline
//! and the annotations, switched between at the bottom.

const std = @import("std");
const Allocator = std.mem.Allocator;
const c = @import("c");

const Document = @import("Document.zig");
const OutlineItem = Document.OutlineItem;
const PageAnnot = Document.PageAnnot;
const Layout = @import("Layout.zig");
const Renderer = @import("Renderer.zig");
const CacheKey = @import("cache.zig").CacheKey;
const Search = @import("Search.zig");
const ui = @import("ui.zig");
const draw = @import("draw.zig");
const Canvas = @import("Canvas.zig");
const cast = ui.cast;
const connect = ui.connect;
const Sidebar = @This();

/// The search options menu: label and action name, in the "search" group
const search_option_items = [_]struct { [*:0]const u8, [:0]const u8 }{
    .{ "_Case Sensitive", "case-sensitive" },
    .{ "_Whole Words Only", "whole-words" },
    .{ "Ignore _Accents", "ignore-accents" },
    .{ "_Regular Expression", "regex" },
};

const THUMB_CACHE_BYTES: usize = 32 * 1024 * 1024;
const THUMB_PREFETCH: usize = 4;
const THUMB_PRIORITY_BASE: u32 = 1000;
/// Room under each thumbnail for its page label, and the space before the next one
const THUMB_LABEL_GAP: f64 = 6.0;
const THUMB_GAP: f64 = 42.0;
/// How far the current page's highlight reaches around its thumbnail
const THUMB_HIGHLIGHT_PAD: f32 = 8.0;

pub const JumpCallback = *const fn (userdata: ?*anyopaque, page_index: usize, y_pt: f32) void;
/// An annotation's row was clicked: show annotation `obj_num` of page `page_index`,
/// whose top is at `y_pt`, and select it
pub const AnnotSelectCallback = *const fn (userdata: ?*anyopaque, page_index: usize, y_pt: f32, obj_num: i32) void;
/// A thumbnail was right-clicked, at (x, y) in `canvas`
pub const PageContextCallback = *const fn (userdata: ?*anyopaque, page_index: usize, canvas: *c.GtkWidget, x: f64, y: f64) void;
pub const AnnotContextCallback = *const fn (
    userdata: ?*anyopaque,
    page_index: usize,
    y_pt: f32,
    obj_num: i32,
    is_freetext: bool,
    list_widget: *c.GtkWidget,
    anchor_parent: *c.GtkWidget,
    x: f64,
    y: f64,
) void;

allocator: Allocator,
root: *c.GtkWidget,
/// The window adds its main menu button here
header: *c.AdwHeaderBar,
toolbar_view: *c.AdwToolbarView,
/// Search, as in Papers: the toggle and entry, with results listed in place of the views.
/// The window drives the search itself and connects to these.
search_toggle: *c.GtkToggleButton,
search_entry: *c.GtkSearchEntry,
search_bar: *c.GtkWidget,
search_count: *c.GtkLabel,
/// The search options, as stateful boolean actions in the "search" group
search_options: *c.GActionMap,
/// The views (pages, outline, annotations) or the search results
content: *c.GtkStack,
/// One item per match in `search.matches`, in step with it; the rows read the matches
results_model: *c.GtkStringList,
results_selection: *c.GtkSingleSelection,
results_view: *c.GtkListView,
search: ?*const Search = null,
on_search_result: ?*const fn (userdata: ?*anyopaque, index: usize) void = null,
/// Called when a search option changes, to search again
on_search_options: ?*const fn (userdata: ?*anyopaque) void = null,
/// Set while the selection is changed from here, so it isn't taken for a click
selecting_result: bool = false,
stack: *c.GtkStack,
outline_stack: *c.GtkStack,
outline_list: *c.GtkListBox,
annot_stack: *c.GtkStack,
annot_list: *c.GtkListBox,
thumb_canvas: *c.GtkWidget,
/// Draws the page labels under the thumbnails
thumb_label: *c.PangoLayout,

on_jump: JumpCallback,
on_annot_select: AnnotSelectCallback,
on_annot_context: AnnotContextCallback,
on_page_context: PageContextCallback,
jump_userdata: ?*anyopaque,

outline_targets: std.ArrayList(OutlineTarget) = .empty,
annot_targets: std.ArrayList(AnnotTarget) = .empty,
thumb_layout: Layout,
thumb_cache: ui.TextureCache,
renderer: ?*Renderer = null,
doc: ?*Document = null,
annots_stale: bool = false,
/// The outline list is out of date, and is listed again when its tab is next shown
outline_stale: bool = false,
surface_scale: f64 = 1.0,
active_page: usize = 0,
visible: bool = false,

const OutlineTarget = struct {
    page: ?usize,
    y_pt: f32,
};

const AnnotTarget = struct {
    page: usize,
    y_pt: f32,
    obj_num: i32,
    is_freetext: bool,
};

pub fn create(
    allocator: Allocator,
    on_jump: JumpCallback,
    on_annot_select: AnnotSelectCallback,
    on_annot_context: AnnotContextCallback,
    on_page_context: PageContextCallback,
    jump_userdata: ?*anyopaque,
) !*Sidebar {
    const self = try allocator.create(Sidebar);
    errdefer allocator.destroy(self);

    const toolbar_view: *c.AdwToolbarView = cast(*c.AdwToolbarView, c.adw_toolbar_view_new());
    const header: *c.AdwHeaderBar = cast(*c.AdwHeaderBar, c.adw_header_bar_new());
    c.adw_header_bar_set_title_widget(header, c.adw_window_title_new("Trapezist", ""));
    c.adw_toolbar_view_add_top_bar(toolbar_view, cast(*c.GtkWidget, header));

    const search_toggle_w = c.gtk_toggle_button_new();
    c.gtk_button_set_icon_name(cast(*c.GtkButton, search_toggle_w), "system-search-symbolic");
    c.gtk_widget_set_tooltip_text(search_toggle_w, "Search Document (/ or Ctrl+F)");
    c.adw_header_bar_pack_start(header, search_toggle_w);

    // The search entry, under the header while searching
    const search_bar: *c.GtkBox = cast(*c.GtkBox, c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 6));
    const search_bar_w = cast(*c.GtkWidget, search_bar);
    c.gtk_widget_set_margin_start(search_bar_w, 6);
    c.gtk_widget_set_margin_end(search_bar_w, 6);
    c.gtk_widget_set_margin_bottom(search_bar_w, 6);
    const search_entry: *c.GtkSearchEntry = cast(*c.GtkSearchEntry, c.gtk_search_entry_new());
    c.gtk_widget_set_hexpand(cast(*c.GtkWidget, search_entry), 1);
    c.gtk_editable_set_width_chars(cast(*c.GtkEditable, search_entry), 6);
    c.gtk_box_append(search_bar, cast(*c.GtkWidget, search_entry));
    const search_count: *c.GtkLabel = cast(*c.GtkLabel, c.gtk_label_new(""));
    c.gtk_widget_add_css_class(cast(*c.GtkWidget, search_count), "dim-label");
    c.gtk_widget_add_css_class(cast(*c.GtkWidget, search_count), "numeric");
    c.gtk_box_append(search_bar, cast(*c.GtkWidget, search_count));
    // The search options, in an overflow menu as in Papers. Check buttons rather than
    // a menu model, so the popover stays open while options are toggled.
    const options_group = c.g_simple_action_group_new().?;
    const options_box: *c.GtkBox = cast(*c.GtkBox, c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 0));
    for (search_option_items) |item| {
        const act = c.g_simple_action_new_stateful(item[1], null, c.g_variant_new_boolean(0));
        defer c.g_object_unref(act);
        c.g_action_map_add_action(cast(*c.GActionMap, options_group), cast(*c.GAction, act));
        var detailed: [64]u8 = undefined;
        const name = std.fmt.bufPrintSentinel(&detailed, "search.{s}", .{item[1]}, 0) catch unreachable;
        const check = c.gtk_check_button_new_with_mnemonic(item[0]);
        c.gtk_actionable_set_action_name(cast(*c.GtkActionable, check), name.ptr);
        c.gtk_box_append(options_box, check);
    }
    const options_popover = c.gtk_popover_new();
    c.gtk_popover_set_child(cast(*c.GtkPopover, options_popover), cast(*c.GtkWidget, options_box));
    const options_btn = c.gtk_menu_button_new();
    c.gtk_menu_button_set_icon_name(cast(*c.GtkMenuButton, options_btn), "view-more-symbolic");
    c.gtk_menu_button_set_popover(cast(*c.GtkMenuButton, options_btn), options_popover);
    c.gtk_widget_add_css_class(options_btn, "flat");
    c.gtk_widget_set_tooltip_text(options_btn, "Search Options");
    c.gtk_widget_set_valign(options_btn, c.GTK_ALIGN_CENTER);
    c.gtk_box_append(search_bar, options_btn);
    c.gtk_widget_insert_action_group(cast(*c.GtkWidget, toolbar_view), "search", cast(*c.GActionGroup, options_group));
    c.g_object_unref(options_group);
    c.gtk_widget_set_visible(search_bar_w, 0);
    c.adw_toolbar_view_add_top_bar(toolbar_view, search_bar_w);

    const stack: *c.GtkStack = cast(*c.GtkStack, c.gtk_stack_new());
    c.gtk_widget_set_vexpand(cast(*c.GtkWidget, stack), 1);

    // View switcher along the bottom, its buttons sharing the width
    const switcher: *c.GtkStackSwitcher = cast(*c.GtkStackSwitcher, c.gtk_stack_switcher_new());
    c.gtk_stack_switcher_set_stack(switcher, stack);
    const switcher_w = cast(*c.GtkWidget, switcher);
    c.gtk_widget_set_hexpand(switcher_w, 1);
    c.gtk_widget_set_margin_start(switcher_w, 6);
    c.gtk_widget_set_margin_end(switcher_w, 6);
    c.gtk_widget_set_margin_top(switcher_w, 6);
    c.gtk_widget_set_margin_bottom(switcher_w, 6);
    c.adw_toolbar_view_add_bottom_bar(toolbar_view, switcher_w);
    c.adw_toolbar_view_set_bottom_bar_style(toolbar_view, c.ADW_TOOLBAR_RAISED);

    // --- Tab 1: Lazy GPU Thumbnails ---
    const cb: Canvas.Callbacks = .{
        .on_snapshot = onThumbSnapshot,
        .on_resize = onThumbResize,
        .on_scroll = onThumbScroll,
        .on_scale_changed = onThumbScaleChanged,
    };
    const thumb_canvas = Canvas.create(cb, self);

    const thumb_scrolled: *c.GtkScrolledWindow = cast(*c.GtkScrolledWindow, c.gtk_scrolled_window_new());
    c.gtk_scrolled_window_set_policy(thumb_scrolled, c.GTK_POLICY_NEVER, c.GTK_POLICY_AUTOMATIC);
    c.gtk_scrolled_window_set_kinetic_scrolling(thumb_scrolled, 1);
    c.gtk_scrolled_window_set_child(thumb_scrolled, thumb_canvas);
    const pages_page = c.gtk_stack_add_titled(stack, cast(*c.GtkWidget, thumb_scrolled), "pages", "Pages");
    c.gtk_stack_page_set_icon_name(pages_page, "view-grid-symbolic");

    // --- Tab 2: Outline (TOC) ---
    const outline_tab = createListTab(
        stack,
        "outline",
        "Outline",
        "view-list-symbolic",
        "No Outline",
        "This document has no table of contents.",
    );

    // --- Tab 3: Annotations ---
    const annot_tab = createListTab(
        stack,
        "annots",
        "Annotations",
        "document-edit-symbolic",
        "No Annotations",
        "Highlights, text notes, and drawings will appear here.",
    );

    // Search results: a list view, as there can be thousands
    const results_model = c.gtk_string_list_new(null).?;
    const results_selection = c.gtk_single_selection_new(cast(*c.GListModel, results_model)).?;
    c.gtk_single_selection_set_autoselect(results_selection, 0);
    c.gtk_single_selection_set_can_unselect(results_selection, 1);
    const factory = c.gtk_signal_list_item_factory_new().?;
    const results_view: *c.GtkListView = cast(*c.GtkListView, c.gtk_list_view_new(cast(*c.GtkSelectionModel, results_selection), factory));
    c.gtk_widget_add_css_class(cast(*c.GtkWidget, results_view), "navigation-sidebar");
    const results_scrolled: *c.GtkScrolledWindow = cast(*c.GtkScrolledWindow, c.gtk_scrolled_window_new());
    c.gtk_scrolled_window_set_policy(results_scrolled, c.GTK_POLICY_NEVER, c.GTK_POLICY_AUTOMATIC);
    c.gtk_scrolled_window_set_child(results_scrolled, cast(*c.GtkWidget, results_view));

    const content: *c.GtkStack = cast(*c.GtkStack, c.gtk_stack_new());
    _ = c.gtk_stack_add_named(content, cast(*c.GtkWidget, stack), "views");
    _ = c.gtk_stack_add_named(content, cast(*c.GtkWidget, results_scrolled), "search");
    c.adw_toolbar_view_set_content(toolbar_view, cast(*c.GtkWidget, content));

    self.* = .{
        .allocator = allocator,
        .root = cast(*c.GtkWidget, toolbar_view),
        .header = header,
        .toolbar_view = toolbar_view,
        .search_toggle = cast(*c.GtkToggleButton, search_toggle_w),
        .search_entry = search_entry,
        .search_bar = search_bar_w,
        .search_count = search_count,
        .search_options = cast(*c.GActionMap, options_group),
        .content = content,
        .results_model = results_model,
        .results_selection = results_selection,
        .results_view = results_view,
        .stack = stack,
        .outline_stack = outline_tab.stack,
        .outline_list = outline_tab.list,
        .annot_stack = annot_tab.stack,
        .annot_list = annot_tab.list,
        .thumb_canvas = thumb_canvas,
        .thumb_label = c.gtk_widget_create_pango_layout(thumb_canvas, null).?,
        .on_jump = on_jump,
        .on_annot_select = on_annot_select,
        .on_annot_context = on_annot_context,
        .on_page_context = on_page_context,
        .jump_userdata = jump_userdata,
        .thumb_layout = Layout.init(allocator),
        .thumb_cache = ui.TextureCache.init(allocator, THUMB_CACHE_BYTES),
    };
    self.thumb_layout.setViewport(240.0, 600.0);
    self.thumb_layout.setZoomMode(.fit_width);
    self.thumb_layout.page_gap = THUMB_GAP;
    // Side by side, the pages need only room for their highlight cards
    self.thumb_layout.pair_gap = 2.0 * THUMB_HIGHLIGHT_PAD + 8.0;
    self.thumb_layout.fit_width_padding = 36.0;

    connect(outline_tab.list, "row-activated", &onOutlineRowActivated, self);
    connect(factory, "setup", &onResultSetup, self);
    connect(factory, "bind", &onResultBind, self);
    connect(results_selection, "notify::selected", &onResultSelected, self);
    connect(stack, "notify::visible-child", &onStackVisibleChildNotify, self);
    for (search_option_items) |item| {
        const act = c.g_action_map_lookup_action(self.search_options, item[1].ptr).?;
        connect(act, "notify::state", &onSearchOptionChanged, self);
    }
    connect(annot_tab.list, "row-activated", &onAnnotRowActivated, self);

    // Right-click context menu on sidebar annotation rows
    const annot_rclick: *c.GtkGesture = c.gtk_gesture_click_new().?;
    c.gtk_gesture_single_set_button(cast(*c.GtkGestureSingle, annot_rclick), 3);
    connect(annot_rclick, "pressed", &onAnnotListRightClick, self);
    c.gtk_widget_add_controller(cast(*c.GtkWidget, annot_tab.list), cast(*c.GtkEventController, annot_rclick));

    // Primary click on thumbnail canvas jumps to clicked page
    const click_gesture: *c.GtkGesture = c.gtk_gesture_click_new().?;
    c.gtk_gesture_single_set_button(cast(*c.GtkGestureSingle, click_gesture), 1);
    connect(click_gesture, "pressed", &onThumbClick, self);
    c.gtk_widget_add_controller(thumb_canvas, cast(*c.GtkEventController, click_gesture));

    // Right-click on a thumbnail offers what concerns that page
    const thumb_rclick: *c.GtkGesture = c.gtk_gesture_click_new().?;
    c.gtk_gesture_single_set_button(cast(*c.GtkGestureSingle, thumb_rclick), 3);
    connect(thumb_rclick, "pressed", &onThumbRightClick, self);
    c.gtk_widget_add_controller(thumb_canvas, cast(*c.GtkEventController, thumb_rclick));

    return self;
}

pub fn deinit(self: *Sidebar) void {
    c.g_object_unref(self.thumb_label);
    self.outline_targets.deinit(self.allocator);
    self.annot_targets.deinit(self.allocator);
    self.thumb_cache.deinit();
    self.thumb_layout.deinit();
    self.allocator.destroy(self);
}

pub fn clear(self: *Sidebar, update_ui: bool) void {
    self.renderer = null;
    self.doc = null;
    self.annots_stale = false;
    self.outline_stale = false;
    self.thumb_cache.clear();
    self.thumb_layout.clear();
    self.outline_targets.clearRetainingCapacity();
    self.annot_targets.clearRetainingCapacity();
    if (update_ui) {
        c.gtk_list_box_remove_all(self.outline_list);
        c.gtk_stack_set_visible_child_name(self.outline_stack, "empty");
        c.gtk_list_box_remove_all(self.annot_list);
        c.gtk_stack_set_visible_child_name(self.annot_stack, "empty");
    }
}

pub fn loadDocument(self: *Sidebar, doc: *Document, renderer: *Renderer, surface_scale: f64) void {
    self.clear(true);
    self.renderer = renderer;
    self.doc = doc;
    self.surface_scale = surface_scale;

    // Populate thumbnail layout
    self.thumb_layout.setPages(doc.page_sizes) catch {};
    const vp = Canvas.getViewport(self.thumb_canvas);
    if (vp.w > 40 and vp.h > 40) {
        self.thumb_layout.setViewport(@floatFromInt(vp.w), @floatFromInt(vp.h));
    }
    Canvas.setVirtualSize(self.thumb_canvas, self.thumb_layout.total_width, self.thumb_layout.total_height);
    Canvas.setScroll(self.thumb_canvas, 0.0, 0.0);

    c.gtk_stack_set_visible_child_name(self.stack, if (self.showOutline(doc)) "outline" else "pages");

    // Annotations list is built lazily, when its tab is first shown
    self.refreshAnnotations();

    if (self.visible) {
        self.scheduleVisibleThumbnails();
    }
    Canvas.queueDraw(self.thumb_canvas);
}

/// After the document's pages changed (their number, order, sizes or rotation): lay the
/// thumbnails out again, and list the outline and annotations again, keeping the tab
/// shown. Their renders are left to the caller.
pub fn pagesChanged(self: *Sidebar) void {
    const doc = self.doc orelse return;
    self.thumb_cache.remapPages(doc.render_map);
    self.thumb_layout.setPages(doc.page_sizes) catch {};
    Canvas.setVirtualSize(self.thumb_canvas, self.thumb_layout.total_width, self.thumb_layout.total_height);
    self.outline_stale = true;
    self.rebuildOutlineIfShown();
    self.refreshAnnotations();
    if (self.visible) Canvas.queueDraw(self.thumb_canvas);
}

fn rebuildOutlineIfShown(self: *Sidebar) void {
    if (!self.outline_stale or !self.tabShown("outline")) return;
    const doc = self.doc orelse return;
    self.outline_stale = false;
    _ = self.showOutline(doc);
}

/// List `doc`'s outline, or say it has none; true if it has one
fn showOutline(self: *Sidebar, doc: *Document) bool {
    const outline = doc.getOutline();
    self.populateOutline(outline);
    c.gtk_stack_set_visible_child_name(self.outline_stack, if (outline.len > 0) "list" else "empty");
    return outline.len > 0;
}

fn refreshThumbsIfVisible(self: *Sidebar) void {
    if (!self.visible) return;
    self.scheduleVisibleThumbnails();
    Canvas.queueDraw(self.thumb_canvas);
}

/// Lay the thumbnails out as the pages are: side by side in dual mode, with or without
/// a cover, and from the right
pub fn setPageLayout(self: *Sidebar, dual: bool, odd_left: bool, rtl: bool) void {
    self.thumb_layout.dual = dual;
    self.thumb_layout.odd_left = odd_left;
    self.thumb_layout.rtl = rtl;
    if (self.thumb_layout.pageCount() == 0) return;
    self.thumb_layout.recompute();
    Canvas.setVirtualSize(self.thumb_canvas, self.thumb_layout.total_width, self.thumb_layout.total_height);
    self.refreshThumbsIfVisible();
}

pub fn setVisible(self: *Sidebar, visible: bool) void {
    self.visible = visible;
    self.refreshThumbsIfVisible();
    self.rebuildOutlineIfShown();
    self.rebuildAnnotationsIfShown();
}

pub fn setActivePage(self: *Sidebar, page_index: usize) void {
    if (self.active_page == page_index) return;
    self.active_page = page_index;
    if (self.visible) {
        Canvas.queueDraw(self.thumb_canvas);
    }
}

/// Take ownership of a completed thumbnail render.
pub fn acceptRender(self: *Sidebar, key: CacheKey, tex: draw.Texture, byte_len: usize) void {
    if (self.thumb_layout.pageCount() == 0) {
        draw.unref(tex);
        return;
    }
    self.thumb_cache.put(key, tex, byte_len) catch {
        draw.unref(tex);
    };
    Canvas.queueDraw(self.thumb_canvas);
}

pub fn scheduleVisibleThumbnails(self: *Sidebar) void {
    if (!self.visible) return;
    const r = self.renderer orelse return;
    if (self.thumb_layout.pageCount() == 0) return;

    const sy = Canvas.getScroll(self.thumb_canvas).y;

    const eff_scale = self.thumb_layout.effectiveRenderScale(self.surface_scale);
    const s_key = self.thumb_layout.scaleKey(self.surface_scale);
    const range = self.thumb_layout.visibleRange(sy, self.thumb_layout.viewport_height, THUMB_PREFETCH);
    const center = self.thumb_layout.currentPage(sy, self.thumb_layout.viewport_height);

    var p = range.start;
    while (p < range.end) : (p += 1) {
        const key: CacheKey = .{ .page_index = p, .scale_key = s_key };
        if (self.thumb_cache.hasFresh(key)) continue;
        const dist: u32 = @intCast(if (p >= center) p - center else center - p);
        r.enqueue(.{ .target = .thumb, .cache_key = key }, eff_scale, THUMB_PRIORITY_BASE + dist, null);
    }
}

pub fn invalidateThumbPage(self: *Sidebar, page_index: usize) void {
    self.thumb_cache.invalidatePage(page_index);
    self.refreshThumbsIfVisible();
}

pub fn invalidateAllThumbs(self: *Sidebar) void {
    self.thumb_cache.invalidateAll();
    self.refreshThumbsIfVisible();
}

/// Mark the annotations list out of date (document load, undo/redo). It is rebuilt
/// now if the Annotations tab is showing, otherwise the first time it is shown.
pub fn refreshAnnotations(self: *Sidebar) void {
    self.annots_stale = true;
    self.rebuildAnnotationsIfShown();
}

/// Replace only the rows of `page_index` after an edit on that page.
pub fn refreshPageAnnotations(self: *Sidebar, page_index: usize) void {
    // A pending full rebuild will pick this page up as well
    if (self.annots_stale) return;
    const doc = self.doc orelse return;

    const start = std.sort.partitionPoint(AnnotTarget, self.annot_targets.items, page_index, struct {
        fn before(page: usize, t: AnnotTarget) bool {
            return t.page < page;
        }
    }.before);
    var end = start;
    while (end < self.annot_targets.items.len and self.annot_targets.items[end].page == page_index) end += 1;

    for (start..end) |_| {
        const row = c.gtk_list_box_get_row_at_index(self.annot_list, @intCast(start)) orelse break;
        c.gtk_list_box_remove(self.annot_list, cast(*c.GtkWidget, row));
    }
    self.annot_targets.replaceRange(self.allocator, start, end - start, &.{}) catch {};

    self.insertPageRows(doc, page_index, start);
    self.updateAnnotEmptyState();
}

fn tabShown(self: *const Sidebar, tab: []const u8) bool {
    if (!self.visible) return false;
    const name = c.gtk_stack_get_visible_child_name(self.stack) orelse return false;
    return std.mem.eql(u8, std.mem.span(name), tab);
}

fn rebuildAnnotationsIfShown(self: *Sidebar) void {
    if (!self.annots_stale or !self.tabShown("annots")) return;
    const doc = self.doc orelse return;
    self.annots_stale = false;

    c.gtk_list_box_remove_all(self.annot_list);
    self.annot_targets.clearRetainingCapacity();
    for (0..doc.pageCount()) |page_idx| {
        self.insertPageRows(doc, page_idx, self.annot_targets.items.len);
    }
    self.updateAnnotEmptyState();
}

fn updateAnnotEmptyState(self: *Sidebar) void {
    c.gtk_stack_set_visible_child_name(self.annot_stack, if (self.annot_targets.items.len > 0) "list" else "empty");
}

/// Insert rows (and targets) for every non-widget annotation on `page_idx` starting at row `pos`.
fn insertPageRows(self: *Sidebar, doc: *Document, page_idx: usize, pos: usize) void {
    var at = pos;
    const annots = doc.getPageAnnots(page_idx);
    for (annots) |a| {
        if (a.annot_type == .widget) continue;
        // Replies are counted in the row of what they answer
        if (a.in_reply_to != 0) continue;

        self.annot_targets.insert(self.allocator, at, .{
            .page = page_idx,
            .y_pt = @max(0.0, a.rect.y0 - 24.0),
            .obj_num = a.obj_num,
            .is_freetext = (a.annot_type == .free_text),
        }) catch continue;
        c.gtk_list_box_insert(self.annot_list, annotRow(doc, page_idx, a, replyCount(annots, a.obj_num)), @intCast(at));
        at += 1;
    }
}

/// What annotations of PDF subtype `name` are called, and their icon
fn annotKind(name: []const u8) struct { [*:0]const u8, [*:0]const u8 } {
    const kinds = [_]struct { []const u8, [*:0]const u8, [*:0]const u8 }{
        .{ "Highlight", "Highlight", "marker-symbolic" },
        .{ "Underline", "Underline", "format-text-underline-symbolic" },
        .{ "StrikeOut", "Strikeout", "format-text-strikethrough-symbolic" },
        .{ "Squiggly", "Squiggly Underline", "format-text-underline-symbolic" },
        .{ "FreeText", "Text", "insert-text-symbolic" },
        .{ "Text", "Note", "sticky-note-symbolic" },
        .{ "Caret", "Insertion", "insert-caret-symbolic" },
        .{ "Ink", "Drawing", "document-edit-symbolic" },
        .{ "Stamp", "Stamp", "image-x-generic-symbolic" },
        .{ "Square", "Rectangle", "shape-rectangle-symbolic" },
        .{ "Circle", "Ellipse", "shape-ellipse-symbolic" },
        .{ "Line", "Line", "shape-arrow-symbolic" },
        .{ "Polygon", "Polygon", "shape-polygon-symbolic" },
        .{ "PolyLine", "Polyline", "shape-polygon-symbolic" },
        .{ "FileAttachment", "Attachment", "mail-attachment-symbolic" },
        .{ "Redact", "Redaction", "redact-symbolic" },
    };
    for (kinds) |k| if (std.mem.eql(u8, k[0], name)) return .{ k[1], k[2] };
    return .{ "Annotation", "bookmark-new-symbolic" };
}

/// A row for annotation `a` of page `page_idx`, as Papers lists them: the page and who
/// wrote it, then what it says, or the text it marks, beside a bar of its colour
fn annotRow(doc: *Document, page_idx: usize, a: PageAnnot, replies: usize) *c.GtkWidget {
    const row = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 4);
    c.gtk_widget_set_margin_start(row, 8);
    c.gtk_widget_set_margin_end(row, 8);
    c.gtk_widget_set_margin_top(row, 6);
    c.gtk_widget_set_margin_bottom(row, 6);

    const name, const icon_name = annotKind(a.subtypeName());

    // Page N · · · author
    const header = cast(*c.GtkBox, c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 6));
    var pbuf: [80]u8 = undefined;
    const page_txt = if (doc.pageLabel(page_idx)) |l|
        std.fmt.bufPrintSentinel(&pbuf, "Page {s}", .{l}, 0) catch ""
    else
        std.fmt.bufPrintSentinel(&pbuf, "Page {d}", .{page_idx + 1}, 0) catch "";
    const page_lbl = c.gtk_label_new(page_txt.ptr);
    c.gtk_widget_add_css_class(page_lbl, "heading");
    c.gtk_box_append(header, page_lbl);
    const icon = c.gtk_image_new_from_icon_name(icon_name);
    c.gtk_widget_add_css_class(icon, "dim-label");
    c.gtk_widget_set_tooltip_text(icon, name);
    c.gtk_box_append(header, icon);
    const author_lbl = c.gtk_label_new(if (a.author) |s| s.ptr else "");
    c.gtk_widget_add_css_class(author_lbl, "dim-label");
    c.gtk_widget_add_css_class(author_lbl, "caption");
    c.gtk_label_set_xalign(cast(*c.GtkLabel, author_lbl), 1.0);
    c.gtk_label_set_ellipsize(cast(*c.GtkLabel, author_lbl), c.PANGO_ELLIPSIZE_END);
    c.gtk_widget_set_hexpand(author_lbl, 1);
    c.gtk_box_append(header, author_lbl);
    c.gtk_box_append(cast(*c.GtkBox, row), cast(*c.GtkWidget, header));

    // ▌ What it says or marks, else what it is
    const body = cast(*c.GtkBox, c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 8));
    if (a.has_color) {
        const bar = c.gtk_drawing_area_new();
        c.gtk_widget_set_size_request(bar, 4, -1);
        c.gtk_drawing_area_set_draw_func(cast(*c.GtkDrawingArea, bar), &drawColorBar, @ptrFromInt(packColor(a.color)), null);
        c.gtk_box_append(body, bar);
    }
    // A picture shows itself, named in its tooltip
    if (a.annot_type == .stamp) if (stampPreview(doc, page_idx, a)) |picture| {
        if (a.contents) |file| c.gtk_widget_set_tooltip_text(picture, file.ptr);
        c.gtk_box_append(body, picture);
        c.gtk_box_append(cast(*c.GtkBox, row), cast(*c.GtkWidget, body));
        appendReplyCount(cast(*c.GtkBox, row), replies);
        return row;
    };
    const text = a.marked_text orelse a.contents;
    var buf: [400]u8 = undefined;
    const shown: [:0]const u8 = if (text) |t| oneLine(&buf, t) else "";
    const text_lbl = c.gtk_label_new(if (shown.len > 0) shown.ptr else name);
    if (shown.len == 0) c.gtk_widget_add_css_class(text_lbl, "dim-label");
    const tl = cast(*c.GtkLabel, text_lbl);
    c.gtk_label_set_xalign(tl, 0.0);
    c.gtk_label_set_wrap(tl, 1);
    c.gtk_label_set_wrap_mode(tl, c.PANGO_WRAP_WORD_CHAR);
    c.gtk_label_set_lines(tl, 4);
    c.gtk_label_set_ellipsize(tl, c.PANGO_ELLIPSIZE_END);
    c.gtk_widget_set_hexpand(text_lbl, 1);
    c.gtk_box_append(body, text_lbl);
    c.gtk_box_append(cast(*c.GtkBox, row), cast(*c.GtkWidget, body));
    appendReplyCount(cast(*c.GtkBox, row), replies);
    return row;
}

/// "N replies" under an annotation's row, if it has any
fn appendReplyCount(row: *c.GtkBox, replies: usize) void {
    if (replies == 0) return;
    var buf: [32]u8 = undefined;
    const txt = std.fmt.bufPrintSentinel(&buf, "{d} {s}", .{ replies, if (replies == 1) "reply" else "replies" }, 0) catch return;
    const lbl = c.gtk_label_new(txt.ptr);
    c.gtk_widget_add_css_class(lbl, "dim-label");
    c.gtk_widget_add_css_class(lbl, "caption");
    c.gtk_label_set_xalign(cast(*c.GtkLabel, lbl), 0.0);
    c.gtk_box_append(row, lbl);
}

/// How many replies answer annotation `obj_num`, or its replies, among `annots`
fn replyCount(annots: []const PageAnnot, obj_num: i32) usize {
    var ids: [64]i32 = undefined;
    ids[0] = obj_num;
    var n: usize = 1;
    for (annots) |a| {
        if (a.in_reply_to == 0 or n == ids.len) continue;
        if (std.mem.indexOfScalar(i32, ids[0..n], a.in_reply_to) == null) continue;
        ids[n] = a.obj_num;
        n += 1;
    }
    return n - 1;
}

/// How big a picture's preview in its row is at most, in pixels
const PREVIEW_MAX = .{ .w = 72.0, .h = 72.0 };

/// Picture annotation `a` of page `page_idx`, drawn small: at most `PREVIEW_MAX`, and
/// never larger than on the page at 100%
fn stampPreview(doc: *Document, page_idx: usize, a: PageAnnot) ?*c.GtkWidget {
    const w_pt = a.rect.x1 - a.rect.x0;
    const h_pt = a.rect.y1 - a.rect.y0;
    if (w_pt <= 0 or h_pt <= 0) return null;
    const fit = @min(1.0, @min(PREVIEW_MAX.w / w_pt, PREVIEW_MAX.h / h_pt));
    // Twice the pixels, sharp on a HiDPI screen
    const pix = doc.renderAnnot(page_idx, a.obj_num, fit * 2.0, 0, false) orelse return null;
    // The texture owns the pixels, even when it can't be made
    const texture = draw.textureFromRgba(pix.samples, pix.len, pix.width, pix.height, pix.stride, true, &Document.freeSamples) orelse return null;
    defer draw.unref(texture);
    const picture = c.gtk_picture_new_for_paintable(@ptrCast(texture));
    c.gtk_picture_set_content_fit(cast(*c.GtkPicture, picture), c.GTK_CONTENT_FIT_CONTAIN);
    c.gtk_picture_set_can_shrink(cast(*c.GtkPicture, picture), 1);
    // A picture asks for as many pixels as its texture has, twice too many here: the
    // clamp holds it to its width, and it keeps its proportions in height
    const width: c_int = @intFromFloat(@round(w_pt * fit));
    const clamp = c.adw_clamp_new();
    c.adw_clamp_set_maximum_size(cast(*c.AdwClamp, clamp), width);
    c.adw_clamp_set_tightening_threshold(cast(*c.AdwClamp, clamp), width);
    c.adw_clamp_set_child(cast(*c.AdwClamp, clamp), picture);
    c.gtk_widget_set_halign(clamp, c.GTK_ALIGN_START);
    c.gtk_widget_set_size_request(clamp, width, -1);
    return clamp;
}

/// `text` trimmed, its line breaks turned to spaces, cut to fit `buf` on a character
fn oneLine(buf: []u8, text: []const u8) [:0]const u8 {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    var len = @min(trimmed.len, buf.len - 1);
    // Not in the middle of a UTF-8 character
    while (len < trimmed.len and len > 0 and trimmed[len] & 0xC0 == 0x80) len -= 1;
    for (trimmed[0..len], buf[0..len]) |ch, *out| out.* = if (ch == '\n' or ch == '\r') ' ' else ch;
    buf[len] = 0;
    return buf[0..len :0];
}

/// An RGB colour in a pointer's worth of bits, for a draw function's user data
fn packColor(rgb: [3]f32) usize {
    var v: usize = 0;
    for (rgb) |ch| v = (v << 8) | @as(usize, @intFromFloat(@round(std.math.clamp(ch, 0.0, 1.0) * 255.0)));
    return v | (1 << 24);
}

fn drawColorBar(_: ?*c.GtkDrawingArea, cr: ?*c.cairo_t, w: c_int, h: c_int, data: ?*anyopaque) callconv(.c) void {
    const v = @intFromPtr(data);
    const ch = struct {
        fn at(packed_v: usize, shift: u5) f64 {
            return @as(f64, @floatFromInt((packed_v >> shift) & 0xFF)) / 255.0;
        }
    };
    c.cairo_set_source_rgb(cr, ch.at(v, 16), ch.at(v, 8), ch.at(v, 0));
    c.cairo_rectangle(cr, 0, 0, @floatFromInt(w), @floatFromInt(h));
    c.cairo_fill(cr);
}

const ListTab = struct {
    stack: *c.GtkStack,
    list: *c.GtkListBox,
};

fn createListTab(
    parent_stack: *c.GtkStack,
    name: [*:0]const u8,
    title: [*:0]const u8,
    icon_name: [*:0]const u8,
    empty_title: [*:0]const u8,
    empty_desc: [*:0]const u8,
) ListTab {
    const inner_stack: *c.GtkStack = cast(*c.GtkStack, c.gtk_stack_new());
    const empty: *c.AdwStatusPage = cast(*c.AdwStatusPage, c.adw_status_page_new());
    c.adw_status_page_set_title(empty, empty_title);
    c.adw_status_page_set_description(empty, empty_desc);
    c.adw_status_page_set_icon_name(empty, icon_name);
    _ = c.gtk_stack_add_named(inner_stack, cast(*c.GtkWidget, empty), "empty");

    const list: *c.GtkListBox = cast(*c.GtkListBox, c.gtk_list_box_new());
    c.gtk_widget_add_css_class(cast(*c.GtkWidget, list), "navigation-sidebar");
    c.gtk_list_box_set_selection_mode(list, c.GTK_SELECTION_SINGLE);

    const scrolled: *c.GtkScrolledWindow = cast(*c.GtkScrolledWindow, c.gtk_scrolled_window_new());
    c.gtk_scrolled_window_set_policy(scrolled, c.GTK_POLICY_NEVER, c.GTK_POLICY_AUTOMATIC);
    c.gtk_scrolled_window_set_child(scrolled, cast(*c.GtkWidget, list));
    _ = c.gtk_stack_add_named(inner_stack, cast(*c.GtkWidget, scrolled), "list");
    c.gtk_stack_set_visible_child_name(inner_stack, "empty");

    const page = c.gtk_stack_add_titled(parent_stack, cast(*c.GtkWidget, inner_stack), name, title);
    c.gtk_stack_page_set_icon_name(page, icon_name);
    return .{ .stack = inner_stack, .list = list };
}

/// The page's printed label, as in the page entry, or its number if the PDF has none
fn appendPageLabel(row_box: *c.GtkBox, doc: ?*Document, page_idx: usize) void {
    const label = if (doc) |d| d.pageLabel(page_idx) else null;
    var pbuf: [64]u8 = undefined;
    const ptxt = if (label) |l|
        std.mem.printSentinel(&pbuf, "{s}", .{l}, 0) catch ""
    else
        std.mem.printSentinel(&pbuf, "{d}", .{page_idx + 1}, 0) catch "";
    const page_lbl: *c.GtkLabel = cast(*c.GtkLabel, c.gtk_label_new(ptxt.ptr));
    c.gtk_widget_add_css_class(cast(*c.GtkWidget, page_lbl), "dim-label");
    c.gtk_box_append(row_box, cast(*c.GtkWidget, page_lbl));
}

fn rowIndex(row: *c.GtkListBoxRow, len: usize) ?usize {
    const idx_i = c.gtk_list_box_row_get_index(row);
    if (idx_i < 0) return null;
    const idx: usize = @intCast(idx_i);
    return if (idx < len) idx else null;
}

fn populateOutline(self: *Sidebar, items: []const OutlineItem) void {
    c.gtk_list_box_remove_all(self.outline_list);
    self.outline_targets.clearRetainingCapacity();

    for (items) |it| {
        self.outline_targets.append(self.allocator, .{
            .page = it.page,
            .y_pt = it.y_pt,
        }) catch continue;

        const row_box: *c.GtkBox = cast(*c.GtkBox, c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 6));
        const indent: c_int = @intCast(@as(u32, @min(it.depth, 6)) * 14 + 6);
        c.gtk_widget_set_margin_start(cast(*c.GtkWidget, row_box), indent);
        c.gtk_widget_set_margin_end(cast(*c.GtkWidget, row_box), 6);
        c.gtk_widget_set_margin_top(cast(*c.GtkWidget, row_box), 4);
        c.gtk_widget_set_margin_bottom(cast(*c.GtkWidget, row_box), 4);

        const title_lbl: *c.GtkLabel = cast(*c.GtkLabel, c.gtk_label_new(it.title.ptr));
        c.gtk_label_set_xalign(title_lbl, 0.0);
        c.gtk_label_set_ellipsize(title_lbl, c.PANGO_ELLIPSIZE_END);
        c.gtk_widget_set_hexpand(cast(*c.GtkWidget, title_lbl), 1);
        c.gtk_box_append(row_box, cast(*c.GtkWidget, title_lbl));

        if (it.page) |p| appendPageLabel(row_box, self.doc, p);

        c.gtk_list_box_append(self.outline_list, cast(*c.GtkWidget, row_box));
    }
}

// ---------------- Search results ----------------

/// Show the search entry and results in place of the views, or go back to them
pub fn setSearchMode(self: *Sidebar, on: bool) void {
    c.gtk_widget_set_visible(self.search_bar, @intFromBool(on));
    c.gtk_stack_set_visible_child_name(self.content, if (on) "search" else "views");
    c.adw_toolbar_view_set_reveal_bottom_bars(self.toolbar_view, @intFromBool(!on));
    if ((c.gtk_toggle_button_get_active(self.search_toggle) != 0) != on) {
        c.gtk_toggle_button_set_active(self.search_toggle, @intFromBool(on));
    }
}

pub fn searchOptions(self: *const Sidebar) Search.Options {
    return .{
        .case_sensitive = self.searchOption("case-sensitive"),
        .whole_words = self.searchOption("whole-words"),
        .ignore_accents = self.searchOption("ignore-accents"),
        .regex = self.searchOption("regex"),
    };
}

fn searchOption(self: *const Sidebar, name: [*:0]const u8) bool {
    const act = c.g_action_map_lookup_action(self.search_options, name) orelse return false;
    const state = c.g_action_get_state(act) orelse return false;
    defer c.g_variant_unref(state);
    return c.g_variant_get_boolean(state) != 0;
}

fn onSearchOptionChanged(_: *c.GObject, _: ?*c.GParamSpec, userdata: ?*anyopaque) callconv(.c) void {
    const self: *Sidebar = cast(*Sidebar, userdata orelse return);
    if (self.on_search_options) |cb| cb(self.jump_userdata);
}

pub fn setSearchStatus(self: *Sidebar, text: [*:0]const u8) void {
    c.gtk_label_set_text(self.search_count, text);
}

/// `n` matches were inserted into `search.matches` at `pos`
pub fn searchInserted(self: *Sidebar, pos: usize, n: usize) void {
    // The items' strings go unused: a row reads its match by position
    var left = n;
    var at = pos;
    while (left > 0) {
        const k = @min(left, 64);
        var chunk: [65]?[*:0]const u8 = @splat(null);
        for (chunk[0..k]) |*e| e.* = "";
        c.gtk_string_list_splice(self.results_model, @intCast(at), 0, @ptrCast(&chunk));
        at += k;
        left -= k;
    }
}

/// `search.matches` was emptied
pub fn searchCleared(self: *Sidebar) void {
    const n = c.g_list_model_get_n_items(cast(*c.GListModel, self.results_model));
    if (n > 0) c.gtk_string_list_splice(self.results_model, 0, n, null);
}

/// Mark match `index` as the current one, and bring it into view
pub fn selectSearchResult(self: *Sidebar, index: usize) void {
    if (index >= c.g_list_model_get_n_items(cast(*c.GListModel, self.results_model))) return;
    self.selecting_result = true;
    defer self.selecting_result = false;
    c.gtk_single_selection_set_selected(self.results_selection, @intCast(index));
    c.gtk_list_view_scroll_to(self.results_view, @intCast(index), c.GTK_LIST_SCROLL_NONE, null);
}

fn onResultSelected(sel: *c.GtkSingleSelection, _: ?*c.GParamSpec, userdata: ?*anyopaque) callconv(.c) void {
    const self: *Sidebar = cast(*Sidebar, userdata orelse return);
    if (self.selecting_result) return;
    const idx = c.gtk_single_selection_get_selected(sel);
    if (idx == c.GTK_INVALID_LIST_POSITION) return;
    if (self.on_search_result) |cb| cb(self.jump_userdata, idx);
}

fn onResultSetup(_: *c.GtkSignalListItemFactory, object: *c.GObject, _: ?*anyopaque) callconv(.c) void {
    const row: *c.GtkBox = cast(*c.GtkBox, c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 6));
    c.gtk_widget_set_margin_top(cast(*c.GtkWidget, row), 4);
    c.gtk_widget_set_margin_bottom(cast(*c.GtkWidget, row), 4);
    const text: *c.GtkLabel = cast(*c.GtkLabel, c.gtk_label_new(null));
    c.gtk_label_set_xalign(text, 0.0);
    c.gtk_label_set_ellipsize(text, c.PANGO_ELLIPSIZE_END);
    c.gtk_widget_set_hexpand(cast(*c.GtkWidget, text), 1);
    c.gtk_box_append(row, cast(*c.GtkWidget, text));
    const page: *c.GtkLabel = cast(*c.GtkLabel, c.gtk_label_new(null));
    c.gtk_widget_add_css_class(cast(*c.GtkWidget, page), "dim-label");
    c.gtk_box_append(row, cast(*c.GtkWidget, page));
    c.gtk_list_item_set_child(cast(*c.GtkListItem, object), cast(*c.GtkWidget, row));
}

fn onResultBind(_: *c.GtkSignalListItemFactory, object: *c.GObject, userdata: ?*anyopaque) callconv(.c) void {
    const self: *Sidebar = cast(*Sidebar, userdata orelse return);
    const item = cast(*c.GtkListItem, object);
    const row = c.gtk_list_item_get_child(item) orelse return;
    const text: *c.GtkLabel = cast(*c.GtkLabel, c.gtk_widget_get_first_child(row) orelse return);
    const page: *c.GtkLabel = cast(*c.GtkLabel, c.gtk_widget_get_last_child(row) orelse return);
    const search = self.search orelse return;
    const pos: usize = c.gtk_list_item_get_position(item);
    if (pos >= search.matches.items.len) return;
    const m = search.matches.items[pos];

    var markup_buf: [512]u8 = undefined;
    c.gtk_label_set_markup(text, resultMarkup(&markup_buf, m.context, m.match_start, m.match_len).ptr);

    var num_buf: [24]u8 = undefined;
    const label: [:0]const u8 = (if (self.doc) |d| d.pageLabel(m.page_index) else null) orelse
        (std.fmt.bufPrintSentinel(&num_buf, "{d}", .{m.page_index + 1}, 0) catch "");
    c.gtk_label_set_text(page, label.ptr);
}

/// The match in bold within its line, from a few words before it, as Pango markup
fn resultMarkup(buf: []u8, context: ?[:0]const u8, match_start: usize, match_len: usize) [:0]const u8 {
    const line = context orelse return "";
    if (match_start + match_len > line.len) return "";
    // Start up to ~24 bytes before the match, at a word, never inside a character
    var from = match_start -| 24;
    if (from > 0) {
        if (std.mem.indexOfScalarPos(u8, line[0..match_start], from, ' ')) |sp| from = sp + 1;
        while (from < match_start and (line[from] & 0xC0) == 0x80) from += 1;
    }
    var w: std.Io.Writer = .fixed(buf[0 .. buf.len - 1]);
    writeEscaped(&w, line[from..match_start]);
    w.writeAll("<b>") catch {};
    writeEscaped(&w, line[match_start..][0..match_len]);
    w.writeAll("</b>") catch {};
    writeEscaped(&w, line[match_start + match_len ..]);
    const n = w.end;
    buf[n] = 0;
    return buf[0..n :0];
}

fn writeEscaped(w: *std.Io.Writer, s: []const u8) void {
    for (s) |ch| {
        const done = switch (ch) {
            '<' => w.writeAll("&lt;"),
            '>' => w.writeAll("&gt;"),
            '&' => w.writeAll("&amp;"),
            '\'' => w.writeAll("&apos;"),
            '"' => w.writeAll("&quot;"),
            else => w.writeByte(ch),
        };
        done catch return;
    }
}

// ---------------- Callbacks ----------------

fn onStackVisibleChildNotify(_: *c.GtkStack, _: ?*c.GParamSpec, userdata: ?*anyopaque) callconv(.c) void {
    const self: *Sidebar = cast(*Sidebar, userdata orelse return);
    self.rebuildOutlineIfShown();
    self.rebuildAnnotationsIfShown();
}

fn onOutlineRowActivated(_: *c.GtkListBox, row: *c.GtkListBoxRow, userdata: ?*anyopaque) callconv(.c) void {
    const self: *Sidebar = cast(*Sidebar, userdata orelse return);
    const idx = rowIndex(row, self.outline_targets.items.len) orelse return;
    const target = self.outline_targets.items[idx];
    if (target.page) |p| {
        self.on_jump(self.jump_userdata, p, target.y_pt);
    }
}

fn onAnnotRowActivated(_: *c.GtkListBox, row: *c.GtkListBoxRow, userdata: ?*anyopaque) callconv(.c) void {
    const self: *Sidebar = cast(*Sidebar, userdata orelse return);
    const idx = rowIndex(row, self.annot_targets.items.len) orelse return;
    const target = self.annot_targets.items[idx];
    self.on_annot_select(self.jump_userdata, target.page, target.y_pt, target.obj_num);
}

fn onAnnotListRightClick(_: *c.GtkGestureClick, _: c_int, x: f64, y: f64, userdata: ?*anyopaque) callconv(.c) void {
    const self: *Sidebar = cast(*Sidebar, userdata orelse return);
    const row = c.gtk_list_box_get_row_at_y(self.annot_list, @intFromFloat(y)) orelse return;
    const idx = rowIndex(row, self.annot_targets.items.len) orelse return;
    c.gtk_list_box_select_row(self.annot_list, row);
    const target = self.annot_targets.items[idx];
    self.on_annot_context(
        self.jump_userdata,
        target.page,
        target.y_pt,
        target.obj_num,
        target.is_freetext,
        cast(*c.GtkWidget, self.annot_list),
        self.root,
        x,
        y,
    );
}

fn onThumbSnapshot(userdata: ?*anyopaque, snapshot: draw.Snapshot, width: c_int, height: c_int) void {
    const self: *Sidebar = cast(*Sidebar, userdata orelse return);
    if (self.thumb_layout.pageCount() == 0) return;

    const scroll = Canvas.getScroll(self.thumb_canvas);
    const sx = scroll.x;
    const sy = scroll.y;

    const s_key = self.thumb_layout.scaleKey(self.surface_scale);
    // From one row above, so a label or highlight reaching into view is drawn
    const vis = self.thumb_layout.visibleRange(@max(0.0, sy - THUMB_GAP), @as(f64, @floatFromInt(height)) + THUMB_GAP, 0);
    _ = width;
    var fg: c.GdkRGBA = undefined;
    c.gtk_widget_get_color(self.thumb_canvas, &fg);
    c.pango_layout_set_text(self.thumb_label, "0", 1);
    var label_w: c_int = 0;
    var label_hi: c_int = 0;
    c.pango_layout_get_pixel_size(self.thumb_label, &label_w, &label_hi);
    const label_h: f32 = @floatFromInt(label_hi);

    var p = vis.start;
    while (p < vis.end) : (p += 1) {
        const rect = self.thumb_layout.page_rects[p];
        const rx: f32 = @floatCast(rect.x - sx);
        const ry: f32 = @floatCast(rect.y - sy);
        const rw: f32 = @floatCast(rect.width);
        const rh: f32 = @floatCast(rect.height);

        const label_y = ry + rh + @as(f32, @floatCast(THUMB_LABEL_GAP));
        if (p == self.active_page) {
            // A rounded card behind the current page and its label, as in Papers
            const pad = THUMB_HIGHLIGHT_PAD;
            const card_h = label_y + label_h + pad * 0.5 - (ry - pad);
            draw.roundedRect(snapshot, rx - pad, ry - pad, rw + 2.0 * pad, card_h, 10.0, .{ fg.red, fg.green, fg.blue, 0.1 });
        }

        draw.pageShadow(snapshot, rx, ry, rw, rh);
        draw.rect(snapshot, rx, ry, rw, rh, .{ 1.0, 1.0, 1.0, 1.0 });

        const key: CacheKey = .{ .page_index = p, .scale_key = s_key };
        if (self.thumb_cache.get(key)) |tex| {
            draw.texture(snapshot, tex, rx, ry, rw, rh, false);
        } else if (self.thumb_cache.getBestFallback(key)) |fb| {
            draw.texture(snapshot, fb.handle, rx, ry, rw, rh, true);
        }

        // The page's printed label, or its number
        var num_buf: [24]u8 = undefined;
        const label: [:0]const u8 = (if (self.doc) |d| d.pageLabel(p) else null) orelse
            (std.fmt.bufPrintSentinel(&num_buf, "{d}", .{p + 1}, 0) catch "");
        c.pango_layout_set_text(self.thumb_label, label.ptr, @intCast(label.len));
        var lw: c_int = 0;
        var lh: c_int = 0;
        c.pango_layout_get_pixel_size(self.thumb_label, &lw, &lh);
        const lx = rx + (rw - @as(f32, @floatFromInt(lw))) * 0.5;
        draw.layout(snapshot, self.thumb_label, lx, label_y, .{ fg.red, fg.green, fg.blue, 0.7 });
    }
}

fn onThumbResize(userdata: ?*anyopaque, width: c_int, height: c_int) void {
    const self: *Sidebar = cast(*Sidebar, userdata orelse return);
    if (width < 40 or height < 40) return;
    self.thumb_layout.setViewport(@floatFromInt(width), @floatFromInt(height));
    Canvas.setVirtualSize(self.thumb_canvas, self.thumb_layout.total_width, self.thumb_layout.total_height);
    self.scheduleVisibleThumbnails();
}

fn onThumbScroll(userdata: ?*anyopaque, _: f64, _: f64) void {
    const self: *Sidebar = cast(*Sidebar, userdata orelse return);
    self.scheduleVisibleThumbnails();
}

fn onThumbScaleChanged(userdata: ?*anyopaque, scale: f64) void {
    const self: *Sidebar = cast(*Sidebar, userdata orelse return);
    if (@abs(self.surface_scale - scale) < 1e-4) return;
    self.surface_scale = scale;
    self.scheduleVisibleThumbnails();
}

fn onThumbClick(_: *c.GtkGestureClick, _: c_int, x: f64, y: f64, userdata: ?*anyopaque) callconv(.c) void {
    const self: *Sidebar = cast(*Sidebar, userdata orelse return);
    const page = self.thumbAt(x, y) orelse return;
    self.on_jump(self.jump_userdata, page, 0.0);
}

fn onThumbRightClick(_: *c.GtkGestureClick, _: c_int, x: f64, y: f64, userdata: ?*anyopaque) callconv(.c) void {
    const self: *Sidebar = cast(*Sidebar, userdata orelse return);
    const page = self.thumbAt(x, y) orelse return;
    self.on_page_context(self.jump_userdata, page, self.thumb_canvas, x, y);
}

/// The thumbnail at (x, y) in the canvas
fn thumbAt(self: *const Sidebar, x: f64, y: f64) ?usize {
    if (self.thumb_layout.pageCount() == 0) return null;
    const scroll = Canvas.getScroll(self.thumb_canvas);
    // A click on a page's label, in the gap below it, picks that page too
    const hit = self.thumb_layout.hitTest(x + scroll.x, y + scroll.y) orelse
        self.thumb_layout.hitTest(x + scroll.x, y + scroll.y - THUMB_GAP * 0.75) orelse return null;
    return hit.page_index;
}
