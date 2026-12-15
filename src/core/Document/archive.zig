//! A zip archive written again with some entries replaced or added, beside the file, then
//! moved over it.
//!
//! Hand-built on purpose: MuPDF's zip writer (1.28) stores every entry uncompressed and
//! dated zero, and can't copy an entry as it is. Here every entry not replaced is copied byte
//! for byte, its compression, dates, permissions and extra fields kept; only those replaced
//! are written anew. Drop this for fz_new_zip_writer once MuPDF compresses, dates and copies
//! entries. MuPDF still reads them: see `read`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const zip = std.zip;
const flate = std.compress.flate;

const mc = @import("mupdf_c");
const mupdf = @import("../mupdf.zig");
const Files = @import("Files.zig");

pub const Error = error{
    /// Not a zip, or one this can't write again: split over disks, or Zip64
    NotZip,
    OpenFailed,
    SaveFailed,
    OutOfMemory,
};

/// An entry's name in the archive and what it holds
pub const Entry = struct { name: [:0]const u8, data: []const u8 };

const central_len = @sizeOf(zip.CentralDirectoryFileHeader);
const local_len = @sizeOf(zip.LocalFileHeader);
const descriptor_sig = [4]u8{ 'P', 'K', 7, 8 };
/// The general purpose flags: names in UTF-8, sizes after the data
const flag_utf8: u16 = 1 << 11;
const flag_descriptor: u16 = 1 << 3;

/// `path`, a zip, with `entries` in place of those so named, or added after the rest, in
/// the order they were. An EPUB's "mimetype" stays first, as it was
pub fn rewrite(allocator: Allocator, io: Io, path: [:0]const u8, entries: []const Entry) Error!void {
    const src = Io.Dir.openFileAbsolute(io, path, .{}) catch return error.OpenFailed;
    // Closed before the new file moves over it, which Windows refuses while it's open
    var src_open = true;
    defer if (src_open) src.close(io);

    var read_buf: [1024]u8 = undefined;
    var reader = src.reader(io, &read_buf);
    const end = zip.EndRecord.findFile(&reader) catch return error.NotZip;
    if (end.need_zip64() or end.disk_number != 0 or end.central_directory_disk_number != 0 or
        end.record_count_disk != end.record_count_total) return error.NotZip;
    const size = reader.getSize() catch return error.OpenFailed;

    const directory = try allocator.alloc(u8, end.central_directory_size);
    defer allocator.free(directory);
    try readAt(src, io, directory, end.central_directory_offset);
    const comment = try allocator.alloc(u8, end.comment_len);
    defer allocator.free(comment);
    try readAt(src, io, comment, size - end.comment_len);

    var beside: Files.Beside = Files.Beside.init(io, path) catch return error.SaveFailed;
    const out = Io.Dir.createFileAbsolute(io, beside.path(), .{}) catch return error.SaveFailed;
    var committed = false;
    defer if (!committed) beside.abandon(io);
    var out_open = true;
    defer if (out_open) out.close(io);
    var write_buf: [64 * 1024]u8 = undefined;
    var file_writer = out.writer(io, &write_buf);
    var archive: Writer = .{ .w = &file_writer.interface, .allocator = allocator, .now = dosTime(Io.Clock.real.now(io).toSeconds()) };
    defer archive.central.deinit(allocator);

    var used: [8]bool = @splat(false);
    std.debug.assert(entries.len <= used.len);
    var pos: usize = 0;
    for (0..end.record_count_total) |_| {
        if (directory.len - pos < central_len or !std.mem.eql(u8, directory[pos..][0..4], &zip.central_file_header_sig)) return error.NotZip;
        const header = directory[pos..][0..central_len];
        const record_len = central_len + @as(usize, int(u16, header, 28)) + int(u16, header, 30) + int(u16, header, 32);
        if (directory.len - pos < record_len) return error.NotZip;
        const record = directory[pos..][0..record_len];
        pos += record_len;
        const name = record[central_len..][0..int(u16, header, 28)];
        const replaced = for (entries, 0..) |e, i| {
            if (std.mem.eql(u8, e.name, name)) break i;
        } else null;
        if (replaced) |i| {
            used[i] = true;
            try archive.put(entries[i].name, entries[i].data, record);
        } else try archive.copy(src, io, record);
    }
    for (entries, used[0..entries.len]) |e, u| {
        if (!u) try archive.put(e.name, e.data, null);
    }
    try archive.finish(comment);
    file_writer.interface.flush() catch return error.SaveFailed;

    out.close(io);
    out_open = false;
    src.close(io);
    src_open = false;
    beside.commit(io, path) catch return error.SaveFailed;
    committed = true;
}

const Writer = struct {
    w: *Io.Writer,
    allocator: Allocator,
    now: Dos,
    /// Where the next entry starts
    offset: u64 = 0,
    central: std.ArrayList(u8) = .empty,
    count: u16 = 0,

    /// The entry `record` names, from `src`, as it is
    fn copy(self: *Writer, src: Io.File, io: Io, record: []const u8) Error!void {
        const at: u64 = int(u32, record, 42);
        var local: [local_len]u8 = undefined;
        try readAt(src, io, &local, at);
        if (!std.mem.eql(u8, local[0..4], &zip.local_file_header_sig)) return error.NotZip;
        var len: u64 = local_len + @as(u64, int(u16, &local, 26)) + int(u16, &local, 28) + int(u32, record, 20);
        // Its sizes after the data, with a signature or without
        if (int(u16, record, 8) & flag_descriptor != 0) {
            var sig: [4]u8 = undefined;
            try readAt(src, io, &sig, at + len);
            len += if (std.mem.eql(u8, &sig, &descriptor_sig)) 16 else 12;
        }
        var buf: [64 * 1024]u8 = undefined;
        var done: u64 = 0;
        while (done < len) {
            const n: usize = @intCast(@min(buf.len, len - done));
            try readAt(src, io, buf[0..n], at + done);
            self.w.writeAll(buf[0..n]) catch return error.SaveFailed;
            done += n;
        }
        try self.room();
        const start = self.central.items.len;
        try self.central.appendSlice(self.allocator, record);
        put32(self.central.items[start..], 42, @intCast(self.offset));
        self.offset += len;
    }

    /// An entry named `name` holding `data`, in place of the one `old` records, if any:
    /// its permissions and comment kept, its extra fields dropped, as they may date it
    fn put(self: *Writer, name: []const u8, data: []const u8, old: ?[]const u8) Error!void {
        try self.room();
        const deflated = if (compressible(name)) try deflate(self.allocator, data) else null;
        defer if (deflated) |d| self.allocator.free(d);
        const stored = deflated == null or deflated.?.len >= data.len;
        const body = if (stored) data else deflated.?;
        const method: zip.CompressionMethod = if (stored) .store else .deflate;
        const crc = std.hash.Crc32.hash(data);
        const ascii = for (name) |ch| {
            if (ch >= 0x80) break false;
        } else true;
        const flags: u16 = if (ascii) 0 else flag_utf8;
        if (name.len > std.math.maxInt(u16) or body.len > std.math.maxInt(u32)) return error.SaveFailed;

        var local: [local_len]u8 = undefined;
        @memcpy(local[0..4], &zip.local_file_header_sig);
        put16(&local, 4, 20);
        put16(&local, 6, flags);
        put16(&local, 8, @intFromEnum(method));
        put16(&local, 10, self.now.time);
        put16(&local, 12, self.now.date);
        put32(&local, 14, crc);
        put32(&local, 18, @intCast(body.len));
        put32(&local, 22, @intCast(data.len));
        put16(&local, 26, @intCast(name.len));
        put16(&local, 28, 0);
        self.w.writeAll(&local) catch return error.SaveFailed;
        self.w.writeAll(name) catch return error.SaveFailed;
        self.w.writeAll(body) catch return error.SaveFailed;

        var header: [central_len]u8 = @splat(0);
        @memcpy(header[0..4], &zip.central_file_header_sig);
        // Made by MS-DOS, unless the old one says otherwise, as its permissions are for it
        put16(&header, 4, if (old) |o| int(u16, o, 4) else 20);
        @memcpy(header[6..28], local[4..26]);
        put16(&header, 28, @intCast(name.len));
        const comment = if (old) |o| o[central_len + int(u16, o, 28) + int(u16, o, 30) ..] else "";
        put16(&header, 32, @intCast(comment.len));
        // Its attributes: text or binary, permissions
        if (old) |o| @memcpy(header[36..42], o[36..42]);
        put32(&header, 42, @intCast(self.offset));
        try self.central.appendSlice(self.allocator, &header);
        try self.central.appendSlice(self.allocator, name);
        try self.central.appendSlice(self.allocator, comment);
        self.offset += local_len + name.len + body.len;
    }

    /// Counts one more entry, if a zip without Zip64 holds it where it starts
    fn room(self: *Writer) Error!void {
        if (self.count == std.math.maxInt(u16) or self.offset > std.math.maxInt(u32)) return error.NotZip;
        self.count += 1;
    }

    fn finish(self: *Writer, comment: []const u8) Error!void {
        if (self.offset > std.math.maxInt(u32) or self.central.items.len > std.math.maxInt(u32)) return error.NotZip;
        self.w.writeAll(self.central.items) catch return error.SaveFailed;
        var end: [@sizeOf(zip.EndRecord)]u8 = @splat(0);
        @memcpy(end[0..4], &zip.end_record_sig);
        put16(&end, 8, self.count);
        put16(&end, 10, self.count);
        put32(&end, 12, @intCast(self.central.items.len));
        put32(&end, 16, @intCast(self.offset));
        put16(&end, 20, @intCast(comment.len));
        self.w.writeAll(&end) catch return error.SaveFailed;
        self.w.writeAll(comment) catch return error.SaveFailed;
    }
};

/// `data` deflated, owned; null if it can't be
fn deflate(allocator: Allocator, data: []const u8) Error!?[]u8 {
    var out: Io.Writer.Allocating = try .initCapacity(allocator, data.len / 2 + 64);
    defer out.deinit();
    const window = try allocator.alloc(u8, flate.max_window_len);
    defer allocator.free(window);
    const compress = try allocator.create(flate.Compress);
    defer allocator.destroy(compress);
    compress.* = flate.Compress.init(&out.writer, window, .raw, .default) catch return null;
    compress.writer.writeAll(data) catch return null;
    compress.finish() catch return null;
    return try out.toOwnedSlice();
}

/// Text, which deflate shrinks; not the "mimetype" an EPUB keeps stored, nor pictures and
/// fonts, compressed already
fn compressible(name: []const u8) bool {
    if (std.mem.eql(u8, name, "mimetype")) return false;
    const ext = std.fs.path.extension(name);
    inline for (.{ ".xml", ".opf", ".ncx", ".html", ".xhtml", ".htm", ".css", ".svg", ".txt", ".js" }) |e| {
        if (std.ascii.eqlIgnoreCase(ext, e)) return true;
    }
    return false;
}

/// A time as a zip dates its entries: in UTC, as the time zone isn't known
const Dos = struct { time: u16, date: u16 };

fn dosTime(seconds: i64) Dos {
    // Zip dates start in 1980
    const es: std.time.epoch.EpochSeconds = .{ .secs = @intCast(std.math.clamp(seconds, 315532800, 4354819198)) };
    const yd = es.getEpochDay().calculateYearDay();
    const md = yd.calculateMonthDay();
    const ds = es.getDaySeconds();
    return .{
        .time = (@as(u16, ds.getHoursIntoDay()) << 11) | (@as(u16, ds.getMinutesIntoHour()) << 5) | (ds.getSecondsIntoMinute() / 2),
        .date = (@as(u16, @intCast(yd.year - 1980)) << 9) | (@as(u16, md.month.numeric()) << 5) | (@as(u16, md.day_index) + 1),
    };
}

fn readAt(file: Io.File, io: Io, buf: []u8, at: u64) Error!void {
    const n = file.readPositionalAll(io, buf, at) catch return error.OpenFailed;
    if (n != buf.len) return error.NotZip;
}

fn int(comptime T: type, bytes: []const u8, at: usize) T {
    return std.mem.readInt(T, bytes[at..][0..@sizeOf(T)], .little);
}

fn put16(bytes: []u8, at: usize, value: u16) void {
    std.mem.writeInt(u16, bytes[at..][0..2], value, .little);
}

fn put32(bytes: []u8, at: usize, value: u32) void {
    std.mem.writeInt(u32, bytes[at..][0..4], value, .little);
}

/// The bytes of entry `name`, owned by the caller; null if it has none
pub fn read(allocator: Allocator, fz: *mupdf.Context, archive: *mc.fz_archive, name: [*:0]const u8) error{OutOfMemory}!?[]u8 {
    if ((mupdf.call(fz, .fz_has_archive_entry, .{ archive, name }) catch 0) == 0) return null;
    const buf = mupdf.call(fz, .fz_read_archive_entry, .{ archive, name }) catch return null;
    defer mc.fz_drop_buffer(fz, buf);
    var data: [*c]u8 = undefined;
    const len = mc.fz_buffer_storage(fz, buf, &data);
    return try allocator.dupe(u8, data[0..len]);
}

test "a dos time" {
    // 2026-12-15 17:30:42 UTC
    const t = dosTime(1797355842);
    try std.testing.expectEqual(@as(u16, (46 << 9) | (12 << 5) | 15), t.date);
    try std.testing.expectEqual(@as(u16, (17 << 11) | (30 << 5) | 21), t.time);
}

test "entries not replaced are copied as they were, those replaced deflated and read back" {
    const tests = @import("tests.zig");
    const alloc = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    const path = tests.tmpPath("trapezist_archive_rewrite_test.zip");
    try tests.writeZip(io, path, &.{
        .{ "mimetype", "application/epub+zip" },
        .{ "a.opf", "<old/>" },
        .{ "b.png", "not really a picture" },
    });
    defer Io.Dir.deleteFileAbsolute(io, path) catch {};
    var before: [4096]u8 = undefined;
    const before_len = try readFile(io, path, &before);

    const text = comptime text: {
        var t: []const u8 = "<metadata>";
        for (0..40) |_| t = t ++ "<dc:subject>Again and again</dc:subject>";
        break :text t ++ "</metadata>";
    };
    try rewrite(alloc, io, path, &.{ .{ .name = "a.opf", .data = text }, .{ .name = "new.xml", .data = "<n/>" } });
    var after: [4096]u8 = undefined;
    const after_len = try readFile(io, path, &after);

    // "mimetype" first, byte for byte
    const first = local_len + "mimetype".len + "application/epub+zip".len;
    try std.testing.expectEqualSlices(u8, before[0..first], after[0..first]);
    // The replacement deflated, dated
    const second = after[first..];
    try std.testing.expectEqual(@as(u16, 8), int(u16, second, 8));
    try std.testing.expect(int(u16, second, 12) != 0);
    try std.testing.expect(after_len < before_len + text.len);
    // The picture after it, as it was
    const png_record = before[first + local_len + "a.opf".len + "<old/>".len ..][0 .. local_len + "b.png".len + "not really a picture".len];
    try std.testing.expect(std.mem.find(u8, after[0..after_len], png_record) != null);

    const ctx = mupdf.Ctx.init(0) orelse return error.OutOfMemory;
    defer ctx.deinit();
    const archive = try mupdf.call(ctx.fz, .fz_open_archive, .{path.ptr});
    defer mc.fz_drop_archive(ctx.fz, archive);
    inline for (.{ .{ "a.opf", text }, .{ "new.xml", "<n/>" }, .{ "b.png", "not really a picture" }, .{ "mimetype", "application/epub+zip" } }) |e| {
        const got = (try read(alloc, ctx.fz, archive.?, e[0])).?;
        defer alloc.free(got);
        try std.testing.expectEqualStrings(e[1], got);
    }
}

fn readFile(io: Io, path: []const u8, buf: []u8) !usize {
    const file = try Io.Dir.openFileAbsolute(io, path, .{});
    defer file.close(io);
    return file.readPositionalAll(io, buf, 0);
}
