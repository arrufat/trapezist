//! The text editor's undo history: the state before each step, to go back to, and the
//! states undone, to go forth to again. Typing joins the step it continues, as text
//! buffers group it: characters typed one after another, up to the start of a new word,
//! and characters deleted one after another. Offsets count in characters.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// States of the editor, each with `deinit(Allocator)`, taken and given back whole
pub fn Stack(comptime State: type) type {
    return struct {
        undos: std.ArrayList(State) = .empty,
        redos: std.ArrayList(State) = .empty,

        const Self = @This();

        /// Steps kept; the oldest go first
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

        /// Start a step from `before`, which the stack takes; the steps undone are dropped
        pub fn push(self: *Self, gpa: Allocator, before: State) void {
            for (self.redos.items) |s| s.deinit(gpa);
            self.redos.clearRetainingCapacity();
            if (self.undos.items.len >= limit) self.undos.orderedRemove(0).deinit(gpa);
            self.undos.append(gpa, before) catch before.deinit(gpa);
        }

        /// The state to go back to, if any, keeping `now` to redo; the caller owns it
        pub fn undo(self: *Self, gpa: Allocator, now: State) ?State {
            return move(gpa, &self.undos, &self.redos, now);
        }

        /// The state to go forth to, if any, keeping `now` to undo; the caller owns it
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

/// Which typing starts a new step, and which joins the one before
pub const Typing = struct {
    last: ?Last = null,

    const Last = struct {
        deleting: bool,
        /// Where the next character typed or deleted joins
        at: usize,
        /// The last character typed is a space
        space: bool = false,
    };

    /// Whether inserting `text` at `at` starts a new step
    pub fn insert(self: *Typing, at: usize, text: []const u8) bool {
        const one = (std.unicode.utf8CountCodepoints(text) catch 0) == 1 and text[0] != '\n';
        if (!one) {
            // Pasted or a line break: a step of its own
            self.last = null;
            return true;
        }
        const space = text[0] == ' ' or text[0] == '\t';
        const joins = if (self.last) |l| !l.deleting and l.at == at and !(l.space and !space) else false;
        self.last = .{ .deleting = false, .at = at + 1, .space = space };
        return !joins;
    }

    /// Whether deleting characters `from`..`to` starts a new step
    pub fn delete(self: *Typing, from: usize, to: usize) bool {
        if (to != from + 1) {
            self.last = null;
            return true;
        }
        // Backspace ends where the last one started; Delete starts where it did
        const joins = if (self.last) |l| l.deleting and (l.at == to or l.at == from) else false;
        self.last = .{ .deleting = true, .at = from };
        return !joins;
    }

    /// After a step that isn't typing, the next typing starts one
    pub fn reset(self: *Typing) void {
        self.last = null;
    }
};

const testing = std.testing;

/// A state for the tests: some text
const Text = struct {
    s: []u8,

    fn of(s: []const u8) Text {
        return .{ .s = testing.allocator.dupe(u8, s) catch @panic("out of memory") };
    }

    pub fn deinit(self: Text, gpa: Allocator) void {
        gpa.free(self.s);
    }
};

/// Type `s` at `at` character by character, as one step per new word, and return the steps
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
    // "hello ", "world ", "again"
    try testing.expectEqual(3, typeAll(&u, 0, "hello world again"));
}

test "history: typing elsewhere, a line break or a paste starts a step" {
    var t: Typing = .{};
    try testing.expect(t.insert(0, "a"));
    try testing.expect(!t.insert(1, "b"));
    // The cursor moved
    try testing.expect(t.insert(0, "c"));
    try testing.expect(t.insert(1, "\n"));
    try testing.expect(t.insert(2, "d"));
    try testing.expect(t.insert(3, "pasted"));
    try testing.expect(t.insert(9, "e"));
    // A character of several bytes is still one
    try testing.expect(!t.insert(10, "é"));
}

test "history: deleting joins Backspace and Delete runs, not typing" {
    var t: Typing = .{};
    try testing.expect(t.insert(0, "a"));
    // Backspace three times from 5
    try testing.expect(t.delete(4, 5));
    try testing.expect(!t.delete(3, 4));
    try testing.expect(!t.delete(2, 3));
    // Delete twice at 2
    try testing.expect(!t.delete(2, 3));
    try testing.expect(!t.delete(2, 3));
    // Typing after deleting starts a step, as does deleting after typing
    try testing.expect(t.insert(2, "x"));
    try testing.expect(t.delete(2, 3));
    // A selection deleted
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
    // "" -> "a" -> "ab"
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
    // A change now drops "ab"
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
