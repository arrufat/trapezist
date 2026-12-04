//! The main and document menus, and the context menus. Menu items activate `win.*` actions.
//! As in GNOME Papers and Nautilus, the main menu (in the sidebar) holds what concerns the
//! app, and the document menu (on the page's header bar) what concerns the open document.

const std = @import("std");
const c = @import("c");
const ui = @import("ui.zig");
const Document = @import("Document.zig");

pub const Entry = struct { [*:0]const u8, [*:0]const u8 };

const action_names = [_][*:0]const u8{
    "open",          "save",             "save-as",           "print",
    "search",        "toggle-annotate",  "copy",              "highlight-selection",
    "edit-annot",    "delete-annot",     "open-context-link", "copy-context-link",
    "zoom-in",       "zoom-out",         "fit-width",         "fit-page",
    "zoom-reset",    "rotate-cw",        "rotate-ccw",        "fullscreen",
    "toggle-chrome", "shortcuts",        "about",             "properties",
    "history-back",  "history-forward",  "copy-image",        "save-image",
    "preferences",   "redact-selection", "copy-annot",        "cut-annot",
    "paste",         "organize-at",      "page-rotate-cw",    "page-rotate-ccw",
    "page-delete",   "page-extract",     "page-insert-file",  "undo",
    "redo",          "change-image",      "add-note",
};

/// Actions that show a check mark: their state is set with `setToggle`
const toggle_names = [_][*:0]const u8{ "continuous", "dual-page", "odd-left", "rtl", "dark-mode", "organize-pages" };

/// Show `on` in the check mark of toggle action `name`, and enable it or not
pub fn setToggle(window: *c.AdwApplicationWindow, name: [*:0]const u8, on: bool, enabled: bool) void {
    const act = c.g_action_map_lookup_action(ui.cast(*c.GActionMap, window), name) orelse return;
    const simple = ui.cast(*c.GSimpleAction, act);
    c.g_simple_action_set_state(simple, c.g_variant_new_boolean(@intFromBool(on)));
    c.g_simple_action_set_enabled(simple, @intFromBool(enabled));
}

/// The shortcut menus show beside each action, as GNOME apps do: display only, as the
/// keymap handles the keys. One per action, the desktop one rather than a vim alias.
const accels = [_]struct { []const u8, [*:0]const u8 }{
    .{ "win.open", "<Control>o" },
    .{ "win.save", "<Control>s" },
    .{ "win.save-as", "<Control><Shift>s" },
    .{ "win.organize-pages", "<Control><Shift>o" },
    .{ "win.print", "<Control>p" },
    .{ "win.search", "<Control>f" },
    .{ "win.copy", "<Control>c" },
    .{ "win.delete-annot", "Delete" },
    .{ "win.zoom-in", "<Control>plus" },
    .{ "win.zoom-out", "<Control>minus" },
    .{ "win.fit-width", "w" },
    .{ "win.fit-page", "a" },
    .{ "win.zoom-reset", "<Control>0" },
    .{ "win.continuous", "c" },
    .{ "win.dual-page", "<Control>d" },
    .{ "win.dark-mode", "i" },
    .{ "win.rotate-cw", "r" },
    .{ "win.rotate-ccw", "<Shift>r" },
    .{ "win.fullscreen", "F11" },
    .{ "win.toggle-chrome", "<Control>h" },
    .{ "win.properties", "<Alt>Return" },
    .{ "win.history-back", "<Alt>Left" },
    .{ "win.history-forward", "<Alt>Right" },
    .{ "win.shortcuts", "<Control>question" },
    .{ "win.preferences", "<Control>comma" },
};

fn accelFor(action: [*:0]const u8) ?[*:0]const u8 {
    const name = std.mem.span(action);
    for (accels) |a| if (std.mem.eql(u8, a[0], name)) return a[1];
    return null;
}

pub fn appendSection(root: *c.GMenu, entries: []const Entry) void {
    const sec = c.g_menu_new().?;
    defer c.g_object_unref(sec);
    for (entries) |e| {
        const item = c.g_menu_item_new(e[0], e[1]);
        defer c.g_object_unref(item);
        if (accelFor(e[1])) |accel| c.g_menu_item_set_attribute_value(item, "accel", c.g_variant_new_string(accel));
        c.g_menu_append_item(sec, item);
    }
    c.g_menu_append_section(root, null, ui.cast(*c.GMenuModel, sec));
}

/// Adds the `win.*` actions to `window`, each calling `onAction(target, name)`, and returns
/// the main menu button, for the sidebar's header bar.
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
    for (toggle_names) |name| {
        const act = c.g_simple_action_new_stateful(name, null, c.g_variant_new_boolean(0));
        defer c.g_object_unref(act);
        ui.connect(act, "activate", &Handler.activate, target);
        c.g_action_map_add_action(map, ui.cast(*c.GAction, act));
    }

    const root = c.g_menu_new().?;
    defer c.g_object_unref(root);
    appendSection(root, &.{
        .{ "_Open…", "win.open" },
    });
    appendSection(root, &.{
        .{ "_Preferences", "win.preferences" },
        .{ "_Keyboard Shortcuts", "win.shortcuts" },
        .{ "_About Trapezist", "win.about" },
    });
    const btn = menuButton(root, "open-menu-symbolic", "Main Menu (F10)");
    c.gtk_menu_button_set_primary(ui.cast(*c.GtkMenuButton, btn), 1);
    return btn;
}

/// The document menu button, for the page's header bar; its items are `win.*` actions
/// `primaryMenuButton` added
pub fn documentMenuButton(book_font: *c.GtkWidget) *c.GtkWidget {
    const root = c.g_menu_new().?;
    defer c.g_object_unref(root);
    appendSection(root, &.{
        .{ "_Save", "win.save" },
        .{ "Save _As…", "win.save-as" },
        .{ "_Print…", "win.print" },
    });
    // Organize Pages for PDFs, or the text size and typeface for books: never both
    const slot = c.g_menu_new().?;
    defer c.g_object_unref(slot);
    appendOrganize(slot);
    c.g_menu_append_section(root, null, ui.cast(*c.GMenuModel, slot));
    appendSection(root, &.{
        .{ "Zoom _In", "win.zoom-in" },
        .{ "Zoom _Out", "win.zoom-out" },
        .{ "Fit _Width", "win.fit-width" },
        .{ "Fit _Page", "win.fit-page" },
        .{ "_Actual Size", "win.zoom-reset" },
    });
    appendSection(root, &.{
        .{ "_Continuous", "win.continuous" },
        .{ "_Dual", "win.dual-page" },
        .{ "_Odd Pages Left", "win.odd-left" },
        .{ "Right to _Left Document", "win.rtl" },
    });
    appendSection(root, &.{
        .{ "Dark _Reading Mode", "win.dark-mode" },
        .{ "Rotate _Clockwise", "win.rotate-cw" },
        .{ "Rotate Counter-Clockwise", "win.rotate-ccw" },
    });
    appendSection(root, &.{
        .{ "Toggle _Headerbar", "win.toggle-chrome" },
        .{ "_Fullscreen", "win.fullscreen" },
    });
    appendSection(root, &.{
        .{ "P_roperties", "win.properties" },
    });
    const btn = menuButton(root, "view-more-symbolic", "Document Menu");
    const obj = ui.cast(*c.GObject, btn);
    c.g_object_set_data_full(obj, SLOT_KEY, c.g_object_ref(slot), &c.g_object_unref);
    // Kept while it is out of the menu
    c.g_object_set_data_full(obj, BOOK_FONT_KEY, c.g_object_ref_sink(book_font), &c.g_object_unref);
    return btn;
}

/// What a document menu button keeps: the section that has Organize Pages or the book
/// text controls, the controls, and whether they are shown
const SLOT_KEY = "tpz-slot";
const BOOK_FONT_KEY = "tpz-book-font";
const BOOK_FONT_SHOWN_KEY = "tpz-book-font-shown";
const BOOK_FONT_ID = "book-font";

fn appendOrganize(section: *c.GMenu) void {
    const action = "win.organize-pages";
    const item = c.g_menu_item_new("Or_ganize Pages", action).?;
    defer c.g_object_unref(item);
    if (accelFor(action)) |accel| c.g_menu_item_set_attribute_value(item, "accel", c.g_variant_new_string(accel));
    c.g_menu_append_item(section, item);
}

/// Show, in document menu `button`, the book text controls it was made with in place of
/// Organize Pages, or the other way round: books (EPUB, MOBI, FB2…) are laid out from
/// their text, PDFs have pages to organize
pub fn showBookFont(button: *c.GtkWidget, show: bool) void {
    const obj = ui.cast(*c.GObject, button);
    const shown = c.g_object_get_data(obj, BOOK_FONT_SHOWN_KEY) != null;
    if (show == shown) return;
    c.g_object_set_data(obj, BOOK_FONT_SHOWN_KEY, if (show) @ptrCast(button) else null);
    const slot = ui.cast(*c.GMenu, c.g_object_get_data(obj, SLOT_KEY).?);
    c.g_menu_remove_all(slot);
    if (!show) return appendOrganize(slot);

    const item = c.g_menu_item_new(null, null).?;
    defer c.g_object_unref(item);
    c.g_menu_item_set_attribute_value(item, "custom", c.g_variant_new_string(BOOK_FONT_ID));
    c.g_menu_append_item(slot, item);
    const popover = ui.cast(*c.GtkPopoverMenu, c.gtk_menu_button_get_popover(ui.cast(*c.GtkMenuButton, button)));
    const controls = ui.cast(*c.GtkWidget, c.g_object_get_data(obj, BOOK_FONT_KEY).?);
    if (c.gtk_popover_menu_add_child(popover, controls, BOOK_FONT_ID) == 0) std.log.err("book font controls not added", .{});
}

fn menuButton(menu: *c.GMenu, icon: [*:0]const u8, tooltip: [*:0]const u8) *c.GtkWidget {
    const btn = c.gtk_menu_button_new();
    const mb = ui.cast(*c.GtkMenuButton, btn);
    c.gtk_menu_button_set_icon_name(mb, icon);
    c.gtk_menu_button_set_menu_model(mb, ui.cast(*c.GMenuModel, menu));
    c.gtk_widget_set_tooltip_text(btn, tooltip);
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

/// Pop `menu` up at (x, y) in `parent`, whose ancestors' action groups its items use
pub fn popupMenuAt(parent: *c.GtkWidget, menu: *c.GMenu, x: f64, y: f64) *c.GtkPopoverMenu {
    defer c.g_object_unref(menu);
    const popover = c.gtk_popover_menu_new_from_model(ui.cast(*c.GMenuModel, menu));
    const pop = ui.cast(*c.GtkPopover, popover);
    c.gtk_widget_set_parent(popover, parent);
    c.gtk_popover_set_has_arrow(pop, 0);
    c.gtk_popover_set_position(pop, c.GTK_POS_BOTTOM);
    c.gtk_widget_set_halign(popover, c.GTK_ALIGN_START);
    pointAt(pop, x, y);
    unparentWhenClosed(popover);
    // A menu shows the separators between its sections from an idle: popping up
    // after it, the popover is sized with them, as a parent that doesn't present
    // its popovers (AdwToolbarView) never sizes it again
    _ = c.g_idle_add(&popupIdle, c.g_object_ref(popover));
    return ui.cast(*c.GtkPopoverMenu, popover);
}

fn popupIdle(data: ?*anyopaque) callconv(.c) c.gboolean {
    const pop = ui.cast(*c.GtkPopover, data.?);
    defer c.g_object_unref(pop);
    if (c.gtk_widget_get_parent(ui.cast(*c.GtkWidget, pop)) != null) c.gtk_popover_popup(pop);
    return 0;
}

pub const ContextMenu = struct {
    has_selection: bool,
    /// Ways to mark the selected text, for a PDF
    markup_picker: ?*c.GtkWidget = null,
    has_external_link: bool,
    has_annot: bool,
    annot_is_freetext: bool,
    /// The annotation is a picture, whose image can be changed
    annot_is_image: bool = false,
    /// The annotation is a note, whose text can be written
    annot_is_note: bool = false,
    /// A note can be put where the menu was opened
    can_add_note: bool = false,
    has_image: bool,
    /// An annotation is on the clipboard
    can_paste: bool,
    can_go_back: bool,
    can_go_forward: bool,
};

/// The page view's right-click menu, at (x, y) on `canvas`: what can be done with what
/// is under the pointer, then going back and forth. The view and document options are
/// in the document menu.
pub fn showContextMenu(window: *c.AdwApplicationWindow, canvas: *c.GtkWidget, x: f64, y: f64, m: ContextMenu) void {
    const root = c.g_menu_new().?;
    if (m.has_selection) {
        appendSection(root, &.{.{ "_Copy", "win.copy" }});
        if (m.markup_picker != null) {
            appendCustomSection(root, MARKUP_ID);
            appendSection(root, &.{.{ "_Redact Selection", "win.redact-selection" }});
        }
    }
    if (m.has_image) appendSection(root, &.{
        .{ "Copy _Image", "win.copy-image" },
        .{ "_Save Image As…", "win.save-image" },
    });
    if (m.has_annot) appendAnnotSection(root, m.annot_is_freetext, m.annot_is_image, m.annot_is_note);
    const paste: Entry = .{ "_Paste", "win.paste" };
    const add_note: Entry = .{ "Add _Note", "win.add-note" };
    if (m.can_paste and m.can_add_note) {
        appendSection(root, &.{ paste, add_note });
    } else if (m.can_paste) {
        appendSection(root, &.{paste});
    } else if (m.can_add_note) {
        appendSection(root, &.{add_note});
    }
    if (m.has_external_link) appendSection(root, &.{
        .{ "Open _Link", "win.open-context-link" },
        .{ "Copy Link _Address", "win.copy-context-link" },
    });
    setEnabled(window, "history-back", m.can_go_back);
    setEnabled(window, "history-forward", m.can_go_forward);
    appendSection(root, &.{
        .{ "_Back", "win.history-back" },
        .{ "_Forward", "win.history-forward" },
    });
    const menu = popupMenuAt(canvas, root, x, y);
    if (m.markup_picker) |picker| {
        if (c.gtk_popover_menu_add_child(menu, picker, MARKUP_ID) == 0) {
            // Not taken: it was never shown, so drop it
            c.g_object_unref(c.g_object_ref_sink(picker));
        }
    }
}

const MARKUP_ID = "markup";

/// A section holding only the custom child `id`, added with gtk_popover_menu_add_child
fn appendCustomSection(root: *c.GMenu, id: [*:0]const u8) void {
    const section = c.g_menu_new().?;
    defer c.g_object_unref(section);
    const item = c.g_menu_item_new(null, null).?;
    defer c.g_object_unref(item);
    c.g_menu_item_set_attribute_value(item, "custom", c.g_variant_new_string(id));
    c.g_menu_append_item(section, item);
    c.g_menu_append_section(root, null, ui.cast(*c.GMenuModel, section));
}

/// The menu for a thumbnail in the sidebar, at (x, y) in `canvas`: changes to that page,
/// which `can_delete` unless it is the only one, then the grid for more
pub fn showThumbContextMenu(window: *c.AdwApplicationWindow, canvas: *c.GtkWidget, x: f64, y: f64, can_delete: bool) void {
    const root = c.g_menu_new().?;
    // The turns as a row of icon buttons, as Nautilus has for cut, copy and paste; their
    // labels become the tooltips
    const turns = c.g_menu_new().?;
    defer c.g_object_unref(turns);
    for ([_][3][*:0]const u8{
        .{ "Rotate Counter-Clockwise", "win.page-rotate-ccw", "object-rotate-left-symbolic" },
        .{ "Rotate Clockwise", "win.page-rotate-cw", "object-rotate-right-symbolic" },
    }) |t| {
        const item = c.g_menu_item_new(t[0], t[1]);
        defer c.g_object_unref(item);
        c.g_menu_item_set_attribute_value(item, "verb-icon", c.g_variant_new_string(t[2]));
        c.g_menu_append_item(turns, item);
    }
    const section = c.g_menu_item_new_section(null, ui.cast(*c.GMenuModel, turns));
    defer c.g_object_unref(section);
    c.g_menu_item_set_attribute_value(section, "display-hint", c.g_variant_new_string("horizontal-buttons"));
    c.g_menu_append_item(root, section);
    setEnabled(window, "page-delete", can_delete);
    appendSection(root, &.{.{ "_Delete Page", "win.page-delete" }});
    appendSection(root, &.{
        .{ "_Extract Page…", "win.page-extract" },
        .{ "_Insert Pages From File…", "win.page-insert-file" },
    });
    appendSection(root, &.{.{ "Or_ganize Pages…", "win.organize-at" }});
    _ = popupMenuAt(canvas, root, x, y);
}

fn setEnabled(window: *c.AdwApplicationWindow, name: [*:0]const u8, enabled: bool) void {
    ui.setActionEnabled(ui.cast(*c.GActionMap, window), name, enabled);
}

fn appendAnnotSection(root: *c.GMenu, is_freetext: bool, is_image: bool, is_note: bool) void {
    appendSection(root, &.{
        .{ "Cu_t", "win.cut-annot" },
        .{ "_Copy", "win.copy-annot" },
    });
    const edit: Entry = .{ "_Edit Text…", "win.edit-annot" };
    const change: Entry = .{ "Change _Image…", "win.change-image" };
    const note: Entry = .{ "_Edit Note…", "win.edit-annot" };
    const delete: Entry = .{ "_Delete Annotation", "win.delete-annot" };
    appendSection(root, if (is_freetext) &.{ edit, delete } else if (is_image) &.{ change, delete } else if (is_note) &.{ note, delete } else &.{delete});
}

/// The menu for an annotation row in the sidebar, at (x, y) in `list`, attached to `anchor`.
pub fn showAnnotListContextMenu(list: *c.GtkWidget, anchor: *c.GtkWidget, x: f64, y: f64, annot_type: Document.AnnotType) void {
    const root = c.g_menu_new().?;
    appendAnnotSection(root, annot_type == .free_text, annot_type == .stamp, annot_type == .note);
    const src: c.graphene_point_t = .{ .x = @floatCast(x), .y = @floatCast(y) };
    var dst = src;
    _ = c.gtk_widget_compute_point(list, anchor, &src, &dst);
    _ = popupMenuAt(anchor, root, dst.x, dst.y);
}
