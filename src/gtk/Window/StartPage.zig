//! What a window without a document shows: the documents opened lately, by their covers, or
//! a prompt to open one
const StartPage = @This();

const std = @import("std");
const c = @import("c");

const Window = @import("../Window.zig");
const recents = @import("../recents.zig");
const ui = @import("../ui.zig");
const cast = ui.cast;

/// Cards hold the path of their document under this key
const PATH_KEY = "tpz-path";
/// and the stack of their pictures under this one
const PICTURES_KEY = "tpz-pictures";
/// Cover box, in CSS px; covers fit in it, standing on its bottom edge
const cover_size = .{ .w = 132, .h = 186 };
const shown_max = 24;

/// Switches between "none" and "recents"
root: *c.GtkStack,
grid: *c.GtkFlowBox,
/// Both run Open Document
open_buttons: [2]*c.GtkWidget,

fn window(self: *StartPage) *Window {
    return @alignCast(@fieldParentPtr("start_page", self));
}

pub fn create() StartPage {
    const root: *c.GtkStack = cast(*c.GtkStack, c.gtk_stack_new());

    // Nothing opened yet
    const none: *c.AdwStatusPage = cast(*c.AdwStatusPage, c.adw_status_page_new());
    c.adw_status_page_set_title(none, "Open a Document");
    c.adw_status_page_set_description(none, "Drop a PDF, ebook or comic here");
    const none_open = openButton();
    c.adw_status_page_set_child(none, none_open);
    _ = c.gtk_stack_add_named(root, cast(*c.GtkWidget, none), "none");

    // Recent documents
    const header = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 12);
    const heading = c.gtk_label_new("Recent Documents");
    c.gtk_widget_add_css_class(heading, "title-2");
    c.gtk_widget_set_halign(heading, c.GTK_ALIGN_START);
    c.gtk_widget_set_hexpand(heading, 1);
    c.gtk_box_append(cast(*c.GtkBox, header), heading);
    const recents_open = openButton();
    c.gtk_box_append(cast(*c.GtkBox, header), recents_open);

    const grid: *c.GtkFlowBox = cast(*c.GtkFlowBox, c.gtk_flow_box_new());
    c.gtk_flow_box_set_selection_mode(grid, c.GTK_SELECTION_NONE);
    c.gtk_flow_box_set_homogeneous(grid, 1);
    c.gtk_flow_box_set_min_children_per_line(grid, 2);
    c.gtk_flow_box_set_max_children_per_line(grid, 8);
    c.gtk_flow_box_set_column_spacing(grid, 12);
    c.gtk_flow_box_set_row_spacing(grid, 24);
    c.gtk_widget_set_valign(cast(*c.GtkWidget, grid), c.GTK_ALIGN_START);

    const box = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 24);
    c.gtk_widget_set_margin_top(box, 24);
    c.gtk_widget_set_margin_bottom(box, 24);
    c.gtk_widget_set_margin_start(box, 12);
    c.gtk_widget_set_margin_end(box, 12);
    c.gtk_box_append(cast(*c.GtkBox, box), header);
    c.gtk_box_append(cast(*c.GtkBox, box), cast(*c.GtkWidget, grid));
    const clamp = c.adw_clamp_new();
    c.adw_clamp_set_maximum_size(cast(*c.AdwClamp, clamp), 1000);
    c.adw_clamp_set_child(cast(*c.AdwClamp, clamp), box);
    const scrolled = c.gtk_scrolled_window_new();
    c.gtk_scrolled_window_set_policy(cast(*c.GtkScrolledWindow, scrolled), c.GTK_POLICY_NEVER, c.GTK_POLICY_AUTOMATIC);
    c.gtk_scrolled_window_set_child(cast(*c.GtkScrolledWindow, scrolled), clamp);
    _ = c.gtk_stack_add_named(root, scrolled, "recents");

    c.gtk_stack_set_visible_child_name(root, "none");
    return .{ .root = root, .grid = grid, .open_buttons = .{ none_open, recents_open } };
}

fn openButton() *c.GtkWidget {
    const button = c.gtk_button_new_with_mnemonic("_Open Document…");
    c.gtk_widget_add_css_class(button, "pill");
    c.gtk_widget_add_css_class(button, "suggested-action");
    c.gtk_widget_set_halign(button, c.GTK_ALIGN_CENTER);
    c.gtk_widget_set_valign(button, c.GTK_ALIGN_CENTER);
    return button;
}

pub fn connect(self: *StartPage) void {
    ui.connect(self.grid, "child-activated", &onCardActivated, self);
}

/// List the documents still on disk
pub fn refresh(self: *StartPage) void {
    const w = self.window();
    c.gtk_flow_box_remove_all(self.grid);
    var list = recents.load(w.allocator);
    defer list.deinit();
    var shown: usize = 0;
    for (list.items.items) |e| {
        if (shown == shown_max) break;
        if (c.g_file_test(e.path.ptr, c.G_FILE_TEST_EXISTS) == 0) continue;
        self.addCard(e);
        shown += 1;
    }
    c.gtk_stack_set_visible_child_name(self.root, if (shown > 0) "recents" else "none");
}

fn addCard(self: *StartPage, e: recents.Entry) void {
    const card = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 6);
    c.gtk_widget_add_css_class(card, "tpz-recent");
    c.gtk_widget_set_tooltip_text(card, e.path.ptr);

    // The cover, or the page where reading stopped on hover, with the reading progress over
    // its foot and a remove button
    const cover_box = c.gtk_overlay_new();
    c.gtk_widget_set_size_request(cover_box, cover_size.w, cover_size.h);
    const cover = pictureWidget(e.path, .cover);
    const pictures: *c.GtkStack = cast(*c.GtkStack, c.gtk_stack_new());
    c.gtk_stack_set_transition_type(pictures, c.GTK_STACK_TRANSITION_TYPE_CROSSFADE);
    c.gtk_stack_set_transition_duration(pictures, 150);
    _ = c.gtk_stack_add_named(pictures, cover.widget, "cover");
    if (e.position.page > 0 and hasPicture(e.path, .page)) {
        _ = c.gtk_stack_add_named(pictures, pictureWidget(e.path, .page).widget, "page");
        const motion = c.gtk_event_controller_motion_new().?;
        ui.connect(motion, "enter", &onCardEnter, pictures);
        ui.connect(motion, "leave", &onCardLeave, pictures);
        c.gtk_widget_add_controller(card, motion);
    }
    c.gtk_stack_set_visible_child_name(pictures, "cover");
    c.gtk_overlay_set_child(cast(*c.GtkOverlay, cover_box), cast(*c.GtkWidget, pictures));
    if (e.page_count > 0) {
        const bar = c.gtk_progress_bar_new();
        const page: f64 = @floatFromInt(@min(e.position.page + 1, e.page_count));
        c.gtk_progress_bar_set_fraction(cast(*c.GtkProgressBar, bar), page / @as(f64, @floatFromInt(e.page_count)));
        c.gtk_widget_add_css_class(bar, "osd");
        c.gtk_widget_set_valign(bar, c.GTK_ALIGN_END);
        // Inside the cover's edges
        c.gtk_widget_set_halign(bar, c.GTK_ALIGN_CENTER);
        c.gtk_widget_set_margin_bottom(bar, 6);
        c.gtk_widget_set_size_request(bar, @max(cover.width - 12, 0), -1);
        c.gtk_widget_set_can_target(bar, 0);
        c.gtk_overlay_add_overlay(cast(*c.GtkOverlay, cover_box), bar);
    }
    const remove_btn = ui.iconButton("window-close-symbolic", "Remove From Recent Documents", &.{ "circular", "osd", "tpz-recent-remove" });
    c.gtk_widget_set_halign(remove_btn, c.GTK_ALIGN_END);
    c.gtk_widget_set_valign(remove_btn, c.GTK_ALIGN_START);
    c.gtk_widget_set_margin_top(remove_btn, 6);
    c.gtk_widget_set_margin_end(remove_btn, 6);
    c.gtk_overlay_add_overlay(cast(*c.GtkOverlay, cover_box), remove_btn);
    ui.connect(remove_btn, "clicked", &onRemoveClicked, self);
    c.gtk_box_append(cast(*c.GtkBox, card), cover_box);

    const title = c.gtk_label_new(basename(e.path).ptr);
    const title_label = cast(*c.GtkLabel, title);
    // Two lines, then cut short
    c.gtk_label_set_wrap(title_label, 1);
    c.gtk_label_set_wrap_mode(title_label, c.PANGO_WRAP_WORD_CHAR);
    c.gtk_label_set_lines(title_label, 2);
    c.gtk_label_set_ellipsize(title_label, c.PANGO_ELLIPSIZE_END);
    c.gtk_label_set_justify(title_label, c.GTK_JUSTIFY_CENTER);
    c.gtk_label_set_max_width_chars(title_label, 1);
    c.gtk_widget_set_hexpand(title, 1);
    c.gtk_box_append(cast(*c.GtkBox, card), title);

    if (e.page_count > 0) {
        var buf: [48]u8 = undefined;
        const page = @min(e.position.page + 1, e.page_count);
        const text = std.fmt.bufPrintSentinel(&buf, "Page {d} of {d}", .{ page, e.page_count }, 0) catch "";
        const sub = c.gtk_label_new(text.ptr);
        c.gtk_widget_add_css_class(sub, "caption");
        c.gtk_widget_add_css_class(sub, "dim-label");
        c.gtk_box_append(cast(*c.GtkBox, card), sub);
    }

    const child = c.gtk_flow_box_child_new();
    c.gtk_flow_box_child_set_child(cast(*c.GtkFlowBoxChild, child), card);
    c.g_object_set_data_full(cast(*c.GObject, child), PATH_KEY, c.g_strdup(e.path.ptr), &c.g_free);
    c.g_object_set_data(cast(*c.GObject, child), PICTURES_KEY, pictures);
    c.gtk_flow_box_append(self.grid, child);
}

fn hasPicture(path: []const u8, kind: recents.Picture) bool {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const file = recents.picturePath(&buf, path, kind) orelse return false;
    return c.g_file_test(file.ptr, c.G_FILE_TEST_EXISTS) != 0;
}

fn onCardEnter(_: *c.GtkEventControllerMotion, _: f64, _: f64, userdata: ?*anyopaque) callconv(.c) void {
    c.gtk_stack_set_visible_child_name(cast(*c.GtkStack, userdata orelse return), "page");
}

fn onCardLeave(_: *c.GtkEventControllerMotion, userdata: ?*anyopaque) callconv(.c) void {
    c.gtk_stack_set_visible_child_name(cast(*c.GtkStack, userdata orelse return), "cover");
}

/// The picture drawn of `path`, else a placeholder; either one is sized to stand at the
/// bottom of the cover box
fn pictureWidget(path: []const u8, kind: recents.Picture) struct { widget: *c.GtkWidget, width: c_int } {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const texture: ?*c.GdkTexture = if (recents.picturePath(&buf, path, kind)) |file|
        c.gdk_texture_new_from_filename(file.ptr, null)
    else
        null;
    var width: c_int = cover_size.w;
    const widget = if (texture) |t| blk: {
        defer c.g_object_unref(t);
        const tw: f64 = @floatFromInt(c.gdk_texture_get_width(t));
        const th: f64 = @floatFromInt(c.gdk_texture_get_height(t));
        const scale = @min(cover_size.w / tw, cover_size.h / th);
        const picture = c.gtk_picture_new_for_paintable(cast(*c.GdkPaintable, t));
        c.gtk_picture_set_content_fit(cast(*c.GtkPicture, picture), c.GTK_CONTENT_FIT_FILL);
        width = @intFromFloat(@round(tw * scale));
        c.gtk_widget_set_size_request(picture, width, @intFromFloat(@round(th * scale)));
        c.gtk_widget_add_css_class(picture, "tpz-cover");
        // Rounded corners
        c.gtk_widget_set_overflow(picture, c.GTK_OVERFLOW_HIDDEN);
        // Pictures ask for their texture's size, here twice the cover's
        const clamp = c.adw_clamp_new();
        c.adw_clamp_set_maximum_size(cast(*c.AdwClamp, clamp), width);
        c.adw_clamp_set_tightening_threshold(cast(*c.AdwClamp, clamp), width);
        c.adw_clamp_set_child(cast(*c.AdwClamp, clamp), picture);
        break :blk clamp;
    } else blk: {
        const icon = c.gtk_image_new_from_icon_name("x-office-document-symbolic");
        c.gtk_image_set_pixel_size(cast(*c.GtkImage, icon), 48);
        c.gtk_widget_add_css_class(icon, "dim-label");
        c.gtk_widget_set_size_request(icon, cover_size.w, cover_size.h);
        c.gtk_widget_add_css_class(icon, "tpz-cover");
        break :blk icon;
    };
    c.gtk_widget_set_halign(widget, c.GTK_ALIGN_CENTER);
    c.gtk_widget_set_valign(widget, c.GTK_ALIGN_END);
    return .{ .widget = widget, .width = width };
}

/// NUL-terminated within `path`, which is
fn basename(path: [:0]const u8) [:0]const u8 {
    const name = std.fs.path.basename(path);
    return path[path.len - name.len ..];
}

fn childPath(child: *c.GtkWidget) ?[:0]const u8 {
    const data = c.g_object_get_data(cast(*c.GObject, child), PATH_KEY) orelse return null;
    return std.mem.span(@as([*:0]const u8, @ptrCast(data)));
}

/// The picture on the card of `path`, unless missing or a placeholder
pub fn pictureOf(self: *StartPage, path: []const u8) ?*c.GtkWidget {
    return shownPicture(self.cardOf(path) orelse return null);
}

fn cardOf(self: *StartPage, path: []const u8) ?*c.GtkWidget {
    var i: c_int = 0;
    while (c.gtk_flow_box_get_child_at_index(self.grid, i)) |child| : (i += 1) {
        const p = childPath(cast(*c.GtkWidget, child)) orelse continue;
        if (std.mem.eql(u8, p, path)) return cast(*c.GtkWidget, child);
    }
    return null;
}

fn picturesOf(self: *StartPage, path: []const u8) ?*c.GtkStack {
    const card = self.cardOf(path) orelse return null;
    return cast(*c.GtkStack, c.g_object_get_data(cast(*c.GObject, card), PICTURES_KEY) orelse return null);
}

/// Show the page where reading stopped on the card of `path`, for the page closing into
/// it; false when it has none but its cover
pub fn showReadingPage(self: *StartPage, path: []const u8) bool {
    const pictures = self.picturesOf(path) orelse return false;
    if (c.gtk_stack_get_child_by_name(pictures, "page") == null) return false;
    c.gtk_stack_set_visible_child_full(pictures, "page", c.GTK_STACK_TRANSITION_TYPE_NONE);
    return true;
}

/// Show the cover on the card of `path`, as the turn to it ends
pub fn showCover(self: *StartPage, path: []const u8) void {
    const pictures = self.picturesOf(path) orelse return;
    c.gtk_stack_set_visible_child_full(pictures, "cover", c.GTK_STACK_TRANSITION_TYPE_NONE);
}

/// The cover on the card of `path`, unless a placeholder, and where it shows once turned
/// to, in `relative_to`'s coordinates
pub fn coverOf(self: *StartPage, path: []const u8, relative_to: *c.GtkWidget) ?struct { texture: *c.GdkTexture, rect: c.graphene_rect_t } {
    const pictures = self.picturesOf(path) orelse return null;
    const cover = c.gtk_stack_get_child_by_name(pictures, "cover") orelse return null;
    if (c.g_type_check_instance_is_a(cast(*c.GTypeInstance, cover), c.adw_clamp_get_type()) == 0) return null;
    const picture = c.adw_clamp_get_child(cast(*c.AdwClamp, cover)) orelse return null;
    const paintable = c.gtk_picture_get_paintable(cast(*c.GtkPicture, picture)) orelse return null;
    // Hidden, so laid out as the stack it stands in: centred on its bottom edge
    var box: c.graphene_rect_t = undefined;
    if (c.gtk_widget_compute_bounds(cast(*c.GtkWidget, pictures), relative_to, &box) == 0) return null;
    var w: c_int = 0;
    var h: c_int = 0;
    c.gtk_widget_get_size_request(picture, &w, &h);
    const fw: f32 = @floatFromInt(w);
    const fh: f32 = @floatFromInt(h);
    return .{
        .texture = cast(*c.GdkTexture, paintable),
        .rect = .{
            .origin = .{ .x = box.origin.x + (box.size.width - fw) / 2, .y = box.origin.y + box.size.height - fh },
            .size = .{ .width = fw, .height = fh },
        },
    };
}

/// The card's picture on screen, unless a placeholder
fn shownPicture(child: *c.GtkWidget) ?*c.GtkWidget {
    const data = c.g_object_get_data(cast(*c.GObject, child), PICTURES_KEY) orelse return null;
    const shown = c.gtk_stack_get_visible_child(cast(*c.GtkStack, data)) orelse return null;
    if (c.g_type_check_instance_is_a(cast(*c.GTypeInstance, shown), c.adw_clamp_get_type()) == 0) return null;
    return c.adw_clamp_get_child(cast(*c.AdwClamp, shown));
}

fn onCardActivated(_: *c.GtkFlowBox, child: *c.GtkFlowBoxChild, userdata: ?*anyopaque) callconv(.c) void {
    const self: *StartPage = cast(*StartPage, userdata orelse return);
    const path = childPath(cast(*c.GtkWidget, child)) orelse return;
    // The card goes as the grid refreshes
    const w = self.window();
    const copy = w.allocator.dupeSentinel(u8, path, 0) catch return;
    defer w.allocator.free(copy);
    if (shownPicture(cast(*c.GtkWidget, child))) |picture| w.page_zoom.open(picture);
    w.session.open(copy);
    // Asking for a password, or failed
    if (w.doc == null) w.page_zoom.stop();
}

fn onRemoveClicked(button: *c.GtkWidget, userdata: ?*anyopaque) callconv(.c) void {
    const self: *StartPage = cast(*StartPage, userdata orelse return);
    const child = c.gtk_widget_get_ancestor(button, c.gtk_flow_box_child_get_type()) orelse return;
    const path = childPath(child) orelse return;
    recents.remove(self.window().allocator, path);
    Window.refreshRecents();
}
