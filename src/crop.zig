//! The Crop Margins dialog: crop pages to what is drawn on them, a margin around it, as
//! one undo step; or take the crop away. The choices are kept while the app runs.

const std = @import("std");
const c = @import("c");
const ui = @import("ui.zig");
const tools = @import("tools.zig");
const Document = @import("Document.zig");

const MM = @import("geometry.zig").PT_PER_MM;

pub const Options = struct {
    /// Every page, or only the one asked about
    every_page: bool = false,
    crop: Document.Crop = .{},
};

var last: Options = .{ .crop = .{ .margin = 5 * MM } };

const State = struct {
    allocator: std.mem.Allocator,
    dialog: tools.Dialog,
    chosen: tools.Callback(Options),
    mode: *c.AdwComboRow,
    margin: *c.AdwSpinRow,
    every_page: *c.AdwSwitchRow,
    same_size: *c.AdwSwitchRow,

    fn full(self: *const State) bool {
        return c.adw_combo_row_get_selected(self.mode) == 1;
    }
};

/// Show the dialog over `parent`, about page `page_index` (from 0) of `page_count`;
/// choosing Crop closes it and calls `onChosen`
pub fn show(
    allocator: std.mem.Allocator,
    parent: *c.GtkWidget,
    page_index: usize,
    page_count: usize,
    comptime T: type,
    target: *T,
    comptime onChosen: fn (*T, Options) void,
) void {
    const state = allocator.create(State) catch return;
    const d = tools.Dialog.create("Crop Margins", "_Crop", false);

    const g = d.group("Margins", null);
    const labels = [_:null]?[*:0]const u8{ "To What Is Drawn", "Not at All" };
    const model = c.gtk_string_list_new(@ptrCast(&labels));
    const mode = ui.cast(*c.AdwComboRow, c.adw_combo_row_new());
    c.adw_combo_row_set_model(mode, ui.cast(*c.GListModel, model));
    c.g_object_unref(model);
    c.adw_preferences_row_set_title(ui.cast(*c.AdwPreferencesRow, mode), "Crop");
    c.adw_combo_row_set_selected(mode, @intFromBool(last.crop.full));
    c.adw_preferences_group_add(g, ui.cast(*c.GtkWidget, mode));

    const margin = c.adw_spin_row_new_with_range(0, 50, 1);
    c.adw_preferences_row_set_title(ui.cast(*c.AdwPreferencesRow, margin), "Margin");
    c.adw_action_row_set_subtitle(ui.cast(*c.AdwActionRow, margin), "Millimeters kept around it");
    c.adw_spin_row_set_value(ui.cast(*c.AdwSpinRow, margin), @round(last.crop.margin / MM));
    c.adw_preferences_group_add(g, margin);

    var page_buf: [64]u8 = undefined;
    const only = std.fmt.bufPrintSentinel(&page_buf, "Otherwise page {d} only", .{page_index + 1}, 0) catch "Otherwise this page only";
    // With one page, there are no others to crop
    const pages = d.group("Pages", null);
    c.gtk_widget_set_visible(ui.cast(*c.GtkWidget, pages), @intFromBool(page_count > 1));
    const every_page = tools.switchRow(pages, "Every Page", only.ptr, last.every_page or page_count == 1);
    const same_size = tools.switchRow(pages, "Same Size", "One crop holding what is drawn on them all, so pages don't change size as you read", last.crop.same_size);

    state.* = .{
        .allocator = allocator,
        .dialog = d,
        .chosen = .init(T, target, onChosen),
        .mode = mode,
        .margin = ui.cast(*c.AdwSpinRow, margin),
        .every_page = every_page,
        .same_size = same_size,
    };
    ui.connect(mode, "notify::selected", &onChanged, state);
    ui.connect(every_page, "notify::active", &onChanged, state);
    ui.connect(d.ok, "clicked", &onCrop, state);
    update(state);
    d.present(parent, State, state);
}

/// The margin and one size are for cropping, one size for more than one page
fn update(state: *State) void {
    const cropping = !state.full();
    c.gtk_widget_set_sensitive(ui.cast(*c.GtkWidget, state.margin), @intFromBool(cropping));
    c.gtk_widget_set_visible(ui.cast(*c.GtkWidget, state.same_size), @intFromBool(cropping and tools.isOn(state.every_page)));
    c.gtk_button_set_label(ui.cast(*c.GtkButton, state.dialog.ok), if (cropping) "_Crop" else "_Uncrop");
}

fn onChanged(_: *c.GObject, _: ?*c.GParamSpec, data: ?*anyopaque) callconv(.c) void {
    update(ui.cast(*State, data.?));
}

fn onCrop(_: *c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    const state = ui.cast(*State, data.?);
    last = .{
        .every_page = tools.isOn(state.every_page),
        .crop = .{
            .margin = @as(f32, @floatCast(c.adw_spin_row_get_value(state.margin))) * MM,
            .same_size = tools.isOn(state.same_size),
            .full = state.full(),
        },
    };
    const chosen = state.chosen;
    state.dialog.close();
    chosen.run(last);
}
