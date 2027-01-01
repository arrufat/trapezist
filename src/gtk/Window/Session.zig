//! Per-tab document file session: opening, password unlock, file watching, and saving.
const Session = @This();

const std = @import("std");
const c = @import("c");
const secret = @import("core").secret;

const Document = @import("core").Document;
const Window = @import("../Window.zig");
const Tab = @import("Tab.zig");
const Canvas = @import("../Canvas.zig");
const keymap = @import("../keymap.zig");
const geometry = @import("core").geometry;
const dialogs = @import("../dialogs.zig");
const settings = @import("../settings.zig");
const recents = @import("../recents.zig");
const covers = @import("../covers.zig");
const draw = @import("../draw.zig");
const ui = @import("../ui.zig");
const async = @import("../async.zig");
const i18n = @import("../i18n.zig");
const Secret = @import("../tools.zig").password.Secret;
const tr = i18n.tr;
const cast = ui.cast;

path: ?[:0]u8 = null,
password: ?[:0]u8 = null,
/// File awaiting its password
pending_pw_path: ?[:0]u8 = null,
/// Run once the file opening opens, through its password prompt: a start-page tool that
/// works on the open document
then: keymap.Action = .none,
monitor: ?*dialogs.FileMonitor = null,
dirty: bool = false,
/// Pending `updateCard`
card_idle: c.guint = 0,
/// Deferred `recents.opened` write flushed in `updateCard` or `savePosition`
card_save_recent: bool = false,
/// Re-render the cover even if its cached PNG is newer than the file on disk
card_force_cover: bool = false,
/// In-flight async initial document open task
opening: ?*InitialOpenTask = null,

fn tab(self: *Session) *Tab {
    return @alignCast(@fieldParentPtr("session", self));
}

fn window(self: *Session) *Window {
    return self.tab().window;
}

/// Its document, shown or not
fn document(self: *Session) ?*Document {
    return self.tab().document();
}

fn shown(self: *Session) bool {
    return self.tab().isShown();
}

pub fn deinit(self: *Session) void {
    if (self.opening) |t| {
        self.opening = null;
        t.cancelAndWait();
    }
    self.forget();
    if (self.pending_pw_path) |p| self.window().allocator.free(p);
    self.pending_pw_path = null;
}

/// True while `path` is being opened in the background
pub fn isOpening(self: *const Session, path: []const u8) bool {
    const t = self.opening orelse return false;
    return std.mem.eql(u8, t.state().path, path);
}

fn cancelOpening(self: *Session) void {
    if (self.opening) |t| {
        self.opening = null;
        t.cancel();
    }
}

/// Forget the file as its document closes
pub fn forget(self: *Session) void {
    self.cancelOpening();
    const allocator = self.window().allocator;
    self.watch(null);
    ui.removeSource(&self.card_idle);
    self.card_save_recent = false;
    if (self.path) |p| allocator.free(p);
    secret.free(allocator, self.password);
    self.path = null;
    self.password = null;
    self.dirty = false;
    self.window().tabs.syncInhibit();
}

pub fn open(self: *Session, path_z: [:0]const u8) void {
    self.openThen(path_z, .none);
}

/// Open `path_z`, then run `action` on it, once its password is given if it asks for one
pub fn openThen(self: *Session, path_z: [:0]const u8, action: keymap.Action) void {
    self.then = action;
    self.load(path_z, null, false);
}

/// Open `path_z` with an already known password, e.g. a copy just protected
pub fn openUnlocked(self: *Session, path_z: [:0]const u8, password_z: ?[:0]const u8) void {
    self.then = .none;
    self.load(path_z, password_z, false);
}

/// Open `path_z`, a copy of the open file, with its password
pub fn openCopy(self: *Session, path_z: [:0]const u8) void {
    var same: Secret = .{};
    defer same.clear();
    if (self.password) |pw| same.set(pw);
    self.openUnlocked(path_z, same.nonEmpty());
}

/// Open the file again, for its saved state
pub fn reload(self: *Session) void {
    const allocator = self.window().allocator;
    const path = self.path orelse return;
    const copy = allocator.dupeSentinel(u8, path, 0) catch return;
    defer allocator.free(copy);
    const pw_copy: ?[:0]u8 = if (self.password) |pw| allocator.dupeSentinel(u8, pw, 0) catch null else null;
    defer secret.free(allocator, pw_copy);
    self.load(copy, pw_copy, true);
}

/// Open the initial document on a worker thread so the window presents before MuPDF finishes loading.
pub fn openAsyncInitial(self: *Session, path_z: [:0]const u8) void {
    const w = self.window();
    self.cancelOpening();
    const dup = w.allocator.dupeSentinel(u8, path_z, 0) catch return self.open(path_z);
    self.opening = InitialOpenTask.start(std.heap.c_allocator, w.io, .{
        .allocator = w.allocator,
        .io = w.io,
        .path = dup,
        .layout = bookLayout(),
        .owner = self,
    }, .{
        .work = InitialOpenJob.work,
        .on_done = InitialOpenJob.done,
        .deinit = InitialOpenJob.deinit,
    }) catch {
        w.allocator.free(dup);
        self.open(path_z);
        return;
    };
}

const InitialOpenJob = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    path: [:0]u8,
    layout: Document.BookLayout,
    owner: *Session,
    doc: ?*Document = null,
    err: anyerror = error.OpenFailed,
    err_buf: [256]u8 = @splat(0),

    fn work(job: *InitialOpenJob, _: *const std.atomic.Value(bool)) void {
        job.doc = Document.openWithLayout(job.allocator, job.io, job.path, null, job.layout, Document.default_store, &job.err_buf) catch |err| {
            job.err = err;
            return;
        };
    }

    fn done(job: *InitialOpenJob) void {
        const self = job.owner;
        self.opening = null;
        if (job.doc) |doc| {
            job.doc = null;
            self.finishOpen(doc, job.path, null, false, .{ .x = 0.0, .y = 0.0 });
            return;
        }
        self.handleOpenError(job.path, null, false, job.err, &job.err_buf, true);
    }

    fn deinit(_: std.mem.Allocator, job: *InitialOpenJob) void {
        if (job.doc) |d| d.deinit();
        job.allocator.free(job.path);
    }
};

const InitialOpenTask = async.Task(InitialOpenJob);

/// Open `path_z`, asking for a password if needed; reloading keeps the view and errors quiet
fn load(self: *Session, path_z: [:0]const u8, password_z: ?[:0]const u8, reloading: bool) void {
    self.cancelOpening();
    const w = self.window();
    const prev = if (reloading) Canvas.getScroll(w.canvas) else geometry.ScrollPos{ .x = 0.0, .y = 0.0 };

    var err_buf: [256]u8 = @splat(0);
    const previewed = if (reloading or password_z != null or !self.shown()) null else w.preview.take(path_z);
    const new_doc = if (previewed) |d| d else Document.openWithLayout(w.allocator, w.io, path_z, password_z, bookLayout(), Document.default_store, &err_buf) catch |err| {
        self.handleOpenError(path_z, password_z, reloading, err, &err_buf, false);
        return;
    };
    self.finishOpen(new_doc, path_z, password_z, reloading, prev);
}

fn handleOpenError(
    self: *Session,
    path_z: [:0]const u8,
    password_z: ?[:0]const u8,
    reloading: bool,
    err: anyerror,
    err_buf: *const [256]u8,
    fallback_to_start: bool,
) void {
    const w = self.window();
    const t = self.tab();
    if (err == Document.OpenError.NeedsPassword and !reloading) {
        if (recents.needsPassword(w.allocator, w.io, path_z)) Window.refreshRecents();
        if (self.pending_pw_path) |old| w.allocator.free(old);
        self.pending_pw_path = w.allocator.dupeSentinel(u8, path_z, 0) catch return;
        const body: [*:0]const u8 = if (password_z != null)
            tr("Incorrect password. Try again.")
        else
            tr("Enter the password to open this document.");
        if (c.gtk_widget_get_visible(cast(*c.GtkWidget, w.window)) == 0)
            c.gtk_window_present(cast(*c.GtkWindow, w.window));
        dialogs.promptPasswordCancelable(cast(*c.GtkWidget, w.window), body, Session, self, onPasswordSubmitted, onPasswordCancelled);
        return;
    }
    const reason = std.mem.sliceTo(err_buf, 0);
    std.log.warn("couldn't open {s}: {s}", .{ path_z, if (reason.len > 0) reason else @errorName(err) });
    if (!reloading) {
        self.then = .none;
        if (t.isRecents()) t.from_start = false;
        if (fallback_to_start and self.shown() and w.doc == null) w.showStart(null, null, null);
        w.showToast(tr("Couldn't open the document"));
        w.tabs.dropPending(t);
    }
}

fn finishOpen(
    self: *Session,
    new_doc: *Document,
    path_z: [:0]const u8,
    password_z: ?[:0]const u8,
    reloading: bool,
    prev: geometry.ScrollPos,
) void {
    const w = self.window();
    const t = self.tab();
    if (!self.shown() and t.page != null and self.path != null) {
        if (t.doc) |old| old.deinit();
        t.doc = new_doc;
        t.updatePage();
        return;
    }
    if (!self.shown() or t.page == null) {
        if (!w.tabs.attach(t)) return self.keep(new_doc, path_z, password_z);
    }
    w.closeDocument(true);
    self.path = w.allocator.dupeSentinel(u8, path_z, 0) catch null;
    self.password = if (password_z) |pw| w.allocator.dupeSentinel(u8, pw, 0) catch null else null;
    self.watch(path_z);
    w.showDocument(new_doc, if (reloading) .{ .reloaded = prev } else .opened);
    if (reloading) return;
    if (self.remember()) |pos| w.showReadingPosition(pos);
    const then = self.then;
    self.then = .none;
    if (then != .none) w.executeAction(then);
}

/// Keep `new_doc`, opened while work goes on in the shown tab, in its tab till selected
fn keep(self: *Session, new_doc: *Document, path_z: [:0]const u8, password_z: ?[:0]const u8) void {
    const w = self.window();
    const t = self.tab();
    self.then = .none;
    t.doc = new_doc;
    self.path = w.allocator.dupeSentinel(u8, path_z, 0) catch null;
    self.password = if (password_z) |pw| w.allocator.dupeSentinel(u8, pw, 0) catch null else null;
    self.watch(path_z);
    var parked: Tab.Parked = .of(&w.layout, .init(w.allocator));
    parked.position = self.remember();
    t.parked = parked;
    t.updatePage();
}

/// How books are laid out, as set in Preferences
fn bookLayout() Document.BookLayout {
    return .{
        .em = @floatFromInt(settings.current.ebook_font_size),
        .document_css = settings.current.ebook_publisher_styles,
        .font = settings.current.ebook_font_family,
    };
}

/// Background document open job for start-page preview and full-text search.
pub const OpenJob = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    path: [:0]u8,
    store: usize,
    doc: ?*Document = null,
    on_opened: *const fn (?*anyopaque, [:0]const u8, ?*Document) void,
    userdata: ?*anyopaque,

    fn work(job: *OpenJob, _: *const std.atomic.Value(bool)) void {
        var err_buf: [256]u8 = @splat(0);
        job.doc = Document.openWithLayout(job.allocator, job.io, job.path, null, bookLayout(), job.store, &err_buf) catch |err| blk: {
            std.log.scoped(.opener).info("can't open {s}: {s}", .{ job.path, @errorName(err) });
            break :blk null;
        };
    }

    fn done(job: *OpenJob) void {
        const doc = job.doc;
        job.doc = null;
        job.on_opened(job.userdata, job.path, doc);
    }

    fn deinit(allocator: std.mem.Allocator, job: *OpenJob) void {
        if (job.doc) |d| d.deinit();
        allocator.free(job.path);
    }
};

pub const OpenTask = async.Task(OpenJob);

/// Open `path` on a background thread with `store` bytes of MuPDF cache; delivers result on the main thread.
pub fn openAsync(
    allocator: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
    store: usize,
    on_opened: *const fn (?*anyopaque, [:0]const u8, ?*Document) void,
    userdata: ?*anyopaque,
) !*OpenTask {
    const dup = try allocator.dupeSentinel(u8, path, 0);
    errdefer allocator.free(dup);
    return OpenTask.start(allocator, io, .{
        .allocator = allocator,
        .io = io,
        .path = dup,
        .store = store,
        .on_opened = on_opened,
        .userdata = userdata,
    }, .{
        .work = OpenJob.work,
        .on_done = OpenJob.done,
        .deinit = OpenJob.deinit,
    });
}

/// Look up where reading stopped now, and defer writing `recents.ini` until idle.
fn remember(self: *Session) ?recents.Position {
    const w = self.window();
    const path = self.path orelse return null;
    const pos = recents.positionOf(w.allocator, w.io, path);
    self.card_save_recent = true;
    self.updateCardSoon(false);
    return pos;
}

/// Write any deferred `recents.opened` entry (along with annotation count) in a single atomic write.
pub fn flushRecent(self: *Session) void {
    if (!self.card_save_recent) return;
    self.card_save_recent = false;
    const w = self.window();
    const path = self.path orelse return;
    const d = self.document() orelse return;
    var title_buf: [512]u8 = undefined;
    var author_buf: [256]u8 = undefined;
    var format_buf: [64]u8 = undefined;
    recents.opened(w.allocator, w.io, path, d.pageCount(), .{
        .title = d.title(&title_buf),
        .author = d.metadata("info:Author", &author_buf),
        .format = d.metadata("format", &format_buf),
        .annotations = d.annotationCount(),
        .locked = self.password != null,
    });
    if (c.g_filename_to_uri(path.ptr, null, null)) |uri| {
        defer c.g_free(uri);
        _ = c.gtk_recent_manager_add_item(c.gtk_recent_manager_get_default(), uri);
    }
}

/// Once the pages on screen are drawn, as a save may have changed the first page
fn updateCardSoon(self: *Session, force_cover: bool) void {
    self.card_force_cover = self.card_force_cover or force_cover;
    if (self.card_idle == 0) self.card_idle = c.g_idle_add_full(c.G_PRIORITY_LOW, &onCardIdle, self, null);
}

fn onCardIdle(userdata: ?*anyopaque) callconv(.c) c.gboolean {
    const self: *Session = cast(*Session, userdata orelse return c.G_SOURCE_REMOVE);
    self.card_idle = 0;
    self.updateCard();
    return c.G_SOURCE_REMOVE;
}

/// The start page card's cover and annotation count, as saved
fn updateCard(self: *Session) void {
    const force = self.card_force_cover;
    self.card_force_cover = false;
    const w = self.window();
    if (force or (self.path != null and !covers.isFresh(w.io, self.path.?, .cover))) {
        self.drawPicture(.cover, 0);
    }
    if (self.card_save_recent) {
        self.flushRecent();
    } else if (self.document()) |d| {
        if (self.path) |path| recents.annotated(w.allocator, w.io, path, d.annotationCount());
    }
    Window.refreshRecents();
}

/// Page `page_index`, for the start page's recent documents
pub fn drawPicture(self: *Session, picture: covers.Picture, page_index: usize) void {
    // Don't cache decrypted pages of password-protected files as plaintext PNGs
    if (self.password != null) return;
    const d = self.document() orelse return;
    const path = self.path orelse return;
    const pix = d.renderPageTransient(d.root_ctx, page_index, covers.cover_px.w, covers.cover_px.h, false) orelse return;
    const texture = draw.textureFromRgba(pix.samples, pix.len, pix.width, pix.height, pix.stride, true, &Document.freeSamples) orelse return;
    defer draw.unref(texture);
    covers.save(self.window().io, path, picture, texture);
}

fn onPasswordSubmitted(self: *Session, pw: [:0]const u8) void {
    const path = self.pending_pw_path orelse return;
    self.pending_pw_path = null;
    // Freed by the time it returns, should the document not open in a tab of its own
    const allocator = self.window().allocator;
    defer allocator.free(path);
    self.load(path, pw, false);
}

/// The password prompt dismissed: the document doesn't open, nor does its tab
fn onPasswordCancelled(self: *Session) void {
    const w = self.window();
    if (self.pending_pw_path) |old| {
        w.allocator.free(old);
        self.pending_pw_path = null;
    }
    self.then = .none;
    const t = self.tab();
    t.from_start = false;
    if (w.doc == null) w.showStart(null, null, null);
    w.tabs.dropPending(t);
}

/// Watch `path` for external changes to auto-reload, replacing any previous watch
pub fn watch(self: *Session, path: ?[:0]const u8) void {
    if (self.monitor) |fm| fm.destroy();
    self.monitor = if (path) |p| dialogs.FileMonitor.create(p.ptr, &onChangedOnDisk, self) else null;
}

fn onChangedOnDisk(userdata: ?*anyopaque) void {
    const self: *Session = cast(*Session, userdata orelse return);
    if (self.dirty) {
        self.window().showToast(tr("File changed on disk. Your edits are kept."));
        return;
    }
    self.reload();
}

/// Reopen a book with the settings' text size and typeface, keeping the words in view
pub fn reflow(self: *Session) void {
    const w = self.window();
    if (!self.shown()) {
        if (self.document()) |d| if (d.isReflowable()) {
            self.tab().reflow_pending = true;
        };
        return;
    }
    const doc = w.doc orelse return;
    if (!doc.isReflowable()) return;
    const old_count = w.layout.pageCount();
    if (old_count == 0) return;

    const top = w.hitTestViewport(w.layout.viewport_width * 0.5, 1.0);
    const old_page = if (top) |h| h.page_index else w.currentPage();
    const from_y: f32 = if (top) |h| h.y_pt else 0.0;
    const needle = doc.wordsFrom(w.allocator, old_page, from_y);
    defer if (needle) |n| w.allocator.free(n);

    self.reload();
    const new_doc = w.doc orelse return;
    const new_count = w.layout.pageCount();
    if (new_count == 0) return;
    const guess = @min(new_count - 1, old_page * new_count / old_count);
    if (needle) |n| if (new_doc.findNear(w.allocator, n, guess)) |m| {
        return w.showPageAt(m.page_index, m.rect.y0);
    };
    w.showPage(guess);
}

pub fn setDirty(self: *Session, dirty: bool) void {
    const w = self.window();
    const changed = self.dirty != dirty;
    self.dirty = dirty;
    if (changed) {
        w.tabs.syncInhibit();
        if (self.shown() and self.path != null) w.updateWindowTitle() else self.tab().updatePage();
    }
    if (!self.shown()) return;
    w.syncSave();
    w.annotator.updateUndoRedoState();
}

/// Null unless a PDF is open; commits any text being typed or drawing first
pub fn prepareSave(self: *Session) ?*Document {
    const w = self.window();
    if (self.shown()) w.annotator.finishPending();
    const d = self.document() orelse return null;
    if (!d.isPdf()) {
        w.showToast(tr("Only PDFs can be saved"));
        return null;
    }
    return d;
}

pub fn save(self: *Session) void {
    const w = self.window();
    if (self.shown() and w.annotator.askWholeFont(.save)) return;
    const doc = self.prepareSave() orelse return;
    if (!doc.hasUnsavedChanges()) {
        self.setDirty(false);
        return;
    }
    const path = self.path orelse return;

    // Unwatch during our own write to avoid auto-reload
    self.watch(null);
    var resume_monitor = true;
    defer if (resume_monitor) self.watch(path);

    if (doc.canSaveIncrementally()) {
        doc.save(path, true) catch {
            w.showDocErrorFor(doc, tr("Couldn't save the PDF"));
            return;
        };
        self.setDirty(false);
        self.updateCardSoon(true);
        if (!self.shown()) return;
        w.comparing.refresh();
        w.sidebar.refreshSignatures(w.io, path, self.password);
        return;
    }

    // Else written whole, moved over the file, which the document can't read on from
    doc.save(path, false) catch {
        w.showDocErrorFor(doc, tr("Couldn't save the PDF"));
        return;
    };

    if (self.shown()) resume_monitor = false;
    self.setDirty(false);
    self.reload();
    self.updateCardSoon(true);
}

pub fn saveAs(self: *Session) void {
    const w = self.window();
    if (self.shown() and w.annotator.askWholeFont(.save_as)) return;
    _ = self.prepareSave() orelse return;
    var name_buf: [256]u8 = undefined;
    const name_z: [:0]const u8 = if (self.path) |p|
        ui.copyZ(&name_buf, std.Io.Dir.path.basename(p)) orelse "document.pdf"
    else
        "document.pdf";
    dialogs.showSaveDialog(cast(*c.GtkWindow, w.window), dialogs.fileDialog(tr("Save PDF As"), .pdf), name_z.ptr, Session, self, onSaveAsChosen);
}

fn onSaveAsChosen(self: *Session, dest: [:0]const u8) void {
    const w = self.window();
    const doc = self.document() orelse return;
    if (dest.len == 0) return;

    self.watch(null);
    doc.save(dest, false) catch {
        self.watch(self.path);
        w.showDocErrorFor(doc, tr("Couldn't save the PDF"));
        return;
    };

    if (self.path) |old| w.allocator.free(old);
    self.path = w.allocator.dupeSentinel(u8, dest, 0) catch null;
    self.setDirty(false);
    self.reload();
    _ = self.remember();
}
