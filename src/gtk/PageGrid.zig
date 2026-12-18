//! Organize Pages: a thumbnail grid replacing the page view, to select, reorder, rotate,
//! delete, extract and insert pages. Each change is one undo step.

const std = @import("std");
const Allocator = std.mem.Allocator;
const c = @import("c");

const Document = @import("core").Document;
const Window = @import("Window.zig");
const CacheKey = @import("core").cache.CacheKey;
const Layout = @import("PageGrid/Layout.zig");
const shortcuts = @import("shortcuts.zig");
const menus = @import("menus.zig");
const dialogs = @import("dialogs.zig");
const ui = @import("ui.zig");
const i18n = @import("i18n.zig");
const tr = i18n.tr;
const draw = @import("draw.zig");
const Canvas = @import("Canvas.zig");
const PageLabels = @import("PageLabels.zig");
const numbering = @import("numbering.zig");
const cast = ui.cast;
const connect = ui.connect;
const PageGrid = @This();

const PREFETCH_ROWS: usize = 1;
const PRIORITY_BASE: u32 = 1000;
const ZOOM_STEP: f64 = 1.25;
/// How far the selection card reaches around a cell and its label
const CARD_PAD: f32 = 8.0;
/// Distance from the top or bottom edge at which a drag autoscrolls
const AUTOSCROLL_EDGE: f64 = 48.0;

/// Actions in the "grid" group, for the action bar and context menu
const grid_actions = [_]struct { [*:0]const u8, *const fn (*PageGrid) void }{
    .{ "insert-blank", insertBlank },
    .{ "insert-file", chooseFileToInsertAfterSelection },
    .{ "rotate-left", rotateSelectionLeft },
    .{ "rotate-right", rotateSelectionRight },
    .{ "extract", extractSelection },
    .{ "delete", deleteSelection },
    .{ "select-all", selectAll },
    .{ "number-pages", numberPages },
};

const DragMode = enum {
    none,
    /// The selected pages are dragged to move them
    pages,
    /// A band drawn from empty space selects the pages it touches
    band,
    /// Files are dragged over the grid
    files,
};

allocator: Allocator,
window: *Window,
/// The grid and its action bar
root: *c.GtkWidget,
canvas: *c.GtkWidget,
labels: PageLabels,
/// Badge with the number of dragged pages
badge: *c.PangoLayout,
status: *c.GtkLabel,
actions: *c.GActionMap,
layout: Layout,
surface_scale: f64 = 1.0,
shown: bool = false,
/// Opened before the canvas had a size; centre the focused page once it has
reveal_pending: bool = false,

/// Selected page indices
selected: std.DynamicBitSetUnmanaged = .{},
/// Arrow keys move from here; Shift extends the selection from `anchor` to it
focus: usize = 0,
anchor: usize = 0,
/// Page the view showed when the grid opened
current: usize = 0,

/// Selected page pressed without modifiers; narrowed to on release unless dragged
narrow_on_release: ?usize = null,
/// Drag origin (canvas px), the page under it, and whether it passed the threshold
drag_start_x: f64 = 0.0,
drag_start_y: f64 = 0.0,
drag_page: ?usize = null,
drag_mode: DragMode = .none,
/// The pointer while dragging, in canvas px
drag_x: f64 = 0.0,
drag_y: f64 = 0.0,
/// Band origin (content px), and the selection it adds to with Ctrl
band_x: f64 = 0.0,
band_y: f64 = 0.0,
band_base: std.DynamicBitSetUnmanaged = .{},
/// Tick callback on the canvas while autoscrolling
autoscroll_tick: c.guint = 0,
/// Frame time of the last autoscroll step, µs; 0 before the first
autoscroll_frame_us: i64 = 0,
/// Insertion point for PDFs chosen in the file dialog
insert_at: usize = 0,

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
    ui.setAccessibleLabel(canvas, tr("Organize Pages"));
    const scrolled: *c.GtkScrolledWindow = cast(*c.GtkScrolledWindow, c.gtk_scrolled_window_new());
    c.gtk_scrolled_window_set_policy(scrolled, c.GTK_POLICY_NEVER, c.GTK_POLICY_AUTOMATIC);
    c.gtk_scrolled_window_set_child(scrolled, canvas);
    c.gtk_widget_set_vexpand(cast(*c.GtkWidget, scrolled), 1);

    // Undo, redo and add pages at the start; selection actions at the end
    const bar: *c.GtkActionBar = cast(*c.GtkActionBar, c.gtk_action_bar_new());
    const history = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 0);
    c.gtk_widget_add_css_class(history, "linked");
    c.gtk_box_append(cast(*c.GtkBox, history), barButton("edit-undo-symbolic", tr("Undo"), "win.undo"));
    c.gtk_box_append(cast(*c.GtkBox, history), barButton("edit-redo-symbolic", tr("Redo"), "win.redo"));
    c.gtk_action_bar_pack_start(bar, history);
    c.gtk_action_bar_pack_start(bar, barButton("document-new-symbolic", tr("Insert Blank Page"), "grid.insert-blank"));
    c.gtk_action_bar_pack_start(bar, barButton("list-add-symbolic", tr("Insert Pages From File…"), "grid.insert-file"));
    const status: *c.GtkLabel = cast(*c.GtkLabel, c.gtk_label_new(""));
    c.gtk_widget_add_css_class(cast(*c.GtkWidget, status), "dim-label");
    c.gtk_widget_add_css_class(cast(*c.GtkWidget, status), "numeric");
    c.gtk_action_bar_set_center_widget(bar, cast(*c.GtkWidget, status));
    const delete_btn = barButton("user-trash-symbolic", tr("Delete Pages"), "grid.delete");
    c.gtk_action_bar_pack_end(bar, delete_btn);
    c.gtk_action_bar_pack_end(bar, barButton("document-save-as-symbolic", tr("Extract Pages…"), "grid.extract"));
    c.gtk_action_bar_pack_end(bar, barButton("object-rotate-right-symbolic", tr("Rotate Right"), "grid.rotate-right"));
    c.gtk_action_bar_pack_end(bar, barButton("object-rotate-left-symbolic", tr("Rotate Left"), "grid.rotate-left"));

    const box: *c.GtkBox = cast(*c.GtkBox, c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 0));
    c.gtk_box_append(box, cast(*c.GtkWidget, scrolled));
    c.gtk_box_append(box, cast(*c.GtkWidget, bar));

    const group = c.g_simple_action_group_new().?;
    inline for (grid_actions) |a| {
        const Handler = struct {
            fn activate(_: *c.GSimpleAction, _: ?*c.GVariant, data: ?*anyopaque) callconv(.c) void {
                a[1](cast(*PageGrid, data.?));
            }
        };
        const act = c.g_simple_action_new(a[0], null);
        defer c.g_object_unref(act);
        connect(act, "activate", &Handler.activate, self);
        c.g_action_map_add_action(cast(*c.GActionMap, group), cast(*c.GAction, act));
    }
    c.gtk_widget_insert_action_group(cast(*c.GtkWidget, box), "grid", cast(*c.GActionGroup, group));
    c.g_object_unref(group);

    self.* = .{
        .allocator = allocator,
        .window = window,
        .root = cast(*c.GtkWidget, box),
        .canvas = canvas,
        .labels = .init(allocator, canvas),
        .badge = c.gtk_widget_create_pango_layout(canvas, null).?,
        .status = status,
        .actions = cast(*c.GActionMap, group),
        .layout = Layout.init(allocator),
    };

    connect(ui.onClick(canvas, 0, &onPressed, self), "released", &onReleased, self);
    // Its own keys first, then the shortcuts it shares with the page view
    ui.onKey(canvas, true, &onCanvasKey, self);
    c.gtk_widget_add_controller(canvas, shortcuts.viewController());
    // Right clicks are `onPressed`'s
    ui.onContextMenu(canvas, PageGrid, self, .{ .show = contextMenuAt, .keyboardPoint = contextMenuPoint, .right_click = false });
    _ = ui.onDrag(canvas, 1, &onDragBegin, &onDragUpdate, &onDragEnd, self);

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
    self.labels.deinit();
    c.g_object_unref(self.badge);
    self.selected.deinit(self.allocator);
    self.band_base.deinit(self.allocator);
    self.layout.deinit();
    self.allocator.destroy(self);
}

/// `tip` is already translated
fn barButton(icon: [*:0]const u8, tip: [*:0]const u8, action: [*:0]const u8) *c.GtkWidget {
    const btn = ui.iconButton(icon, tip, &.{});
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

/// Show the grid with `current` selected and scrolled to
pub fn open(self: *PageGrid, current: usize) void {
    self.shown = true;
    self.surface_scale = Canvas.getSurfaceScale(self.canvas);
    self.pagesChanged();
    self.scheduleVisible();
    self.current = @min(current, self.pageCount() -| 1);
    self.selectOnly(self.current);
    if (Canvas.getViewport(self.canvas).h > 1) self.revealFocus(true) else self.reveal_pending = true;
    _ = c.gtk_widget_grab_focus(self.canvas);
}

/// Hide the grid and release its thumbnails
pub fn close(self: *PageGrid) void {
    self.shown = false;
    self.reveal_pending = false;
    // The canvas may already be gone (window teardown), and a hidden grid needs no redraw
    self.dropDrag();
    self.layout.clear();
    self.labels.clear();
    self.selected.resize(self.allocator, 0, false) catch {};
    if (self.window.sidebar.visible and self.window.sidebar.thumb_layout.pageCount() > 0) {
        self.window.thumbs.dropOtherScales(self.window.sidebar.thumb_layout.scaleKey(self.window.sidebar.surface_scale));
    } else {
        self.window.thumbs.clear();
    }
    ui.trimHeap();
}

/// Relayout, keeping the same pages selected; the caller requests renders
pub fn pagesChanged(self: *PageGrid) void {
    if (!self.shown) return;
    const d = self.doc() orelse return;
    self.followPages(d.page_map, d.pageCount());
    self.layout.setPages(d.page_sizes) catch {};
    self.labels.clear();
    const vp = Canvas.getViewport(self.canvas);
    const vp_w = if (vp.w > 1) vp.w else c.gtk_widget_get_width(cast(*c.GtkWidget, self.window.stack));
    if (vp_w > 0) self.layout.setViewportWidth(@floatFromInt(vp_w));
    self.selected.resize(self.allocator, self.pageCount(), false) catch {};
    const last = self.pageCount() -| 1;
    self.focus = @min(self.focus, last);
    self.anchor = @min(self.anchor, last);
    self.current = @min(self.current, last);
    self.applyLayout();
}

fn applyLayout(self: *PageGrid) void {
    Canvas.setVirtualSize(self.canvas, self.layout.total_width, self.layout.total_height);
    self.syncActions();
    Canvas.queueDraw(self.canvas);
}

fn relayout(self: *PageGrid) void {
    self.applyLayout();
    self.scheduleVisible();
}

/// Keep the same pages selected, focused and marked wherever `map` moved them; by
/// position with no map
fn followPages(self: *PageGrid, map: ?[]const ?usize, count: usize) void {
    const m = map orelse return;
    if (m.len != self.selected.bit_length) return;
    var moved = std.DynamicBitSetUnmanaged.initEmpty(self.allocator, count) catch return;
    var it = self.selected.iterator(.{});
    while (it.next()) |p| if (m[p]) |to| moved.set(to);
    self.selected.deinit(self.allocator);
    self.selected = moved;
    if (self.focus < m.len) if (m[self.focus]) |to| {
        self.focus = to;
    };
    if (self.anchor < m.len) if (m[self.anchor]) |to| {
        self.anchor = to;
    };
    if (self.current < m.len) if (m[self.current]) |to| {
        self.current = to;
    };
}

pub fn scheduleVisible(self: *PageGrid) void {
    if (!self.shown or self.pageCount() == 0) return;
    const r = self.window.renderer orelse return;
    const scroll = Canvas.getScroll(self.canvas);
    const vp = Canvas.getViewport(self.canvas);
    const h: f64 = @floatFromInt(vp.h);
    const vis = self.layout.visibleRange(scroll.y, h, PREFETCH_ROWS);
    const center = self.layout.visibleRange(scroll.y + h / 2.0, 0.0, 0).start;
    const q = r.queue(.grid, &self.window.thumbs, center, PRIORITY_BASE);
    defer q.end();
    for (vis.start..vis.end) |p| q.page(p, self.keyFor(p), self.renderScale(p), null);
}

fn renderScale(self: *const PageGrid, p: usize) f32 {
    return @floatCast(self.layout.pageScale(p) * @max(0.5, self.surface_scale));
}

fn keyFor(self: *const PageGrid, p: usize) CacheKey {
    const scaled = @round(@as(f64, self.renderScale(p)) * 1000.0);
    return .{ .page_index = p, .scale_key = @intFromFloat(std.math.clamp(scaled, 1.0, 1e9)) };
}

/// Show thumbnails just rendered
pub fn thumbnailsRendered(self: *PageGrid) void {
    if (self.shown) Canvas.queueDraw(self.canvas);
}

/// Where page `page`'s thumbnail sits, in `relative_to`'s coordinates
pub fn pageRectIn(self: *const PageGrid, page: usize, relative_to: *c.GtkWidget) ?c.graphene_rect_t {
    if (page >= self.layout.rects.len) return null;
    const r = self.layout.rects[page];
    if (c.gtk_widget_get_width(self.canvas) > 1) {
        const zero: c.graphene_point_t = .{ .x = 0, .y = 0 };
        var origin: c.graphene_point_t = undefined;
        if (c.gtk_widget_compute_point(self.canvas, relative_to, &zero, &origin) != 0) {
            const scroll = Canvas.getScroll(self.canvas);
            return .{
                .origin = .{ .x = origin.x + @as(f32, @floatCast(r.x - scroll.x)), .y = origin.y + @as(f32, @floatCast(r.y - scroll.y)) },
                .size = .{ .width = @floatCast(r.width), .height = @floatCast(r.height) },
            };
        }
    }
    const stack_h = @as(f64, @floatFromInt(c.gtk_widget_get_height(cast(*c.GtkWidget, self.window.stack))));
    if (stack_h <= 1) return null;
    const sy = self.layout.scrollToShow(page, 0.0, stack_h);
    return .{
        .origin = .{ .x = @floatCast(r.x), .y = @floatCast(r.y - sy) },
        .size = .{ .width = @floatCast(r.width), .height = @floatCast(r.height) },
    };
}

/// The cached thumbnail texture for `page`, if drawn; returns a new reference
pub fn pageTexture(self: *PageGrid, page: usize) ?*c.GdkTexture {
    if (page >= self.layout.rects.len) return null;
    const key = self.keyFor(page);
    const tex = self.window.thumbs.get(key) orelse
        (if (self.window.thumbs.getBestFallback(key)) |fb| fb.handle else null) orelse return null;
    return cast(*c.GdkTexture, c.g_object_ref(tex));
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

/// Select and show only `page`, for the page entry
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

/// The selected pages, in order; caller frees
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
    ui.setActionEnabled(self.actions, "rotate-left", n > 0);
    ui.setActionEnabled(self.actions, "rotate-right", n > 0);
    ui.setActionEnabled(self.actions, "extract", n > 0);
    ui.setActionEnabled(self.actions, "delete", n > 0 and n < total);
    var buf: [64]u8 = undefined;
    const text = if (n == 0)
        i18n.print(&buf, i18n.trn("%d page", "%d pages", total), .{@as(c_int, @intCast(total))})
    else
        i18n.print(&buf, i18n.trn("%d of %d selected", "%d of %d selected", n), .{ @as(c_int, @intCast(n)), @as(c_int, @intCast(total)) });
    c.gtk_label_set_text(self.status, text.ptr);
}

// ---------------- Changes ----------------

/// After the pages changed, select `first` and the `count` pages after it
fn changed(self: *PageGrid, first: usize, count: usize) void {
    if (first >= self.pageCount()) return;
    self.selected.unsetAll();
    self.selected.setRangeValue(.{ .start = first, .end = @min(self.pageCount(), first + count) }, true);
    self.focus = first;
    self.anchor = first;
    self.selectionChanged();
    self.revealFocus(false);
}

/// Rotate `pages` clockwise by `degrees`; also used by the sidebar's page menu
pub fn rotatePages(self: *PageGrid, pages: []const usize, degrees: i32) void {
    const d = self.doc() orelse return;
    if (pages.len == 0) return;
    // The pages stay in place and selected
    d.rotatePages(pages, degrees) catch return self.window.showDocError(tr("Couldn't rotate the pages"));
}

/// Delete `pages` and select the page after the first; false on failure. Also used by
/// the sidebar's page menu
pub fn deletePages(self: *PageGrid, pages: []const usize) bool {
    const d = self.doc() orelse return false;
    if (pages.len == 0) return false;
    if (pages.len >= d.pageCount()) {
        self.window.showToast(tr("A document needs at least one page"));
        return false;
    }
    d.deletePages(pages) catch {
        self.window.showDocError(tr("Couldn't delete the pages"));
        return false;
    };
    self.changed(@min(pages[0], d.pageCount() - 1), 1);
    return true;
}

/// Rotate the selected pages clockwise by `degrees`
pub fn rotateSelection(self: *PageGrid, degrees: i32) void {
    const pages = self.selection() catch return;
    defer self.allocator.free(pages);
    self.rotatePages(pages, degrees);
}

fn rotateSelectionLeft(self: *PageGrid) void {
    self.rotateSelection(-90);
}

fn rotateSelectionRight(self: *PageGrid) void {
    self.rotateSelection(90);
}

fn deleteSelection(self: *PageGrid) void {
    const pages = self.selection() catch return;
    defer self.allocator.free(pages);
    _ = self.deletePages(pages);
}

fn extractSelection(self: *PageGrid) void {
    const pages = self.selection() catch return;
    defer self.allocator.free(pages);
    // Opens Export, preset to a PDF of those pages
    self.window.tools.extractPages(pages);
}

/// Move the selected pages before page `before`
fn moveSelection(self: *PageGrid, before: usize) void {
    const d = self.doc() orelse return;
    const pages = self.selection() catch return;
    defer self.allocator.free(pages);
    if (pages.len == 0) return;
    // Already contiguous and in place
    const contiguous = pages[pages.len - 1] - pages[0] + 1 == pages.len;
    if (contiguous and before >= pages[0] and before <= pages[pages.len - 1] + 1) return;
    d.movePages(pages, before) catch return self.window.showDocError(tr("Couldn't move the pages"));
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

/// From the first selected page
fn numberPages(self: *PageGrid) void {
    const first = self.selected.findFirstSet() orelse return;
    numbering.show(self.window, first);
}

/// Redraw with labels read anew
pub fn labelsChanged(self: *PageGrid) void {
    self.labels.clear();
    if (self.shown) Canvas.queueDraw(self.canvas);
}

/// A blank page after the selection, as large as the page before it
fn insertBlank(self: *PageGrid) void {
    const d = self.doc() orelse return;
    const at = self.insertionPoint();
    d.insertBlankPage(at, d.page_sizes[at -| 1]) catch return self.window.showDocError(tr("Couldn't insert a page"));
    self.changed(at, 1);
}

fn chooseFileToInsertAfterSelection(self: *PageGrid) void {
    self.chooseFileToInsert(self.insertionPoint());
}

/// Ask for PDFs to insert before page `at`; also used by the sidebar's page menu
pub fn chooseFileToInsert(self: *PageGrid, at: usize) void {
    self.insert_at = at;
    const dialog = dialogs.fileDialog(tr("Insert Pages From"), .pdf);
    defer c.g_object_unref(dialog);
    c.gtk_file_dialog_open_multiple(dialog, cast(*c.GtkWindow, self.window.window), null, &onInsertChosen, self);
}

fn onInsertChosen(source: ?*c.GObject, result: ?*c.GAsyncResult, userdata: ?*anyopaque) callconv(.c) void {
    const self: *PageGrid = cast(*PageGrid, userdata orelse return);
    const files = c.gtk_file_dialog_open_multiple_finish(cast(*c.GtkFileDialog, source orelse return), result, null) orelse return;
    defer c.g_object_unref(files);
    self.insertFileList(self.insert_at, cast(*c.GListModel, files));
}

/// Insert the local files in `files` (GFiles) before page `at`, in order, as one undo step
fn insertFileList(self: *PageGrid, at: usize, files: *c.GListModel) void {
    const d = self.doc() orelse return;
    var paths: std.ArrayList([*:0]const u8) = .empty;
    defer {
        for (paths.items) |p| c.g_free(@constCast(p));
        paths.deinit(self.allocator);
    }
    for (0..c.g_list_model_get_n_items(files)) |i| {
        const file: *c.GFile = cast(*c.GFile, c.g_list_model_get_item(files, @intCast(i)) orelse continue);
        defer c.g_object_unref(file);
        const path = c.g_file_get_path(file) orelse continue;
        paths.append(self.allocator, path) catch {
            c.g_free(path);
            return;
        };
    }
    const inserted = d.insertFiles(at, paths.items) catch
        return self.window.showDocError(tr("Couldn't insert the PDFs"));
    if (inserted > 0) self.changed(at, inserted);
}

// ---------------- Keys ----------------

/// Not while a child has focus
fn onCanvasKey(_: *c.GtkEventControllerKey, keyval: c.guint, _: c.guint, state: c.GdkModifierType, userdata: ?*anyopaque) callconv(.c) c.gboolean {
    const self: *PageGrid = cast(*PageGrid, userdata orelse return 0);
    if (c.gtk_widget_has_focus(self.canvas) == 0) return 0;
    return @intFromBool(self.onKey(keyval, state));
}

/// Handle a key the grid knows; false lets the window have it
fn onKey(self: *PageGrid, keyval: c.guint, state: c.GdkModifierType) bool {
    const ctrl = (state & c.GDK_CONTROL_MASK) != 0;
    const shift = (state & c.GDK_SHIFT_MASK) != 0;
    const n = self.pageCount();
    if (n == 0) return false;
    const cols = self.layout.columns;
    const target: ?usize = switch (keyval) {
        c.GDK_KEY_Left, c.GDK_KEY_h => self.focus -| 1,
        c.GDK_KEY_Right, c.GDK_KEY_l => @min(n - 1, self.focus + 1),
        c.GDK_KEY_Up, c.GDK_KEY_k => if (self.focus >= cols) self.focus - cols else self.focus,
        c.GDK_KEY_Down, c.GDK_KEY_j => if (self.focus + cols < n) self.focus + cols else self.focus,
        c.GDK_KEY_Home, c.GDK_KEY_g => 0,
        c.GDK_KEY_End, c.GDK_KEY_G => n - 1,
        c.GDK_KEY_Page_Up => self.focus -| cols * self.rowsPerPage(),
        c.GDK_KEY_Page_Down => @min(n - 1, self.focus + cols * self.rowsPerPage()),
        else => null,
    };
    if (target) |t| {
        if (ctrl) return false;
        if (shift) self.selectRange(t, false) else self.selectOnly(t);
        self.revealFocus(false);
        self.announceFocus();
        return true;
    }
    switch (keyval) {
        c.GDK_KEY_a => if (ctrl) {
            self.selectAll();
            return true;
        },
        c.GDK_KEY_space => if (!ctrl) {
            self.toggle(self.focus);
            return true;
        },
        c.GDK_KEY_Delete, c.GDK_KEY_BackSpace => if (!ctrl) {
            self.deleteSelection();
            return true;
        },
        c.GDK_KEY_Return, c.GDK_KEY_KP_Enter => {
            self.window.leaveOrganize(self.focus);
            return true;
        },
        c.GDK_KEY_Escape => {
            if (self.drag_mode == .pages) {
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
    return @max(1, @as(usize, @intFromFloat(@floor(h / self.layout.rowPitch()))));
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

    if (button == 3) return self.contextMenuAt(x, y);
    if (button != 1) return;
    const page = hit orelse {
        if ((state & (c.GDK_CONTROL_MASK | c.GDK_SHIFT_MASK)) == 0) {
            self.selected.unsetAll();
            self.selectionChanged();
        }
        return;
    };
    if (n_press == 2) {
        self.window.leaveOrganize(page);
        return;
    }
    if ((state & c.GDK_SHIFT_MASK) != 0) {
        self.selectRange(page, (state & c.GDK_CONTROL_MASK) != 0);
    } else if ((state & c.GDK_CONTROL_MASK) != 0) {
        self.toggle(page);
    } else if (self.selected.isSet(page)) {
        self.narrow_on_release = page;
        self.focus = page;
    } else {
        self.selectOnly(page);
    }
}

fn onReleased(_: *c.GtkGestureClick, _: c_int, _: f64, _: f64, userdata: ?*anyopaque) callconv(.c) void {
    const self: *PageGrid = cast(*PageGrid, userdata orelse return);
    if (self.narrow_on_release) |p| if (self.drag_mode != .pages) self.selectOnly(p);
    self.narrow_on_release = null;
}

/// Screen readers say which page the keys moved to, as the grid draws its pages itself
fn announceFocus(self: *PageGrid) void {
    var buf: [64]u8 = undefined;
    const text = i18n.print(&buf, tr("Page %d of %d"), .{ @as(c_int, @intCast(self.focus + 1)), @as(c_int, @intCast(self.pageCount())) });
    c.gtk_accessible_announce(cast(*c.GtkAccessible, self.canvas), text.ptr, c.GTK_ACCESSIBLE_ANNOUNCEMENT_PRIORITY_MEDIUM);
}

/// A page not yet selected becomes the selection, as in file managers
fn contextMenuAt(self: *PageGrid, x: f64, y: f64) void {
    const pt = self.contentPoint(x, y);
    if (self.layout.hitTest(pt.x, pt.y)) |p| if (!self.selected.isSet(p)) self.selectOnly(p);
    self.showContextMenu(x, y);
}

/// Over the focused page, for the Menu key
fn contextMenuPoint(self: *PageGrid) ?[2]f64 {
    if (self.pageCount() == 0) return null;
    self.revealFocus(false);
    const r = self.layout.cellRect(self.focus);
    const scroll = Canvas.getScroll(self.canvas);
    return .{ r.x + r.width / 2.0 - scroll.x, r.y + r.height / 2.0 - scroll.y };
}

fn showContextMenu(self: *PageGrid, x: f64, y: f64) void {
    const root = c.g_menu_new().?;
    menus.appendSection(root, &.{ .{ i18n.mark("Rotate _Left"), "grid.rotate-left" }, .{ i18n.mark("Rotate _Right"), "grid.rotate-right" } });
    menus.appendSection(root, &.{ .{ i18n.mark("_Extract Pages…"), "grid.extract" }, .{ i18n.mark("_Delete Pages"), "grid.delete" } });
    menus.appendSection(root, &.{ .{ i18n.mark("Insert _Blank Page"), "grid.insert-blank" }, .{ i18n.mark("_Insert Pages From File…"), "grid.insert-file" } });
    menus.appendSection(root, &.{.{ i18n.mark("_Number Pages…"), "grid.number-pages" }});
    menus.appendSection(root, &.{.{ i18n.mark("Select _All"), "grid.select-all" }});
    // On the canvas, inside the action group's widget, so it finds the "grid" actions
    _ = menus.popupMenuAt(self.canvas, root, x, y);
}

fn onDragBegin(gesture: *c.GtkGestureDrag, x: f64, y: f64, userdata: ?*anyopaque) callconv(.c) void {
    const self: *PageGrid = cast(*PageGrid, userdata orelse return);
    const pt = self.contentPoint(x, y);
    self.drag_start_x = x;
    self.drag_start_y = y;
    self.drag_page = self.layout.hitTest(pt.x, pt.y);
    self.drag_mode = .none;
    self.band_x = pt.x;
    self.band_y = pt.y;
    if (self.drag_page == null) {
        const state = c.gtk_event_controller_get_current_event_state(cast(*c.GtkEventController, gesture));
        self.band_base.resize(self.allocator, self.pageCount(), false) catch return;
        self.band_base.unsetAll();
        if ((state & c.GDK_CONTROL_MASK) != 0) self.band_base.setUnion(self.selected);
    }
}

fn onDragUpdate(gesture: *c.GtkGestureDrag, dx: f64, dy: f64, userdata: ?*anyopaque) callconv(.c) void {
    const self: *PageGrid = cast(*PageGrid, userdata orelse return);
    const x = self.drag_start_x + dx;
    const y = self.drag_start_y + dy;
    if (self.drag_mode == .none) {
        if (c.gtk_drag_check_threshold(self.canvas, @intFromFloat(self.drag_start_x), @intFromFloat(self.drag_start_y), @intFromFloat(x), @intFromFloat(y)) == 0) return;
        _ = c.gtk_gesture_set_state(cast(*c.GtkGesture, gesture), c.GTK_EVENT_SEQUENCE_CLAIMED);
        if (self.drag_page) |page| {
            // Modifier presses already set the selection; otherwise an unselected page is
            // dragged alone
            if (!self.selected.isSet(page)) self.selectOnly(page);
            self.drag_mode = .pages;
        } else self.drag_mode = .band;
    }
    self.drag_x = x;
    self.drag_y = y;
    if (self.drag_mode == .band) self.updateBand() else Canvas.queueDraw(self.canvas);
    self.updateAutoscroll();
}

fn onDragEnd(_: *c.GtkGestureDrag, _: f64, _: f64, userdata: ?*anyopaque) callconv(.c) void {
    const self: *PageGrid = cast(*PageGrid, userdata orelse return);
    if (self.drag_mode != .pages) return self.endDrag();
    const pt = self.contentPoint(self.drag_x, self.drag_y);
    const before = self.layout.insertionAt(pt.x, pt.y).index;
    self.endDrag();
    self.narrow_on_release = null;
    self.moveSelection(before);
}

/// Select the pages the band touches, plus the base selection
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
        // Continue below the last row this slice reached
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
    self.dropDrag();
    Canvas.queueDraw(self.canvas);
}

/// Forget the drag without redrawing; `close` can't redraw during window teardown
fn dropDrag(self: *PageGrid) void {
    self.drag_mode = .none;
    self.drag_page = null;
    self.stopAutoscroll();
}

/// Scroll while the pointer is near the top or bottom edge, a step each frame
fn updateAutoscroll(self: *PageGrid) void {
    if (self.autoscrollSpeed() == 0.0) return self.stopAutoscroll();
    if (self.autoscroll_tick != 0) return;
    self.autoscroll_frame_us = 0;
    self.autoscroll_tick = c.gtk_widget_add_tick_callback(self.canvas, &onAutoscroll, self, &onAutoscrollRemoved);
}

/// Canvas px per 60th of a second
fn autoscrollSpeed(self: *const PageGrid) f64 {
    if (self.drag_mode == .none) return 0.0;
    const h: f64 = @floatFromInt(Canvas.getViewport(self.canvas).h);
    if (self.drag_y < AUTOSCROLL_EDGE) return -(AUTOSCROLL_EDGE - self.drag_y) / 2.0;
    if (self.drag_y > h - AUTOSCROLL_EDGE) return (self.drag_y - (h - AUTOSCROLL_EDGE)) / 2.0;
    return 0.0;
}

fn onAutoscroll(_: ?*c.GtkWidget, clock: ?*c.GdkFrameClock, userdata: ?*anyopaque) callconv(.c) c.gboolean {
    const self: *PageGrid = cast(*PageGrid, userdata orelse return 0);
    const speed = self.autoscrollSpeed();
    if (speed == 0.0) return 0;
    // The same speed at any refresh rate; a frame missed long ago doesn't jump
    const now = c.gdk_frame_clock_get_frame_time(clock);
    const frames: f64 = if (self.autoscroll_frame_us == 0) 1.0 else @min(@as(f64, @floatFromInt(now - self.autoscroll_frame_us)) / (1e6 / 60.0), 4.0);
    self.autoscroll_frame_us = now;
    Canvas.scrollBy(self.canvas, 0.0, speed * frames);
    if (self.drag_mode == .band) self.updateBand() else Canvas.queueDraw(self.canvas);
    return 1;
}

fn onAutoscrollRemoved(userdata: ?*anyopaque) callconv(.c) void {
    const self: *PageGrid = cast(*PageGrid, userdata orelse return);
    self.autoscroll_tick = 0;
}

fn stopAutoscroll(self: *PageGrid) void {
    if (self.autoscroll_tick != 0) c.gtk_widget_remove_tick_callback(self.canvas, self.autoscroll_tick);
}

fn onCtrlScroll(ctrl: *c.GtkEventControllerScroll, _: f64, dy: f64, userdata: ?*anyopaque) callconv(.c) c.gboolean {
    const self: *PageGrid = cast(*PageGrid, userdata orelse return 0);
    const state = c.gtk_event_controller_get_current_event_state(cast(*c.GtkEventController, ctrl));
    if ((state & c.GDK_CONTROL_MASK) == 0 or dy == 0.0) return 0;
    self.zoom(if (dy < 0.0) ZOOM_STEP else 1.0 / ZOOM_STEP);
    return 1;
}

fn onDropMotion(_: *c.GtkDropTarget, x: f64, y: f64, userdata: ?*anyopaque) callconv(.c) c.GdkDragAction {
    const self: *PageGrid = cast(*PageGrid, userdata orelse return 0);
    self.drag_mode = .files;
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

fn onSnapshot(userdata: ?*anyopaque, snapshot: draw.Snapshot, _: c_int, height: c_int) void {
    const self: *PageGrid = cast(*PageGrid, userdata orelse return);
    if (self.pageCount() == 0) return;
    const scroll = Canvas.getScroll(self.canvas);
    const sy = scroll.y;
    const vis = self.layout.visibleRange(sy, @floatFromInt(height), 0);

    var fg: c.GdkRGBA = undefined;
    c.gtk_widget_get_color(self.canvas, &fg);
    const accent = ui.accentColor();
    const focused = c.gtk_widget_has_focus(self.canvas) != 0;

    for (vis.start..vis.end) |p| {
        const cell = self.layout.cellRect(p);
        const cx: f32 = @floatCast(cell.x - scroll.x);
        const cy: f32 = @floatCast(cell.y - sy);
        const cs: f32 = @floatCast(self.layout.cell);
        const card_h = cs + @as(f32, @floatCast(Layout.LABEL_HEIGHT));
        const lifted = self.drag_mode == .pages and self.selected.isSet(p);

        const card_x = cx - CARD_PAD;
        const card_y = cy - CARD_PAD;
        const card_w = cs + 2 * CARD_PAD;
        const card_hp = card_h + 2 * CARD_PAD;
        if (self.selected.isSet(p)) {
            draw.roundedRect(snapshot, card_x, card_y, card_w, card_hp, 12.0, draw.withAlpha(accent, if (lifted) 0.12 else 0.28));
        } else if (p == self.current) {
            draw.roundedRect(snapshot, card_x, card_y, card_w, card_hp, 12.0, draw.withAlpha(fg, 0.08));
        }
        if (focused and p == self.focus and self.drag_mode != .pages) {
            draw.border(snapshot, card_x, card_y, card_w, card_hp, 2.0, draw.withAlpha(accent, 0.8));
        }

        if (lifted) c.gtk_snapshot_push_opacity(snapshot, 0.35);
        self.drawPage(snapshot, p, @floatCast(self.layout.rects[p].x - scroll.x), @floatCast(self.layout.rects[p].y - sy), 1.0);
        if (lifted) c.gtk_snapshot_pop(snapshot);

        if (self.labels.get(self.doc(), p)) |l| {
            const ly = cy + cs + (@as(f32, @floatCast(Layout.LABEL_HEIGHT)) - l.h) * 0.5;
            draw.layout(snapshot, l.layout, cx + (cs - l.w) * 0.5, ly, draw.withAlpha(fg, 0.75));
        }
    }

    if (self.drag_mode == .pages or self.drag_mode == .files) self.drawDrop(snapshot, accent);
    if (self.drag_mode == .band) {
        const pt = self.contentPoint(self.drag_x, self.drag_y);
        const x: f32 = @floatCast(@min(self.band_x, pt.x) - scroll.x);
        const y: f32 = @floatCast(@min(self.band_y, pt.y) - sy);
        const w: f32 = @floatCast(@abs(pt.x - self.band_x));
        const h: f32 = @floatCast(@abs(pt.y - self.band_y));
        draw.rect(snapshot, x, y, w, h, draw.withAlpha(accent, 0.2));
        draw.border(snapshot, x, y, w, h, 1.0, draw.withAlpha(accent, 0.8));
    }
}

fn drawPage(self: *PageGrid, snapshot: draw.Snapshot, p: usize, x: f32, y: f32, scale: f32) void {
    const r = self.layout.rects[p];
    const w: f32 = @as(f32, @floatCast(r.width)) * scale;
    const h: f32 = @as(f32, @floatCast(r.height)) * scale;
    draw.paper(snapshot, x, y, w, h, draw.white);
    ui.drawCached(snapshot, &self.window.thumbs, self.keyFor(p), x, y, w, h, scale != 1.0);
}

/// Draw the drop marker, and the dragged pages under the pointer
fn drawDrop(self: *PageGrid, snapshot: draw.Snapshot, accent: c.GdkRGBA) void {
    const scroll = Canvas.getScroll(self.canvas);
    const pt = self.contentPoint(self.drag_x, self.drag_y);
    const ins = self.layout.insertionAt(pt.x, pt.y);
    draw.roundedRect(snapshot, @floatCast(ins.x - 2.0 - scroll.x), @floatCast(ins.y - scroll.y), 4.0, @floatCast(ins.height), 2.0, draw.withAlpha(accent, 1.0));
    if (self.drag_mode != .pages) return;

    // The grabbed page at half size, with a count badge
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
        c.pango_layout_set_text(self.badge, text.ptr, @intCast(text.len));
        var tw: c_int = 0;
        var th: c_int = 0;
        c.pango_layout_get_pixel_size(self.badge, &tw, &th);
        const w: f32 = @floatFromInt(tw);
        const h: f32 = @floatFromInt(th);
        const bw = @max(h, w + 10.0);
        const bx = x + @as(f32, @floatCast(r.width)) * scale - bw * 0.5;
        const by = y - h * 0.5;
        draw.roundedRect(snapshot, bx, by, bw, h, h * 0.5, draw.withAlpha(accent, 1.0));
        draw.layout(snapshot, self.badge, bx + (bw - w) * 0.5, by, .{ 1.0, 1.0, 1.0, 1.0 });
    }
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
