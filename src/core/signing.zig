//! Certificate signatures: a key and its certificates from a PKCS#12 file (.p12, .pfx), and
//! MuPDF's signer interface over OpenSSL. Signatures are PAdES baseline: CMS, detached,
//! with the ESS signing-certificate-v2 attribute and no signing time, which PAdES keeps in
//! the signature dictionary's /M. MuPDF's own OpenSSL signer, which most builds leave
//! out, signs with SHA-1 and without the issuers, which validators now refuse.
//!
//! Checking a signature: whether the signed bytes are as signed, and whether its
//! certificate leads to a root the system trusts.

const std = @import("std");
const Allocator = std.mem.Allocator;
const mc = @import("mupdf_c");
const ssl = @import("openssl_c");
const mupdf = @import("mupdf.zig");

/// Whether this build links OpenSSL; without, nothing here works
pub const available = @hasDecl(ssl, "CMS_sign");

pub const Error = error{
    /// Built without OpenSSL
    Unavailable,
    /// Not a PKCS#12 file
    NotPkcs12,
    WrongPassword,
    /// A PKCS#12 file this OpenSSL can't decrypt or read
    Unreadable,
    /// A PKCS#12 file with certificates but no private key
    NoKey,
    NoCertificate,
    SigningFailed,
    /// Bytes that aren't a CMS signature
    NotSignature,
    /// The timestamp server couldn't be reached or gave no token for the signature
    TimestampFailed,
    OutOfMemory,
};

const Key = if (available) ssl.EVP_PKEY else anyopaque;
const X509 = if (available) ssl.X509 else anyopaque;
const X509Stack = if (available) ssl.struct_stack_st_X509 else anyopaque;

/// Room left in the signature's placeholder past what a signature takes without one, for
/// an RFC 3161 timestamp token and the server's certificates
const timestamp_room = 16 * 1024;

/// A timestamp server (RFC 3161), asked for a token over each signature made
pub const Tsa = struct {
    url: [:0]const u8,
    io: std.Io,
    /// Send `request` to `url`, giving the response; tests answer without a network
    post: *const fn (io: std.Io, allocator: Allocator, url: []const u8, request: []const u8) anyerror![]u8 = httpPost,
};

/// POST a timestamp request over HTTP or HTTPS
fn httpPost(io: std.Io, allocator: Allocator, url: []const u8, request: []const u8) anyerror![]u8 {
    var client: std.http.Client = .{ .allocator = allocator, .io = io };
    defer client.deinit();
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    const result = try client.fetch(.{
        .location = .{ .url = url },
        .method = .POST,
        .payload = request,
        .extra_headers = &.{.{ .name = "Content-Type", .value = "application/timestamp-query" }},
        .response_writer = &out.writer,
    });
    if (result.status != .ok) return error.TimestampFailed;
    return out.toOwnedSlice();
}

/// A private key, its certificate and the issuers' certificates that came with it
pub const Certificate = struct {
    key: *Key,
    leaf: *X509,
    /// Issuers, as the file holds them; null if none
    chain: ?*X509Stack,

    /// From the bytes of a PKCS#12 file; an empty `password` also tries none at all, as
    /// files exported without one may have either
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
            // Older exports encrypt with RC2 or single DES, which only the legacy provider has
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
        return .{ .key = k, .leaf = l, .chain = chain };
    }

    pub fn deinit(self: Certificate) void {
        if (comptime !available) return;
        ssl.EVP_PKEY_free(self.key);
        ssl.X509_free(self.leaf);
        freeChain(self.chain);
    }

    /// Another reference to the same key and certificates; `deinit` both
    fn share(self: Certificate) Error!Certificate {
        const chain = if (self.chain) |ch| ssl.X509_chain_up_ref(ch) orelse return error.OutOfMemory else null;
        _ = ssl.EVP_PKEY_up_ref(self.key);
        _ = ssl.X509_up_ref(self.leaf);
        return .{ .key = self.key, .leaf = self.leaf, .chain = chain };
    }

    /// What the certificate says of its holder and itself
    pub fn info(self: Certificate, allocator: Allocator) Error!Info {
        if (comptime !available) return error.Unavailable;
        return certInfo(allocator, self.leaf);
    }

    /// A signer for MuPDF's `pdf_sign_signature`, holding its own reference to the key and
    /// certificates, that has each signature timestamped by `tsa` if given; free with
    /// `pdf_drop_signer`
    pub fn signer(self: Certificate, tsa: ?Tsa) Error!*mc.pdf_pkcs7_signer {
        if (comptime !available) return error.Unavailable;
        const gpa = std.heap.c_allocator;
        const s = try gpa.create(Signer);
        errdefer gpa.destroy(s);
        s.* = .{ .cert = try self.share(), .max_size = 0 };
        errdefer s.cert.deinit();
        if (tsa) |t| s.stamp = .{ .tsa = .{ .url = try gpa.dupeSentinel(u8, t.url, 0), .io = t.io, .post = t.post } };
        errdefer if (s.stamp) |st| gpa.free(st.tsa.url);
        // A signature's size doesn't depend on what it signs
        var dry: Cms = try .begin(s.cert);
        const empty = try dry.finish(gpa, null);
        defer gpa.free(empty);
        s.max_size = empty.len + timestamp_room;
        return &s.base;
    }
};

/// Whether `signer`, from `Certificate.signer`, signed without the timestamp it was to get
pub fn timestampFailed(signer: *mc.pdf_pkcs7_signer) bool {
    if (comptime !available) return false;
    return if (Signer.from(signer).stamp) |st| st.failed else false;
}

/// What certificate `leaf` says of its holder and itself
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
    };
}

/// What a certificate says of its holder and itself
pub const Info = struct {
    /// The holder's common name; FNMT's, for one, as "SURNAMES NAME - ID NUMBER"
    name: [:0]u8,
    /// The holder as a page shows them, without the ID number some common names carry
    display_name: [:0]u8,
    /// The issuer's common name, else its organization
    issuer: [:0]u8,
    /// Valid from and until, seconds since 1970
    not_before: i64,
    not_after: i64,
    /// Whether its key usage allows signing: certificates only for encryption don't
    for_signing: bool,

    pub fn deinit(self: Info, allocator: Allocator) void {
        allocator.free(self.name);
        allocator.free(self.display_name);
        allocator.free(self.issuer);
    }
};

/// Whether `der`, a detached CMS signature, signs `data` with the certificate it carries.
/// Who issued that certificate isn't checked.
pub fn verifyDetached(der: []const u8, data: []const u8) Error!bool {
    if (comptime !available) return error.Unavailable;
    defer ssl.ERR_clear_error();
    var p: [*c]const u8 = der.ptr;
    const cms = ssl.d2i_CMS_ContentInfo(null, &p, std.math.cast(c_long, der.len) orelse return false) orelse return false;
    defer ssl.CMS_ContentInfo_free(cms);
    const bio = ssl.BIO_new_mem_buf(data.ptr, std.math.cast(c_int, data.len) orelse return error.OutOfMemory) orelse return error.OutOfMemory;
    defer _ = ssl.BIO_free(bio);
    return ssl.CMS_verify(cms, null, null, bio, null, ssl.CMS_BINARY | ssl.CMS_NO_SIGNER_CERT_VERIFY) == 1;
}

/// How far a signature's certificate can be trusted, now
pub const Trust = enum {
    /// It leads to a root the system trusts
    trusted,
    /// It leads to no root the system trusts
    untrusted,
    /// It is its own issuer
    self_signed,
    expired,
    not_yet_valid,
    /// Its chain doesn't hold: a certificate in it is damaged or used for what it may not
    invalid,
};

/// What checking a signature found
pub const Check = struct {
    /// The signed bytes are as they were signed
    intact: bool,
    /// At its timestamp if that holds, else now
    trust: Trust,
    /// The signer's certificate; null if the signature carries none
    signer: ?Info,
    /// Null if it has none
    timestamp: ?Timestamp = null,

    pub fn deinit(self: Check, allocator: Allocator) void {
        if (self.signer) |s| s.deinit(allocator);
        if (self.timestamp) |t| allocator.free(t.server);
    }
};

/// A timestamp server's word on when a signature was made
pub const Timestamp = struct {
    /// Seconds since 1970
    time: i64,
    /// The server's certificate's common name, else empty
    server: [:0]u8,
    /// Its token is intact over the signature and its server trusted
    holds: bool,
};

/// Check `der`, a detached CMS signature, against what `in` reads: MuPDF's stream over a
/// signature's byte range, read through, not into memory. Revocation isn't checked.
pub fn check(allocator: Allocator, fz: *mc.fz_context, der: []const u8, in: *mc.fz_stream) Error!Check {
    if (comptime !available) return error.Unavailable;
    defer ssl.ERR_clear_error();
    // Read up to its own length: the rest of the field is padding
    var p: [*c]const u8 = der.ptr;
    const cms = ssl.d2i_CMS_ContentInfo(null, &p, std.math.cast(c_long, der.len) orelse return error.NotSignature) orelse return error.NotSignature;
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
    const stamp = try timestampOf(allocator, firstSignerInfo(cms).?);
    errdefer if (stamp) |t| allocator.free(t.server);
    const at = if (stamp) |t| if (t.holds) t.time else null else null;
    return .{ .intact = intact, .trust = try trustOf(leaf, certs, at), .signer = info, .timestamp = stamp };
}

fn firstSignerInfo(cms: *ssl.CMS_ContentInfo) ?*ssl.CMS_SignerInfo {
    const infos = ssl.CMS_get0_SignerInfos(cms) orelse return null;
    if (stack.num(infos) < 1) return null;
    return @ptrCast(@alignCast(ssl.OPENSSL_sk_value(@ptrCast(infos), 0) orelse return null));
}

/// The bytes of `s`
fn octets(s: ?*const ssl.ASN1_STRING) []const u8 {
    const data = ssl.ASN1_STRING_get0_data(s) orelse return &.{};
    return data[0..@intCast(@max(0, ssl.ASN1_STRING_length(s)))];
}

/// The certificate `cms`'s first signer signed with, among `certs`
fn signerCert(cms: *ssl.CMS_ContentInfo, certs: ?*X509Stack) ?*X509 {
    const si = firstSignerInfo(cms) orelse return null;
    const cs = certs orelse return null;
    for (0..@intCast(stack.num(cs))) |i| {
        const x: *X509 = @ptrCast(@alignCast(ssl.OPENSSL_sk_value(@ptrCast(cs), @intCast(i)) orelse continue));
        if (ssl.CMS_SignerInfo_cert_cmp(si, x) == 0) return x;
    }
    return null;
}

/// Whether `leaf` leads to a trusted root, through `certs`, and is in its time at `at`,
/// seconds since 1970, else now
fn trustOf(leaf: *X509, certs: ?*X509Stack, at: ?i64) Error!Trust {
    const ctx = ssl.X509_STORE_CTX_new() orelse return error.OutOfMemory;
    defer ssl.X509_STORE_CTX_free(ctx);
    if (ssl.X509_STORE_CTX_init(ctx, try trustStore(), leaf, certs) != 1) return error.OutOfMemory;
    if (at) |t| ssl.X509_VERIFY_PARAM_set_time(ssl.X509_STORE_CTX_get0_param(ctx), @intCast(t));
    if (ssl.X509_verify_cert(ctx) == 1) return .trusted;
    return switch (ssl.X509_STORE_CTX_get_error(ctx)) {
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
}

// ---- Timestamps (RFC 3161), over a signature's value: PAdES B-T ----

/// Have `tsa` timestamp the first signature of `cms`, made but not yet encoded
fn addTimestamp(cms: *ssl.CMS_ContentInfo, tsa: Tsa) Error!void {
    const si = firstSignerInfo(cms) orelse return error.SigningFailed;
    var imprint: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(octets(ssl.CMS_SignerInfo_get0_signature(si)), &imprint, .{});
    var nonce: u64 = undefined;
    if (ssl.RAND_bytes(@ptrCast(&nonce), @sizeOf(u64)) != 1) return error.TimestampFailed;
    const gpa = std.heap.c_allocator;
    const request = try timestampRequest(gpa, &imprint, nonce);
    defer gpa.free(request);
    const response = tsa.post(tsa.io, gpa, tsa.url, request) catch |e|
        return if (e == error.OutOfMemory) error.OutOfMemory else error.TimestampFailed;
    defer gpa.free(response);
    const token = try tokenOf(gpa, response, &imprint, nonce);
    defer gpa.free(token);
    if (ssl.CMS_unsigned_add1_attr_by_NID(si, ssl.NID_id_smime_aa_timeStampToken, ssl.V_ASN1_SEQUENCE, token.ptr, @intCast(token.len)) != 1)
        return error.TimestampFailed;
}

/// A request for a token over SHA-256 `imprint`, with the server's certificate, DER-encoded
fn timestampRequest(allocator: Allocator, imprint: *const [32]u8, nonce: u64) Error![]u8 {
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
    if (len <= 0) return error.TimestampFailed;
    defer ssl.CRYPTO_free(out, null, 0);
    return allocator.dupe(u8, out[0..@intCast(len)]);
}

/// The token of `response`, DER-encoded, if granted over `imprint` with `nonce`; whether
/// its server is trusted is for checking to say
fn tokenOf(allocator: Allocator, response: []const u8, imprint: *const [32]u8, nonce: u64) Error![]u8 {
    var p: [*c]const u8 = response.ptr;
    const resp = ssl.d2i_TS_RESP(null, &p, std.math.cast(c_long, response.len) orelse return error.TimestampFailed) orelse return error.TimestampFailed;
    defer ssl.TS_RESP_free(resp);
    // Granted, or granted with changes
    const status = ssl.ASN1_INTEGER_get(ssl.TS_STATUS_INFO_get0_status(ssl.TS_RESP_get_status_info(resp)));
    if (status != 0 and status != 1) return error.TimestampFailed;
    const tst = ssl.TS_RESP_get_tst_info(resp) orelse return error.TimestampFailed;
    if (!std.mem.eql(u8, octets(ssl.TS_MSG_IMPRINT_get_msg(ssl.TS_TST_INFO_get_msg_imprint(tst))), imprint)) return error.TimestampFailed;
    var got: u64 = 0;
    if (ssl.ASN1_INTEGER_get_uint64(&got, ssl.TS_TST_INFO_get_nonce(tst)) != 1 or got != nonce) return error.TimestampFailed;
    var out: [*c]u8 = null;
    const len = ssl.i2d_PKCS7(ssl.TS_RESP_get_token(resp) orelse return error.TimestampFailed, &out);
    if (len <= 0) return error.TimestampFailed;
    defer ssl.CRYPTO_free(out, null, 0);
    return allocator.dupe(u8, out[0..@intCast(len)]);
}

/// The timestamp of signature `si`; null if it has none, or one that can't be read
fn timestampOf(allocator: Allocator, si: *ssl.CMS_SignerInfo) Error!?Timestamp {
    const i = ssl.CMS_unsigned_get_attr_by_NID(si, ssl.NID_id_smime_aa_timeStampToken, -1);
    if (i < 0) return null;
    const value = ssl.X509_ATTRIBUTE_get0_type(ssl.CMS_unsigned_get_attr(si, i), 0) orelse return null;
    if (ssl.ASN1_TYPE_get(value) != ssl.V_ASN1_SEQUENCE) return null;
    const der = octets(value.*.value.sequence);
    var p: [*c]const u8 = der.ptr;
    const token = ssl.d2i_PKCS7(null, &p, @intCast(der.len)) orelse return null;
    defer ssl.PKCS7_free(token);
    const tst = ssl.PKCS7_to_TS_TST_INFO(token) orelse return null;
    defer ssl.TS_TST_INFO_free(tst);
    return .{
        .time = epochSeconds(ssl.TS_TST_INFO_get_time(tst)),
        .server = try serverName(allocator, token),
        .holds = try tokenHolds(token, tst, si),
    };
}

/// The common name of the certificate that signed `token`, else empty
fn serverName(allocator: Allocator, token: *ssl.PKCS7) Error![:0]u8 {
    const signers = ssl.PKCS7_get0_signers(token, null, 0);
    defer if (signers) |s| ssl.OPENSSL_sk_free(@ptrCast(s));
    if (signers) |s| if (stack.num(s) > 0) {
        const x: *X509 = @ptrCast(@alignCast(ssl.OPENSSL_sk_value(@ptrCast(s), 0)));
        if (try nameEntry(allocator, ssl.X509_get_subject_name(x), ssl.NID_commonName)) |n| return n;
    };
    return allocator.dupeSentinel(u8, "", 0);
}

/// Whether `token` is intact over the value of signature `si` and signed by a trusted server
fn tokenHolds(token: *ssl.PKCS7, tst: *ssl.TS_TST_INFO, si: *ssl.CMS_SignerInfo) Error!bool {
    var obj: ?*const ssl.ASN1_OBJECT = null;
    ssl.X509_ALGOR_get0(&obj, null, null, ssl.TS_MSG_IMPRINT_get_algo(ssl.TS_TST_INFO_get_msg_imprint(tst)));
    const md = ssl.EVP_get_digestbyobj(obj) orelse return false;
    const value = octets(ssl.CMS_SignerInfo_get0_signature(si));
    const imprint: [*]u8 = @ptrCast(ssl.CRYPTO_malloc(ssl.EVP_MAX_MD_SIZE, null, 0) orelse return error.OutOfMemory);
    var len: c_uint = 0;
    if (ssl.EVP_Digest(value.ptr, value.len, imprint, &len, md, null) != 1) {
        ssl.CRYPTO_free(imprint, null, 0);
        return false;
    }

    const ctx = ssl.TS_VERIFY_CTX_new() orelse {
        ssl.CRYPTO_free(imprint, null, 0);
        return error.OutOfMemory;
    };
    defer ssl.TS_VERIFY_CTX_free(ctx);
    // The context frees both
    const store = try trustStore();
    _ = ssl.X509_STORE_up_ref(store);
    if (comptime @hasDecl(ssl, "TS_VERIFY_CTX_set0_store")) {
        _ = ssl.TS_VERIFY_CTX_set0_store(ctx, store);
        _ = ssl.TS_VERIFY_CTX_set0_imprint(ctx, imprint, len);
    } else {
        _ = ssl.TS_VERIFY_CTX_set_store(ctx, store);
        _ = ssl.TS_VERIFY_CTX_set_imprint(ctx, imprint, len);
    }
    _ = ssl.TS_VERIFY_CTX_set_flags(ctx, ssl.TS_VFY_VERSION | ssl.TS_VFY_SIGNATURE | ssl.TS_VFY_IMPRINT);
    return ssl.TS_RESP_verify_token(ctx, token) == 1;
}

var trust_lock: mupdf.Mutex = .{};
var trust_store: ?*ssl.X509_STORE = null;
var stream_method: ?*ssl.BIO_METHOD = null;

/// Authorities the EU Trusted Lists grant, missing from systems' roots; from
/// signing/update-trusted.py
const eu_trusted = @embedFile("signing/trusted.pem");

/// What signatures are trusted by: the system's roots, for any purpose, as OpenSSL finds
/// them, and `eu_trusted`, which are mostly not roots. Kept for the process's life.
fn trustStore() Error!*ssl.X509_STORE {
    trust_lock.lock();
    defer trust_lock.unlock();
    if (trust_store) |s| return s;
    const s = ssl.X509_STORE_new() orelse return error.OutOfMemory;
    errdefer ssl.X509_STORE_free(s);
    // Without system roots nothing is trusted, which checking then says
    _ = ssl.X509_STORE_set_default_paths(s);
    try addCerts(s, eu_trusted);
    // A chain may end at one of eu_trusted
    _ = ssl.X509_STORE_set_flags(s, ssl.X509_V_FLAG_PARTIAL_CHAIN);
    trust_store = s;
    return s;
}

/// Trust each certificate of `pem`
fn addCerts(store: *ssl.X509_STORE, pem: []const u8) Error!void {
    const bio = ssl.BIO_new_mem_buf(pem.ptr, std.math.cast(c_int, pem.len) orelse return error.OutOfMemory) orelse return error.OutOfMemory;
    defer _ = ssl.BIO_free(bio);
    while (ssl.PEM_read_bio_X509(bio, null, null, null)) |x| {
        defer ssl.X509_free(x);
        if (ssl.X509_STORE_add_cert(store, x) != 1) return error.OutOfMemory;
    }
    // Reading stops at the end with an error queued
    ssl.ERR_clear_error();
}

/// Trust `x` as a root, beside the system's
pub fn trustForTesting(x: *X509) Error!void {
    if (ssl.X509_STORE_add_cert(try trustStore(), x) != 1) return error.OutOfMemory;
}

/// An OpenSSL source reading a MuPDF stream
const StreamBio = struct {
    fz: *mc.fz_context,
    in: *mc.fz_stream,
    /// MuPDF couldn't read all of it
    failed: bool = false,

    fn open(self: *StreamBio) Error!*ssl.BIO {
        const bio = ssl.BIO_new(try method()) orelse return error.OutOfMemory;
        ssl.BIO_set_data(bio, self);
        ssl.BIO_set_init(bio, 1);
        return bio;
    }

    fn method() Error!*ssl.BIO_METHOD {
        trust_lock.lock();
        defer trust_lock.unlock();
        if (stream_method) |m| return m;
        const m = ssl.BIO_meth_new(ssl.BIO_get_new_index() | ssl.BIO_TYPE_SOURCE_SINK, "fz_stream") orelse return error.OutOfMemory;
        _ = ssl.BIO_meth_set_read_ex(m, read);
        stream_method = m;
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

/// A detached CMS signature being made over data written to it in parts
const Cms = struct {
    cms: *ssl.CMS_ContentInfo,
    bio: *ssl.BIO,

    // OpenSSL before 3.5 can't leave the signing time out; PAdES validators then warn
    const no_signing_time = if (@hasDecl(ssl, "CMS_NO_SIGNING_TIME")) ssl.CMS_NO_SIGNING_TIME else 0;
    const flags = ssl.CMS_DETACHED | ssl.CMS_BINARY | ssl.CMS_PARTIAL | ssl.CMS_NOSMIMECAP | ssl.CMS_CADES | no_signing_time;

    fn begin(cert: Certificate) Error!Cms {
        errdefer ssl.ERR_clear_error();
        // The key's default digest: SHA-256 for RSA and EC keys
        const cms = ssl.CMS_sign(cert.leaf, cert.key, cert.chain, null, flags) orelse return error.SigningFailed;
        errdefer ssl.CMS_ContentInfo_free(cms);
        const bio = ssl.CMS_dataInit(cms, null) orelse return error.SigningFailed;
        return .{ .cms = cms, .bio = bio };
    }

    fn write(self: *Cms, bytes: []const u8) Error!void {
        if (bytes.len == 0) return;
        var written: usize = 0;
        if (ssl.BIO_write_ex(self.bio, bytes.ptr, bytes.len, &written) != 1 or written != bytes.len) return error.SigningFailed;
    }

    /// The signature, DER-encoded, timestamped by `stamp`'s server if given, which says
    /// whether that failed; frees the rest
    fn finish(self: *Cms, allocator: Allocator, stamp: ?*Stamp) Error![]u8 {
        defer self.abandon();
        errdefer ssl.ERR_clear_error();
        if (ssl.CMS_dataFinal(self.cms, self.bio) != 1) return error.SigningFailed;
        // Signed without it if the server fails, which the signer then says
        if (stamp) |st| addTimestamp(self.cms, st.tsa) catch |e| switch (e) {
            error.OutOfMemory => return e,
            else => st.failed = true,
        };
        var out: [*c]u8 = null;
        const n = ssl.i2d_CMS_ContentInfo(self.cms, &out);
        if (n <= 0) return error.SigningFailed;
        defer ssl.CRYPTO_free(out, null, 0);
        return allocator.dupe(u8, out[0..@intCast(n)]);
    }

    fn abandon(self: *Cms) void {
        ssl.BIO_free_all(self.bio);
        ssl.CMS_ContentInfo_free(self.cms);
    }
};

/// A signer's timestamp server, owning its URL, and whether it failed the last signature
const Stamp = struct {
    tsa: Tsa,
    failed: bool = false,
};

/// MuPDF's pdf_pkcs7_signer: MuPDF keeps and drops it, and asks it to sign when saving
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
    stamp: ?Stamp = null,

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
        if (s.stamp) |st| std.heap.c_allocator.free(st.tsa.url);
        std.heap.c_allocator.destroy(s);
    }

    fn maxDigestSize(_: ?*mc.fz_context, base: [*c]mc.pdf_pkcs7_signer) callconv(.c) usize {
        return from(base).max_size;
    }

    /// The signature over what `in` reads, into `digest` if it fits; its length, or 0 if
    /// signing failed, which MuPDF throws for
    fn createDigest(fz: ?*mc.fz_context, base: [*c]mc.pdf_pkcs7_signer, in: ?*mc.fz_stream, digest: [*c]u8, digest_len: usize) callconv(.c) c_int {
        const s = from(base);
        const sig = s.sign(fz.?, in.?) catch return 0;
        defer std.heap.c_allocator.free(sig);
        // Longer than the room: MuPDF throws on the length it's told
        if (digest != null and sig.len <= digest_len) @memcpy(digest[0..sig.len], sig);
        return std.math.cast(c_int, sig.len) orelse 0;
    }

    fn sign(s: *Signer, fz: *mc.fz_context, in: *mc.fz_stream) (Error || mupdf.Error)![]u8 {
        var cms: Cms = try .begin(s.cert);
        {
            errdefer cms.abandon();
            var buf: [64 * 1024]u8 = undefined;
            while (true) {
                const n = try mupdf.call(fz, .fz_read, .{ in, &buf, buf.len });
                if (n == 0) break;
                try cms.write(buf[0..n]);
            }
        }
        return cms.finish(std.heap.c_allocator, if (s.stamp) |*st| st else null);
    }

    /// The holder's name parts, for the signature's appearance; MuPDF frees each with fz_free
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

/// The first entry `nid` of `name` as UTF-8, or null if it has none
fn nameEntry(allocator: Allocator, name: ?*const ssl.X509_NAME, nid: c_int) Error!?[:0]u8 {
    const utf8 = entryUtf8(name, nid) orelse return null;
    defer ssl.CRYPTO_free(utf8.ptr, null, 0);
    return try allocator.dupeSentinel(u8, utf8, 0);
}

/// The given name and surnames where the certificate has them apart, as national ones do,
/// else common name `cn` without a trailing " - ID", which FNMT's end with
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

/// `cn` without a trailing " - " and an ID: letters and digits, some digits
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

/// As `nameEntry`, allocated by MuPDF, or null if out of memory
fn fzNameEntry(fz: *mc.fz_context, name: ?*const ssl.X509_NAME, nid: c_int) [*c]u8 {
    const utf8 = entryUtf8(name, nid) orelse return null;
    defer ssl.CRYPTO_free(utf8.ptr, null, 0);
    const raw = mc.fz_malloc_no_throw(fz, utf8.len + 1) orelse return null;
    const out: [*]u8 = @ptrCast(raw);
    @memcpy(out[0..utf8.len], utf8);
    out[utf8.len] = 0;
    return out;
}

/// Entry `nid` of `name` in OpenSSL's memory, for CRYPTO_free
fn entryUtf8(name: ?*const ssl.X509_NAME, nid: c_int) ?[]u8 {
    const i = ssl.X509_NAME_get_index_by_NID(name, nid, -1);
    if (i < 0) return null;
    const data = ssl.X509_NAME_ENTRY_get_data(ssl.X509_NAME_get_entry(name, i));
    var out: [*c]u8 = null;
    const n = ssl.ASN1_STRING_to_UTF8(&out, data);
    if (n < 0) return null;
    return out[0..@intCast(n)];
}

/// `time` as seconds since 1970
fn epochSeconds(time: ?*const ssl.ASN1_TIME) i64 {
    const epoch = ssl.ASN1_TIME_set(null, 0) orelse return 0;
    defer ssl.ASN1_TIME_free(epoch);
    var days: c_int = 0;
    var secs: c_int = 0;
    if (ssl.ASN1_TIME_diff(&days, &secs, epoch, time) != 1) return 0;
    return @as(i64, days) * std.time.s_per_day + secs;
}

fn freeChain(chain: ?*X509Stack) void {
    if (chain) |ch| stack.freeX509s(ch);
}

/// OpenSSL's STACK_OF calls are macros translate-c can't follow: these call what they expand to
const stack = struct {
    fn num(s: anytype) c_int {
        return ssl.OPENSSL_sk_num(@ptrCast(s));
    }

    fn freeX509s(s: anytype) void {
        ssl.OPENSSL_sk_pop_free(@ptrCast(s), @ptrCast(&ssl.X509_free));
    }
};

var legacy_loaded: std.atomic.Value(bool) = .init(false);

/// Load OpenSSL's legacy provider, beside the default one; false if it isn't installed
/// or was already loaded
fn loadLegacy() bool {
    if (legacy_loaded.swap(true, .acq_rel)) return false;
    return ssl.OSSL_PROVIDER_try_load(null, "legacy", 1) != null;
}

// ---- Tests ----

/// Keys and certificates made up for tests
pub const TestPki = struct {
    var next_serial: std.atomic.Value(c_long) = .init(1);

    /// A PKCS#12 file of `leaf`'s key and certificate, with `issuers`, encrypted as
    /// `nid` says (0 for OpenSSL's default); free with std.testing.allocator. Without
    /// `with_key`, only the certificates
    pub fn p12(leaf: Issued, issuers: []const *X509, password: [:0]const u8, nid: c_int, with_key: bool) ![]u8 {
        const ca: *X509Stack = @ptrCast(ssl.OPENSSL_sk_new_null() orelse return error.OutOfMemory);
        defer ssl.OPENSSL_sk_free(@ptrCast(ca));
        for (issuers) |x| _ = ssl.OPENSSL_sk_push(@ptrCast(ca), x);
        const file = ssl.PKCS12_create(password.ptr, "Test", if (with_key) leaf.key else null, leaf.cert, ca, nid, nid, 0, 0, 0) orelse return error.TestPkiFailed;
        defer ssl.PKCS12_free(file);
        var out: [*c]u8 = null;
        const n = ssl.i2d_PKCS12(file, &out);
        if (n <= 0) return error.TestPkiFailed;
        defer ssl.CRYPTO_free(out, null, 0);
        return std.testing.allocator.dupe(u8, out[0..@intCast(n)]);
    }

    pub const Issued = struct {
        key: *Key,
        cert: *X509,

        pub fn deinit(self: Issued) void {
            ssl.EVP_PKEY_free(self.key);
            ssl.X509_free(self.cert);
        }
    };

    /// A certificate for `cn`, issued by `issuer` (self-signed without), with key usage
    /// `usage` as OpenSSL's config writes it
    pub fn issue(cn: [*:0]const u8, issuer: ?Issued, usage: [*:0]const u8, ca: bool) !Issued {
        return issueNamed(cn, &.{}, issuer, usage, ca);
    }

    /// As `issue`, with more subject entries, as .{ "GN", "MARÍA" }
    pub fn issueNamed(cn: [*:0]const u8, entries: []const [2][*:0]const u8, issuer: ?Issued, usage: [*:0]const u8, ca: bool) !Issued {
        const key = ssl.EVP_PKEY_Q_keygen(null, null, "EC", @as([*:0]const u8, "P-256")) orelse return error.TestPkiFailed;
        errdefer ssl.EVP_PKEY_free(key);
        const x = ssl.X509_new() orelse return error.OutOfMemory;
        errdefer ssl.X509_free(x);
        _ = ssl.X509_set_version(x, ssl.X509_VERSION_3);
        // Each its own: a signature names its signer by issuer and serial, and a root's
        // are those of the certificates it issues but for the serial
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

    /// Make `cert` a certificate that ran out yesterday, as `issuer` signs it again
    pub fn expire(cert: Issued, issuer: Issued) !void {
        _ = ssl.X509_gmtime_adj(ssl.X509_getm_notBefore(cert.cert), -2 * std.time.s_per_day);
        _ = ssl.X509_gmtime_adj(ssl.X509_getm_notAfter(cert.cert), -std.time.s_per_day);
        if (ssl.X509_sign(cert.cert, issuer.key, ssl.EVP_sha256()) <= 0) return error.TestPkiFailed;
    }

    /// Make `cert` valid from `seconds` ago, as `issuer` (itself without) signs it again
    pub fn backdate(cert: Issued, issuer: ?Issued, seconds: c_long) !void {
        _ = ssl.X509_gmtime_adj(ssl.X509_getm_notBefore(cert.cert), -seconds);
        if (ssl.X509_sign(cert.cert, (issuer orelse cert).key, ssl.EVP_sha256()) <= 0) return error.TestPkiFailed;
    }

    /// Make `cert` a timestamp server's, as `issuer` (itself without) signs it again
    pub fn forTimestamping(cert: Issued, issuer: ?Issued) !void {
        try addExt(cert.cert, ssl.NID_ext_key_usage, "critical,timeStamping");
        if (ssl.X509_sign(cert.cert, (issuer orelse cert).key, ssl.EVP_sha256()) <= 0) return error.TestPkiFailed;
    }

    fn addExt(x: *X509, nid: c_int, value: [*:0]const u8) !void {
        const ext = ssl.X509V3_EXT_conf_nid(null, null, nid, value) orelse return error.TestPkiFailed;
        defer ssl.X509_EXTENSION_free(ext);
        if (ssl.X509_add_ext(x, ext, -1) != 1) return error.TestPkiFailed;
    }
};

/// Sign `data` through `cert`'s MuPDF signer, as MuPDF does when saving
fn signThroughMuPdf(fz: *mc.fz_context, cert: Certificate, data: []const u8) ![]u8 {
    return signThroughMuPdfStamped(fz, cert, null, data);
}

/// As `signThroughMuPdf`, timestamped by `tsa` if given
fn signThroughMuPdfStamped(fz: *mc.fz_context, cert: Certificate, tsa: ?Tsa, data: []const u8) ![]u8 {
    const s = try cert.signer(tsa);
    defer mc.pdf_drop_signer(fz, s);
    const stm = try mupdf.call(fz, .fz_open_memory, .{ data.ptr, data.len });
    defer mc.fz_drop_stream(fz, stm);
    const room = s.*.max_digest_size.?(fz, s);
    const out = try std.testing.allocator.alloc(u8, room);
    errdefer std.testing.allocator.free(out);
    const n = s.*.create_digest.?(fz, s, stm, out.ptr, out.len);
    if (n <= 0 or @as(usize, @intCast(n)) > room) return error.SigningFailed;
    return std.testing.allocator.realloc(out, @intCast(n));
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
    try std.testing.expectEqualStrings("GARCÍA LÓPEZ MARÍA", withoutIdSuffix("GARCÍA LÓPEZ MARÍA - 12345678Z"));
    try std.testing.expectEqualStrings("Smith - Jones", withoutIdSuffix("Smith - Jones"));
    try std.testing.expectEqualStrings("Acme - R&D 2024", withoutIdSuffix("Acme - R&D 2024"));
    try std.testing.expectEqualStrings("Test Signer", withoutIdSuffix("Test Signer"));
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
    if (!loadLegacy() and !legacy_loaded.load(.acquire)) return error.SkipZigTest;
    const leaf = try TestPki.issue("Test", null, "digitalSignature", false);
    defer leaf.deinit();
    const file = TestPki.p12(leaf, &.{}, "secret", ssl.NID_pbe_WithSHA1And40BitRC2_CBC, true) catch return error.SkipZigTest;
    defer std.testing.allocator.free(file);
    const cert = try Certificate.open(file, "secret");
    cert.deinit();
}

/// Check `sig` against `data`, as MuPDF streams a signature's byte range
fn checkOver(fz: *mc.fz_context, sig: []const u8, data: []const u8) !Check {
    const stm = try mupdf.call(fz, .fz_open_memory, .{ data.ptr, data.len });
    defer mc.fz_drop_stream(fz, stm);
    return check(std.testing.allocator, fz, sig, stm);
}

/// A signature by `leaf`, issued by `issuers`, over `data`
fn testSignature(fz: *mc.fz_context, leaf: TestPki.Issued, issuers: []const *X509, data: []const u8) ![]u8 {
    return testSignatureStamped(fz, leaf, issuers, null, data);
}

/// As `testSignature`, timestamped by `tsa` if given
fn testSignatureStamped(fz: *mc.fz_context, leaf: TestPki.Issued, issuers: []const *X509, tsa: ?Tsa, data: []const u8) ![]u8 {
    const file = try TestPki.p12(leaf, issuers, "secret", 0, true);
    defer std.testing.allocator.free(file);
    const cert = try Certificate.open(file, "secret");
    defer cert.deinit();
    return signThroughMuPdfStamped(fz, cert, tsa, data);
}

/// A timestamp server answering in process, as OpenSSL's responder, with `server`'s
/// certificate, at `ago` seconds before now
const TestTsa = struct {
    var server: ?TestPki.Issued = null;
    var ago: c_long = 0;

    fn tsa() Tsa {
        return .{ .url = "test:", .io = undefined, .post = post };
    }

    fn post(_: std.Io, allocator: Allocator, _: []const u8, request: []const u8) anyerror![]u8 {
        const signer = server orelse return error.TimestampFailed;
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
        if (n <= 0) return error.TestPkiFailed;
        defer ssl.CRYPTO_free(out, null, 0);
        return allocator.dupe(u8, out[0..@intCast(n)]);
    }

    fn now(_: ?*ssl.TS_RESP_CTX, _: ?*anyopaque, sec: [*c]c_long, usec: [*c]c_long) callconv(.c) c_int {
        sec.* = @as(c_long, @intCast(nowSeconds())) - ago;
        usec.* = 0;
        return 1;
    }

    fn nowSeconds() i64 {
        return std.Io.Clock.real.now(std.Io.Threaded.global_single_threaded.io()).toSeconds();
    }

    fn unreachableServer(_: std.Io, _: Allocator, _: []const u8, _: []const u8) anyerror![]u8 {
        return error.ConnectionRefused;
    }
};

test "a timestamp says when a signature was made, so its certificate is judged then" {
    if (comptime !available) return error.SkipZigTest;
    const ctx = mupdf.Ctx.init(0) orelse return error.OutOfMemory;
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
    TestTsa.server = server;
    defer TestTsa.server = null;

    const sig = try testSignatureStamped(fz, leaf, &.{root.cert}, TestTsa.tsa(), data);
    defer std.testing.allocator.free(sig);
    const now = try checkOver(fz, sig, data);
    defer now.deinit(std.testing.allocator);
    try std.testing.expect(now.intact);
    try std.testing.expectEqual(Trust.trusted, now.trust);
    try std.testing.expect(now.timestamp.?.holds);
    try std.testing.expectEqualStrings("Test Timestamp Server", now.timestamp.?.server);

    // Signed a day and a half ago, while its certificate was valid, which ran out since
    try TestPki.expire(leaf, root);
    TestTsa.ago = 36 * std.time.s_per_hour;
    defer TestTsa.ago = 0;
    const earlier = try testSignatureStamped(fz, leaf, &.{root.cert}, TestTsa.tsa(), data);
    defer std.testing.allocator.free(earlier);
    const then = try checkOver(fz, earlier, data);
    defer then.deinit(std.testing.allocator);
    try std.testing.expect(then.timestamp.?.holds);
    try std.testing.expectEqual(Trust.trusted, then.trust);
    try std.testing.expect(then.timestamp.?.time < TestTsa.nowSeconds() - std.time.s_per_day);

    // Untimestamped, it's judged now
    const plain = try testSignature(fz, leaf, &.{root.cert}, data);
    defer std.testing.allocator.free(plain);
    const unstamped = try checkOver(fz, plain, data);
    defer unstamped.deinit(std.testing.allocator);
    try std.testing.expectEqual(null, unstamped.timestamp);
    try std.testing.expectEqual(Trust.expired, unstamped.trust);
}

test "a timestamp from a server not trusted doesn't hold, and the signature is judged now" {
    if (comptime !available) return error.SkipZigTest;
    const ctx = mupdf.Ctx.init(0) orelse return error.OutOfMemory;
    defer ctx.deinit();
    const fz = mupdf.context(ctx);
    const data = "The parties agree to the terms below.";

    const server = try TestPki.issue("Unknown Timestamp Server", null, "critical,digitalSignature", false);
    defer server.deinit();
    try TestPki.forTimestamping(server, null);
    const leaf = try TestPki.issue("Test Signer", null, "critical,digitalSignature", false);
    defer leaf.deinit();
    TestTsa.server = server;
    defer TestTsa.server = null;
    const sig = try testSignatureStamped(fz, leaf, &.{}, TestTsa.tsa(), data);
    defer std.testing.allocator.free(sig);
    const result = try checkOver(fz, sig, data);
    defer result.deinit(std.testing.allocator);
    try std.testing.expect(result.intact);
    try std.testing.expect(!result.timestamp.?.holds);
    try std.testing.expectEqual(Trust.self_signed, result.trust);
}

test "a signature is made without its timestamp when the server fails, which the signer says" {
    if (comptime !available) return error.SkipZigTest;
    const ctx = mupdf.Ctx.init(0) orelse return error.OutOfMemory;
    defer ctx.deinit();
    const fz = mupdf.context(ctx);
    const data = "The parties agree to the terms below.";

    const leaf = try TestPki.issue("Test Signer", null, "critical,digitalSignature", false);
    defer leaf.deinit();
    const file = try TestPki.p12(leaf, &.{}, "secret", 0, true);
    defer std.testing.allocator.free(file);
    const cert = try Certificate.open(file, "secret");
    defer cert.deinit();
    const s = try cert.signer(.{ .url = "test:", .io = undefined, .post = TestTsa.unreachableServer });
    defer mc.pdf_drop_signer(fz, s);
    const stm = try mupdf.call(fz, .fz_open_memory, .{ data.ptr, data.len });
    defer mc.fz_drop_stream(fz, stm);
    const out = try std.testing.allocator.alloc(u8, s.*.max_digest_size.?(fz, s));
    defer std.testing.allocator.free(out);
    const n = s.*.create_digest.?(fz, s, stm, out.ptr, out.len);
    try std.testing.expect(n > 0);
    try std.testing.expect(timestampFailed(s));
    const result = try checkOver(fz, out[0..@intCast(n)], data);
    defer result.deinit(std.testing.allocator);
    try std.testing.expect(result.intact);
    try std.testing.expectEqual(null, result.timestamp);
}

test "a signature checks intact over what it signed, and broken over anything else" {
    if (comptime !available) return error.SkipZigTest;
    const ctx = mupdf.Ctx.init(0) orelse return error.OutOfMemory;
    defer ctx.deinit();
    const fz = mupdf.context(ctx);
    const root = try TestPki.issue("Test Root CA", null, "critical,keyCertSign,cRLSign", true);
    defer root.deinit();
    const leaf = try TestPki.issue("GARCÍA LÓPEZ MARÍA - 12345678Z", root, "critical,digitalSignature,nonRepudiation", false);
    defer leaf.deinit();

    // More than one read's worth
    const data = try std.testing.allocator.alloc(u8, 200 * 1024);
    defer std.testing.allocator.free(data);
    for (data, 0..) |*b, i| b.* = @truncate(i *% 31);
    const sig = try testSignature(fz, leaf, &.{root.cert}, data);
    defer std.testing.allocator.free(sig);
    // As a signature field holds it, padded with zeros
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
    const ctx = mupdf.Ctx.init(0) orelse return error.OutOfMemory;
    defer ctx.deinit();
    const fz = mupdf.context(ctx);
    const data = "The parties agree to the terms below.";

    const own = try TestPki.issue("Test Signer", null, "critical,digitalSignature", false);
    defer own.deinit();
    const self_signed = try testSignature(fz, own, &.{}, data);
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
    const sig = try testSignature(fz, leaf, &.{ ca.cert, root.cert }, data);
    defer std.testing.allocator.free(sig);
    try trustForTesting(root.cert);
    const trusted = try checkOver(fz, sig, data);
    defer trusted.deinit(std.testing.allocator);
    try std.testing.expectEqual(Trust.trusted, trusted.trust);

    try TestPki.expire(leaf, ca);
    const late = try testSignature(fz, leaf, &.{ ca.cert, root.cert }, data);
    defer std.testing.allocator.free(late);
    const expired = try checkOver(fz, late, data);
    defer expired.deinit(std.testing.allocator);
    try std.testing.expect(expired.intact);
    try std.testing.expectEqual(Trust.expired, expired.trust);
}

test "a signature is trusted through an issuing authority trusted on its own, as the EU lists give" {
    if (comptime !available) return error.SkipZigTest;
    const ctx = mupdf.Ctx.init(0) orelse return error.OutOfMemory;
    defer ctx.deinit();
    const fz = mupdf.context(ctx);
    const data = "The parties agree to the terms below.";

    const root = try TestPki.issue("Untrusted Root CA", null, "critical,keyCertSign,cRLSign", true);
    defer root.deinit();
    const ca = try TestPki.issue("Listed Issuing CA", root, "critical,keyCertSign,cRLSign", true);
    defer ca.deinit();
    const leaf = try TestPki.issue("Test Signer", ca, "critical,digitalSignature,nonRepudiation", false);
    defer leaf.deinit();
    // The signature carries its root, which isn't trusted
    const sig = try testSignature(fz, leaf, &.{ ca.cert, root.cert }, data);
    defer std.testing.allocator.free(sig);
    try trustForTesting(ca.cert);
    const result = try checkOver(fz, sig, data);
    defer result.deinit(std.testing.allocator);
    try std.testing.expectEqual(Trust.trusted, result.trust);
}

test "the EU lists' authorities are read" {
    if (comptime !available) return error.SkipZigTest;
    const store = ssl.X509_STORE_new() orelse return error.OutOfMemory;
    defer ssl.X509_STORE_free(store);
    try addCerts(store, eu_trusted);
    const objs = ssl.X509_STORE_get0_objects(store);
    try std.testing.expect(stack.num(objs) > 0);
}

test "MuPDF's signer signs what it reads, as PAdES, with the issuers" {
    if (comptime !available) return error.SkipZigTest;
    const root = try TestPki.issue("Test Root CA", null, "critical,keyCertSign,cRLSign", true);
    defer root.deinit();
    const leaf = try TestPki.issue("Test Signer", root, "critical,digitalSignature,nonRepudiation", false);
    defer leaf.deinit();
    const file = try TestPki.p12(leaf, &.{root.cert}, "secret", 0, true);
    defer std.testing.allocator.free(file);
    const cert = try Certificate.open(file, "secret");
    defer cert.deinit();

    const ctx = mupdf.Ctx.init(0) orelse return error.OutOfMemory;
    defer ctx.deinit();
    const fz = mupdf.context(ctx);

    // More than one read's worth
    const data = try std.testing.allocator.alloc(u8, 200 * 1024);
    defer std.testing.allocator.free(data);
    for (data, 0..) |*b, i| b.* = @truncate(i *% 31);

    const sig = try signThroughMuPdf(fz, cert, data);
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
    if (Cms.no_signing_time != 0) try std.testing.expect(ssl.CMS_signed_get_attr_by_NID(si, ssl.NID_pkcs9_signingTime, -1) < 0);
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
    const ctx = mupdf.Ctx.init(0) orelse return error.OutOfMemory;
    defer ctx.deinit();
    const fz = mupdf.context(ctx);
    const s = try cert.signer(null);
    defer mc.pdf_drop_signer(fz, s);
    const dn = s.*.get_signing_name.?(fz, s) orelse return error.TestUnexpectedResult;
    defer mc.pdf_signature_drop_distinguished_name(fz, dn);
    try std.testing.expectEqualStrings("Test Signer", std.mem.span(dn.*.cn));
    try std.testing.expectEqualStrings("ES", std.mem.span(dn.*.c));
    try std.testing.expect(dn.*.o == null);
}
