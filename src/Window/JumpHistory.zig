//! Browser-style back/forward navigation stack for PDF jumps
//! (TOC clicks, thumbnail clicks, internal links, page jumps, g/G).

const std = @import("std");
const Allocator = std.mem.Allocator;
/// A scroll position, as geometry.ScrollPos (not imported: this file is tested on its own)
pub const ScrollPos = struct { x: f64, y: f64 };
const JumpHistory = @This();

const MAX_HISTORY: usize = 64;

allocator: Allocator,
back_stack: std.ArrayList(ScrollPos) = .empty,
forward_stack: std.ArrayList(ScrollPos) = .empty,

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
}

pub fn canGoBack(self: *const JumpHistory) bool {
    return self.back_stack.items.len > 0;
}

pub fn canGoForward(self: *const JumpHistory) bool {
    return self.forward_stack.items.len > 0;
}

/// Record the current location before jumping to a new destination.
/// Avoids pushing near-duplicate consecutive positions.
pub fn push(self: *JumpHistory, current: ScrollPos) void {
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

/// Pop the most recent back destination and push `current` onto the forward stack.
pub fn goBack(self: *JumpHistory, current: ScrollPos) ?ScrollPos {
    return self.step(&self.back_stack, &self.forward_stack, current);
}

/// Pop the most recent forward destination and push `current` onto the back stack.
pub fn goForward(self: *JumpHistory, current: ScrollPos) ?ScrollPos {
    return self.step(&self.forward_stack, &self.back_stack, current);
}

// ---------------- Unit Tests ----------------

test "JumpHistory back and forward navigation" {
    var h = JumpHistory.init(std.testing.allocator);
    defer h.deinit();

    try std.testing.expect(!h.canGoBack());
    try std.testing.expect(!h.canGoForward());

    h.push(.{ .x = 0, .y = 0 });
    h.push(.{ .x = 0, .y = 500 });
    // Near-duplicate should be ignored
    h.push(.{ .x = 0, .y = 505 });
    try std.testing.expectEqual(@as(usize, 2), h.back_stack.items.len);

    // Go back from y=1200 -> should land at 500
    const b1 = h.goBack(.{ .x = 0, .y = 1200 }).?;
    try std.testing.expectApproxEqAbs(@as(f64, 500), b1.y, 1e-6);
    try std.testing.expect(h.canGoForward());

    // Go back again -> should land at 0
    const b2 = h.goBack(b1).?;
    try std.testing.expectApproxEqAbs(@as(f64, 0), b2.y, 1e-6);
    try std.testing.expect(!h.canGoBack());

    // Go forward -> should land at 500, then 1200
    const f1 = h.goForward(b2).?;
    try std.testing.expectApproxEqAbs(@as(f64, 500), f1.y, 1e-6);
    const f2 = h.goForward(f1).?;
    try std.testing.expectApproxEqAbs(@as(f64, 1200), f2.y, 1e-6);
    try std.testing.expect(!h.canGoForward());

    // New jump clears forward stack
    _ = h.goBack(f2);
    try std.testing.expect(h.canGoForward());
    h.push(.{ .x = 0, .y = 2000 });
    try std.testing.expect(!h.canGoForward());
}
