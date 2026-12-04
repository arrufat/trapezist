//! The Tools menu: each tool asks how, then where, to write a rewritten copy of the PDF,
//! which then opens, as Save As's copy does. The copy is made from the file, so changes
//! not saved yet are saved first.
const Tools = @This();

const std = @import("std");
const c = @import("c");

const Document = @import("../Document.zig");
const Window = @import("../Window.zig");
const dialogs = @import("../dialogs.zig");
const tools = @import("../tools.zig");
const ui = @import("../ui.zig");
const cast = ui.cast;

pub const Kind = enum {
    compress,
    flatten,
    repair,
    protect,
    unprotect,

    /// The copy's name after the file's, and the save dialog's title
    fn suffix(kind: Kind) []const u8 {
        return switch (kind) {
            .compress => "compressed",
            .flatten => "flattened",
            .repair => "repaired",
            .protect => "protected",
            .unprotect => "unlocked",
        };
    }

    fn title(kind: Kind) [*:0]const u8 {
        return switch (kind) {
            .compress => "Save Compressed PDF",
            .flatten => "Save Flattened PDF",
            .repair => "Save Repaired PDF",
            .protect => "Save Protected PDF",
            .unprotect => "Save PDF Without Password",
        };
    }
};

/// The tool chosen, and how it rewrites, while the file to write is chosen
kind: Kind = .compress,
opts: Document.RewriteOptions = .{},
/// The new passwords, which `opts` points to, while protecting
secrets: tools.password.Options = .{},
/// The owner password, asked for to change the password of a PDF that restricts
/// its readers; empty when the file's own password is enough
owner: tools.password.Secret = .{},

fn window(self: *Tools) *Window {
    return @alignCast(@fieldParentPtr("tools", self));
}

/// Whether a tool can run: a PDF read from a file is open
fn ready(self: *Tools) bool {
    const w = self.window();
    _ = w.session.prepareSave() orelse return false;
    return w.session.path != null;
}

fn parent(self: *Tools) *c.GtkWidget {
    return cast(*c.GtkWidget, self.window().window);
}

pub fn compress(self: *Tools) void {
    if (!self.ready()) return;
    const w = self.window();
    tools.compress.show(w.allocator, self.parent(), w.session.dirty, Tools, self, onCompressChosen);
}

fn onCompressChosen(self: *Tools, opts: tools.compress.Options) void {
    self.chooseDest(.compress, .{ .compress = opts });
}

pub fn flatten(self: *Tools) void {
    if (!self.ready()) return;
    const w = self.window();
    tools.flatten.show(w.allocator, self.parent(), w.session.dirty, Tools, self, onFlattenChosen);
}

fn onFlattenChosen(self: *Tools, opts: tools.flatten.Options) void {
    self.chooseDest(.flatten, .{ .bake_annots = opts.annotations, .bake_widgets = opts.form_fields });
}

/// A broken file is read by repairing it, so any rewrite writes it whole
pub fn repair(self: *Tools) void {
    if (!self.ready()) return;
    const w = self.window();
    const doc = w.doc orelse return;
    const path = w.session.path orelse return;
    const broken = doc.needsRepair(path, w.session.password) catch return w.showDocError("Failed to read the PDF");
    tools.repair.show(w.allocator, self.parent(), w.session.dirty, broken, Tools, self, onRepairChosen);
}

fn onRepairChosen(self: *Tools, opts: tools.repair.Options) void {
    self.chooseDest(.repair, .{ .redraw_fields = opts.redraw_fields });
}

pub fn protect(self: *Tools) void {
    if (!self.ready()) return;
    self.unlock(.protect);
}

pub fn removePassword(self: *Tools) void {
    if (!self.ready()) return;
    const doc = self.window().doc orelse return;
    if (!doc.isEncrypted()) return;
    self.unlock(.unprotect);
}

/// Changing how a PDF is protected takes its owner password, when it restricts its
/// readers; then go on to `kind`
fn unlock(self: *Tools, kind: Kind) void {
    const w = self.window();
    self.forget();
    self.kind = kind;
    const doc = w.doc orelse return;
    const path = w.session.path orelse return;
    if (doc.isUnrestricted(path, w.session.password) catch false) return self.unlocked();
    dialogs.promptPassword(self.parent(), "This PDF restricts what readers can do. Enter its owner password to change how it is protected.", Tools, self, onOwnerPassword);
}

fn onOwnerPassword(self: *Tools, pw: [:0]const u8) void {
    const w = self.window();
    const doc = w.doc orelse return;
    const path = w.session.path orelse return;
    if (!(doc.isUnrestricted(path, pw) catch false)) return w.showToast("Incorrect owner password");
    self.owner.set(pw);
    self.unlocked();
}

fn unlocked(self: *Tools) void {
    const w = self.window();
    switch (self.kind) {
        .protect => tools.password.show(w.allocator, self.parent(), w.session.dirty, Tools, self, onProtectChosen),
        .unprotect => self.chooseDest(.unprotect, .{ .encryption = .remove }),
        else => {},
    }
}

fn onProtectChosen(self: *Tools, opts: tools.password.Options) void {
    self.secrets = opts;
    self.chooseDest(.protect, .{ .encryption = .{ .protect = .{
        .user_password = self.secrets.user.slice(),
        .owner_password = self.secrets.owner.slice(),
        .allow = self.secrets.allow,
    } } });
}

/// Wipe the passwords held for a tool
fn forget(self: *Tools) void {
    self.secrets.clear();
    self.owner.clear();
    self.opts.encryption = .keep;
}

/// Ask where to write the copy, named after the file
fn chooseDest(self: *Tools, kind: Kind, opts: Document.RewriteOptions) void {
    const w = self.window();
    self.kind = kind;
    self.opts = opts;
    var name_buf: [256]u8 = undefined;
    const fallback = "document.pdf";
    const name_z: [:0]const u8 = if (w.session.path) |p| blk: {
        const base = std.Io.Dir.path.basename(p);
        const stem = if (std.ascii.endsWithIgnoreCase(base, ".pdf")) base[0 .. base.len - 4] else base;
        break :blk std.mem.printSentinel(&name_buf, "{s}-{s}.pdf", .{ stem, kind.suffix() }, 0) catch fallback;
    } else fallback;
    dialogs.showSaveDialog(cast(*c.GtkWindow, w.window), dialogs.fileDialog(kind.title(), .pdf), name_z.ptr, Tools, self, onDestChosen);
}

fn onDestChosen(self: *Tools, dest: [:0]const u8) void {
    defer self.forget();
    const w = self.window();
    const session = &w.session;
    if (dest.len == 0) return;
    if (session.dirty) {
        session.save();
        if (session.dirty) return;
    }
    // Saving may have reopened it
    const doc = w.doc orelse return;
    const src = session.path orelse return;
    const before = ui.fileSize(src);

    // Written beside the file and then moved over it, as it may be the open one
    var tmp_buf: [4096]u8 = undefined;
    const tmp_path = std.mem.printSentinel(&tmp_buf, "{s}.tpz.tmp", .{dest}, 0) catch {
        w.showToast("Path too long to save");
        return;
    };
    session.watch(null);
    const password = if (self.owner.len > 0) self.owner.slice() else session.password;
    doc.rewrite(src, tmp_path, password, self.opts) catch {
        std.Io.Dir.deleteFileAbsolute(w.io, tmp_path) catch {};
        session.watch(session.path);
        w.showDocError("Failed to write the PDF");
        return;
    };
    std.Io.Dir.renameAbsolute(tmp_path, dest, w.io) catch {
        std.Io.Dir.deleteFileAbsolute(w.io, tmp_path) catch {};
        session.watch(session.path);
        w.showToast("Failed to write the PDF");
        return;
    };

    // It opens with the password just given, or the file's, which a rewrite keeps; copied,
    // as opening forgets the file's
    var reopen: tools.password.Secret = .{};
    defer reopen.clear();
    switch (self.kind) {
        .protect => reopen = self.secrets.user,
        .unprotect => {},
        else => if (password) |p| reopen.set(p),
    }
    session.openUnlocked(dest, if (reopen.len > 0) reopen.slice() else null);
    switch (self.kind) {
        .compress => showSizes(w, before, ui.fileSize(dest)),
        .flatten => w.showToast("Flattened PDF"),
        .repair => w.showToast("Repaired PDF"),
        .protect => w.showToast("Protected PDF"),
        .unprotect => w.showToast("Removed the password"),
    }
}

/// How much smaller compressing made the file
fn showSizes(w: *Window, before: ?u64, after_size: ?u64) void {
    const after = after_size orelse return w.showToast("Compressed PDF");
    const after_text = c.g_format_size(after);
    defer c.g_free(after_text);
    const new_size = std.mem.span(after_text);
    var msg_buf: [128]u8 = undefined;
    const b = before orelse 0;
    const msg = if (after < b) blk: {
        const before_text = c.g_format_size(b);
        defer c.g_free(before_text);
        break :blk std.fmt.bufPrint(&msg_buf, "Compressed from {s} to {s}, {d}% smaller", .{ std.mem.span(before_text), new_size, 100 - after * 100 / b });
    } else if (b > 0)
        std.fmt.bufPrint(&msg_buf, "Compressed PDF is {s}, no smaller", .{new_size})
    else
        std.fmt.bufPrint(&msg_buf, "Compressed to {s}", .{new_size});
    w.showToast(msg catch "Compressed PDF");
}
