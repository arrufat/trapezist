const std = @import("std");
const builtin = @import("builtin");
const c = @import("c");
const i18n = @import("i18n.zig");
const tr = i18n.tr;
const draw = @import("draw.zig");
const PageCache = @import("core").cache.PageCache;
const CacheKey = @import("core").cache.CacheKey;
const Document = @import("core").Document;
const mupdf = @import("core").mupdf;

/// Main-thread idle work budget; yield to the UI once `over()` is true.
pub const Slice = struct {
    io: std.Io,
    deadline: std.Io.Timestamp,

    /// 8 ms budget for interactive idle work (e.g. search).
    pub fn short(io: std.Io) Slice {
        return .{ .io = io, .deadline = std.Io.Clock.awake.now(io).addDuration(.fromMilliseconds(8)) };
    }

    /// 30 ms budget for background-progress idle work (e.g. export).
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

pub fn isA(obj: anytype, gtype: c.GType) bool {
    return c.g_type_check_instance_is_a(cast(*c.GTypeInstance, obj), gtype) != 0;
}

pub fn isTextInput(widget: *c.GtkWidget) bool {
    return isA(widget, c.gtk_editable_get_type()) or isA(widget, c.gtk_text_view_get_type());
}

/// Whether Ctrl, Alt or Super is held, so the key isn't a plain one
pub fn hasCommandModifier(state: c.GdkModifierType) bool {
    return (state & (c.GDK_CONTROL_MASK | c.GDK_ALT_MASK | c.GDK_SUPER_MASK)) != 0;
}

/// Whether `ctrl`'s current event is a bare modifier key press (Shift, AltGr, Ctrl, …)
pub fn isModifierKey(ctrl: *c.GtkEventControllerKey) bool {
    const ev = c.gtk_event_controller_get_current_event(cast(*c.GtkEventController, ctrl)) orelse return false;
    return c.gdk_key_event_is_modifier(ev) != 0;
}

/// The ASCII character `keyval` types, the keypad's included
pub fn asciiChar(keyval: c.guint) ?u8 {
    const ch = c.gdk_keyval_to_unicode(keyval);
    return if (ch > 0 and ch < 0x80) @intCast(ch) else null;
}

/// Copy `text` into `buf` with a NUL terminator; returns null if it does not fit.
pub fn copyZ(buf: []u8, text: []const u8) ?[:0]const u8 {
    if (text.len >= buf.len) return null;
    @memcpy(buf[0..text.len], text);
    buf[text.len] = 0;
    return buf[0..text.len :0];
}

/// Copy `text` into `buf` with a NUL terminator, truncating on a UTF-8 boundary to fit (`buf.len > 0`).
pub const copyZTrunc = @import("core").Document.copyZ;

/// Free an owned list of owned paths.
pub fn freePaths(allocator: std.mem.Allocator, list: []const [:0]u8) void {
    for (list) |p| allocator.free(p);
    allocator.free(list);
}

/// Remove the main loop source `id` if set, and zero it.
pub fn removeSource(id: *c.guint) void {
    if (id.* != 0) _ = c.g_source_remove(id.*);
    id.* = 0;
}

/// Window holding `widget`, if any.
pub fn rootWindow(widget: anytype) ?*c.GtkWindow {
    return cast(*c.GtkWindow, c.gtk_widget_get_root(cast(*c.GtkWidget, widget)) orelse return null);
}

/// First widget of type `gtype` at or under `widget`.
pub fn findDescendant(comptime T: type, widget: *c.GtkWidget, gtype: c.GType) ?*T {
    if (isA(widget, gtype)) return cast(*T, widget);
    var child = c.gtk_widget_get_first_child(widget);
    while (child) |ch| : (child = c.gtk_widget_get_next_sibling(ch)) {
        if (findDescendant(T, ch, gtype)) |found| return found;
    }
    return null;
}

/// The same margin on all four sides
pub fn setMargins(widget: anytype, px: c_int) void {
    const w = cast(*c.GtkWidget, widget);
    c.gtk_widget_set_margin_top(w, px);
    c.gtk_widget_set_margin_bottom(w, px);
    c.gtk_widget_set_margin_start(w, px);
    c.gtk_widget_set_margin_end(w, px);
}

/// Close the popover holding `widget`, if any
pub fn popdownAncestor(widget: anytype) void {
    const popover = c.gtk_widget_get_ancestor(cast(*c.GtkWidget, widget), c.gtk_popover_get_type()) orelse return;
    c.gtk_popover_popdown(cast(*c.GtkPopover, popover));
}

/// Play an animation from `from` to `to`, held in `slot` until `stopAnimation` with the same `data`
pub fn playAnimation(
    slot: *?*c.AdwAnimation,
    widget: *c.GtkWidget,
    from: f64,
    to: f64,
    ms: c_uint,
    easing: c.AdwEasing,
    on_value: *const fn (f64, ?*anyopaque) callconv(.c) void,
    on_done: *const fn (*c.AdwAnimation, ?*anyopaque) callconv(.c) void,
    data: *anyopaque,
) void {
    const target = c.adw_callback_animation_target_new(on_value, data, null);
    const animation = c.adw_timed_animation_new(widget, from, to, ms, target).?;
    c.adw_timed_animation_set_easing(cast(*c.AdwTimedAnimation, animation), easing);
    connect(animation, "done", on_done, data);
    // Held first: with animations off it's done before `play` returns
    slot.* = animation;
    c.adw_animation_play(animation);
}

/// Stop without calling back
pub fn stopAnimation(animation: *?*c.AdwAnimation, data: *anyopaque) void {
    const a = animation.* orelse return;
    animation.* = null;
    _ = c.g_signal_handlers_disconnect_matched(a, c.G_SIGNAL_MATCH_DATA, 0, 0, null, null, data);
    c.adw_animation_reset(a);
    c.g_object_unref(a);
}

pub fn clearBox(box: *c.GtkBox) void {
    while (c.gtk_widget_get_first_child(cast(*c.GtkWidget, box))) |child| c.gtk_box_remove(box, child);
}

/// Borrowed text of a `GtkEditable`.
pub fn textOf(editable: anytype) [:0]const u8 {
    return std.mem.span(c.gtk_editable_get_text(cast(*c.GtkEditable, editable)));
}

/// Active application window, if any.
pub fn activeWindow() ?*c.GtkWindow {
    const app = c.g_application_get_default() orelse return null;
    return c.gtk_application_get_active_window(cast(*c.GtkApplication, app));
}

/// Show a transient toast message in `overlay`.
pub fn toast(overlay: *c.AdwToastOverlay, msg: [*:0]const u8) void {
    c.adw_toast_overlay_add_toast(overlay, c.adw_toast_new(msg));
}

pub const ScrolledOptions = struct {
    hpolicy: c.GtkPolicyType = c.GTK_POLICY_NEVER,
    vpolicy: c.GtkPolicyType = c.GTK_POLICY_AUTOMATIC,
    propagate_natural_width: bool = false,
    propagate_natural_height: bool = false,
    max_content_height: ?c_int = null,
    hexpand: bool = false,
    vexpand: bool = false,
};

/// Wrap `child` in a configured `GtkScrolledWindow`.
pub fn scrolledFor(child: *c.GtkWidget, opts: ScrolledOptions) *c.GtkScrolledWindow {
    const sw = cast(*c.GtkScrolledWindow, c.gtk_scrolled_window_new());
    c.gtk_scrolled_window_set_policy(sw, opts.hpolicy, opts.vpolicy);
    if (opts.propagate_natural_width) c.gtk_scrolled_window_set_propagate_natural_width(sw, 1);
    if (opts.propagate_natural_height) c.gtk_scrolled_window_set_propagate_natural_height(sw, 1);
    if (opts.max_content_height) |h| c.gtk_scrolled_window_set_max_content_height(sw, h);
    const w = cast(*c.GtkWidget, sw);
    if (opts.hexpand) c.gtk_widget_set_hexpand(w, 1);
    if (opts.vexpand) c.gtk_widget_set_vexpand(w, 1);
    c.gtk_scrolled_window_set_child(sw, child);
    return sw;
}

/// Append a selectable `.property` `AdwActionRow` displaying `value` under `title`.
pub fn propertyRow(group: *c.AdwPreferencesGroup, title: [*:0]const u8, value: []const u8) *c.AdwActionRow {
    const row = cast(*c.AdwActionRow, c.adw_action_row_new());
    const pref = cast(*c.AdwPreferencesRow, row);
    c.adw_preferences_row_set_title(pref, title);
    // Free text, not Pango markup
    c.adw_preferences_row_set_use_markup(pref, 0);
    var value_buf: [1024]u8 = undefined;
    c.adw_action_row_set_subtitle(row, copyZTrunc(&value_buf, value).ptr);
    c.adw_action_row_set_subtitle_selectable(row, 1);
    const widget = cast(*c.GtkWidget, row);
    c.gtk_widget_add_css_class(widget, "property");
    c.adw_preferences_group_add(group, widget);
    return row;
}

/// Download `source` into packed `width * 4` RGBA rows in `dst`.
pub fn downloadRgba(source: *c.GdkTexture, premultiplied: bool, dst: [*]u8) void {
    const downloader = c.gdk_texture_downloader_new(source).?;
    defer c.gdk_texture_downloader_free(downloader);
    c.gdk_texture_downloader_set_format(downloader, if (premultiplied) c.GDK_MEMORY_R8G8B8A8_PREMULTIPLIED else c.GDK_MEMORY_R8G8B8A8);
    c.gdk_texture_downloader_download_into(downloader, dst, @as(usize, @intCast(c.gdk_texture_get_width(source))) * 4);
}

/// Download `source` as packed RGBA, apply `transform(pixels, width, height, stride, ctx)`, and wrap as a GdkTexture.
pub fn transformTexture(
    source: *c.GdkTexture,
    premultiplied: bool,
    ctx: anytype,
    comptime transform: fn ([]u8, usize, usize, usize, @TypeOf(ctx)) void,
) ?*c.GdkTexture {
    const w_i = c.gdk_texture_get_width(source);
    const h_i = c.gdk_texture_get_height(source);
    if (w_i <= 0 or h_i <= 0) return null;
    const width: usize = @intCast(w_i);
    const height: usize = @intCast(h_i);
    const stride = width * 4;
    const len = stride * height;
    const buf: [*]u8 = @ptrCast(c.g_malloc(len) orelse return null);
    downloadRgba(source, premultiplied, buf);
    transform(buf[0..len], width, height, stride, ctx);
    return draw.textureFromRgba(buf, len, w_i, h_i, @intCast(stride), premultiplied, &c.g_free);
}

pub const paths = struct {
    fn join(buf: []u8, base: [*:0]const u8, sub: []const u8) ?[:0]const u8 {
        return std.fmt.bufPrintSentinel(buf, "{s}/{s}", .{ std.mem.span(base), sub }, 0) catch null;
    }

    pub fn covers(buf: []u8) ?[:0]const u8 {
        return join(buf, c.g_get_user_cache_dir(), "trapezist/covers");
    }

    pub fn images(buf: []u8) ?[:0]const u8 {
        return join(buf, c.g_get_user_cache_dir(), "trapezist/images");
    }

    pub fn tessdata(buf: []u8) ?[:0]const u8 {
        return join(buf, c.g_get_user_cache_dir(), "trapezist/tessdata");
    }

    pub fn collectionCache(buf: []u8) ?[:0]const u8 {
        return join(buf, c.g_get_user_cache_dir(), "trapezist/collection.ini");
    }

    pub fn trustedLists(buf: []u8) ?[:0]const u8 {
        return join(buf, c.g_get_user_cache_dir(), "trapezist/trusted-lists");
    }

    pub fn recentsFile(buf: []u8) ?[:0]const u8 {
        return join(buf, c.g_get_user_state_dir(), "trapezist/recents.ini");
    }

    pub fn signatures(buf: []u8) ?[:0]const u8 {
        return join(buf, c.g_get_user_data_dir(), "trapezist/signatures");
    }

    pub fn configDir(buf: []u8) ?[:0]const u8 {
        return join(buf, c.g_get_user_config_dir(), "trapezist");
    }

    pub fn fontsDir(buf: []u8) ?[:0]const u8 {
        return join(buf, c.g_get_user_runtime_dir(), "trapezist-fonts");
    }
};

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

/// Accessible label for a custom-drawn widget (`label` translated).
pub fn setAccessibleLabel(widget: *c.GtkWidget, label: [*:0]const u8) void {
    c.gtk_accessible_update_property(cast(*c.GtkAccessible, widget), c.GTK_ACCESSIBLE_PROPERTY_LABEL, label, @as(c_int, -1));
}

/// Center of `child` in `widget`'s coordinates, or null if not computable.
pub fn centerIn(child: *c.GtkWidget, widget: *c.GtkWidget) ?[2]f64 {
    var box: c.graphene_rect_t = undefined;
    if (c.gtk_widget_compute_bounds(child, widget, &box) == 0) return null;
    return .{ box.origin.x + box.size.width / 2.0, box.origin.y + box.size.height / 2.0 };
}

/// Attach a key controller to `widget` (`capture` selects `GTK_PHASE_CAPTURE`).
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

/// AdwPreferencesPage's inner scrolled window otherwise requests no natural height.
pub fn fitPage(page: *c.AdwPreferencesPage) void {
    if (c.gtk_widget_get_first_child(cast(*c.GtkWidget, page))) |child| {
        if (isA(child, c.gtk_scrolled_window_get_type()))
            c.gtk_scrolled_window_set_propagate_natural_height(cast(*c.GtkScrolledWindow, child), 1);
    }
}

/// Uses AdwDialog instead of AdwPreferencesDialog, which measures height at the wrong width.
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

/// Header bar with Cancel and a suggested action button.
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

/// Reveal `path` in its containing folder.
pub fn showInFolder(window: ?*c.GtkWindow, path: [*:0]const u8) void {
    const file = c.g_file_new_for_path(path);
    defer c.g_object_unref(file);
    const launcher = c.gtk_file_launcher_new(file);
    defer c.g_object_unref(launcher);
    c.gtk_file_launcher_open_containing_folder(launcher, window, null, null, null);
}

/// Launch `path` with its default application.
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

/// Printed page label, or 1-based page number formatted into `buf`.
pub fn pageLabel(doc: ?*Document, index: usize, buf: []u8) [:0]const u8 {
    if (doc) |d| if (d.pageLabel(index)) |l| return l;
    return std.fmt.bufPrintSentinel(buf, "{d}", .{index + 1}, 0) catch "";
}

/// Atomically write `bytes` to `path`; logs and returns false on failure.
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

/// Read `path` up to `limit`, caller-owned; logs and returns null on failure.
pub fn readFile(allocator: std.mem.Allocator, io: std.Io, path: []const u8, limit: std.Io.Limit) ?[]u8 {
    return std.Io.Dir.cwd().readFileAlloc(io, path, allocator, limit) catch |err| {
        std.log.warn("Couldn't read {s}: {s}", .{ path, @errorName(err) });
        return null;
    };
}

pub fn exists(io: std.Io, path: []const u8) bool {
    std.Io.Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}

/// File size in bytes, or null if unreadable.
pub fn fileSize(io: std.Io, path: []const u8) ?u64 {
    return (fileStamp(io, path) orelse return null).size;
}

/// File mtime in Unix seconds, or null if unreadable.
pub fn fileModified(io: std.Io, path: []const u8) ?i64 {
    return (fileStamp(io, path) orelse return null).modified;
}

/// App-wide background group; canceled and joined on exit via `waitBackground`.
var background: std.Io.Group = .init;

/// Spawn `function(args...)` in the app-wide background group.
pub fn spawn(io: std.Io, function: anytype, args: std.meta.ArgsTuple(@TypeOf(function))) std.Io.ConcurrentError!void {
    return background.concurrent(io, function, args);
}

/// Cancel and join all tasks spawned via `spawn` on shutdown.
pub fn waitBackground(io: std.Io) void {
    background.cancel(io);
}

/// Run `work(ctx)` concurrently then `then(ctx)` on the main thread (synchronously if concurrency is unavailable).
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

const private_dir: std.Io.File.Permissions = if (@hasDecl(std.Io.File.Permissions, "fromMode")) .fromMode(0o700) else .default_dir;

/// Create `path` and parents with mode `0700` where supported.
pub fn makeDir(io: std.Io, path: []const u8) bool {
    _ = std.Io.Dir.cwd().createDirPathStatus(io, path, private_dir) catch return false;
    return true;
}

/// Create the parent directory of `path` with mode `0700` where supported.
pub fn makeParentDir(io: std.Io, path: []const u8) bool {
    return makeDir(io, std.Io.Dir.path.dirname(path) orelse return false);
}

/// Load `kf` from `path` up to `limit`; returns false if missing or invalid.
pub fn loadKeyFile(io: std.Io, kf: *c.GKeyFile, path: []const u8, limit: std.Io.Limit) bool {
    const data = std.Io.Dir.cwd().readFileAlloc(io, path, std.heap.c_allocator, limit) catch return false;
    defer std.heap.c_allocator.free(data);
    return c.g_key_file_load_from_data(kf, data.ptr, data.len, c.G_KEY_FILE_NONE, null) != 0;
}

/// Atomically save `kf` to `path`, creating parent directories as needed.
pub fn saveKeyFile(io: std.Io, kf: *c.GKeyFile, path: []const u8) bool {
    if (!makeParentDir(io, path)) return false;
    var len: usize = 0;
    const data = c.g_key_file_to_data(kf, &len, null) orelse return false;
    defer c.g_free(data);
    return writeFile(io, path, data[0..len]);
}

/// Owned NUL-terminated string from `kf`, or null if missing or empty.
pub fn keyFileString(allocator: std.mem.Allocator, kf: *c.GKeyFile, group: [*:0]const u8, key: [*:0]const u8) ?[:0]u8 {
    const v = c.g_key_file_get_string(kf, group, key, null) orelse return null;
    defer c.g_free(v);
    const text = std.mem.span(v);
    if (text.len == 0) return null;
    return allocator.dupeSentinel(u8, text, 0) catch null;
}

pub const FileStamp = struct {
    /// Unix seconds.
    modified: i64,
    size: u64,

    pub const none: FileStamp = .{ .modified = 0, .size = 0 };
};

/// File mtime and byte size in a single stat call.
pub fn fileStamp(io: std.Io, path: []const u8) ?FileStamp {
    const stat = std.Io.Dir.cwd().statFile(io, path, .{}) catch return null;
    return .{ .modified = stat.mtime.toSeconds(), .size = stat.size };
}

/// NUL-terminated basename slice inside `path`.
pub fn basename(path: [:0]const u8) [:0]const u8 {
    const name = std.Io.Dir.path.basename(path);
    return path[path.len - name.len ..];
}

/// Abbreviate `dir` with a leading `~` when it equals or sits under `home`, or null if it
/// isn't under `home` or does not fit in `buf`.
pub fn abbreviateHome(buf: []u8, dir: []const u8, home: ?[]const u8) ?[:0]const u8 {
    const raw = home orelse return null;
    const h = std.mem.trimEnd(u8, raw, "/\\");
    if (h.len == 0 or !std.mem.startsWith(u8, dir, h)) return null;
    const rest = dir[h.len..];
    if (rest.len == 0) return copyZ(buf, "~");
    if (!std.Io.Dir.path.isSep(rest[0])) return null;
    return std.fmt.bufPrintSentinel(buf, "~{s}", .{rest}, 0) catch null;
}

/// Opaque `GdkRGBA` from RGB floats.
pub fn rgba(rgb: [3]f32) c.GdkRGBA {
    return .{ .red = rgb[0], .green = rgb[1], .blue = rgb[2], .alpha = 1.0 };
}

/// Current Libadwaita accent color.
pub fn accentColor() c.GdkRGBA {
    const accent = c.adw_style_manager_get_accent_color_rgba(c.adw_style_manager_get_default());
    defer c.gdk_rgba_free(accent);
    return accent.*;
}

/// Format Unix `seconds` as a localized date and time in local time.
pub fn formatDate(seconds: i64, out: []u8) ?[:0]const u8 {
    // Translators: a date and time as g_date_time_format() takes it, here "20 May 2025, 13:02"
    return formatDateAs(seconds, tr("%-e %B %Y, %H:%M"), out);
}

var trim_source: c.guint = 0;

/// Schedule a coalesced low-priority `malloc_trim(0)` on glibc Linux.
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

/// Display a search match snippet on `label`, trimming leading context and bolding the match.
pub fn setMatchSnippet(label: *c.GtkLabel, line: [:0]const u8, match_start: usize, match_len: usize) void {
    if (match_start + match_len > line.len) {
        c.gtk_label_set_text(label, "");
        c.gtk_label_set_attributes(label, null);
        return;
    }
    var from = match_start -| 24;
    if (from > 0) {
        if (std.mem.findScalarPos(u8, line[0..match_start], from, ' ')) |sp| from = sp + 1;
        while (from < match_start and (line[from] & 0xC0) == 0x80) from += 1;
    }
    c.gtk_label_set_text(label, line[from..].ptr);
    const attrs = c.pango_attr_list_new();
    defer c.pango_attr_list_unref(attrs);
    const bold = c.pango_attr_weight_new(c.PANGO_WEIGHT_BOLD);
    bold.*.start_index = @intCast(match_start - from);
    bold.*.end_index = @intCast(match_start - from + match_len);
    c.pango_attr_list_insert(attrs, bold);
    c.gtk_label_set_attributes(label, attrs);
}

pub fn clearStrings(model: *c.GtkStringList) void {
    const n = c.g_list_model_get_n_items(cast(*c.GListModel, model));
    if (n > 0) c.gtk_string_list_splice(model, 0, n, null);
}

/// Insert `n` empty placeholder rows into a `GtkStringList` at `pos` in bounded chunks.
pub fn spliceStrings(model: *c.GtkStringList, pos: usize, n: usize) void {
    var left = n;
    var at = pos;
    while (left > 0) {
        const k = @min(left, 64);
        var chunk: [65]?[*:0]const u8 = @splat(null);
        for (chunk[0..k]) |*e| e.* = "";
        c.gtk_string_list_splice(model, @intCast(at), 0, @ptrCast(&chunk));
        at += k;
        left -= k;
    }
}

/// Format Unix `seconds` in local time using a `g_date_time_format` specifier.
pub fn formatDateAs(seconds: i64, format: [*:0]const u8, out: []u8) ?[:0]const u8 {
    const local = c.g_date_time_new_from_unix_local(seconds) orelse return null;
    defer c.g_date_time_unref(local);
    const text = c.g_date_time_format(local, format) orelse return null;
    defer c.g_free(text);
    return copyZ(out, std.mem.span(text));
}
