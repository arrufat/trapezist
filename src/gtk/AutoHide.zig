//! Controls floating over a page, shown as the pointer comes near and hidden a while after it leaves
const AutoHide = @This();

const c = @import("c");
const ui = @import("ui.zig");

/// Has the "tpz-autohide" class, which fades it
widget: *c.GtkWidget,
/// Whether it's to stay when the time to hide it comes
in_use: *const fn (*c.GtkWidget) bool,
shown: bool,
timer: c.guint = 0,

pub fn deinit(self: *AutoHide) void {
    ui.removeSource(&self.timer);
}

pub fn show(self: *AutoHide) void {
    self.set(true);
}

pub fn hide(self: *AutoHide) void {
    self.set(false);
}

fn set(self: *AutoHide, shown: bool) void {
    ui.removeSource(&self.timer);
    if (self.shown == shown) return;
    self.shown = shown;
    if (shown) c.gtk_widget_remove_css_class(self.widget, "tpz-hidden") else c.gtk_widget_add_css_class(self.widget, "tpz-hidden");
    c.gtk_widget_set_can_target(self.widget, @intFromBool(shown));
}

/// `self` must stay in place until then
pub fn hideLater(self: *AutoHide, delay_ms: c.guint) void {
    ui.removeSource(&self.timer);
    if (self.shown) self.timer = c.g_timeout_add(delay_ms, &onTimeout, self);
}

/// The pointer moved, `near` the widget or not
pub fn pointerMoved(self: *AutoHide, near: bool, delay_ms: c.guint) void {
    if (near) self.show() else if (self.timer == 0) self.hideLater(delay_ms);
}

fn onTimeout(userdata: ?*anyopaque) callconv(.c) c.gboolean {
    const self = ui.cast(*AutoHide, userdata orelse return c.G_SOURCE_REMOVE);
    self.timer = 0;
    if (!self.in_use(self.widget)) self.hide();
    return c.G_SOURCE_REMOVE;
}
