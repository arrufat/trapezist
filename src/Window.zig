const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const c = @import("c");

const Document = @import("Document.zig");
const PageLink = Document.PageLink;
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
const Sidebar = @import("Sidebar.zig");
const Annotator = @import("Annotator.zig");
const Session = @import("Window/Session.zig");
const ImageActions = @import("Window/ImageActions.zig");
const Tools = @import("Window/Tools.zig");
const Bookmarks = @import("Window/Bookmarks.zig");
const Find = @import("Window/Find.zig");
const TextSelection = @import("Window/TextSelection.zig");
const keymap = @import("keymap.zig");
const ui = @import("ui.zig");
const draw = @import("draw.zig");
const Canvas = @import("Canvas.zig");
const dialogs = @import("dialogs.zig");
const crop = @import("crop.zig");
const properties = @import("properties.zig");
const settings = @import("settings.zig");
const signatures = @import("signatures.zig");
const decorations = @import("decorations.zig");
const BookFont = @import("Window/BookFont.zig");
const menus = @import("menus.zig");
const print = @import("print.zig");
const PageGrid = @import("PageGrid.zig");
const cast = ui.cast;
const connect = ui.connect;

const DEFAULT_CACHE_BYTES: usize = 256 * 1024 * 1024;
const THUMB_CACHE_BYTES: usize = 128 * 1024 * 1024;
const PREFETCH_PAGES: usize = 2;
const SCROLL_STEP_PX: f64 = 72.0;
const ZOOM_STEP_FACTOR: f64 = 1.15;

const Window = @This();

/// What the pointer is over: something a click acts on (a link or annotation with the Select
/// tool, text to edit with the Text tool), or an annotation that drags to move
const Hover = enum { none, clickable, movable, text, image };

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
zoom_button: *c.GtkButton,
/// Zoom buttons and annotation toolbar over the page, hidden with the header. They fade
/// in when the pointer comes near and out once it leaves
floating: *c.GtkWidget,
floating_shown: bool = true,
floating_hide_timer: c.guint = 0,
annot_bar: *Annotator.Bar,
/// The document menu, which has the text size and typeface for books
doc_menu_btn: *c.GtkWidget,
/// Shown while organizing pages, to leave
organize_done: *c.GtkWidget,
sidebar: *Sidebar,
/// Organize Pages, shown in place of the page view
page_grid: *PageGrid,

doc: ?*Document = null,
renderer: ?*Renderer = null,
session: Session = .{},
annotator: Annotator = .{},
selection: TextSelection = .{},
images: ImageActions = .{},
/// The Tools menu's rewrites of the PDF
tools: Tools = .{},
bookmarks: Bookmarks = .{},
layout: Layout,
cache: ui.TextureCache,
/// Thumbnails, for the sidebar and Organize Pages alike, at the sizes each shows them:
/// rendered again once after an edit, and either's stands in until the other's renders
thumbs: ui.TextureCache,
history: JumpHistory,
find: Find,
/// Pending zoom label update, see `updateZoomLabel`
zoom_label_idle: c.guint = 0,
/// Lists the annotations and links that pages on screen were drawn without
page_info_idle: c.guint = 0,
/// Where the primary-button drag began (widget px)
press_x: f64 = 0.0,
press_y: f64 = 0.0,
context_link_uri: ?[:0]u8 = null,
context_annot: ?Document.AnnotRef = null,
/// Where on a page the context menu was opened, for a note put there
context_point: ?struct { page: usize, at: PointPt } = null,
/// Where the page's menu was opened, on a PDF, for a bookmark
bookmark_point: ?struct { page: usize, y_pt: f32 } = null,
/// The page whose thumbnail the sidebar's menu was opened on
context_page: usize = 0,
/// The page Crop Margins was asked about
crop_page: usize = 0,
/// The open Properties dialog, closed with the document it shows (a weak pointer)
properties_dialog: ?*c.GtkWindow = null,
completed_scratch: std.ArrayList(CompletedRender) = .empty,

surface_scale: f64 = 1.0,
chrome_visible: bool = true,
dark_mode: bool = false,
/// Every link is outlined, to see where a click goes somewhere
show_links: bool = false,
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
/// The outline's headings by scroll position, for layout `chapter_marks_gen`
chapter_marks: std.ArrayList(ChapterMark) = .empty,
chapter_marks_gen: ?u32 = null,

// Gesture & pointer tracking
pointer_x: f64 = 0.0,
pointer_y: f64 = 0.0,
pinch_start_zoom: f64 = 1.0,
drag_start_scroll_x: f64 = 0.0,
drag_start_scroll_y: f64 = 0.0,
/// The page is being moved with the middle button
panning: bool = false,

pub fn create(allocator: Allocator, io: Io, app: *c.AdwApplication) !*Window {
    const self = try allocator.create(Window);
    errdefer allocator.destroy(self);

    const win_widget = c.adw_application_window_new(cast(*c.GtkApplication, app));
    const win: *c.AdwApplicationWindow = cast(*c.AdwApplicationWindow, win_widget);
    c.gtk_window_set_default_size(cast(*c.GtkWindow, win), 1100, 820);
    c.gtk_window_set_title(cast(*c.GtkWindow, win), "Trapezist");

    const toast_overlay: *c.AdwToastOverlay = cast(*c.AdwToastOverlay, c.adw_toast_overlay_new());
    const split_view: *c.AdwOverlaySplitView = cast(*c.AdwOverlaySplitView, c.adw_overlay_split_view_new());

    const sidebar = try Sidebar.create(allocator, &self.thumbs, &onSidebarEvent, self);
    errdefer sidebar.deinit();
    c.adw_overlay_split_view_set_sidebar(split_view, sidebar.root);

    const toolbar_view: *c.AdwToolbarView = cast(*c.AdwToolbarView, c.adw_toolbar_view_new());
    c.adw_toolbar_view_set_top_bar_style(toolbar_view, c.ADW_TOOLBAR_RAISED);
    const header_bar: *c.AdwHeaderBar = cast(*c.AdwHeaderBar, c.adw_header_bar_new());
    const window_title: *c.AdwWindowTitle = cast(*c.AdwWindowTitle, c.adw_window_title_new("Trapezist", ""));
    c.adw_header_bar_set_title_widget(header_bar, cast(*c.GtkWidget, window_title));

    // Left header controls: Sidebar toggle (Open is in the main menu)
    const sidebar_btn = ui.iconButton("sidebar-show-symbolic", "Toggle Sidebar (Ctrl+B / Tab)", &.{});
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

    const annot_bar = try Annotator.Bar.create(&onAnnotBarEvent, self);
    errdefer annot_bar.destroy();
    c.gtk_widget_set_visible(cast(*c.GtkWidget, annot_bar.toggle), 0);
    c.adw_header_bar_pack_end(header_bar, cast(*c.GtkWidget, annot_bar.toggle));
    // Organizing pages, a way back in Annotate's place, as Escape and Enter are
    const organize_done = c.gtk_button_new_with_mnemonic("_Done");
    c.gtk_widget_add_css_class(organize_done, "suggested-action");
    c.gtk_widget_set_tooltip_text(organize_done, "Back to Reading (Escape)");
    c.gtk_widget_set_visible(organize_done, 0);
    c.adw_header_bar_pack_end(header_bar, organize_done);

    c.adw_toolbar_view_add_top_bar(toolbar_view, cast(*c.GtkWidget, header_bar));
    // The annotation tools, under the header bar while annotating
    c.adw_toolbar_view_add_top_bar(toolbar_view, annot_bar.widget());
    c.adw_toolbar_view_set_bottom_bar_style(toolbar_view, c.ADW_TOOLBAR_RAISED);

    const main_menu_btn = menus.primaryMenuButton(win, Window, self, executeAction);
    c.adw_header_bar_pack_end(sidebar.header, main_menu_btn);

    // Narrow windows drop the controls the menu and keys also offer, so everything fits
    // down to Adwaita's 360px minimum
    const narrow = dialogs.setupAdaptiveLayout(win, split_view, &.{
        // The docked sidebar (260px at least) plus the full header (about 370px)
        .{ .max_width_sp = 680.0 },
        .{ .max_width_sp = 500.0, .hide = &.{cast(*c.GtkWidget, page_box)} },
    });

    // Floating zoom buttons over the page, bottom right, styled in App.zig
    const zoom_col: *c.GtkBox = cast(*c.GtkBox, c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 8));
    c.gtk_widget_set_halign(cast(*c.GtkWidget, zoom_col), c.GTK_ALIGN_END);
    const floating_classes: []const [*:0]const u8 = &.{ "circular", "tpz-floating" };
    const zoom_btn_w = ui.iconButton("zoom-fit-best-symbolic", "Fit Page (s / a / 0)", floating_classes);
    const zoom_button: *c.GtkButton = cast(*c.GtkButton, zoom_btn_w);
    const zoom_in_btn = ui.iconButton("zoom-in-symbolic", "Zoom In (+)", floating_classes);
    const zoom_out_btn = ui.iconButton("zoom-out-symbolic", "Zoom Out (-)", floating_classes);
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
        .annot_bar = annot_bar,
        .doc_menu_btn = doc_menu_btn,
        .organize_done = organize_done,
        .sidebar = sidebar,
        .page_grid = page_grid,
        .layout = Layout.init(allocator),
        .cache = ui.TextureCache.init(allocator, DEFAULT_CACHE_BYTES),
        .thumbs = ui.TextureCache.init(allocator, THUMB_CACHE_BYTES),
        .history = JumpHistory.init(allocator),
        .find = Find.init(allocator),
    };
    self.find.connect();
    self.sidebar.layers.on_change = &onLayersChanged;
    self.sidebar.layers.userdata = self;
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
    connect(annot_bar.toggle, "toggled", &onAnnotToggleChanged, self);
    connect(organize_done, "clicked", &onOrganizeDone, self);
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

    // Single-key shortcuts are skipped when an editable entry has focus
    ui.onKey(win, false, &onKeyPressed, self);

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

    // Touchpad pinch to zoom
    const zoom_gesture: *c.GtkGesture = c.gtk_gesture_zoom_new().?;
    connect(zoom_gesture, "begin", &onPinchBegin, self);
    connect(zoom_gesture, "scale-changed", &onPinchScaleChanged, self);
    c.gtk_widget_add_controller(canvas, cast(*c.GtkEventController, zoom_gesture));

    // Any button: 1 follows links and focuses the canvas, 8 and 9 go back and forward
    const click_gesture = ui.onClick(canvas, 0, &onCanvasClick, self);

    // Primary-button drag for text selection
    const select_drag = ui.onDrag(canvas, 1, &onSelectDragBegin, &onSelectDragUpdate, &onSelectDragEnd, self);
    // Grouped, so a press the drag claims still counts towards double clicks
    c.gtk_gesture_group(click_gesture, select_drag);

    // Images drag out of the document, to a folder or another app
    const image_drag: *c.GtkDragSource = c.gtk_drag_source_new().?;
    c.gtk_drag_source_set_actions(image_drag, c.GDK_ACTION_COPY);
    connect(image_drag, "prepare", &ImageActions.onDragPrepare, self);
    c.gtk_widget_add_controller(canvas, cast(*c.GtkEventController, image_drag));

    // Middle-click drag-to-pan gesture
    _ = ui.onDrag(canvas, 2, &onDragBegin, &onDragUpdate, &onDragEnd, self);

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
    new_doc.on_change = .{ .context = self, .func = onDocChanged };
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

    // Books set their own text instead
    const pdf = new_doc.isPdf();
    if (!pdf) c.gtk_toggle_button_set_active(self.annot_bar.toggle, 0);
    c.gtk_widget_set_visible(cast(*c.GtkWidget, self.annot_bar.toggle), 1);
    c.gtk_widget_set_sensitive(cast(*c.GtkWidget, self.annot_bar.toggle), @intFromBool(pdf));
    menus.enablePdfOnly(self.window, pdf);
    menus.showBookFont(self.doc_menu_btn, new_doc.isReflowable());
    menus.setToggle(self.window, "organize-pages", false, pdf);
    ui.setActionEnabled(cast(*c.GActionMap, self.window), "remove-password", pdf and new_doc.isEncrypted());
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
    // It writes this document's pages
    self.tools.exporting.stop(update_ui);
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
    self.annotator.reset(update_ui);
    if (update_ui) {
        self.chapter = null;
        c.adw_window_title_set_subtitle(self.window_title, "");
        self.annot_bar.setDirty(false);
        self.annot_bar.setUndoRedo(false, false);
    }
    self.selection.clear(self.allocator);
    self.find.clear(update_ui);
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
    self.thumbs.clear();
    self.layout.clear();
    if (self.doc) |d| {
        d.deinit();
        self.doc = null;
    }
}

/// Only PDFs are changed: EPUB, XPS and comic books are read only
fn hasPdf(self: *const Window) bool {
    const doc = self.doc orelse return false;
    return doc.isPdf();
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

/// Toast why the last change to the document failed, as MuPDF told, else `fallback`
pub fn showDocError(self: *Window, fallback: []const u8) void {
    const doc = self.doc orelse return self.showToast(fallback);
    const msg = doc.lastError();
    self.showToast(if (msg.len > 0) msg else fallback);
    doc.clearError();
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

/// Show or hide the header bar, the annotation tools and the floating buttons
pub fn setChromeVisible(self: *Window, visible: bool) void {
    self.chrome_visible = visible;
    c.adw_toolbar_view_set_reveal_top_bars(self.toolbar_view, @intFromBool(visible));
    c.adw_toolbar_view_set_reveal_bottom_bars(self.toolbar_view, @intFromBool(visible));
    c.gtk_widget_set_visible(self.floating, @intFromBool(visible));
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

const ChapterMark = struct { y: f64, outline_index: usize };

/// The outline's headings sorted by scroll position, and of those on the same line the
/// later, deeper one last: outlines are mostly in reading order, but not always
fn chapterMarks(self: *Window) []const ChapterMark {
    if (self.chapter_marks_gen == self.layout.generation) return self.chapter_marks.items;
    self.chapter_marks_gen = self.layout.generation;
    self.chapter_marks.clearRetainingCapacity();
    const doc = self.doc orelse return &.{};
    for (doc.getOutline(), 0..) |item, i| {
        const page = item.page orelse continue;
        if (page >= self.layout.pageCount()) continue;
        const y = self.layout.pagePointScrollY(page, item.y_pt);
        self.chapter_marks.append(self.allocator, .{ .y = y, .outline_index = i }) catch break;
    }
    // Stable: equal lines keep outline order
    std.mem.sort(ChapterMark, self.chapter_marks.items, {}, struct {
        fn lessThan(_: void, a: ChapterMark, b: ChapterMark) bool {
            return a.y < b.y;
        }
    }.lessThan);
    return self.chapter_marks.items;
}

/// After the bookmarks changed: list them again, and the chapter being read
fn outlineChanged(self: *Window) void {
    self.sidebar.outlineChanged();
    self.chapter_marks_gen = null;
    self.chapter = null;
    self.updateChapter(self.scrollPos().y);
    self.updateWindowTitle();
}

/// Follow the outline: the chapter is the last heading that has reached the top third
/// of the view
fn updateChapter(self: *Window, scroll_y: f64) void {
    if (self.doc == null or self.layout.pageCount() == 0) return;
    const reading_y = scroll_y + self.layout.viewport_height / 3.0;
    const marks = self.chapterMarks();
    const above = std.sort.partitionPoint(ChapterMark, marks, reading_y, struct {
        fn reached(line: f64, m: ChapterMark) bool {
            return m.y <= line;
        }
    }.reached);
    const found: ?usize = if (above == 0) null else marks[above - 1].outline_index;
    if (found == self.chapter) return;
    self.chapter = found;
    self.updateWindowTitle();
    self.sidebar.followChapter(found);
}

fn updatePageIndicator(self: *Window, scroll_y: f64) void {
    if (self.layout.pageCount() == 0) return;
    const cur = self.layout.currentPage(scroll_y, self.layout.viewport_height);
    if (cur == self.last_reported_page) return;
    self.last_reported_page = cur;
    self.sidebar.setActivePage(cur);

    // Papers' "iv (4 of 120)": the printed label to edit, the page number beside it
    const doc = self.doc orelse return;
    var buf: [24]u8 = undefined;
    c.gtk_editable_set_text(cast(*c.GtkEditable, self.page_entry), ui.pageLabel(doc, cur, &buf).ptr);
    if (!doc.hasPageLabels()) return;
    var total_buf: [48]u8 = undefined;
    const total = std.mem.printSentinel(&total_buf, "({d} of {d})", .{ cur + 1, self.layout.pageCount() }, 0) catch return;
    c.gtk_label_set_text(self.page_total_label, total.ptr);
}

/// Zoom keeping the middle of the view where it is
fn zoomAtCenter(self: *Window, new_mode: ZoomMode, manual_zoom: f64) void {
    self.applyZoom(new_mode, manual_zoom, self.layout.viewport_width * 0.5, self.layout.viewport_height * 0.5);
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

    r.beginQueue(.view);
    defer r.endQueue(.view);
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
    if (record_history) self.history.push(.{ .x = scroll.x, .y = scroll.y });
    const y = if (y_pt > 0.0)
        self.layout.pagePointScrollY(page_index, y_pt)
    else
        self.layout.pageTopScrollY(page_index);
    // set_scroll emits on_scroll, which schedules the newly visible renders
    self.scrollToView(scroll.x, y, page_index);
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
    const hit = self.hitTestViewport(vx, vy) orelse return null;
    return if (self.imageAt(hit)) hit else null;
}

fn imageAt(self: *Window, hit: Layout.HitResult) bool {
    const doc = self.doc orelse return false;
    return doc.imageAt(hit.page_index, hit.x_pt, hit.y_pt);
}

/// Whether a drag from this viewport point would select text
pub fn textAtViewport(self: *Window, vx: f64, vy: f64) bool {
    return self.textHitAt(vx, vy) != null;
}

/// The page point at viewport point (vx, vy), if there is text there
fn textHitAt(self: *Window, vx: f64, vy: f64) ?Layout.HitResult {
    const hit = self.hitTestViewport(vx, vy) orelse return null;
    return if (self.textAt(hit)) hit else null;
}

fn textAt(self: *Window, hit: Layout.HitResult) bool {
    const doc = self.doc orelse return false;
    return doc.textAt(hit.page_index, hit.x_pt, hit.y_pt);
}

fn linkAtViewport(self: *Window, vx: f64, vy: f64) ?PageLink {
    return self.linkAt(self.hitTestViewport(vx, vy) orelse return null);
}

fn linkAt(self: *Window, hit: Layout.HitResult) ?PageLink {
    const doc = self.doc orelse return null;
    for (doc.getPageLinks(hit.page_index)) |lnk| {
        if (lnk.rect.contains(hit.x_pt, hit.y_pt, 0.0)) return lnk;
    }
    return null;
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
    if (self.renderer) |r| r.dropQueued();
    self.scheduleAllRenders();
}

/// Apply a layout change (zoom, rotation, page mode): resize the canvas, move to
/// `(scroll_x, scroll_y)` and re-render. Queued work is dropped before the scroll
/// so the scroll-triggered scheduling already targets the new layout.
fn relayout(self: *Window, scroll_x: f64, scroll_y: f64) void {
    if (self.renderer) |r| r.dropQueued();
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
pub fn scrollToView(self: *Window, x: f64, y: f64, page: ?usize) void {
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

/// Render `pages` again in the main view only, for a change nothing else shows, such as
/// an annotation hidden while it is dragged or typed in
pub fn rerenderPages(self: *Window, pages: []const usize) void {
    if (self.renderer) |r| r.invalidateContent();
    for (pages) |p| self.cache.invalidatePage(p);
    self.restartRenders();
}

pub fn invalidateAndRerenderPage(self: *Window, page_index: usize) void {
    self.invalidateAndRerenderPages(&.{page_index});
}

fn invalidateAndRerenderPages(self: *Window, pages: []const usize) void {
    for (pages) |p| {
        self.thumbs.invalidatePage(p);
        self.sidebar.refreshPageAnnotations(p);
    }
    self.rerenderPages(pages);
}

/// Show any change to the document, wherever it was made: on the pages, in the sidebar,
/// thumbnails and page grid, and in the unsaved mark and the toolbar
fn onDocChanged(context: *anyopaque, change: Document.Change) void {
    const self: *Window = cast(*Window, context);
    const doc = self.doc orelse return;
    switch (change) {
        .pages => |pages| self.invalidateAndRerenderPages(pages),
        .all_pages => self.invalidateAndRerenderAll(),
        .layout => self.pagesChanged(),
        .metadata => {},
        .outline => self.outlineChanged(),
    }
    self.session.setDirty(doc.hasUnsavedChanges());
    self.annotator.syncBar();
}

/// After the document's pages changed (their number, order, sizes or rotation), and
/// `doc` with them: lay them out again, staying on the same page number as far as it
/// still exists, and drop everything kept by page (renders, search, selection, jumps)
fn pagesChanged(self: *Window) void {
    const doc = self.doc orelse return;
    const keep_page = self.currentPage();
    self.layout.setPages(doc.page_sizes) catch {
        self.showToast("Out of memory laying out the pages");
        return;
    };
    if (self.renderer) |r| r.invalidateContent();
    // The pages' renders go with them, shown until rendered again
    self.cache.remapPages(doc.render_map);
    self.thumbs.remapPages(doc.render_map);
    self.annotator.reset(true);
    self.context_annot = null;
    self.images.clear();
    self.selection.clear(self.allocator);
    self.find.clear(true);
    self.history.clear();
    self.chapter = null;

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
}

fn showPageTotal(self: *Window, count: usize) void {
    var buf: [32]u8 = undefined;
    const text = std.mem.printSentinel(&buf, "/ {d}", .{count}, 0) catch "/ ?";
    c.gtk_label_set_text(self.page_total_label, text.ptr);
}

/// Organize Pages is shown in place of the page view
fn organizing(self: *const Window) bool {
    return self.page_grid.shown;
}

/// Show Organize Pages in place of the page view, on `page`
fn enterOrganize(self: *Window, page: usize) void {
    self.annotator.finishPending();
    c.gtk_toggle_button_set_active(self.annot_bar.toggle, 0);
    c.gtk_widget_set_visible(cast(*c.GtkWidget, self.annot_bar.toggle), 0);
    if (self.find.active) self.find.leave(false);
    menus.setToggle(self.window, "organize-pages", true, true);
    c.gtk_stack_set_visible_child_name(self.stack, "organize");
    c.gtk_widget_set_visible(self.organize_done, 1);
    self.page_grid.open(page);
    self.annotator.updateUndoRedoState();
}

/// Back to the page view, at `page`, or where it was with null
pub fn leaveOrganize(self: *Window, page: ?usize) void {
    if (!self.organizing()) return;
    self.page_grid.close();
    c.gtk_widget_set_visible(self.organize_done, 0);
    menus.setToggle(self.window, "organize-pages", false, if (self.doc) |d| d.isPdf() else false);
    c.gtk_widget_set_visible(cast(*c.GtkWidget, self.annot_bar.toggle), @intFromBool(self.doc != null));
    if (self.doc == null) return;
    c.gtk_stack_set_visible_child_name(self.stack, "viewer");
    // The page view was not rendered while hidden
    if (page) |p| self.jumpToPage(p) else self.scheduleVisibleRenders();
    _ = c.gtk_widget_grab_focus(self.canvas);
}

fn onOrganizeDone(_: *c.GtkButton, userdata: ?*anyopaque) callconv(.c) void {
    cast(*Window, userdata orelse return).leaveOrganize(null);
}

fn onLayersChanged(userdata: ?*anyopaque) void {
    cast(*Window, userdata orelse return).invalidateAndRerenderAll();
}

/// After a change that may touch any page, as undoing an edit MuPDF can't place
fn invalidateAndRerenderAll(self: *Window) void {
    if (self.renderer) |r| r.invalidateContent();
    self.cache.invalidateAll();
    self.thumbs.invalidateAll();
    self.restartRenders();
    self.sidebar.refreshAnnotations();
}

pub fn updateCanvasCursor(self: *Window) void {
    const cursor_name: ?[*:0]const u8 = if (self.panning) "grabbing" else if (self.annotator.hover_handle) |h| switch (h) {
        .corner => |i| if (i % 2 == 0) "nwse-resize" else "nesw-resize",
        .edge => |i| if (i % 2 == 0) "ns-resize" else "ew-resize",
        .rotate => "tpz-rotate",
        .delete => "pointer",
    } else if (self.hover == .movable) "all-resize" else switch (self.annotator.tool) {
        .select => switch (self.hover) {
            .clickable => "pointer",
            .text => "text",
            // Images can be dragged out
            .image => "grab",
            .none, .movable => null,
        },
        .freetext => if (self.hover == .clickable) "pointer" else "text",
        .edit_text => if (self.hover == .text) "text" else null,
        .highlight, .caret => "text",
        .ink, .image, .note, .shape => "crosshair",
        // Text is marked as it is selected, anything else with a box
        .redact => if (self.hover == .text) "text" else "crosshair",
    };
    ui.setCursor(self.canvas, cursor_name);
}

fn copySelectionToClipboard(self: *Window) void {
    const doc = self.doc orelse return;
    const text = self.selection.text(self.allocator, doc) orelse return;
    defer self.allocator.free(text);
    ui.setClipboardText(self.canvas, text.ptr);
    self.showToast("Copied to clipboard");
}

/// `v` (CSS px) moved to the nearest device-pixel boundary at `scale`
fn snapToPixel(v: f32, scale: f32) f32 {
    return @round(v * scale) / scale;
}

fn executeAction(self: *Window, action: keymap.Action) void {
    const vh = self.layout.viewport_height;

    if (action.pdfOnly() and !self.hasPdf()) return;
    // Organizing pages, the page view's own actions are the grid's or none
    if (self.organizing()) {
        if (!action.inOrganize()) return;
        switch (action) {
            .zoom_in => return self.page_grid.zoom(ZOOM_STEP_FACTOR),
            .zoom_out => return self.page_grid.zoom(1.0 / ZOOM_STEP_FACTOR),
            .zoom_reset, .zoom_fit_width, .zoom_fit_page => return self.page_grid.zoom(null),
            .rotate_cw => return self.page_grid.rotateSelection(90),
            .rotate_ccw => return self.page_grid.rotateSelection(-90),
            else => {},
        }
    }
    switch (action) {
        .none => {},
        .organize_pages => if (self.organizing()) self.leaveOrganize(null) else self.enterOrganize(self.currentPage()),
        .page_rotate_cw => self.rotateContextPage(90),
        .page_rotate_ccw => self.rotateContextPage(-90),
        .page_delete => self.deleteContextPage(),
        .page_extract => if (self.doc != null) self.tools.extractPages(&.{self.context_page}),
        .page_insert_file => if (self.doc != null) self.page_grid.chooseFileToInsert(self.context_page + 1),
        .page_crop => self.showCrop(self.context_page),
        .crop_pages => self.showCrop(self.currentPage()),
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
            if (self.find.hasMatches()) return self.find.step(1);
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
        .zoom_in => self.zoomAtCenter(.manual, self.layout.zoom * ZOOM_STEP_FACTOR),
        .zoom_out => self.zoomAtCenter(.manual, self.layout.zoom / ZOOM_STEP_FACTOR),
        .zoom_reset => self.zoomAtCenter(.manual, 1.0),
        .zoom_fit_width => self.zoomAtCenter(.fit_width, self.layout.zoom),
        .zoom_fit_page => self.zoomAtCenter(.fit_page, self.layout.zoom),
        .open_file => self.session.showOpenDialog(),
        .save_file => self.session.save(),
        .save_file_as => self.session.saveAs(),
        .compress_document => self.tools.compress(),
        .flatten_document => self.tools.flatten(),
        .repair_document => self.tools.repair(),
        .export_document => self.tools.exportDocument(),
        .protect_document => self.tools.protect(),
        .unprotect_document => self.tools.removePassword(),
        .print_document => self.printDocument(),
        .toggle_annotate => {
            self.setChromeVisible(true);
            // The "toggled" handler reveals the bar and resets the tool
            const active = c.gtk_toggle_button_get_active(self.annot_bar.toggle) != 0;
            c.gtk_toggle_button_set_active(self.annot_bar.toggle, @intFromBool(!active));
        },
        .undo => self.annotator.undo(),
        .redo => self.annotator.redo(),
        .open_search => self.find.enter(),
        .search_next => self.find.step(1),
        .search_prev => self.find.step(-1),
        // The selected text, else the selected annotation
        .copy_selection => if (!self.selection.isEmpty()) {
            self.copySelectionToClipboard();
        } else if (self.annotator.selected) |ref| {
            if (self.annotator.copy(ref)) self.showToast("Copied annotation");
        },
        .cut => if (self.annotator.selected) |ref| self.annotator.cut(ref),
        .paste => self.annotator.paste(.{ self.pointer_x, self.pointer_y }),
        .paste_in_place => self.annotator.paste(null),
        .copy_annot => if (self.context_annot) |ref| {
            if (self.annotator.copy(ref)) self.showToast("Copied annotation");
        },
        .cut_annot => if (self.context_annot) |ref| {
            self.context_annot = null;
            self.annotator.cut(ref);
        },
        .focus_page_entry => {
            self.setChromeVisible(true);
            _ = c.gtk_widget_grab_focus(cast(*c.GtkWidget, self.page_entry));
            c.gtk_editable_select_region(cast(*c.GtkEditable, self.page_entry), 0, -1);
        },
        .toggle_fullscreen => {
            const win = cast(*c.GtkWindow, self.window);
            if (c.gtk_window_is_fullscreen(win) != 0) c.gtk_window_unfullscreen(win) else c.gtk_window_fullscreen(win);
        },
        .toggle_chrome => self.setChromeVisible(!self.chrome_visible),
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
        .toggle_link_highlights => {
            self.show_links = !self.show_links;
            menus.setToggle(self.window, "highlight-links", self.show_links, true);
            Canvas.queueDraw(self.canvas);
        },
        .toggle_dual_page => self.changePageLayout("dual", "Dual-page view", "Single-page view"),
        .toggle_continuous => self.changePageLayout("continuous", "Continuous scrolling", "One page at a time"),
        .toggle_odd_left => self.changePageLayout("odd_left", "Odd pages on the left", "Odd pages on the right"),
        .toggle_rtl => self.changePageLayout("rtl", "Right to left", "Left to right"),
        .rotate_cw => self.rotatePages(90),
        .rotate_ccw => self.rotatePages(-90),
        .history_back, .history_forward => {
            const pos = self.scrollPos();
            const here: JumpHistory.ScrollPos = .{ .x = pos.x, .y = pos.y };
            const dest = if (action == .history_back) self.history.goBack(here) else self.history.goForward(here);
            if (dest) |d| self.scrollToView(d.x, d.y, null);
        },
        .quit => c.gtk_window_close(cast(*c.GtkWindow, self.window)),
        .highlight_selection => self.annotator.highlightSelection(),
        .redact_selection => self.annotator.redactSelection(),
        .edit_annot => if (self.context_annot) |ref| self.annotator.editAnnot(ref),
        .add_note => if (self.context_point) |p| self.annotator.addNote(p.page, p.at),
        .add_bookmark => self.bookmarks.addAtView(),
        .add_bookmark_here => if (self.bookmark_point) |p| self.bookmarks.add(p.page, p.y_pt),
        .rename_bookmark, .move_bookmark_up, .move_bookmark_down, .indent_bookmark, .outdent_bookmark, .delete_bookmark => self.bookmarks.run(action),
        .manage_signatures => signatures.showManager(self.allocator, cast(*c.GtkWidget, self.window)),
        .reply_annot => if (self.context_annot) |ref| self.annotator.showComments(ref, false, true),
        .change_image => if (self.context_annot) |ref| self.annotator.changeImage(ref),
        .delete_annot => {
            const ref = self.context_annot orelse return;
            self.context_annot = null;
            self.annotator.delete(ref);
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

fn onCanvasSnapshot(userdata: ?*anyopaque, snapshot: draw.Snapshot, width: c_int, height: c_int) void {
    const self: *Window = cast(*Window, userdata orelse return);
    const w: f32 = @floatFromInt(width);
    const h: f32 = @floatFromInt(height);

    draw.rect(snapshot, 0, 0, w, h, .{ 0.16, 0.16, 0.18, 1.0 });

    if (self.layout.pageCount() == 0) return;

    const scroll = self.scrollPos();
    const sx = scroll.x;
    const sy = scroll.y;

    const s_key = self.layout.scaleKey(self.surface_scale);
    const vis = self.layout.visibleRange(sy, @floatFromInt(height), 0);

    const matches = self.find.search.matches.items;
    var match_cursor = self.find.search.firstOnOrAfter(vis.start);

    var p = vis.start;
    while (p < vis.end) : (p += 1) {
        const rect = self.layout.page_rects[p];
        const rx: f32 = @floatCast(rect.x - sx);
        const ry: f32 = @floatCast(rect.y - sy);
        const rw: f32 = @floatCast(rect.width);
        const rh: f32 = @floatCast(rect.height);

        draw.paper(snapshot, rx, ry, rw, rh, if (self.dark_mode) .{ 0.118, 0.118, 0.133, 1.0 } else draw.white);

        const size = self.layout.pagePixelSize(p, self.surface_scale);
        const key = self.viewKey(p, s_key);
        if (!size.needsTiles()) {
            ui.drawCached(snapshot, &self.cache, key, rx, ry, rw, rh, false);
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
        if (self.show_links) if (self.doc) |doc| self.drawLinks(snapshot, doc, p, rx, ry);

        while (match_cursor < matches.len and matches[match_cursor].page_index == p) : (match_cursor += 1) {
            const m = matches[match_cursor];
            const color: draw.Color = if (self.find.search.current == match_cursor) .{ 1.0, 0.48, 0.0, 0.55 } else .{ 1.0, 0.85, 0.0, 0.35 };
            for (0..1 + m.more.len) |k| {
                const hr = self.layout.pageRectToScreen(p, rx, ry, if (k == 0) m.rect else m.more[k - 1], 2.0);
                draw.rect(snapshot, hr.x, hr.y, hr.w, hr.h, color);
            }
        }

        // Selection, or the highlight being dragged. Line boxes reach into the lines
        // above and below, so they are drawn solid and made see-through together: where
        // two overlap is no darker.
        if (self.selection.isOn(p)) {
            const color = self.annotator.selectionColor();
            c.gtk_snapshot_push_opacity(snapshot, color[3]);
            for (self.selection.rects) |r| {
                const hr = self.layout.pageRectToScreen(p, rx, ry, r, 1.0);
                draw.rect(snapshot, hr.x, hr.y, hr.w, hr.h, .{ color[0], color[1], color[2], 1.0 });
            }
            c.gtk_snapshot_pop(snapshot);
        }
        // The box an Alt+drag selects in, as it is dragged
        if (self.selection.shape == .block and self.selection.dragging and self.selection.page == p) {
            const a = self.selection.anchor;
            const b = self.selection.to;
            const box: SelectionRect = .spanning(a, b);
            const r = self.layout.pageRectToScreen(p, rx, ry, box, 0.0);
            const color = self.annotator.selectionColor();
            draw.rectOutline(snapshot, r.x, r.y, r.w, r.h, 1.0, .{ color[0], color[1], color[2], 0.9 });
        }

        self.annotator.drawPage(snapshot, p, rx, ry);
    }
    self.annotator.drawSelection(snapshot);
}

/// Tint the form fields of page `page` (drawn at rx, ry) that a click fills in, ticks or
/// picks, and outline them, as other PDF readers do
fn drawFillableFields(self: *Window, snapshot: draw.Snapshot, doc: *Document, page: usize, rx: f32, ry: f32) void {
    const fill = draw.rgba3(draw.accent, 0.12);
    const edge = draw.rgba3(draw.accent, 0.55);
    const annots = doc.cachedPageAnnots(page) orelse return self.listPageInfoLater();
    for (annots) |a| {
        if (a.annot_type != .widget or a.is_readonly) continue;
        switch (a.widget_type) {
            .text, .checkbox, .radiobutton => {},
            else => continue,
        }
        const r = self.layout.pageRectToScreen(page, rx, ry, a.rect, 0.0);
        draw.rect(snapshot, r.x, r.y, r.w, r.h, fill);
        draw.border(snapshot, r.x, r.y, r.w, r.h, 1.0, edge);
    }
}

/// Outline the links of page `page` (drawn at rx, ry)
fn drawLinks(self: *Window, snapshot: draw.Snapshot, doc: *Document, page: usize, rx: f32, ry: f32) void {
    const fill = [4]f32{ 0.15, 0.64, 0.41, 0.12 };
    const edge = [4]f32{ 0.15, 0.64, 0.41, 0.7 };
    const links = doc.cachedPageLinks(page) orelse return self.listPageInfoLater();
    for (links) |lnk| {
        const r = self.layout.pageRectToScreen(page, rx, ry, lnk.rect, 0.0);
        draw.rect(snapshot, r.x, r.y, r.w, r.h, fill);
        draw.border(snapshot, r.x, r.y, r.w, r.h, 1.0, edge);
    }
}

/// List what a draw went without, MuPDF's work being too slow for a frame, and draw again
fn listPageInfoLater(self: *Window) void {
    if (self.page_info_idle == 0) self.page_info_idle = c.g_idle_add(&onPageInfoIdle, self);
}

fn onPageInfoIdle(userdata: ?*anyopaque) callconv(.c) c.gboolean {
    const self: *Window = cast(*Window, userdata orelse return c.G_SOURCE_REMOVE);
    self.page_info_idle = 0;
    const doc = self.doc orelse return c.G_SOURCE_REMOVE;
    const vis = self.layout.visibleRange(self.scrollPos().y, self.layout.viewport_height, 0);
    for (vis.start..vis.end) |p| {
        if (doc.isPdf()) _ = doc.getPageAnnots(p);
        if (self.show_links) _ = doc.getPageLinks(p);
    }
    // The pointer's page whatever it shows, for what the pointer is over
    if (self.hitTestViewport(self.pointer_x, self.pointer_y)) |at| {
        _ = doc.getPageAnnots(at.page_index);
        _ = doc.getPageLinks(at.page_index);
    }
    Canvas.queueDraw(self.canvas);
    self.readHoveredText();
    self.refreshHover();
    return c.G_SOURCE_REMOVE;
}

/// Widget rectangle of page rect `r` on page `page`, each side at least `min_size_pt`
pub fn screenRect(self: *Window, page: usize, r: SelectionRect, min_size_pt: f32) ?geometry.ViewRect {
    if (page >= self.layout.pageCount()) return null;
    const pr = self.layout.page_rects[page];
    const scroll = self.scrollPos();
    return self.layout.pageRectToScreen(page, @floatCast(pr.x - scroll.x), @floatCast(pr.y - scroll.y), r, min_size_pt);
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
    var thumbs_rendered = false;
    var view_rendered = false;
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
            .thumb, .grid => {
                self.thumbs.put(k.cache_key, t, item.pixmap.len) catch draw.unref(t);
                thumbs_rendered = true;
            },
            .view => {
                const page = k.cache_key.page_index;
                if (page >= visible.start and page < visible.end) redraw = true;
                self.cache.put(k.cache_key, t, item.pixmap.len) catch draw.unref(t);
                self.annotator.pageRendered(page);
                view_rendered = true;
            },
        } else {
            item.pixmap.deinit();
        }
    }
    if (redraw) Canvas.queueDraw(self.canvas);
    if (view_rendered) self.readHoveredText();
    if (thumbs_rendered) {
        self.sidebar.thumbnailsRendered();
        self.page_grid.thumbnailsRendered();
    }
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
    if (c.gtk_widget_get_mapped(widget) == 0 or c.gtk_widget_get_width(widget) == 0) return @intFromBool(c.G_SOURCE_CONTINUE);
    c.gtk_menu_button_popup(cast(*c.GtkMenuButton, widget));
    return c.G_SOURCE_REMOVE;
}

fn onZoomCycleClicked(_: *c.GtkButton, userdata: ?*anyopaque) callconv(.c) void {
    const self: *Window = cast(*Window, userdata orelse return);
    switch (self.layout.zoom_mode) {
        .fit_width => self.executeAction(.zoom_fit_page),
        .fit_page => self.executeAction(.zoom_reset),
        .manual => self.executeAction(.zoom_fit_width),
    }
}

fn onAnnotToggleChanged(btn: *c.GtkToggleButton, userdata: ?*anyopaque) callconv(.c) void {
    const self: *Window = cast(*Window, userdata orelse return);
    const active = c.gtk_toggle_button_get_active(btn) != 0;
    if (active and !self.hasPdf()) return c.gtk_toggle_button_set_active(btn, 0);
    self.annot_bar.setRevealed(active);
    if (!active) self.annotator.setTool(.select);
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

fn onAnnotBarEvent(userdata: ?*anyopaque, event: Annotator.Bar.Event) void {
    const self: *Window = cast(*Window, userdata orelse return);
    switch (event) {
        .tool => |tool| {
            self.annotator.setTool(tool);
            // Back to the page, so its keys (e, Esc…) work at once
            _ = c.gtk_widget_grab_focus(self.canvas);
        },
        .color => |rgb| self.annotator.setColor(rgb),
        .markup => |i| self.annotator.setMarkupKind(@fromBackingInt(i)),
        .shape => |i| self.annotator.setShapeKind(@fromBackingInt(i)),
        .font => |f| self.annotator.setFont(f.family, f.size),
        .stroke_width => |w| self.annotator.setStrokeWidth(w),
        .change_image => if (self.annotator.selected) |ref| self.annotator.changeImage(ref),
        .apply_redactions => self.annotator.applyRedactions(),
        .undo => self.executeAction(.undo),
        .redo => self.executeAction(.redo),
        .save => self.executeAction(.save_file),
    }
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
    if (doc.hasPageLabels()) if (doc.findPageLabel(txt)) |page| return page;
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
        } else if (c.gtk_widget_is_ancestor(focused, cast(*c.GtkWidget, self.sidebar.search_entry)) != 0) {
            if (keyval == keymap.Key.Escape) {
                self.find.leave(true);
                return 1;
            }
            if (keyval == keymap.Key.Return and (state & keymap.Mod.SHIFT) != 0) {
                self.find.step(-1);
                return 1;
            }
            if ((state & keymap.Mod.CONTROL) == 0) return 0;
        } else if ((focused != self.canvas and focused != self.page_grid.canvas) or c.gtk_widget_is_ancestor(focused, self.annot_bar.widget()) != 0) {
            if ((state & keymap.Mod.CONTROL) == 0) return 0;
        }
    }

    if (self.organizing()) {
        if (self.page_grid.onKey(keyval, state)) return 1;
    } else {
        if (self.annotator.onKey(keyval, state)) return 1;
        if (keyval == keymap.Key.Escape) {
            if (!self.selection.isEmpty()) {
                self.selection.clear(self.allocator);
                Canvas.queueDraw(self.canvas);
                return 1;
            }
            if (self.find.active) {
                self.find.leave(false);
                return 1;
            }
            if (self.annotator.tool != .select) {
                self.annotator.setTool(.select);
                return 1;
            }
        }
    }

    const action = keymap.mapKey(keyval, state);
    if (action == .none) return 0;
    self.executeAction(action);
    return 1;
}

fn onSidebarEvent(userdata: ?*anyopaque, event: Sidebar.Event) void {
    const self: *Window = cast(*Window, userdata orelse return);
    switch (event) {
        .jump => |e| {
            self.jumpToLocation(e.page, e.y_pt, true);
            _ = c.gtk_widget_grab_focus(self.canvas);
        },
        .select_annot => |e| {
            self.jumpToLocation(e.page, e.y_pt, true);
            // Selected as a click on it with the Select tool would, to move, restyle or delete it
            if (self.annotator.tool != .select) self.annotator.setTool(.select);
            self.annotator.finishPending();
            self.annotator.select(.{ .page_index = e.page, .obj_num = e.obj_num });
            _ = c.gtk_widget_grab_focus(self.canvas);
        },
        .annot_menu => |e| {
            self.context_annot = .{ .page_index = e.page, .obj_num = e.obj_num };
            self.pointer_x = self.layout.viewport_width * 0.5;
            self.pointer_y = 140.0;
            self.jumpToLocation(e.page, e.y_pt, false);
            menus.showAnnotListContextMenu(e.widget, self.sidebar.root, e.x, e.y, e.annot_type.kind());
        },
        .page_menu => |e| {
            const doc = self.doc orelse return;
            if (!doc.isPdf()) return;
            self.context_page = e.page;
            menus.showThumbContextMenu(self.window, e.widget, e.x, e.y, doc.pageCount() > 1);
        },
        .bookmark_menu => |e| self.bookmarks.showMenu(e.index, e.widget, e.x, e.y),
        .bookmark_key => |e| switch (e.key) {
            .rename => self.bookmarks.rename(e.index),
            .delete => self.bookmarks.edit(e.index, .remove),
        },
        .search_result => |index| self.find.select(index),
        .search_options => self.find.perform(),
    }
}

/// Crop Margins, about page `page`
fn showCrop(self: *Window, page: usize) void {
    const doc = self.doc orelse return;
    if (page >= doc.pageCount()) return;
    self.annotator.finishPending();
    self.crop_page = page;
    crop.show(self.allocator, cast(*c.GtkWidget, self.window), page, doc.pageCount(), Window, self, onCropChosen);
}

fn onCropChosen(self: *Window, opts: crop.Options) void {
    const doc = self.doc orelse return;
    var one = [_]usize{self.crop_page};
    const pages: []const usize = if (opts.every_page) blk: {
        const all = self.allocator.alloc(usize, doc.pageCount()) catch return;
        for (all, 0..) |*p, i| p.* = i;
        break :blk all;
    } else &one;
    defer if (opts.every_page) self.allocator.free(pages);
    doc.cropPages(pages, opts.crop) catch return self.showDocError("Couldn't crop the pages");
}

fn rotateContextPage(self: *Window, degrees: i32) void {
    const doc = self.doc orelse return;
    if (self.context_page >= doc.pageCount()) return;
    self.annotator.finishPending();
    self.page_grid.rotatePages(&.{self.context_page}, degrees);
}

fn deleteContextPage(self: *Window) void {
    const doc = self.doc orelse return;
    if (self.context_page >= doc.pageCount()) return;
    self.annotator.finishPending();
    if (!self.page_grid.deletePages(&.{self.context_page})) return;
    // With no Undo button in sight (the grid and the annotation bar have one), a deleted
    // page can be brought back from a toast
    const editing = c.gtk_toggle_button_get_active(self.annot_bar.toggle) != 0;
    if (!self.organizing() and !editing) {
        var buf: [64]u8 = undefined;
        const msg = std.fmt.bufPrintSentinel(&buf, "Page {d} deleted", .{self.context_page + 1}, 0) catch "Page deleted";
        const toast = c.adw_toast_new(msg.ptr);
        c.adw_toast_set_button_label(toast, "_Undo");
        c.adw_toast_set_action_name(toast, "win.undo");
        c.adw_toast_overlay_add_toast(self.toast_overlay, toast);
    }
}

fn onPointerMotion(_: *c.GtkEventControllerMotion, x: f64, y: f64, userdata: ?*anyopaque) callconv(.c) void {
    const self: *Window = cast(*Window, userdata orelse return);
    self.pointer_x = x;
    self.pointer_y = y;

    // Mid-drag, the cursor stays what it was when the drag began
    if (self.annotator.pointerMoved(x, y) == .dragging) return;
    self.refreshHover();
}

/// Set the cursor for what the pointer is over
fn refreshHover(self: *Window) void {
    const hover = if (self.hitTestViewport(self.pointer_x, self.pointer_y)) |at| self.hoverAt(at) else .none;
    if (hover != self.hover) {
        self.hover = hover;
        self.updateCanvasCursor();
    }
}

/// What the pointer at page point `at` would act on, with the current tool. Only what is
/// read of the page already is looked at, as MuPDF may be busy rendering: the rest is
/// read when idle, and the pointer looked at again.
fn hoverAt(self: *Window, at: Layout.HitResult) Hover {
    const doc = self.doc orelse return .none;
    if (doc.cachedPageAnnots(at.page_index) == null or doc.cachedPageLinks(at.page_index) == null) {
        self.listPageInfoLater();
        return self.hover;
    }
    // Text is read once the page is drawn
    const content = doc.cachedContentAt(at.page_index, at.x_pt, at.y_pt) orelse .none;
    const annot = self.annotator.annotAt(at, false);
    const free_text = if (annot) |a| a.annot.annot_type == .free_text else false;
    // What a tool just made moves, as with Select
    const moves = if (annot) |a| a.annot.annot_type.can(.move) and self.annotator.isSelected(a.ref()) else false;
    return switch (self.annotator.tool) {
        .select => if (annot) |hit|
            (if (hit.annot.annot_type.can(.move)) .movable else .clickable)
        else if (self.linkAt(at) != null) .clickable else switch (content) {
            .text => .text,
            .image => .image,
            .none => .none,
        },
        .freetext => if (free_text) .clickable else .none,
        // Text added earlier, and the document's own lines
        .edit_text => if (free_text or content == .text) .text else .none,
        .redact => if (content == .text) .text else .none,
        else => if (moves) .movable else .none,
    };
}

/// Read the text of the page under the pointer, if it is drawn, and look at what the
/// pointer is over again
fn readHoveredText(self: *Window) void {
    const doc = self.doc orelse return;
    const at = self.hitTestViewport(self.pointer_x, self.pointer_y) orelse return;
    if (doc.cachedContentAt(at.page_index, at.x_pt, at.y_pt) != null) return;
    if (doc.readTextIfDrawn(at.page_index)) self.refreshHover();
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
    if (self.annotator.preClick(button, x, y)) return;
    if (button == 3) return self.showContextMenu(x, y);
    if (button != 1) return;

    _ = c.gtk_widget_grab_focus(self.canvas);
    if (self.annotator.click(n_press, x, y)) return;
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
    var annot_kind: ?Document.AnnotType.Kind = null;
    if (self.annotator.annotAtViewport(x, y, false)) |hit| {
        self.context_annot = hit.ref();
        annot_kind = hit.annot.annot_type.kind();
    }
    const pdf = self.hasPdf();
    self.context_point = null;
    if (pdf and annot_kind == null) if (self.hitTestViewport(x, y)) |hit| {
        self.context_point = .{ .page = hit.page_index, .at = .{ .x = hit.x_pt, .y = hit.y_pt } };
    };

    self.bookmark_point = null;
    if (pdf) if (self.hitTestViewport(x, y)) |hit| {
        self.bookmark_point = .{ .page = hit.page_index, .y_pt = @floatCast(@max(0, hit.y_pt)) };
    };

    // An image under the pointer can be copied or saved, at its own size
    self.images.context = self.imageAtViewport(x, y);

    menus.showContextMenu(self.window, self.canvas, x, y, .{
        .has_selection = !self.selection.isEmpty(),
        .markup_picker = if (pdf and !self.selection.isEmpty()) Annotator.MarkupPicker.create(&self.annotator) else null,
        .has_external_link = self.context_link_uri != null,
        .annot = annot_kind,
        .can_add_note = self.context_point != null,
        .can_add_bookmark = self.bookmark_point != null,
        .signature_picker = if (self.context_point != null) Annotator.SignaturePicker.create(self.allocator, &self.annotator) else null,
        .has_image = self.images.context != null,
        .can_paste = pdf and self.annotator.canPaste(),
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
    // The page held while it moves
    self.panning = true;
    self.updateCanvasCursor();
}

fn onDragEnd(_: *c.GtkGestureDrag, _: f64, _: f64, userdata: ?*anyopaque) callconv(.c) void {
    const self: *Window = cast(*Window, userdata orelse return);
    self.panning = false;
    self.updateCanvasCursor();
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
    // Alt+drag selects the text in a box, wherever it starts: a column, or part of a table
    const mods = c.gtk_event_controller_get_current_event_state(cast(*c.GtkEventController, gesture));
    if (mods & keymap.Mod.ALT != 0) if (hit) |at| {
        _ = c.gtk_gesture_set_state(claim, c.GTK_EVENT_SEQUENCE_CLAIMED);
        self.selection.begin(at.page_index, .{ .x = at.x_pt, .y = at.y_pt }, .block);
        return;
    };
    if (self.annotator.dragBegin(start_x, start_y, hit)) {
        _ = c.gtk_gesture_set_state(claim, c.GTK_EVENT_SEQUENCE_CLAIMED);
        return;
    }
    // Text and annotations keep their drags over an image: a scanned page's text layer
    // covers it
    if (self.textAtViewport(start_x, start_y) or self.annotator.annotAtViewport(start_x, start_y, false) != null) {
        _ = c.gtk_gesture_set_state(claim, c.GTK_EVENT_SEQUENCE_CLAIMED);
    }
    const at = hit orelse {
        self.selection.clear(self.allocator);
        Canvas.queueDraw(self.canvas);
        return;
    };
    self.selection.begin(at.page_index, .{ .x = at.x_pt, .y = at.y_pt }, .flow);
}

/// The point of page `page` nearest viewport point (vx, vy)
pub fn viewportToPagePt(self: *const Window, page: usize, vx: f64, vy: f64) PointPt {
    const scroll = self.scrollPos();
    return self.layout.docToClampedPagePt(page, vx + scroll.x, vy + scroll.y);
}

fn onSelectDragUpdate(gesture: *c.GtkGestureDrag, offset_x: f64, offset_y: f64, userdata: ?*anyopaque) callconv(.c) void {
    const self: *Window = cast(*Window, userdata orelse return);
    const mods = c.gtk_event_controller_get_current_event_state(cast(*c.GtkEventController, gesture));
    if (self.annotator.dragUpdate(self.press_x, self.press_y, offset_x, offset_y, (mods & keymap.Mod.SHIFT) != 0)) return;
    const doc = self.doc orelse return;
    const page = self.selection.page orelse return;
    if (!self.selection.dragging and @abs(offset_x) < 4.0 and @abs(offset_y) < 4.0) return;
    const pt = self.viewportToPagePt(page, self.press_x + offset_x, self.press_y + offset_y);
    self.selection.extend(self.allocator, doc, pt);
    Canvas.queueDraw(self.canvas);
}

fn onSelectDragEnd(_: *c.GtkGestureDrag, _: f64, _: f64, userdata: ?*anyopaque) callconv(.c) void {
    const self: *Window = cast(*Window, userdata orelse return);
    if (self.annotator.dragEnd()) return;
    const dragged = self.selection.dragging;
    const snap = self.selection.snap;
    self.selection.dragging = false;
    self.selection.snap = .chars;
    // Without the box dragged
    if (dragged and self.selection.shape == .block) Canvas.queueDraw(self.canvas);
    if (!dragged and snap != .chars) if (self.textHitAt(self.press_x, self.press_y)) |hit| {
        self.selection.selectAround(self.allocator, self.doc.?, hit.page_index, .{ .x = hit.x_pt, .y = hit.y_pt }, snap);
        Canvas.queueDraw(self.canvas);
        return;
    };
    if (self.selection.isEmpty()) return;
    if (dragged) return self.annotator.markSelection();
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
    if (self.page_info_idle != 0) _ = c.g_source_remove(self.page_info_idle);
    self.page_info_idle = 0;
    if (self.floating_hide_timer != 0) _ = c.g_source_remove(self.floating_hide_timer);
    self.floating_hide_timer = 0;
    self.closeDocument(false);
    self.session.deinit();
    self.annot_bar.destroy();
    self.annotator.deinit(self.allocator);
    self.sidebar.deinit();
    self.page_grid.deinit();
    self.history.deinit();
    self.find.deinit();
    self.chapter_marks.deinit(self.allocator);
    self.completed_scratch.deinit(self.allocator);
    self.cache.deinit();
    self.thumbs.deinit();
    self.layout.deinit();
    self.allocator.destroy(self);
}
