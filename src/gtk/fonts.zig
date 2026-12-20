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

/// The installed families as fontconfig lists them, by the names Pango shows: each font
/// with outlines Pango draws, except a variable font's named instances, which would embed as
/// its default one
pub fn listFamilies(into: *core.installed_fonts.Collector) !void {
    const pattern = c.FcPatternCreate() orelse return error.OutOfMemory;
    defer c.FcPatternDestroy(pattern);
    if (c.FcPatternAddBool(pattern, c.FC_OUTLINE, c.FcTrue) == 0) return error.OutOfMemory;
    if (c.FcPatternAddBool(pattern, c.FC_SCALABLE, c.FcTrue) == 0) return error.OutOfMemory;
    const objects = c.FcObjectSetCreate() orelse return error.OutOfMemory;
    defer c.FcObjectSetDestroy(objects);
    for ([_][*:0]const u8{ c.FC_FAMILY, c.FC_FILE, c.FC_INDEX, c.FC_WEIGHT, c.FC_SLANT, c.FC_VARIABLE, c.FC_FONTFORMAT }) |o| {
        if (c.FcObjectSetAdd(objects, o) == 0) return error.OutOfMemory;
    }
    const set = c.FcFontList(null, pattern, objects) orelse return error.NoFonts;
    defer c.FcFontSetDestroy(set);
    for (set.*.fonts[0..@intCast(set.*.nfont)]) |font| {
        var family: [*c]c.FcChar8 = null;
        var file: [*c]c.FcChar8 = null;
        var format: [*c]c.FcChar8 = null;
        var index: c_int = 0;
        var weight: c_int = c.FC_WEIGHT_REGULAR;
        var slant: c_int = c.FC_SLANT_ROMAN;
        var variable: c.FcBool = c.FcFalse;
        if (c.FcPatternGetString(font, c.FC_FAMILY, 0, &family) != c.FcResultMatch) continue;
        if (c.FcPatternGetString(font, c.FC_FILE, 0, &file) != c.FcResultMatch) continue;
        // As Pango, which leaves out Type 1 and bitmap formats
        if (c.FcPatternGetString(font, c.FC_FONTFORMAT, 0, &format) != c.FcResultMatch) continue;
        const fmt = std.mem.span(format);
        if (!std.mem.eql(u8, fmt, "TrueType") and !std.mem.eql(u8, fmt, "CFF")) continue;
        _ = c.FcPatternGetBool(font, c.FC_VARIABLE, 0, &variable);
        _ = c.FcPatternGetInteger(font, c.FC_INDEX, 0, &index);
        if (variable != c.FcFalse or index < 0 or index > 0xFFFF) continue;
        _ = c.FcPatternGetInteger(font, c.FC_WEIGHT, 0, &weight);
        _ = c.FcPatternGetInteger(font, c.FC_SLANT, 0, &slant);
        const open_type: u16 = @intCast(std.math.clamp(c.FcWeightToOpenType(weight), 1, 1000));
        try into.add(std.mem.span(family), .{
            .path = std.mem.span(file),
            .index = @intCast(index),
            .bold = open_type >= 600,
            .italic = slant != c.FC_SLANT_ROMAN,
            .weight = open_type,
        });
    }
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

/// Add face `index` of font file `path` to the editor's font map, as family `as` if given,
/// else one of its own; its family there, which is another if it was added before
fn register(path: [:0]const u8, index: c_int, as: ?[:0]const u8) ?[:0]const u8 {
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
        const family = (if (as) |name| gpa.dupeSentinel(u8, name, 0) else std.fmt.allocPrintSentinel(gpa, "Tpz Page Font {d}", .{registered.count() + 1}, 0)) catch continue;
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
    if (registerFace(io, run.name, run.file, null)) |family| list.print(allocator, "{s}, ", .{family}) catch return null;
    list.appendSlice(allocator, standardFamilies(run.family)) catch return null;
    return list.toOwnedSliceSentinel(allocator, 0) catch null;
}

/// The font of PostScript name `name` installed, else its program `file`, added to the
/// editor's font map as family `as` if given; its family there
fn registerFace(io: std.Io, name: []const u8, file: ?[]const u8, as: ?[:0]const u8) ?[:0]const u8 {
    if (find(gpa, name)) |system| {
        defer gpa.free(system.path);
        return register(system.path, system.index, as);
    }
    const bytes = file orelse return null;
    const path = writeFont(io, bytes) orelse return null;
    defer gpa.free(path);
    return register(path, 0, as);
}

/// A family of the document's fonts, as the editor shows and sets text in it
pub const DocFamily = struct {
    /// As people know it
    name: [:0]u8,
    /// Pango families, in fallback order: its faces, then the closest standard ones
    families: [:0]u8,
    /// Its fonts' ids, which `Document.FontFamily.document` takes, the first a regular face
    /// if it has one
    ids: []i32,

    fn deinit(self: DocFamily, allocator: Allocator) void {
        allocator.free(self.name);
        allocator.free(self.families);
        allocator.free(self.ids);
    }
};

/// The document's font families, by name, in the order its pages first use them
pub const DocFamilies = struct {
    list: []DocFamily = &.{},

    pub fn deinit(self: *DocFamilies, allocator: Allocator) void {
        for (self.list) |f| f.deinit(allocator);
        allocator.free(self.list);
        self.* = .{};
    }
};

/// Which of `families` the document's font `id` is of
pub fn docFamilyOf(families: []const DocFamily, id: i32) ?usize {
    for (families, 0..) |f, i| if (std.mem.findScalar(i32, f.ids, id) != null) return i;
    return null;
}

/// Families of the editor's font map named for the document's, each holding its faces
var doc_family_count: usize = 0;

/// `doc`'s font families, each face added to the editor's font map under its family's
/// name there, so Pango picks the face of each weight and slant: installed, else its
/// program, TrueType or OpenType as embedded or rebuilt from Type 1 or CFF. Empty if out of
/// memory or not a PDF.
pub fn documentFamilies(allocator: Allocator, io: std.Io, doc: *Document) DocFamilies {
    return readDocumentFamilies(allocator, io, doc) catch .{};
}

fn readDocumentFamilies(allocator: Allocator, io: std.Io, doc: *Document) !DocFamilies {
    const families = try doc.documentFamilies(allocator, true);
    defer families.deinit(allocator);
    var out: std.ArrayList(DocFamily) = try .initCapacity(allocator, families.list.len);
    errdefer {
        for (out.items) |f| f.deinit(allocator);
        out.deinit(allocator);
    }
    var names: std.ArrayList(u8) = .empty;
    defer names.deinit(allocator);
    for (families.list) |family| {
        names.clearRetainingCapacity();
        doc_family_count += 1;
        var as_buf: [64]u8 = undefined;
        const as = try std.fmt.bufPrintSentinel(&as_buf, "Tpz Document Font {d}", .{doc_family_count}, 0);
        for (family.faces) |f| {
            const registered_as = registerFace(io, f.name, f.file, as) orelse continue;
            if (std.mem.find(u8, names.items, registered_as) == null) try names.print(allocator, "{s}, ", .{registered_as});
        }
        try names.appendSlice(allocator, standardFamilies(family.family));
        const name = try allocator.dupeSentinel(u8, family.name, 0);
        errdefer allocator.free(name);
        const pango = try allocator.dupeSentinel(u8, names.items, 0);
        errdefer allocator.free(pango);
        const ids = try allocator.alloc(i32, family.faces.len);
        for (family.faces, ids) |f, *id| id.* = f.id;
        out.appendAssumeCapacity(.{ .name = name, .families = pango, .ids = ids });
    }
    return .{ .list = try out.toOwnedSlice(allocator) };
}

/// The installed families, sorted by name, once read; none until then. Main thread only.
pub var installed: []const core.installed_fonts.Family = &.{};

const InstalledRead = struct {
    io: std.Io,
    list: []const core.installed_fonts.Family = &.{},
    then: *const fn () void,
};
var installed_read: InstalledRead = undefined;
var reading_installed = false;

/// Read the installed families in the background, if not yet, so the font choice has
/// them at once; then `then`, on the main thread, from which this is called
pub fn readInstalledFamilies(io: std.Io, then: *const fn () void) void {
    if (reading_installed) return;
    reading_installed = true;
    installed_read = .{ .io = io, .then = then };
    ui.inBackground(io, InstalledRead, &installed_read, readInstalled, installedRead);
}

fn readInstalled(r: *InstalledRead) void {
    r.list = core.installed_fonts.families(r.io);
}

fn installedRead(r: *InstalledRead) void {
    installed = r.list;
    r.then();
}
