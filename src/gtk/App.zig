const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const c = @import("c");
const ui = @import("ui.zig");
const Window = @import("Window.zig");
const settings = @import("settings.zig");
const collection = @import("collection.zig");
const recognize = @import("recognize.zig");
const i18n = @import("i18n.zig");
const shortcuts = @import("shortcuts.zig");
const fonts = @import("fonts.zig");
const core = @import("core");
const mupdf = core.mupdf;
const signing = core.signing;
const App = @This();

/// Application ID (`.Devel` in debug builds so dev runs alongside the installed app).
pub const app_id = if (builtin.mode == .debug) "io.arrufat.trapezist.Devel" else "io.arrufat.trapezist";

allocator: Allocator,
io: Io,

pub fn run(allocator: Allocator, io: Io, argv: [][*:0]u8) u8 {
    i18n.init(io);
    mupdf.findSystemFont = &fonts.find;
    if (builtin.os.tag != .windows and !builtin.os.tag.isDarwin()) core.installed_fonts.listFamilies = &fonts.listFamilies;
    // Windows GSettings writes to the registry, leaving uninstall remnants; Trapezist stores settings in a file.
    if (builtin.os.tag == .windows) _ = c.g_setenv("GSETTINGS_BACKEND", "memory", 0);
    const adw_app = c.adw_application_new(app_id, c.G_APPLICATION_HANDLES_OPEN) orelse return 1;
    defer c.g_object_unref(adw_app);
    // Resource path is fixed regardless of `.Devel` app_id.
    c.g_application_set_resource_base_path(ui.cast(*c.GApplication, adw_app), "/io/arrufat/trapezist");

    var app_state = App{
        .allocator = allocator,
        .io = io,
    };

    // Main loop can exit with windows still open.
    defer ui.waitBackground(io);
    defer Window.saveAllPositions();
    defer collection.deinit();

    ui.connect(adw_app, "startup", &onStartup, &app_state);
    ui.connect(adw_app, "activate", &onActivate, &app_state);
    ui.connect(adw_app, "open", &onOpen, &app_state);

    const status = c.g_application_run(
        ui.cast(*c.GApplication, adw_app),
        @intCast(argv.len),
        @ptrCast(argv.ptr),
    );
    return if (status == 0) 0 else 1;
}

fn onStartup(gapp: *c.GApplication, userdata: ?*anyopaque) callconv(.c) void {
    const self: *App = ui.cast(*App, userdata orelse return);
    if (c.gdk_display_get_default()) |display| {
        const theme = c.gtk_icon_theme_get_for_display(display);
        c.gtk_icon_theme_add_search_path(theme, "data/icons");
        c.gtk_icon_theme_add_search_path(theme, "zig-out/share/icons");
    }
    c.gtk_window_set_default_icon_name(app_id);
    settings.load(self.io);
    collection.init(self.allocator, self.io);
    recognize.probe(self.io);
    var lists_buf: [1024]u8 = undefined;
    if (ui.paths.trustedLists(&lists_buf)) |dir| {
        signing.trusted_lists.setCacheDir(self.io, dir);
    }
    shortcuts.setAppAccels(ui.cast(*c.GtkApplication, gapp));
}

fn onActivate(gapp: *c.GApplication, userdata: ?*anyopaque) callconv(.c) void {
    const self: *App = ui.cast(*App, userdata orelse return);
    const win = Window.create(self.allocator, self.io, @ptrCast(gapp)) catch |err| {
        return std.log.err("Failed to create viewer window: {}", .{err});
    };
    win.reveal();
}

fn onOpen(
    gapp: *c.GApplication,
    files: [*]*c.GFile,
    n_files: c_int,
    _: [*:0]const u8,
    userdata: ?*anyopaque,
) callconv(.c) void {
    const self: *App = ui.cast(*App, userdata orelse return);
    const count: usize = if (n_files > 0) @intCast(n_files) else 0;
    const active = c.gtk_application_get_active_window(@ptrCast(gapp));
    const existing = if (active) |a| Window.of(a) else null;
    const win = existing orelse Window.create(self.allocator, self.io, @ptrCast(gapp)) catch |err| {
        std.log.err("Failed to create viewer window: {}", .{err});
        return;
    };
    var opened_here = count == 0;
    for (0..count) |i| {
        const path_ptr = c.g_file_get_path(files[i]) orelse continue;
        defer c.g_free(path_ptr);
        const path = std.mem.span(path_ptr);
        if (win.tabs.findOpen(path) == null) opened_here = true;
        win.tabs.open(path, .none);
    }
    if (existing == null) win.reveal() else if (opened_here) c.gtk_window_present(active.?);
}
