//! Sign with Certificate: a key and certificate from a PKCS#12 file (.p12, .pfx) or a smart
//! card sign the document, in a box placed on the page after the dialog
//! (Annotator/SignaturePlacement), in a signature field the document has, or shown on no
//! page, and the signed copy is saved as a new file, then opened. The password or PIN is
//! never kept, but by a card that asks for it at each signature; the file's path, or the
//! card's certificate, is.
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
const Signing = @import("Signing.zig");
const draw = @import("../draw.zig");
const i18n = @import("../i18n.zig");
const tr = i18n.tr;

const gpa = std.heap.c_allocator;

/// The signature's box, in points: room for a name and three lines of details
const box_size: Document.SelectionRect = .{ .x0 = 0, .y0 = 0, .x1 = 220, .y1 = 70 };

/// What signing needs, past the dialog
pub const Job = struct {
    window: *Window,
    /// The document the dialog opened on, which may close meanwhile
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
        job.chosen.deinit();
        gpa.free(job.holder);
        if (job.image_path) |p| gpa.free(p);
        gpa.destroy(job);
    }

    /// How it signs and shows, its details written in `buf`
    pub fn options(job: *const Job, buf: []u8) Document.SignOptions {
        const shown = signOptions(job.appearance, job.image_path, job.ink, details(job.holder, job.chosen.reason, job.chosen.location, buf));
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

/// What MuPDF draws for `appearance`: the handwritten signature at `image`, else the name
/// written large, and `text` beside it; either alone takes the whole box
fn signOptions(appearance: Appearance, image: ?[:0]const u8, ink: ?[3]u8, text: [:0]const u8) Document.SignOptions {
    return switch (appearance) {
        .full => .{ .image_path = image, .ink = ink, .text = text },
        .handwritten => .{ .image_path = image, .ink = ink },
        .details => .{ .show_name = false, .text = text },
        // Drawn by no one
        .invisible => .{},
    };
}

/// The Appearance row's entries, in its order
const appearances = [_]struct { Appearance, [:0]const u8 }{
    .{ .full, i18n.mark("Signature and Details") },
    .{ .handwritten, i18n.mark("Signature Only") },
    .{ .details, i18n.mark("Details Only") },
    .{ .invisible, i18n.mark("Invisible") },
};

/// The certificate and what the signature says of itself, as chosen in the dialog; owned.
/// All Sign with Certificate in Tools needs, as it signs on no page
pub const Chosen = struct {
    cert: signing.Certificate,
    reason: [:0]u8,
    location: [:0]u8,
    /// Skip a file the certificate signed already, as a batch signs each once; a single
    /// one is signed again, as the dialog said
    once: bool,

    /// The dialog's, the certificate taken from it
    fn take(state: *State, cert: signing.Certificate) error{OutOfMemory}!Chosen {
        const reason = try gpa.dupeSentinel(u8, trimmed(state.reason), 0);
        errdefer gpa.free(reason);
        const location = try gpa.dupeSentinel(u8, trimmed(state.location), 0);
        state.cert = null;
        return .{ .cert = cert, .reason = reason, .location = location, .once = state.subject == .files and state.subject.files > 1 };
    }

    pub fn deinit(chosen: Chosen) void {
        chosen.cert.deinit();
        gpa.free(chosen.reason);
        gpa.free(chosen.location);
    }

    /// Shown on no page, so only what the signature says of itself
    pub fn options(chosen: *const Chosen) Document.SignOptions {
        return .{ .reason = chosen.reason, .location = chosen.location, .timestamp_url = settings.timestampServer(), .once = chosen.once };
    }
};

/// What the dialog signs: the window's document, `target` on page `page`; or for the
/// Tools, which have them, `files` PDFs, shown on no page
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

const State = struct {
    window: *Window,
    subject: Subject,
    alert: *c.AdwAlertDialog,
    file_row: *c.AdwActionRow,
    password: *c.GtkEditable,
    /// In the password row, unlocking with what's typed, and the spinner while a card
    /// checks the PIN; once unlocked the row hides, and `lock_button` beside the holder
    /// brings it back
    unlock_button: *c.GtkWidget,
    lock_button: *c.GtkWidget,
    spinner: *c.GtkWidget,
    /// A card is checking the PIN
    unlocking: bool = false,
    /// Whose the certificate is, or why it can't sign
    status: *c.AdwActionRow,
    /// The handwritten signature shown beside the details, if any, and its button; but
    /// for an invisible signature
    image: ?[:0]u8 = null,
    image_button: ?*c.GtkMenuButton = null,
    image_row: ?*c.GtkWidget = null,
    /// The ink it was last shown in
    image_ink: ?[3]u8 = null,
    /// What shows on the page, but for an invisible signature
    appearance: Appearance = .full,
    /// The newest saved signature when the manager opened
    newest_seen: ?[:0]u8 = null,
    /// How the signature will look, but for an invisible one
    preview: ?*c.GtkPicture = null,
    /// Once every row is made, the preview draws
    built: bool = false,
    reason: *c.AdwEntryRow,
    location: *c.AdwEntryRow,
    /// With form fields only
    lock: ?*c.AdwSwitchRow = null,
    /// The PKCS#12 file chosen
    path: ?[:0]u8 = null,
    /// Unlocked and fit to sign with
    cert: ?signing.Certificate = null,
    /// Counts the certificates taken, so a check of what an earlier one signed is let go
    cert_count: u32 = 0,
    /// What signs: the file, or one of the certificates on the cards present, once found
    source: *c.AdwComboRow,
    cards: []signing.pkcs11.Found = &.{},
    /// Index in `cards` of the one chosen; null for the file
    card: ?usize = null,
    holder: ?[:0]u8 = null,

    fn dropCert(state: *State) void {
        if (state.cert) |cert| cert.deinit();
        state.cert_count +%= 1;
        if (state.holder) |h| gpa.free(h);
        state.cert = null;
        state.holder = null;
        c.adw_alert_dialog_set_response_enabled(state.alert, "sign", 0);
        state.showLock();
    }

    /// The document signed, if it's the one open: the Tools sign the window's own when
    /// there is one
    fn openDocument(state: *const State) ?*Document {
        return switch (state.subject) {
            .document => |d| d.doc,
            .files => state.window.doc,
        };
    }

    /// The password row while locked, a spinner in it while a card checks the PIN; the
    /// padlock beside the holder once unlocked. The row stays editable while checking,
    /// as libadwaita dims a read-only one; the PIN checked is a copy.
    fn showLock(state: *State) void {
        const open = state.cert != null;
        c.gtk_widget_set_visible(ui.cast(*c.GtkWidget, state.password), @intFromBool(!open));
        c.gtk_widget_set_visible(state.spinner, @intFromBool(state.unlocking));
        c.gtk_widget_set_visible(state.unlock_button, @intFromBool(!state.unlocking));
        c.gtk_widget_set_visible(state.lock_button, @intFromBool(open));
    }
};

/// Ask for a certificate to sign page `page` of the window's document with, at `at`
pub fn show(window: *Window, page: usize, at: core.geometry.PointPt) void {
    if (page >= window.layout.page_sizes_pt.len) return;
    presentOn(window, page, .{ .rect = (Document.SelectionRect{
        .x0 = at.x,
        .y0 = at.y,
        .x1 = at.x + box_size.x1,
        .y1 = at.y + box_size.y1,
    }).shiftedOnto(window.layout.page_sizes_pt[page]) });
}

/// Ask for a certificate to sign signature field `obj_num` on page `page` with
pub fn showField(window: *Window, page: usize, obj_num: i32) void {
    presentOn(window, page, .{ .field = obj_num });
}

fn presentOn(window: *Window, page: usize, target: Document.SignTarget) void {
    const doc = window.doc orelse return;
    present(window, .{ .document = .{ .doc = doc, .page = page, .target = target } });
}

/// Ask for a certificate to sign `count` files with, for the window's Tools, which have
/// them: shown on no page, each into a copy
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
        // The Tools save the document first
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
    // Room for a card certificate's holder in the source row
    c.adw_alert_dialog_set_prefer_wide_layout(alert, 1);

    const box = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 18);
    const cert_group = ui.cast(*c.AdwPreferencesGroup, c.adw_preferences_group_new());
    c.gtk_box_append(ui.cast(*c.GtkBox, box), ui.cast(*c.GtkWidget, cert_group));
    // Shown once cards are found
    const source = ui.cast(*c.AdwComboRow, c.adw_combo_row_new());
    c.adw_preferences_row_set_title(ui.cast(*c.AdwPreferencesRow, source), tr("Sign With"));
    c.gtk_widget_set_visible(ui.cast(*c.GtkWidget, source), 0);
    c.adw_preferences_group_add(cert_group, ui.cast(*c.GtkWidget, source));
    const file = rows.buttonRow(cert_group, tr("Certificate File"), tr("_Choose…"));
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
        .source = source,
        .reason = undefined,
        .location = undefined,
    };
    // Freed with the dialog, as "closed" may come before "response"
    c.g_object_set_data_full(ui.cast(*c.GObject, alert), "tpz-state", state, &freeState);

    // Nothing shows of an invisible one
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
    // A field of the document's locks what it says itself
    if (subject == .document and target != .field and subject.document.doc.hasFormFields()) state.lock = rows.switchRow(look, tr("Lock Form Fields"), tr("The fields can't be changed after signing"), false);

    c.adw_alert_dialog_set_extra_child(alert, box);
    ui.connect(file.button, "clicked", &onChooseClicked, state);
    ui.connect(password, "entry-activated", &onPasswordApplied, state);
    ui.connect(unlock_button, "clicked", &onUnlockClicked, state);
    ui.connect(lock_button, "clicked", &onLockClicked, state);
    ui.connect(alert, "response", &onResponse, state);
    ui.connect(state.reason, "changed", &onDetailsChanged, state);
    ui.connect(state.location, "changed", &onDetailsChanged, state);
    c.adw_dialog_present(ui.cast(*c.AdwDialog, alert), ui.cast(*c.GtkWidget, window.window));

    state.built = true;
    if (settings.certificatePath()) |last| if (!std.mem.startsWith(u8, last, card_scheme)) setFile(state, last);
    showAppearance(state);
    findCards(state);
}

/// Choosing what shows on the page; a field of the document's can't be invisible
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

/// Show what the appearance uses: the handwritten signature, and the preview
fn showAppearance(state: *State) void {
    if (state.image_row) |r| c.gtk_widget_set_visible(r, @intFromBool(state.appearance == .full or state.appearance == .handwritten));
    if (state.preview) |p| c.gtk_widget_set_visible(ui.cast(*c.GtkWidget, p), @intFromBool(state.appearance != .invisible));
    updatePreview(state);
}

/// The size of the box the signature fills, in points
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

/// Shown this wide, in pixels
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

/// Draw the signature again as signing would, with what the dialog says now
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
    const text = details(holder, trimmed(state.reason), trimmed(state.location), &text_buf);
    // Sharp on a screen of twice the density
    const scale = 2.0 * preview_width / size.x;
    const pix = doc.signaturePreview(size, signOptions(state.appearance, state.image, settings.current.signature_ink, text), holder, scale, 0) orelse return;
    const texture = draw.textureFromRgba(pix.samples, pix.len, pix.width, pix.height, pix.stride, false, &Document.freeSamples) orelse return;
    defer draw.unref(texture);
    c.gtk_picture_set_paintable(picture, ui.cast(*c.GdkPaintable, texture));
}

fn onDetailsChanged(_: *c.GtkEditable, data: ?*anyopaque) callconv(.c) void {
    updatePreview(ui.cast(*State, data.?));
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
    // The holder's name, or none
    defer updatePreview(state);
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
    accept(state, cert, path);
}

/// Sign with `cert` if it may, remembering it as `remember`; owns `cert`
fn accept(state: *State, cert: signing.Certificate, remember: [:0]const u8) void {
    // Kept only if fit to sign with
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

/// Say whose the certificate is, and until when; false, saying why, if it can't sign
fn describe(state: *State, info: signing.Info) bool {
    var until_buf: [64]u8 = undefined;
    // As the user's locale writes dates
    const until = ui.formatDateAs(info.not_after, "%x", &until_buf) orelse "";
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
        setStatus(state, p, info.name.ptr, true);
        return false;
    }
    if (!info.for_documents and state.card != null and cardForDocuments(state)) {
        setStatus(state, tr("This certificate is for logging in"), tr("Signatures made with it aren't qualified: choose the signing certificate for documents"), false);
        c.gtk_widget_add_css_class(ui.cast(*c.GtkWidget, state.status), "warning");
        return true;
    }
    // Translators: the certificate's issuer, then the date it expires
    setStatus(state, info.name.ptr, i18n.print(&buf, tr("Issued by %s, valid until %s"), .{ info.issuer.ptr, until.ptr }).ptr, false);
    return true;
}

/// Say so if `cert` signed what's signed already: the document open at once, the files
/// off the main thread, as each is opened
fn noteSignedBefore(state: *State, cert: signing.Certificate) void {
    if (state.openDocument()) |doc| return if (doc.signedBy(cert)) |before| showSignedBefore(state, 1, 1, before);
    const tools = &state.window.tools;
    const n = tools.sources.items.len;
    if (n == 0) return;
    var check: SignedCheck = .{ .io = state.window.io, .cert = cert.share() catch return, .count = state.cert_count, .of = n };
    check.files.ensureTotalCapacity(gpa, n) catch return check.deinit();
    for (tools.sources.items, tools.passwords.items) |path, pw| {
        const copy = gpa.dupeSentinel(u8, path, 0) catch return check.deinit();
        const pw_copy = if (pw.nonEmpty()) |p| gpa.dupeSentinel(u8, p, 0) catch {
            gpa.free(copy);
            return check.deinit();
        } else null;
        check.files.appendAssumeCapacity(.{ .path = copy, .password = pw_copy });
    }
    _ = inBackground(state, check);
}

/// Which of the Tools' files the certificate taken signed already, for `noteSignedBefore`
const SignedCheck = struct {
    io: std.Io,
    /// Shared with the dialog's
    cert: signing.Certificate,
    /// The dialog's `cert_count` then
    count: u32,
    of: usize,
    files: std.ArrayList(struct { path: [:0]u8, password: ?[:0]u8 }) = .empty,
    found: usize = 0,
    /// When it last signed the one found last
    before: Document.SignedBefore = .{ .date = null },

    fn run(check: *SignedCheck) void {
        for (check.files.items) |f| {
            const before = Document.signedByFile(gpa, check.io, f.path, f.password, check.cert) catch null orelse continue;
            check.found += 1;
            check.before = before;
        }
    }

    fn done(check: *SignedCheck, state: *State) void {
        // Another certificate taken meanwhile, or none
        if (state.cert_count != check.count or state.cert == null or check.found == 0) return;
        showSignedBefore(state, check.found, check.of, check.before);
    }

    fn drop(_: *SignedCheck) void {}

    fn deinit(check: *SignedCheck) void {
        check.cert.deinit();
        for (check.files.items) |f| {
            gpa.free(f.path);
            if (f.password) |p| {
                std.crypto.secureZero(u8, p);
                gpa.free(p);
            }
        }
        check.files.deinit(gpa);
    }
};

/// Say the certificate signed `found` of the `of` PDFs already, last as `before` says,
/// unless warned of something else: a single one is signed again all the same, and a
/// batch skips them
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

/// Whether a card present has a certificate for signing documents
fn cardForDocuments(state: *State) bool {
    for (state.cards) |f| if (f.for_documents) return true;
    return false;
}

const card_scheme = "pkcs11:";

/// Lists the certificates on the cards present, off the main thread: reading a card
/// takes a while
/// `job` run on a thread of its own, as a card may take long: `job.run()` there, then
/// on the main thread `job.done(state)` while the dialog's state is there, else
/// `job.drop()`; `job.deinit()` after either. The dialog, and its state, is kept till
/// then. Whether it started; `job.deinit()` is called if not.
fn inBackground(state: *State, job: anytype) bool {
    const Work = @TypeOf(job);
    const Task = struct {
        alert: *c.AdwAlertDialog,
        job: Work,

        fn run(task: *@This()) void {
            task.job.run();
            _ = c.g_idle_add_once(&done, task);
        }

        fn done(data: ?*anyopaque) callconv(.c) void {
            const task: *@This() = @ptrCast(@alignCast(data.?));
            defer {
                task.job.deinit();
                c.g_object_unref(task.alert);
                gpa.destroy(task);
            }
            const st = c.g_object_get_data(ui.cast(*c.GObject, task.alert), "tpz-state") orelse return task.job.drop();
            task.job.done(ui.cast(*State, st));
        }
    };
    var j = job;
    const task = gpa.create(Task) catch {
        j.deinit();
        return false;
    };
    task.* = .{ .alert = state.alert, .job = job };
    _ = c.g_object_ref(state.alert);
    const thread = std.Thread.spawn(.{}, Task.run, .{task}) catch {
        task.job.deinit();
        c.g_object_unref(task.alert);
        gpa.destroy(task);
        return false;
    };
    thread.detach();
    return true;
}

/// Looking for the cards present, for `findCards`
const CardSearch = struct {
    module: ?[:0]u8,
    found: []signing.pkcs11.Found = &.{},

    fn run(search: *CardSearch) void {
        search.found = signing.cardCertificates(gpa, search.module) catch &.{};
    }

    fn done(search: *CardSearch, state: *State) void {
        showCards(state, search.found);
    }

    fn drop(search: *CardSearch) void {
        signing.pkcs11.freeFound(gpa, search.found);
    }

    fn deinit(search: *CardSearch) void {
        if (search.module) |m| gpa.free(m);
    }
};

fn findCards(state: *State) void {
    const module = if (settings.smartCardModule()) |m| gpa.dupeSentinel(u8, m, 0) catch return else null;
    _ = inBackground(state, CardSearch{ .module = module });
}

/// Offer `found`, owned, beside the file, choosing the card last signed with if it's in
fn showCards(state: *State, found: []signing.pkcs11.Found) void {
    if (found.len == 0) return signing.pkcs11.freeFound(gpa, found);
    // Those for signing documents first
    std.mem.sort(signing.pkcs11.Found, found, {}, struct {
        fn before(_: void, a: signing.pkcs11.Found, b: signing.pkcs11.Found) bool {
            return a.for_documents and !b.for_documents;
        }
    }.before);
    state.cards = found;
    const names = c.gtk_string_list_new(null);
    defer c.g_object_unref(names);
    c.gtk_string_list_append(names, tr("Certificate File"));
    var chosen: c_uint = 0;
    const last = settings.certificatePath() orelse "";
    for (found, 1..) |*f, i| {
        var buf: [512]u8 = undefined;
        c.gtk_string_list_append(names, cardName(&buf, f).ptr);
        var uri_buf: [256]u8 = undefined;
        if (signing.cardUri(f, &uri_buf)) |uri| if (std.mem.eql(u8, uri, last)) {
            chosen = @intCast(i);
        };
    }
    c.adw_combo_row_set_model(state.source, ui.cast(*c.GListModel, names));
    c.adw_combo_row_set_selected(state.source, chosen);
    c.gtk_widget_set_visible(ui.cast(*c.GtkWidget, state.source), 1);
    ui.connect(state.source, "notify::selected", &onSourceChosen, state);
    if (chosen != 0) chooseSource(state);
}

/// A card's certificate as the list names it: its purpose first, as a narrow row cuts
/// the end off
fn cardName(buf: []u8, f: *const signing.pkcs11.Found) [:0]const u8 {
    const info = signing.cardInfo(gpa, f) catch return f.label;
    defer info.deinit(gpa);
    return i18n.print(buf, if (f.for_documents)
        // Translators: a card certificate for signing documents, then its holder
        tr("Sign: %s")
    else
        // Translators: a card certificate for logging in, as a DNIe's, then its holder
        tr("Auth: %s"), .{info.display_name.ptr});
}

fn onSourceChosen(_: *c.AdwComboRow, _: ?*c.GParamSpec, data: ?*anyopaque) callconv(.c) void {
    chooseSource(ui.cast(*State, data.?));
}

/// The file or card chosen, unlocked at once if it asks for no PIN here
fn chooseSource(state: *State) void {
    const i = c.adw_combo_row_get_selected(state.source);
    state.dropCert();
    c.gtk_editable_set_text(state.password, "");
    c.gtk_widget_set_visible(ui.cast(*c.GtkWidget, state.status), 0);
    state.card = if (i >= 1 and i <= state.cards.len) i - 1 else null;
    c.gtk_widget_set_visible(ui.cast(*c.GtkWidget, state.file_row), @intFromBool(state.card == null));
    c.adw_preferences_row_set_title(ui.cast(*c.AdwPreferencesRow, state.password), if (state.card == null) tr("Password") else tr("PIN"));
    defer updatePreview(state);
    const f = &state.cards[
        state.card orelse {
            if (state.path != null) unlock(state, "", true);
            return;
        }
    ];
    if (signing.cardInfo(gpa, f)) |info| {
        defer info.deinit(gpa);
        _ = describe(state, info);
    } else |_| {}
    if (f.pin_pad or !f.login) return unlockCard(state, f, null);
    _ = c.gtk_widget_grab_focus(ui.cast(*c.GtkWidget, state.password));
}

/// Log in to `found`'s card with `pin`, null for none or the reader's keypad, off the
/// main thread: a DNIe sets up a secure channel first, and a keypad waits for the user
fn unlockCard(state: *State, found: *const signing.pkcs11.Found, pin: ?[]const u8) void {
    if (state.unlocking) return;
    state.dropCert();
    updatePreview(state);
    const pin_copy = if (pin) |p| gpa.dupe(u8, p) catch return else null;
    if (inBackground(state, CardUnlock{ .found = found, .pin = pin_copy })) setUnlocking(state, true);
}

/// Logging in to a card, for `unlockCard`
const CardUnlock = struct {
    /// In the state, kept with it
    found: *const signing.pkcs11.Found,
    pin: ?[]u8 = null,
    result: signing.CardError!signing.Certificate = error.TokenFailed,

    fn run(job: *CardUnlock) void {
        job.result = signing.Certificate.openCard(job.found, job.pin);
    }

    fn done(job: *CardUnlock, state: *State) void {
        setUnlocking(state, false);
        // Closed meanwhile
        if (c.gtk_widget_get_mapped(ui.cast(*c.GtkWidget, state.alert)) == 0) return job.drop();
        defer updatePreview(state);
        const cert = job.result catch |err| return setStatus(state, switch (err) {
            error.WrongPin => tr("Wrong PIN"),
            error.PinLocked => tr("The card's PIN is locked"),
            error.NoKey => tr("The card has no key for this certificate"),
            else => tr("The card can't be read"),
        }, null, true);
        var buf: [256]u8 = undefined;
        accept(state, cert, signing.cardUri(job.found, &buf) orelse "");
    }

    fn drop(job: *CardUnlock) void {
        if (job.result) |cert| cert.deinit() else |_| {}
    }

    fn deinit(job: *CardUnlock) void {
        if (job.pin) |p| {
            std.crypto.secureZero(u8, p);
            gpa.free(p);
        }
    }
};

/// While a card checks the PIN: a spinner for the padlock, and nothing to change
fn setUnlocking(state: *State, on: bool) void {
    state.unlocking = on;
    state.showLock();
    c.gtk_widget_set_sensitive(ui.cast(*c.GtkWidget, state.source), @intFromBool(!on));
}

fn setStatus(state: *State, title: [*:0]const u8, subtitle: ?[*:0]const u8, failed: bool) void {
    const row = ui.cast(*c.GtkWidget, state.status);
    // Titles are markup; names may have ampersands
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
    // The dialog, and the state with it, lives until the file is chosen or not
    _ = c.g_object_ref(state.alert);
    const parent = c.gtk_widget_get_root(ui.cast(*c.GtkWidget, state.alert));
    dialogs.showOpenDialog(ui.cast(*c.GtkWindow, parent), dialog, State, state, onFileChosen);
}

fn onFileChosen(state: *State, path: ?[:0]const u8) void {
    defer c.g_object_unref(state.alert);
    setFile(state, path orelse return);
}

fn padlock(icon: [*:0]const u8, tooltip: [*:0]const u8) *c.GtkWidget {
    const button = ui.iconButton(icon, tooltip, &.{"flat"});
    c.gtk_widget_set_valign(button, c.GTK_ALIGN_CENTER);
    // As libadwaita's apply button: the field keeps the focus, so its edit icon and a
    // selection of all the text don't flash
    c.gtk_widget_set_focus_on_click(button, 0);
    return button;
}

fn onUnlockClicked(_: *c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    applyPassword(ui.cast(*State, data.?));
}

/// Lock again, to type another password or PIN
fn onLockClicked(_: *c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    const state = ui.cast(*State, data.?);
    state.dropCert();
    c.gtk_editable_set_text(state.password, "");
    // A card's certificate is still described: it's read without the PIN
    c.gtk_widget_set_visible(ui.cast(*c.GtkWidget, state.status), 0);
    if (state.card) |i| if (signing.cardInfo(gpa, &state.cards[i])) |info| {
        defer info.deinit(gpa);
        _ = describe(state, info);
    } else |_| {};
    updatePreview(state);
    _ = c.gtk_widget_grab_focus(ui.cast(*c.GtkWidget, state.password));
}

fn onPasswordApplied(_: *c.AdwEntryRow, data: ?*anyopaque) callconv(.c) void {
    applyPassword(ui.cast(*State, data.?));
}

/// Open the file or log in to the card with what's typed
fn applyPassword(state: *State) void {
    if (state.cert != null) return;
    const text = std.mem.span(c.gtk_editable_get_text(state.password));
    if (state.card) |i| unlockCard(state, &state.cards[i], text) else unlock(state, text, false);
}

fn onResponse(_: *c.AdwAlertDialog, response: [*:0]const u8, data: ?*anyopaque) callconv(.c) void {
    const state = ui.cast(*State, data.?);
    if (!std.mem.eql(u8, std.mem.span(response), "sign")) return;
    const cert = state.cert orelse return;
    const job = switch (state.subject) {
        // Now the Tools'
        .files => return state.window.tools.signChosen(Chosen.take(state, cert) catch return),
        .document => |d| newJob(state, d.doc, d.page, d.target, cert) catch return,
    };
    // Shown on no page after all
    if (job.target == .rect and job.appearance == .invisible) job.target = .invisible;
    switch (job.target) {
        // Placed first, then saved
        .rect => |r| state.window.annotator.signature_placement.begin(job, r),
        .field, .invisible => askWhereToSave(job),
    }
}

/// Signing the dialog's document as chosen, its certificate and holder taken from it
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

/// Sign `job` in `rect`, asking where to save; the job is now ours
pub fn save(job: *Job, rect: Document.SelectionRect) void {
    job.target = .{ .rect = rect };
    askWhereToSave(job);
}

/// How `job`'s signature will look in a box `size` points across, drawn at `scale` and
/// turned `rotation_deg` clockwise
pub fn preview(job: *const Job, size: core.geometry.PointPt, scale: f32, rotation_deg: i32) ?Document.RenderedPixmap {
    if (job.window.doc != job.doc) return null;
    var text_buf: [1024]u8 = undefined;
    return job.doc.signaturePreview(size, job.options(&text_buf), job.holder, scale, rotation_deg);
}

fn askWhereToSave(job: *Job) void {
    const w = job.window;
    var name_buf: [std.fs.max_path_bytes]u8 = undefined;
    var stem_buf: [256]u8 = undefined;
    const stem = std.fmt.bufPrintSentinel(&stem_buf, "{s}", .{std.Io.Dir.path.stem(w.session.path orelse "document.pdf")}, 0) catch "document";
    // Translators: the signed copy's file name, from the document's
    const name = i18n.print(&name_buf, tr("%s-signed.pdf"), .{stem.ptr});
    dialogs.showSaveDialog(ui.cast(*c.GtkWindow, w.window), dialogs.fileDialog(tr("Save Signed Copy"), .pdf), name.ptr, Job, job, onSaveChosen);
}

fn onSaveChosen(job: *Job, path: ?[:0]const u8) void {
    const dest = path orelse return job.deinit();
    if (job.window.doc != job.doc) return job.deinit();
    Signing.start(job, dest);
}

/// The lines beside the signature: who, when, why and where
fn details(holder: [:0]const u8, reason: []const u8, location: []const u8, buf: []u8) [:0]const u8 {
    var w: std.Io.Writer = .fixed(buf[0 .. buf.len - 1]);
    var line: [512]u8 = undefined;
    w.writeAll(i18n.print(&line, tr("Digitally signed by %s"), .{holder.ptr})) catch {};
    var when_buf: [128]u8 = undefined;
    if (ui.formatDateAs(@divTrunc(c.g_get_real_time(), std.time.us_per_s), "%x %X", &when_buf)) |when| {
        // Translators: when the document was signed
        w.print("\n{s}", .{i18n.print(&line, tr("Date: %s"), .{when.ptr})}) catch {};
    }
    var arg: [256]u8 = undefined;
    if (reason.len > 0) w.print("\n{s}", .{i18n.print(&line, tr("Reason: %s"), .{sentinel(&arg, reason)})}) catch {};
    if (location.len > 0) w.print("\n{s}", .{i18n.print(&line, tr("Location: %s"), .{sentinel(&arg, location)})}) catch {};
    buf[w.end] = 0;
    return buf[0..w.end :0];
}

fn sentinel(buf: []u8, text: []const u8) [*:0]const u8 {
    const z: [:0]const u8 = std.fmt.bufPrintSentinel(buf, "{s}", .{text}, 0) catch "";
    return z.ptr;
}

/// The row's text without spaces around it
fn trimmed(row: *c.AdwEntryRow) []const u8 {
    return std.mem.trim(u8, std.mem.span(c.gtk_editable_get_text(ui.cast(*c.GtkEditable, row))), " ");
}

/// A row choosing the handwritten signature, at first the newest, from a popover as the
/// page's menu shows them, with None and a way to draw or import more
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
    const saved = signatures.list(gpa);
    defer signatures.freeList(gpa, saved);
    setImage(state, if (saved.len > 0) saved[0] else null);
}

/// Show `path`'s signature, or with none saved, the name typed large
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

/// Built on each opening, as signatures may have been added or removed
fn createPopover(button: ?*c.GtkMenuButton, data: ?*anyopaque) callconv(.c) void {
    const state = ui.cast(*State, data.?);
    const box = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 6);
    const saved = signatures.list(gpa);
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
    // The ink may have changed in it
    ui.connect(popover, "closed", &onPopoverClosed, state);
}

fn onPopoverClosed(_: *c.GtkPopover, data: ?*anyopaque) callconv(.c) void {
    const state = ui.cast(*State, data.?);
    // Another ink may have been chosen in it
    if (!std.meta.eql(state.image_ink, settings.current.signature_ink)) setImage(state, state.image);
}

fn onPicked(btn: *c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    setImage(ui.cast(*State, data.?), signatures.pickedPath(btn) orelse return);
}

fn onManageClicked(_: *c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    const state = ui.cast(*State, data.?);
    if (state.image_button) |b| c.gtk_menu_button_popdown(b);
    const manager = signatures.showManager(gpa, ui.cast(*c.GtkWidget, state.alert)) orelse return;
    // The dialog, and the state with it, lives until the manager closes
    _ = c.g_object_ref(state.alert);
    const saved = signatures.list(gpa);
    defer signatures.freeList(gpa, saved);
    if (state.newest_seen) |n| gpa.free(n);
    state.newest_seen = if (saved.len > 0) gpa.dupeSentinel(u8, saved[0], 0) catch null else null;
    ui.connect(manager, "closed", &onManagerClosed, state);
}

/// A signature just drawn or imported is likely the one wanted; one deleted can't be
fn onManagerClosed(_: *c.AdwDialog, data: ?*anyopaque) callconv(.c) void {
    const state = ui.cast(*State, data.?);
    defer c.g_object_unref(state.alert);
    const saved = signatures.list(gpa);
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
    if (state.cert) |cert| cert.deinit();
    if (state.holder) |h| gpa.free(h);
    if (state.path) |p| gpa.free(p);
    if (state.image) |i| gpa.free(i);
    if (state.newest_seen) |n| gpa.free(n);
    if (state.cards.len > 0) signing.pkcs11.freeFound(gpa, state.cards);
    gpa.destroy(state);
}
