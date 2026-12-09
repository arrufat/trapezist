//! Number Pages: how page labels count from a page on, as i, ii, iii for front matter
const std = @import("std");
const c = @import("c");
const Document = @import("core").Document;
const NumberStyle = Document.NumberStyle;
const Window = @import("Window.zig");
const rows = @import("rows.zig");
const ui = @import("ui.zig");
const i18n = @import("i18n.zig");
const tr = i18n.tr;

const gpa = std.heap.c_allocator;

/// In the order of `style_labels`
const styles = [_]NumberStyle{ .decimal, .roman_lower, .roman_upper, .letters_lower, .letters_upper, .none };
const style_labels = [_:null]?[*:0]const u8{
    i18n.mark("1, 2, 3"),
    i18n.mark("i, ii, iii"),
    i18n.mark("I, II, III"),
    i18n.mark("a, b, c"),
    i18n.mark("A, B, C"),
    i18n.mark("Prefix Only"),
};

const State = struct {
    window: *Window,
    page: usize,
    style: *c.AdwComboRow,
    prefix: *c.AdwEntryRow,
    start: *c.AdwSpinRow,
};

/// Ask how to number the pages from `page` on, starting as they are numbered now
pub fn show(window: *Window, page: usize) void {
    const doc = window.doc orelse return;
    if (!doc.isPdf() or page >= doc.pageCount()) return;
    const current = doc.pageNumbering(gpa, page);
    defer if (current) |n| n.deinit(gpa);
    // Where no range starts here, offer to go on from the page's current number
    const starts_here = if (current) |n| n.first_page == page else false;
    const style: NumberStyle = if (current) |n| n.style else .decimal;
    const prefix: [*:0]const u8 = if (current) |n| n.prefix.ptr else "";
    const start: u32 = if (current) |n| n.start +| @as(u32, @intCast(@min(page - n.first_page, std.math.maxInt(u32)))) else @intCast(@min(page + 1, std.math.maxInt(u32)));

    var page_buf: [24]u8 = undefined;
    var body_buf: [128]u8 = undefined;
    // Translators: the page Number Pages starts at, by its number or printed label
    const body = i18n.print(&body_buf, tr("Page %s and the pages after it, up to the next change in numbering"), .{ui.pageLabel(doc, page, &page_buf).ptr});
    const alert = ui.cast(*c.AdwAlertDialog, c.adw_alert_dialog_new(tr("Number Pages"), body.ptr));
    c.adw_alert_dialog_add_response(alert, "cancel", tr("_Cancel"));
    if (starts_here) {
        c.adw_alert_dialog_add_response(alert, "remove", tr("_Remove"));
        c.adw_alert_dialog_set_response_appearance(alert, "remove", c.ADW_RESPONSE_DESTRUCTIVE);
    }
    c.adw_alert_dialog_add_response(alert, "apply", tr("_Number"));
    c.adw_alert_dialog_set_response_appearance(alert, "apply", c.ADW_RESPONSE_SUGGESTED);
    c.adw_alert_dialog_set_default_response(alert, "apply");
    c.adw_alert_dialog_set_close_response(alert, "cancel");

    const group = ui.cast(*c.AdwPreferencesGroup, c.adw_preferences_group_new());
    const selected = std.mem.findScalar(NumberStyle, &styles, style) orelse 0;
    const state = gpa.create(State) catch return;
    state.* = .{
        .window = window,
        .page = page,
        .style = rows.comboRow(group, tr("Style"), &style_labels, selected),
        .prefix = rows.entryRow(group, tr("Prefix"), prefix),
        .start = rows.spinRow(group, tr("Start At"), null, 1, 99999, @floatFromInt(@max(1, start))),
    };
    c.adw_alert_dialog_set_extra_child(alert, ui.cast(*c.GtkWidget, group));
    // Freed with the dialog, as "closed" may come before "response"
    c.g_object_set_data_full(ui.cast(*c.GObject, alert), "tpz-state", state, &freeState);
    ui.connect(alert, "response", &onResponse, state);
    c.adw_dialog_present(ui.cast(*c.AdwDialog, alert), ui.cast(*c.GtkWidget, window.window));
}

fn onResponse(_: *c.AdwAlertDialog, response: [*:0]const u8, data: ?*anyopaque) callconv(.c) void {
    const state = ui.cast(*State, data.?);
    const w = state.window;
    const doc = w.doc orelse return;
    const id = std.mem.span(response);
    if (std.mem.eql(u8, id, "remove")) {
        doc.removePageNumbering(state.page) catch w.showDocError(tr("Couldn't number the pages"));
    } else if (std.mem.eql(u8, id, "apply")) {
        const i = c.adw_combo_row_get_selected(state.style);
        const style = if (i < styles.len) styles[i] else .decimal;
        const prefix = std.mem.span(c.gtk_editable_get_text(ui.cast(*c.GtkEditable, state.prefix)));
        const start: u32 = @intFromFloat(@max(1, c.adw_spin_row_get_value(state.start)));
        doc.setPageNumbering(state.page, style, prefix, start) catch w.showDocError(tr("Couldn't number the pages"));
    }
}

fn freeState(data: ?*anyopaque) callconv(.c) void {
    gpa.destroy(ui.cast(*State, data.?));
}
