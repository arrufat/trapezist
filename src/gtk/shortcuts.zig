//! The keymap's keys, handed to GTK in their scopes: the application's accelerators, and
//! shortcut controllers activating `win.*` actions

const std = @import("std");
const c = @import("c");
const ui = @import("ui.zig");
const keymap = @import("keymap.zig");

/// Keys with Ctrl or Alt, and function keys, for every window; menus show them
pub fn setAppAccels(app: *c.GtkApplication) void {
    inline for (comptime std.enums.values(keymap.Action)) |a| {
        const accels = comptime blk: {
            @setEvalBranchQuota(100_000);
            var list: []const ?[*:0]const u8 = &.{};
            for (keymap.bindings) |b| if (b.action == a and b.scope == .app) {
                list = list ++ .{b.accel.ptr};
            };
            break :blk list ++ .{null};
        };
        if (accels.len > 1) c.gtk_application_set_accels_for_action(app, "win." ++ comptime a.info().name.?, @ptrCast(accels.ptr));
    }
}

/// For the window, in the bubble phase, after the focused widget: Ctrl+C copies in a text
/// entry, and the page's selection elsewhere
pub fn editingController() *c.GtkEventController {
    return controller(.editing);
}

/// For the page view and the page grid, while they have focus themselves: not their
/// children, as the text being typed on a page
pub fn viewController() *c.GtkEventController {
    const ctrl = controller(.view);
    c.gtk_event_controller_set_propagation_phase(ctrl, c.GTK_PHASE_TARGET);
    return ctrl;
}

/// For the window, in the capture phase: switching and moving documents, as the page
/// view's scrolled window takes Ctrl+Page Up and Down to scroll sideways
pub fn tabsController() *c.GtkEventController {
    const ctrl = controllerFor(struct {
        fn wanted(b: keymap.Binding) bool {
            return switch (b.action) {
                .new_tab,
                .next_tab,
                .prev_tab,
                .move_tab_left,
                .move_tab_right,
                .tab_1,
                .tab_2,
                .tab_3,
                .tab_4,
                .tab_5,
                .tab_6,
                .tab_7,
                .tab_8,
                .tab_last,
                => true,
                else => false,
            };
        }
    }.wanted);
    c.gtk_event_controller_set_propagation_phase(ctrl, c.GTK_PHASE_CAPTURE);
    return ctrl;
}

fn controller(comptime scope: keymap.Scope) *c.GtkEventController {
    return controllerFor(struct {
        fn wanted(b: keymap.Binding) bool {
            return b.scope == scope;
        }
    }.wanted);
}

fn controllerFor(comptime wanted: fn (keymap.Binding) bool) *c.GtkEventController {
    const ctrl = c.gtk_shortcut_controller_new().?;
    const shortcuts = ui.cast(*c.GtkShortcutController, ctrl);
    inline for (comptime keymap.bindings) |b| if (comptime wanted(b)) {
        const trigger = c.gtk_shortcut_trigger_parse_string(b.accel.ptr);
        const action = c.gtk_named_action_new("win." ++ comptime b.action.info().name.?);
        c.gtk_shortcut_controller_add_shortcut(shortcuts, c.gtk_shortcut_new(trigger, action));
    };
    return ctrl;
}
