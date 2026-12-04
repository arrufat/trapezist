//! The file behind the open document: opening it (with its password), watching it for
//! changes, saving it, and asking about unsaved changes before closing.
const Session = @This();

const std = @import("std");
const c = @import("c");

const Document = @import("../Document.zig");
const Window = @import("../Window.zig");
const Canvas = @import("../Canvas.zig");
const geometry = @import("../geometry.zig");
const dialogs = @import("../dialogs.zig");
const settings = @import("../settings.zig");
const compress_dialog = @import("../compress.zig");
const ui = @import("../ui.zig");
const cast = ui.cast;

path: ?[:0]u8 = null,
password: ?[:0]u8 = null,
/// A file waiting for its password
pending_pw_path: ?[:0]u8 = null,
monitor: ?*dialogs.FileMonitor = null,
/// Changes not saved yet
dirty: bool = false,
/// Close even with unsaved changes: the user chose to
force_close: bool = false,
/// The Compress dialog's choices, while the file to write is chosen
compress_opts: Document.CompressOptions = .{},

fn window(self: *Session) *Window {
    return @fieldParentPtr("session", self);
}

pub fn deinit(self: *Session) void {
    self.forget();
    if (self.pending_pw_path) |p| self.window().allocator.free(p);
    self.pending_pw_path = null;
}

/// Forget the file, as its document closes
pub fn forget(self: *Session) void {
    const allocator = self.window().allocator;
    self.watch(null);
    if (self.path) |p| allocator.free(p);
    if (self.password) |pw| allocator.free(pw);
    self.path = null;
    self.password = null;
    self.dirty = false;
}

pub fn open(self: *Session, path_z: [:0]const u8) void {
    self.load(path_z, null, false);
}

/// Open a local GFile; returns false if it has no local path.
pub fn openGFile(self: *Session, file: *c.GFile) bool {
    const path_ptr = c.g_file_get_path(file) orelse return false;
    defer c.g_free(path_ptr);
    self.open(std.mem.span(path_ptr));
    return true;
}

fn reload(self: *Session) void {
    const allocator = self.window().allocator;
    const path = self.path orelse return;
    const copy = allocator.dupeSentinel(u8, path, 0) catch return;
    defer allocator.free(copy);
    const pw_copy: ?[:0]u8 = if (self.password) |pw| allocator.dupeSentinel(u8, pw, 0) catch null else null;
    defer if (pw_copy) |buf| allocator.free(buf);
    self.load(copy, pw_copy, true);
}

/// Open `path_z`, asking for its password if need be. Reloading keeps the view where it
/// was, and stays quiet when the file can't be read.
fn load(self: *Session, path_z: [:0]const u8, password_z: ?[:0]const u8, reloading: bool) void {
    const w = self.window();
    const prev = if (reloading) Canvas.getScroll(w.canvas) else geometry.ScrollPos{ .x = 0.0, .y = 0.0 };

    var err_buf: [256]u8 = @splat(0);
    const book: Document.BookLayout = .{
        .em = @floatFromInt(settings.current.ebook_font_size),
        .css = settings.current.ebook_font_family.css(),
    };
    const doc = Document.openWithLayout(w.allocator, w.io, path_z, password_z, book, &err_buf) catch |err| {
        if (err == Document.OpenError.NeedsPassword and !reloading) {
            if (self.pending_pw_path) |old| w.allocator.free(old);
            self.pending_pw_path = w.allocator.dupeSentinel(u8, path_z, 0) catch return;
            const body: [*:0]const u8 = if (password_z != null)
                "Incorrect password. Please try again."
            else
                "This document is encrypted. Enter the password to unlock it.";
            dialogs.promptPassword(cast(*c.GtkWidget, w.window), body, Session, self, onPasswordSubmitted);
            return;
        }
        const msg = std.mem.sliceTo(&err_buf, 0);
        if (!reloading) w.showToast(if (msg.len > 0) msg else "Failed to open document");
        return;
    };

    w.closeDocument(true);
    self.path = w.allocator.dupeSentinel(u8, path_z, 0) catch null;
    self.password = if (password_z) |pw| w.allocator.dupeSentinel(u8, pw, 0) catch null else null;
    self.watch(path_z);
    w.showDocument(doc, if (reloading) prev else null);
}

fn onPasswordSubmitted(self: *Session, pw: [:0]const u8) void {
    const path = self.pending_pw_path orelse return;
    self.pending_pw_path = null;
    defer self.window().allocator.free(path);
    self.load(path, pw, false);
}

/// Watch `path` for external changes (auto-reload), replacing any previous watch.
fn watch(self: *Session, path: ?[:0]const u8) void {
    if (self.monitor) |fm| fm.destroy();
    self.monitor = if (path) |p| dialogs.FileMonitor.create(p.ptr, &onChangedOnDisk, self) else null;
}

fn onChangedOnDisk(userdata: ?*anyopaque) void {
    const self: *Session = cast(*Session, userdata orelse return);
    if (self.dirty) {
        self.window().showToast("File changed on disk (unsaved edits preserved)");
        return;
    }
    self.reload();
    self.window().showToast("Reloaded document");
}

/// Reopen a book (EPUB, MOBI, FB2…) at the text size and typeface in the settings, with
/// the words the reader was at back at the top of the view: its pages are all laid out
/// anew, so the page number alone would land elsewhere
pub fn reflow(self: *Session) void {
    const w = self.window();
    const doc = w.doc orelse return;
    if (!doc.isReflowable()) return;
    const old_count = w.layout.pageCount();
    if (old_count == 0) return;

    // The reading position: the top of the view, or the top of the page shown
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
    w.updateWindowTitle();
    w.annot_bar.setDirty(dirty);
    w.annotator.updateUndoRedoState();
}

/// Whether saving is possible: a PDF is open. Any text being typed or drawing is added
/// first.
fn prepareSave(self: *Session) ?*Document {
    const w = self.window();
    w.annotator.finishPending();
    const doc = w.doc orelse return null;
    if (!doc.isPdf()) {
        w.showToast("Saving is only supported for PDF documents");
        return null;
    }
    return doc;
}

pub fn save(self: *Session) void {
    const w = self.window();
    const doc = self.prepareSave() orelse return;
    const path = self.path orelse return;

    // Pause file monitor across our own write so we don't trigger auto-reload
    self.watch(null);
    var resume_monitor = true;
    defer if (resume_monitor) self.watch(path);

    if (doc.canSaveIncrementally()) {
        doc.save(path, true) catch {
            w.showDocError("Failed to save PDF");
            return;
        };
        self.setDirty(false);
        w.showToast("Saved PDF");
        return;
    }

    // Non-incremental fallback: write to sibling temp file, atomically rename, and reload
    var tmp_buf: [4096]u8 = undefined;
    const tmp_path = std.mem.printSentinel(&tmp_buf, "{s}.tpz.tmp", .{path}, 0) catch {
        w.showToast("Path too long to save");
        return;
    };
    doc.save(tmp_path, false) catch {
        w.showDocError("Failed to save PDF");
        return;
    };
    std.Io.Dir.renameAbsolute(tmp_path, path, w.io) catch {
        std.Io.Dir.deleteFileAbsolute(w.io, tmp_path) catch {};
        w.showToast("Failed to replace PDF file");
        return;
    };

    resume_monitor = false;
    self.setDirty(false);
    self.reload();
    w.showToast("Saved PDF");
}

pub fn saveAs(self: *Session) void {
    const w = self.window();
    _ = self.prepareSave() orelse return;
    var name_buf: [256]u8 = undefined;
    const name_z: [:0]const u8 = if (self.path) |p|
        std.mem.printSentinel(&name_buf, "{s}", .{std.Io.Dir.path.basename(p)}, 0) catch "document.pdf"
    else
        "document.pdf";
    dialogs.showSaveDialog(cast(*c.GtkWindow, w.window), dialogs.fileDialog("Save PDF As", .pdf), name_z.ptr, Session, self, onSaveAsChosen);
}

fn onSaveAsChosen(self: *Session, dest: [:0]const u8) void {
    const w = self.window();
    const doc = w.doc orelse return;
    if (dest.len == 0) return;

    self.watch(null);
    doc.save(dest, false) catch {
        self.watch(self.path);
        w.showDocError("Failed to save PDF");
        return;
    };

    if (self.path) |old| w.allocator.free(old);
    self.path = w.allocator.dupeSentinel(u8, dest, 0) catch null;
    self.watch(self.path);
    self.setDirty(false);
    w.showToast("Saved PDF");
}

/// Ask how to compress the PDF, then where to write the compressed copy, which then opens
/// as Save As's copy does. The copy is made from the file, so changes are saved first.
pub fn compress(self: *Session) void {
    const w = self.window();
    _ = self.prepareSave() orelse return;
    if (self.path == null) return;
    compress_dialog.show(w.allocator, cast(*c.GtkWidget, w.window), self.dirty, Session, self, onCompressChosen);
}

fn onCompressChosen(self: *Session, opts: Document.CompressOptions) void {
    const w = self.window();
    self.compress_opts = opts;
    var name_buf: [256]u8 = undefined;
    const name_z: [:0]const u8 = if (self.path) |p| blk: {
        const base = std.Io.Dir.path.basename(p);
        const stem = if (std.ascii.endsWithIgnoreCase(base, ".pdf")) base[0 .. base.len - 4] else base;
        break :blk std.mem.printSentinel(&name_buf, "{s}-compressed.pdf", .{stem}, 0) catch "compressed.pdf";
    } else "compressed.pdf";
    dialogs.showSaveDialog(cast(*c.GtkWindow, w.window), dialogs.fileDialog("Save Compressed PDF", .pdf), name_z.ptr, Session, self, onCompressDestChosen);
}

fn onCompressDestChosen(self: *Session, dest: [:0]const u8) void {
    const w = self.window();
    if (dest.len == 0) return;
    if (self.dirty) {
        self.save();
        if (self.dirty) return;
    }
    // Saving may have reopened it
    const doc = w.doc orelse return;
    const src = self.path orelse return;
    const before = ui.fileSize(src);

    // Written beside the file and then moved over it, as it may be the open one
    var tmp_buf: [4096]u8 = undefined;
    const tmp_path = std.mem.printSentinel(&tmp_buf, "{s}.tpz.tmp", .{dest}, 0) catch {
        w.showToast("Path too long to save");
        return;
    };
    self.watch(null);
    doc.compress(src, tmp_path, self.password, self.compress_opts) catch {
        std.Io.Dir.deleteFileAbsolute(w.io, tmp_path) catch {};
        self.watch(self.path);
        w.showDocError("Failed to compress PDF");
        return;
    };
    std.Io.Dir.renameAbsolute(tmp_path, dest, w.io) catch {
        std.Io.Dir.deleteFileAbsolute(w.io, tmp_path) catch {};
        self.watch(self.path);
        w.showToast("Failed to write compressed PDF");
        return;
    };

    self.open(dest);
    const after = ui.fileSize(dest) orelse return w.showToast("Compressed PDF");
    const after_text = c.g_format_size(after);
    defer c.g_free(after_text);
    const new_size = std.mem.span(after_text);
    var msg_buf: [128]u8 = undefined;
    const b = before orelse 0;
    const msg = if (after < b) blk: {
        const before_text = c.g_format_size(b);
        defer c.g_free(before_text);
        break :blk std.fmt.bufPrint(&msg_buf, "Compressed from {s} to {s}, {d}% smaller", .{ std.mem.span(before_text), new_size, 100 - after * 100 / b });
    } else if (b > 0)
        std.fmt.bufPrint(&msg_buf, "Compressed PDF is {s}, no smaller", .{new_size})
    else
        std.fmt.bufPrint(&msg_buf, "Compressed to {s}", .{new_size});
    w.showToast(msg catch "Compressed PDF");
}

pub fn showOpenDialog(self: *Session) void {
    const w = self.window();
    dialogs.showOpenDialog(cast(*c.GtkWindow, w.window), dialogs.fileDialog("Open Document", .documents), Session, self, open);
}

/// A file dropped on the window opens
pub fn onFileDrop(target: *c.GtkDropTarget, value: *const c.GValue, _: f64, _: f64, userdata: ?*anyopaque) callconv(.c) c.gboolean {
    const self: *Session = cast(*Session, userdata orelse return 0);
    // An image dragged out of a document isn't one to open
    if (c.gtk_drop_target_get_current_drop(target)) |drop| {
        if (c.gdk_drop_get_drag(drop) != null) return 0;
    }
    const obj = c.g_value_get_object(value) orelse return 0;
    return @intFromBool(self.openGFile(cast(*c.GFile, obj)));
}

/// Closing the window with unsaved changes asks first
pub fn onCloseRequest(_: *c.GtkWindow, userdata: ?*anyopaque) callconv(.c) c.gboolean {
    const self: *Session = cast(*Session, userdata orelse return 0);
    if (self.force_close) return 0;
    const w = self.window();
    w.annotator.finishInlineText();
    if (self.dirty or w.annotator.ink.hasPoints()) {
        dialogs.promptUnsavedChanges(cast(*c.GtkWidget, w.window), Session, self, onUnsavedCloseChoice);
        return 1;
    }
    return 0;
}

fn onUnsavedCloseChoice(self: *Session, choice: dialogs.UnsavedChoice) void {
    switch (choice) {
        .cancel => return,
        .discard => {},
        // Close only if the save succeeded
        .save => {
            self.save();
            if (self.dirty) return;
        },
    }
    self.force_close = true;
    c.gtk_window_close(cast(*c.GtkWindow, self.window().window));
}
