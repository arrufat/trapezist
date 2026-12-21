//! Certificates and signing keys on smart cards, through a PKCS#11 module loaded at run
//! time: OpenSC's, or p11-kit's proxy for every module the system registers

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;

pub const Error = error{
    /// The module can't be loaded, or isn't PKCS#11
    NoModule,
    /// The card was taken out, or the module failed
    TokenFailed,
    WrongPin,
    PinLocked,
    /// The card has no private key for the certificate
    NoKey,
    OutOfMemory,
};

/// The module to use when none is set: one that reaches the cards the system knows of
pub const default_modules: []const [:0]const u8 = switch (builtin.os.tag) {
    .windows => &.{ "opensc-pkcs11.dll", "C:\\Program Files\\OpenSC Project\\OpenSC\\pkcs11\\opensc-pkcs11.dll" },
    .macos => &.{ "/Library/OpenSC/lib/opensc-pkcs11.so", "/opt/homebrew/lib/opensc-pkcs11.so", "/usr/local/lib/opensc-pkcs11.so" },
    else => &.{ "p11-kit-proxy.so", "opensc-pkcs11.so" },
};

const Ulong = c_ulong;

// Windows packs PKCS#11 structures to 1 byte
fn al(comptime T: type) comptime_int {
    return if (builtin.os.tag == .windows) 1 else @alignOf(T);
}
const Ptr = ?*anyopaque;
const Fptr = ?*const anyopaque;

const Version = extern struct { major: u8, minor: u8 };

const Attribute = extern struct {
    type: Ulong align(al(Ulong)),
    value: Ptr align(al(Ptr)),
    len: Ulong align(al(Ulong)),
};

const Mechanism = extern struct {
    mechanism: Ulong align(al(Ulong)),
    parameter: Ptr align(al(Ptr)) = null,
    len: Ulong align(al(Ulong)) = 0,
};

const TokenInfo = extern struct {
    label: [32]u8,
    manufacturer: [32]u8,
    model: [16]u8,
    serial: [16]u8,
    flags: Ulong align(al(Ulong)),
    counts: [10]Ulong align(al(Ulong)),
    hardware: Version,
    firmware: Version,
    utc_time: [16]u8,
};

const InitArgs = extern struct {
    mutexes: [4]Fptr align(al(Fptr)) = @splat(null),
    flags: Ulong align(al(Ulong)),
    reserved: Ptr align(al(Ptr)) = null,
};

/// The 2.40 list; later versions only add to its end
const FunctionList = extern struct {
    version: Version,
    fns: [68]Fptr align(al(Fptr)),
};

const ok: Ulong = 0;
const rv_pin_incorrect: Ulong = 0xa0;
const rv_pin_invalid: Ulong = 0xa1;
const rv_pin_len_range: Ulong = 0xa2;
const rv_pin_locked: Ulong = 0xa4;
const rv_user_already_logged_in: Ulong = 0x100;
const rv_already_initialized: Ulong = 0x191;
const rv_not_supported: Ulong = 0x54;

const cka_class: Ulong = 0;
const cka_label: Ulong = 3;
const cka_value: Ulong = 0x11;
const cka_certificate_type: Ulong = 0x80;
const cka_id: Ulong = 0x102;
const cka_always_authenticate: Ulong = 0x202;
const cko_certificate: Ulong = 1;
const cko_private_key: Ulong = 3;
const ckc_x_509: Ulong = 0;
const cku_user: Ulong = 1;
const cku_context_specific: Ulong = 2;
const ckf_os_locking_ok: Ulong = 1 << 1;
const ckf_serial_session: Ulong = 1 << 2;
const ckf_login_required: Ulong = 1 << 2;
const ckf_protected_authentication_path: Ulong = 1 << 8;
const ckf_user_pin_locked: Ulong = 1 << 18;
const ckm_rsa_pkcs: Ulong = 1;
const ckm_ecdsa: Ulong = 0x1041;

const Fn = enum(u8) {
    initialize = 0,
    get_slot_list = 4,
    get_token_info = 6,
    open_session = 12,
    close_session = 13,
    login = 18,
    get_attribute_value = 24,
    find_objects_init = 26,
    find_objects = 27,
    find_objects_final = 28,
    sign_init = 42,
    sign = 43,

    fn Type(comptime f: Fn) type {
        return switch (f) {
            .initialize => fn (?*InitArgs) callconv(.c) Ulong,
            .get_slot_list => fn (u8, ?[*]Ulong, *Ulong) callconv(.c) Ulong,
            .get_token_info => fn (Ulong, *TokenInfo) callconv(.c) Ulong,
            .open_session => fn (Ulong, Ulong, Ptr, Fptr, *Ulong) callconv(.c) Ulong,
            .close_session => fn (Ulong) callconv(.c) Ulong,
            .login => fn (Ulong, Ulong, ?[*]const u8, Ulong) callconv(.c) Ulong,
            .get_attribute_value => fn (Ulong, Ulong, [*]Attribute, Ulong) callconv(.c) Ulong,
            .find_objects_init => fn (Ulong, ?[*]Attribute, Ulong) callconv(.c) Ulong,
            .find_objects => fn (Ulong, [*]Ulong, Ulong, *Ulong) callconv(.c) Ulong,
            .find_objects_final => fn (Ulong) callconv(.c) Ulong,
            .sign_init => fn (Ulong, *Mechanism, Ulong) callconv(.c) Ulong,
            .sign => fn (Ulong, [*]const u8, Ulong, ?[*]u8, *Ulong) callconv(.c) Ulong,
        };
    }
};

/// A loaded, initialized module, kept for the process: modules mind being unloaded
pub const Module = struct {
    /// Null for `TestCard`'s
    lib: ?Lib,
    list: *FunctionList,
    path: [:0]u8,

    fn call(m: *const Module, comptime f: Fn, args: anytype) Ulong {
        const p = m.list.fns[@backingInt(f)] orelse return rv_not_supported;
        const func: *const f.Type() = @ptrCast(p);
        return @call(.auto, func, args);
    }
};

/// `std.DynLib`, which has no Windows loader
const Lib = if (builtin.os.tag == .windows) struct {
    handle: *anyopaque,

    extern "kernel32" fn LoadLibraryW(name: [*:0]const u16) callconv(.winapi) ?*anyopaque;
    extern "kernel32" fn GetProcAddress(module: *anyopaque, name: [*:0]const u8) callconv(.winapi) ?*anyopaque;
    extern "kernel32" fn FreeLibrary(module: *anyopaque) callconv(.winapi) c_int;

    fn open(path: []const u8) error{ NoModule, OutOfMemory }!@This() {
        const wide = std.unicode.utf8ToUtf16LeAllocZ(std.heap.c_allocator, path) catch |e| switch (e) {
            error.InvalidUtf8 => return error.NoModule,
            error.OutOfMemory => return error.OutOfMemory,
        };
        defer std.heap.c_allocator.free(wide);
        return .{ .handle = LoadLibraryW(wide) orelse return error.NoModule };
    }

    fn close(lib: *@This()) void {
        _ = FreeLibrary(lib.handle);
    }

    fn lookup(lib: *@This(), comptime T: type, name: [:0]const u8) ?T {
        return @ptrCast(GetProcAddress(lib.handle, name) orelse return null);
    }
} else std.DynLib;

var modules_mutex: std.Io.Mutex = .init;
var modules: [4]?*Module = @splat(null);

/// The module at `path`, or the first of `default_modules` that loads if null
pub fn load(io: std.Io, path: ?[]const u8) Error!*Module {
    if (path) |p| return loadOne(io, p);
    for (default_modules) |p| return loadOne(io, p) catch continue;
    return error.NoModule;
}

fn loadOne(io: std.Io, path: []const u8) Error!*Module {
    modules_mutex.lockUncancelable(io);
    defer modules_mutex.unlock(io);
    for (modules) |slot| if (slot) |m| if (std.mem.eql(u8, m.path, path)) return m;
    const free = for (&modules) |*slot| {
        if (slot.* == null) break slot;
    } else return error.NoModule;

    var lib = Lib.open(path) catch return error.NoModule;
    errdefer lib.close();
    const get_list = lib.lookup(*const fn (*?*FunctionList) callconv(.c) Ulong, "C_GetFunctionList") orelse return error.NoModule;
    var list: ?*FunctionList = null;
    if (get_list(&list) != ok) return error.NoModule;
    const m = try std.heap.c_allocator.create(Module);
    errdefer std.heap.c_allocator.destroy(m);
    m.* = .{ .lib = lib, .list = list orelse return error.NoModule, .path = try std.heap.c_allocator.dupeSentinel(u8, path, 0) };
    errdefer std.heap.c_allocator.free(m.path);
    var args: InitArgs = .{ .flags = ckf_os_locking_ok };
    const rv = m.call(.initialize, .{&args});
    if (rv != ok and rv != rv_already_initialized) return error.NoModule;
    free.* = m;
    return m;
}

/// A certificate on a card
pub const Found = struct {
    module: *Module,
    slot: Ulong,
    /// The card's label and serial number, trimmed
    token: [:0]u8,
    serial: [:0]u8,
    /// The certificate's label on the card
    label: [:0]u8,
    id: []u8,
    der: []u8,
    /// The card wants a PIN
    login: bool,
    /// Typed on the reader's own keypad, not given
    pin_pad: bool,
    pin_locked: bool,
    /// For signing documents, as its key usage says; set by `signing.cardCertificates`
    for_documents: bool = false,
    /// The issuers' certificates on the card, DER; set by `signing.cardCertificates`
    issuers: []const []u8 = &.{},

    pub fn deinit(f: Found, allocator: Allocator) void {
        for (f.issuers) |d| allocator.free(d);
        allocator.free(f.issuers);
        allocator.free(f.token);
        allocator.free(f.serial);
        allocator.free(f.label);
        allocator.free(f.id);
        allocator.free(f.der);
    }
};

pub fn freeFound(allocator: Allocator, found: []Found) void {
    for (found) |f| f.deinit(allocator);
    allocator.free(found);
}

/// Every X.509 certificate on the cards present; readable without the PIN
pub fn certificates(allocator: Allocator, m: *Module) Error![]Found {
    var out: std.ArrayList(Found) = .empty;
    errdefer {
        for (out.items) |f| f.deinit(allocator);
        out.deinit(allocator);
    }
    var count: Ulong = 0;
    if (m.call(.get_slot_list, .{ 1, null, &count }) != ok) return error.TokenFailed;
    const slots = try allocator.alloc(Ulong, count);
    defer allocator.free(slots);
    if (m.call(.get_slot_list, .{ 1, slots.ptr, &count }) != ok) return error.TokenFailed;
    for (slots[0..@min(count, slots.len)]) |slot| {
        var info: TokenInfo = undefined;
        if (m.call(.get_token_info, .{ slot, &info }) != ok) continue;
        var session: Ulong = 0;
        if (m.call(.open_session, .{ slot, ckf_serial_session, null, null, &session }) != ok) continue;
        defer _ = m.call(.close_session, .{session});
        var class = cko_certificate;
        var kind = ckc_x_509;
        var template = [_]Attribute{
            .{ .type = cka_class, .value = &class, .len = @sizeOf(Ulong) },
            .{ .type = cka_certificate_type, .value = &kind, .len = @sizeOf(Ulong) },
        };
        const handles = findAll(allocator, m, session, &template) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
        defer allocator.free(handles);
        for (handles) |h| {
            const found = readCertificate(allocator, m, session, slot, &info, h) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => continue,
            } orelse continue;
            errdefer found.deinit(allocator);
            try out.append(allocator, found);
        }
    }
    return out.toOwnedSlice(allocator);
}

/// The certificate `h` on the card in `slot`, with its id and label; null if it has no value
fn readCertificate(allocator: Allocator, m: *Module, session: Ulong, slot: Ulong, info: *const TokenInfo, h: Ulong) Error!?Found {
    const der = (try attribute(allocator, m, session, h, cka_value)) orelse return null;
    errdefer allocator.free(der);
    const id = (try attribute(allocator, m, session, h, cka_id)) orelse try allocator.alloc(u8, 0);
    errdefer allocator.free(id);
    const label = try zeroEnded(allocator, (try attribute(allocator, m, session, h, cka_label)) orelse try allocator.alloc(u8, 0));
    errdefer allocator.free(label);
    const token = try allocator.dupeSentinel(u8, trimmed(&info.label), 0);
    errdefer allocator.free(token);
    const serial = try allocator.dupeSentinel(u8, trimmed(&info.serial), 0);
    errdefer allocator.free(serial);
    return .{
        .module = m,
        .slot = slot,
        .token = token,
        .serial = serial,
        .label = label,
        .id = id,
        .der = der,
        .login = info.flags & ckf_login_required != 0,
        .pin_pad = info.flags & ckf_protected_authentication_path != 0,
        .pin_locked = info.flags & ckf_user_pin_locked != 0,
    };
}

fn trimmed(field: []const u8) []const u8 {
    return std.mem.trimEnd(u8, field, " \x00");
}

fn zeroEnded(allocator: Allocator, bytes: []u8) error{OutOfMemory}![:0]u8 {
    defer allocator.free(bytes);
    return allocator.dupeSentinel(u8, trimmed(bytes), 0);
}

fn findAll(allocator: Allocator, m: *const Module, session: Ulong, template: []Attribute) Error![]Ulong {
    var out: std.ArrayList(Ulong) = .empty;
    errdefer out.deinit(allocator);
    const tlen = std.math.cast(Ulong, template.len) orelse return error.TokenFailed;
    if (m.call(.find_objects_init, .{ session, template.ptr, tlen }) != ok) return error.TokenFailed;
    defer _ = m.call(.find_objects_final, .{session});
    while (true) {
        var batch: [16]Ulong = undefined;
        var n: Ulong = 0;
        if (m.call(.find_objects, .{ session, &batch, @as(Ulong, batch.len), &n }) != ok) return error.TokenFailed;
        if (n == 0) break;
        try out.appendSlice(allocator, batch[0..@min(@as(usize, @intCast(n)), batch.len)]);
    }
    return out.toOwnedSlice(allocator);
}

/// `type`'s value on object `h`, or null if it has none
fn attribute(allocator: Allocator, m: *const Module, session: Ulong, h: Ulong, @"type": Ulong) Error!?[]u8 {
    var a = [_]Attribute{.{ .type = @"type", .value = null, .len = 0 }};
    if (m.call(.get_attribute_value, .{ session, h, &a, 1 }) != ok or a[0].len == std.math.maxInt(Ulong)) return null;
    if (a[0].len == 0) return try allocator.alloc(u8, 0);
    const bytes = try allocator.alloc(u8, @intCast(a[0].len));
    errdefer allocator.free(bytes);
    a[0].value = bytes.ptr;
    if (m.call(.get_attribute_value, .{ session, h, &a, 1 }) != ok) return error.TokenFailed;
    if (a[0].len > bytes.len) return error.TokenFailed;
    const got: usize = @intCast(a[0].len);
    if (got == bytes.len) return bytes;
    return try allocator.realloc(bytes, got);
}

pub const Algorithm = enum { rsa, ecdsa };

/// A card certificate's private key, logged in to; signs on any thread, one at a time
pub const Key = struct {
    module: *Module,
    session: Ulong,
    handle: Ulong,
    algorithm: Algorithm,
    /// Asks for the PIN before each signature, as qualified signing keys may
    always_authenticate: bool,
    /// Kept only for a key that asks for it before each signature; zeroed when freed
    pin: ?[]u8,
    io: std.Io,
    mutex: std.Io.Mutex = .init,
    refs: std.atomic.Value(u32) = .init(1),

    /// Logs in to `found`'s card with `pin`, null for its keypad or none
    pub fn open(io: std.Io, found: *const Found, algorithm: Algorithm, pin: ?[]const u8) Error!*Key {
        const m = found.module;
        if (found.pin_locked) return error.PinLocked;
        var session: Ulong = 0;
        if (m.call(.open_session, .{ found.slot, ckf_serial_session, null, null, &session }) != ok) return error.TokenFailed;
        errdefer _ = m.call(.close_session, .{session});
        if (found.login) try login(m, session, cku_user, pin);

        var class = cko_private_key;
        const id_len = std.math.cast(Ulong, found.id.len) orelse return error.TokenFailed;
        var template = [_]Attribute{
            .{ .type = cka_class, .value = &class, .len = @sizeOf(Ulong) },
            .{ .type = cka_id, .value = found.id.ptr, .len = id_len },
        };
        const gpa = std.heap.c_allocator;
        const handles = try findAll(gpa, m, session, &template);
        defer gpa.free(handles);
        if (handles.len == 0) return error.NoKey;
        const always = if (try attribute(gpa, m, session, handles[0], cka_always_authenticate)) |v| blk: {
            defer gpa.free(v);
            break :blk v.len > 0 and v[0] != 0;
        } else false;

        const key = try gpa.create(Key);
        errdefer gpa.destroy(key);
        key.* = .{
            .module = m,
            .session = session,
            .handle = handles[0],
            .algorithm = algorithm,
            .always_authenticate = always,
            .pin = if (always and pin != null) try gpa.dupe(u8, pin.?) else null,
            .io = io,
        };
        return key;
    }

    pub fn keep(key: *Key) *Key {
        _ = key.refs.fetchAdd(1, .monotonic);
        return key;
    }

    pub fn release(key: *Key) void {
        if (key.refs.fetchSub(1, .acq_rel) != 1) return;
        _ = key.module.call(.close_session, .{key.session});
        if (key.pin) |p| {
            std.crypto.secureZero(u8, p);
            std.heap.c_allocator.free(p);
        }
        std.heap.c_allocator.destroy(key);
    }

    /// The card's signature of `input`, an RSA DigestInfo or an ECDSA digest; caller frees
    pub fn sign(key: *Key, allocator: Allocator, input: []const u8) Error![]u8 {
        key.mutex.lockUncancelable(key.io);
        defer key.mutex.unlock(key.io);
        const m = key.module;
        const in_len = std.math.cast(Ulong, input.len) orelse return error.TokenFailed;
        var mech: Mechanism = .{ .mechanism = switch (key.algorithm) {
            .rsa => ckm_rsa_pkcs,
            .ecdsa => ckm_ecdsa,
        } };
        if (m.call(.sign_init, .{ key.session, &mech, key.handle }) != ok) return error.TokenFailed;
        var active = true;
        errdefer if (active) {
            var dummy_in: [1]u8 = .{0};
            var dummy_out: [1024]u8 = undefined;
            var dummy_len: Ulong = dummy_out.len;
            _ = m.call(.sign, .{ key.session, &dummy_in, 0, &dummy_out, &dummy_len });
        };
        if (key.always_authenticate) try login(m, key.session, cku_context_specific, key.pin);
        var len: Ulong = 0;
        if (m.call(.sign, .{ key.session, input.ptr, in_len, null, &len }) != ok) return error.TokenFailed;
        const out = try allocator.alloc(u8, @intCast(len));
        errdefer allocator.free(out);
        const rv = m.call(.sign, .{ key.session, input.ptr, in_len, out.ptr, &len });
        active = false;
        if (rv != ok or len > out.len) return error.TokenFailed;
        const got: usize = @intCast(len);
        if (got == out.len) return out;
        return allocator.realloc(out, got);
    }
};

fn login(m: *const Module, session: Ulong, user: Ulong, pin: ?[]const u8) Error!void {
    const rv = if (pin) |p|
        m.call(.login, .{ session, user, p.ptr, std.math.cast(Ulong, p.len) orelse return error.WrongPin })
    else
        m.call(.login, .{ session, user, null, 0 });
    return switch (rv) {
        ok, rv_user_already_logged_in => {},
        rv_pin_incorrect, rv_pin_invalid, rv_pin_len_range => error.WrongPin,
        rv_pin_locked => error.PinLocked,
        else => error.TokenFailed,
    };
}

/// In-process PKCS#11 test card fixture with a certificate, key, issuer, and PIN "1234".
pub const TestCard = if (builtin.is_test) TestCardImpl else @compileError("TestCard is test-only");

const TestCardImpl = struct {
    const ssl = @import("openssl_c");

    var key: ?*ssl.EVP_PKEY = null;
    var leaf: []const u8 = "";
    var issuer: []const u8 = "";
    /// The key asks for the PIN before each signature
    pub var always: bool = false;
    pub var signed: usize = 0;
    var logged_in = false;
    var context_login = false;
    var results: [3]Ulong = undefined;
    var found: usize = 0;
    var next: usize = 0;

    var list: FunctionList = .{ .version = .{ .major = 2, .minor = 40 }, .fns = @splat(null) };
    var module: Module = .{ .lib = null, .list = &list, .path = @constCast("test") };

    const id_leaf = "\x01";
    const id_issuer = "\x09";
    const h_leaf: Ulong = 1;
    const h_issuer: Ulong = 2;
    const h_key: Ulong = 3;

    /// The card, holding `k`, the key of certificate `leaf_der`, issued by `issuer_der`'s
    pub fn install(k: *ssl.EVP_PKEY, leaf_der: []const u8, issuer_der: []const u8) *Module {
        key = k;
        leaf = leaf_der;
        issuer = issuer_der;
        always = false;
        signed = 0;
        logged_in = false;
        set(.initialize, initialize);
        set(.get_slot_list, getSlotList);
        set(.get_token_info, getTokenInfo);
        set(.open_session, openSession);
        set(.close_session, closeSession);
        set(.login, loginFn);
        set(.get_attribute_value, getAttribute);
        set(.find_objects_init, findInit);
        set(.find_objects, findObjects);
        set(.find_objects_final, closeSession);
        set(.sign_init, signInit);
        set(.sign, signFn);
        return &module;
    }

    fn set(comptime f: Fn, comptime func: f.Type()) void {
        list.fns[@backingInt(f)] = @ptrCast(&func);
    }

    fn initialize(_: ?*InitArgs) callconv(.c) Ulong {
        return ok;
    }

    fn getSlotList(_: u8, slots: ?[*]Ulong, count: *Ulong) callconv(.c) Ulong {
        if (slots) |s| s[0] = 7;
        count.* = 1;
        return ok;
    }

    fn getTokenInfo(_: Ulong, info: *TokenInfo) callconv(.c) Ulong {
        info.* = std.mem.zeroes(TokenInfo);
        @memset(&info.label, ' ');
        @memcpy(info.label[0..9], "Test Card");
        @memset(&info.serial, ' ');
        @memcpy(info.serial[0..2], "42");
        info.flags = ckf_login_required;
        return ok;
    }

    fn openSession(_: Ulong, _: Ulong, _: Ptr, _: Fptr, session: *Ulong) callconv(.c) Ulong {
        session.* = 100;
        return ok;
    }

    fn closeSession(_: Ulong) callconv(.c) Ulong {
        return ok;
    }

    fn loginFn(_: Ulong, user: Ulong, pin: ?[*]const u8, len: Ulong) callconv(.c) Ulong {
        const p = pin orelse return rv_pin_incorrect;
        if (!std.mem.eql(u8, p[0..len], "1234")) return rv_pin_incorrect;
        if (user == cku_context_specific) context_login = true else logged_in = true;
        return ok;
    }

    fn findInit(_: Ulong, template: ?[*]Attribute, n: Ulong) callconv(.c) Ulong {
        var class: ?Ulong = null;
        var id: ?[]const u8 = null;
        for (template.?[0..n]) |a| {
            const bytes: [*]const u8 = @ptrCast(a.value.?);
            if (a.type == cka_class) class = std.mem.bytesToValue(Ulong, bytes[0..@sizeOf(Ulong)]);
            if (a.type == cka_id) id = bytes[0..a.len];
        }
        found = 0;
        next = 0;
        if (class == cko_certificate) {
            results[0] = h_leaf;
            results[1] = h_issuer;
            found = 2;
        } else if (class == cko_private_key and logged_in and (id == null or std.mem.eql(u8, id.?, id_leaf))) {
            results[0] = h_key;
            found = 1;
        }
        return ok;
    }

    fn findObjects(_: Ulong, out: [*]Ulong, max: Ulong, n: *Ulong) callconv(.c) Ulong {
        const count = @min(@as(usize, @intCast(max)), found - next);
        @memcpy(out[0..count], results[next .. next + count]);
        next += count;
        n.* = @intCast(count);
        return ok;
    }

    fn getAttribute(_: Ulong, h: Ulong, attrs: [*]Attribute, n: Ulong) callconv(.c) Ulong {
        const always_byte: []const u8 = if (always) "\x01" else "\x00";
        for (attrs[0..@intCast(n)]) |*a| {
            const value: ?[]const u8 = switch (a.type) {
                cka_value => if (h == h_leaf) leaf else if (h == h_issuer) issuer else null,
                cka_id => if (h == h_issuer) id_issuer else id_leaf,
                cka_label => if (h == h_issuer) "Issuer" else "Signing",
                cka_always_authenticate => if (h == h_key) always_byte else null,
                else => null,
            };
            const v = value orelse {
                a.len = std.math.maxInt(Ulong);
                continue;
            };
            if (a.value) |dest| @memcpy(@as([*]u8, @ptrCast(dest))[0..v.len], v);
            a.len = @intCast(v.len);
        }
        return ok;
    }

    fn signInit(_: Ulong, _: *Mechanism, h: Ulong) callconv(.c) Ulong {
        context_login = false;
        return if (h == h_key) ok else 0x82;
    }

    fn signFn(_: Ulong, data: [*]const u8, len: Ulong, out: ?[*]u8, out_len: *Ulong) callconv(.c) Ulong {
        if (always and !context_login) return 0x101;
        const k = key.?;
        const ec = ssl.EVP_PKEY_get_base_id(k) == ssl.EVP_PKEY_EC;
        const size: usize = if (ec) 64 else @intCast(ssl.EVP_PKEY_get_size(k));
        const dest = out orelse {
            out_len.* = @intCast(size);
            return ok;
        };
        const ctx = ssl.EVP_PKEY_CTX_new(k, null) orelse return 0x6;
        defer ssl.EVP_PKEY_CTX_free(ctx);
        if (ssl.EVP_PKEY_sign_init(ctx) != 1) return 0x6;
        if (!ec and ssl.EVP_PKEY_CTX_set_rsa_padding(ctx, ssl.RSA_PKCS1_PADDING) != 1) return 0x6;
        var buf: [512]u8 = undefined;
        var n: usize = buf.len;
        if (ssl.EVP_PKEY_sign(ctx, &buf, &n, data, @intCast(len)) != 1) return 0x6;
        if (ec) {
            // As cards give it: r then s
            var p: [*c]const u8 = &buf;
            const sig = ssl.d2i_ECDSA_SIG(null, &p, @intCast(n)) orelse return 0x6;
            defer ssl.ECDSA_SIG_free(sig);
            if (ssl.BN_bn2binpad(ssl.ECDSA_SIG_get0_r(sig), dest, 32) != 32 or ssl.BN_bn2binpad(ssl.ECDSA_SIG_get0_s(sig), dest + 32, 32) != 32) return 0x6;
        } else @memcpy(dest[0..n], buf[0..n]);
        out_len.* = @intCast(size);
        signed += 1;
        return ok;
    }
};
