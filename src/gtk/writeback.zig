//! Writes metadata changes into documents' files on a background worker. Documents open in
//! a tab take the change unsaved instead so files aren't overwritten under an open session.

const std = @import("std");
const c = @import("c");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const library = @import("core").library;
const async = @import("async.zig");
const collection = @import("collection.zig");
const recents = @import("recents.zig");
const Window = @import("Window.zig");
const Tabs = @import("Window/Tabs.zig");
const ui = @import("ui.zig");
const dialogs = @import("dialogs.zig");
const i18n = @import("i18n.zig");
const tr = i18n.tr;

const log = std.log.scoped(.writeback);

/// Writable metadata fields and their untranslated row titles (title first).
pub const fields = [_]struct { library.Field, [*:0]const u8 }{
    .{ .title, i18n.mark("Title") },
    .{ .author, i18n.mark("Author") },
    .{ .subject, i18n.mark("Subject") },
    .{ .keywords, i18n.mark("Keywords") },
};

const Failure = struct {
    path: [:0]u8,
    err: library.WriteError,
};

const Written = struct {
    path: [:0]u8,
    details: library.Details,
};

const Msg = union(enum) {
    written: Written,
    failure: Failure,
};

const Channel = async.BatchChannel(Job, Msg);

const Job = struct {
    allocator: Allocator,
    io: Io,
    paths: [][:0]u8,
    changes: []library.Change,
    before: []?library.Details,
    failures: std.ArrayList(Failure) = .empty,
    done: u32 = 0,

    fn init(allocator: Allocator, io: Io, paths: [][:0]u8, changes: []const library.Change) !Job {
        const owned_changes = try allocator.alloc(library.Change, changes.len);
        var built_changes: usize = 0;
        errdefer {
            for (owned_changes[0..built_changes]) |ch| allocator.free(ch.value);
            allocator.free(owned_changes);
        }
        for (changes, owned_changes) |ch, *out| {
            out.* = ch;
            out.value = try allocator.dupeSentinel(u8, ch.value, 0);
            built_changes += 1;
        }
        const before = try allocator.alloc(?library.Details, paths.len);
        errdefer allocator.free(before);
        for (before, paths) |*b, path| {
            const item = collection.get(path) orelse {
                b.* = null;
                continue;
            };
            b.* = if (item.probed) item.details.clone(allocator) catch null else null;
        }
        return .{ .allocator = allocator, .io = io, .paths = paths, .changes = owned_changes, .before = before };
    }

    fn run(self: *Job, ch: *Channel) void {
        for (self.paths, self.before) |path, before| {
            const details = library.writeRead(self.allocator, self.io, path, self.changes, before) catch |e| {
                log.info("can't write {s}: {s}", .{ path, @errorName(e) });
                const copy = self.allocator.dupeSentinel(u8, path, 0) catch continue;
                ch.send(.{ .failure = .{ .path = copy, .err = e } });
                continue;
            };
            const copy = self.allocator.dupeSentinel(u8, path, 0) catch {
                details.deinit(self.allocator);
                continue;
            };
            ch.send(.{ .written = .{ .path = copy, .details = details } });
        }
    }

    fn onBatch(self: *Job, items: []Msg, finished: bool) void {
        const allocator = self.allocator;
        var descriptions: std.ArrayList(recents.Description) = .empty;
        defer descriptions.deinit(allocator);
        for (items) |m| switch (m) {
            .written => |w| descriptions.append(allocator, .{ .path = w.path, .title = w.details.title, .author = w.details.author }) catch {},
            .failure => {},
        };
        if (descriptions.items.len > 0) recents.described(allocator, self.io, descriptions.items);
        for (items) |m| switch (m) {
            .written => |w| {
                collection.updated(w.path, w.details);
                allocator.free(w.path);
                self.done += 1;
            },
            .failure => |f| self.failures.append(allocator, f) catch allocator.free(f.path),
        };
        if (!finished) {
            collection.setWriting(.{ .done = self.done, .total = @intCast(self.paths.len) });
            return;
        }
        collection.setWriting(null);
        Window.refreshRecents();
        if (self.failures.items.len > 0) reportFailures(self.failures.items);
    }

    fn deinit(allocator: Allocator, self: *Job) void {
        freePaths(allocator, self.paths);
        for (self.before) |b| if (b) |d| d.deinit(allocator);
        allocator.free(self.before);
        for (self.changes) |ch| allocator.free(ch.value);
        allocator.free(self.changes);
        for (self.failures.items) |f| allocator.free(f.path);
        self.failures.deinit(allocator);
    }
};

fn freeMsg(allocator: Allocator, msg: Msg) void {
    switch (msg) {
        .written => |w| {
            allocator.free(w.path);
            w.details.deinit(allocator);
        },
        .failure => |f| allocator.free(f.path),
    }
}

/// Apply `changes` to `paths` (borrowed): unsaved in open tabs, background-written on disk otherwise.
pub fn write(allocator: Allocator, io: Io, paths: []const []const u8, changes: []const library.Change) void {
    var on_disk: std.ArrayList([:0]u8) = .empty;
    defer {
        for (on_disk.items) |p| allocator.free(p);
        on_disk.deinit(allocator);
    }
    var failures: usize = 0;
    for (paths) |path| {
        if (Tabs.find(path)) |tab| if (tab.document()) |doc| written: {
            library.writeTo(doc, null, changes) catch |e| {
                if (e == error.NotWritable) break :written;
                failures += 1;
                continue;
            };
            tab.window.updateWindowTitle();
            continue;
        };
        const dup = allocator.dupeSentinel(u8, path, 0) catch continue;
        on_disk.append(allocator, dup) catch allocator.free(dup);
    }
    if (failures > 0) toast(tr("Details couldn't be changed in an open document"));
    if (on_disk.items.len == 0) return;

    const owned_paths = on_disk.toOwnedSlice(allocator) catch return;
    var job = Job.init(allocator, io, owned_paths, changes) catch {
        freePaths(allocator, owned_paths);
        return;
    };
    const total: u32 = @intCast(owned_paths.len);
    collection.setWriting(.{ .done = 0, .total = total });
    _ = Channel.start(allocator, io, job, .{
        .work = &Job.run,
        .on_batch = &Job.onBatch,
        .free_msg = &freeMsg,
        .deinit = &Job.deinit,
    }) catch {
        collection.setWriting(null);
        Job.deinit(allocator, &job);
    };
}

fn freePaths(allocator: Allocator, paths: [][:0]u8) void {
    for (paths) |p| allocator.free(p);
    allocator.free(paths);
}

fn activeWindow() ?*Window {
    return Window.of(ui.activeWindow() orelse return null);
}

fn toast(msg: [*:0]const u8) void {
    const w = activeWindow() orelse return;
    w.showToast(msg);
}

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
