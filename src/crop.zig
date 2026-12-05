//! The Crop Margins dialog: crop pages to their content, a margin around it, as one undo
//! step; or take the crop away. The choices are kept while the app runs.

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

var last: Options = .{ .crop = .{ .margin = 5 * MM } };

const State = struct {
    allocator: std.mem.Allocator,
    dialog: tools.Dialog,
    chosen: tools.Callback(Options),
    to_content: *c.AdwSwitchRow,
    margin: *c.AdwSpinRow,
    pages: PagePicker,
    same_size: *c.AdwSwitchRow,
};

/// Show the dialog over `parent`, for a document of `page_count` pages; choosing Crop
/// closes it and calls `onChosen`
pub fn show(
    allocator: std.mem.Allocator,
    parent: *c.GtkWidget,
    page_count: usize,
    comptime T: type,
    target: *T,
    comptime onChosen: fn (*T, Options) void,
) void {
    const state = allocator.create(State) catch return;
    const d = tools.Dialog.create("Crop Margins", "_Crop", false);

    const g = d.group("", null);
    const to_content = rows.switchRow(g, "Crop to Content", null, !last.crop.full);
    const margin = rows.spinRow(g, "Margin", "Millimeters around the content", 0, 50, @round(last.crop.margin / MM));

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
    };
    ui.connect(to_content, "notify::active", &onChanged, state);
    pages.connect(&onChanged, state);
    ui.connect(d.ok, "clicked", &onCrop, state);
    update(state);
    d.present(parent, State, state);
}

/// The margin and one size are for cropping, one size for more than one page; the
/// pages must be there. The switch says what the button will do.
fn update(state: *State) void {
    const cropping = rows.isOn(state.to_content);
    const pages_ok = state.pages.update(state.allocator);
    c.gtk_widget_set_sensitive(ui.cast(*c.GtkWidget, state.margin), @intFromBool(cropping));
    c.gtk_widget_set_visible(ui.cast(*c.GtkWidget, state.same_size), @intFromBool(cropping and state.pages.many()));
    c.gtk_button_set_label(ui.cast(*c.GtkButton, state.dialog.ok), if (cropping) "_Crop" else "_Restore");
    c.adw_action_row_set_subtitle(ui.cast(*c.AdwActionRow, state.to_content), if (cropping)
        "Hide the margins around what is drawn"
    else
        "Show the whole page, with what a crop hid");
    c.gtk_widget_set_sensitive(state.dialog.ok, @intFromBool(pages_ok));
}

fn onChanged(_: *c.GObject, _: ?*c.GParamSpec, data: ?*anyopaque) callconv(.c) void {
    update(ui.cast(*State, data.?));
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
