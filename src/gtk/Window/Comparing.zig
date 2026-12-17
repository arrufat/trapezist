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
const Sidebar = @import("../Sidebar.zig");
const Secret = @import("../tools/password.zig").Secret;
const Tools = @import("Tools.zig");

const Version = Files.CompareVersion;

/// The thread's: the comparison is freed on the main thread
const gpa = std.heap.c_allocator;
/// The line kept level on both sides, as a fraction down the view
const LEVEL = 0.3;

/// The old version's file, owned, and its password
old_path: ?[:0]u8 = null,
old_password: Secret = .{},
/// The new version's, as the window opened it
new_path: ?[:0]u8 = null,
new_password: Secret = .{},
/// Start once this file shows in the window
expected: ?[:0]u8 = null,

/// Comparing on a thread
job: Job = .{},

/// Shown
comparison: ?Files.Comparison = null,
old_doc: ?*Document = null,
pane: ?*PagePane = null,
/// The old version's pages with its label over them, left of the new version's
old_side: ?*c.GtkWidget = null,
/// Over the new version's pages
new_label: ?*c.GtkWidget = null,
/// Each version's marks, by page
marks: [2]std.ArrayList(Placed) = .{ .empty, .empty },
selected: ?usize = null,
following: bool = false,
/// Watches the old version, to compare again when it changes
old_monitor: ?*dialogs.FileMonitor = null,

/// Changes marked reviewed, by their words, kept when comparing anew
reviewed: std.AutoHashMapUnmanaged(u64, void) = .empty,
/// Each change's key and whether it's reviewed
changes: []ChangeState = &.{},
/// The Changes tab in the sidebar
tab: ?*c.GtkWidget = null,
list: ?*c.GtkListBox = null,
summary_label: ?*c.GtkLabel = null,
filter: Filter = .all,

const Filter = enum { all, insert, delete, replace, unreviewed };

const Placed = struct { page: usize, rect: RectPt, change: usize, caret: bool };

const ChangeState = struct { key: u64, done: bool };

const Job = struct {
    future: ?std.Io.Future(void) = null,
    ctx: ?*mupdf.Ctx = null,
    cancel: std.atomic.Value(bool) = .init(false),
    idle: std.atomic.Value(c.guint) = .init(0),
    /// Set by the task
    found: ?Files.Comparison = null,
    opened: ?*Document = null,
    err: ?anyerror = null,

    fn join(self: *Job, owner: *Comparing, w: *Window) void {
        if (self.future) |*f| f.await(w.io) else return;
        self.future = null;
        const idle = self.idle.swap(0, .acquire);
        if (idle != 0) _ = c.g_source_remove(idle);
        if (self.ctx) |ctx| Document.freeContext(ctx);
        self.ctx = null;
        w.progress.hide(owner);
    }

    fn cancelAndDrop(self: *Job, owner: *Comparing, w: *Window) void {
        self.cancel.store(true, .monotonic);
        if (self.future) |*f| {
            f.cancel(w.io);
            self.future = null;
            const idle = self.idle.swap(0, .acquire);
            if (idle != 0) _ = c.g_source_remove(idle);
            if (self.ctx) |ctx| Document.freeContext(ctx);
            self.ctx = null;
            w.progress.hide(owner);
        }
        if (self.found) |*f| f.deinit();
        if (self.opened) |d| d.deinit();
        self.* = .{};
    }
};

fn window(self: *Comparing) *Window {
    return @fieldParentPtr("comparing", self);
}

pub fn active(self: *const Comparing) bool {
    return self.comparison != null;
}

fn prepare(self: *Comparing, old_path: [:0]const u8, old_password: ?[:0]const u8) bool {
    const w = self.window();
    self.stop();
    self.old_path = w.allocator.dupeSentinel(u8, old_path, 0) catch return false;
    if (old_password) |pw| self.old_password.set(pw);
    return true;
}

/// Compare `old_path` with the window's document once `new_path` shows in it
pub fn expect(self: *Comparing, old_path: [:0]const u8, old_password: ?[:0]const u8, new_path: [:0]const u8) void {
    if (!self.prepare(old_path, old_password)) return;
    self.expected = self.window().allocator.dupeSentinel(u8, new_path, 0) catch return self.stop();
}

/// The window's document closed: wait for it to show again, as it does once reloaded;
/// another document ends the review
pub fn documentClosed(self: *Comparing) void {
    if (self.old_path == null or self.expected != null) return;
    const path = self.new_path orelse return self.stop();
    const copy = self.window().allocator.dupeSentinel(u8, path, 0) catch return self.stop();
    self.again(copy);
}

/// Compare again, as the new version was saved, keeping the old document and pane
pub fn refresh(self: *Comparing) void {
    if (self.new_path == null or self.expected != null) return;
    self.job.cancelAndDrop(self, self.window());
    self.run();
}

/// Start over, keeping the old version and what was reviewed; once `expected` shows, if
/// given, else now
fn again(self: *Comparing, expected: ?[:0]u8) void {
    self.resetView();
    self.expected = expected;
    if (expected == null) self.run();
}

fn onOldChanged(data: ?*anyopaque) void {
    const self = cast(*Comparing, data.?);
    if (self.expected == null) self.again(null);
}

/// The window shows a document: start if it's the one expected, else stop reviewing
/// another
pub fn documentShown(self: *Comparing) void {
    const w = self.window();
    const path = w.tab.session.path orelse return self.stop();
    if (self.expected) |e| {
        const is = std.mem.eql(u8, e, path);
        w.allocator.free(e);
        self.expected = null;
        if (is) return self.run();
    }
    if (self.new_path) |p| if (!std.mem.eql(u8, p, path)) self.stop();
}

/// Compare `old_path` with the window's document
pub fn start(self: *Comparing, old_path: [:0]const u8, old_password: ?[:0]const u8) void {
    if (!self.prepare(old_path, old_password)) return;
    self.run();
}

fn run(self: *Comparing) void {
    const w = self.window();
    const path = w.tab.session.path orelse return self.stop();
    if (self.new_path) |p| w.allocator.free(p);
    self.new_path = w.allocator.dupeSentinel(u8, path, 0) catch {
        self.new_path = null;
        return self.stop();
    };
    self.new_password.clear();
    if (w.tab.session.password) |pw| self.new_password.set(pw);
    self.job.ctx = Files.newContext(w.io) orelse return self.failed(error.OutOfMemory);
    self.job.cancel.store(false, .monotonic);
    self.job.future = w.io.concurrent(work, .{self}) catch return self.failed(error.OutOfMemory);
    w.progress.show(self, tr("Comparing…"), &onStop);
}

/// On the task
fn work(self: *Comparing) void {
    defer self.job.idle.store(c.g_idle_add_once(&onWorked, self), .release);
    const w = self.window();
    const old: Files.Source = .{ .path = self.old_path.?, .password = self.old_password.nonEmpty() };
    const new: Files.Source = .{ .path = self.new_path.?, .password = self.new_password.nonEmpty() };
    self.job.found = Files.analyze(gpa, w.io, self.job.ctx.?, old, new, &self.job.cancel) catch |err| {
        self.job.err = err;
        return;
    };
    if (self.old_doc == null) {
        var err_buf: [256]u8 = @splat(0);
        self.job.opened = Document.open(w.allocator, w.io, old.path, old.password, &err_buf) catch |err| {
            self.job.err = err;
            return;
        };
    }
}

fn onStop(data: *anyopaque) void {
    cast(*Comparing, data).stop();
}

fn onWorked(data: ?*anyopaque) callconv(.c) void {
    const self = cast(*Comparing, data.?);
    const w = self.window();
    self.job.idle.store(0, .release);
    self.job.join(self, w);
    if (self.job.err) |err| {
        self.job.err = null;
        if (err == error.Canceled) return;
        self.stop();
        return w.showToast(Tools.compareErrorMessage(err) orelse tr("Couldn't compare the PDFs"));
    }
    var found = self.job.found.?;
    self.job.found = null;
    if (self.job.opened) |d| {
        self.old_doc = d;
        self.job.opened = null;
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
    self.placeMarks() catch |err| return self.failed(err);
    self.show() catch |err| return self.failed(err);
    self.follow(.new);
}

fn failed(self: *Comparing, err: anyerror) void {
    const w = self.window();
    self.stop();
    std.log.warn("couldn't compare: {s}", .{@errorName(err)});
    w.showToast(tr("Couldn't compare the PDFs"));
}

/// Tear down the job, panes, and comparison, keeping `old_path`, `old_password`, and `reviewed`
fn resetView(self: *Comparing) void {
    const w = self.window();
    self.job.cancelAndDrop(self, w);
    if (self.old_side) |side| {
        // The pane goes with it
        c.gtk_overlay_set_child(cast(*c.GtkOverlay, side), null);
        c.gtk_box_remove(w.compare_split, side);
    }
    if (self.new_label) |label| c.gtk_overlay_remove_overlay(w.viewer_overlay, label);
    showControls(w, false);
    if (self.tab) |t| w.sidebar.removeView(t);
    if (self.old_monitor) |m| m.destroy();
    if (self.pane) |p| p.destroy();
    if (self.old_doc) |d| d.deinit();
    if (self.comparison) |*cmp| cmp.deinit();
    for (&self.marks) |*m| m.deinit(w.allocator);
    w.allocator.free(self.changes);
    for ([_]?[:0]u8{ self.new_path, self.expected }) |p| if (p) |s| w.allocator.free(s);
    self.new_password.clear();
    self.* = .{ .old_path = self.old_path, .old_password = self.old_password, .reviewed = self.reviewed };
    Window.queueCanvasDraw(w);
}

/// Stop comparing, and reviewing
pub fn stop(self: *Comparing) void {
    if (self.old_path == null) return;
    const w = self.window();
    self.resetView();
    if (self.old_path) |p| w.allocator.free(p);
    self.old_password.clear();
    self.reviewed.deinit(w.allocator);
    self.* = .{};
}

/// Each change's words and carets, by page
fn placeMarks(self: *Comparing) !void {
    const w = self.window();
    const cmp = &self.comparison.?;
    var words: std.ArrayList(Files.CompareMark) = .empty;
    defer words.deinit(w.allocator);
    for (&self.marks, [2]Version{ .old, .new }) |*list, v| {
        list.clearRetainingCapacity();
        try list.ensureTotalCapacity(w.allocator, cmp.count());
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
    w.allocator.free(self.changes);
    self.changes = &.{};
    self.changes = try w.allocator.alloc(ChangeState, cmp.count());
    for (self.changes, 0..) |*ch, i| {
        const key = cmp.key(i);
        ch.* = .{ .key = key, .done = self.reviewed.contains(key) };
    }
    self.selected = null;
}

/// The old version in a pane left of the window's pages, with its label over them
fn show(self: *Comparing) !void {
    if (self.pane != null) {
        self.fillList();
        return self.redraw();
    }
    const w = self.window();
    const pane = try PagePane.create(w.allocator, w.io, self.old_doc.?, w.dark_mode, .{
        .userdata = self,
        .draw_page = drawOld,
        .scrolled = onOldScrolled,
    });
    self.pane = pane;

    const side = c.gtk_overlay_new();
    c.gtk_overlay_set_child(cast(*c.GtkOverlay, side), pane.root);
    c.gtk_widget_add_css_class(side, "tpz-compare-old");
    var buf: [512]u8 = undefined;
    // Translators: over the old version's pages while comparing; %s is its file name
    c.gtk_overlay_add_overlay(cast(*c.GtkOverlay, side), sideLabel(i18n.print(&buf, tr("Old · %s"), .{ui.basename(self.old_path.?).ptr})));
    self.old_side = side;
    c.gtk_box_prepend(w.compare_split, side);
    // Translators: over the new version's pages while comparing; %s is its file name
    const new_label = sideLabel(i18n.print(&buf, tr("New · %s"), .{ui.basename(self.new_path.?).ptr}));
    c.gtk_overlay_add_overlay(w.viewer_overlay, new_label);
    self.new_label = new_label;
    c.gtk_toggle_button_set_active(w.compare_sync, 1);
    showControls(w, true);
    {
        self.following = true;
        defer self.following = false;
        pane.setZoom(w.layout.zoom);
    }
    self.makeTab(w);
    self.old_monitor = dialogs.FileMonitor.create(self.old_path.?.ptr, &onOldChanged, self);
    Window.queueCanvasDraw(w);
}

/// Names a version over its pages, as the page view's other floating controls do
fn sideLabel(text: [:0]const u8) *c.GtkWidget {
    const label = c.gtk_label_new(text.ptr);
    c.gtk_label_set_ellipsize(cast(*c.GtkLabel, label), c.PANGO_ELLIPSIZE_MIDDLE);
    c.gtk_label_set_max_width_chars(cast(*c.GtkLabel, label), 40);
    c.gtk_widget_add_css_class(label, "osd");
    c.gtk_widget_add_css_class(label, "tpz-compare-label");
    c.gtk_widget_set_halign(label, c.GTK_ALIGN_START);
    c.gtk_widget_set_valign(label, c.GTK_ALIGN_START);
    c.gtk_widget_set_margin_start(label, 12);
    c.gtk_widget_set_margin_top(label, 12);
    c.gtk_widget_set_can_target(label, 0);
    return label;
}

/// The header's Done and Sync Views, and saving the report from the Changes tab
fn showControls(w: *Window, on: bool) void {
    c.gtk_widget_set_visible(w.compare_done, @intFromBool(on));
    c.gtk_widget_set_visible(cast(*c.GtkWidget, w.compare_sync), @intFromBool(on));
    ui.setActionEnabled(cast(*c.GActionMap, w.window), "save-comparison-report", on);
}

pub fn saveReport(self: *Comparing) void {
    const old = self.old_path orelse return;
    const new = self.new_path orelse return;
    self.window().tools.saveComparisonReport(old, self.old_password.nonEmpty(), new, self.new_password.nonEmpty());
}

/// Show the old version at the new one's scale, so their text is the same size
pub fn zoomChanged(self: *Comparing) void {
    const pane = self.pane orelse return;
    {
        self.following = true;
        defer self.following = false;
        pane.setZoom(self.window().layout.zoom);
    }
    self.follow(.new);
}

pub fn setDark(self: *Comparing, dark: bool) void {
    if (self.pane) |p| p.setDark(dark);
}

/// Scroll the other version level with `from`
pub fn follow(self: *Comparing, from: Version) void {
    if (self.following) return;
    const cmp = &(self.comparison orelse return);
    const pane = self.pane orelse return;
    const w = self.window();
    if (c.gtk_toggle_button_get_active(w.compare_sync) == 0) return;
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
    const list = self.marks[@backingInt(version)].items;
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
        const rgb: [3]f32 = if (self.changes[m.change].done) .{ 0.55, 0.55, 0.58 } else if (removed) .{ 0.88, 0.11, 0.14 } else .{ 0.18, 0.76, 0.49 };
        const selected = self.selected == m.change;
        if (m.caret) {
            draw.rect(snapshot, r.x, r.y, @max(2, r.w), r.h, draw.rgba3(rgb, 0.9));
            continue;
        }
        draw.rect(snapshot, r.x, r.y, r.w, r.h, draw.rgba3(rgb, if (selected) 0.45 else 0.28));
        if (selected) draw.rectOutline(snapshot, r.x, r.y, r.w, r.h, 1.5, draw.rgba3(rgb, 1));
    }
}

// ---- Changes tab ----

fn makeTab(self: *Comparing, w: *Window) void {
    const box = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 6);

    const top = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 6);
    c.gtk_widget_set_margin_start(top, 12);
    c.gtk_widget_set_margin_end(top, 6);
    c.gtk_widget_set_margin_top(top, 6);
    const summary = cast(*c.GtkLabel, c.gtk_label_new(null));
    c.gtk_label_set_xalign(summary, 0);
    c.gtk_widget_set_hexpand(cast(*c.GtkWidget, summary), 1);
    c.gtk_widget_add_css_class(cast(*c.GtkWidget, summary), "dim-label");
    c.gtk_box_append(cast(*c.GtkBox, top), cast(*c.GtkWidget, summary));
    const prev = ui.iconButton("go-up-symbolic", tr("Previous Change"), &.{"flat"});
    c.gtk_actionable_set_action_name(cast(*c.GtkActionable, prev), "win.prev-change");
    c.gtk_box_append(cast(*c.GtkBox, top), prev);
    const next = ui.iconButton("go-down-symbolic", tr("Next Change"), &.{"flat"});
    c.gtk_actionable_set_action_name(cast(*c.GtkActionable, next), "win.next-change");
    c.gtk_box_append(cast(*c.GtkBox, top), next);
    c.gtk_box_append(cast(*c.GtkBox, box), top);

    const row = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 6);
    c.gtk_widget_set_margin_start(row, 6);
    c.gtk_widget_set_margin_end(row, 6);
    const choices = [_:null]?[*:0]const u8{ tr("All Changes"), tr("Insertions"), tr("Deletions"), tr("Replacements"), tr("Not Reviewed") };
    const filter = c.gtk_drop_down_new_from_strings(&choices);
    c.gtk_widget_set_hexpand(filter, 1);
    connect(filter, "notify::selected", &onFilterChanged, self);
    c.gtk_box_append(cast(*c.GtkBox, row), filter);
    const note = c.gtk_button_new_with_mnemonic(tr("Add _Note"));
    c.gtk_widget_set_tooltip_text(note, tr("Comment on the selected change in this document"));
    connect(note, "clicked", &onAddNote, self);
    c.gtk_box_append(cast(*c.GtkBox, row), note);
    const report = ui.iconButton("document-save-symbolic", tr("Save Comparison Report"), &.{"flat"});
    c.gtk_actionable_set_action_name(cast(*c.GtkActionable, report), "win.save-comparison-report");
    c.gtk_box_append(cast(*c.GtkBox, row), report);
    c.gtk_box_append(cast(*c.GtkBox, box), row);

    const list = cast(*c.GtkListBox, c.gtk_list_box_new());
    c.gtk_widget_add_css_class(cast(*c.GtkWidget, list), "navigation-sidebar");
    c.gtk_list_box_set_selection_mode(list, c.GTK_SELECTION_SINGLE);
    c.gtk_list_box_set_filter_func(list, &rowShown, self, null);
    connect(list, "row-activated", &onRowActivated, self);
    const scrolled = cast(*c.GtkScrolledWindow, c.gtk_scrolled_window_new());
    c.gtk_scrolled_window_set_policy(scrolled, c.GTK_POLICY_NEVER, c.GTK_POLICY_AUTOMATIC);
    c.gtk_scrolled_window_set_child(scrolled, cast(*c.GtkWidget, list));
    c.gtk_widget_set_vexpand(cast(*c.GtkWidget, scrolled), 1);
    c.gtk_box_append(cast(*c.GtkBox, box), cast(*c.GtkWidget, scrolled));

    self.tab = box;
    self.list = list;
    self.summary_label = summary;
    self.fillList();
    w.sidebar.addView(box, "changes", tr("Changes"), "compare-symbolic");
    c.adw_overlay_split_view_set_show_sidebar(w.split_view, 1);
}

/// A row per change: its words, its page in this document, and a check once reviewed
fn fillList(self: *Comparing) void {
    const list = self.list orelse return;
    const cmp = &(self.comparison orelse return);
    const w = self.window();
    c.gtk_list_box_remove_all(list);
    const labels = Tools.compareLabels();
    for (0..cmp.count()) |i| {
        const text = cmp.label(w.allocator, labels, i) catch null;
        defer if (text) |t| w.allocator.free(t);
        c.gtk_list_box_append(list, self.makeChangeRow(w, cmp, i, text orelse ""));
    }
    self.updateSummary();
}

fn makeChangeRow(self: *Comparing, w: *Window, cmp: *const Files.Comparison, i: usize, text: [:0]const u8) *c.GtkWidget {
    const box = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 8);
    c.gtk_widget_set_margin_top(box, 2);
    c.gtk_widget_set_margin_bottom(box, 2);
    const check = c.gtk_check_button_new();
    c.gtk_widget_set_tooltip_text(check, tr("Reviewed"));
    c.gtk_check_button_set_active(cast(*c.GtkCheckButton, check), @intFromBool(self.changes[i].done));
    connect(check, "toggled", &onReviewedToggled, self);
    c.gtk_box_append(cast(*c.GtkBox, box), check);
    const label = cast(*c.GtkLabel, c.gtk_label_new(text.ptr));
    c.gtk_label_set_xalign(label, 0);
    c.gtk_label_set_ellipsize(label, c.PANGO_ELLIPSIZE_END);
    c.gtk_label_set_lines(label, 2);
    c.gtk_label_set_wrap(label, 1);
    c.gtk_widget_set_tooltip_text(cast(*c.GtkWidget, label), text.ptr);
    c.gtk_widget_set_hexpand(cast(*c.GtkWidget, label), 1);
    c.gtk_box_append(cast(*c.GtkBox, box), cast(*c.GtkWidget, label));
    if (cmp.spot(.new, i)) |at| Sidebar.appendPageLabel(cast(*c.GtkBox, box), w.doc, at.page);
    return box;
}

fn updateSummary(self: *Comparing) void {
    const label = self.summary_label orelse return;
    var reviewed: usize = 0;
    for (self.changes) |ch| reviewed += @intFromBool(ch.done);
    var buf: [128]u8 = undefined;
    const n = self.changes.len;
    c.gtk_label_set_text(label, i18n.print(&buf, i18n.trn("%d change, %d reviewed", "%d changes, %d reviewed", n), .{ @as(c_int, @intCast(n)), @as(c_int, @intCast(reviewed)) }).ptr);
}

fn shown(self: *const Comparing, i: usize) bool {
    const cmp = &(self.comparison orelse return false);
    return switch (self.filter) {
        .all => true,
        .insert => cmp.kind(i) == .insert,
        .delete => cmp.kind(i) == .delete,
        .replace => cmp.kind(i) == .replace,
        .unreviewed => !self.changes[i].done,
    };
}

fn rowShown(row: ?*c.GtkListBoxRow, data: ?*anyopaque) callconv(.c) c.gboolean {
    const self = cast(*Comparing, data.?);
    const i = c.gtk_list_box_row_get_index(row);
    if (i < 0 or @as(usize, @intCast(i)) >= self.changes.len) return 0;
    return @intFromBool(self.shown(@intCast(i)));
}

fn onFilterChanged(drop: *c.GtkDropDown, _: ?*c.GParamSpec, data: ?*anyopaque) callconv(.c) void {
    const self = cast(*Comparing, data.?);
    self.filter = std.enums.fromInt(Filter, c.gtk_drop_down_get_selected(drop)) orelse .all;
    if (self.list) |l| c.gtk_list_box_invalidate_filter(l);
}

fn onRowActivated(_: *c.GtkListBox, row: *c.GtkListBoxRow, data: ?*anyopaque) callconv(.c) void {
    const self = cast(*Comparing, data.?);
    const i = c.gtk_list_box_row_get_index(row);
    if (i >= 0) self.select(@intCast(i));
}

fn onReviewedToggled(check: *c.GtkCheckButton, data: ?*anyopaque) callconv(.c) void {
    const self = cast(*Comparing, data.?);
    const row = cast(*c.GtkListBoxRow, c.gtk_widget_get_ancestor(cast(*c.GtkWidget, check), c.gtk_list_box_row_get_type()) orelse return);
    const idx = c.gtk_list_box_row_get_index(row);
    if (idx < 0) return;
    const i: usize = @intCast(idx);
    if (i >= self.changes.len) return;
    const on = c.gtk_check_button_get_active(check) != 0;
    self.changes[i].done = on;
    const w = self.window();
    if (on) {
        self.reviewed.put(w.allocator, self.changes[i].key, {}) catch {};
    } else _ = self.reviewed.remove(self.changes[i].key);
    self.updateSummary();
    if (self.filter == .unreviewed) c.gtk_list_box_row_changed(row);
    self.redraw();
}

fn redraw(self: *Comparing) void {
    if (self.pane) |p| p.queueDraw();
    Window.queueCanvasDraw(self.window());
}

/// Show change `i` on both sides, and select it
pub fn select(self: *Comparing, i: usize) void {
    const cmp = &(self.comparison orelse return);
    if (i >= cmp.count()) return;
    const w = self.window();
    self.selected = i;
    {
        self.following = true;
        defer self.following = false;
        if (cmp.spot(.new, i)) |at| w.scrollToSpot(at.page, at.y, LEVEL);
        if (self.pane) |pane| if (cmp.spot(.old, i)) |at| pane.scrollToSpot(at.page, at.y, LEVEL);
    }
    if (self.list) |list| if (c.gtk_list_box_get_row_at_index(list, @intCast(i))) |row| {
        c.gtk_list_box_select_row(list, row);
        _ = c.gtk_widget_grab_focus(cast(*c.GtkWidget, row));
    };
    self.redraw();
}

/// Select the next change shown, or the previous, going round
pub fn step(self: *Comparing, delta: isize) void {
    const cmp = &(self.comparison orelse return);
    const n: isize = @intCast(cmp.count());
    if (n == 0) return;
    const from: isize = if (self.selected) |s| @intCast(s) else if (delta > 0) n - 1 else 0;
    var k: isize = 1;
    while (k <= n) : (k += 1) {
        const j: usize = @intCast(@mod(from + delta * k, n));
        if (self.shown(j)) return self.select(j);
    }
}

/// Mark the selected change reviewed, or not, and go to the next
pub fn reviewSelected(self: *Comparing) void {
    const i = self.selected orelse return self.step(1);
    const list = self.list orelse return;
    const row = c.gtk_list_box_get_row_at_index(list, @intCast(i)) orelse return;
    const box = c.gtk_list_box_row_get_child(row) orelse return;
    const check = cast(*c.GtkCheckButton, c.gtk_widget_get_first_child(box) orelse return);
    c.gtk_check_button_set_active(check, @intFromBool(!self.changes[i].done));
    if (self.changes[i].done) self.step(1);
}

fn onAddNote(_: *c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    const self = cast(*Comparing, data.?);
    const i = self.selected orelse return self.window().showToast(tr("Select a change first"));
    self.addNote(i);
}

/// A note on change `i` in this document, after its first words or at its caret, holding
/// what changed
fn addNote(self: *Comparing, i: usize) void {
    const cmp = &(self.comparison orelse return);
    const w = self.window();
    var marks: std.ArrayList(Files.CompareMark) = .empty;
    defer marks.deinit(w.allocator);
    cmp.marks(w.allocator, .new, i, &marks) catch return;
    const at = if (marks.items.len > 0) marks.items[0] else cmp.caret(.new, i) orelse return;
    const text = cmp.label(w.allocator, Tools.compareLabels(), i) catch return;
    defer w.allocator.free(text);
    w.annotator.addNoteWith(at.page, .{ .x = at.rect.x1 + 2, .y = at.rect.y0 }, text);
}
