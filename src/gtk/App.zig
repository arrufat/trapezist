const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const c = @import("c");
const ui = @import("ui.zig");
const Window = @import("Window.zig");
const settings = @import("settings.zig");
const App = @This();

allocator: Allocator,
io: Io,
icons_configured: bool = false,

pub fn run(allocator: Allocator, io: Io, argv: [][*:0]u8) u8 {
    // Windows GSettings uses the registry, which uninstalling leaves behind
    if (builtin.os.tag == .windows) _ = c.g_setenv("GSETTINGS_BACKEND", "memory", 0);
    const adw_app = c.adw_application_new(
        "io.arrufat.trapezist",
        c.G_APPLICATION_HANDLES_OPEN | c.G_APPLICATION_NON_UNIQUE,
    ) orelse return 1;
    defer c.g_object_unref(adw_app);

    var app_state = App{
        .allocator = allocator,
        .io = io,
    };

    // The main loop can end with windows still open
    defer Window.saveAllPositions();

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
    loadStyle();
    settings.load();
}

/// Floating controls styled like popovers, to read over any page
fn loadStyle() void {
    const display = c.gdk_display_get_default() orelse return;
    const css = c.gtk_css_provider_new().?;
    c.gtk_css_provider_load_from_string(css,
        \\.tpz-floating {
        \\  background-color: @popover_bg_color;
        \\  color: @popover_fg_color;
        \\  box-shadow: 0 1px 4px 1px alpha(black, 0.12), 0 2px 12px 2px alpha(black, 0.08);
        \\}
        \\button.tpz-floating { min-width: 38px; min-height: 38px; }
        \\button.tpz-floating:hover { background-image: image(alpha(currentColor, 0.07)); }
        \\button.tpz-floating:active { background-image: image(alpha(currentColor, 0.16)); }
        \\.tpz-autohide { transition: opacity 200ms ease-out; }
        \\.tpz-autohide.tpz-hidden { opacity: 0; }
        \\.tpz-properties row.entry .edit-icon { opacity: 0; -gtk-icon-size: 1px; min-width: 0; margin: 0; padding: 0; }
        \\.tpz-properties preferencespage > scrolledwindow > viewport > clamp > box { margin: 24px; }
        \\.tpz-outline-arrow { min-width: 24px; min-height: 24px; padding: 0; }
        \\window.tpz-ssd { border-radius: 0; box-shadow: none; outline: none; }
        \\.tpz-field-editor { background-color: white; color: black; outline: 2px solid @accent_color; outline-offset: 0; }
        \\.tpz-field-editor.tpz-dark-page { background-color: rgb(30, 30, 34); color: rgb(222, 222, 222); }
        \\.tpz-field-editor.tpz-field-toggle { background: none; }
        \\.tpz-field-editor > text { background: none; color: inherit; padding: 0 2px; }
        \\.tpz-field-editor > menubutton > button { min-width: 0; min-height: 0; padding: 0 2px; margin: 0; border-radius: 0; background: none; box-shadow: none; color: inherit; opacity: 0.55; -gtk-icon-size: 14px; }
        \\.tpz-field-editor > menubutton > button:hover { opacity: 1; }
        \\.tpz-signature { background-color: white; border-radius: 6px; padding: 4px; }
        \\.tpz-signature-pad { background-color: white; border-radius: 12px; }
        \\.tpz-cover { border-radius: 6px; box-shadow: 0 1px 3px alpha(black, 0.3); }
        \\image.tpz-cover { background-color: alpha(currentColor, 0.08); box-shadow: none; }
        \\.tpz-recent .tpz-recent-remove { opacity: 0; transition: opacity 150ms ease-out; }
        \\flowboxchild:hover .tpz-recent-remove, .tpz-recent-remove:focus-visible { opacity: 1; }
        \\flowboxchild { border-radius: 12px; padding: 6px; }
        \\.tpz-recent progressbar > trough { min-width: 0; }
    );
    c.gtk_style_context_add_provider_for_display(display, ui.cast(*c.GtkStyleProvider, css), c.GTK_STYLE_PROVIDER_PRIORITY_APPLICATION);
    c.g_object_unref(css);
}

fn onActivate(gapp: *c.GApplication, userdata: ?*anyopaque) callconv(.c) void {
    const self: *App = ui.cast(*App, userdata orelse return);
    self.ensureIcons();
    _ = Window.create(self.allocator, self.io, @ptrCast(gapp), false) catch |err| {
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
        const win = Window.create(self.allocator, self.io, @ptrCast(gapp), true) catch |err| {
            std.log.err("Failed to create viewer window: {}", .{err});
            continue;
        };
        _ = win.session.openGFile(files[i]);
    }
}
