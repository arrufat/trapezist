//! A banner under the header bar while work goes on, with a Stop button for work that
//! can stop. One task shows at a time: the latest to start
const Progress = @This();

const c = @import("c");
const ui = @import("../ui.zig");
const i18n = @import("../i18n.zig");
const tr = i18n.tr;

banner: *c.AdwBanner,
/// The task shown, which alone can change or hide the banner
owner: ?*anyopaque = null,
on_stop: ?*const fn (*anyopaque) void = null,

pub fn create(toolbar_view: *c.AdwToolbarView) Progress {
    const banner = ui.cast(*c.AdwBanner, c.adw_banner_new(""));
    c.adw_toolbar_view_add_top_bar(toolbar_view, ui.cast(*c.GtkWidget, banner));
    return .{ .banner = banner };
}

/// Once `self` is where it stays
pub fn connect(self: *Progress) void {
    ui.connect(self.banner, "button-clicked", &onStopClicked, self);
}

/// `on_stop` runs from the Stop button, which shows only with it
pub fn show(self: *Progress, owner: *anyopaque, title: [*:0]const u8, on_stop: ?*const fn (*anyopaque) void) void {
    self.owner = owner;
    self.on_stop = on_stop;
    c.adw_banner_set_title(self.banner, title);
    c.adw_banner_set_button_label(self.banner, if (on_stop != null) tr("_Stop") else null);
    c.adw_banner_set_revealed(self.banner, 1);
}

pub fn update(self: *Progress, owner: *anyopaque, title: [*:0]const u8) void {
    if (self.owner == owner) c.adw_banner_set_title(self.banner, title);
}

pub fn hide(self: *Progress, owner: *anyopaque) void {
    if (self.owner != owner) return;
    self.owner = null;
    self.on_stop = null;
    c.adw_banner_set_revealed(self.banner, 0);
}

fn onStopClicked(_: *c.AdwBanner, data: ?*anyopaque) callconv(.c) void {
    const self = ui.cast(*Progress, data.?);
    const owner = self.owner orelse return;
    const stop = self.on_stop orelse return;
    stop(owner);
}
