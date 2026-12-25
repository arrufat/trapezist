//! Speaker Notes View (Presenter Console) window: interactive current slide preview,
//! next slide preview, PDF sticky-note speaker notes, wall clock + talk timer, and slide strip.
const Console = @This();

const std = @import("std");
const c = @import("c");
const ui = @import("../ui.zig");
const draw = @import("../draw.zig");
const Canvas = @import("../Canvas.zig");
const settings = @import("../settings.zig");
const i18n = @import("../i18n.zig");
const tr = i18n.tr;
const cast = ui.cast;
const connect = ui.connect;

const Presentation = @import("../Presentation.zig");
const Popovers = @import("Popovers.zig");
const Overview = @import("Overview.zig");
const Notes = @import("Notes.zig");
const Timer = @import("Timer.zig");
const SlideBox = @import("Transitions.zig").SlideBox;

const THUMB_W: c_int = 112;
const THUMB_H: c_int = 68;

const StripThumb = struct {
    pres: *Presentation,
    slide: usize,
};

window: *c.AdwWindow,
overview_canvas: *c.GtkWidget,
current_canvas: *c.GtkWidget,
next_canvas: *c.GtkWidget,
next_title: *c.GtkLabel,
blank_badge: *c.GtkLabel,
slide_btn_label: *c.GtkLabel,
clock_label: *c.GtkLabel,
timer_label: *c.GtkLabel,
timer_toggle_btn: *c.GtkWidget,
laser_btn: *c.GtkToggleButton,
clear_btn: *c.GtkWidget,
blank_btn: *c.GtkWidget,
swap_btn: *c.GtkWidget,
notes_box: *c.GtkBox,
notes_scroll: *c.GtkScrolledWindow,
notes_size_label: *c.GtkLabel,
strip_revealer: *c.GtkRevealer,
strip_box: *c.GtkBox,
strip_thumbs: []StripThumb = &.{},
strip_built: bool = false,
surface_scale: f64 = 1.0,
syncing_ui: bool = false,

pub fn create(p: *Presentation, app: *c.GtkApplication) !*Console {
    const self = try p.allocator.create(Console);
    errdefer p.allocator.destroy(self);

    const win = cast(*c.AdwWindow, c.adw_window_new());
    c.gtk_window_set_application(cast(*c.GtkWindow, win), app);
    c.gtk_window_set_default_size(cast(*c.GtkWindow, win), 1160, 720);
    c.gtk_window_set_title(cast(*c.GtkWindow, win), tr("Speaker Notes"));

    const toolbar_view = cast(*c.AdwToolbarView, c.adw_toolbar_view_new());
    c.adw_toolbar_view_set_top_bar_style(toolbar_view, c.ADW_TOOLBAR_RAISED);
    const header = cast(*c.AdwHeaderBar, c.adw_header_bar_new());

    // Start: Prev / Slide N / M (clickable jump popover) / Next
    const nav_box = cast(*c.GtkBox, c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 0));
    c.gtk_widget_add_css_class(cast(*c.GtkWidget, nav_box), "linked");
    const prev_btn = ui.iconButton("go-previous-symbolic", tr("Previous Slide"), &.{});
    const slide_btn = c.gtk_menu_button_new();
    const slide_btn_label = cast(*c.GtkLabel, c.gtk_label_new("1 / 1"));
    c.gtk_widget_add_css_class(cast(*c.GtkWidget, slide_btn_label), "numeric");
    c.gtk_menu_button_set_child(cast(*c.GtkMenuButton, slide_btn), cast(*c.GtkWidget, slide_btn_label));
    c.gtk_widget_set_tooltip_text(slide_btn, tr("Jump to Slide"));
    const jump_pop = c.gtk_popover_new();
    c.gtk_menu_button_set_popover(cast(*c.GtkMenuButton, slide_btn), jump_pop);
    connect(jump_pop, "show", &onJumpPopoverShow, p);
    const next_btn = ui.iconButton("go-next-symbolic", tr("Next Slide"), &.{});
    c.gtk_box_append(nav_box, prev_btn);
    c.gtk_box_append(nav_box, slide_btn);
    c.gtk_box_append(nav_box, next_btn);
    c.adw_header_bar_pack_start(header, cast(*c.GtkWidget, nav_box));

    const overview_btn = ui.iconButton("view-grid-symbolic", tr("Slide Overview (Tab)"), &.{});
    c.adw_header_bar_pack_start(header, overview_btn);

    // Center: Wall Clock + Talk Timer + Pause/Reset/Target
    const timer_box = cast(*c.GtkBox, c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 8));
    const clock_label = cast(*c.GtkLabel, c.gtk_label_new("00:00"));
    c.gtk_widget_add_css_class(cast(*c.GtkWidget, clock_label), "dim-label");
    c.gtk_widget_add_css_class(cast(*c.GtkWidget, clock_label), "numeric");

    const timer_menu_btn = c.gtk_menu_button_new();
    c.gtk_widget_add_css_class(timer_menu_btn, "flat");
    c.gtk_widget_set_tooltip_text(timer_menu_btn, tr("Set Countdown Timer"));
    const timer_label = cast(*c.GtkLabel, c.gtk_label_new("00:00"));
    c.gtk_widget_add_css_class(cast(*c.GtkWidget, timer_label), "tpz-present-timer");
    c.gtk_widget_add_css_class(cast(*c.GtkWidget, timer_label), "numeric");
    c.gtk_menu_button_set_child(cast(*c.GtkMenuButton, timer_menu_btn), cast(*c.GtkWidget, timer_label));
    const timer_pop = c.gtk_popover_new();
    c.gtk_menu_button_set_popover(cast(*c.GtkMenuButton, timer_menu_btn), timer_pop);
    connect(timer_pop, "show", &onTimerPopoverShow, p);

    const timer_toggle_btn = ui.iconButton("media-playback-start-symbolic", tr("Start / Pause Timer (T)"), &.{"flat"});
    const timer_reset_btn = ui.iconButton("view-refresh-symbolic", tr("Reset Timer (R)"), &.{"flat"});

    c.gtk_box_append(timer_box, cast(*c.GtkWidget, clock_label));
    c.gtk_box_append(timer_box, c.gtk_separator_new(c.GTK_ORIENTATION_VERTICAL));
    c.gtk_box_append(timer_box, timer_menu_btn);
    c.gtk_box_append(timer_box, timer_toggle_btn);
    c.gtk_box_append(timer_box, timer_reset_btn);
    c.adw_header_bar_set_title_widget(header, cast(*c.GtkWidget, timer_box));

    // End: Laser, Pointer/Ink, Clear, Blank, Transitions, Swap Screens, End Presentation
    const end_btn = c.gtk_button_new_with_label(tr("End"));
    c.gtk_widget_add_css_class(end_btn, "destructive-action");
    c.gtk_widget_set_tooltip_text(end_btn, tr("End Presentation (Esc)"));
    c.adw_header_bar_pack_end(header, end_btn);

    const swap_btn = ui.iconButton("video-display-symbolic", tr("Swap Screens (X)"), &.{});
    c.gtk_widget_set_visible(swap_btn, @intFromBool(p.monitorCount() >= 2));
    c.adw_header_bar_pack_end(header, swap_btn);

    const trans_btn = Popovers.transitionsButton(p, &.{});
    c.adw_header_bar_pack_end(header, trans_btn);

    const blank_btn = Popovers.blankButton(p, &.{});
    c.adw_header_bar_pack_end(header, blank_btn);

    const clear_btn = ui.iconButton("edit-clear-all-symbolic", tr("Clear Slide Drawings (C)"), &.{});
    c.gtk_widget_set_sensitive(clear_btn, 0);
    c.adw_header_bar_pack_end(header, clear_btn);

    const pointer_opts = Popovers.pointerOptionsButton(p, &.{});
    c.adw_header_bar_pack_end(header, pointer_opts);

    const laser_w = ui.iconToggle("pointer-symbolic", tr("Laser Pointer (L)"));
    const laser_btn = cast(*c.GtkToggleButton, laser_w);
    c.gtk_toggle_button_set_active(laser_btn, @intFromBool(p.laser.enabled));
    c.adw_header_bar_pack_end(header, laser_w);

    c.adw_toolbar_view_add_top_bar(toolbar_view, cast(*c.GtkWidget, header));

    // Main horizontal paned: Current Slide (left) | Next Slide + Speaker Notes (right)
    const hpaned = cast(*c.GtkPaned, c.gtk_paned_new(c.GTK_ORIENTATION_HORIZONTAL));
    c.gtk_paned_set_position(hpaned, 670);
    c.gtk_paned_set_resize_start_child(hpaned, 1);
    c.gtk_paned_set_shrink_start_child(hpaned, 0);
    c.gtk_paned_set_resize_end_child(hpaned, 1);
    c.gtk_paned_set_shrink_end_child(hpaned, 0);

    // Left: Current slide canvas + blanked badge + collapsible slide strip
    const left_box = cast(*c.GtkBox, c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 0));
    const cur_overlay = cast(*c.GtkOverlay, c.gtk_overlay_new());
    c.gtk_widget_set_vexpand(cast(*c.GtkWidget, cur_overlay), 1);
    c.gtk_widget_set_hexpand(cast(*c.GtkWidget, cur_overlay), 1);

    const current_canvas = Canvas.create(.{
        .on_snapshot = onCurrentSnapshot,
        .on_resize = onCanvasResize,
        .on_scale_changed = onScaleChanged,
    }, p);
    ui.setAccessibleLabel(current_canvas, tr("Current Slide"));
    c.gtk_overlay_set_child(cur_overlay, current_canvas);

    const blank_badge = cast(*c.GtkLabel, c.gtk_label_new(""));
    const blank_w = cast(*c.GtkWidget, blank_badge);
    c.gtk_widget_add_css_class(blank_w, "tpz-floating");
    c.gtk_widget_add_css_class(blank_w, "tpz-present-blank-badge");
    c.gtk_widget_set_halign(blank_w, c.GTK_ALIGN_CENTER);
    c.gtk_widget_set_valign(blank_w, c.GTK_ALIGN_START);
    c.gtk_widget_set_margin_top(blank_w, 12);
    c.gtk_widget_set_visible(blank_w, 0);
    c.gtk_overlay_add_overlay(cur_overlay, blank_w);
    c.gtk_box_append(left_box, cast(*c.GtkWidget, cur_overlay));

    // Collapsible horizontal thumbnail filmstrip
    const strip_revealer = cast(*c.GtkRevealer, c.gtk_revealer_new());
    c.gtk_revealer_set_transition_type(strip_revealer, c.GTK_REVEALER_TRANSITION_TYPE_SLIDE_UP);
    c.gtk_revealer_set_reveal_child(strip_revealer, 0);
    const strip_box = cast(*c.GtkBox, c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 8));
    for ([_]*const fn (?*c.GtkWidget, c_int) callconv(.c) void{
        c.gtk_widget_set_margin_top,   c.gtk_widget_set_margin_bottom,
        c.gtk_widget_set_margin_start, c.gtk_widget_set_margin_end,
    }) |set| set(cast(*c.GtkWidget, strip_box), 8);
    const strip_scroll = ui.scrolledFor(cast(*c.GtkWidget, strip_box), .{
        .hpolicy = c.GTK_POLICY_AUTOMATIC,
        .vpolicy = c.GTK_POLICY_NEVER,
        .propagate_natural_height = true,
    });
    c.gtk_revealer_set_child(strip_revealer, cast(*c.GtkWidget, strip_scroll));
    c.gtk_box_append(left_box, cast(*c.GtkWidget, strip_revealer));

    c.gtk_paned_set_start_child(hpaned, cast(*c.GtkWidget, left_box));

    // Right vertical paned: Next slide (top) | Speaker notes (bottom)
    const vpaned = cast(*c.GtkPaned, c.gtk_paned_new(c.GTK_ORIENTATION_VERTICAL));
    c.gtk_paned_set_position(vpaned, 250);
    c.gtk_paned_set_resize_start_child(vpaned, 1);
    c.gtk_paned_set_shrink_start_child(vpaned, 0);
    c.gtk_paned_set_resize_end_child(vpaned, 1);
    c.gtk_paned_set_shrink_end_child(vpaned, 0);

    // Top-right: Next slide preview
    const next_box = cast(*c.GtkBox, c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 6));
    for ([_]*const fn (?*c.GtkWidget, c_int) callconv(.c) void{
        c.gtk_widget_set_margin_top,   c.gtk_widget_set_margin_bottom,
        c.gtk_widget_set_margin_start, c.gtk_widget_set_margin_end,
    }) |set| set(cast(*c.GtkWidget, next_box), 12);

    const next_title = cast(*c.GtkLabel, c.gtk_label_new(tr("Next Slide")));
    c.gtk_label_set_xalign(next_title, 0.0);
    c.gtk_widget_add_css_class(cast(*c.GtkWidget, next_title), "heading");
    c.gtk_box_append(next_box, cast(*c.GtkWidget, next_title));

    const next_canvas = Canvas.create(.{
        .on_snapshot = onNextSnapshot,
        .on_resize = onCanvasResize,
    }, p);
    ui.setAccessibleLabel(next_canvas, tr("Next Slide"));
    _ = ui.onClick(next_canvas, c.GDK_BUTTON_PRIMARY, &onNextCanvasClicked, p);
    c.gtk_box_append(next_box, next_canvas);
    c.gtk_paned_set_start_child(vpaned, cast(*c.GtkWidget, next_box));

    // Bottom-right: Speaker notes header + font size stepper + scrollable notes
    const notes_pane = cast(*c.GtkBox, c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 8));
    for ([_]*const fn (?*c.GtkWidget, c_int) callconv(.c) void{
        c.gtk_widget_set_margin_top,   c.gtk_widget_set_margin_bottom,
        c.gtk_widget_set_margin_start, c.gtk_widget_set_margin_end,
    }) |set| set(cast(*c.GtkWidget, notes_pane), 12);

    const notes_hdr = cast(*c.GtkBox, c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 8));
    const notes_title = c.gtk_label_new(tr("Speaker Notes"));
    c.gtk_widget_set_hexpand(notes_title, 1);
    c.gtk_label_set_xalign(cast(*c.GtkLabel, notes_title), 0.0);
    c.gtk_widget_add_css_class(notes_title, "heading");

    const size_box = cast(*c.GtkBox, c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 0));
    c.gtk_widget_add_css_class(cast(*c.GtkWidget, size_box), "linked");
    const smaller_btn = ui.iconButton("list-remove-symbolic", tr("Smaller Notes Text"), &.{});
    const notes_size_label = cast(*c.GtkLabel, c.gtk_label_new("16 pt"));
    c.gtk_widget_add_css_class(cast(*c.GtkWidget, notes_size_label), "numeric");
    c.gtk_widget_add_css_class(cast(*c.GtkWidget, notes_size_label), "dim-label");
    c.gtk_widget_set_margin_start(cast(*c.GtkWidget, notes_size_label), 6);
    c.gtk_widget_set_margin_end(cast(*c.GtkWidget, notes_size_label), 6);
    const larger_btn = ui.iconButton("list-add-symbolic", tr("Larger Notes Text"), &.{});
    c.gtk_box_append(size_box, smaller_btn);
    c.gtk_box_append(size_box, larger_btn);

    c.gtk_box_append(notes_hdr, notes_title);
    c.gtk_box_append(notes_hdr, cast(*c.GtkWidget, notes_size_label));
    c.gtk_box_append(notes_hdr, cast(*c.GtkWidget, size_box));
    c.gtk_box_append(notes_pane, cast(*c.GtkWidget, notes_hdr));

    const notes_box = cast(*c.GtkBox, c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 10));
    const notes_scroll = ui.scrolledFor(cast(*c.GtkWidget, notes_box), .{ .vexpand = true, .hexpand = true });
    c.gtk_box_append(notes_pane, cast(*c.GtkWidget, notes_scroll));
    c.gtk_paned_set_end_child(vpaned, cast(*c.GtkWidget, notes_pane));

    c.gtk_paned_set_end_child(hpaned, cast(*c.GtkWidget, vpaned));

    const content_overlay = cast(*c.GtkOverlay, c.gtk_overlay_new());
    c.gtk_overlay_set_child(content_overlay, cast(*c.GtkWidget, hpaned));
    const overview_canvas = Overview.createCanvas(p);
    c.gtk_overlay_add_overlay(content_overlay, overview_canvas);
    c.adw_toolbar_view_set_content(toolbar_view, cast(*c.GtkWidget, content_overlay));
    c.adw_window_set_content(win, cast(*c.GtkWidget, toolbar_view));

    self.* = .{
        .window = win,
        .overview_canvas = overview_canvas,
        .current_canvas = current_canvas,
        .next_canvas = next_canvas,
        .next_title = next_title,
        .blank_badge = blank_badge,
        .slide_btn_label = slide_btn_label,
        .clock_label = clock_label,
        .timer_label = timer_label,
        .timer_toggle_btn = timer_toggle_btn,
        .laser_btn = laser_btn,
        .clear_btn = clear_btn,
        .blank_btn = blank_btn,
        .swap_btn = swap_btn,
        .notes_box = notes_box,
        .notes_scroll = notes_scroll,
        .notes_size_label = notes_size_label,
        .strip_revealer = strip_revealer,
        .strip_box = strip_box,
    };

    connect(prev_btn, "clicked", &onPrevClicked, p);
    connect(next_btn, "clicked", &onNextClicked, p);
    connect(overview_btn, "clicked", &onOverviewClicked, p);
    connect(timer_toggle_btn, "clicked", &onTimerToggleClicked, p);
    connect(timer_reset_btn, "clicked", &onTimerResetClicked, p);
    connect(laser_btn, "toggled", &onLaserToggled, p);
    connect(clear_btn, "clicked", &onClearClicked, p);
    connect(swap_btn, "clicked", &onSwapClicked, p);
    connect(end_btn, "clicked", &onEndClicked, p);
    connect(smaller_btn, "clicked", &onNotesSmaller, p);
    connect(larger_btn, "clicked", &onNotesLarger, p);
    connect(win, "close-request", &onCloseRequest, p);

    // Shared keyboard + unified pointer/draw/erase/link/scroll controllers on Current Slide canvas
    ui.onKey(win, true, &Presentation.onKeyPressed, p);
    p.attachSlideControllers(current_canvas, cast(*c.GtkWindow, win));

    self.syncUi(p);
    self.refreshNotes(p);
    self.updateClockAndTimer(p);
    c.gtk_window_present(cast(*c.GtkWindow, win));
    return self;
}

pub fn destroy(self: *Console, allocator: std.mem.Allocator) void {
    c.gtk_window_destroy(cast(*c.GtkWindow, self.window));
    if (self.strip_thumbs.len > 0) allocator.free(self.strip_thumbs);
    allocator.destroy(self);
}

pub fn queueDraw(self: *Console) void {
    Canvas.queueDraw(self.current_canvas);
    Canvas.queueDraw(self.next_canvas);
    if (c.gtk_revealer_get_reveal_child(self.strip_revealer) != 0) {
        var ch = c.gtk_widget_get_first_child(cast(*c.GtkWidget, self.strip_box));
        while (ch) |item| : (ch = c.gtk_widget_get_next_sibling(item)) {
            c.gtk_widget_queue_draw(item);
        }
    }
}

pub fn currentViewport(self: *const Console) struct { w: f32, h: f32 } {
    const vp = Canvas.getViewport(self.current_canvas);
    return .{ .w = @floatFromInt(@max(vp.w, 1)), .h = @floatFromInt(@max(vp.h, 1)) };
}

pub fn nextViewport(self: *const Console) struct { w: f32, h: f32 } {
    const vp = Canvas.getViewport(self.next_canvas);
    return .{ .w = @floatFromInt(@max(vp.w, 1)), .h = @floatFromInt(@max(vp.h, 1)) };
}

pub fn syncUi(self: *Console, p: *const Presentation) void {
    var buf: [48]u8 = undefined;
    const text = std.fmt.bufPrintSentinel(&buf, "{d} / {d}", .{ p.current_slide + 1, p.page_count }, 0) catch "";
    c.gtk_label_set_text(self.slide_btn_label, text.ptr);

    const has_next = p.current_slide + 1 < p.page_count;
    c.gtk_label_set_text(self.next_title, if (has_next) tr("Next Slide") else tr("End of Presentation"));

    const blank_w = cast(*c.GtkWidget, self.blank_badge);
    switch (p.blank) {
        .none => c.gtk_widget_set_visible(blank_w, 0),
        .black => {
            c.gtk_label_set_text(self.blank_badge, tr("Audience screen blanked (Black)"));
            c.gtk_widget_set_visible(blank_w, 1);
        },
        .white => {
            c.gtk_label_set_text(self.blank_badge, tr("Audience screen blanked (White)"));
            c.gtk_widget_set_visible(blank_w, 1);
        },
    }

    self.syncing_ui = true;
    defer self.syncing_ui = false;
    c.gtk_toggle_button_set_active(self.laser_btn, @intFromBool(p.laser.enabled));
    c.gtk_widget_set_sensitive(self.clear_btn, @intFromBool(p.drawing.hasStrokes(p.current_slide)));
    c.gtk_widget_set_visible(self.swap_btn, @intFromBool(p.monitorCount() >= 2));

    if (p.blank != .none) {
        c.gtk_widget_add_css_class(self.blank_btn, "suggested-action");
    } else {
        c.gtk_widget_remove_css_class(self.blank_btn, "suggested-action");
    }

    var sz_buf: [16]u8 = undefined;
    const sz_txt = std.fmt.bufPrintSentinel(&sz_buf, "{d} pt", .{settings.current.presentation_notes_size}, 0) catch "16 pt";
    c.gtk_label_set_text(self.notes_size_label, sz_txt.ptr);

    self.highlightStripSlide(p.current_slide);
}

pub fn updateClockAndTimer(self: *Console, p: *const Presentation) void {
    // Wall clock
    var clk_buf: [32]u8 = undefined;
    const now_sec: i64 = @divTrunc(c.g_get_real_time(), 1_000_000);
    if (ui.formatDateAs(now_sec, "%H:%M", &clk_buf)) |s| {
        c.gtk_label_set_text(self.clock_label, s.ptr);
    }

    // Talk timer
    const mono = c.g_get_monotonic_time();
    var t_buf: [32]u8 = undefined;
    const t_str = p.timer.formatDisplay(mono, &t_buf);
    c.gtk_label_set_text(self.timer_label, t_str.ptr);

    const lbl_w = cast(*c.GtkWidget, self.timer_label);
    c.gtk_widget_remove_css_class(lbl_w, "warning");
    c.gtk_widget_remove_css_class(lbl_w, "error");
    switch (p.timer.status(mono)) {
        .normal => {},
        .warning => c.gtk_widget_add_css_class(lbl_w, "warning"),
        .overtime => c.gtk_widget_add_css_class(lbl_w, "error"),
    }

    c.gtk_button_set_icon_name(
        cast(*c.GtkButton, self.timer_toggle_btn),
        if (p.timer.running) "media-playback-pause-symbolic" else "media-playback-start-symbolic",
    );
}

/// Reload speaker notes (PDF `.note` annotations + replies) for `p.current_slide`.
pub fn refreshNotes(self: *Console, p: *Presentation) void {
    ui.clearBox(self.notes_box);

    const annots = p.doc.getPageAnnots(p.current_slide);
    const items = Notes.collect(p.allocator, annots) catch return;
    defer p.allocator.free(items);

    const pt: c_int = @intCast(settings.current.presentation_notes_size);

    if (items.len == 0) {
        const empty = c.gtk_label_new(tr("No speaker notes for this slide"));
        c.gtk_widget_add_css_class(empty, "dim-label");
        c.gtk_label_set_xalign(cast(*c.GtkLabel, empty), 0.0);
        c.gtk_widget_set_margin_top(empty, 8);
        c.gtk_box_append(self.notes_box, empty);
    } else {
        for (items) |item| {
            const card = cast(*c.GtkBox, c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 4));
            const card_w = cast(*c.GtkWidget, card);
            c.gtk_widget_add_css_class(card_w, if (item.is_reply) "tpz-present-note-reply" else "tpz-present-note");

            if (item.author) |author| {
                const az = p.allocator.dupeSentinel(u8, author, 0) catch null;
                defer if (az) |s| p.allocator.free(s);
                if (az) |s| {
                    const albl = c.gtk_label_new(s.ptr);
                    c.gtk_label_set_xalign(cast(*c.GtkLabel, albl), 0.0);
                    c.gtk_widget_add_css_class(albl, "caption");
                    c.gtk_widget_add_css_class(albl, "dim-label");
                    c.gtk_box_append(card, albl);
                }
            }

            const tz = p.allocator.dupeSentinel(u8, item.text, 0) catch continue;
            defer p.allocator.free(tz);
            const lbl = cast(*c.GtkLabel, c.gtk_label_new(tz.ptr));
            c.gtk_label_set_xalign(lbl, 0.0);
            c.gtk_label_set_wrap(lbl, 1);
            c.gtk_label_set_wrap_mode(lbl, c.PANGO_WRAP_WORD_CHAR);
            c.gtk_label_set_selectable(lbl, 1);

            const attrs = c.pango_attr_list_new();
            defer c.pango_attr_list_unref(attrs);
            c.pango_attr_list_insert(attrs, c.pango_attr_size_new(pt * c.PANGO_SCALE));
            c.gtk_label_set_attributes(lbl, attrs);

            c.gtk_box_append(card, cast(*c.GtkWidget, lbl));
            c.gtk_box_append(self.notes_box, card_w);
        }
    }

    // Reset notes scroll to top on slide change
    if (c.gtk_scrolled_window_get_vadjustment(self.notes_scroll)) |vadj| {
        c.gtk_adjustment_set_value(vadj, c.gtk_adjustment_get_lower(vadj));
    }
}

fn ensureStripBuilt(self: *Console, p: *Presentation) void {
    if (self.strip_built) return;
    self.strip_built = true;
    self.strip_thumbs = p.allocator.alloc(StripThumb, p.page_count) catch return;
    for (0..p.page_count) |idx| {
        self.strip_thumbs[idx] = .{ .pres = p, .slide = idx };
        const btn = c.gtk_button_new();
        c.gtk_widget_add_css_class(btn, "flat");
        c.gtk_widget_add_css_class(btn, "tpz-present-strip-item");
        const col = cast(*c.GtkBox, c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 2));

        const thumb = Canvas.create(.{ .on_snapshot = onStripThumbSnapshot }, &self.strip_thumbs[idx]);
        c.gtk_widget_set_size_request(thumb, THUMB_W, THUMB_H);
        c.gtk_widget_set_can_focus(thumb, 0);

        var num_buf: [16]u8 = undefined;
        const num_txt = std.fmt.bufPrintSentinel(&num_buf, "{d}", .{idx + 1}, 0) catch "";
        const lbl = c.gtk_label_new(num_txt.ptr);
        c.gtk_widget_add_css_class(lbl, "caption");
        c.gtk_widget_add_css_class(lbl, "numeric");

        c.gtk_box_append(col, thumb);
        c.gtk_box_append(col, lbl);
        c.gtk_button_set_child(cast(*c.GtkButton, btn), cast(*c.GtkWidget, col));
        c.g_object_set_data(cast(*c.GObject, btn), "tpz-slide", @ptrFromInt(idx));
        connect(btn, "clicked", &onStripSlideClicked, p);
        c.gtk_box_append(self.strip_box, btn);
    }
    self.highlightStripSlide(p.current_slide);
}

fn highlightStripSlide(self: *Console, active: usize) void {
    if (!self.strip_built) return;
    var ch = c.gtk_widget_get_first_child(cast(*c.GtkWidget, self.strip_box));
    while (ch) |item| : (ch = c.gtk_widget_get_next_sibling(item)) {
        const idx = @intFromPtr(c.g_object_get_data(cast(*c.GObject, item), "tpz-slide"));
        if (idx == active) {
            c.gtk_widget_add_css_class(item, "tpz-present-strip-active");
        } else {
            c.gtk_widget_remove_css_class(item, "tpz-present-strip-active");
        }
    }
}

pub fn resetStrip(self: *Console, allocator: std.mem.Allocator, p: *Presentation) void {
    if (!self.strip_built) return;
    ui.clearBox(self.strip_box);
    if (self.strip_thumbs.len > 0) {
        allocator.free(self.strip_thumbs);
        self.strip_thumbs = &.{};
    }
    self.strip_built = false;
    if (c.gtk_revealer_get_reveal_child(self.strip_revealer) != 0) {
        self.ensureStripBuilt(p);
        p.queueStripThumbs();
    }
}

fn onStripThumbSnapshot(userdata: ?*anyopaque, snap: draw.Snapshot, width: c_int, height: c_int) void {
    const item = cast(*const StripThumb, userdata orelse return);
    const p = item.pres;
    if (p.closing) return;
    const con = p.console orelse return;
    if (item.slide >= p.page_count) return;
    const w: f32 = @floatFromInt(width);
    const h: f32 = @floatFromInt(height);
    const box = p.slideRect(item.slide, w, h);
    draw.paper(snap, box.x, box.y, box.w, box.h, draw.paperColor(p.dark_mode));
    const eff = p.effectiveScale(item.slide, w, h, con.surface_scale);
    ui.drawCached(snap, &p.cache, p.cacheKey(item.slide, eff), box.x, box.y, box.w, box.h, true);
}

fn onCanvasResize(userdata: ?*anyopaque, _: c_int, _: c_int) void {
    const p = cast(*Presentation, userdata orelse return);
    if (p.closing) return;
    p.queueRenders();
}

fn onScaleChanged(userdata: ?*anyopaque, scale: f64) void {
    const p = cast(*Presentation, userdata orelse return);
    if (p.closing) return;
    const con = p.console orelse return;
    if (@abs(con.surface_scale - scale) < 1e-4) return;
    con.surface_scale = scale;
    p.queueRenders();
}

fn onCurrentSnapshot(userdata: ?*anyopaque, snap: draw.Snapshot, width: c_int, height: c_int) void {
    const p = cast(*Presentation, userdata orelse return);
    if (p.closing) return;
    const con = p.console orelse return;
    const w: f32 = @floatFromInt(width);
    const h: f32 = @floatFromInt(height);

    draw.rect(snap, 0, 0, w, h, .{ 0.10, 0.10, 0.12, 1.0 });

    const pad: f32 = 12.0;
    const inner = p.slideRect(p.current_slide, @max(1.0, w - 2.0 * pad), @max(1.0, h - 2.0 * pad));
    const box: SlideBox = .{ .x = inner.x + pad, .y = inner.y + pad, .w = inner.w, .h = inner.h };

    draw.paper(snap, box.x, box.y, box.w, box.h, draw.paperColor(p.dark_mode));
    const eff = p.effectiveScale(p.current_slide, @max(1.0, w - 2.0 * pad), @max(1.0, h - 2.0 * pad), con.surface_scale);
    ui.drawCached(snap, &p.cache, p.cacheKey(p.current_slide, eff), box.x, box.y, box.w, box.h, false);

    p.drawing.render(snap, p.current_slide, box);

    const needs_trail = p.laser.render(snap, box, c.g_get_monotonic_time());
    if (needs_trail) p.ensureLaserTick();
}

/// Slide box inside the Console's current-slide canvas (matches `onCurrentSnapshot` padding).
pub fn currentSlideBox(p: *const Presentation, w: f32, h: f32) SlideBox {
    const pad: f32 = 12.0;
    const inner = p.slideRect(p.current_slide, @max(1.0, w - 2.0 * pad), @max(1.0, h - 2.0 * pad));
    return .{ .x = inner.x + pad, .y = inner.y + pad, .w = inner.w, .h = inner.h };
}

/// Current slide preview bounds expressed in `overview_canvas`'s coordinates for zoom animation.
pub fn heroBoxInOverview(self: *const Console, p: *const Presentation) SlideBox {
    const vp = self.currentViewport();
    const local = currentSlideBox(p, vp.w, vp.h);
    const origin: c.graphene_point_t = .{ .x = local.x, .y = local.y };
    var mapped: c.graphene_point_t = .{ .x = local.x, .y = local.y };
    _ = c.gtk_widget_compute_point(self.current_canvas, self.overview_canvas, &origin, &mapped);
    return .{ .x = mapped.x, .y = mapped.y, .w = local.w, .h = local.h };
}

fn onNextSnapshot(userdata: ?*anyopaque, snap: draw.Snapshot, width: c_int, height: c_int) void {
    const p = cast(*Presentation, userdata orelse return);
    if (p.closing) return;
    const con = p.console orelse return;
    const w: f32 = @floatFromInt(width);
    const h: f32 = @floatFromInt(height);

    draw.rect(snap, 0, 0, w, h, .{ 0.10, 0.10, 0.12, 1.0 });
    if (p.current_slide + 1 >= p.page_count) return;

    const next_page = p.current_slide + 1;
    const pad: f32 = 6.0;
    const inner = p.slideRect(next_page, @max(1.0, w - 2.0 * pad), @max(1.0, h - 2.0 * pad));
    const box: SlideBox = .{ .x = inner.x + pad, .y = inner.y + pad, .w = inner.w, .h = inner.h };
    draw.paper(snap, box.x, box.y, box.w, box.h, draw.paperColor(p.dark_mode));
    const eff = p.effectiveScale(next_page, @max(1.0, w - 2.0 * pad), @max(1.0, h - 2.0 * pad), con.surface_scale);
    ui.drawCached(snap, &p.cache, p.cacheKey(next_page, eff), box.x, box.y, box.w, box.h, false);
}

fn onNextCanvasClicked(_: *c.GtkGestureClick, _: c_int, _: f64, _: f64, userdata: ?*anyopaque) callconv(.c) void {
    cast(*Presentation, userdata orelse return).step(1);
}

fn onPrevClicked(_: *c.GtkButton, userdata: ?*anyopaque) callconv(.c) void {
    cast(*Presentation, userdata orelse return).step(-1);
}

fn onNextClicked(_: *c.GtkButton, userdata: ?*anyopaque) callconv(.c) void {
    cast(*Presentation, userdata orelse return).step(1);
}

fn onOverviewClicked(_: *c.GtkButton, userdata: ?*anyopaque) callconv(.c) void {
    cast(*Presentation, userdata orelse return).toggleOverview();
}

fn onStripSlideClicked(btn: *c.GtkButton, userdata: ?*anyopaque) callconv(.c) void {
    const p = cast(*Presentation, userdata orelse return);
    const idx = @intFromPtr(c.g_object_get_data(cast(*c.GObject, btn), "tpz-slide"));
    p.goTo(idx, true);
}

fn onTimerToggleClicked(_: *c.GtkButton, userdata: ?*anyopaque) callconv(.c) void {
    cast(*Presentation, userdata orelse return).toggleTimer();
}

fn onTimerResetClicked(_: *c.GtkButton, userdata: ?*anyopaque) callconv(.c) void {
    cast(*Presentation, userdata orelse return).resetTimer();
}

fn onLaserToggled(btn: *c.GtkToggleButton, userdata: ?*anyopaque) callconv(.c) void {
    const p = cast(*Presentation, userdata orelse return);
    const con = p.console orelse return;
    if (con.syncing_ui) return;
    p.setLaserEnabled(c.gtk_toggle_button_get_active(btn) != 0);
}

fn onClearClicked(_: *c.GtkButton, userdata: ?*anyopaque) callconv(.c) void {
    cast(*Presentation, userdata orelse return).clearDrawings();
}

fn onSwapClicked(_: *c.GtkButton, userdata: ?*anyopaque) callconv(.c) void {
    cast(*Presentation, userdata orelse return).swapScreens();
}

fn onEndClicked(_: *c.GtkButton, userdata: ?*anyopaque) callconv(.c) void {
    cast(*Presentation, userdata orelse return).requestExit();
}

fn onNotesSmaller(_: *c.GtkButton, userdata: ?*anyopaque) callconv(.c) void {
    cast(*Presentation, userdata orelse return).adjustNotesSize(-2);
}

fn onNotesLarger(_: *c.GtkButton, userdata: ?*anyopaque) callconv(.c) void {
    cast(*Presentation, userdata orelse return).adjustNotesSize(2);
}

fn onJumpPopoverShow(pop: *c.GtkPopover, userdata: ?*anyopaque) callconv(.c) void {
    const p = cast(*Presentation, userdata orelse return);
    const box = cast(*c.GtkBox, c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 6));
    for ([_]*const fn (?*c.GtkWidget, c_int) callconv(.c) void{
        c.gtk_widget_set_margin_top,   c.gtk_widget_set_margin_bottom,
        c.gtk_widget_set_margin_start, c.gtk_widget_set_margin_end,
    }) |set| set(cast(*c.GtkWidget, box), 8);

    const entry = c.gtk_entry_new();
    c.gtk_editable_set_width_chars(cast(*c.GtkEditable, entry), 6);
    var buf: [16]u8 = undefined;
    const cur = std.fmt.bufPrintSentinel(&buf, "{d}", .{p.current_slide + 1}, 0) catch "1";
    c.gtk_editable_set_text(cast(*c.GtkEditable, entry), cur.ptr);
    c.gtk_editable_select_region(cast(*c.GtkEditable, entry), 0, -1);
    c.g_object_set_data(cast(*c.GObject, entry), "tpz-pop", pop);
    connect(entry, "activate", &onJumpActivate, p);

    const go = c.gtk_button_new_with_label(tr("Go"));
    c.gtk_widget_add_css_class(go, "suggested-action");
    c.g_object_set_data(cast(*c.GObject, go), "tpz-entry", entry);
    c.g_object_set_data(cast(*c.GObject, go), "tpz-pop", pop);
    connect(go, "clicked", &onJumpButtonClicked, p);

    c.gtk_box_append(box, entry);
    c.gtk_box_append(box, go);
    c.gtk_popover_set_child(pop, cast(*c.GtkWidget, box));
    _ = c.gtk_widget_grab_focus(entry);
}

fn jumpFromEntry(p: *Presentation, entry: *c.GtkEditable, pop: ?*anyopaque) void {
    const txt = std.mem.trim(u8, ui.textOf(entry), " \t");
    if (std.fmt.parseInt(usize, txt, 10)) |num| {
        if (num >= 1 and num <= p.page_count) p.goTo(num - 1, true);
    } else |_| {}
    if (pop) |pp| c.gtk_popover_popdown(cast(*c.GtkPopover, pp));
}

fn onJumpActivate(entry: *c.GtkEntry, userdata: ?*anyopaque) callconv(.c) void {
    const p = cast(*Presentation, userdata orelse return);
    jumpFromEntry(p, cast(*c.GtkEditable, entry), c.g_object_get_data(cast(*c.GObject, entry), "tpz-pop"));
}

fn onJumpButtonClicked(btn: *c.GtkButton, userdata: ?*anyopaque) callconv(.c) void {
    const p = cast(*Presentation, userdata orelse return);
    const entry = cast(*c.GtkEditable, c.g_object_get_data(cast(*c.GObject, btn), "tpz-entry") orelse return);
    jumpFromEntry(p, entry, c.g_object_get_data(cast(*c.GObject, btn), "tpz-pop"));
}

fn onTimerPopoverShow(pop: *c.GtkPopover, userdata: ?*anyopaque) callconv(.c) void {
    const p = cast(*Presentation, userdata orelse return);
    const box = cast(*c.GtkBox, c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 4));
    for ([_]*const fn (?*c.GtkWidget, c_int) callconv(.c) void{
        c.gtk_widget_set_margin_top,   c.gtk_widget_set_margin_bottom,
        c.gtk_widget_set_margin_start, c.gtk_widget_set_margin_end,
    }) |set| set(cast(*c.GtkWidget, box), 6);

    const presets = [_]struct { mins: u32, label: [*:0]const u8 }{
        .{ .mins = 0, .label = tr("Count Up (No Limit)") },
        .{ .mins = 5, .label = tr("5 Minutes") },
        .{ .mins = 10, .label = tr("10 Minutes") },
        .{ .mins = 15, .label = tr("15 Minutes") },
        .{ .mins = 20, .label = tr("20 Minutes") },
        .{ .mins = 30, .label = tr("30 Minutes") },
        .{ .mins = 45, .label = tr("45 Minutes") },
        .{ .mins = 60, .label = tr("60 Minutes") },
    };
    for (presets) |pr| {
        const b = c.gtk_button_new_with_label(pr.label);
        c.gtk_widget_add_css_class(b, "flat");
        const active = if (pr.mins == 0) p.timer.target_seconds == null else p.timer.target_seconds == pr.mins * 60;
        if (active) c.gtk_widget_add_css_class(b, "suggested-action");
        c.g_object_set_data(cast(*c.GObject, b), "tpz-mins", @ptrFromInt(pr.mins));
        c.g_object_set_data(cast(*c.GObject, b), "tpz-pop", pop);
        connect(b, "clicked", &onTimerPresetClicked, p);
        c.gtk_box_append(box, b);
    }
    c.gtk_popover_set_child(pop, cast(*c.GtkWidget, box));
}

fn onTimerPresetClicked(btn: *c.GtkButton, userdata: ?*anyopaque) callconv(.c) void {
    const p = cast(*Presentation, userdata orelse return);
    const mins: u32 = @intCast(@intFromPtr(c.g_object_get_data(cast(*c.GObject, btn), "tpz-mins")));
    p.timer.target_seconds = if (mins == 0) null else mins * 60;
    if (p.console) |con| con.updateClockAndTimer(p);
    if (c.g_object_get_data(cast(*c.GObject, btn), "tpz-pop")) |pop| c.gtk_popover_popdown(cast(*c.GtkPopover, pop));
}

fn onCloseRequest(_: *c.GtkWindow, userdata: ?*anyopaque) callconv(.c) c.gboolean {
    const p = cast(*Presentation, userdata orelse return 0);
    if (p.closing) return 0;
    // Closing the console window hides/closes just the console so a live projector isn't interrupted
    p.closeConsole();
    return 1;
}
