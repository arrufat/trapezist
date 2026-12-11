//! Word diff of two documents, linear-space Myers, and the pairing of their pages

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Op = enum { equal, delete, insert };

/// `len` words equal from `a[a]` and `b[b]`, deleted from `a[a]`, or inserted from `b[b]`
pub const Run = struct {
    op: Op,
    a: usize,
    b: usize,
    len: usize,
};

pub const max_edit_distance: usize = 50_000;

/// Shorter equal runs between two changes join them, so a reworded sentence is one change
const min_equal_bridge: usize = 3;

pub const Error = error{ OutOfMemory, TooDifferent, Canceled };

/// Set from another thread to stop a diff
pub const Cancel = ?*const std.atomic.Value(bool);

pub fn isCanceled(cancel: Cancel) bool {
    return if (cancel) |c| c.load(.monotonic) else false;
}

/// Runs turning `a` into `b`; caller frees
pub fn diff(allocator: Allocator, a: []const u64, b: []const u64, cancel: Cancel) Error![]Run {
    return diffWithLimit(allocator, a, b, max_edit_distance, cancel);
}

/// As `diff`, giving up past `d_limit` edits
pub fn diffWithLimit(allocator: Allocator, a: []const u64, b: []const u64, d_limit: usize, cancel: Cancel) Error![]Run {
    if (isCanceled(cancel)) return error.Canceled;

    // Only what's between the common ends costs anything
    const ends = commonEnds(a, b, 0, a.len, 0, b.len);
    const n = a.len - ends.pre - ends.suf;
    const m = b.len - ends.pre - ends.suf;
    if (n > 0 and m > 0 and n + m - 2 * try sharedWords(allocator, a[ends.pre..][0..n], b[ends.pre..][0..m]) > d_limit) return error.TooDifferent;
    const max_d = @min((n + m + 1) / 2, (d_limit + 1) / 2);
    const vf = try allocator.alloc(isize, 2 * max_d + 3);
    defer allocator.free(vf);
    const vb = try allocator.alloc(isize, 2 * max_d + 3);
    defer allocator.free(vb);

    var raw: std.ArrayList(Run) = .empty;
    defer raw.deinit(allocator);
    var ctx: Myers = .{
        .allocator = allocator,
        .a = a,
        .b = b,
        .vf = vf,
        .vb = vb,
        .offset = @intCast(max_d + 1),
        .cancel = cancel,
        .out = &raw,
    };
    try ctx.diffRange(0, a.len, 0, b.len, d_limit);
    return cleanup(allocator, raw.items);
}

/// How many words `a` and `b` have in common, repeats counted: at most their longest
/// common subsequence, so `a.len + b.len` less twice this is at most the edit distance
fn sharedWords(allocator: Allocator, a: []const u64, b: []const u64) Allocator.Error!usize {
    var counts: std.AutoHashMapUnmanaged(u64, u32) = .empty;
    defer counts.deinit(allocator);
    try counts.ensureTotalCapacity(allocator, @intCast(@min(a.len, std.math.maxInt(u32))));
    for (a) |h| {
        const gop = counts.getOrPutAssumeCapacity(h);
        gop.value_ptr.* = if (gop.found_existing) gop.value_ptr.* + 1 else 1;
    }
    var shared: usize = 0;
    for (b) |h| if (counts.getPtr(h)) |n| if (n.* > 0) {
        n.* -= 1;
        shared += 1;
    };
    return shared;
}

/// Lengths of the common prefix and suffix of `a[a0..a1]` and `b[b0..b1]`, not overlapping
fn commonEnds(a: []const u64, b: []const u64, a0: usize, a1: usize, b0: usize, b1: usize) struct { pre: usize, suf: usize } {
    var pre: usize = 0;
    while (a0 + pre < a1 and b0 + pre < b1 and a[a0 + pre] == b[b0 + pre]) pre += 1;
    var suf: usize = 0;
    while (a0 + pre + suf < a1 and b0 + pre + suf < b1 and a[a1 - 1 - suf] == b[b1 - 1 - suf]) suf += 1;
    return .{ .pre = pre, .suf = suf };
}

const Snake = struct {
    x0: usize,
    y0: usize,
    x1: usize,
    y1: usize,
    d: usize,
};

const Myers = struct {
    allocator: Allocator,
    a: []const u64,
    b: []const u64,
    vf: []isize,
    vb: []isize,
    offset: isize,
    cancel: Cancel,
    out: *std.ArrayList(Run),

    fn emit(self: *Myers, run: Run) !void {
        if (run.len == 0) return;
        if (self.out.items.len > 0) {
            const last = &self.out.items[self.out.items.len - 1];
            if (last.op == run.op) {
                last.len += run.len;
                return;
            }
        }
        try self.out.append(self.allocator, run);
    }

    fn diffRange(self: *Myers, init_a0: usize, init_a1: usize, init_b0: usize, init_b1: usize, d_limit: usize) Error!void {
        if (isCanceled(self.cancel)) return error.Canceled;

        const ends = commonEnds(self.a, self.b, init_a0, init_a1, init_b0, init_b1);
        const suf = ends.suf;
        try self.emit(.{ .op = .equal, .a = init_a0, .b = init_b0, .len = ends.pre });
        const a0 = init_a0 + ends.pre;
        const b0 = init_b0 + ends.pre;
        const a1 = init_a1 - suf;
        const b1 = init_b1 - suf;

        const n = a1 - a0;
        const m = b1 - b0;
        if (n == 0) {
            if (m > 0) try self.emit(.{ .op = .insert, .a = a0, .b = b0, .len = m });
        } else if (m == 0) {
            try self.emit(.{ .op = .delete, .a = a0, .b = b0, .len = n });
        } else {
            const snake = try self.findMiddleSnake(a0, a1, b0, b1, d_limit);
            const left_limit = (snake.d + 1) / 2;
            const right_limit = snake.d / 2;
            try self.diffRange(a0, a0 + snake.x0, b0, b0 + snake.y0, left_limit);
            if (snake.x1 > snake.x0) {
                try self.emit(.{ .op = .equal, .a = a0 + snake.x0, .b = b0 + snake.y0, .len = snake.x1 - snake.x0 });
            }
            try self.diffRange(a0 + snake.x1, a1, b0 + snake.y1, b1, right_limit);
        }

        if (suf > 0) try self.emit(.{ .op = .equal, .a = a1, .b = b1, .len = suf });
    }

    fn findMiddleSnake(self: *Myers, a0: usize, a1: usize, b0: usize, b1: usize, d_limit: usize) Error!Snake {
        const n: isize = @intCast(a1 - a0);
        const m: isize = @intCast(b1 - b0);
        const delta: isize = n - m;
        const odd = (@abs(delta) & 1) == 1;
        const max_d: isize = @intCast(@min((a1 - a0 + b1 - b0 + 1) / 2, (d_limit + 1) / 2));

        const off = self.offset;
        var d: isize = 0;
        while (d <= max_d) : (d += 1) {
            if ((d & 63) == 0 and isCanceled(self.cancel)) return error.Canceled;

            // Forward step
            var k: isize = -d;
            while (k <= d) : (k += 2) {
                var x: isize = if (d == 0)
                    0
                else if (k == -d or (k != d and self.vf[@intCast(k - 1 + off)] < self.vf[@intCast(k + 1 + off)]))
                    self.vf[@intCast(k + 1 + off)]
                else
                    self.vf[@intCast(k - 1 + off)] + 1;

                var y: isize = x - k;
                const x_start = x;
                const y_start = y;
                while (x < n and y < m and self.a[a0 + @as(usize, @intCast(x))] == self.b[b0 + @as(usize, @intCast(y))]) {
                    x += 1;
                    y += 1;
                }
                self.vf[@intCast(k + off)] = x;

                if (odd and k >= delta - (d - 1) and k <= delta + (d - 1)) {
                    const c = k - delta;
                    if (x >= self.vb[@intCast(c + off)]) {
                        const edit_d: usize = @intCast(2 * d - 1);
                        if (edit_d > d_limit) return error.TooDifferent;
                        return .{
                            .x0 = @intCast(x_start),
                            .y0 = @intCast(y_start),
                            .x1 = @intCast(x),
                            .y1 = @intCast(y),
                            .d = edit_d,
                        };
                    }
                }
            }

            // Backward step (indexed by c = k - delta)
            var c: isize = -d;
            while (c <= d) : (c += 2) {
                var x: isize = if (d == 0)
                    n
                else if (c == -d or (c != d and self.vb[@intCast(c + 1 + off)] <= self.vb[@intCast(c - 1 + off)]))
                    self.vb[@intCast(c + 1 + off)] - 1
                else
                    self.vb[@intCast(c - 1 + off)];

                const bk = c + delta;
                var y: isize = x - bk;
                const x_end = x;
                const y_end = y;
                while (x > 0 and y > 0 and self.a[a0 + @as(usize, @intCast(x - 1))] == self.b[b0 + @as(usize, @intCast(y - 1))]) {
                    x -= 1;
                    y -= 1;
                }
                self.vb[@intCast(c + off)] = x;

                if (!odd and bk >= -d and bk <= d) {
                    if (self.vf[@intCast(bk + off)] >= x) {
                        const edit_d: usize = @intCast(2 * d);
                        if (edit_d > d_limit) return error.TooDifferent;
                        return .{
                            .x0 = @intCast(x),
                            .y0 = @intCast(y),
                            .x1 = @intCast(x_end),
                            .y1 = @intCast(y_end),
                            .d = edit_d,
                        };
                    }
                }
            }
        }
        return error.TooDifferent;
    }
};

/// `runs` with short equal runs between changes joined into them, each change a
/// deletion, an insertion, or a deletion then an insertion
fn cleanup(allocator: Allocator, runs: []const Run) Allocator.Error![]Run {
    var out: std.ArrayList(Run) = .empty;
    errdefer out.deinit(allocator);

    var i: usize = 0;
    while (i < runs.len) {
        if (runs[i].op == .equal) {
            try out.append(allocator, runs[i]);
            i += 1;
            continue;
        }

        const a_start = runs[i].a;
        const b_start = runs[i].b;
        var a_end = a_start;
        var b_end = b_start;

        while (i < runs.len) {
            const r = runs[i];
            switch (r.op) {
                .delete => {
                    a_end = r.a + r.len;
                    i += 1;
                },
                .insert => {
                    b_end = r.b + r.len;
                    i += 1;
                },
                .equal => {
                    if (r.len < min_equal_bridge and i + 1 < runs.len and runs[i + 1].op != .equal) {
                        a_end = r.a + r.len;
                        b_end = r.b + r.len;
                        i += 1;
                    } else break;
                },
            }
        }

        if (a_end > a_start) {
            try out.append(allocator, .{ .op = .delete, .a = a_start, .b = b_start, .len = a_end - a_start });
        }
        if (b_end > b_start) {
            try out.append(allocator, .{ .op = .insert, .a = a_end, .b = b_start, .len = b_end - b_start });
        }
    }

    return out.toOwnedSlice(allocator);
}

// ---- Pages ----

pub const Sheet = struct {
    old: ?usize,
    new: ?usize,
};

/// Words an old and a new page must share to pair, so a footer alone doesn't
pub const min_shared_words: u32 = 3;

const PagePair = struct {
    old_page: u32,
    new_page: u32,
    weight: u32,

    fn lessThan(_: void, a: PagePair, b: PagePair) bool {
        if (a.new_page != b.new_page) return a.new_page < b.new_page;
        // Each new page pairs once: its later candidates can't chain onto earlier ones
        return a.old_page > b.old_page;
    }
};

/// Old and new pages paired in order, sharing the most words in all; pages between
/// pairs side by side as far as both sides have some. Caller frees.
pub fn pairPages(
    allocator: Allocator,
    runs: []const Run,
    old_word_pages: []const u32,
    new_word_pages: []const u32,
    old_pages: usize,
    new_pages: usize,
) Allocator.Error![]Sheet {
    // Pages only grow along the runs, so each pair's words come together
    var pairs: std.ArrayList(PagePair) = .empty;
    defer pairs.deinit(allocator);
    for (runs) |r| {
        if (r.op != .equal) continue;
        for (old_word_pages[r.a..][0..r.len], new_word_pages[r.b..][0..r.len]) |op, np| {
            if (pairs.items.len > 0) {
                const last = &pairs.items[pairs.items.len - 1];
                if (last.old_page == op and last.new_page == np) {
                    last.weight += 1;
                    continue;
                }
            }
            try pairs.append(allocator, .{ .old_page = op, .new_page = np, .weight = 1 });
        }
    }
    var kept: usize = 0;
    for (pairs.items) |p| if (p.weight >= min_shared_words) {
        pairs.items[kept] = p;
        kept += 1;
    };
    pairs.shrinkRetainingCapacity(kept);
    std.mem.sort(PagePair, pairs.items, {}, PagePair.lessThan);

    // Heaviest chain so far ending before each old page, in a Fenwick tree
    const BitEntry = struct { weight: u64 = 0, idx: ?usize = null };
    const bit = try allocator.alloc(BitEntry, old_pages + 1);
    defer allocator.free(bit);
    @memset(bit, .{});

    const prev_idx = try allocator.alloc(?usize, pairs.items.len);
    defer allocator.free(prev_idx);

    var best_overall: BitEntry = .{};
    for (pairs.items, 0..) |p, idx| {
        var best: BitEntry = .{};
        var q: usize = p.old_page;
        while (q > 0) : (q -= q & (~q + 1)) {
            if (bit[q].weight > best.weight) best = bit[q];
        }
        const total = best.weight + p.weight;
        prev_idx[idx] = best.idx;
        if (total > best_overall.weight) best_overall = .{ .weight = total, .idx = idx };

        var u: usize = @as(usize, p.old_page) + 1;
        while (u <= old_pages) : (u += u & (~u + 1)) {
            if (total > bit[u].weight) bit[u] = .{ .weight = total, .idx = idx };
        }
    }

    var matched: std.ArrayList(PagePair) = .empty;
    defer matched.deinit(allocator);
    var cur = best_overall.idx;
    while (cur) |idx| {
        try matched.append(allocator, pairs.items[idx]);
        cur = prev_idx[idx];
    }
    std.mem.reverse(PagePair, matched.items);

    var b: SheetBuilder = .{ .allocator = allocator };
    errdefer b.sheets.deinit(allocator);
    for (matched.items) |m| {
        try b.gap(m.old_page, m.new_page);
        try b.sheets.append(allocator, .{ .old = b.old, .new = b.new });
        b.old += 1;
        b.new += 1;
    }
    try b.gap(old_pages, new_pages);
    return b.sheets.toOwnedSlice(allocator);
}

const SheetBuilder = struct {
    allocator: Allocator,
    sheets: std.ArrayList(Sheet) = .empty,
    /// Next old and new page to place
    old: usize = 0,
    new: usize = 0,

    /// Pages before `old_end` and `new_end`, side by side while both have some
    fn gap(self: *SheetBuilder, old_end: usize, new_end: usize) Allocator.Error!void {
        while (self.old < old_end or self.new < new_end) {
            try self.sheets.append(self.allocator, .{
                .old = if (self.old < old_end) self.old else null,
                .new = if (self.new < new_end) self.new else null,
            });
            if (self.old < old_end) self.old += 1;
            if (self.new < new_end) self.new += 1;
        }
    }
};

// ---- Tests ----

fn verifyPatch(a: []const u64, b: []const u64, runs: []const Run) !void {
    var ai: usize = 0;
    var bi: usize = 0;
    for (runs) |r| {
        try std.testing.expect(r.len > 0);
        try std.testing.expectEqual(ai, r.a);
        try std.testing.expectEqual(bi, r.b);
        switch (r.op) {
            .equal => {
                try std.testing.expectEqualSlices(u64, a[ai .. ai + r.len], b[bi .. bi + r.len]);
                ai += r.len;
                bi += r.len;
            },
            .delete => ai += r.len,
            .insert => bi += r.len,
        }
    }
    try std.testing.expectEqual(a.len, ai);
    try std.testing.expectEqual(b.len, bi);
}

test "identical input" {
    const a = [_]u64{ 1, 2, 3, 4, 5 };
    const runs = try diff(std.testing.allocator, &a, &a, null);
    defer std.testing.allocator.free(runs);
    try verifyPatch(&a, &a, runs);
    try std.testing.expectEqual(1, runs.len);
    try std.testing.expectEqual(Run{ .op = .equal, .a = 0, .b = 0, .len = 5 }, runs[0]);
}

test "empty inputs" {
    const empty = [_]u64{};
    const runs = try diff(std.testing.allocator, &empty, &empty, null);
    defer std.testing.allocator.free(runs);
    try std.testing.expectEqual(0, runs.len);
}

test "all inserted" {
    const a = [_]u64{};
    const b = [_]u64{ 10, 20, 30 };
    const runs = try diff(std.testing.allocator, &a, &b, null);
    defer std.testing.allocator.free(runs);
    try verifyPatch(&a, &b, runs);
    try std.testing.expectEqual(1, runs.len);
    try std.testing.expectEqual(Run{ .op = .insert, .a = 0, .b = 0, .len = 3 }, runs[0]);
}

test "all deleted" {
    const a = [_]u64{ 10, 20, 30 };
    const b = [_]u64{};
    const runs = try diff(std.testing.allocator, &a, &b, null);
    defer std.testing.allocator.free(runs);
    try verifyPatch(&a, &b, runs);
    try std.testing.expectEqual(1, runs.len);
    try std.testing.expectEqual(Run{ .op = .delete, .a = 0, .b = 0, .len = 3 }, runs[0]);
}

test "replacement in the middle with prefix and suffix trimming" {
    const a = [_]u64{ 1, 2, 3, 40, 50, 6, 7, 8 };
    const b = [_]u64{ 1, 2, 3, 99, 6, 7, 8 };
    const runs = try diff(std.testing.allocator, &a, &b, null);
    defer std.testing.allocator.free(runs);
    try verifyPatch(&a, &b, runs);
    try std.testing.expectEqual(4, runs.len);
    try std.testing.expectEqual(Run{ .op = .equal, .a = 0, .b = 0, .len = 3 }, runs[0]);
    try std.testing.expectEqual(Run{ .op = .delete, .a = 3, .b = 3, .len = 2 }, runs[1]);
    try std.testing.expectEqual(Run{ .op = .insert, .a = 5, .b = 3, .len = 1 }, runs[2]);
    try std.testing.expectEqual(Run{ .op = .equal, .a = 5, .b = 4, .len = 3 }, runs[3]);
}

test "short-equality cleanup absorbs <3-word bridge but keeps >=3-word bridge" {
    // A 2-word bridge is absorbed
    const a1 = [_]u64{ 1, 2, 3, 100, 10, 11, 200, 4, 5, 6 };
    const b1 = [_]u64{ 1, 2, 3, 101, 10, 11, 201, 4, 5, 6 };
    const runs1 = try diff(std.testing.allocator, &a1, &b1, null);
    defer std.testing.allocator.free(runs1);
    try verifyPatch(&a1, &b1, runs1);
    try std.testing.expectEqual(4, runs1.len);
    try std.testing.expectEqual(Run{ .op = .delete, .a = 3, .b = 3, .len = 4 }, runs1[1]);
    try std.testing.expectEqual(Run{ .op = .insert, .a = 7, .b = 3, .len = 4 }, runs1[2]);

    // A 3-word bridge is kept
    const a2 = [_]u64{ 1, 2, 3, 100, 10, 11, 12, 200, 4, 5, 6 };
    const b2 = [_]u64{ 1, 2, 3, 101, 10, 11, 12, 201, 4, 5, 6 };
    const runs2 = try diff(std.testing.allocator, &a2, &b2, null);
    defer std.testing.allocator.free(runs2);
    try verifyPatch(&a2, &b2, runs2);
    try std.testing.expectEqual(7, runs2.len);
    try std.testing.expectEqual(Run{ .op = .equal, .a = 4, .b = 4, .len = 3 }, runs2[3]);
}

test "edit distance cap returns TooDifferent" {
    var a: [20]u64 = undefined;
    var b: [20]u64 = undefined;
    for (0..20) |i| {
        a[i] = i + 1;
        b[i] = i + 100;
    }
    try std.testing.expectError(error.TooDifferent, diffWithLimit(std.testing.allocator, &a, &b, 10, null));
}

test "unrelated input is rejected before diffing" {
    // Same length, no word in common: the length difference alone wouldn't tell
    var a: [20]u64 = undefined;
    var b: [20]u64 = undefined;
    for (&a, &b, 0..) |*x, *y, i| {
        x.* = i;
        y.* = i + 100;
    }
    try std.testing.expectEqual(0, try sharedWords(std.testing.allocator, &a, &b));
    try std.testing.expectError(error.TooDifferent, diffWithLimit(std.testing.allocator, &a, &b, 39, null));
    const runs = try diffWithLimit(std.testing.allocator, &a, &b, 40, null);
    defer std.testing.allocator.free(runs);
    try verifyPatch(&a, &b, runs);
}

test "cancellation returns Canceled" {
    const a = [_]u64{ 1, 2, 3 };
    const b = [_]u64{ 4, 5, 6 };
    const flag = std.atomic.Value(bool).init(true);
    try std.testing.expectError(error.Canceled, diff(std.testing.allocator, &a, &b, &flag));
}

test "pure large append or removal is not rejected by d_limit" {
    var a: [5]u64 = .{ 1, 2, 3, 4, 5 };
    var b: [30]u64 = undefined;
    for (0..5) |i| b[i] = a[i];
    for (5..30) |i| b[i] = 100 + i;

    const runs_add = try diffWithLimit(std.testing.allocator, &a, &b, 10, null);
    defer std.testing.allocator.free(runs_add);
    try verifyPatch(&a, &b, runs_add);
    try std.testing.expectEqual(2, runs_add.len);
    try std.testing.expectEqual(Run{ .op = .insert, .a = 5, .b = 5, .len = 25 }, runs_add[1]);

    const runs_del = try diffWithLimit(std.testing.allocator, &b, &a, 10, null);
    defer std.testing.allocator.free(runs_del);
    try verifyPatch(&b, &a, runs_del);
    try std.testing.expectEqual(2, runs_del.len);
    try std.testing.expectEqual(Run{ .op = .delete, .a = 5, .b = 5, .len = 25 }, runs_del[1]);
}

test "pairPages handles inserted cover page and ignores footer-only matches" {
    // A new cover page sharing only a 2-word footer with old page 1
    const old_pages = [_]u32{ 0, 0, 0, 0, 0, 1, 1, 1, 1, 1 };
    const new_pages = [_]u32{ 0, 0, 1, 1, 1, 1, 1, 2, 2, 2, 2, 2 };
    const runs = [_]Run{
        .{ .op = .equal, .a = 8, .b = 0, .len = 2 },
        .{ .op = .equal, .a = 0, .b = 2, .len = 5 },
        .{ .op = .equal, .a = 5, .b = 7, .len = 5 },
    };
    const sheets = try pairPages(std.testing.allocator, &runs, &old_pages, &new_pages, 2, 3);
    defer std.testing.allocator.free(sheets);

    try std.testing.expectEqualSlices(Sheet, &.{
        .{ .old = null, .new = 0 },
        .{ .old = 0, .new = 1 },
        .{ .old = 1, .new = 2 },
    }, sheets);
}

test "pairPages zips completely rewritten pages in a gap side by side" {
    // Page 1 rewritten
    const old_pages = [_]u32{ 0, 0, 0, 1, 1, 1, 2, 2, 2 };
    const new_pages = [_]u32{ 0, 0, 0, 1, 1, 1, 2, 2, 2 };
    const runs = [_]Run{
        .{ .op = .equal, .a = 0, .b = 0, .len = 3 },
        .{ .op = .delete, .a = 3, .b = 3, .len = 3 },
        .{ .op = .insert, .a = 6, .b = 3, .len = 3 },
        .{ .op = .equal, .a = 6, .b = 6, .len = 3 },
    };
    const sheets = try pairPages(std.testing.allocator, &runs, &old_pages, &new_pages, 3, 3);
    defer std.testing.allocator.free(sheets);

    try std.testing.expectEqualSlices(Sheet, &.{
        .{ .old = 0, .new = 0 },
        .{ .old = 1, .new = 1 },
        .{ .old = 2, .new = 2 },
    }, sheets);
}
