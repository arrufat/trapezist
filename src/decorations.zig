//! Who draws the window frame. On GNOME, libadwaita does (client-side, with the window
//! buttons in the header bar), and on Windows too; elsewhere the window manager does,
//! and header bars are plain toolbars. A switch in the Preferences sets it either way.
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

/// Without a preference: everywhere but GNOME and Windows
pub fn serverSideByDefault() bool {
    if (builtin.os.tag == .windows) return false;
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
}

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
