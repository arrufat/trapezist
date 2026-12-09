//! Tables read from a page's structured text, as MuPDF's table hunting marks them: a
//! Table structure of TR rows of TD or TH cells, empty cells included

const std = @import("std");
const Allocator = std.mem.Allocator;
const mc = @import("mupdf_c");
const geometry = @import("../geometry.zig");

pub const Table = struct {
    rows: usize,
    cols: usize,
    /// Row after row, `cols` to a row; a cell's lines joined by spaces
    cells: [][:0]u8,
    /// On the page as shown, in points
    bounds: geometry.RectPt,
    /// Text in neighbouring cells of a row closer than half a line: words of prose split at
    /// a space rather than columns
    tight: bool = false,

    pub fn deinit(self: Table, allocator: Allocator) void {
        for (self.cells) |text| allocator.free(text);
        allocator.free(self.cells);
    }

    pub fn freeAll(allocator: Allocator, tables: []const Table) void {
        for (tables) |t| t.deinit(allocator);
        allocator.free(tables);
    }

    pub fn cell(self: Table, row: usize, col: usize) []const u8 {
        return self.cells[row * self.cols + col];
    }

    pub fn contains(self: Table, x: f32, y: f32) bool {
        const b = self.bounds;
        return x >= b.x0 and x <= b.x1 and y >= b.y0 and y <= b.y1;
    }

    /// As CSV (RFC 4180): commas between cells, quoted when they hold a comma, quote or
    /// line break, lines ending in CRLF
    pub fn csv(self: Table, allocator: Allocator) Allocator.Error![:0]u8 {
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        const w = &out.writer;
        for (0..self.rows) |r| {
            for (0..self.cols) |col| {
                if (col > 0) w.writeByte(',') catch return error.OutOfMemory;
                const text = self.cell(r, col);
                if (std.mem.findAny(u8, text, ",\"\r\n") == null) {
                    w.writeAll(text) catch return error.OutOfMemory;
                    continue;
                }
                w.writeByte('"') catch return error.OutOfMemory;
                for (text) |ch| {
                    if (ch == '"') w.writeByte('"') catch return error.OutOfMemory;
                    w.writeByte(ch) catch return error.OutOfMemory;
                }
                w.writeByte('"') catch return error.OutOfMemory;
            }
            w.writeAll("\r\n") catch return error.OutOfMemory;
        }
        return out.toOwnedSliceSentinel(0) catch error.OutOfMemory;
    }

    /// Tabs between cells and a line a row, as spreadsheets paste plain text; tabs and
    /// line breaks in cells become spaces
    pub fn tsv(self: Table, allocator: Allocator) Allocator.Error![:0]u8 {
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        const w = &out.writer;
        for (0..self.rows) |r| {
            for (0..self.cols) |col| {
                if (col > 0) w.writeByte('\t') catch return error.OutOfMemory;
                for (self.cell(r, col)) |ch| w.writeByte(switch (ch) {
                    '\t', '\r', '\n' => ' ',
                    else => ch,
                }) catch return error.OutOfMemory;
            }
            w.writeByte('\n') catch return error.OutOfMemory;
        }
        return out.toOwnedSliceSentinel(0) catch error.OutOfMemory;
    }

    /// An HTML table, which word processors and spreadsheets paste as one
    pub fn html(self: Table, allocator: Allocator) Allocator.Error![:0]u8 {
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        const w = &out.writer;
        w.writeAll("<meta charset=\"utf-8\"><table>\n") catch return error.OutOfMemory;
        for (0..self.rows) |r| {
            w.writeAll("<tr>") catch return error.OutOfMemory;
            for (0..self.cols) |col| {
                w.writeAll("<td>") catch return error.OutOfMemory;
                for (self.cell(r, col)) |ch| switch (ch) {
                    '<' => w.writeAll("&lt;"),
                    '>' => w.writeAll("&gt;"),
                    '&' => w.writeAll("&amp;"),
                    '"' => w.writeAll("&quot;"),
                    else => w.writeByte(ch),
                } catch return error.OutOfMemory;
                w.writeAll("</td>") catch return error.OutOfMemory;
            }
            w.writeAll("</tr>\n") catch return error.OutOfMemory;
        }
        w.writeAll("</table>\n") catch return error.OutOfMemory;
        return out.toOwnedSliceSentinel(0) catch error.OutOfMemory;
    }
};

fn structOf(block: *const mc.fz_stext_block) ?*mc.fz_stext_struct {
    return if (block.type == mc.FZ_STEXT_BLOCK_STRUCT) block.u.s.down else null;
}

/// Every table in `blocks`, from the top of the page down; caller frees with
/// `Table.freeAll`
pub fn collect(allocator: Allocator, blocks: ?*mc.fz_stext_block) Allocator.Error![]Table {
    var tables: std.ArrayList(Table) = .empty;
    errdefer {
        for (tables.items) |t| t.deinit(allocator);
        tables.deinit(allocator);
    }
    try findTables(allocator, blocks, &tables);
    return tables.toOwnedSlice(allocator);
}

fn findTables(allocator: Allocator, first: ?*mc.fz_stext_block, tables: *std.ArrayList(Table)) Allocator.Error!void {
    var block: ?*mc.fz_stext_block = first;
    while (block) |b| : (block = b.next) {
        const s = structOf(b) orelse continue;
        if (s.standard == mc.FZ_STRUCTURE_TABLE) {
            const table = try readTable(allocator, b, s);
            if (table.rows == 0 or table.cols == 0) {
                table.deinit(allocator);
                continue;
            }
            try tables.append(allocator, table);
        } else try findTables(allocator, s.first_block, tables);
    }
}

/// Cells, owned, by row
const Rows = std.ArrayList(std.ArrayList([:0]u8));

fn freeRows(allocator: Allocator, rows: *Rows) void {
    for (rows.items) |*row| {
        for (row.items) |t| allocator.free(t);
        row.deinit(allocator);
    }
    rows.deinit(allocator);
}

fn readTable(allocator: Allocator, block: *mc.fz_stext_block, s: *mc.fz_stext_struct) Allocator.Error!Table {
    var rows: Rows = .empty;
    defer freeRows(allocator, &rows);
    var tight = false;
    try readRows(allocator, s.first_block, &rows, &tight);
    var cols: usize = 0;
    for (rows.items) |row| cols = @max(cols, row.items.len);
    const cells = try allocator.alloc([:0]u8, rows.items.len * cols);
    var made: usize = 0;
    errdefer {
        for (cells[0..made]) |t| allocator.free(t);
        allocator.free(cells);
    }
    // Taken over from `rows`; short rows padded with empty cells
    for (rows.items) |*row| {
        for (0..cols) |col| {
            cells[made] = if (col < row.items.len) row.items[col] else try allocator.dupeSentinel(u8, "", 0);
            made += 1;
        }
        row.clearRetainingCapacity();
    }
    return .{ .rows = rows.items.len, .cols = cols, .cells = cells, .bounds = .{ .x0 = block.bbox.x0, .y0 = block.bbox.y0, .x1 = block.bbox.x1, .y1 = block.bbox.y1 }, .tight = tight };
}

/// TR rows, also inside THead, TBody and TFoot
fn readRows(allocator: Allocator, first: ?*mc.fz_stext_block, rows: *Rows, tight: *bool) Allocator.Error!void {
    var block: ?*mc.fz_stext_block = first;
    while (block) |b| : (block = b.next) {
        const s = structOf(b) orelse continue;
        switch (s.standard) {
            mc.FZ_STRUCTURE_TR => {
                try rows.append(allocator, .empty);
                const row = &rows.items[rows.items.len - 1];
                var left: ?Extent = null;
                var td: ?*mc.fz_stext_block = s.first_block;
                while (td) |cb| : (td = cb.next) {
                    const cs = structOf(cb) orelse continue;
                    if (cs.standard != mc.FZ_STRUCTURE_TD and cs.standard != mc.FZ_STRUCTURE_TH) continue;
                    if (textExtent(cs.first_block)) |right| {
                        if (left) |l| if (right.x0 - l.x1 < 0.5 * @max(l.height, right.height)) {
                            tight.* = true;
                        };
                        left = right;
                    }
                    const text = try cellText(allocator, cs.first_block);
                    row.append(allocator, text) catch |e| {
                        allocator.free(text);
                        return e;
                    };
                }
            },
            mc.FZ_STRUCTURE_THEAD, mc.FZ_STRUCTURE_TBODY, mc.FZ_STRUCTURE_TFOOT => try readRows(allocator, s.first_block, rows, tight),
            else => {},
        }
    }
}

const Extent = struct { x0: f32, x1: f32, height: f32 };

/// How far across a cell's text reaches, and its tallest line; null if it has none
fn textExtent(first: ?*mc.fz_stext_block) ?Extent {
    var out: ?Extent = null;
    var block: ?*mc.fz_stext_block = first;
    while (block) |b| : (block = b.next) {
        if (structOf(b)) |s| {
            if (textExtent(s.first_block)) |e| out = merge(out, e);
            continue;
        }
        if (b.type != mc.FZ_STEXT_BLOCK_TEXT) continue;
        var line: ?*mc.fz_stext_line = b.u.t.first_line;
        while (line) |l| : (line = l.next) {
            if (l.first_char == null) continue;
            out = merge(out, .{ .x0 = l.bbox.x0, .x1 = l.bbox.x1, .height = l.bbox.y1 - l.bbox.y0 });
        }
    }
    return out;
}

fn merge(a: ?Extent, b: Extent) Extent {
    const e = a orelse return b;
    return .{ .x0 = @min(e.x0, b.x0), .x1 = @max(e.x1, b.x1), .height = @max(e.height, b.height) };
}

/// The text in a cell's blocks, its lines joined by single spaces
fn cellText(allocator: Allocator, first: ?*mc.fz_stext_block) Allocator.Error![:0]u8 {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    try appendText(allocator, first, &out);
    const trimmed = std.mem.trim(u8, out.items, " ");
    return allocator.dupeSentinel(u8, trimmed, 0);
}

fn appendText(allocator: Allocator, first: ?*mc.fz_stext_block, out: *std.ArrayList(u8)) Allocator.Error!void {
    var block: ?*mc.fz_stext_block = first;
    while (block) |b| : (block = b.next) {
        if (structOf(b)) |s| {
            try appendText(allocator, s.first_block, out);
            continue;
        }
        if (b.type != mc.FZ_STEXT_BLOCK_TEXT) continue;
        var line: ?*mc.fz_stext_line = b.u.t.first_line;
        while (line) |l| : (line = l.next) {
            if (out.items.len > 0 and out.items[out.items.len - 1] != ' ') try out.append(allocator, ' ');
            var ch: ?*mc.fz_stext_char = l.first_char;
            while (ch) |chr| : (ch = chr.next) {
                var buf: [4]u8 = undefined;
                const cp: u21 = std.math.cast(u21, chr.c) orelse continue;
                const n = std.unicode.utf8Encode(cp, &buf) catch continue;
                // Runs of spaces as one
                if (n == 1 and buf[0] == ' ' and out.items.len > 0 and out.items[out.items.len - 1] == ' ') continue;
                try out.appendSlice(allocator, buf[0..n]);
            }
        }
    }
}
