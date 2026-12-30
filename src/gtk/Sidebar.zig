//! Document and start-page preview sidebar: tab switcher, search results, annotations,
//! and embedded `Thumbnails`, `Outline`, `Layers`, and `Signatures` sub-views.

const std = @import("std");
const Allocator = std.mem.Allocator;
const c = @import("c");

const Document = @import("core").Document;
const mupdf = @import("core").mupdf;
const PageAnnot = Document.PageAnnot;
const Renderer = @import("Renderer.zig");
const Search = @import("core").Search;
const ui = @import("ui.zig");
const draw = @import("draw.zig");
const Outline = @import("Sidebar/Outline.zig");
const Thumbnails = @import("Sidebar/Thumbnails.zig");
const Layers = @import("Sidebar/Layers.zig");
const Signatures = @import("Sidebar/Signatures.zig");
const signature_status = @import("signatures/status.zig");
const cast = ui.cast;
const connect = ui.connect;
const i18n = @import("i18n.zig");
const tr = i18n.tr;
const Sidebar = @This();

pub const OutlineKey = enum { rename, delete };
pub const Tab = enum { details, pages, outline, annots, signatures };

/// User interaction emitted by the sidebar to its owning window/preview.
pub const Event = union(enum) {
    jump: struct { page: usize, y_pt: f32 },
    select_annot: struct { page: usize, y_pt: f32, obj_num: i32 },
    annot_menu: struct { page: usize, y_pt: f32, obj_num: i32, annot_type: Document.AnnotType, widget: *c.GtkWidget, x: f64, y: f64 },
    page_menu: struct { page: usize, widget: *c.GtkWidget, x: f64, y: f64 },
    bookmark_menu: struct { index: usize, widget: *c.GtkWidget, x: f64, y: f64 },
    signature_menu: struct { obj_num: i32, widget: *c.GtkWidget, x: f64, y: f64 },
    bookmark_key: struct { index: usize, key: OutlineKey },
    search_result: usize,
    leave,
    tab_shown,
    signatures_checked: signature_status.Summary,
};

pub const ListMove = enum { up, down, first, last, page_up, page_down };

allocator: Allocator,
io: std.Io,
root: *c.GtkWidget,
header: *c.AdwHeaderBar,
toolbar_view: *c.AdwToolbarView,
search_toggle: *c.GtkToggleButton,
content: *c.GtkStack,
switcher: *c.GtkWidget,
preview: bool,
results_model: *c.GtkStringList,
results_selection: *c.GtkSingleSelection,
results_view: *c.GtkListView,
search: ?*const Search = null,
selecting_result: bool = false,
stack: *c.AdwViewStack,
annot_stack: *c.GtkStack,
annot_list: *c.GtkListBox,
thumbnails: Thumbnails,
outline: Outline,
layers: Layers,
signatures: Signatures,

on_event: *const fn (userdata: ?*anyopaque, event: Event) void,
userdata: ?*anyopaque,

annot_targets: std.ArrayList(AnnotTarget) = .empty,
renderer: ?*Renderer = null,
doc: ?*Document = null,
annots_stale: bool = false,
visible: bool = false,

const AnnotTarget = struct {
    page: usize,
    y_pt: f32,
    obj_num: i32,
    annot_type: Document.AnnotType,
};

pub const ListTab = struct {
    stack: *c.GtkStack,
    list: *c.GtkListBox,
};

pub fn emit(self: *Sidebar, event: Event) void {
    self.on_event(self.userdata, event);
}

/// Create a sidebar; pass non-null `details` as the first tab for a start-page preview sidebar.
pub fn create(
    allocator: Allocator,
    io: std.Io,
    thumbs: *ui.TextureCache,
    details: ?*c.GtkWidget,
    on_event: *const fn (userdata: ?*anyopaque, event: Event) void,
    userdata: ?*anyopaque,
) !*Sidebar {
    const self = try allocator.create(Sidebar);
    errdefer allocator.destroy(self);

    const toolbar_view: *c.AdwToolbarView = cast(*c.AdwToolbarView, c.adw_toolbar_view_new());
    const header: *c.AdwHeaderBar = cast(*c.AdwHeaderBar, c.adw_header_bar_new());
    c.adw_header_bar_set_title_widget(header, c.adw_window_title_new("Trapezist", ""));
    c.adw_toolbar_view_add_top_bar(toolbar_view, cast(*c.GtkWidget, header));

    const search_toggle_w = ui.iconToggle("system-search-symbolic", if (details == null) tr("Search Document") else tr("Search Text in Documents"));
    c.adw_header_bar_pack_start(header, search_toggle_w);

    const stack: *c.AdwViewStack = cast(*c.AdwViewStack, c.adw_view_stack_new());
    c.gtk_widget_set_vexpand(cast(*c.GtkWidget, stack), 1);

    const switcher: *c.AdwInlineViewSwitcher = cast(*c.AdwInlineViewSwitcher, c.adw_inline_view_switcher_new());
    c.adw_inline_view_switcher_set_stack(switcher, stack);
    c.adw_inline_view_switcher_set_display_mode(switcher, c.ADW_INLINE_VIEW_SWITCHER_ICONS);
    c.adw_inline_view_switcher_set_homogeneous(switcher, 1);
    const switcher_w = cast(*c.GtkWidget, switcher);
    c.gtk_widget_add_css_class(switcher_w, "flat");
    c.gtk_widget_set_hexpand(switcher_w, 1);
    c.gtk_widget_set_margin_start(switcher_w, 6);
    c.gtk_widget_set_margin_end(switcher_w, 6);
    c.gtk_widget_set_margin_top(switcher_w, 6);
    c.gtk_widget_set_margin_bottom(switcher_w, 6);
    c.adw_toolbar_view_add_bottom_bar(toolbar_view, switcher_w);

    if (details) |w| {
        _ = c.adw_view_stack_add_titled_with_icon(stack, w, @tagName(Tab.details), tr("Details"), "document-properties-symbolic");
    }

    const thumbnails = Thumbnails.create(allocator, stack, thumbs, self);
    const outline = Outline.create(allocator, stack);
    const annot_tab = createListTab(
        stack,
        .annots,
        tr("Annotations"),
        "chat-bubble-text-symbolic",
        tr("No Annotations"),
        tr("Highlights, notes and drawings appear here"),
    );
    const layers: Layers = .create(allocator, stack);
    const signatures: Signatures = .create(allocator, stack);

    const results_model = c.gtk_string_list_new(null).?;
    const results_selection = c.gtk_single_selection_new(cast(*c.GListModel, results_model)).?;
    c.gtk_single_selection_set_autoselect(results_selection, 0);
    c.gtk_single_selection_set_can_unselect(results_selection, 1);
    const factory = c.gtk_signal_list_item_factory_new().?;
    const results_view: *c.GtkListView = cast(*c.GtkListView, c.gtk_list_view_new(cast(*c.GtkSelectionModel, results_selection), factory));
    c.gtk_widget_add_css_class(cast(*c.GtkWidget, results_view), "navigation-sidebar");
    const results_scrolled = ui.scrolledFor(cast(*c.GtkWidget, results_view), .{});

    const content: *c.GtkStack = cast(*c.GtkStack, c.gtk_stack_new());
    _ = c.gtk_stack_add_named(content, cast(*c.GtkWidget, stack), "views");
    _ = c.gtk_stack_add_named(content, cast(*c.GtkWidget, results_scrolled), "search");
    c.adw_toolbar_view_set_content(toolbar_view, cast(*c.GtkWidget, content));

    self.* = .{
        .allocator = allocator,
        .io = io,
        .root = cast(*c.GtkWidget, toolbar_view),
        .header = header,
        .toolbar_view = toolbar_view,
        .search_toggle = cast(*c.GtkToggleButton, search_toggle_w),
        .content = content,
        .switcher = switcher_w,
        .preview = details != null,
        .results_model = results_model,
        .results_selection = results_selection,
        .results_view = results_view,
        .stack = stack,
        .annot_stack = annot_tab.stack,
        .annot_list = annot_tab.list,
        .thumbnails = thumbnails,
        .outline = outline,
        .layers = layers,
        .signatures = signatures,
        .on_event = on_event,
        .userdata = userdata,
    };

    connect(factory, "setup", &onResultSetup, self);
    connect(factory, "bind", &onResultBind, self);
    connect(results_selection, "notify::selected", &onResultSelected, self);
    connect(stack, "notify::visible-child", &onStackVisibleChildNotify, self);
    connect(annot_tab.list, "row-activated", &onAnnotRowActivated, self);
    ui.onContextMenu(cast(*c.GtkWidget, annot_tab.list), Sidebar, self, .{ .show = annotMenuAt, .keyboardPoint = annotMenuPoint });
    ui.onKey(self.root, false, &onRootKey, self);
    ui.onKey(annot_tab.list, false, &onListKey, null);
    ui.onKey(results_view, false, &onResultsKey, self);
    self.outline.connectSignals();
    self.thumbnails.connectSignals();
    self.signatures.connect();

    return self;
}

pub fn deinit(self: *Sidebar) void {
    self.outline.deinit();
    self.thumbnails.deinit();
    self.layers.deinit();
    self.signatures.deinit();
    self.annot_targets.deinit(self.allocator);
    self.allocator.destroy(self);
}

pub fn thumbCanvas(self: *const Sidebar) *c.GtkWidget {
    return self.thumbnails.canvas;
}

pub fn clear(self: *Sidebar, update_ui: bool) void {
    self.renderer = null;
    self.doc = null;
    self.annots_stale = false;
    self.outline.clear(update_ui);
    self.thumbnails.clear(update_ui);
    self.annot_targets.clearRetainingCapacity();
    if (update_ui) {
        c.gtk_list_box_remove_all(self.annot_list);
        c.gtk_stack_set_visible_child_name(self.annot_stack, "empty");
        self.layers.load(null);
        self.signatures.load(null);
    }
}

pub fn loadDocument(self: *Sidebar, doc: *Document, renderer: *Renderer, surface_scale: f64) void {
    self.clear(true);
    self.renderer = renderer;
    self.doc = doc;
    self.thumbnails.load(doc, surface_scale);
    self.layers.load(doc);
    self.signatures.load(doc);
    const has_outline = self.outline.show(doc);
    if (!self.preview) self.showTab(if (has_outline) .outline else .pages);
    self.thumbnails.refreshIfVisible();
    self.refreshAnnotations();
}

pub fn pagesChanged(self: *Sidebar) void {
    const doc = self.doc orelse return;
    self.thumbnails.pagesChanged(doc);
    self.outline.markStale(false);
    self.refreshAnnotations();
}

pub fn outlineChanged(self: *Sidebar) void {
    self.outline.markStale(true);
}

pub fn followChapter(self: *Sidebar, index: ?usize) void {
    self.outline.followChapter(index);
}

pub fn selectOutline(self: *Sidebar, index: usize) void {
    self.outline.select(index);
}

pub fn setPageLayout(self: *Sidebar, dual: bool, odd_left: bool, rtl: bool) void {
    self.thumbnails.setPageLayout(dual, odd_left, rtl);
}

pub fn setVisible(self: *Sidebar, visible: bool) void {
    self.visible = visible;
    self.shownChanged();
}

/// Bring the tab now showing, if any, up to date, and stop rendering thumbnails if hidden
fn shownChanged(self: *Sidebar) void {
    if (!self.tabShown(.pages)) if (self.renderer) |r| r.dropTarget(.thumb);
    self.thumbnails.followPage();
    self.thumbnails.refreshIfVisible();
    self.outline.rebuildIfShown();
    self.rebuildAnnotationsIfShown();
}

pub fn setActivePage(self: *Sidebar, page_index: usize) void {
    self.thumbnails.setActivePage(page_index);
}

pub fn thumbnailsRendered(self: *Sidebar) void {
    self.thumbnails.rendered();
}

pub fn scheduleVisibleThumbnails(self: *Sidebar) void {
    self.thumbnails.scheduleVisible();
}

/// Mark the annotations list stale; rebuilt when its tab is shown.
pub fn refreshAnnotations(self: *Sidebar) void {
    self.annots_stale = true;
    self.rebuildAnnotationsIfShown();
}

/// Incrementally replace annotation rows for `page_index`.
pub fn refreshPageAnnotations(self: *Sidebar, page_index: usize) void {
    if (self.annots_stale) return;
    if (!self.tabShown(.annots)) {
        self.annots_stale = true;
        return;
    }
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

pub fn showDocumentTabs(self: *Sidebar, shown: bool) void {
    c.gtk_widget_set_visible(self.switcher, @intFromBool(shown));
    c.gtk_widget_set_visible(cast(*c.GtkWidget, self.search_toggle), @intFromBool(shown or self.preview));
    if (!shown) self.showTab(.details);
}

fn viewsShown(self: *const Sidebar) bool {
    if (!self.visible) return false;
    const content_name = c.gtk_stack_get_visible_child_name(self.content) orelse return false;
    return std.mem.eql(u8, std.mem.span(content_name), "views");
}

pub fn documentTabShown(self: *const Sidebar) bool {
    if (!self.viewsShown()) return false;
    const name = c.adw_view_stack_get_visible_child_name(self.stack) orelse return false;
    return !std.mem.eql(u8, std.mem.span(name), @tagName(Tab.details));
}

pub fn tabShown(self: *const Sidebar, tab: Tab) bool {
    if (!self.viewsShown()) return false;
    const name = c.adw_view_stack_get_visible_child_name(self.stack) orelse return false;
    return std.mem.eql(u8, std.mem.span(name), @tagName(tab));
}

pub fn refreshSignatures(self: *Sidebar, io: std.Io, path: [:0]const u8, password: ?[:0]const u8) void {
    self.signatures.load(self.doc);
    self.signatures.check(io, path, password, false);
}

pub fn showSignatures(self: *Sidebar) void {
    if (c.adw_view_stack_page_get_visible(self.signatures.page) != 0) self.showTab(.signatures);
}

pub fn signaturesChecked(self: *Sidebar, summary: signature_status.Summary) void {
    self.emit(.{ .signatures_checked = summary });
}

pub fn jumpTo(self: *Sidebar, page: usize, y_pt: f32) void {
    self.emit(.{ .jump = .{ .page = page, .y_pt = y_pt } });
}

/// Create a scrollable list tab in `stack`, initially hidden.
pub fn listTab(stack: *c.AdwViewStack, name: [*:0]const u8, title: [*:0]const u8, icon: [*:0]const u8, mode: c.GtkSelectionMode) struct { page: *c.AdwViewStackPage, list: *c.GtkListBox } {
    const list: *c.GtkListBox = cast(*c.GtkListBox, c.gtk_list_box_new());
    c.gtk_widget_add_css_class(cast(*c.GtkWidget, list), "navigation-sidebar");
    c.gtk_list_box_set_selection_mode(list, mode);
    const scrolled = ui.scrolledFor(cast(*c.GtkWidget, list), .{});
    const page = c.adw_view_stack_add_titled_with_icon(stack, cast(*c.GtkWidget, scrolled), name, title, icon).?;
    c.adw_view_stack_page_set_visible(page, 0);
    return .{ .page = page, .list = list };
}

pub fn addView(self: *Sidebar, child: *c.GtkWidget, name: [*:0]const u8, title: [*:0]const u8, icon_name: [*:0]const u8) void {
    _ = c.adw_view_stack_add_titled_with_icon(self.stack, child, name, title, icon_name);
    c.adw_view_stack_set_visible_child(self.stack, child);
}

pub fn removeView(self: *Sidebar, child: *c.GtkWidget) void {
    if (c.adw_view_stack_get_visible_child(self.stack) == child) self.showTab(.pages);
    c.adw_view_stack_remove(self.stack, child);
}

fn showTab(self: *Sidebar, tab: Tab) void {
    c.adw_view_stack_set_visible_child_name(self.stack, @tagName(tab));
}

/// Switch to `tab` (if views are shown, or exit search view first) and focus its main widget.
pub fn focusTab(self: *Sidebar, tab: Tab) void {
    if (!self.viewsShown()) {
        c.gtk_stack_set_visible_child_name(self.content, "views");
        c.adw_toolbar_view_set_reveal_bottom_bars(self.toolbar_view, 1);
    }
    self.showTab(tab);
    self.shownChanged();
    self.focusCurrentTab();
}

/// Focus the active sidebar tab's primary list/canvas widget.
pub fn focusCurrentTab(self: *Sidebar) void {
    const content_name = c.gtk_stack_get_visible_child_name(self.content) orelse return;
    if (std.mem.eql(u8, std.mem.span(content_name), "search")) {
        const n = c.g_list_model_get_n_items(cast(*c.GListModel, self.results_model));
        if (n > 0 and c.gtk_single_selection_get_selected(self.results_selection) == c.GTK_INVALID_LIST_POSITION) {
            self.selectSearchResult(0);
        }
        _ = c.gtk_widget_grab_focus(cast(*c.GtkWidget, self.results_view));
        return;
    }
    const name = c.adw_view_stack_get_visible_child_name(self.stack) orelse return;
    const span = std.mem.span(name);
    if (std.mem.eql(u8, span, @tagName(Tab.outline))) {
        focusListBox(self.outline.list);
    } else if (std.mem.eql(u8, span, @tagName(Tab.pages))) {
        _ = c.gtk_widget_grab_focus(self.thumbnails.canvas);
    } else if (std.mem.eql(u8, span, @tagName(Tab.annots))) {
        focusListBox(self.annot_list);
    } else if (std.mem.eql(u8, span, @tagName(Tab.signatures))) {
        focusListBox(self.signatures.list);
    } else if (std.mem.eql(u8, span, "layers")) {
        focusListBox(self.layers.list);
    }
}

/// Cycle to the next (`delta > 0`) or previous (`delta < 0`) visible sidebar tab and focus it.
pub fn stepVisibleTab(self: *Sidebar, delta: isize) void {
    const pages = c.adw_view_stack_get_pages(self.stack) orelse return;
    defer c.g_object_unref(pages);
    const total = c.g_list_model_get_n_items(cast(*c.GListModel, pages));
    if (total == 0) return;

    const current_child = c.adw_view_stack_get_visible_child(self.stack);
    var visible_children: [16]*c.GtkWidget = undefined;
    var count: usize = 0;
    var cur_idx: usize = 0;

    var i: c.guint = 0;
    while (i < total and count < visible_children.len) : (i += 1) {
        const obj = c.g_list_model_get_item(cast(*c.GListModel, pages), i) orelse continue;
        defer c.g_object_unref(obj);
        const page = cast(*c.AdwViewStackPage, obj);
        if (c.adw_view_stack_page_get_visible(page) == 0) continue;
        const child = c.adw_view_stack_page_get_child(page) orelse continue;
        if (child == current_child) cur_idx = count;
        visible_children[count] = child;
        count += 1;
    }
    if (count < 2) return;
    const next_idx: usize = @intCast(@mod(@as(isize, @intCast(cur_idx)) + delta, @as(isize, @intCast(count))));
    c.adw_view_stack_set_visible_child(self.stack, visible_children[next_idx]);
    self.shownChanged();
    self.focusCurrentTab();
}

fn focusListBox(list: *c.GtkListBox) void {
    const row = c.gtk_list_box_get_selected_row(list) orelse firstVisibleRow(list);
    if (row) |r| {
        if (c.gtk_widget_get_visible(cast(*c.GtkWidget, r)) != 0 and
            c.gtk_widget_get_child_visible(cast(*c.GtkWidget, r)) != 0)
        {
            return focusRow(list, r);
        }
    }
    if (firstVisibleRow(list)) |r| focusRow(list, r);
}

fn isRowShown(widget: *c.GtkWidget) bool {
    return ui.isA(widget, c.gtk_list_box_row_get_type()) and
        c.gtk_widget_get_visible(widget) != 0 and
        c.gtk_widget_get_child_visible(widget) != 0;
}

fn firstVisibleRow(list: *c.GtkListBox) ?*c.GtkListBoxRow {
    var w = c.gtk_widget_get_first_child(cast(*c.GtkWidget, list));
    while (w) |cur| : (w = c.gtk_widget_get_next_sibling(cur)) {
        if (isRowShown(cur)) return cast(*c.GtkListBoxRow, cur);
    }
    return null;
}

fn lastVisibleRow(list: *c.GtkListBox) ?*c.GtkListBoxRow {
    var w = c.gtk_widget_get_last_child(cast(*c.GtkWidget, list));
    while (w) |cur| : (w = c.gtk_widget_get_prev_sibling(cur)) {
        if (isRowShown(cur)) return cast(*c.GtkListBoxRow, cur);
    }
    return null;
}

fn activeRow(list: *c.GtkListBox) ?*c.GtkListBoxRow {
    if (c.gtk_widget_get_root(cast(*c.GtkWidget, list))) |root| {
        if (c.gtk_root_get_focus(root)) |focused| {
            if (ui.isA(focused, c.gtk_list_box_row_get_type()) and
                c.gtk_widget_get_parent(focused) == cast(*c.GtkWidget, list))
            {
                return cast(*c.GtkListBoxRow, focused);
            }
            if (c.gtk_widget_get_ancestor(focused, c.gtk_list_box_row_get_type())) |anc| {
                if (c.gtk_widget_get_parent(anc) == cast(*c.GtkWidget, list)) {
                    return cast(*c.GtkListBoxRow, anc);
                }
            }
        }
    }
    return c.gtk_list_box_get_selected_row(list);
}

fn focusRow(list: *c.GtkListBox, row: *c.GtkListBoxRow) void {
    const mode = c.gtk_list_box_get_selection_mode(list);
    if (mode != c.GTK_SELECTION_NONE) {
        c.gtk_list_box_select_row(list, row);
        _ = c.gtk_widget_grab_focus(cast(*c.GtkWidget, row));
    } else {
        // For non-selectable lists (e.g. Layers), focus the inner toggle widget so Space toggles it.
        const child = c.gtk_list_box_row_get_child(row);
        if (child != null and c.gtk_widget_get_focusable(child) != 0) {
            _ = c.gtk_widget_grab_focus(child);
        } else {
            _ = c.gtk_widget_grab_focus(cast(*c.GtkWidget, row));
        }
    }
    scrollRowIntoView(list, row);
}

fn scrollRowIntoView(list: *c.GtkListBox, row: *c.GtkListBoxRow) void {
    const list_w = cast(*c.GtkWidget, list);
    const scrolled = c.gtk_widget_get_ancestor(list_w, c.gtk_scrolled_window_get_type()) orelse return;
    const adj = c.gtk_scrolled_window_get_vadjustment(cast(*c.GtkScrolledWindow, scrolled));
    var bounds: c.graphene_rect_t = undefined;
    if (c.gtk_widget_compute_bounds(cast(*c.GtkWidget, row), list_w, &bounds) == 0) return;
    const top: f64 = bounds.origin.y;
    const bottom = top + bounds.size.height;
    const value = c.gtk_adjustment_get_value(adj);
    const page = c.gtk_adjustment_get_page_size(adj);
    if (top < value) {
        c.gtk_adjustment_set_value(adj, top);
    } else if (bottom > value + page) {
        c.gtk_adjustment_set_value(adj, @max(0.0, bottom - page));
    }
}

/// Move selection/focus in a `GtkListBox`, skipping hidden/filtered rows (e.g. folded Outline items).
pub fn moveListBox(list: *c.GtkListBox, dir: ListMove) bool {
    const cur = activeRow(list);
    const target: ?*c.GtkListBoxRow = switch (dir) {
        .first => firstVisibleRow(list),
        .last => lastVisibleRow(list),
        .down, .page_down => blk: {
            var row = cur orelse break :blk firstVisibleRow(list);
            const steps: usize = if (dir == .page_down) 8 else 1;
            for (0..steps) |_| {
                var w = c.gtk_widget_get_next_sibling(cast(*c.GtkWidget, row));
                var next: ?*c.GtkListBoxRow = null;
                while (w) |n| : (w = c.gtk_widget_get_next_sibling(n)) {
                    if (isRowShown(n)) {
                        next = cast(*c.GtkListBoxRow, n);
                        break;
                    }
                }
                row = next orelse break;
            }
            break :blk row;
        },
        .up, .page_up => blk: {
            var row = cur orelse break :blk firstVisibleRow(list);
            const steps: usize = if (dir == .page_up) 8 else 1;
            for (0..steps) |_| {
                var w = c.gtk_widget_get_prev_sibling(cast(*c.GtkWidget, row));
                var prev: ?*c.GtkListBoxRow = null;
                while (w) |n| : (w = c.gtk_widget_get_prev_sibling(n)) {
                    if (isRowShown(n)) {
                        prev = cast(*c.GtkListBoxRow, n);
                        break;
                    }
                }
                row = prev orelse break;
            }
            break :blk row;
        },
    };
    const t = target orelse return false;
    focusRow(list, t);
    return true;
}

/// Handle Vim navigation keys (`j`/`k`/`g`/`G`/`d`/`u`) for a `GtkListBox`.
pub fn handleListVimKey(list: *c.GtkListBox, keyval: c.guint, state: c.GdkModifierType) bool {
    if ((state & (c.GDK_CONTROL_MASK | c.GDK_ALT_MASK | c.GDK_SUPER_MASK)) != 0) return false;
    const move: ListMove = switch (keyval) {
        c.GDK_KEY_j => .down,
        c.GDK_KEY_k => .up,
        c.GDK_KEY_g => .first,
        c.GDK_KEY_G => .last,
        c.GDK_KEY_d => .page_down,
        c.GDK_KEY_u => .page_up,
        else => return false,
    };
    return moveListBox(list, move);
}

pub fn onListKey(
    ctrl: *c.GtkEventControllerKey,
    keyval: c.guint,
    _: c.guint,
    state: c.GdkModifierType,
    _: ?*anyopaque,
) callconv(.c) c.gboolean {
    const widget = c.gtk_event_controller_get_widget(cast(*c.GtkEventController, ctrl)) orelse return 0;
    return @intFromBool(handleListVimKey(cast(*c.GtkListBox, widget), keyval, state));
}

fn isTextInput(widget: *c.GtkWidget) bool {
    return ui.isA(widget, c.gtk_editable_get_type()) or ui.isA(widget, c.gtk_text_view_get_type());
}

fn onRootKey(
    _: *c.GtkEventControllerKey,
    keyval: c.guint,
    _: c.guint,
    state: c.GdkModifierType,
    userdata: ?*anyopaque,
) callconv(.c) c.gboolean {
    const self: *Sidebar = cast(*Sidebar, userdata orelse return 0);
    if ((state & (c.GDK_CONTROL_MASK | c.GDK_ALT_MASK | c.GDK_SUPER_MASK)) != 0) return 0;
    if (c.gtk_widget_get_root(self.root)) |root| {
        if (c.gtk_root_get_focus(root)) |focused| {
            if (isTextInput(focused)) return 0;
        }
    }
    if (keyval == c.GDK_KEY_Escape) {
        self.emit(.leave);
        return 1;
    }
    if (self.viewsShown()) {
        if (keyval == c.GDK_KEY_H) {
            self.stepVisibleTab(-1);
            return 1;
        }
        if (keyval == c.GDK_KEY_L) {
            self.stepVisibleTab(1);
            return 1;
        }
    }
    return 0;
}

fn onResultsKey(
    _: *c.GtkEventControllerKey,
    keyval: c.guint,
    _: c.guint,
    state: c.GdkModifierType,
    userdata: ?*anyopaque,
) callconv(.c) c.gboolean {
    const self: *Sidebar = cast(*Sidebar, userdata orelse return 0);
    if ((state & (c.GDK_CONTROL_MASK | c.GDK_ALT_MASK | c.GDK_SUPER_MASK)) != 0) return 0;
    if (keyval == c.GDK_KEY_Return or keyval == c.GDK_KEY_KP_Enter) {
        self.emit(.leave);
        return 1;
    }
    const n = c.g_list_model_get_n_items(cast(*c.GListModel, self.results_model));
    if (n == 0) return 0;
    const cur_raw = c.gtk_single_selection_get_selected(self.results_selection);
    const cur: usize = if (cur_raw == c.GTK_INVALID_LIST_POSITION) 0 else cur_raw;
    const last: usize = n - 1;
    const target: usize = switch (keyval) {
        c.GDK_KEY_j => @min(last, cur + 1),
        c.GDK_KEY_k => cur -| 1,
        c.GDK_KEY_g => 0,
        c.GDK_KEY_G => last,
        c.GDK_KEY_d => @min(last, cur + 8),
        c.GDK_KEY_u => cur -| 8,
        else => return 0,
    };
    c.gtk_single_selection_set_selected(self.results_selection, @intCast(target));
    c.gtk_list_view_scroll_to(self.results_view, @intCast(target), c.GTK_LIST_SCROLL_NONE, null);
    return 1;
}

fn rebuildAnnotationsIfShown(self: *Sidebar) void {
    if (!self.annots_stale or !self.tabShown(.annots)) return;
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

fn insertPageRows(self: *Sidebar, doc: *Document, page_idx: usize, pos: usize) void {
    var at = pos;
    const annots = doc.getPageAnnots(page_idx);
    const marked = doc.markedTexts(self.allocator, page_idx) catch &.{};
    defer Document.freeMarkedTexts(self.allocator, marked);
    for (annots) |a| {
        if (a.annot_type == .widget) continue;
        if (a.in_reply_to != 0) continue;

        self.annot_targets.insert(self.allocator, at, .{
            .page = page_idx,
            .y_pt = @max(0.0, a.rect.y0 - 24.0),
            .obj_num = a.obj_num,
            .annot_type = a.annot_type,
        }) catch continue;
        const text = for (marked) |m| {
            if (m.obj_num == a.obj_num) break m.text;
        } else a.contents;
        c.gtk_list_box_insert(self.annot_list, annotRow(doc, page_idx, a, text, replyCount(annots, a.obj_num)), @intCast(at));
        at += 1;
    }
}

fn annotKind(t: Document.AnnotType) struct { [*:0]const u8, [*:0]const u8 } {
    return switch (t) {
        .highlight => .{ tr("Highlight"), "marker-symbolic" },
        .underline => .{ tr("Underline"), "format-text-underline-symbolic" },
        .strike_out => .{ tr("Strikeout"), "format-text-strikethrough-symbolic" },
        .squiggly => .{ tr("Squiggly Underline"), "format-text-underline-symbolic" },
        .free_text => .{ tr("Text"), "insert-text-symbolic" },
        .note => .{ tr("Note"), "sticky-note-symbolic" },
        .caret => .{ tr("Insertion Mark"), "insert-caret-symbolic" },
        .ink => .{ tr("Drawing"), "document-edit-symbolic" },
        .stamp => .{ tr("Stamp"), "image-x-generic-symbolic" },
        .square => .{ tr("Rectangle"), "shape-rectangle-symbolic" },
        .circle => .{ tr("Ellipse"), "shape-ellipse-symbolic" },
        .line => .{ tr("Line"), "shape-arrow-symbolic" },
        .polygon => .{ tr("Polygon"), "shape-polygon-symbolic" },
        .polyline => .{ tr("Polyline"), "shape-polygon-symbolic" },
        .file_attachment => .{ tr("Attachment"), "mail-attachment-symbolic" },
        .redact => .{ tr("Redaction"), "redact-symbolic" },
        else => .{ tr("Annotation"), "bookmark-new-symbolic" },
    };
}

fn annotRow(doc: *Document, page_idx: usize, a: PageAnnot, text: ?[:0]const u8, replies: usize) *c.GtkWidget {
    const row = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 4);
    c.gtk_widget_set_margin_start(row, 8);
    c.gtk_widget_set_margin_end(row, 8);
    c.gtk_widget_set_margin_top(row, 6);
    c.gtk_widget_set_margin_bottom(row, 6);

    const name, const icon_name = annotKind(a.annot_type);

    const header = cast(*c.GtkBox, c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 6));
    var nbuf: [24]u8 = undefined;
    var pbuf: [80]u8 = undefined;
    const page_txt = i18n.print(&pbuf, tr("Page %s"), .{ui.pageLabel(doc, page_idx, &nbuf).ptr});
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

    const body = cast(*c.GtkBox, c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 8));
    if (a.has_color) {
        const bar = c.gtk_drawing_area_new();
        c.gtk_widget_set_size_request(bar, 4, -1);
        c.gtk_drawing_area_set_draw_func(cast(*c.GtkDrawingArea, bar), &drawColorBar, @ptrFromInt(packColor(a.color)), null);
        c.gtk_box_append(body, bar);
    }
    if (a.annot_type == .stamp) if (stampPreview(doc, page_idx, a)) |picture| {
        if (a.contents) |file| c.gtk_widget_set_tooltip_text(picture, file.ptr);
        c.gtk_box_append(body, picture);
        c.gtk_box_append(cast(*c.GtkBox, row), cast(*c.GtkWidget, body));
        appendReplyCount(cast(*c.GtkBox, row), replies);
        return row;
    };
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

fn appendReplyCount(row: *c.GtkBox, replies: usize) void {
    if (replies == 0) return;
    var buf: [32]u8 = undefined;
    const txt = i18n.print(&buf, i18n.trn("%d reply", "%d replies", replies), .{@as(c_int, @intCast(replies))});
    const lbl = c.gtk_label_new(txt.ptr);
    c.gtk_widget_add_css_class(lbl, "dim-label");
    c.gtk_widget_add_css_class(lbl, "caption");
    c.gtk_label_set_xalign(cast(*c.GtkLabel, lbl), 0.0);
    c.gtk_box_append(row, lbl);
}

fn replyCount(annots: []const PageAnnot, obj_num: i32) usize {
    var ids: [64]i32 = undefined;
    ids[0] = obj_num;
    var n: usize = 1;
    for (annots) |a| {
        if (a.in_reply_to == 0 or n == ids.len) continue;
        if (std.mem.findScalar(i32, ids[0..n], a.in_reply_to) == null) continue;
        ids[n] = a.obj_num;
        n += 1;
    }
    return n - 1;
}

const PREVIEW_MAX = .{ .w = 72.0, .h = 72.0 };

fn stampPreview(doc: *Document, page_idx: usize, a: PageAnnot) ?*c.GtkWidget {
    const w_pt = a.rect.x1 - a.rect.x0;
    const h_pt = a.rect.y1 - a.rect.y0;
    if (w_pt <= 0 or h_pt <= 0) return null;
    const fit = @min(1.0, @min(PREVIEW_MAX.w / w_pt, PREVIEW_MAX.h / h_pt));
    const pix = doc.renderAnnot(page_idx, a.obj_num, fit * 2.0, 0, false) orelse return null;
    const texture = draw.textureFromRgba(pix.samples, pix.len, pix.width, pix.height, pix.stride, true, &Document.freeSamples) orelse return null;
    defer draw.unref(texture);
    const picture = c.gtk_picture_new_for_paintable(@ptrCast(texture));
    c.gtk_picture_set_content_fit(cast(*c.GtkPicture, picture), c.GTK_CONTENT_FIT_CONTAIN);
    c.gtk_picture_set_can_shrink(cast(*c.GtkPicture, picture), 1);
    const width: c_int = @intFromFloat(@round(w_pt * fit));
    const clamp = c.adw_clamp_new();
    c.adw_clamp_set_maximum_size(cast(*c.AdwClamp, clamp), width);
    c.adw_clamp_set_tightening_threshold(cast(*c.AdwClamp, clamp), width);
    c.adw_clamp_set_child(cast(*c.AdwClamp, clamp), picture);
    c.gtk_widget_set_halign(clamp, c.GTK_ALIGN_START);
    c.gtk_widget_set_size_request(clamp, width, -1);
    return clamp;
}

fn oneLine(buf: []u8, text: []const u8) [:0]const u8 {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    const prefix = mupdf.utf8Prefix(trimmed, buf.len - 1);
    for (prefix, buf[0..prefix.len]) |ch, *out| out.* = if (ch == '\n' or ch == '\r') ' ' else ch;
    buf[prefix.len] = 0;
    return buf[0..prefix.len :0];
}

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

/// Create a tab with an empty status page and a scrollable list box.
pub fn createListTab(
    parent_stack: *c.AdwViewStack,
    tab: Tab,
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

    const scrolled = ui.scrolledFor(cast(*c.GtkWidget, list), .{});
    _ = c.gtk_stack_add_named(inner_stack, cast(*c.GtkWidget, scrolled), "list");
    c.gtk_stack_set_visible_child_name(inner_stack, "empty");

    _ = c.adw_view_stack_add_titled_with_icon(parent_stack, cast(*c.GtkWidget, inner_stack), @tagName(tab), title, icon_name);
    return .{ .stack = inner_stack, .list = list };
}

pub fn appendPageLabel(row_box: *c.GtkBox, doc: ?*Document, page_idx: usize) void {
    var pbuf: [24]u8 = undefined;
    const page_lbl: *c.GtkLabel = cast(*c.GtkLabel, c.gtk_label_new(ui.pageLabel(doc, page_idx, &pbuf).ptr));
    c.gtk_widget_add_css_class(cast(*c.GtkWidget, page_lbl), "dim-label");
    c.gtk_box_append(row_box, cast(*c.GtkWidget, page_lbl));
}

pub fn rowIndex(row: *c.GtkListBoxRow, len: usize) ?usize {
    const idx_i = c.gtk_list_box_row_get_index(row);
    if (idx_i < 0) return null;
    const idx: usize = @intCast(idx_i);
    return if (idx < len) idx else null;
}

/// Center of the selected row in `list` coordinates, or null if none is selected.
pub fn selectedRowCenter(list: *c.GtkListBox) ?[2]f64 {
    const row = c.gtk_list_box_get_selected_row(list) orelse return null;
    return ui.centerIn(cast(*c.GtkWidget, row), cast(*c.GtkWidget, list));
}

/// Switch between search results and normal sidebar views.
pub fn setSearchMode(self: *Sidebar, on: bool) void {
    c.gtk_stack_set_visible_child_name(self.content, if (on) "search" else "views");
    c.adw_toolbar_view_set_reveal_bottom_bars(self.toolbar_view, @intFromBool(!on));
    self.shownChanged();
    if (self.preview) return;
    if ((c.gtk_toggle_button_get_active(self.search_toggle) != 0) != on) {
        c.gtk_toggle_button_set_active(self.search_toggle, @intFromBool(on));
    }
}

/// Notify the search list model that `n` matches were inserted at `pos`.
pub fn searchInserted(self: *Sidebar, pos: usize, n: usize) void {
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

pub fn searchCleared(self: *Sidebar) void {
    const n = c.g_list_model_get_n_items(cast(*c.GListModel, self.results_model));
    if (n > 0) c.gtk_string_list_splice(self.results_model, 0, n, null);
}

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
    self.emit(.{ .search_result = idx });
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

    setResultText(text, m.context orelse "", m.match_start, m.match_len);

    var num_buf: [24]u8 = undefined;
    c.gtk_label_set_text(page, ui.pageLabel(self.doc, m.page_index, &num_buf).ptr);
}

fn setResultText(label: *c.GtkLabel, line: [:0]const u8, match_start: usize, match_len: usize) void {
    if (match_start + match_len > line.len) return c.gtk_label_set_text(label, "");
    var from = match_start -| 24;
    if (from > 0) {
        if (std.mem.findScalarPos(u8, line[0..match_start], from, ' ')) |sp| from = sp + 1;
        while (from < match_start and (line[from] & 0xC0) == 0x80) from += 1;
    }
    c.gtk_label_set_text(label, line[from..].ptr);
    const attrs = c.pango_attr_list_new();
    defer c.pango_attr_list_unref(attrs);
    const bold = c.pango_attr_weight_new(c.PANGO_WEIGHT_BOLD);
    bold.*.start_index = @intCast(match_start - from);
    bold.*.end_index = @intCast(match_start - from + match_len);
    c.pango_attr_list_insert(attrs, bold);
    c.gtk_label_set_attributes(label, attrs);
}

fn onStackVisibleChildNotify(_: *c.AdwViewStack, _: ?*c.GParamSpec, userdata: ?*anyopaque) callconv(.c) void {
    const self: *Sidebar = cast(*Sidebar, userdata orelse return);
    self.shownChanged();
    self.emit(.tab_shown);
}

fn onAnnotRowActivated(_: *c.GtkListBox, row: *c.GtkListBoxRow, userdata: ?*anyopaque) callconv(.c) void {
    const self: *Sidebar = cast(*Sidebar, userdata orelse return);
    const idx = rowIndex(row, self.annot_targets.items.len) orelse return;
    const target = self.annot_targets.items[idx];
    self.emit(.{ .select_annot = .{ .page = target.page, .y_pt = target.y_pt, .obj_num = target.obj_num } });
}

fn annotMenuPoint(self: *Sidebar) ?[2]f64 {
    return selectedRowCenter(self.annot_list);
}

fn annotMenuAt(self: *Sidebar, x: f64, y: f64) void {
    const row = c.gtk_list_box_get_row_at_y(self.annot_list, @intFromFloat(y)) orelse return;
    const idx = rowIndex(row, self.annot_targets.items.len) orelse return;
    c.gtk_list_box_select_row(self.annot_list, row);
    const target = self.annot_targets.items[idx];
    self.emit(.{ .annot_menu = .{
        .page = target.page,
        .y_pt = target.y_pt,
        .obj_num = target.obj_num,
        .annot_type = target.annot_type,
        .widget = cast(*c.GtkWidget, self.annot_list),
        .x = x,
        .y = y,
    } });
}
