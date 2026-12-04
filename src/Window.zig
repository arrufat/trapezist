const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const c = @import("c");

const Document = @import("Document.zig");
const PageLink = Document.PageLink;
const SearchMatch = Document.SearchMatch;
const SelectionRect = Document.SelectionRect;
const RenderedPixmap = Document.RenderedPixmap;
const Layout = @import("Layout.zig");
const geometry = @import("geometry.zig");
const ZoomMode = Layout.ZoomMode;
const PointPt = geometry.PointPt;
const Renderer = @import("Renderer.zig");
const CacheKey = @import("cache.zig").CacheKey;
const CompletedRender = Renderer.CompletedRender;
const JumpHistory = @import("Window/JumpHistory.zig");
const JumpEntry = JumpHistory.JumpEntry;
const Sidebar = @import("Sidebar.zig");
const Search = @import("Search.zig");
const AnnotEditor = @import("AnnotEditor.zig");
const Session = @import("Window/Session.zig");
const ImageActions = @import("Window/ImageActions.zig");
const TextSelection = @import("Window/TextSelection.zig");
const keymap = @import("keymap.zig");
const ui = @import("ui.zig");
const draw = @import("draw.zig");
const Canvas = @import("Canvas.zig");
const dialogs = @import("dialogs.zig");
const properties = @import("properties.zig");
const settings = @import("settings.zig");
const decorations = @import("decorations.zig");
const BookFont = @import("Window/BookFont.zig");
const menus = @import("menus.zig");
const print = @import("print.zig");
const PageGrid = @import("PageGrid.zig");
const cast = ui.cast;
const connect = ui.connect;

const DEFAULT_CACHE_BYTES: usize = 256 * 1024 * 1024;
const PREFETCH_PAGES: usize = 2;
const SCROLL_STEP_PX: f64 = 72.0;
const ZOOM_STEP_FACTOR: f64 = 1.15;
/// Main-thread time spent searching per idle callback before yielding to the UI
const SEARCH_SLICE_US: i64 = 8_000;

const menu_action_map = std.StaticStringMap(keymap.Action).initComptime(.{
    .{ "open", .open_file },
    .{ "save", .save_file },
    .{ "save-as", .save_file_as },
    .{ "print", .print_document },
    .{ "search", .open_search },
    .{ "toggle-annotate", .toggle_annotate },
    .{ "copy", .copy_selection },
    .{ "copy-annot", .copy_annot },
    .{ "cut-annot", .cut_annot },
    .{ "change-image", .change_image },
    .{ "add-note", .add_note },
    .{ "reply-annot", .reply_annot },
    .{ "paste", .paste },
    .{ "zoom-in", .zoom_in },
    .{ "zoom-out", .zoom_out },
    .{ "fit-width", .zoom_fit_width },
    .{ "fit-page", .zoom_fit_page },
    .{ "zoom-reset", .zoom_reset },
    .{ "dual-page", .toggle_dual_page },
    .{ "continuous", .toggle_continuous },
    .{ "odd-left", .toggle_odd_left },
    .{ "rtl", .toggle_rtl },
    .{ "dark-mode", .toggle_dark_mode },
    .{ "rotate-cw", .rotate_cw },
    .{ "rotate-ccw", .rotate_ccw },
    .{ "fullscreen", .toggle_fullscreen },
    .{ "toggle-chrome", .toggle_chrome },
    .{ "highlight-selection", .highlight_selection },
    .{ "redact-selection", .redact_selection },
    .{ "edit-annot", .edit_annot },
    .{ "delete-annot", .delete_annot },
    .{ "open-context-link", .open_context_link },
    .{ "copy-context-link", .copy_context_link },
    .{ "shortcuts", .show_shortcuts },
    .{ "about", .about },
    .{ "properties", .show_properties },
    .{ "preferences", .show_preferences },
    .{ "history-back", .history_back },
    .{ "copy-image", .copy_image },
    .{ "save-image", .save_image },
    .{ "history-forward", .history_forward },
    .{ "organize-pages", .organize_pages },
    .{ "organize-at", .organize_at },
    .{ "page-rotate-cw", .page_rotate_cw },
    .{ "page-rotate-ccw", .page_rotate_ccw },
    .{ "page-delete", .page_delete },
    .{ "undo", .undo },
    .{ "redo", .redo },
    .{ "page-extract", .page_extract },
    .{ "page-insert-file", .page_insert_file },
});

const Window = @This();

/// A round button floating over the page, styled in App.zig
fn floatingButton(icon: [*:0]const u8, tip: [*:0]const u8) *c.GtkWidget {
    const btn = c.gtk_button_new_from_icon_name(icon);
    c.gtk_widget_set_tooltip_text(btn, tip);
    c.gtk_widget_add_css_class(btn, "circular");
    c.gtk_widget_add_css_class(btn, "tpz-floating");
    return btn;
}

/// What the pointer is over: something a click acts on (a link or annotation with the Select
/// tool, text to edit with the Text tool), or an annotation that drags to move
pub const Hover = enum { none, clickable, movable, text, image };

const FlipDir = enum { next, prev };

/// Touchpad scrolling past a row's edge that flips to the next row, in CSS px
const FLIP_THRESHOLD_PX: f64 = 80.0;

allocator: Allocator,
io: Io,

window: *c.AdwApplicationWindow,
toast_overlay: *c.AdwToastOverlay,
split_view: *c.AdwOverlaySplitView,
toolbar_view: *c.AdwToolbarView,
window_title: *c.AdwWindowTitle,
stack: *c.GtkStack,
canvas: *c.GtkWidget,
page_entry: *c.GtkEntry,
page_total_label: *c.GtkLabel,
/// In the sidebar's header
main_menu_btn: *c.GtkMenuButton,
/// The PDF labels its pages ("iv", "A-3") other than by their numbers
has_page_labels: bool = false,
zoom_button: *c.GtkButton,
/// Zoom buttons and annotation toolbar over the page, hidden with the header. They fade
/// in when the pointer comes near and out once it leaves
floating: *c.GtkWidget,
floating_shown: bool = true,
floating_hide_timer: c.guint = 0,
/// The sidebar's search entry
search_entry: *c.GtkSearchEntry,
/// Searching: the sidebar shows the entry and matches, the page highlights them
in_search: bool = false,
/// Whether the sidebar was open when searching began, to close it again after
sidebar_shown_before_search: bool = false,
annot_toggle_btn: *c.GtkToggleButton,
annot_bar: *AnnotEditor.Bar,
/// The document menu, which has the text size and typeface for books
doc_menu_btn: *c.GtkWidget,
sidebar: *Sidebar,
/// Organize Pages, shown in place of the page view
page_grid: *PageGrid,

doc: ?*Document = null,
renderer: ?*Renderer = null,
session: Session = .{},
annots: AnnotEditor = .{},
selection: TextSelection = .{},
images: ImageActions = .{},
layout: Layout,
cache: ui.TextureCache,
history: JumpHistory,
search: Search,
search_idle: c.guint = 0,
/// Pending zoom label update, see `updateZoomLabel`
zoom_label_idle: c.guint = 0,
/// Where the primary-button drag began (widget px)
press_x: f64 = 0.0,
press_y: f64 = 0.0,
context_link_uri: ?[:0]u8 = null,
context_annot: ?Document.AnnotRef = null,
/// Where on a page the context menu was opened, for a note put there
context_point: ?struct { page: usize, at: PointPt } = null,
/// The page whose thumbnail the sidebar's menu was opened on
context_page: usize = 0,
/// The open Properties dialog, closed with the document it shows (a weak pointer)
properties_dialog: ?*c.GtkWindow = null,
completed_scratch: std.ArrayList(CompletedRender) = .empty,

updating_annot_toggle: bool = false,

surface_scale: f64 = 1.0,
chrome_visible: bool = true,
dark_mode: bool = false,
/// Not continuous: a page of the row shown, whose slot scrolling stays within
shown_row: usize = 0,
/// Touchpad scrolling pushed past the shown row's edge, towards flipping a row
flip_accum: f64 = 0.0,
/// A touchpad gesture flipped a row: no more flips until it ends
flip_blocked: bool = false,
/// What the pointer is over, for the cursor
hover: Hover = .none,
last_reported_page: usize = std.math.maxInt(usize),
/// The outline entry being read, named under the title
chapter: ?usize = null,

// Gesture & pointer tracking
pointer_x: f64 = 0.0,
pointer_y: f64 = 0.0,
pinch_start_zoom: f64 = 1.0,
drag_start_scroll_x: f64 = 0.0,
drag_start_scroll_y: f64 = 0.0,

pub fn create(allocator: Allocator, io: Io, app: *c.AdwApplication) !*Window {
    const self = try allocator.create(Window);
    errdefer allocator.destroy(self);

    const win_widget = c.adw_application_window_new(cast(*c.GtkApplication, app));
    const win: *c.AdwApplicationWindow = cast(*c.AdwApplicationWindow, win_widget);
    c.gtk_window_set_default_size(cast(*c.GtkWindow, win), 1100, 820);
    c.gtk_window_set_title(cast(*c.GtkWindow, win), "Trapezist");

    const toast_overlay: *c.AdwToastOverlay = cast(*c.AdwToastOverlay, c.adw_toast_overlay_new());
    const split_view: *c.AdwOverlaySplitView = cast(*c.AdwOverlaySplitView, c.adw_overlay_split_view_new());

    const sidebar = try Sidebar.create(allocator, &onSidebarJump, &onSidebarAnnotSelect, &onSidebarAnnotContext, &onSidebarPageContext, self);
    errdefer sidebar.deinit();
    c.adw_overlay_split_view_set_sidebar(split_view, sidebar.root);

    const toolbar_view: *c.AdwToolbarView = cast(*c.AdwToolbarView, c.adw_toolbar_view_new());
    c.adw_toolbar_view_set_top_bar_style(toolbar_view, c.ADW_TOOLBAR_RAISED);
    const header_bar: *c.AdwHeaderBar = cast(*c.AdwHeaderBar, c.adw_header_bar_new());
    const window_title: *c.AdwWindowTitle = cast(*c.AdwWindowTitle, c.adw_window_title_new("Trapezist", ""));
    c.adw_header_bar_set_title_widget(header_bar, cast(*c.GtkWidget, window_title));

    // Left header controls: Sidebar toggle (Open is in the main menu)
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
    // "(364 of 1200)" grows as you read on: let it shorten instead of widening the header
    c.gtk_label_set_ellipsize(page_total_label, c.PANGO_ELLIPSIZE_END);
    c.gtk_box_append(page_box, cast(*c.GtkWidget, page_entry));
    c.gtk_box_append(page_box, cast(*c.GtkWidget, page_total_label));
    c.adw_header_bar_pack_start(header_bar, cast(*c.GtkWidget, page_box));

    // Right header controls: the document menu (rightmost, with the text size and
    // typeface for books), then Annotate for PDFs. The main menu, for the app, and search
    // are in the sidebar, as in Papers and Nautilus; Ctrl+F and / open it to search.
    const doc_menu_btn = menus.documentMenuButton(BookFont.create());
    c.adw_header_bar_pack_end(header_bar, doc_menu_btn);

    const annot_bar = try AnnotEditor.Bar.create(&onAnnotBarEvent, self);
    errdefer annot_bar.destroy();
    const annot_toggle_btn = annot_bar.toggle;
    c.gtk_widget_set_visible(cast(*c.GtkWidget, annot_toggle_btn), 0);
    c.adw_header_bar_pack_end(header_bar, cast(*c.GtkWidget, annot_toggle_btn));

    c.adw_toolbar_view_add_top_bar(toolbar_view, cast(*c.GtkWidget, header_bar));
    // The annotation tools, under the header bar while annotating
    c.adw_toolbar_view_add_top_bar(toolbar_view, annot_bar.widget());
    c.adw_toolbar_view_set_bottom_bar_style(toolbar_view, c.ADW_TOOLBAR_RAISED);

    const main_menu_btn = menus.primaryMenuButton(win, Window, self, onMenuAction);
    c.adw_header_bar_pack_end(sidebar.header, main_menu_btn);
    const search_entry = sidebar.search_entry;

    // Narrow windows drop the controls the menu and keys also offer, so everything fits
    // down to Adwaita's 360px minimum
    const narrow = dialogs.setupAdaptiveLayout(win, split_view, &.{
        // The docked sidebar (260px at least) plus the full header (about 370px)
        .{ .max_width_sp = 680.0 },
        .{ .max_width_sp = 500.0, .hide = &.{cast(*c.GtkWidget, page_box)} },
    });

    // Floating zoom buttons over the page, bottom right
    const zoom_col: *c.GtkBox = cast(*c.GtkBox, c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 8));
    c.gtk_widget_set_halign(cast(*c.GtkWidget, zoom_col), c.GTK_ALIGN_END);
    const zoom_btn_w = floatingButton("zoom-fit-best-symbolic", "Fit Page (s / a / 0)");
    const zoom_button: *c.GtkButton = cast(*c.GtkButton, zoom_btn_w);
    const zoom_in_btn = floatingButton("zoom-in-symbolic", "Zoom In (+)");
    const zoom_out_btn = floatingButton("zoom-out-symbolic", "Zoom Out (-)");
    c.gtk_box_append(zoom_col, zoom_btn_w);
    c.gtk_box_append(zoom_col, zoom_in_btn);
    c.gtk_box_append(zoom_col, zoom_out_btn);

    const floating: *c.GtkBox = cast(*c.GtkBox, c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 12));
    c.gtk_widget_set_halign(cast(*c.GtkWidget, floating), c.GTK_ALIGN_END);
    c.gtk_widget_set_valign(cast(*c.GtkWidget, floating), c.GTK_ALIGN_END);
    c.gtk_widget_set_margin_start(cast(*c.GtkWidget, floating), 18);
    c.gtk_widget_set_margin_end(cast(*c.GtkWidget, floating), 18);
    c.gtk_widget_set_margin_bottom(cast(*c.GtkWidget, floating), 18);
    c.gtk_box_append(floating, cast(*c.GtkWidget, zoom_col));

    const stack: *c.GtkStack = cast(*c.GtkStack, c.gtk_stack_new());

    const empty_page: *c.AdwStatusPage = cast(*c.AdwStatusPage, c.adw_status_page_new());
    c.adw_status_page_set_title(empty_page, "Open a Document");
    c.adw_status_page_set_description(empty_page, "Drop a PDF, EPUB, XPS or comic book file here, press Ctrl+O, or pass a file path on the command line.");
    c.adw_status_page_set_icon_name(empty_page, "application-pdf-symbolic");
    const empty_open_btn: *c.GtkWidget = c.gtk_button_new_with_label("Open Document…");
    c.gtk_widget_add_css_class(empty_open_btn, "pill");
    c.gtk_widget_add_css_class(empty_open_btn, "suggested-action");
    c.gtk_widget_set_halign(empty_open_btn, c.GTK_ALIGN_CENTER);
    c.adw_status_page_set_child(empty_page, empty_open_btn);
    _ = c.gtk_stack_add_named(stack, cast(*c.GtkWidget, empty_page), "empty");

    const cb: Canvas.Callbacks = .{
        .on_snapshot = onCanvasSnapshot,
        .on_resize = onCanvasResize,
        .on_scroll = onCanvasScroll,
        .on_scale_changed = onCanvasScaleChanged,
    };
    const canvas = Canvas.create(cb, self);

    const scrolled: *c.GtkScrolledWindow = cast(*c.GtkScrolledWindow, c.gtk_scrolled_window_new());
    c.gtk_scrolled_window_set_policy(scrolled, c.GTK_POLICY_AUTOMATIC, c.GTK_POLICY_AUTOMATIC);
    c.gtk_scrolled_window_set_kinetic_scrolling(scrolled, 1);
    c.gtk_scrolled_window_set_child(scrolled, canvas);
    const viewer_overlay: *c.GtkOverlay = cast(*c.GtkOverlay, c.gtk_overlay_new());
    c.gtk_overlay_set_child(viewer_overlay, cast(*c.GtkWidget, scrolled));
    c.gtk_overlay_add_overlay(viewer_overlay, cast(*c.GtkWidget, floating));
    c.gtk_widget_add_css_class(cast(*c.GtkWidget, floating), "tpz-autohide");
    const overlay_motion: *c.GtkEventController = c.gtk_event_controller_motion_new().?;
    c.gtk_widget_add_controller(cast(*c.GtkWidget, viewer_overlay), overlay_motion);
    _ = c.gtk_stack_add_named(stack, cast(*c.GtkWidget, viewer_overlay), "viewer");
    const page_grid = try PageGrid.create(allocator, self);
    errdefer page_grid.deinit();
    _ = c.gtk_stack_add_named(stack, page_grid.root, "organize");

    c.gtk_stack_set_visible_child_name(stack, "empty");

    c.adw_toolbar_view_set_content(toolbar_view, cast(*c.GtkWidget, stack));
    c.adw_overlay_split_view_set_content(split_view, cast(*c.GtkWidget, toolbar_view));
    c.adw_toast_overlay_set_child(toast_overlay, cast(*c.GtkWidget, split_view));
    c.adw_application_window_set_content(win, cast(*c.GtkWidget, toast_overlay));
    decorations.setup(cast(*c.GtkWindow, win));
    c.g_object_set_data(cast(*c.GObject, win), WINDOW_KEY, self);

    self.* = .{
        .allocator = allocator,
        .io = io,
        .window = win,
        .toast_overlay = toast_overlay,
        .split_view = split_view,
        .toolbar_view = toolbar_view,
        .window_title = window_title,
        .stack = stack,
        .canvas = canvas,
        .page_entry = page_entry,
        .page_total_label = page_total_label,
        .main_menu_btn = cast(*c.GtkMenuButton, main_menu_btn),
        .zoom_button = zoom_button,
        .floating = cast(*c.GtkWidget, floating),
        .search_entry = search_entry,
        .annot_toggle_btn = annot_toggle_btn,
        .annot_bar = annot_bar,
        .doc_menu_btn = doc_menu_btn,
        .sidebar = sidebar,
        .page_grid = page_grid,
        .layout = Layout.init(allocator),
        .cache = ui.TextureCache.init(allocator, DEFAULT_CACHE_BYTES),
        .history = JumpHistory.init(allocator),
        .search = Search.init(allocator),
    };
    sidebar.search = &self.search;
    sidebar.on_search_result = &onSearchResultChosen;
    sidebar.on_search_options = &onSearchOptionsChanged;
    self.syncLayoutToggles();
    self.layout.fit_width_padding = 0;

    connect(empty_open_btn, "clicked", actionSignal(.open_file), self);
    connect(sidebar_btn, "clicked", actionSignal(.toggle_sidebar), self);
    connect(zoom_in_btn, "clicked", actionSignal(.zoom_in), self);
    connect(zoom_out_btn, "clicked", actionSignal(.zoom_out), self);
    connect(zoom_button, "clicked", &onZoomCycleClicked, self);
    // A narrow window, as a phone's, has the annotation tools at the bottom, in thumb's reach
    if (narrow) |bp| {
        connect(bp, "apply", &onNarrowApply, self);
        connect(bp, "unapply", &onNarrowUnapply, self);
    }
    connect(annot_toggle_btn, "toggled", &onAnnotToggleChanged, self);
    connect(sidebar.search_toggle, "toggled", &onSearchToggled, self);
    connect(search_entry, "search-changed", &onSearchChanged, self);
    connect(search_entry, "activate", actionSignal(.search_next), self);
    connect(search_entry, "stop-search", &onSearchStop, self);
    connect(page_entry, "activate", &onPageEntryActivate, self);
    connect(split_view, "notify::show-sidebar", &onSplitViewShowSidebarNotify, self);
    // The split view shows its sidebar from the start, so setting it may change nothing
    // and notify no one: tell the sidebar too
    c.adw_overlay_split_view_set_show_sidebar(split_view, @intFromBool(settings.current.show_sidebar));
    sidebar.setVisible(settings.current.show_sidebar);
    connect(overlay_motion, "motion", &onOverlayMotion, self);
    connect(overlay_motion, "leave", &onOverlayLeave, self);
    connect(win, "close-request", &Session.onCloseRequest, &self.session);
    connect(win, "destroy", &onWindowDestroy, self);

    // Keyboard controller on window (capture phase lets Ctrl shortcuts work anywhere;
    // single-key Vim shortcuts are skipped when an editable entry has focus)
    const key_ctrl: *c.GtkEventController = c.gtk_event_controller_key_new().?;
    connect(key_ctrl, "key-pressed", &onKeyPressed, self);
    c.gtk_widget_add_controller(cast(*c.GtkWidget, win), key_ctrl);

    // The pointer position anchors Ctrl+Scroll zoom
    const motion_ctrl: *c.GtkEventController = c.gtk_event_controller_motion_new().?;
    connect(motion_ctrl, "motion", &onPointerMotion, self);
    c.gtk_widget_add_controller(canvas, motion_ctrl);

    // Capture phase, to take Ctrl+Scroll for zooming
    const scroll_ctrl: *c.GtkEventController = c.gtk_event_controller_scroll_new(
        c.GTK_EVENT_CONTROLLER_SCROLL_VERTICAL,
    ).?;
    c.gtk_event_controller_set_propagation_phase(scroll_ctrl, c.GTK_PHASE_CAPTURE);
    connect(scroll_ctrl, "scroll", &onCtrlScroll, self);
    c.gtk_widget_add_controller(cast(*c.GtkWidget, scrolled), scroll_ctrl);

    // Not continuous: scrolling on past a row's edge flips to the next row. On the
    // canvas, so it sees scrolling before the scrolled window does.
    const flip_ctrl: *c.GtkEventController = c.gtk_event_controller_scroll_new(
        c.GTK_EVENT_CONTROLLER_SCROLL_VERTICAL,
    ).?;
    connect(flip_ctrl, "scroll", &onFlipScroll, self);
    connect(flip_ctrl, "scroll-end", &onFlipScrollEnd, self);
    c.gtk_widget_add_controller(canvas, flip_ctrl);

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
    // Grouped, so a press the drag claims still counts towards double clicks
    c.gtk_gesture_group(click_gesture, select_drag);

    // Images drag out of the document, to a folder or another app
    const image_drag: *c.GtkDragSource = c.gtk_drag_source_new().?;
    c.gtk_drag_source_set_actions(image_drag, c.GDK_ACTION_COPY);
    connect(image_drag, "prepare", &ImageActions.onDragPrepare, self);
    c.gtk_widget_add_controller(canvas, cast(*c.GtkEventController, image_drag));

    // Middle-click drag-to-pan gesture
    const drag_gesture: *c.GtkGesture = c.gtk_gesture_drag_new().?;
    c.gtk_gesture_single_set_button(cast(*c.GtkGestureSingle, drag_gesture), 2); // Middle button
    connect(drag_gesture, "drag-begin", &onDragBegin, self);
    connect(drag_gesture, "drag-update", &onDragUpdate, self);
    c.gtk_widget_add_controller(canvas, cast(*c.GtkEventController, drag_gesture));

    // Drag-and-drop documents onto window
    const drop_target: *c.GtkDropTarget = c.gtk_drop_target_new(c.g_file_get_type(), c.GDK_ACTION_COPY).?;
    connect(drop_target, "drop", &Session.onFileDrop, &self.session);
    c.gtk_widget_add_controller(cast(*c.GtkWidget, win), cast(*c.GtkEventController, drop_target));

    c.gtk_window_present(cast(*c.GtkWindow, win));
    return self;
}

/// Show `new_doc`, just opened; `keep` is the scroll position to keep when reloading.
pub fn showDocument(self: *Window, new_doc: *Document, keep: ?geometry.ScrollPos) void {
    self.doc = new_doc;
    self.layout.setPages(new_doc.page_sizes) catch {
        self.closeDocument(true);
        self.showToast("Out of memory loading document layout");
        return;
    };

    const vp = Canvas.getViewport(self.canvas);
    if (vp.w > 1 and vp.h > 1) {
        self.layout.setViewport(@floatFromInt(vp.w), @floatFromInt(vp.h));
    }
    self.surface_scale = Canvas.getSurfaceScale(self.canvas);

    self.renderer = Renderer.init(self.allocator, self.io, new_doc, &onRenderCompletedIdle, self) catch {
        self.closeDocument(true);
        self.showToast("Failed to start render workers");
        return;
    };

    self.chapter = null;
    self.updateWindowTitle();

    self.has_page_labels = new_doc.hasPageLabels();
    // Only PDFs take annotations: EPUB, XPS and comic books are read only. Books set
    // their own text instead.
    const pdf = new_doc.isPdf();
    if (!pdf) c.gtk_toggle_button_set_active(self.annot_toggle_btn, 0);
    c.gtk_widget_set_visible(cast(*c.GtkWidget, self.annot_toggle_btn), @intFromBool(pdf));
    menus.showBookFont(self.doc_menu_btn, new_doc.isReflowable());
    menus.setToggle(self.window, "organize-pages", false, pdf);
    self.showPageTotal(new_doc.pageCount());

    c.gtk_stack_set_visible_child_name(self.stack, "viewer");
    Canvas.setVirtualSize(self.canvas, self.layout.total_width, self.layout.total_height);
    if (keep) |pos| {
        self.scrollToView(pos.x, pos.y, null);
    } else {
        self.scrollToView(0.0, 0.0, 0);
        // Show the floating controls for a moment, so a new document shows where they are
        self.showFloating();
        self.hideFloatingLater(2000);
    }

    self.last_reported_page = std.math.maxInt(usize);
    self.sidebar.loadDocument(new_doc, self.renderer.?, self.surface_scale);
    self.updatePageIndicator(if (keep) |pos| pos.y else 0.0);
    self.updateChapter(if (keep) |pos| pos.y else 0.0);
    self.updateZoomLabel();
    self.scheduleVisibleRenders();
    Canvas.queueDraw(self.canvas);
    if (keep == null) {
        _ = c.gtk_widget_grab_focus(self.canvas);
    }
}

pub fn closeDocument(self: *Window, update_ui: bool) void {
    // The Properties dialog edits this document: it goes first
    if (self.properties_dialog) |dialog| c.gtk_window_close(dialog);
    if (update_ui) self.leaveOrganize(null) else self.page_grid.close();
    self.session.forget();
    if (self.context_link_uri) |uri| {
        self.allocator.free(uri);
        self.context_link_uri = null;
    }
    self.context_annot = null;
    self.images.clear();
    self.annots.reset(update_ui);
    if (update_ui) {
        self.has_page_labels = false;
        self.chapter = null;
        c.adw_window_title_set_subtitle(self.window_title, "");
        self.annot_bar.setDirty(false);
        self.annot_bar.setUndoRedo(false, false);
    }
    self.selection.clear(self.allocator);
    self.clearSearch(update_ui);
    self.sidebar.clear(update_ui);
    self.history.clear();
    if (self.hover != .none) {
        self.hover = .none;
        if (update_ui) {
            self.updateCanvasCursor();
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

pub fn scrollPos(self: *const Window) geometry.ScrollPos {
    return Canvas.getScroll(self.canvas);
}

/// Page closest to the vertical center of the viewport.
pub fn currentPage(self: *const Window) usize {
    return self.layout.currentPage(self.scrollPos().y, self.layout.viewport_height);
}

/// Hit-test a viewport (widget-relative) point against the page layout.
pub fn hitTestViewport(self: *const Window, vx: f64, vy: f64) ?Layout.HitResult {
    const pos = self.scrollPos();
    return self.layout.hitTest(vx + pos.x, vy + pos.y);
}

pub fn showToast(self: *Window, msg: []const u8) void {
    var buf: [300]u8 = undefined;
    const msg_z = std.mem.printSentinel(&buf, "{s}", .{msg}, 0) catch "Error";
    const toast = c.adw_toast_new(msg_z.ptr);
    c.adw_toast_overlay_add_toast(self.toast_overlay, toast);
}

pub fn showErrorToast(self: *Window, err_buf: *const [256]u8, fallback: []const u8) void {
    const msg = std.mem.sliceTo(err_buf, 0);
    self.showToast(if (msg.len > 0) msg else fallback);
}

/// Title the window with the PDF's own title, as Papers does, and the file name below
/// it; or with the file name when the PDF has no title. A dot before it marks unsaved
/// changes, as in Papers. The chapter being read, when the outline tells, takes the
/// file name's place.
pub fn updateWindowTitle(self: *Window) void {
    const path = self.session.path orelse return;
    const basename = std.Io.Dir.path.basename(path);
    var meta_buf: [256]u8 = undefined;
    const doc_title = if (self.doc) |d| d.title(&meta_buf) else null;
    var title_buf: [256]u8 = undefined;
    const dot = if (self.session.dirty) "• " else "";
    const title_z = std.mem.printSentinel(&title_buf, "{s}{s}", .{ dot, doc_title orelse basename }, 0) catch "Trapezist";
    c.adw_window_title_set_title(self.window_title, title_z.ptr);
    c.gtk_window_set_title(cast(*c.GtkWindow, self.window), title_z.ptr);
    var sub_buf: [256]u8 = undefined;
    const outline = if (self.doc) |d| d.getOutline() else &.{};
    const chapter: ?[:0]const u8 = if (self.chapter) |i| if (i < outline.len) outline[i].title else null else null;
    const sub_z = if (chapter) |ch|
        ch
    else if (doc_title != null)
        std.mem.printSentinel(&sub_buf, "{s}", .{basename}, 0) catch ""
    else
        "";
    c.adw_window_title_set_subtitle(self.window_title, sub_z.ptr);
}

fn ensureChromeVisible(self: *Window) void {
    if (!self.chrome_visible) {
        self.chrome_visible = true;
        c.adw_toolbar_view_set_reveal_top_bars(self.toolbar_view, 1);
        c.adw_toolbar_view_set_reveal_bottom_bars(self.toolbar_view, 1);
        c.gtk_widget_set_visible(self.floating, 1);
    }
}

/// Put the annotation tools at the bottom of the window, or back under the header bar
fn placeAnnotBar(self: *Window, bottom: bool) void {
    const bar = self.annot_bar.widget();
    _ = c.g_object_ref(bar);
    defer c.g_object_unref(bar);
    c.adw_toolbar_view_remove(self.toolbar_view, bar);
    if (bottom) c.adw_toolbar_view_add_bottom_bar(self.toolbar_view, bar) else c.adw_toolbar_view_add_top_bar(self.toolbar_view, bar);
    self.annot_bar.setNarrow(bottom);
}

fn onNarrowApply(_: *c.AdwBreakpoint, userdata: ?*anyopaque) callconv(.c) void {
    cast(*Window, userdata orelse return).placeAnnotBar(true);
}

fn onNarrowUnapply(_: *c.AdwBreakpoint, userdata: ?*anyopaque) callconv(.c) void {
    cast(*Window, userdata orelse return).placeAnnotBar(false);
}

/// Search in the sidebar, opening it if need be, with the entry focused
fn enterSearch(self: *Window) void {
    self.ensureChromeVisible();
    const shown = c.adw_overlay_split_view_get_show_sidebar(self.split_view) != 0;
    if (!self.in_search) {
        self.in_search = true;
        self.sidebar_shown_before_search = shown;
        self.sidebar.setSearchMode(true);
    }
    if (!shown) c.adw_overlay_split_view_set_show_sidebar(self.split_view, 1);
    _ = c.gtk_widget_grab_focus(cast(*c.GtkWidget, self.search_entry));
    c.gtk_editable_select_region(cast(*c.GtkEditable, self.search_entry), 0, -1);
}

/// Stop searching: the sidebar goes back to its views, or closes if it opened for search
fn leaveSearch(self: *Window, focus_canvas: bool) void {
    if (!self.in_search) return;
    self.in_search = false;
    self.sidebar.setSearchMode(false);
    c.gtk_editable_set_text(cast(*c.GtkEditable, self.search_entry), "");
    self.clearSearch(true);
    if (!self.sidebar_shown_before_search) c.adw_overlay_split_view_set_show_sidebar(self.split_view, 0);
    Canvas.queueDraw(self.canvas);
    if (focus_canvas) {
        _ = c.gtk_widget_grab_focus(self.canvas);
    }
}

/// Retitle the zoom button once the current layout pass is over: fitted zoom changes
/// while the window resizes, and GTK must not be asked to change widgets in the middle of
/// allocating the window.
fn updateZoomLabel(self: *Window) void {
    if (self.zoom_label_idle == 0) self.zoom_label_idle = c.g_idle_add(&onZoomLabelIdle, self);
}

fn onZoomLabelIdle(userdata: ?*anyopaque) callconv(.c) c.gboolean {
    const self: *Window = cast(*Window, userdata orelse return c.G_SOURCE_REMOVE);
    self.zoom_label_idle = 0;
    var buf: [96]u8 = undefined;
    const pct: u32 = @intFromFloat(@round(self.layout.zoom * 100.0));
    // The button cycles Fit Width, Fit Page, 100%: name the zoom now and the next one,
    // whose icon it shows
    const now, const next, const icon = switch (self.layout.zoom_mode) {
        .fit_width => .{ "Fit Width", "Fit Page", "zoom-fit-best-symbolic" },
        .fit_page => .{ "Fit Page", "100%", "zoom-original-symbolic" },
        // Adwaita has no Fit Width icon: its double arrow says "as wide as it goes"
        .manual => .{ "Zoom", "Fit Width", "object-flip-horizontal-symbolic" },
    };
    const tip_z = std.mem.printSentinel(&buf, "{s} {d}% — click for {s} (s / a / 0)", .{ now, pct, next }, 0) catch return c.G_SOURCE_REMOVE;
    c.gtk_widget_set_tooltip_text(cast(*c.GtkWidget, self.zoom_button), tip_z.ptr);
    c.gtk_button_set_icon_name(self.zoom_button, icon);
    return c.G_SOURCE_REMOVE;
}

/// Follow the outline: the chapter is the last entry whose heading has reached the top
/// third of the view
fn updateChapter(self: *Window, scroll_y: f64) void {
    const doc = self.doc orelse return;
    if (self.layout.pageCount() == 0) return;
    const reading_y = scroll_y + self.layout.viewport_height / 3.0;
    var found: ?usize = null;
    var found_y: f64 = -1.0;
    // Outlines are mostly in reading order, but not always: take the lowest heading
    // above the line, and of those on the same line the later, deeper one
    for (doc.getOutline(), 0..) |item, i| {
        const page = item.page orelse continue;
        if (page >= self.layout.pageCount()) continue;
        const y = self.layout.pagePointScrollY(page, item.y_pt);
        if (y <= reading_y and y >= found_y) {
            found = i;
            found_y = y;
        }
    }
    if (found == self.chapter) return;
    self.chapter = found;
    self.updateWindowTitle();
}

fn updatePageIndicator(self: *Window, scroll_y: f64) void {
    if (self.layout.pageCount() == 0) return;
    const cur = self.layout.currentPage(scroll_y, self.layout.viewport_height);
    if (cur == self.last_reported_page) return;
    self.last_reported_page = cur;
    self.sidebar.setActivePage(cur);

    var buf: [64]u8 = undefined;
    if (self.has_page_labels) {
        // Papers' "iv (4 of 120)": the printed label to edit, the page number beside it
        const label = if (self.doc) |d| d.pageLabel(cur) else null;
        const txt = if (label) |l|
            std.mem.printSentinel(&buf, "{s}", .{l}, 0) catch return
        else
            std.mem.printSentinel(&buf, "{d}", .{cur + 1}, 0) catch return;
        c.gtk_editable_set_text(cast(*c.GtkEditable, self.page_entry), txt.ptr);
        var total_buf: [48]u8 = undefined;
        const total = std.mem.printSentinel(&total_buf, "({d} of {d})", .{ cur + 1, self.layout.pageCount() }, 0) catch return;
        c.gtk_label_set_text(self.page_total_label, total.ptr);
    } else {
        const txt = std.mem.printSentinel(&buf, "{d}", .{cur + 1}, 0) catch return;
        c.gtk_editable_set_text(cast(*c.GtkEditable, self.page_entry), txt.ptr);
    }
}

fn applyZoom(self: *Window, new_mode: ZoomMode, manual_zoom: f64, anchor_x: f64, anchor_y: f64) void {
    if (self.doc == null) return;

    const scroll = self.scrollPos();
    const sx = scroll.x;
    const sy = scroll.y;

    const old_zoom = self.layout.zoom;
    const old_total_w = self.layout.total_width;
    const old_top = self.layout.rowBand(self.shown_row).top;

    switch (new_mode) {
        .fit_width => self.layout.setZoomMode(.fit_width),
        .fit_page => self.layout.setZoomMode(.fit_page),
        .manual => self.layout.setManualZoom(manual_zoom),
    }

    var new_pos = Layout.zoomAnchorScroll(
        sx,
        sy,
        old_zoom,
        self.layout.zoom,
        anchor_x,
        anchor_y,
        old_total_w,
        self.layout.total_width,
    );
    if (!self.layout.continuous) {
        // Slots don't scale with the zoom: anchor within the shown row's slot
        const ratio = self.layout.zoom / old_zoom;
        const new_top = self.layout.rowBand(self.shown_row).top;
        new_pos.y = new_top + (sy + anchor_y - old_top) * ratio - anchor_y;
    }

    self.relayout(new_pos.x, new_pos.y);
}

/// Cache key for page `page_index` as currently displayed (rotation, dark mode).
fn viewKey(self: *const Window, page_index: usize, scale_key: u32) CacheKey {
    return .{
        .page_index = page_index,
        .scale_key = scale_key,
        .rotation_deg = @intCast(self.layout.rotation_deg),
        .dark = self.dark_mode,
    };
}

fn scheduleVisibleRenders(self: *Window) void {
    const r = self.renderer orelse return;
    if (self.layout.pageCount() == 0 or self.organizing()) return;

    const scroll = self.scrollPos();
    const sx = scroll.x;
    const sy = scroll.y;

    const eff_scale = self.layout.effectiveRenderScale(self.surface_scale);
    const s_key = self.layout.scaleKey(self.surface_scale);
    const range = self.layout.visibleRange(sy, self.layout.viewport_height, PREFETCH_PAGES);
    const center_page = self.layout.currentPage(sy, self.layout.viewport_height);

    var p = range.start;
    while (p < range.end) : (p += 1) {
        const dist: u32 = @intCast(if (p >= center_page) p - center_page else center_page - p);
        const size = self.layout.pagePixelSize(p, self.surface_scale);
        const key = self.viewKey(p, s_key);

        if (!size.needsTiles()) {
            if (self.cache.hasFresh(key)) continue;
            r.enqueue(.{ .cache_key = key }, eff_scale, dist, null);
            continue;
        }

        // Deep zoom: render only viewport-visible tiles
        var tiles = self.layout.visibleTiles(p, size, sx, sy);
        while (tiles.next()) |t| {
            const tile_key = key.tile(t.x, t.y);
            if (self.cache.hasFresh(tile_key)) continue;
            r.enqueue(.{ .cache_key = tile_key }, eff_scale, dist, .{ .x = t.clip_x, .y = t.clip_y, .w = t.clip_w, .h = t.clip_h });
        }
    }
}

fn jumpToLocation(self: *Window, page_index: usize, y_pt: f32, record_history: bool) void {
    if (self.layout.pageCount() == 0) return;
    const scroll = self.scrollPos();
    const sx = scroll.x;
    const sy = scroll.y;
    if (record_history) {
        self.history.push(.{ .scroll_x = sx, .scroll_y = sy });
    }
    const y = if (y_pt > 0.0)
        self.layout.pagePointScrollY(page_index, y_pt)
    else
        self.layout.pageTopScrollY(page_index);
    // set_scroll emits on_scroll, which schedules the newly visible renders
    self.scrollToView(sx, y, page_index);
}

/// Reopen books (EPUB, MOBI, FB2…) in every window at the text size and typeface in the
/// settings
pub fn reflowAllBooks() void {
    const list = c.gtk_window_list_toplevels();
    defer c.g_list_free(list);
    var node: ?*c.GList = list;
    while (node) |n| : (node = n.next) {
        const data = c.g_object_get_data(cast(*c.GObject, n.data), WINDOW_KEY) orelse continue;
        cast(*Window, data).session.reflow();
    }
}

/// Where a GtkWindow keeps its Window, for the code that has only the former
const WINDOW_KEY = "tpz-window";

/// Show page `page_index` from its top, without a stop in the jump history
pub fn showPage(self: *Window, page_index: usize) void {
    self.jumpToLocation(page_index, 0.0, false);
}

/// Show the line at `y_pt` of page `page_index` at the top, without a stop in the jump
/// history
pub fn showPageAt(self: *Window, page_index: usize, y_pt: f32) void {
    self.jumpToLocation(page_index, y_pt, false);
}

fn jumpToPage(self: *Window, page_index: usize) void {
    self.jumpToLocation(page_index, 0.0, true);
}

fn rotatePages(self: *Window, delta_deg: i32) void {
    if (self.layout.pageCount() == 0) return;
    const cur_page = self.currentPage();

    self.selection.clear(self.allocator);
    self.layout.rotateBy(delta_deg);
    self.relayout(0.0, self.layout.pageTopScrollY(cur_page));
}

/// The page point of an image under this viewport point, if any
pub fn imageAtViewport(self: *Window, vx: f64, vy: f64) ?Layout.HitResult {
    const doc = self.doc orelse return null;
    const hit = self.hitTestViewport(vx, vy) orelse return null;
    return if (doc.imageAt(hit.page_index, hit.x_pt, hit.y_pt)) hit else null;
}

/// Whether a drag from this viewport point would select text
pub fn textAtViewport(self: *Window, vx: f64, vy: f64) bool {
    return self.textHitAt(vx, vy) != null;
}

/// The page point at viewport point (vx, vy), if there is text there
fn textHitAt(self: *Window, vx: f64, vy: f64) ?Layout.HitResult {
    const doc = self.doc orelse return null;
    const hit = self.hitTestViewport(vx, vy) orelse return null;
    return if (doc.textAt(hit.page_index, hit.x_pt, hit.y_pt)) hit else null;
}

fn linkAtViewport(self: *Window, vx: f64, vy: f64) ?PageLink {
    const doc = self.doc orelse return null;
    if (self.layout.pageCount() == 0) return null;

    const hit = self.hitTestViewport(vx, vy) orelse return null;
    const links = doc.getPageLinks(hit.page_index);
    for (links) |lnk| {
        if (lnk.rect.contains(hit.x_pt, hit.y_pt, 0.0)) return lnk;
    }
    return null;
}

fn stopSearchScan(self: *Window) void {
    if (self.search_idle != 0) {
        _ = c.g_source_remove(self.search_idle);
        self.search_idle = 0;
    }
}

fn clearSearch(self: *Window, update_ui: bool) void {
    self.stopSearchScan();
    self.search.clear();
    if (update_ui) {
        self.sidebar.searchCleared();
        self.sidebar.setSearchStatus("");
    }
}

/// Queue renders for everything visible in the page view and sidebar, and redraw.
fn scheduleAllRenders(self: *Window) void {
    self.scheduleVisibleRenders();
    self.sidebar.scheduleVisibleThumbnails();
    self.page_grid.scheduleVisible();
    Canvas.queueDraw(self.canvas);
}

/// Drop all queued renders (page view and thumbnails alike) and re-queue what is visible now.
fn restartRenders(self: *Window) void {
    if (self.renderer) |r| r.bumpGeneration();
    self.scheduleAllRenders();
}

/// Apply a layout change (zoom, rotation, page mode): resize the canvas, move to
/// `(scroll_x, scroll_y)` and re-render. Queued work is dropped before the scroll
/// so the scroll-triggered scheduling already targets the new layout.
fn relayout(self: *Window, scroll_x: f64, scroll_y: f64) void {
    if (self.renderer) |r| r.bumpGeneration();
    Canvas.setVirtualSize(self.canvas, self.layout.total_width, self.layout.total_height);
    self.applyBand();
    Canvas.setScroll(self.canvas, scroll_x, scroll_y);
    self.updateZoomLabel();
    self.scheduleAllRenders();
}

/// Not continuous: keep scrolling within the shown row's slot
fn applyBand(self: *Window) void {
    if (self.layout.continuous or self.layout.pageCount() == 0) return Canvas.setBand(self.canvas, null);
    self.shown_row = self.layout.rowStart(@min(self.shown_row, self.layout.pageCount() - 1));
    Canvas.setBand(self.canvas, self.layout.rowBand(self.shown_row));
}

/// Scroll to (x, y), to go somewhere: when not continuous, the row of `page` is shown,
/// or else the row there
fn scrollToView(self: *Window, x: f64, y: f64, page: ?usize) void {
    if (!self.layout.continuous) self.shown_row = page orelse self.layout.pageAtY(y);
    self.applyBand();
    Canvas.setScroll(self.canvas, x, y);
}

/// Scroll by `dy`; when not continuous, past the shown row's edge goes to the next row
fn scrollVertically(self: *Window, dy: f64) void {
    if (self.edgeDirection(dy)) |dir| return self.flipRow(dir);
    Canvas.scrollBy(self.canvas, 0.0, dy);
}

/// Not continuous, and the shown row can scroll no further towards `dy`: the
/// direction to flip rows in
fn edgeDirection(self: *Window, dy: f64) ?FlipDir {
    if (self.layout.continuous or self.layout.pageCount() == 0) return null;
    const y = self.scrollPos().y;
    const band = Canvas.getBand(self.canvas);
    if (dy > 0 and y + self.layout.viewport_height >= band.bottom - 0.5) return .next;
    if (dy < 0 and y <= band.top + 0.5) return .prev;
    return null;
}

/// Show the next row from its top, or the previous one from its bottom
fn flipRow(self: *Window, dir: FlipDir) void {
    const n = self.layout.pageCount();
    const start = self.layout.rowStart(self.shown_row);
    const target = switch (dir) {
        .next => self.layout.rowEnd(start),
        .prev => if (start == 0) n else self.layout.rowStart(start - 1),
    };
    if (target >= n) return;
    self.shown_row = target;
    self.applyBand();
    const band = self.layout.rowBand(target);
    const y = if (dir == .next) band.top else band.bottom - self.layout.viewport_height;
    Canvas.setScroll(self.canvas, self.scrollPos().x, y);
}

/// Change how pages are laid out (continuous, dual…), staying on the current page
fn changePageLayout(self: *Window, comptime field: []const u8, toast_on: [:0]const u8, toast_off: [:0]const u8) void {
    const on = !@field(self.layout, field);
    @field(self.layout, field) = on;
    self.syncLayoutToggles();
    if (self.layout.pageCount() == 0) return;
    const cur_page = self.currentPage();
    self.layout.recompute();
    self.shown_row = cur_page;
    self.relayout(0.0, self.layout.pageTopScrollY(cur_page));
    self.showToast(if (on) toast_on else toast_off);
}

/// Show the page layout in the document menu's check marks
fn syncLayoutToggles(self: *Window) void {
    const dual = self.layout.dual;
    menus.setToggle(self.window, "continuous", self.layout.continuous, true);
    menus.setToggle(self.window, "dual-page", dual, true);
    menus.setToggle(self.window, "odd-left", self.layout.odd_left, dual);
    menus.setToggle(self.window, "rtl", self.layout.rtl, dual);
    self.sidebar.setPageLayout(dual, self.layout.odd_left, self.layout.rtl);
}

pub fn invalidateAndRerenderPage(self: *Window, page_index: usize) void {
    self.invalidateAndRerenderPages(&.{page_index});
}

pub fn invalidateAndRerenderPages(self: *Window, pages: []const usize) void {
    if (self.renderer) |r| r.invalidateContent();
    for (pages) |p| self.cache.invalidatePage(p);
    self.restartRenders();
    for (pages) |p| {
        self.sidebar.invalidateThumbPage(p);
        self.sidebar.refreshPageAnnotations(p);
        self.page_grid.invalidate(p);
    }
}

/// After the document's pages changed (their number, order, sizes or rotation), and
/// `doc` with them: lay them out again, staying on the same page number as far as it
/// still exists, and drop everything kept by page (renders, search, selection, jumps)
pub fn pagesChanged(self: *Window) void {
    const doc = self.doc orelse return;
    const keep_page = self.currentPage();
    self.layout.setPages(doc.page_sizes) catch {
        self.showToast("Out of memory laying out the pages");
        return;
    };
    if (self.renderer) |r| r.invalidateContent();
    // The pages' renders go with them, shown until rendered again
    self.cache.remapPages(doc.render_map);
    self.annots.reset(true);
    self.context_annot = null;
    self.images.clear();
    self.selection.clear(self.allocator);
    self.clearSearch(true);
    self.history.clear();
    self.chapter = null;

    self.has_page_labels = doc.hasPageLabels();
    self.showPageTotal(doc.pageCount());

    // Laid out first: relayout schedules the renders of all three
    self.sidebar.pagesChanged();
    self.page_grid.pagesChanged();
    self.last_reported_page = std.math.maxInt(usize);
    const page = @min(keep_page, doc.pageCount() -| 1);
    self.shown_row = page;
    self.relayout(self.scrollPos().x, self.layout.pageTopScrollY(page));
    self.updatePageIndicator(self.scrollPos().y);
    self.updateChapter(self.scrollPos().y);
    self.annots.updateUndoRedoState();
    self.session.setDirty(doc.hasUnsavedChanges());
    self.updateWindowTitle();
}

fn showPageTotal(self: *Window, count: usize) void {
    var buf: [32]u8 = undefined;
    const text = std.mem.printSentinel(&buf, "/ {d}", .{count}, 0) catch "/ ?";
    c.gtk_label_set_text(self.page_total_label, text.ptr);
}

/// Organize Pages is shown in place of the page view
pub fn organizing(self: *const Window) bool {
    return self.page_grid.shown;
}

/// Show Organize Pages in place of the page view, on `page`
fn enterOrganize(self: *Window, page: usize) void {
    const doc = self.doc orelse return;
    if (!doc.isPdf()) return;
    self.annots.finishPending();
    c.gtk_toggle_button_set_active(self.annot_toggle_btn, 0);
    c.gtk_widget_set_visible(cast(*c.GtkWidget, self.annot_toggle_btn), 0);
    if (self.in_search) self.leaveSearch(false);
    menus.setToggle(self.window, "organize-pages", true, true);
    c.gtk_stack_set_visible_child_name(self.stack, "organize");
    self.page_grid.open(page);
    self.annots.updateUndoRedoState();
}

/// Back to the page view, at `page`, or where it was with null
pub fn leaveOrganize(self: *Window, page: ?usize) void {
    if (!self.organizing()) return;
    self.page_grid.close();
    menus.setToggle(self.window, "organize-pages", false, if (self.doc) |d| d.isPdf() else false);
    c.gtk_widget_set_visible(cast(*c.GtkWidget, self.annot_toggle_btn), @intFromBool(self.doc != null));
    if (self.doc == null) return;
    c.gtk_stack_set_visible_child_name(self.stack, "viewer");
    // The page view was not rendered while hidden
    if (page) |p| self.jumpToPage(p) else self.scheduleVisibleRenders();
    _ = c.gtk_widget_grab_focus(self.canvas);
}

/// After a change that may touch any page, as undoing an edit MuPDF can't place
pub fn invalidateAndRerenderAll(self: *Window) void {
    if (self.renderer) |r| r.invalidateContent();
    self.cache.invalidateAll();
    self.restartRenders();
    self.sidebar.invalidateAllThumbs();
    self.sidebar.refreshAnnotations();
    self.page_grid.invalidate(null);
}

pub fn updateCanvasCursor(self: *Window) void {
    const cursor_name: ?[*:0]const u8 = if (self.annots.hover_handle) |h| switch (h) {
        .corner => |i| if (i % 2 == 0) "nwse-resize" else "nesw-resize",
        .edge => |i| if (i % 2 == 0) "ns-resize" else "ew-resize",
        .rotate => "tpz-rotate",
    } else switch (self.annots.tool) {
        .select => switch (self.hover) {
            .clickable => "pointer",
            .movable => "all-resize",
            .text => "text",
            // Images can be dragged out
            .image => "grab",
            .none => null,
        },
        .freetext => if (self.hover == .clickable) "pointer" else "text",
        .edit_text => if (self.hover == .text) "text" else null,
        .highlight => "text",
        .ink, .image, .note => "crosshair",
        .shape => if (self.hover == .movable) "all-resize" else "crosshair",
        .caret => "text",
        // Text is marked as it is selected, anything else with a box
        .redact => if (self.hover == .text) "text" else "crosshair",
    };
    ui.setCursor(self.canvas, cursor_name);
}

/// The metadata was edited in the Properties dialog: unsaved, and maybe a new title
fn onMetadataChanged(userdata: ?*anyopaque) void {
    const self: *Window = cast(*Window, userdata orelse return);
    self.session.setDirty(true);
}

fn copySelectionToClipboard(self: *Window) void {
    const doc = self.doc orelse return;
    const text = self.selection.text(self.allocator, doc) orelse return;
    defer self.allocator.free(text);
    ui.setClipboardText(self.canvas, text.ptr);
    self.showToast("Copied to clipboard");
}

fn updateSearchLabel(self: *Window) void {
    const n = self.search.matches.items.len;
    const running = self.search.isRunning();
    if (n == 0) {
        const q = std.mem.span(c.gtk_editable_get_text(cast(*c.GtkEditable, self.search_entry)));
        const txt: [*:0]const u8 = if (q.len == 0) "" else if (running) "Searching…" else "No matches";
        self.sidebar.setSearchStatus(txt);
        return;
    }
    var buf: [32]u8 = undefined;
    const idx = (self.search.current orelse 0) + 1;
    const more = if (running) "+" else "";
    const txt = std.mem.printSentinel(&buf, "{d} of {d}{s}", .{ idx, n, more }, 0) catch "";
    self.sidebar.setSearchStatus(txt.ptr);
}

/// Start a search for `query_z`. Pages are scanned in idle-time slices from the
/// current page onward; the first match found is selected.
fn performSearch(self: *Window, query_z: [:0]const u8) void {
    self.stopSearchScan();
    const doc = self.doc orelse return self.clearSearch(true);
    if (query_z.len == 0) {
        self.clearSearch(true);
        Canvas.queueDraw(self.canvas);
        return;
    }

    const options = self.sidebar.searchOptions();
    self.search.start(doc.pageCount(), query_z, self.currentPage(), options) catch return self.clearSearch(true);
    self.sidebar.searchCleared();
    // A regexp being typed, like "a(", doesn't compile yet
    if (!doc.searchNeedleValid(self.search.needleText(), options)) {
        self.clearSearch(true);
        self.sidebar.setSearchStatus("Invalid pattern");
        Canvas.queueDraw(self.canvas);
        return;
    }
    self.updateSearchLabel();
    Canvas.queueDraw(self.canvas);
    self.search_idle = c.g_idle_add(&onSearchIdle, self);
}

fn onSearchIdle(userdata: ?*anyopaque) callconv(.c) c.gboolean {
    const self: *Window = cast(*Window, userdata orelse return 0);
    const doc = self.doc orelse {
        self.search_idle = 0;
        return 0;
    };

    const deadline = c.g_get_monotonic_time() + SEARCH_SLICE_US;
    var found = false;
    while (self.search.isRunning()) {
        const before = self.search.matches.items.len;
        if (self.search.stepPage(doc)) |idx| {
            found = true;
            self.sidebar.searchInserted(idx, self.search.matches.items.len - before);
            if (self.search.current == null) self.selectSearchMatch(idx);
        }
        if (c.g_get_monotonic_time() >= deadline) break;
    }

    const running = self.search.isRunning();
    if (!running) self.search_idle = 0;
    self.updateSearchLabel();
    if (found) Canvas.queueDraw(self.canvas);
    return @intFromBool(running);
}

/// `v` (CSS px) moved to the nearest device-pixel boundary at `scale`
fn snapToPixel(v: f32, scale: f32) f32 {
    return @round(v * scale) / scale;
}

fn firstMatchOnOrAfter(matches: []const SearchMatch, page_index: usize) usize {
    return std.sort.partitionPoint(SearchMatch, matches, page_index, struct {
        fn before(page: usize, m: SearchMatch) bool {
            return m.page_index < page;
        }
    }.before);
}

fn selectSearchMatch(self: *Window, idx: usize) void {
    const matches = self.search.matches.items;
    if (matches.len == 0) return;
    const target_idx = idx % matches.len;
    self.search.current = target_idx;
    const m = matches[target_idx];
    // Center the match vertically in the viewport
    const y_top = self.layout.viewYScrollY(m.page_index, self.layout.pageRectToView(m.page_index, m.rect).y);
    const scroll_y = @max(0.0, y_top - self.layout.viewport_height * 0.35);
    const scroll = self.scrollPos();
    self.history.push(.{ .scroll_x = scroll.x, .scroll_y = scroll.y });
    self.scrollToView(scroll.x, scroll_y, m.page_index);
    self.sidebar.selectSearchResult(target_idx);
    self.updateSearchLabel();
    Canvas.queueDraw(self.canvas);
}

fn stepSearchMatch(self: *Window, delta: isize) void {
    if (self.search.matches.items.len == 0) return;
    const n: isize = @intCast(self.search.matches.items.len);
    const cur: isize = @intCast(self.search.current orelse 0);
    const next: usize = @intCast(@mod(cur + delta, n));
    self.selectSearchMatch(next);
}

fn executeAction(self: *Window, action: keymap.Action) void {
    const vw = self.layout.viewport_width;
    const vh = self.layout.viewport_height;

    // Organizing pages, the page view's own actions are the grid's or none
    if (self.organizing()) switch (action) {
        .zoom_in => return self.page_grid.zoom(ZOOM_STEP_FACTOR),
        .zoom_out => return self.page_grid.zoom(1.0 / ZOOM_STEP_FACTOR),
        .zoom_reset, .zoom_fit_width, .zoom_fit_page => return self.page_grid.zoom(null),
        .rotate_cw => return self.page_grid.rotateSelection(90),
        .rotate_ccw => return self.page_grid.rotateSelection(-90),
        .open_file, .organize_pages, .organize_at, .page_rotate_cw, .page_rotate_ccw, .page_delete, .page_extract, .page_insert_file, .save_file, .save_file_as, .print_document, .undo, .redo => {},
        .toggle_fullscreen, .toggle_chrome, .toggle_sidebar, .toggle_dark_mode, .focus_page_entry => {},
        .quit, .show_shortcuts, .show_properties, .show_preferences, .open_main_menu, .about => {},
        else => return,
    };

    switch (action) {
        .none => {},
        .organize_pages => if (self.organizing()) self.leaveOrganize(null) else self.enterOrganize(self.currentPage()),
        .page_rotate_cw => self.rotateContextPage(90),
        .page_rotate_ccw => self.rotateContextPage(-90),
        .page_delete => self.deleteContextPage(),
        .page_extract => if (self.doc != null) self.page_grid.chooseExtractDest(&.{self.context_page}),
        .page_insert_file => if (self.doc != null) self.page_grid.chooseFileToInsert(self.context_page + 1),
        .organize_at => if (self.organizing()) self.page_grid.showPage(self.context_page) else self.enterOrganize(self.context_page),
        .scroll_down => self.scrollVertically(SCROLL_STEP_PX),
        .scroll_up => self.scrollVertically(-SCROLL_STEP_PX),
        .scroll_left => Canvas.scrollBy(self.canvas, -SCROLL_STEP_PX, 0.0),
        .scroll_right => Canvas.scrollBy(self.canvas, SCROLL_STEP_PX, 0.0),
        .half_page_down => self.scrollVertically(vh * 0.5),
        .half_page_up => self.scrollVertically(-vh * 0.5),
        .page_down => self.scrollVertically(vh * 0.92),
        .page_up => self.scrollVertically(-vh * 0.92),
        .next_page => {
            if (self.search.matches.items.len > 0) {
                self.stepSearchMatch(1);
                return;
            }
            // The next row: in dual mode, the page beside this one is already shown
            const next = self.layout.rowEnd(self.layout.rowStart(self.currentPage()));
            if (next < self.layout.pageCount()) self.jumpToPage(next);
        },
        .prev_page => {
            const start = self.layout.rowStart(self.currentPage());
            if (start > 0) self.jumpToPage(self.layout.rowStart(start - 1));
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
        .open_file => self.session.showOpenDialog(),
        .save_file => self.session.save(),
        .save_file_as => self.session.saveAs(),
        .print_document => self.printDocument(),
        .toggle_annotate => {
            if (self.doc == null) return;
            self.ensureChromeVisible();
            // The "toggled" handler reveals the bar and resets the tool
            const active = c.gtk_toggle_button_get_active(self.annot_toggle_btn) != 0;
            c.gtk_toggle_button_set_active(self.annot_toggle_btn, @intFromBool(!active));
        },
        .undo => self.annots.undo(),
        .redo => self.annots.redo(),
        .open_search => self.enterSearch(),
        .search_next => self.stepSearchMatch(1),
        .search_prev => self.stepSearchMatch(-1),
        // The selected text, else the selected annotation
        .copy_selection => if (!self.selection.isEmpty()) {
            self.copySelectionToClipboard();
        } else if (self.annots.selected) |ref| {
            if (self.annots.copy(ref)) self.showToast("Copied annotation");
        },
        .cut => if (self.annots.selected) |ref| self.annots.cut(ref),
        .paste => self.annots.paste(.{ self.pointer_x, self.pointer_y }),
        .paste_in_place => self.annots.paste(null),
        .copy_annot => if (self.context_annot) |ref| {
            if (self.annots.copy(ref)) self.showToast("Copied annotation");
        },
        .cut_annot => if (self.context_annot) |ref| {
            self.context_annot = null;
            self.annots.cut(ref);
        },
        .focus_page_entry => {
            self.ensureChromeVisible();
            _ = c.gtk_widget_grab_focus(cast(*c.GtkWidget, self.page_entry));
            c.gtk_editable_select_region(cast(*c.GtkEditable, self.page_entry), 0, -1);
        },
        .toggle_fullscreen => {
            const win = cast(*c.GtkWindow, self.window);
            if (c.gtk_window_is_fullscreen(win) != 0) c.gtk_window_unfullscreen(win) else c.gtk_window_fullscreen(win);
        },
        .toggle_chrome => {
            self.chrome_visible = !self.chrome_visible;
            c.adw_toolbar_view_set_reveal_top_bars(self.toolbar_view, @intFromBool(self.chrome_visible));
            c.adw_toolbar_view_set_reveal_bottom_bars(self.toolbar_view, @intFromBool(self.chrome_visible));
            c.gtk_widget_set_visible(self.floating, @intFromBool(self.chrome_visible));
        },
        .toggle_sidebar => {
            // notify::show-sidebar forwards visibility to the sidebar
            const shown = c.adw_overlay_split_view_get_show_sidebar(self.split_view) != 0;
            c.adw_overlay_split_view_set_show_sidebar(self.split_view, @intFromBool(!shown));
            // Remembered for new windows only where it docks: in a narrow window it
            // slides over the page, and closing it says nothing about wide ones
            if (c.adw_overlay_split_view_get_collapsed(self.split_view) == 0) {
                settings.current.show_sidebar = !shown;
                settings.save();
            }
        },
        .toggle_dark_mode => {
            // Dark mode is part of the cache key: toggling back reuses cached textures
            self.dark_mode = !self.dark_mode;
            menus.setToggle(self.window, "dark-mode", self.dark_mode, true);
            self.restartRenders();
        },
        .toggle_dual_page => self.changePageLayout("dual", "Dual-page view", "Single-page view"),
        .toggle_continuous => self.changePageLayout("continuous", "Continuous scrolling", "One page at a time"),
        .toggle_odd_left => self.changePageLayout("odd_left", "Odd pages on the left", "Odd pages on the right"),
        .toggle_rtl => self.changePageLayout("rtl", "Right to left", "Left to right"),
        .rotate_cw => self.rotatePages(90),
        .rotate_ccw => self.rotatePages(-90),
        .history_back, .history_forward => {
            const pos = self.scrollPos();
            const here: JumpEntry = .{ .scroll_x = pos.x, .scroll_y = pos.y };
            const dest = if (action == .history_back) self.history.goBack(here) else self.history.goForward(here);
            // set_scroll emits on_scroll, which schedules the newly visible renders
            if (dest) |d| self.scrollToView(d.scroll_x, d.scroll_y, null);
        },
        .quit => c.gtk_window_close(cast(*c.GtkWindow, self.window)),
        .highlight_selection => self.annots.highlightSelection(),
        .redact_selection => self.annots.redactSelection(),
        .edit_annot => if (self.context_annot) |ref| self.annots.editAnnot(ref),
        .add_note => if (self.context_point) |p| self.annots.addNote(p.page, p.at),
        .reply_annot => if (self.context_annot) |ref| self.annots.showComments(ref, false, true),
        .change_image => if (self.context_annot) |ref| self.annots.changeImage(ref),
        .delete_annot => {
            const ref = self.context_annot orelse return;
            self.context_annot = null;
            self.annots.delete(ref);
        },
        .open_context_link => if (self.context_link_uri) |uri| {
            ui.launchUri(cast(*c.GtkWindow, self.window), uri.ptr);
        },
        .copy_image => self.images.copyContext(),
        .save_image => self.images.saveContext(),
        .copy_context_link => if (self.context_link_uri) |uri| {
            ui.setClipboardText(self.canvas, uri.ptr);
            self.showToast("Link copied to clipboard");
        },
        .about => dialogs.showAbout(cast(*c.GtkWidget, self.window)),
        .show_shortcuts => dialogs.showShortcuts(cast(*c.GtkWidget, self.window)),
        .show_preferences => settings.showDialog(cast(*c.GtkWidget, self.window)),
        .show_properties => {
            const doc = self.doc orelse return;
            const dialog = properties.show(
                self.allocator,
                cast(*c.GtkWidget, self.window),
                doc,
                self.session.path orelse "",
                &onMetadataChanged,
                self,
            ) orelse return;
            self.properties_dialog = dialog;
            c.g_object_add_weak_pointer(@ptrCast(dialog), @ptrCast(&self.properties_dialog));
        },
        .open_main_menu => {
            // The main menu lives in the sidebar's header: bring the sidebar out first,
            // and open the menu once its button is on screen
            c.adw_overlay_split_view_set_show_sidebar(self.split_view, 1);
            _ = c.gtk_widget_add_tick_callback(cast(*c.GtkWidget, self.main_menu_btn), &popupMenuWhenShown, null, null);
        },
    }
}

fn printDocument(self: *Window) void {
    const doc = self.doc orelse return;
    const n = doc.pageCount();
    if (n == 0) return;
    print.printDocument(cast(*c.GtkWindow, self.window), n, Window, self, renderPageForPrint);
}

fn renderPageForPrint(self: *Window, page_index: usize, dpi: f32) ?RenderedPixmap {
    const doc = self.doc orelse return null;
    return doc.renderPageForPrint(page_index, dpi / 72.0, self.layout.rotation_deg);
}

// ---------------- Canvas Callbacks ----------------

/// Screen rectangle for unrotated page rect `r` on page `page` drawn with its top-left at
/// `(origin_x, origin_y)`; each side is at least `min_size_pt` points.
pub fn pageRectToScreen(self: *const Window, page: usize, origin_x: f32, origin_y: f32, r: SelectionRect, min_size_pt: f32) geometry.ViewRect {
    const v = self.layout.pageRectToView(page, r);
    const scale = self.layout.zoom * geometry.PT_TO_CSS_PX;
    return .{
        .x = origin_x + @as(f32, @floatCast(@as(f64, v.x) * scale)),
        .y = origin_y + @as(f32, @floatCast(@as(f64, v.y) * scale)),
        .w = @floatCast(@as(f64, @max(min_size_pt, v.w)) * scale),
        .h = @floatCast(@as(f64, @max(min_size_pt, v.h)) * scale),
    };
}

fn onCanvasSnapshot(userdata: ?*anyopaque, snapshot: draw.Snapshot, width: c_int, height: c_int) void {
    const self: *Window = cast(*Window, userdata orelse return);
    const w: f32 = @floatFromInt(width);
    const h: f32 = @floatFromInt(height);

    // Neutral dark-ish backdrop behind PDF pages
    draw.rect(snapshot, 0, 0, w, h, .{ 0.16, 0.16, 0.18, 1.0 });

    if (self.layout.pageCount() == 0) return;

    const scroll = self.scrollPos();
    const sx = scroll.x;
    const sy = scroll.y;

    const s_key = self.layout.scaleKey(self.surface_scale);
    const vis = self.layout.visibleRange(sy, @floatFromInt(height), 0);
    const px_per_pt = self.layout.zoom * geometry.PT_TO_CSS_PX;

    // Binary search the first search match on or after vis.start once per frame
    const matches = self.search.matches.items;
    var match_cursor = firstMatchOnOrAfter(matches, vis.start);

    var p = vis.start;
    while (p < vis.end) : (p += 1) {
        const rect = self.layout.page_rects[p];
        const rx: f32 = @floatCast(rect.x - sx);
        const ry: f32 = @floatCast(rect.y - sy);
        const rw: f32 = @floatCast(rect.width);
        const rh: f32 = @floatCast(rect.height);

        // Drop shadow + paper placeholder
        draw.pageShadow(snapshot, rx, ry, rw, rh);
        if (self.dark_mode) {
            draw.rect(snapshot, rx, ry, rw, rh, .{ 0.118, 0.118, 0.133, 1.0 });
        } else {
            draw.rect(snapshot, rx, ry, rw, rh, .{ 1.0, 1.0, 1.0, 1.0 });
        }

        const size = self.layout.pagePixelSize(p, self.surface_scale);
        const key = self.viewKey(p, s_key);
        if (!size.needsTiles()) {
            if (self.cache.get(key)) |tex| {
                draw.texture(snapshot, tex, rx, ry, rw, rh, false);
            } else if (self.cache.getBestFallback(key)) |fb| {
                draw.texture(snapshot, fb.handle, rx, ry, rw, rh, true);
            }
        } else {
            const tiles = self.layout.visibleTiles(p, size, sx, sy);
            // Draw a full-page fallback underneath only while some visible tile is still streaming in
            const missing_tile = blk: {
                var it = tiles;
                while (it.next()) |t| {
                    if (self.cache.get(key.tile(t.x, t.y)) == null) break :blk true;
                }
                break :blk false;
            };
            if (missing_tile) {
                if (self.cache.getBestFallback(key)) |fb| {
                    draw.texture(snapshot, fb.handle, rx, ry, rw, rh, true);
                }
            }
            var it = tiles;
            while (it.next()) |t| {
                const tile_tex = self.cache.get(key.tile(t.x, t.y)) orelse continue;
                // Edges on whole device pixels: a tile edge partly covering a pixel is
                // antialiased, and two such edges side by side let the paper show through
                const ds: f32 = @floatCast(self.surface_scale);
                const dx0 = snapToPixel(rx + @as(f32, @floatCast(t.dest_x0)), ds);
                const dy0 = snapToPixel(ry + @as(f32, @floatCast(t.dest_y0)), ds);
                const dx1 = snapToPixel(rx + @as(f32, @floatCast(t.dest_x1)), ds);
                const dy1 = snapToPixel(ry + @as(f32, @floatCast(t.dest_y1)), ds);
                draw.texture(snapshot, tile_tex, dx0, dy0, dx1 - dx0, dy1 - dy0, false);
            }
        }

        // Form fields that can be filled in, so they stand out from the page around them
        if (self.doc) |doc| if (doc.isPdf()) self.drawFillableFields(snapshot, doc, p, rx, ry);

        // Search matches
        while (match_cursor < matches.len and matches[match_cursor].page_index == p) : (match_cursor += 1) {
            const hr = self.pageRectToScreen(p, rx, ry, matches[match_cursor].rect, 2.0);
            if (self.search.current == match_cursor) {
                draw.rect(snapshot, hr.x, hr.y, hr.w, hr.h, .{ 1.0, 0.48, 0.0, 0.55 });
            } else {
                draw.rect(snapshot, hr.x, hr.y, hr.w, hr.h, .{ 1.0, 0.85, 0.0, 0.35 });
            }
        }

        // Selection, or the highlight being dragged. Line boxes reach into the lines
        // above and below, so they are drawn solid and made see-through together: where
        // two overlap is no darker.
        if (self.selection.isOn(p)) {
            const color: [4]f32 = switch (self.annots.tool) {
                .highlight => .{ self.annots.highlight_color[0], self.annots.highlight_color[1], self.annots.highlight_color[2], 0.45 },
                .redact => AnnotEditor.REDACT_FILL,
                else => .{ 0.21, 0.52, 0.89, 0.35 },
            };
            c.gtk_snapshot_push_opacity(snapshot, color[3]);
            for (self.selection.rects) |r| {
                const hr = self.pageRectToScreen(p, rx, ry, r, 1.0);
                draw.rect(snapshot, hr.x, hr.y, hr.w, hr.h, .{ color[0], color[1], color[2], 1.0 });
            }
            c.gtk_snapshot_pop(snapshot);
        }

        // A drawing in progress, or a box being marked for redaction
        self.annots.drawInk(snapshot, p, rx, ry, px_per_pt);
        self.annots.drawRedactArea(snapshot, p, rx, ry);
        self.annots.drawShapeDraft(snapshot, p, rx, ry, px_per_pt);
        self.annots.drawReplacedLine(snapshot, p, rx, ry);
    }
    self.annots.drawSelection(snapshot);
}

/// Tint the form fields of page `page` (drawn at rx, ry) that a click fills in, ticks or
/// picks, and outline them, as other PDF readers do
fn drawFillableFields(self: *Window, snapshot: draw.Snapshot, doc: *Document, page: usize, rx: f32, ry: f32) void {
    const fill = [4]f32{ 0.21, 0.52, 0.89, 0.12 };
    const edge = [4]f32{ 0.21, 0.52, 0.89, 0.55 };
    for (doc.getPageAnnots(page)) |a| {
        if (a.annot_type != .widget or a.is_readonly) continue;
        switch (a.widget_type) {
            .text, .checkbox, .radiobutton => {},
            else => continue,
        }
        const r = self.pageRectToScreen(page, rx, ry, a.rect, 0.0);
        draw.rect(snapshot, r.x, r.y, r.w, r.h, fill);
        draw.border(snapshot, r.x, r.y, r.w, r.h, 1.0, edge);
    }
}

/// Widget rectangle of page rect `r` on page `page`, each side at least `min_size_pt`
pub fn screenRect(self: *Window, page: usize, r: SelectionRect, min_size_pt: f32) ?geometry.ViewRect {
    if (page >= self.layout.pageCount()) return null;
    const pr = self.layout.page_rects[page];
    const scroll = self.scrollPos();
    return self.pageRectToScreen(page, @floatCast(pr.x - scroll.x), @floatCast(pr.y - scroll.y), r, min_size_pt);
}

fn onCanvasResize(userdata: ?*anyopaque, width: c_int, height: c_int) void {
    const self: *Window = cast(*Window, userdata orelse return);
    if (width < 1 or height < 1) return;
    const vw: f64 = @floatFromInt(width);
    const vh: f64 = @floatFromInt(height);
    // Re-allocations at the same size (popovers, revealers) need no relayout
    if (vw == self.layout.viewport_width and vh == self.layout.viewport_height) return;

    const old_zoom = self.layout.zoom;
    const old_top = self.layout.rowBand(self.shown_row).top;
    const pos = self.scrollPos();
    const anchor = self.readingAnchor(pos.y);
    self.layout.setViewport(vw, vh);
    if (!self.layout.continuous) {
        // Slots are a viewport tall: keep the same place in the shown row
        self.relayout(pos.x, self.layout.rowBand(self.shown_row).top + (pos.y - old_top));
    } else if (@abs(self.layout.zoom - old_zoom) > 1e-4) {
        // Fitted zooms follow the window: keep the line at the top of the view, as the
        // same scroll offset now falls elsewhere in the document
        self.relayout(pos.x, self.anchorScrollY(anchor));
    } else {
        Canvas.setVirtualSize(self.canvas, self.layout.total_width, self.layout.total_height);
        self.scheduleVisibleRenders();
    }
}

/// Where the top of the view is in the document: a page, and how far down it
const ReadingAnchor = struct { page: usize, fraction: f64 };

fn readingAnchor(self: *const Window, scroll_y: f64) ?ReadingAnchor {
    if (self.layout.pageCount() == 0) return null;
    const page = self.layout.pageAtY(scroll_y);
    const r = self.layout.page_rects[page];
    if (r.height <= 0) return null;
    return .{ .page = page, .fraction = (scroll_y - r.y) / r.height };
}

/// The scroll position putting `anchor` back at the top of the view, after a relayout
fn anchorScrollY(self: *const Window, anchor: ?ReadingAnchor) f64 {
    const a = anchor orelse return 0.0;
    const r = self.layout.page_rects[@min(a.page, self.layout.pageCount() - 1)];
    return @max(0.0, r.y + a.fraction * r.height);
}

fn onCanvasScroll(userdata: ?*anyopaque, _: f64, scroll_y: f64) void {
    const self: *Window = cast(*Window, userdata orelse return);
    self.updatePageIndicator(scroll_y);
    self.updateChapter(scroll_y);
    self.scheduleVisibleRenders();
}

fn onCanvasScaleChanged(userdata: ?*anyopaque, scale: f64) void {
    const self: *Window = cast(*Window, userdata orelse return);
    if (@abs(self.surface_scale - scale) < 1e-4) return;
    self.surface_scale = scale;
    self.restartRenders();
}

fn onRenderCompletedIdle(userdata: ?*anyopaque) callconv(.c) void {
    const self: *Window = cast(*Window, userdata orelse return);
    const r = self.renderer orelse return;

    self.completed_scratch.clearRetainingCapacity();
    // Renders of pre-edit content were dropped: re-queue what is visible
    if (r.drainCompleted(&self.completed_scratch)) self.scheduleAllRenders();
    if (self.completed_scratch.items.len == 0) return;

    // Only pages on screen need a redraw; thumbnails and prefetched pages don't
    const visible = self.layout.visibleRange(self.scrollPos().y, self.layout.viewport_height, 0);
    var redraw = false;
    for (self.completed_scratch.items) |item| {
        const tex = draw.textureFromRgba(
            item.pixmap.samples,
            item.pixmap.len,
            item.pixmap.width,
            item.pixmap.height,
            item.pixmap.stride,
            false,
            &Document.freeSamples,
        );
        const k = item.key;
        if (tex) |t| switch (k.target) {
            .thumb => self.sidebar.acceptRender(k.cache_key, t, item.pixmap.len),
            .grid => self.page_grid.acceptRender(k.cache_key, t, item.pixmap.len),
            .view => {
                const page = k.cache_key.page_index;
                if (page >= visible.start and page < visible.end) redraw = true;
                self.cache.put(k.cache_key, t, item.pixmap.len) catch draw.unref(t);
                self.annots.pageRendered(page);
            },
        } else {
            item.pixmap.deinit();
        }
    }
    if (redraw) Canvas.queueDraw(self.canvas);
}

// ---------------- GTK Signal Callbacks ----------------

/// `(instance, userdata)` GTK signal handler that runs `action`.
fn actionSignal(comptime action: keymap.Action) *const fn (*anyopaque, ?*anyopaque) callconv(.c) void {
    return &struct {
        fn cb(_: *anyopaque, userdata: ?*anyopaque) callconv(.c) void {
            cast(*Window, userdata orelse return).executeAction(action);
        }
    }.cb;
}

fn onSplitViewShowSidebarNotify(sv: *c.AdwOverlaySplitView, _: ?*c.GParamSpec, userdata: ?*anyopaque) callconv(.c) void {
    const self: *Window = cast(*Window, userdata orelse return);
    const shown = c.adw_overlay_split_view_get_show_sidebar(sv) != 0;
    self.sidebar.setVisible(shown);
}

fn popupMenuWhenShown(widget: [*c]c.GtkWidget, _: ?*c.GdkFrameClock, _: ?*anyopaque) callconv(.c) c.gboolean {
    if (c.gtk_widget_get_mapped(widget) == 0 or c.gtk_widget_get_width(widget) == 0) return 1; // G_SOURCE_CONTINUE
    c.gtk_menu_button_popup(cast(*c.GtkMenuButton, widget));
    return 0; // G_SOURCE_REMOVE
}

fn onZoomCycleClicked(_: *c.GtkButton, userdata: ?*anyopaque) callconv(.c) void {
    const self: *Window = cast(*Window, userdata orelse return);
    switch (self.layout.zoom_mode) {
        .fit_width => self.executeAction(.zoom_fit_page),
        .fit_page => self.executeAction(.zoom_reset),
        .manual => self.executeAction(.zoom_fit_width),
    }
}

fn onMenuAction(self: *Window, name: []const u8) void {
    if (menu_action_map.get(name)) |act| self.executeAction(act);
}

fn onAnnotToggleChanged(btn: *c.GtkToggleButton, userdata: ?*anyopaque) callconv(.c) void {
    const self: *Window = cast(*Window, userdata orelse return);
    if (self.updating_annot_toggle) return;
    const active = c.gtk_toggle_button_get_active(btn) != 0;
    if (active and self.doc == null) {
        self.updating_annot_toggle = true;
        c.gtk_toggle_button_set_active(btn, 0);
        self.updating_annot_toggle = false;
        return;
    }
    self.annot_bar.setRevealed(active);
    if (!active) self.annots.setTool(.select);
}

/// How long the floating controls stay after the pointer moves away from them
const FLOATING_HIDE_MS = 1000;
/// How close the pointer must come to the floating controls to show them
const FLOATING_REACH = 80.0;

fn showFloating(self: *Window) void {
    if (self.floating_hide_timer != 0) _ = c.g_source_remove(self.floating_hide_timer);
    self.floating_hide_timer = 0;
    if (self.floating_shown) return;
    self.floating_shown = true;
    c.gtk_widget_remove_css_class(self.floating, "tpz-hidden");
    c.gtk_widget_set_can_target(self.floating, 1);
}

fn hideFloatingLater(self: *Window, delay_ms: c.guint) void {
    if (self.floating_hide_timer != 0) _ = c.g_source_remove(self.floating_hide_timer);
    self.floating_hide_timer = c.g_timeout_add(delay_ms, &onFloatingHideTimeout, self);
}

/// The controls stay while they're in use: keyboard focus among them
fn floatingInUse(self: *Window) bool {
    const focused = c.gtk_root_get_focus(cast(*c.GtkRoot, self.window)) orelse return false;
    return c.gtk_widget_is_ancestor(focused, self.floating) != 0;
}

fn onFloatingHideTimeout(userdata: ?*anyopaque) callconv(.c) c.gboolean {
    const self: *Window = cast(*Window, userdata orelse return c.G_SOURCE_REMOVE);
    self.floating_hide_timer = 0;
    if (self.floating_shown and !self.floatingInUse()) {
        self.floating_shown = false;
        c.gtk_widget_add_css_class(self.floating, "tpz-hidden");
        // Clicks reach the page beneath while hidden
        c.gtk_widget_set_can_target(self.floating, 0);
    }
    return c.G_SOURCE_REMOVE;
}

fn onOverlayMotion(ctrl: *c.GtkEventControllerMotion, x: f64, y: f64, userdata: ?*anyopaque) callconv(.c) void {
    const self: *Window = cast(*Window, userdata orelse return);
    const overlay = c.gtk_event_controller_get_widget(cast(*c.GtkEventController, ctrl));
    var bounds: c.graphene_rect_t = undefined;
    if (c.gtk_widget_compute_bounds(self.floating, overlay, &bounds) == 0) return;
    const near = x >= bounds.origin.x - FLOATING_REACH and
        x <= bounds.origin.x + bounds.size.width + FLOATING_REACH and
        y >= bounds.origin.y - FLOATING_REACH and
        y <= bounds.origin.y + bounds.size.height + FLOATING_REACH;
    if (near) {
        self.showFloating();
    } else if (self.floating_shown and self.floating_hide_timer == 0) {
        self.hideFloatingLater(FLOATING_HIDE_MS);
    }
}

fn onOverlayLeave(_: *c.GtkEventControllerMotion, userdata: ?*anyopaque) callconv(.c) void {
    const self: *Window = cast(*Window, userdata orelse return);
    if (self.floating_shown) self.hideFloatingLater(FLOATING_HIDE_MS);
}

fn onAnnotBarEvent(userdata: ?*anyopaque, event: AnnotEditor.Bar.Event) void {
    const self: *Window = cast(*Window, userdata orelse return);
    switch (event) {
        .tool => |tool| {
            self.annots.setTool(tool);
            // Back to the page, so its keys (e, Esc…) work at once
            _ = c.gtk_widget_grab_focus(self.canvas);
        },
        .color => |rgb| self.annots.setColor(rgb),
        .markup => |i| self.annots.setMarkupKind(@fromBackingInt(i)),
        .shape => |i| self.annots.setShapeKind(@fromBackingInt(i)),
        .font => |f| self.annots.setFont(f.family, f.size),
        .stroke_width => |w| self.annots.setStrokeWidth(w),
        .change_image => if (self.annots.selected) |ref| self.annots.changeImage(ref),
        .apply_redactions => self.annots.applyRedactions(),
        .undo => self.executeAction(.undo),
        .redo => self.executeAction(.redo),
        .save => self.executeAction(.save_file),
    }
}

fn onSearchToggled(btn: *c.GtkToggleButton, userdata: ?*anyopaque) callconv(.c) void {
    const self: *Window = cast(*Window, userdata orelse return);
    const active = c.gtk_toggle_button_get_active(btn) != 0;
    if (active == self.in_search) return;
    if (active) self.enterSearch() else self.leaveSearch(true);
}

fn onSearchResultChosen(userdata: ?*anyopaque, index: usize) void {
    const self: *Window = cast(*Window, userdata orelse return);
    self.selectSearchMatch(index);
}

fn onSearchChanged(entry: *c.GtkSearchEntry, userdata: ?*anyopaque) callconv(.c) void {
    const self: *Window = cast(*Window, userdata orelse return);
    const txt_ptr = c.gtk_editable_get_text(cast(*c.GtkEditable, entry));
    self.performSearch(std.mem.span(txt_ptr));
}

fn onSearchOptionsChanged(userdata: ?*anyopaque) void {
    const self: *Window = cast(*Window, userdata orelse return);
    self.performSearch(std.mem.span(c.gtk_editable_get_text(cast(*c.GtkEditable, self.search_entry))));
}

fn onSearchStop(_: *c.GtkSearchEntry, userdata: ?*anyopaque) callconv(.c) void {
    const self: *Window = cast(*Window, userdata orelse return);
    self.leaveSearch(true);
}

fn onPageEntryActivate(entry: *c.GtkEntry, userdata: ?*anyopaque) callconv(.c) void {
    const self: *Window = cast(*Window, userdata orelse return);
    const txt = std.mem.trim(u8, std.mem.span(c.gtk_editable_get_text(cast(*c.GtkEditable, entry))), " \t");
    if (self.pageFromEntry(txt)) |page| {
        if (self.organizing()) self.page_grid.showPage(page) else self.jumpToPage(page);
    }
    _ = c.gtk_widget_grab_focus(if (self.organizing()) self.page_grid.canvas else self.canvas);
}

/// The page the page entry names: a printed label first, as in Papers ("1" is the page
/// labelled 1, after the front matter), else its number
fn pageFromEntry(self: *const Window, txt: []const u8) ?usize {
    const doc = self.doc orelse return null;
    if (self.has_page_labels) if (doc.findPageLabel(txt)) |page| return page;
    const page_1 = std.fmt.parseInt(usize, txt, 10) catch return null;
    if (page_1 < 1 or page_1 > doc.pageCount()) return null;
    return page_1 - 1;
}

fn isTextInput(widget: *c.GtkWidget) bool {
    const instance: *c.GTypeInstance = @ptrCast(widget);
    return c.g_type_check_instance_is_a(instance, c.gtk_editable_get_type()) != 0 or
        c.g_type_check_instance_is_a(instance, c.gtk_text_view_get_type()) != 0;
}

fn onKeyPressed(
    _: *c.GtkEventControllerKey,
    keyval: c.guint,
    _: c.guint,
    state: c.GdkModifierType,
    userdata: ?*anyopaque,
) callconv(.c) c.gboolean {
    const self: *Window = cast(*Window, userdata orelse return 0);

    // If a text entry, text view, or spin button is focused, let text input pass through
    if (c.gtk_window_get_focus(cast(*c.GtkWindow, self.window))) |focused| {
        // Its own cut, copy, paste and select all too
        if ((state & keymap.Mod.CONTROL) != 0 and isTextInput(focused)) switch (keyval) {
            keymap.Key.c, keymap.Key.x, keymap.Key.v, keymap.Key.V, keymap.Key.a => return 0,
            else => {},
        };
        if (c.gtk_widget_is_ancestor(focused, cast(*c.GtkWidget, self.page_entry)) != 0) {
            if (keyval == keymap.Key.Escape) {
                _ = c.gtk_widget_grab_focus(self.canvas);
                return 1;
            }
            if ((state & keymap.Mod.CONTROL) == 0) return 0;
        } else if (c.gtk_widget_is_ancestor(focused, cast(*c.GtkWidget, self.search_entry)) != 0) {
            if (keyval == keymap.Key.Escape) {
                self.leaveSearch(true);
                return 1;
            }
            if (keyval == keymap.Key.Return and (state & keymap.Mod.SHIFT) != 0) {
                self.stepSearchMatch(-1);
                return 1;
            }
            if ((state & keymap.Mod.CONTROL) == 0) return 0;
        } else if ((focused != self.canvas and focused != self.page_grid.canvas) or c.gtk_widget_is_ancestor(focused, self.annot_bar.widget()) != 0) {
            if ((state & keymap.Mod.CONTROL) == 0) return 0;
        }
    }

    if (self.organizing()) {
        if (self.page_grid.onKey(keyval, state)) return 1;
        const action = keymap.mapKey(keyval, state);
        if (action == .none) return 0;
        self.executeAction(action);
        return 1;
    }

    if ((keyval == keymap.Key.Return or keyval == keymap.Key.Escape) and self.annots.ink.hasPoints()) {
        self.annots.finishInk();
        return 1;
    }
    if (self.annots.onKey(keyval, state)) return 1;
    if (keyval == keymap.Key.Escape) {
        if (!self.selection.isEmpty()) {
            self.selection.clear(self.allocator);
            Canvas.queueDraw(self.canvas);
            return 1;
        }
        if (self.in_search) {
            self.leaveSearch(false);
            return 1;
        }
        if (self.annots.tool != .select) {
            self.annots.setTool(.select);
            return 1;
        }
    }

    const action = keymap.mapKey(keyval, state);
    if (action == .none) return 0;
    self.executeAction(action);
    return 1;
}

fn onSidebarJump(userdata: ?*anyopaque, page_index: usize, y_pt: f32) void {
    const self: *Window = cast(*Window, userdata orelse return);
    self.jumpToLocation(page_index, y_pt, true);
    _ = c.gtk_widget_grab_focus(self.canvas);
}

fn onSidebarAnnotSelect(userdata: ?*anyopaque, page_index: usize, y_pt: f32, obj_num: i32) void {
    const self: *Window = cast(*Window, userdata orelse return);
    self.jumpToLocation(page_index, y_pt, true);
    // Selected as a click on it with the Select tool would, to move, restyle or delete it
    if (self.annots.tool != .select) self.annots.setTool(.select);
    self.annots.finishPending();
    self.annots.select(.{ .page_index = page_index, .obj_num = obj_num });
    _ = c.gtk_widget_grab_focus(self.canvas);
}

fn onSidebarPageContext(userdata: ?*anyopaque, page_index: usize, canvas: *c.GtkWidget, x: f64, y: f64) void {
    const self: *Window = cast(*Window, userdata orelse return);
    const doc = self.doc orelse return;
    if (!doc.isPdf()) return;
    self.context_page = page_index;
    menus.showThumbContextMenu(self.window, canvas, x, y, doc.pageCount() > 1);
}

fn rotateContextPage(self: *Window, degrees: i32) void {
    const doc = self.doc orelse return;
    if (self.context_page >= doc.pageCount()) return;
    self.annots.finishPending();
    self.page_grid.rotatePages(&.{self.context_page}, degrees);
}

fn deleteContextPage(self: *Window) void {
    const doc = self.doc orelse return;
    if (self.context_page >= doc.pageCount()) return;
    self.annots.finishPending();
    if (!self.page_grid.deletePages(&.{self.context_page})) return;
    // With no Undo button in sight (the grid and the annotation bar have one), a deleted
    // page can be brought back from a toast
    const editing = c.gtk_toggle_button_get_active(self.annot_toggle_btn) != 0;
    if (!self.organizing() and !editing) {
        var buf: [64]u8 = undefined;
        const msg = std.fmt.bufPrintSentinel(&buf, "Page {d} deleted", .{self.context_page + 1}, 0) catch "Page deleted";
        const toast = c.adw_toast_new(msg.ptr);
        c.adw_toast_set_button_label(toast, "_Undo");
        c.adw_toast_set_action_name(toast, "win.undo");
        c.adw_toast_overlay_add_toast(self.toast_overlay, toast);
    }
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
    const self: *Window = cast(*Window, userdata orelse return);
    self.context_annot = .{ .page_index = page_index, .obj_num = obj_num };
    self.pointer_x = self.layout.viewport_width * 0.5;
    self.pointer_y = 140.0;
    self.jumpToLocation(page_index, y_pt, false);
    var annot_type: Document.AnnotType = if (is_freetext) .free_text else .other;
    if (self.doc) |doc| for (doc.getPageAnnots(page_index)) |a| {
        if (a.obj_num == obj_num) annot_type = a.annot_type;
    };
    menus.showAnnotListContextMenu(list_widget, anchor_parent, x, y, annot_type);
}

fn onPointerMotion(_: *c.GtkEventControllerMotion, x: f64, y: f64, userdata: ?*anyopaque) callconv(.c) void {
    const self: *Window = cast(*Window, userdata orelse return);
    self.pointer_x = x;
    self.pointer_y = y;

    // Mid-drag, the cursor stays what it was when the drag began
    if (self.annots.pointerMoved(x, y) == .dragging) return;
    const hover: Hover = switch (self.annots.tool) {
        .select => if (self.annots.annotAtViewport(x, y, false)) |hit|
            (if (hit.annot.isMovable()) .movable else .clickable)
        else if (self.linkAtViewport(x, y) != null) .clickable else if (self.textAtViewport(x, y)) .text else if (self.imageAtViewport(x, y) != null) .image else .none,
        .freetext => if (self.annots.freeTextAtViewport(x, y) != null) .clickable else .none,
        // Text added earlier, and the document's own lines
        .edit_text => if (self.annots.freeTextAtViewport(x, y) != null or self.textAtViewport(x, y)) .text else .none,
        .redact => if (self.textAtViewport(x, y)) .text else .none,
        // The shape just drawn moves
        .shape => if (self.annots.selected != null and self.annots.annotAtViewport(x, y, false) != null) .movable else .none,
        else => .none,
    };
    if (hover != self.hover) {
        self.hover = hover;
        self.updateCanvasCursor();
    }
}

fn onCanvasClick(gesture: *c.GtkGestureClick, n_press: c_int, x: f64, y: f64, userdata: ?*anyopaque) callconv(.c) void {
    const self: *Window = cast(*Window, userdata orelse return);
    const button = c.gtk_gesture_single_get_current_button(cast(*c.GtkGestureSingle, gesture));
    if (button == 8) {
        self.executeAction(.history_back);
        return;
    }
    if (button == 9) {
        self.executeAction(.history_forward);
        return;
    }
    if (self.annots.preClick(button, x, y)) return;
    if (button == 3) return self.showContextMenu(x, y);
    if (button != 1) return;

    _ = c.gtk_widget_grab_focus(self.canvas);
    if (self.annots.click(n_press, x, y)) return;
    // Selected on release, after the page's drag has seen the press too
    self.selection.snap = switch (n_press) {
        2 => .words,
        3 => .lines,
        else => .chars,
    };
    if (self.linkAtViewport(x, y)) |lnk| {
        switch (lnk.target) {
            .internal => |dest| self.jumpToLocation(dest.page, dest.y_pt, true),
            .external => |uri| ui.launchUri(cast(*c.GtkWindow, self.window), uri.ptr),
        }
    }
}

/// The context menu for what is under (x, y): a link, an annotation, an image, the
/// selected text
fn showContextMenu(self: *Window, x: f64, y: f64) void {
    if (self.context_link_uri) |old| {
        self.allocator.free(old);
        self.context_link_uri = null;
    }
    if (self.linkAtViewport(x, y)) |lnk| switch (lnk.target) {
        .external => |uri| self.context_link_uri = self.allocator.dupeSentinel(u8, uri, 0) catch null,
        .internal => {},
    };

    self.context_annot = null;
    var annot_type: ?Document.AnnotType = null;
    if (self.annots.annotAtViewport(x, y, false)) |hit| {
        self.context_annot = .{ .page_index = hit.page_index, .obj_num = hit.annot.obj_num };
        annot_type = hit.annot.annot_type;
    }
    const is_pdf = if (self.doc) |d| d.isPdf() else false;
    self.context_point = null;
    if (is_pdf and annot_type == null) if (self.hitTestViewport(x, y)) |hit| {
        self.context_point = .{ .page = hit.page_index, .at = .{ .x = hit.x_pt, .y = hit.y_pt } };
    };

    // An image under the pointer can be copied or saved, at its own size
    self.images.context = self.imageAtViewport(x, y);

    menus.showContextMenu(self.window, self.canvas, x, y, .{
        .has_selection = !self.selection.isEmpty(),
        .markup_picker = if (self.doc) |d| if (d.isPdf() and !self.selection.isEmpty()) AnnotEditor.MarkupPicker.create(&self.annots) else null else null,
        .has_external_link = self.context_link_uri != null,
        .annot = annot_type,
        .can_add_note = self.context_point != null,
        .has_image = self.images.context != null,
        .can_paste = if (self.doc) |d| d.isPdf() and self.annots.canPaste() else false,
        .can_go_back = self.history.canGoBack(),
        .can_go_forward = self.history.canGoForward(),
    });
}

fn onCtrlScroll(
    ctrl: *c.GtkEventControllerScroll,
    _: f64,
    dy: f64,
    userdata: ?*anyopaque,
) callconv(.c) c.gboolean {
    const self: *Window = cast(*Window, userdata orelse return 0);
    const mods = c.gtk_event_controller_get_current_event_state(cast(*c.GtkEventController, ctrl));
    if ((mods & keymap.Mod.CONTROL) == 0) return 0;

    // Smooth zoom factor for both discrete wheel ticks and smooth touchpad scroll
    const factor = std.math.pow(f64, 1.12, -dy);
    self.applyZoom(.manual, self.layout.zoom * factor, self.pointer_x, self.pointer_y);
    return 1;
}

fn onFlipScroll(ctrl: *c.GtkEventControllerScroll, _: f64, dy: f64, userdata: ?*anyopaque) callconv(.c) c.gboolean {
    const self: *Window = cast(*Window, userdata orelse return 0);
    const dir = self.edgeDirection(dy) orelse {
        self.flip_accum = 0.0;
        return 0;
    };
    if (self.flip_blocked) return 1;
    if (self.flip_accum * dy < 0) self.flip_accum = 0.0;
    // A wheel flips a row a notch; a touchpad, once it has pushed far enough
    const wheel = c.gtk_event_controller_scroll_get_unit(ctrl) == c.GDK_SCROLL_UNIT_WHEEL;
    self.flip_accum += dy;
    if (@abs(self.flip_accum) < (if (wheel) 1.0 else FLIP_THRESHOLD_PX)) return 1;
    self.flip_accum = 0.0;
    self.flip_blocked = !wheel;
    self.flipRow(dir);
    return 1;
}

fn onFlipScrollEnd(_: *c.GtkEventControllerScroll, userdata: ?*anyopaque) callconv(.c) void {
    const self: *Window = cast(*Window, userdata orelse return);
    self.flip_accum = 0.0;
    self.flip_blocked = false;
}

fn onPinchBegin(_: *c.GtkGestureZoom, _: ?*c.GdkEventSequence, userdata: ?*anyopaque) callconv(.c) void {
    const self: *Window = cast(*Window, userdata orelse return);
    self.pinch_start_zoom = self.layout.zoom;
}

fn onPinchScaleChanged(gesture: *c.GtkGestureZoom, scale: f64, userdata: ?*anyopaque) callconv(.c) void {
    const self: *Window = cast(*Window, userdata orelse return);
    var cx: f64 = self.layout.viewport_width * 0.5;
    var cy: f64 = self.layout.viewport_height * 0.5;
    _ = c.gtk_gesture_get_bounding_box_center(cast(*c.GtkGesture, gesture), &cx, &cy);
    self.applyZoom(.manual, self.pinch_start_zoom * scale, cx, cy);
}

fn onDragBegin(_: *c.GtkGestureDrag, _: f64, _: f64, userdata: ?*anyopaque) callconv(.c) void {
    const self: *Window = cast(*Window, userdata orelse return);
    const pos = Canvas.getScroll(self.canvas);
    self.drag_start_scroll_x = pos.x;
    self.drag_start_scroll_y = pos.y;
}

/// The page's own drags claim the press, which keeps the image drag source from taking it
fn onSelectDragBegin(gesture: *c.GtkGestureDrag, start_x: f64, start_y: f64, userdata: ?*anyopaque) callconv(.c) void {
    const self: *Window = cast(*Window, userdata orelse return);
    self.selection.dragging = false;
    self.press_x = start_x;
    self.press_y = start_y;
    if (self.layout.pageCount() == 0) return;

    const claim = cast(*c.GtkGesture, gesture);
    const hit = self.hitTestViewport(start_x, start_y);
    if (self.annots.dragBegin(start_x, start_y, hit)) {
        _ = c.gtk_gesture_set_state(claim, c.GTK_EVENT_SEQUENCE_CLAIMED);
        return;
    }
    // Text and annotations keep their drags over an image: a scanned page's text layer
    // covers it
    if (self.textAtViewport(start_x, start_y) or self.annots.annotAtViewport(start_x, start_y, false) != null) {
        _ = c.gtk_gesture_set_state(claim, c.GTK_EVENT_SEQUENCE_CLAIMED);
    }
    const at = hit orelse {
        self.selection.clear(self.allocator);
        Canvas.queueDraw(self.canvas);
        return;
    };
    self.selection.begin(at.page_index, .{ .x = at.x_pt, .y = at.y_pt });
}

pub fn docToClampedPagePt(self: *const Window, page: usize, doc_x: f64, doc_y: f64) PointPt {
    const rect = self.layout.page_rects[page];
    const inv_scale = 1.0 / (self.layout.zoom * geometry.PT_TO_CSS_PX);
    const vx: f32 = @floatCast(std.math.clamp(doc_x - rect.x, 0.0, rect.width) * inv_scale);
    const vy: f32 = @floatCast(std.math.clamp(doc_y - rect.y, 0.0, rect.height) * inv_scale);
    return self.layout.viewPtToPagePt(page, vx, vy);
}

fn onSelectDragUpdate(gesture: *c.GtkGestureDrag, offset_x: f64, offset_y: f64, userdata: ?*anyopaque) callconv(.c) void {
    const self: *Window = cast(*Window, userdata orelse return);
    const mods = c.gtk_event_controller_get_current_event_state(cast(*c.GtkEventController, gesture));
    if (self.annots.dragUpdate(self.press_x, self.press_y, offset_x, offset_y, (mods & keymap.Mod.SHIFT) != 0)) return;
    const doc = self.doc orelse return;
    const page = self.selection.page orelse return;
    if (!self.selection.dragging and @abs(offset_x) < 4.0 and @abs(offset_y) < 4.0) return;
    const scroll = self.scrollPos();
    const pt = self.docToClampedPagePt(page, self.press_x + offset_x + scroll.x, self.press_y + offset_y + scroll.y);
    self.selection.extend(self.allocator, doc, pt);
    Canvas.queueDraw(self.canvas);
}

fn onSelectDragEnd(_: *c.GtkGestureDrag, _: f64, _: f64, userdata: ?*anyopaque) callconv(.c) void {
    const self: *Window = cast(*Window, userdata orelse return);
    if (self.annots.dragEnd()) return;
    const dragged = self.selection.dragging;
    const snap = self.selection.snap;
    self.selection.dragging = false;
    self.selection.snap = .chars;
    if (!dragged and snap != .chars) if (self.textHitAt(self.press_x, self.press_y)) |hit| {
        self.selection.selectAround(self.allocator, self.doc.?, hit.page_index, .{ .x = hit.x_pt, .y = hit.y_pt }, snap);
        Canvas.queueDraw(self.canvas);
        return;
    };
    if (self.selection.isEmpty()) return;
    if (dragged) return self.annots.markSelection();
    self.selection.clear(self.allocator);
    Canvas.queueDraw(self.canvas);
}

fn onDragUpdate(_: *c.GtkGestureDrag, offset_x: f64, offset_y: f64, userdata: ?*anyopaque) callconv(.c) void {
    const self: *Window = cast(*Window, userdata orelse return);
    Canvas.setScroll(
        self.canvas,
        self.drag_start_scroll_x - offset_x,
        self.drag_start_scroll_y - offset_y,
    );
}

fn onWindowDestroy(_: *c.GtkWidget, userdata: ?*anyopaque) callconv(.c) void {
    const self: *Window = cast(*Window, userdata orelse return);
    if (self.zoom_label_idle != 0) _ = c.g_source_remove(self.zoom_label_idle);
    self.zoom_label_idle = 0;
    if (self.floating_hide_timer != 0) _ = c.g_source_remove(self.floating_hide_timer);
    self.floating_hide_timer = 0;
    self.closeDocument(false);
    self.session.deinit();
    self.annot_bar.destroy();
    self.annots.deinit(self.allocator);
    self.sidebar.deinit();
    self.page_grid.deinit();
    self.history.deinit();
    self.search.deinit();
    self.completed_scratch.deinit(self.allocator);
    self.cache.deinit();
    self.layout.deinit();
    self.allocator.destroy(self);
}
