//! Dialogs, the form-field popover, the file monitor and the adaptive sidebar setup.

const std = @import("std");
const c = @import("c");
const ui = @import("gtk_util.zig");
const menus = @import("menus.zig");
const Document = @import("Document.zig");

const gpa = std.heap.c_allocator;

/// Watches a file and reports changes once they settle for 180 ms, e.g. while LaTeX or
/// Typst rewrites it.
pub const FileMonitor = struct {
    monitor: *c.GFileMonitor,
    timeout_id: c.guint = 0,
    on_changed: *const fn (?*anyopaque) void,
    userdata: ?*anyopaque,

    pub fn create(path: [*:0]const u8, on_changed: *const fn (?*anyopaque) void, userdata: ?*anyopaque) ?*FileMonitor {
        const file = c.g_file_new_for_path(path);
        defer c.g_object_unref(file);
        var err: ?*c.GError = null;
        const mon = c.g_file_monitor_file(file, c.G_FILE_MONITOR_NONE, null, &err) orelse {
            if (err) |e| c.g_error_free(e);
            return null;
        };
        const self = gpa.create(FileMonitor) catch {
            c.g_object_unref(mon);
            return null;
        };
        self.* = .{ .monitor = mon, .on_changed = on_changed, .userdata = userdata };
        ui.connect(mon, "changed", &onEvent, self);
        return self;
    }

    pub fn destroy(self: *FileMonitor) void {
        if (self.timeout_id != 0) _ = c.g_source_remove(self.timeout_id);
        _ = c.g_signal_handlers_disconnect_matched(self.monitor, c.G_SIGNAL_MATCH_DATA, 0, 0, null, null, self);
        _ = c.g_file_monitor_cancel(self.monitor);
        c.g_object_unref(self.monitor);
        gpa.destroy(self);
    }

    fn onEvent(_: *c.GFileMonitor, _: ?*c.GFile, _: ?*c.GFile, event: c.GFileMonitorEvent, data: ?*anyopaque) callconv(.c) void {
        const self = ui.cast(*FileMonitor, data.?);
        switch (event) {
            c.G_FILE_MONITOR_EVENT_CHANGES_DONE_HINT, c.G_FILE_MONITOR_EVENT_CREATED, c.G_FILE_MONITOR_EVENT_MOVED_IN => {},
            else => return,
        }
        if (self.timeout_id != 0) _ = c.g_source_remove(self.timeout_id);
        self.timeout_id = c.g_timeout_add(180, &onSettled, self);
    }

    fn onSettled(data: ?*anyopaque) callconv(.c) c.gboolean {
        const self = ui.cast(*FileMonitor, data.?);
        self.timeout_id = 0;
        self.on_changed(self.userdata);
        return c.G_SOURCE_REMOVE;
    }
};

fn alertDialog(heading: [*:0]const u8, body: [*:0]const u8) *c.AdwAlertDialog {
    return ui.cast(*c.AdwAlertDialog, c.adw_alert_dialog_new(heading, body));
}

fn present(dialog: anytype, parent: *c.GtkWidget) void {
    c.adw_dialog_present(ui.cast(*c.AdwDialog, dialog), parent);
}

/// Ask for the password of an encrypted PDF; `onSubmit` gets it unless the user cancels.
pub fn promptPassword(
    parent: *c.GtkWidget,
    body: [*:0]const u8,
    comptime T: type,
    target: *T,
    comptime onSubmit: fn (*T, [:0]const u8) void,
) void {
    const Prompt = struct {
        entry: *c.GtkWidget,
        target: *T,

        fn response(_: *c.AdwAlertDialog, name: [*:0]const u8, data: ?*anyopaque) callconv(.c) void {
            const self = ui.cast(*@This(), data.?);
            defer gpa.destroy(self);
            if (std.mem.orderZ(u8, name, "unlock") == .eq) {
                onSubmit(self.target, std.mem.span(c.gtk_editable_get_text(ui.cast(*c.GtkEditable, self.entry))));
            }
        }

        fn activate(_: *c.GtkWidget, data: ?*anyopaque) callconv(.c) void {
            const alert = ui.cast(*c.AdwAlertDialog, data.?);
            c.g_signal_emit_by_name(alert, "response", "unlock");
            _ = c.adw_dialog_force_close(ui.cast(*c.AdwDialog, alert));
        }
    };
    const prompt = gpa.create(Prompt) catch return;
    const alert = alertDialog("Password Required", body);
    c.adw_alert_dialog_add_response(alert, "cancel", "Cancel");
    c.adw_alert_dialog_add_response(alert, "unlock", "Unlock");
    c.adw_alert_dialog_set_response_appearance(alert, "unlock", c.ADW_RESPONSE_SUGGESTED);
    c.adw_alert_dialog_set_default_response(alert, "unlock");
    c.adw_alert_dialog_set_close_response(alert, "cancel");

    const entry = c.gtk_password_entry_new();
    c.gtk_password_entry_set_show_peek_icon(ui.cast(*c.GtkPasswordEntry, entry), 1);
    c.adw_alert_dialog_set_extra_child(alert, entry);
    prompt.* = .{ .entry = entry, .target = target };

    ui.connect(alert, "response", &Prompt.response, prompt);
    ui.connect(entry, "activate", &Prompt.activate, alert);
    present(alert, parent);
    _ = c.gtk_widget_grab_focus(entry);
}

pub const UnsavedChoice = enum { cancel, discard, save };

/// Ask whether to save the document's changes before it closes.
pub fn promptUnsavedChanges(
    parent: *c.GtkWidget,
    comptime T: type,
    target: *T,
    comptime onChoice: fn (*T, UnsavedChoice) void,
) void {
    const Handler = struct {
        fn response(_: *c.AdwAlertDialog, name: [*:0]const u8, data: ?*anyopaque) callconv(.c) void {
            const choice = std.meta.stringToEnum(UnsavedChoice, std.mem.span(name)) orelse .cancel;
            onChoice(ui.cast(*T, data.?), choice);
        }
    };
    const alert = alertDialog(
        "Save Changes?",
        "This PDF has unsaved annotations or form edits. Changes that are not saved will be permanently lost.",
    );
    c.adw_alert_dialog_add_response(alert, "discard", "Discard");
    c.adw_alert_dialog_add_response(alert, "cancel", "Cancel");
    c.adw_alert_dialog_add_response(alert, "save", "Save");
    c.adw_alert_dialog_set_response_appearance(alert, "discard", c.ADW_RESPONSE_DESTRUCTIVE);
    c.adw_alert_dialog_set_response_appearance(alert, "save", c.ADW_RESPONSE_SUGGESTED);
    c.adw_alert_dialog_set_default_response(alert, "save");
    c.adw_alert_dialog_set_close_response(alert, "cancel");
    ui.connect(alert, "response", &Handler.response, target);
    present(alert, parent);
}

/// Ask before applying the redaction marks, which removes what lies under them.
pub fn confirmRedaction(
    parent: *c.GtkWidget,
    comptime T: type,
    target: *T,
    comptime onConfirm: fn (*T) void,
) void {
    const Handler = struct {
        fn response(_: *c.AdwAlertDialog, name: [*:0]const u8, data: ?*anyopaque) callconv(.c) void {
            if (std.mem.eql(u8, std.mem.span(name), "apply")) onConfirm(ui.cast(*T, data.?));
        }
    };
    const alert = alertDialog(
        "Apply Redactions?",
        "The text, images and drawings under the marks will be removed from the document and blacked out. Once the PDF is saved, they cannot be recovered.",
    );
    c.adw_alert_dialog_add_response(alert, "cancel", "Cancel");
    c.adw_alert_dialog_add_response(alert, "apply", "Apply");
    c.adw_alert_dialog_set_response_appearance(alert, "apply", c.ADW_RESPONSE_DESTRUCTIVE);
    c.adw_alert_dialog_set_default_response(alert, "cancel");
    c.adw_alert_dialog_set_close_response(alert, "cancel");
    ui.connect(alert, "response", &Handler.response, target);
    present(alert, parent);
}

const app_version = "0.1.0";

pub fn showAbout(parent: *c.GtkWidget) void {
    const about = ui.cast(*c.AdwAboutDialog, c.adw_about_dialog_new());
    c.adw_about_dialog_set_application_name(about, "Trapezist");
    c.adw_about_dialog_set_application_icon(about, "io.arrufat.trapezist");
    c.adw_about_dialog_set_developer_name(about, "Adrià Arrufat");
    const mupdf_version = Document.mupdfVersion();
    var version_buf: [64]u8 = undefined;
    const version = std.fmt.bufPrintSentinel(&version_buf, "{s} · MuPDF {s}", .{ app_version, mupdf_version }, 0) catch app_version;
    c.adw_about_dialog_set_version(about, version.ptr);
    // Library versions for bug reports, under Troubleshooting
    var debug_buf: [256]u8 = undefined;
    const debug_info = std.fmt.bufPrintSentinel(&debug_buf, "Trapezist {s}\nMuPDF {s}\nGTK {d}.{d}.{d}\nLibadwaita {d}.{d}.{d}\n", .{
        app_version,
        mupdf_version,
        c.gtk_get_major_version(),
        c.gtk_get_minor_version(),
        c.gtk_get_micro_version(),
        c.adw_get_major_version(),
        c.adw_get_minor_version(),
        c.adw_get_micro_version(),
    }, 0) catch "";
    c.adw_about_dialog_set_debug_info(about, debug_info.ptr);
    c.adw_about_dialog_set_comments(about, "Read PDF, EPUB, XPS and comic book files; fill in and annotate PDFs.");
    c.adw_about_dialog_set_website(about, "https://github.com/arrufat/trapezist");
    c.adw_about_dialog_set_issue_url(about, "https://github.com/arrufat/trapezist/issues");
    var developers = [_:null]?[*:0]const u8{"Adrià Arrufat https://github.com/arrufat"};
    c.adw_about_dialog_set_developers(about, @ptrCast(&developers));
    c.adw_about_dialog_set_copyright(about, "© 2026 Adrià Arrufat");
    c.adw_about_dialog_set_license_type(about, c.GTK_LICENSE_AGPL_3_0);
    var built_with = [_:null]?[*:0]const u8{
        "MuPDF https://mupdf.com",
        "GTK https://gtk.org",
        "Libadwaita https://gnome.pages.gitlab.gnome.org/libadwaita/",
        "Zig https://ziglang.org",
    };
    c.adw_about_dialog_add_acknowledgement_section(about, "Built With", @ptrCast(&built_with));
    c.adw_about_dialog_add_legal_section(about, "MuPDF", "© Artifex Software, Inc.", c.GTK_LICENSE_AGPL_3_0, null);
    present(about, parent);
}

/// A file dialog titled `title` that filters for PDF documents. The caller owns it.
pub fn pdfFileDialog(title: [*:0]const u8) *c.GtkFileDialog {
    const dialog = c.gtk_file_dialog_new().?;
    c.gtk_file_dialog_set_title(dialog, title);

    const filter = c.gtk_file_filter_new();
    defer c.g_object_unref(filter);
    c.gtk_file_filter_set_name(filter, "PDF Documents");
    c.gtk_file_filter_add_mime_type(filter, "application/pdf");
    c.gtk_file_filter_add_suffix(filter, "pdf");

    const filters = c.g_list_store_new(c.gtk_file_filter_get_type());
    defer c.g_object_unref(filters);
    c.g_list_store_append(filters, filter);
    c.gtk_file_dialog_set_filters(dialog, ui.cast(*c.GListModel, filters));
    return dialog;
}

/// The formats MuPDF opens that are offered, as (MIME type, suffix)
const document_types = [_]struct { [*:0]const u8, [*:0]const u8 }{
    .{ "application/pdf", "pdf" },
    .{ "application/epub+zip", "epub" },
    .{ "application/x-mobipocket-ebook", "mobi" },
    .{ "application/x-fictionbook+xml", "fb2" },
    .{ "application/oxps", "oxps" },
    .{ "application/vnd.ms-xpsdocument", "xps" },
    .{ "application/vnd.comicbook+zip", "cbz" },
};

/// A file dialog titled `title` that filters for the documents Trapezist opens. The
/// caller owns it.
pub fn documentFileDialog(title: [*:0]const u8) *c.GtkFileDialog {
    const dialog = c.gtk_file_dialog_new().?;
    c.gtk_file_dialog_set_title(dialog, title);

    const filter = c.gtk_file_filter_new();
    defer c.g_object_unref(filter);
    c.gtk_file_filter_set_name(filter, "Documents");
    for (document_types) |t| {
        c.gtk_file_filter_add_mime_type(filter, t[0]);
        c.gtk_file_filter_add_suffix(filter, t[1]);
    }

    const filters = c.g_list_store_new(c.gtk_file_filter_get_type());
    defer c.g_object_unref(filters);
    c.g_list_store_append(filters, filter);
    c.gtk_file_dialog_set_filters(dialog, ui.cast(*c.GListModel, filters));
    return dialog;
}

/// A file dialog titled `title` that filters for images saved as `extension`
/// ("png", "jpg"). The caller owns it.
pub fn imageFileDialog(title: [*:0]const u8, extension: []const u8) *c.GtkFileDialog {
    const dialog = c.gtk_file_dialog_new().?;
    c.gtk_file_dialog_set_title(dialog, title);

    const filter = c.gtk_file_filter_new();
    defer c.g_object_unref(filter);
    const jpeg = std.mem.eql(u8, extension, "jpg");
    c.gtk_file_filter_set_name(filter, if (jpeg) "JPEG Images" else "PNG Images");
    c.gtk_file_filter_add_mime_type(filter, if (jpeg) "image/jpeg" else "image/png");

    const filters = c.g_list_store_new(c.gtk_file_filter_get_type());
    defer c.g_object_unref(filters);
    c.g_list_store_append(filters, filter);
    c.gtk_file_dialog_set_filters(dialog, ui.cast(*c.GListModel, filters));
    return dialog;
}

/// Ask where to save, with `dialog` (consumed); `onChosen` gets the path unless the user
/// cancels.
pub fn showSaveDialog(
    parent: *c.GtkWindow,
    dialog: *c.GtkFileDialog,
    initial_name: [*:0]const u8,
    comptime T: type,
    target: *T,
    comptime onChosen: fn (*T, [:0]const u8) void,
) void {
    const Handler = struct {
        fn finish(source: ?*c.GObject, res: ?*c.GAsyncResult, data: ?*anyopaque) callconv(.c) void {
            const file = c.gtk_file_dialog_save_finish(ui.cast(*c.GtkFileDialog, source.?), res, null) orelse return;
            defer c.g_object_unref(file);
            const path = c.g_file_get_path(file) orelse return;
            defer c.g_free(path);
            onChosen(ui.cast(*T, data.?), std.mem.span(path));
        }
    };
    defer c.g_object_unref(dialog);
    if (initial_name[0] != 0) c.gtk_file_dialog_set_initial_name(dialog, initial_name);
    c.gtk_file_dialog_save(dialog, parent, null, &Handler.finish, target);
}

/// A popover at (x, y) on `parent` to edit a form field's text. `onApply` gets the text on
/// Apply or Ctrl+Enter; Cancel and Esc close it.
pub fn showTextPopover(
    parent: *c.GtkWidget,
    x: f64,
    y: f64,
    title: [*:0]const u8,
    initial_text: [*:0]const u8,
    comptime T: type,
    target: *T,
    comptime onApply: fn (*T, [:0]const u8) void,
) void {
    const Popover = struct {
        popover: *c.GtkPopover,
        buffer: *c.GtkTextBuffer,
        target: *T,

        fn apply(self: *@This()) void {
            var start: c.GtkTextIter = undefined;
            var end: c.GtkTextIter = undefined;
            c.gtk_text_buffer_get_bounds(self.buffer, &start, &end);
            const text = c.gtk_text_buffer_get_text(self.buffer, &start, &end, 0);
            defer c.g_free(text);
            onApply(self.target, std.mem.span(text));
            c.gtk_popover_popdown(self.popover);
        }

        fn onApplyClicked(_: *c.GtkButton, data: ?*anyopaque) callconv(.c) void {
            ui.cast(*@This(), data.?).apply();
        }

        fn onCancelClicked(_: *c.GtkButton, data: ?*anyopaque) callconv(.c) void {
            c.gtk_popover_popdown(ui.cast(*@This(), data.?).popover);
        }

        fn onKey(_: *c.GtkEventControllerKey, keyval: c.guint, _: c.guint, state: c.GdkModifierType, data: ?*anyopaque) callconv(.c) c.gboolean {
            const self = ui.cast(*@This(), data.?);
            if (keyval == c.GDK_KEY_Escape) {
                c.gtk_popover_popdown(self.popover);
                return 1;
            }
            const enter = keyval == c.GDK_KEY_Return or keyval == c.GDK_KEY_KP_Enter;
            if (enter and state & c.GDK_CONTROL_MASK != 0) {
                self.apply();
                return 1;
            }
            return 0;
        }

        fn onClosed(_: *c.GtkPopover, data: ?*anyopaque) callconv(.c) void {
            gpa.destroy(ui.cast(*@This(), data.?));
        }
    };
    const data = gpa.create(Popover) catch return;

    const popover = c.gtk_popover_new();
    const pop = ui.cast(*c.GtkPopover, popover);
    c.gtk_widget_set_parent(popover, parent);
    c.gtk_popover_set_position(pop, c.GTK_POS_BOTTOM);
    menus.pointAt(pop, x, y);

    const vbox = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 8);
    c.gtk_widget_set_margin_top(vbox, 8);
    c.gtk_widget_set_margin_bottom(vbox, 8);
    c.gtk_widget_set_margin_start(vbox, 8);
    c.gtk_widget_set_margin_end(vbox, 8);
    const box = ui.cast(*c.GtkBox, vbox);

    if (title[0] != 0) {
        const hdr = c.gtk_label_new(title);
        c.gtk_widget_add_css_class(hdr, "heading");
        c.gtk_widget_set_halign(hdr, c.GTK_ALIGN_START);
        c.gtk_box_append(box, hdr);
    }

    const scrolled = c.gtk_scrolled_window_new();
    const sw = ui.cast(*c.GtkScrolledWindow, scrolled);
    c.gtk_scrolled_window_set_has_frame(sw, 1);
    c.gtk_scrolled_window_set_policy(sw, c.GTK_POLICY_AUTOMATIC, c.GTK_POLICY_AUTOMATIC);
    c.gtk_widget_set_size_request(scrolled, 260, 84);

    const tv = c.gtk_text_view_new();
    const view = ui.cast(*c.GtkTextView, tv);
    c.gtk_text_view_set_wrap_mode(view, c.GTK_WRAP_WORD_CHAR);
    c.gtk_text_view_set_left_margin(view, 6);
    c.gtk_text_view_set_right_margin(view, 6);
    c.gtk_text_view_set_top_margin(view, 4);
    c.gtk_text_view_set_bottom_margin(view, 4);
    const buffer = c.gtk_text_view_get_buffer(view).?;
    c.gtk_text_buffer_set_text(buffer, initial_text, -1);
    c.gtk_scrolled_window_set_child(sw, tv);
    c.gtk_box_append(box, scrolled);
    data.* = .{ .popover = pop, .buffer = buffer, .target = target };

    const key_ctrl = c.gtk_event_controller_key_new();
    ui.connect(key_ctrl, "key-pressed", &Popover.onKey, data);
    c.gtk_widget_add_controller(tv, key_ctrl);

    const btn_row = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 6);
    const row = ui.cast(*c.GtkBox, btn_row);
    const spacer = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 0);
    c.gtk_widget_set_hexpand(spacer, 1);
    c.gtk_box_append(row, spacer);

    const cancel_btn = c.gtk_button_new_with_label("Cancel");
    ui.connect(cancel_btn, "clicked", &Popover.onCancelClicked, data);
    c.gtk_box_append(row, cancel_btn);

    const apply_btn = c.gtk_button_new_with_label("Apply");
    c.gtk_widget_add_css_class(apply_btn, "suggested-action");
    c.gtk_widget_set_tooltip_text(apply_btn, "Apply (Ctrl+Enter)");
    ui.connect(apply_btn, "clicked", &Popover.onApplyClicked, data);
    c.gtk_box_append(row, apply_btn);

    c.gtk_box_append(box, btn_row);
    c.gtk_popover_set_child(pop, vbox);

    ui.connect(popover, "closed", &Popover.onClosed, data);
    menus.unparentWhenClosed(popover);
    c.gtk_popover_popup(pop);
    _ = c.gtk_widget_grab_focus(tv);
}

/// What a narrower window gives up, below `max_width_sp`
pub const NarrowTier = struct {
    max_width_sp: f64,
    /// Hidden here and in every narrower tier
    hide: []const *c.GtkWidget = &.{},
    /// Widgets given a smaller width request, as (widget, width)
    shrink: []const struct { *c.GtkWidget, c_int } = &.{},
};

/// Dock the sidebar when the window is wide and overlay it in every tier, and drop what
/// each tier hides, so the content always fits the window. `tiers` go from wide to narrow.
/// Returns the breakpoint of the narrowest tier, whose "apply" and "unapply" signals tell
/// when the window gets that narrow and wider again.
pub fn setupAdaptiveLayout(window: *c.AdwApplicationWindow, split_view: *c.AdwOverlaySplitView, tiers: []const NarrowTier) ?*c.AdwBreakpoint {
    c.adw_overlay_split_view_set_collapsed(split_view, 0);
    c.adw_overlay_split_view_set_min_sidebar_width(split_view, 260.0);
    c.adw_overlay_split_view_set_max_sidebar_width(split_view, 340.0);
    c.adw_overlay_split_view_set_sidebar_width_fraction(split_view, 0.25);

    var yes = std.mem.zeroes(c.GValue);
    _ = c.g_value_init(&yes, c.G_TYPE_BOOLEAN);
    defer c.g_value_unset(&yes);
    c.g_value_set_boolean(&yes, 1);
    var no = std.mem.zeroes(c.GValue);
    _ = c.g_value_init(&no, c.G_TYPE_BOOLEAN);
    defer c.g_value_unset(&no);

    // Only the last matching breakpoint applies, so each carries the wider tiers' setters
    var narrowest: ?*c.AdwBreakpoint = null;
    for (tiers, 0..) |tier, i| {
        const cond = c.adw_breakpoint_condition_new_length(c.ADW_BREAKPOINT_CONDITION_MAX_WIDTH, tier.max_width_sp, c.ADW_LENGTH_UNIT_SP);
        const bp = c.adw_breakpoint_new(cond);
        c.adw_breakpoint_add_setter(bp, ui.cast(*c.GObject, split_view), "collapsed", &yes);
        for (tiers[0 .. i + 1]) |wider| {
            for (wider.hide) |w| c.adw_breakpoint_add_setter(bp, ui.cast(*c.GObject, w), "visible", &no);
        }
        for (tier.shrink) |s| {
            var width = std.mem.zeroes(c.GValue);
            _ = c.g_value_init(&width, c.G_TYPE_INT);
            defer c.g_value_unset(&width);
            c.g_value_set_int(&width, s[1]);
            c.adw_breakpoint_add_setter(bp, ui.cast(*c.GObject, s[0]), "width-request", &width);
        }
        c.adw_application_window_add_breakpoint(window, bp);
        narrowest = bp;
    }
    return narrowest;
}

const Shortcut = struct {
    title: [*:0]const u8,
    /// gtk_accelerator_parse() format; alternatives separated by spaces
    accel: [*:0]const u8,
    subtitle: ?[*:0]const u8 = null,
};

const shortcut_sections = [_]struct { [*:0]const u8, []const Shortcut }{
    .{ "Document", &.{
        .{ .title = "Open", .accel = "<Control>o" },
        .{ .title = "Save", .accel = "<Control>s" },
        .{ .title = "Save As", .accel = "<Control><Shift>s" },
        .{ .title = "Print", .accel = "<Control>p" },
        .{ .title = "Properties", .accel = "<Alt>Return" },
        .{ .title = "Quit", .accel = "<Control>q <Control>w q" },
        .{ .title = "Main Menu", .accel = "F10" },
        .{ .title = "Preferences", .accel = "<Control>comma" },
        .{ .title = "Keyboard Shortcuts", .accel = "<Control>question" },
    } },
    .{ "Navigation", &.{
        .{ .title = "Scroll", .accel = "Up Down Left Right", .subtitle = "Or h, j, k and l" },
        .{ .title = "Half a Page Down", .accel = "d" },
        .{ .title = "Half a Page Up", .accel = "u" },
        .{ .title = "Screen Down", .accel = "Page_Down space f" },
        .{ .title = "Screen Up", .accel = "Page_Up <Shift>space b" },
        .{ .title = "Next Page", .accel = "n" },
        .{ .title = "Previous Page", .accel = "p" },
        .{ .title = "First Page", .accel = "Home g" },
        .{ .title = "Last Page", .accel = "End <Shift>g" },
        .{ .title = "Go to Page", .accel = "<Control>l" },
        .{ .title = "Back", .accel = "<Alt>Left bracketleft" },
        .{ .title = "Forward", .accel = "<Alt>Right bracketright" },
    } },
    .{ "Search", &.{
        .{ .title = "Find", .accel = "<Control>f slash" },
        .{ .title = "Next Match", .accel = "<Control>g F3" },
        .{ .title = "Previous Match", .accel = "<Control><Shift>g <Shift>F3 <Shift>n" },
    } },
    .{ "View", &.{
        .{ .title = "Zoom In", .accel = "<Control>plus plus" },
        .{ .title = "Zoom Out", .accel = "<Control>minus minus" },
        .{ .title = "Actual Size", .accel = "<Control>0 0" },
        .{ .title = "Fit Width", .accel = "w s" },
        .{ .title = "Fit Page", .accel = "a" },
        .{ .title = "Continuous", .accel = "c" },
        .{ .title = "Dual", .accel = "<Control>d <Shift>d" },
        .{ .title = "Dark Reading Mode", .accel = "i" },
        .{ .title = "Rotate Clockwise", .accel = "r" },
        .{ .title = "Rotate Counter-Clockwise", .accel = "<Shift>r" },
        .{ .title = "Sidebar", .accel = "<Control>b Tab" },
        .{ .title = "Headerbar", .accel = "<Control>h" },
        .{ .title = "Fullscreen", .accel = "F11" },
    } },
    .{ "Annotations", &.{
        .{ .title = "Annotation Toolbar", .accel = "e" },
        .{ .title = "Undo", .accel = "<Control>z" },
        .{ .title = "Redo", .accel = "<Control><Shift>z <Control>y" },
        .{ .title = "Copy Selected Text or Annotation", .accel = "<Control>c" },
        .{ .title = "Cut Selected Annotation", .accel = "<Control>x" },
        .{ .title = "Paste Annotation", .accel = "<Control>v", .subtitle = "At the pointer" },
        .{ .title = "Paste Annotation in Place", .accel = "<Control><Shift>v", .subtitle = "On the current page" },
        .{ .title = "Move Selected Annotation", .accel = "Up Down Left Right", .subtitle = "Shift: faster; Ctrl or Alt: by a pixel" },
        .{ .title = "Edit Selected Text", .accel = "Return" },
        .{ .title = "Delete Selected Annotation", .accel = "Delete BackSpace" },
        .{ .title = "Finish Typing or Drawing", .accel = "Escape <Control>Return" },
    } },
    .{ "Organize Pages", &.{
        .{ .title = "Organize Pages", .accel = "<Control><Shift>o" },
        .{ .title = "Select Pages", .accel = "Up Down Left Right Home End", .subtitle = "Shift: extend the selection; click with Ctrl or Shift: add to it" },
        .{ .title = "Select All Pages", .accel = "<Control>a" },
        .{ .title = "Move Pages", .accel = "", .subtitle = "Drag them between others; drop PDFs there to insert them" },
        .{ .title = "Rotate Selected Pages", .accel = "r <Shift>r" },
        .{ .title = "Delete Selected Pages", .accel = "Delete BackSpace" },
        .{ .title = "Thumbnail Size", .accel = "<Control>plus <Control>minus <Control>0" },
        .{ .title = "Open Page", .accel = "Return", .subtitle = "Or double-click it" },
        .{ .title = "Back to the Document", .accel = "Escape" },
    } },
};

pub fn showShortcuts(parent: *c.GtkWidget) void {
    const dialog = c.adw_shortcuts_dialog_new();
    for (shortcut_sections) |sec| {
        const section = c.adw_shortcuts_section_new(sec[0]);
        for (sec[1]) |s| {
            const item = c.adw_shortcuts_item_new(s.title, s.accel);
            if (s.subtitle) |sub| c.adw_shortcuts_item_set_subtitle(item, sub);
            c.adw_shortcuts_section_add(section, item);
        }
        c.adw_shortcuts_dialog_add(ui.cast(*c.AdwShortcutsDialog, dialog), section);
    }
    present(dialog, parent);
}
