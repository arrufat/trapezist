//! The primary menu and the context menus. Menu items activate `win.*` actions.

const std = @import("std");
const c = @import("c");
const ui = @import("gtk_util.zig");

const Entry = struct { [*:0]const u8, [*:0]const u8 };

const action_names = [_][*:0]const u8{
    "open",              "save",            "save-as",      "print",
    "search",            "toggle-annotate", "copy",         "highlight-selection",
    "clear-selection",   "edit-annot",      "delete-annot", "open-context-link",
    "copy-context-link", "zoom-in",         "zoom-out",     "fit-width",
    "fit-page",          "zoom-reset",      "dual-page",    "dark-mode",
    "rotate-cw",         "rotate-ccw",      "fullscreen",   "toggle-chrome",
    "shortcuts",         "about",
};

fn appendSection(root: *c.GMenu, entries: []const Entry) void {
    const sec = c.g_menu_new().?;
    defer c.g_object_unref(sec);
    for (entries) |e| c.g_menu_append(sec, e[0], e[1]);
    c.g_menu_append_section(root, null, ui.cast(*c.GMenuModel, sec));
}

/// Adds the `win.*` actions to `window`, each calling `onAction(target, name)`, and returns
/// a main menu button.
pub fn primaryMenuButton(
    window: *c.AdwApplicationWindow,
    comptime T: type,
    target: *T,
    comptime onAction: fn (*T, []const u8) void,
) *c.GtkWidget {
    const Handler = struct {
        fn activate(action: *c.GSimpleAction, _: ?*c.GVariant, data: ?*anyopaque) callconv(.c) void {
            const name = c.g_action_get_name(ui.cast(*c.GAction, action));
            onAction(ui.cast(*T, data.?), std.mem.span(name));
        }
    };
    const map = ui.cast(*c.GActionMap, window);
    for (action_names) |name| {
        const act = c.g_simple_action_new(name, null);
        defer c.g_object_unref(act);
        ui.connect(act, "activate", &Handler.activate, target);
        c.g_action_map_add_action(map, ui.cast(*c.GAction, act));
    }
    return mainMenuButton();
}

/// Another main menu button, e.g. for the sidebar's header bar; its items are the `win.*`
/// actions `primaryMenuButton` added
pub fn mainMenuButton() *c.GtkWidget {
    const root = c.g_menu_new().?;
    defer c.g_object_unref(root);
    appendSection(root, &.{
        .{ "_Open…", "win.open" },
        .{ "_Save", "win.save" },
        .{ "Save _As…", "win.save-as" },
        .{ "_Print…", "win.print" },
    });
    appendSection(root, &.{
        .{ "_Dual-Page View", "win.dual-page" },
        .{ "Dark _Reading Mode", "win.dark-mode" },
        .{ "Rotate _Clockwise", "win.rotate-cw" },
        .{ "Rotate Counter-Clockwise", "win.rotate-ccw" },
        .{ "_Fullscreen", "win.fullscreen" },
        .{ "Toggle _Headerbar", "win.toggle-chrome" },
    });
    appendSection(root, &.{
        .{ "_Keyboard Shortcuts", "win.shortcuts" },
        .{ "_About Trapezist", "win.about" },
    });

    const btn = c.gtk_menu_button_new();
    const mb = ui.cast(*c.GtkMenuButton, btn);
    c.gtk_menu_button_set_icon_name(mb, "open-menu-symbolic");
    c.gtk_menu_button_set_primary(mb, 1);
    c.gtk_menu_button_set_menu_model(mb, ui.cast(*c.GMenuModel, root));
    c.gtk_widget_set_tooltip_text(btn, "Main Menu (F10)");
    return btn;
}

fn unparentIdle(data: ?*anyopaque) callconv(.c) c.gboolean {
    const popover = ui.cast(*c.GtkWidget, data.?);
    if (c.gtk_widget_get_parent(popover) != null) c.gtk_widget_unparent(popover);
    c.g_object_unref(popover);
    return c.G_SOURCE_REMOVE;
}

/// Unparent `popover` once it closes. Deferred, so GTK can still walk the parent chain to
/// activate the `win.*` action of the item that closed it.
pub fn unparentWhenClosed(popover: *c.GtkWidget) void {
    const Handler = struct {
        fn closed(p: *c.GtkPopover, _: ?*anyopaque) callconv(.c) void {
            _ = c.g_idle_add(&unparentIdle, c.g_object_ref(p));
        }
    };
    ui.connect(popover, "closed", &Handler.closed, null);
}

/// Point a popover parented to a widget at (x, y) in that widget.
pub fn pointAt(popover: *c.GtkPopover, x: f64, y: f64) void {
    const rect: c.GdkRectangle = .{ .x = @intFromFloat(x), .y = @intFromFloat(y), .width = 1, .height = 1 };
    c.gtk_popover_set_pointing_to(popover, &rect);
}

fn popupMenuAt(parent: *c.GtkWidget, menu: *c.GMenu, x: f64, y: f64) void {
    defer c.g_object_unref(menu);
    const popover = c.gtk_popover_menu_new_from_model(ui.cast(*c.GMenuModel, menu));
    const pop = ui.cast(*c.GtkPopover, popover);
    c.gtk_widget_set_parent(popover, parent);
    c.gtk_popover_set_has_arrow(pop, 0);
    c.gtk_popover_set_position(pop, c.GTK_POS_BOTTOM);
    c.gtk_widget_set_halign(popover, c.GTK_ALIGN_START);
    pointAt(pop, x, y);
    unparentWhenClosed(popover);
    c.gtk_popover_popup(pop);
}

pub const ContextMenu = struct {
    has_selection: bool,
    has_external_link: bool,
    has_annot: bool,
    annot_is_freetext: bool,
};

/// The page view's right-click menu, at (x, y) on `canvas`.
pub fn showContextMenu(canvas: *c.GtkWidget, x: f64, y: f64, m: ContextMenu) void {
    const root = c.g_menu_new().?;
    if (m.has_selection) appendSection(root, &.{
        .{ "_Copy", "win.copy" },
        .{ "_Highlight Selection", "win.highlight-selection" },
        .{ "Clear Selection", "win.clear-selection" },
    });
    if (m.has_annot) appendAnnotSection(root, m.annot_is_freetext);
    if (m.has_external_link) appendSection(root, &.{
        .{ "Open _Link", "win.open-context-link" },
        .{ "Copy Link _Address", "win.copy-context-link" },
    });
    appendSection(root, &.{
        .{ "Zoom _In", "win.zoom-in" },
        .{ "Zoom _Out", "win.zoom-out" },
        .{ "Fit _Width", "win.fit-width" },
        .{ "Fit _Page", "win.fit-page" },
        .{ "Actual Size (100%)", "win.zoom-reset" },
    });
    appendSection(root, &.{
        .{ "Rotate _Clockwise", "win.rotate-cw" },
        .{ "Rotate Counter-Clockwise", "win.rotate-ccw" },
        .{ "_Dual-Page View", "win.dual-page" },
        .{ "Dark _Reading Mode", "win.dark-mode" },
    });
    appendSection(root, &.{
        .{ "_Find…", "win.search" },
        .{ "_Print…", "win.print" },
    });
    popupMenuAt(canvas, root, x, y);
}

fn appendAnnotSection(root: *c.GMenu, is_freetext: bool) void {
    const edit: Entry = .{ "_Edit Text…", "win.edit-annot" };
    const delete: Entry = .{ "_Delete Annotation", "win.delete-annot" };
    appendSection(root, if (is_freetext) &.{ edit, delete } else &.{delete});
}

/// The menu for an annotation row in the sidebar, at (x, y) in `list`, attached to `anchor`.
pub fn showAnnotListContextMenu(list: *c.GtkWidget, anchor: *c.GtkWidget, x: f64, y: f64, is_freetext: bool) void {
    const root = c.g_menu_new().?;
    appendAnnotSection(root, is_freetext);
    const src: c.graphene_point_t = .{ .x = @floatCast(x), .y = @floatCast(y) };
    var dst = src;
    _ = c.gtk_widget_compute_point(list, anchor, &src, &dst);
    popupMenuAt(anchor, root, dst.x, dst.y);
}
