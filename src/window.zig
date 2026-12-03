const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const c = @import("c");

const Document = @import("document.zig").Document;
const PageLink = @import("document.zig").PageLink;
const SearchMatch = @import("document.zig").SearchMatch;
const SelectionRect = @import("document.zig").SelectionRect;
const Layout = @import("layout.zig");
const DocumentLayout = Layout.DocumentLayout;
const ZoomMode = Layout.ZoomMode;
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

fn textureRelease(tex: *anyopaque) void {
    c.zpdf_texture_unref(tex);
}

const TextureCache = PageCache(*anyopaque, textureRelease);

fn cast(comptime T: type, ptr: anytype) T {
    return @ptrCast(@alignCast(ptr));
}

fn bufPrintZ(buf: []u8, comptime fmt: []const u8, args: anytype) ![:0]u8 {
    const s = try std.fmt.bufPrint(buf[0 .. buf.len - 1], fmt, args);
    buf[s.len] = 0;
    return buf[0..s.len :0];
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
    completed_scratch: std.ArrayList(CompletedRender) = .empty,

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
        c.adw_overlay_split_view_set_collapsed(split_view, 1);

        // Sidebar (Outline TOC + lazy GPU Thumbnails)
        const sidebar = try Sidebar.create(allocator, &onSidebarJump, self);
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
        const menu_btn: *c.GtkWidget = cast(*c.GtkWidget, c.zpdf_primary_menu_button_new(win, &onMenuAction, self).?);
        c.adw_header_bar_pack_end(header_bar, menu_btn);

        const search_btn: *c.GtkWidget = c.gtk_button_new_from_icon_name("system-search-symbolic");
        c.gtk_widget_set_tooltip_text(search_btn, "Search Document (/ or Ctrl+F)");
        c.adw_header_bar_pack_end(header_bar, search_btn);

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
        const cb: c.ZpdfCanvasCallbacks = .{
            .on_snapshot = onCanvasSnapshot,
            .on_resize = onCanvasResize,
            .on_scroll = onCanvasScroll,
            .on_scale_changed = onCanvasScaleChanged,
        };
        const canvas_ptr = c.zpdf_canvas_new(&cb, self) orelse return error.OutOfMemory;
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
        connect(search_btn, "clicked", &onSearchBtnClicked, self);
        connect(search_entry, "search-changed", &onSearchChanged, self);
        connect(search_entry, "activate", &onSearchNextClicked, self);
        connect(search_entry, "stop-search", &onSearchStop, self);
        connect(search_prev_btn, "clicked", &onSearchPrevClicked, self);
        connect(search_next_btn, "clicked", &onSearchNextClicked, self);
        connect(page_entry, "activate", &onPageEntryActivate, self);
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
            c.zpdf_canvas_get_scroll(self.canvas, &prev_sx, &prev_sy);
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
                    c.zpdf_prompt_password(cast(*c.GtkWidget, self.window), body, &onPasswordSubmitted, self);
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
        self.file_monitor = c.zpdf_file_monitor_new(path_z.ptr, &onFileChangedOnDisk, self);

        self.layout.setPages(new_doc.page_sizes) catch {
            self.closeDocument(true);
            self.showToast("Out of memory loading document layout");
            return;
        };

        var vw: c_int = 800;
        var vh: c_int = 600;
        c.zpdf_canvas_get_viewport(self.canvas, &vw, &vh);
        if (vw > 1 and vh > 1) {
            self.layout.setViewport(@floatFromInt(vw), @floatFromInt(vh));
        }
        self.surface_scale = c.zpdf_canvas_get_surface_scale(self.canvas);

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
        const basename = std.fs.path.basename(path_z);
        var title_buf: [256]u8 = undefined;
        const title_z = bufPrintZ(&title_buf, "{s}", .{basename}) catch "Trapezist";
        c.adw_window_title_set_title(self.window_title, title_z.ptr);
        c.gtk_window_set_title(cast(*c.GtkWindow, self.window), title_z.ptr);

        var total_buf: [32]u8 = undefined;
        const total_z = bufPrintZ(&total_buf, "/ {d}", .{new_doc.pageCount()}) catch "/ ?";
        c.gtk_label_set_text(self.page_total_label, total_z.ptr);

        c.gtk_stack_set_visible_child_name(self.stack, "viewer");
        c.zpdf_canvas_set_virtual_size(self.canvas, self.layout.total_width, self.layout.total_height);
        if (preserve_view) {
            c.zpdf_canvas_set_scroll(self.canvas, prev_sx, prev_sy);
            self.showToast("Reloaded document");
        } else {
            c.zpdf_canvas_set_scroll(self.canvas, 0.0, 0.0);
        }

        self.last_reported_page = std.math.maxInt(usize);
        self.sidebar.loadDocument(new_doc, self.renderer.?, self.surface_scale);
        self.updatePageIndicator(if (preserve_view) prev_sy else 0.0);
        self.updateZoomLabel();
        self.scheduleVisibleRenders();
        c.zpdf_canvas_queue_draw(self.canvas);
        if (!preserve_view) {
            _ = c.gtk_widget_grab_focus(self.canvas);
        }
    }

    fn closeDocument(self: *ViewerWindow, update_ui: bool) void {
        if (self.file_monitor) |fm| {
            c.zpdf_file_monitor_free(fm);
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
        self.clearSelection();
        self.clearSearch(update_ui);
        self.sidebar.clear(update_ui);
        self.history.clear();
        if (self.hovering_link) {
            self.hovering_link = false;
            if (update_ui) {
                c.zpdf_canvas_set_pointer_cursor(self.canvas, 0);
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
        const msg_z = bufPrintZ(&buf, "{s}", .{msg}) catch "Error";
        const toast = c.adw_toast_new(msg_z.ptr);
        c.adw_toast_overlay_add_toast(self.toast_overlay, toast);
    }

    fn updateZoomLabel(self: *ViewerWindow) void {
        var buf: [32]u8 = undefined;
        const pct: u32 = @intFromFloat(@round(self.layout.zoom * 100.0));
        const label_z = switch (self.layout.zoom_mode) {
            .fit_width => bufPrintZ(&buf, "Fit W ({d}%)", .{pct}) catch "Fit W",
            .fit_page => bufPrintZ(&buf, "Fit P ({d}%)", .{pct}) catch "Fit P",
            .manual => bufPrintZ(&buf, "{d}%", .{pct}) catch "100%",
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
        const txt = bufPrintZ(&buf, "{d}", .{cur + 1}) catch return;
        self.updating_page_entry = true;
        c.gtk_editable_set_text(cast(*c.GtkEditable, self.page_entry), txt.ptr);
        self.updating_page_entry = false;
    }

    fn applyZoom(self: *ViewerWindow, new_mode: ZoomMode, manual_zoom: f64, anchor_x: f64, anchor_y: f64) void {
        if (self.doc == null) return;

        var sx: f64 = 0.0;
        var sy: f64 = 0.0;
        c.zpdf_canvas_get_scroll(self.canvas, &sx, &sy);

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

        c.zpdf_canvas_set_virtual_size(self.canvas, self.layout.total_width, self.layout.total_height);
        c.zpdf_canvas_set_scroll(self.canvas, new_pos.x, new_pos.y);

        if (self.renderer) |r| {
            _ = r.bumpGeneration();
        }
        self.updateZoomLabel();
        self.scheduleVisibleRenders();
        self.sidebar.scheduleVisibleThumbnails();
        c.zpdf_canvas_queue_draw(self.canvas);
    }

    fn scheduleVisibleRenders(self: *ViewerWindow) void {
        const r = self.renderer orelse return;
        if (self.layout.pageCount() == 0) return;

        var sx: f64 = 0.0;
        var sy: f64 = 0.0;
        c.zpdf_canvas_get_scroll(self.canvas, &sx, &sy);

        const eff_scale = self.layout.effectiveRenderScale(self.surface_scale);
        const s_key = self.layout.scaleKey(self.surface_scale);
        const range = self.layout.visibleRange(sy, self.layout.viewport_height, PREFETCH_PAGES);
        const center_page = self.layout.currentPage(sy, self.layout.viewport_height);

        var p = range.start;
        while (p < range.end) : (p += 1) {
            if (self.cache.getExact(p, s_key) != null) continue;
            const dist: u32 = @intCast(if (p >= center_page) p - center_page else center_page - p);
            r.enqueue(p, eff_scale, s_key, dist, self.layout.rotation_deg, self.dark_mode);
        }
    }

    fn jumpToLocation(self: *ViewerWindow, page_index: usize, y_pt: f32, record_history: bool) void {
        if (self.layout.pageCount() == 0) return;
        var sx: f64 = 0.0;
        var sy: f64 = 0.0;
        c.zpdf_canvas_get_scroll(self.canvas, &sx, &sy);
        if (record_history) {
            self.history.push(.{ .scroll_x = sx, .scroll_y = sy });
        }
        const y = if (y_pt > 0.0)
            self.layout.pagePointScrollY(page_index, y_pt)
        else
            self.layout.pageTopScrollY(page_index);
        c.zpdf_canvas_set_scroll(self.canvas, sx, y);
        self.scheduleVisibleRenders();
    }

    fn jumpToPage(self: *ViewerWindow, page_index: usize) void {
        self.jumpToLocation(page_index, 0.0, true);
    }

    fn rotatePages(self: *ViewerWindow, delta_deg: i32) void {
        if (self.layout.pageCount() == 0) return;
        var sx: f64 = 0.0;
        var sy: f64 = 0.0;
        c.zpdf_canvas_get_scroll(self.canvas, &sx, &sy);
        const cur_page = self.layout.currentPage(sy, self.layout.viewport_height);

        self.clearSelection();
        self.layout.rotateBy(delta_deg);
        self.cache.clear();
        if (self.renderer) |r| _ = r.bumpGeneration();
        c.zpdf_canvas_set_virtual_size(self.canvas, self.layout.total_width, self.layout.total_height);
        c.zpdf_canvas_set_scroll(self.canvas, 0.0, self.layout.pageTopScrollY(cur_page));
        self.updateZoomLabel();
        self.scheduleVisibleRenders();
        self.sidebar.scheduleVisibleThumbnails();
        c.zpdf_canvas_queue_draw(self.canvas);
    }

    fn linkAtViewport(self: *ViewerWindow, vx: f64, vy: f64) ?PageLink {
        const doc = self.doc orelse return null;
        if (self.layout.pageCount() == 0) return null;

        var sx: f64 = 0.0;
        var sy: f64 = 0.0;
        c.zpdf_canvas_get_scroll(self.canvas, &sx, &sy);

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

        c.zpdf_clipboard_set_text(self.canvas, text.ptr);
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
        const txt = bufPrintZ(&buf, "{d} / {d}", .{ idx, self.search_matches.len }) catch "";
        c.gtk_label_set_text(self.search_label, txt.ptr);
    }

    fn performSearch(self: *ViewerWindow, query_z: [:0]const u8) void {
        self.clearSearch(true);
        const doc = self.doc orelse return;
        if (query_z.len == 0) {
            c.zpdf_canvas_queue_draw(self.canvas);
            return;
        }

        const matches = doc.searchAll(self.allocator, query_z) catch return;
        self.search_matches = matches;
        if (matches.len > 0) {
            // Jump to the first match on or after the current page
            var sx: f64 = 0.0;
            var sy: f64 = 0.0;
            c.zpdf_canvas_get_scroll(self.canvas, &sx, &sy);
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
            c.zpdf_canvas_queue_draw(self.canvas);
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
        c.zpdf_canvas_get_scroll(self.canvas, &sx, &sy);
        self.history.push(.{ .scroll_x = sx, .scroll_y = sy });
        c.zpdf_canvas_set_scroll(self.canvas, sx, scroll_y);
        self.updateSearchLabel();
        self.scheduleVisibleRenders();
        c.zpdf_canvas_queue_draw(self.canvas);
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
            .scroll_down => c.zpdf_canvas_scroll_by(self.canvas, 0.0, SCROLL_STEP_PX),
            .scroll_up => c.zpdf_canvas_scroll_by(self.canvas, 0.0, -SCROLL_STEP_PX),
            .scroll_left => c.zpdf_canvas_scroll_by(self.canvas, -SCROLL_STEP_PX, 0.0),
            .scroll_right => c.zpdf_canvas_scroll_by(self.canvas, SCROLL_STEP_PX, 0.0),
            .half_page_down => c.zpdf_canvas_scroll_by(self.canvas, 0.0, vh * 0.5),
            .half_page_up => c.zpdf_canvas_scroll_by(self.canvas, 0.0, -vh * 0.5),
            .page_down => c.zpdf_canvas_scroll_by(self.canvas, 0.0, vh * 0.92),
            .page_up => c.zpdf_canvas_scroll_by(self.canvas, 0.0, -vh * 0.92),
            .next_page => {
                if (self.search_matches.len > 0) {
                    self.stepSearchMatch(1);
                    return;
                }
                var sx: f64 = 0;
                var sy: f64 = 0;
                c.zpdf_canvas_get_scroll(self.canvas, &sx, &sy);
                const cur = self.layout.currentPage(sy, vh);
                if (cur + 1 < self.layout.pageCount()) self.jumpToPage(cur + 1);
            },
            .prev_page => {
                var sx: f64 = 0;
                var sy: f64 = 0;
                c.zpdf_canvas_get_scroll(self.canvas, &sx, &sy);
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
            .print_document => self.printDocument(),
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
                c.zpdf_canvas_queue_draw(self.canvas);
            },
            .toggle_dual_page => {
                if (self.layout.pageCount() == 0) return;
                var sx: f64 = 0.0;
                var sy: f64 = 0.0;
                c.zpdf_canvas_get_scroll(self.canvas, &sx, &sy);
                const cur_page = self.layout.currentPage(sy, self.layout.viewport_height);

                const next: Layout.LayoutMode = if (self.layout.layout_mode == .single) .dual else .single;
                self.layout.setLayoutMode(next);
                if (self.renderer) |r| _ = r.bumpGeneration();
                c.zpdf_canvas_set_virtual_size(self.canvas, self.layout.total_width, self.layout.total_height);
                c.zpdf_canvas_set_scroll(self.canvas, 0.0, self.layout.pageTopScrollY(cur_page));
                self.updateZoomLabel();
                self.scheduleVisibleRenders();
                self.sidebar.scheduleVisibleThumbnails();
                c.zpdf_canvas_queue_draw(self.canvas);
                self.showToast(if (next == .dual) "Dual-page view" else "Single-page view");
            },
            .rotate_cw => self.rotatePages(90),
            .rotate_ccw => self.rotatePages(-90),
            .history_back => {
                var sx: f64 = 0.0;
                var sy: f64 = 0.0;
                c.zpdf_canvas_get_scroll(self.canvas, &sx, &sy);
                if (self.history.goBack(.{ .scroll_x = sx, .scroll_y = sy })) |dest| {
                    c.zpdf_canvas_set_scroll(self.canvas, dest.scroll_x, dest.scroll_y);
                    self.scheduleVisibleRenders();
                }
            },
            .history_forward => {
                var sx: f64 = 0.0;
                var sy: f64 = 0.0;
                c.zpdf_canvas_get_scroll(self.canvas, &sx, &sy);
                if (self.history.goForward(.{ .scroll_x = sx, .scroll_y = sy })) |dest| {
                    c.zpdf_canvas_set_scroll(self.canvas, dest.scroll_x, dest.scroll_y);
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
        c.zpdf_print_document(
            cast(*c.GtkWindow, self.window),
            @intCast(n),
            &onPrintRenderPage,
            &c.zpdf_samples_free,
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
        c.zpdf_snapshot_draw_rect(snapshot, 0, 0, w, h, 0.16, 0.16, 0.18, 1.0);

        if (self.layout.pageCount() == 0) return;

        var sx: f64 = 0.0;
        var sy: f64 = 0.0;
        c.zpdf_canvas_get_scroll(self.canvas, &sx, &sy);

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
            c.zpdf_snapshot_draw_page_shadow(snapshot, rx, ry, rw, rh);
            if (self.dark_mode) {
                c.zpdf_snapshot_draw_rect(snapshot, rx, ry, rw, rh, 0.118, 0.118, 0.133, 1.0);
            } else {
                c.zpdf_snapshot_draw_rect(snapshot, rx, ry, rw, rh, 1.0, 1.0, 1.0, 1.0);
            }

            if (self.cache.getExact(p, s_key)) |tex| {
                c.zpdf_snapshot_draw_texture(snapshot, tex, rx, ry, rw, rh, 0);
            } else if (self.cache.getBestFallback(p, s_key)) |fb| {
                c.zpdf_snapshot_draw_texture(snapshot, fb.handle, rx, ry, rw, rh, 1);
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
                        c.zpdf_snapshot_draw_rect(snapshot, hx, hy, hw, hh, 1.0, 0.48, 0.0, 0.55);
                    } else {
                        c.zpdf_snapshot_draw_rect(snapshot, hx, hy, hw, hh, 1.0, 0.85, 0.0, 0.35);
                    }
                }
            }

            // Draw text selection highlights on this page
            if (self.sel_page != null and self.sel_page.? == p and self.sel_rects.len > 0) {
                const px_per_pt = self.layout.zoom * Layout.PT_TO_CSS_PX;
                for (self.sel_rects) |r| {
                    const hx: f32 = rx + @as(f32, @floatCast(@as(f64, r.x0) * px_per_pt));
                    const hy: f32 = ry + @as(f32, @floatCast(@as(f64, r.y0) * px_per_pt));
                    const hw: f32 = @floatCast(@as(f64, @max(1.0, r.x1 - r.x0)) * px_per_pt);
                    const hh: f32 = @floatCast(@as(f64, @max(1.0, r.y1 - r.y0)) * px_per_pt);
                    c.zpdf_snapshot_draw_rect(snapshot, hx, hy, hw, hh, 0.21, 0.52, 0.89, 0.35);
                }
            }
        }
    }

    fn onCanvasResize(userdata: ?*anyopaque, width: c_int, height: c_int) callconv(.c) void {
        const self: *ViewerWindow = @ptrCast(@alignCast(userdata orelse return));
        if (width < 1 or height < 1) return;

        const old_zoom = self.layout.zoom;
        self.layout.setViewport(@floatFromInt(width), @floatFromInt(height));
        c.zpdf_canvas_set_virtual_size(self.canvas, self.layout.total_width, self.layout.total_height);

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
            const tex = c.zpdf_texture_from_rgba(
                item.pixmap.samples,
                item.pixmap.len,
                item.pixmap.width,
                item.pixmap.height,
                item.pixmap.stride,
                &c.zpdf_samples_free,
            );
            if (tex) |t| {
                if (!self.sidebar.acceptRender(item.page_index, item.scale_key, t, item.pixmap.len)) {
                    self.cache.put(item.page_index, item.scale_key, t, item.pixmap.len) catch {
                        c.zpdf_texture_unref(t);
                    };
                }
            } else {
                item.pixmap.deinit();
            }
        }
        c.zpdf_canvas_queue_draw(self.canvas);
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
        } else if (std.mem.eql(u8, name, "print")) {
            self.executeAction(.print_document);
        } else if (std.mem.eql(u8, name, "search")) {
            self.executeAction(.open_search);
        } else if (std.mem.eql(u8, name, "copy")) {
            self.executeAction(.copy_selection);
        } else if (std.mem.eql(u8, name, "clear-selection")) {
            self.clearSelection();
            c.zpdf_canvas_queue_draw(self.canvas);
        } else if (std.mem.eql(u8, name, "open-context-link")) {
            if (self.context_link_uri) |uri| {
                c.zpdf_launch_uri(cast(*c.GtkWindow, self.window), uri.ptr);
            }
        } else if (std.mem.eql(u8, name, "copy-context-link")) {
            if (self.context_link_uri) |uri| {
                c.zpdf_clipboard_set_text(self.canvas, uri.ptr);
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
            c.zpdf_show_about_dialog(cast(*c.GtkWidget, self.window));
        }
    }

    fn onDarkModeClicked(_: *c.GtkButton, userdata: ?*anyopaque) callconv(.c) void {
        const self: *ViewerWindow = @ptrCast(@alignCast(userdata orelse return));
        self.executeAction(.toggle_dark_mode);
    }

    fn onSearchBtnClicked(_: *c.GtkButton, userdata: ?*anyopaque) callconv(.c) void {
        const self: *ViewerWindow = @ptrCast(@alignCast(userdata orelse return));
        const active = c.gtk_search_bar_get_search_mode(self.search_bar) != 0;
        if (active) {
            c.gtk_search_bar_set_search_mode(self.search_bar, 0);
            self.clearSearch(true);
            c.zpdf_canvas_queue_draw(self.canvas);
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
        c.zpdf_canvas_queue_draw(self.canvas);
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

        // If page_entry or search_entry is focused, handle Escape/Enter specially and let text input pass through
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
                c.zpdf_canvas_queue_draw(self.canvas);
                _ = c.gtk_widget_grab_focus(self.canvas);
                return 1;
            }
            if (keyval == keymap.Key.Return and (state & keymap.Mod.SHIFT) != 0) {
                self.stepSearchMatch(-1);
                return 1;
            }
            if ((state & keymap.Mod.CONTROL) == 0) return 0;
        }
        if (keyval == keymap.Key.Escape and self.sel_rects.len > 0) {
            self.clearSelection();
            c.zpdf_canvas_queue_draw(self.canvas);
            return 1;
        }
        if (keyval == keymap.Key.Escape and c.gtk_search_bar_get_search_mode(self.search_bar) != 0) {
            c.gtk_search_bar_set_search_mode(self.search_bar, 0);
            self.clearSearch(true);
            c.zpdf_canvas_queue_draw(self.canvas);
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

    fn onFileChangedOnDisk(userdata: ?*anyopaque) callconv(.c) void {
        const self: *ViewerWindow = @ptrCast(@alignCast(userdata orelse return));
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

        const over_link = self.linkAtViewport(x, y) != null;
        if (over_link != self.hovering_link) {
            self.hovering_link = over_link;
            c.zpdf_canvas_set_pointer_cursor(self.canvas, if (over_link) 1 else 0);
        }
    }

    fn onCanvasClick(gesture: *c.GtkGestureClick, _: c_int, x: f64, y: f64, userdata: ?*anyopaque) callconv(.c) void {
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
            c.zpdf_show_context_menu(
                self.canvas,
                x,
                y,
                if (self.sel_rects.len > 0) 1 else 0,
                has_ext_link,
            );
            return;
        }
        if (button != 1) return;

        _ = c.gtk_widget_grab_focus(self.canvas);
        if (self.linkAtViewport(x, y)) |lnk| {
            switch (lnk.target) {
                .internal => |dest| self.jumpToLocation(dest.page, dest.y_pt, true),
                .external => |uri| c.zpdf_launch_uri(cast(*c.GtkWindow, self.window), uri.ptr),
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
        c.zpdf_canvas_get_scroll(self.canvas, &self.drag_start_scroll_x, &self.drag_start_scroll_y);
    }

    fn onSelectDragBegin(_: *c.GtkGestureDrag, start_x: f64, start_y: f64, userdata: ?*anyopaque) callconv(.c) void {
        const self: *ViewerWindow = @ptrCast(@alignCast(userdata orelse return));
        self.sel_dragging = false;
        self.sel_start_vx = start_x;
        self.sel_start_vy = start_y;

        if (self.layout.pageCount() == 0) return;
        var sx: f64 = 0.0;
        var sy: f64 = 0.0;
        c.zpdf_canvas_get_scroll(self.canvas, &sx, &sy);

        if (self.layout.hitTest(start_x + sx, start_y + sy)) |hit| {
            self.sel_page = hit.page_index;
            self.sel_ax_pt = hit.x_pt;
            self.sel_ay_pt = hit.y_pt;
            self.sel_bx_pt = hit.x_pt;
            self.sel_by_pt = hit.y_pt;
        } else {
            self.clearSelection();
            c.zpdf_canvas_queue_draw(self.canvas);
        }
    }

    fn onSelectDragUpdate(_: *c.GtkGestureDrag, offset_x: f64, offset_y: f64, userdata: ?*anyopaque) callconv(.c) void {
        const self: *ViewerWindow = @ptrCast(@alignCast(userdata orelse return));
        const doc = self.doc orelse return;
        const page = self.sel_page orelse return;

        if (!self.sel_dragging and @abs(offset_x) < 4.0 and @abs(offset_y) < 4.0) return;
        self.sel_dragging = true;

        var sx: f64 = 0.0;
        var sy: f64 = 0.0;
        c.zpdf_canvas_get_scroll(self.canvas, &sx, &sy);

        const doc_x = self.sel_start_vx + offset_x + sx;
        const doc_y = self.sel_start_vy + offset_y + sy;
        const rect = self.layout.page_rects[page];
        const inv_scale = 1.0 / (self.layout.zoom * Layout.PT_TO_CSS_PX);
        const clamped_x = std.math.clamp(doc_x - rect.x, 0.0, rect.width);
        const clamped_y = std.math.clamp(doc_y - rect.y, 0.0, rect.height);

        self.sel_bx_pt = @floatCast(clamped_x * inv_scale);
        self.sel_by_pt = @floatCast(clamped_y * inv_scale);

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
        c.zpdf_canvas_queue_draw(self.canvas);
    }

    fn onSelectDragEnd(_: *c.GtkGestureDrag, _: f64, _: f64, userdata: ?*anyopaque) callconv(.c) void {
        const self: *ViewerWindow = @ptrCast(@alignCast(userdata orelse return));
        if (!self.sel_dragging and self.sel_rects.len > 0) {
            self.clearSelection();
            c.zpdf_canvas_queue_draw(self.canvas);
        }
        self.sel_dragging = false;
    }

    fn onDragUpdate(_: *c.GtkGestureDrag, offset_x: f64, offset_y: f64, userdata: ?*anyopaque) callconv(.c) void {
        const self: *ViewerWindow = @ptrCast(@alignCast(userdata orelse return));
        c.zpdf_canvas_set_scroll(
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
        self.sidebar.deinit();
        self.history.deinit();
        self.completed_scratch.deinit(self.allocator);
        self.cache.deinit();
        self.layout.deinit();
        self.allocator.destroy(self);
    }
};
