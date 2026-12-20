//! Document's tests, against MuPDF itself

const std = @import("std");
const mupdf = @import("../mupdf.zig");
const mc = @import("mupdf_c");
const Document = @import("../Document.zig");
const geometry = @import("../geometry.zig");
const dark = @import("../dark.zig");
const xmp = @import("xmp.zig");
const signing = @import("../signing.zig");
const AnnotType = Document.AnnotType;
const Change = Document.Change;
const Changed = Document.Changed;
const OpenError = Document.OpenError;
const PageAnnot = Document.PageAnnot;
const SearchMatch = Document.SearchMatch;
const SelectionRect = Document.SelectionRect;

/// `name` in $TMPDIR, %TEMP% on Windows, else /tmp. Never freed, so kept off the
/// testing allocator
pub fn tmpPath(comptime name: []const u8) [:0]const u8 {
    const dir = if (std.c.getenv("TMPDIR") orelse std.c.getenv("TEMP")) |d| std.mem.span(d) else "/tmp";
    return std.Io.Dir.path.joinZ(std.heap.page_allocator, &.{ dir, name }) catch @panic("OOM");
}

/// The file at `path` to read, opened with `password`
fn onDisk(path: [:0]const u8, password: ?[:0]const u8) Document.Files.Source {
    return .{ .from = .{ .path = path }, .password = password };
}

test "Matrix rotates and scales about a point" {
    const r = mupdf.transformPoint(.{ .x = 20.0, .y = 10.0 }, mupdf.rotateAbout(90.0, 10.0, 10.0));
    try std.testing.expectApproxEqAbs(@as(f32, 10.0), r.x, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 20.0), r.y, 1e-4);
    const s = mupdf.transformPoint(.{ .x = 20.0, .y = 20.0 }, mupdf.scaleAbout(2.0, 3.0, 10.0, 10.0));
    try std.testing.expectApproxEqAbs(@as(f32, 30.0), s.x, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 40.0), s.y, 1e-4);
}

/// That opening failed with `want`: as `std.testing.expectError`, which can't print a
/// Document, as MuPDF's fonts it keeps can't be
fn expectOpenError(want: anyerror, got: anyerror!*Document) !void {
    const doc = got catch |e| return std.testing.expectEqual(want, e);
    doc.deinit();
    return error.TestUnexpectedResult;
}

test "mupdf_shim safely handles missing file without aborting" {
    var err_buf: [256]u8 = @splat(0);
    const io = std.testing.io;
    try expectOpenError(Document.OpenError.OpenFailed, Document.open(std.testing.allocator, io, "/nonexistent/tpz_test_missing.pdf", null, &err_buf));
    // MuPDF's message is passed on
    const err_msg = std.mem.sliceTo(&err_buf, 0);
    try std.testing.expect(err_msg.len > 0);
}

test "mupdf annotations create, update, move, delete, save and reload" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);

    const src_path = tmpPath("trapezist_annot_test_src.pdf");
    const dst_path = tmpPath("trapezist_annot_test_dst.pdf");

    try writeBlankPdf(io, src_path, 1);
    defer std.Io.Dir.deleteFileAbsolute(io, src_path) catch {};
    defer std.Io.Dir.deleteFileAbsolute(io, dst_path) catch {};

    {
        const doc = try Document.open(alloc, io, src_path, null, &err_buf);
        defer doc.deinit();

        try std.testing.expect(doc.isPdf());
        try std.testing.expect(!doc.hasUnsavedChanges());

        const ft_id = try doc.addFreeText(
            0,
            .{ .x0 = 72.0, .y0 = 100.0, .x1 = 260.0, .y1 = 130.0 },
            "Hello Trapezist",
            .serif,
            14.0,
            .{ 0.1, 0.1, 0.1 },
        );
        try std.testing.expect(ft_id > 0);

        const hl_rects = [_]SelectionRect{.{ .x0 = 72.0, .y0 = 200.0, .x1 = 220.0, .y1 = 216.0 }};
        const hl_id = try doc.addTextMarkup(0, .highlight, &hl_rects, .{ 1.0, 0.92, 0.25 });
        try std.testing.expect(hl_id > 0);

        const counts = [_]c_int{ 3, 2 };
        const pts = [_]geometry.PointPt{
            .{ .x = 100.0, .y = 300.0 },
            .{ .x = 140.0, .y = 320.0 },
            .{ .x = 180.0, .y = 305.0 },
            .{ .x = 120.0, .y = 330.0 },
            .{ .x = 160.0, .y = 330.0 },
        };
        const ink_id = try doc.addInk(0, &counts, &pts, 2.0, .{ 0.1, 0.17, 0.36 }, 1.0);
        try std.testing.expect(ink_id > 0);
        try std.testing.expect(doc.hasUnsavedChanges());

        const annots = try doc.listPageAnnots(alloc, 0);
        defer Document.freePageAnnots(alloc, annots);
        try std.testing.expectEqual(@as(usize, 3), annots.len);
        // The cache matches and is refreshed by edits and undo/redo
        try std.testing.expectEqual(@as(usize, 3), doc.getPageAnnots(0).len);

        // Update FreeText, move Ink, delete Highlight
        try doc.updateFreeText(
            0,
            ft_id,
            .{ .x0 = 72.0, .y0 = 100.0, .x1 = 280.0, .y1 = 130.0 },
            "Updated Text",
            .mono,
            14.0,
            .{ 0.0, 0.0, 0.8 },
            false,
        );
        // A merged edit joins the previous undo step
        const before_move = doc.undoState();
        try doc.transformAnnot(0, ink_id, mupdf.translate(10.0, 5.0), 1.0, false);
        try doc.transformAnnot(0, ink_id, mupdf.translate(10.0, 10.0), 1.0, true);
        try doc.setAnnotStyle(0, ink_id, .{ 0.8, 0.1, 0.1 }, 3.0, true);
        try std.testing.expectEqual(before_move.steps + 1, doc.undoState().steps);
        // Scaling about a corner keeps that corner and scales the stroke width
        const before_scale = for (doc.getPageAnnots(0)) |a| {
            if (a.obj_num == ink_id) break a;
        } else unreachable;
        try doc.transformAnnot(0, ink_id, mupdf.scaleAbout(2.0, 2.0, before_scale.rect.x0, before_scale.rect.y0), 2.0, false);
        // It renders alone, over transparency
        const annot_pix = doc.renderAnnot(0, ink_id, 1.0, 0, false) orelse return error.TestUnexpectedResult;
        defer annot_pix.deinit();
        try std.testing.expect(annot_pix.width > 0 and annot_pix.height > 0);
        try std.testing.expectEqual(@as(u8, 0), annot_pix.samples[3]);
        for (doc.getPageAnnots(0)) |a| if (a.obj_num == ink_id) {
            try std.testing.expectApproxEqAbs(@as(f32, 6.0), a.border_width, 0.01);
            try std.testing.expect(a.rect.x1 - a.rect.x0 > 1.8 * (before_scale.rect.x1 - before_scale.rect.x0));
        };
        _ = try doc.undo();
        for (doc.getPageAnnots(0)) |a| if (a.obj_num == ink_id) {
            try std.testing.expectApproxEqAbs(@as(f32, 3.0), a.border_width, 0.01);
        };
        try doc.deleteAnnot(0, hl_id, false);
        try std.testing.expectEqual(@as(usize, 2), doc.getPageAnnots(0).len);

        // Undo restores the deleted Highlight; redo deletes it again
        try std.testing.expect(doc.canUndo());
        try std.testing.expect(!doc.canRedo());
        _ = try doc.undo();
        {
            const after_undo = try doc.listPageAnnots(alloc, 0);
            defer Document.freePageAnnots(alloc, after_undo);
            try std.testing.expectEqual(@as(usize, 3), after_undo.len);
        }
        try std.testing.expectEqual(@as(usize, 3), doc.getPageAnnots(0).len);
        try std.testing.expect(doc.canRedo());
        _ = try doc.redo();
        {
            const after_redo = try doc.listPageAnnots(alloc, 0);
            defer Document.freePageAnnots(alloc, after_redo);
            try std.testing.expectEqual(@as(usize, 2), after_redo.len);
        }
        try std.testing.expectEqual(@as(usize, 2), doc.getPageAnnots(0).len);

        // Appearance streams rasterize
        const pix = doc.renderPage(doc.root_ctx, 0, 1.0, 0, false, null, true).?;
        defer pix.deinit();
        try std.testing.expect(pix.width > 0 and pix.height > 0);

        // At 1200% a tile is only 512x512 and has content (FreeText at x=72..280,
        // y=100..130 -> 864..3360, 1200..1560)
        const tile = doc.renderPage(doc.root_ctx, 0, 12.0, 0, false, .{ .x = 1024, .y = 1024, .w = 512, .h = 512 }, true).?;
        defer tile.deinit();
        try std.testing.expectEqual(@as(i32, 512), tile.width);
        try std.testing.expectEqual(@as(i32, 512), tile.height);
        var non_white_pixels: usize = 0;
        var idx: usize = 0;
        while (idx + 3 < tile.len) : (idx += 4) {
            if (tile.samples[idx] < 250 or tile.samples[idx + 1] < 250 or tile.samples[idx + 2] < 250) {
                non_white_pixels += 1;
            }
        }
        try std.testing.expect(non_white_pixels > 100);

        // Print rendering is BGRA: the blue FreeText (rgb 0,0,0.8) has blue in byte 0
        const print_pix = doc.renderPageForPrint(0, 2.0, 0).?;
        defer print_pix.deinit();
        try std.testing.expectEqual(print_pix.width * 4, print_pix.stride);
        var blue_pixels: usize = 0;
        idx = 0;
        while (idx + 3 < print_pix.len) : (idx += 4) {
            if (print_pix.samples[idx] > 150 and print_pix.samples[idx + 2] < 80) blue_pixels += 1;
        }
        try std.testing.expect(blue_pixels > 20);

        try doc.save(dst_path, false);
    }

    // The edits survive saving
    {
        const reloaded = try Document.open(alloc, io, dst_path, null, &err_buf);
        defer reloaded.deinit();

        const annots = try reloaded.listPageAnnots(alloc, 0);
        defer Document.freePageAnnots(alloc, annots);
        try std.testing.expectEqual(@as(usize, 2), annots.len);

        var found_ft = false;
        var found_ink = false;
        for (annots) |a| {
            if (a.annot_type == .free_text) {
                found_ft = true;
                try std.testing.expect(a.contents != null);
                try std.testing.expectEqualStrings("Updated Text", a.contents.?);
            } else if (a.annot_type == .ink) {
                found_ink = true;
                // Ink vertices moved from x=100..180 by +20 -> 120..200, plus MuPDF's ~8pt stroke margin
                try std.testing.expect(a.rect.x0 >= 110.0 and a.rect.x1 >= 200.0);
            }
        }
        try std.testing.expect(found_ft);
        try std.testing.expect(found_ink);
    }
}

test "title and page labels come from the PDF, or are absent" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);

    // Three pages labelled i, ii, 1, and a title padded with spaces
    const path = tmpPath("trapezist_labels_test.pdf");
    try writePdfWithTrailer(io, path, &.{
        "<< /Type /Catalog /Pages 2 0 R /PageLabels << /Nums [0 << /S /r >> 2 << /S /D >>] >> >>",
        "<< /Type /Pages /Kids [4 0 R 5 0 R 6 0 R] /Count 3 >>",
        "<< /Title ( Labelled Pages ) >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] >>",
    }, "/Info 3 0 R");
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};

    {
        const doc = try Document.open(alloc, io, path, null, &err_buf);
        defer doc.deinit();
        var buf: [64]u8 = undefined;
        try std.testing.expectEqualStrings("Labelled Pages", doc.title(&buf).?);
        try std.testing.expect(doc.hasPageLabels());
        try std.testing.expectEqualStrings("i", doc.pageLabel(0).?);
        try std.testing.expectEqualStrings("ii", doc.pageLabel(1).?);
        try std.testing.expectEqualStrings("1", doc.pageLabel(2).?);
        try std.testing.expectEqual(@as(?usize, 2), doc.findPageLabel("1"));
        try std.testing.expectEqual(@as(?usize, 1), doc.findPageLabel("ii"));
        try std.testing.expectEqual(@as(?usize, null), doc.findPageLabel("iii"));
    }

    // A PDF without either
    const blank_path = tmpPath("trapezist_labels_test_blank.pdf");
    try writeBlankPdf(io, blank_path, 2);
    defer std.Io.Dir.deleteFileAbsolute(io, blank_path) catch {};
    {
        const doc = try Document.open(alloc, io, blank_path, null, &err_buf);
        defer doc.deinit();
        var buf: [64]u8 = undefined;
        try std.testing.expectEqual(@as(?[]const u8, null), doc.title(&buf));
        try std.testing.expect(!doc.hasPageLabels());
        try std.testing.expectEqual(@as(?[:0]const u8, null), doc.pageLabel(0));
        try std.testing.expectEqual(@as(?usize, null), doc.findPageLabel("1"));
    }
}

test "pages are numbered from a page on, undoably, and the range read back" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);

    const path = tmpPath("trapezist_numbering_test.pdf");
    try writeBlankPdf(io, path, 5);
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};
    const doc = try Document.open(alloc, io, path, null, &err_buf);
    defer doc.deinit();
    try std.testing.expectEqual(@as(?Document.PageNumbering, null), doc.pageNumbering(alloc, 2));

    // Front matter i, ii, then the body from 1, then an appendix A-1, A-2
    try doc.setPageNumbering(0, .roman_lower, "", 1);
    try doc.setPageNumbering(2, .decimal, "", 1);
    try doc.setPageNumbering(3, .decimal, "A-", 1);
    const expected = [_][]const u8{ "i", "ii", "1", "A-1", "A-2" };
    for (expected, 0..) |label, i| try std.testing.expectEqualStrings(label, doc.pageLabel(i) orelse "");
    try std.testing.expectEqual(@as(?usize, 3), doc.findPageLabel("A-1"));

    const appendix = doc.pageNumbering(alloc, 4).?;
    defer appendix.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 3), appendix.first_page);
    try std.testing.expectEqual(Document.NumberStyle.decimal, appendix.style);
    try std.testing.expectEqualStrings("A-", appendix.prefix);
    try std.testing.expectEqual(@as(u32, 1), appendix.start);

    // The appendix's range ends: its pages go on from the body
    try doc.removePageNumbering(3);
    try std.testing.expectEqualStrings("3", doc.pageLabel(4) orelse "5");
    _ = try doc.undo();
    try std.testing.expectEqualStrings("A-2", doc.pageLabel(4).?);
    _ = try doc.undo();
    try std.testing.expectEqualStrings("3", doc.pageLabel(4) orelse "5");
}

test "links are added over text, to a page or a web address, undoably" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);

    const path = tmpPath("trapezist_add_link_test.pdf");
    try writeBlankPdf(io, path, 3);
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};
    const doc = try Document.open(alloc, io, path, null, &err_buf);
    defer doc.deinit();
    try std.testing.expectEqual(@as(usize, 0), doc.getPageLinks(0).len);

    const lines = [_]SelectionRect{
        .{ .x0 = 72, .y0 = 100, .x1 = 300, .y1 = 114 },
        .{ .x0 = 72, .y0 = 116, .x1 = 200, .y1 = 130 },
    };
    try doc.addLinks(0, &lines, .{ .internal = .{ .page = 2, .y_pt = 0 } });
    var url = "https://example.org/".*;
    try doc.addLinks(0, lines[0..1], .{ .external = url[0.. :0] });

    const links = doc.getPageLinks(0);
    try std.testing.expectEqual(@as(usize, 3), links.len);
    var to_page: usize = 0;
    for (links) |l| switch (l.target) {
        .internal => |t| {
            try std.testing.expectEqual(@as(usize, 2), t.page);
            to_page += 1;
        },
        .external => |u| try std.testing.expectEqualStrings("https://example.org/", u),
    };
    try std.testing.expectEqual(@as(usize, 2), to_page);
    try std.testing.expectApproxEqAbs(@as(f32, 116), links[1].rect.y0, 0.01);
    // Links aren't annotations to edit
    try std.testing.expectEqual(@as(usize, 0), doc.getPageAnnots(0).len);

    _ = try doc.undo();
    try std.testing.expectEqual(@as(usize, 2), doc.getPageLinks(0).len);
    _ = try doc.undo();
    try std.testing.expectEqual(@as(usize, 0), doc.getPageLinks(0).len);
}

test "paperName knows A4 and Letter either way round" {
    try std.testing.expectEqualStrings("A4", Document.paperName(595.28, 841.89).?);
    try std.testing.expectEqualStrings("Letter", Document.paperName(792, 612).?);
    try std.testing.expect(Document.paperName(500, 500) == null);
}

/// One-page PDF drawing an image XObject 200pt square, 100pt from the top-left
fn writeImagePdf(io: std.Io, path: []const u8, dict: []const u8, data: []const u8) !void {
    const content = "q 200 0 0 200 100 492 cm /Im1 Do Q";
    var obj_bufs: [2][1024]u8 = undefined;
    try writePdf(io, path, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Resources << /XObject << /Im1 5 0 R >> >> /Contents 4 0 R >>",
        try std.fmt.bufPrint(&obj_bufs[0], "<< /Length {d} >> stream\n{s}\nendstream", .{ content.len, content }),
        try std.fmt.bufPrint(&obj_bufs[1], "<< /Type /XObject /Subtype /Image {s} /Length {d} >> stream\n{s}\nendstream", .{ dict, data.len, data }),
    });
}

/// A PDF of `objs`, numbered from 1; the first is the catalog
pub fn writePdf(io: std.Io, path: []const u8, objs: []const []const u8) !void {
    try writePdfWithTrailer(io, path, objs, "");
}

/// A PDF of blank Letter pages
pub fn writeBlankPdf(io: std.Io, path: []const u8, comptime pages: usize) !void {
    comptime var kids: []const u8 = "";
    inline for (0..pages) |i| kids = kids ++ std.fmt.comptimePrint(" {d} 0 R", .{i + 3});
    var objs: [pages + 2][]const u8 = undefined;
    objs[0] = "<< /Type /Catalog /Pages 2 0 R >>";
    objs[1] = std.fmt.comptimePrint("<< /Type /Pages /Kids [{s} ] /Count {d} >>", .{ kids, pages });
    for (objs[2..]) |*o| o.* = "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] >>";
    try writePdf(io, path, &objs);
}

/// As `writePdf`, with `extra` entries in the trailer
fn writePdfWithTrailer(io: std.Io, path: []const u8, objs: []const []const u8, extra: []const u8) !void {
    var out: std.Io.Writer.Allocating = .init(std.heap.page_allocator);
    defer out.deinit();
    const w = &out.writer;
    var offsets: [32]usize = undefined;
    try w.writeAll("%PDF-1.4\n");
    for (objs, 1..) |o, i| {
        offsets[i] = w.end;
        try w.print("{d} 0 obj {s} endobj\n", .{ i, o });
    }
    const xref_at = w.end;
    try w.print("xref\n0 {d}\n0000000000 65535 f \n", .{objs.len + 1});
    for (1..objs.len + 1) |i| try w.print("{d:0>10} 00000 n \n", .{offsets[i]});
    try w.print("trailer << /Size {d} /Root 1 0 R {s} >>\nstartxref\n{d}\n%%EOF\n", .{ objs.len + 1, extra, xref_at });

    const file = try std.Io.Dir.createFileAbsolute(io, path, .{});
    defer file.close(io);
    try file.writeStreamingAll(io, out.written());
}

/// Uncompressed EPUB with `meta` in the package file and one chapter of `body`
pub fn writeEpub(io: std.Io, path: []const u8, meta: []const u8, body: []const u8) !void {
    var bufs: [2][4096]u8 = undefined;
    const entries = [_]ZipEntry{
        .{ "mimetype", "application/epub+zip" },
        .{
            "META-INF/container.xml",
            \\<?xml version="1.0"?><container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
            \\<rootfiles><rootfile media-type="application/oebps-package+xml" full-path="OEBPS/content.opf"/></rootfiles></container>
        },
        .{
            "OEBPS/content.opf",
            try std.fmt.bufPrint(&bufs[0],
                \\<?xml version="1.0" encoding="UTF-8"?><package xmlns="http://www.idpf.org/2007/opf" version="2.0">
                \\<metadata xmlns:dc="http://purl.org/dc/elements/1.1/">{s}</metadata>
                \\<manifest><item id="c" href="c.xhtml" media-type="application/xhtml+xml"/></manifest><spine><itemref idref="c"/></spine></package>
            , .{meta}),
        },
        .{ "OEBPS/c.xhtml", try std.fmt.bufPrint(&bufs[1], "<html xmlns=\"http://www.w3.org/1999/xhtml\"><body>{s}</body></html>", .{body}) },
    };
    try writeZip(io, path, &entries);
}

/// Name and bytes
pub const ZipEntry = struct { []const u8, []const u8 };

/// The entries of the zip at `path` as MuPDF reads them, in order; free with `freeZip`
pub fn readZip(allocator: std.mem.Allocator, path: [:0]const u8) ![]ZipEntry {
    const ctx = Document.Files.newContext(std.testing.io) orelse return error.NoContext;
    defer ctx.deinit();
    const fz = mupdf.context(ctx);
    const zip = try mupdf.call(fz, .fz_open_archive, .{path.ptr});
    defer mc.fz_drop_archive(fz, zip);
    const n: usize = @intCast(try mupdf.call(fz, .fz_count_archive_entries, .{zip}));
    var entries: std.ArrayList(ZipEntry) = .empty;
    defer entries.deinit(allocator);
    errdefer for (entries.items) |e| {
        allocator.free(e[0]);
        allocator.free(e[1]);
    };
    for (0..n) |i| {
        const name = try mupdf.call(fz, .fz_list_archive_entry, .{ zip, @as(c_int, @intCast(i)) });
        const owned = try allocator.dupe(u8, std.mem.span(name));
        errdefer allocator.free(owned);
        const data = try @import("archive.zig").read(allocator, fz, zip, name) orelse return error.NoEntry;
        errdefer allocator.free(data);
        try entries.append(allocator, .{ owned, data });
    }
    return entries.toOwnedSlice(allocator);
}

pub fn freeZip(allocator: std.mem.Allocator, entries: []const ZipEntry) void {
    for (entries) |e| {
        allocator.free(e[0]);
        allocator.free(e[1]);
    }
    allocator.free(entries);
}

/// A zip of `entries`, stored uncompressed
pub fn writeZip(io: std.Io, path: []const u8, entries: []const ZipEntry) !void {
    var out: [16384]u8 = undefined;
    var w: std.Io.Writer = .fixed(&out);
    var offsets_buf: [16]u32 = undefined;
    const offsets = offsets_buf[0..entries.len];
    for (entries, offsets) |e, *offset| {
        offset.* = @intCast(w.end);
        try w.writeStruct(std.zip.LocalFileHeader{
            .signature = std.zip.local_file_header_sig,
            .version_needed_to_extract = 10,
            .flags = @bitCast(@as(u16, 0)),
            .compression_method = .store,
            .last_modification_time = 0,
            .last_modification_date = 0,
            .crc32 = std.hash.Crc32.hash(e[1]),
            .compressed_size = @intCast(e[1].len),
            .uncompressed_size = @intCast(e[1].len),
            .filename_len = @intCast(e[0].len),
            .extra_len = 0,
        }, .little);
        try w.writeAll(e[0]);
        try w.writeAll(e[1]);
    }
    const cd_start = w.end;
    for (entries, offsets) |e, offset| {
        try w.writeStruct(std.zip.CentralDirectoryFileHeader{
            .signature = std.zip.central_file_header_sig,
            .version_made_by = 10,
            .version_needed_to_extract = 10,
            .flags = @bitCast(@as(u16, 0)),
            .compression_method = .store,
            .last_modification_time = 0,
            .last_modification_date = 0,
            .crc32 = std.hash.Crc32.hash(e[1]),
            .compressed_size = @intCast(e[1].len),
            .uncompressed_size = @intCast(e[1].len),
            .filename_len = @intCast(e[0].len),
            .extra_len = 0,
            .comment_len = 0,
            .disk_number = 0,
            .internal_file_attributes = 0,
            .external_file_attributes = 0,
            .local_file_header_offset = offset,
        }, .little);
        try w.writeAll(e[0]);
    }
    try w.writeStruct(std.zip.EndRecord{
        .signature = std.zip.end_record_sig,
        .disk_number = 0,
        .central_directory_disk_number = 0,
        .record_count_disk = @intCast(entries.len),
        .record_count_total = @intCast(entries.len),
        .central_directory_size = @intCast(w.end - cd_start),
        .central_directory_offset = @intCast(cd_start),
        .comment_len = 0,
    }, .little);

    const file = try std.Io.Dir.createFileAbsolute(io, path, .{});
    defer file.close(io);
    try file.writeStreamingAll(io, w.buffered());
}

test "FreeText is measured in the standard font MuPDF draws it in" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);
    const path = tmpPath("trapezist_free_text_size_test.pdf");
    try writeBlankPdf(io, path, 1);
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};
    const doc = try Document.open(alloc, io, path, null, &err_buf);
    defer doc.deinit();

    // Helvetica's H, e, l, l, o: 722 + 556 + 222 + 222 + 556 thousandths of an em
    const hello = doc.freeTextSize("Hello", .sans);
    try std.testing.expectApproxEqAbs(@as(f32, 2.278), hello.width_em, 0.001);
    try std.testing.expectEqual(@as(usize, 1), hello.lines);
    // Courier is fixed-width; the widest line counts; a trailing line break adds no line
    const lines = doc.freeTextSize("ab\r\nabcd\rx\n", .mono);
    try std.testing.expectApproxEqAbs(@as(f32, 2.4), lines.width_em, 0.001);
    try std.testing.expectEqual(@as(usize, 3), lines.lines);
}

test "PDF-only calls on another document fail with NotPdf" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);

    const path = tmpPath("trapezist_not_pdf_test.epub");
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};
    try writeEpub(io, path, "<dc:title>Book</dc:title>", "<p>Hi</p>");
    const doc = try Document.open(alloc, io, path, null, &err_buf);
    defer doc.deinit();

    try std.testing.expectError(error.NotPdf, doc.rotatePages(&.{0}, 90));
    try std.testing.expectError(error.NotPdf, doc.setOutline(&.{}));
    try std.testing.expectError(error.NotPdf, doc.croppedPages(alloc));
    try std.testing.expectError(error.NotPdf, doc.contentBox(0));
    try std.testing.expectError(error.NotPdf, doc.saveToMemory(false));
}

test "an EPUB's title is read whole, which MuPDF's isn't" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);
    var buf: [256]u8 = undefined;

    const path = tmpPath("trapezist_epub_title_test.epub");
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};
    try writeEpub(io, path, "<dc:titles>No</dc:titles><dc:title id='t'> Café &amp; L&#224; &#x263A; &bogus;</dc:title>", "<p>Hi</p>");
    {
        const doc = try Document.open(alloc, io, path, null, &err_buf);
        defer doc.deinit();
        try std.testing.expectEqualStrings("Café & Là ☺ &bogus;", doc.title(&buf).?);
    }
    try writeEpub(io, path, "<dc:title/>", "<p>Hi</p>");
    const doc = try Document.open(alloc, io, path, null, &err_buf);
    defer doc.deinit();
    try std.testing.expect(doc.title(&buf) == null);
}

test "an image is found under a point, and extracted at its own size" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);

    const path = tmpPath("trapezist_image_test.pdf");
    // A 2×2 RGB image as raw pixels
    try writeImagePdf(io, path, "/Width 2 /Height 2 /ColorSpace /DeviceRGB /BitsPerComponent 8", "\xff\x00\x00\x00\xff\x00\x00\x00\xff\xff\xff\xff");
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};

    const doc = try Document.open(alloc, io, path, null, &err_buf);
    defer doc.deinit();
    try std.testing.expect(doc.imageAt(0, 200, 200));
    try std.testing.expect(!doc.imageAt(0, 50, 50));
    try std.testing.expectError(error.NoImage, doc.extractImage(alloc, 0, 50, 50));

    // Raw pixels, so a PNG
    const img = try doc.extractImage(alloc, 0, 200, 200);
    defer alloc.free(img.bytes);
    try std.testing.expectEqual(.png, img.format);
    const png = img.bytes;
    try std.testing.expectEqualStrings("\x89PNG", png[0..4]);
    // IHDR size is the image's own 2×2, not its 200pt drawn size
    try std.testing.expectEqual(@as(u32, 2), std.mem.readInt(u32, png[16..20], .big));
    try std.testing.expectEqual(@as(u32, 2), std.mem.readInt(u32, png[20..24], .big));
}

test "an embedded JPEG is extracted byte for byte" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);

    // A 2×2 red JPEG
    const jpeg = "\xff\xd8\xff\xe0\x00\x10\x4a\x46\x49\x46\x00\x01\x01\x00\x00\x01\x00\x01\x00\x00\xff\xdb\x00\x43\x00\x10\x0b\x0c\x0e\x0c\x0a\x10\x0e\x0d\x0e\x12\x11\x10\x13\x18\x28\x1a\x18\x16\x16\x18\x31\x23\x25\x1d\x28\x3a\x33\x3d\x3c\x39\x33\x38\x37\x40\x48\x5c\x4e\x40\x44\x57\x45\x37\x38\x50\x6d\x51\x57\x5f\x62\x67\x68\x67\x3e\x4d\x71\x79\x70\x64\x78\x5c\x65\x67\x63\xff\xdb\x00\x43\x01\x11\x12\x12\x18\x15\x18\x2f\x1a\x1a\x2f\x63\x42\x38\x42\x63\x63\x63\x63\x63\x63\x63\x63\x63\x63\x63\x63\x63\x63\x63\x63\x63\x63\x63\x63\x63\x63\x63\x63\x63\x63\x63\x63\x63\x63\x63\x63\x63\x63\x63\x63\x63\x63\x63\x63\x63\x63\x63\x63\x63\x63\x63\x63\x63\x63\xff\xc0\x00\x11\x08\x00\x02\x00\x02\x03\x01\x22\x00\x02\x11\x01\x03\x11\x01\xff\xc4\x00\x15\x00\x01\x01\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x05\xff\xc4\x00\x14\x10\x01\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\xff\xc4\x00\x15\x01\x01\x01\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x05\x06\xff\xc4\x00\x14\x11\x01\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\xff\xda\x00\x0c\x03\x01\x00\x02\x11\x03\x11\x00\x3f\x00\x8a\x00\xb5\xe3\xff\xd9";
    const path = tmpPath("trapezist_jpeg_test.pdf");
    try writeImagePdf(io, path, "/Width 2 /Height 2 /ColorSpace /DeviceRGB /BitsPerComponent 8 /Filter /DCTDecode", jpeg);
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};

    const doc = try Document.open(alloc, io, path, null, &err_buf);
    defer doc.deinit();
    const img = try doc.extractImage(alloc, 0, 200, 200);
    defer alloc.free(img.bytes);
    try std.testing.expectEqual(.jpeg, img.format);
    try std.testing.expectEqualSlices(u8, jpeg, img.bytes);
}

test "metadata can be set, even without an Info dictionary" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);

    const path = tmpPath("trapezist_metadata_test.pdf");
    try writeImagePdf(io, path, "/Width 1 /Height 1 /ColorSpace /DeviceGray /BitsPerComponent 8", "\x80");
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};

    const doc = try Document.open(alloc, io, path, null, &err_buf);
    defer doc.deinit();
    var buf: [256]u8 = undefined;
    try std.testing.expect(doc.metadata("info:Author", &buf) == null);
    try doc.setMetadata("info:Author", "Adrià");
    try doc.setMetadata("info:CreationDate", "D:20250520090406+02'00'");
    try std.testing.expectEqualStrings("Adrià", doc.metadata("info:Author", &buf).?);
    try std.testing.expectEqualStrings("D:20250520090406+02'00'", doc.metadata("info:CreationDate", &buf).?);
    try std.testing.expectEqual(@as(?i64, 1_747_724_646), doc.date("info:CreationDate"));
    // Written in UTC, read as the same time
    try doc.setDate("info:CreationDate", 1_747_724_646);
    try std.testing.expectEqualStrings("D:20250520070406Z", doc.metadata("info:CreationDate", &buf).?);
    try std.testing.expectEqual(@as(?i64, 1_747_724_646), doc.date("info:CreationDate"));
    try doc.setMetadata("info:CreationDate", "yesterday");
    try std.testing.expectEqual(@as(?i64, null), doc.date("info:CreationDate"));
    try std.testing.expect(doc.hasUnsavedChanges());
}

test "saving changes updates the modification date, unless it was set by hand" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);
    var buf: [256]u8 = undefined;

    const path = tmpPath("trapezist_moddate_test.pdf");
    try writeImagePdf(io, path, "/Width 1 /Height 1 /ColorSpace /DeviceGray /BitsPerComponent 8", "\x80");
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};
    const rect = [_]SelectionRect{.{ .x0 = 0, .y0 = 0, .x1 = 1, .y1 = 1 }};

    {
        const doc = try Document.open(alloc, io, path, null, &err_buf);
        defer doc.deinit();
        // Nothing changed: the date is left alone
        try doc.save(path, true);
        try std.testing.expect(doc.metadata("info:ModDate", &buf) == null);
        // An annotation saved: the date is now
        _ = try doc.addTextMarkup(0, .highlight, &rect, .{ 1, 1, 0 });
        try doc.save(path, true);
    }
    {
        const doc = try Document.open(alloc, io, path, null, &err_buf);
        defer doc.deinit();
        // After this test was written
        try std.testing.expect(doc.date("info:ModDate").? > 1_790_000_000);
        // A date set by hand is kept, even with other changes
        try doc.setMetadata("info:ModDate", "D:20200101000000+00'00'");
        _ = try doc.addTextMarkup(0, .highlight, &rect, .{ 1, 1, 0 });
        try doc.save(path, true);
    }
    const doc = try Document.open(alloc, io, path, null, &err_buf);
    defer doc.deinit();
    try std.testing.expectEqualStrings("D:20200101000000+00'00'", doc.metadata("info:ModDate", &buf).?);
}

test "XMP dates are ISO 8601 in UTC" {
    var buf: [20]u8 = undefined;
    try std.testing.expectEqualStrings("2024-02-29T23:59:58Z", xmp.isoDate(1709251198, &buf));
}

test "xmp.updateDates rewrites element, attribute, custom prefix, and missing ModifyDate" {
    const alloc = std.testing.allocator;
    const now = "2026-06-15T12:34:56Z";

    // Element syntax
    {
        const xml =
            "<x:xmpmeta><rdf:RDF xmlns:rdf=\"http://www.w3.org/1999/02/22-rdf-syntax-ns#\">" ++
            "<rdf:Description rdf:about=\"\" xmlns:xmp=\"http://ns.adobe.com/xap/1.0/\">" ++
            "<xmp:ModifyDate>2020-01-01T00:00:00Z</xmp:ModifyDate>" ++
            "<xmp:MetadataDate>2020-01-01T00:00:00+02:00</xmp:MetadataDate>" ++
            "</rdf:Description></rdf:RDF></x:xmpmeta>";
        const updated = (try xmp.updateDates(alloc, xml, .{ now, now })).?;
        defer alloc.free(updated);
        try std.testing.expect(std.mem.find(u8, updated, "<xmp:ModifyDate>2026-06-15T12:34:56Z</xmp:ModifyDate>") != null);
        try std.testing.expect(std.mem.find(u8, updated, "<xmp:MetadataDate>2026-06-15T12:34:56Z</xmp:MetadataDate>") != null);
        // Unchanged returns null
        try std.testing.expect((try xmp.updateDates(alloc, updated, .{ now, now })) == null);
    }

    // Attribute syntax + legacy xap prefix + custom prefix
    {
        const xml =
            "<rdf:RDF><rdf:Description rdf:about=\"\" xmlns:ns0=\"http://ns.adobe.com/xap/1.0/\" " ++
            "ns0:ModifyDate=\"2019-05-01T00:00:00Z\" xap:MetadataDate='2019-05-01T00:00:00Z'/></rdf:RDF>";
        const updated = (try xmp.updateDates(alloc, xml, .{ now, now })).?;
        defer alloc.free(updated);
        try std.testing.expect(std.mem.find(u8, updated, "ns0:ModifyDate=\"2026-06-15T12:34:56Z\"") != null);
        try std.testing.expect(std.mem.find(u8, updated, "xap:MetadataDate='2026-06-15T12:34:56Z'") != null);
    }

    // Missing ModifyDate inserts a new rdf:Description before </rdf:RDF>
    {
        const xml = "<rdf:RDF><rdf:Description rdf:about=\"\"/></rdf:RDF>";
        const updated = (try xmp.updateDates(alloc, xml, .{ now, now })).?;
        defer alloc.free(updated);
        try std.testing.expect(std.mem.find(u8, updated, "<xmp:ModifyDate>2026-06-15T12:34:56Z</xmp:ModifyDate>") != null);
        try std.testing.expect(std.mem.find(u8, updated, "<xmp:MetadataDate>2026-06-15T12:34:56Z</xmp:MetadataDate>") != null);
        try std.testing.expect(std.mem.endsWith(u8, updated, "</rdf:RDF>"));
    }

    // Missing ModifyDate, present MetadataDate: each given once
    {
        const xml = "<rdf:RDF><rdf:Description rdf:about=\"\" xmlns:xmp=\"http://ns.adobe.com/xap/1.0/\">" ++
            "<xmp:MetadataDate>2020-01-01T00:00:00Z</xmp:MetadataDate></rdf:Description></rdf:RDF>";
        const updated = (try xmp.updateDates(alloc, xml, .{ now, now })).?;
        defer alloc.free(updated);
        try std.testing.expectEqual(1, std.mem.count(u8, updated, "<xmp:MetadataDate>"));
        try std.testing.expectEqual(1, std.mem.count(u8, updated, "<xmp:ModifyDate>2026-06-15T12:34:56Z</xmp:ModifyDate>"));
    }

    // Self-closing elements, and the two dates apart
    {
        const xml = "<rdf:RDF><rdf:Description rdf:about=\"\"><xmp:ModifyDate/><xmp:MetadataDate /></rdf:Description></rdf:RDF>";
        const updated = (try xmp.updateDates(alloc, xml, .{ "2020-01-01T00:00:00Z", now })).?;
        defer alloc.free(updated);
        try std.testing.expectEqualStrings("<rdf:RDF><rdf:Description rdf:about=\"\">" ++
            "<xmp:ModifyDate>2020-01-01T00:00:00Z</xmp:ModifyDate>" ++
            "<xmp:MetadataDate >2026-06-15T12:34:56Z</xmp:MetadataDate></rdf:Description></rdf:RDF>", updated);
    }
}

test "saving updates XMP ModifyDate and MetadataDate in the same incremental save" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);

    const old_xmp =
        "<?xpacket begin=\"\" id=\"W5M0MpCehiHzreSzNTczkc9d\"?>" ++
        "<x:xmpmeta xmlns:x=\"adobe:ns:meta/\"><rdf:RDF xmlns:rdf=\"http://www.w3.org/1999/02/22-rdf-syntax-ns#\">" ++
        "<rdf:Description rdf:about=\"\" xmlns:xmp=\"http://ns.adobe.com/xap/1.0/\">" ++
        "<xmp:ModifyDate>2018-01-01T00:00:00Z</xmp:ModifyDate>" ++
        "<xmp:MetadataDate>2018-01-01T00:00:00Z</xmp:MetadataDate>" ++
        "</rdf:Description></rdf:RDF></x:xmpmeta><?xpacket end=\"w\"?>";

    const path = tmpPath("trapezist_xmp_moddate_test.pdf");
    var meta_obj_buf: [1024]u8 = undefined;
    const meta_obj = try std.fmt.bufPrint(&meta_obj_buf, "<< /Type /Metadata /Subtype /XML /Length {d} >>\nstream\n{s}\nendstream", .{ old_xmp.len, old_xmp });
    try writePdf(io, path, &.{
        "<< /Type /Catalog /Pages 2 0 R /Metadata 4 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] >>",
        meta_obj,
    });
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};

    const orig_bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(1024 * 1024));
    defer alloc.free(orig_bytes);

    const rect = [_]SelectionRect{.{ .x0 = 0, .y0 = 0, .x1 = 10, .y1 = 10 }};
    var expected_iso_buf: [20]u8 = undefined;
    var expected_iso: []const u8 = "";

    {
        const doc = try Document.open(alloc, io, path, null, &err_buf);
        defer doc.deinit();
        _ = try doc.addTextMarkup(0, .highlight, &rect, .{ 1, 1, 0 });
        try doc.save(path, true);
        expected_iso = xmp.isoDate(doc.date("info:ModDate").?, &expected_iso_buf);
    }

    // Incremental save preserved original bytes and appended the updated XMP stream
    const after_save = try std.Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(1024 * 1024));
    defer alloc.free(after_save);
    try std.testing.expect(after_save.len > orig_bytes.len);
    try std.testing.expect(std.mem.startsWith(u8, after_save, orig_bytes));
    const appended = after_save[orig_bytes.len..];
    var needle_buf: [64]u8 = undefined;
    const mod_needle = try std.fmt.bufPrint(&needle_buf, "<xmp:ModifyDate>{s}</xmp:ModifyDate>", .{expected_iso});
    try std.testing.expect(std.mem.find(u8, appended, mod_needle) != null);
    const meta_needle = try std.fmt.bufPrint(&needle_buf, "<xmp:MetadataDate>{s}</xmp:MetadataDate>", .{expected_iso});
    try std.testing.expect(std.mem.find(u8, appended, meta_needle) != null);

    // A ModDate set by hand goes to XMP too, and is kept by the save
    {
        const doc = try Document.open(alloc, io, path, null, &err_buf);
        defer doc.deinit();
        try doc.setMetadata("info:ModDate", "D:20200101000000+00'00'");
        _ = try doc.addTextMarkup(0, .highlight, &rect, .{ 1, 1, 0 });
        try doc.save(path, true);
    }
    const after_manual = try std.Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(1024 * 1024));
    defer alloc.free(after_manual);
    try std.testing.expect(std.mem.find(u8, after_manual[after_save.len..], "<xmp:ModifyDate>2020-01-01T00:00:00Z</xmp:ModifyDate>") != null);
    // MetadataDate says when the metadata changed: now, not the date set
    try std.testing.expect(std.mem.find(u8, after_manual[after_save.len..], "<xmp:MetadataDate>2020-01-01T00:00:00Z</xmp:MetadataDate>") == null);

    // Only a property edited: the save updates XMP without leaving anything to undo
    {
        const doc = try Document.open(alloc, io, path, null, &err_buf);
        defer doc.deinit();
        try doc.setMetadata("info:Title", "Retitled");
        const before = try std.Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(1024 * 1024));
        defer alloc.free(before);
        try doc.save(path, true);
        try std.testing.expect(!doc.canUndo());
        const after = try std.Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(1024 * 1024));
        defer alloc.free(after);
        try std.testing.expect(std.mem.find(u8, after[before.len..], "<xmp:MetadataDate>2020-01-01T00:00:00Z</xmp:MetadataDate>") == null);
        try std.testing.expect(std.mem.find(u8, after[before.len..], "<xmp:ModifyDate>") != null);
    }
}

test "fonts are listed from pages and their forms, once each" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);

    const path = tmpPath("trapezist_fonts_test.pdf");
    try writePdf(io, path, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 /Resources << /Font << /F1 5 0 R /F2 5 0 R /F3 9 0 R >> /XObject << /X1 6 0 R >> >> >>",
        // Resources inherited from the page tree
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Contents 4 0 R >>",
        "<< /Length 0 >> stream\n\nendstream",
        "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>",
        "<< /Type /XObject /Subtype /Form /BBox [0 0 1 1] /Resources << /Font << /F1 7 0 R >> >> /Length 0 >> stream\n\nendstream",
        "<< /Type /Font /Subtype /TrueType /BaseFont /ABCDEF+Arial,Bold /Encoding << /Differences [32 /space] >> /FontDescriptor 8 0 R >>",
        "<< /Type /FontDescriptor /FontName /ABCDEF+Arial,Bold /FontFile2 4 0 R >>",
        "<< /Type /Font /Subtype /Type0 /BaseFont /Noto /Encoding /Identity-H /DescendantFonts [10 0 R] >>",
        "<< /Type /Font /Subtype /CIDFontType2 /BaseFont /Noto /FontDescriptor 11 0 R >>",
        "<< /Type /FontDescriptor /FontName /Noto >>",
    });
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};

    const doc = try Document.open(alloc, io, path, null, &err_buf);
    defer doc.deinit();
    const found = try doc.fonts(alloc);
    defer alloc.free(found);
    try std.testing.expectEqual(3, found.len);

    try std.testing.expectEqualStrings("Helvetica", std.mem.sliceTo(&found[0].name, 0));
    try std.testing.expectEqualStrings("Type 1", std.mem.sliceTo(&found[0].type, 0));
    try std.testing.expectEqualStrings("WinAnsi", std.mem.sliceTo(&found[0].encoding, 0));
    try std.testing.expect(found[0].embedded == 0 and found[0].standard != 0);

    try std.testing.expectEqualStrings("Noto", std.mem.sliceTo(&found[1].name, 0));
    try std.testing.expectEqualStrings("TrueType (CID)", std.mem.sliceTo(&found[1].type, 0));
    try std.testing.expectEqualStrings("Identity-H", std.mem.sliceTo(&found[1].encoding, 0));
    try std.testing.expect(found[1].embedded == 0 and found[1].standard == 0);

    try std.testing.expectEqualStrings("Arial,Bold", std.mem.sliceTo(&found[2].name, 0));
    try std.testing.expectEqualStrings("TrueType", std.mem.sliceTo(&found[2].type, 0));
    try std.testing.expectEqualStrings("Custom", std.mem.sliceTo(&found[2].encoding, 0));
    try std.testing.expect(found[2].embedded != 0 and found[2].subset != 0);
}

test "JavaScript is found in field actions" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);

    const path = tmpPath("trapezist_js_test.pdf");
    try writePdf(io, path, &.{
        "<< /Type /Catalog /Pages 2 0 R /AcroForm << /Fields [4 0 R] >> >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] >>",
        "<< /T (parent) /Kids [5 0 R] >>",
        "<< /T (child) /AA << /K << /S /JavaScript /JS (event.rc = true;) >> >> >>",
    });
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};
    const doc = try Document.open(alloc, io, path, null, &err_buf);
    defer doc.deinit();
    try std.testing.expect(doc.hasJavaScript());
    try std.testing.expect(!doc.isLinearized());

    const plain = tmpPath("trapezist_nojs_test.pdf");
    try writeImagePdf(io, plain, "/Width 1 /Height 1 /ColorSpace /DeviceGray /BitsPerComponent 8", "\x80");
    defer std.Io.Dir.deleteFileAbsolute(io, plain) catch {};
    const doc2 = try Document.open(alloc, io, plain, null, &err_buf);
    defer doc2.deinit();
    try std.testing.expect(!doc2.hasJavaScript());
}

test "dark mode recolours pages as UI colours are" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);

    const path = tmpPath("trapezist_dark_test.pdf");
    // Black, red and teal squares, and white paper, on a 100 pt page
    const content = "0 0 0 rg 0 0 50 50 re f 1 0 0 rg 50 0 50 50 re f 0.2 0.6 0.8 rg 0 50 50 50 re f";
    var stream_buf: [256]u8 = undefined;
    try writePdf(io, path, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 100 100] /Contents 4 0 R >>",
        try std.fmt.bufPrint(&stream_buf, "<< /Length {d} >> stream\n{s}\nendstream", .{ content.len, content }),
    });
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};
    const doc = try Document.open(alloc, io, path, null, &err_buf);
    defer doc.deinit();

    const light = doc.renderPage(doc.root_ctx, 0, 1.0, 0, false, null, true).?;
    defer light.deinit();
    const night = doc.renderPage(doc.root_ctx, 0, 1.0, 0, true, null, true).?;
    defer night.deinit();

    for ([_][2]usize{ .{ 25, 75 }, .{ 75, 75 }, .{ 25, 25 }, .{ 75, 25 } }) |xy| {
        const at = xy[1] * @as(usize, @intCast(light.stride)) + xy[0] * 4;
        const src = light.samples[at..][0..3].*;
        var ui = src;
        dark.pixel(&ui);
        const got = night.samples[at..][0..3].*;
        try std.testing.expectEqual(ui, got);
    }
}

test "an annotation hidden for editing is left out of rendering" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);

    const path = tmpPath("trapezist_hidden_test.pdf");
    try writeBlankPdf(io, path, 1);
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};
    const doc = try Document.open(alloc, io, path, null, &err_buf);
    defer doc.deinit();

    const counts = [_]c_int{2};
    const pts = [_]geometry.PointPt{ .{ .x = 100, .y = 100 }, .{ .x = 500, .y = 700 } };
    const ink_id = try doc.addInk(0, &counts, &pts, 20.0, .{ 0, 0, 0 }, 1.0);

    const Ink = struct {
        /// Dark pixels on the rendered page
        fn amount(d: *Document) usize {
            const pix = d.renderPage(d.root_ctx, 0, 0.5, 0, false, null, true).?;
            defer pix.deinit();
            var n: usize = 0;
            for (pix.samples[0..pix.len]) |v| n += @intFromBool(v < 128);
            return n;
        }
    };
    try std.testing.expect(Ink.amount(doc) > 0);
    doc.setHiddenAnnot(.{ .page_index = 0, .obj_num = ink_id });
    try std.testing.expectEqual(0, Ink.amount(doc));
    doc.setHiddenAnnot(null);
    try std.testing.expect(Ink.amount(doc) > 0);
}

test "text under the pointer follows edits and undo" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);

    const path = tmpPath("trapezist_stext_test.pdf");
    try writeBlankPdf(io, path, 1);
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};
    const doc = try Document.open(alloc, io, path, null, &err_buf);
    defer doc.deinit();

    try std.testing.expect(!doc.textAt(0, 120, 110));
    _ = try doc.addFreeText(0, .{ .x0 = 100, .y0 = 100, .x1 = 400, .y1 = 130 }, "Some text", .sans, 18, .{ 0, 0, 0 });
    try std.testing.expect(doc.textAt(0, 120, 115));
    _ = try doc.undo();
    try std.testing.expect(!doc.textAt(0, 120, 115));
}

test "undo and redo tell which page they changed" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);

    const path = tmpPath("trapezist_undo_pages_test.pdf");
    try writeBlankPdf(io, path, 2);
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};
    const doc = try Document.open(alloc, io, path, null, &err_buf);
    defer doc.deinit();

    const rect: SelectionRect = .{ .x0 = 100, .y0 = 100, .x1 = 300, .y1 = 130 };
    const first = try doc.addFreeText(0, rect, "one", .sans, 12, .{ 0, 0, 0 });
    _ = try doc.addFreeText(1, rect, "two", .sans, 12, .{ 0, 0, 0 });
    // A merged move joins the step that made the annotation on page 0
    try doc.transformAnnot(0, first, mupdf.translate(5, 5), 1.0, false);
    try doc.transformAnnot(0, first, mupdf.translate(5, 5), 1.0, true);

    try std.testing.expectEqual(Changed{ .page = 0 }, try doc.undo());
    try std.testing.expectEqual(Changed{ .page = 1 }, try doc.undo());
    try std.testing.expectEqual(Changed{ .page = 1 }, try doc.redo());
    // A new edit after undoing replaces the step that could have been redone
    _ = try doc.addFreeText(1, rect, "three", .sans, 12, .{ 0, 0, 0 });
    try std.testing.expectEqual(Changed{ .page = 1 }, try doc.undo());
    try std.testing.expectEqual(Changed{ .page = 1 }, try doc.undo());
    try std.testing.expectEqual(Changed{ .page = 0 }, try doc.undo());
}

test "every change is told to on_change, once" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);

    const path = tmpPath("trapezist_on_change_test.pdf");
    try writeBlankPdf(io, path, 2);
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};
    const doc = try Document.open(alloc, io, path, null, &err_buf);
    defer doc.deinit();

    const Heard = struct {
        tags: [8]std.meta.Tag(Change) = undefined,
        pages: [8]usize = undefined,
        n: usize = 0,

        fn onChange(context: *anyopaque, change: Change) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.tags[self.n] = change;
            self.pages[self.n] = switch (change) {
                .pages => |p| p.len,
                else => 0,
            };
            self.n += 1;
        }
    };
    var heard: Heard = .{};
    doc.on_change = .{ .context = &heard, .func = Heard.onChange };

    const rect: SelectionRect = .{ .x0 = 100, .y0 = 100, .x1 = 300, .y1 = 130 };
    const text = try doc.addFreeText(0, rect, "one", .sans, 12, .{ 0, 0, 0 });
    _ = try doc.moveAnnotToPage(0, text, 1, mupdf.translate(0, 50));
    _ = try doc.undo();
    try doc.rotatePages(&.{1}, 90);
    try doc.setMetadata("info:Title", "Told");
    // Hiding a dragged annotation changes only rendering
    doc.setHiddenAnnot(.{ .page_index = 0, .obj_num = text });
    doc.setHiddenAnnot(null);
    doc.setHiddenAnnot(null);

    try std.testing.expectEqual(@as(usize, 7), heard.n);
    try std.testing.expectEqualSlices(std.meta.Tag(Change), &.{ .pages, .pages, .all_pages, .layout, .metadata, .drawing, .drawing }, heard.tags[0..7]);
    try std.testing.expectEqualSlices(usize, &.{ 1, 2 }, heard.pages[0..2]);
}

test "an area of a page renders alone, at the scale asked, cut to the page" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);

    const path = tmpPath("trapezist_area_test.pdf");
    // A red square 100 to 200 across and 100 to 200 down the page as shown
    const content = "1 0 0 rg 100 592 100 100 re f";
    try writePdf(io, path, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Contents 4 0 R >>",
        std.fmt.comptimePrint("<< /Length {d} >> stream\n{s}\nendstream", .{ content.len, content }),
    });
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};
    const doc = try Document.open(alloc, io, path, null, &err_buf);
    defer doc.deinit();

    // Half red, half white, at twice the size
    const pix = doc.renderArea(0, .{ .x0 = 150, .y0 = 120, .x1 = 250, .y1 = 170 }, 2).?;
    defer pix.deinit();
    try std.testing.expectEqual(200, pix.width);
    try std.testing.expectEqual(100, pix.height);
    const stride: usize = @intCast(pix.stride);
    const left = pix.samples[50 * stride + 40 * 4 ..][0..4];
    const right = pix.samples[50 * stride + 160 * 4 ..][0..4];
    try std.testing.expectEqualSlices(u8, &.{ 255, 0, 0, 255 }, left);
    try std.testing.expectEqualSlices(u8, &.{ 255, 255, 255, 255 }, right);

    // Past the page's edge: only what is on it
    const edge = doc.renderArea(0, .{ .x0 = 562, .y0 = 0, .x1 = 700, .y1 = 10 }, 1).?;
    defer edge.deinit();
    try std.testing.expectEqual(50, edge.width);
    try std.testing.expectEqual(null, doc.renderArea(0, .{ .x0 = 700, .y0 = 0, .x1 = 800, .y1 = 10 }, 1));
}

test "a box over prose holds no table" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);

    const path = tmpPath("trapezist_prose_box_test.pdf");
    const content = "BT /F1 14 Tf 72 740 Td (Figure 1: a red square and a blue circle, no text inside.) Tj ET " ++
        "1 0 0 rg 100 450 200 200 re f " ++
        "BT /F1 14 Tf 0 0 0 rg 72 400 Td (Some text below the figure.) Tj ET";
    try writePdf(io, path, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Resources << /Font << /F1 4 0 R >> >> /Contents 5 0 R >>",
        "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
        std.fmt.comptimePrint("<< /Length {d} >> stream\n{s}\nendstream", .{ content.len, content }),
    });
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};
    const doc = try Document.open(alloc, io, path, null, &err_buf);
    defer doc.deinit();

    try std.testing.expectEqual(null, try doc.tableIn(alloc, 0, .{ .x0 = 60, .y0 = 40, .x1 = 340, .y1 = 400 }));
}

test "tables on a page come out cell by cell, as CSV, tab-separated text and HTML" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);

    const path = tmpPath("trapezist_tables_test.pdf");
    // A ruled table on the first page, the same without lines on the second: a cell
    // empty, one with a comma, one on two lines
    const ruled = "BT /F1 12 Tf 72 740 Td (Some prose before the table.) Tj ET BT /F1 12 Tf 78 686 Td (Name) Tj ET BT /F1 12 Tf 228 686 Td (Qty) Tj ET BT /F1 12 Tf 308 686 Td (Price) Tj ET BT /F1 12 Tf 78 652 Td (Apples) Tj ET BT /F1 12 Tf 308 652 Td (1.20) Tj ET BT /F1 12 Tf 78 618 Td (Pears, green) Tj ET BT /F1 12 Tf 228 618 Td (10) Tj ET BT /F1 12 Tf 308 618 Td (0.95) Tj ET BT /F1 12 Tf 78 584 Td (Plums) Tj ET BT /F1 12 Tf 78 571 Td (dark) Tj ET BT /F1 12 Tf 228 584 Td (7) Tj ET BT /F1 12 Tf 308 584 Td (2.50) Tj ET 0.5 w 72 700 m 402 700 l S 72 666 m 402 666 l S 72 632 m 402 632 l S 72 598 m 402 598 l S 72 564 m 402 564 l S 72 700 m 72 564 l S 222 700 m 222 564 l S 302 700 m 302 564 l S 402 700 m 402 564 l S BT /F1 12 Tf 72 500 Td (And a paragraph after it.) Tj ET";
    const plain = "BT /F1 12 Tf 72 740 Td (Some prose before the table.) Tj ET BT /F1 12 Tf 78 686 Td (Name) Tj ET BT /F1 12 Tf 228 686 Td (Qty) Tj ET BT /F1 12 Tf 308 686 Td (Price) Tj ET BT /F1 12 Tf 78 652 Td (Apples) Tj ET BT /F1 12 Tf 308 652 Td (1.20) Tj ET BT /F1 12 Tf 78 618 Td (Pears, green) Tj ET BT /F1 12 Tf 228 618 Td (10) Tj ET BT /F1 12 Tf 308 618 Td (0.95) Tj ET BT /F1 12 Tf 78 584 Td (Plums) Tj ET BT /F1 12 Tf 78 571 Td (dark) Tj ET BT /F1 12 Tf 228 584 Td (7) Tj ET BT /F1 12 Tf 308 584 Td (2.50) Tj ET BT /F1 12 Tf 72 500 Td (And a paragraph after it.) Tj ET";
    try writePdf(io, path, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R 4 0 R] /Count 2 /MediaBox [0 0 612 792] /Resources << /Font << /F1 5 0 R >> >> >>",
        "<< /Type /Page /Parent 2 0 R /Contents 6 0 R >>",
        "<< /Type /Page /Parent 2 0 R /Contents 7 0 R >>",
        "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
        std.fmt.comptimePrint("<< /Length {d} >> stream\n{s}\nendstream", .{ ruled.len, ruled }),
        std.fmt.comptimePrint("<< /Length {d} >> stream\n{s}\nendstream", .{ plain.len, plain }),
    });
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};
    const doc = try Document.open(alloc, io, path, null, &err_buf);
    defer doc.deinit();

    const want = [_][3][]const u8{
        .{ "Name", "Qty", "Price" },
        .{ "Apples", "", "1.20" },
        .{ "Pears, green", "10", "0.95" },
        .{ "Plums dark", "7", "2.50" },
    };
    const Check = struct {
        fn table(t: Document.Table) !void {
            try std.testing.expectEqual(want.len, t.rows);
            try std.testing.expectEqual(3, t.cols);
            for (want, 0..) |row, r| for (row, 0..) |text, col| try std.testing.expectEqualStrings(text, t.cell(r, col));
            // Around the table, not the prose
            try std.testing.expect(t.contains(150, 150));
            try std.testing.expect(!t.contains(150, 60));
        }
    };

    // Ruled: found unasked
    const found = try doc.tablesOn(alloc, 0);
    defer Document.Table.freeAll(alloc, found);
    try std.testing.expectEqual(1, found.len);
    try Check.table(found[0]);

    const csv = try found[0].csv(alloc);
    defer alloc.free(csv);
    try std.testing.expectEqualStrings("Name,Qty,Price\r\nApples,,1.20\r\n\"Pears, green\",10,0.95\r\nPlums dark,7,2.50\r\n", csv);
    const tsv = try found[0].tsv(alloc);
    defer alloc.free(tsv);
    try std.testing.expectEqualStrings("Name\tQty\tPrice\nApples\t\t1.20\nPears, green\t10\t0.95\nPlums dark\t7\t2.50\n", tsv);
    const html = try found[0].html(alloc);
    defer alloc.free(html);
    try std.testing.expect(std.mem.find(u8, html, "<tr><td>Apples</td><td></td><td>1.20</td></tr>") != null);

    // Without lines: only in an area around it, whole, first column too
    const none = try doc.tablesOn(alloc, 1);
    defer Document.Table.freeAll(alloc, none);
    try std.testing.expectEqual(0, none.len);
    const boxed = (try doc.tableIn(alloc, 1, .{ .x0 = 70, .y0 = 85, .x1 = 410, .y1 = 232 })).?;
    defer boxed.deinit(alloc);
    try Check.table(boxed);

    // An area with no table in it
    try std.testing.expectEqual(null, try doc.tableIn(alloc, 1, .{ .x0 = 70, .y0 = 280, .x1 = 300, .y1 = 300 }));
}

test "a redaction mark from another tool gets its overlay text as its /DA and /Q ask" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);

    const path = tmpPath("trapezist_redact_da_test.pdf");
    try writePdf(io, path, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Annots [4 0 R] >>",
        // 100 to 300 across, 152 to 192 down the page as shown
        "<< /Type /Annot /Subtype /Redact /Rect [100 600 300 640] /OverlayText (XXXX) /DA (/Cour 10 Tf 0 0 1 rg) /Q 2 >>",
    });
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};
    const doc = try Document.open(alloc, io, path, null, &err_buf);
    defer doc.deinit();
    try std.testing.expectEqual(@as(usize, 1), try doc.applyRedactions());

    // Right-aligned at 10 pt, not centered nor stretched to fit
    try std.testing.expect(doc.textAt(0, 290, 172));
    try std.testing.expect(!doc.textAt(0, 200, 172));
    try std.testing.expect(!doc.textAt(0, 110, 172));

    // Blue on the black fill, not white
    const pix = doc.renderPage(doc.root_ctx, 0, 1.0, 0, false, null, true).?;
    defer pix.deinit();
    const stride: usize = @intCast(pix.stride);
    var blue = false;
    var white = false;
    for (165..180) |y| for (270..300) |x| {
        const px = pix.samples[y * stride + x * 4 ..][0..3];
        if (px[1] < 60 and @max(px[0], px[2]) > 150 and @min(px[0], px[2]) < 60) blue = true;
        if (px[0] > 200 and px[1] > 200 and px[2] > 200) white = true;
    };
    try std.testing.expect(blue);
    try std.testing.expect(!white);
}

test "a redaction mark from another tool with /Repeat fills its area with copies of its text" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);

    const path = tmpPath("trapezist_redact_repeat_test.pdf");
    try writePdf(io, path, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Annots [4 0 R 5 0 R] >>",
        // 100 to 400 across, 92 to 192 down the page as shown
        "<< /Type /Annot /Subtype /Redact /Rect [100 600 400 700] /OverlayText (SECRET) /Repeat true >>",
        // Once, for comparison
        "<< /Type /Annot /Subtype /Redact /Rect [100 300 400 400] /OverlayText (HIDDEN) >>",
    });
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};
    const doc = try Document.open(alloc, io, path, null, &err_buf);
    defer doc.deinit();
    try std.testing.expectEqual(@as(usize, 1), try doc.applyRedactions());

    var hits: std.ArrayList(SearchMatch) = .empty;
    defer {
        for (hits.items) |hit| hit.deinit(alloc);
        hits.deinit(alloc);
    }
    try doc.searchPage(alloc, 0, "SECRET", .{}, &hits);
    // Several across, in several rows, all inside the mark
    try std.testing.expect(hits.items.len >= 12);
    var rows: usize = 0;
    var last_y: f32 = -1;
    for (hits.items) |hit| {
        const r = hit.rect;
        try std.testing.expect(r.x0 >= 100 and r.x1 <= 400 and r.y0 >= 90 and r.y1 <= 194);
        if (@abs(r.y0 - last_y) > 1) rows += 1;
        last_y = r.y0;
    }
    try std.testing.expect(rows >= 4);

    for (hits.items) |hit| hit.deinit(alloc);
    hits.clearRetainingCapacity();
    try doc.searchPage(alloc, 0, "HIDDEN", .{}, &hits);
    try std.testing.expectEqual(1, hits.items.len);

    // Marks made here repeat theirs when asked, which changes, and back with undo
    const mark = try doc.addRedaction(0, &.{.{ .x0 = 100, .y0 = 500, .x1 = 400, .y1 = 600 }}, .{ .text = "COPY", .repeat = true });
    try std.testing.expect(doc.overlayRepeats(0, mark));
    try doc.setOverlayRepeat(0, mark, false, false);
    try std.testing.expect(!doc.overlayRepeats(0, mark));
    _ = try doc.undo();
    try std.testing.expect(doc.overlayRepeats(0, mark));
    try std.testing.expectEqual(@as(usize, 1), try doc.applyRedactions());
    for (hits.items) |hit| hit.deinit(alloc);
    hits.clearRetainingCapacity();
    try doc.searchPage(alloc, 0, "COPY", .{}, &hits);
    try std.testing.expect(hits.items.len >= 12);
}

test "redaction marks remove what lies under them once applied, undoably, and saving drops it" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);

    const src_path = tmpPath("trapezist_redact_test_src.pdf");
    const dst_path = tmpPath("trapezist_redact_test_dst.pdf");
    const content = "BT /F1 24 Tf 72 700 Td (Secret) Tj 228 0 Td (Public) Tj ET";
    try writePdf(io, src_path, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Contents 4 0 R /Resources << /Font << /F1 5 0 R >> >> >>",
        std.fmt.comptimePrint("<< /Length {d} >> stream\n{s}\nendstream", .{ content.len, content }),
        "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
    });
    defer std.Io.Dir.deleteFileAbsolute(io, src_path) catch {};
    defer std.Io.Dir.deleteFileAbsolute(io, dst_path) catch {};

    // "Secret" at (72, 92) and "Public" at (300, 92) in MuPDF page space
    const secret: SelectionRect = .{ .x0 = 70, .y0 = 70, .x1 = 150, .y1 = 100 };
    {
        const doc = try Document.open(alloc, io, src_path, null, &err_buf);
        defer doc.deinit();
        try std.testing.expect(doc.textAt(0, 90, 85));
        try std.testing.expect(doc.textAt(0, 320, 85));

        // Marked, the text is still there
        const mark = try doc.addRedaction(0, &.{secret}, .{});
        try std.testing.expect(mark > 0);
        const annots = doc.getPageAnnots(0);
        try std.testing.expectEqual(@as(usize, 1), annots.len);
        try std.testing.expectEqual(AnnotType.redact, annots[0].annot_type);
        try std.testing.expect(doc.textAt(0, 90, 85));
        try std.testing.expect(doc.canSaveIncrementally());

        // Applied, it is gone along with the mark; the rest stays
        try std.testing.expectEqual(@as(usize, 1), try doc.applyRedactions());
        try std.testing.expect(!doc.textAt(0, 90, 85));
        try std.testing.expect(doc.textAt(0, 320, 85));
        try std.testing.expectEqual(@as(usize, 0), doc.getPageAnnots(0).len);
        try std.testing.expect(!doc.canSaveIncrementally());

        // Undo brings the text and the mark back; redo removes them again
        try std.testing.expectEqual(Changed.any, try doc.undo());
        try std.testing.expect(doc.textAt(0, 90, 85));
        try std.testing.expectEqual(@as(usize, 1), doc.getPageAnnots(0).len);
        _ = try doc.redo();
        try std.testing.expect(!doc.textAt(0, 90, 85));

        // Nothing left to apply
        try std.testing.expectEqual(@as(usize, 0), try doc.applyRedactions());

        // A mark keeps its fill, which covers the area once applied in place of black, and its
        // text, drawn on the fill
        const red_box: SelectionRect = .{ .x0 = 200, .y0 = 200, .x1 = 260, .y1 = 240 };
        const red_mark = try doc.addRedaction(0, &.{red_box}, .{ .fill = .{ 1, 0, 0 }, .text = "Hidden" });
        // Its text changes once placed, and back with undo
        var text_buf: [64]u8 = undefined;
        try std.testing.expectEqualStrings("Hidden", doc.overlayText(0, red_mark, &text_buf).?);
        try doc.setOverlayText(0, red_mark, "", false);
        try std.testing.expectEqual(null, doc.overlayText(0, red_mark, &text_buf));
        _ = try doc.undo();
        try std.testing.expectEqualStrings("Hidden", doc.overlayText(0, red_mark, &text_buf).?);
        try doc.setOverlayText(0, red_mark, "REDACTED", false);
        try std.testing.expectEqualStrings("REDACTED", doc.overlayText(0, red_mark, &text_buf).?);
        try std.testing.expect(!doc.textAt(0, 230, 220));
        try std.testing.expectEqual([3]f32{ 1, 0, 0 }, doc.getPageAnnots(0)[0].color);
        try std.testing.expectEqual(@as(usize, 1), try doc.applyRedactions());
        {
            const pix = doc.renderPage(doc.root_ctx, 0, 1.0, 0, false, null, true).?;
            defer pix.deinit();
            // A corner, clear of the text
            const px = pix.samples[203 * @as(usize, @intCast(pix.stride)) + 203 * 4 ..][0..3];
            // Red, in either byte order
            try std.testing.expect(px[1] < 30 and @max(px[0], px[2]) > 220 and @min(px[0], px[2]) < 30);
        }
        try std.testing.expect(doc.textAt(0, 230, 220));
        _ = try doc.undo();
        // Applied again after undoing, its text still shows in its own font: undo freed the
        // font's object, and MuPDF had kept that number for it
        _ = try doc.applyRedactions();
        {
            var found: std.ArrayList(Document.SearchMatch) = .empty;
            defer {
                for (found.items) |m| m.deinit(alloc);
                found.deinit(alloc);
            }
            try doc.searchPage(alloc, 0, "REDACTED", .{}, &found);
            try std.testing.expectEqual(@as(usize, 1), found.items.len);
        }
        _ = try doc.undo();
        _ = try doc.undo();
        _ = try doc.undo();

        // Immediate redaction removes "Public" as one undo step, with no mark left
        const public: SelectionRect = .{ .x0 = 298, .y0 = 70, .x1 = 380, .y1 = 100 };
        try doc.redact(0, &.{public}, .{});
        try std.testing.expect(!doc.textAt(0, 320, 85));
        try std.testing.expectEqual(@as(usize, 0), doc.getPageAnnots(0).len);
        try std.testing.expectEqual(Changed{ .page = 0 }, try doc.undo());
        try std.testing.expect(doc.textAt(0, 320, 85));
        try std.testing.expectEqual(@as(usize, 0), doc.getPageAnnots(0).len);
        try doc.save(dst_path, false);
    }

    const saved = try Document.open(alloc, io, dst_path, null, &err_buf);
    defer saved.deinit();
    try std.testing.expect(!saved.textAt(0, 90, 85));
    try std.testing.expect(saved.textAt(0, 320, 85));
    try std.testing.expectEqual(@as(usize, 0), saved.getPageAnnots(0).len);
}

test "a line of page text is found, and replaced alone, as one undo step" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);

    const path = tmpPath("trapezist_replace_test.pdf");
    // Three 12 pt lines 14 pt apart; the middle one over a grey band
    const content =
        "0.8 g 60 680 300 16 re f 0 g " ++
        "BT /F1 12 Tf 72 700 Td (First line, above.) Tj ET " ++
        "BT /F1 12 Tf 72 686 Td (Meeting on Thursday.) Tj ET " ++
        "BT /F2 12 Tf 72 672 Td (Last line, below.) Tj ET";
    try writePdf(io, path, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Contents 4 0 R /Resources << /Font << /F1 5 0 R /F2 6 0 R >> >> >>",
        std.fmt.comptimePrint("<< /Length {d} >> stream\n{s}\nendstream", .{ content.len, content }),
        "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
        "<< /Type /Font /Subtype /Type1 /BaseFont /Times-Roman >>",
    });
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};
    const doc = try Document.open(alloc, io, path, null, &err_buf);
    defer doc.deinit();

    // Baselines at y = 92, 106 and 120 in MuPDF page space
    try std.testing.expect(doc.lineAt(alloc, 0, 300, 103) == null);
    const line = doc.lineAt(alloc, 0, 80, 102) orelse return error.TestUnexpectedResult;
    defer line.deinit(alloc);
    try std.testing.expectEqualStrings("Meeting on Thursday.", line.text);
    try std.testing.expectApproxEqAbs(@as(f32, 106), line.origin.y, 0.5);
    try std.testing.expectApproxEqAbs(@as(f32, 12), line.size, 0.1);
    try std.testing.expectEqual(.sans, line.family);
    const last = doc.lineAt(alloc, 0, 80, 116) orelse return error.TestUnexpectedResult;
    defer last.deinit(alloc);
    try std.testing.expectEqual(.serif, last.family);

    // A pending redaction mark elsewhere on the page is left alone
    _ = try doc.addRedaction(0, &.{.{ .x0 = 400, .y0 = 400, .x1 = 450, .y1 = 450 }}, .{});

    _ = try doc.replaceText(0, line.band(), .{ .text = "Meeting on Friday.", .origin = line.origin });
    const Text = struct {
        fn at(d: *Document, x: f32, y: f32) ![:0]u8 {
            return (try d.copySelection(std.testing.allocator, 0, x, y, 400, y, .flow)) orelse try std.testing.allocator.dupeSentinel(u8, "", 0);
        }
    };
    {
        const above = try Text.at(doc, 72, 88);
        defer alloc.free(above);
        try std.testing.expectEqualStrings("First line, above.", std.mem.trim(u8, above, " \n"));
        const below = try Text.at(doc, 72, 116);
        defer alloc.free(below);
        try std.testing.expectEqualStrings("Last line, below.", std.mem.trim(u8, below, " \n"));
        const retyped = try Text.at(doc, 72, 102);
        defer alloc.free(retyped);
        try std.testing.expectEqualStrings("Meeting on Friday.", std.mem.trim(u8, retyped, " \n"));
    }
    // Page text again, not an annotation, in the line's own font object
    try std.testing.expectEqual(@as(usize, 1), doc.getPageAnnots(0).len);
    try std.testing.expectEqual(AnnotType.redact, doc.getPageAnnots(0)[0].annot_type);
    try std.testing.expectEqual(@as(i32, 5), mc.pdf_to_num(mupdf.context(doc.root_ctx), try pageObj(doc, "Resources/XObject/TpzMark1/Resources/Font/TpzText0")));
    const again = doc.lineAt(alloc, 0, 80, 102) orelse return error.TestUnexpectedResult;
    defer again.deinit(alloc);
    try std.testing.expectApproxEqAbs(line.origin.x, again.origin.x, 0.01);
    try std.testing.expectApproxEqAbs(line.origin.y, again.origin.y, 0.01);

    // One step undoes both the removal and the new text
    _ = try doc.undo();
    const back = try Text.at(doc, 72, 102);
    defer alloc.free(back);
    try std.testing.expectEqualStrings("Meeting on Thursday.", std.mem.trim(u8, back, " \n"));
    try std.testing.expectEqual(@as(usize, 1), doc.getPageAnnots(0).len);

    // Emptied, the line is only removed
    _ = try doc.replaceText(0, line.band(), .{ .text = "", .origin = line.origin });
    try std.testing.expect(!doc.textAt(0, 80, 102));
}

test "a line in two fonts is retyped in both, a new word in the font of the one before" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);

    const path = tmpPath("trapezist_retype_fonts_test.pdf");
    // No space between the words: a gap, as TeX leaves
    const content = "BT /F1 12 Tf 72 700 Td (Hello) Tj ET BT /F2 12 Tf 104 700 Td (World) Tj ET";
    try writePdf(io, path, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Contents 4 0 R /Resources << /Font << /F1 5 0 R /F2 6 0 R >> >> >>",
        std.fmt.comptimePrint("<< /Length {d} >> stream\n{s}\nendstream", .{ content.len, content }),
        "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>",
        "<< /Type /Font /Subtype /Type1 /BaseFont /Courier /Encoding /WinAnsiEncoding >>",
    });
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};
    const doc = try Document.open(alloc, io, path, null, &err_buf);
    defer doc.deinit();
    const fz = mupdf.context(doc.root_ctx);

    const line = doc.lineAt(alloc, 0, 80, 88) orelse return error.TestUnexpectedResult;
    defer line.deinit(alloc);
    try std.testing.expectEqualStrings("Hello World", line.text);
    _ = try doc.replaceText(0, line.band(), .{ .text = "Hello there World", .origin = line.origin });

    const text = (try doc.copySelection(alloc, 0, 72, 88, 400, 88, .flow)) orelse return error.TestUnexpectedResult;
    defer alloc.free(text);
    try std.testing.expectEqualStrings("Hello there World", std.mem.trim(u8, text, " \n"));
    // Each word in its own font object: "there" in Helvetica's, after "Hello"
    const fonts = try pageObj(doc, "Resources/XObject/TpzMark1/Resources/Font");
    try std.testing.expectEqual(@as(c_int, 2), mc.pdf_dict_len(fz, fonts));
    try std.testing.expectEqual(@as(c_int, 5), mc.pdf_to_num(fz, mc.pdf_dict_gets(fz, fonts, "TpzText0")));
    try std.testing.expectEqual(@as(c_int, 6), mc.pdf_to_num(fz, mc.pdf_dict_gets(fz, fonts, "TpzText1")));
    // Kept text stays where it was
    const again = doc.lineAt(alloc, 0, 80, 88) orelse return error.TestUnexpectedResult;
    defer again.deinit(alloc);
    try std.testing.expectApproxEqAbs(line.origin.x, again.origin.x, 0.01);
    try std.testing.expectEqual(.sans, again.family);
}

test "retyped text keeps bold and italic, new letters as the word they join; in another family too" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);

    const path = tmpPath("trapezist_retype_bold_italic_test.pdf");
    const content = "BT /F1 12 Tf 72 700 Td (Lean) Tj ET BT /F2 12 Tf 104 700 Td (Bold) Tj ET";
    try writePdf(io, path, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Contents 4 0 R /Resources << /Font << /F1 5 0 R /F2 6 0 R >> >> >>",
        std.fmt.comptimePrint("<< /Length {d} >> stream\n{s}\nendstream", .{ content.len, content }),
        "<< /Type /Font /Subtype /Type1 /BaseFont /Times-Italic /Encoding /WinAnsiEncoding >>",
        "<< /Type /Font /Subtype /Type1 /BaseFont /Times-Bold /Encoding /WinAnsiEncoding >>",
    });
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};
    const doc = try Document.open(alloc, io, path, null, &err_buf);
    defer doc.deinit();

    const line = doc.lineAt(alloc, 0, 80, 88) orelse return error.TestUnexpectedResult;
    defer line.deinit(alloc);
    try std.testing.expectEqualStrings("Lean Bold", line.text);
    try std.testing.expectEqual(.serif, line.family);
    try std.testing.expect(line.italic and !line.bold);
    _ = try doc.replaceText(0, line.band(), .{ .text = "Leaning Bolder", .origin = line.origin });

    // New letters in the style of the word they join
    const kept = doc.lineAt(alloc, 0, 80, 88) orelse return error.TestUnexpectedResult;
    defer kept.deinit(alloc);
    try std.testing.expectEqualStrings("Leaning Bolder", kept.text);
    const runs = doc.lineFonts(alloc, 0, kept) orelse return error.TestUnexpectedResult;
    defer Document.LineFont.deinitAll(runs, alloc);
    try std.testing.expectEqual(@as(usize, 2), runs.len);
    try std.testing.expect(runs[0].italic and !runs[0].bold);
    // "ing" italic, "Bolder" bold; the space between, the gap as found, in either
    try std.testing.expect(runs[1].start == 7 or runs[1].start == 8);
    try std.testing.expect(runs[1].bold and !runs[1].italic);

    // In another family, the standard font as italic as the text was
    _ = try doc.replaceText(0, kept.band(), .{ .text = "Leaning Bolder", .origin = kept.origin, .family = .sans });
    const sans = doc.lineAt(alloc, 0, 80, 88) orelse return error.TestUnexpectedResult;
    defer sans.deinit(alloc);
    try std.testing.expectEqual(.sans, sans.family);
    try std.testing.expect(sans.italic and !sans.bold);
    const sans_runs = doc.lineFonts(alloc, 0, sans) orelse return error.TestUnexpectedResult;
    defer Document.LineFont.deinitAll(sans_runs, alloc);
    // MuPDF's Helvetica-Oblique
    try std.testing.expectEqualStrings("NimbusSans-Italic", sans_runs[0].name);
}

/// Styles for each character of `text`: `look` from `from` to `to`, `rest` elsewhere
fn stylesFor(comptime text: []const u8, from: usize, to: usize, look: Document.CharStyle, rest: Document.CharStyle) [text.len]Document.CharStyle {
    var out: [text.len]Document.CharStyle = @splat(rest);
    for (from..to) |i| out[i] = look;
    return out;
}

/// A page with `content`, its fonts /F1 Times-Roman and /F2 Times-Italic
fn timesPdf(comptime name: []const u8, comptime content: []const u8) ![:0]const u8 {
    const path = tmpPath(name);
    try writePdf(std.testing.io, path, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Contents 4 0 R /Resources << /Font << /F1 5 0 R /F2 6 0 R >> >> >>",
        std.fmt.comptimePrint("<< /Length {d} >> stream\n{s}\nendstream", .{ content.len, content }),
        "<< /Type /Font /Subtype /Type1 /BaseFont /Times-Roman /Encoding /WinAnsiEncoding >>",
        "<< /Type /Font /Subtype /Type1 /BaseFont /Times-Italic /Encoding /WinAnsiEncoding >>",
    });
    return path;
}

/// The line at `x`, `y` on page 0 is `text`, on baseline `base`
fn expectLineAt(doc: *Document, x: f32, y: f32, text: []const u8, base: f32) !void {
    const alloc = std.testing.allocator;
    const line = doc.lineAt(alloc, 0, x, y) orelse return error.TestUnexpectedResult;
    defer line.deinit(alloc);
    try std.testing.expectEqualStrings(text, line.text);
    try std.testing.expectApproxEqAbs(base, line.origin.y, 0.01);
}

fn runsAt(doc: *Document, x: f32, y: f32) ![]Document.LineFont {
    const alloc = std.testing.allocator;
    const line = doc.lineAt(alloc, 0, x, y) orelse return error.TestUnexpectedResult;
    defer line.deinit(alloc);
    return doc.lineFonts(alloc, 0, line) orelse error.TestUnexpectedResult;
}

test "words are retyped in a font of another page, through its own object, missing letters from another font" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);
    const path = tmpPath("trapezist_retype_document_font_test.pdf");
    const page1 = "BT /F1 12 Tf 72 700 Td (Hello world) Tj ET";
    const page2 = "BT /F2 12 Tf 72 700 Td (Times page) Tj ET";
    try writePdf(io, path, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R 4 0 R] /Count 2 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Contents 5 0 R /Resources << /Font << /F1 7 0 R >> >> >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Contents 6 0 R /Resources << /Font << /F2 8 0 R >> >> >>",
        std.fmt.comptimePrint("<< /Length {d} >> stream\n{s}\nendstream", .{ page1.len, page1 }),
        std.fmt.comptimePrint("<< /Length {d} >> stream\n{s}\nendstream", .{ page2.len, page2 }),
        "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>",
        // Widths only for ASCII, as a subset has: no code for the euro sign
        "<< /Type /Font /Subtype /Type1 /BaseFont /Times-Roman /Encoding /WinAnsiEncoding /FirstChar 32 /LastChar 126 /Widths [" ++ comptime repeat("500 ", 95) ++ "] >>",
    });
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};
    const doc = try Document.open(alloc, io, path, null, &err_buf);
    defer doc.deinit();
    const fz = mupdf.context(doc.root_ctx);

    const listed = try doc.documentFonts(alloc, false);
    defer Document.DocumentFont.deinitAll(listed, alloc);
    try std.testing.expectEqual(@as(usize, 2), listed.len);
    try std.testing.expectEqual(@as(i32, 7), listed[0].id);
    try std.testing.expectEqualStrings("Helvetica", listed[0].family_name);
    try std.testing.expectEqual(@as(i32, 8), listed[1].id);
    try std.testing.expectEqualStrings("Times", listed[1].family_name);
    try std.testing.expect(listed[1].family == .serif and !listed[1].bold and !listed[1].italic);

    const line = doc.lineAt(alloc, 0, 80, 88) orelse return error.TestUnexpectedResult;
    defer line.deinit(alloc);
    {
        const runs = try runsAt(doc, 80, 88);
        defer Document.LineFont.deinitAll(runs, alloc);
        try std.testing.expectEqual(@as(i32, 7), runs[0].id);
        try std.testing.expectEqualStrings("Helvetica", runs[0].family_name);
    }
    // "world" in page 2's Times, through its object itself
    var styles: [11]Document.CharStyle = @splat(.{});
    for (6..11) |i| styles[i] = .{ .family = .{ .document = 8 } };
    _ = try doc.replaceText(0, line.band(), .{ .text = "Hello world", .origin = line.origin, .styles = &styles });
    try expectTextFonts(doc, &.{ 7, 8 });
    {
        const runs = try runsAt(doc, 80, 88);
        defer Document.LineFont.deinitAll(runs, alloc);
        try std.testing.expectEqual(@as(usize, 2), runs.len);
        try std.testing.expectEqual(@as(usize, 6), runs[1].start);
        try std.testing.expectEqual(@as(i32, 8), runs[1].id);
        try std.testing.expectEqualStrings("Times", runs[1].family_name);
    }

    // Bold, which the document hasn't, is its Times faked bold
    const bold = doc.lineAt(alloc, 0, 80, 88) orelse return error.TestUnexpectedResult;
    defer bold.deinit(alloc);
    for (6..11) |i| styles[i] = .{ .family = .{ .document = 8 }, .bold = true };
    _ = try doc.replaceText(0, bold.band(), .{ .text = "Hello world", .origin = bold.origin, .styles = &styles });
    try expectTextFonts(doc, &.{ 7, 8 });

    // A euro sign, which it has no code for, from a font of its own
    const again = doc.lineAt(alloc, 0, 80, 88) orelse return error.TestUnexpectedResult;
    defer again.deinit(alloc);
    const text = "Hello world \u{20AC}";
    var more: [13]Document.CharStyle = @splat(.{});
    for (6..13) |i| more[i] = .{ .family = .{ .document = 8 } };
    _ = try doc.replaceText(0, again.band(), .{ .text = text, .origin = again.origin, .styles = &more });
    const copied = (try doc.copySelection(alloc, 0, 0, 88, 612, 88, .flow)) orelse return error.TestUnexpectedResult;
    defer alloc.free(copied);
    try std.testing.expectEqualStrings(text, std.mem.trim(u8, copied, " \n"));
    const used = try textFonts(doc);
    try std.testing.expectEqual(@as(c_int, 3), mc.pdf_dict_len(fz, used));
    try std.testing.expectEqual(@as(c_int, 8), mc.pdf_to_num(fz, mc.pdf_dict_gets(fz, used, "TpzText1")));
}

test "a document's CFF font is rebuilt as OpenType, its glyphs drawn by the characters the PDF gives them" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);
    const path = tmpPath("trapezist_document_font_cff_test.pdf");
    const content = "BT /F1 12 Tf 72 700 Td (AB C) Tj ET";
    // MuPDF's own Times, a bare CFF program, embedded as a subset of it would be
    var cff_len: c_int = 0;
    const cff = mc.fz_lookup_base14_font(null, "Times-Roman", &cff_len) orelse return error.SkipZigTest;
    const stream = try std.fmt.allocPrint(alloc, "<< /Subtype /Type1C /Length {d} >> stream\n{s}\nendstream", .{ cff_len, cff[0..@intCast(cff_len)] });
    defer alloc.free(stream);
    // Widths for "A" to "C" and the space only: other codes it doesn't use
    try writePdf(io, path, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Contents 4 0 R /Resources << /Font << /F1 5 0 R >> >> >>",
        std.fmt.comptimePrint("<< /Length {d} >> stream\n{s}\nendstream", .{ content.len, content }),
        "<< /Type /Font /Subtype /Type1 /BaseFont /ABCDEF+NimbusRoman-Regular /Encoding /WinAnsiEncoding /FirstChar 32 /LastChar 67 /Widths [250 " ++ comptime repeat("0 ", 32) ++ "722 667 667] /FontDescriptor 6 0 R >>",
        "<< /Type /FontDescriptor /FontName /ABCDEF+NimbusRoman-Regular /Flags 32 /FontBBox [-168 -281 1000 924] /ItalicAngle 0 /Ascent 683 /Descent -217 /CapHeight 662 /StemV 84 /FontFile3 7 0 R >>",
        stream,
    });
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};
    const doc = try Document.open(alloc, io, path, null, &err_buf);
    defer doc.deinit();
    const fz = mupdf.context(doc.root_ctx);

    const listed = try doc.documentFonts(alloc, true);
    defer Document.DocumentFont.deinitAll(listed, alloc);
    try std.testing.expectEqual(@as(usize, 1), listed.len);
    try std.testing.expect(listed[0].has_file);
    const file = listed[0].file orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("OTTO", file[0..4]);
    const again = doc.documentFontFile(alloc, listed[0].id) orelse return error.TestUnexpectedResult;
    defer alloc.free(again);
    try std.testing.expectEqualSlices(u8, file, again);

    // Read back as any OpenType font, by FreeType
    const buf = try mupdf.call(fz, .fz_new_buffer_from_copied_data, .{ file.ptr, file.len }) orelse return error.TestUnexpectedResult;
    defer mc.fz_drop_buffer(fz, buf);
    const font = try mupdf.call(fz, .fz_new_font_from_buffer, .{ null, buf, @as(c_int, 0), @as(c_int, 1) }) orelse return error.TestUnexpectedResult;
    defer mc.fz_drop_font(fz, font);
    const original = try mupdf.call(fz, .fz_new_font_from_memory, .{ null, cff, cff_len, @as(c_int, 0), @as(c_int, 1) }) orelse return error.TestUnexpectedResult;
    defer mc.fz_drop_font(fz, original);
    for ("ABC") |ch| {
        const gid = try mupdf.call(fz, .fz_encode_character, .{ font, @as(c_int, ch) });
        try std.testing.expect(gid > 0);
        try std.testing.expect(try mupdf.hasOutline(fz, font, gid));
        // The same outline, to the unit
        const want = try mupdf.call(fz, .fz_bound_glyph, .{ original, try mupdf.call(fz, .fz_encode_character, .{ original, @as(c_int, ch) }), mc.fz_identity });
        const got = try mupdf.call(fz, .fz_bound_glyph, .{ font, gid, mc.fz_identity });
        inline for (.{ "x0", "y0", "x1", "y1" }) |side| try std.testing.expectApproxEqAbs(@field(want, side), @field(got, side), 0.002);
        // As wide as the PDF says
        const w: f32 = switch (ch) {
            'A' => 0.722,
            else => 0.667,
        };
        try std.testing.expectApproxEqAbs(w, try mupdf.call(fz, .fz_advance_glyph, .{ font, gid, @as(c_int, 0) }), 0.001);
    }
    try std.testing.expect(try mupdf.call(fz, .fz_encode_character, .{ font, @as(c_int, ' ') }) > 0);
    // Not one the PDF draws: left to fall back on
    try std.testing.expectEqual(@as(c_int, 0), try mupdf.call(fz, .fz_encode_character, .{ font, @as(c_int, 'a') }));
}

test "a document's font it doesn't embed has no program to show" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);
    const path = try timesPdf("trapezist_document_font_unembedded_test.pdf", "BT /F1 12 Tf 72 700 Td (Hello) Tj ET");
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};
    const doc = try Document.open(alloc, io, path, null, &err_buf);
    defer doc.deinit();
    const listed = try doc.documentFonts(alloc, true);
    defer Document.DocumentFont.deinitAll(listed, alloc);
    try std.testing.expect(listed.len > 0);
    for (listed) |f| try std.testing.expect(!f.has_file and f.file == null);
}

test "the document's fonts are grouped by family, in the order they come, a regular face first" {
    const font = struct {
        fn f(id: i32, family_name: [:0]const u8, family: Document.FreeTextFont, bold: bool, italic: bool) Document.DocumentFont {
            return .{ .id = id, .name = @constCast("PS"), .family_name = @constCast(family_name), .family = family, .bold = bold, .italic = italic, .has_file = false };
        }
    }.f;
    var fonts = [_]Document.DocumentFont{
        font(9, "Times", .serif, true, false),
        font(4, "Helvetica", .sans, false, false),
        font(7, "Times", .serif, false, false),
        font(12, "times", .serif, false, true),
        font(3, "Courier", .mono, false, false),
        font(5, "Optima", .sans, false, true),
        font(6, "Optima", .sans, true, false),
    };
    const families = try Document.DocumentFamily.group(std.testing.allocator, &fonts);
    defer std.testing.allocator.free(families);
    try std.testing.expectEqual(@as(usize, 4), families.len);
    const names = [_][]const u8{ "Times", "Helvetica", "Courier", "Optima" };
    const standard = [_]Document.FreeTextFont{ .serif, .sans, .mono, .sans };
    for (families, names, standard) |f, n, st| {
        try std.testing.expectEqualStrings(n, f.name);
        try std.testing.expectEqual(st, f.family);
    }
    // The regular face first, which text set in the family takes; else the first
    const ids = struct {
        fn of(f: Document.DocumentFamily) [3]i32 {
            var out: [3]i32 = @splat(0);
            for (f.faces, 0..) |face, i| out[i] = face.id;
            return out;
        }
    }.of;
    try std.testing.expectEqual([3]i32{ 7, 9, 12 }, ids(families[0]));
    try std.testing.expectEqual([3]i32{ 5, 6, 0 }, ids(families[3]));
}

test "the document's fonts are listed again after text is set in a new one, and after undo" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);
    const path = try timesPdf("trapezist_document_fonts_relisted_test.pdf", "BT /F1 12 Tf 72 700 Td (Hello) Tj ET");
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};
    const doc = try Document.open(alloc, io, path, null, &err_buf);
    defer doc.deinit();
    const listsHelvetica = struct {
        fn f(d: *Document) !bool {
            const listed = try d.documentFonts(std.testing.allocator, false);
            defer Document.DocumentFont.deinitAll(listed, std.testing.allocator);
            for (listed) |font| if (std.mem.eql(u8, font.family_name, "Helvetica")) return true;
            return false;
        }
    }.f;
    try std.testing.expect(!try listsHelvetica(doc));
    const line = doc.lineAt(alloc, 0, 80, 88) orelse return error.TestUnexpectedResult;
    defer line.deinit(alloc);
    _ = try doc.replaceText(0, line.band(), .{ .text = "Hello", .origin = line.origin, .family = .sans });
    try std.testing.expect(try listsHelvetica(doc));
    _ = try doc.undo();
    try std.testing.expect(!try listsHelvetica(doc));
}

/// The fonts of page 0's retyped text
fn textFonts(doc: *Document) !*mc.pdf_obj {
    const fz = mupdf.context(doc.root_ctx);
    const xobjects = try pageObj(doc, "Resources/XObject");
    for (0..@intCast(mc.pdf_dict_len(fz, xobjects))) |i| {
        const f = try mupdf.getPath(fz, mc.pdf_dict_get_val(fz, xobjects, @intCast(i)), "Resources/Font") orelse continue;
        if (mc.pdf_dict_gets(fz, f, "TpzText0") != null) return f;
    }
    return error.TestUnexpectedResult;
}

/// That page 0's retyped text is drawn in font objects `nums`, in order
fn expectTextFonts(doc: *Document, nums: []const c_int) !void {
    const fz = mupdf.context(doc.root_ctx);
    const used = try textFonts(doc);
    try std.testing.expectEqual(@as(c_int, @intCast(nums.len)), mc.pdf_dict_len(fz, used));
    for (nums, 0..) |n, i| try std.testing.expectEqual(n, mc.pdf_to_num(fz, mc.pdf_dict_get_val(fz, used, @intCast(i))));
}

test "selected words are retyped bold, italic, in another family or size, coloured, decorated" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);
    const path = try timesPdf("trapezist_retype_styles_test.pdf", "BT /F1 12 Tf 72 700 Td (Plain words) Tj ET BT /F2 12 Tf 132 700 Td (Slanted) Tj ET");
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};
    const doc = try Document.open(alloc, io, path, null, &err_buf);
    defer doc.deinit();

    const line = doc.lineAt(alloc, 0, 80, 88) orelse return error.TestUnexpectedResult;
    defer line.deinit(alloc);
    try std.testing.expectEqualStrings("Plain words Slanted", line.text);
    const before = try runsAt(doc, 80, 88);
    defer Document.LineFont.deinitAll(before, alloc);
    try std.testing.expectEqual(@as(usize, 2), before.len);

    // "words" bold, "Slanted" upright, typed "very " into the bold words bold too
    const text = "Plain very words Slanted";
    var styles = stylesFor(text, 6, 16, .{ .bold = true }, .{});
    for (16..text.len) |i| styles[i] = .{ .italic = false };
    _ = try doc.replaceText(0, line.band(), .{ .text = text, .origin = line.origin, .styles = &styles });
    {
        const runs = try runsAt(doc, 80, 88);
        defer Document.LineFont.deinitAll(runs, alloc);
        try std.testing.expectEqual(@as(usize, 3), runs.len);
        // The rest in the line's own Times-Roman, the italic one's too
        try std.testing.expectEqualStrings(before[0].name, runs[0].name);
        try std.testing.expect(!runs[0].bold and !runs[0].italic);
        try std.testing.expectEqual(@as(usize, 6), runs[1].start);
        try std.testing.expect(runs[1].bold and !runs[1].italic and runs[1].family == .serif);
        try std.testing.expectEqualStrings(before[0].name, runs[2].name);
    }

    // "very" in mono and larger, "words" underlined and red, "Slanted" struck through on yellow
    const bold = doc.lineAt(alloc, 0, 80, 88) orelse return error.TestUnexpectedResult;
    defer bold.deinit(alloc);
    styles = stylesFor(text, 6, 10, .{ .family = .{ .standard = .mono }, .size = 16 }, .{});
    for (11..16) |i| styles[i] = .{ .underline = true, .color = .{ 1, 0, 0 } };
    for (17..text.len) |i| styles[i] = .{ .strikethrough = true, .highlight = @as(?[3]f32, .{ 1, 1, 0 }) };
    _ = try doc.replaceText(0, bold.band(), .{ .text = text, .origin = bold.origin, .styles = &styles });
    {
        const runs = try runsAt(doc, 80, 88);
        defer Document.LineFont.deinitAll(runs, alloc);
        var mono = false;
        var underlined: ?usize = null;
        var struck: ?usize = null;
        for (runs) |r| {
            if (r.family == .mono) {
                mono = true;
                try std.testing.expectEqual(@as(f32, 16), r.size);
                try std.testing.expect(r.bold);
            }
            if (r.underline) {
                underlined = r.start;
                try std.testing.expectEqual([3]f32{ 1, 0, 0 }, r.color);
                try std.testing.expect(r.bold);
            }
            if (r.strikethrough) {
                struck = r.start;
                try std.testing.expect(r.highlight != null);
            }
        }
        try std.testing.expect(mono);
        try std.testing.expectEqual(@as(?usize, 11), underlined);
        try std.testing.expectEqual(@as(?usize, 17), struck);
    }

    // Kept as they are when retyped without styles; gone when asked
    const marked = doc.lineAt(alloc, 0, 80, 88) orelse return error.TestUnexpectedResult;
    defer marked.deinit(alloc);
    const longer = "Plain very words Slanted!";
    _ = try doc.replaceText(0, marked.band(), .{ .text = longer, .origin = marked.origin });
    const again = doc.lineAt(alloc, 0, 80, 88) orelse return error.TestUnexpectedResult;
    defer again.deinit(alloc);
    {
        const runs = try runsAt(doc, 80, 88);
        defer Document.LineFont.deinitAll(runs, alloc);
        var underlined = false;
        var struck = false;
        for (runs) |r| {
            underlined = underlined or r.underline;
            struck = struck or (r.strikethrough and r.highlight != null);
        }
        try std.testing.expect(underlined and struck);
    }
    const plain = stylesFor(longer, 0, 0, .{}, .{ .bold = false, .underline = false, .strikethrough = false, .highlight = @as(?[3]f32, null) });
    _ = try doc.replaceText(0, again.band(), .{ .text = longer, .origin = again.origin, .styles = &plain });
    {
        const runs = try runsAt(doc, 80, 88);
        defer Document.LineFont.deinitAll(runs, alloc);
        for (runs) |r| try std.testing.expect(!r.underline and !r.strikethrough and !r.bold and r.highlight == null);
    }
}

test "retyped text aligned, spaced, and listed with a hanging indent" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);
    const path = try timesPdf("trapezist_retype_layout_test.pdf", "BT /F1 12 Tf 72 700 Td (A short line) Tj ET");
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};
    const doc = try Document.open(alloc, io, path, null, &err_buf);
    defer doc.deinit();

    const line = doc.lineAt(alloc, 0, 80, 88) orelse return error.TestUnexpectedResult;
    defer line.deinit(alloc);
    // Right-aligned within a box wider than the line
    var band = line.band();
    band.x1 = 400;
    _ = try doc.replaceText(0, band, .{ .text = "A short line", .origin = line.origin, .alignment = .right });
    const right = doc.lineAt(alloc, 0, 390, 88) orelse return error.TestUnexpectedResult;
    defer right.deinit(alloc);
    try std.testing.expect(right.rect.x1 > 395 and right.rect.x1 < 401);

    // Items wrapped within a paragraph's bounds, each line after an item's first under its
    // text; growing with nothing under them, they fit
    try std.testing.expectEqual(.fits, try doc.replaceText(0, right.band(), .{
        .text = "\u{2022} one two three four five six seven\n\u{2022} eight",
        .origin = line.origin,
        .wrap = .{ .left = 72, .right = 160, .pitch = 14, .alignment = .left },
        .spacing = 2,
    }));
    const first = doc.lineAt(alloc, 0, 74, 88) orelse return error.TestUnexpectedResult;
    defer first.deinit(alloc);
    const wrapped = doc.lineAt(alloc, 0, 100, 112) orelse return error.TestUnexpectedResult;
    defer wrapped.deinit(alloc);
    // The bullet at the origin; the wrapped line where the item's text starts, past it
    try std.testing.expectApproxEqAbs(@as(f32, 72), first.origin.x, 0.5);
    try std.testing.expect(wrapped.origin.x > 76 and wrapped.origin.x < 84);
    // Lines two ems of 12 points apart
    try std.testing.expectApproxEqAbs(@as(f32, 24), wrapped.origin.y - first.origin.y, 0.5);

    // Read back as items, one paragraph each, at the usual spacing
    _ = try doc.replaceText(0, first.band(), .{
        .text = "\u{2022} one two three four five six seven\n\u{2022} eight",
        .origin = first.origin,
        .wrap = .{ .left = 72, .right = 160, .pitch = 14, .alignment = .left },
    });
    const items = doc.paragraphAt(alloc, 0, 74, 88) orelse return error.TestUnexpectedResult;
    defer items.deinit(alloc);
    try std.testing.expectEqualStrings("\u{2022} one two three four five six seven\n\u{2022} eight", items.text);
}

test "selected words are retyped in an installed family, where there are any" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);
    const families = @import("../installed_fonts.zig").families(io);
    // Without the font folders of a desktop, nothing to set it in
    const family = for (families) |f| {
        if (f.faces.len > 0 and std.mem.findScalar(u8, f.name, '?') == null) break f;
    } else return;
    const path = try timesPdf("trapezist_retype_installed_test.pdf", "BT /F1 12 Tf 72 700 Td (Set in another) Tj ET");
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};
    const doc = try Document.open(alloc, io, path, null, &err_buf);
    defer doc.deinit();
    const line = doc.lineAt(alloc, 0, 80, 88) orelse return error.TestUnexpectedResult;
    defer line.deinit(alloc);
    const text = "Set in another";
    const styles = stylesFor(text, 7, text.len, .{ .family = .{ .named = family.name } }, .{});
    _ = try doc.replaceText(0, line.band(), .{ .text = text, .origin = line.origin, .styles = &styles });
    const runs = try runsAt(doc, 80, 88);
    defer Document.LineFont.deinitAll(runs, alloc);
    try std.testing.expectEqual(@as(usize, 2), runs.len);
    try std.testing.expectEqual(@as(usize, 7), runs[1].start);
    try std.testing.expect(std.ascii.eqlIgnoreCase(family.name, runs[1].family_name));
}

test "a font MuPDF can't reduce to the glyphs used is told apart, with its size" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // Noto Sans CJK JP (SIL Open Font License) cut to A to z, still CID-keyed CFF, which
    // MuPDF 1.28 subsets for some letters, such as n, but not others, such as A
    const cid_keyed = @embedFile("cid-keyed.otf");
    try tmp.dir.writeFile(io, .{ .sub_path = "cid-keyed.otf", .data = cid_keyed });
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir = path_buf[0..try tmp.dir.realPath(io, &path_buf)];
    const font_path = try std.fmt.allocPrintSentinel(alloc, "{s}/cid-keyed.otf", .{dir}, 0);
    defer alloc.free(font_path);
    const face: @import("../installed_fonts.zig").FaceKey = .{ .path = font_path.ptr, .index = 0 };

    const path = try timesPdf("trapezist_whole_font_test.pdf", "BT /F1 12 Tf 72 700 Td (Hello) Tj ET");
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};
    const doc = try Document.open(alloc, io, path, null, &err_buf);
    defer doc.deinit();
    try std.testing.expectEqual(@as(?usize, null), doc.faceWholeSize(face, &.{ 'n', ' ' }));
    try std.testing.expectEqual(@as(?usize, cid_keyed.len), doc.faceWholeSize(face, &.{ 'A', 'h' }));
    // Nothing it draws
    try std.testing.expectEqual(@as(?usize, null), doc.faceWholeSize(face, &.{ ' ', 0x65E5 }));
}

test "of two objects of one font, the one giving its letters widths is retyped in" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);

    const path = tmpPath("trapezist_retype_split_font_test.pdf");
    // /F1 is Helvetica with widths for figures only, as pdfTeX splits a font; the line is
    // in /F2, all of Helvetica
    const content = "BT /F1 12 Tf 72 600 Td (2024) Tj ET BT /F2 12 Tf 72 700 Td (Hello there) Tj ET";
    try writePdf(io, path, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Contents 4 0 R /Resources << /Font << /F1 5 0 R /F2 6 0 R >> >> >>",
        std.fmt.comptimePrint("<< /Length {d} >> stream\n{s}\nendstream", .{ content.len, content }),
        "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding /FirstChar 32 /LastChar 122 /Widths [0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 556 556 556 556 556 556 556 556 556 556 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0] >>",
        "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>",
    });
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};
    const doc = try Document.open(alloc, io, path, null, &err_buf);
    defer doc.deinit();

    const line = doc.lineAt(alloc, 0, 80, 88) orelse return error.TestUnexpectedResult;
    defer line.deinit(alloc);
    _ = try doc.replaceText(0, line.band(), .{ .text = "Hello over there", .origin = line.origin });
    // Spaced by the font's widths, so read back without spaces between letters
    const again = doc.lineAt(alloc, 0, 80, 88) orelse return error.TestUnexpectedResult;
    defer again.deinit(alloc);
    try std.testing.expectEqualStrings("Hello over there", again.text);
    const fz = mupdf.context(doc.root_ctx);
    try std.testing.expectEqual(@as(c_int, 6), mc.pdf_to_num(fz, try pageObj(doc, "Resources/XObject/TpzMark1/Resources/Font/TpzText0")));
}

test "LaTeX's abbreviated serif font names are taken for serif" {
    const fz = mc.fz_new_context(null, null, mc.FZ_STORE_UNLIMITED) orelse return error.OutOfMemory;
    defer mc.fz_drop_context(fz);
    var len: c_int = 0;
    const data = mc.fz_lookup_base14_font(fz, "Helvetica", &len) orelse return error.TestUnexpectedResult;
    const buf = mc.fz_new_buffer_from_shared_data(fz, data, @intCast(len));
    defer mc.fz_drop_buffer(fz, buf);
    for ([_][*:0]const u8{ "RVLTKO+NimbusRomNo9L-Regu", "ABCDEF+CMR10" }) |font_name| {
        const font = mc.fz_new_font_from_buffer(fz, font_name, buf, 0, 0) orelse return error.TestUnexpectedResult;
        defer mc.fz_drop_font(fz, font);
        try std.testing.expectEqual(.serif, mupdf.Base14.Style.of(fz, font, null).family);
    }
}

test "a letter typed within a ligature breaks it up, each letter as wide as its own glyph" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);

    const path = tmpPath("trapezist_retype_ligature_test.pdf");
    // Helvetica 12 pt, its "A" standing for an "ff" ligature: "o", "ff", "i"
    const cmap = "/CIDInit /ProcSet findresource begin 12 dict begin begincmap /CMapName /Lig def 1 begincodespacerange <00> <FF> endcodespacerange " ++
        "2 beginbfrange <20> <40> <0020> <42> <7E> <0042> endbfrange 1 beginbfchar <41> <00660066> endbfchar endcmap CMapName currentdict /CMap defineresource pop end end";
    const content = "BT /F1 12 Tf 72 700 Td (oAi) Tj ET";
    try writePdf(io, path, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Contents 4 0 R /Resources << /Font << /F1 5 0 R >> >> >>",
        std.fmt.comptimePrint("<< /Length {d} >> stream\n{s}\nendstream", .{ content.len, content }),
        "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding /ToUnicode 6 0 R >>",
        std.fmt.comptimePrint("<< /Length {d} >> stream\n{s}\nendstream", .{ cmap.len, cmap }),
    });
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};
    const doc = try Document.open(alloc, io, path, null, &err_buf);
    defer doc.deinit();

    const line = doc.lineAt(alloc, 0, 74, 88) orelse return error.TestUnexpectedResult;
    defer line.deinit(alloc);
    try std.testing.expectEqualStrings("offi", line.text);
    _ = try doc.replaceText(0, line.band(), .{ .text = "ofXfi", .origin = line.origin });
    const again = doc.lineAt(alloc, 0, 74, 88) orelse return error.TestUnexpectedResult;
    defer again.deinit(alloc);
    try std.testing.expectEqualStrings("ofXfi", again.text);
    // o, f, X, f and i in Helvetica's widths: 6.672 + 3.336 + 8.004 + 3.336 + 2.664,
    // not the first "f" as wide as the ligature, Helvetica's "A"
    try std.testing.expectApproxEqAbs(@as(f32, 72 + 24.012), again.rect.x1, 1);
}

test "a ligature of three letters, kept whole, is drawn once in its own glyph" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);

    const path = tmpPath("trapezist_retype_ffi_test.pdf");
    // Helvetica 12 pt, its "A" standing for an "ffi" ligature: "co", "ffi", "ce"
    const cmap = "/CIDInit /ProcSet findresource begin 12 dict begin begincmap /CMapName /Lig def 1 begincodespacerange <00> <FF> endcodespacerange " ++
        "2 beginbfrange <20> <40> <0020> <42> <7E> <0042> endbfrange 1 beginbfchar <41> <006600660069> endbfchar endcmap CMapName currentdict /CMap defineresource pop end end";
    const content = "BT /F1 12 Tf 72 700 Td (coAce) Tj ET";
    try writePdf(io, path, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Contents 4 0 R /Resources << /Font << /F1 5 0 R >> >> >>",
        std.fmt.comptimePrint("<< /Length {d} >> stream\n{s}\nendstream", .{ content.len, content }),
        "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding /ToUnicode 6 0 R >>",
        std.fmt.comptimePrint("<< /Length {d} >> stream\n{s}\nendstream", .{ cmap.len, cmap }),
    });
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};
    const doc = try Document.open(alloc, io, path, null, &err_buf);
    defer doc.deinit();

    const line = doc.lineAt(alloc, 0, 74, 88) orelse return error.TestUnexpectedResult;
    defer line.deinit(alloc);
    try std.testing.expectEqualStrings("coffice", line.text);
    _ = try doc.replaceText(0, line.band(), .{ .text = "Coffice", .origin = line.origin });
    const again = doc.lineAt(alloc, 0, 74, 88) orelse return error.TestUnexpectedResult;
    defer again.deinit(alloc);
    try std.testing.expectEqualStrings("Coffice", again.text);
    // C, o, the ligature as Helvetica's "A", c and e: 8.664 + 6.672 + 8.004 + 6 + 6.672
    try std.testing.expectApproxEqAbs(@as(f32, 72 + 36.012), again.rect.x1, 1);
}

test "a paragraph is found with how it wraps, and retyped wrapping the same way" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);

    const path = tmpPath("trapezist_paragraph_test.pdf");
    // A ragged 10 pt paragraph on baselines 12 pt apart, its last word hyphenated over a
    // line, and another paragraph well below
    const content =
        "BT /F1 10 Tf 12 TL 72 700 Td (The quick brown fox jumps over) Tj T* (the lazy dog, and then it runs) Tj T* (away into the wood-) Tj T* (land.) Tj ET " ++
        "BT /F1 10 Tf 72 620 Td (Another paragraph.) Tj ET";
    try writePdf(io, path, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Contents 4 0 R /Resources << /Font << /F1 5 0 R >> >> >>",
        std.fmt.comptimePrint("<< /Length {d} >> stream\n{s}\nendstream", .{ content.len, content }),
        "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>",
    });
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};
    const doc = try Document.open(alloc, io, path, null, &err_buf);
    defer doc.deinit();

    // Baselines at y = 92, 104, 116 and 128 in MuPDF page space; clicked on the second
    const para = doc.paragraphAt(alloc, 0, 80, 102) orelse return error.TestUnexpectedResult;
    defer para.deinit(alloc);
    try std.testing.expectEqualStrings("The quick brown fox jumps over the lazy dog, and then it runs away into the woodland.", para.text);
    try std.testing.expectApproxEqAbs(@as(f32, 92), para.origin.y, 0.5);
    try std.testing.expectApproxEqAbs(@as(f32, 128), para.last_y, 0.5);
    const wrap = para.wrap orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(Document.Wrap.Alignment.left, wrap.alignment);
    try std.testing.expectApproxEqAbs(@as(f32, 12), wrap.pitch, 0.1);
    try std.testing.expectApproxEqAbs(@as(f32, 72), wrap.left, 0.5);
    // The runs' fonts index the joined text
    const runs = doc.lineFonts(alloc, 0, para) orelse return error.TestUnexpectedResult;
    defer Document.LineFont.deinitAll(runs, alloc);
    try std.testing.expectEqual(@as(usize, 1), runs.len);
    try std.testing.expectEqual(@as(usize, 0), runs[0].start);
    // A line alone is still found alone
    const line = doc.lineAt(alloc, 0, 80, 102) orelse return error.TestUnexpectedResult;
    defer line.deinit(alloc);
    try std.testing.expectEqualStrings("the lazy dog, and then it runs", line.text);

    // Longer, it takes another line, each within the paragraph's width
    const longer = "The quick brown fox jumps over the lazy dog, and then it runs far, far away, over the hills and through the fields, into the deep and dark woodland.";
    try std.testing.expectEqual(.fits, try doc.replaceText(0, para.band(), .{ .text = longer, .origin = para.origin, .wrap = wrap }));
    const again = doc.paragraphAt(alloc, 0, 80, 92) orelse return error.TestUnexpectedResult;
    defer again.deinit(alloc);
    try std.testing.expectEqualStrings(longer, again.text);
    try std.testing.expectApproxEqAbs(para.origin.x, again.origin.x, 0.01);
    try std.testing.expectApproxEqAbs(para.origin.y, again.origin.y, 0.01);
    try std.testing.expect(again.last_y > para.last_y + 6);
    try std.testing.expect(again.rect.x1 <= wrap.right + 0.5);
    const after = again.wrap orelse return error.TestUnexpectedResult;
    try std.testing.expectApproxEqAbs(wrap.pitch, after.pitch, 0.01);
    // The next paragraph is pushed down as far, as it was
    const next = doc.lineAt(alloc, 0, 80, 170 + again.last_y - para.last_y) orelse return error.TestUnexpectedResult;
    defer next.deinit(alloc);
    try std.testing.expectEqualStrings("Another paragraph.", next.text);
    try std.testing.expectApproxEqAbs(172 + again.last_y - para.last_y, next.origin.y, 0.01);
}

test "a justified paragraph is retyped justified, its last line flush left" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);

    const path = tmpPath("trapezist_paragraph_justify_test.pdf");
    // Courier 10 pt, 6 pt a character: lines from x 72 to 156, the last shorter
    const content = "BT /F1 10 Tf 72 700 Td (aaaa bbbb cccc) Tj 0 -12 Td (dddd eeee ffff) Tj 0 -12 Td (gggg hhhh iiii) Tj 0 -12 Td (jj) Tj ET";
    try writePdf(io, path, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Contents 4 0 R /Resources << /Font << /F1 5 0 R >> >> >>",
        std.fmt.comptimePrint("<< /Length {d} >> stream\n{s}\nendstream", .{ content.len, content }),
        "<< /Type /Font /Subtype /Type1 /BaseFont /Courier /Encoding /WinAnsiEncoding >>",
    });
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};
    const doc = try Document.open(alloc, io, path, null, &err_buf);
    defer doc.deinit();

    const para = doc.paragraphAt(alloc, 0, 80, 90) orelse return error.TestUnexpectedResult;
    defer para.deinit(alloc);
    const wrap = para.wrap orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(Document.Wrap.Alignment.justify, wrap.alignment);
    try std.testing.expectApproxEqAbs(@as(f32, 156), wrap.right, 0.5);

    // Shorter by a word, each line but the last still reaches the right edge
    const text = "aaaa cccc dddd eeee ffff gggg hhhh iiii jj";
    _ = try doc.replaceText(0, para.band(), .{ .text = text, .origin = para.origin, .wrap = wrap });
    const again = doc.paragraphAt(alloc, 0, 80, 90) orelse return error.TestUnexpectedResult;
    defer again.deinit(alloc);
    try std.testing.expectEqualStrings(text, again.text);
    const after = again.wrap orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(Document.Wrap.Alignment.justify, after.alignment);
    try std.testing.expectApproxEqAbs(wrap.right, after.right, 0.5);
    // "jj" moved up a line: three now
    try std.testing.expectApproxEqAbs(para.origin.y + 2 * wrap.pitch, again.last_y, 0.5);
}

test "a paragraph that grows pushes the text under it down, as one undo step" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);
    // Times 10 pt on baselines 12 pt apart, at y = 92, 104 and 116 in MuPDF page space;
    // under it a paragraph in italics at 152 and 164, and a line at 192
    const path = try timesPdf("trapezist_paragraph_push_test.pdf", "BT /F1 10 Tf 12 TL 72 700 Td (The quick brown fox jumps over the) Tj T* (lazy dog, and then it runs away) Tj T* (into the woodland.) Tj ET " ++
        "BT /F2 10 Tf 12 TL 72 640 Td (Another paragraph, in italics,) Tj T* (follows it.) Tj ET " ++
        "BT /F1 10 Tf 72 600 Td (A last line.) Tj ET 72 598 46 0.5 re f");
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};
    const doc = try Document.open(alloc, io, path, null, &err_buf);
    defer doc.deinit();
    // A highlight over the paragraph under it
    const marked = try doc.addTextMarkup(0, .highlight, &.{.{ .x0 = 72, .y0 = 144, .x1 = 150, .y1 = 155 }}, .{ 1, 1, 0 });

    const highlighted = (doc.findAnnot(.{ .page_index = 0, .obj_num = marked }) orelse return error.TestUnexpectedResult).rect;

    const para = doc.paragraphAt(alloc, 0, 80, 90) orelse return error.TestUnexpectedResult;
    defer para.deinit(alloc);
    const wrap = para.wrap orelse return error.TestUnexpectedResult;
    const longer = "The quick brown fox jumps over the lazy dog, and then it runs far, far away, over the hills and through the fields, past the river and the old mill, into the woodland.";
    try std.testing.expectEqual(.fits, try doc.replaceText(0, para.band(), .{ .text = longer, .origin = para.origin, .wrap = wrap }));
    const grown = doc.paragraphAt(alloc, 0, 80, 90) orelse return error.TestUnexpectedResult;
    defer grown.deinit(alloc);
    try std.testing.expectEqualStrings(longer, grown.text);
    // Two lines more
    try std.testing.expectApproxEqAbs(para.last_y + 2 * wrap.pitch, grown.last_y, 0.5);

    // The text under it two lines lower, as it was
    const Under = struct {
        fn check(d: *Document, push: f32) !void {
            const a = std.testing.allocator;
            const next = d.paragraphAt(a, 0, 80, 150 + push) orelse return error.TestUnexpectedResult;
            defer next.deinit(a);
            try std.testing.expectEqualStrings("Another paragraph, in italics, follows it.", next.text);
            try std.testing.expectApproxEqAbs(@as(f32, 72), next.origin.x, 0.01);
            try std.testing.expectApproxEqAbs(152 + push, next.origin.y, 0.01);
            try std.testing.expectApproxEqAbs(164 + push, next.last_y, 0.01);
            try std.testing.expect(next.italic and next.family == .serif);
            try std.testing.expectApproxEqAbs(@as(f32, 10), next.size, 0.01);
            const last = d.lineAt(a, 0, 80, 190 + push) orelse return error.TestUnexpectedResult;
            defer last.deinit(a);
            try std.testing.expectEqualStrings("A last line.", last.text);
            try std.testing.expectApproxEqAbs(192 + push, last.origin.y, 0.01);
            try std.testing.expect(!last.italic and last.family == .serif);
            // Underlined still
            const runs = d.lineFonts(a, 0, last) orelse return error.TestUnexpectedResult;
            defer Document.LineFont.deinitAll(runs, a);
            try std.testing.expect(runs[0].underline);
        }
    };
    try Under.check(doc, 2 * wrap.pitch);
    // Clear of the paragraph
    try std.testing.expect(doc.lineAt(alloc, 0, 80, 150) == null);
    // The highlight on it moved with it
    const highlight = doc.findAnnot(.{ .page_index = 0, .obj_num = marked }) orelse return error.TestUnexpectedResult;
    try std.testing.expectApproxEqAbs(highlighted.y0 + 2 * wrap.pitch, highlight.rect.y0, 0.01);

    // Undone and redone in one step
    _ = try doc.undo();
    try Under.check(doc, 0);
    _ = try doc.redo();
    try Under.check(doc, 2 * wrap.pitch);

    // Edited again, the text pushed down is kept, and stays
    const again = doc.paragraphAt(alloc, 0, 80, 90) orelse return error.TestUnexpectedResult;
    defer again.deinit(alloc);
    try std.testing.expectEqualStrings(longer, again.text);
    const shorter = "The quick brown fox jumps over the lazy dog.";
    try std.testing.expectEqual(.fits, try doc.replaceText(0, again.band(), .{ .text = shorter, .origin = again.origin, .wrap = again.wrap }));
    try Under.check(doc, 2 * wrap.pitch);
}

test "text pushed past the page's bottom margin overflows, kept on the page" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);
    // A paragraph at the top, at y = 92 and 104, the page's text from about 83 down; the
    // last line as low as the bottom margin as wide lets
    const path = try timesPdf("trapezist_paragraph_overflow_test.pdf", "BT /F1 10 Tf 12 TL 72 700 Td (The quick brown fox jumps over the) Tj T* (lazy dog, and then it runs away.) Tj ET " ++
        "BT /F1 10 Tf 72 90 Td (A last line, at the bottom.) Tj ET");
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};
    const doc = try Document.open(alloc, io, path, null, &err_buf);
    defer doc.deinit();

    const para = doc.paragraphAt(alloc, 0, 80, 90) orelse return error.TestUnexpectedResult;
    defer para.deinit(alloc);
    const longer = "The quick brown fox jumps over the lazy dog, and then it runs far, far away, over the hills and through the fields, into the woodland.";
    try std.testing.expectEqual(.overflows, try doc.replaceText(0, para.band(), .{ .text = longer, .origin = para.origin, .wrap = para.wrap }));
    // Still there, moved as far as it could
    const last = doc.lineAt(alloc, 0, 80, 700) orelse return error.TestUnexpectedResult;
    defer last.deinit(alloc);
    try std.testing.expectEqualStrings("A last line, at the bottom.", last.text);
    try std.testing.expect(last.origin.y >= 702 - 0.01 and last.origin.y < 712);
}

test "a paragraph that grows on a page starting low pushes the text under it down to its footer" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);
    // As a chapter's first page: its text from y = 200 in MuPDF page space, so its top
    // margin is wider than its bottom one; a paragraph at 650 and 662, its first line
    // indented, an item under it at 674 and 686, its text hanging, as low as the page's
    // text goes; and its number at 740 under them, in the footer
    const path = try timesPdf("trapezist_paragraph_footer_test.pdf", "BT /F1 24 Tf 72 592 Td (Chapter 5) Tj ET " ++
        "BT /F1 10 Tf 87 142 Td (The quick brown fox jumps over the) Tj -15 -12 Td (lazy dog, and then it runs away, far away.) Tj ET " ++
        "BT /F1 10 Tf 82 118 Td (\\227 An item under it, with) Tj 16 -12 Td (its text hanging.) Tj ET " ++
        "BT /F1 10 Tf 150 52 Td (55) Tj ET");
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};
    const doc = try Document.open(alloc, io, path, null, &err_buf);
    defer doc.deinit();

    const para = doc.paragraphAt(alloc, 0, 100, 660) orelse return error.TestUnexpectedResult;
    defer para.deinit(alloc);
    const wrap = para.wrap orelse return error.TestUnexpectedResult;
    const longer = "The quick brown fox jumps over the lazy dog, and then it runs away, far away into the woodland.";
    try std.testing.expectEqual(.fits, try doc.replaceText(0, para.band(), .{ .text = longer, .origin = para.origin, .wrap = wrap }));
    const grown = doc.paragraphAt(alloc, 0, 100, 660) orelse return error.TestUnexpectedResult;
    defer grown.deinit(alloc);
    try std.testing.expectApproxEqAbs(para.last_y + wrap.pitch, grown.last_y, 0.5);
    // The item a line lower, into the bottom margin; the footer and the heading stay
    try expectLineAt(doc, 100, 672 + wrap.pitch, "\u{2014} An item under it, with", 674 + wrap.pitch);
    try expectLineAt(doc, 100, 684 + wrap.pitch, "its text hanging.", 686 + wrap.pitch);
    try expectLineAt(doc, 155, 738, "55", 740);
    try expectLineAt(doc, 100, 195, "Chapter 5", 200);
}

test "a paragraph that grows in one column pushes down only that column" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);
    // Two columns, from x = 72 and 320: on the left a paragraph at y = 92 and 104, and a
    // line at 140; on the right lines at 92, 104, 116 and 140; under both a line across
    const path = try timesPdf("trapezist_paragraph_columns_test.pdf", "BT /F1 10 Tf 12 TL 72 700 Td (The quick brown fox jumps) Tj T* (over the lazy dog.) Tj ET " ++
        "BT /F1 10 Tf 72 652 Td (Left, under it.) Tj ET " ++
        "BT /F1 10 Tf 12 TL 320 700 Td (The right column has) Tj T* (lines of its own, which) Tj T* (stay where they are.) Tj ET " ++
        "BT /F1 10 Tf 320 652 Td (Right, lower.) Tj ET " ++
        "BT /F1 10 Tf 72 560 Td (A footnote reaching across both columns, under them all, as a rule.) Tj ET");
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};
    const doc = try Document.open(alloc, io, path, null, &err_buf);
    defer doc.deinit();

    const para = doc.paragraphAt(alloc, 0, 80, 90) orelse return error.TestUnexpectedResult;
    defer para.deinit(alloc);
    const wrap = para.wrap orelse return error.TestUnexpectedResult;
    try std.testing.expect(wrap.right < 300);
    const longer = "The quick brown fox jumps over the lazy dog, and the cat.";
    try std.testing.expectEqual(.fits, try doc.replaceText(0, para.band(), .{ .text = longer, .origin = para.origin, .wrap = wrap }));
    const grown = doc.paragraphAt(alloc, 0, 80, 90) orelse return error.TestUnexpectedResult;
    defer grown.deinit(alloc);
    const push = grown.last_y - para.last_y;
    try std.testing.expect(push > 6);
    // The left column's line pushed down; the right column's, and the line across, not
    try expectLineAt(doc, 80, 138 + push, "Left, under it.", 140 + push);
    try expectLineAt(doc, 330, 114, "stay where they are.", 116);
    try expectLineAt(doc, 330, 138, "Right, lower.", 140);
    try expectLineAt(doc, 80, 230, "A footnote reaching across both columns, under them all, as a rule.", 232);
}

/// The object at `path` from page 0's dictionary
fn pageObj(doc: *Document, path: [*:0]const u8) !*mc.pdf_obj {
    return pageObjAt(doc, 0, path);
}

/// The object at `path` from page `index`'s dictionary, without loading the page
fn pageObjAt(doc: *Document, index: usize, path: [*:0]const u8) !*mc.pdf_obj {
    const fz = mupdf.context(doc.root_ctx);
    const pdf = mc.pdf_specifics(fz, doc.doc.fz) orelse return error.NotPdf;
    const page = try mupdf.call(fz, .pdf_lookup_page_obj, .{ pdf, @as(c_int, @intCast(index)) });
    return try mupdf.getPath(fz, page, path) orelse error.TestUnexpectedResult;
}

test "a line in an embedded subset is retyped in it, with only missing letters from another font" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);

    // MuPDF embeds the font it draws watermarks in; the copy keeps only the glyphs used
    const src_path = tmpPath("trapezist_retype_subset_src.pdf");
    const marked_path = tmpPath("trapezist_retype_subset_marked.pdf");
    const path = tmpPath("trapezist_retype_subset.pdf");
    try writeBlankPdf(io, src_path, 1);
    defer std.Io.Dir.deleteFileAbsolute(io, src_path) catch {};
    defer std.Io.Dir.deleteFileAbsolute(io, marked_path) catch {};
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};
    {
        const doc = try Document.open(alloc, io, src_path, null, &err_buf);
        defer doc.deinit();
        try doc.addWatermark(&.{0}, "Thursday", .{ .size = 40, .rgb = .{ 0, 0, 0 }, .opacity = 1, .place = .center });
        // Not over the file it has open, which Windows doesn't allow
        try doc.save(marked_path, false);
        try doc.rewrite(marked_path, path, null, .{ .compress = .{ .garbage = 4, .object_streams = false, .subset_fonts = true } });
    }
    const doc = try Document.open(alloc, io, path, null, &err_buf);
    defer doc.deinit();
    const fz = mupdf.context(doc.root_ctx);
    const fonts = try pageObj(doc, "Resources/XObject/TpzMark1/Resources/Font");
    try std.testing.expectEqual(@as(c_int, 1), mc.pdf_dict_len(fz, fonts));
    const subset = mc.pdf_to_num(fz, mc.pdf_dict_get_val(fz, fonts, 0));
    {
        const found = try doc.fonts(alloc);
        defer alloc.free(found);
        try std.testing.expectEqual(@as(usize, 1), found.len);
        try std.testing.expect(found[0].embedded != 0 and found[0].subset != 0);
    }

    // Baseline at 396 + 0.36 em
    const line = doc.lineAt(alloc, 0, 306, 400) orelse return error.TestUnexpectedResult;
    defer line.deinit(alloc);
    try std.testing.expectEqualStrings("Thursday", line.text);
    _ = try doc.replaceText(0, line.band(), .{ .text = "hardy Q", .origin = line.origin });

    const text = (try doc.copySelection(alloc, 0, 0, 400, 612, 400, .flow)) orelse return error.TestUnexpectedResult;
    defer alloc.free(text);
    try std.testing.expectEqualStrings("hardy Q", std.mem.trim(u8, text, " \n"));
    // "hardy" through the subset's own codes; "Q", which it lacks, in a font of its own
    // The erasure renames the watermark's form, which frees its name for the new text
    const retyped = try pageObj(doc, "Resources/XObject/TpzMark1/Resources/Font");
    try std.testing.expectEqual(@as(c_int, 2), mc.pdf_dict_len(fz, retyped));
    try std.testing.expectEqual(subset, mc.pdf_to_num(fz, mc.pdf_dict_gets(fz, retyped, "TpzText0")));
    const again = doc.lineAt(alloc, 0, 306, 400) orelse return error.TestUnexpectedResult;
    defer again.deinit(alloc);
    try std.testing.expectApproxEqAbs(line.origin.x, again.origin.x, 0.01);
}

test "annotations move to another page, and are copied and pasted within and across documents" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);

    const path = tmpPath("trapezist_clip_test.pdf");
    const other_path = tmpPath("trapezist_clip_other_test.pdf");
    try writeBlankPdf(io, path, 2);
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};
    try writeBlankPdf(io, other_path, 1);
    defer std.Io.Dir.deleteFileAbsolute(io, other_path) catch {};
    const doc = try Document.open(alloc, io, path, null, &err_buf);
    defer doc.deinit();

    const text = try doc.addFreeText(0, .{ .x0 = 100, .y0 = 100, .x1 = 200, .y1 = 120 }, "Moved", .sans, 12, .{ 0, 0, 0 });
    const hl = try doc.addTextMarkup(0, .highlight, &.{.{ .x0 = 100, .y0 = 300, .x1 = 200, .y1 = 316 }}, .{ 1, 1, 0 });
    try std.testing.expectEqualStrings("", doc.lastError());
    // A failed edit says why, and leaves no undo step behind
    const steps = doc.undoState().steps;
    try std.testing.expectError(error.AnnotFailed, doc.addImageStamp(0, "/nonexistent/tpz.png", 0, 0, 100, 100));
    try std.testing.expect(doc.lastError().len > 0);
    try std.testing.expectEqual(steps, doc.undoState().steps);

    // Moved to page 2 as one undo step
    const moved = try doc.moveAnnotToPage(0, text, 1, mupdf.translate(0, 50));
    try std.testing.expectEqual(@as(usize, 1), doc.getPageAnnots(0).len);
    const on_two = doc.getPageAnnots(1);
    try std.testing.expectEqual(@as(usize, 1), on_two.len);
    try std.testing.expectEqual(moved, on_two[0].obj_num);
    try std.testing.expectEqual(AnnotType.free_text, on_two[0].annot_type);
    try std.testing.expectEqualStrings("Moved", on_two[0].contents.?);
    try std.testing.expectApproxEqAbs(@as(f32, 150), on_two[0].rect.y0, 1.0);
    _ = try doc.undo();
    try std.testing.expectEqual(@as(usize, 2), doc.getPageAnnots(0).len);
    try std.testing.expectEqual(@as(usize, 0), doc.getPageAnnots(1).len);
    _ = try doc.redo();

    // Pasting a highlight at a point on page 2 moves its quads too
    const clip = try doc.copyAnnot(alloc, 0, hl);
    defer alloc.free(clip);
    const pasted = try doc.pasteAnnot(1, clip, .{ .x = 300, .y = 500 });
    for (doc.getPageAnnots(1)) |a| if (a.obj_num == pasted) {
        try std.testing.expectEqual(AnnotType.highlight, a.annot_type);
        try std.testing.expectApproxEqAbs(@as(f32, 300), a.rect.x0, 2.0);
        try std.testing.expectApproxEqAbs(@as(f32, 500), a.rect.y0, 2.0);
    };
    // Pasted where it was, the original stays as it is
    _ = try doc.pasteAnnot(0, clip, null);
    try std.testing.expectEqual(@as(usize, 2), doc.getPageAnnots(0).len);

    // Into another document, clamped onto the page
    const other = try Document.open(alloc, io, other_path, null, &err_buf);
    defer other.deinit();
    const text_clip = try doc.copyAnnot(alloc, 1, moved);
    defer alloc.free(text_clip);
    _ = try other.pasteAnnot(0, text_clip, .{ .x = 5000, .y = 5000 });
    const there = other.getPageAnnots(0);
    try std.testing.expectEqual(@as(usize, 1), there.len);
    try std.testing.expectEqualStrings("Moved", there[0].contents.?);
    try std.testing.expect(there[0].rect.x1 <= 612.5 and there[0].rect.y1 <= 792.5);
}

test "a selection snaps to the word or the line around a point" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);

    const path = tmpPath("trapezist_snap_test.pdf");
    const content =
        "BT /F1 12 Tf 72 700 Td (First line, above.) Tj ET " ++
        "BT /F1 12 Tf 72 686 Td (Meeting on Thursday.) Tj ET";
    try writePdf(io, path, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Contents 4 0 R /Resources << /Font << /F1 5 0 R >> >> >>",
        std.fmt.comptimePrint("<< /Length {d} >> stream\n{s}\nendstream", .{ content.len, content }),
        "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
    });
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};
    const doc = try Document.open(alloc, io, path, null, &err_buf);
    defer doc.deinit();

    // Inside "on", second line (baseline y = 106 in MuPDF page space)
    const at: geometry.PointPt = .{ .x = 122, .y = 102 };
    const expected = [_]struct { Document.SnapMode, []const u8 }{ .{ .words, "on" }, .{ .lines, "Meeting on Thursday." } };
    for (expected) |e| {
        var a = at;
        var b = at;
        doc.snapSelection(0, &a, &b, e[0]);
        const text = (try doc.copySelection(alloc, 0, a.x, a.y, b.x, b.y, .flow)) orelse return error.TestUnexpectedResult;
        defer alloc.free(text);
        try std.testing.expectEqualStrings(e[1], std.mem.trim(u8, text, " \n"));
    }

    // From inside "on" into "Thursday", either direction, snapped to words
    const into: geometry.PointPt = .{ .x = 150, .y = 102 };
    for ([_][2]geometry.PointPt{ .{ at, into }, .{ into, at } }) |ends| {
        var a = ends[0];
        var b = ends[1];
        doc.snapSelection(0, &a, &b, .words);
        const text = (try doc.copySelection(alloc, 0, a.x, a.y, b.x, b.y, .flow)) orelse return error.TestUnexpectedResult;
        defer alloc.free(text);
        try std.testing.expectEqualStrings("on Thursday.", std.mem.trim(u8, text, " \n"));
    }
}

/// Four pages 100, 200, 300 and 400 pt wide; the third has a word at (72, 700)
fn writePagesPdf(io: std.Io, path: []const u8) !void {
    const content = "BT /F1 24 Tf 72 700 Td (Third) Tj ET";
    var buf: [128]u8 = undefined;
    try writePdf(io, path, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R 4 0 R 5 0 R 6 0 R] /Count 4 /Resources << /Font << /F1 8 0 R >> >> >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 100 792] >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 200 792] >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 300 792] /Contents 7 0 R >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 400 792] >>",
        try std.fmt.bufPrint(&buf, "<< /Length {d} >> stream\n{s}\nendstream", .{ content.len, content }),
        "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
    });
}

/// Identifies `writePagesPdf`'s pages
fn expectWidths(doc: *const Document, widths: []const f32) !void {
    try std.testing.expectEqual(widths.len, doc.pageCount());
    for (widths, doc.page_sizes) |w, s| try std.testing.expectEqual(w, s.width);
}

test "pages are moved, deleted, rotated and inserted, each undoably, and saved" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);

    const path = tmpPath("trapezist_pages_test.pdf");
    const other = tmpPath("trapezist_pages_other_test.pdf");
    const saved = tmpPath("trapezist_pages_saved_test.pdf");
    try writePagesPdf(io, path);
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};
    try writeBlankPdf(io, other, 2);
    defer std.Io.Dir.deleteFileAbsolute(io, other) catch {};
    defer std.Io.Dir.deleteFileAbsolute(io, saved) catch {};

    {
        const doc = try Document.open(alloc, io, path, null, &err_buf);
        defer doc.deinit();
        try std.testing.expect(doc.textAt(2, 80, 85));

        // The third page goes first, its text with it
        try doc.movePages(&.{2}, 0);
        try expectWidths(doc, &.{ 300, 100, 200, 400 });
        try std.testing.expectEqualSlices(?usize, &.{ 1, 2, 0, 3 }, doc.page_map.?);
        // Its cached text moved with it
        try std.testing.expectEqual(.text, doc.cachedContentAt(0, 80, 85).?);
        try std.testing.expect(doc.textAt(0, 80, 85));
        try std.testing.expect(!doc.textAt(2, 80, 85));

        // Two pages move to the end, in the order given
        try doc.movePages(&.{ 1, 0 }, 4);
        try expectWidths(doc, &.{ 200, 400, 100, 300 });

        try doc.deletePages(&.{ 0, 2 });
        try expectWidths(doc, &.{ 400, 300 });
        try std.testing.expectEqualSlices(?usize, &.{ null, 0, null, 1 }, doc.page_map.?);
        try std.testing.expectError(error.PagesFailed, doc.deletePages(&.{ 0, 1 }));

        // A quarter turn swaps width and height
        try doc.rotatePages(&.{1}, 90);
        try expectWidths(doc, &.{ 400, 792 });
        try std.testing.expectEqualSlices(?usize, &.{ 0, 1 }, doc.page_map.?);
        try std.testing.expectEqualSlices(?usize, &.{ 0, null }, doc.render_map.?);

        try doc.insertBlankPage(1, .{ .width = 500, .height = 600 });
        try expectWidths(doc, &.{ 400, 500, 792 });
        try std.testing.expectEqualSlices(?usize, &.{ 0, 2 }, doc.page_map.?);
        try std.testing.expectEqual(@as(usize, 4), try doc.insertFiles(3, &.{ other, other }));
        try expectWidths(doc, &.{ 400, 500, 792, 612, 612, 612, 612 });

        // Each change is one undo step
        try std.testing.expectEqual(Changed.pages, try doc.undo());
        try expectWidths(doc, &.{ 400, 500, 792 });
        // Undo restores the order and removes inserted pages
        try std.testing.expectEqualSlices(?usize, &.{ 0, 1, 2, null, null, null, null }, doc.page_map.?);
        _ = try doc.undo();
        _ = try doc.undo();
        try expectWidths(doc, &.{ 400, 300 });
        try std.testing.expect(doc.textAt(1, 80, 85));
        _ = try doc.undo();
        _ = try doc.undo();
        try expectWidths(doc, &.{ 300, 100, 200, 400 });
        try std.testing.expectEqual(Changed.pages, try doc.redo());
        try expectWidths(doc, &.{ 200, 400, 100, 300 });
        try std.testing.expectEqualSlices(?usize, &.{ 3, 2, 0, 1 }, doc.page_map.?);
        try std.testing.expect(doc.textAt(3, 80, 85));

        try doc.save(saved, false);
    }

    const doc = try Document.open(alloc, io, saved, null, &err_buf);
    defer doc.deinit();
    try expectWidths(doc, &.{ 200, 400, 100, 300 });
    try std.testing.expect(doc.textAt(3, 80, 85));
}

test "pages are extracted to a new PDF, leaving the document as it was" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);

    const path = tmpPath("trapezist_extract_test.pdf");
    const dest = tmpPath("trapezist_extract_dest_test.pdf");
    try writePagesPdf(io, path);
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};
    defer std.Io.Dir.deleteFileAbsolute(io, dest) catch {};

    const doc = try Document.open(alloc, io, path, null, &err_buf);
    defer doc.deinit();
    try doc.extractPages(&.{ 3, 2 }, dest);
    try expectWidths(doc, &.{ 100, 200, 300, 400 });
    try std.testing.expect(!doc.hasUnsavedChanges());

    const out = try Document.open(alloc, io, dest, null, &err_buf);
    defer out.deinit();
    try expectWidths(out, &.{ 400, 300 });
    try std.testing.expect(out.textAt(1, 80, 85));
}

test "Files.merge and Files.Splitter operate on PDFs on disk and in memory" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);

    const src_a = tmpPath("trapezist_merge_a.pdf");
    const src_b = tmpPath("trapezist_merge_b.pdf");
    const merged = tmpPath("trapezist_merged.pdf");
    const split = tmpPath("trapezist_split.pdf");
    try writePagesPdf(io, src_a);
    defer std.Io.Dir.deleteFileAbsolute(io, src_a) catch {};
    defer std.Io.Dir.deleteFileAbsolute(io, src_b) catch {};
    defer std.Io.Dir.deleteFileAbsolute(io, merged) catch {};
    defer std.Io.Dir.deleteFileAbsolute(io, split) catch {};

    const ctx = Document.Files.newContext(io).?;
    defer Document.freeContext(ctx);

    try std.testing.expectEqual(@as(usize, 4), try Document.Files.pageCount(ctx, onDisk(src_a, null)));
    {
        const a = try Document.Files.Splitter.open(ctx, onDisk(src_a, null));
        defer a.deinit();
        try std.testing.expectEqual(@as(usize, 4), a.page_count);
        try a.write(alloc, io, &.{ 0, 3 }, .{ .path = src_b });
        try std.testing.expectError(error.InvalidPage, a.write(alloc, io, &.{4}, .{ .path = src_b }));
    }
    try Document.Files.merge(io, ctx, &.{ onDisk(src_b, null), onDisk(src_a, null) }, .{ .path = merged });

    const out = try Document.open(alloc, io, merged, null, &err_buf);
    defer out.deinit();
    try expectWidths(out, &.{ 100, 400, 100, 200, 300, 400 });

    const m = try Document.Files.Splitter.open(ctx, onDisk(merged, null));
    defer m.deinit();
    try m.write(alloc, io, &.{ 1, 2 }, .{ .path = split });
    const split_doc = try Document.open(alloc, io, split, null, &err_buf);
    defer split_doc.deinit();
    try expectWidths(split_doc, &.{ 400, 100 });

    // Bytes in and out, beside a file
    const split_bytes = try std.Io.Dir.cwd().readFileAlloc(io, split, alloc, .unlimited);
    defer alloc.free(split_bytes);
    var merged_bytes: []u8 = &.{};
    try Document.Files.merge(io, ctx, &.{ .{ .from = .{ .bytes = split_bytes } }, onDisk(src_b, null) }, .{ .bytes = &merged_bytes });
    defer std.c.free(merged_bytes.ptr);
    try std.testing.expectEqual(@as(usize, 4), try Document.Files.pageCount(ctx, .{ .from = .{ .bytes = merged_bytes } }));
    const mem = try Document.Files.Splitter.open(ctx, .{ .from = .{ .bytes = merged_bytes } });
    defer mem.deinit();
    var part: []u8 = &.{};
    try mem.write(alloc, io, &.{ 0, 3 }, .{ .bytes = &part });
    defer std.c.free(part.ptr);
    try std.testing.expectEqual(@as(usize, 2), try Document.Files.pageCount(ctx, .{ .from = .{ .bytes = part } }));
}

test "Files.merge opens each protected PDF with its own password" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);

    const plain = tmpPath("trapezist_merge_plain.pdf");
    const locked = tmpPath("trapezist_merge_locked.pdf");
    const merged = tmpPath("trapezist_merge_with_locked.pdf");
    try writePagesPdf(io, plain);
    defer std.Io.Dir.deleteFileAbsolute(io, plain) catch {};
    defer std.Io.Dir.deleteFileAbsolute(io, locked) catch {};
    defer std.Io.Dir.deleteFileAbsolute(io, merged) catch {};

    const ctx = Document.Files.newContext(io).?;
    defer Document.freeContext(ctx);
    try Document.Files.rewrite(io, ctx, onDisk(plain, null), .{ .path = locked }, .{ .encryption = .{ .protect = .{ .user_password = "secret" } } });

    try std.testing.expectError(error.MergeFailed, Document.Files.merge(io, ctx, &.{ onDisk(locked, null), onDisk(plain, null) }, .{ .path = merged }));
    try Document.Files.merge(io, ctx, &.{ onDisk(locked, "secret"), onDisk(plain, null) }, .{ .path = merged });
    {
        const doc = try Document.open(alloc, io, merged, null, &err_buf);
        defer doc.deinit();
        try expectWidths(doc, &.{ 100, 200, 300, 400, 100, 200, 300, 400 });
    }

    // Each with its own password
    const other = tmpPath("trapezist_merge_other.pdf");
    defer std.Io.Dir.deleteFileAbsolute(io, other) catch {};
    try Document.Files.rewrite(io, ctx, onDisk(plain, null), .{ .path = other }, .{ .encryption = .{ .protect = .{ .user_password = "other" } } });
    try std.testing.expectError(error.MergeFailed, Document.Files.merge(io, ctx, &.{ onDisk(locked, "secret"), onDisk(other, "secret") }, .{ .path = merged }));
    try Document.Files.merge(io, ctx, &.{ onDisk(locked, "secret"), onDisk(other, "other") }, .{ .path = merged });
    const doc = try Document.open(alloc, io, merged, null, &err_buf);
    defer doc.deinit();
    try expectWidths(doc, &.{ 100, 200, 300, 400, 100, 200, 300, 400 });
}

test "Files.split writes parts named to sort into a folder" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);

    const src = tmpPath("trapezist_split_src.pdf");
    const folder = std.Io.Dir.path.dirname(src).?;
    const first = tmpPath("trapezist_split_src-part-1.pdf");
    const second = tmpPath("trapezist_split_src-part-2.pdf");
    try writePagesPdf(io, src);
    defer for ([_][:0]const u8{ src, first, second }) |f| std.Io.Dir.deleteFileAbsolute(io, f) catch {};

    const ctx = Document.Files.newContext(io).?;
    defer Document.freeContext(ctx);
    const dest = try alloc.dupeSentinel(u8, folder, 0);
    defer alloc.free(dest);
    const out = Document.Files.split(alloc, io, ctx, src, null, .{ .every = 3 }, dest);
    try std.testing.expectEqual(Document.Files.Outcome{ .succeeded = 2 }, out);

    const a = try Document.open(alloc, io, first, null, &err_buf);
    defer a.deinit();
    try expectWidths(a, &.{ 100, 200, 300 });
    const b = try Document.open(alloc, io, second, null, &err_buf);
    defer b.deinit();
    try expectWidths(b, &.{400});
}

test "Files.rewrite writes over its own source, leaving nothing beside it" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);

    const path = tmpPath("trapezist_rewrite_self.pdf");
    try writePagesPdf(io, path);
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};

    const ctx = Document.Files.newContext(io).?;
    defer Document.freeContext(ctx);
    try Document.Files.rewrite(io, ctx, onDisk(path, null), .{ .path = path }, .{});

    const doc = try Document.open(alloc, io, path, null, &err_buf);
    defer doc.deinit();
    try expectWidths(doc, &.{ 100, 200, 300, 400 });
    var tmp_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const tmp = try std.fmt.bufPrintSentinel(&tmp_buf, "{s}.tpz.tmp", .{path}, 0);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.accessAbsolute(io, tmp, .{}));
}

test "a search matches over lines and soft hyphens, but not pages, which wordsFrom follows" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = undefined;
    const path = tmpPath("trapezist_search_lines_test.epub");
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};
    // At 30pt a few words fit per line; long ones break at soft hyphens
    try writeEpub(io, path, "",
        \\<p>alpha beta gamma delta epsilon zeta eta theta iota kappa lambda mu nu xi omicron pi rho
        \\sigma tau upsilon phi chi psi omega alpha2 beta2 gamma2 delta2 epsilon2 zeta2 eta2 theta2 iota2
        \\kappa2 lambda2 mu2 nu2 xi2 omicron2 pi2 rho2 sigma2 tau2 upsilon2 phi2 chi2 psi2 omega2
        \\super&#173;cali&#173;fragi&#173;listic expi&#173;ali&#173;docious</p><p>at the end</p>
    );
    const doc = try Document.openWithLayout(allocator, io, path, null, .{ .em = 30 }, Document.default_store, &err_buf);
    defer doc.deinit();

    var found: std.ArrayList(SearchMatch) = .empty;
    defer {
        for (found.items) |hit| hit.deinit(allocator);
        found.deinit(allocator);
    }
    for ([_]struct { [:0]const u8, ?usize }{
        // Matches across lines
        .{ "beta gamma delta epsilon zeta eta theta", 0 },
        // Hyphenated words matched whole, as wordsFrom gives them
        .{ "supercalifragilistic expialidocious", 1 },
        // Not across a page break; findNear tries the words before it
        .{ "the end", 2 },
        .{ "expialidocious at the end", null },
        .{ "chi2", 1 },
    }) |case| {
        for (found.items) |hit| hit.deinit(allocator);
        found.clearRetainingCapacity();
        for (0..doc.pageCount()) |p| try doc.searchPage(allocator, p, case[0], .{}, &found);
        try std.testing.expectEqual(case[1], if (found.items.len > 0) found.items[0].page_index else null);
    }

    // A multi-line match has a box per line and its first line as context
    {
        var over: std.ArrayList(SearchMatch) = .empty;
        defer {
            for (over.items) |hit| hit.deinit(allocator);
            over.deinit(allocator);
        }
        try doc.searchPage(allocator, 0, "beta gamma delta epsilon zeta eta theta", .{}, &over);
        try std.testing.expectEqual(@as(usize, 1), over.items.len);
        const hit = over.items[0];
        try std.testing.expect(hit.more.len > 0);
        try std.testing.expectEqualStrings("beta gamma delta epsilon zeta eta theta", hit.context.?[hit.match_start..][0..hit.match_len]);
    }
    {
        var over: std.ArrayList(SearchMatch) = .empty;
        defer {
            for (over.items) |hit| hit.deinit(allocator);
            over.deinit(allocator);
        }
        try doc.searchPage(allocator, 1, "supercalifragilistic expialidocious", .{}, &over);
        const hit = over.items[0];
        try std.testing.expectEqualStrings("supercalifragilistic expialidocious", hit.context.?[hit.match_start..][0..hit.match_len]);
    }

    // Six words from "chi2" on, across lines and hyphens
    const chi = found.items[0];
    const words = doc.wordsFrom(allocator, chi.page_index, chi.rect.y0) orelse return error.NoWords;
    defer allocator.free(words);
    try std.testing.expectEqualStrings("upsilon2 phi2 chi2 psi2 omega2 supercalifragilistic", words);
}

test "a place in a book is found again once its text is laid out larger, even over a page break" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // Numbered sentences, so every line reads differently
    var html: std.ArrayList(u8) = .empty;
    defer html.deinit(allocator);
    try html.appendSlice(allocator, "<html><body>");
    for (0..400) |i| try html.print(allocator, "<p>Paragraph {d} tells of the river number {d} and the town of {d} beside it.</p>", .{ i, i * 7, i * 13 });
    try html.appendSlice(allocator, "</body></html>");
    try tmp.dir.writeFile(io, .{ .sub_path = "book.html", .data = html.items });
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &path_buf);
    const path = try std.fmt.allocPrintSentinel(allocator, "{s}/book.html", .{path_buf[0..dir_len]}, 0);
    defer allocator.free(path);

    var err_buf: [256]u8 = undefined;
    const small = try Document.openWithLayout(allocator, io, path, null, .{ .em = 10 }, Document.default_store, &err_buf);
    defer small.deinit();
    try std.testing.expect(small.isReflowable());
    const page = small.pageCount() / 2;
    const words = small.wordsFrom(allocator, page, small.page_sizes[page].height / 2) orelse return error.NoWords;
    defer allocator.free(words);
    const two = words[0..std.mem.findScalarPos(u8, words, std.mem.findScalar(u8, words, ' ').? + 1, ' ').?];

    // At 16pt the words are found whole; at 48pt a page break splits them and the
    // first ones are found at the page end
    for ([_]f32{ 16, 48 }) |em| {
        const large = try Document.openWithLayout(allocator, io, path, null, .{ .em = em }, Document.default_store, &err_buf);
        defer large.deinit();
        try std.testing.expect(large.pageCount() > small.pageCount());
        const guess = page * large.pageCount() / small.pageCount();
        const m = large.findNear(allocator, words, guess) orelse return error.NotFound;
        // The rest of the page from the match, its lines joined
        const size = large.page_sizes[m.page_index];
        const rest = (try large.copySelection(allocator, m.page_index, 0.0, m.rect.y0, size.width, size.height, .flow)) orelse return error.NoText;
        defer allocator.free(rest);
        std.mem.replaceScalar(u8, rest, '\n', ' ');
        try std.testing.expect(std.mem.startsWith(u8, rest, two));
        try std.testing.expectEqual(em == 16, std.mem.find(u8, rest, words) != null);
    }
}

test "form fields are listed with the page's annotations, and filled in" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);

    const path = tmpPath("trapezist_form_test.pdf");
    try writePdf(io, path, &.{
        "<< /Type /Catalog /Pages 2 0 R /AcroForm << /Fields [4 0 R 5 0 R] /DA (/Helv 0 Tf 0 g) >> >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Annots [4 0 R 5 0 R] >>",
        "<< /Type /Annot /Subtype /Widget /FT /Tx /T (Name) /Rect [72 700 300 720] /P 3 0 R /F 4 /DA (/Helv 0 Tf 0 g) >>",
        "<< /Type /Annot /Subtype /Widget /FT /Btn /T (Agree) /Rect [72 650 90 668] /P 3 0 R /F 4 /V /Off /AS /Off /AP << /N << /Yes 6 0 R /Off 6 0 R >> >> >>",
        "<< /Type /XObject /Subtype /Form /BBox [0 0 18 18] /Length 0 >> stream\n\nendstream",
    });
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};

    const doc = try Document.open(alloc, io, path, null, &err_buf);
    defer doc.deinit();
    const annots = doc.getPageAnnots(0);
    try std.testing.expectEqual(@as(usize, 2), annots.len);
    var text: ?PageAnnot = null;
    var check: ?PageAnnot = null;
    for (annots) |an| {
        try std.testing.expectEqual(AnnotType.widget, an.annot_type);
        switch (an.widget_type) {
            .text => text = an,
            .checkbox => check = an,
            else => {},
        }
    }

    try doc.setTextWidgetValue(0, text.?.obj_num, "Ada");
    try doc.toggleWidget(0, check.?.obj_num);
    for (doc.getPageAnnots(0)) |an| if (an.widget_type == .text) {
        try std.testing.expectEqualStrings("Ada", an.contents.?);
    } else {
        try std.testing.expectEqualStrings("Yes", an.contents.?);
    };
}

test "form fields are added, named, filled, given properties, undone and saved" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);

    const path = tmpPath("trapezist_add_field_test.pdf");
    try writeBlankPdf(io, path, 1);
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};
    const saved = tmpPath("trapezist_add_field_test_saved.pdf");
    defer std.Io.Dir.deleteFileAbsolute(io, saved) catch {};

    {
        const doc = try Document.open(alloc, io, path, null, &err_buf);
        defer doc.deinit();
        try std.testing.expectError(error.AnnotFailed, doc.addField(0, .text, .{ .x0 = 10, .y0 = 10, .x1 = 10, .y1 = 30 }, null));
        const text = try doc.addField(0, .text, .{ .x0 = 72, .y0 = 72, .x1 = 272, .y1 = 92 }, null);
        const check = try doc.addField(0, .checkbox, .{ .x0 = 72, .y0 = 120, .x1 = 84, .y1 = 132 }, null);
        const other = try doc.addField(0, .text, .{ .x0 = 72, .y0 = 150, .x1 = 272, .y1 = 170 }, null);

        const annots = doc.getPageAnnots(0);
        try std.testing.expectEqual(@as(usize, 3), annots.len);
        for (annots) |an| {
            try std.testing.expectEqual(AnnotType.widget, an.annot_type);
            try std.testing.expectEqual(@as(Document.WidgetType, if (an.obj_num == check) .checkbox else .text), an.widget_type);
        }

        // Names are unique
        const a = try doc.fieldProps(alloc, 0, text);
        defer Document.freeFieldProps(alloc, a);
        const b = try doc.fieldProps(alloc, 0, other);
        defer Document.freeFieldProps(alloc, b);
        try std.testing.expect(!std.mem.eql(u8, a.name, b.name));
        try std.testing.expectEqualStrings("", a.tooltip);

        try doc.setTextWidgetValue(0, text, "Ada");
        try doc.toggleWidget(0, check);
        try doc.setFieldProps(0, text, .{ .name = "Full name", .tooltip = "As on your passport", .required = true, .multiline = true }, null);
        // Multiline is for text fields only
        try doc.setFieldProps(0, check, .{ .name = "Agree", .tooltip = "", .read_only = true, .multiline = true }, null);
        try std.testing.expectError(error.AnnotFailed, doc.setFieldProps(0, check, .{ .name = "", .tooltip = "" }, null));

        _ = try doc.undo();
        const undone = try doc.fieldProps(alloc, 0, check);
        defer Document.freeFieldProps(alloc, undone);
        try std.testing.expect(!undone.read_only);
        _ = try doc.redo();

        try doc.deleteAnnot(0, other, false);
        try doc.save(saved, false);
    }

    const doc = try Document.open(alloc, io, saved, null, &err_buf);
    defer doc.deinit();
    const annots = doc.getPageAnnots(0);
    try std.testing.expectEqual(@as(usize, 2), annots.len);
    for (annots) |an| {
        const props = try doc.fieldProps(alloc, 0, an.obj_num);
        defer Document.freeFieldProps(alloc, props);
        if (an.widget_type == .text) {
            try std.testing.expectEqualStrings("Ada", an.contents.?);
            try std.testing.expectEqualStrings("Full name", props.name);
            try std.testing.expectEqualStrings("As on your passport", props.tooltip);
            try std.testing.expect(props.required and props.multiline and !props.read_only);
        } else {
            try std.testing.expectEqual(Document.WidgetType.checkbox, an.widget_type);
            try std.testing.expectEqualStrings("Yes", an.contents.?);
            try std.testing.expectEqualStrings("Agree", props.name);
            try std.testing.expect(props.read_only and !props.required and !props.multiline);
            try std.testing.expect(an.is_readonly);
        }
    }
}

test "a drop-down is added, given entries, filled, and loses a value no longer offered" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);

    const path = tmpPath("trapezist_add_dropdown_test.pdf");
    try writeBlankPdf(io, path, 1);
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};

    const doc = try Document.open(alloc, io, path, null, &err_buf);
    defer doc.deinit();
    const choice = try doc.addField(0, .dropdown, .{ .x0 = 72, .y0 = 72, .x1 = 222, .y1 = 92 }, null);
    const text = try doc.addField(0, .text, .{ .x0 = 72, .y0 = 120, .x1 = 222, .y1 = 140 }, null);
    try std.testing.expectEqual(Document.WidgetType.choice, doc.findAnnot(.{ .page_index = 0, .obj_num = choice }).?.widget_type);
    // A line of text sized for a 20 pt box, not MuPDF's fit-the-box size
    try std.testing.expectEqual(@as(f32, 12), doc.findAnnot(.{ .page_index = 0, .obj_num = choice }).?.font_size);
    const none = try doc.choiceOptions(alloc, 0, choice);
    defer Document.freeChoiceOptions(alloc, none);
    try std.testing.expectEqual(@as(usize, 0), none.len);

    const props = try doc.fieldProps(alloc, 0, choice);
    defer Document.freeFieldProps(alloc, props);
    const entries = [_]Document.ChoiceOption{
        .{ .label = "France", .value = "France" },
        .{ .label = "Spain", .value = "es" },
    };
    try doc.setFieldProps(0, choice, props, &entries);
    const got = try doc.choiceOptions(alloc, 0, choice);
    defer Document.freeChoiceOptions(alloc, got);
    try std.testing.expectEqual(@as(usize, 2), got.len);
    for (entries, got) |want, o| {
        try std.testing.expectEqualStrings(want.label, o.label);
        try std.testing.expectEqualStrings(want.value, o.value);
    }

    try doc.setTextWidgetValue(0, choice, "es");
    try std.testing.expectEqualStrings("es", doc.findAnnot(.{ .page_index = 0, .obj_num = choice }).?.contents.?);
    // Clear, as the drop-down offers it, empties it
    try doc.setTextWidgetValue(0, choice, "");
    const cleared = doc.findAnnot(.{ .page_index = 0, .obj_num = choice }).?.contents;
    try std.testing.expect(cleared == null or cleared.?.len == 0);
    try doc.setTextWidgetValue(0, choice, "es");
    // Spain is no longer offered: nothing is chosen
    try doc.setFieldProps(0, choice, props, entries[0..1]);
    try std.testing.expect(doc.findAnnot(.{ .page_index = 0, .obj_num = choice }).?.contents == null);

    const text_props = try doc.fieldProps(alloc, 0, text);
    defer Document.freeFieldProps(alloc, text_props);
    try std.testing.expectError(error.AnnotFailed, doc.setFieldProps(0, text, text_props, &entries));
}

test "radio buttons are grouped, each with a value of its own, and chosen one at a time" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);

    const path = tmpPath("trapezist_add_radio_test.pdf");
    try writeBlankPdf(io, path, 1);
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};

    {
        const doc = try Document.open(alloc, io, path, null, &err_buf);
        defer doc.deinit();
        const a = try doc.addField(0, .radio, .{ .x0 = 72, .y0 = 72, .x1 = 84, .y1 = 84 }, null);
        const b = try doc.addField(0, .radio, .{ .x0 = 72, .y0 = 92, .x1 = 84, .y1 = 104 }, a);
        const other = try doc.addField(0, .radio, .{ .x0 = 72, .y0 = 112, .x1 = 84, .y1 = 124 }, null);
        for ([_]i32{ a, b, other }) |r| try std.testing.expectEqual(Document.WidgetType.radiobutton, doc.findAnnot(.{ .page_index = 0, .obj_num = r }).?.widget_type);

        const expected = [_]struct { i32, []const u8, []const u8 }{ .{ a, "Radio0", "Choice1" }, .{ b, "Radio0", "Choice2" }, .{ other, "Radio1", "Choice1" } };
        for (expected) |e| {
            const props = try doc.fieldProps(alloc, 0, e[0]);
            defer Document.freeFieldProps(alloc, props);
            try std.testing.expectEqualStrings(e[1], props.name);
            try std.testing.expectEqualStrings(e[2], props.value);
        }

        // Its group stores the chosen button's value, and choosing it again keeps it
        try doc.toggleWidget(0, b);
        try std.testing.expectEqualStrings("Choice2", doc.findAnnot(.{ .page_index = 0, .obj_num = a }).?.contents.?);
        try doc.toggleWidget(0, a);
        try doc.toggleWidget(0, a);
        try std.testing.expectEqualStrings("Choice1", doc.findAnnot(.{ .page_index = 0, .obj_num = b }).?.contents.?);

        // The name is the group's; the value the button's
        const props = try doc.fieldProps(alloc, 0, b);
        defer Document.freeFieldProps(alloc, props);
        try doc.setFieldProps(0, b, .{ .name = "Size", .tooltip = "", .value = "Large" }, null);
        const got = try doc.fieldProps(alloc, 0, a);
        defer Document.freeFieldProps(alloc, got);
        try std.testing.expectEqualStrings("Size", got.name);
        try std.testing.expectEqualStrings("Choice1", got.value);
        try doc.toggleWidget(0, b);
        try std.testing.expectEqualStrings("Large", doc.findAnnot(.{ .page_index = 0, .obj_num = a }).?.contents.?);
        // Off is the state of a button not chosen, so no button's value
        try std.testing.expectError(error.AnnotFailed, doc.setFieldProps(0, a, .{ .name = "Size", .tooltip = "", .value = "Off" }, null));

        // Its last button gone, the group leaves the form
        try doc.deleteAnnot(0, a, false);
        try doc.deleteAnnot(0, b, false);
        try doc.save(path, false);
    }
    const doc = try Document.open(alloc, io, path, null, &err_buf);
    defer doc.deinit();
    const annots = doc.getPageAnnots(0);
    try std.testing.expectEqual(@as(usize, 1), annots.len);
    const props = try doc.fieldProps(alloc, 0, annots[0].obj_num);
    defer Document.freeFieldProps(alloc, props);
    try std.testing.expectEqualStrings("Radio1", props.name);
}

test "a pasted field takes the next free name and starts empty" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);

    const path = tmpPath("trapezist_paste_field_test.pdf");
    try writeBlankPdf(io, path, 1);
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};
    const other_path = tmpPath("trapezist_paste_field_other_test.pdf");
    try writeBlankPdf(io, other_path, 1);
    defer std.Io.Dir.deleteFileAbsolute(io, other_path) catch {};

    const doc = try Document.open(alloc, io, path, null, &err_buf);
    defer doc.deinit();
    const text = try doc.addField(0, .text, .{ .x0 = 72, .y0 = 72, .x1 = 222, .y1 = 92 }, null);
    try doc.setTextWidgetValue(0, text, "Ada");
    const check = try doc.addField(0, .checkbox, .{ .x0 = 72, .y0 = 100, .x1 = 84, .y1 = 112 }, null);
    try doc.toggleWidget(0, check);
    const a = try doc.addField(0, .radio, .{ .x0 = 72, .y0 = 120, .x1 = 84, .y1 = 132 }, null);
    const b = try doc.addField(0, .radio, .{ .x0 = 72, .y0 = 140, .x1 = 84, .y1 = 152 }, a);

    const Pasted = struct { i32, []const u8, []const u8 };
    var pasted: [3]Pasted = undefined;
    for ([_]i32{ text, check, b }, [_][]const u8{ "Text1", "Check1", "Radio0" }, [_][]const u8{ "", "", "Choice3" }, 0..) |src, want, value, i| {
        const clip = try doc.copyAnnot(alloc, 0, src);
        defer alloc.free(clip);
        const obj = try doc.pasteAnnot(0, clip, .{ .x = 300, .y = 100 + 40 * @as(f32, @floatFromInt(i)) });
        const props = try doc.fieldProps(alloc, 0, obj);
        defer Document.freeFieldProps(alloc, props);
        try std.testing.expectEqualStrings(want, props.name);
        try std.testing.expectEqualStrings(value, props.value);
        pasted[i] = .{ obj, want, value };
    }
    // The same size as the copied one
    const r = doc.findAnnot(.{ .page_index = 0, .obj_num = pasted[0][0] }).?.rect;
    try std.testing.expectApproxEqAbs(@as(f32, 150), r.x1 - r.x0, 0.01);
    // Empty, unticked, unchosen; the copied ones as they were
    const data = try doc.exportFormData(alloc, .xfdf, "form.pdf");
    defer alloc.free(data);
    for ([_][]const u8{
        "<field name=\"Text0\"><value>Ada</value>",
        "<field name=\"Text1\"><value></value>",
        "<field name=\"Check0\"><value>Yes</value>",
        "<field name=\"Check1\"><value>Off</value>",
    }) |want| try std.testing.expect(std.mem.find(u8, data, want) != null);
    // Choosing the pasted radio button unchooses the group's others
    try doc.toggleWidget(0, b);
    try doc.toggleWidget(0, pasted[2][0]);
    try std.testing.expectEqualStrings("Choice3", doc.findAnnot(.{ .page_index = 0, .obj_num = a }).?.contents.?);

    // Cut and pasted, a field keeps its name
    const clip = try doc.copyAnnot(alloc, 0, text);
    defer alloc.free(clip);
    try doc.deleteAnnot(0, text, false);
    const moved = try doc.pasteAnnot(0, clip, null);
    const props = try doc.fieldProps(alloc, 0, moved);
    defer Document.freeFieldProps(alloc, props);
    try std.testing.expectEqualStrings("Text0", props.name);

    // In another document, a radio button starts a group of its own
    const radio_clip = try doc.copyAnnot(alloc, 0, b);
    defer alloc.free(radio_clip);
    const other = try Document.open(alloc, io, other_path, null, &err_buf);
    defer other.deinit();
    const obj = try other.pasteAnnot(0, radio_clip, null);
    const got = try other.fieldProps(alloc, 0, obj);
    defer Document.freeFieldProps(alloc, got);
    try std.testing.expectEqualStrings("Radio0", got.name);
    try std.testing.expectEqualStrings("Choice1", got.value);
    try std.testing.expect(other.hasFormFields());
    try other.toggleWidget(0, obj);
    try std.testing.expectEqualStrings("Choice1", other.findAnnot(.{ .page_index = 0, .obj_num = obj }).?.contents.?);
}

test "a pasted field's name is free among fields the form doesn't list" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);

    // As some programs write forms: fields on the pages, none in an AcroForm
    const path = tmpPath("trapezist_unlisted_fields_test.pdf");
    try writePdf(io, path, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Annots [4 0 R 5 0 R] >>",
        "<< /Type /Annot /Subtype /Widget /FT /Tx /T (Textfield-1) /Rect [72 700 300 720] /P 3 0 R /F 4 /DA (/Helv 0 Tf 0 g) /V (x) >>",
        "<< /Type /Annot /Subtype /Widget /FT /Tx /T (Textfield-2) /Rect [72 650 300 670] /P 3 0 R /F 4 /DA (/Helv 0 Tf 0 g) >>",
    });
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};

    const doc = try Document.open(alloc, io, path, null, &err_buf);
    defer doc.deinit();
    const clip = try doc.copyAnnot(alloc, 0, doc.getPageAnnots(0)[0].obj_num);
    defer alloc.free(clip);
    for ([_][]const u8{ "Textfield-3", "Textfield-4" }) |want| {
        const obj = try doc.pasteAnnot(0, clip, .{ .x = 72, .y = 300 });
        const props = try doc.fieldProps(alloc, 0, obj);
        defer Document.freeFieldProps(alloc, props);
        try std.testing.expectEqualStrings(want, props.name);
    }
}

test "a field on two pages shows its new value on both" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);

    const path = tmpPath("trapezist_shared_field_test.pdf");
    try writePdf(io, path, &.{
        "<< /Type /Catalog /Pages 2 0 R /AcroForm << /Fields [5 0 R] /DA (/Helv 0 Tf 0 g) >> >>",
        "<< /Type /Pages /Kids [3 0 R 4 0 R] /Count 2 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Annots [6 0 R] >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Annots [7 0 R] >>",
        // One field, "name", shown at the top of both pages
        "<< /FT /Tx /T (name) /DA (/Helv 0 Tf 0 g) /Kids [6 0 R 7 0 R] >>",
        "<< /Type /Annot /Subtype /Widget /Parent 5 0 R /Rect [72 700 300 720] /P 3 0 R /F 4 >>",
        "<< /Type /Annot /Subtype /Widget /Parent 5 0 R /Rect [72 700 300 720] /P 4 0 R /F 4 >>",
    });
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};

    const doc = try Document.open(alloc, io, path, null, &err_buf);
    defer doc.deinit();
    // Read, so each page's annotations are cached
    for (0..2) |p| try std.testing.expectEqual(@as(?[:0]u8, null), doc.getPageAnnots(p)[0].contents);
    try doc.setTextWidgetValue(0, doc.getPageAnnots(0)[0].obj_num, "Ada");
    for (0..2) |p| try std.testing.expectEqualStrings("Ada", doc.getPageAnnots(p)[0].contents.?);
}

test "a field moved to another page stays in the form, and a radio button in its group" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);

    const path = tmpPath("trapezist_move_field_test.pdf");
    try writeBlankPdf(io, path, 2);
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};

    const doc = try Document.open(alloc, io, path, null, &err_buf);
    defer doc.deinit();
    const text = try doc.addField(0, .text, .{ .x0 = 72, .y0 = 72, .x1 = 222, .y1 = 92 }, null);
    try doc.setTextWidgetValue(0, text, "Ada");
    const a = try doc.addField(0, .radio, .{ .x0 = 72, .y0 = 120, .x1 = 84, .y1 = 132 }, null);
    const b = try doc.addField(0, .radio, .{ .x0 = 72, .y0 = 140, .x1 = 84, .y1 = 152 }, a);

    for ([_]i32{ text, b }) |obj| {
        try std.testing.expectEqual(obj, try doc.moveAnnotToPage(0, obj, 1, mupdf.translate(0, 50)));
        try std.testing.expect(doc.findAnnot(.{ .page_index = 0, .obj_num = obj }) == null);
        try std.testing.expect(doc.findAnnot(.{ .page_index = 1, .obj_num = obj }) != null);
    }
    const data = try doc.exportFormData(alloc, .xfdf, "form.pdf");
    defer alloc.free(data);
    try std.testing.expect(std.mem.find(u8, data, "<field name=\"Text0\"><value>Ada</value>") != null);
    // Choosing the moved button unchooses the one left behind
    try doc.toggleWidget(0, a);
    try doc.toggleWidget(1, b);
    try std.testing.expectEqualStrings("Choice2", doc.findAnnot(.{ .page_index = 0, .obj_num = a }).?.contents.?);
}

test "a copied field keeps what it takes from its parent, though named itself" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);

    const path = tmpPath("trapezist_copy_inherited_field_test.pdf");
    try writePdf(io, path, &.{
        "<< /Type /Catalog /Pages 2 0 R /AcroForm << /Fields [4 0 R] /DA (/Helv 0 Tf 0 g) >> >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Annots [5 0 R] >>",
        // "Address.Street": a text field by its parent's /FT
        "<< /T (Address) /FT /Tx /DA (/Helv 0 Tf 0 g) /TU (Where you live) /Kids [5 0 R] >>",
        "<< /Type /Annot /Subtype /Widget /Parent 4 0 R /T (Street) /Rect [72 700 300 720] /P 3 0 R /F 4 /V (Main St) >>",
    });
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};

    const doc = try Document.open(alloc, io, path, null, &err_buf);
    defer doc.deinit();
    const clip = try doc.copyAnnot(alloc, 0, doc.getPageAnnots(0)[0].obj_num);
    defer alloc.free(clip);
    const obj = try doc.pasteAnnot(0, clip, .{ .x = 72, .y = 300 });
    try std.testing.expectEqual(Document.WidgetType.text, doc.findAnnot(.{ .page_index = 0, .obj_num = obj }).?.widget_type);
    const props = try doc.fieldProps(alloc, 0, obj);
    defer Document.freeFieldProps(alloc, props);
    try std.testing.expectEqualStrings("Street", props.name);
    try std.testing.expectEqualStrings("Where you live", props.tooltip);
}

fn repeat(comptime s: []const u8, comptime n: usize) []const u8 {
    comptime var out: []const u8 = "";
    inline for (0..n) |_| out = out ++ s;
    return out;
}

test "a pasted field's name counts up without overflowing or splitting a letter" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);

    // 104 bytes: "a", 'é' (2 bytes) 50 times, "bcd"; cut at 100 bytes it would split
    // the last 'é', so it's cut before it
    const long = "a" ++ comptime repeat("\xc3\xa9", 50) ++ "bcd";
    const path = tmpPath("trapezist_paste_field_names_test.pdf");
    try writePdf(io, path, &.{
        "<< /Type /Catalog /Pages 2 0 R /AcroForm << /Fields [4 0 R 5 0 R] /DA (/Helv 0 Tf 0 g) >> >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Annots [4 0 R 5 0 R] >>",
        "<< /Type /Annot /Subtype /Widget /FT /Tx /T (Text18446744073709551615) /Rect [72 700 300 720] /P 3 0 R /F 4 /DA (/Helv 0 Tf 0 g) >>",
        "<< /Type /Annot /Subtype /Widget /FT /Tx /T <FEFF0061" ++ comptime repeat("00E9", 50) ++ "006200630064> /Rect [72 650 300 670] /P 3 0 R /F 4 /DA (/Helv 0 Tf 0 g) >>",
    });
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};

    const doc = try Document.open(alloc, io, path, null, &err_buf);
    defer doc.deinit();
    // Pasting invalidates the page's annotations
    const srcs = [_]i32{ doc.getPageAnnots(0)[0].obj_num, doc.getPageAnnots(0)[1].obj_num };
    for (srcs, [_][]const u8{ "Text1", long[0..99] }) |src, want| {
        const clip = try doc.copyAnnot(alloc, 0, src);
        defer alloc.free(clip);
        const obj = try doc.pasteAnnot(0, clip, .{ .x = 72, .y = 300 });
        const props = try doc.fieldProps(alloc, 0, obj);
        defer Document.freeFieldProps(alloc, props);
        try std.testing.expectEqualStrings(want, props.name);
    }
}

test "a choice field on two pages loses its value on both when no longer offered" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);

    const path = tmpPath("trapezist_shared_choice_test.pdf");
    try writePdf(io, path, &.{
        "<< /Type /Catalog /Pages 2 0 R /AcroForm << /Fields [5 0 R] /DA (/Helv 0 Tf 0 g) >> >>",
        "<< /Type /Pages /Kids [3 0 R 4 0 R] /Count 2 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Annots [6 0 R] >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Annots [7 0 R] >>",
        "<< /FT /Ch /Ff 131072 /T (country) /DA (/Helv 0 Tf 0 g) /Opt [(France) (Spain)] /V (Spain) /Kids [6 0 R 7 0 R] >>",
        "<< /Type /Annot /Subtype /Widget /Parent 5 0 R /Rect [72 700 300 720] /P 3 0 R /F 4 >>",
        "<< /Type /Annot /Subtype /Widget /Parent 5 0 R /Rect [72 700 300 720] /P 4 0 R /F 4 >>",
    });
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};

    const doc = try Document.open(alloc, io, path, null, &err_buf);
    defer doc.deinit();
    for (0..2) |p| try std.testing.expectEqualStrings("Spain", doc.getPageAnnots(p)[0].contents.?);
    const obj = doc.getPageAnnots(0)[0].obj_num;
    const props = try doc.fieldProps(alloc, 0, obj);
    defer Document.freeFieldProps(alloc, props);
    try doc.setFieldProps(0, obj, props, &.{.{ .label = "France", .value = "France" }});
    for (0..2) |p| {
        const opts = try doc.choiceOptions(alloc, p, doc.getPageAnnots(p)[0].obj_num);
        defer Document.freeChoiceOptions(alloc, opts);
        try std.testing.expectEqual(@as(usize, 1), opts.len);
        try std.testing.expect(doc.getPageAnnots(p)[0].contents == null);
    }
}

test "form data with fields sharing a name goes out without them clashing" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);

    const path = tmpPath("trapezist_duplicate_field_names_test.pdf");
    try writePdf(io, path, &.{
        "<< /Type /Catalog /Pages 2 0 R /AcroForm << /Fields [4 0 R 5 0 R 6 0 R 7 0 R 8 0 R] /DA (/Helv 0 Tf 0 g) >> >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Annots [4 0 R 5 0 R 6 0 R 7 0 R 9 0 R] >>",
        "<< /Type /Annot /Subtype /Widget /FT /Tx /T (name) /Rect [72 700 300 720] /P 3 0 R /F 4 /V (a) >>",
        "<< /Type /Annot /Subtype /Widget /FT /Tx /T (name) /Rect [72 650 300 670] /P 3 0 R /F 4 /V (b) >>",
        "<< /Type /Annot /Subtype /Widget /FT /Tx /Rect [72 600 300 620] /P 3 0 R /F 4 >>",
        "<< /Type /Annot /Subtype /Widget /FT /Tx /Rect [72 550 300 570] /P 3 0 R /F 4 >>",
        "<< /T (name) /Kids [9 0 R] >>",
        "<< /Type /Annot /Subtype /Widget /FT /Tx /Parent 8 0 R /T (first) /Rect [72 500 300 520] /P 3 0 R /F 4 /V (c) >>",
    });
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};

    const doc = try Document.open(alloc, io, path, null, &err_buf);
    defer doc.deinit();
    const fdf = try doc.exportFormData(alloc, .fdf, "form.pdf");
    defer alloc.free(fdf);
    try std.testing.expect(std.mem.find(u8, fdf, "<< /T (name) /V (a) /Kids [\n<< /T (first) /V (c) >>\n] >>") != null);
    try std.testing.expect(std.mem.find(u8, fdf, "(b)") == null);
    const xfdf = try doc.exportFormData(alloc, .xfdf, "form.pdf");
    defer alloc.free(xfdf);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, xfdf, "<field name=\"\">"));
}

test "imported form data is drawn on pages never shown, and saved so" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);

    const path = tmpPath("trapezist_import_unshown_test.pdf");
    const saved = tmpPath("trapezist_import_unshown_saved_test.pdf");
    try writePdf(io, path, &.{
        "<< /Type /Catalog /Pages 2 0 R /AcroForm << /Fields [5 0 R 6 0 R] /DA (/Helv 0 Tf 0 g) >> >>",
        "<< /Type /Pages /Kids [3 0 R 4 0 R] /Count 2 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Annots [6 0 R] >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Annots [5 0 R] >>",
        "<< /Type /Annot /Subtype /Widget /FT /Tx /T (name) /Rect [72 700 300 720] /P 4 0 R /F 4 /DA (/Helv 12 Tf 0 g) >>",
        "<< /Type /Annot /Subtype /Widget /FT /Btn /T (agree) /Rect [72 650 84 662] /P 3 0 R /F 4 /V /Off /AS /Off /AP << /N << /Yes << >> /Off << >> >> >> >>",
    });
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};
    defer std.Io.Dir.deleteFileAbsolute(io, saved) catch {};

    {
        const doc = try Document.open(alloc, io, path, null, &err_buf);
        defer doc.deinit();
        // A checkbox takes Off or its on state, an empty value as Off
        const got = try doc.importFormData(
            \\<?xml version="1.0" encoding="UTF-8"?>
            \\<xfdf xmlns="http://ns.adobe.com/xfdf/"><fields>
            \\<field name="name"><value>Ada</value></field>
            \\<field name="agree"><value>Maybe</value></field>
            \\</fields></xfdf>
        );
        try std.testing.expectEqual(@as(usize, 1), got.filled);
        try std.testing.expectEqual(@as(usize, 1), got.skipped);
        _ = try doc.importFormData(
            \\<?xml version="1.0" encoding="UTF-8"?>
            \\<xfdf xmlns="http://ns.adobe.com/xfdf/"><fields><field name="agree"><value></value></field></fields></xfdf>
        );
        const fdf = try doc.exportFormData(alloc, .fdf, "form.pdf");
        defer alloc.free(fdf);
        try std.testing.expect(std.mem.find(u8, fdf, "<< /T (agree) /V /Off >>") != null);
        try doc.save(saved, false);
    }
    const doc = try Document.open(alloc, io, saved, null, &err_buf);
    defer doc.deinit();
    const fz = mupdf.context(doc.root_ctx);
    const widget = try mupdf.arrayGet(fz, try pageObjAt(doc, 1, "Annots"), 0);
    const ap = try mupdf.getPath(fz, widget, "AP/N") orelse return error.TestUnexpectedResult;
    const buf = (try mupdf.call(fz, .pdf_load_stream, .{ap})).?;
    defer mc.fz_drop_buffer(fz, buf);
    var data: [*c]u8 = undefined;
    const len = mc.fz_buffer_storage(fz, buf, &data);
    try std.testing.expect(std.mem.find(u8, data[0..len], "(Ada)") != null);
}

test "form data goes out as FDF and XFDF and fills the form back in" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);

    const path = tmpPath("trapezist_form_data_test.pdf");
    try writePdf(io, path, &.{
        "<< /Type /Catalog /Pages 2 0 R /AcroForm << /Fields [4 0 R 5 0 R 6 0 R 7 0 R] /DA (/Helv 0 Tf 0 g) >> >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Annots [8 0 R 5 0 R 6 0 R 9 0 R 10 0 R] >>",
        // A parent field "person" with a text field "name" under it
        "<< /T (person) /Kids [8 0 R] >>",
        "<< /Type /Annot /Subtype /Widget /FT /Btn /T (agree) /Rect [72 650 84 662] /P 3 0 R /F 4 /V /Off /AS /Off /AP << /N << /Yes << >> /Off << >> >> >> >>",
        "<< /Type /Annot /Subtype /Widget /FT /Ch /Ff 131072 /T (country) /Rect [72 600 300 620] /P 3 0 R /F 4 /DA (/Helv 0 Tf 0 g) /Opt [(France) (Spain)] >>",
        "<< /FT /Btn /Ff 49152 /T (size) /V /Off /Kids [9 0 R 10 0 R] >>",
        "<< /Type /Annot /Subtype /Widget /FT /Tx /Parent 4 0 R /T (name) /Rect [72 700 300 720] /P 3 0 R /F 4 /DA (/Helv 0 Tf 0 g) /V (Ada \\(L\\)) >>",
        "<< /Type /Annot /Subtype /Widget /Parent 7 0 R /Rect [72 550 84 562] /P 3 0 R /F 4 /AS /Off /AP << /N << /S << >> /Off << >> >> >> >>",
        "<< /Type /Annot /Subtype /Widget /Parent 7 0 R /Rect [92 550 104 562] /P 3 0 R /F 4 /AS /Off /AP << /N << /L << >> /Off << >> >> >> >>",
    });
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};

    const doc = try Document.open(alloc, io, path, null, &err_buf);
    defer doc.deinit();
    try std.testing.expect(doc.hasFormFields());

    const fdf = try doc.exportFormData(alloc, .fdf, "form.pdf");
    defer alloc.free(fdf);
    try std.testing.expect(std.mem.startsWith(u8, fdf, "%FDF-1.2"));
    try std.testing.expect(std.mem.find(u8, fdf, "<< /T (agree) /V /Off >>") != null);
    try std.testing.expect(std.mem.find(u8, fdf, "<< /T (country) /V () >>") != null);
    try std.testing.expect(std.mem.find(u8, fdf, "<< /T (person) /Kids [\n<< /T (name) /V (Ada \\(L\\)) >>\n] >>") != null);
    const xfdf = try doc.exportFormData(alloc, .xfdf, "form.pdf");
    defer alloc.free(xfdf);
    try std.testing.expect(std.mem.find(u8, xfdf, "<field name=\"person\">\n<field name=\"name\"><value>Ada (L)</value></field>\n</field>") != null);

    // Filled in from another's data, by name; a field the form lacks is skipped
    const other =
        \\<?xml version="1.0" encoding="UTF-8"?>
        \\<xfdf xmlns="http://ns.adobe.com/xfdf/"><fields>
        \\<field name="person"><field name="name"><value>Graçe &amp; co</value></field></field>
        \\<field name="agree"><value>Yes</value></field>
        \\<field name="country"><value>Spain</value></field>
        \\<field name="size"><value>L</value></field>
        \\<field name="missing"><value>x</value></field>
        \\</fields></xfdf>
    ;
    const got = try doc.importFormData(other);
    try std.testing.expectEqual(@as(usize, 4), got.filled);
    try std.testing.expectEqual(@as(usize, 1), got.skipped);

    const again = try doc.exportFormData(alloc, .fdf, "form.pdf");
    defer alloc.free(again);
    try std.testing.expect(std.mem.find(u8, again, "<< /T (agree) /V /Yes >>") != null);
    try std.testing.expect(std.mem.find(u8, again, "<< /T (country) /V (Spain) >>") != null);
    try std.testing.expect(std.mem.find(u8, again, "<< /T (size) /V /L >>") != null);
    for (doc.getPageAnnots(0)) |an| {
        if (an.widget_type == .radiobutton) try std.testing.expectEqualStrings("L", an.contents.?);
    }

    // The FDF taken first puts it back, as one undo step
    const back = try doc.importFormData(fdf);
    try std.testing.expectEqual(@as(usize, 4), back.filled);
    const restored = try doc.exportFormData(alloc, .fdf, "form.pdf");
    defer alloc.free(restored);
    try std.testing.expectEqualStrings(fdf, restored);
    _ = try doc.undo();
    const undone = try doc.exportFormData(alloc, .fdf, "form.pdf");
    defer alloc.free(undone);
    try std.testing.expectEqualStrings(again, undone);

    // Text MuPDF writes in FDF its own way comes back as it was
    _ = try doc.importFormData(fdf);
    _ = try doc.importFormData(again);
    const round = try doc.exportFormData(alloc, .xfdf, "form.pdf");
    defer alloc.free(round);
    try std.testing.expect(std.mem.find(u8, round, "<field name=\"name\"><value>Graçe &amp; co</value></field>") != null);

    try std.testing.expectError(error.FieldFailed, doc.importFormData("hello"));
}

test "a choice field lists what it shows and what it stores, and takes a value" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);

    const path = tmpPath("trapezist_choice_test.pdf");
    try writePdf(io, path, &.{
        "<< /Type /Catalog /Pages 2 0 R /AcroForm << /Fields [4 0 R 5 0 R] /DA (/Helv 0 Tf 0 g) >> >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Annots [4 0 R 5 0 R] >>",
        "<< /Type /Annot /Subtype /Widget /FT /Ch /Ff 131072 /T (Country) /Rect [72 700 300 720] /P 3 0 R /F 4 /DA (/Helv 0 Tf 0 g) /Opt [[(fr) (France)] [(es) (Spain)]] /V (fr) >>",
        "<< /Type /Annot /Subtype /Widget /FT /Ch /T (Size) /Rect [72 600 300 680] /P 3 0 R /F 4 /DA (/Helv 0 Tf 0 g) /Opt [(Small) (Large)] >>",
    });
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};

    const doc = try Document.open(alloc, io, path, null, &err_buf);
    defer doc.deinit();
    const annots = doc.getPageAnnots(0);
    try std.testing.expectEqual(@as(usize, 2), annots.len);
    for (annots) |an| try std.testing.expectEqual(Document.WidgetType.choice, an.widget_type);
    const combo = annots[0].obj_num;
    const list = annots[1].obj_num;
    try std.testing.expectEqualStrings("fr", annots[0].contents.?);
    try std.testing.expectEqual(@as(?[:0]u8, null), annots[1].contents);

    const countries = try doc.choiceOptions(alloc, 0, combo);
    defer Document.freeChoiceOptions(alloc, countries);
    try std.testing.expectEqual(@as(usize, 2), countries.len);
    try std.testing.expectEqualStrings("Spain", countries[1].label);
    try std.testing.expectEqualStrings("es", countries[1].value);
    const sizes = try doc.choiceOptions(alloc, 0, list);
    defer Document.freeChoiceOptions(alloc, sizes);
    try std.testing.expectEqualStrings("Large", sizes[1].label);
    try std.testing.expectEqualStrings("Large", sizes[1].value);

    try doc.setTextWidgetValue(0, combo, countries[1].value);
    try doc.setTextWidgetValue(0, list, sizes[1].value);
    try std.testing.expectEqualStrings("es", doc.getPageAnnots(0)[0].contents.?);
    try std.testing.expectEqualStrings("Large", doc.getPageAnnots(0)[1].contents.?);
    try std.testing.expect(doc.canUndo());
}

test "signatures say who signed, when and why, and whether the file grew since" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);

    // One signed over the first 10 bytes only, one never signed
    const path = tmpPath("trapezist_signature_test.pdf");
    try writePdf(io, path, &.{
        "<< /Type /Catalog /Pages 2 0 R /AcroForm << /Fields [4 0 R 5 0 R] /SigFlags 3 >> >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Annots [4 0 R 5 0 R] >>",
        "<< /Type /Annot /Subtype /Widget /FT /Sig /T (Approval) /Rect [72 700 300 740] /P 3 0 R /F 4 /V 6 0 R >>",
        "<< /Type /Annot /Subtype /Widget /FT /Sig /T (Witness) /Rect [72 600 300 640] /P 3 0 R /F 4 >>",
        "<< /Type /Sig /Filter /Adobe.PPKLite /SubFilter /adbe.pkcs7.detached /ByteRange [0 5 8 2] /Contents <00> /Name (Ada Lovelace) /M (D:20250520123456Z) /Reason (Approved) >>",
    });
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};

    const doc = try Document.open(alloc, io, path, null, &err_buf);
    defer doc.deinit();
    const sigs = try doc.signatures(alloc);
    defer Document.freeSignatures(alloc, sigs);
    try std.testing.expectEqual(@as(usize, 1), sigs.len);
    try std.testing.expectEqualStrings("Approval", sigs[0].field.?);
    try std.testing.expectEqualStrings("Ada Lovelace", sigs[0].signer.?);
    try std.testing.expectEqualStrings("Approved", sigs[0].reason.?);
    try std.testing.expectEqual(@as(?[:0]u8, null), sigs[0].location);
    try std.testing.expectEqual(@as(?i64, 1747744496), sigs[0].date);
    try std.testing.expectEqual(@as(?bool, true), sigs[0].changed);
}

test "a radio button refreshes the pages its group spans" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);

    const path = tmpPath("trapezist_radio_test.pdf");
    try writePdf(io, path, &.{
        "<< /Type /Catalog /Pages 2 0 R /AcroForm << /Fields [5 0 R] >> >>",
        "<< /Type /Pages /Kids [3 0 R 4 0 R] /Count 2 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Annots [6 0 R] >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Annots [7 0 R] >>",
        "<< /FT /Btn /Ff 49152 /T (Size) /V /Off /Kids [6 0 R 7 0 R] >>",
        "<< /Type /Annot /Subtype /Widget /Parent 5 0 R /Rect [72 650 90 668] /P 3 0 R /F 4 /AS /Off /AP << /N << /M 8 0 R /Off 8 0 R >> >> >>",
        "<< /Type /Annot /Subtype /Widget /Parent 5 0 R /Rect [72 650 90 668] /P 4 0 R /F 4 /AS /Off /AP << /N << /L 8 0 R /Off 8 0 R >> >> >>",
        "<< /Type /XObject /Subtype /Form /BBox [0 0 18 18] /Length 0 >> stream\n\nendstream",
    });
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};

    const doc = try Document.open(alloc, io, path, null, &err_buf);
    defer doc.deinit();
    const m = doc.getPageAnnots(0)[0];
    const l = doc.getPageAnnots(1)[0];
    try std.testing.expectEqual(Document.WidgetType.radiobutton, m.widget_type);
    try doc.toggleWidget(0, m.obj_num);
    _ = doc.getPageAnnots(0);
    try doc.toggleWidget(1, l.obj_num);
    // The first page's cached annotations went with the button it unchose
    try std.testing.expect(doc.cachedPageAnnots(0) == null);
    try std.testing.expectEqual(Document.Changed.any, try doc.undo());
}

test "annotations and form fields are listed together, bottom to top as /Annots has them" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);

    // Stamps under and over a field
    const path = tmpPath("trapezist_annot_order_test.pdf");
    try writePdf(io, path, &.{
        "<< /Type /Catalog /Pages 2 0 R /AcroForm << /Fields [5 0 R] >> >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Annots [4 0 R 5 0 R 6 0 R] >>",
        "<< /Type /Annot /Subtype /Stamp /Rect [72 600 200 700] /P 3 0 R >>",
        "<< /Type /Annot /Subtype /Widget /FT /Btn /Ff 65536 /T (Photo) /Rect [72 600 200 700] /P 3 0 R /F 4 >>",
        "<< /Type /Annot /Subtype /Stamp /Rect [80 610 190 690] /P 3 0 R >>",
    });
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};

    const doc = try Document.open(alloc, io, path, null, &err_buf);
    defer doc.deinit();
    const annots = doc.getPageAnnots(0);
    try std.testing.expectEqual(@as(usize, 3), annots.len);
    for (annots, [_]i32{ 4, 5, 6 }, [_]AnnotType{ .stamp, .widget, .stamp }) |a, num, kind| {
        try std.testing.expectEqual(num, a.obj_num);
        try std.testing.expectEqual(kind, a.annot_type);
    }
}

fn expectMarked(doc: *Document, page_index: usize, expected: []const []const u8) !void {
    const marked = try doc.markedTexts(std.testing.allocator, page_index);
    defer Document.freeMarkedTexts(std.testing.allocator, marked);
    try std.testing.expectEqual(expected.len, marked.len);
    for (expected, marked) |e, m| try std.testing.expectEqualStrings(e, m.text);
}

test "a highlight is listed with the text it marks, its colour and its kind" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);

    const path = tmpPath("trapezist_marked_text_test.pdf");
    const content = "BT /F1 24 Tf 72 700 Td (Secret) Tj 228 0 Td (Public) Tj ET";
    try writePdf(io, path, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Contents 4 0 R /Resources << /Font << /F1 5 0 R >> >> >>",
        std.fmt.comptimePrint("<< /Length {d} >> stream\n{s}\nendstream", .{ content.len, content }),
        "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
    });
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};

    const doc = try Document.open(alloc, io, path, null, &err_buf);
    defer doc.deinit();
    // "Secret" at (72, 92) in MuPDF page space
    _ = try doc.addTextMarkup(0, .highlight, &.{.{ .x0 = 70, .y0 = 70, .x1 = 150, .y1 = 100 }}, .{ 1.0, 0.9, 0.2 });
    const annots = doc.getPageAnnots(0);
    try std.testing.expectEqual(@as(usize, 1), annots.len);
    try std.testing.expectEqual(AnnotType.highlight, annots[0].annot_type);
    try std.testing.expect(annots[0].has_color);
    try expectMarked(doc, 0, &.{"Secret"});
    try std.testing.expect(annots[0].author == null);

    // The other kinds of markup, listed by their own names
    const struck = try doc.addTextMarkup(0, .strike_out, &.{.{ .x0 = 298, .y0 = 70, .x1 = 380, .y1 = 100 }}, .{ 0.9, 0.1, 0.1 });
    const listed = doc.getPageAnnots(0);
    try std.testing.expectEqual(@as(usize, 2), listed.len);
    try std.testing.expectEqual(struck, listed[1].obj_num);
    try std.testing.expectEqual(AnnotType.strike_out, listed[1].annot_type);
    try expectMarked(doc, 0, &.{ "Secret", "Public" });

    // Recoloured, then turned into an underline, in one undo step
    const red = try doc.remark(0, struck, .strike_out, .{ 0.2, 0.8, 0.4 }, true);
    try std.testing.expectEqual(struck, red);
    const under = try doc.remark(0, red, .underline, .{ 0.2, 0.8, 0.4 }, true);
    const relisted = doc.getPageAnnots(0);
    try std.testing.expectEqual(@as(usize, 2), relisted.len);
    try std.testing.expectEqual(under, relisted[1].obj_num);
    try std.testing.expectEqual(AnnotType.underline, relisted[1].annot_type);
    try expectMarked(doc, 0, &.{ "Secret", "Public" });
    _ = try doc.undo();
    try std.testing.expectEqual(@as(usize, 1), doc.getPageAnnots(0).len);

    // Author set once a name is given
    Document.setAnnotAuthor("Ada Lovelace");
    defer Document.setAnnotAuthor("");
    _ = try doc.addTextMarkup(0, .highlight, &.{.{ .x0 = 298, .y0 = 70, .x1 = 380, .y1 = 100 }}, .{ 1.0, 0.9, 0.2 });
    const signed = doc.getPageAnnots(0);
    try std.testing.expectEqual(@as(usize, 2), signed.len);
    try std.testing.expectEqualStrings("Ada Lovelace", signed[1].author.?);
    try expectMarked(doc, 0, &.{ "Secret", "Public" });
}

test "a note is put on a page, kept on it, and given new text" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);

    const path = tmpPath("trapezist_note_test.pdf");
    try writeBlankPdf(io, path, 1);
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};

    const doc = try Document.open(alloc, io, path, null, &err_buf);
    defer doc.deinit();
    // At the right edge, the icon is kept on the page
    const size = doc.page_sizes[0];
    const obj = try doc.addNote(0, size.width, 100, .{ 0.96, 0.83, 0.18 }, "First");
    var a = doc.getPageAnnots(0)[0];
    try std.testing.expectEqual(obj, a.obj_num);
    try std.testing.expectEqual(AnnotType.note, a.annot_type);
    try std.testing.expect(a.annot_type.can(.move));
    try std.testing.expectEqualStrings("First", a.contents.?);
    try std.testing.expect(a.modified > 0);
    try std.testing.expect(a.rect.x1 <= size.width + 0.5);
    try std.testing.expectApproxEqAbs(@as(f32, 100), a.rect.y0, 0.5);

    try doc.setAnnotContents(0, obj, "Second\nline", false);
    a = doc.getPageAnnots(0)[0];
    try std.testing.expectEqualStrings("Second\nline", a.contents.?);
    try std.testing.expect(doc.canUndo());
    _ = try doc.undo();
    try std.testing.expectEqualStrings("First", doc.getPageAnnots(0)[0].contents.?);
}

test "a note is answered, and its replies go with it" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);

    const path = tmpPath("trapezist_reply_test.pdf");
    try writeBlankPdf(io, path, 1);
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};

    const doc = try Document.open(alloc, io, path, null, &err_buf);
    defer doc.deinit();
    const note = try doc.addNote(0, 100, 100, .{ 0.96, 0.83, 0.18 }, "Why?");
    const reply = try doc.addReply(0, note, "Because.", false);
    const again = try doc.addReply(0, reply, "Ah.", true);
    const annots = doc.getPageAnnots(0);
    try std.testing.expectEqual(@as(usize, 3), annots.len);
    try std.testing.expectEqual(@as(i32, 0), annots[0].in_reply_to);
    try std.testing.expectEqual(note, annots[1].in_reply_to);
    try std.testing.expectEqualStrings("Because.", annots[1].contents.?);
    try std.testing.expectEqual(AnnotType.note, annots[1].annot_type);
    try std.testing.expectEqual(reply, annots[2].in_reply_to);
    try std.testing.expectEqual(again, annots[2].obj_num);

    // Both replies were one step
    _ = try doc.undo();
    try std.testing.expectEqual(@as(usize, 1), doc.getPageAnnots(0).len);
    _ = try doc.redo();

    // Deleting a reply also deletes its reply, merged into the last edit
    try doc.setAnnotContents(0, note, "Why not?", false);
    try doc.deleteAnnot(0, reply, true);
    try std.testing.expectEqual(@as(usize, 1), doc.getPageAnnots(0).len);
    _ = try doc.undo();
    try std.testing.expectEqual(@as(usize, 3), doc.getPageAnnots(0).len);
    try std.testing.expectEqualStrings("Why?", doc.getPageAnnots(0)[0].contents.?);
    _ = try doc.redo();

    try doc.deleteAnnot(0, note, false);
    try std.testing.expectEqual(@as(usize, 0), doc.getPageAnnots(0).len);
}

test "shapes are drawn, moved, resized and restyled" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);

    const path = tmpPath("trapezist_shape_test.pdf");
    try writeBlankPdf(io, path, 1);
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};

    const doc = try Document.open(alloc, io, path, null, &err_buf);
    defer doc.deinit();
    const red = [3]f32{ 0.88, 0.11, 0.14 };
    const box = try doc.addShape(0, .rectangle, .{ .x = 200, .y = 300 }, .{ .x = 100, .y = 200 }, red, 2);
    const ring = try doc.addShape(0, .ellipse, .{ .x = 300, .y = 300 }, .{ .x = 400, .y = 350 }, red, 2);
    const arrow = try doc.addShape(0, .arrow, .{ .x = 100, .y = 500 }, .{ .x = 300, .y = 400 }, red, 3);
    var annots = doc.getPageAnnots(0);
    try std.testing.expectEqual(@as(usize, 3), annots.len);
    for (annots, [_]AnnotType{ .square, .circle, .line }) |a, t| {
        try std.testing.expectEqual(t, a.annot_type);
        try std.testing.expect(a.annot_type.can(.move));
    }
    // Normalized box, whichever way it was drawn
    try std.testing.expect(annots[0].rect.x0 <= 100.5 and annots[0].rect.x1 >= 199.5);
    try std.testing.expect(annots[0].rect.y0 <= 200.5 and annots[0].rect.y1 >= 299.5);
    try std.testing.expectApproxEqAbs(@as(f32, 3), annots[2].border_width, 0.01);
    // The arrow spans its ends, and its head
    try std.testing.expect(annots[2].rect.x0 <= 100 and annots[2].rect.x1 >= 300);

    try doc.transformAnnot(0, arrow, mupdf.translate(10, 20), 1.0, false);
    annots = doc.getPageAnnots(0);
    try std.testing.expect(annots[2].rect.x0 <= 110 and annots[2].rect.x1 >= 310);
    try std.testing.expect(annots[2].rect.y0 <= 420 and annots[2].rect.y1 >= 520);
    try std.testing.expect(annots[2].rect.x0 > 100);

    // Scaled 2x, line width included
    try doc.transformAnnot(0, ring, mupdf.scaleAbout(2, 2, 300, 300), 2.0, false);
    try doc.setAnnotStyle(0, box, null, 5, false);
    annots = doc.getPageAnnots(0);
    try std.testing.expect(annots[1].rect.x1 >= 499);
    try std.testing.expectApproxEqAbs(@as(f32, 4), annots[1].border_width, 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 5), annots[0].border_width, 0.01);
}

test "polygons are drawn, and a rectangle turned becomes one, keeping its replies" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);

    const path = tmpPath("trapezist_polygon_test.pdf");
    try writeBlankPdf(io, path, 1);
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};

    const doc = try Document.open(alloc, io, path, null, &err_buf);
    defer doc.deinit();
    const blue = [3]f32{ 0.21, 0.52, 0.89 };
    const tri = try doc.addPolygon(0, &.{ .{ .x = 100, .y = 100 }, .{ .x = 200, .y = 100 }, .{ .x = 150, .y = 180 } }, blue, 2);
    var a = doc.getPageAnnots(0)[0];
    try std.testing.expectEqual(tri, a.obj_num);
    try std.testing.expectEqual(AnnotType.polygon, a.annot_type);
    try std.testing.expect(a.rect.x0 <= 100 and a.rect.x1 >= 200 and a.rect.y1 >= 180);
    try doc.transformAnnot(0, tri, mupdf.translate(50, 0), 1.0, false);
    a = doc.getPageAnnots(0)[0];
    try std.testing.expect(a.rect.x0 > 140 and a.rect.x1 >= 250);

    const box = try doc.addShape(0, .rectangle, .{ .x = 300, .y = 300 }, .{ .x = 400, .y = 340 }, blue, 2);
    _ = try doc.addReply(0, box, "Turn it", false);
    // A quarter turn about its centre swaps width and height
    try doc.transformAnnot(0, box, mupdf.rotateAbout(90.0, 350, 320), 1.0, false);
    const annots = doc.getPageAnnots(0);
    try std.testing.expectEqual(@as(usize, 3), annots.len);
    try std.testing.expectEqual(box, annots[1].obj_num);
    try std.testing.expectEqual(AnnotType.polygon, annots[1].annot_type);
    try std.testing.expect(annots[1].rect.y1 - annots[1].rect.y0 > 95);
    try std.testing.expect(annots[1].rect.x1 - annots[1].rect.x0 < 50);
    try std.testing.expectEqual(box, annots[2].in_reply_to);
}

test "a caret marks where text goes, and says what" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);

    const path = tmpPath("trapezist_caret_test.pdf");
    try writeBlankPdf(io, path, 1);
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};

    const doc = try Document.open(alloc, io, path, null, &err_buf);
    defer doc.deinit();
    const obj = try doc.addCaret(0, .{ .x0 = 100, .y0 = 200, .x1 = 106, .y1 = 206 }, .{ 0.21, 0.52, 0.89 });
    try doc.setAnnotContents(0, obj, "not ", true);
    const a = doc.getPageAnnots(0)[0];
    try std.testing.expectEqual(AnnotType.caret, a.annot_type);
    try std.testing.expectEqualStrings("not ", a.contents.?);
    // MuPDF adds padding
    try std.testing.expect(a.rect.x0 <= 100 and a.rect.x1 >= 106);
    try std.testing.expect(a.rect.y0 <= 200 and a.rect.y1 >= 206);
    try std.testing.expect(a.rect.x1 - a.rect.x0 < 30);
    // Added and said in one step
    _ = try doc.undo();
    try std.testing.expectEqual(@as(usize, 0), doc.getPageAnnots(0).len);
}

test "an image is put on a page as a stamp, scaled down to fit and kept on the page" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);

    const pdf_path = tmpPath("trapezist_stamp_test.pdf");
    const img_path = tmpPath("trapezist_stamp_test.ppm");
    try writeBlankPdf(io, pdf_path, 1);
    defer std.Io.Dir.deleteFileAbsolute(io, pdf_path) catch {};
    // 400 x 200 pixels of red
    try writePpm(alloc, io, img_path, 400, 200, .{ 255, 0, 0 });
    defer std.Io.Dir.deleteFileAbsolute(io, img_path) catch {};

    const doc = try Document.open(alloc, io, pdf_path, null, &err_buf);
    defer doc.deinit();
    // Near the right edge, at most 100pt wide: proportions kept, moved onto the page
    const size = doc.page_sizes[0];
    const obj = try doc.addImageStamp(0, img_path, size.width - 10, 50, 100, 300);
    const annots = doc.getPageAnnots(0);
    try std.testing.expectEqual(@as(usize, 1), annots.len);
    const a = annots[0];
    try std.testing.expectEqual(obj, a.obj_num);
    try std.testing.expectEqual(AnnotType.stamp, a.annot_type);
    try std.testing.expect(a.annot_type.can(.move));
    try std.testing.expectEqualStrings("trapezist_stamp_test.ppm", a.contents.?);
    try std.testing.expectApproxEqAbs(@as(f32, 100), a.rect.x1 - a.rect.x0, 1.0);
    try std.testing.expectApproxEqAbs(@as(f32, 50), a.rect.y1 - a.rect.y0, 1.0);
    try std.testing.expect(a.rect.x1 <= size.width + 0.5);
    try std.testing.expectApproxEqAbs(@as(f32, 50), a.rect.y0, 1.0);

    // A square image: same width and corner, height equal to width
    const square_path = tmpPath("trapezist_stamp_square.ppm");
    try writePpm(alloc, io, square_path, 10, 10, .{ 0, 0, 255 });
    defer std.Io.Dir.deleteFileAbsolute(io, square_path) catch {};
    const before = a.rect;
    try doc.setStampImage(0, obj, square_path);
    const changed = doc.getPageAnnots(0)[0];
    try std.testing.expectEqual(obj, changed.obj_num);
    try std.testing.expectEqualStrings("trapezist_stamp_square.ppm", changed.contents.?);
    try std.testing.expectApproxEqAbs(before.x0, changed.rect.x0, 0.5);
    try std.testing.expectApproxEqAbs(before.y0, changed.rect.y0, 0.5);
    try std.testing.expectApproxEqAbs(changed.rect.x1 - changed.rect.x0, changed.rect.y1 - changed.rect.y0, 0.5);
}

test "compress writes a copy of the file and leaves the open document alone" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);

    const src_path = tmpPath("trapezist_compress_test_src.pdf");
    const dst_path = tmpPath("trapezist_compress_test_dst.pdf");
    const saved_path = tmpPath("trapezist_compress_test_saved.pdf");
    try writeBlankPdf(io, src_path, 2);
    defer std.Io.Dir.deleteFileAbsolute(io, saved_path) catch {};
    defer std.Io.Dir.deleteFileAbsolute(io, src_path) catch {};
    defer std.Io.Dir.deleteFileAbsolute(io, dst_path) catch {};

    {
        const doc = try Document.open(alloc, io, src_path, null, &err_buf);
        defer doc.deinit();
        _ = try doc.addFreeText(0, .{ .x0 = 72.0, .y0 = 100.0, .x1 = 260.0, .y1 = 130.0 }, "Kept", .sans, 12.0, .{ 0, 0, 0 });
        try doc.save(src_path, true);
        _ = try doc.addFreeText(0, .{ .x0 = 72.0, .y0 = 200.0, .x1 = 260.0, .y1 = 230.0 }, "Unsaved", .sans, 12.0, .{ 0, 0, 0 });
        try doc.rewrite(src_path, dst_path, null, .{ .compress = .{
            .garbage = 4,
            .max_effort = true,
            .clean_content = true,
            .sanitize = true,
            .subset_fonts = true,
            .image_dpi = 72,
            .jpeg_quality = 50,
        } });
        // Untouched, with its unsaved change
        try std.testing.expect(doc.hasUnsavedChanges());
        try std.testing.expectEqual(@as(usize, 2), doc.getPageAnnots(0).len);
        try doc.save(saved_path, false);
    }
    {
        const saved = try Document.open(alloc, io, saved_path, null, &err_buf);
        defer saved.deinit();
        try std.testing.expectEqual(@as(usize, 2), saved.getPageAnnots(0).len);
    }

    const copy = try Document.open(alloc, io, dst_path, null, &err_buf);
    defer copy.deinit();
    try std.testing.expectEqual(@as(usize, 2), copy.pageCount());
    try std.testing.expectEqual(@as(usize, 1), copy.getPageAnnots(0).len);
}

test "a signature is put on a page as a stamp named Signature" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);

    const pdf_path = tmpPath("trapezist_signature_stamp_test.pdf");
    const img_path = tmpPath("trapezist_signature_test.ppm");
    try writeBlankPdf(io, pdf_path, 1);
    defer std.Io.Dir.deleteFileAbsolute(io, pdf_path) catch {};
    // 300 x 100 pixels of black
    try writePpm(alloc, io, img_path, 300, 100, .{ 0, 0, 0 });
    defer std.Io.Dir.deleteFileAbsolute(io, img_path) catch {};

    const doc = try Document.open(alloc, io, pdf_path, null, &err_buf);
    defer doc.deinit();
    const obj = try doc.addSignature(0, img_path, 72, 72, 150, 100, null);
    const a = doc.getPageAnnots(0)[0];
    try std.testing.expectEqual(obj, a.obj_num);
    try std.testing.expectEqual(AnnotType.stamp, a.annot_type);
    try std.testing.expectEqualStrings("Signature", a.contents.?);
    try std.testing.expectApproxEqAbs(@as(f32, 150), a.rect.x1 - a.rect.x0, 1.0);
    try std.testing.expectApproxEqAbs(@as(f32, 50), a.rect.y1 - a.rect.y0, 1.0);
}

test "a picture turns about its centre, keeps its size when moved, and turns back" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);

    const pdf_path = tmpPath("trapezist_turn_stamp_test.pdf");
    const img_path = tmpPath("trapezist_turn_stamp_test.ppm");
    try writeBlankPdf(io, pdf_path, 1);
    defer std.Io.Dir.deleteFileAbsolute(io, pdf_path) catch {};
    // 200 x 100 pixels
    try writePpm(alloc, io, img_path, 200, 100, .{ 0, 0, 0 });
    defer std.Io.Dir.deleteFileAbsolute(io, img_path) catch {};

    const doc = try Document.open(alloc, io, pdf_path, null, &err_buf);
    defer doc.deinit();
    const obj = try doc.addSignature(0, img_path, 100, 100, 200, 100, null);
    const r0 = doc.getPageAnnots(0)[0].rect;
    try std.testing.expectApproxEqAbs(@as(f32, 200), r0.x1 - r0.x0, 0.5);
    try std.testing.expectApproxEqAbs(@as(f32, 100), r0.y1 - r0.y0, 0.5);
    const cx = (r0.x0 + r0.x1) / 2;
    const cy = (r0.y0 + r0.y1) / 2;

    // A quarter turn: 100 wide, 200 high, about the same centre
    try doc.transformAnnot(0, obj, mupdf.rotateAbout(90.0, cx, cy), 1.0, false);
    const r1 = doc.getPageAnnots(0)[0].rect;
    try std.testing.expectApproxEqAbs(@as(f32, 100), r1.x1 - r1.x0, 0.5);
    try std.testing.expectApproxEqAbs(@as(f32, 200), r1.y1 - r1.y0, 0.5);
    try std.testing.expectApproxEqAbs(cx, (r1.x0 + r1.x1) / 2, 0.5);
    try std.testing.expectApproxEqAbs(cy, (r1.y0 + r1.y1) / 2, 0.5);

    // Moved, it stays as turned
    try doc.transformAnnot(0, obj, mupdf.translate(10, 20), 1.0, false);
    const r2 = doc.getPageAnnots(0)[0].rect;
    try std.testing.expectApproxEqAbs(@as(f32, 100), r2.x1 - r2.x0, 0.5);
    try std.testing.expectApproxEqAbs(@as(f32, 200), r2.y1 - r2.y0, 0.5);
    try std.testing.expectApproxEqAbs(r1.x0 + 10, r2.x0, 0.5);

    // Turned back, it is upright and as it was
    try doc.transformAnnot(0, obj, mupdf.rotateAbout(-90.0, cx + 10, cy + 20), 1.0, false);
    const r3 = doc.getPageAnnots(0)[0].rect;
    try std.testing.expectApproxEqAbs(@as(f32, 200), r3.x1 - r3.x0, 0.5);
    try std.testing.expectApproxEqAbs(@as(f32, 100), r3.y1 - r3.y0, 0.5);
}

test "protecting asks for the password to open, and removing it takes it away" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);

    const src_path = tmpPath("trapezist_protect_test_src.pdf");
    const locked_path = tmpPath("trapezist_protect_test_locked.pdf");
    const open_path = tmpPath("trapezist_protect_test_open.pdf");
    try writeBlankPdf(io, src_path, 1);
    defer std.Io.Dir.deleteFileAbsolute(io, src_path) catch {};
    defer std.Io.Dir.deleteFileAbsolute(io, locked_path) catch {};
    defer std.Io.Dir.deleteFileAbsolute(io, open_path) catch {};

    {
        const doc = try Document.open(alloc, io, src_path, null, &err_buf);
        defer doc.deinit();
        try std.testing.expect(!doc.isEncrypted());
        try doc.rewrite(src_path, locked_path, null, .{ .encryption = .{ .protect = .{
            .user_password = "sesame",
            .owner_password = "owner",
            .allow = .{ .copy = false },
        } } });
    }
    try expectOpenError(OpenError.NeedsPassword, Document.open(alloc, io, locked_path, null, &err_buf));
    try expectOpenError(OpenError.NeedsPassword, Document.open(alloc, io, locked_path, "wrong", &err_buf));
    {
        const doc = try Document.open(alloc, io, locked_path, "sesame", &err_buf);
        defer doc.deinit();
        try std.testing.expect(doc.isEncrypted());
        var buf: [128]u8 = undefined;
        try std.testing.expect(std.mem.find(u8, doc.metadata("encryption", &buf).?, "AES") != null);
        // Other rewrites keep it
        try doc.rewrite(locked_path, open_path, "sesame", .{});
    }
    try expectOpenError(OpenError.NeedsPassword, Document.open(alloc, io, open_path, null, &err_buf));
    {
        const doc = try Document.open(alloc, io, locked_path, "owner", &err_buf);
        defer doc.deinit();
        // Restrictions apply with only the user password
        try std.testing.expect(!try doc.isUnrestricted(locked_path, "sesame"));
        try std.testing.expectError(error.RewriteFailed, doc.rewrite(locked_path, open_path, "sesame", .{ .encryption = .remove }));
        try std.testing.expectError(error.RewriteFailed, doc.rewrite(locked_path, open_path, "sesame", .{ .encryption = .{ .protect = .{ .user_password = "x" } } }));
        try std.testing.expect(try doc.isUnrestricted(locked_path, "owner"));
        try doc.rewrite(locked_path, open_path, "owner", .{ .encryption = .remove });
    }
    const doc = try Document.open(alloc, io, open_path, null, &err_buf);
    defer doc.deinit();
    try std.testing.expect(!doc.isEncrypted());
    // With only a user password, it is also the owner password
    try doc.rewrite(open_path, locked_path, null, .{ .encryption = .{ .protect = .{ .user_password = "sesame" } } });
    try std.testing.expect(try doc.isUnrestricted(locked_path, "sesame"));
}

test "compressing to grayscale turns the page's colors gray" {
    if (!mupdf.can_recolor) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);

    const src_path = tmpPath("trapezist_gray_test_src.pdf");
    const dst_path = tmpPath("trapezist_gray_test_dst.pdf");
    defer std.Io.Dir.deleteFileAbsolute(io, src_path) catch {};
    defer std.Io.Dir.deleteFileAbsolute(io, dst_path) catch {};
    const red = "1 0 0 rg 0 0 612 792 re f";
    try writePdf(io, src_path, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [ 3 0 R ] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Contents 4 0 R >>",
        std.fmt.comptimePrint("<< /Length {d} >> stream\n{s}\nendstream", .{ red.len, red }),
    });

    const Pixel = struct {
        fn middle(doc: *Document) ![3]u8 {
            const px = doc.renderPageForPrint(0, 0.1, 0) orelse return error.RenderFailed;
            defer px.deinit();
            const at: usize = @intCast(@divTrunc(px.height, 2) * px.stride + @divTrunc(px.width, 2) * 4);
            return px.samples[at..][0..3].*;
        }
    };
    const doc = try Document.open(alloc, io, src_path, null, &err_buf);
    defer doc.deinit();
    const before = try Pixel.middle(doc);
    try std.testing.expect(before[0] != before[2]);
    try doc.rewrite(src_path, dst_path, null, .{ .compress = .{ .grayscale = true } });

    const gray = try Document.open(alloc, io, dst_path, null, &err_buf);
    defer gray.deinit();
    const after = try Pixel.middle(gray);
    try std.testing.expectEqual(after[0], after[1]);
    try std.testing.expectEqual(after[1], after[2]);
}

test "exporting writes each page as an image, and the text as text" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);

    const src_path = tmpPath("trapezist_export_test.pdf");
    const text_path = tmpPath("trapezist_export_test.txt");
    const docx_path = tmpPath("trapezist_export_test.docx");
    const png_pattern = tmpPath("trapezist_export_test-%d.png");
    const pngs = [_][]const u8{ tmpPath("trapezist_export_test-1.png"), tmpPath("trapezist_export_test-2.png") };
    const svg_pattern = tmpPath("trapezist_export_test-%d.svg");
    const svgs = [_][]const u8{ tmpPath("trapezist_export_test-1.svg"), tmpPath("trapezist_export_test-2.svg") };
    const hello = "BT /F1 24 Tf 72 700 Td (Hello export) Tj ET";
    try writePdf(io, src_path, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [ 3 0 R 6 0 R ] /Count 2 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Contents 4 0 R /Resources << /Font << /F1 5 0 R >> >> >>",
        std.fmt.comptimePrint("<< /Length {d} >> stream\n{s}\nendstream", .{ hello.len, hello }),
        "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] >>",
    });
    defer for ([_][]const u8{ src_path, text_path, docx_path } ++ pngs ++ svgs) |p| std.Io.Dir.deleteFileAbsolute(io, p) catch {};

    const doc = try Document.open(alloc, io, src_path, null, &err_buf);
    defer doc.deinit();
    for ([_]struct { [:0]const u8, Document.Files.Conversion }{
        .{ png_pattern, .{ .format = .png, .dpi = 36 } },
        .{ svg_pattern, .{ .format = .svg } },
        .{ text_path, .{ .format = .text } },
        .{ docx_path, .{ .format = .docx } },
    }) |job| {
        const ex = try doc.exportBegin(job[0], job[1]);
        for (0..doc.pageCount()) |i| doc.exportPage(ex, i) catch |err| {
            doc.exportAbandon(ex);
            return err;
        };
        try doc.exportEnd(ex);
    }

    for (pngs) |p| {
        const png = try std.Io.Dir.cwd().readFileAlloc(io, p, alloc, .limited(1 << 20));
        defer alloc.free(png);
        try std.testing.expect(std.mem.startsWith(u8, png, "\x89PNG"));
    }
    for (svgs) |p| {
        const svg = try std.Io.Dir.cwd().readFileAlloc(io, p, alloc, .limited(1 << 20));
        defer alloc.free(svg);
        try std.testing.expect(std.mem.find(u8, svg, "<svg") != null);
    }
    const text = try std.Io.Dir.cwd().readFileAlloc(io, text_path, alloc, .limited(1 << 20));
    defer alloc.free(text);
    try std.testing.expect(std.mem.find(u8, text, "Hello export") != null);
    const docx = try std.Io.Dir.cwd().readFileAlloc(io, docx_path, alloc, .limited(1 << 20));
    defer alloc.free(docx);
    try std.testing.expect(std.mem.startsWith(u8, docx, "PK"));
}

test "cropping trims the pages to what is drawn on them, and undoing brings them back" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);

    const path = tmpPath("trapezist_crop_test.pdf");
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};
    const small = "0 g 100 100 100 100 re f";
    const wide = "0 g 50 300 400 50 re f";
    try writePdf(io, path, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [ 3 0 R 5 0 R 7 0 R ] /Count 3 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Contents 4 0 R >>",
        std.fmt.comptimePrint("<< /Length {d} >> stream\n{s}\nendstream", .{ small.len, small }),
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Contents 6 0 R >>",
        std.fmt.comptimePrint("<< /Length {d} >> stream\n{s}\nendstream", .{ wide.len, wide }),
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] >>",
    });
    const doc = try Document.open(alloc, io, path, null, &err_buf);
    defer doc.deinit();
    const near = struct {
        fn f(want: f64, got: f64) !void {
            try std.testing.expectApproxEqAbs(want, got, 3);
        }
    }.f;

    try doc.cropPages(&.{ 0, 1, 2 }, .{ .margin = 10 });
    try near(120, doc.page_sizes[0].width);
    try near(120, doc.page_sizes[0].height);
    try near(420, doc.page_sizes[1].width);
    try near(70, doc.page_sizes[1].height);
    // Blank, so left whole
    try near(612, doc.page_sizes[2].width);

    // Recropping measures the whole page, not the cropped area
    try doc.cropPages(&.{ 0, 1 }, .{ .margin = 10, .same_size = true });
    try near(420, doc.page_sizes[0].width);
    try near(270, doc.page_sizes[0].height);
    try near(420, doc.page_sizes[1].width);

    {
        const cropped = try doc.croppedPages(alloc);
        defer alloc.free(cropped);
        try std.testing.expectEqualSlices(bool, &.{ true, true, false }, cropped);
    }
    try doc.cropPages(&.{0}, .{ .full = true, .margin = 0 });
    try near(612, doc.page_sizes[0].width);
    try near(792, doc.page_sizes[0].height);
    {
        const cropped = try doc.croppedPages(alloc);
        defer alloc.free(cropped);
        try std.testing.expectEqualSlices(bool, &.{ false, true, false }, cropped);
    }

    // From the whole page, inset by the margin
    try doc.cropPages(&.{0}, .{ .full = true, .margin = 36 });
    try near(540, doc.page_sizes[0].width);
    try near(720, doc.page_sizes[0].height);

    _ = try doc.undo();
    _ = try doc.undo();
    try near(420, doc.page_sizes[0].width);
    _ = try doc.undo();
    _ = try doc.undo();
    try near(612, doc.page_sizes[1].width);
    try near(792, doc.page_sizes[1].height);
}

test "repairing a broken file writes a whole one" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);

    const src_path = tmpPath("trapezist_repair_test_src.pdf");
    const dst_path = tmpPath("trapezist_repair_test_dst.pdf");
    defer std.Io.Dir.deleteFileAbsolute(io, src_path) catch {};
    defer std.Io.Dir.deleteFileAbsolute(io, dst_path) catch {};
    // No xref table or startxref
    {
        const file = try std.Io.Dir.createFileAbsolute(io, src_path, .{});
        defer file.close(io);
        try file.writeStreamingAll(io,
            \\%PDF-1.4
            \\1 0 obj << /Type /Catalog /Pages 2 0 R >> endobj
            \\2 0 obj << /Type /Pages /Kids [ 3 0 R ] /Count 1 >> endobj
            \\3 0 obj << /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] >> endobj
            \\trailer << /Root 1 0 R >>
            \\%%EOF
            \\
        );
    }

    const doc = try Document.open(alloc, io, src_path, null, &err_buf);
    defer doc.deinit();
    try std.testing.expect(try doc.needsRepair(src_path, null));
    try doc.rewrite(src_path, dst_path, null, .{});
    try std.testing.expect(!try doc.needsRepair(dst_path, null));
    const fixed = try Document.open(alloc, io, dst_path, null, &err_buf);
    defer fixed.deinit();
    try std.testing.expectEqual(@as(usize, 1), fixed.pageCount());
}

test "repairing redraws form fields that have a value but no appearance" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);

    const src_path = tmpPath("trapezist_redraw_test_src.pdf");
    const dst_path = tmpPath("trapezist_redraw_test_dst.pdf");
    defer std.Io.Dir.deleteFileAbsolute(io, src_path) catch {};
    defer std.Io.Dir.deleteFileAbsolute(io, dst_path) catch {};
    try writePdf(io, src_path, &.{
        "<< /Type /Catalog /Pages 2 0 R /AcroForm << /Fields [ 4 0 R ] /DA (/Helv 12 Tf 0 g) >> >>",
        "<< /Type /Pages /Kids [ 3 0 R ] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Annots [ 4 0 R ] >>",
        "<< /Type /Annot /Subtype /Widget /FT /Tx /T (name) /V (Filled) /Rect [72 700 300 720] /P 3 0 R >>",
    });

    const doc = try Document.open(alloc, io, src_path, null, &err_buf);
    defer doc.deinit();
    try doc.rewrite(src_path, dst_path, null, .{ .redraw_fields = true });

    const file = try std.Io.Dir.cwd().readFileAlloc(io, dst_path, alloc, .limited(1 << 20));
    defer alloc.free(file);
    try std.testing.expect(std.mem.find(u8, file, "/AP") != null);
}

test "flattening draws the annotations into the page, where they are no longer annotations" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);

    const src_path = tmpPath("trapezist_flatten_test_src.pdf");
    const dst_path = tmpPath("trapezist_flatten_test_dst.pdf");
    try writeBlankPdf(io, src_path, 1);
    defer std.Io.Dir.deleteFileAbsolute(io, src_path) catch {};
    defer std.Io.Dir.deleteFileAbsolute(io, dst_path) catch {};

    {
        const doc = try Document.open(alloc, io, src_path, null, &err_buf);
        defer doc.deinit();
        _ = try doc.addFreeText(0, .{ .x0 = 72.0, .y0 = 100.0, .x1 = 260.0, .y1 = 130.0 }, "Flattened", .sans, 12.0, .{ 0, 0, 0 });
        try doc.save(src_path, true);
        try doc.rewrite(src_path, dst_path, null, .{ .bake_annots = true, .bake_widgets = true });
    }

    const flat = try Document.open(alloc, io, dst_path, null, &err_buf);
    defer flat.deinit();
    try std.testing.expectEqual(@as(usize, 0), flat.getPageAnnots(0).len);
    // Its text is now the page's own
    var hits: std.ArrayList(SearchMatch) = .empty;
    defer {
        for (hits.items) |hit| hit.deinit(alloc);
        hits.deinit(alloc);
    }
    try flat.searchPage(alloc, 0, "Flattened", .{}, &hits);
    try std.testing.expect(hits.items.len > 0);
}

test "bookmarks are written as one undo step each, keeping what else an item holds" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    const bookmarks = @import("../bookmarks.zig");
    var err_buf: [256]u8 = @splat(0);

    const path = tmpPath("trapezist_bookmarks_test.pdf");
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};
    try writePdf(io, path, &.{
        "<< /Type /Catalog /Pages 2 0 R /Outlines 6 0 R >>",
        "<< /Type /Pages /Kids [ 3 0 R 4 0 R 5 0 R ] /Count 3 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] >>",
        "<< /Type /Outlines /First 7 0 R /Last 7 0 R /Count 1 >>",
        // An action to the page's top
        "<< /Title (Intro) /Parent 6 0 R /A << /S /GoTo /D [ 4 0 R /XYZ null 792 null ] >> /C [1 0 0] >>",
    });
    const doc = try Document.open(alloc, io, path, null, &err_buf);
    defer doc.deinit();

    const start = doc.getOutline();
    try std.testing.expectEqual(1, start.len);
    try std.testing.expectEqualStrings("Intro", start[0].title);
    try std.testing.expectEqual(1, start[0].page.?);
    try std.testing.expectEqual(7, start[0].obj);

    const added = try bookmarks.insert(alloc, start, .{ .title = "End", .page = 2, .y_pt = 100, .depth = 0 });
    defer alloc.free(added);
    try doc.setOutline(added);
    const two = doc.getOutline();
    try std.testing.expectEqual(2, two.len);
    try std.testing.expectEqualStrings("End", two[1].title);
    try std.testing.expectEqual(2, two[1].page.?);
    try std.testing.expectApproxEqAbs(100, two[1].y_pt, 0.5);

    // Renamed and moved, the first keeps its action target
    const renamed = (try bookmarks.apply(alloc, two, 0, .{ .rename = "Start" })).?;
    defer alloc.free(renamed);
    const moved = (try bookmarks.apply(alloc, renamed, 0, .move_down)).?;
    defer alloc.free(moved);
    try doc.setOutline(moved);
    const after = doc.getOutline();
    try std.testing.expectEqualStrings("End", after[0].title);
    try std.testing.expectEqualStrings("Start", after[1].title);
    try std.testing.expectEqual(1, after[1].page.?);
    try std.testing.expectEqual(7, after[1].obj);

    try doc.setOutline(&.{});
    try std.testing.expectEqual(0, doc.getOutline().len);

    try std.testing.expectEqual(Changed.outline, try doc.undo());
    try std.testing.expectEqual(2, doc.getOutline().len);
    _ = try doc.undo();
    _ = try doc.undo();
    try std.testing.expectEqualStrings("Intro", doc.getOutline()[0].title);
    try std.testing.expectEqual(1, doc.getOutline().len);

    // Nested items read back with depth, object and open state
    const nested = [_]Document.OutlineItem{
        .{ .title = "A", .page = 0, .y_pt = 0, .depth = 0, .open = true },
        .{ .title = "A1", .page = 1, .y_pt = 50, .depth = 1 },
        .{ .title = "A1a", .page = 1, .y_pt = 60, .depth = 2 },
        .{ .title = "A2", .page = 2, .y_pt = 0, .depth = 1 },
        .{ .title = "B", .page = 2, .y_pt = 200, .depth = 0 },
        .{ .title = "B1", .page = 0, .y_pt = 0, .depth = 1 },
    };
    try doc.setOutline(&nested);
    const read = doc.getOutline();
    try std.testing.expectEqual(nested.len, read.len);
    for (nested, read) |want, got| {
        try std.testing.expectEqualStrings(want.title, got.title);
        try std.testing.expectEqual(want.depth, got.depth);
        try std.testing.expectEqual(want.page, got.page);
        try std.testing.expectApproxEqAbs(want.y_pt, got.y_pt, 0.5);
        try std.testing.expect(got.obj > 0);
    }
    try std.testing.expect(read[0].open and !read[4].open);
    // Edited again, every item keeps its object
    const objs = [_]i32{ read[0].obj, read[1].obj, read[2].obj, read[3].obj, read[4].obj, read[5].obj };
    try doc.setOutline(read);
    for (doc.getOutline(), objs) |got, obj| try std.testing.expectEqual(obj, got.obj);
}

test "a book is laid out without its own stylesheets when asked" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // Its stylesheet makes the text four times as large
    var html: std.ArrayList(u8) = .empty;
    defer html.deinit(allocator);
    try html.appendSlice(allocator, "<html><head><style>p { font-size: 400%; }</style></head><body>");
    for (0..100) |i| try html.print(allocator, "<p>Paragraph {d} of the book.</p>", .{i});
    try html.appendSlice(allocator, "</body></html>");
    try tmp.dir.writeFile(io, .{ .sub_path = "styled.html", .data = html.items });
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &path_buf);
    const path = try std.fmt.allocPrintSentinel(allocator, "{s}/styled.html", .{path_buf[0..dir_len]}, 0);
    defer allocator.free(path);

    var err_buf: [256]u8 = undefined;
    const styled = try Document.openWithLayout(allocator, io, path, null, .{ .em = 11 }, Document.default_store, &err_buf);
    defer styled.deinit();
    const plain = try Document.openWithLayout(allocator, io, path, null, .{ .em = 11, .document_css = false }, Document.default_store, &err_buf);
    defer plain.deinit();
    try std.testing.expect(plain.pageCount() * 3 < styled.pageCount());
}

test "attached files are listed, from the document and its pages, and read back" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);

    const path = tmpPath("trapezist_attachments_test.pdf");
    try writePdf(io, path, &.{
        "<< /Type /Catalog /Pages 2 0 R /Names << /EmbeddedFiles << /Names [(a) 4 0 R] >> >> >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Annots [6 0 R] >>",
        "<< /Type /Filespec /F (notes.txt) /UF (C:\\\\inbox\\\\notes.txt) /EF << /F 5 0 R >> >>",
        "<< /Type /EmbeddedFile /Params << /Size 5 >> /Length 5 >> stream\nhello\nendstream",
        "<< /Type /Annot /Subtype /FileAttachment /Rect [72 700 92 720] /FS 7 0 R >>",
        "<< /Type /Filespec /F (data/table.csv) /EF << /F 8 0 R >> >>",
        "<< /Type /EmbeddedFile /Length 4 >> stream\na,b\n\nendstream",
    });
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};

    const doc = try Document.open(alloc, io, path, null, &err_buf);
    defer doc.deinit();
    const files = try doc.attachments(alloc);
    defer Document.freeAttachments(alloc, files);
    try std.testing.expectEqual(@as(usize, 2), files.len);

    try std.testing.expectEqualStrings("notes.txt", files[0].name);
    try std.testing.expectEqual(@as(?u64, 5), files[0].size);
    try std.testing.expectEqual(@as(usize, 0), files[0].place.document);
    const notes = try doc.attachmentData(alloc, files[0].place);
    defer alloc.free(notes);
    try std.testing.expectEqualStrings("hello", notes);

    try std.testing.expectEqualStrings("table.csv", files[1].name);
    try std.testing.expectEqual(@as(?u64, null), files[1].size);
    try std.testing.expectEqual(Document.AnnotRef{ .page_index = 0, .obj_num = 6 }, files[1].place.annot);
    const table = try doc.attachmentData(alloc, files[1].place);
    defer alloc.free(table);
    try std.testing.expectEqualStrings("a,b\n", table);

    // Its icon moves like a note's, keeping its file
    try std.testing.expect(Document.AnnotType.file_attachment.can(.move));
    try std.testing.expect(!Document.AnnotType.file_attachment.can(.resize));
    const before = doc.getPageAnnots(0)[0].rect;
    try doc.transformAnnot(0, 6, mupdf.translate(100, 50), 1, false);
    const after = doc.getPageAnnots(0)[0].rect;
    try std.testing.expectApproxEqAbs(before.x0 + 100, after.x0, 0.01);
    try std.testing.expectApproxEqAbs(before.y0 + 50, after.y0, 0.01);
    const moved = try doc.attachmentData(alloc, files[1].place);
    defer alloc.free(moved);
    try std.testing.expectEqualStrings("a,b\n", moved);

    // A blank PDF has none
    const blank_path = tmpPath("trapezist_attachments_test_blank.pdf");
    try writeBlankPdf(io, blank_path, 1);
    defer std.Io.Dir.deleteFileAbsolute(io, blank_path) catch {};
    const blank = try Document.open(alloc, io, blank_path, null, &err_buf);
    defer blank.deinit();
    const none = try blank.attachments(alloc);
    defer Document.freeAttachments(alloc, none);
    try std.testing.expectEqual(@as(usize, 0), none.len);
}

test "files are attached to the document or a page, numbered apart, and removed, undoably" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);

    const path = tmpPath("trapezist_attach_edit_test.pdf");
    try writeBlankPdf(io, path, 2);
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};
    const doc = try Document.open(alloc, io, path, null, &err_buf);
    defer doc.deinit();

    try doc.addAttachment("b.txt", "text/plain", "bee");
    try doc.addAttachment("a.txt", null, "ay");
    try doc.addAttachment("a.txt", null, "again");
    const obj = try doc.addAttachmentIcon(1, 100, 100, "pin.csv", "text/csv", "x,y\n");

    const files = try doc.attachments(alloc);
    defer Document.freeAttachments(alloc, files);
    try std.testing.expectEqual(@as(usize, 4), files.len);
    // Sorted by name, as a name tree is; a taken name is numbered
    try std.testing.expectEqualStrings("a (2).txt", files[0].name);
    try std.testing.expectEqualStrings("a.txt", files[1].name);
    try std.testing.expectEqualStrings("b.txt", files[2].name);
    try std.testing.expectEqual(@as(?u64, 3), files[2].size);
    try std.testing.expectEqualStrings("pin.csv", files[3].name);
    try std.testing.expectEqual(Document.AnnotRef{ .page_index = 1, .obj_num = obj }, files[3].place.annot);
    for ([_][]const u8{ "again", "ay", "bee", "x,y\n" }, files) |want, f| {
        const data = try doc.attachmentData(alloc, f.place);
        defer alloc.free(data);
        try std.testing.expectEqualStrings(want, data);
    }

    try doc.removeAttachment(files[1].place);
    try doc.removeAttachment(files[3].place);
    {
        const left = try doc.attachments(alloc);
        defer Document.freeAttachments(alloc, left);
        try std.testing.expectEqual(@as(usize, 2), left.len);
        try std.testing.expectEqualStrings("a (2).txt", left[0].name);
        try std.testing.expectEqualStrings("b.txt", left[1].name);
    }

    // Each was a step
    for (0..2) |_| _ = try doc.undo();
    {
        const back = try doc.attachments(alloc);
        defer Document.freeAttachments(alloc, back);
        try std.testing.expectEqual(@as(usize, 4), back.len);
    }
    for (0..4) |_| _ = try doc.undo();
    const none = try doc.attachments(alloc);
    defer Document.freeAttachments(alloc, none);
    try std.testing.expectEqual(@as(usize, 0), none.len);
}

test "watermarks and Bates numbers are drawn into pages as shown, undoably" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);

    const path = tmpPath("trapezist_marks_test.pdf");
    const own = "BT /F1 24 Tf 72 700 Td (Own text) Tj ET";
    // Resources inherited from the page tree; the second page is turned
    try writePdf(io, path, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R 4 0 R] /Count 2 /Resources << /Font << /F1 6 0 R >> >> >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Contents 5 0 R >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Rotate 90 /Contents 5 0 R >>",
        std.fmt.comptimePrint("<< /Length {d} >> stream\n{s}\nendstream", .{ own.len, own }),
        "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
    });
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};
    const doc = try Document.open(alloc, io, path, null, &err_buf);
    defer doc.deinit();

    try doc.addWatermark(&.{ 0, 1 }, "DRAFT", .{});
    try doc.addBatesNumbers(&.{ 0, 1 }, "ABC", 41, 6, .{ .size = 10, .rgb = .{ 0, 0, 0 }, .opacity = 1, .place = .bottom_right });

    for (0..2) |p| {
        const size = doc.page_sizes[p];
        // Pages keep what they had
        try std.testing.expect(try findFirst(doc, p, "Own text") != null);
        const draft = (try findFirst(doc, p, "DRAFT")).?;
        // Across the middle of the page as shown
        try std.testing.expect(@abs((draft.x0 + draft.x1) / 2 - size.width / 2) < size.width / 8);
        try std.testing.expect(@abs((draft.y0 + draft.y1) / 2 - size.height / 2) < size.height / 8);
        const number = (try findFirst(doc, p, if (p == 0) "ABC000041" else "ABC000042")).?;
        // Bottom right, upright, on the turned page too
        try std.testing.expect(number.x1 > size.width - 60 and number.x1 <= size.width - 30);
        try std.testing.expect(number.y1 > size.height - 60 and number.y1 <= size.height - 30);
        try std.testing.expect(number.x1 - number.x0 > number.y1 - number.y0);
    }
    // The second page is shown landscape
    try std.testing.expect(doc.page_sizes[1].width > doc.page_sizes[1].height);

    // A spot of one's own, a quarter in from the left and three quarters down, whatever
    // the page's size
    try doc.addBatesNumbers(&.{ 0, 1 }, "XYZ", 1, 3, .{ .size = 10, .rgb = .{ 0, 0, 0 }, .opacity = 1, .place = .custom, .at = .{ 0.25, 0.75 } });
    for (0..2) |p| {
        const size = doc.page_sizes[p];
        const number = (try findFirst(doc, p, if (p == 0) "XYZ001" else "XYZ002")).?;
        try std.testing.expect(@abs((number.x0 + number.x1) / 2 - size.width / 4) < 2);
        try std.testing.expect(@abs((number.y0 + number.y1) / 2 - size.height * 3 / 4) < 4);
    }
    _ = try doc.undo();

    _ = try doc.undo();
    try std.testing.expect(try findFirst(doc, 1, "ABC000042") == null);
    try std.testing.expect(try findFirst(doc, 1, "DRAFT") != null);
    _ = try doc.undo();
    try std.testing.expect(try findFirst(doc, 0, "DRAFT") == null);
    try std.testing.expect(try findFirst(doc, 0, "Own text") != null);
}

test "a rewritten copy gets Bates numbers on every page, and tells its page count" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);

    const src = tmpPath("trapezist_marks_src.pdf");
    const dst = tmpPath("trapezist_marks_dst.pdf");
    try writePdf(io, src, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R 4 0 R] /Count 2 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] >>",
    });
    defer std.Io.Dir.deleteFileAbsolute(io, src) catch {};
    defer std.Io.Dir.deleteFileAbsolute(io, dst) catch {};

    var marks: Document.Files.Marks = .{ .mark = .{ .size = 12, .place = .bottom_right }, .bates = .{ .start = 7, .digits = 4 } };
    marks.setText("X-");
    var count: usize = 0;
    const ctx = Document.Files.newContext(io).?;
    defer Document.freeContext(ctx);
    try Document.Files.rewrite(io, ctx, onDisk(src, null), .{ .path = dst }, .{ .marks = marks, .page_count = &count });
    try std.testing.expectEqual(2, count);

    const doc = try Document.open(alloc, io, dst, null, &err_buf);
    defer doc.deinit();
    var hits: std.ArrayList(SearchMatch) = .empty;
    defer {
        for (hits.items) |hit| hit.deinit(alloc);
        hits.deinit(alloc);
    }
    for ([_][:0]const u8{ "X-0007", "X-0008" }, 0..) |want, p| {
        for (hits.items) |hit| hit.deinit(alloc);
        hits.clearRetainingCapacity();
        try doc.searchPage(alloc, p, want, .{}, &hits);
        try std.testing.expectEqual(1, hits.items.len);
    }

    // The source stays as it was
    const before = try Document.open(alloc, io, src, null, &err_buf);
    defer before.deinit();
    for (hits.items) |hit| hit.deinit(alloc);
    hits.clearRetainingCapacity();
    try before.searchPage(alloc, 0, "X-0007", .{}, &hits);
    try std.testing.expectEqual(0, hits.items.len);
}

test "pages laid out four to a sheet land in rows from the top left, turned as shown" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);

    const src = tmpPath("trapezist_nup_src.pdf");
    const dst = tmpPath("trapezist_nup_dst.pdf");
    try writePdf(io, src, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R 4 0 R 5 0 R 6 0 R 7 0 R] /Count 5 /MediaBox [0 0 612 792] >>",
        "<< /Type /Page /Parent 2 0 R >>",
        "<< /Type /Page /Parent 2 0 R /Rotate 90 >>",
        "<< /Type /Page /Parent 2 0 R >>",
        "<< /Type /Page /Parent 2 0 R >>",
        "<< /Type /Page /Parent 2 0 R >>",
    });
    defer std.Io.Dir.deleteFileAbsolute(io, src) catch {};
    defer std.Io.Dir.deleteFileAbsolute(io, dst) catch {};

    // Numbers in each page's middle, to find them by
    var marks: Document.Files.Marks = .{ .mark = .{ .size = 40, .place = .center }, .bates = .{ .start = 1, .digits = 1 } };
    marks.setText("Number");
    const ctx = Document.Files.newContext(io).?;
    defer Document.freeContext(ctx);
    try Document.Files.rewrite(io, ctx, onDisk(src, null), .{ .path = dst }, .{ .marks = marks, .impose = .{ .n_up = .{ .per_sheet = 4, .margin = 10, .borders = true } } });

    const doc = try Document.open(alloc, io, dst, null, &err_buf);
    defer doc.deinit();
    try std.testing.expectEqual(2, doc.pageCount());
    try std.testing.expectApproxEqAbs(612, doc.page_sizes[0].width, 0.5);
    try std.testing.expectApproxEqAbs(792, doc.page_sizes[0].height, 0.5);
    var hits: std.ArrayList(SearchMatch) = .empty;
    defer {
        for (hits.items) |hit| hit.deinit(alloc);
        hits.deinit(alloc);
    }
    // Sheet, then the cell's column and row
    for ([_]struct { [:0]const u8, usize, f32, f32 }{
        .{ "Number1", 0, 0, 0 },
        .{ "Number2", 0, 1, 0 },
        .{ "Number3", 0, 0, 1 },
        .{ "Number4", 0, 1, 1 },
        .{ "Number5", 1, 0, 0 },
    }) |case| {
        for (hits.items) |hit| hit.deinit(alloc);
        hits.clearRetainingCapacity();
        try doc.searchPage(alloc, case[1], case[0], .{}, &hits);
        try std.testing.expectEqual(1, hits.items.len);
        const r = hits.items[0].rect;
        const mid_x = (r.x0 + r.x1) / 2;
        const mid_y = (r.y0 + r.y1) / 2;
        try std.testing.expectApproxEqAbs(612.0 / 4.0 + case[2] * 612.0 / 2.0, mid_x, 12);
        try std.testing.expectApproxEqAbs(792.0 / 4.0 + case[3] * 792.0 / 2.0, mid_y, 12);
        // Upright on the sheet, the turned page's too
        try std.testing.expect(r.x1 - r.x0 > r.y1 - r.y0);
    }
}

test "the layout for several pages to a sheet turns the sheet to fit them largest" {
    // Two portrait pages go side by side on a landscape sheet
    const two = Document.Files.NUpLayout.fit(.{ .per_sheet = 2, .sheet = .{ 595, 842 } }, 595, 842);
    try std.testing.expectEqual(842, two.width);
    try std.testing.expectEqual(2, two.cols);
    try std.testing.expectEqual(1, two.rows);
    // Four stay portrait, two by two
    const four = Document.Files.NUpLayout.fit(.{ .per_sheet = 4, .sheet = .{ 842, 595 } }, 595, 842);
    try std.testing.expectEqual(595, four.width);
    try std.testing.expectEqual(2, four.cols);
    // Landscape pages, six to a sheet: two across a portrait one
    const six = Document.Files.NUpLayout.fit(.{ .per_sheet = 6, .sheet = .{ 595, 842 } }, 842, 595);
    try std.testing.expectEqual(595, six.width);
    try std.testing.expectEqual(2, six.cols);
    try std.testing.expectEqual(3, six.rows);
}

test "Bates numbers are padded to the digits asked for, never cut" {
    const alloc = std.testing.allocator;
    for ([_]struct { []const u8, u64, u8, []const u8 }{
        .{ "ABC", 42, 6, "ABC000042" },
        .{ "", 7, 1, "7" },
        .{ "X-", 1234567, 3, "X-1234567" },
    }) |case| {
        const s = try Document.batesNumber(alloc, case[0], case[1], case[2]);
        defer alloc.free(s);
        try std.testing.expectEqualStrings(case[3], s);
    }
}

test "a PDF's layers are listed, and hiding one leaves its text out" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = undefined;
    const path = tmpPath("trapezist_layers_test.pdf");
    const content = "/OC /oc1 BDC BT /F1 24 Tf 72 700 Td (Shown) Tj ET EMC /OC /oc2 BDC BT /F1 24 Tf 72 600 Td (Hidden) Tj ET EMC";
    try writePdf(io, path, &.{
        "<< /Type /Catalog /Pages 2 0 R /OCProperties << /OCGs [5 0 R 6 0 R] /D << /Order [(Notes) [5 0 R 6 0 R]] /OFF [6 0 R] >> >> >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Contents 4 0 R /Resources << /Font << /F1 << /Type /Font /Subtype /Type1 /BaseFont /Helvetica >> >> /Properties << /oc1 5 0 R /oc2 6 0 R >> >> >>",
        std.fmt.comptimePrint("<< /Length {d} >> stream\n{s}\nendstream", .{ content.len, content }),
        "<< /Type /OCG /Name (Text) >>",
        "<< /Type /OCG /Name (Answers) >>",
    });
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};

    const doc = try Document.open(alloc, io, path, null, &err_buf);
    defer doc.deinit();
    const before = try doc.layers(alloc);
    defer Document.freeLayers(alloc, before);
    try std.testing.expectEqual(3, before.len);
    try std.testing.expectEqualStrings("Notes", before[0].text);
    try std.testing.expectEqual(Document.Layer.Kind.label, before[0].kind);
    try std.testing.expectEqualStrings("Answers", before[2].text);
    try std.testing.expectEqual(Document.Layer.Kind.checkbox, before[2].kind);
    // Under their heading
    try std.testing.expect(before[1].depth > before[0].depth and before[2].depth == before[1].depth);
    try std.testing.expect(before[1].shown and !before[2].shown);
    try std.testing.expect(doc.textAt(0, 90, 85));
    try std.testing.expect(!doc.textAt(0, 90, 185));

    try doc.toggleLayer(1);
    try doc.toggleLayer(2);
    const after = try doc.layers(alloc);
    defer Document.freeLayers(alloc, after);
    try std.testing.expect(!after[1].shown and after[2].shown);
    try std.testing.expect(!doc.textAt(0, 90, 85));
    try std.testing.expect(doc.textAt(0, 90, 185));
    // The PDF itself is unchanged
    try std.testing.expect(!doc.hasUnsavedChanges());
}

test "a box selects one column of text, line by line" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = undefined;
    const path = tmpPath("trapezist_block_select_test.pdf");
    const content = "BT /F1 18 Tf 72 700 Td (Left one) Tj 228 0 Td (Right one) Tj -228 -30 Td (Left two) Tj 228 0 Td (Right two) Tj ET";
    try writePdf(io, path, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Contents 4 0 R /Resources << /Font << /F1 << /Type /Font /Subtype /Type1 /BaseFont /Helvetica >> >> >> >>",
        std.fmt.comptimePrint("<< /Length {d} >> stream\n{s}\nendstream", .{ content.len, content }),
    });
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};

    const doc = try Document.open(alloc, io, path, null, &err_buf);
    defer doc.deinit();
    // Left column, bottom right to top left: the box either way
    const text = (try doc.copySelection(alloc, 0, 200, 130, 60, 75, .block)) orelse return error.NoText;
    defer alloc.free(text);
    try std.testing.expectEqualStrings("Left one\nLeft two", text);
    const rects = try doc.highlightSelection(alloc, 0, 200, 130, 60, 75, .block);
    defer alloc.free(rects);
    try std.testing.expectEqual(2, rects.len);
    for (rects) |r| try std.testing.expect(r.x1 < 300);

    // Reading order between the same points includes the right column's first line
    const flow = (try doc.copySelection(alloc, 0, 60, 75, 200, 130, .flow)) orelse return error.NoText;
    defer alloc.free(flow);
    try std.testing.expect(std.mem.find(u8, flow, "Right one") != null);
}

test "cut pieces are all the same size, neighbors sharing the overlap" {
    const grid: Document.Files.Cut = .{ .grid = .{ 3, 2 }, .overlap = 30 };
    try std.testing.expectEqual([4]f32{ 0, 0, 220, 415 }, grid.piece(600, 800, 0, 0));
    try std.testing.expectEqual([4]f32{ 190, 0, 410, 415 }, grid.piece(600, 800, 1, 0));
    try std.testing.expectEqual([4]f32{ 380, 385, 600, 800 }, grid.piece(600, 800, 2, 1));
    // In half: wide pages down the middle, tall ones across
    const half: Document.Files.Cut = .{};
    try std.testing.expectEqual([2]usize{ 2, 1 }, half.gridFor(800, 600));
    try std.testing.expectEqual([2]usize{ 1, 2 }, half.gridFor(600, 800));
    try std.testing.expectEqual([4]f32{ 0, 400, 600, 800 }, half.piece(600, 800, 0, 1));
}

test "a poster takes the fewest sheets, turned if that takes fewer" {
    const p: Document.Files.Poster = .{ .scale = 2, .margin = 28.35, .overlap = 28.35 };
    // 1200 by 1600: 3 by 3 upright A4, 2 by 4 turned
    const l = p.layout(600, 800);
    try std.testing.expectEqual(2, l.cols);
    try std.testing.expectEqual(4, l.rows);
    try std.testing.expectApproxEqAbs(841.89, l.width, 0.01);
    // Each sheet takes up where the last left off, less the overlap; the last stops at the edge
    const second = l.part(1, 0);
    try std.testing.expectApproxEqAbs(l.area_w - 28.35, second[0], 0.01);
    try std.testing.expectApproxEqAbs(1200, second[2], 0.01);
    try std.testing.expectApproxEqAbs(1600, l.part(0, 3)[3], 0.01);
    // Three sheets across: as large as fills them, upright since that takes fewer
    const across = (Document.Files.Poster{ .fit = .{ .across = 3 }, .margin = 28.35, .overlap = 28.35 }).layout(600, 800);
    try std.testing.expectEqual(3, across.cols);
    try std.testing.expectApproxEqAbs(595.28, across.width, 0.01);
    try std.testing.expectApproxEqAbs(across.area_w, across.part(2, 0)[2] - across.part(2, 0)[0], 0.01);
    try std.testing.expectApproxEqAbs(across.poster_w / 600, across.scale, 0.0001);
    // Two down, the last row filled
    const down = (Document.Files.Poster{ .fit = .{ .down = 2 }, .margin = 28.35, .overlap = 28.35 }).layout(600, 800);
    try std.testing.expectEqual(2, down.rows);
    try std.testing.expectApproxEqAbs(down.area_h, down.part(0, 1)[3] - down.part(0, 1)[1], 0.01);
    // Small enough, one sheet
    try std.testing.expectEqual(1, (Document.Files.Poster{ .scale = 0.5 }).layout(600, 800).sheets());

    var buf: [8]u8 = undefined;
    try std.testing.expectEqualStrings("A1", Document.Files.Poster.label(&buf, 0, 0));
    try std.testing.expectEqualStrings("C12", Document.Files.Poster.label(&buf, 11, 2));
    try std.testing.expectEqualStrings("AB2", Document.Files.Poster.label(&buf, 1, 27));
}

test "cutting a PDF splits upright and rotated pages in order with overlap and RTL" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);

    const src = tmpPath("trapezist_cut_src.pdf");
    const dst = tmpPath("trapezist_cut_dst.pdf");
    const dst_rtl = tmpPath("trapezist_cut_rtl.pdf");
    // Four quadrant labels on a 600x800 page (origin bottom-left):
    // (100,650) = top-left, (450,650) = top-right, (100,150) = bottom-left, (450,150) = bottom-right.
    // When rotated 90 deg CW: (100,150) -> top-left, (100,650) -> top-right,
    // (450,150) -> bottom-left, (450,650) -> bottom-right.
    const content =
        "BT /F1 18 Tf " ++
        "1 0 0 1 100 650 Tm (Q_TL) Tj " ++
        "1 0 0 1 450 650 Tm (Q_TR) Tj " ++
        "1 0 0 1 100 150 Tm (Q_BL) Tj " ++
        "1 0 0 1 450 150 Tm (Q_BR) Tj ET";
    try writePdf(io, src, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R 4 0 R] /Count 2 /MediaBox [0 0 600 800] /Resources << /Font << /F1 << /Type /Font /Subtype /Type1 /BaseFont /Helvetica >> >> >> >>",
        "<< /Type /Page /Parent 2 0 R /Contents 5 0 R >>",
        "<< /Type /Page /Parent 2 0 R /Rotate 90 /Contents 5 0 R >>",
        std.fmt.comptimePrint("<< /Length {d} >> stream\n{s}\nendstream", .{ content.len, content }),
    });
    defer std.Io.Dir.deleteFileAbsolute(io, src) catch {};
    defer std.Io.Dir.deleteFileAbsolute(io, dst) catch {};
    defer std.Io.Dir.deleteFileAbsolute(io, dst_rtl) catch {};

    const ctx = Document.Files.newContext(io).?;
    defer Document.freeContext(ctx);
    try Document.Files.rewrite(io, ctx, onDisk(src, null), .{ .path = dst }, .{
        .cut = .{ .grid = .{ 2, 2 }, .overlap = 20 },
    });

    const doc = try Document.open(alloc, io, dst, null, &err_buf);
    defer doc.deinit();
    try std.testing.expectEqual(8, doc.pageCount());
    // Upright tiles: 310x410; rotated 90 deg tiles: 410x310 as shown
    try std.testing.expectApproxEqAbs(310, doc.page_sizes[0].width, 0.5);
    try std.testing.expectApproxEqAbs(410, doc.page_sizes[0].height, 0.5);
    try std.testing.expectApproxEqAbs(410, doc.page_sizes[4].width, 0.5);
    try std.testing.expectApproxEqAbs(310, doc.page_sizes[4].height, 0.5);

    const expected = [_][:0]const u8{
        // Page 0 (Rotate 0): top-left, top-right, bottom-left, bottom-right
        "Q_TL", "Q_TR", "Q_BL", "Q_BR",
        // Page 1 (Rotate 90 CW): BL->TL, TL->TR, BR->BL, TR->BR
        "Q_BL", "Q_TL", "Q_BR", "Q_TR",
    };
    var hits: std.ArrayList(SearchMatch) = .empty;
    defer {
        for (hits.items) |hit| hit.deinit(alloc);
        hits.deinit(alloc);
    }
    for (expected, 0..) |needle, page| {
        for (hits.items) |hit| hit.deinit(alloc);
        hits.clearRetainingCapacity();
        try doc.searchPage(alloc, page, needle, .{}, &hits);
        try std.testing.expectEqual(1, hits.items.len);
    }

    // Right-to-left swaps columns within each row
    try Document.Files.rewrite(io, ctx, onDisk(src, null), .{ .path = dst_rtl }, .{
        .cut = .{ .grid = .{ 2, 2 }, .rtl = true },
    });
    const rtl_doc = try Document.open(alloc, io, dst_rtl, null, &err_buf);
    defer rtl_doc.deinit();
    try std.testing.expectEqual(8, rtl_doc.pageCount());
    for ([_][:0]const u8{ "Q_TR", "Q_TL", "Q_BR", "Q_BL" }, 0..) |needle, page| {
        for (hits.items) |hit| hit.deinit(alloc);
        hits.clearRetainingCapacity();
        try rtl_doc.searchPage(alloc, page, needle, .{}, &hits);
        try std.testing.expectEqual(1, hits.items.len);
    }
}

test "cut pages keep bookmarks leading to them, and annotations on their piece" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);
    const src = tmpPath("trapezist_cut_links_src.pdf");
    const dst = tmpPath("trapezist_cut_links_dst.pdf");
    try writePdf(io, src, &.{
        "<< /Type /Catalog /Pages 2 0 R /Outlines 5 0 R >>",
        "<< /Type /Pages /Kids [3 0 R 4 0 R] /Count 2 /MediaBox [0 0 800 600] >>",
        "<< /Type /Page /Parent 2 0 R /Annots [7 0 R] >>",
        "<< /Type /Page /Parent 2 0 R >>",
        "<< /Type /Outlines /First 6 0 R /Last 6 0 R /Count 1 >>",
        "<< /Title (Second) /Parent 5 0 R /Dest [4 0 R /Fit] >>",
        // On the right half of the first page
        "<< /Type /Annot /Subtype /Square /Rect [500 200 600 300] /P 3 0 R /C [1 0 0] >>",
    });
    defer std.Io.Dir.deleteFileAbsolute(io, src) catch {};
    defer std.Io.Dir.deleteFileAbsolute(io, dst) catch {};

    const ctx = Document.Files.newContext(io).?;
    defer Document.freeContext(ctx);
    try Document.Files.rewrite(io, ctx, onDisk(src, null), .{ .path = dst }, .{ .cut = .{} });

    const doc = try Document.open(alloc, io, dst, null, &err_buf);
    defer doc.deinit();
    try std.testing.expectEqual(4, doc.pageCount());
    const outline = doc.getOutline();
    try std.testing.expectEqual(1, outline.len);
    try std.testing.expectEqual(2, outline[0].page.?);
    try std.testing.expectEqual(0, doc.getPageAnnots(0).len);
    try std.testing.expectEqual(1, doc.getPageAnnots(1).len);
    try std.testing.expectEqual(0, doc.getPageAnnots(2).len);
}

test "a poster prints each part of the page on its own sheet, labelled" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);
    const src = tmpPath("trapezist_poster_src.pdf");
    const dst = tmpPath("trapezist_poster_dst.pdf");
    const content =
        "BT /F1 18 Tf " ++
        "1 0 0 1 100 650 Tm (Q_TL) Tj " ++
        "1 0 0 1 450 150 Tm (Q_BR) Tj ET";
    try writePdf(io, src, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 600 800] /Resources << /Font << /F1 << /Type /Font /Subtype /Type1 /BaseFont /Helvetica >> >> >> /Contents 4 0 R >>",
        std.fmt.comptimePrint("<< /Length {d} >> stream\n{s}\nendstream", .{ content.len, content }),
    });
    defer std.Io.Dir.deleteFileAbsolute(io, src) catch {};
    defer std.Io.Dir.deleteFileAbsolute(io, dst) catch {};

    const ctx = Document.Files.newContext(io).?;
    defer Document.freeContext(ctx);
    try Document.Files.rewrite(io, ctx, onDisk(src, null), .{ .path = dst }, .{ .impose = .{ .poster = .{ .scale = 2, .margin = 28.35, .overlap = 28.35 } } });

    const doc = try Document.open(alloc, io, dst, null, &err_buf);
    defer doc.deinit();
    // 2 by 4 turned A4, as the layout test has it
    try std.testing.expectEqual(8, doc.pageCount());
    try std.testing.expectApproxEqAbs(841.89, doc.page_sizes[0].width, 0.5);
    try std.testing.expectApproxEqAbs(595.28, doc.page_sizes[0].height, 0.5);

    var hits: std.ArrayList(SearchMatch) = .empty;
    defer {
        for (hits.items) |hit| hit.deinit(alloc);
        hits.deinit(alloc);
    }
    // Q_TL at 200, 300 on the poster: on A1, and off the others, which text search still
    // finds past the clip; Q_BR at 900, 1300: C2
    for ([_]struct { [:0]const u8, usize, bool }{
        .{ "Q_TL", 0, true }, .{ "Q_TL", 1, false }, .{ "Q_BR", 5, true }, .{ "Q_BR", 0, false },
        .{ "A1", 0, true },   .{ "C2", 5, true },    .{ "D2", 7, true },
    }) |want| {
        for (hits.items) |hit| hit.deinit(alloc);
        hits.clearRetainingCapacity();
        try doc.searchPage(alloc, want[1], want[0], .{}, &hits);
        var shown = false;
        for (hits.items) |hit| {
            const r = hit.rect;
            if (r.x0 >= 0 and r.y0 >= 0 and r.x1 <= doc.page_sizes[want[1]].width and r.y1 <= doc.page_sizes[want[1]].height) shown = true;
        }
        std.testing.expectEqual(want[2], shown) catch |e| {
            std.debug.print("{s} on sheet {d}\n", .{ want[0], want[1] });
            return e;
        };
    }
}

/// Write a solid-color binary PPM image
fn writePpm(alloc: std.mem.Allocator, io: std.Io, path: []const u8, w: usize, h: usize, rgb: [3]u8) !void {
    var ppm: std.ArrayList(u8) = .empty;
    defer ppm.deinit(alloc);
    try ppm.print(alloc, "P6\n{d} {d}\n255\n", .{ w, h });
    for (0..w * h) |_| try ppm.appendSlice(alloc, &rgb);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = ppm.items });
}

/// The first match of `needle` on page `page`
fn findFirst(doc: *Document, page: usize, needle: [:0]const u8) !?SelectionRect {
    const alloc = std.testing.allocator;
    var hits: std.ArrayList(SearchMatch) = .empty;
    defer {
        for (hits.items) |hit| hit.deinit(alloc);
        hits.deinit(alloc);
    }
    try doc.searchPage(alloc, page, needle, .{}, &hits);
    return if (hits.items.len > 0) hits.items[0].rect else null;
}

/// Whether every pixel of page `page` is white
fn pageIsBlank(doc: *Document, page: usize) !bool {
    const pix = doc.renderPageForPrint(page, 1, 0) orelse return error.RenderFailed;
    defer pix.deinit();
    for (pix.samples[0..pix.len]) |v| if (v != 255) return false;
    return true;
}

test "recognized text is laid over the page unseen, found, selected and copied where it was read" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);
    const path = tmpPath("trapezist_text_layer_test.pdf");
    try writeBlankPdf(io, path, 1);
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};
    const doc = try Document.open(alloc, io, path, null, &err_buf);
    defer doc.deinit();
    const ctx = doc.cloneContext() orelse return error.OutOfMemory;
    defer Document.freeContext(ctx);
    try std.testing.expect(!doc.pageHasText(ctx, 0));

    const hello = [_]u21{ 'H', 'e', 'l', 'l', 'o' };
    const there = [_]u21{ 't', 'h', 'e', 'r', 'e' };
    const words = [_]Document.ocr.Word{
        .{ .box = .{ .x0 = 72, .y0 = 100, .x1 = 130, .y1 = 120 }, .text = &hello },
        .{ .box = .{ .x0 = 140, .y0 = 102, .x1 = 200, .y1 = 120 }, .text = &there },
    };
    const lines = [_]Document.ocr.Line{.{ .box = .{ .x0 = 72, .y0 = 100, .x1 = 200, .y1 = 120 }, .words = &words }};
    try doc.addTextLayers(&.{.{ .page_index = 0, .lines = &lines }});

    try std.testing.expect(doc.pageHasText(ctx, 0));
    try std.testing.expect(try pageIsBlank(doc, 0));
    // Where the words were read, line high
    const found = (try findFirst(doc, 0, "Hello there")) orelse return error.TestUnexpectedResult;
    try std.testing.expectApproxEqAbs(72, found.x0, 1);
    try std.testing.expectApproxEqAbs(200, found.x1, 1);
    try std.testing.expectApproxEqAbs(100, found.y0, 1);
    try std.testing.expectApproxEqAbs(120, found.y1, 1);
    const there_at = (try findFirst(doc, 0, "there")) orelse return error.TestUnexpectedResult;
    try std.testing.expectApproxEqAbs(140, there_at.x0, 1);
    const copied = (try doc.copySelection(alloc, 0, 70, 110, 210, 110, .flow)) orelse return error.TestUnexpectedResult;
    defer alloc.free(copied);
    try std.testing.expectEqualStrings("Hello there", std.mem.trim(u8, copied, " \n"));

    _ = try doc.undo();
    try std.testing.expect(try findFirst(doc, 0, "Hello") == null);
    try std.testing.expect(!doc.pageHasText(ctx, 0));
}

test "recognized text read again replaces the old, and can be taken off, saved too" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);
    const path = tmpPath("trapezist_text_layer_remove_test.pdf");
    const out_path = tmpPath("trapezist_text_layer_removed_test.pdf");
    try writeBlankPdf(io, path, 2);
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};
    defer std.Io.Dir.deleteFileAbsolute(io, out_path) catch {};
    {
        const doc = try Document.open(alloc, io, path, null, &err_buf);
        defer doc.deinit();
        const old = [_]u21{ 'o', 'l', 'd' };
        const new = [_]u21{ 'n', 'e', 'w' };
        const old_words = [_]Document.ocr.Word{.{ .box = .{ .x0 = 72, .y0 = 100, .x1 = 130, .y1 = 120 }, .text = &old }};
        const new_words = [_]Document.ocr.Word{.{ .box = .{ .x0 = 72, .y0 = 100, .x1 = 130, .y1 = 120 }, .text = &new }};
        const old_lines = [_]Document.ocr.Line{.{ .box = old_words[0].box, .words = &old_words }};
        const new_lines = [_]Document.ocr.Line{.{ .box = new_words[0].box, .words = &new_words }};
        try std.testing.expect(!try doc.hasTextLayers(&.{ 0, 1 }));
        try std.testing.expectEqual(0, try doc.removeTextLayers(&.{ 0, 1 }));
        try doc.addTextLayers(&.{.{ .page_index = 0, .lines = &old_lines }});
        try doc.addTextLayers(&.{.{ .page_index = 0, .lines = &new_lines }});
        try std.testing.expect(try findFirst(doc, 0, "old") == null);
        try std.testing.expect(try findFirst(doc, 0, "new") != null);
        try std.testing.expect(try doc.hasTextLayers(&.{0}));
        try std.testing.expect(!try doc.hasTextLayers(&.{1}));

        try std.testing.expectEqual(1, try doc.removeTextLayers(&.{ 0, 1 }));
        try std.testing.expect(try findFirst(doc, 0, "new") == null);
        try std.testing.expect(!try doc.hasTextLayers(&.{0}));
        try std.testing.expect(try pageIsBlank(doc, 0));
        _ = try doc.undo();
        try std.testing.expect(try findFirst(doc, 0, "new") != null);
        try doc.save(path, false);
    }
    try std.testing.expectEqual(1, try Document.removeTextLayersFile(alloc, io, path, out_path, null));
    const done = try Document.open(alloc, io, out_path, null, &err_buf);
    defer done.deinit();
    try std.testing.expect(try findFirst(done, 0, "new") == null);
    try std.testing.expect(!try done.hasTextLayers(&.{ 0, 1 }));
}

test "recognized text in an area keeps the rest of the page's, and comes off alone" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);
    const path = tmpPath("trapezist_text_layer_area_test.pdf");
    try writeBlankPdf(io, path, 1);
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};
    const doc = try Document.open(alloc, io, path, null, &err_buf);
    defer doc.deinit();
    const ocr = Document.ocr;
    const left = [_]u21{ 'l', 'e', 'f', 't' };
    const right = [_]u21{ 'r', 'i', 'g', 'h', 't' };
    const below = [_]u21{ 'b', 'e', 'l', 'o', 'w' };
    const fresh = [_]u21{ 'f', 'r', 'e', 's', 'h' };
    const words = [_]ocr.Word{
        .{ .box = .{ .x0 = 72, .y0 = 100, .x1 = 130, .y1 = 120 }, .text = &left },
        .{ .box = .{ .x0 = 300, .y0 = 100, .x1 = 370, .y1 = 120 }, .text = &right },
    };
    const below_words = [_]ocr.Word{.{ .box = .{ .x0 = 72, .y0 = 400, .x1 = 140, .y1 = 420 }, .text = &below }};
    const lines = [_]ocr.Line{
        .{ .box = .{ .x0 = 72, .y0 = 100, .x1 = 370, .y1 = 120 }, .words = &words },
        .{ .box = below_words[0].box, .words = &below_words },
    };
    try doc.addTextLayers(&.{.{ .page_index = 0, .lines = &lines }});

    // Around "right" only
    const area: Document.SelectionRect = .{ .x0 = 250, .y0 = 80, .x1 = 450, .y1 = 140 };
    const empty: Document.SelectionRect = .{ .x0 = 250, .y0 = 300, .x1 = 450, .y1 = 350 };
    try std.testing.expect(try doc.hasTextLayerIn(0, area));
    try std.testing.expect(!try doc.hasTextLayerIn(0, empty));
    try std.testing.expect(!try doc.removeTextLayerIn(0, empty));

    // Read again there: the rest stays
    const fresh_words = [_]ocr.Word{.{ .box = .{ .x0 = 300, .y0 = 100, .x1 = 370, .y1 = 120 }, .text = &fresh }};
    const fresh_lines = [_]ocr.Line{.{ .box = fresh_words[0].box, .words = &fresh_words }};
    try doc.addTextLayers(&.{.{ .page_index = 0, .lines = &fresh_lines, .area = area }});
    try std.testing.expect(try findFirst(doc, 0, "right") == null);
    try std.testing.expect(try findFirst(doc, 0, "fresh") != null);
    try std.testing.expect(try findFirst(doc, 0, "left") != null);
    try std.testing.expect(try findFirst(doc, 0, "below") != null);

    try std.testing.expect(try doc.removeTextLayerIn(0, area));
    try std.testing.expect(try findFirst(doc, 0, "fresh") == null);
    try std.testing.expect(try findFirst(doc, 0, "left") != null);
    try std.testing.expect(!try doc.hasTextLayerIn(0, area));
    _ = try doc.undo();
    try std.testing.expect(try findFirst(doc, 0, "fresh") != null);

    // Where all the text was: nothing left of the layer
    const page: Document.SelectionRect = .{ .x0 = 0, .y0 = 0, .x1 = 1000, .y1 = 1000 };
    try std.testing.expect(try doc.removeTextLayerIn(0, page));
    try std.testing.expect(!try doc.hasTextLayers(&.{0}));
}

test "recognized text is retyped unseen in its layer, the rest of it kept" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);
    const path = tmpPath("trapezist_text_layer_retype_test.pdf");
    try writeBlankPdf(io, path, 1);
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};
    const doc = try Document.open(alloc, io, path, null, &err_buf);
    defer doc.deinit();
    const ocr = Document.ocr;
    const misread = [_]u21{ 'h', 'e', '1', '1', 'o' };
    const there = [_]u21{ 't', 'h', 'e', 'r', 'e' };
    const below = [_]u21{ 'b', 'e', 'l', 'o', 'w' };
    const words = [_]ocr.Word{
        .{ .box = .{ .x0 = 72, .y0 = 100, .x1 = 130, .y1 = 120 }, .text = &misread },
        .{ .box = .{ .x0 = 140, .y0 = 100, .x1 = 200, .y1 = 120 }, .text = &there },
    };
    const below_words = [_]ocr.Word{.{ .box = .{ .x0 = 72, .y0 = 130, .x1 = 140, .y1 = 150 }, .text = &below }};
    const lines = [_]ocr.Line{
        .{ .box = .{ .x0 = 72, .y0 = 100, .x1 = 200, .y1 = 120 }, .words = &words },
        .{ .box = below_words[0].box, .words = &below_words },
    };
    try doc.addTextLayers(&.{.{ .page_index = 0, .lines = &lines }});

    const line = doc.paragraphAt(alloc, 0, 90, 112) orelse return error.TestUnexpectedResult;
    defer line.deinit(alloc);
    try std.testing.expect(line.recognized);
    try std.testing.expect(line.wrap == null);
    try std.testing.expectEqualStrings("he11o there", line.text);
    _ = try doc.replaceText(0, line.band(), .{ .text = "hello there", .origin = line.origin, .recognized = true });
    try std.testing.expect(try findFirst(doc, 0, "he11o") == null);
    const hello = try findFirst(doc, 0, "hello there") orelse return error.TestUnexpectedResult;
    try std.testing.expect(hello.x0 >= 70 and hello.x1 <= 202);
    try std.testing.expect(try findFirst(doc, 0, "below") != null);
    try std.testing.expect(try pageIsBlank(doc, 0));
    try std.testing.expectEqual(1, try doc.removeTextLayers(&.{0}));
    try std.testing.expect(try findFirst(doc, 0, "hello") == null);
}

test "a scanned page is read, and its words found where they show" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);
    if (!Document.ocr.built_in) return error.SkipZigTest;
    const data_dir = Document.ocr.dataDir(io) orelse return error.SkipZigTest;
    {
        const langs = try Document.ocr.languages(alloc, io, data_dir);
        defer {
            for (langs) |l| alloc.free(l);
            alloc.free(langs);
        }
        for (langs) |l| {
            if (std.mem.eql(u8, l, "eng")) break;
        } else return error.SkipZigTest;
    }

    // Text drawn, then rendered into an image page
    const text_path = tmpPath("trapezist_ocr_text_test.pdf");
    const content = "BT /F1 28 Tf 20 40 Td (Trapezist reads scanned pages) Tj ET";
    try writePdf(io, text_path, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 480 100] /Contents 4 0 R /Resources << /Font << /F1 5 0 R >> >> >>",
        std.fmt.comptimePrint("<< /Length {d} >> stream\n{s}\nendstream", .{ content.len, content }),
        "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
    });
    defer std.Io.Dir.deleteFileAbsolute(io, text_path) catch {};
    const text_doc = try Document.open(alloc, io, text_path, null, &err_buf);
    const pix = text_doc.renderPageForPrint(0, 3, 0) orelse return error.RenderFailed;
    text_doc.deinit();
    defer pix.deinit();
    const w: usize = @intCast(pix.width);
    const h: usize = @intCast(pix.height);
    const gray = try alloc.alloc(u8, w * h);
    defer alloc.free(gray);
    for (0..h) |y| for (0..w) |x| {
        gray[y * w + x] = pix.samples[y * @as(usize, @intCast(pix.stride)) + x * 4 + 1];
    };

    const scan_path = tmpPath("trapezist_ocr_scan_test.pdf");
    const scan_content = "q 480 0 0 100 0 0 cm /Im1 Do Q";
    var bufs: [2][256]u8 = undefined;
    const image_head = try std.fmt.bufPrint(&bufs[1], "<< /Type /XObject /Subtype /Image /Width {d} /Height {d} /ColorSpace /DeviceGray /BitsPerComponent 8 /Length {d} >> stream\n", .{ w, h, gray.len });
    const image = try std.mem.concat(alloc, u8, &.{ image_head, gray, "\nendstream" });
    defer alloc.free(image);
    try writePdf(io, scan_path, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 480 100] /Resources << /XObject << /Im1 5 0 R >> >> /Contents 4 0 R >>",
        try std.fmt.bufPrint(&bufs[0], "<< /Length {d} >> stream\n{s}\nendstream", .{ scan_content.len, scan_content }),
        image,
    });
    defer std.Io.Dir.deleteFileAbsolute(io, scan_path) catch {};

    const doc = try Document.open(alloc, io, scan_path, null, &err_buf);
    defer doc.deinit();
    const ctx = doc.cloneContext() orelse return error.OutOfMemory;
    defer Document.freeContext(ctx);
    try std.testing.expect(!doc.pageHasText(ctx, 0));

    // Stopped before it starts, nothing is read
    var cancel: std.atomic.Value(bool) = .init(true);
    try std.testing.expectError(error.Canceled, doc.recognizePage(alloc, ctx, 0, .{ .language = "eng", .data_dir = data_dir, .cancel = &cancel }));

    cancel.store(false, .monotonic);
    var page = try doc.recognizePage(alloc, ctx, 0, .{ .language = "eng", .data_dir = data_dir, .cancel = &cancel });
    defer page.deinit();
    try std.testing.expectEqual(1, page.lines.len);
    try std.testing.expectEqual(4, page.lines[0].words.len);
    const box = page.lines[0].box;
    // The line as drawn: from x 20, 28pt text on a baseline 60pt down, capitals to
    // descenders
    try std.testing.expect(box.x0 > 15 and box.x0 < 25);
    try std.testing.expect(box.y0 > 35 and box.y0 < 45);
    try std.testing.expect(box.y1 > 62 and box.y1 < 70);

    try doc.addTextLayers(&.{.{ .page_index = 0, .lines = page.lines }});
    const found = (try findFirst(doc, 0, "scanned")) orelse return error.TestUnexpectedResult;
    try std.testing.expect(found.y0 >= box.y0 - 1 and found.y1 <= box.y1 + 1);
    try std.testing.expect(try findFirst(doc, 0, "Trapezist reads") != null);
}

test "Files.compare marks replacements, insertions, and removed pages with annotations and outline" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);

    const old_path = tmpPath("trapezist_compare_old.pdf");
    const new_path = tmpPath("trapezist_compare_new.pdf");
    const out_path = tmpPath("trapezist_compare_out.pdf");
    const empty_path = tmpPath("trapezist_compare_empty.pdf");
    defer std.Io.Dir.deleteFileAbsolute(io, old_path) catch {};
    defer std.Io.Dir.deleteFileAbsolute(io, new_path) catch {};
    defer std.Io.Dir.deleteFileAbsolute(io, out_path) catch {};
    defer std.Io.Dir.deleteFileAbsolute(io, empty_path) catch {};

    const old_p1 = "BT /F1 12 Tf 50 700 Td (The quick brown fox jumps over the lazy dog and payment is due net 30 days from invoice date.) Tj 0 -30 Td (Closing terms remain completely unchanged here.) Tj ET";
    const old_p2 = "BT /F1 12 Tf 50 700 Td (This entire second page will be removed in the new version.) Tj ET";
    try writePdf(io, old_path, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R 4 0 R] /Count 2 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Contents 5 0 R /Resources << /Font << /F1 7 0 R >> >> >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Contents 6 0 R /Resources << /Font << /F1 7 0 R >> >> >>",
        std.fmt.comptimePrint("<< /Length {d} >> stream\n{s}\nendstream", .{ old_p1.len, old_p1 }),
        std.fmt.comptimePrint("<< /Length {d} >> stream\n{s}\nendstream", .{ old_p2.len, old_p2 }),
        "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
    });

    const new_p1 = "BT /F1 12 Tf 50 700 Td (The quick brown fox jumps over the lazy dog and payment is due net 45 days from invoice date.) Tj 0 -30 Td (Added a brand new paragraph right here in the middle.) Tj 0 -30 Td (Closing terms remain completely unchanged here.) Tj ET";
    try writePdf(io, new_path, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Contents 4 0 R /Resources << /Font << /F1 5 0 R >> >> >>",
        std.fmt.comptimePrint("<< /Length {d} >> stream\n{s}\nendstream", .{ new_p1.len, new_p1 }),
        "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
    });

    try writePdf(io, empty_path, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] >>",
    });

    const ctx = Document.Files.newContext(io) orelse return error.OutOfMemory;
    defer Document.freeContext(ctx);

    try std.testing.expectError(error.OpenFailed, Document.Files.compare(io, ctx, onDisk(tmpPath("trapezist_does_not_exist.pdf"), null), onDisk(new_path, null), .{ .path = out_path }, .{}, null));
    try std.testing.expectError(error.NoText, Document.Files.compare(io, ctx, onDisk(empty_path, null), onDisk(new_path, null), .{ .path = out_path }, .{}, null));

    const summary = try Document.Files.compare(io, ctx, onDisk(old_path, null), onDisk(new_path, null), .{ .path = out_path }, .{}, null);
    try std.testing.expectEqual(@as(usize, 1), summary.replaced);
    try std.testing.expectEqual(@as(usize, 1), summary.inserted);
    try std.testing.expectEqual(@as(usize, 1), summary.deleted);
    try std.testing.expectEqual(@as(usize, 1), summary.pages_removed);
    try std.testing.expectEqual(@as(usize, 0), summary.pages_added);

    const report = try Document.open(alloc, io, out_path, null, &err_buf);
    defer report.deinit();
    try std.testing.expectEqual(@as(usize, 2), report.pageCount());

    // Struck out on the old half, highlighted on the new
    const annots0 = report.getPageAnnots(0);
    const sheet_w = report.page_sizes[0].width;
    var strikes0: usize = 0;
    var highlights0: usize = 0;
    for (annots0) |a| {
        if (a.annot_type == .strike_out) {
            strikes0 += 1;
            try std.testing.expect(a.rect.x1 < sheet_w / 2);
        } else if (a.annot_type == .highlight) {
            highlights0 += 1;
            try std.testing.expect(a.rect.x0 > sheet_w / 2);
        }
    }
    try std.testing.expect(strikes0 >= 1);
    try std.testing.expect(highlights0 >= 1);

    // Sheet headings over their changes
    const outline = report.getOutline();
    try std.testing.expect(outline.len >= 3);
    try std.testing.expectEqual(@as(u32, 0), outline[0].depth);
    try std.testing.expect(std.mem.find(u8, outline[0].title, "Page 1") != null);
    try std.testing.expectEqual(@as(u32, 1), outline[1].depth);
    try std.testing.expect(std.mem.find(u8, outline[1].title, "30") != null);
}

test "Files.analyze places changes, follows unchanged text across pages, and ignores annotations" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    const old_path = tmpPath("trapezist_analyze_old.pdf");
    const new_path = tmpPath("trapezist_analyze_new.pdf");
    defer std.Io.Dir.deleteFileAbsolute(io, old_path) catch {};
    defer std.Io.Dir.deleteFileAbsolute(io, new_path) catch {};

    const body = "BT /F1 12 Tf 50 700 Td (Alpha beta gamma delta) Tj 0 -100 Td (Epsilon zeta eta theta) Tj 0 -100 Td (Iota kappa lambda mu) Tj ET";
    const edited = "BT /F1 12 Tf 50 700 Td (Alpha beta gamma delta) Tj 0 -100 Td (Epsilon zeta theta) Tj 0 -100 Td (Iota kappa lambda mu nu) Tj ET";
    const cover = "BT /F1 12 Tf 50 700 Td (A cover page added in front) Tj ET";
    const font = "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>";
    try writePdf(io, old_path, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Contents 4 0 R /Resources << /Font << /F1 5 0 R >> >> >>",
        std.fmt.comptimePrint("<< /Length {d} >> stream\n{s}\nendstream", .{ body.len, body }),
        font,
    });
    // A note drawn over the edited page, with words of its own
    const note = "BT /F1 10 Tf 2 4 Td (Reviewer note words) Tj ET";
    try writePdf(io, new_path, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R 6 0 R] /Count 2 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Contents 4 0 R /Resources << /Font << /F1 5 0 R >> >> >>",
        std.fmt.comptimePrint("<< /Length {d} >> stream\n{s}\nendstream", .{ cover.len, cover }),
        font,
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Contents 7 0 R /Resources << /Font << /F1 5 0 R >> >> /Annots [8 0 R] >>",
        std.fmt.comptimePrint("<< /Length {d} >> stream\n{s}\nendstream", .{ edited.len, edited }),
        "<< /Type /Annot /Subtype /FreeText /Rect [300 300 500 320] /Contents (Reviewer note words) /DA (/F1 10 Tf 0 g) /AP << /N 9 0 R >> >>",
        std.fmt.comptimePrint("<< /Type /XObject /Subtype /Form /BBox [0 0 200 20] /Resources << /Font << /F1 5 0 R >> >> /Length {d} >> stream\n{s}\nendstream", .{ note.len, note }),
    });

    const ctx = Document.Files.newContext(io) orelse return error.OutOfMemory;
    defer Document.freeContext(ctx);
    var cmp = try Document.Files.analyze(alloc, io, ctx, onDisk(old_path, null), onDisk(new_path, null), null);
    defer cmp.deinit();

    // The cover, "eta" deleted, "nu" inserted; the note's words aren't a change
    try std.testing.expectEqual(3, cmp.count());
    try std.testing.expectEqual(.insert, cmp.kind(0));
    try std.testing.expectEqual(.delete, cmp.kind(1));
    try std.testing.expectEqual(.insert, cmp.kind(2));

    var marks: std.ArrayList(Document.Files.CompareMark) = .empty;
    defer marks.deinit(alloc);
    try cmp.marks(alloc, .old, 1, &marks);
    try std.testing.expectEqual(1, marks.items.len);
    try std.testing.expectEqual(0, marks.items[0].page);
    // y down from the top: the second line
    try std.testing.expectApproxEqAbs(@as(f32, 792 - 600), marks.items[0].rect.y1, 4);
    // No words of the deletion in the new version: a caret before "theta", on page 2
    try std.testing.expect(cmp.caret(.old, 1) == null);
    const caret = cmp.caret(.new, 1).?;
    try std.testing.expectEqual(1, caret.page);
    try std.testing.expectApproxEqAbs(caret.rect.y1, marks.items[0].rect.y1, 4);
    // An insertion at the end has its caret after the last word
    const end = cmp.caret(.old, 2).?;
    try std.testing.expect(end.rect.x0 > 100);

    // Level text, across the added cover
    const third = cmp.follow(.old, .{ .page = 0, .y = 792 - 512 }).?;
    try std.testing.expectEqual(1, third.page);
    try std.testing.expectApproxEqAbs(@as(f32, 792 - 512), third.y, 2);
    const back = cmp.follow(.new, .{ .page = 1, .y = 150 }).?;
    try std.testing.expectEqual(0, back.page);
    try std.testing.expectApproxEqAbs(@as(f32, 150), back.y, 2);
    // Down the added cover and on, the old version only ever moves down, never back
    var last: f32 = -1;
    for (0..2) |page| {
        var y: f32 = 0;
        while (y < 792) : (y += 24) {
            const to = cmp.follow(.new, .{ .page = page, .y = y }).?;
            try std.testing.expectEqual(0, to.page);
            try std.testing.expect(to.y >= last);
            last = to.y;
        }
    }

    try std.testing.expect(cmp.key(1) != cmp.key(2));
}

test "Files.compare joins hyphenated words across line breaks and honors custom Labels" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);

    const hyph_path = tmpPath("trapezist_compare_hyph.pdf");
    const flat_path = tmpPath("trapezist_compare_flat.pdf");
    const diff_path = tmpPath("trapezist_compare_diff.pdf");
    const out_path = tmpPath("trapezist_compare_hyph_out.pdf");
    defer std.Io.Dir.deleteFileAbsolute(io, hyph_path) catch {};
    defer std.Io.Dir.deleteFileAbsolute(io, flat_path) catch {};
    defer std.Io.Dir.deleteFileAbsolute(io, diff_path) catch {};
    defer std.Io.Dir.deleteFileAbsolute(io, out_path) catch {};

    const hyph_p1 = "BT /F1 12 Tf 50 700 Td (The agreement docu-) Tj 0 -16 Td (ment is ready for review.) Tj ET";
    const flat_p1 = "BT /F1 12 Tf 50 700 Td (The agreement document is ready for review.) Tj ET";
    const diff_p1 = "BT /F1 12 Tf 50 700 Td (The agreement contract is ready for review.) Tj ET";

    inline for (.{ .{ hyph_path, hyph_p1 }, .{ flat_path, flat_p1 }, .{ diff_path, diff_p1 } }) |pair| {
        try writePdf(io, pair[0], &.{
            "<< /Type /Catalog /Pages 2 0 R >>",
            "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
            "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Contents 4 0 R /Resources << /Font << /F1 5 0 R >> >> >>",
            std.fmt.comptimePrint("<< /Length {d} >> stream\n{s}\nendstream", .{ pair[1].len, pair[1] }),
            "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
        });
    }

    const ctx = Document.Files.newContext(io) orelse return error.OutOfMemory;
    defer Document.freeContext(ctx);

    const same = try Document.Files.compare(io, ctx, onDisk(hyph_path, null), onDisk(flat_path, null), .{ .path = out_path }, .{}, null);
    try std.testing.expect(same.identical());
    // Nothing written for identical files
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.accessAbsolute(io, out_path, .{}));

    // Reordered labels
    const labels: Document.Files.CompareLabels = .{
        .replaced = "New %2$s (was %1$s)",
        .page_pair = "S %d/%d",
    };
    const changed = try Document.Files.compare(io, ctx, onDisk(hyph_path, null), onDisk(diff_path, null), .{ .path = out_path }, labels, null);
    try std.testing.expectEqual(@as(usize, 1), changed.replaced);

    const report = try Document.open(alloc, io, out_path, null, &err_buf);
    defer report.deinit();
    const outline = report.getOutline();
    try std.testing.expectEqual(@as(usize, 2), outline.len);
    try std.testing.expectEqualStrings("S 1/1", outline[0].title);
    try std.testing.expectEqualStrings("New contract (was document)", outline[1].title);
}

// ---- Certificate signatures ----

/// A self-signed certificate for "Test Signer", allowed to sign
fn testCertificate() !signing.Certificate {
    const leaf = try signing.TestPki.issue("Test Signer", null, "critical,digitalSignature,nonRepudiation", false);
    defer leaf.deinit();
    const file = try signing.TestPki.p12(leaf, &.{}, "secret", 0, true);
    defer std.testing.allocator.free(file);
    return signing.Certificate.open(file, "secret");
}

/// A signature in a saved file: its CMS, the bytes its /ByteRange covers, its /SubFilter
const SignedPart = struct {
    cms: []u8,
    covered: []u8,
    sub_filter: []u8,

    fn deinit(self: SignedPart, alloc: std.mem.Allocator) void {
        alloc.free(self.cms);
        alloc.free(self.covered);
        alloc.free(self.sub_filter);
    }
};

/// The signatures of the top-level fields of the PDF at `path`, in field order
fn signedParts(alloc: std.mem.Allocator, io: std.Io, path: [:0]const u8) ![]SignedPart {
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(16 * 1024 * 1024));
    defer alloc.free(bytes);
    const ctx = mupdf.Ctx.init(std.testing.io, 0) orelse return error.OutOfMemory;
    defer ctx.deinit();
    const fz = mupdf.context(ctx);
    const pdf = (try mupdf.call(fz, .pdf_open_document, .{path.ptr})) orelse return error.TestUnexpectedResult;
    defer mc.pdf_drop_document(fz, pdf);

    var parts: std.ArrayList(SignedPart) = .empty;
    errdefer {
        for (parts.items) |part| part.deinit(alloc);
        parts.deinit(alloc);
    }
    const fields = try mupdf.formFields(fz, pdf);
    for (0..try mupdf.arrayLen(fz, fields)) |i| {
        const v = try mupdf.get(fz, try mupdf.arrayGet(fz, fields, i), "V") orelse continue;
        const range = try mupdf.get(fz, v, "ByteRange") orelse continue;
        var covered: std.ArrayList(u8) = .empty;
        errdefer covered.deinit(alloc);
        var k: usize = 0;
        while (k + 1 < try mupdf.arrayLen(fz, range)) : (k += 2) {
            const at: usize = @intCast(try mupdf.call(fz, .pdf_to_int64, .{try mupdf.arrayGet(fz, range, k)}));
            const len: usize = @intCast(try mupdf.call(fz, .pdf_to_int64, .{try mupdf.arrayGet(fz, range, k + 1)}));
            try covered.appendSlice(alloc, bytes[at .. at + len]);
        }
        const contents = try mupdf.get(fz, v, "Contents");
        const cms = try alloc.dupe(u8, mc.pdf_to_str_buf(fz, contents)[0..mc.pdf_to_str_len(fz, contents)]);
        errdefer alloc.free(cms);
        const sub_filter = try alloc.dupe(u8, try mupdf.toName(fz, try mupdf.get(fz, v, "SubFilter")));
        errdefer alloc.free(sub_filter);
        try parts.append(alloc, .{ .cms = cms, .covered = try covered.toOwnedSlice(alloc), .sub_filter = sub_filter });
    }
    return parts.toOwnedSlice(alloc);
}

fn freeSignedParts(alloc: std.mem.Allocator, parts: []SignedPart) void {
    for (parts) |part| part.deinit(alloc);
    alloc.free(parts);
}

test "signing with a certificate saves a PAdES signature over the file, and a second keeps the first" {
    if (comptime !signing.available) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);
    const path = tmpPath("trapezist_sign_test.pdf");
    const once = tmpPath("trapezist_sign_test_once.pdf");
    const twice = tmpPath("trapezist_sign_test_twice.pdf");
    defer for ([_][:0]const u8{ path, once, twice }) |p| std.Io.Dir.deleteFileAbsolute(io, p) catch {};
    try writeBlankPdf(io, path, 2);
    const cert = try testCertificate();
    defer cert.deinit();

    {
        const doc = try Document.open(alloc, io, path, null, &err_buf);
        defer doc.deinit();
        try std.testing.expectError(error.SignFailed, doc.signWithCertificate(0, .{ .rect = .{ .x0 = 72, .y0 = 72, .x1 = 72, .y1 = 122 } }, cert, .{}, once));
        _ = try doc.signWithCertificate(1, .{ .rect = .{ .x0 = 72, .y0 = 72, .x1 = 272, .y1 = 122 } }, cert, .{
            .text = "Signed by Test Signer",
            .reason = "Approval",
            .location = "Barcelona",
        }, once);
    }
    {
        const parts = try signedParts(alloc, io, once);
        defer freeSignedParts(alloc, parts);
        try std.testing.expectEqual(1, parts.len);
        try std.testing.expectEqualStrings("ETSI.CAdES.detached", parts[0].sub_filter);
        try std.testing.expect(try signing.verifyDetached(parts[0].cms, parts[0].covered));
    }
    {
        const doc = try Document.open(alloc, io, once, null, &err_buf);
        defer doc.deinit();
        const sigs = try doc.signatures(alloc);
        defer Document.freeSignatures(alloc, sigs);
        try std.testing.expectEqual(1, sigs.len);
        try std.testing.expectEqualStrings("Signature0", sigs[0].field.?);
        try std.testing.expectEqualStrings("Test Signer", sigs[0].signer.?);
        try std.testing.expectEqualStrings("Approval", sigs[0].reason.?);
        try std.testing.expectEqualStrings("Barcelona", sigs[0].location.?);
        try std.testing.expectEqual(false, sigs[0].changed);
        try std.testing.expect(sigs[0].date != null);

        _ = try doc.signWithCertificate(0, .{ .rect = .{ .x0 = 72, .y0 = 200, .x1 = 272, .y1 = 250 } }, cert, .{}, twice);
    }
    {
        const parts = try signedParts(alloc, io, twice);
        defer freeSignedParts(alloc, parts);
        try std.testing.expectEqual(2, parts.len);
        for (parts) |part| try std.testing.expect(try signing.verifyDetached(part.cms, part.covered));
        // The first covers the file as it was, the second all of it
        try std.testing.expect(parts[0].covered.len < parts[1].covered.len);

        const doc = try Document.open(alloc, io, twice, null, &err_buf);
        defer doc.deinit();
        const sigs = try doc.signatures(alloc);
        defer Document.freeSignatures(alloc, sigs);
        try std.testing.expectEqual(2, sigs.len);
        try std.testing.expectEqual(true, sigs[0].changed);
        try std.testing.expectEqual(false, sigs[1].changed);
        try std.testing.expectEqualStrings("Signature1", sigs[1].field.?);
    }
}

test "a field added on a page stored turned is drawn upright, in the box as shown" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);
    const path = tmpPath("trapezist_field_rotated_test.pdf");
    const saved = tmpPath("trapezist_field_rotated_test_saved.pdf");
    defer for ([_][:0]const u8{ path, saved }) |p| std.Io.Dir.deleteFileAbsolute(io, p) catch {};
    try writePdf(io, path, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Rotate 90 >>",
    });
    {
        const doc = try Document.open(alloc, io, path, null, &err_buf);
        defer doc.deinit();
        const obj = try doc.addField(0, .text, .{ .x0 = 72, .y0 = 72, .x1 = 372, .y1 = 102 }, null);
        try doc.setTextWidgetValue(0, obj, "Upright");
        try doc.save(saved, true);
    }
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, saved, alloc, .limited(16 * 1024 * 1024));
    defer alloc.free(bytes);
    // Turned back by the page's rotation, which MuPDF reads from /MK /R
    try std.testing.expect(std.mem.find(u8, bytes, "/R 90") != null);
    try std.testing.expect(std.mem.find(u8, bytes, "/BBox[0 0 300 30]") != null);
    try std.testing.expect(std.mem.find(u8, bytes, "/Matrix[0 1 -1 0 ") != null);
}

test "a signature on a page stored turned is drawn upright where it was put" {
    if (comptime !signing.available) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);
    const path = tmpPath("trapezist_sign_rotated_test.pdf");
    const signed = tmpPath("trapezist_sign_rotated_test_signed.pdf");
    defer for ([_][:0]const u8{ path, signed }) |p| std.Io.Dir.deleteFileAbsolute(io, p) catch {};
    const cert = try testCertificate();
    defer cert.deinit();
    const rect: geometry.RectPt = .{ .x0 = 72, .y0 = 72, .x1 = 272, .y1 = 122 };
    // The appearance keeps the box's shape as shown, turned back by the page's /Rotate
    inline for (.{ .{ 90, "/Matrix[0 1 -1 0 0 0]" }, .{ 180, "/Matrix[-1 0 0 -1 0 0]" }, .{ 270, "/Matrix[0 -1 1 0 0 0]" } }) |case| {
        try writePdf(io, path, &.{
            "<< /Type /Catalog /Pages 2 0 R >>",
            "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
            std.fmt.comptimePrint("<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Rotate {d} >>", .{case[0]}),
        });
        var obj: i32 = undefined;
        {
            const doc = try Document.open(alloc, io, path, null, &err_buf);
            defer doc.deinit();
            obj = (try doc.signWithCertificate(0, .{ .rect = rect }, cert, .{ .text = "Signed by Test Signer" }, signed)).obj;
        }
        const doc = try Document.open(alloc, io, signed, null, &err_buf);
        defer doc.deinit();
        const sigs = try doc.signatures(alloc);
        defer Document.freeSignatures(alloc, sigs);
        try std.testing.expect(sigs[0].check.?.intact);
        const at = doc.findAnnot(.{ .page_index = 0, .obj_num = obj }).?.rect;
        try std.testing.expectApproxEqAbs(rect.x0, at.x0, 0.01);
        try std.testing.expectApproxEqAbs(rect.y0, at.y0, 0.01);
        try std.testing.expectApproxEqAbs(rect.x1, at.x1, 0.01);
        try std.testing.expectApproxEqAbs(rect.y1, at.y1, 0.01);

        const bytes = try std.Io.Dir.cwd().readFileAlloc(io, signed, alloc, .limited(16 * 1024 * 1024));
        defer alloc.free(bytes);
        try std.testing.expect(std.mem.find(u8, bytes, "/BBox[0 0 200 50]") != null);
        try std.testing.expect(std.mem.find(u8, bytes, case[1]) != null);
    }
}

test "a signature is checked: intact until a byte it covers changes, and by whose certificate" {
    if (comptime !signing.available) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);
    const path = tmpPath("trapezist_check_sig_test.pdf");
    const signed = tmpPath("trapezist_check_sig_test_signed.pdf");
    defer for ([_][:0]const u8{ path, signed }) |p| std.Io.Dir.deleteFileAbsolute(io, p) catch {};
    try writeBlankPdf(io, path, 1);
    {
        const doc = try Document.open(alloc, io, path, null, &err_buf);
        defer doc.deinit();
        const cert = try testCertificate();
        defer cert.deinit();
        _ = try doc.signWithCertificate(0, .{ .rect = .{ .x0 = 72, .y0 = 72, .x1 = 272, .y1 = 122 } }, cert, .{}, signed);
    }
    {
        const doc = try Document.open(alloc, io, signed, null, &err_buf);
        defer doc.deinit();
        const sigs = try doc.signatures(alloc);
        defer Document.freeSignatures(alloc, sigs);
        const check = sigs[0].check.?;
        try std.testing.expect(check.intact);
        try std.testing.expectEqual(signing.Trust.self_signed, check.trust);
        try std.testing.expectEqualStrings("Test Signer", check.signer.?.name);
        try std.testing.expectEqual(0, sigs[0].page.?);
        try std.testing.expect(sigs[0].widget != null);
        try std.testing.expectEqual(Document.Signature.Verdict.self_signed, sigs[0].verdict());
        try std.testing.expectEqual(Document.Signature.Severity.warning, sigs[0].severity());
        try std.testing.expectEqualStrings("Test Signer", sigs[0].signerName().?);
    }

    // A byte of the page's MediaBox, inside the first signed range
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, signed, alloc, .limited(16 * 1024 * 1024));
    defer alloc.free(bytes);
    const at = std.mem.find(u8, bytes, "612").?;
    bytes[at] = '7';
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = signed, .data = bytes });
    const doc = try Document.open(alloc, io, signed, null, &err_buf);
    defer doc.deinit();
    const sigs = try doc.signatures(alloc);
    defer Document.freeSignatures(alloc, sigs);
    try std.testing.expect(!sigs[0].check.?.intact);
    try std.testing.expectEqual(Document.Signature.Verdict.broken, sigs[0].verdict());
    try std.testing.expectEqual(Document.Signature.Severity.bad, sigs[0].severity());
}

test "a signature's verdict, severity and notes follow its check and whether the file changed since" {
    const Sig = Document.Signature;
    var sig: Sig = .{ .changed = false, .field = @constCast("Signature1") };
    try std.testing.expectEqual(Sig.Verdict.unchecked, sig.verdict());
    try std.testing.expectEqual(Sig.Severity.none, sig.severity());
    try std.testing.expectEqualStrings("Signature1", sig.signerName().?);
    try std.testing.expectEqual(null, sig.revocationNote());
    try std.testing.expectEqual(false, sig.changeNote().?);
    sig.changed = true;
    try std.testing.expectEqual(Sig.Severity.warning, sig.severity());

    sig.check = .{ .intact = true, .trust = .trusted, .signer = null };
    try std.testing.expectEqual(Sig.Verdict.trusted, sig.verdict());
    try std.testing.expectEqual(Sig.Severity.warning, sig.severity());
    try std.testing.expectEqual(Sig.RevocationNote.unchecked, sig.revocationNote().?);
    sig.changed = false;
    try std.testing.expectEqual(Sig.Severity.good, sig.severity());
    sig.check.?.revocation = .{ .status = .good, .stored = true };
    try std.testing.expectEqual(Sig.RevocationNote.stored, sig.revocationNote().?);
    sig.check.?.revocation.revoked_at = 1_700_000_000;
    try std.testing.expectEqual(Sig.RevocationNote.revoked_after, sig.revocationNote().?);

    sig.check.?.revocation = .{ .status = .revoked };
    try std.testing.expectEqual(Sig.Verdict.revoked, sig.verdict());
    try std.testing.expectEqual(Sig.Severity.bad, sig.severity());
    try std.testing.expectEqual(null, sig.revocationNote());

    sig.check.?.revocation = .{ .status = .unknown };
    sig.check.?.trust = .untrusted;
    try std.testing.expectEqual(Sig.Verdict.untrusted, sig.verdict());
    try std.testing.expectEqual(null, sig.revocationNote());

    // Broken and unchanged says nothing of changes, as that would read as untouched
    sig.check.?.intact = false;
    try std.testing.expectEqual(Sig.Verdict.broken, sig.verdict());
    try std.testing.expectEqual(null, sig.changeNote());
    sig.changed = true;
    try std.testing.expectEqual(true, sig.changeNote().?);
}

test "a signature's preview is drawn at the size of its box" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);
    const path = tmpPath("trapezist_sig_preview_test.pdf");
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};
    try writeBlankPdf(io, path, 1);
    const doc = try Document.open(alloc, io, path, null, &err_buf);
    defer doc.deinit();
    const pix = doc.signaturePreview(.{ .x = 220, .y = 70 }, .{ .text = "Digitally signed by Test Signer" }, "Test Signer", 2, 0).?;
    defer pix.deinit();
    try std.testing.expectEqual(440, pix.width);
    try std.testing.expectEqual(140, pix.height);
    // Something is drawn on the white
    const inked = for (0..pix.len / 4) |i| {
        if (pix.samples[i * 4] < 128) break true;
    } else false;
    try std.testing.expect(inked);
    try std.testing.expect(doc.signaturePreview(.{ .x = 0, .y = 70 }, .{}, "", 2, 0) == null);
    // Turned with the page
    const turned = doc.signaturePreview(.{ .x = 220, .y = 70 }, .{}, "Test Signer", 1, 90).?;
    defer turned.deinit();
    try std.testing.expectEqual(70, turned.width);
    try std.testing.expectEqual(220, turned.height);
}

test "a signature shows the handwritten signature, the details, or both, each alone filling the box" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);
    // A red square as the handwritten signature, taken from a PDF as a PNG
    const pdf_path = tmpPath("trapezist_sig_modes_image.pdf");
    defer std.Io.Dir.deleteFileAbsolute(io, pdf_path) catch {};
    try writeImagePdf(io, pdf_path, "/Width 2 /Height 2 /ColorSpace /DeviceRGB /BitsPerComponent 8", "\xff\x00\x00\xff\x00\x00\xff\x00\x00\xff\x00\x00");
    const png_path = tmpPath("trapezist_sig_modes_image.png");
    defer std.Io.Dir.deleteFileAbsolute(io, png_path) catch {};
    {
        const src = try Document.open(alloc, io, pdf_path, null, &err_buf);
        defer src.deinit();
        const img = try src.extractImage(alloc, 0, 200, 200);
        defer alloc.free(img.bytes);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = png_path, .data = img.bytes });
    }
    const doc = try Document.open(alloc, io, pdf_path, null, &err_buf);
    defer doc.deinit();

    const size: geometry.PointPt = .{ .x = 220, .y = 70 };
    const Probe = struct {
        fn red(pix: Document.RenderedPixmap, x: usize, y: usize) bool {
            const px = pix.samples[y * @as(usize, @intCast(pix.stride)) + x * 4 ..][0..4];
            return px[0] > 200 and px[1] < 60 and px[2] < 60;
        }
        /// Any dark pixel in columns [x0, x1)
        fn inked(pix: Document.RenderedPixmap, x0: usize, x1: usize) bool {
            for (0..@intCast(pix.height)) |y| for (x0..x1) |x| {
                const px = pix.samples[y * @as(usize, @intCast(pix.stride)) + x * 4 ..][0..4];
                if (px[0] < 100 and px[1] < 100 and px[2] < 100) return true;
            };
            return false;
        }
    };
    // Beside the details, the square keeps to the left half: 20 to 90 pt across
    const full = doc.signaturePreview(size, .{ .image_path = png_path, .text = "Digitally signed by Test" }, "Test", 1, 0).?;
    defer full.deinit();
    try std.testing.expect(Probe.red(full, 55, 35));
    try std.testing.expect(!Probe.red(full, 100, 35));
    try std.testing.expect(Probe.inked(full, 115, 220));
    // Alone, it is centred in the whole box: 75 to 145 pt
    const alone = doc.signaturePreview(size, .{ .image_path = png_path }, "Test", 1, 0).?;
    defer alone.deinit();
    try std.testing.expect(Probe.red(alone, 110, 35));
    try std.testing.expect(!Probe.red(alone, 55, 35));
    // The details alone start at the left edge
    const text = doc.signaturePreview(size, .{ .show_name = false, .text = "Digitally signed by Test" }, "Test", 1, 0).?;
    defer text.deinit();
    try std.testing.expect(Probe.inked(text, 0, 60));
}

test "a handwritten signature takes another ink and keeps its transparency" {
    // Premultiplied: half-covered black turns half-covered blue
    var two = [_]u8{ 0, 0, 0, 128, 9, 9, 9, 0 };
    Document.tintPremultiplied(&two, 2, 1, 8, .{ 0x1a, 0x3c, 0x8c });
    try std.testing.expectEqualSlices(u8, &.{ 13, 30, 70, 128, 0, 0, 0, 0 }, &two);

    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);
    const pdf_path = tmpPath("trapezist_ink_test.pdf");
    try writeBlankPdf(io, pdf_path, 1);
    defer std.Io.Dir.deleteFileAbsolute(io, pdf_path) catch {};
    const doc = try Document.open(alloc, io, pdf_path, null, &err_buf);
    defer doc.deinit();

    // Black ink on the left half, nothing on the right
    const png_path = tmpPath("trapezist_ink_test.png");
    defer std.Io.Dir.deleteFileAbsolute(io, png_path) catch {};
    {
        const fz = mupdf.context(doc.root_ctx);
        const pix = (try mupdf.call(fz, .fz_new_pixmap, .{ mc.fz_device_rgb(fz), @as(c_int, 40), @as(c_int, 20), null, @as(c_int, 1) })).?;
        defer mc.fz_drop_pixmap(fz, pix);
        const stride: usize = @intCast(mc.fz_pixmap_stride(fz, pix));
        const samples = mc.fz_pixmap_samples(fz, pix);
        for (0..20) |y| for (0..40) |x| {
            samples[y * stride + x * 4 ..][0..4].* = if (x < 20) .{ 0, 0, 0, 255 } else .{ 0, 0, 0, 0 };
        };
        try mupdf.call(fz, .fz_save_pixmap_as_png, .{ pix, png_path.ptr });
    }
    // Alone, the 2:1 picture fills the 40x20 box
    const size: geometry.PointPt = .{ .x = 40, .y = 20 };
    const blue = doc.signaturePreview(size, .{ .image_path = png_path, .ink = .{ 0, 0, 255 } }, "Test", 1, 0).?;
    defer blue.deinit();
    const at = struct {
        fn px(pix: Document.RenderedPixmap, x: usize, y: usize) [4]u8 {
            return pix.samples[y * @as(usize, @intCast(pix.stride)) + x * 4 ..][0..4].*;
        }
    }.px;
    const ink = at(blue, 10, 10);
    try std.testing.expect(ink[0] < 40 and ink[1] < 40 and ink[2] > 200);
    const paper = at(blue, 30, 10);
    try std.testing.expect(paper[0] > 200 and paper[1] > 200 and paper[2] > 200);
    // As drawn, it stays black
    const black = doc.signaturePreview(size, .{ .image_path = png_path }, "Test", 1, 0).?;
    defer black.deinit();
    try std.testing.expect(at(black, 10, 10)[2] < 40);

    // A stamp takes the ink too
    _ = try doc.addSignature(0, png_path, 72, 72, 40, 20, .{ 0, 0, 255 });
}

test "an invisible signature shows on no page and checks as any other" {
    if (comptime !signing.available) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);
    const path = tmpPath("trapezist_invisible_sig_test.pdf");
    const signed = tmpPath("trapezist_invisible_sig_test_signed.pdf");
    defer for ([_][:0]const u8{ path, signed }) |p| std.Io.Dir.deleteFileAbsolute(io, p) catch {};
    try writeBlankPdf(io, path, 2);
    {
        const doc = try Document.open(alloc, io, path, null, &err_buf);
        defer doc.deinit();
        const cert = try testCertificate();
        defer cert.deinit();
        _ = try doc.signWithCertificate(0, .invisible, cert, .{ .reason = "Approval" }, signed);
    }
    const parts = try signedParts(alloc, io, signed);
    defer freeSignedParts(alloc, parts);
    try std.testing.expect(try signing.verifyDetached(parts[0].cms, parts[0].covered));

    const doc = try Document.open(alloc, io, signed, null, &err_buf);
    defer doc.deinit();
    const sigs = try doc.signatures(alloc);
    defer Document.freeSignatures(alloc, sigs);
    try std.testing.expectEqual(1, sigs.len);
    try std.testing.expect(sigs[0].check.?.intact);
    try std.testing.expectEqual(0, sigs[0].page.?);
    const annots = doc.getPageAnnots(0);
    try std.testing.expectEqual(1, annots.len);
    try std.testing.expectEqual(Document.WidgetType.signed, annots[0].widget_type);
    try std.testing.expectEqual(0, annots[0].rect.x1 - annots[0].rect.x0);
}

test "a file is signed into a copy, and signed again keeps the first signature" {
    if (comptime !signing.available) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);
    const path = tmpPath("trapezist_sign_file_test.pdf");
    const signed = tmpPath("trapezist_sign_file_test-signed.pdf");
    const twice = tmpPath("trapezist_sign_file_test-signed-signed.pdf");
    defer for ([_][:0]const u8{ path, signed, twice }) |p| std.Io.Dir.deleteFileAbsolute(io, p) catch {};
    try writeBlankPdf(io, path, 1);
    const cert = try testCertificate();
    defer cert.deinit();
    const signer = try Document.prepareSigner(io, cert);
    defer signing.releaseSigner(signer);
    _ = try Document.signFile(alloc, io, path, signed, null, cert, signer, .{ .reason = "Approval" });
    _ = try Document.signFile(alloc, io, signed, twice, null, cert, signer, .{});

    const doc = try Document.open(alloc, io, twice, null, &err_buf);
    defer doc.deinit();
    const sigs = try doc.signatures(alloc);
    defer Document.freeSignatures(alloc, sigs);
    try std.testing.expectEqual(2, sigs.len);
    for (sigs) |s| try std.testing.expect(s.check.?.intact);
    // The source is left as it was
    const src = try Document.open(alloc, io, path, null, &err_buf);
    defer src.deinit();
    const none = try src.signatures(alloc);
    defer Document.freeSignatures(alloc, none);
    try std.testing.expectEqual(0, none.len);
}

test "a document tells when a certificate signed it, and signing once skips it then" {
    if (comptime !signing.available) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);
    const path = tmpPath("trapezist_signed_by_test.pdf");
    const signed = tmpPath("trapezist_signed_by_test-signed.pdf");
    const again = tmpPath("trapezist_signed_by_test-again.pdf");
    defer for ([_][:0]const u8{ path, signed, again }) |p| std.Io.Dir.deleteFileAbsolute(io, p) catch {};
    try writeBlankPdf(io, path, 1);
    const cert = try testCertificate();
    defer cert.deinit();
    const other = try testCertificate();
    defer other.deinit();
    const signer = try Document.prepareSigner(io, cert);
    defer signing.releaseSigner(signer);
    _ = try Document.signFile(alloc, io, path, signed, null, cert, signer, .{ .once = true });

    const doc = try Document.open(alloc, io, signed, null, &err_buf);
    defer doc.deinit();
    const before = doc.signedBy(cert) orelse return error.TestExpectedEqual;
    try std.testing.expect(before.date != null);
    try std.testing.expectEqual(null, doc.signedBy(other));
    try std.testing.expect(try Document.signedByFile(alloc, io, signed, null, cert) != null);
    try std.testing.expectEqual(null, try Document.signedByFile(alloc, io, path, null, cert));
    try std.testing.expectError(error.SignedAlready, Document.signFile(alloc, io, signed, again, null, cert, signer, .{ .once = true }));
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.accessAbsolute(io, again, .{}));
}

test "only the latest signature is removed, going back to the file before it" {
    if (comptime !signing.available) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);
    const path = tmpPath("trapezist_unsign_test.pdf");
    const signed = tmpPath("trapezist_unsign_test-signed.pdf");
    const twice = tmpPath("trapezist_unsign_test-twice.pdf");
    const back = tmpPath("trapezist_unsign_test-back.pdf");
    defer for ([_][:0]const u8{ path, signed, twice, back }) |p| std.Io.Dir.deleteFileAbsolute(io, p) catch {};
    try writeBlankPdf(io, path, 1);
    const cert = try testCertificate();
    defer cert.deinit();
    const signer = try Document.prepareSigner(io, cert);
    defer signing.releaseSigner(signer);
    _ = try Document.signFile(alloc, io, path, signed, null, cert, signer, .{});
    _ = try Document.signFile(alloc, io, signed, twice, null, cert, signer, .{});

    {
        const doc = try Document.open(alloc, io, twice, null, &err_buf);
        defer doc.deinit();
        const sigs = try doc.listSignatures(alloc);
        defer Document.freeSignatures(alloc, sigs);
        var removable: usize = 0;
        for (sigs) |sig| removable += @intFromBool(sig.removable);
        try std.testing.expectEqual(1, removable);
    }
    const read = std.Io.Dir.cwd();
    try Document.removeLatestSignature(alloc, io, onDisk(twice, null), .{ .path = back });
    const once_bytes = try read.readFileAlloc(io, signed, alloc, .unlimited);
    defer alloc.free(once_bytes);
    const back_bytes = try read.readFileAlloc(io, back, alloc, .unlimited);
    defer alloc.free(back_bytes);
    try std.testing.expectEqualSlices(u8, once_bytes, back_bytes);

    // The same in memory
    const twice_bytes = try read.readFileAlloc(io, twice, alloc, .unlimited);
    defer alloc.free(twice_bytes);
    var trimmed: []u8 = &.{};
    try Document.removeLatestSignature(alloc, io, .{ .from = .{ .bytes = twice_bytes } }, .{ .bytes = &trimmed });
    defer std.c.free(trimmed.ptr);
    try std.testing.expectEqualSlices(u8, once_bytes, trimmed);

    // In place, back to the blank file, which has none to remove
    try Document.removeLatestSignature(alloc, io, onDisk(back, null), .{ .path = back });
    const blank_bytes = try read.readFileAlloc(io, path, alloc, .unlimited);
    defer alloc.free(blank_bytes);
    const none_bytes = try read.readFileAlloc(io, back, alloc, .unlimited);
    defer alloc.free(none_bytes);
    try std.testing.expectEqualSlices(u8, blank_bytes, none_bytes);
    try std.testing.expectError(error.NotRemovable, Document.removeLatestSignature(alloc, io, onDisk(back, null), .{ .path = back }));
}

test "a signature in the file as first saved isn't removable" {
    if (comptime !signing.available) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);
    const path = tmpPath("trapezist_unsign_first_test.pdf");
    const signed = tmpPath("trapezist_unsign_first_test-signed.pdf");
    const whole = tmpPath("trapezist_unsign_first_test-whole.pdf");
    defer for ([_][:0]const u8{ path, signed, whole }) |p| std.Io.Dir.deleteFileAbsolute(io, p) catch {};
    try writeBlankPdf(io, path, 1);
    const cert = try testCertificate();
    defer cert.deinit();
    const signer = try Document.prepareSigner(io, cert);
    defer signing.releaseSigner(signer);
    _ = try Document.signFile(alloc, io, path, signed, null, cert, signer, .{});
    // Written whole, the signature's version is the first
    {
        const doc = try Document.open(alloc, io, signed, null, &err_buf);
        defer doc.deinit();
        const bytes = try doc.saveToMemory(false);
        defer std.c.free(bytes.ptr);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = whole, .data = bytes });
    }
    const doc = try Document.open(alloc, io, whole, null, &err_buf);
    defer doc.deinit();
    const sigs = try doc.listSignatures(alloc);
    defer Document.freeSignatures(alloc, sigs);
    try std.testing.expectEqual(1, sigs.len);
    try std.testing.expect(!sigs[0].removable);
    try std.testing.expectError(error.NotRemovable, Document.removeLatestSignature(alloc, io, onDisk(whole, null), .{ .path = whole }));
}

test "a signed field isn't deleted, as its signature covers it" {
    if (comptime !signing.available) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);
    const path = tmpPath("trapezist_signed_field_delete_test.pdf");
    const signed = tmpPath("trapezist_signed_field_delete_test-signed.pdf");
    defer for ([_][:0]const u8{ path, signed }) |p| std.Io.Dir.deleteFileAbsolute(io, p) catch {};
    try writeBlankPdf(io, path, 1);
    const cert = try testCertificate();
    defer cert.deinit();
    const signer = try Document.prepareSigner(io, cert);
    defer signing.releaseSigner(signer);
    _ = try Document.signFile(alloc, io, path, signed, null, cert, signer, .{});
    const doc = try Document.open(alloc, io, signed, null, &err_buf);
    defer doc.deinit();
    const sigs = try doc.listSignatures(alloc);
    defer Document.freeSignatures(alloc, sigs);
    try std.testing.expectError(error.SignedField, doc.deleteAnnot(sigs[0].page orelse 0, sigs[0].widget.?, false));
    try std.testing.expect(!doc.hasUnsavedChanges());
}

test "signing fills a signature field the document has, once" {
    if (comptime !signing.available) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);
    const path = tmpPath("trapezist_sign_field_test.pdf");
    const signed = tmpPath("trapezist_sign_field_test_signed.pdf");
    const again = tmpPath("trapezist_sign_field_test_again.pdf");
    defer for ([_][:0]const u8{ path, signed, again }) |p| std.Io.Dir.deleteFileAbsolute(io, p) catch {};
    try writePdf(io, path, &.{
        "<< /Type /Catalog /Pages 2 0 R /AcroForm << /Fields [4 0 R] >> >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Annots [4 0 R] >>",
        "<< /Type /Annot /Subtype /Widget /FT /Sig /T (Employee) /Rect [72 72 272 122] /P 3 0 R /F 4 >>",
    });
    const cert = try testCertificate();
    defer cert.deinit();

    {
        const doc = try Document.open(alloc, io, path, null, &err_buf);
        defer doc.deinit();
        try std.testing.expectEqual(4, (try doc.signWithCertificate(0, .{ .field = 4 }, cert, .{ .text = "Test Signer" }, signed)).obj);
    }
    const parts = try signedParts(alloc, io, signed);
    defer freeSignedParts(alloc, parts);
    try std.testing.expectEqual(1, parts.len);
    try std.testing.expect(try signing.verifyDetached(parts[0].cms, parts[0].covered));

    const doc = try Document.open(alloc, io, signed, null, &err_buf);
    defer doc.deinit();
    const sigs = try doc.signatures(alloc);
    defer Document.freeSignatures(alloc, sigs);
    try std.testing.expectEqualStrings("Employee", sigs[0].field.?);
    // The fixture's widget gives its page with /P
    try std.testing.expectEqual(4, sigs[0].widget.?);
    try std.testing.expectEqual(0, sigs[0].page.?);
    try std.testing.expectError(error.SignFailed, doc.signWithCertificate(0, .{ .field = 4 }, cert, .{}, again));
}

test "a signature field added for someone to sign reads as one, and as signed once signed" {
    if (comptime !signing.available) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);
    const path = tmpPath("trapezist_add_sig_field_test.pdf");
    const asked = tmpPath("trapezist_add_sig_field_test_asked.pdf");
    const signed = tmpPath("trapezist_add_sig_field_test_signed.pdf");
    defer for ([_][:0]const u8{ path, asked, signed }) |p| std.Io.Dir.deleteFileAbsolute(io, p) catch {};
    try writeBlankPdf(io, path, 1);

    {
        const doc = try Document.open(alloc, io, path, null, &err_buf);
        defer doc.deinit();
        const field = try doc.addField(0, .signature, .{ .x0 = 72, .y0 = 72, .x1 = 272, .y1 = 122 }, null);
        const props = try doc.fieldProps(alloc, 0, field);
        defer Document.freeFieldProps(alloc, props);
        try std.testing.expectEqualStrings("Signature0", props.name);
        try doc.save(asked, false);
    }
    const field = blk: {
        const doc = try Document.open(alloc, io, asked, null, &err_buf);
        defer doc.deinit();
        const annots = doc.getPageAnnots(0);
        try std.testing.expectEqual(1, annots.len);
        try std.testing.expectEqual(Document.WidgetType.signature, annots[0].widget_type);
        const cert = try testCertificate();
        defer cert.deinit();
        break :blk (try doc.signWithCertificate(0, .{ .field = annots[0].obj_num }, cert, .{}, signed)).obj;
    };
    const doc = try Document.open(alloc, io, signed, null, &err_buf);
    defer doc.deinit();
    const annots = doc.getPageAnnots(0);
    try std.testing.expectEqual(1, annots.len);
    try std.testing.expectEqual(field, annots[0].obj_num);
    try std.testing.expectEqual(Document.WidgetType.signed, annots[0].widget_type);
}

test "signing a repaired document writes it whole, unless that would break its signatures" {
    if (comptime !signing.available) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);
    const path = tmpPath("trapezist_sign_repair_test.pdf");
    const signed = tmpPath("trapezist_sign_repair_test_signed.pdf");
    const broken = tmpPath("trapezist_sign_repair_test_broken.pdf");
    defer for ([_][:0]const u8{ path, signed, broken }) |p| std.Io.Dir.deleteFileAbsolute(io, p) catch {};
    // No xref table or startxref
    {
        const file = try std.Io.Dir.createFileAbsolute(io, path, .{});
        defer file.close(io);
        try file.writeStreamingAll(io,
            \\%PDF-1.4
            \\1 0 obj << /Type /Catalog /Pages 2 0 R >> endobj
            \\2 0 obj << /Type /Pages /Kids [ 3 0 R ] /Count 1 >> endobj
            \\3 0 obj << /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] >> endobj
            \\trailer << /Root 1 0 R >>
            \\%%EOF
            \\
        );
    }
    const cert = try testCertificate();
    defer cert.deinit();
    {
        const doc = try Document.open(alloc, io, path, null, &err_buf);
        defer doc.deinit();
        try std.testing.expect(!doc.canSaveIncrementally());
        _ = try doc.signWithCertificate(0, .{ .rect = .{ .x0 = 72, .y0 = 72, .x1 = 272, .y1 = 122 } }, cert, .{}, signed);
    }
    {
        const parts = try signedParts(alloc, io, signed);
        defer freeSignedParts(alloc, parts);
        try std.testing.expectEqual(1, parts.len);
        try std.testing.expect(try signing.verifyDetached(parts[0].cms, parts[0].covered));
    }

    // The signed file with its xref offset broken, so that it's repaired too
    {
        const bytes = try std.Io.Dir.cwd().readFileAlloc(io, signed, alloc, .limited(16 * 1024 * 1024));
        defer alloc.free(bytes);
        const at = std.mem.findLast(u8, bytes, "startxref").?;
        const file = try std.Io.Dir.createFileAbsolute(io, broken, .{});
        defer file.close(io);
        try file.writeStreamingAll(io, bytes[0..at]);
        try file.writeStreamingAll(io, "startxref\n9\n%%EOF\n");
    }
    const doc = try Document.open(alloc, io, broken, null, &err_buf);
    defer doc.deinit();
    try std.testing.expect(!doc.canSaveIncrementally());
    try std.testing.expectError(error.WouldBreakSignatures, doc.signWithCertificate(0, .{ .rect = .{ .x0 = 72, .y0 = 200, .x1 = 272, .y1 = 250 } }, cert, .{}, signed));
}

test "a signature saved with a placeholder is made after, timestamped or not, and intact" {
    if (comptime !signing.available) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);
    const path = tmpPath("trapezist_sign_later.pdf");
    const signed = tmpPath("trapezist_sign_later_signed.pdf");
    defer for ([_][:0]const u8{ path, signed }) |p| std.Io.Dir.deleteFileAbsolute(io, p) catch {};
    try writeBlankPdf(io, path, 1);
    const cert = try testCertificate();
    defer cert.deinit();
    const server = try signing.TestPki.issue("Later Timestamp Server", null, "critical,digitalSignature", false);
    defer server.deinit();
    try signing.TestPki.forTimestamping(server, null);
    signing.TestNet.server = server;
    defer signing.TestNet.reset();

    for ([_]?[:0]const u8{ signing.TestNet.tsa_url, null }) |url| {
        const signer = try Document.prepareSigner(io, cert);
        defer signing.releaseSigner(signer);
        const slot = blk: {
            const doc = try Document.open(alloc, io, path, null, &err_buf);
            defer doc.deinit();
            break :blk (try doc.signPrepared(0, .{ .rect = .{ .x0 = 72, .y0 = 72, .x1 = 272, .y1 = 122 } }, cert, signer, .{}, signed)).slot;
        };
        // Saved, it's a placeholder that doesn't verify
        {
            const doc = try Document.open(alloc, io, signed, null, &err_buf);
            defer doc.deinit();
            const sigs = try doc.signatures(alloc);
            defer Document.freeSignatures(alloc, sigs);
            try std.testing.expect(sigs[0].check == null or !sigs[0].check.?.intact);
        }
        try std.testing.expect(!try Document.completeSignatureFile(alloc, signing.TestNet.online(), signed, slot, signer, url));

        const doc = try Document.open(alloc, io, signed, null, &err_buf);
        defer doc.deinit();
        const sigs = try doc.signatures(alloc);
        defer Document.freeSignatures(alloc, sigs);
        try std.testing.expectEqual(1, sigs.len);
        try std.testing.expect(sigs[0].check.?.intact);
        try std.testing.expectEqual(url != null, sigs[0].check.?.timestamp != null);
        try std.testing.expectEqual(false, sigs[0].changed.?);
    }
}

test "a signature stopped leaves no file, though made" {
    if (comptime !signing.available) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);
    const path = tmpPath("trapezist_sign_stopped.pdf");
    const signed = tmpPath("trapezist_sign_stopped_signed.pdf");
    for ([_][:0]const u8{ path, signed }) |p| std.Io.Dir.deleteFileAbsolute(io, p) catch {};
    defer for ([_][:0]const u8{ path, signed }) |p| std.Io.Dir.deleteFileAbsolute(io, p) catch {};
    try writeBlankPdf(io, path, 1);
    const cert = try testCertificate();
    defer cert.deinit();
    var stop: signing.Stop = .init(io);
    _ = stop.set();
    const doc = try Document.open(alloc, io, path, null, &err_buf);
    defer doc.deinit();
    try std.testing.expectError(error.SignFailed, doc.signWithCertificate(0, .invisible, cert, .{ .stop = &stop }, signed));
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, signed, .{}));
    // Nor the copy saved beside it, whatever its name
    var dir = try std.Io.Dir.openDirAbsolute(io, std.Io.Dir.path.dirname(signed).?, .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |entry| try std.testing.expect(!std.mem.startsWith(u8, entry.name, std.Io.Dir.path.basename(signed)));
}

test "an issuer the file's DSS keeps makes its signatures' chains, read once for all" {
    if (comptime !signing.available) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);
    const path = tmpPath("trapezist_dss.pdf");
    const once = tmpPath("trapezist_dss_once.pdf");
    const signed = tmpPath("trapezist_dss_signed.pdf");
    defer for ([_][:0]const u8{ path, once, signed }) |p| std.Io.Dir.deleteFileAbsolute(io, p) catch {};
    try writeBlankPdf(io, path, 1);

    const root = try signing.TestPki.issue("DSS Document Root CA", null, "critical,keyCertSign,cRLSign", true);
    defer root.deinit();
    try signing.trustForTesting(root.cert);
    const middle = try signing.TestPki.issue("DSS Document Intermediate CA", root, "critical,keyCertSign,cRLSign", true);
    defer middle.deinit();
    const leaf = try signing.TestPki.issue("Test Signer", middle, "critical,digitalSignature,nonRepudiation", false);
    defer leaf.deinit();
    // Its issuer not carried in the signatures
    const file = try signing.TestPki.p12(leaf, &.{}, "secret", 0, true);
    defer alloc.free(file);
    const cert = try signing.Certificate.open(file, "secret");
    defer cert.deinit();
    const signer = try Document.prepareSigner(io, cert);
    defer signing.releaseSigner(signer);
    _ = try Document.signFile(alloc, io, path, once, null, cert, signer, .{});
    _ = try Document.signFile(alloc, io, once, signed, null, cert, signer, .{});

    const doc = try Document.open(alloc, io, signed, null, &err_buf);
    defer doc.deinit();
    const before = try doc.signatures(alloc);
    defer Document.freeSignatures(alloc, before);
    try std.testing.expectEqual(2, before.len);
    for (before) |sig| try std.testing.expectEqual(signing.Trust.untrusted, sig.check.?.trust);

    const fz = mupdf.context(doc.root_ctx);
    const pdf = mc.pdf_specifics(fz, doc.doc.fz) orelse return error.NotPdf;
    const der = try signing.testDer(middle.cert);
    defer alloc.free(der);
    const buf = mc.fz_new_buffer_from_copied_data(fz, der.ptr, der.len);
    defer mc.fz_drop_buffer(fz, buf);
    const stream = mc.pdf_add_stream(fz, pdf, buf, null, 0);
    defer mc.pdf_drop_obj(fz, stream);
    const certs = mc.pdf_new_array(fz, pdf, 1);
    defer mc.pdf_drop_obj(fz, certs);
    mc.pdf_array_push(fz, certs, stream);
    const dss = mc.pdf_new_dict(fz, pdf, 1);
    defer mc.pdf_drop_obj(fz, dss);
    mc.pdf_dict_puts(fz, dss, "Certs", certs);
    mc.pdf_dict_puts(fz, mc.pdf_dict_gets(fz, mc.pdf_trailer(fz, pdf), "Root"), "DSS", dss);

    const after = try doc.signatures(alloc);
    defer Document.freeSignatures(alloc, after);
    for (after) |sig| try std.testing.expectEqual(signing.Trust.trusted, sig.check.?.trust);
}

test "shrinkMemory drops transient caches while keeping rendering and undo working" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);
    const path = tmpPath("trapezist_shrink_memory.pdf");
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};
    try writeBlankPdf(io, path, 2);

    const doc = try Document.open(alloc, io, path, null, &err_buf);
    defer doc.deinit();

    const ctx = doc.cloneContext() orelse return error.OutOfMemory;
    defer Document.freeContext(ctx);
    const before = doc.renderPage(ctx, 0, 1.0, 0, false, null, true) orelse return error.RenderFailed;
    defer before.deinit();
    _ = try doc.addNote(0, 72, 72, .{ 1.0, 0.9, 0.2 }, "kept note");
    try std.testing.expect(doc.canUndo());

    doc.shrinkMemory();

    const after = doc.renderPage(ctx, 0, 1.0, 0, false, null, true) orelse return error.RenderFailed;
    defer after.deinit();
    try std.testing.expectEqual(before.width, after.width);
    try std.testing.expectEqual(before.height, after.height);
    try std.testing.expect(doc.canUndo());
    _ = try doc.undo();
    try std.testing.expect(!doc.canUndo());
}

test "hasAnyTextLayer cache tracks add, undo, redo, and remove" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var err_buf: [256]u8 = @splat(0);
    const path = tmpPath("trapezist_text_layer_cache.pdf");
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};
    try writeBlankPdf(io, path, 2);

    const doc = try Document.open(alloc, io, path, null, &err_buf);
    defer doc.deinit();

    try std.testing.expectEqual(@as(?bool, null), doc.has_text_layer);
    try std.testing.expect(!try doc.hasAnyTextLayer());
    try std.testing.expectEqual(@as(?bool, false), doc.has_text_layer);

    const words = [_]Document.ocr.Word{
        .{ .box = .{ .x0 = 72, .y0 = 100, .x1 = 120, .y1 = 120 }, .text = &.{ 'H', 'i' } },
    };
    const lines = [_]Document.ocr.Line{.{ .box = .{ .x0 = 72, .y0 = 100, .x1 = 120, .y1 = 120 }, .words = &words }};
    try doc.addTextLayers(&.{.{ .page_index = 0, .lines = &lines }});
    try std.testing.expectEqual(@as(?bool, true), doc.has_text_layer);
    try std.testing.expect(try doc.hasAnyTextLayer());

    _ = try doc.undo();
    try std.testing.expectEqual(@as(?bool, null), doc.has_text_layer);
    try std.testing.expect(!try doc.hasAnyTextLayer());

    _ = try doc.redo();
    try std.testing.expectEqual(@as(?bool, null), doc.has_text_layer);
    try std.testing.expect(try doc.hasAnyTextLayer());

    _ = try doc.removeTextLayers(&.{0});
    try std.testing.expectEqual(@as(?bool, null), doc.has_text_layer);
    try std.testing.expect(!try doc.hasAnyTextLayer());
}
