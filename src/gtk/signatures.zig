//! Visual signatures: transparent PNGs in the app's data folder and their manager dialog.

const std = @import("std");
const c = @import("c");
const ui = @import("ui.zig");
const i18n = @import("i18n.zig");
const tr = i18n.tr;
const rows = @import("rows.zig");
const dialogs = @import("dialogs.zig");
const settings = @import("settings.zig");
const Document = @import("core").Document;
const Pad = @import("signatures/Pad.zig");

fn dirPath(io: std.Io, buf: []u8) ?[:0]const u8 {
    const path = ui.paths.signatures(buf) orelse return null;
    if (!ui.makeDir(io, path)) return null;
    return path;
}

/// New timestamped PNG path in the signatures directory (sorts by age).
pub fn newPath(io: std.Io, buf: []u8) ?[:0]const u8 {
    var dir_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir = dirPath(io, &dir_buf) orelse return null;
    return std.fmt.bufPrintSentinel(buf, "{s}/{d}.png", .{ dir, std.Io.Clock.real.now(io).toMicroseconds() }, 0) catch null;
}

/// Saved signature paths in user-configured order (unlisted additions newest first). Free with `freeList`.
pub fn list(allocator: std.mem.Allocator, io: std.Io) [][:0]u8 {
    var dir_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir_path = dirPath(io, &dir_buf) orelse return &.{};
    var dir = std.Io.Dir.openDirAbsolute(io, dir_path, .{ .iterate = true }) catch return &.{};
    defer dir.close(io);
    var paths: std.ArrayList([:0]u8) = .empty;
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (!std.mem.endsWith(u8, entry.name, ".png")) continue;
        const path = std.fmt.allocPrintSentinel(allocator, "{s}/{s}", .{ dir_path, entry.name }, 0) catch continue;
        paths.append(allocator, path) catch allocator.free(path);
    }
    const items = paths.toOwnedSlice(allocator) catch {
        freeList(allocator, paths.items);
        return &.{};
    };
    const text = dir.readFileAlloc(io, "order", allocator, .limited(1 << 20)) catch null;
    defer if (text) |t| allocator.free(t);
    std.mem.sort([:0]u8, items, Order{ .text = text orelse "" }, Order.lessThan);
    return items;
}

fn orderPath(io: std.Io, buf: []u8) ?[:0]const u8 {
    var dir_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir = dirPath(io, &dir_buf) orelse return null;
    return std.fmt.bufPrintSentinel(buf, "{s}/order", .{dir}, 0) catch null;
}

fn setOrder(io: std.Io, paths: []const [:0]const u8) void {
    var order_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const order = orderPath(io, &order_buf) orelse return;
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(std.heap.c_allocator);
    for (paths) |p| {
        text.appendSlice(std.heap.c_allocator, std.Io.Dir.path.basename(p)) catch return;
        text.append(std.heap.c_allocator, '\n') catch return;
    }
    _ = ui.writeFile(io, order, text.items);
}

const Order = struct {
    text: []const u8,

    fn rank(o: Order, path: []const u8) ?usize {
        const name = std.Io.Dir.path.basename(path);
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
    std.mem.sort([:0]u8, &paths, Order{ .text = "" }, Order.lessThan);
    try std.testing.expectEqualStrings("/s/400.png", paths[0]);
    try std.testing.expectEqualStrings("/s/100.png", paths[3]);
}

fn move(allocator: std.mem.Allocator, io: std.Io, from: usize, to: usize) void {
    const paths = list(allocator, io);
    defer freeList(allocator, paths);
    if (from >= paths.len or to >= paths.len or from == to) return;
    const moving = paths[from];
    if (from < to) {
        std.mem.copyForwards([:0]u8, paths[from..to], paths[from + 1 .. to + 1]);
    } else {
        std.mem.copyBackwards([:0]u8, paths[to + 1 .. from + 1], paths[to..from]);
    }
    paths[to] = moving;
    setOrder(io, paths);
}

fn newerFirst(_: void, a: [:0]u8, b: [:0]u8) bool {
    // Names are microsecond digits: longer or lexicographically greater is newer.
    if (a.len != b.len) return a.len > b.len;
    return std.mem.order(u8, a, b) == .gt;
}

/// Free a slice returned by `list`.
pub fn freeList(allocator: std.mem.Allocator, paths: []const [:0]u8) void {
    for (paths) |p| allocator.free(p);
    if (paths.len > 0) allocator.free(paths);
}

/// Import a signature image by keying out light background pixels and cropping to the ink bounds.
fn import(io: std.Io, src: [:0]const u8) bool {
    const file = c.g_file_new_for_path(src.ptr) orelse return false;
    defer c.g_object_unref(file);
    const texture = c.gdk_texture_new_from_file(file, null) orelse return false;
    defer c.g_object_unref(texture);
    const w = c.gdk_texture_get_width(texture);
    const h = c.gdk_texture_get_height(texture);
    if (w <= 0 or h <= 0) return false;

    // Premultiplied native-endian ARGB32 matches GTK's default download format.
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
    // Cairo sub-surfaces cannot be written directly to PNG.
    const out = c.cairo_image_surface_create(c.CAIRO_FORMAT_ARGB32, @intCast(box.w), @intCast(box.h)) orelse return false;
    defer c.cairo_surface_destroy(out);
    const cr = c.cairo_create(out) orelse return false;
    c.cairo_set_source_surface(cr, cut, 0, 0);
    c.cairo_paint(cr);
    c.cairo_destroy(cr);

    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dest = newPath(io, &buf) orelse return false;
    return c.cairo_surface_write_to_png(out, dest.ptr) == c.CAIRO_STATUS_SUCCESS;
}

const Box = struct { x: usize, y: usize, w: usize, h: usize };

/// Fade light pixels of premultiplied BGRA and return the bounding box of remaining ink.
fn keyOutWhite(pixels: []u8, w: usize, h: usize, stride: usize) ?Box {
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
        // Unpremultiplied luminance (BGRA byte order).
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

const Manager = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    dialog: *c.AdwDialog,
    group: *c.AdwPreferencesGroup,
    rows: std.ArrayList(*c.GtkWidget) = .empty,
    reorder: rows.ReorderableList = undefined,
    refresh_id: c.guint = 0,
};

const PATH_KEY = "tpz-signature-path";

fn scheduleRefresh(m: *Manager) void {
    if (m.refresh_id == 0) m.refresh_id = c.g_idle_add_once(&refreshLater, m);
}

fn refreshLater(data: ?*anyopaque) callconv(.c) void {
    const m = ui.cast(*Manager, data.?);
    m.refresh_id = 0;
    refresh(m);
}

fn onMove(data: ?*anyopaque, from: usize, to: usize) void {
    const m = ui.cast(*Manager, data.?);
    move(m.allocator, m.io, from, to);
    scheduleRefresh(m);
}

fn onRemove(data: ?*anyopaque, index: usize) void {
    const m = ui.cast(*Manager, data.?);
    const paths = list(m.allocator, m.io);
    defer freeList(m.allocator, paths);
    if (index < paths.len) std.Io.Dir.deleteFileAbsolute(m.io, paths[index]) catch {};
    scheduleRefresh(m);
}

/// Present the Manage Signatures dialog attached to `parent`.
pub fn showManager(allocator: std.mem.Allocator, io: std.Io, parent: *c.GtkWidget) ?*c.AdwDialog {
    const m = allocator.create(Manager) catch return null;
    const page = ui.cast(*c.AdwPreferencesPage, c.adw_preferences_page_new());
    const group = rows.group(page, tr("Signatures"), null);
    const actions = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 6);
    c.gtk_widget_set_valign(actions, c.GTK_ALIGN_CENTER);
    const draw_btn = ui.iconButton("signature-symbolic", tr("Draw a Signature"), &.{"flat"});
    const import_btn = ui.iconButton("document-open-symbolic", tr("Import a Picture"), &.{"flat"});
    c.gtk_box_append(ui.cast(*c.GtkBox, actions), draw_btn);
    c.gtk_box_append(ui.cast(*c.GtkBox, actions), import_btn);
    c.adw_preferences_group_set_header_suffix(group, actions);

    const dialog = ui.pageDialog(tr("Manage Signatures"), &.{c.adw_header_bar_new()}, page, 440);

    m.* = .{
        .allocator = allocator,
        .io = io,
        .dialog = dialog,
        .group = group,
        .reorder = .{
            .on_move = &onMove,
            .on_remove = &onRemove,
            .userdata = m,
            .remove_icon = "user-trash-symbolic",
            .remove_tip = tr("Delete Signature"),
            .drag = true,
            .show_single_move = false,
        },
    };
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
    const paths = list(m.allocator, m.io);
    defer freeList(m.allocator, paths);
    c.adw_preferences_group_set_description(m.group, if (paths.len == 0) tr("Draw a signature or import a picture of one") else null);
    for (paths, 0..) |path, i| {
        const row = ui.cast(*c.AdwActionRow, c.adw_action_row_new());
        const pic = thumbnail(path, 240, 72);
        c.gtk_widget_set_hexpand(pic, 1);
        c.gtk_widget_set_margin_top(pic, 6);
        c.gtk_widget_set_margin_bottom(pic, 6);
        c.adw_action_row_add_prefix(row, pic);
        // `attachRow` prepends the drag handle before `pic`.
        m.reorder.attachRow(row, i, paths.len);
        const w = ui.cast(*c.GtkWidget, row);
        c.adw_preferences_group_add(m.group, w);
        m.rows.append(m.allocator, w) catch {};
    }
}

const inks = [_]struct { [3]u8, [:0]const u8, [:0]const u8 }{
    .{ .{ 0, 0, 0 }, i18n.mark("Black"), "tpz-ink-black" },
    .{ .{ 0x1a, 0x3c, 0x8c }, i18n.mark("Blue"), "tpz-ink-blue" },
    .{ .{ 0xa5, 0x1d, 0x2d }, i18n.mark("Red"), "tpz-ink-red" },
    .{ .{ 0x1d, 0x5e, 0x36 }, i18n.mark("Dark Green"), "tpz-ink-green" },
};

/// Build ink swatches followed by a button for each saved signature in `paths`; read selection via `pickedPath`.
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
        c.gtk_widget_set_valign(w, c.GTK_ALIGN_CENTER);
        if (i == 0) {
            c.gtk_widget_add_css_class(w, "tpz-ink-drawn");
            c.gtk_button_set_icon_name(ui.cast(*c.GtkButton, btn), "signature-symbolic");
            c.gtk_widget_set_tooltip_text(w, tr("As Drawn"));
        } else {
            const ink = inks[i - 1];
            c.gtk_widget_add_css_class(w, ink[2].ptr);
            c.gtk_widget_set_tooltip_text(w, tr(ink[1].ptr));
            c.g_object_set_data(ui.cast(*c.GObject, btn), INK_KEY, @ptrFromInt(i));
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
    const i = @intFromPtr(c.g_object_get_data(ui.cast(*c.GObject, btn), INK_KEY));
    settings.setSignatureInk(if (i > 0) inks[i - 1][0] else null);
    retint(ui.cast(*c.GtkWidget, data.?));
}

fn retint(thumbs: *c.GtkWidget) void {
    var child = c.gtk_widget_get_first_child(thumbs);
    while (child) |btn| : (child = c.gtk_widget_get_next_sibling(btn)) {
        const ptr: [*:0]const u8 = @ptrCast(c.g_object_get_data(ui.cast(*c.GObject, btn), PATH_KEY) orelse continue);
        c.gtk_button_set_child(ui.cast(*c.GtkButton, btn), thumbnail(std.mem.span(ptr), 180, 56));
    }
}

fn inkedTexture(path: [:0]const u8, ink: [3]u8) ?*c.GdkTexture {
    const texture = c.gdk_texture_new_from_filename(path.ptr, null) orelse return null;
    defer c.g_object_unref(texture);
    return ui.transformTexture(texture, true, ink, struct {
        fn tint(pixels: []u8, w: usize, h: usize, stride: usize, color: [3]u8) void {
            Document.tintPremultiplied(pixels, w, h, stride, color);
        }
    }.tint);
}

/// Path attached to a `pickerButtons` button, after popping down any ancestor popover.
pub fn pickedPath(btn: *c.GtkButton) ?[:0]const u8 {
    const ptr: [*:0]const u8 = @ptrCast(c.g_object_get_data(ui.cast(*c.GObject, btn), PATH_KEY) orelse return null);
    if (c.gtk_widget_get_ancestor(ui.cast(*c.GtkWidget, btn), c.gtk_popover_get_type())) |popover| {
        c.gtk_popover_popdown(ui.cast(*c.GtkPopover, popover));
    }
    return std.mem.span(ptr);
}

/// Signature preview clamped to `w` x `h` on a light paper background, tinted with the configured ink.
pub fn thumbnail(path: [:0]const u8, w: c_int, h: c_int) *c.GtkWidget {
    const inked = if (settings.current.signature_ink) |ink| inkedTexture(path, ink) else null;
    defer if (inked) |t| c.g_object_unref(t);
    const pic = if (inked) |t| c.gtk_picture_new_for_paintable(ui.cast(*c.GdkPaintable, t)) else c.gtk_picture_new_for_filename(path.ptr);
    c.gtk_picture_set_content_fit(ui.cast(*c.GtkPicture, pic), c.GTK_CONTENT_FIT_CONTAIN);
    c.gtk_picture_set_can_shrink(ui.cast(*c.GtkPicture, pic), 1);
    c.gtk_widget_set_size_request(pic, w, h);
    c.gtk_widget_add_css_class(pic, "tpz-signature");
    // Clamp both axes so the picture does not request its natural pixel size and widen menus.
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

fn onDraw(_: *c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    const m = ui.cast(*Manager, data.?);
    Pad.show(m.allocator, m.io, ui.cast(*c.GtkWidget, m.dialog), Manager, m, refresh);
}

fn onImport(_: *c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    const m = ui.cast(*Manager, data.?);
    const root = c.gtk_widget_get_root(ui.cast(*c.GtkWidget, m.dialog)) orelse return;
    dialogs.showOpenDialog(ui.cast(*c.GtkWindow, root), dialogs.fileDialog(tr("Import Signature"), .images), Manager, m, onImportChosen);
}

fn onImportChosen(m: *Manager, path: [:0]const u8) void {
    if (!import(m.io, path)) return dialogs.showMessage(ui.cast(*c.GtkWidget, m.dialog), tr("Couldn't Import the Picture"), tr("The picture is unreadable or blank."));
    refresh(m);
}

fn onManagerClosed(_: *c.AdwDialog, data: ?*anyopaque) callconv(.c) void {
    const m = ui.cast(*Manager, data.?);
    if (m.refresh_id != 0) _ = c.g_source_remove(m.refresh_id);
    m.rows.deinit(m.allocator);
    m.allocator.destroy(m);
}
