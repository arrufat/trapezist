//! The sidebar's Signatures tab: each certificate signature, whether it holds and how
//! far it is trusted, as Properties says it. Only shown for signed documents; clicking
//! one shows its field.
const Signatures = @This();

const std = @import("std");
const c = @import("c");
const Document = @import("core").Document;
const Sidebar = @import("../Sidebar.zig");
const status = @import("../signatures/status.zig");
const ui = @import("../ui.zig");
const i18n = @import("../i18n.zig");
const tr = i18n.tr;
const cast = ui.cast;

/// Room above a signature's field when showing it
const ABOVE_PT = 24.0;

allocator: std.mem.Allocator,
page: *c.GtkStackPage,
list: *c.GtkListBox,
/// Where each row's signature is, in order
targets: std.ArrayList(Target) = .empty,

const Target = struct { page: ?usize, widget: ?i32 };

/// Create the tab in `stack`, hidden until a signed document is shown
pub fn create(allocator: std.mem.Allocator, stack: *c.GtkStack) Signatures {
    const list: *c.GtkListBox = cast(*c.GtkListBox, c.gtk_list_box_new());
    c.gtk_widget_add_css_class(cast(*c.GtkWidget, list), "navigation-sidebar");
    c.gtk_list_box_set_selection_mode(list, c.GTK_SELECTION_SINGLE);
    const scrolled: *c.GtkScrolledWindow = cast(*c.GtkScrolledWindow, c.gtk_scrolled_window_new());
    c.gtk_scrolled_window_set_policy(scrolled, c.GTK_POLICY_NEVER, c.GTK_POLICY_AUTOMATIC);
    c.gtk_scrolled_window_set_child(scrolled, cast(*c.GtkWidget, list));
    const page = c.gtk_stack_add_titled(stack, cast(*c.GtkWidget, scrolled), "signatures", tr("Signatures")).?;
    c.gtk_stack_page_set_icon_name(page, "signature-symbolic");
    c.gtk_stack_page_set_visible(page, 0);
    return .{ .allocator = allocator, .page = page, .list = list };
}

/// Clicks on its rows; once the tab is in place in the sidebar
pub fn connect(self: *Signatures) void {
    ui.connect(self.list, "row-activated", &onRowActivated, self);
}

pub fn deinit(self: *Signatures) void {
    self.targets.deinit(self.allocator);
}

/// List and check the signatures of `doc`, showing the tab if any; null clears it
pub fn load(self: *Signatures, doc: ?*Document) void {
    self.targets.clearRetainingCapacity();
    c.gtk_list_box_remove_all(self.list);
    const sigs: []Document.Signature = if (doc) |d| d.signatures(self.allocator) catch blk: {
        d.clearError();
        break :blk &.{};
    } else &.{};
    defer if (sigs.len > 0) Document.freeSignatures(self.allocator, sigs);
    self.targets.ensureTotalCapacity(self.allocator, sigs.len) catch return c.gtk_stack_page_set_visible(self.page, 0);
    for (sigs) |sig| {
        c.gtk_list_box_append(self.list, row(doc.?, sig));
        self.targets.appendAssumeCapacity(.{ .page = sig.page, .widget = sig.widget });
    }
    c.gtk_stack_page_set_visible(self.page, @intFromBool(sigs.len > 0));
}

/// Signer and page, then whether it holds, then when, and whether the file changed since
fn row(doc: *Document, sig: Document.Signature) *c.GtkWidget {
    const box = c.gtk_box_new(c.GTK_ORIENTATION_VERTICAL, 4);
    c.gtk_widget_set_margin_start(box, 8);
    c.gtk_widget_set_margin_end(box, 8);
    c.gtk_widget_set_margin_top(box, 6);
    c.gtk_widget_set_margin_bottom(box, 6);

    const header = cast(*c.GtkBox, c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 6));
    if (status.icon(sig)) |name| c.gtk_box_append(header, c.gtk_image_new_from_icon_name(name));
    const name_lbl = c.gtk_label_new(status.signer(sig));
    c.gtk_widget_add_css_class(name_lbl, "heading");
    c.gtk_label_set_xalign(cast(*c.GtkLabel, name_lbl), 0.0);
    c.gtk_label_set_ellipsize(cast(*c.GtkLabel, name_lbl), c.PANGO_ELLIPSIZE_END);
    c.gtk_widget_set_hexpand(name_lbl, 1);
    c.gtk_box_append(header, name_lbl);
    if (sig.page) |p| {
        var nbuf: [24]u8 = undefined;
        var pbuf: [80]u8 = undefined;
        const page_lbl = c.gtk_label_new(i18n.print(&pbuf, tr("Page %s"), .{ui.pageLabel(doc, p, &nbuf).ptr}).ptr);
        c.gtk_widget_add_css_class(page_lbl, "dim-label");
        c.gtk_widget_add_css_class(page_lbl, "caption");
        c.gtk_box_append(header, page_lbl);
    }
    c.gtk_box_append(cast(*c.GtkBox, box), cast(*c.GtkWidget, header));

    var buf: [256]u8 = undefined;
    if (sig.check) |ch| appendLabel(box, status.line(&buf, ch), false);
    var date_buf: [128]u8 = undefined;
    if (sig.date) |d| if (ui.formatDate(d, date_buf[0 .. date_buf.len - 1])) |when| {
        date_buf[when.len] = 0;
        appendLabel(box, i18n.print(&buf, tr("Signed %s"), .{@as([*:0]const u8, @ptrCast(when.ptr))}), true);
    };
    if (sig.reason) |r| appendLabel(box, i18n.print(&buf, tr("Reason: %s"), .{r.ptr}), true);
    if (status.changedLine(sig)) |l| appendLabel(box, l, true);
    return box;
}

fn appendLabel(box: *c.GtkWidget, text: [:0]const u8, dim: bool) void {
    const lbl = c.gtk_label_new(text.ptr);
    const l = cast(*c.GtkLabel, lbl);
    c.gtk_label_set_xalign(l, 0.0);
    c.gtk_label_set_wrap(l, 1);
    c.gtk_label_set_wrap_mode(l, c.PANGO_WRAP_WORD_CHAR);
    if (dim) {
        c.gtk_widget_add_css_class(lbl, "dim-label");
        c.gtk_widget_add_css_class(lbl, "caption");
    }
    c.gtk_box_append(cast(*c.GtkBox, box), lbl);
}

fn onRowActivated(_: *c.GtkListBox, r: *c.GtkListBoxRow, data: ?*anyopaque) callconv(.c) void {
    const self = cast(*Signatures, data.?);
    const index: usize = @intCast(@max(0, c.gtk_list_box_row_get_index(r)));
    if (index >= self.targets.items.len) return;
    const target = self.targets.items[index];
    const page = target.page orelse return;
    const sidebar: *Sidebar = @fieldParentPtr("signatures", self);
    // An invisible signature has no field to show; its page then
    const y_pt: f32 = if (sidebar.doc) |doc| if (target.widget) |w| fieldTop(doc, page, w) else 0 else 0;
    sidebar.jumpTo(page, y_pt);
}

/// A little above the top of widget `obj_num` on `page`, in points; 0 if not found
fn fieldTop(doc: *Document, page: usize, obj_num: i32) f32 {
    const annots = doc.cachedPageAnnots(page) orelse return 0;
    for (annots) |a| if (a.obj_num == obj_num) return @max(0.0, a.rect.y0 - ABOVE_PT);
    return 0;
}
