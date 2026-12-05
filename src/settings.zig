//! User preferences, shared by all windows and kept in $XDG_CONFIG_HOME/trapezist/settings.ini.
//! Also the Preferences dialog that edits them.

const std = @import("std");
const c = @import("c");
const ui = @import("ui.zig");
const rows = @import("rows.zig");
const decorations = @import("decorations.zig");
const Window = @import("Window.zig");
const Document = @import("Document.zig");

pub const Settings = struct {
    /// Dragging an image out also offers the picture itself, for apps that take image data
    /// but not files. Files and others then save that instead of the file, as a PNG.
    drag_image_data: bool = false,
    /// The window manager draws the window frame; unset, it does except on GNOME
    server_decorations: ?bool = null,
    /// New windows open with the sidebar docked; hiding it in a wide window clears this
    show_sidebar: bool = true,
    /// Text size, in points, that books (EPUB, MOBI, FB2…) are laid out at; MuPDF's own
    /// default for its A5 pages
    ebook_font_size: u8 = 11,
    /// The typeface books are set in, over their own
    ebook_font_family: BookFont = .original,
    /// Books are styled by their own stylesheets: their margins, colors, indents and fonts
    ebook_publisher_styles: bool = true,
    /// Who new annotations are signed with, NUL-terminated; empty for the user's full name
    annot_author: [128]u8 = @splat(0),
};

/// The name new annotations are signed with: the one set, else the user's full name, else
/// their user name
pub fn annotAuthor() [:0]const u8 {
    const set = std.mem.sliceTo(&current.annot_author, 0);
    if (set.len > 0) return current.annot_author[0..set.len :0];
    return defaultAuthor();
}

fn defaultAuthor() [:0]const u8 {
    const real = std.mem.span(c.g_get_real_name());
    // GLib's answer when the system has no full name for the user
    if (real.len > 0 and !std.mem.eql(u8, real, "Unknown")) return real;
    return std.mem.span(c.g_get_user_name());
}

/// Sign the annotations made from now on with `name`, kept unless it is the default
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

/// MuPDF's built-in typefaces, or the book's own
pub const BookFont = enum {
    original,
    serif,
    sans,
    monospace,

    /// The stylesheet that sets the book in this typeface, over its own
    pub fn css(self: BookFont) ?[*:0]const u8 {
        return switch (self) {
            .original => null,
            .serif => "* { font-family: serif !important; }",
            .sans => "* { font-family: sans-serif !important; }",
            .monospace => "* { font-family: monospace !important; }",
        };
    }
};

/// Set the books' text size and typeface, then lay open books out again once the
/// changes stop coming: each takes a moment
pub fn setBookFont(size: u8, family: BookFont) void {
    const s = std.math.clamp(size, ebook_font_sizes.min, ebook_font_sizes.max);
    if (s == current.ebook_font_size and family == current.ebook_font_family) return;
    current.ebook_font_size = s;
    current.ebook_font_family = family;
    save();
    reflowSoon();
}

/// Style books by their own stylesheets or not, laying open ones out again
pub fn setPublisherStyles(on: bool) void {
    if (on == current.ebook_publisher_styles) return;
    current.ebook_publisher_styles = on;
    save();
    reflowSoon();
}

/// Lay open books out again once the changes stop coming: each takes a moment
fn reflowSoon() void {
    if (reflow_timeout != 0) _ = c.g_source_remove(reflow_timeout);
    reflow_timeout = c.g_timeout_add(400, &onReflowTimeout, null);
}

/// The current preferences: defaults until `load`
pub var current: Settings = .{};

const GROUP = "General";

fn filePath(buf: []u8) ?[:0]const u8 {
    return std.fmt.bufPrintSentinel(buf, "{s}/trapezist/settings.ini", .{std.mem.span(c.g_get_user_config_dir())}, 0) catch null;
}

/// Read the preferences file; missing keys, or a missing file, keep the defaults
pub fn load() void {
    defer Document.setAnnotAuthor(annotAuthor());
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = filePath(&buf) orelse return;
    const kf = c.g_key_file_new().?;
    defer c.g_key_file_free(kf);
    if (c.g_key_file_load_from_file(kf, path.ptr, c.G_KEY_FILE_NONE, null) == 0) return;
    var err: ?*c.GError = null;
    const v = c.g_key_file_get_boolean(kf, GROUP, "drag-image-data", &err);
    if (err) |e| c.g_error_free(e) else current.drag_image_data = v != 0;
    err = null;
    const ssd = c.g_key_file_get_boolean(kf, GROUP, "server-decorations", &err);
    if (err) |e| c.g_error_free(e) else current.server_decorations = ssd != 0;
    err = null;
    const sidebar = c.g_key_file_get_boolean(kf, GROUP, "show-sidebar", &err);
    if (err) |e| c.g_error_free(e) else current.show_sidebar = sidebar != 0;
    err = null;
    const size = c.g_key_file_get_integer(kf, GROUP, "ebook-font-size", &err);
    if (err) |e| c.g_error_free(e) else current.ebook_font_size = @intCast(std.math.clamp(size, ebook_font_sizes.min, ebook_font_sizes.max));
    if (c.g_key_file_get_string(kf, GROUP, "ebook-font-family", null)) |name| {
        defer c.g_free(name);
        if (std.meta.stringToEnum(BookFont, std.mem.span(name))) |f| current.ebook_font_family = f;
    }
    err = null;
    const styles = c.g_key_file_get_boolean(kf, GROUP, "ebook-publisher-styles", &err);
    if (err) |e| c.g_error_free(e) else current.ebook_publisher_styles = styles != 0;
    if (c.g_key_file_get_string(kf, GROUP, "annotation-author", null)) |name| {
        defer c.g_free(name);
        const span = std.mem.span(name);
        const len = @min(span.len, current.annot_author.len - 1);
        @memcpy(current.annot_author[0..len], span[0..len]);
    }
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
    if (current.server_decorations) |ssd|
        c.g_key_file_set_boolean(kf, GROUP, "server-decorations", @intFromBool(ssd))
    else
        _ = c.g_key_file_remove_key(kf, GROUP, "server-decorations", null);
    c.g_key_file_set_boolean(kf, GROUP, "show-sidebar", @intFromBool(current.show_sidebar));
    c.g_key_file_set_integer(kf, GROUP, "ebook-font-size", current.ebook_font_size);
    c.g_key_file_set_string(kf, GROUP, "ebook-font-family", @tagName(current.ebook_font_family));
    c.g_key_file_set_boolean(kf, GROUP, "ebook-publisher-styles", @intFromBool(current.ebook_publisher_styles));
    if (current.annot_author[0] != 0)
        c.g_key_file_set_string(kf, GROUP, "annotation-author", @ptrCast(&current.annot_author))
    else
        _ = c.g_key_file_remove_key(kf, GROUP, "annotation-author", null);
    _ = c.g_key_file_save_to_file(kf, path.ptr, null);
}

/// The Preferences dialog, over `parent`; changes apply and are saved at once
pub fn showDialog(parent: *c.GtkWidget) void {
    const page = ui.cast(*c.AdwPreferencesPage, c.adw_preferences_page_new());

    const window = rows.group(page, "Window", null);
    const deco_row = rows.switchRow(window, "Window Manager Decorations", "Let the window manager draw the window frame; on by default outside GNOME", decorations.serverSide());
    ui.connect(deco_row, "notify::active", &onDecorationsChanged, null);

    const books = rows.group(page, "Books", null);
    const size_row = rows.spinRow(books, "Font Size", "Text size, in points, for EPUB, MOBI and FB2 books", ebook_font_sizes.min, ebook_font_sizes.max, @floatFromInt(current.ebook_font_size));
    ui.connect(size_row, "notify::value", &onFontSizeChanged, null);

    const annots = rows.group(page, "Annotations", null);
    const author_row = rows.entryRow(annots, "Author", annotAuthor().ptr);
    // Kept when applied, not at each key
    c.adw_entry_row_set_show_apply_button(author_row, 1);
    ui.connect(author_row, "apply", &onAuthorApplied, null);

    const images = rows.group(page, "Images", null);
    const drag_row = rows.switchRow(images, "Drag Images as Image Data", "For apps that don't take files; file managers then save a PNG", current.drag_image_data);
    ui.connect(drag_row, "notify::active", &onDragImageDataChanged, null);

    // A plain dialog, as the tools' are: a preferences dialog's own pages and search
    // don't pass its width on, so it took the page's height at a width it isn't shown at
    const toolbar = c.adw_toolbar_view_new();
    c.adw_toolbar_view_add_top_bar(ui.cast(*c.AdwToolbarView, toolbar), c.adw_header_bar_new());
    c.adw_toolbar_view_set_content(ui.cast(*c.AdwToolbarView, toolbar), ui.cast(*c.GtkWidget, page));
    const dialog = ui.cast(*c.AdwDialog, c.adw_dialog_new());
    c.adw_dialog_set_title(dialog, "Preferences");
    c.adw_dialog_set_child(dialog, toolbar);
    ui.fitDialog(dialog, page, 560);
    c.adw_dialog_present(dialog, parent);
}

fn onDragImageDataChanged(row: *c.AdwSwitchRow, _: ?*c.GParamSpec, _: ?*anyopaque) callconv(.c) void {
    current.drag_image_data = c.adw_switch_row_get_active(row) != 0;
    save();
}

fn onAuthorApplied(row: *c.AdwEntryRow, _: ?*anyopaque) callconv(.c) void {
    setAnnotAuthor(std.mem.span(c.gtk_editable_get_text(ui.cast(*c.GtkEditable, row))));
    // Emptied, it shows the name it falls back to
    c.gtk_editable_set_text(ui.cast(*c.GtkEditable, row), annotAuthor().ptr);
}

fn onDecorationsChanged(row: *c.AdwSwitchRow, _: ?*c.GParamSpec, _: ?*anyopaque) callconv(.c) void {
    // Back on the default, follow the desktop again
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
