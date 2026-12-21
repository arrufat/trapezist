//! Undo/redo history stack and typing coalescer for `InlineText` (character offsets).

const std = @import("std");
const Allocator = std.mem.Allocator;

/// Bounded undo/redo stack taking and returning owned `State` values (must define `deinit(Allocator)`).
pub fn Stack(comptime State: type) type {
    return struct {
        undos: std.ArrayList(State) = .empty,
        redos: std.ArrayList(State) = .empty,

        const Self = @This();

        pub const limit = 200;

        pub fn deinit(self: *Self, gpa: Allocator) void {
            for (self.undos.items) |s| s.deinit(gpa);
            for (self.redos.items) |s| s.deinit(gpa);
            self.undos.deinit(gpa);
            self.redos.deinit(gpa);
            self.* = .{};
        }

        pub fn canUndo(self: *const Self) bool {
            return self.undos.items.len > 0;
        }

        pub fn canRedo(self: *const Self) bool {
            return self.redos.items.len > 0;
        }

        /// Record `before` as a new undo step and clear the redo stack. Takes ownership of `before`.
        pub fn push(self: *Self, gpa: Allocator, before: State) void {
            for (self.redos.items) |s| s.deinit(gpa);
            self.redos.clearRetainingCapacity();
            if (self.undos.items.len >= limit) self.undos.orderedRemove(0).deinit(gpa);
            self.undos.append(gpa, before) catch before.deinit(gpa);
        }

        /// Pop the previous state and push `now` onto the redo stack. Caller owns the returned state.
        pub fn undo(self: *Self, gpa: Allocator, now: State) ?State {
            return move(gpa, &self.undos, &self.redos, now);
        }

        /// Pop the next state and push `now` onto the undo stack. Caller owns the returned state.
        pub fn redo(self: *Self, gpa: Allocator, now: State) ?State {
            return move(gpa, &self.redos, &self.undos, now);
        }

        fn move(gpa: Allocator, from: *std.ArrayList(State), to: *std.ArrayList(State), now: State) ?State {
            const next = from.pop() orelse {
                now.deinit(gpa);
                return null;
            };
            to.append(gpa, now) catch now.deinit(gpa);
            return next;
        }
    };
}

/// Coalesces consecutive single-character inserts (up to word boundaries) and single-character deletes.
pub const Typing = struct {
    last: ?Last = null,

    const Last = struct {
        deleting: bool,
        at: usize,
        space: bool = false,
    };

    /// Returns true if inserting `text` at character offset `at` starts a new undo step.
    pub fn insert(self: *Typing, at: usize, text: []const u8) bool {
        const one = (std.unicode.utf8CountCodepoints(text) catch 0) == 1 and text[0] != '\n';
        if (!one) {
            self.last = null;
            return true;
        }
        const space = text[0] == ' ' or text[0] == '\t';
        const joins = if (self.last) |l| !l.deleting and l.at == at and !(l.space and !space) else false;
        self.last = .{ .deleting = false, .at = at + 1, .space = space };
        return !joins;
    }

    /// Returns true if deleting character range `from..to` starts a new undo step.
    pub fn delete(self: *Typing, from: usize, to: usize) bool {
        if (to != from + 1) {
            self.last = null;
            return true;
        }
        // Backspace ends at `l.at`; forward Delete starts at `l.at`.
        const joins = if (self.last) |l| l.deleting and (l.at == to or l.at == from) else false;
        self.last = .{ .deleting = true, .at = from };
        return !joins;
    }

    /// Break any active typing run so the next edit starts a new undo step.
    pub fn reset(self: *Typing) void {
        self.last = null;
    }
};

const testing = std.testing;

const Text = struct {
    s: []u8,

    fn of(s: []const u8) Text {
        return .{ .s = testing.allocator.dupe(u8, s) catch @panic("out of memory") };
    }

    pub fn deinit(self: Text, gpa: Allocator) void {
        gpa.free(self.s);
    }
};

fn typeAll(t: *Typing, at: usize, s: []const u8) usize {
    var steps: usize = 0;
    for (s, 0..) |_, i| {
        if (t.insert(at + i, s[i..][0..1])) steps += 1;
    }
    return steps;
}

test "history: typing joins within a word, and a new word starts a step" {
    var t: Typing = .{};
    try testing.expectEqual(1, typeAll(&t, 0, "hello"));
    var u: Typing = .{};
    try testing.expectEqual(3, typeAll(&u, 0, "hello world again"));
}

test "history: typing elsewhere, a line break or a paste starts a step" {
    var t: Typing = .{};
    try testing.expect(t.insert(0, "a"));
    try testing.expect(!t.insert(1, "b"));
    try testing.expect(t.insert(0, "c"));
    try testing.expect(t.insert(1, "\n"));
    try testing.expect(t.insert(2, "d"));
    try testing.expect(t.insert(3, "pasted"));
    try testing.expect(t.insert(9, "e"));
    try testing.expect(!t.insert(10, "é"));
}

test "history: deleting joins Backspace and Delete runs, not typing" {
    var t: Typing = .{};
    try testing.expect(t.insert(0, "a"));
    try testing.expect(t.delete(4, 5));
    try testing.expect(!t.delete(3, 4));
    try testing.expect(!t.delete(2, 3));
    try testing.expect(!t.delete(2, 3));
    try testing.expect(!t.delete(2, 3));
    try testing.expect(t.insert(2, "x"));
    try testing.expect(t.delete(2, 3));
    try testing.expect(t.delete(0, 2));
    try testing.expect(t.delete(0, 1));
}

test "history: a step that isn't typing ends the typing before" {
    var t: Typing = .{};
    try testing.expect(t.insert(0, "a"));
    t.reset();
    try testing.expect(t.insert(1, "b"));
}

test "history: undo and redo go back and forth, and a new step drops the redos" {
    const gpa = testing.allocator;
    var h: Stack(Text) = .{};
    defer h.deinit(gpa);
    try testing.expect(!h.canUndo());
    h.push(gpa, .of(""));
    h.push(gpa, .of("a"));
    const back = h.undo(gpa, .of("ab")).?;
    defer back.deinit(gpa);
    try testing.expectEqualStrings("a", back.s);
    const first = h.undo(gpa, .of("a")).?;
    defer first.deinit(gpa);
    try testing.expectEqualStrings("", first.s);
    try testing.expect(!h.canUndo());
    try testing.expect(h.undo(gpa, .of("")) == null);
    const again = h.redo(gpa, .of("")).?;
    defer again.deinit(gpa);
    try testing.expectEqualStrings("a", again.s);
    try testing.expect(h.canRedo());
    h.push(gpa, .of("a"));
    try testing.expect(!h.canRedo());
    try testing.expectEqual(2, h.undos.items.len);
}

test "history: the oldest steps go past the limit" {
    const gpa = testing.allocator;
    var h: Stack(Text) = .{};
    defer h.deinit(gpa);
    var buf: [8]u8 = undefined;
    for (0..Stack(Text).limit + 5) |i| h.push(gpa, .of(std.fmt.bufPrint(&buf, "{d}", .{i}) catch unreachable));
    try testing.expectEqual(Stack(Text).limit, h.undos.items.len);
    try testing.expectEqualStrings("5", h.undos.items[0].s);
}
