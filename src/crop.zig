//! The Crop Margins dialog: crop pages to their content, a margin around it, as one undo
//! step; or from the whole page, the margin off its edges, none taking the crop away.
//! The choices are kept while the app runs, a margin for each way.

const std = @import("std");
const c = @import("c");
const ui = @import("ui.zig");
const rows = @import("rows.zig");
const tools = @import("tools.zig");
const Document = @import("Document.zig");
const PagePicker = @import("PagePicker.zig");

const MM = @import("geometry.zig").PT_PER_MM;

pub const Options = struct {
    pages: PagePicker.Choice = .{ .which = .current },
    crop: Document.Crop = .{},
};

var last: Options = .{};
/// Millimeters, off the edges of the whole page and around the content: by
/// `@intFromBool(to_content)`
var margins: [2]f64 = .{ 0, 5 };

const State = struct {
    allocator: std.mem.Allocator,
    dialog: tools.Dialog,
    chosen: tools.Callback(Options),
    to_content: *c.AdwSwitchRow,
    margin: *c.AdwSpinRow,
    pages: PagePicker,
    same_size: *c.AdwSwitchRow,
    current: usize,
    /// Which pages are cropped, null if that is unknown; owned
    cropped: ?[]bool,

    pub fn deinit(self: *State) void {
        if (self.cropped) |p| self.allocator.free(p);
    }
};

/// Show the dialog over `parent`, about page `current` of `page_count`, `cropped` saying
/// which are cropped (owned, null if unknown); choosing Crop closes it and calls `onChosen`
pub fn show(
    allocator: std.mem.Allocator,
    parent: *c.GtkWidget,
    current: usize,
    page_count: usize,
    cropped: ?[]bool,
    comptime T: type,
    target: *T,
    comptime onChosen: fn (*T, Options) void,
) void {
    const state = allocator.create(State) catch {
        if (cropped) |p| allocator.free(p);
        return;
    };
    const d = tools.Dialog.create("Crop Margins", "_Crop", false);

    const g = d.group("", null);
    const to_content = rows.switchRow(g, "Crop to Content", null, !last.crop.full);
    const margin = rows.spinRow(g, "Margin", null, 0, 50, margins[@intFromBool(!last.crop.full)]);

    const pg = d.group("", null);
    const pages = PagePicker.add(pg, last.pages, page_count);
    const same_size = rows.switchRow(pg, "Same Size", "One crop for all pages", last.crop.same_size);

    state.* = .{
        .allocator = allocator,
        .dialog = d,
        .chosen = .init(T, target, onChosen),
        .to_content = to_content,
        .margin = ui.cast(*c.AdwSpinRow, margin),
        .pages = pages,
        .same_size = same_size,
        .current = current,
        .cropped = cropped,
    };
    ui.connect(to_content, "notify::active", &onToggled, state);
    ui.connect(margin, "notify::value", &onMargin, state);
    pages.connect(&onChanged, state);
    ui.connect(d.ok, "clicked", &onCrop, state);
    update(state);
    d.present(parent, State, state);
}

/// Whether any of the chosen pages is cropped, or may be
fn anyCropped(state: *State) bool {
    const cropped = state.cropped orelse return true;
    const chosen = state.pages.choice().pages(state.allocator, state.current, cropped.len) orelse return true;
    defer state.allocator.free(chosen);
    for (chosen) |p| {
        if (cropped[p]) return true;
    }
    return false;
}

/// One size is for cropping to content, for more than one page; the pages must be
/// there, and to restore, cropped. The rows say what the button will do: without
/// content or margin, restore.
fn update(state: *State) void {
    const to_content = rows.isOn(state.to_content);
    const restoring = !to_content and c.adw_spin_row_get_value(state.margin) == 0;
    const pages_ok = state.pages.update(state.allocator);
    const nothing_to_restore = restoring and pages_ok and !anyCropped(state);
    c.gtk_widget_set_visible(ui.cast(*c.GtkWidget, state.same_size), @intFromBool(to_content and state.pages.many()));
    c.gtk_button_set_label(ui.cast(*c.GtkButton, state.dialog.ok), if (restoring) "_Restore" else "_Crop");
    c.adw_action_row_set_subtitle(ui.cast(*c.AdwActionRow, state.to_content), if (to_content)
        "Crop around what is drawn"
    else if (nothing_to_restore and std.mem.findScalar(bool, state.cropped.?, true) == null)
        "This PDF has no crops"
    else if (nothing_to_restore)
        if (state.pages.many()) "These pages aren't cropped" else "This page isn't cropped"
    else if (restoring)
        "Show each whole page, with what a crop hid"
    else
        "Crop in from the edges of each whole page");
    c.adw_action_row_set_subtitle(ui.cast(*c.AdwActionRow, state.margin), if (to_content)
        "Millimeters around the content"
    else
        "Millimeters off each edge");
    c.gtk_widget_set_sensitive(state.dialog.ok, @intFromBool(pages_ok and !nothing_to_restore));
}

fn onChanged(_: *c.GObject, _: ?*c.GParamSpec, data: ?*anyopaque) callconv(.c) void {
    update(ui.cast(*State, data.?));
}

/// Each way keeps its own margin: show the one for the way chosen now
fn onToggled(_: *c.GObject, _: ?*c.GParamSpec, data: ?*anyopaque) callconv(.c) void {
    const state = ui.cast(*State, data.?);
    c.adw_spin_row_set_value(state.margin, margins[@intFromBool(rows.isOn(state.to_content))]);
    update(state);
}

fn onMargin(_: *c.GObject, _: ?*c.GParamSpec, data: ?*anyopaque) callconv(.c) void {
    const state = ui.cast(*State, data.?);
    margins[@intFromBool(rows.isOn(state.to_content))] = c.adw_spin_row_get_value(state.margin);
    update(state);
}

fn onCrop(_: *c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    const state = ui.cast(*State, data.?);
    last = .{
        .pages = state.pages.choice(),
        .crop = .{
            .margin = @as(f32, @floatCast(c.adw_spin_row_get_value(state.margin))) * MM,
            .same_size = rows.isOn(state.same_size),
            .full = !rows.isOn(state.to_content),
        },
    };
    const chosen = state.chosen;
    state.dialog.close();
    chosen.run(last);
}
