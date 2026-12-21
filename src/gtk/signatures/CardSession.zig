//! Smart-card PKCS#11 certificate discovery, source selection, and PIN unlock session.
const CardSession = @This();

const std = @import("std");
const c = @import("c");
const signing = @import("core").signing;
const async = @import("../async.zig");
const settings = @import("../settings.zig");
const ui = @import("../ui.zig");
const i18n = @import("../i18n.zig");
const tr = i18n.tr;

const gpa = std.heap.c_allocator;

pub const scheme = "pkcs11:";

pub const Callbacks = struct {
    on_source_changed: *const fn (*anyopaque) void,
    on_unlocking: *const fn (*anyopaque, bool) void,
    on_unlocked: *const fn (*anyopaque, *const signing.pkcs11.Found, signing.CardError!signing.Certificate) void,
};

const SearchWork = struct {
    session: *CardSession,
    alert: *c.AdwAlertDialog,
    io: std.Io,
    module: ?[:0]u8,
    found: []signing.pkcs11.Found = &.{},
};
const SearchTask = async.Task(SearchWork);

const UnlockWork = struct {
    session: *CardSession,
    alert: *c.AdwAlertDialog,
    io: std.Io,
    /// Borrowed from `session.cards`, kept alive by `alert`'s reference.
    found: *const signing.pkcs11.Found,
    pin: ?[]u8 = null,
    result: signing.CardError!signing.Certificate = error.TokenFailed,
};
const UnlockTask = async.Task(UnlockWork);

io: std.Io,
alert: *c.AdwAlertDialog,
source: *c.AdwComboRow,
cards: []signing.pkcs11.Found = &.{},
/// Selected index into `cards`, or null when the certificate file source is selected.
selected: ?usize = null,
unlocking: bool = false,
search_task: ?*SearchTask = null,
unlock_task: ?*UnlockTask = null,
owner: *anyopaque,
cb: Callbacks,

pub fn init(io: std.Io, alert: *c.AdwAlertDialog, source: *c.AdwComboRow, owner: *anyopaque, cb: Callbacks) CardSession {
    return .{
        .io = io,
        .alert = alert,
        .source = source,
        .owner = owner,
        .cb = cb,
    };
}

/// Discover certificates on connected smart cards in the background.
pub fn startSearch(self: *CardSession, module: ?[:0]const u8) void {
    const mod_copy = if (module) |m| gpa.dupeSentinel(u8, m, 0) catch return else null;
    _ = c.g_object_ref(self.alert);
    self.search_task = SearchTask.start(gpa, self.io, .{
        .session = self,
        .alert = self.alert,
        .io = self.io,
        .module = mod_copy,
    }, .{
        .work = &runSearch,
        .on_done = &onSearchDone,
        .deinit = &deinitSearch,
    }) catch {
        if (mod_copy) |m| gpa.free(m);
        c.g_object_unref(self.alert);
        return;
    };
}

/// Currently selected smart-card certificate, or null when using a PKCS#12 file.
pub fn current(self: *const CardSession) ?*const signing.pkcs11.Found {
    const i = self.selected orelse return null;
    return &self.cards[i];
}

/// True if any discovered card holds a document-signing certificate.
pub fn hasDocumentCard(self: *const CardSession) bool {
    for (self.cards) |f| if (f.for_documents) return true;
    return false;
}

/// Log in to `found`'s token in the background with `pin` (null for PIN pad or no login).
pub fn unlock(self: *CardSession, found: *const signing.pkcs11.Found, pin: ?[]const u8) bool {
    if (self.unlocking) return false;
    const pin_copy = if (pin) |p| gpa.dupe(u8, p) catch return false else null;
    _ = c.g_object_ref(self.alert);
    self.unlock_task = UnlockTask.start(gpa, self.io, .{
        .session = self,
        .alert = self.alert,
        .io = self.io,
        .found = found,
        .pin = pin_copy,
    }, .{
        .work = &runUnlock,
        .on_done = &onUnlockDone,
        .deinit = &deinitUnlock,
    }) catch {
        if (pin_copy) |p| {
            std.crypto.secureZero(u8, p);
            gpa.free(p);
        }
        c.g_object_unref(self.alert);
        return false;
    };
    self.setUnlocking(true);
    return true;
}

/// Cancel pending background card discovery and PIN unlock tasks.
pub fn cancel(self: *CardSession) void {
    if (self.search_task) |t| {
        self.search_task = null;
        t.cancel();
    }
    if (self.unlock_task) |t| {
        self.unlock_task = null;
        t.cancel();
    }
}

pub fn deinit(self: *CardSession) void {
    self.cancel();
    if (self.cards.len > 0) {
        signing.pkcs11.freeFound(gpa, self.cards);
        self.cards = &.{};
    }
}

/// User-facing error text for a smart-card unlock failure.
pub fn errorMessage(err: signing.CardError) [*:0]const u8 {
    return switch (err) {
        error.WrongPin => tr("Wrong PIN"),
        error.PinLocked => tr("The card's PIN is locked"),
        error.NoKey => tr("The card has no key for this certificate"),
        else => tr("The card can't be read"),
    };
}

fn runSearch(w: *SearchWork, _: *const std.atomic.Value(bool)) void {
    w.found = signing.cardCertificates(gpa, w.io, w.module) catch &.{};
}

fn onSearchDone(w: *SearchWork) void {
    const self = w.session;
    self.search_task = null;
    const found = w.found;
    w.found = &.{};
    self.showCards(found);
}

fn deinitSearch(_: std.mem.Allocator, w: *SearchWork) void {
    if (w.found.len > 0) signing.pkcs11.freeFound(gpa, w.found);
    if (w.module) |m| gpa.free(m);
    ui.unrefLater(w.alert);
}

fn showCards(self: *CardSession, found: []signing.pkcs11.Found) void {
    if (found.len == 0) return signing.pkcs11.freeFound(gpa, found);
    std.mem.sort(signing.pkcs11.Found, found, {}, struct {
        fn before(_: void, a: signing.pkcs11.Found, b: signing.pkcs11.Found) bool {
            return a.for_documents and !b.for_documents;
        }
    }.before);
    self.cards = found;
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
    c.adw_combo_row_set_model(self.source, ui.cast(*c.GListModel, names));
    c.adw_combo_row_set_selected(self.source, chosen);
    c.gtk_widget_set_visible(ui.cast(*c.GtkWidget, self.source), 1);
    ui.connect(self.source, "notify::selected", &onSourceChosen, self);
    if (chosen != 0) self.applySelection();
}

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
    ui.cast(*CardSession, data.?).applySelection();
}

fn applySelection(self: *CardSession) void {
    const i = c.adw_combo_row_get_selected(self.source);
    self.selected = if (i >= 1 and i <= self.cards.len) i - 1 else null;
    self.cb.on_source_changed(self.owner);
}

fn runUnlock(w: *UnlockWork, _: *const std.atomic.Value(bool)) void {
    w.result = signing.Certificate.openCard(w.io, w.found, w.pin);
}

fn onUnlockDone(w: *UnlockWork) void {
    const self = w.session;
    self.unlock_task = null;
    self.setUnlocking(false);
    const res = w.result;
    w.result = error.TokenFailed;
    self.cb.on_unlocked(self.owner, w.found, res);
}

fn deinitUnlock(_: std.mem.Allocator, w: *UnlockWork) void {
    if (w.result) |cert| cert.deinit() else |_| {}
    if (w.pin) |p| {
        std.crypto.secureZero(u8, p);
        gpa.free(p);
    }
    ui.unrefLater(w.alert);
}

fn setUnlocking(self: *CardSession, on: bool) void {
    self.unlocking = on;
    c.gtk_widget_set_sensitive(ui.cast(*c.GtkWidget, self.source), @intFromBool(!on));
    self.cb.on_unlocking(self.owner, on);
}
