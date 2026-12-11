//! Two versions reviewed side by side: the old one read-only beside the open document,
//! scrolling with it, the changes marked on both. The words are compared on a thread,
//! from the files on disk
const Comparing = @This();

const std = @import("std");
const c = @import("c");
const core = @import("core");
const Document = core.Document;
const Files = Document.Files;
const RectPt = core.geometry.RectPt;
const Layout = core.Layout;
const mupdf = core.mupdf;

const i18n = @import("../i18n.zig");
const tr = i18n.tr;
const ui = @import("../ui.zig");
const cast = ui.cast;
const connect = ui.connect;
const draw = @import("../draw.zig");
const dialogs = @import("../dialogs.zig");
const Window = @import("../Window.zig");
const PagePane = @import("../PagePane.zig");
const Secret = @import("../tools/password.zig").Secret;

pub const Version = Files.CompareVersion;

/// The thread's: the comparison is freed on the main thread
const gpa = std.heap.c_allocator;
/// The line kept level on both sides, as a fraction down the view
const LEVEL = 0.3;

window: ?*Window = null,
/// The old version's file, owned, and its password
old_path: ?[:0]u8 = null,
old_password: Secret = .{},
/// The new version's, as the window opened it
new_path: ?[:0]u8 = null,
new_password: Secret = .{},
/// Start once this file shows in the window
expected: ?[:0]u8 = null,

/// Comparing on a thread
thread: ?std.Thread = null,
ctx: ?*mupdf.Ctx = null,
cancel: std.atomic.Value(bool) = .init(false),
idle: c.guint = 0,
/// Set by the thread
found: ?Files.Comparison = null,
opened: ?*Document = null,
err: ?anyerror = null,

/// Shown
comparison: ?Files.Comparison = null,
old_doc: ?*Document = null,
pane: ?*PagePane = null,
/// The pane with its bar, in the window's split
box: ?*c.GtkWidget = null,
link: ?*c.GtkToggleButton = null,
/// Each version's marks, by page
marks: [2]std.ArrayList(Placed) = .{ .empty, .empty },
selected: ?usize = null,
following: bool = false,

const Placed = struct { page: usize, rect: RectPt, change: usize, caret: bool };

pub fn active(self: *const Comparing) bool {
    return self.comparison != null;
}

pub fn running(self: *const Comparing) bool {
    return self.thread != null;
}

/// Compare `old_path` with the window's document once `new_path` shows in it
pub fn expect(self: *Comparing, w: *Window, old_path: [:0]const u8, old_password: ?[:0]const u8, new_path: [:0]const u8) void {
    self.stop();
    self.window = w;
    self.old_path = w.allocator.dupeSentinel(u8, old_path, 0) catch return;
    if (old_password) |pw| self.old_password.set(pw);
    self.expected = w.allocator.dupeSentinel(u8, new_path, 0) catch return self.stop();
}

/// The window's document closed: stop reviewing it, unless waiting for one to open
pub fn documentClosed(self: *Comparing) void {
    if (self.expected == null) self.stop();
}

/// The window shows a document: start if it's the one expected, else stop reviewing
/// another
pub fn documentShown(self: *Comparing, w: *Window) void {
    const path = w.session.path orelse return self.stop();
    if (self.expected) |e| {
        const is = std.mem.eql(u8, e, path);
        w.allocator.free(e);
        self.expected = null;
        if (is) return self.run(w);
    }
    if (self.new_path) |p| if (!std.mem.eql(u8, p, path)) self.stop();
}

/// Compare `old_path` with the window's document
pub fn start(self: *Comparing, w: *Window, old_path: [:0]const u8, old_password: ?[:0]const u8) void {
    self.stop();
    self.window = w;
    self.old_path = w.allocator.dupeSentinel(u8, old_path, 0) catch return;
    if (old_password) |pw| self.old_password.set(pw);
    self.run(w);
}

fn run(self: *Comparing, w: *Window) void {
    const path = w.session.path orelse return self.stop();
    self.new_path = w.allocator.dupeSentinel(u8, path, 0) catch return self.stop();
    if (w.session.password) |pw| self.new_password.set(pw);
    self.ctx = Files.newContext() orelse return self.failed(error.OutOfMemory);
    self.cancel.store(false, .monotonic);
    self.thread = std.Thread.spawn(.{}, work, .{self}) catch return self.failed(error.OutOfMemory);
    w.progress.show(self, tr("Comparing…"), &onStop);
}

/// On the thread
fn work(self: *Comparing) void {
    defer self.idle = c.g_idle_add_once(&onWorked, self);
    const w = self.window.?;
    const old: Files.Source = .{ .path = self.old_path.?, .password = self.old_password.nonEmpty() };
    const new: Files.Source = .{ .path = self.new_path.?, .password = self.new_password.nonEmpty() };
    self.found = Files.analyze(gpa, self.ctx.?, old, new, &self.cancel) catch |err| {
        self.err = err;
        return;
    };
    if (self.old_doc == null) {
        var err_buf: [256]u8 = @splat(0);
        self.opened = Document.open(w.allocator, w.io, old.path, old.password, &err_buf) catch |err| {
            self.err = err;
            return;
        };
    }
}

fn onStop(data: *anyopaque) void {
    cast(*Comparing, data).stop();
}

fn onWorked(data: ?*anyopaque) callconv(.c) void {
    const self = cast(*Comparing, data.?);
    self.idle = 0;
    const w = self.window.?;
    self.join();
    if (self.err) |err| {
        self.err = null;
        if (err == error.Canceled) return;
        self.stop();
        return w.showToast(switch (err) {
            error.OpenFailed => tr("Couldn't open the PDF"),
            error.NoText => tr("One of the PDFs has no text to compare. Recognize Text first."),
            error.TooDifferent => tr("These PDFs are too different to compare"),
            else => tr("Couldn't compare the PDFs"),
        });
    }
    var found = self.found.?;
    self.found = null;
    if (self.opened) |d| {
        self.old_doc = d;
        self.opened = null;
    }
    if (found.summary().identical()) {
        found.deinit();
        var buf: [512]u8 = undefined;
        // Translators: the old file's name, then the new one's
        const body = i18n.print(&buf, tr("The text of “%s” and “%s” is the same."), .{ ui.basename(self.old_path.?).ptr, ui.basename(self.new_path.?).ptr });
        self.stop();
        return dialogs.showMessage(cast(*c.GtkWidget, w.window), tr("No Differences"), body.ptr);
    }
    if (self.comparison) |*old| old.deinit();
    self.comparison = found;
    self.placeMarks() catch {
        self.stop();
        return w.showToast(tr("Couldn't compare the PDFs"));
    };
    self.show(w) catch {
        self.stop();
        return w.showToast(tr("Couldn't compare the PDFs"));
    };
    self.follow(.new);
}

/// Wait for the thread, keeping what it found
fn join(self: *Comparing) void {
    const t = self.thread orelse return;
    t.join();
    self.thread = null;
    if (self.idle != 0) _ = c.g_source_remove(self.idle);
    self.idle = 0;
    if (self.ctx) |ctx| Document.freeContext(ctx);
    self.ctx = null;
    self.window.?.progress.hide(self);
}

fn failed(self: *Comparing, err: anyerror) void {
    const w = self.window.?;
    self.stop();
    std.log.warn("couldn't compare: {s}", .{@errorName(err)});
    w.showToast(tr("Couldn't compare the PDFs"));
}

/// Stop comparing, and reviewing
pub fn stop(self: *Comparing) void {
    const w = self.window orelse return;
    self.cancel.store(true, .monotonic);
    self.join();
    if (self.found) |*f| f.deinit();
    if (self.opened) |d| d.deinit();
    if (self.box != null) c.gtk_paned_set_start_child(w.compare_split, null);
    if (self.pane) |p| p.destroy();
    if (self.old_doc) |d| d.deinit();
    if (self.comparison) |*cmp| cmp.deinit();
    for (&self.marks) |*m| m.deinit(w.allocator);
    for ([_]?[:0]u8{ self.old_path, self.new_path, self.expected }) |p| if (p) |s| w.allocator.free(s);
    self.old_password.clear();
    self.new_password.clear();
    if (self.box) |box| c.g_object_unref(box);
    self.* = .{};
    Window.queueCanvasDraw(w);
}

/// Each change's words and carets, by page
fn placeMarks(self: *Comparing) !void {
    const w = self.window.?;
    const cmp = &self.comparison.?;
    var words: std.ArrayList(Files.CompareMark) = .empty;
    defer words.deinit(w.allocator);
    for (&self.marks, [2]Version{ .old, .new }) |*list, v| {
        list.clearRetainingCapacity();
        for (0..cmp.count()) |i| {
            words.clearRetainingCapacity();
            try cmp.marks(w.allocator, v, i, &words);
            for (words.items) |m| try list.append(w.allocator, .{ .page = m.page, .rect = m.rect, .change = i, .caret = false });
            if (cmp.caret(v, i)) |m| try list.append(w.allocator, .{ .page = m.page, .rect = m.rect, .change = i, .caret = true });
        }
        std.mem.sort(Placed, list.items, {}, struct {
            fn byPage(_: void, a: Placed, b: Placed) bool {
                return a.page < b.page;
            }
        }.byPage);
    }
}

/// The old version in a pane left of the window's pages, under a bar of its own
fn show(self: *Comparing, w: *Window) !void {
    if (self.pane != null) {
        self.pane.?.queueDraw();
        return Window.queueCanvasDraw(w);
    }
    const pane = try PagePane.create(w.allocator, w.io, self.old_doc.?, w.dark_mode, .{
        .userdata = self,
        .draw_page = drawOld,
        .scrolled = onOldScrolled,
    });
    self.pane = pane;

    const bar = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 6);
    c.gtk_widget_add_css_class(bar, "toolbar");
    const title = c.gtk_label_new(ui.basename(self.old_path.?).ptr);
    c.gtk_label_set_ellipsize(cast(*c.GtkLabel, title), c.PANGO_ELLIPSIZE_MIDDLE);
    c.gtk_widget_set_hexpand(title, 1);
    c.gtk_label_set_xalign(cast(*c.GtkLabel, title), 0);
    c.gtk_widget_add_css_class(title, "heading");
    c.gtk_widget_set_tooltip_text(title, tr("Old version"));
    c.gtk_box_append(cast(*c.GtkBox, bar), title);

    const link = cast(*c.GtkToggleButton, c.gtk_toggle_button_new_with_mnemonic(tr("Scroll _Together")));
    c.gtk_toggle_button_set_active(link, 1);
    c.gtk_widget_add_css_class(cast(*c.GtkWidget, link), "flat");
    connect(link, "toggled", &onLinkToggled, self);
    c.gtk_box_append(cast(*c.GtkBox, bar), cast(*c.GtkWidget, link));
    self.link = link;

    const report = c.gtk_button_new_with_mnemonic(tr("Save _Report…"));
    c.gtk_widget_add_css_class(report, "flat");
    connect(report, "clicked", &onSaveReport, self);
    c.gtk_box_append(cast(*c.GtkBox, bar), report);

    const done = c.gtk_button_new_with_mnemonic(tr("_Done"));
    connect(done, "clicked", &onDone, self);
    c.gtk_box_append(cast(*c.GtkBox, bar), done);

    const box = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 0);
    c.gtk_box_append(cast(*c.GtkBox, box), bar);
    c.gtk_widget_set_vexpand(pane.root, 1);
    c.gtk_box_append(cast(*c.GtkBox, box), pane.root);
    _ = c.g_object_ref_sink(box);
    self.box = box;
    c.gtk_paned_set_start_child(w.compare_split, box);
    const width = c.gtk_widget_get_width(cast(*c.GtkWidget, w.compare_split));
    c.gtk_paned_set_position(w.compare_split, @divTrunc(width * 9, 20));
    Window.queueCanvasDraw(w);
}

fn onLinkToggled(button: *c.GtkToggleButton, data: ?*anyopaque) callconv(.c) void {
    const self = cast(*Comparing, data.?);
    if (c.gtk_toggle_button_get_active(button) != 0) self.follow(.new);
}

fn onSaveReport(_: *c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    const self = cast(*Comparing, data.?);
    const w = self.window.?;
    w.tools.saveComparisonReport(self.old_path.?, self.old_password.nonEmpty(), self.new_path.?, self.new_password.nonEmpty());
}

fn onDone(_: *c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    // Not from its own button's handler, which goes with the pane
    _ = c.g_idle_add_once(&onDoneIdle, data);
}

fn onDoneIdle(data: ?*anyopaque) callconv(.c) void {
    cast(*Comparing, data.?).stop();
}

pub fn setDark(self: *Comparing, dark: bool) void {
    if (self.pane) |p| p.setDark(dark);
}

/// Scroll the other version level with `from`
pub fn follow(self: *Comparing, from: Version) void {
    if (self.following) return;
    const link = self.link orelse return;
    if (c.gtk_toggle_button_get_active(link) == 0) return;
    const cmp = &(self.comparison orelse return);
    const pane = self.pane orelse return;
    const w = self.window.?;
    const at = switch (from) {
        .old => pane.spotAt(LEVEL),
        .new => w.spotAt(LEVEL),
    };
    const to = cmp.follow(from, .{ .page = at.page, .y = at.y_pt }) orelse return;
    self.following = true;
    defer self.following = false;
    switch (from) {
        .old => w.scrollToSpot(to.page, to.y, LEVEL),
        .new => pane.scrollToSpot(to.page, to.y, LEVEL),
    }
}

fn onOldScrolled(data: ?*anyopaque) void {
    cast(*Comparing, data.?).follow(.old);
}

fn drawOld(data: ?*anyopaque, snapshot: draw.Snapshot, page: usize, x: f32, y: f32) void {
    const self = cast(*Comparing, data.?);
    self.drawPage(snapshot, .old, page, x, y, &self.pane.?.layout);
}

/// The changes on `page` of `version`, its top-left drawn at (x, y)
pub fn drawPage(self: *const Comparing, snapshot: draw.Snapshot, version: Version, page: usize, x: f32, y: f32, layout: *const Layout) void {
    const cmp = &(self.comparison orelse return);
    const list = self.marks[@intFromEnum(version)].items;
    var i = std.sort.partitionPoint(Placed, list, page, struct {
        fn before(p: usize, m: Placed) bool {
            return m.page < p;
        }
    }.before);
    while (i < list.len and list[i].page == page) : (i += 1) {
        const m = list[i];
        const r = layout.pageRectToScreen(page, x, y, m.rect, 0);
        const removed = switch (cmp.kind(m.change)) {
            .delete => true,
            .insert => false,
            .replace => version == .old,
        };
        const rgb: [3]f32 = if (removed) .{ 0.88, 0.11, 0.14 } else .{ 0.18, 0.76, 0.49 };
        const selected = self.selected == m.change;
        if (m.caret) {
            draw.rect(snapshot, r.x, r.y, @max(2, r.w), r.h, .{ rgb[0], rgb[1], rgb[2], 0.9 });
            continue;
        }
        draw.rect(snapshot, r.x, r.y, r.w, r.h, .{ rgb[0], rgb[1], rgb[2], if (selected) 0.45 else 0.28 });
        if (selected) draw.rectOutline(snapshot, r.x, r.y, r.w, r.h, 1.5, .{ rgb[0], rgb[1], rgb[2], 1 });
    }
}
