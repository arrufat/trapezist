//! Merge PDFs dialog: pick and reorder PDFs to join into a single file

const std = @import("std");
const c = @import("c");
const ui = @import("../ui.zig");
const i18n = @import("../i18n.zig");
const tr = i18n.tr;
const tools = @import("../tools.zig");
const FileList = @import("FileList.zig");

pub const Options = struct {
    /// Borrowed slice valid during the callback
    paths: []const [:0]const u8,
};

const State = struct {
    allocator: std.mem.Allocator,
    dialog: tools.Dialog,
    chosen: tools.Callback(Options),
    files: ?*FileList = null,

    pub fn deinit(self: *State) void {
        if (self.files) |f| f.destroy();
    }
};

/// Merge closes the dialog and calls `onChosen` with the ordered PDF paths
pub fn show(
    allocator: std.mem.Allocator,
    parent: *c.GtkWidget,
    initial_paths: []const [:0]const u8,
    comptime T: type,
    target: *T,
    comptime onChosen: fn (*T, Options) void,
) void {
    const state = allocator.create(State) catch return;
    const d = tools.Dialog.create(tr("Merge PDFs"), tr("_Merge…"), false);
    d.setWidth(540);
    state.* = .{
        .allocator = allocator,
        .dialog = d,
        .chosen = .init(T, target, onChosen),
    };

    const group = d.group(tr("Documents"), tr("Merged in the order shown below"));
    state.files = FileList.create(allocator, parent, group, tr("_Add PDFs…"), tr("Add PDFs to Merge"), tr("Add at least two PDFs to merge"), initial_paths, &onFilesChanged, state) catch {
        allocator.destroy(state);
        return;
    };
    onFilesChanged(state);

    ui.connect(d.ok, "clicked", &onMergeClicked, state);
    d.present(parent, State, state);
}

fn onFilesChanged(data: ?*anyopaque) void {
    const state = ui.cast(*State, data.?);
    // During `create`, not yet set
    const files = state.files orelse return;
    c.gtk_widget_set_sensitive(state.dialog.ok, @intFromBool(files.items().len >= 2));
}

fn onMergeClicked(_: *c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    const state = ui.cast(*State, data.?);
    const paths = state.files.?.items();
    if (paths.len < 2) return;
    const slices = state.allocator.alloc([:0]const u8, paths.len) catch return;
    defer state.allocator.free(slices);
    for (paths, slices) |p, *s| s.* = p;
    state.dialog.close();
    state.chosen.run(.{ .paths = slices });
}
