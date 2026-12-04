//! An annotation's comments, in a popover beside it, as reviews are read: what it says
//! under who wrote it and when, then the replies to it, each the same way, and a box to
//! answer. Closing it, by clicking away, Esc or Ctrl+Enter, keeps what was written.
//! Only what we wrote can be changed, as in an Acrobat shared review: what others signed
//! is shown as they wrote it.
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

/// A reply shown in the popover, and whether it was deleted there
const Reply = struct {
    obj_num: i32,
    /// What it answers
    parent: i32,
    /// Its separator, header and text, hidden once deleted
    box: *c.GtkWidget,
    gone: bool = false,
};

const allocator = std.heap.c_allocator;

const INDEX_KEY = "tpz-index";

/// Most texts written at once: the annotation's, and its replies'
const MAX_TEXTS = 64;

popover: ?*c.GtkWidget = null,
doc: *Document = undefined,
ref: Document.AnnotRef = undefined,
fresh: bool = false,
texts: [MAX_TEXTS]Text = undefined,
n_texts: usize = 0,
replies: [MAX_TEXTS]Reply = undefined,
n_replies: usize = 0,
reply: ?*c.GtkWidget = null,
/// Who we sign as, owned
me: ?[:0]u8 = null,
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
        .note, .caret, .highlight, .ink, .shape, .other => true,
    };
}

/// Whether annotation `a` can be answered
pub fn answerable(a: PageAnnot) bool {
    return a.annot_type != .redact and a.annot_type != .widget;
}

/// Show the comments of annotation `ref` of `doc`, in a popover on `canvas` pointing at
/// `at`: which was just put on the page if `fresh`, and to be answered if `to_reply`.
/// Texts signed by `me`, or by no one, can be changed.
pub fn begin(
    self: *Comments,
    doc: *Document,
    me: []const u8,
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
        .me = allocator.dupeSentinel(u8, me, 0) catch null,
        .doc = doc,
        .ref = ref,
        .fresh = fresh,
        .on_done = on_done,
        .owner = owner,
    };

    const thread = ui.cast(*c.GtkBox, c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 6));
    c.gtk_box_append(thread, self.header(annot, null));
    var first: ?*c.GtkWidget = null;
    if (commentable(annot)) first = self.addText(thread, annot, 80);

    // Its replies, and theirs, in the order they were written
    for (annots) |a| {
        if (a.in_reply_to == 0 or self.n_replies == self.replies.len) continue;
        if (a.in_reply_to != annot.obj_num and self.replyIndex(a.in_reply_to) == null) continue;
        const box = ui.cast(*c.GtkBox, c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 6));
        c.gtk_box_append(box, c.gtk_separator_new(c.GTK_ORIENTATION_HORIZONTAL));
        c.gtk_box_append(box, self.header(a, self.n_replies));
        _ = self.addText(box, a, 0);
        c.gtk_box_append(thread, ui.cast(*c.GtkWidget, box));
        self.replies[self.n_replies] = .{ .obj_num = a.obj_num, .parent = a.in_reply_to, .box = ui.cast(*c.GtkWidget, box) };
        self.n_replies += 1;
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

/// Whether we wrote annotation `a`, or no one says who did
fn ours(self: *const Comments, a: PageAnnot) bool {
    const author = a.author orelse return true;
    const me = self.me orelse return false;
    return std.mem.eql(u8, author, me);
}

/// A text box for what annotation `a` says, at least `min_height` px tall, appended to
/// `thread`; or, if someone else wrote it, its text. Null if not a text box.
fn addText(self: *Comments, thread: *c.GtkBox, a: PageAnnot, min_height: c_int) ?*c.GtkWidget {
    const text = if (a.contents) |s| s else "";
    if (!self.ours(a)) {
        const label = c.gtk_label_new(text.ptr);
        const l = ui.cast(*c.GtkLabel, label);
        c.gtk_label_set_wrap(l, 1);
        c.gtk_label_set_wrap_mode(l, c.PANGO_WRAP_WORD_CHAR);
        c.gtk_label_set_xalign(l, 0.0);
        c.gtk_label_set_selectable(l, 1);
        c.gtk_widget_set_margin_start(label, 4);
        c.gtk_widget_set_margin_end(label, 4);
        c.gtk_box_append(thread, label);
        return null;
    }
    if (self.n_texts == self.texts.len) return null;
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

/// Which of the replies shown is `obj_num`
fn replyIndex(self: *const Comments, obj_num: i32) ?usize {
    for (self.replies[0..self.n_replies], 0..) |r, i| if (r.obj_num == obj_num) return i;
    return null;
}

/// Who wrote `annot`, and when it last changed; and for our own reply, `reply` of those
/// shown, a button to delete it
fn header(self: *Comments, annot: PageAnnot, reply: ?usize) *c.GtkWidget {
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
    if (reply) |index| if (self.ours(annot)) {
        const btn = c.gtk_button_new_from_icon_name("user-trash-symbolic");
        c.gtk_widget_add_css_class(btn, "flat");
        c.gtk_widget_add_css_class(btn, "circular");
        c.gtk_widget_set_valign(btn, c.GTK_ALIGN_CENTER);
        c.gtk_widget_set_tooltip_text(btn, "Delete Reply");
        c.g_object_set_data(ui.cast(*c.GObject, btn), INDEX_KEY, @ptrFromInt(index + 1));
        ui.connect(btn, "clicked", &onDeleteClicked, self);
        c.gtk_box_append(ui.cast(*c.GtkBox, row), btn);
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

/// Delete a reply, and the replies to it, once the popover closes
fn onDeleteClicked(btn: *c.GtkButton, data: ?*anyopaque) callconv(.c) void {
    const self = ui.cast(*Comments, data.?);
    const index = @intFromPtr(c.g_object_get_data(ui.cast(*c.GObject, btn), INDEX_KEY)) - 1;
    if (index >= self.n_replies) return;
    self.replies[index].gone = true;
    // Replies come after what they answer
    for (self.replies[index + 1 .. self.n_replies]) |*r| {
        if (self.replyIndex(r.parent)) |p| if (self.replies[p].gone) {
            r.gone = true;
        };
    }
    for (self.replies[0..self.n_replies]) |r| if (r.gone) c.gtk_widget_set_visible(r.box, 0);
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
    if (self.me) |m| allocator.free(m);
    self.me = null;
    const texts = self.texts[0..self.n_texts];
    self.n_texts = 0;
    const replies = self.replies[0..self.n_replies];
    self.n_replies = 0;
    defer for (texts) |t| allocator.free(t.initial);
    if (self.on_done) |done| {
        self.on_done = null;
        var err_buf: [256]u8 = @splat(0);
        const changed = self.save(texts, replies, &err_buf) catch |e| {
            done(self.owner, self.ref.page_index, true, if (e == error.OutOfMemory) "Out of memory" else std.mem.sliceTo(&err_buf, 0));
            return unparentLater(pop);
        };
        done(self.owner, self.ref.page_index, changed, null);
    }
    unparentLater(pop);
}

/// Write the texts changed and the reply, in one undo step, which adding a fresh
/// annotation began; returns whether anything changed
fn save(self: *Comments, texts: []const Text, replies: []const Reply, err_buf: []u8) !bool {
    var wrote = false;
    for (texts) |t| {
        if (goneIn(replies, t.obj_num)) continue;
        const text = try textOf(t.view);
        defer allocator.free(text);
        if (std.mem.eql(u8, text, t.initial)) continue;
        try self.doc.setAnnotContents(self.ref.page_index, t.obj_num, text, self.fresh or wrote, err_buf);
        wrote = true;
    }
    // Each reply deleted that answers one kept goes with those answering it
    for (replies) |r| {
        if (!r.gone or goneIn(replies, r.parent)) continue;
        try self.doc.deleteAnnotMerged(self.ref.page_index, r.obj_num, self.fresh or wrote, err_buf);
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

/// Whether `obj_num` is among the replies deleted
fn goneIn(replies: []const Reply, obj_num: i32) bool {
    for (replies) |r| if (r.obj_num == obj_num) return r.gone;
    return false;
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
