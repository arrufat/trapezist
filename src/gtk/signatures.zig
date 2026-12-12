//! Visual signatures: transparent PNGs in the app's data folder, and their manager dialog

const std = @import("std");
const c = @import("c");
const ui = @import("ui.zig");
const i18n = @import("i18n.zig");
const tr = i18n.tr;
const rows = @import("rows.zig");
const dialogs = @import("dialogs.zig");
const settings = @import("settings.zig");
const Document = @import("core").Document;
pub const Pad = @import("signatures/Pad.zig");

/// Made if missing
fn dirPath(buf: []u8) ?[:0]const u8 {
    const path = std.fmt.bufPrintSentinel(buf, "{s}/trapezist/signatures", .{std.mem.span(c.g_get_user_data_dir())}, 0) catch return null;
    if (c.g_mkdir_with_parents(path.ptr, 0o700) != 0) return null;
    return path;
}

/// Named for the time, so names sort by age
pub fn newPath(buf: []u8) ?[:0]const u8 {
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = dirPath(&dir_buf) orelse return null;
    return std.fmt.bufPrintSentinel(buf, "{s}/{d}.png", .{ dir, c.g_get_real_time() }, 0) catch null;
}

/// In the order the user set, with any added since first, newest first; free with
/// `freeList`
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
    var order_buf: [std.fs.max_path_bytes]u8 = undefined;
    var text: [*c]u8 = null;
    var len: usize = 0;
    if (orderPath(&order_buf)) |order| _ = c.g_file_get_contents(order.ptr, &text, &len, null);
    defer c.g_free(text);
    std.mem.sort([:0]u8, items, Order{ .text = if (text) |t| t[0..len] else "" }, Order.lessThan);
    return items;
}

/// The file keeping the order, one signature's file name a line
fn orderPath(buf: []u8) ?[:0]const u8 {
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = dirPath(&dir_buf) orelse return null;
    return std.fmt.bufPrintSentinel(buf, "{s}/order", .{dir}, 0) catch null;
}

/// Keep `paths` in this order; names deleted since just drop out of it
pub fn setOrder(paths: []const [:0]const u8) void {
    var order_buf: [std.fs.max_path_bytes]u8 = undefined;
    const order = orderPath(&order_buf) orelse return;
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(std.heap.c_allocator);
    for (paths) |p| {
        text.appendSlice(std.heap.c_allocator, std.fs.path.basename(p)) catch return;
        text.append(std.heap.c_allocator, '\n') catch return;
    }
    _ = c.g_file_set_contents(order.ptr, text.items.ptr, @intCast(text.items.len), null);
}

const Order = struct {
    /// File names, a line each
    text: []const u8,

    /// Where `path` is in the order, or null for one added since
    fn rank(o: Order, path: []const u8) ?usize {
        const name = std.fs.path.basename(path);
        var lines = std.mem.splitScalar(u8, o.text, '\n');
        var i: usize = 0;
        while (lines.next()) |line| : (i += 1) if (std.mem.eql(u8, line, name)) return i;
        return null;
    }

    fn lessThan(o: Order, a: [:0]u8, b: [:0]u8) bool {
        const ra = o.rank(a) orelse return if (o.rank(b) == null) newerFirst({}, a, b) else true;
        const rb = o.rank(b) orelse return false;
        return ra < rb;
    }
};

test "signatures keep their order, with new ones first" {
    var paths = [_][:0]u8{ @constCast("/s/100.png"), @constCast("/s/200.png"), @constCast("/s/300.png"), @constCast("/s/400.png") };
    std.mem.sort([:0]u8, &paths, Order{ .text = "100.png\n300.png\n200.png\ngone.png\n" }, Order.lessThan);
    try std.testing.expectEqualStrings("/s/400.png", paths[0]);
    try std.testing.expectEqualStrings("/s/100.png", paths[1]);
    try std.testing.expectEqualStrings("/s/300.png", paths[2]);
    try std.testing.expectEqualStrings("/s/200.png", paths[3]);
    // With no order yet, newest first
    std.mem.sort([:0]u8, &paths, Order{ .text = "" }, Order.lessThan);
    try std.testing.expectEqualStrings("/s/400.png", paths[0]);
    try std.testing.expectEqualStrings("/s/100.png", paths[3]);
}

/// Where an item at `from` goes when dropped before, or else after, the one at `target`
fn dropIndex(from: usize, target: usize, after: bool) usize {
    const to = target + @intFromBool(after);
    return if (from < to) to - 1 else to;
}

test "a dropped signature lands beside the one it is dropped on" {
    try std.testing.expectEqual(@as(usize, 2), dropIndex(0, 2, false) + 1);
    try std.testing.expectEqual(@as(usize, 2), dropIndex(0, 2, true));
    try std.testing.expectEqual(@as(usize, 0), dropIndex(3, 0, false));
    try std.testing.expectEqual(@as(usize, 1), dropIndex(3, 0, true));
    try std.testing.expectEqual(@as(usize, 1), dropIndex(1, 1, false));
}

/// Move the signature at `from` in `list`'s order to `to`
fn move(allocator: std.mem.Allocator, from: usize, to: usize) void {
    const paths = list(allocator);
    defer freeList(allocator, paths);
    if (from >= paths.len or to >= paths.len or from == to) return;
    const moving = paths[from];
    if (from < to) {
        std.mem.copyForwards([:0]u8, paths[from..to], paths[from + 1 .. to + 1]);
    } else {
        std.mem.copyBackwards([:0]u8, paths[to + 1 .. from + 1], paths[to..from]);
    }
    paths[to] = moving;
    setOrder(paths);
}

fn newerFirst(_: void, a: [:0]u8, b: [:0]u8) bool {
    // Names are digits: longer, or else greater, is newer
    if (a.len != b.len) return a.len > b.len;
    return std.mem.order(u8, a, b) == .gt;
}

pub fn freeList(allocator: std.mem.Allocator, paths: []const [:0]u8) void {
    for (paths) |p| allocator.free(p);
    if (paths.len > 0) allocator.free(paths);
}

/// Keys out the white background of a scan or photo, and crops to the ink
pub fn import(src: [:0]const u8) bool {
    const file = c.g_file_new_for_path(src.ptr) orelse return false;
    defer c.g_object_unref(file);
    const texture = c.gdk_texture_new_from_file(file, null) orelse return false;
    defer c.g_object_unref(texture);
    const w = c.gdk_texture_get_width(texture);
    const h = c.gdk_texture_get_height(texture);
    if (w <= 0 or h <= 0) return false;

    // Same as GTK's default memory format: premultiplied, native byte order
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
    // A sub-surface can't be written out directly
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

/// Fade light pixels of premultiplied BGRA, keeping smooth edges; returns the ink's box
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
    rows: std.ArrayList(*c.GtkWidget) = .empty,
};

const PATH_KEY = "tpz-signature-path";
const INDEX_KEY = "tpz-signature-index";

/// Moving without dragging, as in the tools' file lists: up and down a place
fn moveButton(m: *Manager, row: *c.AdwActionRow, from: usize, to: usize, icon: [*:0]const u8, tip: [*:0]const u8) void {
    const btn = ui.iconButton(icon, tip, &.{"flat"});
    c.gtk_widget_set_valign(btn, c.GTK_ALIGN_CENTER);
    // The first can't go up, nor the last down
    c.gtk_widget_set_sensitive(btn, @intFromBool(to != from));
    // Both places, plus one, packed in the pointer
    c.g_object_set_data(ui.cast(*c.GObject, btn), INDEX_KEY, @ptrFromInt((from + 1) << 16 | (to + 1)));
    ui.connect(btn, "clicked", &onMoveClicked, m);
    c.adw_action_row_add_suffix(row, btn);
}

fn onMoveClicked(btn: *c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    const m = ui.cast(*Manager, data.?);
    const packed_places = @intFromPtr(c.g_object_get_data(ui.cast(*c.GObject, btn), INDEX_KEY));
    move(m.allocator, (packed_places >> 16) - 1, (packed_places & 0xffff) - 1);
    refresh(m);
}

fn refreshLater(data: ?*anyopaque) callconv(.c) void {
    refresh(ui.cast(*Manager, data.?));
}

fn rowIndex(row: *anyopaque) usize {
    return @intFromPtr(c.g_object_get_data(ui.cast(*c.GObject, row), INDEX_KEY)) - 1;
}

/// Dragging a row carries its place in the list
fn onDragPrepare(_: *c.GtkDragSource, _: f64, _: f64, data: ?*anyopaque) callconv(.c) ?*c.GdkContentProvider {
    var value = std.mem.zeroes(c.GValue);
    _ = c.g_value_init(&value, c.G_TYPE_UINT);
    defer c.g_value_unset(&value);
    c.g_value_set_uint(&value, @intCast(rowIndex(data.?)));
    return c.gdk_content_provider_new_for_value(&value);
}

/// The row itself follows the pointer
fn onDragBegin(source: *c.GtkDragSource, _: *c.GdkDrag, data: ?*anyopaque) callconv(.c) void {
    const row = ui.cast(*c.GtkWidget, data.?);
    const paintable = c.gtk_widget_paintable_new(row);
    defer c.g_object_unref(paintable);
    c.gtk_drag_source_set_icon(source, ui.cast(*c.GdkPaintable, paintable), 0, 0);
}

fn onDrop(target: *c.GtkDropTarget, value: *const c.GValue, _: f64, y: f64, data: ?*anyopaque) callconv(.c) c.gboolean {
    const m = ui.cast(*Manager, data.?);
    const row = c.gtk_event_controller_get_widget(ui.cast(*c.GtkEventController, target)) orelse return 0;
    const from: usize = c.g_value_get_uint(value);
    const after = y > @as(f64, @floatFromInt(c.gtk_widget_get_height(row))) / 2;
    move(m.allocator, from, dropIndex(from, rowIndex(row), after));
    _ = c.g_idle_add_once(&refreshLater, m);
    return 1;
}

pub fn showManager(allocator: std.mem.Allocator, parent: *c.GtkWidget) ?*c.AdwDialog {
    const m = allocator.create(Manager) catch return null;
    const page = ui.cast(*c.AdwPreferencesPage, c.adw_preferences_page_new());
    const group = rows.group(page, tr("Signatures"), null);
    // Text buttons would stretch to the title and description beside them
    const actions = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 6);
    c.gtk_widget_set_valign(actions, c.GTK_ALIGN_CENTER);
    const draw_btn = ui.iconButton("signature-symbolic", tr("Draw a Signature"), &.{"flat"});
    const import_btn = ui.iconButton("document-open-symbolic", tr("Import a Picture"), &.{"flat"});
    c.gtk_box_append(ui.cast(*c.GtkBox, actions), draw_btn);
    c.gtk_box_append(ui.cast(*c.GtkBox, actions), import_btn);
    c.adw_preferences_group_set_header_suffix(group, actions);

    const dialog = ui.pageDialog(tr("Manage Signatures"), &.{c.adw_header_bar_new()}, page, 440);

    m.* = .{ .allocator = allocator, .dialog = dialog, .group = group };
    refresh(m);
    ui.connect(draw_btn, "clicked", &onDraw, m);
    ui.connect(import_btn, "clicked", &onImport, m);
    ui.connect(dialog, "closed", &onManagerClosed, m);
    c.adw_dialog_present(dialog, parent);
    return dialog;
}

fn refresh(m: *Manager) void {
    for (m.rows.items) |row| c.adw_preferences_group_remove(m.group, row);
    m.rows.clearRetainingCapacity();
    const paths = list(m.allocator);
    defer freeList(m.allocator, paths);
    c.adw_preferences_group_set_description(m.group, if (paths.len == 0) tr("Draw a signature or import a picture of one") else null);
    for (paths, 0..) |path, i| {
        const row = c.adw_action_row_new();
        // Its place in the list, plus one, for moving it
        c.g_object_set_data(ui.cast(*c.GObject, row), INDEX_KEY, @ptrFromInt(i + 1));
        if (paths.len > 1) {
            const drag = c.gtk_drag_source_new().?;
            c.gtk_drag_source_set_actions(drag, c.GDK_ACTION_MOVE);
            ui.connect(drag, "prepare", &onDragPrepare, row);
            ui.connect(drag, "drag-begin", &onDragBegin, row);
            c.gtk_widget_add_controller(row, ui.cast(*c.GtkEventController, drag));
            const drop = c.gtk_drop_target_new(c.G_TYPE_UINT, c.GDK_ACTION_MOVE).?;
            ui.connect(drop, "drop", &onDrop, m);
            c.gtk_widget_add_controller(row, ui.cast(*c.GtkEventController, drop));
        }
        const pic = thumbnail(path, 240, 72);
        c.gtk_widget_set_hexpand(pic, 1);
        c.gtk_widget_set_margin_top(pic, 6);
        c.gtk_widget_set_margin_bottom(pic, 6);
        c.adw_action_row_add_prefix(ui.cast(*c.AdwActionRow, row), pic);
        // Before the picture: each prefix goes first
        const handle = c.gtk_image_new_from_icon_name("list-drag-handle-symbolic");
        c.gtk_widget_add_css_class(handle, "dim-label");
        c.adw_action_row_add_prefix(ui.cast(*c.AdwActionRow, row), handle);
        const del = ui.iconButton("user-trash-symbolic", tr("Delete Signature"), &.{"flat"});
        c.gtk_widget_set_valign(del, c.GTK_ALIGN_CENTER);
        c.g_object_set_data_full(ui.cast(*c.GObject, del), PATH_KEY, c.g_strdup(path.ptr), &c.g_free);
        ui.connect(del, "clicked", &onDelete, m);
        if (paths.len > 1) {
            moveButton(m, ui.cast(*c.AdwActionRow, row), i, i -| 1, "go-up-symbolic", tr("Move Up"));
            moveButton(m, ui.cast(*c.AdwActionRow, row), i, @min(i + 1, paths.len - 1), "go-down-symbolic", tr("Move Down"));
        }
        c.adw_action_row_add_suffix(ui.cast(*c.AdwActionRow, row), del);
        c.adw_preferences_group_add(m.group, row);
        m.rows.append(m.allocator, row) catch {};
    }
}

/// Fitted to `w` x `h`, on light paper even in a dark theme, as on pages
/// The inks offered beside As Drawn, those of common pens: forms often ask for blue
const inks = [_]struct { [3]u8, [:0]const u8, [:0]const u8 }{
    .{ .{ 0, 0, 0 }, i18n.mark("Black"), "tpz-ink-black" },
    .{ .{ 0x1a, 0x3c, 0x8c }, i18n.mark("Blue"), "tpz-ink-blue" },
    .{ .{ 0xa5, 0x1d, 0x2d }, i18n.mark("Red"), "tpz-ink-red" },
    .{ .{ 0x1d, 0x5e, 0x36 }, i18n.mark("Dark Green"), "tpz-ink-green" },
};

/// The ink choices, then a button for each saved signature in `paths`, in order, each
/// calling `on_click` with `data`; `pickedPath` says which was clicked
pub fn pickerButtons(paths: []const [:0]u8, on_click: *const fn (*c.GtkButton, ?*anyopaque) callconv(.c) void, data: ?*anyopaque) *c.GtkWidget {
    const outer = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 6);
    const box = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 2);
    c.gtk_box_append(ui.cast(*c.GtkBox, outer), inkChooser(box));
    c.gtk_box_append(ui.cast(*c.GtkBox, outer), box);
    for (paths) |path| {
        const btn = c.gtk_button_new();
        c.gtk_button_set_child(ui.cast(*c.GtkButton, btn), thumbnail(path, 180, 56));
        c.gtk_widget_add_css_class(btn, "flat");
        c.g_object_set_data_full(ui.cast(*c.GObject, btn), PATH_KEY, c.g_strdup(path.ptr), &c.g_free);
        ui.connect(btn, "clicked", on_click, data);
        c.gtk_box_append(ui.cast(*c.GtkBox, box), btn);
    }
    return outer;
}

const INK_KEY = "tpz-ink";

/// Round swatches: As Drawn and the `inks`; choosing one keeps it in the settings and
/// shows `thumbs`' signatures in it
fn inkChooser(thumbs: *c.GtkWidget) *c.GtkWidget {
    const row = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 6);
    c.gtk_widget_set_halign(row, c.GTK_ALIGN_CENTER);
    c.gtk_widget_set_margin_top(row, 4);
    const current = settings.current.signature_ink;
    var group: ?*c.GtkToggleButton = null;
    for (0..inks.len + 1) |i| {
        const btn = ui.cast(*c.GtkToggleButton, c.gtk_toggle_button_new());
        const w = ui.cast(*c.GtkWidget, btn);
        c.gtk_widget_add_css_class(w, "tpz-ink");
        // Round, not stretched by the row
        c.gtk_widget_set_valign(w, c.GTK_ALIGN_CENTER);
        if (i == 0) {
            c.gtk_widget_add_css_class(w, "tpz-ink-drawn");
            c.gtk_button_set_icon_name(ui.cast(*c.GtkButton, btn), "signature-symbolic");
            c.gtk_widget_set_tooltip_text(w, tr("As Drawn"));
        } else {
            const ink = inks[i - 1];
            c.gtk_widget_add_css_class(w, ink[2].ptr);
            c.gtk_widget_set_tooltip_text(w, tr(ink[1].ptr));
            // The ink, plus one so as drawn is zero
            c.g_object_set_data(ui.cast(*c.GObject, btn), INK_KEY, @ptrFromInt(@as(usize, std.mem.readInt(u24, &ink[0], .big)) + 1));
        }
        if (group) |g| c.gtk_toggle_button_set_group(btn, g) else group = btn;
        const here = if (i == 0) current == null else if (current) |cur| std.mem.eql(u8, &cur, &inks[i - 1][0]) else false;
        if (here) c.gtk_toggle_button_set_active(btn, 1);
        ui.connect(btn, "toggled", &onInkToggled, thumbs);
        c.gtk_box_append(ui.cast(*c.GtkBox, row), w);
    }
    return row;
}

fn onInkToggled(btn: *c.GtkToggleButton, data: ?*anyopaque) callconv(.c) void {
    if (c.gtk_toggle_button_get_active(btn) == 0) return;
    const value = @intFromPtr(c.g_object_get_data(ui.cast(*c.GObject, btn), INK_KEY));
    var ink: [3]u8 = undefined;
    if (value > 0) std.mem.writeInt(u24, &ink, @intCast(value - 1), .big);
    settings.setSignatureInk(if (value > 0) ink else null);
    retint(ui.cast(*c.GtkWidget, data.?));
}

/// Show the signatures of `pickerButtons`' list in the ink chosen now
fn retint(thumbs: *c.GtkWidget) void {
    var child = c.gtk_widget_get_first_child(thumbs);
    while (child) |btn| : (child = c.gtk_widget_get_next_sibling(btn)) {
        const ptr: [*:0]const u8 = @ptrCast(c.g_object_get_data(ui.cast(*c.GObject, btn), PATH_KEY) orelse continue);
        c.gtk_button_set_child(ui.cast(*c.GtkButton, btn), thumbnail(std.mem.span(ptr), 180, 56));
    }
}

/// The signature at `path` in `ink`; null if it can't be read
fn inkedTexture(path: [:0]const u8, ink: [3]u8) ?*c.GdkTexture {
    const texture = c.gdk_texture_new_from_filename(path.ptr, null) orelse return null;
    defer c.g_object_unref(texture);
    const downloader = c.gdk_texture_downloader_new(texture) orelse return null;
    defer c.gdk_texture_downloader_free(downloader);
    c.gdk_texture_downloader_set_format(downloader, c.GDK_MEMORY_R8G8B8A8_PREMULTIPLIED);
    var stride: usize = 0;
    const bytes = c.gdk_texture_downloader_download_bytes(downloader, &stride) orelse return null;
    var len: usize = 0;
    const data: [*]u8 = @ptrCast(c.g_bytes_unref_to_data(bytes, &len) orelse return null);
    const w = c.gdk_texture_get_width(texture);
    const h = c.gdk_texture_get_height(texture);
    Document.tintPremultiplied(data[0..len], @intCast(w), @intCast(h), stride, .{ 0, 1, 2 }, ink);
    const tinted = c.g_bytes_new_take(data, len);
    defer c.g_bytes_unref(tinted);
    return c.gdk_memory_texture_new(w, h, c.GDK_MEMORY_R8G8B8A8_PREMULTIPLIED, tinted, stride);
}

/// The signature a `pickerButtons` button stands for, after closing its popover
pub fn pickedPath(btn: *c.GtkButton) ?[:0]const u8 {
    const ptr: [*:0]const u8 = @ptrCast(c.g_object_get_data(ui.cast(*c.GObject, btn), PATH_KEY) orelse return null);
    if (c.gtk_widget_get_ancestor(ui.cast(*c.GtkWidget, btn), c.gtk_popover_get_type())) |popover| {
        c.gtk_popover_popdown(ui.cast(*c.GtkPopover, popover));
    }
    return std.mem.span(ptr);
}

/// In the ink chosen in the settings
pub fn thumbnail(path: [:0]const u8, w: c_int, h: c_int) *c.GtkWidget {
    const pic = if (settings.current.signature_ink) |ink| if (inkedTexture(path, ink)) |t| blk: {
        defer c.g_object_unref(t);
        break :blk c.gtk_picture_new_for_paintable(ui.cast(*c.GdkPaintable, t));
    } else c.gtk_picture_new_for_filename(path.ptr) else c.gtk_picture_new_for_filename(path.ptr);
    c.gtk_picture_set_content_fit(ui.cast(*c.GtkPicture, pic), c.GTK_CONTENT_FIT_CONTAIN);
    c.gtk_picture_set_can_shrink(ui.cast(*c.GtkPicture, pic), 1);
    c.gtk_widget_set_size_request(pic, w, h);
    c.gtk_widget_add_css_class(pic, "tpz-signature");
    // Clamp both ways, or a picture asks for its full size and widens its menu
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
    dialogs.showOpenDialog(ui.cast(*c.GtkWindow, root), dialogs.fileDialog(tr("Import Signature"), .images), Manager, m, onImportChosen);
}

fn onImportChosen(m: *Manager, path: [:0]const u8) void {
    if (!import(path)) return dialogs.showMessage(ui.cast(*c.GtkWidget, m.dialog), tr("Couldn't Import the Picture"), tr("The picture is unreadable or blank."));
    refresh(m);
}

fn onManagerClosed(_: *c.AdwDialog, data: ?*anyopaque) callconv(.c) void {
    const m = ui.cast(*Manager, data.?);
    m.rows.deinit(m.allocator);
    m.allocator.destroy(m);
}
