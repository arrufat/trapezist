//! Shared parts of the Tools dialogs in tools/, which each rewrite the PDF into a new file

const c = @import("c");
const ui = @import("ui.zig");
const i18n = @import("i18n.zig");
const tr = i18n.tr;
const rows = @import("rows.zig");
pub const compress = @import("tools/compress.zig");
pub const flatten = @import("tools/flatten.zig");
pub const password = @import("tools/password.zig");
pub const repair = @import("tools/repair.zig");
pub const convert = @import("tools/convert.zig");
pub const merge = @import("tools/merge.zig");
pub const split = @import("tools/split.zig");
pub const compare = @import("tools/compare.zig");
pub const n_up = @import("tools/n_up.zig");
pub const cut = @import("tools/cut.zig");
pub const poster = @import("tools/poster.zig");

/// Paper sizes, width and height in points, portrait
pub const papers = [_][2]f32{ .{ 595.28, 841.89 }, .{ 841.89, 1190.55 }, .{ 612, 792 }, .{ 612, 1008 } };
pub const paper_labels = [_:null]?[*:0]const u8{
    "A4",
    "A3",
    // Translators: US Letter paper
    i18n.mark("Letter"),
    // Translators: US Legal paper
    i18n.mark("Legal"),
};

pub fn Callback(comptime Opts: type) type {
    return struct {
        pub const Options = Opts;
        target: *anyopaque,
        call: *const fn (*anyopaque, Opts) void,

        pub fn init(comptime T: type, target: *T, comptime f: fn (*T, Opts) void) @This() {
            const Wrap = struct {
                fn call(t: *anyopaque, opts: Opts) void {
                    f(ui.cast(*T, t), opts);
                }
            };
            return .{ .target = target, .call = &Wrap.call };
        }

        pub fn run(self: @This(), opts: Opts) void {
            self.call(self.target, opts);
        }
    };
}

/// The tool connects `ok`
pub const Dialog = struct {
    dialog: *c.AdwDialog,
    page: *c.AdwPreferencesPage,
    ok: *c.GtkWidget,

    /// `unsaved`: the tool saves the document's changes first
    pub fn create(title: [*:0]const u8, action: [*:0]const u8, unsaved: bool) Dialog {
        const page = ui.cast(*c.AdwPreferencesPage, c.adw_preferences_page_new());
        const h = ui.actionHeader(action);
        const dialog = if (unsaved) dialog: {
            const banner = c.adw_banner_new(tr("Unsaved changes will be saved first"));
            c.adw_banner_set_revealed(ui.cast(*c.AdwBanner, banner), 1);
            break :dialog ui.pageDialog(title, &.{ h.header, banner }, page, 480);
        } else ui.pageDialog(title, &.{h.header}, page, 480);
        c.adw_dialog_set_default_widget(dialog, h.action);
        ui.connect(h.cancel, "clicked", &onCancel, dialog);
        return .{ .dialog = dialog, .page = page, .ok = h.action };
    }

    /// Frees `state` (with an `allocator` field) once the dialog is destroyed, not closed,
    /// as its rows still emit changes while they go
    pub fn present(self: Dialog, parent: *c.GtkWidget, comptime S: type, state: *S) void {
        const Free = struct {
            fn onGone(data: ?*anyopaque, _: ?*c.GObject) callconv(.c) void {
                const s = ui.cast(*S, data.?);
                if (@hasDecl(S, "deinit")) s.deinit();
                s.allocator.destroy(s);
            }
        };
        c.g_object_weak_ref(ui.cast(*c.GObject, self.dialog), &Free.onGone, state);
        c.adw_dialog_present(self.dialog, parent);
    }

    /// For longer rows
    pub fn setWidth(self: Dialog, width: c_int) void {
        c.gtk_widget_set_size_request(c.adw_dialog_get_child(self.dialog), width, -1);
    }

    pub fn close(self: Dialog) void {
        _ = c.adw_dialog_close(self.dialog);
    }

    /// Close the dialog and call `chosen` with `opts`; copies `chosen` first so `close`
    /// can't free it out from under the call
    pub fn submit(self: Dialog, chosen: anytype, opts: @TypeOf(chosen).Options) void {
        const cb = chosen;
        self.close();
        cb.run(opts);
    }

    pub fn group(self: Dialog, title: ?[*:0]const u8, description: ?[*:0]const u8) *c.AdwPreferencesGroup {
        return rows.group(self.page, title, description);
    }
};

fn onCancel(_: *c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    _ = c.adw_dialog_close(ui.cast(*c.AdwDialog, data.?));
}
