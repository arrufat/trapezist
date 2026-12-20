const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const c = @import("c");

const Document = @import("core").Document;
const PageLink = Document.PageLink;
const SelectionRect = Document.SelectionRect;
const RenderedPixmap = Document.RenderedPixmap;
const Layout = @import("core").Layout;
const geometry = @import("core").geometry;
const ZoomMode = Layout.ZoomMode;
const PointPt = geometry.PointPt;
const Renderer = @import("Renderer.zig");
const CacheKey = @import("core").cache.CacheKey;
const CompletedRender = Renderer.CompletedRender;
const JumpHistory = @import("Window/JumpHistory.zig");
const Sidebar = @import("Sidebar.zig");
const Annotator = @import("Annotator.zig");
const InlineText = Annotator.InlineText;
const Session = @import("Window/Session.zig");
const Tab = @import("Window/Tab.zig");
const Tabs = @import("Window/Tabs.zig");
const ImageActions = @import("Window/ImageActions.zig");
const TableActions = @import("Window/TableActions.zig");
const FormDataActions = @import("Window/FormDataActions.zig");
const Tools = @import("Window/Tools.zig");
const Cropping = @import("Window/Cropping.zig");
const Comparing = @import("Window/Comparing.zig");
const Recognizing = @import("Window/Recognizing.zig");
const Progress = @import("Window/Progress.zig");
const Bookmarks = @import("Window/Bookmarks.zig");
const Find = @import("Window/Find.zig");
const HeaderSearch = @import("Window/HeaderSearch.zig");
const TextSelection = @import("Window/TextSelection.zig");
const StartPage = @import("Window/StartPage.zig");
const Preview = @import("Window/Preview.zig");
const PageZoom = @import("Window/PageZoom.zig");
const recents = @import("recents.zig");
const covers = @import("covers.zig");
const keymap = @import("keymap.zig");
const shortcuts = @import("shortcuts.zig");
const ui = @import("ui.zig");
const i18n = @import("i18n.zig");
const tr = i18n.tr;
const draw = @import("draw.zig");
const Canvas = @import("Canvas.zig");
const PagePane = @import("PagePane.zig");
const dialogs = @import("dialogs.zig");
const crop = @import("crop.zig");
const recognize = @import("recognize.zig");
const properties = @import("properties.zig");
const settings = @import("settings.zig");
const signatures = @import("signatures.zig");
const SignWithCertificate = @import("signatures/SignWithCertificate.zig");
const remove_signature = @import("signatures/remove.zig");
const Signing = @import("signatures/Signing.zig");
const signature_status = @import("signatures/status.zig");
const decorations = @import("decorations.zig");
const BookFont = @import("Window/BookFont.zig");
const menus = @import("menus.zig");
const print = @import("print.zig");
const PageGrid = @import("PageGrid.zig");
const numbering = @import("numbering.zig");
const watermarks = @import("watermarks.zig");
const cast = ui.cast;
const connect = ui.connect;

const DEFAULT_CACHE_BYTES: usize = 96 * 1024 * 1024;
const THUMB_CACHE_BYTES: usize = 32 * 1024 * 1024;
const SCROLL_STEP_PX: f64 = 72.0;
const ZOOM_STEP_FACTOR: f64 = 1.15;

const Window = @This();

/// clickable: a link or annotation (Select tool), or text (Text tool)
const Hover = enum { none, clickable, movable, text, image };

const FlipDir = enum { next, prev };

/// Touchpad scrolling past a row's edge that flips to the next row, in CSS px
const FLIP_THRESHOLD_PX: f64 = 80.0;

allocator: Allocator,
io: Io,

window: *c.AdwApplicationWindow,
toast_overlay: *c.AdwToastOverlay,
split_view: *c.AdwOverlaySplitView,
/// The split view's sidebar: the document's, or the start page's details
sidebar_stack: *c.GtkStack,
toolbar_view: *c.AdwToolbarView,
/// What a signed document's signatures say together, once checked on opening it
signed_toast: ?*c.AdwToast = null,
window_title: *c.AdwWindowTitle,
/// Shows `window_title`, `view_switch` over the start page, or `header_search` while
/// searching
title_stack: *c.GtkStack,
/// Collection | Recents
view_switch: *c.AdwToggleGroup,
/// The document's search, or the start page's
header_search: HeaderSearch,
stack: *c.GtkStack,
canvas: *c.GtkWidget,
/// The old version left of the pages while comparing, each half the width
compare_split: *c.GtkBox,
/// The pages, with what floats over them
viewer_overlay: *c.GtkOverlay,
/// In the header while comparing
compare_done: *c.GtkWidget,
compare_sync: *c.GtkToggleButton,
page_entry: *c.GtkEntry,
page_total_label: *c.GtkLabel,
/// In the sidebar's header
main_menu_btn: *c.GtkMenuButton,
/// The same menu in the start page's sidebar
start_menu_btn: *c.GtkMenuButton,
zoom_button: *c.GtkButton,
/// Zoom buttons and annotation toolbar over the page; fade in when the pointer nears
floating: *c.GtkWidget,
floating_shown: bool = true,
floating_hide_timer: c.guint = 0,
annot_bar: *Annotator.Bar,
progress: Progress,
/// Has the text size and typeface for books
doc_menu_btn: *c.GtkWidget,
/// Holds the page indicator, hidden without a document; narrow windows hide the indicator
page_slot: *c.GtkWidget,
/// Leaves Organize Pages
organize_done: *c.GtkWidget,
/// Shown without a document
start_page: StartPage,
/// The selected recent document, in the start page's sidebar
preview: Preview,
/// Between a card on the start page and its page in the view
page_zoom: PageZoom,
sidebar: *Sidebar,
/// Organize Pages, shown in place of the page view; created on demand
page_grid: ?*PageGrid = null,

/// The shown tab's document; the other tabs keep theirs
doc: ?*Document = null,
renderer: ?*Renderer = null,
/// The shown tab, or with no document the start page's, which the next document opens in
tab: *Tab,
tabs: Tabs,
annotator: Annotator = .{},
selection: TextSelection = .{},
images: ImageActions = .{},
tables: TableActions = .{},
/// The Tools menu's rewrites of the PDF
tools: Tools = .{},
cropping: Cropping = .{},
comparing: Comparing = .{},
recognizing: Recognizing = .{},
/// Signing with a certificate, its network steps on threads
signing: ?*Signing = null,
/// The latest signature being taken out of the file
removing: ?*remove_signature.Removal = null,
bookmarks: Bookmarks = .{},
layout: Layout,
cache: ui.TextureCache,
/// Thumbnails at both the sidebar's and Organize Pages' sizes; either stands in until
/// the other renders
thumbs: ui.TextureCache,
history: JumpHistory,
find: Find,
/// Pending zoom label update, see `updateZoomLabel`
zoom_label_idle: c.guint = 0,
/// Lists the annotations and links that pages on screen were drawn without
page_info_idle: c.guint = 0,
/// Saves where reading is once scrolling stops
position_timer: c.guint = 0,
/// The page whose picture the start page shows on hover, for this document
pictured_page: ?usize = null,
/// Where reading was asked to go back to before the pages were first on screen, which is
/// where they are till then: a document opened with others, before the window shows
unshown_position: ?recents.Position = null,
/// Where the primary-button drag began (widget px)
press_x: f64 = 0.0,
press_y: f64 = 0.0,
context_link_uri: ?[:0]u8 = null,
context_annot: ?Document.AnnotRef = null,
/// The signature a menu is for, by its field's widget
context_signature: ?i32 = null,
/// Page point the context menu opened at, for a new note
context_point: ?struct { page: usize, at: PointPt } = null,
/// Where the page menu opened on a PDF, for a new bookmark
bookmark_point: ?struct { page: usize, y_pt: f32 } = null,
/// The page whose thumbnail the sidebar's menu was opened on
context_page: usize = 0,
/// Where the PDFs being chosen are to be inserted
insert_at: usize = 0,
/// The page Crop Margins, Recognize Text, Add Watermark or Add Bates Numbers was asked
/// about
crop_page: usize = 0,
/// Open Properties dialog (weak), closed with its document
properties_dialog: ?*c.GtkWindow = null,
completed_scratch: std.ArrayList(CompletedRender) = .empty,

surface_scale: f64 = 1.0,
chrome_visible: bool = true,
dark_mode: bool = false,
/// Outline every link
show_links: bool = false,
/// Not continuous: a page of the shown row
shown_row: usize = 0,
/// Touchpad scroll past the shown row's edge, accumulated towards a flip
flip_accum: f64 = 0.0,
/// A touchpad gesture flipped a row; no more flips until it ends
flip_blocked: bool = false,
/// What the pointer is over, for the cursor
hover: Hover = .none,
last_reported_page: usize = std.math.maxInt(usize),
/// Outline entry being read, shown under the title
chapter: ?usize = null,
/// The outline's headings by scroll position, for layout `chapter_marks_gen`
chapter_marks: std.ArrayList(ChapterMark) = .empty,
chapter_marks_gen: ?u32 = null,

// Gesture & pointer tracking
/// The pointer is over the canvas
pointer_inside: bool = false,
pointer_x: f64 = 0.0,
pointer_y: f64 = 0.0,
pinch_start_zoom: f64 = 1.0,
drag_start_scroll_x: f64 = 0.0,
drag_start_scroll_y: f64 = 0.0,
/// The page is being moved with the middle button
panning: bool = false,

/// A window, hidden until `reveal`
pub fn create(allocator: Allocator, io: Io, app: *c.AdwApplication) !*Window {
    const self = try allocator.create(Window);
    errdefer allocator.destroy(self);

    const win_widget = c.adw_application_window_new(cast(*c.GtkApplication, app));
    const win: *c.AdwApplicationWindow = cast(*c.AdwApplicationWindow, win_widget);
    c.gtk_window_set_default_size(cast(*c.GtkWindow, win), settings.current.window_width, settings.current.window_height);
    if (settings.current.window_maximized) c.gtk_window_maximize(cast(*c.GtkWindow, win));
    c.gtk_window_set_title(cast(*c.GtkWindow, win), "Trapezist");

    const toast_overlay: *c.AdwToastOverlay = cast(*c.AdwToastOverlay, c.adw_toast_overlay_new());
    const split_view: *c.AdwOverlaySplitView = cast(*c.AdwOverlaySplitView, c.adw_overlay_split_view_new());

    const sidebar = try Sidebar.create(allocator, io, &self.thumbs, null, &onSidebarEvent, self);
    errdefer sidebar.deinit();
    const sidebar_stack: *c.GtkStack = cast(*c.GtkStack, c.gtk_stack_new());
    _ = c.gtk_stack_add_named(sidebar_stack, sidebar.root, "document");
    c.adw_overlay_split_view_set_sidebar(split_view, cast(*c.GtkWidget, sidebar_stack));

    const toolbar_view: *c.AdwToolbarView = cast(*c.AdwToolbarView, c.adw_toolbar_view_new());
    c.adw_toolbar_view_set_top_bar_style(toolbar_view, c.ADW_TOOLBAR_RAISED);
    const header_bar: *c.AdwHeaderBar = cast(*c.AdwHeaderBar, c.adw_header_bar_new());
    // The document's title, or "Recent Documents"; the sidebar has the app's name
    const window_title: *c.AdwWindowTitle = cast(*c.AdwWindowTitle, c.adw_window_title_new("", ""));
    // or, searching, the search entry: the document's, or the recent documents'
    const title_stack: *c.GtkStack = cast(*c.GtkStack, c.gtk_stack_new());
    // As wide as what it shows, so the title doesn't keep narrow windows as wide as the entry
    c.gtk_stack_set_hhomogeneous(title_stack, 0);
    _ = c.gtk_stack_add_named(title_stack, cast(*c.GtkWidget, window_title), "title");
    var header_search: HeaderSearch = .create();
    errdefer header_search.deinit();
    const search_clamp = c.adw_clamp_new();
    c.adw_clamp_set_maximum_size(cast(*c.AdwClamp, search_clamp), 400);
    c.adw_clamp_set_child(cast(*c.AdwClamp, search_clamp), header_search.root);
    _ = c.gtk_stack_add_named(title_stack, search_clamp, "search");
    // What the start page lists
    const view_switch = cast(*c.AdwToggleGroup, c.adw_toggle_group_new());
    for ([_][2][*:0]const u8{ .{ "collection", tr("Collection") }, .{ "recents", tr("Recents") } }) |t| {
        const toggle = c.adw_toggle_new();
        c.adw_toggle_set_name(toggle, t[0]);
        c.adw_toggle_set_label(toggle, t[1]);
        c.adw_toggle_group_add(view_switch, toggle);
    }
    c.adw_toggle_group_set_active_name(view_switch, @tagName(settings.current.start_view));
    // As wide as its labels, in the middle of the header
    c.gtk_widget_set_valign(cast(*c.GtkWidget, view_switch), c.GTK_ALIGN_CENTER);
    c.gtk_widget_set_halign(cast(*c.GtkWidget, view_switch), c.GTK_ALIGN_CENTER);
    c.gtk_widget_set_hexpand(cast(*c.GtkWidget, view_switch), 0);
    // Both as wide as the wider
    c.adw_toggle_group_set_homogeneous(view_switch, 1);
    _ = c.gtk_stack_add_named(title_stack, cast(*c.GtkWidget, view_switch), "views");
    c.gtk_stack_set_visible_child_name(title_stack, "title");
    c.adw_header_bar_set_title_widget(header_bar, cast(*c.GtkWidget, title_stack));

    // Left header controls (Open is in the main menu)
    const sidebar_btn = ui.iconButton("sidebar-show-symbolic", tr("Toggle Sidebar"), &.{});
    c.adw_header_bar_pack_start(header_bar, sidebar_btn);

    // Page indicator: [ entry ] / N
    const page_box: *c.GtkBox = cast(*c.GtkBox, c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 4));
    const page_entry: *c.GtkEntry = cast(*c.GtkEntry, c.gtk_entry_new());
    c.gtk_editable_set_width_chars(cast(*c.GtkEditable, page_entry), 4);
    c.gtk_editable_set_max_width_chars(cast(*c.GtkEditable, page_entry), 5);
    c.gtk_editable_set_alignment(cast(*c.GtkEditable, page_entry), 0.5);
    c.gtk_widget_set_tooltip_text(cast(*c.GtkWidget, page_entry), tr("Go to Page"));
    const page_total_label: *c.GtkLabel = cast(*c.GtkLabel, c.gtk_label_new("/ 0"));
    c.gtk_widget_add_css_class(cast(*c.GtkWidget, page_total_label), "dim-label");
    // Ellipsize rather than widen the header as the label grows
    c.gtk_label_set_ellipsize(page_total_label, c.PANGO_ELLIPSIZE_END);
    c.gtk_box_append(page_box, cast(*c.GtkWidget, page_entry));
    c.gtk_box_append(page_box, cast(*c.GtkWidget, page_total_label));
    const page_slot = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 0);
    c.gtk_box_append(cast(*c.GtkBox, page_slot), cast(*c.GtkWidget, page_box));
    c.adw_header_bar_pack_start(header_bar, page_slot);

    // Document menu rightmost, then Annotate for PDFs. The main menu and search are in
    // the sidebar, as in Papers and Nautilus
    const doc_menu_btn = menus.documentMenuButton(BookFont.create());
    c.adw_header_bar_pack_end(header_bar, doc_menu_btn);

    const annot_bar = try Annotator.Bar.create(&onAnnotBarEvent, self);
    errdefer annot_bar.destroy();
    c.gtk_widget_set_visible(cast(*c.GtkWidget, annot_bar.toggle), 0);
    c.adw_header_bar_pack_end(header_bar, cast(*c.GtkWidget, annot_bar.toggle));
    // Takes Annotate's place while organizing pages
    const organize_done = c.gtk_button_new_with_mnemonic(tr("_Done"));
    c.gtk_widget_add_css_class(organize_done, "suggested-action");
    c.gtk_widget_set_visible(organize_done, 0);
    c.adw_header_bar_pack_end(header_bar, organize_done);
    // Leaving a comparison, and scrolling its two versions together
    const compare_done = c.gtk_button_new_with_mnemonic(tr("_Done"));
    c.gtk_widget_add_css_class(compare_done, "suggested-action");
    c.gtk_widget_set_visible(compare_done, 0);
    c.adw_header_bar_pack_end(header_bar, compare_done);
    const compare_sync = cast(*c.GtkToggleButton, ui.iconToggle("insert-link-symbolic", tr("Sync Views")));
    c.gtk_toggle_button_set_active(compare_sync, 1);
    c.gtk_widget_set_visible(cast(*c.GtkWidget, compare_sync), 0);
    c.adw_header_bar_pack_end(header_bar, cast(*c.GtkWidget, compare_sync));
    // Work going on, as Files shows copying
    const progress = Progress.create();
    c.adw_header_bar_pack_end(header_bar, progress.widget());
    const tabs: Tabs = .create();
    c.adw_header_bar_pack_end(header_bar, tabs.button);

    c.adw_toolbar_view_add_top_bar(toolbar_view, cast(*c.GtkWidget, header_bar));
    c.adw_toolbar_view_add_top_bar(toolbar_view, cast(*c.GtkWidget, tabs.bar));
    // Annotation tools while annotating in a narrow window; wide, they sit right of the pages
    c.adw_toolbar_view_add_bottom_bar(toolbar_view, annot_bar.widget());
    c.adw_toolbar_view_set_bottom_bar_style(toolbar_view, c.ADW_TOOLBAR_RAISED);

    const main_menu_btn = menus.primaryMenuButton(win, Window, self, executeAction);
    c.adw_header_bar_pack_end(sidebar.header, main_menu_btn);
    const start_menu_btn: *c.GtkMenuButton = cast(*c.GtkMenuButton, c.gtk_menu_button_new());
    c.gtk_menu_button_set_menu_model(start_menu_btn, c.gtk_menu_button_get_menu_model(cast(*c.GtkMenuButton, main_menu_btn)));
    c.gtk_menu_button_set_icon_name(start_menu_btn, "open-menu-symbolic");
    c.gtk_widget_set_tooltip_text(cast(*c.GtkWidget, start_menu_btn), tr("Main Menu"));

    // Floating zoom buttons, bottom right, styled in App.zig
    const zoom_col: *c.GtkBox = cast(*c.GtkBox, c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 8));
    c.gtk_widget_set_halign(cast(*c.GtkWidget, zoom_col), c.GTK_ALIGN_END);
    const floating_classes: []const [*:0]const u8 = &.{ "circular", "tpz-floating" };
    const zoom_btn_w = ui.iconButton("zoom-fit-best-symbolic", tr("Fit Page"), floating_classes);
    const zoom_button: *c.GtkButton = cast(*c.GtkButton, zoom_btn_w);
    const zoom_in_btn = ui.iconButton("zoom-in-symbolic", tr("Zoom In"), floating_classes);
    const zoom_out_btn = ui.iconButton("zoom-out-symbolic", tr("Zoom Out"), floating_classes);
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

    const start_page = StartPage.create();
    _ = c.gtk_stack_add_named(stack, cast(*c.GtkWidget, start_page.root), "empty");

    // Narrow windows drop controls also in menus or keys, to fit down to 360px
    dialogs.setupAdaptiveLayout(win, split_view, &.{
        // Docked sidebar (>= 260px) plus the full header (~370px)
        .{ .max_width_sp = 680.0 },
        // The tab bar too, for a button with the overview
        .{ .max_width_sp = 500.0, .hide = &.{ cast(*c.GtkWidget, page_box), cast(*c.GtkWidget, tabs.bar) }, .show = &.{tabs.button} },
    });
    const preview_sidebar = try Sidebar.create(allocator, io, &self.preview.thumbs, start_page.details.root, &Preview.onSidebarEvent, &self.preview);
    _ = c.gtk_stack_add_named(sidebar_stack, preview_sidebar.root, "start");
    // The main menu in the start page's sidebar, as in the document's
    c.adw_header_bar_pack_end(preview_sidebar.header, cast(*c.GtkWidget, start_menu_btn));
    // Start page header controls (shown only when listing recent documents)
    c.adw_header_bar_pack_start(header_bar, start_page.open_header_btn);
    c.adw_header_bar_pack_end(header_bar, cast(*c.GtkWidget, start_page.view_btn));

    const cb: Canvas.Callbacks = .{
        .on_snapshot = onCanvasSnapshot,
        .on_resize = onCanvasResize,
        .on_scroll = onCanvasScroll,
        .on_scale_changed = onCanvasScaleChanged,
    };
    const canvas = Canvas.create(cb, self);
    ui.setAccessibleLabel(canvas, tr("Pages"));
    connect(canvas, "map", &onCanvasMap, self);

    const scrolled: *c.GtkScrolledWindow = cast(*c.GtkScrolledWindow, c.gtk_scrolled_window_new());
    c.gtk_scrolled_window_set_policy(scrolled, c.GTK_POLICY_AUTOMATIC, c.GTK_POLICY_AUTOMATIC);
    c.gtk_scrolled_window_set_kinetic_scrolling(scrolled, 1);
    c.gtk_scrolled_window_set_child(scrolled, canvas);
    const viewer_overlay: *c.GtkOverlay = cast(*c.GtkOverlay, c.gtk_overlay_new());
    c.gtk_overlay_set_child(viewer_overlay, cast(*c.GtkWidget, scrolled));
    c.gtk_overlay_add_overlay(viewer_overlay, cast(*c.GtkWidget, floating));
    c.gtk_widget_add_css_class(cast(*c.GtkWidget, floating), "tpz-autohide");
    // The annotation tools' options over the pages' top, the tools right of them
    c.gtk_overlay_add_overlay(viewer_overlay, annot_bar.pill);
    c.gtk_widget_set_hexpand(cast(*c.GtkWidget, viewer_overlay), 1);
    const compare_split = cast(*c.GtkBox, c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 0));
    c.gtk_box_set_homogeneous(compare_split, 1);
    c.gtk_box_append(compare_split, cast(*c.GtkWidget, viewer_overlay));
    c.gtk_widget_set_hexpand(cast(*c.GtkWidget, compare_split), 1);
    const viewer_row = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 0);
    c.gtk_box_append(cast(*c.GtkBox, viewer_row), cast(*c.GtkWidget, compare_split));
    c.gtk_box_append(cast(*c.GtkBox, viewer_row), annot_bar.strip);
    const overlay_motion: *c.GtkEventController = c.gtk_event_controller_motion_new().?;
    c.gtk_widget_add_controller(cast(*c.GtkWidget, viewer_overlay), overlay_motion);
    _ = c.gtk_stack_add_named(stack, viewer_row, "viewer");

    c.gtk_stack_set_visible_child_name(stack, "empty");

    // The page zooming from its card on the start page goes over both
    const page_zoom = PageZoom.create(self);
    const stack_overlay = c.gtk_overlay_new();
    c.gtk_overlay_set_child(cast(*c.GtkOverlay, stack_overlay), cast(*c.GtkWidget, stack));
    c.gtk_overlay_add_overlay(cast(*c.GtkOverlay, stack_overlay), page_zoom.widget);
    // Unseen over the pages, as the window's view shows the shown tab's document: there for
    // the tab bar, and for the tab overview to picture the tabs
    c.gtk_overlay_add_overlay(cast(*c.GtkOverlay, stack_overlay), cast(*c.GtkWidget, tabs.view));
    c.adw_toolbar_view_set_content(toolbar_view, stack_overlay);
    c.adw_overlay_split_view_set_content(split_view, cast(*c.GtkWidget, toolbar_view));
    // All the tabs, over the whole window
    c.adw_tab_overview_set_child(tabs.overview, cast(*c.GtkWidget, split_view));
    c.adw_toast_overlay_set_child(toast_overlay, cast(*c.GtkWidget, tabs.overview));
    c.adw_application_window_set_content(win, cast(*c.GtkWidget, toast_overlay));
    decorations.setup(cast(*c.GtkWindow, win));
    c.g_object_set_data(cast(*c.GObject, win), WINDOW_KEY, self);

    self.* = .{
        .allocator = allocator,
        .io = io,
        .window = win,
        .compare_split = compare_split,
        .viewer_overlay = viewer_overlay,
        .compare_done = compare_done,
        .compare_sync = compare_sync,
        .toast_overlay = toast_overlay,
        .split_view = split_view,
        .sidebar_stack = sidebar_stack,
        .toolbar_view = toolbar_view,
        .window_title = window_title,
        .title_stack = title_stack,
        .view_switch = view_switch,
        .stack = stack,
        .canvas = canvas,
        .page_entry = page_entry,
        .page_total_label = page_total_label,
        .main_menu_btn = cast(*c.GtkMenuButton, main_menu_btn),
        .start_menu_btn = start_menu_btn,
        .zoom_button = zoom_button,
        .floating = cast(*c.GtkWidget, floating),
        .annot_bar = annot_bar,
        .progress = progress,
        .doc_menu_btn = doc_menu_btn,
        .page_slot = page_slot,
        .organize_done = organize_done,
        .header_search = header_search,
        .start_page = start_page,
        .preview = .init(allocator, preview_sidebar),
        .page_zoom = page_zoom,
        .sidebar = sidebar,
        .layout = Layout.init(allocator),
        .cache = ui.TextureCache.init(allocator, DEFAULT_CACHE_BYTES),
        .thumbs = ui.TextureCache.init(allocator, THUMB_CACHE_BYTES),
        .history = JumpHistory.init(allocator),
        .find = Find.init(allocator),
        .tab = undefined,
        .tabs = tabs,
    };
    self.tab = try Tab.create(self);
    self.tabs.connect();
    self.find.connect();
    self.progress.connect();
    self.syncLayoutToggles();
    self.layout.fit_width_padding = 0;

    connect(start_page.open_button, "clicked", actionSignal(.open_file), self);
    connect(start_page.open_header_btn, "clicked", actionSignal(.open_file), self);
    self.start_page.connect();
    ui.connect(self.view_switch, "notify::active-name", &onViewSwitched, self);
    self.preview.connect();
    // Other instances change the list too
    connect(win, "notify::is-active", &onActiveChanged, self);
    connect(sidebar_btn, "clicked", actionSignal(.toggle_sidebar), self);
    connect(zoom_in_btn, "clicked", actionSignal(.zoom_in), self);
    connect(zoom_out_btn, "clicked", actionSignal(.zoom_out), self);
    connect(zoom_button, "clicked", &onZoomCycleClicked, self);
    // Narrow windows, from the first tier on, put the annotation tools at the bottom
    connect(win, "notify::current-breakpoint", &onBreakpointChanged, self);
    connect(annot_bar.toggle, "toggled", &onAnnotToggleChanged, self);
    connect(organize_done, "clicked", &onOrganizeDone, self);
    connect(compare_done, "clicked", &onCompareDone, self);
    connect(compare_sync, "toggled", &onCompareSyncToggled, self);
    ui.setActionEnabled(cast(*c.GActionMap, win), "save-comparison-report", false);
    connect(page_entry, "activate", &onPageEntryActivate, self);
    connect(split_view, "notify::show-sidebar", &onSplitViewShowSidebarNotify, self);
    connect(split_view, "notify::collapsed", &onSplitViewCollapsedNotify, self);
    // Set once: shown and hidden again before the first layout, the split view allocates it
    // a negative width
    c.adw_overlay_split_view_set_show_sidebar(split_view, @intFromBool(settings.current.show_sidebar));
    // Tells the sidebar, as setting the initial state may not notify
    connect(doc_menu_btn, "notify::active", &onDocMenuActive, self);
    connect(overlay_motion, "motion", &onOverlayMotion, self);
    connect(overlay_motion, "leave", &onOverlayLeave, self);
    // First, as the session's handler may stop the close to ask about unsaved changes
    connect(win, "close-request", &onCloseSaveSize, null);
    connect(win, "close-request", &Tabs.onCloseRequest, &self.tabs);
    connect(win, "destroy", &onWindowDestroy, self);

    // Single-key shortcuts are skipped when an editable entry has focus
    ui.onKey(win, false, &onKeyPressed, self);
    c.gtk_widget_add_controller(cast(*c.GtkWidget, win), shortcuts.editingController());
    c.gtk_widget_add_controller(cast(*c.GtkWidget, win), shortcuts.tabsController());
    ui.onKey(canvas, true, &onCanvasKey, self);
    c.gtk_widget_add_controller(canvas, shortcuts.viewController());

    // The pointer position anchors Ctrl+Scroll zoom
    const motion_ctrl: *c.GtkEventController = c.gtk_event_controller_motion_new().?;
    connect(motion_ctrl, "motion", &onPointerMotion, self);
    connect(motion_ctrl, "enter", &onPointerMotion, self);
    connect(motion_ctrl, "leave", &onPointerLeave, self);
    c.gtk_widget_add_controller(canvas, motion_ctrl);

    // What form fields say of themselves, under the pointer
    c.gtk_widget_set_has_tooltip(canvas, 1);
    connect(canvas, "query-tooltip", &onCanvasTooltip, self);

    // Capture phase, to take Ctrl+Scroll for zooming
    const scroll_ctrl: *c.GtkEventController = c.gtk_event_controller_scroll_new(
        c.GTK_EVENT_CONTROLLER_SCROLL_VERTICAL,
    ).?;
    c.gtk_event_controller_set_propagation_phase(scroll_ctrl, c.GTK_PHASE_CAPTURE);
    connect(scroll_ctrl, "scroll", &onCtrlScroll, self);
    c.gtk_widget_add_controller(cast(*c.GtkWidget, scrolled), scroll_ctrl);

    // Not continuous: scrolling past a row's edge flips rows. On the canvas, to see
    // scrolling before the scrolled window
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
    // Right clicks are `onCanvasClick`'s, after the annotation tools have seen them
    ui.onContextMenu(canvas, Window, self, .{ .show = showContextMenu, .keyboardPoint = contextMenuPoint, .right_click = false });

    // Primary-button drag for text selection
    const select_drag = ui.onDrag(canvas, 1, &onSelectDragBegin, &onSelectDragUpdate, &onSelectDragEnd, self);
    // Grouped, so a press the drag claims still counts towards double clicks
    c.gtk_gesture_group(click_gesture, select_drag);

    // Images drag out to a folder or another app
    const image_drag: *c.GtkDragSource = c.gtk_drag_source_new().?;
    c.gtk_drag_source_set_actions(image_drag, c.GDK_ACTION_COPY);
    connect(image_drag, "prepare", &ImageActions.onDragPrepare, self);
    c.gtk_widget_add_controller(canvas, cast(*c.GtkEventController, image_drag));

    // Middle-click drag-to-pan gesture
    _ = ui.onDrag(canvas, 2, &onDragBegin, &onDragUpdate, &onDragEnd, self);

    // Drag-and-drop documents onto window
    const drop_target: *c.GtkDropTarget = c.gtk_drop_target_new(c.g_file_get_type(), c.GDK_ACTION_COPY).?;
    connect(drop_target, "drop", &Tabs.onFileDrop, &self.tabs);
    c.gtk_widget_add_controller(cast(*c.GtkWidget, win), cast(*c.GtkEventController, drop_target));

    return self;
}

/// Show a window from `create`, on the start page unless a document opened or asks for
/// its password
pub fn reveal(self: *Window) void {
    if (self.doc == null and self.tab.session.pending_pw_path == null) self.showStart(null, null, null);
    c.gtk_window_present(cast(*c.GtkWindow, self.window));
}

/// How a document comes to be shown
pub const Shown = union(enum) {
    /// Just opened, from its start
    opened,
    /// Opened again, at the scroll position it had
    reloaded: geometry.ScrollPos,
    /// Its tab selected again, back where reading was
    switched: ?recents.Position,
};

/// Show `new_doc`, the shown tab's
pub fn showDocument(self: *Window, new_doc: *Document, how: Shown) void {
    const keep: ?geometry.ScrollPos = switch (how) {
        .reloaded => |pos| pos,
        else => null,
    };
    self.doc = new_doc;
    new_doc.on_change = .{ .context = self, .func = onDocChanged };
    self.layout.setPages(new_doc.page_sizes) catch |err| {
        std.log.err("couldn't lay out the document: {s}", .{@errorName(err)});
        self.closeDocument(true);
        self.showToast(tr("Couldn't open the document"));
        return;
    };

    const vp = Canvas.getViewport(self.canvas);
    if (vp.w > 1 and vp.h > 1) {
        self.layout.setViewport(@floatFromInt(vp.w), @floatFromInt(vp.h));
    }
    self.surface_scale = Canvas.getSurfaceScale(self.canvas);

    self.renderer = Renderer.init(self.allocator, self.io, new_doc, 3, &onRenderCompletedIdle, self) catch |err| {
        std.log.err("couldn't start rendering: {s}", .{@errorName(err)});
        self.closeDocument(true);
        self.showToast(tr("Couldn't open the document"));
        return;
    };

    self.chapter = null;
    self.updateWindowTitle();

    // Books set their own text instead
    const pdf = new_doc.isPdf();
    if (!pdf) c.gtk_toggle_button_set_active(self.annot_bar.toggle, 0);
    c.gtk_widget_set_visible(cast(*c.GtkWidget, self.annot_bar.toggle), 1);
    c.gtk_widget_set_sensitive(cast(*c.GtkWidget, self.annot_bar.toggle), @intFromBool(pdf));
    self.syncToolActions();
    menus.showBookFont(self.doc_menu_btn, new_doc.isReflowable());
    self.showStartChrome(false);
    menus.setToggle(self.window, "organize-pages", false, pdf);
    self.showPageTotal(new_doc.pageCount());

    // Fade in from the start page
    const from_start = c.gtk_stack_get_visible_child(self.stack) == cast(*c.GtkWidget, self.start_page.root);
    c.gtk_stack_set_visible_child_full(self.stack, "viewer", if (from_start) c.GTK_STACK_TRANSITION_TYPE_CROSSFADE else c.GTK_STACK_TRANSITION_TYPE_NONE);
    Canvas.setVirtualSize(self.canvas, self.layout.total_width, self.layout.total_height);
    switch (how) {
        .reloaded => |pos| self.scrollToView(pos.x, pos.y, null),
        .opened => {
            self.scrollToView(0.0, 0.0, 0);
            // Briefly show the floating controls so a new document reveals them
            self.showFloating();
            self.hideFloatingLater(2000);
        },
        .switched => |pos| if (pos) |p| self.showReadingPosition(p) else self.scrollToView(0.0, 0.0, 0),
    }
    const y = switch (how) {
        .reloaded => |pos| pos.y,
        .opened => 0.0,
        .switched => |pos| if (pos) |p| self.anchorScrollY(.{ .page = @min(p.page, self.layout.pageCount() -| 1), .fraction = p.fraction }) else 0.0,
    };

    self.last_reported_page = std.math.maxInt(usize);
    self.sidebar.loadDocument(new_doc, self.renderer.?, self.surface_scale);
    if (self.tab.session.path) |p| self.sidebar.signatures.check(self.io, p, self.tab.session.password, how == .opened);
    self.updatePageIndicator(y);
    self.updateChapter(y);
    self.updateZoomLabel();
    self.scheduleVisibleRenders();
    Canvas.queueDraw(self.canvas);
    if (keep == null) {
        _ = c.gtk_widget_grab_focus(self.canvas);
    }
    self.comparing.documentShown();
}

/// Close the shown tab's document and forget its file
pub fn closeDocument(self: *Window, update_ui: bool) void {
    // They read this document's pages
    self.tools.exporting.stop(update_ui);
    self.cropping.stop(false);
    self.recognizing.stop(false);
    if (self.signing) |s| s.release(update_ui);
    if (self.removing) |r| r.release(update_ui);
    self.comparing.documentClosed();
    if (update_ui) self.leaveDocumentModes() else if (self.page_grid) |pg| pg.close();
    // The window is torn down by now without `update_ui`: its close request saved it
    if (update_ui) self.savePosition() else self.cancelSavePosition();
    self.tab.session.forget();
    self.history.clear();
    if (self.detachDocument(update_ui)) |d| {
        d.deinit();
        ui.trimHeap();
    }
}

/// Close the Properties dialog and leave Organize Pages, which work on the shown document
pub fn leaveDocumentModes(self: *Window) void {
    self.closeProperties();
    self.leaveOrganize(null);
}

/// The Properties dialog edits the shown document
fn closeProperties(self: *Window) void {
    if (self.properties_dialog) |dialog| {
        c.g_object_remove_weak_pointer(@ptrCast(dialog), @ptrCast(&self.properties_dialog));
        self.properties_dialog = null;
        c.gtk_window_close(dialog);
    }
}

/// The shown document out of the view, with what was picked or typed on it, for the
/// caller to keep or close
pub fn detachDocument(self: *Window, update_ui: bool) ?*Document {
    self.closeProperties();
    self.cancelSavePosition();
    self.pictured_page = null;
    self.unshown_position = null;
    if (self.context_link_uri) |uri| {
        self.allocator.free(uri);
        self.context_link_uri = null;
    }
    self.context_annot = null;
    self.images.clear();
    self.tables.forget();
    self.annotator.reset(update_ui);
    if (update_ui) {
        self.chapter = null;
        c.adw_window_title_set_subtitle(self.window_title, "");
        self.annot_bar.setDirty(false);
        ui.setActionEnabled(cast(*c.GActionMap, self.window), "save", false);
        self.annot_bar.setUndoRedo(false, false);
    }
    self.selection.clear(self.allocator);
    // Its search ends with it: the header shows the title again
    if (update_ui) self.find.leave(false) else self.find.clear(false);
    self.sidebar.clear(update_ui);
    // Torn down with the window otherwise
    if (update_ui) self.dismissSignedToast() else self.signed_toast = null;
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
    const doc = self.doc;
    self.doc = null;
    return doc;
}

/// Close the document for the start page, where it is now first
pub fn backToStart(self: *Window) void {
    if (self.doc == null) return;
    self.comparing.stop();
    // Drawn while the document is open, to shrink into its card
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path: ?[]const u8 = if (self.tab.session.path) |p| blk: {
        @memcpy(path_buf[0..p.len], p);
        break :blk path_buf[0..p.len];
    } else null;
    const zoom_from = self.page_zoom.pageInView();
    const zoom_texture = if (zoom_from != null and path != null) self.pageInViewTexture() else null;
    self.closeDocument(true);
    self.showStart(path, zoom_texture, zoom_from);
}

/// The start page in place of the view; `path`, the document just closed, listed first,
/// its page in view shrinking from `zoom_from` into its card
pub fn showStart(self: *Window, path: ?[]const u8, zoom_texture: ?*c.GdkTexture, zoom_from: ?c.graphene_rect_t) void {
    c.gtk_toggle_button_set_active(self.annot_bar.toggle, 0);
    c.gtk_widget_set_visible(cast(*c.GtkWidget, self.annot_bar.toggle), 0);
    c.adw_window_title_set_subtitle(self.window_title, "");
    c.gtk_window_set_title(cast(*c.GtkWindow, self.window), "Trapezist");
    // Listing it first, selected, for the sidebar to show its details
    self.start_page.refresh();
    if (path) |p| self.start_page.select(p);
    self.showStartChrome(true);
    if (path) |p| self.start_page.openCover(p);
    // The page shrinking into its card stands in for the view: fading that too shows it twice
    const transition: c.GtkStackTransitionType = if (zoom_texture != null) c.GTK_STACK_TRANSITION_TYPE_NONE else c.GTK_STACK_TRANSITION_TYPE_CROSSFADE;
    c.gtk_stack_set_visible_child_full(self.stack, "empty", transition);
    if (zoom_texture) |t| {
        self.page_zoom.close(t, zoom_from.?, path.?);
    } else if (path) |p| {
        self.start_page.closeCover(p);
    }
}

/// The page at the top of the view as the view has it drawn, whole, or at the scale nearest
/// when drawn in tiles; a reference of the caller's. Null when rotated, as its card is
/// upright, or not drawn whole at any scale
fn pageInViewTexture(self: *Window) ?*c.GdkTexture {
    if (self.layout.rotation_deg != 0) return null;
    const pos = self.readingPosition() orelse return null;
    const key = self.viewKey(pos.page, self.layout.scaleKey(self.surface_scale));
    const texture = self.cache.get(key) orelse (self.cache.getBestFallback(key) orelse return null).handle;
    return cast(*c.GdkTexture, c.g_object_ref(texture));
}

/// The actions offered only for what the pages hold: Remove Recognized Text with some to
/// remove, as last found or when the document menu opens, and form data for a form
fn syncContentActions(self: *Window) void {
    const doc = self.doc orelse return;
    const map = cast(*c.GActionMap, self.window);
    if (doc.has_text_layer) |has| {
        ui.setActionEnabled(map, "remove-recognized-text", has);
    }
    const form = doc.hasFormFields();
    ui.setActionEnabled(map, "export-form-data", form);
    ui.setActionEnabled(map, "import-form-data", form);
}

fn syncTextLayerAction(self: *Window) void {
    const doc = self.doc orelse return;
    ui.setActionEnabled(cast(*c.GActionMap, self.window), "remove-recognized-text", doc.hasAnyTextLayer() catch true);
}

fn onDocMenuActive(btn: *c.GtkMenuButton, _: ?*c.GParamSpec, userdata: ?*anyopaque) callconv(.c) void {
    if (c.gtk_menu_button_get_active(btn) == 0) return;
    cast(*Window, userdata orelse return).syncTextLayerAction();
}

/// The actions needing a PDF follow the document open, or with none, run on files; the
/// tools writing files are off while one runs
pub fn syncToolActions(self: *Window) void {
    if (self.doc) |d| {
        const pdf = d.isPdf();
        menus.enablePdfOnly(self.window, pdf);
        ui.setActionEnabled(cast(*c.GActionMap, self.window), "remove-password", pdf and d.isEncrypted());
        self.syncContentActions();
    } else {
        menus.enableForFiles(self.window);
    }
    self.syncSave();
    if (self.tools.job != null) return menus.disableFileTools(self.window);
    menus.enableFileTools(self.window);
}

/// Save, in the menu and the bar, is on with unsaved changes, or with a change in the
/// text being typed, which saving commits first
pub fn syncSave(self: *Window) void {
    const on = self.tab.session.dirty or self.annotator.inline_text.isModified();
    self.annot_bar.setDirty(on);
    ui.setActionEnabled(cast(*c.GActionMap, self.window), "save", on);
}

/// The start page has no page indicator or document menu, and its sidebar shows the
/// selected document's details, with the main menu as the document's does
fn showStartChrome(self: *Window, start: bool) void {
    c.gtk_stack_set_visible_child_name(self.sidebar_stack, if (start) "start" else "document");
    c.gtk_widget_set_visible(self.page_slot, @intFromBool(!start));
    c.gtk_widget_set_visible(self.doc_menu_btn, @intFromBool(!start));
    if (start) {
        self.syncStartTitle();
        self.syncToolActions();
    } else {
        self.start_page.showHeaderButtons(false);
        self.preview.release();
        self.syncTitleStack();
    }
    const shown = c.adw_overlay_split_view_get_show_sidebar(self.split_view) != 0;
    self.sidebar.setVisible(!start and shown);
    self.preview.setVisible(start and shown);
}

/// EPUB, XPS and comic books are read only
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

pub fn showToast(self: *Window, msg: [*:0]const u8) void {
    const toast = c.adw_toast_new(msg);
    c.adw_toast_overlay_add_toast(self.toast_overlay, toast);
}

/// What a toast's button opens of what was written
pub const Written = enum {
    /// A PDF, opened here
    document,
    /// Another file, in its app
    file,
    /// A folder, in the file manager
    folder,
};

/// `msg` with a button to open `path`, which was just written
pub fn showWrittenToast(self: *Window, msg: [*:0]const u8, path: [:0]const u8, what: Written) void {
    const toast = c.adw_toast_new(msg);
    c.adw_toast_set_button_label(toast, switch (what) {
        .document, .file => tr("_Open"),
        .folder => tr("_Open Folder"),
    });
    c.g_object_set_data_full(ui.cast(*c.GObject, toast), "tpz-path", c.g_strdup(path.ptr), &c.g_free);
    connect(toast, "button-clicked", switch (what) {
        .document => &onOpenWritten,
        .file, .folder => &onLaunchWritten,
    }, self);
    c.adw_toast_overlay_add_toast(self.toast_overlay, toast);
}

fn writtenPath(toast: *c.AdwToast) ?[*:0]const u8 {
    return @ptrCast(c.g_object_get_data(ui.cast(*c.GObject, toast), "tpz-path") orelse return null);
}

fn onOpenWritten(toast: *c.AdwToast, data: ?*anyopaque) callconv(.c) void {
    const self = ui.cast(*Window, data.?);
    self.tabs.open(std.mem.span(writtenPath(toast) orelse return), .none);
}

fn onLaunchWritten(toast: *c.AdwToast, data: ?*anyopaque) callconv(.c) void {
    const self = ui.cast(*Window, data.?);
    ui.launchFile(ui.cast(*c.GtkWindow, self.window), writtenPath(toast) orelse return);
}

/// `msg` with an Undo button, for a change with none in sight
fn showUndoToast(self: *Window, msg: [*:0]const u8) void {
    const toast = c.adw_toast_new(msg);
    c.adw_toast_set_button_label(toast, tr("_Undo"));
    c.adw_toast_set_action_name(toast, "win.undo");
    c.adw_toast_overlay_add_toast(self.toast_overlay, toast);
}

/// Toast `msg` for a failed document change; MuPDF's reason goes to the log, as it is
/// technical and in English only
pub fn showDocError(self: *Window, msg: [*:0]const u8) void {
    self.showDocErrorFor(self.doc, msg);
}

/// `showDocError` for `doc_opt`, which may be another tab's
pub fn showDocErrorFor(self: *Window, doc_opt: ?*Document, msg: [*:0]const u8) void {
    self.showToast(msg);
    const doc = doc_opt orelse return;
    const reason = doc.lastError();
    if (reason.len > 0) std.log.warn("{s}: {s}", .{ msg, reason });
    doc.clearError();
}

/// Title is the PDF's title (else the file name), subtitle the file name or current
/// chapter; a leading dot marks unsaved changes
pub fn updateWindowTitle(self: *Window) void {
    if (self.tab.session.path == null) return;
    var title_buf: [256]u8 = undefined;
    const title_z = self.tab.title(&title_buf);
    c.adw_window_title_set_title(self.window_title, title_z.ptr);
    c.gtk_window_set_title(cast(*c.GtkWindow, self.window), title_z.ptr);
    self.updateWindowSubtitle();
    self.tab.updatePage();
}

/// The chapter read under the title, else the file name when the title is the PDF's own
fn updateWindowSubtitle(self: *Window) void {
    const path = self.tab.session.path orelse return;
    const basename = std.Io.Dir.path.basename(path);
    var meta_buf: [256]u8 = undefined;
    const doc_title = if (self.doc) |d| d.title(&meta_buf) else null;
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
    self.annot_bar.setChrome(visible);
}

/// Every breakpoint is a narrower tier, with the annotation tools at the bottom
fn onBreakpointChanged(win: *c.AdwApplicationWindow, _: ?*c.GParamSpec, userdata: ?*anyopaque) callconv(.c) void {
    cast(*Window, userdata orelse return).annot_bar.setNarrow(c.adw_application_window_get_current_breakpoint(win) != null);
}

/// Retitle the zoom button after the layout pass: fitted zoom changes on resize, and
/// GTK widgets must not change during allocation
fn updateZoomLabel(self: *Window) void {
    if (self.zoom_label_idle == 0) self.zoom_label_idle = c.g_idle_add(&onZoomLabelIdle, self);
}

fn onZoomLabelIdle(userdata: ?*anyopaque) callconv(.c) c.gboolean {
    const self: *Window = cast(*Window, userdata orelse return c.G_SOURCE_REMOVE);
    self.zoom_label_idle = 0;
    var buf: [96]u8 = undefined;
    const pct: u32 = @intFromFloat(@round(self.layout.zoom * 100.0));
    // Name the current zoom and the next, whose icon the button shows
    const now: [*:0]const u8, const next: [*:0]const u8, const icon: [*:0]const u8 = switch (self.layout.zoom_mode) {
        .fit_width => .{ tr("Fit Width"), tr("Fit Page"), "zoom-fit-best-symbolic" },
        .fit_page => .{ tr("Fit Page"), "100%", "zoom-original-symbolic" },
        // Adwaita has no Fit Width icon
        .manual => .{ tr("Zoom"), tr("Fit Width"), "object-flip-horizontal-symbolic" },
    };
    // Translators: the zoom button's tooltip, e.g. "Fit Width 85%, Next: Fit Page"
    const tip_z = i18n.print(&buf, tr("%s %d%%, Next: %s"), .{ now, @as(c_int, @intCast(pct)), next });
    c.gtk_widget_set_tooltip_text(cast(*c.GtkWidget, self.zoom_button), tip_z.ptr);
    c.gtk_button_set_icon_name(self.zoom_button, icon);
    return c.G_SOURCE_REMOVE;
}

const ChapterMark = struct { y: f64, outline_index: usize };

/// Outline headings by scroll position, deeper ones last on a shared line; outlines
/// are not always in reading order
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

/// Relist bookmarks and the current chapter
/// Page labels show in the page entry, thumbnails, page grid, outline and annotations
fn labelsChanged(self: *Window) void {
    self.sidebar.pagesChanged();
    if (self.page_grid) |pg| pg.labelsChanged();
    if (self.doc) |doc| self.showPageTotal(doc.pageCount());
    self.last_reported_page = std.math.maxInt(usize);
    self.updatePageIndicator(self.scrollPos().y);
}

fn outlineChanged(self: *Window) void {
    self.sidebar.outlineChanged();
    self.chapter_marks_gen = null;
    self.chapter = null;
    self.updateChapter(self.scrollPos().y);
    self.updateWindowTitle();
}

/// The chapter is the last heading to reach the top third of the view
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
    self.updateWindowSubtitle();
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
    // Translators: the page number beside its printed label, as in "iv (4 of 120)"
    const total = i18n.print(&total_buf, tr("(%d of %d)"), .{ @as(c_int, @intCast(cur + 1)), @as(c_int, @intCast(self.layout.pageCount())) });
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

/// Whether the view has page `page_index` drawn as on screen, every visible tile of it
pub fn pageDrawn(self: *Window, page_index: usize) bool {
    const size = self.layout.pagePixelSize(page_index, self.surface_scale);
    const key = self.viewKey(page_index, self.layout.scaleKey(self.surface_scale));
    if (!size.needsTiles()) return self.cache.get(key) != null;
    const scroll = self.scrollPos();
    return PagePane.tilesDrawn(&self.cache, key, self.layout.visibleTiles(page_index, size, scroll.x, scroll.y));
}

/// Cache key for page `page_index` as currently displayed (rotation, dark mode).
fn viewKey(self: *const Window, page_index: usize, scale_key: u32) CacheKey {
    return PagePane.viewKey(&self.layout, page_index, scale_key, self.dark_mode);
}

fn scheduleVisibleRenders(self: *Window) void {
    const r = self.renderer orelse return;
    if (self.organizing()) return;
    PagePane.queueVisible(r, &self.cache, &self.layout, self.surface_scale, self.scrollPos(), self.dark_mode);
}

/// Show `page_index` from `y_pt` down, as a sidebar click does
pub fn jumpTo(self: *Window, page_index: usize, y_pt: f32) void {
    self.jumpToLocation(page_index, y_pt, false);
    _ = c.gtk_widget_grab_focus(self.canvas);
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

/// `f` on every window
fn forEachWindow(comptime f: fn (*Window) void) void {
    forEachWindowCtx({}, struct {
        fn call(_: void, w: *Window, _: void) void {
            f(w);
        }
    }.call, {});
}

/// `f(ctx, w, arg)` on every window `w`
pub fn forEachWindowCtx(ctx: anytype, comptime f: anytype, arg: anytype) void {
    const list = c.gtk_window_list_toplevels();
    defer c.g_list_free(list);
    var node: ?*c.GList = list;
    while (node) |n| : (node = n.next) {
        const w = Window.of(cast(*c.GtkWindow, n.data)) orelse continue;
        f(ctx, w, arg);
    }
}

/// Reflow books in every window to the settings' text size and typeface
pub fn reflowAllBooks() void {
    forEachWindow(struct {
        fn call(w: *Window) void {
            w.tab.session.reflow();
            for (w.tabs.list.items) |t| if (t != w.tab) t.session.reflow();
        }
    }.call);
}

/// List the recent documents again in every window
pub fn refreshRecents() void {
    forEachWindow(struct {
        fn call(w: *Window) void {
            if (w.doc == null) w.refreshStartPage();
        }
    }.call);
}

fn refreshStartPage(self: *Window) void {
    self.start_page.refresh();
    self.syncStartTitle();
}

/// The search entry in place of the title, or the title again
pub fn showHeaderSearch(self: *Window, on: bool) void {
    if (self.header_search.shown == on) return;
    self.header_search.shown = on;
    self.syncTitleStack();
    // A narrow window lays the sidebar over the header: get it out of the way of the entry,
    // as Files does. The matches stay a sidebar away.
    if (on and c.adw_overlay_split_view_get_collapsed(self.split_view) != 0)
        c.adw_overlay_split_view_set_show_sidebar(self.split_view, 0);
}

/// "Recent Documents" over the cards, none over the prompt to open one
fn syncStartTitle(self: *Window) void {
    const has_items = self.start_page.listing();
    c.adw_window_title_set_title(self.window_title, if (has_items) tr("Recent Documents") else "");
    self.start_page.showHeaderButtons(true);
    self.syncTitleStack();
}

/// The search entry while searching, else the switch over the start page, else the title
fn syncTitleStack(self: *Window) void {
    const name: [*:0]const u8 = if (self.header_search.shown) "search" else if (self.doc == null) "views" else "title";
    c.gtk_stack_set_visible_child_name(self.title_stack, name);
}

fn onViewSwitched(group: *c.AdwToggleGroup, _: ?*c.GParamSpec, userdata: ?*anyopaque) callconv(.c) void {
    const self: *Window = cast(*Window, userdata orelse return);
    const name = std.mem.span(c.adw_toggle_group_get_active_name(group) orelse return);
    const view = std.meta.stringToEnum(settings.StartView, name) orelse return;
    self.start_page.closeSearch();
    self.start_page.setView(view);
    self.syncStartTitle();
}

/// Where reading is in every window, for when the app quits without closing them
pub fn saveAllPositions() void {
    forEachWindow(savePosition);
}

fn onActiveChanged(win: *c.GtkWindow, _: ?*c.GParamSpec, userdata: ?*anyopaque) callconv(.c) void {
    const self: *Window = cast(*Window, userdata orelse return);
    if (c.gtk_window_is_active(win) != 0 and self.doc == null) self.refreshStartPage();
}

/// Not only on close: the app may not get to close
fn savePositionSoon(self: *Window) void {
    if (self.tab.session.path == null) return;
    if (self.position_timer != 0) _ = c.g_source_remove(self.position_timer);
    self.position_timer = c.g_timeout_add(1000, &onPositionTimer, self);
}

fn onPositionTimer(userdata: ?*anyopaque) callconv(.c) c.gboolean {
    const self: *Window = cast(*Window, userdata orelse return c.G_SOURCE_REMOVE);
    self.position_timer = 0;
    self.savePosition();
    return c.G_SOURCE_REMOVE;
}

fn cancelSavePosition(self: *Window) void {
    if (self.position_timer != 0) _ = c.g_source_remove(self.position_timer);
    self.position_timer = 0;
}

pub fn savePosition(self: *Window) void {
    self.cancelSavePosition();
    const path = self.tab.session.path orelse return;
    const pos = self.readingPosition() orelse return;
    var changed = recents.moved(self.allocator, self.io, path, pos);
    if (self.pictured_page != pos.page) {
        self.pictured_page = pos.page;
        // The first page is the cover
        if (pos.page == 0)
            covers.delete(self.io, path, .page)
        else
            self.tab.session.drawPicture(.page, pos.page);
        changed = true;
    }
    if (changed) refreshRecents();
}

/// Where reading is, to come back to
pub fn readingPosition(self: *const Window) ?recents.Position {
    if (c.gtk_widget_get_mapped(self.canvas) == 0) if (self.unshown_position) |p| return p;
    const a = self.readingAnchor(self.scrollPos().y) orelse return null;
    return .{
        .page = @intCast(a.page),
        .fraction = @floatCast(std.math.clamp(a.fraction, 0.0, 1.0)),
    };
}

/// Back to where reading stopped
pub fn showReadingPosition(self: *Window, pos: recents.Position) void {
    if (c.gtk_widget_get_mapped(self.canvas) == 0) self.unshown_position = pos;
    const n = self.layout.pageCount();
    if (n == 0) return;
    const page: usize = @min(pos.page, n - 1);
    const y = self.anchorScrollY(.{ .page = page, .fraction = pos.fraction });
    self.scrollToView(self.scrollPos().x, y, page);
}

/// GtkWindow data key holding its Window
const WINDOW_KEY = "tpz-window";

/// The Window of `win`, if one of ours
pub fn of(win: *c.GtkWindow) ?*Window {
    return @ptrCast(@alignCast(c.g_object_get_data(cast(*c.GObject, win), WINDOW_KEY) orelse return null));
}

/// Show page `page_index` from its top, without a stop in the jump history
pub fn showPage(self: *Window, page_index: usize) void {
    self.jumpToLocation(page_index, 0.0, false);
}

/// Show the line at `y_pt` of `page_index` at the top, without a jump history stop
pub fn showPageAt(self: *Window, page_index: usize, y_pt: f32) void {
    self.jumpToLocation(page_index, y_pt, false);
}

fn jumpToPage(self: *Window, page_index: usize) void {
    self.jumpToLocation(page_index, 0.0, true);
}

fn rotateView(self: *Window, delta_deg: i32) void {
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
    if (self.page_grid) |pg| pg.scheduleVisible();
    Canvas.queueDraw(self.canvas);
}

/// Drop all queued renders (page view and thumbnails alike) and re-queue what is visible now.
fn restartRenders(self: *Window) void {
    if (self.renderer) |r| r.dropQueued();
    self.scheduleAllRenders();
}

/// Apply a layout change: resize the canvas, scroll and re-render. Queued work is
/// dropped before scrolling so new scheduling targets the new layout
fn relayout(self: *Window, scroll_x: f64, scroll_y: f64) void {
    if (self.renderer) |r| r.dropQueued();
    Canvas.setVirtualSize(self.canvas, self.layout.total_width, self.layout.total_height);
    self.applyBand();
    Canvas.setScroll(self.canvas, scroll_x, scroll_y);
    self.updateZoomLabel();
    self.scheduleAllRenders();
    self.comparing.zoomChanged();
}

/// Not continuous: keep scrolling within the shown row's slot
fn applyBand(self: *Window) void {
    if (self.layout.continuous or self.layout.pageCount() == 0) return Canvas.setBand(self.canvas, null);
    self.shown_row = self.layout.rowStart(@min(self.shown_row, self.layout.pageCount() - 1));
    Canvas.setBand(self.canvas, self.layout.rowBand(self.shown_row));
}

/// Scroll to (x, y); when not continuous, show the row of `page`, else the row there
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

/// Direction to flip rows when not continuous and the shown row can't scroll towards `dy`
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
fn changePageLayout(self: *Window, comptime field: []const u8, toast_on: [*:0]const u8, toast_off: [*:0]const u8) void {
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
pub fn syncLayoutToggles(self: *Window) void {
    const dual = self.layout.dual;
    menus.setToggle(self.window, "continuous", self.layout.continuous, true);
    menus.setToggle(self.window, "dual-page", dual, true);
    menus.setToggle(self.window, "odd-left", self.layout.odd_left, dual);
    menus.setToggle(self.window, "rtl", self.layout.rtl, dual);
    self.sidebar.setPageLayout(dual, self.layout.odd_left, self.layout.rtl);
}

/// Re-render `pages` in the main view only, e.g. for an annotation hidden while dragged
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

/// Show a document change on pages, sidebar, page grid, unsaved mark and toolbar
fn onDocChanged(context: *anyopaque, change: Document.Change) void {
    const self: *Window = cast(*Window, context);
    const doc = self.doc orelse return;
    switch (change) {
        .pages => |pages| self.invalidateAndRerenderPages(pages),
        .all_pages => self.invalidateAndRerenderAll(),
        .drawing => |pages| return self.rerenderPages(pages),
        .layout => self.pagesChanged(),
        .metadata => self.updateWindowTitle(),
        .outline => self.outlineChanged(),
        .labels => self.labelsChanged(),
        // Shown only in Properties, which rereads them
        .attachments => {},
    }
    switch (change) {
        .pages, .all_pages, .layout => self.syncContentActions(),
        else => {},
    }
    self.tab.session.setDirty(doc.hasUnsavedChanges());
    self.annotator.syncBar();
}

/// After pages changed in number, order, size or rotation: relayout on the same page
/// number where possible and drop per-page state (renders, search, selection, jumps)
fn pagesChanged(self: *Window) void {
    const doc = self.doc orelse return;
    const keep_page = self.currentPage();
    self.layout.setPages(doc.page_sizes) catch |err| {
        std.log.err("couldn't lay out the pages: {s}", .{@errorName(err)});
        self.showToast(tr("Couldn't show the changed pages"));
        return;
    };
    if (self.renderer) |r| r.invalidateContent();
    // Old renders are shown until re-rendered
    self.cache.remapPages(doc.render_map);
    self.thumbs.remapPages(doc.render_map);
    self.annotator.reset(true);
    self.context_annot = null;
    self.images.clear();
    self.tables.forget();
    self.selection.clear(self.allocator);
    self.find.clear(true);
    self.history.clear();
    self.chapter = null;

    self.showPageTotal(doc.pageCount());

    // Before relayout, which schedules renders for all three
    self.sidebar.pagesChanged();
    if (self.page_grid) |pg| pg.pagesChanged();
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

fn ensurePageGrid(self: *Window) ?*PageGrid {
    if (self.page_grid) |pg| return pg;
    const pg = PageGrid.create(self.allocator, self) catch return null;
    _ = c.gtk_stack_add_named(self.stack, pg.root, "organize");
    self.page_grid = pg;
    return pg;
}

/// Organize Pages is shown in place of the page view
fn organizing(self: *const Window) bool {
    return if (self.page_grid) |pg| pg.shown else false;
}

/// Show Organize Pages in place of the page view, on `page`
fn enterOrganize(self: *Window, page: usize) void {
    const pg = self.ensurePageGrid() orelse return;
    const zoom_from = self.page_zoom.pageInView();
    const zoom_texture = if (zoom_from != null) self.pageInViewTexture() else null;
    self.annotator.finishPending();
    c.gtk_toggle_button_set_active(self.annot_bar.toggle, 0);
    c.gtk_widget_set_visible(cast(*c.GtkWidget, self.annot_bar.toggle), 0);
    if (self.find.active) self.find.leave(false);
    menus.setToggle(self.window, "organize-pages", true, true);
    const transition: c.GtkStackTransitionType = if (zoom_texture != null) c.GTK_STACK_TRANSITION_TYPE_NONE else c.GTK_STACK_TRANSITION_TYPE_CROSSFADE;
    c.gtk_stack_set_visible_child_full(self.stack, "organize", transition);
    c.gtk_widget_set_visible(self.organize_done, 1);
    pg.open(page);
    if (zoom_texture) |t| self.page_zoom.toGrid(t, zoom_from.?, page);
    self.annotator.updateUndoRedoState();
}

/// Back to the page view, at `page`, or where it was with null
pub fn leaveOrganize(self: *Window, page: ?usize) void {
    const pg = self.page_grid orelse return;
    if (!pg.shown) return;
    const zoom_page = page orelse pg.focus;
    const zoom_from = pg.pageRectIn(zoom_page, self.page_zoom.widget);
    const zoom_texture = if (zoom_from != null) pg.pageTexture(zoom_page) else null;
    pg.close();
    // Its thumbnails, but those the sidebar shows
    const sb = self.sidebar;
    if (sb.visible and sb.thumb_layout.pageCount() > 0) self.thumbs.dropOtherScales(sb.thumb_layout.scaleKey(sb.surface_scale)) else self.thumbs.clear();
    ui.trimHeap();
    c.gtk_widget_set_visible(self.organize_done, 0);
    menus.setToggle(self.window, "organize-pages", false, if (self.doc) |d| d.isPdf() else false);
    c.gtk_widget_set_visible(cast(*c.GtkWidget, self.annot_bar.toggle), @intFromBool(self.doc != null));
    if (self.doc == null) {
        if (zoom_texture) |t| c.g_object_unref(t);
        return;
    }
    const transition: c.GtkStackTransitionType = if (zoom_texture != null) c.GTK_STACK_TRANSITION_TYPE_NONE else c.GTK_STACK_TRANSITION_TYPE_CROSSFADE;
    c.gtk_stack_set_visible_child_full(self.stack, "viewer", transition);
    // The page view was not rendered while hidden
    if (page) |p| self.jumpToPage(p) else self.scheduleVisibleRenders();
    if (zoom_texture) |t| self.page_zoom.fromGrid(t, zoom_from.?, zoom_page);
    _ = c.gtk_widget_grab_focus(self.canvas);
}

fn onCompareDone(_: *c.GtkButton, userdata: ?*anyopaque) callconv(.c) void {
    cast(*Window, userdata.?).comparing.stop();
}

fn onCompareSyncToggled(button: *c.GtkToggleButton, userdata: ?*anyopaque) callconv(.c) void {
    if (c.gtk_toggle_button_get_active(button) != 0) cast(*Window, userdata.?).comparing.follow(.new);
}

fn onOrganizeDone(_: *c.GtkButton, userdata: ?*anyopaque) callconv(.c) void {
    cast(*Window, userdata orelse return).leaveOrganize(null);
}

/// After a change that may touch any page, e.g. an undo MuPDF can't localize
fn invalidateAndRerenderAll(self: *Window) void {
    if (self.renderer) |r| r.invalidateContent();
    self.cache.invalidateAll();
    self.thumbs.invalidateAll();
    self.restartRenders();
    self.sidebar.refreshAnnotations();
}

pub fn updateCanvasCursor(self: *Window) void {
    const cursor_name: ?[*:0]const u8 = if (self.panning) "grabbing" else if (self.annotator.signature_placement.cursor()) |name| name else if (self.annotator.hover_handle) |h| switch (h) {
        .corner => |i| if (i % 2 == 0) "nwse-resize" else "nesw-resize",
        .edge => |i| if (i % 2 == 0) "ns-resize" else "ew-resize",
        .rotate => "tpz-rotate",
        .delete => "pointer",
    } else if (self.hover == .movable) "move" else switch (self.annotator.tool) {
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
        .ink, .image, .note, .shape, .select_area, .form_field => "crosshair",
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
    self.showToast(tr("Text copied"));
}

/// Run `action`, a tool that works on the open document, from the start page: on the one
/// PDF picked, opened first, or for recognized text on several, writing copies
fn runOnPicked(self: *Window, action: keymap.Action) void {
    var paths = self.start_page.selectedPaths(self.allocator, true);
    defer paths.deinit(self.allocator);
    if (paths.items.len > 1) switch (action) {
        .recognize_text => return self.tools.recognizeFiles(),
        .remove_recognized_text => return self.tools.removeRecognizedFiles(),
        else => {},
    };
    if (paths.items.len != 1) return;
    // The card goes as the grid refreshes
    const path = self.allocator.dupeSentinel(u8, paths.items[0], 0) catch return;
    defer self.allocator.free(path);
    self.tabs.open(path, action);
}

pub fn executeAction(self: *Window, action: keymap.Action) void {
    const vh = self.layout.viewport_height;

    if (!action.available()) return;
    // With no document open, these browse the collection's folders
    if (self.doc == null) switch (action) {
        .history_back => return self.start_page.browse(.back),
        .history_forward => return self.start_page.browse(.forward),
        .prev_change => return self.start_page.browse(.up),
        else => {},
    };
    if (action.info().pdf and !self.hasPdf() and !(self.doc == null and (action.info().files or action.info().opens))) return;
    if (self.doc == null and action.info().opens) return self.runOnPicked(action);
    // While organizing, page view actions go to the grid or nowhere
    if (self.organizing()) {
        if (!action.info().organize) return;
        const pg = self.page_grid.?;
        switch (action) {
            .zoom_in => return pg.zoom(ZOOM_STEP_FACTOR),
            .zoom_out => return pg.zoom(1.0 / ZOOM_STEP_FACTOR),
            .zoom_reset, .zoom_fit_width, .zoom_fit_page => return pg.zoom(null),
            .rotate_cw => return pg.rotateSelection(90),
            .rotate_ccw => return pg.rotateSelection(-90),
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
        .page_insert_file => if (self.doc != null) self.chooseFileToInsert(self.context_page + 1),
        .page_crop => self.showCrop(self.context_page),
        .page_numbering => numbering.show(self, self.context_page),
        .page_watermark => self.showMarks(.watermark, self.context_page),
        .page_bates_numbers => self.showMarks(.bates, self.context_page),
        .page_recognize_text => self.showRecognize(self.context_page),
        .crop_pages => self.showCrop(self.currentPage()),
        .recognize_text => self.showRecognize(self.currentPage()),
        .number_pages => numbering.show(self, self.currentPage()),
        .remove_recognized_text => self.removeRecognized(null),
        .page_remove_recognized_text => self.removeRecognized(self.context_page),
        .add_watermark => if (self.doc != null) self.showMarks(.watermark, self.currentPage()) else self.tools.rewrite(.watermark),
        .add_bates_numbers => if (self.doc != null) self.showMarks(.bates, self.currentPage()) else self.tools.rewrite(.bates),
        .organize_at => if (self.organizing()) self.page_grid.?.showPage(self.context_page) else self.enterOrganize(self.context_page),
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
            // In dual mode the page beside this one is already shown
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
        .open_file => self.tabs.showOpenDialog(),
        .save_file => self.tab.session.save(),
        .save_file_as => self.tab.session.saveAs(),
        .export_form_data => FormDataActions.exportData(self),
        .import_form_data => FormDataActions.importData(self),
        .merge_documents => self.tools.merge(),
        .split_document => self.tools.split(),
        .compare_documents => self.tools.compare(),
        .next_change => self.comparing.step(1),
        .prev_change => self.comparing.step(-1),
        .review_change => self.comparing.reviewSelected(),
        .save_comparison_report => self.comparing.saveReport(),
        .compress_document => self.tools.rewrite(.compress),
        .flatten_document => self.tools.rewrite(.flatten),
        .n_up_document => self.tools.rewrite(.n_up),
        .cut_document => self.tools.rewrite(.cut),
        .poster_document => self.tools.rewrite(.poster),
        .repair_document => self.tools.rewrite(.repair),
        .export_document => self.tools.exportDocuments(),
        .protect_document => self.tools.rewrite(.protect),
        .unprotect_document => self.tools.rewrite(.unprotect),
        .print_document => self.printDocument(),
        .toggle_annotate => {
            self.setChromeVisible(true);
            // The "toggled" handler reveals the bar and resets the tool
            const active = c.gtk_toggle_button_get_active(self.annot_bar.toggle) != 0;
            c.gtk_toggle_button_set_active(self.annot_bar.toggle, @intFromBool(!active));
        },
        .undo => self.annotator.undo(),
        .redo => self.annotator.redo(),
        .open_search => if (self.doc != null) self.find.enter() else self.start_page.openSearch(.name),
        .search_text => if (self.doc != null) self.find.enter() else self.start_page.openSearch(.text),
        .search_next => self.find.step(1),
        .search_prev => self.find.step(-1),
        // The selected text, else the selected annotation
        .copy_selection => if (!self.selection.isEmpty()) {
            self.copySelectionToClipboard();
        } else if (self.annotator.selected) |ref| {
            self.annotator.copyAndTell(ref);
        },
        .cut => if (self.annotator.selected) |ref| self.annotator.cut(ref),
        .paste => self.annotator.paste(.{ self.pointer_x, self.pointer_y }),
        .paste_in_place => self.annotator.paste(null),
        .copy_annot => if (self.context_annot) |ref| self.annotator.copyAndTell(ref),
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
        .toggle_chrome => {
            const next = !self.chrome_visible;
            self.setChromeVisible(next);
            if (!next) self.showToast(tr("Press Ctrl+H to show the header bar"));
        },
        .toggle_sidebar => {
            // notify::show-sidebar forwards visibility to the sidebar
            const shown = c.adw_overlay_split_view_get_show_sidebar(self.split_view) != 0;
            c.adw_overlay_split_view_set_show_sidebar(self.split_view, @intFromBool(!shown));
            // Remembered only when docked; a narrow window's sidebar overlays the page
            if (c.adw_overlay_split_view_get_collapsed(self.split_view) == 0) {
                settings.setShowSidebar(!shown);
            }
        },
        .toggle_dark_mode => {
            // Dark mode is part of the cache key: toggling back reuses cached textures
            self.dark_mode = !self.dark_mode;
            menus.setToggle(self.window, "dark-mode", self.dark_mode, true);
            self.comparing.setDark(self.dark_mode);
            self.restartRenders();
        },
        .toggle_link_highlights => {
            self.show_links = !self.show_links;
            menus.setToggle(self.window, "highlight-links", self.show_links, true);
            Canvas.queueDraw(self.canvas);
        },
        .toggle_dual_page => self.changePageLayout("dual", tr("Dual-page view"), tr("Single-page view")),
        .toggle_continuous => self.changePageLayout("continuous", tr("Continuous scrolling"), tr("One page at a time")),
        .toggle_odd_left => self.changePageLayout("odd_left", tr("Odd pages on the left"), tr("Odd pages on the right")),
        .toggle_rtl => self.changePageLayout("rtl", tr("Right to left"), tr("Left to right")),
        .rotate_cw => self.rotateView(90),
        .rotate_ccw => self.rotateView(-90),
        .history_back, .history_forward => {
            const pos = self.scrollPos();
            const here: JumpHistory.ScrollPos = .{ .x = pos.x, .y = pos.y };
            const dest = if (action == .history_back) self.history.goBack(here) else self.history.goForward(here);
            if (dest) |d| self.scrollToView(d.x, d.y, null);
        },
        .close_document => self.tabs.closeShown(),
        .new_window => self.tabs.openWindow(),
        .new_tab => self.tabs.newTab(),
        .tab_overview => self.tabs.showOverview(),
        .next_tab => self.tabs.step(.next),
        .prev_tab => self.tabs.step(.prev),
        .move_tab_left => self.tabs.move(.prev),
        .move_tab_right => self.tabs.move(.next),
        // Every window, each asking about its own unsaved changes
        .quit => forEachWindow(struct {
            fn call(w: *Window) void {
                c.gtk_window_close(cast(*c.GtkWindow, w.window));
            }
        }.call),
        .highlight_selection => self.annotator.highlightSelection(),
        .redact_selection => self.annotator.redactSelection(),
        .link_selection => self.annotator.linkSelection(),
        .edit_annot => if (self.context_annot) |ref| self.annotator.editAnnot(ref),
        .add_note => if (self.context_point) |p| self.annotator.addNote(p.page, p.at),
        .attach_file => if (self.context_point) |p| self.annotator.attachFile(p.page, p.at),
        .add_bookmark => self.bookmarks.addAtView(),
        .add_bookmark_here => if (self.bookmark_point) |p| self.bookmarks.add(p.page, p.y_pt),
        .rename_bookmark, .move_bookmark_up, .move_bookmark_down, .indent_bookmark, .outdent_bookmark, .delete_bookmark => self.bookmarks.run(action),
        .manage_signatures => _ = signatures.showManager(self.allocator, self.io, cast(*c.GtkWidget, self.window)),
        .sign_with_certificate => if (self.context_point) |p| SignWithCertificate.show(self, p.page, p.at),
        .remove_signature => if (self.context_signature) |obj| remove_signature.ask(self, obj),
        .sign_document => self.tools.sign(),
        .reply_annot => if (self.context_annot) |ref| self.annotator.showComments(ref, false, true),
        .change_image => if (self.context_annot) |ref| self.annotator.changeImage(ref),
        .save_attachment => if (self.context_annot) |ref| self.annotator.saveAttachment(ref),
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
        .copy_table => self.tables.copyContext(),
        .save_table => self.tables.saveContext(),
        .copy_area => self.images.copyArea(),
        .recognize_area => self.recognizeArea(),
        .remove_recognized_area => self.removeRecognizedArea(),
        .save_area => self.images.saveArea(),
        .copy_context_link => if (self.context_link_uri) |uri| {
            ui.setClipboardText(self.canvas, uri.ptr);
            self.showToast(tr("Link copied"));
        },
        .about => dialogs.showAbout(cast(*c.GtkWidget, self.window)),
        .show_shortcuts => dialogs.showShortcuts(cast(*c.GtkWidget, self.window)),
        .show_preferences => settings.showDialog(cast(*c.GtkWidget, self.window)),
        .show_properties => {
            if (self.properties_dialog) |dialog| return c.gtk_window_present(dialog);
            const doc = self.doc orelse return;
            const dialog = properties.show(
                self.allocator,
                cast(*c.GtkWidget, self.window),
                doc,
                self.tab.session.path orelse "",
                self.sidebar.signatures.checked,
            ) orelse return;
            self.properties_dialog = dialog;
            c.g_object_add_weak_pointer(@ptrCast(dialog), @ptrCast(&self.properties_dialog));
        },
        .open_main_menu => {
            // The main menu is in the sidebar: show it, then open the menu once on screen
            c.adw_overlay_split_view_set_show_sidebar(self.split_view, 1);
            const button: *c.GtkWidget = if (self.doc == null) cast(*c.GtkWidget, self.start_menu_btn) else cast(*c.GtkWidget, self.main_menu_btn);
            _ = c.gtk_widget_add_tick_callback(button, &popupMenuWhenShown, null, null);
        },
    }
}

fn printDocument(self: *Window) void {
    const doc = self.doc orelse return;
    const n = doc.pageCount();
    if (n == 0) return;
    const parent = cast(*c.GtkWindow, self.window);
    if (print.prints_pdf and doc.isPdf()) return print.printPdf(parent, n, self.currentPage(), Window, self, writePagesForPrint, printFailed);
    print.printDocument(parent, n, Window, self, renderPageForPrint);
}

/// The PDF's pages, with their annotations and unsaved changes
fn writePagesForPrint(self: *Window, pages: []const usize, path: [:0]const u8) bool {
    const doc = self.doc orelse return false;
    if (!doc.isPdf()) return false;
    doc.extractPages(pages, path) catch {
        self.showDocError(tr("Couldn't print the document"));
        return false;
    };
    return true;
}

/// `reason` goes to the log, as it may be technical and in English only
fn printFailed(self: *Window, reason: [*:0]const u8) void {
    self.showToast(tr("Couldn't print the document"));
    std.log.warn("Printing: {s}", .{reason});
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
    const s_key = self.layout.scaleKey(self.surface_scale);
    const vis = self.layout.visibleRange(scroll.y, @floatFromInt(height), 0);

    const matches = self.find.search.matches.items;
    var match_cursor = self.find.search.firstOnOrAfter(vis.start);

    var p = vis.start;
    while (p < vis.end) : (p += 1) {
        const at = PagePane.drawPage(snapshot, &self.cache, &self.layout, self.viewKey(p, s_key), self.surface_scale, scroll, self.dark_mode);
        const rx = at.x;
        const ry = at.y;

        // Highlight fillable form fields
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

        // Selection or dragged highlight. Line boxes overlap, so draw them solid and apply
        // opacity to the group, keeping overlaps no darker
        if (self.selection.isOn(p)) {
            const color = self.annotator.selectionColor();
            c.gtk_snapshot_push_opacity(snapshot, color[3]);
            for (self.selection.rects) |r| {
                const hr = self.layout.pageRectToScreen(p, rx, ry, r, 1.0);
                draw.rect(snapshot, hr.x, hr.y, hr.w, hr.h, .{ color[0], color[1], color[2], 1.0 });
            }
            c.gtk_snapshot_pop(snapshot);
        }
        // Alt+drag or Select Area box, kept once dragged
        if (self.selection.page == p) if (self.selection.box()) |box| {
            const r = self.layout.pageRectToScreen(p, rx, ry, box, 0.0);
            const color = self.annotator.selectionColor();
            draw.rect(snapshot, r.x, r.y, r.w, r.h, .{ color[0], color[1], color[2], color[3] * 0.4 });
            draw.rectOutline(snapshot, r.x, r.y, r.w, r.h, 1.0, .{ color[0], color[1], color[2], 0.9 });
        };

        self.comparing.drawPage(snapshot, .new, p, rx, ry, &self.layout);
        self.annotator.drawPage(snapshot, p, rx, ry);
    }
    self.annotator.drawSelection(snapshot);
}

/// Tint and outline the fillable form fields of `page`, and those to sign (drawn at rx, ry)
fn drawFillableFields(self: *Window, snapshot: draw.Snapshot, doc: *Document, page: usize, rx: f32, ry: f32) void {
    const fill = draw.rgba3(draw.accent, 0.12);
    const edge = draw.rgba3(draw.accent, 0.55);
    const annots = doc.cachedPageAnnots(page) orelse return self.listPageInfoLater();
    for (annots) |a| {
        if (!Annotator.isActionable(a)) continue;
        // Nor the one being moved, drawn where it goes instead
        if (doc.hidden_annot) |h| if (h.page_index == page and h.obj_num == a.obj_num) continue;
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

/// List what a draw skipped because MuPDF was too slow for a frame, then redraw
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
    // The page under the pointer, for hover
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

fn onCanvasMap(_: *c.GtkWidget, userdata: ?*anyopaque) callconv(.c) void {
    cast(*Window, userdata.?).unshown_position = null;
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
        // Fitted zooms follow the window: keep the top line in place, as the old offset now
        // falls elsewhere
        self.relayout(pos.x, self.anchorScrollY(anchor));
    } else {
        Canvas.setVirtualSize(self.canvas, self.layout.total_width, self.layout.total_height);
        self.scheduleVisibleRenders();
    }
}

/// Top of the view: a page and the fraction down it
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
    self.savePositionSoon();
    self.updatePageIndicator(scroll_y);
    self.updateChapter(scroll_y);
    self.scheduleVisibleRenders();
    self.comparing.follow(.new);
}

pub fn queueCanvasDraw(self: *Window) void {
    Canvas.queueDraw(self.canvas);
}

/// The page and unrotated page y at `fraction` down the view
pub fn spotAt(self: *const Window, fraction: f64) Layout.Spot {
    return self.layout.spotAtY(self.scrollPos().y + fraction * self.layout.viewport_height);
}

/// Scroll so page y `y_pt` of `page` is `fraction` down the view
pub fn scrollToSpot(self: *Window, page: usize, y_pt: f32, fraction: f64) void {
    if (self.layout.pageCount() == 0) return;
    const y = self.layout.yOfSpot(page, y_pt) - fraction * self.layout.viewport_height;
    self.scrollToView(self.scrollPos().x, @max(0, y), @min(page, self.layout.pageCount() - 1));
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
        const t = tex orelse continue;
        switch (k.target) {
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
        }
    }
    if (redraw) Canvas.queueDraw(self.canvas);
    if (view_rendered) {
        self.readHoveredText();
        self.page_zoom.viewRendered();
    }
    if (thumbs_rendered) {
        self.sidebar.thumbnailsRendered();
        if (self.page_grid) |pg| pg.thumbnailsRendered();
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
    self.sidebar.setVisible(shown and self.doc != null);
    self.preview.setVisible(shown and self.doc == null);
}

/// Docking again shows the sidebar; keep it hidden if the user hid it
fn onSplitViewCollapsedNotify(sv: *c.AdwOverlaySplitView, _: ?*c.GParamSpec, _: ?*anyopaque) callconv(.c) void {
    if (c.adw_overlay_split_view_get_collapsed(sv) != 0) return;
    c.adw_overlay_split_view_set_show_sidebar(sv, @intFromBool(settings.current.show_sidebar));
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
    // Handles come and go with editing
    Canvas.queueDraw(self.canvas);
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

/// Keyboard focus among the controls keeps them shown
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
            // Back to the page, so its keys (e, Esc…) work at once
            if (self.annotator.pickTool(tool)) _ = c.gtk_widget_grab_focus(self.canvas);
        },
        .color => |rgb| self.annotator.setColor(rgb),
        .markup => |m| self.annotator.setMarkupKind(m),
        .shape => |s| self.annotator.setShapeKind(s),
        .field => |k| self.annotator.setFieldKind(k),
        .font => |f| self.annotator.setFont(f.family, f.size),
        .text_family => |f| self.annotator.restyleWords(InlineText.setFamily, .{f}),
        .decoration => |d| self.annotator.restyleWords(InlineText.setDecoration, .{ d.d, d.on }),
        .highlight => |rgb| self.annotator.restyleWords(InlineText.setHighlight, .{rgb}),
        .alignment => |a| self.annotator.restyleWords(InlineText.setAlignment, .{a}),
        .spacing => |sp| self.annotator.restyleWords(InlineText.setSpacing, .{sp}),
        .list => |kind| self.annotator.restyleWords(InlineText.toggleList, .{kind}),
        .stroke_width => |w| self.annotator.setStrokeWidth(w),
        .overlay_text => |t| self.annotator.setOverlayText(t),
        .overlay_repeat => |r| self.annotator.setOverlayRepeat(r),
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
        if (self.organizing()) self.page_grid.?.showPage(page) else self.jumpToPage(page);
    }
    _ = c.gtk_widget_grab_focus(if (self.organizing()) self.page_grid.?.canvas else self.canvas);
}

/// Page named in the page entry: a printed label first, as in Papers, else its number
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

/// New windows open as the last one closed
fn onCloseSaveSize(win: *c.GtkWindow, _: ?*anyopaque) callconv(.c) c.gboolean {
    // The size it had before maximizing or going fullscreen
    var width: c_int = 0;
    var height: c_int = 0;
    c.gtk_window_get_default_size(win, &width, &height);
    settings.setWindowState(width, height, c.gtk_window_is_maximized(win) != 0);
    return 0;
}

/// Keys for the start page and the header bar's entries; shortcuts are in `shortcuts.zig`
fn onKeyPressed(
    keys: *c.GtkEventControllerKey,
    keyval: c.guint,
    _: c.guint,
    state: c.GdkModifierType,
    userdata: ?*anyopaque,
) callconv(.c) c.gboolean {
    const self: *Window = cast(*Window, userdata orelse return 0);
    const focused = c.gtk_window_get_focus(cast(*c.GtkWindow, self.window));

    // Typing on the start page searches, as in Files
    if (self.doc == null and c.gtk_widget_get_visible(cast(*c.GtkWidget, self.start_page.root)) != 0) {
        const typing = if (focused) |f| !isTextInput(f) else true;
        if (typing and self.start_page.typeToSearch(keys, keyval, state)) return 1;
    }

    const f = focused orelse return 0;
    if (c.gtk_widget_is_ancestor(f, cast(*c.GtkWidget, self.page_entry)) != 0) {
        if (keyval != c.GDK_KEY_Escape) return 0;
        _ = c.gtk_widget_grab_focus(self.canvas);
        return 1;
    }
    if (self.find.active and c.gtk_widget_is_ancestor(f, cast(*c.GtkWidget, self.header_search.entry)) != 0) {
        if (keyval == c.GDK_KEY_Escape) {
            self.find.leave(true);
            return 1;
        }
        if (keyval == c.GDK_KEY_Return and (state & c.GDK_SHIFT_MASK) != 0) {
            self.find.step(-1);
            return 1;
        }
    }
    return 0;
}

/// The page view's own keys, before its shortcuts: the annotation tools', and Escape
/// letting go of what is going on. Not while a child, as the text being typed, has focus
fn onCanvasKey(_: *c.GtkEventControllerKey, keyval: c.guint, _: c.guint, state: c.GdkModifierType, userdata: ?*anyopaque) callconv(.c) c.gboolean {
    const self: *Window = cast(*Window, userdata orelse return 0);
    if (c.gtk_widget_has_focus(self.canvas) == 0 or self.organizing()) return 0;
    if (self.annotator.onKey(keyval, state)) return 1;
    if (keyval != c.GDK_KEY_Escape) return 0;
    if (!self.selection.isEmpty() or self.selection.box() != null) {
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
    return 0;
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
            // Select it, as a Select tool click would, to move, restyle or delete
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
            menus.showThumbContextMenu(self.window, e.widget, e.x, e.y, .{
                .can_delete = doc.pageCount() > 1,
                .has_text_layer = doc.isPdf() and (doc.hasTextLayers(&.{e.page}) catch true),
            });
        },
        .bookmark_menu => |e| self.bookmarks.showMenu(e.index, e.widget, e.x, e.y),
        .signature_menu => |e| {
            self.context_signature = e.obj_num;
            menus.showSignatureContextMenu(e.widget, self.sidebar.root, e.x, e.y);
        },
        .bookmark_key => |e| switch (e.key) {
            .rename => self.bookmarks.rename(e.index),
            .delete => self.bookmarks.edit(e.index, .remove),
        },
        .search_result => |index| self.find.select(index),
        .tab_shown => {},
        .signatures_checked => |summary| self.toastSignatures(summary),
    }
}

/// Gone after a while if all hold, else kept until closed
fn toastSignatures(self: *Window, summary: signature_status.Summary) void {
    var buf: [256]u8 = undefined;
    const toast = c.adw_toast_new(summary.text(&buf).ptr);
    c.adw_toast_set_use_markup(toast, 0);
    c.adw_toast_set_button_label(toast, tr("_Show Signatures"));
    if (summary.verdict != .valid) {
        c.adw_toast_set_timeout(toast, 0);
        c.adw_toast_set_priority(toast, c.ADW_TOAST_PRIORITY_HIGH);
    }
    connect(toast, "button-clicked", &onShowSignatures, self);
    connect(toast, "dismissed", &onSignedToastDismissed, self);
    self.signed_toast = toast;
    c.adw_toast_overlay_add_toast(self.toast_overlay, toast);
}

fn dismissSignedToast(self: *Window) void {
    if (self.signed_toast) |t| c.adw_toast_dismiss(t);
}

fn onSignedToastDismissed(toast: *c.AdwToast, data: ?*anyopaque) callconv(.c) void {
    const self = cast(*Window, data.?);
    if (self.signed_toast == toast) self.signed_toast = null;
}

fn onShowSignatures(_: *c.AdwToast, data: ?*anyopaque) callconv(.c) void {
    const self = cast(*Window, data.?);
    self.sidebar.showSignatures();
    c.adw_overlay_split_view_set_show_sidebar(self.split_view, 1);
}

/// Crop Margins, about page `page`
fn showCrop(self: *Window, page: usize) void {
    const doc = self.doc orelse return;
    if (page >= doc.pageCount()) return;
    self.annotator.finishPending();
    self.crop_page = page;
    // Unknown (e.g. a document MuPDF can't read): any may be
    const cropped = doc.croppedPages(self.allocator) catch null;
    crop.show(self.allocator, cast(*c.GtkWidget, self.window), page, doc.pageCount(), cropped, Window, self, onCropChosen);
}

fn onCropChosen(self: *Window, opts: crop.Options) void {
    const doc = self.doc orelse return;
    const pages = opts.pages.pages(self.allocator, self.crop_page, doc.pageCount()) orelse {
        self.showToast(tr("Pages no longer exist"));
        return;
    };
    self.cropping.start(self, pages, opts.crop);
}

/// Recognize Text, about page `page`
fn showRecognize(self: *Window, page: usize) void {
    const doc = self.doc orelse return;
    if (page >= doc.pageCount()) return;
    self.annotator.finishPending();
    self.crop_page = page;
    recognize.show(self.allocator, cast(*c.GtkWidget, self.window), doc.pageCount(), Window, self, onRecognizeChosen);
}

fn onRecognizeChosen(self: *Window, opts: recognize.Options) void {
    const doc = self.doc orelse return;
    const pages = opts.pages.pages(self.allocator, self.crop_page, doc.pageCount()) orelse {
        self.showToast(tr("Pages no longer exist"));
        return;
    };
    self.recognizing.start(self, pages, opts, null);
}

/// Recognize Text inside the right-clicked box, unasked, in the language read in last
fn recognizeArea(self: *Window) void {
    const area = self.images.area orelse return;
    if (self.doc == null) return;
    self.annotator.finishPending();
    const code = recognize.defaultLanguageCode();
    if (!recognize.isInstalled(code)) return self.showRecognize(area.page);
    const pages = self.allocator.dupe(usize, &.{area.page}) catch return;
    self.recognizing.start(self, pages, .{ .language = code, .skip_text = false }, area.box);
}

/// Take the text Recognize Text laid inside the right-clicked box off it
fn removeRecognizedArea(self: *Window) void {
    const doc = self.doc orelse return;
    const area = self.images.area orelse return;
    self.annotator.finishPending();
    const removed = doc.removeTextLayerIn(area.page, area.box) catch return self.showDocError(tr("Couldn't remove the text"));
    if (!removed) return self.showToast(tr("No recognized text in the area"));
    self.showUndoToast(tr("Removed recognized text from the area"));
}

/// Take the text Recognize Text laid over the page `page`, else over every page
fn removeRecognized(self: *Window, page: ?usize) void {
    const doc = self.doc orelse return;
    self.annotator.finishPending();
    const pages = if (page) |p| self.allocator.dupe(usize, &.{p}) catch return else allPages(self.allocator, doc.pageCount()) orelse return;
    defer self.allocator.free(pages);
    for (pages) |p| if (p >= doc.pageCount()) return;
    const n = doc.removeTextLayers(pages) catch return self.showDocError(tr("Couldn't remove the text"));
    if (n == 0) return self.showToast(if (page != null) tr("No recognized text on this page") else tr("No recognized text"));
    var buf: [128]u8 = undefined;
    self.showUndoToast(i18n.print(&buf, i18n.trn("Removed recognized text from %d page", "Removed recognized text from %d pages", n), .{@as(c_int, @intCast(n))}).ptr);
}

/// 0 to `count`, owned
fn allPages(allocator: std.mem.Allocator, count: usize) ?[]usize {
    const pages = allocator.alloc(usize, count) catch return null;
    for (pages, 0..) |*p, i| p.* = i;
    return pages;
}

/// Add Watermark or Add Bates Numbers, about page `page`
fn showMarks(self: *Window, kind: watermarks.Kind, page: usize) void {
    const doc = self.doc orelse return;
    if (page >= doc.pageCount()) return;
    self.annotator.finishPending();
    self.crop_page = page;
    watermarks.show(self.allocator, cast(*c.GtkWidget, self.window), kind, .{ .doc = .{ .doc = doc, .current = self.crop_page } }, Window, self, onMarksChosen);
}

fn onMarksChosen(self: *Window, opts: watermarks.Options) void {
    defer opts.deinit(self.allocator);
    const doc = self.doc orelse return;
    const pages = opts.pages.pages(self.allocator, self.crop_page, doc.pageCount()) orelse {
        self.showToast(tr("Pages no longer exist"));
        return;
    };
    defer self.allocator.free(pages);
    switch (opts.kind) {
        .watermark => doc.addWatermark(pages, opts.text, opts.mark) catch return self.showDocError(tr("Couldn't add the watermark")),
        .bates => doc.addBatesNumbers(pages, opts.text, opts.start, opts.digits, opts.mark) catch return self.showDocError(tr("Couldn't number the pages")),
    }
}

/// Rotate `pages` clockwise by `degrees`; they stay in place, and selected in Organize Pages
pub fn rotatePages(self: *Window, pages: []const usize, degrees: i32) void {
    const doc = self.doc orelse return;
    if (pages.len == 0) return;
    doc.rotatePages(pages, degrees) catch self.showDocError(tr("Couldn't rotate the pages"));
}

/// Delete `pages`, selecting the page after the first in Organize Pages; false on failure
pub fn deletePages(self: *Window, pages: []const usize) bool {
    const doc = self.doc orelse return false;
    if (pages.len == 0) return false;
    if (pages.len >= doc.pageCount()) {
        self.showToast(tr("A document needs at least one page"));
        return false;
    }
    doc.deletePages(pages) catch {
        self.showDocError(tr("Couldn't delete the pages"));
        return false;
    };
    if (self.organizing()) self.page_grid.?.changed(@min(pages[0], doc.pageCount() - 1), 1);
    return true;
}

/// Ask for PDFs to insert before page `at`
pub fn chooseFileToInsert(self: *Window, at: usize) void {
    self.insert_at = at;
    const dialog = dialogs.fileDialog(tr("Insert Pages From"), .pdf);
    defer c.g_object_unref(dialog);
    c.gtk_file_dialog_open_multiple(dialog, cast(*c.GtkWindow, self.window), null, &onInsertChosen, self);
}

fn onInsertChosen(source: ?*c.GObject, result: ?*c.GAsyncResult, userdata: ?*anyopaque) callconv(.c) void {
    const self: *Window = cast(*Window, userdata orelse return);
    const files = c.gtk_file_dialog_open_multiple_finish(cast(*c.GtkFileDialog, source orelse return), result, null) orelse return;
    defer c.g_object_unref(files);
    self.insertFiles(self.insert_at, cast(*c.GListModel, files));
}

/// Insert the local files in `files` (GFiles) before page `at`, in order, as one undo
/// step; selected in Organize Pages
pub fn insertFiles(self: *Window, at: usize, files: *c.GListModel) void {
    const doc = self.doc orelse return;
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
    const inserted = doc.insertFiles(at, paths.items) catch
        return self.showDocError(tr("Couldn't insert the PDFs"));
    if (inserted > 0 and self.organizing()) self.page_grid.?.changed(at, inserted);
}

fn rotateContextPage(self: *Window, degrees: i32) void {
    const doc = self.doc orelse return;
    if (self.context_page >= doc.pageCount()) return;
    self.annotator.finishPending();
    self.rotatePages(&.{self.context_page}, degrees);
}

fn deleteContextPage(self: *Window) void {
    const doc = self.doc orelse return;
    if (self.context_page >= doc.pageCount()) return;
    self.annotator.finishPending();
    if (!self.deletePages(&.{self.context_page})) return;
    // No Undo button in sight outside the grid and annotation bar: offer one in the toast
    const editing = c.gtk_toggle_button_get_active(self.annot_bar.toggle) != 0;
    if (!self.organizing() and !editing) {
        var buf: [64]u8 = undefined;
        self.showUndoToast(i18n.print(&buf, tr("Page %d deleted"), .{@as(c_int, @intCast(self.context_page + 1))}).ptr);
    }
}

fn onCanvasTooltip(_: *c.GtkWidget, x: c_int, y: c_int, keyboard: c.gboolean, tooltip: *c.GtkTooltip, userdata: ?*anyopaque) callconv(.c) c.gboolean {
    const self: *Window = cast(*Window, userdata orelse return 0);
    if (keyboard != 0) return 0;
    const text = self.annotator.fieldTooltip(self.allocator, @floatFromInt(x), @floatFromInt(y)) orelse return 0;
    defer self.allocator.free(text);
    c.gtk_tooltip_set_text(tooltip, text.ptr);
    return 1;
}

fn onPointerLeave(_: *c.GtkEventControllerMotion, userdata: ?*anyopaque) callconv(.c) void {
    const self: *Window = cast(*Window, userdata orelse return);
    self.pointer_inside = false;
}

fn onPointerMotion(_: *c.GtkEventControllerMotion, x: f64, y: f64, userdata: ?*anyopaque) callconv(.c) void {
    const self: *Window = cast(*Window, userdata orelse return);
    self.pointer_inside = true;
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

/// What the pointer at `at` would act on with the current tool. Only reads cached
/// page content, as MuPDF may be busy rendering; the rest is read when idle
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
    // A just-made annotation moves, as with Select
    const moves = if (annot) |a| a.annot.annot_type.can(.move) and self.annotator.isSelected(a.ref()) else false;
    return switch (self.annotator.tool) {
        .select => blk: {
            // Form fields too, as a click fills them in
            if (self.annotator.annotAt(at, true)) |hit| {
                // Fields too, while editing
                if (hit.annot.annot_type != .widget or self.annotator.inEditMode())
                    break :blk if (hit.annot.annot_type.can(.move) and self.annotator.inEditMode()) .movable else .clickable;
                if (Annotator.isActionable(hit.annot))
                    break :blk if (hit.annot.widget_type == .text) .text else .clickable;
            }
            break :blk if (self.linkAt(at) != null) .clickable else switch (content) {
                .text => .text,
                .image => .image,
                .none => .none,
            };
        },
        .freetext => if (free_text) .clickable else .none,
        // Text added earlier, and the document's own lines
        .edit_text => if (free_text or content == .text) .text else .none,
        .redact => if (content == .text) .text else .none,
        // Fields move and resize, rather than fill in
        .form_field => if (self.annotator.annotAt(at, true)) |hit| if (hit.annot.annot_type == .widget) .movable else .none else .none,
        else => if (moves) .movable else .none,
    };
}

/// Read the hovered page's text if drawn, then refresh the hover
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

/// Where the pointer is over the pages, else their middle, for the Menu key
fn contextMenuPoint(self: *Window) ?[2]f64 {
    if (self.doc == null) return null;
    if (self.pointer_inside) return .{ self.pointer_x, self.pointer_y };
    return .{ self.layout.viewport_width * 0.5, self.layout.viewport_height * 0.5 };
}

/// Context menu for what is under (x, y): link, annotation, image or selected text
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
    self.context_signature = null;
    var annot_kind: ?Document.AnnotType.Kind = null;
    // A form field's entries change the form, so they come from a menu chosen on purpose
    if (self.annotator.annotAtViewport(x, y, false) orelse self.annotator.annotAtViewport(x, y, true)) |hit| {
        self.context_annot = hit.ref();
        annot_kind = hit.annot.annot_type.kind();
        if (hit.annot.widget_type == .signed) self.context_signature = hit.annot.obj_num;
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

    // The selected box under the pointer can be copied as an image; a table under the
    // pointer, or in the box, as a table
    self.tables.clear();
    self.images.area = null;
    if (annot_kind == null) if (self.doc) |doc| if (self.hitTestViewport(x, y)) |hit| {
        const sel = self.selection;
        const box: ?SelectionRect = if (sel.page == hit.page_index) sel.box() else null;
        if (box) |b| if (hit.x_pt >= b.x0 and hit.x_pt <= b.x1 and hit.y_pt >= b.y0 and hit.y_pt <= b.y1) {
            self.images.area = .{ .page = hit.page_index, .box = b };
        };
        self.tables.find(doc, hit.page_index, .{ .x = hit.x_pt, .y = hit.y_pt }, box);
    };

    menus.showContextMenu(self.window, self.canvas, x, y, .{
        .has_selection = !self.selection.isEmpty(),
        .markup_picker = if (pdf and !self.selection.isEmpty()) Annotator.MarkupPicker.create(&self.annotator) else null,
        .has_external_link = self.context_link_uri != null,
        .annot = annot_kind,
        .signed_field = self.context_signature != null,
        .can_add_note = self.context_point != null,
        .can_add_bookmark = self.bookmark_point != null,
        .signature_picker = if (self.context_point != null) Annotator.SignaturePicker.create(self.allocator, &self.annotator) else null,
        .has_image = self.images.context != null,
        .has_table = self.tables.context != null,
        .has_area = self.images.area != null,
        .area_text = if (pdf) if (self.images.area) |area| .{
            // Offered should the page not be read: it says so itself
            .has_text = self.doc.?.hasTextLayerIn(area.page, area.box) catch true,
        } else null else null,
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
    if ((mods & c.GDK_CONTROL_MASK) == 0) return 0;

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
    const claim = cast(*c.GtkGesture, gesture);
    // The on-page editors select their own text
    if (self.annotator.inline_text.contains(start_x, start_y) or self.annotator.onFieldEditor(start_x, start_y)) {
        _ = c.gtk_gesture_set_state(claim, c.GTK_EVENT_SEQUENCE_DENIED);
        return;
    }
    self.selection.dragging = false;
    self.press_x = start_x;
    self.press_y = start_y;
    if (self.layout.pageCount() == 0) return;

    const hit = self.hitTestViewport(start_x, start_y);
    // Alt+drag, or a drag with Select Area, selects a box, wherever it starts: a column, part
    // of a table, or a figure to copy as an image
    const mods = c.gtk_event_controller_get_current_event_state(cast(*c.GtkEventController, gesture));
    if (mods & c.GDK_ALT_MASK != 0 or self.annotator.tool == .select_area) if (hit) |at| {
        _ = c.gtk_gesture_set_state(claim, c.GTK_EVENT_SEQUENCE_CLAIMED);
        self.selection.begin(at.page_index, .{ .x = at.x_pt, .y = at.y_pt }, .block);
        return;
    };
    if (self.annotator.dragBegin(start_x, start_y, hit)) {
        _ = c.gtk_gesture_set_state(claim, c.GTK_EVENT_SEQUENCE_CLAIMED);
        return;
    }
    // Text and annotations over an image keep their drags; a scanned page's text layer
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
    if (self.annotator.dragUpdate(self.press_x, self.press_y, offset_x, offset_y, (mods & c.GDK_SHIFT_MASK) != 0, (mods & c.GDK_CONTROL_MASK) != 0)) return;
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
    // Out of `refreshRecents` and `reflowAllBooks`
    c.g_object_set_data(cast(*c.GObject, self.window), WINDOW_KEY, null);
    self.comparing.stop();
    self.page_zoom.deinit();
    if (self.zoom_label_idle != 0) _ = c.g_source_remove(self.zoom_label_idle);
    self.zoom_label_idle = 0;
    if (self.page_info_idle != 0) _ = c.g_source_remove(self.page_info_idle);
    self.page_info_idle = 0;
    if (self.floating_hide_timer != 0) _ = c.g_source_remove(self.floating_hide_timer);
    self.floating_hide_timer = 0;
    self.progress.deinit();
    self.tools.deinit();
    self.closeDocument(false);
    self.tabs.deinit();
    self.annot_bar.destroy();
    self.annotator.deinit(self.allocator);
    self.sidebar.deinit();
    self.header_search.deinit();
    self.preview.deinit();
    self.start_page.deinit();
    if (self.page_grid) |pg| pg.deinit();
    self.history.deinit();
    self.find.deinit();
    self.chapter_marks.deinit(self.allocator);
    self.completed_scratch.deinit(self.allocator);
    self.cache.deinit();
    self.thumbs.deinit();
    self.layout.deinit();
    self.allocator.destroy(self);
}
