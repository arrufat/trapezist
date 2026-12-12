//! Sign with Certificate: a key and certificate from a PKCS#12 file (.p12, .pfx) sign the
//! document, in a box placed where the context menu opened or in a signature field the
//! document has, and the signed copy is saved
//! as a new file, then opened. The password is never kept; the file's path is.
const std = @import("std");
const c = @import("c");
const core = @import("core");
const Document = core.Document;
const signing = core.signing;
const Window = @import("../Window.zig");
const rows = @import("../rows.zig");
const ui = @import("../ui.zig");
const dialogs = @import("../dialogs.zig");
const settings = @import("../settings.zig");
const signatures = @import("../signatures.zig");
const i18n = @import("../i18n.zig");
const tr = i18n.tr;

const gpa = std.heap.c_allocator;

/// The signature's box, in points: room for a name and three lines of details
const box_size: Document.SelectionRect = .{ .x0 = 0, .y0 = 0, .x1 = 220, .y1 = 70 };

/// What signing needs, past the dialog
const Job = struct {
    window: *Window,
    /// The document the dialog opened on, which may close meanwhile
    doc: *Document,
    page: usize,
    target: Document.SignTarget,
    cert: signing.Certificate,
    holder: [:0]u8,
    image_path: ?[:0]u8,
    reason: [:0]u8,
    location: [:0]u8,
    lock_fields: bool,

    fn deinit(job: *Job) void {
        job.cert.deinit();
        gpa.free(job.holder);
        if (job.image_path) |p| gpa.free(p);
        gpa.free(job.reason);
        gpa.free(job.location);
        gpa.destroy(job);
    }
};

const State = struct {
    window: *Window,
    doc: *Document,
    page: usize,
    target: Document.SignTarget,
    alert: *c.AdwAlertDialog,
    file_row: *c.AdwActionRow,
    password: *c.GtkEditable,
    /// Whose the certificate is, or why it can't sign
    status: *c.AdwActionRow,
    /// Saved handwritten signatures, newest first, and the one to show, if any
    saved: [][:0]u8 = &.{},
    chosen: ?usize = null,
    reason: *c.AdwEntryRow,
    location: *c.AdwEntryRow,
    /// With form fields only
    lock: ?*c.AdwSwitchRow = null,
    /// The PKCS#12 file chosen
    path: ?[:0]u8 = null,
    /// Unlocked and fit to sign with
    cert: ?signing.Certificate = null,
    holder: ?[:0]u8 = null,

    fn dropCert(state: *State) void {
        if (state.cert) |cert| cert.deinit();
        if (state.holder) |h| gpa.free(h);
        state.cert = null;
        state.holder = null;
        c.adw_alert_dialog_set_response_enabled(state.alert, "sign", 0);
    }
};

/// Ask for a certificate to sign page `page` of the window's document with, at `at`
pub fn show(window: *Window, page: usize, at: core.geometry.PointPt) void {
    if (page >= window.layout.page_sizes_pt.len) return;
    present(window, page, .{ .rect = (Document.SelectionRect{
        .x0 = at.x,
        .y0 = at.y,
        .x1 = at.x + box_size.x1,
        .y1 = at.y + box_size.y1,
    }).shiftedOnto(window.layout.page_sizes_pt[page]) });
}

/// Ask for a certificate to sign signature field `obj_num` on page `page` with
pub fn showField(window: *Window, page: usize, obj_num: i32) void {
    present(window, page, .{ .field = obj_num });
}

/// Ask for a certificate to sign the document with, shown on no page
pub fn showInvisible(window: *Window) void {
    present(window, 0, .invisible);
}

fn present(window: *Window, page: usize, target: Document.SignTarget) void {
    if (comptime !signing.available) return;
    const doc = window.doc orelse return;

    const saved: [*:0]const u8 = if (doc.hasUnsavedChanges())
        tr("The signed copy is saved as a new file, with the changes not yet saved here.")
    else
        tr("The signed copy is saved as a new file.");
    var body_buf: [512]u8 = undefined;
    const body: [*:0]const u8 = if (target == .invisible)
        // Translators: two sentences, the second of which says how the signed copy is saved
        i18n.print(&body_buf, tr("The signature shows on no page; apps list it with the document's signatures. %s"), .{saved}).ptr
    else
        saved;
    const alert = ui.cast(*c.AdwAlertDialog, c.adw_alert_dialog_new(tr("Sign with Certificate"), body));
    c.adw_alert_dialog_add_response(alert, "cancel", tr("_Cancel"));
    c.adw_alert_dialog_add_response(alert, "sign", tr("_Sign…"));
    c.adw_alert_dialog_set_response_appearance(alert, "sign", c.ADW_RESPONSE_SUGGESTED);
    c.adw_alert_dialog_set_response_enabled(alert, "sign", 0);
    c.adw_alert_dialog_set_close_response(alert, "cancel");

    const box = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 18);
    const cert_group = ui.cast(*c.AdwPreferencesGroup, c.adw_preferences_group_new());
    c.gtk_box_append(ui.cast(*c.GtkBox, box), ui.cast(*c.GtkWidget, cert_group));
    const file = rows.buttonRow(cert_group, tr("Certificate File"), tr("_Choose…"));
    c.gtk_button_set_use_underline(ui.cast(*c.GtkButton, file.button), 1);
    const password = rows.passwordRow(cert_group, tr("Password"));
    c.adw_entry_row_set_show_apply_button(ui.cast(*c.AdwEntryRow, password), 1);
    const status = ui.cast(*c.AdwActionRow, c.adw_action_row_new());
    c.gtk_widget_set_visible(ui.cast(*c.GtkWidget, status), 0);
    c.adw_preferences_group_add(cert_group, ui.cast(*c.GtkWidget, status));

    const state = gpa.create(State) catch return;
    state.* = .{
        .window = window,
        .doc = doc,
        .page = page,
        .target = target,
        .alert = alert,
        .file_row = file.row,
        .password = password,
        .status = status,
        .reason = undefined,
        .location = undefined,
    };
    // Freed with the dialog, as "closed" may come before "response"
    c.g_object_set_data_full(ui.cast(*c.GObject, alert), "tpz-state", state, &freeState);

    // Nothing shows of an invisible one
    if (target != .invisible) state.saved = signatures.list(gpa);
    if (state.saved.len > 0) c.gtk_box_append(ui.cast(*c.GtkBox, box), handwritten(state));

    const look = ui.cast(*c.AdwPreferencesGroup, c.adw_preferences_group_new());
    c.adw_preferences_group_set_title(look, tr("Signature"));
    c.gtk_box_append(ui.cast(*c.GtkBox, box), ui.cast(*c.GtkWidget, look));
    // Translators: why the document is signed, as "Approval"
    state.reason = rows.entryRow(look, tr("Reason"), "");
    // Translators: where the document is signed, as a city
    state.location = rows.entryRow(look, tr("Location"), "");
    // A field of the document's locks what it says itself
    if (target != .field and doc.hasFormFields()) state.lock = rows.switchRow(look, tr("Lock Form Fields"), tr("The fields can't be changed after signing"), false);

    c.adw_alert_dialog_set_extra_child(alert, box);
    ui.connect(file.button, "clicked", &onChooseClicked, state);
    ui.connect(password, "apply", &onPasswordApplied, state);
    ui.connect(alert, "response", &onResponse, state);
    c.adw_dialog_present(ui.cast(*c.AdwDialog, alert), ui.cast(*c.GtkWidget, window.window));

    if (settings.certificatePath()) |last| setFile(state, last);
}

/// Use the PKCS#12 file at `path`, unlocking it at once if it has no password
fn setFile(state: *State, path: [:0]const u8) void {
    state.dropCert();
    const copy = gpa.dupeSentinel(u8, path, 0) catch return;
    if (state.path) |old| gpa.free(old);
    state.path = copy;
    const name = c.g_path_get_basename(copy.ptr);
    defer c.g_free(name);
    c.adw_action_row_set_subtitle(state.file_row, name);
    c.gtk_editable_set_text(state.password, "");
    c.gtk_widget_set_visible(ui.cast(*c.GtkWidget, state.status), 0);
    unlock(state, "", true);
    if (state.cert == null) _ = c.gtk_widget_grab_focus(ui.cast(*c.GtkWidget, state.password));
}

/// Open the chosen file with `password`; `quietly` says nothing of a wrong one
fn unlock(state: *State, password: [:0]const u8, quietly: bool) void {
    state.dropCert();
    const path = state.path orelse return;
    var contents: [*c]u8 = null;
    var len: usize = 0;
    if (c.g_file_get_contents(path.ptr, &contents, &len, null) == 0) return setStatus(state, tr("The certificate file can't be read"), null, true);
    defer c.g_free(contents);
    const cert = signing.Certificate.open(contents[0..len], password) catch |err| {
        if (quietly and err == error.WrongPassword) return;
        return setStatus(state, switch (err) {
            error.WrongPassword => tr("Wrong password"),
            error.NotPkcs12 => tr("Not a certificate file"),
            error.NoKey => tr("The file has no private key to sign with"),
            error.NoCertificate => tr("The file has no certificate"),
            error.Unreadable, error.Unavailable, error.SigningFailed, error.NotSignature, error.OutOfMemory => tr("The certificate file can't be read"),
        }, null, true);
    };
    const info = cert.info(gpa) catch {
        cert.deinit();
        return setStatus(state, tr("The certificate file can't be read"), null, true);
    };
    defer info.deinit(gpa);

    var until_buf: [64]u8 = undefined;
    const until = formatDate(info.not_after, &until_buf);
    var buf: [512]u8 = undefined;
    const now = @divTrunc(c.g_get_real_time(), std.time.us_per_s);
    const problem: ?[*:0]const u8 = if (!info.for_signing)
        tr("This certificate isn't for signing")
    else if (now > info.not_after)
        i18n.print(&buf, tr("This certificate expired on %s"), .{until.ptr}).ptr
    else if (now < info.not_before)
        tr("This certificate isn't valid yet")
    else
        null;
    if (problem) |p| {
        cert.deinit();
        return setStatus(state, p, info.name.ptr, true);
    }

    state.holder = gpa.dupeSentinel(u8, info.display_name, 0) catch {
        cert.deinit();
        return;
    };
    state.cert = cert;
    settings.setCertificatePath(path);
    // Translators: the certificate's issuer, then the date it expires
    setStatus(state, info.name.ptr, i18n.print(&buf, tr("Issued by %s, valid until %s"), .{ info.issuer.ptr, until.ptr }).ptr, false);
    c.adw_alert_dialog_set_response_enabled(state.alert, "sign", 1);
}

fn setStatus(state: *State, title: [*:0]const u8, subtitle: ?[*:0]const u8, failed: bool) void {
    const row = ui.cast(*c.GtkWidget, state.status);
    // Titles are markup; names may have ampersands
    c.adw_preferences_row_set_use_markup(ui.cast(*c.AdwPreferencesRow, state.status), 0);
    c.adw_preferences_row_set_title(ui.cast(*c.AdwPreferencesRow, state.status), title);
    c.adw_action_row_set_subtitle(state.status, subtitle orelse "");
    if (failed) c.gtk_widget_add_css_class(row, "error") else c.gtk_widget_remove_css_class(row, "error");
    c.gtk_widget_set_visible(row, 1);
}

/// `time`, seconds since 1970, as the user's locale writes dates
fn formatDate(time: i64, buf: []u8) [:0]const u8 {
    const dt = c.g_date_time_new_from_unix_local(time) orelse return "";
    defer c.g_date_time_unref(dt);
    const text = c.g_date_time_format(dt, "%x") orelse return "";
    defer c.g_free(text);
    return std.fmt.bufPrintSentinel(buf, "{s}", .{std.mem.span(text)}, 0) catch "";
}

fn onChooseClicked(_: *c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    const state = ui.cast(*State, data.?);
    const dialog = dialogs.fileDialog(tr("Choose Certificate"), .certificates);
    defer c.g_object_unref(dialog);
    if (state.path) |p| {
        const f = c.g_file_new_for_path(p.ptr);
        defer c.g_object_unref(f);
        c.gtk_file_dialog_set_initial_file(dialog, f);
    }
    // The dialog, and the state with it, lives until the file is chosen or not
    _ = c.g_object_ref(state.alert);
    const parent = c.gtk_widget_get_root(ui.cast(*c.GtkWidget, state.alert));
    c.gtk_file_dialog_open(dialog, ui.cast(*c.GtkWindow, parent), null, &onFileChosen, state);
}

fn onFileChosen(source: ?*c.GObject, res: ?*c.GAsyncResult, data: ?*anyopaque) callconv(.c) void {
    const state = ui.cast(*State, data.?);
    defer c.g_object_unref(state.alert);
    const file = c.gtk_file_dialog_open_finish(ui.cast(*c.GtkFileDialog, source.?), res, null) orelse return;
    defer c.g_object_unref(file);
    const path = c.g_file_get_path(file) orelse return;
    defer c.g_free(path);
    setFile(state, std.mem.span(path));
}

fn onPasswordApplied(_: *c.AdwEntryRow, data: ?*anyopaque) callconv(.c) void {
    const state = ui.cast(*State, data.?);
    unlock(state, std.mem.span(c.gtk_editable_get_text(state.password)), false);
}

fn onResponse(_: *c.AdwAlertDialog, response: [*:0]const u8, data: ?*anyopaque) callconv(.c) void {
    const state = ui.cast(*State, data.?);
    if (!std.mem.eql(u8, std.mem.span(response), "sign")) return;
    const cert = state.cert orelse return;
    const holder = state.holder orelse return;
    const reason = gpa.dupeSentinel(u8, std.mem.trim(u8, textOf(state.reason), " "), 0) catch return;
    const location = gpa.dupeSentinel(u8, std.mem.trim(u8, textOf(state.location), " "), 0) catch {
        gpa.free(reason);
        return;
    };
    const image_path: ?[:0]u8 = if (state.chosen) |i| gpa.dupeSentinel(u8, state.saved[i], 0) catch {
        gpa.free(reason);
        gpa.free(location);
        return;
    } else null;
    const job = gpa.create(Job) catch {
        gpa.free(reason);
        gpa.free(location);
        if (image_path) |ip| gpa.free(ip);
        return;
    };
    job.* = .{
        .window = state.window,
        .doc = state.doc,
        .page = state.page,
        .target = state.target,
        .cert = cert,
        .holder = holder,
        .image_path = image_path,
        .reason = reason,
        .location = location,
        .lock_fields = if (state.lock) |row| rows.isOn(row) else false,
    };
    // Now the job's
    state.cert = null;
    state.holder = null;

    const w = state.window;
    var name_buf: [std.fs.max_path_bytes]u8 = undefined;
    var stem_buf: [256]u8 = undefined;
    const stem = std.fmt.bufPrintSentinel(&stem_buf, "{s}", .{std.Io.Dir.path.stem(w.session.path orelse "document.pdf")}, 0) catch "document";
    // Translators: the signed copy's file name, from the document's
    const name = i18n.print(&name_buf, tr("%s-signed.pdf"), .{stem.ptr});
    const dialog = dialogs.fileDialog(tr("Save Signed Copy"), .pdf);
    defer c.g_object_unref(dialog);
    c.gtk_file_dialog_set_initial_name(dialog, name.ptr);
    c.gtk_file_dialog_save(dialog, ui.cast(*c.GtkWindow, w.window), null, &onSaveChosen, job);
}

fn onSaveChosen(source: ?*c.GObject, res: ?*c.GAsyncResult, data: ?*anyopaque) callconv(.c) void {
    const job = ui.cast(*Job, data.?);
    defer job.deinit();
    const file = c.gtk_file_dialog_save_finish(ui.cast(*c.GtkFileDialog, source.?), res, null) orelse return;
    defer c.g_object_unref(file);
    const path = c.g_file_get_path(file) orelse return;
    defer c.g_free(path);
    sign(job, std.mem.span(path));
}

fn sign(job: *Job, dest: [:0]const u8) void {
    const w = job.window;
    const doc = w.doc orelse return;
    if (doc != job.doc) return;
    const session = &w.session;
    const own_file = if (session.path) |p| std.mem.eql(u8, p, dest) else false;

    var text_buf: [1024]u8 = undefined;
    const text = details(job, &text_buf);
    // Writing its own file, it mustn't reload as if changed elsewhere
    if (own_file) session.watch(null);
    _ = doc.signWithCertificate(job.page, job.target, job.cert, .{
        .image_path = job.image_path,
        .text = text,
        .reason = job.reason,
        .location = job.location,
        .lock_fields = job.lock_fields,
    }, dest) catch |err| {
        w.showDocError(switch (err) {
            error.WouldBreakSignatures => tr("This document can only be saved whole, which would break its signatures"),
            error.SaveFailed => tr("Couldn't save the signed copy"),
            error.SignFailed, error.NotPdf, error.OutOfMemory => tr("Couldn't sign the document"),
        });
        // It holds a signature that was never made, which saving would make
        if (err == error.SaveFailed) session.reload() else if (own_file) session.watch(session.path);
        return;
    };
    const password = if (session.password) |pw| gpa.dupeSentinel(u8, pw, 0) catch null else null;
    defer if (password) |pw| gpa.free(pw);
    // The copy's signed state, not this one's: more changes would go after the signature
    session.openUnlocked(dest, password);
    w.showToast(tr("Document signed"));
}

/// The lines beside the signature: who, when, why and where
fn details(job: *const Job, buf: []u8) [:0]const u8 {
    var w: std.Io.Writer = .fixed(buf[0 .. buf.len - 1]);
    var line: [512]u8 = undefined;
    w.writeAll(i18n.print(&line, tr("Digitally signed by %s"), .{job.holder.ptr})) catch {};
    const now = c.g_date_time_new_now_local();
    if (now) |dt| {
        defer c.g_date_time_unref(dt);
        if (c.g_date_time_format(dt, "%x %X")) |when| {
            defer c.g_free(when);
            // Translators: when the document was signed
            w.print("\n{s}", .{i18n.print(&line, tr("Date: %s"), .{when})}) catch {};
        }
    }
    if (job.reason.len > 0) w.print("\n{s}", .{i18n.print(&line, tr("Reason: %s"), .{job.reason.ptr})}) catch {};
    if (job.location.len > 0) w.print("\n{s}", .{i18n.print(&line, tr("Location: %s"), .{job.location.ptr})}) catch {};
    buf[w.end] = 0;
    return buf[0..w.end :0];
}

fn textOf(row: *c.AdwEntryRow) [:0]const u8 {
    return std.mem.span(c.gtk_editable_get_text(ui.cast(*c.GtkEditable, row)));
}

/// The saved handwritten signatures to choose from, as the page's menu shows them, after
/// None; the newest is chosen
fn handwritten(state: *State) *c.GtkWidget {
    const group = ui.cast(*c.AdwPreferencesGroup, c.adw_preferences_group_new());
    c.adw_preferences_group_set_title(group, tr("Handwritten Signature"));
    c.adw_preferences_group_set_description(group, tr("Shown beside the details"));
    var first: ?*c.GtkCheckButton = null;
    for (0..state.saved.len + 1) |i| {
        const row = ui.cast(*c.AdwActionRow, c.adw_action_row_new());
        const radio = c.gtk_check_button_new();
        const check = ui.cast(*c.GtkCheckButton, radio);
        c.gtk_widget_set_valign(radio, c.GTK_ALIGN_CENTER);
        if (first) |f| c.gtk_check_button_set_group(check, f) else first = check;
        // The first is None. Prefixes go in front of those added before.
        if (i == 0) {
            c.adw_preferences_row_set_title(ui.cast(*c.AdwPreferencesRow, row), tr("None"));
        } else {
            const thumb = signatures.thumbnail(state.saved[i - 1], 160, 44);
            c.gtk_widget_set_margin_top(thumb, 4);
            c.gtk_widget_set_margin_bottom(thumb, 4);
            c.adw_action_row_add_prefix(row, thumb);
        }
        c.adw_action_row_add_prefix(row, radio);
        c.adw_action_row_set_activatable_widget(row, radio);
        c.g_object_set_data(ui.cast(*c.GObject, radio), INDEX_KEY, @ptrFromInt(i + 1));
        c.gtk_check_button_set_active(check, @intFromBool(i == 1));
        ui.connect(radio, "toggled", &onHandwrittenToggled, state);
        c.adw_preferences_group_add(group, ui.cast(*c.GtkWidget, row));
    }
    state.chosen = 0;
    return ui.cast(*c.GtkWidget, group);
}

const INDEX_KEY = "tpz-signature-index";

fn onHandwrittenToggled(radio: *c.GtkCheckButton, data: ?*anyopaque) callconv(.c) void {
    if (c.gtk_check_button_get_active(radio) == 0) return;
    const state = ui.cast(*State, data.?);
    // Stored one up, as null is none; and the first row is None
    const index = @intFromPtr(c.g_object_get_data(ui.cast(*c.GObject, radio), INDEX_KEY)) -| 1;
    state.chosen = if (index > 0) index - 1 else null;
}

fn freeState(data: ?*anyopaque) callconv(.c) void {
    const state = ui.cast(*State, data.?);
    if (state.cert) |cert| cert.deinit();
    if (state.holder) |h| gpa.free(h);
    if (state.path) |p| gpa.free(p);
    signatures.freeList(gpa, state.saved);
    gpa.destroy(state);
}
