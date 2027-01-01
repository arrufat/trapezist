//! Platform-independent document core shared by the desktop UI and `libtrapezist`.

pub const Document = @import("Document.zig");
pub const mupdf = @import("mupdf.zig");
pub const geometry = @import("geometry.zig");
pub const dark = @import("dark.zig");
pub const diff = @import("diff.zig");
pub const bookmarks = @import("bookmarks.zig");
pub const Search = @import("Search.zig");
pub const redact_patterns = @import("redact_patterns.zig");
pub const Layout = @import("Layout.zig");
pub const cache = @import("cache.zig");
pub const page_ranges = @import("page_ranges.zig");
pub const ocr = @import("ocr.zig");
pub const signing = @import("signing.zig");
pub const secret = @import("secret.zig");
pub const library = @import("library.zig");
pub const http = @import("http.zig");
pub const installed_fonts = @import("installed_fonts.zig");

/// Small PDFs written for tests, for the C API's too
pub const testing = @import("Document/tests.zig");

test {
    _ = testing;
    _ = bookmarks;
    _ = Search;
    _ = redact_patterns;
    _ = ocr;
    _ = signing;
    _ = library;
    _ = installed_fonts;
}
