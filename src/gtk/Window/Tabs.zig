//! The window's tabs: opening, switching, moving to other windows and closing, asking
//! about unsaved changes. Only the selected tab's document is in the view; the rest are parked.
const Tabs = @This();

const std = @import("std");
const c = @import("c");

const Window = @import("../Window.zig");
const Tab = @import("Tab.zig");
const Viewport = @import("Viewport.zig");
const keymap = @import("../keymap.zig");
const covers = @import("../covers.zig");
const dialogs = @import("../dialogs.zig");
const ui = @import("../ui.zig");
const menus = @import("../menus.zig");
const i18n = @import("../i18n.zig");
const tr = i18n.tr;
const cast = ui.cast;

/// A page per tab, for the bar and the overview; unseen, as the window's view shows the document
view: *c.AdwTabView,
bar: *c.AdwTabBar,
/// Every tab, pictured, over the window
overview: *c.AdwTabOverview,
/// Opens the overview, with how many tabs there are, in place of the bar in narrow windows
button: *c.GtkWidget,
/// The tabs in the view, owned
list: std.ArrayList(*Tab) = .empty,
/// Tabs whose documents are opening, maybe asking for a password first, owned
pending: std.ArrayList(*Tab) = .empty,
/// The page closing once its unsaved changes are settled
closing_page: ?*c.AdwTabPage = null,
/// The closing request came from Back on a tab opened from the start page
closing_to_start: bool = false,
/// The window is closing, asking first about unsaved changes
closing_window: bool = false,
/// The tabs asked about as the window closes, in the prompt's order
unsaved: std.ArrayList(*Tab) = .empty,
/// The user chose to close the window despite unsaved changes
force_close: bool = false,
/// Asks the session to hold off logging out while a tab has unsaved changes
inhibit_cookie: c.guint = 0,
/// The window's frame when the shown tab was shown; it can be pictured once drawn after
shown_frame: i64 = 0,
/// The tab menu's actions, on the tab it was opened on
menu_actions: ?*c.GActionMap = null,
menu_page: ?*c.AdwTabPage = null,

fn window(self: *Tabs) *Window {
    return @alignCast(@fieldParentPtr("tabs", self));
}

/// The bar shows with two tabs or more
pub fn create() Tabs {
    const view = cast(*c.AdwTabView, c.adw_tab_view_new());
    // Mapped but unseen, for the overview to grow from it and picture the pages
    c.gtk_widget_set_opacity(cast(*c.GtkWidget, view), 0);
    c.gtk_widget_set_can_target(cast(*c.GtkWidget, view), 0);
    c.gtk_widget_set_focusable(cast(*c.GtkWidget, view), 0);
    c.adw_tab_view_set_shortcuts(view, c.ADW_TAB_VIEW_SHORTCUT_NONE);
    const bar = cast(*c.AdwTabBar, c.adw_tab_bar_new());
    c.adw_tab_bar_set_view(bar, view);
    c.adw_tab_bar_set_autohide(bar, 1);
    const overview = cast(*c.AdwTabOverview, c.adw_tab_overview_new());
    c.adw_tab_overview_set_view(overview, view);
    c.adw_tab_overview_set_enable_new_tab(overview, 1);
    const button = c.adw_tab_button_new();
    c.adw_tab_button_set_view(cast(*c.AdwTabButton, button), view);
    c.gtk_actionable_set_action_name(cast(*c.GtkActionable, button), "win.tab-overview");
    c.gtk_widget_set_tooltip_text(button, tr("Show All Tabs"));
    c.gtk_widget_set_visible(button, 0);
    return .{ .view = view, .bar = bar, .overview = overview, .button = button };
}

/// Once `self` is where it stays
pub fn connect(self: *Tabs) void {
    const w = self.window();
    ui.connect(self.view, "notify::selected-page", &onSelectedPage, self);
    ui.connect(self.view, "close-page", &onClosePage, self);
    ui.connect(self.view, "page-attached", &onPageAttached, self);
    ui.connect(self.view, "page-detached", &onPageDetached, self);
    ui.connect(self.view, "create-window", &onCreateWindow, self);
    ui.connect(w.progress.widget(), "notify::visible", &onBusyChanged, self);
    ui.connect(self.overview, "create-tab", &onOverviewCreateTab, self);
    ui.connect(self.overview, "notify::open", &onOverviewOpen, self);
    self.setUpMenu();
    self.syncActions();
}

/// The menu each tab has on right click
const menu_items = .{
    .{ "move-left", menuMoveLeft },
    .{ "move-right", menuMoveRight },
    .{ "move-to-window", menuMoveToWindow },
    .{ "close", menuClose },
};

fn setUpMenu(self: *Tabs) void {
    const menu = c.g_menu_new().?;
    defer c.g_object_unref(menu);
    const moves = c.g_menu_new().?;
    defer c.g_object_unref(moves);
    c.g_menu_append(moves, tr("Move _Left"), "tab.move-left");
    c.g_menu_append(moves, tr("Move _Right"), "tab.move-right");
    c.g_menu_append(moves, tr("Move to New _Window"), "tab.move-to-window");
    c.g_menu_append_section(menu, null, cast(*c.GMenuModel, moves));
    const closes = c.g_menu_new().?;
    defer c.g_object_unref(closes);
    c.g_menu_append(closes, tr("_Close"), "tab.close");
    c.g_menu_append_section(menu, null, cast(*c.GMenuModel, closes));
    c.adw_tab_view_set_menu_model(self.view, cast(*c.GMenuModel, menu));

    const group = c.g_simple_action_group_new().?;
    defer c.g_object_unref(group);
    inline for (menu_items) |a| {
        const Handler = struct {
            fn onMenuPage(tabs: *Tabs) void {
                if (tabs.menu_page) |page| a[1](tabs, page);
            }
        };
        menus.addAction(cast(*c.GActionMap, group), a[0], Tabs, self, Handler.onMenuPage);
    }
    c.gtk_widget_insert_action_group(cast(*c.GtkWidget, self.window().window), "tab", cast(*c.GActionGroup, group));
    self.menu_actions = cast(*c.GActionMap, group);
    ui.connect(self.view, "setup-menu", &onSetupMenu, self);
}

/// The menu opens on `page`, or closed with null
fn onSetupMenu(view: *c.AdwTabView, page: ?*c.AdwTabPage, userdata: ?*anyopaque) callconv(.c) void {
    const self: *Tabs = cast(*Tabs, userdata orelse return);
    // Kept once closed, as its action runs after
    const p = page orelse return;
    self.menu_page = p;
    const map = self.menu_actions orelse return;
    const n = c.adw_tab_view_get_n_pages(view);
    const at = c.adw_tab_view_get_page_position(view, p);
    ui.setActionEnabled(map, "move-left", at > 0);
    ui.setActionEnabled(map, "move-right", at < n - 1);
    ui.setActionEnabled(map, "move-to-window", n > 1);
}

fn menuMoveLeft(self: *Tabs, page: *c.AdwTabPage) void {
    _ = c.adw_tab_view_reorder_backward(self.view, page);
}

fn menuMoveRight(self: *Tabs, page: *c.AdwTabPage) void {
    _ = c.adw_tab_view_reorder_forward(self.view, page);
}

fn menuMoveToWindow(self: *Tabs, page: *c.AdwTabPage) void {
    self.moveToNewWindow(page);
}

fn menuClose(self: *Tabs, page: *c.AdwTabPage) void {
    c.adw_tab_view_close_page(self.view, page);
}

/// The window closed: every tab goes with its document; the shown one's is the window's to close
pub fn deinit(self: *Tabs) void {
    const w = self.window();
    const allocator = w.allocator;
    // Out of the lists first, as a tab going looks at the others for unsaved changes
    var list = self.list;
    self.list = .empty;
    defer list.deinit(allocator);
    var pending = self.pending;
    self.pending = .empty;
    defer pending.deinit(allocator);
    for (list.items) |t| if (t != w.tab) t.destroy();
    for (pending.items) |t| if (t != w.tab) t.destroy();
    w.tab.destroy();
    self.unsaved.deinit(allocator);
    if (self.inhibit_cookie != 0) if (c.g_application_get_default()) |app| {
        c.gtk_application_uninhibit(cast(*c.GtkApplication, app), self.inhibit_cookie);
    };
    self.inhibit_cookie = 0;
}

/// True while the progress button is visible; prevents switching tabs mid-operation.
fn busy(self: *Tabs) bool {
    return c.gtk_widget_get_visible(self.window().progress.widget()) != 0;
}

fn onBusyChanged(_: *c.GtkWidget, _: ?*c.GParamSpec, userdata: ?*anyopaque) callconv(.c) void {
    const self: *Tabs = cast(*Tabs, userdata orelse return);
    const busy_now = self.busy();
    c.gtk_widget_set_sensitive(cast(*c.GtkWidget, self.bar), @intFromBool(!busy_now));
}

/// Open the initial document of a newly created window asynchronously.
pub fn openInitialAsync(self: *Tabs, path: [:0]const u8) void {
    self.window().tab.session.openAsyncInitial(path);
}

fn addBackgroundTab(self: *Tabs) ?*Tab {
    const w = self.window();
    const tab = Tab.create(w) catch return null;
    tab.background = true;
    self.pending.append(w.allocator, tab) catch {
        tab.destroy();
        return null;
    };
    return tab;
}

/// Open `path` in a new background tab asynchronously without blocking the main thread.
pub fn openBackgroundAsync(self: *Tabs, path: [:0]const u8) void {
    const w = self.window();
    if (find(path) != null) return;
    if (w.tab.session.isOpening(path)) return;
    for (self.pending.items) |t| if (t.session.isOpening(path)) return;
    const tab = self.addBackgroundTab() orelse return;
    tab.session.openAsyncInitial(path);
}

/// Open `path` in a new tab, or show the one it's open in, in any window; then run `then`
pub fn open(self: *Tabs, path: [:0]const u8, then: keymap.Action) void {
    self.openWithOrigin(path, then, false);
}

/// Open `path` from the start page so Back returns to the collection or recents once jump history is empty.
pub fn openFromStart(self: *Tabs, path: [:0]const u8, then: keymap.Action) void {
    self.openWithOrigin(path, then, true);
}

fn openWithOrigin(self: *Tabs, path: [:0]const u8, then: keymap.Action, from_start: bool) void {
    if (find(path)) |tab| {
        const tw = tab.window;
        const w = self.window();
        const recents_page = if (w.doc == null and w.tab.isRecents() and self.pageCount() > 1) w.tab.page else null;
        tw.tabs.select(tab);
        if (recents_page) |p| c.adw_tab_view_close_page(self.view, p);
        c.gtk_window_present(cast(*c.GtkWindow, tw.window));
        if (then != .none and tab.isShown()) tw.executeAction(then);
        return;
    }
    const w = self.window();
    if (w.doc == null and w.tab.isRecents() and w.tab.session.pending_pw_path == null and w.tab.session.opening == null) {
        w.tab.from_start = from_start;
        return w.tab.session.openThen(path, then);
    }
    const tab = Tab.create(w) catch return;
    tab.from_start = from_start;
    self.pending.append(w.allocator, tab) catch return tab.destroy();
    tab.session.openThen(path, then);
}

/// Open `path` in a background tab without switching away from the current tab.
pub fn openInBackground(self: *Tabs, path: [:0]const u8) void {
    const w = self.window();
    if (find(path)) |tab| {
        if (tab.window == w) w.showToast(tr("Already open in a tab"));
        return;
    }
    const tab = self.addBackgroundTab() orelse return;
    tab.session.openThen(path, .none);
}

fn openGFile(self: *Tabs, file: *c.GFile) bool {
    const path_ptr = c.g_file_get_path(file) orelse return false;
    defer c.g_free(path_ptr);
    self.open(std.mem.span(path_ptr), .none);
    return true;
}

fn openChosen(self: *Tabs, path: [:0]const u8) void {
    self.open(path, .none);
}

pub fn showOpenDialog(self: *Tabs) void {
    const w = self.window();
    dialogs.showOpenDialog(cast(*c.GtkWindow, w.window), dialogs.fileDialog(tr("Open Document"), .documents), Tabs, self, openChosen);
}

pub fn onFileDrop(target: *c.GtkDropTarget, value: *const c.GValue, _: f64, _: f64, userdata: ?*anyopaque) callconv(.c) c.gboolean {
    const self: *Tabs = cast(*Tabs, userdata orelse return 0);
    // Ignore images dragged out of a document
    if (c.gtk_drop_target_get_current_drop(target)) |drop| {
        if (c.gdk_drop_get_drag(drop) != null) return 0;
    }
    const obj = c.g_value_get_object(value) orelse return 0;
    return @intFromBool(self.openGFile(cast(*c.GFile, obj)));
}

/// The tab `path` is open in, in any window
pub fn findOpen(_: *const Tabs, path: []const u8) ?*Tab {
    return find(path);
}

/// The tab `path` is open in, in any window
pub fn find(path: []const u8) ?*Tab {
    var found: ?*Tab = null;
    Window.forEachWindowCtx(&found, struct {
        fn check(out: *?*Tab, w: *Window, p: []const u8) void {
            if (out.* != null) return;
            for (w.tabs.list.items) |t| {
                const tp = t.session.path orelse continue;
                if (std.mem.eql(u8, tp, p)) {
                    out.* = t;
                    return;
                }
            }
        }
    }.check, path);
    return found;
}

/// `tab`'s document opened: it gets a page in the view, and is shown unless work goes on;
/// whether it is
pub fn attach(self: *Tabs, tab: *Tab) bool {
    const w = self.window();
    if (std.mem.findScalar(*Tab, self.pending.items, tab)) |i| _ = self.pending.swapRemove(i);
    const background = tab.background;
    tab.background = false;
    // Give the current tab a page first so the tab bar reveals with the new background tab.
    if (background and w.tab.page == null) self.addPage(w.tab);
    const show = !background and (tab == w.tab or !self.busy());
    if (show and tab != w.tab) self.switchTo(tab, false);
    if (tab.page == null) self.addPage(tab);
    if (show and tab.page != null) c.adw_tab_view_set_selected_page(self.view, tab.page);
    return show;
}

/// `tab` in the view, after the shown tab, as browsers open links
fn addPage(self: *Tabs, tab: *Tab) void {
    const w = self.window();
    self.list.ensureUnusedCapacity(w.allocator, 1) catch return;
    self.list.appendAssumeCapacity(tab);
    const child = c.adw_bin_new();
    c.g_object_set_data(cast(*c.GObject, child), Tab.KEY, tab);
    const picture = c.gtk_picture_new();
    // Whole: the start page's picture of a page, for a tab not shown yet, is narrower
    c.gtk_picture_set_content_fit(cast(*c.GtkPicture, picture), c.GTK_CONTENT_FIT_CONTAIN);
    c.gtk_picture_set_can_shrink(cast(*c.GtkPicture, picture), 1);
    c.adw_bin_set_child(cast(*c.AdwBin, child), picture);
    tab.picture = picture;
    const at = if (w.tab.page) |p| c.adw_tab_view_get_page_position(self.view, p) + 1 else self.pageCount();
    tab.page = c.adw_tab_view_insert(self.view, child, at);
    tab.updatePage();
}

fn pageCount(self: *Tabs) c_int {
    return c.adw_tab_view_get_n_pages(self.view);
}

fn findHomeTab(self: *const Tabs, exclude: ?*const Tab) ?*Tab {
    for (self.list.items) |tab| {
        if (tab == exclude) continue;
        if (tab.isRecents() and tab.document() == null and tab.page != null) return tab;
    }
    return null;
}

/// Show an open start-page tab if there is one, otherwise open a new one.
pub fn showHome(self: *Tabs) void {
    if (self.busy()) return;
    if (self.findHomeTab(null)) |tab| {
        self.select(tab);
        return;
    }
    self.newTab();
}

/// A tab showing the recent documents, for the next one opened
pub fn newTab(self: *Tabs) void {
    const w = self.window();
    if (self.busy()) return;
    if (w.tab.page == null) self.addPage(w.tab);
    const tab = Tab.create(w) catch return;
    self.addPage(tab);
    c.adw_tab_view_set_selected_page(self.view, tab.page);
}

/// Every tab, pictured, to pick one or close some
pub fn showOverview(self: *Tabs) void {
    if (self.busy() or self.pageCount() == 0) return;
    self.capture(self.window().tab);
    for (self.list.items) |t| pictureKept(t);
    // GTK draws nothing at no opacity, so the pages wouldn't be pictured
    c.gtk_widget_set_opacity(cast(*c.GtkWidget, self.view), 1);
    c.adw_tab_view_invalidate_thumbnails(self.view);
    c.adw_tab_overview_set_open(self.overview, 1);
}

/// Closing, the pictures are taken: the window's view shows the tab picked
fn onOverviewOpen(overview: *c.AdwTabOverview, _: ?*c.GParamSpec, userdata: ?*anyopaque) callconv(.c) void {
    const self: *Tabs = cast(*Tabs, userdata orelse return);
    if (c.adw_tab_overview_get_open(overview) == 0) c.gtk_widget_set_opacity(cast(*c.GtkWidget, self.view), 0);
}

fn onOverviewCreateTab(_: *c.AdwTabOverview, userdata: ?*anyopaque) callconv(.c) ?*c.AdwTabPage {
    const self: *Tabs = cast(*Tabs, userdata orelse return null);
    self.newTab();
    return self.window().tab.page orelse c.adw_tab_view_get_selected_page(self.view);
}

/// The window's frame count, 0 till it draws
fn frame(self: *Tabs) i64 {
    const clock = c.gtk_widget_get_frame_clock(cast(*c.GtkWidget, self.window().stack)) orelse return 0;
    return c.gdk_frame_clock_get_frame_counter(clock);
}

/// A tab not shown yet shows the start page's picture of where reading stopped, else its cover
fn pictureKept(tab: *Tab) void {
    const pic = cast(*c.GtkPicture, tab.picture orelse return);
    if (c.gtk_picture_get_paintable(pic) != null) return;
    const path = tab.session.path orelse return;
    const texture = covers.load(path, .page) orelse covers.load(path, .cover) orelse return;
    defer c.g_object_unref(texture);
    c.gtk_picture_set_paintable(pic, cast(*c.GdkPaintable, texture));
}

/// What the window shows of the shown tab, `tab`, for the overview
fn capture(self: *Tabs, tab: *Tab) void {
    const w = self.window();
    const pic = tab.picture orelse return;
    // Not drawn yet, as tabs opening with the window: it would be pictured blank
    if (self.frame() <= self.shown_frame) return;
    const stack_w = cast(*c.GtkWidget, w.stack);
    const vw = c.gtk_widget_get_width(stack_w);
    const vh = c.gtk_widget_get_height(stack_w);
    if (vw <= 0 or vh <= 0) return;
    const live = c.gtk_widget_paintable_new(stack_w);
    defer c.g_object_unref(live);
    if (c.gtk_widget_get_native(stack_w)) |native| if (c.gtk_native_get_renderer(native)) |renderer| {
        const max_side: f64 = 400.0;
        const scale = @min(1.0, max_side / @as(f64, @floatFromInt(@max(vw, vh))));
        const tw: f64 = @max(1.0, @round(@as(f64, @floatFromInt(vw)) * scale));
        const th: f64 = @max(1.0, @round(@as(f64, @floatFromInt(vh)) * scale));
        const snap = c.gtk_snapshot_new().?;
        c.gdk_paintable_snapshot(live, snap, tw, th);
        if (c.gtk_snapshot_free_to_node(snap)) |node| {
            defer c.gsk_render_node_unref(node);
            const vp: c.graphene_rect_t = .{ .origin = .{ .x = 0, .y = 0 }, .size = .{ .width = @floatCast(tw), .height = @floatCast(th) } };
            if (c.gsk_renderer_render_texture(renderer, node, &vp)) |tex| {
                defer c.g_object_unref(tex);
                c.gtk_picture_set_paintable(cast(*c.GtkPicture, pic), cast(*c.GdkPaintable, tex));
                return;
            }
        }
    };
    const image = c.gdk_paintable_get_current_image(live);
    defer c.g_object_unref(image);
    c.gtk_picture_set_paintable(cast(*c.GtkPicture, pic), image);
}

/// `tab` won't open after all
pub fn dropPending(self: *Tabs, tab: *Tab) void {
    const i = std.mem.findScalar(*Tab, self.pending.items, tab) orelse return;
    _ = self.pending.swapRemove(i);
    tab.destroy();
}

pub const Direction = enum { prev, next };

/// Show the tab before or after the shown one, round from the ends
pub fn step(self: *Tabs, dir: Direction) void {
    self.stepBy(if (dir == .next) 1 else -1);
}

/// Show the tab `delta` places from the shown one, round from the ends
pub fn stepBy(self: *Tabs, delta: isize) void {
    if (self.busy()) return;
    const n = self.pageCount();
    const page = self.window().tab.page orelse return;
    if (n < 2) return;
    const at = c.adw_tab_view_get_page_position(self.view, page);
    self.selectIndex(@intCast(@mod(at + delta, n)));
}

/// Move the shown tab a place before or after
pub fn move(self: *Tabs, dir: Direction) void {
    const page = self.window().tab.page orelse return;
    _ = switch (dir) {
        .prev => c.adw_tab_view_reorder_backward(self.view, page),
        .next => c.adw_tab_view_reorder_forward(self.view, page),
    };
}

/// Select the tab at 0-based `index`, if it exists.
pub fn selectIndex(self: *Tabs, index: usize) void {
    if (self.busy()) return;
    if (index >= self.pageCount()) return;
    c.adw_tab_view_set_selected_page(self.view, c.adw_tab_view_get_nth_page(self.view, @intCast(index)));
}

/// Select the last tab, if any.
pub fn selectLast(self: *Tabs) void {
    const n = self.pageCount();
    if (n > 0) self.selectIndex(@intCast(n - 1));
}

fn select(self: *Tabs, tab: *Tab) void {
    if (tab.page) |p| c.adw_tab_view_set_selected_page(self.view, p);
}

/// Show `tab` in place of the shown one, which stays in its tab; `do_unpark` if `tab` is parked
fn switchTo(self: *Tabs, tab: *Tab, do_unpark: bool) void {
    const w = self.window();
    const old = w.tab;
    if (old == tab) return;
    self.capture(old);
    self.shown_frame = self.frame();
    self.park();
    w.tab = tab;
    if (old.page == null and std.mem.findScalar(*Tab, self.pending.items, old) == null) {
        if (old.session.pending_pw_path != null)
            self.pending.append(w.allocator, old) catch old.destroy()
        else
            old.destroy();
    }
    if (do_unpark) self.unpark();
}

/// Keep the shown document in its tab, with where reading is, out of the view
fn park(self: *Tabs) void {
    const w = self.window();
    if (w.doc == null) return;
    w.annotator.finishPending();
    w.comparing.stop();
    w.leaveDocumentModes();
    w.savePosition();
    var parked: Tab.Parked = .of(&w.layout, w.history);
    parked.position = w.readingPosition();
    w.history = .init(w.allocator);
    const tab = w.tab;
    tab.doc = w.detachDocument(true);
    if (tab.doc) |d| d.shrinkMemory();
    tab.parked = parked;
    ui.trimHeap();
}

/// Show the shown tab's document, kept in it while another tab was shown
fn unpark(self: *Tabs) void {
    const w = self.window();
    const tab = w.tab;
    if (tab.picture) |pic| c.gtk_picture_set_paintable(cast(*c.GtkPicture, pic), null);
    const doc = tab.doc orelse {
        if (tab.isRecents()) w.showStart(null, null, null);
        return;
    };
    tab.doc = null;
    const parked = tab.parked;
    tab.parked = null;
    if (parked) |p| {
        p.restore(&w.layout);
        w.history.deinit();
        w.history = p.history;
    }
    w.syncLayoutToggles();
    w.showDocument(doc, .{ .switched = if (parked) |p| p.position else null });
    tab.session.setDirty(tab.session.dirty);
    if (tab.reflow_pending) {
        tab.reflow_pending = false;
        tab.session.reflow();
    }
}

fn onSelectedPage(view: *c.AdwTabView, _: ?*c.GParamSpec, userdata: ?*anyopaque) callconv(.c) void {
    const self: *Tabs = cast(*Tabs, userdata orelse return);
    const w = self.window();
    const page = c.adw_tab_view_get_selected_page(view) orelse {
        if (w.doc != null) self.toStart();
        return;
    };
    const tab = Tab.of(page);
    if (tab == w.tab) return;
    if (self.busy() and w.tab.page != null and w.doc != null) {
        c.adw_tab_view_set_selected_page(view, w.tab.page);
        return;
    }
    self.adopt(tab, page);
    self.switchTo(tab, true);
}

/// Back to the start page, the shown document kept in its tab, which went elsewhere
fn toStart(self: *Tabs) void {
    const w = self.window();
    self.park();
    const empty = Tab.create(w) catch return;
    w.tab = empty;
    w.showStart(null, null, null);
}

/// `tab`, dragged here from another window, is this window's now
fn adopt(self: *Tabs, tab: *Tab, page: *c.AdwTabPage) void {
    const w = self.window();
    if (tab.window == w) return;
    self.list.ensureUnusedCapacity(w.allocator, 1) catch return;
    tab.window = w;
    tab.page = page;
    self.list.appendAssumeCapacity(tab);
    self.syncInhibit();
}

fn onPageAttached(_: *c.AdwTabView, page: *c.AdwTabPage, _: c_int, userdata: ?*anyopaque) callconv(.c) void {
    const self: *Tabs = cast(*Tabs, userdata orelse return);
    self.adopt(Tab.of(page), page);
    self.syncActions();
}

/// All the tabs are shown with some
fn syncActions(self: *Tabs) void {
    ui.setActionEnabled(cast(*c.GActionMap, self.window().window), "tab-overview", self.pageCount() > 0);
}

/// Closed or dragged to another window, its document parked by then
fn onPageDetached(_: *c.AdwTabView, page: *c.AdwTabPage, _: c_int, userdata: ?*anyopaque) callconv(.c) void {
    const self: *Tabs = cast(*Tabs, userdata orelse return);
    if (self.menu_page == page) self.menu_page = null;
    const tab = Tab.of(page);
    if (std.mem.findScalar(*Tab, self.list.items, tab)) |i| _ = self.list.orderedRemove(i);
    self.syncActions();
    if (tab.closing) return;
    if (tab == self.window().tab) {
        const next = if (c.adw_tab_view_get_selected_page(self.view)) |p| Tab.of(p) else tab;
        if (next != tab) self.switchTo(next, true) else self.toStart();
    }
    self.syncInhibit();
}

fn moveToNewWindow(self: *Tabs, page: *c.AdwTabPage) void {
    if (c.adw_tab_view_get_n_pages(self.view) < 2) return;
    const new = self.newWindow() orelse return;
    c.adw_tab_view_transfer_page(self.view, page, new.tabs.view, 0);
    c.gtk_window_present(cast(*c.GtkWindow, new.window));
}

/// Hidden, for `Window.reveal`
pub fn newWindow(self: *Tabs) ?*Window {
    const w = self.window();
    const app = c.gtk_window_get_application(cast(*c.GtkWindow, w.window));
    return Window.create(w.allocator, w.io, cast(*c.AdwApplication, app)) catch null;
}

/// A window of its own, for the recent documents
pub fn openWindow(self: *Tabs) void {
    const new = self.newWindow() orelse return;
    new.reveal();
}

/// A tab dropped outside the windows opens in a window of its own
fn onCreateWindow(_: *c.AdwTabView, userdata: ?*anyopaque) callconv(.c) ?*c.AdwTabView {
    const self: *Tabs = cast(*Tabs, userdata orelse return null);
    const new = self.newWindow() orelse return null;
    c.gtk_window_present(cast(*c.GtkWindow, new.window));
    return new.tabs.view;
}

/// Close the shown tab, asking first about unsaved changes; without one, the window
pub fn closeShown(self: *Tabs) void {
    const w = self.window();
    const page = w.tab.page orelse return c.gtk_window_close(cast(*c.GtkWindow, w.window));
    c.adw_tab_view_close_page(self.view, page);
}

/// Close the shown tab and return to the start page, asking first about unsaved changes.
pub fn closeShownToStart(self: *Tabs) void {
    const w = self.window();
    if (self.busy() or self.closing_page != null or self.closing_window) return;
    const page = w.tab.page orelse return w.backToStart();
    self.closing_to_start = true;
    c.adw_tab_view_close_page(self.view, page);
}

fn onClosePage(view: *c.AdwTabView, page: *c.AdwTabPage, userdata: ?*anyopaque) callconv(.c) c.gboolean {
    const self: *Tabs = cast(*Tabs, userdata orelse return 0);
    const w = self.window();
    if (self.closing_page != null or self.closing_window) {
        self.closing_to_start = false;
        c.adw_tab_view_close_page_finish(view, page, 0);
        return 1;
    }
    const tab = Tab.of(page);
    if (tab.isShown()) w.annotator.finishInlineText();
    if (tab.hasUnsaved()) {
        self.closing_page = page;
        const doc: dialogs.UnsavedDocument = .{ .name = tab.displayName(), .path = tab.session.path };
        dialogs.promptUnsavedChanges(cast(*c.GtkWidget, w.window), &.{doc}, Tabs, self, onCloseChoice);
        return 1;
    }
    const to_start = self.closing_to_start;
    self.closing_to_start = false;
    if (to_start) self.finishCloseToStart(page) else self.finishClose(page);
    return 1;
}

fn onCloseChoice(self: *Tabs, choice: dialogs.UnsavedChoice, saving: []const bool) void {
    const page = self.closing_page orelse return;
    const to_start = self.closing_to_start;
    self.closing_page = null;
    self.closing_to_start = false;
    const tab = Tab.of(page);
    switch (choice) {
        .cancel => return c.adw_tab_view_close_page_finish(self.view, page, 0),
        .discard => {},
        .save => if (saving.len > 0 and saving[0]) {
            tab.session.save();
            if (tab.session.dirty) return c.adw_tab_view_close_page_finish(self.view, page, 0);
        },
    }
    if (to_start) self.finishCloseToStart(page) else self.finishClose(page);
}

/// Close `page` and return to the start page: reuse an open home tab, or turn this tab back into one.
fn finishCloseToStart(self: *Tabs, page: *c.AdwTabPage) void {
    if (c.adw_tab_view_get_n_pages(self.view) == 1) return self.finishClose(page);
    const w = self.window();
    const tab = Tab.of(page);
    if (self.findHomeTab(tab)) |home| {
        var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const path: ?[]const u8 = if (tab.session.path) |p| blk: {
            @memcpy(path_buf[0..p.len], p);
            break :blk path_buf[0..p.len];
        } else null;
        if (self.menu_page == page) self.menu_page = null;
        tab.closing = true;
        if (tab.isShown()) {
            const zoom_from = w.page_zoom.pageInView();
            const zoom_texture = if (zoom_from != null and path != null) Viewport.pageInViewTexture(w) else null;
            w.closeDocument(true);
            self.shown_frame = self.frame();
            w.tab = home;
            if (home.picture) |pic| c.gtk_picture_set_paintable(cast(*c.GtkPicture, pic), null);
            self.select(home);
            w.showStart(path, zoom_texture, zoom_from);
        }
        tab.page = null;
        c.adw_tab_view_close_page_finish(self.view, page, 1);
        tab.destroy();
        return self.syncInhibit();
    }
    // No other home tab is open: turn this tab back into the start page in place.
    w.backToStart();
    if (tab.picture) |pic| c.gtk_picture_set_paintable(cast(*c.GtkPicture, pic), null);
    tab.updatePage();
    c.adw_tab_view_close_page_finish(self.view, page, 0);
    self.syncInhibit();
}

/// `page` goes with its document; the last one's goes back to the start page
fn finishClose(self: *Tabs, page: *c.AdwTabPage) void {
    const w = self.window();
    if (self.menu_page == page) self.menu_page = null;
    const tab = Tab.of(page);
    tab.closing = true;
    if (c.adw_tab_view_get_n_pages(self.view) == 1) {
        w.backToStart();
        tab.page = null;
        c.adw_tab_view_close_page_finish(self.view, page, 1);
        tab.closing = false;
        return self.syncInhibit();
    }
    if (tab.isShown()) {
        w.closeDocument(true);
        if (c.adw_tab_view_select_next_page(self.view) == 0) _ = c.adw_tab_view_select_previous_page(self.view);
    }
    tab.page = null;
    c.adw_tab_view_close_page_finish(self.view, page, 1);
    tab.destroy();
    self.syncInhibit();
}

/// Asks first about the tabs with unsaved changes, all at once
pub fn onCloseRequest(_: *c.GtkWindow, userdata: ?*anyopaque) callconv(.c) c.gboolean {
    const self: *Tabs = cast(*Tabs, userdata orelse return 0);
    const w = self.window();
    // While the window is whole: its teardown loses the scroll position
    defer w.savePosition();
    if (self.force_close) return self.letGo();
    if (self.closing_window or self.closing_page != null) return 1;
    w.annotator.finishInlineText();
    self.unsaved.clearRetainingCapacity();
    var docs: std.ArrayList(dialogs.UnsavedDocument) = .empty;
    defer docs.deinit(w.allocator);
    const n: usize = @intCast(c.adw_tab_view_get_n_pages(self.view));
    for (0..n) |i| {
        const tab = Tab.of(c.adw_tab_view_get_nth_page(self.view, @intCast(i)).?);
        if (!tab.hasUnsaved()) continue;
        self.unsaved.append(w.allocator, tab) catch return 0;
        docs.append(w.allocator, .{ .name = tab.displayName(), .path = tab.session.path }) catch return 0;
    }
    if (docs.items.len == 0) return self.letGo();
    self.closing_window = true;
    dialogs.promptUnsavedChanges(cast(*c.GtkWidget, w.window), docs.items, Tabs, self, onWindowCloseChoice);
    return 1;
}

fn onWindowCloseChoice(self: *Tabs, choice: dialogs.UnsavedChoice, saving: []const bool) void {
    self.closing_window = false;
    const w = self.window();
    switch (choice) {
        .cancel => return,
        .discard => {},
        .save => for (self.unsaved.items, 0..) |tab, i| {
            if (i >= saving.len or !saving[i]) continue;
            tab.session.save();
            if (tab.session.dirty) return self.select(tab);
        },
    }
    self.force_close = true;
    c.gtk_window_close(cast(*c.GtkWindow, w.window));
}

/// The window closes, before its teardown takes the pages out of the view, which isn't a
/// tab closing or leaving. False, to let it close
fn letGo(self: *Tabs) c.gboolean {
    self.disconnect();
    return 0;
}

fn disconnect(self: *Tabs) void {
    _ = c.g_signal_handlers_disconnect_matched(self.view, c.G_SIGNAL_MATCH_DATA, 0, 0, null, null, self);
    _ = c.g_signal_handlers_disconnect_matched(self.overview, c.G_SIGNAL_MATCH_DATA, 0, 0, null, null, self);
    _ = c.g_signal_handlers_disconnect_matched(self.window().progress.widget(), c.G_SIGNAL_MATCH_DATA, 0, 0, null, null, self);
}

/// Logging out, the desktop names the window with unsaved changes; closing it still asks
pub fn syncInhibit(self: *Tabs) void {
    const w = self.window();
    const app = cast(*c.GtkApplication, c.g_application_get_default() orelse return);
    var dirty = w.tab.session.dirty;
    for (self.list.items) |t| dirty = dirty or t.session.dirty;
    if (dirty and self.inhibit_cookie == 0) {
        self.inhibit_cookie = c.gtk_application_inhibit(app, cast(*c.GtkWindow, w.window), c.GTK_APPLICATION_INHIBIT_LOGOUT, tr("There are unsaved changes"));
    } else if (!dirty and self.inhibit_cookie != 0) {
        c.gtk_application_uninhibit(app, self.inhibit_cookie);
        self.inhibit_cookie = 0;
    }
}
