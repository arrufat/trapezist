//! An open document, in a tab of its window: its file, and while another tab is shown,
//! the document itself and where reading was. The shown tab's document is the window's
//! `doc`, with the view it is shown in. A tab with no file yet shows the recent documents,
//! the next one opened opening in it
const Tab = @This();

const std = @import("std");
const c = @import("c");

const Document = @import("core").Document;
const Layout = @import("core").Layout;
const Window = @import("../Window.zig");
const Session = @import("Session.zig");
const JumpHistory = @import("JumpHistory.zig");
const recents = @import("../recents.zig");
const ui = @import("../ui.zig");
const tr = @import("../i18n.zig").tr;

/// The tab view page's child data key holding its Tab
pub const KEY = "tpz-tab";

window: *Window,
/// In the window's tab view once its document opened, or opened as a new tab
page: ?*c.AdwTabPage = null,
/// Its page's child: what the tab showed last, for the tab overview
picture: ?*c.GtkWidget = null,
/// The document while another tab is shown
doc: ?*Document = null,
session: Session = .{},
/// Where reading was, and how, while another tab is shown
parked: ?Parked = null,
/// Its book's text size or typeface changed while another tab was shown
reflow_pending: bool = false,
/// Going, so its page leaving the tab view isn't a move to another window
closing: bool = false,

/// The view of a tab not shown
pub const Parked = struct {
    /// Null for a document opened while another tab was shown: where reading last stopped
    position: ?recents.Position = null,
    zoom_mode: Layout.ZoomMode,
    zoom: f64,
    rotation_deg: i32,
    dual: bool,
    continuous: bool,
    odd_left: bool,
    rtl: bool,
    history: JumpHistory,
    chapter: ?usize = null,

    /// As the window's view is laid out, with `history`
    pub fn of(layout: *const Layout, history: JumpHistory) Parked {
        return .{
            .zoom_mode = layout.zoom_mode,
            .zoom = layout.zoom,
            .rotation_deg = layout.rotation_deg,
            .dual = layout.dual,
            .continuous = layout.continuous,
            .odd_left = layout.odd_left,
            .rtl = layout.rtl,
            .history = history,
        };
    }

    /// Lay the window's view out as it was
    pub fn restore(self: *const Parked, layout: *Layout) void {
        layout.zoom_mode = self.zoom_mode;
        layout.zoom = self.zoom;
        layout.rotation_deg = self.rotation_deg;
        layout.dual = self.dual;
        layout.continuous = self.continuous;
        layout.odd_left = self.odd_left;
        layout.rtl = self.rtl;
    }
};

pub fn create(window: *Window) !*Tab {
    const self = try window.allocator.create(Tab);
    self.* = .{ .window = window };
    return self;
}

/// Frees the document it keeps; the shown tab's is the window's to close first
pub fn destroy(self: *Tab) void {
    const allocator = self.window.allocator;
    self.session.deinit();
    self.dropParked();
    allocator.destroy(self);
}

/// Close the document kept while another tab is shown
pub fn dropParked(self: *Tab) void {
    if (self.doc) |d| d.deinit();
    self.doc = null;
    if (self.parked) |*p| p.history.deinit();
    self.parked = null;
}

/// Shows the recent documents, for the next one opened
pub fn isRecents(self: *const Tab) bool {
    return self.session.path == null and self.doc == null;
}

pub fn isShown(self: *const Tab) bool {
    return self.window.tab == self;
}

/// Its document, shown or not
pub fn document(self: *const Tab) ?*Document {
    return if (self.isShown()) self.window.doc else self.doc;
}

/// Changes not saved, or ink drawn and not yet added
pub fn hasUnsaved(self: *const Tab) bool {
    return self.session.dirty or (self.isShown() and self.window.annotator.ink.hasPoints());
}

/// The file name, for messages
pub fn displayName(self: *const Tab) []const u8 {
    return std.Io.Dir.path.basename(self.session.path orelse return std.mem.span(tr("The document")));
}

/// Its title, else its file name; a leading dot marks unsaved changes, as in the
/// window's title
pub fn title(self: *const Tab, buf: []u8) [:0]const u8 {
    if (self.isRecents()) return std.mem.span(tr("Recent Documents"));
    var meta_buf: [256]u8 = undefined;
    const doc_title = if (self.document()) |d| d.title(&meta_buf) else null;
    const dot = if (self.session.dirty) "• " else "";
    return std.fmt.bufPrintSentinel(buf, "{s}{s}", .{ dot, doc_title orelse self.displayName() }, 0) catch "Trapezist";
}

/// The tab shows its title and, on hover, its file
pub fn updatePage(self: *const Tab) void {
    const page = self.page orelse return;
    var title_buf: [256]u8 = undefined;
    c.adw_tab_page_set_title(page, self.title(&title_buf).ptr);
    var tip_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    const tip = if (self.session.path) |p| std.fmt.bufPrintSentinel(&tip_buf, "{s}", .{p}, 0) catch "" else "";
    // Markup, so a path with an ampersand would break it
    const escaped = c.g_markup_escape_text(tip.ptr, @intCast(tip.len));
    defer c.g_free(escaped);
    c.adw_tab_page_set_tooltip(page, escaped);
    // Found by them too in the tab overview's search, as by its title and file
    var author_buf: [256]u8 = undefined;
    var subject_buf: [256]u8 = undefined;
    var keywords_buf: [256]u8 = undefined;
    const d = self.document();
    const author = if (d) |doc| doc.metadata("info:Author", &author_buf) orelse "" else "";
    const subject = if (d) |doc| doc.metadata("info:Subject", &subject_buf) orelse "" else "";
    const keywords = if (d) |doc| doc.metadata("info:Keywords", &keywords_buf) orelse "" else "";
    var keyword_buf: [780]u8 = undefined;
    const keyword = std.fmt.bufPrintSentinel(&keyword_buf, "{s} {s} {s}", .{ author, subject, keywords }, 0) catch "";
    c.adw_tab_page_set_keyword(page, keyword.ptr);
}

/// The Tab of `page`, in a window's tab view
pub fn of(page: *c.AdwTabPage) *Tab {
    const child = c.adw_tab_page_get_child(page);
    return ui.cast(*Tab, c.g_object_get_data(ui.cast(*c.GObject, child), KEY).?);
}
