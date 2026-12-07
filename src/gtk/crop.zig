//! Crop Margins dialog: crop to content or in from the page edges, as one undo step.
//! A zero margin off the edges restores the page

const std = @import("std");
const c = @import("c");
const ui = @import("ui.zig");
const i18n = @import("i18n.zig");
const tr = i18n.tr;
const rows = @import("rows.zig");
const tools = @import("tools.zig");
const Document = @import("core").Document;
const PagePicker = @import("PagePicker.zig");

const MM = @import("core").geometry.PT_PER_MM;

pub const Options = struct {
    pages: PagePicker.Choice = .{ .which = .current },
    crop: Document.Crop = .{},
};

var last: Options = .{};
/// Millimeters, indexed by `@intFromBool(to_content)`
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
    /// Owned; null if unknown
    cropped: ?[]bool,

    pub fn deinit(self: *State) void {
        if (self.cropped) |p| self.allocator.free(p);
    }
};

/// Takes ownership of `cropped` (null if unknown); Crop closes it and calls `onChosen`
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
    const d = tools.Dialog.create(tr("Crop Margins"), tr("_Crop"), false);

    const g = d.group("", null);
    const to_content = rows.switchRow(g, tr("Crop to Content"), null, !last.crop.full);
    const margin = rows.spinRow(g, tr("Margin"), null, 0, 50, margins[@intFromBool(!last.crop.full)]);
    rows.setUnit(margin, "mm");

    const pg = d.group("", null);
    const pages = PagePicker.add(pg, last.pages, page_count);
    const same_size = rows.switchRow(pg, tr("Same Size"), tr("One crop for all pages"), last.crop.same_size);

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

/// True if unknown
fn anyCropped(state: *State) bool {
    const cropped = state.cropped orelse return true;
    const chosen = state.pages.choice().pages(state.allocator, state.current, cropped.len) orelse return true;
    defer state.allocator.free(chosen);
    for (chosen) |p| {
        if (cropped[p]) return true;
    }
    return false;
}

/// Restoring is cropping off the edges with no margin; it needs a cropped page
fn update(state: *State) void {
    const to_content = rows.isOn(state.to_content);
    const restoring = !to_content and c.adw_spin_row_get_value(state.margin) == 0;
    const pages_ok = state.pages.update(state.allocator);
    const nothing_to_restore = restoring and pages_ok and !anyCropped(state);
    c.gtk_widget_set_visible(ui.cast(*c.GtkWidget, state.same_size), @intFromBool(to_content and state.pages.many()));
    c.gtk_button_set_label(ui.cast(*c.GtkButton, state.dialog.ok), if (restoring) tr("_Restore") else tr("_Crop"));
    c.adw_action_row_set_subtitle(ui.cast(*c.AdwActionRow, state.to_content), if (to_content)
        tr("Trim to the visible content")
    else if (nothing_to_restore and std.mem.findScalar(bool, state.cropped.?, true) == null)
        tr("This PDF has no crops")
    else if (nothing_to_restore)
        if (state.pages.many()) tr("These pages aren't cropped") else tr("This page isn't cropped")
    else if (restoring)
        tr("Show the full pages again")
    else
        tr("Trim from the edges of each page"));
    c.adw_action_row_set_subtitle(ui.cast(*c.AdwActionRow, state.margin), if (to_content)
        tr("Around the content")
    else
        tr("Off each edge"));
    c.gtk_widget_set_sensitive(state.dialog.ok, @intFromBool(pages_ok and !nothing_to_restore));
}

fn onChanged(_: *c.GObject, _: ?*c.GParamSpec, data: ?*anyopaque) callconv(.c) void {
    update(ui.cast(*State, data.?));
}

/// Each way of cropping keeps its own margin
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
