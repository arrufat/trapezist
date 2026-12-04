//! The main and document menus, and the context menus. Menu items activate `win.*` actions.
//! As in GNOME Papers and Nautilus, the main menu (in the sidebar) holds what concerns the
//! app, and the document menu (on the page's header bar) what concerns the open document.

const std = @import("std");
const c = @import("c");
const ui = @import("ui.zig");
const Document = @import("Document.zig");
const keymap = @import("keymap.zig");

pub const Entry = struct { [*:0]const u8, [*:0]const u8 };

/// A `win.*` action: what it runs, and whether it shows a check mark, set with `setToggle`
const WinAction = struct { name: [:0]const u8, action: keymap.Action, toggle: bool = false };

const win_actions = [_]WinAction{
    .{ .name = "open", .action = .open_file },
    .{ .name = "save", .action = .save_file },
    .{ .name = "save-as", .action = .save_file_as },
    .{ .name = "compress", .action = .compress_document },
    .{ .name = "flatten", .action = .flatten_document },
    .{ .name = "repair", .action = .repair_document },
    .{ .name = "export", .action = .export_document },
    .{ .name = "protect", .action = .protect_document },
    .{ .name = "remove-password", .action = .unprotect_document },
    .{ .name = "print", .action = .print_document },
    .{ .name = "search", .action = .open_search },
    .{ .name = "toggle-annotate", .action = .toggle_annotate },
    .{ .name = "copy", .action = .copy_selection },
    .{ .name = "highlight-selection", .action = .highlight_selection },
    .{ .name = "redact-selection", .action = .redact_selection },
    .{ .name = "edit-annot", .action = .edit_annot },
    .{ .name = "delete-annot", .action = .delete_annot },
    .{ .name = "copy-annot", .action = .copy_annot },
    .{ .name = "cut-annot", .action = .cut_annot },
    .{ .name = "paste", .action = .paste },
    .{ .name = "change-image", .action = .change_image },
    .{ .name = "add-note", .action = .add_note },
    .{ .name = "manage-signatures", .action = .manage_signatures },
    .{ .name = "reply-annot", .action = .reply_annot },
    .{ .name = "open-context-link", .action = .open_context_link },
    .{ .name = "copy-context-link", .action = .copy_context_link },
    .{ .name = "copy-image", .action = .copy_image },
    .{ .name = "save-image", .action = .save_image },
    .{ .name = "zoom-in", .action = .zoom_in },
    .{ .name = "zoom-out", .action = .zoom_out },
    .{ .name = "fit-width", .action = .zoom_fit_width },
    .{ .name = "fit-page", .action = .zoom_fit_page },
    .{ .name = "zoom-reset", .action = .zoom_reset },
    .{ .name = "rotate-cw", .action = .rotate_cw },
    .{ .name = "rotate-ccw", .action = .rotate_ccw },
    .{ .name = "fullscreen", .action = .toggle_fullscreen },
    .{ .name = "toggle-chrome", .action = .toggle_chrome },
    .{ .name = "history-back", .action = .history_back },
    .{ .name = "history-forward", .action = .history_forward },
    .{ .name = "undo", .action = .undo },
    .{ .name = "redo", .action = .redo },
    .{ .name = "organize-at", .action = .organize_at },
    .{ .name = "page-rotate-cw", .action = .page_rotate_cw },
    .{ .name = "page-rotate-ccw", .action = .page_rotate_ccw },
    .{ .name = "page-delete", .action = .page_delete },
    .{ .name = "page-extract", .action = .page_extract },
    .{ .name = "page-crop", .action = .page_crop },
    .{ .name = "crop-pages", .action = .crop_pages },
    .{ .name = "page-insert-file", .action = .page_insert_file },
    .{ .name = "shortcuts", .action = .show_shortcuts },
    .{ .name = "about", .action = .about },
    .{ .name = "properties", .action = .show_properties },
    .{ .name = "preferences", .action = .show_preferences },
    .{ .name = "continuous", .action = .toggle_continuous, .toggle = true },
    .{ .name = "dual-page", .action = .toggle_dual_page, .toggle = true },
    .{ .name = "odd-left", .action = .toggle_odd_left, .toggle = true },
    .{ .name = "rtl", .action = .toggle_rtl, .toggle = true },
    .{ .name = "dark-mode", .action = .toggle_dark_mode, .toggle = true },
    .{ .name = "highlight-links", .action = .toggle_link_highlights, .toggle = true },
    .{ .name = "organize-pages", .action = .organize_pages, .toggle = true },
    .{ .name = "add-bookmark", .action = .add_bookmark },
    .{ .name = "add-bookmark-here", .action = .add_bookmark_here },
    .{ .name = "rename-bookmark", .action = .rename_bookmark },
    .{ .name = "move-bookmark-up", .action = .move_bookmark_up },
    .{ .name = "move-bookmark-down", .action = .move_bookmark_down },
    .{ .name = "indent-bookmark", .action = .indent_bookmark },
    .{ .name = "outdent-bookmark", .action = .outdent_bookmark },
    .{ .name = "delete-bookmark", .action = .delete_bookmark },
};

/// Show `on` in the check mark of toggle action `name`, and enable it or not
pub fn setToggle(window: *c.AdwApplicationWindow, name: [*:0]const u8, on: bool, enabled: bool) void {
    const act = c.g_action_map_lookup_action(ui.cast(*c.GActionMap, window), name) orelse return;
    const simple = ui.cast(*c.GSimpleAction, act);
    c.g_simple_action_set_state(simple, c.g_variant_new_boolean(@intFromBool(on)));
    c.g_simple_action_set_enabled(simple, @intFromBool(enabled));
}

/// Enable the actions that annotate, or not
pub fn enableAnnotating(window: *c.AdwApplicationWindow, enabled: bool) void {
    inline for (win_actions) |a| if (comptime a.action.annotates()) setEnabled(window, a.name, enabled);
}

/// The shortcut menus show beside each `win.*` action, as GNOME apps do: display only, as
/// the keymap handles the keys. The first the shortcuts dialog lists for it.
const accels = blk: {
    @setEvalBranchQuota(100_000);
    var list: []const struct { []const u8, [:0]const u8 } = &.{};
    for (win_actions) |a| for (keymap.shortcut_sections) |sec| for (sec[1]) |s| if (s.action == a.action) {
        const first = s.accel[0 .. std.mem.indexOfScalar(u8, s.accel, ' ') orelse s.accel.len];
        list = list ++ .{.{ "win." ++ a.name, std.fmt.comptimePrint("{s}", .{first}) }};
    };
    break :blk list;
};

fn accelFor(action: [*:0]const u8) ?[*:0]const u8 {
    const name = std.mem.span(action);
    for (accels) |a| if (std.mem.eql(u8, a[0], name)) return a[1].ptr;
    return null;
}

pub fn appendSection(root: *c.GMenu, entries: []const Entry) void {
    const sec = c.g_menu_new().?;
    defer c.g_object_unref(sec);
    for (entries) |e| appendItem(sec, e);
    c.g_menu_append_section(root, null, ui.cast(*c.GMenuModel, sec));
}

/// Item `e`, with the shortcut of its action
fn appendItem(menu: *c.GMenu, e: Entry) void {
    const item = c.g_menu_item_new(e[0], e[1]);
    defer c.g_object_unref(item);
    if (accelFor(e[1])) |accel| c.g_menu_item_set_attribute_value(item, "accel", c.g_variant_new_string(accel));
    c.g_menu_append_item(menu, item);
}

/// Adds the `win.*` actions to `window`, each calling `onAction(target, action)`, and
/// returns the main menu button, for the sidebar's header bar.
pub fn primaryMenuButton(
    window: *c.AdwApplicationWindow,
    comptime T: type,
    target: *T,
    comptime onAction: fn (*T, keymap.Action) void,
) *c.GtkWidget {
    const map = ui.cast(*c.GActionMap, window);
    inline for (win_actions) |a| {
        const Handler = struct {
            fn activate(_: *c.GSimpleAction, _: ?*c.GVariant, data: ?*anyopaque) callconv(.c) void {
                onAction(ui.cast(*T, data.?), a.action);
            }
        };
        const act = if (a.toggle)
            c.g_simple_action_new_stateful(a.name, null, c.g_variant_new_boolean(0))
        else
            c.g_simple_action_new(a.name, null);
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
    // Export writes any document's pages in another format; the rest are PDFs' own
    const tools = c.g_menu_new().?;
    defer c.g_object_unref(tools);
    appendSection(tools, &.{.{ "_Export…", "win.export" }});
    appendSection(tools, &.{
        .{ "Co_mpress…", "win.compress" },
        .{ "_Flatten…", "win.flatten" },
        .{ "_Repair…", "win.repair" },
    });
    appendSection(tools, &.{.{ "Crop _Margins…", "win.crop-pages" }});
    appendSection(tools, &.{
        .{ "_Protect with Password…", "win.protect" },
        .{ "_Remove Password…", "win.remove-password" },
    });
    const tools_section = c.g_menu_new().?;
    defer c.g_object_unref(tools_section);
    c.g_menu_append_submenu(tools_section, "_Tools", ui.cast(*c.GMenuModel, tools));
    c.g_menu_append_section(root, null, ui.cast(*c.GMenuModel, tools_section));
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
        .{ "Highlight _Links", "win.highlight-links" },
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

/// Pop `menu` up at (x, y) in `parent`, whose ancestors' action groups its items use
pub fn popupMenuAt(parent: *c.GtkWidget, menu: *c.GMenu, x: f64, y: f64) *c.GtkPopoverMenu {
    defer c.g_object_unref(menu);
    const popover = c.gtk_popover_menu_new_from_model(ui.cast(*c.GMenuModel, menu));
    const pop = ui.cast(*c.GtkPopover, popover);
    c.gtk_widget_set_parent(popover, parent);
    c.gtk_popover_set_has_arrow(pop, 0);
    c.gtk_popover_set_position(pop, c.GTK_POS_BOTTOM);
    c.gtk_widget_set_halign(popover, c.GTK_ALIGN_START);
    ui.pointAt(pop, @floatCast(x), @floatCast(y), 1, 1);
    // Unparented once closed: deferred, so GTK can still walk the parent chain to
    // activate the `win.*` action of the item that closed it
    ui.connect(popover, "closed", &onPopupClosed, null);
    // A menu shows the separators between its sections from an idle: popping up
    // after it, the popover is sized with them, as a parent that doesn't present
    // its popovers (AdwToolbarView) never sizes it again
    _ = c.g_idle_add(&popupIdle, c.g_object_ref(popover));
    return ui.cast(*c.GtkPopoverMenu, popover);
}

fn onPopupClosed(popover: *c.GtkPopover, _: ?*anyopaque) callconv(.c) void {
    ui.unparentLater(popover);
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
    /// The kind of annotation under the pointer, if any
    annot: ?Document.AnnotType.Kind = null,
    /// A note, or a signature, can be put where the menu was opened
    can_add_note: bool = false,
    /// The saved signatures to pick from, if any
    signature_picker: ?*c.GtkWidget = null,
    /// A bookmark can go where the menu was opened
    can_add_bookmark: bool = false,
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
    if (m.annot) |kind| appendAnnotSection(root, kind);
    if (m.can_paste or m.can_add_note) {
        const section = c.g_menu_new().?;
        defer c.g_object_unref(section);
        if (m.can_paste) appendItem(section, .{ "_Paste", "win.paste" });
        if (m.can_add_note) {
            appendItem(section, .{ "Add _Note", "win.add-note" });
            // The signatures, then the way to make them, as Papers has
            const sigs = c.g_menu_new().?;
            defer c.g_object_unref(sigs);
            if (m.signature_picker != null) appendCustomSection(sigs, SIGNATURES_ID);
            appendSection(sigs, &.{.{ "_Manage Signatures…", "win.manage-signatures" }});
            c.g_menu_append_submenu(section, "Add _Signature", ui.cast(*c.GMenuModel, sigs));
        }
        c.g_menu_append_section(root, null, ui.cast(*c.GMenuModel, section));
    }
    if (m.has_external_link) appendSection(root, &.{
        .{ "Open _Link", "win.open-context-link" },
        .{ "Copy Link _Address", "win.copy-context-link" },
    });
    if (m.can_add_bookmark) appendSection(root, &.{.{ "Add _Bookmark…", "win.add-bookmark-here" }});
    setEnabled(window, "history-back", m.can_go_back);
    setEnabled(window, "history-forward", m.can_go_forward);
    appendSection(root, &.{
        .{ "_Back", "win.history-back" },
        .{ "_Forward", "win.history-forward" },
    });
    const menu = popupMenuAt(canvas, root, x, y);
    for ([_]struct { ?*c.GtkWidget, [*:0]const u8 }{
        .{ m.markup_picker, MARKUP_ID },
        .{ m.signature_picker, SIGNATURES_ID },
    }) |custom| if (custom[0]) |widget| {
        if (c.gtk_popover_menu_add_child(menu, widget, custom[1]) == 0) {
            // Not taken: it was never shown, so drop it
            c.g_object_unref(c.g_object_ref_sink(widget));
        }
    };
}

const MARKUP_ID = "markup";
const SIGNATURES_ID = "signatures";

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
    appendSection(root, &.{.{ "Crop _Margins…", "win.page-crop" }});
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

fn appendAnnotSection(root: *c.GMenu, kind: Document.AnnotType.Kind) void {
    appendSection(root, &.{
        .{ "Cu_t", "win.cut-annot" },
        .{ "_Copy", "win.copy-annot" },
    });
    const reply: Entry = .{ "_Reply…", "win.reply-annot" };
    const delete: Entry = .{ "_Delete", "win.delete-annot" };
    appendSection(root, switch (kind) {
        .free_text => &.{ .{ "_Edit Text…", "win.edit-annot" }, reply, delete },
        .stamp => &.{ .{ "Change _Image…", "win.change-image" }, reply, delete },
        .note => &.{ .{ "_Edit Note…", "win.edit-annot" }, reply, delete },
        .caret => &.{ .{ "_Edit Insertion…", "win.edit-annot" }, reply, delete },
        .redact, .widget => &.{delete},
        .markup, .ink, .shape, .other => &.{ reply, delete },
    });
}

/// What can be done to the bookmark an outline row's menu is opened on
pub const BookmarkMenu = struct {
    up: bool,
    down: bool,
    indent: bool,
    outdent: bool,
};

/// The menu for a bookmark row in the sidebar, at (x, y) in `list`, attached to `anchor`
pub fn showBookmarkContextMenu(window: *c.AdwApplicationWindow, list: *c.GtkWidget, anchor: *c.GtkWidget, x: f64, y: f64, m: BookmarkMenu) void {
    const root = c.g_menu_new().?;
    appendSection(root, &.{.{ "_Rename…", "win.rename-bookmark" }});
    setEnabled(window, "move-bookmark-up", m.up);
    setEnabled(window, "move-bookmark-down", m.down);
    setEnabled(window, "indent-bookmark", m.indent);
    setEnabled(window, "outdent-bookmark", m.outdent);
    appendSection(root, &.{
        .{ "Move _Up", "win.move-bookmark-up" },
        .{ "Move _Down", "win.move-bookmark-down" },
        .{ "_Indent", "win.indent-bookmark" },
        .{ "_Outdent", "win.outdent-bookmark" },
    });
    appendSection(root, &.{.{ "_Add Bookmark…", "win.add-bookmark" }});
    appendSection(root, &.{.{ "_Delete", "win.delete-bookmark" }});
    const src: c.graphene_point_t = .{ .x = @floatCast(x), .y = @floatCast(y) };
    var dst = src;
    _ = c.gtk_widget_compute_point(list, anchor, &src, &dst);
    _ = popupMenuAt(anchor, root, dst.x, dst.y);
}

/// The menu for an annotation row in the sidebar, at (x, y) in `list`, attached to `anchor`.
pub fn showAnnotListContextMenu(list: *c.GtkWidget, anchor: *c.GtkWidget, x: f64, y: f64, kind: Document.AnnotType.Kind) void {
    const root = c.g_menu_new().?;
    appendAnnotSection(root, kind);
    const src: c.graphene_point_t = .{ .x = @floatCast(x), .y = @floatCast(y) };
    var dst = src;
    _ = c.gtk_widget_compute_point(list, anchor, &src, &dst);
    _ = popupMenuAt(anchor, root, dst.x, dst.y);
}
