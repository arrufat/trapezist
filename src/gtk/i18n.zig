//! Translations with gettext. Strings to translate go through `tr`, or `trn` for those
//! that change with a number; `mark` and `markn` mark those in tables, translated where
//! they are used. `zig build pot` gathers them into po/trapezist.pot.
//!
//! Strings with values use printf's `%s` and `%d`, as translators expect, through
//! `print`: Zig's format strings are fixed at compile time.

const std = @import("std");
const c = @import("c");

pub const domain = "trapezist";

/// Before any window; translations are in ../share/locale from the executable, as
/// installed and as bundled
pub fn init(io: std.Io) void {
    _ = c.setlocale(c.LC_ALL, "");
    var dir_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = std.process.executableDirPath(io, &dir_buf) catch return;
    var locale_buf: [std.Io.Dir.max_path_bytes + 32]u8 = undefined;
    const locale_dir = std.fmt.bufPrintSentinel(&locale_buf, "{s}/../share/locale", .{dir_buf[0..len]}, 0) catch return;
    _ = c.bindtextdomain(domain, locale_dir.ptr);
    _ = c.bind_textdomain_codeset(domain, "UTF-8");
    _ = c.textdomain(domain);
}

/// The translation of `msgid`, or `msgid` itself
pub fn tr(msgid: [*:0]const u8) [*:0]const u8 {
    return c.g_dgettext(domain, msgid);
}

/// The translation for `n`, which picks between `one` and `many` in English
pub fn trn(one: [*:0]const u8, many: [*:0]const u8, n: usize) [*:0]const u8 {
    // gulong is 32 bits on Windows; past that, any large count picks the plural
    return c.g_dngettext(domain, one, many, std.math.lossyCast(c.gulong, n));
}

/// Marks a string for translation where it can't be translated yet, as in a table
pub fn mark(comptime msgid: [:0]const u8) [:0]const u8 {
    return msgid;
}

/// A string that changes with a number, from `markn`
pub const Plural = struct {
    one: [:0]const u8,
    many: [:0]const u8,

    pub fn tr(p: Plural, n: usize) [*:0]const u8 {
        return trn(p.one, p.many, n);
    }
};

/// As `mark`, for `trn`
pub fn markn(comptime one: [:0]const u8, comptime many: [:0]const u8) Plural {
    return .{ .one = one, .many = many };
}

/// printf into `buf`, cut short to fit; `args` are C values, strings null-terminated
pub fn print(buf: []u8, format: [*:0]const u8, args: anytype) [:0]const u8 {
    std.debug.assert(buf.len > 0);
    const n = @call(.auto, c.g_snprintf, .{ buf.ptr, @as(c.gulong, @intCast(buf.len)), format } ++ args);
    const len = @min(@as(usize, @intCast(@max(n, 0))), buf.len - 1);
    return buf[0..len :0];
}
