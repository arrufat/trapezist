//! Page manipulation (delete, move, rotate, crop, insert, extract) and page numbering C API exports.

const std = @import("std");
const common = @import("common.zig");
const Document = common.Document;
const Status = common.Status;
const BlockBuilder = common.BlockBuilder;
const allocator = common.allocator;

pub const PageNumbering = extern struct {
    first_page: i32,
    style: i32,
    prefix: [*:0]const u8,
    start: i32,
};

const number_styles = [_]Document.NumberStyle{
    .decimal,
    .roman_upper,
    .roman_lower,
    .letters_upper,
    .letters_lower,
    .none,
};

pub fn numberStyleToInt(style: Document.NumberStyle) i32 {
    return @intCast(std.mem.findScalar(Document.NumberStyle, &number_styles, style) orelse 5);
}

pub export fn tpz_delete_pages(doc: *Document, pages: ?[*]const i32, count: i32) Status {
    const list = common.pageList(doc, pages, count) catch |e| return common.status(e);
    defer allocator.free(list);
    if (list.len == doc.pageCount()) return .invalid_argument;
    doc.deletePages(list) catch |e| return common.editFailed(e);
    return .ok;
}

pub export fn tpz_move_pages(doc: *Document, pages: ?[*]const i32, count: i32, before: i32) Status {
    const list = common.pageList(doc, pages, count) catch |e| return common.status(e);
    defer allocator.free(list);
    if (before < 0 or before > doc.pageCount()) return .out_of_range;
    doc.movePages(list, @intCast(before)) catch |e| return common.editFailed(e);
    return .ok;
}

pub export fn tpz_rotate_pages(doc: *Document, pages: ?[*]const i32, count: i32, degrees: i32) Status {
    const list = common.pageList(doc, pages, count) catch |e| return common.status(e);
    defer allocator.free(list);
    if (@mod(degrees, 90) != 0) return .invalid_argument;
    doc.rotatePages(list, degrees) catch |e| return common.editFailed(e);
    return .ok;
}

pub export fn tpz_crop_pages(doc: *Document, pages: ?[*]const i32, count: i32, margin: f32, to_content: bool, same_size: bool) Status {
    const list = common.pageList(doc, pages, count) catch |e| return common.status(e);
    defer allocator.free(list);
    if (!(margin >= 0)) return .invalid_argument;
    doc.cropPages(list, .{ .margin = margin, .same_size = same_size, .full = !to_content }) catch |e| return common.editFailed(e);
    return .ok;
}

pub export fn tpz_cropped_pages(doc: *Document, out: *?[*]bool) Status {
    out.* = null;
    const cropped = doc.croppedPages(allocator) catch |e| return common.failed(e, .read_failed);
    out.* = if (cropped.len > 0) cropped.ptr else null;
    return .ok;
}

pub export fn tpz_insert_file(doc: *Document, at: i32, path: [*:0]const u8, inserted: *i32) Status {
    inserted.* = 0;
    if (at < 0 or at > doc.pageCount()) return .out_of_range;
    const n = doc.insertFiles(@intCast(at), &.{path}) catch |e| return common.editFailed(e);
    inserted.* = @intCast(n);
    return .ok;
}

pub export fn tpz_insert_memory(doc: *Document, at: i32, data: [*]const u8, len: usize, inserted: *i32) Status {
    inserted.* = 0;
    if (at < 0 or at > doc.pageCount()) return .out_of_range;
    if (len == 0) return .invalid_argument;
    const n = doc.insertData(@intCast(at), data[0..len]) catch |e| return common.editFailed(e);
    inserted.* = @intCast(n);
    return .ok;
}

pub export fn tpz_extract_pages(doc: *Document, pages: ?[*]const i32, count: i32, path: [*:0]const u8) Status {
    const list = common.pageList(doc, pages, count) catch |e| return common.status(e);
    defer allocator.free(list);
    doc.extractPages(list, std.mem.span(path)) catch |e| return common.failed(e, .save_failed);
    return .ok;
}

pub export fn tpz_extract_pages_memory(doc: *Document, pages: ?[*]const i32, count: i32, out: *?[*]u8, len: *usize) Status {
    out.* = null;
    len.* = 0;
    const list = common.pageList(doc, pages, count) catch |e| return common.status(e);
    defer allocator.free(list);
    const bytes = doc.extractPagesToMemory(list) catch |e| return common.failed(e, .save_failed);
    common.setBytesOut(bytes, out, len);
    return .ok;
}

pub export fn tpz_insert_blank_page(doc: *Document, at: i32, width: f32, height: f32) Status {
    if (at < 0 or at > doc.pageCount()) return .out_of_range;
    if (!(width > 0 and height > 0)) return .invalid_argument;
    doc.insertBlankPage(@intCast(at), .{ .width = width, .height = height }) catch |e| return common.editFailed(e);
    return .ok;
}

pub export fn tpz_page_numbering(doc: *Document, page: i32, out: *?*PageNumbering) Status {
    out.* = null;
    const i = common.pageIndex(doc, page) orelse return .out_of_range;
    const n = doc.pageNumbering(allocator, i) orelse return .ok;
    defer n.deinit(allocator);
    var builder: BlockBuilder(PageNumbering) = .{};
    builder.addStr(n.prefix);
    var block = builder.build(1) orelse return .out_of_memory;
    block.items[0] = .{
        .first_page = @intCast(n.first_page),
        .style = numberStyleToInt(n.style),
        .prefix = block.string(n.prefix),
        .start = @intCast(n.start),
    };
    out.* = &block.items[0];
    return .ok;
}

pub export fn tpz_set_page_numbering(doc: *Document, page: i32, style: i32, prefix: ?[*:0]const u8, start: i32) Status {
    const i = common.pageIndex(doc, page) orelse return .out_of_range;
    if (style < 0 or style >= number_styles.len) return .invalid_argument;
    if (start < 1) return .invalid_argument;
    const p: [:0]const u8 = if (prefix) |t| std.mem.span(t) else "";
    doc.setPageNumbering(i, number_styles[@intCast(style)], p, @intCast(start)) catch |e| return common.editFailed(e);
    return .ok;
}

pub export fn tpz_remove_page_numbering(doc: *Document, page: i32) Status {
    const i = common.pageIndex(doc, page) orelse return .out_of_range;
    doc.removePageNumbering(i) catch |e| return common.editFailed(e);
    return .ok;
}
