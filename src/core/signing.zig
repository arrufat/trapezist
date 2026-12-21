//! PAdES baseline certificate signing and verification over OpenSSL (PKCS#12 and PKCS#11).
//! MuPDF's built-in OpenSSL signer uses SHA-1 and omits issuer chains, which validators reject.

const std = @import("std");
const http = @import("http.zig");
const Allocator = std.mem.Allocator;
const mc = @import("mupdf_c");
const ssl = @import("openssl_c");
const mupdf = @import("mupdf.zig");
pub const pkcs11 = @import("signing/pkcs11.zig");
pub const trusted_lists = @import("signing/trusted_lists.zig");
const revocation = @import("signing/revocation.zig");
const signing_tests = @import("signing/tests.zig");

pub const Revocation = revocation.Revocation;
pub const Stored = revocation.Stored;

pub const TestPki = signing_tests.TestPki;
pub const TestNet = signing_tests.TestNet;
pub const verifyDetached = signing_tests.verifyDetached;
pub const trustForTesting = signing_tests.trustForTesting;
pub const testDer = signing_tests.testDer;

pub const available = @hasDecl(ssl, "CMS_sign");

pub const Error = error{
    Unavailable,
    NotPkcs12,
    WrongPassword,
    Unreadable,
    NoKey,
    NoCertificate,
    SigningFailed,
    NotSignature,
    OutOfMemory,
};

pub const StampError = error{ TimestampFailed, OutOfMemory };

/// Result of `signLater`: DER-encoded CMS signature and whether optional TSA timestamping failed.
pub const Later = struct {
    der: []u8,
    timestamp_failed: bool,
};

/// Signs bytes streamed from `source` (`fn next(*Self, []u8) !usize`) using `signer` and optional RFC 3161 TSA `url`.
/// Caller frees `Later.der`.
pub fn signLater(allocator: Allocator, signer: Prepared, online: Online, url: ?[:0]const u8, source: anytype) Error!Later {
    if (comptime !available) return error.Unavailable;
    defer ssl.ERR_clear_error();
    const s = Signer.from(signer);
    var cms: Cms = try .begin(s.cert, s.revocation);
    {
        errdefer cms.abandon();
        var buf: [64 * 1024]u8 = undefined;
        while (true) {
            const n = source.next(&buf) catch return error.SigningFailed;
            if (n == 0) break;
            try cms.write(buf[0..n]);
        }
    }
    var stamp: ?Stamp = if (url) |u| .{ .url = u, .online = online } else null;
    const der = try cms.finish(allocator, if (stamp) |*st| st else null, .sign);
    return .{ .der = der, .timestamp_failed = if (stamp) |st| st.failed else false };
}

pub const Key = if (available) ssl.EVP_PKEY else anyopaque;
pub const X509 = if (available) ssl.X509 else anyopaque;
pub const X509Stack = if (available) ssl.struct_stack_st_X509 else anyopaque;

/// Extra placeholder space beyond a dry-run signature for a timestamp token and its chain.
const spare_room: usize = 16 * 1024;

/// Network context for OCSP, CRL, TSA, and EU Trusted List fetches.
pub const Online = struct {
    io: std.Io,
    fetch: http.Fetch = http.fetch,

    /// Fetches `url` (GET or POST); returns null on network/HTTP errors, propagating only `OutOfMemory`.
    pub fn ask(online: Online, allocator: Allocator, url: []const u8, post: ?Post) error{OutOfMemory}!?[]u8 {
        return online.fetch(online.io, allocator, url, post) catch |e|
            if (e == error.OutOfMemory) error.OutOfMemory else null;
    }
};

pub const Post = http.Post;

/// Cooperative cancellation token for off-thread signing/verification network waits.
pub const Stop = struct {
    io: std.Io,
    event: std.Io.Event = .unset,
    state: std.atomic.Value(State) = .init(.running),

    const State = enum(u8) {
        running,
        held,
        due,
        stopped,
    };

    pub fn init(io: std.Io) Stop {
        return .{ .io = io };
    }

    pub fn set(stop: *Stop) bool {
        var cur = stop.state.load(.acquire);
        while (true) switch (cur) {
            .running => if (stop.state.cmpxchgWeak(.running, .stopped, .acq_rel, .acquire)) |was| {
                cur = was;
            } else {
                stop.event.set(stop.io);
                return true;
            },
            .held => if (stop.state.cmpxchgWeak(.held, .due, .acq_rel, .acquire)) |was| {
                cur = was;
            } else return false,
            .due, .stopped => return false,
        };
    }

    pub fn isSet(stop: *const Stop) bool {
        return stop.state.load(.acquire) == .stopped;
    }

    pub fn hold(stop: *Stop) bool {
        return stop.state.cmpxchgStrong(.running, .held, .acq_rel, .acquire) == null;
    }

    pub fn release(stop: *Stop) void {
        if (stop.state.cmpxchgStrong(.held, .running, .acq_rel, .acquire) == null) return;
        stop.state.store(.stopped, .release);
        stop.event.set(stop.io);
    }

    pub fn run(stop: *Stop, function: anytype, args: std.meta.ArgsTuple(@TypeOf(function))) @typeInfo(@TypeOf(function)).@"fn".return_type.? {
        const Result = @typeInfo(@TypeOf(function)).@"fn".return_type.?;
        const Either = union(enum) { done: Result, stopped: std.Io.Cancelable!void };
        var buf: [2]Either = undefined;
        var select: std.Io.Select(Either) = .init(stop.io, &buf);
        select.concurrent(.done, function, args) catch return @call(.auto, function, args);
        select.concurrent(.stopped, std.Io.Event.wait, .{ &stop.event, stop.io }) catch {};
        switch (select.await() catch unreachable) {
            .done => |r| {
                select.cancelDiscard();
                return r;
            },
            .stopped => return switch (select.cancel().?) {
                .done => |r| r,
                .stopped => unreachable,
            },
        }
    }
};

pub const SignerOptions = struct {
    online: ?Online = null,
};

/// MuPDF signer handle prepared by `Certificate.signer`; release with `releaseSigner`.
pub const Prepared = *mc.pdf_pkcs7_signer;

/// Releases a signer handle returned by `Certificate.signer`.
pub fn releaseSigner(signer: Prepared) void {
    if (comptime !available) return;
    Signer.drop(null, signer);
}

pub const SignerError = Error || error{Revoked};
pub const CardError = Error || pkcs11.Error;

/// Lists end-entity certificates from PKCS#11 `module` (or system default), attaching CA issuers from the same slot.
pub fn cardCertificates(allocator: Allocator, io: std.Io, module: ?[]const u8) CardError![]pkcs11.Found {
    if (comptime !available) return error.Unavailable;
    return cardCertificatesOf(allocator, try pkcs11.load(io, module));
}

fn cardCertificatesOf(allocator: Allocator, module: *pkcs11.Module) CardError![]pkcs11.Found {
    defer ssl.ERR_clear_error();
    const all = try pkcs11.certificates(allocator, module);
    errdefer allocator.free(all);
    var cas: std.ArrayList(pkcs11.Found) = .empty;
    defer {
        for (cas.items) |f| f.deinit(allocator);
        cas.deinit(allocator);
    }
    var n: usize = 0;
    var visited: usize = 0;
    errdefer {
        for (all[0..n]) |f| f.deinit(allocator);
        for (all[visited..]) |f| f.deinit(allocator);
    }
    for (all) |f| {
        visited += 1;
        const x = parseX509(f.der) orelse {
            f.deinit(allocator);
            continue;
        };
        defer ssl.X509_free(x);
        if (ssl.X509_check_ca(x) != 0) {
            cas.append(allocator, f) catch |e| {
                f.deinit(allocator);
                return e;
            };
            continue;
        }
        all[n] = f;
        all[n].for_documents = forDocuments(x);
        n += 1;
    }
    for (all[0..n]) |*f| {
        var issuers: std.ArrayList([]u8) = .empty;
        errdefer {
            for (issuers.items) |d| allocator.free(d);
            issuers.deinit(allocator);
        }
        for (cas.items) |ca| if (ca.slot == f.slot) {
            const der = try allocator.dupe(u8, ca.der);
            issuers.append(allocator, der) catch |e| {
                allocator.free(der);
                return e;
            };
        };
        f.issuers = try issuers.toOwnedSlice(allocator);
    }
    return allocator.realloc(all, n);
}

fn forDocuments(x: *X509) bool {
    return ssl.X509_get_key_usage(x) & ssl.KU_NON_REPUDIATION != 0;
}

/// Extracts subject/issuer/validity metadata from a PKCS#11 certificate; free with `Info.deinit`.
pub fn cardInfo(allocator: Allocator, found: *const pkcs11.Found) Error!Info {
    if (comptime !available) return error.Unavailable;
    const x = parseX509(found.der) orelse return error.NoCertificate;
    defer ssl.X509_free(x);
    return certInfo(allocator, x);
}

/// Formats an RFC 7512 `pkcs11:serial=...;id=...` URI for `found` into `buf`.
pub fn cardUri(found: *const pkcs11.Found, buf: []u8) ?[:0]const u8 {
    var w: std.Io.Writer = .fixed(buf);
    w.print("pkcs11:serial={s};id=", .{found.serial}) catch return null;
    for (found.id) |b| w.print("%{X:0>2}", .{b}) catch return null;
    w.writeByte(0) catch return null;
    return buf[0 .. w.end - 1 :0];
}

fn parseX509(der: []const u8) ?*X509 {
    var p: [*c]const u8 = der.ptr;
    return ssl.d2i_X509(null, &p, std.math.cast(c_long, der.len) orelse return null);
}

fn parseCms(der: []const u8) ?*ssl.CMS_ContentInfo {
    var p: [*c]const u8 = der.ptr;
    return ssl.d2i_CMS_ContentInfo(null, &p, std.math.cast(c_long, der.len) orelse return null);
}

const PrivateKey = union(enum) {
    file: *Key,
    card: *pkcs11.Key,
};

/// Signing certificate paired with a PKCS#12 or PKCS#11 private key; release with `deinit`.
pub const Certificate = struct {
    key: PrivateKey,
    leaf: *X509,
    chain: ?*X509Stack,

    /// Parses a PKCS#12 (`.p12`/`.pfx`) bundle using `password`.
    pub fn open(bytes: []const u8, password: [:0]const u8) Error!Certificate {
        if (comptime !available) return error.Unavailable;
        defer ssl.ERR_clear_error();
        var p: [*c]const u8 = bytes.ptr;
        const p12 = ssl.d2i_PKCS12(null, &p, std.math.cast(c_long, bytes.len) orelse return error.NotPkcs12) orelse return error.NotPkcs12;
        defer ssl.PKCS12_free(p12);

        var pass: ?[*:0]const u8 = password.ptr;
        if (ssl.PKCS12_mac_present(p12) == 1) {
            if (ssl.PKCS12_verify_mac(p12, pass, -1) != 1) {
                if (password.len > 0 or ssl.PKCS12_verify_mac(p12, null, 0) != 1) return error.WrongPassword;
                pass = null;
            }
        }

        var key: ?*Key = null;
        var leaf: ?*X509 = null;
        var chain: ?*X509Stack = null;
        if (ssl.PKCS12_parse(p12, pass, &key, &leaf, &chain) != 1) {
            // Older PKCS#12 exports use RC2/DES, requiring OpenSSL's legacy provider.
            if (!loadLegacy() or ssl.PKCS12_parse(p12, pass, &key, &leaf, &chain) != 1) return error.Unreadable;
        }
        errdefer if (key) |k| ssl.EVP_PKEY_free(k);
        errdefer if (leaf) |l| ssl.X509_free(l);
        errdefer freeChain(chain);
        const k = key orelse return error.NoKey;
        const l = leaf orelse return error.NoCertificate;
        if (chain) |ch| if (stack.num(ch) == 0) {
            freeChain(ch);
            chain = null;
        };
        return .{ .key = .{ .file = k }, .leaf = l, .chain = chain };
    }

    /// Opens a smartcard/token signing key for `found` via PKCS#11, authenticating with `pin` if needed.
    pub fn openCard(io: std.Io, found: *const pkcs11.Found, pin: ?[]const u8) CardError!Certificate {
        if (comptime !available) return error.Unavailable;
        defer ssl.ERR_clear_error();
        const leaf = parseX509(found.der) orelse return error.NoCertificate;
        errdefer ssl.X509_free(leaf);
        const algorithm: pkcs11.Algorithm = switch (ssl.EVP_PKEY_get_base_id(ssl.X509_get0_pubkey(leaf) orelse return error.NoCertificate)) {
            ssl.EVP_PKEY_RSA => .rsa,
            ssl.EVP_PKEY_EC => .ecdsa,
            else => return error.NoKey,
        };
        var chain: ?*X509Stack = null;
        errdefer freeChain(chain);
        for (found.issuers) |der| if (parseX509(der)) |x| try stack.pushNew(&chain, x);
        const key = try pkcs11.Key.open(io, found, algorithm, pin);
        return .{ .key = .{ .card = key }, .leaf = leaf, .chain = chain };
    }

    pub fn deinit(self: Certificate) void {
        if (comptime !available) return;
        switch (self.key) {
            .file => |k| ssl.EVP_PKEY_free(k),
            .card => |k| k.release(),
        }
        ssl.X509_free(self.leaf);
        freeChain(self.chain);
    }

    /// Returns a reference-counted handle sharing the underlying key and X.509 objects.
    pub fn share(self: Certificate) Error!Certificate {
        const chain = if (self.chain) |ch| ssl.X509_chain_up_ref(ch) orelse return error.OutOfMemory else null;
        switch (self.key) {
            .file => |k| _ = ssl.EVP_PKEY_up_ref(k),
            .card => |k| _ = k.keep(),
        }
        _ = ssl.X509_up_ref(self.leaf);
        return .{ .key = self.key, .leaf = self.leaf, .chain = chain };
    }

    /// Extracts subject/issuer/validity metadata from the leaf certificate; free with `Info.deinit`.
    pub fn info(self: Certificate, allocator: Allocator) Error!Info {
        if (comptime !available) return error.Unavailable;
        return certInfo(allocator, self.leaf);
    }

    /// Builds a MuPDF PAdES placeholder signer, optionally querying OCSP/CRL revocation status online; release with `releaseSigner`.
    pub fn signer(self: Certificate, opts: SignerOptions) SignerError!*mc.pdf_pkcs7_signer {
        if (comptime !available) return error.Unavailable;
        const gpa = std.heap.c_allocator;
        const s = try gpa.create(Signer);
        errdefer gpa.destroy(s);
        s.* = .{ .cert = try self.share(), .max_size = 0 };
        errdefer s.cert.deinit();
        if (opts.online) |online| {
            const kept = try revocation.keepRevocation(gpa, online, try trustStore(), &s.cert);
            s.revocation = kept.archive;
            s.revocation_failed = kept.failed;
        }
        errdefer if (s.revocation) |r| gpa.free(r);
        var dry: Cms = try .begin(s.cert, s.revocation);
        const empty = try dry.finish(gpa, null, .dry);
        defer gpa.free(empty);
        s.max_size = empty.len + spare_room;
        return &s.base;
    }
};

/// Returns whether online revocation fetching failed when `signer` was prepared.
pub fn revocationFailed(signer: *mc.pdf_pkcs7_signer) bool {
    if (comptime !available) return false;
    return Signer.from(signer).revocation_failed;
}

fn certInfo(allocator: Allocator, leaf: *X509) Error!Info {
    const subject = ssl.X509_get_subject_name(leaf);
    const issuer = ssl.X509_get_issuer_name(leaf);
    const name = try nameEntry(allocator, subject, ssl.NID_commonName) orelse try allocator.dupeSentinel(u8, "", 0);
    errdefer allocator.free(name);
    const shown = try displayName(allocator, subject, name);
    errdefer allocator.free(shown);
    const issued_by = try nameEntry(allocator, issuer, ssl.NID_commonName) orelse
        try nameEntry(allocator, issuer, ssl.NID_organizationName) orelse
        try allocator.dupeSentinel(u8, "", 0);
    const usage = ssl.X509_get_key_usage(leaf);
    return .{
        .name = name,
        .display_name = shown,
        .issuer = issued_by,
        .not_before = epochSeconds(ssl.X509_get0_notBefore(leaf)),
        .not_after = epochSeconds(ssl.X509_get0_notAfter(leaf)),
        .for_signing = usage & (ssl.KU_DIGITAL_SIGNATURE | ssl.KU_NON_REPUDIATION) != 0,
        .for_documents = forDocuments(leaf),
    };
}

/// X.509 certificate metadata; validity bounds are Unix seconds. Free with `deinit`.
pub const Info = struct {
    name: [:0]u8,
    display_name: [:0]u8,
    issuer: [:0]u8,
    not_before: i64,
    not_after: i64,
    for_signing: bool,
    for_documents: bool,

    pub fn deinit(self: Info, allocator: Allocator) void {
        allocator.free(self.name);
        allocator.free(self.display_name);
        allocator.free(self.issuer);
    }
};

/// Returns whether the detached CMS signature in `der` names `cert`'s leaf certificate (does not verify digest).
pub fn signedBy(der: []const u8, cert: Certificate) bool {
    if (comptime !available) return false;
    defer ssl.ERR_clear_error();
    const cms = parseCms(der) orelse return false;
    defer ssl.CMS_ContentInfo_free(cms);
    const si = firstSignerInfo(cms) orelse return false;
    return ssl.CMS_SignerInfo_cert_cmp(si, cert.leaf) == 0;
}

/// Certificate chain verification status against the trust store.
pub const Trust = enum {
    trusted,
    untrusted,
    self_signed,
    expired,
    not_yet_valid,
    invalid,
};

/// Cryptographic verification result for a detached CMS signature; free with `deinit`.
pub const Check = struct {
    intact: bool,
    trust: Trust,
    signer: ?Info,
    timestamp: ?Timestamp = null,
    revocation: Revocation = .{},

    pub fn revoked(self: Check) bool {
        return self.revocation.status == .revoked;
    }

    pub fn deinit(self: Check, allocator: Allocator) void {
        if (self.signer) |s| s.deinit(allocator);
        if (self.timestamp) |t| allocator.free(t.server);
    }
};

/// Verified RFC 3161 timestamp token attached to a signature; `time` is Unix seconds.
pub const Timestamp = struct {
    time: i64,
    server: [:0]u8,
    holds: bool,
};

/// Verification options: optional DSS `stored` certificates/revocation data and `online` fetcher.
pub const CheckOptions = struct {
    stored: ?*const Stored = null,
    online: ?Online = null,
};

/// Verifies detached CMS signature `der` over byte stream `in` (integrity, chain trust, timestamp, revocation).
pub fn check(allocator: Allocator, fz: *mc.fz_context, der: []const u8, in: *mc.fz_stream, opts: CheckOptions) Error!Check {
    if (comptime !available) return error.Unavailable;
    defer ssl.ERR_clear_error();
    const cms = parseCms(der) orelse return error.NotSignature;
    defer ssl.CMS_ContentInfo_free(cms);

    var reader: StreamBio = .{ .fz = fz, .in = in };
    const bio = try reader.open();
    defer _ = ssl.BIO_free(bio);
    const verified = ssl.CMS_verify(cms, null, null, bio, null, ssl.CMS_BINARY | ssl.CMS_NO_SIGNER_CERT_VERIFY) == 1;
    const intact = verified and !reader.failed;

    const certs = ssl.CMS_get1_certs(cms);
    defer if (certs) |cs| stack.freeX509s(cs);
    const leaf = signerCert(cms, certs) orelse return .{ .intact = intact, .trust = .invalid, .signer = null };
    const info = try certInfo(allocator, leaf);
    errdefer info.deinit(allocator);
    const si = firstSignerInfo(cms).?;
    const stamp = try timestampOf(allocator, si);
    errdefer if (stamp) |t| allocator.free(t.server);
    const at = if (stamp) |t| if (t.holds) t.time else null else null;
    const untrusted = certs orelse try stack.new();
    defer if (certs == null) stack.freeX509s(untrusted);
    if (opts.stored) |st| for (st.certs.items) |x| {
        _ = ssl.X509_up_ref(x);
        stack.push(untrusted, x) catch {};
    };
    const checked = try trustOf(leaf, untrusted, at);
    var trust = checked.trust;
    var chain = checked.chain;
    defer if (chain) |ch| stack.freeX509s(ch);
    if (trust == .untrusted) if (opts.online) |online| {
        if (chain) |ch| if (try trustListed(allocator, fz, online, ch)) {
            stack.freeX509s(ch);
            chain = null;
            const rechecked = try trustOf(leaf, untrusted, at);
            trust = rechecked.trust;
            chain = rechecked.chain;
        };
    };
    const rev: Revocation = if ((trust == .trusted or trust == .expired) and chain != null)
        try revocation.revocationOf(allocator, si, chain.?, at, opts)
    else
        .{};
    return .{ .intact = intact, .trust = trust, .signer = info, .timestamp = stamp, .revocation = rev };
}

fn firstSignerInfo(cms: *ssl.CMS_ContentInfo) ?*ssl.CMS_SignerInfo {
    const infos = ssl.CMS_get0_SignerInfos(cms) orelse return null;
    if (stack.num(infos) < 1) return null;
    return @ptrCast(@alignCast(ssl.OPENSSL_sk_value(@ptrCast(infos), 0) orelse return null));
}

fn octets(s: ?*const ssl.ASN1_STRING) []const u8 {
    const data = ssl.ASN1_STRING_get0_data(s) orelse return &.{};
    const n = if (comptime @hasDecl(ssl, "ASN1_STRING_get_length")) ssl.ASN1_STRING_get_length(s) else ssl.ASN1_STRING_length(s);
    return data[0..@intCast(@max(0, n))];
}

fn signerCert(cms: *ssl.CMS_ContentInfo, certs: ?*X509Stack) ?*X509 {
    const si = firstSignerInfo(cms) orelse return null;
    const cs = certs orelse return null;
    for (0..stack.num(cs)) |i| {
        const x: *X509 = @ptrCast(@alignCast(ssl.OPENSSL_sk_value(@ptrCast(cs), @intCast(i)) orelse continue));
        if (ssl.CMS_SignerInfo_cert_cmp(si, x) == 0) return x;
    }
    return null;
}

const TrustCheck = struct { trust: Trust, chain: ?*X509Stack };

fn trustOf(leaf: *X509, certs: ?*X509Stack, at: ?i64) Error!TrustCheck {
    const ctx = ssl.X509_STORE_CTX_new() orelse return error.OutOfMemory;
    defer ssl.X509_STORE_CTX_free(ctx);
    if (ssl.X509_STORE_CTX_init(ctx, try trustStore(), leaf, certs) != 1) return error.OutOfMemory;
    if (at) |t| ssl.X509_VERIFY_PARAM_set_time(ssl.X509_STORE_CTX_get0_param(ctx), @intCast(t));
    const trust: Trust = if (ssl.X509_verify_cert(ctx) == 1) .trusted else switch (ssl.X509_STORE_CTX_get_error(ctx)) {
        ssl.X509_V_ERR_CERT_HAS_EXPIRED => .expired,
        ssl.X509_V_ERR_CERT_NOT_YET_VALID => .not_yet_valid,
        ssl.X509_V_ERR_DEPTH_ZERO_SELF_SIGNED_CERT => .self_signed,
        ssl.X509_V_ERR_SELF_SIGNED_CERT_IN_CHAIN,
        ssl.X509_V_ERR_UNABLE_TO_GET_ISSUER_CERT,
        ssl.X509_V_ERR_UNABLE_TO_GET_ISSUER_CERT_LOCALLY,
        ssl.X509_V_ERR_UNABLE_TO_VERIFY_LEAF_SIGNATURE,
        => .untrusted,
        else => .invalid,
    };
    return .{ .trust = trust, .chain = ssl.X509_STORE_CTX_get1_chain(ctx) };
}

fn trustListed(allocator: Allocator, fz: *mc.fz_context, online: Online, chain: *X509Stack) Error!bool {
    var any = false;
    for (0..stack.num(chain)) |i| {
        const name = ssl.X509_get_issuer_name(stack.x509(chain, i));
        var pos: c_int = -1;
        while (true) {
            pos = ssl.X509_NAME_get_index_by_NID(name, ssl.NID_countryName, pos);
            if (pos < 0) break;
            const territory = trusted_lists.territoryOf(octets(ssl.X509_NAME_ENTRY_get_data(ssl.X509_NAME_get_entry(name, pos)))) orelse continue;
            any = true;
            try trusted_lists.load(allocator, fz, online, territory, addToTrustStore);
        }
    }
    return any;
}

fn addToTrustStore(pem: []const u8) Error!void {
    try addCerts(try trustStore(), pem);
}

fn addTimestamp(cms: *ssl.CMS_ContentInfo, stamp: Stamp) StampError!void {
    const si = firstSignerInfo(cms) orelse return error.TimestampFailed;
    var imprint: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(octets(ssl.CMS_SignerInfo_get0_signature(si)), &imprint, .{});
    var nonce: u64 = undefined;
    stamp.online.io.random(std.mem.asBytes(&nonce));
    const gpa = std.heap.c_allocator;
    const request = try timestampRequest(gpa, &imprint, nonce);
    defer gpa.free(request);
    const response = try stamp.online.ask(gpa, stamp.url, .{ .body = request, .content_type = "application/timestamp-query" }) orelse return error.TimestampFailed;
    defer gpa.free(response);
    const token = try tokenOf(gpa, response, &imprint, nonce);
    defer gpa.free(token);
    if (ssl.CMS_unsigned_add1_attr_by_NID(si, ssl.NID_id_smime_aa_timeStampToken, ssl.V_ASN1_SEQUENCE, token.ptr, @intCast(token.len)) != 1)
        return error.TimestampFailed;
}

fn timestampRequest(allocator: Allocator, imprint: *const [32]u8, nonce: u64) StampError![]u8 {
    const req = ssl.TS_REQ_new() orelse return error.OutOfMemory;
    defer ssl.TS_REQ_free(req);
    const msg = ssl.TS_MSG_IMPRINT_new() orelse return error.OutOfMemory;
    defer ssl.TS_MSG_IMPRINT_free(msg);
    const algo = ssl.X509_ALGOR_new() orelse return error.OutOfMemory;
    defer ssl.X509_ALGOR_free(algo);
    const n = ssl.ASN1_INTEGER_new() orelse return error.OutOfMemory;
    defer ssl.ASN1_INTEGER_free(n);
    if (ssl.X509_ALGOR_set0(algo, ssl.OBJ_nid2obj(ssl.NID_sha256), ssl.V_ASN1_NULL, null) != 1 or
        ssl.TS_MSG_IMPRINT_set_algo(msg, algo) != 1 or
        ssl.TS_MSG_IMPRINT_set_msg(msg, @constCast(imprint), imprint.len) != 1 or
        ssl.TS_REQ_set_version(req, 1) != 1 or
        ssl.TS_REQ_set_msg_imprint(req, msg) != 1 or
        ssl.ASN1_INTEGER_set_uint64(n, nonce) != 1 or
        ssl.TS_REQ_set_nonce(req, n) != 1 or
        ssl.TS_REQ_set_cert_req(req, 1) != 1) return error.TimestampFailed;
    var out: [*c]u8 = null;
    const len = ssl.i2d_TS_REQ(req, &out);
    return ownDer(allocator, out, len, error.TimestampFailed);
}

fn tokenOf(allocator: Allocator, response: []const u8, imprint: *const [32]u8, nonce: u64) StampError![]u8 {
    var p: [*c]const u8 = response.ptr;
    const resp = ssl.d2i_TS_RESP(null, &p, std.math.cast(c_long, response.len) orelse return error.TimestampFailed) orelse return error.TimestampFailed;
    defer ssl.TS_RESP_free(resp);
    const status = ssl.ASN1_INTEGER_get(ssl.TS_STATUS_INFO_get0_status(ssl.TS_RESP_get_status_info(resp)));
    if (status != 0 and status != 1) return error.TimestampFailed;
    const tst = ssl.TS_RESP_get_tst_info(resp) orelse return error.TimestampFailed;
    if (!std.mem.eql(u8, octets(ssl.TS_MSG_IMPRINT_get_msg(ssl.TS_TST_INFO_get_msg_imprint(tst))), imprint)) return error.TimestampFailed;
    var got: u64 = 0;
    if (ssl.ASN1_INTEGER_get_uint64(&got, ssl.TS_TST_INFO_get_nonce(tst)) != 1 or got != nonce) return error.TimestampFailed;
    var out: [*c]u8 = null;
    const len = ssl.i2d_PKCS7(ssl.TS_RESP_get_token(resp) orelse return error.TimestampFailed, &out);
    return ownDer(allocator, out, len, error.TimestampFailed);
}

fn ownDer(allocator: Allocator, out: [*c]u8, len: c_int, comptime fail: anytype) (error{OutOfMemory} || @TypeOf(fail))![]u8 {
    if (len <= 0) return fail;
    defer ssl.CRYPTO_free(out, null, 0);
    return allocator.dupe(u8, out[0..@intCast(len)]);
}

fn timestampOf(allocator: Allocator, si: *ssl.CMS_SignerInfo) Error!?Timestamp {
    const i = ssl.CMS_unsigned_get_attr_by_NID(si, ssl.NID_id_smime_aa_timeStampToken, -1);
    if (i < 0) return null;
    const value = ssl.X509_ATTRIBUTE_get0_type(ssl.CMS_unsigned_get_attr(si, i), 0) orelse return null;
    if (ssl.ASN1_TYPE_get(value) != ssl.V_ASN1_SEQUENCE) return null;
    const der = octets(value.*.value.sequence);
    var p: [*c]const u8 = der.ptr;
    const token = ssl.d2i_PKCS7(null, &p, std.math.cast(c_long, der.len) orelse return null) orelse return null;
    defer ssl.PKCS7_free(token);
    const tst = ssl.PKCS7_to_TS_TST_INFO(token) orelse return null;
    defer ssl.TS_TST_INFO_free(tst);
    return .{
        .time = epochSeconds(ssl.TS_TST_INFO_get_time(tst)),
        .server = try serverName(allocator, token),
        .holds = try tokenHolds(token, tst, si),
    };
}

fn serverName(allocator: Allocator, token: *ssl.PKCS7) Error![:0]u8 {
    const signers = ssl.PKCS7_get0_signers(token, null, 0);
    defer if (signers) |s| ssl.OPENSSL_sk_free(@ptrCast(s));
    if (signers) |s| if (stack.num(s) > 0) {
        const x: *X509 = @ptrCast(@alignCast(ssl.OPENSSL_sk_value(@ptrCast(s), 0)));
        if (try nameEntry(allocator, ssl.X509_get_subject_name(x), ssl.NID_commonName)) |n| return n;
    };
    return allocator.dupeSentinel(u8, "", 0);
}

fn tokenHolds(token: *ssl.PKCS7, tst: *ssl.TS_TST_INFO, si: *ssl.CMS_SignerInfo) Error!bool {
    var obj: ?*const ssl.ASN1_OBJECT = null;
    ssl.X509_ALGOR_get0(&obj, null, null, ssl.TS_MSG_IMPRINT_get_algo(ssl.TS_TST_INFO_get_msg_imprint(tst)));
    const md = ssl.EVP_get_digestbyobj(obj) orelse return false;
    const value = octets(ssl.CMS_SignerInfo_get0_signature(si));
    var digest: [ssl.EVP_MAX_MD_SIZE]u8 = undefined;
    var len: c_uint = 0;
    if (ssl.EVP_Digest(value.ptr, value.len, &digest, &len, md, null) != 1) return false;

    const store = try trustStore();
    const ctx = ssl.TS_VERIFY_CTX_new() orelse return error.OutOfMemory;
    defer ssl.TS_VERIFY_CTX_free(ctx);
    const imprint: [*]u8 = @ptrCast(ssl.CRYPTO_memdup(&digest, len, null, 0) orelse return error.OutOfMemory);
    const imprint_len: c_long = @intCast(len);
    _ = ssl.X509_STORE_up_ref(store);
    if (comptime @hasDecl(ssl, "TS_VERIFY_CTX_set0_store")) {
        _ = ssl.TS_VERIFY_CTX_set0_store(ctx, store);
        _ = ssl.TS_VERIFY_CTX_set0_imprint(ctx, imprint, imprint_len);
    } else {
        _ = ssl.TS_VERIFY_CTX_set_store(ctx, store);
        _ = ssl.TS_VERIFY_CTX_set_imprint(ctx, imprint, imprint_len);
    }
    _ = ssl.TS_VERIFY_CTX_set_flags(ctx, ssl.TS_VFY_VERSION | ssl.TS_VFY_SIGNATURE | ssl.TS_VFY_IMPRINT);
    return ssl.TS_RESP_verify_token(ctx, token) == 1;
}

var trust_store: std.atomic.Value(?*ssl.X509_STORE) = .init(null);
var stream_method: std.atomic.Value(?*ssl.BIO_METHOD) = .init(null);

/// Process-lifetime trust store holding system roots and fetched EU Trusted List intermediates.
fn trustStore() Error!*ssl.X509_STORE {
    if (trust_store.load(.acquire)) |s| return s;
    const s = ssl.X509_STORE_new() orelse return error.OutOfMemory;
    _ = ssl.X509_STORE_set_default_paths(s);
    _ = ssl.X509_STORE_set_flags(s, ssl.X509_V_FLAG_PARTIAL_CHAIN);
    if (trust_store.cmpxchgStrong(null, s, .acq_rel, .acquire)) |other| {
        ssl.X509_STORE_free(s);
        return other.?;
    }
    return s;
}

fn addCerts(store: *ssl.X509_STORE, pem: []const u8) Error!void {
    const bio = ssl.BIO_new_mem_buf(pem.ptr, std.math.cast(c_int, pem.len) orelse return error.OutOfMemory) orelse return error.OutOfMemory;
    defer _ = ssl.BIO_free(bio);
    while (ssl.PEM_read_bio_X509(bio, null, null, null)) |x| {
        defer ssl.X509_free(x);
        if (ssl.X509_STORE_add_cert(store, x) != 1) {
            if (ssl.ERR_GET_REASON(ssl.ERR_peek_last_error()) == ssl.X509_R_CERT_ALREADY_IN_HASH_TABLE) {
                ssl.ERR_clear_error();
                continue;
            }
            return error.OutOfMemory;
        }
    }
    ssl.ERR_clear_error();
}

const StreamBio = struct {
    fz: *mc.fz_context,
    in: *mc.fz_stream,
    failed: bool = false,

    fn open(self: *StreamBio) Error!*ssl.BIO {
        const bio = ssl.BIO_new(try method()) orelse return error.OutOfMemory;
        ssl.BIO_set_data(bio, self);
        ssl.BIO_set_init(bio, 1);
        return bio;
    }

    fn method() Error!*ssl.BIO_METHOD {
        if (stream_method.load(.acquire)) |m| return m;
        const m = ssl.BIO_meth_new(ssl.BIO_get_new_index() | ssl.BIO_TYPE_SOURCE_SINK, "fz_stream") orelse return error.OutOfMemory;
        _ = ssl.BIO_meth_set_read_ex(m, read);
        if (stream_method.cmpxchgStrong(null, m, .acq_rel, .acquire)) |other| {
            ssl.BIO_meth_free(m);
            return other.?;
        }
        return m;
    }

    fn read(bio: ?*ssl.BIO, buf: [*c]u8, len: usize, got: [*c]usize) callconv(.c) c_int {
        const self: *StreamBio = @ptrCast(@alignCast(ssl.BIO_get_data(bio)));
        got.* = mupdf.call(self.fz, .fz_read, .{ self.in, buf, len }) catch {
            self.failed = true;
            got.* = 0;
            return 0;
        };
        return @intFromBool(got.* > 0);
    }
};

const Cms = struct {
    cms: *ssl.CMS_ContentInfo,
    si: *ssl.CMS_SignerInfo,
    md: *const ssl.EVP_MD,
    hash: *ssl.EVP_MD_CTX,
    cert: Certificate,

    // PAdES places signing time in PDF /M rather than a CMS signingTime attribute.
    const flags = ssl.CMS_DETACHED | ssl.CMS_BINARY | ssl.CMS_PARTIAL | ssl.CMS_NOSMIMECAP | ssl.CMS_CADES;

    fn begin(cert: Certificate, rev: ?[]const u8) Error!Cms {
        errdefer ssl.ERR_clear_error();
        const public = ssl.X509_get0_pubkey(cert.leaf) orelse return error.SigningFailed;
        const cms = ssl.CMS_sign(cert.leaf, public, cert.chain, null, flags) orelse return error.SigningFailed;
        errdefer ssl.CMS_ContentInfo_free(cms);
        const si = firstSignerInfo(cms) orelse return error.SigningFailed;
        if (rev) |r| {
            const obj = revocation.archivalObject() orelse return error.OutOfMemory;
            defer ssl.ASN1_OBJECT_free(obj);
            if (ssl.CMS_signed_add1_attr_by_OBJ(si, obj, ssl.V_ASN1_SEQUENCE, r.ptr, @intCast(r.len)) != 1) return error.SigningFailed;
        }
        var alg: ?*ssl.X509_ALGOR = null;
        ssl.CMS_SignerInfo_get0_algs(si, null, null, &alg, null);
        var obj: ?*const ssl.ASN1_OBJECT = null;
        ssl.X509_ALGOR_get0(&obj, null, null, alg orelse return error.SigningFailed);
        const md = ssl.EVP_get_digestbynid(ssl.OBJ_obj2nid(obj)) orelse return error.SigningFailed;
        const hash = ssl.EVP_MD_CTX_new() orelse return error.OutOfMemory;
        errdefer ssl.EVP_MD_CTX_free(hash);
        if (ssl.EVP_DigestInit_ex(hash, md, null) != 1) return error.SigningFailed;
        return .{ .cms = cms, .si = si, .md = md, .hash = hash, .cert = cert };
    }

    fn write(self: *Cms, bytes: []const u8) Error!void {
        if (bytes.len == 0) return;
        if (ssl.EVP_DigestUpdate(self.hash, bytes.ptr, bytes.len) != 1) return error.SigningFailed;
    }

    const Mode = enum { sign, dry };

    fn finish(self: *Cms, allocator: Allocator, stamp: ?*Stamp, mode: Mode) Error![]u8 {
        defer self.abandon();
        errdefer ssl.ERR_clear_error();
        var digest: [ssl.EVP_MAX_MD_SIZE]u8 = undefined;
        var digest_len: c_uint = 0;
        if (ssl.EVP_DigestFinal_ex(self.hash, &digest, &digest_len) != 1 or
            ssl.CMS_signed_add1_attr_by_NID(self.si, ssl.NID_pkcs9_messageDigest, ssl.V_ASN1_OCTET_STRING, &digest, @intCast(digest_len)) != 1 or
            ssl.CMS_signed_add1_attr_by_NID(self.si, ssl.NID_pkcs9_contentType, ssl.V_ASN1_OBJECT, ssl.OBJ_nid2obj(ssl.NID_pkcs7_data), -1) != 1) return error.SigningFailed;
        const value = switch (mode) {
            .sign => blk: {
                const attrs = try signedAttributes(allocator, self.si);
                defer allocator.free(attrs);
                break :blk try signWith(allocator, self.cert, self.md, attrs);
            },
            .dry => try allocator.alloc(u8, std.math.cast(usize, ssl.EVP_PKEY_get_size(ssl.X509_get0_pubkey(self.cert.leaf))) orelse return error.SigningFailed),
        };
        defer allocator.free(value);
        if (mode == .dry) @memset(value, 0xff);
        const set_ok = if (comptime @hasDecl(ssl, "ASN1_STRING_set1_data"))
            ssl.ASN1_STRING_set1_data(ssl.CMS_SignerInfo_get0_signature(self.si), value.ptr, @intCast(value.len))
        else
            ssl.ASN1_STRING_set(ssl.CMS_SignerInfo_get0_signature(self.si), value.ptr, @intCast(value.len));
        if (set_ok != 1) return error.OutOfMemory;
        if (stamp) |st| addTimestamp(self.cms, st.*) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.TimestampFailed => st.failed = true,
        };
        var out: [*c]u8 = null;
        const n = ssl.i2d_CMS_ContentInfo(self.cms, &out);
        return ownDer(allocator, out, n, error.SigningFailed);
    }

    fn abandon(self: *Cms) void {
        ssl.EVP_MD_CTX_free(self.hash);
        ssl.CMS_ContentInfo_free(self.cms);
    }
};

fn signedAttributes(allocator: Allocator, si: *ssl.CMS_SignerInfo) Error![]u8 {
    const der = revocation.der;
    var parts: std.ArrayList([]u8) = .empty;
    defer {
        for (parts.items) |p| allocator.free(p);
        parts.deinit(allocator);
    }
    var i: c_int = 0;
    while (i < ssl.CMS_signed_get_attr_count(si)) : (i += 1) {
        var out: [*c]u8 = null;
        const n = ssl.i2d_X509_ATTRIBUTE(ssl.CMS_signed_get_attr(si, i), &out);
        try parts.append(allocator, try ownDer(allocator, out, n, error.SigningFailed));
    }
    std.mem.sortUnstable([]u8, parts.items, {}, struct {
        fn lessThan(_: void, a: []u8, b: []u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lessThan);
    const inner = der.total(parts.items);
    var out: std.Io.Writer.Allocating = try .initCapacity(allocator, der.size(inner));
    errdefer out.deinit();
    der.header(&out.writer, der.set, inner) catch return error.OutOfMemory;
    for (parts.items) |p| out.writer.writeAll(p) catch return error.OutOfMemory;
    return out.toOwnedSlice() catch error.OutOfMemory;
}

fn signWith(allocator: Allocator, cert: Certificate, md: *const ssl.EVP_MD, tbs: []const u8) Error![]u8 {
    switch (cert.key) {
        .file => |key| {
            const ctx = ssl.EVP_MD_CTX_new() orelse return error.OutOfMemory;
            defer ssl.EVP_MD_CTX_free(ctx);
            var len: usize = 0;
            if (ssl.EVP_DigestSignInit_ex(ctx, null, ssl.EVP_MD_get0_name(md), null, null, key, null) != 1 or
                ssl.EVP_DigestSign(ctx, null, &len, tbs.ptr, tbs.len) != 1) return error.SigningFailed;
            const sig = try allocator.alloc(u8, len);
            errdefer allocator.free(sig);
            if (ssl.EVP_DigestSign(ctx, sig.ptr, &len, tbs.ptr, tbs.len) != 1) return error.SigningFailed;
            return allocator.realloc(sig, len);
        },
        .card => |key| {
            var digest: [ssl.EVP_MAX_MD_SIZE]u8 = undefined;
            var digest_len: c_uint = 0;
            if (ssl.EVP_Digest(tbs.ptr, tbs.len, &digest, &digest_len, md, null) != 1) return error.SigningFailed;
            const hashed = digest[0..digest_len];
            switch (key.algorithm) {
                .rsa => {
                    const info = try digestInfo(allocator, md, hashed);
                    defer allocator.free(info);
                    return key.sign(allocator, info) catch |e| if (e == error.OutOfMemory) error.OutOfMemory else error.SigningFailed;
                },
                .ecdsa => {
                    const raw = key.sign(allocator, hashed) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else error.SigningFailed;
                    defer allocator.free(raw);
                    return ecdsaDer(allocator, raw);
                },
            }
        },
    }
}

fn digestInfo(allocator: Allocator, md: *const ssl.EVP_MD, digest: []const u8) Error![]u8 {
    const sig = ssl.X509_SIG_new() orelse return error.OutOfMemory;
    defer ssl.X509_SIG_free(sig);
    var alg: ?*ssl.X509_ALGOR = null;
    var value: ?*ssl.ASN1_OCTET_STRING = null;
    ssl.X509_SIG_getm(sig, &alg, &value);
    if (ssl.X509_ALGOR_set0(alg, ssl.OBJ_nid2obj(ssl.EVP_MD_get_type(md)), ssl.V_ASN1_NULL, null) != 1 or
        ssl.ASN1_OCTET_STRING_set(value, digest.ptr, @intCast(digest.len)) != 1) return error.OutOfMemory;
    var out: [*c]u8 = null;
    const n = ssl.i2d_X509_SIG(sig, &out);
    return ownDer(allocator, out, n, error.SigningFailed);
}

fn ecdsaDer(allocator: Allocator, raw: []const u8) Error![]u8 {
    if (raw.len == 0 or raw.len % 2 != 0) return error.SigningFailed;
    const half = raw.len / 2;
    const sig = ssl.ECDSA_SIG_new() orelse return error.OutOfMemory;
    defer ssl.ECDSA_SIG_free(sig);
    const r = ssl.BN_bin2bn(raw.ptr, @intCast(half), null) orelse return error.OutOfMemory;
    const s = ssl.BN_bin2bn(raw[half..].ptr, @intCast(half), null) orelse {
        ssl.BN_free(r);
        return error.OutOfMemory;
    };
    if (ssl.ECDSA_SIG_set0(sig, r, s) != 1) {
        ssl.BN_free(r);
        ssl.BN_free(s);
        return error.SigningFailed;
    }
    var out: [*c]u8 = null;
    const n = ssl.i2d_ECDSA_SIG(sig, &out);
    return ownDer(allocator, out, n, error.SigningFailed);
}

const Stamp = struct {
    url: [:0]const u8,
    online: Online,
    failed: bool = false,
};

const Signer = struct {
    base: mc.pdf_pkcs7_signer = .{
        .keep = keep,
        .drop = drop,
        .get_signing_name = signingName,
        .max_digest_size = maxDigestSize,
        .create_digest = createDigest,
    },
    refs: std.atomic.Value(u32) = .init(1),
    cert: Certificate,
    max_size: usize,
    revocation: ?[]u8 = null,
    revocation_failed: bool = false,

    fn from(base: [*c]mc.pdf_pkcs7_signer) *Signer {
        return @fieldParentPtr("base", @as(*mc.pdf_pkcs7_signer, base));
    }

    fn keep(_: ?*mc.fz_context, base: [*c]mc.pdf_pkcs7_signer) callconv(.c) [*c]mc.pdf_pkcs7_signer {
        if (base == null) return null;
        _ = from(base).refs.fetchAdd(1, .monotonic);
        return base;
    }

    fn drop(_: ?*mc.fz_context, base: [*c]mc.pdf_pkcs7_signer) callconv(.c) void {
        if (base == null) return;
        const s = from(base);
        if (s.refs.fetchSub(1, .acq_rel) != 1) return;
        s.cert.deinit();
        if (s.revocation) |r| std.heap.c_allocator.free(r);
        std.heap.c_allocator.destroy(s);
    }

    fn maxDigestSize(_: ?*mc.fz_context, base: [*c]mc.pdf_pkcs7_signer) callconv(.c) usize {
        return from(base).max_size;
    }

    /// Writes a zero placeholder so MuPDF reserves `max_size` bytes for `signLater`.
    fn createDigest(_: ?*mc.fz_context, _: [*c]mc.pdf_pkcs7_signer, _: ?*mc.fz_stream, digest: [*c]u8, digest_len: usize) callconv(.c) c_int {
        if (digest == null or digest_len == 0) return 0;
        digest[0] = 0;
        return 1;
    }

    /// Allocates fields with `fz_malloc_no_throw`; MuPDF frees each with `fz_free`.
    fn signingName(fz: ?*mc.fz_context, base: [*c]mc.pdf_pkcs7_signer) callconv(.c) [*c]mc.pdf_pkcs7_distinguished_name {
        const ctx = fz.?;
        const raw = mc.fz_malloc_no_throw(ctx, @sizeOf(mc.pdf_pkcs7_distinguished_name)) orelse return null;
        const dn: *mc.pdf_pkcs7_distinguished_name = @ptrCast(@alignCast(raw));
        const subject = ssl.X509_get_subject_name(from(base).cert.leaf);
        dn.* = .{
            .cn = fzNameEntry(ctx, subject, ssl.NID_commonName),
            .o = fzNameEntry(ctx, subject, ssl.NID_organizationName),
            .ou = fzNameEntry(ctx, subject, ssl.NID_organizationalUnitName),
            .email = fzNameEntry(ctx, subject, ssl.NID_pkcs9_emailAddress),
            .c = fzNameEntry(ctx, subject, ssl.NID_countryName),
        };
        return dn;
    }
};

fn nameEntry(allocator: Allocator, name: ?*const ssl.X509_NAME, nid: c_int) Error!?[:0]u8 {
    const utf8 = entryUtf8(name, nid) orelse return null;
    defer ssl.CRYPTO_free(utf8.ptr, null, 0);
    return try allocator.dupeSentinel(u8, utf8, 0);
}

fn displayName(allocator: Allocator, subject: ?*const ssl.X509_NAME, cn: []const u8) Error![:0]u8 {
    const given = try nameEntry(allocator, subject, ssl.NID_givenName);
    defer if (given) |g| allocator.free(g);
    const surname = try nameEntry(allocator, subject, ssl.NID_surname);
    defer if (surname) |s| allocator.free(s);
    if (given) |g| if (surname) |s| if (g.len > 0 and s.len > 0) {
        return std.fmt.allocPrintSentinel(allocator, "{s} {s}", .{ g, s }, 0);
    };
    return allocator.dupeSentinel(u8, withoutIdSuffix(cn), 0);
}

fn withoutIdSuffix(cn: []const u8) []const u8 {
    const sep = std.mem.findLast(u8, cn, " - ") orelse return cn;
    const id = cn[sep + 3 ..];
    if (sep == 0 or id.len < 5 or id.len > 20) return cn;
    var digits = false;
    for (id) |ch| {
        if (!std.ascii.isAlphanumeric(ch)) return cn;
        if (std.ascii.isDigit(ch)) digits = true;
    }
    return if (digits) cn[0..sep] else cn;
}

fn fzNameEntry(fz: *mc.fz_context, name: ?*const ssl.X509_NAME, nid: c_int) [*c]u8 {
    const utf8 = entryUtf8(name, nid) orelse return null;
    defer ssl.CRYPTO_free(utf8.ptr, null, 0);
    const raw = mc.fz_malloc_no_throw(fz, utf8.len + 1) orelse return null;
    const out: [*]u8 = @ptrCast(raw);
    @memcpy(out[0..utf8.len], utf8);
    out[utf8.len] = 0;
    return out;
}

fn entryUtf8(name: ?*const ssl.X509_NAME, nid: c_int) ?[]u8 {
    const i = ssl.X509_NAME_get_index_by_NID(name, nid, -1);
    if (i < 0) return null;
    const data = ssl.X509_NAME_ENTRY_get_data(ssl.X509_NAME_get_entry(name, i));
    var out: [*c]u8 = null;
    const n = ssl.ASN1_STRING_to_UTF8(&out, data);
    if (n < 0) return null;
    return out[0..@intCast(n)];
}

fn epochSeconds(time: ?*const ssl.ASN1_TIME) i64 {
    const t = time orelse return 0;
    const epoch = ssl.ASN1_TIME_set(null, 0) orelse return 0;
    defer ssl.ASN1_TIME_free(epoch);
    var days: c_int = 0;
    var secs: c_int = 0;
    if (ssl.ASN1_TIME_diff(&days, &secs, epoch, t) != 1) return 0;
    return @as(i64, days) * std.time.s_per_day + secs;
}

fn freeChain(chain: ?*X509Stack) void {
    if (chain) |ch| stack.freeX509s(ch);
}

/// Direct `OPENSSL_sk_*` wrappers for OpenSSL `STACK_OF` macros that `translate-c` omits.
const stack = struct {
    pub fn num(s: anytype) usize {
        return @intCast(@max(0, ssl.OPENSSL_sk_num(@ptrCast(s))));
    }

    pub fn freeX509s(s: anytype) void {
        ssl.OPENSSL_sk_pop_free(@ptrCast(s), @ptrCast(&ssl.X509_free));
    }

    pub fn x509(s: anytype, i: usize) *X509 {
        return @ptrCast(@alignCast(ssl.OPENSSL_sk_value(@ptrCast(s), @intCast(i)).?));
    }

    pub fn new() error{OutOfMemory}!*X509Stack {
        return @ptrCast(ssl.OPENSSL_sk_new_null() orelse return error.OutOfMemory);
    }

    pub fn push(s: *X509Stack, x: *X509) error{OutOfMemory}!void {
        if (ssl.OPENSSL_sk_push(@ptrCast(s), x) != 0) return;
        ssl.X509_free(x);
        return error.OutOfMemory;
    }

    pub fn pushNew(s: *?*X509Stack, x: *X509) error{OutOfMemory}!void {
        const st = s.* orelse new() catch {
            ssl.X509_free(x);
            return error.OutOfMemory;
        };
        s.* = st;
        try push(st, x);
    }

    pub fn of(x: *X509) error{OutOfMemory}!*X509Stack {
        const st = try new();
        if (ssl.OPENSSL_sk_push(@ptrCast(st), x) != 0) return st;
        ssl.OPENSSL_sk_free(@ptrCast(st));
        return error.OutOfMemory;
    }
};

const LegacyState = enum(u8) { unloaded, loaded, missing };
var legacy_state: std.atomic.Value(LegacyState) = .init(.unloaded);

fn loadLegacy() bool {
    const state = legacy_state.load(.acquire);
    if (state != .unloaded) return state == .loaded;
    const provider = ssl.OSSL_PROVIDER_try_load(null, "legacy", 1);
    const mine: LegacyState = if (provider != null) .loaded else .missing;
    if (legacy_state.cmpxchgStrong(.unloaded, mine, .acq_rel, .acquire)) |other| {
        if (provider) |p| _ = ssl.OSSL_PROVIDER_unload(p);
        return other == .loaded;
    }
    return mine == .loaded;
}

const _stack = stack;
const _parseX509 = parseX509;
const _parseCms = parseCms;
const _octets = octets;
const _epochSeconds = epochSeconds;
const _ownDer = ownDer;
const _trustStore = trustStore;
const _withoutIdSuffix = withoutIdSuffix;
const _loadLegacy = loadLegacy;
const _cardCertificatesOf = cardCertificatesOf;

/// Internal helpers shared with `signing/revocation.zig` and `signing/tests.zig`.
pub const internal = struct {
    pub const stack = _stack;
    pub const parseX509 = _parseX509;
    pub const parseCms = _parseCms;
    pub const octets = _octets;
    pub const epochSeconds = _epochSeconds;
    pub const ownDer = _ownDer;
    pub const trustStore = _trustStore;
    pub const withoutIdSuffix = _withoutIdSuffix;
    pub const loadLegacy = _loadLegacy;
    pub const cardCertificatesOf = _cardCertificatesOf;
};

test {
    _ = signing_tests;
    _ = trusted_lists;
}
