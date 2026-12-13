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

/// Its certificate was revoked before it signed, as far as can be told
pub fn revoked(sig: Document.Signature) bool {
    return if (sig.check) |ch| ch.revocation.status == .revoked else false;
}

/// Whether check `ch` holds, and how far its certificate is trusted
pub fn line(buf: []u8, ch: signing.Check) [:0]const u8 {
    if (!ch.intact) return std.mem.span(tr("Broken: the signed content was altered"));
    if (ch.revocation.status == .revoked) {
        var date_buf: [128]u8 = undefined;
        const when = if (ch.revocation.revoked_at) |t| ui.formatDate(t, &date_buf) else null;
        // Translators: %s is when, as "20 May 2025, 13:02"
        if (when) |w| return i18n.print(buf, tr("Not valid: the certificate was revoked %s"), .{w.ptr});
        return std.mem.span(tr("Not valid: the certificate was revoked"));
    }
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
    if (sig.check) |ch| if (ch.timestamp) |t| emit(ctx, timestampLine(&buf, t), true);
    if (sig.check) |ch| if (revocationLine(&buf, ch)) |l| emit(ctx, l, true);
    if (sig.reason) |r| emit(ctx, i18n.print(&buf, tr("Reason: %s"), .{r.ptr}), true);
    if (where) if (sig.location) |l| emit(ctx, i18n.print(&buf, tr("Location: %s"), .{l.ptr}), true);
    if (changedLine(sig)) |l| emit(ctx, l, true);
}

/// When timestamp `t` says the signature was made, and by whom; or that it doesn't hold
fn timestampLine(buf: []u8, t: signing.Timestamp) [:0]const u8 {
    if (!t.holds) return std.mem.span(tr("Its timestamp can't be trusted"));
    var date_buf: [128]u8 = undefined;
    const when = ui.formatDate(t.time, &date_buf) orelse return std.mem.span(tr("Timestamped"));
    // Translators: %s is when, then the timestamp server's name, as "DigiCert Timestamp 2025"
    if (t.server.len > 0) return i18n.print(buf, tr("Timestamped %s by %s"), .{ when.ptr, t.server.ptr });
    return i18n.print(buf, tr("Timestamped %s"), .{when.ptr});
}

/// Whether its certificates were revoked, unless `line` says so or none is trusted
fn revocationLine(buf: []u8, ch: signing.Check) ?[:0]const u8 {
    if (ch.trust != .trusted and ch.trust != .expired) return null;
    const r = ch.revocation;
    return switch (r.status) {
        .revoked => null,
        .good => if (r.revoked_at) |t| blk: {
            var date_buf: [128]u8 = undefined;
            const when = ui.formatDate(t, &date_buf) orelse break :blk std.mem.span(tr("The certificate was revoked after this signature"));
            // Translators: %s is when, as "20 May 2025, 13:02"
            break :blk i18n.print(buf, tr("The certificate was revoked %s, after this signature"), .{when.ptr});
        } else std.mem.span(if (r.stored)
            tr("Not revoked when signed; the file keeps its issuer's word, so it can be checked later")
        else
            tr("Not revoked, as its issuer says")),
        .unknown => std.mem.span(tr("Whether the certificate was revoked couldn't be checked")),
        .unchecked => std.mem.span(tr("Whether the certificate was revoked wasn't checked")),
    };
}

/// For signatures made without revocation status
pub fn unrevoked() [*:0]const u8 {
    return tr("Signed without the certificate's revocation status, as its issuer couldn't be reached");
}

/// For signatures made without the timestamp asked for
pub fn unstamped() [*:0]const u8 {
    return tr("Signed without a timestamp, as the timestamp server couldn't be reached");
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
    if (!ch.intact or ch.revocation.status == .revoked) return "dialog-error-symbolic";
    if (ch.trust != .trusted or changed) return "dialog-warning-symbolic";
    return "object-select-symbolic";
}

/// What a document's signatures say together
pub const Summary = struct {
    verdict: Verdict,
    /// How many give the verdict, and whether there's only one signature
    count: usize,
    one: bool,

    /// Worst first
    pub const Verdict = enum { broken, revoked, unchecked, untrusted, changed, valid };

    pub fn of(sigs: []const Document.Signature) Summary {
        var broken_n: usize = 0;
        var revoked_n: usize = 0;
        var unchecked_n: usize = 0;
        var untrusted_n: usize = 0;
        // Changed after the last signature only if none covers the whole file
        var any_unchanged = false;
        for (sigs) |sig| {
            if (sig.changed != true) any_unchanged = true;
            const ch = sig.check orelse {
                unchecked_n += 1;
                continue;
            };
            if (broken(sig)) broken_n += 1 else if (revoked(sig)) revoked_n += 1 else if (ch.trust != .trusted) untrusted_n += 1;
        }
        const one = sigs.len == 1;
        if (broken_n > 0) return .{ .verdict = .broken, .count = broken_n, .one = one };
        if (revoked_n > 0) return .{ .verdict = .revoked, .count = revoked_n, .one = one };
        if (unchecked_n > 0) return .{ .verdict = .unchecked, .count = unchecked_n, .one = one };
        if (untrusted_n > 0) return .{ .verdict = .untrusted, .count = untrusted_n, .one = one };
        return .{ .verdict = if (any_unchanged) .valid else .changed, .count = sigs.len, .one = one };
    }

    pub fn text(self: Summary, buf: []u8) [:0]const u8 {
        const n: c_int = @intCast(@min(self.count, std.math.maxInt(c_int)));
        return switch (self.verdict) {
            .broken => if (self.one)
                std.mem.span(tr("Signed, but the signature is broken: the document was altered after signing"))
            else
                i18n.print(buf, i18n.trn("Signed, but %d signature is broken: the document was altered after signing", "Signed, but %d signatures are broken: the document was altered after signing", self.count), .{n}),
            .revoked => if (self.one)
                std.mem.span(tr("Signed, but the signer's certificate was revoked"))
            else
                i18n.print(buf, i18n.trn("Signed, but %d signer's certificate was revoked", "Signed, but %d signers' certificates were revoked", self.count), .{n}),
            .unchecked => if (self.one)
                std.mem.span(tr("Signed, but the signature can't be checked"))
            else
                i18n.print(buf, i18n.trn("Signed, but %d signature can't be checked", "Signed, but %d signatures can't be checked", self.count), .{n}),
            .untrusted => if (self.one)
                std.mem.span(tr("Signed, but the signer isn't certified by a trusted authority"))
            else
                i18n.print(buf, i18n.trn("Signed, but %d signer isn't certified by a trusted authority", "Signed, but %d signers aren't certified by a trusted authority", self.count), .{n}),
            .changed => std.mem.span(tr("Signed and valid, but the document was changed after signing")),
            .valid => if (self.one)
                std.mem.span(tr("Signed, and the signature is valid"))
            else
                std.mem.span(tr("Signed, and all signatures are valid")),
        };
    }
};
