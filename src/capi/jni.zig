//! JNI glue for io.arrufat.trapezist.core.Native, over the C API. Built into
//! libtrapezist.so by `zig build lib` for Android targets. Handles cross as jlong.
//!
//! Strings cross as real UTF-16 (NewString, GetStringChars): JNI's "UTF" calls use modified
//! UTF-8, which mangles characters outside the BMP, such as emoji.

const std = @import("std");
const c = @import("jni_c");
const capi = @import("capi.zig");
const Status = capi.Status;
const Document = capi.Document;
const RenderContext = capi.RenderContext;

const allocator = std.heap.c_allocator;

const is_android = @import("builtin").abi.isAndroid();
const Env = [*c]c.JNIEnv;
const NativeInterface = @typeInfo(@typeInfo(Env).pointer.child).pointer.child;
const Class = c.jclass;
const Object = c.jobject;
const String = c.jstring;

/// Calls `f` of the JNI function table
fn jni(env: Env, comptime f: []const u8, args: anytype) Return(f) {
    return @call(.auto, @field(env.*.*, f).?, .{env} ++ args);
}

fn Return(comptime f: []const u8) type {
    const Fn = @typeInfo(@typeInfo(@FieldType(NativeInterface, f)).optional.child).pointer.child;
    return @typeInfo(Fn).@"fn".return_type.?;
}

/// `args` as the jvalues of a JNI call; their types say which member each sets
fn values(args: anytype) [args.len]c.jvalue {
    var out: [args.len]c.jvalue = undefined;
    inline for (args, 0..) |a, i| out[i] = switch (@typeInfo(@TypeOf(a))) {
        .int => |info| switch (info.bits) {
            8 => .{ .z = a },
            32 => .{ .i = a },
            64 => .{ .j = a },
            else => @compileError("unsupported jvalue int: " ++ @typeName(@TypeOf(a))),
        },
        .float => .{ .f = a },
        else => .{ .l = a },
    };
    return out;
}

fn new(env: Env, class: Class, init: c.jmethodID, args: anytype) Object {
    const v = values(args);
    return jni(env, "NewObjectA", .{ class, init, &v });
}

const Exception = struct { class: Class, init: c.jmethodID };

/// Looked up once in JNI_OnLoad, so a missing class fails at load rather than mid-read
var J: struct {
    io_exception: Exception,
    password_exception: Exception,
    index_exception: Exception,
    argument_exception: Exception,
    out_of_memory: Class,
    bitmap: Class,
    bitmap_create: c.jmethodID,
    string: Class,
    outline_item: Class,
    outline_item_new: c.jmethodID,
    link: Class,
    link_new: c.jmethodID,
    search_match: Class,
    search_match_new: c.jmethodID,
    annot: Class,
    annot_new: c.jmethodID,
    layer: Class,
    layer_new: c.jmethodID,
    argb_8888: Object,
} = undefined;

fn globalClass(env: Env, name: [*:0]const u8) !Class {
    const local = jni(env, "FindClass", .{name}) orelse return error.Missing;
    defer jni(env, "DeleteLocalRef", .{local});
    return jni(env, "NewGlobalRef", .{local}) orelse error.Missing;
}

fn method(env: Env, class: Class, name: [*:0]const u8, signature: [*:0]const u8) !c.jmethodID {
    return jni(env, "GetMethodID", .{ class, name, signature }) orelse error.Missing;
}

fn exception(env: Env, name: [*:0]const u8) !Exception {
    const class = try globalClass(env, name);
    return .{ .class = class, .init = try method(env, class, "<init>", "(Ljava/lang/String;)V") };
}

fn onLoad(vm: [*c]c.JavaVM, _: ?*anyopaque) callconv(.c) c.jint {
    var env: Env = null;
    if (vm.*.*.GetEnv.?(vm, @ptrCast(&env), c.JNI_VERSION_1_6) != c.JNI_OK) return c.JNI_ERR;
    load(env) catch return c.JNI_ERR;
    return c.JNI_VERSION_1_6;
}

fn load(env: Env) !void {
    const core = "io/arrufat/trapezist/core/";
    J.io_exception = try exception(env, "java/io/IOException");
    J.password_exception = try exception(env, core ++ "PasswordException");
    J.index_exception = try exception(env, "java/lang/IndexOutOfBoundsException");
    J.argument_exception = try exception(env, "java/lang/IllegalArgumentException");
    J.out_of_memory = try globalClass(env, "java/lang/OutOfMemoryError");
    J.string = try globalClass(env, "java/lang/String");
    J.outline_item = try globalClass(env, core ++ "OutlineItem");
    J.link = try globalClass(env, core ++ "Link");
    J.search_match = try globalClass(env, core ++ "SearchMatch");
    J.annot = try globalClass(env, core ++ "Annot");
    J.layer = try globalClass(env, core ++ "Layer");
    J.link_new = try method(env, J.link, "<init>", "(FFFFIFLjava/lang/String;)V");
    J.search_match_new = try method(env, J.search_match, "<init>", "(I[FLjava/lang/String;II)V");
    J.outline_item_new = try method(env, J.outline_item, "<init>", "(Ljava/lang/String;IFI)V");
    J.annot_new = try method(env, J.annot, "<init>", "(IIIZZFFFFFFFFFLjava/lang/String;Ljava/lang/String;JII)V");
    J.layer_new = try method(env, J.layer, "<init>", "(Ljava/lang/String;IIZZ)V");
    if (is_android) {
        J.bitmap = try globalClass(env, "android/graphics/Bitmap");
        J.bitmap_create = jni(env, "GetStaticMethodID", .{ J.bitmap, "createBitmap", "(IILandroid/graphics/Bitmap$Config;)Landroid/graphics/Bitmap;" }) orelse
            return error.Missing;
        const config = jni(env, "FindClass", .{"android/graphics/Bitmap$Config"}) orelse return error.Missing;
        defer dropLocal(env, config);
        const argb = jni(env, "GetStaticFieldID", .{ config, "ARGB_8888", "Landroid/graphics/Bitmap$Config;" }) orelse return error.Missing;
        const argb_local = jni(env, "GetStaticObjectField", .{ config, argb }) orelse return error.Missing;
        defer dropLocal(env, argb_local);
        J.argb_8888 = jni(env, "NewGlobalRef", .{argb_local}) orelse return error.Missing;
    } else {
        J.bitmap = try globalClass(env, core ++ "NativeBitmap");
        J.bitmap_create = try method(env, J.bitmap, "<init>", "(II[B)V");
        J.argb_8888 = null;
    }
}

// ---- Strings ----

/// The code point UTF-8 starts at `s[i.*]`, moving `i` past it; invalid bytes become
/// U+FFFD. One decoder for strings and offsets, so search matches land where they are
fn nextCodePoint(s: []const u8, i: *usize) u21 {
    const start = i.*;
    const len = std.unicode.utf8ByteSequenceLength(s[start]) catch {
        i.* = start + 1;
        return 0xFFFD;
    };
    if (start + len <= s.len) {
        if (std.unicode.utf8Decode(s[start .. start + len])) |cp| {
            i.* = start + len;
            return cp;
        } else |_| {}
    }
    i.* = start + 1;
    return 0xFFFD;
}

fn allocOrThrow(env: Env, comptime T: type, n: usize) ?[]T {
    return allocator.alloc(T, n) catch {
        _ = jni(env, "ThrowNew", .{ J.out_of_memory, "Out of memory" });
        return null;
    };
}

/// A Java string from UTF-8, decoded to UTF-16 by hand
fn javaString(env: Env, s: []const u8) String {
    // Never more units than bytes: only 4-byte sequences take two
    var stack: [256]c.jchar = undefined;
    const out: []c.jchar = if (s.len <= stack.len) &stack else allocOrThrow(env, c.jchar, s.len) orelse return null;
    defer if (s.len > stack.len) allocator.free(out);
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        const cp = nextCodePoint(s, &i);
        if (cp >= 0x10000) {
            const v = cp - 0x10000;
            out[n] = @intCast(0xD800 + (v >> 10));
            out[n + 1] = @intCast(0xDC00 + (v & 0x3FF));
            n += 2;
        } else {
            out[n] = @intCast(cp);
            n += 1;
        }
    }
    return jni(env, "NewString", .{ out.ptr, @as(c.jsize, @intCast(n)) });
}

/// How many UTF-16 units `s` makes in `javaString`
fn utf16Length(s: []const u8) c.jint {
    var n: c.jint = 0;
    var i: usize = 0;
    while (i < s.len) n += if (nextCodePoint(s, &i) >= 0x10000) 2 else 1;
    return n;
}

fn cString(env: Env, s: ?[*:0]const u8) String {
    return javaString(env, std.mem.span(s orelse return null));
}

/// The code point UTF-16 starts at `units[i.*]`, moving `i` past it; lone surrogates become
/// U+FFFD
fn nextUnit(units: []const c.jchar, i: *usize) u21 {
    const u = units[i.*];
    i.* += 1;
    if (std.unicode.utf16IsHighSurrogate(u) and i.* < units.len and std.unicode.utf16IsLowSurrogate(units[i.*])) {
        defer i.* += 1;
        return std.unicode.utf16DecodeSurrogatePair(&.{ u, units[i.*] }) catch unreachable;
    }
    return if (std.unicode.utf16IsHighSurrogate(u) or std.unicode.utf16IsLowSurrogate(u)) 0xFFFD else u;
}

/// UTF-8 for a Java string; null for a null string. Free with `free`
fn optUtf8(env: Env, str: String) error{OutOfMemory}!?[:0]u8 {
    if (str == null) return null;
    const len: usize = @intCast(jni(env, "GetStringLength", .{str}));
    const chars = jni(env, "GetStringChars", .{ str, null }) orelse return error.OutOfMemory;
    defer jni(env, "ReleaseStringChars", .{ str, chars });
    const units = chars[0..len];
    // Sized exactly, as a password's copy must not move
    var size: usize = 0;
    var i: usize = 0;
    while (i < len) size += std.unicode.utf8CodepointSequenceLength(nextUnit(units, &i)) catch unreachable;
    const out = allocator.allocSentinel(u8, size, 0) catch {
        _ = jni(env, "ThrowNew", .{ J.out_of_memory, "No memory for a string" });
        return error.OutOfMemory;
    };
    var n: usize = 0;
    i = 0;
    while (i < len) n += std.unicode.utf8Encode(nextUnit(units, &i), out[n..]) catch unreachable;
    return out;
}

/// UTF-8 for a required Java string; null with an exception thrown if null or out of memory
fn utf8(env: Env, str: String) ?[:0]u8 {
    if (str == null) {
        throwMessage(env, J.argument_exception, "A string is required");
        return null;
    }
    return optUtf8(env, str) catch null;
}

fn free(s: ?[:0]u8) void {
    if (s) |t| allocator.free(t);
}

fn release(p: anytype) void {
    capi.tpz_free(@ptrCast(p));
}

/// A secret's copy, wiped before it's freed
fn freeSecret(s: ?[:0]u8) void {
    if (s) |t| std.crypto.secureZero(u8, t);
    free(s);
}

fn ptr(s: ?[:0]u8) ?[*:0]const u8 {
    return if (s) |t| t.ptr else null;
}

// ---- Errors ----

fn throwMessage(env: Env, ex: Exception, msg: [*:0]const u8) void {
    const text = cString(env, msg);
    defer dropLocal(env, text);
    if (text != null) {
        const err = new(env, ex.class, ex.init, .{text});
        defer dropLocal(env, err);
        if (err != null) {
            _ = jni(env, "Throw", .{err});
            return;
        }
    }
    if (jni(env, "ExceptionCheck", .{}) == 0) _ = jni(env, "ThrowNew", .{ ex.class, "" });
}

/// The exception for a failed status; `detail` is MuPDF's message, if any
fn throwStatus(env: Env, st: Status, detail: ?[*:0]const u8, fallback: [*:0]const u8) void {
    const msg = if (detail) |d| (if (d[0] != 0) d else fallback) else fallback;
    switch (st) {
        .needs_password => throwMessage(env, J.password_exception, msg),
        .out_of_range => throwMessage(env, J.index_exception, msg),
        .invalid_argument => throwMessage(env, J.argument_exception, msg),
        .out_of_memory => {
            _ = jni(env, "ThrowNew", .{ J.out_of_memory, msg });
        },
        else => throwMessage(env, J.io_exception, msg),
    }
}

/// Whether `st` is ok; if not, throws for a read, with no message of the document's
fn read(env: Env, st: Status, fallback: [*:0]const u8) bool {
    if (st == .ok) return true;
    throwStatus(env, st, null, fallback);
    return false;
}

/// Whether `st` is ok; if not, throws for a failed edit, undo or save, with the message the
/// core kept for it
fn edited(env: Env, st: Status, doc: c.jlong, fallback: [*:0]const u8) bool {
    if (st == .ok) return true;
    const detail = switch (st) {
        .edit_failed, .save_failed, .read_failed => capi.tpz_last_error(handle(Document, doc)),
        else => null,
    };
    throwStatus(env, st, detail, fallback);
    return false;
}

/// Exactly `n` floats from `array`; null, with an exception thrown, if it isn't that
fn floats(env: Env, array: c.jfloatArray, comptime n: usize, what: [*:0]const u8) ?[n]f32 {
    if (array == null or jni(env, "GetArrayLength", .{array}) != n) {
        throwMessage(env, J.argument_exception, what);
        return null;
    }
    var out: [n]f32 = undefined;
    jni(env, "GetFloatArrayRegion", .{ array, 0, n, &out });
    return out;
}

fn rgb(env: Env, array: c.jfloatArray) ?[3]f32 {
    return floats(env, array, 3, "A color is three floats");
}

fn optRgb(env: Env, array: c.jfloatArray) error{Invalid}!?[3]f32 {
    if (array == null) return null;
    return rgb(env, array) orelse error.Invalid;
}

fn jniTypeName(comptime T: type) []const u8 {
    return switch (T) {
        c.jint => "Int",
        c.jfloat => "Float",
        c.jbyte => "Byte",
        c.jboolean => "Boolean",
        else => @compileError("no such array"),
    };
}

/// The elements of a primitive Java array, pinned until `release`; empty for a null array
fn Elements(comptime T: type) type {
    const name = jniTypeName(T);
    return struct {
        array: c.jarray,
        items: []T,

        fn get(env: Env, array: c.jarray) ?@This() {
            if (array == null) return .{ .array = null, .items = &.{} };
            const n: usize = @intCast(jni(env, "GetArrayLength", .{array}));
            if (n == 0) return .{ .array = null, .items = &.{} };
            const items = jni(env, "Get" ++ name ++ "ArrayElements", .{ array, null }) orelse return null;
            return .{ .array = array, .items = items[0..n] };
        }

        fn release(self: @This(), env: Env) void {
            if (self.array != null) jni(env, "Release" ++ name ++ "ArrayElements", .{ self.array, self.items.ptr, c.JNI_ABORT });
        }

        fn ptr(self: @This()) ?[*]const T {
            return if (self.items.len > 0) self.items.ptr else null;
        }

        fn len(self: @This()) i32 {
            return @intCast(self.items.len);
        }
    };
}

fn rectElements(env: Env, quads: c.jfloatArray) ?Elements(c.jfloat) {
    const r = Elements(c.jfloat).get(env, quads) orelse return null;
    if (r.items.len % 4 != 0) {
        r.release(env);
        throwMessage(env, J.argument_exception, "Rectangles are four floats each");
        return null;
    }
    return r;
}

/// x0, y0, x1, y1 each
fn rects(e: Elements(c.jfloat)) ?[*]const capi.Rect {
    return @ptrCast(e.ptr());
}

// ---- Arrays ----

fn cSlice(p: anytype, n: i32) []const std.meta.Child(@typeInfo(@TypeOf(p)).optional.child) {
    return if (p) |q| q[0..@intCast(n)] else &.{};
}

/// An array of objects of `class`, each from `maker` called with `(env, item)`: a local
/// reference it deletes, or null to leave the entry null. Null with an exception thrown if
/// any failed
fn objects(env: Env, class: Class, items: anytype, maker: anytype) c.jobjectArray {
    const array = jni(env, "NewObjectArray", .{ @as(c.jsize, @intCast(items.len)), class, null }) orelse return null;
    for (items, 0..) |item, i| {
        const obj = (if (@typeInfo(@TypeOf(maker)) == .@"struct") maker.make(env, item) else maker(env, item)) catch return null;
        if (obj == null) continue;
        jni(env, "SetObjectArrayElement", .{ array, @as(c.jsize, @intCast(i)), obj });
        jni(env, "DeleteLocalRef", .{obj});
    }
    return array;
}

fn primitiveArray(env: Env, comptime T: type, items: []const T) Return("New" ++ jniTypeName(T) ++ "Array") {
    const name = comptime jniTypeName(T);
    const n: c.jsize = @intCast(items.len);
    const array = jni(env, "New" ++ name ++ "Array", .{n}) orelse return null;
    if (n > 0) jni(env, "Set" ++ name ++ "ArrayRegion", .{ array, 0, n, items.ptr });
    return array;
}

fn dropLocal(env: Env, ref: Object) void {
    if (ref != null) jni(env, "DeleteLocalRef", .{ref});
}

/// A local reference to a Java string for `s`, failing if it couldn't be made
fn stringOrFail(env: Env, s: ?[*:0]const u8) error{Failed}!String {
    if (s == null) return null;
    return cString(env, s) orelse error.Failed;
}

fn handle(comptime T: type, h: c.jlong) *T {
    return @ptrFromInt(@as(usize, @intCast(h)));
}

fn toHandle(p: anytype) c.jlong {
    return @intCast(@intFromPtr(p));
}

fn jbool(b: bool) c.jboolean {
    return @intFromBool(b);
}

// ---- The Native class ----

const Native = struct {
    /// password may be null; em 0 keeps MuPDF's text size; book_font as TPZ_BOOK_FONT_*;
    /// max_store 0 its default cache
    pub fn open(env: Env, _: Class, path: String, password: String, em: c.jfloat, publisher_styles: c.jboolean, book_font: c.jint, max_store: c.jlong) callconv(.c) c.jlong {
        const p = utf8(env, path) orelse return 0;
        defer free(p);
        const pw = optUtf8(env, password) catch return 0;
        defer freeSecret(pw);
        const options: capi.OpenOptions = .{
            .password = ptr(pw),
            .em = em,
            .publisher_styles = publisher_styles != 0,
            .book_font = book_font,
            .max_store = if (max_store > 0) @intCast(max_store) else 0,
        };
        var doc: ?*Document = null;
        var err: [256]u8 = @splat(0);
        const st = capi.tpz_open_with_options(p.ptr, &options, &doc, &err, err.len);
        if (st == .ok) return toHandle(doc.?);
        throwStatus(env, st, @ptrCast(&err), "Can't open this document");
        return 0;
    }

    pub fn close(_: Env, _: Class, doc: c.jlong) callconv(.c) void {
        if (doc != 0) capi.tpz_close(handle(Document, doc));
    }

    pub fn pageCount(_: Env, _: Class, doc: c.jlong) callconv(.c) c.jint {
        return capi.tpz_page_count(handle(Document, doc));
    }

    pub fn isReflowable(_: Env, _: Class, doc: c.jlong) callconv(.c) c.jboolean {
        return jbool(capi.tpz_is_reflowable(handle(Document, doc)));
    }

    pub fn isPdf(_: Env, _: Class, doc: c.jlong) callconv(.c) c.jboolean {
        return jbool(capi.tpz_is_pdf(handle(Document, doc)));
    }

    /// MuPDF's metadata for key, such as "info:Title"; null if absent
    pub fn metadata(env: Env, _: Class, doc: c.jlong, key: String) callconv(.c) String {
        const k = utf8(env, key) orelse return null;
        defer free(k);
        var value: [1024]u8 = undefined;
        if (!capi.tpz_metadata(handle(Document, doc), k.ptr, &value, value.len)) return null;
        return cString(env, @ptrCast(&value));
    }

    /// A date's metadata in seconds since 1970; Long.MIN_VALUE if absent or not a PDF date
    pub fn metadataDate(env: Env, _: Class, doc: c.jlong, key: String) callconv(.c) c.jlong {
        const k = utf8(env, key) orelse return std.math.minInt(c.jlong);
        defer free(k);
        var seconds: i64 = undefined;
        return if (capi.tpz_metadata_date(handle(Document, doc), k.ptr, &seconds)) seconds else std.math.minInt(c.jlong);
    }

    /// Each page's width and height in points, as [w0, h0, w1, h1, ...]
    pub fn pageSizes(env: Env, _: Class, doc: c.jlong) callconv(.c) c.jfloatArray {
        const d = handle(Document, doc);
        const count = capi.tpz_page_count(d);
        const out = jni(env, "NewFloatArray", .{count * 2}) orelse return null;
        const elements = jni(env, "GetFloatArrayElements", .{ out, null }) orelse return null;
        const sizes = elements[0..@intCast(count * 2)];
        for (0..@intCast(count)) |i| _ = capi.tpz_page_size(d, @intCast(i), &sizes[2 * i], &sizes[2 * i + 1]);
        jni(env, "ReleaseFloatArrayElements", .{ out, elements, 0 });
        return out;
    }

    pub fn setMetadata(env: Env, _: Class, doc: c.jlong, key: String, value: String) callconv(.c) void {
        const k = utf8(env, key) orelse return;
        defer free(k);
        const v = utf8(env, value) orelse return;
        defer free(v);
        _ = edited(env, capi.tpz_set_metadata(handle(Document, doc), k.ptr, v.ptr), doc, "Can't change the properties");
    }

    // ---- Rendering ----

    pub fn newRenderContext(env: Env, _: Class, doc: c.jlong) callconv(.c) c.jlong {
        const ctx = capi.tpz_render_context_new(handle(Document, doc)) orelse {
            throwStatus(env, .out_of_memory, null, "Can't make a render context");
            return 0;
        };
        return toHandle(ctx);
    }

    pub fn freeRenderContext(_: Env, _: Class, ctx: c.jlong) callconv(.c) void {
        if (ctx != 0) capi.tpz_render_context_free(handle(RenderContext, ctx));
    }

    /// The page, or with a positive clip_w only that tile, at `scale` pixels per point
    pub fn renderPage(env: Env, _: Class, doc: c.jlong, ctx: c.jlong, page: c.jint, scale: c.jfloat, rotation: c.jint, dark: c.jboolean, clip_x: c.jint, clip_y: c.jint, clip_w: c.jint, clip_h: c.jint) callconv(.c) Object {
        const clip: capi.Clip = .{ .x = clip_x, .y = clip_y, .w = clip_w, .h = clip_h };
        var pix: capi.Pixmap = undefined;
        const st = capi.tpz_render_page(handle(Document, doc), handle(RenderContext, ctx), page, scale, rotation, dark != 0, if (clip_w > 0) &clip else null, &pix);
        return rendered(env, ctx, st, &pix);
    }

    pub fn renderThumbnail(env: Env, _: Class, doc: c.jlong, ctx: c.jlong, page: c.jint, width: c.jint, height: c.jint, dark: c.jboolean) callconv(.c) Object {
        var pix: capi.Pixmap = undefined;
        const st = capi.tpz_render_thumbnail(handle(Document, doc), handle(RenderContext, ctx), page, width, height, dark != 0, &pix);
        return rendered(env, ctx, st, &pix);
    }

    // ---- Reading ----

    pub fn outline(env: Env, _: Class, doc: c.jlong) callconv(.c) c.jobjectArray {
        var items: ?[*]capi.OutlineItem = null;
        var n: i32 = 0;
        if (!read(env, capi.tpz_outline(handle(Document, doc), &items, &n), "Can't read the contents")) return null;
        defer release(items);
        return objects(env, J.outline_item, cSlice(items, n), struct {
            fn make(e: Env, item: capi.OutlineItem) !Object {
                const title = try stringOrFail(e, item.title);
                defer dropLocal(e, title);
                return new(e, J.outline_item, J.outline_item_new, .{ title, item.page, item.y, item.depth }) orelse error.Failed;
            }
        }.make);
    }

    /// Returns where the bookmark went in the outline
    pub fn addBookmark(env: Env, _: Class, doc: c.jlong, title: String, page: c.jint, y: c.jfloat) callconv(.c) c.jint {
        const t = utf8(env, title) orelse return -1;
        defer free(t);
        var index: i32 = -1;
        _ = edited(env, capi.tpz_add_bookmark(handle(Document, doc), t.ptr, page, y, &index), doc, "Can't add the bookmark");
        return index;
    }

    pub fn canEditBookmark(_: Env, _: Class, doc: c.jlong, index: c.jint, edit: c.jint) callconv(.c) c.jboolean {
        return jbool(capi.tpz_can_edit_bookmark(handle(Document, doc), index, edit));
    }

    /// Returns where the bookmark went; title only renames
    pub fn editBookmark(env: Env, _: Class, doc: c.jlong, index: c.jint, edit: c.jint, title: String) callconv(.c) c.jint {
        const t = optUtf8(env, title) catch return -1;
        defer free(t);
        var at: i32 = -1;
        _ = edited(env, capi.tpz_edit_bookmark(handle(Document, doc), index, edit, ptr(t), &at), doc, "Can't change the bookmark");
        return at;
    }

    /// Null when the document labels no pages
    pub fn pageLabels(env: Env, _: Class, doc: c.jlong) callconv(.c) c.jobjectArray {
        var labels: ?[*]?[*:0]const u8 = null;
        var n: i32 = 0;
        if (!read(env, capi.tpz_page_labels(handle(Document, doc), &labels, &n), "Can't read the page labels")) return null;
        defer release(labels);
        return objects(env, J.string, (labels orelse return null)[0..@intCast(n)], stringOrFail);
    }

    pub fn pageLinks(env: Env, _: Class, doc: c.jlong, page: c.jint) callconv(.c) c.jobjectArray {
        var links: ?[*]capi.Link = null;
        var n: i32 = 0;
        if (!read(env, capi.tpz_page_links(handle(Document, doc), page, &links, &n), "Can't read the page's links")) return null;
        defer release(links);
        return objects(env, J.link, cSlice(links, n), struct {
            fn make(e: Env, l: capi.Link) !Object {
                const uri = try stringOrFail(e, l.uri);
                defer dropLocal(e, uri);
                return new(e, J.link, J.link_new, .{ l.x0, l.y0, l.x1, l.y1, l.page, l.y, uri }) orelse error.Failed;
            }
        }.make);
    }

    pub fn searchPage(env: Env, _: Class, doc: c.jlong, page: c.jint, query: String, flags: c.jint) callconv(.c) c.jobjectArray {
        const q = utf8(env, query) orelse return null;
        defer free(q);
        var found: ?[*]capi.SearchMatch = null;
        var n: i32 = 0;
        if (!read(env, capi.tpz_search_page(handle(Document, doc), page, q.ptr, @bitCast(flags), &found, &n), "Can't search the page")) return null;
        defer release(found);
        return objects(env, J.search_match, cSlice(found, n), struct {
            page: c.jint,
            fn make(m: @This(), e: Env, match: capi.SearchMatch) !Object {
                const boxes = primitiveArray(e, c.jfloat, @ptrCast(match.rects[0..@intCast(match.rect_count)])) orelse return error.Failed;
                defer dropLocal(e, boxes);
                const context = try stringOrFail(e, match.context);
                defer dropLocal(e, context);
                var start: c.jint = 0;
                var length: c.jint = 0;
                if (match.context) |text| {
                    // Bytes become UTF-16 indices, as Kotlin counts them
                    const s: usize = @intCast(match.match_start);
                    start = utf16Length(text[0..s]);
                    length = utf16Length(text[s..][0..@intCast(match.match_len)]);
                }
                return new(e, J.search_match, J.search_match_new, .{ m.page, boxes, context, start, length }) orelse error.Failed;
            }
        }{ .page = page });
    }

    /// How many times query occurs on each of pages, as many counts
    pub fn countMatches(env: Env, _: Class, doc: c.jlong, query: String, flags: c.jint, pages: c.jintArray) callconv(.c) c.jintArray {
        const q = utf8(env, query) orelse return null;
        defer free(q);
        const list = Elements(c.jint).get(env, pages) orelse return null;
        defer list.release(env);
        const counts = allocOrThrow(env, i32, list.items.len) orelse return null;
        defer allocator.free(counts);
        const st = capi.tpz_count_matches(handle(Document, doc), q.ptr, @bitCast(flags), list.ptr(), list.len(), if (counts.len > 0) counts.ptr else null);
        if (!read(env, st, "Can't search the pages")) return null;
        return primitiveArray(env, c.jint, counts);
    }

    pub fn textAt(_: Env, _: Class, doc: c.jlong, page: c.jint, x: c.jfloat, y: c.jfloat) callconv(.c) c.jboolean {
        return jbool(capi.tpz_text_at(handle(Document, doc), page, x, y));
    }

    /// points is [ax, ay, bx, by], widened in place
    pub fn snapSelection(env: Env, _: Class, doc: c.jlong, page: c.jint, points: c.jfloatArray, mode: c.jint) callconv(.c) void {
        var p = floats(env, points, 4, "Four coordinates, please") orelse return;
        if (!read(env, capi.tpz_snap_selection(handle(Document, doc), page, &p[0], &p[1], &p[2], &p[3], mode), "Can't select there")) return;
        jni(env, "SetFloatArrayRegion", .{ points, 0, 4, &p });
    }

    pub fn selectionRects(env: Env, _: Class, doc: c.jlong, page: c.jint, ax: c.jfloat, ay: c.jfloat, bx: c.jfloat, by: c.jfloat) callconv(.c) c.jfloatArray {
        var boxes: ?[*]capi.Rect = null;
        var n: i32 = 0;
        if (!read(env, capi.tpz_selection_rects(handle(Document, doc), page, ax, ay, bx, by, &boxes, &n), "Can't select there")) return null;
        defer release(boxes);
        const items: []const c.jfloat = @ptrCast(cSlice(boxes, n));
        return primitiveArray(env, c.jfloat, items);
    }

    pub fn selectionText(env: Env, _: Class, doc: c.jlong, page: c.jint, ax: c.jfloat, ay: c.jfloat, bx: c.jfloat, by: c.jfloat) callconv(.c) String {
        var text: ?[*:0]u8 = null;
        if (!read(env, capi.tpz_selection_text(handle(Document, doc), page, ax, ay, bx, by, &text), "Can't copy the text")) return null;
        defer release(text);
        return cString(env, text);
    }

    pub fn wordsFrom(env: Env, _: Class, doc: c.jlong, page: c.jint, y: c.jfloat) callconv(.c) String {
        var words: ?[*:0]u8 = null;
        if (!read(env, capi.tpz_words_from(handle(Document, doc), page, y, &words), "Can't read the page")) return null;
        defer release(words);
        return cString(env, words);
    }

    /// [page, y] where the words are near page near, or null if nowhere near
    pub fn findNear(env: Env, _: Class, doc: c.jlong, words: String, near: c.jint) callconv(.c) c.jfloatArray {
        const w = utf8(env, words) orelse return null;
        defer free(w);
        var page: i32 = -1;
        var y: f32 = 0;
        if (!read(env, capi.tpz_find_near(handle(Document, doc), w.ptr, near, &page, &y), "Can't search the document")) return null;
        if (page < 0) return null;
        return primitiveArray(env, c.jfloat, &.{ @floatFromInt(page), y });
    }

    pub fn layers(env: Env, _: Class, doc: c.jlong) callconv(.c) c.jobjectArray {
        var items: ?[*]capi.Layer = null;
        var n: i32 = 0;
        if (!edited(env, capi.tpz_layers(handle(Document, doc), &items, &n), doc, "Can't read the layers")) return null;
        defer release(items);
        return objects(env, J.layer, cSlice(items, n), struct {
            fn make(e: Env, l: capi.Layer) !Object {
                const text = try stringOrFail(e, l.text);
                defer dropLocal(e, text);
                return new(e, J.layer, J.layer_new, .{ text, l.depth, l.kind, jbool(l.shown), jbool(l.locked) }) orelse error.Failed;
            }
        }.make);
    }

    pub fn toggleLayer(env: Env, _: Class, doc: c.jlong, index: c.jint) callconv(.c) void {
        _ = edited(env, capi.tpz_toggle_layer(handle(Document, doc), index), doc, "Can't show or hide the layer");
    }

    // ---- Annotations ----

    pub fn pageAnnots(env: Env, _: Class, doc: c.jlong, page: c.jint) callconv(.c) c.jobjectArray {
        var annots: ?[*]capi.Annot = null;
        var n: i32 = 0;
        if (!read(env, capi.tpz_page_annots(handle(Document, doc), page, &annots, &n), "Can't read the page's annotations")) return null;
        defer release(annots);
        return objects(env, J.annot, cSlice(annots, n), struct {
            fn make(e: Env, a: capi.Annot) !Object {
                const contents = try stringOrFail(e, a.contents);
                defer dropLocal(e, contents);
                const author = try stringOrFail(e, a.author);
                defer dropLocal(e, author);
                return new(e, J.annot, J.annot_new, .{
                    a.id,       a.type,     a.widget,       jbool(a.readonly), jbool(a.has_color),
                    a.rect.x0,  a.rect.y0,  a.rect.x1,      a.rect.y1,         a.color[0],
                    a.color[1], a.color[2], a.border_width, a.font_size,       contents,
                    author,     a.modified, a.in_reply_to,  a.font,
                }) orelse error.Failed;
            }
        }.make);
    }

    pub fn setAnnotAuthor(env: Env, _: Class, name: String) callconv(.c) void {
        const n = optUtf8(env, name) catch return;
        defer free(n);
        capi.tpz_set_annot_author(ptr(n));
    }

    /// rects as x0, y0, x1, y1 each; returns the new annotation's id
    pub fn addTextMarkup(env: Env, _: Class, doc: c.jlong, page: c.jint, kind: c.jint, quads: c.jfloatArray, color: c.jfloatArray) callconv(.c) c.jint {
        const col = rgb(env, color) orelse return 0;
        const r = rectElements(env, quads) orelse return 0;
        defer r.release(env);
        var id: i32 = 0;
        _ = edited(env, capi.tpz_add_text_markup(handle(Document, doc), page, kind, rects(r), @divExact(r.len(), 4), &col, &id), doc, "Can't mark the text up");
        return id;
    }

    /// Returns the annotation's id, which may change
    pub fn remark(env: Env, _: Class, doc: c.jlong, page: c.jint, id: c.jint, kind: c.jint, color: c.jfloatArray) callconv(.c) c.jint {
        const col = rgb(env, color) orelse return 0;
        var changed: i32 = id;
        _ = edited(env, capi.tpz_remark(handle(Document, doc), page, &changed, kind, &col), doc, "Can't change the markup");
        return changed;
    }

    pub fn deleteAnnot(env: Env, _: Class, doc: c.jlong, page: c.jint, id: c.jint) callconv(.c) void {
        _ = edited(env, capi.tpz_delete_annot(handle(Document, doc), page, id), doc, "Can't delete the annotation");
    }

    /// points as x, y pairs, strokes[i] of them in stroke i; returns the new annotation's id
    pub fn addInk(env: Env, _: Class, doc: c.jlong, page: c.jint, strokes: c.jintArray, points: c.jfloatArray, width: c.jfloat, color: c.jfloatArray, opacity: c.jfloat) callconv(.c) c.jint {
        const col = rgb(env, color) orelse return 0;
        const counts = Elements(c.jint).get(env, strokes) orelse return 0;
        defer counts.release(env);
        const xy = Elements(c.jfloat).get(env, points) orelse return 0;
        defer xy.release(env);
        if (xy.items.len % 2 != 0) {
            throwMessage(env, J.argument_exception, "Points are x, y pairs");
            return 0;
        }
        var id: i32 = 0;
        const st = capi.tpz_add_ink(handle(Document, doc), page, counts.ptr(), counts.len(), xy.ptr(), @divExact(xy.len(), 2), width, &col, opacity, &id);
        _ = edited(env, st, doc, "Can't add the drawing");
        return id;
    }

    /// rgb null keeps the color, width 0 the stroke
    pub fn setAnnotStyle(env: Env, _: Class, doc: c.jlong, page: c.jint, id: c.jint, color: c.jfloatArray, width: c.jfloat) callconv(.c) void {
        const col = optRgb(env, color) catch return;
        _ = edited(env, capi.tpz_set_annot_style(handle(Document, doc), page, id, if (col) |*k| k else null, width), doc, "Can't change the annotation");
    }

    /// Returns the new note's id
    pub fn addNote(env: Env, _: Class, doc: c.jlong, page: c.jint, x: c.jfloat, y: c.jfloat, color: c.jfloatArray, text: String) callconv(.c) c.jint {
        const col = rgb(env, color) orelse return 0;
        const t = utf8(env, text) orelse return 0;
        defer free(t);
        var id: i32 = 0;
        _ = edited(env, capi.tpz_add_note(handle(Document, doc), page, x, y, &col, t.ptr, &id), doc, "Can't add the note");
        return id;
    }

    pub fn setAnnotContents(env: Env, _: Class, doc: c.jlong, page: c.jint, id: c.jint, text: String) callconv(.c) void {
        const t = utf8(env, text) orelse return;
        defer free(t);
        _ = edited(env, capi.tpz_set_annot_contents(handle(Document, doc), page, id, t.ptr), doc, "Can't change the note");
    }

    /// Returns the reply's id
    pub fn addReply(env: Env, _: Class, doc: c.jlong, page: c.jint, parent: c.jint, text: String) callconv(.c) c.jint {
        const t = utf8(env, text) orelse return 0;
        defer free(t);
        var id: i32 = 0;
        _ = edited(env, capi.tpz_add_reply(handle(Document, doc), page, parent, t.ptr, &id), doc, "Can't add the reply");
        return id;
    }

    /// Returns the new free text's id
    pub fn addFreeText(env: Env, _: Class, doc: c.jlong, page: c.jint, x: c.jfloat, y: c.jfloat, text: String, font: c.jint, size: c.jfloat, color: c.jfloatArray) callconv(.c) c.jint {
        const col = rgb(env, color) orelse return 0;
        const t = utf8(env, text) orelse return 0;
        defer free(t);
        var id: i32 = 0;
        _ = edited(env, capi.tpz_add_free_text(handle(Document, doc), page, x, y, t.ptr, font, size, &col, &id), doc, "Can't add the text");
        return id;
    }

    pub fn updateFreeText(env: Env, _: Class, doc: c.jlong, page: c.jint, id: c.jint, text: String, font: c.jint, size: c.jfloat, color: c.jfloatArray) callconv(.c) void {
        const col = rgb(env, color) orelse return;
        const t = utf8(env, text) orelse return;
        defer free(t);
        _ = edited(env, capi.tpz_update_free_text(handle(Document, doc), page, id, t.ptr, font, size, &col), doc, "Can't change the text");
    }

    pub fn toggleWidget(env: Env, _: Class, doc: c.jlong, page: c.jint, id: c.jint) callconv(.c) void {
        _ = edited(env, capi.tpz_toggle_widget(handle(Document, doc), page, id), doc, "Can't change the field");
    }

    pub fn setTextWidgetValue(env: Env, _: Class, doc: c.jlong, page: c.jint, id: c.jint, text: String) callconv(.c) void {
        const t = utf8(env, text) orelse return;
        defer free(t);
        _ = edited(env, capi.tpz_set_text_widget_value(handle(Document, doc), page, id, t.ptr), doc, "Can't fill the field in");
    }

    pub fn addSignature(env: Env, _: Class, doc: c.jlong, page: c.jint, path: String, x: c.jfloat, y: c.jfloat, max_w: c.jfloat, max_h: c.jfloat) callconv(.c) c.jint {
        const p = utf8(env, path) orelse return 0;
        defer free(p);
        var id: i32 = 0;
        _ = edited(env, capi.tpz_add_signature(handle(Document, doc), page, p.ptr, x, y, max_w, max_h, &id), doc, "Can't add the signature");
        return id;
    }

    pub fn transformAnnot(env: Env, _: Class, doc: c.jlong, page: c.jint, id: c.jint, matrix: c.jfloatArray, border_scale: c.jfloat) callconv(.c) void {
        const m = floats(env, matrix, 6, "A matrix has six numbers") orelse return;
        _ = edited(env, capi.tpz_transform_annot(handle(Document, doc), page, id, &m, border_scale), doc, "Can't move the annotation");
    }

    pub fn addImage(env: Env, _: Class, doc: c.jlong, page: c.jint, image: c.jbyteArray, x: c.jfloat, y: c.jfloat, max_w: c.jfloat, max_h: c.jfloat) callconv(.c) c.jint {
        const bytes = Elements(c.jbyte).get(env, image) orelse return 0;
        defer bytes.release(env);
        var id: i32 = 0;
        const st: Status = if (bytes.items.len == 0) .invalid_argument else capi.tpz_add_image_stamp_memory(handle(Document, doc), page, @ptrCast(bytes.items.ptr), bytes.items.len, x, y, max_w, max_h, &id);
        _ = edited(env, st, doc, "Can't add the picture");
        return id;
    }

    pub fn addShape(env: Env, _: Class, doc: c.jlong, page: c.jint, shape: c.jint, ax: c.jfloat, ay: c.jfloat, bx: c.jfloat, by: c.jfloat, color: c.jfloatArray, width: c.jfloat) callconv(.c) c.jint {
        const col = rgb(env, color) orelse return 0;
        var id: i32 = 0;
        _ = edited(env, capi.tpz_add_shape(handle(Document, doc), page, shape, ax, ay, bx, by, &col, width, &id), doc, "Can't draw the shape");
        return id;
    }

    /// rects: x0, y0, x1, y1 each; rgb null for black
    pub fn addRedaction(env: Env, _: Class, doc: c.jlong, page: c.jint, quads: c.jfloatArray, color: c.jfloatArray, text: String) callconv(.c) c.jint {
        const col = optRgb(env, color) catch return 0;
        const t = optUtf8(env, text) catch return 0;
        defer free(t);
        const r = rectElements(env, quads) orelse return 0;
        defer r.release(env);
        var id: i32 = 0;
        const st = capi.tpz_add_redaction(handle(Document, doc), page, rects(r), @divExact(r.len(), 4), if (col) |*k| k else null, ptr(t), &id);
        _ = edited(env, st, doc, "Can't mark for redaction");
        return id;
    }

    pub fn hasRedactions(_: Env, _: Class, doc: c.jlong) callconv(.c) c.jboolean {
        return jbool(capi.tpz_has_redactions(handle(Document, doc)));
    }

    pub fn applyRedactions(env: Env, _: Class, doc: c.jlong) callconv(.c) c.jint {
        var pages: i32 = 0;
        _ = edited(env, capi.tpz_apply_redactions(handle(Document, doc), &pages), doc, "Can't apply the redactions");
        return pages;
    }

    // ---- Pages ----

    pub fn deletePages(env: Env, _: Class, doc: c.jlong, pages: c.jintArray) callconv(.c) void {
        const list = Elements(c.jint).get(env, pages) orelse return;
        defer list.release(env);
        _ = edited(env, capi.tpz_delete_pages(handle(Document, doc), list.ptr(), list.len()), doc, "Can't delete the pages");
    }

    pub fn movePages(env: Env, _: Class, doc: c.jlong, pages: c.jintArray, before: c.jint) callconv(.c) void {
        const list = Elements(c.jint).get(env, pages) orelse return;
        defer list.release(env);
        _ = edited(env, capi.tpz_move_pages(handle(Document, doc), list.ptr(), list.len(), before), doc, "Can't move the pages");
    }

    pub fn rotatePages(env: Env, _: Class, doc: c.jlong, pages: c.jintArray, degrees: c.jint) callconv(.c) void {
        const list = Elements(c.jint).get(env, pages) orelse return;
        defer list.release(env);
        _ = edited(env, capi.tpz_rotate_pages(handle(Document, doc), list.ptr(), list.len(), degrees), doc, "Can't turn the pages");
    }

    pub fn cropPages(env: Env, _: Class, doc: c.jlong, pages: c.jintArray, margin: c.jfloat, to_content: c.jboolean, same_size: c.jboolean) callconv(.c) void {
        const list = Elements(c.jint).get(env, pages) orelse return;
        defer list.release(env);
        const st = capi.tpz_crop_pages(handle(Document, doc), list.ptr(), list.len(), margin, to_content != 0, same_size != 0);
        _ = edited(env, st, doc, "Can't crop the pages");
    }

    pub fn croppedPages(env: Env, _: Class, doc: c.jlong) callconv(.c) c.jbooleanArray {
        const d = handle(Document, doc);
        var cropped: ?[*]bool = null;
        if (!edited(env, capi.tpz_cropped_pages(d, &cropped), doc, "Can't read the crops")) return null;
        defer release(cropped);
        // bool and jboolean are both a byte of 0 or 1
        const items: []const c.jboolean = @ptrCast(cSlice(cropped, capi.tpz_page_count(d)));
        return primitiveArray(env, c.jboolean, items);
    }

    /// Returns how many pages went in
    pub fn insertFile(env: Env, _: Class, doc: c.jlong, at: c.jint, path: String) callconv(.c) c.jint {
        const p = utf8(env, path) orelse return 0;
        defer free(p);
        var inserted: i32 = 0;
        _ = edited(env, capi.tpz_insert_file(handle(Document, doc), at, p.ptr, &inserted), doc, "Can't insert the pages");
        return inserted;
    }

    pub fn extractPages(env: Env, _: Class, doc: c.jlong, pages: c.jintArray, path: String) callconv(.c) void {
        const p = utf8(env, path) orelse return;
        defer free(p);
        const list = Elements(c.jint).get(env, pages) orelse return;
        defer list.release(env);
        _ = edited(env, capi.tpz_extract_pages(handle(Document, doc), list.ptr(), list.len(), p.ptr), doc, "Can't write the pages");
    }

    /// flags: 1 flatten annotations, 2 flatten fields, 4 redraw fields, 8 deny printing,
    /// 16 deny copying, 32 deny editing. Throws with MuPDF's message on failure
    pub fn rewrite(env: Env, _: Class, src: String, password: String, dst: String, compress: c.jint, flags: c.jint, mode: c.jint, user: String, owner: String) callconv(.c) void {
        const s = utf8(env, src) orelse return;
        defer free(s);
        const d = utf8(env, dst) orelse return;
        defer free(d);
        const pw = optUtf8(env, password) catch return;
        defer freeSecret(pw);
        const u = optUtf8(env, user) catch return;
        defer freeSecret(u);
        const o = optUtf8(env, owner) catch return;
        defer freeSecret(o);
        const opts: capi.RewriteOptions = .{
            .compress = compress,
            .flatten_annots = flags & 1 != 0,
            .flatten_fields = flags & 2 != 0,
            .redraw_fields = flags & 4 != 0,
            .password = mode,
            .user_password = ptr(u),
            .owner_password = ptr(o),
            .deny_print = flags & 8 != 0,
            .deny_copy = flags & 16 != 0,
            .deny_edit = flags & 32 != 0,
        };
        var err: [256]u8 = @splat(0);
        const st = capi.tpz_rewrite(s.ptr, ptr(pw), d.ptr, &opts, &err, err.len);
        if (st != .ok) throwStatus(env, st, @ptrCast(&err), "Can't write the PDF");
    }

    // ---- Undo and saving ----

    pub fn canUndo(_: Env, _: Class, doc: c.jlong) callconv(.c) c.jboolean {
        return jbool(capi.tpz_can_undo(handle(Document, doc)));
    }

    pub fn canRedo(_: Env, _: Class, doc: c.jlong) callconv(.c) c.jboolean {
        return jbool(capi.tpz_can_redo(handle(Document, doc)));
    }

    pub fn undo(env: Env, _: Class, doc: c.jlong) callconv(.c) c.jintArray {
        var changed: capi.Changed = undefined;
        if (!edited(env, capi.tpz_undo(handle(Document, doc), &changed), doc, "Can't undo")) return null;
        return primitiveArray(env, c.jint, &.{ changed.kind, changed.page });
    }

    pub fn redo(env: Env, _: Class, doc: c.jlong) callconv(.c) c.jintArray {
        var changed: capi.Changed = undefined;
        if (!edited(env, capi.tpz_redo(handle(Document, doc), &changed), doc, "Can't redo")) return null;
        return primitiveArray(env, c.jint, &.{ changed.kind, changed.page });
    }

    pub fn canSaveIncrementally(_: Env, _: Class, doc: c.jlong) callconv(.c) c.jboolean {
        return jbool(capi.tpz_can_save_incrementally(handle(Document, doc)));
    }

    pub fn save(env: Env, _: Class, doc: c.jlong, path: String, incremental: c.jboolean) callconv(.c) void {
        const p = utf8(env, path) orelse return;
        defer free(p);
        _ = edited(env, capi.tpz_save(handle(Document, doc), p.ptr, incremental != 0), doc, "Can't save the PDF");
    }
};

/// A Bitmap on Android, or a NativeBitmap holding RGBA bytes on desktop JVM
fn bitmapOf(env: Env, pix: *const capi.Pixmap) Object {
    if (is_android) {
        const args = values(.{ pix.width, pix.height, J.argb_8888 });
        const bitmap = jni(env, "CallStaticObjectMethodA", .{ J.bitmap, J.bitmap_create, &args }) orelse return null;
        var info: c.AndroidBitmapInfo = undefined;
        var pixels: ?*anyopaque = null;
        if (c.AndroidBitmap_getInfo(env, bitmap, &info) != c.ANDROID_BITMAP_RESULT_SUCCESS or
            c.AndroidBitmap_lockPixels(env, bitmap, &pixels) != c.ANDROID_BITMAP_RESULT_SUCCESS)
        {
            dropLocal(env, bitmap);
            throwStatus(env, .render_failed, null, "Can't fill the page's bitmap");
            return null;
        }
        const dst: [*]u8 = @ptrCast(pixels.?);
        const row: usize = @intCast(pix.width * 4);
        for (0..@intCast(pix.height)) |y| {
            @memcpy(dst[y * info.stride ..][0..row], pix.samples.?[y * @as(usize, @intCast(pix.stride)) ..][0..row]);
        }
        _ = c.AndroidBitmap_unlockPixels(env, bitmap);
        return bitmap;
    }
    const row: usize = @intCast(pix.width * 4);
    const height: usize = @intCast(pix.height);
    const total = row * height;
    const bytes = jni(env, "NewByteArray", .{@as(c.jsize, @intCast(total))}) orelse return null;
    defer dropLocal(env, bytes);
    if (total > 0) {
        const src: [*]const c.jbyte = @ptrCast(pix.samples.?);
        const stride: usize = @intCast(pix.stride);
        if (stride == row) {
            jni(env, "SetByteArrayRegion", .{ bytes, 0, @as(c.jsize, @intCast(total)), src });
        } else {
            for (0..height) |y| {
                jni(env, "SetByteArrayRegion", .{
                    bytes,
                    @as(c.jsize, @intCast(y * row)),
                    @as(c.jsize, @intCast(row)),
                    src + y * stride,
                });
            }
        }
    }
    return new(env, J.bitmap, J.bitmap_create, .{ pix.width, pix.height, bytes });
}

/// A render's bitmap, freeing `pix`; null with an exception thrown if it failed
fn rendered(env: Env, ctx: c.jlong, st: Status, pix: *capi.Pixmap) Object {
    if (st != .ok) {
        // The render context's own message: the document's belongs to its thread
        const detail = if (st == .render_failed) capi.tpz_render_error(handle(RenderContext, ctx)) else null;
        throwStatus(env, st, detail, "Can't draw this page");
        return null;
    }
    defer capi.tpz_pixmap_free(pix);
    return bitmapOf(env, pix);
}

comptime {
    @export(&onLoad, .{ .name = "JNI_OnLoad" });
    // Names without underscores, which JNI would escape
    for (std.meta.declarations(Native)) |name| {
        @export(&@field(Native, name), .{ .name = "Java_io_arrufat_trapezist_core_Native_" ++ name });
    }
}
