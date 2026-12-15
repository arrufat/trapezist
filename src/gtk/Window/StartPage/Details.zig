//! The start page sidebar's Details tab: the recent document selected and what is known
//! of it, to open or find among its files
const Details = @This();

const std = @import("std");
const c = @import("c");

const StartPage = @import("../StartPage.zig");
const Listing = @import("Listing.zig");
const recents = @import("../../recents.zig");
const properties = @import("../../properties.zig");
const menus = @import("../../menus.zig");
const keymap = @import("../../keymap.zig");
const ui = @import("../../ui.zig");
const App = @import("../../App.zig");
const library = @import("core").library;
const writeback = @import("../../writeback.zig");
const batch_edit = @import("../../batch_edit.zig");
const lookup = @import("../../lookup.zig");
const rows = @import("../../rows.zig");
const settings = @import("../../settings.zig");
const i18n = @import("../../i18n.zig");
const tr = i18n.tr;
const cast = ui.cast;

/// The start page sidebar's Details tab
root: *c.GtkWidget,
/// Switches between "details", "multi", "unselected" and "none"
content: *c.GtkStack,
details_scrolled: *c.GtkScrolledWindow,
title: *c.GtkLabel,
author: *c.GtkLabel,
progress: *c.GtkProgressBar,
progress_label: *c.GtkLabel,
props_box: *c.GtkBox,
/// What the document says it is, each written into it as applied; for PDFs only
edit_group: *c.GtkWidget,
lookup_row: *c.AdwActionRow,
edit_rows: [edited_fields.len]*c.AdwEntryRow,
/// Of the document `edit_rows` show, and what they were filled with, owned
edit_path: ?[:0]u8 = null,
edit_values: [edited_fields.len]?[:0]u8 = @splat(null),
edit_signed: bool = false,
/// Path and metadata stamp currently rendered in `props_box`, to avoid tearing it down on focus refresh
shown_path: [std.fs.max_path_bytes]u8 = undefined,
shown_path_len: usize = 0,
shown_stamp: u64 = 0,
open_btn: *c.GtkWidget,
// A folder of the collection, selected
folder_title: *c.GtkLabel,
folder_location: *c.GtkLabel,
folder_open_btn: *c.GtkWidget,
folder_show_row: *c.AdwActionRow,
folder_values: [folder_facts.len]*c.GtkLabel,
// Multi-select batch actions page
/// "selection", or "folder" for a folder selected, which the tools work on all of
multi_head: *c.GtkStack,
/// What the tools work on, for a folder
tools_heading: *c.GtkLabel,
multi_title: *c.GtkLabel,
multi_subtitle: *c.GtkLabel,
select_all_btn: *c.GtkWidget,
clear_sel_btn: *c.GtkWidget,
batch_edit_row: *c.GtkWidget,
/// A row per tool with a `batch` label in `menus.tool_sections`, in order
batch_rows: [batch_count]*c.AdwActionRow,

/// Row title, marked for translation
const edited_fields = [_]struct { library.Field, [*:0]const u8 }{
    .{ .title, i18n.mark("Title") },
    .{ .author, i18n.mark("Author") },
    .{ .subject, i18n.mark("Subject") },
    .{ .keywords, i18n.mark("Keywords") },
};

/// What the folder page tells of a folder, marked for translation
const folder_facts = [_][*:0]const u8{
    i18n.mark("Documents"),
    i18n.mark("PDFs"),
    i18n.mark("Books & Comics"),
    i18n.mark("In Progress"),
    i18n.mark("Size"),
};

const batch_count = blk: {
    var n: usize = 0;
    for (menus.tool_sections) |section| {
        for (section) |tool| n += @intFromBool(tool.batch);
    }
    break :blk n;
};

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

    const open_btn = c.gtk_button_new_with_mnemonic(tr("_Open"));
    c.gtk_widget_add_css_class(open_btn, "pill");
    c.gtk_widget_add_css_class(open_btn, "suggested-action");
    c.gtk_widget_set_halign(open_btn, c.GTK_ALIGN_CENTER);
    c.gtk_box_append(cast(*c.GtkBox, box), open_btn);

    const edit_group = c.adw_preferences_group_new();
    c.adw_preferences_group_set_title(cast(*c.AdwPreferencesGroup, edit_group), tr("Details"));
    c.adw_preferences_group_set_description(cast(*c.AdwPreferencesGroup, edit_group), tr("Written into the file"));
    c.gtk_widget_set_margin_top(edit_group, 6);
    var edit_rows: [edited_fields.len]*c.AdwEntryRow = undefined;
    for (edited_fields, &edit_rows) |field, *row| {
        row.* = cast(*c.AdwEntryRow, c.adw_entry_row_new());
        c.adw_preferences_row_set_title(cast(*c.AdwPreferencesRow, row.*), tr(field[1]));
        c.adw_entry_row_set_show_apply_button(row.*, 1);
        c.adw_preferences_group_add(cast(*c.AdwPreferencesGroup, edit_group), cast(*c.GtkWidget, row.*));
    }
    // A paper's details from Crossref or arXiv, by its DOI or arXiv identifier
    const lookup_row = rows.navigationRow(cast(*c.AdwPreferencesGroup, edit_group), tr("_Look Up Details…"), tr("From its DOI or arXiv identifier"));
    c.adw_preferences_row_set_use_underline(cast(*c.AdwPreferencesRow, lookup_row), 1);
    c.gtk_widget_set_visible(edit_group, 0);
    c.gtk_box_append(cast(*c.GtkBox, box), edit_group);

    const props_box: *c.GtkBox = cast(*c.GtkBox, c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 18));
    c.gtk_widget_set_margin_top(cast(*c.GtkWidget, props_box), 6);
    c.gtk_box_append(cast(*c.GtkBox, box), cast(*c.GtkWidget, props_box));

    const scrolled = c.gtk_scrolled_window_new();
    c.gtk_scrolled_window_set_policy(cast(*c.GtkScrolledWindow, scrolled), c.GTK_POLICY_NEVER, c.GTK_POLICY_AUTOMATIC);
    c.gtk_scrolled_window_set_child(cast(*c.GtkScrolledWindow, scrolled), box);
    if (c.gtk_scrolled_window_get_child(cast(*c.GtkScrolledWindow, scrolled))) |vp| {
        c.gtk_viewport_set_scroll_to_focus(cast(*c.GtkViewport, vp), 0);
    }
    c.gtk_widget_set_vexpand(scrolled, 1);

    // A folder: what it holds, to go into or open in the file manager
    const folder_box = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 12);
    const folder_icon = c.gtk_image_new_from_icon_name("folder-symbolic");
    c.gtk_image_set_pixel_size(cast(*c.GtkImage, folder_icon), 64);
    c.gtk_widget_add_css_class(folder_icon, "dim-label");
    c.gtk_box_append(cast(*c.GtkBox, folder_box), folder_icon);
    const folder_title: *c.GtkLabel = cast(*c.GtkLabel, c.gtk_label_new(""));
    c.gtk_widget_add_css_class(cast(*c.GtkWidget, folder_title), "title-3");
    wrapCentered(folder_title);
    c.gtk_box_append(cast(*c.GtkBox, folder_box), cast(*c.GtkWidget, folder_title));
    const folder_location: *c.GtkLabel = cast(*c.GtkLabel, c.gtk_label_new(""));
    c.gtk_widget_add_css_class(cast(*c.GtkWidget, folder_location), "dim-label");
    wrapCentered(folder_location);
    c.gtk_box_append(cast(*c.GtkBox, folder_box), cast(*c.GtkWidget, folder_location));
    const folder_open_btn = c.gtk_button_new_with_mnemonic(tr("_Open"));
    c.gtk_widget_add_css_class(folder_open_btn, "pill");
    c.gtk_widget_add_css_class(folder_open_btn, "suggested-action");
    c.gtk_widget_set_halign(folder_open_btn, c.GTK_ALIGN_CENTER);
    c.gtk_box_append(cast(*c.GtkBox, folder_box), folder_open_btn);
    const facts = c.adw_preferences_group_new();
    c.adw_preferences_group_set_title(cast(*c.AdwPreferencesGroup, facts), tr("Contents"));
    c.gtk_widget_set_margin_top(facts, 6);
    var folder_values: [folder_facts.len]*c.GtkLabel = undefined;
    for (folder_facts, &folder_values) |fact, *value| {
        const row = c.adw_action_row_new();
        // Not markup, for the "&"
        c.adw_preferences_row_set_use_markup(cast(*c.AdwPreferencesRow, row), 0);
        c.adw_preferences_row_set_title(cast(*c.AdwPreferencesRow, row), tr(fact));
        value.* = cast(*c.GtkLabel, c.gtk_label_new(""));
        c.gtk_widget_add_css_class(cast(*c.GtkWidget, value.*), "dim-label");
        c.adw_action_row_add_suffix(cast(*c.AdwActionRow, row), cast(*c.GtkWidget, value.*));
        c.adw_preferences_group_add(cast(*c.AdwPreferencesGroup, facts), row);
    }
    c.gtk_box_append(cast(*c.GtkBox, folder_box), facts);
    const places = c.adw_preferences_group_new();
    const folder_show_row = cast(*c.AdwActionRow, c.adw_action_row_new());
    c.adw_preferences_row_set_title(cast(*c.AdwPreferencesRow, folder_show_row), tr("Open in File _Manager"));
    c.adw_preferences_row_set_use_underline(cast(*c.AdwPreferencesRow, folder_show_row), 1);
    c.gtk_list_box_row_set_activatable(cast(*c.GtkListBoxRow, folder_show_row), 1);
    const show_icon = c.gtk_image_new_from_icon_name("adw-external-link-symbolic");
    c.adw_action_row_add_suffix(folder_show_row, show_icon);
    c.adw_preferences_group_add(cast(*c.AdwPreferencesGroup, places), cast(*c.GtkWidget, folder_show_row));
    c.gtk_box_append(cast(*c.GtkBox, folder_box), places);

    // Multi-select batch actions page
    const multi_box = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 12);
    c.gtk_widget_set_margin_top(multi_box, 18);
    c.gtk_widget_set_margin_bottom(multi_box, 18);
    c.gtk_widget_set_margin_start(multi_box, 12);
    c.gtk_widget_set_margin_end(multi_box, 12);

    // Atop the tools: how many are selected, or the folder selected
    const head = cast(*c.GtkStack, c.gtk_stack_new());
    c.gtk_stack_set_vhomogeneous(head, 0);
    c.gtk_box_append(cast(*c.GtkBox, multi_box), cast(*c.GtkWidget, head));
    const selection_box = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 12);
    _ = c.gtk_stack_add_named(head, selection_box, "selection");
    _ = c.gtk_stack_add_named(head, folder_box, "folder");
    const tools_heading: *c.GtkLabel = cast(*c.GtkLabel, c.gtk_label_new(""));
    c.gtk_widget_add_css_class(cast(*c.GtkWidget, tools_heading), "heading");
    c.gtk_label_set_xalign(tools_heading, 0);
    c.gtk_widget_set_margin_top(cast(*c.GtkWidget, tools_heading), 12);

    const multi_title: *c.GtkLabel = cast(*c.GtkLabel, c.gtk_label_new(""));
    c.gtk_widget_add_css_class(cast(*c.GtkWidget, multi_title), "title-3");
    wrapCentered(multi_title);
    c.gtk_box_append(cast(*c.GtkBox, selection_box), cast(*c.GtkWidget, multi_title));

    const multi_subtitle: *c.GtkLabel = cast(*c.GtkLabel, c.gtk_label_new(""));
    c.gtk_widget_add_css_class(cast(*c.GtkWidget, multi_subtitle), "dim-label");
    wrapCentered(multi_subtitle);
    c.gtk_box_append(cast(*c.GtkBox, selection_box), cast(*c.GtkWidget, multi_subtitle));

    const sel_btns = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 6);
    c.gtk_widget_set_halign(sel_btns, c.GTK_ALIGN_CENTER);
    const select_all_btn = c.gtk_button_new_with_mnemonic(tr("Select _All"));
    c.gtk_widget_add_css_class(select_all_btn, "pill");
    const clear_sel_btn = c.gtk_button_new_with_mnemonic(tr("_Clear"));
    c.gtk_widget_add_css_class(clear_sel_btn, "pill");
    c.gtk_box_append(cast(*c.GtkBox, sel_btns), select_all_btn);
    c.gtk_box_append(cast(*c.GtkBox, sel_btns), clear_sel_btn);
    c.gtk_box_append(cast(*c.GtkBox, selection_box), sel_btns);
    c.gtk_box_append(cast(*c.GtkBox, multi_box), cast(*c.GtkWidget, tools_heading));

    // What the selected documents say they are, given to them all
    const edit_list: *c.GtkListBox = cast(*c.GtkListBox, c.gtk_list_box_new());
    c.gtk_list_box_set_selection_mode(edit_list, c.GTK_SELECTION_NONE);
    c.gtk_widget_add_css_class(cast(*c.GtkWidget, edit_list), "boxed-list");
    const batch_edit_row = c.adw_action_row_new();
    c.adw_preferences_row_set_title(cast(*c.AdwPreferencesRow, batch_edit_row), tr("_Edit Details…"));
    c.adw_preferences_row_set_use_underline(cast(*c.AdwPreferencesRow, batch_edit_row), 1);
    c.gtk_list_box_row_set_activatable(cast(*c.GtkListBoxRow, batch_edit_row), 1);
    const edit_arrow = c.gtk_image_new_from_icon_name("go-next-symbolic");
    c.gtk_widget_add_css_class(edit_arrow, "dim-label");
    c.adw_action_row_add_suffix(cast(*c.AdwActionRow, batch_edit_row), edit_arrow);
    c.gtk_list_box_append(edit_list, batch_edit_row);
    c.gtk_box_append(cast(*c.GtkBox, multi_box), cast(*c.GtkWidget, edit_list));

    // A list per section of the menus, those with tools for several files
    var batch_rows: [batch_count]*c.AdwActionRow = undefined;
    var n: usize = 0;
    inline for (menus.tool_sections) |section| if (comptime hasBatch(section)) {
        const batch_list: *c.GtkListBox = cast(*c.GtkListBox, c.gtk_list_box_new());
        c.gtk_list_box_set_selection_mode(batch_list, c.GTK_SELECTION_NONE);
        c.gtk_widget_add_css_class(cast(*c.GtkWidget, batch_list), "boxed-list");
        inline for (section) |tool| if (tool.batch) {
            batch_rows[n] = toolRow(batch_list, tr(tool.label), tool.document.?);
            // Gone with its action, as the menus' entries
            c.gtk_widget_set_visible(cast(*c.GtkWidget, batch_rows[n]), @intFromBool((comptime keymap.Action.named(std.mem.span(tool.document.?))).available()));
            n += 1;
        };
        c.gtk_box_append(cast(*c.GtkBox, multi_box), cast(*c.GtkWidget, batch_list));
    };

    const multi_scrolled = c.gtk_scrolled_window_new();
    c.gtk_scrolled_window_set_policy(cast(*c.GtkScrolledWindow, multi_scrolled), c.GTK_POLICY_NEVER, c.GTK_POLICY_AUTOMATIC);
    c.gtk_scrolled_window_set_child(cast(*c.GtkScrolledWindow, multi_scrolled), multi_box);
    if (c.gtk_scrolled_window_get_child(cast(*c.GtkScrolledWindow, multi_scrolled))) |vp| {
        c.gtk_viewport_set_scroll_to_focus(cast(*c.GtkViewport, vp), 0);
    }
    c.gtk_widget_set_vexpand(multi_scrolled, 1);

    // Nothing listed
    const none: *c.AdwStatusPage = cast(*c.AdwStatusPage, c.adw_status_page_new());
    c.adw_status_page_set_icon_name(none, App.app_id);
    c.adw_status_page_set_title(none, tr("No Recent Documents"));
    c.adw_status_page_set_description(none, tr("Documents you open show here"));
    c.gtk_widget_add_css_class(cast(*c.GtkWidget, none), "compact");
    // Recent documents exist, none selected
    const unselected: *c.AdwStatusPage = cast(*c.AdwStatusPage, c.adw_status_page_new());
    c.adw_status_page_set_icon_name(unselected, App.app_id);
    c.adw_status_page_set_title(unselected, tr("No Document Selected"));
    c.adw_status_page_set_description(unselected, tr("Select one to preview it, or several to work on them all"));
    c.gtk_widget_add_css_class(cast(*c.GtkWidget, unselected), "compact");
    const content: *c.GtkStack = cast(*c.GtkStack, c.gtk_stack_new());
    _ = c.gtk_stack_add_named(content, scrolled, "details");
    _ = c.gtk_stack_add_named(content, multi_scrolled, "multi");
    _ = c.gtk_stack_add_named(content, cast(*c.GtkWidget, unselected), "unselected");
    _ = c.gtk_stack_add_named(content, cast(*c.GtkWidget, none), "none");
    c.gtk_stack_set_visible_child_name(content, "none");
    c.gtk_widget_set_vexpand(cast(*c.GtkWidget, content), 1);

    return .{
        .root = cast(*c.GtkWidget, content),
        .content = content,
        .details_scrolled = cast(*c.GtkScrolledWindow, scrolled),
        .title = title,
        .author = author,
        .progress = progress,
        .progress_label = progress_label,
        .props_box = props_box,
        .edit_group = edit_group,
        .lookup_row = lookup_row,
        .edit_rows = edit_rows,
        .open_btn = open_btn,
        .folder_title = folder_title,
        .folder_location = folder_location,
        .folder_open_btn = folder_open_btn,
        .folder_show_row = folder_show_row,
        .folder_values = folder_values,
        .multi_head = head,
        .tools_heading = tools_heading,
        .multi_title = multi_title,
        .multi_subtitle = multi_subtitle,
        .select_all_btn = select_all_btn,
        .clear_sel_btn = clear_sel_btn,
        .batch_edit_row = batch_edit_row,
        .batch_rows = batch_rows,
    };
}

pub fn connect(self: *Details) void {
    ui.connect(self.open_btn, "clicked", &onOpenClicked, self);
    ui.connect(self.folder_open_btn, "clicked", &onOpenClicked, self);
    ui.connect(self.folder_show_row, "activated", &onShowFolder, self);
    ui.connect(self.select_all_btn, "clicked", &onSelectAllClicked, self);
    ui.connect(self.clear_sel_btn, "clicked", &onClearSelClicked, self);
    for (self.edit_rows) |row| ui.connect(row, "apply", &onFieldApplied, self);
    ui.connect(self.lookup_row, "activated", &onLookUp, self);
    ui.connect(self.batch_edit_row, "activated", &onBatchEdit, self);
}

pub fn deinit(self: *Details) void {
    self.forgetEdited();
}

fn forgetEdited(self: *Details) void {
    const a = self.startPage().window().allocator;
    if (self.edit_path) |p| a.free(p);
    self.edit_path = null;
    for (&self.edit_values) |*v| {
        if (v.*) |t| a.free(t);
        v.* = null;
    }
}

/// The details `path` says of itself, to change, if it can be changed: filled again only
/// when they differ from what was shown, so typing isn't lost to a refresh
pub fn showEditable(self: *Details, path: []const u8, details: ?library.Details) void {
    const d = details orelse {
        c.gtk_widget_set_visible(self.edit_group, 0);
        return self.forgetEdited();
    };
    if (!d.writable) {
        c.gtk_widget_set_visible(self.edit_group, 0);
        return self.forgetEdited();
    }
    c.gtk_widget_set_visible(self.edit_group, 1);
    c.gtk_widget_set_visible(cast(*c.GtkWidget, self.lookup_row), @intFromBool(settings.current.lookup_online));
    self.edit_signed = d.signed;
    const same_path = if (self.edit_path) |p| std.mem.eql(u8, p, path) else false;
    var same = same_path;
    for (edited_fields, self.edit_values) |field, old| {
        same = same and std.mem.eql(u8, old orelse "", d.get(field[0]) orelse "");
    }
    if (same) return;
    self.forgetEdited();
    const a = self.startPage().window().allocator;
    self.edit_path = a.dupeSentinel(u8, path, 0) catch null;
    for (edited_fields, self.edit_rows, &self.edit_values) |field, row, *value| {
        const text = d.get(field[0]);
        value.* = if (text) |t| a.dupeSentinel(u8, t, 0) catch null else null;
        c.gtk_editable_set_text(cast(*c.GtkEditable, row), if (text) |t| t.ptr else "");
    }
}

/// `path` asks to be read now to show its details, unless shown already
pub fn showsEditable(self: *Details, path: []const u8) bool {
    return if (self.edit_path) |p| std.mem.eql(u8, p, path) else false;
}

fn onLookUp(_: *c.AdwActionRow, userdata: ?*anyopaque) callconv(.c) void {
    const self: *Details = cast(*Details, userdata orelse return);
    const path = self.edit_path orelse return;
    lookup.show(self.startPage().window(), path);
}

fn onBatchEdit(_: *c.GtkWidget, userdata: ?*anyopaque) callconv(.c) void {
    const self: *Details = cast(*Details, userdata orelse return);
    const sp = self.startPage();
    const w = sp.window();
    var paths = sp.selectedPaths(w.allocator, false);
    defer paths.deinit(w.allocator);
    batch_edit.show(w, @ptrCast(paths.items));
}

fn onFieldApplied(row: *c.AdwEntryRow, userdata: ?*anyopaque) callconv(.c) void {
    const self: *Details = cast(*Details, userdata orelse return);
    const path = self.edit_path orelse return;
    for (edited_fields, self.edit_rows) |field, r| {
        if (r != row) continue;
        const text = std.mem.span(c.gtk_editable_get_text(cast(*c.GtkEditable, row)));
        const change: library.Change = .{ .field = field[0], .value = text };
        if (!self.edit_signed) return self.writeChange(path, change);
        self.confirmSigned(change);
        return;
    }
}

fn writeChange(self: *Details, path: []const u8, change: library.Change) void {
    const w = self.startPage().window();
    writeback.write(w.allocator, w.io, &.{path}, &.{change});
}

/// A signed document keeps its signatures, but they then tell of a change made after them
fn confirmSigned(self: *Details, change: library.Change) void {
    const dialog = c.adw_alert_dialog_new(tr("Change a Signed Document?"), tr("Its signatures stay valid, but they will show that the file was changed after it was signed."));
    c.adw_alert_dialog_add_response(@ptrCast(dialog), "cancel", tr("_Cancel"));
    c.adw_alert_dialog_add_response(@ptrCast(dialog), "change", tr("C_hange"));
    c.adw_alert_dialog_set_default_response(@ptrCast(dialog), "cancel");
    // Kept on the dialog until it answers
    const field_name: [*:0]const u8 = @tagName(change.field);
    c.g_object_set_data(@ptrCast(dialog), "tpz-field", @ptrCast(@constCast(field_name)));
    c.g_object_set_data_full(@ptrCast(dialog), "tpz-value", c.g_strdup(change.value.ptr), &c.g_free);
    ui.connect(dialog, "response", &onSignedResponse, self);
    c.adw_dialog_present(@ptrCast(dialog), @ptrCast(self.startPage().window().window));
}

fn onSignedResponse(dialog: *c.AdwAlertDialog, response: [*:0]const u8, userdata: ?*anyopaque) callconv(.c) void {
    const self: *Details = cast(*Details, userdata orelse return);
    if (!std.mem.eql(u8, std.mem.span(response), "change")) return;
    const path = self.edit_path orelse return;
    const field_name: [*:0]const u8 = @ptrCast(c.g_object_get_data(@ptrCast(dialog), "tpz-field") orelse return);
    const field = std.meta.stringToEnum(library.Field, std.mem.span(field_name)) orelse return;
    const value: [*:0]const u8 = @ptrCast(c.g_object_get_data(@ptrCast(dialog), "tpz-value") orelse return);
    self.writeChange(path, .{ .field = field, .value = std.mem.span(value) });
}

/// Runs `action`, as "win.compress"
fn hasBatch(section: []const menus.Tool) bool {
    for (section) |tool| if (tool.batch) return true;
    return false;
}

fn toolRow(list: *c.GtkListBox, title: [*:0]const u8, action: [*:0]const u8) *c.AdwActionRow {
    const row: *c.AdwActionRow = cast(*c.AdwActionRow, c.adw_action_row_new());
    c.adw_preferences_row_set_title(cast(*c.AdwPreferencesRow, row), title);
    // The menus' labels, with their mnemonics
    c.adw_preferences_row_set_use_underline(cast(*c.AdwPreferencesRow, row), 1);
    c.gtk_list_box_row_set_activatable(cast(*c.GtkListBoxRow, row), 1);
    const arrow = c.gtk_image_new_from_icon_name("go-next-symbolic");
    c.gtk_widget_add_css_class(arrow, "dim-label");
    c.adw_action_row_add_suffix(row, arrow);
    c.gtk_list_box_append(list, cast(*c.GtkWidget, row));
    ui.connect(row, "activated", &onToolRow, @constCast(action));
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

/// No document selected, of those `listed` if any
pub fn showNone(self: *Details, listed: bool) void {
    self.shown_path_len = 0;
    self.shown_stamp = 0;
    clearBox(self.props_box);
    c.gtk_stack_set_visible_child_name(self.content, if (listed) "unselected" else "none");
}

/// Show `e`, as listed now
pub fn show(self: *Details, e: recents.Entry) void {
    c.gtk_stack_set_visible_child_name(self.content, "details");

    const name = ui.basename(e.path);
    c.gtk_label_set_text(self.title, if (e.title) |t| t.ptr else name.ptr);
    c.gtk_label_set_text(self.author, if (e.author) |a| a.ptr else "");
    c.gtk_widget_set_visible(cast(*c.GtkWidget, self.author), @intFromBool(e.author != null));

    // Progress
    const progress = e.progress();
    if (progress) |p| {
        c.gtk_progress_bar_set_fraction(self.progress, p.fraction);
        var buf: [128]u8 = undefined;
        const pct: c_int = @intFromFloat(@round(p.fraction * 100));
        // Translators: the reading position, then how far through in percent
        const text = i18n.print(&buf, tr("Page %d of %d · %d%%"), .{ @as(c_int, @intCast(p.page)), @as(c_int, @intCast(e.page_count)), pct });
        c.gtk_label_set_text(self.progress_label, text.ptr);
    }
    c.gtk_widget_set_visible(c.gtk_widget_get_parent(cast(*c.GtkWidget, self.progress)), @intFromBool(progress != null));

    // Keep existing property rows when refreshing the same document with unchanged metadata
    const stamp = entryStamp(e);
    const same_path = self.shown_path_len == e.path.len and std.mem.eql(u8, self.shown_path[0..self.shown_path_len], e.path);
    if (same_path and self.shown_stamp == stamp) return;
    self.shown_stamp = stamp;
    if (!same_path) {
        const n = @min(e.path.len, self.shown_path.len);
        @memcpy(self.shown_path[0..n], e.path[0..n]);
        self.shown_path_len = n;
        if (c.gtk_scrolled_window_get_vadjustment(self.details_scrolled)) |adj| {
            c.gtk_adjustment_set_value(adj, 0);
        }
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

/// What folder `f` holds, the start page's filter showing
pub fn showFolder(self: *Details, f: *const Listing.Folder) void {
    self.shown_path_len = 0;
    self.shown_stamp = 0;
    c.gtk_stack_set_visible_child_name(self.content, "multi");
    c.gtk_stack_set_visible_child_name(self.multi_head, "folder");
    // The tools are for all it holds, at any depth
    var heading_buf: [128]u8 = undefined;
    const heading = i18n.print(&heading_buf, i18n.trn("For Its %d Document", "For Its %d Documents", f.count), .{@as(c_int, @intCast(f.count))});
    c.gtk_label_set_text(self.tools_heading, heading.ptr);
    c.gtk_widget_set_visible(cast(*c.GtkWidget, self.tools_heading), 1);
    self.syncTools(f.count, f.pdfs);
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const name = std.fmt.bufPrintSentinel(&buf, "{s}", .{std.fs.path.basename(f.path)}, 0) catch "";
    c.gtk_label_set_text(self.folder_title, name.ptr);
    // Where it is, from the home folder as "~/…"
    const dir = std.fs.path.dirname(f.path) orelse "";
    const home = std.mem.span(c.g_get_home_dir());
    const location = if (home.len > 0 and std.mem.startsWith(u8, dir, home))
        std.fmt.bufPrintSentinel(&buf, "~{s}", .{dir[home.len..]}, 0) catch ""
    else
        std.fmt.bufPrintSentinel(&buf, "{s}", .{dir}, 0) catch "";
    c.gtk_label_set_text(self.folder_location, location.ptr);
    for (self.folder_values, 0..) |label, i| {
        var value_buf: [64]u8 = undefined;
        const value: [:0]const u8 = switch (i) {
            0 => std.fmt.bufPrintSentinel(&value_buf, "{d}", .{f.count}, 0) catch "",
            1 => std.fmt.bufPrintSentinel(&value_buf, "{d}", .{f.pdfs}, 0) catch "",
            2 => std.fmt.bufPrintSentinel(&value_buf, "{d}", .{f.count - f.pdfs}, 0) catch "",
            3 => std.fmt.bufPrintSentinel(&value_buf, "{d}", .{f.in_progress}, 0) catch "",
            else => blk: {
                const size = c.g_format_size(f.size) orelse break :blk "";
                defer c.g_free(size);
                break :blk std.fmt.bufPrintSentinel(&value_buf, "{s}", .{std.mem.span(size)}, 0) catch "";
            },
        };
        c.gtk_label_set_text(label, value.ptr);
    }
}

fn onShowFolder(_: *c.AdwActionRow, userdata: ?*anyopaque) callconv(.c) void {
    cast(*Details, userdata orelse return).startPage().showSelectedFolder();
}

/// Batch actions for the `total` (two or more) documents selected
pub fn showMulti(self: *Details, total: usize, pdf_count: usize) void {
    c.gtk_stack_set_visible_child_name(self.content, "multi");
    c.gtk_stack_set_visible_child_name(self.multi_head, "selection");
    c.gtk_widget_set_visible(cast(*c.GtkWidget, self.tools_heading), 0);

    var title_buf: [128]u8 = undefined;
    const title_z = i18n.print(&title_buf, i18n.trn("%d Document Selected", "%d Documents Selected", total), .{@as(c_int, @intCast(total))});
    c.gtk_label_set_text(self.multi_title, title_z.ptr);

    var sub_buf: [128]u8 = undefined;
    const pdfs_c: c_int = @intCast(pdf_count);
    const sub_z: [:0]const u8 = if (pdf_count == total)
        i18n.print(&sub_buf, i18n.trn("%d PDF", "%d PDFs", pdf_count), .{pdfs_c})
    else if (pdf_count == 0)
        std.mem.span(tr("PDF tools need a PDF"))
    else
        // Translators: how many of the documents selected are PDFs, then how many aren't
        i18n.print(&sub_buf, i18n.trn("%d PDF · %d other", "%d PDFs · %d other", pdf_count), .{ pdfs_c, @as(c_int, @intCast(total - pdf_count)) });
    c.gtk_label_set_text(self.multi_subtitle, sub_z.ptr);
    self.syncTools(total, pdf_count);
}

/// The tools that suit `total` documents, `pdf_count` of them PDFs
fn syncTools(self: *Details, total: usize, pdf_count: usize) void {
    var n: usize = 0;
    inline for (menus.tool_sections) |section| {
        inline for (section) |tool| if (tool.batch) {
            c.gtk_widget_set_sensitive(cast(*c.GtkWidget, self.batch_rows[n]), @intFromBool(tool.files.?.suits(total, pdf_count)));
            n += 1;
        };
    }
}

fn entryStamp(e: recents.Entry) u64 {
    var h = std.hash.Wyhash.init(0);
    h.update(e.path);
    h.update(std.mem.asBytes(&e.opened));
    const annots: u64 = e.annotations orelse std.math.maxInt(u64);
    h.update(std.mem.asBytes(&annots));
    const file_size: u64 = ui.fileSize(e.path) orelse std.math.maxInt(u64);
    h.update(std.mem.asBytes(&file_size));
    // Metadata edits can keep the size
    const modified: i64 = ui.fileModified(e.path) orelse std.math.minInt(i64);
    h.update(std.mem.asBytes(&modified));
    return h.final();
}

/// "Today, 14:05", "Yesterday, 09:30", else the date
fn when(time: *c.GDateTime, buf: []u8) ?[*:0]const u8 {
    const local = c.g_date_time_to_local(time) orelse return null;
    defer c.g_date_time_unref(local);
    const now = c.g_date_time_new_now_local() orelse return null;
    defer c.g_date_time_unref(now);
    const days = daysBetween(local, now) orelse return null;
    const format: [*:0]const u8 = switch (days) {
        // Translators: a time today, as strftime's %R
        0 => tr("Today, %R"),
        // Translators: a time yesterday, as strftime's %R
        1 => tr("Yesterday, %R"),
        else => if (c.g_date_time_get_year(local) == c.g_date_time_get_year(now))
            // Translators: a date this year and its time, in g_date_time_format's codes
            tr("%-e %B, %R")
        else
            // Translators: a date in another year, in g_date_time_format's codes
            tr("%-e %B %Y"),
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

fn onSelectAllClicked(_: *c.GtkWidget, userdata: ?*anyopaque) callconv(.c) void {
    cast(*Details, userdata orelse return).startPage().selectAll();
}

fn onClearSelClicked(_: *c.GtkWidget, userdata: ?*anyopaque) callconv(.c) void {
    cast(*Details, userdata orelse return).startPage().clearSelection();
}

fn onToolRow(row: *c.GtkWidget, userdata: ?*anyopaque) callconv(.c) void {
    _ = c.gtk_widget_activate_action(row, cast([*:0]const u8, userdata orelse return), null);
}
