//! Certificate signatures: a key and its certificates from a PKCS#12 file (.p12, .pfx), and
//! MuPDF's signer interface over OpenSSL. Signatures are PAdES baseline: CMS, detached,
//! with the ESS signing-certificate-v2 attribute and no signing time, which PAdES keeps in
//! the signature dictionary's /M. MuPDF's own OpenSSL signer, which most builds leave
//! out, signs with SHA-1 and without the issuers, which validators now refuse.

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
    OutOfMemory,
};

const Key = if (available) ssl.EVP_PKEY else anyopaque;
const X509 = if (available) ssl.X509 else anyopaque;
const X509Stack = if (available) ssl.struct_stack_st_X509 else anyopaque;

/// Room left in the signature's placeholder past what a signature takes now, for an RFC 3161
/// timestamp later
const timestamp_room = 8 * 1024;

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
        if (key == null or leaf == null) {
            if (key) |k| ssl.EVP_PKEY_free(k);
            if (leaf) |l| ssl.X509_free(l);
            freeChain(chain);
            return if (key == null) error.NoKey else error.NoCertificate;
        }
        if (chain) |ch| if (stack.num(ch) == 0) {
            freeChain(ch);
            chain = null;
        };
        return .{ .key = key.?, .leaf = leaf.?, .chain = chain };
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
        const subject = ssl.X509_get_subject_name(self.leaf);
        const issuer = ssl.X509_get_issuer_name(self.leaf);
        const name = try nameEntry(allocator, subject, ssl.NID_commonName) orelse try allocator.dupeSentinel(u8, "", 0);
        errdefer allocator.free(name);
        const shown = try displayName(allocator, subject, name);
        errdefer allocator.free(shown);
        const issued_by = try nameEntry(allocator, issuer, ssl.NID_commonName) orelse
            try nameEntry(allocator, issuer, ssl.NID_organizationName) orelse
            try allocator.dupeSentinel(u8, "", 0);
        const usage = ssl.X509_get_key_usage(self.leaf);
        return .{
            .name = name,
            .display_name = shown,
            .issuer = issued_by,
            .not_before = epochSeconds(ssl.X509_get0_notBefore(self.leaf)),
            .not_after = epochSeconds(ssl.X509_get0_notAfter(self.leaf)),
            .for_signing = usage & (ssl.KU_DIGITAL_SIGNATURE | ssl.KU_NON_REPUDIATION) != 0,
        };
    }

    /// A signer for MuPDF's `pdf_sign_signature`, holding its own reference to the key and
    /// certificates; free with `pdf_drop_signer`
    pub fn signer(self: Certificate) Error!*mc.pdf_pkcs7_signer {
        if (comptime !available) return error.Unavailable;
        const s = try std.heap.c_allocator.create(Signer);
        errdefer std.heap.c_allocator.destroy(s);
        s.* = .{ .cert = try self.share(), .max_size = 0 };
        errdefer s.cert.deinit();
        // A signature's size doesn't depend on what it signs
        var dry: Cms = try .begin(s.cert);
        const empty = try dry.finish(std.heap.c_allocator);
        defer std.heap.c_allocator.free(empty);
        s.max_size = empty.len + timestamp_room;
        return &s.base;
    }
};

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

    /// The signature, DER-encoded; frees the rest
    fn finish(self: *Cms, allocator: Allocator) Error![]u8 {
        defer self.abandon();
        errdefer ssl.ERR_clear_error();
        if (ssl.CMS_dataFinal(self.cms, self.bio) != 1) return error.SigningFailed;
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
        var buf: [64 * 1024]u8 = undefined;
        while (true) {
            const n = mupdf.call(fz, .fz_read, .{ in, &buf, buf.len }) catch |e| {
                cms.abandon();
                return e;
            };
            if (n == 0) break;
            cms.write(buf[0..n]) catch |e| {
                cms.abandon();
                return e;
            };
        }
        return cms.finish(std.heap.c_allocator);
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
        _ = ssl.ASN1_INTEGER_set(ssl.X509_get_serialNumber(x), 1);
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

    fn addExt(x: *X509, nid: c_int, value: [*:0]const u8) !void {
        const ext = ssl.X509V3_EXT_conf_nid(null, null, nid, value) orelse return error.TestPkiFailed;
        defer ssl.X509_EXTENSION_free(ext);
        if (ssl.X509_add_ext(x, ext, -1) != 1) return error.TestPkiFailed;
    }
};

/// Sign `data` through `cert`'s MuPDF signer, as MuPDF does when saving
fn signThroughMuPdf(fz: *mc.fz_context, cert: Certificate, data: []const u8) ![]u8 {
    const s = try cert.signer();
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
    const s = try cert.signer();
    defer mc.pdf_drop_signer(fz, s);
    const dn = s.*.get_signing_name.?(fz, s) orelse return error.TestUnexpectedResult;
    defer mc.pdf_signature_drop_distinguished_name(fz, dn);
    try std.testing.expectEqualStrings("Test Signer", std.mem.span(dn.*.cn));
    try std.testing.expectEqualStrings("ES", std.mem.span(dn.*.c));
    try std.testing.expect(dn.*.o == null);
}
