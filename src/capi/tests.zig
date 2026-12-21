const std = @import("std");
const core = @import("core");
const signing = core.signing;
const capi = @import("capi.zig");
const render = capi.render;
const read = capi.read;
const annots = capi.annots;
const forms = capi.forms;
const text_edit = capi.text_edit;
const pages_api = capi.pages;
const tools = capi.tools;

const Document = capi.Document;
const Status = capi.Status;
const OpenOptions = capi.OpenOptions;
const Pixmap = capi.Pixmap;
const Clip = capi.Clip;
const OutlineItem = capi.OutlineItem;
const Link = capi.Link;
const Rect = capi.Rect;
const SearchMatch = capi.SearchMatch;
const Annot = capi.Annot;
const Layer = capi.Layer;
const Source = capi.Source;
const Dest = capi.Dest;
const Changed = capi.Changed;
const ChoiceOption = capi.ChoiceOption;
const FieldProps = capi.FieldProps;
const StyleRun = capi.StyleRun;
const TextBlock = capi.TextBlock;
const DocumentFamily = capi.DocumentFamily;
const PageNumbering = capi.PageNumbering;
const FontInfo = capi.FontInfo;
const Attachment = capi.Attachment;
const Signature = capi.Signature;
const SignatureVerdict = capi.SignatureVerdict;
const SignatureSeverity = capi.SignatureSeverity;
const SignatureTimestamp = capi.SignatureTimestamp;
const SignatureRevocation = capi.SignatureRevocation;
const SignatureChange = capi.SignatureChange;
const RewriteOptions = capi.RewriteOptions;
const RewriteExOptions = capi.RewriteExOptions;
const Split = capi.Split;
const CompareResult = capi.CompareResult;
const Comparison = capi.Comparison;

fn openFile(path: [*:0]const u8, password: ?[*:0]const u8, out_doc: *?*Document, err_buf: ?[*]u8, err_len: usize) Status {
    const options: OpenOptions = .{ .password = password };
    return capi.tpz_open_with_options(path, &options, out_doc, err_buf, err_len);
}

fn fileSource(path: [*:0]const u8, password: ?[*:0]const u8) Source {
    return .{ .path = path, .password = password };
}

fn bytesSource(bytes: []const u8) Source {
    return .{ .data = bytes.ptr, .len = bytes.len };
}

fn sourcePageCount(src: *const Source) !i32 {
    var split: ?*Split = null;
    var err: [256]u8 = undefined;
    try std.testing.expectEqual(Status.ok, tools.tpz_split_open(src, &split, &err, err.len));
    defer tools.tpz_split_close(split);
    return tools.tpz_split_page_count(split);
}

test "C API exports several pages of PNG and SVG as a zip of an image per page" {
    const tests = core.testing;
    const tio = std.testing.io;
    const alloc = std.testing.allocator;
    const src_path = tests.tmpPath("trapezist_capi_zip_src.pdf");
    const zip_path = tests.tmpPath("trapezist_capi_zip.zip");
    const one_path = tests.tmpPath("trapezist_capi_zip_one.png");
    try tests.writeBlankPdf(tio, src_path, 12);
    defer std.Io.Dir.deleteFileAbsolute(tio, src_path) catch {};
    defer std.Io.Dir.deleteFileAbsolute(tio, zip_path) catch {};
    defer std.Io.Dir.deleteFileAbsolute(tio, one_path) catch {};

    var doc: ?*Document = null;
    try std.testing.expectEqual(Status.ok, openFile(src_path.ptr, null, &doc, null, 0));
    defer capi.tpz_close(doc);
    const d = doc.?;

    const pages = [_]i32{ 0, 10 };
    const formats = [_]struct { i32, []const u8, []const u8 }{
        .{ 1, "png", "\x89PNG\r\n\x1a\n" },
        .{ 2, "svg", "<svg" },
    };
    for (formats) |f| {
        const format, const ext, const magic = f;
        var to_zip: Dest = .{ .path = zip_path.ptr };
        try std.testing.expectEqual(Status.ok, tools.tpz_export(d, format, &pages, pages.len, 72, "doc", &to_zip));
        const entries = try tests.readZip(alloc, zip_path);
        defer tests.freeZip(alloc, entries);
        try std.testing.expectEqual(@as(usize, 2), entries.len);
        for (entries, [_][]const u8{ "01", "11" }) |e, number| {
            var name_buf: [32]u8 = undefined;
            try std.testing.expectEqualStrings(try std.fmt.bufPrint(&name_buf, "doc-{s}.{s}", .{ number, ext }), e[0]);
            try std.testing.expect(std.mem.find(u8, e[1], magic) != null);
        }

        var mem: Dest = .{};
        try std.testing.expectEqual(Status.ok, tools.tpz_export(d, format, &pages, pages.len, 72, "doc", &mem));
        defer capi.tpz_free(mem.data);
        const file = try std.Io.Dir.cwd().readFileAlloc(tio, zip_path, alloc, .limited(16 << 20));
        defer alloc.free(file);
        try std.testing.expectEqualSlices(u8, file, mem.data.?[0..mem.len]);
    }

    const p0 = [_]i32{3};
    var to_one: Dest = .{ .path = one_path.ptr };
    try std.testing.expectEqual(Status.ok, tools.tpz_export(d, 1, &p0, 1, 72, null, &to_one));
    const png = try std.Io.Dir.cwd().readFileAlloc(tio, one_path, alloc, .limited(16 << 20));
    defer alloc.free(png);
    try std.testing.expectEqualSlices(u8, "\x89PNG\r\n\x1a\n", png[0..8]);
}

test "C API opens, measures, renders and saves a PDF" {
    const tests = core.testing;
    const src_path = tests.tmpPath("trapezist_capi_test_src.pdf");
    const dst_path = tests.tmpPath("trapezist_capi_test_dst.pdf");
    try tests.writeBlankPdf(std.testing.io, src_path, 2);
    defer std.Io.Dir.deleteFileAbsolute(std.testing.io, src_path) catch {};
    defer std.Io.Dir.deleteFileAbsolute(std.testing.io, dst_path) catch {};

    var err_buf: [256]u8 = undefined;
    var doc: ?*Document = null;
    try std.testing.expectEqual(Status.ok, openFile(src_path.ptr, null, &doc, &err_buf, err_buf.len));
    defer capi.tpz_close(doc);
    const d = doc.?;

    try std.testing.expectEqual(@as(i32, 2), capi.tpz_page_count(d));
    try std.testing.expect(capi.tpz_is_pdf(d));

    var w: f32 = 0;
    var h: f32 = 0;
    try std.testing.expectEqual(Status.ok, capi.tpz_page_size(d, 1, &w, &h));
    try std.testing.expectEqual(@as(f32, 612), w);
    try std.testing.expectEqual(@as(f32, 792), h);
    try std.testing.expectEqual(Status.out_of_range, capi.tpz_page_size(d, 2, &w, &h));

    const ctx = render.tpz_render_context_new(d) orelse return error.NoContext;
    defer render.tpz_render_context_free(ctx);

    var thumb: Pixmap = undefined;
    try std.testing.expectEqual(Status.ok, render.tpz_render_thumbnail(d, ctx, 0, 100, 100, false, &thumb));
    defer render.tpz_pixmap_free(&thumb);
    try std.testing.expectEqual(@as(i32, 100), thumb.height);
    try std.testing.expect(thumb.width >= 77 and thumb.width <= 78);
    try std.testing.expectEqual(@as(usize, 0), d.display_lists.entries.items.len);
    var none: Pixmap = undefined;
    try std.testing.expectEqual(Status.out_of_range, render.tpz_render_thumbnail(d, ctx, 2, 100, 100, false, &none));
    try std.testing.expectEqual(Status.invalid_argument, render.tpz_render_thumbnail(d, ctx, 0, 0, 100, false, &none));
    try std.testing.expectEqual(@as(?[*]u8, null), none.samples);

    var pix: Pixmap = undefined;
    try std.testing.expectEqual(Status.ok, render.tpz_render_page(d, ctx, 0, 0.5, 90, false, null, &pix));
    defer render.tpz_pixmap_free(&pix);
    try std.testing.expectEqual(@as(i32, 396), pix.width);
    try std.testing.expectEqual(@as(i32, 306), pix.height);
    try std.testing.expectEqual(pix.width * 4, pix.stride);
    try std.testing.expectEqualSlices(u8, &.{ 255, 255, 255, 255 }, pix.samples.?[0..4]);

    var tile: Pixmap = undefined;
    const clip: Clip = .{ .x = 10, .y = 20, .w = 64, .h = 32 };
    try std.testing.expectEqual(Status.ok, render.tpz_render_page(d, ctx, 1, 1, 0, false, &clip, &tile));
    defer render.tpz_pixmap_free(&tile);
    try std.testing.expectEqual(@as(i32, 64), tile.width);
    try std.testing.expectEqual(@as(i32, 32), tile.height);

    try std.testing.expectEqual(Status.invalid_argument, render.tpz_render_page(d, ctx, 0, 0, 0, false, null, &tile));

    try std.testing.expectEqual(Status.ok, capi.tpz_save(d, dst_path.ptr, false));

    var reopened: ?*Document = null;
    try std.testing.expectEqual(Status.ok, openFile(dst_path.ptr, null, &reopened, null, 0));
    defer capi.tpz_close(reopened);
    try std.testing.expectEqual(@as(i32, 2), capi.tpz_page_count(reopened.?));

    var title: [64]u8 = undefined;
    try std.testing.expect(capi.tpz_metadata(d, "format", &title, title.len));
    try std.testing.expect(std.mem.startsWith(u8, std.mem.span(@as([*:0]u8, @ptrCast(&title))), "PDF"));
    try std.testing.expect(!capi.tpz_metadata(d, "info:Title", &title, title.len));
    try std.testing.expectEqual(@as(u8, 0), title[0]);
    try std.testing.expect(!capi.tpz_is_reflowable(d));

    var missing: ?*Document = null;
    try std.testing.expectEqual(Status.open_failed, openFile("/nonexistent/tpz_capi.pdf", null, &missing, &err_buf, err_buf.len));
    try std.testing.expect(missing == null);
}

test "C API opens from memory and saves to memory, appending the changes" {
    const tests = core.testing;
    const path = tests.tmpPath("trapezist_capi_memory.pdf");
    try tests.writeBlankPdf(std.testing.io, path, 2);
    defer std.Io.Dir.deleteFileAbsolute(std.testing.io, path) catch {};
    const file = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, std.testing.allocator, .unlimited);
    defer std.testing.allocator.free(file);

    const data: [*]u8 = @ptrCast(std.c.malloc(file.len) orelse return error.OutOfMemory);
    @memcpy(data[0..file.len], file);
    var doc: ?*Document = null;
    var err_buf: [256]u8 = undefined;
    try std.testing.expectEqual(Status.ok, capi.tpz_open_memory(data, file.len, "doc.pdf", null, &doc, &err_buf, err_buf.len));
    defer capi.tpz_close(doc);
    const d = doc.?;
    try std.testing.expectEqual(@as(i32, 2), capi.tpz_page_count(d));

    var id: i32 = 0;
    const yellow = [3]f32{ 1, 1, 0 };
    try std.testing.expectEqual(Status.ok, annots.tpz_add_note(d, 1, 100, 100, &yellow, "From memory", &id));
    try std.testing.expect(capi.tpz_can_save_incrementally(d));

    var appended: ?[*]u8 = null;
    var appended_len: usize = 0;
    try std.testing.expectEqual(Status.ok, capi.tpz_save_memory(d, true, &appended, &appended_len));
    defer capi.tpz_free(appended);
    try std.testing.expect(appended_len > file.len);
    try std.testing.expectEqualSlices(u8, file, appended.?[0..file.len]);
    var whole: ?[*]u8 = null;
    var whole_len: usize = 0;
    try std.testing.expectEqual(Status.ok, capi.tpz_save_memory(d, false, &whole, &whole_len));
    defer capi.tpz_free(whole);

    for ([_][]const u8{ whole.?[0..whole_len], appended.?[0..appended_len] }) |bytes| {
        const copy: [*]u8 = @ptrCast(std.c.malloc(bytes.len) orelse return error.OutOfMemory);
        @memcpy(copy[0..bytes.len], bytes);
        var again: ?*Document = null;
        try std.testing.expectEqual(Status.ok, capi.tpz_open_memory(copy, bytes.len, "application/pdf", null, &again, null, 0));
        defer capi.tpz_close(again);
        var list: ?[*]Annot = null;
        var count: i32 = 0;
        try std.testing.expectEqual(Status.ok, annots.tpz_page_annots(again.?, 1, &list, &count));
        defer capi.tpz_free(list);
        try std.testing.expectEqual(@as(i32, 1), count);
    }

    const junk: [*]u8 = @ptrCast(std.c.malloc(7) orelse return error.OutOfMemory);
    @memcpy(junk[0..7], "garbage");
    var bad: ?*Document = null;
    try std.testing.expectEqual(Status.open_failed, capi.tpz_open_memory(junk, 7, "doc.pdf", null, &bad, &err_buf, err_buf.len));
    try std.testing.expect(bad == null);

    var from_file: ?*Document = null;
    try std.testing.expectEqual(Status.ok, openFile(path.ptr, null, &from_file, null, 0));
    defer capi.tpz_close(from_file);
    var none: ?[*]u8 = null;
    var none_len: usize = 0;
    try std.testing.expectEqual(Status.save_failed, capi.tpz_save_memory(from_file.?, true, &none, &none_len));
    try std.testing.expect(none == null);
}

test "C API opens a protected PDF only with its password" {
    const tests = core.testing;
    const plain = tests.tmpPath("trapezist_capi_plain.pdf");
    const locked = tests.tmpPath("trapezist_capi_locked.pdf");
    try tests.writeBlankPdf(std.testing.io, plain, 1);
    defer std.Io.Dir.deleteFileAbsolute(std.testing.io, plain) catch {};
    defer std.Io.Dir.deleteFileAbsolute(std.testing.io, locked) catch {};
    const ctx = Document.Files.newContext(std.testing.io) orelse return error.NoContext;
    defer ctx.deinit();
    try Document.Files.rewrite(std.testing.io, ctx, .{ .from = .{ .path = plain } }, .{ .path = locked }, .{ .encryption = .{ .protect = .{ .user_password = "s\u{e9}same" } } });

    var doc: ?*Document = null;
    try std.testing.expectEqual(Status.needs_password, openFile(locked.ptr, null, &doc, null, 0));
    try std.testing.expect(doc == null);
    try std.testing.expectEqual(Status.needs_password, openFile(locked.ptr, "wrong", &doc, null, 0));
    const options: OpenOptions = .{ .password = "s\u{e9}same", .max_store = 16 * 1024 * 1024 };
    try std.testing.expectEqual(Status.ok, capi.tpz_open_with_options(locked.ptr, &options, &doc, null, 0));
    defer capi.tpz_close(doc);
    try std.testing.expectEqual(@as(i32, 1), capi.tpz_page_count(doc.?));
}

test "C API reads the outline and page labels into one block each" {
    const tests = core.testing;
    const path = tests.tmpPath("trapezist_capi_outline.pdf");
    defer std.Io.Dir.deleteFileAbsolute(std.testing.io, path) catch {};
    try tests.writePdf(std.testing.io, path, &.{
        "<< /Type /Catalog /Pages 2 0 R /Outlines 6 0 R /PageLabels << /Nums [0 << /S /r >> 2 << /S /D >>] >> >>",
        "<< /Type /Pages /Kids [ 3 0 R 4 0 R 5 0 R ] /Count 3 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] >>",
        "<< /Type /Outlines /First 7 0 R /Last 9 0 R /Count 3 >>",
        "<< /Title (Front) /Parent 6 0 R /Next 9 0 R /First 8 0 R /Last 8 0 R /Count 1 /Dest [ 3 0 R /XYZ null 792 null ] >>",
        "<< /Title <FEFF0050D83DDE00> /Parent 7 0 R /Dest [ 4 0 R /XYZ null 692 null ] >>",
        "<< /Title (Body) /Parent 6 0 R /Prev 7 0 R /Dest [ 5 0 R /XYZ null 792 null ] >>",
    });

    var err_buf: [256]u8 = undefined;
    var doc: ?*Document = null;
    try std.testing.expectEqual(Status.ok, openFile(path.ptr, null, &doc, &err_buf, err_buf.len));
    defer capi.tpz_close(doc);
    const d = doc.?;

    var outline: ?[*]OutlineItem = undefined;
    var n: i32 = undefined;
    try std.testing.expectEqual(Status.ok, read.tpz_outline(d, &outline, &n));
    defer capi.tpz_free(outline);
    try std.testing.expectEqual(3, n);
    const items = outline.?[0..3];
    try std.testing.expectEqualStrings("Front", std.mem.span(items[0].title));
    try std.testing.expectEqualStrings("P\u{1F600}", std.mem.span(items[1].title));
    try std.testing.expectEqual(1, items[1].depth);
    try std.testing.expectEqual(1, items[1].page);
    try std.testing.expectApproxEqAbs(@as(f32, 100), items[1].y, 0.5);
    try std.testing.expectEqualStrings("Body", std.mem.span(items[2].title));
    try std.testing.expectEqual(2, items[2].page);

    var labels: ?[*]?[*:0]const u8 = undefined;
    try std.testing.expectEqual(Status.ok, read.tpz_page_labels(d, &labels, &n));
    defer capi.tpz_free(@ptrCast(labels));
    try std.testing.expectEqual(3, n);
    try std.testing.expectEqualStrings("i", std.mem.span(labels.?[0].?));
    try std.testing.expectEqualStrings("ii", std.mem.span(labels.?[1].?));
    try std.testing.expectEqualStrings("1", std.mem.span(labels.?[2].?));

    var at: i32 = undefined;
    try std.testing.expectEqual(Status.out_of_range, read.tpz_add_bookmark(d, "Nowhere", 7, 0, &at));
    try std.testing.expectEqual(Status.ok, read.tpz_add_bookmark(d, "Late", 1, 400, &at));
    try std.testing.expectEqual(@as(i32, 2), at);
    try std.testing.expect(!read.tpz_can_edit_bookmark(d, 0, 0));
    try std.testing.expect(read.tpz_can_edit_bookmark(d, 2, 0));
    try std.testing.expectEqual(Status.invalid_argument, read.tpz_edit_bookmark(d, 0, 0, null, &at));
    try std.testing.expectEqual(Status.invalid_argument, read.tpz_edit_bookmark(d, 2, 5, null, &at));
    try std.testing.expectEqual(Status.ok, read.tpz_edit_bookmark(d, 2, 5, "Later", &at));
    try std.testing.expectEqual(Status.ok, read.tpz_edit_bookmark(d, 2, 0, null, &at));
    try std.testing.expectEqual(@as(i32, 1), at);
    {
        var edited: ?[*]OutlineItem = undefined;
        try std.testing.expectEqual(Status.ok, read.tpz_outline(d, &edited, &n));
        defer capi.tpz_free(edited);
        try std.testing.expectEqual(4, n);
        try std.testing.expectEqualStrings("Later", std.mem.span(edited.?[1].title));
        try std.testing.expectEqual(1, edited.?[1].depth);
        try std.testing.expectEqual(1, edited.?[1].page);
    }
    var what: Changed = undefined;
    try std.testing.expectEqual(Status.ok, capi.tpz_undo(d, &what));
    try std.testing.expectEqual(@as(i32, 3), what.kind);

    const blank = tests.tmpPath("trapezist_capi_no_outline.pdf");
    defer std.Io.Dir.deleteFileAbsolute(std.testing.io, blank) catch {};
    try tests.writeBlankPdf(std.testing.io, blank, 1);
    var plain: ?*Document = null;
    try std.testing.expectEqual(Status.ok, openFile(blank.ptr, null, &plain, &err_buf, err_buf.len));
    defer capi.tpz_close(plain);
    try std.testing.expectEqual(Status.ok, read.tpz_outline(plain.?, &outline, &n));
    try std.testing.expectEqual(null, outline);
    try std.testing.expectEqual(0, n);
    try std.testing.expectEqual(Status.ok, read.tpz_page_labels(plain.?, &labels, &n));
    try std.testing.expectEqual(null, labels);
}

test "C API lists a page's links, within the document and out of it" {
    const tests = core.testing;
    const path = tests.tmpPath("trapezist_capi_links.pdf");
    defer std.Io.Dir.deleteFileAbsolute(std.testing.io, path) catch {};
    try tests.writePdf(std.testing.io, path, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [ 3 0 R 4 0 R ] /Count 2 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Annots [ 5 0 R 6 0 R ] >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] >>",
        "<< /Type /Annot /Subtype /Link /Rect [ 72 692 272 712 ] /Border [0 0 0] /Dest [ 4 0 R /XYZ null 592 null ] >>",
        "<< /Type /Annot /Subtype /Link /Rect [ 72 100 272 120 ] /Border [0 0 0] /A << /S /URI /URI (https://example.org/a) >> >>",
    });

    var err_buf: [256]u8 = undefined;
    var doc: ?*Document = null;
    try std.testing.expectEqual(Status.ok, openFile(path.ptr, null, &doc, &err_buf, err_buf.len));
    defer capi.tpz_close(doc);
    const d = doc.?;

    var links: ?[*]Link = undefined;
    var n: i32 = undefined;
    try std.testing.expectEqual(Status.ok, read.tpz_page_links(d, 0, &links, &n));
    defer capi.tpz_free(links);
    try std.testing.expectEqual(2, n);
    var internal: ?Link = null;
    var external: ?Link = null;
    for (links.?[0..2]) |l| {
        if (l.uri == null) internal = l else external = l;
    }
    try std.testing.expectApproxEqAbs(@as(f32, 80), internal.?.y0, 0.5);
    try std.testing.expectApproxEqAbs(@as(f32, 100), internal.?.y1, 0.5);
    try std.testing.expectEqual(1, internal.?.page);
    try std.testing.expectApproxEqAbs(@as(f32, 200), internal.?.y, 0.5);
    try std.testing.expectEqual(-1, external.?.page);
    try std.testing.expectEqualStrings("https://example.org/a", std.mem.span(external.?.uri.?));

    var none: ?[*]Link = undefined;
    try std.testing.expectEqual(Status.ok, read.tpz_page_links(d, 1, &none, &n));
    try std.testing.expectEqual(null, none);
    try std.testing.expectEqual(Status.out_of_range, read.tpz_page_links(d, 2, &none, &n));
}

test "C API searches a page, across lines, with flags" {
    const tests = core.testing;
    const path = tests.tmpPath("trapezist_capi_search.pdf");
    defer std.Io.Dir.deleteFileAbsolute(std.testing.io, path) catch {};
    const text = "BT /F1 14 Tf 72 700 Td (alpha beta caf\xe9) Tj 0 -20 Td (beta gamma) Tj ET";
    try tests.writePdf(std.testing.io, path, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [ 3 0 R 5 0 R ] /Count 2 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Resources << /Font << /F1 6 0 R >> >> /Contents 4 0 R >>",
        std.fmt.comptimePrint("<< /Length {d} >> stream\n{s}\nendstream", .{ text.len, text }),
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] >>",
        "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>",
    });

    var err_buf: [256]u8 = undefined;
    var doc: ?*Document = null;
    try std.testing.expectEqual(Status.ok, openFile(path.ptr, null, &doc, &err_buf, err_buf.len));
    defer capi.tpz_close(doc);
    const d = doc.?;

    var found: ?[*]SearchMatch = undefined;
    var n: i32 = undefined;
    try std.testing.expectEqual(Status.ok, read.tpz_search_page(d, 0, "BETA", 0, &found, &n));
    try std.testing.expectEqual(2, n);
    const first = found.?[0];
    try std.testing.expectEqual(1, first.rect_count);
    try std.testing.expect(first.rects[0].y0 < 92 and first.rects[0].y1 > 85);
    try std.testing.expect(found.?[1].rects[0].y0 > first.rects[0].y0 + 10);
    capi.tpz_free(found);

    try std.testing.expectEqual(Status.ok, read.tpz_search_page(d, 0, "caf\xc3\xa9 beta", 0, &found, &n));
    try std.testing.expectEqual(1, n);
    const across = found.?[0];
    try std.testing.expectEqual(2, across.rect_count);
    const context = std.mem.span(across.context.?);
    const start: usize = @intCast(across.match_start);
    try std.testing.expectEqualStrings("caf\xc3\xa9 beta", context[start..][0..@intCast(across.match_len)]);
    capi.tpz_free(found);

    const case_sensitive = 1;
    const whole_words = 2;
    const ignore_accents = 4;
    const regex = 8;
    try std.testing.expectEqual(Status.ok, read.tpz_search_page(d, 0, "BETA", case_sensitive, &found, &n));
    try std.testing.expectEqual(null, found);
    try std.testing.expectEqual(Status.ok, read.tpz_search_page(d, 0, "alp", whole_words, &found, &n));
    try std.testing.expectEqual(0, n);
    try std.testing.expectEqual(Status.ok, read.tpz_search_page(d, 0, "cafe", ignore_accents, &found, &n));
    try std.testing.expectEqual(1, n);
    capi.tpz_free(found);
    try std.testing.expectEqual(Status.ok, read.tpz_search_page(d, 0, "g.m+a", regex, &found, &n));
    try std.testing.expectEqual(1, n);
    capi.tpz_free(found);

    var none: ?[*]SearchMatch = undefined;
    try std.testing.expectEqual(Status.invalid_argument, read.tpz_search_page(d, 0, "al(", regex, &none, &n));
    try std.testing.expectEqual(null, none);
    try std.testing.expectEqual(Status.invalid_argument, read.tpz_search_page(d, 0, "a", 1 << 9, &none, &n));
    try std.testing.expectEqual(Status.ok, read.tpz_search_page(d, 0, "", 0, &none, &n));
    try std.testing.expectEqual(null, none);
    try std.testing.expectEqual(Status.ok, read.tpz_search_page(d, 1, "alpha", 0, &none, &n));
    try std.testing.expectEqual(0, n);

    const both = [_]i32{ 1, 0 };
    var counts: [2]i32 = undefined;
    try std.testing.expectEqual(Status.ok, read.tpz_count_matches(d, "beta", 0, &both, 2, &counts));
    try std.testing.expectEqualSlices(i32, &.{ 0, 2 }, &counts);
    const beyond = [_]i32{2};
    try std.testing.expectEqual(Status.out_of_range, read.tpz_count_matches(d, "beta", 0, &beyond, 1, &counts));
    try std.testing.expectEqual(Status.invalid_argument, read.tpz_count_matches(d, "al(", regex, &both, 2, &counts));
    try std.testing.expectEqual(Status.out_of_range, read.tpz_search_page(d, 2, "alpha", 0, &none, &n));
}

test "C API selects a word, then the page, and copies the text" {
    const tests = core.testing;
    const path = tests.tmpPath("trapezist_capi_select.pdf");
    defer std.Io.Dir.deleteFileAbsolute(std.testing.io, path) catch {};
    const text = "BT /F1 14 Tf 72 700 Td (alpha beta gamma) Tj 0 -20 Td (delta) Tj ET";
    try tests.writePdf(std.testing.io, path, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [ 3 0 R ] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Resources << /Font << /F1 5 0 R >> >> /Contents 4 0 R >>",
        std.fmt.comptimePrint("<< /Length {d} >> stream\n{s}\nendstream", .{ text.len, text }),
        "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>",
    });

    var err_buf: [256]u8 = undefined;
    var doc: ?*Document = null;
    try std.testing.expectEqual(Status.ok, openFile(path.ptr, null, &doc, &err_buf, err_buf.len));
    defer capi.tpz_close(doc);
    const d = doc.?;

    try std.testing.expect(read.tpz_text_at(d, 0, 120, 88));
    try std.testing.expect(!read.tpz_text_at(d, 0, 120, 400));
    try std.testing.expect(!read.tpz_text_at(d, 1, 120, 88));

    var ax: f32 = 120;
    var ay: f32 = 88;
    var bx: f32 = 120;
    var by: f32 = 88;
    try std.testing.expectEqual(Status.ok, read.tpz_snap_selection(d, 0, &ax, &ay, &bx, &by, 1));
    try std.testing.expect(ax < 120 and bx > 120);

    var text_out: ?[*:0]u8 = undefined;
    try std.testing.expectEqual(Status.ok, read.tpz_selection_text(d, 0, ax, ay, bx, by, &text_out));
    try std.testing.expectEqualStrings("beta", std.mem.span(text_out.?));
    capi.tpz_free(text_out);

    var rects: ?[*]Rect = undefined;
    var n: i32 = undefined;
    try std.testing.expectEqual(Status.ok, read.tpz_selection_rects(d, 0, ax, ay, bx, by, &rects, &n));
    try std.testing.expectEqual(1, n);
    try std.testing.expectApproxEqAbs(ax, rects.?[0].x0, 0.5);
    capi.tpz_free(rects);

    try std.testing.expectEqual(Status.ok, read.tpz_selection_rects(d, 0, 0, 0, 612, 792, &rects, &n));
    try std.testing.expectEqual(2, n);
    try std.testing.expect(rects.?[1].y0 > rects.?[0].y1 - 1);
    capi.tpz_free(rects);
    try std.testing.expectEqual(Status.ok, read.tpz_selection_text(d, 0, 0, 0, 612, 792, &text_out));
    try std.testing.expectEqualStrings("alpha beta gamma\ndelta", std.mem.trimEnd(u8, std.mem.span(text_out.?), "\n"));
    capi.tpz_free(text_out);

    try std.testing.expectEqual(Status.ok, read.tpz_selection_rects(d, 0, 0, 300, 612, 400, &rects, &n));
    try std.testing.expectEqual(null, rects);
    try std.testing.expectEqual(Status.ok, read.tpz_selection_text(d, 0, 0, 300, 612, 400, &text_out));
    try std.testing.expectEqual(null, text_out);
    try std.testing.expectEqual(Status.invalid_argument, read.tpz_snap_selection(d, 0, &ax, &ay, &bx, &by, 3));
    try std.testing.expectEqual(Status.out_of_range, read.tpz_selection_rects(d, 1, 0, 0, 1, 1, &rects, &n));
}

test "C API finds a place again by its words" {
    const tests = core.testing;
    const path = tests.tmpPath("trapezist_capi_place.pdf");
    defer std.Io.Dir.deleteFileAbsolute(std.testing.io, path) catch {};
    const first = "BT /F1 14 Tf 72 700 Td (one two three four five six seven) Tj ET";
    const second = "BT /F1 14 Tf 72 700 Td (alpha beta) Tj 0 -300 Td (gamma delta epsilon zeta eta theta iota) Tj ET";
    try tests.writePdf(std.testing.io, path, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [ 3 0 R 5 0 R ] /Count 2 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Resources << /Font << /F1 7 0 R >> >> /Contents 4 0 R >>",
        std.fmt.comptimePrint("<< /Length {d} >> stream\n{s}\nendstream", .{ first.len, first }),
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Resources << /Font << /F1 7 0 R >> >> /Contents 6 0 R >>",
        std.fmt.comptimePrint("<< /Length {d} >> stream\n{s}\nendstream", .{ second.len, second }),
        "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>",
    });

    var err_buf: [256]u8 = undefined;
    var doc: ?*Document = null;
    try std.testing.expectEqual(Status.ok, openFile(path.ptr, null, &doc, &err_buf, err_buf.len));
    defer capi.tpz_close(doc);
    const d = doc.?;

    var words: ?[*:0]u8 = undefined;
    try std.testing.expectEqual(Status.ok, read.tpz_words_from(d, 1, 300, &words));
    defer capi.tpz_free(words);
    try std.testing.expectEqualStrings("gamma delta epsilon zeta eta theta", std.mem.span(words.?));

    var page: i32 = undefined;
    var y: f32 = undefined;
    try std.testing.expectEqual(Status.ok, read.tpz_find_near(d, words, 0, &page, &y));
    try std.testing.expectEqual(1, page);
    try std.testing.expect(y > 370 and y < 395);

    try std.testing.expectEqual(Status.ok, read.tpz_find_near(d, "nothing like this here", 0, &page, &y));
    try std.testing.expectEqual(-1, page);
    var none: ?[*:0]u8 = undefined;
    try std.testing.expectEqual(Status.ok, read.tpz_words_from(d, 1, 0, &none));
    try std.testing.expect(none != null);
    capi.tpz_free(none);
    try std.testing.expectEqual(Status.ok, read.tpz_words_from(d, 1, 600, &none));
    try std.testing.expectEqual(null, none);
    try std.testing.expectEqual(Status.out_of_range, read.tpz_find_near(d, "x", 2, &page, &y));
}

test "C API fills a form's text field and checks its checkbox" {
    const tests = core.testing;
    const path = tests.tmpPath("trapezist_capi_form.pdf");
    defer std.Io.Dir.deleteFileAbsolute(std.testing.io, path) catch {};
    try tests.writePdf(std.testing.io, path, &.{
        "<< /Type /Catalog /Pages 2 0 R /AcroForm << /Fields [4 0 R 5 0 R] /DA (/Helv 0 Tf 0 g) >> >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Annots [4 0 R 5 0 R] >>",
        "<< /Type /Annot /Subtype /Widget /FT /Tx /T (Name) /Rect [72 700 300 720] /P 3 0 R /F 4 /DA (/Helv 0 Tf 0 g) >>",
        "<< /Type /Annot /Subtype /Widget /FT /Btn /T (Agree) /Rect [72 650 90 668] /P 3 0 R /F 4 /V /Off /AS /Off /AP << /N << /Yes 6 0 R /Off 6 0 R >> >> >>",
        "<< /Type /XObject /Subtype /Form /BBox [0 0 18 18] /Length 0 >> stream\n\nendstream",
    });

    var doc: ?*Document = null;
    try std.testing.expectEqual(Status.ok, openFile(path.ptr, null, &doc, null, 0));
    const d = doc.?;
    defer capi.tpz_close(d);
    var list: ?[*]Annot = null;
    var count: i32 = 0;
    try std.testing.expectEqual(Status.ok, annots.tpz_page_annots(d, 0, &list, &count));
    var text: i32 = 0;
    var check: i32 = 0;
    for (list.?[0..@intCast(count)]) |a| switch (a.widget) {
        1 => text = a.id,
        2 => check = a.id,
        else => {},
    };
    capi.tpz_free(list);
    try std.testing.expect(text > 0 and check > 0);

    try std.testing.expectEqual(Status.ok, forms.tpz_set_text_widget_value(d, 0, text, "Ada ✓"));
    try std.testing.expectEqual(Status.ok, forms.tpz_toggle_widget(d, 0, check));
    try std.testing.expectEqual(Status.out_of_range, forms.tpz_toggle_widget(d, 1, check));
    try std.testing.expectEqual(Status.ok, annots.tpz_page_annots(d, 0, &list, &count));
    defer capi.tpz_free(list);
    for (list.?[0..@intCast(count)]) |a| {
        const value = std.mem.span(a.contents.?);
        try std.testing.expectEqualStrings(if (a.id == text) "Ada ✓" else "Yes", value);
    }
}

test "C API adds a signature, then moves and scales it" {
    const tests = core.testing;
    const pdf_path = tests.tmpPath("trapezist_capi_signature.pdf");
    const img_path = tests.tmpPath("trapezist_capi_signature.ppm");
    try tests.writeBlankPdf(std.testing.io, pdf_path, 1);
    defer std.Io.Dir.deleteFileAbsolute(std.testing.io, pdf_path) catch {};
    var ppm: std.ArrayList(u8) = .empty;
    defer ppm.deinit(std.testing.allocator);
    try ppm.appendSlice(std.testing.allocator, "P6\n200 100\n255\n");
    try ppm.appendNTimes(std.testing.allocator, 0, 200 * 100 * 3);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = img_path, .data = ppm.items });
    defer std.Io.Dir.deleteFileAbsolute(std.testing.io, img_path) catch {};

    var doc: ?*Document = null;
    try std.testing.expectEqual(Status.ok, openFile(pdf_path.ptr, null, &doc, null, 0));
    const d = doc.?;
    defer capi.tpz_close(d);
    var id: i32 = -1;
    try std.testing.expectEqual(Status.invalid_argument, annots.tpz_add_signature(d, 0, img_path.ptr, 100, 100, 0, 100, null, &id));
    try std.testing.expectEqual(@as(i32, 0), id);
    try std.testing.expectEqual(Status.out_of_range, annots.tpz_add_signature(d, 1, img_path.ptr, 100, 100, 200, 200, null, &id));
    try std.testing.expectEqual(Status.edit_failed, annots.tpz_add_signature(d, 0, "/nonexistent/tpz.png", 100, 100, 200, 200, null, &id));
    try std.testing.expectEqual(Status.ok, annots.tpz_add_signature(d, 0, img_path.ptr, 100, 100, 200, 200, null, &id));
    try std.testing.expect(id > 0);
    var from_memory: i32 = -1;
    try std.testing.expectEqual(Status.invalid_argument, annots.tpz_add_signature_memory(d, 0, ppm.items.ptr, 0, 100, 400, 200, 200, null, &from_memory));
    try std.testing.expectEqual(Status.edit_failed, annots.tpz_add_signature_memory(d, 0, "not an image", 12, 100, 400, 200, 200, null, &from_memory));
    try std.testing.expectEqual(Status.ok, annots.tpz_add_signature_memory(d, 0, ppm.items.ptr, ppm.items.len, 100, 400, 200, 200, null, &from_memory));
    try std.testing.expect(from_memory > 0 and from_memory != id);
    try std.testing.expectEqual(Status.ok, annots.tpz_delete_annot(d, 0, from_memory));
    var inked: i32 = -1;
    try std.testing.expectEqual(Status.ok, annots.tpz_add_signature_memory(d, 0, ppm.items.ptr, ppm.items.len, 100, 400, 200, 200, &.{ 0, 0, 1 }, &inked));
    try std.testing.expectEqual(Status.ok, annots.tpz_delete_annot(d, 0, inked));

    const m = [6]f32{ 2, 0, 0, 2, -100 + 10, -100 };
    try std.testing.expectEqual(Status.invalid_argument, annots.tpz_transform_annot(d, 0, id, &m, 0));
    try std.testing.expectEqual(Status.ok, annots.tpz_transform_annot(d, 0, id, &m, 1));
    var list: ?[*]Annot = null;
    var count: i32 = 0;
    try std.testing.expectEqual(Status.ok, annots.tpz_page_annots(d, 0, &list, &count));
    defer capi.tpz_free(list);
    try std.testing.expectEqual(@as(i32, 1), count);
    const r = list.?[0].rect;
    try std.testing.expectApproxEqAbs(@as(f32, 110), r.x0, 0.5);
    try std.testing.expectApproxEqAbs(@as(f32, 100), r.y0, 0.5);
    try std.testing.expectApproxEqAbs(@as(f32, 400), r.x1 - r.x0, 0.5);
    try std.testing.expectApproxEqAbs(@as(f32, 200), r.y1 - r.y0, 0.5);
}

test "C API marks text up, changes it, undoes, redoes, deletes and saves it" {
    const tests = core.testing;
    const src_path = tests.tmpPath("trapezist_capi_annots_src.pdf");
    const dst_path = tests.tmpPath("trapezist_capi_annots_dst.pdf");
    try tests.writeBlankPdf(std.testing.io, src_path, 2);
    defer std.Io.Dir.deleteFileAbsolute(std.testing.io, src_path) catch {};
    defer std.Io.Dir.deleteFileAbsolute(std.testing.io, dst_path) catch {};

    var doc: ?*Document = null;
    try std.testing.expectEqual(Status.ok, openFile(src_path.ptr, null, &doc, null, 0));
    const d = doc.?;
    defer capi.tpz_close(d);
    annots.tpz_set_annot_author("Tester");
    defer annots.tpz_set_annot_author(null);

    var list: ?[*]Annot = null;
    var count: i32 = -1;
    try std.testing.expectEqual(Status.ok, annots.tpz_page_annots(d, 1, &list, &count));
    try std.testing.expectEqual(@as(i32, 0), count);
    try std.testing.expect(list == null);
    try std.testing.expectEqual(Status.out_of_range, annots.tpz_page_annots(d, 2, &list, &count));
    try std.testing.expect(!capi.tpz_can_undo(d));
    var what: Changed = undefined;
    try std.testing.expectEqual(Status.invalid_argument, capi.tpz_undo(d, &what));

    const lines = [_]Rect{ .{ .x0 = 72, .y0 = 100, .x1 = 300, .y1 = 114 }, .{ .x0 = 72, .y0 = 116, .x1 = 200, .y1 = 130 } };
    const yellow = [3]f32{ 1, 0.9, 0 };
    var id: i32 = 0;
    try std.testing.expectEqual(Status.invalid_argument, annots.tpz_add_text_markup(d, 1, 9, &lines, 2, &yellow, &id));
    try std.testing.expectEqual(Status.ok, annots.tpz_add_text_markup(d, 1, 0, &lines, 2, &yellow, &id));
    try std.testing.expect(id > 0);
    try std.testing.expect(d.hasUnsavedChanges());

    try std.testing.expectEqual(Status.ok, annots.tpz_page_annots(d, 1, &list, &count));
    try std.testing.expectEqual(@as(i32, 1), count);
    {
        const a = list.?[0];
        defer capi.tpz_free(list);
        try std.testing.expectEqual(id, a.id);
        try std.testing.expectEqual(@as(i32, 8), a.type);
        try std.testing.expect(a.has_color);
        try std.testing.expectApproxEqAbs(@as(f32, 0.9), a.color[1], 0.01);
        try std.testing.expect(a.rect.x0 <= 72 and a.rect.y0 <= 100 and a.rect.x1 >= 300 and a.rect.y1 >= 130);
        try std.testing.expectEqualStrings("Tester", std.mem.span(a.author.?));
    }

    var changed_id = id;
    try std.testing.expectEqual(Status.ok, annots.tpz_remark(d, 1, &changed_id, 2, &yellow));
    try std.testing.expectEqual(Status.ok, annots.tpz_page_annots(d, 1, &list, &count));
    try std.testing.expectEqual(@as(i32, 9), list.?[0].type);
    capi.tpz_free(list);
    try std.testing.expectEqual(Status.ok, capi.tpz_undo(d, &what));
    try std.testing.expectEqual(Changed{ .kind = 0, .page = 1 }, what);
    try std.testing.expectEqual(Status.ok, annots.tpz_page_annots(d, 1, &list, &count));
    try std.testing.expectEqual(@as(i32, 8), list.?[0].type);
    capi.tpz_free(list);
    try std.testing.expect(capi.tpz_can_redo(d));
    try std.testing.expectEqual(Status.ok, capi.tpz_redo(d, &what));
    try std.testing.expectEqual(Changed{ .kind = 0, .page = 1 }, what);
    try std.testing.expect(!capi.tpz_can_redo(d));

    const counts = [_]i32{ 2, 3 };
    const xy = [_]f32{ 100, 300, 200, 320, 100, 400, 150, 380, 200, 420 };
    const red = [3]f32{ 1, 0, 0 };
    var ink: i32 = 0;
    try std.testing.expectEqual(Status.invalid_argument, annots.tpz_add_ink(d, 1, &counts, 2, &xy, 4, 3, &red, 1, &ink));
    try std.testing.expectEqual(Status.ok, annots.tpz_add_ink(d, 1, &counts, 2, &xy, 5, 3, &yellow, 1, &ink));
    try std.testing.expect(ink > 0);
    try std.testing.expectEqual(Status.invalid_argument, annots.tpz_set_annot_style(d, 1, ink, null, 0));
    try std.testing.expectEqual(Status.ok, annots.tpz_set_annot_style(d, 1, ink, &red, 6));
    try std.testing.expectEqual(Status.ok, annots.tpz_page_annots(d, 1, &list, &count));
    try std.testing.expectEqual(@as(i32, 2), count);
    {
        defer capi.tpz_free(list);
        const a = list.?[1];
        try std.testing.expectEqual(ink, a.id);
        try std.testing.expectEqual(@as(i32, 15), a.type);
        try std.testing.expectApproxEqAbs(@as(f32, 6), a.border_width, 0.01);
        try std.testing.expectApproxEqAbs(@as(f32, 0), a.color[1], 0.01);
        try std.testing.expect(a.rect.x0 <= 100 and a.rect.y0 <= 300 and a.rect.x1 >= 200 and a.rect.y1 >= 420);
    }
    try std.testing.expectEqual(Status.ok, annots.tpz_delete_annot(d, 1, ink));

    var note: i32 = 0;
    try std.testing.expectEqual(Status.ok, annots.tpz_add_note(d, 1, 50, 60, &yellow, "Café ☕", &note));
    try std.testing.expectEqual(Status.ok, annots.tpz_set_annot_contents(d, 1, note, "Tea"));
    try std.testing.expectEqual(Status.ok, annots.tpz_page_annots(d, 1, &list, &count));
    {
        defer capi.tpz_free(list);
        const a = list.?[@intCast(count - 1)];
        try std.testing.expectEqual(note, a.id);
        try std.testing.expectEqual(@as(i32, 0), a.type);
        try std.testing.expectEqualStrings("Tea", std.mem.span(a.contents.?));
        try std.testing.expect(a.rect.x0 >= 50 and a.rect.y0 >= 60);
    }
    try std.testing.expectEqual(Status.ok, capi.tpz_undo(d, &what));
    try std.testing.expectEqual(Status.ok, annots.tpz_page_annots(d, 1, &list, &count));
    try std.testing.expectEqualStrings("Café ☕", std.mem.span(list.?[@intCast(count - 1)].contents.?));
    capi.tpz_free(list);
    try std.testing.expectEqual(Status.ok, annots.tpz_delete_annot(d, 1, note));

    var reply: i32 = 0;
    try std.testing.expectEqual(Status.edit_failed, annots.tpz_add_reply(d, 1, 99999, "Nobody", &reply));
    try std.testing.expectEqual(Status.ok, annots.tpz_add_reply(d, 1, changed_id, "Agreed", &reply));
    try std.testing.expectEqual(Status.ok, annots.tpz_page_annots(d, 1, &list, &count));
    {
        defer capi.tpz_free(list);
        const a = list.?[@intCast(count - 1)];
        try std.testing.expectEqual(reply, a.id);
        try std.testing.expectEqual(changed_id, a.in_reply_to);
        try std.testing.expectEqualStrings("Agreed", std.mem.span(a.contents.?));
    }
    try std.testing.expectEqual(Status.ok, annots.tpz_delete_annot(d, 1, reply));

    var text: i32 = 0;
    try std.testing.expectEqual(Status.invalid_argument, annots.tpz_add_free_text(d, 1, 40, 50, "Hi", 3, 12, &red, &text));
    try std.testing.expectEqual(Status.invalid_argument, annots.tpz_add_free_text(d, 1, 40, 50, "Hi", 0, 0, &red, &text));
    try std.testing.expectEqual(Status.ok, annots.tpz_add_free_text(d, 1, 40, 50, "Two\nlines", 1, 12, &red, &text));
    var first: Rect = undefined;
    try std.testing.expectEqual(Status.ok, annots.tpz_page_annots(d, 1, &list, &count));
    {
        defer capi.tpz_free(list);
        const a = list.?[@intCast(count - 1)];
        try std.testing.expectEqual(text, a.id);
        try std.testing.expectEqual(@as(i32, 2), a.type);
        try std.testing.expectEqual(@as(i32, 1), a.font);
        try std.testing.expectApproxEqAbs(@as(f32, 12), a.font_size, 0.01);
        try std.testing.expect(a.has_color);
        try std.testing.expectApproxEqAbs(@as(f32, 1), a.color[0], 0.01);
        try std.testing.expectApproxEqAbs(@as(f32, 0), a.color[1], 0.01);
        try std.testing.expectApproxEqAbs(@as(f32, 40), a.rect.x0, 0.01);
        try std.testing.expect(a.rect.y1 - a.rect.y0 >= 2 * 12 * 1.2);
        first = a.rect;
    }
    try std.testing.expectEqual(Status.ok, annots.tpz_update_free_text(d, 1, text, "Two\nlines", 2, 24, &red));
    try std.testing.expectEqual(Status.ok, annots.tpz_page_annots(d, 1, &list, &count));
    {
        defer capi.tpz_free(list);
        const a = list.?[@intCast(count - 1)];
        try std.testing.expectEqual(@as(i32, 2), a.font);
        try std.testing.expectApproxEqAbs(first.x0, a.rect.x0, 0.01);
        try std.testing.expectApproxEqAbs(first.y0, a.rect.y0, 0.01);
        try std.testing.expect(a.rect.x1 - a.rect.x0 > first.x1 - first.x0);
    }
    try std.testing.expectEqual(Status.ok, annots.tpz_delete_annot(d, 1, text));

    try std.testing.expectEqual(Status.ok, annots.tpz_delete_annot(d, 1, changed_id));
    try std.testing.expectEqual(Status.ok, annots.tpz_page_annots(d, 1, &list, &count));
    try std.testing.expectEqual(@as(i32, 0), count);
    try std.testing.expectEqual(Status.ok, capi.tpz_undo(d, &what));

    _ = capi.tpz_can_save_incrementally(d);
    try std.testing.expectEqual(Status.ok, capi.tpz_save(d, dst_path.ptr, false));
    var saved: ?*Document = null;
    try std.testing.expectEqual(Status.ok, openFile(dst_path.ptr, null, &saved, null, 0));
    defer capi.tpz_close(saved);
    try std.testing.expectEqual(Status.ok, annots.tpz_page_annots(saved.?, 1, &list, &count));
    defer capi.tpz_free(list);
    try std.testing.expectEqual(@as(i32, 1), count);
    try std.testing.expectEqual(@as(i32, 9), list.?[0].type);
}

test "C API deletes, moves, rotates, inserts and extracts pages, each undone in one step" {
    const tests = core.testing;
    const src_path = tests.tmpPath("trapezist_capi_pages_src.pdf");
    const more_path = tests.tmpPath("trapezist_capi_pages_more.pdf");
    const out_path = tests.tmpPath("trapezist_capi_pages_out.pdf");
    try tests.writePdf(std.testing.io, src_path, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R 4 0 R 5 0 R] /Count 3 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 100 500] >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 200 500] >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 300 500] >>",
    });
    defer std.Io.Dir.deleteFileAbsolute(std.testing.io, src_path) catch {};
    try tests.writeBlankPdf(std.testing.io, more_path, 2);
    defer std.Io.Dir.deleteFileAbsolute(std.testing.io, more_path) catch {};
    defer std.Io.Dir.deleteFileAbsolute(std.testing.io, out_path) catch {};

    var doc: ?*Document = null;
    try std.testing.expectEqual(Status.ok, openFile(src_path.ptr, null, &doc, null, 0));
    const d = doc.?;
    defer capi.tpz_close(d);

    const widths = struct {
        fn of(dd: *Document, buf: []f32) []f32 {
            const n: usize = @intCast(capi.tpz_page_count(dd));
            for (buf[0..n], 0..) |*w, i| {
                var h: f32 = 0;
                _ = capi.tpz_page_size(dd, @intCast(i), w, &h);
            }
            return buf[0..n];
        }
    }.of;
    var buf: [8]f32 = undefined;
    var what: Changed = undefined;

    try std.testing.expectEqual(Status.invalid_argument, pages_api.tpz_delete_pages(d, null, 0));
    try std.testing.expectEqual(Status.invalid_argument, pages_api.tpz_delete_pages(d, &[_]i32{ 1, 1 }, 2));
    try std.testing.expectEqual(Status.out_of_range, pages_api.tpz_delete_pages(d, &[_]i32{3}, 1));
    try std.testing.expectEqual(Status.invalid_argument, pages_api.tpz_delete_pages(d, &[_]i32{ 0, 1, 2 }, 3));
    try std.testing.expectEqual(Status.invalid_argument, pages_api.tpz_rotate_pages(d, &[_]i32{0}, 1, 45));
    try std.testing.expectEqual(Status.out_of_range, pages_api.tpz_move_pages(d, &[_]i32{0}, 1, 4));
    try std.testing.expect(!capi.tpz_can_undo(d));

    try std.testing.expectEqual(Status.ok, pages_api.tpz_delete_pages(d, &[_]i32{1}, 1));
    try std.testing.expectEqualSlices(f32, &.{ 100, 300 }, widths(d, &buf));
    try std.testing.expectEqual(Status.ok, capi.tpz_undo(d, &what));
    try std.testing.expectEqual(@as(i32, 2), what.kind);
    try std.testing.expectEqualSlices(f32, &.{ 100, 200, 300 }, widths(d, &buf));

    try std.testing.expectEqual(Status.ok, pages_api.tpz_move_pages(d, &[_]i32{ 2, 1 }, 2, 0));
    try std.testing.expectEqualSlices(f32, &.{ 300, 200, 100 }, widths(d, &buf));
    try std.testing.expectEqual(Status.ok, capi.tpz_undo(d, &what));
    try std.testing.expectEqual(Status.ok, pages_api.tpz_move_pages(d, &[_]i32{0}, 1, 3));
    try std.testing.expectEqualSlices(f32, &.{ 200, 300, 100 }, widths(d, &buf));
    try std.testing.expectEqual(Status.ok, capi.tpz_undo(d, &what));

    try std.testing.expectEqual(Status.ok, pages_api.tpz_rotate_pages(d, &[_]i32{0}, 1, -90));
    try std.testing.expectEqualSlices(f32, &.{ 500, 200, 300 }, widths(d, &buf));
    try std.testing.expectEqual(Status.ok, capi.tpz_undo(d, &what));

    var inserted: i32 = -1;
    try std.testing.expectEqual(Status.out_of_range, pages_api.tpz_insert_file(d, 4, more_path.ptr, &inserted));
    try std.testing.expectEqual(Status.ok, pages_api.tpz_insert_file(d, 1, more_path.ptr, &inserted));
    try std.testing.expectEqual(@as(i32, 2), inserted);
    try std.testing.expectEqualSlices(f32, &.{ 100, 612, 612, 200, 300 }, widths(d, &buf));
    try std.testing.expectEqual(Status.ok, capi.tpz_undo(d, &what));
    try std.testing.expectEqualSlices(f32, &.{ 100, 200, 300 }, widths(d, &buf));
    try std.testing.expectEqual(Status.edit_failed, pages_api.tpz_insert_file(d, 0, "/nonexistent.pdf", &inserted));

    try std.testing.expectEqual(Status.ok, pages_api.tpz_extract_pages(d, &[_]i32{ 2, 0 }, 2, out_path.ptr));
    try std.testing.expectEqualSlices(f32, &.{ 100, 200, 300 }, widths(d, &buf));
    var out: ?*Document = null;
    try std.testing.expectEqual(Status.ok, openFile(out_path.ptr, null, &out, null, 0));
    defer capi.tpz_close(out);
    try std.testing.expectEqualSlices(f32, &.{ 300, 100 }, widths(out.?, &buf));

    const more = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, more_path, std.testing.allocator, .unlimited);
    defer std.testing.allocator.free(more);
    try std.testing.expectEqual(Status.invalid_argument, pages_api.tpz_insert_memory(d, 0, more.ptr, 0, &inserted));
    try std.testing.expectEqual(Status.edit_failed, pages_api.tpz_insert_memory(d, 0, "not a PDF", 9, &inserted));
    try std.testing.expectEqual(Status.ok, pages_api.tpz_insert_memory(d, 3, more.ptr, more.len, &inserted));
    try std.testing.expectEqual(@as(i32, 2), inserted);
    try std.testing.expectEqualSlices(f32, &.{ 100, 200, 300, 612, 612 }, widths(d, &buf));
    try std.testing.expectEqual(Status.ok, capi.tpz_undo(d, &what));
    var bytes: ?[*]u8 = null;
    var len: usize = 0;
    try std.testing.expectEqual(Status.out_of_range, pages_api.tpz_extract_pages_memory(d, &[_]i32{3}, 1, &bytes, &len));
    try std.testing.expectEqual(Status.ok, pages_api.tpz_extract_pages_memory(d, &[_]i32{ 1, 2 }, 2, &bytes, &len));
    try std.testing.expectEqualSlices(f32, &.{ 100, 200, 300 }, widths(d, &buf));
    var extracted: ?*Document = null;
    try std.testing.expectEqual(Status.ok, capi.tpz_open_memory(bytes, len, "pages.pdf", null, &extracted, null, 0));
    defer capi.tpz_close(extracted);
    try std.testing.expectEqualSlices(f32, &.{ 200, 300 }, widths(extracted.?, &buf));
}

test "C API saves incrementally twice without losing the first save" {
    const tests = core.testing;
    const path = tests.tmpPath("trapezist_capi_twice.pdf");
    try tests.writePdf(std.testing.io, path, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R 4 0 R] /Count 2 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 100 500] >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 200 500] >>",
    });
    defer std.Io.Dir.deleteFileAbsolute(std.testing.io, path) catch {};

    var doc: ?*Document = null;
    try std.testing.expectEqual(Status.ok, openFile(path.ptr, null, &doc, null, 0));
    try std.testing.expectEqual(Status.ok, pages_api.tpz_rotate_pages(doc.?, &[_]i32{0}, 1, 90));
    try std.testing.expectEqual(Status.ok, capi.tpz_save(doc.?, path.ptr, true));
    try std.testing.expectEqual(Status.ok, pages_api.tpz_rotate_pages(doc.?, &[_]i32{1}, 1, 90));
    try std.testing.expectEqual(Status.ok, capi.tpz_save(doc.?, path.ptr, true));
    capi.tpz_close(doc.?);

    var again: ?*Document = null;
    try std.testing.expectEqual(Status.ok, openFile(path.ptr, null, &again, null, 0));
    defer capi.tpz_close(again.?);
    for (0..2) |i| {
        var w: f32 = 0;
        var h: f32 = 0;
        try std.testing.expectEqual(Status.ok, capi.tpz_page_size(again.?, @intCast(i), &w, &h));
        try std.testing.expectEqual(@as(f32, 500), w);
    }
}

test "C API rewrites a PDF: protected, unprotected, and compressed in memory" {
    const tests = core.testing;
    const src = tests.tmpPath("trapezist_capi_rewrite_src.pdf");
    const locked = tests.tmpPath("trapezist_capi_rewrite_locked.pdf");
    const open_again = tests.tmpPath("trapezist_capi_rewrite_open.pdf");
    try tests.writeBlankPdf(std.testing.io, src, 2);
    defer std.Io.Dir.deleteFileAbsolute(std.testing.io, src) catch {};
    defer std.Io.Dir.deleteFileAbsolute(std.testing.io, locked) catch {};
    defer std.Io.Dir.deleteFileAbsolute(std.testing.io, open_again) catch {};
    var err: [256]u8 = undefined;

    var to_locked: Dest = .{ .path = locked.ptr };
    try std.testing.expectEqual(Status.invalid_argument, tools.tpz_rewrite_ex(&fileSource(src.ptr, null), &to_locked, &.{ .base = .{ .compress = 9 } }, &err, err.len));
    try std.testing.expectEqual(Status.invalid_argument, tools.tpz_rewrite_ex(&fileSource(src.ptr, null), &to_locked, &.{ .base = .{ .compress = std.math.minInt(i32) } }, &err, err.len));
    try std.testing.expectEqual(Status.invalid_argument, tools.tpz_rewrite_ex(&.{}, &to_locked, null, &err, err.len));
    const protect: RewriteExOptions = .{ .base = .{ .password = 2, .user_password = "open", .owner_password = "own", .deny_copy = true } };
    try std.testing.expectEqual(Status.ok, tools.tpz_rewrite_ex(&fileSource(src.ptr, null), &to_locked, &protect, &err, err.len));
    var doc: ?*Document = null;
    try std.testing.expectEqual(Status.needs_password, openFile(locked.ptr, null, &doc, null, 0));
    try std.testing.expectEqual(Status.ok, openFile(locked.ptr, "open", &doc, null, 0));
    capi.tpz_close(doc);

    var to_open: Dest = .{ .path = open_again.ptr };
    const remove_pw: RewriteExOptions = .{ .base = .{ .password = 1 } };
    try std.testing.expectEqual(Status.save_failed, tools.tpz_rewrite_ex(&fileSource(locked.ptr, "open"), &to_open, &remove_pw, &err, err.len));
    try std.testing.expect(std.mem.sliceTo(&err, 0).len > 0);
    try std.testing.expectEqual(Status.ok, tools.tpz_rewrite_ex(&fileSource(locked.ptr, "own"), &to_open, &remove_pw, &err, err.len));
    try std.testing.expectEqual(Status.ok, openFile(open_again.ptr, null, &doc, null, 0));
    try std.testing.expectEqual(@as(i32, 2), capi.tpz_page_count(doc.?));
    capi.tpz_close(doc);

    const bytes = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, src, std.testing.allocator, .unlimited);
    defer std.testing.allocator.free(bytes);
    var out: Dest = .{};
    const compress_opts: RewriteExOptions = .{ .base = .{ .compress = 3, .flatten_annots = true } };
    try std.testing.expectEqual(Status.ok, tools.tpz_rewrite_ex(&bytesSource(bytes), &out, &compress_opts, &err, err.len));
    try std.testing.expect(out.len > 0);
    try std.testing.expectEqual(Status.ok, capi.tpz_open_memory(out.data, out.len, "application/pdf", null, &doc, null, 0));
    defer capi.tpz_close(doc);
    try std.testing.expectEqual(@as(i32, 2), capi.tpz_page_count(doc.?));
}

test "C API draws shapes, stamps a picture, and marks and applies redactions" {
    const tests = core.testing;
    const path = tests.tmpPath("trapezist_capi_shapes.pdf");
    try tests.writeBlankPdf(std.testing.io, path, 2);
    defer std.Io.Dir.deleteFileAbsolute(std.testing.io, path) catch {};
    var doc: ?*Document = null;
    try std.testing.expectEqual(Status.ok, openFile(path.ptr, null, &doc, null, 0));
    defer capi.tpz_close(doc);
    const d = doc.?;
    const red: [3]f32 = .{ 1, 0, 0 };
    var id: i32 = 0;

    try std.testing.expectEqual(Status.ok, annots.tpz_add_shape(d, 0, 0, 10, 10, 100, 100, &red, 2, &id));
    try std.testing.expect(id > 0);
    try std.testing.expectEqual(Status.ok, annots.tpz_add_shape(d, 0, 2, 120, 120, 200, 180, &red, 3, &id));
    try std.testing.expectEqual(Status.invalid_argument, annots.tpz_add_shape(d, 0, 7, 0, 0, 1, 1, &red, 2, &id));
    try std.testing.expectEqual(Status.invalid_argument, annots.tpz_add_shape(d, 0, 1, 0, 0, 1, 1, &red, 0, &id));
    var list: ?[*]Annot = null;
    var n: i32 = 0;
    try std.testing.expectEqual(Status.ok, annots.tpz_page_annots(d, 0, &list, &n));
    defer capi.tpz_free(list);
    try std.testing.expectEqual(@as(i32, 2), n);
    try std.testing.expectEqual(@as(i32, 3), list.?[0].type);
    try std.testing.expectEqual(@as(i32, 5), list.?[1].type);

    const png = [_]u8{
        0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52,
        0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4,
        0x89, 0x00, 0x00, 0x00, 0x0D, 0x49, 0x44, 0x41, 0x54, 0x78, 0x9C, 0x63, 0xF8, 0xCF, 0xC0, 0xF0,
        0x1F, 0x00, 0x05, 0x00, 0x01, 0xFF, 0x89, 0x99, 0x3D, 0x1D, 0x00, 0x00, 0x00, 0x00, 0x49, 0x45,
        0x4E, 0x44, 0xAE, 0x42, 0x60, 0x82,
    };
    try std.testing.expectEqual(Status.ok, annots.tpz_add_image_stamp_memory(d, 1, &png, png.len, 20, 20, 100, 100, &id));
    try std.testing.expect(id > 0);

    const box: Rect = .{ .x0 = 10, .y0 = 10, .x1 = 60, .y1 = 40 };
    try std.testing.expect(!annots.tpz_has_redactions(d));
    try std.testing.expectEqual(Status.invalid_argument, annots.tpz_add_redaction_ex(d, 1, &[_]Rect{box}, 0, null, null, false, &id));
    try std.testing.expectEqual(Status.ok, annots.tpz_add_redaction_ex(d, 1, &[_]Rect{box}, 1, null, null, false, &id));
    try std.testing.expect(annots.tpz_has_redactions(d));
    var pages: i32 = 0;
    try std.testing.expectEqual(Status.ok, annots.tpz_apply_redactions(d, &pages));
    try std.testing.expectEqual(@as(i32, 1), pages);
    try std.testing.expect(!annots.tpz_has_redactions(d));
    try std.testing.expectEqual(Status.ok, annots.tpz_add_redaction_ex(d, 1, &[_]Rect{box}, 1, &red, "REDACTED", false, &id));
}

test "C API crops pages in from the edges and back, writes metadata, and lists no layers" {
    const tests = core.testing;
    const path = tests.tmpPath("trapezist_capi_crop.pdf");
    try tests.writeBlankPdf(std.testing.io, path, 2);
    defer std.Io.Dir.deleteFileAbsolute(std.testing.io, path) catch {};
    var doc: ?*Document = null;
    try std.testing.expectEqual(Status.ok, openFile(path.ptr, null, &doc, null, 0));
    defer capi.tpz_close(doc);
    const d = doc.?;

    var w: f32 = 0;
    var h: f32 = 0;
    try std.testing.expectEqual(Status.ok, capi.tpz_page_size(d, 1, &w, &h));
    const page = [_]i32{1};
    try std.testing.expectEqual(Status.invalid_argument, pages_api.tpz_crop_pages(d, &page, 1, -1, false, false));
    try std.testing.expectEqual(Status.ok, pages_api.tpz_crop_pages(d, &page, 1, 10, false, false));
    var cw: f32 = 0;
    var ch: f32 = 0;
    try std.testing.expectEqual(Status.ok, capi.tpz_page_size(d, 1, &cw, &ch));
    try std.testing.expectApproxEqAbs(w - 20, cw, 0.01);
    try std.testing.expectApproxEqAbs(h - 20, ch, 0.01);
    var cropped: ?[*]bool = null;
    try std.testing.expectEqual(Status.ok, pages_api.tpz_cropped_pages(d, &cropped));
    try std.testing.expect(!cropped.?[0] and cropped.?[1]);
    capi.tpz_free(cropped);
    try std.testing.expectEqual(Status.ok, pages_api.tpz_crop_pages(d, &page, 1, 0, false, false));
    try std.testing.expectEqual(Status.ok, capi.tpz_page_size(d, 1, &cw, &ch));
    try std.testing.expectApproxEqAbs(w, cw, 0.01);

    try std.testing.expectEqual(Status.invalid_argument, capi.tpz_set_metadata(d, "format", "x"));
    try std.testing.expectEqual(Status.ok, capi.tpz_set_metadata(d, "info:Title", "Crops"));
    var buf: [64]u8 = undefined;
    try std.testing.expect(capi.tpz_metadata(d, "info:Title", &buf, buf.len));
    try std.testing.expectEqualStrings("Crops", std.mem.sliceTo(&buf, 0));
    var seconds: i64 = 0;
    try std.testing.expect(!capi.tpz_metadata_date(d, "info:ModDate", &seconds));
    try std.testing.expectEqual(Status.ok, capi.tpz_set_metadata(d, "info:ModDate", "D:20240102030405+01'00'"));
    try std.testing.expect(capi.tpz_metadata_date(d, "info:ModDate", &seconds));
    try std.testing.expectEqual(@as(i64, 1704164645 - 3600), seconds);

    var layers: ?[*]Layer = null;
    var n: i32 = -1;
    try std.testing.expectEqual(Status.ok, read.tpz_layers(d, &layers, &n));
    try std.testing.expectEqual(@as(i32, 0), n);
}

test "C API capabilities, metadata dates, blank page, numbering, polygon, caret, overlay, copy/paste, links" {
    const tests = core.testing;
    const path = tests.tmpPath("trapezist_capi_annots_ext.pdf");
    try tests.writeBlankPdf(std.testing.io, path, 2);
    defer std.Io.Dir.deleteFileAbsolute(std.testing.io, path) catch {};

    try std.testing.expect(std.mem.span(capi.tpz_version()).len > 0);
    _ = capi.tpz_ocr_available();
    _ = capi.tpz_signing_available();
    _ = capi.tpz_recolor_available();
    var langs: ?[*][*:0]const u8 = null;
    var lang_count: i32 = -1;
    try std.testing.expectEqual(Status.ok, tools.tpz_ocr_languages(&langs, &lang_count));
    capi.tpz_free(@ptrCast(langs));

    var doc: ?*Document = null;
    try std.testing.expectEqual(Status.ok, openFile(path.ptr, null, &doc, null, 0));
    defer capi.tpz_close(doc);
    const d = doc.?;

    try std.testing.expect(!capi.tpz_needs_repair(d));
    var unres: bool = false;
    try std.testing.expectEqual(Status.ok, tools.tpz_is_unrestricted(&fileSource(path.ptr, null), &unres));
    try std.testing.expect(unres);

    try std.testing.expectEqual(Status.ok, capi.tpz_set_metadata_date(d, "info:CreationDate", false, 1704164645));
    var secs: i64 = 0;
    try std.testing.expect(capi.tpz_metadata_date(d, "info:CreationDate", &secs));
    try std.testing.expectEqual(@as(i64, 1704164645), secs);
    try std.testing.expectEqual(Status.ok, capi.tpz_set_metadata_date(d, "info:CreationDate", true, 0));
    try std.testing.expect(!capi.tpz_metadata_date(d, "info:CreationDate", &secs));

    try std.testing.expectEqual(Status.ok, pages_api.tpz_insert_blank_page(d, 1, 595, 842));
    try std.testing.expectEqual(@as(i32, 3), capi.tpz_page_count(d));

    try std.testing.expectEqual(Status.ok, pages_api.tpz_set_page_numbering(d, 0, 2, "P-", 1));
    try std.testing.expectEqual(Status.ok, pages_api.tpz_set_page_numbering(d, 1, 0, "", 1));
    var num: ?*PageNumbering = null;
    try std.testing.expectEqual(Status.ok, pages_api.tpz_page_numbering(d, 1, &num));
    try std.testing.expect(num != null);
    try std.testing.expectEqual(@as(i32, 1), num.?.first_page);
    try std.testing.expectEqual(@as(i32, 0), num.?.style);
    capi.tpz_free(num);
    try std.testing.expectEqual(Status.ok, pages_api.tpz_remove_page_numbering(d, 1));
    try std.testing.expectEqual(Status.ok, pages_api.tpz_page_numbering(d, 1, &num));
    try std.testing.expect(num != null);
    try std.testing.expectEqual(@as(i32, 0), num.?.first_page);
    try std.testing.expectEqual(@as(i32, 2), num.?.style);
    try std.testing.expectEqualStrings("P-", std.mem.span(num.?.prefix));
    capi.tpz_free(num);

    const blue = [3]f32{ 0, 0, 1 };
    const pts = [_]f32{ 10, 10, 100, 10, 55, 90 };
    var poly_id: i32 = 0;
    try std.testing.expectEqual(Status.ok, annots.tpz_add_polygon(d, 0, &pts, 3, &blue, 2.0, &poly_id));
    try std.testing.expect(poly_id > 0);
    var caret_id: i32 = 0;
    try std.testing.expectEqual(Status.ok, annots.tpz_add_caret(d, 0, 50, 50, 62, 62, &blue, "insert here", &caret_id));
    try std.testing.expect(caret_id > 0);

    const png = [_]u8{
        0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52,
        0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4,
        0x89, 0x00, 0x00, 0x00, 0x0D, 0x49, 0x44, 0x41, 0x54, 0x78, 0x9C, 0x63, 0xF8, 0xCF, 0xC0, 0xF0,
        0x1F, 0x00, 0x05, 0x00, 0x01, 0xFF, 0x89, 0x99, 0x3D, 0x1D, 0x00, 0x00, 0x00, 0x00, 0x49, 0x45,
        0x4E, 0x44, 0xAE, 0x42, 0x60, 0x82,
    };
    var stamp_id: i32 = 0;
    try std.testing.expectEqual(Status.ok, annots.tpz_add_image_stamp_memory(d, 0, &png, png.len, 20, 200, 60, 60, &stamp_id));
    try std.testing.expectEqual(Status.ok, annots.tpz_set_stamp_image_memory(d, 0, stamp_id, &png, png.len));

    const rbox = [_]Rect{.{ .x0 = 10, .y0 = 100, .x1 = 120, .y1 = 140 }};
    var red_id: i32 = 0;
    try std.testing.expectEqual(Status.ok, annots.tpz_add_redaction_ex(d, 0, &rbox, 1, null, "SECRET", true, &red_id));
    try std.testing.expect(annots.tpz_overlay_repeats(d, 0, red_id));
    var ov: ?[*:0]u8 = null;
    try std.testing.expectEqual(Status.ok, annots.tpz_overlay_text(d, 0, red_id, &ov));
    try std.testing.expectEqualStrings("SECRET", std.mem.span(ov.?));
    capi.tpz_free(ov);
    try std.testing.expectEqual(Status.ok, annots.tpz_set_overlay_text(d, 0, red_id, "TOP"));
    try std.testing.expectEqual(Status.ok, annots.tpz_set_overlay_repeat(d, 0, red_id, false));
    try std.testing.expect(!annots.tpz_overlay_repeats(d, 0, red_id));

    var clip: ?[*]u8 = null;
    var clip_len: usize = 0;
    try std.testing.expectEqual(Status.ok, annots.tpz_copy_annot(d, 0, caret_id, &clip, &clip_len));
    defer capi.tpz_free(clip);
    try std.testing.expect(clip_len > 0);
    var pasted_id: i32 = 0;
    try std.testing.expectEqual(Status.ok, annots.tpz_paste_annot(d, 1, clip, clip_len, true, 100, 100, &pasted_id));
    try std.testing.expect(pasted_id > 0);

    try std.testing.expectEqual(Status.ok, annots.tpz_add_links(d, 0, &rbox, 1, "https://trapezist.app"));
    var links: ?[*]Link = null;
    var link_n: i32 = 0;
    try std.testing.expectEqual(Status.ok, read.tpz_page_links(d, 0, &links, &link_n));
    defer capi.tpz_free(links);
    try std.testing.expectEqual(@as(i32, 1), link_n);
    try std.testing.expectEqualStrings("https://trapezist.app", std.mem.span(links.?[0].uri.?));

    var area_png: ?[*]u8 = null;
    var area_len: usize = 0;
    try std.testing.expectEqual(Status.ok, render.tpz_render_area_png(d, 0, 0, 0, 100, 100, 1.0, &area_png, &area_len));
    defer capi.tpz_free(area_png);
    try std.testing.expect(area_len > 8);
    try std.testing.expectEqualSlices(u8, "\x89PNG\r\n\x1a\n", area_png.?[0..8]);

    const blank_p = [_]i32{2};
    var empty_txt: Dest = .{ .len = 99 };
    try std.testing.expectEqual(Status.ok, tools.tpz_export(d, 4, &blank_p, 1, 72, null, &empty_txt));
    try std.testing.expectEqual(@as(usize, 0), empty_txt.len);
    try std.testing.expect(empty_txt.data == null);
    capi.tpz_free(empty_txt.data);
}

test "C API form fields, choice options, form data FDF/XFDF, fonts, attachments, signatures, OCR removal" {
    const tests = core.testing;
    const path = tests.tmpPath("trapezist_capi_forms_ext.pdf");
    try tests.writeBlankPdf(std.testing.io, path, 1);
    defer std.Io.Dir.deleteFileAbsolute(std.testing.io, path) catch {};

    var doc: ?*Document = null;
    try std.testing.expectEqual(Status.ok, openFile(path.ptr, null, &doc, null, 0));
    defer capi.tpz_close(doc);
    const d = doc.?;

    try std.testing.expect(!forms.tpz_has_form_fields(d));
    var text_id: i32 = 0;
    var drop_id: i32 = 0;
    var sig_id: i32 = 0;
    try std.testing.expectEqual(Status.ok, forms.tpz_add_field(d, 0, 0, 50, 50, 200, 75, 0, &text_id));
    try std.testing.expectEqual(Status.ok, forms.tpz_add_field(d, 0, 3, 50, 100, 200, 125, 0, &drop_id));
    try std.testing.expectEqual(Status.ok, forms.tpz_add_field(d, 0, 4, 50, 150, 200, 200, 0, &sig_id));
    try std.testing.expect(forms.tpz_has_form_fields(d));

    var list: ?[*]Annot = null;
    var annot_n: i32 = 0;
    try std.testing.expectEqual(Status.ok, annots.tpz_page_annots(d, 0, &list, &annot_n));
    defer capi.tpz_free(list);
    var saw_choice = false;
    var saw_sig = false;
    for (list.?[0..@intCast(annot_n)]) |a| {
        if (a.id == drop_id) saw_choice = (a.widget == 5);
        if (a.id == sig_id) saw_sig = (a.widget == 6);
    }
    try std.testing.expect(saw_choice);
    try std.testing.expect(saw_sig);

    const opts = [_]ChoiceOption{
        .{ .label = "One", .export_value = "1" },
        .{ .label = "Two", .export_value = "2" },
    };
    const new_props: FieldProps = .{
        .name = "Pick",
        .tooltip = "Choose one",
        .value = "",
        .options = &opts,
        .option_count = 2,
        .read_only = false,
        .required = true,
        .multiline = false,
    };
    try std.testing.expectEqual(Status.ok, forms.tpz_set_field_props(d, 0, drop_id, &new_props, true));
    var read_props: ?*FieldProps = null;
    try std.testing.expectEqual(Status.ok, forms.tpz_field_props(d, 0, drop_id, &read_props));
    defer capi.tpz_free(read_props);
    try std.testing.expectEqualStrings("Pick", std.mem.span(read_props.?.name));
    try std.testing.expect(read_props.?.required);
    try std.testing.expectEqual(@as(i32, 2), read_props.?.option_count);
    try std.testing.expectEqual(Status.ok, forms.tpz_set_text_widget_value(d, 0, drop_id, "2"));
    try std.testing.expectEqual(Status.ok, forms.tpz_set_text_widget_value(d, 0, text_id, "Alice"));

    var xfdf: ?[*]u8 = null;
    var xfdf_len: usize = 0;
    try std.testing.expectEqual(Status.ok, forms.tpz_export_form_data(d, 1, "test.pdf", &xfdf, &xfdf_len));
    defer capi.tpz_free(xfdf);
    try std.testing.expect(std.mem.find(u8, xfdf.?[0..xfdf_len], "Alice") != null);

    var fdf: ?[*]u8 = null;
    var fdf_len: usize = 0;
    try std.testing.expectEqual(Status.ok, forms.tpz_export_form_data(d, 0, "test.pdf", &fdf, &fdf_len));
    defer capi.tpz_free(fdf);
    try std.testing.expect(std.mem.startsWith(u8, fdf.?[0..fdf_len], "%FDF-"));

    try std.testing.expectEqual(Status.ok, forms.tpz_set_text_widget_value(d, 0, text_id, "Bob"));
    var filled: i32 = 0;
    try std.testing.expectEqual(Status.ok, forms.tpz_import_form_data(d, xfdf, xfdf_len, &filled));
    try std.testing.expect(filled >= 1);

    const payload = "hello attachment";
    try std.testing.expectEqual(Status.ok, read.tpz_add_attachment(d, "readme.txt", payload.ptr, payload.len));
    var icon_id: i32 = 0;
    try std.testing.expectEqual(Status.ok, read.tpz_add_attachment_icon(d, 0, 300, 300, "pin.txt", payload.ptr, payload.len, &icon_id));
    try std.testing.expect(icon_id > 0);
    var atts: ?[*]Attachment = null;
    var att_n: i32 = 0;
    try std.testing.expectEqual(Status.ok, read.tpz_attachments(d, &atts, &att_n));
    defer capi.tpz_free(atts);
    try std.testing.expectEqual(@as(i32, 2), att_n);
    var att_bytes: ?[*]u8 = null;
    var att_len: usize = 0;
    try std.testing.expectEqual(Status.ok, read.tpz_attachment_data(d, -1, 0, &att_bytes, &att_len));
    defer capi.tpz_free(att_bytes);
    try std.testing.expectEqualStrings(payload, att_bytes.?[0..att_len]);
    try std.testing.expectEqual(Status.ok, read.tpz_remove_attachment(d, -1, 0));

    var fonts: ?[*]FontInfo = null;
    var font_n: i32 = 0;
    try std.testing.expectEqual(Status.ok, read.tpz_fonts(d, &fonts, &font_n));
    capi.tpz_free(fonts);
    var sigs: ?[*]Signature = null;
    var sig_n: i32 = -1;
    try std.testing.expectEqual(Status.ok, read.tpz_signatures(d, &sigs, &sig_n));
    try std.testing.expectEqual(@as(i32, 0), sig_n);
    capi.tpz_free(sigs);
    try std.testing.expect(!tools.tpz_has_recognized_text(d));
    var removed: i32 = -1;
    try std.testing.expectEqual(Status.ok, tools.tpz_remove_recognized_text(d, null, 0, &removed));
    try std.testing.expectEqual(@as(i32, 0), removed);
}

test "C API recognizes text with progress, and a stopped task adds nothing" {
    if (!capi.tpz_ocr_available()) return error.SkipZigTest;
    const tests = core.testing;
    const path = tests.tmpPath("trapezist_capi_ocr_task.pdf");
    try tests.writeBlankPdf(std.testing.io, path, 2);
    defer std.Io.Dir.deleteFileAbsolute(std.testing.io, path) catch {};
    var doc: ?*Document = null;
    try std.testing.expectEqual(Status.ok, openFile(path.ptr, null, &doc, null, 0));
    defer capi.tpz_close(doc);
    const d = doc.?;

    const task = tools.tpz_task_new().?;
    defer tools.tpz_task_free(task);
    var done: i32 = -1;
    var total: i32 = -1;
    tools.tpz_task_progress(task, &done, &total);
    try std.testing.expectEqual(@as(i32, 0), done);
    try std.testing.expectEqual(@as(i32, 0), total);

    var recognized: i32 = -1;
    try std.testing.expectEqual(Status.ok, tools.tpz_recognize_pages(d, null, 0, "eng", false, task, &recognized));
    try std.testing.expectEqual(@as(i32, 0), recognized);
    tools.tpz_task_progress(task, &done, &total);
    try std.testing.expectEqual(@as(i32, 2), done);
    try std.testing.expectEqual(@as(i32, 2), total);

    tools.tpz_task_stop(task);
    try std.testing.expectEqual(Status.ok, tools.tpz_recognize_pages(d, null, 0, "eng", false, task, &recognized));
    try std.testing.expectEqual(@as(i32, 0), recognized);
    tools.tpz_task_progress(task, &done, &total);
    try std.testing.expectEqual(@as(i32, 0), done);
    try std.testing.expectEqual(@as(i32, 2), total);
    try std.testing.expect(!tools.tpz_has_recognized_text(d));
}

test "C API lists signatures unchecked at once, then checks them from the file" {
    if (comptime !signing.available) return error.SkipZigTest;
    const tests = core.testing;
    const io_ = std.testing.io;
    const path = tests.tmpPath("trapezist_capi_sig_list.pdf");
    const signed = tests.tmpPath("trapezist_capi_sig_list_signed.pdf");
    defer for ([_][:0]const u8{ path, signed }) |p| std.Io.Dir.deleteFileAbsolute(io_, p) catch {};
    try tests.writeBlankPdf(io_, path, 1);
    const leaf = try signing.TestPki.issue("Test Signer", null, "critical,digitalSignature,nonRepudiation", false);
    defer leaf.deinit();
    const p12 = try signing.TestPki.p12(leaf, &.{}, "secret", 0, true);
    defer std.testing.allocator.free(p12);
    var err: [256]u8 = @splat(0);
    try std.testing.expectEqual(Status.ok, tools.tpz_sign_document(path.ptr, null, p12.ptr, p12.len, "secret", "Approval", "", signed.ptr, &err, err.len));

    var doc: ?*Document = null;
    try std.testing.expectEqual(Status.ok, openFile(signed.ptr, null, &doc, null, 0));
    defer capi.tpz_close(doc);
    var listed: ?[*]Signature = null;
    var listed_n: i32 = 0;
    try std.testing.expectEqual(Status.ok, read.tpz_list_signatures(doc.?, &listed, &listed_n));
    defer capi.tpz_free(listed);
    try std.testing.expectEqual(@as(i32, 1), listed_n);
    try std.testing.expectEqual(SignatureVerdict.unchecked, listed.?[0].verdict);
    try std.testing.expectEqual(SignatureSeverity.none, listed.?[0].severity);
    try std.testing.expectEqual(SignatureChange.unchanged, listed.?[0].changed);
    try std.testing.expectEqualStrings("Test Signer", std.mem.span(listed.?[0].signer));
    try std.testing.expectEqualStrings("Approval", std.mem.span(listed.?[0].reason));
    try std.testing.expect(listed.?[0].removable);

    var checked: ?[*]Signature = null;
    var checked_n: i32 = 0;
    try std.testing.expectEqual(Status.ok, read.tpz_check_signatures(signed.ptr, null, &checked, &checked_n));
    defer capi.tpz_free(checked);
    try std.testing.expectEqual(listed_n, checked_n);
    try std.testing.expectEqual(SignatureVerdict.self_signed, checked.?[0].verdict);
    try std.testing.expectEqual(SignatureSeverity.warning, checked.?[0].severity);
    try std.testing.expect(std.mem.span(checked.?[0].issuer).len > 0);
    try std.testing.expectEqual(SignatureTimestamp.none, checked.?[0].timestamp);
    try std.testing.expectEqual(SignatureRevocation.none, checked.?[0].revocation);
    try std.testing.expectEqual(SignatureChange.unchanged, checked.?[0].changed);
    try std.testing.expectEqual(listed.?[0].obj_num, checked.?[0].obj_num);
    try std.testing.expectEqual(listed.?[0].removable, checked.?[0].removable);

    try std.testing.expectEqual(Status.invalid_argument, read.tpz_check_signatures(null, null, &checked, &checked_n));
}

test "C API lists the document's fonts by family, and sets words in one" {
    const tests = core.testing;
    const path = tests.tmpPath("trapezist_capi_document_fonts.pdf");
    defer std.Io.Dir.deleteFileAbsolute(std.testing.io, path) catch {};
    const content = "BT /F1 12 Tf 72 700 Td (Hello) Tj ET BT /F2 12 Tf 72 600 Td (Times) Tj ET";
    try tests.writePdf(std.testing.io, path, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Contents 4 0 R /Resources << /Font << /F1 5 0 R /F2 6 0 R >> >> >>",
        std.fmt.comptimePrint("<< /Length {d} >> stream\n{s}\nendstream", .{ content.len, content }),
        "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>",
        "<< /Type /Font /Subtype /Type1 /BaseFont /ABCDEF+NimbusRomNo9L-Regu /Encoding /WinAnsiEncoding >>",
    });
    var doc: ?*Document = null;
    try std.testing.expectEqual(Status.ok, openFile(path.ptr, null, &doc, null, 0));
    defer capi.tpz_close(doc);
    const d = doc.?;

    var families: ?[*]DocumentFamily = null;
    var n: i32 = 0;
    try std.testing.expectEqual(Status.ok, text_edit.tpz_document_families(d, &families, &n));
    defer capi.tpz_free(families);
    try std.testing.expectEqual(@as(i32, 2), n);
    const helvetica = families.?[0];
    try std.testing.expectEqualStrings("Helvetica", std.mem.span(helvetica.name));
    try std.testing.expectEqual(@as(i32, 1), helvetica.n_faces);
    try std.testing.expectEqual(@as(i32, 5), helvetica.faces[0].id);
    const times = families.?[1];
    try std.testing.expectEqualStrings("Times", std.mem.span(times.name));
    try std.testing.expectEqual(@as(i32, @backingInt(Document.FreeTextFont.serif)), times.family);
    try std.testing.expectEqual(@as(i32, 6), times.faces[0].id);
    try std.testing.expectEqualStrings("NimbusRomNo9L-Regu", std.mem.span(times.faces[0].name));
    var file: ?[*]u8 = null;
    var len: usize = 0;
    try std.testing.expectEqual(Status.ok, text_edit.tpz_document_font_file(d, 6, &file, &len));
    try std.testing.expect(file == null and len == 0);

    var tb: ?*TextBlock = null;
    try std.testing.expectEqual(Status.ok, text_edit.tpz_text_block_at(d, 0, 80, 88, &tb));
    defer capi.tpz_free(tb);
    const b = tb.?;
    try std.testing.expectEqual(@as(i32, 5), b.runs[0].document_font);
    try std.testing.expectEqualStrings("Helvetica", std.mem.span(b.runs[0].family_name.?));

    const run: StyleRun = .{ .start = 0, .len = 5, .family = -1, .family_name = null, .size = 0, .rgb = .{ 0, 0, 0 }, .highlight = .{ 0, 0, 0 }, .bold = -1, .italic = -1, .underline = -1, .strikethrough = -1, .has_rgb = false, .has_highlight = -1, .document_font = 6 };
    try std.testing.expectEqual(Status.ok, text_edit.tpz_replace_text(d, 0, &b.band, "Hello", b.origin_x, b.origin_y, null, -1, 0, @ptrCast(&run), 1, b.recognized, null));
    var again: ?*TextBlock = null;
    try std.testing.expectEqual(Status.ok, text_edit.tpz_text_block_at(d, 0, 80, 88, &again));
    defer capi.tpz_free(again);
    try std.testing.expectEqual(@as(i32, 6), again.?.runs[0].document_font);
    try std.testing.expectEqualStrings("Times", std.mem.span(again.?.runs[0].family_name.?));
}

test "C API text block reports its family and colour, kept when retyped" {
    const tests = core.testing;
    const path = tests.tmpPath("trapezist_capi_text_family.pdf");
    defer std.Io.Dir.deleteFileAbsolute(std.testing.io, path) catch {};
    const content = "BT 0.6 0 0 rg /F1 12 Tf 72 700 Td (Set in Times Roman) Tj ET";
    try tests.writePdf(std.testing.io, path, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Contents 4 0 R /Resources << /Font << /F1 5 0 R >> >> >>",
        std.fmt.comptimePrint("<< /Length {d} >> stream\n{s}\nendstream", .{ content.len, content }),
        "<< /Type /Font /Subtype /Type1 /BaseFont /Times-Roman /Encoding /WinAnsiEncoding >>",
    });
    var doc: ?*Document = null;
    try std.testing.expectEqual(Status.ok, openFile(path.ptr, null, &doc, null, 0));
    defer capi.tpz_close(doc);
    const d = doc.?;

    var tb: ?*TextBlock = null;
    try std.testing.expectEqual(Status.ok, text_edit.tpz_text_block_at(d, 0, 100, 88, &tb));
    defer capi.tpz_free(tb);
    const b = tb.?;
    try std.testing.expectEqual(@as(i32, @backingInt(Document.FreeTextFont.serif)), b.family);
    try std.testing.expect(!b.bold and !b.italic);
    try std.testing.expectApproxEqAbs(@as(f32, 0.6), b.rgb[0], 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 0), b.rgb[1], 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 0), b.rgb[2], 0.01);

    try std.testing.expectEqual(@as(i32, 1), b.n_runs);
    try std.testing.expectEqual(@as(i32, @intCast(std.mem.span(b.text).len)), b.runs[0].len);
    try std.testing.expectEqual(@as(i8, 0), b.runs[0].bold);

    var bold_run: StyleRun = .{ .start = 9, .len = 5, .family = -1, .family_name = null, .size = 0, .rgb = .{ 0, 0, 0 }, .highlight = .{ 0, 0, 0 }, .bold = 1, .italic = -1, .underline = -1, .strikethrough = -1, .has_rgb = false, .has_highlight = -1, .document_font = 0 };
    try std.testing.expectEqual(Status.ok, text_edit.tpz_replace_text(d, 0, &b.band, "Still in Times Roman", b.origin_x, b.origin_y, null, -1, 0, @ptrCast(&bold_run), 1, b.recognized, null));
    var kept: ?*TextBlock = null;
    try std.testing.expectEqual(Status.ok, text_edit.tpz_text_block_at(d, 0, 100, 88, &kept));
    defer capi.tpz_free(kept);
    try std.testing.expectEqualStrings("Still in Times Roman", std.mem.span(kept.?.text));
    try std.testing.expectEqual(@as(i32, 3), kept.?.n_runs);
    try std.testing.expectEqual(@as(i32, 9), kept.?.runs[1].start);
    try std.testing.expectEqual(@as(i8, 1), kept.?.runs[1].bold);
    bold_run.len = 50;
    try std.testing.expectEqual(Status.invalid_argument, text_edit.tpz_replace_text(d, 0, &kept.?.band, "Short", kept.?.origin_x, kept.?.origin_y, null, -1, 0, @ptrCast(&bold_run), 1, false, null));
    try std.testing.expectEqual(b.family, kept.?.family);
    try std.testing.expectApproxEqAbs(b.rgb[0], kept.?.rgb[0], 0.01);

    const sans_run: StyleRun = .{ .start = 0, .len = 16, .family = @backingInt(Document.FreeTextFont.sans), .family_name = null, .size = 0, .rgb = .{ 0, 0, 0 }, .highlight = .{ 0, 0, 0 }, .bold = -1, .italic = -1, .underline = -1, .strikethrough = -1, .has_rgb = false, .has_highlight = -1, .document_font = 0 };
    try std.testing.expectEqual(Status.ok, text_edit.tpz_replace_text(d, 0, &kept.?.band, "Now in Helvetica", kept.?.origin_x, kept.?.origin_y, null, -1, 0, @ptrCast(&sans_run), 1, false, null));
    var sans: ?*TextBlock = null;
    try std.testing.expectEqual(Status.ok, text_edit.tpz_text_block_at(d, 0, 100, 88, &sans));
    defer capi.tpz_free(sans);
    try std.testing.expectEqual(@as(i32, @backingInt(Document.FreeTextFont.sans)), sans.?.family);
}

test "C API tells no run would add a font whole for fonts it subsets or hasn't" {
    const tests = core.testing;
    const path = tests.tmpPath("trapezist_capi_whole_font.pdf");
    defer std.Io.Dir.deleteFileAbsolute(std.testing.io, path) catch {};
    try tests.writeBlankPdf(std.testing.io, path, 1);
    var doc: ?*Document = null;
    try std.testing.expectEqual(Status.ok, openFile(path.ptr, null, &doc, null, 0));
    defer capi.tpz_close(doc);
    const d = doc.?;

    var look = std.mem.zeroes(StyleRun);
    look.len = 5;
    look.family = -1;
    look.family_name = "No Such Family";
    look.bold = -1;
    look.italic = -1;
    look.underline = -1;
    look.strikethrough = -1;
    look.has_highlight = -1;
    var run: i32 = 0;
    var bytes: i64 = 1;
    try std.testing.expectEqual(Status.ok, text_edit.tpz_retype_whole_font(d, "Hello", @ptrCast(&look), 1, &run, &bytes));
    try std.testing.expectEqual(@as(i32, -1), run);
    try std.testing.expectEqual(@as(i64, 0), bytes);
    try std.testing.expectEqual(Status.ok, text_edit.tpz_retype_whole_font(d, "Hello", null, 0, &run, &bytes));
    try std.testing.expectEqual(@as(i32, -1), run);
    look.len = 6;
    try std.testing.expectEqual(Status.invalid_argument, text_edit.tpz_retype_whole_font(d, "Hello", @ptrCast(&look), 1, &run, &bytes));
}

test "C API retypes a paragraph wrapping as it did" {
    const tests = core.testing;
    const path = tests.tmpPath("trapezist_capi_paragraph.pdf");
    defer std.Io.Dir.deleteFileAbsolute(std.testing.io, path) catch {};
    const content = "BT /F1 10 Tf 12 TL 72 700 Td (The quick brown fox jumps over) Tj T* (the lazy dog, and then it runs) Tj T* (away into the woodland.) Tj ET " ++
        "BT /F1 10 Tf 72 640 Td (Under it.) Tj ET";
    try tests.writePdf(std.testing.io, path, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Contents 4 0 R /Resources << /Font << /F1 5 0 R >> >> >>",
        std.fmt.comptimePrint("<< /Length {d} >> stream\n{s}\nendstream", .{ content.len, content }),
        "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>",
    });
    var doc: ?*Document = null;
    try std.testing.expectEqual(Status.ok, openFile(path.ptr, null, &doc, null, 0));
    defer capi.tpz_close(doc);
    const d = doc.?;

    var tb: ?*TextBlock = null;
    try std.testing.expectEqual(Status.ok, text_edit.tpz_text_block_at(d, 0, 80, 102, &tb));
    defer capi.tpz_free(tb);
    const b = tb.?;
    try std.testing.expect(b.wrapped);
    try std.testing.expectApproxEqAbs(@as(f32, 12), b.wrap.pitch, 0.1);
    try std.testing.expectEqual(@as(i32, 0), b.wrap.alignment);
    try std.testing.expect(b.band.y0 > b.y0 and b.band.y1 < b.y1);

    const longer = "The quick brown fox jumps over the lazy dog, and then it runs far, far away, over the hills and through the fields, into the deep and dark woodland.";
    var overflows = true;
    try std.testing.expectEqual(Status.ok, text_edit.tpz_replace_text(d, 0, &b.band, longer, b.origin_x, b.origin_y, &b.wrap, -1, 0, null, 0, b.recognized, &overflows));
    try std.testing.expect(!overflows);
    var again: ?*TextBlock = null;
    try std.testing.expectEqual(Status.ok, text_edit.tpz_text_block_at(d, 0, 80, 92, &again));
    defer capi.tpz_free(again);
    const a = again.?;
    try std.testing.expectEqualStrings(longer, std.mem.span(a.text));
    try std.testing.expect(a.wrapped);
    try std.testing.expect(a.y1 > b.y1 + 6);
    try std.testing.expect(a.x1 <= b.wrap.right + 0.5);
    const push = a.y1 - b.y1;
    var under: ?*TextBlock = null;
    try std.testing.expectEqual(Status.ok, text_edit.tpz_text_block_at(d, 0, 80, 150 + push, &under));
    defer capi.tpz_free(under);
    try std.testing.expectEqualStrings("Under it.", std.mem.span((under orelse return error.TestUnexpectedResult).text));
    try std.testing.expectApproxEqAbs(152 + push, under.?.origin_y, 0.5);

    var bad = b.wrap;
    bad.alignment = 7;
    try std.testing.expectEqual(Status.invalid_argument, text_edit.tpz_replace_text(d, 0, &b.band, "x", b.origin_x, b.origin_y, &bad, -1, 0, null, 0, false, null));
}

test "C API rewrite_ex, merge, split, export, compare, text edit" {
    const tests = core.testing;
    const p1 = tests.tmpPath("trapezist_capi_v1.pdf");
    const p2 = tests.tmpPath("trapezist_capi_v2.pdf");
    const merged_path = tests.tmpPath("trapezist_capi_merged.pdf");
    const split_path = tests.tmpPath("trapezist_capi_split.pdf");
    const report_path = tests.tmpPath("trapezist_capi_report.pdf");
    const rw_path = tests.tmpPath("trapezist_capi_rw.pdf");
    const txt_path = tests.tmpPath("trapezist_capi_export.txt");
    defer for ([_][:0]const u8{ p1, p2, merged_path, split_path, report_path, rw_path, txt_path }) |p| {
        std.Io.Dir.deleteFileAbsolute(std.testing.io, p) catch {};
    };

    const t1 = "BT /F1 14 Tf 72 700 Td (Hello original world) Tj ET";
    const t2 = "BT /F1 14 Tf 72 700 Td (Hello revised world) Tj ET";
    inline for (.{ .{ p1, t1 }, .{ p2, t2 } }) |pair| {
        try tests.writePdf(std.testing.io, pair[0], &.{
            "<< /Type /Catalog /Pages 2 0 R >>",
            "<< /Type /Pages /Kids [ 3 0 R 4 0 R ] /Count 2 >>",
            "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Resources << /Font << /F1 6 0 R >> >> /Contents 5 0 R >>",
            "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Resources << /Font << /F1 6 0 R >> >> /Contents 5 0 R >>",
            std.fmt.comptimePrint("<< /Length {d} >> stream\n{s}\nendstream", .{ pair[1].len, pair[1] }),
            "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
        });
    }

    const b1 = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, p1, std.testing.allocator, .unlimited);
    defer std.testing.allocator.free(b1);
    const b2 = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, p2, std.testing.allocator, .unlimited);
    defer std.testing.allocator.free(b2);

    var err: [256]u8 = undefined;
    const files = [_]Source{ fileSource(p1.ptr, null), fileSource(p2.ptr, null) };
    var to_merged: Dest = .{ .path = merged_path.ptr };
    try std.testing.expectEqual(Status.ok, tools.tpz_merge(&files, 2, &to_merged, &err, err.len));
    try std.testing.expectEqual(@as(i32, 4), try sourcePageCount(&fileSource(merged_path.ptr, null)));

    const mixed = [_]Source{ fileSource(p1.ptr, null), bytesSource(b2) };
    var merged_mem: Dest = .{};
    try std.testing.expectEqual(Status.ok, tools.tpz_merge(&mixed, 2, &merged_mem, &err, err.len));
    defer capi.tpz_free(merged_mem.data);
    const merged = merged_mem.data.?[0..merged_mem.len];
    try std.testing.expectEqual(@as(i32, 4), try sourcePageCount(&bytesSource(merged)));
    const no_source = [_]Source{ fileSource(p1.ptr, null), .{} };
    try std.testing.expectEqual(Status.invalid_argument, tools.tpz_merge(&no_source, 2, &merged_mem, &err, err.len));

    const split_idx = [_]i32{ 0, 2 };
    var split: ?*Split = null;
    try std.testing.expectEqual(Status.ok, tools.tpz_split_open(&fileSource(merged_path.ptr, null), &split, &err, err.len));
    try std.testing.expectEqual(@as(i32, 4), tools.tpz_split_page_count(split));
    var to_split: Dest = .{ .path = split_path.ptr };
    try std.testing.expectEqual(Status.ok, tools.tpz_split_part(split, &split_idx, 2, &to_split, &err, err.len));
    try std.testing.expectEqual(@as(i32, 2), try sourcePageCount(&fileSource(split_path.ptr, null)));
    const past = [_]i32{4};
    try std.testing.expectEqual(Status.out_of_range, tools.tpz_split_part(split, &past, 1, &to_split, &err, err.len));
    tools.tpz_split_close(split);

    try std.testing.expectEqual(Status.ok, tools.tpz_split_open(&bytesSource(merged), &split, &err, err.len));
    defer tools.tpz_split_close(split);
    for ([_][]const i32{ &split_idx, &.{3} }) |part| {
        var split_mem: Dest = .{};
        try std.testing.expectEqual(Status.ok, tools.tpz_split_part(split, part.ptr, @intCast(part.len), &split_mem, &err, err.len));
        defer capi.tpz_free(split_mem.data);
        try std.testing.expectEqual(@as(i32, @intCast(part.len)), try sourcePageCount(&bytesSource(split_mem.data.?[0..split_mem.len])));
    }
    var none: ?*Split = null;
    try std.testing.expectEqual(Status.open_failed, tools.tpz_split_open(&bytesSource("junk"), &none, &err, err.len));
    try std.testing.expect(none == null);

    var nup_out: Dest = .{};
    const nup_opts: RewriteExOptions = .{ .has_n_up = true, .n_up_per_sheet = 2, .n_up_borders = true };
    try std.testing.expectEqual(Status.ok, tools.tpz_rewrite_ex(&bytesSource(b1), &nup_out, &nup_opts, &err, err.len));
    defer capi.tpz_free(nup_out.data);
    try std.testing.expectEqual(@as(i32, 1), try sourcePageCount(&bytesSource(nup_out.data.?[0..nup_out.len])));

    const cut_opts: RewriteExOptions = .{ .has_cut = true, .cut_cols = 2, .cut_rows = 2 };
    var to_rw: Dest = .{ .path = rw_path.ptr };
    try std.testing.expectEqual(Status.ok, tools.tpz_rewrite_ex(&fileSource(p1.ptr, null), &to_rw, &cut_opts, &err, err.len));
    try std.testing.expectEqual(@as(i32, 8), try sourcePageCount(&fileSource(rw_path.ptr, null)));

    var poster_out: Dest = .{};
    const poster_opts: RewriteExOptions = .{ .has_poster = true, .poster_scale = 2.0, .poster_marks = true };
    try std.testing.expectEqual(Status.ok, tools.tpz_rewrite_ex(&bytesSource(b1), &poster_out, &poster_opts, &err, err.len));
    defer capi.tpz_free(poster_out.data);
    try std.testing.expect((try sourcePageCount(&bytesSource(poster_out.data.?[0..poster_out.len]))) >= 4);

    var mark_out: Dest = .{};
    const bates_opts: RewriteExOptions = .{
        .has_mark = true,
        .mark_text = "EX-",
        .is_bates = true,
        .bates_start = 1,
        .bates_digits = 4,
        .mark_placement = 7,
        .mark_size = 12,
        .mark_opacity = 0.8,
        .has_custom_compress = true,
        .garbage = 3,
    };
    try std.testing.expectEqual(Status.ok, tools.tpz_rewrite_ex(&bytesSource(b1), &mark_out, &bates_opts, &err, err.len));
    defer capi.tpz_free(mark_out.data);
    try std.testing.expect(mark_out.len > 0);

    var cmp: ?*Comparison = null;
    try std.testing.expectEqual(Status.ok, tools.tpz_compare_analyze(&fileSource(p1.ptr, null), &fileSource(p2.ptr, null), &cmp, &err, err.len));
    defer tools.tpz_comparison_free(cmp);
    var cmp_res: ?*CompareResult = null;
    try std.testing.expectEqual(Status.ok, tools.tpz_comparison_result(cmp, &cmp_res));
    defer capi.tpz_free(cmp_res);
    try std.testing.expect(cmp_res.?.replaced >= 1);
    try std.testing.expect(cmp_res.?.change_count >= 1);
    var to_report: Dest = .{ .path = report_path.ptr };
    try std.testing.expectEqual(Status.ok, tools.tpz_comparison_write_report(cmp, null, null, &to_report, &err, err.len));
    try std.testing.expectEqual(Status.invalid_argument, tools.tpz_comparison_write_report(cmp, null, null, null, &err, err.len));
    {
        var report: ?*Document = null;
        try std.testing.expectEqual(Status.ok, openFile(report_path.ptr, null, &report, null, 0));
        defer capi.tpz_close(report);
        var title: [256]u8 = undefined;
        try std.testing.expect(capi.tpz_metadata(report.?, "info:Title", &title, title.len));
        const t = std.mem.sliceTo(&title, 0);
        try std.testing.expect(std.mem.find(u8, t, "trapezist_capi_v1.pdf") != null);
        try std.testing.expect(std.mem.find(u8, t, "trapezist_capi_v2.pdf") != null);
    }

    var cmp_mem: ?*Comparison = null;
    try std.testing.expectEqual(Status.ok, tools.tpz_compare_analyze(&bytesSource(b1), &bytesSource(b2), &cmp_mem, &err, err.len));
    defer tools.tpz_comparison_free(cmp_mem);
    var cmp_mem_res: ?*CompareResult = null;
    try std.testing.expectEqual(Status.ok, tools.tpz_comparison_result(cmp_mem, &cmp_mem_res));
    defer capi.tpz_free(cmp_mem_res);
    try std.testing.expectEqual(cmp_res.?.replaced, cmp_mem_res.?.replaced);

    var rep_mem: Dest = .{};
    try std.testing.expectEqual(Status.ok, tools.tpz_comparison_write_report(cmp_mem, "v1.pdf", "v2.pdf", &rep_mem, &err, err.len));
    defer capi.tpz_free(rep_mem.data);
    try std.testing.expect(rep_mem.len > 0);
    var rep_again: Dest = .{};
    try std.testing.expectEqual(Status.ok, tools.tpz_comparison_write_report(cmp_mem, "v1.pdf", "v2.pdf", &rep_again, &err, err.len));
    defer capi.tpz_free(rep_again.data);
    try std.testing.expect(rep_again.len > 0);

    var doc: ?*Document = null;
    try std.testing.expectEqual(Status.ok, openFile(p1.ptr, null, &doc, null, 0));
    defer capi.tpz_close(doc);
    const d = doc.?;

    var to_txt: Dest = .{ .path = txt_path.ptr };
    try std.testing.expectEqual(Status.ok, tools.tpz_export(d, 4, null, 0, 150, null, &to_txt));
    var exp_txt: Dest = .{};
    try std.testing.expectEqual(Status.ok, tools.tpz_export(d, 4, null, 0, 150, null, &exp_txt));
    defer capi.tpz_free(exp_txt.data);
    try std.testing.expect(std.mem.find(u8, exp_txt.data.?[0..exp_txt.len], "original") != null);

    const p0 = [_]i32{0};
    var exp_png: Dest = .{};
    try std.testing.expectEqual(Status.ok, tools.tpz_export(d, 1, &p0, 1, 72, null, &exp_png));
    defer capi.tpz_free(exp_png.data);
    try std.testing.expectEqualSlices(u8, "\x89PNG\r\n\x1a\n", exp_png.data.?[0..8]);

    var exp_svg: Dest = .{};
    try std.testing.expectEqual(Status.ok, tools.tpz_export(d, 2, &p0, 1, 72, null, &exp_svg));
    defer capi.tpz_free(exp_svg.data);
    try std.testing.expect(std.mem.find(u8, exp_svg.data.?[0..exp_svg.len], "<svg") != null);

    var tb: ?*TextBlock = null;
    try std.testing.expectEqual(Status.ok, text_edit.tpz_text_block_at(d, 0, 90, 88, &tb));
    try std.testing.expect(tb != null);
    try std.testing.expect(std.mem.find(u8, std.mem.span(tb.?.text), "original") != null);
    try std.testing.expect(!tb.?.wrapped);
    try std.testing.expectEqual(Status.ok, text_edit.tpz_replace_text(d, 0, &tb.?.band, "Hello edited world", tb.?.origin_x, tb.?.origin_y, null, -1, 0, null, 0, tb.?.recognized, null));
    capi.tpz_free(tb);

    var matches: ?[*]SearchMatch = null;
    var match_n: i32 = 0;
    try std.testing.expectEqual(Status.ok, read.tpz_search_page(d, 0, "edited", 0, &matches, &match_n));
    defer capi.tpz_free(matches);
    try std.testing.expectEqual(@as(i32, 1), match_n);
}
