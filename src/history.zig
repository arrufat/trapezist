const std = @import("std");
const Allocator = std.mem.Allocator;

pub const JumpEntry = struct {
    scroll_x: f64,
    scroll_y: f64,
};

pub const MAX_HISTORY: usize = 64;

/// Browser-style back/forward navigation stack for PDF jumps
/// (TOC clicks, thumbnail clicks, internal links, page jumps, g/G).
pub const JumpHistory = struct {
    allocator: Allocator,
    back_stack: std.ArrayList(JumpEntry) = .empty,
    forward_stack: std.ArrayList(JumpEntry) = .empty,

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
    pub fn push(self: *JumpHistory, current: JumpEntry) void {
        if (self.back_stack.items.len > 0) {
            const top = self.back_stack.items[self.back_stack.items.len - 1];
            if (@abs(top.scroll_y - current.scroll_y) < 16.0 and @abs(top.scroll_x - current.scroll_x) < 16.0) {
                return;
            }
        }
        if (self.back_stack.items.len >= MAX_HISTORY) {
            _ = self.back_stack.orderedRemove(0);
        }
        self.back_stack.append(self.allocator, current) catch return;
        self.forward_stack.clearRetainingCapacity();
    }

    /// Pop the most recent back destination and push `current` onto the forward stack.
    pub fn goBack(self: *JumpHistory, current: JumpEntry) ?JumpEntry {
        if (self.back_stack.items.len == 0) return null;
        const target = self.back_stack.pop().?;
        self.forward_stack.append(self.allocator, current) catch {};
        return target;
    }

    /// Pop the most recent forward destination and push `current` onto the back stack.
    pub fn goForward(self: *JumpHistory, current: JumpEntry) ?JumpEntry {
        if (self.forward_stack.items.len == 0) return null;
        const target = self.forward_stack.pop().?;
        self.back_stack.append(self.allocator, current) catch {};
        return target;
    }
};

// ---------------- Unit Tests ----------------

test "JumpHistory back and forward navigation" {
    var h = JumpHistory.init(std.testing.allocator);
    defer h.deinit();

    try std.testing.expect(!h.canGoBack());
    try std.testing.expect(!h.canGoForward());

    h.push(.{ .scroll_x = 0, .scroll_y = 0 });
    h.push(.{ .scroll_x = 0, .scroll_y = 500 });
    // Near-duplicate should be ignored
    h.push(.{ .scroll_x = 0, .scroll_y = 505 });
    try std.testing.expectEqual(@as(usize, 2), h.back_stack.items.len);

    // Go back from y=1200 -> should land at 500
    const b1 = h.goBack(.{ .scroll_x = 0, .scroll_y = 1200 }).?;
    try std.testing.expectApproxEqAbs(@as(f64, 500), b1.scroll_y, 1e-6);
    try std.testing.expect(h.canGoForward());

    // Go back again -> should land at 0
    const b2 = h.goBack(b1).?;
    try std.testing.expectApproxEqAbs(@as(f64, 0), b2.scroll_y, 1e-6);
    try std.testing.expect(!h.canGoBack());

    // Go forward -> should land at 500, then 1200
    const f1 = h.goForward(b2).?;
    try std.testing.expectApproxEqAbs(@as(f64, 500), f1.scroll_y, 1e-6);
    const f2 = h.goForward(f1).?;
    try std.testing.expectApproxEqAbs(@as(f64, 1200), f2.scroll_y, 1e-6);
    try std.testing.expect(!h.canGoForward());

    // New jump clears forward stack
    _ = h.goBack(f2);
    try std.testing.expect(h.canGoForward());
    h.push(.{ .scroll_x = 0, .scroll_y = 2000 });
    try std.testing.expect(!h.canGoForward());
}
