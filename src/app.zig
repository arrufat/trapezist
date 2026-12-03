const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const c = @import("c");
const ui = @import("gtk_util.zig");
const ViewerWindow = @import("window.zig").ViewerWindow;

pub const App = struct {
    allocator: Allocator,
    io: Io,
    icons_configured: bool = false,

    pub fn run(allocator: Allocator, io: Io, argv: [][*:0]u8) u8 {
        const adw_app = c.adw_application_new(
            "io.arrufat.trapezist",
            c.G_APPLICATION_HANDLES_OPEN | c.G_APPLICATION_NON_UNIQUE,
        ) orelse return 1;
        defer c.g_object_unref(adw_app);

        var app_state = App{
            .allocator = allocator,
            .io = io,
        };

        ui.connect(adw_app, "activate", &onActivate, &app_state);
        ui.connect(adw_app, "open", &onOpen, &app_state);

        const status = c.g_application_run(
            ui.cast(*c.GApplication, adw_app),
            @intCast(argv.len),
            @ptrCast(argv.ptr),
        );
        return if (status == 0) 0 else 1;
    }

    fn ensureIcons(self: *App) void {
        if (self.icons_configured) return;
        self.icons_configured = true;
        if (c.gdk_display_get_default()) |display| {
            const theme = c.gtk_icon_theme_get_for_display(display);
            c.gtk_icon_theme_add_search_path(theme, "data/icons");
            c.gtk_icon_theme_add_search_path(theme, "zig-out/share/icons");
        }
        c.gtk_window_set_default_icon_name("io.arrufat.trapezist");
    }

    fn onActivate(gapp: *c.GApplication, userdata: ?*anyopaque) callconv(.c) void {
        const self: *App = ui.cast(*App, userdata orelse return);
        self.ensureIcons();
        _ = ViewerWindow.create(self.allocator, self.io, @ptrCast(gapp)) catch |err| {
            std.log.err("Failed to create viewer window: {}", .{err});
        };
    }

    fn onOpen(
        gapp: *c.GApplication,
        files: [*]*c.GFile,
        n_files: c_int,
        _: [*:0]const u8,
        userdata: ?*anyopaque,
    ) callconv(.c) void {
        const self: *App = ui.cast(*App, userdata orelse return);
        self.ensureIcons();
        const count: usize = if (n_files > 0) @intCast(n_files) else 0;
        for (0..count) |i| {
            const win = ViewerWindow.create(self.allocator, self.io, @ptrCast(gapp)) catch |err| {
                std.log.err("Failed to create viewer window: {}", .{err});
                continue;
            };
            if (c.g_file_get_path(files[i])) |path_ptr| {
                defer c.g_free(path_ptr);
                win.openFile(std.mem.span(path_ptr));
            }
        }
    }
};
