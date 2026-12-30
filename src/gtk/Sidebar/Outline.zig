//! Sidebar Outline tab: collapsible bookmark tree, chapter tracking, and keyboard/menu actions.
const Outline = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const c = @import("c");

const Document = @import("core").Document;
const OutlineItem = Document.OutlineItem;
const Sidebar = @import("../Sidebar.zig");
const ui = @import("../ui.zig");
const i18n = @import("../i18n.zig");
const tr = i18n.tr;
const cast = ui.cast;
const connect = ui.connect;

allocator: Allocator,
stack: *c.GtkStack,
list: *c.GtkListBox,
add_bookmark: *c.GtkWidget,
targets: std.ArrayList(Target) = .empty,
stale: bool = false,
current: ?usize = null,
behind: bool = false,
scroll_idle: c.guint = 0,

const Target = struct {
    page: ?usize,
    y_pt: f32,
    obj: i32,
    parent: ?usize,
    expanded: bool,
    auto: bool = false,
    arrow: ?*c.GtkWidget,
};

fn sidebar(self: *Outline) *Sidebar {
    return @fieldParentPtr("outline", self);
}

pub fn create(allocator: Allocator, parent_stack: *c.AdwViewStack) Outline {
    const tab = Sidebar.createListTab(
        parent_stack,
        .outline,
        tr("Outline"),
        "view-list-symbolic",
        tr("No Outline"),
        tr("This document has no table of contents"),
    );
    const add_bookmark = c.gtk_button_new_with_mnemonic(tr("_Add Bookmark…"));
    c.gtk_widget_add_css_class(add_bookmark, "pill");
    c.gtk_widget_set_halign(add_bookmark, c.GTK_ALIGN_CENTER);
    c.gtk_actionable_set_action_name(cast(*c.GtkActionable, add_bookmark), "win.add-bookmark");
    c.adw_status_page_set_child(cast(*c.AdwStatusPage, c.gtk_stack_get_child_by_name(tab.stack, "empty")), add_bookmark);
    return .{
        .allocator = allocator,
        .stack = tab.stack,
        .list = tab.list,
        .add_bookmark = add_bookmark,
    };
}

pub fn connectSignals(self: *Outline) void {
    connect(self.list, "row-activated", &onRowActivated, self);
    c.gtk_list_box_set_filter_func(self.list, &rowShown, self, null);
    ui.onContextMenu(cast(*c.GtkWidget, self.list), Outline, self, .{ .show = menuAt, .keyboardPoint = menuPoint });
    ui.onKey(self.list, false, &onKey, self);
}

pub fn deinit(self: *Outline) void {
    ui.removeSource(&self.scroll_idle);
    self.targets.deinit(self.allocator);
}

pub fn clear(self: *Outline, update_ui: bool) void {
    self.stale = false;
    self.current = null;
    self.behind = false;
    self.targets.clearRetainingCapacity();
    if (update_ui) {
        c.gtk_list_box_remove_all(self.list);
        c.gtk_stack_set_visible_child_name(self.stack, "empty");
    }
}

/// Populate the outline list from `doc`; returns true if `doc` has any outline items.
pub fn show(self: *Outline, doc: *Document) bool {
    const outline = doc.getOutline();
    c.gtk_stack_set_visible_child_name(self.stack, if (outline.len > 0) "list" else "empty");
    c.gtk_widget_set_visible(self.add_bookmark, @intFromBool(doc.isPdf() and !self.sidebar().preview));
    self.stale = outline.len > 0 and !self.sidebar().tabShown(.outline);
    if (!self.stale) self.populate(outline, doc);
    return outline.len > 0;
}

pub fn markStale(self: *Outline, behind: bool) void {
    self.stale = true;
    if (behind) self.behind = true;
    self.rebuildIfShown();
}

pub fn rebuildIfShown(self: *Outline) void {
    const sb = self.sidebar();
    if (!sb.tabShown(.outline)) return;
    if (self.stale) if (sb.doc) |doc| {
        _ = self.show(doc);
    };
    if (self.behind) self.showChapter();
}

/// Track the active chapter bookmark `index` (or none).
pub fn followChapter(self: *Outline, index: ?usize) void {
    if (index == self.current and !self.behind) return;
    self.current = index;
    self.behind = true;
    if (self.sidebar().tabShown(.outline) and !self.stale) self.showChapter();
}

/// Expand ancestors, select, and focus bookmark `index` when the outline tab is visible.
pub fn select(self: *Outline, index: usize) void {
    if (!self.sidebar().tabShown(.outline) or index >= self.targets.items.len) return;
    var at = index;
    var refilter = false;
    while (self.targets.items[at].parent) |p| : (at = p) refilter = self.markExpanded(p, true) or refilter;
    if (refilter) c.gtk_list_box_invalidate_filter(self.list);
    const row = c.gtk_list_box_get_row_at_index(self.list, @intCast(index)) orelse return;
    c.gtk_list_box_select_row(self.list, row);
    _ = c.gtk_widget_grab_focus(cast(*c.GtkWidget, row));
}

fn showChapter(self: *Outline) void {
    self.behind = false;
    const targets = self.targets.items;
    const current: ?usize = if (self.current) |i| (if (i < targets.len) i else null) else null;
    var refilter = false;
    for (targets, 0..) |*t, i| if (t.auto and t.expanded and !self.holds(i, current)) {
        t.auto = false;
        refilter = self.markExpanded(i, false) or refilter;
    };
    if (current) |i| {
        var at = i;
        while (targets[at].parent) |p| : (at = p) if (!targets[p].expanded) {
            refilter = self.markExpanded(p, true) or refilter;
            targets[p].auto = true;
        };
    }
    if (refilter) c.gtk_list_box_invalidate_filter(self.list);
    const i = current orelse return c.gtk_list_box_unselect_all(self.list);
    const row = c.gtk_list_box_get_row_at_index(self.list, @intCast(i)) orelse return;
    c.gtk_list_box_select_row(self.list, row);
    if (self.scroll_idle == 0) self.scroll_idle = c.g_idle_add(&scrollToSelected, self);
}

fn holds(self: *const Outline, index: usize, item: ?usize) bool {
    var at = item orelse return false;
    while (true) {
        if (at == index) return true;
        at = self.targets.items[at].parent orelse return false;
    }
}

fn scrollToSelected(data: ?*anyopaque) callconv(.c) c.gboolean {
    const self: *Outline = cast(*Outline, data.?);
    self.scroll_idle = 0;
    const row = c.gtk_list_box_get_selected_row(self.list) orelse return 0;
    const list = cast(*c.GtkWidget, self.list);
    const scrolled = c.gtk_widget_get_ancestor(list, c.gtk_scrolled_window_get_type()) orelse return 0;
    const adj = c.gtk_scrolled_window_get_vadjustment(cast(*c.GtkScrolledWindow, scrolled));
    var bounds: c.graphene_rect_t = undefined;
    if (c.gtk_widget_compute_bounds(cast(*c.GtkWidget, row), list, &bounds) == 0) return 0;
    const top: f64 = bounds.origin.y;
    const bottom = top + bounds.size.height;
    const value = c.gtk_adjustment_get_value(adj);
    const page = c.gtk_adjustment_get_page_size(adj);
    if (top < value) {
        c.gtk_adjustment_set_value(adj, top - bounds.size.height);
    } else if (bottom > value + page) {
        c.gtk_adjustment_set_value(adj, bottom - page + bounds.size.height);
    }
    return 0;
}

fn selected(self: *const Outline) ?usize {
    const row = c.gtk_list_box_get_selected_row(self.list) orelse return null;
    return Sidebar.rowIndex(row, self.targets.items.len);
}

fn populate(self: *Outline, items: []const OutlineItem, doc: ?*Document) void {
    const Fold = struct { expanded: bool, auto: bool };
    var was = std.AutoHashMap(i32, Fold).init(self.allocator);
    defer was.deinit();
    for (self.targets.items) |t| if (t.obj != 0 and t.arrow != null) {
        was.put(t.obj, .{ .expanded = t.expanded, .auto = t.auto }) catch {};
    };
    c.gtk_list_box_remove_all(self.list);
    self.targets.clearRetainingCapacity();
    self.targets.ensureTotalCapacity(self.allocator, items.len) catch return;

    var path: [64]usize = undefined;
    var path_len: usize = 0;
    for (items, 0..) |it, i| {
        while (path_len > 0 and items[path[path_len - 1]].depth >= it.depth) path_len -= 1;
        const parent: ?usize = if (path_len > 0) path[path_len - 1] else null;
        if (path_len < path.len) {
            path[path_len] = i;
            path_len += 1;
        }
        const has_children = i + 1 < items.len and items[i + 1].depth > it.depth;

        const row_box: *c.GtkBox = cast(*c.GtkBox, c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 2));
        const indent: c_int = @intCast(@as(u32, @min(it.depth, 6)) * 14);
        c.gtk_widget_set_margin_start(cast(*c.GtkWidget, row_box), indent);
        c.gtk_widget_set_margin_end(cast(*c.GtkWidget, row_box), 6);
        c.gtk_widget_set_margin_top(cast(*c.GtkWidget, row_box), 4);
        c.gtk_widget_set_margin_bottom(cast(*c.GtkWidget, row_box), 4);

        const fold: Fold = if (it.obj != 0) was.get(it.obj) orelse .{ .expanded = it.open, .auto = false } else .{ .expanded = it.open, .auto = false };
        const expanded = fold.expanded;
        var arrow: ?*c.GtkWidget = null;
        if (has_children) {
            const btn = c.gtk_button_new_from_icon_name(arrowIcon(expanded));
            c.gtk_widget_add_css_class(btn, "flat");
            c.gtk_widget_add_css_class(btn, "tpz-outline-arrow");
            c.gtk_widget_set_valign(btn, c.GTK_ALIGN_CENTER);
            c.gtk_widget_set_tooltip_text(btn, if (expanded) tr("Fold") else tr("Unfold"));
            connect(btn, "clicked", &onArrowClicked, self);
            c.gtk_box_append(row_box, btn);
            arrow = btn;
        } else {
            const space = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 0);
            c.gtk_widget_add_css_class(space, "tpz-outline-arrow");
            c.gtk_box_append(row_box, space);
        }
        self.targets.appendAssumeCapacity(.{
            .page = it.page,
            .y_pt = it.y_pt,
            .obj = it.obj,
            .parent = parent,
            .expanded = expanded,
            .auto = fold.auto,
            .arrow = arrow,
        });

        const title_lbl: *c.GtkLabel = cast(*c.GtkLabel, c.gtk_label_new(it.title.ptr));
        c.gtk_label_set_xalign(title_lbl, 0.0);
        c.gtk_label_set_ellipsize(title_lbl, c.PANGO_ELLIPSIZE_END);
        c.gtk_widget_set_hexpand(cast(*c.GtkWidget, title_lbl), 1);
        c.gtk_box_append(row_box, cast(*c.GtkWidget, title_lbl));

        if (it.page) |p| Sidebar.appendPageLabel(row_box, doc, p);

        c.gtk_list_box_append(self.list, cast(*c.GtkWidget, row_box));
    }
}

fn arrowIcon(expanded: bool) [*:0]const u8 {
    return if (expanded) "pan-down-symbolic" else "pan-end-symbolic";
}

fn rowShown(row: ?*c.GtkListBoxRow, data: ?*anyopaque) callconv(.c) c.gboolean {
    const self: *Outline = cast(*Outline, data orelse return 1);
    const targets = self.targets.items;
    var at = Sidebar.rowIndex(row orelse return 1, targets.len) orelse return 1;
    while (targets[at].parent) |p| : (at = p) {
        if (!targets[p].expanded) return 0;
    }
    return 1;
}

fn setExpanded(self: *Outline, index: usize, expanded: bool) void {
    if (self.markExpanded(index, expanded)) c.gtk_list_box_invalidate_filter(self.list);
}

fn markExpanded(self: *Outline, index: usize, expanded: bool) bool {
    if (index >= self.targets.items.len) return false;
    const t = &self.targets.items[index];
    const arrow = t.arrow orelse return false;
    if (t.expanded == expanded) return false;
    t.expanded = expanded;
    c.gtk_button_set_icon_name(cast(*c.GtkButton, arrow), arrowIcon(expanded));
    c.gtk_widget_set_tooltip_text(arrow, if (expanded) tr("Fold") else tr("Unfold"));
    return true;
}

fn onArrowClicked(btn: *c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    const self: *Outline = cast(*Outline, data orelse return);
    const row = c.gtk_widget_get_ancestor(cast(*c.GtkWidget, btn), c.gtk_list_box_row_get_type()) orelse return;
    const idx = Sidebar.rowIndex(cast(*c.GtkListBoxRow, row), self.targets.items.len) orelse return;
    self.targets.items[idx].auto = false;
    self.setExpanded(idx, !self.targets.items[idx].expanded);
}

fn onRowActivated(_: *c.GtkListBox, row: *c.GtkListBoxRow, userdata: ?*anyopaque) callconv(.c) void {
    const self: *Outline = cast(*Outline, userdata orelse return);
    const idx = Sidebar.rowIndex(row, self.targets.items.len) orelse return;
    const target = self.targets.items[idx];
    if (target.page) |p| {
        self.sidebar().emit(.{ .jump = .{ .page = p, .y_pt = target.y_pt } });
    }
}

fn menuPoint(self: *Outline) ?[2]f64 {
    return Sidebar.selectedRowCenter(self.list);
}

fn menuAt(self: *Outline, x: f64, y: f64) void {
    const sb = self.sidebar();
    const doc = sb.doc orelse return;
    if (!doc.isPdf()) return;
    const row = c.gtk_list_box_get_row_at_y(self.list, @intFromFloat(y)) orelse return;
    const idx = Sidebar.rowIndex(row, self.targets.items.len) orelse return;
    c.gtk_list_box_select_row(self.list, row);
    sb.emit(.{ .bookmark_menu = .{ .index = idx, .widget = cast(*c.GtkWidget, self.list), .x = x, .y = y } });
}

fn onKey(_: *c.GtkEventControllerKey, keyval: c.guint, _: c.guint, state: c.GdkModifierType, userdata: ?*anyopaque) callconv(.c) c.gboolean {
    const self: *Outline = cast(*Outline, userdata orelse return 0);
    if (state & (c.GDK_CONTROL_MASK | c.GDK_ALT_MASK | c.GDK_SUPER_MASK) != 0) return 0;
    if (Sidebar.handleListVimKey(self.list, keyval, state)) return 1;
    if (keyval == c.GDK_KEY_Left or keyval == c.GDK_KEY_h or keyval == c.GDK_KEY_Right or keyval == c.GDK_KEY_l) {
        const idx = self.selected() orelse return 0;
        const t = self.targets.items[idx];
        self.targets.items[idx].auto = false;
        if (keyval == c.GDK_KEY_Right or keyval == c.GDK_KEY_l) {
            self.setExpanded(idx, true);
        } else if (t.arrow != null and t.expanded) {
            self.setExpanded(idx, false);
        } else if (t.parent) |p| {
            const row = c.gtk_list_box_get_row_at_index(self.list, @intCast(p)) orelse return 1;
            c.gtk_list_box_select_row(self.list, row);
            _ = c.gtk_widget_grab_focus(cast(*c.GtkWidget, row));
        }
        return 1;
    }
    if (keyval == c.GDK_KEY_space) {
        const idx = self.selected() orelse return 0;
        const t = self.targets.items[idx];
        if (t.arrow != null) {
            self.targets.items[idx].auto = false;
            self.setExpanded(idx, !t.expanded);
        } else if (t.page) |p| {
            self.sidebar().emit(.{ .jump = .{ .page = p, .y_pt = t.y_pt } });
        }
        return 1;
    }
    const sb = self.sidebar();
    const doc = sb.doc orelse return 0;
    if (!doc.isPdf()) return 0;
    const key: Sidebar.OutlineKey = switch (keyval) {
        c.GDK_KEY_F2 => .rename,
        c.GDK_KEY_Delete, c.GDK_KEY_KP_Delete => .delete,
        else => return 0,
    };
    const idx = self.selected() orelse return 0;
    sb.emit(.{ .bookmark_key = .{ .index = idx, .key = key } });
    return 1;
}
