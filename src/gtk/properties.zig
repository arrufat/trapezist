//! Document properties dialog: metadata (editable for PDFs), format, file and fonts

const std = @import("std");
const c = @import("c");
const ui = @import("ui.zig");
const rows = @import("rows.zig");
const i18n = @import("i18n.zig");
const tr = i18n.tr;
const decorations = @import("decorations.zig");
const attachments = @import("attachments.zig");
const dialogs = @import("dialogs.zig");
const Document = @import("core").Document;

const PT_PER_MM = @import("core").geometry.PT_PER_MM;

/// Row title, marked for translation, and MuPDF key
const text_fields = [_]struct { [*:0]const u8, [*:0]const u8 }{
    .{ i18n.mark("Title"), "info:Title" },
    .{ i18n.mark("Subject"), "info:Subject" },
    .{ i18n.mark("Author"), "info:Author" },
    .{ i18n.mark("Keywords"), "info:Keywords" },
    .{ i18n.mark("Producer"), "info:Producer" },
    .{ i18n.mark("Creator"), "info:Creator" },
};
const date_fields = [_]struct { [*:0]const u8, [*:0]const u8 }{
    .{ i18n.mark("Created"), "info:CreationDate" },
    .{ i18n.mark("Modified"), "info:ModDate" },
};

const MAX_VALUE = 1024;

/// Freed when the dialog closes
const State = struct {
    allocator: std.mem.Allocator,
    doc: *Document,
    editing: bool = false,
    /// Shown when not editing and the field has a value
    text_views: [text_fields.len]*c.GtkWidget,
    text_edits: [text_fields.len]*c.GtkWidget,
    date_views: [date_fields.len]*c.GtkWidget,
    date_edits: [date_fields.len]DateRow,
    /// As last read from the document
    texts: [text_fields.len][MAX_VALUE]u8 = undefined,
    text_lens: [text_fields.len]usize = @splat(0),
    /// Hidden when empty
    content_group: *c.GtkWidget = undefined,
    dates_group: *c.GtkWidget = undefined,
    toasts: *c.AdwToastOverlay = undefined,
    /// Document page only
    edit_btn: ?*c.GtkWidget = null,
    /// Filled when first shown
    fonts_page: ?*c.AdwPreferencesPage = null,
    /// Listed on the Attachments page; owned
    attachments: []Document.Attachment = &.{},
    files_page: ?*c.AdwPreferencesPage = null,
    /// Rebuilt as attachments come and go
    files_group: ?*c.AdwPreferencesGroup = null,
    win: *c.GtkWindow = undefined,
    /// Nearly the document window's height
    max_height: c_int = 0,
    /// The window's height before editing grew it
    height_before_edit: ?c_int = null,
    height_after_edit: c_int = 0,

    const reload = stateReload;
    const apply = stateApply;
};

pub const SidebarExtra = struct {
    last_read: ?[]const u8 = null,
    annotations: ?u32 = null,
};

/// Populate `container` with the File property group from the Properties dialog
/// (Name with Open With, Folder with Open Location, Path with Copy, Size, Last Read, Annotations)
pub fn buildSidebarGroups(
    container: *c.GtkBox,
    toasts: *c.AdwToastOverlay,
    path: []const u8,
    extra: SidebarExtra,
) void {
    const file = ui.cast(*c.AdwPreferencesGroup, c.adw_preferences_group_new());
    c.adw_preferences_group_set_title(file, tr("File"));
    const dir = std.fs.path.dirname(path) orelse "/";
    actionRow(file, tr("Name"), std.fs.path.basename(path), path, "adw-external-link-symbolic", tr("Open With…"), &onOpenWith);
    actionRow(file, tr("Folder"), std.fs.path.basename(dir), path, "folder-open-symbolic", tr("Open File Location"), &onOpenLocation);
    pathAndSize(toasts, file, path);
    if (extra.last_read) |lr| _ = addRow(file, tr("Last Read"), lr);
    if (extra.annotations) |n| if (n > 0) {
        var abuf: [16]u8 = undefined;
        if (std.fmt.bufPrint(&abuf, "{d}", .{n})) |s| {
            _ = addRow(file, tr("Annotations"), s);
        } else |_| {}
    };
    c.gtk_box_append(container, ui.cast(*c.GtkWidget, file));
}

/// The rows the sidebar and the dialog share
fn pathAndSize(toasts: *c.AdwToastOverlay, g: *c.AdwPreferencesGroup, path: []const u8) void {
    copyRow(toasts, g, tr("Path"), path, path, tr("Copy Path"), i18n.mark("Path copied"));
    const size = ui.fileSize(path) orelse return;
    const text = c.g_format_size(size);
    defer c.g_free(text);
    _ = addRow(g, tr("Size"), std.mem.span(text));
}

fn actionRow(
    g: *c.AdwPreferencesGroup,
    title: [*:0]const u8,
    value: []const u8,
    action_path: []const u8,
    icon: [*:0]const u8,
    tip: [*:0]const u8,
    cb: *const fn (*c.GtkButton, ?*anyopaque) callconv(.c) void,
) void {
    const row = addRow(g, title, value);
    const btn = ui.iconButton(icon, tip, &.{"flat"});
    c.gtk_widget_set_valign(btn, c.GTK_ALIGN_CENTER);
    setText(btn, action_path);
    ui.connect(btn, "clicked", cb, null);
    c.adw_action_row_add_suffix(ui.cast(*c.AdwActionRow, row), btn);
}

/// `copied`, the toast's message, is marked for translation
fn copyRow(toasts: *c.AdwToastOverlay, g: *c.AdwPreferencesGroup, title: [*:0]const u8, value: []const u8, copy: []const u8, tip: [*:0]const u8, comptime copied: [:0]const u8) void {
    const row = addRow(g, title, value);
    const btn = ui.iconButton("edit-copy-symbolic", tip, &.{"flat"});
    c.g_object_set_data(ui.cast(*c.GObject, btn), COPIED_KEY, @constCast(copied.ptr));
    c.gtk_widget_set_valign(btn, c.GTK_ALIGN_CENTER);
    setText(btn, copy);
    ui.connect(btn, "clicked", &onCopyClicked, toasts);
    c.adw_action_row_add_suffix(ui.cast(*c.AdwActionRow, row), btn);
}

fn onCopyClicked(btn: *c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    const toasts = ui.cast(*c.AdwToastOverlay, data.?);
    ui.setClipboardText(ui.cast(*c.GtkWidget, btn), getText(btn));
    const copied: [*:0]const u8 = @ptrCast(c.g_object_get_data(ui.cast(*c.GObject, btn), COPIED_KEY).?);
    c.adw_toast_overlay_add_toast(toasts, c.adw_toast_new(tr(copied)));
}

/// The toast's message, untranslated, on a copy button
const COPIED_KEY = "tpz-copied";

/// The window must close before `doc` does, as closing applies pending edits
pub fn show(
    allocator: std.mem.Allocator,
    parent: *c.GtkWidget,
    doc: *Document,
    path: []const u8,
) ?*c.GtkWindow {
    const state = allocator.create(State) catch return null;
    state.* = .{
        .allocator = allocator,
        .doc = doc,
        .text_views = undefined,
        .text_edits = undefined,
        .date_views = undefined,
        .date_edits = undefined,
    };

    const page = ui.cast(*c.AdwPreferencesPage, c.adw_preferences_page_new());
    var buf: [MAX_VALUE]u8 = undefined;
    state.toasts = ui.cast(*c.AdwToastOverlay, c.adw_toast_overlay_new());

    const file = rows.group(page, tr("File"), null);
    const actions = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 6);
    const file_actions = [_]struct { [*:0]const u8, [*:0]const u8, *const fn (*c.GtkButton, ?*anyopaque) callconv(.c) void }{
        .{ "adw-external-link-symbolic", i18n.mark("Open With…"), &onOpenWith },
        .{ "folder-open-symbolic", i18n.mark("Open File Location"), &onOpenLocation },
    };
    for (file_actions) |a| {
        const btn = ui.iconButton(a[0], tr(a[1]), &.{"flat"});
        setText(btn, path);
        ui.connect(btn, "clicked", a[2], null);
        c.gtk_box_append(ui.cast(*c.GtkBox, actions), btn);
    }
    c.adw_preferences_group_set_header_suffix(file, actions);
    const dir = std.fs.path.dirname(path) orelse "/";
    copyRow(state.toasts, file, tr("Name"), std.fs.path.basename(path), std.fs.path.basename(path), tr("Copy Name"), i18n.mark("Name copied"));
    copyRow(state.toasts, file, tr("Folder"), std.fs.path.basename(dir), dir, tr("Copy Folder Path"), i18n.mark("Folder path copied"));
    pathAndSize(state.toasts, file, path);

    // Fields show when set, all of them when editing
    const content = rows.group(page, tr("Content"), null);
    state.content_group = ui.cast(*c.GtkWidget, content);
    for (text_fields, 0..) |field, i| {
        state.text_views[i] = addRow(content, tr(field[0]), "");
        state.text_edits[i] = entryRow(content, tr(field[0]));
    }
    const dates = rows.group(page, tr("Date &amp; Time"), null);
    state.dates_group = ui.cast(*c.GtkWidget, dates);
    for (date_fields, 0..) |field, i| {
        state.date_views[i] = addRow(dates, tr(field[0]), "");
        state.date_edits[i] = DateRow.create(tr(field[0]));
        c.adw_preferences_group_add(dates, state.date_edits[i].row);
    }
    for (&state.date_edits) |*d| d.connectSignals();
    state.reload();

    const yes = std.mem.span(tr("Yes"));
    const no = std.mem.span(tr("No"));
    const format = rows.group(page, tr("Format"), null);
    if (doc.metadata("format", &buf)) |value| _ = addRow(format, tr("Format"), value);
    var count_buf: [32]u8 = undefined;
    _ = addRow(format, tr("Pages"), std.fmt.bufPrint(&count_buf, "{d}", .{doc.pageCount()}) catch "?");
    if (doc.isPdf()) _ = addRow(format, tr("Optimized"), if (doc.isLinearized()) yes else no);
    if (doc.metadata("encryption", &buf)) |value| _ = addRow(format, tr("Security"), value);
    if (doc.pageCount() > 0) {
        var size_buf: [96]u8 = undefined;
        const sz = doc.page_sizes[0];
        _ = addRow(format, tr("Paper Size"), paperSize(sz.width, sz.height, &size_buf));
    }
    if (doc.isPdf()) _ = addRow(format, tr("Contains JavaScript"), if (doc.hasJavaScript()) yes else no);
    addSignatures(page, doc);

    const header = c.adw_header_bar_new();
    if (doc.isPdf()) {
        const edit_btn = ui.iconToggle("document-edit-symbolic", tr("Edit Metadata"));
        ui.connect(edit_btn, "toggled", &onEditToggled, state);
        c.adw_header_bar_pack_start(ui.cast(*c.AdwHeaderBar, header), edit_btn);
        state.edit_btn = edit_btn;
    }
    const view = ui.cast(*c.AdwToolbarView, c.adw_toolbar_view_new());
    c.adw_toolbar_view_add_top_bar(view, header);
    widen(page);
    ui.fitPage(page);
    if (doc.isPdf()) {
        const stack = ui.cast(*c.AdwViewStack, c.adw_view_stack_new());
        _ = c.adw_view_stack_add_titled_with_icon(stack, ui.cast(*c.GtkWidget, page), "document", tr("Document"), "document-properties-symbolic");
        const fonts_page = ui.cast(*c.AdwPreferencesPage, c.adw_preferences_page_new());
        widen(fonts_page);
        ui.fitPage(fonts_page);
        state.fonts_page = fonts_page;
        _ = c.adw_view_stack_add_titled_with_icon(stack, ui.cast(*c.GtkWidget, fonts_page), "fonts", tr("Fonts"), "font-x-generic-symbolic");
        state.attachments = doc.attachments(allocator) catch &.{};
        const files_page = ui.cast(*c.AdwPreferencesPage, c.adw_preferences_page_new());
        c.adw_preferences_page_set_description(files_page, tr("Files carried in this document"));
        state.files_page = files_page;
        fillAttachments(state);
        widen(files_page);
        ui.fitPage(files_page);
        _ = c.adw_view_stack_add_titled_with_icon(stack, ui.cast(*c.GtkWidget, files_page), "attachments", tr("Attachments"), "mail-attachment-symbolic");
        ui.connect(stack, "notify::visible-child", &onPageChanged, state);

        const switcher = c.adw_view_switcher_new();
        c.adw_view_switcher_set_stack(ui.cast(*c.AdwViewSwitcher, switcher), stack);
        c.adw_view_switcher_set_policy(ui.cast(*c.AdwViewSwitcher, switcher), c.ADW_VIEW_SWITCHER_POLICY_WIDE);
        c.adw_header_bar_set_title_widget(ui.cast(*c.AdwHeaderBar, header), switcher);
        c.adw_toast_overlay_set_child(state.toasts, ui.cast(*c.GtkWidget, stack));
    } else {
        c.adw_toast_overlay_set_child(state.toasts, ui.cast(*c.GtkWidget, page));
    }
    c.adw_toolbar_view_set_content(view, ui.cast(*c.GtkWidget, state.toasts));

    // An AdwWindow rather than an AdwDialog, so it can be resized
    const win = ui.cast(*c.GtkWindow, c.adw_window_new());
    c.gtk_window_set_title(win, tr("Properties"));
    c.gtk_window_set_transient_for(win, ui.cast(*c.GtkWindow, parent));
    c.gtk_window_set_modal(win, 1);
    c.gtk_window_set_destroy_with_parent(win, 1);
    c.adw_window_set_content(ui.cast(*c.AdwWindow, win), ui.cast(*c.GtkWidget, view));
    c.gtk_widget_add_css_class(ui.cast(*c.GtkWidget, win), "tpz-properties");
    // Measured once in the window, so with its style
    const width, state.max_height = defaultSize(parent);
    c.gtk_window_set_default_size(win, width, fitHeight(state.max_height, ui.cast(*c.GtkWidget, view), width));
    state.win = win;
    decorations.setup(win);
    const shortcuts = c.gtk_shortcut_controller_new();
    c.gtk_shortcut_controller_add_shortcut(
        ui.cast(*c.GtkShortcutController, shortcuts),
        c.gtk_shortcut_new(c.gtk_keyval_trigger_new(c.GDK_KEY_Escape, 0), c.gtk_named_action_new("window.close")),
    );
    c.gtk_widget_add_controller(ui.cast(*c.GtkWidget, win), shortcuts);
    ui.connect(win, "close-request", &onCloseRequest, state);
    // A closing parent destroys the window without closing it
    ui.connect(win, "destroy", &onDestroy, state);
    c.gtk_window_present(win);
    return win;
}

fn onPageChanged(stack: *c.AdwViewStack, _: ?*c.GParamSpec, data: ?*anyopaque) callconv(.c) void {
    const state = ui.cast(*State, data.?);
    const name = std.mem.span(c.adw_view_stack_get_visible_child_name(stack) orelse return);
    const on_fonts = std.mem.eql(u8, name, "fonts");
    if (state.edit_btn) |btn| c.gtk_widget_set_visible(btn, @intFromBool(std.mem.eql(u8, name, "document")));
    if (on_fonts) if (state.fonts_page) |page| {
        state.fonts_page = null;
        fillFonts(page, state.doc);
    };
}

/// Notes whether any font may show differently elsewhere
fn fillFonts(page: *c.AdwPreferencesPage, doc: *Document) void {
    const fonts = doc.fonts(doc.allocator) catch {
        c.adw_preferences_page_set_description(page, tr("Couldn't read the fonts"));
        return;
    };
    defer doc.allocator.free(fonts);

    var portable = true;
    for (fonts) |f| {
        if (f.embedded == 0 and f.standard == 0) portable = false;
    }
    c.adw_preferences_page_set_description(page, if (fonts.len == 0)
        tr("This document uses no fonts")
    else if (portable)
        tr("All fonts are standard or embedded")
    else
        tr("Some fonts aren't embedded and may look different elsewhere"));
    if (fonts.len == 0) return;

    const g = rows.group(page, null, null);
    for (fonts) |*f| {
        const row = c.adw_action_row_new();
        const pref = ui.cast(*c.AdwPreferencesRow, row);
        c.adw_preferences_row_set_use_markup(pref, 0);
        c.adw_preferences_row_set_title(pref, &f.name);
        const embedding = if (f.subset != 0)
            tr("Embedded subset")
        else if (f.embedded != 0)
            tr("Embedded")
        else if (f.standard != 0)
            tr("Not embedded, standard")
        else
            tr("Not embedded");
        var buf: [256]u8 = undefined;
        // Translators: the font type, as "TrueType", its encoding, and how it is embedded
        const details = i18n.print(&buf, tr("%s\nEncoding: %s\n%s"), .{
            @as([*:0]const u8, @ptrCast(&f.type)), @as([*:0]const u8, @ptrCast(&f.encoding)), embedding,
        });
        c.adw_action_row_set_subtitle(ui.cast(*c.AdwActionRow, row), details.ptr);
        c.adw_action_row_set_subtitle_selectable(ui.cast(*c.AdwActionRow, row), 1);
        c.adw_preferences_group_add(g, row);
    }
}

/// A group for the document's signatures, if signed
fn addSignatures(page: *c.AdwPreferencesPage, doc: *Document) void {
    const sigs = doc.signatures(doc.allocator) catch {
        doc.clearError();
        return;
    };
    defer Document.freeSignatures(doc.allocator, sigs);
    if (sigs.len == 0) return;
    const checked = for (sigs) |sig| {
        if (sig.check != null) break true;
    } else false;
    const g = rows.group(page, tr("Signatures"), if (checked)
        tr("Checked against the system's trusted authorities, but not for revocation")
    else
        tr("Names are as each signature gives them; certificates aren't checked"));
    for (sigs) |sig| {
        const row = c.adw_action_row_new();
        const pref = ui.cast(*c.AdwPreferencesRow, row);
        c.adw_preferences_row_set_use_markup(pref, 0);
        // The certificate's name, which the signature proves, over the one it gives
        const certified: ?[*:0]const u8 = if (sig.check) |ch| if (ch.signer) |s| if (s.display_name.len > 0) s.display_name.ptr else null else null else null;
        const who: [*:0]const u8 = certified orelse if (sig.signer) |s| s.ptr else if (sig.field) |f| f.ptr else tr("Unknown Signer");
        c.adw_preferences_row_set_title(pref, who);

        // One line each: whether it holds, when, why, where, and whether the file
        // changed since
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(doc.allocator);
        var buf: [256]u8 = undefined;
        if (sig.check) |ch| appendLine(&text, doc.allocator, checkLine(&buf, ch));
        var date_buf: [128]u8 = undefined;
        if (sig.date) |d| if (formatDate(d, date_buf[0 .. date_buf.len - 1])) |when| {
            date_buf[when.len] = 0;
            appendLine(&text, doc.allocator, i18n.print(&buf, tr("Signed %s"), .{@as([*:0]const u8, @ptrCast(when.ptr))}));
        };
        if (sig.reason) |r| appendLine(&text, doc.allocator, i18n.print(&buf, tr("Reason: %s"), .{r.ptr}));
        if (sig.location) |l| appendLine(&text, doc.allocator, i18n.print(&buf, tr("Location: %s"), .{l.ptr}));
        // Not saved again since, which next to a broken signature reads as untouched
        const broken = if (sig.check) |ch| !ch.intact else false;
        if (sig.changed) |changed| if (changed or !broken) appendLine(&text, doc.allocator, std.mem.span(if (changed)
            tr("The document was changed after this signature")
        else
            tr("The document is unchanged since this signature")));
        if (text.items.len > 0) if (text.append(doc.allocator, 0)) {
            c.adw_action_row_set_subtitle(ui.cast(*c.AdwActionRow, row), @ptrCast(text.items.ptr));
        } else |_| {};
        c.adw_action_row_set_subtitle_selectable(ui.cast(*c.AdwActionRow, row), 1);
        const icon: ?[*:0]const u8 = if (sig.check) |ch|
            if (!ch.intact) "dialog-error-symbolic" else if (ch.trust != .trusted or (sig.changed orelse false)) "dialog-warning-symbolic" else "object-select-symbolic"
        else if (sig.changed orelse false) "dialog-warning-symbolic" else null;
        if (icon) |name| c.adw_action_row_add_prefix(ui.cast(*c.AdwActionRow, row), c.gtk_image_new_from_icon_name(name));
        c.adw_preferences_group_add(g, row);
    }
}

/// Whether signature check `ch` holds, and how far its certificate is trusted
fn checkLine(buf: []u8, ch: @import("core").signing.Check) []const u8 {
    if (!ch.intact) return std.mem.span(tr("Broken: the signed content was altered"));
    const issuer: [*:0]const u8 = if (ch.signer) |s| s.issuer.ptr else "";
    return switch (ch.trust) {
        // Translators: %s is who issued the signer's certificate, as "AC FNMT Usuarios"
        .trusted => i18n.print(buf, tr("Valid, certified by %s"), .{issuer}),
        // Translators: %s is who issued the signer's certificate, as "AC FNMT Usuarios"
        .untrusted => i18n.print(buf, tr("Valid, but %s isn't a trusted authority"), .{issuer}),
        .self_signed => std.mem.span(tr("Valid, but the certificate is self-signed")),
        .expired => std.mem.span(tr("Valid, but the certificate has expired")),
        .not_yet_valid => std.mem.span(tr("Valid, but the certificate isn't valid yet")),
        .invalid => std.mem.span(tr("Valid, but the certificate can't be checked")),
    };
}

fn appendLine(text: *std.ArrayList(u8), allocator: std.mem.Allocator, line: []const u8) void {
    if (text.items.len > 0) text.append(allocator, '\n') catch return;
    text.appendSlice(allocator, line) catch {};
}

/// A row for each attached file, with buttons to save and remove it, under a button
/// to attach another
fn fillAttachments(state: *State) void {
    const page = state.files_page orelse return;
    if (state.files_group) |g| c.adw_preferences_page_remove(page, g);
    const g = rows.group(page, null, if (state.attachments.len == 0) tr("No files are attached") else null);
    state.files_group = g;
    const add = ui.iconButton("list-add-symbolic", tr("Attach File"), &.{"flat"});
    c.gtk_widget_set_valign(add, c.GTK_ALIGN_CENTER);
    ui.connect(add, "clicked", &onAttachFile, state);
    c.adw_preferences_group_set_header_suffix(g, add);
    for (state.attachments, 0..) |a, i| {
        const row = c.adw_action_row_new();
        const pref = ui.cast(*c.AdwPreferencesRow, row);
        c.adw_preferences_row_set_use_markup(pref, 0);
        c.adw_preferences_row_set_title(pref, a.name.ptr);
        var buf: [128]u8 = undefined;
        var label_buf: [24]u8 = undefined;
        const size = if (a.size) |n| c.g_format_size(n) else null;
        defer if (size) |sz| c.g_free(sz);
        const subtitle: ?[*:0]const u8 = switch (a.place) {
            .document => size,
            .annot => |ref| if (size) |sz|
                // Translators: an attached file's size, then the page it is on
                i18n.print(&buf, tr("%s, page %s"), .{ sz, ui.pageLabel(state.doc, ref.page_index, &label_buf).ptr }).ptr
            else
                i18n.print(&buf, tr("Page %s"), .{ui.pageLabel(state.doc, ref.page_index, &label_buf).ptr}).ptr,
        };
        if (subtitle) |sub| c.adw_action_row_set_subtitle(ui.cast(*c.AdwActionRow, row), sub);
        const save = rowButton(row, i, "document-save-as-symbolic", tr("Save As…"), state, &onSaveAttachment);
        _ = rowButton(row, i, "user-trash-symbolic", tr("Remove"), state, &onRemoveAttachment);
        c.adw_action_row_set_activatable_widget(ui.cast(*c.AdwActionRow, row), save);
        c.adw_preferences_group_add(g, row);
    }
}

fn rowButton(row: *c.GtkWidget, index: usize, icon: [*:0]const u8, tooltip: [*:0]const u8, state: *State, cb: *const fn (*c.GtkButton, ?*anyopaque) callconv(.c) void) *c.GtkWidget {
    const btn = ui.iconButton(icon, tooltip, &.{"flat"});
    c.gtk_widget_set_valign(btn, c.GTK_ALIGN_CENTER);
    c.g_object_set_data(ui.cast(*c.GObject, btn), "tpz-index", @ptrFromInt(index + 1));
    ui.connect(btn, "clicked", cb, state);
    c.adw_action_row_add_suffix(ui.cast(*c.AdwActionRow, row), btn);
    return btn;
}

fn chosenAttachment(btn: *c.GtkButton, state: *State) ?Document.Attachment {
    const i = @intFromPtr(c.g_object_get_data(ui.cast(*c.GObject, btn), "tpz-index")) -% 1;
    return if (i < state.attachments.len) state.attachments[i] else null;
}

fn onSaveAttachment(btn: *c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    const state = ui.cast(*State, data.?);
    const a = chosenAttachment(btn, state) orelse return;
    attachments.save(rootWindow(btn) orelse return, state.toasts, state.doc, a.place, a.name);
}

fn onRemoveAttachment(btn: *c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    const state = ui.cast(*State, data.?);
    const a = chosenAttachment(btn, state) orelse return;
    state.doc.removeAttachment(a.place) catch {
        attachmentError(state, tr("Couldn't remove the attachment"));
        return;
    };
    // Buttons go with their rows: leave this handler first
    _ = c.g_idle_add(&rereadAttachments, state);
}

fn onAttachFile(btn: *c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    const state = ui.cast(*State, data.?);
    // Modal, so the dialog and its state outlive it
    dialogs.showOpenDialog(rootWindow(btn) orelse return, attachments.chooser(), State, state, onAttachChosen);
}

fn onAttachChosen(state: *State, path: [:0]const u8) void {
    const file = attachments.Picked.load(path) orelse return toast(state, tr("Couldn't read the file"));
    defer file.deinit();
    state.doc.addAttachment(file.name, file.mime, file.data) catch return attachmentError(state, tr("Couldn't attach the file"));
    // Once the dialog has given focus back
    _ = c.g_idle_add(&rereadAttachments, state);
}

fn attachmentError(state: *State, msg: [*:0]const u8) void {
    const reason = state.doc.lastError();
    if (reason.len > 0) std.log.warn("{s}: {s}", .{ msg, reason });
    state.doc.clearError();
    toast(state, msg);
}

fn toast(state: *State, msg: [*:0]const u8) void {
    c.adw_toast_overlay_add_toast(state.toasts, c.adw_toast_new(msg));
}

fn rereadAttachments(data: ?*anyopaque) callconv(.c) c.gboolean {
    const state = ui.cast(*State, data.?);
    Document.freeAttachments(state.allocator, state.attachments);
    state.attachments = state.doc.attachments(state.allocator) catch &.{};
    fillAttachments(state);
    return 0;
}

/// Half as wide as the document's window, within reason, and at most nearly as tall
fn defaultSize(parent: *c.GtkWidget) struct { c_int, c_int } {
    const w = c.gtk_widget_get_width(parent);
    const h = c.gtk_widget_get_height(parent);
    if (w <= 0 or h <= 0) return .{ 480, 640 };
    return .{ std.math.clamp(@divTrunc(w, 2), 420, 720), @max(360, h - 120) };
}

/// As tall as `content` at `width`, up to `max_height`. Measured in the
/// window, so with its style
fn fitHeight(max_height: c_int, content: *c.GtkWidget, width: c_int) c_int {
    var min: c_int = 0;
    var nat: c_int = 0;
    c.gtk_widget_measure(content, c.GTK_ORIENTATION_VERTICAL, width, &min, &nat, null, null);
    return std.math.clamp(nat, min, @max(min, max_height));
}

/// Grows the window for the fields editing shows, and back once done, unless
/// the window was resized in between
fn fitEditing(state: *State) void {
    var width: c_int = 0;
    var height: c_int = 0;
    c.gtk_window_get_default_size(state.win, &width, &height);
    if (width <= 0 or height <= 0) return;
    if (state.editing) {
        const content = c.adw_window_get_content(ui.cast(*c.AdwWindow, state.win)) orelse return;
        const fit = fitHeight(state.max_height, content, width);
        if (fit <= height) return;
        state.height_before_edit = height;
        state.height_after_edit = fit;
        c.gtk_window_set_default_size(state.win, width, fit);
    } else if (state.height_before_edit) |before| {
        state.height_before_edit = null;
        if (height == state.height_after_edit) c.gtk_window_set_default_size(state.win, width, before);
    }
}

/// The page clamps its groups to 600 px; fill the window instead
fn widen(page: *c.AdwPreferencesPage) void {
    if (findClamp(ui.cast(*c.GtkWidget, page))) |clamp| {
        c.adw_clamp_set_maximum_size(clamp, std.math.maxInt(c_int));
        c.adw_clamp_set_tightening_threshold(clamp, std.math.maxInt(c_int));
    }
}

fn onEditToggled(btn: *c.GtkToggleButton, data: ?*anyopaque) callconv(.c) void {
    const state = ui.cast(*State, data.?);
    const on = c.gtk_toggle_button_get_active(btn) != 0;
    if (!on) state.apply();
    state.editing = on;
    state.reload();
    fitEditing(state);
}

fn onCloseRequest(_: *c.GtkWindow, data: ?*anyopaque) callconv(.c) c.gboolean {
    const state = ui.cast(*State, data.?);
    if (state.editing) state.apply();
    state.editing = false;
    return 0;
}

fn onDestroy(_: *c.GtkWidget, data: ?*anyopaque) callconv(.c) void {
    const state = ui.cast(*State, data.?);
    Document.freeAttachments(state.allocator, state.attachments);
    state.allocator.destroy(state);
}

/// With a clear button and no pencil; the header's Edit toggle says rows are editable
fn entryRow(g: *c.AdwPreferencesGroup, title: [*:0]const u8) *c.GtkWidget {
    const row = rows.entryRow(g, title, "");
    const clear = ui.iconButton("edit-clear-symbolic", tr("Clear"), &.{"flat"});
    c.gtk_widget_set_valign(clear, c.GTK_ALIGN_CENTER);
    ui.connect(clear, "clicked", &onClearClicked, row);
    c.adw_entry_row_add_suffix(row, clear);
    return ui.cast(*c.GtkWidget, row);
}

fn onClearClicked(_: *c.GtkButton, row: ?*anyopaque) callconv(.c) void {
    c.gtk_editable_set_text(ui.cast(*c.GtkEditable, row.?), "");
}

fn stateReload(state: *State) void {
    var buf: [MAX_VALUE]u8 = undefined;
    for (text_fields, 0..) |field, i| {
        const value = state.doc.metadata(field[1], &buf) orelse "";
        const n = @min(value.len, MAX_VALUE - 1);
        @memcpy(state.texts[i][0..n], value[0..n]);
        state.texts[i][n] = 0;
        state.text_lens[i] = n;
        const value_z = state.texts[i][0..n :0];
        c.adw_action_row_set_subtitle(ui.cast(*c.AdwActionRow, state.text_views[i]), value_z.ptr);
        c.gtk_widget_set_visible(state.text_views[i], @intFromBool(!state.editing and n > 0));
        c.gtk_editable_set_text(ui.cast(*c.GtkEditable, state.text_edits[i]), value_z.ptr);
        c.gtk_widget_set_visible(state.text_edits[i], @intFromBool(state.editing));
    }
    for (date_fields, 0..) |field, i| {
        const date = state.doc.date(field[1]);
        var date_buf: [128]u8 = undefined;
        const shown = if (date) |d| formatDate(d, &date_buf) orelse "" else state.doc.metadata(field[1], &buf) orelse "";
        var shown_buf: [128]u8 = undefined;
        const shown_z = std.fmt.bufPrintSentinel(&shown_buf, "{s}", .{shown}, 0) catch "";
        c.adw_action_row_set_subtitle(ui.cast(*c.AdwActionRow, state.date_views[i]), shown_z.ptr);
        c.gtk_widget_set_visible(state.date_views[i], @intFromBool(!state.editing and shown.len > 0));
        state.date_edits[i].set(date);
        c.gtk_widget_set_visible(state.date_edits[i].row, @intFromBool(state.editing));
    }
    var any_text = state.editing;
    for (state.text_lens) |n| any_text = any_text or n > 0;
    c.gtk_widget_set_visible(state.content_group, @intFromBool(any_text));
    var any_date = state.editing;
    for (state.date_views) |row| any_date = any_date or c.gtk_widget_get_visible(row) != 0;
    c.gtk_widget_set_visible(state.dates_group, @intFromBool(any_date));
}

fn stateApply(state: *State) void {
    for (text_fields, 0..) |field, i| {
        const text = std.mem.span(c.gtk_editable_get_text(ui.cast(*c.GtkEditable, state.text_edits[i])));
        if (std.mem.eql(u8, text, state.texts[i][0..state.text_lens[i]])) continue;
        state.doc.setMetadata(field[1], text) catch {};
    }
    for (date_fields, 0..) |field, i| {
        if (!state.date_edits[i].changed) continue;
        const seconds = state.date_edits[i].unixTime() orelse continue;
        state.doc.setDate(field[1], seconds) catch {};
    }
}

fn findClamp(w: *c.GtkWidget) ?*c.AdwClamp {
    if (c.g_type_check_instance_is_a(@ptrCast(w), c.adw_clamp_get_type()) != 0) return ui.cast(*c.AdwClamp, w);
    var child = c.gtk_widget_get_first_child(w);
    while (child) |ch| : (child = c.gtk_widget_get_next_sibling(ch)) {
        if (findClamp(ch)) |found| return found;
    }
    return null;
}

fn setText(obj: *c.GtkWidget, text: []const u8) void {
    const dup = c.g_strndup(text.ptr, text.len);
    c.g_object_set_data_full(@ptrCast(obj), "tpz-text", dup, &c.g_free);
}

fn getText(obj: *c.GtkButton) [*:0]const u8 {
    return @ptrCast(c.g_object_get_data(@ptrCast(obj), "tpz-text").?);
}

fn fileLauncher(btn: *c.GtkButton) *c.GtkFileLauncher {
    const file = c.g_file_new_for_path(getText(btn));
    defer c.g_object_unref(file);
    return c.gtk_file_launcher_new(file).?;
}

fn onOpenWith(btn: *c.GtkButton, _: ?*anyopaque) callconv(.c) void {
    const launcher = fileLauncher(btn);
    defer c.g_object_unref(launcher);
    c.gtk_file_launcher_set_always_ask(launcher, 1);
    c.gtk_file_launcher_launch(launcher, rootWindow(btn), null, null, null);
}

fn onOpenLocation(btn: *c.GtkButton, _: ?*anyopaque) callconv(.c) void {
    ui.showInFolder(rootWindow(btn), getText(btn));
}

fn rootWindow(w: *c.GtkButton) ?*c.GtkWindow {
    return ui.cast(*c.GtkWindow, c.gtk_widget_get_root(ui.cast(*c.GtkWidget, w)) orelse return null);
}

/// Selectable value under a small title
fn addRow(g: *c.AdwPreferencesGroup, title: [*:0]const u8, value: []const u8) *c.GtkWidget {
    const row = c.adw_action_row_new();
    const pref = ui.cast(*c.AdwPreferencesRow, row);
    c.adw_preferences_row_set_title(pref, title);
    // Metadata is free text, not markup
    c.adw_preferences_row_set_use_markup(pref, 0);
    var value_buf: [1024]u8 = undefined;
    const value_z = std.fmt.bufPrintSentinel(&value_buf, "{s}", .{value}, 0) catch value_buf[0 .. value_buf.len - 1 :0];
    c.adw_action_row_set_subtitle(ui.cast(*c.AdwActionRow, row), value_z.ptr);
    c.adw_action_row_set_subtitle_selectable(ui.cast(*c.AdwActionRow, row), 1);
    c.gtk_widget_add_css_class(row, "property");
    c.adw_preferences_group_add(g, row);
    return row;
}

/// Button whose popover picks the day and time; unset until a date is given
const DateRow = struct {
    row: *c.GtkWidget,
    button: *c.GtkMenuButton,
    calendar: *c.GtkCalendar,
    spins: [3]*c.GtkSpinButton,
    has_date: bool = false,
    changed: bool = false,
    /// Set while the row updates its own widgets
    updating: bool = false,

    fn create(title: [*:0]const u8) DateRow {
        const row = c.adw_action_row_new();
        c.adw_preferences_row_set_title(ui.cast(*c.AdwPreferencesRow, row), title);

        const calendar = c.gtk_calendar_new();
        const time_box: *c.GtkBox = ui.cast(*c.GtkBox, c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 6));
        c.gtk_widget_set_halign(ui.cast(*c.GtkWidget, time_box), c.GTK_ALIGN_CENTER);
        var spins: [3]*c.GtkSpinButton = undefined;
        const limits = [_]f64{ 23, 59, 59 };
        const tips = [_][*:0]const u8{ tr("Hours"), tr("Minutes"), tr("Seconds") };
        for (&spins, limits, tips) |*spin, max, tip| {
            const w = c.gtk_spin_button_new_with_range(0, max, 1);
            c.gtk_widget_set_tooltip_text(w, tip);
            c.gtk_orientable_set_orientation(ui.cast(*c.GtkOrientable, w), c.GTK_ORIENTATION_VERTICAL);
            c.gtk_box_append(time_box, w);
            spin.* = ui.cast(*c.GtkSpinButton, w);
        }
        const now = c.gtk_button_new_with_label(tr("Now"));

        const box: *c.GtkBox = ui.cast(*c.GtkBox, c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 6));
        c.gtk_box_append(box, calendar);
        c.gtk_box_append(box, ui.cast(*c.GtkWidget, time_box));
        c.gtk_box_append(box, now);
        const popover = c.gtk_popover_new();
        c.gtk_popover_set_child(ui.cast(*c.GtkPopover, popover), ui.cast(*c.GtkWidget, box));

        const button = c.gtk_menu_button_new();
        c.gtk_menu_button_set_popover(ui.cast(*c.GtkMenuButton, button), popover);
        c.gtk_widget_set_valign(button, c.GTK_ALIGN_CENTER);
        c.adw_action_row_add_suffix(ui.cast(*c.AdwActionRow, row), button);
        c.adw_action_row_set_activatable_widget(ui.cast(*c.AdwActionRow, row), button);

        return .{
            .row = row,
            .button = ui.cast(*c.GtkMenuButton, button),
            .calendar = ui.cast(*c.GtkCalendar, calendar),
            .spins = spins,
        };
    }

    /// `self` must not move afterwards
    fn connectSignals(self: *DateRow) void {
        ui.connect(self.calendar, "day-selected", &onCalendarChanged, self);
        for (self.spins) |spin| ui.connect(spin, "value-changed", &onSpinChanged, self);
        const popover = c.gtk_menu_button_get_popover(self.button);
        const box = c.gtk_popover_get_child(popover);
        const now = c.gtk_widget_get_last_child(box).?;
        ui.connect(now, "clicked", &onNowClicked, self);
    }

    /// `date` in Unix seconds, shown in local time
    fn set(self: *DateRow, date: ?i64) void {
        self.changed = false;
        self.has_date = false;
        const d = date orelse {
            c.gtk_menu_button_set_label(self.button, tr("Not Set"));
            return;
        };
        const dt = c.g_date_time_new_from_unix_local(d) orelse return;
        defer c.g_date_time_unref(dt);
        self.setDateTime(dt);
        self.changed = false;
    }

    fn setDateTime(self: *DateRow, dt: *c.GDateTime) void {
        self.updating = true;
        defer self.updating = false;
        c.gtk_calendar_select_day(self.calendar, dt);
        c.gtk_spin_button_set_value(self.spins[0], @floatFromInt(c.g_date_time_get_hour(dt)));
        c.gtk_spin_button_set_value(self.spins[1], @floatFromInt(c.g_date_time_get_minute(dt)));
        c.gtk_spin_button_set_value(self.spins[2], @floatFromInt(c.g_date_time_get_second(dt)));
        self.has_date = true;
        self.changed = true;
        self.updateLabel();
    }

    /// Local time zone
    fn dateTime(self: *DateRow) ?*c.GDateTime {
        const day = c.gtk_calendar_get_date(self.calendar) orelse return null;
        defer c.g_date_time_unref(day);
        const tz = c.g_time_zone_new_local();
        defer c.g_time_zone_unref(tz);
        return c.g_date_time_new(
            tz,
            c.g_date_time_get_year(day),
            c.g_date_time_get_month(day),
            c.g_date_time_get_day_of_month(day),
            c.gtk_spin_button_get_value_as_int(self.spins[0]),
            c.gtk_spin_button_get_value_as_int(self.spins[1]),
            @floatFromInt(c.gtk_spin_button_get_value_as_int(self.spins[2])),
        );
    }

    /// Unix seconds
    fn unixTime(self: *DateRow) ?i64 {
        if (!self.has_date) return null;
        const dt = self.dateTime() orelse return null;
        defer c.g_date_time_unref(dt);
        return c.g_date_time_to_unix(dt);
    }

    fn updateLabel(self: *DateRow) void {
        const dt = self.dateTime() orelse return;
        defer c.g_date_time_unref(dt);
        const text = c.g_date_time_format(dt, "%Y-%m-%d %H:%M:%S") orelse return;
        defer c.g_free(text);
        c.gtk_menu_button_set_label(self.button, text);
    }

    fn edited(self: *DateRow) void {
        if (self.updating) return;
        self.has_date = true;
        self.changed = true;
        self.updateLabel();
    }

    fn onCalendarChanged(_: *c.GtkCalendar, data: ?*anyopaque) callconv(.c) void {
        ui.cast(*DateRow, data.?).edited();
    }

    fn onSpinChanged(_: *c.GtkSpinButton, data: ?*anyopaque) callconv(.c) void {
        ui.cast(*DateRow, data.?).edited();
    }

    fn onNowClicked(_: *c.GtkButton, data: ?*anyopaque) callconv(.c) void {
        const self = ui.cast(*DateRow, data.?);
        const now = c.g_date_time_new_now_local() orelse return;
        defer c.g_date_time_unref(now);
        self.setDateTime(now);
        c.gtk_menu_button_popdown(self.button);
    }
};

/// Unix `seconds` in the local time zone
fn formatDate(seconds: i64, out: []u8) ?[]const u8 {
    const local = c.g_date_time_new_from_unix_local(seconds) orelse return null;
    defer c.g_date_time_unref(local);
    // Translators: a date and time as g_date_time_format() takes it, here "20 May 2025, 13:02"
    const text = c.g_date_time_format(local, tr("%-e %B %Y, %H:%M")) orelse return null;
    defer c.g_free(text);
    const span = std.mem.span(text);
    if (span.len > out.len) return null;
    @memcpy(out[0..span.len], span);
    return out[0..span.len];
}

/// "210 × 297 mm (A4, Portrait)" from a page size in points
fn paperSize(w: f32, h: f32, out: []u8) []const u8 {
    const w_mm: u32 = @intFromFloat(@round(w / PT_PER_MM));
    const h_mm: u32 = @intFromFloat(@round(h / PT_PER_MM));
    const orientation = if (w > h) tr("Landscape") else tr("Portrait");
    const w_c: c_int = @intCast(w_mm);
    const h_c: c_int = @intCast(h_mm);
    if (Document.paperName(w, h)) |name| {
        var name_buf: [32]u8 = undefined;
        const name_z = std.fmt.bufPrintSentinel(&name_buf, "{s}", .{name}, 0) catch return "";
        // Translators: width × height, the paper's name, as "A4", and its orientation
        return i18n.print(out, tr("%d × %d mm (%s, %s)"), .{ w_c, h_c, name_z.ptr, orientation });
    }
    return i18n.print(out, tr("%d × %d mm"), .{ w_c, h_c });
}
