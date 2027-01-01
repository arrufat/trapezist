//! PII preset patterns, checksum/format validators, and deduplicated page scanning
//! for Search-and-Redact. Pure Zig with no GTK dependencies.

const std = @import("std");
const Allocator = std.mem.Allocator;
const epoch = std.time.epoch;
const Document = @import("Document.zig");
const SearchMatch = Document.SearchMatch;
const SelectionRect = Document.SelectionRect;

/// Built-in PII presets in priority order so deduplication keeps the most specific hit.
pub const Preset = enum(u8) {
    email,
    url,
    iban,
    credit_card,
    ssn,
    dni_nie,
    ip_address,
    date,
    phone,

    pub fn pattern(self: Preset) [:0]const u8 {
        return switch (self) {
            .email => "\\b[a-zA-Z0-9._%+\\-]+@[a-zA-Z0-9.\\-]+\\.[a-zA-Z]{2,}\\b",
            .url => "\\b(?:https?://|www\\.)[^\\s<>()\\[\\]{}\"']*[^\\s<>()\\[\\]{}\"'.,;:!?]",
            .iban => "\\b[A-Z]{2}[0-9]{2}(?:[\\s\\-]?[A-Z0-9]{4}){2,7}(?:[\\s\\-]?[A-Z0-9]{1,4})?\\b",
            .credit_card => "\\b[0-9](?:[0-9\\s\\-]{11,22}[0-9])\\b",
            .ssn => "\\b[0-9]{3}-[0-9]{2}-[0-9]{4}\\b",
            .dni_nie => "\\b(?:[0-9]{8}|[XYZ][0-9]{7})[\\s\\-]?[A-Z]\\b",
            .ip_address => "\\b(?:[0-9]{1,3}\\.){3}[0-9]{1,3}\\b",
            .date => "\\b(?:[0-9]{4}[-/.][0-9]{1,2}[-/.][0-9]{1,2}|[0-9]{1,2}[-/.][0-9]{1,2}[-/.][0-9]{2,4}|[0-9]{1,2}\\s+(?:Jan(?:uary)?|Feb(?:ruary)?|Mar(?:ch)?|Apr(?:il)?|May|Jun(?:e)?|Jul(?:y)?|Aug(?:ust)?|Sep(?:t(?:ember)?)?|Oct(?:ober)?|Nov(?:ember)?|Dec(?:ember)?)\\s+[0-9]{2,4}|(?:Jan(?:uary)?|Feb(?:ruary)?|Mar(?:ch)?|Apr(?:il)?|May|Jun(?:e)?|Jul(?:y)?|Aug(?:ust)?|Sep(?:t(?:ember)?)?|Oct(?:ober)?|Nov(?:ember)?|Dec(?:ember)?)\\s+[0-9]{1,2},?\\s+[0-9]{4})\\b",
            .phone => "(?:\\+?[0-9]{1,3}[\\s.\\-]?)?(?:\\([0-9]{2,4}\\)|[0-9]{2,4})(?:[\\s.\\-][0-9]{2,4}){1,4}\\b",
        };
    }

    pub fn searchOptions(self: Preset) Document.SearchOptions {
        return .{
            .regex = true,
            .case_sensitive = self == .iban,
        };
    }

    /// Rejects false positives using format checks and checksums.
    pub fn validates(self: Preset, text: []const u8) bool {
        return switch (self) {
            .email => validateEmail(text),
            .url => validateUrl(text),
            .iban => validateIban(text),
            .credit_card => validateCreditCard(text),
            .ssn => validateSsn(text),
            .dni_nie => validateDniNie(text),
            .ip_address => validateIpv4(text),
            .date => validateDate(text),
            .phone => validatePhone(text),
        };
    }
};

pub const PresetSet = std.EnumSet(Preset);

pub const Source = union(enum) {
    query,
    preset: Preset,
};

pub const Hit = struct {
    match: SearchMatch,
    source: Source,
    /// Whether `buildTargets` takes it
    checked: bool = true,

    pub fn deinit(self: Hit, allocator: Allocator) void {
        self.match.deinit(allocator);
    }
};

pub const TargetBatch = struct {
    targets: []Document.RedactionTarget,
    rects: []SelectionRect,

    pub fn deinit(self: TargetBatch, allocator: Allocator) void {
        allocator.free(self.targets);
        allocator.free(self.rects);
    }
};

/// Flatten the checked `hits` into a `TargetBatch` for `Document.addRedactions`.
pub fn buildTargets(allocator: Allocator, hits: []const Hit) Allocator.Error!TargetBatch {
    var target_count: usize = 0;
    var rect_count: usize = 0;
    for (hits) |h| {
        if (!h.checked) continue;
        target_count += 1;
        rect_count += 1 + h.match.more.len;
    }
    const targets = try allocator.alloc(Document.RedactionTarget, target_count);
    errdefer allocator.free(targets);
    const rects = try allocator.alloc(SelectionRect, rect_count);

    var ti: usize = 0;
    var ri: usize = 0;
    for (hits) |h| {
        if (!h.checked) continue;
        const own = rects[ri..][0 .. 1 + h.match.more.len];
        own[0] = h.match.rect;
        @memcpy(own[1..], h.match.more);
        targets[ti] = .{ .page_index = h.match.page_index, .rects = own };
        ti += 1;
        ri += own.len;
    }
    return .{ .targets = targets, .rects = rects };
}

/// Resumable scan for a query and presets, one page per `stepPage`. `hits` are in page order.
pub const Scan = struct {
    allocator: Allocator,
    /// Owned here
    hits: std.ArrayList(Hit) = .empty,
    /// What MuPDF searches for; null without a query
    needle: ?[:0]u8 = null,
    options: Document.SearchOptions = .{},
    presets: PresetSet = .empty,
    /// Pages to scan; those before `next_page` are done
    pages: []usize = &.{},
    next_page: usize = 0,

    pub fn init(allocator: Allocator) Scan {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Scan) void {
        self.clear();
        self.hits.deinit(self.allocator);
    }

    pub fn clear(self: *Scan) void {
        self.truncateHits(0);
        if (self.needle) |n| self.allocator.free(n);
        self.needle = null;
        self.presets = .empty;
        self.allocator.free(self.pages);
        self.pages = &.{};
        self.next_page = 0;
    }

    fn truncateHits(self: *Scan, len: usize) void {
        for (self.hits.items[len..]) |h| h.deinit(self.allocator);
        self.hits.shrinkRetainingCapacity(len);
    }

    /// Drop the previous scan and set what the next one looks for.
    pub fn configure(
        self: *Scan,
        doc: *Document,
        query: []const u8,
        options: Document.SearchOptions,
        presets: PresetSet,
    ) error{ InvalidPattern, OutOfMemory }!void {
        self.clear();
        self.options = options;
        self.presets = presets;
        if (query.len == 0) return;
        const needle = try options.needle(self.allocator, query);
        if (!doc.searchNeedleValid(needle, options)) {
            self.allocator.free(needle);
            return error.InvalidPattern;
        }
        self.needle = needle;
    }

    pub fn hasCriteria(self: *const Scan) bool {
        return self.needle != null or self.presets.count() > 0;
    }

    /// Begin scanning ascending `pages`, taking ownership of them.
    pub fn start(self: *Scan, pages: []usize) void {
        self.truncateHits(0);
        self.allocator.free(self.pages);
        self.pages = pages;
        self.next_page = 0;
    }

    pub fn isRunning(self: *const Scan) bool {
        return self.next_page < self.pages.len;
    }

    /// Scan the next page, skipping it if it can't be searched; returns the number of hits appended.
    pub fn stepPage(self: *Scan, doc: *Document) usize {
        if (!self.isRunning()) return 0;
        const page = self.pages[self.next_page];
        self.next_page += 1;
        const before = self.hits.items.len;
        self.scanPage(doc, page) catch self.truncateHits(before);
        return self.hits.items.len - before;
    }

    /// Builds the page text once for all searches. Validates preset hits and drops those
    /// whose first rect overlaps an earlier hit by >= 50%.
    fn scanPage(self: *Scan, doc: *Document, page_index: usize) !void {
        const allocator = self.allocator;
        const page_start = self.hits.items.len;
        const pt = try doc.openPageText(page_index);
        defer pt.deinit();
        var found: std.ArrayList(SearchMatch) = .empty;
        defer {
            freeMatches(allocator, &found);
            found.deinit(allocator);
        }

        if (self.needle) |needle| {
            try pt.search(allocator, needle, self.options, &found);
            try appendUnique(allocator, &self.hits, page_start, &found, .query);
        }

        var it = self.presets.iterator();
        while (it.next()) |preset| {
            pt.search(allocator, preset.pattern(), preset.searchOptions(), &found) catch {
                freeMatches(allocator, &found);
                continue;
            };
            try appendUnique(allocator, &self.hits, page_start, &found, .{ .preset = preset });
        }
    }
};

fn freeMatches(allocator: Allocator, scratch: *std.ArrayList(SearchMatch)) void {
    for (scratch.items) |m| m.deinit(allocator);
    scratch.clearRetainingCapacity();
}

/// Move `found` into `out`, leaving out invalid preset matches and duplicates of earlier sources.
fn appendUnique(
    allocator: Allocator,
    out: *std.ArrayList(Hit),
    page_start: usize,
    found: *std.ArrayList(SearchMatch),
    source: Source,
) !void {
    try out.ensureUnusedCapacity(allocator, found.items.len);
    const earlier = out.items[page_start..];
    for (found.items) |m| {
        if (accepts(source, m) and !overlapsAny(earlier, m.rect)) {
            out.appendAssumeCapacity(.{ .match = m, .source = source });
        } else {
            m.deinit(allocator);
        }
    }
    found.clearRetainingCapacity();
}

fn accepts(source: Source, m: SearchMatch) bool {
    const preset = switch (source) {
        .query => return true,
        .preset => |p| p,
    };
    const cx = m.context orelse return false;
    return m.match_start + m.match_len <= cx.len and preset.validates(cx[m.match_start..][0..m.match_len]);
}

fn overlapsAny(hits: []const Hit, rect: SelectionRect) bool {
    for (hits) |h| if (overlapsHalf(h.match.rect, rect)) return true;
    return false;
}

fn overlapsHalf(a: SelectionRect, b: SelectionRect) bool {
    const min_area = @min(a.area(), b.area());
    return min_area > 0.0 and a.intersect(b).area() >= min_area * 0.5;
}

fn validateEmail(text: []const u8) bool {
    const at = std.mem.findScalar(u8, text, '@') orelse return false;
    if (at == 0 or at + 1 >= text.len) return false;
    const domain = text[at + 1 ..];
    if (std.mem.findScalar(u8, domain, '@') != null) return false;
    return validHost(domain);
}

fn validateUrl(text: []const u8) bool {
    const after_scheme = if (std.ascii.startsWithIgnoreCase(text, "https://"))
        text[8..]
    else if (std.ascii.startsWithIgnoreCase(text, "http://"))
        text[7..]
    else if (std.ascii.startsWithIgnoreCase(text, "www."))
        text
    else
        return false;
    const end_host = std.mem.findAny(u8, after_scheme, "/?#:") orelse after_scheme.len;
    const host = after_scheme[0..end_host];
    if (host.len < 3) return false;
    return validHost(host);
}

/// `host` must not be empty
fn validHost(host: []const u8) bool {
    if (std.mem.findScalar(u8, host, '.') == null) return false;
    if (std.mem.find(u8, host, "..") != null) return false;
    if (host[0] == '.' or host[host.len - 1] == '.') return false;
    return true;
}

const IbanLength = struct { code: [2]u8, len: u8 };
const iban_lengths = [_]IbanLength{
    .{ .code = "AL".*, .len = 28 }, .{ .code = "AD".*, .len = 24 }, .{ .code = "AT".*, .len = 20 },
    .{ .code = "AZ".*, .len = 28 }, .{ .code = "BH".*, .len = 22 }, .{ .code = "BE".*, .len = 16 },
    .{ .code = "BA".*, .len = 20 }, .{ .code = "BR".*, .len = 29 }, .{ .code = "BG".*, .len = 22 },
    .{ .code = "CR".*, .len = 22 }, .{ .code = "HR".*, .len = 21 }, .{ .code = "CY".*, .len = 28 },
    .{ .code = "CZ".*, .len = 24 }, .{ .code = "DK".*, .len = 18 }, .{ .code = "DO".*, .len = 28 },
    .{ .code = "EE".*, .len = 20 }, .{ .code = "FO".*, .len = 18 }, .{ .code = "FI".*, .len = 18 },
    .{ .code = "FR".*, .len = 27 }, .{ .code = "GE".*, .len = 22 }, .{ .code = "DE".*, .len = 22 },
    .{ .code = "GI".*, .len = 23 }, .{ .code = "GR".*, .len = 27 }, .{ .code = "GL".*, .len = 18 },
    .{ .code = "GT".*, .len = 28 }, .{ .code = "HU".*, .len = 28 }, .{ .code = "IS".*, .len = 26 },
    .{ .code = "IE".*, .len = 22 }, .{ .code = "IL".*, .len = 23 }, .{ .code = "IT".*, .len = 27 },
    .{ .code = "JO".*, .len = 30 }, .{ .code = "KZ".*, .len = 20 }, .{ .code = "XK".*, .len = 20 },
    .{ .code = "KW".*, .len = 30 }, .{ .code = "LV".*, .len = 21 }, .{ .code = "LB".*, .len = 28 },
    .{ .code = "LI".*, .len = 21 }, .{ .code = "LT".*, .len = 20 }, .{ .code = "LU".*, .len = 20 },
    .{ .code = "MT".*, .len = 31 }, .{ .code = "MR".*, .len = 27 }, .{ .code = "MU".*, .len = 30 },
    .{ .code = "MD".*, .len = 24 }, .{ .code = "MC".*, .len = 27 }, .{ .code = "ME".*, .len = 22 },
    .{ .code = "NL".*, .len = 18 }, .{ .code = "MK".*, .len = 19 }, .{ .code = "NO".*, .len = 15 },
    .{ .code = "PK".*, .len = 24 }, .{ .code = "PS".*, .len = 29 }, .{ .code = "PL".*, .len = 28 },
    .{ .code = "PT".*, .len = 25 }, .{ .code = "QA".*, .len = 29 }, .{ .code = "RO".*, .len = 24 },
    .{ .code = "SM".*, .len = 27 }, .{ .code = "SA".*, .len = 24 }, .{ .code = "RS".*, .len = 22 },
    .{ .code = "SK".*, .len = 24 }, .{ .code = "SI".*, .len = 19 }, .{ .code = "ES".*, .len = 24 },
    .{ .code = "SE".*, .len = 24 }, .{ .code = "CH".*, .len = 21 }, .{ .code = "TN".*, .len = 24 },
    .{ .code = "TR".*, .len = 26 }, .{ .code = "AE".*, .len = 23 }, .{ .code = "GB".*, .len = 22 },
};

fn validateIban(text: []const u8) bool {
    var clean: [34]u8 = undefined;
    var n: usize = 0;
    for (text) |ch| {
        if (ch == ' ' or ch == '-' or ch == '\t') continue;
        if (!std.ascii.isAlphanumeric(ch) or n >= clean.len) return false;
        clean[n] = std.ascii.toUpper(ch);
        n += 1;
    }
    if (n < 15) return false;
    if (!std.ascii.isUpper(clean[0]) or !std.ascii.isUpper(clean[1])) return false;
    if (!std.ascii.isDigit(clean[2]) or !std.ascii.isDigit(clean[3])) return false;
    for (iban_lengths) |entry| {
        if (entry.code[0] == clean[0] and entry.code[1] == clean[1]) {
            if (n != entry.len) return false;
            break;
        }
    }
    // ISO 13616 Mod-97: move first 4 chars to end, replace A..Z with 10..35, check remainder == 1.
    var rem: u32 = 0;
    for (0..n) |i| {
        const ch = clean[(i + 4) % n];
        if (std.ascii.isDigit(ch)) {
            rem = (rem * 10 + (ch - '0')) % 97;
        } else {
            const val: u32 = ch - 'A' + 10;
            rem = (rem * 100 + val) % 97;
        }
    }
    return rem == 1;
}

fn validateCreditCard(text: []const u8) bool {
    var digits: [19]u8 = undefined;
    var n: usize = 0;
    var sep: ?u8 = null;
    var prev_sep = false;
    for (text) |ch| {
        if (std.ascii.isDigit(ch)) {
            if (n >= digits.len) return false;
            digits[n] = ch - '0';
            n += 1;
            prev_sep = false;
        } else if (ch == ' ' or ch == '-') {
            if (prev_sep) return false;
            if (sep) |s| {
                if (s != ch) return false;
            } else {
                sep = ch;
            }
            prev_sep = true;
        } else {
            return false;
        }
    }
    if (n < 13) return false;
    // Luhn checksum.
    var sum: u32 = 0;
    var double = false;
    var i: usize = n;
    while (i > 0) {
        i -= 1;
        var d: u32 = digits[i];
        if (double) {
            d *= 2;
            if (d > 9) d -= 9;
        }
        sum += d;
        double = !double;
    }
    return sum % 10 == 0;
}

fn validateSsn(text: []const u8) bool {
    if (text.len != 11 or text[3] != '-' or text[6] != '-') return false;
    const area = std.fmt.parseInt(u16, text[0..3], 10) catch return false;
    const group = std.fmt.parseInt(u16, text[4..6], 10) catch return false;
    const serial = std.fmt.parseInt(u16, text[7..11], 10) catch return false;
    if (area == 0 or area == 666 or area >= 900) return false;
    if (group == 0 or serial == 0) return false;
    return true;
}

fn validateDniNie(text: []const u8) bool {
    var clean: [9]u8 = undefined;
    var n: usize = 0;
    for (text) |ch| {
        if (ch == ' ' or ch == '-') continue;
        if (n >= clean.len) return false;
        clean[n] = std.ascii.toUpper(ch);
        n += 1;
    }
    if (n != 9) return false;
    const letter = clean[8];
    if (!std.ascii.isUpper(letter)) return false;
    clean[0] = switch (clean[0]) {
        'X' => '0',
        'Y' => '1',
        'Z' => '2',
        else => |d| d,
    };
    const num = std.fmt.parseInt(u32, clean[0..8], 10) catch return false;
    const letters = "TRWAGMYFPDXBNJZSQVHLCKE";
    return letter == letters[num % 23];
}

fn validateIpv4(text: []const u8) bool {
    _ = std.Io.net.Ip4Address.parse(text, 0) catch return false;
    return true;
}

fn maxDays(month: u16, year: u16) u8 {
    return epoch.getDaysInMonth(year, @fromBackingInt(@intCast(month)));
}

fn parseMonthName(word: []const u8) ?epoch.Month {
    if (word.len < 3) return null;
    var buf: [3]u8 = undefined;
    return std.meta.stringToEnum(epoch.Month, std.ascii.lowerString(&buf, word[0..3]));
}

fn validateDate(text: []const u8) bool {
    // Numeric dates: YYYY-MM-DD, DD/MM/YYYY, MM/DD/YYYY (matching separators).
    const sep_idx = std.mem.findAny(u8, text, "-/.");
    if (sep_idx) |i| {
        const sep = text[i];
        var it = std.mem.splitScalar(u8, text, sep);
        const p0 = it.next() orelse return false;
        const p1 = it.next() orelse return false;
        const p2 = it.next() orelse return false;
        if (it.next() != null) return false;
        const a = std.fmt.parseInt(u16, p0, 10) catch return false;
        const b = std.fmt.parseInt(u16, p1, 10) catch return false;
        const c = std.fmt.parseInt(u16, p2, 10) catch return false;
        if (p0.len == 4) {
            if (a < 1900 or a > 2100 or b < 1 or b > 12) return false;
            return c >= 1 and c <= maxDays(b, a);
        }
        const year: u16 = if (p2.len == 4) c else if (p2.len == 2) 2000 + c else return false;
        if (year < 1900 or year > 2100) return false;
        // Accept DD/MM/YYYY or MM/DD/YYYY.
        const dmy = b >= 1 and b <= 12 and a >= 1 and a <= maxDays(b, year);
        const mdy = a >= 1 and a <= 12 and b >= 1 and b <= maxDays(a, year);
        return dmy or mdy;
    }

    // Written month dates: "12 January 2027" or "Jan 12, 2027".
    var it = std.mem.tokenizeAny(u8, text, " \t,");
    const t0 = it.next() orelse return false;
    const t1 = it.next() orelse return false;
    const t2 = it.next() orelse return false;
    if (it.next() != null) return false;
    const raw_year = std.fmt.parseInt(u16, t2, 10) catch return false;
    const year: u16 = if (t2.len == 4) raw_year else if (t2.len == 2) 2000 + raw_year else return false;
    if (year < 1900 or year > 2100) return false;
    if (parseMonthName(t0)) |m| {
        const day = std.fmt.parseInt(u8, t1, 10) catch return false;
        return day >= 1 and day <= epoch.getDaysInMonth(year, m);
    }
    if (parseMonthName(t1)) |m| {
        const day = std.fmt.parseInt(u8, t0, 10) catch return false;
        return day >= 1 and day <= epoch.getDaysInMonth(year, m);
    }
    return false;
}

fn validatePhone(text: []const u8) bool {
    if (validateDate(text) or validateIpv4(text)) return false;
    var digits: usize = 0;
    for (text) |ch| switch (ch) {
        '0'...'9' => digits += 1,
        '+', '(', ')', ' ', '-', '.' => {},
        else => return false,
    };
    return digits >= 7 and digits <= 15;
}

test "validators accept valid PII and reject decoys" {
    // Email
    try std.testing.expect(validateEmail("alice.smith+tag@example.co.uk"));
    try std.testing.expect(!validateEmail("not-an-email"));
    try std.testing.expect(!validateEmail("a@b..com"));
    try std.testing.expect(!validateEmail("foo@.com"));
    try std.testing.expect(!validateEmail("foo@.example.com"));

    // URL
    try std.testing.expect(validateUrl("https://example.com/path?a=1"));
    try std.testing.expect(validateUrl("www.example.org"));
    try std.testing.expect(!validateUrl("https://localhost"));
    try std.testing.expect(!validateUrl("https://bad..com"));

    // IBAN (Mod-97)
    try std.testing.expect(validateIban("ES91 2100 0418 4502 0005 1332"));
    try std.testing.expect(validateIban("DE89370400440532013000"));
    try std.testing.expect(validateIban("GB82 WEST 1234 5698 7654 32"));
    try std.testing.expect(!validateIban("ES00 2100 0418 4502 0005 1332"));
    try std.testing.expect(!validateIban("DE89 3704 0044 0532 0130")); // wrong length

    // Credit card (Luhn)
    try std.testing.expect(validateCreditCard("4532 0151 1283 0366"));
    try std.testing.expect(validateCreditCard("5500-0000-0000-0004"));
    try std.testing.expect(!validateCreditCard("4532 0151 1283 0367")); // bad Luhn
    try std.testing.expect(!validateCreditCard("4532-0151 1283 0366")); // mixed separators

    // US SSN
    try std.testing.expect(validateSsn("123-45-6789"));
    try std.testing.expect(!validateSsn("000-45-6789"));
    try std.testing.expect(!validateSsn("666-45-6789"));
    try std.testing.expect(!validateSsn("912-45-6789"));
    try std.testing.expect(!validateSsn("123-00-6789"));
    try std.testing.expect(!validateSsn("123-45-0000"));

    // Spanish DNI / NIE (Mod-23)
    try std.testing.expect(validateDniNie("12345678Z"));
    try std.testing.expect(validateDniNie("X1234567L"));
    try std.testing.expect(validateDniNie("Y-1234567-X"));
    try std.testing.expect(!validateDniNie("12345678A"));
    try std.testing.expect(!validateDniNie("X1234567Z"));

    // IPv4
    try std.testing.expect(validateIpv4("192.168.1.1"));
    try std.testing.expect(validateIpv4("0.0.0.0"));
    try std.testing.expect(!validateIpv4("256.1.1.1"));
    try std.testing.expect(!validateIpv4("192.168.01.1"));

    // Dates
    try std.testing.expect(validateDate("2027-01-01"));
    try std.testing.expect(validateDate("29/02/2024"));
    try std.testing.expect(validateDate("12/31/2026"));
    try std.testing.expect(validateDate("12 January 2027"));
    try std.testing.expect(validateDate("Jan 12, 2027"));
    try std.testing.expect(!validateDate("29/02/2025"));
    try std.testing.expect(!validateDate("2027-13-01"));
    try std.testing.expect(!validateDate("2027/01-01"));

    // Phones
    try std.testing.expect(validatePhone("+34 612 345 678"));
    try std.testing.expect(validatePhone("(555) 123-4567"));
    try std.testing.expect(validatePhone("555-0199"));
    try std.testing.expect(!validatePhone("2027-01-01"));
    try std.testing.expect(!validatePhone("192.168.1.1"));
    try std.testing.expect(!validatePhone("12345"));
}

test "all preset regexes compile and Scan deduplicates overlapping matches" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    const tests = @import("Document/tests.zig");
    var err_buf: [256]u8 = @splat(0);

    const path = tests.tmpPath("trapezist_redact_patterns_test.pdf");
    const content = "BT /F1 11 Tf 40 720 Td (Email alice@example.com Card 4532 0151 1283 0366) Tj 0 -20 Td (Bad 4532 0151 1283 0367 Date 2027-01-01) Tj ET";
    var stream_buf: [256]u8 = undefined;
    const stream_obj = try std.fmt.bufPrint(&stream_buf, "<< /Length {d} >> stream\n{s}\nendstream", .{ content.len, content });
    const objs = [_][]const u8{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [4 0 R] /Count 1 >>",
        "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Resources << /Font << /F1 3 0 R >> >> /Contents 5 0 R >>",
        stream_obj,
    };
    try tests.writePdf(io, path, &objs);
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};

    const doc = try Document.open(alloc, io, path, null, &err_buf);
    defer doc.deinit();

    for (std.enums.values(Preset)) |preset| {
        std.testing.expect(doc.searchNeedleValid(preset.pattern(), preset.searchOptions())) catch |err| {
            std.debug.print("invalid regex for preset {s}: {s}\n", .{ @tagName(preset), preset.pattern() });
            return err;
        };
    }

    var scan: Scan = .init(alloc);
    defer scan.deinit();
    try std.testing.expectError(error.InvalidPattern, scan.configure(doc, "(", .{ .regex = true }, .empty));
    try scan.configure(doc, "alice@example.com", .{}, .full);
    scan.start(try alloc.dupe(usize, &.{0}));
    while (scan.isRunning()) _ = scan.stepPage(doc);

    var emails: usize = 0;
    var cards: usize = 0;
    var dates: usize = 0;
    var queries: usize = 0;
    for (scan.hits.items) |h| switch (h.source) {
        .query => queries += 1,
        .preset => |p| switch (p) {
            .email => emails += 1,
            .credit_card => cards += 1,
            .date => dates += 1,
            else => {},
        },
    };
    // Custom query wins over email preset on overlapping rect; invalid card is dropped.
    try std.testing.expectEqual(@as(usize, 1), queries);
    try std.testing.expectEqual(@as(usize, 0), emails);
    try std.testing.expectEqual(@as(usize, 1), cards);
    try std.testing.expectEqual(@as(usize, 1), dates);
}

test "batch addRedactions marks across pages in one undo step and removes PII on apply" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    const tests = @import("Document/tests.zig");
    var err_buf: [256]u8 = @splat(0);

    const p0_content = "BT /F1 11 Tf 40 720 Td (Contact alice@example.com IBAN ES91 2100 0418 4502 0005 1332) Tj 0 -20 Td (Decoy 4532 0151 1283 0367) Tj ET";
    const p1_content = "BT /F1 11 Tf 40 720 Td (Visit https://example.org/secret on 2027-01-01 Card 4532 0151 1283 0366) Tj ET";
    var buf0: [256]u8 = undefined;
    var buf1: [256]u8 = undefined;
    const s0 = try std.fmt.bufPrint(&buf0, "<< /Length {d} >> stream\n{s}\nendstream", .{ p0_content.len, p0_content });
    const s1 = try std.fmt.bufPrint(&buf1, "<< /Length {d} >> stream\n{s}\nendstream", .{ p1_content.len, p1_content });
    const objs = [_][]const u8{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [4 0 R 6 0 R] /Count 2 >>",
        "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Resources << /Font << /F1 3 0 R >> >> /Contents 5 0 R >>",
        s0,
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Resources << /Font << /F1 3 0 R >> >> /Contents 7 0 R >>",
        s1,
    };
    const path = tests.tmpPath("trapezist_batch_redact_test.pdf");
    try tests.writePdf(io, path, &objs);
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};

    const doc = try Document.open(alloc, io, path, null, &err_buf);
    defer doc.deinit();

    var scan: Scan = .init(alloc);
    defer scan.deinit();
    const presets = PresetSet.initMany(&.{ .email, .iban, .url, .date, .credit_card });
    try scan.configure(doc, "", .{}, presets);
    scan.start(try alloc.dupe(usize, &.{ 0, 1 }));
    while (scan.isRunning()) _ = scan.stepPage(doc);
    try std.testing.expectEqual(@as(usize, 5), scan.hits.items.len);

    scan.hits.items[0].checked = false;
    const fewer = try buildTargets(alloc, scan.hits.items);
    defer fewer.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 4), fewer.targets.len);
    scan.hits.items[0].checked = true;

    const batch = try buildTargets(alloc, scan.hits.items);
    defer batch.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 5), batch.targets.len);
    try doc.addRedactions(batch.targets, .{});
    try std.testing.expect(doc.hasRedactions());

    // Single undo removes all 5 marks across both pages.
    _ = try doc.undo();
    try std.testing.expect(!doc.hasRedactions());

    // Single redo restores them.
    _ = try doc.redo();
    try std.testing.expect(doc.hasRedactions());

    try std.testing.expectEqual(@as(usize, 2), try doc.applyRedactions());

    var found: std.ArrayList(SearchMatch) = .empty;
    defer {
        for (found.items) |m| m.deinit(alloc);
        found.deinit(alloc);
    }
    try doc.searchPage(alloc, 0, "alice@example.com", .{}, &found);
    try std.testing.expectEqual(@as(usize, 0), found.items.len);
    try doc.searchPage(alloc, 0, "ES91", .{}, &found);
    try std.testing.expectEqual(@as(usize, 0), found.items.len);
    try doc.searchPage(alloc, 1, "example.org", .{}, &found);
    try std.testing.expectEqual(@as(usize, 0), found.items.len);
    try doc.searchPage(alloc, 1, "2027-01-01", .{}, &found);
    try std.testing.expectEqual(@as(usize, 0), found.items.len);
    try doc.searchPage(alloc, 1, "4532 0151", .{}, &found);
    try std.testing.expectEqual(@as(usize, 0), found.items.len);

    // Non-matching decoy remains intact.
    try doc.searchPage(alloc, 0, "0367", .{}, &found);
    try std.testing.expectEqual(@as(usize, 1), found.items.len);
}
