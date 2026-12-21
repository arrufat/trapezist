//! Test PKI, in-process TSA/OCSP/CRL/LOTL mock network, and signing unit tests.

const std = @import("std");
const Allocator = std.mem.Allocator;
const mc = @import("mupdf_c");
const ssl = @import("openssl_c");
const mupdf = @import("../mupdf.zig");
const signing = @import("../signing.zig");
const revocation = @import("revocation.zig");
const pkcs11 = @import("pkcs11.zig");
const trusted_lists = @import("trusted_lists.zig");

const available = signing.available;
const Error = signing.Error;
const Certificate = signing.Certificate;
const Online = signing.Online;
const Post = signing.Post;
const Stop = signing.Stop;
const Check = signing.Check;
const CheckOptions = signing.CheckOptions;
const Trust = signing.Trust;
const Revocation = signing.Revocation;
const Stored = signing.Stored;
const Key = signing.Key;
const X509 = signing.X509;
const X509Stack = signing.X509Stack;
const stack = signing.internal.stack;

pub fn verifyDetached(der: []const u8, data: []const u8) Error!bool {
    if (comptime !available) return error.Unavailable;
    defer ssl.ERR_clear_error();
    const cms = signing.internal.parseCms(der) orelse return false;
    defer ssl.CMS_ContentInfo_free(cms);
    const bio = ssl.BIO_new_mem_buf(data.ptr, std.math.cast(c_int, data.len) orelse return error.OutOfMemory) orelse return error.OutOfMemory;
    defer _ = ssl.BIO_free(bio);
    return ssl.CMS_verify(cms, null, null, bio, null, ssl.CMS_BINARY | ssl.CMS_NO_SIGNER_CERT_VERIFY) == 1;
}

pub fn trustForTesting(x: *X509) Error!void {
    if (ssl.X509_STORE_add_cert(try signing.internal.trustStore(), x) != 1) return error.OutOfMemory;
}

pub fn testDer(x: *X509) ![]u8 {
    var out: [*c]u8 = null;
    const n = ssl.i2d_X509(x, &out);
    return signing.internal.ownDer(std.testing.allocator, out, n, error.TestPkiFailed);
}

pub const TestPki = struct {
    var next_serial: std.atomic.Value(c_long) = .init(1);

    pub fn p12(leaf: Issued, issuers: []const *X509, password: [:0]const u8, nid: c_int, with_key: bool) ![]u8 {
        const ca: *X509Stack = @ptrCast(ssl.OPENSSL_sk_new_null() orelse return error.OutOfMemory);
        defer ssl.OPENSSL_sk_free(@ptrCast(ca));
        for (issuers) |x| _ = ssl.OPENSSL_sk_push(@ptrCast(ca), x);
        const file = ssl.PKCS12_create(password.ptr, "Test", if (with_key) leaf.key else null, leaf.cert, ca, nid, nid, 0, 0, 0) orelse return error.TestPkiFailed;
        defer ssl.PKCS12_free(file);
        var out: [*c]u8 = null;
        const n = ssl.i2d_PKCS12(file, &out);
        return signing.internal.ownDer(std.testing.allocator, out, n, error.TestPkiFailed);
    }

    pub const Issued = struct {
        key: *Key,
        cert: *X509,

        pub fn deinit(self: Issued) void {
            ssl.EVP_PKEY_free(self.key);
            ssl.X509_free(self.cert);
        }
    };

    pub fn issue(cn: [*:0]const u8, issuer: ?Issued, usage: [*:0]const u8, ca: bool) !Issued {
        return issueNamed(cn, &.{}, issuer, usage, ca);
    }

    pub fn issueNamed(cn: [*:0]const u8, entries: []const [2][*:0]const u8, issuer: ?Issued, usage: [*:0]const u8, ca: bool) !Issued {
        return issueKey(ssl.EVP_PKEY_Q_keygen(null, null, "EC", @as([*:0]const u8, "P-256")) orelse return error.TestPkiFailed, cn, entries, issuer, usage, ca);
    }

    pub fn issueRsa(cn: [*:0]const u8, issuer: ?Issued, usage: [*:0]const u8) !Issued {
        return issueKey(ssl.EVP_PKEY_Q_keygen(null, null, "RSA", @as(usize, 2048)) orelse return error.TestPkiFailed, cn, &.{}, issuer, usage, false);
    }

    fn issueKey(key: *Key, cn: [*:0]const u8, entries: []const [2][*:0]const u8, issuer: ?Issued, usage: [*:0]const u8, ca: bool) !Issued {
        errdefer ssl.EVP_PKEY_free(key);
        const x = ssl.X509_new() orelse return error.OutOfMemory;
        errdefer ssl.X509_free(x);
        _ = ssl.X509_set_version(x, ssl.X509_VERSION_3);
        _ = ssl.ASN1_INTEGER_set(ssl.X509_get_serialNumber(x), next_serial.fetchAdd(1, .monotonic));
        _ = ssl.X509_gmtime_adj(ssl.X509_getm_notBefore(x), 0);
        _ = ssl.X509_gmtime_adj(ssl.X509_getm_notAfter(x), std.time.s_per_day);
        _ = ssl.X509_set_pubkey(x, key);
        const name = ssl.X509_NAME_new() orelse return error.OutOfMemory;
        defer ssl.X509_NAME_free(name);
        _ = ssl.X509_NAME_add_entry_by_txt(name, "CN", ssl.MBSTRING_UTF8, cn, -1, -1, 0);
        _ = ssl.X509_NAME_add_entry_by_txt(name, "C", ssl.MBSTRING_UTF8, "ES", -1, -1, 0);
        for (entries) |e| _ = ssl.X509_NAME_add_entry_by_txt(name, e[0], ssl.MBSTRING_UTF8, e[1], -1, -1, 0);
        _ = ssl.X509_set_subject_name(x, name);
        _ = ssl.X509_set_issuer_name(x, if (issuer) |i| ssl.X509_get_subject_name(i.cert) else name);
        try addExt(x, ssl.NID_key_usage, usage);
        if (ca) try addExt(x, ssl.NID_basic_constraints, "critical,CA:TRUE");
        if (ssl.X509_sign(x, if (issuer) |i| i.key else key, ssl.EVP_sha256()) <= 0) return error.TestPkiFailed;
        return .{ .key = key, .cert = x };
    }

    pub fn expire(cert: Issued, issuer: Issued) !void {
        _ = ssl.X509_gmtime_adj(ssl.X509_getm_notBefore(cert.cert), -2 * std.time.s_per_day);
        _ = ssl.X509_gmtime_adj(ssl.X509_getm_notAfter(cert.cert), -std.time.s_per_day);
        try resign(cert, issuer);
    }

    pub fn backdate(cert: Issued, issuer: ?Issued, seconds: c_long) !void {
        _ = ssl.X509_gmtime_adj(ssl.X509_getm_notBefore(cert.cert), -seconds);
        try resign(cert, issuer);
    }

    pub fn forTimestamping(cert: Issued, issuer: ?Issued) !void {
        try addExt(cert.cert, ssl.NID_ext_key_usage, "critical,timeStamping");
        try resign(cert, issuer);
    }

    pub fn forOcsp(cert: Issued, issuer: Issued) !void {
        try addExt(cert.cert, ssl.NID_ext_key_usage, "OCSPSigning");
        try resign(cert, issuer);
    }

    pub fn withIssuerUrls(cert: Issued, issuer: Issued, ocsp: bool, crl: bool) !void {
        if (ocsp) try addExt(cert.cert, ssl.NID_info_access, "OCSP;URI:http://ocsp.test/");
        if (crl) try addExt(cert.cert, ssl.NID_crl_distribution_points, "URI:http://crl.test/ca.crl");
        try resign(cert, issuer);
    }

    pub fn crlOf(issuer: Issued, revoked: []const *X509) ![]u8 {
        const list = ssl.X509_CRL_new() orelse return error.OutOfMemory;
        defer ssl.X509_CRL_free(list);
        _ = ssl.X509_CRL_set_version(list, 1);
        _ = ssl.X509_CRL_set_issuer_name(list, ssl.X509_get_subject_name(issuer.cert));
        const now = ssl.X509_gmtime_adj(null, 0) orelse return error.OutOfMemory;
        defer ssl.ASN1_TIME_free(now);
        const next = ssl.X509_gmtime_adj(null, std.time.s_per_day) orelse return error.OutOfMemory;
        defer ssl.ASN1_TIME_free(next);
        _ = ssl.X509_CRL_set1_lastUpdate(list, now);
        _ = ssl.X509_CRL_set1_nextUpdate(list, next);
        for (revoked) |x| {
            const r = ssl.X509_REVOKED_new() orelse return error.OutOfMemory;
            _ = ssl.X509_REVOKED_set_serialNumber(r, ssl.X509_get_serialNumber(x));
            _ = ssl.X509_REVOKED_set_revocationDate(r, now);
            if (ssl.X509_CRL_add0_revoked(list, r) != 1) {
                ssl.X509_REVOKED_free(r);
                return error.TestPkiFailed;
            }
        }
        _ = ssl.X509_CRL_sort(list);
        if (ssl.X509_CRL_sign(list, issuer.key, ssl.EVP_sha256()) <= 0) return error.TestPkiFailed;
        var out: [*c]u8 = null;
        const n = ssl.i2d_X509_CRL(list, &out);
        return signing.internal.ownDer(std.testing.allocator, out, n, error.TestPkiFailed);
    }

    fn resign(cert: Issued, issuer: ?Issued) !void {
        if (ssl.X509_sign(cert.cert, (issuer orelse cert).key, ssl.EVP_sha256()) <= 0) return error.TestPkiFailed;
    }

    fn addExt(x: *X509, nid: c_int, value: [*:0]const u8) !void {
        const ext = ssl.X509V3_EXT_conf_nid(null, null, nid, value) orelse return error.TestPkiFailed;
        defer ssl.X509_EXTENSION_free(ext);
        if (ssl.X509_add_ext(x, ext, -1) != 1) return error.TestPkiFailed;
    }
};

const TestSigning = struct {
    online: ?Online = null,
    url: ?[:0]const u8 = null,
};

fn testSign(cert: Certificate, opts: TestSigning, data: []const u8, failed: ?*bool) ![]u8 {
    const s = try cert.signer(.{ .online = opts.online });
    defer signing.releaseSigner(s);
    var source: struct {
        rest: []const u8,
        pub fn next(self: *@This(), buf: []u8) error{}!usize {
            const n = @min(buf.len, self.rest.len);
            @memcpy(buf[0..n], self.rest[0..n]);
            self.rest = self.rest[n..];
            return n;
        }
    } = .{ .rest = data };
    const later = try signing.signLater(std.testing.allocator, s, opts.online orelse TestNet.online(), opts.url, &source);
    if (failed) |f| f.* = later.timestamp_failed;
    return later.der;
}

pub const TestNet = struct {
    pub var server: ?TestPki.Issued = null;
    pub var ago: c_long = 0;
    pub var ocsp_signer: ?TestPki.Issued = null;
    pub var revoked: ?*X509 = null;
    pub var revoked_ago: c_long = 0;
    pub var crl: ?[]const u8 = null;
    pub var asked: usize = 0;
    pub var lotl: ?[]const u8 = null;
    pub var list: ?[]const u8 = null;
    pub var lists_fetched: usize = 0;

    pub const list_url = "http://lists.test/li.xml";
    pub const tsa_url = "http://tsa.test/";

    pub fn online() Online {
        return .{ .io = std.testing.io, .fetch = fetch };
    }

    pub fn stamped() TestSigning {
        return .{ .online = online(), .url = tsa_url };
    }

    pub fn reset() void {
        server = null;
        ago = 0;
        ocsp_signer = null;
        revoked = null;
        revoked_ago = 0;
        crl = null;
        asked = 0;
        lotl = null;
        list = null;
        lists_fetched = 0;
        revocation.answer_cache.clear(std.testing.io);
    }

    fn fetch(_: std.Io, allocator: Allocator, url: []const u8, post: ?Post) anyerror![]u8 {
        if (std.mem.eql(u8, url, tsa_url)) return token(allocator, (post orelse return error.HttpFailed).body);
        if (std.mem.startsWith(u8, url, "http://ocsp.test/")) return ocsp(allocator, (post orelse return error.HttpFailed).body);
        if (std.mem.startsWith(u8, url, "http://crl.test/")) return allocator.dupe(u8, crl orelse return error.HttpFailed);
        if (std.mem.eql(u8, url, trusted_lists.lotl_url)) return allocator.dupe(u8, lotl orelse return error.HttpFailed);
        if (std.mem.eql(u8, url, list_url)) {
            lists_fetched += 1;
            return allocator.dupe(u8, list orelse return error.HttpFailed);
        }
        return error.HttpFailed;
    }

    fn down(_: std.Io, _: Allocator, _: []const u8, _: ?Post) anyerror![]u8 {
        return error.ConnectionRefused;
    }

    fn ocsp(allocator: Allocator, request: []const u8) ![]u8 {
        _ = @atomicRmw(usize, &asked, .Add, 1, .monotonic);
        const signer = ocsp_signer orelse return error.HttpFailed;
        var p: [*c]const u8 = request.ptr;
        const req = ssl.d2i_OCSP_REQUEST(null, &p, @intCast(request.len)) orelse return error.TestPkiFailed;
        defer ssl.OCSP_REQUEST_free(req);
        const id = ssl.OCSP_onereq_get0_id(ssl.OCSP_request_onereq_get0(req, 0) orelse return error.TestPkiFailed) orelse return error.TestPkiFailed;
        var serial: ?*ssl.ASN1_INTEGER = null;
        _ = ssl.OCSP_id_get0_info(null, null, null, &serial, id);
        const is_revoked = if (revoked) |r| ssl.ASN1_INTEGER_cmp(serial, ssl.X509_get0_serialNumber(r)) == 0 else false;
        const bs = ssl.OCSP_BASICRESP_new() orelse return error.OutOfMemory;
        defer ssl.OCSP_BASICRESP_free(bs);
        const this = ssl.X509_gmtime_adj(null, 0) orelse return error.OutOfMemory;
        defer ssl.ASN1_TIME_free(this);
        const when = ssl.X509_gmtime_adj(null, -revoked_ago) orelse return error.OutOfMemory;
        defer ssl.ASN1_TIME_free(when);
        if (is_revoked) {
            if (ssl.OCSP_basic_add1_status(bs, id, ssl.V_OCSP_CERTSTATUS_REVOKED, ssl.OCSP_REVOKED_STATUS_KEYCOMPROMISE, when, this, null) == null) return error.TestPkiFailed;
        } else if (ssl.OCSP_basic_add1_status(bs, id, ssl.V_OCSP_CERTSTATUS_GOOD, 0, null, this, null) == null) return error.TestPkiFailed;
        if (ssl.OCSP_basic_sign(bs, signer.cert, signer.key, ssl.EVP_sha256(), null, 0) != 1) return error.TestPkiFailed;
        const resp = ssl.OCSP_response_create(ssl.OCSP_RESPONSE_STATUS_SUCCESSFUL, bs) orelse return error.TestPkiFailed;
        defer ssl.OCSP_RESPONSE_free(resp);
        var out: [*c]u8 = null;
        const n = ssl.i2d_OCSP_RESPONSE(resp, &out);
        return signing.internal.ownDer(allocator, out, n, error.TestPkiFailed);
    }

    fn token(allocator: Allocator, request: []const u8) ![]u8 {
        const signer = server orelse return error.HttpFailed;
        const ctx = ssl.TS_RESP_CTX_new() orelse return error.OutOfMemory;
        defer ssl.TS_RESP_CTX_free(ctx);
        const policy = ssl.OBJ_txt2obj("1.3.6.1.4.1.99999.1", 1) orelse return error.OutOfMemory;
        defer ssl.ASN1_OBJECT_free(policy);
        if (ssl.TS_RESP_CTX_set_signer_cert(ctx, signer.cert) != 1 or
            ssl.TS_RESP_CTX_set_signer_key(ctx, signer.key) != 1 or
            ssl.TS_RESP_CTX_set_def_policy(ctx, policy) != 1 or
            ssl.TS_RESP_CTX_add_md(ctx, ssl.EVP_sha256()) != 1) return error.TestPkiFailed;
        ssl.TS_RESP_CTX_set_time_cb(ctx, &now, null);
        const bio = ssl.BIO_new_mem_buf(request.ptr, @intCast(request.len)) orelse return error.OutOfMemory;
        defer _ = ssl.BIO_free(bio);
        const resp = ssl.TS_RESP_create_response(ctx, bio) orelse return error.TestPkiFailed;
        defer ssl.TS_RESP_free(resp);
        var out: [*c]u8 = null;
        const n = ssl.i2d_TS_RESP(resp, &out);
        return signing.internal.ownDer(allocator, out, n, error.TestPkiFailed);
    }

    fn now(_: ?*ssl.TS_RESP_CTX, _: ?*anyopaque, sec: [*c]c_long, usec: [*c]c_long) callconv(.c) c_int {
        sec.* = @as(c_long, @intCast(nowSeconds())) - ago;
        usec.* = 0;
        return 1;
    }

    fn nowSeconds() i64 {
        return std.Io.Clock.real.now(std.testing.io).toSeconds();
    }
};

const RevocationPki = struct {
    root: TestPki.Issued,
    leaf: TestPki.Issued,

    fn init(root_cn: [*:0]const u8, ocsp: bool, crl: bool) !RevocationPki {
        const root = try TestPki.issue(root_cn, null, "critical,keyCertSign,cRLSign", true);
        errdefer root.deinit();
        try TestPki.backdate(root, null, 3 * std.time.s_per_day);
        const leaf = try TestPki.issue("Test Signer", root, "critical,digitalSignature,nonRepudiation", false);
        errdefer leaf.deinit();
        try TestPki.backdate(leaf, root, 3 * std.time.s_per_day);
        try TestPki.withIssuerUrls(leaf, root, ocsp, crl);
        try trustForTesting(root.cert);
        TestNet.ocsp_signer = root;
        return .{ .root = root, .leaf = leaf };
    }

    fn deinit(self: RevocationPki) void {
        TestNet.reset();
        self.leaf.deinit();
        self.root.deinit();
    }
};

fn checkOver(fz: *mc.fz_context, sig: []const u8, data: []const u8) !Check {
    return checkOverWith(fz, sig, data, .{});
}

fn checkOverWith(fz: *mc.fz_context, sig: []const u8, data: []const u8, opts: CheckOptions) !Check {
    const stm = try mupdf.call(fz, .fz_open_memory, .{ data.ptr, data.len });
    defer mc.fz_drop_stream(fz, stm);
    return signing.check(std.testing.allocator, fz, sig, stm, opts);
}

fn testSignature(leaf: TestPki.Issued, issuers: []const *X509, data: []const u8) ![]u8 {
    return testSignatureWith(leaf, issuers, .{}, data);
}

fn testSignatureWith(leaf: TestPki.Issued, issuers: []const *X509, opts: TestSigning, data: []const u8) ![]u8 {
    const file = try TestPki.p12(leaf, issuers, "secret", 0, true);
    defer std.testing.allocator.free(file);
    const cert = try Certificate.open(file, "secret");
    defer cert.deinit();
    return testSign(cert, opts, data, null);
}

fn testCardSigning(leaf: TestPki.Issued, root: TestPki.Issued, always: bool) !void {
    const alloc = std.testing.allocator;
    const leaf_der = try testDer(leaf.cert);
    defer alloc.free(leaf_der);
    const root_der = try testDer(root.cert);
    defer alloc.free(root_der);
    const card = pkcs11.TestCard.install(leaf.key, leaf_der, root_der);
    pkcs11.TestCard.always = always;

    const found = try signing.internal.cardCertificatesOf(alloc, card);
    defer pkcs11.freeFound(alloc, found);
    try std.testing.expectEqual(1, found.len);
    try std.testing.expectEqualStrings("Test Card", found[0].token);
    try std.testing.expectEqualStrings("42", found[0].serial);
    try std.testing.expectError(error.WrongPin, Certificate.openCard(std.testing.io, &found[0], "0000"));
    const cert = try Certificate.openCard(std.testing.io, &found[0], "1234");
    defer cert.deinit();

    const ctx = mupdf.Ctx.init(std.testing.io, 0) orelse return error.OutOfMemory;
    defer ctx.deinit();
    const data = "signed on a card";
    const sig = try testSign(cert, .{}, data, null);
    defer alloc.free(sig);
    try std.testing.expect(try verifyDetached(sig, data));
    try std.testing.expectEqual(1, pkcs11.TestCard.signed);

    var p: [*c]const u8 = sig.ptr;
    const cms = ssl.d2i_CMS_ContentInfo(null, &p, @intCast(sig.len)) orelse return error.TestUnexpectedResult;
    defer ssl.CMS_ContentInfo_free(cms);
    const certs = ssl.CMS_get1_certs(cms) orelse return error.TestUnexpectedResult;
    defer stack.freeX509s(certs);
    try std.testing.expectEqual(2, stack.num(certs));
}

test "a PKCS#12 file opens with its password, and says whose it is" {
    if (comptime !available) return error.SkipZigTest;
    const leaf = try TestPki.issue("GARCÍA LÓPEZ MARÍA - 12345678Z", null, "critical,digitalSignature,nonRepudiation", false);
    defer leaf.deinit();
    const file = try TestPki.p12(leaf, &.{}, "secret", 0, true);
    defer std.testing.allocator.free(file);

    try std.testing.expectError(error.WrongPassword, Certificate.open(file, "wrong"));
    try std.testing.expectError(error.WrongPassword, Certificate.open(file, ""));
    try std.testing.expectError(error.NotPkcs12, Certificate.open("%PDF-1.7 not a certificate", "secret"));

    const cert = try Certificate.open(file, "secret");
    defer cert.deinit();
    const info = try cert.info(std.testing.allocator);
    defer info.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("GARCÍA LÓPEZ MARÍA - 12345678Z", info.name);
    try std.testing.expectEqualStrings("GARCÍA LÓPEZ MARÍA - 12345678Z", info.issuer);
    try std.testing.expectEqualStrings("GARCÍA LÓPEZ MARÍA", info.display_name);
    try std.testing.expect(info.for_signing);
    try std.testing.expectEqual(std.time.s_per_day, info.not_after - info.not_before);
}

test "a certificate with given name and surnames apart is shown by them" {
    if (comptime !available) return error.SkipZigTest;
    const leaf = try TestPki.issueNamed("GARCÍA LÓPEZ MARÍA - 12345678Z", &.{ .{ "GN", "MARÍA" }, .{ "SN", "GARCÍA LÓPEZ" } }, null, "digitalSignature", false);
    defer leaf.deinit();
    const file = try TestPki.p12(leaf, &.{}, "secret", 0, true);
    defer std.testing.allocator.free(file);
    const cert = try Certificate.open(file, "secret");
    defer cert.deinit();
    const info = try cert.info(std.testing.allocator);
    defer info.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("MARÍA GARCÍA LÓPEZ", info.display_name);
}

test "only an ID ending a common name is left out of what pages show" {
    try std.testing.expectEqualStrings("GARCÍA LÓPEZ MARÍA", signing.internal.withoutIdSuffix("GARCÍA LÓPEZ MARÍA - 12345678Z"));
    try std.testing.expectEqualStrings("Smith - Jones", signing.internal.withoutIdSuffix("Smith - Jones"));
    try std.testing.expectEqualStrings("Acme - R&D 2024", signing.internal.withoutIdSuffix("Acme - R&D 2024"));
    try std.testing.expectEqualStrings("Test Signer", signing.internal.withoutIdSuffix("Test Signer"));
}

test "a PKCS#12 file without a password opens with an empty one" {
    if (comptime !available) return error.SkipZigTest;
    const leaf = try TestPki.issue("Test", null, "digitalSignature", false);
    defer leaf.deinit();
    const file = try TestPki.p12(leaf, &.{}, "", 0, true);
    defer std.testing.allocator.free(file);
    const cert = try Certificate.open(file, "");
    cert.deinit();
}

test "a PKCS#12 file of certificates alone has no key to sign with" {
    if (comptime !available) return error.SkipZigTest;
    const leaf = try TestPki.issue("Test", null, "digitalSignature", false);
    defer leaf.deinit();
    const file = try TestPki.p12(leaf, &.{}, "secret", 0, false);
    defer std.testing.allocator.free(file);
    try std.testing.expectError(error.NoKey, Certificate.open(file, "secret"));
}

test "a certificate only for encryption isn't for signing" {
    if (comptime !available) return error.SkipZigTest;
    const leaf = try TestPki.issue("Test", null, "keyEncipherment", false);
    defer leaf.deinit();
    const file = try TestPki.p12(leaf, &.{}, "secret", 0, true);
    defer std.testing.allocator.free(file);
    const cert = try Certificate.open(file, "secret");
    defer cert.deinit();
    const info = try cert.info(std.testing.allocator);
    defer info.deinit(std.testing.allocator);
    try std.testing.expect(!info.for_signing);
}

test "an older PKCS#12 file, encrypted with RC2, opens through the legacy provider" {
    if (comptime !available) return error.SkipZigTest;
    if (!signing.internal.loadLegacy()) return error.SkipZigTest;
    const leaf = try TestPki.issue("Test", null, "digitalSignature", false);
    defer leaf.deinit();
    const file = TestPki.p12(leaf, &.{}, "secret", ssl.NID_pbe_WithSHA1And40BitRC2_CBC, true) catch return error.SkipZigTest;
    defer std.testing.allocator.free(file);
    const cert = try Certificate.open(file, "secret");
    cert.deinit();
}

test "a timestamp says when a signature was made, so its certificate is judged then" {
    if (comptime !available) return error.SkipZigTest;
    const ctx = mupdf.Ctx.init(std.testing.io, 0) orelse return error.OutOfMemory;
    defer ctx.deinit();
    const fz = mupdf.context(ctx);
    const data = "The parties agree to the terms below.";

    const root = try TestPki.issue("Stamped Root CA", null, "critical,keyCertSign,cRLSign", true);
    defer root.deinit();
    try TestPki.backdate(root, null, 3 * std.time.s_per_day);
    const server = try TestPki.issue("Test Timestamp Server", root, "critical,digitalSignature", false);
    defer server.deinit();
    try TestPki.forTimestamping(server, root);
    const leaf = try TestPki.issue("Test Signer", root, "critical,digitalSignature,nonRepudiation", false);
    defer leaf.deinit();
    try trustForTesting(root.cert);
    TestNet.server = server;
    defer TestNet.server = null;

    const sig = try testSignatureWith(leaf, &.{root.cert}, TestNet.stamped(), data);
    defer std.testing.allocator.free(sig);
    const now = try checkOver(fz, sig, data);
    defer now.deinit(std.testing.allocator);
    try std.testing.expect(now.intact);
    try std.testing.expectEqual(Trust.trusted, now.trust);
    try std.testing.expect(now.timestamp.?.holds);
    try std.testing.expectEqualStrings("Test Timestamp Server", now.timestamp.?.server);

    try TestPki.expire(leaf, root);
    TestNet.ago = 36 * std.time.s_per_hour;
    defer TestNet.ago = 0;
    const earlier = try testSignatureWith(leaf, &.{root.cert}, TestNet.stamped(), data);
    defer std.testing.allocator.free(earlier);
    const then = try checkOver(fz, earlier, data);
    defer then.deinit(std.testing.allocator);
    try std.testing.expect(then.timestamp.?.holds);
    try std.testing.expectEqual(Trust.trusted, then.trust);
    try std.testing.expect(then.timestamp.?.time < TestNet.nowSeconds() - std.time.s_per_day);

    const plain = try testSignature(leaf, &.{root.cert}, data);
    defer std.testing.allocator.free(plain);
    const unstamped = try checkOver(fz, plain, data);
    defer unstamped.deinit(std.testing.allocator);
    try std.testing.expectEqual(null, unstamped.timestamp);
    try std.testing.expectEqual(Trust.expired, unstamped.trust);
}

test "a timestamp from a server not trusted doesn't hold, and the signature is judged now" {
    if (comptime !available) return error.SkipZigTest;
    const ctx = mupdf.Ctx.init(std.testing.io, 0) orelse return error.OutOfMemory;
    defer ctx.deinit();
    const fz = mupdf.context(ctx);
    const data = "The parties agree to the terms below.";

    const server = try TestPki.issue("Unknown Timestamp Server", null, "critical,digitalSignature", false);
    defer server.deinit();
    try TestPki.forTimestamping(server, null);
    const leaf = try TestPki.issue("Test Signer", null, "critical,digitalSignature", false);
    defer leaf.deinit();
    TestNet.server = server;
    defer TestNet.server = null;
    const sig = try testSignatureWith(leaf, &.{}, TestNet.stamped(), data);
    defer std.testing.allocator.free(sig);
    const result = try checkOver(fz, sig, data);
    defer result.deinit(std.testing.allocator);
    try std.testing.expect(result.intact);
    try std.testing.expect(!result.timestamp.?.holds);
    try std.testing.expectEqual(Trust.self_signed, result.trust);
}

test "a signature is made without its timestamp when the server fails, which the signer says" {
    if (comptime !available) return error.SkipZigTest;
    const ctx = mupdf.Ctx.init(std.testing.io, 0) orelse return error.OutOfMemory;
    defer ctx.deinit();
    const fz = mupdf.context(ctx);
    const data = "The parties agree to the terms below.";

    const leaf = try TestPki.issue("Test Signer", null, "critical,digitalSignature", false);
    defer leaf.deinit();
    const file = try TestPki.p12(leaf, &.{}, "secret", 0, true);
    defer std.testing.allocator.free(file);
    const cert = try Certificate.open(file, "secret");
    defer cert.deinit();
    var failed = false;
    const sig = try testSign(cert, .{ .online = .{ .io = std.testing.io, .fetch = TestNet.down }, .url = TestNet.tsa_url }, data, &failed);
    defer std.testing.allocator.free(sig);
    try std.testing.expect(failed);
    const result = try checkOver(fz, sig, data);
    defer result.deinit(std.testing.allocator);
    try std.testing.expect(result.intact);
    try std.testing.expectEqual(null, result.timestamp);
}

test "a signature keeps its issuer's word that its certificate isn't revoked, checked offline" {
    if (comptime !available) return error.SkipZigTest;
    const ctx = mupdf.Ctx.init(std.testing.io, 0) orelse return error.OutOfMemory;
    defer ctx.deinit();
    const fz = mupdf.context(ctx);
    const data = "The parties agree to the terms below.";
    const pki = try RevocationPki.init("Kept Word Root CA", true, false);
    defer pki.deinit();

    const sig = try testSignatureWith(pki.leaf, &.{pki.root.cert}, .{ .online = TestNet.online() }, data);
    defer std.testing.allocator.free(sig);
    try std.testing.expectEqual(1, TestNet.asked);
    const result = try checkOver(fz, sig, data);
    defer result.deinit(std.testing.allocator);
    try std.testing.expect(result.intact);
    try std.testing.expectEqual(Trust.trusted, result.trust);
    try std.testing.expectEqual(Revocation.Status.good, result.revocation.status);
    try std.testing.expect(result.revocation.stored);
    try std.testing.expectEqual(1, TestNet.asked);
}

test "an issuer asked online isn't asked again while its answer is fresh" {
    if (comptime !available) return error.SkipZigTest;
    const ctx = mupdf.Ctx.init(std.testing.io, 0) orelse return error.OutOfMemory;
    defer ctx.deinit();
    const fz = mupdf.context(ctx);
    const data = "The parties agree to the terms below.";
    const pki = try RevocationPki.init("Asked Once Root CA", true, false);
    defer pki.deinit();

    const sig = try testSignature(pki.leaf, &.{pki.root.cert}, data);
    defer std.testing.allocator.free(sig);
    for (0..2) |_| {
        const result = try checkOverWith(fz, sig, data, .{ .online = TestNet.online() });
        defer result.deinit(std.testing.allocator);
        try std.testing.expectEqual(Revocation.Status.good, result.revocation.status);
    }
    try std.testing.expectEqual(1, TestNet.asked);
}

test "a certificate its issuer says was revoked doesn't sign" {
    if (comptime !available) return error.SkipZigTest;
    const ctx = mupdf.Ctx.init(std.testing.io, 0) orelse return error.OutOfMemory;
    defer ctx.deinit();
    const pki = try RevocationPki.init("Revoked Signer Root CA", true, false);
    defer pki.deinit();
    TestNet.revoked = pki.leaf.cert;
    try std.testing.expectError(error.Revoked, testSignatureWith(pki.leaf, &.{pki.root.cert}, .{ .online = TestNet.online() }, "Terms."));
}

test "a signature keeping no word is checked online if asked, and said revoked" {
    if (comptime !available) return error.SkipZigTest;
    const ctx = mupdf.Ctx.init(std.testing.io, 0) orelse return error.OutOfMemory;
    defer ctx.deinit();
    const fz = mupdf.context(ctx);
    const data = "The parties agree to the terms below.";
    const pki = try RevocationPki.init("Online Check Root CA", true, false);
    defer pki.deinit();

    const sig = try testSignature(pki.leaf, &.{pki.root.cert}, data);
    defer std.testing.allocator.free(sig);
    const offline = try checkOver(fz, sig, data);
    defer offline.deinit(std.testing.allocator);
    try std.testing.expectEqual(Revocation.Status.unchecked, offline.revocation.status);

    TestNet.revoked = pki.leaf.cert;
    const online = try checkOverWith(fz, sig, data, .{ .online = TestNet.online() });
    defer online.deinit(std.testing.allocator);
    try std.testing.expectEqual(Revocation.Status.revoked, online.revocation.status);
    try std.testing.expect(online.revocation.revoked_at != null);
    try std.testing.expect(!online.revocation.stored);
}

test "a certificate revoked after a timestamp holds the signature made before" {
    if (comptime !available) return error.SkipZigTest;
    const ctx = mupdf.Ctx.init(std.testing.io, 0) orelse return error.OutOfMemory;
    defer ctx.deinit();
    const fz = mupdf.context(ctx);
    const data = "The parties agree to the terms below.";
    const pki = try RevocationPki.init("Revoked Later Root CA", true, false);
    defer pki.deinit();
    const server = try TestPki.issue("Test Timestamp Server", pki.root, "critical,digitalSignature", false);
    defer server.deinit();
    try TestPki.backdate(server, pki.root, 3 * std.time.s_per_day);
    try TestPki.forTimestamping(server, pki.root);
    TestNet.server = server;
    TestNet.ago = 2 * std.time.s_per_hour;

    TestNet.ocsp_signer = null;
    const sig = try testSignatureWith(pki.leaf, &.{pki.root.cert}, TestNet.stamped(), data);
    defer std.testing.allocator.free(sig);
    TestNet.ocsp_signer = pki.root;
    TestNet.revoked = pki.leaf.cert;
    const result = try checkOverWith(fz, sig, data, .{ .online = TestNet.online() });
    defer result.deinit(std.testing.allocator);
    try std.testing.expect(result.timestamp.?.holds);
    try std.testing.expectEqual(Revocation.Status.good, result.revocation.status);
    try std.testing.expect(result.revocation.revoked_at != null);
}

test "a CRL says a certificate was revoked where there's no OCSP" {
    if (comptime !available) return error.SkipZigTest;
    const ctx = mupdf.Ctx.init(std.testing.io, 0) orelse return error.OutOfMemory;
    defer ctx.deinit();
    const fz = mupdf.context(ctx);
    const data = "The parties agree to the terms below.";
    const pki = try RevocationPki.init("CRL Root CA", false, true);
    defer pki.deinit();
    const list = try TestPki.crlOf(pki.root, &.{pki.leaf.cert});
    defer std.testing.allocator.free(list);

    const sig = try testSignature(pki.leaf, &.{pki.root.cert}, data);
    defer std.testing.allocator.free(sig);
    TestNet.crl = list;
    const result = try checkOverWith(fz, sig, data, .{ .online = TestNet.online() });
    defer result.deinit(std.testing.allocator);
    try std.testing.expectEqual(Revocation.Status.revoked, result.revocation.status);
    try std.testing.expectEqual(0, TestNet.asked);
}

test "answers the file keeps apart, as its DSS, are checked offline" {
    if (comptime !available) return error.SkipZigTest;
    const ctx = mupdf.Ctx.init(std.testing.io, 0) orelse return error.OutOfMemory;
    defer ctx.deinit();
    const fz = mupdf.context(ctx);
    const data = "The parties agree to the terms below.";
    const pki = try RevocationPki.init("DSS Root CA", true, false);
    defer pki.deinit();

    const sig = try testSignature(pki.leaf, &.{pki.root.cert}, data);
    defer std.testing.allocator.free(sig);
    const answer = switch (try revocation.askIssuer(std.testing.allocator, TestNet.online(), pki.leaf.cert, pki.root.cert)) {
        .said => |a| a.der,
        else => return error.TestUnexpectedResult,
    };
    defer std.testing.allocator.free(answer);
    var stored: Stored = .{};
    defer stored.deinit(std.testing.allocator);
    try stored.add(std.testing.allocator, .ocsp, answer);
    const result = try checkOverWith(fz, sig, data, .{ .stored = &stored });
    defer result.deinit(std.testing.allocator);
    try std.testing.expectEqual(Revocation.Status.good, result.revocation.status);
    try std.testing.expect(result.revocation.stored);
}

test "an issuer's word is taken only from it, or from a responder it named for OCSP" {
    if (comptime !available) return error.SkipZigTest;
    const pki = try RevocationPki.init("Responder Root CA", true, false);
    defer pki.deinit();
    const stranger = try TestPki.issue("Stranger", null, "critical,digitalSignature", false);
    defer stranger.deinit();
    const named = try TestPki.issue("Root's OCSP Responder", pki.root, "critical,digitalSignature", false);
    defer named.deinit();
    try TestPki.forOcsp(named, pki.root);
    const unnamed = try TestPki.issue("Root's Other Certificate", pki.root, "critical,digitalSignature", false);
    defer unnamed.deinit();

    for ([_]struct { TestPki.Issued, bool }{ .{ stranger, false }, .{ named, true }, .{ unnamed, false } }) |case| {
        TestNet.ocsp_signer = case[0];
        revocation.answer_cache.clear(std.testing.io);
        const asked = try revocation.askIssuer(std.testing.allocator, TestNet.online(), pki.leaf.cert, pki.root.cert);
        if (asked == .said) std.testing.allocator.free(asked.said.der);
        try std.testing.expectEqual(case[1], asked == .said);
    }
}

test "a signature checks intact over what it signed, and broken over anything else" {
    if (comptime !available) return error.SkipZigTest;
    const ctx = mupdf.Ctx.init(std.testing.io, 0) orelse return error.OutOfMemory;
    defer ctx.deinit();
    const fz = mupdf.context(ctx);
    const root = try TestPki.issue("Test Root CA", null, "critical,keyCertSign,cRLSign", true);
    defer root.deinit();
    const leaf = try TestPki.issue("GARCÍA LÓPEZ MARÍA - 12345678Z", root, "critical,digitalSignature,nonRepudiation", false);
    defer leaf.deinit();

    const data = try std.testing.allocator.alloc(u8, 200 * 1024);
    defer std.testing.allocator.free(data);
    for (data, 0..) |*b, i| b.* = @truncate(i *% 31);
    const sig = try testSignature(leaf, &.{root.cert}, data);
    defer std.testing.allocator.free(sig);
    const padded = try std.testing.allocator.alloc(u8, sig.len + 4096);
    defer std.testing.allocator.free(padded);
    @memset(padded, 0);
    @memcpy(padded[0..sig.len], sig);

    {
        const result = try checkOver(fz, padded, data);
        defer result.deinit(std.testing.allocator);
        try std.testing.expect(result.intact);
        try std.testing.expectEqual(Trust.untrusted, result.trust);
        try std.testing.expectEqualStrings("GARCÍA LÓPEZ MARÍA", result.signer.?.display_name);
        try std.testing.expectEqualStrings("Test Root CA", result.signer.?.issuer);
    }
    data[150 * 1024] +%= 1;
    {
        const result = try checkOver(fz, padded, data);
        defer result.deinit(std.testing.allocator);
        try std.testing.expect(!result.intact);
    }
    try std.testing.expectError(error.NotSignature, checkOver(fz, "not a signature", data));
}

test "a signature's certificate is trusted through its issuers, while in its time" {
    if (comptime !available) return error.SkipZigTest;
    const ctx = mupdf.Ctx.init(std.testing.io, 0) orelse return error.OutOfMemory;
    defer ctx.deinit();
    const fz = mupdf.context(ctx);
    const data = "The parties agree to the terms below.";

    const own = try TestPki.issue("Test Signer", null, "critical,digitalSignature", false);
    defer own.deinit();
    const self_signed = try testSignature(own, &.{}, data);
    defer std.testing.allocator.free(self_signed);
    const result = try checkOver(fz, self_signed, data);
    defer result.deinit(std.testing.allocator);
    try std.testing.expect(result.intact);
    try std.testing.expectEqual(Trust.self_signed, result.trust);

    const root = try TestPki.issue("Test Root CA", null, "critical,keyCertSign,cRLSign", true);
    defer root.deinit();
    const ca = try TestPki.issue("Test Issuing CA", root, "critical,keyCertSign,cRLSign", true);
    defer ca.deinit();
    const leaf = try TestPki.issue("Test Signer", ca, "critical,digitalSignature,nonRepudiation", false);
    defer leaf.deinit();
    const sig = try testSignature(leaf, &.{ ca.cert, root.cert }, data);
    defer std.testing.allocator.free(sig);
    try trustForTesting(root.cert);
    const trusted = try checkOver(fz, sig, data);
    defer trusted.deinit(std.testing.allocator);
    try std.testing.expectEqual(Trust.trusted, trusted.trust);

    try TestPki.expire(leaf, ca);
    const late = try testSignature(leaf, &.{ ca.cert, root.cert }, data);
    defer std.testing.allocator.free(late);
    const expired = try checkOver(fz, late, data);
    defer expired.deinit(std.testing.allocator);
    try std.testing.expect(expired.intact);
    try std.testing.expectEqual(Trust.expired, expired.trust);
}

test "a signature is trusted through an issuing authority trusted on its own, as the EU lists give" {
    if (comptime !available) return error.SkipZigTest;
    const ctx = mupdf.Ctx.init(std.testing.io, 0) orelse return error.OutOfMemory;
    defer ctx.deinit();
    const fz = mupdf.context(ctx);
    const data = "The parties agree to the terms below.";

    const root = try TestPki.issue("Untrusted Root CA", null, "critical,keyCertSign,cRLSign", true);
    defer root.deinit();
    const ca = try TestPki.issue("Listed Issuing CA", root, "critical,keyCertSign,cRLSign", true);
    defer ca.deinit();
    const leaf = try TestPki.issue("Test Signer", ca, "critical,digitalSignature,nonRepudiation", false);
    defer leaf.deinit();
    const sig = try testSignature(leaf, &.{ ca.cert, root.cert }, data);
    defer std.testing.allocator.free(sig);
    try trustForTesting(ca.cert);
    const result = try checkOver(fz, sig, data);
    defer result.deinit(std.testing.allocator);
    try std.testing.expectEqual(Trust.trusted, result.trust);
}

test "an authority its country's EU list grants is trusted once fetched, the list kept" {
    if (comptime !available) return error.SkipZigTest;
    const ctx = mupdf.Ctx.init(std.testing.io, 0) orelse return error.OutOfMemory;
    defer ctx.deinit();
    const fz = mupdf.context(ctx);
    const data = "The parties agree to the terms below.";

    const root = try TestPki.issue("Unlisted Root CA", null, "critical,keyCertSign,cRLSign", true);
    defer root.deinit();
    const ca = try TestPki.issueNamed("Listed Issuing CA", &.{.{ "C", "LI" }}, root, "critical,keyCertSign,cRLSign", true);
    defer ca.deinit();
    const leaf = try TestPki.issue("Test Signer", ca, "critical,digitalSignature,nonRepudiation", false);
    defer leaf.deinit();
    const sig = try testSignature(leaf, &.{ca.cert}, data);
    defer std.testing.allocator.free(sig);

    var der: [*c]u8 = null;
    const n = ssl.i2d_X509(ca.cert, &der);
    defer ssl.CRYPTO_free(der, null, 0);
    const b64 = try std.testing.allocator.alloc(u8, std.base64.standard.Encoder.calcSize(@intCast(n)));
    defer std.testing.allocator.free(b64);
    _ = std.base64.standard.Encoder.encode(b64, der[0..@intCast(n)]);
    const lists = try trusted_lists.testLists(std.testing.allocator, TestNet.list_url, b64);
    defer std.testing.allocator.free(lists.lotl);
    defer std.testing.allocator.free(lists.list);
    TestNet.reset();
    defer TestNet.reset();
    TestNet.lotl = lists.lotl;
    TestNet.list = lists.list;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [256]u8 = undefined;
    trusted_lists.setCacheDir(std.testing.io, try std.fmt.bufPrint(&dir_buf, ".zig-cache/tmp/{s}/lists", .{tmp.sub_path}));
    defer trusted_lists.setCacheDir(std.testing.io, "");

    const offline = try checkOver(fz, sig, data);
    defer offline.deinit(std.testing.allocator);
    try std.testing.expectEqual(Trust.untrusted, offline.trust);
    for (0..2) |_| {
        const online = try checkOverWith(fz, sig, data, .{ .online = TestNet.online() });
        defer online.deinit(std.testing.allocator);
        try std.testing.expectEqual(Trust.trusted, online.trust);
    }
    try std.testing.expectEqual(1, TestNet.lists_fetched);
    const io = std.testing.io;
    const kept = try tmp.dir.readFileAlloc(io, "lists/eu-LI.pem", std.testing.allocator, .limited(1 << 20));
    defer std.testing.allocator.free(kept);
    try std.testing.expect(std.mem.startsWith(u8, kept, "-----BEGIN CERTIFICATE-----\n"));
}

test "a signature signs what it reads, as PAdES, with the issuers" {
    if (comptime !available) return error.SkipZigTest;
    const root = try TestPki.issue("Test Root CA", null, "critical,keyCertSign,cRLSign", true);
    defer root.deinit();
    const leaf = try TestPki.issue("Test Signer", root, "critical,digitalSignature,nonRepudiation", false);
    defer leaf.deinit();
    const file = try TestPki.p12(leaf, &.{root.cert}, "secret", 0, true);
    defer std.testing.allocator.free(file);
    const cert = try Certificate.open(file, "secret");
    defer cert.deinit();

    const data = try std.testing.allocator.alloc(u8, 200 * 1024);
    defer std.testing.allocator.free(data);
    for (data, 0..) |*b, i| b.* = @truncate(i *% 31);

    const sig = try testSign(cert, .{}, data, null);
    defer std.testing.allocator.free(sig);
    try std.testing.expect(try verifyDetached(sig, data));
    data[1000] +%= 1;
    try std.testing.expect(!try verifyDetached(sig, data));

    var p: [*c]const u8 = sig.ptr;
    const cms = ssl.d2i_CMS_ContentInfo(null, &p, @intCast(sig.len)) orelse return error.TestUnexpectedResult;
    defer ssl.CMS_ContentInfo_free(cms);
    const certs = ssl.CMS_get1_certs(cms) orelse return error.TestUnexpectedResult;
    defer stack.freeX509s(certs);
    try std.testing.expectEqual(2, stack.num(certs));
    const si: ?*ssl.CMS_SignerInfo = @ptrCast(ssl.OPENSSL_sk_value(@ptrCast(ssl.CMS_get0_SignerInfos(cms)), 0));
    try std.testing.expect(ssl.CMS_signed_get_attr_by_NID(si, ssl.NID_id_smime_aa_signingCertificateV2, -1) >= 0);
    try std.testing.expect(ssl.CMS_signed_get_attr_by_NID(si, ssl.NID_pkcs9_signingTime, -1) < 0);
    var md: ?*ssl.X509_ALGOR = null;
    ssl.CMS_SignerInfo_get0_algs(si, null, null, &md, null);
    var oid: ?*const ssl.ASN1_OBJECT = null;
    ssl.X509_ALGOR_get0(&oid, null, null, md);
    try std.testing.expectEqual(ssl.NID_sha256, ssl.OBJ_obj2nid(oid));
}

test "MuPDF's signer names the holder for the signature's appearance" {
    if (comptime !available) return error.SkipZigTest;
    const leaf = try TestPki.issue("Test Signer", null, "digitalSignature", false);
    defer leaf.deinit();
    const file = try TestPki.p12(leaf, &.{}, "secret", 0, true);
    defer std.testing.allocator.free(file);
    const cert = try Certificate.open(file, "secret");
    defer cert.deinit();
    const ctx = mupdf.Ctx.init(std.testing.io, 0) orelse return error.OutOfMemory;
    defer ctx.deinit();
    const fz = mupdf.context(ctx);
    const s = try cert.signer(.{});
    defer mc.pdf_drop_signer(fz, s);
    const dn = s.*.get_signing_name.?(fz, s) orelse return error.TestUnexpectedResult;
    defer mc.pdf_signature_drop_distinguished_name(fz, dn);
    try std.testing.expectEqualStrings("Test Signer", std.mem.span(dn.*.cn));
    try std.testing.expectEqualStrings("ES", std.mem.span(dn.*.c));
    try std.testing.expect(dn.*.o == null);
}

test "a card's RSA key signs once its PIN is given, its authority's certificate carried" {
    if (comptime !available) return error.SkipZigTest;
    const root = try TestPki.issue("Card Root CA", null, "critical,keyCertSign,cRLSign", true);
    defer root.deinit();
    const leaf = try TestPki.issueRsa("Card Signer", root, "critical,digitalSignature,nonRepudiation");
    defer leaf.deinit();
    try testCardSigning(leaf, root, false);
}

test "a card's ECDSA key that asks for the PIN before each signature signs" {
    if (comptime !available) return error.SkipZigTest;
    const root = try TestPki.issue("Card EC Root CA", null, "critical,keyCertSign,cRLSign", true);
    defer root.deinit();
    const leaf = try TestPki.issue("Card EC Signer", root, "critical,nonRepudiation", false);
    defer leaf.deinit();
    try testCardSigning(leaf, root, true);
}

test "work canceled on stop ends at its next network wait, its result kept" {
    const io = std.testing.io;
    const Work = struct {
        fn run(i: std.Io, never: *std.Io.Event) error{Canceled}!u8 {
            try never.wait(i);
            return 1;
        }
        fn quick() u8 {
            return 2;
        }
    };
    var never: std.Io.Event = .unset;
    var stop: Stop = .init(io);
    try std.testing.expect(stop.set());
    try std.testing.expectError(error.Canceled, stop.run(Work.run, .{ io, &never }));
    var unset: Stop = .init(io);
    try std.testing.expectEqual(2, unset.run(Work.quick, .{}));
}

test "a stop held lets the work be kept, then stops" {
    var stop: Stop = .init(std.testing.io);
    try std.testing.expect(stop.hold());
    try std.testing.expect(!stop.set());
    try std.testing.expect(!stop.isSet());
    stop.release();
    try std.testing.expect(stop.isSet());
    try std.testing.expect(!stop.hold());

    var free: Stop = .init(std.testing.io);
    try std.testing.expect(free.hold());
    free.release();
    try std.testing.expect(free.set());
    try std.testing.expect(!free.hold());
}
