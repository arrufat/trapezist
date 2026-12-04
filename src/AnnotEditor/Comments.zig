//! An annotation's comments, in a popover beside it, as reviews are read: what it says
//! under who wrote it and when, then the replies to it, each the same way, and a box to
//! answer. Closing it, by clicking away, Esc or Ctrl+Enter, keeps what was written.
const std = @import("std");
const c = @import("c");
const ui = @import("../ui.zig");
const geometry = @import("../geometry.zig");
const keymap = @import("../keymap.zig");
const Document = @import("../Document.zig");
const PageAnnot = Document.PageAnnot;
const Comments = @This();

/// The popover closed: page `page_index` changed if `changed`; `err` says what failed
pub const OnDone = *const fn (owner: ?*anyopaque, page_index: usize, changed: bool, err: ?[]const u8) void;

/// A text written in the popover, of annotation `obj_num`
const Text = struct {
    obj_num: i32,
    view: *c.GtkTextView,
    /// What it said when the popover opened, owned
    initial: [:0]u8,
};

const allocator = std.heap.c_allocator;

/// Most texts written at once: the annotation's, and its replies'
const MAX_TEXTS = 64;

popover: ?*c.GtkWidget = null,
doc: *Document = undefined,
ref: Document.AnnotRef = undefined,
fresh: bool = false,
texts: [MAX_TEXTS]Text = undefined,
n_texts: usize = 0,
reply: ?*c.GtkWidget = null,
on_done: ?OnDone = null,
owner: ?*anyopaque = null,

pub fn isActive(self: *const Comments) bool {
    return self.popover != null;
}

/// Whether what annotation `a` says is a comment, written here: not the text added to
/// the page, or a picture's file name
pub fn commentable(a: PageAnnot) bool {
    return switch (a.annot_type) {
        .free_text, .stamp, .redact, .widget => false,
        .note, .caret, .highlight, .ink, .other => true,
    };
}

/// Whether annotation `a` can be answered
pub fn answerable(a: PageAnnot) bool {
    return a.annot_type != .redact and a.annot_type != .widget;
}

/// Show the comments of annotation `ref` of `doc`, in a popover on `canvas` pointing at
/// `at`: which was just put on the page if `fresh`, and to be answered if `to_reply`
pub fn begin(
    self: *Comments,
    doc: *Document,
    canvas: *c.GtkWidget,
    at: geometry.ViewRect,
    ref: Document.AnnotRef,
    fresh: bool,
    to_reply: bool,
    on_done: OnDone,
    owner: ?*anyopaque,
) void {
    self.finish();
    const annots = doc.getPageAnnots(ref.page_index);
    const annot = for (annots) |a| {
        if (a.obj_num == ref.obj_num) break a;
    } else return;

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

    self.* = .{
        .popover = pop_w,
        .doc = doc,
        .ref = ref,
        .fresh = fresh,
        .on_done = on_done,
        .owner = owner,
    };

    const thread = ui.cast(*c.GtkBox, c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 6));
    c.gtk_box_append(thread, header(annot));
    var first: ?*c.GtkWidget = null;
    if (commentable(annot)) first = self.addText(thread, annot, 80);

    // Its replies, and theirs, in the order they were written
    var ids: [MAX_TEXTS]i32 = undefined;
    ids[0] = annot.obj_num;
    var n_ids: usize = 1;
    for (annots) |a| {
        if (a.in_reply_to == 0 or n_ids == ids.len) continue;
        if (std.mem.indexOfScalar(i32, ids[0..n_ids], a.in_reply_to) == null) continue;
        ids[n_ids] = a.obj_num;
        n_ids += 1;
        c.gtk_box_append(thread, c.gtk_separator_new(c.GTK_ORIENTATION_HORIZONTAL));
        c.gtk_box_append(thread, header(a));
        _ = self.addText(thread, a, 0);
    }

    const reply = c.gtk_entry_new();
    c.gtk_entry_set_placeholder_text(ui.cast(*c.GtkEntry, reply), "Reply…");
    ui.connect(reply, "activate", &onReplyActivate, self);
    self.reply = reply;

    const scroller = c.gtk_scrolled_window_new();
    const sw = ui.cast(*c.GtkScrolledWindow, scroller);
    c.gtk_scrolled_window_set_policy(sw, c.GTK_POLICY_NEVER, c.GTK_POLICY_AUTOMATIC);
    c.gtk_scrolled_window_set_propagate_natural_height(sw, 1);
    c.gtk_scrolled_window_set_max_content_height(sw, 360);
    c.gtk_scrolled_window_set_child(sw, ui.cast(*c.GtkWidget, thread));

    const box = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 8);
    // A text view can be squeezed to nothing: with a width of its own, the popover is
    // moved where it fits rather than shrunk
    c.gtk_widget_set_size_request(box, 300, -1);
    c.gtk_box_append(ui.cast(*c.GtkBox, box), scroller);
    c.gtk_box_append(ui.cast(*c.GtkBox, box), reply);
    c.gtk_popover_set_child(pop, box);

    const keys = c.gtk_event_controller_key_new();
    c.gtk_event_controller_set_propagation_phase(keys, c.GTK_PHASE_CAPTURE);
    ui.connect(keys, "key-pressed", &onKey, self);
    c.gtk_widget_add_controller(pop_w, keys);
    ui.connect(pop_w, "closed", &onClosed, self);

    c.gtk_popover_popup(pop);
    _ = c.gtk_widget_grab_focus(if (to_reply) reply else first orelse reply);
}

/// A text box for what annotation `a` says, at least `min_height` px tall, appended to
/// `thread`; null if no more fit
fn addText(self: *Comments, thread: *c.GtkBox, a: PageAnnot, min_height: c_int) ?*c.GtkWidget {
    if (self.n_texts == self.texts.len) return null;
    const text = if (a.contents) |s| s else "";
    const initial = allocator.dupeSentinel(u8, text, 0) catch return null;
    const view = c.gtk_text_view_new();
    const tv = ui.cast(*c.GtkTextView, view);
    c.gtk_text_view_set_wrap_mode(tv, c.GTK_WRAP_WORD_CHAR);
    c.gtk_text_view_set_top_margin(tv, 4);
    c.gtk_text_view_set_bottom_margin(tv, 4);
    c.gtk_text_view_set_left_margin(tv, 4);
    c.gtk_text_view_set_right_margin(tv, 4);
    c.gtk_widget_add_css_class(view, "inline");
    c.gtk_widget_set_size_request(view, -1, min_height);
    c.gtk_text_buffer_set_text(c.gtk_text_view_get_buffer(tv), text.ptr, @intCast(text.len));
    c.gtk_box_append(thread, view);
    self.texts[self.n_texts] = .{ .obj_num = a.obj_num, .view = tv, .initial = initial };
    self.n_texts += 1;
    return view;
}

/// Who wrote `annot`, and when it last changed
fn header(annot: PageAnnot) *c.GtkWidget {
    const row = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 12);
    c.gtk_widget_set_margin_start(row, 4);
    c.gtk_widget_set_margin_end(row, 4);
    const name = c.gtk_label_new(if (annot.author) |a| a.ptr else "Unknown Author");
    c.gtk_widget_add_css_class(name, "heading");
    if (annot.author == null) c.gtk_widget_add_css_class(name, "dim-label");
    c.gtk_label_set_ellipsize(ui.cast(*c.GtkLabel, name), c.PANGO_ELLIPSIZE_END);
    c.gtk_label_set_xalign(ui.cast(*c.GtkLabel, name), 0.0);
    c.gtk_widget_set_hexpand(name, 1);
    c.gtk_box_append(ui.cast(*c.GtkBox, row), name);
    if (annot.modified > 0) if (c.g_date_time_new_from_unix_local(annot.modified)) |dt| {
        defer c.g_date_time_unref(dt);
        if (c.g_date_time_format(dt, "%x %R")) |s| {
            defer c.g_free(s);
            const date = c.gtk_label_new(s);
            c.gtk_widget_add_css_class(date, "dim-label");
            c.gtk_widget_add_css_class(date, "caption");
            c.gtk_box_append(ui.cast(*c.GtkBox, row), date);
        }
    };
    return row;
}

/// Close the popover, keeping what was written
pub fn finish(self: *Comments) void {
    if (self.popover) |p| c.gtk_popover_popdown(ui.cast(*c.GtkPopover, p));
}

/// Close the popover, dropping what was written, as the document goes
pub fn cancel(self: *Comments) void {
    self.on_done = null;
    self.finish();
}

fn onReplyActivate(_: *c.GtkEntry, data: ?*anyopaque) callconv(.c) void {
    ui.cast(*Comments, data.?).finish();
}

fn onKey(_: *c.GtkEventControllerKey, keyval: c.guint, _: c.guint, state: c.GdkModifierType, data: ?*anyopaque) callconv(.c) c.gboolean {
    const self = ui.cast(*Comments, data.?);
    const enter = keyval == keymap.Key.Return or keyval == keymap.Key.KP_Enter;
    if (enter and (state & keymap.Mod.CONTROL) != 0) {
        self.finish();
        return 1;
    }
    return 0;
}

fn onClosed(pop: *c.GtkPopover, data: ?*anyopaque) callconv(.c) void {
    const self = ui.cast(*Comments, data.?);
    if (self.popover != ui.cast(*c.GtkWidget, pop)) return;
    self.popover = null;
    const texts = self.texts[0..self.n_texts];
    self.n_texts = 0;
    defer for (texts) |t| allocator.free(t.initial);
    if (self.on_done) |done| {
        self.on_done = null;
        var err_buf: [256]u8 = @splat(0);
        const changed = self.save(texts, &err_buf) catch |e| {
            done(self.owner, self.ref.page_index, true, if (e == error.OutOfMemory) "Out of memory" else std.mem.sliceTo(&err_buf, 0));
            return unparentLater(pop);
        };
        done(self.owner, self.ref.page_index, changed, null);
    }
    unparentLater(pop);
}

/// Write the texts changed and the reply, in one undo step, which adding a fresh
/// annotation began; returns whether anything changed
fn save(self: *Comments, texts: []const Text, err_buf: []u8) !bool {
    var wrote = false;
    for (texts) |t| {
        const text = try textOf(t.view);
        defer allocator.free(text);
        if (std.mem.eql(u8, text, t.initial)) continue;
        try self.doc.setAnnotContents(self.ref.page_index, t.obj_num, text, self.fresh or wrote, err_buf);
        wrote = true;
    }
    const entry = ui.cast(*c.GtkEditable, self.reply.?);
    const reply = std.mem.trim(u8, std.mem.span(c.gtk_editable_get_text(entry)), " \t\r\n");
    if (reply.len > 0) {
        const z = try allocator.dupeSentinel(u8, reply, 0);
        defer allocator.free(z);
        _ = try self.doc.addReply(self.ref.page_index, self.ref.obj_num, z, self.fresh or wrote, err_buf);
        wrote = true;
    }
    return wrote;
}

fn textOf(view: *c.GtkTextView) ![:0]u8 {
    const buffer = c.gtk_text_view_get_buffer(view);
    var start: c.GtkTextIter = undefined;
    var end: c.GtkTextIter = undefined;
    c.gtk_text_buffer_get_bounds(buffer, &start, &end);
    const text = c.gtk_text_buffer_get_text(buffer, &start, &end, 0);
    defer c.g_free(text);
    return allocator.dupeSentinel(u8, std.mem.span(text), 0);
}

fn unparentLater(pop: *c.GtkPopover) void {
    // Not from within its own signal
    _ = c.g_idle_add(&unparentIdle, c.g_object_ref(pop));
}

fn unparentIdle(data: ?*anyopaque) callconv(.c) c.gboolean {
    const w = ui.cast(*c.GtkWidget, data.?);
    defer c.g_object_unref(w);
    if (c.gtk_widget_get_parent(w) != null) c.gtk_widget_unparent(w);
    return 0;
}
