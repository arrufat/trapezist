//! Installed fonts, found by fontconfig, for the core to borrow glyphs from, and the fonts
//! the on-page editor shows a page line in

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const c = @import("c");
const core = @import("core");
const mupdf = core.mupdf;
const Document = core.Document;
const ui = @import("ui.zig");

/// The installed font of PostScript name `name`, exactly; the caller frees `path`
pub fn find(allocator: Allocator, name: []const u8) ?mupdf.SystemFont {
    const name_z = allocator.dupeSentinel(u8, name, 0) catch return null;
    defer allocator.free(name_z);
    const pattern = c.FcPatternCreate() orelse return null;
    defer c.FcPatternDestroy(pattern);
    if (c.FcPatternAddString(pattern, c.FC_POSTSCRIPT_NAME, name_z.ptr) == 0) return null;
    if (c.FcConfigSubstitute(null, pattern, c.FcMatchPattern) == 0) return null;
    c.FcDefaultSubstitute(pattern);
    var result: c.FcResult = undefined;
    const match = c.FcFontMatch(null, pattern, &result) orelse return null;
    defer c.FcPatternDestroy(match);
    // fontconfig matches the closest font: only the one asked for will do
    var found: [*c]c.FcChar8 = null;
    if (c.FcPatternGetString(match, c.FC_POSTSCRIPT_NAME, 0, &found) != c.FcResultMatch) return null;
    if (!std.mem.eql(u8, std.mem.span(found), name)) return null;
    var file: [*c]c.FcChar8 = null;
    if (c.FcPatternGetString(match, c.FC_FILE, 0, &file) != c.FcResultMatch) return null;
    var index: c_int = 0;
    _ = c.FcPatternGetInteger(match, c.FC_INDEX, 0, &index);
    const path = allocator.dupeSentinel(u8, std.mem.span(file), 0) catch return null;
    return .{ .path = path, .index = index };
}

/// Installed families metric-compatible with the standard font MuPDF draws `font` in
pub fn standardFamilies(font: Document.FreeTextFont) [:0]const u8 {
    return switch (font) {
        .sans => "Liberation Sans, Arimo, Nimbus Sans, Helvetica, Arial, sans-serif",
        .serif => "Liberation Serif, Tinos, Nimbus Roman, Times New Roman, serif",
        .mono => "Liberation Mono, Cousine, Nimbus Mono PS, Courier New, monospace",
    };
}

/// For app-long state
const gpa = std.heap.c_allocator;

/// The editor's font map: the system's fonts, and those `register` adds under family names
/// of their own, so they shadow no installed family. Null until needed, and where Pango
/// doesn't use fontconfig.
var editor_map: ?*c.PangoFontMap = null;
var editor_config: ?*c.FcConfig = null;
/// "path#index" to the family it was registered as
var registered: std.StringHashMapUnmanaged([:0]u8) = .empty;
/// Font file paths already added via FcConfigAppFontAddFile
var registered_files: std.StringHashMapUnmanaged(void) = .empty;

pub fn editorFontMap() ?*c.PangoFontMap {
    if (builtin.os.tag == .windows) return null;
    if (editor_map) |map| return map;
    const map = c.pango_cairo_font_map_new() orelse return null;
    if (c.g_type_check_instance_is_a(@ptrCast(map), c.pango_fc_font_map_get_type()) == 0) {
        c.g_object_unref(map);
        return null;
    }
    const config = c.FcInitLoadConfigAndFonts() orelse {
        c.g_object_unref(map);
        return null;
    };
    c.pango_fc_font_map_set_config(@ptrCast(map), config);
    editor_config = config;
    editor_map = map;
    return map;
}

/// Add face `index` of font file `path` to the editor's font map; its family there
fn register(path: [:0]const u8, index: c_int) ?[:0]const u8 {
    if (builtin.os.tag == .windows) return null;
    const map = editorFontMap() orelse return null;
    const config = editor_config.?;
    var key_buf: [4096]u8 = undefined;
    const key = std.fmt.bufPrint(&key_buf, "{s}#{d}", .{ path, index }) catch return null;
    if (registered.get(key)) |family| return family;
    if (registered_files.contains(path)) return null;

    if (c.FcConfigAppFontAddFile(config, path.ptr) == 0) return null;
    const owned_path = gpa.dupe(u8, path) catch null;
    if (owned_path) |p| registered_files.put(gpa, p, {}) catch gpa.free(p);

    const set = c.FcConfigGetFonts(config, c.FcSetApplication) orelse return null;
    var renamed = false;
    var face_key_buf: [4096]u8 = undefined;
    for (set.*.fonts[0..@intCast(set.*.nfont)]) |pattern| {
        var file: [*c]c.FcChar8 = null;
        if (c.FcPatternGetString(pattern, c.FC_FILE, 0, &file) != c.FcResultMatch) continue;
        if (!std.mem.eql(u8, std.mem.span(file), path)) continue;
        var face: c_int = 0;
        _ = c.FcPatternGetInteger(pattern, c.FC_INDEX, 0, &face);
        const face_key = std.fmt.bufPrint(&face_key_buf, "{s}#{d}", .{ path, face }) catch continue;
        if (registered.contains(face_key)) continue;
        const family = std.fmt.allocPrintSentinel(gpa, "Tpz Page Font {d}", .{registered.count() + 1}, 0) catch continue;
        _ = c.FcPatternDel(pattern, c.FC_FAMILY);
        _ = c.FcPatternDel(pattern, c.FC_FAMILYLANG);
        _ = c.FcPatternAddString(pattern, c.FC_FAMILY, family.ptr);
        const owned_key = gpa.dupe(u8, face_key) catch {
            gpa.free(family);
            continue;
        };
        registered.put(gpa, owned_key, family) catch {
            gpa.free(owned_key);
            gpa.free(family);
            continue;
        };
        renamed = true;
    }
    if (!renamed) return null;
    c.pango_fc_font_map_config_changed(@ptrCast(map));
    return registered.get(key);
}

/// `bytes`, a font program, in a file of its own under the user's runtime folder
fn writeFont(io: std.Io, bytes: []const u8) ?[:0]u8 {
    var dir_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir = std.fmt.bufPrint(&dir_buf, "{s}/trapezist-fonts", .{std.mem.span(c.g_get_user_runtime_dir())}) catch return null;
    if (!ui.makeDir(io, dir)) return null;
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&path_buf, "{s}/{x:0>16}.ttf", .{ dir, std.hash.Wyhash.hash(0, bytes) }, 0) catch return null;
    if (!ui.exists(io, path) and !ui.writeFile(io, path, bytes)) return null;
    return gpa.dupeSentinel(u8, path, 0) catch null;
}

/// The families to show `run` in: the same font installed, else its embedded program,
/// which as a subset may lack even the spaces it claims; then the closest standard font,
/// as retyping draws what neither has; null if out of memory
pub fn editorFamilies(allocator: Allocator, io: std.Io, run: Document.LineFont) ?[:0]u8 {
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(allocator);
    const own = if (find(gpa, run.name)) |installed| own: {
        defer gpa.free(installed.path);
        break :own register(installed.path, installed.index);
    } else if (run.file) |bytes| own: {
        const path = writeFont(io, bytes) orelse break :own null;
        defer gpa.free(path);
        break :own register(path, 0);
    } else null;
    if (own) |family| list.print(allocator, "{s}, ", .{family}) catch return null;
    list.appendSlice(allocator, standardFamilies(run.family)) catch return null;
    return list.toOwnedSliceSentinel(allocator, 0) catch null;
}

/// The installed families, sorted by name: read the first time, which takes a moment
pub fn installedFamilies(io: std.Io) []const core.installed_fonts.Family {
    return core.installed_fonts.families(io);
}

var reading_installed = std.atomic.Value(bool).init(false);

/// Read the installed families in the background, if not yet, so the font choice has
/// them at once
pub fn readInstalledFamilies(io: std.Io) void {
    if (reading_installed.swap(true, .acq_rel)) return;
    ui.spawn(io, readInstalled, .{io}) catch {};
}

fn readInstalled(io: std.Io) void {
    _ = core.installed_fonts.families(io);
}
