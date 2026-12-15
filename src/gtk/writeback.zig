//! Details written into documents' files, on a thread of their own, as the collection's
//! editing asks. A document open in a tab takes the change there instead, unsaved, so that
//! no file is written under a session that may save over it. What each file says once
//! written goes to the collection and the recent documents; how the writing goes shows in
//! the collection's banner, and what failed in the active window.

const std = @import("std");
const c = @import("c");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const library = @import("core").library;
const collection = @import("collection.zig");
const recents = @import("recents.zig");
const Window = @import("Window.zig");
const Tabs = @import("Window/Tabs.zig");
const ui = @import("ui.zig");
const dialogs = @import("dialogs.zig");
const i18n = @import("i18n.zig");
const tr = i18n.tr;

const log = std.log.scoped(.writeback);

/// Each field written, with its row title, marked for translation; the title first
pub const fields = [_]struct { library.Field, [*:0]const u8 }{
    .{ .title, i18n.mark("Title") },
    .{ .author, i18n.mark("Author") },
    .{ .subject, i18n.mark("Subject") },
    .{ .keywords, i18n.mark("Keywords") },
};

/// A file that couldn't be written, and why
pub const Failure = struct {
    path: [:0]u8,
    err: library.WriteError,
};

const Job = struct {
    allocator: Allocator,
    io: Io,
    /// Owned, to write on the thread
    paths: [][:0]u8,
    /// Values owned
    changes: []library.Change,
    /// Per path, what the collection read of it, owned: kept for what writing doesn't change
    before: []?library.Details,
    mutex: Io.Mutex = .init,
    /// Handed over on the main thread; guarded by `mutex`
    written: std.ArrayList(Written) = .empty,
    failures: std.ArrayList(Failure) = .empty,
    finished: bool = false,
    idle: c_uint = 0,
    thread: std.Thread = undefined,
    /// Handed over so far, of `paths`
    done: u32 = 0,

    const Written = struct { path: [:0]u8, details: library.Details };

    fn post(self: *Job, written: ?Written, failure: ?Failure, finished: bool) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (written) |w| self.written.append(self.allocator, w) catch {
            self.allocator.free(w.path);
            w.details.deinit(self.allocator);
        };
        if (failure) |f| self.failures.append(self.allocator, f) catch self.allocator.free(f.path);
        if (finished) self.finished = true;
        if (self.idle == 0) self.idle = c.g_idle_add_full(c.G_PRIORITY_DEFAULT_IDLE, &drain, self, null);
    }

    fn run(self: *Job) void {
        for (self.paths, self.before) |path, before| {
            const details = library.writeRead(self.allocator, self.io, path, self.changes, before) catch |e| {
                log.info("can't write {s}: {s}", .{ path, @errorName(e) });
                const copy = self.allocator.dupeSentinel(u8, path, 0) catch continue;
                self.post(null, .{ .path = copy, .err = e }, false);
                continue;
            };
            const copy = self.allocator.dupeSentinel(u8, path, 0) catch {
                details.deinit(self.allocator);
                continue;
            };
            self.post(.{ .path = copy, .details = details }, null, false);
        }
        self.post(null, null, true);
    }

    fn deinit(self: *Job) void {
        for (self.paths) |p| self.allocator.free(p);
        self.allocator.free(self.paths);
        for (self.before) |b| if (b) |d| d.deinit(self.allocator);
        self.allocator.free(self.before);
        for (self.changes) |ch| self.allocator.free(ch.value);
        self.allocator.free(self.changes);
        self.written.deinit(self.allocator);
        for (self.failures.items) |f| self.allocator.free(f.path);
        self.failures.deinit(self.allocator);
        self.allocator.destroy(self);
    }
};

/// Write `changes` into each of `paths`, borrowed. PDFs open in a tab take them at once, to
/// be saved with the rest; the rest are written on a thread, EPUBs and CBZs open or not, as
/// their tabs keep nothing of these details to save
pub fn write(allocator: Allocator, io: Io, paths: []const []const u8, changes: []const library.Change) void {
    var on_disk: std.ArrayList([:0]u8) = .empty;
    defer on_disk.deinit(allocator);
    var failures: usize = 0;
    for (paths) |path| {
        // What `writeTo` can't change in a tab, an EPUB's or comic's, goes to the file
        if (Tabs.find(path)) |tab| if (tab.document()) |doc| written: {
            library.writeTo(doc, null, changes) catch |e| {
                if (e == error.NotWritable) break :written;
                failures += 1;
                continue;
            };
            tab.window.updateWindowTitle();
            continue;
        };
        on_disk.append(allocator, allocator.dupeSentinel(u8, path, 0) catch continue) catch {};
    }
    if (failures > 0) toast(tr("Details couldn't be changed in an open document"));
    if (on_disk.items.len == 0) return;

    const job = allocator.create(Job) catch return freePaths(allocator, on_disk.items);
    const owned_paths = on_disk.toOwnedSlice(allocator) catch {
        allocator.destroy(job);
        return freePaths(allocator, on_disk.items);
    };
    const owned_changes = allocator.alloc(library.Change, changes.len) catch {
        allocator.destroy(job);
        return freePaths(allocator, owned_paths);
    };
    for (changes, owned_changes) |ch, *out| {
        out.* = ch;
        out.value = allocator.dupeSentinel(u8, ch.value, 0) catch "";
    }
    const before = allocator.alloc(?library.Details, owned_paths.len) catch {
        for (owned_changes) |ch| allocator.free(ch.value);
        allocator.free(owned_changes);
        allocator.destroy(job);
        freePaths(allocator, owned_paths);
        return allocator.free(owned_paths);
    };
    for (before, owned_paths) |*b, path| {
        const item = collection.get(path) orelse {
            b.* = null;
            continue;
        };
        b.* = if (item.probed) item.details.clone(allocator) catch null else null;
    }
    job.* = .{ .allocator = allocator, .io = io, .paths = owned_paths, .changes = owned_changes, .before = before };
    collection.setWriting(.{ .done = 0, .total = @intCast(owned_paths.len) });
    job.thread = std.Thread.spawn(.{}, Job.run, .{job}) catch {
        collection.setWriting(null);
        job.deinit();
        return;
    };
}

fn freePaths(allocator: Allocator, paths: []const [:0]u8) void {
    for (paths) |p| allocator.free(p);
}

/// On the main thread
fn drain(data: ?*anyopaque) callconv(.c) c.gboolean {
    const self: *Job = @ptrCast(@alignCast(data orelse return 0));
    self.mutex.lockUncancelable(self.io);
    self.idle = 0;
    const written = self.written;
    self.written = .empty;
    const finished = self.finished;
    self.mutex.unlock(self.io);
    // The job may be gone by then
    const allocator = self.allocator;
    defer {
        var w = written;
        w.deinit(allocator);
    }

    var descriptions: std.ArrayList(recents.Description) = .empty;
    defer descriptions.deinit(allocator);
    for (written.items) |w| descriptions.append(allocator, .{ .path = w.path, .title = w.details.title, .author = w.details.author }) catch {};
    recents.described(allocator, descriptions.items);
    for (written.items) |w| {
        // Takes the details
        collection.updated(w.path, w.details);
        self.allocator.free(w.path);
        self.done += 1;
    }
    if (!finished) {
        collection.setWriting(.{ .done = self.done, .total = @intCast(self.paths.len) });
        return 0;
    }

    self.thread.join();
    collection.setWriting(null);
    Window.refreshRecents();
    if (self.failures.items.len > 0) reportFailures(self.failures.items);
    self.deinit();
    return 0;
}

fn activeWindow() ?*Window {
    const app = c.g_application_get_default() orelse return null;
    const win = c.gtk_application_get_active_window(@ptrCast(app)) orelse return null;
    return Window.of(win);
}

fn toast(msg: [*:0]const u8) void {
    const w = activeWindow() orelse return;
    w.showToast(msg);
}

/// What couldn't be written, and why, in one dialog
fn reportFailures(failures: []const Failure) void {
    const w = activeWindow() orelse return;
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(w.allocator);
    for (failures, 0..) |f, i| {
        if (i == 10) {
            var buf: [96]u8 = undefined;
            const more = i18n.print(&buf, i18n.trn("And %d more", "And %d more", failures.len - 10), .{@as(c_int, @intCast(failures.len - 10))});
            text.appendSlice(w.allocator, more) catch break;
            break;
        }
        text.print(w.allocator, "{s}: {s}\n", .{ ui.basename(f.path), std.mem.span(reason(f.err)) }) catch break;
    }
    text.append(w.allocator, 0) catch return;
    const heading = i18n.trn("A Document Couldn't Be Changed", "Some Documents Couldn't Be Changed", failures.len);
    dialogs.showMessage(ui.cast(*c.GtkWidget, w.window), heading, @ptrCast(text.items.ptr));
}

fn reason(err: library.WriteError) [*:0]const u8 {
    return switch (err) {
        error.NotWritable => tr("its format's details can't be changed"),
        error.WouldBreakSignatures => tr("it is signed, and can't be changed without breaking its signatures"),
        error.NeedsPassword => tr("it is protected by a password"),
        error.OpenFailed => tr("it couldn't be opened"),
        error.SaveFailed => tr("it couldn't be saved"),
        error.OutOfMemory => tr("not enough memory"),
    };
}
