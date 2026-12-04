//! The document properties dialog (Alt+Return), as in GNOME Papers: the document's
//! metadata, its format, and the file it was opened from.

const std = @import("std");
const c = @import("c");
const ui = @import("gtk_util.zig");
const document = @import("document.zig");
const Document = document.Document;

const PT_PER_MM: f32 = 72.0 / 25.4;

/// Show the properties of `doc`, opened from `path`, over `parent`
pub fn show(parent: *c.GtkWidget, doc: *Document, path: []const u8) void {
    const page = ui.cast(*c.AdwPreferencesPage, c.adw_preferences_page_new());

    var buf: [1024]u8 = undefined;
    const general = group(page, null);
    const info = [_]struct { [*:0]const u8, [*:0]const u8 }{
        .{ "Title", "info:Title" },
        .{ "Subject", "info:Subject" },
        .{ "Author", "info:Author" },
        .{ "Keywords", "info:Keywords" },
        .{ "Creator", "info:Creator" },
        .{ "Producer", "info:Producer" },
    };
    for (info) |entry| {
        if (doc.metadata(entry[1], &buf)) |value| addRow(general, entry[0], value);
    }
    const dates = [_]struct { [*:0]const u8, [*:0]const u8 }{
        .{ "Created", "info:CreationDate" },
        .{ "Modified", "info:ModDate" },
    };
    for (dates) |entry| {
        const raw = doc.metadata(entry[1], &buf) orelse continue;
        var date_buf: [128]u8 = undefined;
        addRow(general, entry[0], formatDate(raw, &date_buf) orelse raw);
    }

    const format = group(page, "Document");
    if (doc.metadata("format", &buf)) |value| addRow(format, "Format", value);
    var count_buf: [32]u8 = undefined;
    addRow(format, "Pages", std.fmt.bufPrint(&count_buf, "{d}", .{doc.pageCount()}) catch "?");
    if (doc.pageCount() > 0) {
        var size_buf: [96]u8 = undefined;
        const sz = doc.page_sizes[0];
        addRow(format, "Paper Size", paperSize(sz.width, sz.height, &size_buf));
    }
    if (doc.metadata("encryption", &buf)) |value| addRow(format, "Security", value);

    const file = group(page, "File");
    addRow(file, "Location", path);
    if (fileSize(path)) |size| {
        const text = c.g_format_size(size);
        defer c.g_free(text);
        addRow(file, "Size", std.mem.span(text));
    }

    const view = ui.cast(*c.AdwToolbarView, c.adw_toolbar_view_new());
    c.adw_toolbar_view_add_top_bar(view, c.adw_header_bar_new());
    c.adw_toolbar_view_set_content(view, ui.cast(*c.GtkWidget, page));

    const dialog = c.adw_dialog_new();
    c.adw_dialog_set_title(dialog, "Properties");
    c.adw_dialog_set_content_width(dialog, 480);
    c.adw_dialog_set_content_height(dialog, 640);
    c.adw_dialog_set_child(dialog, ui.cast(*c.GtkWidget, view));
    c.adw_dialog_present(dialog, parent);
}

fn group(page: *c.AdwPreferencesPage, title: ?[*:0]const u8) *c.AdwPreferencesGroup {
    const g = ui.cast(*c.AdwPreferencesGroup, c.adw_preferences_group_new());
    if (title) |t| c.adw_preferences_group_set_title(g, t);
    c.adw_preferences_page_add(page, g);
    return g;
}

/// A row with the value under a small title, selectable for copying, as Papers shows them
fn addRow(g: *c.AdwPreferencesGroup, title: [*:0]const u8, value: []const u8) void {
    const row = c.adw_action_row_new();
    const pref = ui.cast(*c.AdwPreferencesRow, row);
    c.adw_preferences_row_set_title(pref, title);
    // Metadata is free text: shown as is, not as markup
    c.adw_preferences_row_set_use_markup(pref, 0);
    var value_buf: [1024]u8 = undefined;
    const value_z = std.fmt.bufPrintSentinel(&value_buf, "{s}", .{value}, 0) catch value_buf[0 .. value_buf.len - 1 :0];
    c.adw_action_row_set_subtitle(ui.cast(*c.AdwActionRow, row), value_z.ptr);
    c.adw_action_row_set_subtitle_selectable(ui.cast(*c.AdwActionRow, row), 1);
    c.gtk_widget_add_css_class(row, "property");
    c.adw_preferences_group_add(g, row);
}

/// A PDF date in the local time zone, or null if it isn't one
fn formatDate(raw: []const u8, out: []u8) ?[]const u8 {
    const d = document.parsePdfDate(raw) orelse return null;
    const tz = if (d.utc_offset_min) |off| c.g_time_zone_new_offset(@as(i32, off) * 60) else c.g_time_zone_new_local();
    defer c.g_time_zone_unref(tz);
    const dt = c.g_date_time_new(tz, d.year, d.month, d.day, d.hour, d.minute, @floatFromInt(d.second)) orelse return null;
    defer c.g_date_time_unref(dt);
    const local = c.g_date_time_to_local(dt) orelse return null;
    defer c.g_date_time_unref(local);
    // The day, month and year as words, and a 24-hour time: "20 May 2025, 13:02"
    const text = c.g_date_time_format(local, "%-e %B %Y, %H:%M") orelse return null;
    defer c.g_free(text);
    const span = std.mem.span(text);
    if (span.len > out.len) return null;
    @memcpy(out[0..span.len], span);
    return out[0..span.len];
}

/// "210 × 297 mm (A4, Portrait)", from the size of a page in points
fn paperSize(w: f32, h: f32, out: []u8) []const u8 {
    const w_mm: u32 = @intFromFloat(@round(w / PT_PER_MM));
    const h_mm: u32 = @intFromFloat(@round(h / PT_PER_MM));
    const orientation = if (w > h) "Landscape" else "Portrait";
    if (document.paperName(w, h)) |name| {
        return std.fmt.bufPrint(out, "{d} × {d} mm ({s}, {s})", .{ w_mm, h_mm, name, orientation }) catch "";
    }
    return std.fmt.bufPrint(out, "{d} × {d} mm", .{ w_mm, h_mm }) catch "";
}

fn fileSize(path: []const u8) ?u64 {
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path_z = std.fmt.bufPrintSentinel(&path_buf, "{s}", .{path}, 0) catch return null;
    const file = c.g_file_new_for_path(path_z.ptr) orelse return null;
    defer c.g_object_unref(file);
    const info = c.g_file_query_info(file, "standard::size", c.G_FILE_QUERY_INFO_NONE, null, null) orelse return null;
    defer c.g_object_unref(info);
    return @intCast(c.g_file_info_get_size(info));
}
