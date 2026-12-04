//! User preferences, shared by all windows and kept in $XDG_CONFIG_HOME/trapezist/settings.ini.
//! Also the Preferences dialog that edits them.

const std = @import("std");
const c = @import("c");
const ui = @import("gtk_util.zig");

pub const Settings = struct {
    /// Dragging an image out also offers the picture itself, for apps that take image data
    /// but not files. Files and others then save that instead of the file, as a PNG.
    drag_image_data: bool = false,
};

/// The current preferences: defaults until `load`
pub var current: Settings = .{};

const GROUP = "General";

fn filePath(buf: []u8) ?[:0]const u8 {
    return std.fmt.bufPrintSentinel(buf, "{s}/trapezist/settings.ini", .{std.mem.span(c.g_get_user_config_dir())}, 0) catch null;
}

/// Read the preferences file; missing keys, or a missing file, keep the defaults
pub fn load() void {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = filePath(&buf) orelse return;
    const kf = c.g_key_file_new().?;
    defer c.g_key_file_free(kf);
    if (c.g_key_file_load_from_file(kf, path.ptr, c.G_KEY_FILE_NONE, null) == 0) return;
    var err: ?*c.GError = null;
    const v = c.g_key_file_get_boolean(kf, GROUP, "drag-image-data", &err);
    if (err) |e| c.g_error_free(e) else current.drag_image_data = v != 0;
}

/// Write the preferences file
pub fn save() void {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = filePath(&buf) orelse return;
    const dir = std.fs.path.dirname(path) orelse return;
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_z = std.fmt.bufPrintSentinel(&dir_buf, "{s}", .{dir}, 0) catch return;
    if (c.g_mkdir_with_parents(dir_z.ptr, 0o700) != 0) return;

    const kf = c.g_key_file_new().?;
    defer c.g_key_file_free(kf);
    // Keep keys this version doesn't know
    _ = c.g_key_file_load_from_file(kf, path.ptr, c.G_KEY_FILE_KEEP_COMMENTS, null);
    c.g_key_file_set_boolean(kf, GROUP, "drag-image-data", @intFromBool(current.drag_image_data));
    _ = c.g_key_file_save_to_file(kf, path.ptr, null);
}

/// The Preferences dialog, over `parent`; changes apply and are saved at once
pub fn showDialog(parent: *c.GtkWidget) void {
    const dialog = c.adw_preferences_dialog_new();
    const page = ui.cast(*c.AdwPreferencesPage, c.adw_preferences_page_new());
    c.adw_preferences_page_set_title(page, "General");
    c.adw_preferences_page_set_icon_name(page, "preferences-system-symbolic");

    const images = ui.cast(*c.AdwPreferencesGroup, c.adw_preferences_group_new());
    c.adw_preferences_group_set_title(images, "Images");
    const drag_row = c.adw_switch_row_new();
    const pref = ui.cast(*c.AdwPreferencesRow, drag_row);
    c.adw_preferences_row_set_title(pref, "Drag Images as Image Data");
    c.adw_action_row_set_subtitle(
        ui.cast(*c.AdwActionRow, drag_row),
        "For apps that don't take files; file managers then save a PNG",
    );
    c.adw_switch_row_set_active(ui.cast(*c.AdwSwitchRow, drag_row), @intFromBool(current.drag_image_data));
    ui.connect(drag_row, "notify::active", &onDragImageDataChanged, null);
    c.adw_preferences_group_add(images, drag_row);

    c.adw_preferences_page_add(page, images);
    c.adw_preferences_dialog_add(ui.cast(*c.AdwPreferencesDialog, dialog), page);
    c.adw_dialog_present(ui.cast(*c.AdwDialog, dialog), parent);
}

fn onDragImageDataChanged(row: *c.AdwSwitchRow, _: ?*c.GParamSpec, _: ?*anyopaque) callconv(.c) void {
    current.drag_image_data = c.adw_switch_row_get_active(row) != 0;
    save();
}
