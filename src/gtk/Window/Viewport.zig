//! Main document canvas: rendering, layout/zoom/scroll navigation, hit-testing, hover, and input gestures.
//! Functions take the `Window`; the fields are gesture and idle state private to this file.
const Viewport = @This();

const std = @import("std");
const c = @import("c");

const Document = @import("core").Document;
const PageLink = Document.PageLink;
const SelectionRect = Document.SelectionRect;
const Layout = @import("core").Layout;
const ZoomMode = Layout.ZoomMode;
const geometry = @import("core").geometry;
const PointPt = geometry.PointPt;
const CacheKey = @import("core").cache.CacheKey;
const Canvas = @import("../Canvas.zig");
const PagePane = @import("../PagePane.zig");
const Annotator = @import("../Annotator.zig");
const Window = @import("../Window.zig");
const ContextActions = @import("ContextActions.zig");
const recents = @import("../recents.zig");
const draw = @import("../draw.zig");
const ui = @import("../ui.zig");
const i18n = @import("../i18n.zig");
const tr = i18n.tr;
const cast = ui.cast;
const connect = ui.connect;

zoom_label_idle: c.guint = 0,
page_info_idle: c.guint = 0,
press_x: f64 = 0.0,
press_y: f64 = 0.0,
flip_accum: f64 = 0.0,
flip_blocked: bool = false,
pinch_start_zoom: f64 = 1.0,
drag_start_scroll_x: f64 = 0.0,
drag_start_scroll_y: f64 = 0.0,
panning: bool = false,

pub fn deinit(self: *Viewport) void {
    ui.removeSource(&self.zoom_label_idle);
    ui.removeSource(&self.page_info_idle);
}

const FlipDir = enum { next, prev };

/// Touchpad scroll distance past a row edge required to flip rows in single-row mode, in CSS px.
const FLIP_THRESHOLD_PX: f64 = 80.0;

/// Top of the viewport: a page index and fraction down that page.
const ReadingAnchor = struct { page: usize, fraction: f64 };

/// Create the main document `Canvas` wired to viewport callbacks.
pub fn createCanvas(w: *Window) *c.GtkWidget {
    const cb: Canvas.Callbacks = .{
        .on_snapshot = onCanvasSnapshot,
        .on_resize = onCanvasResize,
        .on_scroll = onCanvasScroll,
        .on_scale_changed = onCanvasScaleChanged,
    };
    const canvas = Canvas.create(cb, w);
    ui.setAccessibleLabel(canvas, tr("Pages"));
    connect(canvas, "map", &onCanvasMap, w);
    return canvas;
}

/// Attach pointer, tooltip, scroll, zoom, click, selection-drag, image-drag, and pan controllers.
pub fn connectControllers(w: *Window, scrolled: *c.GtkScrolledWindow) void {
    const canvas = w.canvas;

    const motion_ctrl: *c.GtkEventController = c.gtk_event_controller_motion_new().?;
    connect(motion_ctrl, "motion", &onPointerMotion, w);
    connect(motion_ctrl, "enter", &onPointerMotion, w);
    connect(motion_ctrl, "leave", &onPointerLeave, w);
    c.gtk_widget_add_controller(canvas, motion_ctrl);

    c.gtk_widget_set_has_tooltip(canvas, 1);
    connect(canvas, "query-tooltip", &onCanvasTooltip, w);

    // Capture phase so Ctrl+Scroll zooms before GtkScrolledWindow consumes the event.
    const scroll_ctrl: *c.GtkEventController = c.gtk_event_controller_scroll_new(
        c.GTK_EVENT_CONTROLLER_SCROLL_VERTICAL,
    ).?;
    c.gtk_event_controller_set_propagation_phase(scroll_ctrl, c.GTK_PHASE_CAPTURE);
    connect(scroll_ctrl, "scroll", &onCtrlScroll, w);
    c.gtk_widget_add_controller(cast(*c.GtkWidget, scrolled), scroll_ctrl);

    // On the canvas so non-continuous row flips see scrolling before GtkScrolledWindow.
    const flip_ctrl: *c.GtkEventController = c.gtk_event_controller_scroll_new(
        c.GTK_EVENT_CONTROLLER_SCROLL_VERTICAL,
    ).?;
    connect(flip_ctrl, "scroll", &onFlipScroll, w);
    connect(flip_ctrl, "scroll-end", &onFlipScrollEnd, w);
    c.gtk_widget_add_controller(canvas, flip_ctrl);

    const zoom_gesture: *c.GtkGesture = c.gtk_gesture_zoom_new().?;
    connect(zoom_gesture, "begin", &onPinchBegin, w);
    connect(zoom_gesture, "scale-changed", &onPinchScaleChanged, w);
    c.gtk_widget_add_controller(canvas, cast(*c.GtkEventController, zoom_gesture));

    // Button 0 listens to all buttons: 1 follows links/focuses, 3 opens context menu, 8/9 navigate history.
    const click_gesture = ui.onClick(canvas, 0, &onCanvasClick, w);
    // Right clicks are handled in `onCanvasClick` after annotator pre-click handling.
    ui.onContextMenu(canvas, Window, w, .{
        .show = Window.showContextMenu,
        .keyboardPoint = Window.contextMenuPoint,
        .right_click = false,
    });

    const select_drag = ui.onDrag(canvas, 1, &onSelectDragBegin, &onSelectDragUpdate, &onSelectDragEnd, w);
    // Grouped so presses claimed by drag still count toward double/triple clicks.
    c.gtk_gesture_group(click_gesture, select_drag);

    const image_drag: *c.GtkDragSource = c.gtk_drag_source_new().?;
    c.gtk_drag_source_set_actions(image_drag, c.GDK_ACTION_COPY);
    connect(image_drag, "prepare", &ContextActions.onImageDragPrepare, w);
    c.gtk_widget_add_controller(canvas, cast(*c.GtkEventController, image_drag));

    _ = ui.onDrag(canvas, 2, &onDragBegin, &onDragUpdate, &onDragEnd, w);
}

// ---- Coordinates, Scroll, Zoom & Navigation ----

pub fn scrollPos(w: *const Window) geometry.ScrollPos {
    return Canvas.getScroll(w.canvas);
}

pub fn currentPage(w: *const Window) usize {
    return w.layout.currentPage(scrollPos(w).y, w.layout.viewport_height);
}

pub fn hitTestViewport(w: *const Window, vx: f64, vy: f64) ?Layout.HitResult {
    const pos = scrollPos(w);
    return w.layout.hitTest(vx + pos.x, vy + pos.y);
}

pub fn viewportToPagePt(w: *const Window, page: usize, vx: f64, vy: f64) PointPt {
    const scroll = scrollPos(w);
    return w.layout.docToClampedPagePt(page, vx + scroll.x, vy + scroll.y);
}

pub fn screenRect(w: *const Window, page: usize, r: SelectionRect, min_size_pt: f32) ?geometry.ViewRect {
    if (page >= w.layout.pageCount()) return null;
    const pr = w.layout.page_rects[page];
    const scroll = scrollPos(w);
    return w.layout.pageRectToScreen(page, @floatCast(pr.x - scroll.x), @floatCast(pr.y - scroll.y), r, min_size_pt);
}

pub fn spotAt(w: *const Window, fraction: f64) Layout.Spot {
    return w.layout.spotAtY(scrollPos(w).y + fraction * w.layout.viewport_height);
}

pub fn scrollToSpot(w: *Window, page: usize, y_pt: f32, fraction: f64) void {
    if (w.layout.pageCount() == 0) return;
    const y = w.layout.yOfSpot(page, y_pt) - fraction * w.layout.viewport_height;
    scrollToView(w, scrollPos(w).x, @max(0, y), @min(page, w.layout.pageCount() - 1));
}

fn readingAnchor(w: *const Window, scroll_y: f64) ?ReadingAnchor {
    if (w.layout.pageCount() == 0) return null;
    const page = w.layout.pageAtY(scroll_y);
    const r = w.layout.page_rects[page];
    if (r.height <= 0) return null;
    return .{ .page = page, .fraction = (scroll_y - r.y) / r.height };
}

pub fn anchorScrollY(w: *const Window, anchor: ?ReadingAnchor) f64 {
    const a = anchor orelse return 0.0;
    const r = w.layout.page_rects[@min(a.page, w.layout.pageCount() - 1)];
    return @max(0.0, r.y + a.fraction * r.height);
}

pub fn readingPosition(w: *const Window) ?recents.Position {
    if (c.gtk_widget_get_mapped(w.canvas) == 0) if (w.unshown_position) |p| return p;
    const a = readingAnchor(w, scrollPos(w).y) orelse return null;
    return .{
        .page = @intCast(a.page),
        .fraction = @floatCast(std.math.clamp(a.fraction, 0.0, 1.0)),
    };
}

pub fn showReadingPosition(w: *Window, pos: recents.Position) void {
    if (c.gtk_widget_get_mapped(w.canvas) == 0) w.unshown_position = pos;
    const n = w.layout.pageCount();
    if (n == 0) return;
    const page: usize = @min(pos.page, n - 1);
    const y = anchorScrollY(w, .{ .page = page, .fraction = pos.fraction });
    scrollToView(w, scrollPos(w).x, y, page);
}

pub fn viewKey(w: *const Window, page_index: usize, scale_key: u32) CacheKey {
    return PagePane.viewKey(&w.layout, page_index, scale_key, w.dark_mode);
}

pub fn pageDrawn(w: *Window, page_index: usize) bool {
    const size = w.layout.pagePixelSize(page_index, w.surface_scale);
    const key = viewKey(w, page_index, w.layout.scaleKey(w.surface_scale));
    if (!size.needsTiles()) return w.cache.contains(key);
    const scroll = scrollPos(w);
    return PagePane.tilesDrawn(&w.cache, key, w.layout.visibleTiles(page_index, size, scroll.x, scroll.y));
}

/// Owned reference to the top visible page's whole texture (cached or rendered when tiled), or null when rotated.
pub fn pageInViewTexture(w: *Window) ?*c.GdkTexture {
    if (w.layout.rotation_deg != 0) return null;
    const pos = readingPosition(w) orelse return null;
    const key = viewKey(w, pos.page, w.layout.scaleKey(w.surface_scale));
    if (w.cache.get(key)) |texture| return cast(*c.GdkTexture, c.g_object_ref(texture));
    if (w.cache.getBestFallback(key)) |fb| return cast(*c.GdkTexture, c.g_object_ref(fb.handle));
    const doc = w.doc orelse return null;
    // Pages rendered only as tiles (> TILE_THRESHOLD_PX) have no whole-page entry in `w.cache`.
    const r = w.layout.page_rects[pos.page];
    const scale = w.surface_scale;
    const max_side: f64 = 1024.0;
    const fit = @min(1.0, max_side / @max(1.0, @max(r.width * scale, r.height * scale)));
    const pw: u31 = @intFromFloat(@max(1.0, @round(r.width * scale * fit)));
    const ph: u31 = @intFromFloat(@max(1.0, @round(r.height * scale * fit)));
    const pix = doc.renderPageTransient(doc.root_ctx, pos.page, pw, ph, w.dark_mode) orelse return null;
    return draw.textureFromRgba(pix.samples, pix.len, pix.width, pix.height, pix.stride, true, &Document.freeSamples);
}

pub fn scheduleVisibleRenders(w: *Window) void {
    const r = w.renderer orelse return;
    if (w.organizing()) return;
    PagePane.queueVisible(r, &w.cache, &w.layout, w.surface_scale, scrollPos(w), w.dark_mode);
}

fn scheduleAllRenders(w: *Window) void {
    scheduleVisibleRenders(w);
    w.sidebar.scheduleVisibleThumbnails();
    if (w.page_grid) |pg| pg.scheduleVisible();
    Canvas.queueDraw(w.canvas);
}

pub fn restartRenders(w: *Window) void {
    if (w.renderer) |r| r.dropQueued();
    scheduleAllRenders(w);
}

/// Apply a layout change: drop queued renders, resize canvas, scroll, update zoom label, and re-queue.
pub fn relayout(w: *Window, scroll_x: f64, scroll_y: f64) void {
    if (w.renderer) |r| r.dropQueued();
    Canvas.setVirtualSize(w.canvas, w.layout.total_width, w.layout.total_height);
    applyBand(w);
    Canvas.setScroll(w.canvas, scroll_x, scroll_y);
    updateZoomLabel(w);
    scheduleAllRenders(w);
    w.comparing.zoomChanged();
}

fn applyBand(w: *Window) void {
    if (w.layout.continuous or w.layout.pageCount() == 0) return Canvas.setBand(w.canvas, null);
    w.shown_row = w.layout.rowStart(@min(w.shown_row, w.layout.pageCount() - 1));
    Canvas.setBand(w.canvas, w.layout.rowBand(w.shown_row));
}

pub fn scrollToView(w: *Window, x: f64, y: f64, page: ?usize) void {
    if (!w.layout.continuous) w.shown_row = page orelse w.layout.pageAtY(y);
    applyBand(w);
    Canvas.setScroll(w.canvas, x, y);
}

pub fn scrollVertically(w: *Window, dy: f64) void {
    if (edgeDirection(w, dy)) |dir| return flipRow(w, dir);
    Canvas.scrollBy(w.canvas, 0.0, dy);
}

fn edgeDirection(w: *Window, dy: f64) ?FlipDir {
    if (w.layout.continuous or w.layout.pageCount() == 0) return null;
    const y = scrollPos(w).y;
    const band = Canvas.getBand(w.canvas);
    if (dy > 0 and y + w.layout.viewport_height >= band.bottom - 0.5) return .next;
    if (dy < 0 and y <= band.top + 0.5) return .prev;
    return null;
}

fn flipRow(w: *Window, dir: FlipDir) void {
    const n = w.layout.pageCount();
    const start = w.layout.rowStart(w.shown_row);
    const target = switch (dir) {
        .next => w.layout.rowEnd(start),
        .prev => if (start == 0) n else w.layout.rowStart(start - 1),
    };
    if (target >= n) return;
    w.shown_row = target;
    applyBand(w);
    const band = w.layout.rowBand(target);
    const y = if (dir == .next) band.top else band.bottom - w.layout.viewport_height;
    Canvas.setScroll(w.canvas, scrollPos(w).x, y);
}

pub fn zoomAtCenter(w: *Window, new_mode: ZoomMode, manual_zoom: f64) void {
    applyZoom(w, new_mode, manual_zoom, w.layout.viewport_width * 0.5, w.layout.viewport_height * 0.5);
}

fn applyZoom(w: *Window, new_mode: ZoomMode, manual_zoom: f64, anchor_x: f64, anchor_y: f64) void {
    if (w.doc == null) return;

    const scroll = scrollPos(w);
    const old_zoom = w.layout.zoom;
    const old_total_w = w.layout.total_width;
    const old_top = w.layout.rowBand(w.shown_row).top;

    switch (new_mode) {
        .fit_width => w.layout.setZoomMode(.fit_width),
        .fit_page => w.layout.setZoomMode(.fit_page),
        .manual => w.layout.setManualZoom(manual_zoom),
    }

    var new_pos = Layout.zoomAnchorScroll(
        scroll.x,
        scroll.y,
        old_zoom,
        w.layout.zoom,
        anchor_x,
        anchor_y,
        old_total_w,
        w.layout.total_width,
    );
    if (!w.layout.continuous) {
        const ratio = w.layout.zoom / old_zoom;
        const new_top = w.layout.rowBand(w.shown_row).top;
        new_pos.y = new_top + (scroll.y + anchor_y - old_top) * ratio - anchor_y;
    }

    relayout(w, new_pos.x, new_pos.y);
}

pub fn rotateView(w: *Window, delta_deg: i32) void {
    if (w.layout.pageCount() == 0) return;
    const cur_page = currentPage(w);
    w.selection.clear(w.allocator);
    w.layout.rotateBy(delta_deg);
    w.syncPresentButton();
    relayout(w, 0.0, w.layout.pageTopScrollY(cur_page));
}

pub fn changePageLayout(w: *Window, comptime field: []const u8, toast_on: [*:0]const u8, toast_off: [*:0]const u8) void {
    const on = !@field(w.layout, field);
    @field(w.layout, field) = on;
    w.syncLayoutToggles();
    if (w.layout.pageCount() == 0) return;
    const cur_page = currentPage(w);
    w.layout.recompute();
    w.shown_row = cur_page;
    relayout(w, 0.0, w.layout.pageTopScrollY(cur_page));
    w.showToast(if (on) toast_on else toast_off);
}

pub fn jumpTo(w: *Window, page_index: usize, y_pt: f32) void {
    jumpToLocation(w, page_index, y_pt, false);
    _ = c.gtk_widget_grab_focus(w.canvas);
}

pub fn jumpToLocation(w: *Window, page_index: usize, y_pt: f32, record_history: bool) void {
    if (w.layout.pageCount() == 0) return;
    const scroll = scrollPos(w);
    if (record_history) {
        w.history.push(scroll);
        w.marks.recordJump(scroll);
        w.syncHistoryActions();
    }
    const y = if (y_pt > 0.0)
        w.layout.pagePointScrollY(page_index, y_pt)
    else
        w.layout.pageTopScrollY(page_index);
    scrollToView(w, scroll.x, y, page_index);
}

pub fn jumpToPage(w: *Window, page_index: usize) void {
    jumpToLocation(w, page_index, 0.0, true);
}

/// Defer zoom button tooltip/icon update to idle (widgets must not mutate during size allocation).
pub fn updateZoomLabel(w: *Window) void {
    if (w.viewport.zoom_label_idle == 0) w.viewport.zoom_label_idle = c.g_idle_add(&onZoomLabelIdle, w);
}

fn onZoomLabelIdle(userdata: ?*anyopaque) callconv(.c) c.gboolean {
    const w: *Window = cast(*Window, userdata orelse return c.G_SOURCE_REMOVE);
    w.viewport.zoom_label_idle = 0;
    var buf: [96]u8 = undefined;
    const pct: u32 = @intFromFloat(@round(w.layout.zoom * 100.0));
    const now: [*:0]const u8, const next: [*:0]const u8, const icon: [*:0]const u8 = switch (w.layout.zoom_mode) {
        .fit_width => .{ tr("Fit Width"), tr("Fit Page"), "zoom-fit-best-symbolic" },
        .fit_page => .{ tr("Fit Page"), "100%", "zoom-original-symbolic" },
        .manual => .{ tr("Zoom"), tr("Fit Width"), "object-flip-horizontal-symbolic" },
    };
    // Translators: the zoom button's tooltip, e.g. "Fit Width 85%, Next: Fit Page"
    const tip_z = i18n.print(&buf, tr("%s %d%%, Next: %s"), .{ now, @as(c_int, @intCast(pct)), next });
    c.gtk_widget_set_tooltip_text(cast(*c.GtkWidget, w.zoom_button), tip_z.ptr);
    c.gtk_button_set_icon_name(w.zoom_button, icon);
    return c.G_SOURCE_REMOVE;
}

// ---- Canvas Rendering & Drain ----

fn onCanvasSnapshot(userdata: ?*anyopaque, snapshot: draw.Snapshot, width: c_int, height: c_int) void {
    const w: *Window = cast(*Window, userdata orelse return);
    draw.rect(snapshot, 0, 0, @floatFromInt(width), @floatFromInt(height), .{ 0.16, 0.16, 0.18, 1.0 });
    if (w.layout.pageCount() == 0) return;

    const scroll = scrollPos(w);
    const s_key = w.layout.scaleKey(w.surface_scale);
    const vis = w.layout.visibleRange(scroll.y, @floatFromInt(height), 0);

    const matches = w.search.search.matches.items;
    var match_cursor = w.search.search.firstOnOrAfter(vis.start);

    var p = vis.start;
    while (p < vis.end) : (p += 1) {
        const at = PagePane.drawPage(snapshot, &w.cache, &w.layout, viewKey(w, p, s_key), w.surface_scale, scroll, w.dark_mode);
        const rx = at.x;
        const ry = at.y;

        if (w.doc) |doc| if (doc.isPdf()) drawFillableFields(w, snapshot, doc, p, rx, ry);
        if (w.show_links) if (w.doc) |doc| drawLinks(w, snapshot, doc, p, rx, ry);

        while (match_cursor < matches.len and matches[match_cursor].page_index == p) : (match_cursor += 1) {
            const m = matches[match_cursor];
            const color: draw.Color = if (w.search.search.current == match_cursor) .{ 1.0, 0.48, 0.0, 0.55 } else .{ 1.0, 0.85, 0.0, 0.35 };
            for (0..1 + m.more.len) |k| {
                const hr = w.layout.pageRectToScreen(p, rx, ry, if (k == 0) m.rect else m.more[k - 1], 2.0);
                draw.rect(snapshot, hr.x, hr.y, hr.w, hr.h, color);
            }
        }

        // Group opacity avoids darker bands where adjacent line selection rectangles overlap.
        if (w.selection.isOn(p)) {
            const color = w.annotator.selectionColor();
            c.gtk_snapshot_push_opacity(snapshot, color[3]);
            for (w.selection.rects) |r| {
                const hr = w.layout.pageRectToScreen(p, rx, ry, r, 1.0);
                draw.rect(snapshot, hr.x, hr.y, hr.w, hr.h, .{ color[0], color[1], color[2], 1.0 });
            }
            c.gtk_snapshot_pop(snapshot);
        }
        if (w.selection.page == p) if (w.selection.box()) |box| {
            const r = w.layout.pageRectToScreen(p, rx, ry, box, 0.0);
            const color = w.annotator.selectionColor();
            draw.rect(snapshot, r.x, r.y, r.w, r.h, .{ color[0], color[1], color[2], color[3] * 0.4 });
            draw.rectOutline(snapshot, r.x, r.y, r.w, r.h, 1.0, .{ color[0], color[1], color[2], 0.9 });
        };

        w.comparing.drawPage(snapshot, .new, p, rx, ry, &w.layout);
        w.annotator.drawPage(snapshot, p, rx, ry);
    }
    w.annotator.drawSelection(snapshot);
    w.link_hints.drawHints(w, snapshot);
}

fn drawFillableFields(w: *Window, snapshot: draw.Snapshot, doc: *Document, page: usize, rx: f32, ry: f32) void {
    const fill = draw.rgba3(draw.accent, 0.12);
    const edge = draw.rgba3(draw.accent, 0.55);
    const annots = doc.cachedPageAnnots(page) orelse return listPageInfoLater(w);
    for (annots) |a| {
        if (!Annotator.isActionable(a)) continue;
        if (doc.hidden_annot) |h| if (h.page_index == page and h.obj_num == a.obj_num) continue;
        const r = w.layout.pageRectToScreen(page, rx, ry, a.rect, 0.0);
        draw.rect(snapshot, r.x, r.y, r.w, r.h, fill);
        draw.border(snapshot, r.x, r.y, r.w, r.h, 1.0, edge);
    }
}

fn drawLinks(w: *Window, snapshot: draw.Snapshot, doc: *Document, page: usize, rx: f32, ry: f32) void {
    const fill = [4]f32{ 0.15, 0.64, 0.41, 0.12 };
    const edge = [4]f32{ 0.15, 0.64, 0.41, 0.7 };
    const links = doc.cachedPageLinks(page) orelse return listPageInfoLater(w);
    for (links) |lnk| {
        const r = w.layout.pageRectToScreen(page, rx, ry, lnk.rect, 0.0);
        draw.rect(snapshot, r.x, r.y, r.w, r.h, fill);
        draw.border(snapshot, r.x, r.y, r.w, r.h, 1.0, edge);
    }
}

fn listPageInfoLater(w: *Window) void {
    if (w.viewport.page_info_idle == 0) w.viewport.page_info_idle = c.g_idle_add(&onPageInfoIdle, w);
}

/// Whether any of what's asked for had to be read
fn loadPageInfo(doc: *Document, page: usize, annots: bool, links: bool) bool {
    const read_annots = annots and doc.cachedPageAnnots(page) == null;
    const read_links = links and doc.cachedPageLinks(page) == null;
    if (read_annots) _ = doc.getPageAnnots(page);
    if (read_links) _ = doc.getPageLinks(page);
    return read_annots or read_links;
}

fn onPageInfoIdle(userdata: ?*anyopaque) callconv(.c) c.gboolean {
    const w: *Window = cast(*Window, userdata orelse return c.G_SOURCE_REMOVE);
    w.viewport.page_info_idle = 0;
    const doc = w.doc orelse return c.G_SOURCE_REMOVE;
    var loaded = false;
    const vis = w.layout.visibleRange(scrollPos(w).y, w.layout.viewport_height, 0);
    for (vis.start..vis.end) |p| {
        loaded = loadPageInfo(doc, p, doc.isPdf(), w.show_links) or loaded;
    }
    if (w.pointer_inside) if (hitTestViewport(w, w.pointer_x, w.pointer_y)) |at| {
        loaded = loadPageInfo(doc, at.page_index, true, true) or loaded;
    };
    if (loaded) Canvas.queueDraw(w.canvas);
    if (w.pointer_inside) {
        readHoveredText(w);
        refreshHover(w);
    }
    return c.G_SOURCE_REMOVE;
}

pub fn onRenderCompletedIdle(userdata: ?*anyopaque) callconv(.c) void {
    const w: *Window = cast(*Window, userdata orelse return);
    const r = w.renderer orelse return;
    const Ctx = struct {
        w: *Window,
        visible: geometry.PageRange,
        redraw: *bool,
    };
    var redraw = false;
    const res = PagePane.drainCompleted(
        r,
        &w.completed_scratch,
        &w.cache,
        &w.thumbs,
        Ctx{
            .w = w,
            .visible = w.layout.visibleRange(scrollPos(w).y, w.layout.viewport_height, 0),
            .redraw = &redraw,
        },
        struct {
            fn onView(ctx: Ctx, page: usize) void {
                if (page >= ctx.visible.start and page < ctx.visible.end) ctx.redraw.* = true;
                ctx.w.annotator.pageRendered(page);
            }
        }.onView,
    );
    if (res.dropped_stale) scheduleAllRenders(w);
    if (redraw) Canvas.queueDraw(w.canvas);
    if (res.view) {
        readHoveredText(w);
        w.page_zoom.viewRendered();
    }
    if (res.thumbs) {
        w.sidebar.thumbnailsRendered();
        if (w.page_grid) |pg| pg.thumbnailsRendered();
    }
}

fn onCanvasMap(_: *c.GtkWidget, userdata: ?*anyopaque) callconv(.c) void {
    cast(*Window, userdata.?).unshown_position = null;
}

fn onCanvasResize(userdata: ?*anyopaque, width: c_int, height: c_int) void {
    const w: *Window = cast(*Window, userdata orelse return);
    if (width < 1 or height < 1) return;
    const vw: f64 = @floatFromInt(width);
    const vh: f64 = @floatFromInt(height);
    if (vw == w.layout.viewport_width and vh == w.layout.viewport_height) return;

    const old_zoom = w.layout.zoom;
    const old_top = w.layout.rowBand(w.shown_row).top;
    const pos = scrollPos(w);
    const anchor = readingAnchor(w, pos.y);
    w.layout.setViewport(vw, vh);
    if (!w.layout.continuous) {
        relayout(w, pos.x, w.layout.rowBand(w.shown_row).top + (pos.y - old_top));
    } else if (@abs(w.layout.zoom - old_zoom) > 1e-4) {
        relayout(w, pos.x, anchorScrollY(w, anchor));
    } else {
        Canvas.setVirtualSize(w.canvas, w.layout.total_width, w.layout.total_height);
        scheduleVisibleRenders(w);
    }
}

fn onCanvasScroll(userdata: ?*anyopaque, _: f64, scroll_y: f64) void {
    const w: *Window = cast(*Window, userdata orelse return);
    if (w.link_hints.active) w.link_hints.cancel(w);
    w.savePositionSoon();
    w.updatePageIndicator(scroll_y);
    w.updateChapter(scroll_y);
    scheduleVisibleRenders(w);
    w.comparing.follow(.new);
}

fn onCanvasScaleChanged(userdata: ?*anyopaque, scale: f64) void {
    const w: *Window = cast(*Window, userdata orelse return);
    if (@abs(w.surface_scale - scale) < 1e-4) return;
    w.surface_scale = scale;
    restartRenders(w);
}

// ---- Hit-Testing, Hover & Cursor ----

pub fn updateCanvasCursor(w: *Window) void {
    const cursor_name: ?[*:0]const u8 = if (w.viewport.panning) "grabbing" else if (w.annotator.signature_placement.cursor()) |name| name else if (w.annotator.hover_handle) |h| switch (h) {
        .corner => |i| if (i % 2 == 0) "nwse-resize" else "nesw-resize",
        .edge => |i| if (i % 2 == 0) "ns-resize" else "ew-resize",
        .rotate => "tpz-rotate",
        .delete => "pointer",
    } else if (w.hover == .movable) "move" else switch (w.annotator.tool) {
        .select => switch (w.hover) {
            .clickable => "pointer",
            .text => "text",
            .image => "grab",
            .none, .movable => null,
        },
        .freetext => if (w.hover == .clickable) "pointer" else "text",
        .edit_text => if (w.hover == .text) "text" else null,
        .highlight, .caret => "text",
        .ink, .image, .note, .shape, .select_area, .form_field => "crosshair",
        .redact => if (w.hover == .text) "text" else "crosshair",
    };
    ui.setCursor(w.canvas, cursor_name);
}

pub fn imageAtViewport(w: *Window, vx: f64, vy: f64) ?Layout.HitResult {
    const hit = hitTestViewport(w, vx, vy) orelse return null;
    const doc = w.doc orelse return null;
    return if (doc.imageAt(hit.page_index, hit.x_pt, hit.y_pt)) hit else null;
}

pub fn textAtViewport(w: *Window, vx: f64, vy: f64) bool {
    return textHitAt(w, vx, vy) != null;
}

fn textHitAt(w: *Window, vx: f64, vy: f64) ?Layout.HitResult {
    const hit = hitTestViewport(w, vx, vy) orelse return null;
    const doc = w.doc orelse return null;
    return if (doc.textAt(hit.page_index, hit.x_pt, hit.y_pt)) hit else null;
}

pub fn linkAtViewport(w: *Window, vx: f64, vy: f64) ?PageLink {
    return linkAt(w, hitTestViewport(w, vx, vy) orelse return null);
}

pub fn linkAt(w: *Window, hit: Layout.HitResult) ?PageLink {
    const doc = w.doc orelse return null;
    return doc.linkAt(hit.page_index, hit.x_pt, hit.y_pt);
}

fn onCanvasTooltip(_: *c.GtkWidget, x: c_int, y: c_int, keyboard: c.gboolean, tooltip: *c.GtkTooltip, userdata: ?*anyopaque) callconv(.c) c.gboolean {
    const w: *Window = cast(*Window, userdata orelse return 0);
    if (keyboard != 0) return 0;
    const text = w.annotator.fieldTooltip(w.allocator, @floatFromInt(x), @floatFromInt(y)) orelse return 0;
    defer w.allocator.free(text);
    c.gtk_tooltip_set_text(tooltip, text.ptr);
    return 1;
}

fn onPointerLeave(_: *c.GtkEventControllerMotion, userdata: ?*anyopaque) callconv(.c) void {
    cast(*Window, userdata orelse return).pointer_inside = false;
}

fn onPointerMotion(_: *c.GtkEventControllerMotion, x: f64, y: f64, userdata: ?*anyopaque) callconv(.c) void {
    const w: *Window = cast(*Window, userdata orelse return);
    w.pointer_inside = true;
    w.pointer_x = x;
    w.pointer_y = y;

    if (w.annotator.pointerMoved(x, y) == .dragging) return;
    refreshHover(w);
}

fn refreshHover(w: *Window) void {
    const hover = if (hitTestViewport(w, w.pointer_x, w.pointer_y)) |at| hoverAt(w, at) else .none;
    if (hover != w.hover) {
        w.hover = hover;
        updateCanvasCursor(w);
    }
}

/// Inspect cached page content under `at`; defers uncached pages to idle to avoid blocking frames.
fn hoverAt(w: *Window, at: Layout.HitResult) Window.Hover {
    const doc = w.doc orelse return .none;
    if (doc.cachedPageAnnots(at.page_index) == null or doc.cachedPageLinks(at.page_index) == null) {
        listPageInfoLater(w);
        return w.hover;
    }
    return switch (w.annotator.tool) {
        .select => blk: {
            if (w.annotator.annotAt(at, true)) |hit| {
                if (hit.annot.annot_type != .widget or w.annotator.inEditMode())
                    break :blk if (hit.annot.annot_type.can(.move) and w.annotator.inEditMode()) .movable else .clickable;
                if (Annotator.isActionable(hit.annot))
                    break :blk if (hit.annot.widget_type == .text) .text else .clickable;
            }
            if (linkAt(w, at) != null) break :blk .clickable;
            break :blk switch (doc.cachedContentAt(at.page_index, at.x_pt, at.y_pt) orelse .none) {
                .text => .text,
                .image => .image,
                .none => .none,
            };
        },
        .freetext => if (w.annotator.annotAt(at, false)) |a|
            if (a.annot.annot_type == .free_text) .clickable else .none
        else
            .none,
        .edit_text => blk: {
            if (w.annotator.annotAt(at, false)) |a| {
                if (a.annot.annot_type == .free_text) break :blk .text;
            }
            const content = doc.cachedContentAt(at.page_index, at.x_pt, at.y_pt) orelse .none;
            break :blk if (content == .text) .text else .none;
        },
        .redact => if ((doc.cachedContentAt(at.page_index, at.x_pt, at.y_pt) orelse .none) == .text) .text else .none,
        .form_field => if (w.annotator.annotAt(at, true)) |hit|
            if (hit.annot.annot_type == .widget) .movable else .none
        else
            .none,
        else => if (w.annotator.annotAt(at, false)) |a|
            if (a.annot.annot_type.can(.move) and w.annotator.isSelected(a.ref())) .movable else .none
        else
            .none,
    };
}

fn readHoveredText(w: *Window) void {
    if (!w.pointer_inside) return;
    const doc = w.doc orelse return;
    const at = hitTestViewport(w, w.pointer_x, w.pointer_y) orelse return;
    if (doc.cachedContentAt(at.page_index, at.x_pt, at.y_pt) != null) return;
    if (doc.readTextIfDrawn(at.page_index)) refreshHover(w);
}

// ---- Input Gestures ----

fn onCanvasClick(gesture: *c.GtkGestureClick, n_press: c_int, x: f64, y: f64, userdata: ?*anyopaque) callconv(.c) void {
    const w: *Window = cast(*Window, userdata orelse return);
    if (w.link_hints.active) w.link_hints.cancel(w);
    const button = c.gtk_gesture_single_get_current_button(cast(*c.GtkGestureSingle, gesture));
    if (button == 8) return w.executeAction(.history_back);
    if (button == 9) return w.executeAction(.history_forward);
    if (w.annotator.preClick(button, x, y)) return;
    if (button == 3) return w.showContextMenu(x, y);
    if (button != 1) return;

    _ = c.gtk_widget_grab_focus(w.canvas);
    if (w.annotator.click(n_press, x, y)) return;
    w.selection.snap = switch (n_press) {
        2 => .words,
        3 => .lines,
        else => .chars,
    };
    if (linkAtViewport(w, x, y)) |lnk| {
        switch (lnk.target) {
            .internal => |dest| jumpToLocation(w, dest.page, dest.y_pt, true),
            .external => |uri| ui.launchUri(cast(*c.GtkWindow, w.window), uri.ptr),
        }
    }
}

fn onCtrlScroll(ctrl: *c.GtkEventControllerScroll, _: f64, dy: f64, userdata: ?*anyopaque) callconv(.c) c.gboolean {
    const w: *Window = cast(*Window, userdata orelse return 0);
    const mods = c.gtk_event_controller_get_current_event_state(cast(*c.GtkEventController, ctrl));
    if ((mods & c.GDK_CONTROL_MASK) == 0) return 0;
    const factor = std.math.pow(f64, 1.12, -dy);
    applyZoom(w, .manual, w.layout.zoom * factor, w.pointer_x, w.pointer_y);
    return 1;
}

fn onFlipScroll(ctrl: *c.GtkEventControllerScroll, _: f64, dy: f64, userdata: ?*anyopaque) callconv(.c) c.gboolean {
    const w: *Window = cast(*Window, userdata orelse return 0);
    const dir = edgeDirection(w, dy) orelse {
        w.viewport.flip_accum = 0.0;
        return 0;
    };
    if (w.viewport.flip_blocked) return 1;
    if (w.viewport.flip_accum * dy < 0) w.viewport.flip_accum = 0.0;
    const wheel = c.gtk_event_controller_scroll_get_unit(ctrl) == c.GDK_SCROLL_UNIT_WHEEL;
    w.viewport.flip_accum += dy;
    if (@abs(w.viewport.flip_accum) < (if (wheel) 1.0 else FLIP_THRESHOLD_PX)) return 1;
    w.viewport.flip_accum = 0.0;
    w.viewport.flip_blocked = !wheel;
    flipRow(w, dir);
    return 1;
}

fn onFlipScrollEnd(_: *c.GtkEventControllerScroll, userdata: ?*anyopaque) callconv(.c) void {
    const w: *Window = cast(*Window, userdata orelse return);
    w.viewport.flip_accum = 0.0;
    w.viewport.flip_blocked = false;
}

fn onPinchBegin(_: *c.GtkGestureZoom, _: ?*c.GdkEventSequence, userdata: ?*anyopaque) callconv(.c) void {
    const w: *Window = cast(*Window, userdata orelse return);
    w.viewport.pinch_start_zoom = w.layout.zoom;
}

fn onPinchScaleChanged(gesture: *c.GtkGestureZoom, scale: f64, userdata: ?*anyopaque) callconv(.c) void {
    const w: *Window = cast(*Window, userdata orelse return);
    var cx: f64 = w.layout.viewport_width * 0.5;
    var cy: f64 = w.layout.viewport_height * 0.5;
    _ = c.gtk_gesture_get_bounding_box_center(cast(*c.GtkGesture, gesture), &cx, &cy);
    applyZoom(w, .manual, w.viewport.pinch_start_zoom * scale, cx, cy);
}

fn onDragBegin(_: *c.GtkGestureDrag, _: f64, _: f64, userdata: ?*anyopaque) callconv(.c) void {
    const w: *Window = cast(*Window, userdata orelse return);
    const pos = Canvas.getScroll(w.canvas);
    w.viewport.drag_start_scroll_x = pos.x;
    w.viewport.drag_start_scroll_y = pos.y;
    w.viewport.panning = true;
    updateCanvasCursor(w);
}

fn onDragUpdate(_: *c.GtkGestureDrag, offset_x: f64, offset_y: f64, userdata: ?*anyopaque) callconv(.c) void {
    const w: *Window = cast(*Window, userdata orelse return);
    Canvas.setScroll(w.canvas, w.viewport.drag_start_scroll_x - offset_x, w.viewport.drag_start_scroll_y - offset_y);
}

fn onDragEnd(_: *c.GtkGestureDrag, _: f64, _: f64, userdata: ?*anyopaque) callconv(.c) void {
    const w: *Window = cast(*Window, userdata orelse return);
    w.viewport.panning = false;
    updateCanvasCursor(w);
}

/// Claim drags over text/annotations so the image drag source does not preempt them.
fn onSelectDragBegin(gesture: *c.GtkGestureDrag, start_x: f64, start_y: f64, userdata: ?*anyopaque) callconv(.c) void {
    const w: *Window = cast(*Window, userdata orelse return);
    const claim = cast(*c.GtkGesture, gesture);
    if (w.annotator.inline_text.contains(start_x, start_y) or w.annotator.onFieldEditor(start_x, start_y)) {
        _ = c.gtk_gesture_set_state(claim, c.GTK_EVENT_SEQUENCE_DENIED);
        return;
    }
    w.selection.dragging = false;
    w.viewport.press_x = start_x;
    w.viewport.press_y = start_y;
    if (w.layout.pageCount() == 0) return;

    const hit = hitTestViewport(w, start_x, start_y);
    const mods = c.gtk_event_controller_get_current_event_state(cast(*c.GtkEventController, gesture));
    if (mods & c.GDK_ALT_MASK != 0 or w.annotator.tool == .select_area) if (hit) |at| {
        _ = c.gtk_gesture_set_state(claim, c.GTK_EVENT_SEQUENCE_CLAIMED);
        w.selection.begin(at.page_index, .{ .x = at.x_pt, .y = at.y_pt }, .block);
        return;
    };
    if (w.annotator.dragBegin(start_x, start_y, hit)) {
        _ = c.gtk_gesture_set_state(claim, c.GTK_EVENT_SEQUENCE_CLAIMED);
        return;
    }
    if (textAtViewport(w, start_x, start_y) or w.annotator.annotAtViewport(start_x, start_y, false) != null) {
        _ = c.gtk_gesture_set_state(claim, c.GTK_EVENT_SEQUENCE_CLAIMED);
    }
    const at = hit orelse {
        w.selection.clear(w.allocator);
        Canvas.queueDraw(w.canvas);
        return;
    };
    w.selection.begin(at.page_index, .{ .x = at.x_pt, .y = at.y_pt }, .flow);
}

fn onSelectDragUpdate(gesture: *c.GtkGestureDrag, offset_x: f64, offset_y: f64, userdata: ?*anyopaque) callconv(.c) void {
    const w: *Window = cast(*Window, userdata orelse return);
    const mods = c.gtk_event_controller_get_current_event_state(cast(*c.GtkEventController, gesture));
    if (w.annotator.dragUpdate(w.viewport.press_x, w.viewport.press_y, offset_x, offset_y, (mods & c.GDK_SHIFT_MASK) != 0, (mods & c.GDK_CONTROL_MASK) != 0)) return;
    const doc = w.doc orelse return;
    const page = w.selection.page orelse return;
    if (!w.selection.dragging and @abs(offset_x) < 4.0 and @abs(offset_y) < 4.0) return;
    const pt = viewportToPagePt(w, page, w.viewport.press_x + offset_x, w.viewport.press_y + offset_y);
    w.selection.extend(w.allocator, doc, pt);
    Canvas.queueDraw(w.canvas);
}

fn onSelectDragEnd(_: *c.GtkGestureDrag, _: f64, _: f64, userdata: ?*anyopaque) callconv(.c) void {
    const w: *Window = cast(*Window, userdata orelse return);
    if (w.annotator.dragEnd()) return;
    const dragged = w.selection.dragging;
    const snap = w.selection.snap;
    w.selection.dragging = false;
    w.selection.snap = .chars;
    if (dragged and w.selection.shape == .block) Canvas.queueDraw(w.canvas);
    if (!dragged and snap != .chars) if (textHitAt(w, w.viewport.press_x, w.viewport.press_y)) |hit| {
        w.selection.selectAround(w.allocator, w.doc.?, hit.page_index, .{ .x = hit.x_pt, .y = hit.y_pt }, snap);
        Canvas.queueDraw(w.canvas);
        return;
    };
    if (w.selection.isEmpty()) return;
    if (dragged) return w.annotator.markSelection();
    w.selection.clear(w.allocator);
    Canvas.queueDraw(w.canvas);
}
