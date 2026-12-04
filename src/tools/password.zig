//! The Protect dialog: a password to open the PDF, and what readers may do without the
//! owner's, as `mutool clean -E aes-256` does. Passwords are not kept; the rest is.

const std = @import("std");
const c = @import("c");
const ui = @import("../ui.zig");
const tools = @import("../tools.zig");
const Document = @import("../Document.zig");

/// A password, held here as the dialog closes with its entries
pub const Secret = struct {
    buf: [Document.MAX_PASSWORD + 1]u8 = @splat(0),
    len: usize = 0,

    pub fn set(self: *Secret, value: []const u8) void {
        self.clear();
        self.len = @min(value.len, Document.MAX_PASSWORD);
        @memcpy(self.buf[0..self.len], value[0..self.len]);
    }

    pub fn slice(self: *const Secret) [:0]const u8 {
        return self.buf[0..self.len :0];
    }

    pub fn clear(self: *Secret) void {
        std.crypto.secureZero(u8, &self.buf);
        self.len = 0;
    }
};

pub const Options = struct {
    /// Empty for none
    user: Secret = .{},
    /// Empty when nothing is restricted
    owner: Secret = .{},
    allow: Document.Permissions = .{},

    pub fn clear(self: *Options) void {
        self.user.clear();
        self.owner.clear();
    }
};

const Last = struct {
    require: bool = true,
    restrict: bool = false,
    allow: Document.Permissions = .{},
};
var last: Last = .{};

const State = struct {
    allocator: std.mem.Allocator,
    dialog: tools.Dialog,
    chosen: tools.Callback(Options),
    require: *c.AdwExpanderRow,
    password: *c.GtkEditable,
    confirm: *c.GtkEditable,
    restrict: *c.AdwExpanderRow,
    print: *c.AdwSwitchRow,
    copy: *c.AdwSwitchRow,
    edit: *c.AdwSwitchRow,
    owner: *c.GtkEditable,
};

/// Show the dialog over `parent`; choosing Protect closes it and calls `onChosen`
pub fn show(
    allocator: std.mem.Allocator,
    parent: *c.GtkWidget,
    unsaved: bool,
    comptime T: type,
    target: *T,
    comptime onChosen: fn (*T, Options) void,
) void {
    const state = allocator.create(State) catch return;
    const d = tools.Dialog.create("Protect PDF", "_Protect…", unsaved);

    const open = d.group("Opening", null);
    const require = tools.expanderRow(open, "Require a Password", "Without it, the PDF can't be opened", last.require);
    c.adw_expander_row_set_expanded(require, @intFromBool(last.require));
    const password = passwordRow(require, "Password");
    const confirm = passwordRow(require, "Confirm Password");

    const limits = d.group("Restrictions", "Most apps enforce them, but some ignore them");
    const restrict = tools.expanderRow(limits, "Limit What Readers Can Do", "The owner password lifts the limits", last.restrict);
    c.adw_expander_row_set_expanded(restrict, @intFromBool(last.restrict));
    const print = allowRow(restrict, "Allow Printing", last.allow.print);
    const copy = allowRow(restrict, "Allow Copying", last.allow.copy);
    c.adw_action_row_set_subtitle(ui.cast(*c.AdwActionRow, copy), "Text and images");
    const edit = allowRow(restrict, "Allow Editing", last.allow.edit);
    c.adw_action_row_set_subtitle(ui.cast(*c.AdwActionRow, edit), "Annotations, forms and pages");
    const owner = passwordRow(restrict, "Owner Password");

    state.* = .{
        .allocator = allocator,
        .dialog = d,
        .chosen = .init(T, target, onChosen),
        .require = require,
        .password = password,
        .confirm = confirm,
        .restrict = restrict,
        .print = print,
        .copy = copy,
        .edit = edit,
        .owner = owner,
    };
    for ([_]*c.GtkEditable{ password, confirm, owner }) |e| ui.connect(e, "changed", &onChanged, state);
    for ([_]*c.AdwExpanderRow{ require, restrict }) |r| ui.connect(r, "notify::enable-expansion", &onToggled, state);
    ui.connect(d.ok, "clicked", &onProtect, state);
    validate(state);
    d.present(parent, State, state);
}

fn passwordRow(parent: *c.AdwExpanderRow, title: [*:0]const u8) *c.GtkEditable {
    const row = c.adw_password_entry_row_new();
    c.adw_preferences_row_set_title(ui.cast(*c.AdwPreferencesRow, row), title);
    c.adw_expander_row_add_row(parent, row);
    return ui.cast(*c.GtkEditable, row);
}

fn allowRow(parent: *c.AdwExpanderRow, title: [*:0]const u8, active: bool) *c.AdwSwitchRow {
    const row = c.adw_switch_row_new();
    c.adw_preferences_row_set_title(ui.cast(*c.AdwPreferencesRow, row), title);
    c.adw_switch_row_set_active(ui.cast(*c.AdwSwitchRow, row), @intFromBool(active));
    c.adw_expander_row_add_row(parent, row);
    return ui.cast(*c.AdwSwitchRow, row);
}

fn text(e: *c.GtkEditable) []const u8 {
    return std.mem.span(c.gtk_editable_get_text(e));
}

fn isEnabled(row: *c.AdwExpanderRow) bool {
    return c.adw_expander_row_get_enable_expansion(row) != 0;
}

fn markError(e: *c.GtkEditable, wrong: bool) void {
    const w = ui.cast(*c.GtkWidget, e);
    if (wrong) c.gtk_widget_add_css_class(w, "error") else c.gtk_widget_remove_css_class(w, "error");
}

/// Protect only with a password confirmed, or restrictions an owner password lifts, and
/// one apart from the password to open it, which would lift them too
fn validate(state: *State) void {
    const require = isEnabled(state.require);
    const restrict = isEnabled(state.restrict);
    const pw = text(state.password);
    const confirm = text(state.confirm);
    const owner = text(state.owner);
    const max = Document.MAX_PASSWORD;

    const mismatch = confirm.len > 0 and !std.mem.eql(u8, pw, confirm);
    const same = require and owner.len > 0 and std.mem.eql(u8, pw, owner);
    markError(state.confirm, mismatch);
    markError(state.owner, same);
    markError(state.password, pw.len > max);

    var ok = require or restrict;
    if (require) ok = ok and pw.len > 0 and pw.len <= max and std.mem.eql(u8, pw, confirm);
    if (restrict) ok = ok and owner.len > 0 and owner.len <= max and !same;
    c.gtk_widget_set_sensitive(state.dialog.ok, @intFromBool(ok));
}

fn onChanged(_: *c.GtkEditable, data: ?*anyopaque) callconv(.c) void {
    validate(ui.cast(*State, data.?));
}

fn onToggled(_: *c.AdwExpanderRow, _: ?*c.GParamSpec, data: ?*anyopaque) callconv(.c) void {
    validate(ui.cast(*State, data.?));
}

fn onProtect(_: *c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    const state = ui.cast(*State, data.?);
    const restrict = isEnabled(state.restrict);
    last = .{
        .require = isEnabled(state.require),
        .restrict = restrict,
        .allow = .{ .print = tools.isOn(state.print), .copy = tools.isOn(state.copy), .edit = tools.isOn(state.edit) },
    };
    var opts: Options = .{ .allow = if (restrict) last.allow else .{} };
    if (last.require) opts.user.set(text(state.password));
    if (restrict) opts.owner.set(text(state.owner));
    const chosen = state.chosen;
    state.dialog.close();
    chosen.run(opts);
    opts.clear();
}
