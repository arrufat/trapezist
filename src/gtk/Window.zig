//! Main application window: header chrome, tabs, document lifecycle, action dispatch, and mode coordination.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const c = @import("c");

const Document = @import("core").Document;
const SelectionRect = Document.SelectionRect;
const RenderedPixmap = Document.RenderedPixmap;
const Layout = @import("core").Layout;
const geometry = @import("core").geometry;
const PointPt = geometry.PointPt;
const Renderer = @import("Renderer.zig");
const CompletedRender = Renderer.CompletedRender;
const JumpHistory = @import("Window/JumpHistory.zig");
const VimNav = @import("Window/VimNav.zig");
const LinkHints = @import("Window/LinkHints.zig");
const Sidebar = @import("Sidebar.zig");
const Annotator = @import("Annotator.zig");
const InlineText = Annotator.InlineText;
const Tab = @import("Window/Tab.zig");
const Tabs = @import("Window/Tabs.zig");
const Viewport = @import("Window/Viewport.zig");
const ContextActions = @import("Window/ContextActions.zig");
const WindowSearch = @import("Window/Search.zig");
const Tools = @import("Window/Tools.zig");
const Cropping = @import("Window/Cropping.zig");
const Comparing = @import("Window/Comparing.zig");
const Recognizing = @import("Window/Recognizing.zig");
const Progress = @import("Window/Progress.zig");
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
const Canvas = @import("Canvas.zig");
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
const menus = @import("menus.zig");
const print = @import("print.zig");
const PageGrid = @import("PageGrid.zig");
const AutoHide = @import("AutoHide.zig");
const PagePicker = @import("PagePicker.zig");
const Presentation = @import("Presentation.zig");
const numbering = @import("numbering.zig");
const watermarks = @import("watermarks.zig");
const cast = ui.cast;
const connect = ui.connect;

const DEFAULT_CACHE_BYTES: usize = 96 * 1024 * 1024;
const THUMB_CACHE_BYTES: usize = 32 * 1024 * 1024;
const SCROLL_STEP_PX: f64 = 72.0;
const ZOOM_STEP_FACTOR: f64 = 1.15;
const FLOATING_HIDE_MS = 1000;
const FLOATING_REACH = 80.0;
const VIM_TIMEOUT_MS: c.guint = 3000;
const WINDOW_KEY = "tpz-window";

const Window = @This();

/// Pointer hover target used for canvas cursor selection.
pub const Hover = enum { none, clickable, movable, text, image };

allocator: Allocator,
io: Io,

window: *c.AdwApplicationWindow,
toast_overlay: *c.AdwToastOverlay,
split_view: *c.AdwOverlaySplitView,
/// Sidebar stack: document sidebar or start-page preview/details.
sidebar_stack: *c.GtkStack,
toolbar_view: *c.AdwToolbarView,
/// Active toast summarizing document signatures on open.
signed_toast: ?*c.AdwToast = null,
window_title: *c.AdwWindowTitle,
/// Header center stack: `window_title`, `view_switch`, or `search`.
title_stack: *c.GtkStack,
/// Start-page view switcher (Collection | Recents).
view_switch: *c.AdwToggleGroup,
/// Header search entry and document search state.
search: WindowSearch,
stack: *c.GtkStack,
canvas: *c.GtkWidget,
/// Side-by-side comparison container holding the reference pane and viewer.
compare_split: *c.GtkBox,
viewer_overlay: *c.GtkOverlay,
compare_done: *c.GtkWidget,
compare_sync: *c.GtkToggleButton,
page_entry: *c.GtkEntry,
page_total_label: *c.GtkLabel,
main_menu_btn: *c.GtkMenuButton,
start_menu_btn: *c.GtkMenuButton,
zoom_button: *c.GtkButton,
/// Auto-hiding floating zoom controls over the bottom-right of the viewport.
floating: AutoHide,
vim_badge: *c.GtkLabel,
annot_bar: *Annotator.Bar,
present_btn: *c.GtkWidget,
progress: Progress,
doc_menu_btn: *c.GtkWidget,
page_slot: *c.GtkWidget,
organize_done: *c.GtkWidget,
start_page: StartPage,
preview: Preview,
page_zoom: PageZoom,
sidebar: *Sidebar,
/// Organize Pages view, created on demand.
page_grid: ?*PageGrid = null,
/// Active presentation mode session, created on demand.
presentation: ?*Presentation = null,

/// Shown tab's document.
doc: ?*Document = null,
renderer: ?*Renderer = null,
/// Active tab (or the start-page placeholder tab).
tab: *Tab,
tabs: Tabs,
viewport: Viewport = .{},
annotator: Annotator = .{},
selection: TextSelection = .{},
context: ContextActions = .{},
tools: Tools = .{},
cropping: Cropping = .{},
comparing: Comparing = .{},
recognizing: Recognizing = .{},
signing: ?*Signing = null,
removing: ?*remove_signature.Removal = null,
layout: Layout,
cache: ui.TextureCache,
/// Shared thumbnail texture cache for the sidebar and Organize Pages.
thumbs: ui.TextureCache,
history: JumpHistory,
vim: VimNav.Pending = .{},
vim_timer: c.guint = 0,
marks: VimNav.Marks = .{},
link_hints: LinkHints = .{},
position_timer: c.guint = 0,
position_dirty: bool = false,
/// Page index last rendered as the start-page hover preview for this document.
pictured_page: ?usize = null,
/// Target reading position set before the canvas was first mapped.
unshown_position: ?recents.Position = null,
context_link_uri: ?[:0]u8 = null,
context_annot: ?Document.AnnotRef = null,
context_signature: ?i32 = null,
/// Page point where the context menu opened, for new notes/attachments/signatures.
context_point: ?struct { page: usize, at: PointPt } = null,
bookmark_point: ?struct { page: usize, y_pt: f32 } = null,
context_page: usize = 0,
insert_at: usize = 0,
crop_page: usize = 0,
/// Weak reference to the open Properties dialog.
properties_dialog: ?*c.GtkWindow = null,
completed_scratch: std.ArrayList(CompletedRender) = .empty,

surface_scale: f64 = 1.0,
chrome_visible: bool = true,
dark_mode: bool = false,
show_links: bool = false,
shown_row: usize = 0,
hover: Hover = .none,
last_reported_page: usize = std.math.maxInt(usize),
chapter: ?usize = null,
chapter_marks: std.ArrayList(ChapterMark) = .empty,
chapter_marks_gen: ?u32 = null,

pointer_inside: bool = false,
pointer_x: f64 = 0.0,
pointer_y: f64 = 0.0,

/// Create a window, hidden until `reveal`.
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
    const window_title: *c.AdwWindowTitle = cast(*c.AdwWindowTitle, c.adw_window_title_new("", ""));
    const title_stack: *c.GtkStack = cast(*c.GtkStack, c.gtk_stack_new());
    // Non-homogeneous so the title does not force narrow windows to the search entry's width.
    c.gtk_stack_set_hhomogeneous(title_stack, 0);
    _ = c.gtk_stack_add_named(title_stack, cast(*c.GtkWidget, window_title), "title");

    var search = WindowSearch.create(allocator);
    errdefer search.deinit();
    const search_clamp = c.adw_clamp_new();
    c.adw_clamp_set_maximum_size(cast(*c.AdwClamp, search_clamp), 400);
    c.adw_clamp_set_child(cast(*c.AdwClamp, search_clamp), search.root);
    _ = c.gtk_stack_add_named(title_stack, search_clamp, "search");

    const view_switch = cast(*c.AdwToggleGroup, c.adw_toggle_group_new());
    for ([_][2][*:0]const u8{ .{ "collection", tr("Collection") }, .{ "recents", tr("Recents") } }) |t| {
        const toggle = c.adw_toggle_new();
        c.adw_toggle_set_name(toggle, t[0]);
        c.adw_toggle_set_label(toggle, t[1]);
        c.adw_toggle_group_add(view_switch, toggle);
    }
    c.adw_toggle_group_set_active_name(view_switch, @tagName(settings.current.start_view));
    c.gtk_widget_set_valign(cast(*c.GtkWidget, view_switch), c.GTK_ALIGN_CENTER);
    c.gtk_widget_set_halign(cast(*c.GtkWidget, view_switch), c.GTK_ALIGN_CENTER);
    c.gtk_widget_set_hexpand(cast(*c.GtkWidget, view_switch), 0);
    c.adw_toggle_group_set_homogeneous(view_switch, 1);
    _ = c.gtk_stack_add_named(title_stack, cast(*c.GtkWidget, view_switch), "views");
    c.gtk_stack_set_visible_child_name(title_stack, "title");
    c.adw_header_bar_set_title_widget(header_bar, cast(*c.GtkWidget, title_stack));

    const sidebar_btn = ui.iconButton("sidebar-show-symbolic", tr("Toggle Sidebar"), &.{});
    c.adw_header_bar_pack_start(header_bar, sidebar_btn);

    const back_btn = ui.iconButton("go-previous-symbolic", tr("Back"), &.{});
    c.gtk_actionable_set_action_name(cast(*c.GtkActionable, back_btn), "win.history-back");
    c.adw_header_bar_pack_start(header_bar, back_btn);

    const forward_btn = ui.iconButton("go-next-symbolic", tr("Forward"), &.{});
    c.gtk_actionable_set_action_name(cast(*c.GtkActionable, forward_btn), "win.history-forward");
    c.adw_header_bar_pack_start(header_bar, forward_btn);

    const page_box: *c.GtkBox = cast(*c.GtkBox, c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 4));
    const page_entry: *c.GtkEntry = cast(*c.GtkEntry, c.gtk_entry_new());
    c.gtk_editable_set_width_chars(cast(*c.GtkEditable, page_entry), 4);
    c.gtk_editable_set_max_width_chars(cast(*c.GtkEditable, page_entry), 5);
    c.gtk_editable_set_alignment(cast(*c.GtkEditable, page_entry), 0.5);
    c.gtk_widget_set_tooltip_text(cast(*c.GtkWidget, page_entry), tr("Go to Page"));
    const page_total_label: *c.GtkLabel = cast(*c.GtkLabel, c.gtk_label_new("/ 0"));
    c.gtk_widget_add_css_class(cast(*c.GtkWidget, page_total_label), "dim-label");
    c.gtk_label_set_ellipsize(page_total_label, c.PANGO_ELLIPSIZE_END);
    c.gtk_box_append(page_box, cast(*c.GtkWidget, page_entry));
    c.gtk_box_append(page_box, cast(*c.GtkWidget, page_total_label));
    const page_slot = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 0);
    c.gtk_box_append(cast(*c.GtkBox, page_slot), cast(*c.GtkWidget, page_box));

    const doc_menu_btn = menus.documentMenuButton();
    c.adw_header_bar_pack_end(header_bar, doc_menu_btn);

    const annot_bar = try Annotator.Bar.create(&onAnnotBarEvent, self);
    errdefer annot_bar.destroy();
    c.gtk_widget_set_visible(cast(*c.GtkWidget, annot_bar.toggle), 0);
    c.adw_header_bar_pack_end(header_bar, cast(*c.GtkWidget, annot_bar.toggle));

    const present_btn = ui.iconButton("media-playback-start-symbolic", tr("Present (F5)"), &.{});
    c.gtk_actionable_set_action_name(cast(*c.GtkActionable, present_btn), "win.present");
    c.gtk_widget_set_visible(present_btn, 0);
    c.adw_header_bar_pack_end(header_bar, present_btn);

    const organize_done = c.gtk_button_new_with_mnemonic(tr("_Done"));
    c.gtk_widget_add_css_class(organize_done, "suggested-action");
    c.gtk_widget_set_visible(organize_done, 0);
    c.adw_header_bar_pack_end(header_bar, organize_done);

    const compare_done = c.gtk_button_new_with_mnemonic(tr("_Done"));
    c.gtk_widget_add_css_class(compare_done, "suggested-action");
    c.gtk_widget_set_visible(compare_done, 0);
    c.adw_header_bar_pack_end(header_bar, compare_done);
    const compare_sync = cast(*c.GtkToggleButton, ui.iconToggle("insert-link-symbolic", tr("Sync Views")));
    c.gtk_toggle_button_set_active(compare_sync, 1);
    c.gtk_widget_set_visible(cast(*c.GtkWidget, compare_sync), 0);
    c.adw_header_bar_pack_end(header_bar, cast(*c.GtkWidget, compare_sync));

    const progress = Progress.create();
    c.adw_header_bar_pack_end(header_bar, progress.widget());
    const tabs: Tabs = .create();
    c.adw_header_bar_pack_end(header_bar, tabs.button);

    c.adw_toolbar_view_add_top_bar(toolbar_view, cast(*c.GtkWidget, header_bar));
    c.adw_toolbar_view_add_top_bar(toolbar_view, cast(*c.GtkWidget, tabs.bar));
    c.adw_toolbar_view_add_bottom_bar(toolbar_view, annot_bar.widget());
    c.adw_toolbar_view_set_bottom_bar_style(toolbar_view, c.ADW_TOOLBAR_RAISED);

    const main_menu_btn = menus.primaryMenuButton(win, Window, self, executeAction);
    c.adw_header_bar_pack_end(sidebar.header, main_menu_btn);
    const start_menu_btn: *c.GtkMenuButton = cast(*c.GtkMenuButton, c.gtk_menu_button_new());
    c.gtk_menu_button_set_menu_model(start_menu_btn, c.gtk_menu_button_get_menu_model(cast(*c.GtkMenuButton, main_menu_btn)));
    c.gtk_menu_button_set_icon_name(start_menu_btn, "open-menu-symbolic");
    c.gtk_widget_set_tooltip_text(cast(*c.GtkWidget, start_menu_btn), tr("Main Menu"));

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

    dialogs.setupAdaptiveLayout(win, split_view, &.{
        .{ .max_width_sp = 680.0 },
        .{ .max_width_sp = 500.0, .hide = &.{ cast(*c.GtkWidget, page_box), cast(*c.GtkWidget, tabs.bar) }, .show = &.{tabs.button} },
    });
    const preview_sidebar = try Sidebar.create(allocator, io, &self.preview.thumbs, start_page.details.root, &Preview.onSidebarEvent, &self.preview);
    _ = c.gtk_stack_add_named(sidebar_stack, preview_sidebar.root, "start");
    c.adw_header_bar_pack_end(preview_sidebar.header, cast(*c.GtkWidget, start_menu_btn));
    c.adw_header_bar_pack_start(header_bar, page_slot);
    c.adw_header_bar_pack_end(header_bar, cast(*c.GtkWidget, start_page.view_btn));

    const canvas = Viewport.createCanvas(self);
    const scrolled = ui.scrolledFor(canvas, .{ .hpolicy = c.GTK_POLICY_AUTOMATIC });
    c.gtk_scrolled_window_set_kinetic_scrolling(scrolled, 1);

    const viewer_overlay: *c.GtkOverlay = cast(*c.GtkOverlay, c.gtk_overlay_new());
    c.gtk_overlay_set_child(viewer_overlay, cast(*c.GtkWidget, scrolled));
    c.gtk_overlay_add_overlay(viewer_overlay, cast(*c.GtkWidget, floating));
    c.gtk_widget_add_css_class(cast(*c.GtkWidget, floating), "tpz-autohide");
    const vim_badge: *c.GtkLabel = cast(*c.GtkLabel, c.gtk_label_new(""));
    const vim_badge_w = cast(*c.GtkWidget, vim_badge);
    c.gtk_widget_add_css_class(vim_badge_w, "tpz-floating");
    c.gtk_widget_add_css_class(vim_badge_w, "tpz-vim-badge");
    c.gtk_widget_add_css_class(vim_badge_w, "numeric");
    c.gtk_widget_set_halign(vim_badge_w, c.GTK_ALIGN_START);
    c.gtk_widget_set_valign(vim_badge_w, c.GTK_ALIGN_END);
    c.gtk_widget_set_margin_start(vim_badge_w, 18);
    c.gtk_widget_set_margin_bottom(vim_badge_w, 18);
    c.gtk_widget_set_can_target(vim_badge_w, 0);
    c.gtk_widget_set_visible(vim_badge_w, 0);
    c.gtk_overlay_add_overlay(viewer_overlay, vim_badge_w);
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

    const page_zoom = PageZoom.create(self);
    const stack_overlay = c.gtk_overlay_new();
    c.gtk_overlay_set_child(cast(*c.GtkOverlay, stack_overlay), cast(*c.GtkWidget, stack));
    c.gtk_overlay_add_overlay(cast(*c.GtkOverlay, stack_overlay), page_zoom.widget);
    c.gtk_overlay_add_overlay(cast(*c.GtkOverlay, stack_overlay), cast(*c.GtkWidget, tabs.view));
    c.adw_toolbar_view_set_content(toolbar_view, stack_overlay);
    c.adw_overlay_split_view_set_content(split_view, cast(*c.GtkWidget, toolbar_view));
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
        .search = search,
        .stack = stack,
        .canvas = canvas,
        .page_entry = page_entry,
        .page_total_label = page_total_label,
        .main_menu_btn = cast(*c.GtkMenuButton, main_menu_btn),
        .start_menu_btn = start_menu_btn,
        .zoom_button = zoom_button,
        .floating = .{ .widget = cast(*c.GtkWidget, floating), .in_use = &hasFocusInside, .shown = true },
        .vim_badge = vim_badge,
        .annot_bar = annot_bar,
        .present_btn = present_btn,
        .progress = progress,
        .doc_menu_btn = doc_menu_btn,
        .page_slot = page_slot,
        .organize_done = organize_done,
        .start_page = start_page,
        .preview = .init(allocator, preview_sidebar),
        .page_zoom = page_zoom,
        .sidebar = sidebar,
        .layout = Layout.init(allocator),
        .cache = ui.TextureCache.init(allocator, DEFAULT_CACHE_BYTES),
        .thumbs = ui.TextureCache.init(allocator, THUMB_CACHE_BYTES),
        .history = JumpHistory.init(allocator),
        .tab = undefined,
        .tabs = tabs,
    };
    self.tab = try Tab.create(self);
    self.tabs.connect();
    self.search.connect();
    self.progress.connect();
    self.syncLayoutToggles();
    self.layout.fit_width_padding = 0;

    connect(start_page.open_button, "clicked", actionSignal(.open_file), self);
    self.start_page.connect();
    ui.connect(self.view_switch, "notify::active-name", &onViewSwitched, self);
    self.preview.connect();
    connect(win, "notify::is-active", &onActiveChanged, self);
    connect(sidebar_btn, "clicked", actionSignal(.toggle_sidebar), self);
    connect(zoom_in_btn, "clicked", actionSignal(.zoom_in), self);
    connect(zoom_out_btn, "clicked", actionSignal(.zoom_out), self);
    connect(zoom_button, "clicked", &onZoomCycleClicked, self);
    connect(win, "notify::current-breakpoint", &onBreakpointChanged, self);
    connect(annot_bar.toggle, "toggled", &onAnnotToggleChanged, self);
    connect(organize_done, "clicked", &onOrganizeDone, self);
    connect(compare_done, "clicked", &onCompareDone, self);
    connect(compare_sync, "toggled", &onCompareSyncToggled, self);
    ui.setActionEnabled(cast(*c.GActionMap, win), "save-comparison-report", false);
    self.syncHistoryActions();
    connect(page_entry, "activate", &onPageEntryActivate, self);
    connect(split_view, "notify::show-sidebar", &onSplitViewShowSidebarNotify, self);
    connect(split_view, "notify::collapsed", &onSplitViewCollapsedNotify, self);
    // Set once: toggling before first layout causes AdwOverlaySplitView to allocate a negative width.
    c.adw_overlay_split_view_set_show_sidebar(split_view, @intFromBool(settings.current.show_sidebar));
    connect(doc_menu_btn, "notify::active", &onDocMenuActive, self);
    connect(overlay_motion, "motion", &onOverlayMotion, self);
    connect(overlay_motion, "leave", &onOverlayLeave, self);
    // Save size before Tabs.onCloseRequest may intercept close for unsaved changes.
    connect(win, "close-request", &onCloseSaveSize, null);
    connect(win, "close-request", &Tabs.onCloseRequest, &self.tabs);
    connect(win, "destroy", &onWindowDestroy, self);

    ui.onKey(win, false, &onKeyPressed, self);
    c.gtk_widget_add_controller(cast(*c.GtkWidget, win), shortcuts.editingController());
    c.gtk_widget_add_controller(cast(*c.GtkWidget, win), shortcuts.tabsController());
    ui.onKey(canvas, true, &onCanvasKey, self);
    c.gtk_widget_add_controller(canvas, shortcuts.viewController());

    Viewport.connectControllers(self, scrolled);

    const drop_target: *c.GtkDropTarget = c.gtk_drop_target_new(c.g_file_get_type(), c.GDK_ACTION_COPY).?;
    connect(drop_target, "drop", &Tabs.onFileDrop, &self.tabs);
    c.gtk_widget_add_controller(cast(*c.GtkWidget, win), cast(*c.GtkEventController, drop_target));

    return self;
}

/// Present the window, showing the start page unless a document or password prompt is active.
pub fn reveal(self: *Window) void {
    if (self.doc == null and self.tab.session.pending_pw_path == null) self.showStart(null, null, null);
    c.gtk_window_present(cast(*c.GtkWindow, self.window));
}

/// Transition that brought a document into the viewport.
pub const Shown = union(enum) {
    opened,
    reloaded: geometry.ScrollPos,
    switched: ?recents.Position,
};

/// Attach and display `new_doc` in the active tab.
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

    self.renderer = Renderer.init(self.allocator, self.io, new_doc, 3, &Viewport.onRenderCompletedIdle, self) catch |err| {
        std.log.err("couldn't start rendering: {s}", .{@errorName(err)});
        self.closeDocument(true);
        self.showToast(tr("Couldn't open the document"));
        return;
    };

    self.chapter = null;
    self.updateWindowTitle();

    const pdf = new_doc.isPdf();
    if (!pdf) c.gtk_toggle_button_set_active(self.annot_bar.toggle, 0);
    c.gtk_widget_set_visible(cast(*c.GtkWidget, self.annot_bar.toggle), 1);
    c.gtk_widget_set_sensitive(cast(*c.GtkWidget, self.annot_bar.toggle), @intFromBool(pdf));
    self.syncPresentButton();
    self.syncToolActions();
    menus.showBookFont(self.doc_menu_btn, new_doc.isReflowable());
    self.showStartChrome(false);
    menus.setToggle(self.window, "organize-pages", false, pdf);
    self.showPageTotal(new_doc.pageCount());

    const from_start = c.gtk_stack_get_visible_child(self.stack) == cast(*c.GtkWidget, self.start_page.root);
    c.gtk_stack_set_visible_child_full(self.stack, "viewer", if (from_start) c.GTK_STACK_TRANSITION_TYPE_CROSSFADE else c.GTK_STACK_TRANSITION_TYPE_NONE);
    Canvas.setVirtualSize(self.canvas, self.layout.total_width, self.layout.total_height);
    switch (how) {
        .reloaded => |pos| Viewport.scrollToView(self, pos.x, pos.y, null),
        .opened => {
            Viewport.scrollToView(self, 0.0, 0.0, 0);
            self.floating.show();
            self.floating.hideLater(2000);
        },
        .switched => |pos| if (pos) |p| Viewport.showReadingPosition(self, p) else Viewport.scrollToView(self, 0.0, 0.0, 0),
    }
    const y = switch (how) {
        .reloaded => |pos| pos.y,
        .opened => 0.0,
        .switched => |pos| if (pos) |p| Viewport.anchorScrollY(self, .{ .page = @min(p.page, self.layout.pageCount() -| 1), .fraction = p.fraction }) else 0.0,
    };

    self.last_reported_page = std.math.maxInt(usize);
    self.sidebar.loadDocument(new_doc, self.renderer.?, self.surface_scale);
    if (self.tab.session.path) |p| self.sidebar.signatures.check(self.io, p, self.tab.session.password, how == .opened);
    self.updatePageIndicator(y);
    self.updateChapter(y);
    Viewport.updateZoomLabel(self);
    Viewport.scheduleVisibleRenders(self);
    Canvas.queueDraw(self.canvas);
    if (keep == null) _ = c.gtk_widget_grab_focus(self.canvas);
    self.comparing.documentShown();
}

/// Close and free the active tab's document and session state.
pub fn closeDocument(self: *Window, update_ui: bool) void {
    self.stopPresentation();
    self.tools.exporting.stop(update_ui);
    self.cropping.stop(false);
    self.recognizing.stop(false);
    if (self.signing) |s| s.release(update_ui);
    if (self.removing) |r| r.release(update_ui);
    self.comparing.documentClosed();
    if (update_ui) self.leaveDocumentModes() else if (self.page_grid) |pg| pg.close();
    if (update_ui) self.savePosition() else self.cancelSavePosition();
    self.tab.session.forget();
    self.history.clear();
    self.marks.clear();
    self.syncHistoryActions();
    if (self.detachDocument(update_ui)) |d| {
        d.deinit();
        ui.trimHeap();
    }
}

/// Close modal/overlay modes bound to the currently shown document.
pub fn leaveDocumentModes(self: *Window) void {
    self.stopPresentation();
    self.closeProperties();
    self.leaveOrganize(null);
}

pub fn startPresentation(self: *Window) void {
    if (self.presentation != null or self.doc == null) return;
    if (self.organizing()) self.leaveOrganize(null);
    const win = cast(*c.GtkWindow, self.window);
    const was_maximized = c.gtk_window_is_maximized(win) != 0;
    self.presentation = Presentation.start(self) catch |err| {
        std.log.err("Couldn't start presentation: {}", .{err});
        self.showToast(tr("Couldn't start presentation"));
        return;
    };
    self.presentation.?.owner_was_maximized = was_maximized;
    c.gtk_widget_set_visible(cast(*c.GtkWidget, self.window), 0);
}

pub fn stopPresentation(self: *Window) void {
    const p = self.presentation orelse return;
    const ended_on = p.current_slide;
    const was_maximized = p.owner_was_maximized;
    self.presentation = null;
    const destroying = c.gtk_widget_in_destruction(cast(*c.GtkWidget, self.window)) != 0;
    if (!destroying) {
        const win = cast(*c.GtkWindow, self.window);
        c.gtk_widget_set_visible(cast(*c.GtkWidget, self.window), 1);
        if (was_maximized) c.gtk_window_maximize(win);
        c.gtk_window_present(win);
    }
    p.destroy();
    if (!destroying and self.doc != null and ended_on < self.layout.pageCount()) {
        Viewport.jumpToPage(self, ended_on);
        _ = c.gtk_widget_grab_focus(self.canvas);
    }
}

pub fn togglePresentation(self: *Window) void {
    if (self.presentation != null) self.stopPresentation() else self.startPresentation();
}

/// True when the active document is a fixed-layout deck whose majority of pages are landscape.
pub fn looksLikeSlides(self: *const Window) bool {
    const doc = self.doc orelse return false;
    if (doc.isReflowable() or doc.page_sizes.len == 0) return false;
    const swapped = self.layout.rotation_deg == 90 or self.layout.rotation_deg == 270;
    var landscape: usize = 0;
    for (doc.page_sizes) |sz| {
        const w = if (swapped) sz.height else sz.width;
        const h = if (swapped) sz.width else sz.height;
        if (w > h) landscape += 1;
    }
    return landscape * 2 > doc.page_sizes.len;
}

pub fn syncPresentButton(self: *Window) void {
    c.gtk_widget_set_visible(self.present_btn, @intFromBool(!self.organizing() and self.looksLikeSlides()));
}

fn closeProperties(self: *Window) void {
    if (self.properties_dialog) |dialog| {
        c.g_object_remove_weak_pointer(@ptrCast(dialog), @ptrCast(&self.properties_dialog));
        self.properties_dialog = null;
        c.gtk_window_close(dialog);
    }
}

/// Detach and return the active document while clearing per-document UI state.
pub fn detachDocument(self: *Window, update_ui: bool) ?*Document {
    self.closeProperties();
    self.cancelSavePosition();
    if (update_ui) {
        self.clearVimPending();
        self.link_hints.cancel(self);
    } else {
        ui.removeSource(&self.vim_timer);
        self.vim.clear();
        self.link_hints.active = false;
        self.link_hints.typed_len = 0;
        self.link_hints.items.clearRetainingCapacity();
    }
    self.pictured_page = null;
    self.unshown_position = null;
    if (self.context_link_uri) |uri| {
        self.allocator.free(uri);
        self.context_link_uri = null;
    }
    self.context_annot = null;
    self.context.forgetAll(self.allocator);
    self.annotator.reset(update_ui);
    if (update_ui) {
        self.chapter = null;
        c.adw_window_title_set_subtitle(self.window_title, "");
        self.annot_bar.setDirty(false);
        ui.setActionEnabled(cast(*c.GActionMap, self.window), "save", false);
        self.annot_bar.setUndoRedo(false, false);
    }
    self.selection.clear(self.allocator);
    if (update_ui) self.search.leave(false) else self.search.clear(false);
    self.sidebar.clear(update_ui);
    if (update_ui) self.dismissSignedToast() else self.signed_toast = null;
    if (self.hover != .none) {
        self.hover = .none;
        if (update_ui) Viewport.updateCanvasCursor(self);
    }
    if (self.renderer) |r| {
        r.deinit();
        self.renderer = null;
    }
    self.cache.clearAndFree();
    self.thumbs.clearAndFree();
    self.layout.clear();
    const doc = self.doc;
    self.doc = null;
    return doc;
}

/// Close the current document and transition back to the start page.
pub fn backToStart(self: *Window) void {
    if (self.doc == null) return;
    self.tab.from_start = false;
    self.comparing.stop();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path: ?[]const u8 = if (self.tab.session.path) |p| blk: {
        @memcpy(path_buf[0..p.len], p);
        break :blk path_buf[0..p.len];
    } else null;
    const zoom_from = self.page_zoom.pageInView();
    const zoom_texture = if (zoom_from != null and path != null) Viewport.pageInViewTexture(self) else null;
    self.closeDocument(true);
    self.showStart(path, zoom_texture, zoom_from);
}

/// Display the start page, optionally animating a closing page back into `path`'s card.
pub fn showStart(self: *Window, path: ?[]const u8, zoom_texture: ?*c.GdkTexture, zoom_from: ?c.graphene_rect_t) void {
    c.gtk_toggle_button_set_active(self.annot_bar.toggle, 0);
    c.gtk_widget_set_visible(cast(*c.GtkWidget, self.annot_bar.toggle), 0);
    c.gtk_widget_set_visible(self.present_btn, 0);
    c.adw_window_title_set_subtitle(self.window_title, "");
    c.gtk_window_set_title(cast(*c.GtkWindow, self.window), "Trapezist");
    self.start_page.refresh();
    if (path) |p| self.start_page.select(p);
    self.showStartChrome(true);
    if (path) |p| self.start_page.openCover(p);
    const transition: c.GtkStackTransitionType = if (zoom_texture != null) c.GTK_STACK_TRANSITION_TYPE_NONE else c.GTK_STACK_TRANSITION_TYPE_CROSSFADE;
    c.gtk_stack_set_visible_child_full(self.stack, "empty", transition);
    if (zoom_texture) |t| {
        self.page_zoom.close(t, zoom_from.?, path.?);
    } else if (path) |p| {
        self.start_page.closeCover(p);
    }
}

fn syncContentActions(self: *Window) void {
    const doc = self.doc orelse return;
    const map = cast(*c.GActionMap, self.window);
    if (doc.has_text_layer) |has| ui.setActionEnabled(map, "remove-recognized-text", has);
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

/// Enable/disable PDF and file-tool actions according to the active document and running jobs.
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
    if (self.tools.running()) return menus.disableFileTools(self.window);
    menus.enableFileTools(self.window);
}

/// Synchronize Save action and dirty indicator with session and inline-text state.
pub fn syncSave(self: *Window) void {
    const on = self.tab.session.dirty or self.annotator.inline_text.isModified();
    self.annot_bar.setDirty(on);
    ui.setActionEnabled(cast(*c.GActionMap, self.window), "save", on);
}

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
    self.syncHistoryActions();
}

/// Enable Back/Forward header buttons and shortcuts from the active view's history.
pub fn syncHistoryActions(self: *Window) void {
    const can_back = if (self.doc != null) self.history.canGoBack() or self.tab.from_start else self.start_page.canBrowse(.back);
    const can_fwd = if (self.doc != null) self.history.canGoForward() else self.start_page.canBrowse(.forward);
    const map = cast(*c.GActionMap, self.window);
    ui.setActionEnabled(map, "history-back", can_back);
    ui.setActionEnabled(map, "history-forward", can_fwd);
}

fn hasPdf(self: *const Window) bool {
    const doc = self.doc orelse return false;
    return doc.isPdf();
}

// ---- Viewport Forwarding Surface ----

pub const scrollPos = Viewport.scrollPos;

pub const currentPage = Viewport.currentPage;

pub const hitTestViewport = Viewport.hitTestViewport;

pub const viewportToPagePt = Viewport.viewportToPagePt;

pub const screenRect = Viewport.screenRect;

pub const pageDrawn = Viewport.pageDrawn;

pub const jumpTo = Viewport.jumpTo;

pub fn showPage(self: *Window, page_index: usize) void {
    Viewport.jumpToLocation(self, page_index, 0.0, false);
}

pub fn showPageAt(self: *Window, page_index: usize, y_pt: f32) void {
    Viewport.jumpToLocation(self, page_index, y_pt, false);
}

pub const scrollToView = Viewport.scrollToView;

pub const readingPosition = Viewport.readingPosition;

pub const showReadingPosition = Viewport.showReadingPosition;

pub const imageAtViewport = Viewport.imageAtViewport;

pub const textAtViewport = Viewport.textAtViewport;

pub const updateCanvasCursor = Viewport.updateCanvasCursor;

pub fn queueCanvasDraw(self: *Window) void {
    Canvas.queueDraw(self.canvas);
}

pub const spotAt = Viewport.spotAt;

pub const scrollToSpot = Viewport.scrollToSpot;

// ---- Toasts & Titles ----

pub fn showToast(self: *Window, msg: [*:0]const u8) void {
    ui.toast(self.toast_overlay, msg);
}

/// Target kind for the Open action on a written-output toast.
pub const Written = enum { document, file, folder };

pub fn showWrittenToast(self: *Window, msg: [*:0]const u8, path: [:0]const u8, what: Written) void {
    const toast = c.adw_toast_new(msg);
    c.adw_toast_set_button_label(toast, switch (what) {
        .document, .file => tr("_Open"),
        .folder => tr("_Open Folder"),
    });
    c.g_object_set_data_full(cast(*c.GObject, toast), "tpz-path", c.g_strdup(path.ptr), &c.g_free);
    connect(toast, "button-clicked", switch (what) {
        .document => &onOpenWritten,
        .file, .folder => &onLaunchWritten,
    }, self);
    c.adw_toast_overlay_add_toast(self.toast_overlay, toast);
}

fn writtenPath(toast: *c.AdwToast) ?[*:0]const u8 {
    return @ptrCast(c.g_object_get_data(cast(*c.GObject, toast), "tpz-path") orelse return null);
}

fn onOpenWritten(toast: *c.AdwToast, data: ?*anyopaque) callconv(.c) void {
    const self = cast(*Window, data.?);
    self.tabs.open(std.mem.span(writtenPath(toast) orelse return), .none);
}

fn onLaunchWritten(toast: *c.AdwToast, data: ?*anyopaque) callconv(.c) void {
    const self = cast(*Window, data.?);
    ui.launchFile(cast(*c.GtkWindow, self.window), writtenPath(toast) orelse return);
}

fn showUndoToast(self: *Window, msg: [*:0]const u8) void {
    const toast = c.adw_toast_new(msg);
    c.adw_toast_set_button_label(toast, tr("_Undo"));
    c.adw_toast_set_action_name(toast, "win.undo");
    c.adw_toast_overlay_add_toast(self.toast_overlay, toast);
}

/// Show a localized toast for a failed document operation and log MuPDF's error detail.
pub fn showDocError(self: *Window, msg: [*:0]const u8) void {
    self.showDocErrorFor(self.doc, msg);
}

pub fn showDocErrorFor(self: *Window, doc_opt: ?*Document, msg: [*:0]const u8) void {
    self.showToast(msg);
    const doc = doc_opt orelse return;
    const reason = doc.lastError();
    if (reason.len > 0) std.log.warn("{s}: {s}", .{ msg, reason });
    doc.clearError();
}

pub fn updateWindowTitle(self: *Window) void {
    if (self.tab.session.path == null) return;
    var title_buf: [256]u8 = undefined;
    const title_z = self.tab.title(&title_buf);
    c.adw_window_title_set_title(self.window_title, title_z.ptr);
    c.gtk_window_set_title(cast(*c.GtkWindow, self.window), title_z.ptr);
    self.updateWindowSubtitle();
    self.tab.updatePage();
}

fn updateWindowSubtitle(self: *Window) void {
    const path = self.tab.session.path orelse return;
    const chapter: ?[:0]const u8 = if (self.chapter) |i| blk: {
        const doc = self.doc orelse break :blk null;
        const outline = doc.getOutline();
        break :blk if (i < outline.len) outline[i].title else null;
    } else null;
    var sub_buf: [256]u8 = undefined;
    const sub_z = if (chapter) |ch|
        ch
    else blk: {
        var meta_buf: [256]u8 = undefined;
        const has_title = if (self.doc) |d| d.title(&meta_buf) != null else false;
        break :blk if (has_title) ui.copyZ(&sub_buf, std.Io.Dir.path.basename(path)) orelse "" else "";
    };
    c.adw_window_title_set_subtitle(self.window_title, sub_z.ptr);
}

pub fn setChromeVisible(self: *Window, visible: bool) void {
    self.chrome_visible = visible;
    c.adw_toolbar_view_set_reveal_top_bars(self.toolbar_view, @intFromBool(visible));
    c.adw_toolbar_view_set_reveal_bottom_bars(self.toolbar_view, @intFromBool(visible));
    c.gtk_widget_set_visible(self.floating.widget, @intFromBool(visible));
    self.annot_bar.setChrome(visible);
}

fn onBreakpointChanged(win: *c.AdwApplicationWindow, _: ?*c.GParamSpec, userdata: ?*anyopaque) callconv(.c) void {
    cast(*Window, userdata orelse return).annot_bar.setNarrow(c.adw_application_window_get_current_breakpoint(win) != null);
}

// ---- Chapters & Page Indicator ----

const ChapterMark = struct { y: f64, outline_index: usize };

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
    std.mem.sort(ChapterMark, self.chapter_marks.items, {}, struct {
        fn lessThan(_: void, a: ChapterMark, b: ChapterMark) bool {
            return a.y < b.y;
        }
    }.lessThan);
    return self.chapter_marks.items;
}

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

pub fn updateChapter(self: *Window, scroll_y: f64) void {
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

pub fn updatePageIndicator(self: *Window, scroll_y: f64) void {
    if (self.layout.pageCount() == 0) return;
    const cur = self.layout.currentPage(scroll_y, self.layout.viewport_height);
    if (cur == self.last_reported_page) return;
    self.last_reported_page = cur;
    self.sidebar.setActivePage(cur);

    const doc = self.doc orelse return;
    var buf: [24]u8 = undefined;
    c.gtk_editable_set_text(cast(*c.GtkEditable, self.page_entry), ui.pageLabel(doc, cur, &buf).ptr);
    if (!doc.hasPageLabels()) return;
    var total_buf: [48]u8 = undefined;
    // Translators: the page number beside its printed label, as in "iv (4 of 120)"
    const total = i18n.print(&total_buf, tr("(%d of %d)"), .{ @as(c_int, @intCast(cur + 1)), @as(c_int, @intCast(self.layout.pageCount())) });
    c.gtk_label_set_text(self.page_total_label, total.ptr);
}

// ---- Multi-Window Helpers & Start Page Chrome ----

fn forEachWindow(comptime f: fn (*Window) void) void {
    forEachWindowCtx({}, struct {
        fn call(_: void, w: *Window, _: void) void {
            f(w);
        }
    }.call, {});
}

pub fn forEachWindowCtx(ctx: anytype, comptime f: anytype, arg: anytype) void {
    const list = c.gtk_window_list_toplevels();
    defer c.g_list_free(list);
    var node: ?*c.GList = list;
    while (node) |n| : (node = n.next) {
        const w = Window.of(cast(*c.GtkWindow, n.data)) orelse continue;
        f(ctx, w, arg);
    }
}

pub fn reflowAllBooks() void {
    forEachWindow(struct {
        fn call(w: *Window) void {
            w.tab.session.reflow();
            for (w.tabs.list.items) |t| if (t != w.tab) t.session.reflow();
        }
    }.call);
}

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

pub fn showHeaderSearch(self: *Window, on: bool) void {
    if (self.search.shown == on) return;
    self.search.shown = on;
    self.syncTitleStack();
    if (on and c.adw_overlay_split_view_get_collapsed(self.split_view) != 0)
        c.adw_overlay_split_view_set_show_sidebar(self.split_view, 0);
}

fn syncStartTitle(self: *Window) void {
    const has_items = self.start_page.listing();
    const label = switch (self.start_page.view) {
        .collection => tr("Collection"),
        .recents => tr("Recent Documents"),
    };
    c.adw_window_title_set_title(self.window_title, if (has_items) label else "");
    self.start_page.showHeaderButtons(true);
    self.syncTitleStack();
    for (self.tabs.list.items) |tab| {
        if (tab.isRecents()) tab.updatePage();
    }
}

fn syncTitleStack(self: *Window) void {
    const name: [*:0]const u8 = if (self.search.shown) "search" else if (self.doc == null) "views" else "title";
    c.gtk_stack_set_visible_child_name(self.title_stack, name);
}

fn onViewSwitched(group: *c.AdwToggleGroup, _: ?*c.GParamSpec, userdata: ?*anyopaque) callconv(.c) void {
    const self: *Window = cast(*Window, userdata orelse return);
    const name = std.mem.span(c.adw_toggle_group_get_active_name(group) orelse return);
    const view = std.meta.stringToEnum(settings.StartView, name) orelse return;
    self.start_page.closeSearch();
    self.start_page.setView(view);
    self.syncStartTitle();
    self.syncHistoryActions();
}

pub fn saveAllPositions() void {
    forEachWindow(savePosition);
}

fn onActiveChanged(win: *c.GtkWindow, _: ?*c.GParamSpec, userdata: ?*anyopaque) callconv(.c) void {
    const self: *Window = cast(*Window, userdata orelse return);
    if (c.gtk_window_is_active(win) != 0 and self.doc == null) self.refreshStartPage();
}

pub fn savePositionSoon(self: *Window) void {
    if (self.tab.session.path == null) return;
    if (self.position_timer != 0) {
        self.position_dirty = true;
        return;
    }
    self.position_dirty = false;
    self.position_timer = c.g_timeout_add(1000, &onPositionTimer, self);
}

fn onPositionTimer(userdata: ?*anyopaque) callconv(.c) c.gboolean {
    const self: *Window = cast(*Window, userdata orelse return c.G_SOURCE_REMOVE);
    if (self.position_dirty) {
        self.position_dirty = false;
        return @intFromBool(c.G_SOURCE_CONTINUE);
    }
    self.position_timer = 0;
    self.savePosition();
    return c.G_SOURCE_REMOVE;
}

fn cancelSavePosition(self: *Window) void {
    self.position_dirty = false;
    ui.removeSource(&self.position_timer);
}

pub fn savePosition(self: *Window) void {
    self.cancelSavePosition();
    const path = self.tab.session.path orelse return;
    const pos = self.readingPosition() orelse return;
    var changed = recents.moved(self.allocator, self.io, path, pos);
    if (self.pictured_page != pos.page) {
        self.pictured_page = pos.page;
        if (pos.page == 0) {
            covers.delete(self.io, path, .page);
            changed = true;
        } else if (self.tab.session.password == null) {
            self.tab.session.drawPicture(.page, pos.page);
            changed = true;
        }
    }
    if (changed) refreshRecents();
}

pub fn of(win: *c.GtkWindow) ?*Window {
    return @ptrCast(@alignCast(c.g_object_get_data(cast(*c.GObject, win), WINDOW_KEY) orelse return null));
}

pub fn syncLayoutToggles(self: *Window) void {
    const dual = self.layout.dual;
    menus.setToggle(self.window, "continuous", self.layout.continuous, true);
    menus.setToggle(self.window, "dual-page", dual, true);
    menus.setToggle(self.window, "odd-left", self.layout.odd_left, dual);
    menus.setToggle(self.window, "rtl", self.layout.rtl, dual);
    self.sidebar.setPageLayout(dual, self.layout.odd_left, self.layout.rtl);
}

// ---- Document Change & Organize Mode ----

pub fn rerenderPages(self: *Window, pages: []const usize) void {
    if (self.renderer) |r| r.invalidateContent();
    for (pages) |p| self.cache.invalidatePage(p);
    Viewport.restartRenders(self);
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

fn invalidateAndRerenderAll(self: *Window) void {
    if (self.renderer) |r| r.invalidateContent();
    self.cache.invalidateAll();
    self.thumbs.invalidateAll();
    Viewport.restartRenders(self);
    self.sidebar.refreshAnnotations();
}

fn onDocChanged(context: *anyopaque, change: Document.Change) void {
    const self: *Window = cast(*Window, context);
    const doc = self.doc orelse return;
    switch (change) {
        .pages => |pages| self.invalidateAndRerenderPages(pages),
        .all_pages => self.invalidateAndRerenderAll(),
        .drawing => |pages| {
            self.rerenderPages(pages);
            if (self.presentation) |p| p.documentChanged(change);
            return;
        },
        .layout => self.pagesChanged(),
        .metadata => self.updateWindowTitle(),
        .outline => self.outlineChanged(),
        .labels => self.labelsChanged(),
        .attachments => {},
    }
    switch (change) {
        .pages, .all_pages, .layout => {
            self.syncContentActions();
            if (self.presentation) |p| p.documentChanged(change);
        },
        else => {},
    }
    self.tab.session.setDirty(doc.hasUnsavedChanges());
    self.annotator.syncBar();
}

fn pagesChanged(self: *Window) void {
    const doc = self.doc orelse return;
    const keep_page = self.currentPage();
    self.layout.setPages(doc.page_sizes) catch |err| {
        std.log.err("couldn't lay out the pages: {s}", .{@errorName(err)});
        self.showToast(tr("Couldn't show the changed pages"));
        return;
    };
    if (self.renderer) |r| r.invalidateContent();
    self.cache.remapPages(doc.render_map);
    self.thumbs.remapPages(doc.render_map);
    self.annotator.reset(true);
    self.context_annot = null;
    self.context.forgetAll(self.allocator);
    self.selection.clear(self.allocator);
    self.search.clear(true);
    self.history.clear();
    self.marks.clear();
    self.clearVimPending();
    self.link_hints.cancel(self);
    self.syncHistoryActions();
    self.chapter = null;

    self.showPageTotal(doc.pageCount());
    self.syncPresentButton();
    self.sidebar.pagesChanged();
    if (self.page_grid) |pg| pg.pagesChanged();
    self.last_reported_page = std.math.maxInt(usize);
    const page = @min(keep_page, doc.pageCount() -| 1);
    self.shown_row = page;
    Viewport.relayout(self, self.scrollPos().x, self.layout.pageTopScrollY(page));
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

pub fn organizing(self: *const Window) bool {
    return if (self.page_grid) |pg| pg.shown else false;
}

fn enterOrganize(self: *Window, page: usize) void {
    self.clearVimPending();
    self.link_hints.cancel(self);
    const pg = self.ensurePageGrid() orelse return;
    const zoom_from = self.page_zoom.pageInView();
    const zoom_texture = if (zoom_from != null) Viewport.pageInViewTexture(self) else null;
    self.annotator.finishPending();
    c.gtk_toggle_button_set_active(self.annot_bar.toggle, 0);
    c.gtk_widget_set_visible(cast(*c.GtkWidget, self.annot_bar.toggle), 0);
    c.gtk_widget_set_visible(self.present_btn, 0);
    if (self.search.active) self.search.leave(false);
    menus.setToggle(self.window, "organize-pages", true, true);
    const transition: c.GtkStackTransitionType = if (zoom_texture != null) c.GTK_STACK_TRANSITION_TYPE_NONE else c.GTK_STACK_TRANSITION_TYPE_CROSSFADE;
    c.gtk_stack_set_visible_child_full(self.stack, "organize", transition);
    c.gtk_widget_set_visible(self.organize_done, 1);
    pg.open(page);
    if (zoom_texture) |t| self.page_zoom.toGrid(t, zoom_from.?, page);
    self.annotator.updateUndoRedoState();
}

pub fn leaveOrganize(self: *Window, page: ?usize) void {
    const pg = self.page_grid orelse return;
    if (!pg.shown) return;
    const zoom_page = page orelse pg.focus;
    const zoom_from = pg.pageRectIn(zoom_page, self.page_zoom.widget);
    const zoom_texture = if (zoom_from != null) pg.pageTexture(zoom_page) else null;
    pg.close();
    const sb = self.sidebar;
    if (sb.visible and sb.thumbnails.layout.pageCount() > 0)
        self.thumbs.dropOtherScales(sb.thumbnails.layout.scaleKey(sb.thumbnails.surface_scale))
    else
        self.thumbs.clearAndFree();
    ui.trimHeap();
    c.gtk_widget_set_visible(self.organize_done, 0);
    menus.setToggle(self.window, "organize-pages", false, if (self.doc) |d| d.isPdf() else false);
    c.gtk_widget_set_visible(cast(*c.GtkWidget, self.annot_bar.toggle), @intFromBool(self.doc != null));
    self.syncPresentButton();
    if (self.doc == null) {
        if (zoom_texture) |t| c.g_object_unref(t);
        return;
    }
    const transition: c.GtkStackTransitionType = if (zoom_texture != null) c.GTK_STACK_TRANSITION_TYPE_NONE else c.GTK_STACK_TRANSITION_TYPE_CROSSFADE;
    c.gtk_stack_set_visible_child_full(self.stack, "viewer", transition);
    if (page) |p| Viewport.jumpToPage(self, p) else Viewport.scheduleVisibleRenders(self);
    if (zoom_texture) |t| self.page_zoom.fromGrid(t, zoom_from.?, zoom_page);
    _ = c.gtk_widget_grab_focus(self.canvas);
}

/// Show the start page with the library search entry pre-filled with `query`.
pub fn searchLibrary(self: *Window, query: [:0]const u8) void {
    if (self.doc != null) self.tabs.showHome();
    if (self.doc != null) return;
    self.start_page.searchFor(query);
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

fn copySelectionToClipboard(self: *Window) void {
    const doc = self.doc orelse return;
    const text = self.selection.text(self.allocator, doc) orelse return;
    defer self.allocator.free(text);
    ui.setClipboardText(self.canvas, text.ptr);
    self.showToast(tr("Text copied"));
}

fn runOnPicked(self: *Window, action: keymap.Action) void {
    var paths = self.start_page.selectedPaths(self.allocator, true);
    defer paths.deinit(self.allocator);
    if (paths.items.len > 1) switch (action) {
        .recognize_text => return self.tools.recognizeFiles(),
        .remove_recognized_text => return self.tools.removeRecognizedFiles(),
        else => {},
    };
    if (paths.items.len != 1) return;
    const path = self.allocator.dupeSentinel(u8, paths.items[0], 0) catch return;
    defer self.allocator.free(path);
    self.tabs.openFromStart(path, action);
}

// ---- Action Dispatch ----

pub fn executeAction(self: *Window, action: keymap.Action) void {
    const vh = self.layout.viewport_height;

    if (!action.available()) return;
    if (self.doc == null) switch (action) {
        .history_back => return self.start_page.browse(.back),
        .history_forward => return self.start_page.browse(.forward),
        .prev_change => return self.start_page.browse(.up),
        .show_list => return self.start_page.setLayout(.list),
        .show_grid => return self.start_page.setLayout(.covers),
        .zoom_in => return self.start_page.zoomCovers(.in),
        .zoom_out => return self.start_page.zoomCovers(.out),
        .zoom_reset => return self.start_page.zoomCovers(.reset),
        .tab_1 => return self.tabs.selectIndex(0),
        .tab_2 => return self.tabs.selectIndex(1),
        .tab_3 => return self.tabs.selectIndex(2),
        .tab_4 => return self.tabs.selectIndex(3),
        .tab_5 => return self.tabs.selectIndex(4),
        .tab_6 => return self.tabs.selectIndex(5),
        .tab_7 => return self.tabs.selectIndex(6),
        .tab_8 => return self.tabs.selectIndex(7),
        .tab_last => return self.tabs.selectLast(),
        else => {},
    };
    if (action.info().pdf and !self.hasPdf() and !(self.doc == null and (action.info().files or action.info().opens))) return;
    if (self.doc == null and action.info().opens) return self.runOnPicked(action);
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
        .none, .show_list, .show_grid => {},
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
        .scroll_down => Viewport.scrollVertically(self, SCROLL_STEP_PX),
        .scroll_up => Viewport.scrollVertically(self, -SCROLL_STEP_PX),
        .scroll_left => Canvas.scrollBy(self.canvas, -SCROLL_STEP_PX, 0.0),
        .scroll_right => Canvas.scrollBy(self.canvas, SCROLL_STEP_PX, 0.0),
        .scroll_left_edge => {
            const pos = self.scrollPos();
            Viewport.scrollToView(self, 0.0, pos.y, null);
        },
        .scroll_right_edge => {
            const pos = self.scrollPos();
            const max_x = @max(0.0, self.layout.total_width - self.layout.viewport_width);
            Viewport.scrollToView(self, max_x, pos.y, null);
        },
        .half_page_down => Viewport.scrollVertically(self, vh * 0.5),
        .half_page_up => Viewport.scrollVertically(self, -vh * 0.5),
        .page_down => Viewport.scrollVertically(self, vh * 0.92),
        .page_up => Viewport.scrollVertically(self, -vh * 0.92),
        .next_page => {
            if (self.search.hasMatches()) return self.search.stepDirected(1);
            self.stepPageRows(1);
        },
        .step_next_page => self.stepPageRows(1),
        .prev_page => self.stepPageRows(-1),
        .first_page => Viewport.jumpToPage(self, 0),
        .last_page => {
            if (self.layout.pageCount() > 0) Viewport.jumpToPage(self, self.layout.pageCount() - 1);
        },
        .next_chapter => self.jumpChapter(1),
        .prev_chapter => self.jumpChapter(-1),
        .follow_links => self.link_hints.enter(self),
        .zoom_in => Viewport.zoomAtCenter(self, .manual, self.layout.zoom * ZOOM_STEP_FACTOR),
        .zoom_out => Viewport.zoomAtCenter(self, .manual, self.layout.zoom / ZOOM_STEP_FACTOR),
        .zoom_reset => Viewport.zoomAtCenter(self, .manual, 1.0),
        .zoom_fit_width => Viewport.zoomAtCenter(self, .fit_width, self.layout.zoom),
        .zoom_fit_page => Viewport.zoomAtCenter(self, .fit_page, self.layout.zoom),
        .open_file => self.tabs.showOpenDialog(),
        .save_file => self.tab.session.save(),
        .save_file_as => self.tab.session.saveAs(),
        .export_form_data => ContextActions.exportFormData(self),
        .import_form_data => ContextActions.importFormData(self),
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
            const active = c.gtk_toggle_button_get_active(self.annot_bar.toggle) != 0;
            c.gtk_toggle_button_set_active(self.annot_bar.toggle, @intFromBool(!active));
        },
        .undo => self.annotator.undo(),
        .redo => self.annotator.redo(),
        .open_search => if (self.doc != null) self.search.enter() else self.start_page.openSearch(.name),
        .open_search_backward => if (self.doc != null) self.search.enterBackward() else self.start_page.openSearch(.name),
        .search_text => if (self.doc != null) self.search.enter() else self.start_page.openSearch(.text),
        .search_next => self.search.stepDirected(1),
        .search_prev => self.search.stepDirected(-1),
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
        .start_presentation => self.togglePresentation(),
        .toggle_chrome => {
            const next = !self.chrome_visible;
            self.setChromeVisible(next);
            if (!next) self.showToast(tr("Press Ctrl+H to show the header bar"));
        },
        .toggle_sidebar => {
            const shown = c.adw_overlay_split_view_get_show_sidebar(self.split_view) != 0;
            c.adw_overlay_split_view_set_show_sidebar(self.split_view, @intFromBool(!shown));
            if (c.adw_overlay_split_view_get_collapsed(self.split_view) == 0) {
                settings.setShowSidebar(!shown);
            }
        },
        .focus_sidebar => {
            if (self.doc == null) return;
            c.adw_overlay_split_view_set_show_sidebar(self.split_view, 1);
            self.sidebar.focusCurrentTab();
        },
        .toggle_dark_mode => {
            self.dark_mode = !self.dark_mode;
            menus.setToggle(self.window, "dark-mode", self.dark_mode, true);
            self.comparing.setDark(self.dark_mode);
            Viewport.restartRenders(self);
        },
        .toggle_link_highlights => {
            self.show_links = !self.show_links;
            menus.setToggle(self.window, "highlight-links", self.show_links, true);
            Canvas.queueDraw(self.canvas);
        },
        .toggle_dual_page => Viewport.changePageLayout(self, "dual", tr("Dual-page view"), tr("Single-page view")),
        .toggle_continuous => Viewport.changePageLayout(self, "continuous", tr("Continuous scrolling"), tr("One page at a time")),
        .toggle_odd_left => Viewport.changePageLayout(self, "odd_left", tr("Odd pages on the left"), tr("Odd pages on the right")),
        .toggle_rtl => Viewport.changePageLayout(self, "rtl", tr("Right to left"), tr("Left to right")),
        .rotate_cw => Viewport.rotateView(self, 90),
        .rotate_ccw => Viewport.rotateView(self, -90),
        .history_back, .history_forward => {
            const here = self.scrollPos();
            const dest = if (action == .history_back) self.history.goBack(here) else self.history.goForward(here);
            if (dest) |d| {
                Viewport.scrollToView(self, d.x, d.y, null);
                self.syncHistoryActions();
            } else if (action == .history_back and self.tab.from_start) {
                self.tabs.closeShownToStart();
            } else {
                self.syncHistoryActions();
            }
        },
        .close_document => self.tabs.closeShown(),
        .new_window => self.tabs.openWindow(),
        .new_tab => self.tabs.newTab(),
        .tab_overview => self.tabs.showOverview(),
        .next_tab => self.tabs.step(.next),
        .prev_tab => self.tabs.step(.prev),
        .move_tab_left => self.tabs.move(.prev),
        .move_tab_right => self.tabs.move(.next),
        .tab_1 => self.tabs.selectIndex(0),
        .tab_2 => self.tabs.selectIndex(1),
        .tab_3 => self.tabs.selectIndex(2),
        .tab_4 => self.tabs.selectIndex(3),
        .tab_5 => self.tabs.selectIndex(4),
        .tab_6 => self.tabs.selectIndex(5),
        .tab_7 => self.tabs.selectIndex(6),
        .tab_8 => self.tabs.selectIndex(7),
        .tab_last => self.tabs.selectLast(),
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
        .add_bookmark => self.context.addBookmarkAtView(self),
        .add_bookmark_here => if (self.bookmark_point) |p| self.context.addBookmark(self, p.page, p.y_pt),
        .rename_bookmark, .move_bookmark_up, .move_bookmark_down, .indent_bookmark, .outdent_bookmark, .delete_bookmark => self.context.runBookmarkAction(self, action),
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
        .copy_image => self.context.copyImage(self),
        .save_image => self.context.saveImage(self),
        .copy_table => self.context.copyTable(self),
        .save_table => self.context.saveTable(self),
        .copy_area => self.context.copyArea(self),
        .recognize_area => self.recognizeArea(),
        .remove_recognized_area => self.removeRecognizedArea(),
        .save_area => self.context.saveArea(self),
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
            c.adw_overlay_split_view_set_show_sidebar(self.split_view, 1);
            const button: *c.GtkWidget = if (self.doc == null) cast(*c.GtkWidget, self.start_menu_btn) else cast(*c.GtkWidget, self.main_menu_btn);
            _ = c.gtk_widget_add_tick_callback(button, &popupMenuWhenShown, null, null);
        },
    }
}

// ---- Printing & Page Operations ----

fn printDocument(self: *Window) void {
    const doc = self.doc orelse return;
    const n = doc.pageCount();
    if (n == 0) return;
    const parent = cast(*c.GtkWindow, self.window);
    if (print.prints_pdf and doc.isPdf()) return print.printPdf(parent, n, self.currentPage(), Window, self, writePagesForPrint, printFailed);
    print.printDocument(parent, n, Window, self, renderPageForPrint);
}

fn writePagesForPrint(self: *Window, pages: []const usize, path: [:0]const u8) bool {
    const doc = self.doc orelse return false;
    if (!doc.isPdf()) return false;
    doc.extractPages(pages, path) catch {
        self.showDocError(tr("Couldn't print the document"));
        return false;
    };
    return true;
}

fn printFailed(self: *Window, reason: [*:0]const u8) void {
    self.showToast(tr("Couldn't print the document"));
    std.log.warn("Printing: {s}", .{reason});
}

fn renderPageForPrint(self: *Window, page_index: usize, dpi: f32) ?RenderedPixmap {
    const doc = self.doc orelse return null;
    return doc.renderPageForPrint(page_index, dpi / 72.0, self.layout.rotation_deg);
}

fn showCrop(self: *Window, page: usize) void {
    const doc = self.doc orelse return;
    if (page >= doc.pageCount()) return;
    self.annotator.finishPending();
    self.crop_page = page;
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

fn recognizeArea(self: *Window) void {
    const area = self.context.area orelse return;
    if (self.doc == null) return;
    self.annotator.finishPending();
    const code = recognize.defaultLanguageCode();
    if (!recognize.isInstalled(code)) return self.showRecognize(area.page);
    const pages = self.allocator.dupe(usize, &.{area.page}) catch return;
    self.recognizing.start(self, pages, .{ .language = code, .skip_text = false }, area.box);
}

fn removeRecognizedArea(self: *Window) void {
    const doc = self.doc orelse return;
    const area = self.context.area orelse return;
    self.annotator.finishPending();
    const removed = doc.removeTextLayerIn(area.page, area.box) catch return self.showDocError(tr("Couldn't remove the text"));
    if (!removed) return self.showToast(tr("No recognized text in the area"));
    self.showUndoToast(tr("Removed recognized text from the area"));
}

fn removeRecognized(self: *Window, page: ?usize) void {
    const doc = self.doc orelse return;
    self.annotator.finishPending();
    const pages = if (page) |p|
        self.allocator.dupe(usize, &.{p}) catch return
    else
        PagePicker.allPages(self.allocator, doc.pageCount()) catch return;
    defer self.allocator.free(pages);
    for (pages) |p| if (p >= doc.pageCount()) return;
    const n = doc.removeTextLayers(pages) catch return self.showDocError(tr("Couldn't remove the text"));
    if (n == 0) return self.showToast(if (page != null) tr("No recognized text on this page") else tr("No recognized text"));
    var buf: [128]u8 = undefined;
    self.showUndoToast(i18n.print(&buf, i18n.trn("Removed recognized text from %d page", "Removed recognized text from %d pages", n), .{@as(c_int, @intCast(n))}).ptr);
}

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

pub fn rotatePages(self: *Window, pages: []const usize, degrees: i32) void {
    const doc = self.doc orelse return;
    if (pages.len == 0) return;
    doc.rotatePages(pages, degrees) catch self.showDocError(tr("Couldn't rotate the pages"));
}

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

pub fn chooseFileToInsert(self: *Window, at: usize) void {
    self.insert_at = at;
    dialogs.showOpenMultipleDialog(
        cast(*c.GtkWindow, self.window),
        dialogs.fileDialog(tr("Insert Pages From"), .pdf),
        Window,
        self,
        onInsertChosen,
    );
}

fn onInsertChosen(self: *Window, paths: []const [:0]const u8) void {
    const ptrs = self.allocator.alloc([*:0]const u8, paths.len) catch return;
    defer self.allocator.free(ptrs);
    for (paths, 0..) |p, i| ptrs[i] = p.ptr;
    self.insertFiles(self.insert_at, ptrs);
}

/// Insert the local PDF files at `paths` before page `at` as a single undo step.
pub fn insertFiles(self: *Window, at: usize, paths: []const [*:0]const u8) void {
    const doc = self.doc orelse return;
    const inserted = doc.insertFiles(at, paths) catch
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
    const editing = c.gtk_toggle_button_get_active(self.annot_bar.toggle) != 0;
    if (!self.organizing() and !editing) {
        var buf: [64]u8 = undefined;
        self.showUndoToast(i18n.print(&buf, tr("Page %d deleted"), .{@as(c_int, @intCast(self.context_page + 1))}).ptr);
    }
}

// ---- GTK Signal Callbacks & Context Menu ----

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
    if (!shown and !self.organizing() and self.thumbs.used_bytes > 0) {
        self.thumbs.clearAndFree();
        ui.trimHeap();
    }
}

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
    Canvas.queueDraw(self.canvas);
}

fn hasFocusInside(widget: *c.GtkWidget) bool {
    const root = c.gtk_widget_get_root(widget) orelse return false;
    const focused = c.gtk_root_get_focus(root) orelse return false;
    return c.gtk_widget_is_ancestor(focused, widget) != 0;
}

fn onOverlayMotion(ctrl: *c.GtkEventControllerMotion, x: f64, y: f64, userdata: ?*anyopaque) callconv(.c) void {
    const self: *Window = cast(*Window, userdata orelse return);
    const overlay = c.gtk_event_controller_get_widget(cast(*c.GtkEventController, ctrl));
    var bounds: c.graphene_rect_t = undefined;
    if (c.gtk_widget_compute_bounds(self.floating.widget, overlay, &bounds) == 0) return;
    const near = x >= bounds.origin.x - FLOATING_REACH and
        x <= bounds.origin.x + bounds.size.width + FLOATING_REACH and
        y >= bounds.origin.y - FLOATING_REACH and
        y <= bounds.origin.y + bounds.size.height + FLOATING_REACH;
    self.floating.pointerMoved(near, FLOATING_HIDE_MS);
}

fn onOverlayLeave(_: *c.GtkEventControllerMotion, userdata: ?*anyopaque) callconv(.c) void {
    const self: *Window = cast(*Window, userdata orelse return);
    self.floating.hideLater(FLOATING_HIDE_MS);
}

fn onAnnotBarEvent(userdata: ?*anyopaque, event: Annotator.Bar.Event) void {
    const self: *Window = cast(*Window, userdata orelse return);
    switch (event) {
        .tool => |tool| {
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
    const txt = std.mem.trim(u8, ui.textOf(cast(*c.GtkEditable, entry)), " \t");
    if (self.pageFromEntry(txt)) |page| {
        if (self.organizing()) self.page_grid.?.showPage(page) else Viewport.jumpToPage(self, page);
    }
    _ = c.gtk_widget_grab_focus(if (self.organizing()) self.page_grid.?.canvas else self.canvas);
}

fn pageFromEntry(self: *const Window, txt: []const u8) ?usize {
    const doc = self.doc orelse return null;
    if (doc.hasPageLabels()) if (doc.findPageLabel(txt)) |page| return page;
    const page_1 = std.fmt.parseInt(usize, txt, 10) catch return null;
    if (page_1 < 1 or page_1 > doc.pageCount()) return null;
    return page_1 - 1;
}

fn isTextInput(widget: *c.GtkWidget) bool {
    return ui.isA(widget, c.gtk_editable_get_type()) or ui.isA(widget, c.gtk_text_view_get_type());
}

fn onCloseSaveSize(win: *c.GtkWindow, _: ?*anyopaque) callconv(.c) c.gboolean {
    var width: c_int = 0;
    var height: c_int = 0;
    c.gtk_window_get_default_size(win, &width, &height);
    settings.setWindowState(width, height, c.gtk_window_is_maximized(win) != 0);
    return 0;
}

fn onKeyPressed(
    keys: *c.GtkEventControllerKey,
    keyval: c.guint,
    _: c.guint,
    state: c.GdkModifierType,
    userdata: ?*anyopaque,
) callconv(.c) c.gboolean {
    const self: *Window = cast(*Window, userdata orelse return 0);
    const focused = c.gtk_window_get_focus(cast(*c.GtkWindow, self.window));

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
    if (self.search.active and c.gtk_widget_is_ancestor(f, cast(*c.GtkWidget, self.search.entry)) != 0) {
        if (keyval == c.GDK_KEY_Escape) {
            self.search.leave(true);
            return 1;
        }
        if (keyval == c.GDK_KEY_Return and (state & c.GDK_SHIFT_MASK) != 0) {
            self.search.perform();
            self.search.step(-1);
            _ = c.gtk_widget_grab_focus(self.canvas);
            return 1;
        }
    }
    return 0;
}

pub fn syncVimBadge(self: *Window) void {
    const w = cast(*c.GtkWidget, self.vim_badge);
    var buf: [32]u8 = undefined;
    if (self.link_hints.active) {
        c.gtk_label_set_text(self.vim_badge, self.link_hints.formatBadge(&buf).ptr);
        c.gtk_widget_set_visible(w, 1);
    } else if (self.vim.isActive()) {
        c.gtk_label_set_text(self.vim_badge, self.vim.format(&buf).ptr);
        c.gtk_widget_set_visible(w, 1);
    } else {
        c.gtk_widget_set_visible(w, 0);
    }
}

pub fn clearVimPending(self: *Window) void {
    ui.removeSource(&self.vim_timer);
    if (!self.vim.isActive()) return;
    self.vim.clear();
    self.syncVimBadge();
}

fn bumpVimTimer(self: *Window) void {
    ui.removeSource(&self.vim_timer);
    self.vim_timer = c.g_timeout_add(VIM_TIMEOUT_MS, &onVimTimer, self);
}

fn onVimTimer(userdata: ?*anyopaque) callconv(.c) c.gboolean {
    const self: *Window = cast(*Window, userdata orelse return c.G_SOURCE_REMOVE);
    self.vim_timer = 0;
    self.vim.clear();
    self.syncVimBadge();
    return c.G_SOURCE_REMOVE;
}

fn stepPageRows(self: *Window, delta: isize) void {
    const n = self.layout.pageCount();
    if (n == 0 or delta == 0) return;
    var row = self.layout.rowStart(self.currentPage());
    const steps: usize = @intCast(@abs(delta));
    if (delta > 0) {
        for (0..steps) |_| {
            const next = self.layout.rowEnd(row);
            if (next >= n) break;
            row = next;
        }
    } else {
        for (0..steps) |_| {
            if (row == 0) break;
            row = self.layout.rowStart(row - 1);
        }
    }
    Viewport.jumpToPage(self, row);
}

fn jumpChapter(self: *Window, delta: isize) void {
    const doc = self.doc orelse return;
    const marks = self.chapterMarks();
    if (marks.len == 0 or delta == 0) return;
    const cur_y = self.scrollPos().y;
    const target_mark: ?ChapterMark = if (delta > 0) blk: {
        const next_idx = std.sort.partitionPoint(ChapterMark, marks, cur_y + 4.0, struct {
            fn before(line: f64, m: ChapterMark) bool {
                return m.y <= line;
            }
        }.before);
        if (next_idx >= marks.len) break :blk null;
        const offset: usize = @intCast(delta - 1);
        break :blk marks[@min(marks.len - 1, next_idx + offset)];
    } else blk: {
        const prev_end = std.sort.partitionPoint(ChapterMark, marks, cur_y - 4.0, struct {
            fn before(line: f64, m: ChapterMark) bool {
                return m.y < line;
            }
        }.before);
        if (prev_end == 0) break :blk null;
        const steps: usize = @intCast(-delta);
        break :blk marks[prev_end -| steps];
    };
    const m = target_mark orelse return;
    const outline = doc.getOutline();
    if (m.outline_index >= outline.len) return;
    const page = outline[m.outline_index].page;
    const here = self.scrollPos();
    self.history.push(here);
    self.marks.recordJump(here);
    self.syncHistoryActions();
    Viewport.scrollToView(self, here.x, @max(0.0, m.y), page);
}

fn jumpPercent(self: *Window, pct_raw: usize) void {
    if (self.layout.pageCount() == 0) return;
    const pct: f64 = @floatFromInt(@min(pct_raw, 100));
    const max_y = @max(0.0, self.layout.total_height - self.layout.viewport_height);
    const y = max_y * (pct / 100.0);
    const here = self.scrollPos();
    self.history.push(here);
    self.marks.recordJump(here);
    self.syncHistoryActions();
    Viewport.scrollToView(self, here.x, y, null);
}

fn jumpTo1BasedPage(self: *Window, page_1: usize) void {
    const n = self.layout.pageCount();
    if (n == 0) return;
    const idx = if (page_1 <= 1) 0 else @min(page_1 - 1, n - 1);
    Viewport.jumpToPage(self, idx);
}

fn focusSidebarTab(self: *Window, tab: Sidebar.Tab) void {
    c.adw_overlay_split_view_set_show_sidebar(self.split_view, 1);
    self.sidebar.focusTab(tab);
}

fn asciiLetter(keyval: c.guint) ?u8 {
    if (keyval >= c.GDK_KEY_a and keyval <= c.GDK_KEY_z) return @intCast('a' + (keyval - c.GDK_KEY_a));
    if (keyval >= c.GDK_KEY_A and keyval <= c.GDK_KEY_Z) return @intCast('A' + (keyval - c.GDK_KEY_A));
    return null;
}

fn handleVimKey(self: *Window, keyval: c.guint, state: c.GdkModifierType) bool {
    if (self.doc == null) return false;
    if ((state & (c.GDK_CONTROL_MASK | c.GDK_ALT_MASK | c.GDK_SUPER_MASK)) != 0) {
        if (self.vim.isActive()) self.clearVimPending();
        return false;
    }
    if (keyval == c.GDK_KEY_Escape and self.vim.isActive()) {
        self.clearVimPending();
        return true;
    }

    switch (self.vim.mode) {
        .mark_set => {
            self.clearVimPending();
            if (asciiLetter(keyval)) |ch| {
                if (ch >= 'a' and ch <= 'z' and self.marks.set(ch, self.scrollPos())) {
                    var buf: [64]u8 = undefined;
                    var ch_buf = [2]u8{ ch, 0 };
                    // Translators: %s is a single mark letter a-z
                    self.showToast(i18n.print(&buf, tr("Mark %s set"), .{@as([*:0]const u8, @ptrCast(&ch_buf))}).ptr);
                }
            }
            return true;
        },
        .mark_jump => {
            self.clearVimPending();
            const here = self.scrollPos();
            if (keyval == c.GDK_KEY_apostrophe or keyval == c.GDK_KEY_grave) {
                if (self.marks.swapLastJump(here)) |dest| {
                    self.history.push(here);
                    self.syncHistoryActions();
                    Viewport.scrollToView(self, dest.x, dest.y, null);
                }
                return true;
            }
            if (asciiLetter(keyval)) |ch| {
                if (ch >= 'a' and ch <= 'z') {
                    if (self.marks.get(ch)) |dest| {
                        self.history.push(here);
                        self.marks.recordJump(here);
                        self.syncHistoryActions();
                        Viewport.scrollToView(self, dest.x, dest.y, null);
                    } else {
                        self.showToast(tr("Mark not set"));
                    }
                }
            }
            return true;
        },
        .g => {
            const count = self.vim.takeCount();
            self.clearVimPending();
            switch (keyval) {
                c.GDK_KEY_g => if (count) |n| self.jumpTo1BasedPage(n) else Viewport.jumpToPage(self, 0),
                c.GDK_KEY_G => if (count) |n| self.jumpTo1BasedPage(n) else {
                    if (self.layout.pageCount() > 0) Viewport.jumpToPage(self, self.layout.pageCount() - 1);
                },
                c.GDK_KEY_t => if (count) |n| self.tabs.selectIndex(n -| 1) else self.tabs.step(.next),
                c.GDK_KEY_T => {
                    const steps = count orelse 1;
                    for (0..steps) |_| self.tabs.step(.prev);
                },
                c.GDK_KEY_0 => self.tabs.selectIndex(0),
                c.GDK_KEY_dollar => self.tabs.selectLast(),
                c.GDK_KEY_o => self.focusSidebarTab(.outline),
                c.GDK_KEY_p => self.focusSidebarTab(.pages),
                c.GDK_KEY_a => self.focusSidebarTab(.annots),
                c.GDK_KEY_s => {
                    c.adw_overlay_split_view_set_show_sidebar(self.split_view, 1);
                    self.sidebar.focusCurrentTab();
                },
                else => {},
            }
            return true;
        },
        .none => {
            const digit: ?u8 = if (keyval >= c.GDK_KEY_0 and keyval <= c.GDK_KEY_9)
                @intCast('0' + (keyval - c.GDK_KEY_0))
            else if (keyval >= c.GDK_KEY_KP_0 and keyval <= c.GDK_KEY_KP_9)
                @intCast('0' + (keyval - c.GDK_KEY_KP_0))
            else
                null;
            if (digit) |d| {
                if (self.vim.pushDigit(d)) {
                    self.bumpVimTimer();
                    self.syncVimBadge();
                    return true;
                }
                return false;
            }
            if (keyval == c.GDK_KEY_BackSpace and self.vim.count_len > 0) {
                _ = self.vim.popDigit();
                if (self.vim.isActive()) self.bumpVimTimer() else ui.removeSource(&self.vim_timer);
                self.syncVimBadge();
                return true;
            }
            switch (keyval) {
                c.GDK_KEY_g => {
                    self.vim.mode = .g;
                    self.bumpVimTimer();
                    self.syncVimBadge();
                    return true;
                },
                c.GDK_KEY_m => {
                    self.vim.clear();
                    self.vim.mode = .mark_set;
                    self.bumpVimTimer();
                    self.syncVimBadge();
                    return true;
                },
                c.GDK_KEY_apostrophe, c.GDK_KEY_grave => {
                    self.vim.clear();
                    self.vim.mode = .mark_jump;
                    self.bumpVimTimer();
                    self.syncVimBadge();
                    return true;
                },
                c.GDK_KEY_percent => {
                    if (self.vim.takeCount()) |pct| {
                        self.clearVimPending();
                        self.jumpPercent(pct);
                        return true;
                    }
                    return false;
                },
                else => {},
            }
            if (self.vim.count_len == 0) return false;
            const n = self.vim.parseCount().?;
            self.clearVimPending();
            const nf: f64 = @floatFromInt(n);
            const vh = self.layout.viewport_height;
            switch (keyval) {
                c.GDK_KEY_j, c.GDK_KEY_Down => Viewport.scrollVertically(self, SCROLL_STEP_PX * nf),
                c.GDK_KEY_k, c.GDK_KEY_Up => Viewport.scrollVertically(self, -SCROLL_STEP_PX * nf),
                c.GDK_KEY_h, c.GDK_KEY_Left => Canvas.scrollBy(self.canvas, -SCROLL_STEP_PX * nf, 0.0),
                c.GDK_KEY_l, c.GDK_KEY_Right => Canvas.scrollBy(self.canvas, SCROLL_STEP_PX * nf, 0.0),
                c.GDK_KEY_d => Viewport.scrollVertically(self, vh * 0.5 * nf),
                c.GDK_KEY_u => Viewport.scrollVertically(self, -vh * 0.5 * nf),
                c.GDK_KEY_Page_Down => Viewport.scrollVertically(self, vh * 0.92 * nf),
                c.GDK_KEY_Page_Up, c.GDK_KEY_b => Viewport.scrollVertically(self, -vh * 0.92 * nf),
                c.GDK_KEY_space => {
                    const sign: f64 = if ((state & c.GDK_SHIFT_MASK) != 0) -1.0 else 1.0;
                    Viewport.scrollVertically(self, sign * vh * 0.92 * nf);
                },
                c.GDK_KEY_J => self.stepPageRows(@intCast(n)),
                c.GDK_KEY_K, c.GDK_KEY_p => self.stepPageRows(-@as(isize, @intCast(n))),
                c.GDK_KEY_n => if (self.search.hasMatches()) self.search.stepDirected(@intCast(n)) else self.stepPageRows(@intCast(n)),
                c.GDK_KEY_N => self.search.stepDirected(-@as(isize, @intCast(n))),
                c.GDK_KEY_G => self.jumpTo1BasedPage(n),
                c.GDK_KEY_braceright => self.jumpChapter(@intCast(n)),
                c.GDK_KEY_braceleft => self.jumpChapter(-@as(isize, @intCast(n))),
                c.GDK_KEY_bracketleft => for (0..n) |_| self.executeAction(.history_back),
                c.GDK_KEY_bracketright => for (0..n) |_| self.executeAction(.history_forward),
                c.GDK_KEY_plus, c.GDK_KEY_equal, c.GDK_KEY_KP_Add => Viewport.zoomAtCenter(self, .manual, self.layout.zoom * std.math.pow(f64, ZOOM_STEP_FACTOR, nf)),
                c.GDK_KEY_minus, c.GDK_KEY_KP_Subtract => Viewport.zoomAtCenter(self, .manual, self.layout.zoom / std.math.pow(f64, ZOOM_STEP_FACTOR, nf)),
                else => return false,
            }
            return true;
        },
    }
}

fn onCanvasKey(_: *c.GtkEventControllerKey, keyval: c.guint, _: c.guint, state: c.GdkModifierType, userdata: ?*anyopaque) callconv(.c) c.gboolean {
    const self: *Window = cast(*Window, userdata orelse return 0);
    if (c.gtk_widget_has_focus(self.canvas) == 0 or self.organizing()) return 0;
    if (self.link_hints.onKey(self, keyval, state)) return 1;
    if (self.annotator.onKey(keyval, state)) return 1;
    if (self.handleVimKey(keyval, state)) return 1;
    if (keyval != c.GDK_KEY_Escape) return 0;
    if (!self.selection.isEmpty() or self.selection.box() != null) {
        self.selection.clear(self.allocator);
        Canvas.queueDraw(self.canvas);
        return 1;
    }
    if (self.search.active) {
        self.search.leave(false);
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
            Viewport.jumpToLocation(self, e.page, e.y_pt, true);
            _ = c.gtk_widget_grab_focus(self.canvas);
        },
        .select_annot => |e| {
            Viewport.jumpToLocation(self, e.page, e.y_pt, true);
            if (self.annotator.tool != .select) self.annotator.setTool(.select);
            self.annotator.finishPending();
            self.annotator.select(.{ .page_index = e.page, .obj_num = e.obj_num });
            _ = c.gtk_widget_grab_focus(self.canvas);
        },
        .annot_menu => |e| {
            self.context_annot = .{ .page_index = e.page, .obj_num = e.obj_num };
            self.pointer_x = self.layout.viewport_width * 0.5;
            self.pointer_y = 140.0;
            Viewport.jumpToLocation(self, e.page, e.y_pt, false);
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
        .bookmark_menu => |e| self.context.showBookmarkMenu(self, e.index, e.widget, e.x, e.y),
        .signature_menu => |e| {
            self.context_signature = e.obj_num;
            menus.showSignatureContextMenu(e.widget, self.sidebar.root, e.x, e.y);
        },
        .bookmark_key => |e| switch (e.key) {
            .rename => self.context.renameBookmark(self, e.index),
            .delete => self.context.editBookmark(self, e.index, .remove),
        },
        .search_result => |index| self.search.select(index),
        .leave => {
            if (c.adw_overlay_split_view_get_collapsed(self.split_view) != 0)
                c.adw_overlay_split_view_set_show_sidebar(self.split_view, 0);
            _ = c.gtk_widget_grab_focus(self.canvas);
        },
        .tab_shown => {},
        .signatures_checked => |summary| self.toastSignatures(summary),
    }
}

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

pub fn contextMenuPoint(self: *Window) ?[2]f64 {
    if (self.doc == null) return null;
    if (self.pointer_inside) return .{ self.pointer_x, self.pointer_y };
    return .{ self.layout.viewport_width * 0.5, self.layout.viewport_height * 0.5 };
}

pub fn showContextMenu(self: *Window, x: f64, y: f64) void {
    if (self.context_link_uri) |old| {
        self.allocator.free(old);
        self.context_link_uri = null;
    }
    const page_hit = self.hitTestViewport(x, y);
    if (page_hit) |hit| if (Viewport.linkAt(self, hit)) |lnk| switch (lnk.target) {
        .external => |uri| self.context_link_uri = self.allocator.dupeSentinel(u8, uri, 0) catch null,
        .internal => {},
    };

    self.context_annot = null;
    self.context_signature = null;
    var annot_kind: ?Document.AnnotType.Kind = null;
    if (page_hit) |hit| if (self.annotator.annotAt(hit, false) orelse self.annotator.annotAt(hit, true)) |ah| {
        self.context_annot = ah.ref();
        annot_kind = ah.annot.annot_type.kind();
        if (ah.annot.widget_type == .signed) self.context_signature = ah.annot.obj_num;
    };
    const pdf = self.hasPdf();
    self.context_point = null;
    self.bookmark_point = null;
    if (pdf) if (page_hit) |hit| {
        if (annot_kind == null) {
            self.context_point = .{ .page = hit.page_index, .at = .{ .x = hit.x_pt, .y = hit.y_pt } };
        }
        self.bookmark_point = .{ .page = hit.page_index, .y_pt = @floatCast(@max(0, hit.y_pt)) };
    };

    self.context.clearTransient(self.allocator);
    if (page_hit) |hit| if (self.doc) |doc| {
        self.context.image_hit = if (doc.imageAt(hit.page_index, hit.x_pt, hit.y_pt)) hit else null;
        if (annot_kind == null) {
            const sel = self.selection;
            const box: ?SelectionRect = if (sel.page == hit.page_index) sel.box() else null;
            if (box) |b| if (b.contains(hit.x_pt, hit.y_pt, 0)) {
                self.context.area = .{ .page = hit.page_index, .box = b };
            };
            self.context.findTable(self.allocator, doc, hit.page_index, .{ .x = hit.x_pt, .y = hit.y_pt }, box);
        }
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
        .has_image = self.context.image_hit != null,
        .has_table = self.context.table_hit != null,
        .has_area = self.context.area != null,
        .area_text = if (pdf) if (self.context.area) |area| .{
            .has_text = self.doc.?.hasTextLayerIn(area.page, area.box) catch true,
        } else null else null,
        .can_paste = pdf and self.annotator.canPaste(),
        .can_go_back = self.history.canGoBack() or self.tab.from_start,
        .can_go_forward = self.history.canGoForward(),
    });
}

fn onWindowDestroy(_: *c.GtkWidget, userdata: ?*anyopaque) callconv(.c) void {
    const self: *Window = cast(*Window, userdata orelse return);
    c.g_object_set_data(cast(*c.GObject, self.window), WINDOW_KEY, null);
    self.stopPresentation();
    self.comparing.stop();
    self.page_zoom.deinit();
    self.viewport.deinit();
    self.floating.deinit();
    ui.removeSource(&self.vim_timer);
    self.link_hints.deinit(self.allocator);
    self.progress.deinit();
    self.tools.deinit();
    self.closeDocument(false);
    self.tabs.deinit();
    self.annot_bar.destroy();
    self.annotator.deinit(self.allocator);
    self.sidebar.deinit();
    self.search.deinit();
    self.preview.deinit();
    self.start_page.deinit();
    if (self.page_grid) |pg| pg.deinit();
    self.history.deinit();
    self.chapter_marks.deinit(self.allocator);
    self.completed_scratch.deinit(self.allocator);
    self.cache.deinit();
    self.thumbs.deinit();
    self.layout.deinit();
    self.allocator.destroy(self);
}
