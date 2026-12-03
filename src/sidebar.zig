const std = @import("std");
const Allocator = std.mem.Allocator;
const c = @import("c");

const Document = @import("document.zig").Document;
const OutlineItem = @import("document.zig").OutlineItem;
const freePageAnnots = @import("document.zig").freePageAnnots;
const Layout = @import("layout.zig");
const DocumentLayout = Layout.DocumentLayout;
const PageCache = @import("cache.zig").PageCache;
const Renderer = @import("renderer.zig").Renderer;

const THUMB_CACHE_BYTES: usize = 32 * 1024 * 1024;
const THUMB_PREFETCH: usize = 4;
const THUMB_PRIORITY_BASE: u32 = 1000;

fn textureRelease(tex: *anyopaque) void {
    c.tpz_texture_unref(tex);
}

const ThumbCache = PageCache(*anyopaque, textureRelease);

fn cast(comptime T: type, ptr: anytype) T {
    return @ptrCast(@alignCast(ptr));
}

fn connect(obj: anytype, signal: [*:0]const u8, cb: anytype, data: ?*anyopaque) void {
    _ = c.g_signal_connect_data(
        @ptrCast(@alignCast(obj)),
        signal,
        @ptrCast(@alignCast(cb)),
        data,
        null,
        0,
    );
}

pub const JumpCallback = *const fn (userdata: ?*anyopaque, page_index: usize, y_pt: f32) void;
pub const AnnotContextCallback = *const fn (
    userdata: ?*anyopaque,
    page_index: usize,
    y_pt: f32,
    obj_num: i32,
    is_freetext: bool,
    list_widget: *c.GtkWidget,
    anchor_parent: *c.GtkWidget,
    x: f64,
    y: f64,
) void;

/// Sidebar widget hosting both the Table of Contents (Outline) and
/// a lazy GPU-accelerated Page Thumbnails strip.
pub const Sidebar = struct {
    allocator: Allocator,
    root: *c.GtkWidget,
    stack: *c.GtkStack,
    outline_stack: *c.GtkStack,
    outline_list: *c.GtkListBox,
    annot_stack: *c.GtkStack,
    annot_list: *c.GtkListBox,
    thumb_canvas: *c.GtkWidget,

    on_jump: JumpCallback,
    on_annot_context: AnnotContextCallback,
    jump_userdata: ?*anyopaque,

    outline_targets: std.ArrayList(OutlineTarget) = .empty,
    annot_targets: std.ArrayList(AnnotTarget) = .empty,
    thumb_layout: DocumentLayout,
    thumb_cache: ThumbCache,
    renderer: ?*Renderer = null,
    surface_scale: f64 = 1.0,
    active_page: usize = 0,
    visible: bool = false,

    const OutlineTarget = struct {
        page: ?usize,
        y_pt: f32,
    };

    const AnnotTarget = struct {
        page: usize,
        y_pt: f32,
        obj_num: i32,
        is_freetext: bool,
    };

    pub fn create(
        allocator: Allocator,
        on_jump: JumpCallback,
        on_annot_context: AnnotContextCallback,
        jump_userdata: ?*anyopaque,
    ) !*Sidebar {
        const self = try allocator.create(Sidebar);
        errdefer allocator.destroy(self);

        const root_box: *c.GtkBox = cast(*c.GtkBox, c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 0));
        c.gtk_widget_set_size_request(cast(*c.GtkWidget, root_box), 240, -1);

        const stack: *c.GtkStack = cast(*c.GtkStack, c.gtk_stack_new());
        c.gtk_widget_set_vexpand(cast(*c.GtkWidget, stack), 1);

        // Switcher bar at top of sidebar
        const switcher_box: *c.GtkBox = cast(*c.GtkBox, c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 0));
        c.gtk_widget_set_halign(cast(*c.GtkWidget, switcher_box), c.GTK_ALIGN_CENTER);
        c.gtk_widget_set_margin_top(cast(*c.GtkWidget, switcher_box), 8);
        c.gtk_widget_set_margin_bottom(cast(*c.GtkWidget, switcher_box), 8);
        const switcher: *c.GtkStackSwitcher = cast(*c.GtkStackSwitcher, c.gtk_stack_switcher_new());
        c.gtk_stack_switcher_set_stack(switcher, stack);
        c.gtk_box_append(switcher_box, cast(*c.GtkWidget, switcher));
        c.gtk_box_append(root_box, cast(*c.GtkWidget, switcher_box));

        const sep = c.gtk_separator_new(c.GTK_ORIENTATION_HORIZONTAL);
        c.gtk_box_append(root_box, sep);

        // --- Tab 1: Outline (TOC) ---
        const outline_stack: *c.GtkStack = cast(*c.GtkStack, c.gtk_stack_new());
        const outline_empty: *c.AdwStatusPage = cast(*c.AdwStatusPage, c.adw_status_page_new());
        c.adw_status_page_set_title(outline_empty, "No Outline");
        c.adw_status_page_set_description(outline_empty, "This document has no table of contents.");
        c.adw_status_page_set_icon_name(outline_empty, "view-list-symbolic");
        _ = c.gtk_stack_add_named(outline_stack, cast(*c.GtkWidget, outline_empty), "empty");

        const outline_list: *c.GtkListBox = cast(*c.GtkListBox, c.gtk_list_box_new());
        c.gtk_widget_add_css_class(cast(*c.GtkWidget, outline_list), "navigation-sidebar");
        c.gtk_list_box_set_selection_mode(outline_list, c.GTK_SELECTION_SINGLE);

        const outline_scrolled: *c.GtkScrolledWindow = cast(*c.GtkScrolledWindow, c.gtk_scrolled_window_new());
        c.gtk_scrolled_window_set_policy(outline_scrolled, c.GTK_POLICY_NEVER, c.GTK_POLICY_AUTOMATIC);
        c.gtk_scrolled_window_set_child(outline_scrolled, cast(*c.GtkWidget, outline_list));
        _ = c.gtk_stack_add_named(outline_stack, cast(*c.GtkWidget, outline_scrolled), "list");
        c.gtk_stack_set_visible_child_name(outline_stack, "empty");

        const outline_page = c.gtk_stack_add_titled(stack, cast(*c.GtkWidget, outline_stack), "outline", "Outline");
        c.gtk_stack_page_set_icon_name(outline_page, "view-list-symbolic");

        // --- Tab 2: Lazy GPU Thumbnails ---
        const cb: c.TpzCanvasCallbacks = .{
            .on_snapshot = onThumbSnapshot,
            .on_resize = onThumbResize,
            .on_scroll = onThumbScroll,
            .on_scale_changed = onThumbScaleChanged,
        };
        const thumb_canvas_ptr = c.tpz_canvas_new(&cb, self) orelse return error.OutOfMemory;
        const thumb_canvas: *c.GtkWidget = cast(*c.GtkWidget, thumb_canvas_ptr);

        const thumb_scrolled: *c.GtkScrolledWindow = cast(*c.GtkScrolledWindow, c.gtk_scrolled_window_new());
        c.gtk_scrolled_window_set_policy(thumb_scrolled, c.GTK_POLICY_NEVER, c.GTK_POLICY_AUTOMATIC);
        c.gtk_scrolled_window_set_kinetic_scrolling(thumb_scrolled, 1);
        c.gtk_scrolled_window_set_child(thumb_scrolled, thumb_canvas);
        const pages_page = c.gtk_stack_add_titled(stack, cast(*c.GtkWidget, thumb_scrolled), "pages", "Pages");
        c.gtk_stack_page_set_icon_name(pages_page, "view-grid-symbolic");

        // --- Tab 3: Annotations ---
        const annot_stack: *c.GtkStack = cast(*c.GtkStack, c.gtk_stack_new());
        const annot_empty: *c.AdwStatusPage = cast(*c.AdwStatusPage, c.adw_status_page_new());
        c.adw_status_page_set_title(annot_empty, "No Annotations");
        c.adw_status_page_set_description(annot_empty, "Highlights, text notes, and drawings will appear here.");
        c.adw_status_page_set_icon_name(annot_empty, "document-edit-symbolic");
        _ = c.gtk_stack_add_named(annot_stack, cast(*c.GtkWidget, annot_empty), "empty");

        const annot_list: *c.GtkListBox = cast(*c.GtkListBox, c.gtk_list_box_new());
        c.gtk_widget_add_css_class(cast(*c.GtkWidget, annot_list), "navigation-sidebar");
        c.gtk_list_box_set_selection_mode(annot_list, c.GTK_SELECTION_SINGLE);

        const annot_scrolled: *c.GtkScrolledWindow = cast(*c.GtkScrolledWindow, c.gtk_scrolled_window_new());
        c.gtk_scrolled_window_set_policy(annot_scrolled, c.GTK_POLICY_NEVER, c.GTK_POLICY_AUTOMATIC);
        c.gtk_scrolled_window_set_child(annot_scrolled, cast(*c.GtkWidget, annot_list));
        _ = c.gtk_stack_add_named(annot_stack, cast(*c.GtkWidget, annot_scrolled), "list");
        c.gtk_stack_set_visible_child_name(annot_stack, "empty");

        const annots_page = c.gtk_stack_add_titled(stack, cast(*c.GtkWidget, annot_stack), "annots", "Annotations");
        c.gtk_stack_page_set_icon_name(annots_page, "document-edit-symbolic");

        c.gtk_box_append(root_box, cast(*c.GtkWidget, stack));

        self.* = .{
            .allocator = allocator,
            .root = cast(*c.GtkWidget, root_box),
            .stack = stack,
            .outline_stack = outline_stack,
            .outline_list = outline_list,
            .annot_stack = annot_stack,
            .annot_list = annot_list,
            .thumb_canvas = thumb_canvas,
            .on_jump = on_jump,
            .on_annot_context = on_annot_context,
            .jump_userdata = jump_userdata,
            .thumb_layout = DocumentLayout.init(allocator),
            .thumb_cache = ThumbCache.init(allocator, THUMB_CACHE_BYTES),
        };
        self.thumb_layout.setViewport(240.0, 600.0);
        self.thumb_layout.setZoomMode(.fit_width);

        connect(outline_list, "row-activated", &onOutlineRowActivated, self);
        connect(annot_list, "row-activated", &onAnnotRowActivated, self);

        // Right-click context menu on sidebar annotation rows
        const annot_rclick: *c.GtkGesture = c.gtk_gesture_click_new().?;
        c.gtk_gesture_single_set_button(cast(*c.GtkGestureSingle, annot_rclick), 3);
        connect(annot_rclick, "pressed", &onAnnotListRightClick, self);
        c.gtk_widget_add_controller(cast(*c.GtkWidget, annot_list), cast(*c.GtkEventController, annot_rclick));

        // Primary click on thumbnail canvas jumps to clicked page
        const click_gesture: *c.GtkGesture = c.gtk_gesture_click_new().?;
        c.gtk_gesture_single_set_button(cast(*c.GtkGestureSingle, click_gesture), 1);
        connect(click_gesture, "pressed", &onThumbClick, self);
        c.gtk_widget_add_controller(thumb_canvas, cast(*c.GtkEventController, click_gesture));

        return self;
    }

    pub fn deinit(self: *Sidebar) void {
        self.outline_targets.deinit(self.allocator);
        self.annot_targets.deinit(self.allocator);
        self.thumb_cache.deinit();
        self.thumb_layout.deinit();
        self.allocator.destroy(self);
    }

    pub fn clear(self: *Sidebar, update_ui: bool) void {
        self.renderer = null;
        self.thumb_cache.clear();
        self.thumb_layout.clear();
        self.outline_targets.clearRetainingCapacity();
        self.annot_targets.clearRetainingCapacity();
        if (update_ui) {
            self.clearOutlineRows();
            c.gtk_stack_set_visible_child_name(self.outline_stack, "empty");
            c.gtk_list_box_remove_all(self.annot_list);
            c.gtk_stack_set_visible_child_name(self.annot_stack, "empty");
        }
    }

    pub fn loadDocument(self: *Sidebar, doc: *Document, renderer: *Renderer, surface_scale: f64) void {
        self.clear(true);
        self.renderer = renderer;
        self.surface_scale = surface_scale;

        // Populate thumbnail layout
        self.thumb_layout.setPages(doc.page_sizes) catch {};
        var vw: c_int = 220;
        var vh: c_int = 600;
        c.tpz_canvas_get_viewport(self.thumb_canvas, &vw, &vh);
        if (vw > 40 and vh > 40) {
            self.thumb_layout.setViewport(@floatFromInt(vw), @floatFromInt(vh));
        }
        c.tpz_canvas_set_virtual_size(self.thumb_canvas, self.thumb_layout.total_width, self.thumb_layout.total_height);
        c.tpz_canvas_set_scroll(self.thumb_canvas, 0.0, 0.0);

        // Populate outline list
        const outline = doc.getOutline();
        if (outline.len > 0) {
            self.populateOutline(outline);
            c.gtk_stack_set_visible_child_name(self.outline_stack, "list");
            c.gtk_stack_set_visible_child_name(self.stack, "outline");
        } else {
            c.gtk_stack_set_visible_child_name(self.outline_stack, "empty");
            c.gtk_stack_set_visible_child_name(self.stack, "pages");
        }

        // Populate annotations list
        self.refreshAnnotations(doc);

        if (self.visible) {
            self.scheduleVisibleThumbnails();
        }
        c.tpz_canvas_queue_draw(self.thumb_canvas);
    }

    pub fn setVisible(self: *Sidebar, visible: bool) void {
        self.visible = visible;
        if (visible) {
            self.scheduleVisibleThumbnails();
            c.tpz_canvas_queue_draw(self.thumb_canvas);
        }
    }

    pub fn setActivePage(self: *Sidebar, page_index: usize) void {
        if (self.active_page == page_index) return;
        self.active_page = page_index;
        if (self.visible) {
            c.tpz_canvas_queue_draw(self.thumb_canvas);
        }
    }

    pub fn thumbScaleKey(self: *const Sidebar) u32 {
        return self.thumb_layout.scaleKey(self.surface_scale);
    }

    /// Accept a completed render if its scale_key matches our thumbnail scale.
    /// Returns true if consumed.
    pub fn acceptRender(self: *Sidebar, page_index: usize, scale_key: u32, tex: *anyopaque, byte_len: usize) bool {
        if (self.thumb_layout.pageCount() == 0) return false;
        if (scale_key != self.thumbScaleKey()) return false;

        self.thumb_cache.put(page_index, scale_key, tex, byte_len) catch {
            c.tpz_texture_unref(tex);
        };
        c.tpz_canvas_queue_draw(self.thumb_canvas);
        return true;
    }

    pub fn scheduleVisibleThumbnails(self: *Sidebar) void {
        if (!self.visible) return;
        const r = self.renderer orelse return;
        if (self.thumb_layout.pageCount() == 0) return;

        var sx: f64 = 0.0;
        var sy: f64 = 0.0;
        c.tpz_canvas_get_scroll(self.thumb_canvas, &sx, &sy);

        const eff_scale = self.thumb_layout.effectiveRenderScale(self.surface_scale);
        const s_key = self.thumb_layout.scaleKey(self.surface_scale);
        const range = self.thumb_layout.visibleRange(sy, self.thumb_layout.viewport_height, THUMB_PREFETCH);
        const center = self.thumb_layout.currentPage(sy, self.thumb_layout.viewport_height);

        var p = range.start;
        while (p < range.end) : (p += 1) {
            if (self.thumb_cache.getExact(p, s_key) != null) continue;
            const dist: u32 = @intCast(if (p >= center) p - center else center - p);
            r.enqueue(p, eff_scale, s_key, THUMB_PRIORITY_BASE + dist, 0, false);
        }
    }

    pub fn invalidateThumbPage(self: *Sidebar, page_index: usize) void {
        self.thumb_cache.invalidatePage(page_index);
        if (self.visible) {
            self.scheduleVisibleThumbnails();
            c.tpz_canvas_queue_draw(self.thumb_canvas);
        }
    }

    pub fn invalidateAllThumbs(self: *Sidebar) void {
        self.thumb_cache.clear();
        if (self.visible) {
            self.scheduleVisibleThumbnails();
            c.tpz_canvas_queue_draw(self.thumb_canvas);
        }
    }

    pub fn refreshAnnotations(self: *Sidebar, doc: *Document) void {
        c.gtk_list_box_remove_all(self.annot_list);
        self.annot_targets.clearRetainingCapacity();

        const n_pages = doc.pageCount();
        for (0..n_pages) |page_idx| {
            const annots = doc.listPageAnnots(self.allocator, page_idx) catch continue;
            defer freePageAnnots(self.allocator, annots);

            for (annots) |a| {
                if (a.annot_type == .widget) continue;

                self.annot_targets.append(self.allocator, .{
                    .page = page_idx,
                    .y_pt = @max(0.0, a.y0 - 24.0),
                    .obj_num = a.obj_num,
                    .is_freetext = (a.annot_type == .free_text),
                }) catch continue;

                const row_box: *c.GtkBox = cast(*c.GtkBox, c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 8));
                c.gtk_widget_set_margin_start(cast(*c.GtkWidget, row_box), 8);
                c.gtk_widget_set_margin_end(cast(*c.GtkWidget, row_box), 8);
                c.gtk_widget_set_margin_top(cast(*c.GtkWidget, row_box), 6);
                c.gtk_widget_set_margin_bottom(cast(*c.GtkWidget, row_box), 6);

                const icon_name: [*:0]const u8 = switch (a.annot_type) {
                    .highlight => "format-text-underline-symbolic",
                    .free_text => "insert-text-symbolic",
                    .ink => "document-edit-symbolic",
                    else => "bookmark-new-symbolic",
                };
                const kind_str: [*:0]const u8 = switch (a.annot_type) {
                    .highlight => "Highlight",
                    .free_text => "Text",
                    .ink => "Drawing",
                    else => "Annotation",
                };

                const icon_w: *c.GtkWidget = c.gtk_image_new_from_icon_name(icon_name);
                c.gtk_widget_add_css_class(icon_w, "dim-label");
                c.gtk_widget_set_tooltip_text(icon_w, kind_str);
                c.gtk_box_append(row_box, icon_w);

                var preview_buf: [96]u8 = undefined;
                var has_preview = false;
                const primary_z: [:0]const u8 = blk: {
                    if (a.contents) |txt| {
                        const trimmed = std.mem.trim(u8, txt, " \t\r\n");
                        if (trimmed.len > 0) {
                            const max_len = @min(trimmed.len, preview_buf.len - 1);
                            for (0..max_len) |k| {
                                preview_buf[k] = if (trimmed[k] == '\n' or trimmed[k] == '\r') ' ' else trimmed[k];
                            }
                            preview_buf[max_len] = 0;
                            has_preview = true;
                            break :blk preview_buf[0..max_len :0];
                        }
                    }
                    break :blk "";
                };

                const title_lbl: *c.GtkLabel = cast(*c.GtkLabel, c.gtk_label_new(primary_z.ptr));
                c.gtk_label_set_xalign(title_lbl, 0.0);
                c.gtk_label_set_ellipsize(title_lbl, c.PANGO_ELLIPSIZE_END);
                c.gtk_widget_set_hexpand(cast(*c.GtkWidget, title_lbl), 1);
                if (!has_preview) {
                    c.gtk_widget_add_css_class(cast(*c.GtkWidget, title_lbl), "dim-label");
                }
                c.gtk_box_append(row_box, cast(*c.GtkWidget, title_lbl));

                var pbuf: [16]u8 = undefined;
                const ptxt = std.mem.printSentinel(&pbuf, "{d}", .{page_idx + 1}, 0) catch "";
                const page_lbl: *c.GtkLabel = cast(*c.GtkLabel, c.gtk_label_new(ptxt.ptr));
                c.gtk_widget_add_css_class(cast(*c.GtkWidget, page_lbl), "dim-label");
                c.gtk_box_append(row_box, cast(*c.GtkWidget, page_lbl));

                c.gtk_list_box_append(self.annot_list, cast(*c.GtkWidget, row_box));
            }
        }

        if (self.annot_targets.items.len > 0) {
            c.gtk_stack_set_visible_child_name(self.annot_stack, "list");
        } else {
            c.gtk_stack_set_visible_child_name(self.annot_stack, "empty");
        }
    }

    fn clearOutlineRows(self: *Sidebar) void {
        c.gtk_list_box_remove_all(self.outline_list);
    }

    fn populateOutline(self: *Sidebar, items: []const OutlineItem) void {
        self.clearOutlineRows();
        self.outline_targets.clearRetainingCapacity();

        for (items) |it| {
            self.outline_targets.append(self.allocator, .{
                .page = it.page,
                .y_pt = it.y_pt,
            }) catch continue;

            const row_box: *c.GtkBox = cast(*c.GtkBox, c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 6));
            const indent: c_int = @intCast(@as(u32, @min(it.depth, 6)) * 14 + 6);
            c.gtk_widget_set_margin_start(cast(*c.GtkWidget, row_box), indent);
            c.gtk_widget_set_margin_end(cast(*c.GtkWidget, row_box), 6);
            c.gtk_widget_set_margin_top(cast(*c.GtkWidget, row_box), 4);
            c.gtk_widget_set_margin_bottom(cast(*c.GtkWidget, row_box), 4);

            const title_lbl: *c.GtkLabel = cast(*c.GtkLabel, c.gtk_label_new(it.title.ptr));
            c.gtk_label_set_xalign(title_lbl, 0.0);
            c.gtk_label_set_ellipsize(title_lbl, c.PANGO_ELLIPSIZE_END);
            c.gtk_widget_set_hexpand(cast(*c.GtkWidget, title_lbl), 1);
            c.gtk_box_append(row_box, cast(*c.GtkWidget, title_lbl));

            if (it.page) |p| {
                var pbuf: [16]u8 = undefined;
                const ptxt = std.mem.printSentinel(&pbuf, "{d}", .{p + 1}, 0) catch "";
                const page_lbl: *c.GtkLabel = cast(*c.GtkLabel, c.gtk_label_new(ptxt.ptr));
                c.gtk_widget_add_css_class(cast(*c.GtkWidget, page_lbl), "dim-label");
                c.gtk_box_append(row_box, cast(*c.GtkWidget, page_lbl));
            }

            c.gtk_list_box_append(self.outline_list, cast(*c.GtkWidget, row_box));
        }
    }

    // ---------------- Callbacks ----------------

    fn onOutlineRowActivated(_: *c.GtkListBox, row: *c.GtkListBoxRow, userdata: ?*anyopaque) callconv(.c) void {
        const self: *Sidebar = @ptrCast(@alignCast(userdata orelse return));
        const idx_i = c.gtk_list_box_row_get_index(row);
        if (idx_i < 0) return;
        const idx: usize = @intCast(idx_i);
        if (idx >= self.outline_targets.items.len) return;
        const target = self.outline_targets.items[idx];
        if (target.page) |p| {
            self.on_jump(self.jump_userdata, p, target.y_pt);
        }
    }

    fn onAnnotRowActivated(_: *c.GtkListBox, row: *c.GtkListBoxRow, userdata: ?*anyopaque) callconv(.c) void {
        const self: *Sidebar = @ptrCast(@alignCast(userdata orelse return));
        const idx_i = c.gtk_list_box_row_get_index(row);
        if (idx_i < 0) return;
        const idx: usize = @intCast(idx_i);
        if (idx >= self.annot_targets.items.len) return;
        const target = self.annot_targets.items[idx];
        self.on_jump(self.jump_userdata, target.page, target.y_pt);
    }

    fn onAnnotListRightClick(_: *c.GtkGestureClick, _: c_int, x: f64, y: f64, userdata: ?*anyopaque) callconv(.c) void {
        const self: *Sidebar = @ptrCast(@alignCast(userdata orelse return));
        const row = c.gtk_list_box_get_row_at_y(self.annot_list, @intFromFloat(y)) orelse return;
        const idx_i = c.gtk_list_box_row_get_index(row);
        if (idx_i < 0) return;
        const idx: usize = @intCast(idx_i);
        if (idx >= self.annot_targets.items.len) return;
        c.gtk_list_box_select_row(self.annot_list, row);
        const target = self.annot_targets.items[idx];
        self.on_annot_context(
            self.jump_userdata,
            target.page,
            target.y_pt,
            target.obj_num,
            target.is_freetext,
            cast(*c.GtkWidget, self.annot_list),
            self.root,
            x,
            y,
        );
    }

    fn onThumbSnapshot(userdata: ?*anyopaque, snapshot: ?*anyopaque, width: c_int, height: c_int) callconv(.c) void {
        const self: *Sidebar = @ptrCast(@alignCast(userdata orelse return));
        if (self.thumb_layout.pageCount() == 0) return;

        var sx: f64 = 0.0;
        var sy: f64 = 0.0;
        c.tpz_canvas_get_scroll(self.thumb_canvas, &sx, &sy);

        const s_key = self.thumb_layout.scaleKey(self.surface_scale);
        const vis = self.thumb_layout.visibleRange(sy, @floatFromInt(height), 0);
        _ = width;

        var p = vis.start;
        while (p < vis.end) : (p += 1) {
            const rect = self.thumb_layout.page_rects[p];
            const rx: f32 = @floatCast(rect.x - sx);
            const ry: f32 = @floatCast(rect.y - sy);
            const rw: f32 = @floatCast(rect.width);
            const rh: f32 = @floatCast(rect.height);

            c.tpz_snapshot_draw_page_shadow(snapshot, rx, ry, rw, rh);
            c.tpz_snapshot_draw_rect(snapshot, rx, ry, rw, rh, 1.0, 1.0, 1.0, 1.0);

            if (self.thumb_cache.getExact(p, s_key)) |tex| {
                c.tpz_snapshot_draw_texture(snapshot, tex, rx, ry, rw, rh, 0);
            } else if (self.thumb_cache.getBestFallback(p, s_key)) |fb| {
                c.tpz_snapshot_draw_texture(snapshot, fb.handle, rx, ry, rw, rh, 1);
            }

            if (p == self.active_page) {
                // Adwaita accent highlight border around current page thumbnail
                c.tpz_snapshot_draw_border(snapshot, rx - 3.0, ry - 3.0, rw + 6.0, rh + 6.0, 3.0, 0.21, 0.52, 0.89, 1.0);
            }
        }
    }

    fn onThumbResize(userdata: ?*anyopaque, width: c_int, height: c_int) callconv(.c) void {
        const self: *Sidebar = @ptrCast(@alignCast(userdata orelse return));
        if (width < 40 or height < 40) return;
        self.thumb_layout.setViewport(@floatFromInt(width), @floatFromInt(height));
        c.tpz_canvas_set_virtual_size(self.thumb_canvas, self.thumb_layout.total_width, self.thumb_layout.total_height);
        self.scheduleVisibleThumbnails();
    }

    fn onThumbScroll(userdata: ?*anyopaque, _: f64, _: f64) callconv(.c) void {
        const self: *Sidebar = @ptrCast(@alignCast(userdata orelse return));
        self.scheduleVisibleThumbnails();
    }

    fn onThumbScaleChanged(userdata: ?*anyopaque, scale: f64) callconv(.c) void {
        const self: *Sidebar = @ptrCast(@alignCast(userdata orelse return));
        if (@abs(self.surface_scale - scale) < 1e-4) return;
        self.surface_scale = scale;
        self.scheduleVisibleThumbnails();
    }

    fn onThumbClick(_: *c.GtkGestureClick, _: c_int, x: f64, y: f64, userdata: ?*anyopaque) callconv(.c) void {
        const self: *Sidebar = @ptrCast(@alignCast(userdata orelse return));
        if (self.thumb_layout.pageCount() == 0) return;

        var sx: f64 = 0.0;
        var sy: f64 = 0.0;
        c.tpz_canvas_get_scroll(self.thumb_canvas, &sx, &sy);

        if (self.thumb_layout.hitTest(x + sx, y + sy)) |hit| {
            self.on_jump(self.jump_userdata, hit.page_index, 0.0);
        }
    }
};
