//! Details given to many documents at once, as an author or keywords: a field left blank
//! keeps what each document says

const std = @import("std");
const c = @import("c");

const library = @import("core").library;
const collection = @import("collection.zig");
const writeback = @import("writeback.zig");
const Window = @import("Window.zig");
const rows = @import("rows.zig");
const ui = @import("ui.zig");
const i18n = @import("i18n.zig");
const tr = i18n.tr;

/// Row title, marked for translation; the title is left out, as it's each document's own
const fields = [_]struct { library.Field, [*:0]const u8 }{
    .{ .author, i18n.mark("Author") },
    .{ .subject, i18n.mark("Subject") },
    .{ .keywords, i18n.mark("Keywords") },
};

/// Freed as the dialog goes
const State = struct {
    window: *Window,
    /// Owned
    paths: [][:0]u8,
    entries: [fields.len]*c.AdwEntryRow,
    append_keywords: *c.AdwSwitchRow,

    fn deinit(self: *State) void {
        const a = self.window.allocator;
        for (self.paths) |p| a.free(p);
        a.free(self.paths);
        a.destroy(self);
    }
};

/// Ask what to give the documents among `paths`, borrowed, whose details can be changed, and
/// write it into them
pub fn show(window: *Window, paths: []const []const u8) void {
    const a = window.allocator;
    var pdfs: std.ArrayList([:0]u8) = .empty;
    var signed: usize = 0;
    for (paths) |path| {
        if (!isWritable(path)) continue;
        if (collection.find(path)) |pos| signed += @intFromBool(collection.all()[pos].details.signed);
        pdfs.append(a, a.dupeSentinel(u8, path, 0) catch continue) catch {};
    }
    if (pdfs.items.len == 0) {
        pdfs.deinit(a);
        window.showToast(tr("The details of these documents can't be changed"));
        return;
    }
    const state = a.create(State) catch return;
    state.* = .{
        .window = window,
        .paths = pdfs.toOwnedSlice(a) catch {
            a.destroy(state);
            return;
        },
        .entries = undefined,
        .append_keywords = undefined,
    };

    var heading_buf: [128]u8 = undefined;
    const n: c_int = @intCast(state.paths.len);
    const heading = i18n.print(&heading_buf, i18n.trn("Change %d Document", "Change %d Documents", state.paths.len), .{n});
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(a);
    body.appendSlice(a, std.mem.span(tr("Fields left blank keep what each document says. Changes are written into the files."))) catch {};
    const skipped = paths.len - state.paths.len;
    if (skipped > 0) {
        var buf: [160]u8 = undefined;
        body.appendSlice(a, " ") catch {};
        body.appendSlice(a, i18n.print(&buf, i18n.trn("%d document whose details can't be changed is left as it is.", "%d documents whose details can't be changed are left as they are.", skipped), .{@as(c_int, @intCast(skipped))})) catch {};
    }
    if (signed > 0) {
        var buf: [160]u8 = undefined;
        body.appendSlice(a, " ") catch {};
        body.appendSlice(a, i18n.print(&buf, i18n.trn("%d is signed: its signatures will show the change.", "%d are signed: their signatures will show the change.", signed), .{@as(c_int, @intCast(signed))})) catch {};
    }
    body.append(a, 0) catch {};

    const dialog = c.adw_alert_dialog_new(heading.ptr, @ptrCast(body.items.ptr));
    const list = ui.cast(*c.AdwPreferencesGroup, c.adw_preferences_group_new());
    for (fields, &state.entries) |field, *entry| {
        entry.* = rows.entryRow(list, tr(field[1]), "");
    }
    state.append_keywords = rows.switchRow(list, tr("Add to Keywords"), tr("Keep each document's own keywords too"), true);
    c.adw_alert_dialog_set_extra_child(@ptrCast(dialog), ui.cast(*c.GtkWidget, list));
    c.adw_alert_dialog_add_response(@ptrCast(dialog), "cancel", tr("_Cancel"));
    c.adw_alert_dialog_add_response(@ptrCast(dialog), "change", tr("C_hange"));
    c.adw_alert_dialog_set_response_appearance(@ptrCast(dialog), "change", c.ADW_RESPONSE_SUGGESTED);
    c.adw_alert_dialog_set_default_response(@ptrCast(dialog), "change");
    c.adw_alert_dialog_set_close_response(@ptrCast(dialog), "cancel");
    ui.connect(dialog, "response", &onResponse, state);
    c.adw_dialog_present(@ptrCast(dialog), @ptrCast(window.window));
}

/// One whose details can be changed, as the collection read it or as named
pub fn isWritable(path: []const u8) bool {
    if (collection.find(path)) |pos| {
        const item = &collection.all()[pos];
        if (item.probed) return item.details.writable;
    }
    return library.writableByName(path);
}

fn onResponse(_: *c.AdwAlertDialog, response: [*:0]const u8, data: ?*anyopaque) callconv(.c) void {
    const state: *State = @ptrCast(@alignCast(data orelse return));
    defer state.deinit();
    if (!std.mem.eql(u8, std.mem.span(response), "change")) return;
    var changes: [fields.len]library.Change = undefined;
    var n: usize = 0;
    for (fields, state.entries) |field, entry| {
        const text = std.mem.span(c.gtk_editable_get_text(ui.cast(*c.GtkEditable, entry)));
        if (std.mem.trim(u8, text, " \t\r\n").len == 0) continue;
        const append = field[0] == .keywords and c.adw_switch_row_get_active(state.append_keywords) != 0;
        changes[n] = .{ .field = field[0], .value = text, .mode = if (append) .append else .replace };
        n += 1;
    }
    if (n == 0) return;
    const w = state.window;
    writeback.write(w.allocator, w.io, @ptrCast(state.paths), changes[0..n]);
}
