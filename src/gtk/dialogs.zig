//! Dialogs, the file monitor and the adaptive sidebar setup. Headings, bodies and titles
//! passed in come translated.

const std = @import("std");
const c = @import("c");
const secret = @import("core").secret;
const ui = @import("ui.zig");
const keymap = @import("keymap.zig");
const i18n = @import("i18n.zig");
const tr = i18n.tr;

const gpa = std.heap.c_allocator;

/// Reports file changes once they settle for 180 ms, e.g. while LaTeX rewrites it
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
        ui.removeSource(&self.timeout_id);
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
        ui.removeSource(&self.timeout_id);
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

pub const AlertResponse = struct {
    id: [*:0]const u8,
    label: [*:0]const u8,
    appearance: c.AdwResponseAppearance = c.ADW_RESPONSE_DEFAULT,
};

pub const AlertOptions = struct {
    heading: [*:0]const u8,
    body: ?[*:0]const u8 = null,
    extra_child: ?*c.GtkWidget = null,
    responses: []const AlertResponse,
    default_response: ?[*:0]const u8 = null,
    close_response: [*:0]const u8 = "cancel",
    prefer_wide_layout: bool = false,
};

/// Present an AdwAlertDialog via `adw_alert_dialog_choose`; `onResponse` runs once on choice or close,
/// and is skipped if `parent` is destroyed while the alert is open.
pub fn alert(
    parent: ?*c.GtkWidget,
    opts: AlertOptions,
    comptime T: type,
    target: *T,
    comptime onResponse: fn (*T, [:0]const u8) void,
) *c.AdwAlertDialog {
    const Ctx = struct {
        target: *T,
        parent: ?*c.GtkWidget,
        cancellable: *c.GCancellable,
        destroy_id: c.gulong = 0,

        fn onParentDestroy(_: *c.GtkWidget, data: ?*anyopaque) callconv(.c) void {
            const ctx = ui.cast(*@This(), data.?);
            ctx.parent = null;
            ctx.destroy_id = 0;
            c.g_cancellable_cancel(ctx.cancellable);
        }

        fn onAlertChosen(source: ?*c.GObject, res: ?*c.GAsyncResult, data: ?*anyopaque) callconv(.c) void {
            const ctx = ui.cast(*@This(), data.?);
            const id = c.adw_alert_dialog_choose_finish(ui.cast(*c.AdwAlertDialog, source.?), res);
            const cancelled = c.g_cancellable_is_cancelled(ctx.cancellable) != 0;
            if (ctx.parent) |p| {
                if (ctx.destroy_id != 0) c.g_signal_handler_disconnect(ui.cast(*c.GObject, p), ctx.destroy_id);
            }
            c.g_object_unref(ctx.cancellable);
            const t = ctx.target;
            gpa.destroy(ctx);
            if (!cancelled) onResponse(t, std.mem.span(id));
        }
    };
    const dialog = alertDialog(opts.heading, opts.body);
    if (opts.extra_child) |child| c.adw_alert_dialog_set_extra_child(dialog, child);
    for (opts.responses) |r| {
        c.adw_alert_dialog_add_response(dialog, r.id, r.label);
        if (r.appearance != c.ADW_RESPONSE_DEFAULT) c.adw_alert_dialog_set_response_appearance(dialog, r.id, r.appearance);
    }
    if (opts.default_response) |d| c.adw_alert_dialog_set_default_response(dialog, d);
    c.adw_alert_dialog_set_close_response(dialog, opts.close_response);
    if (opts.prefer_wide_layout) c.adw_alert_dialog_set_prefer_wide_layout(dialog, 1);
    const ctx = gpa.create(Ctx) catch {
        // Out of memory: still shown, but its response goes unheard
        c.adw_alert_dialog_choose(dialog, parent, null, null, null);
        return dialog;
    };
    ctx.* = .{ .target = target, .parent = parent, .cancellable = c.g_cancellable_new().? };
    if (parent) |p| ctx.destroy_id = c.g_signal_connect_data(ui.cast(*c.GObject, p), "destroy", @ptrCast(&Ctx.onParentDestroy), ctx, null, 0);
    c.adw_alert_dialog_choose(dialog, parent, ctx.cancellable, &Ctx.onAlertChosen, ctx);
    return dialog;
}

/// Modal error/info alert with a single Close button.
pub fn showMessage(parent: *c.GtkWidget, heading: [*:0]const u8, body: [*:0]const u8) void {
    const dlg = alertDialog(heading, body);
    c.adw_alert_dialog_add_response(dlg, "close", tr("_Close"));
    present(dlg, parent);
}

/// Ask for a document's password, saying why in `body`
pub fn promptPassword(
    parent: *c.GtkWidget,
    body: [*:0]const u8,
    comptime T: type,
    target: *T,
    comptime onSubmit: fn (*T, [:0]const u8) void,
) void {
    prompt(parent, .{ .heading = tr("Password Required"), .body = body, .accept = tr("_Unlock"), .password = true }, T, target, onSubmit, null);
}

/// As `promptPassword`, `onCancel` running if it's dismissed with no password given
pub fn promptPasswordCancelable(
    parent: *c.GtkWidget,
    body: [*:0]const u8,
    comptime T: type,
    target: *T,
    comptime onSubmit: fn (*T, [:0]const u8) void,
    comptime onCancel: fn (*T) void,
) void {
    prompt(parent, .{ .heading = tr("Password Required"), .body = body, .accept = tr("_Unlock"), .password = true }, T, target, onSubmit, onCancel);
}

/// `onSubmit` runs after the dialog closes, so focus changes it makes stick; never with
/// empty text
pub fn promptText(
    parent: *c.GtkWidget,
    heading: [*:0]const u8,
    accept: [*:0]const u8,
    text: [*:0]const u8,
    comptime T: type,
    target: *T,
    comptime onSubmit: fn (*T, [:0]const u8) void,
) void {
    prompt(parent, .{ .heading = heading, .accept = accept, .text = text }, T, target, onSubmit, null);
}

/// As `promptText`, with `body` under the heading
pub fn promptTextAbout(
    parent: *c.GtkWidget,
    heading: [*:0]const u8,
    body: [*:0]const u8,
    accept: [*:0]const u8,
    comptime T: type,
    target: *T,
    comptime onSubmit: fn (*T, [:0]const u8) void,
) void {
    prompt(parent, .{ .heading = heading, .body = body, .accept = accept }, T, target, onSubmit, null);
}

const Prompt = struct {
    heading: [*:0]const u8,
    body: ?[*:0]const u8 = null,
    accept: [*:0]const u8,
    text: [*:0]const u8 = "",
    password: bool = false,
};

fn prompt(
    parent: *c.GtkWidget,
    p: Prompt,
    comptime T: type,
    target: *T,
    comptime onSubmit: fn (*T, [:0]const u8) void,
    comptime onCancel: ?fn (*T) void,
) void {
    const State = struct {
        entry: *c.GtkWidget,
        target: *T,
        /// Owned
        accepted: ?[:0]u8 = null,
        responded: bool = false,
        /// Without animations, "closed" comes before "response"
        is_closed: bool = false,
        settled: bool = false,

        fn response(_: *c.AdwAlertDialog, name: [*:0]const u8, data: ?*anyopaque) callconv(.c) void {
            const self = ui.cast(*@This(), data.?);
            if (self.responded) return;
            self.responded = true;
            if (std.mem.orderZ(u8, name, "accept") == .eq) {
                const value = std.mem.span(c.gtk_editable_get_text(ui.cast(*c.GtkEditable, self.entry)));
                if (value.len > 0) self.accepted = gpa.dupeSentinel(u8, value, 0) catch null;
            }
            if (self.is_closed) self.settle();
        }

        fn closed(_: *c.AdwDialog, data: ?*anyopaque) callconv(.c) void {
            const self = ui.cast(*@This(), data.?);
            self.is_closed = true;
            if (self.responded) self.settle();
        }

        fn settle(self: *@This()) void {
            if (self.settled) return;
            self.settled = true;
            if (self.accepted) |value| {
                self.accepted = null;
                defer secret.free(gpa, @as(?[:0]u8, value));
                onSubmit(self.target, value);
            } else if (onCancel) |cancel| {
                cancel(self.target);
            }
        }

        /// With the dialog, as either signal may come last
        fn free(data: ?*anyopaque) callconv(.c) void {
            const self = ui.cast(*@This(), data.?);
            secret.free(gpa, self.accepted);
            gpa.destroy(self);
        }

        fn activate(_: *c.GtkWidget, data: ?*anyopaque) callconv(.c) void {
            const dlg = ui.cast(*c.AdwAlertDialog, data.?);
            if (c.adw_alert_dialog_get_response_enabled(dlg, "accept") == 0) return;
            c.g_signal_emit_by_name(dlg, "response", "accept");
            _ = c.adw_dialog_force_close(ui.cast(*c.AdwDialog, dlg));
        }

        fn changed(entry: *c.GtkEditable, data: ?*anyopaque) callconv(.c) void {
            const dlg = ui.cast(*c.AdwAlertDialog, data.?);
            c.adw_alert_dialog_set_response_enabled(dlg, "accept", @intFromBool(c.gtk_editable_get_text(entry)[0] != 0));
        }
    };
    const state = gpa.create(State) catch return;
    const dlg = alertDialog(p.heading, p.body);
    c.adw_alert_dialog_add_response(dlg, "cancel", tr("_Cancel"));
    c.adw_alert_dialog_add_response(dlg, "accept", p.accept);
    c.adw_alert_dialog_set_response_appearance(dlg, "accept", c.ADW_RESPONSE_SUGGESTED);
    c.adw_alert_dialog_set_default_response(dlg, "accept");
    c.adw_alert_dialog_set_close_response(dlg, "cancel");

    const entry = if (p.password) entry: {
        const e = c.gtk_password_entry_new();
        c.gtk_password_entry_set_show_peek_icon(ui.cast(*c.GtkPasswordEntry, e), 1);
        break :entry e;
    } else c.gtk_entry_new();
    c.gtk_editable_set_text(ui.cast(*c.GtkEditable, entry), p.text);
    c.adw_alert_dialog_set_response_enabled(dlg, "accept", @intFromBool(p.text[0] != 0));
    c.adw_alert_dialog_set_extra_child(dlg, entry);
    state.* = .{ .entry = entry, .target = target };

    c.g_object_set_data_full(ui.cast(*c.GObject, dlg), "tpz-prompt", state, &State.free);
    ui.connect(dlg, "response", &State.response, state);
    ui.connect(dlg, "closed", &State.closed, state);
    ui.connect(entry, "activate", &State.activate, dlg);
    ui.connect(entry, "changed", &State.changed, dlg);
    present(dlg, parent);
    _ = c.gtk_widget_grab_focus(entry);
    c.gtk_editable_select_region(ui.cast(*c.GtkEditable, entry), 0, -1);
}

pub const UnsavedChoice = enum { cancel, discard, save };

pub const UnsavedDocument = struct {
    name: []const u8,
    path: ?[]const u8 = null,
};

/// Prompt to save or discard unsaved documents. For `.save`, `onChoice` receives per-document check states (borrowed).
pub fn promptUnsavedChanges(
    parent: *c.GtkWidget,
    docs: []const UnsavedDocument,
    comptime T: type,
    target: *T,
    comptime onChoice: fn (*T, UnsavedChoice, []const bool) void,
) void {
    const State = struct {
        target: *T,
        choice: UnsavedChoice = .cancel,
        checked: ?[]bool = null,
        responded: bool = false,
        /// Without animations, "closed" comes before "response"
        is_closed: bool = false,
        settled: bool = false,

        fn response(dlg: *c.AdwAlertDialog, name: [*:0]const u8, data: ?*anyopaque) callconv(.c) void {
            const self = ui.cast(*@This(), data.?);
            if (self.responded) return;
            self.responded = true;
            self.choice = std.meta.stringToEnum(UnsavedChoice, std.mem.span(name)) orelse .cancel;
            const list = ui.cast(*c.GtkWidget, c.adw_alert_dialog_get_extra_child(dlg));
            var count: usize = 0;
            var row = c.gtk_widget_get_first_child(list);
            while (row) |r| : (row = c.gtk_widget_get_next_sibling(r)) count += 1;
            if (std.heap.c_allocator.alloc(bool, count)) |checked| {
                var i: usize = 0;
                row = c.gtk_widget_get_first_child(list);
                while (row) |r| : (row = c.gtk_widget_get_next_sibling(r)) {
                    checked[i] = rowChecked(r);
                    i += 1;
                }
                self.checked = checked;
            } else |_| {
                self.choice = .cancel;
            }
            if (self.is_closed) self.settle();
        }

        fn closed(_: *c.AdwDialog, data: ?*anyopaque) callconv(.c) void {
            const self = ui.cast(*@This(), data.?);
            self.is_closed = true;
            if (self.responded) self.settle();
        }

        fn settle(self: *@This()) void {
            if (self.settled) return;
            self.settled = true;
            onChoice(self.target, self.choice, self.checked orelse &.{});
        }

        /// With the dialog, as either signal may come last
        fn free(data: ?*anyopaque) callconv(.c) void {
            const self = ui.cast(*@This(), data.?);
            if (self.checked) |c_slice| std.heap.c_allocator.free(c_slice);
            std.heap.c_allocator.destroy(self);
        }

        fn rowChecked(row: *c.GtkWidget) bool {
            const check = c.g_object_get_data(ui.cast(*c.GObject, row), "tpz-check") orelse return false;
            return c.gtk_check_button_get_active(ui.cast(*c.GtkCheckButton, check)) != 0;
        }

        fn toggled(_: *c.GtkCheckButton, data: ?*anyopaque) callconv(.c) void {
            const dlg = ui.cast(*c.AdwAlertDialog, data.?);
            const list = ui.cast(*c.GtkWidget, c.adw_alert_dialog_get_extra_child(dlg));
            var any = false;
            var row = c.gtk_widget_get_first_child(list);
            while (row) |r| : (row = c.gtk_widget_get_next_sibling(r)) any = any or rowChecked(r);
            c.adw_alert_dialog_set_response_enabled(dlg, "save", @intFromBool(any));
        }
    };
    const state = std.heap.c_allocator.create(State) catch {
        onChoice(target, .cancel, &.{});
        return;
    };
    state.* = .{ .target = target };
    const several = docs.len > 1;
    const dlg = alertDialog(tr("Save Changes?"), if (several)
        tr("Open documents contain unsaved changes. Changes which are not saved will be permanently lost.")
    else
        tr("The document has unsaved changes. Changes which are not saved will be permanently lost."));
    c.adw_alert_dialog_add_response(dlg, "cancel", tr("_Cancel"));
    c.adw_alert_dialog_add_response(dlg, "discard", if (several) tr("_Discard All") else tr("_Discard"));
    c.adw_alert_dialog_add_response(dlg, "save", tr("_Save"));
    c.adw_alert_dialog_set_response_appearance(dlg, "discard", c.ADW_RESPONSE_DESTRUCTIVE);
    c.adw_alert_dialog_set_response_appearance(dlg, "save", c.ADW_RESPONSE_SUGGESTED);
    c.adw_alert_dialog_set_default_response(dlg, "save");
    c.adw_alert_dialog_set_close_response(dlg, "cancel");

    const list = c.gtk_list_box_new();
    c.gtk_list_box_set_selection_mode(ui.cast(*c.GtkListBox, list), c.GTK_SELECTION_NONE);
    c.gtk_widget_add_css_class(list, "boxed-list");
    for (docs) |doc| {
        const row = c.adw_action_row_new();
        var title_buf: [256]u8 = undefined;
        const title = ui.copyZTrunc(&title_buf, doc.name);
        c.adw_preferences_row_set_title(ui.cast(*c.AdwPreferencesRow, row), title.ptr);
        c.adw_preferences_row_set_use_markup(ui.cast(*c.AdwPreferencesRow, row), 0);
        if (doc.path) |path| {
            var dir_buf: [1024]u8 = undefined;
            if (folderForDisplay(&dir_buf, path)) |dir| c.adw_action_row_set_subtitle(ui.cast(*c.AdwActionRow, row), dir.ptr);
        }
        const check = c.gtk_check_button_new();
        c.gtk_check_button_set_active(ui.cast(*c.GtkCheckButton, check), 1);
        c.gtk_widget_set_valign(check, c.GTK_ALIGN_CENTER);
        c.adw_action_row_add_prefix(ui.cast(*c.AdwActionRow, row), check);
        c.adw_action_row_set_activatable_widget(ui.cast(*c.AdwActionRow, row), check);
        c.g_object_set_data(ui.cast(*c.GObject, row), "tpz-check", check);
        ui.connect(check, "toggled", &State.toggled, dlg);
        c.gtk_list_box_append(ui.cast(*c.GtkListBox, list), row);
    }
    c.adw_alert_dialog_set_extra_child(dlg, list);
    c.adw_alert_dialog_set_prefer_wide_layout(dlg, 1);
    c.g_object_set_data_full(ui.cast(*c.GObject, dlg), "tpz-unsaved", state, &State.free);
    ui.connect(dlg, "response", &State.response, state);
    ui.connect(dlg, "closed", &State.closed, state);
    present(dlg, parent);
}

/// Parent directory of `path` with home abbreviated to `~`, or null if it does not fit in `buf`.
pub fn folderForDisplay(buf: []u8, path: []const u8) ?[:0]const u8 {
    const dir = std.Io.Dir.path.dirname(path) orelse return null;
    return ui.abbreviateHome(buf, dir, std.mem.span(c.g_get_home_dir())) orelse ui.copyZ(buf, dir);
}

/// Confirm destructive redaction application.
pub fn confirmRedaction(
    parent: *c.GtkWidget,
    comptime T: type,
    target: *T,
    comptime onConfirm: fn (*T) void,
) void {
    confirmDestructive(
        parent,
        tr("Apply Redactions?"),
        tr("Everything under the marks is removed. Once saved, it can't be recovered."),
        tr("_Apply"),
        T,
        target,
        onConfirm,
    );
}

/// Destructive confirmation alert (Cancel is default).
pub fn confirmDestructive(
    parent: *c.GtkWidget,
    heading: [*:0]const u8,
    body: [*:0]const u8,
    action: [*:0]const u8,
    comptime T: type,
    target: *T,
    comptime onConfirm: fn (*T) void,
) void {
    ask(parent, heading, body, action, c.ADW_RESPONSE_DESTRUCTIVE, "cancel", T, target, onConfirm, null);
}

/// Suggested confirmation alert (`action` is default); calls `onConfirm` or `onCancel`.
pub fn confirm(
    parent: *c.GtkWidget,
    heading: [*:0]const u8,
    body: [*:0]const u8,
    action: [*:0]const u8,
    comptime T: type,
    target: *T,
    comptime onConfirm: fn (*T) void,
    comptime onCancel: fn (*T) void,
) void {
    ask(parent, heading, body, action, c.ADW_RESPONSE_SUGGESTED, "confirm", T, target, onConfirm, onCancel);
}

fn ask(
    parent: *c.GtkWidget,
    heading: [*:0]const u8,
    body: [*:0]const u8,
    action: [*:0]const u8,
    appearance: c.AdwResponseAppearance,
    default: [*:0]const u8,
    comptime T: type,
    target: *T,
    comptime onConfirm: fn (*T) void,
    comptime onCancel: ?fn (*T) void,
) void {
    const Handler = struct {
        fn done(t: *T, id: [:0]const u8) void {
            if (std.mem.eql(u8, id, "confirm"))
                onConfirm(t)
            else if (onCancel) |f| f(t);
        }
    };
    _ = alert(parent, .{
        .heading = heading,
        .body = body,
        .responses = &.{
            .{ .id = "cancel", .label = tr("_Cancel") },
            .{ .id = "confirm", .label = action, .appearance = appearance },
        },
        .default_response = default,
    }, T, target, Handler.done);
}

const app_version = @import("build_options").version;

pub fn showAbout(parent: *c.GtkWidget) void {
    const about = ui.cast(*c.AdwAboutDialog, c.adw_about_dialog_new());
    c.adw_about_dialog_set_application_name(about, "Trapezist");
    c.adw_about_dialog_set_application_icon(about, @import("App.zig").app_id);
    c.adw_about_dialog_set_developer_name(about, "Adrià Arrufat");
    const mupdf_version = @import("core").mupdf.version;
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
    c.adw_about_dialog_set_comments(about, tr("Read and edit PDFs and ebooks"));
    // Translators: your names, one per line, with an optional email or website, as
    // "Name <email>" or "Name https://example.org"
    c.adw_about_dialog_set_translator_credits(about, tr("translator-credits"));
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
    c.adw_about_dialog_add_acknowledgement_section(about, tr("Built With"), @ptrCast(&built_with));
    c.adw_about_dialog_add_legal_section(about, "MuPDF", "© Artifex Software, Inc.", c.GTK_LICENSE_AGPL_3_0, null);
    present(about, parent);
}

/// MIME type and optional suffix
const FileType = struct { [*:0]const u8, ?[*:0]const u8 };

/// PDF first
const document_types = [_]FileType{
    .{ "application/pdf", "pdf" },
    .{ "application/epub+zip", "epub" },
    .{ "application/x-mobipocket-ebook", "mobi" },
    .{ "application/x-fictionbook+xml", "fb2" },
    .{ "application/oxps", "oxps" },
    .{ "application/vnd.ms-xpsdocument", "xps" },
    .{ "application/vnd.comicbook+zip", "cbz" },
};

/// Named as a document the app opens, by its extension
pub fn isDocumentName(name: []const u8) bool {
    const ext = std.Io.Dir.path.extension(name);
    if (ext.len < 2) return false;
    for (document_types) |t| {
        if (std.ascii.eqlIgnoreCase(ext[1..], std.mem.span(t[1].?))) return true;
    }
    return false;
}

const image_types = [_]FileType{
    .{ "image/png", null },
    .{ "image/jpeg", null },
    .{ "image/gif", null },
    .{ "image/bmp", null },
    .{ "image/tiff", null },
    .{ "image/x-portable-anymap", null },
};

/// Export formats besides PDF
const export_types = [_]FileType{
    .{ "text/plain", "txt" },
    .{ "application/vnd.openxmlformats-officedocument.wordprocessingml.document", "docx" },
    .{ "application/vnd.oasis.opendocument.text", "odt" },
    .{ "text/html", "html" },
    .{ "application/vnd.comicbook+zip", "cbz" },
    .{ "image/svg+xml", "svg" },
    .{ "text/csv", "csv" },
};

const certificate_types = [_]FileType{
    .{ "application/x-pkcs12", "p12" },
    .{ "application/x-pkcs12", "pfx" },
};

/// Shared libraries, as PKCS#11 modules are
const module_types = [_]FileType{
    .{ "application/x-sharedlib", "so" },
    .{ "application/x-msdownload", "dll" },
    .{ "application/x-mach-binary", "dylib" },
};

const form_data_types = [_]FileType{
    .{ "application/vnd.fdf", "fdf" },
    .{ "application/vnd.adobe.xfdf", "xfdf" },
};

pub const Files = enum { pdf, documents, images, png, jpeg, text, docx, odt, html, cbz, svg, csv, form_data, certificates, modules };

/// Caller owns the dialog
pub fn fileDialog(title: [*:0]const u8, files: Files) *c.GtkFileDialog {
    const name: [*:0]const u8, const types: []const FileType = switch (files) {
        .pdf => .{ tr("PDF Documents"), document_types[0..1] },
        .documents => .{ tr("Documents"), &document_types },
        .images => .{ tr("Images"), &image_types },
        .png => .{ tr("PNG Images"), image_types[0..1] },
        .jpeg => .{ tr("JPEG Images"), image_types[1..2] },
        .text => .{ tr("Text Files"), export_types[0..1] },
        .docx => .{ tr("Word Documents"), export_types[1..2] },
        .odt => .{ tr("OpenDocument Text"), export_types[2..3] },
        .html => .{ tr("Web Pages"), export_types[3..4] },
        .cbz => .{ tr("Comic Books"), export_types[4..5] },
        .svg => .{ tr("SVG Images"), export_types[5..6] },
        .csv => .{ tr("CSV Files"), export_types[6..7] },
        .form_data => .{ tr("Form Data (FDF, XFDF)"), &form_data_types },
        .certificates => .{ tr("Certificates (.p12, .pfx)"), &certificate_types },
        .modules => .{ tr("PKCS#11 Modules"), &module_types },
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

/// File dialog callback. `onChosen(target, path)` is skipped on cancel, unless its path
/// is optional: then it is called with null, for a target to let go of
fn ChosenPath(comptime finish: anytype, comptime T: type, comptime onChosen: anytype) type {
    const always = @typeInfo(@TypeOf(onChosen)).@"fn".param_types[1].? == ?[:0]const u8;
    return struct {
        fn cb(source: ?*c.GObject, res: ?*c.GAsyncResult, data: ?*anyopaque) callconv(.c) void {
            const target = ui.cast(*T, data.?);
            const file = finish(ui.cast(*c.GtkFileDialog, source.?), res, null) orelse return none(target);
            defer c.g_object_unref(file);
            const path = c.g_file_get_path(file) orelse return none(target);
            defer c.g_free(path);
            onChosen(target, std.mem.span(path));
        }

        fn none(target: *T) void {
            if (always) onChosen(target, null);
        }
    };
}

/// Consumes `dialog`
pub fn showOpenDialog(
    parent: *c.GtkWindow,
    dialog: *c.GtkFileDialog,
    comptime T: type,
    target: *T,
    /// fn (*T, [:0]const u8) void, or with an optional path to hear of a cancel
    comptime onChosen: anytype,
) void {
    defer c.g_object_unref(dialog);
    c.gtk_file_dialog_open(dialog, parent, null, &ChosenPath(c.gtk_file_dialog_open_finish, T, onChosen).cb, target);
}

/// Consumes `dialog`; skips `onChosen` on cancel or when no local paths are chosen
pub fn showOpenMultipleDialog(
    parent: *c.GtkWindow,
    dialog: *c.GtkFileDialog,
    comptime T: type,
    target: *T,
    comptime onChosen: fn (*T, []const [:0]const u8) void,
) void {
    const Handler = struct {
        fn cb(source: ?*c.GObject, res: ?*c.GAsyncResult, data: ?*anyopaque) callconv(.c) void {
            const list = c.gtk_file_dialog_open_multiple_finish(ui.cast(*c.GtkFileDialog, source.?), res, null) orelse return;
            defer c.g_object_unref(list);
            const n = c.g_list_model_get_n_items(list);
            if (n == 0) return;
            var paths: std.ArrayList([:0]const u8) = .empty;
            defer {
                for (paths.items) |p| gpa.free(p);
                paths.deinit(gpa);
            }
            for (0..n) |i| {
                const item = c.g_list_model_get_item(list, @intCast(i)) orelse continue;
                defer c.g_object_unref(item);
                const raw = c.g_file_get_path(ui.cast(*c.GFile, item)) orelse continue;
                defer c.g_free(raw);
                const dup = gpa.dupeSentinel(u8, std.mem.span(raw), 0) catch continue;
                paths.append(gpa, dup) catch {
                    gpa.free(dup);
                    continue;
                };
            }
            if (paths.items.len == 0) return;
            onChosen(ui.cast(*T, data.?), paths.items);
        }
    };
    defer c.g_object_unref(dialog);
    c.gtk_file_dialog_open_multiple(dialog, parent, null, &Handler.cb, target);
}

/// Consumes `dialog`
pub fn showSaveDialog(
    parent: *c.GtkWindow,
    dialog: *c.GtkFileDialog,
    initial_name: [*:0]const u8,
    comptime T: type,
    target: *T,
    /// As `showOpenDialog`'s
    comptime onChosen: anytype,
) void {
    defer c.g_object_unref(dialog);
    if (initial_name[0] != 0) c.gtk_file_dialog_set_initial_name(dialog, initial_name);
    c.gtk_file_dialog_save(dialog, parent, null, &ChosenPath(c.gtk_file_dialog_save_finish, T, onChosen).cb, target);
}

pub fn showFolderDialog(
    parent: *c.GtkWindow,
    title: ?[*:0]const u8,
    comptime T: type,
    target: *T,
    comptime onChosen: fn (*T, [:0]const u8) void,
) void {
    const dialog = c.gtk_file_dialog_new().?;
    defer c.g_object_unref(dialog);
    if (title) |t| c.gtk_file_dialog_set_title(dialog, t);
    c.gtk_file_dialog_select_folder(dialog, parent, null, &ChosenPath(c.gtk_file_dialog_select_folder_finish, T, onChosen).cb, target);
}

pub const NarrowTier = struct {
    max_width_sp: f64,
    /// Also hidden in narrower tiers
    hide: []const *c.GtkWidget = &.{},
    /// Hidden in wider ones, shown in this and narrower tiers
    show: []const *c.GtkWidget = &.{},
};

/// Overlay the sidebar and hide widgets per tier, `tiers` from wide to narrow, each a
/// breakpoint of `window`
pub fn setupAdaptiveLayout(window: *c.AdwApplicationWindow, split_view: *c.AdwOverlaySplitView, tiers: []const NarrowTier) void {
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
    for (tiers, 0..) |tier, i| {
        const cond = c.adw_breakpoint_condition_new_length(c.ADW_BREAKPOINT_CONDITION_MAX_WIDTH, tier.max_width_sp, c.ADW_LENGTH_UNIT_SP);
        const bp = c.adw_breakpoint_new(cond);
        c.adw_breakpoint_add_setter(bp, ui.cast(*c.GObject, split_view), "collapsed", &yes);
        for (tiers[0 .. i + 1]) |wider| {
            for (wider.hide) |w| c.adw_breakpoint_add_setter(bp, ui.cast(*c.GObject, w), "visible", &no);
            for (wider.show) |w| c.adw_breakpoint_add_setter(bp, ui.cast(*c.GObject, w), "visible", &yes);
        }
        c.adw_application_window_add_breakpoint(window, bp);
    }
}

pub fn showShortcuts(parent: *c.GtkWidget) void {
    const dialog = c.adw_shortcuts_dialog_new();
    for (keymap.shortcut_sections) |sec| {
        const section = c.adw_shortcuts_section_new(tr(sec[0]));
        for (sec[1]) |s| {
            const item = c.adw_shortcuts_item_new(tr(s.title), s.accel.ptr);
            if (s.subtitle) |sub| c.adw_shortcuts_item_set_subtitle(item, tr(sub));
            c.adw_shortcuts_section_add(section, item);
        }
        c.adw_shortcuts_dialog_add(ui.cast(*c.AdwShortcutsDialog, dialog), section);
    }
    present(dialog, parent);
}
