//! The start page's sidebar: the recent document selected and what is known of it, to
//! open, find among its files, or forget
const Details = @This();

const std = @import("std");
const c = @import("c");

const StartPage = @import("../StartPage.zig");
const recents = @import("../../recents.zig");
const properties = @import("../../properties.zig");
const menus = @import("../../menus.zig");
const ui = @import("../../ui.zig");
const cast = ui.cast;

/// Into the window's split view
root: *c.GtkWidget,
/// Holds the main menu
header: *c.AdwHeaderBar,
toolbar_view: *c.AdwToolbarView,
/// Switches between "details", "multi", and "none"
content: *c.GtkStack,
details_scrolled: *c.GtkScrolledWindow,
title: *c.GtkLabel,
author: *c.GtkLabel,
progress: *c.GtkProgressBar,
progress_label: *c.GtkLabel,
props_box: *c.GtkBox,
/// Path currently rendered in `props_box`, to avoid tearing it down on focus refresh
shown_path: [std.fs.max_path_bytes]u8 = undefined,
shown_path_len: usize = 0,
open_btn: *c.GtkWidget,
tools_btn: *c.GtkMenuButton,
remove_btn: *c.GtkWidget,
// Multi-select batch actions page
multi_title: *c.GtkLabel,
multi_subtitle: *c.GtkLabel,
select_all_btn: *c.GtkWidget,
clear_sel_btn: *c.GtkWidget,
batch_export_row: *c.AdwActionRow,
batch_merge_row: *c.AdwActionRow,
batch_compress_row: *c.AdwActionRow,
batch_flatten_row: *c.AdwActionRow,
batch_protect_row: *c.AdwActionRow,
batch_repair_row: *c.AdwActionRow,

fn startPage(self: *Details) *StartPage {
    return @alignCast(@fieldParentPtr("details", self));
}

pub fn create() Details {
    const box = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 12);
    c.gtk_widget_set_margin_top(box, 18);
    c.gtk_widget_set_margin_bottom(box, 18);
    c.gtk_widget_set_margin_start(box, 12);
    c.gtk_widget_set_margin_end(box, 12);

    const title: *c.GtkLabel = cast(*c.GtkLabel, c.gtk_label_new(""));
    c.gtk_widget_add_css_class(cast(*c.GtkWidget, title), "title-3");
    wrapCentered(title);
    c.gtk_box_append(cast(*c.GtkBox, box), cast(*c.GtkWidget, title));
    const author: *c.GtkLabel = cast(*c.GtkLabel, c.gtk_label_new(""));
    c.gtk_widget_add_css_class(cast(*c.GtkWidget, author), "dim-label");
    wrapCentered(author);
    c.gtk_box_append(cast(*c.GtkBox, box), cast(*c.GtkWidget, author));

    const progress_box = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 6);
    const progress: *c.GtkProgressBar = cast(*c.GtkProgressBar, c.gtk_progress_bar_new());
    c.gtk_box_append(cast(*c.GtkBox, progress_box), cast(*c.GtkWidget, progress));
    const progress_label: *c.GtkLabel = cast(*c.GtkLabel, c.gtk_label_new(""));
    c.gtk_widget_add_css_class(cast(*c.GtkWidget, progress_label), "caption");
    c.gtk_widget_add_css_class(cast(*c.GtkWidget, progress_label), "dim-label");
    c.gtk_box_append(cast(*c.GtkBox, progress_box), cast(*c.GtkWidget, progress_label));
    c.gtk_box_append(cast(*c.GtkBox, box), progress_box);

    const open_btn = c.gtk_button_new_with_mnemonic("_Open");
    c.gtk_widget_add_css_class(open_btn, "pill");
    c.gtk_widget_add_css_class(open_btn, "suggested-action");
    c.gtk_widget_set_halign(open_btn, c.GTK_ALIGN_CENTER);
    c.gtk_box_append(cast(*c.GtkBox, box), open_btn);

    const props_box: *c.GtkBox = cast(*c.GtkBox, c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 18));
    c.gtk_widget_set_margin_top(cast(*c.GtkWidget, props_box), 6);
    c.gtk_box_append(cast(*c.GtkBox, box), cast(*c.GtkWidget, props_box));

    // Along the bottom, as the document's sidebar has its views
    const actions = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 6);
    c.gtk_widget_add_css_class(actions, "toolbar");
    const tools_menu = menus.toolsMenu();
    defer c.g_object_unref(tools_menu);
    const tools_btn: *c.GtkMenuButton = cast(*c.GtkMenuButton, c.gtk_menu_button_new());
    c.gtk_menu_button_set_icon_name(tools_btn, "applications-utilities-symbolic");
    c.gtk_menu_button_set_direction(tools_btn, c.GTK_ARROW_UP);
    c.gtk_menu_button_set_menu_model(tools_btn, cast(*c.GMenuModel, tools_menu));
    c.gtk_widget_add_css_class(cast(*c.GtkWidget, tools_btn), "flat");
    c.gtk_widget_set_tooltip_text(cast(*c.GtkWidget, tools_btn), "Tools");
    c.gtk_box_append(cast(*c.GtkBox, actions), cast(*c.GtkWidget, tools_btn));
    const spacer = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 0);
    c.gtk_widget_set_hexpand(spacer, 1);
    c.gtk_box_append(cast(*c.GtkBox, actions), spacer);
    const remove_btn = ui.iconButton("list-remove-symbolic", "Remove From Recent", &.{"flat"});
    c.gtk_widget_set_visible(remove_btn, 0);
    c.gtk_box_append(cast(*c.GtkBox, actions), remove_btn);

    const scrolled = c.gtk_scrolled_window_new();
    c.gtk_scrolled_window_set_policy(cast(*c.GtkScrolledWindow, scrolled), c.GTK_POLICY_NEVER, c.GTK_POLICY_AUTOMATIC);
    c.gtk_scrolled_window_set_child(cast(*c.GtkScrolledWindow, scrolled), box);
    if (c.gtk_scrolled_window_get_child(cast(*c.GtkScrolledWindow, scrolled))) |vp| {
        c.gtk_viewport_set_scroll_to_focus(cast(*c.GtkViewport, vp), 0);
    }
    c.gtk_widget_set_vexpand(scrolled, 1);

    // Multi-select batch actions page
    const multi_box = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 12);
    c.gtk_widget_set_margin_top(multi_box, 18);
    c.gtk_widget_set_margin_bottom(multi_box, 18);
    c.gtk_widget_set_margin_start(multi_box, 12);
    c.gtk_widget_set_margin_end(multi_box, 12);

    const multi_title: *c.GtkLabel = cast(*c.GtkLabel, c.gtk_label_new(""));
    c.gtk_widget_add_css_class(cast(*c.GtkWidget, multi_title), "title-3");
    wrapCentered(multi_title);
    c.gtk_box_append(cast(*c.GtkBox, multi_box), cast(*c.GtkWidget, multi_title));

    const multi_subtitle: *c.GtkLabel = cast(*c.GtkLabel, c.gtk_label_new(""));
    c.gtk_widget_add_css_class(cast(*c.GtkWidget, multi_subtitle), "dim-label");
    wrapCentered(multi_subtitle);
    c.gtk_box_append(cast(*c.GtkBox, multi_box), cast(*c.GtkWidget, multi_subtitle));

    const sel_btns = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 6);
    c.gtk_widget_set_halign(sel_btns, c.GTK_ALIGN_CENTER);
    const select_all_btn = c.gtk_button_new_with_mnemonic("Select _All");
    c.gtk_widget_add_css_class(select_all_btn, "pill");
    const clear_sel_btn = c.gtk_button_new_with_mnemonic("_Clear");
    c.gtk_widget_add_css_class(clear_sel_btn, "pill");
    c.gtk_box_append(cast(*c.GtkBox, sel_btns), select_all_btn);
    c.gtk_box_append(cast(*c.GtkBox, sel_btns), clear_sel_btn);
    c.gtk_box_append(cast(*c.GtkBox, multi_box), sel_btns);

    const batch_list: *c.GtkListBox = cast(*c.GtkListBox, c.gtk_list_box_new());
    c.gtk_list_box_set_selection_mode(batch_list, c.GTK_SELECTION_NONE);
    c.gtk_widget_add_css_class(cast(*c.GtkWidget, batch_list), "boxed-list");
    const batch_export_row = toolRow(batch_list, "Export All…");
    const batch_merge_row = toolRow(batch_list, "Merge PDFs…");
    const batch_compress_row = toolRow(batch_list, "Compress All…");
    const batch_flatten_row = toolRow(batch_list, "Flatten All…");
    const batch_protect_row = toolRow(batch_list, "Protect All…");
    const batch_repair_row = toolRow(batch_list, "Repair All…");
    c.gtk_box_append(cast(*c.GtkBox, multi_box), cast(*c.GtkWidget, batch_list));

    const multi_scrolled = c.gtk_scrolled_window_new();
    c.gtk_scrolled_window_set_policy(cast(*c.GtkScrolledWindow, multi_scrolled), c.GTK_POLICY_NEVER, c.GTK_POLICY_AUTOMATIC);
    c.gtk_scrolled_window_set_child(cast(*c.GtkScrolledWindow, multi_scrolled), multi_box);
    if (c.gtk_scrolled_window_get_child(cast(*c.GtkScrolledWindow, multi_scrolled))) |vp| {
        c.gtk_viewport_set_scroll_to_focus(cast(*c.GtkViewport, vp), 0);
    }
    c.gtk_widget_set_vexpand(multi_scrolled, 1);

    const toolbar_view: *c.AdwToolbarView = cast(*c.AdwToolbarView, c.adw_toolbar_view_new());
    const header: *c.AdwHeaderBar = cast(*c.AdwHeaderBar, c.adw_header_bar_new());
    c.adw_header_bar_set_title_widget(header, c.adw_window_title_new("Trapezist", ""));
    c.adw_toolbar_view_add_top_bar(toolbar_view, cast(*c.GtkWidget, header));
    // Nothing listed
    const none: *c.AdwStatusPage = cast(*c.AdwStatusPage, c.adw_status_page_new());
    c.adw_status_page_set_icon_name(none, "io.arrufat.trapezist");
    c.adw_status_page_set_title(none, "No Recent Documents");
    c.adw_status_page_set_description(none, "Documents you open show here");
    c.gtk_widget_add_css_class(cast(*c.GtkWidget, none), "compact");
    // Recent documents exist, none selected
    const unselected: *c.AdwStatusPage = cast(*c.AdwStatusPage, c.adw_status_page_new());
    c.adw_status_page_set_icon_name(unselected, "io.arrufat.trapezist");
    c.adw_status_page_set_title(unselected, "No Document Selected");
    c.adw_status_page_set_description(unselected, "Select a document to inspect it, or select multiple for batch actions");
    c.gtk_widget_add_css_class(cast(*c.GtkWidget, unselected), "compact");
    const content: *c.GtkStack = cast(*c.GtkStack, c.gtk_stack_new());
    _ = c.gtk_stack_add_named(content, scrolled, "details");
    _ = c.gtk_stack_add_named(content, multi_scrolled, "multi");
    _ = c.gtk_stack_add_named(content, cast(*c.GtkWidget, unselected), "unselected");
    _ = c.gtk_stack_add_named(content, cast(*c.GtkWidget, none), "none");
    c.gtk_stack_set_visible_child_name(content, "none");
    c.adw_toolbar_view_set_content(toolbar_view, cast(*c.GtkWidget, content));
    c.adw_toolbar_view_add_bottom_bar(toolbar_view, actions);
    c.adw_toolbar_view_set_bottom_bar_style(toolbar_view, c.ADW_TOOLBAR_RAISED);

    return .{
        .root = cast(*c.GtkWidget, toolbar_view),
        .header = header,
        .toolbar_view = toolbar_view,
        .content = content,
        .details_scrolled = cast(*c.GtkScrolledWindow, scrolled),
        .title = title,
        .author = author,
        .progress = progress,
        .progress_label = progress_label,
        .props_box = props_box,
        .open_btn = open_btn,
        .tools_btn = tools_btn,
        .remove_btn = remove_btn,
        .multi_title = multi_title,
        .multi_subtitle = multi_subtitle,
        .select_all_btn = select_all_btn,
        .clear_sel_btn = clear_sel_btn,
        .batch_export_row = batch_export_row,
        .batch_merge_row = batch_merge_row,
        .batch_compress_row = batch_compress_row,
        .batch_flatten_row = batch_flatten_row,
        .batch_protect_row = batch_protect_row,
        .batch_repair_row = batch_repair_row,
    };
}

pub fn connect(self: *Details) void {
    ui.connect(self.open_btn, "clicked", &onOpenClicked, self);
    ui.connect(self.remove_btn, "clicked", &onRemoveClicked, self);
    ui.connect(self.select_all_btn, "clicked", &onSelectAllClicked, self);
    ui.connect(self.clear_sel_btn, "clicked", &onClearSelClicked, self);
    ui.connect(self.batch_export_row, "activated", &onBatchExport, self);
    ui.connect(self.batch_merge_row, "activated", &onBatchMerge, self);
    ui.connect(self.batch_compress_row, "activated", &onBatchCompress, self);
    ui.connect(self.batch_flatten_row, "activated", &onBatchFlatten, self);
    ui.connect(self.batch_protect_row, "activated", &onBatchProtect, self);
    ui.connect(self.batch_repair_row, "activated", &onBatchRepair, self);
}

fn toolRow(list: *c.GtkListBox, title: [*:0]const u8) *c.AdwActionRow {
    const row: *c.AdwActionRow = cast(*c.AdwActionRow, c.adw_action_row_new());
    c.adw_preferences_row_set_title(cast(*c.AdwPreferencesRow, row), title);
    c.gtk_list_box_row_set_activatable(cast(*c.GtkListBoxRow, row), 1);
    const arrow = c.gtk_image_new_from_icon_name("go-next-symbolic");
    c.gtk_widget_add_css_class(arrow, "dim-label");
    c.adw_action_row_add_suffix(row, arrow);
    c.gtk_list_box_append(list, cast(*c.GtkWidget, row));
    return row;
}

fn wrapCentered(label: *c.GtkLabel) void {
    c.gtk_label_set_wrap(label, 1);
    c.gtk_label_set_wrap_mode(label, c.PANGO_WRAP_WORD_CHAR);
    c.gtk_label_set_justify(label, c.GTK_JUSTIFY_CENTER);
    c.gtk_label_set_max_width_chars(label, 1);
    c.gtk_widget_set_hexpand(cast(*c.GtkWidget, label), 1);
}

fn clearBox(box: *c.GtkBox) void {
    while (c.gtk_widget_get_first_child(cast(*c.GtkWidget, box))) |child| {
        c.gtk_box_remove(box, child);
    }
}

/// Nothing listed, so nothing to show
pub fn clear(self: *Details) void {
    self.shown_path_len = 0;
    clearBox(self.props_box);
    c.gtk_stack_set_visible_child_name(self.content, "none");
    c.gtk_widget_set_visible(self.remove_btn, 0);
}

/// Documents are listed, but none are selected
pub fn showUnselected(self: *Details) void {
    self.shown_path_len = 0;
    clearBox(self.props_box);
    c.gtk_stack_set_visible_child_name(self.content, "unselected");
    c.gtk_widget_set_visible(self.remove_btn, 0);
}

/// Show `e`, as listed now
pub fn show(self: *Details, e: recents.Entry) void {
    c.gtk_stack_set_visible_child_name(self.content, "details");
    c.gtk_widget_set_visible(self.remove_btn, 1);
    c.gtk_widget_set_sensitive(self.remove_btn, 1);

    const name = StartPage.basename(e.path);
    c.gtk_label_set_text(self.title, if (e.title) |t| t.ptr else name.ptr);
    c.gtk_label_set_text(self.author, if (e.author) |a| a.ptr else "");
    c.gtk_widget_set_visible(cast(*c.GtkWidget, self.author), @intFromBool(e.author != null));

    // Progress
    const progress = e.progress();
    if (progress) |p| {
        c.gtk_progress_bar_set_fraction(self.progress, p.fraction);
        var buf: [64]u8 = undefined;
        const text = std.fmt.bufPrintSentinel(&buf, "Page {d} of {d} · {d}%", .{ p.page, e.page_count, @as(u32, @intFromFloat(@round(p.fraction * 100))) }, 0) catch "";
        c.gtk_label_set_text(self.progress_label, text.ptr);
    }
    c.gtk_widget_set_visible(c.gtk_widget_get_parent(cast(*c.GtkWidget, self.progress)), @intFromBool(progress != null));

    // Keep existing property rows when refreshing the same document (e.g. popover/window focus)
    if (self.shown_path_len == e.path.len and std.mem.eql(u8, self.shown_path[0..self.shown_path_len], e.path)) return;
    const n = @min(e.path.len, self.shown_path.len);
    @memcpy(self.shown_path[0..n], e.path[0..n]);
    self.shown_path_len = n;
    if (c.gtk_scrolled_window_get_vadjustment(self.details_scrolled)) |adj| {
        c.gtk_adjustment_set_value(adj, 0);
    }

    // File properties (reused from the Properties dialog)
    clearBox(self.props_box);
    var when_buf: [64]u8 = undefined;
    const last_read: ?[]const u8 = if (e.opened > 0) blk: {
        const opened = c.g_date_time_new_from_unix_local(e.opened) orelse break :blk null;
        defer c.g_date_time_unref(opened);
        break :blk if (when(opened, &when_buf)) |z| std.mem.span(z) else null;
    } else null;

    properties.buildSidebarGroups(
        self.props_box,
        self.startPage().window().toast_overlay,
        e.path,
        .{
            .last_read = last_read,
            .annotations = e.annotations,
        },
    );
}

/// Show batch actions for multi-selection in select mode
pub fn showMulti(self: *Details, total: usize, pdf_count: usize) void {
    c.gtk_stack_set_visible_child_name(self.content, "multi");
    c.gtk_widget_set_visible(self.remove_btn, @intFromBool(total > 0));
    c.gtk_widget_set_sensitive(self.remove_btn, @intFromBool(total > 0));

    var title_buf: [64]u8 = undefined;
    const title_z = if (total == 0)
        "No Documents Selected"
    else if (total == 1)
        "1 Document Selected"
    else
        std.fmt.bufPrintSentinel(&title_buf, "{d} Documents Selected", .{total}, 0) catch "Selected";
    c.gtk_label_set_text(self.multi_title, title_z.ptr);

    var sub_buf: [64]u8 = undefined;
    const sub_z: ?[:0]const u8 = if (total == 0)
        "Click cards to select them for batch actions"
    else if (pdf_count == total)
        std.fmt.bufPrintSentinel(&sub_buf, "{d} {s}", .{ pdf_count, if (pdf_count == 1) "PDF" else "PDFs" }, 0) catch null
    else if (pdf_count == 0)
        "PDF tools require at least one PDF"
    else
        std.fmt.bufPrintSentinel(&sub_buf, "{d} {s} · {d} other", .{ pdf_count, if (pdf_count == 1) "PDF" else "PDFs", total - pdf_count }, 0) catch null;
    c.gtk_label_set_text(self.multi_subtitle, if (sub_z) |s| s.ptr else "");
    c.gtk_widget_set_visible(cast(*c.GtkWidget, self.multi_subtitle), @intFromBool(sub_z != null));

    c.gtk_widget_set_sensitive(self.clear_sel_btn, @intFromBool(total > 0));
    c.gtk_widget_set_sensitive(cast(*c.GtkWidget, self.batch_export_row), @intFromBool(total >= 1));
    c.gtk_widget_set_sensitive(cast(*c.GtkWidget, self.batch_merge_row), @intFromBool(pdf_count >= 2));
    const has_pdf = @intFromBool(pdf_count >= 1);
    c.gtk_widget_set_sensitive(cast(*c.GtkWidget, self.batch_compress_row), has_pdf);
    c.gtk_widget_set_sensitive(cast(*c.GtkWidget, self.batch_flatten_row), has_pdf);
    c.gtk_widget_set_sensitive(cast(*c.GtkWidget, self.batch_protect_row), has_pdf);
    c.gtk_widget_set_sensitive(cast(*c.GtkWidget, self.batch_repair_row), has_pdf);
}

/// "Today, 14:05", "Yesterday, 09:30", else the date
fn when(time: *c.GDateTime, buf: []u8) ?[*:0]const u8 {
    const local = c.g_date_time_to_local(time) orelse return null;
    defer c.g_date_time_unref(local);
    const now = c.g_date_time_new_now_local() orelse return null;
    defer c.g_date_time_unref(now);
    const days = daysBetween(local, now) orelse return null;
    const format: [*:0]const u8 = switch (days) {
        0 => "Today, %R",
        1 => "Yesterday, %R",
        else => if (c.g_date_time_get_year(local) == c.g_date_time_get_year(now)) "%-e %B, %R" else "%-e %B %Y",
    };
    const text = c.g_date_time_format(local, format) orelse return null;
    defer c.g_free(text);
    return (std.fmt.bufPrintSentinel(buf, "{s}", .{std.mem.span(text)}, 0) catch return null).ptr;
}

/// Whole days from `from`'s day to `to`'s, in local time
fn daysBetween(from: *c.GDateTime, to: *c.GDateTime) ?i64 {
    const a = midnight(from) orelse return null;
    defer c.g_date_time_unref(a);
    const b = midnight(to) orelse return null;
    defer c.g_date_time_unref(b);
    // Rounded, as a day changing the clock is an hour shorter or longer
    const span: f64 = @floatFromInt(c.g_date_time_difference(b, a));
    return @intFromFloat(@round(span / time_span_day));
}

/// G_TIME_SPAN_DAY, which translate-c cannot take on Windows, where glib
/// spells it with G_GINT64_CONSTANT's `val##LL`
const time_span_day: f64 = 24 * 60 * 60 * std.time.us_per_s;

fn midnight(time: *c.GDateTime) ?*c.GDateTime {
    var y: c_int = 0;
    var m: c_int = 0;
    var d: c_int = 0;
    c.g_date_time_get_ymd(time, &y, &m, &d);
    return c.g_date_time_new_local(y, m, d, 0, 0, 0);
}

fn onOpenClicked(_: *c.GtkWidget, userdata: ?*anyopaque) callconv(.c) void {
    const self: *Details = cast(*Details, userdata orelse return);
    self.startPage().openSelected();
}

fn onRemoveClicked(_: *c.GtkWidget, userdata: ?*anyopaque) callconv(.c) void {
    const self: *Details = cast(*Details, userdata orelse return);
    self.startPage().removeSelected();
}

fn onSelectAllClicked(_: *c.GtkWidget, userdata: ?*anyopaque) callconv(.c) void {
    cast(*Details, userdata orelse return).startPage().selectAll();
}

fn onClearSelClicked(_: *c.GtkWidget, userdata: ?*anyopaque) callconv(.c) void {
    cast(*Details, userdata orelse return).startPage().clearSelection();
}

fn onBatchExport(_: *c.AdwActionRow, userdata: ?*anyopaque) callconv(.c) void {
    cast(*Details, userdata orelse return).startPage().exportSelected();
}

fn onBatchMerge(_: *c.AdwActionRow, userdata: ?*anyopaque) callconv(.c) void {
    cast(*Details, userdata orelse return).startPage().mergeSelected();
}

fn onBatchCompress(_: *c.AdwActionRow, userdata: ?*anyopaque) callconv(.c) void {
    cast(*Details, userdata orelse return).startPage().rewriteSelected(.compress);
}

fn onBatchFlatten(_: *c.AdwActionRow, userdata: ?*anyopaque) callconv(.c) void {
    cast(*Details, userdata orelse return).startPage().rewriteSelected(.flatten);
}

fn onBatchProtect(_: *c.AdwActionRow, userdata: ?*anyopaque) callconv(.c) void {
    cast(*Details, userdata orelse return).startPage().rewriteSelected(.protect);
}

fn onBatchRepair(_: *c.AdwActionRow, userdata: ?*anyopaque) callconv(.c) void {
    cast(*Details, userdata orelse return).startPage().rewriteSelected(.repair);
}
