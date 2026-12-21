//! OCSP (RFC 6960) and CRL revocation checking, process-local answer cache, and Adobe's
//! `adbe-revocationInfoArchival` DER encoding/decoding.

const std = @import("std");
const Allocator = std.mem.Allocator;
const ssl = @import("openssl_c");
const signing = @import("../signing.zig");

const available = signing.available;
const Error = signing.Error;
const SignerError = signing.SignerError;
const Online = signing.Online;
const CheckOptions = signing.CheckOptions;
const Certificate = signing.Certificate;
const X509 = signing.X509;
const X509Stack = signing.X509Stack;
const OcspResponse = if (available) ssl.OCSP_BASICRESP else anyopaque;
const Crl = if (available) ssl.X509_CRL else anyopaque;

/// Revocation status for a verified certificate chain; `revoked_at` is Unix seconds when known.
pub const Revocation = struct {
    status: Status = .unchecked,
    revoked_at: ?i64 = null,
    /// True when status came from embedded CMS archival data or PDF `/DSS`.
    stored: bool = false,

    pub const Status = enum {
        good,
        revoked,
        unknown,
        unchecked,
    };
};

/// Validation artifacts (certificates, OCSP responses, CRLs) parsed from a PDF `/DSS` or CMS archival attribute.
pub const Stored = struct {
    certs: std.ArrayList(*X509) = .empty,
    ocsps: std.ArrayList(*OcspResponse) = .empty,
    crls: std.ArrayList(*Crl) = .empty,

    pub const Kind = enum { cert, ocsp, crl };

    /// Parses DER-encoded `der_bytes` of `kind` and appends to the store, silently ignoring unparseable entries.
    pub fn add(self: *Stored, allocator: Allocator, kind: Kind, der_bytes: []const u8) error{OutOfMemory}!void {
        if (comptime !available) return;
        defer ssl.ERR_clear_error();
        switch (kind) {
            .cert => {
                const x = signing.internal.parseX509(der_bytes) orelse return;
                errdefer ssl.X509_free(x);
                try self.certs.append(allocator, x);
            },
            .ocsp => {
                const basic = ocspBasic(der_bytes) orelse return;
                errdefer ssl.OCSP_BASICRESP_free(basic);
                try self.ocsps.append(allocator, basic);
            },
            .crl => {
                const crl = parseCrl(der_bytes) orelse return;
                errdefer ssl.X509_CRL_free(crl);
                try self.crls.append(allocator, crl);
            },
        }
    }

    pub fn deinit(self: *Stored, allocator: Allocator) void {
        if (comptime available) {
            for (self.certs.items) |x| ssl.X509_free(x);
            for (self.ocsps.items) |b| ssl.OCSP_BASICRESP_free(b);
            for (self.crls.items) |crl| ssl.X509_CRL_free(crl);
        }
        self.certs.deinit(allocator);
        self.ocsps.deinit(allocator);
        self.crls.deinit(allocator);
    }

    fn about(self: *const Stored, c: *X509, issuer: *X509) ?Said {
        for (self.ocsps.items) |b| if (ocspSays(b, c, issuer)) |s| return s;
        for (self.crls.items) |crl| if (crlSays(crl, c, issuer)) |s| return s;
        return null;
    }
};

/// `adbe-revocationInfoArchival` signed attribute OID; caller frees.
pub fn archivalObject() ?*ssl.ASN1_OBJECT {
    return ssl.OBJ_txt2obj("1.2.840.113583.1.1.8", 1);
}

pub const Said = struct {
    revoked_at: ?i64,
};

pub const Asked = union(enum) {
    nowhere,
    failed,
    said: struct { said: Said, der: []u8, kind: enum { ocsp, crl } },
};

const Archive = struct {
    ocsps: std.ArrayList([]const u8) = .empty,
    crls: std.ArrayList([]const u8) = .empty,

    fn deinit(self: *Archive, allocator: Allocator) void {
        self.ocsps.deinit(allocator);
        self.crls.deinit(allocator);
    }
};

/// Fetches OCSP/CRL revocation responses for `cert`'s chain and encodes them as `adbe-revocationInfoArchival` DER.
/// Returns `error.Revoked` if any certificate in the chain is revoked.
pub fn keepRevocation(allocator: Allocator, online: Online, store: *ssl.X509_STORE, cert: *Certificate) SignerError!struct { archive: ?[]u8, failed: bool } {
    const stack = signing.internal.stack;
    const chain = try chainOf(store, cert.leaf, cert.chain);
    defer stack.freeX509s(chain);
    try carryIssuers(cert, chain);
    var owned: std.ArrayList([]u8) = .empty;
    defer {
        for (owned.items) |d| allocator.free(d);
        owned.deinit(allocator);
    }
    var answers: Archive = .{};
    defer answers.deinit(allocator);
    var failed = false;
    const pairs = try chainPairs(allocator, chain);
    defer allocator.free(pairs);
    const asked = try allocator.alloc(Error!Asked, pairs.len);
    defer allocator.free(asked);
    askAll(allocator, online, pairs, asked);
    var revoked = false;
    var oom = false;
    for (asked) |a| switch (a catch {
        oom = true;
        continue;
    }) {
        .nowhere => {},
        .failed => failed = true,
        .said => |got| {
            owned.append(allocator, got.der) catch {
                allocator.free(got.der);
                oom = true;
                continue;
            };
            if (got.said.revoked_at != null) revoked = true;
            (if (got.kind == .ocsp) &answers.ocsps else &answers.crls).append(allocator, got.der) catch {
                oom = true;
                continue;
            };
        },
    };
    if (oom) return error.OutOfMemory;
    if (revoked) return error.Revoked;
    if (answers.ocsps.items.len == 0 and answers.crls.items.len == 0) return .{ .archive = null, .failed = failed };
    return .{ .archive = try archiveDer(allocator, answers), .failed = failed };
}

fn carryIssuers(cert: *Certificate, chain: *X509Stack) Error!void {
    const stack = signing.internal.stack;
    const n = stack.num(chain);
    if (n < 2) return;
    const own = cert.chain orelse try stack.new();
    cert.chain = own;
    outer: for (1..n) |i| {
        const x = stack.x509(chain, i);
        for (0..stack.num(own)) |j| if (ssl.X509_cmp(stack.x509(own, j), x) == 0) continue :outer;
        _ = ssl.X509_up_ref(x);
        try stack.push(own, x);
    }
}

fn chainOf(store: *ssl.X509_STORE, leaf: *X509, untrusted: ?*X509Stack) Error!*X509Stack {
    const ctx = ssl.X509_STORE_CTX_new() orelse return error.OutOfMemory;
    defer ssl.X509_STORE_CTX_free(ctx);
    if (ssl.X509_STORE_CTX_init(ctx, store, leaf, untrusted) != 1) return error.OutOfMemory;
    _ = ssl.X509_verify_cert(ctx);
    ssl.ERR_clear_error();
    return ssl.X509_STORE_CTX_get1_chain(ctx) orelse error.OutOfMemory;
}

const Pair = struct { cert: *X509, issuer: *X509 };

fn chainPairs(allocator: Allocator, chain: *X509Stack) error{OutOfMemory}![]Pair {
    const stack = signing.internal.stack;
    const n = stack.num(chain);
    var pairs: std.ArrayList(Pair) = .empty;
    errdefer pairs.deinit(allocator);
    for (0..n -| 1) |i| {
        const c = stack.x509(chain, i);
        if (ssl.X509_check_issued(c, c) == ssl.X509_V_OK) continue;
        try pairs.append(allocator, .{ .cert = c, .issuer = stack.x509(chain, i + 1) });
    }
    return pairs.toOwnedSlice(allocator);
}

fn askAll(allocator: Allocator, online: Online, pairs: []const Pair, out: []Error!Asked) void {
    const Ask = struct {
        fn into(a: Allocator, o: Online, pair: Pair, result: *Error!Asked) void {
            result.* = askIssuer(a, o, pair.cert, pair.issuer);
        }
    };
    @memset(out, .failed);
    var group: std.Io.Group = .init;
    for (pairs, out) |pair, *result| group.async(online.io, Ask.into, .{ allocator, online, pair, result });
    group.await(online.io) catch group.cancel(online.io);
}

/// Evaluates revocation status of `chain` at optional signing time `at` (Unix seconds) using embedded, DSS, and optional online answers.
pub fn revocationOf(allocator: Allocator, si: *ssl.CMS_SignerInfo, chain: *X509Stack, at: ?i64, opts: CheckOptions) Error!Revocation {
    var kept: Stored = .{};
    defer kept.deinit(allocator);
    try archived(allocator, si, &kept);

    const pairs = try chainPairs(allocator, chain);
    defer allocator.free(pairs);
    if (pairs.len == 0) return .{};
    var result: Revocation = .{ .status = .good, .stored = true };
    const said = try allocator.alloc(?Said, pairs.len);
    defer allocator.free(said);
    var missing: std.ArrayList(usize) = .empty;
    defer missing.deinit(allocator);
    var unsure: std.ArrayList(Pair) = .empty;
    defer unsure.deinit(allocator);
    for (pairs, said, 0..) |pair, *s, i| {
        s.* = kept.about(pair.cert, pair.issuer) orelse if (opts.stored) |st| st.about(pair.cert, pair.issuer) else null;
        if (s.* != null) continue;
        try missing.append(allocator, i);
        try unsure.append(allocator, pair);
    }
    if (missing.items.len > 0) result.stored = false;
    if (opts.online) |online| if (missing.items.len > 0) {
        const asked = try allocator.alloc(Error!Asked, unsure.items.len);
        defer allocator.free(asked);
        askAll(allocator, online, unsure.items, asked);
        var failure: ?Error = null;
        for (missing.items, asked) |i, a| switch (a catch |e| {
            failure = e;
            continue;
        }) {
            .nowhere, .failed => {},
            .said => |got| {
                allocator.free(got.der);
                said[i] = got.said;
            },
        };
        if (failure) |e| return e;
    };
    for (said) |maybe| {
        const s = maybe orelse {
            if (result.status == .good) result.status = if (opts.online != null) .unknown else .unchecked;
            continue;
        };
        const when = s.revoked_at orelse continue;
        if (at != null and when > at.?) {
            if (result.status == .good) result.revoked_at = if (result.revoked_at) |r| @min(r, when) else when;
            continue;
        }
        result.status = .revoked;
        result.revoked_at = when;
        break;
    }
    if (result.status != .good and result.status != .revoked) result.stored = false;
    return result;
}

pub const answer_cache = struct {
    const max_age_s = 30 * std.time.s_per_min;
    var lock: std.Io.Mutex = .init;
    var entries: [32]?Entry = @splat(null);

    const Entry = struct { key: Digest, der: []u8, at: i64 };
    const Digest = [std.crypto.hash.sha2.Sha256.digest_length]u8;

    fn key(url: []const u8, c: ?*X509) Digest {
        var h: std.crypto.hash.sha2.Sha256 = .init(.{});
        h.update(url);
        if (c) |x| {
            var md: [ssl.EVP_MAX_MD_SIZE]u8 = undefined;
            var len: c_uint = 0;
            if (ssl.X509_digest(x, ssl.EVP_sha256(), &md, &len) == 1) h.update(md[0..len]);
        }
        return h.finalResult();
    }

    fn now(io: std.Io) i64 {
        return std.Io.Timestamp.now(io, .real).toSeconds();
    }

    fn get(allocator: Allocator, io: std.Io, k: Digest) error{OutOfMemory}!?[]u8 {
        lock.lockUncancelable(io);
        defer lock.unlock(io);
        for (entries) |e| if (e) |entry| if (std.mem.eql(u8, &entry.key, &k) and now(io) - entry.at < max_age_s) {
            return try allocator.dupe(u8, entry.der);
        };
        return null;
    }

    pub fn clear(io: std.Io) void {
        lock.lockUncancelable(io);
        defer lock.unlock(io);
        for (&entries) |*e| if (e.*) |entry| {
            std.heap.c_allocator.free(entry.der);
            e.* = null;
        };
    }

    fn put(io: std.Io, k: Digest, der_bytes: []const u8) void {
        const copy = std.heap.c_allocator.dupe(u8, der_bytes) catch return;
        lock.lockUncancelable(io);
        defer lock.unlock(io);
        var slot: usize = 0;
        for (entries, 0..) |e, i| {
            const entry = e orelse {
                slot = i;
                break;
            };
            if (std.mem.eql(u8, &entry.key, &k)) {
                slot = i;
                break;
            }
            if (entry.at < entries[slot].?.at) slot = i;
        }
        if (entries[slot]) |old| std.heap.c_allocator.free(old.der);
        entries[slot] = .{ .key = k, .der = copy, .at = now(io) };
    }
};

pub fn askIssuer(allocator: Allocator, online: Online, c: *X509, issuer: *X509) Error!Asked {
    var buf: [1024]u8 = undefined;
    var tried = false;
    if (ocspUrl(c, &buf)) |url| {
        tried = true;
        if (try askOcsp(allocator, online, url, c, issuer)) |a| return a;
    }
    if (crlUrl(c, &buf)) |url| {
        tried = true;
        const k = answer_cache.key(url, null);
        const cached = try answer_cache.get(allocator, online.io, k);
        const der_bytes = cached orelse try online.ask(allocator, url, null) orelse return .failed;
        if (parseCrl(der_bytes)) |crl| {
            defer ssl.X509_CRL_free(crl);
            if (crlSays(crl, c, issuer)) |s| {
                if (cached == null) answer_cache.put(online.io, k, der_bytes);
                return .{ .said = .{ .said = s, .der = der_bytes, .kind = .crl } };
            }
        }
        allocator.free(der_bytes);
    }
    return if (tried) .failed else .nowhere;
}

fn askOcsp(allocator: Allocator, online: Online, url: []const u8, c: *X509, issuer: *X509) Error!?Asked {
    const k = answer_cache.key(url, c);
    const cached = try answer_cache.get(allocator, online.io, k);
    const der_bytes = cached orelse try fetchOcsp(allocator, online, url, c, issuer) orelse return null;
    if (ocspBasic(der_bytes)) |basic| {
        defer ssl.OCSP_BASICRESP_free(basic);
        if (ocspSays(basic, c, issuer)) |s| {
            if (cached == null) answer_cache.put(online.io, k, der_bytes);
            return .{ .said = .{ .said = s, .der = der_bytes, .kind = .ocsp } };
        }
    }
    allocator.free(der_bytes);
    return null;
}

fn fetchOcsp(allocator: Allocator, online: Online, url: []const u8, c: *X509, issuer: *X509) Error!?[]u8 {
    const req = ssl.OCSP_REQUEST_new() orelse return error.OutOfMemory;
    defer ssl.OCSP_REQUEST_free(req);
    const id = ssl.OCSP_cert_to_id(null, c, issuer) orelse return error.OutOfMemory;
    if (ssl.OCSP_request_add0_id(req, id) == null) {
        ssl.OCSP_CERTID_free(id);
        return error.OutOfMemory;
    }
    var out: [*c]u8 = null;
    const len = ssl.i2d_OCSP_REQUEST(req, &out);
    const body = signing.internal.ownDer(allocator, out, len, error.OutOfMemory) catch return error.OutOfMemory;
    defer allocator.free(body);
    return online.ask(allocator, url, .{ .body = body, .content_type = "application/ocsp-request" });
}

fn ocspBasic(der_bytes: []const u8) ?*OcspResponse {
    var p: [*c]const u8 = der_bytes.ptr;
    const resp = ssl.d2i_OCSP_RESPONSE(null, &p, std.math.cast(c_long, der_bytes.len) orelse return null) orelse return null;
    defer ssl.OCSP_RESPONSE_free(resp);
    if (ssl.OCSP_response_status(resp) != ssl.OCSP_RESPONSE_STATUS_SUCCESSFUL) return null;
    return ssl.OCSP_response_get1_basic(resp);
}

fn ocspSays(basic: *OcspResponse, c: *X509, issuer: *X509) ?Said {
    for ([_]?*const ssl.EVP_MD{ ssl.EVP_sha1(), ssl.EVP_sha256() }) |md| {
        const id = ssl.OCSP_cert_to_id(md, c, issuer) orelse return null;
        defer ssl.OCSP_CERTID_free(id);
        var status: c_int = 0;
        var reason: c_int = 0;
        var revoked: ?*ssl.ASN1_GENERALIZEDTIME = null;
        if (ssl.OCSP_resp_find_status(basic, id, &status, &reason, &revoked, null, null) != 1) continue;
        if (!ocspSignedFor(basic, issuer)) return null;
        return switch (status) {
            ssl.V_OCSP_CERTSTATUS_GOOD => .{ .revoked_at = null },
            ssl.V_OCSP_CERTSTATUS_REVOKED => .{ .revoked_at = signing.internal.epochSeconds(revoked) },
            else => null,
        };
    }
    return null;
}

fn ocspSignedFor(basic: *ssl.OCSP_BASICRESP, issuer: *X509) bool {
    const stack = signing.internal.stack;
    const extra = stack.of(issuer) catch return false;
    defer ssl.OPENSSL_sk_free(@ptrCast(extra));
    var found: ?*X509 = null;
    if (ssl.OCSP_resp_get0_signer(basic, &found, extra) != 1) return false;
    const responder = found orelse return false;
    const authorized = ssl.X509_cmp(responder, issuer) == 0 or
        (ssl.X509_check_issued(issuer, responder) == ssl.X509_V_OK and
            ssl.X509_verify(responder, ssl.X509_get0_pubkey(issuer)) == 1 and
            ssl.X509_get_extension_flags(responder) & ssl.EXFLAG_XKUSAGE != 0 and
            ssl.X509_get_extended_key_usage(responder) & ssl.XKU_OCSP_SIGN != 0);
    if (!authorized) return false;
    const only = stack.of(responder) catch return false;
    defer ssl.OPENSSL_sk_free(@ptrCast(only));
    defer ssl.ERR_clear_error();
    return ssl.OCSP_basic_verify(basic, only, null, ssl.OCSP_NOVERIFY | ssl.OCSP_NOINTERN) == 1;
}

fn parseCrl(der_bytes: []const u8) ?*Crl {
    var p: [*c]const u8 = der_bytes.ptr;
    return ssl.d2i_X509_CRL(null, &p, std.math.cast(c_long, der_bytes.len) orelse return null);
}

fn crlSays(crl: *Crl, c: *X509, issuer: *X509) ?Said {
    if (ssl.X509_NAME_cmp(ssl.X509_CRL_get_issuer(crl), ssl.X509_get_issuer_name(c)) != 0) return null;
    if (ssl.X509_CRL_verify(crl, ssl.X509_get0_pubkey(issuer)) != 1) {
        ssl.ERR_clear_error();
        return null;
    }
    var entry: ?*ssl.X509_REVOKED = null;
    // Return value 2 means removeFromCRL (taken off hold).
    if (ssl.X509_CRL_get0_by_cert(crl, &entry, c) == 1) return .{ .revoked_at = signing.internal.epochSeconds(ssl.X509_REVOKED_get0_revocationDate(entry)) };
    return .{ .revoked_at = null };
}

fn ocspUrl(c: *X509, buf: []u8) ?[]const u8 {
    const stack = signing.internal.stack;
    const urls = ssl.X509_get1_ocsp(c) orelse return null;
    defer ssl.X509_email_free(urls);
    for (0..stack.num(urls)) |i| {
        const url: [*:0]const u8 = @ptrCast(ssl.OPENSSL_sk_value(@ptrCast(urls), @intCast(i)) orelse continue);
        if (webUrl(std.mem.span(url), buf)) |u| return u;
    }
    return null;
}

fn crlUrl(c: *X509, buf: []u8) ?[]const u8 {
    const stack = signing.internal.stack;
    const points: *ssl.struct_stack_st_DIST_POINT = @ptrCast(ssl.X509_get_ext_d2i(c, ssl.NID_crl_distribution_points, null, null) orelse return null);
    defer ssl.CRL_DIST_POINTS_free(points);
    for (0..stack.num(points)) |i| {
        const dp: *ssl.DIST_POINT = @ptrCast(@alignCast(ssl.OPENSSL_sk_value(@ptrCast(points), @intCast(i)) orelse continue));
        const name = dp.distpoint orelse continue;
        if (name.*.type != 0) continue;
        const names = name.*.name.fullname orelse continue;
        for (0..stack.num(names)) |j| {
            const gn: *ssl.GENERAL_NAME = @ptrCast(@alignCast(ssl.OPENSSL_sk_value(@ptrCast(names), @intCast(j)) orelse continue));
            if (gn.type != ssl.GEN_URI) continue;
            if (webUrl(signing.internal.octets(gn.d.uniformResourceIdentifier), buf)) |u| return u;
        }
    }
    return null;
}

fn webUrl(url: []const u8, buf: []u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, url, "http://") and !std.mem.startsWith(u8, url, "https://")) return null;
    if (url.len > buf.len) return null;
    @memcpy(buf[0..url.len], url);
    return buf[0..url.len];
}

fn archived(allocator: Allocator, si: *ssl.CMS_SignerInfo, answers: *Stored) Error!void {
    const obj = archivalObject() orelse return error.OutOfMemory;
    defer ssl.ASN1_OBJECT_free(obj);
    const i = ssl.CMS_signed_get_attr_by_OBJ(si, obj, -1);
    if (i < 0) return;
    const value = ssl.X509_ATTRIBUTE_get0_type(ssl.CMS_signed_get_attr(si, i), 0) orelse return;
    if (ssl.ASN1_TYPE_get(value) != ssl.V_ASN1_SEQUENCE) return;
    var der_bytes = signing.internal.octets(value.*.value.sequence);
    const archive = der.next(&der_bytes) orelse return;
    if (archive.tag != der.sequence) return;
    var parts = archive.body;
    while (der.next(&parts)) |part| {
        var inside = part.body;
        const list = der.next(&inside) orelse continue;
        if (list.tag != der.sequence) continue;
        var items = list.body;
        while (der.next(&items)) |item| switch (part.tag) {
            der.context(0) => try answers.add(allocator, .crl, item.whole),
            der.context(1) => try answers.add(allocator, .ocsp, item.whole),
            else => {},
        };
    }
}

/// Encodes Adobe's RevocationInfoArchival (SEQUENCE { crl [0] ..., ocsp [1] ... }), which OpenSSL omits.
fn archiveDer(allocator: Allocator, answers: Archive) Error![]u8 {
    const lists = [_]struct { u8, []const []const u8 }{ .{ der.context(0), answers.crls.items }, .{ der.context(1), answers.ocsps.items } };
    var size: usize = 0;
    for (lists) |l| if (l[1].len > 0) {
        size += der.size(der.size(der.total(l[1])));
    };
    var out: std.Io.Writer.Allocating = try .initCapacity(allocator, der.size(size));
    errdefer out.deinit();
    const w = &out.writer;
    der.header(w, der.sequence, size) catch return error.OutOfMemory;
    for (lists) |l| if (l[1].len > 0) {
        const inner = der.total(l[1]);
        der.header(w, l[0], der.size(inner)) catch return error.OutOfMemory;
        der.header(w, der.sequence, inner) catch return error.OutOfMemory;
        for (l[1]) |item| w.writeAll(item) catch return error.OutOfMemory;
    };
    return out.toOwnedSlice() catch error.OutOfMemory;
}

/// Minimal DER TLV encoder/decoder for definite lengths and single-byte tags.
pub const der = struct {
    pub const sequence = 0x30;
    pub const set = 0x31;

    pub fn context(n: u8) u8 {
        return 0xa0 | n;
    }

    pub const Tlv = struct { tag: u8, body: []const u8, whole: []const u8 };

    pub fn next(bytes: *[]const u8) ?Tlv {
        const b = bytes.*;
        if (b.len < 2) return null;
        var len: usize = b[1];
        var head: usize = 2;
        if (len & 0x80 != 0) {
            const n = len & 0x7f;
            if (n == 0 or n > 4 or b.len < 2 + n) return null;
            len = 0;
            for (b[2 .. 2 + n]) |x| len = len << 8 | x;
            head += n;
        }
        if (b.len - head < len) return null;
        bytes.* = b[head + len ..];
        return .{ .tag = b[0], .body = b[head .. head + len], .whole = b[0 .. head + len] };
    }

    pub fn size(len: usize) usize {
        var n: usize = 0;
        var rest = len;
        while (rest > 0) : (rest >>= 8) n += 1;
        return 1 + 1 + (if (len < 0x80) 0 else n) + len;
    }

    pub fn total(items: []const []const u8) usize {
        var n: usize = 0;
        for (items) |i| n += i.len;
        return n;
    }

    pub fn header(w: *std.Io.Writer, tag: u8, len: usize) std.Io.Writer.Error!void {
        try w.writeByte(tag);
        if (len < 0x80) return w.writeByte(@intCast(len));
        var n: u3 = 0;
        var rest = len;
        while (rest > 0) : (rest >>= 8) n += 1;
        try w.writeByte(0x80 | @as(u8, n));
        var i = n;
        while (i > 0) {
            i -= 1;
            try w.writeByte(@truncate(len >> (@as(u6, i) * 8)));
        }
    }
};
