//! The EU Trusted Lists' qualified authorities, which system roots mostly lack: a
//! country's fetched when a chain names it, and cached. Their XML signatures aren't
//! checked; they come over HTTPS from the hosts the EU's list of lists names.

const std = @import("std");
const Allocator = std.mem.Allocator;
const mc = @import("mupdf_c");
const mupdf = @import("../mupdf.zig");
const Online = @import("../signing.zig").Online;

pub const lotl_url = "https://ec.europa.eu/tools/lotl/eu-lotl.xml";
const qc_ca = "http://uri.etsi.org/TrstSvc/Svctype/CA/QC";
const granted = "http://uri.etsi.org/TrstSvc/TrustedList/Svcstatus/granted";
const tsl_mime = "application/vnd.etsi.tsl+xml";

/// A kept list older than this is fetched again, and used still if that fails
const max_age_s = 7 * std.time.s_per_day;

/// The countries with a list, as the list of lists names them
const territories = [_]*const [2]u8{
    "AT", "BE", "BG", "CY", "CZ", "DE", "DK", "EE", "EL", "ES", "FI", "FR", "HR", "HU", "IE",
    "IS", "IT", "LI", "LT", "LU", "LV", "MT", "NL", "NO", "PL", "PT", "RO", "SE", "SI", "SK",
};

/// The territory of `country`, a certificate name's C, if it has a list
pub fn territoryOf(country: []const u8) ?usize {
    // ISO 3166's GR is EL in the EU's lists
    const code = if (std.ascii.eqlIgnoreCase(country, "GR")) "EL" else country;
    for (territories, 0..) |t, i| if (std.ascii.eqlIgnoreCase(t, code)) return i;
    return null;
}

var lock: std.Io.Mutex = .init;
/// Held while the list of lists is fetched, so it is fetched once
var lotl_lock: std.Io.Mutex = .init;
/// Held while a territory loads, so another thread asking for it waits
var territory_locks: [territories.len]std.Io.Mutex = @splat(.init);
/// Territories loaded, or tried, this process
var tried: std.StaticBitSet(territories.len) = .empty;
/// Where each territory's list is, from the list of lists once it was read this process
var list_urls: ?[territories.len]?[]u8 = null;
var dir_buf: [1024]u8 = undefined;
var dir_len: usize = 0;

/// Keep fetched lists in `dir`; none are kept until set
pub fn setCacheDir(io: std.Io, dir: []const u8) void {
    lock.lockUncancelable(io);
    defer lock.unlock(io);
    if (dir.len > dir_buf.len) return;
    @memcpy(dir_buf[0..dir.len], dir);
    dir_len = dir.len;
}

/// `territory`'s authorities, PEM, to `on_pem`: cached if fresh, else fetched, else
/// cached stale. Once a process; waits while another thread loads it.
pub fn load(allocator: Allocator, fz: *mc.fz_context, online: Online, territory: usize, on_pem: anytype) @typeInfo(@TypeOf(on_pem)).@"fn".return_type.? {
    const io = online.io;
    territory_locks[territory].lock(io) catch return;
    defer territory_locks[territory].unlock(io);

    var local_dir: [dir_buf.len]u8 = undefined;
    var local_len: usize = 0;
    {
        lock.lockUncancelable(io);
        defer lock.unlock(io);
        if (tried.isSet(territory)) return;
        local_len = dir_len;
        @memcpy(local_dir[0..local_len], dir_buf[0..local_len]);
    }

    var path_buf: [dir_buf.len + 16]u8 = undefined;
    const path = if (local_len > 0) std.fmt.bufPrint(&path_buf, "{s}/eu-{s}.pem", .{ local_dir[0..local_len], territories[territory] }) catch unreachable else null;
    if (path) |p| if (fresh(io, p)) if (read(io, allocator, p)) |pem| {
        defer allocator.free(pem);
        try on_pem(io, pem);
        markTried(io, territory);
        return;
    };
    if (fetch(allocator, fz, online, territory)) |got| {
        if (got) |pem| {
            defer allocator.free(pem);
            if (path) |p| keep(io, p, pem);
            try on_pem(io, pem);
        }
        markTried(io, territory);
        return;
    } else |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Canceled => return,
        else => {},
    }
    if (path) |p| if (read(io, allocator, p)) |pem| {
        defer allocator.free(pem);
        try on_pem(io, pem);
    };
    markTried(io, territory);
}

/// `territory` loaded, or tried: not again this process
fn markTried(io: std.Io, territory: usize) void {
    lock.lockUncancelable(io);
    defer lock.unlock(io);
    tried.set(territory);
}

fn fresh(io: std.Io, path: []const u8) bool {
    const stat = std.Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return stat.mtime.durationTo(.now(io, .real)).toSeconds() < max_age_s;
}

fn read(io: std.Io, allocator: Allocator, path: []const u8) ?[]u8 {
    return std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(16 << 20)) catch null;
}

fn keep(io: std.Io, path: []const u8, pem: []const u8) void {
    var file = std.Io.Dir.cwd().createFileAtomic(io, path, .{ .make_path = true, .replace = true }) catch return;
    defer file.deinit(io);
    file.file.writeStreamingAll(io, pem) catch return;
    file.replace(io) catch {};
}

fn fetch(allocator: Allocator, fz: *mc.fz_context, online: Online, territory: usize) !?[]u8 {
    const url = blk: {
        try lotl_lock.lock(online.io);
        defer lotl_lock.unlock(online.io);
        if (list_urls == null) {
            const lotl = try online.fetch(online.io, allocator, lotl_url, null);
            defer allocator.free(lotl);
            list_urls = try listUrls(std.heap.c_allocator, fz, lotl);
        }
        break :blk list_urls.?[territory] orelse return null;
    };
    const list = try online.fetch(online.io, allocator, url, null);
    defer allocator.free(list);
    return authorities(allocator, fz, list);
}

/// Where the list of lists `lotl` says each territory's list is; caller frees each
fn listUrls(allocator: Allocator, fz: *mc.fz_context, lotl: []const u8) ![territories.len]?[]u8 {
    var urls: [territories.len]?[]u8 = @splat(null);
    errdefer for (urls) |u| if (u) |v| allocator.free(v);
    const xml = try mupdf.parseXml(fz, lotl, false);
    defer mc.fz_drop_xml(fz, xml);
    var it = mc.fz_xml_find_dfs(mc.fz_xml_root(xml), "OtherTSLPointer", null, null);
    while (it) |p| : (it = mc.fz_xml_find_next_dfs(p, "OtherTSLPointer", null, null)) {
        if (!std.mem.eql(u8, textIn(p, "MimeType"), tsl_mime)) continue;
        const t = territoryOf(textIn(p, "SchemeTerritory")) orelse continue;
        const url = textIn(p, "TSLLocation");
        if (urls[t] == null and url.len > 0) urls[t] = try allocator.dupe(u8, url);
    }
    return urls;
}

/// The authorities `list` grants, PEM; null if none. Caller frees.
fn authorities(allocator: Allocator, fz: *mc.fz_context, list: []const u8) !?[]u8 {
    const xml = try mupdf.parseXml(fz, list, false);
    defer mc.fz_drop_xml(fz, xml);
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var it = mc.fz_xml_find_dfs(mc.fz_xml_root(xml), "ServiceInformation", null, null);
    while (it) |info| : (it = mc.fz_xml_find_next_dfs(info, "ServiceInformation", null, null)) {
        if (!std.mem.eql(u8, text(mc.fz_xml_find_down(info, "ServiceTypeIdentifier")), qc_ca)) continue;
        if (!std.mem.eql(u8, text(mc.fz_xml_find_down(info, "ServiceStatus")), granted)) continue;
        const identity = mc.fz_xml_find_down(info, "ServiceDigitalIdentity") orelse continue;
        var cert = mc.fz_xml_find_dfs_top(identity, "X509Certificate", null, null, identity);
        while (cert) |x| : (cert = mc.fz_xml_find_next_dfs_top(x, "X509Certificate", null, null, identity)) {
            const b64 = text(x);
            if (b64.len == 0) continue;
            try writePem(&out.writer, b64);
        }
    }
    if (out.written().len == 0) return null;
    return try out.toOwnedSlice();
}

/// Base64 `b64`, as one PEM certificate, in lines of 64
fn writePem(w: *std.Io.Writer, b64: []const u8) std.Io.Writer.Error!void {
    try w.writeAll("-----BEGIN CERTIFICATE-----\n");
    var col: usize = 0;
    for (b64) |ch| {
        if (std.ascii.isWhitespace(ch)) continue;
        try w.writeByte(ch);
        col += 1;
        if (col == 64) {
            try w.writeByte('\n');
            col = 0;
        }
    }
    if (col > 0) try w.writeByte('\n');
    try w.writeAll("-----END CERTIFICATE-----\n");
}

/// The text of the first `tag` within `top`, trimmed
fn textIn(top: *mc.fz_xml, tag: [*:0]const u8) []const u8 {
    return text(mc.fz_xml_find_dfs_top(top, tag, null, null, top));
}

/// The text `element` holds, trimmed
fn text(element: ?*mc.fz_xml) []const u8 {
    const t = mc.fz_xml_text(mc.fz_xml_down(element)) orelse return "";
    return std.mem.trim(u8, std.mem.span(t), &std.ascii.whitespace);
}

/// For tests: a list of lists naming `url` for LI, and LI's list granting `der`; caller frees
pub fn testLists(allocator: Allocator, url: []const u8, b64: []const u8) !struct { lotl: []u8, list: []u8 } {
    const lotl = try std.fmt.allocPrint(allocator,
        \\<?xml version="1.0" encoding="UTF-8"?>
        \\<tsl:TrustServiceStatusList xmlns:tsl="http://uri.etsi.org/02231/v2#" xmlns:ns3="http://uri.etsi.org/02231/v2/additionaltypes#">
        \\<tsl:SchemeInformation><tsl:PointersToOtherTSL>
        \\<tsl:OtherTSLPointer><tsl:TSLLocation>http://elsewhere.test/li.pdf</tsl:TSLLocation><tsl:AdditionalInformation>
        \\<tsl:OtherInformation><tsl:SchemeTerritory>LI</tsl:SchemeTerritory></tsl:OtherInformation>
        \\<tsl:OtherInformation><ns3:MimeType>application/pdf</ns3:MimeType></tsl:OtherInformation>
        \\</tsl:AdditionalInformation></tsl:OtherTSLPointer>
        \\<tsl:OtherTSLPointer><tsl:TSLLocation>{s}</tsl:TSLLocation><tsl:AdditionalInformation>
        \\<tsl:OtherInformation><tsl:SchemeTerritory>LI</tsl:SchemeTerritory></tsl:OtherInformation>
        \\<tsl:OtherInformation><ns3:MimeType>application/vnd.etsi.tsl+xml</ns3:MimeType></tsl:OtherInformation>
        \\</tsl:AdditionalInformation></tsl:OtherTSLPointer>
        \\</tsl:PointersToOtherTSL></tsl:SchemeInformation></tsl:TrustServiceStatusList>
    , .{url});
    errdefer allocator.free(lotl);
    const list = try std.fmt.allocPrint(allocator,
        \\<?xml version="1.0" encoding="UTF-8"?>
        \\<TrustServiceStatusList xmlns="http://uri.etsi.org/02231/v2#"><TrustServiceProviderList><TrustServiceProvider><TSPServices>
        \\<TSPService><ServiceInformation>
        \\<ServiceTypeIdentifier>http://uri.etsi.org/TrstSvc/Svctype/CA/QC</ServiceTypeIdentifier>
        \\<ServiceStatus>http://uri.etsi.org/TrstSvc/TrustedList/Svcstatus/withdrawn</ServiceStatus>
        \\<ServiceDigitalIdentity><DigitalId><X509Certificate>bm90IGEgY2VydGlmaWNhdGU=</X509Certificate></DigitalId></ServiceDigitalIdentity>
        \\</ServiceInformation></TSPService>
        \\<TSPService><ServiceInformation>
        \\<ServiceTypeIdentifier>http://uri.etsi.org/TrstSvc/Svctype/CA/QC</ServiceTypeIdentifier>
        \\<ServiceStatus>http://uri.etsi.org/TrstSvc/TrustedList/Svcstatus/granted</ServiceStatus>
        \\<ServiceDigitalIdentity><DigitalId><X509Certificate>
        \\{s}
        \\</X509Certificate></DigitalId></ServiceDigitalIdentity>
        \\</ServiceInformation></TSPService>
        \\</TSPServices></TrustServiceProvider></TrustServiceProviderList></TrustServiceStatusList>
    , .{b64});
    return .{ .lotl = lotl, .list = list };
}

test "a list's granted qualified authorities are read, each as PEM" {
    const ctx = mupdf.Ctx.init(std.testing.io, 0) orelse return error.OutOfMemory;
    defer ctx.deinit();
    const fz = mupdf.context(ctx);
    const b64 = "QUJDQUJDQUJDQUJDQUJDQUJDQUJDQUJDQUJDQUJDQUJDQUJDQUJDQUJDQUJDQUJDQUJDQUJDQUJDQUJDQUJDQUJDQUJDQUJDQUJDQUJDQUJDQUJDQUJDQUJD";
    const lists = try testLists(std.testing.allocator, "http://lists.test/li.xml", b64);
    defer std.testing.allocator.free(lists.lotl);
    defer std.testing.allocator.free(lists.list);

    const urls = try listUrls(std.testing.allocator, fz, lists.lotl);
    defer for (urls) |u| if (u) |v| std.testing.allocator.free(v);
    try std.testing.expectEqualStrings("http://lists.test/li.xml", urls[territoryOf("LI").?].?);
    try std.testing.expectEqual(null, urls[territoryOf("ES").?]);

    const got = (try authorities(std.testing.allocator, fz, lists.list)).?;
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("-----BEGIN CERTIFICATE-----\n" ++ b64[0..64] ++ "\n" ++ b64[64..] ++ "\n-----END CERTIFICATE-----\n", got);
}

test "Greece is EL, and countries without a list have none" {
    try std.testing.expectEqualStrings("EL", territories[territoryOf("GR").?]);
    try std.testing.expectEqualStrings("ES", territories[territoryOf("ES").?]);
    try std.testing.expectEqual(null, territoryOf("US"));
}
