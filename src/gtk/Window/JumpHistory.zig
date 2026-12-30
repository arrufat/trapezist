//! Back/forward stack for viewport jumps, with the named marks (`a`..`z`) to jump to.

const std = @import("std");
const Allocator = std.mem.Allocator;
pub const ScrollPos = @import("core").geometry.ScrollPos;
const JumpHistory = @This();

const MAX_HISTORY: usize = 64;

allocator: Allocator,
back_stack: std.ArrayList(ScrollPos) = .empty,
forward_stack: std.ArrayList(ScrollPos) = .empty,
marks: [26]?ScrollPos = @splat(null),
/// Where the last jump left from (`''`)
last_jump: ?ScrollPos = null,

pub fn init(allocator: Allocator) JumpHistory {
    return .{ .allocator = allocator };
}

pub fn deinit(self: *JumpHistory) void {
    self.back_stack.deinit(self.allocator);
    self.forward_stack.deinit(self.allocator);
}

pub fn clear(self: *JumpHistory) void {
    self.back_stack.clearRetainingCapacity();
    self.forward_stack.clearRetainingCapacity();
    self.marks = @splat(null);
    self.last_jump = null;
}

/// Set the mark `ch`; false if it doesn't name one
pub fn setMark(self: *JumpHistory, ch: u8, pos: ScrollPos) bool {
    if (!std.ascii.isLower(ch)) return false;
    self.marks[ch - 'a'] = pos;
    return true;
}

pub fn getMark(self: *const JumpHistory, ch: u8) ?ScrollPos {
    if (!std.ascii.isLower(ch)) return null;
    return self.marks[ch - 'a'];
}

pub fn canGoBack(self: *const JumpHistory) bool {
    return self.back_stack.items.len > 0;
}

pub fn canGoForward(self: *const JumpHistory) bool {
    return self.forward_stack.items.len > 0;
}

/// Record `current` before a jump; the stack skips positions within 16 px of its top.
pub fn push(self: *JumpHistory, current: ScrollPos) void {
    self.last_jump = current;
    if (self.back_stack.getLastOrNull()) |top| {
        if (@abs(top.y - current.y) < 16.0 and @abs(top.x - current.x) < 16.0) {
            return;
        }
    }
    if (self.back_stack.items.len >= MAX_HISTORY) {
        _ = self.back_stack.orderedRemove(0);
    }
    self.back_stack.append(self.allocator, current) catch return;
    self.forward_stack.clearRetainingCapacity();
}

fn step(
    self: *JumpHistory,
    from: *std.ArrayList(ScrollPos),
    to: *std.ArrayList(ScrollPos),
    current: ScrollPos,
) ?ScrollPos {
    const target = from.pop() orelse return null;
    to.append(self.allocator, current) catch {};
    return target;
}

/// Pop the previous position, pushing `current` onto the forward stack.
pub fn goBack(self: *JumpHistory, current: ScrollPos) ?ScrollPos {
    return self.step(&self.back_stack, &self.forward_stack, current);
}

/// Pop the next forward position, pushing `current` onto the back stack.
pub fn goForward(self: *JumpHistory, current: ScrollPos) ?ScrollPos {
    return self.step(&self.forward_stack, &self.back_stack, current);
}

test "JumpHistory back and forward navigation" {
    var h = JumpHistory.init(std.testing.allocator);
    defer h.deinit();

    try std.testing.expect(!h.canGoBack());
    try std.testing.expect(!h.canGoForward());

    h.push(.{ .x = 0, .y = 0 });
    h.push(.{ .x = 0, .y = 500 });
    h.push(.{ .x = 0, .y = 505 });
    try std.testing.expectEqual(@as(usize, 2), h.back_stack.items.len);

    const b1 = h.goBack(.{ .x = 0, .y = 1200 }).?;
    try std.testing.expectApproxEqAbs(@as(f64, 500), b1.y, 1e-6);
    try std.testing.expect(h.canGoForward());

    const b2 = h.goBack(b1).?;
    try std.testing.expectApproxEqAbs(@as(f64, 0), b2.y, 1e-6);
    try std.testing.expect(!h.canGoBack());

    const f1 = h.goForward(b2).?;
    try std.testing.expectApproxEqAbs(@as(f64, 500), f1.y, 1e-6);
    const f2 = h.goForward(f1).?;
    try std.testing.expectApproxEqAbs(@as(f64, 1200), f2.y, 1e-6);
    try std.testing.expect(!h.canGoForward());

    _ = h.goBack(f2);
    try std.testing.expect(h.canGoForward());
    h.push(.{ .x = 0, .y = 2000 });
    try std.testing.expect(!h.canGoForward());
}

test "JumpHistory marks and last jump" {
    var h = JumpHistory.init(std.testing.allocator);
    defer h.deinit();

    try std.testing.expectEqual(null, h.getMark('a'));
    try std.testing.expect(!h.setMark('A', .{ .x = 1, .y = 2 }));
    try std.testing.expect(!h.setMark('0', .{ .x = 1, .y = 2 }));
    try std.testing.expect(h.setMark('a', .{ .x = 10, .y = 20 }));
    try std.testing.expect(h.setMark('z', .{ .x = 30, .y = 40 }));
    try std.testing.expectEqual(@as(f64, 20), h.getMark('a').?.y);
    try std.testing.expectEqual(@as(f64, 40), h.getMark('z').?.y);
    try std.testing.expectEqual(null, h.getMark('m'));

    try std.testing.expectEqual(null, h.last_jump);
    h.push(.{ .x = 5, .y = 100 });
    try std.testing.expectEqual(@as(f64, 100), h.last_jump.?.y);
    // Too near the top of the stack for it, but still the last jump
    h.push(.{ .x = 5, .y = 105 });
    try std.testing.expectEqual(@as(usize, 1), h.back_stack.items.len);
    try std.testing.expectEqual(@as(f64, 105), h.last_jump.?.y);

    h.clear();
    try std.testing.expectEqual(null, h.getMark('a'));
    try std.testing.expectEqual(null, h.last_jump);
}
