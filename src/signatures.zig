//! Visual signatures, as Papers has: pictures of the user's signature, drawn or imported
//! once and put on any PDF from the page's menu. Each is a PNG with a transparent
//! background in the app's data folder; the dialog to manage them is here too.

const std = @import("std");
const c = @import("c");
const ui = @import("ui.zig");
const dialogs = @import("dialogs.zig");
pub const Pad = @import("signatures/Pad.zig");

/// The folder holding the signatures, made if missing
fn dirPath(buf: []u8) ?[:0]const u8 {
    const path = std.fmt.bufPrintSentinel(buf, "{s}/trapezist/signatures", .{std.mem.span(c.g_get_user_data_dir())}, 0) catch return null;
    if (c.g_mkdir_with_parents(path.ptr, 0o700) != 0) return null;
    return path;
}

/// A path for a new signature, named for the time, so the names sort by age
pub fn newPath(buf: []u8) ?[:0]const u8 {
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = dirPath(&dir_buf) orelse return null;
    return std.fmt.bufPrintSentinel(buf, "{s}/{d}.png", .{ dir, c.g_get_real_time() }, 0) catch null;
}

/// The paths of the signatures, newest first; free with `freeList`
pub fn list(allocator: std.mem.Allocator) [][:0]u8 {
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_path = dirPath(&dir_buf) orelse return &.{};
    const dir = c.g_dir_open(dir_path.ptr, 0, null) orelse return &.{};
    defer c.g_dir_close(dir);
    var paths: std.ArrayList([:0]u8) = .empty;
    while (c.g_dir_read_name(dir)) |name_ptr| {
        const name = std.mem.span(name_ptr);
        if (!std.mem.endsWith(u8, name, ".png")) continue;
        const path = std.fmt.allocPrintSentinel(allocator, "{s}/{s}", .{ dir_path, name }, 0) catch continue;
        paths.append(allocator, path) catch allocator.free(path);
    }
    const items = paths.toOwnedSlice(allocator) catch {
        freeList(allocator, paths.items);
        return &.{};
    };
    std.mem.sort([:0]u8, items, {}, newerFirst);
    return items;
}

fn newerFirst(_: void, a: [:0]u8, b: [:0]u8) bool {
    // Same folder, names of digits: the longer, or the greater, is the newer
    if (a.len != b.len) return a.len > b.len;
    return std.mem.order(u8, a, b) == .gt;
}

pub fn freeList(allocator: std.mem.Allocator, paths: []const [:0]u8) void {
    for (paths) |p| allocator.free(p);
    if (paths.len > 0) allocator.free(paths);
}

/// Make a signature of the picture in `src`: its white background turned transparent, as
/// for a scan or photo of a signature on paper, and cut to the ink
pub fn import(src: [:0]const u8) bool {
    const file = c.g_file_new_for_path(src.ptr) orelse return false;
    defer c.g_object_unref(file);
    const texture = c.gdk_texture_new_from_file(file, null) orelse return false;
    defer c.g_object_unref(texture);
    const w = c.gdk_texture_get_width(texture);
    const h = c.gdk_texture_get_height(texture);
    if (w <= 0 or h <= 0) return false;

    // Cairo's ARGB32 is GTK's default memory format: premultiplied, native byte order
    const surface = c.cairo_image_surface_create(c.CAIRO_FORMAT_ARGB32, w, h) orelse return false;
    defer c.cairo_surface_destroy(surface);
    const stride: usize = @intCast(c.cairo_image_surface_get_stride(surface));
    const data: [*]u8 = c.cairo_image_surface_get_data(surface) orelse return false;
    c.gdk_texture_download(texture, data, stride);
    const pixels = data[0 .. stride * @as(usize, @intCast(h))];
    const box = keyOutWhite(pixels, @intCast(w), @intCast(h), stride) orelse return false;
    c.cairo_surface_mark_dirty(surface);

    const cut = c.cairo_surface_create_for_rectangle(surface, @floatFromInt(box.x), @floatFromInt(box.y), @floatFromInt(box.w), @floatFromInt(box.h)) orelse return false;
    defer c.cairo_surface_destroy(cut);
    // A sub-surface can't be written out itself: drawn onto one of its own
    const out = c.cairo_image_surface_create(c.CAIRO_FORMAT_ARGB32, @intCast(box.w), @intCast(box.h)) orelse return false;
    defer c.cairo_surface_destroy(out);
    const cr = c.cairo_create(out) orelse return false;
    c.cairo_set_source_surface(cr, cut, 0, 0);
    c.cairo_paint(cr);
    c.cairo_destroy(cr);

    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dest = newPath(&buf) orelse return false;
    return c.cairo_surface_write_to_png(out, dest.ptr) == c.CAIRO_STATUS_SUCCESS;
}

const Box = struct { x: usize, y: usize, w: usize, h: usize };

/// Fade out light pixels of premultiplied BGRA `pixels`: white goes, ink stays, and the
/// greys between fade, for smooth edges. Returns the box around what is left, if any.
fn keyOutWhite(pixels: []u8, w: usize, h: usize, stride: usize) ?Box {
    // Lighter than `clear` is gone, darker than `solid` is kept
    const clear = 235.0;
    const solid = 180.0;
    var x0: usize = w;
    var y0: usize = h;
    var x1: usize = 0;
    var y1: usize = 0;
    for (0..h) |y| for (0..w) |x| {
        const px = pixels[y * stride + x * 4 ..][0..4];
        const a: f32 = @floatFromInt(px[3]);
        if (a == 0) continue;
        // Unpremultiplied luminance
        const lum = (0.114 * @as(f32, @floatFromInt(px[0])) + 0.587 * @as(f32, @floatFromInt(px[1])) + 0.299 * @as(f32, @floatFromInt(px[2]))) * 255.0 / a;
        const keep = std.math.clamp((clear - lum) / (clear - solid), 0.0, 1.0);
        for (px) |*ch| ch.* = @intFromFloat(@round(@as(f32, @floatFromInt(ch.*)) * keep));
        if (px[3] < 16) continue;
        x0 = @min(x0, x);
        y0 = @min(y0, y);
        x1 = @max(x1, x + 1);
        y1 = @max(y1, y + 1);
    };
    if (x1 <= x0 or y1 <= y0) return null;
    return .{ .x = x0, .y = y0, .w = x1 - x0, .h = y1 - y0 };
}

test "keyOutWhite clears white, keeps ink and boxes it" {
    // 3x2 BGRA: white, black, white / white, grey 128, white
    var px = [_]u8{
        255, 255, 255, 255, 0,   0,   0,   255, 255, 255, 255, 255,
        255, 255, 255, 255, 128, 128, 128, 255, 255, 255, 255, 255,
    };
    const box = keyOutWhite(&px, 3, 2, 12).?;
    try std.testing.expectEqual(Box{ .x = 1, .y = 0, .w = 1, .h = 2 }, box);
    try std.testing.expectEqual(@as(u8, 0), px[3]);
    try std.testing.expectEqual(@as(u8, 255), px[7]);
    try std.testing.expectEqual(@as(u8, 255), px[19]);
}

// ---------------- The Manage Signatures dialog ----------------

const Manager = struct {
    allocator: std.mem.Allocator,
    dialog: *c.AdwDialog,
    group: *c.AdwPreferencesGroup,
    /// The rows shown, removed to list the signatures anew
    rows: std.ArrayList(*c.GtkWidget) = .empty,
};

const PATH_KEY = "tpz-signature-path";

/// The signatures, to draw, import and delete, over `parent`
pub fn showManager(allocator: std.mem.Allocator, parent: *c.GtkWidget) void {
    const m = allocator.create(Manager) catch return;
    const page = ui.cast(*c.AdwPreferencesPage, c.adw_preferences_page_new());
    const group = ui.cast(*c.AdwPreferencesGroup, c.adw_preferences_group_new());
    c.adw_preferences_group_set_title(group, "Signatures");
    // Small icons, as the file buttons in Properties: text buttons would stretch to the
    // title and description beside them
    const actions = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 6);
    c.gtk_widget_set_valign(actions, c.GTK_ALIGN_CENTER);
    const draw_btn = ui.iconButton("document-edit-symbolic", "Draw a Signature", &.{"flat"});
    const import_btn = ui.iconButton("document-open-symbolic", "Import a Picture of a Signature: a white background turns transparent", &.{"flat"});
    c.gtk_box_append(ui.cast(*c.GtkBox, actions), draw_btn);
    c.gtk_box_append(ui.cast(*c.GtkBox, actions), import_btn);
    c.adw_preferences_group_set_header_suffix(group, actions);
    c.adw_preferences_page_add(page, group);

    const toolbar = c.adw_toolbar_view_new();
    c.adw_toolbar_view_add_top_bar(ui.cast(*c.AdwToolbarView, toolbar), c.adw_header_bar_new());
    c.adw_toolbar_view_set_content(ui.cast(*c.AdwToolbarView, toolbar), ui.cast(*c.GtkWidget, page));
    const dialog = ui.cast(*c.AdwDialog, c.adw_dialog_new());
    c.adw_dialog_set_title(dialog, "Manage Signatures");
    c.adw_dialog_set_content_width(dialog, 440);
    c.adw_dialog_set_content_height(dialog, 480);
    c.adw_dialog_set_child(dialog, toolbar);

    m.* = .{ .allocator = allocator, .dialog = dialog, .group = group };
    refresh(m);
    ui.connect(draw_btn, "clicked", &onDraw, m);
    ui.connect(import_btn, "clicked", &onImport, m);
    ui.connect(dialog, "closed", &onManagerClosed, m);
    c.adw_dialog_present(dialog, parent);
}

fn refresh(m: *Manager) void {
    for (m.rows.items) |row| c.adw_preferences_group_remove(m.group, row);
    m.rows.clearRetainingCapacity();
    const paths = list(m.allocator);
    defer freeList(m.allocator, paths);
    c.adw_preferences_group_set_description(m.group, if (paths.len == 0) "None yet: draw one, or import a picture of one" else null);
    for (paths) |path| {
        const row = c.adw_action_row_new();
        const pic = thumbnail(path, 240, 72);
        c.gtk_widget_set_hexpand(pic, 1);
        c.gtk_widget_set_margin_top(pic, 6);
        c.gtk_widget_set_margin_bottom(pic, 6);
        c.adw_action_row_add_prefix(ui.cast(*c.AdwActionRow, row), pic);
        const del = ui.iconButton("user-trash-symbolic", "Delete Signature", &.{"flat"});
        c.gtk_widget_set_valign(del, c.GTK_ALIGN_CENTER);
        c.g_object_set_data_full(ui.cast(*c.GObject, del), PATH_KEY, c.g_strdup(path.ptr), &c.g_free);
        ui.connect(del, "clicked", &onDelete, m);
        c.adw_action_row_add_suffix(ui.cast(*c.AdwActionRow, row), del);
        c.adw_preferences_group_add(m.group, row);
        m.rows.append(m.allocator, row) catch {};
    }
}

/// The picture of signature `path`, fitted to `w` x `h` pixels, on light paper in a dark
/// theme too, as it is put on pages
pub fn thumbnail(path: [:0]const u8, w: c_int, h: c_int) *c.GtkWidget {
    const pic = c.gtk_picture_new_for_filename(path.ptr);
    c.gtk_picture_set_content_fit(ui.cast(*c.GtkPicture, pic), c.GTK_CONTENT_FIT_CONTAIN);
    c.gtk_picture_set_can_shrink(ui.cast(*c.GtkPicture, pic), 1);
    c.gtk_widget_set_size_request(pic, w, h);
    c.gtk_widget_add_css_class(pic, "tpz-signature");
    // A picture asks for its own size, three times the pad's: clamped both ways, or a
    // menu it is in grows as wide
    var widget = pic;
    for ([_]struct { c.GtkOrientation, c_int }{ .{ c.GTK_ORIENTATION_HORIZONTAL, w }, .{ c.GTK_ORIENTATION_VERTICAL, h } }) |dim| {
        const clamp = c.adw_clamp_new();
        const cl = ui.cast(*c.AdwClamp, clamp);
        c.gtk_orientable_set_orientation(ui.cast(*c.GtkOrientable, clamp), dim[0]);
        c.adw_clamp_set_maximum_size(cl, dim[1]);
        c.adw_clamp_set_tightening_threshold(cl, dim[1]);
        c.adw_clamp_set_child(cl, widget);
        widget = clamp;
    }
    return widget;
}

fn onDelete(btn: *c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    const m = ui.cast(*Manager, data.?);
    const path: [*:0]const u8 = @ptrCast(c.g_object_get_data(ui.cast(*c.GObject, btn), PATH_KEY) orelse return);
    const file = c.g_file_new_for_path(path) orelse return;
    defer c.g_object_unref(file);
    _ = c.g_file_delete(file, null, null);
    refresh(m);
}

fn onDraw(_: *c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    const m = ui.cast(*Manager, data.?);
    Pad.show(m.allocator, ui.cast(*c.GtkWidget, m.dialog), Manager, m, refresh);
}

fn onImport(_: *c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    const m = ui.cast(*Manager, data.?);
    const root = c.gtk_widget_get_root(ui.cast(*c.GtkWidget, m.dialog)) orelse return;
    dialogs.showOpenDialog(ui.cast(*c.GtkWindow, root), dialogs.fileDialog("Import Signature", .images), Manager, m, onImportChosen);
}

fn onImportChosen(m: *Manager, path: [:0]const u8) void {
    if (!import(path)) {
        const toast = c.adw_alert_dialog_new("Can't Import the Picture", "It couldn't be read, or it is all white.");
        c.adw_alert_dialog_add_response(ui.cast(*c.AdwAlertDialog, toast), "close", "_Close");
        c.adw_dialog_present(ui.cast(*c.AdwDialog, toast), ui.cast(*c.GtkWidget, m.dialog));
        return;
    }
    refresh(m);
}

fn onManagerClosed(_: *c.AdwDialog, data: ?*anyopaque) callconv(.c) void {
    const m = ui.cast(*Manager, data.?);
    m.rows.deinit(m.allocator);
    m.allocator.destroy(m);
}
