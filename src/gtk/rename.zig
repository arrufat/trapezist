//! Documents renamed from their details, as "Author - Year - Title.pdf": the names are
//! shown as they will be, from a pattern that can be changed, before any file moves

const std = @import("std");
const c = @import("c");

const library = @import("core").library;
const collection = @import("collection.zig");
const covers = @import("covers.zig");
const recents = @import("recents.zig");
const settings = @import("settings.zig");
const Window = @import("Window.zig");
const Tabs = @import("Window/Tabs.zig");
const rows = @import("rows.zig");
const ui = @import("ui.zig");
const dialogs = @import("dialogs.zig");
const i18n = @import("i18n.zig");
const tr = i18n.tr;

/// A document to rename, and what it says of itself
const Doc = struct {
    /// Owned
    path: [:0]u8,
    /// Owned, null if not read
    details: ?library.Details,
    /// The name it would take, owned; null if it can't
    name: ?[:0]u8 = null,
    /// Why it isn't renamed, if it isn't
    skip: ?Skip = null,
    /// Its details are being read in the background
    unread: bool = false,
};

const Skip = enum {
    no_title,
    reading,
    same,
    taken,
    open,

    fn text(self: Skip) [*:0]const u8 {
        return switch (self) {
            .no_title => tr("Kept: it doesn't give a title"),
            .reading => tr("Reading its details…"),
            .same => tr("Kept: already named so"),
            .taken => tr("Kept: another file has this name"),
            .open => tr("Kept: open in a tab"),
        };
    }
};

/// Freed as the dialog goes
const State = struct {
    window: *Window,
    docs: []Doc,
    dialog: *c.AdwAlertDialog,
    pattern: *c.AdwEntryRow,
    preview: *c.GtkListBox,
    /// A row per document of `docs`, in `preview`
    rows: []*c.AdwActionRow = &.{},
    /// Of the unread documents, their details as read in the background, owned; null
    /// once taken
    read: ?[]?library.Details = null,
    /// Answered while reading: freed once the reading is done
    closed: bool = false,

    fn deinit(self: *State) void {
        const a = self.window.allocator;
        if (self.read) |read| {
            for (read) |d| if (d) |det| det.deinit(a);
            a.free(read);
        }
        for (self.docs) |*d| {
            a.free(d.path);
            if (d.details) |*det| det.deinit(a);
            if (d.name) |n| a.free(n);
        }
        a.free(self.rows);
        a.free(self.docs);
        a.destroy(self);
    }
};

/// Ask how to name `paths`, borrowed, from their details, and rename them
pub fn show(window: *Window, paths: []const []const u8) void {
    const a = window.allocator;
    const state = a.create(State) catch return;
    var docs: std.ArrayList(Doc) = .empty;
    for (paths) |path| {
        const owned = a.dupeSentinel(u8, path, 0) catch continue;
        const known: ?library.Details = if (collection.get(path)) |item| (if (item.probed) item.details.clone(a) catch null else null) else null;
        docs.append(a, .{ .path = owned, .details = known, .unread = known == null }) catch {
            a.free(owned);
            if (known) |k| k.deinit(a);
        };
    }
    if (docs.items.len == 0) {
        docs.deinit(a);
        a.destroy(state);
        return;
    }

    var heading_buf: [128]u8 = undefined;
    const n = docs.items.len;
    const heading = i18n.print(&heading_buf, i18n.trn("Rename %d Document", "Rename %d Documents", n), .{@as(c_int, @intCast(n))});
    const dialog: *c.AdwAlertDialog = @ptrCast(c.adw_alert_dialog_new(heading.ptr, tr("Names are made from each document's details: {title}, {author}, {year} and {subject} stand for them.")));

    const box = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 12);
    const group = ui.cast(*c.AdwPreferencesGroup, c.adw_preferences_group_new());
    const pattern_text = settings.renamePattern(a) catch null;
    defer if (pattern_text) |p| a.free(p);
    const pattern = rows.entryRow(group, tr("Pattern"), if (pattern_text) |p| p.ptr else library.default_name_pattern);
    c.gtk_box_append(ui.cast(*c.GtkBox, box), ui.cast(*c.GtkWidget, group));

    const preview = ui.cast(*c.GtkListBox, c.gtk_list_box_new());
    c.gtk_list_box_set_selection_mode(preview, c.GTK_SELECTION_NONE);
    c.gtk_widget_add_css_class(ui.cast(*c.GtkWidget, preview), "boxed-list");
    const scrolled = c.gtk_scrolled_window_new();
    c.gtk_scrolled_window_set_policy(ui.cast(*c.GtkScrolledWindow, scrolled), c.GTK_POLICY_NEVER, c.GTK_POLICY_AUTOMATIC);
    c.gtk_scrolled_window_set_propagate_natural_height(ui.cast(*c.GtkScrolledWindow, scrolled), 1);
    c.gtk_scrolled_window_set_max_content_height(ui.cast(*c.GtkScrolledWindow, scrolled), 320);
    c.gtk_scrolled_window_set_child(ui.cast(*c.GtkScrolledWindow, scrolled), ui.cast(*c.GtkWidget, preview));
    c.gtk_box_append(ui.cast(*c.GtkBox, box), scrolled);
    c.adw_alert_dialog_set_extra_child(dialog, box);

    c.adw_alert_dialog_add_response(dialog, "cancel", tr("_Cancel"));
    c.adw_alert_dialog_add_response(dialog, "rename", tr("_Rename"));
    c.adw_alert_dialog_set_response_appearance(dialog, "rename", c.ADW_RESPONSE_SUGGESTED);
    c.adw_alert_dialog_set_default_response(dialog, "rename");
    c.adw_alert_dialog_set_close_response(dialog, "cancel");

    state.* = .{
        .window = window,
        .docs = docs.toOwnedSlice(a) catch {
            docs.deinit(a);
            a.destroy(state);
            return;
        },
        .dialog = dialog,
        .pattern = pattern,
        .preview = preview,
    };
    state.rows = a.alloc(*c.AdwActionRow, state.docs.len) catch {
        _ = c.g_object_ref_sink(dialog);
        c.g_object_unref(dialog);
        return state.deinit();
    };
    for (state.rows) |*row| {
        row.* = ui.cast(*c.AdwActionRow, c.adw_action_row_new());
        c.adw_preferences_row_set_use_markup(ui.cast(*c.AdwPreferencesRow, row.*), 0);
        c.gtk_list_box_append(preview, ui.cast(*c.GtkWidget, row.*));
    }
    const unread = for (state.docs) |d| {
        if (d.unread) break true;
    } else false;
    if (unread) if (a.alloc(?library.Details, state.docs.len)) |read| {
        @memset(read, null);
        state.read = read;
        ui.inBackground(window.io, State, state, readUnread, onRead);
    } else |_| for (state.docs) |*d| {
        d.unread = false;
    };
    update(state);
    ui.connect(pattern, "changed", &onPatternChanged, state);
    ui.connect(dialog, "response", &onResponse, state);
    c.adw_dialog_present(@ptrCast(dialog), @ptrCast(window.window));
}

/// On a thread: the details of the documents the collection hasn't read, into `read`.
/// The main thread leaves `read` and the paths be meanwhile
fn readUnread(state: *State) void {
    const a = state.window.allocator;
    for (state.docs, state.read.?) |d, *out| {
        if (!d.unread) continue;
        const probe = library.probe(a, state.window.io, d.path, null) catch continue;
        out.* = probe.details;
    }
}

fn onRead(state: *State) void {
    if (state.closed) return state.deinit();
    const read = state.read.?;
    state.read = null;
    defer state.window.allocator.free(read);
    for (state.docs, read) |*d, details| {
        if (!d.unread) continue;
        d.details = details;
        d.unread = false;
    }
    update(state);
}

fn onPatternChanged(_: *c.GtkEditable, data: ?*anyopaque) callconv(.c) void {
    const state: *State = @ptrCast(@alignCast(data orelse return));
    update(state);
}

/// Each name made again from the pattern, and shown
fn update(self: *State) void {
    const a = self.window.allocator;
    const pattern = std.mem.span(c.gtk_editable_get_text(ui.cast(*c.GtkEditable, self.pattern)));
    // The new paths taken so far, lower-cased, as a name differing only in case is the
    // same file on some file systems
    var arena: std.heap.ArenaAllocator = .init(a);
    defer arena.deinit();
    var claimed: std.StringHashMapUnmanaged(void) = .empty;
    for (self.docs) |*d| {
        if (d.name) |n| a.free(n);
        d.name = null;
        d.skip = null;
        if (d.unread) {
            d.skip = .reading;
            continue;
        }
        const ext = std.Io.Dir.path.extension(d.path);
        d.name = if (d.details) |det| library.fileName(a, pattern, det, ext) catch null else null;
        const name = d.name orelse {
            d.skip = .no_title;
            continue;
        };
        if (std.mem.eql(u8, name, std.Io.Dir.path.basename(d.path))) {
            d.skip = .same;
        } else if (Tabs.find(d.path) != null) {
            d.skip = .open;
        } else if (taken(self.window.io, d.path, name, &claimed, arena.allocator())) {
            d.skip = .taken;
        }
    }
    showPreview(self);
}

/// Whether `name`, for the document at `path`, is another file's in its folder, or one
/// renamed before it takes it; if not, it is now
fn taken(io: std.Io, path: []const u8, name: []const u8, claimed: *std.StringHashMapUnmanaged(void), arena: std.mem.Allocator) bool {
    const dir = std.Io.Dir.path.dirname(path) orelse "";
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const target = std.fmt.bufPrintSentinel(&buf, "{s}{c}{s}", .{ dir, std.Io.Dir.path.sep, name }, 0) catch return true;
    if (exists(io, target) and !std.ascii.eqlIgnoreCase(target, path)) return true;
    const key = std.ascii.allocLowerString(arena, target) catch return true;
    const entry = claimed.getOrPut(arena, key) catch return true;
    return entry.found_existing;
}

fn exists(io: std.Io, path: []const u8) bool {
    std.Io.Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}

fn showPreview(self: *State) void {
    var renamed: usize = 0;
    for (self.docs, self.rows) |d, row| {
        const old = std.Io.Dir.path.basename(d.path);
        var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        var old_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const old_z = std.fmt.bufPrintSentinel(&old_buf, "{s}", .{old}, 0) catch "";
        if (d.skip) |skip| {
            c.adw_preferences_row_set_title(ui.cast(*c.AdwPreferencesRow, row), old_z.ptr);
            c.adw_action_row_set_subtitle(row, skip.text());
            c.gtk_widget_add_css_class(ui.cast(*c.GtkWidget, row), "dim-label");
        } else {
            renamed += 1;
            c.gtk_widget_remove_css_class(ui.cast(*c.GtkWidget, row), "dim-label");
            c.adw_preferences_row_set_title(ui.cast(*c.AdwPreferencesRow, row), d.name.?.ptr);
            // Translators: a file's name before renaming
            const was = i18n.print(&buf, tr("Was %s"), .{old_z.ptr});
            c.adw_action_row_set_subtitle(row, was.ptr);
        }
    }
    // Not until all are read
    c.adw_alert_dialog_set_response_enabled(self.dialog, "rename", @intFromBool(renamed > 0 and self.read == null));
}

fn onResponse(_: *c.AdwAlertDialog, response: [*:0]const u8, data: ?*anyopaque) callconv(.c) void {
    const state: *State = @ptrCast(@alignCast(data orelse return));
    // The reading frees it once done
    defer if (state.read != null) {
        state.closed = true;
    } else state.deinit();
    if (!std.mem.eql(u8, std.mem.span(response), "rename")) return;
    settings.setRenamePattern(std.mem.span(c.gtk_editable_get_text(ui.cast(*c.GtkEditable, state.pattern))));
    const a = state.window.allocator;
    var failed: usize = 0;
    var moves: std.ArrayList(recents.Move) = .empty;
    defer {
        for (moves.items) |m| a.free(m.new);
        moves.deinit(a);
    }
    for (state.docs) |d| {
        if (d.skip != null) continue;
        const name = d.name orelse continue;
        const dir = std.Io.Dir.path.dirname(d.path) orelse continue;
        const target = std.fmt.allocPrintSentinel(a, "{s}{c}{s}", .{ dir, std.Io.Dir.path.sep, name }, 0) catch continue;
        if (!move(state.window.io, d.path, target)) {
            a.free(target);
            failed += 1;
            continue;
        }
        covers.moved(state.window.io, d.path, target);
        collection.renamed(d.path, target);
        moves.append(a, .{ .old = d.path, .new = target }) catch a.free(target);
    }
    recents.renamed(a, state.window.io, moves.items);
    Window.refreshRecents();
    if (failed > 0) {
        var buf: [160]u8 = undefined;
        const text = i18n.print(&buf, i18n.trn("%d document couldn't be renamed: it may be read-only, or its folder.", "%d documents couldn't be renamed: they may be read-only, or their folders.", failed), .{@as(c_int, @intCast(failed))});
        dialogs.showMessage(ui.cast(*c.GtkWidget, state.window.window), i18n.trn("A Document Couldn't Be Renamed", "Some Documents Couldn't Be Renamed", failed), text.ptr);
    }
}

/// Never over another file
fn move(io: std.Io, from: [:0]const u8, to: [:0]const u8) bool {
    const cwd = std.Io.Dir.cwd();
    if (std.ascii.eqlIgnoreCase(from, to)) {
        cwd.rename(from, cwd, to, io) catch return false;
        return true;
    }
    cwd.renamePreserve(from, cwd, to, io) catch return false;
    return true;
}
