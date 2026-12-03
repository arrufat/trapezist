const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const c = @import("c");

const Document = @import("document.zig").Document;
const PageLink = @import("document.zig").PageLink;
const PageAnnot = @import("document.zig").PageAnnot;
const freePageAnnots = @import("document.zig").freePageAnnots;
const SearchMatch = @import("document.zig").SearchMatch;
const SelectionRect = @import("document.zig").SelectionRect;
const Layout = @import("layout.zig");
const DocumentLayout = Layout.DocumentLayout;
const ZoomMode = Layout.ZoomMode;
const PointPt = Layout.PointPt;
const PageCache = @import("cache.zig").PageCache;
const Renderer = @import("renderer.zig").Renderer;
const CompletedRender = @import("renderer.zig").CompletedRender;
const JumpHistory = @import("history.zig").JumpHistory;
const Sidebar = @import("sidebar.zig").Sidebar;
const keymap = @import("keymap.zig");

const DEFAULT_CACHE_BYTES: usize = 256 * 1024 * 1024;
const PREFETCH_PAGES: usize = 2;
const SCROLL_STEP_PX: f64 = 72.0;
const ZOOM_STEP_FACTOR: f64 = 1.15;
const INK_GROUP_PROXIMITY_PT: f32 = 80.0;
const TILE_THRESHOLD_PX: i32 = 2048;
const TILE_SIZE_PX: i32 = 512;

const AnnotTool = enum(u8) {
    select = 0,
    highlight = 1,
    freetext = 2,
    ink = 3,
};

const TextEditKind = enum {
    new_freetext,
    existing_freetext,
    text_widget,
};

const PendingTextEdit = struct {
    kind: TextEditKind,
    page_index: usize,
    obj_num: i32,
    rect: SelectionRect,
    font_name: [16]u8,
    font_size: f32,
    color: [3]f32,
};

fn textureRelease(tex: *anyopaque) void {
    c.tpz_texture_unref(tex);
}

const TextureCache = PageCache(*anyopaque, textureRelease);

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

pub const ViewerWindow = struct {
    allocator: Allocator,
    io: Io,

    window: *c.AdwApplicationWindow,
    toast_overlay: *c.AdwToastOverlay,
    split_view: *c.AdwOverlaySplitView,
    toolbar_view: *c.AdwToolbarView,
    header_bar: *c.AdwHeaderBar,
    window_title: *c.AdwWindowTitle,
    stack: *c.GtkStack,
    scrolled: *c.GtkScrolledWindow,
    canvas: *c.GtkWidget,
    page_entry: *c.GtkEntry,
    page_total_label: *c.GtkLabel,
    zoom_button: *c.GtkButton,
    search_bar: *c.GtkSearchBar,
    search_entry: *c.GtkSearchEntry,
    search_label: *c.GtkLabel,
    annot_toggle_btn: *c.GtkToggleButton,
    annot_bar: *c.TpzAnnotBar,
    sidebar: *Sidebar,

    doc: ?*Document = null,
    renderer: ?*Renderer = null,
    current_path: ?[:0]u8 = null,
    current_password: ?[:0]u8 = null,
    pending_pw_path: ?[:0]u8 = null,
    file_monitor: ?*anyopaque = null,
    layout: DocumentLayout,
    cache: TextureCache,
    history: JumpHistory,
    search_matches: []SearchMatch = &.{},
    current_match: ?usize = null,
    sel_page: ?usize = null,
    sel_ax_pt: f32 = 0.0,
    sel_ay_pt: f32 = 0.0,
    sel_bx_pt: f32 = 0.0,
    sel_by_pt: f32 = 0.0,
    sel_rects: []SelectionRect = &.{},
    sel_dragging: bool = false,
    sel_start_vx: f64 = 0.0,
    sel_start_vy: f64 = 0.0,
    context_link_uri: ?[:0]u8 = null,
    context_annot_page: ?usize = null,
    context_annot_obj: i32 = 0,
    context_annot_is_freetext: bool = false,
    completed_scratch: std.ArrayList(CompletedRender) = .empty,

    // Annotation & form-filling state
    annot_tool: AnnotTool = .select,
    highlight_color: [3]f32 = .{ 1.0, 0.92, 0.25 },
    freetext_color: [3]f32 = .{ 0.10, 0.10, 0.12 },
    ink_color: [3]f32 = .{ 0.10, 0.17, 0.36 },
    freetext_font_name: [16]u8 = .{ 'H', 'e', 'l', 'v', 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 },
    freetext_font_size: f32 = 12.0,
    ink_stroke_width: f32 = 2.0,
    dirty: bool = false,
    force_close: bool = false,
    updating_annot_toggle: bool = false,
    pending_text_edit: ?PendingTextEdit = null,

    // Proximity-grouped multi-stroke Ink session
    ink_session_page: ?usize = null,
    ink_strokes: std.ArrayList(c_int) = .empty,
    ink_points: std.ArrayList(PointPt) = .empty,
    ink_active_stroke_start: usize = 0,
    ink_dragging: bool = false,
    ink_bbox_x0: f32 = 0.0,
    ink_bbox_y0: f32 = 0.0,
    ink_bbox_x1: f32 = 0.0,
    ink_bbox_y1: f32 = 0.0,
    ink_screen_scratch: std.ArrayList(f32) = .empty,

    // Drag-to-move existing FreeText / Ink annotation in Select mode
    move_annot_page: ?usize = null,
    move_annot_obj: i32 = 0,
    move_annot_orig_rect: SelectionRect = .{ .x0 = 0, .y0 = 0, .x1 = 0, .y1 = 0 },
    move_annot_start_pt: PointPt = .{ .x = 0, .y = 0 },
    move_annot_dx_pt: f32 = 0.0,
    move_annot_dy_pt: f32 = 0.0,
    move_annot_active: bool = false,

    surface_scale: f64 = 1.0,
    is_fullscreen: bool = false,
    chrome_visible: bool = true,
    dark_mode: bool = false,
    updating_page_entry: bool = false,
    hovering_link: bool = false,
    last_reported_page: usize = std.math.maxInt(usize),

    // Gesture & pointer tracking
    pointer_x: f64 = 0.0,
    pointer_y: f64 = 0.0,
    pinch_start_zoom: f64 = 1.0,
    drag_start_scroll_x: f64 = 0.0,
    drag_start_scroll_y: f64 = 0.0,

    pub fn create(allocator: Allocator, io: Io, app: *c.AdwApplication) !*ViewerWindow {
        const self = try allocator.create(ViewerWindow);
        errdefer allocator.destroy(self);

        const win_widget = c.adw_application_window_new(cast(*c.GtkApplication, app));
        const win: *c.AdwApplicationWindow = cast(*c.AdwApplicationWindow, win_widget);
        c.gtk_window_set_default_size(cast(*c.GtkWindow, win), 1100, 820);
        c.gtk_window_set_title(cast(*c.GtkWindow, win), "Trapezist");

        const toast_overlay: *c.AdwToastOverlay = cast(*c.AdwToastOverlay, c.adw_toast_overlay_new());
        const split_view: *c.AdwOverlaySplitView = cast(*c.AdwOverlaySplitView, c.adw_overlay_split_view_new());
        c.adw_overlay_split_view_set_show_sidebar(split_view, 0);
        c.tpz_setup_adaptive_sidebar(win, split_view);

        // Sidebar (Outline TOC + lazy GPU Thumbnails + Annotations)
        const sidebar = try Sidebar.create(allocator, &onSidebarJump, &onSidebarAnnotContext, self);
        errdefer sidebar.deinit();
        c.adw_overlay_split_view_set_sidebar(split_view, sidebar.root);

        // Toolbar view + toggleable headerbar
        const toolbar_view: *c.AdwToolbarView = cast(*c.AdwToolbarView, c.adw_toolbar_view_new());
        c.adw_toolbar_view_set_top_bar_style(toolbar_view, c.ADW_TOOLBAR_RAISED);
        const header_bar: *c.AdwHeaderBar = cast(*c.AdwHeaderBar, c.adw_header_bar_new());
        const window_title: *c.AdwWindowTitle = cast(*c.AdwWindowTitle, c.adw_window_title_new("Trapezist", ""));
        c.adw_header_bar_set_title_widget(header_bar, cast(*c.GtkWidget, window_title));

        // Left header controls: Open + Sidebar toggle
        const open_btn: *c.GtkWidget = c.gtk_button_new_from_icon_name("document-open-symbolic");
        c.gtk_widget_set_tooltip_text(open_btn, "Open PDF (Ctrl+O)");
        c.adw_header_bar_pack_start(header_bar, open_btn);

        const sidebar_btn: *c.GtkWidget = c.gtk_button_new_from_icon_name("sidebar-show-symbolic");
        c.gtk_widget_set_tooltip_text(sidebar_btn, "Toggle Sidebar (Ctrl+B / Tab)");
        c.adw_header_bar_pack_start(header_bar, sidebar_btn);

        // Page indicator: [ entry ] / N
        const page_box: *c.GtkBox = cast(*c.GtkBox, c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 4));
        const page_entry: *c.GtkEntry = cast(*c.GtkEntry, c.gtk_entry_new());
        c.gtk_editable_set_width_chars(cast(*c.GtkEditable, page_entry), 4);
        c.gtk_editable_set_max_width_chars(cast(*c.GtkEditable, page_entry), 5);
        c.gtk_editable_set_alignment(cast(*c.GtkEditable, page_entry), 0.5);
        c.gtk_widget_set_tooltip_text(cast(*c.GtkWidget, page_entry), "Jump to page (Ctrl+L)");
        const page_total_label: *c.GtkLabel = cast(*c.GtkLabel, c.gtk_label_new("/ 0"));
        c.gtk_widget_add_css_class(cast(*c.GtkWidget, page_total_label), "dim-label");
        c.gtk_box_append(page_box, cast(*c.GtkWidget, page_entry));
        c.gtk_box_append(page_box, cast(*c.GtkWidget, page_total_label));
        c.adw_header_bar_pack_start(header_bar, cast(*c.GtkWidget, page_box));

        // Right header controls: Primary Menu (rightmost per GNOME HIG), Search, Dark Mode, Zoom
        const menu_btn: *c.GtkWidget = cast(*c.GtkWidget, c.tpz_primary_menu_button_new(win, &onMenuAction, self).?);
        c.adw_header_bar_pack_end(header_bar, menu_btn);

        const search_btn: *c.GtkWidget = c.gtk_button_new_from_icon_name("system-search-symbolic");
        c.gtk_widget_set_tooltip_text(search_btn, "Search Document (/ or Ctrl+F)");
        c.adw_header_bar_pack_end(header_bar, search_btn);

        const annot_toggle_w: *c.GtkWidget = c.gtk_toggle_button_new();
        c.gtk_button_set_icon_name(cast(*c.GtkButton, annot_toggle_w), "document-edit-symbolic");
        c.gtk_widget_set_tooltip_text(annot_toggle_w, "Annotate PDF (e)");
        c.adw_header_bar_pack_end(header_bar, annot_toggle_w);
        const annot_toggle_btn: *c.GtkToggleButton = cast(*c.GtkToggleButton, annot_toggle_w);

        const dark_btn: *c.GtkWidget = c.gtk_button_new_from_icon_name("weather-clear-night-symbolic");
        c.gtk_widget_set_tooltip_text(dark_btn, "Toggle Dark Reading Mode (i)");
        c.adw_header_bar_pack_end(header_bar, dark_btn);

        const zoom_box: *c.GtkBox = cast(*c.GtkBox, c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 0));
        c.gtk_widget_add_css_class(cast(*c.GtkWidget, zoom_box), "linked");

        const zoom_out_btn: *c.GtkWidget = c.gtk_button_new_from_icon_name("zoom-out-symbolic");
        c.gtk_widget_set_tooltip_text(zoom_out_btn, "Zoom Out (-)");

        const zoom_btn_w: *c.GtkWidget = c.gtk_button_new_with_label("Fit Width");
        c.gtk_widget_set_tooltip_text(zoom_btn_w, "Cycle Fit Width / Fit Page / 100% (s / a / 0)");
        const zoom_button: *c.GtkButton = cast(*c.GtkButton, zoom_btn_w);

        const zoom_in_btn: *c.GtkWidget = c.gtk_button_new_from_icon_name("zoom-in-symbolic");
        c.gtk_widget_set_tooltip_text(zoom_in_btn, "Zoom In (+)");

        c.gtk_box_append(zoom_box, zoom_out_btn);
        c.gtk_box_append(zoom_box, zoom_btn_w);
        c.gtk_box_append(zoom_box, zoom_in_btn);
        c.adw_header_bar_pack_end(header_bar, cast(*c.GtkWidget, zoom_box));

        c.adw_toolbar_view_add_top_bar(toolbar_view, cast(*c.GtkWidget, header_bar));

        // Search bar (hidden by default; toggled via / or Ctrl+F)
        const search_bar: *c.GtkSearchBar = cast(*c.GtkSearchBar, c.gtk_search_bar_new());
        c.gtk_search_bar_set_show_close_button(search_bar, 1);

        const search_box: *c.GtkBox = cast(*c.GtkBox, c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 6));
        const search_entry: *c.GtkSearchEntry = cast(*c.GtkSearchEntry, c.gtk_search_entry_new());
        c.gtk_widget_set_size_request(cast(*c.GtkWidget, search_entry), 280, -1);

        const search_label: *c.GtkLabel = cast(*c.GtkLabel, c.gtk_label_new(""));
        c.gtk_widget_add_css_class(cast(*c.GtkWidget, search_label), "dim-label");
        c.gtk_widget_set_size_request(cast(*c.GtkWidget, search_label), 72, -1);

        const nav_box: *c.GtkBox = cast(*c.GtkBox, c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 0));
        c.gtk_widget_add_css_class(cast(*c.GtkWidget, nav_box), "linked");
        const search_prev_btn: *c.GtkWidget = c.gtk_button_new_from_icon_name("go-up-symbolic");
        c.gtk_widget_set_tooltip_text(search_prev_btn, "Previous Match (Shift+Enter / N)");
        const search_next_btn: *c.GtkWidget = c.gtk_button_new_from_icon_name("go-down-symbolic");
        c.gtk_widget_set_tooltip_text(search_next_btn, "Next Match (Enter / n)");
        c.gtk_box_append(nav_box, search_prev_btn);
        c.gtk_box_append(nav_box, search_next_btn);

        c.gtk_box_append(search_box, cast(*c.GtkWidget, search_entry));
        c.gtk_box_append(search_box, cast(*c.GtkWidget, search_label));
        c.gtk_box_append(search_box, cast(*c.GtkWidget, nav_box));

        c.gtk_search_bar_set_child(search_bar, cast(*c.GtkWidget, search_box));
        c.gtk_search_bar_connect_entry(search_bar, cast(*c.GtkEditable, search_entry));
        c.adw_toolbar_view_add_top_bar(toolbar_view, cast(*c.GtkWidget, search_bar));

        // Collapsible Annotation Toolbar (hidden by default)
        const annot_bar_cb: c.TpzAnnotBarCallbacks = .{
            .on_tool_changed = onAnnotToolChanged,
            .on_color_changed = onAnnotColorChanged,
            .on_font_changed = onAnnotFontChanged,
            .on_stroke_width_changed = onAnnotStrokeWidthChanged,
            .on_undo_clicked = onAnnotUndoClicked,
            .on_redo_clicked = onAnnotRedoClicked,
            .on_save_clicked = onAnnotSaveClicked,
        };
        const annot_bar: *c.TpzAnnotBar = c.tpz_annot_bar_new(&annot_bar_cb, self) orelse return error.OutOfMemory;
        c.adw_toolbar_view_add_top_bar(toolbar_view, cast(*c.GtkWidget, c.tpz_annot_bar_widget(annot_bar).?));

        // Main stack: empty status page vs viewer canvas
        const stack: *c.GtkStack = cast(*c.GtkStack, c.gtk_stack_new());

        const empty_page: *c.AdwStatusPage = cast(*c.AdwStatusPage, c.adw_status_page_new());
        c.adw_status_page_set_title(empty_page, "Open a PDF Document");
        c.adw_status_page_set_description(empty_page, "Drop a PDF file here, press Ctrl+O, or pass a file path on the command line.");
        c.adw_status_page_set_icon_name(empty_page, "application-pdf-symbolic");
        const empty_open_btn: *c.GtkWidget = c.gtk_button_new_with_label("Open PDF…");
        c.gtk_widget_add_css_class(empty_open_btn, "pill");
        c.gtk_widget_add_css_class(empty_open_btn, "suggested-action");
        c.gtk_widget_set_halign(empty_open_btn, c.GTK_ALIGN_CENTER);
        c.adw_status_page_set_child(empty_page, empty_open_btn);
        _ = c.gtk_stack_add_named(stack, cast(*c.GtkWidget, empty_page), "empty");

        // Custom GPU-accelerated GtkScrollable canvas
        const cb: c.TpzCanvasCallbacks = .{
            .on_snapshot = onCanvasSnapshot,
            .on_resize = onCanvasResize,
            .on_scroll = onCanvasScroll,
            .on_scale_changed = onCanvasScaleChanged,
        };
        const canvas_ptr = c.tpz_canvas_new(&cb, self) orelse return error.OutOfMemory;
        const canvas: *c.GtkWidget = cast(*c.GtkWidget, canvas_ptr);

        const scrolled: *c.GtkScrolledWindow = cast(*c.GtkScrolledWindow, c.gtk_scrolled_window_new());
        c.gtk_scrolled_window_set_policy(scrolled, c.GTK_POLICY_AUTOMATIC, c.GTK_POLICY_AUTOMATIC);
        c.gtk_scrolled_window_set_kinetic_scrolling(scrolled, 1);
        c.gtk_scrolled_window_set_child(scrolled, canvas);
        _ = c.gtk_stack_add_named(stack, cast(*c.GtkWidget, scrolled), "viewer");

        c.gtk_stack_set_visible_child_name(stack, "empty");

        c.adw_toolbar_view_set_content(toolbar_view, cast(*c.GtkWidget, stack));
        c.adw_overlay_split_view_set_content(split_view, cast(*c.GtkWidget, toolbar_view));
        c.adw_toast_overlay_set_child(toast_overlay, cast(*c.GtkWidget, split_view));
        c.adw_application_window_set_content(win, cast(*c.GtkWidget, toast_overlay));

        self.* = .{
            .allocator = allocator,
            .io = io,
            .window = win,
            .toast_overlay = toast_overlay,
            .split_view = split_view,
            .toolbar_view = toolbar_view,
            .header_bar = header_bar,
            .window_title = window_title,
            .stack = stack,
            .scrolled = scrolled,
            .canvas = canvas,
            .page_entry = page_entry,
            .page_total_label = page_total_label,
            .zoom_button = zoom_button,
            .search_bar = search_bar,
            .search_entry = search_entry,
            .search_label = search_label,
            .annot_toggle_btn = annot_toggle_btn,
            .annot_bar = annot_bar,
            .sidebar = sidebar,
            .layout = DocumentLayout.init(allocator),
            .cache = TextureCache.init(allocator, DEFAULT_CACHE_BYTES),
            .history = JumpHistory.init(allocator),
        };

        // Wire button signals
        connect(open_btn, "clicked", &onOpenClicked, self);
        connect(empty_open_btn, "clicked", &onOpenClicked, self);
        connect(sidebar_btn, "clicked", &onSidebarClicked, self);
        connect(zoom_in_btn, "clicked", &onZoomInClicked, self);
        connect(zoom_out_btn, "clicked", &onZoomOutClicked, self);
        connect(zoom_button, "clicked", &onZoomCycleClicked, self);
        connect(dark_btn, "clicked", &onDarkModeClicked, self);
        connect(annot_toggle_btn, "toggled", &onAnnotToggleChanged, self);
        connect(search_btn, "clicked", &onSearchBtnClicked, self);
        connect(search_entry, "search-changed", &onSearchChanged, self);
        connect(search_entry, "activate", &onSearchNextClicked, self);
        connect(search_entry, "stop-search", &onSearchStop, self);
        connect(search_prev_btn, "clicked", &onSearchPrevClicked, self);
        connect(search_next_btn, "clicked", &onSearchNextClicked, self);
        connect(page_entry, "activate", &onPageEntryActivate, self);
        connect(split_view, "notify::show-sidebar", &onSplitViewShowSidebarNotify, self);
        connect(win, "close-request", &onWindowCloseRequest, self);
        connect(win, "destroy", &onWindowDestroy, self);

        // Keyboard controller on window (capture phase lets Ctrl shortcuts work anywhere;
        // single-key Vim shortcuts are skipped when an editable entry has focus)
        const key_ctrl: *c.GtkEventController = c.gtk_event_controller_key_new().?;
        connect(key_ctrl, "key-pressed", &onKeyPressed, self);
        c.gtk_widget_add_controller(cast(*c.GtkWidget, win), key_ctrl);

        // Pointer motion controller on canvas (tracks cursor position for Ctrl+Scroll zoom anchor)
        const motion_ctrl: *c.GtkEventController = c.gtk_event_controller_motion_new().?;
        connect(motion_ctrl, "motion", &onPointerMotion, self);
        c.gtk_widget_add_controller(canvas, motion_ctrl);

        // Scroll controller in capture phase to intercept Ctrl+Scroll for smooth zooming
        const scroll_ctrl: *c.GtkEventController = c.gtk_event_controller_scroll_new(
            c.GTK_EVENT_CONTROLLER_SCROLL_VERTICAL,
        ).?;
        c.gtk_event_controller_set_propagation_phase(scroll_ctrl, c.GTK_PHASE_CAPTURE);
        connect(scroll_ctrl, "scroll", &onCtrlScroll, self);
        c.gtk_widget_add_controller(cast(*c.GtkWidget, scrolled), scroll_ctrl);

        // Wayland touchpad pinch-to-zoom gesture
        const zoom_gesture: *c.GtkGesture = c.gtk_gesture_zoom_new().?;
        connect(zoom_gesture, "begin", &onPinchBegin, self);
        connect(zoom_gesture, "scale-changed", &onPinchScaleChanged, self);
        c.gtk_widget_add_controller(canvas, cast(*c.GtkEventController, zoom_gesture));

        // Primary click on canvas (follow internal/external links + focus canvas)
        const click_gesture: *c.GtkGesture = c.gtk_gesture_click_new().?;
        c.gtk_gesture_single_set_button(cast(*c.GtkGestureSingle, click_gesture), 0); // All buttons (1 = link, 8/9 = back/fwd)
        connect(click_gesture, "pressed", &onCanvasClick, self);
        c.gtk_widget_add_controller(canvas, cast(*c.GtkEventController, click_gesture));

        // Primary-button drag for text selection
        const select_drag: *c.GtkGesture = c.gtk_gesture_drag_new().?;
        c.gtk_gesture_single_set_button(cast(*c.GtkGestureSingle, select_drag), 1);
        connect(select_drag, "drag-begin", &onSelectDragBegin, self);
        connect(select_drag, "drag-update", &onSelectDragUpdate, self);
        connect(select_drag, "drag-end", &onSelectDragEnd, self);
        c.gtk_widget_add_controller(canvas, cast(*c.GtkEventController, select_drag));

        // Middle-click drag-to-pan gesture
        const drag_gesture: *c.GtkGesture = c.gtk_gesture_drag_new().?;
        c.gtk_gesture_single_set_button(cast(*c.GtkGestureSingle, drag_gesture), 2); // Middle button
        connect(drag_gesture, "drag-begin", &onDragBegin, self);
        connect(drag_gesture, "drag-update", &onDragUpdate, self);
        c.gtk_widget_add_controller(canvas, cast(*c.GtkEventController, drag_gesture));

        // Drag-and-drop PDF files onto window
        const drop_target: *c.GtkDropTarget = c.gtk_drop_target_new(c.g_file_get_type(), c.GDK_ACTION_COPY).?;
        connect(drop_target, "drop", &onFileDrop, self);
        c.gtk_widget_add_controller(cast(*c.GtkWidget, win), cast(*c.GtkEventController, drop_target));

        c.gtk_window_present(cast(*c.GtkWindow, win));
        return self;
    }

    pub fn openFile(self: *ViewerWindow, path_z: [:0]const u8) void {
        self.loadFileInternal(path_z, null, false);
    }

    fn reloadCurrentFile(self: *ViewerWindow) void {
        const path = self.current_path orelse return;
        const copy = self.allocator.allocSentinel(u8, path.len, 0) catch return;
        defer self.allocator.free(copy);
        @memcpy(copy, path);

        var pw_copy: ?[:0]u8 = null;
        if (self.current_password) |pw| {
            if (self.allocator.allocSentinel(u8, pw.len, 0)) |buf| {
                @memcpy(buf, pw);
                pw_copy = buf;
            } else |_| {}
        }
        defer if (pw_copy) |buf| self.allocator.free(buf);

        self.loadFileInternal(copy, pw_copy, true);
    }

    fn loadFileInternal(self: *ViewerWindow, path_z: [:0]const u8, password_z: ?[:0]const u8, preserve_view: bool) void {
        var prev_sx: f64 = 0.0;
        var prev_sy: f64 = 0.0;
        if (preserve_view) {
            c.tpz_canvas_get_scroll(self.canvas, &prev_sx, &prev_sy);
        }

        var err_buf: [256]u8 = @splat(0);
        const new_doc = Document.open(self.allocator, self.io, path_z, password_z, &err_buf) catch |err| {
            if (err == Document.OpenError.NeedsPassword and !preserve_view) {
                if (self.pending_pw_path) |old| self.allocator.free(old);
                if (self.allocator.allocSentinel(u8, path_z.len, 0)) |buf| {
                    @memcpy(buf, path_z);
                    self.pending_pw_path = buf;
                    const body: [*:0]const u8 = if (password_z != null)
                        "Incorrect password. Please try again."
                    else
                        "This PDF is encrypted. Enter the password to unlock it.";
                    c.tpz_prompt_password(cast(*c.GtkWidget, self.window), body, &onPasswordSubmitted, self);
                } else |_| {}
                return;
            }
            if (!preserve_view) {
                const msg = std.mem.sliceTo(&err_buf, 0);
                self.showToast(if (msg.len > 0) msg else "Failed to open PDF file");
            }
            return;
        };

        // Tear down previous renderer & document
        self.closeDocument(true);

        self.doc = new_doc;
        if (self.allocator.allocSentinel(u8, path_z.len, 0)) |p| {
            @memcpy(p, path_z);
            self.current_path = p;
        } else |_| {}
        if (password_z) |pw| {
            if (self.allocator.allocSentinel(u8, pw.len, 0)) |p| {
                @memcpy(p, pw);
                self.current_password = p;
            } else |_| {}
        }
        self.file_monitor = c.tpz_file_monitor_new(path_z.ptr, &onFileChangedOnDisk, self);

        self.layout.setPages(new_doc.page_sizes) catch {
            self.closeDocument(true);
            self.showToast("Out of memory loading document layout");
            return;
        };

        var vw: c_int = 800;
        var vh: c_int = 600;
        c.tpz_canvas_get_viewport(self.canvas, &vw, &vh);
        if (vw > 1 and vh > 1) {
            self.layout.setViewport(@floatFromInt(vw), @floatFromInt(vh));
        }
        self.surface_scale = c.tpz_canvas_get_surface_scale(self.canvas);

        self.renderer = Renderer.init(
            self.allocator,
            self.io,
            new_doc,
            &onRenderCompletedIdle,
            self,
        ) catch {
            self.closeDocument(true);
            self.showToast("Failed to start render workers");
            return;
        };

        // Update window title to filename
        const basename = std.Io.Dir.path.basename(path_z);
        var title_buf: [256]u8 = undefined;
        const title_z = std.mem.printSentinel(&title_buf, "{s}", .{basename}, 0) catch "Trapezist";
        c.adw_window_title_set_title(self.window_title, title_z.ptr);
        c.gtk_window_set_title(cast(*c.GtkWindow, self.window), title_z.ptr);

        var total_buf: [32]u8 = undefined;
        const total_z = std.mem.printSentinel(&total_buf, "/ {d}", .{new_doc.pageCount()}, 0) catch "/ ?";
        c.gtk_label_set_text(self.page_total_label, total_z.ptr);

        c.gtk_stack_set_visible_child_name(self.stack, "viewer");
        c.tpz_canvas_set_virtual_size(self.canvas, self.layout.total_width, self.layout.total_height);
        if (preserve_view) {
            c.tpz_canvas_set_scroll(self.canvas, prev_sx, prev_sy);
            self.showToast("Reloaded document");
        } else {
            c.tpz_canvas_set_scroll(self.canvas, 0.0, 0.0);
        }

        self.last_reported_page = std.math.maxInt(usize);
        self.sidebar.loadDocument(new_doc, self.renderer.?, self.surface_scale);
        self.updatePageIndicator(if (preserve_view) prev_sy else 0.0);
        self.updateZoomLabel();
        self.scheduleVisibleRenders();
        c.tpz_canvas_queue_draw(self.canvas);
        if (!preserve_view) {
            _ = c.gtk_widget_grab_focus(self.canvas);
        }
    }

    fn closeDocument(self: *ViewerWindow, update_ui: bool) void {
        if (self.file_monitor) |fm| {
            c.tpz_file_monitor_free(fm);
            self.file_monitor = null;
        }
        if (self.current_path) |p| {
            self.allocator.free(p);
            self.current_path = null;
        }
        if (self.current_password) |pw| {
            self.allocator.free(pw);
            self.current_password = null;
        }
        if (self.context_link_uri) |uri| {
            self.allocator.free(uri);
            self.context_link_uri = null;
        }
        self.context_annot_page = null;
        self.context_annot_obj = 0;
        self.context_annot_is_freetext = false;
        self.pending_text_edit = null;
        self.clearInkSession();
        self.move_annot_page = null;
        self.move_annot_active = false;
        self.dirty = false;
        if (update_ui) {
            c.adw_window_title_set_subtitle(self.window_title, "");
            c.tpz_annot_bar_set_dirty(self.annot_bar, 0);
            c.tpz_annot_bar_set_undo_redo(self.annot_bar, 0, 0);
        }
        self.clearSelection();
        self.clearSearch(update_ui);
        self.sidebar.clear(update_ui);
        self.history.clear();
        if (self.hovering_link) {
            self.hovering_link = false;
            if (update_ui) {
                c.tpz_canvas_set_pointer_cursor(self.canvas, 0);
            }
        }
        if (self.renderer) |r| {
            r.deinit();
            self.renderer = null;
        }
        self.cache.clear();
        self.layout.clear();
        if (self.doc) |d| {
            d.deinit();
            self.doc = null;
        }
    }

    fn showToast(self: *ViewerWindow, msg: []const u8) void {
        var buf: [300]u8 = undefined;
        const msg_z = std.mem.printSentinel(&buf, "{s}", .{msg}, 0) catch "Error";
        const toast = c.adw_toast_new(msg_z.ptr);
        c.adw_toast_overlay_add_toast(self.toast_overlay, toast);
    }

    fn updateZoomLabel(self: *ViewerWindow) void {
        var buf: [32]u8 = undefined;
        const pct: u32 = @intFromFloat(@round(self.layout.zoom * 100.0));
        const label_z = switch (self.layout.zoom_mode) {
            .fit_width => std.mem.printSentinel(&buf, "Fit W ({d}%)", .{pct}, 0) catch "Fit W",
            .fit_page => std.mem.printSentinel(&buf, "Fit P ({d}%)", .{pct}, 0) catch "Fit P",
            .manual => std.mem.printSentinel(&buf, "{d}%", .{pct}, 0) catch "100%",
        };
        c.gtk_button_set_label(self.zoom_button, label_z.ptr);
    }

    fn updatePageIndicator(self: *ViewerWindow, scroll_y: f64) void {
        if (self.layout.pageCount() == 0) return;
        const cur = self.layout.currentPage(scroll_y, self.layout.viewport_height);
        if (cur == self.last_reported_page) return;
        self.last_reported_page = cur;
        self.sidebar.setActivePage(cur);

        var buf: [24]u8 = undefined;
        const txt = std.mem.printSentinel(&buf, "{d}", .{cur + 1}, 0) catch return;
        self.updating_page_entry = true;
        c.gtk_editable_set_text(cast(*c.GtkEditable, self.page_entry), txt.ptr);
        self.updating_page_entry = false;
    }

    fn applyZoom(self: *ViewerWindow, new_mode: ZoomMode, manual_zoom: f64, anchor_x: f64, anchor_y: f64) void {
        if (self.doc == null) return;

        var sx: f64 = 0.0;
        var sy: f64 = 0.0;
        c.tpz_canvas_get_scroll(self.canvas, &sx, &sy);

        const old_zoom = self.layout.zoom;
        const old_total_w = self.layout.total_width;

        switch (new_mode) {
            .fit_width => self.layout.setZoomMode(.fit_width),
            .fit_page => self.layout.setZoomMode(.fit_page),
            .manual => self.layout.setManualZoom(manual_zoom),
        }

        const new_pos = DocumentLayout.zoomAnchorScroll(
            sx,
            sy,
            old_zoom,
            self.layout.zoom,
            anchor_x,
            anchor_y,
            old_total_w,
            self.layout.total_width,
        );

        c.tpz_canvas_set_virtual_size(self.canvas, self.layout.total_width, self.layout.total_height);
        c.tpz_canvas_set_scroll(self.canvas, new_pos.x, new_pos.y);

        if (self.renderer) |r| {
            _ = r.bumpGeneration();
        }
        self.updateZoomLabel();
        self.scheduleVisibleRenders();
        self.sidebar.scheduleVisibleThumbnails();
        c.tpz_canvas_queue_draw(self.canvas);
    }

    fn pagePhysicalSize(self: *const ViewerWindow, page_index: usize) struct { w: i32, h: i32 } {
        const eff_scale: f64 = @floatCast(self.layout.effectiveRenderScale(self.surface_scale));
        const raw = self.layout.page_sizes_pt[page_index];
        const rot_w: f64 = if (self.layout.rotation_deg == 90 or self.layout.rotation_deg == 270) raw.height else raw.width;
        const rot_h: f64 = if (self.layout.rotation_deg == 90 or self.layout.rotation_deg == 270) raw.width else raw.height;
        const w: i32 = @max(1, @as(i32, @intFromFloat(@round(rot_w * eff_scale))));
        const h: i32 = @max(1, @as(i32, @intFromFloat(@round(rot_h * eff_scale))));
        return .{ .w = w, .h = h };
    }

    fn scheduleVisibleRenders(self: *ViewerWindow) void {
        const r = self.renderer orelse return;
        if (self.layout.pageCount() == 0) return;

        var sx: f64 = 0.0;
        var sy: f64 = 0.0;
        c.tpz_canvas_get_scroll(self.canvas, &sx, &sy);

        const eff_scale = self.layout.effectiveRenderScale(self.surface_scale);
        const s_key = self.layout.scaleKey(self.surface_scale);
        const range = self.layout.visibleRange(sy, self.layout.viewport_height, PREFETCH_PAGES);
        const center_page = self.layout.currentPage(sy, self.layout.viewport_height);
        const vw = self.layout.viewport_width;
        const vh = self.layout.viewport_height;

        var p = range.start;
        while (p < range.end) : (p += 1) {
            const dist: u32 = @intCast(if (p >= center_page) p - center_page else center_page - p);
            const phys = self.pagePhysicalSize(p);

            if (phys.w <= TILE_THRESHOLD_PX and phys.h <= TILE_THRESHOLD_PX) {
                if (self.cache.getExact(p, s_key) != null) continue;
                r.enqueue(p, eff_scale, s_key, dist, self.layout.rotation_deg, self.dark_mode);
                continue;
            }

            // Deep zoom: render only viewport-visible 512x512 tiles
            const rect = self.layout.page_rects[p];
            const vis_x0 = @max(0.0, sx - rect.x);
            const vis_y0 = @max(0.0, sy - rect.y);
            const vis_x1 = @min(rect.width, sx + vw - rect.x);
            const vis_y1 = @min(rect.height, sy + vh - rect.y);
            if (vis_x1 <= vis_x0 or vis_y1 <= vis_y0) continue;

            const phys_per_css_x = @as(f64, @floatFromInt(phys.w)) / @max(1.0, rect.width);
            const phys_per_css_y = @as(f64, @floatFromInt(phys.h)) / @max(1.0, rect.height);
            const tiles_x: i32 = @divTrunc(phys.w + TILE_SIZE_PX - 1, TILE_SIZE_PX);
            const tiles_y: i32 = @divTrunc(phys.h + TILE_SIZE_PX - 1, TILE_SIZE_PX);

            const tx0: i32 = std.math.clamp(@divFloor(@as(i32, @intFromFloat(vis_x0 * phys_per_css_x)), TILE_SIZE_PX), 0, tiles_x);
            const ty0: i32 = std.math.clamp(@divFloor(@as(i32, @intFromFloat(vis_y0 * phys_per_css_y)), TILE_SIZE_PX), 0, tiles_y);
            const tx1: i32 = std.math.clamp(@divFloor(@as(i32, @intFromFloat(@ceil(vis_x1 * phys_per_css_x))) + TILE_SIZE_PX - 1, TILE_SIZE_PX), 0, tiles_x);
            const ty1: i32 = std.math.clamp(@divFloor(@as(i32, @intFromFloat(@ceil(vis_y1 * phys_per_css_y))) + TILE_SIZE_PX - 1, TILE_SIZE_PX), 0, tiles_y);

            var ty = ty0;
            while (ty < ty1) : (ty += 1) {
                var tx = tx0;
                while (tx < tx1) : (tx += 1) {
                    const utx: u16 = @intCast(tx);
                    const uty: u16 = @intCast(ty);
                    if (self.cache.getTile(p, s_key, utx, uty, true) != null) continue;
                    const cx = tx * TILE_SIZE_PX;
                    const cy = ty * TILE_SIZE_PX;
                    const cw = @min(TILE_SIZE_PX, phys.w - cx);
                    const ch = @min(TILE_SIZE_PX, phys.h - cy);
                    if (cw <= 0 or ch <= 0) continue;
                    r.enqueueTile(p, eff_scale, s_key, dist, self.layout.rotation_deg, self.dark_mode, utx, uty, cx, cy, cw, ch);
                }
            }
        }
    }

    fn jumpToLocation(self: *ViewerWindow, page_index: usize, y_pt: f32, record_history: bool) void {
        if (self.layout.pageCount() == 0) return;
        var sx: f64 = 0.0;
        var sy: f64 = 0.0;
        c.tpz_canvas_get_scroll(self.canvas, &sx, &sy);
        if (record_history) {
            self.history.push(.{ .scroll_x = sx, .scroll_y = sy });
        }
        const y = if (y_pt > 0.0)
            self.layout.pagePointScrollY(page_index, y_pt)
        else
            self.layout.pageTopScrollY(page_index);
        c.tpz_canvas_set_scroll(self.canvas, sx, y);
        self.scheduleVisibleRenders();
    }

    fn jumpToPage(self: *ViewerWindow, page_index: usize) void {
        self.jumpToLocation(page_index, 0.0, true);
    }

    fn rotatePages(self: *ViewerWindow, delta_deg: i32) void {
        if (self.layout.pageCount() == 0) return;
        var sx: f64 = 0.0;
        var sy: f64 = 0.0;
        c.tpz_canvas_get_scroll(self.canvas, &sx, &sy);
        const cur_page = self.layout.currentPage(sy, self.layout.viewport_height);

        self.clearSelection();
        self.layout.rotateBy(delta_deg);
        self.cache.clear();
        if (self.renderer) |r| _ = r.bumpGeneration();
        c.tpz_canvas_set_virtual_size(self.canvas, self.layout.total_width, self.layout.total_height);
        c.tpz_canvas_set_scroll(self.canvas, 0.0, self.layout.pageTopScrollY(cur_page));
        self.updateZoomLabel();
        self.scheduleVisibleRenders();
        self.sidebar.scheduleVisibleThumbnails();
        c.tpz_canvas_queue_draw(self.canvas);
    }

    fn linkAtViewport(self: *ViewerWindow, vx: f64, vy: f64) ?PageLink {
        const doc = self.doc orelse return null;
        if (self.layout.pageCount() == 0) return null;

        var sx: f64 = 0.0;
        var sy: f64 = 0.0;
        c.tpz_canvas_get_scroll(self.canvas, &sx, &sy);

        const hit = self.layout.hitTest(vx + sx, vy + sy) orelse return null;
        const links = doc.getPageLinks(hit.page_index);
        for (links) |lnk| {
            if (lnk.contains(hit.x_pt, hit.y_pt)) return lnk;
        }
        return null;
    }

    fn clearSearch(self: *ViewerWindow, update_ui: bool) void {
        if (self.search_matches.len > 0) {
            self.allocator.free(self.search_matches);
            self.search_matches = &.{};
        }
        self.current_match = null;
        if (update_ui) {
            c.gtk_label_set_text(self.search_label, "");
        }
    }

    fn clearSelection(self: *ViewerWindow) void {
        if (self.sel_rects.len > 0) {
            self.allocator.free(self.sel_rects);
            self.sel_rects = &.{};
        }
        self.sel_page = null;
        self.sel_dragging = false;
    }

    fn invalidateAndRerenderPage(self: *ViewerWindow, page_index: usize) void {
        self.cache.invalidatePage(page_index);
        if (self.renderer) |r| _ = r.bumpGeneration();
        self.scheduleVisibleRenders();
        self.sidebar.invalidateThumbPage(page_index);
        if (self.doc) |doc| {
            self.sidebar.refreshAnnotations(doc);
        }
        c.tpz_canvas_queue_draw(self.canvas);
    }

    fn markDirty(self: *ViewerWindow) void {
        self.dirty = true;
        c.adw_window_title_set_subtitle(self.window_title, "Unsaved changes");
        c.tpz_annot_bar_set_dirty(self.annot_bar, 1);
        self.updateUndoRedoState();
    }

    fn clearDirty(self: *ViewerWindow) void {
        self.dirty = false;
        c.adw_window_title_set_subtitle(self.window_title, "");
        c.tpz_annot_bar_set_dirty(self.annot_bar, 0);
        self.updateUndoRedoState();
    }

    fn updateUndoRedoState(self: *ViewerWindow) void {
        const has_ink_strokes = self.ink_strokes.items.len > 0;
        const can_undo = has_ink_strokes or (if (self.doc) |d| d.canUndo() else false);
        const can_redo = !has_ink_strokes and (if (self.doc) |d| d.canRedo() else false);
        c.tpz_annot_bar_set_undo_redo(
            self.annot_bar,
            if (can_undo) 1 else 0,
            if (can_redo) 1 else 0,
        );
    }

    fn performUndo(self: *ViewerWindow) void {
        // If mid-signature in Draw mode, undo the last uncommitted stroke first
        if (self.ink_strokes.items.len > 0) {
            const last_cnt: usize = @intCast(self.ink_strokes.pop().?);
            if (last_cnt <= self.ink_points.items.len) {
                self.ink_points.shrinkRetainingCapacity(self.ink_points.items.len - last_cnt);
            } else {
                self.ink_points.clearRetainingCapacity();
            }
            if (self.ink_strokes.items.len == 0) {
                self.clearInkSession();
            }
            self.updateUndoRedoState();
            c.tpz_canvas_queue_draw(self.canvas);
            return;
        }

        const doc = self.doc orelse return;
        if (!doc.canUndo()) return;

        var err_buf: [256]u8 = @splat(0);
        doc.undo(&err_buf) catch {
            const msg = std.mem.sliceTo(&err_buf, 0);
            self.showToast(if (msg.len > 0) msg else "Nothing to undo");
            return;
        };

        self.cache.clear();
        if (self.renderer) |r| _ = r.bumpGeneration();
        self.scheduleVisibleRenders();
        self.sidebar.invalidateAllThumbs();
        self.sidebar.refreshAnnotations(doc);
        c.tpz_canvas_queue_draw(self.canvas);
        if (doc.hasUnsavedChanges()) {
            self.markDirty();
        } else {
            self.clearDirty();
        }
    }

    fn performRedo(self: *ViewerWindow) void {
        if (self.ink_strokes.items.len > 0) return;
        const doc = self.doc orelse return;
        if (!doc.canRedo()) return;

        var err_buf: [256]u8 = @splat(0);
        doc.redo(&err_buf) catch {
            const msg = std.mem.sliceTo(&err_buf, 0);
            self.showToast(if (msg.len > 0) msg else "Nothing to redo");
            return;
        };

        self.cache.clear();
        if (self.renderer) |r| _ = r.bumpGeneration();
        self.scheduleVisibleRenders();
        self.sidebar.invalidateAllThumbs();
        self.sidebar.refreshAnnotations(doc);
        c.tpz_canvas_queue_draw(self.canvas);
        if (doc.hasUnsavedChanges()) {
            self.markDirty();
        } else {
            self.clearDirty();
        }
    }

    fn updateCanvasCursor(self: *ViewerWindow) void {
        const cursor_name: ?[*:0]const u8 = switch (self.annot_tool) {
            .select => if (self.hovering_link) "pointer" else null,
            .highlight => "text",
            .freetext => "text",
            .ink => "crosshair",
        };
        c.tpz_canvas_set_cursor(self.canvas, cursor_name);
    }

    fn setAnnotTool(self: *ViewerWindow, tool: AnnotTool) void {
        if (self.annot_tool == .ink and tool != .ink) {
            self.commitInkSession();
        }
        self.annot_tool = tool;
        c.tpz_annot_bar_set_tool(self.annot_bar, @backingInt(tool));
        const col = switch (tool) {
            .highlight => self.highlight_color,
            .freetext => self.freetext_color,
            .ink => self.ink_color,
            .select => self.highlight_color,
        };
        c.tpz_annot_bar_set_color(self.annot_bar, col[0], col[1], col[2]);
        self.updateCanvasCursor();
    }

    fn clearInkSession(self: *ViewerWindow) void {
        self.ink_session_page = null;
        self.ink_strokes.clearRetainingCapacity();
        self.ink_points.clearRetainingCapacity();
        self.ink_active_stroke_start = 0;
        self.ink_dragging = false;
    }

    fn commitInkSession(self: *ViewerWindow) void {
        const page = self.ink_session_page orelse return;
        const doc = self.doc orelse {
            self.clearInkSession();
            return;
        };
        if (self.ink_strokes.items.len == 0 or self.ink_points.items.len == 0) {
            self.clearInkSession();
            return;
        }

        var err_buf: [256]u8 = @splat(0);
        _ = doc.addInk(
            page,
            self.ink_strokes.items,
            self.ink_points.items,
            self.ink_stroke_width,
            self.ink_color,
            1.0,
            &err_buf,
        ) catch {
            const msg = std.mem.sliceTo(&err_buf, 0);
            self.showToast(if (msg.len > 0) msg else "Failed to add ink annotation");
            self.clearInkSession();
            return;
        };

        self.clearInkSession();
        self.markDirty();
        self.invalidateAndRerenderPage(page);
    }

    fn annotAtViewport(self: *ViewerWindow, vx: f64, vy: f64, include_widgets: bool) ?struct { page_index: usize, annot: PageAnnot } {
        const doc = self.doc orelse return null;
        if (self.layout.pageCount() == 0) return null;

        var sx: f64 = 0.0;
        var sy: f64 = 0.0;
        c.tpz_canvas_get_scroll(self.canvas, &sx, &sy);

        const hit = self.layout.hitTest(vx + sx, vy + sy) orelse return null;
        const annots = doc.listPageAnnots(self.allocator, hit.page_index) catch return null;
        defer freePageAnnots(self.allocator, annots);

        // Iterate in reverse so top-most (most recently created) annotation wins
        var i: usize = annots.len;
        while (i > 0) {
            i -= 1;
            const a = annots[i];
            if (a.annot_type == .widget and !include_widgets) continue;
            if (a.contains(hit.x_pt, hit.y_pt, 4.0)) {
                var copy = a;
                if (a.contents) |s| {
                    if (self.allocator.allocSentinel(u8, s.len, 0)) |dup| {
                        @memcpy(dup, s);
                        copy.contents = dup;
                    } else |_| {
                        copy.contents = null;
                    }
                }
                return .{ .page_index = hit.page_index, .annot = copy };
            }
        }
        return null;
    }

    fn highlightCurrentSelection(self: *ViewerWindow) void {
        const doc = self.doc orelse return;
        const page = self.sel_page orelse return;
        if (self.sel_rects.len == 0) return;
        if (!doc.isPdf()) {
            self.showToast("Annotations are only supported on PDF files");
            return;
        }

        var err_buf: [256]u8 = @splat(0);
        _ = doc.addHighlight(page, self.sel_rects, self.highlight_color, 0.45, &err_buf) catch {
            const msg = std.mem.sliceTo(&err_buf, 0);
            self.showToast(if (msg.len > 0) msg else "Failed to create highlight");
            return;
        };
        self.clearSelection();
        self.markDirty();
        self.invalidateAndRerenderPage(page);
    }

    fn computeFreeTextRect(self: *ViewerWindow, page_index: usize, origin_x: f32, origin_y: f32, text: []const u8, font_size: f32) SelectionRect {
        var max_cols: usize = 4;
        var lines: usize = 1;
        var cur_cols: usize = 0;
        for (text) |ch| {
            if (ch == '\n') {
                if (cur_cols > max_cols) max_cols = cur_cols;
                cur_cols = 0;
                lines += 1;
            } else {
                cur_cols += 1;
            }
        }
        if (cur_cols > max_cols) max_cols = cur_cols;

        const page_sz = if (page_index < self.layout.page_sizes_pt.len)
            self.layout.page_sizes_pt[page_index]
        else
            Layout.PageSizePt{ .width = 612.0, .height = 792.0 };

        const est_w: f32 = @max(60.0, @as(f32, @floatFromInt(max_cols)) * font_size * 0.62 + 16.0);
        const est_h: f32 = @max(font_size * 1.6, @as(f32, @floatFromInt(lines)) * font_size * 1.38 + 10.0);
        const x0 = std.math.clamp(origin_x, 4.0, @max(4.0, page_sz.width - 24.0));
        const y0 = std.math.clamp(origin_y, 4.0, @max(4.0, page_sz.height - 20.0));
        const x1 = @min(page_sz.width - 4.0, x0 + est_w);
        const y1 = @min(page_sz.height - 4.0, y0 + est_h);
        return .{ .x0 = x0, .y0 = y0, .x1 = x1, .y1 = y1 };
    }

    fn saveCurrentFile(self: *ViewerWindow) void {
        self.commitInkSession();
        const doc = self.doc orelse return;
        const path = self.current_path orelse return;
        if (!doc.isPdf()) {
            self.showToast("Saving is only supported for PDF documents");
            return;
        }

        // Pause file monitor across our own write so we don't trigger auto-reload
        if (self.file_monitor) |fm| {
            c.tpz_file_monitor_free(fm);
            self.file_monitor = null;
        }

        var err_buf: [256]u8 = @splat(0);
        if (doc.canSaveIncrementally()) {
            doc.save(path, true, &err_buf) catch {
                self.file_monitor = c.tpz_file_monitor_new(path.ptr, &onFileChangedOnDisk, self);
                const msg = std.mem.sliceTo(&err_buf, 0);
                self.showToast(if (msg.len > 0) msg else "Failed to save PDF");
                return;
            };
            self.file_monitor = c.tpz_file_monitor_new(path.ptr, &onFileChangedOnDisk, self);
            self.clearDirty();
            self.showToast("Saved PDF");
            return;
        }

        // Non-incremental fallback: write to sibling temp file, atomically rename, and reload
        var tmp_buf: [4096]u8 = undefined;
        const tmp_path = std.mem.printSentinel(&tmp_buf, "{s}.tpz.tmp", .{path}, 0) catch {
            self.file_monitor = c.tpz_file_monitor_new(path.ptr, &onFileChangedOnDisk, self);
            self.showToast("Path too long to save");
            return;
        };

        doc.save(tmp_path, false, &err_buf) catch {
            self.file_monitor = c.tpz_file_monitor_new(path.ptr, &onFileChangedOnDisk, self);
            const msg = std.mem.sliceTo(&err_buf, 0);
            self.showToast(if (msg.len > 0) msg else "Failed to save PDF");
            return;
        };

        const path_copy = self.allocator.allocSentinel(u8, path.len, 0) catch {
            self.file_monitor = c.tpz_file_monitor_new(path.ptr, &onFileChangedOnDisk, self);
            return;
        };
        defer self.allocator.free(path_copy);
        @memcpy(path_copy, path);

        std.Io.Dir.renameAbsolute(tmp_path, path_copy, self.io) catch {
            std.Io.Dir.deleteFileAbsolute(self.io, tmp_path) catch {};
            self.file_monitor = c.tpz_file_monitor_new(path.ptr, &onFileChangedOnDisk, self);
            self.showToast("Failed to replace PDF file");
            return;
        };

        self.clearDirty();
        self.reloadCurrentFile();
        self.showToast("Saved PDF");
    }

    fn saveFileAs(self: *ViewerWindow) void {
        self.commitInkSession();
        const doc = self.doc orelse return;
        if (!doc.isPdf()) {
            self.showToast("Saving is only supported for PDF documents");
            return;
        }
        var name_buf: [256]u8 = undefined;
        const name_z: [:0]const u8 = if (self.current_path) |p|
            std.mem.printSentinel(&name_buf, "{s}", .{std.Io.Dir.path.basename(p)}, 0) catch "document.pdf"
        else
            "document.pdf";
        c.tpz_show_save_dialog(cast(*c.GtkWindow, self.window), name_z.ptr, &onSaveAsDialogChosen, self);
    }

    fn copySelectionToClipboard(self: *ViewerWindow) void {
        const doc = self.doc orelse return;
        const page = self.sel_page orelse return;
        if (self.sel_rects.len == 0) return;

        const maybe_text = doc.copySelection(
            self.allocator,
            page,
            self.sel_ax_pt,
            self.sel_ay_pt,
            self.sel_bx_pt,
            self.sel_by_pt,
        ) catch return;
        const text = maybe_text orelse return;
        defer self.allocator.free(text);

        c.tpz_clipboard_set_text(self.canvas, text.ptr);
        self.showToast("Copied to clipboard");
    }

    fn updateSearchLabel(self: *ViewerWindow) void {
        if (self.search_matches.len == 0) {
            const q = std.mem.span(c.gtk_editable_get_text(cast(*c.GtkEditable, self.search_entry)));
            c.gtk_label_set_text(self.search_label, if (q.len > 0) "No matches" else "");
            return;
        }
        var buf: [32]u8 = undefined;
        const idx = (self.current_match orelse 0) + 1;
        const txt = std.mem.printSentinel(&buf, "{d} / {d}", .{ idx, self.search_matches.len }, 0) catch "";
        c.gtk_label_set_text(self.search_label, txt.ptr);
    }

    fn performSearch(self: *ViewerWindow, query_z: [:0]const u8) void {
        self.clearSearch(true);
        const doc = self.doc orelse return;
        if (query_z.len == 0) {
            c.tpz_canvas_queue_draw(self.canvas);
            return;
        }

        const matches = doc.searchAll(self.allocator, query_z) catch return;
        self.search_matches = matches;
        if (matches.len > 0) {
            // Jump to the first match on or after the current page
            var sx: f64 = 0.0;
            var sy: f64 = 0.0;
            c.tpz_canvas_get_scroll(self.canvas, &sx, &sy);
            const cur_page = self.layout.currentPage(sy, self.layout.viewport_height);

            var first_idx: usize = 0;
            for (matches, 0..) |m, i| {
                if (m.page_index >= cur_page) {
                    first_idx = i;
                    break;
                }
            }
            self.selectSearchMatch(first_idx);
        } else {
            self.updateSearchLabel();
            c.tpz_canvas_queue_draw(self.canvas);
        }
    }

    fn selectSearchMatch(self: *ViewerWindow, idx: usize) void {
        if (self.search_matches.len == 0) return;
        const target_idx = idx % self.search_matches.len;
        self.current_match = target_idx;
        const m = self.search_matches[target_idx];
        // Center the match vertically in the viewport
        const y_top = self.layout.pagePointScrollY(m.page_index, m.y0);
        const scroll_y = @max(0.0, y_top - self.layout.viewport_height * 0.35);
        var sx: f64 = 0.0;
        var sy: f64 = 0.0;
        c.tpz_canvas_get_scroll(self.canvas, &sx, &sy);
        self.history.push(.{ .scroll_x = sx, .scroll_y = sy });
        c.tpz_canvas_set_scroll(self.canvas, sx, scroll_y);
        self.updateSearchLabel();
        self.scheduleVisibleRenders();
        c.tpz_canvas_queue_draw(self.canvas);
    }

    fn stepSearchMatch(self: *ViewerWindow, delta: isize) void {
        if (self.search_matches.len == 0) return;
        const n: isize = @intCast(self.search_matches.len);
        const cur: isize = @intCast(self.current_match orelse 0);
        const next: usize = @intCast(@mod(cur + delta, n));
        self.selectSearchMatch(next);
    }

    fn executeAction(self: *ViewerWindow, action: keymap.Action) void {
        const vw = self.layout.viewport_width;
        const vh = self.layout.viewport_height;

        switch (action) {
            .none => {},
            .scroll_down => c.tpz_canvas_scroll_by(self.canvas, 0.0, SCROLL_STEP_PX),
            .scroll_up => c.tpz_canvas_scroll_by(self.canvas, 0.0, -SCROLL_STEP_PX),
            .scroll_left => c.tpz_canvas_scroll_by(self.canvas, -SCROLL_STEP_PX, 0.0),
            .scroll_right => c.tpz_canvas_scroll_by(self.canvas, SCROLL_STEP_PX, 0.0),
            .half_page_down => c.tpz_canvas_scroll_by(self.canvas, 0.0, vh * 0.5),
            .half_page_up => c.tpz_canvas_scroll_by(self.canvas, 0.0, -vh * 0.5),
            .page_down => c.tpz_canvas_scroll_by(self.canvas, 0.0, vh * 0.92),
            .page_up => c.tpz_canvas_scroll_by(self.canvas, 0.0, -vh * 0.92),
            .next_page => {
                if (self.search_matches.len > 0) {
                    self.stepSearchMatch(1);
                    return;
                }
                var sx: f64 = 0;
                var sy: f64 = 0;
                c.tpz_canvas_get_scroll(self.canvas, &sx, &sy);
                const cur = self.layout.currentPage(sy, vh);
                if (cur + 1 < self.layout.pageCount()) self.jumpToPage(cur + 1);
            },
            .prev_page => {
                var sx: f64 = 0;
                var sy: f64 = 0;
                c.tpz_canvas_get_scroll(self.canvas, &sx, &sy);
                const cur = self.layout.currentPage(sy, vh);
                if (cur > 0) self.jumpToPage(cur - 1);
            },
            .first_page => self.jumpToPage(0),
            .last_page => {
                if (self.layout.pageCount() > 0) self.jumpToPage(self.layout.pageCount() - 1);
            },
            .zoom_in => self.applyZoom(.manual, self.layout.zoom * ZOOM_STEP_FACTOR, vw * 0.5, vh * 0.5),
            .zoom_out => self.applyZoom(.manual, self.layout.zoom / ZOOM_STEP_FACTOR, vw * 0.5, vh * 0.5),
            .zoom_reset => self.applyZoom(.manual, 1.0, vw * 0.5, vh * 0.5),
            .zoom_fit_width => self.applyZoom(.fit_width, self.layout.zoom, vw * 0.5, vh * 0.5),
            .zoom_fit_page => self.applyZoom(.fit_page, self.layout.zoom, vw * 0.5, vh * 0.5),
            .open_file => self.showOpenDialog(),
            .save_file => self.saveCurrentFile(),
            .save_file_as => self.saveFileAs(),
            .print_document => self.printDocument(),
            .toggle_annotate => {
                if (self.doc == null) return;
                if (!self.chrome_visible) {
                    self.chrome_visible = true;
                    c.adw_toolbar_view_set_reveal_top_bars(self.toolbar_view, 1);
                }
                const next = c.tpz_annot_bar_get_revealed(self.annot_bar) == 0;
                c.tpz_annot_bar_set_revealed(self.annot_bar, if (next) 1 else 0);
                self.updating_annot_toggle = true;
                c.gtk_toggle_button_set_active(self.annot_toggle_btn, if (next) 1 else 0);
                self.updating_annot_toggle = false;
                if (!next) {
                    self.setAnnotTool(.select);
                }
            },
            .undo => self.performUndo(),
            .redo => self.performRedo(),
            .open_search => {
                if (!self.chrome_visible) {
                    self.chrome_visible = true;
                    c.adw_toolbar_view_set_reveal_top_bars(self.toolbar_view, 1);
                }
                c.gtk_search_bar_set_search_mode(self.search_bar, 1);
                _ = c.gtk_widget_grab_focus(cast(*c.GtkWidget, self.search_entry));
                c.gtk_editable_select_region(cast(*c.GtkEditable, self.search_entry), 0, -1);
            },
            .search_next => self.stepSearchMatch(1),
            .search_prev => self.stepSearchMatch(-1),
            .copy_selection => self.copySelectionToClipboard(),
            .focus_page_entry => {
                if (!self.chrome_visible) {
                    self.chrome_visible = true;
                    c.adw_toolbar_view_set_reveal_top_bars(self.toolbar_view, 1);
                }
                _ = c.gtk_widget_grab_focus(cast(*c.GtkWidget, self.page_entry));
                c.gtk_editable_select_region(cast(*c.GtkEditable, self.page_entry), 0, -1);
            },
            .toggle_fullscreen => {
                self.is_fullscreen = !self.is_fullscreen;
                if (self.is_fullscreen) {
                    c.gtk_window_fullscreen(cast(*c.GtkWindow, self.window));
                } else {
                    c.gtk_window_unfullscreen(cast(*c.GtkWindow, self.window));
                }
            },
            .toggle_chrome => {
                self.chrome_visible = !self.chrome_visible;
                c.adw_toolbar_view_set_reveal_top_bars(self.toolbar_view, if (self.chrome_visible) 1 else 0);
            },
            .toggle_sidebar => {
                const shown = c.adw_overlay_split_view_get_show_sidebar(self.split_view) != 0;
                const next = !shown;
                c.adw_overlay_split_view_set_show_sidebar(self.split_view, if (next) 1 else 0);
                self.sidebar.setVisible(next);
            },
            .toggle_dark_mode => {
                self.dark_mode = !self.dark_mode;
                self.cache.clear();
                if (self.renderer) |r| _ = r.bumpGeneration();
                self.scheduleVisibleRenders();
                self.sidebar.scheduleVisibleThumbnails();
                c.tpz_canvas_queue_draw(self.canvas);
            },
            .toggle_dual_page => {
                if (self.layout.pageCount() == 0) return;
                var sx: f64 = 0.0;
                var sy: f64 = 0.0;
                c.tpz_canvas_get_scroll(self.canvas, &sx, &sy);
                const cur_page = self.layout.currentPage(sy, self.layout.viewport_height);

                const next: Layout.LayoutMode = if (self.layout.layout_mode == .single) .dual else .single;
                self.layout.setLayoutMode(next);
                if (self.renderer) |r| _ = r.bumpGeneration();
                c.tpz_canvas_set_virtual_size(self.canvas, self.layout.total_width, self.layout.total_height);
                c.tpz_canvas_set_scroll(self.canvas, 0.0, self.layout.pageTopScrollY(cur_page));
                self.updateZoomLabel();
                self.scheduleVisibleRenders();
                self.sidebar.scheduleVisibleThumbnails();
                c.tpz_canvas_queue_draw(self.canvas);
                self.showToast(if (next == .dual) "Dual-page view" else "Single-page view");
            },
            .rotate_cw => self.rotatePages(90),
            .rotate_ccw => self.rotatePages(-90),
            .history_back => {
                var sx: f64 = 0.0;
                var sy: f64 = 0.0;
                c.tpz_canvas_get_scroll(self.canvas, &sx, &sy);
                if (self.history.goBack(.{ .scroll_x = sx, .scroll_y = sy })) |dest| {
                    c.tpz_canvas_set_scroll(self.canvas, dest.scroll_x, dest.scroll_y);
                    self.scheduleVisibleRenders();
                }
            },
            .history_forward => {
                var sx: f64 = 0.0;
                var sy: f64 = 0.0;
                c.tpz_canvas_get_scroll(self.canvas, &sx, &sy);
                if (self.history.goForward(.{ .scroll_x = sx, .scroll_y = sy })) |dest| {
                    c.tpz_canvas_set_scroll(self.canvas, dest.scroll_x, dest.scroll_y);
                    self.scheduleVisibleRenders();
                }
            },
            .quit => c.gtk_window_close(cast(*c.GtkWindow, self.window)),
        }
    }

    fn printDocument(self: *ViewerWindow) void {
        const doc = self.doc orelse return;
        const n = doc.pageCount();
        if (n == 0) return;
        c.tpz_print_document(
            cast(*c.GtkWindow, self.window),
            @intCast(n),
            &onPrintRenderPage,
            &c.tpz_samples_free,
            self,
        );
    }

    fn onPrintRenderPage(
        userdata: ?*anyopaque,
        page_index: c_int,
        dpi: f32,
        out_rgba: [*c][*c]u8,
        out_w: [*c]c_int,
        out_h: [*c]c_int,
        out_stride: [*c]c_int,
    ) callconv(.c) c_int {
        const self: *ViewerWindow = @ptrCast(@alignCast(userdata orelse return -1));
        const doc = self.doc orelse return -1;
        if (page_index < 0) return -1;

        const scale = dpi / 72.0;
        const pix = doc.renderPage(doc.root_ctx, @intCast(page_index), scale, self.layout.rotation_deg, false) orelse return -1;
        out_rgba.* = pix.samples;
        out_w.* = pix.width;
        out_h.* = pix.height;
        out_stride.* = pix.stride;
        return 0;
    }

    fn showOpenDialog(self: *ViewerWindow) void {
        const dialog = c.gtk_file_dialog_new();
        c.gtk_file_dialog_set_title(dialog, "Open PDF Document");

        const filter = c.gtk_file_filter_new();
        c.gtk_file_filter_set_name(filter, "PDF Documents");
        c.gtk_file_filter_add_mime_type(filter, "application/pdf");
        c.gtk_file_filter_add_suffix(filter, "pdf");

        const filters = c.g_list_store_new(c.gtk_file_filter_get_type());
        c.g_list_store_append(filters, filter);
        c.g_object_unref(filter);
        c.gtk_file_dialog_set_filters(dialog, cast(*c.GListModel, filters));
        c.g_object_unref(filters);

        c.gtk_file_dialog_open(dialog, cast(*c.GtkWindow, self.window), null, &onFileDialogFinished, self);
        c.g_object_unref(dialog);
    }

    // ---------------- Canvas Callbacks ----------------

    fn onCanvasSnapshot(userdata: ?*anyopaque, snapshot: ?*anyopaque, width: c_int, height: c_int) callconv(.c) void {
        const self: *ViewerWindow = @ptrCast(@alignCast(userdata orelse return));
        const w: f32 = @floatFromInt(width);
        const h: f32 = @floatFromInt(height);

        // Neutral dark-ish backdrop behind PDF pages
        c.tpz_snapshot_draw_rect(snapshot, 0, 0, w, h, 0.16, 0.16, 0.18, 1.0);

        if (self.layout.pageCount() == 0) return;

        var sx: f64 = 0.0;
        var sy: f64 = 0.0;
        c.tpz_canvas_get_scroll(self.canvas, &sx, &sy);

        const s_key = self.layout.scaleKey(self.surface_scale);
        const vis = self.layout.visibleRange(sy, @floatFromInt(height), 0);

        var p = vis.start;
        while (p < vis.end) : (p += 1) {
            const rect = self.layout.page_rects[p];
            const rx: f32 = @floatCast(rect.x - sx);
            const ry: f32 = @floatCast(rect.y - sy);
            const rw: f32 = @floatCast(rect.width);
            const rh: f32 = @floatCast(rect.height);

            // Drop shadow + paper placeholder
            c.tpz_snapshot_draw_page_shadow(snapshot, rx, ry, rw, rh);
            if (self.dark_mode) {
                c.tpz_snapshot_draw_rect(snapshot, rx, ry, rw, rh, 0.118, 0.118, 0.133, 1.0);
            } else {
                c.tpz_snapshot_draw_rect(snapshot, rx, ry, rw, rh, 1.0, 1.0, 1.0, 1.0);
            }

            const phys = self.pagePhysicalSize(p);
            if (phys.w <= TILE_THRESHOLD_PX and phys.h <= TILE_THRESHOLD_PX) {
                if (self.cache.getExact(p, s_key)) |tex| {
                    c.tpz_snapshot_draw_texture(snapshot, tex, rx, ry, rw, rh, 0);
                } else if (self.cache.getBestFallback(p, s_key)) |fb| {
                    c.tpz_snapshot_draw_texture(snapshot, fb.handle, rx, ry, rw, rh, 1);
                }
            } else {
                // Draw full-page fallback underneath while crisp 512x512 tiles stream in
                if (self.cache.getBestFallback(p, s_key)) |fb| {
                    c.tpz_snapshot_draw_texture(snapshot, fb.handle, rx, ry, rw, rh, 1);
                }
                const vis_x0 = @max(0.0, sx - rect.x);
                const vis_y0 = @max(0.0, sy - rect.y);
                const vis_x1 = @min(rect.width, sx + @as(f64, w) - rect.x);
                const vis_y1 = @min(rect.height, sy + @as(f64, h) - rect.y);
                if (vis_x1 > vis_x0 and vis_y1 > vis_y0) {
                    const fw: f64 = @floatFromInt(phys.w);
                    const fh: f64 = @floatFromInt(phys.h);
                    const phys_per_css_x = fw / @max(1.0, rect.width);
                    const phys_per_css_y = fh / @max(1.0, rect.height);
                    const tiles_x: i32 = @divTrunc(phys.w + TILE_SIZE_PX - 1, TILE_SIZE_PX);
                    const tiles_y: i32 = @divTrunc(phys.h + TILE_SIZE_PX - 1, TILE_SIZE_PX);

                    const tx0: i32 = std.math.clamp(@divFloor(@as(i32, @intFromFloat(vis_x0 * phys_per_css_x)), TILE_SIZE_PX), 0, tiles_x);
                    const ty0: i32 = std.math.clamp(@divFloor(@as(i32, @intFromFloat(vis_y0 * phys_per_css_y)), TILE_SIZE_PX), 0, tiles_y);
                    const tx1: i32 = std.math.clamp(@divFloor(@as(i32, @intFromFloat(@ceil(vis_x1 * phys_per_css_x))) + TILE_SIZE_PX - 1, TILE_SIZE_PX), 0, tiles_x);
                    const ty1: i32 = std.math.clamp(@divFloor(@as(i32, @intFromFloat(@ceil(vis_y1 * phys_per_css_y))) + TILE_SIZE_PX - 1, TILE_SIZE_PX), 0, tiles_y);

                    var ty = ty0;
                    while (ty < ty1) : (ty += 1) {
                        var tx = tx0;
                        while (tx < tx1) : (tx += 1) {
                            if (self.cache.getTile(p, s_key, @intCast(tx), @intCast(ty), true)) |tile_tex| {
                                const cx: f64 = @floatFromInt(tx * TILE_SIZE_PX);
                                const cy: f64 = @floatFromInt(ty * TILE_SIZE_PX);
                                const cw: f64 = @floatFromInt(@min(TILE_SIZE_PX, phys.w - tx * TILE_SIZE_PX));
                                const ch: f64 = @floatFromInt(@min(TILE_SIZE_PX, phys.h - ty * TILE_SIZE_PX));
                                const dx0: f32 = rx + @as(f32, @floatCast(rect.width * (cx / fw)));
                                const dy0: f32 = ry + @as(f32, @floatCast(rect.height * (cy / fh)));
                                const dx1: f32 = rx + @as(f32, @floatCast(rect.width * ((cx + cw) / fw)));
                                const dy1: f32 = ry + @as(f32, @floatCast(rect.height * ((cy + ch) / fh)));
                                c.tpz_snapshot_draw_texture(snapshot, tile_tex, dx0, dy0, dx1 - dx0, dy1 - dy0, 0);
                            }
                        }
                    }
                }
            }

            // Draw search match highlights on this page
            if (self.search_matches.len > 0) {
                const px_per_pt = self.layout.zoom * Layout.PT_TO_CSS_PX;
                for (self.search_matches, 0..) |m, idx| {
                    if (m.page_index != p) continue;
                    const hx: f32 = rx + @as(f32, @floatCast(@as(f64, m.x0) * px_per_pt));
                    const hy: f32 = ry + @as(f32, @floatCast(@as(f64, m.y0) * px_per_pt));
                    const hw: f32 = @floatCast(@as(f64, @max(2.0, m.x1 - m.x0)) * px_per_pt);
                    const hh: f32 = @floatCast(@as(f64, @max(2.0, m.y1 - m.y0)) * px_per_pt);
                    if (self.current_match != null and self.current_match.? == idx) {
                        c.tpz_snapshot_draw_rect(snapshot, hx, hy, hw, hh, 1.0, 0.48, 0.0, 0.55);
                    } else {
                        c.tpz_snapshot_draw_rect(snapshot, hx, hy, hw, hh, 1.0, 0.85, 0.0, 0.35);
                    }
                }
            }

            // Draw text selection / highlight drag preview on this page
            if (self.sel_page != null and self.sel_page.? == p and self.sel_rects.len > 0) {
                const px_per_pt = self.layout.zoom * Layout.PT_TO_CSS_PX;
                for (self.sel_rects) |r| {
                    const p0 = self.layout.pagePtToViewPt(p, r.x0, r.y0);
                    const p1 = self.layout.pagePtToViewPt(p, r.x1, r.y1);
                    const vx0 = @min(p0.x, p1.x);
                    const vy0 = @min(p0.y, p1.y);
                    const vx1 = @max(p0.x, p1.x);
                    const vy1 = @max(p0.y, p1.y);
                    const hx: f32 = rx + @as(f32, @floatCast(@as(f64, vx0) * px_per_pt));
                    const hy: f32 = ry + @as(f32, @floatCast(@as(f64, vy0) * px_per_pt));
                    const hw: f32 = @floatCast(@as(f64, @max(1.0, vx1 - vx0)) * px_per_pt);
                    const hh: f32 = @floatCast(@as(f64, @max(1.0, vy1 - vy0)) * px_per_pt);
                    if (self.annot_tool == .highlight) {
                        c.tpz_snapshot_draw_rect(snapshot, hx, hy, hw, hh, self.highlight_color[0], self.highlight_color[1], self.highlight_color[2], 0.45);
                    } else {
                        c.tpz_snapshot_draw_rect(snapshot, hx, hy, hw, hh, 0.21, 0.52, 0.89, 0.35);
                    }
                }
            }

            // Draw live GPU ink strokes while signing / drawing on this page
            if (self.ink_session_page != null and self.ink_session_page.? == p and self.ink_points.items.len > 0) {
                const px_per_pt = self.layout.zoom * Layout.PT_TO_CSS_PX;
                const line_w: f32 = @floatCast(@max(1.0, @as(f64, self.ink_stroke_width) * px_per_pt));

                var offset: usize = 0;
                for (self.ink_strokes.items) |cnt| {
                    const n: usize = @intCast(cnt);
                    if (n > 0 and offset + n <= self.ink_points.items.len) {
                        self.ink_screen_scratch.clearRetainingCapacity();
                        for (self.ink_points.items[offset .. offset + n]) |pt| {
                            const vp = self.layout.pagePtToViewPt(p, pt.x, pt.y);
                            self.ink_screen_scratch.append(self.allocator, rx + @as(f32, @floatCast(@as(f64, vp.x) * px_per_pt))) catch break;
                            self.ink_screen_scratch.append(self.allocator, ry + @as(f32, @floatCast(@as(f64, vp.y) * px_per_pt))) catch break;
                        }
                        if (self.ink_screen_scratch.items.len >= 2) {
                            c.tpz_snapshot_draw_polyline(
                                snapshot,
                                self.ink_screen_scratch.items.ptr,
                                self.ink_screen_scratch.items.len / 2,
                                line_w,
                                self.ink_color[0],
                                self.ink_color[1],
                                self.ink_color[2],
                                1.0,
                            );
                        }
                    }
                    offset += n;
                }
                // Active stroke currently being dragged
                if (self.ink_dragging and self.ink_active_stroke_start < self.ink_points.items.len) {
                    self.ink_screen_scratch.clearRetainingCapacity();
                    for (self.ink_points.items[self.ink_active_stroke_start..]) |pt| {
                        const vp = self.layout.pagePtToViewPt(p, pt.x, pt.y);
                        self.ink_screen_scratch.append(self.allocator, rx + @as(f32, @floatCast(@as(f64, vp.x) * px_per_pt))) catch break;
                        self.ink_screen_scratch.append(self.allocator, ry + @as(f32, @floatCast(@as(f64, vp.y) * px_per_pt))) catch break;
                    }
                    if (self.ink_screen_scratch.items.len >= 2) {
                        c.tpz_snapshot_draw_polyline(
                            snapshot,
                            self.ink_screen_scratch.items.ptr,
                            self.ink_screen_scratch.items.len / 2,
                            line_w,
                            self.ink_color[0],
                            self.ink_color[1],
                            self.ink_color[2],
                            1.0,
                        );
                    }
                }
            }

            // Draw drag-to-move outline preview for an existing FreeText / Ink annotation
            if (self.move_annot_active and self.move_annot_page != null and self.move_annot_page.? == p) {
                const px_per_pt = self.layout.zoom * Layout.PT_TO_CSS_PX;
                const r = self.move_annot_orig_rect;
                const p0 = self.layout.pagePtToViewPt(p, r.x0 + self.move_annot_dx_pt, r.y0 + self.move_annot_dy_pt);
                const p1 = self.layout.pagePtToViewPt(p, r.x1 + self.move_annot_dx_pt, r.y1 + self.move_annot_dy_pt);
                const bx: f32 = rx + @as(f32, @floatCast(@as(f64, @min(p0.x, p1.x)) * px_per_pt));
                const by: f32 = ry + @as(f32, @floatCast(@as(f64, @min(p0.y, p1.y)) * px_per_pt));
                const bw: f32 = @floatCast(@as(f64, @max(6.0, @abs(p1.x - p0.x))) * px_per_pt);
                const bh: f32 = @floatCast(@as(f64, @max(6.0, @abs(p1.y - p0.y))) * px_per_pt);
                c.tpz_snapshot_draw_border(snapshot, bx, by, bw, bh, 2.0, 0.21, 0.52, 0.89, 0.9);
            }
        }
    }

    fn onCanvasResize(userdata: ?*anyopaque, width: c_int, height: c_int) callconv(.c) void {
        const self: *ViewerWindow = @ptrCast(@alignCast(userdata orelse return));
        if (width < 1 or height < 1) return;

        const old_zoom = self.layout.zoom;
        self.layout.setViewport(@floatFromInt(width), @floatFromInt(height));
        c.tpz_canvas_set_virtual_size(self.canvas, self.layout.total_width, self.layout.total_height);

        if (@abs(self.layout.zoom - old_zoom) > 1e-4) {
            if (self.renderer) |r| _ = r.bumpGeneration();
            self.updateZoomLabel();
        }
        self.scheduleVisibleRenders();
    }

    fn onCanvasScroll(userdata: ?*anyopaque, _: f64, scroll_y: f64) callconv(.c) void {
        const self: *ViewerWindow = @ptrCast(@alignCast(userdata orelse return));
        self.updatePageIndicator(scroll_y);
        self.scheduleVisibleRenders();
    }

    fn onCanvasScaleChanged(userdata: ?*anyopaque, scale: f64) callconv(.c) void {
        const self: *ViewerWindow = @ptrCast(@alignCast(userdata orelse return));
        if (@abs(self.surface_scale - scale) < 1e-4) return;
        self.surface_scale = scale;
        if (self.renderer) |r| _ = r.bumpGeneration();
        self.scheduleVisibleRenders();
    }

    fn onRenderCompletedIdle(userdata: ?*anyopaque) callconv(.c) void {
        const self: *ViewerWindow = @ptrCast(@alignCast(userdata orelse return));
        const r = self.renderer orelse return;

        self.completed_scratch.clearRetainingCapacity();
        r.drainCompleted(&self.completed_scratch);
        if (self.completed_scratch.items.len == 0) return;

        for (self.completed_scratch.items) |item| {
            const tex = c.tpz_texture_from_rgba(
                item.pixmap.samples,
                item.pixmap.len,
                item.pixmap.width,
                item.pixmap.height,
                item.pixmap.stride,
                &c.tpz_samples_free,
            );
            if (tex) |t| {
                if (!item.is_tile and self.sidebar.acceptRender(item.page_index, item.scale_key, t, item.pixmap.len)) {
                    // Consumed by sidebar thumbnail cache
                } else {
                    self.cache.putTile(item.page_index, item.scale_key, item.tile_x, item.tile_y, item.is_tile, t, item.pixmap.len) catch {
                        c.tpz_texture_unref(t);
                    };
                }
            } else {
                item.pixmap.deinit();
            }
        }
        c.tpz_canvas_queue_draw(self.canvas);
    }

    // ---------------- GTK Signal Callbacks ----------------

    fn onOpenClicked(_: *c.GtkButton, userdata: ?*anyopaque) callconv(.c) void {
        const self: *ViewerWindow = @ptrCast(@alignCast(userdata orelse return));
        self.showOpenDialog();
    }

    fn onSidebarClicked(_: *c.GtkButton, userdata: ?*anyopaque) callconv(.c) void {
        const self: *ViewerWindow = @ptrCast(@alignCast(userdata orelse return));
        self.executeAction(.toggle_sidebar);
    }

    fn onSplitViewShowSidebarNotify(sv: *c.AdwOverlaySplitView, _: ?*c.GParamSpec, userdata: ?*anyopaque) callconv(.c) void {
        const self: *ViewerWindow = @ptrCast(@alignCast(userdata orelse return));
        self.sidebar.setVisible(c.adw_overlay_split_view_get_show_sidebar(sv) != 0);
    }

    fn onZoomInClicked(_: *c.GtkButton, userdata: ?*anyopaque) callconv(.c) void {
        const self: *ViewerWindow = @ptrCast(@alignCast(userdata orelse return));
        self.executeAction(.zoom_in);
    }

    fn onZoomOutClicked(_: *c.GtkButton, userdata: ?*anyopaque) callconv(.c) void {
        const self: *ViewerWindow = @ptrCast(@alignCast(userdata orelse return));
        self.executeAction(.zoom_out);
    }

    fn onZoomCycleClicked(_: *c.GtkButton, userdata: ?*anyopaque) callconv(.c) void {
        const self: *ViewerWindow = @ptrCast(@alignCast(userdata orelse return));
        switch (self.layout.zoom_mode) {
            .fit_width => self.executeAction(.zoom_fit_page),
            .fit_page => self.executeAction(.zoom_reset),
            .manual => self.executeAction(.zoom_fit_width),
        }
    }

    fn onMenuAction(userdata: ?*anyopaque, name_ptr: [*c]const u8) callconv(.c) void {
        const self: *ViewerWindow = @ptrCast(@alignCast(userdata orelse return));
        if (name_ptr == null) return;
        const name = std.mem.span(name_ptr);
        if (std.mem.eql(u8, name, "open")) {
            self.executeAction(.open_file);
        } else if (std.mem.eql(u8, name, "save")) {
            self.executeAction(.save_file);
        } else if (std.mem.eql(u8, name, "save-as")) {
            self.executeAction(.save_file_as);
        } else if (std.mem.eql(u8, name, "print")) {
            self.executeAction(.print_document);
        } else if (std.mem.eql(u8, name, "search")) {
            self.executeAction(.open_search);
        } else if (std.mem.eql(u8, name, "toggle-annotate")) {
            self.executeAction(.toggle_annotate);
        } else if (std.mem.eql(u8, name, "copy")) {
            self.executeAction(.copy_selection);
        } else if (std.mem.eql(u8, name, "highlight-selection")) {
            self.highlightCurrentSelection();
        } else if (std.mem.eql(u8, name, "clear-selection")) {
            self.clearSelection();
            c.tpz_canvas_queue_draw(self.canvas);
        } else if (std.mem.eql(u8, name, "edit-annot")) {
            if (self.context_annot_page) |p| {
                self.openEditFreeTextByObj(p, self.context_annot_obj, self.pointer_x, self.pointer_y);
            }
        } else if (std.mem.eql(u8, name, "delete-annot")) {
            if (self.context_annot_page) |p| {
                if (self.doc) |doc| {
                    var err_buf: [256]u8 = @splat(0);
                    doc.deleteAnnot(p, self.context_annot_obj, &err_buf) catch {
                        const msg = std.mem.sliceTo(&err_buf, 0);
                        self.showToast(if (msg.len > 0) msg else "Failed to delete annotation");
                        return;
                    };
                    self.context_annot_page = null;
                    self.context_annot_obj = 0;
                    self.markDirty();
                    self.invalidateAndRerenderPage(p);
                }
            }
        } else if (std.mem.eql(u8, name, "open-context-link")) {
            if (self.context_link_uri) |uri| {
                c.tpz_launch_uri(cast(*c.GtkWindow, self.window), uri.ptr);
            }
        } else if (std.mem.eql(u8, name, "copy-context-link")) {
            if (self.context_link_uri) |uri| {
                c.tpz_clipboard_set_text(self.canvas, uri.ptr);
                self.showToast("Link copied to clipboard");
            }
        } else if (std.mem.eql(u8, name, "zoom-in")) {
            self.executeAction(.zoom_in);
        } else if (std.mem.eql(u8, name, "zoom-out")) {
            self.executeAction(.zoom_out);
        } else if (std.mem.eql(u8, name, "fit-width")) {
            self.executeAction(.zoom_fit_width);
        } else if (std.mem.eql(u8, name, "fit-page")) {
            self.executeAction(.zoom_fit_page);
        } else if (std.mem.eql(u8, name, "zoom-reset")) {
            self.executeAction(.zoom_reset);
        } else if (std.mem.eql(u8, name, "dual-page")) {
            self.executeAction(.toggle_dual_page);
        } else if (std.mem.eql(u8, name, "dark-mode")) {
            self.executeAction(.toggle_dark_mode);
        } else if (std.mem.eql(u8, name, "rotate-cw")) {
            self.executeAction(.rotate_cw);
        } else if (std.mem.eql(u8, name, "rotate-ccw")) {
            self.executeAction(.rotate_ccw);
        } else if (std.mem.eql(u8, name, "fullscreen")) {
            self.executeAction(.toggle_fullscreen);
        } else if (std.mem.eql(u8, name, "toggle-chrome")) {
            self.executeAction(.toggle_chrome);
        } else if (std.mem.eql(u8, name, "about")) {
            c.tpz_show_about_dialog(cast(*c.GtkWidget, self.window));
        }
    }

    fn onDarkModeClicked(_: *c.GtkButton, userdata: ?*anyopaque) callconv(.c) void {
        const self: *ViewerWindow = @ptrCast(@alignCast(userdata orelse return));
        self.executeAction(.toggle_dark_mode);
    }

    fn onAnnotToggleChanged(btn: *c.GtkToggleButton, userdata: ?*anyopaque) callconv(.c) void {
        const self: *ViewerWindow = @ptrCast(@alignCast(userdata orelse return));
        if (self.updating_annot_toggle) return;
        const active = c.gtk_toggle_button_get_active(btn) != 0;
        if (active and self.doc == null) {
            self.updating_annot_toggle = true;
            c.gtk_toggle_button_set_active(btn, 0);
            self.updating_annot_toggle = false;
            return;
        }
        c.tpz_annot_bar_set_revealed(self.annot_bar, if (active) 1 else 0);
        if (!active) {
            self.setAnnotTool(.select);
        }
    }

    fn onAnnotToolChanged(userdata: ?*anyopaque, tool_i: c_int) callconv(.c) void {
        const self: *ViewerWindow = @ptrCast(@alignCast(userdata orelse return));
        const tool: AnnotTool = switch (tool_i) {
            1 => .highlight,
            2 => .freetext,
            3 => .ink,
            else => .select,
        };
        self.setAnnotTool(tool);
    }

    fn onAnnotColorChanged(userdata: ?*anyopaque, r: f32, g: f32, b: f32) callconv(.c) void {
        const self: *ViewerWindow = @ptrCast(@alignCast(userdata orelse return));
        switch (self.annot_tool) {
            .highlight => self.highlight_color = .{ r, g, b },
            .freetext => self.freetext_color = .{ r, g, b },
            .ink => self.ink_color = .{ r, g, b },
            .select => self.highlight_color = .{ r, g, b },
        }
    }

    fn onAnnotFontChanged(userdata: ?*anyopaque, font_ptr: [*c]const u8, size_pt: f32) callconv(.c) void {
        const self: *ViewerWindow = @ptrCast(@alignCast(userdata orelse return));
        self.freetext_font_size = size_pt;
        if (font_ptr != null) {
            const span = std.mem.span(font_ptr);
            self.freetext_font_name = @splat(0);
            const n = @min(span.len, self.freetext_font_name.len - 1);
            @memcpy(self.freetext_font_name[0..n], span[0..n]);
        }
    }

    fn onAnnotStrokeWidthChanged(userdata: ?*anyopaque, width_pt: f32) callconv(.c) void {
        const self: *ViewerWindow = @ptrCast(@alignCast(userdata orelse return));
        self.ink_stroke_width = width_pt;
    }

    fn onAnnotUndoClicked(userdata: ?*anyopaque) callconv(.c) void {
        const self: *ViewerWindow = @ptrCast(@alignCast(userdata orelse return));
        self.performUndo();
    }

    fn onAnnotRedoClicked(userdata: ?*anyopaque) callconv(.c) void {
        const self: *ViewerWindow = @ptrCast(@alignCast(userdata orelse return));
        self.performRedo();
    }

    fn onAnnotSaveClicked(userdata: ?*anyopaque) callconv(.c) void {
        const self: *ViewerWindow = @ptrCast(@alignCast(userdata orelse return));
        self.saveCurrentFile();
    }

    fn openEditFreeTextByObj(self: *ViewerWindow, page_index: usize, obj_num: i32, vx: f64, vy: f64) void {
        const doc = self.doc orelse return;
        const annots = doc.listPageAnnots(self.allocator, page_index) catch return;
        defer freePageAnnots(self.allocator, annots);

        for (annots) |a| {
            if (a.obj_num == obj_num and a.annot_type == .free_text) {
                self.pending_text_edit = .{
                    .kind = .existing_freetext,
                    .page_index = page_index,
                    .obj_num = a.obj_num,
                    .rect = .{ .x0 = a.x0, .y0 = a.y0, .x1 = a.x1, .y1 = a.y1 },
                    .font_name = a.font_name,
                    .font_size = a.font_size,
                    .color = a.color,
                };
                c.tpz_show_text_annot_popover(
                    self.canvas,
                    vx,
                    vy,
                    "Edit Text",
                    if (a.contents) |s| s.ptr else "",
                    1,
                    &onTextAnnotApply,
                    &onTextAnnotDelete,
                    self,
                );
                return;
            }
        }
    }

    fn onTextAnnotApply(userdata: ?*anyopaque, text_ptr: [*c]const u8) callconv(.c) void {
        const self: *ViewerWindow = @ptrCast(@alignCast(userdata orelse return));
        const edit = self.pending_text_edit orelse return;
        self.pending_text_edit = null;
        const doc = self.doc orelse return;

        const text_slice: [:0]const u8 = if (text_ptr != null) std.mem.span(text_ptr) else "";
        const trimmed = std.mem.trim(u8, text_slice, " \t\r\n");
        var err_buf: [256]u8 = @splat(0);

        var font_buf: [16]u8 = undefined;
        const font_raw = std.mem.sliceTo(&edit.font_name, 0);
        const font_z: [:0]const u8 = std.mem.printSentinel(&font_buf, "{s}", .{if (font_raw.len > 0) font_raw else "Helv"}, 0) catch "Helv";

        switch (edit.kind) {
            .new_freetext => {
                if (trimmed.len == 0) return;
                const rect = self.computeFreeTextRect(edit.page_index, edit.rect.x0, edit.rect.y0, text_slice, edit.font_size);
                _ = doc.addFreeText(edit.page_index, rect, text_slice, font_z, edit.font_size, edit.color, &err_buf) catch {
                    const msg = std.mem.sliceTo(&err_buf, 0);
                    self.showToast(if (msg.len > 0) msg else "Failed to add text annotation");
                    return;
                };
                self.markDirty();
                self.invalidateAndRerenderPage(edit.page_index);
            },
            .existing_freetext => {
                if (trimmed.len == 0) {
                    doc.deleteAnnot(edit.page_index, edit.obj_num, &err_buf) catch return;
                } else {
                    const rect = self.computeFreeTextRect(edit.page_index, edit.rect.x0, edit.rect.y0, text_slice, edit.font_size);
                    doc.updateFreeText(edit.page_index, edit.obj_num, rect, text_slice, font_z, edit.font_size, edit.color, &err_buf) catch {
                        const msg = std.mem.sliceTo(&err_buf, 0);
                        self.showToast(if (msg.len > 0) msg else "Failed to update text annotation");
                        return;
                    };
                }
                self.markDirty();
                self.invalidateAndRerenderPage(edit.page_index);
            },
            .text_widget => {
                doc.setTextWidgetValue(edit.page_index, edit.obj_num, text_slice, &err_buf) catch {
                    const msg = std.mem.sliceTo(&err_buf, 0);
                    self.showToast(if (msg.len > 0) msg else "Failed to update form field");
                    return;
                };
                self.markDirty();
                self.invalidateAndRerenderPage(edit.page_index);
            },
        }
    }

    fn onTextAnnotDelete(userdata: ?*anyopaque) callconv(.c) void {
        const self: *ViewerWindow = @ptrCast(@alignCast(userdata orelse return));
        const edit = self.pending_text_edit orelse return;
        self.pending_text_edit = null;
        const doc = self.doc orelse return;

        var err_buf: [256]u8 = @splat(0);
        doc.deleteAnnot(edit.page_index, edit.obj_num, &err_buf) catch {
            const msg = std.mem.sliceTo(&err_buf, 0);
            self.showToast(if (msg.len > 0) msg else "Failed to delete annotation");
            return;
        };
        self.markDirty();
        self.invalidateAndRerenderPage(edit.page_index);
    }

    fn onSaveAsDialogChosen(userdata: ?*anyopaque, path_ptr: [*c]const u8) callconv(.c) void {
        const self: *ViewerWindow = @ptrCast(@alignCast(userdata orelse return));
        const doc = self.doc orelse return;
        if (path_ptr == null) return;
        const dest = std.mem.span(path_ptr);
        if (dest.len == 0) return;

        if (self.file_monitor) |fm| {
            c.tpz_file_monitor_free(fm);
            self.file_monitor = null;
        }

        var err_buf: [256]u8 = @splat(0);
        doc.save(dest, false, &err_buf) catch {
            if (self.current_path) |p| {
                self.file_monitor = c.tpz_file_monitor_new(p.ptr, &onFileChangedOnDisk, self);
            }
            const msg = std.mem.sliceTo(&err_buf, 0);
            self.showToast(if (msg.len > 0) msg else "Failed to save PDF");
            return;
        };

        if (self.current_path) |old| self.allocator.free(old);
        if (self.allocator.allocSentinel(u8, dest.len, 0)) |dup| {
            @memcpy(dup, dest);
            self.current_path = dup;
            self.file_monitor = c.tpz_file_monitor_new(dup.ptr, &onFileChangedOnDisk, self);

            const basename = std.Io.Dir.path.basename(dup);
            var title_buf: [256]u8 = undefined;
            const title_z = std.mem.printSentinel(&title_buf, "{s}", .{basename}, 0) catch "Trapezist";
            c.adw_window_title_set_title(self.window_title, title_z.ptr);
            c.gtk_window_set_title(cast(*c.GtkWindow, self.window), title_z.ptr);
        } else |_| {
            self.current_path = null;
        }

        self.clearDirty();
        self.showToast("Saved PDF");
    }

    fn onUnsavedCloseChoice(userdata: ?*anyopaque, choice: c_int) callconv(.c) void {
        const self: *ViewerWindow = @ptrCast(@alignCast(userdata orelse return));
        if (choice == 1) {
            // Discard
            self.force_close = true;
            c.gtk_window_close(cast(*c.GtkWindow, self.window));
        } else if (choice == 2) {
            // Save, then close if save succeeded
            self.saveCurrentFile();
            if (!self.dirty) {
                self.force_close = true;
                c.gtk_window_close(cast(*c.GtkWindow, self.window));
            }
        }
    }

    fn onWindowCloseRequest(_: *c.GtkWindow, userdata: ?*anyopaque) callconv(.c) c.gboolean {
        const self: *ViewerWindow = @ptrCast(@alignCast(userdata orelse return 0));
        if (self.force_close) return 0;
        if (self.dirty or self.ink_points.items.len > 0) {
            c.tpz_prompt_unsaved_changes(cast(*c.GtkWidget, self.window), &onUnsavedCloseChoice, self);
            return 1;
        }
        return 0;
    }

    fn onSearchBtnClicked(_: *c.GtkButton, userdata: ?*anyopaque) callconv(.c) void {
        const self: *ViewerWindow = @ptrCast(@alignCast(userdata orelse return));
        const active = c.gtk_search_bar_get_search_mode(self.search_bar) != 0;
        if (active) {
            c.gtk_search_bar_set_search_mode(self.search_bar, 0);
            self.clearSearch(true);
            c.tpz_canvas_queue_draw(self.canvas);
            _ = c.gtk_widget_grab_focus(self.canvas);
        } else {
            self.executeAction(.open_search);
        }
    }

    fn onSearchChanged(entry: *c.GtkSearchEntry, userdata: ?*anyopaque) callconv(.c) void {
        const self: *ViewerWindow = @ptrCast(@alignCast(userdata orelse return));
        const txt_ptr = c.gtk_editable_get_text(cast(*c.GtkEditable, entry));
        self.performSearch(std.mem.span(txt_ptr));
    }

    fn onSearchNextClicked(_: *anyopaque, userdata: ?*anyopaque) callconv(.c) void {
        const self: *ViewerWindow = @ptrCast(@alignCast(userdata orelse return));
        self.stepSearchMatch(1);
    }

    fn onSearchPrevClicked(_: *anyopaque, userdata: ?*anyopaque) callconv(.c) void {
        const self: *ViewerWindow = @ptrCast(@alignCast(userdata orelse return));
        self.stepSearchMatch(-1);
    }

    fn onSearchStop(_: *c.GtkSearchEntry, userdata: ?*anyopaque) callconv(.c) void {
        const self: *ViewerWindow = @ptrCast(@alignCast(userdata orelse return));
        c.gtk_search_bar_set_search_mode(self.search_bar, 0);
        self.clearSearch(true);
        c.tpz_canvas_queue_draw(self.canvas);
        _ = c.gtk_widget_grab_focus(self.canvas);
    }

    fn onPageEntryActivate(entry: *c.GtkEntry, userdata: ?*anyopaque) callconv(.c) void {
        const self: *ViewerWindow = @ptrCast(@alignCast(userdata orelse return));
        if (self.updating_page_entry) return;
        const txt_ptr = c.gtk_editable_get_text(cast(*c.GtkEditable, entry));
        const txt = std.mem.span(txt_ptr);
        const page_1 = std.fmt.parseInt(usize, std.mem.trim(u8, txt, " \t"), 10) catch {
            _ = c.gtk_widget_grab_focus(self.canvas);
            return;
        };
        if (page_1 >= 1 and page_1 <= self.layout.pageCount()) {
            self.jumpToPage(page_1 - 1);
        }
        _ = c.gtk_widget_grab_focus(self.canvas);
    }

    fn onKeyPressed(
        _: *c.GtkEventControllerKey,
        keyval: c.guint,
        _: c.guint,
        state: c.GdkModifierType,
        userdata: ?*anyopaque,
    ) callconv(.c) c.gboolean {
        const self: *ViewerWindow = @ptrCast(@alignCast(userdata orelse return 0));

        // If a text entry, text view, or spin button is focused, let text input pass through
        const focused = c.gtk_window_get_focus(cast(*c.GtkWindow, self.window));
        if (focused != null and c.gtk_widget_is_ancestor(focused, cast(*c.GtkWidget, self.page_entry)) != 0) {
            if (keyval == keymap.Key.Escape) {
                _ = c.gtk_widget_grab_focus(self.canvas);
                return 1;
            }
            if ((state & keymap.Mod.CONTROL) == 0) return 0;
        }
        if (focused != null and c.gtk_widget_is_ancestor(focused, cast(*c.GtkWidget, self.search_entry)) != 0) {
            if (keyval == keymap.Key.Escape) {
                c.gtk_search_bar_set_search_mode(self.search_bar, 0);
                self.clearSearch(true);
                c.tpz_canvas_queue_draw(self.canvas);
                _ = c.gtk_widget_grab_focus(self.canvas);
                return 1;
            }
            if (keyval == keymap.Key.Return and (state & keymap.Mod.SHIFT) != 0) {
                self.stepSearchMatch(-1);
                return 1;
            }
            if ((state & keymap.Mod.CONTROL) == 0) return 0;
        }
        if (focused != null and (c.gtk_widget_is_ancestor(focused, cast(*c.GtkWidget, c.tpz_annot_bar_widget(self.annot_bar).?)) != 0 or focused != self.canvas)) {
            if ((state & keymap.Mod.CONTROL) == 0) return 0;
        }
        if (keyval == keymap.Key.Return and self.ink_points.items.len > 0) {
            self.commitInkSession();
            return 1;
        }
        if (keyval == keymap.Key.Escape and self.ink_points.items.len > 0) {
            self.commitInkSession();
            return 1;
        }
        if (keyval == keymap.Key.Escape and self.sel_rects.len > 0) {
            self.clearSelection();
            c.tpz_canvas_queue_draw(self.canvas);
            return 1;
        }
        if (keyval == keymap.Key.Escape and c.gtk_search_bar_get_search_mode(self.search_bar) != 0) {
            c.gtk_search_bar_set_search_mode(self.search_bar, 0);
            self.clearSearch(true);
            c.tpz_canvas_queue_draw(self.canvas);
            return 1;
        }
        if (keyval == keymap.Key.Escape and self.annot_tool != .select) {
            self.setAnnotTool(.select);
            return 1;
        }

        const action = keymap.mapKey(keyval, state);
        if (action == .none) return 0;
        self.executeAction(action);
        return 1;
    }

    fn onSidebarJump(userdata: ?*anyopaque, page_index: usize, y_pt: f32) void {
        const self: *ViewerWindow = @ptrCast(@alignCast(userdata orelse return));
        self.jumpToLocation(page_index, y_pt, true);
        _ = c.gtk_widget_grab_focus(self.canvas);
    }

    fn onSidebarAnnotContext(
        userdata: ?*anyopaque,
        page_index: usize,
        y_pt: f32,
        obj_num: i32,
        is_freetext: bool,
        list_widget: *c.GtkWidget,
        anchor_parent: *c.GtkWidget,
        x: f64,
        y: f64,
    ) void {
        const self: *ViewerWindow = @ptrCast(@alignCast(userdata orelse return));
        self.context_annot_page = page_index;
        self.context_annot_obj = obj_num;
        self.context_annot_is_freetext = is_freetext;
        self.pointer_x = self.layout.viewport_width * 0.5;
        self.pointer_y = 140.0;
        self.jumpToLocation(page_index, y_pt, false);
        c.tpz_show_annot_list_context_menu(
            list_widget,
            anchor_parent,
            x,
            y,
            if (is_freetext) 1 else 0,
        );
    }

    fn onFileChangedOnDisk(userdata: ?*anyopaque) callconv(.c) void {
        const self: *ViewerWindow = @ptrCast(@alignCast(userdata orelse return));
        if (self.dirty) {
            self.showToast("File changed on disk (unsaved edits preserved)");
            return;
        }
        self.reloadCurrentFile();
    }

    fn onPasswordSubmitted(userdata: ?*anyopaque, password_ptr: [*c]const u8) callconv(.c) void {
        const self: *ViewerWindow = @ptrCast(@alignCast(userdata orelse return));
        const path = self.pending_pw_path orelse return;
        self.pending_pw_path = null;
        defer self.allocator.free(path);

        const pw: [:0]const u8 = if (password_ptr != null) std.mem.span(password_ptr) else "";
        self.loadFileInternal(path, pw, false);
    }

    fn onPointerMotion(_: *c.GtkEventControllerMotion, x: f64, y: f64, userdata: ?*anyopaque) callconv(.c) void {
        const self: *ViewerWindow = @ptrCast(@alignCast(userdata orelse return));
        self.pointer_x = x;
        self.pointer_y = y;

        const over_link = (self.annot_tool == .select) and (self.linkAtViewport(x, y) != null);
        if (over_link != self.hovering_link) {
            self.hovering_link = over_link;
            self.updateCanvasCursor();
        }
    }

    fn onCanvasClick(gesture: *c.GtkGestureClick, n_press: c_int, x: f64, y: f64, userdata: ?*anyopaque) callconv(.c) void {
        const self: *ViewerWindow = @ptrCast(@alignCast(userdata orelse return));
        const button = c.gtk_gesture_single_get_current_button(cast(*c.GtkGestureSingle, gesture));
        if (button == 8) {
            self.executeAction(.history_back);
            return;
        }
        if (button == 9) {
            self.executeAction(.history_forward);
            return;
        }
        if (button == 3) {
            if (self.context_link_uri) |old| {
                self.allocator.free(old);
                self.context_link_uri = null;
            }
            var has_ext_link: c_int = 0;
            if (self.linkAtViewport(x, y)) |lnk| {
                switch (lnk.target) {
                    .external => |uri| {
                        if (self.allocator.allocSentinel(u8, uri.len, 0)) |dup| {
                            @memcpy(dup, uri);
                            self.context_link_uri = dup;
                            has_ext_link = 1;
                        } else |_| {}
                    },
                    .internal => {},
                }
            }

            self.context_annot_page = null;
            self.context_annot_obj = 0;
            self.context_annot_is_freetext = false;
            if (self.annotAtViewport(x, y, false)) |hit_a| {
                defer if (hit_a.annot.contents) |s| self.allocator.free(s);
                self.context_annot_page = hit_a.page_index;
                self.context_annot_obj = hit_a.annot.obj_num;
                self.context_annot_is_freetext = (hit_a.annot.annot_type == .free_text);
            }

            c.tpz_show_context_menu(
                self.canvas,
                x,
                y,
                if (self.sel_rects.len > 0) 1 else 0,
                has_ext_link,
                if (self.context_annot_page != null) 1 else 0,
                if (self.context_annot_is_freetext) 1 else 0,
            );
            return;
        }
        if (button != 1) return;

        _ = c.gtk_widget_grab_focus(self.canvas);

        // Text annotation placement tool
        if (self.annot_tool == .freetext) {
            const doc = self.doc orelse return;
            if (!doc.isPdf()) {
                self.showToast("Annotations are only supported on PDF files");
                return;
            }
            var sx: f64 = 0.0;
            var sy: f64 = 0.0;
            c.tpz_canvas_get_scroll(self.canvas, &sx, &sy);
            const hit = self.layout.hitTest(x + sx, y + sy) orelse return;
            self.pending_text_edit = .{
                .kind = .new_freetext,
                .page_index = hit.page_index,
                .obj_num = 0,
                .rect = .{ .x0 = hit.x_pt, .y0 = hit.y_pt, .x1 = hit.x_pt + 160.0, .y1 = hit.y_pt + 28.0 },
                .font_name = self.freetext_font_name,
                .font_size = self.freetext_font_size,
                .color = self.freetext_color,
            };
            c.tpz_show_text_annot_popover(
                self.canvas,
                x,
                y,
                "Add Text",
                "",
                0,
                &onTextAnnotApply,
                null,
                self,
            );
            return;
        }

        if (self.annot_tool != .select) return;

        // Interactive AcroForm widgets & double-click FreeText editing in Select mode
        if (self.annotAtViewport(x, y, true)) |hit_a| {
            defer if (hit_a.annot.contents) |s| self.allocator.free(s);
            if (hit_a.annot.annot_type == .widget and !hit_a.annot.is_readonly) {
                const doc = self.doc orelse return;
                switch (hit_a.annot.widget_type) {
                    .checkbox, .radiobutton => {
                        var err_buf: [256]u8 = @splat(0);
                        doc.toggleWidget(hit_a.page_index, hit_a.annot.obj_num, &err_buf) catch {
                            const msg = std.mem.sliceTo(&err_buf, 0);
                            self.showToast(if (msg.len > 0) msg else "Failed to toggle form field");
                            return;
                        };
                        self.markDirty();
                        self.invalidateAndRerenderPage(hit_a.page_index);
                        return;
                    },
                    .text => {
                        self.pending_text_edit = .{
                            .kind = .text_widget,
                            .page_index = hit_a.page_index,
                            .obj_num = hit_a.annot.obj_num,
                            .rect = .{ .x0 = hit_a.annot.x0, .y0 = hit_a.annot.y0, .x1 = hit_a.annot.x1, .y1 = hit_a.annot.y1 },
                            .font_name = self.freetext_font_name,
                            .font_size = 12.0,
                            .color = .{ 0.0, 0.0, 0.0 },
                        };
                        c.tpz_show_text_annot_popover(
                            self.canvas,
                            x,
                            y,
                            "Edit Form Field",
                            if (hit_a.annot.contents) |s| s.ptr else "",
                            0,
                            &onTextAnnotApply,
                            null,
                            self,
                        );
                        return;
                    },
                    else => {},
                }
            } else if (hit_a.annot.annot_type == .free_text and n_press == 2) {
                self.pending_text_edit = .{
                    .kind = .existing_freetext,
                    .page_index = hit_a.page_index,
                    .obj_num = hit_a.annot.obj_num,
                    .rect = .{ .x0 = hit_a.annot.x0, .y0 = hit_a.annot.y0, .x1 = hit_a.annot.x1, .y1 = hit_a.annot.y1 },
                    .font_name = hit_a.annot.font_name,
                    .font_size = hit_a.annot.font_size,
                    .color = hit_a.annot.color,
                };
                c.tpz_show_text_annot_popover(
                    self.canvas,
                    x,
                    y,
                    "Edit Text",
                    if (hit_a.annot.contents) |s| s.ptr else "",
                    1,
                    &onTextAnnotApply,
                    &onTextAnnotDelete,
                    self,
                );
                return;
            }
        }

        if (self.linkAtViewport(x, y)) |lnk| {
            switch (lnk.target) {
                .internal => |dest| self.jumpToLocation(dest.page, dest.y_pt, true),
                .external => |uri| c.tpz_launch_uri(cast(*c.GtkWindow, self.window), uri.ptr),
            }
        }
    }

    fn onCtrlScroll(
        ctrl: *c.GtkEventControllerScroll,
        _: f64,
        dy: f64,
        userdata: ?*anyopaque,
    ) callconv(.c) c.gboolean {
        const self: *ViewerWindow = @ptrCast(@alignCast(userdata orelse return 0));
        const mods = c.gtk_event_controller_get_current_event_state(cast(*c.GtkEventController, ctrl));
        if ((mods & keymap.Mod.CONTROL) == 0) return 0;

        // Smooth zoom factor for both discrete wheel ticks and smooth touchpad scroll
        const factor = std.math.pow(f64, 1.12, -dy);
        self.applyZoom(.manual, self.layout.zoom * factor, self.pointer_x, self.pointer_y);
        return 1;
    }

    fn onPinchBegin(_: *c.GtkGestureZoom, _: ?*c.GdkEventSequence, userdata: ?*anyopaque) callconv(.c) void {
        const self: *ViewerWindow = @ptrCast(@alignCast(userdata orelse return));
        self.pinch_start_zoom = self.layout.zoom;
    }

    fn onPinchScaleChanged(gesture: *c.GtkGestureZoom, scale: f64, userdata: ?*anyopaque) callconv(.c) void {
        const self: *ViewerWindow = @ptrCast(@alignCast(userdata orelse return));
        var cx: f64 = self.layout.viewport_width * 0.5;
        var cy: f64 = self.layout.viewport_height * 0.5;
        _ = c.gtk_gesture_get_bounding_box_center(cast(*c.GtkGesture, gesture), &cx, &cy);
        self.applyZoom(.manual, self.pinch_start_zoom * scale, cx, cy);
    }

    fn onDragBegin(_: *c.GtkGestureDrag, _: f64, _: f64, userdata: ?*anyopaque) callconv(.c) void {
        const self: *ViewerWindow = @ptrCast(@alignCast(userdata orelse return));
        c.tpz_canvas_get_scroll(self.canvas, &self.drag_start_scroll_x, &self.drag_start_scroll_y);
    }

    fn onSelectDragBegin(_: *c.GtkGestureDrag, start_x: f64, start_y: f64, userdata: ?*anyopaque) callconv(.c) void {
        const self: *ViewerWindow = @ptrCast(@alignCast(userdata orelse return));
        self.sel_dragging = false;
        self.move_annot_page = null;
        self.move_annot_active = false;
        self.sel_start_vx = start_x;
        self.sel_start_vy = start_y;

        if (self.layout.pageCount() == 0) return;
        if (self.annot_tool == .freetext) return;

        var sx: f64 = 0.0;
        var sy: f64 = 0.0;
        c.tpz_canvas_get_scroll(self.canvas, &sx, &sy);
        const hit = self.layout.hitTest(start_x + sx, start_y + sy) orelse {
            self.clearSelection();
            c.tpz_canvas_queue_draw(self.canvas);
            return;
        };

        // Ink freehand drawing tool (proximity-grouped multi-stroke sessions)
        if (self.annot_tool == .ink) {
            if (self.ink_session_page) |prev_page| {
                const far_away = (prev_page != hit.page_index) or
                    (hit.x_pt < self.ink_bbox_x0 - INK_GROUP_PROXIMITY_PT) or
                    (hit.x_pt > self.ink_bbox_x1 + INK_GROUP_PROXIMITY_PT) or
                    (hit.y_pt < self.ink_bbox_y0 - INK_GROUP_PROXIMITY_PT) or
                    (hit.y_pt > self.ink_bbox_y1 + INK_GROUP_PROXIMITY_PT);
                if (far_away) {
                    self.commitInkSession();
                }
            }

            if (self.ink_session_page == null) {
                self.ink_session_page = hit.page_index;
                self.ink_bbox_x0 = hit.x_pt;
                self.ink_bbox_y0 = hit.y_pt;
                self.ink_bbox_x1 = hit.x_pt;
                self.ink_bbox_y1 = hit.y_pt;
            } else {
                self.ink_bbox_x0 = @min(self.ink_bbox_x0, hit.x_pt);
                self.ink_bbox_y0 = @min(self.ink_bbox_y0, hit.y_pt);
                self.ink_bbox_x1 = @max(self.ink_bbox_x1, hit.x_pt);
                self.ink_bbox_y1 = @max(self.ink_bbox_y1, hit.y_pt);
            }
            self.ink_active_stroke_start = self.ink_points.items.len;
            self.ink_points.append(self.allocator, .{ .x = hit.x_pt, .y = hit.y_pt }) catch return;
            self.ink_dragging = true;
            c.tpz_canvas_queue_draw(self.canvas);
            return;
        }

        // In Select mode, check if user is starting a drag on an existing FreeText or Ink annotation
        if (self.annot_tool == .select) {
            if (self.annotAtViewport(start_x, start_y, false)) |hit_a| {
                defer if (hit_a.annot.contents) |s| self.allocator.free(s);
                if (hit_a.annot.annot_type == .free_text or hit_a.annot.annot_type == .ink) {
                    self.move_annot_page = hit_a.page_index;
                    self.move_annot_obj = hit_a.annot.obj_num;
                    self.move_annot_orig_rect = .{
                        .x0 = hit_a.annot.x0,
                        .y0 = hit_a.annot.y0,
                        .x1 = hit_a.annot.x1,
                        .y1 = hit_a.annot.y1,
                    };
                    self.move_annot_start_pt = .{ .x = hit.x_pt, .y = hit.y_pt };
                    self.move_annot_dx_pt = 0.0;
                    self.move_annot_dy_pt = 0.0;
                    return;
                }
            }
        }

        self.sel_page = hit.page_index;
        self.sel_ax_pt = hit.x_pt;
        self.sel_ay_pt = hit.y_pt;
        self.sel_bx_pt = hit.x_pt;
        self.sel_by_pt = hit.y_pt;
    }

    fn onSelectDragUpdate(_: *c.GtkGestureDrag, offset_x: f64, offset_y: f64, userdata: ?*anyopaque) callconv(.c) void {
        const self: *ViewerWindow = @ptrCast(@alignCast(userdata orelse return));
        const doc = self.doc orelse return;

        var sx: f64 = 0.0;
        var sy: f64 = 0.0;
        c.tpz_canvas_get_scroll(self.canvas, &sx, &sy);
        const doc_x = self.sel_start_vx + offset_x + sx;
        const doc_y = self.sel_start_vy + offset_y + sy;
        const inv_scale = 1.0 / (self.layout.zoom * Layout.PT_TO_CSS_PX);

        // Ink stroke drag
        if (self.annot_tool == .ink and self.ink_dragging) {
            const page = self.ink_session_page orelse return;
            const rect = self.layout.page_rects[page];
            const vx: f32 = @floatCast(std.math.clamp(doc_x - rect.x, 0.0, rect.width) * inv_scale);
            const vy: f32 = @floatCast(std.math.clamp(doc_y - rect.y, 0.0, rect.height) * inv_scale);
            const pt = self.layout.viewPtToPagePt(page, vx, vy);
            if (self.ink_points.items.len > self.ink_active_stroke_start) {
                const last = self.ink_points.items[self.ink_points.items.len - 1];
                const dx = pt.x - last.x;
                const dy = pt.y - last.y;
                if (dx * dx + dy * dy < 1.44) return;
            }
            self.ink_points.append(self.allocator, pt) catch return;
            self.ink_bbox_x0 = @min(self.ink_bbox_x0, pt.x);
            self.ink_bbox_y0 = @min(self.ink_bbox_y0, pt.y);
            self.ink_bbox_x1 = @max(self.ink_bbox_x1, pt.x);
            self.ink_bbox_y1 = @max(self.ink_bbox_y1, pt.y);
            c.tpz_canvas_queue_draw(self.canvas);
            return;
        }

        // Move existing FreeText / Ink annotation in Select mode
        if (self.move_annot_page) |page| {
            if (!self.move_annot_active and @abs(offset_x) < 4.0 and @abs(offset_y) < 4.0) return;
            self.move_annot_active = true;
            const rect = self.layout.page_rects[page];
            const vx: f32 = @floatCast(std.math.clamp(doc_x - rect.x, 0.0, rect.width) * inv_scale);
            const vy: f32 = @floatCast(std.math.clamp(doc_y - rect.y, 0.0, rect.height) * inv_scale);
            const pt = self.layout.viewPtToPagePt(page, vx, vy);
            self.move_annot_dx_pt = pt.x - self.move_annot_start_pt.x;
            self.move_annot_dy_pt = pt.y - self.move_annot_start_pt.y;
            c.tpz_canvas_queue_draw(self.canvas);
            return;
        }

        const page = self.sel_page orelse return;
        if (!self.sel_dragging and @abs(offset_x) < 4.0 and @abs(offset_y) < 4.0) return;
        self.sel_dragging = true;

        const rect = self.layout.page_rects[page];
        const vx: f32 = @floatCast(std.math.clamp(doc_x - rect.x, 0.0, rect.width) * inv_scale);
        const vy: f32 = @floatCast(std.math.clamp(doc_y - rect.y, 0.0, rect.height) * inv_scale);
        const pt = self.layout.viewPtToPagePt(page, vx, vy);

        self.sel_bx_pt = pt.x;
        self.sel_by_pt = pt.y;

        const rects = doc.highlightSelection(
            self.allocator,
            page,
            self.sel_ax_pt,
            self.sel_ay_pt,
            self.sel_bx_pt,
            self.sel_by_pt,
        ) catch return;

        if (self.sel_rects.len > 0) self.allocator.free(self.sel_rects);
        self.sel_rects = rects;
        c.tpz_canvas_queue_draw(self.canvas);
    }

    fn onSelectDragEnd(_: *c.GtkGestureDrag, _: f64, _: f64, userdata: ?*anyopaque) callconv(.c) void {
        const self: *ViewerWindow = @ptrCast(@alignCast(userdata orelse return));

        // Finalize single ink stroke within the current proximity-grouped session
        if (self.annot_tool == .ink and self.ink_dragging) {
            self.ink_dragging = false;
            const stroke_len = self.ink_points.items.len - self.ink_active_stroke_start;
            if (stroke_len > 0) {
                self.ink_strokes.append(self.allocator, @intCast(stroke_len)) catch {};
            }
            self.updateUndoRedoState();
            c.tpz_canvas_queue_draw(self.canvas);
            return;
        }

        // Commit moved annotation
        if (self.move_annot_page) |page| {
            const was_active = self.move_annot_active;
            const obj_num = self.move_annot_obj;
            const dx = self.move_annot_dx_pt;
            const dy = self.move_annot_dy_pt;
            self.move_annot_page = null;
            self.move_annot_active = false;
            if (was_active and (@abs(dx) >= 2.0 or @abs(dy) >= 2.0)) {
                if (self.doc) |doc| {
                    var err_buf: [256]u8 = @splat(0);
                    doc.moveAnnot(page, obj_num, dx, dy, &err_buf) catch {
                        const msg = std.mem.sliceTo(&err_buf, 0);
                        self.showToast(if (msg.len > 0) msg else "Failed to move annotation");
                        c.tpz_canvas_queue_draw(self.canvas);
                        return;
                    };
                    self.markDirty();
                    self.invalidateAndRerenderPage(page);
                    return;
                }
            }
            c.tpz_canvas_queue_draw(self.canvas);
            return;
        }

        // In Highlight tool mode, immediately commit the selected text as a PDF Highlight annotation
        if (self.annot_tool == .highlight and self.sel_dragging and self.sel_rects.len > 0) {
            self.sel_dragging = false;
            self.highlightCurrentSelection();
            return;
        }

        if (!self.sel_dragging and self.sel_rects.len > 0) {
            self.clearSelection();
            c.tpz_canvas_queue_draw(self.canvas);
        }
        self.sel_dragging = false;
    }

    fn onDragUpdate(_: *c.GtkGestureDrag, offset_x: f64, offset_y: f64, userdata: ?*anyopaque) callconv(.c) void {
        const self: *ViewerWindow = @ptrCast(@alignCast(userdata orelse return));
        c.tpz_canvas_set_scroll(
            self.canvas,
            self.drag_start_scroll_x - offset_x,
            self.drag_start_scroll_y - offset_y,
        );
    }

    fn onFileDrop(
        _: *c.GtkDropTarget,
        value: *const c.GValue,
        _: f64,
        _: f64,
        userdata: ?*anyopaque,
    ) callconv(.c) c.gboolean {
        const self: *ViewerWindow = @ptrCast(@alignCast(userdata orelse return 0));
        const obj = c.g_value_get_object(value) orelse return 0;
        const gfile: *c.GFile = cast(*c.GFile, obj);
        const path_ptr = c.g_file_get_path(gfile) orelse return 0;
        defer c.g_free(path_ptr);
        self.openFile(std.mem.span(path_ptr));
        return 1;
    }

    fn onFileDialogFinished(
        source: ?*c.GObject,
        result: ?*c.GAsyncResult,
        userdata: ?*anyopaque,
    ) callconv(.c) void {
        const self: *ViewerWindow = @ptrCast(@alignCast(userdata orelse return));
        const dialog: *c.GtkFileDialog = cast(*c.GtkFileDialog, source orelse return);
        var gerr: ?*c.GError = null;
        const gfile = c.gtk_file_dialog_open_finish(dialog, result, &gerr);
        if (gerr) |e| {
            c.g_error_free(e);
            return;
        }
        if (gfile) |f| {
            defer c.g_object_unref(f);
            if (c.g_file_get_path(f)) |path_ptr| {
                defer c.g_free(path_ptr);
                self.openFile(std.mem.span(path_ptr));
            }
        }
    }

    fn onWindowDestroy(_: *c.GtkWidget, userdata: ?*anyopaque) callconv(.c) void {
        const self: *ViewerWindow = @ptrCast(@alignCast(userdata orelse return));
        if (self.pending_pw_path) |p| {
            self.allocator.free(p);
            self.pending_pw_path = null;
        }
        self.closeDocument(false);
        c.tpz_annot_bar_free(self.annot_bar);
        self.ink_strokes.deinit(self.allocator);
        self.ink_points.deinit(self.allocator);
        self.ink_screen_scratch.deinit(self.allocator);
        self.sidebar.deinit();
        self.history.deinit();
        self.completed_scratch.deinit(self.allocator);
        self.cache.deinit();
        self.layout.deinit();
        self.allocator.destroy(self);
    }
};
