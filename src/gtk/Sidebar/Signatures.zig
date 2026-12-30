//! Sidebar Signatures tab: signature list, background verification, and field jump.
const Signatures = @This();

const std = @import("std");
const c = @import("c");
const secret = @import("core").secret;
const settings = @import("../settings.zig");
const Document = @import("core").Document;
const Sidebar = @import("../Sidebar.zig");
const status = @import("../signatures/status.zig");
const async = @import("../async.zig");
const ui = @import("../ui.zig");
const i18n = @import("../i18n.zig");
const tr = i18n.tr;
const cast = ui.cast;

const ABOVE_PT = 24.0;
const gpa = std.heap.c_allocator;

allocator: std.mem.Allocator,
page: *c.AdwViewStackPage,
list: *c.GtkListBox,
targets: std.ArrayList(Target) = .empty,
doc: ?*Document = null,
checking: ?*CheckTask = null,
/// Last verified signatures, owned and exposed to Properties.
checked: ?Checked = null,

pub const Checked = struct {
    signatures: []Document.Signature,
    online: bool,
};

const Target = struct { page: ?usize, widget: ?i32 };

const CheckData = struct {
    owner: *Signatures,
    io: std.Io,
    path: [:0]u8,
    password: ?[:0]u8,
    opened: bool,
    online: bool,
    result: []Document.Signature = &.{},

    fn work(job: *CheckData, _: *const std.atomic.Value(bool)) void {
        job.result = Document.checkedSignaturesOf(gpa, job.io, job.path, job.password, job.online) catch &.{};
    }

    fn deinit(_: std.mem.Allocator, job: *CheckData) void {
        Document.freeSignatures(gpa, job.result);
        gpa.free(job.path);
        secret.free(gpa, job.password);
    }
};

const CheckTask = async.Task(CheckData);

/// Create the Signatures tab in `stack` (initially hidden).
pub fn create(allocator: std.mem.Allocator, stack: *c.AdwViewStack) Signatures {
    const tab = Sidebar.listTab(stack, @tagName(Sidebar.Tab.signatures), tr("Signatures"), "signature-symbolic", c.GTK_SELECTION_SINGLE);
    return .{ .allocator = allocator, .page = tab.page, .list = tab.list };
}

/// Connect row activation and context menu signals once `self` is in place.
pub fn connect(self: *Signatures) void {
    ui.connect(self.list, "row-activated", &onRowActivated, self);
    ui.onContextMenu(cast(*c.GtkWidget, self.list), Signatures, self, .{ .show = menuAt, .keyboardPoint = menuPoint });
    ui.onKey(self.list, false, &Sidebar.onListKey, null);
}

fn menuPoint(self: *Signatures) ?[2]f64 {
    return Sidebar.selectedRowCenter(self.list);
}

fn menuAt(self: *Signatures, x: f64, y: f64) void {
    const r = c.gtk_list_box_get_row_at_y(self.list, @intFromFloat(y)) orelse return;
    const index = Sidebar.rowIndex(r, self.targets.items.len) orelse return;
    const obj_num = self.targets.items[index].widget orelse return;
    c.gtk_list_box_select_row(self.list, r);
    const sidebar: *Sidebar = @fieldParentPtr("signatures", self);
    sidebar.emit(.{ .signature_menu = .{ .obj_num = obj_num, .widget = cast(*c.GtkWidget, self.list), .x = x, .y = y } });
}

pub fn deinit(self: *Signatures) void {
    self.dropChecking();
    self.dropChecked();
    self.targets.deinit(self.allocator);
}

/// Populate the signature list for `doc` (null clears and hides the tab).
pub fn load(self: *Signatures, doc: ?*Document) void {
    self.dropChecking();
    self.dropChecked();
    self.doc = doc;
    const sigs: []Document.Signature = if (doc) |d| d.listSignatures(self.allocator) catch blk: {
        d.clearError();
        break :blk &.{};
    } else &.{};
    defer if (sigs.len > 0) Document.freeSignatures(self.allocator, sigs);
    self.show(sigs);
}

/// Verify listed signatures against `path` in the background; notifies the sidebar when `opened`.
pub fn check(self: *Signatures, io: std.Io, path: [:0]const u8, password: ?[:0]const u8, opened: bool) void {
    self.dropChecking();
    if (self.targets.items.len == 0) return;
    const path_copy = gpa.dupeSentinel(u8, path, 0) catch return;
    const pw_copy = if (password) |p| gpa.dupeSentinel(u8, p, 0) catch {
        gpa.free(path_copy);
        return;
    } else null;
    var data: CheckData = .{
        .owner = self,
        .io = io,
        .path = path_copy,
        .password = pw_copy,
        .opened = opened,
        .online = settings.current.check_revocation_online,
    };
    self.checking = CheckTask.start(gpa, io, data, .{
        .work = CheckData.work,
        .on_done = onChecked,
        .deinit = CheckData.deinit,
    }) catch {
        CheckData.deinit(gpa, &data);
        return;
    };
}

fn onChecked(job: *CheckData) void {
    const owner = job.owner;
    owner.checking = null;
    if (job.result.len != owner.targets.items.len) return;
    owner.show(job.result);
    owner.dropChecked();
    owner.checked = .{ .signatures = job.result, .online = job.online };
    job.result = &.{};
    if (!job.opened) return;
    const sidebar: *Sidebar = @fieldParentPtr("signatures", owner);
    sidebar.signaturesChecked(.of(owner.checked.?.signatures));
}

fn dropChecked(self: *Signatures) void {
    const checked = self.checked orelse return;
    Document.freeSignatures(gpa, checked.signatures);
    self.checked = null;
}

fn dropChecking(self: *Signatures) void {
    const task = self.checking orelse return;
    self.checking = null;
    task.cancel();
}

fn show(self: *Signatures, sigs: []const Document.Signature) void {
    self.targets.clearRetainingCapacity();
    c.gtk_list_box_remove_all(self.list);
    const doc = self.doc orelse return c.adw_view_stack_page_set_visible(self.page, 0);
    self.targets.ensureTotalCapacity(self.allocator, sigs.len) catch return c.adw_view_stack_page_set_visible(self.page, 0);
    for (sigs) |sig| {
        c.gtk_list_box_append(self.list, row(doc, sig));
        self.targets.appendAssumeCapacity(.{ .page = sig.page, .widget = sig.widget });
    }
    c.adw_view_stack_page_set_visible(self.page, @intFromBool(sigs.len > 0));
}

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

    status.eachLine(sig, false, @as(*c.GtkWidget, box), appendLabel);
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
    const index = Sidebar.rowIndex(r, self.targets.items.len) orelse return;
    const target = self.targets.items[index];
    const page = target.page orelse return;
    const sidebar: *Sidebar = @fieldParentPtr("signatures", self);
    const y_pt: f32 = if (sidebar.doc) |doc| if (target.widget) |w| fieldTop(doc, page, w) else 0 else 0;
    sidebar.jumpTo(page, y_pt);
}

fn fieldTop(doc: *Document, page: usize, obj_num: i32) f32 {
    const a = doc.findAnnot(.{ .page_index = page, .obj_num = obj_num }) orelse return 0;
    return @max(0.0, a.rect.y0 - ABOVE_PT);
}
