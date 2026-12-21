//! Patching `xmp:ModifyDate` and `xmp:MetadataDate` in a PDF's `/Root /Metadata` XMP stream.

const std = @import("std");
const Allocator = std.mem.Allocator;
const mc = @import("mupdf_c");
const mupdf = @import("../mupdf.zig");
const xml_util = @import("../xml.zig");

const xap_ns = "http://ns.adobe.com/xap/1.0/";
const props = [_][]const u8{ ":ModifyDate", ":MetadataDate" };

/// Updates `xmp:ModifyDate` and `xmp:MetadataDate` in `/Root /Metadata`; requires an active journal operation on `pdf`.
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

/// Formats Unix `seconds` as UTC ISO 8601 (`YYYY-MM-DDTHH:MM:SSZ`) into `out`.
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

/// Rewrites `xmp:ModifyDate` and `xmp:MetadataDate` in UTF-8 XMP `xml`; returns owned slice if modified, null if unchanged or UTF-16.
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
        // Duplicate RDF properties are invalid: emit MetadataDate only if missing too.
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
    prop: usize,
    start: usize,
    end: usize,
    close: ?[]const u8 = null,
};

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
            if (xml[name_end] != '>' and xml[name_end] != '/' and !xml_util.isSpace(xml[name_end])) continue;
            const gt = std.mem.findScalarPos(u8, xml, name_end, '>') orelse return null;
            if (xml[gt - 1] == '/') return .{ .prop = prop, .start = gt - 1, .end = gt + 1, .close = xml[name_start..name_end] };
            const end = std.mem.findScalarPos(u8, xml, gt + 1, '<') orelse return null;
            return .{ .prop = prop, .start = gt + 1, .end = end };
        }

        if (!xml_util.isSpace(xml[name_start - 1]) or !insideStartTag(xml, name_start)) continue;
        const value = xml_util.attributeValue(xml, name_end) orelse continue;
        return .{ .prop = prop, .start = value[0], .end = value[1] };
    }
    return null;
}

fn insideStartTag(xml: []const u8, pos: usize) bool {
    const lt = std.mem.findScalarLast(u8, xml[0..pos], '<') orelse return false;
    if (std.mem.findScalarPos(u8, xml[0..pos], lt, '>') != null) return false;
    return lt + 1 < xml.len and std.mem.findScalar(u8, "/!?", xml[lt + 1]) == null;
}

fn isXapPrefix(xml: []const u8, prefix: []const u8) bool {
    return std.mem.eql(u8, prefix, "xmp") or
        std.mem.eql(u8, prefix, "xap") or
        xml_util.hasNamespacePrefix(xml, prefix, xap_ns);
}

fn isNameChar(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or ch == '_' or ch == '-' or ch == '.';
}
