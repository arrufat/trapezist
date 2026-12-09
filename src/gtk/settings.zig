//! User preferences in $XDG_CONFIG_HOME/trapezist/settings.ini, and the Preferences dialog

const std = @import("std");
const c = @import("c");
const ui = @import("ui.zig");
const i18n = @import("i18n.zig");
const tr = i18n.tr;
const rows = @import("rows.zig");
const decorations = @import("decorations.zig");
const Window = @import("Window.zig");
const Document = @import("core").Document;

pub const Settings = struct {
    /// Image drags also offer the image data, which apps like Files then save as a PNG
    drag_image_data: bool = false,
    /// Unset: everywhere but GNOME
    server_decorations: ?bool = null,
    /// For new windows; hiding it in a wide window clears this
    show_sidebar: bool = true,
    /// For new windows: the last one closed's, unmaximized
    window_width: c_int = 1100,
    window_height: c_int = 820,
    window_maximized: bool = false,
    /// Points; MuPDF's default for its A5 pages
    ebook_font_size: u8 = 11,
    ebook_font_family: BookFont = .original,
    /// Use the books' own stylesheets
    ebook_publisher_styles: bool = true,
    /// NUL-terminated; empty for the user's full name
    annot_author: [128]u8 = @splat(0),
};

/// The one set, else the user's full name, else their user name
pub fn annotAuthor() [:0]const u8 {
    const set = std.mem.sliceTo(&current.annot_author, 0);
    if (set.len > 0) return current.annot_author[0..set.len :0];
    return defaultAuthor();
}

fn defaultAuthor() [:0]const u8 {
    const real = std.mem.span(c.g_get_real_name());
    // GLib's answer when there is no full name
    if (real.len > 0 and !std.mem.eql(u8, real, "Unknown")) return real;
    return std.mem.span(c.g_get_user_name());
}

/// Saved unless it is the default
fn setAnnotAuthor(name: []const u8) void {
    const trimmed = std.mem.trim(u8, name, " \t");
    current.annot_author = @splat(0);
    if (!std.mem.eql(u8, trimmed, defaultAuthor())) {
        const len = @min(trimmed.len, current.annot_author.len - 1);
        @memcpy(current.annot_author[0..len], trimmed[0..len]);
    }
    Document.setAnnotAuthor(annotAuthor());
    save();
}

pub const ebook_font_sizes = .{ .min = 6, .max = 48 };

pub const BookFont = @import("core").Document.BookFont;

pub fn setBookFont(size: u8, family: BookFont) void {
    const s = std.math.clamp(size, ebook_font_sizes.min, ebook_font_sizes.max);
    if (s == current.ebook_font_size and family == current.ebook_font_family) return;
    current.ebook_font_size = s;
    current.ebook_font_family = family;
    save();
    reflowSoon();
}

pub fn setPublisherStyles(on: bool) void {
    if (on == current.ebook_publisher_styles) return;
    current.ebook_publisher_styles = on;
    save();
    reflowSoon();
}

/// Reflow open books once changes settle, as each reflow is slow
fn reflowSoon() void {
    if (reflow_timeout != 0) _ = c.g_source_remove(reflow_timeout);
    reflow_timeout = c.g_timeout_add(400, &onReflowTimeout, null);
}

/// Defaults until `load`
pub var current: Settings = .{};

const GROUP = "General";

fn filePath(buf: []u8) ?[:0]const u8 {
    return std.fmt.bufPrintSentinel(buf, "{s}/trapezist/settings.ini", .{std.mem.span(c.g_get_user_config_dir())}, 0) catch null;
}

fn readBool(kf: *c.GKeyFile, key: [*:0]const u8) ?bool {
    var err: ?*c.GError = null;
    const v = c.g_key_file_get_boolean(kf, GROUP, key, &err);
    if (err) |e| {
        c.g_error_free(e);
        return null;
    }
    return v != 0;
}

fn readInt(kf: *c.GKeyFile, key: [*:0]const u8) ?c_int {
    var err: ?*c.GError = null;
    const v = c.g_key_file_get_integer(kf, GROUP, key, &err);
    if (err) |e| {
        c.g_error_free(e);
        return null;
    }
    return v;
}

/// Missing keys or file keep the defaults
pub fn load() void {
    defer Document.setAnnotAuthor(annotAuthor());
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = filePath(&buf) orelse return;
    const kf = c.g_key_file_new().?;
    defer c.g_key_file_free(kf);
    if (c.g_key_file_load_from_file(kf, path.ptr, c.G_KEY_FILE_NONE, null) == 0) return;
    if (readBool(kf, "drag-image-data")) |v| current.drag_image_data = v;
    if (readBool(kf, "server-decorations")) |v| current.server_decorations = v;
    if (readBool(kf, "show-sidebar")) |v| current.show_sidebar = v;
    if (readInt(kf, "window-width")) |v| if (v > 0) {
        current.window_width = v;
    };
    if (readInt(kf, "window-height")) |v| if (v > 0) {
        current.window_height = v;
    };
    if (readBool(kf, "window-maximized")) |v| current.window_maximized = v;
    var err: ?*c.GError = null;
    const size = c.g_key_file_get_integer(kf, GROUP, "ebook-font-size", &err);
    if (err) |e| c.g_error_free(e) else current.ebook_font_size = @intCast(std.math.clamp(size, ebook_font_sizes.min, ebook_font_sizes.max));
    if (c.g_key_file_get_string(kf, GROUP, "ebook-font-family", null)) |name| {
        defer c.g_free(name);
        if (std.meta.stringToEnum(BookFont, std.mem.span(name))) |f| current.ebook_font_family = f;
    }
    if (readBool(kf, "ebook-publisher-styles")) |v| current.ebook_publisher_styles = v;
    if (c.g_key_file_get_string(kf, GROUP, "annotation-author", null)) |name| {
        defer c.g_free(name);
        const span = std.mem.span(name);
        const len = @min(span.len, current.annot_author.len - 1);
        @memcpy(current.annot_author[0..len], span[0..len]);
    }
}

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
    if (current.server_decorations) |ssd|
        c.g_key_file_set_boolean(kf, GROUP, "server-decorations", @intFromBool(ssd))
    else
        _ = c.g_key_file_remove_key(kf, GROUP, "server-decorations", null);
    c.g_key_file_set_boolean(kf, GROUP, "show-sidebar", @intFromBool(current.show_sidebar));
    c.g_key_file_set_integer(kf, GROUP, "window-width", current.window_width);
    c.g_key_file_set_integer(kf, GROUP, "window-height", current.window_height);
    c.g_key_file_set_boolean(kf, GROUP, "window-maximized", @intFromBool(current.window_maximized));
    c.g_key_file_set_integer(kf, GROUP, "ebook-font-size", current.ebook_font_size);
    c.g_key_file_set_string(kf, GROUP, "ebook-font-family", @tagName(current.ebook_font_family));
    c.g_key_file_set_boolean(kf, GROUP, "ebook-publisher-styles", @intFromBool(current.ebook_publisher_styles));
    if (current.annot_author[0] != 0)
        c.g_key_file_set_string(kf, GROUP, "annotation-author", @ptrCast(&current.annot_author))
    else
        _ = c.g_key_file_remove_key(kf, GROUP, "annotation-author", null);
    _ = c.g_key_file_save_to_file(kf, path.ptr, null);
}

/// Changes apply and save at once
pub fn showDialog(parent: *c.GtkWidget) void {
    const page = ui.cast(*c.AdwPreferencesPage, c.adw_preferences_page_new());

    // GNOME apps draw their own title bar; on GNOME the choice shows only once changed,
    // so it can be changed back
    if (!decorations.onGnome() or current.server_decorations != null) {
        const window = rows.group(page, tr("Window"), null);
        const deco_row = rows.switchRow(window, tr("System Title Bar"), tr("Let the system draw the window frame"), decorations.serverSide());
        ui.connect(deco_row, "notify::active", &onDecorationsChanged, null);
    }

    const books = rows.group(page, tr("Books"), null);
    const size_row = rows.spinRow(books, tr("Font Size"), tr("For EPUB, MOBI and FB2 books"), ebook_font_sizes.min, ebook_font_sizes.max, @floatFromInt(current.ebook_font_size));
    rows.setUnit(size_row, "pt");
    ui.connect(size_row, "notify::value", &onFontSizeChanged, null);

    const annots = rows.group(page, tr("Annotations"), null);
    const author_row = rows.entryRow(annots, tr("Author"), annotAuthor().ptr);
    // Saved on apply, not at each key
    c.adw_entry_row_set_show_apply_button(author_row, 1);
    ui.connect(author_row, "apply", &onAuthorApplied, null);

    const images = rows.group(page, tr("Images"), null);
    const drag_row = rows.switchRow(images, tr("Drag Image Data"), tr("For apps that don't accept files"), current.drag_image_data);
    ui.connect(drag_row, "notify::active", &onDragImageDataChanged, null);

    c.adw_dialog_present(ui.pageDialog(tr("Preferences"), &.{c.adw_header_bar_new()}, page, 560), parent);
}

fn onDragImageDataChanged(row: *c.AdwSwitchRow, _: ?*c.GParamSpec, _: ?*anyopaque) callconv(.c) void {
    current.drag_image_data = c.adw_switch_row_get_active(row) != 0;
    save();
}

fn onAuthorApplied(row: *c.AdwEntryRow, _: ?*anyopaque) callconv(.c) void {
    setAnnotAuthor(std.mem.span(c.gtk_editable_get_text(ui.cast(*c.GtkEditable, row))));
    // When emptied, show the fallback name
    c.gtk_editable_set_text(ui.cast(*c.GtkEditable, row), annotAuthor().ptr);
}

fn onDecorationsChanged(row: *c.AdwSwitchRow, _: ?*c.GParamSpec, _: ?*anyopaque) callconv(.c) void {
    // Back on the default, follow the desktop
    const active = c.adw_switch_row_get_active(row) != 0;
    current.server_decorations = if (active == decorations.serverSideByDefault()) null else active;
    save();
    decorations.applyAll();
}

var reflow_timeout: c.guint = 0;

fn onFontSizeChanged(row: *c.AdwSpinRow, _: ?*c.GParamSpec, _: ?*anyopaque) callconv(.c) void {
    setBookFont(@intFromFloat(c.adw_spin_row_get_value(row)), current.ebook_font_family);
}

fn onReflowTimeout(_: ?*anyopaque) callconv(.c) c.gboolean {
    reflow_timeout = 0;
    Window.reflowAllBooks();
    return c.G_SOURCE_REMOVE;
}
