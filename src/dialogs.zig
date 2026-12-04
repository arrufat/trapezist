//! Dialogs, the file monitor and the adaptive sidebar setup.

const std = @import("std");
const c = @import("c");
const ui = @import("ui.zig");
const keymap = @import("keymap.zig");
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

fn alertDialog(heading: [*:0]const u8, body: ?[*:0]const u8) *c.AdwAlertDialog {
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

        fn response(alert: *c.AdwAlertDialog, name: [*:0]const u8, data: ?*anyopaque) callconv(.c) void {
            const self = ui.cast(*@This(), data.?);
            // Enter answers and then closes, and closing answers again
            _ = c.g_signal_handlers_disconnect_matched(alert, c.G_SIGNAL_MATCH_DATA, 0, 0, null, null, self);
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

/// Ask for a line of text, starting from `text`, selected; `accept` (as "_Rename") calls
/// `onSubmit` with it, unless empty, once the dialog has closed, so what it focuses keeps
/// the focus
pub fn promptText(
    parent: *c.GtkWidget,
    heading: [*:0]const u8,
    accept: [*:0]const u8,
    text: [*:0]const u8,
    comptime T: type,
    target: *T,
    comptime onSubmit: fn (*T, [:0]const u8) void,
) void {
    const Prompt = struct {
        entry: *c.GtkWidget,
        target: *T,
        /// The text accepted, owned
        accepted: ?[:0]u8 = null,

        fn response(_: *c.AdwAlertDialog, name: [*:0]const u8, data: ?*anyopaque) callconv(.c) void {
            const self = ui.cast(*@This(), data.?);
            if (self.accepted != null or std.mem.orderZ(u8, name, "accept") != .eq) return;
            const value = std.mem.span(c.gtk_editable_get_text(ui.cast(*c.GtkEditable, self.entry)));
            if (value.len > 0) self.accepted = gpa.dupeSentinel(u8, value, 0) catch null;
        }

        fn closed(_: *c.AdwDialog, data: ?*anyopaque) callconv(.c) void {
            const self = ui.cast(*@This(), data.?);
            defer gpa.destroy(self);
            const value = self.accepted orelse return;
            defer gpa.free(value);
            onSubmit(self.target, value);
        }

        fn activate(_: *c.GtkWidget, data: ?*anyopaque) callconv(.c) void {
            const alert = ui.cast(*c.AdwAlertDialog, data.?);
            if (c.adw_alert_dialog_get_response_enabled(alert, "accept") == 0) return;
            c.g_signal_emit_by_name(alert, "response", "accept");
            _ = c.adw_dialog_force_close(ui.cast(*c.AdwDialog, alert));
        }

        fn changed(entry: *c.GtkEditable, data: ?*anyopaque) callconv(.c) void {
            const alert = ui.cast(*c.AdwAlertDialog, data.?);
            c.adw_alert_dialog_set_response_enabled(alert, "accept", @intFromBool(c.gtk_editable_get_text(entry)[0] != 0));
        }
    };
    const prompt = gpa.create(Prompt) catch return;
    const alert = alertDialog(heading, null);
    c.adw_alert_dialog_add_response(alert, "cancel", "_Cancel");
    c.adw_alert_dialog_add_response(alert, "accept", accept);
    c.adw_alert_dialog_set_response_appearance(alert, "accept", c.ADW_RESPONSE_SUGGESTED);
    c.adw_alert_dialog_set_default_response(alert, "accept");
    c.adw_alert_dialog_set_close_response(alert, "cancel");

    const entry = c.gtk_entry_new();
    c.gtk_editable_set_text(ui.cast(*c.GtkEditable, entry), text);
    c.adw_alert_dialog_set_extra_child(alert, entry);
    prompt.* = .{ .entry = entry, .target = target };

    ui.connect(alert, "response", &Prompt.response, prompt);
    ui.connect(alert, "closed", &Prompt.closed, prompt);
    ui.connect(entry, "activate", &Prompt.activate, alert);
    ui.connect(entry, "changed", &Prompt.changed, alert);
    present(alert, parent);
    _ = c.gtk_widget_grab_focus(entry);
    c.gtk_editable_select_region(ui.cast(*c.GtkEditable, entry), 0, -1);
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

const app_version = @import("build_options").version;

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

/// A MIME type, and the file suffix that also says it, if any
const FileType = struct { [*:0]const u8, ?[*:0]const u8 };

/// The formats MuPDF opens that are offered, PDF first
const document_types = [_]FileType{
    .{ "application/pdf", "pdf" },
    .{ "application/epub+zip", "epub" },
    .{ "application/x-mobipocket-ebook", "mobi" },
    .{ "application/x-fictionbook+xml", "fb2" },
    .{ "application/oxps", "oxps" },
    .{ "application/vnd.ms-xpsdocument", "xps" },
    .{ "application/vnd.comicbook+zip", "cbz" },
};

/// The images MuPDF reads
const image_types = [_]FileType{
    .{ "image/png", null },
    .{ "image/jpeg", null },
    .{ "image/gif", null },
    .{ "image/bmp", null },
    .{ "image/tiff", null },
    .{ "image/x-portable-anymap", null },
};

/// What Export writes, besides PDF
const export_types = [_]FileType{
    .{ "text/plain", "txt" },
    .{ "application/vnd.openxmlformats-officedocument.wordprocessingml.document", "docx" },
    .{ "application/vnd.oasis.opendocument.text", "odt" },
    .{ "text/html", "html" },
    .{ "application/vnd.comicbook+zip", "cbz" },
};

/// What a file dialog lists
pub const Files = enum { pdf, documents, images, png, jpeg, text, docx, odt, html, cbz };

/// A file dialog titled `title` that filters for `files`. The caller owns it.
pub fn fileDialog(title: [*:0]const u8, files: Files) *c.GtkFileDialog {
    const name: [*:0]const u8, const types: []const FileType = switch (files) {
        .pdf => .{ "PDF Documents", document_types[0..1] },
        .documents => .{ "Documents", &document_types },
        .images => .{ "Images", &image_types },
        .png => .{ "PNG Images", image_types[0..1] },
        .jpeg => .{ "JPEG Images", image_types[1..2] },
        .text => .{ "Text Files", export_types[0..1] },
        .docx => .{ "Word Documents", export_types[1..2] },
        .odt => .{ "OpenDocument Text", export_types[2..3] },
        .html => .{ "Web Pages", export_types[3..4] },
        .cbz => .{ "Comic Books", export_types[4..5] },
    };
    const filter = c.gtk_file_filter_new();
    defer c.g_object_unref(filter);
    c.gtk_file_filter_set_name(filter, name);
    for (types) |t| {
        c.gtk_file_filter_add_mime_type(filter, t[0]);
        if (t[1]) |suffix| c.gtk_file_filter_add_suffix(filter, suffix);
    }
    const filters = c.g_list_store_new(c.gtk_file_filter_get_type());
    defer c.g_object_unref(filters);
    c.g_list_store_append(filters, filter);

    const dialog = c.gtk_file_dialog_new().?;
    c.gtk_file_dialog_set_title(dialog, title);
    c.gtk_file_dialog_set_filters(dialog, ui.cast(*c.GListModel, filters));
    return dialog;
}

/// A file dialog's callback, which hands `onChosen` the path of the file chosen with
/// `finish`, unless the user cancelled
fn ChosenPath(comptime finish: anytype, comptime T: type, comptime onChosen: fn (*T, [:0]const u8) void) type {
    return struct {
        fn cb(source: ?*c.GObject, res: ?*c.GAsyncResult, data: ?*anyopaque) callconv(.c) void {
            const file = finish(ui.cast(*c.GtkFileDialog, source.?), res, null) orelse return;
            defer c.g_object_unref(file);
            const path = c.g_file_get_path(file) orelse return;
            defer c.g_free(path);
            onChosen(ui.cast(*T, data.?), std.mem.span(path));
        }
    };
}

/// Ask for a file to open, with `dialog` (consumed); `onChosen` gets its path unless the
/// user cancels.
pub fn showOpenDialog(
    parent: *c.GtkWindow,
    dialog: *c.GtkFileDialog,
    comptime T: type,
    target: *T,
    comptime onChosen: fn (*T, [:0]const u8) void,
) void {
    defer c.g_object_unref(dialog);
    c.gtk_file_dialog_open(dialog, parent, null, &ChosenPath(c.gtk_file_dialog_open_finish, T, onChosen).cb, target);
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
    defer c.g_object_unref(dialog);
    if (initial_name[0] != 0) c.gtk_file_dialog_set_initial_name(dialog, initial_name);
    c.gtk_file_dialog_save(dialog, parent, null, &ChosenPath(c.gtk_file_dialog_save_finish, T, onChosen).cb, target);
}

/// Ask for a folder, with `dialog` (consumed); `onChosen` gets its path unless the user
/// cancels.
pub fn showFolderDialog(
    parent: *c.GtkWindow,
    dialog: *c.GtkFileDialog,
    comptime T: type,
    target: *T,
    comptime onChosen: fn (*T, [:0]const u8) void,
) void {
    defer c.g_object_unref(dialog);
    c.gtk_file_dialog_select_folder(dialog, parent, null, &ChosenPath(c.gtk_file_dialog_select_folder_finish, T, onChosen).cb, target);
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

pub fn showShortcuts(parent: *c.GtkWidget) void {
    const dialog = c.adw_shortcuts_dialog_new();
    for (keymap.shortcut_sections) |sec| {
        const section = c.adw_shortcuts_section_new(sec[0]);
        for (sec[1]) |s| {
            const item = c.adw_shortcuts_item_new(s.title, s.accel.ptr);
            if (s.subtitle) |sub| c.adw_shortcuts_item_set_subtitle(item, sub);
            c.adw_shortcuts_section_add(section, item);
        }
        c.adw_shortcuts_dialog_add(ui.cast(*c.AdwShortcutsDialog, dialog), section);
    }
    present(dialog, parent);
}
