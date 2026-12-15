//! Certificate signing and checking over OpenSSL, with a PKCS#12 file or a smart card.
//! Signatures are PAdES baseline: detached CMS with ESS signing-certificate-v2 and no
//! signing time, which goes in /M. MuPDF's own OpenSSL signer uses SHA-1 and leaves the
//! issuers out, which validators refuse.

const std = @import("std");
const Allocator = std.mem.Allocator;
const mc = @import("mupdf_c");
const ssl = @import("openssl_c");
const mupdf = @import("mupdf.zig");
pub const pkcs11 = @import("signing/pkcs11.zig");
pub const trusted_lists = @import("signing/trusted_lists.zig");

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
    OutOfMemory,
};

/// The timestamp server couldn't be reached or gave no token for the signature
pub const StampError = error{ TimestampFailed, OutOfMemory };

/// A deferred signer's signature, from `signLater`
pub const Later = struct {
    /// DER-encoded; caller frees
    der: []u8,
    timestamp_failed: bool,
};

/// `signer`'s signature over what `source.next(buf)` reads until 0, timestamped by `url`
/// if given and reachable. Blocks on the card and the network: on any thread.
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

const Key = if (available) ssl.EVP_PKEY else anyopaque;
const X509 = if (available) ssl.X509 else anyopaque;
const X509Stack = if (available) ssl.struct_stack_st_X509 else anyopaque;
const OcspResponse = if (available) ssl.OCSP_BASICRESP else anyopaque;
const Crl = if (available) ssl.X509_CRL else anyopaque;

/// Placeholder room past a dry run's signature, for a timestamp token and its certificates
const spare_room: usize = 16 * 1024;

/// The network, for timestamp servers and certificates' issuers
pub const Online = struct {
    io: std.Io,
    /// GET `url`, or POST `post` to it, giving the 200 answer's body
    fetch: *const fn (io: std.Io, allocator: Allocator, url: []const u8, post: ?Post) anyerror![]u8 = httpFetch,

    /// As `fetch`; null if the network or the server failed
    pub fn ask(online: Online, allocator: Allocator, url: []const u8, post: ?Post) error{OutOfMemory}!?[]u8 {
        return online.fetch(online.io, allocator, url, post) catch |e|
            if (e == error.OutOfMemory) error.OutOfMemory else null;
    }
};

pub const Post = struct { body: []const u8, content_type: []const u8 };

/// Stopping work on another thread: what it waits on from the network is canceled
pub const Stop = struct {
    io: std.Io,
    event: std.Io.Event = .unset,
    state: std.atomic.Value(State) = .init(.running),

    const State = enum(u8) {
        running,
        /// Between `hold` and `release`
        held,
        /// Set while held: stopped on `release`
        due,
        stopped,
    };

    pub fn init(io: std.Io) Stop {
        return .{ .io = io };
    }

    /// From any thread: stopped now, else, while held, once released; whether now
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

    /// Not to stop until `release`, so the work is either kept or stopped, never both;
    /// false if stopped already
    pub fn hold(stop: *Stop) bool {
        return stop.state.cmpxchgStrong(.running, .held, .acq_rel, .acquire) == null;
    }

    pub fn release(stop: *Stop) void {
        if (stop.state.cmpxchgStrong(.held, .running, .acq_rel, .acquire) == null) return;
        // Set meanwhile
        stop.state.store(.stopped, .release);
        stop.event.set(stop.io);
    }

    /// `function(args)`, its network waits failing with `error.Canceled` once set; a card's
    /// call runs on. Blocks, so a UI calls it on another thread.
    pub fn run(stop: *Stop, function: anytype, args: std.meta.ArgsTuple(@TypeOf(function))) @typeInfo(@TypeOf(function)).@"fn".return_type.? {
        const Result = @typeInfo(@TypeOf(function)).@"fn".return_type.?;
        const Either = union(enum) { done: Result, stopped: std.Io.Cancelable!void };
        var buf: [2]Either = undefined;
        var select: std.Io.Select(Either) = .init(stop.io, &buf);
        select.concurrent(.done, function, args) catch return @call(.auto, function, args);
        select.concurrent(.stopped, std.Io.Event.wait, .{ &stop.event, stop.io }) catch {};
        // A thread of the caller's own, never canceled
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

/// The most a server's answer may be: a timestamp token or an issuer's list is far smaller
const max_http_bytes: usize = 16 * 1024 * 1024;

/// Collects a response, failing once it passes `limit`
const CappedWriter = struct {
    allocator: Allocator,
    list: std.ArrayList(u8) = .empty,
    limit: usize,
    interface: std.Io.Writer,

    fn init(allocator: Allocator, limit: usize, buf: []u8) CappedWriter {
        return .{
            .allocator = allocator,
            .limit = limit,
            .interface = .{ .vtable = &.{ .drain = drain }, .buffer = buf },
        };
    }

    fn deinit(self: *CappedWriter) void {
        self.list.deinit(self.allocator);
    }

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *CappedWriter = @fieldParentPtr("interface", w);
        var total = w.end;
        for (data[0 .. data.len - 1]) |s| total +|= s.len;
        total +|= data[data.len - 1].len *| splat;
        if (self.list.items.len +| total > self.limit) return error.WriteFailed;
        self.list.ensureUnusedCapacity(self.allocator, total) catch return error.WriteFailed;
        self.list.appendSliceAssumeCapacity(w.buffered());
        w.end = 0;
        var written: usize = 0;
        for (data[0 .. data.len - 1]) |s| {
            self.list.appendSliceAssumeCapacity(s);
            written += s.len;
        }
        const last = data[data.len - 1];
        for (0..splat) |_| {
            self.list.appendSliceAssumeCapacity(last);
            written += last.len;
        }
        return written;
    }
};

fn httpFetch(io: std.Io, allocator: Allocator, url: []const u8, post: ?Post) anyerror![]u8 {
    var client: std.http.Client = .{ .allocator = allocator, .io = io };
    defer client.deinit();
    var buf: [4096]u8 = undefined;
    var out: CappedWriter = .init(allocator, max_http_bytes, &buf);
    defer out.deinit();
    const headers = [_]std.http.Header{.{ .name = "Content-Type", .value = if (post) |p| p.content_type else "" }};
    const result = try client.fetch(.{
        .location = .{ .url = url },
        .method = if (post != null) .POST else .GET,
        .payload = if (post) |p| p.body else null,
        .extra_headers = if (post != null) &headers else &.{},
        .response_writer = &out.interface,
    });
    if (result.status != .ok) return error.HttpFailed;
    try out.interface.flush();
    return out.list.toOwnedSlice(allocator);
}

/// What a signer asks the network for
pub const SignerOptions = struct {
    /// Asks the issuers for revocation status to keep; none without
    online: ?Online = null,
};

/// A signer from `Certificate.signer`, for MuPDF; free with `releaseSigner`
pub const Prepared = *mc.pdf_pkcs7_signer;

pub fn releaseSigner(signer: Prepared) void {
    if (comptime !available) return;
    Signer.drop(null, signer);
}

/// Signing with a certificate its issuer says was revoked
pub const SignerError = Error || error{Revoked};

pub const CardError = Error || pkcs11.Error;

/// The signing certificates on the cards present, through `module`, else the default one
pub fn cardCertificates(allocator: Allocator, module: ?[]const u8) CardError![]pkcs11.Found {
    if (comptime !available) return error.Unavailable;
    return cardCertificatesOf(allocator, try pkcs11.load(module));
}

fn cardCertificatesOf(allocator: Allocator, module: *pkcs11.Module) CardError![]pkcs11.Found {
    defer ssl.ERR_clear_error();
    const all = try pkcs11.certificates(allocator, module);
    errdefer allocator.free(all);
    // Authorities first, kept by what they issued on their card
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

/// Its key may sign documents (non-repudiation), not only log in
fn forDocuments(x: *X509) bool {
    return ssl.X509_get_key_usage(x) & ssl.KU_NON_REPUDIATION != 0;
}

/// What `found`'s certificate says of its holder and itself, before logging in
pub fn cardInfo(allocator: Allocator, found: *const pkcs11.Found) Error!Info {
    if (comptime !available) return error.Unavailable;
    const x = parseX509(found.der) orelse return error.NoCertificate;
    defer ssl.X509_free(x);
    return certInfo(allocator, x);
}

/// A RFC 7512 URI naming `found`, to find it again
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

/// A CMS signature, read up to its own length: the rest may be padding
fn parseCms(der: []const u8) ?*ssl.CMS_ContentInfo {
    var p: [*c]const u8 = der.ptr;
    return ssl.d2i_CMS_ContentInfo(null, &p, std.math.cast(c_long, der.len) orelse return null);
}

/// A private key, its certificate and the issuers' certificates that came with it
/// Where a certificate's private key is
const PrivateKey = union(enum) {
    file: *Key,
    card: *pkcs11.Key,
};

pub const Certificate = struct {
    key: PrivateKey,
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
        return .{ .key = .{ .file = k }, .leaf = l, .chain = chain };
    }

    /// `found`'s certificate, its key on the card, logged in to with `pin`, null for the
    /// reader's keypad or none; the authorities' certificates on the same card are its chain
    pub fn openCard(found: *const pkcs11.Found, pin: ?[]const u8) CardError!Certificate {
        if (comptime !available) return error.Unavailable;
        defer ssl.ERR_clear_error();
        const leaf = parseX509(found.der) orelse return error.NoCertificate;
        errdefer ssl.X509_free(leaf);
        const algorithm: pkcs11.Algorithm = switch (ssl.EVP_PKEY_get_base_id(ssl.X509_get0_pubkey(leaf) orelse return error.NoCertificate)) {
            ssl.EVP_PKEY_RSA => .rsa,
            ssl.EVP_PKEY_EC => .ecdsa,
            else => return error.NoKey,
        };
        // The authorities on the card, as found with it
        var chain: ?*X509Stack = null;
        errdefer freeChain(chain);
        for (found.issuers) |der| if (parseX509(der)) |x| try stack.pushNew(&chain, x);
        const key = try pkcs11.Key.open(found, algorithm, pin);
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

    /// Another reference to the same key and certificates; `deinit` both
    pub fn share(self: Certificate) Error!Certificate {
        const chain = if (self.chain) |ch| ssl.X509_chain_up_ref(ch) orelse return error.OutOfMemory else null;
        switch (self.key) {
            .file => |k| _ = ssl.EVP_PKEY_up_ref(k),
            .card => |k| _ = k.keep(),
        }
        _ = ssl.X509_up_ref(self.leaf);
        return .{ .key = self.key, .leaf = self.leaf, .chain = chain };
    }

    /// What the certificate says of its holder and itself
    pub fn info(self: Certificate, allocator: Allocator) Error!Info {
        if (comptime !available) return error.Unavailable;
        return certInfo(allocator, self.leaf);
    }

    /// A signer for MuPDF's `pdf_sign_signature`, holding its own reference to the key and
    /// certificates, asking the issuers now. MuPDF saves a placeholder with it, which
    /// `signLater` signs off the thread saving. Free with `pdf_drop_signer`.
    pub fn signer(self: Certificate, opts: SignerOptions) SignerError!*mc.pdf_pkcs7_signer {
        if (comptime !available) return error.Unavailable;
        const gpa = std.heap.c_allocator;
        const s = try gpa.create(Signer);
        errdefer gpa.destroy(s);
        s.* = .{ .cert = try self.share(), .max_size = 0 };
        errdefer s.cert.deinit();
        if (opts.online) |online| {
            const kept = try keepRevocation(gpa, online, &s.cert);
            s.revocation = kept.archive;
            s.revocation_failed = kept.failed;
        }
        errdefer if (s.revocation) |r| gpa.free(r);
        // A signature's size doesn't depend on what it signs
        var dry: Cms = try .begin(s.cert, s.revocation);
        const empty = try dry.finish(gpa, null, .dry);
        defer gpa.free(empty);
        s.max_size = empty.len + spare_room;
        return &s.base;
    }
};

/// Whether `signer` signs without revocation status, as an issuer couldn't be reached
pub fn revocationFailed(signer: *mc.pdf_pkcs7_signer) bool {
    if (comptime !available) return false;
    return Signer.from(signer).revocation_failed;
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
        .for_documents = forDocuments(leaf),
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
    /// For signing documents (non-repudiation), not only for logging in
    for_documents: bool,

    pub fn deinit(self: Info, allocator: Allocator) void {
        allocator.free(self.name);
        allocator.free(self.display_name);
        allocator.free(self.issuer);
    }
};

/// Whether detached CMS `der` signs `data` with the certificate it carries; its issuer
/// isn't checked
pub fn verifyDetached(der: []const u8, data: []const u8) Error!bool {
    if (comptime !available) return error.Unavailable;
    defer ssl.ERR_clear_error();
    const cms = parseCms(der) orelse return false;
    defer ssl.CMS_ContentInfo_free(cms);
    const bio = ssl.BIO_new_mem_buf(data.ptr, std.math.cast(c_int, data.len) orelse return error.OutOfMemory) orelse return error.OutOfMemory;
    defer _ = ssl.BIO_free(bio);
    return ssl.CMS_verify(cms, null, null, bio, null, ssl.CMS_BINARY | ssl.CMS_NO_SIGNER_CERT_VERIFY) == 1;
}

/// Whether CMS `der` names `cert` as its signer; whether it holds isn't checked
pub fn signedBy(der: []const u8, cert: Certificate) bool {
    if (comptime !available) return false;
    defer ssl.ERR_clear_error();
    const cms = parseCms(der) orelse return false;
    defer ssl.CMS_ContentInfo_free(cms);
    const si = firstSignerInfo(cms) orelse return false;
    return ssl.CMS_SignerInfo_cert_cmp(si, cert.leaf) == 0;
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
    revocation: Revocation = .{},

    /// Its certificate was revoked before it signed, as far as can be told
    pub fn revoked(self: Check) bool {
        return self.revocation.status == .revoked;
    }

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

/// Whether a signature's certificates were revoked, as their issuers said
pub const Revocation = struct {
    status: Status = .unchecked,
    /// When one was revoked: with `good`, after the signature was made
    revoked_at: ?i64 = null,
    /// All of it came in the file, so it checks offline, after the certificates expire
    stored: bool = false,

    pub const Status = enum {
        /// None was revoked when it signed
        good,
        revoked,
        /// An issuer couldn't be asked, or said nothing
        unknown,
        /// Not asked: nothing came in the file, and checking wasn't to go online
        unchecked,
    };
};

/// What checking a signature may use besides it
pub const CheckOptions = struct {
    /// The file's DSS, borrowed
    stored: ?*const Stored = null,
    /// Ask the issuers when the file doesn't say
    online: ?Online = null,
};

/// Certificates and revocation answers, decoded once: a file's DSS or a signature's own
pub const Stored = struct {
    certs: std.ArrayList(*X509) = .empty,
    ocsps: std.ArrayList(*OcspResponse) = .empty,
    crls: std.ArrayList(*Crl) = .empty,

    pub const Kind = enum { cert, ocsp, crl };

    /// `der` decoded and kept, unless it's not a `kind`
    pub fn add(self: *Stored, allocator: Allocator, kind: Kind, der: []const u8) error{OutOfMemory}!void {
        if (comptime !available) return;
        defer ssl.ERR_clear_error();
        switch (kind) {
            .cert => {
                const x = parseX509(der) orelse return;
                errdefer ssl.X509_free(x);
                try self.certs.append(allocator, x);
            },
            .ocsp => {
                const basic = ocspBasic(der) orelse return;
                errdefer ssl.OCSP_BASICRESP_free(basic);
                try self.ocsps.append(allocator, basic);
            },
            .crl => {
                const crl = parseCrl(der) orelse return;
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

    /// What any answer says of `c`, issued by `issuer`
    fn about(self: *const Stored, c: *X509, issuer: *X509) ?Said {
        for (self.ocsps.items) |b| if (ocspSays(b, c, issuer)) |s| return s;
        for (self.crls.items) |crl| if (crlSays(crl, c, issuer)) |s| return s;
        return null;
    }
};

/// Check `der`, a detached CMS signature, against what `in` reads: MuPDF's stream over a
/// signature's byte range, read through, not into memory
pub fn check(allocator: Allocator, fz: *mc.fz_context, der: []const u8, in: *mc.fz_stream, opts: CheckOptions) Error!Check {
    if (comptime !available) return error.Unavailable;
    defer ssl.ERR_clear_error();
    // Read up to its own length: the rest of the field is padding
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
    // Asked only of chains to a trusted root
    const revocation: Revocation = if ((trust == .trusted or trust == .expired) and chain != null)
        try revocationOf(allocator, si, chain.?, at, opts)
    else
        .{};
    return .{ .intact = intact, .trust = trust, .signer = info, .timestamp = stamp, .revocation = revocation };
}

fn firstSignerInfo(cms: *ssl.CMS_ContentInfo) ?*ssl.CMS_SignerInfo {
    const infos = ssl.CMS_get0_SignerInfos(cms) orelse return null;
    if (stack.num(infos) < 1) return null;
    return @ptrCast(@alignCast(ssl.OPENSSL_sk_value(@ptrCast(infos), 0) orelse return null));
}

/// The bytes of `s`
fn octets(s: ?*const ssl.ASN1_STRING) []const u8 {
    const data = ssl.ASN1_STRING_get0_data(s) orelse return &.{};
    const n = if (comptime @hasDecl(ssl, "ASN1_STRING_get_length")) ssl.ASN1_STRING_get_length(s) else ssl.ASN1_STRING_length(s);
    return data[0..@intCast(@max(0, n))];
}

/// The certificate `cms`'s first signer signed with, among `certs`
fn signerCert(cms: *ssl.CMS_ContentInfo, certs: ?*X509Stack) ?*X509 {
    const si = firstSignerInfo(cms) orelse return null;
    const cs = certs orelse return null;
    for (0..stack.num(cs)) |i| {
        const x: *X509 = @ptrCast(@alignCast(ssl.OPENSSL_sk_value(@ptrCast(cs), @intCast(i)) orelse continue));
        if (ssl.CMS_SignerInfo_cert_cmp(si, x) == 0) return x;
    }
    return null;
}

/// How far a certificate is trusted, and the chain built to tell; caller frees `chain`
const TrustCheck = struct { trust: Trust, chain: ?*X509Stack };

/// Whether `leaf` leads to a trusted root, through `certs`, and is in its time at `at`,
/// seconds since 1970, else now, together with the chain built; caller frees `chain`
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

/// Trust the EU Trusted Lists' authorities of each country `chain` names, fetched
/// once a process; whether any has a list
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

/// Trust the authorities in `pem`, for `trusted_lists.load`
fn addToTrustStore(pem: []const u8) Error!void {
    try addCerts(try trustStore(), pem);
}

// ---- Revocation: OCSP (RFC 6960) and CRLs, kept in the signature as Acrobat does ----

/// adbe-revocationInfoArchival, Adobe's signed attribute; caller frees
fn archivalObject() ?*ssl.ASN1_OBJECT {
    return ssl.OBJ_txt2obj("1.2.840.113583.1.1.8", 1);
}

/// An issuer's word on a certificate
const Said = struct {
    /// When it was revoked; null if it wasn't
    revoked_at: ?i64,
};

/// Asking an issuer online
const Asked = union(enum) {
    /// The certificate names nowhere to ask
    nowhere,
    /// Nothing usable came back
    failed,
    /// Its answer, DER-encoded
    said: struct { said: Said, der: []u8, kind: enum { ocsp, crl } },
};

/// The issuers' answers on a signature's certificates, DER-encoded, borrowed: for
/// `archiveDer`
const Archive = struct {
    ocsps: std.ArrayList([]const u8) = .empty,
    crls: std.ArrayList([]const u8) = .empty,

    fn deinit(self: *Archive, allocator: Allocator) void {
        self.ocsps.deinit(allocator);
        self.crls.deinit(allocator);
    }
};

/// The revocation status of `cert`'s chain, asked online, as an archive to keep; null if
/// no issuer answers. Adds the issuers found to `cert`'s chain.
fn keepRevocation(allocator: Allocator, online: Online, cert: *Certificate) SignerError!struct { archive: ?[]u8, failed: bool } {
    const chain = try chainOf(cert.leaf, cert.chain);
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

/// Push each certificate of `chain` but the first onto `cert`'s chain, unless there
fn carryIssuers(cert: *Certificate, chain: *X509Stack) Error!void {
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

/// `leaf` and its issuers as far as they're found, trusted or not; free with
/// `stack.freeX509s`
fn chainOf(leaf: *X509, untrusted: ?*X509Stack) Error!*X509Stack {
    const ctx = ssl.X509_STORE_CTX_new() orelse return error.OutOfMemory;
    defer ssl.X509_STORE_CTX_free(ctx);
    if (ssl.X509_STORE_CTX_init(ctx, try trustStore(), leaf, untrusted) != 1) return error.OutOfMemory;
    _ = ssl.X509_verify_cert(ctx);
    ssl.ERR_clear_error();
    return ssl.X509_STORE_CTX_get1_chain(ctx) orelse error.OutOfMemory;
}

const Pair = struct { cert: *X509, issuer: *X509 };

/// Each certificate of `chain` with its issuer, roots left out; caller frees
fn chainPairs(allocator: Allocator, chain: *X509Stack) error{OutOfMemory}![]Pair {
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

/// Each of `pairs`' issuers asked at once, into `out`, as long; whatever it says, free
/// each answer's DER
fn askAll(allocator: Allocator, online: Online, pairs: []const Pair, out: []Error!Asked) void {
    const Ask = struct {
        fn into(a: Allocator, o: Online, pair: Pair, result: *Error!Asked) void {
            result.* = askIssuer(a, o, pair.cert, pair.issuer);
        }
    };
    @memset(out, .failed);
    var group: std.Io.Group = .init;
    for (pairs, out) |pair, *result| group.async(online.io, Ask.into, .{ allocator, online, pair, result });
    // Canceled, those not asked yet stay failed
    group.await(online.io) catch group.cancel(online.io);
}

/// Whether `chain` was revoked by `at`, else now: as `si` keeps, the DSS, else online
fn revocationOf(allocator: Allocator, si: *ssl.CMS_SignerInfo, chain: *X509Stack, at: ?i64, opts: CheckOptions) Error!Revocation {
    var kept: Stored = .{};
    defer kept.deinit(allocator);
    try archived(allocator, si, &kept);

    const pairs = try chainPairs(allocator, chain);
    defer allocator.free(pairs);
    if (pairs.len == 0) return .{};
    var result: Revocation = .{ .status = .good, .stored = true };
    const said = try allocator.alloc(?Said, pairs.len);
    defer allocator.free(said);
    // Those said nothing of, and where they are in `pairs`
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
        // Revoked after the timestamp: signed before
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

/// Issuers' answers fetched this process, kept a while: a document checked again, as
/// after saving it, or certificates sharing a CRL, don't ask again
const answer_cache = struct {
    const max_age_s = 30 * std.time.s_per_min;
    var lock: mupdf.Mutex = .{};
    /// The oldest written over when full
    var entries: [32]?Entry = @splat(null);

    const Entry = struct { key: Digest, der: []u8, at: i64 };
    const Digest = [std.crypto.hash.sha2.Sha256.digest_length]u8;

    /// What's asked of `url`, about `c` unless null, as a CRL is the same for all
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

    /// A copy of what was kept under `k`, if fresh
    fn get(allocator: Allocator, io: std.Io, k: Digest) error{OutOfMemory}!?[]u8 {
        lock.lock();
        defer lock.unlock();
        for (entries) |e| if (e) |entry| if (std.mem.eql(u8, &entry.key, &k) and now(io) - entry.at < max_age_s) {
            return try allocator.dupe(u8, entry.der);
        };
        return null;
    }

    fn clear() void {
        lock.lock();
        defer lock.unlock();
        for (&entries) |*e| if (e.*) |entry| {
            std.heap.c_allocator.free(entry.der);
            e.* = null;
        };
    }

    /// Keep a copy of `der` under `k`; skipped without memory
    fn put(io: std.Io, k: Digest, der: []const u8) void {
        const copy = std.heap.c_allocator.dupe(u8, der) catch return;
        lock.lock();
        defer lock.unlock();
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

/// Ask `c`'s issuer whether it was revoked: OCSP first, else its CRL
fn askIssuer(allocator: Allocator, online: Online, c: *X509, issuer: *X509) Error!Asked {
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
        const der = cached orelse try online.ask(allocator, url, null) orelse return .failed;
        if (parseCrl(der)) |crl| {
            defer ssl.X509_CRL_free(crl);
            if (crlSays(crl, c, issuer)) |s| {
                if (cached == null) answer_cache.put(online.io, k, der);
                return .{ .said = .{ .said = s, .der = der, .kind = .crl } };
            }
        }
        allocator.free(der);
    }
    return if (tried) .failed else .nowhere;
}

fn askOcsp(allocator: Allocator, online: Online, url: []const u8, c: *X509, issuer: *X509) Error!?Asked {
    const k = answer_cache.key(url, c);
    const cached = try answer_cache.get(allocator, online.io, k);
    const der = cached orelse try fetchOcsp(allocator, online, url, c, issuer) orelse return null;
    if (ocspBasic(der)) |basic| {
        defer ssl.OCSP_BASICRESP_free(basic);
        if (ocspSays(basic, c, issuer)) |s| {
            if (cached == null) answer_cache.put(online.io, k, der);
            return .{ .said = .{ .said = s, .der = der, .kind = .ocsp } };
        }
    }
    allocator.free(der);
    return null;
}

/// Ask the OCSP responder at `url` of `c`, issued by `issuer`: its response, owned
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
    const body = ownDer(allocator, out, len, error.OutOfMemory) catch return error.OutOfMemory;
    defer allocator.free(body);
    return online.ask(allocator, url, .{ .body = body, .content_type = "application/ocsp-request" });
}

/// The answer in OCSP response `der`, if it's a successful one; free with
/// OCSP_BASICRESP_free
fn ocspBasic(der: []const u8) ?*OcspResponse {
    var p: [*c]const u8 = der.ptr;
    const resp = ssl.d2i_OCSP_RESPONSE(null, &p, std.math.cast(c_long, der.len) orelse return null) orelse return null;
    defer ssl.OCSP_RESPONSE_free(resp);
    if (ssl.OCSP_response_status(resp) != ssl.OCSP_RESPONSE_STATUS_SUCCESSFUL) return null;
    return ssl.OCSP_response_get1_basic(resp);
}

/// What OCSP answer `basic` says of `c`, of any age, if signed by `issuer` or a responder
/// it authorized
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
            ssl.V_OCSP_CERTSTATUS_REVOKED => .{ .revoked_at = epochSeconds(revoked) },
            else => null,
        };
    }
    return null;
}

/// Whether `basic` was signed by `issuer`, or by a responder it issued for OCSP
fn ocspSignedFor(basic: *ssl.OCSP_BASICRESP, issuer: *X509) bool {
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

fn parseCrl(der: []const u8) ?*Crl {
    var p: [*c]const u8 = der.ptr;
    return ssl.d2i_X509_CRL(null, &p, std.math.cast(c_long, der.len) orelse return null);
}

/// What `crl` says of `c`, if `issuer` signed it
fn crlSays(crl: *Crl, c: *X509, issuer: *X509) ?Said {
    if (ssl.X509_NAME_cmp(ssl.X509_CRL_get_issuer(crl), ssl.X509_get_issuer_name(c)) != 0) return null;
    if (ssl.X509_CRL_verify(crl, ssl.X509_get0_pubkey(issuer)) != 1) {
        ssl.ERR_clear_error();
        return null;
    }
    var entry: ?*ssl.X509_REVOKED = null;
    // 2 is an entry taken off hold
    if (ssl.X509_CRL_get0_by_cert(crl, &entry, c) == 1) return .{ .revoked_at = epochSeconds(ssl.X509_REVOKED_get0_revocationDate(entry)) };
    return .{ .revoked_at = null };
}

/// Where `c`'s issuer answers OCSP, over HTTP, in `buf`
fn ocspUrl(c: *X509, buf: []u8) ?[]const u8 {
    const urls = ssl.X509_get1_ocsp(c) orelse return null;
    defer ssl.X509_email_free(urls);
    for (0..stack.num(urls)) |i| {
        const url: [*:0]const u8 = @ptrCast(ssl.OPENSSL_sk_value(@ptrCast(urls), @intCast(i)) orelse continue);
        if (webUrl(std.mem.span(url), buf)) |u| return u;
    }
    return null;
}

/// Where `c`'s issuer publishes its CRL, over HTTP, in `buf`
fn crlUrl(c: *X509, buf: []u8) ?[]const u8 {
    const points: *ssl.struct_stack_st_DIST_POINT = @ptrCast(ssl.X509_get_ext_d2i(c, ssl.NID_crl_distribution_points, null, null) orelse return null);
    defer ssl.CRL_DIST_POINTS_free(points);
    for (0..stack.num(points)) |i| {
        const dp: *ssl.DIST_POINT = @ptrCast(@alignCast(ssl.OPENSSL_sk_value(@ptrCast(points), @intCast(i)) orelse continue));
        const name = dp.distpoint orelse continue;
        // A full name, not one relative to the issuer's
        if (name.*.type != 0) continue;
        const names = name.*.name.fullname orelse continue;
        for (0..stack.num(names)) |j| {
            const gn: *ssl.GENERAL_NAME = @ptrCast(@alignCast(ssl.OPENSSL_sk_value(@ptrCast(names), @intCast(j)) orelse continue));
            if (gn.type != ssl.GEN_URI) continue;
            if (webUrl(octets(gn.d.uniformResourceIdentifier), buf)) |u| return u;
        }
    }
    return null;
}

/// `url` in `buf`, if HTTP or HTTPS and it fits
fn webUrl(url: []const u8, buf: []u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, url, "http://") and !std.mem.startsWith(u8, url, "https://")) return null;
    if (url.len > buf.len) return null;
    @memcpy(buf[0..url.len], url);
    return buf[0..url.len];
}

/// The answers `si` keeps in Adobe's attribute, into `answers`
fn archived(allocator: Allocator, si: *ssl.CMS_SignerInfo, answers: *Stored) Error!void {
    const obj = archivalObject() orelse return error.OutOfMemory;
    defer ssl.ASN1_OBJECT_free(obj);
    const i = ssl.CMS_signed_get_attr_by_OBJ(si, obj, -1);
    if (i < 0) return;
    const value = ssl.X509_ATTRIBUTE_get0_type(ssl.CMS_signed_get_attr(si, i), 0) orelse return;
    if (ssl.ASN1_TYPE_get(value) != ssl.V_ASN1_SEQUENCE) return;
    var der = octets(value.*.value.sequence);
    const archive = der_.next(&der) orelse return;
    if (archive.tag != der_.sequence) return;
    var parts = archive.body;
    while (der_.next(&parts)) |part| {
        var inside = part.body;
        const list = der_.next(&inside) orelse continue;
        if (list.tag != der_.sequence) continue;
        var items = list.body;
        while (der_.next(&items)) |item| switch (part.tag) {
            der_.context(0) => try answers.add(allocator, .crl, item.whole),
            der_.context(1) => try answers.add(allocator, .ocsp, item.whole),
            else => {},
        };
    }
}

/// Adobe's RevocationInfoArchival: SEQUENCE { crl [0] SEQUENCE OF CertificateList,
/// ocsp [1] SEQUENCE OF OCSPResponse }; OpenSSL has no type for it
fn archiveDer(allocator: Allocator, answers: Archive) Error![]u8 {
    const lists = [_]struct { u8, []const []const u8 }{ .{ der_.context(0), answers.crls.items }, .{ der_.context(1), answers.ocsps.items } };
    var size: usize = 0;
    for (lists) |l| if (l[1].len > 0) {
        size += der_.size(der_.size(der_.total(l[1])));
    };
    var out: std.Io.Writer.Allocating = try .initCapacity(allocator, der_.size(size));
    errdefer out.deinit();
    const w = &out.writer;
    der_.header(w, der_.sequence, size) catch return error.OutOfMemory;
    for (lists) |l| if (l[1].len > 0) {
        const inner = der_.total(l[1]);
        der_.header(w, l[0], der_.size(inner)) catch return error.OutOfMemory;
        der_.header(w, der_.sequence, inner) catch return error.OutOfMemory;
        for (l[1]) |item| w.writeAll(item) catch return error.OutOfMemory;
    };
    return out.toOwnedSlice() catch error.OutOfMemory;
}

/// Just enough DER for Adobe's archive: definite lengths, one-byte tags
const der_ = struct {
    const sequence = 0x30;
    const set = 0x31;

    fn context(n: u8) u8 {
        return 0xa0 | n;
    }

    const Tlv = struct { tag: u8, body: []const u8, whole: []const u8 };

    /// The element `bytes` starts with, then moved past it; null if none whole
    fn next(bytes: *[]const u8) ?Tlv {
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

    /// An element's size with `len` bytes inside
    fn size(len: usize) usize {
        var n: usize = 0;
        var rest = len;
        while (rest > 0) : (rest >>= 8) n += 1;
        return 1 + 1 + (if (len < 0x80) 0 else n) + len;
    }

    fn total(items: []const []const u8) usize {
        var n: usize = 0;
        for (items) |i| n += i.len;
        return n;
    }

    fn header(w: *std.Io.Writer, tag: u8, len: usize) std.Io.Writer.Error!void {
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

// ---- Timestamps (RFC 3161), over a signature's value: PAdES B-T ----

/// Have `stamp`'s server timestamp the first signature of `cms`, made but not yet encoded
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

/// A request for a token over SHA-256 `imprint`, with the server's certificate, DER-encoded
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

/// The token of `response`, DER-encoded, if granted over `imprint` with `nonce`; whether
/// its server is trusted is for checking to say
fn tokenOf(allocator: Allocator, response: []const u8, imprint: *const [32]u8, nonce: u64) StampError![]u8 {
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
    return ownDer(allocator, out, len, error.TimestampFailed);
}

/// A copy of the `len` bytes OpenSSL encoded at `out`, which it frees; `fail` if it
/// encoded none
fn ownDer(allocator: Allocator, out: [*c]u8, len: c_int, comptime fail: anytype) (error{OutOfMemory} || @TypeOf(fail))![]u8 {
    if (len <= 0) return fail;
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
    var digest: [ssl.EVP_MAX_MD_SIZE]u8 = undefined;
    var len: c_uint = 0;
    if (ssl.EVP_Digest(value.ptr, value.len, &digest, &len, md, null) != 1) return false;

    const store = try trustStore();
    const ctx = ssl.TS_VERIFY_CTX_new() orelse return error.OutOfMemory;
    defer ssl.TS_VERIFY_CTX_free(ctx);
    // The context frees both
    const imprint: [*]u8 = @ptrCast(ssl.CRYPTO_memdup(&digest, len, null, 0) orelse return error.OutOfMemory);
    // The setters take a long, 32 bits on Windows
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

var trust_lock: mupdf.Mutex = .{};
var trust_store: ?*ssl.X509_STORE = null;
var stream_method: ?*ssl.BIO_METHOD = null;

/// What signatures are trusted by: the system's roots, for any purpose, as OpenSSL finds
/// them, and the EU Trusted Lists' authorities fetched, which are mostly not roots. Kept
/// for the process's life.
fn trustStore() Error!*ssl.X509_STORE {
    trust_lock.lock();
    defer trust_lock.unlock();
    if (trust_store) |s| return s;
    const s = ssl.X509_STORE_new() orelse return error.OutOfMemory;
    errdefer ssl.X509_STORE_free(s);
    // Without system roots nothing is trusted, which checking then says
    _ = ssl.X509_STORE_set_default_paths(s);
    // A chain may end at a listed authority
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
        if (ssl.X509_STORE_add_cert(store, x) != 1) {
            if (ssl.ERR_GET_REASON(ssl.ERR_peek_last_error()) == ssl.X509_R_CERT_ALREADY_IN_HASH_TABLE) {
                ssl.ERR_clear_error();
                continue;
            }
            return error.OutOfMemory;
        }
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
    si: *ssl.CMS_SignerInfo,
    md: *const ssl.EVP_MD,
    hash: *ssl.EVP_MD_CTX,
    cert: Certificate,

    // Signing time left out: PAdES keeps it in /M
    const flags = ssl.CMS_DETACHED | ssl.CMS_BINARY | ssl.CMS_PARTIAL | ssl.CMS_NOSMIMECAP | ssl.CMS_CADES;

    /// Signed by `cert`, keeping `revocation`, an archive `archiveDer` made, if given.
    /// OpenSSL builds it around the public key; `finish` signs, as a card's key can't be
    /// OpenSSL's.
    fn begin(cert: Certificate, revocation: ?[]const u8) Error!Cms {
        errdefer ssl.ERR_clear_error();
        const public = ssl.X509_get0_pubkey(cert.leaf) orelse return error.SigningFailed;
        // The key's default digest: SHA-256 for RSA and EC keys
        const cms = ssl.CMS_sign(cert.leaf, public, cert.chain, null, flags) orelse return error.SigningFailed;
        errdefer ssl.CMS_ContentInfo_free(cms);
        const si = firstSignerInfo(cms) orelse return error.SigningFailed;
        if (revocation) |r| {
            const obj = archivalObject() orelse return error.OutOfMemory;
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

    /// `.dry` measures: a placeholder as long as the signature could be, the card not asked
    const Mode = enum { sign, dry };

    /// The signature, DER-encoded, timestamped by `stamp`'s server if given, which says
    /// whether that failed; frees the rest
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
        // Signed without it if the server fails, which the signer then says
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

/// What a signer signs: its signed attributes as a DER SET OF, sorted as DER sorts them
fn signedAttributes(allocator: Allocator, si: *ssl.CMS_SignerInfo) Error![]u8 {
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
    const inner = der_.total(parts.items);
    var out: std.Io.Writer.Allocating = try .initCapacity(allocator, der_.size(inner));
    errdefer out.deinit();
    der_.header(&out.writer, der_.set, inner) catch return error.OutOfMemory;
    for (parts.items) |p| out.writer.writeAll(p) catch return error.OutOfMemory;
    return out.toOwnedSlice() catch error.OutOfMemory;
}

/// `cert`'s signature of `tbs`, hashed with `md`: PKCS#1 v1.5 for RSA, DER for ECDSA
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

/// PKCS#1's DigestInfo for `digest`, made with `md`, which RSA signs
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

/// A card's ECDSA signature, r then s, as DER's ECDSA-Sig-Value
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

/// A signer's timestamp server, and whether it failed the last signature
const Stamp = struct {
    url: [:0]const u8,
    online: Online,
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
    /// The issuers' word on the certificates, kept in each signature
    revocation: ?[]u8 = null,
    /// An issuer that had a word couldn't be reached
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

    /// A placeholder of zeros, which MuPDF pads to the room kept, for `signLater`
    fn createDigest(_: ?*mc.fz_context, _: [*c]mc.pdf_pkcs7_signer, _: ?*mc.fz_stream, digest: [*c]u8, digest_len: usize) callconv(.c) c_int {
        if (digest == null or digest_len == 0) return 0;
        digest[0] = 0;
        return 1;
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

/// OpenSSL's STACK_OF calls are macros translate-c can't follow: these call what they expand to
const stack = struct {
    fn num(s: anytype) usize {
        return @intCast(@max(0, ssl.OPENSSL_sk_num(@ptrCast(s))));
    }

    fn freeX509s(s: anytype) void {
        ssl.OPENSSL_sk_pop_free(@ptrCast(s), @ptrCast(&ssl.X509_free));
    }

    fn x509(s: anytype, i: usize) *X509 {
        return @ptrCast(@alignCast(ssl.OPENSSL_sk_value(@ptrCast(s), @intCast(i)).?));
    }

    fn new() error{OutOfMemory}!*X509Stack {
        return @ptrCast(ssl.OPENSSL_sk_new_null() orelse return error.OutOfMemory);
    }

    /// `x` onto `s`, whose it is from then; freed if it can't be
    fn push(s: *X509Stack, x: *X509) error{OutOfMemory}!void {
        if (ssl.OPENSSL_sk_push(@ptrCast(s), x) != 0) return;
        ssl.X509_free(x);
        return error.OutOfMemory;
    }

    /// As `push`, making the stack first if there is none
    fn pushNew(s: *?*X509Stack, x: *X509) error{OutOfMemory}!void {
        const st = s.* orelse new() catch {
            ssl.X509_free(x);
            return error.OutOfMemory;
        };
        s.* = st;
        try push(st, x);
    }

    /// A stack of only `x`, borrowed; free with OPENSSL_sk_free
    fn of(x: *X509) error{OutOfMemory}!*X509Stack {
        const st = try new();
        if (ssl.OPENSSL_sk_push(@ptrCast(st), x) != 0) return st;
        ssl.OPENSSL_sk_free(@ptrCast(st));
        return error.OutOfMemory;
    }
};

var legacy_state: enum { unloaded, loaded, missing } = .unloaded;

/// Load OpenSSL's legacy provider once a process; false if it isn't installed
fn loadLegacy() bool {
    trust_lock.lock();
    defer trust_lock.unlock();
    if (legacy_state == .unloaded) {
        legacy_state = if (ssl.OSSL_PROVIDER_try_load(null, "legacy", 1) != null) .loaded else .missing;
    }
    return legacy_state == .loaded;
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
        return ownDer(std.testing.allocator, out, n, error.TestPkiFailed);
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
        return issueKey(ssl.EVP_PKEY_Q_keygen(null, null, "EC", @as([*:0]const u8, "P-256")) orelse return error.TestPkiFailed, cn, entries, issuer, usage, ca);
    }

    /// As `issue`, with an RSA key
    pub fn issueRsa(cn: [*:0]const u8, issuer: ?Issued, usage: [*:0]const u8) !Issued {
        return issueKey(ssl.EVP_PKEY_Q_keygen(null, null, "RSA", @as(usize, 2048)) orelse return error.TestPkiFailed, cn, &.{}, issuer, usage, false);
    }

    /// Owns `key`, even when it fails
    fn issueKey(key: *Key, cn: [*:0]const u8, entries: []const [2][*:0]const u8, issuer: ?Issued, usage: [*:0]const u8, ca: bool) !Issued {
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
        try resign(cert, issuer);
    }

    /// Make `cert` valid from `seconds` ago, as `issuer` (itself without) signs it again
    pub fn backdate(cert: Issued, issuer: ?Issued, seconds: c_long) !void {
        _ = ssl.X509_gmtime_adj(ssl.X509_getm_notBefore(cert.cert), -seconds);
        try resign(cert, issuer);
    }

    /// Make `cert` a timestamp server's, as `issuer` (itself without) signs it again
    pub fn forTimestamping(cert: Issued, issuer: ?Issued) !void {
        try addExt(cert.cert, ssl.NID_ext_key_usage, "critical,timeStamping");
        try resign(cert, issuer);
    }

    /// Make `cert` an OCSP responder's, as `issuer` signs it again
    pub fn forOcsp(cert: Issued, issuer: Issued) !void {
        try addExt(cert.cert, ssl.NID_ext_key_usage, "OCSPSigning");
        try resign(cert, issuer);
    }

    /// Have `cert` name where `issuer` answers for it: an OCSP responder, a CRL, or both
    pub fn withIssuerUrls(cert: Issued, issuer: Issued, ocsp: bool, crl: bool) !void {
        if (ocsp) try addExt(cert.cert, ssl.NID_info_access, "OCSP;URI:http://ocsp.test/");
        if (crl) try addExt(cert.cert, ssl.NID_crl_distribution_points, "URI:http://crl.test/ca.crl");
        try resign(cert, issuer);
    }

    /// `issuer`'s CRL, listing `revoked` as revoked now, DER-encoded; caller frees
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
        return ownDer(std.testing.allocator, out, n, error.TestPkiFailed);
    }

    /// Sign `cert` again after a change, as `issuer`, itself without
    fn resign(cert: Issued, issuer: ?Issued) !void {
        if (ssl.X509_sign(cert.cert, (issuer orelse cert).key, ssl.EVP_sha256()) <= 0) return error.TestPkiFailed;
    }

    fn addExt(x: *X509, nid: c_int, value: [*:0]const u8) !void {
        const ext = ssl.X509V3_EXT_conf_nid(null, null, nid, value) orelse return error.TestPkiFailed;
        defer ssl.X509_EXTENSION_free(ext);
        if (ssl.X509_add_ext(x, ext, -1) != 1) return error.TestPkiFailed;
    }
};

/// What a test signature asks the network for: the issuers, and `url`'s timestamp
const TestSigning = struct {
    online: ?Online = null,
    url: ?[:0]const u8 = null,
};

/// Sign `data` with `cert`'s signer, as signing a saved file does, asking the network as
/// `opts` says; `failed` says if timestamping failed
fn testSign(cert: Certificate, opts: TestSigning, data: []const u8, failed: ?*bool) ![]u8 {
    const s = try cert.signer(.{ .online = opts.online });
    defer releaseSigner(s);
    var source: struct {
        rest: []const u8,
        fn next(self: *@This(), buf: []u8) error{}!usize {
            const n = @min(buf.len, self.rest.len);
            @memcpy(buf[0..n], self.rest[0..n]);
            self.rest = self.rest[n..];
            return n;
        }
    } = .{ .rest = data };
    const later = try signLater(std.testing.allocator, s, opts.online orelse TestNet.online(), opts.url, &source);
    if (failed) |f| f.* = later.timestamp_failed;
    return later.der;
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
    if (!loadLegacy()) return error.SkipZigTest;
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
    return check(std.testing.allocator, fz, sig, stm, .{});
}

/// As `checkOver`, as `opts` says
fn checkOverWith(fz: *mc.fz_context, sig: []const u8, data: []const u8, opts: CheckOptions) !Check {
    const stm = try mupdf.call(fz, .fz_open_memory, .{ data.ptr, data.len });
    defer mc.fz_drop_stream(fz, stm);
    return check(std.testing.allocator, fz, sig, stm, opts);
}

/// A signature by `leaf`, issued by `issuers`, over `data`
fn testSignature(leaf: TestPki.Issued, issuers: []const *X509, data: []const u8) ![]u8 {
    return testSignatureWith(leaf, issuers, .{}, data);
}

/// As `testSignature`, asking the network as `opts` says
fn testSignatureWith(leaf: TestPki.Issued, issuers: []const *X509, opts: TestSigning, data: []const u8) ![]u8 {
    const file = try TestPki.p12(leaf, issuers, "secret", 0, true);
    defer std.testing.allocator.free(file);
    const cert = try Certificate.open(file, "secret");
    defer cert.deinit();
    return testSign(cert, opts, data, null);
}

/// The network for tests, in process: a timestamp server at `ago` seconds before now, an
/// OCSP responder saying `revoked` was revoked `revoked_ago` ago, and a CRL
pub const TestNet = struct {
    pub var server: ?TestPki.Issued = null;
    pub var ago: c_long = 0;
    pub var ocsp_signer: ?TestPki.Issued = null;
    pub var revoked: ?*X509 = null;
    pub var revoked_ago: c_long = 0;
    pub var crl: ?[]const u8 = null;
    /// OCSP requests answered
    pub var asked: usize = 0;
    /// The EU's list of lists, and the list it names at `list_url`
    pub var lotl: ?[]const u8 = null;
    pub var list: ?[]const u8 = null;
    pub var lists_fetched: usize = 0;

    pub const list_url = "http://lists.test/li.xml";

    pub const tsa_url = "http://tsa.test/";

    pub fn online() Online {
        return .{ .io = std.testing.io, .fetch = fetch };
    }

    /// Timestamped, the issuers asked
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
        answer_cache.clear();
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
        return ownDer(allocator, out, n, error.TestPkiFailed);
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
        return ownDer(allocator, out, n, error.TestPkiFailed);
    }

    fn now(_: ?*ssl.TS_RESP_CTX, _: ?*anyopaque, sec: [*c]c_long, usec: [*c]c_long) callconv(.c) c_int {
        sec.* = @as(c_long, @intCast(nowSeconds())) - ago;
        usec.* = 0;
        return 1;
    }

    fn nowSeconds() i64 {
        return std.Io.Clock.real.now(std.Io.Threaded.global_single_threaded.io()).toSeconds();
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

    // Signed a day and a half ago, while its certificate was valid, which ran out since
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

    // Untimestamped, it's judged now
    const plain = try testSignature(leaf, &.{root.cert}, data);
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
    var failed = false;
    const sig = try testSign(cert, .{ .online = .{ .io = std.testing.io, .fetch = TestNet.down }, .url = TestNet.tsa_url }, data, &failed);
    defer std.testing.allocator.free(sig);
    try std.testing.expect(failed);
    const result = try checkOver(fz, sig, data);
    defer result.deinit(std.testing.allocator);
    try std.testing.expect(result.intact);
    try std.testing.expectEqual(null, result.timestamp);
}

/// A trusted root and a signer it issued, with TestNet answering for the root
const RevocationPki = struct {
    root: TestPki.Issued,
    leaf: TestPki.Issued,

    /// `root_cn` must be the test's own: roots trusted stay in the store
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

test "a signature keeps its issuer's word that its certificate isn't revoked, checked offline" {
    if (comptime !available) return error.SkipZigTest;
    const ctx = mupdf.Ctx.init(0) orelse return error.OutOfMemory;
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
    const ctx = mupdf.Ctx.init(0) orelse return error.OutOfMemory;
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
    const ctx = mupdf.Ctx.init(0) orelse return error.OutOfMemory;
    defer ctx.deinit();
    const pki = try RevocationPki.init("Revoked Signer Root CA", true, false);
    defer pki.deinit();
    TestNet.revoked = pki.leaf.cert;
    try std.testing.expectError(error.Revoked, testSignatureWith(pki.leaf, &.{pki.root.cert}, .{ .online = TestNet.online() }, "Terms."));
}

test "a signature keeping no word is checked online if asked, and said revoked" {
    if (comptime !available) return error.SkipZigTest;
    const ctx = mupdf.Ctx.init(0) orelse return error.OutOfMemory;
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
    const ctx = mupdf.Ctx.init(0) orelse return error.OutOfMemory;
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

    // Timestamped two hours ago, the responder down then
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
    const ctx = mupdf.Ctx.init(0) orelse return error.OutOfMemory;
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
    const ctx = mupdf.Ctx.init(0) orelse return error.OutOfMemory;
    defer ctx.deinit();
    const fz = mupdf.context(ctx);
    const data = "The parties agree to the terms below.";
    const pki = try RevocationPki.init("DSS Root CA", true, false);
    defer pki.deinit();

    const sig = try testSignature(pki.leaf, &.{pki.root.cert}, data);
    defer std.testing.allocator.free(sig);
    const answer = switch (try askIssuer(std.testing.allocator, TestNet.online(), pki.leaf.cert, pki.root.cert)) {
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
        answer_cache.clear();
        const asked = try askIssuer(std.testing.allocator, TestNet.online(), pki.leaf.cert, pki.root.cert);
        if (asked == .said) std.testing.allocator.free(asked.said.der);
        try std.testing.expectEqual(case[1], asked == .said);
    }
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
    const sig = try testSignature(leaf, &.{root.cert}, data);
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
    const sig = try testSignature(leaf, &.{ ca.cert, root.cert }, data);
    defer std.testing.allocator.free(sig);
    try trustForTesting(ca.cert);
    const result = try checkOver(fz, sig, data);
    defer result.deinit(std.testing.allocator);
    try std.testing.expectEqual(Trust.trusted, result.trust);
}

test "an authority its country's EU list grants is trusted once fetched, the list kept" {
    if (comptime !available) return error.SkipZigTest;
    const ctx = mupdf.Ctx.init(0) orelse return error.OutOfMemory;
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
    trusted_lists.setCacheDir(try std.fmt.bufPrint(&dir_buf, ".zig-cache/tmp/{s}/lists", .{tmp.sub_path}));
    defer trusted_lists.setCacheDir("");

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

    // More than one read's worth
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
    const ctx = mupdf.Ctx.init(0) orelse return error.OutOfMemory;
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

pub fn testDer(x: *X509) ![]u8 {
    var out: [*c]u8 = null;
    const n = ssl.i2d_X509(x, &out);
    return ownDer(std.testing.allocator, out, n, error.TestPkiFailed);
}

/// Signs `data` with `leaf`'s key on a `TestCard`, its PIN given; whether the signature
/// verifies, with `root` carried
fn testCardSigning(leaf: TestPki.Issued, root: TestPki.Issued, always: bool) !void {
    const alloc = std.testing.allocator;
    const leaf_der = try testDer(leaf.cert);
    defer alloc.free(leaf_der);
    const root_der = try testDer(root.cert);
    defer alloc.free(root_der);
    const card = pkcs11.TestCard.install(leaf.key, leaf_der, root_der);
    pkcs11.TestCard.always = always;

    const found = try cardCertificatesOf(alloc, card);
    defer pkcs11.freeFound(alloc, found);
    try std.testing.expectEqual(1, found.len);
    try std.testing.expectEqualStrings("Test Card", found[0].token);
    try std.testing.expectEqualStrings("42", found[0].serial);
    try std.testing.expectError(error.WrongPin, Certificate.openCard(&found[0], "0000"));
    const cert = try Certificate.openCard(&found[0], "1234");
    defer cert.deinit();

    const ctx = mupdf.Ctx.init(0) orelse return error.OutOfMemory;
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
