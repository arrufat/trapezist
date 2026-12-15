//! The sidebar's Signatures tab: each certificate signature, whether it holds and how
//! far it is trusted, as Properties says it. Only shown for signed documents; clicking
//! one shows its field.
const Signatures = @This();

const std = @import("std");
const c = @import("c");
const settings = @import("../settings.zig");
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
/// The document listed, for its page labels
doc: ?*Document = null,
/// Checking its file's signatures, on a thread of its own
checking: ?*Checking = null,
/// The signatures as last checked, for Properties; owned
checked: ?Checked = null,

pub const Checked = struct {
    signatures: []Document.Signature,
    /// Issuers were asked online
    online: bool,
};

const Target = struct { page: ?usize, widget: ?i32 };

/// Create the tab in `stack`, hidden until a signed document is shown
pub fn create(allocator: std.mem.Allocator, stack: *c.GtkStack) Signatures {
    const tab = Sidebar.listTab(stack, @tagName(Sidebar.Tab.signatures), tr("Signatures"), "signature-symbolic", c.GTK_SELECTION_SINGLE);
    return .{ .allocator = allocator, .page = tab.page, .list = tab.list };
}

/// Clicks on its rows; once the tab is in place in the sidebar
pub fn connect(self: *Signatures) void {
    ui.connect(self.list, "row-activated", &onRowActivated, self);
    ui.onContextMenu(cast(*c.GtkWidget, self.list), Signatures, self, .{ .show = menuAt, .keyboardPoint = menuPoint });
}

fn menuPoint(self: *Signatures) ?[2]f64 {
    return Sidebar.selectedRowCenter(self.list);
}

fn menuAt(self: *Signatures, x: f64, y: f64) void {
    const r = c.gtk_list_box_get_row_at_y(self.list, @intFromFloat(y)) orelse return;
    const index: usize = @intCast(@max(0, c.gtk_list_box_row_get_index(r)));
    if (index >= self.targets.items.len) return;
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

/// List and check the signatures of `doc`, showing the tab if any; null clears it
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

/// Check the signatures listed against the file at `path`, opened with `password`, and
/// show them checked, telling the window if `opened`; the file is read on a thread of its
/// own, as checking reads all of it
pub fn check(self: *Signatures, io: std.Io, path: [:0]const u8, password: ?[:0]const u8, opened: bool) void {
    self.dropChecking();
    if (self.targets.items.len == 0) return;
    const job = Checking.create(self, io, path, password, opened) catch return;
    const thread = std.Thread.spawn(.{}, Checking.run, .{job}) catch return job.destroy();
    thread.detach();
    self.checking = job;
}

fn dropChecked(self: *Signatures) void {
    const checked = self.checked orelse return;
    Document.freeSignatures(Checking.gpa, checked.signatures);
    self.checked = null;
}

/// No longer waiting on the check under way, which frees itself
fn dropChecking(self: *Signatures) void {
    const job = self.checking orelse return;
    job.owner = null;
    self.checking = null;
}

fn show(self: *Signatures, sigs: []const Document.Signature) void {
    self.targets.clearRetainingCapacity();
    c.gtk_list_box_remove_all(self.list);
    const doc = self.doc orelse return c.gtk_stack_page_set_visible(self.page, 0);
    self.targets.ensureTotalCapacity(self.allocator, sigs.len) catch return c.gtk_stack_page_set_visible(self.page, 0);
    for (sigs) |sig| {
        c.gtk_list_box_append(self.list, row(doc, sig));
        self.targets.appendAssumeCapacity(.{ .page = sig.page, .widget = sig.widget });
    }
    c.gtk_stack_page_set_visible(self.page, @intFromBool(sigs.len > 0));
}

/// The signatures of a file, checked on a thread of its own, shown back on the main one
/// unless no longer wanted
const Checking = struct {
    /// Main thread only; null once not wanted
    owner: ?*Signatures,
    io: std.Io,
    path: [:0]u8,
    password: ?[:0]u8,
    opened: bool,
    /// Check revocation online, as set when it began
    online: bool,
    result: []Document.Signature = &.{},

    const gpa = std.heap.c_allocator;

    fn create(owner: *Signatures, io: std.Io, path: [:0]const u8, password: ?[:0]const u8, opened: bool) !*Checking {
        const job = try gpa.create(Checking);
        errdefer gpa.destroy(job);
        const path_copy = try gpa.dupeSentinel(u8, path, 0);
        errdefer gpa.free(path_copy);
        job.* = .{
            .owner = owner,
            .io = io,
            .path = path_copy,
            .password = if (password) |p| try gpa.dupeSentinel(u8, p, 0) else null,
            .opened = opened,
            .online = settings.current.check_revocation_online,
        };
        return job;
    }

    fn destroy(job: *Checking) void {
        Document.freeSignatures(gpa, job.result);
        gpa.free(job.path);
        if (job.password) |p| {
            std.crypto.secureZero(u8, p);
            gpa.free(p);
        }
        gpa.destroy(job);
    }

    fn run(job: *Checking) void {
        job.result = Document.checkedSignaturesOf(gpa, job.io, job.path, job.password, job.online) catch &.{};
        _ = c.g_idle_add_once(&done, job);
    }

    fn done(data: ?*anyopaque) callconv(.c) void {
        const job = cast(*Checking, data.?);
        defer job.destroy();
        const owner = job.owner orelse return;
        owner.checking = null;
        // As listed but checked; the file read may hold none, as when it changed since
        if (job.result.len != owner.targets.items.len) return;
        owner.show(job.result);
        owner.dropChecked();
        owner.checked = .{ .signatures = job.result, .online = job.online };
        job.result = &.{};
        if (!job.opened) return;
        const sidebar: *Sidebar = @fieldParentPtr("signatures", owner);
        sidebar.signaturesChecked(.of(owner.checked.?.signatures));
    }
};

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
    // Read if not yet, as for a page not shown since opening
    const a = doc.findAnnot(.{ .page_index = page, .obj_num = obj_num }) orelse return 0;
    return @max(0.0, a.rect.y0 - ABOVE_PT);
}
