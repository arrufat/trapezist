//! A paper's details filled from its DOI or arXiv identifier: the identifier found in the
//! file, or typed, is looked up at Crossref or arXiv, and what they say is shown before
//! anything is written. Nothing is sent before the user asks.

const std = @import("std");
const c = @import("c");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const core = @import("core");
const library = core.library;
const http = core.http;
const collection = @import("collection.zig");
const writeback = @import("writeback.zig");
const Window = @import("Window.zig");
const rows = @import("rows.zig");
const ui = @import("ui.zig");
const i18n = @import("i18n.zig");
const tr = i18n.tr;

const log = std.log.scoped(.lookup);

/// Fields written from what was found, in this order; the year has no field of its own
const filled = [_]struct { library.Field, [*:0]const u8 }{
    .{ .title, i18n.mark("Title") },
    .{ .author, i18n.mark("Author") },
    .{ .subject, i18n.mark("Subject") },
    .{ .keywords, i18n.mark("Keywords") },
};

/// One lookup, from finding the identifier to writing what was found; on the main thread
/// but while `thread` runs
const Lookup = struct {
    allocator: Allocator,
    io: Io,
    /// Owned
    path: [:0]u8,
    signed: bool,
    thread: ?std.Thread = null,
    /// What the thread found, for the main thread once it's done
    found_id: ?library.Identifier = null,
    id_buf: [256]u8 = undefined,
    result: ?(library.lookup.Error!library.Details) = null,
    /// The identifier as typed, while it's asked
    entry: ?*c.AdwEntryRow = null,

    fn deinit(self: *Lookup) void {
        if (self.thread) |t| t.join();
        if (self.result) |r| if (r) |d| d.deinit(self.allocator) else |_| {};
        self.allocator.free(self.path);
        self.allocator.destroy(self);
    }

    /// `work` on a thread, then `then` on the main thread
    fn spawn(self: *Lookup, comptime work: fn (*Lookup) void, comptime then: fn (*Lookup) void) void {
        const S = struct {
            fn run(l: *Lookup) void {
                work(l);
                _ = c.g_idle_add(&done, l);
            }
            fn done(data: ?*anyopaque) callconv(.c) c.gboolean {
                const l: *Lookup = @ptrCast(@alignCast(data orelse return 0));
                if (l.thread) |t| t.join();
                l.thread = null;
                then(l);
                return 0;
            }
        };
        self.thread = std.Thread.spawn(.{}, S.run, .{self}) catch {
            work(self);
            then(self);
            return;
        };
    }
};

/// Look up the details of the document at `path`, borrowed, writable
pub fn show(window: *Window, path: []const u8) void {
    const a = window.allocator;
    const self = a.create(Lookup) catch return;
    self.* = .{
        .allocator = a,
        .io = window.io,
        .path = a.dupeSentinel(u8, path, 0) catch {
            a.destroy(self);
            return;
        },
        .signed = if (collection.find(path)) |pos| collection.all()[pos].details.signed else false,
    };
    self.spawn(findId, askId);
}

/// The window to ask in: the one asked from may have closed while the network answered
fn parent() ?*c.GtkWidget {
    const app = c.g_application_get_default() orelse return null;
    return ui.cast(*c.GtkWidget, c.gtk_application_get_active_window(@ptrCast(app)) orelse return null);
}

fn findId(self: *Lookup) void {
    self.found_id = library.identifierOf(self.allocator, self.io, self.path, &self.id_buf);
}

/// The identifier found, to look up or change, or to type if none was
fn askId(self: *Lookup) void {
    const body = if (self.found_id != null)
        tr("Found in the document. Only it is sent, to Crossref for a DOI or to arXiv.")
    else
        tr("None was found in the document: type or paste one. Only it is sent, to Crossref for a DOI or to arXiv.");
    const dialog: *c.AdwAlertDialog = @ptrCast(c.adw_alert_dialog_new(tr("Look Up Details"), body));
    const group = ui.cast(*c.AdwPreferencesGroup, c.adw_preferences_group_new());
    var buf: [300]u8 = undefined;
    const text: [:0]const u8 = if (self.found_id) |id| std.fmt.bufPrintSentinel(&buf, "{s}", .{id.id}, 0) catch "" else "";
    self.entry = rows.entryRow(group, tr("DOI or arXiv Identifier"), text.ptr);
    c.adw_alert_dialog_set_extra_child(dialog, ui.cast(*c.GtkWidget, group));
    c.adw_alert_dialog_add_response(dialog, "cancel", tr("_Cancel"));
    c.adw_alert_dialog_add_response(dialog, "look-up", tr("_Look Up"));
    c.adw_alert_dialog_set_response_appearance(dialog, "look-up", c.ADW_RESPONSE_SUGGESTED);
    c.adw_alert_dialog_set_default_response(dialog, "look-up");
    c.adw_alert_dialog_set_close_response(dialog, "cancel");
    c.adw_entry_row_set_activates_default(self.entry.?, 1);
    ui.connect(self.entry.?, "changed", &onIdChanged, dialog);
    onIdChanged(ui.cast(*c.GtkEditable, self.entry.?), dialog);
    ui.connect(dialog, "response", &onIdResponse, self);
    c.adw_dialog_present(@ptrCast(dialog), @ptrCast(parent()));
}

fn onIdChanged(editable: *c.GtkEditable, data: ?*anyopaque) callconv(.c) void {
    const dialog: *c.AdwAlertDialog = @ptrCast(@alignCast(data orelse return));
    const valid = library.parseIdentifier(std.mem.span(c.gtk_editable_get_text(editable))) != null;
    c.adw_alert_dialog_set_response_enabled(dialog, "look-up", @intFromBool(valid));
}

fn onIdResponse(_: *c.AdwAlertDialog, response: [*:0]const u8, data: ?*anyopaque) callconv(.c) void {
    const self: *Lookup = @ptrCast(@alignCast(data orelse return));
    if (!std.mem.eql(u8, std.mem.span(response), "look-up")) return self.deinit();
    const text = std.mem.span(c.gtk_editable_get_text(ui.cast(*c.GtkEditable, self.entry.?)));
    const id = library.parseIdentifier(text) orelse return self.deinit();
    // Kept past the entry
    if (id.id.len > self.id_buf.len) return self.deinit();
    std.mem.copyForwards(u8, self.id_buf[0..id.id.len], id.id);
    self.found_id = .{ .kind = id.kind, .id = self.id_buf[0..id.id.len] };
    self.entry = null;
    self.spawn(fetch, showFound);
}

fn fetch(self: *Lookup) void {
    const id = self.found_id orelse return;
    self.result = library.lookup.lookUp(self.allocator, self.io, http.fetch, id);
    if (self.result.?) |_| {} else |e| log.info("{s} {s}: {s}", .{ @tagName(id.kind), id.id, @errorName(e) });
}

/// What was found, to write, or why nothing was
fn showFound(self: *Lookup) void {
    const result = self.result orelse return self.deinit();
    const details = result catch |e| {
        const heading, const body = switch (e) {
            error.NotFound => .{ tr("No Details Found"), tr("Crossref and arXiv know nothing of this identifier. Check that it is the document's.") },
            error.Offline => .{ tr("Couldn't Look Up Details"), tr("The server couldn't be reached. Check the connection and try again.") },
            error.OutOfMemory => .{ tr("Couldn't Look Up Details"), tr("Not enough memory") },
        };
        const alert = c.adw_alert_dialog_new(heading, body);
        c.adw_alert_dialog_add_response(@ptrCast(alert), "close", tr("_Close"));
        c.adw_dialog_present(@ptrCast(alert), @ptrCast(parent()));
        return self.deinit();
    };

    var any = false;
    for (filled) |f| any = any or details.get(f[0]) != null;
    if (!any) {
        details.deinit(self.allocator);
        self.result = error.NotFound;
        return showFound(self);
    }

    const a = self.allocator;
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(a);
    body.appendSlice(a, std.mem.span(if (self.signed)
        tr("These are written into the file. Its signatures stay valid, but they will show that it was changed after it was signed.")
    else
        tr("These are written into the file, in place of what it says."))) catch return self.deinit();
    body.append(a, 0) catch return self.deinit();
    const dialog: *c.AdwAlertDialog = @ptrCast(c.adw_alert_dialog_new(tr("Use These Details?"), @ptrCast(body.items.ptr)));

    const group = ui.cast(*c.AdwPreferencesGroup, c.adw_preferences_group_new());
    for (filled) |f| {
        const value = details.get(f[0]) orelse continue;
        const row = ui.cast(*c.AdwActionRow, c.adw_action_row_new());
        c.adw_preferences_row_set_use_markup(ui.cast(*c.AdwPreferencesRow, row), 0);
        c.adw_preferences_row_set_title(ui.cast(*c.AdwPreferencesRow, row), tr(f[1]));
        c.adw_action_row_set_subtitle(row, value.ptr);
        c.adw_action_row_set_subtitle_selectable(row, 1);
        c.gtk_widget_add_css_class(ui.cast(*c.GtkWidget, row), "property");
        c.adw_preferences_group_add(group, ui.cast(*c.GtkWidget, row));
    }
    if (details.year) |y| {
        var buf: [16]u8 = undefined;
        const row = ui.cast(*c.AdwActionRow, c.adw_action_row_new());
        c.adw_preferences_row_set_title(ui.cast(*c.AdwPreferencesRow, row), tr("Year"));
        c.adw_action_row_set_subtitle(row, (std.fmt.bufPrintSentinel(&buf, "{d}", .{y}, 0) catch return self.deinit()).ptr);
        c.gtk_widget_add_css_class(ui.cast(*c.GtkWidget, row), "property");
        // Shown, as it tells the paper apart; there is no field to write it in
        c.gtk_widget_set_tooltip_text(ui.cast(*c.GtkWidget, row), tr("Not written: documents have no field for it"));
        c.adw_preferences_group_add(group, ui.cast(*c.GtkWidget, row));
    }
    c.adw_alert_dialog_set_extra_child(dialog, ui.cast(*c.GtkWidget, group));
    c.adw_alert_dialog_add_response(dialog, "cancel", tr("_Cancel"));
    c.adw_alert_dialog_add_response(dialog, "write", tr("_Write Details"));
    c.adw_alert_dialog_set_response_appearance(dialog, "write", c.ADW_RESPONSE_SUGGESTED);
    c.adw_alert_dialog_set_default_response(dialog, "write");
    c.adw_alert_dialog_set_close_response(dialog, "cancel");
    ui.connect(dialog, "response", &onFoundResponse, self);
    c.adw_dialog_present(@ptrCast(dialog), @ptrCast(parent()));
}

fn onFoundResponse(_: *c.AdwAlertDialog, response: [*:0]const u8, data: ?*anyopaque) callconv(.c) void {
    const self: *Lookup = @ptrCast(@alignCast(data orelse return));
    defer self.deinit();
    if (!std.mem.eql(u8, std.mem.span(response), "write")) return;
    const details = (self.result orelse return) catch return;
    var changes: [filled.len]library.Change = undefined;
    var n: usize = 0;
    for (filled) |f| {
        const value = details.get(f[0]) orelse continue;
        changes[n] = .{ .field = f[0], .value = value };
        n += 1;
    }
    writeback.write(self.allocator, self.io, &.{self.path}, changes[0..n]);
}
