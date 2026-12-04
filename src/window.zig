const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const c = @import("c");

const Document = @import("document.zig").Document;
const ExtractedImage = @import("document.zig").ExtractedImage;
const PageLink = @import("document.zig").PageLink;
const PageAnnot = @import("document.zig").PageAnnot;
const AnnotType = @import("document.zig").AnnotType;
const Matrix = @import("document.zig").Matrix;
const SearchMatch = @import("document.zig").SearchMatch;
const SelectionRect = @import("document.zig").SelectionRect;
const RenderedPixmap = @import("document.zig").RenderedPixmap;
const Layout = @import("layout.zig");
const DocumentLayout = Layout.DocumentLayout;
const ZoomMode = Layout.ZoomMode;
const PointPt = Layout.PointPt;
const Renderer = @import("renderer.zig").Renderer;
const CacheKey = @import("cache.zig").CacheKey;
const CompletedRender = @import("renderer.zig").CompletedRender;
const JumpHistory = @import("history.zig").JumpHistory;
const JumpEntry = @import("history.zig").JumpEntry;
const Sidebar = @import("sidebar.zig").Sidebar;
const Search = @import("search.zig").Search;
const InkSession = @import("ink.zig").InkSession;
const inline_text = @import("inline_text.zig");
const keymap = @import("keymap.zig");
const ui = @import("gtk_util.zig");
const draw = @import("draw.zig");
const Canvas = @import("canvas.zig");
const dialogs = @import("dialogs.zig");
const properties = @import("properties.zig");
const settings = @import("settings.zig");
const menus = @import("menus.zig");
const print = @import("print.zig");
const AnnotBar = @import("annot_bar.zig").AnnotBar;
const AnnotBarEvent = @import("annot_bar.zig").Event;
const cast = ui.cast;
const connect = ui.connect;

const DEFAULT_CACHE_BYTES: usize = 256 * 1024 * 1024;
const PREFETCH_PAGES: usize = 2;
const SCROLL_STEP_PX: f64 = 72.0;
const ZOOM_STEP_FACTOR: f64 = 1.15;
const INK_GROUP_PROXIMITY_PT: f32 = 80.0;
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
});

const AnnotTool = @import("annot_bar.zig").Tool;

/// Edits to the selected annotation that a quick repeat folds into the same undo step
const AnnotEdit = enum { move, restyle };

/// Font sizes a text annotation can be given (pt), as in the toolbar
const MIN_FONT_PT = 6.0;
const MAX_FONT_PT = 300.0;

/// How long after one edit a like one still joins its undo step
const EDIT_MERGE_US = 2_000_000;

/// The standard fonts MuPDF draws text annotations with, in the toolbar's family order
/// (Sans, Serif, Mono). It draws any other font name in Helvetica.
const FONT_NAMES = [_][]const u8{ "Helv", "TiRo", "Cour" };

/// A round button floating over the page, styled in app.zig
fn floatingButton(icon: [*:0]const u8, tip: [*:0]const u8) *c.GtkWidget {
    const btn = c.gtk_button_new_from_icon_name(icon);
    c.gtk_widget_set_tooltip_text(btn, tip);
    c.gtk_widget_add_css_class(btn, "circular");
    c.gtk_widget_add_css_class(btn, "tpz-floating");
    return btn;
}

fn fontFamilyIndex(font_name: *const [16]u8) usize {
    const name = std.mem.sliceTo(font_name, 0);
    for (FONT_NAMES, 0..) |n, i| if (std.mem.eql(u8, n, name)) return i;
    return 0;
}

fn fontNameBuf(family: usize) [16]u8 {
    const name = FONT_NAMES[if (family < FONT_NAMES.len) family else 0];
    var buf: [16]u8 = @splat(0);
    @memcpy(buf[0..name.len], name);
    return buf;
}

/// What the pointer is over: something a click acts on (a link or annotation with the Select
/// tool, text to edit with the Text tool), or an annotation that drags to move
const Hover = enum { none, clickable, movable, text, image };

/// The longest side of the picture under the pointer while dragging an image out, in px
const DRAG_ICON_PX: f32 = 160.0;

/// What a drag on a selected annotation does
const TransformKind = enum { move, resize, rotate };

/// Where on the selection a press lands: one of its corners (clockwise on screen from the
/// top-left), the middle of one of its sides (clockwise from the top), or the rotation knob
const SelectionHandle = union(enum) { corner: u2, edge: u2, rotate };

/// Selection handles' size and reach on screen (px)
const HANDLE_SIZE = 7.0;
const HANDLE_REACH = 7.0;
/// Distance of the rotation knob above the selection (px)
const ROTATE_KNOB_GAP = 22.0;
/// Room between an annotation and its selection outline (px)
const SELECTION_PAD = 3.0;

/// An annotation being moved, resized or rotated with the pointer. A picture of it follows
/// the pointer while the page is drawn without it; once applied, the picture stays where
/// it landed until the page has been drawn again with the change.
const AnnotTransform = struct {
    ref: Document.AnnotRef,
    annot_type: AnnotType,
    kind: TransformKind,
    /// The annotation's rectangle and font size when the drag began
    rect: SelectionRect,
    font_size: f32,
    /// Pointer at the start: page points to move or resize, widget pixels to rotate
    start: PointPt,
    /// Resize: the corner staying put and the one dragged (page points), and the page axes
    /// that scale: both from a corner, one from a side
    anchor: PointPt = .{ .x = 0.0, .y = 0.0 },
    corner: PointPt = .{ .x = 0.0, .y = 0.0 },
    axes: enum { both, x, y } = .both,
    dx: f32 = 0.0,
    dy: f32 = 0.0,
    sx: f32 = 1.0,
    sy: f32 = 1.0,
    /// Clockwise on screen
    angle: f32 = 0.0,
    /// Set once the pointer moved past the drag threshold
    active: bool = false,
    /// Applied, and drawn until the page shows the result
    applied: bool = false,
    texture: ?draw.Texture = null,

    /// Where the annotation's rectangle is now (page points), before any rotation
    fn currentRect(t: AnnotTransform) SelectionRect {
        return switch (t.kind) {
            .move => t.rect.offset(t.dx, t.dy),
            .resize => blk: {
                const a = t.anchor;
                const x0 = a.x + (t.rect.x0 - a.x) * t.sx;
                const x1 = a.x + (t.rect.x1 - a.x) * t.sx;
                const y0 = a.y + (t.rect.y0 - a.y) * t.sy;
                const y1 = a.y + (t.rect.y1 - a.y) * t.sy;
                break :blk .{ .x0 = @min(x0, x1), .y0 = @min(y0, y1), .x1 = @max(x0, x1), .y1 = @max(y0, y1) };
            },
            .rotate => t.rect,
        };
    }
};

const FlipDir = enum { next, prev };

/// Touchpad scrolling past a row's edge that flips to the next row, in CSS px
const FLIP_THRESHOLD_PX: f64 = 80.0;

pub const ViewerWindow = struct {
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
    /// The header shows the PDF's own title, with the file name below it
    has_doc_title: bool = false,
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
    annot_bar: *AnnotBar,
    sidebar: *Sidebar,

    doc: ?*Document = null,
    renderer: ?*Renderer = null,
    current_path: ?[:0]u8 = null,
    current_password: ?[:0]u8 = null,
    pending_pw_path: ?[:0]u8 = null,
    file_monitor: ?*dialogs.FileMonitor = null,
    layout: DocumentLayout,
    cache: ui.TextureCache,
    history: JumpHistory,
    search: Search,
    search_idle: c.guint = 0,
    /// Pending zoom label update, see `updateZoomLabel`
    zoom_label_idle: c.guint = 0,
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
    context_annot: ?struct { page_index: usize, obj_num: i32 } = null,
    /// The image under the last right-click, in page points
    context_image: ?struct { page_index: usize, x_pt: f32, y_pt: f32 } = null,
    /// The open Properties dialog, closed with the document it shows (a weak pointer)
    properties_dialog: ?*c.GtkWindow = null,
    /// Extracted for Save Image As, until saved or dropped
    pending_image: ?ExtractedImage = null,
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
    /// Form text field whose popover editor is open
    pending_field_edit: ?Document.AnnotRef = null,
    /// Text being typed directly on the page with the Text tool
    inline_text: inline_text.InlineTextEditor = .{},

    // Proximity-grouped multi-stroke Ink session
    ink: InkSession = .{},
    ink_screen_scratch: std.ArrayList(f32) = .empty,

    // Drag-to-move existing FreeText / Ink annotation in Select mode
    annot_xform: ?AnnotTransform = null,
    /// Selection handle under the pointer, for the cursor
    hover_handle: ?SelectionHandle = null,
    /// Annotation clicked with the Select tool: outlined, restyled from the toolbar, moved
    /// with the arrow keys
    selected_annot: ?Document.AnnotRef = null,
    /// The latest edit of the selected annotation, which a like one soon after joins
    last_edit: ?struct { kind: AnnotEdit, annot: Document.AnnotRef, undo: Document.UndoState, time_us: i64 } = null,

    surface_scale: f64 = 1.0,
    is_fullscreen: bool = false,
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

        // Right header controls: the document menu (rightmost) and Dark Mode. The main menu,
        // for the app, and search are in the sidebar, as in Papers and Nautilus; Ctrl+F and /
        // open it to search.
        c.adw_header_bar_pack_end(header_bar, menus.documentMenuButton());

        const dark_btn: *c.GtkWidget = c.gtk_button_new_from_icon_name("weather-clear-night-symbolic");
        c.gtk_widget_set_tooltip_text(dark_btn, "Toggle Dark Reading Mode (i)");
        c.adw_header_bar_pack_end(header_bar, dark_btn);

        c.adw_toolbar_view_add_top_bar(toolbar_view, cast(*c.GtkWidget, header_bar));

        const main_menu_btn = menus.primaryMenuButton(win, ViewerWindow, self, onMenuAction);
        c.adw_header_bar_pack_end(sidebar.header, main_menu_btn);
        const search_entry = sidebar.search_entry;

        // Narrow windows drop the controls the menu and keys also offer, so everything fits
        // down to Adwaita's 360px minimum
        dialogs.setupAdaptiveLayout(win, split_view, &.{
            // The docked sidebar (260px at least) plus the full header (about 370px)
            .{ .max_width_sp = 680.0 },
            .{ .max_width_sp = 500.0, .hide = &.{ cast(*c.GtkWidget, page_box), dark_btn } },
        });

        // Floating controls over the page, bottom right: zoom buttons above the Annotate
        // button, whose tools slide out to its left
        const zoom_col: *c.GtkBox = cast(*c.GtkBox, c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 8));
        c.gtk_widget_set_halign(cast(*c.GtkWidget, zoom_col), c.GTK_ALIGN_END);
        const zoom_btn_w = floatingButton("zoom-fit-best-symbolic", "Fit Page (s / a / 0)");
        const zoom_button: *c.GtkButton = cast(*c.GtkButton, zoom_btn_w);
        const zoom_in_btn = floatingButton("zoom-in-symbolic", "Zoom In (+)");
        const zoom_out_btn = floatingButton("zoom-out-symbolic", "Zoom Out (-)");
        c.gtk_box_append(zoom_col, zoom_btn_w);
        c.gtk_box_append(zoom_col, zoom_in_btn);
        c.gtk_box_append(zoom_col, zoom_out_btn);

        const annot_bar = try AnnotBar.create(&onAnnotBarEvent, self);
        errdefer annot_bar.destroy();
        const annot_toggle_btn = annot_bar.toggle;

        const floating: *c.GtkBox = cast(*c.GtkBox, c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 12));
        c.gtk_widget_set_halign(cast(*c.GtkWidget, floating), c.GTK_ALIGN_END);
        c.gtk_widget_set_valign(cast(*c.GtkWidget, floating), c.GTK_ALIGN_END);
        c.gtk_widget_set_margin_start(cast(*c.GtkWidget, floating), 18);
        c.gtk_widget_set_margin_end(cast(*c.GtkWidget, floating), 18);
        c.gtk_widget_set_margin_bottom(cast(*c.GtkWidget, floating), 18);
        c.gtk_box_append(floating, cast(*c.GtkWidget, zoom_col));
        c.gtk_box_append(floating, annot_bar.widget());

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
            .sidebar = sidebar,
            .layout = DocumentLayout.init(allocator),
            .cache = ui.TextureCache.init(allocator, DEFAULT_CACHE_BYTES),
            .history = JumpHistory.init(allocator),
            .search = Search.init(allocator),
        };
        sidebar.search = &self.search;
        sidebar.on_search_result = &onSearchResultChosen;
        sidebar.on_search_options = &onSearchOptionsChanged;
        self.syncLayoutToggles();
        self.layout.fit_width_padding = 0;

        // Wire button signals
        connect(empty_open_btn, "clicked", actionSignal(.open_file), self);
        connect(sidebar_btn, "clicked", actionSignal(.toggle_sidebar), self);
        connect(zoom_in_btn, "clicked", actionSignal(.zoom_in), self);
        connect(zoom_out_btn, "clicked", actionSignal(.zoom_out), self);
        connect(zoom_button, "clicked", &onZoomCycleClicked, self);
        connect(dark_btn, "clicked", actionSignal(.toggle_dark_mode), self);
        connect(annot_toggle_btn, "toggled", &onAnnotToggleChanged, self);
        connect(sidebar.search_toggle, "toggled", &onSearchToggled, self);
        connect(search_entry, "search-changed", &onSearchChanged, self);
        connect(search_entry, "activate", actionSignal(.search_next), self);
        connect(search_entry, "stop-search", &onSearchStop, self);
        connect(page_entry, "activate", &onPageEntryActivate, self);
        connect(split_view, "notify::show-sidebar", &onSplitViewShowSidebarNotify, self);
        connect(overlay_motion, "motion", &onOverlayMotion, self);
        connect(overlay_motion, "leave", &onOverlayLeave, self);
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

        // Images drag out of the document, to a folder or another app
        const image_drag: *c.GtkDragSource = c.gtk_drag_source_new().?;
        c.gtk_drag_source_set_actions(image_drag, c.GDK_ACTION_COPY);
        connect(image_drag, "prepare", &onImageDragPrepare, self);
        c.gtk_widget_add_controller(canvas, cast(*c.GtkEventController, image_drag));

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

    /// Open a local GFile; returns false if it has no local path.
    pub fn openGFile(self: *ViewerWindow, file: *c.GFile) bool {
        const path_ptr = c.g_file_get_path(file) orelse return false;
        defer c.g_free(path_ptr);
        self.openFile(std.mem.span(path_ptr));
        return true;
    }

    fn reloadCurrentFile(self: *ViewerWindow) void {
        const path = self.current_path orelse return;
        const copy = self.allocator.dupeSentinel(u8, path, 0) catch return;
        defer self.allocator.free(copy);

        const pw_copy: ?[:0]u8 = if (self.current_password) |pw|
            self.allocator.dupeSentinel(u8, pw, 0) catch null
        else
            null;
        defer if (pw_copy) |buf| self.allocator.free(buf);

        self.loadFileInternal(copy, pw_copy, true);
    }

    fn loadFileInternal(self: *ViewerWindow, path_z: [:0]const u8, password_z: ?[:0]const u8, preserve_view: bool) void {
        const prev = if (preserve_view) Canvas.getScroll(self.canvas) else Layout.ScrollPos{ .x = 0.0, .y = 0.0 };

        var err_buf: [256]u8 = @splat(0);
        const new_doc = Document.open(self.allocator, self.io, path_z, password_z, &err_buf) catch |err| {
            if (err == Document.OpenError.NeedsPassword and !preserve_view) {
                if (self.pending_pw_path) |old| self.allocator.free(old);
                if (self.allocator.dupeSentinel(u8, path_z, 0)) |buf| {
                    self.pending_pw_path = buf;
                    const body: [*:0]const u8 = if (password_z != null)
                        "Incorrect password. Please try again."
                    else
                        "This PDF is encrypted. Enter the password to unlock it.";
                    dialogs.promptPassword(cast(*c.GtkWidget, self.window), body, ViewerWindow, self, onPasswordSubmitted);
                } else |_| {}
                return;
            }
            if (!preserve_view) self.showErrorToast(&err_buf, "Failed to open PDF file");
            return;
        };

        // Tear down previous renderer & document
        self.closeDocument(true);

        self.doc = new_doc;
        self.current_path = self.allocator.dupeSentinel(u8, path_z, 0) catch null;
        self.current_password = if (password_z) |pw| self.allocator.dupeSentinel(u8, pw, 0) catch null else null;
        self.watchFile(path_z);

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

        self.updateWindowTitle();

        self.has_page_labels = new_doc.hasPageLabels();
        var total_buf: [32]u8 = undefined;
        const total_z = std.mem.printSentinel(&total_buf, "/ {d}", .{new_doc.pageCount()}, 0) catch "/ ?";
        c.gtk_label_set_text(self.page_total_label, total_z.ptr);

        c.gtk_stack_set_visible_child_name(self.stack, "viewer");
        Canvas.setVirtualSize(self.canvas, self.layout.total_width, self.layout.total_height);
        if (preserve_view) {
            self.scrollToView(prev.x, prev.y, null);
            self.showToast("Reloaded document");
        } else {
            self.scrollToView(0.0, 0.0, 0);
            // Show the floating controls for a moment, so a new document shows where they are
            self.showFloating();
            self.hideFloatingLater(2000);
        }

        self.last_reported_page = std.math.maxInt(usize);
        self.sidebar.loadDocument(new_doc, self.renderer.?, self.surface_scale);
        self.updatePageIndicator(prev.y);
        self.updateZoomLabel();
        self.scheduleVisibleRenders();
        Canvas.queueDraw(self.canvas);
        if (!preserve_view) {
            _ = c.gtk_widget_grab_focus(self.canvas);
        }
    }

    /// Watch `path` for external changes (auto-reload), replacing any previous watch.
    fn watchFile(self: *ViewerWindow, path: ?[:0]const u8) void {
        if (self.file_monitor) |fm| fm.destroy();
        self.file_monitor = if (path) |p| dialogs.FileMonitor.create(p.ptr, &onFileChangedOnDisk, self) else null;
    }

    fn closeDocument(self: *ViewerWindow, update_ui: bool) void {
        // The Properties dialog edits this document: it goes first
        if (self.properties_dialog) |dialog| c.gtk_window_close(dialog);
        self.watchFile(null);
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
        self.context_annot = null;
        self.context_image = null;
        self.dropPendingImage();
        self.pending_field_edit = null;
        self.inline_text.cancel(update_ui);
        self.ink.clear();
        self.dropAnnotTransform();
        self.selected_annot = null;
        self.last_edit = null;
        self.dirty = false;
        if (update_ui) {
            self.has_doc_title = false;
            self.has_page_labels = false;
            c.adw_window_title_set_subtitle(self.window_title, "");
            self.annot_bar.setDirty(false);
            self.annot_bar.setUndoRedo(false, false);
        }
        self.clearSelection();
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

    fn scrollPos(self: *const ViewerWindow) Layout.ScrollPos {
        return Canvas.getScroll(self.canvas);
    }

    /// Page closest to the vertical center of the viewport.
    fn currentPage(self: *const ViewerWindow) usize {
        return self.layout.currentPage(self.scrollPos().y, self.layout.viewport_height);
    }

    /// Hit-test a viewport (widget-relative) point against the page layout.
    fn hitTestViewport(self: *const ViewerWindow, vx: f64, vy: f64) ?Layout.HitResult {
        const pos = self.scrollPos();
        return self.layout.hitTest(vx + pos.x, vy + pos.y);
    }

    fn showToast(self: *ViewerWindow, msg: []const u8) void {
        var buf: [300]u8 = undefined;
        const msg_z = std.mem.printSentinel(&buf, "{s}", .{msg}, 0) catch "Error";
        const toast = c.adw_toast_new(msg_z.ptr);
        c.adw_toast_overlay_add_toast(self.toast_overlay, toast);
    }

    fn showErrorToast(self: *ViewerWindow, err_buf: *const [256]u8, fallback: []const u8) void {
        const msg = std.mem.sliceTo(err_buf, 0);
        self.showToast(if (msg.len > 0) msg else fallback);
    }

    /// Title the window with the PDF's own title, as Papers does, and the file name below
    /// it; or with the file name when the PDF has no title. A dot before it marks unsaved
    /// changes, as in Papers.
    fn updateWindowTitle(self: *ViewerWindow) void {
        const path = self.current_path orelse return;
        const basename = std.Io.Dir.path.basename(path);
        var meta_buf: [256]u8 = undefined;
        const doc_title = if (self.doc) |d| d.title(&meta_buf) else null;
        self.has_doc_title = doc_title != null;
        var title_buf: [256]u8 = undefined;
        const dot = if (self.dirty) "• " else "";
        const title_z = std.mem.printSentinel(&title_buf, "{s}{s}", .{ dot, doc_title orelse basename }, 0) catch "Trapezist";
        c.adw_window_title_set_title(self.window_title, title_z.ptr);
        c.gtk_window_set_title(cast(*c.GtkWindow, self.window), title_z.ptr);
        self.updateSubtitle();
    }

    /// The file name under a PDF's own title
    fn updateSubtitle(self: *ViewerWindow) void {
        const name: []const u8 = if (self.has_doc_title)
            std.Io.Dir.path.basename(self.current_path orelse "")
        else
            "";
        var buf: [300]u8 = undefined;
        const sub_z = std.mem.printSentinel(&buf, "{s}", .{name}, 0) catch "";
        c.adw_window_title_set_subtitle(self.window_title, sub_z.ptr);
    }

    fn ensureChromeVisible(self: *ViewerWindow) void {
        if (!self.chrome_visible) {
            self.chrome_visible = true;
            c.adw_toolbar_view_set_reveal_top_bars(self.toolbar_view, 1);
            c.gtk_widget_set_visible(self.floating, 1);
        }
    }

    /// Search in the sidebar, opening it if need be, with the entry focused
    fn enterSearch(self: *ViewerWindow) void {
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
    fn leaveSearch(self: *ViewerWindow, focus_canvas: bool) void {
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
    fn updateZoomLabel(self: *ViewerWindow) void {
        if (self.zoom_label_idle == 0) self.zoom_label_idle = c.g_idle_add(&onZoomLabelIdle, self);
    }

    fn onZoomLabelIdle(userdata: ?*anyopaque) callconv(.c) c.gboolean {
        const self: *ViewerWindow = cast(*ViewerWindow, userdata orelse return c.G_SOURCE_REMOVE);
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

    fn updatePageIndicator(self: *ViewerWindow, scroll_y: f64) void {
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

    fn applyZoom(self: *ViewerWindow, new_mode: ZoomMode, manual_zoom: f64, anchor_x: f64, anchor_y: f64) void {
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

        var new_pos = DocumentLayout.zoomAnchorScroll(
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
    fn viewKey(self: *const ViewerWindow, page_index: usize, scale_key: u32) CacheKey {
        return .{
            .page_index = page_index,
            .scale_key = scale_key,
            .rotation_deg = @intCast(self.layout.rotation_deg),
            .dark = self.dark_mode,
        };
    }

    fn scheduleVisibleRenders(self: *ViewerWindow) void {
        const r = self.renderer orelse return;
        if (self.layout.pageCount() == 0) return;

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

    fn jumpToLocation(self: *ViewerWindow, page_index: usize, y_pt: f32, record_history: bool) void {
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

    fn jumpToPage(self: *ViewerWindow, page_index: usize) void {
        self.jumpToLocation(page_index, 0.0, true);
    }

    fn rotatePages(self: *ViewerWindow, delta_deg: i32) void {
        if (self.layout.pageCount() == 0) return;
        const cur_page = self.currentPage();

        self.clearSelection();
        self.layout.rotateBy(delta_deg);
        self.relayout(0.0, self.layout.pageTopScrollY(cur_page));
    }

    /// The page point of an image under this viewport point, if any
    fn imageAtViewport(self: *ViewerWindow, vx: f64, vy: f64) ?Layout.HitResult {
        const doc = self.doc orelse return null;
        const hit = self.hitTestViewport(vx, vy) orelse return null;
        return if (doc.imageAt(hit.page_index, hit.x_pt, hit.y_pt)) hit else null;
    }

    /// Whether a drag from this viewport point would select text
    fn textAtViewport(self: *ViewerWindow, vx: f64, vy: f64) bool {
        const doc = self.doc orelse return false;
        const hit = self.hitTestViewport(vx, vy) orelse return false;
        return doc.textAt(hit.page_index, hit.x_pt, hit.y_pt);
    }

    fn linkAtViewport(self: *ViewerWindow, vx: f64, vy: f64) ?PageLink {
        const doc = self.doc orelse return null;
        if (self.layout.pageCount() == 0) return null;

        const hit = self.hitTestViewport(vx, vy) orelse return null;
        const links = doc.getPageLinks(hit.page_index);
        for (links) |lnk| {
            if (lnk.rect.contains(hit.x_pt, hit.y_pt, 0.0)) return lnk;
        }
        return null;
    }

    fn stopSearchScan(self: *ViewerWindow) void {
        if (self.search_idle != 0) {
            _ = c.g_source_remove(self.search_idle);
            self.search_idle = 0;
        }
    }

    fn clearSearch(self: *ViewerWindow, update_ui: bool) void {
        self.stopSearchScan();
        self.search.clear();
        if (update_ui) {
            self.sidebar.searchCleared();
            self.sidebar.setSearchStatus("");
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

    /// Queue renders for everything visible in the page view and sidebar, and redraw.
    fn scheduleAllRenders(self: *ViewerWindow) void {
        self.scheduleVisibleRenders();
        self.sidebar.scheduleVisibleThumbnails();
        Canvas.queueDraw(self.canvas);
    }

    /// Drop all queued renders (page view and thumbnails alike) and re-queue what is visible now.
    fn restartRenders(self: *ViewerWindow) void {
        if (self.renderer) |r| r.bumpGeneration();
        self.scheduleAllRenders();
    }

    /// Apply a layout change (zoom, rotation, page mode): resize the canvas, move to
    /// `(scroll_x, scroll_y)` and re-render. Queued work is dropped before the scroll
    /// so the scroll-triggered scheduling already targets the new layout.
    fn relayout(self: *ViewerWindow, scroll_x: f64, scroll_y: f64) void {
        if (self.renderer) |r| r.bumpGeneration();
        Canvas.setVirtualSize(self.canvas, self.layout.total_width, self.layout.total_height);
        self.applyBand();
        Canvas.setScroll(self.canvas, scroll_x, scroll_y);
        self.updateZoomLabel();
        self.scheduleAllRenders();
    }

    /// Not continuous: keep scrolling within the shown row's slot
    fn applyBand(self: *ViewerWindow) void {
        if (self.layout.continuous or self.layout.pageCount() == 0) return Canvas.setBand(self.canvas, null);
        self.shown_row = self.layout.rowStart(@min(self.shown_row, self.layout.pageCount() - 1));
        Canvas.setBand(self.canvas, self.layout.rowBand(self.shown_row));
    }

    /// Scroll to (x, y), to go somewhere: when not continuous, the row of `page` is shown,
    /// or else the row there
    fn scrollToView(self: *ViewerWindow, x: f64, y: f64, page: ?usize) void {
        if (!self.layout.continuous) self.shown_row = page orelse self.layout.pageAtY(y);
        self.applyBand();
        Canvas.setScroll(self.canvas, x, y);
    }

    /// Scroll by `dy`; when not continuous, past the shown row's edge goes to the next row
    fn scrollVertically(self: *ViewerWindow, dy: f64) void {
        if (self.edgeDirection(dy)) |dir| return self.flipRow(dir);
        Canvas.scrollBy(self.canvas, 0.0, dy);
    }

    /// Not continuous, and the shown row can scroll no further towards `dy`: the
    /// direction to flip rows in
    fn edgeDirection(self: *ViewerWindow, dy: f64) ?FlipDir {
        if (self.layout.continuous or self.layout.pageCount() == 0) return null;
        const y = self.scrollPos().y;
        const band = Canvas.getBand(self.canvas);
        if (dy > 0 and y + self.layout.viewport_height >= band.bottom - 0.5) return .next;
        if (dy < 0 and y <= band.top + 0.5) return .prev;
        return null;
    }

    /// Show the next row from its top, or the previous one from its bottom
    fn flipRow(self: *ViewerWindow, dir: FlipDir) void {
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
    fn changePageLayout(self: *ViewerWindow, comptime field: []const u8, toast_on: [:0]const u8, toast_off: [:0]const u8) void {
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
    fn syncLayoutToggles(self: *ViewerWindow) void {
        const dual = self.layout.layout_mode == .dual;
        menus.setToggle(self.window, "continuous", self.layout.continuous, true);
        menus.setToggle(self.window, "dual-page", dual, true);
        menus.setToggle(self.window, "odd-left", self.layout.odd_left, dual);
        menus.setToggle(self.window, "rtl", self.layout.rtl, dual);
    }

    fn invalidateAndRerenderPage(self: *ViewerWindow, page_index: usize) void {
        if (self.renderer) |r| r.invalidateContent();
        self.cache.invalidatePage(page_index);
        self.restartRenders();
        self.sidebar.invalidateThumbPage(page_index);
        self.sidebar.refreshPageAnnotations(page_index);
    }

    fn setDirty(self: *ViewerWindow, dirty: bool) void {
        self.dirty = dirty;
        self.updateWindowTitle();
        self.annot_bar.setDirty(dirty);
        self.updateUndoRedoState();
    }

    /// Common epilogue after any annotation / form edit on `page_index`.
    fn onPageEdited(self: *ViewerWindow, page_index: usize) void {
        self.setDirty(true);
        self.invalidateAndRerenderPage(page_index);
        self.syncAnnotBar();
    }

    fn updateUndoRedoState(self: *ViewerWindow) void {
        const has_ink_strokes = self.ink.hasStrokes();
        const can_undo = has_ink_strokes or (if (self.doc) |d| d.canUndo() else false);
        const can_redo = !has_ink_strokes and (if (self.doc) |d| d.canRedo() else false);
        self.annot_bar.setUndoRedo(can_undo, can_redo);
    }

    fn refreshAfterDocHistoryChange(self: *ViewerWindow, doc: *Document) void {
        self.dropAnnotTransform();
        if (self.renderer) |r| r.invalidateContent();
        self.cache.invalidateAll();
        self.restartRenders();
        self.sidebar.invalidateAllThumbs();
        self.sidebar.refreshAnnotations();
        self.setDirty(doc.hasUnsavedChanges());
        self.syncAnnotBar();
    }

    fn performUndo(self: *ViewerWindow) void {
        self.finishInlineText();
        // If mid-signature in Draw mode, undo the last uncommitted stroke first
        if (self.ink.hasStrokes()) {
            self.ink.popStroke();
            self.updateUndoRedoState();
            Canvas.queueDraw(self.canvas);
            return;
        }

        const doc = self.doc orelse return;
        if (!doc.canUndo()) return;

        var err_buf: [256]u8 = @splat(0);
        doc.undo(&err_buf) catch {
            self.showErrorToast(&err_buf, "Nothing to undo");
            return;
        };
        self.refreshAfterDocHistoryChange(doc);
    }

    fn performRedo(self: *ViewerWindow) void {
        self.finishInlineText();
        if (self.ink.hasStrokes()) return;
        const doc = self.doc orelse return;
        if (!doc.canRedo()) return;

        var err_buf: [256]u8 = @splat(0);
        doc.redo(&err_buf) catch {
            self.showErrorToast(&err_buf, "Nothing to redo");
            return;
        };
        self.refreshAfterDocHistoryChange(doc);
    }

    fn updateCanvasCursor(self: *ViewerWindow) void {
        const cursor_name: ?[*:0]const u8 = if (self.hover_handle) |h| switch (h) {
            .corner => |i| if (i % 2 == 0) "nwse-resize" else "nesw-resize",
            .edge => |i| if (i % 2 == 0) "ns-resize" else "ew-resize",
            .rotate => "tpz-rotate",
        } else switch (self.annot_tool) {
            .select => switch (self.hover) {
                .clickable => "pointer",
                .movable => "all-resize",
                .text => "text",
                // Images can be dragged out
                .image => "grab",
                .none => null,
            },
            .freetext => if (self.hover == .clickable) "pointer" else "text",
            .highlight => "text",
            .ink => "crosshair",
        };
        ui.setCursor(self.canvas, cursor_name);
    }

    fn setAnnotTool(self: *ViewerWindow, tool: AnnotTool) void {
        self.finishInlineText();
        if (self.annot_tool == .ink and tool != .ink) {
            self.commitInkSession();
        }
        self.annot_tool = tool;
        if (tool != .select) self.selected_annot = null;
        self.annot_bar.setTool(tool);
        self.syncAnnotBar();
        Canvas.queueDraw(self.canvas);
        // What is clickable depends on the tool; the next pointer motion re-checks
        self.hover = .none;
        self.updateCanvasCursor();
    }

    fn commitInkSession(self: *ViewerWindow) void {
        const page = self.ink.page orelse return;
        defer self.ink.clear();
        const doc = self.doc orelse return;
        if (!self.ink.hasStrokes()) return;

        var err_buf: [256]u8 = @splat(0);
        _ = doc.addInk(
            page,
            self.ink.strokes.items,
            self.ink.points.items,
            self.ink_stroke_width,
            self.ink_color,
            1.0,
            &err_buf,
        ) catch {
            self.showErrorToast(&err_buf, "Failed to add ink annotation");
            return;
        };
        self.onPageEdited(page);
    }

    /// Top-most annotation under a viewport point. `annot.contents` is borrowed from the
    /// document's annotation cache and is invalidated by the next edit of that page.
    const AnnotHit = struct { page_index: usize, annot: PageAnnot };

    fn annotAtViewport(self: *ViewerWindow, vx: f64, vy: f64, include_widgets: bool) ?AnnotHit {
        const doc = self.doc orelse return null;
        if (self.layout.pageCount() == 0 or !doc.isPdf()) return null;

        const hit = self.hitTestViewport(vx, vy) orelse return null;
        // Iterate in reverse so the top-most (most recently created) annotation wins
        const annots = doc.getPageAnnots(hit.page_index);
        var i: usize = annots.len;
        while (i > 0) {
            i -= 1;
            const a = annots[i];
            if (a.annot_type == .widget and !include_widgets) continue;
            if (a.rect.contains(hit.x_pt, hit.y_pt, 4.0)) return .{ .page_index = hit.page_index, .annot = a };
        }
        return null;
    }

    /// The FreeText annotation under viewport point (vx, vy), if the top-most annotation there is one.
    fn freeTextAtViewport(self: *ViewerWindow, vx: f64, vy: f64) ?AnnotHit {
        const hit = self.annotAtViewport(vx, vy, false) orelse return null;
        return if (hit.annot.annot_type == .free_text) hit else null;
    }

    /// Annotation `ref` as the page now has it, if it still exists. `annot.contents` is
    /// borrowed as with `annotAtViewport`.
    fn findAnnot(self: *ViewerWindow, ref: Document.AnnotRef) ?AnnotHit {
        const doc = self.doc orelse return null;
        if (ref.page_index >= doc.pageCount()) return null;
        for (doc.getPageAnnots(ref.page_index)) |a| {
            if (a.obj_num == ref.obj_num) return .{ .page_index = ref.page_index, .annot = a };
        }
        return null;
    }

    fn selectedAnnot(self: *ViewerWindow) ?AnnotHit {
        return self.findAnnot(self.selected_annot orelse return null);
    }

    fn selectAnnot(self: *ViewerWindow, ref: ?Document.AnnotRef) void {
        const same = if (self.selected_annot) |cur| if (ref) |r| cur.page_index == r.page_index and cur.obj_num == r.obj_num else false else ref == null;
        if (same) return;
        self.selected_annot = ref;
        self.syncAnnotBar();
        Canvas.queueDraw(self.canvas);
    }

    /// Show the toolbar's options for what its changes apply to: the text being typed, else
    /// the selected annotation, else the current tool's defaults for new annotations.
    fn syncAnnotBar(self: *ViewerWindow) void {
        const bar = self.annot_bar;
        if (self.inline_text.isActive()) {
            const t = self.inline_text.target;
            bar.showOptions(.freetext);
            bar.setFont(fontFamilyIndex(&t.font_name), t.font_size);
            bar.setColor(t.color);
            return;
        }
        if (self.selected_annot != null) {
            if (self.selectedAnnot()) |sel| {
                const a = sel.annot;
                const kind: AnnotTool = switch (a.annot_type) {
                    .free_text => .freetext,
                    .highlight => .highlight,
                    .ink => .ink,
                    else => .select,
                };
                bar.showOptions(kind);
                bar.setColor(a.color);
                if (kind == .freetext) bar.setFont(fontFamilyIndex(&a.font_name), a.font_size);
                if (kind == .ink and a.border_width > 0.0) bar.setStrokeWidth(a.border_width);
                return;
            }
            // Deleted, or undone
            self.selected_annot = null;
        }
        bar.showOptions(self.annot_tool);
        const col = switch (self.annot_tool) {
            .highlight, .select => self.highlight_color,
            .freetext => self.freetext_color,
            .ink => self.ink_color,
        };
        bar.setColor(col);
        bar.setFont(fontFamilyIndex(&self.freetext_font_name), self.freetext_font_size);
        bar.setStrokeWidth(self.ink_stroke_width);
    }

    /// Whether an edit of `kind` to `annot` should join the undo step of the previous one:
    /// it is the same kind of edit to the same annotation, made soon after, and that step
    /// is still the latest.
    fn joinsLastEdit(self: *ViewerWindow, kind: AnnotEdit, annot: Document.AnnotRef) bool {
        const last = self.last_edit orelse return false;
        const doc = self.doc orelse return false;
        const now = doc.undoState();
        return last.kind == kind and
            last.annot.page_index == annot.page_index and last.annot.obj_num == annot.obj_num and
            now.current == now.steps and now.current == last.undo.current and now.steps == last.undo.steps and
            c.g_get_monotonic_time() - last.time_us < EDIT_MERGE_US;
    }

    fn noteEdit(self: *ViewerWindow, kind: AnnotEdit, annot: Document.AnnotRef) void {
        const doc = self.doc orelse return;
        self.last_edit = .{ .kind = kind, .annot = annot, .undo = doc.undoState(), .time_us = c.g_get_monotonic_time() };
    }

    /// Redraw text annotation `sel` in another font, size or colour, refitting its
    /// rectangle to the text when the font changes.
    fn restyleFreeText(self: *ViewerWindow, sel: AnnotHit, font_name: [16]u8, font_size: f32, color: [3]f32) void {
        self.restyleFreeTextAt(sel, font_name, font_size, color, .{ .x = sel.annot.rect.x0, .y = sel.annot.rect.y0 }, true);
    }

    /// Same, with the text's top-left corner at `origin`; `join` lets a quick repeat share
    /// the undo step.
    fn restyleFreeTextAt(self: *ViewerWindow, sel: AnnotHit, font_name: [16]u8, font_size: f32, color: [3]f32, origin: PointPt, join: bool) void {
        const doc = self.doc orelse return;
        const a = sel.annot;
        const page = sel.page_index;
        if (page >= self.layout.page_sizes_pt.len) return;
        const text: [:0]const u8 = a.contents orelse "";
        const name_len = std.mem.indexOfScalar(u8, &font_name, 0) orelse return;
        const name_z: [:0]const u8 = font_name[0..name_len :0];
        const same_font = std.mem.eql(u8, std.mem.sliceTo(&a.font_name, 0), name_z) and a.font_size == font_size;
        const rect = if (same_font and origin.x == a.rect.x0 and origin.y == a.rect.y0)
            a.rect
        else
            // Text that grows past the page's edge moves back onto it
            inline_text.fitTextRect(self.canvas, text, origin.x, origin.y, name_z, font_size).shiftedOnto(self.layout.page_sizes_pt[page]);
        const ref: Document.AnnotRef = .{ .page_index = page, .obj_num = a.obj_num };
        var err_buf: [256]u8 = @splat(0);
        doc.updateFreeText(page, a.obj_num, rect, text, name_z, font_size, color, join and self.joinsLastEdit(.restyle, ref), &err_buf) catch {
            self.showErrorToast(&err_buf, "Failed to restyle text annotation");
            return;
        };
        if (join) self.noteEdit(.restyle, ref);
        self.onPageEdited(page);
    }

    /// Recolour annotation `sel`, or set an Ink annotation's stroke width
    fn restyleAnnot(self: *ViewerWindow, sel: AnnotHit, rgb: ?[3]f32, border_width: ?f32) void {
        const doc = self.doc orelse return;
        const ref: Document.AnnotRef = .{ .page_index = sel.page_index, .obj_num = sel.annot.obj_num };
        var err_buf: [256]u8 = @splat(0);
        doc.setAnnotStyle(ref.page_index, ref.obj_num, rgb, border_width, self.joinsLastEdit(.restyle, ref), &err_buf) catch {
            self.showErrorToast(&err_buf, "Failed to restyle annotation");
            return;
        };
        self.noteEdit(.restyle, ref);
        self.onPageEdited(ref.page_index);
    }

    /// Move the selected annotation by (dx, dy) points as seen on screen, keeping it on its page.
    fn nudgeSelectedAnnot(self: *ViewerWindow, dx_view: f32, dy_view: f32) void {
        const sel = self.selectedAnnot() orelse return;
        const doc = self.doc orelse return;
        const page = sel.page_index;
        if (page >= self.layout.page_sizes_pt.len) return;
        // Screen directions to page directions, whatever the rotation
        const o = self.layout.viewPtToPagePt(page, 0.0, 0.0);
        const d = self.layout.viewPtToPagePt(page, dx_view, dy_view);
        const r = sel.annot.rect;
        const size = self.layout.page_sizes_pt[page];
        const dx = std.math.clamp(d.x - o.x, @min(0.0, -r.x0), @max(0.0, size.width - r.x1));
        const dy = std.math.clamp(d.y - o.y, @min(0.0, -r.y0), @max(0.0, size.height - r.y1));
        if (dx == 0.0 and dy == 0.0) return;
        const ref: Document.AnnotRef = .{ .page_index = page, .obj_num = sel.annot.obj_num };
        var err_buf: [256]u8 = @splat(0);
        doc.moveAnnot(page, ref.obj_num, dx, dy, self.joinsLastEdit(.move, ref), &err_buf) catch {
            self.showErrorToast(&err_buf, "Failed to move annotation");
            return;
        };
        self.noteEdit(.move, ref);
        self.onPageEdited(page);
    }

    fn deleteAnnot(self: *ViewerWindow, ref: Document.AnnotRef) void {
        self.finishInlineText();
        const doc = self.doc orelse return;
        var err_buf: [256]u8 = @splat(0);
        doc.deleteAnnot(ref.page_index, ref.obj_num, &err_buf) catch {
            self.showErrorToast(&err_buf, "Failed to delete annotation");
            return;
        };
        self.onPageEdited(ref.page_index);
    }

    /// Keys acting on the selected annotation; returns whether `keyval` was one.
    fn onSelectedAnnotKey(self: *ViewerWindow, keyval: c.guint, state: c.GdkModifierType) bool {
        const sel = self.selectedAnnot() orelse {
            self.selected_annot = null;
            return false;
        };
        const ctrl = (state & keymap.Mod.CONTROL) != 0;
        const alt = (state & keymap.Mod.ALT) != 0;
        // Arrows move 1 pt, or a screen pixel with Ctrl or Alt (as Alt does in Inkscape),
        // and Shift makes that 10x. Other Ctrl and Alt shortcuts (undo...) pass through.
        const unit: f32 = if (ctrl or alt) @floatCast(1.0 / (self.layout.zoom * Layout.PT_TO_CSS_PX)) else 1.0;
        const step: f32 = unit * @as(f32, if ((state & keymap.Mod.SHIFT) != 0) 10.0 else 1.0);
        const arrow = switch (keyval) {
            keymap.Key.Left, keymap.Key.Right, keymap.Key.Up, keymap.Key.Down => true,
            else => false,
        };
        if ((ctrl or alt) and !arrow) return false;
        switch (keyval) {
            keymap.Key.Escape => self.selectAnnot(null),
            keymap.Key.Delete, keymap.Key.BackSpace => self.deleteAnnot(.{ .page_index = sel.page_index, .obj_num = sel.annot.obj_num }),
            keymap.Key.Return, keymap.Key.KP_Enter => {
                if (sel.annot.annot_type != .free_text) return false;
                self.beginFreeTextEdit(sel.page_index, sel.annot);
            },
            keymap.Key.Left, keymap.Key.Right, keymap.Key.Up, keymap.Key.Down => {
                if (!sel.annot.isMovable()) return false;
                switch (keyval) {
                    keymap.Key.Left => self.nudgeSelectedAnnot(-step, 0.0),
                    keymap.Key.Right => self.nudgeSelectedAnnot(step, 0.0),
                    keymap.Key.Up => self.nudgeSelectedAnnot(0.0, -step),
                    else => self.nudgeSelectedAnnot(0.0, step),
                }
            },
            else => return false,
        }
        return true;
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
            self.showErrorToast(&err_buf, "Failed to create highlight");
            return;
        };
        self.clearSelection();
        self.onPageEdited(page);
    }

    fn saveCurrentFile(self: *ViewerWindow) void {
        self.finishInlineText();
        self.commitInkSession();
        const doc = self.doc orelse return;
        const path = self.current_path orelse return;
        if (!doc.isPdf()) {
            self.showToast("Saving is only supported for PDF documents");
            return;
        }

        // Pause file monitor across our own write so we don't trigger auto-reload
        self.watchFile(null);
        var resume_monitor = true;
        defer if (resume_monitor) self.watchFile(path);

        var err_buf: [256]u8 = @splat(0);
        if (doc.canSaveIncrementally()) {
            doc.save(path, true, &err_buf) catch {
                self.showErrorToast(&err_buf, "Failed to save PDF");
                return;
            };
            self.setDirty(false);
            self.showToast("Saved PDF");
            return;
        }

        // Non-incremental fallback: write to sibling temp file, atomically rename, and reload
        var tmp_buf: [4096]u8 = undefined;
        const tmp_path = std.mem.printSentinel(&tmp_buf, "{s}.tpz.tmp", .{path}, 0) catch {
            self.showToast("Path too long to save");
            return;
        };

        doc.save(tmp_path, false, &err_buf) catch {
            self.showErrorToast(&err_buf, "Failed to save PDF");
            return;
        };

        std.Io.Dir.renameAbsolute(tmp_path, path, self.io) catch {
            std.Io.Dir.deleteFileAbsolute(self.io, tmp_path) catch {};
            self.showToast("Failed to replace PDF file");
            return;
        };

        resume_monitor = false;
        self.setDirty(false);
        self.reloadCurrentFile();
        self.showToast("Saved PDF");
    }

    fn saveFileAs(self: *ViewerWindow) void {
        self.finishInlineText();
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
        dialogs.showSaveDialog(cast(*c.GtkWindow, self.window), dialogs.pdfFileDialog("Save PDF As"), name_z.ptr, ViewerWindow, self, onSaveAsDialogChosen);
    }

    fn extractContextImage(self: *ViewerWindow) ?ExtractedImage {
        const doc = self.doc orelse return null;
        const at = self.context_image orelse return null;
        return doc.extractImage(at.page_index, at.x_pt, at.y_pt) catch {
            self.showToast("Couldn't extract the image");
            return null;
        };
    }

    fn copyContextImage(self: *ViewerWindow) void {
        const img = self.extractContextImage() orelse return;
        defer Document.freeBytes(img.bytes);
        const bytes = c.g_bytes_new(img.bytes.ptr, img.bytes.len);
        defer c.g_bytes_unref(bytes);
        const texture = c.gdk_texture_new_from_bytes(bytes, null) orelse {
            self.showToast("Couldn't read the image");
            return;
        };
        defer c.g_object_unref(texture);
        c.gdk_clipboard_set_texture(c.gtk_widget_get_clipboard(self.canvas), texture);
        self.showToast("Image copied to clipboard");
    }

    /// Ask where to save the image under the right-click, named after the document and page,
    /// in the format it is extracted in
    fn saveContextImage(self: *ViewerWindow) void {
        const at = self.context_image orelse return;
        const img = self.extractContextImage() orelse return;
        self.dropPendingImage();
        self.pending_image = img;
        const base = std.Io.Dir.path.basename(self.current_path orelse "document.pdf");
        const stem = if (std.mem.lastIndexOfScalar(u8, base, '.')) |dot| base[0..dot] else base;
        var name_buf: [320]u8 = undefined;
        const name_z = std.mem.printSentinel(&name_buf, "{s}-page-{d}.{s}", .{ stem, at.page_index + 1, img.format.extension() }, 0) catch "image";
        const dialog = dialogs.imageFileDialog("Save Image As", img.format.extension());
        dialogs.showSaveDialog(cast(*c.GtkWindow, self.window), dialog, name_z.ptr, ViewerWindow, self, onImageSaveChosen);
    }

    fn onImageSaveChosen(self: *ViewerWindow, dest: [:0]const u8) void {
        const img = self.pending_image orelse return;
        defer self.dropPendingImage();
        var err: ?*c.GError = null;
        if (c.g_file_set_contents(dest.ptr, img.bytes.ptr, @intCast(img.bytes.len), &err) == 0) {
            if (err) |e| c.g_error_free(e);
            self.showToast("Couldn't save the image");
            return;
        }
        self.showToast("Image saved");
    }

    fn dropPendingImage(self: *ViewerWindow) void {
        if (self.pending_image) |img| Document.freeBytes(img.bytes);
        self.pending_image = null;
    }

    /// The metadata was edited in the Properties dialog: unsaved, and maybe a new title
    fn onMetadataChanged(userdata: ?*anyopaque) void {
        const self: *ViewerWindow = cast(*ViewerWindow, userdata orelse return);
        self.setDirty(true);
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

        ui.setClipboardText(self.canvas, text.ptr);
        self.showToast("Copied to clipboard");
    }

    fn updateSearchLabel(self: *ViewerWindow) void {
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
    fn performSearch(self: *ViewerWindow, query_z: [:0]const u8) void {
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
        const self: *ViewerWindow = cast(*ViewerWindow, userdata orelse return 0);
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

    fn selectSearchMatch(self: *ViewerWindow, idx: usize) void {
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

    fn stepSearchMatch(self: *ViewerWindow, delta: isize) void {
        if (self.search.matches.items.len == 0) return;
        const n: isize = @intCast(self.search.matches.items.len);
        const cur: isize = @intCast(self.search.current orelse 0);
        const next: usize = @intCast(@mod(cur + delta, n));
        self.selectSearchMatch(next);
    }

    fn executeAction(self: *ViewerWindow, action: keymap.Action) void {
        const vw = self.layout.viewport_width;
        const vh = self.layout.viewport_height;

        switch (action) {
            .none => {},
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
            .open_file => self.showOpenDialog(),
            .save_file => self.saveCurrentFile(),
            .save_file_as => self.saveFileAs(),
            .print_document => self.printDocument(),
            .toggle_annotate => {
                if (self.doc == null) return;
                self.ensureChromeVisible();
                // The "toggled" handler reveals the bar and resets the tool
                const active = c.gtk_toggle_button_get_active(self.annot_toggle_btn) != 0;
                c.gtk_toggle_button_set_active(self.annot_toggle_btn, @intFromBool(!active));
            },
            .undo => self.performUndo(),
            .redo => self.performRedo(),
            .open_search => self.enterSearch(),
            .search_next => self.stepSearchMatch(1),
            .search_prev => self.stepSearchMatch(-1),
            .copy_selection => self.copySelectionToClipboard(),
            .focus_page_entry => {
                self.ensureChromeVisible();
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
                c.gtk_widget_set_visible(self.floating, @intFromBool(self.chrome_visible));
            },
            .toggle_sidebar => {
                // notify::show-sidebar forwards visibility to the sidebar
                const shown = c.adw_overlay_split_view_get_show_sidebar(self.split_view) != 0;
                c.adw_overlay_split_view_set_show_sidebar(self.split_view, @intFromBool(!shown));
            },
            .toggle_dark_mode => {
                // Dark mode is part of the cache key: toggling back reuses cached textures
                self.dark_mode = !self.dark_mode;
                self.restartRenders();
            },
            .toggle_dual_page => {
                const next: Layout.LayoutMode = if (self.layout.layout_mode == .single) .dual else .single;
                self.layout.layout_mode = next;
                self.syncLayoutToggles();
                if (self.layout.pageCount() == 0) return;
                const cur_page = self.currentPage();
                self.layout.recompute();
                self.shown_row = cur_page;
                self.relayout(0.0, self.layout.pageTopScrollY(cur_page));
                self.showToast(if (next == .dual) "Dual-page view" else "Single-page view");
            },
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
            .highlight_selection => self.highlightCurrentSelection(),
            .edit_annot => if (self.context_annot) |ca| {
                self.openEditFreeTextByObj(ca.page_index, ca.obj_num);
            },
            .delete_annot => {
                const ca = self.context_annot orelse return;
                self.context_annot = null;
                self.deleteAnnot(.{ .page_index = ca.page_index, .obj_num = ca.obj_num });
            },
            .open_context_link => if (self.context_link_uri) |uri| {
                ui.launchUri(cast(*c.GtkWindow, self.window), uri.ptr);
            },
            .copy_image => self.copyContextImage(),
            .save_image => self.saveContextImage(),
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
                    self.current_path orelse "",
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

    fn printDocument(self: *ViewerWindow) void {
        const doc = self.doc orelse return;
        const n = doc.pageCount();
        if (n == 0) return;
        print.printDocument(cast(*c.GtkWindow, self.window), n, ViewerWindow, self, renderPageForPrint);
    }

    fn renderPageForPrint(self: *ViewerWindow, page_index: usize, dpi: f32) ?RenderedPixmap {
        const doc = self.doc orelse return null;
        return doc.renderPageForPrint(page_index, dpi / 72.0, self.layout.rotation_deg);
    }

    fn showOpenDialog(self: *ViewerWindow) void {
        const dialog = dialogs.pdfFileDialog("Open PDF Document");
        c.gtk_file_dialog_open(dialog, cast(*c.GtkWindow, self.window), null, &onFileDialogFinished, self);
        c.g_object_unref(dialog);
    }

    // ---------------- Canvas Callbacks ----------------

    fn drawInkStroke(
        self: *ViewerWindow,
        snapshot: draw.Snapshot,
        page_index: usize,
        rx: f32,
        ry: f32,
        px_per_pt: f64,
        line_w: f32,
        pts: []const PointPt,
    ) void {
        if (pts.len == 0) return;
        self.ink_screen_scratch.clearRetainingCapacity();
        for (pts) |pt| {
            const vp = self.layout.pagePtToViewPt(page_index, pt.x, pt.y);
            self.ink_screen_scratch.append(self.allocator, rx + @as(f32, @floatCast(@as(f64, vp.x) * px_per_pt))) catch break;
            self.ink_screen_scratch.append(self.allocator, ry + @as(f32, @floatCast(@as(f64, vp.y) * px_per_pt))) catch break;
        }
        if (self.ink_screen_scratch.items.len >= 2) {
            draw.polyline(snapshot, self.ink_screen_scratch.items, line_w, .{ self.ink_color[0], self.ink_color[1], self.ink_color[2], 1.0 });
        }
    }

    /// Screen rectangle for unrotated page rect `r` on page `page` drawn with its top-left at
    /// `(origin_x, origin_y)`; each side is at least `min_size_pt` points.
    fn pageRectToScreen(self: *const ViewerWindow, page: usize, origin_x: f32, origin_y: f32, r: SelectionRect, min_size_pt: f32) Layout.ViewRect {
        const v = self.layout.pageRectToView(page, r);
        const scale = self.layout.zoom * Layout.PT_TO_CSS_PX;
        return .{
            .x = origin_x + @as(f32, @floatCast(@as(f64, v.x) * scale)),
            .y = origin_y + @as(f32, @floatCast(@as(f64, v.y) * scale)),
            .w = @floatCast(@as(f64, @max(min_size_pt, v.w)) * scale),
            .h = @floatCast(@as(f64, @max(min_size_pt, v.h)) * scale),
        };
    }

    fn onCanvasSnapshot(userdata: ?*anyopaque, snapshot: draw.Snapshot, width: c_int, height: c_int) void {
        const self: *ViewerWindow = cast(*ViewerWindow, userdata orelse return);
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
        const px_per_pt = self.layout.zoom * Layout.PT_TO_CSS_PX;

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

            // Draw search match highlights on this page (O(matches on page))
            while (match_cursor < matches.len and matches[match_cursor].page_index == p) : (match_cursor += 1) {
                const hr = self.pageRectToScreen(p, rx, ry, matches[match_cursor].rect, 2.0);
                if (self.search.current == match_cursor) {
                    draw.rect(snapshot, hr.x, hr.y, hr.w, hr.h, .{ 1.0, 0.48, 0.0, 0.55 });
                } else {
                    draw.rect(snapshot, hr.x, hr.y, hr.w, hr.h, .{ 1.0, 0.85, 0.0, 0.35 });
                }
            }

            // Draw text selection / highlight drag preview on this page
            if (self.sel_page != null and self.sel_page.? == p and self.sel_rects.len > 0) {
                for (self.sel_rects) |r| {
                    const hr = self.pageRectToScreen(p, rx, ry, r, 1.0);
                    if (self.annot_tool == .highlight) {
                        draw.rect(snapshot, hr.x, hr.y, hr.w, hr.h, .{ self.highlight_color[0], self.highlight_color[1], self.highlight_color[2], 0.45 });
                    } else {
                        draw.rect(snapshot, hr.x, hr.y, hr.w, hr.h, .{ 0.21, 0.52, 0.89, 0.35 });
                    }
                }
            }

            // Draw live GPU ink strokes while signing / drawing on this page
            if (self.ink.page == p) {
                const line_w: f32 = @floatCast(@max(1.0, @as(f64, self.ink_stroke_width) * px_per_pt));
                var strokes = self.ink.strokeIterator();
                while (strokes.next()) |pts| self.drawInkStroke(snapshot, p, rx, ry, px_per_pt, line_w, pts);
            }
        }
        self.drawSelection(snapshot);
    }

    /// The selected annotation's outline and handles, or the picture of one being
    /// transformed, on top of the pages.
    fn drawSelection(self: *ViewerWindow, snapshot: draw.Snapshot) void {
        const accent = [3]f32{ 0.21, 0.52, 0.89 };
        if (self.annot_xform) |t| if (t.active or t.applied) {
            const r = self.screenRect(t.ref.page_index, t.currentRect(), 0.0) orelse return;
            const turned = t.kind == .rotate and t.angle != 0.0;
            if (turned) draw.pushRotation(snapshot, r.x + r.w / 2.0, r.y + r.h / 2.0, std.math.radiansToDegrees(t.angle));
            defer if (turned) draw.pop(snapshot);
            if (t.texture) |tex| draw.texture(snapshot, tex, r.x, r.y, r.w, r.h, true);
            if (!t.applied) {
                const pad = SELECTION_PAD;
                draw.border(snapshot, r.x - pad, r.y - pad, r.w + 2 * pad, r.h + 2 * pad, 1.5, .{ accent[0], accent[1], accent[2], 0.9 });
            }
            return;
        };
        const f = self.selectionFrame() orelse return;
        const r = f.outline;
        draw.border(snapshot, r.x, r.y, r.w, r.h, 1.5, .{ accent[0], accent[1], accent[2], 0.9 });
        if (!f.hit.annot.isMovable()) return;
        const half = HANDLE_SIZE / 2.0;
        // Drawings also stretch along one axis from the middle of a side
        const sides: usize = if (f.hit.annot.annot_type == .ink) 2 else 1;
        for (0..sides) |side| for (0..4) |i| {
            const p = if (side == 0) cornerPoint(r, @intCast(i)) else edgePoint(r, @intCast(i));
            draw.rect(snapshot, p[0] - half, p[1] - half, HANDLE_SIZE, HANDLE_SIZE, .{ 1.0, 1.0, 1.0, 1.0 });
            draw.border(snapshot, p[0] - half, p[1] - half, HANDLE_SIZE, HANDLE_SIZE, 1.5, .{ accent[0], accent[1], accent[2], 1.0 });
        };
        if (f.hit.annot.annot_type == .ink) {
            const k = rotateKnob(r);
            draw.rect(snapshot, k[0] - 0.75, r.y - ROTATE_KNOB_GAP + half, 1.5, ROTATE_KNOB_GAP - half, .{ accent[0], accent[1], accent[2], 0.9 });
            draw.rect(snapshot, k[0] - half, k[1] - half, HANDLE_SIZE, HANDLE_SIZE, .{ accent[0], accent[1], accent[2], 1.0 });
        }
    }

    /// Widget rectangle of page rect `r` on page `page`, each side at least `min_size_pt`
    fn screenRect(self: *ViewerWindow, page: usize, r: SelectionRect, min_size_pt: f32) ?Layout.ViewRect {
        if (page >= self.layout.pageCount()) return null;
        const pr = self.layout.page_rects[page];
        const scroll = self.scrollPos();
        return self.pageRectToScreen(page, @floatCast(pr.x - scroll.x), @floatCast(pr.y - scroll.y), r, min_size_pt);
    }

    const SelectionFrame = struct { hit: AnnotHit, outline: Layout.ViewRect };

    /// The selected annotation and its outline on screen, unless it is being typed in
    fn selectionFrame(self: *ViewerWindow) ?SelectionFrame {
        const sel = self.selectedAnnot() orelse return null;
        if (self.inline_text.isActive()) return null;
        const r = self.screenRect(sel.page_index, sel.annot.rect, 6.0) orelse return null;
        const pad = SELECTION_PAD;
        return .{ .hit = sel, .outline = .{ .x = r.x - pad, .y = r.y - pad, .w = r.w + 2 * pad, .h = r.h + 2 * pad } };
    }

    fn cornerPoint(r: Layout.ViewRect, i: u2) [2]f32 {
        return switch (i) {
            0 => .{ r.x, r.y },
            1 => .{ r.x + r.w, r.y },
            2 => .{ r.x + r.w, r.y + r.h },
            3 => .{ r.x, r.y + r.h },
        };
    }

    fn edgePoint(r: Layout.ViewRect, i: u2) [2]f32 {
        return switch (i) {
            0 => .{ r.x + r.w / 2.0, r.y },
            1 => .{ r.x + r.w, r.y + r.h / 2.0 },
            2 => .{ r.x + r.w / 2.0, r.y + r.h },
            3 => .{ r.x, r.y + r.h / 2.0 },
        };
    }

    fn rotateKnob(r: Layout.ViewRect) [2]f32 {
        return .{ r.x + r.w / 2.0, r.y - ROTATE_KNOB_GAP };
    }

    /// The selection handle at widget point (x, y). Text and drawings resize; drawings turn.
    fn handleAt(self: *ViewerWindow, x: f64, y: f64) ?SelectionHandle {
        if (self.annot_xform) |t| if (!t.applied) return null;
        const f = self.selectionFrame() orelse return null;
        if (!f.hit.annot.isMovable()) return null;
        const px: f32 = @floatCast(x);
        const py: f32 = @floatCast(y);
        const near = struct {
            fn within(p: [2]f32, qx: f32, qy: f32) bool {
                return @abs(p[0] - qx) <= HANDLE_REACH and @abs(p[1] - qy) <= HANDLE_REACH;
            }
        }.within;
        for (0..4) |i| {
            if (near(cornerPoint(f.outline, @intCast(i)), px, py)) return .{ .corner = @intCast(i) };
        }
        if (f.hit.annot.annot_type != .ink) return null;
        if (near(rotateKnob(f.outline), px, py)) return .rotate;
        for (0..4) |i| {
            if (near(edgePoint(f.outline, @intCast(i)), px, py)) return .{ .edge = @intCast(i) };
        }
        return null;
    }

    /// Start dragging annotation `hit` from widget point (x, y).
    fn beginAnnotTransform(self: *ViewerWindow, hit: AnnotHit, kind: TransformKind, from_side: bool, x: f64, y: f64) void {
        self.dropAnnotTransform();
        const page = hit.page_index;
        const scroll = self.scrollPos();
        const pt = self.docToClampedPagePt(page, x + scroll.x, y + scroll.y);
        var t: AnnotTransform = .{
            .ref = .{ .page_index = page, .obj_num = hit.annot.obj_num },
            .annot_type = hit.annot.annot_type,
            .kind = kind,
            .rect = hit.annot.rect,
            .font_size = hit.annot.font_size,
            .start = if (kind == .rotate) .{ .x = @floatCast(x), .y = @floatCast(y) } else pt,
        };
        if (kind == .resize) {
            // The rectangle corner nearest the press is dragged, the opposite one stays
            const r = hit.annot.rect;
            const left = @abs(pt.x - r.x0) < @abs(pt.x - r.x1);
            const top = @abs(pt.y - r.y0) < @abs(pt.y - r.y1);
            t.corner = .{ .x = if (left) r.x0 else r.x1, .y = if (top) r.y0 else r.y1 };
            t.anchor = .{ .x = if (left) r.x1 else r.x0, .y = if (top) r.y1 else r.y0 };
            if (from_side) {
                // A side scales the page axis across it: whichever edge is nearer the press
                const dx = @min(@abs(pt.x - r.x0), @abs(pt.x - r.x1));
                const dy = @min(@abs(pt.y - r.y0), @abs(pt.y - r.y1));
                t.axes = if (dx < dy) .x else .y;
            }
        }
        self.annot_xform = t;
    }

    /// Past the drag threshold: draw the annotation as a picture that follows the pointer,
    /// and the page without it.
    fn activateAnnotTransform(self: *ViewerWindow, t: *AnnotTransform) void {
        t.active = true;
        const doc = self.doc orelse return;
        const scale: f32 = @floatCast(self.layout.zoom * Layout.PT_TO_CSS_PX * self.surface_scale);
        if (doc.renderAnnot(t.ref.page_index, t.ref.obj_num, scale, self.layout.rotation_deg, self.dark_mode)) |pix| {
            t.texture = draw.textureFromRgba(pix.samples, pix.len, pix.width, pix.height, pix.stride, true, &c.tpz_samples_free);
        }
        doc.setHiddenAnnot(t.ref);
        self.invalidateAndRerenderPage(t.ref.page_index);
    }

    fn updateAnnotTransform(self: *ViewerWindow, t: *AnnotTransform, x: f64, y: f64, shift: bool) void {
        const scroll = self.scrollPos();
        const page = t.ref.page_index;
        switch (t.kind) {
            .move => {
                const pt = self.docToClampedPagePt(page, x + scroll.x, y + scroll.y);
                t.dx = pt.x - t.start.x;
                t.dy = pt.y - t.start.y;
            },
            .resize => {
                const pt = self.docToClampedPagePt(page, x + scroll.x, y + scroll.y);
                const a = t.anchor;
                const w = t.corner.x - a.x;
                const h = t.corner.y - a.y;
                if (w == 0.0 or h == 0.0) return;
                // Never flip, nor shrink below a few points
                var sx = @max((pt.x - a.x) / w, 4.0 / @abs(w));
                var sy = @max((pt.y - a.y) / h, 4.0 / @abs(h));
                // Text scales its font; drawings keep their proportions unless Shift is held
                switch (t.axes) {
                    .x => sy = 1.0,
                    .y => sx = 1.0,
                    .both => if (t.annot_type == .free_text or !shift) {
                        sx = @max(sx, sy);
                        sy = sx;
                    },
                }
                if (t.annot_type == .free_text and t.font_size > 0.0) {
                    const size = std.math.clamp(@round(t.font_size * sx * 2.0) / 2.0, MIN_FONT_PT, MAX_FONT_PT);
                    sx = size / t.font_size;
                    sy = sx;
                }
                t.sx = sx;
                t.sy = sy;
            },
            .rotate => {
                const r = self.screenRect(page, t.rect, 0.0) orelse return;
                const cx = r.x + r.w / 2.0;
                const cy = r.y + r.h / 2.0;
                const px: f32 = @floatCast(x);
                const py: f32 = @floatCast(y);
                var angle = std.math.atan2(py - cy, px - cx) - std.math.atan2(t.start.y - cy, t.start.x - cx);
                if (shift) {
                    const step = std.math.degreesToRadians(15.0);
                    angle = @round(angle / step) * step;
                }
                t.angle = angle;
            },
        }
        Canvas.queueDraw(self.canvas);
    }

    /// Apply the dragged change to the document, as one undo step.
    fn applyAnnotTransform(self: *ViewerWindow, t: *AnnotTransform) void {
        t.applied = true;
        const doc = self.doc orelse return;
        doc.setHiddenAnnot(null);
        const page = t.ref.page_index;
        var err_buf: [256]u8 = @splat(0);
        const changed = switch (t.kind) {
            .move => @abs(t.dx) >= 0.5 or @abs(t.dy) >= 0.5,
            .resize => @abs(t.sx - 1.0) > 0.001 or @abs(t.sy - 1.0) > 0.001,
            .rotate => @abs(t.angle) > 0.001,
        };
        if (!changed) return self.invalidateAndRerenderPage(page);

        if (t.kind == .resize and t.annot_type == .free_text) {
            // Text grows with its font, from where its top-left corner lands
            const hit = self.findAnnot(t.ref) orelse return self.invalidateAndRerenderPage(page);
            const r = t.currentRect();
            self.restyleFreeTextAt(hit, hit.annot.font_name, t.font_size * t.sx, hit.annot.color, .{ .x = r.x0, .y = r.y0 }, false);
            return;
        }
        const r = t.rect;
        const m: Matrix = switch (t.kind) {
            .move => .{ .e = t.dx, .f = t.dy },
            .resize => .scaleAbout(t.sx, t.sy, t.anchor.x, t.anchor.y),
            .rotate => .rotateAbout(t.angle, (r.x0 + r.x1) / 2.0, (r.y0 + r.y1) / 2.0),
        };
        const border_scale = if (t.kind == .resize) @sqrt(t.sx * t.sy) else 1.0;
        doc.transformAnnot(page, t.ref.obj_num, m, border_scale, &err_buf) catch {
            self.showErrorToast(&err_buf, "Failed to change annotation");
            return self.invalidateAndRerenderPage(page);
        };
        self.onPageEdited(page);
    }

    fn dropAnnotTransform(self: *ViewerWindow) void {
        const t = self.annot_xform orelse return;
        self.annot_xform = null;
        if (t.texture) |tex| draw.unref(tex);
        if (t.active and !t.applied) {
            if (self.doc) |doc| doc.setHiddenAnnot(null);
            self.invalidateAndRerenderPage(t.ref.page_index);
        }
    }

    fn onCanvasResize(userdata: ?*anyopaque, width: c_int, height: c_int) void {
        const self: *ViewerWindow = cast(*ViewerWindow, userdata orelse return);
        if (width < 1 or height < 1) return;
        const vw: f64 = @floatFromInt(width);
        const vh: f64 = @floatFromInt(height);
        // Re-allocations at the same size (popovers, revealers) need no relayout
        if (vw == self.layout.viewport_width and vh == self.layout.viewport_height) return;

        const old_zoom = self.layout.zoom;
        const old_top = self.layout.rowBand(self.shown_row).top;
        self.layout.setViewport(vw, vh);
        if (!self.layout.continuous) {
            // Slots are a viewport tall: keep the same place in the shown row
            const pos = self.scrollPos();
            self.relayout(pos.x, self.layout.rowBand(self.shown_row).top + (pos.y - old_top));
        } else if (@abs(self.layout.zoom - old_zoom) > 1e-4) {
            const pos = self.scrollPos();
            self.relayout(pos.x, pos.y);
        } else {
            Canvas.setVirtualSize(self.canvas, self.layout.total_width, self.layout.total_height);
            self.scheduleVisibleRenders();
        }
    }

    fn onCanvasScroll(userdata: ?*anyopaque, _: f64, scroll_y: f64) void {
        const self: *ViewerWindow = cast(*ViewerWindow, userdata orelse return);
        self.updatePageIndicator(scroll_y);
        self.scheduleVisibleRenders();
    }

    fn onCanvasScaleChanged(userdata: ?*anyopaque, scale: f64) void {
        const self: *ViewerWindow = cast(*ViewerWindow, userdata orelse return);
        if (@abs(self.surface_scale - scale) < 1e-4) return;
        self.surface_scale = scale;
        self.restartRenders();
    }

    fn onRenderCompletedIdle(userdata: ?*anyopaque) callconv(.c) void {
        const self: *ViewerWindow = cast(*ViewerWindow, userdata orelse return);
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
                &c.tpz_samples_free,
            );
            const k = item.key;
            if (tex) |t| switch (k.target) {
                .thumb => self.sidebar.acceptRender(k.cache_key, t, item.pixmap.len),
                .view => {
                    const page = k.cache_key.page_index;
                    if (page >= visible.start and page < visible.end) redraw = true;
                    self.cache.put(k.cache_key, t, item.pixmap.len) catch draw.unref(t);
                    // The page now shows the moved, resized or turned annotation itself
                    if (self.annot_xform) |x| if (x.applied and x.ref.page_index == page) self.dropAnnotTransform();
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
                cast(*ViewerWindow, userdata orelse return).executeAction(action);
            }
        }.cb;
    }

    fn onSplitViewShowSidebarNotify(sv: *c.AdwOverlaySplitView, _: ?*c.GParamSpec, userdata: ?*anyopaque) callconv(.c) void {
        const self: *ViewerWindow = cast(*ViewerWindow, userdata orelse return);
        const shown = c.adw_overlay_split_view_get_show_sidebar(sv) != 0;
        self.sidebar.setVisible(shown);
    }

    fn popupMenuWhenShown(widget: [*c]c.GtkWidget, _: ?*c.GdkFrameClock, _: ?*anyopaque) callconv(.c) c.gboolean {
        if (c.gtk_widget_get_mapped(widget) == 0 or c.gtk_widget_get_width(widget) == 0) return 1; // G_SOURCE_CONTINUE
        c.gtk_menu_button_popup(cast(*c.GtkMenuButton, widget));
        return 0; // G_SOURCE_REMOVE
    }

    fn onZoomCycleClicked(_: *c.GtkButton, userdata: ?*anyopaque) callconv(.c) void {
        const self: *ViewerWindow = cast(*ViewerWindow, userdata orelse return);
        switch (self.layout.zoom_mode) {
            .fit_width => self.executeAction(.zoom_fit_page),
            .fit_page => self.executeAction(.zoom_reset),
            .manual => self.executeAction(.zoom_fit_width),
        }
    }

    fn onMenuAction(self: *ViewerWindow, name: []const u8) void {
        if (menu_action_map.get(name)) |act| self.executeAction(act);
    }

    fn onAnnotToggleChanged(btn: *c.GtkToggleButton, userdata: ?*anyopaque) callconv(.c) void {
        const self: *ViewerWindow = cast(*ViewerWindow, userdata orelse return);
        if (self.updating_annot_toggle) return;
        const active = c.gtk_toggle_button_get_active(btn) != 0;
        if (active and self.doc == null) {
            self.updating_annot_toggle = true;
            c.gtk_toggle_button_set_active(btn, 0);
            self.updating_annot_toggle = false;
            return;
        }
        self.annot_bar.setRevealed(active);
        if (active) {
            self.showFloating();
        } else {
            self.setAnnotTool(.select);
            self.hideFloatingLater(FLOATING_HIDE_MS);
        }
    }

    /// How long the floating controls stay after the pointer moves away from them
    const FLOATING_HIDE_MS = 1000;
    /// How close the pointer must come to the floating controls to show them
    const FLOATING_REACH = 80.0;

    fn showFloating(self: *ViewerWindow) void {
        if (self.floating_hide_timer != 0) _ = c.g_source_remove(self.floating_hide_timer);
        self.floating_hide_timer = 0;
        if (self.floating_shown) return;
        self.floating_shown = true;
        c.gtk_widget_remove_css_class(self.floating, "tpz-hidden");
        c.gtk_widget_set_can_target(self.floating, 1);
    }

    fn hideFloatingLater(self: *ViewerWindow, delay_ms: c.guint) void {
        if (self.floating_hide_timer != 0) _ = c.g_source_remove(self.floating_hide_timer);
        self.floating_hide_timer = c.g_timeout_add(delay_ms, &onFloatingHideTimeout, self);
    }

    /// The controls stay while they're in use: annotating, or keyboard focus among them
    fn floatingInUse(self: *ViewerWindow) bool {
        if (c.gtk_toggle_button_get_active(self.annot_toggle_btn) != 0) return true;
        const focused = c.gtk_root_get_focus(cast(*c.GtkRoot, self.window)) orelse return false;
        return c.gtk_widget_is_ancestor(focused, self.floating) != 0;
    }

    fn onFloatingHideTimeout(userdata: ?*anyopaque) callconv(.c) c.gboolean {
        const self: *ViewerWindow = cast(*ViewerWindow, userdata orelse return c.G_SOURCE_REMOVE);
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
        const self: *ViewerWindow = cast(*ViewerWindow, userdata orelse return);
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
        const self: *ViewerWindow = cast(*ViewerWindow, userdata orelse return);
        if (self.floating_shown) self.hideFloatingLater(FLOATING_HIDE_MS);
    }

    fn onAnnotBarEvent(userdata: ?*anyopaque, event: AnnotBarEvent) void {
        const self: *ViewerWindow = cast(*ViewerWindow, userdata orelse return);
        switch (event) {
            .tool => |tool| self.setAnnotTool(tool),
            .color => |rgb| self.onAnnotColorChanged(rgb),
            .font => |f| self.onAnnotFontChanged(f.family, f.size),
            .stroke_width => |w| self.onAnnotStrokeWidthChanged(w),
            .undo => self.executeAction(.undo),
            .redo => self.executeAction(.redo),
            .save => self.executeAction(.save_file),
        }
    }

    fn onAnnotColorChanged(self: *ViewerWindow, rgb: [3]f32) void {
        defer self.refocusAfterToolbar();
        if (self.inline_text.isActive()) {
            const t = self.inline_text.target;
            return self.restyleInlineText(t.font_name, t.font_size, rgb);
        }
        if (self.selectedAnnot()) |sel| {
            const a = sel.annot;
            if (a.annot_type == .free_text) return self.restyleFreeText(sel, a.font_name, a.font_size, rgb);
            return self.restyleAnnot(sel, rgb, null);
        }
        switch (self.annot_tool) {
            .highlight, .select => self.highlight_color = rgb,
            .freetext => self.freetext_color = rgb,
            .ink => self.ink_color = rgb,
        }
    }

    fn onAnnotFontChanged(self: *ViewerWindow, family: usize, size_pt: f32) void {
        defer self.refocusAfterToolbar();
        const name = fontNameBuf(family);
        if (self.inline_text.isActive()) {
            return self.restyleInlineText(name, size_pt, self.inline_text.target.color);
        }
        if (self.selectedAnnot()) |sel| {
            if (sel.annot.annot_type == .free_text) return self.restyleFreeText(sel, name, size_pt, sel.annot.color);
            return;
        }
        self.freetext_font_name = name;
        self.freetext_font_size = size_pt;
    }

    fn onAnnotStrokeWidthChanged(self: *ViewerWindow, width_pt: f32) void {
        defer self.refocusAfterToolbar();
        if (self.selectedAnnot()) |sel| {
            if (sel.annot.annot_type == .ink) self.restyleAnnot(sel, null, width_pt);
            return;
        }
        self.ink_stroke_width = width_pt;
    }

    /// Once the toolbar changed the text being typed or the selected annotation, give the
    /// keyboard back to them, so typing, arrow keys and undo carry on.
    fn refocusAfterToolbar(self: *ViewerWindow) void {
        if (self.inline_text.isActive()) {
            self.inline_text.grabFocus();
        } else if (self.selected_annot != null) {
            _ = c.gtk_widget_grab_focus(self.canvas);
        }
    }

    /// Restyle the text being typed. New text sets the Text tool's style for the next too.
    fn restyleInlineText(self: *ViewerWindow, font_name: [16]u8, font_size: f32, color: [3]f32) void {
        var display = color;
        if (self.dark_mode) c.tpz_dark_recolor_rgb(&color, &display);
        self.inline_text.setStyle(font_name, font_size, color, display);
        if (self.inline_text.target.obj_num == 0) {
            self.freetext_font_name = font_name;
            self.freetext_font_size = font_size;
            self.freetext_color = color;
        }
    }

    /// Type on the page: new text at `target`, or the FreeText annotation `target.obj_num`,
    /// which is hidden from the page meanwhile so its text does not show twice.
    fn beginInlineText(self: *ViewerWindow, target: inline_text.Target, initial_text: []const u8) void {
        // The text may live in the page's annotation cache, which the steps below invalidate
        const text = self.allocator.dupe(u8, initial_text) catch return;
        defer self.allocator.free(text);
        self.finishInlineText();
        self.selected_annot = null;
        const doc = self.doc orelse return;
        if (target.obj_num != 0) {
            doc.setHiddenAnnot(.{ .page_index = target.page_index, .obj_num = target.obj_num });
            self.invalidateAndRerenderPage(target.page_index);
        }
        // Show the text in the colour the page will draw it in
        var rgb = target.color;
        if (self.dark_mode) c.tpz_dark_recolor_rgb(&target.color, &rgb);
        self.inline_text.begin(self.canvas, target, text, rgb, &onPlaceInlineText, &onInlineTextDone, self);
        self.syncAnnotBar();
    }

    fn onPlaceInlineText(userdata: ?*anyopaque, _: *c.GtkWidget) void {
        const self: *ViewerWindow = cast(*ViewerWindow, userdata orelse return);
        const t = self.inline_text.target;
        if (t.page_index >= self.layout.pageCount()) return self.inline_text.hide();
        const scroll = self.scrollPos();
        const page = self.layout.page_rects[t.page_index];
        const v = self.layout.pagePtToViewPt(t.page_index, t.x_pt, t.y_pt);
        const px_per_pt = self.layout.zoom * Layout.PT_TO_CSS_PX;
        self.inline_text.allocate(
            page.x - scroll.x + @as(f64, v.x) * px_per_pt,
            page.y - scroll.y + @as(f64, v.y) * px_per_pt,
            @as(f64, t.font_size) * px_per_pt,
            self.layout.rotation_deg,
        );
    }

    /// Esc or Ctrl+Enter in the editor: commit the text and select it, so the arrow keys
    /// move it and Enter edits it again, whatever the tool.
    fn onInlineTextDone(userdata: ?*anyopaque) void {
        const self: *ViewerWindow = cast(*ViewerWindow, userdata orelse return);
        self.selectAnnot(self.commitInlineText());
    }

    fn finishInlineText(self: *ViewerWindow) void {
        _ = self.commitInlineText();
    }

    /// Apply the text typed on the page: add, update or (when emptied) delete the FreeText
    /// annotation.
    /// Returns the text annotation now on the page, if any.
    fn commitInlineText(self: *ViewerWindow) ?Document.AnnotRef {
        const done = self.inline_text.finish(self.allocator) orelse return null;
        defer self.allocator.free(done.text);
        defer self.syncAnnotBar();
        const doc = self.doc orelse return null;
        const t = done.target;
        const editing = t.obj_num != 0;
        if (editing) doc.setHiddenAnnot(null);
        if (t.page_index >= self.layout.page_sizes_pt.len) return null;
        var ref: Document.AnnotRef = .{ .page_index = t.page_index, .obj_num = t.obj_num };

        if (editing and !done.modified) {
            self.invalidateAndRerenderPage(t.page_index);
            return ref;
        }
        if (done.isBlank()) {
            if (!editing) return null;
            var err_buf: [256]u8 = @splat(0);
            doc.deleteAnnot(t.page_index, t.obj_num, &err_buf) catch {
                self.showErrorToast(&err_buf, "Failed to delete text annotation");
                self.invalidateAndRerenderPage(t.page_index);
                return ref;
            };
            self.onPageEdited(t.page_index);
            return null;
        }

        // An empty name makes the C side fall back to "Helv"
        const font_len = std.mem.indexOfScalar(u8, &t.font_name, 0) orelse 0;
        const font_z: [:0]const u8 = t.font_name[0..font_len :0];
        // Where it was typed, even if it runs off the page: the writer saw it do so
        const rect = done.annotRect();
        var err_buf: [256]u8 = @splat(0);
        const result = if (editing)
            doc.updateFreeText(t.page_index, t.obj_num, rect, done.text, font_z, t.font_size, t.color, false, &err_buf)
        else if (doc.addFreeText(t.page_index, rect, done.text, font_z, t.font_size, t.color, &err_buf)) |obj_num| {
            ref.obj_num = obj_num;
        } else |e| e;
        _ = result catch {
            self.showErrorToast(&err_buf, "Failed to save text annotation");
            self.invalidateAndRerenderPage(t.page_index);
            return if (editing) ref else null;
        };
        self.onPageEdited(t.page_index);
        return ref;
    }

    fn beginFieldEdit(self: *ViewerWindow, field: Document.AnnotRef, vx: f64, vy: f64, initial_text: [*:0]const u8) void {
        self.pending_field_edit = field;
        dialogs.showTextPopover(self.canvas, vx, vy, "Edit Form Field", initial_text, ViewerWindow, self, onFieldEditApply);
    }

    fn onFieldEditApply(self: *ViewerWindow, text: [:0]const u8) void {
        const field = self.pending_field_edit orelse return;
        self.pending_field_edit = null;
        const doc = self.doc orelse return;

        var err_buf: [256]u8 = @splat(0);
        doc.setTextWidgetValue(field.page_index, field.obj_num, text, &err_buf) catch {
            self.showErrorToast(&err_buf, "Failed to update form field");
            return;
        };
        self.onPageEdited(field.page_index);
    }

    fn openEditFreeTextByObj(self: *ViewerWindow, page_index: usize, obj_num: i32) void {
        const hit = self.findAnnot(.{ .page_index = page_index, .obj_num = obj_num }) orelse return;
        if (hit.annot.annot_type == .free_text) self.beginFreeTextEdit(page_index, hit.annot);
    }

    fn beginFreeTextEdit(self: *ViewerWindow, page_index: usize, a: PageAnnot) void {
        self.beginInlineText(.{
            .page_index = page_index,
            .x_pt = a.rect.x0,
            .y_pt = a.rect.y0,
            .font_name = a.font_name,
            .font_size = a.font_size,
            .color = a.color,
            .obj_num = a.obj_num,
        }, if (a.contents) |s| s else "");
    }

    fn onSaveAsDialogChosen(self: *ViewerWindow, dest: [:0]const u8) void {
        const doc = self.doc orelse return;
        if (dest.len == 0) return;

        self.watchFile(null);

        var err_buf: [256]u8 = @splat(0);
        doc.save(dest, false, &err_buf) catch {
            self.watchFile(self.current_path);
            self.showErrorToast(&err_buf, "Failed to save PDF");
            return;
        };

        if (self.current_path) |old| self.allocator.free(old);
        if (self.allocator.dupeSentinel(u8, dest, 0)) |dup| {
            self.current_path = dup;
            self.watchFile(dup);
            self.updateWindowTitle();
        } else |_| {
            self.current_path = null;
        }

        self.setDirty(false);
        self.showToast("Saved PDF");
    }

    fn onUnsavedCloseChoice(self: *ViewerWindow, choice: dialogs.UnsavedChoice) void {
        switch (choice) {
            .cancel => return,
            .discard => {},
            // Close only if the save succeeded
            .save => {
                self.saveCurrentFile();
                if (self.dirty) return;
            },
        }
        self.force_close = true;
        c.gtk_window_close(cast(*c.GtkWindow, self.window));
    }

    fn onWindowCloseRequest(_: *c.GtkWindow, userdata: ?*anyopaque) callconv(.c) c.gboolean {
        const self: *ViewerWindow = cast(*ViewerWindow, userdata orelse return 0);
        if (self.force_close) return 0;
        self.finishInlineText();
        if (self.dirty or self.ink.hasPoints()) {
            dialogs.promptUnsavedChanges(cast(*c.GtkWidget, self.window), ViewerWindow, self, onUnsavedCloseChoice);
            return 1;
        }
        return 0;
    }

    fn onSearchToggled(btn: *c.GtkToggleButton, userdata: ?*anyopaque) callconv(.c) void {
        const self: *ViewerWindow = cast(*ViewerWindow, userdata orelse return);
        const active = c.gtk_toggle_button_get_active(btn) != 0;
        if (active == self.in_search) return;
        if (active) self.enterSearch() else self.leaveSearch(true);
    }

    fn onSearchResultChosen(userdata: ?*anyopaque, index: usize) void {
        const self: *ViewerWindow = cast(*ViewerWindow, userdata orelse return);
        self.selectSearchMatch(index);
    }

    fn onSearchChanged(entry: *c.GtkSearchEntry, userdata: ?*anyopaque) callconv(.c) void {
        const self: *ViewerWindow = cast(*ViewerWindow, userdata orelse return);
        const txt_ptr = c.gtk_editable_get_text(cast(*c.GtkEditable, entry));
        self.performSearch(std.mem.span(txt_ptr));
    }

    fn onSearchOptionsChanged(userdata: ?*anyopaque) void {
        const self: *ViewerWindow = cast(*ViewerWindow, userdata orelse return);
        self.performSearch(std.mem.span(c.gtk_editable_get_text(cast(*c.GtkEditable, self.search_entry))));
    }

    fn onSearchStop(_: *c.GtkSearchEntry, userdata: ?*anyopaque) callconv(.c) void {
        const self: *ViewerWindow = cast(*ViewerWindow, userdata orelse return);
        self.leaveSearch(true);
    }

    fn onPageEntryActivate(entry: *c.GtkEntry, userdata: ?*anyopaque) callconv(.c) void {
        const self: *ViewerWindow = cast(*ViewerWindow, userdata orelse return);
        const txt = std.mem.trim(u8, std.mem.span(c.gtk_editable_get_text(cast(*c.GtkEditable, entry))), " \t");
        // A printed label first, as in Papers: "1" is the page labelled 1, after the front matter
        if (self.has_page_labels) {
            if (self.doc) |d| if (d.findPageLabel(txt)) |page| {
                self.jumpToPage(page);
                _ = c.gtk_widget_grab_focus(self.canvas);
                return;
            };
        }
        const page_1 = std.fmt.parseInt(usize, txt, 10) catch {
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
        const self: *ViewerWindow = cast(*ViewerWindow, userdata orelse return 0);

        // If a text entry, text view, or spin button is focused, let text input pass through
        if (c.gtk_window_get_focus(cast(*c.GtkWindow, self.window))) |focused| {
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
            } else if (focused != self.canvas or c.gtk_widget_is_ancestor(focused, self.annot_bar.widget()) != 0) {
                if ((state & keymap.Mod.CONTROL) == 0) return 0;
            }
        }

        if ((keyval == keymap.Key.Return or keyval == keymap.Key.Escape) and self.ink.hasPoints()) {
            self.commitInkSession();
            return 1;
        }
        if (self.selected_annot != null) {
            if (self.onSelectedAnnotKey(keyval, state)) return 1;
        }
        if (keyval == keymap.Key.Escape) {
            if (self.sel_rects.len > 0) {
                self.clearSelection();
                Canvas.queueDraw(self.canvas);
                return 1;
            }
            if (self.in_search) {
                self.leaveSearch(false);
                return 1;
            }
            if (self.annot_tool != .select) {
                self.setAnnotTool(.select);
                return 1;
            }
        }

        const action = keymap.mapKey(keyval, state);
        if (action == .none) return 0;
        self.executeAction(action);
        return 1;
    }

    fn onSidebarJump(userdata: ?*anyopaque, page_index: usize, y_pt: f32) void {
        const self: *ViewerWindow = cast(*ViewerWindow, userdata orelse return);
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
        const self: *ViewerWindow = cast(*ViewerWindow, userdata orelse return);
        self.context_annot = .{ .page_index = page_index, .obj_num = obj_num };
        self.pointer_x = self.layout.viewport_width * 0.5;
        self.pointer_y = 140.0;
        self.jumpToLocation(page_index, y_pt, false);
        menus.showAnnotListContextMenu(list_widget, anchor_parent, x, y, is_freetext);
    }

    fn onFileChangedOnDisk(userdata: ?*anyopaque) void {
        const self: *ViewerWindow = cast(*ViewerWindow, userdata orelse return);
        if (self.dirty) {
            self.showToast("File changed on disk (unsaved edits preserved)");
            return;
        }
        self.reloadCurrentFile();
    }

    fn onPasswordSubmitted(self: *ViewerWindow, pw: [:0]const u8) void {
        const path = self.pending_pw_path orelse return;
        self.pending_pw_path = null;
        defer self.allocator.free(path);
        self.loadFileInternal(path, pw, false);
    }

    fn onPointerMotion(_: *c.GtkEventControllerMotion, x: f64, y: f64, userdata: ?*anyopaque) callconv(.c) void {
        const self: *ViewerWindow = cast(*ViewerWindow, userdata orelse return);
        self.pointer_x = x;
        self.pointer_y = y;

        // Mid-drag, the cursor stays what it was when the drag began
        const dragging = if (self.annot_xform) |t| !t.applied else false;
        const handle = if (dragging) self.hover_handle else self.handleAt(x, y);
        if (!std.meta.eql(handle, self.hover_handle)) {
            self.hover_handle = handle;
            self.updateCanvasCursor();
        }
        if (dragging) return;
        const hover: Hover = switch (self.annot_tool) {
            .select => if (self.annotAtViewport(x, y, false)) |hit|
                (if (hit.annot.isMovable()) .movable else .clickable)
            else if (self.linkAtViewport(x, y) != null) .clickable else if (self.textAtViewport(x, y)) .text else if (self.imageAtViewport(x, y) != null) .image else .none,
            .freetext => if (self.freeTextAtViewport(x, y) != null) .clickable else .none,
            else => .none,
        };
        if (hover != self.hover) {
            self.hover = hover;
            self.updateCanvasCursor();
        }
    }

    fn onCanvasClick(gesture: *c.GtkGestureClick, n_press: c_int, x: f64, y: f64, userdata: ?*anyopaque) callconv(.c) void {
        const self: *ViewerWindow = cast(*ViewerWindow, userdata orelse return);
        const button = c.gtk_gesture_single_get_current_button(cast(*c.GtkGestureSingle, gesture));
        if (button == 8) {
            self.executeAction(.history_back);
            return;
        }
        if (button == 9) {
            self.executeAction(.history_forward);
            return;
        }
        // Clicks on the inline editor are its own, and the selection handles start a drag
        if (self.inline_text.contains(x, y)) return;
        if (button == 1) {
            if (self.handleAt(x, y) != null) return;
            if (self.annot_xform) |t| if (!t.applied and t.kind != .move) return;
        }
        // With the Text tool, clicking existing text edits it
        if (button == 1 and self.annot_tool == .freetext) {
            if (self.freeTextAtViewport(x, y)) |hit| {
                if (!self.inline_text.isActive() or hit.annot.obj_num != self.inline_text.target.obj_num) {
                    self.beginFreeTextEdit(hit.page_index, hit.annot);
                    return;
                }
            }
        }
        if (self.inline_text.isActive()) {
            // A click elsewhere finishes typing
            self.finishInlineText();
            if (button == 1 and self.annot_tool == .freetext) return;
        }
        if (button == 3) {
            if (self.context_link_uri) |old| {
                self.allocator.free(old);
                self.context_link_uri = null;
            }
            var has_ext_link = false;
            if (self.linkAtViewport(x, y)) |lnk| {
                switch (lnk.target) {
                    .external => |uri| {
                        if (self.allocator.dupeSentinel(u8, uri, 0)) |dup| {
                            self.context_link_uri = dup;
                            has_ext_link = true;
                        } else |_| {}
                    },
                    .internal => {},
                }
            }

            self.context_annot = null;
            var annot_is_freetext = false;
            if (self.annotAtViewport(x, y, false)) |hit_a| {
                self.context_annot = .{ .page_index = hit_a.page_index, .obj_num = hit_a.annot.obj_num };
                annot_is_freetext = (hit_a.annot.annot_type == .free_text);
            }

            // An image under the pointer can be copied or saved, at its own size
            self.context_image = null;
            if (self.hitTestViewport(x, y)) |hit| {
                if (self.doc) |doc| if (doc.imageAt(hit.page_index, hit.x_pt, hit.y_pt)) {
                    self.context_image = .{ .page_index = hit.page_index, .x_pt = hit.x_pt, .y_pt = hit.y_pt };
                };
            }

            menus.showContextMenu(self.window, self.canvas, x, y, .{
                .has_selection = self.sel_rects.len > 0,
                .has_external_link = has_ext_link,
                .has_annot = self.context_annot != null,
                .annot_is_freetext = annot_is_freetext,
                .has_image = self.context_image != null,
                .can_go_back = self.history.canGoBack(),
                .can_go_forward = self.history.canGoForward(),
            });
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
            const hit = self.hitTestViewport(x, y) orelse return;
            self.beginInlineText(.{
                .page_index = hit.page_index,
                .x_pt = hit.x_pt,
                .y_pt = hit.y_pt,
                .font_name = self.freetext_font_name,
                .font_size = self.freetext_font_size,
                .color = self.freetext_color,
            }, "");
            return;
        }

        if (self.annot_tool != .select) return;

        // Interactive AcroForm widgets & double-click FreeText editing in Select mode
        const hit_annot = self.annotAtViewport(x, y, true);
        if (hit_annot) |hit_a| {
            if (hit_a.annot.annot_type == .widget and !hit_a.annot.is_readonly) {
                const doc = self.doc orelse return;
                switch (hit_a.annot.widget_type) {
                    .checkbox, .radiobutton => {
                        var err_buf: [256]u8 = @splat(0);
                        doc.toggleWidget(hit_a.page_index, hit_a.annot.obj_num, &err_buf) catch {
                            self.showErrorToast(&err_buf, "Failed to toggle form field");
                            return;
                        };
                        self.onPageEdited(hit_a.page_index);
                        return;
                    },
                    .text => {
                        self.beginFieldEdit(
                            .{ .page_index = hit_a.page_index, .obj_num = hit_a.annot.obj_num },
                            x,
                            y,
                            if (hit_a.annot.contents) |s| s.ptr else "",
                        );
                        return;
                    },
                    else => {},
                }
            } else if (hit_a.annot.annot_type == .free_text and n_press == 2) {
                self.beginFreeTextEdit(hit_a.page_index, hit_a.annot);
                return;
            }
        }

        // Select the annotation clicked, or nothing when clicking elsewhere
        self.selectAnnot(if (hit_annot) |h| if (h.annot.annot_type != .widget)
            .{ .page_index = h.page_index, .obj_num = h.annot.obj_num }
        else
            null else null);

        if (self.linkAtViewport(x, y)) |lnk| {
            switch (lnk.target) {
                .internal => |dest| self.jumpToLocation(dest.page, dest.y_pt, true),
                .external => |uri| ui.launchUri(cast(*c.GtkWindow, self.window), uri.ptr),
            }
        }
    }

    fn onCtrlScroll(
        ctrl: *c.GtkEventControllerScroll,
        _: f64,
        dy: f64,
        userdata: ?*anyopaque,
    ) callconv(.c) c.gboolean {
        const self: *ViewerWindow = cast(*ViewerWindow, userdata orelse return 0);
        const mods = c.gtk_event_controller_get_current_event_state(cast(*c.GtkEventController, ctrl));
        if ((mods & keymap.Mod.CONTROL) == 0) return 0;

        // Smooth zoom factor for both discrete wheel ticks and smooth touchpad scroll
        const factor = std.math.pow(f64, 1.12, -dy);
        self.applyZoom(.manual, self.layout.zoom * factor, self.pointer_x, self.pointer_y);
        return 1;
    }

    fn onFlipScroll(ctrl: *c.GtkEventControllerScroll, _: f64, dy: f64, userdata: ?*anyopaque) callconv(.c) c.gboolean {
        const self: *ViewerWindow = cast(*ViewerWindow, userdata orelse return 0);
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
        const self: *ViewerWindow = cast(*ViewerWindow, userdata orelse return);
        self.flip_accum = 0.0;
        self.flip_blocked = false;
    }

    fn onPinchBegin(_: *c.GtkGestureZoom, _: ?*c.GdkEventSequence, userdata: ?*anyopaque) callconv(.c) void {
        const self: *ViewerWindow = cast(*ViewerWindow, userdata orelse return);
        self.pinch_start_zoom = self.layout.zoom;
    }

    fn onPinchScaleChanged(gesture: *c.GtkGestureZoom, scale: f64, userdata: ?*anyopaque) callconv(.c) void {
        const self: *ViewerWindow = cast(*ViewerWindow, userdata orelse return);
        var cx: f64 = self.layout.viewport_width * 0.5;
        var cy: f64 = self.layout.viewport_height * 0.5;
        _ = c.gtk_gesture_get_bounding_box_center(cast(*c.GtkGesture, gesture), &cx, &cy);
        self.applyZoom(.manual, self.pinch_start_zoom * scale, cx, cy);
    }

    fn onDragBegin(_: *c.GtkGestureDrag, _: f64, _: f64, userdata: ?*anyopaque) callconv(.c) void {
        const self: *ViewerWindow = cast(*ViewerWindow, userdata orelse return);
        const pos = Canvas.getScroll(self.canvas);
        self.drag_start_scroll_x = pos.x;
        self.drag_start_scroll_y = pos.y;
    }

    fn onSelectDragBegin(_: *c.GtkGestureDrag, start_x: f64, start_y: f64, userdata: ?*anyopaque) callconv(.c) void {
        const self: *ViewerWindow = cast(*ViewerWindow, userdata orelse return);
        self.sel_dragging = false;
        self.sel_start_vx = start_x;
        self.sel_start_vy = start_y;

        if (self.layout.pageCount() == 0) return;
        // The selection's handles resize or turn it, whatever the tool
        if (self.handleAt(start_x, start_y)) |h| {
            const sel = self.selectedAnnot() orelse return;
            self.beginAnnotTransform(sel, if (h == .rotate) .rotate else .resize, h == .edge, start_x, start_y);
            return;
        }
        if (self.annot_tool == .freetext) return;

        const hit = self.hitTestViewport(start_x, start_y) orelse {
            self.clearSelection();
            Canvas.queueDraw(self.canvas);
            return;
        };

        // Ink freehand drawing tool (proximity-grouped multi-stroke sessions)
        if (self.annot_tool == .ink) {
            const pt: PointPt = .{ .x = hit.x_pt, .y = hit.y_pt };
            // A stroke away from the current drawing starts a new annotation
            if (self.ink.page != null and !self.ink.isNear(hit.page_index, pt, INK_GROUP_PROXIMITY_PT)) {
                self.commitInkSession();
            }
            self.ink.beginStroke(self.allocator, hit.page_index, pt) catch return;
            Canvas.queueDraw(self.canvas);
            return;
        }

        // In Select mode, check if user is starting a drag on an existing FreeText or Ink annotation
        if (self.annot_tool == .select) {
            if (self.annotAtViewport(start_x, start_y, false)) |hit_a| {
                if (hit_a.annot.isMovable()) {
                    self.beginAnnotTransform(hit_a, .move, false, start_x, start_y);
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

    fn docToClampedPagePt(self: *const ViewerWindow, page: usize, doc_x: f64, doc_y: f64) PointPt {
        const rect = self.layout.page_rects[page];
        const inv_scale = 1.0 / (self.layout.zoom * Layout.PT_TO_CSS_PX);
        const vx: f32 = @floatCast(std.math.clamp(doc_x - rect.x, 0.0, rect.width) * inv_scale);
        const vy: f32 = @floatCast(std.math.clamp(doc_y - rect.y, 0.0, rect.height) * inv_scale);
        return self.layout.viewPtToPagePt(page, vx, vy);
    }

    fn onSelectDragUpdate(gesture: *c.GtkGestureDrag, offset_x: f64, offset_y: f64, userdata: ?*anyopaque) callconv(.c) void {
        const self: *ViewerWindow = cast(*ViewerWindow, userdata orelse return);
        // Move, resize or turn an annotation
        if (self.annot_xform) |*t| if (!t.applied) {
            if (!t.active) {
                if (@abs(offset_x) < 4.0 and @abs(offset_y) < 4.0) return;
                self.activateAnnotTransform(t);
            }
            const mods = c.gtk_event_controller_get_current_event_state(cast(*c.GtkEventController, gesture));
            self.updateAnnotTransform(t, self.sel_start_vx + offset_x, self.sel_start_vy + offset_y, (mods & keymap.Mod.SHIFT) != 0);
            return;
        };
        const doc = self.doc orelse return;

        const scroll = self.scrollPos();
        const sx = scroll.x;
        const sy = scroll.y;
        const doc_x = self.sel_start_vx + offset_x + sx;
        const doc_y = self.sel_start_vy + offset_y + sy;

        // Ink stroke drag
        if (self.annot_tool == .ink and self.ink.dragging) {
            const page = self.ink.page orelse return;
            const pt = self.docToClampedPagePt(page, doc_x, doc_y);
            const added = self.ink.addPoint(self.allocator, pt) catch return;
            if (added) Canvas.queueDraw(self.canvas);
            return;
        }

        const page = self.sel_page orelse return;
        if (!self.sel_dragging and @abs(offset_x) < 4.0 and @abs(offset_y) < 4.0) return;
        self.sel_dragging = true;

        const pt = self.docToClampedPagePt(page, doc_x, doc_y);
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
        Canvas.queueDraw(self.canvas);
    }

    fn onSelectDragEnd(_: *c.GtkGestureDrag, _: f64, _: f64, userdata: ?*anyopaque) callconv(.c) void {
        const self: *ViewerWindow = cast(*ViewerWindow, userdata orelse return);

        // Finalize single ink stroke within the current proximity-grouped session
        if (self.annot_tool == .ink and self.ink.dragging) {
            self.ink.endStroke(self.allocator);
            self.updateUndoRedoState();
            Canvas.queueDraw(self.canvas);
            return;
        }

        // Apply the moved, resized or turned annotation
        if (self.annot_xform) |*t| if (!t.applied) {
            if (t.active) {
                self.applyAnnotTransform(t);
            } else {
                self.dropAnnotTransform();
            }
            Canvas.queueDraw(self.canvas);
            return;
        };

        // In Highlight tool mode, immediately commit the selected text as a PDF Highlight annotation
        if (self.annot_tool == .highlight and self.sel_dragging and self.sel_rects.len > 0) {
            self.sel_dragging = false;
            self.highlightCurrentSelection();
            return;
        }

        if (!self.sel_dragging and self.sel_rects.len > 0) {
            self.clearSelection();
            Canvas.queueDraw(self.canvas);
        }
        self.sel_dragging = false;
    }

    fn onDragUpdate(_: *c.GtkGestureDrag, offset_x: f64, offset_y: f64, userdata: ?*anyopaque) callconv(.c) void {
        const self: *ViewerWindow = cast(*ViewerWindow, userdata orelse return);
        Canvas.setScroll(
            self.canvas,
            self.drag_start_scroll_x - offset_x,
            self.drag_start_scroll_y - offset_y,
        );
    }

    /// A drag from an image starts dragging it out, as a file written to the cache folder as
    /// extracted (an embedded JPEG stays one). Only as a file, unless the preferences say
    /// otherwise: offered image data, Files and others turn into a texture and save as PNG.
    /// Text and annotations under the pointer keep their own drags (a scanned page's text
    /// layer covers its image).
    fn onImageDragPrepare(source: *c.GtkDragSource, x: f64, y: f64, userdata: ?*anyopaque) callconv(.c) ?*c.GdkContentProvider {
        const self: *ViewerWindow = cast(*ViewerWindow, userdata orelse return null);
        if (self.annot_tool != .select or self.textAtViewport(x, y)) return null;
        if (self.annotAtViewport(x, y, false) != null) return null;
        const hit = self.imageAtViewport(x, y) orelse return null;
        const doc = self.doc orelse return null;
        const img = doc.extractImage(hit.page_index, hit.x_pt, hit.y_pt) catch return null;
        defer Document.freeBytes(img.bytes);

        const bytes = c.g_bytes_new(img.bytes.ptr, img.bytes.len);
        defer c.g_bytes_unref(bytes);
        const texture = c.gdk_texture_new_from_bytes(bytes, null) orelse return null;
        defer c.g_object_unref(texture);
        setDragIcon(source, texture);

        const mime: [*:0]const u8 = if (img.format == .jpeg) "image/jpeg" else "image/png";
        const file = self.writeDragFile(img, hit.page_index) orelse {
            // Without a file, the bytes as extracted
            return c.gdk_content_provider_new_for_bytes(mime, bytes);
        };
        defer c.g_object_unref(file);
        var files = [_]*c.GFile{file};
        const list = c.gdk_file_list_new_from_array(@ptrCast(&files), 1);
        defer c.g_boxed_free(c.gdk_file_list_get_type(), list);
        const file_provider = c.gdk_content_provider_new_typed(c.gdk_file_list_get_type(), list).?;
        if (!settings.current.drag_image_data) return file_provider;
        var providers = [_]*c.GdkContentProvider{ file_provider, c.gdk_content_provider_new_for_bytes(mime, bytes).? };
        return c.gdk_content_provider_new_union(@ptrCast(&providers), providers.len);
    }

    /// The picture under the pointer while dragging: the image, scaled down to fit
    fn setDragIcon(source: *c.GtkDragSource, texture: *c.GdkTexture) void {
        const tw: f32 = @floatFromInt(c.gdk_texture_get_width(texture));
        const th: f32 = @floatFromInt(c.gdk_texture_get_height(texture));
        const scale = @min(1.0, DRAG_ICON_PX / @max(tw, th));
        const w = @max(1.0, tw * scale);
        const h = @max(1.0, th * scale);
        const snap = c.gtk_snapshot_new();
        const bounds: c.graphene_rect_t = .{ .origin = .{ .x = 0, .y = 0 }, .size = .{ .width = w, .height = h } };
        c.gtk_snapshot_append_texture(snap, texture, &bounds);
        const size: c.graphene_size_t = .{ .width = w, .height = h };
        const paintable = c.gtk_snapshot_free_to_paintable(snap, &size) orelse return;
        defer c.g_object_unref(paintable);
        c.gtk_drag_source_set_icon(source, paintable, @intFromFloat(w / 2), @intFromFloat(h / 2));
    }

    /// Write a dragged image to the cache folder, named as Save Image As would name it
    fn writeDragFile(self: *ViewerWindow, img: ExtractedImage, page_index: usize) ?*c.GFile {
        const base = std.Io.Dir.path.basename(self.current_path orelse "document.pdf");
        const stem = if (std.mem.lastIndexOfScalar(u8, base, '.')) |dot| base[0..dot] else base;
        var path_buf: [std.fs.max_path_bytes]u8 = undefined;
        const dir = std.mem.printSentinel(&path_buf, "{s}/trapezist/images", .{std.mem.span(c.g_get_user_cache_dir())}, 0) catch return null;
        if (c.g_mkdir_with_parents(dir.ptr, 0o700) != 0) return null;
        var file_buf: [std.fs.max_path_bytes]u8 = undefined;
        const path = std.mem.printSentinel(&file_buf, "{s}/{s}-page-{d}.{s}", .{ dir, stem, page_index + 1, img.format.extension() }, 0) catch return null;
        if (c.g_file_set_contents(path.ptr, img.bytes.ptr, @intCast(img.bytes.len), null) == 0) return null;
        return c.g_file_new_for_path(path.ptr);
    }

    fn onFileDrop(
        target: *c.GtkDropTarget,
        value: *const c.GValue,
        _: f64,
        _: f64,
        userdata: ?*anyopaque,
    ) callconv(.c) c.gboolean {
        const self: *ViewerWindow = cast(*ViewerWindow, userdata orelse return 0);
        // An image dragged out of a document isn't one to open
        if (c.gtk_drop_target_get_current_drop(target)) |drop| {
            if (c.gdk_drop_get_drag(drop) != null) return 0;
        }
        const obj = c.g_value_get_object(value) orelse return 0;
        return @intFromBool(self.openGFile(cast(*c.GFile, obj)));
    }

    fn onFileDialogFinished(
        source: ?*c.GObject,
        result: ?*c.GAsyncResult,
        userdata: ?*anyopaque,
    ) callconv(.c) void {
        const self: *ViewerWindow = cast(*ViewerWindow, userdata orelse return);
        const dialog: *c.GtkFileDialog = cast(*c.GtkFileDialog, source orelse return);
        var gerr: ?*c.GError = null;
        const gfile = c.gtk_file_dialog_open_finish(dialog, result, &gerr);
        if (gerr) |e| {
            c.g_error_free(e);
            return;
        }
        if (gfile) |f| {
            defer c.g_object_unref(f);
            _ = self.openGFile(f);
        }
    }

    fn onWindowDestroy(_: *c.GtkWidget, userdata: ?*anyopaque) callconv(.c) void {
        const self: *ViewerWindow = cast(*ViewerWindow, userdata orelse return);
        if (self.zoom_label_idle != 0) _ = c.g_source_remove(self.zoom_label_idle);
        self.zoom_label_idle = 0;
        if (self.floating_hide_timer != 0) _ = c.g_source_remove(self.floating_hide_timer);
        self.floating_hide_timer = 0;
        if (self.pending_pw_path) |p| {
            self.allocator.free(p);
            self.pending_pw_path = null;
        }
        self.closeDocument(false);
        self.annot_bar.destroy();
        self.ink.deinit(self.allocator);
        self.ink_screen_scratch.deinit(self.allocator);
        self.sidebar.deinit();
        self.history.deinit();
        self.search.deinit();
        self.completed_scratch.deinit(self.allocator);
        self.cache.deinit();
        self.layout.deinit();
        self.allocator.destroy(self);
    }
};
