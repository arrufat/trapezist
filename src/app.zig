const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const c = @import("c");
const ViewerWindow = @import("window.zig").ViewerWindow;

pub const App = struct {
    allocator: Allocator,
    io: Io,
    adw_app: *c.AdwApplication,

    pub fn run(allocator: Allocator, io: Io, argv: [][*:0]u8) u8 {
        const adw_app = c.adw_application_new(
            "io.github.trapezist.Trapezist",
            c.G_APPLICATION_HANDLES_OPEN | c.G_APPLICATION_NON_UNIQUE,
        ) orelse return 1;
        defer c.g_object_unref(adw_app);

        var app_state = App{
            .allocator = allocator,
            .io = io,
            .adw_app = adw_app,
        };

        _ = c.g_signal_connect_data(
            @ptrCast(@alignCast(adw_app)),
            "activate",
            @ptrCast(&onActivate),
            &app_state,
            null,
            0,
        );
        _ = c.g_signal_connect_data(
            @ptrCast(@alignCast(adw_app)),
            "open",
            @ptrCast(&onOpen),
            &app_state,
            null,
            0,
        );

        const status = c.g_application_run(
            @ptrCast(@alignCast(adw_app)),
            @intCast(argv.len),
            @ptrCast(argv.ptr),
        );
        return if (status == 0) 0 else 1;
    }

    fn setupIcons() void {
        if (c.gdk_display_get_default()) |display| {
            const theme = c.gtk_icon_theme_get_for_display(display);
            c.gtk_icon_theme_add_search_path(theme, "data/icons");
            c.gtk_icon_theme_add_search_path(theme, "zig-out/share/icons");
        }
        c.gtk_window_set_default_icon_name("io.github.trapezist.Trapezist");
    }

    fn onActivate(gapp: *c.GApplication, userdata: ?*anyopaque) callconv(.c) void {
        setupIcons();
        const self: *App = @ptrCast(@alignCast(userdata orelse return));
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
        setupIcons();
        const self: *App = @ptrCast(@alignCast(userdata orelse return));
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
