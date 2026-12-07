//! The start page's sidebar: the recent document selected, by its cover and what is known
//! of it, to open, find among its files, or forget
const Details = @This();

const std = @import("std");
const c = @import("c");

const StartPage = @import("../StartPage.zig");
const recents = @import("../../recents.zig");
const ui = @import("../../ui.zig");
const cast = ui.cast;

/// The cover shows this wide at most
const cover_w = 220;

/// Into the window's split view
root: *c.GtkWidget,
/// Holds the main menu
header: *c.AdwHeaderBar,
toolbar_view: *c.AdwToolbarView,
/// Switches between "details" and "none"
content: *c.GtkStack,
picture: *c.GtkPicture,
title: *c.GtkLabel,
author: *c.GtkLabel,
progress: *c.GtkProgressBar,
progress_label: *c.GtkLabel,
file_row: *c.AdwActionRow,
folder_row: *c.AdwActionRow,
format_row: *c.AdwActionRow,
size_row: *c.AdwActionRow,
modified_row: *c.AdwActionRow,
read_row: *c.AdwActionRow,
annotations_row: *c.AdwActionRow,
open_btn: *c.GtkWidget,
folder_btn: *c.GtkWidget,
remove_btn: *c.GtkWidget,

fn startPage(self: *Details) *StartPage {
    return @alignCast(@fieldParentPtr("details", self));
}

pub fn create() Details {
    const box = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 12);
    c.gtk_widget_set_margin_top(box, 18);
    c.gtk_widget_set_margin_bottom(box, 18);
    c.gtk_widget_set_margin_start(box, 12);
    c.gtk_widget_set_margin_end(box, 12);

    const picture: *c.GtkPicture = cast(*c.GtkPicture, c.gtk_picture_new());
    c.gtk_picture_set_content_fit(picture, c.GTK_CONTENT_FIT_CONTAIN);
    c.gtk_picture_set_can_shrink(picture, 1);
    c.gtk_widget_add_css_class(cast(*c.GtkWidget, picture), "tpz-cover");
    c.gtk_widget_set_overflow(cast(*c.GtkWidget, picture), c.GTK_OVERFLOW_HIDDEN);
    c.gtk_widget_set_halign(cast(*c.GtkWidget, picture), c.GTK_ALIGN_CENTER);
    c.gtk_box_append(cast(*c.GtkBox, box), cast(*c.GtkWidget, picture));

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

    const list: *c.GtkListBox = cast(*c.GtkListBox, c.gtk_list_box_new());
    c.gtk_list_box_set_selection_mode(list, c.GTK_SELECTION_NONE);
    c.gtk_widget_add_css_class(cast(*c.GtkWidget, list), "boxed-list");
    const file_row = propertyRow(list, "File");
    const folder_row = propertyRow(list, "Folder");
    const format_row = propertyRow(list, "Format");
    const size_row = propertyRow(list, "Size");
    const modified_row = propertyRow(list, "Modified");
    const read_row = propertyRow(list, "Last Read");
    const annotations_row = propertyRow(list, "Annotations");
    c.gtk_box_append(cast(*c.GtkBox, box), cast(*c.GtkWidget, list));

    // Along the bottom, as the document's sidebar has its views
    const actions = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 6);
    c.gtk_widget_add_css_class(actions, "toolbar");
    const folder_btn = ui.iconButton("folder-open-symbolic", "Show in Folder", &.{"flat"});
    c.gtk_box_append(cast(*c.GtkBox, actions), folder_btn);
    const spacer = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 0);
    c.gtk_widget_set_hexpand(spacer, 1);
    c.gtk_box_append(cast(*c.GtkBox, actions), spacer);
    const remove_btn = ui.iconButton("list-remove-symbolic", "Remove From Recent", &.{"flat"});
    c.gtk_box_append(cast(*c.GtkBox, actions), remove_btn);

    const scrolled = c.gtk_scrolled_window_new();
    c.gtk_scrolled_window_set_policy(cast(*c.GtkScrolledWindow, scrolled), c.GTK_POLICY_NEVER, c.GTK_POLICY_AUTOMATIC);
    c.gtk_scrolled_window_set_child(cast(*c.GtkScrolledWindow, scrolled), box);
    c.gtk_widget_set_vexpand(scrolled, 1);

    const toolbar_view: *c.AdwToolbarView = cast(*c.AdwToolbarView, c.adw_toolbar_view_new());
    const header: *c.AdwHeaderBar = cast(*c.AdwHeaderBar, c.adw_header_bar_new());
    c.adw_header_bar_set_title_widget(header, c.adw_window_title_new("Trapezist", ""));
    c.adw_toolbar_view_add_top_bar(toolbar_view, cast(*c.GtkWidget, header));
    // Nothing listed
    const none: *c.AdwStatusPage = cast(*c.AdwStatusPage, c.adw_status_page_new());
    c.adw_status_page_set_icon_name(none, "document-open-recent-symbolic");
    c.adw_status_page_set_title(none, "No Recent Documents");
    c.adw_status_page_set_description(none, "Documents you open show here");
    c.gtk_widget_add_css_class(cast(*c.GtkWidget, none), "compact");
    const content: *c.GtkStack = cast(*c.GtkStack, c.gtk_stack_new());
    _ = c.gtk_stack_add_named(content, scrolled, "details");
    _ = c.gtk_stack_add_named(content, cast(*c.GtkWidget, none), "none");
    c.gtk_stack_set_visible_child_name(content, "none");
    c.adw_toolbar_view_set_content(toolbar_view, cast(*c.GtkWidget, content));
    c.adw_toolbar_view_add_bottom_bar(toolbar_view, actions);
    c.adw_toolbar_view_set_bottom_bar_style(toolbar_view, c.ADW_TOOLBAR_RAISED);
    // Nothing to act on until a document shows
    c.adw_toolbar_view_set_reveal_bottom_bars(toolbar_view, 0);

    return .{
        .root = cast(*c.GtkWidget, toolbar_view),
        .header = header,
        .toolbar_view = toolbar_view,
        .content = content,
        .picture = picture,
        .title = title,
        .author = author,
        .progress = progress,
        .progress_label = progress_label,
        .file_row = file_row,
        .folder_row = folder_row,
        .format_row = format_row,
        .size_row = size_row,
        .modified_row = modified_row,
        .read_row = read_row,
        .annotations_row = annotations_row,
        .open_btn = open_btn,
        .folder_btn = folder_btn,
        .remove_btn = remove_btn,
    };
}

pub fn connect(self: *Details) void {
    ui.connect(self.open_btn, "clicked", &onOpenClicked, self);
    ui.connect(self.folder_btn, "clicked", &onFolderClicked, self);
    ui.connect(self.remove_btn, "clicked", &onRemoveClicked, self);
}

fn wrapCentered(label: *c.GtkLabel) void {
    c.gtk_label_set_wrap(label, 1);
    c.gtk_label_set_wrap_mode(label, c.PANGO_WRAP_WORD_CHAR);
    c.gtk_label_set_justify(label, c.GTK_JUSTIFY_CENTER);
    c.gtk_label_set_max_width_chars(label, 1);
    c.gtk_widget_set_hexpand(cast(*c.GtkWidget, label), 1);
}

fn propertyRow(list: *c.GtkListBox, title: [*:0]const u8) *c.AdwActionRow {
    const row: *c.AdwActionRow = cast(*c.AdwActionRow, c.adw_action_row_new());
    c.adw_preferences_row_set_title(cast(*c.AdwPreferencesRow, row), title);
    // The value stands out, as in Files' properties
    c.gtk_widget_add_css_class(cast(*c.GtkWidget, row), "property");
    c.adw_action_row_set_subtitle_selectable(row, 1);
    c.adw_preferences_row_set_use_markup(cast(*c.AdwPreferencesRow, row), 0);
    c.gtk_list_box_append(list, cast(*c.GtkWidget, row));
    return row;
}

/// Shown only when it has a value
fn setRow(row: *c.AdwActionRow, value: ?[*:0]const u8) void {
    c.adw_action_row_set_subtitle(row, value orelse "");
    c.gtk_widget_set_visible(cast(*c.GtkWidget, row), @intFromBool(value != null));
}

/// Nothing listed, so nothing to show
pub fn clear(self: *Details) void {
    c.gtk_picture_set_paintable(self.picture, null);
    c.gtk_stack_set_visible_child_name(self.content, "none");
    c.adw_toolbar_view_set_reveal_bottom_bars(self.toolbar_view, 0);
}

/// Show `e`, as listed now, with its cover `texture` as its card has it, if any
pub fn show(self: *Details, e: recents.Entry, texture: ?*c.GdkTexture) void {
    c.gtk_stack_set_visible_child_name(self.content, "details");
    c.adw_toolbar_view_set_reveal_bottom_bars(self.toolbar_view, 1);

    // Cover
    c.gtk_picture_set_paintable(self.picture, if (texture) |t| cast(*c.GdkPaintable, t) else null);
    c.gtk_widget_set_visible(cast(*c.GtkWidget, self.picture), @intFromBool(texture != null));
    if (texture) |t| {
        const tw: f64 = @floatFromInt(c.gdk_texture_get_width(t));
        const th: f64 = @floatFromInt(c.gdk_texture_get_height(t));
        c.gtk_widget_set_size_request(cast(*c.GtkWidget, self.picture), cover_w, @intFromFloat(@round(cover_w * th / tw)));
    }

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

    // File
    setRow(self.file_row, name.ptr);
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = if (std.fs.path.dirname(e.path)) |d| (std.fmt.bufPrintSentinel(&dir_buf, "{s}", .{d}, 0) catch null) else null;
    setRow(self.folder_row, if (dir) |d| d.ptr else null);
    setRow(self.format_row, if (e.format) |f| f.ptr else null);

    const file = c.g_file_new_for_path(e.path.ptr);
    defer c.g_object_unref(file);
    const info = c.g_file_query_info(file, "standard::size,time::modified", c.G_FILE_QUERY_INFO_NONE, null, null);
    defer if (info) |i| c.g_object_unref(i);
    if (info) |i| {
        const size = c.g_format_size(@intCast(c.g_file_info_get_size(i)));
        defer c.g_free(size);
        setRow(self.size_row, size);
        const modified = c.g_file_info_get_modification_date_time(i);
        defer if (modified) |m| c.g_date_time_unref(m);
        var when_buf: [64]u8 = undefined;
        setRow(self.modified_row, if (modified) |m| when(m, &when_buf) else null);
    } else {
        setRow(self.size_row, null);
        setRow(self.modified_row, null);
    }
    if (e.opened > 0) {
        const opened = c.g_date_time_new_from_unix_local(e.opened);
        defer if (opened) |o| c.g_date_time_unref(o);
        var when_buf: [64]u8 = undefined;
        setRow(self.read_row, if (opened) |o| when(o, &when_buf) else null);
    } else {
        setRow(self.read_row, null);
    }
    // Only when there are some
    var annotations_buf: [16]u8 = undefined;
    const annotations = if (e.annotations) |n| if (n > 0) std.fmt.bufPrintSentinel(&annotations_buf, "{d}", .{n}, 0) catch null else null else null;
    setRow(self.annotations_row, if (annotations) |a| a.ptr else null);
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

fn onFolderClicked(button: *c.GtkWidget, userdata: ?*anyopaque) callconv(.c) void {
    const self: *Details = cast(*Details, userdata orelse return);
    const path = self.startPage().selectedPath() orelse return;
    const root = c.gtk_widget_get_root(button);
    ui.showInFolder(if (root) |r| cast(*c.GtkWindow, r) else null, path.ptr);
}

fn onRemoveClicked(_: *c.GtkWidget, userdata: ?*anyopaque) callconv(.c) void {
    const self: *Details = cast(*Details, userdata orelse return);
    self.startPage().removeSelected();
}
