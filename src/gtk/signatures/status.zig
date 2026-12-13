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

/// What a document's signatures say together, for a banner on opening it
pub const Summary = struct {
    verdict: Verdict,
    /// Signatures in all, and how many give the verdict
    total: usize,
    count: usize,

    /// The worst first: broken outweighs untrusted, which outweighs changed since
    pub const Verdict = enum { broken, unchecked, untrusted, changed, valid };

    pub fn of(sigs: []const Document.Signature) Summary {
        var broken_n: usize = 0;
        var unchecked_n: usize = 0;
        var untrusted_n: usize = 0;
        // Each signature but the last is followed by a later one's save; the document
        // changed after all of them only if none covers the whole file
        var any_unchanged = false;
        for (sigs) |sig| {
            if (sig.check) |ch| {
                if (!ch.intact) broken_n += 1 else if (ch.trust != .trusted) untrusted_n += 1;
            } else unchecked_n += 1;
            if (sig.changed != true) any_unchanged = true;
        }
        const total = sigs.len;
        if (broken_n > 0) return .{ .verdict = .broken, .total = total, .count = broken_n };
        if (unchecked_n > 0) return .{ .verdict = .unchecked, .total = total, .count = unchecked_n };
        if (untrusted_n > 0) return .{ .verdict = .untrusted, .total = total, .count = untrusted_n };
        if (!any_unchanged) return .{ .verdict = .changed, .total = total, .count = total };
        return .{ .verdict = .valid, .total = total, .count = total };
    }

    pub fn text(self: Summary, buf: []u8) [:0]const u8 {
        const n: c_int = @intCast(@min(self.count, std.math.maxInt(c_int)));
        const one = self.total == 1;
        return switch (self.verdict) {
            .broken => if (one)
                std.mem.span(tr("Signed, but the signature is broken: the document was altered after signing"))
            else
                i18n.print(buf, i18n.trn("Signed, but %d signature is broken: the document was altered after signing", "Signed, but %d signatures are broken: the document was altered after signing", self.count), .{n}),
            .unchecked => if (one)
                std.mem.span(tr("Signed, but the signature can't be checked"))
            else
                i18n.print(buf, i18n.trn("Signed, but %d signature can't be checked", "Signed, but %d signatures can't be checked", self.count), .{n}),
            .untrusted => if (one)
                std.mem.span(tr("Signed, but the signer isn't certified by a trusted authority"))
            else
                i18n.print(buf, i18n.trn("Signed, but %d signer isn't certified by a trusted authority", "Signed, but %d signers aren't certified by a trusted authority", self.count), .{n}),
            .changed => std.mem.span(tr("Signed and valid, but the document was changed after signing")),
            .valid => if (one)
                std.mem.span(tr("Signed, and the signature is valid"))
            else
                std.mem.span(tr("Signed, and all signatures are valid")),
        };
    }
};
