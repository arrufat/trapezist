//! Memory hygiene for passwords and PINs.

const std = @import("std");

/// Zeroes and frees `secret`, an optional byte slice with or without a sentinel.
pub fn free(allocator: std.mem.Allocator, secret: anytype) void {
    const bytes = secret orelse return;
    std.crypto.secureZero(u8, bytes);
    allocator.free(bytes);
}
