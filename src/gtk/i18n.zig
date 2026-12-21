//! Gettext bindings (`tr`, `trn`, `mark`, `markn`) and `g_snprintf` formatting for translated strings.

const std = @import("std");
const c = @import("c");

pub const domain = "trapezist";

/// Initialize gettext from `../share/locale` relative to the executable.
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

/// Translate `msgid` in the app gettext domain.
pub fn tr(msgid: [*:0]const u8) [*:0]const u8 {
    return c.g_dgettext(domain, msgid);
}

/// Plural translation for count `n`.
pub fn trn(one: [*:0]const u8, many: [*:0]const u8, n: usize) [*:0]const u8 {
    // gulong is 32 bits on Windows; saturating cast preserves plural form for large counts.
    return c.g_dngettext(domain, one, many, std.math.lossyCast(c.gulong, n));
}

/// Mark a comptime string literal for `xgettext` extraction without translating immediately.
pub fn mark(comptime msgid: [:0]const u8) [:0]const u8 {
    return msgid;
}

/// Deferred plural translation pair produced by `markn`.
pub const Plural = struct {
    one: [:0]const u8,
    many: [:0]const u8,

    pub fn tr(p: Plural, n: usize) [*:0]const u8 {
        return trn(p.one, p.many, n);
    }
};

/// Mark a singular/plural pair for `xgettext` extraction.
pub fn markn(comptime one: [:0]const u8, comptime many: [:0]const u8) Plural {
    return .{ .one = one, .many = many };
}

/// Format a translated printf `format` into `buf` (truncated to fit, NUL-terminated).
pub fn print(buf: []u8, format: [*:0]const u8, args: anytype) [:0]const u8 {
    std.debug.assert(buf.len > 0);
    const n = @call(.auto, c.g_snprintf, .{ buf.ptr, @as(c.gulong, @intCast(buf.len)), format } ++ args);
    const len = @min(@as(usize, @intCast(@max(n, 0))), buf.len - 1);
    return buf[0..len :0];
}
