//! A certificate signature's text and icon, for Properties and the sidebar
const std = @import("std");
const Document = @import("core").Document;
const signing = @import("core").signing;
const i18n = @import("../i18n.zig");
const ui = @import("../ui.zig");
const tr = i18n.tr;

/// Signer display name, falling back to "Unknown Signer".
pub fn signer(sig: Document.Signature) [*:0]const u8 {
    return if (sig.signerName()) |n| n.ptr else tr("Unknown Signer");
}

/// Primary validity/trust status line for `sig`, or null if unchecked.
pub fn line(buf: []u8, sig: Document.Signature) ?[:0]const u8 {
    const ch = sig.check orelse return null;
    const issuer: [*:0]const u8 = if (ch.signer) |s| s.issuer.ptr else "";
    return switch (sig.verdict()) {
        .unchecked => null,
        .broken => std.mem.span(tr("Broken: the signed content was altered")),
        .revoked => blk: {
            var date_buf: [128]u8 = undefined;
            const when = if (ch.revocation.revoked_at) |t| ui.formatDate(t, &date_buf) else null;
            // Translators: %s is when, as "20 May 2025, 13:02"
            if (when) |w| break :blk i18n.print(buf, tr("Not valid: the certificate was revoked %s"), .{w.ptr});
            break :blk std.mem.span(tr("Not valid: the certificate was revoked"));
        },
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

/// Emit status, timestamp, revocation, reason, optional location, and post-sign change lines via `emit(ctx, line, secondary)`.
pub fn eachLine(sig: Document.Signature, where: bool, ctx: anytype, comptime emit: fn (@TypeOf(ctx), [:0]const u8, bool) void) void {
    var buf: [256]u8 = undefined;
    if (line(&buf, sig)) |l| emit(ctx, l, false);
    var date_buf: [128]u8 = undefined;
    if (sig.date) |d| if (ui.formatDate(d, &date_buf)) |when| emit(ctx, i18n.print(&buf, tr("Signed %s"), .{when.ptr}), true);
    if (sig.check) |ch| if (ch.timestamp) |t| emit(ctx, timestampLine(&buf, t), true);
    if (revocationLine(&buf, sig)) |l| emit(ctx, l, true);
    if (sig.reason) |r| emit(ctx, i18n.print(&buf, tr("Reason: %s"), .{r.ptr}), true);
    if (where) if (sig.location) |l| emit(ctx, i18n.print(&buf, tr("Location: %s"), .{l.ptr}), true);
    if (changedLine(sig)) |l| emit(ctx, l, true);
}

fn timestampLine(buf: []u8, t: signing.Timestamp) [:0]const u8 {
    if (!t.holds) return std.mem.span(tr("Its timestamp can't be trusted"));
    var date_buf: [128]u8 = undefined;
    const when = ui.formatDate(t.time, &date_buf) orelse return std.mem.span(tr("Timestamped"));
    // Translators: %s is when, then the timestamp server's name, as "DigiCert Timestamp 2025"
    if (t.server.len > 0) return i18n.print(buf, tr("Timestamped %s by %s"), .{ when.ptr, t.server.ptr });
    return i18n.print(buf, tr("Timestamped %s"), .{when.ptr});
}

fn revocationLine(buf: []u8, sig: Document.Signature) ?[:0]const u8 {
    return std.mem.span(switch (sig.revocationNote() orelse return null) {
        .revoked_after => blk: {
            var date_buf: [128]u8 = undefined;
            const t = sig.check.?.revocation.revoked_at.?;
            const when = ui.formatDate(t, &date_buf) orelse break :blk tr("The certificate was revoked after this signature");
            // Translators: %s is when, as "20 May 2025, 13:02"
            return i18n.print(buf, tr("The certificate was revoked %s, after this signature"), .{when.ptr});
        },
        .stored => tr("Not revoked when signed; the file keeps its issuer's word, so it can be checked later"),
        .good => tr("Not revoked, as its issuer says"),
        .unknown => tr("Whether the certificate was revoked couldn't be checked"),
        .unchecked => tr("Whether the certificate was revoked wasn't checked"),
    });
}

/// Toast text when a signature was created without revocation status.
pub fn unrevoked() [*:0]const u8 {
    return tr("Signed without the certificate's revocation status, as its issuer couldn't be reached");
}

/// Toast text when a signature was created without a timestamp.
pub fn unstamped() [*:0]const u8 {
    return tr("Signed without a timestamp, as the timestamp server couldn't be reached");
}

/// User-facing error message for a `Document.SignError`.
pub fn signErrorMessage(err: Document.SignError) [:0]const u8 {
    return std.mem.span(switch (err) {
        error.WouldBreakSignatures => tr("This document can only be saved whole, which would break its signatures"),
        error.SaveFailed => tr("Couldn't save the signed copy"),
        error.Revoked => tr("The certificate was revoked by its issuer, so it can't sign"),
        error.SignedAlready, error.SignFailed, error.NotPdf, error.OutOfMemory => tr("Couldn't sign the document"),
    });
}

fn changedLine(sig: Document.Signature) ?[:0]const u8 {
    return std.mem.span(if (sig.changeNote() orelse return null)
        tr("The document was changed after this signature")
    else
        tr("The document is unchanged since this signature"));
}

/// Status icon name for `sig`, or null if unchecked and unchanged.
pub fn icon(sig: Document.Signature) ?[*:0]const u8 {
    return switch (sig.severity()) {
        .none => null,
        .good => "object-select-symbolic",
        .warning => "dialog-warning-symbolic",
        .bad => "dialog-error-symbolic",
    };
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
            switch (sig.verdict()) {
                .unchecked => unchecked_n += 1,
                .broken => broken_n += 1,
                .revoked => revoked_n += 1,
                .trusted => {},
                .untrusted, .self_signed, .expired, .not_yet_valid, .invalid => untrusted_n += 1,
            }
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
