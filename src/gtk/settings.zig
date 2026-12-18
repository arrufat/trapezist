//! User preferences in GSettings, and the Preferences dialog. `current` follows them as
//! any instance changes them

const std = @import("std");
const builtin = @import("builtin");
const c = @import("c");
const ui = @import("ui.zig");
const i18n = @import("i18n.zig");
const tr = i18n.tr;
const rows = @import("rows.zig");
const dialogs = @import("dialogs.zig");
const signatures = @import("signatures.zig");
const decorations = @import("decorations.zig");
const Window = @import("Window.zig");
const Document = @import("core").Document;
const library = @import("core").library;
const collection = @import("collection.zig");
const covers = @import("covers.zig");
const recognize = @import("recognize.zig");
const ocr = @import("core").ocr;

pub const Settings = struct {
    /// Image drags also offer the image data, which apps like Files then save as a PNG
    drag_image_data: bool = false,
    /// Check signatures' revocation online when the file doesn't say
    check_revocation_online: bool = true,
    /// Offer to fill a paper's details from Crossref or arXiv
    lookup_online: bool = true,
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
    /// Tesseract's name for the language Recognize Text reads, NUL-terminated; empty
    /// for the user's
    ocr_language: [32]u8 = @splat(0),
    /// The PKCS#12 file last signed with, NUL-terminated; empty for none
    certificate_path: [std.Io.Dir.max_path_bytes]u8 = @splat(0),
    /// Certificate signatures are timestamped
    timestamp_signatures: bool = true,
    /// Where; empty for `default_timestamp_server`
    timestamp_server: [256]u8 = @splat(0),
    /// The PKCS#11 module smart cards are reached through; empty for the system's
    smart_card_module: [std.Io.Dir.max_path_bytes]u8 = @splat(0),
    /// What a certificate signature last showed
    signature_appearance: SignatureAppearance = .full,
    /// The colour handwritten signatures are put in; null for as drawn
    signature_ink: ?[3]u8 = null,
    /// What a window without a document lists
    start_view: StartView = .recents,
    start_layout: StartLayout = .covers,
    /// Index into `cover_sizes`
    cover_size: u8 = 2,
};

pub const StartView = enum { recents, collection };
pub const StartLayout = enum { covers, list };

/// The start page's cover boxes, in CSS px, smallest first
pub const cover_sizes = [_]struct { w: c_int, h: c_int }{
    .{ .w = 120, .h = 170 },
    .{ .w = 150, .h = 212 },
    .{ .w = 184, .h = 260 },
    .{ .w = 230, .h = 325 },
};

pub fn coverSize() @TypeOf(cover_sizes[0]) {
    return cover_sizes[@min(current.cover_size, cover_sizes.len - 1)];
}

pub fn setCoverSize(level: u8) void {
    const l = @min(level, cover_sizes.len - 1);
    if (l == current.cover_size) return;
    current.cover_size = l;
    write("cover-size", c.g_variant_new_int32(l));
}

/// How documents renamed from their details are named, owned
pub fn renamePattern(allocator: std.mem.Allocator) std.mem.Allocator.Error![:0]u8 {
    const s = gsettings orelse return allocator.dupeSentinel(u8, library.default_name_pattern, 0);
    const value = c.g_settings_get_string(s, "rename-pattern");
    defer c.g_free(value);
    const span = std.mem.span(value);
    return allocator.dupeSentinel(u8, if (std.mem.trim(u8, span, " ").len > 0) span else library.default_name_pattern, 0);
}

pub fn setRenamePattern(pattern: []const u8) void {
    var buf: [512]u8 = undefined;
    const z = std.fmt.bufPrintSentinel(&buf, "{s}", .{pattern}, 0) catch return;
    write("rename-pattern", c.g_variant_new_string(z.ptr));
}

pub fn setStartView(view: StartView) void {
    if (view == current.start_view) return;
    current.start_view = view;
    write("start-view", c.g_variant_new_string(@tagName(view)));
}

pub fn setStartLayout(layout: StartLayout) void {
    if (layout == current.start_layout) return;
    current.start_layout = layout;
    write("start-layout", c.g_variant_new_string(@tagName(layout)));
}

/// The folders the collection lists, owned, each as the user chose it; the Documents
/// folder if none was chosen
pub fn libraryFolders(allocator: std.mem.Allocator) std.mem.Allocator.Error![][:0]u8 {
    var out: std.ArrayList([:0]u8) = .empty;
    errdefer {
        for (out.items) |f| allocator.free(f);
        out.deinit(allocator);
    }
    if (gsettings) |s| {
        const strv = c.g_settings_get_strv(s, "library-folders");
        defer c.g_strfreev(strv);
        var i: usize = 0;
        while (strv[i]) |folder| : (i += 1) {
            const span = std.mem.span(folder);
            if (span.len > 0) try out.append(allocator, try allocator.dupeSentinel(u8, span, 0));
        }
    }
    if (out.items.len == 0) {
        const documents = c.g_get_user_special_dir(c.G_USER_DIRECTORY_DOCUMENTS) orelse c.g_get_home_dir();
        try out.append(allocator, try allocator.dupeSentinel(u8, std.mem.span(documents), 0));
    }
    return out.toOwnedSlice(allocator);
}

pub fn freeFolders(allocator: std.mem.Allocator, folders: []const [:0]u8) void {
    for (folders) |f| allocator.free(f);
    allocator.free(folders);
}

/// Chosen by the user: none goes back to the Documents folder
pub fn setLibraryFolders(folders: []const []const u8) void {
    var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena.deinit();
    const strv = arena.allocator().alloc(?[*:0]const u8, folders.len + 1) catch return;
    for (folders, 0..) |f, i| strv[i] = (arena.allocator().dupeSentinel(u8, f, 0) catch return).ptr;
    strv[folders.len] = null;
    write("library-folders", c.g_variant_new_strv(@ptrCast(strv.ptr), @intCast(folders.len)));
}

pub fn setSignatureInk(ink: ?[3]u8) void {
    if (std.meta.eql(ink, current.signature_ink)) return;
    current.signature_ink = ink;
    var buf: [8]u8 = undefined;
    const text: [:0]const u8 = if (ink) |i| std.fmt.bufPrintSentinel(&buf, "#{x:0>2}{x:0>2}{x:0>2}", .{ i[0], i[1], i[2] }, 0) catch return else "";
    write("signature-ink", c.g_variant_new_string(text.ptr));
}

/// "#rrggbb", or null
fn parseInk(text: []const u8) ?[3]u8 {
    if (text.len != 7 or text[0] != '#') return null;
    var ink: [3]u8 = undefined;
    for (&ink, 0..) |*v, i| v.* = std.fmt.parseInt(u8, text[1 + i * 2 ..][0..2], 16) catch return null;
    return ink;
}

test parseInk {
    try std.testing.expectEqual([3]u8{ 0x1a, 0x3c, 0x8c }, parseInk("#1a3c8c").?);
    try std.testing.expectEqual(null, parseInk(""));
    try std.testing.expectEqual(null, parseInk("#12345g"));
}

/// What a certificate signature shows on the page
pub const SignatureAppearance = enum {
    /// The handwritten signature, and beside it who signed, when and why
    full,
    handwritten,
    details,
    /// Nothing: listed with the document's signatures only
    invisible,
};

pub fn setSignatureAppearance(a: SignatureAppearance) void {
    if (a == current.signature_appearance) return;
    current.signature_appearance = a;
    write("signature-appearance", c.g_variant_new_string(@tagName(a)));
}

pub fn ocrLanguage() [:0]const u8 {
    return std.mem.sliceTo(current.ocr_language[0 .. current.ocr_language.len - 1 :0], 0);
}

pub fn setOcrLanguage(code: []const u8) void {
    writeFixed("ocr-language", &current.ocr_language, code);
}

/// The PKCS#12 file last signed with, if any
pub fn certificatePath() ?[:0]const u8 {
    return nonEmpty(&current.certificate_path);
}

pub fn setCertificatePath(path: []const u8) void {
    writeFixed("certificate-path", &current.certificate_path, path);
}

/// Keep string `value` in `buf`, zero-padded, unless it doesn't fit, and save it as `key`
fn writeFixed(key: [:0]const u8, buf: []u8, value: []const u8) void {
    if (value.len >= buf.len) return;
    if (std.mem.eql(u8, value, std.mem.sliceTo(buf, 0))) return;
    @memset(buf, 0);
    @memcpy(buf[0..value.len], value);
    write(key, c.g_variant_new_string(@ptrCast(buf.ptr)));
}

pub const default_timestamp_server = "http://timestamp.digicert.com";

/// The server certificate signatures are timestamped by; null for none
pub fn timestampServer() ?[:0]const u8 {
    if (!current.timestamp_signatures) return null;
    return timestampServerChosen();
}

/// Even while timestamps are off
fn timestampServerChosen() [:0]const u8 {
    return nonEmpty(&current.timestamp_server) orelse default_timestamp_server;
}

/// The PKCS#11 module smart cards are reached through; null for the system's
pub fn smartCardModule() ?[:0]const u8 {
    return nonEmpty(&current.smart_card_module);
}

/// The string in zero-padded `buf`, null if empty
fn nonEmpty(buf: []const u8) ?[:0]const u8 {
    const len = std.mem.findScalar(u8, buf, 0) orelse return null;
    return if (len > 0) buf[0..len :0] else null;
}

/// String setting `key` into `buf`, zero-padded; empty if it doesn't fit
fn readFixed(s: *c.GSettings, key: [:0]const u8, buf: []u8) void {
    const value = c.g_settings_get_string(s, key.ptr);
    defer c.g_free(value);
    const span = std.mem.span(value);
    @memset(buf, 0);
    if (span.len < buf.len) @memcpy(buf[0..span.len], span);
}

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
    var buf: [128]u8 = @splat(0);
    if (!std.mem.eql(u8, trimmed, defaultAuthor())) {
        const len = @min(trimmed.len, buf.len - 1);
        @memcpy(buf[0..len], trimmed[0..len]);
    }
    current.annot_author = buf;
    write("annotation-author", c.g_variant_new_string(@ptrCast(&buf)));
}

pub const ebook_font_sizes = .{ .min = 6, .max = 48 };

pub const BookFont = @import("core").Document.BookFont;

pub fn setBookFont(size: u8, family: BookFont) void {
    const s = std.math.clamp(size, ebook_font_sizes.min, ebook_font_sizes.max);
    if (s != current.ebook_font_size) {
        current.ebook_font_size = s;
        write("ebook-font-size", c.g_variant_new_int32(s));
    }
    if (family != current.ebook_font_family) {
        current.ebook_font_family = family;
        write("ebook-font-family", c.g_variant_new_string(@tagName(family)));
    }
}

pub fn setPublisherStyles(on: bool) void {
    writeBool("ebook-publisher-styles", &current.ebook_publisher_styles, on);
}

/// For new windows
pub fn setShowSidebar(on: bool) void {
    writeBool("show-sidebar", &current.show_sidebar, on);
}

/// Keep `on` in `field` and save it as `key`, if it changed
fn writeBool(key: [:0]const u8, field: *bool, on: bool) void {
    if (on == field.*) return;
    field.* = on;
    write(key, c.g_variant_new_boolean(@intFromBool(on)));
}

/// A switch row's handler keeping its state in `current`'s `field`, saved as `key`
fn switchSaves(comptime field: []const u8, comptime key: [:0]const u8) *const fn (*c.AdwSwitchRow, ?*c.GParamSpec, ?*anyopaque) callconv(.c) void {
    return &struct {
        fn changed(row: *c.AdwSwitchRow, _: ?*c.GParamSpec, _: ?*anyopaque) callconv(.c) void {
            writeBool(key, &@field(current, field), c.adw_switch_row_get_active(row) != 0);
        }
    }.changed;
}

/// For new windows: the size before maximizing, if any
pub fn setWindowState(width: c_int, height: c_int, maximized: bool) void {
    if (width > 0 and height > 0) {
        if (width != current.window_width) write("window-width", c.g_variant_new_int32(width));
        if (height != current.window_height) write("window-height", c.g_variant_new_int32(height));
        current.window_width = width;
        current.window_height = height;
    }
    if (maximized != current.window_maximized) write("window-maximized", c.g_variant_new_boolean(@intFromBool(maximized)));
    current.window_maximized = maximized;
}

/// Reflow open books once changes settle, as each reflow is slow
fn reflowSoon() void {
    if (reflow_timeout != 0) _ = c.g_source_remove(reflow_timeout);
    reflow_timeout = c.g_timeout_add(400, &onReflowTimeout, null);
}

/// As stored, also as other instances change them; defaults until `load`
pub var current: Settings = .{};

/// Null without the schema, as in a build run from elsewhere: then the defaults hold,
/// and changes last until the app quits
var gsettings: ?*c.GSettings = null;
var app_io: std.Io = undefined;

const schema_id = "io.arrufat.trapezist";

/// Before any window
pub fn load(io: std.Io) void {
    app_io = io;
    defer Document.setAnnotAuthor(annotAuthor());
    const s = open(io) orelse return;
    gsettings = s;
    inline for (keys) |key| read(s, key);
    ui.connect(s, "changed", &onChanged, null);
}

/// The schema compiled next to the app first, in ../share/trapezist from the executable
/// as installed and bundled, then the system's
fn open(io: std.Io) ?*c.GSettings {
    const system = c.g_settings_schema_source_get_default();
    var dir_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var path_buf: [std.Io.Dir.max_path_bytes + 32]u8 = undefined;
    const own: ?*c.GSettingsSchemaSource = blk: {
        const len = std.process.executableDirPath(io, &dir_buf) catch break :blk null;
        const dir = std.fmt.bufPrintSentinel(&path_buf, "{s}/../share/trapezist", .{dir_buf[0..len]}, 0) catch break :blk null;
        break :blk c.g_settings_schema_source_new_from_directory(dir.ptr, system, 0, null);
    };
    defer if (own) |o| c.g_settings_schema_source_unref(o);
    const schema = c.g_settings_schema_source_lookup(own orelse system orelse return missing(), schema_id, 1) orelse return missing();
    defer c.g_settings_schema_unref(schema);

    // The registry keeps what uninstalling leaves behind, so a file as elsewhere
    const backend: ?*c.GSettingsBackend = if (builtin.os.tag == .windows) blk: {
        const dir = std.fmt.bufPrintSentinel(&path_buf, "{s}/trapezist", .{std.mem.span(c.g_get_user_config_dir())}, 0) catch return null;
        _ = ui.makeDir(io, dir);
        const file = std.fmt.bufPrintSentinel(&dir_buf, "{s}/settings.ini", .{dir}, 0) catch return null;
        break :blk c.g_keyfile_settings_backend_new(file.ptr, "/io/arrufat/trapezist/", "General");
    } else null;
    defer if (backend) |b| c.g_object_unref(b);
    return c.g_settings_new_full(schema, backend, null);
}

fn missing() ?*c.GSettings {
    std.log.warn("No settings schema {s}: preferences won't be kept", .{schema_id});
    return null;
}

const keys = [_][:0]const u8{
    "drag-image-data",
    "check-revocation-online",
    "lookup-online",
    "server-decorations",
    "show-sidebar",
    "window-width",
    "window-height",
    "window-maximized",
    "ebook-font-size",
    "ebook-font-family",
    "ebook-publisher-styles",
    "annotation-author",
    "ocr-language",
    "certificate-path",
    "timestamp-signatures",
    "timestamp-server",
    "smart-card-module",
    "signature-appearance",
    "signature-ink",
    "library-folders",
    "start-view",
    "start-layout",
    "cover-size",
};

fn read(s: *c.GSettings, key: [:0]const u8) void {
    const k = std.mem.span(key.ptr);
    const eql = std.mem.eql;
    if (eql(u8, k, "drag-image-data")) {
        current.drag_image_data = c.g_settings_get_boolean(s, key.ptr) != 0;
    } else if (eql(u8, k, "check-revocation-online")) {
        current.check_revocation_online = c.g_settings_get_boolean(s, key.ptr) != 0;
    } else if (eql(u8, k, "lookup-online")) {
        current.lookup_online = c.g_settings_get_boolean(s, key.ptr) != 0;
    } else if (eql(u8, k, "server-decorations")) {
        // Unset follows the desktop
        const set = c.g_settings_get_user_value(s, key.ptr);
        defer if (set) |v| c.g_variant_unref(v);
        current.server_decorations = if (set) |v| c.g_variant_get_boolean(v) != 0 else null;
    } else if (eql(u8, k, "show-sidebar")) {
        current.show_sidebar = c.g_settings_get_boolean(s, key.ptr) != 0;
    } else if (eql(u8, k, "window-width")) {
        current.window_width = c.g_settings_get_int(s, key.ptr);
    } else if (eql(u8, k, "window-height")) {
        current.window_height = c.g_settings_get_int(s, key.ptr);
    } else if (eql(u8, k, "window-maximized")) {
        current.window_maximized = c.g_settings_get_boolean(s, key.ptr) != 0;
    } else if (eql(u8, k, "ebook-font-size")) {
        current.ebook_font_size = @intCast(std.math.clamp(c.g_settings_get_int(s, key.ptr), ebook_font_sizes.min, ebook_font_sizes.max));
    } else if (eql(u8, k, "ebook-font-family")) {
        const name = c.g_settings_get_string(s, key.ptr);
        defer c.g_free(name);
        current.ebook_font_family = std.meta.stringToEnum(BookFont, std.mem.span(name)) orelse .original;
    } else if (eql(u8, k, "ebook-publisher-styles")) {
        current.ebook_publisher_styles = c.g_settings_get_boolean(s, key.ptr) != 0;
    } else if (eql(u8, k, "annotation-author")) {
        const name = c.g_settings_get_string(s, key.ptr);
        defer c.g_free(name);
        const span = std.mem.span(name);
        current.annot_author = @splat(0);
        const len = @min(span.len, current.annot_author.len - 1);
        @memcpy(current.annot_author[0..len], span[0..len]);
    } else if (eql(u8, k, "ocr-language")) {
        readFixed(s, key, &current.ocr_language);
    } else if (eql(u8, k, "certificate-path")) {
        readFixed(s, key, &current.certificate_path);
    } else if (eql(u8, k, "timestamp-signatures")) {
        current.timestamp_signatures = c.g_settings_get_boolean(s, key.ptr) != 0;
    } else if (eql(u8, k, "timestamp-server")) {
        readFixed(s, key, &current.timestamp_server);
    } else if (eql(u8, k, "smart-card-module")) {
        readFixed(s, key, &current.smart_card_module);
    } else if (eql(u8, k, "signature-appearance")) {
        const name = c.g_settings_get_string(s, key.ptr);
        defer c.g_free(name);
        current.signature_appearance = std.meta.stringToEnum(SignatureAppearance, std.mem.span(name)) orelse .full;
    } else if (eql(u8, k, "signature-ink")) {
        const text = c.g_settings_get_string(s, key.ptr);
        defer c.g_free(text);
        current.signature_ink = parseInk(std.mem.span(text));
    } else if (eql(u8, k, "start-view")) {
        const name = c.g_settings_get_string(s, key.ptr);
        defer c.g_free(name);
        current.start_view = std.meta.stringToEnum(StartView, std.mem.span(name)) orelse .recents;
    } else if (eql(u8, k, "start-layout")) {
        const name = c.g_settings_get_string(s, key.ptr);
        defer c.g_free(name);
        current.start_layout = std.meta.stringToEnum(StartLayout, std.mem.span(name)) orelse .covers;
    } else if (eql(u8, k, "cover-size")) {
        current.cover_size = @intCast(std.math.clamp(c.g_settings_get_int(s, key.ptr), 0, cover_sizes.len - 1));
    }
}

/// From this instance or another: what follows a change happens here for both
fn onChanged(s: *c.GSettings, key: [*:0]const u8, _: ?*anyopaque) callconv(.c) void {
    read(s, std.mem.span(key));
    react(std.mem.span(key));
}

fn react(key: []const u8) void {
    if (std.mem.startsWith(u8, key, "ebook-")) {
        reflowSoon();
    } else if (std.mem.eql(u8, key, "server-decorations")) {
        decorations.applyAll();
    } else if (std.mem.eql(u8, key, "annotation-author")) {
        Document.setAnnotAuthor(annotAuthor());
    } else if (std.mem.eql(u8, key, "library-folders")) {
        collection.rescan();
    }
}

/// Without settings, this instance still follows its own changes
fn write(key: [:0]const u8, value: ?*c.GVariant) void {
    const s = gsettings orelse {
        if (value) |v| c.g_variant_unref(c.g_variant_ref_sink(v));
        return react(key);
    };
    _ = c.g_settings_set_value(s, key.ptr, value);
}

fn newPage(title: [*:0]const u8, icon: [*:0]const u8) *c.AdwPreferencesPage {
    const page = ui.cast(*c.AdwPreferencesPage, c.adw_preferences_page_new());
    c.adw_preferences_page_set_title(page, title);
    c.adw_preferences_page_set_icon_name(page, icon);
    return page;
}

/// Changes apply and save at once
pub fn showDialog(parent: *c.GtkWidget) void {
    const dialog = ui.cast(*c.AdwPreferencesDialog, c.adw_preferences_dialog_new());
    c.adw_dialog_set_title(ui.cast(*c.AdwDialog, dialog), tr("Preferences"));
    c.adw_preferences_dialog_set_search_enabled(dialog, 1);

    // General
    const general_page = newPage(tr("General"), "preferences-system-symbolic");
    // GNOME apps draw their own title bar; on GNOME the choice shows only once changed,
    // so it can be changed back
    if (!decorations.onGnome() or current.server_decorations != null) {
        const window = rows.group(general_page, tr("Window"), null);
        const deco_row = rows.switchRow(window, tr("System Title Bar"), tr("Let the system draw the window frame"), decorations.serverSide());
        ui.connect(deco_row, "notify::active", &onDecorationsChanged, null);
    }

    const books = rows.group(general_page, tr("Books"), null);
    const size_row = rows.spinRow(books, tr("Font Size"), tr("For EPUB, MOBI and FB2 books"), ebook_font_sizes.min, ebook_font_sizes.max, @floatFromInt(current.ebook_font_size));
    rows.setUnit(size_row, "pt");
    ui.connect(size_row, "notify::value", &onFontSizeChanged, null);

    const annots = rows.group(general_page, tr("Annotations"), null);
    const author_row = rows.entryRow(annots, tr("Author"), annotAuthor().ptr);
    // Saved on apply, not at each key
    c.adw_entry_row_set_show_apply_button(author_row, 1);
    ui.connect(author_row, "apply", &onAuthorApplied, null);

    const images = rows.group(general_page, tr("Images"), null);
    const drag_row = rows.switchRow(images, tr("Drag Image Data"), tr("For apps that don't accept files"), current.drag_image_data);
    ui.connect(drag_row, "notify::active", switchSaves("drag_image_data", "drag-image-data"), null);
    c.adw_preferences_dialog_add(dialog, general_page);

    // Collection
    const collection_page = newPage(tr("Collection"), "folder-documents-symbolic");
    const folders_group = rows.group(collection_page, tr("Folders"), tr("The documents in these folders and in their folders are listed in the collection"));
    const add_folder = ui.iconButton("list-add-symbolic", tr("Add Folder…"), &.{"flat"});
    c.adw_preferences_group_set_header_suffix(folders_group, add_folder);
    ui.connect(add_folder, "clicked", &onAddFolder, null);
    library_group = folders_group;
    // Forgotten as the dialog goes
    ui.connect(folders_group, "destroy", &onLibraryGroupGone, null);
    showFolders();

    const details_group = rows.group(collection_page, tr("Details"), null);
    const lookup_row = rows.switchRow(details_group, tr("Look Up Details Online"), tr("Offer to fill a paper's details from Crossref or arXiv, sending only its DOI or arXiv identifier"), current.lookup_online);
    ui.connect(lookup_row, "notify::active", switchSaves("lookup_online", "lookup-online"), null);
    c.adw_preferences_dialog_add(dialog, collection_page);

    // Signatures
    const sigs_page = newPage(tr("Signatures"), "signature-symbolic");
    const sigs = rows.group(sigs_page, tr("Signatures"), null);
    const manage_row = rows.navigationRow(sigs, tr("Handwritten Signatures"), tr("Draw, import and put them in order"));
    ui.connect(manage_row, "activated", &onManageSignatures, null);

    const certs = rows.group(sigs_page, tr("Certificate Signatures"), tr("Signing asks the certificate's issuer whether it was revoked, and a timestamp server when the signature was made, so it can be checked after the certificate expires. The server gets only a fingerprint of the signature. Leave the server empty for the default. The smart card module is the library that reaches the cards, such as OpenSC's or a token maker's."));
    const stamp_row = rows.switchRow(certs, tr("Timestamp Signatures"), tr("Proves when each signature was made"), current.timestamp_signatures);
    const tsa_row = rows.entryRow(certs, tr("Timestamp Server"), timestampServerChosen());
    c.adw_entry_row_set_show_apply_button(tsa_row, 1);
    _ = c.g_object_bind_property(stamp_row, "active", tsa_row, "sensitive", c.G_BINDING_SYNC_CREATE);
    ui.connect(tsa_row, "apply", &onTimestampServerApplied, null);
    ui.connect(stamp_row, "notify::active", switchSaves("timestamp_signatures", "timestamp-signatures"), null);
    const module = rows.fileRow(certs, tr("Smart Card Module"), tr("Use the System's"));
    showModule(module.row);
    ui.connect(module.choose, "clicked", &onChooseModule, module.row);
    ui.connect(module.clear, "clicked", &onClearModule, module.row);
    const revocation_row = rows.switchRow(certs, tr("Check Signatures Online"), tr("Asks the issuer whether the certificate was revoked, when the signature doesn't say, and fetches the EU's trusted authorities for its country"), current.check_revocation_online);
    ui.connect(revocation_row, "notify::active", switchSaves("check_revocation_online", "check-revocation-online"), null);
    c.adw_preferences_dialog_add(dialog, sigs_page);

    // Cache
    const cache_page = newPage(tr("Cache"), "drive-harddisk-symbolic");
    const cache = rows.group(cache_page, tr("Cache"), tr("Cached files are recreated as needed. Password-protected documents are never cached."));
    addCacheRow(cache, tr("Thumbnails"), coversFolder, &onClearCovers);
    addCacheRow(cache, tr("Temporary Images"), imagesFolder, &onClearImages);

    const langs_group = rows.group(cache_page, tr("Downloaded Languages"), tr("Text recognition language models downloaded on demand. System-installed languages are not listed here."));
    const clear_all = c.gtk_button_new_with_label(tr("Clear All"));
    c.gtk_widget_add_css_class(clear_all, "flat");
    c.gtk_widget_add_css_class(clear_all, "destructive-action");
    c.adw_preferences_group_set_header_suffix(langs_group, clear_all);
    ui.connect(clear_all, "clicked", &onClearAllLanguages, null);
    downloaded_langs_group = langs_group;
    clear_all_langs_btn = clear_all;
    ui.connect(langs_group, "destroy", &onLangsGroupGone, null);
    showDownloadedLanguages();
    c.adw_preferences_dialog_add(dialog, cache_page);

    c.adw_dialog_present(ui.cast(*c.AdwDialog, dialog), parent);
}

fn coversFolder(buf: []u8) ?[:0]const u8 {
    return covers.folder(buf);
}

fn imagesFolder(buf: []u8) ?[:0]const u8 {
    return std.fmt.bufPrintSentinel(buf, "{s}/trapezist/images", .{std.mem.span(c.g_get_user_cache_dir())}, 0) catch null;
}

fn folderSize(io: std.Io, path: []const u8) u64 {
    var dir = std.Io.Dir.openDirAbsolute(io, path, .{ .iterate = true }) catch return 0;
    defer dir.close(io);
    var total: u64 = 0;
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (entry.kind != .file) continue;
        const stat = dir.statFile(io, entry.name, .{}) catch continue;
        total +%= stat.size;
    }
    return total;
}

fn clearFolder(io: std.Io, path: []const u8) void {
    var dir = std.Io.Dir.openDirAbsolute(io, path, .{ .iterate = true }) catch return;
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (entry.kind != .file) continue;
        dir.deleteFile(io, entry.name) catch {};
    }
}

fn updateCacheRow(row: *c.AdwActionRow, btn: *c.GtkWidget, path_fn: *const fn ([]u8) ?[:0]const u8) void {
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const size = if (path_fn(&buf)) |p| folderSize(app_io, p) else 0;
    const text = c.g_format_size(size);
    defer c.g_free(text);
    c.adw_action_row_set_subtitle(row, if (size > 0) text else tr("Empty"));
    c.gtk_widget_set_sensitive(btn, @intFromBool(size > 0));
}

fn addCacheRow(
    group: *c.AdwPreferencesGroup,
    title: [*:0]const u8,
    path_fn: *const fn ([]u8) ?[:0]const u8,
    on_click: *const fn (*c.GtkButton, ?*anyopaque) callconv(.c) void,
) void {
    const row = ui.cast(*c.AdwActionRow, c.adw_action_row_new());
    c.adw_preferences_row_set_title(ui.cast(*c.AdwPreferencesRow, row), title);
    const btn = c.gtk_button_new_with_label(tr("Clear"));
    c.gtk_widget_set_valign(btn, c.GTK_ALIGN_CENTER);
    c.gtk_widget_add_css_class(btn, "destructive-action");
    c.adw_action_row_add_suffix(row, btn);
    c.g_object_set_data(ui.cast(*c.GObject, btn), "tpz-row", row);
    updateCacheRow(row, btn, path_fn);
    ui.connect(btn, "clicked", on_click, null);
    c.adw_preferences_group_add(group, ui.cast(*c.GtkWidget, row));
}

fn onClearCovers(btn: *c.GtkButton, _: ?*anyopaque) callconv(.c) void {
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    if (coversFolder(&buf)) |dir| {
        clearFolder(app_io, dir);
        Window.refreshRecents();
    }
    const row = ui.cast(*c.AdwActionRow, c.g_object_get_data(ui.cast(*c.GObject, btn), "tpz-row") orelse return);
    updateCacheRow(row, ui.cast(*c.GtkWidget, btn), coversFolder);
}

fn onClearImages(btn: *c.GtkButton, _: ?*anyopaque) callconv(.c) void {
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    if (imagesFolder(&buf)) |dir| clearFolder(app_io, dir);
    const row = ui.cast(*c.AdwActionRow, c.g_object_get_data(ui.cast(*c.GObject, btn), "tpz-row") orelse return);
    updateCacheRow(row, ui.cast(*c.GtkWidget, btn), imagesFolder);
}

var downloaded_langs_group: ?*c.AdwPreferencesGroup = null;
var clear_all_langs_btn: ?*c.GtkWidget = null;
var lang_rows: std.ArrayList(*c.GtkWidget) = .empty;

fn showDownloadedLanguages() void {
    const group = downloaded_langs_group orelse return;
    const a = std.heap.c_allocator;
    for (lang_rows.items) |row| c.adw_preferences_group_remove(group, row);
    lang_rows.clearRetainingCapacity();

    const dir = recognize.cacheDir() orelse {
        if (clear_all_langs_btn) |btn| c.gtk_widget_set_visible(btn, 0);
        return;
    };
    const langs = ocr.languages(a, app_io, dir) catch &.{};
    defer {
        for (langs) |l| a.free(l);
        if (langs.len > 0) a.free(langs);
    }

    if (clear_all_langs_btn) |btn| c.gtk_widget_set_visible(btn, @intFromBool(langs.len > 1));

    if (langs.len == 0) {
        const row = ui.cast(*c.AdwActionRow, c.adw_action_row_new());
        c.adw_preferences_row_set_title(ui.cast(*c.AdwPreferencesRow, row), tr("No languages downloaded"));
        c.gtk_widget_add_css_class(ui.cast(*c.GtkWidget, row), "dim-label");
        const widget = ui.cast(*c.GtkWidget, row);
        c.adw_preferences_group_add(group, widget);
        lang_rows.append(a, widget) catch {};
        return;
    }

    for (langs) |code| {
        const row = ui.cast(*c.AdwActionRow, c.adw_action_row_new());
        c.adw_preferences_row_set_title(ui.cast(*c.AdwPreferencesRow, row), recognize.nameOf(code));
        var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const size: u64 = blk: {
            const p = std.fmt.bufPrint(&path_buf, "{s}/{s}.traineddata", .{ dir, code }) catch break :blk 0;
            const stat = std.Io.Dir.cwd().statFile(app_io, p, .{}) catch break :blk 0;
            break :blk stat.size;
        };
        const size_text = c.g_format_size(size);
        defer c.g_free(size_text);
        c.adw_action_row_set_subtitle(row, size_text);

        const update_btn = ui.iconButton("view-refresh-symbolic", tr("Update Language"), &.{"flat"});
        c.gtk_widget_set_valign(update_btn, c.GTK_ALIGN_CENTER);
        c.adw_action_row_add_suffix(row, update_btn);
        const upd_dup = c.g_strdup(code.ptr);
        c.g_object_set_data_full(ui.cast(*c.GObject, update_btn), "tpz-lang", upd_dup, &c.g_free);
        c.g_object_set_data(ui.cast(*c.GObject, update_btn), "tpz-row", row);
        ui.connect(update_btn, "clicked", &onUpdateLanguage, null);

        const remove = ui.iconButton("user-trash-symbolic", tr("Remove Language"), &.{"flat"});
        c.gtk_widget_set_valign(remove, c.GTK_ALIGN_CENTER);
        c.adw_action_row_add_suffix(row, remove);
        const dup = c.g_strdup(code.ptr);
        c.g_object_set_data_full(ui.cast(*c.GObject, remove), "tpz-lang", dup, &c.g_free);
        ui.connect(remove, "clicked", &onRemoveLanguage, null);

        const widget = ui.cast(*c.GtkWidget, row);
        c.adw_preferences_group_add(group, widget);
        lang_rows.append(a, widget) catch {};
    }
}

fn onLangsGroupGone(_: *c.GtkWidget, _: ?*anyopaque) callconv(.c) void {
    downloaded_langs_group = null;
    clear_all_langs_btn = null;
    lang_rows.clearAndFree(std.heap.c_allocator);
}

const LangUpdate = struct {
    done: std.atomic.Value(bool) = .init(false),
    failed: std.atomic.Value(bool) = .init(false),
    orphaned: std.atomic.Value(bool) = .init(false),
    progress: ocr.Progress = .{},
    code: [:0]u8,
    dir: [:0]u8,

    fn run(self: *LangUpdate) void {
        ocr.downloadLanguageWithProgress(std.heap.c_allocator, app_io, self.code, self.dir, &self.progress) catch |err| {
            std.log.warn("Couldn't update OCR language {s}: {s}", .{ self.code, @errorName(err) });
            self.failed.store(true, .release);
        };
        if (self.orphaned.swap(true, .acq_rel)) {
            std.heap.c_allocator.free(self.code);
            std.heap.c_allocator.free(self.dir);
            std.heap.c_allocator.destroy(self);
            return;
        }
        self.done.store(true, .release);
    }
};

const LangUpdatePoll = struct {
    job: *LangUpdate,
    row: *c.AdwActionRow,
    btn: *c.GtkWidget,
    poll_id: c.guint = 0,
};

fn onLangUpdatePoll(data: ?*anyopaque) callconv(.c) c.gboolean {
    const a = std.heap.c_allocator;
    const poll = ui.cast(*LangUpdatePoll, data.?);
    if (!poll.job.done.load(.acquire)) {
        if (downloaded_langs_group != null) {
            const received = poll.job.progress.received.load(.acquire);
            const total = poll.job.progress.total.load(.acquire);
            if (total > 0) {
                const rec_s = c.g_format_size(received);
                defer c.g_free(rec_s);
                const tot_s = c.g_format_size(total);
                defer c.g_free(tot_s);
                const msg = c.g_strdup_printf(tr("Updating… %s / %s"), rec_s, tot_s);
                defer c.g_free(msg);
                c.adw_action_row_set_subtitle(poll.row, msg);
            }
        }
        return 1;
    }

    const failed = poll.job.failed.load(.acquire);
    const code = poll.job.code;
    const dir = poll.job.dir;
    defer {
        a.free(code);
        a.free(dir);
        a.destroy(poll.job);
        c.g_object_unref(poll.row);
        c.g_object_unref(poll.btn);
        a.destroy(poll);
    }

    if (downloaded_langs_group == null) return 0;
    c.gtk_widget_set_sensitive(poll.btn, 1);
    if (failed) {
        c.adw_action_row_set_subtitle(poll.row, tr("Update failed"));
    } else {
        var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const size: u64 = blk: {
            const p = std.fmt.bufPrint(&path_buf, "{s}/{s}.traineddata", .{ dir, code }) catch break :blk 0;
            const stat = std.Io.Dir.cwd().statFile(app_io, p, .{}) catch break :blk 0;
            break :blk stat.size;
        };
        const size_text = c.g_format_size(size);
        defer c.g_free(size_text);
        c.adw_action_row_set_subtitle(poll.row, size_text);
    }
    return 0;
}

fn onUpdateLanguage(btn: *c.GtkButton, _: ?*anyopaque) callconv(.c) void {
    const a = std.heap.c_allocator;
    const dir = recognize.cacheDir() orelse return;
    const btn_obj = ui.cast(*c.GObject, btn);
    const raw = c.g_object_get_data(btn_obj, "tpz-lang") orelse return;
    const row_ptr = c.g_object_get_data(btn_obj, "tpz-row") orelse return;
    const code = std.mem.span(@as([*:0]const u8, @ptrCast(raw)));
    const row = ui.cast(*c.AdwActionRow, row_ptr);
    const btn_w = ui.cast(*c.GtkWidget, btn);

    const code_dup = a.dupeSentinel(u8, code, 0) catch return;
    const dir_dup = a.dupeSentinel(u8, dir, 0) catch {
        a.free(code_dup);
        return;
    };
    const job = a.create(LangUpdate) catch {
        a.free(code_dup);
        a.free(dir_dup);
        return;
    };
    job.* = .{ .code = code_dup, .dir = dir_dup };
    const poll = a.create(LangUpdatePoll) catch {
        a.free(code_dup);
        a.free(dir_dup);
        a.destroy(job);
        return;
    };
    _ = c.g_object_ref(row);
    _ = c.g_object_ref(btn_w);
    poll.* = .{ .job = job, .row = row, .btn = btn_w };

    const thread = std.Thread.spawn(.{}, LangUpdate.run, .{job}) catch {
        c.g_object_unref(row);
        c.g_object_unref(btn_w);
        a.free(code_dup);
        a.free(dir_dup);
        a.destroy(job);
        a.destroy(poll);
        return;
    };
    thread.detach();

    c.gtk_widget_set_sensitive(btn_w, 0);
    c.adw_action_row_set_subtitle(row, tr("Updating…"));
    poll.poll_id = c.g_timeout_add(100, &onLangUpdatePoll, poll);
}

fn onRemoveLanguage(btn: *c.GtkButton, _: ?*anyopaque) callconv(.c) void {
    const dir = recognize.cacheDir() orelse return;
    const raw = c.g_object_get_data(ui.cast(*c.GObject, btn), "tpz-lang") orelse return;
    const code = std.mem.span(@as([*:0]const u8, @ptrCast(raw)));
    ocr.deleteLanguage(app_io, dir, code);
    showDownloadedLanguages();
}

fn onClearAllLanguages(_: *c.GtkButton, _: ?*anyopaque) callconv(.c) void {
    const dir = recognize.cacheDir() orelse return;
    clearFolder(app_io, dir);
    showDownloadedLanguages();
}

/// The Preferences' collection group, while it shows, and its folder rows
var library_group: ?*c.AdwPreferencesGroup = null;
var folder_rows: std.ArrayList(*c.GtkWidget) = .empty;

/// A row per library folder, as they are now
fn showFolders() void {
    const group = library_group orelse return;
    const a = std.heap.c_allocator;
    for (folder_rows.items) |row| c.adw_preferences_group_remove(group, row);
    folder_rows.clearRetainingCapacity();
    const folders = libraryFolders(a) catch return;
    defer freeFolders(a, folders);
    for (folders) |folder| {
        const row = ui.cast(*c.AdwActionRow, c.adw_action_row_new());
        c.adw_preferences_row_set_use_markup(ui.cast(*c.AdwPreferencesRow, row), 0);
        const name = std.Io.Dir.path.basename(folder);
        var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const title = std.fmt.bufPrintSentinel(&buf, "{s}", .{if (name.len > 0) name else folder}, 0) catch continue;
        c.adw_preferences_row_set_title(ui.cast(*c.AdwPreferencesRow, row), title.ptr);
        c.adw_action_row_set_subtitle(row, folder.ptr);
        c.adw_action_row_add_prefix(row, c.gtk_image_new_from_icon_name("folder-symbolic"));
        // The last one stays: without any, the Documents folder is listed
        if (folders.len > 1) {
            const remove = ui.iconButton("user-trash-symbolic", tr("Remove Folder"), &.{"flat"});
            c.gtk_widget_set_valign(remove, c.GTK_ALIGN_CENTER);
            c.adw_action_row_add_suffix(row, remove);
            // Freed with the button
            const path = c.g_strdup(folder.ptr);
            c.g_object_set_data_full(ui.cast(*c.GObject, remove), "tpz-folder", path, &c.g_free);
            ui.connect(remove, "clicked", &onRemoveFolder, null);
        }
        const widget = ui.cast(*c.GtkWidget, row);
        c.adw_preferences_group_add(group, widget);
        folder_rows.append(a, widget) catch {};
    }
}

fn onLibraryGroupGone(_: *c.GtkWidget, _: ?*anyopaque) callconv(.c) void {
    library_group = null;
    folder_rows.clearAndFree(std.heap.c_allocator);
}

fn onAddFolder(button: *c.GtkButton, _: ?*anyopaque) callconv(.c) void {
    const parent = ui.cast(*c.GtkWindow, c.gtk_widget_get_root(ui.cast(*c.GtkWidget, button)));
    // The button only stands for a target, never used
    dialogs.showFolderDialog(parent, tr("Add a Folder of Documents"), c.GtkButton, button, onFolderAdded);
}

fn onFolderAdded(_: *c.GtkButton, added: [:0]const u8) void {
    const a = std.heap.c_allocator;
    const folders = libraryFolders(a) catch return;
    defer freeFolders(a, folders);
    var list: std.ArrayList([]const u8) = .empty;
    defer list.deinit(a);
    for (folders) |f| {
        if (std.mem.eql(u8, f, added)) return;
        list.append(a, f) catch return;
    }
    list.append(a, added) catch return;
    setLibraryFolders(list.items);
    showFolders();
}

fn onRemoveFolder(button: *c.GtkButton, _: ?*anyopaque) callconv(.c) void {
    const removed = std.mem.span(@as([*:0]const u8, @ptrCast(c.g_object_get_data(ui.cast(*c.GObject, button), "tpz-folder") orelse return)));
    const a = std.heap.c_allocator;
    const folders = libraryFolders(a) catch return;
    defer freeFolders(a, folders);
    var list: std.ArrayList([]const u8) = .empty;
    defer list.deinit(a);
    for (folders) |f| if (!std.mem.eql(u8, f, removed)) list.append(a, f) catch return;
    setLibraryFolders(list.items);
    // After the click is done with the button
    _ = c.g_idle_add(&onShowFoldersIdle, null);
}

fn onShowFoldersIdle(_: ?*anyopaque) callconv(.c) c.gboolean {
    showFolders();
    return c.G_SOURCE_REMOVE;
}

fn onTimestampServerApplied(row: *c.AdwEntryRow, _: ?*anyopaque) callconv(.c) void {
    const text = std.mem.trim(u8, std.mem.span(c.gtk_editable_get_text(ui.cast(*c.GtkEditable, row))), " \t");
    // The default kept as none chosen, so it follows if it changes
    writeFixed("timestamp-server", &current.timestamp_server, if (std.mem.eql(u8, text, default_timestamp_server)) "" else text);
    // When emptied, show the default
    c.gtk_editable_set_text(ui.cast(*c.GtkEditable, row), timestampServerChosen().ptr);
}

fn showModule(row: *c.AdwActionRow) void {
    // Translators: the smart card module when none was chosen
    rows.setFile(row, smartCardModule(), tr("The system's"));
}

fn onChooseModule(button: *c.GtkButton, row: ?*anyopaque) callconv(.c) void {
    const dialog = dialogs.fileDialog(tr("Choose Smart Card Module"), .modules);
    // Where it is, else where the system keeps them
    const folder = if (smartCardModule()) |m| std.Io.Dir.path.dirname(m) else if (builtin.os.tag == .linux) "/usr/lib/pkcs11" else null;
    if (folder) |f| {
        var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        if (std.fmt.bufPrintSentinel(&buf, "{s}", .{f}, 0)) |z| {
            const file = c.g_file_new_for_path(z.ptr);
            defer c.g_object_unref(file);
            if (c.g_file_query_exists(file, null) != 0) c.gtk_file_dialog_set_initial_folder(dialog, file);
        } else |_| {}
    }
    const parent = ui.cast(*c.GtkWindow, c.gtk_widget_get_root(ui.cast(*c.GtkWidget, button)));
    const action_row = ui.cast(*c.AdwActionRow, row.?);
    _ = c.g_object_ref(action_row);
    dialogs.showOpenDialog(parent, dialog, c.AdwActionRow, action_row, onModuleChosen);
}

fn onModuleChosen(row: *c.AdwActionRow, path: ?[:0]const u8) void {
    defer c.g_object_unref(row);
    const p = path orelse return;
    writeFixed("smart-card-module", &current.smart_card_module, p);
    showModule(row);
}

fn onClearModule(_: *c.GtkButton, row: ?*anyopaque) callconv(.c) void {
    writeFixed("smart-card-module", &current.smart_card_module, "");
    showModule(ui.cast(*c.AdwActionRow, row.?));
}

fn onManageSignatures(row: *c.AdwActionRow, _: ?*anyopaque) callconv(.c) void {
    _ = signatures.showManager(std.heap.c_allocator, app_io, ui.cast(*c.GtkWidget, row));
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
    const s = gsettings orelse return decorations.applyAll();
    if (current.server_decorations) |ssd|
        _ = c.g_settings_set_boolean(s, "server-decorations", @intFromBool(ssd))
    else
        c.g_settings_reset(s, "server-decorations");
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
