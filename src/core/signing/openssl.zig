//! Shared OpenSSL wrapper helpers used across `signing`, `signing/revocation`, and `signing/tests`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const ssl = @import("openssl_c");

pub const available = @hasDecl(ssl, "CMS_sign");
pub const Key = if (available) ssl.EVP_PKEY else anyopaque;
pub const X509 = if (available) ssl.X509 else anyopaque;
pub const X509Stack = if (available) ssl.struct_stack_st_X509 else anyopaque;

pub fn parseX509(der: []const u8) ?*X509 {
    var p: [*c]const u8 = der.ptr;
    return ssl.d2i_X509(null, &p, std.math.cast(c_long, der.len) orelse return null);
}

pub fn parseCms(der: []const u8) ?*ssl.CMS_ContentInfo {
    var p: [*c]const u8 = der.ptr;
    return ssl.d2i_CMS_ContentInfo(null, &p, std.math.cast(c_long, der.len) orelse return null);
}

pub fn octets(s: ?*const ssl.ASN1_STRING) []const u8 {
    const data = ssl.ASN1_STRING_get0_data(s) orelse return &.{};
    const n = if (comptime @hasDecl(ssl, "ASN1_STRING_get_length")) ssl.ASN1_STRING_get_length(s) else ssl.ASN1_STRING_length(s);
    return data[0..@intCast(@max(0, n))];
}

pub fn epochSeconds(time: ?*const ssl.ASN1_TIME) i64 {
    const t = time orelse return 0;
    const epoch = ssl.ASN1_TIME_set(null, 0) orelse return 0;
    defer ssl.ASN1_TIME_free(epoch);
    var days: c_int = 0;
    var secs: c_int = 0;
    if (ssl.ASN1_TIME_diff(&days, &secs, epoch, t) != 1) return 0;
    return @as(i64, days) * std.time.s_per_day + secs;
}

pub fn ownDer(allocator: Allocator, out: [*c]u8, len: c_int, comptime fail: anytype) (error{OutOfMemory} || @TypeOf(fail))![]u8 {
    if (len <= 0) return fail;
    defer ssl.CRYPTO_free(out, null, 0);
    return allocator.dupe(u8, out[0..@intCast(len)]);
}

/// Direct `OPENSSL_sk_*` wrappers for OpenSSL `STACK_OF` macros that `translate-c` omits.
pub const stack = struct {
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

    pub fn of(x: *X509) error{OutOfMemory}!*X509Stack {
        const st = try new();
        if (ssl.OPENSSL_sk_push(@ptrCast(st), x) != 0) return st;
        ssl.OPENSSL_sk_free(@ptrCast(st));
        return error.OutOfMemory;
    }
};
