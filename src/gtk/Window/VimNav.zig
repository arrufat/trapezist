//! Pure-Zig Vim navigation state: numeric count / chord prefix state, and link-hint labels.
//! Kept free of GTK imports so `zig build test` can exercise it headlessly.

const std = @import("std");

pub const Mode = enum {
    none,
    g,
    mark_set,
    mark_jump,
};

/// Pending numeric count prefix and multi-key chord mode.
pub const Pending = struct {
    count: [6]u8 = undefined,
    count_len: u8 = 0,
    mode: Mode = .none,

    /// Appends a digit to the pending count. Bare leading `'0'` is rejected so it can stay zoom-reset.
    pub fn pushDigit(self: *Pending, ch: u8) bool {
        if (ch < '0' or ch > '9') return false;
        if (ch == '0' and self.count_len == 0) return false;
        if (self.count_len >= self.count.len) return true;
        self.count[self.count_len] = ch;
        self.count_len += 1;
        return true;
    }

    pub fn popDigit(self: *Pending) bool {
        if (self.count_len == 0) return false;
        self.count_len -= 1;
        return true;
    }

    pub fn parseCount(self: *const Pending) ?usize {
        if (self.count_len == 0) return null;
        return std.fmt.parseInt(usize, self.count[0..self.count_len], 10) catch null;
    }

    pub fn clear(self: *Pending) void {
        self.count_len = 0;
        self.mode = .none;
    }

    pub fn isActive(self: *const Pending) bool {
        return self.count_len > 0 or self.mode != .none;
    }

    pub fn format(self: *const Pending, buf: []u8) [:0]const u8 {
        const suffix: []const u8 = switch (self.mode) {
            .none => "",
            .g => "g",
            .mark_set => "m",
            .mark_jump => "'",
        };
        const digits = self.count[0..self.count_len];
        return std.fmt.bufPrintSentinel(buf, "{s}{s}", .{ digits, suffix }, 0) catch "";
    }
};

/// Home-row-first label generator and prefix matcher for keyboard link hints.
pub const HintLabels = struct {
    pub const alphabet = "asdfghjklqwertyuiopzxcvbnm";

    pub fn labelLen(count: usize) u8 {
        if (count <= alphabet.len) return 1;
        if (count <= alphabet.len * alphabet.len) return 2;
        return 3;
    }

    /// Writes a fixed-length base-26 big-endian label into `out[0..len]`.
    pub fn labelFor(index: usize, len: u8, out: *[4]u8) void {
        var rem = index;
        var i: usize = len;
        while (i > 0) {
            i -= 1;
            out[i] = alphabet[rem % alphabet.len];
            rem /= alphabet.len;
        }
    }

    pub const Match = union(enum) {
        exact: usize,
        partial,
        none,
    };

    /// Checks `typed` against items having `.label: [4]u8` and `.label_len: u8`.
    pub fn matchTyped(typed: []const u8, items: anytype) Match {
        if (typed.len == 0) return .none;
        var partial = false;
        for (items, 0..) |item, i| {
            const label = item.label[0..item.label_len];
            if (std.mem.eql(u8, label, typed)) return .{ .exact = i };
            if (std.mem.startsWith(u8, label, typed)) partial = true;
        }
        return if (partial) .partial else .none;
    }
};

test "Pending counts, modes, and formatting" {
    var p: Pending = .{};
    try std.testing.expect(!p.isActive());
    // Bare '0' is rejected so it still triggers zoom reset
    try std.testing.expect(!p.pushDigit('0'));
    try std.testing.expect(!p.pushDigit('x'));
    try std.testing.expect(p.pushDigit('1'));
    try std.testing.expect(p.pushDigit('0'));
    try std.testing.expect(p.isActive());
    try std.testing.expectEqual(@as(?usize, 10), p.parseCount());

    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("10", p.format(&buf));
    p.mode = .g;
    try std.testing.expectEqualStrings("10g", p.format(&buf));
    p.clear();
    try std.testing.expect(!p.isActive());
    try std.testing.expectEqualStrings("", p.format(&buf));

    try std.testing.expect(p.pushDigit('4'));
    try std.testing.expect(p.pushDigit('2'));
    try std.testing.expect(p.popDigit());
    try std.testing.expectEqual(@as(?usize, 4), p.parseCount());
    try std.testing.expect(p.popDigit());
    try std.testing.expect(!p.popDigit());
    try std.testing.expect(!p.isActive());

    p.mode = .mark_set;
    try std.testing.expectEqualStrings("m", p.format(&buf));
    p.mode = .mark_jump;
    try std.testing.expectEqualStrings("'", p.format(&buf));
}

test "HintLabels uniqueness, prefix-freeness, and matching" {
    const Entry = struct { label: [4]u8 = undefined, label_len: u8 = 0 };
    const counts = [_]usize{ 1, 26, 27, 100, 700 };
    for (counts) |n| {
        const len = HintLabels.labelLen(n);
        const expected_len: u8 = if (n <= 26) 1 else if (n <= 676) 2 else 3;
        try std.testing.expectEqual(expected_len, len);

        const list = try std.testing.allocator.alloc(Entry, n);
        defer std.testing.allocator.free(list);
        for (list, 0..) |*e, i| {
            HintLabels.labelFor(i, len, &e.label);
            e.label_len = len;
        }
        // Verify uniqueness (fixed length guarantees prefix-freeness once unique)
        for (list, 0..) |a, i| {
            const al = a.label[0..a.label_len];
            for (list[i + 1 ..]) |b| {
                const bl = b.label[0..b.label_len];
                try std.testing.expect(!std.mem.eql(u8, al, bl));
            }
        }

        // Verify matching
        const first = list[0].label[0..list[0].label_len];
        try std.testing.expectEqual(HintLabels.Match{ .exact = 0 }, HintLabels.matchTyped(first, list));
        const last = list[n - 1].label[0..list[n - 1].label_len];
        try std.testing.expectEqual(HintLabels.Match{ .exact = n - 1 }, HintLabels.matchTyped(last, list));
        if (len >= 2) {
            try std.testing.expectEqual(HintLabels.Match.partial, HintLabels.matchTyped(first[0..1], list));
        }
        try std.testing.expectEqual(HintLabels.Match.none, HintLabels.matchTyped("!", list));
        try std.testing.expectEqual(HintLabels.Match.none, HintLabels.matchTyped("", list));
    }
}
