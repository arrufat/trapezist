//! Pure-Zig Vim navigation state: marks, numeric count / chord prefix state, and link-hint labels.
//! Kept free of GTK imports so `zig build test` can exercise it headlessly.

const std = @import("std");
pub const ScrollPos = @import("core").geometry.ScrollPos;

/// Per-document named marks (`a`..`z`) and the previous jump position (`''` / `` `` ``).
pub const Marks = struct {
    slots: [26]?ScrollPos = @splat(null),
    last_jump: ?ScrollPos = null,

    pub fn set(self: *Marks, ch: u8, pos: ScrollPos) bool {
        if (ch < 'a' or ch > 'z') return false;
        self.slots[ch - 'a'] = pos;
        return true;
    }

    pub fn get(self: *const Marks, ch: u8) ?ScrollPos {
        if (ch < 'a' or ch > 'z') return null;
        return self.slots[ch - 'a'];
    }

    pub fn recordJump(self: *Marks, from: ScrollPos) void {
        self.last_jump = from;
    }

    pub fn swapLastJump(self: *Marks, current: ScrollPos) ?ScrollPos {
        const dest = self.last_jump orelse return null;
        self.last_jump = current;
        return dest;
    }

    pub fn clear(self: *Marks) void {
        self.slots = @splat(null);
        self.last_jump = null;
    }
};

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

    pub fn takeCount(self: *Pending) ?usize {
        const val = self.parseCount();
        self.count_len = 0;
        return val;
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

    /// Writes a fixed-length base-26 big-endian label into `out[0..len]` and returns `len`.
    pub fn labelFor(index: usize, len: u8, out: *[4]u8) u8 {
        var rem = index;
        var i: usize = len;
        while (i > 0) {
            i -= 1;
            out[i] = alphabet[rem % alphabet.len];
            rem /= alphabet.len;
        }
        return len;
    }

    pub const Match = union(enum) {
        exact: usize,
        partial: usize,
        none,
    };

    /// Checks `typed` against items having `.label: [4]u8` and `.label_len: u8`.
    pub fn matchTyped(typed: []const u8, items: anytype) Match {
        if (typed.len == 0) return .none;
        var partial: usize = 0;
        for (items, 0..) |item, i| {
            const label = item.label[0..item.label_len];
            if (std.mem.eql(u8, label, typed)) return .{ .exact = i };
            if (std.mem.startsWith(u8, label, typed)) partial += 1;
        }
        if (partial > 0) return .{ .partial = partial };
        return .none;
    }
};

test "Marks set, get, swap, and clear" {
    var m: Marks = .{};
    try std.testing.expectEqual(@as(?ScrollPos, null), m.get('a'));
    try std.testing.expect(!m.set('A', .{ .x = 1, .y = 2 }));
    try std.testing.expect(!m.set('0', .{ .x = 1, .y = 2 }));
    try std.testing.expect(m.set('a', .{ .x = 10, .y = 20 }));
    try std.testing.expect(m.set('z', .{ .x = 30, .y = 40 }));
    try std.testing.expectEqual(@as(f64, 20), m.get('a').?.y);
    try std.testing.expectEqual(@as(f64, 40), m.get('z').?.y);
    try std.testing.expectEqual(@as(?ScrollPos, null), m.get('m'));

    try std.testing.expectEqual(@as(?ScrollPos, null), m.swapLastJump(.{ .x = 1, .y = 2 }));
    m.recordJump(.{ .x = 5, .y = 100 });
    const prev = m.swapLastJump(.{ .x = 9, .y = 500 }).?;
    try std.testing.expectEqual(@as(f64, 100), prev.y);
    const back = m.swapLastJump(.{ .x = 5, .y = 100 }).?;
    try std.testing.expectEqual(@as(f64, 500), back.y);

    m.clear();
    try std.testing.expectEqual(@as(?ScrollPos, null), m.get('a'));
    try std.testing.expectEqual(@as(?ScrollPos, null), m.last_jump);
}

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
    try std.testing.expectEqual(@as(?usize, 10), p.takeCount());
    try std.testing.expectEqualStrings("g", p.format(&buf));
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
            e.label_len = HintLabels.labelFor(i, len, &e.label);
            try std.testing.expectEqual(len, e.label_len);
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
            const prefix = first[0..1];
            const m = HintLabels.matchTyped(prefix, list);
            try std.testing.expect(m == .partial and m.partial >= 1);
        }
        try std.testing.expectEqual(HintLabels.Match.none, HintLabels.matchTyped("!", list));
        try std.testing.expectEqual(HintLabels.Match.none, HintLabels.matchTyped("", list));
    }
}
