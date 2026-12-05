//! Who draws the window frame. On GNOME, libadwaita does (client-side, with the window
//! buttons in the header bar); elsewhere the window manager does, Windows included, and
//! header bars are plain toolbars. A switch in the Preferences sets it either way.
//!
//! AdwWindow refuses gtk_window_set_titlebar(), so GTK keeps believing it decorates the
//! window. Instead, as Ghostty does, the window is undecorated for GTK, which drops its
//! frame and shadow, and its surface then asks for the window manager's frame:
//! _MOTIF_WM_HINTS on X11, org_kde_kwin_server_decoration on Wayland. Compositors without
//! that protocol leave the window bare.

const std = @import("std");
const builtin = @import("builtin");
const c = @import("c");
const ui = @import("ui.zig");
const settings = @import("settings.zig");

/// True when the window manager, not the app, should draw the frame
pub fn serverSide() bool {
    return settings.current.server_decorations orelse serverSideByDefault();
}

/// Without a preference: everywhere but GNOME
pub fn serverSideByDefault() bool {
    return !isGnome(c.g_getenv("XDG_CURRENT_DESKTOP"));
}

/// GNOME and its variants: "GNOME", "ubuntu:GNOME", "GNOME-Classic:GNOME", "GNOME-Flashback"
fn isGnome(desktops: ?[*:0]const u8) bool {
    const value = std.mem.span(desktops orelse return false);
    var it = std.mem.tokenizeScalar(u8, value, ':');
    while (it.next()) |name| {
        if (std.mem.startsWith(u8, name, "GNOME")) return true;
    }
    return false;
}

/// Decorate `win` as the preference says, now and whenever it gets a surface
pub fn setup(win: *c.GtkWindow) void {
    ui.connect(win, "realize", &onRealize, null);
    apply(win);
    if (builtin.os.tag == .windows and !title_bars_follow_style) {
        title_bars_follow_style = true;
        ui.connect(c.adw_style_manager_get_default(), "notify::dark", &onDarkChanged, null);
    }
}

/// Apply a changed preference to every open window
pub fn applyAll() void {
    const list = c.gtk_window_list_toplevels();
    defer c.g_list_free(list);
    var node: ?*c.GList = list;
    while (node) |n| : (node = n.next) {
        const win = ui.cast(*c.GtkWindow, n.data);
        if (isA(win, c.adw_window_get_type()) or
            isA(win, c.adw_application_window_get_type()))
        {
            apply(win);
        }
    }
}

fn apply(win: *c.GtkWindow) void {
    const ssd = serverSide();
    c.gtk_window_set_decorated(win, @intFromBool(!ssd));
    // The window manager's frame is square, and has its own border
    const widget = ui.cast(*c.GtkWidget, win);
    if (ssd) c.gtk_widget_add_css_class(widget, "tpz-ssd") else c.gtk_widget_remove_css_class(widget, "tpz-ssd");
    setTitleButtons(widget, !ssd);
    requestFrame(win);
}

/// GTK tells the surface it is undecorated on realize, and on set_decorated; ask again
fn requestFrame(win: *c.GtkWindow) void {
    if (!serverSide()) return;
    const surface = c.gtk_native_get_surface(ui.cast(*c.GtkNative, win)) orelse return;
    if (!isA(surface, c.gdk_toplevel_get_type())) return;
    c.gdk_toplevel_set_decorated(ui.cast(*c.GdkToplevel, surface), 1);
}

fn onRealize(win: *c.GtkWindow, _: ?*anyopaque) callconv(.c) void {
    requestFrame(win);
    matchTitleBar(win);
}

/// Whether the style manager tells every window when the app turns dark or light
var title_bars_follow_style = false;

/// Windows draws the title bar of its frame light unless asked, though the app is dark
fn matchTitleBar(win: *c.GtkWindow) void {
    if (builtin.os.tag != .windows) return;
    const surface = c.gtk_native_get_surface(ui.cast(*c.GtkNative, win)) orelse return;
    const hwnd = gdk_win32_surface_get_handle(surface) orelse return;
    const dark: c_int = c.adw_style_manager_get_dark(c.adw_style_manager_get_default());
    _ = DwmSetWindowAttribute(hwnd, DWMWA_USE_IMMERSIVE_DARK_MODE, &dark, @sizeOf(c_int));
}

fn onDarkChanged(_: *c.AdwStyleManager, _: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
    const list = c.gtk_window_list_toplevels();
    defer c.g_list_free(list);
    var node: ?*c.GList = list;
    while (node) |n| : (node = n.next) matchTitleBar(ui.cast(*c.GtkWindow, n.data));
}

/// Windows 10 20H1 and later
const DWMWA_USE_IMMERSIVE_DARK_MODE: u32 = 20;
extern "dwmapi" fn DwmSetWindowAttribute(hwnd: *anyopaque, attribute: u32, value: *const anyopaque, size: u32) callconv(.winapi) i32;
extern fn gdk_win32_surface_get_handle(surface: *c.GdkSurface) callconv(.c) ?*anyopaque;

/// Show or hide the window buttons of every header bar in the window, the sidebar's too
fn setTitleButtons(widget: *c.GtkWidget, show: bool) void {
    // A dialog's close button closes the dialog, not the window
    if (isA(widget, c.adw_dialog_get_type())) return;
    if (isA(widget, c.adw_header_bar_get_type())) {
        const bar = ui.cast(*c.AdwHeaderBar, widget);
        c.adw_header_bar_set_show_start_title_buttons(bar, @intFromBool(show));
        c.adw_header_bar_set_show_end_title_buttons(bar, @intFromBool(show));
    }
    var child = c.gtk_widget_get_first_child(widget);
    while (child) |ch| : (child = c.gtk_widget_get_next_sibling(ch)) setTitleButtons(ch, show);
}

fn isA(obj: anytype, gtype: c.GType) bool {
    return c.g_type_check_instance_is_a(ui.cast(*c.GTypeInstance, obj), gtype) != 0;
}
