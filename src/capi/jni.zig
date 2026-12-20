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
    choice_option: Class,
    choice_option_new: c.jmethodID,
    field_props: Class,
    field_props_new: c.jmethodID,
    page_numbering: Class,
    page_numbering_new: c.jmethodID,
    compare_change: Class,
    compare_change_new: c.jmethodID,
    compare_result: Class,
    compare_result_new: c.jmethodID,
    text_block: Class,
    text_block_new: c.jmethodID,
    font_info: Class,
    font_info_new: c.jmethodID,
    document_font: Class,
    document_font_new: c.jmethodID,
    document_family: Class,
    document_family_new: c.jmethodID,
    attachment_info: Class,
    attachment_info_new: c.jmethodID,
    extracted_image: Class,
    extracted_image_new: c.jmethodID,
    signature_info: Class,
    signature_info_new: c.jmethodID,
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
    J.choice_option = try globalClass(env, core ++ "ChoiceOption");
    J.field_props = try globalClass(env, core ++ "FieldProps");
    J.page_numbering = try globalClass(env, core ++ "PageNumbering");
    J.compare_change = try globalClass(env, core ++ "CompareChange");
    J.compare_result = try globalClass(env, core ++ "CompareResult");
    J.text_block = try globalClass(env, core ++ "TextBlock");
    J.font_info = try globalClass(env, core ++ "FontInfo");
    J.document_font = try globalClass(env, core ++ "DocumentFont");
    J.document_family = try globalClass(env, core ++ "DocumentFamily");
    J.attachment_info = try globalClass(env, core ++ "AttachmentInfo");
    J.extracted_image = try globalClass(env, core ++ "ExtractedImage");
    J.signature_info = try globalClass(env, core ++ "SignatureInfo");
    J.link_new = try method(env, J.link, "<init>", "(FFFFIFLjava/lang/String;)V");
    J.search_match_new = try method(env, J.search_match, "<init>", "(I[FLjava/lang/String;II)V");
    J.outline_item_new = try method(env, J.outline_item, "<init>", "(Ljava/lang/String;IFI)V");
    J.annot_new = try method(env, J.annot, "<init>", "(IIIZZFFFFFFFFFLjava/lang/String;Ljava/lang/String;JII)V");
    J.layer_new = try method(env, J.layer, "<init>", "(Ljava/lang/String;IIZZ)V");
    J.choice_option_new = try method(env, J.choice_option, "<init>", "(Ljava/lang/String;Ljava/lang/String;)V");
    J.field_props_new = try method(env, J.field_props, "<init>", "(Ljava/lang/String;Ljava/lang/String;ZZZLjava/lang/String;[Lio/arrufat/trapezist/core/ChoiceOption;)V");
    J.page_numbering_new = try method(env, J.page_numbering, "<init>", "(IILjava/lang/String;I)V");
    J.compare_change_new = try method(env, J.compare_change, "<init>", "(IIILjava/lang/String;F)V");
    J.compare_result_new = try method(env, J.compare_result, "<init>", "(IIIII[Lio/arrufat/trapezist/core/CompareChange;)V");
    J.text_block_new = try method(env, J.text_block, "<init>", "(FFFFFFLjava/lang/String;FZFFFFZFFFIIFFFZZ[I[F[Ljava/lang/String;F)V");
    J.font_info_new = try method(env, J.font_info, "<init>", "(Ljava/lang/String;Ljava/lang/String;ZZ)V");
    J.document_font_new = try method(env, J.document_font, "<init>", "(ILjava/lang/String;Ljava/lang/String;IZZZ)V");
    J.document_family_new = try method(env, J.document_family, "<init>", "(Ljava/lang/String;I[Lio/arrufat/trapezist/core/DocumentFont;)V");
    J.attachment_info_new = try method(env, J.attachment_info, "<init>", "(Ljava/lang/String;Ljava/lang/String;JII)V");
    J.extracted_image_new = try method(env, J.extracted_image, "<init>", "([BZ)V");
    J.signature_info_new = try method(env, J.signature_info, "<init>", "(Ljava/lang/String;Ljava/lang/String;JLjava/lang/String;Ljava/lang/String;IIIIIJLjava/lang/String;IJIZ)V");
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

/// The string at `i` of a Java String[], as `optUtf8`
fn optUtf8At(env: Env, array: c.jobjectArray, i: usize) error{OutOfMemory}!?[:0]u8 {
    const str = jni(env, "GetObjectArrayElement", .{ array, @as(c.jsize, @intCast(i)) });
    defer dropLocal(env, str);
    return optUtf8(env, @ptrCast(str));
}

/// The string at `i` of a Java String[], as `utf8`
fn utf8At(env: Env, array: c.jobjectArray, i: usize) ?[:0]u8 {
    const str = jni(env, "GetObjectArrayElement", .{ array, @as(c.jsize, @intCast(i)) });
    defer dropLocal(env, str);
    return utf8(env, @ptrCast(str));
}

/// A style run as ints: start, length, family, bold, italic, underline, strikethrough,
/// whether it sets its colour, its highlight's (1 set, 0 none, -1 kept), and its document
/// font's id (0 none)
const style_ints = 10;
/// And as floats: size, colour, highlight colour
const style_floats = 7;

fn styleInts(r: capi.StyleRun) [style_ints]c.jint {
    return .{ r.start, r.len, r.family, r.bold, r.italic, r.underline, r.strikethrough, @intFromBool(r.has_rgb), r.has_highlight, r.document_font };
}

fn styleFloats(r: capi.StyleRun) [style_floats]c.jfloat {
    return .{ r.size, r.rgb[0], r.rgb[1], r.rgb[2], r.highlight[0], r.highlight[1], r.highlight[2] };
}

fn styleRun(i: [style_ints]c.jint, f: [style_floats]c.jfloat, family_name: ?[*:0]const u8) capi.StyleRun {
    const byte = struct {
        fn b(v: c.jint) i8 {
            return std.math.cast(i8, v) orelse 2;
        }
    }.b;
    return .{
        .start = i[0],
        .len = i[1],
        .family = i[2],
        .family_name = family_name,
        .bold = byte(i[3]),
        .italic = byte(i[4]),
        .underline = byte(i[5]),
        .strikethrough = byte(i[6]),
        .has_rgb = i[7] != 0,
        .has_highlight = byte(i[8]),
        .document_font = i[9],
        .size = f[0],
        .rgb = f[1..4].*,
        .highlight = f[4..7].*,
    };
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

/// The file at `path` to read, opened with `password`
fn fileSource(path: [:0]const u8, password: ?[:0]u8) capi.Source {
    return .{ .path = path.ptr, .password = ptr(password) };
}

/// The file to write at `path`
fn fileDest(path: [:0]const u8) capi.Dest {
    return .{ .path = path.ptr };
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

/// Room for the message a call that takes an error buffer leaves when it fails
const ErrBuf = struct {
    bytes: [256]u8 = @splat(0),

    /// Whether `st` is ok; if not, throws with the call's message, or `fallback`
    fn check(self: *const ErrBuf, env: Env, st: Status, fallback: [*:0]const u8) bool {
        if (st == .ok) return true;
        throwStatus(env, st, @ptrCast(&self.bytes), fallback);
        return false;
    }
};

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
        c.jlong => "Long",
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

/// Style runs from Kotlin's `StyleRun.flatten`: each as `styleInts` and `styleFloats` give
/// them, and a family name or null
const StyleRuns = struct {
    runs: []capi.StyleRun,
    names: []?[:0]u8,

    /// Null with an exception thrown if they don't match or memory runs out
    fn get(env: Env, run_ints: c.jintArray, run_floats: c.jfloatArray, run_names: c.jobjectArray) ?StyleRuns {
        const ints = Elements(c.jint).get(env, run_ints) orelse return null;
        defer ints.release(env);
        const fl = Elements(c.jfloat).get(env, run_floats) orelse return null;
        defer fl.release(env);
        const n_runs = ints.items.len / style_ints;
        if (ints.items.len % style_ints != 0 or fl.items.len != n_runs * style_floats or (n_runs > 0 and (run_names == null or jni(env, "GetArrayLength", .{run_names}) != n_runs))) {
            throwMessage(env, J.argument_exception, "Style runs don't match");
            return null;
        }
        const runs = allocOrThrow(env, capi.StyleRun, n_runs) orelse return null;
        const names = allocOrThrow(env, ?[:0]u8, n_runs) orelse {
            allocator.free(runs);
            return null;
        };
        @memset(names, null);
        const self: StyleRuns = .{ .runs = runs, .names = names };
        for (runs, names, 0..) |*run, *name, k| {
            name.* = optUtf8At(env, run_names, k) catch {
                self.deinit();
                throwStatus(env, .out_of_memory, null, "Out of memory");
                return null;
            };
            run.* = styleRun(ints.items[k * style_ints ..][0..style_ints].*, fl.items[k * style_floats ..][0..style_floats].*, if (name.*) |n| n.ptr else null);
        }
        return self;
    }

    fn deinit(self: StyleRuns) void {
        for (self.names) |n| free(n);
        allocator.free(self.names);
        allocator.free(self.runs);
    }
};

fn primitiveArray(env: Env, comptime T: type, items: []const T) Return("New" ++ jniTypeName(T) ++ "Array") {
    const name = comptime jniTypeName(T);
    const n: c.jsize = @intCast(items.len);
    const array = jni(env, "New" ++ name ++ "Array", .{n}) orelse return null;
    if (n > 0) jni(env, "Set" ++ name ++ "ArrayRegion", .{ array, 0, n, items.ptr });
    return array;
}

/// A Java byte array of the `len` bytes at `data`, which a C call returned; frees them
fn byteArrayOut(env: Env, data: ?[*]u8, len: usize) c.jbyteArray {
    defer release(data);
    const bytes: []const c.jbyte = if (data) |d| @as([*]const c.jbyte, @ptrCast(d))[0..len] else &.{};
    return primitiveArray(env, c.jbyte, bytes);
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
        var err: ErrBuf = .{};
        const st = capi.tpz_open_with_options(p.ptr, &options, &doc, &err.bytes, err.bytes.len);
        if (!err.check(env, st, "Can't open this document")) return 0;
        return toHandle(doc.?);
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

    /// ink: null for the picture's own colours
    pub fn addSignature(env: Env, _: Class, doc: c.jlong, page: c.jint, path: String, x: c.jfloat, y: c.jfloat, max_w: c.jfloat, max_h: c.jfloat, ink: c.jfloatArray) callconv(.c) c.jint {
        const col = optRgb(env, ink) catch return 0;
        const p = utf8(env, path) orelse return 0;
        defer free(p);
        var id: i32 = 0;
        _ = edited(env, capi.tpz_add_signature(handle(Document, doc), page, p.ptr, x, y, max_w, max_h, if (col) |*k| k else null, &id), doc, "Can't add the signature");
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

    // ---- Capabilities & Extended APIs ----

    pub fn version(env: Env, _: Class) callconv(.c) String {
        return cString(env, capi.tpz_version());
    }

    pub fn ocrAvailable(_: Env, _: Class) callconv(.c) c.jboolean {
        return jbool(capi.tpz_ocr_available());
    }

    pub fn signingAvailable(_: Env, _: Class) callconv(.c) c.jboolean {
        return jbool(capi.tpz_signing_available());
    }

    pub fn recolorAvailable(_: Env, _: Class) callconv(.c) c.jboolean {
        return jbool(capi.tpz_recolor_available());
    }

    pub fn ocrLanguages(env: Env, _: Class) callconv(.c) c.jobjectArray {
        var langs: ?[*][*:0]const u8 = null;
        var n: i32 = 0;
        if (!read(env, capi.tpz_ocr_languages(&langs, &n), "Can't list OCR languages")) return null;
        defer release(langs);
        return objects(env, J.string, cSlice(langs, n), struct {
            fn make(e: Env, s: [*:0]const u8) !Object {
                return stringOrFail(e, s);
            }
        }.make);
    }

    pub fn setMetadataDate(env: Env, _: Class, doc: c.jlong, key: String, clear: c.jboolean, seconds: c.jlong) callconv(.c) void {
        const k = utf8(env, key) orelse return;
        defer free(k);
        _ = edited(env, capi.tpz_set_metadata_date(handle(Document, doc), k.ptr, clear != 0, seconds), doc, "Can't change the date");
    }

    pub fn addPolygon(env: Env, _: Class, doc: c.jlong, page: c.jint, points: c.jfloatArray, color: c.jfloatArray, width: c.jfloat) callconv(.c) c.jint {
        const col = rgb(env, color) orelse return 0;
        const xy = Elements(c.jfloat).get(env, points) orelse return 0;
        defer xy.release(env);
        if (xy.items.len % 2 != 0) {
            throwMessage(env, J.argument_exception, "Points are x, y pairs");
            return 0;
        }
        var id: i32 = 0;
        _ = edited(env, capi.tpz_add_polygon(handle(Document, doc), page, xy.ptr(), @divExact(xy.len(), 2), &col, width, &id), doc, "Can't draw the polygon");
        return id;
    }

    pub fn addCaret(env: Env, _: Class, doc: c.jlong, page: c.jint, x0: c.jfloat, y0: c.jfloat, x1: c.jfloat, y1: c.jfloat, color: c.jfloatArray, text: String) callconv(.c) c.jint {
        const col = rgb(env, color) orelse return 0;
        const t = optUtf8(env, text) catch return 0;
        defer free(t);
        var id: i32 = 0;
        _ = edited(env, capi.tpz_add_caret(handle(Document, doc), page, x0, y0, x1, y1, &col, ptr(t), &id), doc, "Can't add insertion mark");
        return id;
    }

    pub fn setStampImage(env: Env, _: Class, doc: c.jlong, page: c.jint, id: c.jint, image: c.jbyteArray) callconv(.c) void {
        const bytes = Elements(c.jbyte).get(env, image) orelse return;
        defer bytes.release(env);
        const st: Status = if (bytes.items.len == 0) .invalid_argument else capi.tpz_set_stamp_image_memory(handle(Document, doc), page, id, @ptrCast(bytes.items.ptr), bytes.items.len);
        _ = edited(env, st, doc, "Can't change the image");
    }

    pub fn addRedactionEx(env: Env, _: Class, doc: c.jlong, page: c.jint, quads: c.jfloatArray, color: c.jfloatArray, text: String, repeat: c.jboolean) callconv(.c) c.jint {
        const col = optRgb(env, color) catch return 0;
        const t = optUtf8(env, text) catch return 0;
        defer free(t);
        const r = rectElements(env, quads) orelse return 0;
        defer r.release(env);
        var id: i32 = 0;
        const st = capi.tpz_add_redaction_ex(handle(Document, doc), page, rects(r), @divExact(r.len(), 4), if (col) |*k| k else null, ptr(t), repeat != 0, &id);
        _ = edited(env, st, doc, "Can't mark for redaction");
        return id;
    }

    pub fn setOverlayText(env: Env, _: Class, doc: c.jlong, page: c.jint, id: c.jint, text: String) callconv(.c) void {
        const t = utf8(env, text) orelse return;
        defer free(t);
        _ = edited(env, capi.tpz_set_overlay_text(handle(Document, doc), page, id, t.ptr), doc, "Can't change overlay text");
    }

    pub fn overlayText(env: Env, _: Class, doc: c.jlong, page: c.jint, id: c.jint) callconv(.c) String {
        var text: ?[*:0]u8 = null;
        if (!read(env, capi.tpz_overlay_text(handle(Document, doc), page, id, &text), "Can't read overlay text")) return null;
        defer release(text);
        return cString(env, text);
    }

    pub fn setOverlayRepeat(env: Env, _: Class, doc: c.jlong, page: c.jint, id: c.jint, repeat: c.jboolean) callconv(.c) void {
        _ = edited(env, capi.tpz_set_overlay_repeat(handle(Document, doc), page, id, repeat != 0), doc, "Can't change overlay repeat");
    }

    pub fn overlayRepeats(_: Env, _: Class, doc: c.jlong, page: c.jint, id: c.jint) callconv(.c) c.jboolean {
        return jbool(capi.tpz_overlay_repeats(handle(Document, doc), page, id));
    }

    pub fn copyAnnot(env: Env, _: Class, doc: c.jlong, page: c.jint, id: c.jint) callconv(.c) c.jbyteArray {
        var data: ?[*]u8 = null;
        var len: usize = 0;
        if (!edited(env, capi.tpz_copy_annot(handle(Document, doc), page, id, &data, &len), doc, "Can't copy annotation")) return null;
        return byteArrayOut(env, data, len);
    }

    pub fn pasteAnnot(env: Env, _: Class, doc: c.jlong, page: c.jint, data: c.jbyteArray, has_pos: c.jboolean, x: c.jfloat, y: c.jfloat) callconv(.c) c.jint {
        const bytes = Elements(c.jbyte).get(env, data) orelse return 0;
        defer bytes.release(env);
        var id: i32 = 0;
        const st: Status = if (bytes.items.len == 0) .invalid_argument else capi.tpz_paste_annot(handle(Document, doc), page, @ptrCast(bytes.items.ptr), bytes.items.len, has_pos != 0, x, y, &id);
        _ = edited(env, st, doc, "Can't paste annotation");
        return id;
    }

    pub fn addLinks(env: Env, _: Class, doc: c.jlong, page: c.jint, quads: c.jfloatArray, uri: String) callconv(.c) void {
        const u = utf8(env, uri) orelse return;
        defer free(u);
        const r = rectElements(env, quads) orelse return;
        defer r.release(env);
        _ = edited(env, capi.tpz_add_links(handle(Document, doc), page, rects(r), @divExact(r.len(), 4), u.ptr), doc, "Can't add link");
    }

    pub fn addField(env: Env, _: Class, doc: c.jlong, page: c.jint, kind: c.jint, x0: c.jfloat, y0: c.jfloat, x1: c.jfloat, y1: c.jfloat, join: c.jint) callconv(.c) c.jint {
        var id: i32 = 0;
        _ = edited(env, capi.tpz_add_field(handle(Document, doc), page, kind, x0, y0, x1, y1, join, &id), doc, "Can't add form field");
        return id;
    }

    pub fn fieldProps(env: Env, _: Class, doc: c.jlong, page: c.jint, id: c.jint) callconv(.c) Object {
        var props: ?*capi.FieldProps = null;
        if (!edited(env, capi.tpz_field_props(handle(Document, doc), page, id, &props), doc, "Can't read field properties")) return null;
        defer release(props);
        const p = props orelse return null;
        const opts = objects(env, J.choice_option, cSlice(p.options, p.option_count), struct {
            fn make(e: Env, o: capi.ChoiceOption) !Object {
                const lbl = try stringOrFail(e, o.label);
                defer dropLocal(e, lbl);
                const val = try stringOrFail(e, o.export_value);
                defer dropLocal(e, val);
                return new(e, J.choice_option, J.choice_option_new, .{ lbl, val }) orelse error.Failed;
            }
        }.make) orelse return null;
        defer dropLocal(env, opts);
        const name = cString(env, p.name) orelse return null;
        defer dropLocal(env, name);
        const tooltip = cString(env, p.tooltip) orelse return null;
        defer dropLocal(env, tooltip);
        const value = cString(env, p.value) orelse return null;
        defer dropLocal(env, value);
        return new(env, J.field_props, J.field_props_new, .{ name, tooltip, jbool(p.read_only), jbool(p.required), jbool(p.multiline), value, opts });
    }

    pub fn setFieldProps(
        env: Env,
        _: Class,
        doc: c.jlong,
        page: c.jint,
        id: c.jint,
        name: String,
        tooltip: String,
        value: String,
        read_only: c.jboolean,
        required: c.jboolean,
        multiline: c.jboolean,
        option_labels: c.jobjectArray,
        option_values: c.jobjectArray,
    ) callconv(.c) void {
        const n = utf8(env, name) orelse return;
        defer free(n);
        const tt = utf8(env, tooltip) orelse return;
        defer free(tt);
        const v = utf8(env, value) orelse return;
        defer free(v);
        const has_opts = option_labels != null and option_values != null;
        var opt_labels: [][]u8 = &.{};
        var opt_vals: [][]u8 = &.{};
        var c_opts: []capi.ChoiceOption = &.{};
        var made: usize = 0;
        defer {
            for (0..made) |idx| {
                allocator.free(@as([:0]u8, @ptrCast(opt_labels[idx])));
                allocator.free(@as([:0]u8, @ptrCast(opt_vals[idx])));
            }
            if (opt_labels.len > 0) allocator.free(opt_labels);
            if (opt_vals.len > 0) allocator.free(opt_vals);
            if (c_opts.len > 0) allocator.free(c_opts);
        }
        if (has_opts) {
            const count: usize = @intCast(jni(env, "GetArrayLength", .{option_labels}));
            if (count != @as(usize, @intCast(jni(env, "GetArrayLength", .{option_values})))) {
                throwMessage(env, J.argument_exception, "Option labels and values must have the same length");
                return;
            }
            if (count > 0) {
                opt_labels = allocOrThrow(env, []u8, count) orelse return;
                opt_vals = allocOrThrow(env, []u8, count) orelse return;
                c_opts = allocOrThrow(env, capi.ChoiceOption, count) orelse return;
                for (0..count) |idx| {
                    const sl = utf8At(env, option_labels, idx) orelse return;
                    const sv = utf8At(env, option_values, idx) orelse {
                        free(sl);
                        return;
                    };
                    opt_labels[idx] = sl;
                    opt_vals[idx] = sv;
                    c_opts[idx] = .{ .label = sl.ptr, .export_value = sv.ptr };
                    made += 1;
                }
            }
        }
        const fp: capi.FieldProps = .{
            .name = n.ptr,
            .tooltip = tt.ptr,
            .value = v.ptr,
            .options = if (c_opts.len > 0) c_opts.ptr else null,
            .option_count = @intCast(c_opts.len),
            .read_only = read_only != 0,
            .required = required != 0,
            .multiline = multiline != 0,
        };
        _ = edited(env, capi.tpz_set_field_props(handle(Document, doc), page, id, &fp, has_opts), doc, "Can't update field properties");
    }

    pub fn setChoiceValue(env: Env, _: Class, doc: c.jlong, page: c.jint, id: c.jint, value: String) callconv(.c) void {
        const v = utf8(env, value) orelse return;
        defer free(v);
        _ = edited(env, capi.tpz_set_choice_value(handle(Document, doc), page, id, v.ptr), doc, "Can't choose option");
    }

    pub fn hasFormFields(_: Env, _: Class, doc: c.jlong) callconv(.c) c.jboolean {
        return jbool(capi.tpz_has_form_fields(handle(Document, doc)));
    }

    pub fn exportFormData(env: Env, _: Class, doc: c.jlong, format: c.jint, pdf_name: String) callconv(.c) c.jbyteArray {
        const n = utf8(env, pdf_name) orelse return null;
        defer free(n);
        var data: ?[*]u8 = null;
        var len: usize = 0;
        if (!edited(env, capi.tpz_export_form_data(handle(Document, doc), format, n.ptr, &data, &len), doc, "Can't export form data")) return null;
        return byteArrayOut(env, data, len);
    }

    pub fn importFormData(env: Env, _: Class, doc: c.jlong, data: c.jbyteArray) callconv(.c) c.jint {
        const bytes = Elements(c.jbyte).get(env, data) orelse return 0;
        defer bytes.release(env);
        var filled: i32 = 0;
        const st: Status = if (bytes.items.len == 0) .invalid_argument else capi.tpz_import_form_data(handle(Document, doc), @ptrCast(bytes.items.ptr), bytes.items.len, &filled);
        _ = edited(env, st, doc, "Can't import form data");
        return filled;
    }

    pub fn textBlockAt(env: Env, _: Class, doc: c.jlong, page: c.jint, x: c.jfloat, y: c.jfloat) callconv(.c) Object {
        var tb: ?*capi.TextBlock = null;
        if (!read(env, capi.tpz_text_block_at(handle(Document, doc), page, x, y, &tb), "Can't read text block")) return null;
        defer release(tb);
        const b = tb orelse return null;
        const text = cString(env, b.text) orelse return null;
        defer dropLocal(env, text);
        const w = b.wrap;
        const runs = b.runs[0..@intCast(b.n_runs)];
        const ints = allocOrThrow(env, c.jint, runs.len * style_ints) orelse return null;
        defer allocator.free(ints);
        const fl = allocOrThrow(env, c.jfloat, runs.len * style_floats) orelse return null;
        defer allocator.free(fl);
        for (runs, 0..) |r, k| {
            ints[k * style_ints ..][0..style_ints].* = styleInts(r);
            fl[k * style_floats ..][0..style_floats].* = styleFloats(r);
        }
        const run_ints = primitiveArray(env, c.jint, ints) orelse return null;
        defer dropLocal(env, run_ints);
        const run_floats = primitiveArray(env, c.jfloat, fl) orelse return null;
        defer dropLocal(env, run_floats);
        const names = objects(env, J.string, runs, struct {
            fn make(e: Env, r: capi.StyleRun) !Object {
                return stringOrFail(e, r.family_name);
            }
        }.make) orelse return null;
        defer dropLocal(env, names);
        return new(env, J.text_block, J.text_block_new, .{
            b.x0,      b.y0,      b.x1,      b.y1,      b.origin_x,       b.origin_y,      text,     b.font_size, jbool(b.recognized),
            b.band.x0, b.band.y0, b.band.x1, b.band.y1, jbool(b.wrapped), w.left,          w.right,  w.pitch,     w.alignment,
            b.family,  b.rgb[0],  b.rgb[1],  b.rgb[2],  jbool(b.bold),    jbool(b.italic), run_ints, run_floats,  names,
            b.spacing,
        });
    }

    pub fn replaceText(
        env: Env,
        _: Class,
        doc: c.jlong,
        page: c.jint,
        remove: c.jfloatArray,
        text: String,
        origin_x: c.jfloat,
        origin_y: c.jfloat,
        wrap: c.jfloatArray,
        alignment: c.jint,
        new_alignment: c.jint,
        spacing: c.jfloat,
        run_ints: c.jintArray,
        run_floats: c.jfloatArray,
        run_names: c.jobjectArray,
        recognized: c.jboolean,
    ) callconv(.c) c.jboolean {
        const r = floats(env, remove, 4, "Four coordinates, please") orelse return 0;
        const runs = StyleRuns.get(env, run_ints, run_floats, run_names) orelse return 0;
        defer runs.deinit();
        const t = utf8(env, text) orelse return 0;
        defer free(t);
        const rem: capi.Rect = .{ .x0 = r[0], .y0 = r[1], .x1 = r[2], .y1 = r[3] };
        // Left, right and pitch, or null for one line
        const para: ?capi.Wrap = if (wrap == null) null else blk: {
            const w = floats(env, wrap, 3, "Left, right and pitch, please") orelse return 0;
            break :blk .{ .left = w[0], .right = w[1], .pitch = w[2], .alignment = alignment };
        };
        var overflows = false;
        const st = capi.tpz_replace_text(handle(Document, doc), page, &rem, t.ptr, origin_x, origin_y, if (para) |*p| p else null, new_alignment, spacing, runs.runs.ptr, @intCast(runs.runs.len), recognized != 0, &overflows);
        _ = edited(env, st, doc, "Can't edit text on page");
        return jbool(overflows);
    }

    /// [run, bytes] as tpz_retype_whole_font gives them, null if no run would add a font whole
    pub fn retypeWholeFont(env: Env, _: Class, doc: c.jlong, text: String, run_ints: c.jintArray, run_floats: c.jfloatArray, run_names: c.jobjectArray) callconv(.c) c.jlongArray {
        const runs = StyleRuns.get(env, run_ints, run_floats, run_names) orelse return null;
        defer runs.deinit();
        const t = utf8(env, text) orelse return null;
        defer free(t);
        var run: i32 = -1;
        var bytes: i64 = 0;
        if (!read(env, capi.tpz_retype_whole_font(handle(Document, doc), t.ptr, runs.runs.ptr, @intCast(runs.runs.len), &run, &bytes), "Can't look at the fonts")) return null;
        if (run < 0) return null;
        return primitiveArray(env, c.jlong, &.{ run, bytes });
    }

    pub fn fontFamilies(env: Env, _: Class) callconv(.c) c.jobjectArray {
        var families: ?[*]capi.FontFamily = null;
        var n: i32 = 0;
        if (!read(env, capi.tpz_font_families(&families, &n), "Can't list fonts")) return null;
        defer release(families);
        // Each family's name, then its regular face's file
        const list = cSlice(families, n);
        const strings = allocOrThrow(env, [*:0]const u8, list.len * 2) orelse return null;
        defer allocator.free(strings);
        for (list, 0..) |f, i| {
            strings[2 * i] = f.name;
            strings[2 * i + 1] = f.path;
        }
        return objects(env, J.string, strings, struct {
            fn make(e: Env, s: [*:0]const u8) !Object {
                return stringOrFail(e, s);
            }
        }.make);
    }

    pub fn documentFamilies(env: Env, _: Class, doc: c.jlong) callconv(.c) c.jobjectArray {
        var list: ?[*]capi.DocumentFamily = null;
        var n: i32 = 0;
        if (!read(env, capi.tpz_document_families(handle(Document, doc), &list, &n), "Can't list the document's fonts")) return null;
        defer release(list);
        return objects(env, J.document_family, cSlice(list, n), struct {
            fn make(e: Env, f: capi.DocumentFamily) !Object {
                const name = try stringOrFail(e, f.name);
                defer dropLocal(e, name);
                const faces = objects(e, J.document_font, f.faces[0..@intCast(f.n_faces)], face) orelse return error.Failed;
                defer dropLocal(e, faces);
                return new(e, J.document_family, J.document_family_new, .{ name, f.family, faces }) orelse error.Failed;
            }

            fn face(e: Env, f: capi.DocumentFont) !Object {
                const name = try stringOrFail(e, f.name);
                defer dropLocal(e, name);
                const family_name = try stringOrFail(e, f.family_name);
                defer dropLocal(e, family_name);
                return new(e, J.document_font, J.document_font_new, .{ f.id, name, family_name, f.family, jbool(f.bold), jbool(f.italic), jbool(f.has_file) }) orelse error.Failed;
            }
        }.make);
    }

    pub fn documentFontFile(env: Env, _: Class, doc: c.jlong, id: c.jint) callconv(.c) c.jbyteArray {
        var data: ?[*]u8 = null;
        var len: usize = 0;
        if (!read(env, capi.tpz_document_font_file(handle(Document, doc), id, &data, &len), "Can't read the font")) return null;
        if (data == null) return null;
        return byteArrayOut(env, data, len);
    }

    pub fn tableAt(env: Env, _: Class, doc: c.jlong, page: c.jint, x: c.jfloat, y: c.jfloat, csv: c.jboolean) callconv(.c) String {
        var text: ?[*:0]u8 = null;
        if (!read(env, capi.tpz_table_at(handle(Document, doc), page, x, y, csv != 0, &text), "Can't extract table")) return null;
        defer release(text);
        return cString(env, text);
    }

    pub fn imageAt(_: Env, _: Class, doc: c.jlong, page: c.jint, x: c.jfloat, y: c.jfloat) callconv(.c) c.jboolean {
        return jbool(capi.tpz_image_at(handle(Document, doc), page, x, y));
    }

    pub fn extractImage(env: Env, _: Class, doc: c.jlong, page: c.jint, x: c.jfloat, y: c.jfloat) callconv(.c) Object {
        var data: ?[*]u8 = null;
        var len: usize = 0;
        var is_jpeg: bool = false;
        if (!read(env, capi.tpz_extract_image(handle(Document, doc), page, x, y, &data, &len, &is_jpeg), "Can't extract image")) return null;
        if (data == null) return null;
        const arr = byteArrayOut(env, data, len) orelse return null;
        defer dropLocal(env, arr);
        return new(env, J.extracted_image, J.extracted_image_new, .{ arr, jbool(is_jpeg) });
    }

    pub fn renderAreaPng(env: Env, _: Class, doc: c.jlong, page: c.jint, x0: c.jfloat, y0: c.jfloat, x1: c.jfloat, y1: c.jfloat, scale: c.jfloat) callconv(.c) c.jbyteArray {
        var data: ?[*]u8 = null;
        var len: usize = 0;
        if (!edited(env, capi.tpz_render_area_png(handle(Document, doc), page, x0, y0, x1, y1, scale, &data, &len), doc, "Can't render area")) return null;
        return byteArrayOut(env, data, len);
    }

    pub fn pageNumbering(env: Env, _: Class, doc: c.jlong, page: c.jint) callconv(.c) Object {
        var num: ?*capi.PageNumbering = null;
        if (!read(env, capi.tpz_page_numbering(handle(Document, doc), page, &num), "Can't read page numbering")) return null;
        defer release(num);
        const n = num orelse return null;
        const prefix = cString(env, n.prefix) orelse return null;
        defer dropLocal(env, prefix);
        return new(env, J.page_numbering, J.page_numbering_new, .{ n.first_page, n.style, prefix, n.start });
    }

    pub fn setPageNumbering(env: Env, _: Class, doc: c.jlong, page: c.jint, style: c.jint, prefix: String, start: c.jint) callconv(.c) void {
        const p = utf8(env, prefix) orelse return;
        defer free(p);
        _ = edited(env, capi.tpz_set_page_numbering(handle(Document, doc), page, style, p.ptr, start), doc, "Can't number pages");
    }

    pub fn removePageNumbering(env: Env, _: Class, doc: c.jlong, page: c.jint) callconv(.c) void {
        _ = edited(env, capi.tpz_remove_page_numbering(handle(Document, doc), page), doc, "Can't remove page numbering");
    }

    pub fn insertBlankPage(env: Env, _: Class, doc: c.jlong, at: c.jint, width: c.jfloat, height: c.jfloat) callconv(.c) void {
        _ = edited(env, capi.tpz_insert_blank_page(handle(Document, doc), at, width, height), doc, "Can't insert blank page");
    }

    pub fn fonts(env: Env, _: Class, doc: c.jlong) callconv(.c) c.jobjectArray {
        var items: ?[*]capi.FontInfo = null;
        var n: i32 = 0;
        if (!edited(env, capi.tpz_fonts(handle(Document, doc), &items, &n), doc, "Can't read fonts")) return null;
        defer release(items);
        return objects(env, J.font_info, cSlice(items, n), struct {
            fn make(e: Env, f: capi.FontInfo) !Object {
                const name = try stringOrFail(e, f.name);
                defer dropLocal(e, name);
                const kind = try stringOrFail(e, f.type);
                defer dropLocal(e, kind);
                return new(e, J.font_info, J.font_info_new, .{ name, kind, jbool(f.embedded), jbool(f.subset) }) orelse error.Failed;
            }
        }.make);
    }

    pub fn attachments(env: Env, _: Class, doc: c.jlong) callconv(.c) c.jobjectArray {
        var items: ?[*]capi.Attachment = null;
        var n: i32 = 0;
        if (!edited(env, capi.tpz_attachments(handle(Document, doc), &items, &n), doc, "Can't read attachments")) return null;
        defer release(items);
        return objects(env, J.attachment_info, cSlice(items, n), struct {
            fn make(e: Env, a: capi.Attachment) !Object {
                const name = try stringOrFail(e, a.name);
                defer dropLocal(e, name);
                const desc = try stringOrFail(e, a.description);
                defer dropLocal(e, desc);
                return new(e, J.attachment_info, J.attachment_info_new, .{ name, desc, a.size, a.page, a.index_or_obj_num }) orelse error.Failed;
            }
        }.make);
    }

    pub fn attachmentData(env: Env, _: Class, doc: c.jlong, page: c.jint, index_or_obj_num: c.jint) callconv(.c) c.jbyteArray {
        var data: ?[*]u8 = null;
        var len: usize = 0;
        if (!edited(env, capi.tpz_attachment_data(handle(Document, doc), page, index_or_obj_num, &data, &len), doc, "Can't read attachment")) return null;
        return byteArrayOut(env, data, len);
    }

    pub fn addAttachment(env: Env, _: Class, doc: c.jlong, name: String, data: c.jbyteArray) callconv(.c) void {
        const n = utf8(env, name) orelse return;
        defer free(n);
        const bytes = Elements(c.jbyte).get(env, data) orelse return;
        defer bytes.release(env);
        const p: ?[*]const u8 = if (bytes.items.len > 0) @ptrCast(bytes.items.ptr) else null;
        _ = edited(env, capi.tpz_add_attachment(handle(Document, doc), n.ptr, p, bytes.items.len), doc, "Can't attach file");
    }

    pub fn addAttachmentIcon(env: Env, _: Class, doc: c.jlong, page: c.jint, x: c.jfloat, y: c.jfloat, name: String, data: c.jbyteArray) callconv(.c) c.jint {
        const n = utf8(env, name) orelse return 0;
        defer free(n);
        const bytes = Elements(c.jbyte).get(env, data) orelse return 0;
        defer bytes.release(env);
        const p: ?[*]const u8 = if (bytes.items.len > 0) @ptrCast(bytes.items.ptr) else null;
        var id: i32 = 0;
        _ = edited(env, capi.tpz_add_attachment_icon(handle(Document, doc), page, x, y, n.ptr, p, bytes.items.len, &id), doc, "Can't attach file");
        return id;
    }

    pub fn removeAttachment(env: Env, _: Class, doc: c.jlong, page: c.jint, index_or_obj_num: c.jint) callconv(.c) void {
        _ = edited(env, capi.tpz_remove_attachment(handle(Document, doc), page, index_or_obj_num), doc, "Can't remove attachment");
    }

    pub fn listSignatures(env: Env, _: Class, doc: c.jlong) callconv(.c) c.jobjectArray {
        var items: ?[*]capi.Signature = null;
        var n: i32 = 0;
        if (!edited(env, capi.tpz_list_signatures(handle(Document, doc), &items, &n), doc, "Can't read signatures")) return null;
        defer release(items);
        return signatureInfos(env, cSlice(items, n));
    }

    /// Takes no document: any thread, beside the document's own
    pub fn checkSignatures(env: Env, _: Class, path: String, password: String) callconv(.c) c.jobjectArray {
        const p = utf8(env, path) orelse return null;
        defer free(p);
        const pw = optUtf8(env, password) catch return null;
        defer freeSecret(pw);
        var items: ?[*]capi.Signature = null;
        var n: i32 = 0;
        const st = capi.tpz_check_signatures(p.ptr, ptr(pw), &items, &n);
        if (st != .ok) {
            throwStatus(env, st, null, "Can't check signatures");
            return null;
        }
        defer release(items);
        return signatureInfos(env, cSlice(items, n));
    }

    pub fn hasRecognizedText(_: Env, _: Class, doc: c.jlong) callconv(.c) c.jboolean {
        return jbool(capi.tpz_has_recognized_text(handle(Document, doc)));
    }

    pub fn newTask(env: Env, _: Class) callconv(.c) c.jlong {
        const task = capi.tpz_task_new() orelse {
            throwStatus(env, .out_of_memory, null, "Can't make a task");
            return 0;
        };
        return toHandle(task);
    }

    pub fn freeTask(_: Env, _: Class, task: c.jlong) callconv(.c) void {
        if (task != 0) capi.tpz_task_free(handle(capi.Task, task));
    }

    /// Any thread, while the document's works on the task
    pub fn stopTask(_: Env, _: Class, task: c.jlong) callconv(.c) void {
        capi.tpz_task_stop(handle(capi.Task, task));
    }

    /// Pages done; any thread, while the document's works on the task
    pub fn taskDone(_: Env, _: Class, task: c.jlong) callconv(.c) c.jint {
        var done: i32 = 0;
        var total: i32 = 0;
        capi.tpz_task_progress(handle(capi.Task, task), &done, &total);
        return done;
    }

    pub fn recognizePages(env: Env, _: Class, doc: c.jlong, pages: c.jintArray, language: String, skip_text: c.jboolean, task: c.jlong) callconv(.c) c.jint {
        const lang = utf8(env, language) orelse return 0;
        defer free(lang);
        const list = Elements(c.jint).get(env, pages) orelse return 0;
        defer list.release(env);
        var recognized: i32 = 0;
        const t: ?*capi.Task = if (task != 0) handle(capi.Task, task) else null;
        _ = edited(env, capi.tpz_recognize_pages(handle(Document, doc), list.ptr(), list.len(), lang.ptr, skip_text != 0, t, &recognized), doc, "Can't recognize text");
        return recognized;
    }

    pub fn removeRecognizedText(env: Env, _: Class, doc: c.jlong, pages: c.jintArray) callconv(.c) c.jint {
        const list = Elements(c.jint).get(env, pages) orelse return 0;
        defer list.release(env);
        var removed: i32 = 0;
        _ = edited(env, capi.tpz_remove_recognized_text(handle(Document, doc), list.ptr(), list.len(), &removed), doc, "Can't remove recognized text");
        return removed;
    }

    pub fn needsRepair(_: Env, _: Class, doc: c.jlong) callconv(.c) c.jboolean {
        return jbool(capi.tpz_needs_repair(handle(Document, doc)));
    }

    pub fn isUnrestricted(env: Env, _: Class, path: String, password: String) callconv(.c) c.jboolean {
        const p = utf8(env, path) orelse return 0;
        defer free(p);
        const pw = optUtf8(env, password) catch return 0;
        defer freeSecret(pw);
        var out: bool = false;
        if (!read(env, capi.tpz_is_unrestricted(&fileSource(p, pw), &out), "Can't check permissions")) return 0;
        return jbool(out);
    }

    /// flags: 1 flatten annotations, 2 flatten fields, 4 redraw fields, 8 deny printing,
    /// 16 deny copying, 32 deny editing. Throws with MuPDF's message on failure
    pub fn rewriteEx(
        env: Env,
        _: Class,
        src: String,
        password: String,
        dst: String,
        compress: c.jint,
        flags: c.jint,
        mode: c.jint,
        user: String,
        owner: String,
        int_params: c.jintArray,
        float_params: c.jfloatArray,
        bool_flags: c.jint,
        bates_start: c.jlong,
        mark_text: String,
    ) callconv(.c) void {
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
        const mt = optUtf8(env, mark_text) catch return;
        defer free(mt);
        if (int_params == null or jni(env, "GetArrayLength", .{int_params}) != 10) {
            throwMessage(env, J.argument_exception, "Expected 10 int parameters");
            return;
        }
        var ip: [10]c.jint = undefined;
        jni(env, "GetIntArrayRegion", .{ int_params, 0, 10, &ip });
        const fp = floats(env, float_params, 17, "Expected 17 float parameters") orelse return;
        const opts: capi.RewriteExOptions = .{
            .base = .{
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
            },
            .bates_start = bates_start,
            .mark_text = ptr(mt),
            .garbage = ip[0],
            .image_dpi = ip[1],
            .jpeg_quality = ip[2],
            .mark_placement = ip[3],
            .bates_digits = ip[4],
            .n_up_per_sheet = ip[5],
            .cut_cols = ip[6],
            .cut_rows = ip[7],
            .poster_fit_axis = ip[8],
            .poster_fit_count = ip[9],
            .mark_size = fp[0],
            .mark_rgb = .{ fp[1], fp[2], fp[3] },
            .mark_opacity = fp[4],
            .mark_margin = fp[5],
            .mark_at_x = fp[6],
            .mark_at_y = fp[7],
            .n_up_sheet_w = fp[8],
            .n_up_sheet_h = fp[9],
            .n_up_margin = fp[10],
            .cut_overlap = fp[11],
            .poster_sheet_w = fp[12],
            .poster_sheet_h = fp[13],
            .poster_scale = fp[14],
            .poster_margin = fp[15],
            .poster_overlap = fp[16],
            .has_custom_compress = bool_flags & (1 << 0) != 0,
            .object_streams = bool_flags & (1 << 1) != 0,
            .max_effort = bool_flags & (1 << 2) != 0,
            .clean_content = bool_flags & (1 << 3) != 0,
            .sanitize = bool_flags & (1 << 4) != 0,
            .subset_fonts = bool_flags & (1 << 5) != 0,
            .grayscale = bool_flags & (1 << 6) != 0,
            .has_mark = bool_flags & (1 << 7) != 0,
            .is_bates = bool_flags & (1 << 8) != 0,
            .has_n_up = bool_flags & (1 << 9) != 0,
            .n_up_borders = bool_flags & (1 << 10) != 0,
            .has_cut = bool_flags & (1 << 11) != 0,
            .cut_rtl = bool_flags & (1 << 12) != 0,
            .has_poster = bool_flags & (1 << 13) != 0,
            .poster_marks = bool_flags & (1 << 14) != 0,
        };
        var err: ErrBuf = .{};
        var to = fileDest(d);
        const st = capi.tpz_rewrite_ex(&fileSource(s, pw), &to, &opts, &err.bytes, err.bytes.len);
        _ = err.check(env, st, "Can't write the PDF");
    }

    pub fn merge(env: Env, _: Class, paths: c.jobjectArray, passwords: c.jobjectArray, dst: String) callconv(.c) void {
        if (paths == null) {
            throwMessage(env, J.argument_exception, "Paths are required");
            return;
        }
        const d = utf8(env, dst) orelse return;
        defer free(d);
        const n: usize = @intCast(jni(env, "GetArrayLength", .{paths}));
        if (n == 0) {
            throwMessage(env, J.argument_exception, "At least one PDF is required");
            return;
        }
        const owned_paths = allocOrThrow(env, [:0]u8, n) orelse return;
        defer allocator.free(owned_paths);
        const owned_pws = allocOrThrow(env, ?[:0]u8, n) orelse return;
        defer allocator.free(owned_pws);
        const sources = allocOrThrow(env, capi.Source, n) orelse return;
        defer allocator.free(sources);
        var made: usize = 0;
        defer for (0..made) |idx| {
            free(owned_paths[idx]);
            freeSecret(owned_pws[idx]);
        };
        const pw_len: usize = if (passwords != null) @intCast(jni(env, "GetArrayLength", .{passwords})) else 0;
        for (0..n) |idx| {
            const sp = utf8At(env, paths, idx) orelse return;
            const spw = if (idx < pw_len) optUtf8At(env, passwords, idx) catch {
                free(sp);
                return;
            } else null;
            owned_paths[idx] = sp;
            owned_pws[idx] = spw;
            sources[idx] = fileSource(sp, spw);
            made += 1;
        }
        var err: ErrBuf = .{};
        var to = fileDest(d);
        const st = capi.tpz_merge(sources.ptr, @intCast(n), &to, &err.bytes, err.bytes.len);
        _ = err.check(env, st, "Can't merge PDFs");
    }

    /// A tpz_split for splitPart, kept open until splitClose
    pub fn splitOpen(env: Env, _: Class, src: String, password: String) callconv(.c) c.jlong {
        const s = utf8(env, src) orelse return 0;
        defer free(s);
        const pw = optUtf8(env, password) catch return 0;
        defer freeSecret(pw);
        var split: ?*capi.Split = null;
        var err: ErrBuf = .{};
        const st = capi.tpz_split_open(&fileSource(s, pw), &split, &err.bytes, err.bytes.len);
        if (!err.check(env, st, "Can't open PDF")) return 0;
        return toHandle(split.?);
    }

    pub fn splitPageCount(_: Env, _: Class, split: c.jlong) callconv(.c) c.jint {
        return capi.tpz_split_page_count(handle(capi.Split, split));
    }

    pub fn splitPart(env: Env, _: Class, split: c.jlong, pages: c.jintArray, dst: String) callconv(.c) void {
        const d = utf8(env, dst) orelse return;
        defer free(d);
        const list = Elements(c.jint).get(env, pages) orelse return;
        defer list.release(env);
        var err: ErrBuf = .{};
        var to = fileDest(d);
        const st = capi.tpz_split_part(handle(capi.Split, split), list.ptr(), list.len(), &to, &err.bytes, err.bytes.len);
        _ = err.check(env, st, "Can't split PDF");
    }

    pub fn splitClose(_: Env, _: Class, split: c.jlong) callconv(.c) void {
        capi.tpz_split_close(handle(capi.Split, split));
    }

    /// Several pages of a per-page format are a zip of images named after `name`
    pub fn exportFile(env: Env, _: Class, doc: c.jlong, format: c.jint, pages: c.jintArray, dpi: c.jint, name: String, dst: String) callconv(.c) void {
        const n = utf8(env, name) orelse return;
        defer free(n);
        const d = utf8(env, dst) orelse return;
        defer free(d);
        const list = Elements(c.jint).get(env, pages) orelse return;
        defer list.release(env);
        var to = fileDest(d);
        _ = edited(env, capi.tpz_export(handle(Document, doc), format, list.ptr(), list.len(), dpi, n.ptr, &to), doc, "Can't export document");
    }

    /// A tpz_comparison for freeComparison, kept to write a report from
    pub fn compareAnalyze(env: Env, _: Class, old_path: String, old_password: String, new_path: String, new_password: String) callconv(.c) c.jlong {
        const op = utf8(env, old_path) orelse return 0;
        defer free(op);
        const opw = optUtf8(env, old_password) catch return 0;
        defer freeSecret(opw);
        const np = utf8(env, new_path) orelse return 0;
        defer free(np);
        const npw = optUtf8(env, new_password) catch return 0;
        defer freeSecret(npw);
        var cmp: ?*capi.Comparison = null;
        var err: ErrBuf = .{};
        const st = capi.tpz_compare_analyze(&fileSource(op, opw), &fileSource(np, npw), &cmp, &err.bytes, err.bytes.len);
        if (!err.check(env, st, "Can't compare PDFs")) return 0;
        return toHandle(cmp.?);
    }

    pub fn comparisonResult(env: Env, _: Class, cmp: c.jlong) callconv(.c) Object {
        var res: ?*capi.CompareResult = null;
        if (!read(env, capi.tpz_comparison_result(handle(capi.Comparison, cmp), &res), "Can't compare PDFs")) return null;
        defer release(res);
        const r = res orelse return null;
        const changes = objects(env, J.compare_change, cSlice(r.changes, r.change_count), struct {
            fn make(e: Env, ch: capi.CompareChange) !Object {
                const lbl = try stringOrFail(e, ch.label);
                defer dropLocal(e, lbl);
                return new(e, J.compare_change, J.compare_change_new, .{ ch.kind, ch.old_page, ch.new_page, lbl, ch.y }) orelse error.Failed;
            }
        }.make) orelse return null;
        defer dropLocal(env, changes);
        return new(env, J.compare_result, J.compare_result_new, .{ r.inserted, r.deleted, r.replaced, r.pages_added, r.pages_removed, changes });
    }

    pub fn comparisonWriteReport(env: Env, _: Class, cmp: c.jlong, dst: String) callconv(.c) void {
        const d = utf8(env, dst) orelse return;
        defer free(d);
        var err: ErrBuf = .{};
        var to = fileDest(d);
        const st = capi.tpz_comparison_write_report(handle(capi.Comparison, cmp), null, null, &to, &err.bytes, err.bytes.len);
        _ = err.check(env, st, "Can't write comparison report");
    }

    pub fn freeComparison(_: Env, _: Class, cmp: c.jlong) callconv(.c) void {
        capi.tpz_comparison_free(handle(capi.Comparison, cmp));
    }

    pub fn signDocument(env: Env, _: Class, src: String, password: String, cert_bytes: c.jbyteArray, cert_password: String, reason: String, location: String, dst: String) callconv(.c) void {
        const s = utf8(env, src) orelse return;
        defer free(s);
        const pw = optUtf8(env, password) catch return;
        defer freeSecret(pw);
        const cpw = optUtf8(env, cert_password) catch return;
        defer freeSecret(cpw);
        const r = optUtf8(env, reason) catch return;
        defer free(r);
        const l = optUtf8(env, location) catch return;
        defer free(l);
        const d = utf8(env, dst) orelse return;
        defer free(d);
        const cb = Elements(c.jbyte).get(env, cert_bytes) orelse return;
        defer cb.release(env);
        var err: ErrBuf = .{};
        const st: Status = if (cb.items.len == 0) .invalid_argument else capi.tpz_sign_document(s.ptr, ptr(pw), @ptrCast(cb.items.ptr), cb.items.len, ptr(cpw), ptr(r), ptr(l), d.ptr, &err.bytes, err.bytes.len);
        _ = err.check(env, st, "Can't sign PDF");
    }

    pub fn removeLatestSignature(env: Env, _: Class, src: String, password: String, dst: String) callconv(.c) void {
        const s = utf8(env, src) orelse return;
        defer free(s);
        const pw = optUtf8(env, password) catch return;
        defer freeSecret(pw);
        const d = utf8(env, dst) orelse return;
        defer free(d);
        var err: ErrBuf = .{};
        var to = fileDest(d);
        const st = capi.tpz_remove_latest_signature(&fileSource(s, pw), &to, &err.bytes, err.bytes.len);
        _ = err.check(env, st, "Can't remove signature");
    }
};

fn signatureInfos(env: Env, items: []const capi.Signature) c.jobjectArray {
    return objects(env, J.signature_info, items, struct {
        fn make(e: Env, s: capi.Signature) !Object {
            const signer = try stringOrFail(e, s.signer);
            defer dropLocal(e, signer);
            const issuer = try stringOrFail(e, s.issuer);
            defer dropLocal(e, issuer);
            const reason = try stringOrFail(e, s.reason);
            defer dropLocal(e, reason);
            const location = try stringOrFail(e, s.location);
            defer dropLocal(e, location);
            const server = try stringOrFail(e, s.timestamp_server);
            defer dropLocal(e, server);
            return new(e, J.signature_info, J.signature_info_new, .{
                signer,
                issuer,
                s.date,
                reason,
                location,
                s.page,
                s.obj_num,
                @backingInt(s.verdict),
                @backingInt(s.severity),
                @backingInt(s.timestamp),
                s.timestamp_time,
                server,
                @backingInt(s.revocation),
                s.revoked_at,
                @backingInt(s.changed),
                jbool(s.removable),
            }) orelse error.Failed;
        }
    }.make);
}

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
