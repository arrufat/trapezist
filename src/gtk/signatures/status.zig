//! How a certificate signature reads, as Properties and the sidebar show it: who signed,
//! whether it holds and how far it is trusted, and an icon for that
const std = @import("std");
const Document = @import("core").Document;
const signing = @import("core").signing;
const i18n = @import("../i18n.zig");
const ui = @import("../ui.zig");
const tr = i18n.tr;

/// The certificate's name, which the signature proves, over the one it gives, then its
/// field's
pub fn signer(sig: Document.Signature) [*:0]const u8 {
    if (sig.check) |ch| if (ch.signer) |s| if (s.display_name.len > 0) return s.display_name.ptr;
    if (sig.signer) |s| return s.ptr;
    if (sig.field) |f| return f.ptr;
    return tr("Unknown Signer");
}

/// Altered since signing
pub fn broken(sig: Document.Signature) bool {
    return if (sig.check) |ch| !ch.intact else false;
}

/// Whether check `ch` holds, and how far its certificate is trusted
pub fn line(buf: []u8, ch: signing.Check) [:0]const u8 {
    if (!ch.intact) return std.mem.span(tr("Broken: the signed content was altered"));
    const issuer: [*:0]const u8 = if (ch.signer) |s| s.issuer.ptr else "";
    return switch (ch.trust) {
        // Translators: %s is who issued the signer's certificate, as "AC FNMT Usuarios"
        .trusted => i18n.print(buf, tr("Valid, certified by %s"), .{issuer}),
        // Translators: %s is who issued the signer's certificate, as "AC FNMT Usuarios"
        .untrusted => i18n.print(buf, tr("Valid, but %s isn't a trusted authority"), .{issuer}),
        .self_signed => std.mem.span(tr("Valid, but the certificate is self-signed")),
        .expired => std.mem.span(tr("Valid, but the certificate has expired")),
        .not_yet_valid => std.mem.span(tr("Valid, but the certificate isn't valid yet")),
        .invalid => std.mem.span(tr("Valid, but the certificate can't be checked")),
    };
}

/// Each line saying more of `sig`, to `emit(ctx, line, more)`: whether it holds, then, `more`,
/// when, why, with `where` where, and whether the file changed since
pub fn eachLine(sig: Document.Signature, where: bool, ctx: anytype, comptime emit: fn (@TypeOf(ctx), [:0]const u8, bool) void) void {
    var buf: [256]u8 = undefined;
    if (sig.check) |ch| emit(ctx, line(&buf, ch), false);
    var date_buf: [128]u8 = undefined;
    if (sig.date) |d| if (ui.formatDate(d, &date_buf)) |when| emit(ctx, i18n.print(&buf, tr("Signed %s"), .{when.ptr}), true);
    if (sig.reason) |r| emit(ctx, i18n.print(&buf, tr("Reason: %s"), .{r.ptr}), true);
    if (where) if (sig.location) |l| emit(ctx, i18n.print(&buf, tr("Location: %s"), .{l.ptr}), true);
    if (changedLine(sig)) |l| emit(ctx, l, true);
}

/// Whether the file was saved again since, unless broken, where that reads as untouched
pub fn changedLine(sig: Document.Signature) ?[:0]const u8 {
    const changed = sig.changed orelse return null;
    if (!changed and broken(sig)) return null;
    return std.mem.span(if (changed)
        tr("The document was changed after this signature")
    else
        tr("The document is unchanged since this signature"));
}

/// An error for a broken signature, a warning for one not fully trusted or changed
/// since, a check mark for the rest; none if it wasn't checked and isn't changed
pub fn icon(sig: Document.Signature) ?[*:0]const u8 {
    const changed = sig.changed orelse false;
    const ch = sig.check orelse return if (changed) "dialog-warning-symbolic" else null;
    if (!ch.intact) return "dialog-error-symbolic";
    if (ch.trust != .trusted or changed) return "dialog-warning-symbolic";
    return "object-select-symbolic";
}
