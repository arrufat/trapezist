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
const dialogs = @import("dialogs.zig");
const i18n = @import("i18n.zig");
const tr = i18n.tr;

const log = std.log.scoped(.lookup);

/// Fields written from what was found, in this order; the year has no field of its own
const filled = writeback.fields;

/// One lookup, from finding the identifier to writing what was found; on the main thread
/// but for its work in the background
const Lookup = struct {
    allocator: Allocator,
    io: Io,
    /// Owned
    path: [:0]u8,
    signed: bool,
    /// What the thread found, for the main thread once it's done
    found_id: ?library.Identifier = null,
    id_buf: [256]u8 = undefined,
    result: ?(library.lookup.Error!library.Details) = null,
    /// The identifier as typed, while it's asked
    entry: ?*c.AdwEntryRow = null,

    fn deinit(self: *Lookup) void {
        if (self.result) |r| if (r) |d| d.deinit(self.allocator) else |_| {};
        self.allocator.free(self.path);
        self.allocator.destroy(self);
    }

    /// `work` on a thread, then `then` on the main thread
    fn spawn(self: *Lookup, comptime work: fn (*Lookup) void, comptime then: fn (*Lookup) void) void {
        ui.inBackground(self.io, Lookup, self, work, then);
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
        .signed = if (collection.get(path)) |item| item.details.signed else false,
    };
    self.spawn(findId, askId);
}

fn parent() ?*c.GtkWidget {
    return if (ui.activeWindow()) |w| ui.cast(*c.GtkWidget, w) else null;
}

fn findId(self: *Lookup) void {
    self.found_id = library.identifierOf(self.allocator, self.io, self.path, &self.id_buf);
}

fn askId(self: *Lookup) void {
    const body = if (self.found_id != null)
        tr("Found in the document. Only it is sent, to Crossref for a DOI or to arXiv.")
    else
        tr("None was found in the document: type or paste one. Only it is sent, to Crossref for a DOI or to arXiv.");
    const group = ui.cast(*c.AdwPreferencesGroup, c.adw_preferences_group_new());
    var buf: [300]u8 = undefined;
    const text: [:0]const u8 = if (self.found_id) |id| ui.copyZ(&buf, id.id) orelse "" else "";
    self.entry = rows.entryRow(group, tr("DOI or arXiv Identifier"), text.ptr);
    c.adw_entry_row_set_activates_default(self.entry.?, 1);
    const dialog = dialogs.alert(parent(), .{
        .heading = tr("Look Up Details"),
        .body = body,
        .extra_child = ui.cast(*c.GtkWidget, group),
        .responses = &.{
            .{ .id = "cancel", .label = tr("_Cancel") },
            .{ .id = "look-up", .label = tr("_Look Up"), .appearance = c.ADW_RESPONSE_SUGGESTED },
        },
        .default_response = "look-up",
    }, Lookup, self, onIdResponse);
    ui.connect(self.entry.?, "changed", &onIdChanged, dialog);
    onIdChanged(ui.cast(*c.GtkEditable, self.entry.?), dialog);
}

fn onIdChanged(editable: *c.GtkEditable, data: ?*anyopaque) callconv(.c) void {
    const dialog: *c.AdwAlertDialog = @ptrCast(@alignCast(data orelse return));
    const valid = library.parseIdentifier(ui.textOf(editable)) != null;
    c.adw_alert_dialog_set_response_enabled(dialog, "look-up", @intFromBool(valid));
}

fn onIdResponse(self: *Lookup, response: [:0]const u8) void {
    if (!std.mem.eql(u8, response, "look-up")) return self.deinit();
    const id = library.parseIdentifier(ui.textOf(self.entry.?)) orelse return self.deinit();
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
        if (parent()) |p| dialogs.showMessage(p, heading, body);
        return self.deinit();
    };

    var any = false;
    for (filled) |f| any = any or details.get(f[0]) != null;
    if (!any) {
        details.deinit(self.allocator);
        self.result = error.NotFound;
        return showFound(self);
    }

    const body = if (self.signed)
        tr("These are written into the file. Its signatures stay valid, but they will show that it was changed after it was signed.")
    else
        tr("These are written into the file, in place of what it says.");

    const group = ui.cast(*c.AdwPreferencesGroup, c.adw_preferences_group_new());
    for (filled) |f| {
        const value = details.get(f[0]) orelse continue;
        _ = ui.propertyRow(group, tr(f[1]), value);
    }
    if (details.year) |y| {
        var buf: [16]u8 = undefined;
        const year_str = std.fmt.bufPrint(&buf, "{d}", .{y}) catch return self.deinit();
        const row = ui.propertyRow(group, tr("Year"), year_str);
        c.gtk_widget_set_tooltip_text(ui.cast(*c.GtkWidget, row), tr("Not written: documents have no field for it"));
    }
    _ = dialogs.alert(parent(), .{
        .heading = tr("Use These Details?"),
        .body = body,
        .extra_child = ui.cast(*c.GtkWidget, group),
        .responses = &.{
            .{ .id = "cancel", .label = tr("_Cancel") },
            .{ .id = "write", .label = tr("_Write Details"), .appearance = c.ADW_RESPONSE_SUGGESTED },
        },
        .default_response = "write",
    }, Lookup, self, onFoundResponse);
}

fn onFoundResponse(self: *Lookup, response: [:0]const u8) void {
    defer self.deinit();
    if (!std.mem.eql(u8, response, "write")) return;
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
