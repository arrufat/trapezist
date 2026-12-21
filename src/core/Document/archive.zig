//! Passthrough ZIP rewriter that copies unmodified entries byte-for-byte.
//! Hand-built on purpose: MuPDF 1.28 `fz_zip_writer` stores every entry uncompressed,
//! zero-dated, and cannot copy untouched entries as-is.

const builtin = @import("builtin");
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const zip = std.zip;
const flate = std.compress.flate;

const mc = @import("mupdf_c");
const mupdf = @import("../mupdf.zig");
const Files = @import("Files.zig");

comptime {
    std.debug.assert(builtin.cpu.arch.endian() == .little);
}

pub const Error = error{
    NotZip,
    OpenFailed,
    SaveFailed,
    OutOfMemory,
};

/// Replacement or newly added ZIP entry.
pub const Entry = struct { name: [:0]const u8, data: []const u8 };

const central_len = @sizeOf(zip.CentralDirectoryFileHeader);
const local_len = @sizeOf(zip.LocalFileHeader);
const descriptor_sig = [4]u8{ 'P', 'K', 7, 8 };
const flag_utf8: u16 = 1 << 11;
const flag_descriptor: u16 = 1 << 3;

/// Atomically rewrites ZIP archive at `path`, replacing or appending `entries` and copying all other entries verbatim.
pub fn rewrite(allocator: Allocator, io: Io, path: [:0]const u8, entries: []const Entry) Error!void {
    const src = Io.Dir.openFileAbsolute(io, path, .{}) catch return error.OpenFailed;
    // Closed before commit so Windows permits replacing the target file.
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
        if (directory.len - pos < central_len) return error.NotZip;
        const header = std.mem.bytesToValue(zip.CentralDirectoryFileHeader, directory[pos..][0..central_len]);
        if (!std.mem.eql(u8, &header.signature, &zip.central_file_header_sig)) return error.NotZip;
        const record_len = central_len + @as(usize, header.filename_len) + header.extra_len + header.comment_len;
        if (directory.len - pos < record_len) return error.NotZip;
        const record = directory[pos..][0..record_len];
        pos += record_len;
        const name = record[central_len..][0..header.filename_len];
        const replaced = for (entries, 0..) |e, i| {
            if (std.mem.eql(u8, e.name, name)) break i;
        } else null;
        if (replaced) |i| {
            used[i] = true;
            try archive.put(entries[i].name, entries[i].data, header, record);
        } else try archive.copy(src, io, header, record);
    }
    for (entries, used[0..entries.len]) |e, u| {
        if (!u) try archive.put(e.name, e.data, null, null);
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
    offset: u64 = 0,
    central: std.ArrayList(u8) = .empty,
    count: u16 = 0,

    fn copy(self: *Writer, src: Io.File, io: Io, header: zip.CentralDirectoryFileHeader, record: []const u8) Error!void {
        const at: u64 = header.local_file_header_offset;
        var local_bytes: [local_len]u8 = undefined;
        try readAt(src, io, &local_bytes, at);
        const local = std.mem.bytesToValue(zip.LocalFileHeader, &local_bytes);
        if (!std.mem.eql(u8, &local.signature, &zip.local_file_header_sig)) return error.NotZip;
        var len: u64 = local_len + @as(u64, local.filename_len) + local.extra_len + header.compressed_size;
        if (@as(u16, @bitCast(header.flags)) & flag_descriptor != 0) {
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
        var updated = header;
        updated.local_file_header_offset = @intCast(self.offset);
        try self.central.appendSlice(self.allocator, std.mem.asBytes(&updated));
        try self.central.appendSlice(self.allocator, record[central_len..]);
        self.offset += len;
    }

    fn put(self: *Writer, name: []const u8, data: []const u8, old: ?zip.CentralDirectoryFileHeader, old_record: ?[]const u8) Error!void {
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

        const local: zip.LocalFileHeader = .{
            .signature = zip.local_file_header_sig,
            .version_needed_to_extract = 20,
            .flags = @bitCast(flags),
            .compression_method = method,
            .last_modification_time = self.now.time,
            .last_modification_date = self.now.date,
            .crc32 = crc,
            .compressed_size = @intCast(body.len),
            .uncompressed_size = @intCast(data.len),
            .filename_len = @intCast(name.len),
            .extra_len = 0,
        };
        self.w.writeAll(std.mem.asBytes(&local)) catch return error.SaveFailed;
        self.w.writeAll(name) catch return error.SaveFailed;
        self.w.writeAll(body) catch return error.SaveFailed;

        const comment = if (old) |o|
            old_record.?[central_len + @as(usize, o.filename_len) + o.extra_len ..]
        else
            "";
        const header: zip.CentralDirectoryFileHeader = .{
            .signature = zip.central_file_header_sig,
            .version_made_by = if (old) |o| o.version_made_by else 20,
            .version_needed_to_extract = local.version_needed_to_extract,
            .flags = local.flags,
            .compression_method = local.compression_method,
            .last_modification_time = local.last_modification_time,
            .last_modification_date = local.last_modification_date,
            .crc32 = local.crc32,
            .compressed_size = local.compressed_size,
            .uncompressed_size = local.uncompressed_size,
            .filename_len = local.filename_len,
            .extra_len = 0,
            .comment_len = @intCast(comment.len),
            .disk_number = 0,
            .internal_file_attributes = if (old) |o| o.internal_file_attributes else 0,
            .external_file_attributes = if (old) |o| o.external_file_attributes else 0,
            .local_file_header_offset = @intCast(self.offset),
        };
        try self.central.appendSlice(self.allocator, std.mem.asBytes(&header));
        try self.central.appendSlice(self.allocator, name);
        try self.central.appendSlice(self.allocator, comment);
        self.offset += local_len + name.len + body.len;
    }

    fn room(self: *Writer) Error!void {
        if (self.count == std.math.maxInt(u16) or self.offset > std.math.maxInt(u32)) return error.NotZip;
        self.count += 1;
    }

    fn finish(self: *Writer, comment: []const u8) Error!void {
        if (self.offset > std.math.maxInt(u32) or self.central.items.len > std.math.maxInt(u32)) return error.NotZip;
        self.w.writeAll(self.central.items) catch return error.SaveFailed;
        const end: zip.EndRecord = .{
            .signature = zip.end_record_sig,
            .disk_number = 0,
            .central_directory_disk_number = 0,
            .record_count_disk = self.count,
            .record_count_total = self.count,
            .central_directory_size = @intCast(self.central.items.len),
            .central_directory_offset = @intCast(self.offset),
            .comment_len = @intCast(comment.len),
        };
        self.w.writeAll(std.mem.asBytes(&end)) catch return error.SaveFailed;
        self.w.writeAll(comment) catch return error.SaveFailed;
    }
};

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

fn compressible(name: []const u8) bool {
    if (std.mem.eql(u8, name, "mimetype")) return false;
    const ext = Io.Dir.path.extension(name);
    inline for (.{ ".xml", ".opf", ".ncx", ".html", ".xhtml", ".htm", ".css", ".svg", ".txt", ".js" }) |e| {
        if (std.ascii.eqlIgnoreCase(ext, e)) return true;
    }
    return false;
}

const Dos = struct { time: u16, date: u16 };

fn dosTime(seconds: i64) Dos {
    // ZIP DOS timestamps start at 1980-01-01.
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

/// Reads entry `name` from `archive` into an allocated slice; returns null if missing or unreadable. Caller frees.
pub fn read(allocator: Allocator, fz: *mupdf.Context, archive: *mc.fz_archive, name: [*:0]const u8) error{OutOfMemory}!?[]u8 {
    const buf = (mupdf.call(fz, .fz_try_read_archive_entry, .{ archive, name }) catch return null) orelse return null;
    return try mupdf.takeBuffer(fz, allocator, buf);
}

test "a dos time" {
    const t = dosTime(1797355842);
    try std.testing.expectEqual(@as(u16, (46 << 9) | (12 << 5) | 15), t.date);
    try std.testing.expectEqual(@as(u16, (17 << 11) | (30 << 5) | 21), t.time);
}

test "entries not replaced are copied as they were, those replaced deflated and read back" {
    const tests = @import("tests.zig");
    const alloc = std.testing.allocator;
    const io = std.testing.io;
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

    const first = local_len + "mimetype".len + "application/epub+zip".len;
    try std.testing.expectEqualSlices(u8, before[0..first], after[0..first]);
    const second = std.mem.bytesToValue(zip.LocalFileHeader, after[first..][0..local_len]);
    try std.testing.expectEqual(zip.CompressionMethod.deflate, second.compression_method);
    try std.testing.expect(second.last_modification_date != 0);
    try std.testing.expect(after_len < before_len + text.len);
    const png_record = before[first + local_len + "a.opf".len + "<old/>".len ..][0 .. local_len + "b.png".len + "not really a picture".len];
    try std.testing.expect(std.mem.find(u8, after[0..after_len], png_record) != null);

    const ctx = mupdf.Ctx.init(io, 0) orelse return error.OutOfMemory;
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
