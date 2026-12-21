//! Number Pages: how page labels count from a page on, as i, ii, iii for front matter
const std = @import("std");
const c = @import("c");
const Document = @import("core").Document;
const NumberStyle = Document.NumberStyle;
const Window = @import("Window.zig");
const dialogs = @import("dialogs.zig");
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
    const responses_with_remove = [_]dialogs.AlertResponse{
        .{ .id = "cancel", .label = tr("_Cancel") },
        .{ .id = "remove", .label = tr("_Remove"), .appearance = c.ADW_RESPONSE_DESTRUCTIVE },
        .{ .id = "apply", .label = tr("_Number"), .appearance = c.ADW_RESPONSE_SUGGESTED },
    };
    const responses_basic = [_]dialogs.AlertResponse{
        .{ .id = "cancel", .label = tr("_Cancel") },
        .{ .id = "apply", .label = tr("_Number"), .appearance = c.ADW_RESPONSE_SUGGESTED },
    };
    _ = dialogs.alert(ui.cast(*c.GtkWidget, window.window), .{
        .heading = tr("Number Pages"),
        .body = body.ptr,
        .extra_child = ui.cast(*c.GtkWidget, group),
        .responses = if (starts_here) &responses_with_remove else &responses_basic,
        .default_response = "apply",
    }, State, state, onResponse);
}

fn onResponse(state: *State, id: [:0]const u8) void {
    defer gpa.destroy(state);
    const w = state.window;
    const doc = w.doc orelse return;
    if (std.mem.eql(u8, id, "remove")) {
        doc.removePageNumbering(state.page) catch w.showDocError(tr("Couldn't number the pages"));
    } else if (std.mem.eql(u8, id, "apply")) {
        const i = c.adw_combo_row_get_selected(state.style);
        const style = if (i < styles.len) styles[i] else .decimal;
        const prefix = ui.textOf(state.prefix);
        const start: u32 = @intFromFloat(@max(1, c.adw_spin_row_get_value(state.start)));
        doc.setPageNumbering(state.page, style, prefix, start) catch w.showDocError(tr("Couldn't number the pages"));
    }
}
