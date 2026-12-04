//! A note's text, written in a popover beside its icon, under who wrote it and when, as
//! notes are read in reviews. Closing it, by clicking away, Esc or Ctrl+Enter, keeps the
//! text.
const std = @import("std");
const c = @import("c");
const ui = @import("../ui.zig");
const geometry = @import("../geometry.zig");
const keymap = @import("../keymap.zig");
const Document = @import("../Document.zig");
const NoteEditor = @This();

/// The text written in note `ref`, when the popover closes; `fresh` when the note was
/// just put on the page. `text` is only valid during the call.
pub const OnDone = *const fn (owner: ?*anyopaque, ref: Document.AnnotRef, fresh: bool, text: [:0]const u8) void;

popover: ?*c.GtkWidget = null,
view: ?*c.GtkWidget = null,
ref: Document.AnnotRef = undefined,
fresh: bool = false,
on_done: ?OnDone = null,
owner: ?*anyopaque = null,

pub fn isActive(self: *const NoteEditor) bool {
    return self.popover != null;
}

/// Write note `annot`, `ref`, in a popover on `canvas` pointing at `at`
pub fn begin(
    self: *NoteEditor,
    canvas: *c.GtkWidget,
    at: geometry.ViewRect,
    ref: Document.AnnotRef,
    annot: Document.PageAnnot,
    fresh: bool,
    on_done: OnDone,
    owner: ?*anyopaque,
) void {
    const text = if (annot.contents) |s| s else "";
    self.finish();
    const pop_w = c.gtk_popover_new();
    const pop = ui.cast(*c.GtkPopover, pop_w);
    c.gtk_widget_set_parent(pop_w, canvas);
    const rect: c.GdkRectangle = .{
        .x = @intFromFloat(at.x),
        .y = @intFromFloat(at.y),
        .width = @max(1, @as(c_int, @intFromFloat(at.w))),
        .height = @max(1, @as(c_int, @intFromFloat(at.h))),
    };
    c.gtk_popover_set_pointing_to(pop, &rect);
    c.gtk_popover_set_position(pop, c.GTK_POS_BOTTOM);

    const view = c.gtk_text_view_new();
    const tv = ui.cast(*c.GtkTextView, view);
    c.gtk_text_view_set_wrap_mode(tv, c.GTK_WRAP_WORD_CHAR);
    c.gtk_text_view_set_top_margin(tv, 6);
    c.gtk_text_view_set_bottom_margin(tv, 6);
    c.gtk_text_view_set_left_margin(tv, 6);
    c.gtk_text_view_set_right_margin(tv, 6);
    c.gtk_widget_add_css_class(view, "inline");
    const buffer = c.gtk_text_view_get_buffer(tv);
    c.gtk_text_buffer_set_text(buffer, text.ptr, @intCast(text.len));

    const scroller = c.gtk_scrolled_window_new();
    const sw = ui.cast(*c.GtkScrolledWindow, scroller);
    c.gtk_scrolled_window_set_policy(sw, c.GTK_POLICY_NEVER, c.GTK_POLICY_AUTOMATIC);
    // A text view can be squeezed to nothing: with a size of its own, the popover is
    // moved where it fits rather than shrunk
    c.gtk_widget_set_size_request(scroller, 280, 140);
    c.gtk_scrolled_window_set_child(sw, view);

    const box = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 6);
    if (header(annot)) |h| c.gtk_box_append(ui.cast(*c.GtkBox, box), h);
    c.gtk_box_append(ui.cast(*c.GtkBox, box), scroller);
    c.gtk_popover_set_child(pop, box);

    const keys = c.gtk_event_controller_key_new();
    ui.connect(keys, "key-pressed", &onKey, self);
    c.gtk_widget_add_controller(view, keys);
    ui.connect(pop_w, "closed", &onClosed, self);

    self.* = .{
        .popover = pop_w,
        .view = view,
        .ref = ref,
        .fresh = fresh,
        .on_done = on_done,
        .owner = owner,
    };
    c.gtk_popover_popup(pop);
    _ = c.gtk_widget_grab_focus(view);
}

/// Who wrote `annot`, and when it last changed, if it says either
fn header(annot: Document.PageAnnot) ?*c.GtkWidget {
    const when: ?[*:0]u8 = if (annot.modified > 0) blk: {
        const dt = c.g_date_time_new_from_unix_local(annot.modified) orelse break :blk null;
        defer c.g_date_time_unref(dt);
        break :blk c.g_date_time_format(dt, "%x %R");
    } else null;
    defer if (when) |s| c.g_free(s);
    if (annot.author == null and when == null) return null;

    const row = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 12);
    c.gtk_widget_set_margin_start(row, 4);
    c.gtk_widget_set_margin_end(row, 4);
    const name = c.gtk_label_new(if (annot.author) |a| a.ptr else null);
    c.gtk_widget_add_css_class(name, "heading");
    c.gtk_label_set_ellipsize(ui.cast(*c.GtkLabel, name), c.PANGO_ELLIPSIZE_END);
    c.gtk_label_set_xalign(ui.cast(*c.GtkLabel, name), 0.0);
    c.gtk_widget_set_hexpand(name, 1);
    c.gtk_box_append(ui.cast(*c.GtkBox, row), name);
    if (when) |s| {
        const date = c.gtk_label_new(s);
        c.gtk_widget_add_css_class(date, "dim-label");
        c.gtk_widget_add_css_class(date, "caption");
        c.gtk_box_append(ui.cast(*c.GtkBox, row), date);
    }
    return row;
}

/// Close the popover, keeping the text
pub fn finish(self: *NoteEditor) void {
    if (self.popover) |p| c.gtk_popover_popdown(ui.cast(*c.GtkPopover, p));
}

/// Close the popover, dropping the text, as the document goes
pub fn cancel(self: *NoteEditor) void {
    self.on_done = null;
    self.finish();
}

fn onKey(_: *c.GtkEventControllerKey, keyval: c.guint, _: c.guint, state: c.GdkModifierType, data: ?*anyopaque) callconv(.c) c.gboolean {
    const self = ui.cast(*NoteEditor, data.?);
    const enter = keyval == keymap.Key.Return or keyval == keymap.Key.KP_Enter;
    if (enter and (state & keymap.Mod.CONTROL) != 0) {
        self.finish();
        return 1;
    }
    return 0;
}

fn onClosed(pop: *c.GtkPopover, data: ?*anyopaque) callconv(.c) void {
    const self = ui.cast(*NoteEditor, data.?);
    if (self.popover != ui.cast(*c.GtkWidget, pop)) return;
    const on_done = self.on_done;
    const view = self.view.?;
    self.popover = null;
    self.view = null;
    self.on_done = null;
    if (on_done) |done| {
        const buffer = c.gtk_text_view_get_buffer(ui.cast(*c.GtkTextView, view));
        var start: c.GtkTextIter = undefined;
        var end: c.GtkTextIter = undefined;
        c.gtk_text_buffer_get_bounds(buffer, &start, &end);
        const text = c.gtk_text_buffer_get_text(buffer, &start, &end, 0);
        defer c.g_free(text);
        done(self.owner, self.ref, self.fresh, std.mem.span(text));
    }
    // Not from within its own signal
    _ = c.g_idle_add(&unparentIdle, c.g_object_ref(pop));
}

fn unparentIdle(data: ?*anyopaque) callconv(.c) c.gboolean {
    const w = ui.cast(*c.GtkWidget, data.?);
    defer c.g_object_unref(w);
    if (c.gtk_widget_get_parent(w) != null) c.gtk_widget_unparent(w);
    return 0;
}
