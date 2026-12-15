//! The open document's file: opening (with password), watching, saving, and asking about
//! unsaved changes on close
const Session = @This();

const std = @import("std");
const c = @import("c");

const Document = @import("core").Document;
const Window = @import("../Window.zig");
const Canvas = @import("../Canvas.zig");
const keymap = @import("../keymap.zig");
const geometry = @import("core").geometry;
const dialogs = @import("../dialogs.zig");
const settings = @import("../settings.zig");
const recents = @import("../recents.zig");
const draw = @import("../draw.zig");
const ui = @import("../ui.zig");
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
/// Asks the session to hold off logging out while `dirty`
inhibit_cookie: c.guint = 0,
/// The user chose to close despite unsaved changes
force_close: bool = false,
/// What goes once unsaved changes are settled
closing: enum { window, document } = .window,
/// Pending `updateCard`
card_idle: c.guint = 0,

fn window(self: *Session) *Window {
    return @fieldParentPtr("session", self);
}

pub fn deinit(self: *Session) void {
    self.forget();
    if (self.pending_pw_path) |p| self.window().allocator.free(p);
    self.pending_pw_path = null;
}

/// Forget the file as its document closes
pub fn forget(self: *Session) void {
    const allocator = self.window().allocator;
    self.watch(null);
    if (self.card_idle != 0) _ = c.g_source_remove(self.card_idle);
    self.card_idle = 0;
    if (self.path) |p| allocator.free(p);
    if (self.password) |pw| allocator.free(pw);
    self.path = null;
    self.password = null;
    self.dirty = false;
    self.syncInhibit();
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

/// Open `path_z`, a copy of the open file written elsewhere, with its password; copied,
/// as opening forgets it
pub fn openCopy(self: *Session, path_z: [:0]const u8) void {
    var same: Secret = .{};
    defer same.clear();
    if (self.password) |pw| same.set(pw);
    self.openUnlocked(path_z, same.nonEmpty());
}

/// Returns false if `file` has no local path
pub fn openGFile(self: *Session, file: *c.GFile) bool {
    const path_ptr = c.g_file_get_path(file) orelse return false;
    defer c.g_free(path_ptr);
    self.open(std.mem.span(path_ptr));
    return true;
}

/// Open the file again, for its saved state
pub fn reload(self: *Session) void {
    const allocator = self.window().allocator;
    const path = self.path orelse return;
    const copy = allocator.dupeSentinel(u8, path, 0) catch return;
    defer allocator.free(copy);
    const pw_copy: ?[:0]u8 = if (self.password) |pw| allocator.dupeSentinel(u8, pw, 0) catch null else null;
    defer if (pw_copy) |buf| allocator.free(buf);
    self.load(copy, pw_copy, true);
}

/// Open `path_z`, asking for a password if needed. Reloading keeps the view and stays
/// quiet if the file can't be read
fn load(self: *Session, path_z: [:0]const u8, password_z: ?[:0]const u8, reloading: bool) void {
    const w = self.window();
    const prev = if (reloading) Canvas.getScroll(w.canvas) else geometry.ScrollPos{ .x = 0.0, .y = 0.0 };

    var err_buf: [256]u8 = @splat(0);
    // Already open if the start page was previewing it
    const previewed = if (reloading or password_z != null) null else w.preview.take(path_z);
    const doc = if (previewed) |d| d else Document.openWithLayout(w.allocator, w.io, path_z, password_z, bookLayout(), Document.default_store, &err_buf) catch |err| {
        if (err == Document.OpenError.NeedsPassword and !reloading) {
            // Its card shows it, should it never open
            if (recents.needsPassword(w.allocator, path_z)) Window.refreshRecents();
            if (self.pending_pw_path) |old| w.allocator.free(old);
            self.pending_pw_path = w.allocator.dupeSentinel(u8, path_z, 0) catch return;
            const body: [*:0]const u8 = if (password_z != null)
                tr("Incorrect password. Try again.")
            else
                tr("Enter the password to open this document.");
            dialogs.promptPassword(cast(*c.GtkWidget, w.window), body, Session, self, onPasswordSubmitted);
            return;
        }
        const reason = std.mem.sliceTo(&err_buf, 0);
        std.log.warn("couldn't open {s}: {s}", .{ path_z, if (reason.len > 0) reason else @errorName(err) });
        if (!reloading) {
            self.then = .none;
            w.showToast(tr("Couldn't open the document"));
        }
        return;
    };

    w.closeDocument(true);
    self.path = w.allocator.dupeSentinel(u8, path_z, 0) catch null;
    self.password = if (password_z) |pw| w.allocator.dupeSentinel(u8, pw, 0) catch null else null;
    self.watch(path_z);
    w.showDocument(doc, if (reloading) prev else null);
    if (reloading) return;
    self.remember(true);
    const then = self.then;
    self.then = .none;
    if (then != .none) w.executeAction(then);
}

/// How books are laid out, as set in Preferences
pub fn bookLayout() Document.BookLayout {
    return .{
        .em = @floatFromInt(settings.current.ebook_font_size),
        .document_css = settings.current.ebook_publisher_styles,
        .font = settings.current.ebook_font_family,
    };
}

/// Put the document first in the recent ones, and maybe go back to where reading stopped
fn remember(self: *Session, restore: bool) void {
    const w = self.window();
    const path = self.path orelse return;
    const doc = w.doc orelse return;
    var title_buf: [512]u8 = undefined;
    var author_buf: [256]u8 = undefined;
    var format_buf: [64]u8 = undefined;
    const pos = recents.opened(w.allocator, path, doc.pageCount(), .{
        .title = doc.title(&title_buf),
        .author = doc.metadata("info:Author", &author_buf),
        .format = doc.metadata("format", &format_buf),
        .locked = self.password != null,
    });
    if (restore) if (pos) |p| w.showReadingPosition(p);
    // The desktop's too, for Files' Recent and other apps' file choosers
    if (c.g_filename_to_uri(path.ptr, null, null)) |uri| {
        defer c.g_free(uri);
        _ = c.gtk_recent_manager_add_item(c.gtk_recent_manager_get_default(), uri);
    }
    // Start pages show it first once its cover is drawn
    self.updateCardSoon();
}

/// Once the pages on screen are drawn, as a save may have changed the first page
fn updateCardSoon(self: *Session) void {
    if (self.card_idle == 0) self.card_idle = c.g_idle_add_full(c.G_PRIORITY_LOW, &onCardIdle, self, null);
}

fn onCardIdle(userdata: ?*anyopaque) callconv(.c) c.gboolean {
    const self: *Session = cast(*Session, userdata orelse return c.G_SOURCE_REMOVE);
    self.card_idle = 0;
    self.updateCard();
    return c.G_SOURCE_REMOVE;
}

/// What the start page's card shows of the document as saved: its cover and how many
/// annotations it has
fn updateCard(self: *Session) void {
    self.drawPicture(.cover, 0);
    const w = self.window();
    if (w.doc) |doc| if (self.path) |path| recents.annotated(w.allocator, path, doc.annotationCount());
    Window.refreshRecents();
}

/// Page `page_index`, for the start page's recent documents
pub fn drawPicture(self: *Session, picture: recents.Picture, page_index: usize) void {
    const w = self.window();
    const doc = w.doc orelse return;
    const path = self.path orelse return;
    const pix = doc.renderPageTransient(doc.root_ctx, page_index, recents.cover_px.w, recents.cover_px.h, false) orelse return;
    const texture = draw.textureFromRgba(pix.samples, pix.len, pix.width, pix.height, pix.stride, true, &Document.freeSamples) orelse return;
    defer draw.unref(texture);
    recents.savePicture(path, picture, texture);
}

fn onPasswordSubmitted(self: *Session, pw: [:0]const u8) void {
    const path = self.pending_pw_path orelse return;
    self.pending_pw_path = null;
    defer self.window().allocator.free(path);
    self.load(path, pw, false);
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

/// Reopen a book with the settings' text size and typeface, keeping the words at the
/// top of the view; page numbers change on reflow
pub fn reflow(self: *Session) void {
    const w = self.window();
    const doc = w.doc orelse return;
    if (!doc.isReflowable()) return;
    const old_count = w.layout.pageCount();
    if (old_count == 0) return;

    // Reading position: the top of the view, or of the page shown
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
    self.dirty = dirty;
    self.syncInhibit();
    w.updateWindowTitle();
    w.annot_bar.setDirty(dirty);
    ui.setActionEnabled(cast(*c.GActionMap, w.window), "save", dirty);
    w.annotator.updateUndoRedoState();
}

/// Logging out, the desktop names the window with unsaved changes and offers to go back
/// to it; closing the window still asks about them
fn syncInhibit(self: *Session) void {
    const app = cast(*c.GtkApplication, c.g_application_get_default() orelse return);
    if (self.dirty and self.inhibit_cookie == 0) {
        const win = cast(*c.GtkWindow, self.window().window);
        self.inhibit_cookie = c.gtk_application_inhibit(app, win, c.GTK_APPLICATION_INHIBIT_LOGOUT, tr("There are unsaved changes"));
    } else if (!self.dirty and self.inhibit_cookie != 0) {
        c.gtk_application_uninhibit(app, self.inhibit_cookie);
        self.inhibit_cookie = 0;
    }
}

/// Null unless a PDF is open; commits any text being typed or drawing first
pub fn prepareSave(self: *Session) ?*Document {
    const w = self.window();
    w.annotator.finishPending();
    const doc = w.doc orelse return null;
    if (!doc.isPdf()) {
        w.showToast(tr("Only PDFs can be saved"));
        return null;
    }
    return doc;
}

pub fn save(self: *Session) void {
    const w = self.window();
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
            w.showDocError(tr("Couldn't save the PDF"));
            return;
        };
        self.setDirty(false);
        self.updateCardSoon();
        w.comparing.refresh();
        // Signatures from before now cover less of the file
        w.sidebar.refreshSignatures(w.io, path, self.password);
        return;
    }

    // Else written whole, moved over the file, which the document can't read on from
    doc.save(path, false) catch {
        w.showDocError(tr("Couldn't save the PDF"));
        return;
    };

    resume_monitor = false;
    self.setDirty(false);
    self.reload();
    self.updateCardSoon();
}

pub fn saveAs(self: *Session) void {
    const w = self.window();
    _ = self.prepareSave() orelse return;
    var name_buf: [256]u8 = undefined;
    const name_z: [:0]const u8 = if (self.path) |p|
        std.mem.printSentinel(&name_buf, "{s}", .{std.Io.Dir.path.basename(p)}, 0) catch "document.pdf"
    else
        "document.pdf";
    dialogs.showSaveDialog(cast(*c.GtkWindow, w.window), dialogs.fileDialog(tr("Save PDF As"), .pdf), name_z.ptr, Session, self, onSaveAsChosen);
}

fn onSaveAsChosen(self: *Session, dest: [:0]const u8) void {
    const w = self.window();
    const doc = w.doc orelse return;
    if (dest.len == 0) return;

    self.watch(null);
    doc.save(dest, false) catch {
        self.watch(self.path);
        w.showDocError(tr("Couldn't save the PDF"));
        return;
    };

    if (self.path) |old| w.allocator.free(old);
    self.path = w.allocator.dupeSentinel(u8, dest, 0) catch null;
    self.setDirty(false);
    self.reload();
    self.remember(false);
}

pub fn showOpenDialog(self: *Session) void {
    const w = self.window();
    dialogs.showOpenDialog(cast(*c.GtkWindow, w.window), dialogs.fileDialog(tr("Open Document"), .documents), Session, self, open);
}

pub fn onFileDrop(target: *c.GtkDropTarget, value: *const c.GValue, _: f64, _: f64, userdata: ?*anyopaque) callconv(.c) c.gboolean {
    const self: *Session = cast(*Session, userdata orelse return 0);
    // Ignore images dragged out of a document
    if (c.gtk_drop_target_get_current_drop(target)) |drop| {
        if (c.gdk_drop_get_drag(drop) != null) return 0;
    }
    const obj = c.g_value_get_object(value) orelse return 0;
    return @intFromBool(self.openGFile(cast(*c.GFile, obj)));
}

/// Asks first when closing with unsaved changes
pub fn onCloseRequest(_: *c.GtkWindow, userdata: ?*anyopaque) callconv(.c) c.gboolean {
    const self: *Session = cast(*Session, userdata orelse return 0);
    const w = self.window();
    // While the window is whole: its teardown loses the scroll position
    defer w.savePosition();
    if (self.force_close) return 0;
    w.annotator.finishInlineText();
    if (self.hasUnsaved()) {
        self.closing = .window;
        self.promptUnsaved();
        return 1;
    }
    return 0;
}

fn promptUnsaved(self: *Session) void {
    const doc: dialogs.UnsavedDocument = .{ .name = self.displayName(), .path = self.path };
    dialogs.promptUnsavedChanges(cast(*c.GtkWidget, self.window().window), &.{doc}, Session, self, onUnsavedCloseChoice);
}

/// The file name, for messages
fn displayName(self: *const Session) []const u8 {
    return std.Io.Dir.path.basename(self.path orelse return std.mem.span(tr("The document")));
}

fn hasUnsaved(self: *Session) bool {
    return self.dirty or self.window().annotator.ink.hasPoints();
}

/// Back to the start page, asking first about unsaved changes; without a document, close
/// the window
pub fn closeDocument(self: *Session) void {
    const w = self.window();
    if (w.doc == null) return c.gtk_window_close(cast(*c.GtkWindow, w.window));
    w.annotator.finishInlineText();
    if (self.hasUnsaved()) {
        self.closing = .document;
        self.promptUnsaved();
        return;
    }
    w.backToStart();
}

fn onUnsavedCloseChoice(self: *Session, choice: dialogs.UnsavedChoice, saving: []const bool) void {
    switch (choice) {
        .cancel => return,
        .discard => {},
        // Close only if the save succeeded
        .save => if (saving.len > 0 and saving[0]) {
            self.save();
            if (self.dirty) return;
        },
    }
    switch (self.closing) {
        .document => self.window().backToStart(),
        .window => {
            self.force_close = true;
            c.gtk_window_close(cast(*c.GtkWindow, self.window().window));
        },
    }
}
