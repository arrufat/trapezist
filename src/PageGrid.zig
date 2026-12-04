//! Organize Pages: the document's pages as a grid of thumbnails, shown in place of the
//! page view, to select, reorder by dragging, rotate, delete, extract, and insert pages
//! from blank or from other PDFs. Each change is one undo step of the document's.

const std = @import("std");
const Allocator = std.mem.Allocator;
const c = @import("c");

const Document = @import("Document.zig");
const Window = @import("Window.zig");
const Renderer = @import("Renderer.zig");
const CacheKey = @import("cache.zig").CacheKey;
pub const Layout = @import("PageGrid/Layout.zig");
const keymap = @import("keymap.zig");
const dialogs = @import("dialogs.zig");
const ui = @import("gtk_util.zig");
const draw = @import("draw.zig");
const Canvas = @import("canvas.zig");
const cast = ui.cast;
const connect = ui.connect;
const PageGrid = @This();

const CACHE_BYTES: usize = 96 * 1024 * 1024;
const PREFETCH_ROWS: usize = 1;
const PRIORITY_BASE: u32 = 1000;
const ZOOM_STEP: f64 = 1.25;
/// How far the selection card reaches around a cell and its label
const CARD_PAD: f32 = 8.0;
/// Pointer this close to the top or bottom while dragging scrolls
const AUTOSCROLL_EDGE: f64 = 48.0;

/// The grid's actions, in the "grid" group: the action bar's buttons and the context menu
const grid_actions = [_][:0]const u8{ "undo", "redo", "insert-blank", "insert-file", "rotate-left", "rotate-right", "extract", "delete", "select-all" };

allocator: Allocator,
window: *Window,
/// The grid and its action bar
root: *c.GtkWidget,
canvas: *c.GtkWidget,
label: *c.PangoLayout,
status: *c.GtkLabel,
actions: *c.GActionMap,
layout: Layout,
cache: ui.TextureCache,
surface_scale: f64 = 1.0,
shown: bool = false,
/// Opened before the canvas had its size: centre the focused page once it has
reveal_pending: bool = false,

/// Selected pages, as a mask over the page indices
selected: std.DynamicBitSetUnmanaged = .{},
/// The page arrow keys move from, and Shift extends the selection from `anchor` to
focus: usize = 0,
anchor: usize = 0,
/// The page the view showed when the grid opened, marked in the grid
current: usize = 0,

/// Pressed on a selected page without modifiers: the selection is narrowed to it on
/// release, unless the press starts a drag of them all
narrow_on_release: ?usize = null,
/// Where a drag began (canvas px), the page under it, and whether it moved far enough
/// to be one
drag_start_x: f64 = 0.0,
drag_start_y: f64 = 0.0,
drag_page: ?usize = null,
dragging: bool = false,
/// The pointer while dragging pages or dropping files, in canvas px
drag_x: f64 = 0.0,
drag_y: f64 = 0.0,
/// Files are dragged over the grid
dropping: bool = false,
/// A band is drawn from empty space, selecting the pages it touches: where it began, in
/// content px, and the selection it adds to (Ctrl) or none
banding: bool = false,
band_add: bool = false,
band_x: f64 = 0.0,
band_y: f64 = 0.0,
band_base: std.DynamicBitSetUnmanaged = .{},
autoscroll_source: c.guint = 0,
/// What the open file dialog is for: where chosen PDFs go, and the pages to extract
insert_at: usize = 0,
extract_pages: std.ArrayList(usize) = .empty,

pub fn create(allocator: Allocator, window: *Window) !*PageGrid {
    const self = try allocator.create(PageGrid);
    errdefer allocator.destroy(self);

    const cb: Canvas.Callbacks = .{
        .on_snapshot = onSnapshot,
        .on_resize = onResize,
        .on_scroll = onScroll,
        .on_scale_changed = onScaleChanged,
    };
    const canvas = Canvas.create(cb, self);
    const scrolled: *c.GtkScrolledWindow = cast(*c.GtkScrolledWindow, c.gtk_scrolled_window_new());
    c.gtk_scrolled_window_set_policy(scrolled, c.GTK_POLICY_NEVER, c.GTK_POLICY_AUTOMATIC);
    c.gtk_scrolled_window_set_child(scrolled, canvas);
    c.gtk_widget_set_vexpand(cast(*c.GtkWidget, scrolled), 1);

    // The action bar: undo, redo and adding pages at the start, changing the selected
    // ones at the end
    const bar: *c.GtkActionBar = cast(*c.GtkActionBar, c.gtk_action_bar_new());
    const history = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 0);
    c.gtk_widget_add_css_class(history, "linked");
    c.gtk_box_append(cast(*c.GtkBox, history), barButton("edit-undo-symbolic", "Undo (Ctrl+Z)", "grid.undo"));
    c.gtk_box_append(cast(*c.GtkBox, history), barButton("edit-redo-symbolic", "Redo (Ctrl+Shift+Z)", "grid.redo"));
    c.gtk_action_bar_pack_start(bar, history);
    c.gtk_action_bar_pack_start(bar, barButton("document-new-symbolic", "Insert Blank Page", "grid.insert-blank"));
    c.gtk_action_bar_pack_start(bar, barButton("list-add-symbolic", "Insert Pages From File…", "grid.insert-file"));
    const status: *c.GtkLabel = cast(*c.GtkLabel, c.gtk_label_new(""));
    c.gtk_widget_add_css_class(cast(*c.GtkWidget, status), "dim-label");
    c.gtk_widget_add_css_class(cast(*c.GtkWidget, status), "numeric");
    c.gtk_action_bar_set_center_widget(bar, cast(*c.GtkWidget, status));
    const delete_btn = barButton("user-trash-symbolic", "Delete Pages (Delete)", "grid.delete");
    c.gtk_action_bar_pack_end(bar, delete_btn);
    c.gtk_action_bar_pack_end(bar, barButton("document-save-as-symbolic", "Extract Pages…", "grid.extract"));
    c.gtk_action_bar_pack_end(bar, barButton("object-rotate-right-symbolic", "Rotate Right (r)", "grid.rotate-right"));
    c.gtk_action_bar_pack_end(bar, barButton("object-rotate-left-symbolic", "Rotate Left (Shift+R)", "grid.rotate-left"));

    const box: *c.GtkBox = cast(*c.GtkBox, c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 0));
    c.gtk_box_append(box, cast(*c.GtkWidget, scrolled));
    c.gtk_box_append(box, cast(*c.GtkWidget, bar));

    const group = c.g_simple_action_group_new().?;
    for (grid_actions) |name| {
        const act = c.g_simple_action_new(name.ptr, null);
        defer c.g_object_unref(act);
        connect(act, "activate", &onGridAction, self);
        c.g_action_map_add_action(cast(*c.GActionMap, group), cast(*c.GAction, act));
    }
    c.gtk_widget_insert_action_group(cast(*c.GtkWidget, box), "grid", cast(*c.GActionGroup, group));
    c.g_object_unref(group);

    self.* = .{
        .allocator = allocator,
        .window = window,
        .root = cast(*c.GtkWidget, box),
        .canvas = canvas,
        .label = c.gtk_widget_create_pango_layout(canvas, null).?,
        .status = status,
        .actions = cast(*c.GActionMap, group),
        .layout = Layout.init(allocator),
        .cache = ui.TextureCache.init(allocator, CACHE_BYTES),
    };

    const click: *c.GtkGesture = c.gtk_gesture_click_new().?;
    c.gtk_gesture_single_set_button(cast(*c.GtkGestureSingle, click), 0);
    connect(click, "pressed", &onPressed, self);
    connect(click, "released", &onReleased, self);
    c.gtk_widget_add_controller(canvas, cast(*c.GtkEventController, click));

    const drag: *c.GtkGesture = c.gtk_gesture_drag_new().?;
    c.gtk_gesture_single_set_button(cast(*c.GtkGestureSingle, drag), 1);
    connect(drag, "drag-begin", &onDragBegin, self);
    connect(drag, "drag-update", &onDragUpdate, self);
    connect(drag, "drag-end", &onDragEnd, self);
    c.gtk_widget_add_controller(canvas, cast(*c.GtkEventController, drag));

    // Ctrl+scroll sizes the thumbnails
    const scroll = c.gtk_event_controller_scroll_new(c.GTK_EVENT_CONTROLLER_SCROLL_VERTICAL).?;
    c.gtk_event_controller_set_propagation_phase(scroll, c.GTK_PHASE_CAPTURE);
    connect(scroll, "scroll", &onCtrlScroll, self);
    c.gtk_widget_add_controller(cast(*c.GtkWidget, scrolled), scroll);

    // PDFs dropped between pages are inserted there, rather than opened
    const drop: *c.GtkDropTarget = c.gtk_drop_target_new(c.gdk_file_list_get_type(), c.GDK_ACTION_COPY).?;
    connect(drop, "motion", &onDropMotion, self);
    connect(drop, "leave", &onDropLeave, self);
    connect(drop, "drop", &onDrop, self);
    c.gtk_widget_add_controller(canvas, cast(*c.GtkEventController, drop));

    return self;
}

pub fn deinit(self: *PageGrid) void {
    self.stopAutoscroll();
    c.g_object_unref(self.label);
    self.selected.deinit(self.allocator);
    self.band_base.deinit(self.allocator);
    self.extract_pages.deinit(self.allocator);
    self.cache.deinit();
    self.layout.deinit();
    self.allocator.destroy(self);
}

fn barButton(icon: [*:0]const u8, tip: [*:0]const u8, action: [*:0]const u8) *c.GtkWidget {
    const btn = c.gtk_button_new_from_icon_name(icon);
    c.gtk_widget_set_tooltip_text(btn, tip);
    c.gtk_actionable_set_action_name(cast(*c.GtkActionable, btn), action);
    return btn;
}

fn doc(self: *const PageGrid) ?*Document {
    return self.window.doc;
}

fn pageCount(self: *const PageGrid) usize {
    return self.layout.pageCount();
}

// ---------------- Showing ----------------

/// Show the grid, `current` the page the view was on, selected and scrolled to
pub fn open(self: *PageGrid, current: usize) void {
    self.shown = true;
    self.surface_scale = Canvas.getSurfaceScale(self.canvas);
    self.pagesChanged();
    self.current = @min(current, self.pageCount() -| 1);
    self.selectOnly(self.current);
    if (Canvas.getViewport(self.canvas).h > 1) self.revealFocus(true) else self.reveal_pending = true;
    _ = c.gtk_widget_grab_focus(self.canvas);
}

/// Hide the grid, letting its thumbnails go
pub fn close(self: *PageGrid) void {
    self.shown = false;
    self.reveal_pending = false;
    self.endDrag();
    self.cache.clear();
    self.layout.clear();
    self.selected.resize(self.allocator, 0, false) catch {};
}

/// After the document's pages changed, or when the grid opens: lay them out again, and
/// keep the selection within them
pub fn pagesChanged(self: *PageGrid) void {
    if (!self.shown) return;
    const d = self.doc() orelse return;
    self.cache.clear();
    self.layout.setPages(d.page_sizes) catch {};
    const vp = Canvas.getViewport(self.canvas);
    if (vp.w > 0) self.layout.setViewportWidth(@floatFromInt(vp.w));
    self.selected.resize(self.allocator, self.pageCount(), false) catch {};
    const last = self.pageCount() -| 1;
    self.focus = @min(self.focus, last);
    self.anchor = @min(self.anchor, last);
    self.current = @min(self.current, last);
    self.relayout();
}

fn relayout(self: *PageGrid) void {
    Canvas.setVirtualSize(self.canvas, self.layout.total_width, self.layout.total_height);
    self.syncActions();
    self.scheduleVisible();
    Canvas.queueDraw(self.canvas);
}

/// After undo or redo changed the pages: the selection, kept by position, may no longer
/// be the pages it was, so only the focused page stays selected
pub fn historyChanged(self: *PageGrid) void {
    if (!self.shown or self.pageCount() == 0) return;
    self.selectOnly(self.focus);
}

/// After page `page_index` was changed (an annotation), or with null, any page
pub fn invalidate(self: *PageGrid, page_index: ?usize) void {
    if (!self.shown) return;
    if (page_index) |p| self.cache.invalidatePage(p) else self.cache.invalidateAll();
    self.scheduleVisible();
}

pub fn scheduleVisible(self: *PageGrid) void {
    if (!self.shown or self.pageCount() == 0) return;
    const r = self.window.renderer orelse return;
    const scroll = Canvas.getScroll(self.canvas);
    const vp = Canvas.getViewport(self.canvas);
    const h: f64 = @floatFromInt(vp.h);
    const vis = self.layout.visibleRange(scroll.y, h, PREFETCH_ROWS);
    const center = self.layout.visibleRange(scroll.y + h / 2.0, 0.0, 0).start;
    for (vis.start..vis.end) |p| {
        const key = self.keyFor(p);
        if (self.cache.hasFresh(key)) continue;
        const dist: u32 = @intCast(if (p > center) p - center else center - p);
        r.enqueue(.{ .target = .grid, .cache_key = key }, self.renderScale(p), PRIORITY_BASE + dist, null);
    }
}

fn renderScale(self: *const PageGrid, p: usize) f32 {
    return @floatCast(self.layout.pageScale(p) * @max(0.5, self.surface_scale));
}

fn keyFor(self: *const PageGrid, p: usize) CacheKey {
    const scaled = @round(@as(f64, self.renderScale(p)) * 1000.0);
    return .{ .page_index = p, .scale_key = @intFromFloat(std.math.clamp(scaled, 1.0, 1e9)) };
}

/// Take a finished thumbnail
pub fn acceptRender(self: *PageGrid, key: CacheKey, tex: draw.Texture, byte_len: usize) void {
    if (!self.shown or key.page_index >= self.pageCount()) return draw.unref(tex);
    self.cache.put(key, tex, byte_len) catch draw.unref(tex);
    Canvas.queueDraw(self.canvas);
}

/// Thumbnails `factor` times as large, or back to their default size with null
pub fn zoom(self: *PageGrid, factor: ?f64) void {
    if (!self.shown) return;
    self.layout.setCell(if (factor) |f| self.layout.cell * f else Layout.DEFAULT_CELL);
    self.relayout();
    self.revealFocus(false);
}

fn revealFocus(self: *PageGrid, center: bool) void {
    if (self.pageCount() == 0) return;
    const vp = Canvas.getViewport(self.canvas);
    const h: f64 = @floatFromInt(vp.h);
    const y = if (center)
        @max(0.0, self.layout.cellRect(self.focus).y - (h - self.layout.cell) / 2.0)
    else
        self.layout.scrollToShow(self.focus, Canvas.getScroll(self.canvas).y, h);
    Canvas.setScroll(self.canvas, 0.0, y);
}

/// Select page `page` alone and show it, as the page entry asks
pub fn showPage(self: *PageGrid, page: usize) void {
    if (page >= self.pageCount()) return;
    self.selectOnly(page);
    self.revealFocus(false);
}

// ---------------- Selection ----------------

fn selectOnly(self: *PageGrid, page: usize) void {
    if (page >= self.pageCount()) return;
    self.selected.unsetAll();
    self.selected.set(page);
    self.focus = page;
    self.anchor = page;
    self.selectionChanged();
}

fn toggle(self: *PageGrid, page: usize) void {
    self.selected.toggle(page);
    self.focus = page;
    self.anchor = page;
    self.selectionChanged();
}

/// Select from the anchor to `page`, adding to the selection with `add`
fn selectRange(self: *PageGrid, page: usize, add: bool) void {
    if (!add) self.selected.unsetAll();
    self.selected.setRangeValue(.{ .start = @min(self.anchor, page), .end = @max(self.anchor, page) + 1 }, true);
    self.focus = page;
    self.selectionChanged();
}

fn selectAll(self: *PageGrid) void {
    self.selected.setRangeValue(.{ .start = 0, .end = self.pageCount() }, true);
    self.selectionChanged();
}

fn selectionChanged(self: *PageGrid) void {
    self.syncActions();
    Canvas.queueDraw(self.canvas);
}

/// The selected pages, in order; the caller frees them
fn selection(self: *const PageGrid) ![]usize {
    const pages = try self.allocator.alloc(usize, self.selected.count());
    var it = self.selected.iterator(.{});
    var i: usize = 0;
    while (it.next()) |p| : (i += 1) pages[i] = p;
    return pages;
}

fn syncActions(self: *PageGrid) void {
    const n = self.selected.count();
    const total = self.pageCount();
    setEnabled(self.actions, "rotate-left", n > 0);
    setEnabled(self.actions, "rotate-right", n > 0);
    setEnabled(self.actions, "extract", n > 0);
    setEnabled(self.actions, "delete", n > 0 and n < total);
    var buf: [64]u8 = undefined;
    const text = if (n == 0)
        std.fmt.bufPrintSentinel(&buf, "{d} pages", .{total}, 0) catch ""
    else
        std.fmt.bufPrintSentinel(&buf, "{d} of {d} selected", .{ n, total }, 0) catch "";
    c.gtk_label_set_text(self.status, text.ptr);
}

/// Enable undo and redo as the document's history allows
pub fn setUndoRedo(self: *PageGrid, can_undo: bool, can_redo: bool) void {
    setEnabled(self.actions, "undo", can_undo);
    setEnabled(self.actions, "redo", can_redo);
}

fn setEnabled(map: *c.GActionMap, name: [*:0]const u8, enabled: bool) void {
    const act = c.g_action_map_lookup_action(map, name) orelse return;
    c.g_simple_action_set_enabled(cast(*c.GSimpleAction, act), @intFromBool(enabled));
}

// ---------------- Changes ----------------

/// After the document's pages changed: show it everywhere, then select `first` and the
/// `count` pages after it
fn changed(self: *PageGrid, first: usize, count: usize) void {
    self.window.session.setDirty(true);
    self.window.pagesChanged();
    if (count == 0 or first >= self.pageCount()) return self.selectionChanged();
    self.selected.unsetAll();
    self.selected.setRangeValue(.{ .start = first, .end = @min(self.pageCount(), first + count) }, true);
    self.focus = first;
    self.anchor = first;
    self.selectionChanged();
    self.revealFocus(false);
}

fn showError(self: *PageGrid, err_buf: *const [256]u8, fallback: []const u8) void {
    self.window.showErrorToast(err_buf, fallback);
}

/// Turn the selected pages by `degrees` clockwise
pub fn rotateSelection(self: *PageGrid, degrees: i32) void {
    const d = self.doc() orelse return;
    const pages = self.selection() catch return;
    defer self.allocator.free(pages);
    if (pages.len == 0) return;
    var err_buf: [256]u8 = @splat(0);
    d.rotatePages(pages, degrees, &err_buf) catch return self.showError(&err_buf, "Couldn't rotate the pages");
    // The pages stay where they were, and selected
    self.changed(0, 0);
}

fn deleteSelection(self: *PageGrid) void {
    const d = self.doc() orelse return;
    const pages = self.selection() catch return;
    defer self.allocator.free(pages);
    if (pages.len == 0) return;
    if (pages.len == self.pageCount()) return self.window.showToast("A document keeps at least one page");
    var err_buf: [256]u8 = @splat(0);
    d.deletePages(pages, &err_buf) catch return self.showError(&err_buf, "Couldn't delete the pages");
    // The page after the first deleted one takes the selection
    self.changed(@min(pages[0], d.pageCount() - 1), 1);
}

/// Move the selected pages to stand before page `before`
fn moveSelection(self: *PageGrid, before: usize) void {
    const d = self.doc() orelse return;
    const pages = self.selection() catch return;
    defer self.allocator.free(pages);
    if (pages.len == 0) return;
    // Already there, together: nothing to do
    const contiguous = pages[pages.len - 1] - pages[0] + 1 == pages.len;
    if (contiguous and before >= pages[0] and before <= pages[pages.len - 1] + 1) return;
    var err_buf: [256]u8 = @splat(0);
    d.movePages(pages, before, &err_buf) catch return self.showError(&err_buf, "Couldn't move the pages");
    var first = before;
    for (pages) |p| {
        if (p < before) first -= 1;
    }
    self.changed(first, pages.len);
}

/// Where new pages go: after the last selected page, or at the end
fn insertionPoint(self: *const PageGrid) usize {
    var last: ?usize = null;
    var it = self.selected.iterator(.{});
    while (it.next()) |p| last = p;
    return if (last) |l| l + 1 else self.pageCount();
}

fn insertBlank(self: *PageGrid) void {
    const d = self.doc() orelse return;
    const at = self.insertionPoint();
    // As large as the page before it
    const size: @import("layout.zig").PageSizePt = if (d.pageCount() > 0) d.page_sizes[at -| 1] else .{ .width = 612, .height = 792 };
    var err_buf: [256]u8 = @splat(0);
    d.insertBlankPage(at, size, &err_buf) catch return self.showError(&err_buf, "Couldn't insert a page");
    self.changed(at, 1);
}

/// Insert the PDFs at `paths` before page `at`, in that order
fn insertFiles(self: *PageGrid, at: usize, paths: []const [:0]const u8) void {
    const d = self.doc() orelse return;
    var inserted: usize = 0;
    var err_buf: [256]u8 = @splat(0);
    for (paths) |path| {
        inserted += d.insertFile(at + inserted, path, &err_buf) catch {
            self.showError(&err_buf, "Couldn't insert the PDF");
            break;
        };
    }
    if (inserted > 0) self.changed(at, inserted);
}

/// Ask for PDFs to insert before page `at`. The sidebar's page menu asks too, so it
/// works with the grid hidden.
pub fn chooseFileToInsert(self: *PageGrid, at: usize) void {
    self.insert_at = at;
    const dialog = dialogs.pdfFileDialog("Insert Pages From");
    defer c.g_object_unref(dialog);
    c.gtk_file_dialog_open_multiple(dialog, cast(*c.GtkWindow, self.window.window), null, &onInsertChosen, self);
}

fn onInsertChosen(source: ?*c.GObject, result: ?*c.GAsyncResult, userdata: ?*anyopaque) callconv(.c) void {
    const self: *PageGrid = cast(*PageGrid, userdata orelse return);
    const files = c.gtk_file_dialog_open_multiple_finish(cast(*c.GtkFileDialog, source orelse return), result, null) orelse return;
    defer c.g_object_unref(files);
    self.insertFileList(self.insert_at, cast(*c.GListModel, files));
}

/// Insert the local files of `files` (GFiles) before page `at`
fn insertFileList(self: *PageGrid, at: usize, files: *c.GListModel) void {
    var paths: std.ArrayList([:0]const u8) = .empty;
    defer {
        for (paths.items) |p| self.allocator.free(p);
        paths.deinit(self.allocator);
    }
    const n = c.g_list_model_get_n_items(files);
    for (0..n) |i| {
        const file: *c.GFile = cast(*c.GFile, c.g_list_model_get_item(files, @intCast(i)) orelse continue);
        defer c.g_object_unref(file);
        const path = c.g_file_get_path(file) orelse continue;
        defer c.g_free(path);
        const copy = self.allocator.dupeSentinel(u8, std.mem.span(path), 0) catch continue;
        paths.append(self.allocator, copy) catch self.allocator.free(copy);
    }
    self.insertFiles(at, paths.items);
}

/// Ask where to save `pages` as a new PDF. The sidebar's page menu asks too, so it works
/// with the grid hidden.
pub fn chooseExtractDest(self: *PageGrid, pages: []const usize) void {
    if (pages.len == 0) return;
    self.extract_pages.clearRetainingCapacity();
    self.extract_pages.appendSlice(self.allocator, pages) catch return;
    var name_buf: [256]u8 = undefined;
    const base = if (self.window.session.path) |p| std.Io.Dir.path.basename(p) else "document.pdf";
    const stem = if (std.mem.endsWith(u8, base, ".pdf")) base[0 .. base.len - 4] else base;
    const name = if (pages.len == 1)
        std.fmt.bufPrintSentinel(&name_buf, "{s} (page {d}).pdf", .{ stem, pages[0] + 1 }, 0) catch "page.pdf"
    else
        std.fmt.bufPrintSentinel(&name_buf, "{s} (pages).pdf", .{stem}, 0) catch "pages.pdf";
    const title = if (pages.len == 1) "Extract Page" else "Extract Pages";
    dialogs.showSaveDialog(cast(*c.GtkWindow, self.window.window), dialogs.pdfFileDialog(title), name.ptr, PageGrid, self, onExtractChosen);
}

fn onExtractChosen(self: *PageGrid, dest: [:0]const u8) void {
    const d = self.doc() orelse return;
    const pages = self.extract_pages.items;
    if (pages.len == 0) return;
    var err_buf: [256]u8 = @splat(0);
    d.extractPages(pages, dest, &err_buf) catch return self.showError(&err_buf, "Couldn't extract the pages");
    var buf: [64]u8 = undefined;
    const msg = if (pages.len == 1) "Extracted 1 page" else std.fmt.bufPrint(&buf, "Extracted {d} pages", .{pages.len}) catch "Extracted the pages";
    self.window.showToast(msg);
}

fn onGridAction(action: *c.GSimpleAction, _: ?*c.GVariant, userdata: ?*anyopaque) callconv(.c) void {
    const self: *PageGrid = cast(*PageGrid, userdata orelse return);
    const name = std.mem.span(c.g_action_get_name(cast(*c.GAction, action)));
    const eql = std.mem.eql;
    if (eql(u8, name, "undo")) self.window.annots.undo()
    else if (eql(u8, name, "redo")) self.window.annots.redo()
    else if (eql(u8, name, "insert-blank")) self.insertBlank()
    else if (eql(u8, name, "insert-file")) self.chooseFileToInsert(self.insertionPoint())
    else if (eql(u8, name, "rotate-left")) self.rotateSelection(-90)
    else if (eql(u8, name, "rotate-right")) self.rotateSelection(90)
    else if (eql(u8, name, "extract")) {
        const pages = self.selection() catch return;
        defer self.allocator.free(pages);
        self.chooseExtractDest(pages);
    }
    else if (eql(u8, name, "delete")) self.deleteSelection()
    else if (eql(u8, name, "select-all")) self.selectAll();
}

// ---------------- Keys ----------------

/// Handle a key the grid knows; false lets the window have it
pub fn onKey(self: *PageGrid, keyval: c.guint, state: c.GdkModifierType) bool {
    const K = keymap.Key;
    const ctrl = (state & keymap.Mod.CONTROL) != 0;
    const shift = (state & keymap.Mod.SHIFT) != 0;
    const n = self.pageCount();
    if (n == 0) return false;
    const cols = self.layout.columns;
    const target: ?usize = switch (keyval) {
        K.Left, K.h => self.focus -| 1,
        K.Right, K.l => @min(n - 1, self.focus + 1),
        K.Up, K.k => if (self.focus >= cols) self.focus - cols else self.focus,
        K.Down, K.j => if (self.focus + cols < n) self.focus + cols else self.focus,
        K.Home, K.g => 0,
        K.End, K.G => n - 1,
        K.Page_Up => self.focus -| cols * self.rowsPerPage(),
        K.Page_Down => @min(n - 1, self.focus + cols * self.rowsPerPage()),
        else => null,
    };
    if (target) |t| {
        if (ctrl) return false;
        if (shift) self.selectRange(t, false) else self.selectOnly(t);
        self.revealFocus(false);
        return true;
    }
    switch (keyval) {
        K.a => if (ctrl) {
            self.selectAll();
            return true;
        },
        K.space => if (!ctrl) {
            self.toggle(self.focus);
            return true;
        },
        K.Delete, K.BackSpace => if (!ctrl) {
            self.deleteSelection();
            return true;
        },
        K.Return, K.KP_Enter => {
            self.window.leaveOrganize(self.focus);
            return true;
        },
        K.Escape => {
            if (self.dragging) {
                self.endDrag();
                return true;
            }
            self.window.leaveOrganize(null);
            return true;
        },
        else => {},
    }
    return false;
}

fn rowsPerPage(self: *const PageGrid) usize {
    const h: f64 = @floatFromInt(Canvas.getViewport(self.canvas).h);
    const pitch = self.layout.cell + Layout.LABEL_HEIGHT + Layout.GAP;
    return @max(1, @as(usize, @intFromFloat(@floor(h / pitch))));
}

// ---------------- Pointer ----------------

fn contentPoint(self: *const PageGrid, x: f64, y: f64) struct { x: f64, y: f64 } {
    const scroll = Canvas.getScroll(self.canvas);
    return .{ .x = x + scroll.x, .y = y + scroll.y };
}

fn onPressed(gesture: *c.GtkGestureClick, n_press: c_int, x: f64, y: f64, userdata: ?*anyopaque) callconv(.c) void {
    const self: *PageGrid = cast(*PageGrid, userdata orelse return);
    _ = c.gtk_widget_grab_focus(self.canvas);
    const button = c.gtk_gesture_single_get_current_button(cast(*c.GtkGestureSingle, gesture));
    const state = c.gtk_event_controller_get_current_event_state(cast(*c.GtkEventController, gesture));
    const pt = self.contentPoint(x, y);
    const hit = self.layout.hitTest(pt.x, pt.y);
    self.narrow_on_release = null;

    if (button == 3) {
        // A page not yet selected becomes the selection, as in file managers
        if (hit) |p| if (!self.selected.isSet(p)) self.selectOnly(p);
        self.showContextMenu(x, y);
        return;
    }
    if (button != 1) return;
    const page = hit orelse {
        if ((state & (keymap.Mod.CONTROL | keymap.Mod.SHIFT)) == 0) {
            self.selected.unsetAll();
            self.selectionChanged();
        }
        return;
    };
    if (n_press == 2) {
        self.window.leaveOrganize(page);
        return;
    }
    if ((state & keymap.Mod.SHIFT) != 0) {
        self.selectRange(page, (state & keymap.Mod.CONTROL) != 0);
    } else if ((state & keymap.Mod.CONTROL) != 0) {
        self.toggle(page);
    } else if (self.selected.isSet(page)) {
        // Perhaps the start of dragging them all
        self.narrow_on_release = page;
        self.focus = page;
    } else {
        self.selectOnly(page);
    }
}

fn onReleased(_: *c.GtkGestureClick, _: c_int, _: f64, _: f64, userdata: ?*anyopaque) callconv(.c) void {
    const self: *PageGrid = cast(*PageGrid, userdata orelse return);
    if (self.narrow_on_release) |p| if (!self.dragging) self.selectOnly(p);
    self.narrow_on_release = null;
}

fn showContextMenu(self: *PageGrid, x: f64, y: f64) void {
    const root = c.g_menu_new().?;
    defer c.g_object_unref(root);
    const sections = [_][]const struct { [*:0]const u8, [*:0]const u8 }{
        &.{ .{ "Rotate _Left", "grid.rotate-left" }, .{ "Rotate _Right", "grid.rotate-right" } },
        &.{ .{ "_Extract Pages…", "grid.extract" }, .{ "_Delete Pages", "grid.delete" } },
        &.{ .{ "Insert _Blank Page", "grid.insert-blank" }, .{ "_Insert Pages From File…", "grid.insert-file" } },
        &.{.{ "Select _All", "grid.select-all" }},
    };
    for (sections) |entries| {
        const sec = c.g_menu_new().?;
        defer c.g_object_unref(sec);
        for (entries) |e| c.g_menu_append(sec, e[0], e[1]);
        c.g_menu_append_section(root, null, cast(*c.GMenuModel, sec));
    }
    const popover = c.gtk_popover_menu_new_from_model(cast(*c.GMenuModel, root));
    const pop = cast(*c.GtkPopover, popover);
    // In the action group's widget, so the menu finds the "grid" actions
    c.gtk_widget_set_parent(popover, self.canvas);
    c.gtk_popover_set_has_arrow(pop, 0);
    c.gtk_popover_set_position(pop, c.GTK_POS_BOTTOM);
    c.gtk_widget_set_halign(popover, c.GTK_ALIGN_START);
    const rect: c.GdkRectangle = .{ .x = @intFromFloat(x), .y = @intFromFloat(y), .width = 1, .height = 1 };
    c.gtk_popover_set_pointing_to(pop, &rect);
    connect(popover, "closed", &onPopoverClosed, null);
    c.gtk_popover_popup(pop);
}

fn onPopoverClosed(popover: *c.GtkPopover, _: ?*anyopaque) callconv(.c) void {
    // Unparent once the activated item's action has run
    _ = c.g_idle_add_once(&unparentLater, popover);
}

fn unparentLater(data: ?*anyopaque) callconv(.c) void {
    c.gtk_widget_unparent(cast(*c.GtkWidget, data orelse return));
}

fn onDragBegin(gesture: *c.GtkGestureDrag, x: f64, y: f64, userdata: ?*anyopaque) callconv(.c) void {
    const self: *PageGrid = cast(*PageGrid, userdata orelse return);
    const pt = self.contentPoint(x, y);
    self.drag_start_x = x;
    self.drag_start_y = y;
    self.drag_page = self.layout.hitTest(pt.x, pt.y);
    self.dragging = false;
    self.banding = false;
    self.band_x = pt.x;
    self.band_y = pt.y;
    const state = c.gtk_event_controller_get_current_event_state(cast(*c.GtkEventController, gesture));
    self.band_add = (state & keymap.Mod.CONTROL) != 0;
}

fn onDragUpdate(gesture: *c.GtkGestureDrag, dx: f64, dy: f64, userdata: ?*anyopaque) callconv(.c) void {
    const self: *PageGrid = cast(*PageGrid, userdata orelse return);
    const x = self.drag_start_x + dx;
    const y = self.drag_start_y + dy;
    const page = self.drag_page orelse {
        // From empty space, a band
        if (!self.banding) {
            if (c.gtk_drag_check_threshold(self.canvas, @intFromFloat(self.drag_start_x), @intFromFloat(self.drag_start_y), @intFromFloat(x), @intFromFloat(y)) == 0) return;
            _ = c.gtk_gesture_set_state(cast(*c.GtkGesture, gesture), c.GTK_EVENT_SEQUENCE_CLAIMED);
            self.band_base.resize(self.allocator, self.pageCount(), false) catch return;
            self.band_base.unsetAll();
            if (self.band_add) self.band_base.setUnion(self.selected);
            self.banding = true;
        }
        self.drag_x = x;
        self.drag_y = y;
        self.updateBand();
        self.updateAutoscroll();
        return;
    };
    if (!self.dragging) {
        if (c.gtk_drag_check_threshold(self.canvas, @intFromFloat(self.drag_start_x), @intFromFloat(self.drag_start_y), @intFromFloat(x), @intFromFloat(y)) == 0) return;
        _ = c.gtk_gesture_set_state(cast(*c.GtkGesture, gesture), c.GTK_EVENT_SEQUENCE_CLAIMED);
        // Pressing a page with modifiers already chose the selection; without, a page
        // outside it is dragged alone
        if (!self.selected.isSet(page)) self.selectOnly(page);
        self.dragging = true;
    }
    self.drag_x = x;
    self.drag_y = y;
    self.updateAutoscroll();
    Canvas.queueDraw(self.canvas);
}

fn onDragEnd(_: *c.GtkGestureDrag, _: f64, _: f64, userdata: ?*anyopaque) callconv(.c) void {
    const self: *PageGrid = cast(*PageGrid, userdata orelse return);
    if (self.banding) return self.endDrag();
    if (!self.dragging) return;
    const pt = self.contentPoint(self.drag_x, self.drag_y);
    const before = self.layout.insertionAt(pt.x, pt.y).index;
    self.endDrag();
    self.narrow_on_release = null;
    self.moveSelection(before);
}

/// Select what the band touches, with what it adds to
fn updateBand(self: *PageGrid) void {
    if (self.band_base.bit_length != self.pageCount()) return;
    const pt = self.contentPoint(self.drag_x, self.drag_y);
    var buf: [256]usize = undefined;
    self.selected.unsetAll();
    self.selected.setUnion(self.band_base);
    // In slices, as a tall band over small thumbnails can touch many pages
    var y0 = @min(self.band_y, pt.y);
    const y1 = @max(self.band_y, pt.y);
    while (true) {
        const n = self.layout.pagesTouching(self.band_x, y0, pt.x, y1, &buf);
        for (buf[0..n]) |p| self.selected.set(p);
        if (n < buf.len) break;
        // Go on below the last row the slice reached
        y0 = self.layout.rects[buf[n - 1]].y + self.layout.rects[buf[n - 1]].height + 1.0;
        if (y0 > y1) break;
    }
    var it = self.selected.iterator(.{});
    if (it.next()) |first| {
        self.focus = first;
        self.anchor = first;
    }
    self.selectionChanged();
}

fn endDrag(self: *PageGrid) void {
    self.banding = false;
    self.dragging = false;
    self.drag_page = null;
    self.dropping = false;
    self.stopAutoscroll();
    Canvas.queueDraw(self.canvas);
}

/// Scroll while the pointer is near the top or bottom edge
fn updateAutoscroll(self: *PageGrid) void {
    if (self.autoscrollSpeed() == 0.0) return self.stopAutoscroll();
    if (self.autoscroll_source == 0) self.autoscroll_source = c.g_timeout_add(16, &onAutoscroll, self);
}

fn autoscrollSpeed(self: *const PageGrid) f64 {
    if (!self.dragging and !self.dropping and !self.banding) return 0.0;
    const h: f64 = @floatFromInt(Canvas.getViewport(self.canvas).h);
    if (self.drag_y < AUTOSCROLL_EDGE) return -(AUTOSCROLL_EDGE - self.drag_y) / 2.0;
    if (self.drag_y > h - AUTOSCROLL_EDGE) return (self.drag_y - (h - AUTOSCROLL_EDGE)) / 2.0;
    return 0.0;
}

fn onAutoscroll(userdata: ?*anyopaque) callconv(.c) c.gboolean {
    const self: *PageGrid = cast(*PageGrid, userdata orelse return 0);
    const speed = self.autoscrollSpeed();
    if (speed == 0.0) {
        self.autoscroll_source = 0;
        return 0;
    }
    Canvas.scrollBy(self.canvas, 0.0, speed);
    if (self.banding) self.updateBand();
    Canvas.queueDraw(self.canvas);
    return 1;
}

fn stopAutoscroll(self: *PageGrid) void {
    if (self.autoscroll_source != 0) _ = c.g_source_remove(self.autoscroll_source);
    self.autoscroll_source = 0;
}

fn onCtrlScroll(ctrl: *c.GtkEventControllerScroll, _: f64, dy: f64, userdata: ?*anyopaque) callconv(.c) c.gboolean {
    const self: *PageGrid = cast(*PageGrid, userdata orelse return 0);
    const state = c.gtk_event_controller_get_current_event_state(cast(*c.GtkEventController, ctrl));
    if ((state & keymap.Mod.CONTROL) == 0 or dy == 0.0) return 0;
    self.zoom(if (dy < 0.0) ZOOM_STEP else 1.0 / ZOOM_STEP);
    return 1;
}

fn onDropMotion(_: *c.GtkDropTarget, x: f64, y: f64, userdata: ?*anyopaque) callconv(.c) c.GdkDragAction {
    const self: *PageGrid = cast(*PageGrid, userdata orelse return 0);
    self.dropping = true;
    self.drag_x = x;
    self.drag_y = y;
    self.updateAutoscroll();
    Canvas.queueDraw(self.canvas);
    return c.GDK_ACTION_COPY;
}

fn onDropLeave(_: *c.GtkDropTarget, userdata: ?*anyopaque) callconv(.c) void {
    const self: *PageGrid = cast(*PageGrid, userdata orelse return);
    self.endDrag();
}

fn onDrop(_: *c.GtkDropTarget, value: *const c.GValue, x: f64, y: f64, userdata: ?*anyopaque) callconv(.c) c.gboolean {
    const self: *PageGrid = cast(*PageGrid, userdata orelse return 0);
    self.endDrag();
    const list: ?*c.GSList = @ptrCast(@alignCast(c.g_value_get_boxed(value)));
    const pt = self.contentPoint(x, y);
    const at = self.layout.insertionAt(pt.x, pt.y).index;
    const store = c.g_list_store_new(c.g_file_get_type()).?;
    defer c.g_object_unref(store);
    var node = list;
    while (node) |n| : (node = n.next) c.g_list_store_append(store, n.data);
    self.insertFileList(at, cast(*c.GListModel, store));
    return 1;
}

// ---------------- Drawing ----------------

fn onSnapshot(userdata: ?*anyopaque, snapshot: draw.Snapshot, width: c_int, height: c_int) void {
    const self: *PageGrid = cast(*PageGrid, userdata orelse return);
    _ = width;
    if (self.pageCount() == 0) return;
    const scroll = Canvas.getScroll(self.canvas);
    const sy = scroll.y;
    const vis = self.layout.visibleRange(sy, @floatFromInt(height), 0);

    var fg: c.GdkRGBA = undefined;
    c.gtk_widget_get_color(self.canvas, &fg);
    const accent = accentColor();
    const focused = c.gtk_widget_has_focus(self.canvas) != 0;

    for (vis.start..vis.end) |p| {
        const cell = self.layout.cellRect(p);
        const cx: f32 = @floatCast(cell.x - scroll.x);
        const cy: f32 = @floatCast(cell.y - sy);
        const cs: f32 = @floatCast(self.layout.cell);
        const card_h = cs + @as(f32, @floatCast(Layout.LABEL_HEIGHT));
        const lifted = self.dragging and self.selected.isSet(p);

        if (self.selected.isSet(p)) {
            draw.roundedRect(snapshot, cx - CARD_PAD, cy - CARD_PAD, cs + 2 * CARD_PAD, card_h + 2 * CARD_PAD, 12.0, .{ accent.red, accent.green, accent.blue, if (lifted) 0.12 else 0.28 });
        } else if (p == self.current) {
            draw.roundedRect(snapshot, cx - CARD_PAD, cy - CARD_PAD, cs + 2 * CARD_PAD, card_h + 2 * CARD_PAD, 12.0, .{ fg.red, fg.green, fg.blue, 0.08 });
        }
        if (focused and p == self.focus and !self.dragging) {
            draw.border(snapshot, cx - CARD_PAD, cy - CARD_PAD, cs + 2 * CARD_PAD, card_h + 2 * CARD_PAD, 2.0, .{ accent.red, accent.green, accent.blue, 0.8 });
        }

        if (lifted) c.gtk_snapshot_push_opacity(snapshot, 0.35);
        self.drawPage(snapshot, p, @floatCast(self.layout.rects[p].x - scroll.x), @floatCast(self.layout.rects[p].y - sy), 1.0);
        if (lifted) c.gtk_snapshot_pop(snapshot);

        // The page's printed label, or its number
        var num_buf: [24]u8 = undefined;
        const label: [:0]const u8 = (if (self.doc()) |d| d.pageLabel(p) else null) orelse
            (std.fmt.bufPrintSentinel(&num_buf, "{d}", .{p + 1}, 0) catch "");
        c.pango_layout_set_text(self.label, label.ptr, @intCast(label.len));
        var lw: c_int = 0;
        var lh: c_int = 0;
        c.pango_layout_get_pixel_size(self.label, &lw, &lh);
        const lx = cx + (cs - @as(f32, @floatFromInt(lw))) * 0.5;
        const ly = cy + cs + (@as(f32, @floatCast(Layout.LABEL_HEIGHT)) - @as(f32, @floatFromInt(lh))) * 0.5;
        draw.layout(snapshot, self.label, lx, ly, .{ fg.red, fg.green, fg.blue, 0.75 });
    }

    if (self.dragging or self.dropping) self.drawDrop(snapshot, accent);
    if (self.banding) {
        const pt = self.contentPoint(self.drag_x, self.drag_y);
        const x: f32 = @floatCast(@min(self.band_x, pt.x) - scroll.x);
        const y: f32 = @floatCast(@min(self.band_y, pt.y) - sy);
        const w: f32 = @floatCast(@abs(pt.x - self.band_x));
        const h: f32 = @floatCast(@abs(pt.y - self.band_y));
        draw.rect(snapshot, x, y, w, h, .{ accent.red, accent.green, accent.blue, 0.2 });
        draw.border(snapshot, x, y, w, h, 1.0, .{ accent.red, accent.green, accent.blue, 0.8 });
    }
}

fn drawPage(self: *PageGrid, snapshot: draw.Snapshot, p: usize, x: f32, y: f32, scale: f32) void {
    const r = self.layout.rects[p];
    const w: f32 = @as(f32, @floatCast(r.width)) * scale;
    const h: f32 = @as(f32, @floatCast(r.height)) * scale;
    draw.pageShadow(snapshot, x, y, w, h);
    draw.rect(snapshot, x, y, w, h, .{ 1.0, 1.0, 1.0, 1.0 });
    const key = self.keyFor(p);
    if (self.cache.get(key)) |tex| {
        draw.texture(snapshot, tex, x, y, w, h, scale != 1.0);
    } else if (self.cache.getBestFallback(key)) |fb| {
        draw.texture(snapshot, fb.handle, x, y, w, h, true);
    }
}

/// Where the pages dragged or files dropped would go, and the dragged pages under the
/// pointer
fn drawDrop(self: *PageGrid, snapshot: draw.Snapshot, accent: c.GdkRGBA) void {
    const scroll = Canvas.getScroll(self.canvas);
    const pt = self.contentPoint(self.drag_x, self.drag_y);
    const ins = self.layout.insertionAt(pt.x, pt.y);
    draw.roundedRect(snapshot, @floatCast(ins.x - 2.0 - scroll.x), @floatCast(ins.y - scroll.y), 4.0, @floatCast(ins.height), 2.0, .{ accent.red, accent.green, accent.blue, 1.0 });
    if (!self.dragging) return;

    // The page grabbed, half size, with how many are moving
    const page = self.drag_page orelse self.focus;
    const r = self.layout.rects[page];
    const scale: f32 = 0.5;
    const x: f32 = @as(f32, @floatCast(self.drag_x)) - @as(f32, @floatCast(r.width)) * scale * 0.5;
    const y: f32 = @as(f32, @floatCast(self.drag_y)) - @as(f32, @floatCast(r.height)) * scale * 0.5;
    c.gtk_snapshot_push_opacity(snapshot, 0.85);
    self.drawPage(snapshot, page, x, y, scale);
    c.gtk_snapshot_pop(snapshot);
    const n = self.selected.count();
    if (n > 1) {
        var buf: [24]u8 = undefined;
        const text = std.fmt.bufPrintSentinel(&buf, "{d}", .{n}, 0) catch return;
        c.pango_layout_set_text(self.label, text.ptr, @intCast(text.len));
        var lw: c_int = 0;
        var lh: c_int = 0;
        c.pango_layout_get_pixel_size(self.label, &lw, &lh);
        const bw: f32 = @max(@as(f32, @floatFromInt(lh)), @as(f32, @floatFromInt(lw)) + 10.0);
        const bh: f32 = @floatFromInt(lh);
        const bx = x + @as(f32, @floatCast(r.width)) * scale - bw * 0.5;
        const by = y - bh * 0.5;
        draw.roundedRect(snapshot, bx, by, bw, bh, bh * 0.5, .{ accent.red, accent.green, accent.blue, 1.0 });
        draw.layout(snapshot, self.label, bx + (bw - @as(f32, @floatFromInt(lw))) * 0.5, by, .{ 1.0, 1.0, 1.0, 1.0 });
    }
}

fn accentColor() c.GdkRGBA {
    const manager = c.adw_style_manager_get_default();
    const rgba = c.adw_style_manager_get_accent_color_rgba(manager);
    defer c.gdk_rgba_free(rgba);
    return rgba.*;
}

fn onResize(userdata: ?*anyopaque, width: c_int, _: c_int) void {
    const self: *PageGrid = cast(*PageGrid, userdata orelse return);
    if (!self.shown) return;
    self.layout.setViewportWidth(@floatFromInt(width));
    self.relayout();
    if (self.reveal_pending) {
        self.reveal_pending = false;
        self.revealFocus(true);
    }
}

fn onScroll(userdata: ?*anyopaque, _: f64, _: f64) void {
    const self: *PageGrid = cast(*PageGrid, userdata orelse return);
    self.scheduleVisible();
}

fn onScaleChanged(userdata: ?*anyopaque, scale: f64) void {
    const self: *PageGrid = cast(*PageGrid, userdata orelse return);
    self.surface_scale = scale;
    self.scheduleVisible();
    Canvas.queueDraw(self.canvas);
}

test {
    _ = Layout;
}
