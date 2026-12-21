//! Sign with Certificate dialog (PKCS#12 file or smart card) for page placement, signature fields, or batch tools.
const std = @import("std");
const c = @import("c");
const core = @import("core");
const Document = core.Document;
const signing = core.signing;
const Window = @import("../Window.zig");
const async = @import("../async.zig");
const rows = @import("../rows.zig");
const ui = @import("../ui.zig");
const dialogs = @import("../dialogs.zig");
const settings = @import("../settings.zig");
const signatures = @import("../signatures.zig");
const Signing = @import("Signing.zig");
const CardSession = @import("CardSession.zig");
const draw = @import("../draw.zig");
const i18n = @import("../i18n.zig");
const tr = i18n.tr;
const Secret = @import("../tools/password.zig").Secret;

const gpa = std.heap.c_allocator;

/// Default signature box dimensions in PDF points.
const box_size: Document.SelectionRect = .{ .x0 = 0, .y0 = 0, .x1 = 220, .y1 = 70 };

/// Signing parameters carried past the dialog into placement, save prompt, and background signing.
pub const Job = struct {
    window: *Window,
    /// Window reference held while the save dialog is open.
    win_ref: ?*c.GtkWindow = null,
    doc: *Document,
    page: usize,
    target: Document.SignTarget,
    chosen: Chosen,
    holder: [:0]u8,
    image_path: ?[:0]u8,
    ink: ?[3]u8,
    appearance: Appearance,
    lock_fields: bool,

    pub fn deinit(job: *Job) void {
        if (job.win_ref) |win| c.g_object_unref(win);
        job.chosen.deinit();
        gpa.free(job.holder);
        if (job.image_path) |p| gpa.free(p);
        gpa.destroy(job);
    }

    /// Build `Document.SignOptions` for this job, formatting detail lines into `buf`.
    pub fn options(job: *const Job, buf: []u8) Document.SignOptions {
        const shown = signOptions(job.appearance, job.image_path, job.ink, details(job.window.io, job.holder, job.chosen.reason, job.chosen.location, buf));
        var opts = job.chosen.options();
        opts.image_path = shown.image_path;
        opts.show_name = shown.show_name;
        opts.ink = shown.ink;
        opts.text = shown.text;
        opts.lock_fields = job.lock_fields;
        return opts;
    }
};

const Appearance = settings.SignatureAppearance;

fn signOptions(appearance: Appearance, image: ?[:0]const u8, ink: ?[3]u8, text: [:0]const u8) Document.SignOptions {
    return switch (appearance) {
        .full => .{ .image_path = image, .ink = ink, .text = text },
        .handwritten => .{ .image_path = image, .ink = ink },
        .details => .{ .show_name = false, .text = text },
        .invisible => .{},
    };
}

const appearances = [_]struct { Appearance, [:0]const u8 }{
    .{ .full, i18n.mark("Signature and Details") },
    .{ .handwritten, i18n.mark("Signature Only") },
    .{ .details, i18n.mark("Details Only") },
    .{ .invisible, i18n.mark("Invisible") },
};

/// Owned certificate and metadata selected in the dialog.
pub const Chosen = struct {
    cert: signing.Certificate,
    reason: [:0]u8,
    location: [:0]u8,
    timestamp_url: ?[:0]u8,

    fn take(state: *State, cert: signing.Certificate) error{OutOfMemory}!Chosen {
        const reason = try gpa.dupeSentinel(u8, trimmed(state.reason), 0);
        errdefer gpa.free(reason);
        const location = try gpa.dupeSentinel(u8, trimmed(state.location), 0);
        errdefer gpa.free(location);
        const timestamp_url = if (settings.timestampServer()) |u| try gpa.dupeSentinel(u8, u, 0) else null;
        state.cert = null;
        return .{ .cert = cert, .reason = reason, .location = location, .timestamp_url = timestamp_url };
    }

    pub fn deinit(chosen: Chosen) void {
        chosen.cert.deinit();
        gpa.free(chosen.reason);
        gpa.free(chosen.location);
        if (chosen.timestamp_url) |u| gpa.free(u);
    }

    /// Options for invisible/batch signing (metadata and timestamp URL only).
    pub fn options(chosen: *const Chosen) Document.SignOptions {
        return .{ .reason = chosen.reason, .location = chosen.location, .timestamp_url = chosen.timestamp_url };
    }
};

const Subject = union(enum) {
    document: struct { doc: *Document, page: usize, target: Document.SignTarget },
    files: usize,

    fn target(subject: Subject) Document.SignTarget {
        return switch (subject) {
            .document => |d| d.target,
            .files => .invisible,
        };
    }
};

const SignedCheckWork = struct {
    state: *State,
    alert: *c.AdwAlertDialog,
    io: std.Io,
    cert: signing.Certificate,
    count: u32,
    files: std.ArrayList(struct { path: [:0]u8, password: Secret }) = .empty,
    found: usize = 0,
    before: Document.SignedBefore = .{ .date = null },

    fn deinitData(work: *SignedCheckWork) void {
        work.cert.deinit();
        for (work.files.items) |*f| {
            gpa.free(f.path);
            f.password.clear();
        }
        work.files.deinit(gpa);
    }
};
const SignedCheckTask = async.Task(SignedCheckWork);

const State = struct {
    window: *Window,
    subject: Subject,
    alert: *c.AdwAlertDialog,
    file_row: *c.AdwActionRow,
    password: *c.GtkEditable,
    unlock_button: *c.GtkWidget,
    lock_button: *c.GtkWidget,
    spinner: *c.GtkWidget,
    status: *c.AdwActionRow,
    image: ?[:0]u8 = null,
    image_button: ?*c.GtkMenuButton = null,
    image_row: ?*c.GtkWidget = null,
    image_ink: ?[3]u8 = null,
    appearance: Appearance = .full,
    newest_seen: ?[:0]u8 = null,
    preview: ?*c.GtkPicture = null,
    built: bool = false,
    reason: *c.AdwEntryRow,
    location: *c.AdwEntryRow,
    lock: ?*c.AdwSwitchRow = null,
    path: ?[:0]u8 = null,
    cert: ?signing.Certificate = null,
    cert_count: u32 = 0,
    cards: CardSession = undefined,
    signed_check: ?*SignedCheckTask = null,
    holder: ?[:0]u8 = null,
    closed: bool = false,

    fn cancelSignedCheck(state: *State) void {
        if (state.signed_check) |t| {
            state.signed_check = null;
            t.cancel();
        }
    }

    fn dropCert(state: *State) void {
        state.cancelSignedCheck();
        if (state.cert) |cert| cert.deinit();
        state.cert_count +%= 1;
        if (state.holder) |h| gpa.free(h);
        state.cert = null;
        state.holder = null;
        c.adw_alert_dialog_set_response_enabled(state.alert, "sign", 0);
        state.showLock();
    }

    fn openDocument(state: *const State) ?*Document {
        return switch (state.subject) {
            .document => |d| if (state.window.doc == d.doc) d.doc else null,
            .files => if (state.window.tools.from_doc) state.window.doc else null,
        };
    }

    /// Password row stays editable while checking a card PIN because Libadwaita dims read-only rows.
    fn showLock(state: *State) void {
        const open = state.cert != null;
        c.gtk_widget_set_visible(ui.cast(*c.GtkWidget, state.password), @intFromBool(!open));
        c.gtk_widget_set_visible(state.spinner, @intFromBool(state.cards.unlocking));
        c.gtk_widget_set_visible(state.unlock_button, @intFromBool(!state.cards.unlocking));
        c.gtk_widget_set_visible(state.lock_button, @intFromBool(open));
    }
};

/// Present the dialog to sign `page` at `at` (PDF points).
pub fn show(window: *Window, page: usize, at: core.geometry.PointPt) void {
    if (page >= window.layout.page_sizes_pt.len) return;
    presentOn(window, page, .{ .rect = (Document.SelectionRect{
        .x0 = at.x,
        .y0 = at.y,
        .x1 = at.x + box_size.x1,
        .y1 = at.y + box_size.y1,
    }).shiftedOnto(window.layout.page_sizes_pt[page]) });
}

/// Present the dialog to sign existing signature field `obj_num` on `page`.
pub fn showField(window: *Window, page: usize, obj_num: i32) void {
    presentOn(window, page, .{ .field = obj_num });
}

fn presentOn(window: *Window, page: usize, target: Document.SignTarget) void {
    const doc = window.doc orelse return;
    present(window, .{ .document = .{ .doc = doc, .page = page, .target = target } });
}

/// Present the dialog to invisibly sign `count` files queued in Tools.
pub fn showBatch(window: *Window, count: usize) void {
    present(window, .{ .files = count });
}

fn present(window: *Window, subject: Subject) void {
    if (comptime !signing.available) return;
    const target = subject.target();
    const saved: [*:0]const u8 = switch (subject) {
        .document => |d| if (d.doc.hasUnsavedChanges())
            tr("The signed copy is saved as a new file, with the changes not yet saved here.")
        else
            tr("The signed copy is saved as a new file."),
        .files => |n| if (n > 1) tr("The signed copies are saved as new files.") else tr("The signed copy is saved as a new file."),
    };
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
    c.adw_alert_dialog_set_prefer_wide_layout(alert, 1);

    const box = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 18);
    const cert_group = ui.cast(*c.AdwPreferencesGroup, c.adw_preferences_group_new());
    c.gtk_box_append(ui.cast(*c.GtkBox, box), ui.cast(*c.GtkWidget, cert_group));
    const source = ui.cast(*c.AdwComboRow, c.adw_combo_row_new());
    c.adw_preferences_row_set_title(ui.cast(*c.AdwPreferencesRow, source), tr("Sign With"));
    c.gtk_widget_set_visible(ui.cast(*c.GtkWidget, source), 0);
    c.adw_preferences_group_add(cert_group, ui.cast(*c.GtkWidget, source));
    const file = rows.buttonRow(cert_group, tr("Certificate File"), tr("_Choose…"));
    c.adw_preferences_row_set_use_markup(ui.cast(*c.AdwPreferencesRow, file.row), 0);
    c.gtk_button_set_use_underline(ui.cast(*c.GtkButton, file.button), 1);
    const password = rows.passwordRow(cert_group, tr("Password"));
    const unlock_button = padlock("changes-prevent-symbolic", tr("Unlock"));
    c.adw_entry_row_add_suffix(ui.cast(*c.AdwEntryRow, password), unlock_button);
    const spinner = c.adw_spinner_new();
    c.gtk_widget_set_visible(spinner, 0);
    c.adw_entry_row_add_suffix(ui.cast(*c.AdwEntryRow, password), spinner);
    const status = ui.cast(*c.AdwActionRow, c.adw_action_row_new());
    c.gtk_widget_set_visible(ui.cast(*c.GtkWidget, status), 0);
    const lock_button = padlock("changes-allow-symbolic", tr("Lock"));
    c.gtk_widget_set_visible(lock_button, 0);
    c.adw_action_row_add_suffix(status, lock_button);
    c.adw_preferences_group_add(cert_group, ui.cast(*c.GtkWidget, status));

    const state = gpa.create(State) catch return;
    state.* = .{
        .window = window,
        .subject = subject,
        .alert = alert,
        .file_row = file.row,
        .password = password,
        .unlock_button = unlock_button,
        .lock_button = lock_button,
        .spinner = spinner,
        .status = status,
        .reason = undefined,
        .location = undefined,
    };
    state.cards = .init(window.io, alert, source, state, .{
        .on_source_changed = &onCardSourceChanged,
        .on_unlocking = &onCardUnlocking,
        .on_unlocked = &onCardUnlocked,
    });
    // Owned by `alert` because "closed" may precede "response" and child dialogs/tasks ref `alert`.
    c.g_object_set_data_full(ui.cast(*c.GObject, alert), "tpz-state", state, &freeState);

    if (target != .invisible) {
        state.preview = previewPicture(boxSize(state));
        c.gtk_box_append(ui.cast(*c.GtkBox, box), ui.cast(*c.GtkWidget, state.preview));
    }

    const look = ui.cast(*c.AdwPreferencesGroup, c.adw_preferences_group_new());
    c.adw_preferences_group_set_title(look, tr("Signature"));
    c.gtk_box_append(ui.cast(*c.GtkBox, box), ui.cast(*c.GtkWidget, look));
    if (target != .invisible) {
        appearanceRow(state, look);
        handwrittenRow(state, look);
    }
    // Translators: why the document is signed, as "Approval"
    state.reason = rows.entryRow(look, tr("Reason"), "");
    // Translators: where the document is signed, as a city
    state.location = rows.entryRow(look, tr("Location"), "");
    if (subject == .document and target != .field and subject.document.doc.hasFormFields()) {
        state.lock = rows.switchRow(look, tr("Lock Form Fields"), tr("The fields can't be changed after signing"), false);
    }

    c.adw_alert_dialog_set_extra_child(alert, box);
    ui.connect(file.button, "clicked", &onChooseClicked, state);
    ui.connect(password, "entry-activated", &onPasswordApplied, state);
    ui.connect(unlock_button, "clicked", &onUnlockClicked, state);
    ui.connect(lock_button, "clicked", &onLockClicked, state);
    ui.connect(alert, "response", &onResponse, state);
    ui.connect(alert, "closed", &onClosed, state);
    ui.connect(state.reason, "changed", &onDetailsChanged, state);
    ui.connect(state.location, "changed", &onDetailsChanged, state);
    c.adw_dialog_present(ui.cast(*c.AdwDialog, alert), ui.cast(*c.GtkWidget, window.window));

    state.built = true;
    if (settings.certificatePath()) |last| if (!std.mem.startsWith(u8, last, CardSession.scheme)) setFile(state, last);
    showAppearance(state);
    state.cards.startSearch(settings.smartCardModule());
}

fn appearanceRow(state: *State, group: *c.AdwPreferencesGroup) void {
    const field = state.subject.target() == .field;
    const count = if (field) appearances.len - 1 else appearances.len;
    var labels: [appearances.len + 1]?[*:0]const u8 = @splat(null);
    for (appearances[0..count], 0..) |a, i| labels[i] = a[1].ptr;
    var last = settings.current.signature_appearance;
    if (field and last == .invisible) last = .full;
    state.appearance = last;
    const selected = for (appearances, 0..) |a, i| {
        if (a[0] == last) break i;
    } else 0;
    const row = rows.comboRow(group, tr("Appearance"), labels[0..count :null].ptr, selected);
    ui.connect(row, "notify::selected", &onAppearanceChosen, state);
}

fn onAppearanceChosen(row: *c.AdwComboRow, _: ?*anyopaque, data: ?*anyopaque) callconv(.c) void {
    const state = ui.cast(*State, data.?);
    const i = c.adw_combo_row_get_selected(row);
    if (i >= appearances.len) return;
    state.appearance = appearances[i][0];
    settings.setSignatureAppearance(state.appearance);
    showAppearance(state);
}

fn showAppearance(state: *State) void {
    if (state.image_row) |r| c.gtk_widget_set_visible(r, @intFromBool(state.appearance == .full or state.appearance == .handwritten));
    if (state.preview) |p| c.gtk_widget_set_visible(ui.cast(*c.GtkWidget, p), @intFromBool(state.appearance != .invisible));
    updatePreview(state);
}

fn boxSize(state: *State) core.geometry.PointPt {
    const r: core.geometry.RectPt = switch (state.subject.target()) {
        .rect => |r| r,
        .field => |obj| field: {
            const d = state.subject.document;
            const annots = d.doc.cachedPageAnnots(d.page) orelse break :field box_size;
            for (annots) |a| if (a.obj_num == obj) break :field a.rect;
            break :field box_size;
        },
        .invisible => box_size,
    };
    return .{ .x = r.x1 - r.x0, .y = r.y1 - r.y0 };
}

const preview_width = 320;

fn previewPicture(size: core.geometry.PointPt) *c.GtkPicture {
    const picture = c.gtk_picture_new();
    c.gtk_picture_set_content_fit(ui.cast(*c.GtkPicture, picture), c.GTK_CONTENT_FIT_CONTAIN);
    const height: f32 = if (size.x > 0) preview_width * size.y / size.x else 0;
    c.gtk_widget_set_size_request(picture, -1, @intFromFloat(std.math.clamp(height, 40, 160)));
    c.gtk_widget_add_css_class(picture, "card");
    c.gtk_widget_set_overflow(picture, c.GTK_OVERFLOW_HIDDEN);
    return ui.cast(*c.GtkPicture, picture);
}

fn updatePreview(state: *State) void {
    const picture = state.preview orelse return;
    if (!state.built or state.appearance == .invisible) return;
    if (state.subject != .document) return;
    const doc = state.subject.document.doc;
    if (state.window.doc != doc) return;
    const size = boxSize(state);
    if (!(size.x > 0)) return;
    var text_buf: [1024]u8 = undefined;
    const holder: [:0]const u8 = state.holder orelse std.mem.span(tr("Your Name"));
    const text = details(state.window.io, holder, trimmed(state.reason), trimmed(state.location), &text_buf);
    const scale = 2.0 * preview_width / size.x;
    const pix = doc.signaturePreview(size, signOptions(state.appearance, state.image, settings.current.signature_ink, text), holder, scale, 0) orelse return;
    const texture = draw.textureFromRgba(pix.samples, pix.len, pix.width, pix.height, pix.stride, false, &Document.freeSamples) orelse return;
    defer draw.unref(texture);
    c.gtk_picture_set_paintable(picture, ui.cast(*c.GdkPaintable, texture));
}

fn onDetailsChanged(_: *c.GtkEditable, data: ?*anyopaque) callconv(.c) void {
    updatePreview(ui.cast(*State, data.?));
}

fn setFile(state: *State, path: [:0]const u8) void {
    state.dropCert();
    const copy = gpa.dupeSentinel(u8, path, 0) catch return;
    if (state.path) |old| gpa.free(old);
    state.path = copy;
    c.adw_action_row_set_subtitle(state.file_row, ui.basename(copy).ptr);
    c.gtk_editable_set_text(state.password, "");
    c.gtk_widget_set_visible(ui.cast(*c.GtkWidget, state.status), 0);
    unlock(state, "", true);
    if (state.cert == null) _ = c.gtk_widget_grab_focus(ui.cast(*c.GtkWidget, state.password));
}

fn unlock(state: *State, password: [:0]const u8, quietly: bool) void {
    state.dropCert();
    defer updatePreview(state);
    const path = state.path orelse return;
    const contents = std.Io.Dir.cwd().readFileAlloc(state.window.io, path, gpa, .limited(16 << 20)) catch return setStatus(state, tr("The certificate file can't be read"), null, true);
    defer gpa.free(contents);
    const cert = signing.Certificate.open(contents, password) catch |err| {
        if (quietly and err == error.WrongPassword) return;
        return setStatus(state, switch (err) {
            error.WrongPassword => tr("Wrong password"),
            error.NotPkcs12 => tr("Not a certificate file"),
            error.NoKey => tr("The file has no private key to sign with"),
            error.NoCertificate => tr("The file has no certificate"),
            error.Unreadable, error.Unavailable, error.SigningFailed, error.NotSignature, error.OutOfMemory => tr("The certificate file can't be read"),
        }, null, true);
    };
    accept(state, cert, path);
}

fn accept(state: *State, cert: signing.Certificate, remember: [:0]const u8) void {
    var kept = false;
    defer if (!kept) cert.deinit();
    const info = cert.info(gpa) catch return setStatus(state, tr("The certificate can't be read"), null, true);
    defer info.deinit(gpa);
    if (!describe(state, info)) return;
    state.holder = gpa.dupeSentinel(u8, info.display_name, 0) catch return;
    state.cert = cert;
    kept = true;
    noteSignedBefore(state, cert);
    state.showLock();
    settings.setCertificatePath(remember);
    c.adw_alert_dialog_set_response_enabled(state.alert, "sign", 1);
}

fn describe(state: *State, info: signing.Info) bool {
    var until_buf: [64]u8 = undefined;
    const until = ui.formatDateAs(info.not_after, "%x", &until_buf) orelse "";
    var buf: [512]u8 = undefined;
    const now = std.Io.Clock.real.now(state.window.io).toSeconds();
    const problem: ?[*:0]const u8 = if (!info.for_signing)
        tr("This certificate isn't for signing")
    else if (now > info.not_after)
        i18n.print(&buf, tr("This certificate expired on %s"), .{until.ptr}).ptr
    else if (now < info.not_before)
        tr("This certificate isn't valid yet")
    else
        null;
    if (problem) |p| {
        setStatus(state, p, info.name.ptr, true);
        return false;
    }
    if (!info.for_documents and state.cards.selected != null and state.cards.hasDocumentCard()) {
        setStatus(state, tr("This certificate is for logging in"), tr("Signatures made with it aren't qualified: choose the signing certificate for documents"), false);
        c.gtk_widget_add_css_class(ui.cast(*c.GtkWidget, state.status), "warning");
        return true;
    }
    // Translators: the certificate's issuer, then the date it expires
    setStatus(state, info.name.ptr, i18n.print(&buf, tr("Issued by %s, valid until %s"), .{ info.issuer.ptr, until.ptr }).ptr, false);
    return true;
}

fn noteSignedBefore(state: *State, cert: signing.Certificate) void {
    if (state.openDocument()) |doc| return if (doc.signedBy(cert)) |before| showSignedBefore(state, 1, 1, before);
    if (state.subject != .files) return;
    const tools = &state.window.tools;
    const n = tools.sources.items.len;
    if (n == 0) return;
    state.cancelSignedCheck();
    var work: SignedCheckWork = .{
        .state = state,
        .alert = state.alert,
        .io = state.window.io,
        .cert = cert.share() catch return,
        .count = state.cert_count,
    };
    work.files.ensureTotalCapacity(gpa, n) catch return work.deinitData();
    for (tools.sources.items, tools.passwords.items) |path, pw| {
        const copy = gpa.dupeSentinel(u8, path, 0) catch return work.deinitData();
        work.files.appendAssumeCapacity(.{ .path = copy, .password = pw });
    }
    _ = c.g_object_ref(state.alert);
    state.signed_check = SignedCheckTask.start(gpa, state.window.io, work, .{
        .work = &runSignedCheck,
        .on_done = &onSignedCheckDone,
        .deinit = &deinitSignedCheck,
    }) catch {
        work.deinitData();
        c.g_object_unref(state.alert);
        return;
    };
}

fn runSignedCheck(check: *SignedCheckWork, cancel: *const std.atomic.Value(bool)) void {
    for (check.files.items) |*f| {
        if (cancel.load(.acquire)) return;
        const before = Document.signedByFile(gpa, check.io, f.path, f.password.nonEmpty(), check.cert) catch null orelse continue;
        check.found += 1;
        check.before = before;
    }
}

fn onSignedCheckDone(check: *SignedCheckWork) void {
    const state = check.state;
    state.signed_check = null;
    if (state.closed or state.cert_count != check.count or state.cert == null or check.found == 0) return;
    showSignedBefore(state, check.found, check.files.items.len, check.before);
}

fn deinitSignedCheck(_: std.mem.Allocator, check: *SignedCheckWork) void {
    check.deinitData();
    ui.unrefLater(check.alert);
}

fn showSignedBefore(state: *State, found: usize, of: usize, before: Document.SignedBefore) void {
    const row = ui.cast(*c.GtkWidget, state.status);
    if (c.gtk_widget_has_css_class(row, "warning") != 0) return;
    var date_buf: [64]u8 = undefined;
    var buf: [256]u8 = undefined;
    const date = if (before.date) |d| ui.formatDateAs(d, "%x", &date_buf) else null;
    const subtitle = if (of > 1)
        i18n.print(&buf, i18n.trn("Signed %d of the %d PDFs already: it's skipped", "Signed %d of the %d PDFs already: they're skipped", found), .{ @as(c_int, @intCast(found)), @as(c_int, @intCast(of)) }).ptr
    else if (date) |d|
        // Translators: the date it signed the document
        i18n.print(&buf, tr("Signed this document already, on %s"), .{d.ptr}).ptr
    else
        tr("Signed this document already");
    c.adw_action_row_set_subtitle(state.status, subtitle);
    c.gtk_widget_add_css_class(row, "warning");
}

fn onCardSourceChanged(data: *anyopaque) void {
    const state = ui.cast(*State, data);
    state.dropCert();
    c.gtk_editable_set_text(state.password, "");
    c.gtk_widget_set_visible(ui.cast(*c.GtkWidget, state.status), 0);
    const card = state.cards.current();
    c.gtk_widget_set_visible(ui.cast(*c.GtkWidget, state.file_row), @intFromBool(card == null));
    c.adw_preferences_row_set_title(ui.cast(*c.AdwPreferencesRow, state.password), if (card == null) tr("Password") else tr("PIN"));
    defer updatePreview(state);
    const f = card orelse {
        if (state.path != null) unlock(state, "", true);
        return;
    };
    if (signing.cardInfo(gpa, f)) |info| {
        defer info.deinit(gpa);
        _ = describe(state, info);
    } else |_| {}
    if (f.pin_pad or !f.login) return unlockCard(state, f, null);
    _ = c.gtk_widget_grab_focus(ui.cast(*c.GtkWidget, state.password));
}

fn unlockCard(state: *State, found: *const signing.pkcs11.Found, pin: ?[]const u8) void {
    if (state.cards.unlocking) return;
    state.dropCert();
    updatePreview(state);
    _ = state.cards.unlock(found, pin);
}

fn onCardUnlocking(data: *anyopaque, _: bool) void {
    ui.cast(*State, data).showLock();
}

fn onCardUnlocked(data: *anyopaque, found: *const signing.pkcs11.Found, result: signing.CardError!signing.Certificate) void {
    const state = ui.cast(*State, data);
    defer updatePreview(state);
    const cert = result catch |err| return setStatus(state, CardSession.errorMessage(err), null, true);
    var buf: [256]u8 = undefined;
    accept(state, cert, signing.cardUri(found, &buf) orelse "");
}

fn setStatus(state: *State, title: [*:0]const u8, subtitle: ?[*:0]const u8, failed: bool) void {
    const row = ui.cast(*c.GtkWidget, state.status);
    // Names may contain ampersands, so disable Pango markup.
    c.adw_preferences_row_set_use_markup(ui.cast(*c.AdwPreferencesRow, state.status), 0);
    c.adw_preferences_row_set_title(ui.cast(*c.AdwPreferencesRow, state.status), title);
    c.adw_action_row_set_subtitle(state.status, subtitle orelse "");
    if (failed) c.gtk_widget_add_css_class(row, "error") else c.gtk_widget_remove_css_class(row, "error");
    c.gtk_widget_remove_css_class(row, "warning");
    c.gtk_widget_set_visible(row, 1);
}

fn onChooseClicked(_: *c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    const state = ui.cast(*State, data.?);
    const dialog = dialogs.fileDialog(tr("Choose Certificate"), .certificates);
    if (state.path) |p| {
        const f = c.g_file_new_for_path(p.ptr);
        defer c.g_object_unref(f);
        c.gtk_file_dialog_set_initial_file(dialog, f);
    }
    // Keep `alert` and `state` alive until the file dialog settles.
    _ = c.g_object_ref(state.alert);
    const parent = c.gtk_widget_get_root(ui.cast(*c.GtkWidget, state.alert));
    dialogs.showOpenDialog(ui.cast(*c.GtkWindow, parent), dialog, State, state, onFileChosen);
}

fn onFileChosen(state: *State, path: ?[:0]const u8) void {
    defer c.g_object_unref(state.alert);
    if (state.closed) return;
    setFile(state, path orelse return);
}

fn padlock(icon: [*:0]const u8, tooltip: [*:0]const u8) *c.GtkWidget {
    const button = ui.iconButton(icon, tooltip, &.{"flat"});
    c.gtk_widget_set_valign(button, c.GTK_ALIGN_CENTER);
    // Keep focus on the password entry so Libadwaita's edit indicator does not flash.
    c.gtk_widget_set_focus_on_click(button, 0);
    return button;
}

fn onUnlockClicked(_: *c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    applyPassword(ui.cast(*State, data.?));
}

fn onLockClicked(_: *c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    const state = ui.cast(*State, data.?);
    state.dropCert();
    c.gtk_editable_set_text(state.password, "");
    c.gtk_widget_set_visible(ui.cast(*c.GtkWidget, state.status), 0);
    if (state.cards.current()) |card| if (signing.cardInfo(gpa, card)) |info| {
        defer info.deinit(gpa);
        _ = describe(state, info);
    } else |_| {};
    updatePreview(state);
    _ = c.gtk_widget_grab_focus(ui.cast(*c.GtkWidget, state.password));
}

fn onPasswordApplied(_: *c.AdwEntryRow, data: ?*anyopaque) callconv(.c) void {
    applyPassword(ui.cast(*State, data.?));
}

fn applyPassword(state: *State) void {
    if (state.cert != null) return;
    const text = ui.textOf(state.password);
    if (state.cards.current()) |card| unlockCard(state, card, text) else unlock(state, text, false);
}

fn onClosed(_: *c.AdwDialog, data: ?*anyopaque) callconv(.c) void {
    const state = ui.cast(*State, data.?);
    state.closed = true;
    state.cards.cancel();
    state.cancelSignedCheck();
}

fn onResponse(_: *c.AdwAlertDialog, response: [*:0]const u8, data: ?*anyopaque) callconv(.c) void {
    const state = ui.cast(*State, data.?);
    if (!std.mem.eql(u8, std.mem.span(response), "sign")) return;
    const cert = state.cert orelse return;
    const job = switch (state.subject) {
        .files => return state.window.tools.signChosen(Chosen.take(state, cert) catch return),
        .document => |d| newJob(state, d.doc, d.page, d.target, cert) catch return,
    };
    if (job.target == .rect and job.appearance == .invisible) job.target = .invisible;
    switch (job.target) {
        .rect => |r| state.window.annotator.signature_placement.begin(job, r),
        .field, .invisible => askWhereToSave(job),
    }
}

fn newJob(state: *State, doc: *Document, page: usize, target: Document.SignTarget, cert: signing.Certificate) error{ OutOfMemory, Closed }!*Job {
    const holder = state.holder orelse return error.Closed;
    const job = try gpa.create(Job);
    errdefer gpa.destroy(job);
    const image_path: ?[:0]u8 = if (state.image) |i| try gpa.dupeSentinel(u8, i, 0) else null;
    errdefer if (image_path) |ip| gpa.free(ip);
    job.* = .{
        .window = state.window,
        .doc = doc,
        .page = page,
        .target = target,
        .chosen = try .take(state, cert),
        .holder = holder,
        .image_path = image_path,
        .ink = settings.current.signature_ink,
        .appearance = state.appearance,
        .lock_fields = if (state.lock) |row| rows.isOn(row) else false,
    };
    state.holder = null;
    return job;
}

/// Prompt for a destination path and sign `job` into `rect`. Takes ownership of `job`.
pub fn save(job: *Job, rect: Document.SelectionRect) void {
    job.target = .{ .rect = rect };
    askWhereToSave(job);
}

/// Render `job`'s signature preview into a box of `size` points at `scale`, rotated `rotation_deg` clockwise.
pub fn preview(job: *const Job, size: core.geometry.PointPt, scale: f32, rotation_deg: i32) ?Document.RenderedPixmap {
    if (job.window.doc != job.doc) return null;
    var text_buf: [1024]u8 = undefined;
    return job.doc.signaturePreview(size, job.options(&text_buf), job.holder, scale, rotation_deg);
}

fn askWhereToSave(job: *Job) void {
    const w = job.window;
    var name_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var stem_buf: [256]u8 = undefined;
    const stem = ui.copyZ(&stem_buf, std.Io.Dir.path.stem(w.tab.session.path orelse "document.pdf")) orelse "document";
    // Translators: the signed copy's file name, from the document's
    const name = i18n.print(&name_buf, tr("%s-signed.pdf"), .{stem.ptr});
    const win = ui.cast(*c.GtkWindow, w.window);
    _ = c.g_object_ref(win);
    job.win_ref = win;
    dialogs.showSaveDialog(win, dialogs.fileDialog(tr("Save Signed Copy"), .pdf), name.ptr, Job, job, onSaveChosen);
}

fn onSaveChosen(job: *Job, path: ?[:0]const u8) void {
    const win = job.win_ref.?;
    job.win_ref = null;
    defer c.g_object_unref(win);
    const dest = path orelse return job.deinit();
    const w = Window.of(win) orelse return job.deinit();
    if (w.doc != job.doc) return job.deinit();
    Signing.start(job, dest);
}

fn details(io: std.Io, holder: [:0]const u8, reason: []const u8, location: []const u8, buf: []u8) [:0]const u8 {
    var w: std.Io.Writer = .fixed(buf[0 .. buf.len - 1]);
    var line: [512]u8 = undefined;
    w.writeAll(i18n.print(&line, tr("Digitally signed by %s"), .{holder.ptr})) catch {};
    var when_buf: [128]u8 = undefined;
    if (ui.formatDateAs(std.Io.Clock.real.now(io).toSeconds(), "%x %X", &when_buf)) |when| {
        // Translators: when the document was signed
        w.print("\n{s}", .{i18n.print(&line, tr("Date: %s"), .{when.ptr})}) catch {};
    }
    var arg: [256]u8 = undefined;
    if (reason.len > 0) {
        const z: [:0]const u8 = ui.copyZ(&arg, reason) orelse "";
        w.print("\n{s}", .{i18n.print(&line, tr("Reason: %s"), .{z.ptr})}) catch {};
    }
    if (location.len > 0) {
        const z: [:0]const u8 = ui.copyZ(&arg, location) orelse "";
        w.print("\n{s}", .{i18n.print(&line, tr("Location: %s"), .{z.ptr})}) catch {};
    }
    buf[w.end] = 0;
    return buf[0..w.end :0];
}

fn trimmed(row: *c.AdwEntryRow) []const u8 {
    return std.mem.trim(u8, ui.textOf(row), " ");
}

fn handwrittenRow(state: *State, group: *c.AdwPreferencesGroup) void {
    const row = ui.cast(*c.AdwActionRow, c.adw_action_row_new());
    c.adw_preferences_row_set_title(ui.cast(*c.AdwPreferencesRow, row), tr("Handwritten Signature"));
    const button = ui.cast(*c.GtkMenuButton, c.gtk_menu_button_new());
    c.gtk_widget_set_valign(ui.cast(*c.GtkWidget, button), c.GTK_ALIGN_CENTER);
    c.gtk_menu_button_set_create_popup_func(button, &createPopover, state, null);
    c.adw_action_row_add_suffix(row, ui.cast(*c.GtkWidget, button));
    c.adw_action_row_set_activatable_widget(row, ui.cast(*c.GtkWidget, button));
    c.adw_preferences_group_add(group, ui.cast(*c.GtkWidget, row));
    state.image_button = button;
    state.image_row = ui.cast(*c.GtkWidget, row);
    const saved = signatures.list(gpa, state.window.io);
    defer signatures.freeList(gpa, saved);
    setImage(state, if (saved.len > 0) saved[0] else null);
}

fn setImage(state: *State, path: ?[:0]const u8) void {
    const copy: ?[:0]u8 = if (path) |p| gpa.dupeSentinel(u8, p, 0) catch return else null;
    if (state.image) |old| gpa.free(old);
    state.image = copy;
    state.image_ink = settings.current.signature_ink;
    if (state.image_button) |button| c.gtk_menu_button_set_child(button, if (copy) |p|
        signatures.thumbnail(p, 96, 28)
    else
        // Translators: shown for the handwritten signature while none is saved, as the
        // holder's name is then written in its place
        c.gtk_label_new(tr("Typed Name")));
    updatePreview(state);
}

fn createPopover(button: ?*c.GtkMenuButton, data: ?*anyopaque) callconv(.c) void {
    const state = ui.cast(*State, data.?);
    const box = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 6);
    const saved = signatures.list(gpa, state.window.io);
    defer signatures.freeList(gpa, saved);
    if (saved.len > 0) c.gtk_box_append(ui.cast(*c.GtkBox, box), signatures.pickerButtons(saved, &onPicked, state));
    const manage = c.gtk_button_new_with_mnemonic(tr("_Manage Signatures…"));
    c.gtk_widget_add_css_class(manage, "flat");
    c.gtk_label_set_xalign(ui.cast(*c.GtkLabel, c.gtk_button_get_child(ui.cast(*c.GtkButton, manage))), 0);
    if (saved.len > 0) c.gtk_box_append(ui.cast(*c.GtkBox, box), c.gtk_separator_new(c.GTK_ORIENTATION_HORIZONTAL));
    c.gtk_box_append(ui.cast(*c.GtkBox, box), manage);
    ui.connect(manage, "clicked", &onManageClicked, state);
    const popover = c.gtk_popover_new();
    c.gtk_popover_set_child(ui.cast(*c.GtkPopover, popover), box);
    c.gtk_menu_button_set_popover(button, popover);
    ui.connect(popover, "closed", &onPopoverClosed, state);
}

fn onPopoverClosed(_: *c.GtkPopover, data: ?*anyopaque) callconv(.c) void {
    const state = ui.cast(*State, data.?);
    if (!std.meta.eql(state.image_ink, settings.current.signature_ink)) setImage(state, state.image);
}

fn onPicked(btn: *c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    setImage(ui.cast(*State, data.?), signatures.pickedPath(btn) orelse return);
}

fn onManageClicked(_: *c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    const state = ui.cast(*State, data.?);
    if (state.image_button) |b| c.gtk_menu_button_popdown(b);
    const manager = signatures.showManager(gpa, state.window.io, ui.cast(*c.GtkWidget, state.alert)) orelse return;
    // Keep `alert` and `state` alive until the manager closes.
    _ = c.g_object_ref(state.alert);
    const saved = signatures.list(gpa, state.window.io);
    defer signatures.freeList(gpa, saved);
    if (state.newest_seen) |n| gpa.free(n);
    state.newest_seen = if (saved.len > 0) gpa.dupeSentinel(u8, saved[0], 0) catch null else null;
    ui.connect(manager, "closed", &onManagerClosed, state);
}

fn onManagerClosed(_: *c.AdwDialog, data: ?*anyopaque) callconv(.c) void {
    const state = ui.cast(*State, data.?);
    defer c.g_object_unref(state.alert);
    if (state.closed) return;
    const saved = signatures.list(gpa, state.window.io);
    defer signatures.freeList(gpa, saved);
    const kept = if (state.image) |img| for (saved) |p| {
        if (std.mem.eql(u8, p, img)) break true;
    } else false else true;
    const newest: ?[:0]const u8 = if (saved.len > 0) saved[0] else null;
    const added = if (newest) |n| if (state.newest_seen) |seen| !std.mem.eql(u8, n, seen) else true else false;
    if (added or !kept) setImage(state, newest);
}

fn freeState(data: ?*anyopaque) callconv(.c) void {
    const state = ui.cast(*State, data.?);
    state.cancelSignedCheck();
    state.cards.deinit();
    if (state.cert) |cert| cert.deinit();
    if (state.holder) |h| gpa.free(h);
    if (state.path) |p| gpa.free(p);
    if (state.image) |i| gpa.free(i);
    if (state.newest_seen) |n| gpa.free(n);
    gpa.destroy(state);
}
