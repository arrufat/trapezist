const std = @import("std");
const builtin = @import("builtin");
const c = @import("c");
const i18n = @import("i18n.zig");
const tr = i18n.tr;
const draw = @import("draw.zig");
const PageCache = @import("core").cache.PageCache;
const CacheKey = @import("core").cache.CacheKey;
const Document = @import("core").Document;

/// A turn of main-thread work in an idle callback, which yields to the UI once `over`
pub const Slice = struct {
    io: std.Io,
    deadline: std.Io.Timestamp,

    /// For work the UI waits on as it's typed, as a search
    pub fn short(io: std.Io) Slice {
        return .{ .io = io, .deadline = std.Io.Clock.awake.now(io).addDuration(.fromMilliseconds(8)) };
    }

    /// For work behind a progress banner, as an export
    pub fn long(io: std.Io) Slice {
        return .{ .io = io, .deadline = std.Io.Clock.awake.now(io).addDuration(.fromMilliseconds(30)) };
    }

    pub fn over(self: Slice) bool {
        return std.Io.Clock.awake.now(self.io).compare(.gte, self.deadline);
    }
};

pub fn cast(comptime T: type, ptr: anytype) T {
    return @ptrCast(@alignCast(ptr));
}

pub fn connect(obj: anytype, signal: [*:0]const u8, cb: anytype, data: ?*anyopaque) void {
    _ = c.g_signal_connect_data(
        @ptrCast(@alignCast(obj)),
        signal,
        @ptrCast(@alignCast(cb)),
        data,
        null,
        0,
    );
}

/// `button` 0 means any
pub fn onClick(widget: anytype, button: c.guint, on_pressed: anytype, data: ?*anyopaque) *c.GtkGesture {
    const gesture: *c.GtkGesture = c.gtk_gesture_click_new().?;
    c.gtk_gesture_single_set_button(cast(*c.GtkGestureSingle, gesture), button);
    connect(gesture, "pressed", on_pressed, data);
    c.gtk_widget_add_controller(cast(*c.GtkWidget, widget), cast(*c.GtkEventController, gesture));
    return gesture;
}

/// Null callbacks are skipped
pub fn onDrag(widget: anytype, button: c.guint, on_begin: anytype, on_update: anytype, on_end: anytype, data: ?*anyopaque) *c.GtkGesture {
    const gesture: *c.GtkGesture = c.gtk_gesture_drag_new().?;
    c.gtk_gesture_single_set_button(cast(*c.GtkGestureSingle, gesture), button);
    if (@TypeOf(on_begin) != @TypeOf(null)) connect(gesture, "drag-begin", on_begin, data);
    if (@TypeOf(on_update) != @TypeOf(null)) connect(gesture, "drag-update", on_update, data);
    if (@TypeOf(on_end) != @TypeOf(null)) connect(gesture, "drag-end", on_end, data);
    c.gtk_widget_add_controller(cast(*c.GtkWidget, widget), cast(*c.GtkEventController, gesture));
    return gesture;
}

/// A context menu's ways in: a right click (unless the widget's own click gesture handles
/// it), a long press on a touchscreen, and the Menu key or Shift+F10 while the widget has
/// focus, shown where `keyboardPoint` says, if anywhere. Coordinates are the widget's.
pub fn onContextMenu(
    widget: *c.GtkWidget,
    comptime T: type,
    data: *T,
    comptime opts: struct {
        show: fn (*T, f64, f64) void,
        keyboardPoint: ?fn (*T) ?[2]f64 = null,
        right_click: bool = true,
    },
) void {
    const S = struct {
        fn onRightClick(gesture: *c.GtkGestureClick, _: c_int, x: f64, y: f64, userdata: ?*anyopaque) callconv(.c) void {
            _ = c.gtk_gesture_set_state(cast(*c.GtkGesture, gesture), c.GTK_EVENT_SEQUENCE_CLAIMED);
            opts.show(cast(*T, userdata.?), x, y);
        }
        fn onLongPress(gesture: *c.GtkGestureLongPress, x: f64, y: f64, userdata: ?*anyopaque) callconv(.c) void {
            _ = c.gtk_gesture_set_state(cast(*c.GtkGesture, gesture), c.GTK_EVENT_SEQUENCE_CLAIMED);
            opts.show(cast(*T, userdata.?), x, y);
        }
        fn onKey(_: ?*c.GtkWidget, _: ?*c.GVariant, userdata: ?*anyopaque) callconv(.c) c.gboolean {
            const self = cast(*T, userdata.?);
            const at = opts.keyboardPoint.?(self) orelse return 0;
            opts.show(self, at[0], at[1]);
            return 1;
        }
    };
    if (opts.right_click) _ = onClick(widget, c.GDK_BUTTON_SECONDARY, &S.onRightClick, data);

    const press: *c.GtkGesture = c.gtk_gesture_long_press_new().?;
    c.gtk_gesture_single_set_touch_only(cast(*c.GtkGestureSingle, press), 1);
    connect(press, "pressed", &S.onLongPress, data);
    c.gtk_widget_add_controller(widget, cast(*c.GtkEventController, press));

    if (opts.keyboardPoint == null) return;
    const shortcuts = c.gtk_shortcut_controller_new().?;
    const trigger = c.gtk_shortcut_trigger_parse_string("Menu|<Shift>F10");
    const action = c.gtk_callback_action_new(&S.onKey, data, null);
    c.gtk_shortcut_controller_add_shortcut(cast(*c.GtkShortcutController, shortcuts), c.gtk_shortcut_new(trigger, action));
    c.gtk_widget_add_controller(widget, shortcuts);
}

/// What a screen reader calls a widget that draws its own content; `label` is translated
pub fn setAccessibleLabel(widget: *c.GtkWidget, label: [*:0]const u8) void {
    c.gtk_accessible_update_property(cast(*c.GtkAccessible, widget), c.GTK_ACCESSIBLE_PROPERTY_LABEL, label, @as(c_int, -1));
}

/// The middle of `child`, in `widget`'s coordinates
pub fn centerIn(child: *c.GtkWidget, widget: *c.GtkWidget) ?[2]f64 {
    var box: c.graphene_rect_t = undefined;
    if (c.gtk_widget_compute_bounds(child, widget, &box) == 0) return null;
    return .{ box.origin.x + box.size.width / 2.0, box.origin.y + box.size.height / 2.0 };
}

/// With `capture`, runs before the children
pub fn onKey(widget: anytype, capture: bool, on_pressed: anytype, data: ?*anyopaque) void {
    const keys: *c.GtkEventController = c.gtk_event_controller_key_new().?;
    if (capture) c.gtk_event_controller_set_propagation_phase(keys, c.GTK_PHASE_CAPTURE);
    connect(keys, "key-pressed", on_pressed, data);
    c.gtk_widget_add_controller(cast(*c.GtkWidget, widget), keys);
}

pub const TextureCache = PageCache(draw.Texture, draw.unref);

/// Falls back to the nearest cached size until rendered; `scaled` when the texture is
/// drawn at a size other than rendered
pub fn drawCached(snapshot: draw.Snapshot, cache: *TextureCache, key: CacheKey, x: f32, y: f32, w: f32, h: f32, scaled: bool) void {
    if (cache.get(key)) |tex| {
        draw.texture(snapshot, tex, x, y, w, h, scaled);
    } else if (cache.getBestFallback(key)) |fb| {
        draw.texture(snapshot, fb.handle, x, y, w, h, true);
    }
}

pub fn setActionEnabled(map: *c.GActionMap, name: [*:0]const u8, enabled: bool) void {
    const act = c.g_action_map_lookup_action(map, name) orelse return;
    c.g_simple_action_set_enabled(cast(*c.GSimpleAction, act), @intFromBool(enabled));
}

fn rotateCursorTexture(
    _: ?*c.GdkCursor,
    cursor_size: c_int,
    scale: f64,
    width: ?*c_int,
    height: ?*c_int,
    hotspot_x: ?*c_int,
    hotspot_y: ?*c_int,
    _: ?*anyopaque,
) callconv(.c) ?*c.GdkTexture {
    // Drawn at 24px, like Adwaita's cursors; pick the copy for the device scale
    const px = @as(f64, @floatFromInt(cursor_size)) * scale;
    const res = if (px > 54.0)
        "/io/arrufat/trapezist/cursors/rotate-72.png"
    else if (px > 30.0)
        "/io/arrufat/trapezist/cursors/rotate-48.png"
    else
        "/io/arrufat/trapezist/cursors/rotate-24.png";
    width.?.* = cursor_size;
    height.?.* = cursor_size;
    hotspot_x.?.* = @divTrunc(cursor_size, 2);
    hotspot_y.?.* = @divTrunc(cursor_size, 2);
    return c.gdk_texture_new_from_resource(res);
}

var rotate_cursor: ?*c.GdkCursor = null;

/// CSS or cursor-theme name, "tpz-rotate" for ours, or null for the default
pub fn setCursor(widget: *c.GtkWidget, name: ?[*:0]const u8) void {
    const n = name orelse return c.gtk_widget_set_cursor(widget, null);
    if (std.mem.orderZ(u8, n, "tpz-rotate") == .eq) {
        if (rotate_cursor == null) {
            const fallback = c.gdk_cursor_new_from_name("grab", null);
            defer c.g_object_unref(fallback);
            rotate_cursor = c.gdk_cursor_new_from_callback(&rotateCursorTexture, null, null, fallback);
        }
        c.gtk_widget_set_cursor(widget, rotate_cursor);
    } else {
        c.gtk_widget_set_cursor_from_name(widget, n);
    }
}

/// Asks for the height of the page's rows: otherwise its scrolled window
/// requests no height
pub fn fitPage(page: *c.AdwPreferencesPage) void {
    if (c.gtk_widget_get_first_child(cast(*c.GtkWidget, page))) |child| {
        if (c.g_type_check_instance_is_a(@ptrCast(child), c.gtk_scrolled_window_get_type()) != 0)
            c.gtk_scrolled_window_set_propagate_natural_height(cast(*c.GtkScrolledWindow, child), 1);
    }
}

/// As tall as the page's rows, scrolling past the window's height. Not an
/// AdwPreferencesDialog, which measures the page's height at the wrong width
pub fn pageDialog(title: [*:0]const u8, bars: []const *c.GtkWidget, page: *c.AdwPreferencesPage, width: c_int) *c.AdwDialog {
    fitPage(page);
    const toolbar = cast(*c.AdwToolbarView, c.adw_toolbar_view_new());
    for (bars) |bar| c.adw_toolbar_view_add_top_bar(toolbar, bar);
    c.adw_toolbar_view_set_content(toolbar, cast(*c.GtkWidget, page));
    c.gtk_widget_set_size_request(cast(*c.GtkWidget, toolbar), width, -1);
    const dialog = cast(*c.AdwDialog, c.adw_dialog_new());
    c.adw_dialog_set_title(dialog, title);
    c.adw_dialog_set_child(dialog, cast(*c.GtkWidget, toolbar));
    c.adw_dialog_set_follows_content_size(dialog, 1);
    return dialog;
}

/// Cancel and a suggested `action` button
pub const ActionHeader = struct { header: *c.GtkWidget, cancel: *c.GtkWidget, action: *c.GtkWidget };

pub fn actionHeader(action: [*:0]const u8) ActionHeader {
    const header = c.adw_header_bar_new();
    const hb = cast(*c.AdwHeaderBar, header);
    c.adw_header_bar_set_show_start_title_buttons(hb, 0);
    c.adw_header_bar_set_show_end_title_buttons(hb, 0);
    const cancel = c.gtk_button_new_with_mnemonic(tr("_Cancel"));
    c.adw_header_bar_pack_start(hb, cancel);
    const button = c.gtk_button_new_with_mnemonic(action);
    c.gtk_widget_add_css_class(button, "suggested-action");
    c.adw_header_bar_pack_end(hb, button);
    return .{ .header = header, .cancel = cancel, .action = button };
}

pub fn launchUri(window: ?*c.GtkWindow, uri: [*:0]const u8) void {
    const launcher = c.gtk_uri_launcher_new(uri);
    defer c.g_object_unref(launcher);
    c.gtk_uri_launcher_launch(launcher, window, null, null, null);
}

/// Show the file at `path` in its folder, in the file manager
pub fn showInFolder(window: ?*c.GtkWindow, path: [*:0]const u8) void {
    const file = c.g_file_new_for_path(path);
    defer c.g_object_unref(file);
    const launcher = c.gtk_file_launcher_new(file);
    defer c.g_object_unref(launcher);
    c.gtk_file_launcher_open_containing_folder(launcher, window, null, null, null);
}

/// Open the file or folder at `path` with its default app
pub fn launchFile(window: ?*c.GtkWindow, path: [*:0]const u8) void {
    const file = c.g_file_new_for_path(path);
    defer c.g_object_unref(file);
    const launcher = c.gtk_file_launcher_new(file);
    defer c.g_object_unref(launcher);
    c.gtk_file_launcher_launch(launcher, window, null, null, null);
}

pub fn setClipboardText(widget: *c.GtkWidget, text: [*:0]const u8) void {
    c.gdk_clipboard_set_text(c.gtk_widget_get_clipboard(widget), text);
}

pub fn iconButton(icon: [*:0]const u8, tip: [*:0]const u8, classes: []const [*:0]const u8) *c.GtkWidget {
    const btn = c.gtk_button_new_from_icon_name(icon);
    c.gtk_widget_set_tooltip_text(btn, tip);
    for (classes) |class| c.gtk_widget_add_css_class(btn, class);
    return btn;
}

pub fn iconToggle(icon: [*:0]const u8, tip: [*:0]const u8) *c.GtkWidget {
    const btn = c.gtk_toggle_button_new();
    c.gtk_button_set_icon_name(cast(*c.GtkButton, btn), icon);
    c.gtk_widget_set_tooltip_text(btn, tip);
    return btn;
}

/// At least a pixel wide and tall
pub fn pointAt(popover: *c.GtkPopover, x: f32, y: f32, w: f32, h: f32) void {
    const rect: c.GdkRectangle = .{
        .x = @intFromFloat(x),
        .y = @intFromFloat(y),
        .width = @max(1, @as(c_int, @intFromFloat(w))),
        .height = @max(1, @as(c_int, @intFromFloat(h))),
    };
    c.gtk_popover_set_pointing_to(popover, &rect);
}

/// Can't unparent from within the widget's own signal handler
pub fn unparentLater(widget: anytype) void {
    _ = c.g_idle_add(&unparentIdle, c.g_object_ref(widget));
}

/// For use within the object's own signal handler
pub fn unrefLater(object: anytype) void {
    _ = c.g_idle_add_once(&unrefIdle, object);
}

fn unrefIdle(data: ?*anyopaque) callconv(.c) void {
    c.g_object_unref(data);
}

fn unparentIdle(data: ?*anyopaque) callconv(.c) c.gboolean {
    const w = cast(*c.GtkWidget, data.?);
    defer c.g_object_unref(w);
    if (c.gtk_widget_get_parent(w) != null) c.gtk_widget_unparent(w);
    return c.G_SOURCE_REMOVE;
}

/// Printed label, else the page number
pub fn pageLabel(doc: ?*Document, index: usize, buf: []u8) [:0]const u8 {
    if (doc) |d| if (d.pageLabel(index)) |l| return l;
    return std.fmt.bufPrintSentinel(buf, "{d}", .{index + 1}, 0) catch "";
}

/// Write `bytes` to `path`, replacing it atomically; false, logged, if it couldn't be
pub fn writeFile(io: std.Io, path: []const u8, bytes: []const u8) bool {
    writeAtomic(io, path, bytes) catch |err| {
        std.log.warn("Couldn't write {s}: {s}", .{ path, @errorName(err) });
        return false;
    };
    return true;
}

fn writeAtomic(io: std.Io, path: []const u8, bytes: []const u8) !void {
    var atomic = try std.Io.Dir.cwd().createFileAtomic(io, path, .{ .replace = true });
    defer atomic.deinit(io);
    try atomic.file.writeStreamingAll(io, bytes);
    try atomic.replace(io);
}

/// All of `path`, owned; null, logged, if it couldn't be read
pub fn readFile(allocator: std.mem.Allocator, io: std.Io, path: []const u8, limit: std.Io.Limit) ?[]u8 {
    return std.Io.Dir.cwd().readFileAlloc(io, path, allocator, limit) catch |err| {
        std.log.warn("Couldn't read {s}: {s}", .{ path, @errorName(err) });
        return null;
    };
}

/// Whether there is a file or folder at `path`
pub fn exists(io: std.Io, path: []const u8) bool {
    std.Io.Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}

/// Bytes
pub fn fileSize(io: std.Io, path: []const u8) ?u64 {
    return (fileStamp(io, path) orelse return null).size;
}

/// Unix time of the file's last change
pub fn fileModified(io: std.Io, path: []const u8) ?i64 {
    return (fileStamp(io, path) orelse return null).modified;
}

/// Fire-and-forget background tasks; canceled and joined on app exit
var background: std.Io.Group = .init;

/// Run `function(args...)` concurrently in the app's background group
pub fn spawn(io: std.Io, function: anytype, args: std.meta.ArgsTuple(@TypeOf(function))) std.Io.ConcurrentError!void {
    return background.concurrent(io, function, args);
}

/// Cancel and wait for any background tasks still running on app exit
pub fn waitBackground(io: std.Io) void {
    background.cancel(io);
}

/// `work(ctx)` concurrently, then `then(ctx)` on the main thread; both at once if
/// concurrency is unavailable. `ctx` must live until `then` runs
pub fn inBackground(io: std.Io, comptime T: type, ctx: *T, comptime work: fn (*T) void, comptime then: fn (*T) void) void {
    const S = struct {
        fn run(t: *T) void {
            work(t);
            _ = c.g_idle_add(&done, t);
        }
        fn done(data: ?*anyopaque) callconv(.c) c.gboolean {
            then(cast(*T, data.?));
            return 0;
        }
    };
    spawn(io, S.run, .{ctx}) catch {
        work(ctx);
        then(ctx);
    };
}

/// For the user alone where modes exist
const private_dir: std.Io.File.Permissions = if (@hasDecl(std.Io.File.Permissions, "fromMode")) .fromMode(0o700) else .default_dir;

/// The folder at `path`, made with its parents if missing, for the user alone; false if
/// it can't be
pub fn makeDir(io: std.Io, path: []const u8) bool {
    _ = std.Io.Dir.cwd().createDirPathStatus(io, path, private_dir) catch return false;
    return true;
}

/// The folder `path` goes in, made if missing, for the user alone; false if it can't be
pub fn makeParentDir(io: std.Io, path: []const u8) bool {
    return makeDir(io, std.Io.Dir.path.dirname(path) orelse return false);
}

/// Load `kf` from `path`; false if it is missing or unreadable
pub fn loadKeyFile(io: std.Io, kf: *c.GKeyFile, path: []const u8, limit: std.Io.Limit) bool {
    const data = std.Io.Dir.cwd().readFileAlloc(io, path, std.heap.c_allocator, limit) catch return false;
    defer std.heap.c_allocator.free(data);
    return c.g_key_file_load_from_data(kf, data.ptr, data.len, c.G_KEY_FILE_NONE, null) != 0;
}

/// Save `kf` to `path`, its folder made if missing; false, logged, if it couldn't be
pub fn saveKeyFile(io: std.Io, kf: *c.GKeyFile, path: []const u8) bool {
    if (!makeParentDir(io, path)) return false;
    var len: usize = 0;
    const data = c.g_key_file_to_data(kf, &len, null) orelse return false;
    defer c.g_free(data);
    return writeFile(io, path, data[0..len]);
}

/// A key file's string, owned; null if missing or empty
pub fn keyFileString(allocator: std.mem.Allocator, kf: *c.GKeyFile, group: [*:0]const u8, key: [*:0]const u8) ?[:0]u8 {
    const v = c.g_key_file_get_string(kf, group, key, null) orelse return null;
    defer c.g_free(v);
    const text = std.mem.span(v);
    if (text.len == 0) return null;
    return allocator.dupeSentinel(u8, text, 0) catch null;
}

pub const FileStamp = struct {
    /// Unix seconds
    modified: i64,
    size: u64,

    pub const none: FileStamp = .{ .modified = 0, .size = 0 };
};

/// The file's last change and size, in one query
pub fn fileStamp(io: std.Io, path: []const u8) ?FileStamp {
    const stat = std.Io.Dir.cwd().statFile(io, path, .{}) catch return null;
    return .{ .modified = stat.mtime.toSeconds(), .size = stat.size };
}

/// NUL-terminated within `path`, which is
pub fn basename(path: [:0]const u8) [:0]const u8 {
    const name = std.Io.Dir.path.basename(path);
    return path[path.len - name.len ..];
}

/// Opaque
pub fn rgba(rgb: [3]f32) c.GdkRGBA {
    return .{ .red = rgb[0], .green = rgb[1], .blue = rgb[2], .alpha = 1.0 };
}

/// The style's accent colour
pub fn accentColor() c.GdkRGBA {
    const accent = c.adw_style_manager_get_accent_color_rgba(c.adw_style_manager_get_default());
    defer c.gdk_rgba_free(accent);
    return accent.*;
}

/// Unix `seconds` in the local time zone, as a date and time
pub fn formatDate(seconds: i64, out: []u8) ?[:0]const u8 {
    // Translators: a date and time as g_date_time_format() takes it, here "20 May 2025, 13:02"
    return formatDateAs(seconds, tr("%-e %B %Y, %H:%M"), out);
}

var trim_source: c.guint = 0;

/// Have glibc give freed heap back to the OS, as after closing a document or a scan: once
/// idle, however many ask before then
pub fn trimHeap() void {
    if (comptime !(builtin.os.tag == .linux and builtin.abi.isGnu())) return;
    if (trim_source == 0) trim_source = c.g_idle_add_full(c.G_PRIORITY_LOW, &onTrimIdle, null, null);
}

fn onTrimIdle(_: ?*anyopaque) callconv(.c) c.gboolean {
    trim_source = 0;
    const Glibc = struct {
        extern "c" fn malloc_trim(pad: usize) c_int;
    };
    _ = Glibc.malloc_trim(0);
    return c.G_SOURCE_REMOVE;
}

/// Unix `seconds` in the local time zone, written as g_date_time_format()'s `format` says
pub fn formatDateAs(seconds: i64, format: [*:0]const u8, out: []u8) ?[:0]const u8 {
    const local = c.g_date_time_new_from_unix_local(seconds) orelse return null;
    defer c.g_date_time_unref(local);
    const text = c.g_date_time_format(local, format) orelse return null;
    defer c.g_free(text);
    return std.fmt.bufPrintSentinel(out, "{s}", .{std.mem.span(text)}, 0) catch null;
}
