const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const c = @import("c");
const ui = @import("ui.zig");
const Window = @import("Window.zig");
const settings = @import("settings.zig");
const collection = @import("collection.zig");
const search_provider = @import("search_provider.zig");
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
/// Queued `--search` query when launched as the primary instance.
pending_search: ?[:0]u8 = null,

pub fn run(allocator: Allocator, io: Io, argv: [][*:0]u8) u8 {
    if (builtin.os.tag == .linux) {
        for (argv[1..]) |arg| {
            const s = std.mem.span(arg);
            if (std.mem.eql(u8, s, "--")) break;
            if (std.mem.eql(u8, s, "--search-provider")) return search_provider.run(allocator, io);
        }
    }
    i18n.init(io);
    mupdf.findSystemFont = &fonts.find;
    if (builtin.os.tag != .windows and !builtin.os.tag.isDarwin()) core.installed_fonts.listFamilies = &fonts.listFamilies;
    // Windows GSettings writes to the registry, leaving uninstall remnants; Trapezist stores settings in a file.
    if (builtin.os.tag == .windows) {
        _ = c.g_setenv("GSETTINGS_BACKEND", "memory", 0);
        // Use native Win32/DirectWrite text backend for Pango UI instead of Fontconfig.
        _ = c.g_setenv("PANGOCAIRO_BACKEND", "win32", 0);
        var dir_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        if (std.process.executableDirPath(io, &dir_buf)) |len| {
            var fc_buf: [std.Io.Dir.max_path_bytes + 32]u8 = undefined;
            if (std.fmt.bufPrintSentinel(&fc_buf, "{s}/../etc/fonts", .{dir_buf[0..len]}, 0)) |fc_dir| {
                if (ui.exists(io, fc_dir)) _ = c.g_setenv("FONTCONFIG_PATH", fc_dir.ptr, 0);
            } else |_| {}
        } else |_| {}
    }
    const adw_app = c.adw_application_new(app_id, c.G_APPLICATION_HANDLES_OPEN) orelse return 1;
    defer c.g_object_unref(adw_app);
    // Resource path is fixed regardless of `.Devel` app_id.
    c.g_application_set_resource_base_path(ui.cast(*c.GApplication, adw_app), "/io/arrufat/trapezist");

    var app_state = App{
        .allocator = allocator,
        .io = io,
    };
    defer if (app_state.pending_search) |q| allocator.free(q);

    // Main loop can exit with windows still open.
    defer ui.waitBackground(io);
    defer Window.saveAllPositions();
    defer collection.deinit();

    c.g_application_add_main_option(
        ui.cast(*c.GApplication, adw_app),
        "search",
        0,
        c.G_OPTION_FLAG_NONE,
        c.G_OPTION_ARG_STRING,
        i18n.tr("Search the library for QUERY"),
        i18n.tr("QUERY"),
    );

    ui.connect(adw_app, "handle-local-options", &onHandleLocalOptions, &app_state);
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
    if (builtin.mode == .debug) {
        if (c.gdk_display_get_default()) |display| {
            const theme = c.gtk_icon_theme_get_for_display(display);
            c.gtk_icon_theme_add_search_path(theme, "data/icons");
            c.gtk_icon_theme_add_search_path(theme, "zig-out/share/icons");
        }
    }
    c.gtk_window_set_default_icon_name(app_id);
    settings.load(self.io);
    collection.init(self.allocator, self.io);
    recognize.init(self.io);
    var lists_buf: [1024]u8 = undefined;
    if (ui.paths.trustedLists(&lists_buf)) |dir| {
        signing.trusted_lists.setCacheDir(self.io, dir);
    }
    shortcuts.setAppAccels(ui.cast(*c.GtkApplication, gapp));
    const search_action = c.g_simple_action_new("search", c.g_variant_type_checked_("s"));
    defer c.g_object_unref(search_action);
    ui.connect(search_action, "activate", &onSearchAction, self);
    c.g_action_map_add_action(ui.cast(*c.GActionMap, gapp), ui.cast(*c.GAction, search_action));
}

fn onHandleLocalOptions(gapp: *c.GApplication, options: *c.GVariantDict, userdata: ?*anyopaque) callconv(.c) c_int {
    const self: *App = ui.cast(*App, userdata orelse return -1);
    const val = c.g_variant_dict_lookup_value(options, "search", c.g_variant_type_checked_("s")) orelse return -1;
    defer c.g_variant_unref(val);

    if (c.g_application_register(gapp, null, null) == 0) return -1;
    if (c.g_application_get_is_remote(gapp) != 0) {
        c.g_action_group_activate_action(ui.cast(*c.GActionGroup, gapp), "search", val);
        return 0;
    }
    const query_ptr = c.g_variant_get_string(val, null) orelse return -1;
    if (self.pending_search) |old| self.allocator.free(old);
    self.pending_search = self.allocator.dupeSentinel(u8, std.mem.span(query_ptr), 0) catch null;
    return -1;
}

fn activeOrCreateWindow(self: *App, gapp: *c.GApplication) ?struct { win: *Window, created: bool } {
    if (c.gtk_application_get_active_window(@ptrCast(gapp))) |active| {
        if (Window.of(active)) |existing| return .{ .win = existing, .created = false };
    }
    const win = Window.create(self.allocator, self.io, @ptrCast(gapp)) catch |err| {
        std.log.err("Failed to create viewer window: {}", .{err});
        return null;
    };
    return .{ .win = win, .created = true };
}

fn onSearchAction(_: *c.GSimpleAction, parameter: ?*c.GVariant, userdata: ?*anyopaque) callconv(.c) void {
    const self: *App = ui.cast(*App, userdata orelse return);
    const param = parameter orelse return;
    const query_ptr = c.g_variant_get_string(param, null) orelse return;
    const gapp = c.g_application_get_default() orelse return;
    const target = self.activeOrCreateWindow(gapp) orelse return;
    if (target.created) target.win.reveal();
    target.win.searchLibrary(std.mem.span(query_ptr));
    if (!target.created) c.gtk_window_present(ui.cast(*c.GtkWindow, target.win.window));
}

fn onActivate(gapp: *c.GApplication, userdata: ?*anyopaque) callconv(.c) void {
    const self: *App = ui.cast(*App, userdata orelse return);
    const win = Window.create(self.allocator, self.io, @ptrCast(gapp)) catch |err| {
        return std.log.err("Failed to create viewer window: {}", .{err});
    };
    win.reveal();
    if (self.pending_search) |query| {
        defer self.allocator.free(query);
        self.pending_search = null;
        win.searchLibrary(query);
    }
}

fn onOpen(
    gapp: *c.GApplication,
    files: [*]*c.GFile,
    n_files: c_int,
    _: [*:0]const u8,
    userdata: ?*anyopaque,
) callconv(.c) void {
    const self: *App = ui.cast(*App, userdata orelse return);
    if (self.pending_search) |query| {
        self.allocator.free(query);
        self.pending_search = null;
    }
    const count: usize = if (n_files > 0) @intCast(n_files) else 0;
    const target = self.activeOrCreateWindow(gapp) orelse return;
    if (target.created and count > 0) {
        const first_ptr = c.g_file_get_path(files[0]);
        if (first_ptr) |p0| {
            defer c.g_free(p0);
            target.win.revealForDocument();
            target.win.tabs.openInitialAsync(std.mem.span(p0));
            for (1..count) |i| {
                const path_ptr = c.g_file_get_path(files[i]) orelse continue;
                defer c.g_free(path_ptr);
                target.win.tabs.openBackgroundAsync(std.mem.span(path_ptr));
            }
            return;
        }
    }
    var opened_here = count == 0;
    for (0..count) |i| {
        const path_ptr = c.g_file_get_path(files[i]) orelse continue;
        defer c.g_free(path_ptr);
        const path = std.mem.span(path_ptr);
        if (target.win.tabs.findOpen(path) == null) opened_here = true;
        target.win.tabs.open(path, .none);
    }
    if (target.created) {
        target.win.reveal();
    } else if (opened_here) {
        c.gtk_window_present(ui.cast(*c.GtkWindow, target.win.window));
    }
}
