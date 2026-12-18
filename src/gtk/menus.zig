//! Main, document and context menus, whose items activate `win.*` actions. The main menu
//! holds app items, the document menu document items

const std = @import("std");
const c = @import("c");
const ui = @import("ui.zig");
const Document = @import("core").Document;
const keymap = @import("keymap.zig");
const i18n = @import("i18n.zig");
const recognize = @import("recognize.zig");
const tr = i18n.tr;

/// Label, marked with `i18n.mark` and translated here, and action
pub const Entry = struct { [*:0]const u8, [*:0]const u8 };

const win_actions = blk: {
    var list: []const keymap.Action = &.{};
    for (std.enums.values(keymap.Action)) |a| if (a.info().name != null) {
        list = list ++ .{a};
    };
    break :blk list;
};

pub fn setToggle(window: *c.AdwApplicationWindow, name: [*:0]const u8, on: bool, enabled: bool) void {
    const act = c.g_action_map_lookup_action(ui.cast(*c.GActionMap, window), name) orelse return;
    const simple = ui.cast(*c.GSimpleAction, act);
    c.g_simple_action_set_state(simple, c.g_variant_new_boolean(@intFromBool(on)));
    c.g_simple_action_set_enabled(simple, @intFromBool(enabled));
}

pub fn enablePdfOnly(window: *c.AdwApplicationWindow, enabled: bool) void {
    inline for (win_actions) |a| if (comptime a.info().pdf) setEnabled(window, a.info().name.?, enabled);
}

/// With no document open: of the actions needing a PDF, those that run on files
pub fn enableForFiles(window: *c.AdwApplicationWindow) void {
    inline for (win_actions) |a| if (comptime a.info().pdf) setEnabled(window, a.info().name.?, a.info().files or a.info().opens);
}

/// While a tool writes its files, the others wait
pub fn disableFileTools(window: *c.AdwApplicationWindow) void {
    inline for (win_actions) |a| if (comptime a.info().files) setEnabled(window, a.info().name.?, false);
}

/// The tools that run on files and need no PDF
pub fn enableFileTools(window: *c.AdwApplicationWindow) void {
    inline for (win_actions) |a| if (comptime a.info().files and !a.info().pdf) setEnabled(window, a.info().name.?, true);
}

/// What menus show of the keys GTK doesn't show by itself, as only the application's
/// accelerators are its own
const accels = blk: {
    @setEvalBranchQuota(100_000);
    var list: []const struct { []const u8, [:0]const u8 } = &.{};
    for (win_actions) |a| if (keymap.shownAccel(a)) |accel| {
        list = list ++ .{.{ "win." ++ a.info().name.?, accel }};
    };
    break :blk list;
};

fn accelFor(action: [*:0]const u8) ?[*:0]const u8 {
    const name = std.mem.span(action);
    for (accels) |a| if (std.mem.eql(u8, a[0], name)) return a[1].ptr;
    return null;
}

/// Labels are translated here: callers mark them with `i18n.mark`
pub fn appendSection(root: *c.GMenu, entries: []const Entry) void {
    const sec = c.g_menu_new().?;
    defer c.g_object_unref(sec);
    for (entries) |e| appendItem(sec, e);
    c.g_menu_append_section(root, null, ui.cast(*c.GMenuModel, sec));
}

/// A section whose entries hide while their actions are off
fn appendHiddenSection(root: *c.GMenu, entries: []const Entry) void {
    const sec = c.g_menu_new().?;
    defer c.g_object_unref(sec);
    for (entries) |e| {
        const item = newItem(e);
        defer c.g_object_unref(item);
        c.g_menu_item_set_attribute_value(item, "hidden-when", c.g_variant_new_string("action-disabled"));
        c.g_menu_append_item(sec, item);
    }
    c.g_menu_append_section(root, null, ui.cast(*c.GMenuModel, sec));
}

fn appendItem(menu: *c.GMenu, e: Entry) void {
    const item = newItem(e);
    defer c.g_object_unref(item);
    c.g_menu_append_item(menu, item);
}

/// With its shortcut shown; the caller's reference
fn newItem(e: Entry) *c.GMenuItem {
    const item = c.g_menu_item_new(tr(e[0]), e[1]).?;
    // Gone with its action, as for what this build or system lacks
    c.g_menu_item_set_attribute_value(item, "hidden-when", c.g_variant_new_string("action-missing"));
    if (accelFor(e[1])) |accel| c.g_menu_item_set_attribute_value(item, "accel", c.g_variant_new_string(accel));
    return item;
}

/// Also adds the `win.*` actions to `window`, each calling `onAction(target, action)`
pub fn primaryMenuButton(
    window: *c.AdwApplicationWindow,
    comptime T: type,
    target: *T,
    comptime onAction: fn (*T, keymap.Action) void,
) *c.GtkWidget {
    const map = ui.cast(*c.GActionMap, window);
    inline for (win_actions) |a| if (a.available()) {
        const Handler = struct {
            fn activate(_: *c.GSimpleAction, _: ?*c.GVariant, data: ?*anyopaque) callconv(.c) void {
                onAction(ui.cast(*T, data.?), a);
            }
        };
        const name = comptime a.info().name.?;
        const act = if (comptime a.info().toggle)
            c.g_simple_action_new_stateful(name, null, c.g_variant_new_boolean(0))
        else
            c.g_simple_action_new(name, null);
        defer c.g_object_unref(act);
        ui.connect(act, "activate", &Handler.activate, target);
        c.g_action_map_add_action(map, ui.cast(*c.GAction, act));
    };

    const root = c.g_menu_new().?;
    defer c.g_object_unref(root);
    // What is about the app; the tools are the document's, or the selected documents'
    appendSection(root, &.{
        .{ i18n.mark("New _Window"), "win.new-window" },
        .{ i18n.mark("New _Tab"), "win.new-tab" },
        .{ i18n.mark("Show _All Tabs"), "win.tab-overview" },
    });
    appendSection(root, &.{.{ i18n.mark("_Open…"), "win.open" }});
    appendSection(root, &.{
        .{ i18n.mark("_Preferences"), "win.preferences" },
        .{ i18n.mark("_Keyboard Shortcuts"), "win.shortcuts" },
        .{ i18n.mark("_About Trapezist"), "win.about" },
    });
    const btn = menuButton(root, "open-menu-symbolic", tr("Main Menu"));
    c.gtk_menu_button_set_primary(ui.cast(*c.GtkMenuButton, btn), 1);
    return btn;
}

/// Its actions are added by `primaryMenuButton`
pub fn documentMenuButton(book_font: *c.GtkWidget) *c.GtkWidget {
    const root = c.g_menu_new().?;
    defer c.g_object_unref(root);
    // File actions
    appendSection(root, &.{
        .{ i18n.mark("_Save"), "win.save" },
        .{ i18n.mark("Save _As…"), "win.save-as" },
        .{ i18n.mark("_Print…"), "win.print" },
        .{ i18n.mark("P_roperties"), "win.properties" },
    });
    // Organize Pages for PDFs, or book text controls
    const slot = c.g_menu_new().?;
    defer c.g_object_unref(slot);
    appendOrganize(slot);
    c.g_menu_append_section(root, null, ui.cast(*c.GMenuModel, slot));
    appendToolsSubmenu(root, .document);
    // Only for forms
    appendHiddenSection(root, &.{
        .{ i18n.mark("_Export Form Data…"), "win.export-form-data" },
        .{ i18n.mark("_Import Form Data…"), "win.import-form-data" },
    });
    // Zoom & rotate
    appendButtons(root, &.{
        .{ i18n.mark("Zoom Out"), "win.zoom-out", "zoom-out-symbolic" },
        .{ i18n.mark("Actual Size"), "win.zoom-reset", "zoom-original-symbolic" },
        .{ i18n.mark("Zoom In"), "win.zoom-in", "zoom-in-symbolic" },
    });
    appendSection(root, &.{
        .{ i18n.mark("Fit _Width"), "win.fit-width" },
        .{ i18n.mark("Fit _Page"), "win.fit-page" },
    });
    appendButtons(root, &.{
        .{ i18n.mark("Rotate Left"), "win.rotate-ccw", "object-rotate-left-symbolic" },
        .{ i18n.mark("Rotate Right"), "win.rotate-cw", "object-rotate-right-symbolic" },
    });
    // Layout & reading view
    appendSection(root, &.{
        .{ i18n.mark("_Continuous"), "win.continuous" },
        .{ i18n.mark("_Dual Page"), "win.dual-page" },
        .{ i18n.mark("_Odd Pages Left"), "win.odd-left" },
        .{ i18n.mark("Right _to Left"), "win.rtl" },
        .{ i18n.mark("Dark _Reading Mode"), "win.dark-mode" },
        .{ i18n.mark("Highlight _Links"), "win.highlight-links" },
    });
    appendSection(root, &.{
        .{ i18n.mark("Hide _Header Bar"), "win.toggle-chrome" },
        .{ i18n.mark("_Fullscreen"), "win.fullscreen" },
    });
    appendSection(root, &.{
        .{ i18n.mark("_Close"), "win.close-document" },
    });
    const btn = menuButton(root, "view-more-symbolic", tr("Document Menu"));
    const obj = ui.cast(*c.GObject, btn);
    c.g_object_set_data_full(obj, SLOT_KEY, c.g_object_ref(slot), &c.g_object_unref);
    // Kept while it is out of the menu
    c.g_object_set_data_full(obj, BOOK_FONT_KEY, c.g_object_ref_sink(book_font), &c.g_object_unref);
    return btn;
}

/// Data keys on a document menu button
const SLOT_KEY = "tpz-slot";
const BOOK_FONT_KEY = "tpz-book-font";
const BOOK_FONT_SHOWN_KEY = "tpz-book-font-shown";
const BOOK_FONT_ID = "book-font";

fn appendOrganize(section: *c.GMenu) void {
    appendItem(section, .{ i18n.mark("Or_ganize Pages"), "win.organize-pages" });
}

/// Swap Organize Pages for the book text controls, or back
pub fn showBookFont(button: *c.GtkWidget, show: bool) void {
    const obj = ui.cast(*c.GObject, button);
    const shown = c.g_object_get_data(obj, BOOK_FONT_SHOWN_KEY) != null;
    if (show == shown) return;
    c.g_object_set_data(obj, BOOK_FONT_SHOWN_KEY, if (show) @ptrCast(button) else null);
    const slot = ui.cast(*c.GMenu, c.g_object_get_data(obj, SLOT_KEY).?);
    const popover = ui.cast(*c.GtkPopoverMenu, c.gtk_menu_button_get_popover(ui.cast(*c.GtkMenuButton, button)));
    const controls = ui.cast(*c.GtkWidget, c.g_object_get_data(obj, BOOK_FONT_KEY).?);
    if (!show) {
        _ = c.gtk_popover_menu_remove_child(popover, controls);
        c.g_menu_remove_all(slot);
        return appendOrganize(slot);
    }

    c.g_menu_remove_all(slot);
    appendCustom(slot, BOOK_FONT_ID);
    if (c.gtk_popover_menu_add_child(popover, controls, BOOK_FONT_ID) == 0) std.log.err("book font controls not added", .{});
}

/// A tool and the action it runs in each menu that has it
pub const Tool = struct {
    label: [*:0]const u8,
    /// The open document's Tools
    document: ?[*:0]const u8 = null,
    /// A page thumbnail's menu, about that page
    page: ?[*:0]const u8 = null,
    /// A recent document's menu on the start page, about the files picked: the same
    /// action as `document`, when the picked files suit the tool. Tools that work on the
    /// open document open the one PDF picked first; those about recognized text write
    /// copies of several
    files: ?Picked = null,
    /// Has a row, under `label`, on the start page's sidebar while several files are picked
    batch: bool = false,
};

/// The files a tool takes from the start page
pub const Picked = enum {
    any,
    /// At least one PDF
    pdfs,
    /// Just one file, a PDF
    one_pdf,
    /// One or two files, PDFs
    one_or_two_pdfs,

    pub fn suits(self: Picked, total: usize, pdfs: usize) bool {
        return switch (self) {
            .any => total >= 1,
            .pdfs => pdfs >= 1,
            .one_pdf => pdfs == 1 and total == 1,
            .one_or_two_pdfs => pdfs >= 1 and pdfs <= 2 and total == pdfs,
        };
    }
};

/// Every tool, in sections by purpose, for every menu that lists them; mnemonics unique
/// across them, as the document's Tools menu has them all
pub const tool_sections = [_][]const Tool{
    &.{.{ .label = i18n.mark("_Export…"), .document = "win.export", .files = .any, .batch = true }},
    &.{
        .{ .label = i18n.mark("_Merge PDFs…"), .document = "win.merge", .files = .pdfs, .batch = true },
        .{ .label = i18n.mark("_Split PDF…"), .document = "win.split", .files = .one_pdf },
        .{ .label = i18n.mark("Compare F_iles…"), .document = "win.compare", .files = .one_or_two_pdfs, .batch = true },
    },
    // The pages' shape
    &.{
        .{ .label = i18n.mark("_Crop Margins…"), .document = "win.crop-pages", .page = "win.page-crop", .files = .one_pdf },
        .{ .label = i18n.mark("Pages per S_heet…"), .document = "win.n-up", .files = .pdfs, .batch = true },
        .{ .label = i18n.mark("Cu_t Pages…"), .document = "win.cut-pages", .files = .pdfs, .batch = true },
        .{ .label = i18n.mark("P_oster…"), .document = "win.poster", .files = .pdfs, .batch = true },
    },
    // Marks on them
    &.{
        .{ .label = i18n.mark("_Number Pages…"), .document = "win.number-pages", .page = "win.page-numbering", .files = .one_pdf },
        .{ .label = i18n.mark("Add _Watermark…"), .document = "win.add-watermark", .page = "win.page-watermark", .files = .pdfs, .batch = true },
        .{ .label = i18n.mark("Add _Bates Numbers…"), .document = "win.add-bates-numbers", .page = "win.page-bates-numbers", .files = .pdfs, .batch = true },
    },
    &.{
        .{ .label = i18n.mark("Recognize Te_xt…"), .document = "win.recognize-text", .page = "win.page-recognize-text", .files = .pdfs, .batch = true },
        .{ .label = i18n.mark("Remove Reco_gnized Text"), .document = "win.remove-recognized-text", .page = "win.page-remove-recognized-text", .files = .pdfs, .batch = true },
    },
    // The file
    &.{
        .{ .label = i18n.mark("Comp_ress…"), .document = "win.compress", .files = .pdfs, .batch = true },
        .{ .label = i18n.mark("_Flatten…"), .document = "win.flatten", .files = .pdfs, .batch = true },
        .{ .label = i18n.mark("Rep_air…"), .document = "win.repair", .files = .pdfs, .batch = true },
    },
    &.{
        .{ .label = i18n.mark("_Protect with Password…"), .document = "win.protect", .files = .pdfs, .batch = true },
        .{ .label = i18n.mark("Remove Passwor_d…"), .document = "win.remove-password", .files = .one_pdf },
        // Invisibly, into copies; the page's menu and signature fields sign where they are.
        // Every letter of it is another tool's mnemonic
        .{ .label = i18n.mark("Sign with Certificate…"), .document = "win.sign-document", .files = .pdfs, .batch = true },
    },
};

/// Which menu: the start page's tells how many files are picked, and of them PDFs
pub const ToolsFor = union(enum) {
    document,
    page,
    files: struct { total: usize, pdfs: usize },
};

/// The tools that `menu` has, a section per group
fn appendTools(root: *c.GMenu, menu: ToolsFor) void {
    for (tool_sections) |section| {
        var entries: [16]Entry = undefined;
        var n: usize = 0;
        for (section) |tool| {
            const action = switch (menu) {
                .document => tool.document,
                .page => tool.page,
                .files => |f| if (tool.files) |p| (if (p.suits(f.total, f.pdfs)) tool.document else null) else null,
            } orelse continue;
            entries[n] = .{ tool.label, action };
            n += 1;
        }
        if (n > 0) appendSection(root, entries[0..n]);
    }
}

/// A section holding the Tools submenu, of the tools `menu` has
pub fn appendToolsSubmenu(root: *c.GMenu, menu: ToolsFor) void {
    const tools = c.g_menu_new().?;
    defer c.g_object_unref(tools);
    appendTools(tools, menu);
    const section = c.g_menu_new().?;
    defer c.g_object_unref(section);
    c.g_menu_append_submenu(section, tr("_Tools"), ui.cast(*c.GMenuModel, tools));
    c.g_menu_append_section(root, null, ui.cast(*c.GMenuModel, section));
}

/// `tooltip` is already translated
pub fn menuButton(menu: *c.GMenu, icon: [*:0]const u8, tooltip: [*:0]const u8) *c.GtkWidget {
    const btn = c.gtk_menu_button_new();
    const mb = ui.cast(*c.GtkMenuButton, btn);
    c.gtk_menu_button_set_icon_name(mb, icon);
    c.gtk_menu_button_set_menu_model(mb, ui.cast(*c.GMenuModel, menu));
    c.gtk_widget_set_tooltip_text(btn, tooltip);
    return btn;
}

/// Items use the action groups of `parent`'s ancestors. `parent` presents the popover in
/// its size_allocate, as layout managers do, so that it grows to a submenu sliding in
pub fn popupMenuAt(parent: *c.GtkWidget, menu: *c.GMenu, x: f64, y: f64) *c.GtkPopoverMenu {
    defer c.g_object_unref(menu);
    const popover = c.gtk_popover_menu_new_from_model(ui.cast(*c.GMenuModel, menu));
    const pop = ui.cast(*c.GtkPopover, popover);
    c.gtk_widget_set_parent(popover, parent);
    c.gtk_popover_set_has_arrow(pop, 0);
    c.gtk_popover_set_position(pop, c.GTK_POS_BOTTOM);
    c.gtk_widget_set_halign(popover, c.GTK_ALIGN_START);
    ui.pointAt(pop, @floatCast(x), @floatCast(y), 1, 1);
    // Unparent later, so GTK can still find the parent chain to activate the item
    ui.connect(popover, "closed", &onPopupClosed, null);
    // Separators appear from an idle; pop up after it so the size includes them, since
    // AdwToolbarView never resizes its popovers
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
    /// PDF only
    markup_picker: ?*c.GtkWidget = null,
    has_external_link: bool,
    /// Under the pointer
    annot: ?Document.AnnotType.Kind = null,
    /// It's a signed signature field
    signed_field: bool = false,
    /// Also allows a signature
    can_add_note: bool = false,
    signature_picker: ?*c.GtkWidget = null,
    can_add_bookmark: bool = false,
    has_image: bool,
    has_table: bool = false,
    /// A selected box, to copy as an image
    has_area: bool = false,
    /// PDF only: what of the box's text can be recognized or taken off
    area_text: ?struct { has_text: bool } = null,
    can_paste: bool,
    can_go_back: bool,
    can_go_forward: bool,
};

/// Actions on what is under the pointer, then history
pub fn showContextMenu(window: *c.AdwApplicationWindow, canvas: *c.GtkWidget, x: f64, y: f64, m: ContextMenu) void {
    const root = c.g_menu_new().?;
    if (m.has_selection) {
        appendSection(root, &.{.{ i18n.mark("_Copy"), "win.copy" }});
        if (m.markup_picker != null) {
            appendCustomSection(root, MARKUP_ID);
            appendSection(root, &.{
                .{ i18n.mark("Add _Link…"), "win.link-selection" },
                .{ i18n.mark("_Redact Selection"), "win.redact-selection" },
            });
        }
    }
    if (m.has_area) appendSection(root, &.{
        .{ i18n.mark("Copy _Area as Image"), "win.copy-area" },
        .{ i18n.mark("Sav_e Area as Image…"), "win.save-area" },
    });
    if (m.area_text) |t| {
        const section = c.g_menu_new().?;
        defer c.g_object_unref(section);
        appendItem(section, .{ i18n.mark("Rec_ognize Text in Area"), "win.recognize-area" });
        setEnabled(window, "remove-recognized-area", t.has_text);
        appendItem(section, .{ i18n.mark("Remove Recognized Te_xt in Area"), "win.remove-recognized-area" });
        c.g_menu_append_section(root, null, ui.cast(*c.GMenuModel, section));
    }
    if (m.has_table) appendSection(root, &.{
        .{ i18n.mark("Copy _Table"), "win.copy-table" },
        .{ i18n.mark("Save Table as CS_V…"), "win.save-table" },
    });
    if (m.has_image) appendSection(root, &.{
        .{ i18n.mark("Copy _Image"), "win.copy-image" },
        .{ i18n.mark("_Save Image As…"), "win.save-image" },
    });
    if (m.signed_field) appendSignedFieldSection(root) else if (m.annot) |kind| appendAnnotSection(root, kind);
    if (m.can_paste or m.can_add_note) {
        const section = c.g_menu_new().?;
        defer c.g_object_unref(section);
        if (m.can_paste) appendItem(section, .{ i18n.mark("_Paste"), "win.paste" });
        if (m.can_add_note) {
            appendItem(section, .{ i18n.mark("Add _Note"), "win.add-note" });
            appendItem(section, .{ i18n.mark("_Attach File…"), "win.attach-file" });
            const sigs = c.g_menu_new().?;
            defer c.g_object_unref(sigs);
            if (m.signature_picker != null) appendCustomSection(sigs, SIGNATURES_ID);
            appendSection(sigs, &.{.{ i18n.mark("_Manage Signatures…"), "win.manage-signatures" }});
            appendSection(sigs, &.{.{ i18n.mark("Sign with _Certificate…"), "win.sign-with-certificate" }});
            c.g_menu_append_submenu(section, tr("Add _Signature"), ui.cast(*c.GMenuModel, sigs));
        }
        c.g_menu_append_section(root, null, ui.cast(*c.GMenuModel, section));
    }
    if (m.has_external_link) appendSection(root, &.{
        .{ i18n.mark("Open _Link"), "win.open-context-link" },
        .{ i18n.mark("Copy Link _Address"), "win.copy-context-link" },
    });
    if (m.can_add_bookmark) appendSection(root, &.{.{ i18n.mark("Add _Bookmark…"), "win.add-bookmark-here" }});
    setEnabled(window, "history-back", m.can_go_back);
    setEnabled(window, "history-forward", m.can_go_forward);
    appendSection(root, &.{
        .{ i18n.mark("_Back"), "win.history-back" },
        .{ i18n.mark("_Forward"), "win.history-forward" },
    });
    const menu = popupMenuAt(canvas, root, x, y);
    for ([_]struct { ?*c.GtkWidget, [*:0]const u8 }{
        .{ m.markup_picker, MARKUP_ID },
        .{ m.signature_picker, SIGNATURES_ID },
    }) |custom| if (custom[0]) |widget| {
        if (c.gtk_popover_menu_add_child(menu, widget, custom[1]) == 0) {
            // Never shown, so drop the floating ref
            c.g_object_unref(c.g_object_ref_sink(widget));
        }
    };
}

const MARKUP_ID = "markup";
const SIGNATURES_ID = "signatures";

/// For a child added with gtk_popover_menu_add_child
fn appendCustomSection(root: *c.GMenu, id: [*:0]const u8) void {
    const section = c.g_menu_new().?;
    defer c.g_object_unref(section);
    appendCustom(section, id);
    c.g_menu_append_section(root, null, ui.cast(*c.GMenuModel, section));
}

fn appendCustom(menu: *c.GMenu, id: [*:0]const u8) void {
    const item = c.g_menu_item_new(null, null).?;
    defer c.g_object_unref(item);
    c.g_menu_item_set_attribute_value(item, "custom", c.g_variant_new_string(id));
    c.g_menu_append_item(menu, item);
}

fn popupMenuFrom(list: *c.GtkWidget, anchor: *c.GtkWidget, root: *c.GMenu, x: f64, y: f64) void {
    const src: c.graphene_point_t = .{ .x = @floatCast(x), .y = @floatCast(y) };
    var dst = src;
    _ = c.gtk_widget_compute_point(list, anchor, &src, &dst);
    _ = popupMenuAt(anchor, root, dst.x, dst.y);
}

/// `can_delete` is false for the only page
/// What a page thumbnail's menu offers of what depends on the page
pub const ThumbMenu = struct {
    can_delete: bool,
    /// Recognize Text laid text over the page, which Remove Recognized Text takes off
    has_text_layer: bool,
};

pub fn showThumbContextMenu(window: *c.AdwApplicationWindow, canvas: *c.GtkWidget, x: f64, y: f64, m: ThumbMenu) void {
    const root = c.g_menu_new().?;
    appendButtons(root, &.{
        .{ i18n.mark("Rotate Left"), "win.page-rotate-ccw", "object-rotate-left-symbolic" },
        .{ i18n.mark("Rotate Right"), "win.page-rotate-cw", "object-rotate-right-symbolic" },
    });
    setEnabled(window, "page-delete", m.can_delete);
    setEnabled(window, "page-remove-recognized-text", m.has_text_layer);
    appendSection(root, &.{.{ i18n.mark("_Delete Page"), "win.page-delete" }});
    appendToolsSubmenu(root, .page);
    appendSection(root, &.{
        .{ i18n.mark("_Extract Page…"), "win.page-extract" },
        .{ i18n.mark("_Insert Pages From File…"), "win.page-insert-file" },
    });
    appendSection(root, &.{.{ i18n.mark("Or_ganize Pages"), "win.organize-at" }});
    _ = popupMenuAt(canvas, root, x, y);
}

/// A section of icon buttons in a row, whose labels become tooltips: label (marked with
/// `i18n.mark`, translated here), action, icon
fn appendButtons(root: *c.GMenu, buttons: []const [3][*:0]const u8) void {
    const row = c.g_menu_new().?;
    defer c.g_object_unref(row);
    for (buttons) |b| {
        const item = c.g_menu_item_new(tr(b[0]), b[1]);
        defer c.g_object_unref(item);
        c.g_menu_item_set_attribute_value(item, "verb-icon", c.g_variant_new_string(b[2]));
        c.g_menu_append_item(row, item);
    }
    const section = c.g_menu_item_new_section(null, ui.cast(*c.GMenuModel, row));
    defer c.g_object_unref(section);
    c.g_menu_item_set_attribute_value(section, "display-hint", c.g_variant_new_string("horizontal-buttons"));
    c.g_menu_append_item(root, section);
}

fn setEnabled(window: *c.AdwApplicationWindow, name: [*:0]const u8, enabled: bool) void {
    ui.setActionEnabled(ui.cast(*c.GActionMap, window), name, enabled);
}

fn appendAnnotSection(root: *c.GMenu, kind: Document.AnnotType.Kind) void {
    appendSection(root, &.{
        .{ i18n.mark("Cu_t"), "win.cut-annot" },
        .{ i18n.mark("_Copy"), "win.copy-annot" },
    });
    if (kind == .widget) return appendSection(root, &.{
        .{ i18n.mark("Field _Properties…"), "win.edit-annot" },
        .{ i18n.mark("_Delete"), "win.delete-annot" },
    });
    const reply: Entry = .{ i18n.mark("_Reply…"), "win.reply-annot" };
    const delete: Entry = .{ i18n.mark("_Delete"), "win.delete-annot" };
    appendSection(root, switch (kind) {
        .free_text => &.{ .{ i18n.mark("_Edit Text…"), "win.edit-annot" }, reply, delete },
        .stamp => &.{ .{ i18n.mark("Change _Image…"), "win.change-image" }, reply, delete },
        .note => &.{ .{ i18n.mark("_Edit Note…"), "win.edit-annot" }, reply, delete },
        .caret => &.{ .{ i18n.mark("_Edit Insertion Mark…"), "win.edit-annot" }, reply, delete },
        .redact => &.{delete},
        .widget => unreachable,
        .attachment => &.{ .{ i18n.mark("_Save Attachment…"), "win.save-attachment" }, reply, delete },
        .markup, .ink, .shape, .other => &.{ reply, delete },
    });
}

pub const BookmarkMenu = struct {
    up: bool,
    down: bool,
    indent: bool,
    outdent: bool,
};

pub fn showBookmarkContextMenu(window: *c.AdwApplicationWindow, list: *c.GtkWidget, anchor: *c.GtkWidget, x: f64, y: f64, m: BookmarkMenu) void {
    const root = c.g_menu_new().?;
    appendSection(root, &.{.{ i18n.mark("_Rename…"), "win.rename-bookmark" }});
    setEnabled(window, "move-bookmark-up", m.up);
    setEnabled(window, "move-bookmark-down", m.down);
    setEnabled(window, "indent-bookmark", m.indent);
    setEnabled(window, "outdent-bookmark", m.outdent);
    appendSection(root, &.{
        .{ i18n.mark("Move _Up"), "win.move-bookmark-up" },
        .{ i18n.mark("Move _Down"), "win.move-bookmark-down" },
        .{ i18n.mark("_Indent"), "win.indent-bookmark" },
        .{ i18n.mark("_Outdent"), "win.outdent-bookmark" },
    });
    appendSection(root, &.{.{ i18n.mark("_Add Bookmark…"), "win.add-bookmark" }});
    appendSection(root, &.{.{ i18n.mark("_Delete"), "win.delete-bookmark" }});
    popupMenuFrom(list, anchor, root, x, y);
}

/// A signed field is neither cut nor deleted: that would break its signature
fn appendSignedFieldSection(root: *c.GMenu) void {
    appendSection(root, &.{
        .{ i18n.mark("Field _Properties…"), "win.edit-annot" },
        .{ i18n.mark("_Remove Signature…"), "win.remove-signature" },
    });
}

/// A signature in the sidebar's list
pub fn showSignatureContextMenu(list: *c.GtkWidget, anchor: *c.GtkWidget, x: f64, y: f64) void {
    const root = c.g_menu_new().?;
    appendSection(root, &.{.{ i18n.mark("_Remove Signature…"), "win.remove-signature" }});
    popupMenuFrom(list, anchor, root, x, y);
}

pub fn showAnnotListContextMenu(list: *c.GtkWidget, anchor: *c.GtkWidget, x: f64, y: f64, kind: Document.AnnotType.Kind) void {
    const root = c.g_menu_new().?;
    appendAnnotSection(root, kind);
    popupMenuFrom(list, anchor, root, x, y);
}
