//! The modification dates in a PDF's XMP metadata stream (`/Root /Metadata`)

const std = @import("std");
const Allocator = std.mem.Allocator;
const mc = @import("mupdf_c");
const mupdf = @import("../mupdf.zig");

const xap_ns = "http://ns.adobe.com/xap/1.0/";
/// Each with the colon after its prefix, in the order of the dates given to `updateDates`
const props = [_][]const u8{ ":ModifyDate", ":MetadataDate" };

/// Set `xmp:ModifyDate` to `modified` and `xmp:MetadataDate` to `now`, both seconds since
/// 1970, in `pdf`'s XMP stream when it has one. Requires an operation begun on `pdf`.
pub fn updateModDate(fz: *mc.fz_context, pdf: *mc.pdf_document, allocator: Allocator, modified: i64, now: i64) (mupdf.Error || Allocator.Error)!void {
    const trailer = try mupdf.call(fz, .pdf_trailer, .{pdf});
    const meta = try mupdf.getPath(fz, trailer, "Root/Metadata") orelse return;
    if (try mupdf.call(fz, .pdf_is_stream, .{meta}) == 0) return;

    const buf = try mupdf.call(fz, .pdf_load_stream, .{meta}) orelse return;
    defer mc.fz_drop_buffer(fz, buf);
    var raw: [*c]u8 = null;
    const len = mc.fz_buffer_storage(fz, buf, &raw);
    if (raw == null) return;

    var modified_buf: [20]u8 = undefined;
    var now_buf: [20]u8 = undefined;
    const updated = try updateDates(allocator, raw[0..len], .{ isoDate(modified, &modified_buf), isoDate(now, &now_buf) }) orelse return;
    defer allocator.free(updated);

    const new_buf = try mupdf.call(fz, .fz_new_buffer_from_copied_data, .{ updated.ptr, updated.len }) orelse return;
    defer mc.fz_drop_buffer(fz, new_buf);
    try mupdf.call(fz, .pdf_update_stream, .{ pdf, meta, new_buf, @as(c_int, 0) });
}

/// `seconds` since 1970 in ISO 8601, UTC: "YYYY-MM-DDTHH:MM:SSZ"
pub fn isoDate(seconds: i64, out: *[20]u8) []const u8 {
    const epoch: std.time.epoch.EpochSeconds = .{ .secs = @intCast(@max(seconds, 0)) };
    const year_day = epoch.getEpochDay().calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    const day = epoch.getDaySeconds();
    return std.fmt.bufPrint(out, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{
        year_day.year,         month_day.month.numeric(), month_day.day_index + 1,
        day.getHoursIntoDay(), day.getMinutesIntoHour(),  day.getSecondsIntoMinute(),
    }) catch unreachable;
}

/// UTF-8 XMP `xml` with `ModifyDate` set to `dates[0]` and `MetadataDate` to `dates[1]`,
/// added when missing. Null if nothing changed or `xml` isn't UTF-8.
pub fn updateDates(allocator: Allocator, xml: []const u8, dates: [props.len][]const u8) Allocator.Error!?[]u8 {
    if (std.mem.startsWith(u8, xml, "\xFE\xFF") or std.mem.startsWith(u8, xml, "\xFF\xFE")) return null;

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, xml.len + 256);

    var found: [props.len]bool = @splat(false);
    var pos: usize = 0;
    while (nextMatch(xml, pos)) |m| {
        found[m.prop] = true;
        try out.appendSlice(allocator, xml[pos..m.start]);
        if (m.close != null) try out.append(allocator, '>');
        try out.appendSlice(allocator, dates[m.prop]);
        if (m.close) |name| try out.print(allocator, "</{s}>", .{name});
        pos = m.end;
    }

    if (!found[0]) {
        // A property given twice is invalid RDF: MetadataDate only if it was missing too
        const rdf_end = std.mem.findPos(u8, xml, pos, "</rdf:RDF>") orelse return null;
        try out.appendSlice(allocator, xml[pos..rdf_end]);
        try out.print(allocator, "<rdf:Description rdf:about=\"\" xmlns:xmp=\"" ++ xap_ns ++ "\"><xmp:ModifyDate>{s}</xmp:ModifyDate>", .{dates[0]});
        if (!found[1]) try out.print(allocator, "<xmp:MetadataDate>{s}</xmp:MetadataDate>", .{dates[1]});
        try out.appendSlice(allocator, "</rdf:Description>");
        pos = rdf_end;
    }
    try out.appendSlice(allocator, xml[pos..]);

    if (std.mem.eql(u8, out.items, xml)) return null;
    return try out.toOwnedSlice(allocator);
}

const Match = struct {
    /// Index in `props`
    prop: usize,
    /// The bytes to replace with the date
    start: usize,
    end: usize,
    /// The element's name, for a self-closing one (`<xmp:ModifyDate/>`) to be closed
    close: ?[]const u8 = null,
};

/// The next date property from `from`, as an element or an attribute
fn nextMatch(xml: []const u8, from: usize) ?Match {
    var cur = from;
    while (std.mem.findScalarPos(u8, xml, cur, ':')) |colon| {
        cur = colon + 1;
        const prop = for (props, 0..) |p, i| {
            if (std.mem.startsWith(u8, xml[colon..], p)) break i;
        } else continue;
        var name_start = colon;
        while (name_start > 0 and isNameChar(xml[name_start - 1])) name_start -= 1;
        if (name_start == 0 or name_start == colon or !isXapPrefix(xml, xml[name_start..colon])) continue;
        const name_end = colon + props[prop].len;
        if (name_end >= xml.len) return null;

        if (xml[name_start - 1] == '<') {
            if (xml[name_end] != '>' and xml[name_end] != '/' and !isSpace(xml[name_end])) continue;
            const gt = std.mem.findScalarPos(u8, xml, name_end, '>') orelse return null;
            if (xml[gt - 1] == '/') return .{ .prop = prop, .start = gt - 1, .end = gt + 1, .close = xml[name_start..name_end] };
            // A date is text: its value ends at the next tag
            const end = std.mem.findScalarPos(u8, xml, gt + 1, '<') orelse return null;
            return .{ .prop = prop, .start = gt + 1, .end = end };
        }

        if (!isSpace(xml[name_start - 1]) or !insideStartTag(xml, name_start)) continue;
        const value = attributeValue(xml, name_end) orelse continue;
        return .{ .prop = prop, .start = value[0], .end = value[1] };
    }
    return null;
}

/// Where the quoted value of an attribute whose name ends at `at` starts and ends
fn attributeValue(xml: []const u8, at: usize) ?[2]usize {
    var p = skipSpace(xml, at);
    if (p >= xml.len or xml[p] != '=') return null;
    p = skipSpace(xml, p + 1);
    if (p >= xml.len or (xml[p] != '"' and xml[p] != '\'')) return null;
    const end = std.mem.findScalarPos(u8, xml, p + 1, xml[p]) orelse return null;
    return .{ p + 1, end };
}

fn insideStartTag(xml: []const u8, pos: usize) bool {
    const lt = std.mem.findScalarLast(u8, xml[0..pos], '<') orelse return false;
    if (std.mem.findScalarPos(u8, xml[0..pos], lt, '>') != null) return false;
    return lt + 1 < xml.len and std.mem.findScalar(u8, "/!?", xml[lt + 1]) == null;
}

/// "xmp" and "xap", and any other prefix bound to `xap_ns`
fn isXapPrefix(xml: []const u8, prefix: []const u8) bool {
    if (std.mem.eql(u8, prefix, "xmp") or std.mem.eql(u8, prefix, "xap")) return true;
    var cur: usize = 0;
    while (std.mem.findPos(u8, xml, cur, "xmlns:")) |at| {
        cur = at + "xmlns:".len;
        if (!std.mem.startsWith(u8, xml[cur..], prefix)) continue;
        const value = attributeValue(xml, cur + prefix.len) orelse continue;
        if (std.mem.eql(u8, xml[value[0]..value[1]], xap_ns)) return true;
    }
    return false;
}

fn skipSpace(xml: []const u8, from: usize) usize {
    var p = from;
    while (p < xml.len and isSpace(xml[p])) p += 1;
    return p;
}

fn isNameChar(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or ch == '_' or ch == '-' or ch == '.';
}

/// XML's whitespace, narrower than `std.ascii.isWhitespace`
fn isSpace(ch: u8) bool {
    return ch == ' ' or ch == '\t' or ch == '\r' or ch == '\n';
}
