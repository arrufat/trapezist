//! Root of the headless MuPDF test binary (links libmupdf, no GTK).
test {
    _ = @import("Document/tests.zig");
    _ = @import("Search.zig");
    _ = @import("bookmarks.zig");
    _ = @import("capi.zig");
}
