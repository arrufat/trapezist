const std = @import("std");
const App = @import("app.zig").App;

pub fn main(init: std.process.Init) !u8 {
    // Collect process argv into a C-compatible [][*:0]u8 slice for g_application_run
    var args_iter = try init.minimal.args.iterateAllocator(init.gpa);
    defer args_iter.deinit();

    var argv: std.ArrayList([*:0]u8) = .empty;
    defer {
        for (argv.items) |arg| init.gpa.free(std.mem.span(arg));
        argv.deinit(init.gpa);
    }

    while (args_iter.next()) |arg| {
        const dup = try init.gpa.allocSentinel(u8, arg.len, 0);
        @memcpy(dup, arg);
        try argv.append(init.gpa, dup.ptr);
    }

    return App.run(init.gpa, init.io, argv.items);
}
