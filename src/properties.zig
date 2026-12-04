//! The document properties dialog (Alt+Return), as in GNOME Papers: the document's
//! metadata, its format, and the file it was opened from, and a PDF's fonts. A PDF's
//! metadata can be edited, as in pdftag.

const std = @import("std");
const c = @import("c");
const ui = @import("gtk_util.zig");
const decorations = @import("decorations.zig");
const Document = @import("Document.zig");

const PT_PER_MM: f32 = 72.0 / 25.4;

/// Called after the metadata was edited: the document has unsaved changes
pub const ChangedFn = *const fn (userdata: ?*anyopaque) void;

/// The metadata fields, in Papers' order: row title and MuPDF key
const text_fields = [_]struct { [*:0]const u8, [*:0]const u8 }{
    .{ "Title", "info:Title" },
    .{ "Subject", "info:Subject" },
    .{ "Author", "info:Author" },
    .{ "Keywords", "info:Keywords" },
    .{ "Producer", "info:Producer" },
    .{ "Creator", "info:Creator" },
};
const date_fields = [_]struct { [*:0]const u8, [*:0]const u8 }{
    .{ "Created", "info:CreationDate" },
    .{ "Modified", "info:ModDate" },
};

const MAX_VALUE = 1024;

/// The dialog's state, freed when it closes
const State = struct {
    allocator: std.mem.Allocator,
    doc: *Document,
    on_changed: ChangedFn,
    userdata: ?*anyopaque,
    editing: bool = false,
    /// Read-only rows, shown when not editing and the field has a value
    text_views: [text_fields.len]*c.GtkWidget,
    /// Editable rows, shown when editing
    text_edits: [text_fields.len]*c.GtkWidget,
    date_views: [date_fields.len]*c.GtkWidget,
    date_edits: [date_fields.len]DateRow,
    /// The values as last read from the document
    texts: [text_fields.len][MAX_VALUE]u8 = undefined,
    text_lens: [text_fields.len]usize = @splat(0),
    /// The Content and Date & Time groups, hidden when they would show nothing
    content_group: *c.GtkWidget = undefined,
    dates_group: *c.GtkWidget = undefined,
    /// For "Copied" toasts
    toasts: *c.AdwToastOverlay = undefined,
    /// The Edit toggle, for the Document page only
    edit_btn: ?*c.GtkWidget = null,
    /// The Fonts page, filled the first time it is shown
    fonts_page: ?*c.AdwPreferencesPage = null,

    const reload = stateReload;
    const apply = stateApply;
};

/// Show the properties of `doc`, opened from `path`, over `parent`. A PDF's metadata can be
/// edited, with the header bar's Edit toggle, as in pdftag; `on_changed` hears of edits.
/// The window must close before `doc` does: closing applies pending edits.
pub fn show(
    allocator: std.mem.Allocator,
    parent: *c.GtkWidget,
    doc: *Document,
    path: []const u8,
    on_changed: ChangedFn,
    userdata: ?*anyopaque,
) ?*c.GtkWindow {
    const state = allocator.create(State) catch return null;
    state.* = .{
        .allocator = allocator,
        .doc = doc,
        .on_changed = on_changed,
        .userdata = userdata,
        .text_views = undefined,
        .text_edits = undefined,
        .date_views = undefined,
        .date_edits = undefined,
    };

    const page = ui.cast(*c.AdwPreferencesPage, c.adw_preferences_page_new());
    var buf: [MAX_VALUE]u8 = undefined;
    state.toasts = ui.cast(*c.AdwToastOverlay, c.adw_toast_overlay_new());

    // The file, as in Papers, with buttons to open it elsewhere or show it in its folder
    const file = group(page, "File");
    const actions = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 6);
    const file_actions = [_]struct { [*:0]const u8, [*:0]const u8, *const fn (*c.GtkButton, ?*anyopaque) callconv(.c) void }{
        .{ "adw-external-link-symbolic", "Open With…", &onOpenWith },
        .{ "folder-open-symbolic", "Open File Location", &onOpenLocation },
    };
    for (file_actions) |a| {
        const btn = c.gtk_button_new_from_icon_name(a[0]);
        c.gtk_widget_set_tooltip_text(btn, a[1]);
        c.gtk_widget_add_css_class(btn, "flat");
        setText(btn, path);
        ui.connect(btn, "clicked", a[2], null);
        c.gtk_box_append(ui.cast(*c.GtkBox, actions), btn);
    }
    c.adw_preferences_group_set_header_suffix(file, actions);
    const dir = std.fs.path.dirname(path) orelse "/";
    copyRow(state, file, "Name", std.fs.path.basename(path), std.fs.path.basename(path), "Copy Name");
    copyRow(state, file, "Folder", std.fs.path.basename(dir), dir, "Copy Folder Path");
    copyRow(state, file, "Path", path, path, "Copy Path");
    if (fileSize(path)) |size| {
        const text = c.g_format_size(size);
        defer c.g_free(text);
        _ = addRow(file, "Size", std.mem.span(text));
    }

    // The metadata, shown when set and all of it when editing
    const content = group(page, "Content");
    state.content_group = ui.cast(*c.GtkWidget, content);
    for (text_fields, 0..) |field, i| {
        state.text_views[i] = addRow(content, field[0], "");
        state.text_edits[i] = entryRow(content, field[0]);
    }
    const dates = group(page, "Date &amp; Time");
    state.dates_group = ui.cast(*c.GtkWidget, dates);
    for (date_fields, 0..) |field, i| {
        state.date_views[i] = addRow(dates, field[0], "");
        state.date_edits[i] = DateRow.create(field[0]);
        c.adw_preferences_group_add(dates, state.date_edits[i].row);
    }
    for (&state.date_edits) |*d| d.connectSignals();
    state.reload();

    const format = group(page, "Format");
    if (doc.metadata("format", &buf)) |value| _ = addRow(format, "Format", value);
    var count_buf: [32]u8 = undefined;
    _ = addRow(format, "Pages", std.fmt.bufPrint(&count_buf, "{d}", .{doc.pageCount()}) catch "?");
    if (doc.isPdf()) _ = addRow(format, "Optimized", if (doc.isLinearized()) "Yes" else "No");
    if (doc.metadata("encryption", &buf)) |value| _ = addRow(format, "Security", value);
    if (doc.pageCount() > 0) {
        var size_buf: [96]u8 = undefined;
        const sz = doc.page_sizes[0];
        _ = addRow(format, "Paper Size", paperSize(sz.width, sz.height, &size_buf));
    }
    if (doc.isPdf()) _ = addRow(format, "Contains JavaScript", if (doc.hasJavaScript()) "Yes" else "No");

    const header = c.adw_header_bar_new();
    if (doc.isPdf()) {
        const edit_btn = c.gtk_toggle_button_new();
        c.gtk_button_set_icon_name(ui.cast(*c.GtkButton, edit_btn), "document-edit-symbolic");
        c.gtk_widget_set_tooltip_text(edit_btn, "Edit Metadata");
        ui.connect(edit_btn, "toggled", &onEditToggled, state);
        c.adw_header_bar_pack_start(ui.cast(*c.AdwHeaderBar, header), edit_btn);
        state.edit_btn = edit_btn;
    }
    const view = ui.cast(*c.AdwToolbarView, c.adw_toolbar_view_new());
    c.adw_toolbar_view_add_top_bar(view, header);
    widen(page);
    if (doc.isPdf()) {
        // Document and Fonts pages, switched in the header, as in Papers
        const stack = ui.cast(*c.AdwViewStack, c.adw_view_stack_new());
        _ = c.adw_view_stack_add_titled_with_icon(stack, ui.cast(*c.GtkWidget, page), "document", "Document", "document-properties-symbolic");
        const fonts_page = ui.cast(*c.AdwPreferencesPage, c.adw_preferences_page_new());
        widen(fonts_page);
        state.fonts_page = fonts_page;
        _ = c.adw_view_stack_add_titled_with_icon(stack, ui.cast(*c.GtkWidget, fonts_page), "fonts", "Fonts", "font-x-generic-symbolic");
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

    // A window of its own rather than an AdwDialog, so it can be resized; modal and
    // attached to the document's window, and Escape closes it, as a dialog
    const win = ui.cast(*c.GtkWindow, c.adw_window_new());
    c.gtk_window_set_title(win, "Properties");
    c.gtk_window_set_default_size(win, 480, 640);
    c.gtk_window_set_transient_for(win, ui.cast(*c.GtkWindow, parent));
    c.gtk_window_set_modal(win, 1);
    c.gtk_window_set_destroy_with_parent(win, 1);
    c.adw_window_set_content(ui.cast(*c.AdwWindow, win), ui.cast(*c.GtkWidget, view));
    c.gtk_widget_add_css_class(ui.cast(*c.GtkWidget, win), "tpz-properties");
    decorations.setup(win);
    const shortcuts = c.gtk_shortcut_controller_new();
    c.gtk_shortcut_controller_add_shortcut(
        ui.cast(*c.GtkShortcutController, shortcuts),
        c.gtk_shortcut_new(c.gtk_keyval_trigger_new(c.GDK_KEY_Escape, 0), c.gtk_named_action_new("window.close")),
    );
    c.gtk_widget_add_controller(ui.cast(*c.GtkWidget, win), shortcuts);
    ui.connect(win, "close-request", &onCloseRequest, state);
    // Freed with the window, which a closing parent destroys without closing it
    ui.connect(win, "destroy", &onDestroy, state);
    c.gtk_window_present(win);
    return win;
}

fn onPageChanged(stack: *c.AdwViewStack, _: ?*c.GParamSpec, data: ?*anyopaque) callconv(.c) void {
    const state = ui.cast(*State, data.?);
    const name = std.mem.span(c.adw_view_stack_get_visible_child_name(stack) orelse return);
    const on_fonts = std.mem.eql(u8, name, "fonts");
    if (state.edit_btn) |btn| c.gtk_widget_set_visible(btn, @intFromBool(!on_fonts));
    if (on_fonts) if (state.fonts_page) |page| {
        state.fonts_page = null;
        fillFonts(page, state.doc);
    };
}

/// The fonts of `doc`, with a line saying whether any may show differently elsewhere
fn fillFonts(page: *c.AdwPreferencesPage, doc: *Document) void {
    const fonts = doc.fonts(doc.allocator) catch {
        c.adw_preferences_page_set_description(page, "The fonts could not be read.");
        return;
    };
    defer doc.allocator.free(fonts);

    var portable = true;
    for (fonts) |f| {
        if (f.embedded == 0 and f.standard == 0) portable = false;
    }
    c.adw_preferences_page_set_description(page, if (fonts.len == 0)
        "This document uses no fonts."
    else if (portable)
        "All fonts are either standard or embedded."
    else
        "Some fonts are neither standard nor embedded, and may look different elsewhere.");
    if (fonts.len == 0) return;

    const g = group(page, null);
    for (fonts) |*f| {
        const row = c.adw_action_row_new();
        const pref = ui.cast(*c.AdwPreferencesRow, row);
        c.adw_preferences_row_set_use_markup(pref, 0);
        c.adw_preferences_row_set_title(pref, &f.name);
        const embedding = if (f.subset != 0)
            "Embedded subset"
        else if (f.embedded != 0)
            "Embedded"
        else if (f.standard != 0)
            "Not embedded, standard"
        else
            "Not embedded";
        var buf: [256]u8 = undefined;
        const details = std.fmt.bufPrintSentinel(&buf, "{s}\nEncoding: {s}\n{s}", .{
            std.mem.sliceTo(&f.type, 0), std.mem.sliceTo(&f.encoding, 0), embedding,
        }, 0) catch continue;
        c.adw_action_row_set_subtitle(ui.cast(*c.AdwActionRow, row), details.ptr);
        c.adw_action_row_set_subtitle_selectable(ui.cast(*c.AdwActionRow, row), 1);
        c.adw_preferences_group_add(g, row);
    }
}

/// The page clamps its groups to 600 px; let them fill the window instead, so a larger
/// window shows long values in full
fn widen(page: *c.AdwPreferencesPage) void {
    if (findClamp(ui.cast(*c.GtkWidget, page))) |clamp| {
        c.adw_clamp_set_maximum_size(clamp, std.math.maxInt(c_int));
        c.adw_clamp_set_tightening_threshold(clamp, std.math.maxInt(c_int));
    }
}

fn onEditToggled(btn: *c.GtkToggleButton, data: ?*anyopaque) callconv(.c) void {
    const state = ui.cast(*State, data.?);
    const on = c.gtk_toggle_button_get_active(btn) != 0;
    // Leaving edit mode applies the edits
    if (!on) state.apply();
    state.editing = on;
    state.reload();
}

fn onCloseRequest(_: *c.GtkWindow, data: ?*anyopaque) callconv(.c) c.gboolean {
    const state = ui.cast(*State, data.?);
    if (state.editing) state.apply();
    state.editing = false;
    return 0;
}

fn onDestroy(_: *c.GtkWidget, data: ?*anyopaque) callconv(.c) void {
    const state = ui.cast(*State, data.?);
    state.allocator.destroy(state);
}

/// An editable row with a button to clear it, without the row's pencil (the header's
/// Edit toggle says the rows are editable)
fn entryRow(g: *c.AdwPreferencesGroup, title: [*:0]const u8) *c.GtkWidget {
    const row = c.adw_entry_row_new();
    c.adw_preferences_row_set_title(ui.cast(*c.AdwPreferencesRow, row), title);
    const clear = c.gtk_button_new_from_icon_name("edit-clear-symbolic");
    c.gtk_widget_add_css_class(clear, "flat");
    c.gtk_widget_set_valign(clear, c.GTK_ALIGN_CENTER);
    c.gtk_widget_set_tooltip_text(clear, "Clear");
    ui.connect(clear, "clicked", &onClearClicked, row);
    c.adw_entry_row_add_suffix(ui.cast(*c.AdwEntryRow, row), clear);
    c.adw_preferences_group_add(g, row);
    return row;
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
        const raw = state.doc.metadata(field[1], &buf);
        const date = if (raw) |r| Document.parsePdfDate(r) else null;
        var date_buf: [128]u8 = undefined;
        const shown = if (raw) |r| formatDate(r, &date_buf) orelse r else "";
        var shown_buf: [128]u8 = undefined;
        const shown_z = std.fmt.bufPrintSentinel(&shown_buf, "{s}", .{shown}, 0) catch "";
        c.adw_action_row_set_subtitle(ui.cast(*c.AdwActionRow, state.date_views[i]), shown_z.ptr);
        c.gtk_widget_set_visible(state.date_views[i], @intFromBool(!state.editing and shown.len > 0));
        state.date_edits[i].set(date);
        c.gtk_widget_set_visible(state.date_edits[i].row, @intFromBool(state.editing));
    }
    // A group with no rows to show would be a lone title
    var any_text = state.editing;
    for (state.text_lens) |n| any_text = any_text or n > 0;
    c.gtk_widget_set_visible(state.content_group, @intFromBool(any_text));
    var any_date = state.editing;
    for (state.date_views) |row| any_date = any_date or c.gtk_widget_get_visible(row) != 0;
    c.gtk_widget_set_visible(state.dates_group, @intFromBool(any_date));
}

/// Write the edited fields that changed into the document
fn stateApply(state: *State) void {
    var changed = false;
    for (text_fields, 0..) |field, i| {
        const text = std.mem.span(c.gtk_editable_get_text(ui.cast(*c.GtkEditable, state.text_edits[i])));
        if (std.mem.eql(u8, text, state.texts[i][0..state.text_lens[i]])) continue;
        state.doc.setMetadata(field[1], text) catch continue;
        changed = true;
    }
    for (date_fields, 0..) |field, i| {
        if (!state.date_edits[i].changed) continue;
        const date = state.date_edits[i].pdfDate() orelse continue;
        var buf: [32]u8 = undefined;
        const text = Document.formatPdfDate(date, &buf) catch continue;
        state.doc.setMetadata(field[1], text) catch continue;
        changed = true;
    }
    if (changed) state.on_changed(state.userdata);
}

fn findClamp(w: *c.GtkWidget) ?*c.AdwClamp {
    if (c.g_type_check_instance_is_a(@ptrCast(w), c.adw_clamp_get_type()) != 0) return ui.cast(*c.AdwClamp, w);
    var child = c.gtk_widget_get_first_child(w);
    while (child) |ch| : (child = c.gtk_widget_get_next_sibling(ch)) {
        if (findClamp(ch)) |found| return found;
    }
    return null;
}

/// A row, as `addRow`, with a button copying `copy` to the clipboard
fn copyRow(state: *State, g: *c.AdwPreferencesGroup, title: [*:0]const u8, value: []const u8, copy: []const u8, tip: [*:0]const u8) void {
    const row = addRow(g, title, value);
    const btn = c.gtk_button_new_from_icon_name("edit-copy-symbolic");
    c.gtk_widget_set_tooltip_text(btn, tip);
    c.gtk_widget_set_valign(btn, c.GTK_ALIGN_CENTER);
    c.gtk_widget_add_css_class(btn, "flat");
    setText(btn, copy);
    ui.connect(btn, "clicked", &onCopyClicked, state);
    c.adw_action_row_add_suffix(ui.cast(*c.AdwActionRow, row), btn);
}

/// Keep `text` on `obj`, for its handlers
fn setText(obj: *c.GtkWidget, text: []const u8) void {
    const dup = c.g_strndup(text.ptr, text.len);
    c.g_object_set_data_full(@ptrCast(obj), "tpz-text", dup, &c.g_free);
}

fn getText(obj: *c.GtkButton) [*:0]const u8 {
    return @ptrCast(c.g_object_get_data(@ptrCast(obj), "tpz-text").?);
}

fn onCopyClicked(btn: *c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    const state = ui.cast(*State, data.?);
    ui.setClipboardText(ui.cast(*c.GtkWidget, btn), getText(btn));
    c.adw_toast_overlay_add_toast(state.toasts, c.adw_toast_new("Copied to clipboard"));
}

/// A launcher for the file `btn` holds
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
    const launcher = fileLauncher(btn);
    defer c.g_object_unref(launcher);
    c.gtk_file_launcher_open_containing_folder(launcher, rootWindow(btn), null, null, null);
}

fn rootWindow(w: *c.GtkButton) ?*c.GtkWindow {
    return ui.cast(*c.GtkWindow, c.gtk_widget_get_root(ui.cast(*c.GtkWidget, w)) orelse return null);
}

fn group(page: *c.AdwPreferencesPage, title: ?[*:0]const u8) *c.AdwPreferencesGroup {
    const g = ui.cast(*c.AdwPreferencesGroup, c.adw_preferences_group_new());
    if (title) |t| c.adw_preferences_group_set_title(g, t);
    c.adw_preferences_page_add(page, g);
    return g;
}

/// A row with the value under a small title, selectable for copying, as Papers shows them
fn addRow(g: *c.AdwPreferencesGroup, title: [*:0]const u8, value: []const u8) *c.GtkWidget {
    const row = c.adw_action_row_new();
    const pref = ui.cast(*c.AdwPreferencesRow, row);
    c.adw_preferences_row_set_title(pref, title);
    // Metadata is free text: shown as is, not as markup
    c.adw_preferences_row_set_use_markup(pref, 0);
    var value_buf: [1024]u8 = undefined;
    const value_z = std.fmt.bufPrintSentinel(&value_buf, "{s}", .{value}, 0) catch value_buf[0 .. value_buf.len - 1 :0];
    c.adw_action_row_set_subtitle(ui.cast(*c.AdwActionRow, row), value_z.ptr);
    c.adw_action_row_set_subtitle_selectable(ui.cast(*c.AdwActionRow, row), 1);
    c.gtk_widget_add_css_class(row, "property");
    c.adw_preferences_group_add(g, row);
    return row;
}

/// A date as a row with a button showing it, whose popover picks the day and time, as in
/// pdftag. Unset until a date is given, by the document or by hand.
const DateRow = struct {
    row: *c.GtkWidget,
    button: *c.GtkMenuButton,
    calendar: *c.GtkCalendar,
    spins: [3]*c.GtkSpinButton,
    /// Whether the row holds a date
    has_date: bool = false,
    /// Whether the date was changed by hand
    changed: bool = false,
    /// Set while the row itself changes its widgets
    updating: bool = false,

    fn create(title: [*:0]const u8) DateRow {
        const row = c.adw_action_row_new();
        c.adw_preferences_row_set_title(ui.cast(*c.AdwPreferencesRow, row), title);

        const calendar = c.gtk_calendar_new();
        const time_box: *c.GtkBox = ui.cast(*c.GtkBox, c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 6));
        c.gtk_widget_set_halign(ui.cast(*c.GtkWidget, time_box), c.GTK_ALIGN_CENTER);
        var spins: [3]*c.GtkSpinButton = undefined;
        const limits = [_]f64{ 23, 59, 59 };
        const tips = [_][*:0]const u8{ "Hours", "Minutes", "Seconds" };
        for (&spins, limits, tips) |*spin, max, tip| {
            const w = c.gtk_spin_button_new_with_range(0, max, 1);
            c.gtk_widget_set_tooltip_text(w, tip);
            c.gtk_orientable_set_orientation(ui.cast(*c.GtkOrientable, w), c.GTK_ORIENTATION_VERTICAL);
            c.gtk_box_append(time_box, w);
            spin.* = ui.cast(*c.GtkSpinButton, w);
        }
        const now = c.gtk_button_new_with_label("Now");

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

    /// Connect the row's widgets; `self` must stay where it is from now on
    fn connectSignals(self: *DateRow) void {
        ui.connect(self.calendar, "day-selected", &onCalendarChanged, self);
        for (self.spins) |spin| ui.connect(spin, "value-changed", &onSpinChanged, self);
        const popover = c.gtk_menu_button_get_popover(self.button);
        const box = c.gtk_popover_get_child(popover);
        const now = c.gtk_widget_get_last_child(box).?;
        ui.connect(now, "clicked", &onNowClicked, self);
    }

    /// Show `date`, in local time, or no date
    fn set(self: *DateRow, date: ?Document.PdfDate) void {
        self.changed = false;
        self.has_date = false;
        const d = date orelse {
            c.gtk_menu_button_set_label(self.button, "Not Set");
            return;
        };
        const dt = toDateTime(d) orelse return;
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

    /// The chosen date and time, in the local time zone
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

    fn pdfDate(self: *DateRow) ?Document.PdfDate {
        if (!self.has_date) return null;
        const dt = self.dateTime() orelse return null;
        defer c.g_date_time_unref(dt);
        const offset_min: i16 = @intCast(@divTrunc(c.g_date_time_get_utc_offset(dt), std.time.us_per_min));
        return .{
            .year = @intCast(c.g_date_time_get_year(dt)),
            .month = @intCast(c.g_date_time_get_month(dt)),
            .day = @intCast(c.g_date_time_get_day_of_month(dt)),
            .hour = @intCast(c.g_date_time_get_hour(dt)),
            .minute = @intCast(c.g_date_time_get_minute(dt)),
            .second = @intCast(c.g_date_time_get_second(dt)),
            .utc_offset_min = offset_min,
        };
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

/// `d` as a date and time in the local time zone
fn toDateTime(d: Document.PdfDate) ?*c.GDateTime {
    const tz = if (d.utc_offset_min) |off| c.g_time_zone_new_offset(@as(i32, off) * 60) else c.g_time_zone_new_local();
    defer c.g_time_zone_unref(tz);
    const dt = c.g_date_time_new(tz, d.year, d.month, d.day, d.hour, d.minute, @floatFromInt(d.second)) orelse return null;
    defer c.g_date_time_unref(dt);
    return c.g_date_time_to_local(dt);
}

/// A PDF date in the local time zone, or null if it isn't one
fn formatDate(raw: []const u8, out: []u8) ?[]const u8 {
    const d = Document.parsePdfDate(raw) orelse return null;
    const local = toDateTime(d) orelse return null;
    defer c.g_date_time_unref(local);
    // The day, month and year as words, and a 24-hour time: "20 May 2025, 13:02"
    const text = c.g_date_time_format(local, "%-e %B %Y, %H:%M") orelse return null;
    defer c.g_free(text);
    const span = std.mem.span(text);
    if (span.len > out.len) return null;
    @memcpy(out[0..span.len], span);
    return out[0..span.len];
}

/// "210 × 297 mm (A4, Portrait)", from the size of a page in points
fn paperSize(w: f32, h: f32, out: []u8) []const u8 {
    const w_mm: u32 = @intFromFloat(@round(w / PT_PER_MM));
    const h_mm: u32 = @intFromFloat(@round(h / PT_PER_MM));
    const orientation = if (w > h) "Landscape" else "Portrait";
    if (Document.paperName(w, h)) |name| {
        return std.fmt.bufPrint(out, "{d} × {d} mm ({s}, {s})", .{ w_mm, h_mm, name, orientation }) catch "";
    }
    return std.fmt.bufPrint(out, "{d} × {d} mm", .{ w_mm, h_mm }) catch "";
}

fn fileSize(path: []const u8) ?u64 {
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path_z = std.fmt.bufPrintSentinel(&path_buf, "{s}", .{path}, 0) catch return null;
    const file = c.g_file_new_for_path(path_z.ptr) orelse return null;
    defer c.g_object_unref(file);
    const info = c.g_file_query_info(file, "standard::size", c.G_FILE_QUERY_INFO_NONE, null, null) orelse return null;
    defer c.g_object_unref(info);
    return @intCast(c.g_file_info_get_size(info));
}
