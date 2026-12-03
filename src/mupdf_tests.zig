//! Root of the headless MuPDF test binary (links libmupdf, no GTK).
test {
    _ = @import("document.zig");
    _ = @import("search.zig");
}
