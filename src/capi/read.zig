//! Document navigation, search, text selection, layers, tables, images, fonts, attachments, and signatures C API exports.

const std = @import("std");
const core = @import("core");
const common = @import("common.zig");
const Document = common.Document;
const mupdf = common.mupdf;
const Status = common.Status;
const StatusError = common.StatusError;
const Rect = common.Rect;
const Point = common.Point;
const BlockBuilder = common.BlockBuilder;
const allocator = common.allocator;
const bookmarks = core.bookmarks;

pub const OutlineItem = extern struct {
    title: [*:0]const u8,
    page: i32,
    y: f32,
    depth: i32,
};

pub const Link = extern struct {
    x0: f32,
    y0: f32,
    x1: f32,
    y1: f32,
    page: i32,
    y: f32,
    uri: ?[*:0]const u8,
};

const SearchFlags = packed struct(u32) {
    case_sensitive: bool = false,
    whole_words: bool = false,
    ignore_accents: bool = false,
    regex: bool = false,
    _: u28 = 0,
};

pub const SearchMatch = extern struct {
    rects: [*]const Rect,
    rect_count: i32,
    context: ?[*:0]const u8,
    match_start: i32,
    match_len: i32,
};

pub const Layer = extern struct {
    text: [*:0]const u8,
    depth: i32,
    kind: i32,
    shown: bool,
    locked: bool,
};

pub const FontInfo = extern struct {
    name: [*:0]const u8,
    type: [*:0]const u8,
    embedded: bool,
    subset: bool,
};

pub const Attachment = extern struct {
    size: i64,
    name: [*:0]const u8,
    page: i32,
    index_or_obj_num: i32,
};

pub const SignatureVerdict = enum(i32) { unchecked, broken, revoked, trusted, untrusted, self_signed, expired, not_yet_valid, invalid };
pub const SignatureSeverity = enum(i32) { none, good, warning, bad };
pub const SignatureTimestamp = enum(i32) { none, holds, untrusted };
pub const SignatureRevocation = enum(i32) { none, revoked_after, stored, good, unknown, unchecked };
pub const SignatureChange = enum(i32) { none, unchanged, changed };

pub const Signature = extern struct {
    date: i64,
    timestamp_time: i64,
    revoked_at: i64,
    signer: [*:0]const u8,
    issuer: [*:0]const u8,
    reason: [*:0]const u8,
    location: [*:0]const u8,
    timestamp_server: [*:0]const u8,
    page: i32,
    obj_num: i32,
    verdict: SignatureVerdict,
    severity: SignatureSeverity,
    timestamp: SignatureTimestamp,
    revocation: SignatureRevocation,
    changed: SignatureChange,
    removable: bool,
};

pub export fn tpz_outline(doc: *Document, out: *?[*]OutlineItem, count: *i32) Status {
    out.* = null;
    count.* = 0;
    const items = doc.getOutline();
    if (items.len == 0) return .ok;
    var builder: BlockBuilder(OutlineItem) = .{};
    for (items) |item| builder.addStr(item.title);
    var block = builder.build(items.len) orelse return .out_of_memory;
    for (items, block.items) |item, *dst| dst.* = .{
        .title = block.string(item.title),
        .page = if (item.page) |p| @intCast(p) else -1,
        .y = item.y_pt,
        .depth = @intCast(item.depth),
    };
    out.* = block.items.ptr;
    count.* = @intCast(items.len);
    return .ok;
}

fn bookmarkEdit(edit: i32, title: ?[*:0]const u8) ?bookmarks.Edit {
    return switch (edit) {
        0 => .move_up,
        1 => .move_down,
        2 => .indent,
        3 => .outdent,
        4 => .remove,
        5 => .{ .rename = std.mem.span(title orelse return null) },
        else => null,
    };
}

pub export fn tpz_add_bookmark(doc: *Document, title: [*:0]const u8, page: i32, y: f32, index: *i32) Status {
    index.* = -1;
    const p = common.pageIndex(doc, page) orelse return .out_of_range;
    index.* = @intCast(doc.addBookmark(std.mem.span(title), p, y) catch |e| return common.editFailed(e));
    return .ok;
}

pub export fn tpz_can_edit_bookmark(doc: *Document, index: i32, edit: i32) bool {
    if (!doc.isPdf() or index < 0) return false;
    const e = bookmarkEdit(edit, "") orelse return false;
    return bookmarks.can(doc.getOutline(), @intCast(index), e);
}

pub export fn tpz_edit_bookmark(doc: *Document, index: i32, edit: i32, title: ?[*:0]const u8, at: *i32) Status {
    at.* = -1;
    if (index < 0) return .invalid_argument;
    const e = bookmarkEdit(edit, title) orelse return .invalid_argument;
    const after = (doc.editBookmark(@intCast(index), e) catch |err| return common.editFailed(err)) orelse return .invalid_argument;
    at.* = @intCast(after);
    return .ok;
}

pub export fn tpz_page_labels(doc: *Document, out: *?[*]?[*:0]const u8, count: *i32) Status {
    out.* = null;
    count.* = 0;
    if (!doc.hasPageLabels()) return .ok;
    const n = doc.pageCount();
    var builder: BlockBuilder(?[*:0]const u8) = .{};
    for (0..n) |i| builder.addOptStr(doc.pageLabel(i));
    var block = builder.build(n) orelse return .out_of_memory;
    for (block.items, 0..) |*dst, i| dst.* = block.optString(doc.pageLabel(i));
    out.* = block.items.ptr;
    count.* = @intCast(n);
    return .ok;
}

pub export fn tpz_page_links(doc: *Document, page: i32, out: *?[*]Link, count: *i32) Status {
    out.* = null;
    count.* = 0;
    const i = common.pageIndex(doc, page) orelse return .out_of_range;
    const links = doc.getPageLinks(i);
    if (links.len == 0) return .ok;
    var builder: BlockBuilder(Link) = .{};
    for (links) |l| switch (l.target) {
        .external => |uri| builder.addStr(uri),
        .internal => {},
    };
    var block = builder.build(links.len) orelse return .out_of_memory;
    for (links, block.items) |l, *dst| {
        dst.* = .{ .x0 = l.rect.x0, .y0 = l.rect.y0, .x1 = l.rect.x1, .y1 = l.rect.y1, .page = -1, .y = 0, .uri = null };
        switch (l.target) {
            .internal => |t| {
                dst.page = @intCast(t.page);
                dst.y = t.y_pt;
            },
            .external => |uri| dst.uri = block.string(uri),
        }
    }
    out.* = block.items.ptr;
    count.* = @intCast(links.len);
    return .ok;
}

pub const Search = struct { needle: [:0]u8, options: Document.SearchOptions };

pub fn searchNeedle(doc: *Document, query: ?[*:0]const u8, flags: u32) StatusError!?Search {
    const q = std.mem.span(query orelse return error.InvalidArgument);
    const f: SearchFlags = @bitCast(flags);
    if (f._ != 0) return error.InvalidArgument;
    const options: Document.SearchOptions = .{
        .case_sensitive = f.case_sensitive,
        .whole_words = f.whole_words,
        .ignore_accents = f.ignore_accents,
        .regex = f.regex,
    };
    if (q.len == 0) return null;
    const needle = try options.needle(allocator, q);
    if (options.usesRegex() and !doc.searchNeedleValid(needle, options)) {
        allocator.free(needle);
        return error.InvalidArgument;
    }
    return .{ .needle = needle, .options = options };
}

pub export fn tpz_count_matches(doc: *Document, query: ?[*:0]const u8, flags: u32, pages: ?[*]const i32, n: i32, counts: ?[*]i32) Status {
    if (n < 0) return .invalid_argument;
    if (n == 0) return .ok;
    const list = (pages orelse return .invalid_argument)[0..@intCast(n)];
    const out = (counts orelse return .invalid_argument)[0..@intCast(n)];
    @memset(out, 0);
    for (list) |page| _ = common.pageIndex(doc, page) orelse return .out_of_range;
    const search = (searchNeedle(doc, query, flags) catch |e| return common.status(e)) orelse return .ok;
    defer allocator.free(search.needle);

    var found: std.ArrayList(Document.SearchMatch) = .empty;
    defer found.deinit(allocator);
    for (list, out) |page, *count| {
        defer {
            for (found.items) |m| m.deinit(allocator);
            found.clearRetainingCapacity();
        }
        doc.searchPage(allocator, @intCast(page), search.needle, search.options, &found) catch |e| switch (e) {
            error.OutOfMemory => return .out_of_memory,
            else => continue,
        };
        count.* = @intCast(found.items.len);
    }
    return .ok;
}

pub export fn tpz_search_page(doc: *Document, page: i32, query: ?[*:0]const u8, flags: u32, out: *?[*]SearchMatch, count: *i32) Status {
    out.* = null;
    count.* = 0;
    const i = common.pageIndex(doc, page) orelse return .out_of_range;
    const search = (searchNeedle(doc, query, flags) catch |e| return common.status(e)) orelse return .ok;
    defer allocator.free(search.needle);

    var found: std.ArrayList(Document.SearchMatch) = .empty;
    defer {
        for (found.items) |m| m.deinit(allocator);
        found.deinit(allocator);
    }
    doc.searchPage(allocator, i, search.needle, search.options, &found) catch |e| switch (e) {
        error.OutOfMemory => return .out_of_memory,
        else => return .read_failed,
    };
    if (found.items.len == 0) return .ok;

    var rects: usize = 0;
    var builder: BlockBuilder(SearchMatch) = .{};
    for (found.items) |m| {
        rects += 1 + m.more.len;
        builder.addOptStr(m.context);
    }
    builder.addArray(Rect, rects);
    var block = builder.build(found.items.len) orelse return .out_of_memory;
    const all = block.take(Rect, rects);
    var next: usize = 0;
    for (found.items, block.items) |m, *dst| {
        const mine = all[next .. next + 1 + m.more.len];
        next += mine.len;
        mine[0] = m.rect;
        @memcpy(mine[1..], m.more);
        dst.* = .{
            .rects = mine.ptr,
            .rect_count = @intCast(mine.len),
            .context = block.optString(m.context),
            .match_start = @intCast(m.match_start),
            .match_len = @intCast(m.match_len),
        };
    }
    out.* = block.items.ptr;
    count.* = @intCast(found.items.len);
    return .ok;
}

pub export fn tpz_text_at(doc: *Document, page: i32, x: f32, y: f32) bool {
    const i = common.pageIndex(doc, page) orelse return false;
    return doc.textAt(i, x, y);
}

comptime {
    std.debug.assert(@backingInt(mupdf.SelectMode.chars) == 0);
    std.debug.assert(@backingInt(mupdf.SelectMode.words) == 1);
    std.debug.assert(@backingInt(mupdf.SelectMode.lines) == 2);
}

pub export fn tpz_snap_selection(doc: *Document, page: i32, ax: *f32, ay: *f32, bx: *f32, by: *f32, mode: c_int) Status {
    const i = common.pageIndex(doc, page) orelse return .out_of_range;
    const m = std.enums.fromInt(mupdf.SelectMode, mode) orelse return .invalid_argument;
    var a: Point = .{ .x = ax.*, .y = ay.* };
    var b: Point = .{ .x = bx.*, .y = by.* };
    doc.snapSelection(i, &a, &b, m);
    ax.* = a.x;
    ay.* = a.y;
    bx.* = b.x;
    by.* = b.y;
    return .ok;
}

pub export fn tpz_selection_rects(doc: *Document, page: i32, ax: f32, ay: f32, bx: f32, by: f32, out: *?[*]Rect, count: *i32) Status {
    out.* = null;
    count.* = 0;
    const i = common.pageIndex(doc, page) orelse return .out_of_range;
    const rects = doc.highlightSelection(allocator, i, ax, ay, bx, by, .flow) catch return .out_of_memory;
    if (rects.len == 0) {
        allocator.free(rects);
        return .ok;
    }
    out.* = rects.ptr;
    count.* = @intCast(rects.len);
    return .ok;
}

pub export fn tpz_selection_text(doc: *Document, page: i32, ax: f32, ay: f32, bx: f32, by: f32, out: *?[*:0]u8) Status {
    out.* = null;
    const i = common.pageIndex(doc, page) orelse return .out_of_range;
    const text = (doc.copySelection(allocator, i, ax, ay, bx, by, .flow) catch return .out_of_memory) orelse return .ok;
    defer allocator.free(text);
    out.* = common.dupeCString(text) orelse return .out_of_memory;
    return .ok;
}

pub export fn tpz_words_from(doc: *Document, page: i32, y: f32, out: *?[*:0]u8) Status {
    out.* = null;
    const i = common.pageIndex(doc, page) orelse return .out_of_range;
    const words = doc.wordsFrom(allocator, i, y) orelse return .ok;
    defer allocator.free(words);
    out.* = common.dupeCString(words) orelse return .out_of_memory;
    return .ok;
}

pub export fn tpz_find_near(doc: *Document, words: ?[*:0]const u8, near: i32, page: *i32, y: *f32) Status {
    page.* = -1;
    y.* = 0;
    const w = std.mem.span(words orelse return .invalid_argument);
    const n = common.pageIndex(doc, near) orelse return .out_of_range;
    const found = doc.findNear(allocator, w, n) orelse return .ok;
    page.* = @intCast(found.page_index);
    y.* = found.rect.y0;
    return .ok;
}

pub export fn tpz_layers(doc: *Document, out: *?[*]Layer, count: *i32) Status {
    out.* = null;
    count.* = 0;
    if (!doc.isPdf()) return .ok;
    const items = doc.layers(allocator) catch |e| return if (e == error.OutOfMemory) .out_of_memory else .read_failed;
    defer Document.freeLayers(allocator, items);
    if (items.len == 0) return .ok;
    var builder: BlockBuilder(Layer) = .{};
    for (items) |item| builder.addStr(item.text);
    var block = builder.build(items.len) orelse return .out_of_memory;
    for (items, block.items) |item, *dst| dst.* = .{
        .text = block.string(item.text),
        .depth = @intCast(item.depth),
        .kind = @backingInt(item.kind),
        .shown = item.shown,
        .locked = item.locked,
    };
    out.* = block.items.ptr;
    count.* = @intCast(items.len);
    return .ok;
}

pub export fn tpz_toggle_layer(doc: *Document, index: i32) Status {
    if (index < 0) return .out_of_range;
    doc.toggleLayer(@intCast(index)) catch |e| return common.editFailed(e);
    return .ok;
}

pub export fn tpz_table_at(doc: *Document, page: i32, x: f32, y: f32, csv: bool, out: *?[*:0]u8) Status {
    out.* = null;
    const i = common.pageIndex(doc, page) orelse return .out_of_range;
    const tables = doc.tablesOn(allocator, i) catch return .out_of_memory;
    defer Document.Table.freeAll(allocator, tables);
    for (tables) |t| {
        if (t.tight or !t.contains(x, y)) continue;
        const formatted = (if (csv) t.csv(allocator) else t.tsv(allocator)) catch return .out_of_memory;
        defer allocator.free(formatted);
        out.* = common.dupeCString(formatted) orelse return .out_of_memory;
        return .ok;
    }
    return .ok;
}

pub export fn tpz_image_at(doc: *Document, page: i32, x: f32, y: f32) bool {
    const i = common.pageIndex(doc, page) orelse return false;
    return doc.imageAt(i, x, y);
}

pub export fn tpz_extract_image(doc: *Document, page: i32, x: f32, y: f32, out: *?[*]u8, len: *usize, is_jpeg: *bool) Status {
    out.* = null;
    len.* = 0;
    is_jpeg.* = false;
    const i = common.pageIndex(doc, page) orelse return .out_of_range;
    const img = doc.extractImage(allocator, i, x, y) catch |e| switch (e) {
        error.NoImage => return .ok,
        error.OutOfMemory => return .out_of_memory,
    };
    is_jpeg.* = img.format == .jpeg;
    common.setBytesOut(img.bytes, out, len);
    return .ok;
}

pub export fn tpz_fonts(doc: *Document, out: *?[*]FontInfo, count: *i32) Status {
    out.* = null;
    count.* = 0;
    if (!doc.isPdf()) return .ok;
    const list = doc.fonts(allocator) catch |e| return common.failed(e, .read_failed);
    defer allocator.free(list);
    if (list.len == 0) return .ok;
    var builder: BlockBuilder(FontInfo) = .{};
    for (list) |f| {
        builder.addStr(std.mem.sliceTo(&f.name, 0));
        builder.addStr(std.mem.sliceTo(&f.type, 0));
    }
    var block = builder.build(list.len) orelse return .out_of_memory;
    for (list, block.items) |f, *dst| dst.* = .{
        .name = block.string(std.mem.sliceTo(&f.name, 0)),
        .type = block.string(std.mem.sliceTo(&f.type, 0)),
        .embedded = f.embedded != 0,
        .subset = f.subset != 0,
    };
    out.* = block.items.ptr;
    count.* = @intCast(list.len);
    return .ok;
}

pub export fn tpz_attachments(doc: *Document, out: *?[*]Attachment, count: *i32) Status {
    out.* = null;
    count.* = 0;
    if (!doc.isPdf()) return .ok;
    const list = doc.attachments(allocator) catch |e| return common.failed(e, .read_failed);
    defer Document.freeAttachments(allocator, list);
    if (list.len == 0) return .ok;
    var builder: BlockBuilder(Attachment) = .{};
    for (list) |a| builder.addStr(a.name);
    var block = builder.build(list.len) orelse return .out_of_memory;
    for (list, block.items) |a, *dst| {
        const page: i32, const idx_or_obj: i32 = switch (a.place) {
            .document => |idx| .{ -1, @intCast(idx) },
            .annot => |ref| .{ @intCast(ref.page_index), ref.obj_num },
        };
        dst.* = .{
            .size = if (a.size) |sz| @intCast(sz) else -1,
            .name = block.string(a.name),
            .page = page,
            .index_or_obj_num = idx_or_obj,
        };
    }
    out.* = block.items.ptr;
    count.* = @intCast(list.len);
    return .ok;
}

fn attachmentPlace(doc: *const Document, page: i32, index_or_obj_num: i32) ?Document.Attachment.Place {
    if (page == -1) {
        if (index_or_obj_num < 0) return null;
        return .{ .document = @intCast(index_or_obj_num) };
    }
    const p = common.pageIndex(doc, page) orelse return null;
    if (index_or_obj_num <= 0) return null;
    return .{ .annot = .{ .page_index = p, .obj_num = index_or_obj_num } };
}

pub export fn tpz_attachment_data(doc: *Document, page: i32, index_or_obj_num: i32, out: *?[*]u8, len: *usize) Status {
    out.* = null;
    len.* = 0;
    const place = attachmentPlace(doc, page, index_or_obj_num) orelse return .invalid_argument;
    const data = doc.attachmentData(allocator, place) catch |e| return common.failed(e, .read_failed);
    common.setBytesOut(data, out, len);
    return .ok;
}

pub export fn tpz_add_attachment(doc: *Document, name: ?[*:0]const u8, data: ?[*]const u8, len: usize) Status {
    const n = std.mem.span(name orelse return .invalid_argument);
    if (n.len == 0) return .invalid_argument;
    const slice: []const u8 = if (len == 0) &.{} else (data orelse return .invalid_argument)[0..len];
    doc.addAttachment(n, null, slice) catch |e| return common.editFailed(e);
    return .ok;
}

pub export fn tpz_add_attachment_icon(doc: *Document, page: i32, x: f32, y: f32, name: ?[*:0]const u8, data: ?[*]const u8, len: usize, id: *i32) Status {
    id.* = 0;
    const i = common.pageIndex(doc, page) orelse return .out_of_range;
    const n = std.mem.span(name orelse return .invalid_argument);
    if (n.len == 0) return .invalid_argument;
    const slice: []const u8 = if (len == 0) &.{} else (data orelse return .invalid_argument)[0..len];
    id.* = doc.addAttachmentIcon(i, x, y, n, null, slice) catch |e| return common.editFailed(e);
    return .ok;
}

pub export fn tpz_remove_attachment(doc: *Document, page: i32, index_or_obj_num: i32) Status {
    const place = attachmentPlace(doc, page, index_or_obj_num) orelse return .invalid_argument;
    doc.removeAttachment(place) catch |e| return common.editFailed(e);
    return .ok;
}

pub export fn tpz_signatures(doc: *Document, out: *?[*]Signature, count: *i32) Status {
    out.* = null;
    count.* = 0;
    if (!doc.isPdf()) return .ok;
    const list = doc.signatures(allocator) catch |e| return common.failed(e, .read_failed);
    defer Document.freeSignatures(allocator, list);
    return signatureBlock(list, out, count);
}

pub export fn tpz_list_signatures(doc: *Document, out: *?[*]Signature, count: *i32) Status {
    out.* = null;
    count.* = 0;
    if (!doc.isPdf()) return .ok;
    const list = doc.listSignatures(allocator) catch |e| return common.failed(e, .read_failed);
    defer Document.freeSignatures(allocator, list);
    return signatureBlock(list, out, count);
}

pub export fn tpz_check_signatures(path: ?[*:0]const u8, password: ?[*:0]const u8, out: *?[*]Signature, count: *i32) Status {
    out.* = null;
    count.* = 0;
    const p = std.mem.span(path orelse return .invalid_argument);
    const pw = common.optSpan(password);
    const list = Document.offlineCheckedSignaturesOf(allocator, common.io(), p, pw) catch |e| return common.failed(e, .read_failed);
    defer Document.freeSignatures(allocator, list);
    return signatureBlock(list, out, count);
}

pub fn signatureStrings(s: Document.Signature) [5][]const u8 {
    const ch = s.check;
    return .{
        s.signerName() orelse "",
        if (ch) |c| if (c.signer) |i| i.issuer else "" else "",
        s.reason orelse "",
        s.location orelse "",
        if (ch) |c| if (c.timestamp) |t| t.server else "" else "",
    };
}

fn signatureBlock(list: []const Document.Signature, out: *?[*]Signature, count: *i32) Status {
    if (list.len == 0) return .ok;
    var builder: BlockBuilder(Signature) = .{};
    for (list) |s| for (signatureStrings(s)) |t| builder.addStr(t);
    var block = builder.build(list.len) orelse return .out_of_memory;
    for (list, block.items) |s, *dst| {
        const strs = signatureStrings(s);
        const ch = s.check;
        const stamp = if (ch) |c| c.timestamp else null;
        dst.* = .{
            .date = s.date orelse 0,
            .timestamp_time = if (stamp) |t| t.time else 0,
            .revoked_at = if (ch) |c| c.revocation.revoked_at orelse 0 else 0,
            .signer = block.string(strs[0]),
            .issuer = block.string(strs[1]),
            .reason = block.string(strs[2]),
            .location = block.string(strs[3]),
            .timestamp_server = block.string(strs[4]),
            .page = if (s.page) |p| @intCast(p) else -1,
            .obj_num = s.widget orelse 0,
            .verdict = common.sameTag(SignatureVerdict, s.verdict()),
            .severity = common.sameTag(SignatureSeverity, s.severity()),
            .timestamp = if (stamp) |t| (if (t.holds) .holds else .untrusted) else .none,
            .revocation = if (s.revocationNote()) |n| common.sameTag(SignatureRevocation, n) else .none,
            .changed = if (s.changeNote()) |c| (if (c) .changed else .unchanged) else .none,
            .removable = s.removable,
        };
    }
    out.* = block.items.ptr;
    count.* = @intCast(list.len);
    return .ok;
}
