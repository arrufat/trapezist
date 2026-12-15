//! A document's details as a library lists them, read and written without a window: a
//! collection's index reads them, and its editing writes them back into the file itself,
//! so they go wherever the file goes

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const Document = @import("Document.zig");
const epub = @import("Document/epub.zig");
const comic = @import("Document/comic.zig");
const mupdf = @import("mupdf.zig");

pub const lookup = @import("library/lookup.zig");

/// What a library edits
pub const Field = enum {
    title,
    author,
    subject,
    keywords,

    /// Its key in MuPDF's PDF metadata
    pub fn pdfKey(self: Field) [*:0]const u8 {
        return switch (self) {
            .title => "info:Title",
            .author => "info:Author",
            .subject => "info:Subject",
            .keywords => "info:Keywords",
        };
    }
};

/// Each null if the document doesn't say
pub const Details = struct {
    /// "PDF 1.7", "EPUB", "CBZ"…
    format: ?[:0]u8 = null,
    title: ?[:0]u8 = null,
    author: ?[:0]u8 = null,
    subject: ?[:0]u8 = null,
    keywords: ?[:0]u8 = null,
    year: ?u16 = null,
    pages: u32 = 0,
    /// Asks for a password to open: nothing else is known
    locked: bool = false,
    /// `write` can change its fields
    writable: bool = false,
    /// Signed: writing adds a change after the signatures
    signed: bool = false,

    pub fn deinit(self: Details, allocator: Allocator) void {
        inline for (.{ self.format, self.title, self.author, self.subject, self.keywords }) |field| if (field) |f| allocator.free(f);
    }

    /// A copy, owning its own text
    pub fn clone(self: Details, allocator: Allocator) Allocator.Error!Details {
        var out = self;
        out.format = null;
        out.title = null;
        out.author = null;
        out.subject = null;
        out.keywords = null;
        errdefer out.deinit(allocator);
        inline for (.{ "format", "title", "author", "subject", "keywords" }) |name| {
            if (@field(self, name)) |text| @field(out, name) = try allocator.dupeSentinel(u8, text, 0);
        }
        return out;
    }

    pub fn get(self: Details, field: Field) ?[:0]const u8 {
        return switch (field) {
            inline else => |f| @field(self, @tagName(f)),
        };
    }
};

/// A cover's size, in pixels; the first page is drawn to fit it
pub const CoverSize = struct { w: u31, h: u31 };

pub const Probe = struct {
    details: Details,
    /// The first page, if a size was asked for and it could be drawn
    cover: ?Document.RenderedPixmap = null,

    pub fn deinit(self: Probe, allocator: Allocator) void {
        self.details.deinit(allocator);
        if (self.cover) |c| c.deinit();
    }
};

/// What MuPDF may keep while probing: a page or two is laid out and drawn
const probe_store = 32 * 1024 * 1024;

pub const ProbeError = error{ OpenFailed, OutOfMemory };

/// `path` opened to read or write its details, without a window: only its first page is
/// measured, for its cover and the identifier on it
fn openDocument(allocator: Allocator, io: Io, path: [:0]const u8) error{ NeedsPassword, OpenFailed, OutOfMemory }!*Document {
    var err_buf: [256]u8 = undefined;
    return Document.openForDetails(allocator, io, path, probe_store, &err_buf) catch |e| switch (e) {
        error.NeedsPassword => error.NeedsPassword,
        error.OutOfMemory => error.OutOfMemory,
        else => error.OpenFailed,
    };
}

/// A PDF, by the format `probe` read, else by its name
pub fn isPdf(format: ?[]const u8, path: []const u8) bool {
    if (format) |f| return std.ascii.startsWithIgnoreCase(f, "PDF");
    return std.ascii.endsWithIgnoreCase(path, ".pdf");
}

/// Read `path`'s details, and draw its cover if `cover` gives a size
pub fn probe(allocator: Allocator, io: Io, path: [:0]const u8, cover: ?CoverSize) ProbeError!Probe {
    const doc = openDocument(allocator, io, path) catch |e| return switch (e) {
        error.NeedsPassword => .{ .details = .{ .locked = true } },
        else => |other| other,
    };
    defer doc.deinit();
    var result: Probe = .{ .details = try detailsOf(allocator, doc, path) };
    if (cover) |size| if (doc.pageCount() > 0) {
        result.cover = doc.renderPageTransient(doc.root_ctx, 0, size.w, size.h, false);
    };
    return result;
}

/// What `doc`, opened from `path`, says of itself
fn detailsOf(allocator: Allocator, doc: *Document, path: [:0]const u8) Allocator.Error!Details {
    var details: Details = .{ .pages = std.math.cast(u32, doc.pageCount()) orelse std.math.maxInt(u32) };
    errdefer details.deinit(allocator);
    var buf: [1024]u8 = undefined;
    details.format = try dupeZ(allocator, doc.metadata("format", &buf));

    const format = details.format orelse "";
    if (doc.isPdf()) {
        inline for (comptime std.enums.values(Field)) |f| {
            @field(details, @tagName(f)) = try dupeZ(allocator, doc.metadata(f.pdfKey(), &buf));
        }
        if (doc.date("info:CreationDate")) |seconds| details.year = yearOf(seconds);
        details.signed = doc.isSigned();
        details.writable = true;
    } else if (std.mem.startsWith(u8, format, "EPUB")) {
        try readArchived(allocator, doc.root_ctx.fz, path, .epub, &details);
        details.writable = Archived.of(path) == .epub;
    } else if (std.ascii.startsWithIgnoreCase(format, "cbz") or std.ascii.startsWithIgnoreCase(format, "zip")) {
        // MuPDF says the archive's format; a comic book is what it holds
        if (std.ascii.endsWithIgnoreCase(path, ".cbz")) {
            allocator.free(details.format.?);
            details.format = try allocator.dupeSentinel(u8, "CBZ", 0);
        }
        try readArchived(allocator, doc.root_ctx.fz, path, .cbz, &details);
        details.writable = Archived.of(path) == .cbz;
    } else {
        // MOBI, FB2, XPS: what MuPDF reads
        details.title = try dupeZ(allocator, doc.metadata("info:Title", &buf));
        details.author = try dupeZ(allocator, doc.metadata("info:Author", &buf));
    }
    return details;
}

pub const Change = struct {
    field: Field,
    /// Empty removes it, unless appending
    value: [:0]const u8,
    mode: Mode = .replace,

    /// What the field becomes from `old`; null if that's what it is
    fn resolve(change: Change, old: []const u8, buf: []u8) error{SaveFailed}!?[:0]const u8 {
        const value = std.mem.trim(u8, change.value, " \t\r\n");
        const new: [:0]const u8 = switch (change.mode) {
            .replace => change.value,
            .append => if (value.len == 0 or inList(old, value))
                return null
            else if (old.len == 0)
                change.value
            else
                std.fmt.bufPrintSentinel(buf, "{s}, {s}", .{ old, value }, 0) catch return error.SaveFailed,
        };
        if (std.mem.eql(u8, std.mem.trim(u8, old, " \t\r\n"), std.mem.trim(u8, new, " \t\r\n"))) return null;
        return new;
    }

    pub const Mode = enum {
        replace,
        /// Added after what is there, comma-separated, unless already in the list, as for
        /// keywords given to many documents at once
        append,
    };
};

pub const WriteError = error{
    /// Not a format whose details can be written
    NotWritable,
    /// Signed, and can't be saved without rewriting what was signed
    WouldBreakSignatures,
    NeedsPassword,
    OpenFailed,
    SaveFailed,
    OutOfMemory,
};

/// Write `changes` into `path` itself. A PDF is saved incrementally where it can be, so
/// signatures stay valid, only followed by the change.
pub fn write(allocator: Allocator, io: Io, path: [:0]const u8, changes: []const Change) WriteError!void {
    const kind = Archived.of(path);
    if (kind != .none) return writeArchived(allocator, io, path, kind, changes);
    const doc = try openDocument(allocator, io, path);
    defer doc.deinit();
    try writeTo(doc, path, changes);
}

/// As `write`, then what `path` says once written, as `probe` reads it. `before` is what it
/// said before, if known: an EPUB's or comic's format and pages are kept from it, so that the
/// book isn't opened and laid out again
pub fn writeRead(allocator: Allocator, io: Io, path: [:0]const u8, changes: []const Change, before: ?Details) WriteError!Details {
    const kind = Archived.of(path);
    if (kind == .none) {
        const doc = try openDocument(allocator, io, path);
        defer doc.deinit();
        try writeTo(doc, path, changes);
        return detailsOf(allocator, doc, path);
    }
    try writeArchived(allocator, io, path, kind, changes);
    const known = before orelse {
        const after = probe(allocator, io, path, null) catch |e| return switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            error.OpenFailed => error.OpenFailed,
        };
        return after.details;
    };
    var after = try known.clone(allocator);
    errdefer after.deinit(allocator);
    // What the archive says now, in place of what it said
    inline for (.{ "title", "author", "subject", "keywords" }) |name| {
        if (@field(after, name)) |t| allocator.free(t);
        @field(after, name) = null;
    }
    after.year = null;
    const ctx = mupdf.Ctx.init(probe_store) orelse return error.OutOfMemory;
    defer ctx.deinit();
    try readArchived(allocator, ctx.fz, path, kind, &after);
    return after;
}

/// Whether a document so named is of a format whose details `write` changes: PDF, EPUB, CBZ.
/// `probe` knows better, as a protected PDF isn't
pub fn writableByName(path: []const u8) bool {
    return std.ascii.endsWithIgnoreCase(path, ".pdf") or Archived.of(path) != .none;
}

/// The zip-based formats whose details are written into the archive: an EPUB's package,
/// a comic's ComicInfo.xml. Known by name, as their write doesn't open the document
const Archived = enum {
    none,
    epub,
    cbz,

    fn of(path: []const u8) Archived {
        if (std.ascii.endsWithIgnoreCase(path, ".epub")) return .epub;
        if (std.ascii.endsWithIgnoreCase(path, ".cbz")) return .cbz;
        return .none;
    }
};

/// What an EPUB's package or a comic's ComicInfo.xml says, as a library's fields, into
/// `details`; read from the archive alone, the book not laid out
fn readArchived(allocator: Allocator, fz: *mupdf.Context, path: [:0]const u8, kind: Archived, details: *Details) Allocator.Error!void {
    switch (kind) {
        .epub => {
            const book = try epub.info(allocator, fz, path);
            defer book.deinit(allocator);
            details.title = try dupeZ(allocator, book.title);
            details.author = try dupeZ(allocator, book.author);
            details.subject = try dupeZ(allocator, book.description);
            details.keywords = try dupeZ(allocator, book.subject);
            if (book.date) |d| details.year = parseYear(d);
        },
        .cbz => {
            const info = try comic.info(allocator, fz, path);
            defer info.deinit(allocator);
            details.title = try info.displayTitle(allocator);
            details.author = try dupeZ(allocator, info.writer);
            details.subject = try dupeZ(allocator, info.summary);
            details.keywords = try dupeZ(allocator, info.tags);
            details.year = info.year;
        },
        .none => {},
    }
}

/// `changes` into an EPUB or a CBZ, the archive written again beside it and moved over it
fn writeArchived(allocator: Allocator, io: Io, path: [:0]const u8, kind: Archived, changes: []const Change) WriteError!void {
    const ctx = mupdf.Ctx.init(probe_store) orelse return error.OutOfMemory;
    defer ctx.deinit();
    var d: Details = .{};
    defer d.deinit(allocator);
    try readArchived(allocator, ctx.fz, path, kind, &d);

    // A buffer each, as the values are all kept until written
    var bufs: [std.enums.values(Field).len][2048]u8 = undefined;
    var values: std.EnumArray(Field, ?[]const u8) = .initFill(null);
    var changed = false;
    for (changes) |change| {
        const old = d.get(change.field) orelse "";
        values.set(change.field, try change.resolve(old, &bufs[@backingInt(change.field)]) orelse continue);
        changed = true;
    }
    if (!changed) return;

    const result = switch (kind) {
        .epub => epub.write(allocator, io, ctx.fz, path, .{
            .title = values.get(.title),
            .author = values.get(.author),
            .description = values.get(.subject),
            .subjects = values.get(.keywords),
        }),
        .cbz => comic.write(allocator, io, ctx.fz, path, .{
            .title = values.get(.title),
            .writer = values.get(.author),
            .summary = values.get(.subject),
            .tags = values.get(.keywords),
        }),
        .none => unreachable,
    };
    result catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.NotZip => error.NotWritable,
        error.OpenFailed, error.NoContainer => error.OpenFailed,
        error.SaveFailed => error.SaveFailed,
    };
}

/// As `write`, to a document already open, such as one in a tab: saved to `path` unless
/// `path` is null, which leaves the changes unsaved in `doc`
pub fn writeTo(doc: *Document, path: ?[:0]const u8, changes: []const Change) WriteError!void {
    if (!doc.isPdf()) return error.NotWritable;
    const incremental = doc.canSaveIncrementally();
    if (path != null and !incremental and doc.isSigned()) return error.WouldBreakSignatures;
    var buf: [1024]u8 = undefined;
    var joined_buf: [2048]u8 = undefined;
    var changed = false;
    for (changes) |change| {
        const old = doc.metadata(change.field.pdfKey(), &buf) orelse "";
        const new = try change.resolve(old, &joined_buf) orelse continue;
        doc.setMetadata(change.field.pdfKey(), new) catch return error.SaveFailed;
        changed = true;
    }
    if (!changed) return;
    const p = path orelse return;
    doc.save(p, incremental) catch return error.SaveFailed;
}

/// `item` is one of the comma- or semicolon-separated items of `list`, case ignored
fn inList(list: []const u8, item: []const u8) bool {
    var it = std.mem.tokenizeAny(u8, list, ",;");
    while (it.next()) |entry| {
        if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, entry, " \t\r\n"), item)) return true;
    }
    return false;
}

/// Where a paper's details can be looked up
pub const Identifier = struct {
    kind: Kind,
    /// "10.1000/xyz123", "2101.00001v2", "hep-th/9901001"
    id: []const u8,

    pub const Kind = enum { doi, arxiv };
};

/// A DOI or arXiv identifier in the document's details or first page; `id` points into
/// `buf`
pub fn findIdentifier(allocator: Allocator, doc: *Document, buf: []u8) ?Identifier {
    for ([_][*:0]const u8{ "info:Subject", "info:Keywords", "info:Title" }) |key| {
        const text = doc.metadata(key, buf) orelse continue;
        if (scanIdentifier(text)) |found| return found;
    }
    if (doc.pageCount() == 0) return null;
    const size = doc.page_sizes[0];
    const text = (doc.copySelection(allocator, 0, 0, 0, size.width, size.height, .flow) catch null) orelse return null;
    defer allocator.free(text);
    const found = scanIdentifier(text) orelse return null;
    if (found.id.len > buf.len) return null;
    @memcpy(buf[0..found.id.len], found.id);
    return .{ .kind = found.kind, .id = buf[0..found.id.len] };
}

/// As `findIdentifier`, of the document at `path`; the identifier written into `buf`
pub fn identifierOf(allocator: Allocator, io: Io, path: [:0]const u8, buf: []u8) ?Identifier {
    const doc = openDocument(allocator, io, path) catch return null;
    defer doc.deinit();
    return findIdentifier(allocator, doc, buf);
}

/// What someone typed or pasted as an identifier: a DOI, or an arXiv identifier, with or
/// without "arXiv:", or either's address
pub fn parseIdentifier(text: []const u8) ?Identifier {
    const t = std.mem.trim(u8, text, " \t\r\n");
    if (scanIdentifier(t)) |found| return found;
    // "arxiv.org/abs/2101.00001", or the identifier alone
    const start = if (std.mem.findLast(u8, t, "/abs/")) |at| at + 5 else if (std.mem.findLast(u8, t, "/pdf/")) |at| at + 5 else 0;
    var prefixed: [64]u8 = undefined;
    const rest = t[start..];
    if (rest.len == 0 or rest.len + 6 > prefixed.len) return null;
    const with = std.fmt.bufPrint(&prefixed, "arXiv:{s}", .{rest}) catch return null;
    const found = scanIdentifier(with) orelse return null;
    if (found.kind != .arxiv) return null;
    // Within `text`, not the buffer
    const at = std.mem.find(u8, rest, found.id) orelse return null;
    return .{ .kind = .arxiv, .id = rest[at..][0..found.id.len] };
}

/// The first DOI or arXiv identifier in `text`, DOIs first as journals print both
pub fn scanIdentifier(text: []const u8) ?Identifier {
    if (scanDoi(text)) |doi| return .{ .kind = .doi, .id = doi };
    if (scanArxiv(text)) |id| return .{ .kind = .arxiv, .id = id };
    return null;
}

/// "10." then 4 to 9 digits, "/", and a suffix up to a space, less closing punctuation
fn scanDoi(text: []const u8) ?[]const u8 {
    var from: usize = 0;
    while (std.mem.findPos(u8, text, from, "10.")) |start| : (from = start + 3) {
        if (start > 0 and std.ascii.isAlphanumeric(text[start - 1])) continue;
        var i = start + 3;
        while (i < text.len and std.ascii.isDigit(text[i])) i += 1;
        const digits = i - start - 3;
        if (digits < 4 or digits > 9 or i >= text.len or text[i] != '/') continue;
        i += 1;
        const suffix_start = i;
        while (i < text.len and !std.ascii.isWhitespace(text[i]) and text[i] != '"' and text[i] != '<' and text[i] != '>') i += 1;
        while (i > suffix_start and std.mem.findScalar(u8, ".,;:)]}'", text[i - 1]) != null) i -= 1;
        if (i == suffix_start) continue;
        return text[start..i];
    }
    return null;
}

/// "arXiv:" then a new-style "YYMM.NNNNN" with any version, or an old-style "archive/YYMMNNN"
fn scanArxiv(text: []const u8) ?[]const u8 {
    var from: usize = 0;
    while (std.ascii.findIgnoreCasePos(text, from, "arxiv:")) |at| : (from = at + 6) {
        var start = at + 6;
        while (start < text.len and text[start] == ' ') start += 1;
        var i = start;
        // New style
        while (i < text.len and std.ascii.isDigit(text[i])) i += 1;
        if (i - start == 4 and i < text.len and text[i] == '.') {
            const dot = i;
            i += 1;
            while (i < text.len and std.ascii.isDigit(text[i])) i += 1;
            if (i - dot - 1 >= 4 and i - dot - 1 <= 5) {
                if (i < text.len and text[i] == 'v') {
                    var v = i + 1;
                    while (v < text.len and std.ascii.isDigit(text[v])) v += 1;
                    if (v > i + 1) i = v;
                }
                return text[start..i];
            }
            continue;
        }
        // Old style
        i = start;
        while (i < text.len and (std.ascii.isLower(text[i]) or text[i] == '-' or text[i] == '.')) i += 1;
        if (i == start or i >= text.len or text[i] != '/') continue;
        i += 1;
        const digits_start = i;
        while (i < text.len and std.ascii.isDigit(text[i])) i += 1;
        if (i - digits_start == 7) return text[start..i];
    }
    return null;
}

/// The year of Unix time `seconds`, in UTC
pub fn yearOf(seconds: i64) ?u16 {
    if (seconds < 0) return null;
    const epoch: std.time.epoch.EpochSeconds = .{ .secs = @intCast(seconds) };
    return epoch.getEpochDay().calculateYearDay().year;
}

/// The year a date written as "2019", "2019-05-04" or "2019-05-04T10:00Z" starts with
pub fn parseYear(text: []const u8) ?u16 {
    const t = std.mem.trim(u8, text, " \t\r\n");
    if (t.len < 4) return null;
    if (t.len > 4 and std.ascii.isDigit(t[4])) return null;
    return std.fmt.parseInt(u16, t[0..4], 10) catch null;
}

fn dupeZ(allocator: Allocator, text: ?[]const u8) Allocator.Error!?[:0]u8 {
    const t = text orelse return null;
    return try allocator.dupeSentinel(u8, t, 0);
}

// ---- File names from details ----

/// The pattern file names are made from by default
pub const default_name_pattern = "{author} - {year} - {title}";

/// The longest name made, in bytes, less its extension: within every file system's 255
pub const name_max = 200;

/// A file name for a document saying `details`, from `pattern`, where "{title}",
/// "{author}", "{year}" and "{subject}" stand for its details; `ext` follows, as ".pdf".
/// What stands between two fields is left out with a field the document doesn't give,
/// so "{author} - {year} - {title}" gives "Author - Title" without a year. Characters no
/// file system takes are replaced. Null without a title, which every name needs.
pub fn fileName(allocator: Allocator, pattern: []const u8, details: Details, ext: []const u8) Allocator.Error!?[:0]u8 {
    const title = details.title orelse return null;
    if (std.mem.trim(u8, title, " \t").len == 0) return null;
    var year_buf: [8]u8 = undefined;
    const year: ?[]const u8 = if (details.year) |y| std.fmt.bufPrint(&year_buf, "{d}", .{y}) catch null else null;

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    // The pattern is text, a field, text, a field… text: text before the first field goes
    // with it, text after the last with it, and text between two given fields, after the
    // first of them, joins them
    var before: []const u8 = "";
    var after_last: []const u8 = "";
    var any = false;
    var first = true;
    var rest = pattern;
    while (true) {
        const open = std.mem.findScalar(u8, rest, '{');
        const close = if (open) |o| std.mem.findScalarPos(u8, rest, o, '}') else null;
        if (open == null or close == null) {
            if (any) after_last = rest;
            break;
        }
        const literal = rest[0..open.?];
        const name = rest[open.? + 1 .. close.?];
        rest = rest[close.? + 1 ..];
        // Text before the pattern's first field leads the name only with that field
        if (!any) before = if (first) literal else "";
        first = false;
        const value: ?[]const u8 = if (std.mem.eql(u8, name, "title"))
            title
        else if (std.mem.eql(u8, name, "author"))
            details.author
        else if (std.mem.eql(u8, name, "subject"))
            details.subject
        else if (std.mem.eql(u8, name, "year"))
            year
        else
            null;
        const text = std.mem.trim(u8, value orelse "", " \t\r\n");
        if (text.len == 0) continue;
        try appendSanitized(allocator, &out, before);
        try appendSanitized(allocator, &out, text);
        any = true;
        // What follows this field, up to the next, joins it to the next given one
        const next = std.mem.findScalar(u8, rest, '{') orelse rest.len;
        before = rest[0..next];
        after_last = before;
    }
    if (!any) return null;
    try appendSanitized(allocator, &out, after_last);

    var name = std.mem.trim(u8, out.items, " .");
    name = name[0..utf8Prefix(name, name_max)];
    name = std.mem.trimEnd(u8, name, " .");
    if (name.len == 0) return null;
    const reserved = isReservedName(name);
    return try std.fmt.allocPrintSentinel(allocator, "{s}{s}{s}", .{ name, if (reserved) "_" else "", ext }, 0);
}

/// `text` as a file name takes it: no separators, nothing Windows refuses, no runs of spaces
fn appendSanitized(allocator: Allocator, out: *std.ArrayList(u8), text: []const u8) Allocator.Error!void {
    for (text) |ch| {
        const mapped: []const u8 = switch (ch) {
            '/', '\\', '|' => "-",
            // "Title: Subtitle" as "Title - Subtitle"
            ':' => " -",
            '*', '?', '"', '<', '>' => "",
            0...31, 127 => " ",
            else => &.{ch},
        };
        for (mapped) |m| {
            if (m == ' ' and (out.items.len == 0 or out.items[out.items.len - 1] == ' ')) continue;
            try out.append(allocator, m);
        }
    }
}

/// The longest start of `text` of at most `max` bytes that doesn't split a character
fn utf8Prefix(text: []const u8, max: usize) usize {
    if (text.len <= max) return text.len;
    var end = max;
    while (end > 0 and (text[end] & 0xC0) == 0x80) end -= 1;
    return end;
}

/// Names Windows keeps for devices, whatever their extension
fn isReservedName(name: []const u8) bool {
    const stem = name[0 .. std.mem.findScalar(u8, name, '.') orelse name.len];
    inline for (.{ "CON", "PRN", "AUX", "NUL" }) |r| if (std.ascii.eqlIgnoreCase(stem, r)) return true;
    if (stem.len == 4 and std.ascii.isDigit(stem[3]) and stem[3] != '0') {
        if (std.ascii.startsWithIgnoreCase(stem, "COM") or std.ascii.startsWithIgnoreCase(stem, "LPT")) return true;
    }
    return false;
}

const tests = @import("Document/tests.zig");

test {
    _ = lookup;
    _ = @import("Document/xml_edit.zig");
    _ = @import("Document/archive.zig");
    _ = epub;
}

test "a DOI or arXiv identifier is found in text, less the punctuation after it" {
    const doi = scanIdentifier("See https://doi.org/10.1145/3290605.3300356. Thanks").?;
    try std.testing.expectEqual(Identifier.Kind.doi, doi.kind);
    try std.testing.expectEqualStrings("10.1145/3290605.3300356", doi.id);
    try std.testing.expectEqualStrings("10.1038/nature14539", scanIdentifier("(doi:10.1038/nature14539)").?.id);
    const arxiv = scanIdentifier("Preprint arXiv:2101.00001v2 [cs.CL] 1 Jan 2021").?;
    try std.testing.expectEqual(Identifier.Kind.arxiv, arxiv.kind);
    try std.testing.expectEqualStrings("2101.00001v2", arxiv.id);
    try std.testing.expectEqualStrings("hep-th/9901001", scanIdentifier("ARXIV: hep-th/9901001").?.id);
    // A version number or a price is no DOI
    try std.testing.expect(scanIdentifier("version 10.12 costs 110.00/month, arXiv:12.3") == null);
}

test "an identifier is read as typed or pasted" {
    const doi = parseIdentifier(" https://doi.org/10.1109/CVPR.2016.90 ").?;
    try std.testing.expectEqual(Identifier.Kind.doi, doi.kind);
    try std.testing.expectEqualStrings("10.1109/CVPR.2016.90", doi.id);
    const bare = parseIdentifier("1706.03762v7").?;
    try std.testing.expectEqual(Identifier.Kind.arxiv, bare.kind);
    try std.testing.expectEqualStrings("1706.03762v7", bare.id);
    const url = parseIdentifier("https://arxiv.org/abs/hep-th/9901001").?;
    try std.testing.expectEqualStrings("hep-th/9901001", url.id);
    try std.testing.expectEqual(null, parseIdentifier("not one"));
}

test "a year is read from a date as written" {
    try std.testing.expectEqual(@as(?u16, 2019), parseYear(" 2019-05-04T10:00Z"));
    try std.testing.expectEqual(@as(?u16, 2019), parseYear("2019"));
    try std.testing.expectEqual(@as(?u16, null), parseYear("20190504"));
    try std.testing.expectEqual(@as(?u16, null), parseYear("May 2019"));
    try std.testing.expectEqual(@as(?u16, 2025), yearOf(1_747_724_646));
}

test "a PDF's details are probed, written back into it and read again" {
    const alloc = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    const path = tests.tmpPath("trapezist_library_pdf_test.pdf");
    const content = "BT /F1 12 Tf 72 700 Td (doi:10.1234/abcd.5678) Tj ET";
    var buf: [128]u8 = undefined;
    try tests.writePdf(io, path, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Contents 4 0 R /Resources << /Font << /F1 5 0 R >> >> >>",
        try std.fmt.bufPrint(&buf, "<< /Length {d} >> stream\n{s}\nendstream", .{ content.len, content }),
        "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
    });
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};

    {
        const p = try probe(alloc, io, path, .{ .w = 40, .h = 50 });
        defer p.deinit(alloc);
        try std.testing.expect(p.details.writable);
        try std.testing.expect(!p.details.signed);
        try std.testing.expectEqual(@as(u32, 1), p.details.pages);
        try std.testing.expect(p.details.title == null);
        try std.testing.expect(std.mem.startsWith(u8, p.details.format.?, "PDF"));
        // Letter, fit into 40×50
        try std.testing.expect(p.cover.?.width <= 40 and p.cover.?.height == 50);
    }

    try write(alloc, io, path, &.{
        .{ .field = .title, .value = "Deep Learning" },
        .{ .field = .author, .value = "LeCun, Bengio, Hinton" },
        .{ .field = .keywords, .value = "" },
    });
    {
        const p = try probe(alloc, io, path, null);
        defer p.deinit(alloc);
        try std.testing.expectEqualStrings("Deep Learning", p.details.get(.title).?);
        try std.testing.expectEqualStrings("LeCun, Bengio, Hinton", p.details.get(.author).?);
        try std.testing.expect(p.details.keywords == null);
        try std.testing.expect(p.cover == null);
    }

    // Appended keywords go once
    for (0..2) |_| try write(alloc, io, path, &.{.{ .field = .keywords, .value = "AI", .mode = .append }});
    try write(alloc, io, path, &.{.{ .field = .keywords, .value = "Vision", .mode = .append }});
    try write(alloc, io, path, &.{.{ .field = .keywords, .value = "vision", .mode = .append }});
    {
        const p = try probe(alloc, io, path, null);
        defer p.deinit(alloc);
        try std.testing.expectEqualStrings("AI, Vision", p.details.keywords.?);
    }

    var err_buf: [256]u8 = undefined;
    const doc = try Document.open(alloc, io, path, null, &err_buf);
    defer doc.deinit();
    var id_buf: [256]u8 = undefined;
    const id = findIdentifier(alloc, doc, &id_buf).?;
    try std.testing.expectEqual(Identifier.Kind.doi, id.kind);
    try std.testing.expectEqualStrings("10.1234/abcd.5678", id.id);
}

test "writing to a signed PDF appends to it, leaving the signed bytes as they were" {
    const alloc = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    const path = tests.tmpPath("trapezist_library_signed_test.pdf");
    try tests.writePdf(io, path, &.{
        "<< /Type /Catalog /Pages 2 0 R /AcroForm << /Fields [4 0 R] /SigFlags 3 >> >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Annots [4 0 R] >>",
        "<< /Type /Annot /Subtype /Widget /FT /Sig /T (Approval) /Rect [72 700 300 740] /P 3 0 R /F 4 /V 5 0 R >>",
        "<< /Type /Sig /Filter /Adobe.PPKLite /SubFilter /adbe.pkcs7.detached /ByteRange [0 5 8 2] /Contents <00> >>",
    });
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};
    const before = try std.Io.Dir.cwd().readFileAlloc(io, path, alloc, .unlimited);
    defer alloc.free(before);

    {
        const p = try probe(alloc, io, path, null);
        defer p.deinit(alloc);
        try std.testing.expect(p.details.signed);
    }
    try write(alloc, io, path, &.{.{ .field = .subject, .value = "Approved" }});

    const after = try std.Io.Dir.cwd().readFileAlloc(io, path, alloc, .unlimited);
    defer alloc.free(after);
    try std.testing.expect(after.len > before.len);
    try std.testing.expectEqualSlices(u8, before, after[0..before.len]);
    const p = try probe(alloc, io, path, null);
    defer p.deinit(alloc);
    try std.testing.expectEqualStrings("Approved", p.details.subject.?);
}

test "an EPUB's details come from its package, every author and subject" {
    const alloc = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    const path = tests.tmpPath("trapezist_library_epub_test.epub");
    try tests.writeEpub(io, path,
        \\<dc:title>Ç'est la vie</dc:title><dc:creator> Anna Müller </dc:creator><dc:creator>Ben Ng</dc:creator>
        \\<dc:subject>Fiction</dc:subject><dc:subject/><dc:subject>Paris</dc:subject><dc:date>1999-12-31</dc:date>
    , "<p>Hi</p>");
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};

    const p = try probe(alloc, io, path, null);
    defer p.deinit(alloc);
    try std.testing.expectEqualStrings("Ç'est la vie", p.details.title.?);
    try std.testing.expectEqualStrings("Anna Müller, Ben Ng", p.details.author.?);
    try std.testing.expectEqualStrings("Fiction, Paris", p.details.keywords.?);
    try std.testing.expectEqual(@as(?u16, 1999), p.details.year);
    try std.testing.expect(p.details.writable);
}

test "an EPUB's details are written into its package, the rest of the book kept" {
    const alloc = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    const path = tests.tmpPath("trapezist_library_epub_write_test.epub");
    try tests.writeEpub(io, path,
        \\<dc:title>Old</dc:title><dc:creator>A</dc:creator><dc:creator>B</dc:creator><dc:subject>Fiction</dc:subject><dc:date>1999</dc:date>
    , "<p>Hi</p>");
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};

    try write(alloc, io, path, &.{
        .{ .field = .title, .value = "Ça & co" },
        .{ .field = .author, .value = "Zoë" },
        .{ .field = .subject, .value = "About it" },
        .{ .field = .keywords, .value = "Paris", .mode = .append },
    });
    const p = try probe(alloc, io, path, .{ .w = 10, .h = 10 });
    defer p.deinit(alloc);
    try std.testing.expectEqualStrings("Ça & co", p.details.title.?);
    try std.testing.expectEqualStrings("Zoë", p.details.author.?);
    try std.testing.expectEqualStrings("About it", p.details.subject.?);
    try std.testing.expectEqualStrings("Fiction, Paris", p.details.keywords.?);
    try std.testing.expectEqual(@as(?u16, 1999), p.details.year);
    // Still a book MuPDF reads, its "mimetype" first and stored
    try std.testing.expectEqual(@as(u32, 1), p.details.pages);
    try std.testing.expect(p.cover != null);
    var head: [38]u8 = undefined;
    const file = try std.Io.Dir.openFileAbsolute(io, path, .{});
    defer file.close(io);
    _ = try file.readPositionalAll(io, &head, 0);
    try std.testing.expectEqualStrings("mimetype", head[30..38]);
    try std.testing.expectEqual(@as(u16, 0), std.mem.readInt(u16, head[8..10], .little));

    // Removing a field takes its elements out
    try write(alloc, io, path, &.{.{ .field = .keywords, .value = "" }});
    const q = try probe(alloc, io, path, null);
    defer q.deinit(alloc);
    try std.testing.expect(q.details.keywords == null);
    try std.testing.expectEqualStrings("Zoë", q.details.author.?);

    // Each author an element of their own
    try write(alloc, io, path, &.{.{ .field = .author, .value = "Zoë; Ann Lee" }});
    const r = try probe(alloc, io, path, null);
    defer r.deinit(alloc);
    try std.testing.expectEqualStrings("Zoë, Ann Lee", r.details.author.?);
}

test "what a write returns is what probing the file says after it" {
    const alloc = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    const path = tests.tmpPath("trapezist_library_write_read_test.epub");
    try tests.writeEpub(io, path,
        \\<dc:title>Old</dc:title><dc:creator>A</dc:creator><dc:date>1999</dc:date>
    , "<p>Hi</p>");
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};

    const before = try probe(alloc, io, path, null);
    defer before.deinit(alloc);
    const changes: []const Change = &.{
        .{ .field = .title, .value = "New" },
        .{ .field = .keywords, .value = "Paris", .mode = .append },
    };
    const known = try writeRead(alloc, io, path, changes, before.details);
    defer known.deinit(alloc);
    const after = try probe(alloc, io, path, null);
    defer after.deinit(alloc);
    for ([_]Details{ known, try writeRead(alloc, io, path, changes, null) }, 0..) |d, i| {
        defer if (i == 1) d.deinit(alloc);
        inline for (.{ "format", "title", "author", "subject", "keywords" }) |name| {
            try std.testing.expectEqualDeep(@field(after.details, name), @field(d, name));
        }
        try std.testing.expectEqual(after.details.year, d.year);
        try std.testing.expectEqual(after.details.pages, d.pages);
        try std.testing.expectEqual(after.details.writable, d.writable);
    }
}

test "a comic's details are written into its ComicInfo.xml, made if missing" {
    const alloc = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    const path = tests.tmpPath("trapezist_library_comic_write_test.cbz");
    const png = "\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR\x00\x00\x00\x01\x00\x00\x00\x01\x08\x06\x00\x00\x00\x1f\x15\xc4\x89\x00\x00\x00\x0aIDATx\x9cc\x00\x01\x00\x00\x05\x00\x01\x0d\x0a\x2d\xb4\x00\x00\x00\x00IEND\xaeB`\x82";
    try tests.writeZip(io, path, &.{.{ "001.png", png }});
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};

    const before = try probe(alloc, io, path, null);
    defer before.deinit(alloc);
    try std.testing.expect(before.details.writable);
    try write(alloc, io, path, &.{
        .{ .field = .title, .value = "Le Lotus bleu" },
        .{ .field = .author, .value = "Hergé" },
        .{ .field = .keywords, .value = "Adventure" },
    });
    const p = try probe(alloc, io, path, .{ .w = 10, .h = 10 });
    defer p.deinit(alloc);
    try std.testing.expectEqualStrings("Le Lotus bleu", p.details.title.?);
    try std.testing.expectEqualStrings("Hergé", p.details.author.?);
    try std.testing.expectEqualStrings("Adventure", p.details.keywords.?);
    try std.testing.expectEqual(@as(u32, 1), p.details.pages);
    try std.testing.expect(p.cover != null);

    // An existing one keeps what isn't changed
    try write(alloc, io, path, &.{.{ .field = .author, .value = "Georges Remi" }});
    const q = try probe(alloc, io, path, null);
    defer q.deinit(alloc);
    try std.testing.expectEqualStrings("Le Lotus bleu", q.details.title.?);
    try std.testing.expectEqualStrings("Georges Remi", q.details.author.?);
}

test "a comic's details come from its ComicInfo.xml" {
    const alloc = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    const path = tests.tmpPath("trapezist_library_comic_test.cbz");
    // A 1×1 PNG
    const png = "\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR\x00\x00\x00\x01\x00\x00\x00\x01\x08\x06\x00\x00\x00\x1f\x15\xc4\x89\x00\x00\x00\x0aIDATx\x9cc\x00\x01\x00\x00\x05\x00\x01\x0d\x0a\x2d\xb4\x00\x00\x00\x00IEND\xaeB`\x82";
    try tests.writeZip(io, path, &.{
        .{ "001.png", png },
        .{ comic.entry_name, "<?xml version=\"1.0\"?><ComicInfo><Series>Tintin</Series><Number>3</Number><Writer>Hergé</Writer><Year>1931</Year><Genre>Adventure</Genre></ComicInfo>" },
    });
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};

    const p = try probe(alloc, io, path, .{ .w = 10, .h = 10 });
    defer p.deinit(alloc);
    try std.testing.expectEqualStrings("Tintin #3", p.details.title.?);
    try std.testing.expectEqualStrings("Hergé", p.details.author.?);
    try std.testing.expectEqualStrings("Adventure", p.details.keywords.?);
    try std.testing.expectEqual(@as(?u16, 1931), p.details.year);
    try std.testing.expectEqual(@as(u32, 1), p.details.pages);
    try std.testing.expectEqualStrings("CBZ", p.details.format.?);
    try std.testing.expect(p.cover != null);
}

test "a file name is made from a document's details, leaving out what it doesn't give" {
    const a = std.testing.allocator;
    var d: Details = .{ .title = @constCast("CRC: a Guide"), .author = @constCast("Kadatch, Jenkins"), .year = 2010 };
    const full = (try fileName(a, default_name_pattern, d, ".pdf")).?;
    defer a.free(full);
    try std.testing.expectEqualStrings("Kadatch, Jenkins - 2010 - CRC - a Guide.pdf", full);

    d.year = null;
    const no_year = (try fileName(a, default_name_pattern, d, ".pdf")).?;
    defer a.free(no_year);
    try std.testing.expectEqualStrings("Kadatch, Jenkins - CRC - a Guide.pdf", no_year);

    d.author = null;
    const title_only = (try fileName(a, default_name_pattern, d, ".pdf")).?;
    defer a.free(title_only);
    try std.testing.expectEqualStrings("CRC - a Guide.pdf", title_only);

    d.title = @constCast("con");
    const reserved = (try fileName(a, "{title}", d, ".pdf")).?;
    defer a.free(reserved);
    try std.testing.expectEqualStrings("con_.pdf", reserved);

    d.title = @constCast("What? <Really> \"so\" / or\tnot.");
    const odd = (try fileName(a, "[{year}] {title}", d, ".epub")).?;
    defer a.free(odd);
    try std.testing.expectEqualStrings("What Really so - or not.epub", odd);

    d.title = null;
    try std.testing.expectEqual(null, try fileName(a, default_name_pattern, d, ".pdf"));
}
